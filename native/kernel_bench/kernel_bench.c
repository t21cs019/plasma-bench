/*
 * kernel_bench.c — タイル QR の4つのカーネル（DGEQRT・DTSQRT・DORMQR・DTSMQR）を
 * 1コアで単体計測する（NoFlush の拡張。2026-11-30）。
 * 2026-12-02：並列モード（-P indep・-P qrstep）を足した。-P を付けなければ、1コアの動作と出力は前と同じ。
 *
 * 方法 B（既定）：毎回タイルを元に戻し（計時に入れない）、カーネル1回ずつの時間を測る。
 *                 1回ごとの時間を -o のファイルに残すので、中央値・外れ値を除いた平均などを後で選べる。
 * 方法 A        ：タイルを戻さずに N_IT 回続けて呼び、まとめて測る（NoFlush と同じ）。
 *                 タイルを書き換えない DORMQR・DTSMQR だけ。方法 B の確かめと、過去の β との比較に使う。
 *
 * 使い方：
 *   kernel_bench -k {dgeqrt|dtsqrt|dormqr|dtsmqr} -n NB -I IBMIN:IBMAX:STEP
 *                [-s MAT_SIZE=4096] [-r N_IT=50] [-m B|A] [-t T|N] [-x qr|random] [-o raw.csv]
 *   -I の代わりに -i IB で1点だけでもよい。ib > nb の点は飛ばす。
 *   並列：-P {indep|qrstep} [-p P=32] [-K K=0] [-C]（方法 B だけ。詳しくは「並列モード」の説明）
 *
 * 標準出力（1点1行。先頭の # 行は時計の情報）：
 *   kernel,nb,ib,size,n_it,mode,trans,init,mean,median,min,max
 * -o のファイル（追記。方法 B だけ）：kernel,nb,ib,mode,trans,init,it,time
 *
 * カーネルの呼び方は PLASMA の pdgeqrf.c と core_omp_*.c にそろえた：
 *   DGEQRT(nb, nb, ib, A, T, tau, work)              tau = W, work = W + nb
 *   DORMQR(Left, trans, nb, nb, nb, ib, V, T, C, W, ldwork = nb)
 *   DTSQRT(nb, nb, ib, A1, A2, T, tau, work)         tau = W, work = W + nb
 *   DTSMQR(Left, trans, nb, nb, nb, nb, nb, ib, A1, A2, V, T, W, ldwork = ib)
 * QR では DORMQR・DTSMQR は Trans で呼ばれる（-t T が既定）。過去の NoFlush は DTSMQR を NoTrans で呼んでいた。
 *
 * -x qr（既定）：V・T は実際に DGEQRT・DTSQRT で分解して作る（直交変換になるので、方法 A で
 *               続けて呼んでも値が膨らまない）。DTSQRT の A1 は DGEQRT の後の上三角。
 * -x random   ：NoFlush と同じく V・T も乱数のまま（過去の計測の再現用）。
 */
#define _GNU_SOURCE            /* sched_getcpu（並列モードで、スレッドがどのコアにいるかを記録） */
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include <unistd.h>
#include <omp.h>
#include <plasma_core_blas.h>

enum { K_GEQRT, K_TSQRT, K_ORMQR, K_TSMQR };
static const char *KNAME[] = { "dgeqrt", "dtsqrt", "dormqr", "dtsmqr" };

/* 乱数（決まった種）。スレッドごとに持つ（並列モードで各スレッドが同じ列を作る。1コアの動作は変わらない） */
static __thread unsigned long long rng = 20210604ULL;
static double urand(void)
{
    rng = rng * 6364136223846793005ULL + 1442695040888963407ULL;
    return 1.0 - 2.0 * (double)(rng >> 11) / (double)(1ULL << 53);
}
static void fill_rand(double *a, long n) { for (long i = 0; i < n; i++) a[i] = urand(); }

static int cmp_d(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static void die(const char *msg) { fprintf(stderr, "error: %s\n", msg); exit(EXIT_FAILURE); }

static void usage(void)
{
    fprintf(stderr,
        "usage: kernel_bench -k {dgeqrt|dtsqrt|dormqr|dtsmqr} -n NB (-i IB | -I IBMIN:IBMAX:STEP)\n"
        "                    [-s MAT_SIZE=4096] [-r N_IT=50] [-m B|A] [-t T|N] [-x qr|random] [-o raw.csv]\n"
        "                    [-P indep|qrstep [-p P=32] [-K K=0] [-C]]\n");
    exit(EXIT_FAILURE);
}

/* ===========================================================================
 * 並列モード（-P indep | -P qrstep。2026-12-02）
 *
 * indep ：p スレッドが、それぞれ自分専用のタイル一式（自分で確保・初期化＝first touch）で、
 *         1コアと同じ方法 B を同時に行う。各回の前後に barrier（タイルを戻すのは barrier の外・計時の外）。
 *         raw の tile は 0。
 * qrstep：タイル形式の N×N タイルの行列を1つ（N = size / nb の切り捨て。PLASMA と同じく、タイルは
 *         nb×nb の列優先、タイルの並びも列優先：タイル (i,j) は A + (i + j*N)*nb*nb）。
 *         QR の k 段目（-K）の更新を、列 j を p スレッドに静的に（巡回で）割り当てて一斉に行う。
 *           dtsmqr：列 j（j > k）ごとに i = k+1..N-1 を上から順に tsmqr(A(k,j), A(i,j), V=A(i,k), T(i,k))
 *           dormqr：列 j（j > k）ごとに1回 ormqr(V=A(k,k), T(k,k), C=A(k,j))
 *           dgeqrt・dtsqrt（形だけ）：列 j（j >= k）をそれぞれパネルとみなし、geqrt(A(k,j))、
 *                                     または i = k+1..N-1 を順に tsqrt(A(k,j), A(i,j))
 *         V・T は計時の前に k 段目のパネルを本物の geqrt・tsqrt で作る（スレッド 0）。
 *         タスクの依存（パネル）とランタイムは入れない。1回 ＝ その段の更新全体。回の間に、
 *         各スレッドが自分の列を元に戻す（計時の外。前後に barrier）。
 *         raw の tile は i + j*N。tile = -1 の行は、そのスレッドのその回の所要時間（barrier の直後から
 *         自分の列を終えるまで）。
 * 出力（標準出力。先頭の # 行は時計・コアの割り当て・確かめ）：
 *   kernel,mode,p,nb,ib,size,K,N,n_it,trans,init,n_calls,mean,median,min,max,round_mean,round_median,round_min,round_max
 *   mean〜max は1回の呼び出し（全スレッド・全回）の時間。round_* は1回（barrier から全スレッドが終えるまで
 *   ＝スレッドの所要時間の最大）。n_calls は1回あたりの呼び出しの数（indep は p）。
 * -o のファイル（追記）：kernel,mode,p,nb,ib,K,thread,it,tile,time
 * -C：確かめ。indep は全スレッドの結果がスレッド 0 と同じか。qrstep は1スレッドで順に流した結果と同じか、
 *     と（dormqr・dtsmqr）列ごとの2乗和が保たれるか（直交変換なので）。# check の行に出す。
 * =========================================================================== */

/* 1回の呼び出し。A1・A2・V・T の意味は kernel ごと（上の説明のとおり） */
static int call_kernel(int kern, plasma_enum_t trans, int nb, int ib,
                       double *A1, double *A2, double *V, double *T, double *W)
{
    switch (kern) {
    case K_GEQRT: return plasma_core_dgeqrt(nb, nb, ib, A1, nb, T, ib, W, W + nb);
    case K_TSQRT: return plasma_core_dtsqrt(nb, nb, ib, A1, nb, A2, nb, T, ib, W, W + nb);
    case K_ORMQR: return plasma_core_dormqr(PlasmaLeft, trans, nb, nb, nb, ib, V, nb, T, ib, A2, nb, W, nb);
    case K_TSMQR: return plasma_core_dtsmqr(PlasmaLeft, trans, nb, nb, nb, nb, nb, ib, A1, nb, A2, nb, V, nb, T, ib, W, ib);
    }
    return -1;
}
#define CHK(info_, kern_, nb_, ib_) do { int i__ = (info_); if (i__ != 0) {                         \
        fprintf(stderr, "error: %s info=%d nb=%d ib=%d\n", KNAME[kern_], i__, (nb_), (ib_));       \
        exit(EXIT_FAILURE); } } while (0)

static void stats(double *x, long n, double *mean, double *med, double *mn, double *mx)
{
    double s = 0.0;
    for (long i = 0; i < n; i++) s += x[i];
    qsort(x, n, sizeof(double), cmp_d);
    *mean = s / n;
    *med = (n % 2) ? x[n / 2] : 0.5 * (x[n / 2 - 1] + x[n / 2]);
    *mn = x[0]; *mx = x[n - 1];
}

static void *xalloc(size_t bytes)
{
    void *p = NULL;
    if (posix_memalign(&p, 4096, bytes ? bytes : 64) != 0) die("posix_memalign");
    return p;
}

static void print_cpus(const int *cpu0, const int *cpu1, int p)
{
    printf("# cpus_start=");
    for (int t = 0; t < p; t++) printf("%s%d", t ? ";" : "", cpu0[t]);
    printf(" cpus_end=");
    for (int t = 0; t < p; t++) printf("%s%d", t ? ";" : "", cpu1[t]);
    printf("\n");
}

/* indep：各スレッドが 1コアと同じ準備・同じ方法 B を同時に行う */
static void run_indep(int kern, plasma_enum_t trans, char tr, int init_qr, int nb, int ib, int size,
                      int n_it, int p, int check, FILE *raw)
{
    const long nn = (long)nb * nb;
    double *tim = malloc(sizeof(double) * p * n_it);   /* tim[t*n_it + it] */
    double *res = malloc(sizeof(double) * p * 2 * nn); /* 確かめ：最後の結果 */
    int *cpu0 = malloc(sizeof(int) * p), *cpu1 = malloc(sizeof(int) * p);
    double *rnd = malloc(sizeof(double) * n_it);
    if (!tim || !res || !cpu0 || !cpu1 || !rnd) die("malloc");
    int nthr = 0;

#pragma omp parallel num_threads(p)
    {
        const int t = omp_get_thread_num();
#pragma omp single
        nthr = omp_get_num_threads();
        cpu0[t] = sched_getcpu();
        /* 自分のタイル（first touch）。1コアと同じ乱数の列 */
        double *A1 = xalloc(sizeof(double) * nn), *A2 = xalloc(sizeof(double) * nn), *V = xalloc(sizeof(double) * nn);
        double *T = xalloc(sizeof(double) * nn), *W = xalloc(sizeof(double) * (nb + nn));
        double *save1 = xalloc(sizeof(double) * nn), *save2 = xalloc(sizeof(double) * nn);
        rng = 20210604ULL;
        fill_rand(A1, nn); fill_rand(A2, nn); fill_rand(V, nn); fill_rand(T, nn);
        memset(W, 0, sizeof(double) * (nb + nn));
        if (init_qr) {
            if (kern == K_ORMQR) {
                plasma_core_dgeqrt(nb, nb, ib, V, nb, T, ib, W, W + nb);
            } else if (kern == K_TSQRT) {
                plasma_core_dgeqrt(nb, nb, ib, A1, nb, T, ib, W, W + nb);
            } else if (kern == K_TSMQR) {
                fill_rand(save1, nn);
                plasma_core_dgeqrt(nb, nb, ib, save1, nb, T, ib, W, W + nb);
                plasma_core_dtsqrt(nb, nb, ib, save1, nb, V, nb, T, ib, W, W + nb);
            }
        }
        double *tgt1 = (kern == K_ORMQR) ? A2 : A1;
        double *tgt2 = (kern == K_TSQRT || kern == K_TSMQR) ? A2 : NULL;
        memcpy(save1, tgt1, sizeof(double) * nn);
        if (tgt2) memcpy(save2, tgt2, sizeof(double) * nn);

        for (int it = -1; it < n_it; it++) {                 /* it = -1 は慣らし（数えない） */
            memcpy(tgt1, save1, sizeof(double) * nn);        /* 元に戻す（計時の外） */
            if (tgt2) memcpy(tgt2, save2, sizeof(double) * nn);
#pragma omp barrier
            double t0 = omp_get_wtime();
            int info = call_kernel(kern, trans, nb, ib, A1, A2, V, T, W);
            double dt = omp_get_wtime() - t0;
            CHK(info, kern, nb, ib);
            if (it >= 0) tim[(long)t * n_it + it] = dt;
#pragma omp barrier
        }
        memcpy(res + (long)t * 2 * nn, tgt1, sizeof(double) * nn);
        if (tgt2) memcpy(res + (long)t * 2 * nn + nn, tgt2, sizeof(double) * nn);
        else memset(res + (long)t * 2 * nn + nn, 0, sizeof(double) * nn);
        cpu1[t] = sched_getcpu();
        free(A1); free(A2); free(V); free(T); free(W); free(save1); free(save2);
    }
    if (nthr != p) { fprintf(stderr, "error: スレッドが %d しか作られない（-p %d）\n", nthr, p); exit(EXIT_FAILURE); }

    print_cpus(cpu0, cpu1, p);
    if (check) {
        double d = 0.0;
        for (int t = 1; t < p; t++)
            for (long e = 0; e < 2 * nn; e++) d = fmax(d, fabs(res[(long)t * 2 * nn + e] - res[e]));
        printf("# check indep max_abs_diff_vs_thread0=%.3e\n", d);
    }
    if (raw)
        for (int t = 0; t < p; t++)
            for (int it = 0; it < n_it; it++)
                fprintf(raw, "%s,indep,%d,%d,%d,0,%d,%d,0,%.9e\n", KNAME[kern], p, nb, ib, t, it, tim[(long)t * n_it + it]);
    /* 1回 ＝ その回の全スレッドの最大 */
    for (int it = 0; it < n_it; it++) {
        double m = 0.0;
        for (int t = 0; t < p; t++) m = fmax(m, tim[(long)t * n_it + it]);
        rnd[it] = m;
    }
    double a[4], b[4];
    stats(tim, (long)p * n_it, &a[0], &a[1], &a[2], &a[3]);
    stats(rnd, n_it, &b[0], &b[1], &b[2], &b[3]);
    printf("%s,indep,%d,%d,%d,%d,0,0,%d,%c,%s,%d,%.9e,%.9e,%.9e,%.9e,%.9e,%.9e,%.9e,%.9e\n",
           KNAME[kern], p, nb, ib, size, n_it, tr, init_qr ? "qr" : "random", p,
           a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3]);
    fflush(stdout);
    free(tim); free(res); free(cpu0); free(cpu1); free(rnd);
}

#define AT(i_, j_) (A + ((long)(i_) + (long)(j_) * N) * nn)
#define TT(i_, j_) (Tq + ((long)(i_) + (long)(j_) * N) * tn)

/* qrstep：1列ぶんの更新（列 j の i = K+1..N-1 を順に、または1回）。tim・tile があれば1回ずつ記録する */
static int qr_column(int kern, plasma_enum_t trans, int nb, int ib, int N, int K, int j,
                     double *A, double *Tq, double *W, double *tim, int *tile)
{
    const long nn = (long)nb * nb, tn = (long)ib * nb;
    int n = 0;
    if (kern == K_ORMQR || kern == K_GEQRT) {
        double t0 = omp_get_wtime();
        int info = (kern == K_ORMQR) ? call_kernel(kern, trans, nb, ib, NULL, AT(K, j), AT(K, K), TT(K, K), W)
                                     : call_kernel(kern, trans, nb, ib, AT(K, j), NULL, NULL, TT(K, j), W);
        if (tim) tim[n] = omp_get_wtime() - t0;
        if (tile) tile[n] = K + j * N;
        CHK(info, kern, nb, ib);
        n++;
    } else {
        for (int i = K + 1; i < N; i++) {
            double t0 = omp_get_wtime();
            int info = (kern == K_TSMQR) ? call_kernel(kern, trans, nb, ib, AT(K, j), AT(i, j), AT(i, K), TT(i, K), W)
                                         : call_kernel(kern, trans, nb, ib, AT(K, j), AT(i, j), NULL, TT(i, j), W);
            if (tim) tim[n] = omp_get_wtime() - t0;
            if (tile) tile[n] = i + j * N;
            CHK(info, kern, nb, ib);
            n++;
        }
    }
    return n;
}

static void run_qrstep(int kern, plasma_enum_t trans, char tr, int init_qr, int nb, int ib, int size,
                       int n_it, int p, int K, int check, FILE *raw)
{
    const int N = size / nb;
    if (N < 2) die("qrstep には size / nb >= 2 が要る");
    if (K < 0 || K > N - 2) { fprintf(stderr, "error: -K は 0..%d（N = %d）\n", N - 2, N); exit(EXIT_FAILURE); }
    const long nn = (long)nb * nb, tn = (long)ib * nb;
    const int j0 = (kern == K_ORMQR || kern == K_TSMQR) ? K + 1 : K;   /* 更新する最初の列 */
    const int ncol = N - j0;
    const int per_col = (kern == K_ORMQR || kern == K_GEQRT) ? 1 : N - K - 1;
    const long n_calls = (long)ncol * per_col;
    const long colsz = (long)(N - K) * nn;          /* 1列のうち、行 K..N-1 の大きさ（タイルの並びが列優先なので連続） */
    double *A = xalloc(sizeof(double) * N * N * nn);
    double *B = xalloc(sizeof(double) * N * N * nn); /* 元に戻すための控え（同じ並び） */
    double *Tq = xalloc(sizeof(double) * N * N * tn);
    /* スレッド t の列は j0 + t, j0 + t + p, ...（巡回） */
    const int maxcol = (ncol + p - 1) / p;
    const long maxcalls = (long)maxcol * per_col > 0 ? (long)maxcol * per_col : 1;
    double *tim = malloc(sizeof(double) * p * n_it * maxcalls);
    int *tile = malloc(sizeof(int) * p * maxcalls);
    double *span = malloc(sizeof(double) * p * n_it);
    int *ncalls_t = calloc(p, sizeof(int));
    int *cpu0 = malloc(sizeof(int) * p), *cpu1 = malloc(sizeof(int) * p);
    double *Wp0 = xalloc(sizeof(double) * (nb + nn));
    double *rnd = malloc(sizeof(double) * n_it);
    if (!tim || !tile || !span || !ncalls_t || !cpu0 || !cpu1 || !rnd) die("malloc");
    int nthr = 0;

    /* 行列を作る：タイルごとに決まった種の乱数。列の持ち主が初期化する（first touch）。持ち主のない列はスレッド 0 */
#pragma omp parallel num_threads(p)
    {
        const int t = omp_get_thread_num();
#pragma omp single
        nthr = omp_get_num_threads();
        for (int j = 0; j < N; j++) {
            int own = (j >= j0) ? (j - j0) % p : 0;
            if (own != t) continue;
            for (int i = 0; i < N; i++) {
                rng = 20210604ULL + 7919ULL * (unsigned long long)(i + (long)j * N);
                fill_rand(AT(i, j), nn);
                memset(TT(i, j), 0, sizeof(double) * tn);
            }
            memset(B + (long)j * N * nn, 0, sizeof(double) * N * nn);
        }
    }
    if (nthr != p) { fprintf(stderr, "error: スレッドが %d しか作られない（-p %d）\n", nthr, p); exit(EXIT_FAILURE); }
    if (init_qr && (kern == K_ORMQR || kern == K_TSMQR)) {
        /* K 段目のパネル（本物の geqrt・tsqrt） */
        CHK(plasma_core_dgeqrt(nb, nb, ib, AT(K, K), nb, TT(K, K), ib, Wp0, Wp0 + nb), K_GEQRT, nb, ib);
        if (kern == K_TSMQR)
            for (int i = K + 1; i < N; i++)
                CHK(plasma_core_dtsqrt(nb, nb, ib, AT(K, K), nb, AT(i, K), nb, TT(i, K), ib, Wp0, Wp0 + nb), K_TSQRT, nb, ib);
    } else if (!init_qr) {
        rng = 20210604ULL;
        fill_rand(Tq, (long)N * N * tn);                    /* NoFlush と同じく V・T も乱数のまま */
    }
    /* 控え（列の持ち主が取る） */
#pragma omp parallel num_threads(p)
    {
        const int t = omp_get_thread_num();
        for (int j = j0 + t; j < N; j += p)
            memcpy(B + ((long)K + (long)j * N) * nn, AT(K, j), sizeof(double) * colsz);
    }

#pragma omp parallel num_threads(p)
    {
        const int t = omp_get_thread_num();
        cpu0[t] = sched_getcpu();
        double *W = xalloc(sizeof(double) * (nb + nn));
        memset(W, 0, sizeof(double) * (nb + nn));
        for (int it = -1; it < n_it; it++) {                     /* it = -1 は慣らし（数えない） */
            for (int j = j0 + t; j < N; j += p)                  /* 自分の列を元に戻す（計時の外） */
                memcpy(AT(K, j), B + ((long)K + (long)j * N) * nn, sizeof(double) * colsz);
#pragma omp barrier
            double t0 = omp_get_wtime();
            int n = 0;
            double *mt = (it >= 0) ? tim + ((long)t * n_it + it) * maxcalls : NULL;
            int *mtile = (it == 0) ? tile + (long)t * maxcalls : NULL;
            for (int j = j0 + t; j < N; j += p)
                n += qr_column(kern, trans, nb, ib, N, K, j, A, Tq, W, mt ? mt + n : NULL, mtile ? mtile + n : NULL);
            double sp = omp_get_wtime() - t0;
            if (it >= 0) span[(long)t * n_it + it] = sp;
            ncalls_t[t] = n;
#pragma omp barrier
        }
        cpu1[t] = sched_getcpu();
        free(W);
    }

    print_cpus(cpu0, cpu1, p);
    printf("# qrstep N=%d K=%d first_col=%d n_cols=%d calls_per_col=%d cols_per_thread_max=%d\n",
           N, K, j0, ncol, per_col, maxcol);

    if (check) {
        /* 1) 1スレッドで列を順に流した結果と比べる（A は最後の回の結果のまま） */
        double *R = xalloc(sizeof(double) * N * N * nn);
        memcpy(R, A, sizeof(double) * N * N * nn);
        for (int j = j0; j < N; j++)
            memcpy(R + ((long)K + (long)j * N) * nn, B + ((long)K + (long)j * N) * nn, sizeof(double) * colsz);
        double *Tr = xalloc(sizeof(double) * N * N * tn);
        memcpy(Tr, Tq, sizeof(double) * N * N * tn);
        /* 比べる相手は並列領域の外で流れる。OpenMP 版の OpenBLAS は、並列領域の外では OMP_NUM_THREADS
         * （= p）本で計算を分けることがあり、足し算の順番が変わる（12-01 EPYC で 1e-15 台の差）。
         * 並列領域の中（各スレッドが 1 本で呼ぶ）とそろえるため、ここだけ 1 本にする。
         * KB_SERIAL_OMP=keep で前の動き（診断用） */
        const char *keep = getenv("KB_SERIAL_OMP");
        const int keep_omp = keep && strcmp(keep, "keep") == 0;
        const int omp_save = omp_get_max_threads();
        if (!keep_omp) omp_set_num_threads(1);
        for (int j = j0; j < N; j++) qr_column(kern, trans, nb, ib, N, K, j, R, Tr, Wp0, NULL, NULL);
        omp_set_num_threads(omp_save);
        printf("# check serial_omp_threads=%d\n", keep_omp ? omp_save : 1);
        double d = 0.0, amax = 0.0, dorig = 0.0, dT = 0.0;
        for (int j = j0; j < N; j++)
            for (long e = 0; e < colsz; e++) {
                double a = AT(K, j)[e], r = (R + ((long)K + (long)j * N) * nn)[e], b = (B + ((long)K + (long)j * N) * nn)[e];
                d = fmax(d, fabs(a - r)); amax = fmax(amax, fabs(r)); dorig = fmax(dorig, fabs(a - b));
            }
        for (long e = 0; e < (long)N * N * tn; e++) dT = fmax(dT, fabs(Tq[e] - Tr[e]));
        printf("# check qrstep max_abs_diff_vs_serial=%.3e max_abs_diff_T=%.3e max_abs=%.3e changed_from_input=%.3e\n",
               d, dT, amax, dorig);
        /* 2) dormqr・dtsmqr は直交変換：列ごとの2乗和（dormqr は行 K のタイルだけ）が保たれる */
        if (init_qr && (kern == K_ORMQR || kern == K_TSMQR)) {
            double rel = 0.0;
            const long len = (kern == K_ORMQR) ? nn : colsz;
            for (int j = j0; j < N; j++) {
                double s0 = 0.0, s1 = 0.0;
                for (long e = 0; e < len; e++) {
                    double b = (B + ((long)K + (long)j * N) * nn)[e];
                    s0 += b * b; s1 += AT(K, j)[e] * AT(K, j)[e];
                }
                rel = fmax(rel, fabs(s1 - s0) / s0);
            }
            printf("# check qrstep max_rel_change_colnorm2=%.3e\n", rel);
        }
        free(R); free(Tr);
    }

    if (raw)
        for (int t = 0; t < p; t++)
            for (int it = 0; it < n_it; it++) {
                for (int c = 0; c < ncalls_t[t]; c++)
                    fprintf(raw, "%s,qrstep,%d,%d,%d,%d,%d,%d,%d,%.9e\n", KNAME[kern], p, nb, ib, K, t, it,
                            tile[(long)t * maxcalls + c], tim[((long)t * n_it + it) * maxcalls + c]);
                fprintf(raw, "%s,qrstep,%d,%d,%d,%d,%d,%d,-1,%.9e\n", KNAME[kern], p, nb, ib, K, t, it, span[(long)t * n_it + it]);
            }
    /* 呼び出しの時間を詰め直してまとめる。1回 ＝ スレッドの所要時間の最大 */
    long nall = 0;
    for (int t = 0; t < p; t++)
        for (int it = 0; it < n_it; it++)
            for (int c = 0; c < ncalls_t[t]; c++) tim[nall++] = tim[((long)t * n_it + it) * maxcalls + c];
    if (nall != n_calls * n_it) die("呼び出しの数が合わない");
    for (int it = 0; it < n_it; it++) {
        double m = 0.0;
        for (int t = 0; t < p; t++) m = fmax(m, span[(long)t * n_it + it]);
        rnd[it] = m;
    }
    double a[4], b[4];
    stats(tim, nall, &a[0], &a[1], &a[2], &a[3]);
    stats(rnd, n_it, &b[0], &b[1], &b[2], &b[3]);
    printf("%s,qrstep,%d,%d,%d,%d,%d,%d,%d,%c,%s,%ld,%.9e,%.9e,%.9e,%.9e,%.9e,%.9e,%.9e,%.9e\n",
           KNAME[kern], p, nb, ib, size, K, N, n_it, tr, init_qr ? "qr" : "random", n_calls,
           a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3]);
    fflush(stdout);
    free(A); free(B); free(Tq); free(tim); free(tile); free(span); free(ncalls_t); free(cpu0); free(cpu1);
    free(Wp0); free(rnd);
}
#undef AT
#undef TT

int main(int argc, char **argv)
{
    int kern = -1, nb = 0, ibmin = 0, ibmax = 0, ibstep = 4, size = 4096, n_it = 50;
    char mode = 'B', tr = 'T';
    int init_qr = 1;
    const char *rawpath = NULL;
    int par = 0, p = 32, K = 0, check = 0;                 /* par: 0 = 1コア, 1 = indep, 2 = qrstep */

    int c;
    while ((c = getopt(argc, argv, "k:n:i:I:s:r:m:t:x:o:P:p:K:C")) != -1) {
        switch (c) {
        case 'k':
            for (int k = 0; k < 4; k++) if (strcmp(optarg, KNAME[k]) == 0) kern = k;
            if (kern < 0) die("unknown kernel");
            break;
        case 'n': nb = atoi(optarg); break;
        case 'i': ibmin = ibmax = atoi(optarg); break;
        case 'I':
            if (sscanf(optarg, "%d:%d:%d", &ibmin, &ibmax, &ibstep) != 3) die("-I は IBMIN:IBMAX:STEP");
            break;
        case 's': size = atoi(optarg); break;
        case 'r': n_it = atoi(optarg); break;
        case 'm': mode = optarg[0]; break;
        case 't': tr = optarg[0]; break;
        case 'x':
            if (strcmp(optarg, "qr") == 0) init_qr = 1;
            else if (strcmp(optarg, "random") == 0) init_qr = 0;
            else die("-x は qr か random");
            break;
        case 'o': rawpath = optarg; break;
        case 'P':
            if (strcmp(optarg, "indep") == 0) par = 1;
            else if (strcmp(optarg, "qrstep") == 0) par = 2;
            else die("-P は indep か qrstep");
            break;
        case 'p': p = atoi(optarg); break;
        case 'K': K = atoi(optarg); break;
        case 'C': check = 1; break;
        default: usage();
        }
    }
    if (kern < 0 || nb <= 0 || ibmin <= 0 || ibmax < ibmin || ibstep <= 0 || size <= 0 || n_it <= 0) usage();
    if (mode != 'A' && mode != 'B') die("-m は A か B");
    if (tr != 'T' && tr != 'N') die("-t は T か N");
    if (mode == 'A' && (kern == K_GEQRT || kern == K_TSQRT))
        die("方法 A は DORMQR・DTSMQR だけ（DGEQRT・DTSQRT はタイルを書き換えるため）");
    if ((long)size * size < 3L * nb * nb) die("MAT_SIZE^2 < 3*nb*nb");
    const plasma_enum_t trans = (tr == 'T') ? PlasmaTrans : PlasmaNoTrans;
    const long nn = (long)nb * nb;

    if (par) {                                             /* 並列モード（1コアの処理には入らない） */
        if (mode != 'B') die("並列モードは方法 B だけ");
        if (p <= 0) die("-p は 1 以上");
        FILE *raw = NULL;
        if (rawpath) { raw = fopen(rawpath, "a"); if (!raw) die("cannot open raw file"); }
        enum { NE = 1001 };
        double e[NE];
        for (int i = 0; i < NE; i++) { double t0 = omp_get_wtime(); e[i] = omp_get_wtime() - t0; }
        qsort(e, NE, sizeof(double), cmp_d);
        printf("# wtick=%.3e timer_overhead_median=%.3e kernel=%s par=%s p=%d K=%d trans=%c init=%s "
               "OMP_PLACES=%s OMP_PROC_BIND=%s\n",
               omp_get_wtick(), e[NE / 2], KNAME[kern], par == 1 ? "indep" : "qrstep", p, K, tr,
               init_qr ? "qr" : "random", getenv("OMP_PLACES") ? getenv("OMP_PLACES") : "",
               getenv("OMP_PROC_BIND") ? getenv("OMP_PROC_BIND") : "");
        printf("kernel,mode,p,nb,ib,size,K,N,n_it,trans,init,n_calls,mean,median,min,max,"
               "round_mean,round_median,round_min,round_max\n");
        for (int ib = ibmin; ib <= ibmax && ib <= nb; ib += ibstep) {
            if (par == 1) run_indep(kern, trans, tr, init_qr, nb, ib, size, n_it, p, check, raw);
            else          run_qrstep(kern, trans, tr, init_qr, nb, ib, size, n_it, p, K, check, raw);
        }
        if (raw) fclose(raw);
        return EXIT_SUCCESS;
    }

    /* NoFlush と同じく大きな領域を取り、先頭の3タイルを使う */
    double *A = malloc(sizeof(double) * (long)size * size);
    double *T = malloc(sizeof(double) * nn);          /* ldt = ib（ib <= nb なので足りる） */
    double *W = malloc(sizeof(double) * (nb + nn));    /* tau（nb）＋ work（ib*nb 以下） */
    double *save1 = malloc(sizeof(double) * nn), *save2 = malloc(sizeof(double) * nn);
    double *times = malloc(sizeof(double) * n_it), *sorted = malloc(sizeof(double) * n_it);
    if (!A || !T || !W || !save1 || !save2 || !times || !sorted) die("malloc");
    fill_rand(A, (long)size * size);
    fill_rand(T, nn);
    double *A1 = A, *A2 = A + nn, *V = A + 2 * nn;

    FILE *raw = NULL;
    if (rawpath && mode == 'B') {
        raw = fopen(rawpath, "a");
        if (!raw) die("cannot open raw file");
    }

    /* 時計の細かさと、空の区間を計ったときの時間（中央値） */
    {
        enum { NE = 1001 };
        double e[NE];
        for (int i = 0; i < NE; i++) { double t0 = omp_get_wtime(); e[i] = omp_get_wtime() - t0; }
        qsort(e, NE, sizeof(double), cmp_d);
        printf("# wtick=%.3e timer_overhead_median=%.3e kernel=%s mode=%c trans=%c init=%s\n",
               omp_get_wtick(), e[NE / 2], KNAME[kern], mode, tr, init_qr ? "qr" : "random");
    }
    printf("kernel,nb,ib,size,n_it,mode,trans,init,mean,median,min,max\n");

    for (int ib = ibmin; ib <= ibmax && ib <= nb; ib += ibstep) {
        /* 入力を作り直す（ib ごとに同じ乱数から） */
        rng = 20210604ULL;
        fill_rand(A1, nn); fill_rand(A2, nn); fill_rand(V, nn); fill_rand(T, nn);
        if (init_qr) {
            if (kern == K_ORMQR) {
                plasma_core_dgeqrt(nb, nb, ib, V, nb, T, ib, W, W + nb);
            } else if (kern == K_TSQRT) {
                plasma_core_dgeqrt(nb, nb, ib, A1, nb, T, ib, W, W + nb);   /* A1 を上三角に */
            } else if (kern == K_TSMQR) {
                double *R = save1;                                          /* 一時的に使う */
                fill_rand(R, nn);
                plasma_core_dgeqrt(nb, nb, ib, R, nb, T, ib, W, W + nb);
                plasma_core_dtsqrt(nb, nb, ib, R, nb, V, nb, T, ib, W, W + nb);
            }
        }
        /* 元に戻すための控え（計時の外） */
        double *tgt1 = (kern == K_ORMQR) ? A2 : A1;                       /* 書き換わるタイル */
        double *tgt2 = (kern == K_TSQRT || kern == K_TSMQR) ? A2 : NULL;
        memcpy(save1, tgt1, sizeof(double) * nn);
        if (tgt2) memcpy(save2, tgt2, sizeof(double) * nn);

#define CALL() do { int info_ = 0;                                                              \
        switch (kern) {                                                                         \
        case K_GEQRT: info_ = plasma_core_dgeqrt(nb, nb, ib, A1, nb, T, ib, W, W + nb); break;  \
        case K_TSQRT: info_ = plasma_core_dtsqrt(nb, nb, ib, A1, nb, A2, nb, T, ib, W, W + nb); break; \
        case K_ORMQR: info_ = plasma_core_dormqr(PlasmaLeft, trans, nb, nb, nb, ib, V, nb, T, ib, A2, nb, W, nb); break; \
        case K_TSMQR: info_ = plasma_core_dtsmqr(PlasmaLeft, trans, nb, nb, nb, nb, nb, ib, A1, nb, A2, nb, V, nb, T, ib, W, ib); break; \
        }                                                                                       \
        if (info_ != 0) { fprintf(stderr, "error: %s info=%d nb=%d ib=%d\n", KNAME[kern], info_, nb, ib); exit(EXIT_FAILURE); } \
    } while (0)
#define RESTORE() do { memcpy(tgt1, save1, sizeof(double) * nn);              \
                       if (tgt2) memcpy(tgt2, save2, sizeof(double) * nn); } while (0)

        double mean, med, mn, mx;
        if (mode == 'A') {
            double t0 = omp_get_wtime();
            for (int it = 0; it < n_it; it++) CALL();
            mean = med = mn = mx = (omp_get_wtime() - t0) / n_it;
        } else {
            RESTORE(); CALL();                                   /* 慣らしの1回（数えない） */
            double sum = 0.0;
            for (int it = 0; it < n_it; it++) {
                RESTORE();
                double t0 = omp_get_wtime();
                CALL();
                times[it] = omp_get_wtime() - t0;
                sum += times[it];
            }
            memcpy(sorted, times, sizeof(double) * n_it);
            qsort(sorted, n_it, sizeof(double), cmp_d);
            mean = sum / n_it;
            med = (n_it % 2) ? sorted[n_it / 2] : 0.5 * (sorted[n_it / 2 - 1] + sorted[n_it / 2]);
            mn = sorted[0]; mx = sorted[n_it - 1];
            if (raw)
                for (int it = 0; it < n_it; it++)
                    fprintf(raw, "%s,%d,%d,%c,%c,%s,%d,%.9e\n", KNAME[kern], nb, ib, mode, tr,
                            init_qr ? "qr" : "random", it, times[it]);
        }
        printf("%s,%d,%d,%d,%d,%c,%c,%s,%.9e,%.9e,%.9e,%.9e\n", KNAME[kern], nb, ib, size, n_it,
               mode, tr, init_qr ? "qr" : "random", mean, med, mn, mx);
        fflush(stdout);
    }
    if (raw) fclose(raw);
    free(A); free(T); free(W); free(save1); free(save2); free(times); free(sorted);
    return EXIT_SUCCESS;
}

/*
 * kernel_bench.c — タイル QR の4つのカーネル（DGEQRT・DTSQRT・DORMQR・DTSMQR）を
 * 1コアで単体計測する（NoFlush の拡張。2026-11-30）。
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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <omp.h>
#include <plasma_core_blas.h>

enum { K_GEQRT, K_TSQRT, K_ORMQR, K_TSMQR };
static const char *KNAME[] = { "dgeqrt", "dtsqrt", "dormqr", "dtsmqr" };

/* 乱数（決まった種。スレッドを使わない） */
static unsigned long long rng = 20210604ULL;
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
        "                    [-s MAT_SIZE=4096] [-r N_IT=50] [-m B|A] [-t T|N] [-x qr|random] [-o raw.csv]\n");
    exit(EXIT_FAILURE);
}

int main(int argc, char **argv)
{
    int kern = -1, nb = 0, ibmin = 0, ibmax = 0, ibstep = 4, size = 4096, n_it = 50;
    char mode = 'B', tr = 'T';
    int init_qr = 1;
    const char *rawpath = NULL;

    int c;
    while ((c = getopt(argc, argv, "k:n:i:I:s:r:m:t:x:o:")) != -1) {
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

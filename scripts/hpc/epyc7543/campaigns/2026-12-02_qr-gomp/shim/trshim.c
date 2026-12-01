/*
 * trshim.c — タイル QR の4つのカーネルの1回ごとの時刻を記録する（LD_PRELOAD。2026-12-02）
 *
 * 横取りするもの（PLASMA 548e0bd のシグネチャ。include/plasma_core_blas_d.h）：
 *   plasma_core_dgeqrt・plasma_core_dtsqrt・plasma_core_dormqr・plasma_core_dtsmqr
 *   これらは libplasma_core_blas.so の中のタスク（plasma_core_omp_*._omp_fn.0）から PLT 経由で呼ばれる
 *   （objdump -d で call <plasma_core_dtsmqr@plt> を確かめる。0_check.sh）。dlsym(RTLD_NEXT) で本物を呼ぶ。
 *   plasma_core_dtsqrt は中で plasma_core_dtsmqr を呼ぶ（これも PLT 経由）。入れ子の呼び出しは depth=1 で残す。
 *   タスクとして数えるのは depth=0 だけ。
 *   omp_get_wtime も横取りして、計時区間の開始・終わりの時刻を残す（obshim と同じ方法。obshim と一緒に
 *   LD_PRELOAD してもよい。どちらも RTLD_NEXT で次を呼ぶので鎖になる）。
 *
 * 記録（1回 32 バイト）：開始・終了の CLOCK_MONOTONIC [ns]、カーネル、m・n・k・aux、スレッドの番号（shim が
 *   最初に見た順）、CPU（sched_getcpu、開始時）、depth。
 *     geqrt：m, n            （aux 0）
 *     tsqrt：m（A2 の行）, n  （aux 0）
 *     ormqr：m, n, k
 *     tsmqr：m=m2, n=n1, k, aux=m1
 *   バッファは最初に mmap（MAP_POPULATE）で確保して触っておき、スレッドは 1024 件ずつ切り出して使う
 *   （計時区間の中でページフォルトを起こさない。共有の数を触るのは 1024 件に1回）。
 *
 * 環境変数：
 *   TRSHIM_OUT     出力の接頭辞（既定 trshim）。<OUT>.bin（記録）と <OUT>.json（集計・時刻・スレッドの表）
 *   TRSHIM_MAXREC  確保する件数（既定 1048576 ＝ 32 MB）。足りないと dropped が数えられる
 *
 * <OUT>.bin の形：見出し 64 バイト（"TRSHIM01"、レコードの大きさ、件数、mono0）＋ レコード（順不同）
 *   struct { u64 t0, t1; u16 m, n, k, aux, thr, cpu; u8 kern, depth; u8 pad[2]; }  kern は 1..4（0 は空き）
 *
 * ビルド：gcc -O2 -Wall -fPIC -shared -o trshim.so trshim.c -ldl -lpthread
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define CHUNK 1024
#define MAXTHR 1024
#define MAXSTAMP 64
#define NK 4
static const char *KNAME[NK + 1] = {"", "dgeqrt", "dtsqrt", "dormqr", "dtsmqr"};
enum { K_GEQRT = 1, K_TSQRT, K_ORMQR, K_TSMQR };

typedef struct {
    uint64_t t0, t1;
    uint16_t m, n, k, aux, thr, cpu;
    uint8_t kern, depth;
    uint8_t pad[2];
} rec_t;
_Static_assert(sizeof(rec_t) == 32, "rec_t");

typedef struct {
    int idx, tid, omp_tid, cpu0;
    rec_t *cur, *end;
    int depth;
    uint64_t n[NK + 1][2];      /* [kern][depth0, depth>=1] */
    uint64_t ns[NK + 1];        /* depth0 の時間の合計 */
} __attribute__((aligned(64))) thr_t;

typedef int (*geqrt_t)(int, int, int, double *, int, double *, int, double *, double *);
typedef int (*tsqrt_t)(int, int, int, double *, int, double *, int, double *, int, double *, double *);
typedef int (*ormqr_t)(int, int, int, int, int, int, const double *, int, const double *, int,
                       double *, int, double *, int);
typedef int (*tsmqr_t)(int, int, int, int, int, int, int, int, double *, int, double *, int,
                       const double *, int, const double *, int, double *, int);
static geqrt_t real_geqrt;
static tsqrt_t real_tsqrt;
static ormqr_t real_ormqr;
static tsmqr_t real_tsmqr;
static double (*real_wtime)(void);
static int (*real_omp_tnum)(void);

static rec_t *pool;
static size_t maxrec;
static atomic_size_t pool_next;
static atomic_ullong dropped;
static thr_t *threads[MAXTHR];
static atomic_int nthreads;
static uint64_t stamp_mono[MAXSTAMP];
static double stamp_wtime[MAXSTAMP];
static atomic_int nstamp;
static uint64_t mono0;
static const char *outp = "trshim";
static atomic_int inited;
static __thread thr_t *me;

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

static void tr_init(void) {
    int z = 0;
    if (!atomic_compare_exchange_strong(&inited, &z, 1)) {
        while (atomic_load(&inited) != 2) sched_yield();
        return;
    }
    const char *o = getenv("TRSHIM_OUT");
    if (o && *o) outp = o;
    const char *mr = getenv("TRSHIM_MAXREC");
    maxrec = mr ? strtoull(mr, NULL, 10) : (1u << 20);
    if (maxrec < CHUNK) maxrec = CHUNK;
    maxrec = (maxrec + CHUNK - 1) / CHUNK * CHUNK;
    void *p = mmap(NULL, maxrec * sizeof(rec_t), PROT_READ | PROT_WRITE,
                   MAP_PRIVATE | MAP_ANONYMOUS | MAP_POPULATE, -1, 0);
    if (p == MAP_FAILED) { perror("trshim mmap"); abort(); }
    memset(p, 0, maxrec * sizeof(rec_t));   /* MAP_POPULATE が効かない場合も確実に触る */
    pool = p;
    real_geqrt = (geqrt_t)dlsym(RTLD_NEXT, "plasma_core_dgeqrt");
    real_tsqrt = (tsqrt_t)dlsym(RTLD_NEXT, "plasma_core_dtsqrt");
    real_ormqr = (ormqr_t)dlsym(RTLD_NEXT, "plasma_core_dormqr");
    real_tsmqr = (tsmqr_t)dlsym(RTLD_NEXT, "plasma_core_dtsmqr");
    real_wtime = (double (*)(void))dlsym(RTLD_NEXT, "omp_get_wtime");
    real_omp_tnum = (int (*)(void))dlsym(RTLD_DEFAULT, "omp_get_thread_num");
    mono0 = now_ns();
    atomic_store(&inited, 2);
}
__attribute__((constructor)) static void tr_ctor(void) { tr_init(); }
#define ENSURE() do { if (atomic_load_explicit(&inited, memory_order_acquire) != 2) tr_init(); } while (0)

static thr_t *self(void) {
    if (!me) {
        thr_t *t = aligned_alloc(64, sizeof(thr_t));
        memset(t, 0, sizeof(*t));
        t->tid = (int)syscall(SYS_gettid);
        t->omp_tid = real_omp_tnum ? real_omp_tnum() : -1;
        t->cpu0 = sched_getcpu();
        t->idx = atomic_fetch_add(&nthreads, 1);
        if (t->idx < MAXTHR) threads[t->idx] = t;
        me = t;
    }
    return me;
}

static inline rec_t *slot(thr_t *t) {
    if (t->cur == t->end) {
        size_t i = atomic_fetch_add(&pool_next, CHUNK);
        if (i + CHUNK > maxrec) { atomic_fetch_add(&dropped, 1); return NULL; }
        t->cur = pool + i;
        t->end = t->cur + CHUNK;
    }
    return t->cur++;
}

/* 前後を包む。BODY の中で本物を呼んで ret に入れる */
#define WRAP(KID, M, N, K, AUX, BODY)                                        \
    ENSURE();                                                                \
    thr_t *t = self();                                                       \
    int d = t->depth++;                                                      \
    int cpu = sched_getcpu();                                                \
    uint64_t t0 = now_ns();                                                  \
    int ret;                                                                 \
    BODY;                                                                    \
    uint64_t t1 = now_ns();                                                  \
    t->depth--;                                                              \
    t->n[KID][d ? 1 : 0]++;                                                  \
    if (!d) t->ns[KID] += t1 - t0;                                           \
    rec_t *r = slot(t);                                                      \
    if (r) {                                                                 \
        r->t0 = t0; r->t1 = t1;                                              \
        r->m = (uint16_t)(M); r->n = (uint16_t)(N); r->k = (uint16_t)(K);    \
        r->aux = (uint16_t)(AUX); r->thr = (uint16_t)t->idx;                 \
        r->cpu = (uint16_t)cpu; r->depth = (uint8_t)(d > 255 ? 255 : d);     \
        atomic_signal_fence(memory_order_release);                           \
        r->kern = (KID);                                                     \
    }                                                                        \
    return ret;

int plasma_core_dgeqrt(int m, int n, int ib, double *A, int lda, double *T, int ldt,
                       double *tau, double *work) {
    WRAP(K_GEQRT, m, n, 0, 0, ret = real_geqrt(m, n, ib, A, lda, T, ldt, tau, work))
}

int plasma_core_dtsqrt(int m, int n, int ib, double *A1, int lda1, double *A2, int lda2,
                       double *T, int ldt, double *tau, double *work) {
    WRAP(K_TSQRT, m, n, 0, 0, ret = real_tsqrt(m, n, ib, A1, lda1, A2, lda2, T, ldt, tau, work))
}

int plasma_core_dormqr(int side, int trans, int m, int n, int k, int ib,
                       const double *A, int lda, const double *T, int ldt,
                       double *C, int ldc, double *work, int ldwork) {
    WRAP(K_ORMQR, m, n, k, 0,
         ret = real_ormqr(side, trans, m, n, k, ib, A, lda, T, ldt, C, ldc, work, ldwork))
}

int plasma_core_dtsmqr(int side, int trans, int m1, int n1, int m2, int n2, int k, int ib,
                       double *A1, int lda1, double *A2, int lda2,
                       const double *V, int ldv, const double *T, int ldt,
                       double *work, int ldwork) {
    WRAP(K_TSMQR, m2, n1, k, m1,
         ret = real_tsmqr(side, trans, m1, n1, m2, n2, k, ib, A1, lda1, A2, lda2, V, ldv, T, ldt,
                          work, ldwork))
}

double omp_get_wtime(void) {
    ENSURE();
    double w = real_wtime ? real_wtime() : (double)now_ns() * 1e-9;
    int i = atomic_fetch_add(&nstamp, 1);
    if (i < MAXSTAMP) { stamp_mono[i] = now_ns(); stamp_wtime[i] = w; }
    return w;
}

__attribute__((destructor)) static void tr_fini(void) {
    if (atomic_load(&inited) != 2) return;
    size_t used = atomic_load(&pool_next);
    if (used > maxrec) used = maxrec;
    int nt = atomic_load(&nthreads); if (nt > MAXTHR) nt = MAXTHR;
    int ns = atomic_load(&nstamp); if (ns > MAXSTAMP) ns = MAXSTAMP;
    char path[4096];

    /* 記録：空き（kern == 0）を飛ばして書く */
    uint64_t nrec = 0;
    for (size_t i = 0; i < used; i++) nrec += pool[i].kern != 0;
    snprintf(path, sizeof(path), "%s.bin", outp);
    FILE *f = fopen(path, "wb");
    if (f) {
        char hdr[64] = "TRSHIM01";
        uint64_t rs = sizeof(rec_t);
        memcpy(hdr + 8, &rs, 8); memcpy(hdr + 16, &nrec, 8); memcpy(hdr + 24, &mono0, 8);
        fwrite(hdr, 1, 64, f);
        for (size_t i = 0; i < used; i++) if (pool[i].kern) fwrite(&pool[i], sizeof(rec_t), 1, f);
        fclose(f);
    } else perror("trshim: .bin");

    /* 集計（区間 = stamp 0〜1 の中で始まった depth 0 の数も） */
    uint64_t n[NK + 1][2] = {{0}}, tns[NK + 1] = {0}, nin[NK + 1] = {0};
    uint64_t s0 = ns >= 2 ? stamp_mono[0] : 0, s1 = ns >= 2 ? stamp_mono[1] : 0;
    for (int j = 0; j < nt; j++)
        for (int k = 1; k <= NK; k++) { n[k][0] += threads[j]->n[k][0]; n[k][1] += threads[j]->n[k][1]; tns[k] += threads[j]->ns[k]; }
    for (size_t i = 0; i < used; i++)
        if (pool[i].kern && !pool[i].depth && pool[i].t0 >= s0 && pool[i].t0 <= s1) nin[pool[i].kern]++;
    snprintf(path, sizeof(path), "%s.json", outp);
    f = fopen(path, "w");
    if (!f) { perror("trshim: .json"); return; }
    fprintf(f, "{\"pid\":%d,\"mono0\":%llu,\"maxrec\":%zu,\"nrec\":%llu,\"dropped\":%llu,\"threads_seen\":%d,"
               "\"found\":{\"dgeqrt\":%d,\"dtsqrt\":%d,\"dormqr\":%d,\"dtsmqr\":%d,\"omp_get_wtime\":%d},\n",
            (int)getpid(), (unsigned long long)mono0, maxrec, (unsigned long long)nrec,
            (unsigned long long)atomic_load(&dropped), nt,
            real_geqrt != NULL, real_tsqrt != NULL, real_ormqr != NULL, real_tsmqr != NULL, real_wtime != NULL);
    fprintf(f, " \"stamps\":[");
    for (int i = 0; i < ns; i++)
        fprintf(f, "%s{\"i\":%d,\"wtime\":%.9f,\"mono_ns\":%llu}", i ? "," : "", i, stamp_wtime[i],
                (unsigned long long)stamp_mono[i]);
    fprintf(f, "],\n \"kernels\":{");
    for (int k = 1; k <= NK; k++)
        fprintf(f, "%s\"%s\":{\"n\":%llu,\"n_nested\":%llu,\"n_in_window\":%llu,\"sum_ns\":%llu}", k > 1 ? "," : "",
                KNAME[k], (unsigned long long)n[k][0], (unsigned long long)n[k][1],
                (unsigned long long)nin[k], (unsigned long long)tns[k]);
    fprintf(f, "},\n \"threads\":[");
    for (int j = 0; j < nt; j++)
        fprintf(f, "%s{\"thr\":%d,\"tid\":%d,\"omp\":%d,\"cpu0\":%d}", j ? "," : "", threads[j]->idx,
                threads[j]->tid, threads[j]->omp_tid, threads[j]->cpu0);
    fprintf(f, "]}\n");
    fclose(f);
}

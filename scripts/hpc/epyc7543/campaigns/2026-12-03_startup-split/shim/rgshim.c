/*
 * rgshim.c — plasmatest の計時区間の「始め」を、OpenMP の並列領域ごとに分けて記録する LD_PRELOAD の shim（下書き、2026-12-02）。
 *
 * 横取りするもの（libplasma から PLT 経由で呼ばれることを objdump -R で確認済み：GOMP_parallel@GOMP_4.0、omp_get_wtime@OMP_2.0）
 *   1. GOMP_parallel(fn, data, num_threads, flags)
 *        主スレッドが入った時刻・出た時刻と、各スレッドが fn に入った時刻・出た時刻（スレッド番号ごと）を記録する。
 *        plasma_dgeqrf の中では ①plasma_workspace_create の 1 つ目（スレッドの生成）②2 つ目（各スレッドの最初の malloc）
 *        ③分解（dge2desc・dgeqrf・ddesc2ge）の順に呼ばれる。
 *   2. omp_get_wtime()
 *        呼ばれた時刻（CLOCK_MONOTONIC）と getrusage(RUSAGE_SELF) を stamp として残す（obshim と同じ方法）。
 *        RGSHIM_WARM が設定されていれば、最初の呼び出し（＝計時の開始の直前）で、計時の前に並列領域を 1 回流す：
 *          thr       … 空の並列領域（スレッドの生成を区間の外に出す）
 *          thrmalloc … 各スレッドが malloc(RGSHIM_MALLOC_BYTES) に 1 バイト書いて free（glibc のスレッドごとの arena の生成も外に出す）
 *        この並列領域も記録する（warm = 1）。
 *
 * 環境変数：RGSHIM_OUT（出力の JSON Lines。必須）、RGSHIM_WARM（none｜thr｜thrmalloc、既定 none）、RGSHIM_MALLOC_BYTES（既定 65536）
 * 出力：{"type":"meta",...}、{"type":"stamp",...}×n、{"type":"region",...}×n（thr_in_us・thr_out_us は主スレッドが入った時刻からの µs）
 * ビルド：gcc -O2 -shared -fPIC -o rgshim.so rgshim.c -ldl
 * obshim・trshim とは一緒に使わない（どれも omp_get_wtime を横取りする）。
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#define MAXREG 64
#define MAXTHR 1024
#define MAXSTAMP 64

typedef struct {
    uint64_t enter, exit;
    unsigned req;   /* num_threads の引数（0 は既定） */
    int nstamp;     /* この領域の前に記録された stamp の数（0 なら計時の前、1 なら区間の中） */
    int warm;
    uint64_t in[MAXTHR], out[MAXTHR];
} region_t;

typedef struct {
    double wtime;
    uint64_t mono;
    long minflt, majflt, nvcsw, nivcsw;
} stamp_t;

typedef struct {
    void (*fn)(void *);
    void *data;
    region_t *r;
} tramp_t;

static void (*real_parallel)(void (*)(void *), void *, unsigned, unsigned);
static double (*real_wtime)(void);
static int (*real_thread_num)(void);
static region_t *regs;
static int nreg;
static stamp_t stamps[MAXSTAMP];
static int nstamp;
static int warm_mode;   /* 0 none, 1 thr, 2 thrmalloc */
static int warm_done;
static size_t malloc_bytes = 65536;

static inline uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

__attribute__((constructor)) static void init(void) {
    real_parallel = dlsym(RTLD_NEXT, "GOMP_parallel");
    real_wtime = dlsym(RTLD_NEXT, "omp_get_wtime");
    real_thread_num = dlsym(RTLD_NEXT, "omp_get_thread_num");
    regs = calloc(MAXREG, sizeof(region_t));
    const char *w = getenv("RGSHIM_WARM");
    warm_mode = (w && !strcmp(w, "thr")) ? 1 : (w && !strcmp(w, "thrmalloc")) ? 2 : 0;
    const char *mb = getenv("RGSHIM_MALLOC_BYTES");
    if (mb) malloc_bytes = (size_t)strtoull(mb, NULL, 10);
}

static void tramp(void *p) {
    tramp_t *t = (tramp_t *)p;
    uint64_t a = now_ns();
    int id = real_thread_num ? real_thread_num() : 0;
    if (t->fn) t->fn(t->data);
    uint64_t b = now_ns();
    if (id >= 0 && id < MAXTHR) { t->r->in[id] = a; t->r->out[id] = b; }
}

static void do_parallel(void (*fn)(void *), void *data, unsigned nt, unsigned flags, int warm) {
    if (!real_parallel) real_parallel = dlsym(RTLD_NEXT, "GOMP_parallel");
    if (nreg >= MAXREG) { real_parallel(fn, data, nt, flags); return; }
    region_t *r = &regs[nreg++];
    r->req = nt; r->nstamp = nstamp; r->warm = warm;
    tramp_t t = {fn, data, r};
    r->enter = now_ns();
    real_parallel(tramp, &t, nt, flags);
    r->exit = now_ns();
}

void GOMP_parallel(void (*fn)(void *), void *data, unsigned num_threads, unsigned flags) {
    do_parallel(fn, data, num_threads, flags, 0);
}

static void warm_fn(void *p) {
    (void)p;
    if (warm_mode == 2) {
        volatile char *q = malloc(malloc_bytes);
        if (q) { q[0] = 1; free((void *)q); }
    }
}

double omp_get_wtime(void) {
    if (nstamp == 0 && warm_mode && !warm_done) {
        warm_done = 1;
        do_parallel(warm_fn, NULL, 0, 0, 1);
    }
    double w = real_wtime ? real_wtime() : (double)now_ns() * 1e-9;
    if (nstamp < MAXSTAMP) {
        stamp_t *s = &stamps[nstamp];
        struct rusage ru;
        getrusage(RUSAGE_SELF, &ru);
        s->wtime = w; s->mono = now_ns();
        s->minflt = ru.ru_minflt; s->majflt = ru.ru_majflt; s->nvcsw = ru.ru_nvcsw; s->nivcsw = ru.ru_nivcsw;
    }
    nstamp++;
    return w;
}

__attribute__((destructor)) static void fini(void) {
    const char *path = getenv("RGSHIM_OUT");
    if (!path) return;
    FILE *f = fopen(path, "w");
    if (!f) return;
    fprintf(f, "{\"type\":\"meta\",\"pid\":%d,\"warm\":\"%s\",\"malloc_bytes\":%zu,\"nstamp\":%d,\"nreg\":%d,"
               "\"found_parallel\":%d,\"found_wtime\":%d}\n",
            (int)getpid(), warm_mode == 1 ? "thr" : warm_mode == 2 ? "thrmalloc" : "none", malloc_bytes, nstamp, nreg,
            real_parallel != NULL, real_wtime != NULL);
    for (int i = 0; i < nstamp && i < MAXSTAMP; i++) {
        stamp_t *s = &stamps[i];
        fprintf(f, "{\"type\":\"stamp\",\"i\":%d,\"wtime\":%.9f,\"mono_ns\":%llu,\"minflt\":%ld,\"majflt\":%ld,"
                   "\"nvcsw\":%ld,\"nivcsw\":%ld}\n",
                i, s->wtime, (unsigned long long)s->mono, s->minflt, s->majflt, s->nvcsw, s->nivcsw);
    }
    for (int i = 0; i < nreg; i++) {
        region_t *r = &regs[i];
        int n = 0;
        for (int k = 0; k < MAXTHR; k++) if (r->in[k]) n = k + 1;
        fprintf(f, "{\"type\":\"region\",\"i\":%d,\"warm\":%d,\"after_stamps\":%d,\"req\":%u,\"enter_ns\":%llu,\"exit_ns\":%llu,"
                   "\"nthr\":%d,\"thr_in_us\":[", i, r->warm, r->nstamp, r->req,
                (unsigned long long)r->enter, (unsigned long long)r->exit, n);
        for (int k = 0; k < n; k++)
            fprintf(f, "%s%.1f", k ? "," : "", r->in[k] ? (double)(int64_t)(r->in[k] - r->enter) / 1e3 : -1.0);
        fprintf(f, "],\"thr_out_us\":[");
        for (int k = 0; k < n; k++)
            fprintf(f, "%s%.1f", k ? "," : "", r->out[k] ? (double)(int64_t)(r->out[k] - r->enter) / 1e3 : -1.0);
        fprintf(f, "]}\n");
    }
    fclose(f);
}

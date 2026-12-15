// Times the blocks of one llama-server request, from its arrival to its first token.
// Loaded into an unchanged llama-server with LD_PRELOAD (load_llamacpp.sh does it
// when TTFT_TRACE=1), for run.sh --m ttft-detail.
//
//   gcc -O2 -shared -fPIC -o ttft_trace.so ttft_trace.c -ldl
//
// It wraps the functions at the edges of the blocks:
//   recv                         the request arrives (found by its X-TTFT-Id header)
//   llama_process                a batch of the prompt is submitted (a prompt can take several)
//   hipLaunchKernel, hipGraphLaunch   work handed to the GPU
//   hipStreamSynchronize         the CPU waits for the GPU
//   llama_state_seq_get_data_ext the server saves a context checkpoint during the prompt
//   common_sampler_sample        the first token is picked
//   send                         the first chunk with "choices" leaves
// For each request it appends one line to $TTFT_TRACE_FILE: the columns in HEADER.
// Times are in ms, all from this machine's CLOCK_MONOTONIC.
//
// One request at a time per server: the state below is for the request in progress.
// Needs at least 2 output tokens: the line is written when the second is sampled, so
// that neither the GPU timer readout nor the file write is inside the measured time.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <time.h>

#define HEADER "id\treceive\tprefill_cpu\tcheckpoint\tgpu_wait\tsample\tsend\tserver_total\tgpu_total\thip_launch\tlaunches\tbatches\n"
#define MAX_BATCHES 64

typedef struct { uint32_t x, y, z; } dim3;
enum { IDLE, RECEIVED, PREFILL, SAMPLED, SENT };

static atomic_int phase = IDLE;
static char id[64];
static int64_t t_recv, t_prefill, t_sample, t_sampled, t_sent;       // ns
static _Atomic int64_t wait_ns, launch_ns, ckpt_ns;
static atomic_int launches;
static int batches, timed;                  // timed: batches with a start and an end event
static __thread int in_ckpt;                // a wait inside a checkpoint counts as gpu_wait, not checkpoint
static __thread int64_t ckpt_wait_ns;
static void *_Atomic stream;                // llama.cpp's compute stream, from its launches
static void *ev[MAX_BATCHES][2];

static int64_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000LL + t.tv_nsec;
}

static void *next_sym(const char *name) {
    void *p = dlsym(RTLD_NEXT, name);
    if (!p) { fprintf(stderr, "ttft_trace: no %s\n", name); abort(); }
    return p;
}
#define REAL(ret, name, ...) \
    static ret (*real)(__VA_ARGS__); \
    if (!real) real = (ret (*)(__VA_ARGS__))next_sym(name)

// ---- the request arrives ----------------------------------------------------
ssize_t recv(int fd, void *buf, size_t len, int flags) {
    REAL(ssize_t, "recv", int, void *, size_t, int);
    ssize_t n = real(fd, buf, len, flags);
    if (n <= 0 || (flags & MSG_PEEK)) return n;
    int64_t t = now();
    static const char key[] = "X-TTFT-Id: ";
    const char *p = memmem(buf, n, key, sizeof key - 1);
    if (p) {
        const char *end = (const char *)buf + n;
        size_t k = 0;
        for (p += sizeof key - 1; p < end && *p > ' ' && k < sizeof id - 1; p++) id[k++] = *p;
        id[k] = 0;
        t_recv = t;
        wait_ns = launch_ns = ckpt_ns = 0;
        launches = 0;
        batches = timed = 0;
        atomic_store(&phase, RECEIVED);
    }
    return n;
}

// ---- prefill ----------------------------------------------------------------
// GPU time of each batch: an event on the compute stream before and after its work.
static bool gpu_mark(int i, int end) {
    static int (*create)(void **, unsigned);
    static int (*record)(void *, void *);
    if (!create) {
        create = (int (*)(void **, unsigned))next_sym("hipEventCreateWithFlags");
        record = (int (*)(void *, void *))next_sym("hipEventRecord");
    }
    void *s = atomic_load(&stream);
    if (!s || i >= MAX_BATCHES) return false;
    if (!ev[i][end] && create(&ev[i][end], 0) != 0) { ev[i][end] = NULL; return false; }
    return record(ev[i][end], s) == 0;
}

int32_t llama_process(void *ctx, int type, void *batch) {
    REAL(int32_t, "llama_process", void *, int, void *);
    int ph = atomic_load(&phase);
    if (ph != RECEIVED && ph != PREFILL) return real(ctx, type, batch);
    if (ph == RECEIVED) {
        t_prefill = now();
        atomic_store(&phase, PREFILL);
    }
    static int use_events = -1;
    if (use_events < 0) use_events = !getenv("TTFT_TRACE_NO_GPU");
    int i = batches++;
    bool ok = use_events && gpu_mark(i, 0);
    int32_t r = real(ctx, type, batch);
    if (ok && gpu_mark(i, 1)) timed++;
    return r;
}

int hipLaunchKernel(const void *f, dim3 grid, dim3 block, void **args, size_t shared, void *s) {
    REAL(int, "hipLaunchKernel", const void *, dim3, dim3, void **, size_t, void *);
    if (atomic_load_explicit(&phase, memory_order_relaxed) != PREFILL) {
        if (!atomic_load_explicit(&stream, memory_order_relaxed) && s) atomic_store(&stream, s);
        return real(f, grid, block, args, shared, s);
    }
    int64_t t = now();
    int r = real(f, grid, block, args, shared, s);
    atomic_fetch_add(&launch_ns, now() - t);
    atomic_fetch_add(&launches, 1);
    if (s) atomic_store(&stream, s);
    return r;
}

int hipGraphLaunch(void *graph, void *s) {
    REAL(int, "hipGraphLaunch", void *, void *);
    if (atomic_load(&phase) != PREFILL) return real(graph, s);
    int64_t t = now();
    int r = real(graph, s);
    atomic_fetch_add(&launch_ns, now() - t);
    atomic_fetch_add(&launches, 1);
    return r;
}

int hipStreamSynchronize(void *s) {
    REAL(int, "hipStreamSynchronize", void *);
    if (atomic_load(&phase) != PREFILL) return real(s);
    int64_t t = now();
    int r = real(s);
    t = now() - t;
    atomic_fetch_add(&wait_ns, t);
    if (in_ckpt) ckpt_wait_ns += t;
    return r;
}

size_t llama_state_seq_get_data_ext(void *ctx, uint8_t *dst, size_t size, int32_t seq, uint32_t flags) {
    REAL(size_t, "llama_state_seq_get_data_ext", void *, uint8_t *, size_t, int32_t, uint32_t);
    if (atomic_load(&phase) != PREFILL) return real(ctx, dst, size, seq, flags);
    in_ckpt = 1;
    ckpt_wait_ns = 0;
    int64_t t = now();
    size_t r = real(ctx, dst, size, seq, flags);
    atomic_fetch_add(&ckpt_ns, now() - t - ckpt_wait_ns);
    in_ckpt = 0;
    return r;
}

// ---- the first token --------------------------------------------------------
static void write_line(void) {
    static FILE *out;
    if (!out) {
        const char *path = getenv("TTFT_TRACE_FILE");
        out = path ? fopen(path, "w") : stderr;
        if (!out) { perror("ttft_trace: TTFT_TRACE_FILE"); abort(); }
        fputs(HEADER, out);
    }
    // -1: not measured (the first request has no known stream yet, or events failed).
    double gpu = -1;
    if (timed == batches && timed > 0) {
        static int (*elapsed)(float *, void *, void *);
        if (!elapsed) elapsed = (int (*)(float *, void *, void *))next_sym("hipEventElapsedTime");
        gpu = 0;
        for (int i = 0; i < timed; i++) {
            float ms;
            if (elapsed(&ms, ev[i][0], ev[i][1]) != 0) { gpu = -1; break; }
            gpu += ms;
        }
    }
    double ms = 1e-6;
    int64_t prefill = t_sample - t_prefill - wait_ns - ckpt_ns;
    fprintf(out, "%s\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%d\t%d\n", id,
            (t_prefill - t_recv) * ms, prefill * ms, ckpt_ns * ms, wait_ns * ms,
            (t_sampled - t_sample) * ms, (t_sent - t_sampled) * ms, (t_sent - t_recv) * ms,
            gpu, launch_ns * ms, launches, batches);
    fflush(out);
}

// llama_token common_sampler_sample(common_sampler *, llama_context *, int, bool)
int32_t _Z21common_sampler_sampleP14common_samplerP13llama_contextib(void *smpl, void *ctx, int idx, bool grammar_first) {
    REAL(int32_t, "_Z21common_sampler_sampleP14common_samplerP13llama_contextib", void *, void *, int, bool);
    int ph = atomic_load(&phase);
    if (ph == SENT) {                       // the second token: the first one is out
        write_line();
        atomic_store(&phase, IDLE);
    }
    if (ph != PREFILL) return real(smpl, ctx, idx, grammar_first);
    t_sample = now();
    int32_t r = real(smpl, ctx, idx, grammar_first);
    t_sampled = now();
    atomic_store(&phase, SAMPLED);
    return r;
}

ssize_t send(int fd, const void *buf, size_t len, int flags) {
    REAL(ssize_t, "send", int, const void *, size_t, int);
    ssize_t n = real(fd, buf, len, flags);
    if (n > 0 && atomic_load(&phase) == SAMPLED && memmem(buf, n, "\"choices\"", 9)) {
        t_sent = now();
        atomic_store(&phase, SENT);
    }
    return n;
}

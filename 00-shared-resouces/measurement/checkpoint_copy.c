// Changes how llama-server copies its context checkpoint from the GPU to the CPU.
// Loaded with LD_PRELOAD after ttft_trace.so, by proof-run.sh. Everything outside the
// checkpoint is untouched. $COPY_MODE_FILE holds the mode, read at every checkpoint:
//   pageable     llama.cpp as it is: copy into normal memory
//   same-stream  as pageable, but on the stream that computes
//   pinned-each  into pinned memory, on the compute stream, wait after every copy
//                (what the vgpu-proxy daemon does)
//   pinned-once  into pinned memory, wait once after the last copy
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PER_THREAD ((void *)2)          // hipStreamPerThread: llama.cpp copies on it
#define TO_HOST 2                       // hipMemcpyDeviceToHost
#define PINNED_SIZE (256u << 20)        // a checkpoint is about 20 MB
#define MAX_COPIES 4096

#define REAL(ret, name, ...) \
    static ret (*real)(__VA_ARGS__); \
    if (!real) real = (ret (*)(__VA_ARGS__))dlsym(RTLD_NEXT, name)

typedef struct { uint32_t x, y, z; } dim3;
enum { PAGEABLE, SAME_STREAM, PINNED_EACH, PINNED_ONCE };
static const char *const NAMES[] = {"pageable", "same-stream", "pinned-each", "pinned-once"};

static int mode;
static __thread int in_checkpoint;
static void *compute;                   // the compute stream, learned from the launches
static char *pinned;
static size_t used;
static struct { void *dst; size_t offset, size; } waiting[MAX_COPIES];   // pinned-once
static int n_waiting;

static void fail(const char *why) { fprintf(stderr, "checkpoint_copy: %s\n", why); abort(); }

int hipLaunchKernel(const void *f, dim3 grid, dim3 block, void **args, size_t shared, void *s) {
    REAL(int, "hipLaunchKernel", const void *, dim3, dim3, void **, size_t, void *);
    if (s && s != PER_THREAD) compute = s;
    return real(f, grid, block, args, shared, s);
}

int hipGraphLaunch(void *graph, void *s) {
    REAL(int, "hipGraphLaunch", void *, void *);
    if (s && s != PER_THREAD) compute = s;
    return real(graph, s);
}

int hipStreamSynchronize(void *s) {
    REAL(int, "hipStreamSynchronize", void *);
    if (!in_checkpoint || s != PER_THREAD) return real(s);
    int r = real(mode == SAME_STREAM ? compute : s);
    for (int i = 0; i < n_waiting; i++) memcpy(waiting[i].dst, pinned + waiting[i].offset, waiting[i].size);
    n_waiting = 0;
    used = 0;
    return r;
}

int hipMemcpyAsync(void *dst, const void *src, size_t size, int kind, void *s) {
    REAL(int, "hipMemcpyAsync", void *, const void *, size_t, int, void *);
    if (!in_checkpoint || s != PER_THREAD || kind != TO_HOST || mode == PAGEABLE)
        return real(dst, src, size, kind, s);
    if (mode == SAME_STREAM) return real(dst, src, size, kind, compute);
    if (used + size > PINNED_SIZE || n_waiting == MAX_COPIES) fail("the checkpoint is too large");
    if (mode == PINNED_EACH) {
        // The wait skips ttft_trace.so, so it counts as checkpoint and not as gpu_wait:
        // with vgpu-proxy it happens inside the copy call too.
        static int (*wait)(void *);
        if (!wait) wait = (int (*)(void *))dlsym(RTLD_NEXT, "hipStreamSynchronize");
        int r = real(pinned, src, size, kind, compute);
        if (!r) r = wait(compute);
        memcpy(dst, pinned, size);
        return r;
    }
    waiting[n_waiting].dst = dst;
    waiting[n_waiting].offset = used;
    waiting[n_waiting++].size = size;
    int r = real(pinned + used, src, size, kind, s);
    used += (size + 63) & ~(size_t)63;
    return r;
}

static void read_mode(void) {
    char name[32] = "";
    const char *path = getenv("COPY_MODE_FILE");
    FILE *f = path ? fopen(path, "r") : NULL;
    if (!f || fscanf(f, "%31s", name) != 1) fail("cannot read COPY_MODE_FILE");
    fclose(f);
    for (mode = 0; mode < 4; mode++) if (!strcmp(name, NAMES[mode])) return;
    fail("unknown mode");
}

size_t llama_state_seq_get_data_ext(void *ctx, uint8_t *dst, size_t size, int32_t seq, uint32_t flags) {
    REAL(size_t, "llama_state_seq_get_data_ext", void *, uint8_t *, size_t, int32_t, uint32_t);
    read_mode();
    if (!pinned) {
        int (*host_malloc)(void **, size_t, unsigned) = (int (*)(void **, size_t, unsigned))dlsym(RTLD_DEFAULT, "hipHostMalloc");
        if (!host_malloc || host_malloc((void **)&pinned, PINNED_SIZE, 0)) fail("no pinned memory");
    }
    if (!compute) fail("no compute stream seen");
    in_checkpoint = 1;
    size_t r = real(ctx, dst, size, seq, flags);
    in_checkpoint = 0;
    return r;
}

// SPDX-License-Identifier: GPL-3.0-or-later
// Camera-style 4:2:0 sampling under refusals, with VMG_SAFE_ALLOC=1 VMG_YCBCR_TXN=1 (and VMG_YCBCR_BUDGET_MB when set).
// Two surfaces change every frame and are sampled in one command buffer as 500 and 540 (one surface both ways). Each
// checked step (wrapper, staging, lock, map, pool copy, view: vmg_fail_step) and, on the vgpu mock, each CREATE_BO
// fails in turn in its own child process, during three frames. A crash fails; a frame that completes without error
// must hold the right values (llvmpipe; the mock runs no jobs); after the failures two more frames must complete,
// right, without error.
// `camfail pool`: the budget (VMG_YCBCR_BUDGET_MB=1) with ten 256x256 surfaces alive: pool bytes never above 1 MiB,
// every frame right; more copies needed at once than fit: the frame errs; after release all are freed.
// Usage: VMG_SAFE_ALLOC=1 VMG_YCBCR_TXN=1 camfail [pool]   (llvmpipe; VMG_DRIVER=panfrost VGPU_BACKEND=mock: refusals too)
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <math.h>
#include <objc/message.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

id<MTLDevice> TSMtlCreateDevice(void);
unsigned vgpu_mock_fail_bo(unsigned first, unsigned count);
unsigned vmg_fail_step(unsigned step);
typedef struct {
    int64_t textures, ycbcr_copies, ycbcr_bytes, staging_bytes, staging_peak, fences;
    uint32_t pool_owned, pool_idle;
    uint64_t pool_bytes;
} vmg_res_counters;
void vmg_res_counters_get(void *dev, vmg_res_counters *out);
extern char **environ;

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void kn(texture2d<float> t [[texture(0)]], device float4 *o [[buffer(0)]], constant uint2 &n [[buffer(1)]],\n"
    "               uint2 p [[thread_position_in_grid]]) {\n"
    "  constexpr sampler s(filter::nearest);\n"
    "  if (p.x < n.x && p.y < n.y) o[p.y * n.x + p.x] = t.sample(s, (float2(p) + 0.5) / float2(n)); }\n";

static bool g_mock;
static id<MTLComputePipelineState> g_ps;

static IOSurfaceRef surface(int w, int h) {
    int cw = w / 2, ch = h / 2, ybpr = (w + 63) & ~63, cbpr = (2 * cw + 63) & ~63;
    NSDictionary *p0 = @{ (id)kIOSurfacePlaneWidth: @(w), (id)kIOSurfacePlaneHeight: @(h), (id)kIOSurfacePlaneBytesPerElement: @1,
                          (id)kIOSurfacePlaneBytesPerRow: @(ybpr), (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @(ybpr * h) };
    NSDictionary *p1 = @{ (id)kIOSurfacePlaneWidth: @(cw), (id)kIOSurfacePlaneHeight: @(ch), (id)kIOSurfacePlaneBytesPerElement: @2,
                          (id)kIOSurfacePlaneBytesPerRow: @(cbpr), (id)kIOSurfacePlaneOffset: @(ybpr * h),
                          (id)kIOSurfacePlaneSize: @(cbpr * ch) };
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfacePixelFormat: @((uint32_t)'420f'), (id)kIOSurfaceAllocSize: @(ybpr * h + cbpr * ch), (id)kIOSurfacePlaneInfo: @[ p0, p1 ] });
}

// Frame f's contents (the seed moves at the unlock).
static void paint(IOSurfaceRef s, unsigned f) {
    IOSurfaceLock(s, 0, NULL);
    int w = (int)IOSurfaceGetWidth(s), h = (int)IOSurfaceGetHeight(s);
    size_t ybpr = IOSurfaceGetBytesPerRowOfPlane(s, 0), cbpr = IOSurfaceGetBytesPerRowOfPlane(s, 1);
    uint8_t *y = IOSurfaceGetBaseAddressOfPlane(s, 0), *c = IOSurfaceGetBaseAddressOfPlane(s, 1);
    for (int j = 0; j < h; j++)
        for (int i = 0; i < w; i++) y[j * ybpr + i] = (uint8_t)(16 + (37 * i + 11 * j + 29 * f) % 220);
    for (int j = 0; j < h / 2; j++)
        for (int i = 0; i < w / 2; i++) {
            c[j * cbpr + 2 * i] = (uint8_t)(16 + (53 * i + 29 * j + 7 * f) % 225);
            c[j * cbpr + 2 * i + 1] = (uint8_t)(240 - (41 * i + 17 * j + 13 * f) % 225);
        }
    IOSurfaceUnlock(s, 0, NULL);
}

// Texel (x, y) of format 540 (Cr, Y, Cb) or 500 (BT.601 full range), sampled nearest at the texel centre, as the M4 does.
static void expect(IOSurfaceRef s, unsigned format, int x, int y, float o[4]) {
    size_t ybpr = IOSurfaceGetBytesPerRowOfPlane(s, 0), cbpr = IOSurfaceGetBytesPerRowOfPlane(s, 1);
    const uint8_t *yp = IOSurfaceGetBaseAddressOfPlane(s, 0), *cp = IOSurfaceGetBaseAddressOfPlane(s, 1);
    int cw = (int)IOSurfaceGetWidthOfPlane(s, 1), ch = (int)IOSurfaceGetHeightOfPlane(s, 1);
    int xi = x & 1 ? x / 2 : x / 2 - 1, yi = y & 1 ? y / 2 : y / 2 - 1, wx = x & 1 ? 3 : 1, wy = y & 1 ? 3 : 1;
    int x0 = MAX(xi, 0), x1 = MIN(xi + 1, cw - 1), y0 = MAX(yi, 0), y1 = MIN(yi + 1, ch - 1);
    float c[2];
    for (int k = 0; k < 2; k++) {
        const uint8_t *r0 = cp + y0 * cbpr + k, *r1 = cp + y1 * cbpr + k;
        c[k] = (float)((wy * (wx * r0[2 * x0] + (4 - wx) * r0[2 * x1]) + (4 - wy) * (wx * r1[2 * x0] + (4 - wx) * r1[2 * x1]) + 8) >> 4);
    }
    float Y = yp[y * ybpr + x];
    if (format == 540) {
        o[0] = c[1] / 255; o[1] = Y / 255; o[2] = c[0] / 255; o[3] = 1;
        return;
    }
    float u = 255.0f / 256 * (c[0] - 128), v = 255.0f / 256 * (c[1] - 128);
    float rgb[3] = { Y + 1.402f * v, Y - 0.344136f * u - 0.714136f * v, Y + 1.772f * u };
    for (int i = 0; i < 3; i++) o[i] = fminf(fmaxf(rgb[i] / 255, 0), 1);
    o[3] = 1;
}

static bool right(IOSurfaceRef s, unsigned format, const float *got, int w, int h) {
    if (g_mock) return true;
    IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
    bool ok = true;
    for (int y = 0; y < h && ok; y++)
        for (int x = 0; x < w && ok; x++) {
            float e[4];
            expect(s, format, x, y, e);
            for (int k = 0; k < 4; k++) ok = ok && fabsf(got[4 * (y * w + x) + k] - e[k]) * 255 <= (format == 540 ? 0.01f : 1.5f);
        }
    IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
    return ok;
}

static void encode(id<MTLCommandBuffer> cb, id<MTLTexture> t, id<MTLBuffer> o, int w, int h) {
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:g_ps];
    [e setTexture:t atIndex:0];
    [e setBuffer:o offset:0 atIndex:0];
    uint32_t n[2] = { (uint32_t)w, (uint32_t)h };
    [e setBytes:n length:8 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
}

static id<MTLTexture> wrap(id<MTLDevice> dev, IOSurfaceRef s, MTLPixelFormat format) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:IOSurfaceGetWidth(s)
                                                                                  height:IOSurfaceGetHeight(s) mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:td iosurface:s plane:0];
}

enum { W = 64, H = 48 };

// One frame: both surfaces repainted, sampled as 500, 540 and 540 again in one command buffer. 1: completed and right;
// 0: completed with an error; -1: completed without error but wrong (never allowed).
static int frame(id<MTLDevice> dev, id<MTLCommandQueue> q, IOSurfaceRef a, IOSurfaceRef b, unsigned f) {
    paint(a, f);
    paint(b, f + 100);
    // new wrappers each frame, as CVMetalTextureCache makes them; a refused one is nil (a legal unbound slot)
    id<MTLTexture> ta = wrap(dev, a, 500), ta2 = wrap(dev, a, 540), tb = wrap(dev, b, 540);
    id<MTLBuffer> o[3];
    for (int i = 0; i < 3; i++) o[i] = [dev newBufferWithLength:W * H * 16 options:MTLResourceStorageModeShared];
    if (!o[0] || !o[1] || !o[2]) return 0;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    encode(cb, ta, o[0], W, H);
    encode(cb, ta2, o[1], W, H);
    encode(cb, tb, o[2], W, H);
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted || cb.error) return 0;
    if (!ta || !ta2 || !tb) return 0;   // nothing to check: what ran had no texture
    bool ok = right(a, 500, o[0].contents, W, H) && right(a, 540, o[1].contents, W, H) && right(b, 540, o[2].contents, W, H);
    return ok ? 1 : -1;
}

static id<MTLDevice> setup(id<MTLCommandQueue> *q) {
    id<MTLDevice> dev = TSMtlCreateDevice();
    if (!dev) return nil;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    g_ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"kn"] error:&err];
    *q = [dev newCommandQueue];
    return g_ps && *q ? dev : nil;
}

// Child: step (or CREATE_BO when bo) k of the three middle frames fails. Exit 0 fine, 3 setup refused, 4 a frame
// claimed success with wrong values, 1 the frames after the failures did not recover.
static int child(unsigned k, bool bo) {
    @autoreleasepool {
        id<MTLCommandQueue> q;
        id<MTLDevice> dev = setup(&q);
        if (!dev) return 3;
        IOSurfaceRef a = surface(W, H), b = surface(W, H);
        if (frame(dev, q, a, b, 0) != 1) return 1;
        unsigned before = bo ? vgpu_mock_fail_bo(0, 0) : vmg_fail_step(0);
        if (k) { if (bo) vgpu_mock_fail_bo(before + k, 1); else vmg_fail_step(k); }
        bool bad = false;
        for (unsigned f = 1; f <= 3; f++) bad |= frame(dev, q, a, b, f) < 0;
        unsigned after = bo ? vgpu_mock_fail_bo(0, 0) : vmg_fail_step(0);
        bool ok = true;
        for (unsigned f = 4; f <= 5; f++) ok = frame(dev, q, a, b, f) == 1 && ok;
        if (!k) dprintf(3, "%u\n", after - before);
        CFRelease(a);
        CFRelease(b);
        return bad ? 4 : ok ? 0 : 1;
    }
}

static int run(const char *argv0, bool bo) {
    int failed = 0;
    unsigned total = 0;
    for (unsigned k = 0; k == 0 || k <= total; k++) {
        char ks[16];
        snprintf(ks, sizeof ks, "%u", k);
        char *args[] = { (char *)argv0, bo ? "bo" : "step", ks, NULL };
        int fds[2];
        pipe(fds);
        posix_spawn_file_actions_t fa;
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_adddup2(&fa, fds[1], 3);
        pid_t pid;
        if (posix_spawn(&pid, argv0, &fa, NULL, args, environ)) return 1;
        posix_spawn_file_actions_destroy(&fa);
        close(fds[1]);
        char buf[32] = {0};
        read(fds[0], buf, sizeof buf - 1);
        close(fds[0]);
        int st;
        waitpid(pid, &st, 0);
        bool ok = WIFEXITED(st) && (WEXITSTATUS(st) == 0 || (k && WEXITSTATUS(st) == 3));
        if (!ok) {
            failed++;
            printf("%s %u fails: %s %d\n", bo ? "CREATE_BO" : "step", k, WIFSIGNALED(st) ? "signal" : "exit",
                   WIFSIGNALED(st) ? WTERMSIG(st) : WEXITSTATUS(st));
        }
        if (k == 0) {
            if (!ok) break;
            total = (unsigned)atoi(buf);
        }
    }
    printf("camfail: %u %s in three frames, each failed in turn: %d failed\n", total,
           bo ? "CREATE_BO calls" : "checked steps", failed);
    return failed;
}

static int pool(void) {
    @autoreleasepool {
        id<MTLCommandQueue> q;
        id<MTLDevice> dev = setup(&q);
        if (!dev) return 1;
        void *v = ((void *(*)(id, SEL))objc_msgSend)(dev, sel_registerName("vmg"));
        enum { N = 10, S = 256 };   // 256 KiB a copy: four fit in 1 MiB
        IOSurfaceRef s[N];
        id<MTLTexture> t[N];
        id<MTLBuffer> o = [dev newBufferWithLength:S * S * 16 options:MTLResourceStorageModeShared],
                      o2 = [dev newBufferWithLength:S * S * 16 options:MTLResourceStorageModeShared];
        vmg_res_counters c0, c;
        vmg_res_counters_get(v, &c0);
        int bad = 0;
        @autoreleasepool {   // everything that holds the textures, drained before the count
        for (int i = 0; i < N; i++) {
            s[i] = surface(S, S);
            paint(s[i], (unsigned)i);
            t[i] = wrap(dev, s[i], 540);
        }
        for (int round = 0; round < 3; round++)
            for (int i = 0; i < N; i++) @autoreleasepool {   // command buffers keep their textures until drained
                if (round == 2) paint(s[i], (unsigned)(i + 50));
                id<MTLCommandBuffer> cb = [q commandBuffer];
                encode(cb, t[i], o, S, S);
                [cb commit];
                [cb waitUntilCompleted];
                vmg_res_counters_get(v, &c);
                if (cb.error || !right(s[i], 540, o.contents, S, S) || c.pool_bytes > (1u << 20)) {
                    bad++;
                    printf("pool: round %d surface %d: %s, pool %llu KiB\n", round, i, cb.error ? "error" : "wrong or over budget",
                           (unsigned long long)c.pool_bytes >> 10);
                }
            }
        // another size while the pool is full of copies owned by live textures (the camera's preview, then a photo):
        // they give way
        @autoreleasepool {
            enum { L = 512 };   // 1 MiB: the whole budget
            IOSurfaceRef ls = surface(L, L);
            paint(ls, 300);
            id<MTLTexture> lt = wrap(dev, ls, 540);
            id<MTLBuffer> lo = [dev newBufferWithLength:L * L * 16 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            encode(cb, lt, lo, L, L);
            [cb commit];
            [cb waitUntilCompleted];
            vmg_res_counters_get(v, &c);
            if (cb.error || !right(ls, 540, lo.contents, L, L) || c.pool_bytes > (1u << 20)) {
                bad++;
                printf("pool: 512x512 with the pool full of 256x256: %s, pool %llu KiB\n",
                       cb.error ? "error" : "wrong or over budget", (unsigned long long)c.pool_bytes >> 10);
            }
            lt = nil;
            CFRelease(ls);
        }
        // more copies at once in one command buffer than fit: 4 x 256 KiB fit, so ask for five
        @autoreleasepool {
            IOSurfaceRef big[5];
            id<MTLTexture> bt[5];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            for (int i = 0; i < 5; i++) {
                big[i] = surface(S, S);
                paint(big[i], (unsigned)(200 + i));
                bt[i] = wrap(dev, big[i], 500);
                encode(cb, bt[i], i ? o2 : o, S, S);
            }
            [cb commit];
            [cb waitUntilCompleted];
            vmg_res_counters_get(v, &c);
            if (!cb.error || c.pool_bytes > (1u << 20)) {
                bad++;
                printf("pool: five copies at once in 1 MiB: %s, pool %llu KiB\n", cb.error ? "error" : "no error",
                       (unsigned long long)c.pool_bytes >> 10);
            }
            for (int i = 0; i < 5; i++) { bt[i] = nil; CFRelease(big[i]); }
        }
        // one surface and seed as 500, then (that texture gone, its copy idle) as 540: never the 500 copy again
        for (int f = 0; f < 2; f++) @autoreleasepool {
            id<MTLTexture> x = wrap(dev, s[0], f ? 540 : 500);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            encode(cb, x, o, S, S);
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error || !right(s[0], f ? 540 : 500, o.contents, S, S)) {
                bad++;
                printf("pool: surface 0 as %d after %d: %s\n", f ? 540 : 500, f ? 500 : 540, cb.error ? "error" : "wrong");
            }
        }
        for (int i = 0; i < N; i++) { t[i] = nil; CFRelease(s[i]); }
        }
        // released textures go on the GPU queue; then a flush more than a second later frees the idle copies
        usleep(1100000);
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [cb commit];
            [cb waitUntilCompleted];
        }
        vmg_res_counters_get(v, &c);
        if (c.pool_bytes || c.textures != c0.textures) {
            bad++;
            printf("pool: after release %llu KiB still pooled, %lld textures (%lld before)\n", (unsigned long long)c.pool_bytes >> 10,
                   (long long)c.textures, (long long)c0.textures);
        }
        printf("pool: %s\n", bad ? "FAILED" : "budget kept, every frame right, all freed");
        return bad != 0;
    }
}

// `camfail stream` (VMG_YCBCR_BUDGET_MB=1, or unset: no cap): a camera-like stream. Eight 256x256 surfaces from a fixed pool, each kept
// wrapped as long as it lives (CoreVideo's texture cache), repainted at each use, 300 frames with three command buffers
// in flight; then the stream changes size (512x512, one copy fills the budget). Copies are owned only by command
// buffers still in flight (none once all have completed), no texture keeps a copy of its own, the pool stays within
// the budget (without one: at most one copy more than in flight, of each size), and every frame is right.
static int stream(void) {
    @autoreleasepool {
        id<MTLCommandQueue> q;
        id<MTLDevice> dev = setup(&q);
        if (!dev) return 1;
        void *v = ((void *(*)(id, SEL))objc_msgSend)(dev, sel_registerName("vmg"));
        int bad = 0;
        const char *mb = getenv("VMG_YCBCR_BUDGET_MB");
        unsigned long long budget = mb ? strtoull(mb, NULL, 10) << 20 : 0;
        vmg_res_counters c;
        for (int phase = 0; phase < 2; phase++) @autoreleasepool {
            const int S = phase ? 512 : 256, K = phase ? 4 : 8, F = phase ? 60 : 300, D = phase ? 1 : 3;
            IOSurfaceRef s[8];
            id<MTLTexture> t[8];
            for (int i = 0; i < K; i++) { s[i] = surface(S, S); t[i] = wrap(dev, s[i], 540); }
            vmg_res_counters_get(v, &c);
            unsigned long long cap = budget ? budget : c.pool_bytes + (unsigned long long)(D + 1) * S * S * 4;
            id<MTLBuffer> o[3];
            for (int i = 0; i < 3; i++) o[i] = [dev newBufferWithLength:(NSUInteger)S * S * 16 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> fl[3] = {nil, nil, nil};
            int src[3] = {0, 0, 0};
            for (int f = 0; f <= F + D; f++) @autoreleasepool {
                int k = f % D;
                if (fl[k]) {   // the oldest in flight
                    [fl[k] waitUntilCompleted];
                    vmg_res_counters_get(v, &c);
                    bool ok = !fl[k].error && right(s[src[k]], 540, o[k].contents, S, S);
                    if (!ok || c.pool_owned > (unsigned)D - 1 || c.ycbcr_copies || c.pool_bytes > cap) {
                        if (bad++ < 5)
                            printf("stream: %dx%d frame %d: %s, %u owned with %d in flight, %u own copies, pool %llu KiB\n",
                                   S, S, f - D, fl[k].error ? "error" : ok ? "right" : "wrong", c.pool_owned, D - 1,
                                   (unsigned)c.ycbcr_copies, (unsigned long long)c.pool_bytes >> 10);
                    }
                    fl[k] = nil;
                }
                if (f >= F) continue;
                int i = f % K;
                paint(s[i], (unsigned)f);
                src[k] = i;
                fl[k] = [q commandBuffer];
                encode(fl[k], t[i], o[k], S, S);
                [fl[k] commit];
            }
            vmg_res_counters_get(v, &c);
            if (c.pool_owned) {
                bad++;
                printf("stream: %dx%d: %u copies still owned with nothing in flight\n", S, S, c.pool_owned);
            }
            for (int i = 0; i < K; i++) { t[i] = nil; CFRelease(s[i]); }
        }
        vmg_res_counters_get(v, &c);
        printf("stream: %s (pool %llu KiB, %u idle)\n", bad ? "FAILED" : "copies returned after every frame, every frame right",
               (unsigned long long)c.pool_bytes >> 10, c.pool_idle);
        return bad != 0;
    }
}

int main(int argc, char **argv) {
    g_mock = getenv("VGPU_BACKEND") && !strcmp(getenv("VGPU_BACKEND"), "mock");
    if (argc == 3 && (!strcmp(argv[1], "step") || !strcmp(argv[1], "bo"))) {
        alarm(60);
        return child((unsigned)atoi(argv[2]), !strcmp(argv[1], "bo"));
    }
    if (argc == 2 && !strcmp(argv[1], "pool")) return pool();
    if (argc == 2 && !strcmp(argv[1], "stream")) return stream();
    int failed = run(argv[0], false);
    if (g_mock) failed += run(argv[0], true);
    printf("%s\n", failed ? "camfail: FAILED" : "camfail: all passed");
    return failed != 0;
}

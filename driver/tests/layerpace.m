// SPDX-License-Identifier: GPL-3.0-or-later
// VMG_LAYER_INFLIGHT (metal/VMLayer.m): with 2, a layer holding two presented drawables whose command buffers are not
// done makes nextDrawable wait (1 s at most); once one of them completes, the next drawable comes at once. Without the
// switch nothing waits.
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

id<MTLDevice> TSMtlCreateDevice(void);

static double now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

// Nothing drawn: only the present matters here (and llvmpipe on this Mac crashes drawing, see ca and bounds).
static id<MTLCommandBuffer> present(id<MTLCommandQueue> q, id<CAMetalDrawable> d) {
    id<MTLCommandBuffer> cb = [q commandBuffer];
    [cb presentDrawable:d];
    return cb;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        bool on = argc > 1;
        if (on) setenv("VMG_LAYER_INFLIGHT", "2", 1);
        id<MTLDevice> dev = TSMtlCreateDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(64, 64);
        id<MTLCommandBuffer> a = present(q, [layer nextDrawable]);
        id<MTLCommandBuffer> b = present(q, [layer nextDrawable]);
        double t0 = now();
        id<CAMetalDrawable> c = [layer nextDrawable];
        double held = now() - t0;
        [a commit];
        [a waitUntilCompleted];
        t0 = now();
        id<CAMetalDrawable> d = [layer nextDrawable];
        double after = now() - t0;
        [b commit];
        printf("layerpace %s: third drawable after %.0f ms with two in flight, next after %.0f ms once one completed (%s, %s)\n",
               on ? "VMG_LAYER_INFLIGHT=2" : "off", held * 1e3, after * 1e3, c ? "got" : "nil", d ? "got" : "nil");
        bool ok = c && d && after < 0.3 && (on ? held > 0.8 : held < 0.3);
        printf("layerpace: %s\n", ok ? "ok" : "FAILED");
        return ok ? 0 : 1;
    }
}

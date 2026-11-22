// SPDX-License-Identifier: GPL-3.0-or-later
// A pass drawn at a fraction of its size (VMG_PASS_SCALE=fluidity::=0.5) in Mercury's shape: draw A blends a field into
// a memoryless RG32F attachment 1, draw B reads it back ([[color(1)]]) and writes attachment 0 (BGRA8, stored), a hard
// edge halfway across and gradients elsewhere. The same pass is drawn at full size and scaled; the two readbacks must agree
// away from the edge, and the edge may differ only within two pixels of it. Also: an explicit scissor, a pass that
// loads (never scaled, identical to full size), and a pipeline whose names do not match (never scaled).
// Usage: passscale   (runs itself with and without the switch; llvmpipe, VMG_DRIVER unset)
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; float2 uv; };\n"
    "struct Two { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; };\n"
    "namespace fluidity {\n"
    "vertex V vs(uint v [[vertex_id]]) { float2 p = float2((v << 1) & 2, v & 2); V o; o.pos = float4(p * 2 - 1, 0, 1); o.uv = p; return o; }\n"
    "fragment Two field(V in [[stage_in]]) { Two o; o.c0 = float4(0); o.c1 = float4(in.uv, 0, 0); return o; }\n"
    "fragment Two shade(V in [[stage_in]], float4 s [[color(1)]]) { Two o; float edge = s.x > 0.5 ? 1.0 : 0.0;\n"
    "  o.c0 = float4(s.x, s.y, edge, 1); o.c1 = s; return o; }\n"
    "}\n"
    "vertex V vs_other(uint v [[vertex_id]]) { float2 p = float2((v << 1) & 2, v & 2); V o; o.pos = float4(p * 2 - 1, 0, 1); o.uv = p; return o; }\n"
    "fragment Two field_other(V in [[stage_in]]) { Two o; o.c0 = float4(0); o.c1 = float4(in.uv, 0, 0); return o; }\n"
    "fragment Two shade_other(V in [[stage_in]], float4 s [[color(1)]]) { Two o; float edge = s.x > 0.5 ? 1.0 : 0.0;\n"
    "  o.c0 = float4(s.x, s.y, edge, 1); o.c1 = s; return o; }\n";

enum { W = 256, H = 256 };

static id<MTLRenderPipelineState> makePipe(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *vs, NSString *fs, int only, BOOL addBlend) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:vs];
    d.fragmentFunction = [lib newFunctionWithName:fs];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    d.colorAttachments[1].pixelFormat = MTLPixelFormatRG32Float;
    for (int i = 0; i < 2; i++) d.colorAttachments[i].writeMask = i == only ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
    if (addBlend) {
        d.colorAttachments[1].blendingEnabled = YES;
        d.colorAttachments[1].sourceRGBBlendFactor = d.colorAttachments[1].sourceAlphaBlendFactor = MTLBlendFactorOne;
        d.colorAttachments[1].destinationRGBBlendFactor = d.colorAttachments[1].destinationAlphaBlendFactor = MTLBlendFactorZero;
    }
    NSError *e = nil;
    id<MTLRenderPipelineState> p = [dev newRenderPipelineStateWithDescriptor:d error:&e];
    if (!p) { fprintf(stderr, "pipeline %s/%s: %s\n", vs.UTF8String, fs.UTF8String, e.description.UTF8String); exit(2); }
    return p;
}

// mode: 0 plain, 1 explicit scissor, 2 the pass loads attachment 0, 3 pipelines that do not match the prefix
static void draw(const char *out, int mode) {
    id<MTLDevice> dev = TSMtlCreateDevice();
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    if (!lib) { fprintf(stderr, "library: %s\n", err.description.UTF8String); exit(2); }
    BOOL other = mode == 3;
    id<MTLRenderPipelineState> pa = makePipe(dev, lib, other ? @"vs_other" : @"fluidity::vs", other ? @"field_other" : @"fluidity::field", 1, YES);
    id<MTLRenderPipelineState> pb = makePipe(dev, lib, other ? @"vs_other" : @"fluidity::vs", other ? @"shade_other" : @"fluidity::shade", 0, NO);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
    id<MTLTexture> t0 = [dev newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatRG32Float; td.storageMode = MTLStorageModeMemoryless;
    id<MTLTexture> t1 = [dev newTextureWithDescriptor:td];
    id<MTLCommandQueue> q = [dev newCommandQueue];
    if (mode == 2) {   // fill attachment 0 first so the loading pass has something to keep
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = t0;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.25, 0.5, 0.75, 1);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> cb = [q commandBuffer];
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
    }
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t0;
    rp.colorAttachments[0].loadAction = mode == 2 ? MTLLoadActionLoad : MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[1].texture = t1;
    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
    rp.colorAttachments[1].clearColor = MTLClearColorMake(0, 0, 0, 0);
    rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pa];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e setRenderPipelineState:pb];
    if (mode == 1) [e setScissorRect:(MTLScissorRect){ 64, 40, 128, 150 }];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "command buffer failed: %s\n", cb.error.description.UTF8String); exit(2); }
    static uint8_t px[W * H * 4];
    [t0 getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    FILE *f = fopen(out, "wb");
    fwrite(px, 1, sizeof px, f);
    fclose(f);
}

static uint8_t *load(const char *path) {
    uint8_t *b = malloc(W * H * 4);
    FILE *f = fopen(path, "rb");
    if (!f || fread(b, 1, W * H * 4, f) != W * H * 4) { fprintf(stderr, "cannot read %s\n", path); exit(2); }
    fclose(f);
    return b;
}

static int scaledLines(const char *log) {
    char cmd[512];
    snprintf(cmd, sizeof cmd, "grep -c ' scaled 1 ' %s", log);
    FILE *p = popen(cmd, "r");
    int n = 0;
    if (p) { if (fscanf(p, "%d", &n) != 1) n = 0; pclose(p); }
    return n;
}

static int fails;
static void check(int ok, const char *what) { printf("%-70s %s\n", what, ok ? "ok" : "FAIL"); if (!ok) fails++; }

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 4 && !strcmp(argv[1], "draw")) { draw(argv[2], atoi(argv[3])); return 0; }
        const char *names[] = { "plain", "scissor", "loads", "no match" };
        for (int mode = 0; mode < 4; mode++) {
            char cmd[1024];
            snprintf(cmd, sizeof cmd, "VMG_TRACE_FRAME=0 '%s' draw /tmp/ps-full.bin %d 2>/tmp/ps-full.log", argv[0], mode);
            if (system(cmd)) { printf("full-size run failed (mode %d)\n", mode); return 1; }
            snprintf(cmd, sizeof cmd, "VMG_PASS_SCALE=fluidity::=0.5 VMG_TRACE_FRAME=0 '%s' draw /tmp/ps-half.bin %d 2>/tmp/ps-half.log", argv[0], mode);
            if (system(cmd)) { printf("scaled run failed (mode %d)\n", mode); return 1; }
            uint8_t *a = load("/tmp/ps-full.bin"), *b = load("/tmp/ps-half.bin");
            unsigned scaled = (unsigned)scaledLines("/tmp/ps-half.log"), fullScaled = (unsigned)scaledLines("/tmp/ps-full.log");
            double sum = 0; unsigned far_bad = 0, nonblack = 0, diff = 0;
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++) {
                    unsigned o = (y * W + x) * 4;
                    int m = 0;
                    for (int c = 0; c < 3; c++) { int d = abs(a[o + c] - b[o + c]); m = d > m ? d : m; sum += d; }
                    if (a[o + 1] > 8 || a[o + 2] > 8) nonblack++;
                    if (m) diff++;
                    // hard edges (at x = 128, and the scissor's rim) blur over a couple of pixels
                    bool rim = mode == 1 && (fabs(x + 0.5 - 64) <= 3 || fabs(x + 0.5 - 192) <= 3 || fabs(y + 0.5 - 40) <= 3 ||
                                             fabs(y + 0.5 - 190) <= 3);
                    if (m > 4 && !rim && fabs(x + 0.5 - W * 0.5) > 2.5) far_bad++;
                }
            printf("-- %s: scaled passes full %u / switch %u, mean diff %.2f, pixels differing %u, far bad %u\n", names[mode], fullScaled,
                   scaled, sum / (W * H * 3), diff, far_bad);
            check(fullScaled == 0, "switch off: no scaled pass");
            check(nonblack > W * H / 4, "pass drew something");
            if (mode == 0 || mode == 1) {
                check(scaled == 1, "switch on: the pass was drawn scaled");
                check(far_bad == 0, "scaled and full agree away from the edge (<= 4/255)");
                check(sum / (W * H * 3) < 3.0, "mean difference under 3/255");
            } else {
                check(scaled == 0, mode == 2 ? "a loading pass is never scaled" : "other pipeline names are never scaled");
                check(diff == 0, "identical to full size");
            }
            if (mode == 1) {   // outside the scissor attachment 0 keeps the clear colour
                int outside_bad = 0;
                for (int y = 0; y < H; y++)
                    for (int x = 0; x < W; x++) {
                        if (x >= 64 && x < 192 && y >= 40 && y < 190) continue;
                        unsigned o = (y * W + x) * 4;
                        if (b[o] > 2 || b[o + 1] > 2 || b[o + 2] > 2) outside_bad++;
                    }
                check(outside_bad < 2 * (W + H) * 2, "outside the scissor only the rim (upscale blend) is touched");
            }
            free(a); free(b);
        }
        printf(fails ? "FAILED: %d\n" : "all passed\n", fails);
        return fails != 0;
    }
}

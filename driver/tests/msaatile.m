// SPDX-License-Identifier: GPL-3.0-or-later
// Memoryless 4x attachments as Hello's poster uses them, with VMG_MSAA_TILE=1 (Panfrost: drawn in tile memory, no
// multisampled memory). Each case is one pass: a triangle over half of a 256x256 target, colour 4x memoryless resolved
// into a 1x BGRA8 texture, optionally a 4x memoryless Depth32Float discarded. The command buffer trace says how many
// attachments were drawn tile-only ("tile N"); on llvmpipe (no switch effect) the resolved picture is checked too.
//   resolve            colour resolved                          tile 1
//   resolve+depth      colour resolved, depth discarded         tile 2
//   discard            colour discarded (store dontCare)        tile 1
//   store+resolve      colour stored and resolved               tile 0 (a private 4x texture: Metal cannot store a memoryless one)
// With the switch, no case may log that a memoryless 4x texture was made real (allocated).
// Usage: msaatile   (VMG_DRIVER=panfrost VGPU_BACKEND=mock VMG_MSAA_TILE=1 msaatile: the trace only)
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; };\n"
    "vertex V vs(uint v [[vertex_id]]) { const float2 p[3] = { float2(-1, -1), float2(1, -1), float2(-1, 1) };\n"
    "  V o; o.pos = float4(p[v], 0.5, 1); return o; }\n"
    "fragment float4 fs() { return float4(1, 0.5, 0.25, 1); }\n";

enum { W = 256 };

static int draw(int mode) {
    id<MTLDevice> dev = TSMtlCreateDevice();
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    BOOL depth = mode == 1;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.rasterSampleCount = 4;
    if (depth) pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!ps) { fprintf(stderr, "pipeline: %s\n", err.description.UTF8String); return 2; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:W mipmapped:NO];
    td.textureType = MTLTextureType2DMultisample;
    td.sampleCount = 4;
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = mode == 3 ? MTLStorageModePrivate : MTLStorageModeMemoryless;
    id<MTLTexture> ms = [dev newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatDepth32Float;
    td.storageMode = MTLStorageModeMemoryless;
    id<MTLTexture> ds = depth ? [dev newTextureWithDescriptor:td] : nil;
    MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:W mipmapped:NO];
    rd.usage = MTLTextureUsageRenderTarget;
    rd.storageMode = MTLStorageModeShared;
    id<MTLTexture> res = [dev newTextureWithDescriptor:rd];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = ms;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = mode == 2 ? MTLStoreActionDontCare
                                       : mode == 3 ? MTLStoreActionStoreAndMultisampleResolve : MTLStoreActionMultisampleResolve;
    if (mode != 2) rp.colorAttachments[0].resolveTexture = res;
    if (depth) {
        rp.depthAttachment.texture = ds;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 1;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    }
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps];
    if (depth) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionLess;
        dd.depthWriteEnabled = YES;
        [e setDepthStencilState:[dev newDepthStencilStateWithDescriptor:dd]];
    }
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "command buffer: %s\n", cb.error.description.UTF8String); return 2; }
    if (mode == 2) return 0;
    // inside the triangle (bottom left in Metal's y-down texture), outside it, and on its edge (an average of samples)
    uint8_t in[4], out[4];
    [res getBytes:in bytesPerRow:4 fromRegion:MTLRegionMake2D(40, W - 40, 1, 1) mipmapLevel:0];
    [res getBytes:out bytesPerRow:4 fromRegion:MTLRegionMake2D(W - 40, 40, 1, 1) mipmapLevel:0];
    printf("resolved: inside %u,%u,%u outside %u,%u,%u\n", in[2], in[1], in[0], out[2], out[1], out[0]);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "draw")) return draw(atoi(argv[2]));
        static const char *const names[] = { "resolve", "resolve+depth", "discard", "store+resolve" };
        const char *drv = getenv("VMG_DRIVER");
        BOOL tile = drv && !strcmp(drv, "panfrost") && getenv("VMG_MSAA_TILE");
        static const int want[] = { 1, 2, 1, 0 };
        int fails = 0;
        for (int m = 0; m < 4; m++) {
            char cmd[512];
            snprintf(cmd, sizeof cmd, "VMG_TRACE_FRAME=0 '%s' draw %d 2>&1", argv[0], m);
            FILE *p = popen(cmd, "r");
            char line[1024];
            int got = -1, status;
            unsigned in[3] = {0}, out[3] = {9, 9, 9};
            BOOL picture = NO, real = NO;
            while (p && fgets(line, sizeof line, p)) {
                char *t = strstr(line, " tile ");
                if (t && strstr(line, "vmg: cb")) got = atoi(t + 6);
                if (strstr(line, "MSAA texture made real")) real = YES;
                if (sscanf(line, "resolved: inside %u,%u,%u outside %u,%u,%u", &in[0], &in[1], &in[2], &out[0], &out[1], &out[2]) == 6)
                    picture = YES;
            }
            status = p ? pclose(p) : -1;
            int expect = tile ? want[m] : 0;
            BOOL ok = status == 0 && got == expect && (!tile || !real);
            if (!(drv && !strcmp(drv, "panfrost")) && m != 2)   // llvmpipe draws (the mock does not): the picture must be right
                ok = ok && picture && in[0] > 240 && in[1] > 120 && in[1] < 135 && out[0] < 5 && out[1] < 5;
            printf("%-16s tile %d (want %d)%s%s %s\n", names[m], got, expect, real ? " 4x made real" : "",
                   picture ? " picture checked" : "", ok ? "ok" : "FAIL");
            if (!ok) fails++;
        }
        printf(fails ? "FAILED: %d\n" : "all passed\n", fails);
        return fails != 0;
    }
}

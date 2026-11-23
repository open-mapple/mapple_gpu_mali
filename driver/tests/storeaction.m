// SPDX-License-Identifier: GPL-3.0-or-later
// What a pass writes back. One pass with attachment 0 (BGRA8, shared) and attachment 1 (RG32Float, private or memoryless);
// the driver's command buffer trace says how many attachments were not written back ("discarded N"):
//   store/store          both stored                                              0
//   dontcare             attachment 1 dontCare                                    1
//   memoryless+store     attachment 1 memoryless but given a store action          1 (never kept)
//   unknown              attachment 0 store action unknown, never given             0 (kept)
//   unknown+deferred dc  attachment 0 unknown, then -setColorStoreAction: dontCare  1
//   unknown+deferred st  attachment 0 unknown, then -setColorStoreAction: store     0
// Usage: storeaction   (llvmpipe, or VMG_DRIVER=panfrost VGPU_BACKEND=mock)
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; };\n"
    "struct Two { float4 c0 [[color(0)]]; float4 c1 [[color(1)]]; };\n"
    "vertex V vs(uint v [[vertex_id]]) { float2 p = float2((v << 1) & 2, v & 2); V o; o.pos = float4(p * 2 - 1, 0, 1); return o; }\n"
    "fragment Two fs() { Two o; o.c0 = float4(1, 0.5, 0.25, 1); o.c1 = float4(0.5, 0.5, 0, 0); return o; }\n";

static void draw(int mode) {
    id<MTLDevice> dev = TSMtlCreateDevice();
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    pd.colorAttachments[1].pixelFormat = MTLPixelFormatRG32Float;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!ps) { fprintf(stderr, "pipeline: %s\n", err.description.UTF8String); exit(2); }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:128 height:128 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
    id<MTLTexture> t0 = [dev newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatRG32Float;
    td.storageMode = (mode == 2) ? MTLStorageModeMemoryless : MTLStorageModePrivate;
    id<MTLTexture> t1 = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    for (int i = 0; i < 2; i++) {
        rp.colorAttachments[i].texture = i ? t1 : t0;
        rp.colorAttachments[i].loadAction = MTLLoadActionClear;
        rp.colorAttachments[i].clearColor = MTLClearColorMake(0, 0, 0, 1);
        rp.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    if (mode == 1) rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
    if (mode >= 3) rp.colorAttachments[0].storeAction = MTLStoreActionUnknown;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    if (mode == 4) [e setColorStoreAction:MTLStoreActionDontCare atIndex:0];
    if (mode == 5) [e setColorStoreAction:MTLStoreActionStore atIndex:0];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "command buffer: %s\n", cb.error.description.UTF8String); exit(2); }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "draw")) { draw(atoi(argv[2])); return 0; }
        static const char *const names[] = { "store/store", "dontcare", "memoryless+store", "unknown", "unknown+deferred dontcare",
                                             "unknown+deferred store" };
        static const int want[] = { 0, 1, 1, 0, 1, 0 };
        int fails = 0;
        for (int m = 0; m < 6; m++) {
            char cmd[512];
            snprintf(cmd, sizeof cmd, "VMG_TRACE_FRAME=0 '%s' draw %d 2>&1 | grep -o 'discarded [0-9]*'", argv[0], m);
            FILE *p = popen(cmd, "r");
            int got = -1;
            if (p) { if (fscanf(p, "discarded %d", &got) != 1) got = -1; pclose(p); }
            printf("%-28s discarded %d (want %d) %s\n", names[m], got, want[m], got == want[m] ? "ok" : "FAIL");
            if (got != want[m]) fails++;
        }
        printf(fails ? "FAILED: %d\n" : "all passed\n", fails);
        return fails != 0;
    }
}

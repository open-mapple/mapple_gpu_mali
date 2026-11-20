// SPDX-License-Identifier: GPL-3.0-or-later
// Multisampled render passes at every sample count Metal allows (1, 2, 4, 8), resolved into a single-sample texture,
// as PridePoster draws at 2x: Mali has no 2x pattern, so Panfrost stopped on such a framebuffer. A triangle is drawn and
// resolved; inside it and outside it our device and the Mac's GPU must agree (edges differ with the sample count).
// Usage: msaa   (llvmpipe; VMG_DRIVER=panfrost VGPU_BACKEND=mock: Panfrost builds the jobs, nothing runs, no compare)
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "vertex float4 v(uint i [[vertex_id]]) { const float2 p[3] = { float2(-0.8, -0.8), float2(0.8, -0.8), float2(0, 0.8) };\n"
    "  return float4(p[i], 0, 1); }\n"
    "fragment float4 f() { return float4(1, 0.5, 0.25, 1); }\n";

enum { W = 32, H = 32 };

static bool draw(id<MTLDevice> dev, NSUInteger samples, uint8_t *out) {
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pd.rasterSampleCount = samples;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    md.textureType = samples > 1 ? MTLTextureType2DMultisample : MTLTextureType2D;
    md.sampleCount = samples;
    md.usage = MTLTextureUsageRenderTarget;
    md.storageMode = samples > 1 ? MTLStorageModePrivate : MTLStorageModeShared;
    MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    rd.usage = MTLTextureUsageRenderTarget;
    rd.storageMode = MTLStorageModeShared;
    id<MTLTexture> ms = [dev newTextureWithDescriptor:md], res = [dev newTextureWithDescriptor:rd];
    if (!ps || !ms || !res) return false;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = ms;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0.5, 1);
    if (samples > 1) {
        rp.colorAttachments[0].resolveTexture = res;
        rp.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
    } else {
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    }
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    [(samples > 1 ? res : ms) getBytes:out bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    return true;
}

int main(void) {
    @autoreleasepool {
        bool mock = getenv("VGPU_BACKEND") && !strcmp(getenv("VGPU_BACKEND"), "mock");
        id<MTLDevice> ours = TSMtlCreateDevice(), mac = mock ? nil : MTLCreateSystemDefaultDevice();
        int failed = 0;
        for (NSUInteger s = 1; s <= 8; s *= 2) {
            uint8_t a[W * H * 4], b[W * H * 4];
            bool ok = draw(ours, s, a);
            printf("%lux: %s supportsTextureSampleCount %d", (unsigned long)s, ok ? "drawn" : "NOT DRAWN",
                   [ours supportsTextureSampleCount:s]);
            if (ok && mac && [mac supportsTextureSampleCount:s] && draw(mac, s, b)) {
                // Interior (the triangle's middle) and exterior (a corner) only: edge coverage depends on the count.
                const int px[2][2] = { { W / 2, H / 2 }, { 1, 1 } };
                for (int k = 0; k < 2; k++) {
                    const uint8_t *p = a + 4 * (px[k][1] * W + px[k][0]), *q = b + 4 * (px[k][1] * W + px[k][0]);
                    for (int c = 0; c < 4; c++) ok = ok && abs(p[c] - q[c]) <= 2;
                }
            }
            printf(" %s\n", ok ? "ok" : "FAIL");
            failed += !ok;
        }
        printf("msaa: %d failed\n", failed);
        return failed != 0;
    }
}

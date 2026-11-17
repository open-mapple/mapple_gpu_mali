// IOSurfaces whose rows are not a multiple of 64 bytes, on the GPU: a draw writes each pixel's position into the
// surface (checked by the CPU), then a kernel reads a pattern the CPU wrote (checked against it). With
// "pitch 16" (or 32) the driver imports such surfaces in place (VMG_LINEAR_ROW_ALIGN, Mesa patch 0011) instead of
// copying them: whether Valhall renders and samples linear rows aligned to less than 64 bytes. Run plain first (the
// copies, as a control), then with 16. The phone needs no reference; on the Mac it runs on llvmpipe.
// Usage: pitch [ROW_ALIGN]
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; };\n"
    "vertex V tri(uint v [[vertex_id]]) { float2 p = float2((v << 1) & 2, v & 2); V o; o.pos = float4(p * 2 - 1, 0, 1); return o; }\n"
    "fragment float4 where(V i [[stage_in]]) { return float4(fmod(floor(i.pos.xy), 256.0) / 255.0, 0.5, 1); }\n"
    "kernel void get(texture2d<float> t [[texture(0)]], device uchar4 *o [[buffer(0)]], constant uint &w [[buffer(1)]],\n"
    "                uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x < w && p.y < t.get_height()) o[p.y * w + p.x] = uchar4(round(t.read(p) * 255.0)); }\n";

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc > 1) setenv("VMG_LINEAR_ROW_ALIGN", argv[1], 1);
        id<MTLDevice> dev = TSMtlCreateDevice();
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"tri"];
        pd.fragmentFunction = [lib newFunctionWithName:@"where"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> rps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        id<MTLComputePipelineState> cps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"get"] error:&err];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        // w, h, bpr: the real full-screen cases (4512, 1125 or 1126 wide), smaller 16- and 32-aligned ones, 64-aligned controls
        static const int cases[][3] = { { 1125, 96, 4512 }, { 1126, 96, 4512 }, { 37, 53, 176 }, { 37, 53, 160 }, { 650, 40, 2608 },
                                        { 1125, 96, 4608 }, { 64, 8, 256 } };
        int failed = 0;
        for (unsigned c = 0; c < sizeof cases / sizeof cases[0]; c++) {
            int w = cases[c][0], h = cases[c][1], bpr = cases[c][2];
            IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
                (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(bpr), (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') });
            int real = (int)IOSurfaceGetBytesPerRow(s);
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> t = [dev newTextureWithDescriptor:td iosurface:s plane:0];
            // 1. draw: every pixel (R, G) = (x, y) mod 256
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = t;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:rps];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            IOSurfaceLock(s, 0, NULL);
            uint8_t *p = IOSurfaceGetBaseAddress(s);
            int bad_draw = 0, fx = -1, fy = -1;
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    uint8_t *q4 = p + (size_t)y * real + x * 4;
                    if ((q4[2] != (x & 255) || q4[1] != (y & 255) || q4[3] != 255) && !bad_draw++) { fx = x; fy = y; }
                }
            // 2. sample: the CPU writes (R, G, B) = (x, y, x ^ y) mod 256, a kernel reads it back
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    uint8_t *q4 = p + (size_t)y * real + x * 4;
                    q4[0] = (uint8_t)(x ^ y); q4[1] = (uint8_t)y; q4[2] = (uint8_t)x; q4[3] = 255;
                }
            IOSurfaceUnlock(s, 0, NULL);
            id<MTLBuffer> o = [dev newBufferWithLength:(NSUInteger)w * h * 4 options:MTLResourceStorageModeShared];
            uint32_t uw = (uint32_t)w;
            cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:cps];
            [ce setTexture:t atIndex:0];
            [ce setBuffer:o offset:0 atIndex:0];
            [ce setBytes:&uw length:4 atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            const uint8_t *r = o.contents;   // RGBA from the kernel
            int bad_read = 0, rx = -1, ry = -1;
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++) {
                    const uint8_t *v = r + ((size_t)y * w + x) * 4;
                    if ((v[0] != (x & 255) || v[1] != (y & 255) || v[2] != ((x ^ y) & 255)) && !bad_read++) { rx = x; ry = y; }
                }
            printf("%s %dx%d bpr %d (%d): draw %s, read %s\n", bad_draw || bad_read || !t ? "FAIL" : "ok  ", w, h, bpr, real,
                   !t ? "no texture" : bad_draw ? [NSString stringWithFormat:@"%d pixels wrong, first (%d, %d)", bad_draw, fx, fy].UTF8String : "right",
                   !t ? "-" : bad_read ? [NSString stringWithFormat:@"%d texels wrong, first (%d, %d)", bad_read, rx, ry].UTF8String : "right");
            failed += !t || bad_draw || bad_read;
            CFRelease(s);
        }
        printf("pitch%s%s: %s\n", argc > 1 ? " align " : "", argc > 1 ? argv[1] : "", failed ? "FAILED" : "all passed");
        return failed != 0;
    }
}

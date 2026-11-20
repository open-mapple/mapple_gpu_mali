// SPDX-License-Identifier: GPL-3.0-or-later
// RGB8_444_2P (542) over a two-plane 4:4:4 surface, as RenderBox draws widgets into its '_RB4' surfaces and
// CoreAnimation samples them: a compute pass reads every texel, and a render pass draws a gradient into a second
// surface (directly and through a view of the same format), and a compute kernel writes a third; on our device and on the Mac's GPU the texels read, and the plane bytes written, must agree exactly.
// Usage: rgb444   (llvmpipe)
#import <Metal/Metal.h>
#import <IOSurface/IOSurfaceRef.h>
#include <math.h>
#include <stdio.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "kernel void k(texture2d<float> t [[texture(0)]], device float4 *o [[buffer(0)]], constant uint2 &n [[buffer(1)]],\n"
    "              uint2 p [[thread_position_in_grid]]) { if (p.x < n.x && p.y < n.y) o[p.y * n.x + p.x] = t.read(p); }\n"
    "kernel void kw(texture2d<float, access::write> t [[texture(0)]], constant uint2 &n [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
    "  if (p.x < n.x && p.y < n.y) t.write(float4((p.x + 0.5) / n.x, (p.y + 0.5) / n.y, 0.25, 1), p); }\n"
    "struct V { float4 p [[position]]; };\n"
    "vertex V v(uint i [[vertex_id]]) { float2 q = float2((i << 1) & 2, i & 2); return { float4(q * 2 - 1, 0, 1) }; }\n"
    "fragment float4 f(V in [[stage_in]], constant float2 &n [[buffer(0)]]) {\n"
    "  return float4(in.p.x / n.x, in.p.y / n.y, (in.p.x + in.p.y) / (n.x + n.y), 1); }\n";

static IOSurfaceRef surface(int w, int h) {
    int gbpr = (w + 63) & ~63, brbpr = (2 * w + 63) & ~63;
    NSDictionary *p0 = @{ (id)kIOSurfacePlaneWidth: @(w), (id)kIOSurfacePlaneHeight: @(h), (id)kIOSurfacePlaneBytesPerElement: @1,
                          (id)kIOSurfacePlaneBytesPerRow: @(gbpr), (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @(gbpr * h) };
    NSDictionary *p1 = @{ (id)kIOSurfacePlaneWidth: @(w), (id)kIOSurfacePlaneHeight: @(h), (id)kIOSurfacePlaneBytesPerElement: @2,
                          (id)kIOSurfacePlaneBytesPerRow: @(brbpr), (id)kIOSurfacePlaneOffset: @(gbpr * h),
                          (id)kIOSurfacePlaneSize: @(brbpr * h) };
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfacePixelFormat: @(0x5f524234u), (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfaceAllocSize: @(gbpr * h + brbpr * h), (id)kIOSurfacePlaneInfo: @[ p0, p1 ] });
}

static void fill(IOSurfaceRef s, int w, int h) {
    IOSurfaceLock(s, 0, NULL);
    uint8_t *g = IOSurfaceGetBaseAddressOfPlane(s, 0), *br = IOSurfaceGetBaseAddressOfPlane(s, 1);
    size_t gbpr = IOSurfaceGetBytesPerRowOfPlane(s, 0), brbpr = IOSurfaceGetBytesPerRowOfPlane(s, 1);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            g[y * gbpr + x] = (uint8_t)(37 * x + 11 * y);
            br[y * brbpr + 2 * x] = (uint8_t)(53 * x + 29 * y + 7);
            br[y * brbpr + 2 * x + 1] = (uint8_t)(240 - 41 * x - 17 * y);
        }
    IOSurfaceUnlock(s, 0, NULL);
}

static MTLTextureDescriptor *desc(int w, int h, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(MTLPixelFormat)542 width:w height:h mipmapped:NO];
    td.usage = usage;
    return td;
}

static float *readTexels(id<MTLDevice> dev, IOSurfaceRef s, int w, int h) {
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
    id<MTLTexture> t = [dev newTextureWithDescriptor:desc(w, h, MTLTextureUsageShaderRead) iosurface:s plane:0];
    if (!t || !ps) return NULL;
    id<MTLBuffer> o = [dev newBufferWithLength:(NSUInteger)w * h * 16 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:ps];
    [e setTexture:t atIndex:0];
    [e setBuffer:o offset:0 atIndex:0];
    uint32_t n[2] = { (uint32_t)w, (uint32_t)h };
    [e setBytes:n length:8 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    float *r = malloc((size_t)w * h * 16);
    memcpy(r, o.contents, (size_t)w * h * 16);
    return r;
}

static bool draw(id<MTLDevice> dev, IOSurfaceRef s, int w, int h, bool view) {
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = (MTLPixelFormat)542;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    id<MTLTexture> t = [dev newTextureWithDescriptor:desc(w, h, MTLTextureUsageRenderTarget) iosurface:s plane:0];
    if (view) t = [t newTextureViewWithPixelFormat:(MTLPixelFormat)542];
    if (!t || !ps) return false;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = t;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps];
    float n[2] = { (float)w, (float)h };
    [e setFragmentBytes:n length:8 atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return true;
}

static bool computeWrite(id<MTLDevice> dev, IOSurfaceRef s, int w, int h) {
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"kw"] error:&err];
    id<MTLTexture> t = [dev newTextureWithDescriptor:desc(w, h, MTLTextureUsageShaderWrite) iosurface:s plane:0];
    if (!t || !ps) return false;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:ps];
    [e setTexture:t atIndex:0];
    uint32_t n[2] = { (uint32_t)w, (uint32_t)h };
    [e setBytes:n length:8 atIndex:0];
    [e dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return true;
}

static int compareSurfaces(IOSurfaceRef a, IOSurfaceRef b, int w, int h) {
    int bad = 0;
    IOSurfaceLock(a, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceLock(b, kIOSurfaceLockReadOnly, NULL);
    for (unsigned p = 0; p < 2; p++)
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w * (int)(p + 1); x++) {
                int u = ((uint8_t *)IOSurfaceGetBaseAddressOfPlane(a, p))[y * IOSurfaceGetBytesPerRowOfPlane(a, p) + x];
                int v = ((uint8_t *)IOSurfaceGetBaseAddressOfPlane(b, p))[y * IOSurfaceGetBytesPerRowOfPlane(b, p) + x];
                if (abs(u - v) > 1 && bad++ < 4) printf("    plane %u (%d,%d): ours %02x, Mac %02x\n", p, x, y, u, v);
            }
    IOSurfaceUnlock(a, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceUnlock(b, kIOSurfaceLockReadOnly, NULL);
    return bad;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> ours = TSMtlCreateDevice(), mac = MTLCreateSystemDefaultDevice();
        static const int sizes[][2] = { { 8, 4 }, { 37, 21 } };
        int failed = 0;
        for (unsigned z = 0; z < 2; z++) {
            int w = sizes[z][0], h = sizes[z][1];
            IOSurfaceRef s = surface(w, h);
            fill(s, w, h);
            float *a = readTexels(ours, s, w, h), *b = readTexels(mac, s, w, h);
            int bad = !a || !b;
            for (int i = 0; a && b && i < w * h * 4; i++)
                if (lroundf(a[i] * 255) != lroundf(b[i] * 255) && bad++ < 4) printf("    texel %d.%d: ours %.4f, Mac %.4f\n", i / 4, i % 4, a[i], b[i]);
            printf("read  %2dx%-2d: %s\n", w, h, bad ? "FAIL" : "ok");
            failed += bad != 0;
            free(a); free(b);
            for (int view = 0; view < 2; view++) {
                IOSurfaceRef so = surface(w, h), sm = surface(w, h);
                bad = !draw(ours, so, w, h, view) || !draw(mac, sm, w, h, view);
                if (!bad) bad = compareSurfaces(so, sm, w, h);
                printf("write %2dx%-2d%s: %s\n", w, h, view ? " through a view" : "", bad ? "FAIL" : "ok");
                failed += bad != 0;
                CFRelease(so); CFRelease(sm);
            }
            IOSurfaceRef so = surface(w, h), sm = surface(w, h);
            bad = !computeWrite(ours, so, w, h) || !computeWrite(mac, sm, w, h);
            if (!bad) bad = compareSurfaces(so, sm, w, h);
            printf("write %2dx%-2d from a compute kernel: %s\n", w, h, bad ? "FAIL" : "ok");
            failed += bad != 0;
            CFRelease(so); CFRelease(sm);
            CFRelease(s);
        }
        printf("rgb444: %d failed\n", failed);
        return failed != 0;
    }
}

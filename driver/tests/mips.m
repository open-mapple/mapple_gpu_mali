// SPDX-License-Identifier: GPL-3.0-or-later
// Mipmapped textures sampled at a high level of detail, as CoreAnimation's blurred layers are: every level of a 64x64
// RGBA8 texture holds its own colour, and a fragment pass draws it into an 8x8 target (level 3 before any bias) with an
// LOD bias, through sampler states with each mip filter and LOD clamp, with the clamps of setFragmentSamplerState:
// lodMinClamp:lodMaxClamp:atIndex:, and through a view of levels 2 and up. generateMipmapsForTexture: is read back level
// by level. Our device and the Mac's GPU must agree (each channel within 2 of 255).
// Usage: mips   (llvmpipe)
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 p [[position]]; float2 uv; };\n"
    "vertex V v(uint i [[vertex_id]]) { float2 q = float2((i << 1) & 2, i & 2); return { float4(q * 2 - 1, 0, 1), float2(q.x, 1 - q.y) }; }\n"
    "fragment float4 f(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float &b [[buffer(0)]]) {\n"
    "  return t.sample(s, in.uv, bias(b)); }\n";

enum { N = 64, LEVELS = 7, OUT = 8 };
static const uint8_t kColour[LEVELS][4] = { { 255, 0, 0, 255 }, { 0, 255, 0, 255 }, { 0, 0, 255, 255 }, { 255, 255, 0, 255 },
                                            { 0, 255, 255, 255 }, { 255, 0, 255, 255 }, { 128, 128, 128, 255 } };

static id<MTLTexture> levelled(id<MTLDevice> dev) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:N height:N mipmapped:YES];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    uint8_t *px = malloc(N * N * 4);
    for (int l = 0, n = N; l < LEVELS; l++, n /= 2) {
        for (int i = 0; i < n * n; i++) memcpy(px + 4 * i, kColour[l], 4);
        [t replaceRegion:MTLRegionMake2D(0, 0, n, n) mipmapLevel:l withBytes:px bytesPerRow:n * 4];
    }
    free(px);
    return t;
}

typedef struct { const char *name; MTLSamplerMipFilter mip; float lodMin, lodMax, bindMin, bindMax, bias; bool view; } Case;

// The centre pixel's RGBA, or false.
static bool drawCase(id<MTLDevice> dev, const Case *c, uint8_t out[4]) {
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"v"];
    pd.fragmentFunction = [lib newFunctionWithName:@"f"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:OUT height:OUT mipmapped:NO];
    rd.usage = MTLTextureUsageRenderTarget;
    rd.storageMode = MTLStorageModeShared;
    id<MTLTexture> rt = [dev newTextureWithDescriptor:rd], t = levelled(dev);
    if (c->view) t = [t newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm textureType:MTLTextureType2D levels:NSMakeRange(2, LEVELS - 2) slices:NSMakeRange(0, 1)];
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.mipFilter = c->mip;
    sd.lodMinClamp = c->lodMin;
    sd.lodMaxClamp = c->lodMax;
    id<MTLSamplerState> s = [dev newSamplerStateWithDescriptor:sd];
    if (!ps || !rt || !t || !s) return false;
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = rt;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps];
    [e setFragmentTexture:t atIndex:0];
    if (c->bindMax > 0) [e setFragmentSamplerState:s lodMinClamp:c->bindMin lodMaxClamp:c->bindMax atIndex:0];
    else [e setFragmentSamplerState:s atIndex:0];
    float b = c->bias;
    [e setFragmentBytes:&b length:4 atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    uint8_t px[OUT * OUT * 4];
    [rt getBytes:px bytesPerRow:OUT * 4 fromRegion:MTLRegionMake2D(0, 0, OUT, OUT) mipmapLevel:0];
    memcpy(out, px + 4 * ((OUT / 2) * OUT + OUT / 2), 4);
    return true;
}

// generateMipmapsForTexture: from a level 0 pattern; every level read back.
static uint8_t *generated(id<MTLDevice> dev, size_t *len) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:N height:N mipmapped:YES];
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    uint8_t *px = malloc(N * N * 4);
    for (int y = 0; y < N; y++)
        for (int x = 0; x < N; x++) {
            uint8_t *p = px + 4 * (y * N + x);
            p[0] = (uint8_t)(x * 4); p[1] = (uint8_t)(y * 4); p[2] = (uint8_t)((x ^ y) & 1 ? 255 : 0); p[3] = 255;
        }
    [t replaceRegion:MTLRegionMake2D(0, 0, N, N) mipmapLevel:0 withBytes:px bytesPerRow:N * 4];
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl generateMipmapsForTexture:t];
    [bl endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    *len = 0;
    for (int l = 0, n = N; l < LEVELS; l++, n /= 2) *len += (size_t)n * n * 4;
    uint8_t *all = malloc(*len), *o = all;
    for (int l = 0, n = N; l < LEVELS; l++, n /= 2) {
        [t getBytes:o bytesPerRow:n * 4 fromRegion:MTLRegionMake2D(0, 0, n, n) mipmapLevel:l];
        o += (size_t)n * n * 4;
    }
    free(px);
    return all;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> ours = TSMtlCreateDevice(), mac = MTLCreateSystemDefaultDevice();
        const Case cases[] = {
            { "mip linear, bias 0", MTLSamplerMipFilterLinear, 0, 1000, 0, 0, 0, false },
            { "mip linear, bias 1.5", MTLSamplerMipFilterLinear, 0, 1000, 0, 0, 1.5f, false },
            { "mip linear, bias 6", MTLSamplerMipFilterLinear, 0, 1000, 0, 0, 6, false },
            { "mip nearest, bias 1.5", MTLSamplerMipFilterNearest, 0, 1000, 0, 0, 1.5f, false },
            { "mip none, bias 3", MTLSamplerMipFilterNotMipmapped, 0, 1000, 0, 0, 3, false },
            { "sampler lod 1..2, bias 6", MTLSamplerMipFilterLinear, 1, 2, 0, 0, 6, false },
            { "sampler lod 4..6, bias -3", MTLSamplerMipFilterLinear, 4, 6, 0, 0, -3, false },
            { "bind lod 0..1, bias 6", MTLSamplerMipFilterLinear, 0, 1000, 0, 1, 6, false },
            { "bind lod 0.5..1.5, bias -3", MTLSamplerMipFilterLinear, 0, 1000, 0.5f, 1.5f, -3, false },
            { "view of levels 2.., bias 0", MTLSamplerMipFilterLinear, 0, 1000, 0, 0, 0, true },
            { "view of levels 2.., bias -4", MTLSamplerMipFilterLinear, 0, 1000, 0, 0, -4, true },
        };
        int failed = 0;
        for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
            uint8_t a[4], b[4];
            bool ok = drawCase(ours, &cases[i], a) && drawCase(mac, &cases[i], b);
            for (int k = 0; ok && k < 4; k++) ok = abs(a[k] - b[k]) <= 2;
            printf("%-28s ours %3d %3d %3d %3d  Mac %3d %3d %3d %3d  %s\n", cases[i].name, a[0], a[1], a[2], a[3], b[0], b[1],
                   b[2], b[3], ok ? "ok" : "FAIL");
            failed += !ok;
        }
        size_t la, lb;
        uint8_t *ga = generated(ours, &la), *gb = generated(mac, &lb);
        size_t off = 0;
        for (int l = 0, n = N; l < LEVELS; l++, n /= 2) {
            int worst = 0;
            for (size_t k = 0; k < (size_t)n * n * 4; k++) worst = MAX(worst, abs(ga[off + k] - gb[off + k]));
            printf("generateMipmaps level %d (%2dx%-2d): largest difference %d  %s\n", l, n, n, worst, worst <= 2 ? "ok" : "FAIL");
            failed += worst > 2;
            off += (size_t)n * n * 4;
        }
        free(ga); free(gb);
        printf("mips: %d failed\n", failed);
        return failed != 0;
    }
}

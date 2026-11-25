// SPDX-License-Identifier: GPL-3.0-or-later
// Folded-row sampling (VMG_FOLDED_TEX=1, vmg_fold.c) against a CPU reference (texel-exact nearest, bilinear and gather,
// with mirrored repeat and clamp to zero added). A texture is laid out as a surface with rows of bpr bytes and folded
// (-vmgFoldForTest:, so it runs on llvmpipe too); a compute kernel and a fragment shader read it every way a shader can
// (read, sample nearest/linear under every address mode, normalized and pixel coordinates, an offset, gather, size
// queries) and each result is compared with the reference. Formats RGBA8, BGRA8, R8, RGBA16, RGBA16F; folds 2 and 4;
// odd heights.
// Usage: VMG_FOLDED_TEX=1 foldtex
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

id<MTLDevice> TSMtlCreateDevice(void);
@interface NSObject (VMFoldTest)
- (BOOL)vmgFoldForTest:(NSUInteger)bpr;
@end

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct Q { float2 uv; uint op; uint pad; };\n"
    // op 0: read; 1: sample (sampler slot 0); 2: sample with offset (-1, 2); 3: gather component 0; 4: sizes; 5: sample, pixel coords (slot 1)
    "static float4 one(texture2d<float> t, sampler s, sampler sp, Q q) {\n"
    "  switch (q.op) {\n"
    "  case 0: return t.read(uint2(q.uv));\n"
    "  case 1: return t.sample(s, q.uv, level(0));\n"
    "  case 2: return t.sample(s, q.uv, level(0), int2(-1, 2));\n"
    "  case 3: return t.gather(s, q.uv);\n"
    "  case 4: return float4(t.get_width(), t.get_height(), 0, 0);\n"
    "  default: return t.sample(sp, q.uv, level(0));\n"
    "  } }\n"
    "kernel void k(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], sampler sp [[sampler(1)]],\n"
    "              device const Q *q [[buffer(0)]], device float4 *o [[buffer(1)]], uint i [[thread_position_in_grid]]) {\n"
    "  o[i] = one(t, s, sp, q[i]); }\n"
    "struct V { float4 p [[position]]; };\n"
    "vertex V vs(uint v [[vertex_id]]) { float2 p = float2((v << 1) & 2, v & 2); V o; o.p = float4(p * 2 - 1, 0, 1); return o; }\n"
    "fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], sampler sp [[sampler(1)]],\n"
    "                   device const Q *q [[buffer(0)]]) {\n"
    "  uint i = uint(in.p.y) * 16 + uint(in.p.x); return one(t, s, sp, q[i]); }\n";

typedef struct { float u, v; uint32_t op, pad; } Q;
enum { CLAMP, REPEAT, MIRROR, ZERO };
typedef struct { MTLPixelFormat f; unsigned bpp; const char *name; } Fmt;

static unsigned W, H, BPP, FMT;
static uint8_t *img;                        // logical texels, rows of W * BPP

static float h2f(uint16_t h) { __fp16 x; memcpy(&x, &h, 2); return (float)x; }
static void texel(int x, int y, float o[4]) {
    const uint8_t *p = img + ((size_t)y * W + x) * BPP;
    switch (FMT) {
    case 0: for (int c = 0; c < 4; c++) o[c] = p[c] / 255.0f; break;
    case 1: o[2] = p[0] / 255.0f; o[1] = p[1] / 255.0f; o[0] = p[2] / 255.0f; o[3] = p[3] / 255.0f; break;
    case 2: o[0] = p[0] / 255.0f; o[1] = o[2] = 0; o[3] = 1; break;
    case 3: { uint16_t v[4]; memcpy(v, p, 8); for (int c = 0; c < 4; c++) o[c] = v[c] / 65535.0f; break; }
    default: { uint16_t v[4]; memcpy(v, p, 8); for (int c = 0; c < 4; c++) o[c] = h2f(v[c]); break; }
    }
}
static int wrapc(int c, int d, int m, int *in) {
    *in = m != ZERO || (c >= 0 && c < d);
    if (m == REPEAT) { int r = c % d; return r < 0 ? r + d : r; }
    if (m == MIRROR) { int p = 2 * d, r = c % p; if (r < 0) r += p; return r < d ? r : p - 1 - r; }
    return c < 0 ? 0 : c >= d ? d - 1 : c;
}
static void at(int x, int y, int m, float o[4]) {
    int ix, iy, cx = wrapc(x, (int)W, m, &ix), cy = wrapc(y, (int)H, m, &iy);
    if (ix && iy) texel(cx, cy, o); else o[0] = o[1] = o[2] = o[3] = 0;
}
static void ref(const Q *q, bool lin, int m, float o[4]) {
    float px = q->op == 5 ? q->u : q->u * W, py = q->op == 5 ? q->v : q->v * H;
    int ox = q->op == 2 ? -1 : 0, oy = q->op == 2 ? 2 : 0;
    if (q->op == 0) { int x = (int)q->u, y = (int)q->v; texel(x < (int)W ? x : W - 1, y < (int)H ? y : H - 1, o); return; }
    if (q->op == 4) { o[0] = W; o[1] = H; o[2] = o[3] = 0; return; }
    float fx = px - 0.5f, fy = py - 0.5f;
    int x0 = (int)floorf(fx) + ox, y0 = (int)floorf(fy) + oy;
    if (q->op == 3) {
        float t[4];
        at(x0, y0 + 1, m, t); o[0] = t[0]; at(x0 + 1, y0 + 1, m, t); o[1] = t[0];
        at(x0 + 1, y0, m, t); o[2] = t[0]; at(x0, y0, m, t); o[3] = t[0];
        return;
    }
    if (!lin) { at((int)floorf(px) + ox, (int)floorf(py) + oy, m, o); return; }
    float wx = fx - floorf(fx), wy = fy - floorf(fy), a[4], b[4], c[4], d[4];
    at(x0, y0, m, a); at(x0 + 1, y0, m, b); at(x0, y0 + 1, m, c); at(x0 + 1, y0 + 1, m, d);
    for (int k = 0; k < 4; k++) { float t = a[k] + (b[k] - a[k]) * wx, u = c[k] + (d[k] - c[k]) * wx; o[k] = t + (u - t) * wy; }
}

int main(void) {
    @autoreleasepool {
        if (!getenv("VMG_FOLDED_TEX")) { printf("set VMG_FOLDED_TEX=1\n"); return 2; }
        id<MTLDevice> dev = TSMtlCreateDevice();
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
        if (!lib) { printf("library: %s\n", err.description.UTF8String); return 2; }
        id<MTLComputePipelineState> cp = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
        MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
        rd.vertexFunction = [lib newFunctionWithName:@"vs"];
        rd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> rp = [dev newRenderPipelineStateWithDescriptor:rd error:&err];
        if (!cp || !rp) { printf("pipelines: %s\n", err.description.UTF8String); return 2; }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        const Fmt fmts[] = { { MTLPixelFormatRGBA8Unorm, 4, "RGBA8" }, { MTLPixelFormatBGRA8Unorm, 4, "BGRA8" },
                             { MTLPixelFormatR8Unorm, 1, "R8" }, { MTLPixelFormatRGBA16Unorm, 8, "RGBA16" },
                             { MTLPixelFormatRGBA16Float, 8, "RGBA16F" } };
        // (width, height, fold): rows padded to 32 (fold 2) or 16 (fold 4) modulo 64
        const unsigned shapes[][3] = { { 37, 23, 2 }, { 37, 22, 2 }, { 29, 17, 4 }, { 61, 9, 4 } };
        static const char *const mname[] = { "clamp", "repeat", "mirror", "zero" };
        int fails = 0, cases = 0;
        for (unsigned fi = 0; fi < sizeof fmts / sizeof *fmts; fi++)
            for (unsigned si = 0; si < sizeof shapes / sizeof *shapes; si++) {
                W = shapes[si][0]; H = shapes[si][1]; BPP = fmts[fi].bpp; FMT = fi;
                unsigned bpr = (W * BPP + 15) & ~15u;
                while (bpr % 64 != (shapes[si][2] == 2 ? 32u : 16u)) bpr += 16;   // multiple of 16 with the wanted residue
                img = malloc((size_t)W * H * BPP);
                for (unsigned i = 0; i < W * H * BPP; i++) img[i] = (uint8_t)(i * 37 + (i / BPP) * 11 + 5);
                if (fi == 4)   // half floats: finite values in [0, 1]
                    for (unsigned i = 0; i < W * H * 4; i++) { __fp16 h = (__fp16)((i * 37 % 1000) / 1000.0f); memcpy(img + 2 * i, &h, 2); }
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmts[fi].f width:W height:H mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead;
                td.storageMode = MTLStorageModeShared;
                id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
                [tex replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:img bytesPerRow:W * BPP];
                if (![(id)tex vmgFoldForTest:bpr]) { printf("%s %ux%u bpr %u: fold refused\n", fmts[fi].name, W, H, bpr); fails++; free(img); continue; }
                // queries: reads over the whole texture edge, then per sampler mode the same coordinate set
                Q qs[256]; unsigned nq = 0;
                const float co[] = { -0.07f, 0.0f, 0.013f, 0.31f, 0.5f, 0.77f, 0.999f, 1.0f, 1.21f };
                const unsigned xs[] = { 0, 1, W / 2, W - 2, W - 1 }, ys[] = { 0, 1, 2, 3, H / 2, H - 2, H - 1 };
                for (unsigned a = 0; a < 5; a++) for (unsigned c = 0; c < 7; c++) qs[nq++] = (Q){ xs[a] + 0.5f, ys[c] + 0.5f, 0, 0 };
                qs[nq++] = (Q){ 0, 0, 4, 0 };
                unsigned base = nq;
                for (unsigned a = 0; a < 9; a += 2) for (unsigned c = 0; c < 9; c += 2) qs[nq++] = (Q){ co[a], co[c], 1, 0 };
                for (unsigned a = 1; a < 9; a += 3) qs[nq++] = (Q){ co[a], co[a], 2, 0 };
                for (unsigned a = 1; a < 9; a += 3) qs[nq++] = (Q){ co[a], co[8 - a], 3, 0 };
                qs[nq++] = (Q){ 3.25f, 5.75f, 5, 0 };
                qs[nq++] = (Q){ W - 0.5f, H + 0.2f, 5, 0 };
                id<MTLBuffer> qb = [dev newBufferWithBytes:qs length:sizeof qs options:MTLResourceStorageModeShared];
                for (int lin = 0; lin < 2; lin++)
                    for (int m = 0; m < 4; m++)
                        for (int stage = 0; stage < 2; stage++) {
                            MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
                            sd.minFilter = sd.magFilter = lin ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
                            MTLSamplerAddressMode am[] = { MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeRepeat,
                                                           MTLSamplerAddressModeMirrorRepeat, MTLSamplerAddressModeClampToZero };
                            sd.sAddressMode = sd.tAddressMode = am[m];
                            id<MTLSamplerState> s = [dev newSamplerStateWithDescriptor:sd];
                            sd.normalizedCoordinates = NO;
                            sd.sAddressMode = sd.tAddressMode = m == REPEAT || m == MIRROR ? MTLSamplerAddressModeClampToEdge : am[m];
                            id<MTLSamplerState> sp = [dev newSamplerStateWithDescriptor:sd];
                            int mp = m == REPEAT || m == MIRROR ? CLAMP : m;   // pixel coordinates: clamp modes only
                            id<MTLCommandBuffer> cb = [queue commandBuffer];
                            float out[256][4];
                            id<MTLBuffer> ob = [dev newBufferWithLength:sizeof out options:MTLResourceStorageModeShared];
                            id<MTLTexture> rt = nil;
                            if (stage == 0) {
                                id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
                                [e setComputePipelineState:cp];
                                [e setTexture:tex atIndex:0];
                                [e setSamplerState:s atIndex:0];
                                [e setSamplerState:sp atIndex:1];
                                [e setBuffer:qb offset:0 atIndex:0];
                                [e setBuffer:ob offset:0 atIndex:1];
                                [e dispatchThreads:MTLSizeMake(nq, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
                                [e endEncoding];
                            } else {
                                MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:16 height:16 mipmapped:NO];
                                od.usage = MTLTextureUsageRenderTarget;
                                od.storageMode = MTLStorageModeShared;
                                rt = [dev newTextureWithDescriptor:od];
                                MTLRenderPassDescriptor *pd = [MTLRenderPassDescriptor renderPassDescriptor];
                                pd.colorAttachments[0].texture = rt;
                                pd.colorAttachments[0].loadAction = MTLLoadActionClear;
                                pd.colorAttachments[0].storeAction = MTLStoreActionStore;
                                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pd];
                                [e setRenderPipelineState:rp];
                                [e setFragmentTexture:tex atIndex:0];
                                [e setFragmentSamplerState:s atIndex:0];
                                [e setFragmentSamplerState:sp atIndex:1];
                                [e setFragmentBuffer:qb offset:0 atIndex:0];
                                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                [e endEncoding];
                            }
                            [cb commit];
                            [cb waitUntilCompleted];
                            if (stage == 0) memcpy(out, ob.contents, sizeof out);
                            else [rt getBytes:out bytesPerRow:16 * 16 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
                            int bad = 0;
                            char first[200] = "";
                            for (unsigned i = (lin || m) ? base : 0; i < nq; i++) {
                                float r[4];
                                ref(&qs[i], lin, qs[i].op == 5 ? mp : m, r);
                                for (int c = 0; c < 4; c++)
                                    if (!(fabsf(out[i][c] - r[c]) <= 2e-3f)) {
                                        if (!bad++) snprintf(first, sizeof first, "q%u op %u (%.3f,%.3f) c%d got %.4f want %.4f", i,
                                                             qs[i].op, qs[i].u, qs[i].v, c, out[i][c], r[c]);
                                        break;
                                    }
                            }
                            cases++;
                            if (bad) {
                                fails++;
                                printf("FAIL %-7s %ux%u bpr %u fold %u %s %-6s %s: %d bad, first %s\n", fmts[fi].name, W, H, bpr,
                                       shapes[si][2], lin ? "linear " : "nearest", mname[m], stage ? "fragment" : "compute", bad, first);
                            }
                        }
                free(img);
            }
        printf("foldtex: %d of %d cases failed\n", fails, cases);
        return fails != 0;
    }
}

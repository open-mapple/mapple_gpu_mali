// SPDX-License-Identifier: GPL-3.0-or-later
// RenderBox's plane draw (a widget's plate) and its variations, each on a 128x128 RGBA8 target cleared to opaque black:
// the centre pixel, white when the plate is drawn. On the phone the RenderBox plate drew nothing; each variation
// changes one thing, so the first that draws names the cause.
// Usage: planetest RENDERBOX.metallib   (iPadOS: /System/Library/PrivateFrameworks/RenderBox.framework/default.metallib)
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

id<MTLDevice> TSMtlCreateDevice(void);

// The plate's 36 bytes from a widget capture: PlaneGlobals (corner vectors, origin, depth) then the colour as halves.
static const uint8_t kGlobals[48] = {
    0x01, 0x00, 0xf8, 0x3f, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0xf8, 0xbf,
    0x00, 0x00, 0x80, 0xbf, 0x00, 0x00, 0x80, 0x3f, 0x00, 0x00, 0x00, 0x40, 0x00, 0x3c, 0x00, 0x3c,
    0x00, 0x3c, 0x00, 0x3c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
static const uint16_t kIndices[4] = { 1, 0, 2, 3 };

// Our own shaders with the same math, for the variations RenderBox's cannot make.
static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct G { float2 a, b, o; float z; };\n"
    "struct V { float4 p [[position]]; };\n"
    "struct W { float4 p [[position]]; float k; };\n"
    "static float4 corner(constant G &g, uint i, float zs) {\n"
    "  float s = (i == 0 || i == 3) ? 0.0 : 1.0, t = i > 1 ? 1.0 : 0.0;\n"
    "  return float4(fma(float2(s), g.a, fma(float2(t), g.b, g.o)), g.z * zs, 1); }\n"
    "vertex V v16(constant G &g [[buffer(0)]], ushort i [[vertex_id]]) { return { corner(g, i, 0x1p-32) }; }\n"
    "vertex V v32(constant G &g [[buffer(0)]], uint i [[vertex_id]]) { return { corner(g, i, 0x1p-32) }; }\n"
    "vertex V vhalfz(constant G &g [[buffer(0)]], ushort i [[vertex_id]]) { return { corner(g, i, 0.25) }; }\n"
    "vertex W vvary(constant G &g [[buffer(0)]], ushort i [[vertex_id]]) { return { corner(g, i, 0x1p-32), 1.0 }; }\n"
    "fragment float4 white() { return float4(1); }\n"
    "fragment float4 whitek(W in [[stage_in]]) { return float4(in.k); }\n";

typedef struct {
    const char *name;
    const char *vfn, *ffn;     // RenderBox's when rb
    bool rb, indexed, zs;
    unsigned instances;
} Case;

static bool run(id<MTLDevice> dev, id<MTLLibrary> rb, id<MTLLibrary> own, const Case *c, uint8_t px[4]) {
    NSError *err = nil;
    id<MTLLibrary> lib = c->rb ? rb : own;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@(c->vfn)];
    if (c->rb) {
        MTLFunctionConstantValues *k = [MTLFunctionConstantValues new];
        const uint32_t state[4] = { 66, 0, 7606814, 4 };   // the plate's _shader_state in the capture
        [k setConstantValue:state type:MTLDataTypeUInt4 atIndex:0];
        pd.fragmentFunction = [lib newFunctionWithName:@(c->ffn) constantValues:k error:&err];
    } else {
        pd.fragmentFunction = [lib newFunctionWithName:@(c->ffn)];
    }
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pd.colorAttachments[1].pixelFormat = MTLPixelFormatRG16Float;   // RenderBox's coverage target; never written here
    pd.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
    if (c->zs) pd.depthAttachmentPixelFormat = pd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    id<MTLRenderPipelineState> ps = pd.vertexFunction && pd.fragmentFunction ? [dev newRenderPipelineStateWithDescriptor:pd error:&err] : nil;
    if (!ps) { printf("%-46s pipeline: %s\n", c->name, err ? err.localizedDescription.UTF8String : "function missing"); return false; }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:128 height:128 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> rt = [dev newTextureWithDescriptor:td];
    td.pixelFormat = MTLPixelFormatRG16Float;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> cov = [dev newTextureWithDescriptor:td];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = rt;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[1].texture = cov;
    rp.colorAttachments[1].loadAction = MTLLoadActionClear;
    rp.colorAttachments[1].storeAction = MTLStoreActionDontCare;
    id<MTLDepthStencilState> dss = nil;
    if (c->zs) {   // as in the widget's pass: cleared to 0, GreaterEqual with writes, stencil Always
        td.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        id<MTLTexture> z = [dev newTextureWithDescriptor:td];
        rp.depthAttachment.texture = rp.stencilAttachment.texture = z;
        rp.depthAttachment.loadAction = rp.stencilAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.clearDepth = 0;
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionGreaterEqual;
        dd.depthWriteEnabled = YES;
        dss = [dev newDepthStencilStateWithDescriptor:dd];
    }
    id<MTLBuffer> ib = [dev newBufferWithBytes:kIndices length:sizeof kIndices options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:ps];
    if (dss) [e setDepthStencilState:dss];
    [e setVertexBytes:kGlobals length:sizeof kGlobals atIndex:0];
    [e setFragmentBytes:kGlobals length:sizeof kGlobals atIndex:0];
    if (c->indexed)
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangleStrip indexCount:4 indexType:MTLIndexTypeUInt16 indexBuffer:ib
                 indexBufferOffset:0 instanceCount:c->instances];
    else
        [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:c->instances];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    [rt getBytes:px bytesPerRow:128 * 4 fromRegion:MTLRegionMake2D(64, 64, 1, 1) mipmapLevel:0];
    printf("%-46s centre %3u %3u %3u %3u  %s\n", c->name, px[0], px[1], px[2], px[3],
           px[0] > 200 ? "drawn" : "NOT DRAWN");
    return true;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: planetest RENDERBOX.metallib [mac]\n"); return 2; }
        id<MTLDevice> dev = argc > 2 && !strcmp(argv[2], "mac") ? MTLCreateSystemDefaultDevice() : TSMtlCreateDevice();
        NSError *err = nil;
        id<MTLLibrary> rb = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        id<MTLLibrary> own = [dev newLibraryWithSource:kMSL options:nil error:&err];
        if (!rb || !own) { fprintf(stderr, "libraries: %s\n", err.localizedDescription.UTF8String); return 2; }
        printf("device: %s\n", dev.name.UTF8String);
        const Case cases[] = {
            { "RenderBox plane, indexed, 1 instance (widget)", "plane__vertex", "plane_color_fragment", true, true, false, 1 },
            { "RenderBox plane, + depth/stencil as the widget", "plane__vertex", "plane_color_fragment", true, true, true, 1 },
            { "RenderBox plane, indexed, 2 instances", "plane__vertex", "plane_color_fragment", true, true, false, 2 },
            { "RenderBox plane, not indexed", "plane__vertex", "plane_color_fragment", true, false, false, 1 },
            { "own: ushort vertex_id, position only", "v16", "white", false, true, false, 1 },
            { "own: uint vertex_id, position only", "v32", "white", false, true, false, 1 },
            { "own: ushort vertex_id, z 0.5", "vhalfz", "white", false, true, false, 1 },
            { "own: ushort vertex_id, one varying", "vvary", "whitek", false, true, false, 1 },
            { "own: ushort vertex_id, 2 instances", "v16", "white", false, true, false, 2 },
        };
        for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
            uint8_t px[4] = {0};
            run(dev, rb, own, &cases[i], px);
        }
        return 0;
    }
}

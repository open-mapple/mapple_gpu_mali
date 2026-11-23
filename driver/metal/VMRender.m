// SPDX-License-Identifier: GPL-3.0-or-later
// Mapple Metal - render command encoder. Each call is recorded in order and replayed on the GPU queue as vmg_cmd_*
// (Metal state applies to the draws that follow it).
#import "VMPrivate.h"
#import <TargetConditionals.h>

#define VM_CATCH_ALL(cls) + (void)initialize { if (self == [cls class]) TSMtlInstallCatchAll(self); }

@interface VMRenderEncoder : _MTLCommandEncoder <MTLRenderCommandEncoder>
- (instancetype)initWithCommandBuffer:(VMCommandBuffer *)cb descriptor:(MTLRenderPassDescriptor *)desc;
@end

static enum vmg_load VMLoad(MTLLoadAction a) { return a == MTLLoadActionClear ? VMG_LOAD_CLEAR : a == MTLLoadActionLoad ? VMG_LOAD_LOAD : VMG_LOAD_DONTCARE; }
static enum vmg_store VMStore(MTLStoreAction a) {
    switch (a) {
    case MTLStoreActionStore: return VMG_STORE_STORE;
    case MTLStoreActionMultisampleResolve: return VMG_STORE_RESOLVE;
    case MTLStoreActionStoreAndMultisampleResolve: return VMG_STORE_STORE_RESOLVE;
    case MTLStoreActionUnknown: return VMG_STORE_STORE;
    default: return VMG_STORE_DONTCARE;
    }
}

static void VMAttachment(vmg_attachment *out, MTLRenderPassAttachmentDescriptor *a, NSMutableArray *keep) {
    VMTexture *t = (VMTexture *)a.texture, *r = (VMTexture *)a.resolveTexture;
    if (!t) return;
    [keep addObject:t];
    if (r) [keep addObject:r];
    out->texture = t.vmg;
    out->level = (unsigned)a.level;
    out->slice = (unsigned)a.slice;
    out->depth_plane = (unsigned)a.depthPlane;
    out->resolve = r.vmg;
    out->resolve_level = (unsigned)a.resolveLevel;
    out->resolve_slice = (unsigned)a.resolveSlice;
    out->resolve_depth_plane = (unsigned)a.resolveDepthPlane;
    out->load = VMLoad(a.loadAction);
    out->store = VMStore(a.storeAction);
}

// VMG_PASS_SCALE=<prefix>=<scale> (e.g. fluidity::=0.5): a pass with a pipeline whose function names start with the
// prefix is drawn at that fraction of its size and scaled up at its end (vmg_pass_desc.scale). Off unless set; the
// file vmg-pass-scale-off (trigger directories as the capture's) turns it off while it exists. The encoder decides
// when it ends; the pass starts on the GPU queue after that.
@interface VMPassScale : NSObject { @public float value; }
@end
@implementation VMPassScale
@end

static NSString *gScalePrefix;
static float gScale;
static void VMPassScaleInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("VMG_PASS_SCALE");
        const char *eq = e ? strrchr(e, '=') : NULL;
        float v = eq ? (float)atof(eq + 1) : 0;
        if (eq && eq != e && v >= 0.2f && v < 1) {
            gScalePrefix = [[NSString alloc] initWithBytes:e length:(NSUInteger)(eq - e) encoding:NSUTF8StringEncoding];
            gScale = v;
        }
    });
}
static BOOL VMNamesMatchScale(NSString *names) {
    return [names hasPrefix:gScalePrefix] || [names rangeOfString:[@"/" stringByAppendingString:gScalePrefix]].location != NSNotFound;
}

@implementation VMRenderEncoder {
    VMPassScale *_scale;
    BOOL _scaleHit;
    VMDevice *_device;
    VMCommandBuffer *_cb;
    VMRenderPipelineState *_pipeline;
    VMTilePipelineState *_tile;
    uint32_t _tileW, _tileH;
    uint8_t _cull, _winding, _fill, _clip;   // Metal defaults: none, clockwise, fill, clip
    uint64_t _tracedSlots[3];                // stages' texture slots holding a traced (compressed) texture
    VMSamplerState *__unsafe_unretained _fragSamplers[16];   // for traces (kept alive by the command buffer)
    VMPassCapture *_cap;
}
VM_CATCH_ALL(VMRenderEncoder)

- (instancetype)initWithCommandBuffer:(VMCommandBuffer *)cb descriptor:(MTLRenderPassDescriptor *)desc {
    if (!(self = [super initWithCommandBuffer:cb])) return nil;
    _cb = cb;
    _device = (VMDevice *)cb.device;
    vmg_pass_desc pass = {0};
    NSMutableArray *keep = [NSMutableArray array];
    if (VMCapTraceOn() && desc.colorAttachments[1].texture) {   // passes with more than one colour attachment
        static _Atomic int lines;
        NSMutableString *a = [NSMutableString string];
        for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
            MTLRenderPassColorAttachmentDescriptor *c = desc.colorAttachments[i];
            if (c.texture) [a appendFormat:@" c%u format %lu storage %lu load %lu store %lu;", i, (unsigned long)c.texture.pixelFormat,
                            (unsigned long)c.texture.storageMode, (unsigned long)c.loadAction, (unsigned long)c.storeAction];
        }
        if (atomic_fetch_add(&lines, 1) < 64) fprintf(stderr, "vmg: pass %p:%s\n", (__bridge void *)self, a.UTF8String);
    }
    // two attachments on one shared memoryless backing would draw into each other: the later one gets its own
    NSMutableArray<VMTexture *> *seen = [NSMutableArray array];
    for (unsigned i = 0; i < VMG_MAX_COLOR + 2; i++) {
        id<MTLTexture> tex = i < VMG_MAX_COLOR ? desc.colorAttachments[i].texture
                           : i == VMG_MAX_COLOR ? desc.depthAttachment.texture : desc.stencilAttachment.texture;
        if (![(id)tex isKindOfClass:[VMTexture class]]) continue;
        VMTexture *t = (VMTexture *)tex;
        for (VMTexture *o in seen)
            if (o != t && o.vmg == t.vmg && t.memorylessShared) { [t unshareMemoryless]; break; }
        [seen addObject:t];
    }
    BOOL all = VMCapTraceOn() && VMCaptureFile("vmg-capture-all");
    if (VMCapTraceOn() && (desc.colorAttachments[1].texture || all) && VMPassCaptureRoom() &&
        VMCaptureFile("vmg-capture"))
        _cap = [[VMPassCapture alloc] initWithPass:desc all:all];   // only while the trigger files are there
    for (unsigned i = 0; i < VMG_MAX_COLOR; i++) {
        MTLRenderPassColorAttachmentDescriptor *c = desc.colorAttachments[i];
        if (!c.texture) continue;
        VMAttachment(&pass.color[i], c, keep);
        MTLClearColor cc = c.clearColor;
        pass.color[i].clear[0] = cc.red; pass.color[i].clear[1] = cc.green; pass.color[i].clear[2] = cc.blue; pass.color[i].clear[3] = cc.alpha;
        [cb writeTexture:c.texture];
    }
    VMAttachment(&pass.depth, desc.depthAttachment, keep);
    pass.depth.clear[0] = desc.depthAttachment.clearDepth;
    VMAttachment(&pass.stencil, desc.stencilAttachment, keep);
    pass.stencil.clear_stencil = desc.stencilAttachment.clearStencil;
    pass.width = (uint32_t)desc.renderTargetWidth;
    pass.height = (uint32_t)desc.renderTargetHeight;
    pass.layers = (uint32_t)desc.renderTargetArrayLength;
    pass.samples = (uint32_t)desc.defaultRasterSampleCount;
    if ([desc respondsToSelector:@selector(tileWidth)]) { _tileW = (uint32_t)desc.tileWidth; _tileH = (uint32_t)desc.tileHeight; }
    if (!_tileW) _tileW = 16;
    if (!_tileH) _tileH = 16;
    VMBuffer *vis = (VMBuffer *)desc.visibilityResultBuffer;
    if (vis) [keep addObject:vis];
    pass.visibility = vis.vmg;
    for (id k in keep) [cb keepAlive:k];
    VMDevice *d = _device;
    VMPassScaleInit();
    if (gScale > 0) _scale = [VMPassScale new];
    VMPassScale *scale = _scale;
    [cb recordCommand:^{
        vmg_pass_desc p = pass;
        p.scale = scale ? scale->value : 0;
        vmg_cmd_begin_pass(d.vmg, &p);
    }];
    TSMtlStat(TSStatPasses, 1);
    return self;
}

// The store action of a colour attachment whose descriptor said MTLStoreActionUnknown, given once the draws are encoded.
- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)index {
    VMDevice *d = _device;
    enum vmg_store store = VMStore(action);
    [_cb recordCommand:^{ vmg_cmd_set_color_store(d.vmg, (unsigned)index, store); }];
}

- (void)endEncoding {
    if (_scale) _scale->value = _scaleHit && !VMCaptureFile("vmg-pass-scale-off") ? gScale : 0;
    [_cap finish];
    _cap = nil;
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_end_pass(d.vmg); }];
    [super endEncoding];
}

#pragma mark State

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)state {
    if ([(id)state isKindOfClass:[VMTilePipelineState class]]) {   // tile pipeline: used by dispatchThreadsPerTile
        _tile = (VMTilePipelineState *)state;
        [_cb keepAlive:state];
        return;
    }
    VMRenderPipelineState *p = (VMRenderPipelineState *)state;
    _pipeline = p;
    if (_scale && VMNamesMatchScale(p.functionNames)) _scaleHit = YES;
    [_cap pipeline:p];
    [_cb keepAlive:p];
    if (!p.vmg) return;
    VMDevice *d = _device;
    vmg_render_pipeline *rp = p.vmg;
    [_cb recordCommand:^{ vmg_cmd_set_render_pipeline(d.vmg, rp); }];
}

- (void)dispatchThreadsPerTile:(MTLSize)threads {
    static _Atomic int lines;
    if (VMCapTraceOn() && atomic_fetch_add(&lines, 1) < 64)
        fprintf(stderr, "vmg: pass %p: tile dispatch (the pass is split)\n", (__bridge void *)self);
    vmg_compute_pipeline *k = _tile.kernel.vmg;
    if (!k) return;
    VMDevice *d = _device;
    uint32_t tx = (uint32_t)threads.width, ty = (uint32_t)threads.height, tz = (uint32_t)MAX(threads.depth, 1);
    uint32_t tw = _tileW, tt = _tileH;
    [_cb recordCommand:^{ uint32_t th[3] = { tx, ty, tz }; vmg_cmd_dispatch_tile(d.vmg, k, tw, tt, th); }];
}
- (NSUInteger)tileWidth { return _tileW; }
- (NSUInteger)tileHeight { return _tileH; }
// Tile function arguments: the compute stage's bindings (the tile kernel runs as compute)
- (void)setTileBytes:(const void *)p length:(NSUInteger)l atIndex:(NSUInteger)i { [self bindBytes:p length:l index:i stage:VMG_COMPUTE]; }
- (void)setTileBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [self bindBuffer:b offset:o index:i stage:VMG_COMPUTE]; }
- (void)setTileTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [self bindTexture:t index:i stage:VMG_COMPUTE]; }
- (void)setTileSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [self bindSampler:s index:i stage:VMG_COMPUTE]; }

- (void)setViewport:(MTLViewport)v {
    VMDevice *d = _device;
    vmg_viewport vp = { v.originX, v.originY, v.width, v.height, v.znear, v.zfar };
    if (_cap) [_cap line:[NSString stringWithFormat:@"viewport %g %g %g %g %g %g", v.originX, v.originY, v.width, v.height, v.znear, v.zfar]];
    [_cb recordCommand:^{ vmg_cmd_set_viewport(d.vmg, &vp); }];
}
- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count { if (count) [self setViewport:viewports[0]]; }
- (void)setScissorRect:(MTLScissorRect)r {
    if (_cap) [_cap line:[NSString stringWithFormat:@"scissor %lu %lu %lu %lu", (unsigned long)r.x, (unsigned long)r.y,
                          (unsigned long)r.width, (unsigned long)r.height]];
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_set_scissor(d.vmg, (uint32_t)r.x, (uint32_t)r.y, (uint32_t)r.width, (uint32_t)r.height); }];
}
- (void)setScissorRects:(const MTLScissorRect *)rects count:(NSUInteger)count { if (count) [self setScissorRect:rects[0]]; }

// Raster state is kept here and sent whole (vmg caches the rasterizer objects).
- (void)sendRaster:(uint8_t)cull winding:(uint8_t)winding fill:(uint8_t)fill clip:(uint8_t)clip {
    if (_cap) [_cap line:[NSString stringWithFormat:@"raster %u %u %u %u", cull, winding, fill, clip]];
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_set_raster(d.vmg, cull, winding, fill, clip); }];
}
- (void)setCullMode:(MTLCullMode)mode { _cull = (uint8_t)mode; [self sendRaster:_cull winding:_winding fill:_fill clip:_clip]; }
- (void)setFrontFacingWinding:(MTLWinding)w { _winding = (uint8_t)w; [self sendRaster:_cull winding:_winding fill:_fill clip:_clip]; }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { _fill = (uint8_t)m; [self sendRaster:_cull winding:_winding fill:_fill clip:_clip]; }
- (void)setDepthClipMode:(MTLDepthClipMode)m { _clip = (uint8_t)m; [self sendRaster:_cull winding:_winding fill:_fill clip:_clip]; }
- (void)setDepthBias:(float)bias slopeScale:(float)slope clamp:(float)clamp {
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_set_depth_bias(d.vmg, bias, slope, clamp); }];
}
- (void)setDepthStencilState:(id<MTLDepthStencilState>)state {
    VMDepthStencilState *s = (VMDepthStencilState *)state;
    if (_cap) {
        MTLDepthStencilDescriptor *e = s.desc;
        NSString *(^face)(MTLStencilDescriptor *) = ^NSString *(MTLStencilDescriptor *f) {
            return f ? [NSString stringWithFormat:@"%lu,%lu,%lu,%lu,%u,%u", (unsigned long)f.stencilCompareFunction,
                        (unsigned long)f.stencilFailureOperation, (unsigned long)f.depthFailureOperation,
                        (unsigned long)f.depthStencilPassOperation, f.readMask, f.writeMask] : @"-";
        };
        [_cap line:[NSString stringWithFormat:@"dss %@ depth=%lu dwrite=%d front=%@ back=%@", s.label ?: @"-",
                    (unsigned long)e.depthCompareFunction, e.depthWriteEnabled, face(e.frontFaceStencil), face(e.backFaceStencil)]];
    }
    [_cb keepAlive:s];
    VMDevice *d = _device;
    vmg_dsa *dsa = s.vmg;
    [_cb recordCommand:^{ vmg_cmd_set_dsa(d.vmg, dsa); }];
}
- (void)setStencilReferenceValue:(uint32_t)v { [self setStencilFrontReferenceValue:v backReferenceValue:v]; }
- (void)setStencilFrontReferenceValue:(uint32_t)front backReferenceValue:(uint32_t)back {
    if (_cap) [_cap line:[NSString stringWithFormat:@"sref %u %u", front, back]];
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_set_stencil_ref(d.vmg, front, back); }];
}
- (void)setBlendColorRed:(float)r green:(float)g blue:(float)b alpha:(float)a {
    if (_cap) [_cap line:[NSString stringWithFormat:@"blendcolor %g %g %g %g", r, g, b, a]];
    VMDevice *d = _device;
    [_cb recordCommand:^{ float c[4] = { r, g, b, a }; vmg_cmd_set_blend_color(d.vmg, c); }];
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset {
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_set_visibility(d.vmg, (uint8_t)mode, offset); }];
}

#pragma mark Bindings

- (void)bindBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset index:(NSUInteger)index stage:(enum vmg_stage)stage {
    VMDevice *d = _device;
    VMBuffer *b = (VMBuffer *)buffer;
    [_cap buffer:buffer offset:offset index:index stage:(int)stage];
    if (b) [_cb keepAlive:b];
    vmg_resource *r = b.vmg;
    [_cb recordCommand:^{ vmg_cmd_set_buffer(d.vmg, stage, (unsigned)index, r, offset, 0); }];
}
- (void)bindOffset:(NSUInteger)offset index:(NSUInteger)index stage:(enum vmg_stage)stage {
    [_cap offset:offset index:index stage:(int)stage];
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_set_buffer_offset(d.vmg, stage, (unsigned)index, offset); }];
}
- (void)bindBytes:(const void *)bytes length:(NSUInteger)length index:(NSUInteger)index stage:(enum vmg_stage)stage {
    NSUInteger off = 0;
    VMBuffer *chunk = [_cb inlineBufferWithBytes:bytes length:length offset:&off];
    [self bindBuffer:chunk offset:off index:index stage:stage];
}
- (void)bindTexture:(id<MTLTexture>)texture index:(NSUInteger)index stage:(enum vmg_stage)stage {
    VMDevice *d = _device;
    VMTexture *t = (VMTexture *)texture;
    if (stage < 3 && index < 64) {
        BOOL traced = [t isKindOfClass:[VMTexture class]] && t.traced;
        if (traced) {
            VMTraceCompressed(@"bind %p (%lux%lu format %lu) stage %d slot %lu, pipeline %@", t, (unsigned long)t.width,
                              (unsigned long)t.height, (unsigned long)t.pixelFormat, (int)stage, (unsigned long)index,
                              _pipeline.functionNames);
            _tracedSlots[stage] |= 1ull << index;
        } else {
            _tracedSlots[stage] &= ~(1ull << index);
        }
    }
    [_cap texture:texture index:index stage:(int)stage];
    if (t) [_cb keepAlive:t];
    [_cb useSurface:texture.iosurface];
    vmg_texture *v = t.vmg;
    [_cb recordCommand:^{ vmg_cmd_set_texture(d.vmg, stage, (unsigned)index, v); }];
}
- (void)bindSampler:(id<MTLSamplerState>)sampler index:(NSUInteger)index stage:(enum vmg_stage)stage {
    VMSamplerState *s = (VMSamplerState *)sampler;
    [self bindSampler:sampler index:index stage:stage lodMin:s.lodMin lodMax:s.lodMax];
}

- (void)bindSampler:(id<MTLSamplerState>)sampler index:(NSUInteger)index stage:(enum vmg_stage)stage lodMin:(float)mn lodMax:(float)mx {
    VMDevice *d = _device;
    VMSamplerState *s = (VMSamplerState *)sampler;
    [_cap sampler:([s isKindOfClass:[VMSamplerState class]] ? s : nil) index:index stage:(int)stage lodMin:mn lodMax:mx];
    if (stage == VMG_FRAGMENT && index < 16) _fragSamplers[index] = [s isKindOfClass:[VMSamplerState class]] ? s : nil;
    if (s) [_cb keepAlive:s];
    vmg_sampler *v = s.vmg;
    [_cb recordCommand:^{ vmg_cmd_set_sampler(d.vmg, stage, (unsigned)index, v, mn, mx); }];
}

- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [self bindBuffer:b offset:o index:i stage:VMG_VERTEX]; }
- (void)setVertexBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o attributeStride:(NSUInteger)s atIndex:(NSUInteger)i { [self bindBuffer:b offset:o index:i stage:VMG_VERTEX]; }
- (void)setVertexBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { [self bindOffset:o index:i stage:VMG_VERTEX]; }
- (void)setVertexBytes:(const void *)p length:(NSUInteger)l atIndex:(NSUInteger)i { [self bindBytes:p length:l index:i stage:VMG_VERTEX]; }
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained *)b offsets:(const NSUInteger *)o withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) [self setVertexBuffer:b[k] offset:o[k] atIndex:r.location + k];
}
- (void)setVertexTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [self bindTexture:t index:i stage:VMG_VERTEX]; }
- (void)setVertexTextures:(const id<MTLTexture> __unsafe_unretained *)t withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) [self setVertexTexture:t[k] atIndex:r.location + k];
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [self bindSampler:s index:i stage:VMG_VERTEX]; }
- (void)setVertexSamplerState:(id<MTLSamplerState>)s lodMinClamp:(float)mn lodMaxClamp:(float)mx atIndex:(NSUInteger)i { [self bindSampler:s index:i stage:VMG_VERTEX lodMin:mn lodMax:mx]; }
- (void)setVertexSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)s withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) [self setVertexSamplerState:s[k] atIndex:r.location + k];
}
// SPI: Photos binds each grid tile's texture and sampler in one call
- (void)setVertexTexture:(id<MTLTexture>)t atTextureIndex:(NSUInteger)ti samplerState:(id<MTLSamplerState>)s atSamplerIndex:(NSUInteger)si {
    [self setVertexTexture:t atIndex:ti];
    [self setVertexSamplerState:s atIndex:si];
}
- (void)setFragmentBuffer:(id<MTLBuffer>)b offset:(NSUInteger)o atIndex:(NSUInteger)i { [self bindBuffer:b offset:o index:i stage:VMG_FRAGMENT]; }
- (void)setFragmentBufferOffset:(NSUInteger)o atIndex:(NSUInteger)i { [self bindOffset:o index:i stage:VMG_FRAGMENT]; }
- (void)setFragmentBytes:(const void *)p length:(NSUInteger)l atIndex:(NSUInteger)i { [self bindBytes:p length:l index:i stage:VMG_FRAGMENT]; }
- (void)setFragmentBuffers:(const id<MTLBuffer> __unsafe_unretained *)b offsets:(const NSUInteger *)o withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) [self setFragmentBuffer:b[k] offset:o[k] atIndex:r.location + k];
}
- (void)setFragmentTexture:(id<MTLTexture>)t atIndex:(NSUInteger)i { [self bindTexture:t index:i stage:VMG_FRAGMENT]; }
- (void)setFragmentTextures:(const id<MTLTexture> __unsafe_unretained *)t withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) [self setFragmentTexture:t[k] atIndex:r.location + k];
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s atIndex:(NSUInteger)i { [self bindSampler:s index:i stage:VMG_FRAGMENT]; }
- (void)setFragmentSamplerState:(id<MTLSamplerState>)s lodMinClamp:(float)mn lodMaxClamp:(float)mx atIndex:(NSUInteger)i { [self bindSampler:s index:i stage:VMG_FRAGMENT lodMin:mn lodMax:mx]; }
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)s withRange:(NSRange)r {
    for (NSUInteger k = 0; k < r.length; k++) [self setFragmentSamplerState:s[k] atIndex:r.location + k];
}
// SPI: Photos binds each grid tile's texture and sampler in one call
- (void)setFragmentTexture:(id<MTLTexture>)t atTextureIndex:(NSUInteger)ti samplerState:(id<MTLSamplerState>)s atSamplerIndex:(NSUInteger)si {
    [self setFragmentTexture:t atIndex:ti];
    [self setFragmentSamplerState:s atIndex:si];
}

#pragma mark Draws

- (void)draw:(vmg_draw_info)info index:(id<MTLBuffer>)index indirect:(id<MTLBuffer>)indirect {
    if (_tracedSlots[0] | _tracedSlots[1] | _tracedSlots[2]) {
        NSMutableString *samplers = [NSMutableString string];
        for (int i = 0; i < 16; i++) {
            if (_fragSamplers[i]) [samplers appendFormat:@" [s%d %@]", i, _fragSamplers[i].traceState];
        }
        VMTraceCompressed(@"draw in pass %p with compressed texture(s) bound (vertex 0x%llx fragment 0x%llx): pipeline %@ %@%@; %@;%@",
                          (__bridge void *)self, _tracedSlots[VMG_VERTEX], _tracedSlots[VMG_FRAGMENT], _pipeline.functionNames,
                          _pipeline.vmg ? @"drawn" : @"NOT TRANSLATED, skipped: ", _pipeline.vmg ? @"" : _pipeline.failure,
                          _pipeline.fragmentResources, samplers);
    }
    [_cap draw:info index:index];
    if (!_pipeline.vmg) return;   // pipeline not translated: skipped (logged at creation)
    VMDevice *d = _device;
    VMBuffer *ib = (VMBuffer *)index, *ind = (VMBuffer *)indirect;
    if (ib) [_cb keepAlive:ib];
    if (ind) [_cb keepAlive:ind];
    [_cb recordCommand:^{
        vmg_draw_info i2 = info;
        i2.index_buffer = ib.vmg;
        i2.indirect = ind.vmg;
        vmg_cmd_draw(d.vmg, &i2);
    }];
    if (_cap && VMCaptureDraws()) {
        VMPassCapture *cap = _cap;
        unsigned k = cap.draws - 1;
        [_cb recordCommand:^{ [cap readback:d.vmg draw:k]; }];
    }
    TSMtlStat(TSStatDraws, 1);
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count
         instanceCount:(NSUInteger)instances baseInstance:(NSUInteger)base {
    if (!count || !instances) return;
    vmg_draw_info i = { .primitive = (uint8_t)type, .start = (uint32_t)start, .count = (uint32_t)count,
                        .instance_count = (uint32_t)instances, .base_instance = (uint32_t)base };
    [self draw:i index:nil indirect:nil];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count instanceCount:(NSUInteger)n {
    [self drawPrimitives:type vertexStart:start vertexCount:count instanceCount:n baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)type vertexStart:(NSUInteger)start vertexCount:(NSUInteger)count {
    [self drawPrimitives:type vertexStart:start vertexCount:count instanceCount:1 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances
                   baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance {
    if (!count || !instances || !buffer) return;
    vmg_draw_info i = { .primitive = (uint8_t)type, .count = (uint32_t)count, .instance_count = (uint32_t)instances,
                        .base_instance = (uint32_t)baseInstance, .index_offset = offset,
                        .index_size = indexType == MTLIndexTypeUInt16 ? 2 : 4, .base_vertex = (int32_t)baseVertex };
    [self draw:i index:buffer indirect:nil];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instances {
    [self drawIndexedPrimitives:type indexCount:count indexType:indexType indexBuffer:buffer indexBufferOffset:offset
                  instanceCount:instances baseVertex:0 baseInstance:0];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexCount:(NSUInteger)count indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer indexBufferOffset:(NSUInteger)offset {
    [self drawIndexedPrimitives:type indexCount:count indexType:indexType indexBuffer:buffer indexBufferOffset:offset
                  instanceCount:1 baseVertex:0 baseInstance:0];
}
- (void)drawPrimitives:(MTLPrimitiveType)type indirectBuffer:(id<MTLBuffer>)buffer indirectBufferOffset:(NSUInteger)offset {
    vmg_draw_info i = { .primitive = (uint8_t)type, .indirect_offset = offset, .instance_count = 1 };
    [self draw:i index:nil indirect:buffer];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset indirectBuffer:(id<MTLBuffer>)indirect indirectBufferOffset:(NSUInteger)ioff {
    vmg_draw_info i = { .primitive = (uint8_t)type, .index_offset = offset, .index_size = indexType == MTLIndexTypeUInt16 ? 2 : 4,
                        .indirect_offset = ioff, .instance_count = 1 };
    [self draw:i index:buffer indirect:indirect];
}

#pragma mark Barriers and residency

- (void)recordBarrier {
    static _Atomic int lines;
    if (VMCapTraceOn() && atomic_fetch_add(&lines, 1) < 64)
        fprintf(stderr, "vmg: pass %p: barrier between draws (the pass is split)\n", (__bridge void *)self);
    VMDevice *d = _device;
    [_cb recordCommand:^{ vmg_cmd_barrier(d.vmg); }];
}
#if TARGET_OS_OSX
- (void)textureBarrier { [self recordBarrier]; }
#endif
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before { [self recordBarrier]; }
- (void)memoryBarrierWithResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count
                       afterStages:(MTLRenderStages)after beforeStages:(MTLRenderStages)before { [self recordBarrier]; }
// Resources the GPU reaches only through argument buffers or GPU addresses: kept until the command buffer completes
// (a NoCopy buffer's deallocator must not run while a job still uses its pages).
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage { if (resource) [_cb keepAlive:resource]; }
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages {
    if (resource) [_cb keepAlive:resource];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count usage:(MTLResourceUsage)usage {
    for (NSUInteger i = 0; i < count; i++) if (resources[i]) [_cb keepAlive:resources[i]];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)count usage:(MTLResourceUsage)usage
                stages:(MTLRenderStages)stages {
    for (NSUInteger i = 0; i < count; i++) if (resources[i]) [_cb keepAlive:resources[i]];
}
- (void)useHeap:(id<MTLHeap>)heap { if (heap) [_cb keepAlive:heap]; }
- (void)useHeap:(id<MTLHeap>)heap stages:(MTLRenderStages)stages { if (heap) [_cb keepAlive:heap]; }
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)count {
    for (NSUInteger i = 0; i < count; i++) if (heaps[i]) [_cb keepAlive:heaps[i]];
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)count stages:(MTLRenderStages)stages {
    for (NSUInteger i = 0; i < count; i++) if (heaps[i]) [_cb keepAlive:heaps[i]];
}
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages {}
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages {}
@end

id<MTLRenderCommandEncoder> VMNewRenderEncoder(VMCommandBuffer *cb, MTLRenderPassDescriptor *desc) {
    return [[VMRenderEncoder alloc] initWithCommandBuffer:cb descriptor:desc];
}

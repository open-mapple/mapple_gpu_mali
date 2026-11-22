// SPDX-License-Identifier: GPL-3.0-or-later
// Pass capture (with the capability trace on, while <dir>/vmg-capture exists): a render pass with two or more colour attachments that draws a
// compressed texture (any pass while <dir>/vmg-capture-all exists too) is written out whole, for tests/cafetch-replay to rebuild: the attachments, each pipeline's
// descriptor and function constants, every binding and draw in order, the bytes of the buffers each draw has bound
// and of the compressed textures. At most six passes per process, to <dir>/vmg-stats/pass-<pid>-<n>/
// (script.txt, b<n>.bin); writing vmg-capture-all again allows six more. <dir> is where vmg-capture was found.
// VMG_CAPTURE_DRAWS=1 (2): also colour attachment 0 (all of them) after every draw, as the GPU left it, into
// d<draw>-c<attachment>.bin, listed in draws.txt (tests/readback-diff.py compares two such passes).
// VMG_CAPTURE_BLOB_KB=N: each bound buffer and index buffer is kept up to N KB (default 64, at most 65536).
#import "VMPrivate.h"
#import <objc/runtime.h>
#import <stdatomic.h>
#include "../vmg_shm_stats.h"
#include <sys/stat.h>

static const void *const kConstantsKey = &kConstantsKey;
static const void *const kBaseKey = &kBaseKey;
static _Atomic int written;     // passes this process has written since vmg-capture-all last changed: at most six

// Where trigger files are looked for, in order: the process's own temporary directory (where VMG_STDERR=auto writes
// vmgerr; the only place a sandboxed process such as WidgetRenderer or a poster extension can write), then
// /private/var/tmp/. Each ends in '/'.
const char *VMCaptureDir(int i) {
    static char own[PATH_MAX];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!confstr(_CS_DARWIN_USER_TEMP_DIR, own, sizeof own)) strlcpy(own, "/private/var/tmp/", sizeof own);
    });
    return i == 0 ? own : i == 1 ? "/private/var/tmp/" : NULL;
}

// The directory holding trigger file `name`, or NULL.
static const char *VMCaptureDirOf(const char *name) {
    for (int i = 0; VMCaptureDir(i); i++) {
        char path[PATH_MAX];
        snprintf(path, sizeof path, "%s%s", VMCaptureDir(i), name);
        if (access(path, F_OK) == 0) return VMCaptureDir(i);
    }
    return NULL;
}

BOOL VMCaptureFile(const char *name) { return VMCaptureDirOf(name) != NULL; }

BOOL VMPassCaptureRoom(void) {
    static _Atomic long armed;  // vmg-capture-all's modification time when the count started
    struct stat st;
    char path[PATH_MAX];
    const char *dir = VMCaptureDirOf("vmg-capture-all");
    snprintf(path, sizeof path, "%svmg-capture-all", dir ? dir : "/private/var/tmp/");
    if (stat(path, &st) == 0 && st.st_mtime != atomic_load(&armed)) {
        atomic_store(&armed, st.st_mtime);
        atomic_store(&written, 0);
    }
    return atomic_load(&written) < 6;
}

// base: the library function it was made from, when the caller named the specialisation (RenderBox).
void VMCaptureSetConstants(id function, NSString *base, NSString *line) {
    if (function && line) objc_setAssociatedObject(function, kConstantsKey, line, OBJC_ASSOCIATION_COPY);
    if (function && base && ![base isEqualToString:[function name]])
        objc_setAssociatedObject(function, kBaseKey, base, OBJC_ASSOCIATION_COPY);
}

@implementation VMPassCapture {
    NSMutableString *_script;
    NSMutableArray<NSData *> *_blobs;
    NSMutableDictionary<NSData *, NSNumber *> *_blobIndex;
    NSMutableSet *_pipes;
    struct { __unsafe_unretained id<MTLBuffer> buf; NSUInteger off; } _bufs[2][31];
    BOOL _compressed, _all;
    VMTexture *_att[8];
    unsigned _attLevel[8], _attSlice[8], _draws;
    NSString *_dir;                 // set when written; the per-draw readbacks run later, on the GPU queue
}

static NSUInteger VMCaptureBlobLimit(void) {
    static NSUInteger limit;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        long kb = getenv("VMG_CAPTURE_BLOB_KB") ? atol(getenv("VMG_CAPTURE_BLOB_KB")) : 64;
        limit = (NSUInteger)(kb < 1 ? 64 : kb > 65536 ? 65536 : kb) << 10;
    });
    return limit;
}

int VMCaptureDraws(void) {
    static int mode = -1;
    if (mode < 0) mode = getenv("VMG_CAPTURE_DRAWS") ? atoi(getenv("VMG_CAPTURE_DRAWS")) : 0;
    return mode;
}

- (instancetype)initWithPass:(MTLRenderPassDescriptor *)desc all:(BOOL)all {
    if (!(self = [super init])) return nil;
    _all = all;
    _script = [NSMutableString string];
    _blobs = [NSMutableArray array];
    _blobIndex = [NSMutableDictionary dictionary];
    _pipes = [NSMutableSet set];
    [_script appendFormat:@"pass w=%lu h=%lu\n", (unsigned long)desc.renderTargetWidth, (unsigned long)desc.renderTargetHeight];
    for (unsigned i = 0; i < 8; i++) {
        MTLRenderPassColorAttachmentDescriptor *c = desc.colorAttachments[i];
        if (!c.texture) continue;
        MTLClearColor k = c.clearColor;
        [_script appendFormat:@"att %u fmt=%lu w=%lu h=%lu storage=%lu load=%lu store=%lu clear=%g,%g,%g,%g\n", i,
         (unsigned long)c.texture.pixelFormat, (unsigned long)c.texture.width, (unsigned long)c.texture.height,
         (unsigned long)c.texture.storageMode, (unsigned long)c.loadAction, (unsigned long)c.storeAction, k.red, k.green,
         k.blue, k.alpha];
        if ([(id)c.texture isKindOfClass:[VMTexture class]] && i < 8) {
            _att[i] = (VMTexture *)c.texture;
            _attLevel[i] = (unsigned)c.level;
            _attSlice[i] = (unsigned)c.slice;
        }
    }
    MTLRenderPassDepthAttachmentDescriptor *z = desc.depthAttachment;
    MTLRenderPassStencilAttachmentDescriptor *st = desc.stencilAttachment;
    if (z.texture)
        [_script appendFormat:@"zs depth fmt=%lu w=%lu h=%lu storage=%lu load=%lu store=%lu clear=%g\n",
         (unsigned long)z.texture.pixelFormat, (unsigned long)z.texture.width, (unsigned long)z.texture.height,
         (unsigned long)z.texture.storageMode, (unsigned long)z.loadAction, (unsigned long)z.storeAction, z.clearDepth];
    if (st.texture)
        [_script appendFormat:@"zs stencil fmt=%lu w=%lu h=%lu storage=%lu load=%lu store=%lu clear=%u same=%d\n",
         (unsigned long)st.texture.pixelFormat, (unsigned long)st.texture.width, (unsigned long)st.texture.height,
         (unsigned long)st.texture.storageMode, (unsigned long)st.loadAction, (unsigned long)st.storeAction, st.clearStencil,
         st.texture == z.texture];
    return self;
}

- (unsigned)draws { return _draws; }

// GPU queue, after draw k (counted as in the script's draw lines, from 0).
- (void)readback:(vmg_device *)dev draw:(unsigned)k {
    if (!_dir) return;
    NSMutableString *list = [NSMutableString string];
    for (unsigned i = 0; i < 8; i++) {
        if (!_att[i] || (i && VMCaptureDraws() < 2)) continue;
        uint32_t w = 0, h = 0, bpp = 0;
        const char *fmt = "";
        void *px = vmg_texture_snapshot(dev, _att[i].vmg, _attLevel[i], _attSlice[i], &w, &h, &bpp, &fmt);
        if (!px) {
            [list appendFormat:@"d %u c %u none\n", k, i];
            continue;
        }
        [[NSData dataWithBytesNoCopy:px length:(NSUInteger)w * h * bpp freeWhenDone:YES]
            writeToFile:[_dir stringByAppendingFormat:@"/d%u-c%u.bin", k, i] atomically:NO];
        [list appendFormat:@"d %u c %u fmt=%s w=%u h=%u bpp=%u\n", k, i, fmt, w, h, bpp];
    }
    NSFileHandle *f = [NSFileHandle fileHandleForWritingAtPath:[_dir stringByAppendingPathComponent:@"draws.txt"]];
    if (!f) {
        [[NSFileManager defaultManager] createFileAtPath:[_dir stringByAppendingPathComponent:@"draws.txt"] contents:nil attributes:nil];
        f = [NSFileHandle fileHandleForWritingAtPath:[_dir stringByAppendingPathComponent:@"draws.txt"]];
    }
    [f seekToEndOfFile];
    [f writeData:[list dataUsingEncoding:NSUTF8StringEncoding]];
    [f closeFile];
}

- (unsigned)blob:(NSData *)d {
    NSNumber *n = _blobIndex[d];
    if (n) return n.unsignedIntValue;
    _blobIndex[d] = @(_blobs.count);
    [_blobs addObject:d];
    return (unsigned)_blobs.count - 1;
}

- (void)pipeline:(VMRenderPipelineState *)p {
    MTLRenderPipelineDescriptor *d = p.traceDescriptor;
    NSValue *key = [NSValue valueWithNonretainedObject:p];
    [_script appendFormat:@"use %p\n", (__bridge void *)p];
    if (!d || [_pipes containsObject:key]) return;
    [_pipes addObject:key];
    [_script appendFormat:@"pipe %p vfn=%@ ffn=%@ samples=%lu depth=%lu stencil=%lu a2c=%d\n", (__bridge void *)p,
     d.vertexFunction.name, d.fragmentFunction.name, (unsigned long)d.rasterSampleCount,
     (unsigned long)d.depthAttachmentPixelFormat, (unsigned long)d.stencilAttachmentPixelFormat, d.alphaToCoverageEnabled];
    for (unsigned i = 0; i < 8; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[i];
        if (c.pixelFormat == MTLPixelFormatInvalid) continue;
        [_script appendFormat:@"pca %p %u fmt=%lu mask=%lu blend=%d rgbop=%lu aop=%lu srgb=%lu drgb=%lu sa=%lu da=%lu\n",
         (__bridge void *)p, i, (unsigned long)c.pixelFormat, (unsigned long)c.writeMask, c.blendingEnabled,
         (unsigned long)c.rgbBlendOperation, (unsigned long)c.alphaBlendOperation, (unsigned long)c.sourceRGBBlendFactor,
         (unsigned long)c.destinationRGBBlendFactor, (unsigned long)c.sourceAlphaBlendFactor,
         (unsigned long)c.destinationAlphaBlendFactor];
    }
    MTLVertexDescriptor *v = d.vertexDescriptor;
    for (unsigned i = 0; i < 31; i++) {
        MTLVertexAttributeDescriptor *a = v.attributes[i];
        if (a.format != MTLVertexFormatInvalid)
            [_script appendFormat:@"pva %p %u fmt=%lu off=%lu buf=%lu\n", (__bridge void *)p, i, (unsigned long)a.format,
             (unsigned long)a.offset, (unsigned long)a.bufferIndex];
        MTLVertexBufferLayoutDescriptor *l = v.layouts[i];
        if (l.stride)
            [_script appendFormat:@"pvl %p %u stride=%lu step=%lu rate=%lu\n", (__bridge void *)p, i, (unsigned long)l.stride,
             (unsigned long)l.stepFunction, (unsigned long)l.stepRate];
    }
    NSString *vc = objc_getAssociatedObject(d.vertexFunction, kConstantsKey), *fc = objc_getAssociatedObject(d.fragmentFunction, kConstantsKey);
    if (vc) [_script appendFormat:@"pconst %p v %@\n", (__bridge void *)p, vc];
    if (fc) [_script appendFormat:@"pconst %p f %@\n", (__bridge void *)p, fc];
    NSString *vb = objc_getAssociatedObject(d.vertexFunction, kBaseKey), *fb = objc_getAssociatedObject(d.fragmentFunction, kBaseKey);
    if (vb) [_script appendFormat:@"pbase %p v %@\n", (__bridge void *)p, vb];
    if (fb) [_script appendFormat:@"pbase %p f %@\n", (__bridge void *)p, fb];
}

- (void)buffer:(id<MTLBuffer>)b offset:(NSUInteger)o index:(NSUInteger)i stage:(int)s {
    if (s > 1 || i >= 31) return;
    _bufs[s][i].buf = b;
    _bufs[s][i].off = o;
}

- (void)offset:(NSUInteger)o index:(NSUInteger)i stage:(int)s {
    if (s <= 1 && i < 31) _bufs[s][i].off = o;
}

- (void)texture:(id<MTLTexture>)t index:(NSUInteger)i stage:(int)s {
    if (!t) { [_script appendFormat:@"tex %d %lu none\n", s, (unsigned long)i]; return; }
    NSData *bytes = [t isKindOfClass:[VMTexture class]] ? ((VMTexture *)t).noCopyData : nil;
    if (bytes) _compressed = YES;
    [_script appendFormat:@"tex %d %lu fmt=%lu w=%lu h=%lu levels=%lu storage=%lu usage=%lu swizzle=%u,%u,%u,%u blob=%d\n", s,
     (unsigned long)i, (unsigned long)t.pixelFormat, (unsigned long)t.width, (unsigned long)t.height,
     (unsigned long)t.mipmapLevelCount, (unsigned long)t.storageMode, (unsigned long)t.usage, t.swizzle.red,
     t.swizzle.green, t.swizzle.blue, t.swizzle.alpha, bytes ? (int)[self blob:bytes] : -1];
}

- (void)sampler:(VMSamplerState *)smp index:(NSUInteger)i stage:(int)s lodMin:(float)mn lodMax:(float)mx {
    BOOL bind = smp && (mn != smp.lodMin || mx != smp.lodMax);   // setSamplerState:lodMinClamp:lodMaxClamp:atIndex:
    [_script appendFormat:@"smp %d %lu %@%@\n", s, (unsigned long)i, smp ? smp.traceState : @"none",
     bind ? [NSString stringWithFormat:@" bindlod %g..%g", mn, mx] : @""];
}

- (void)line:(NSString *)l {
    [_script appendFormat:@"%@\n", l];
}

- (void)draw:(vmg_draw_info)info index:(id<MTLBuffer>)index {
    for (int s = 0; s < 2; s++)
        for (unsigned i = 0; i < 31; i++) {
            id<MTLBuffer> b = _bufs[s][i].buf;
            if (!b || !b.contents || _bufs[s][i].off >= b.length) continue;
            NSUInteger n = MIN(b.length - _bufs[s][i].off, VMCaptureBlobLimit());
            [_script appendFormat:@"buf %d %u blob=%u\n", s, i,
             [self blob:[NSData dataWithBytes:(uint8_t *)b.contents + _bufs[s][i].off length:n]]];
        }
    int ib = -1;
    if (index && index.contents) {
        NSUInteger n = MIN(index.length - info.index_offset, VMCaptureBlobLimit());
        ib = (int)[self blob:[NSData dataWithBytes:(uint8_t *)index.contents + info.index_offset length:n]];
    }
    [_script appendFormat:@"draw prim=%u start=%u count=%u instances=%u base_vertex=%d base_instance=%u index=%d index_size=%u\n",
     (unsigned)info.primitive, info.start, info.count, info.instance_count, info.base_vertex, info.base_instance, ib,
     info.index_size];
    _draws++;
}

- (void)finish {
    if (!_compressed && !_all) return;
    int n = atomic_fetch_add(&written, 1);
    if (n >= 6) return;
    const char *armed = VMCaptureDirOf("vmg-capture");    // written next to the trigger
    NSString *stats = [NSString stringWithFormat:@"%svmg-stats", armed ? armed : VMCaptureDir(1)];
    NSString *dir = [stats stringByAppendingFormat:@"/pass-%d-%d", getpid(), n];
    mkdir(stats.UTF8String, 0777);
    mkdir(dir.UTF8String, 0777);
    [_script writeToFile:[dir stringByAppendingPathComponent:@"script.txt"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    for (NSUInteger i = 0; i < _blobs.count; i++)
        [_blobs[i] writeToFile:[dir stringByAppendingFormat:@"/b%lu.bin", (unsigned long)i] atomically:NO];
    _dir = dir;
    fprintf(stderr, "vmg: pass captured to %s (%lu blobs)\n", dir.UTF8String, (unsigned long)_blobs.count);
}
@end

// SPDX-License-Identifier: GPL-3.0-or-later
// Mapple Metal - the device. _MTLDevice implements libraries, functions and family queries; we supply the driver part
// (resources, queues, pipelines, limits) on vmg (Gallium: llvmpipe on the Mac, Panfrost on the phone).
//
// Creation: Metal.framework on iOS calls -initWithAcceleratorPort: on the class named by the kernel service's
// MetalPluginClassName (docs/PIANO-GPU.md, G0). Tests create it with VMCreateDevice() / TSMtlCreateDevice().
#import "VMPrivate.h"
#import <objc/runtime.h>
#import <os/lock.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <TargetConditionals.h>
#import <sys/sysctl.h>
#import "../../vgpu/iokit_compat.h"   // io_service_t, IORegistryEntryGetRegistryEntryID (no IOKit headers in the iOS SDK)

// Implemented by _MTLDevice (checked at runtime), not declared in its header.
@interface _MTLDevice (VMLibraries)
- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)error;
- (void)initFeatureQueries;
@end

// MTLDeviceFeatureProfile. macOS: 10001 = Mac2 + Common1..3 (probed by metal-shim). iOS 16: an A10's profile
// (Apple3: iOS GPU family 3 but not 4), chosen at runtime with +[_MTLDevice featureProfile:supportsFeatureSet:].
// Apple3 rather than the A11's Apple4 on purpose: Apple4 adds tile shading and imageblocks, which Valhall lacks, and
// CoreAnimation then downsamples its blurs with tile shaders (tile_downsample_*); as an A10 it takes the paths that
// every shader of its iOS 16 library translates for (137/141, the 4 missing are those tile kernels).
// VMG_FEATURE_PROFILE overrides; VMG_APPLE4=1 picks the Apple4 profile.
@interface _MTLDevice (VMProfiles)
+ (BOOL)featureProfile:(unsigned long long)profile supportsFeatureSet:(MTLFeatureSet)set;
@end
static unsigned long long VMFeatureProfileValue(void) {
    static unsigned long long profile;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *env = getenv("VMG_FEATURE_PROFILE");
        if (env) { profile = strtoull(env, NULL, 0); return; }
#if TARGET_OS_IPHONE
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if ([_MTLDevice respondsToSelector:@selector(featureProfile:supportsFeatureSet:)])
            for (unsigned long long p = 0; p < 64; p++) {
                BOOL apple4 = getenv("VMG_APPLE4") != NULL;
                MTLFeatureSet want = apple4 ? MTLFeatureSet_iOS_GPUFamily4_v2 : MTLFeatureSet_iOS_GPUFamily3_v4;
                MTLFeatureSet above = apple4 ? MTLFeatureSet_iOS_GPUFamily5_v1 : MTLFeatureSet_iOS_GPUFamily4_v1;
                if ([_MTLDevice featureProfile:p supportsFeatureSet:want] && ![_MTLDevice featureProfile:p supportsFeatureSet:above]) {
                    profile = p;
                    break;
                }
            }
#pragma clang diagnostic pop
        if (!profile) TSMtlWarn(@"no Apple3/Apple4 feature profile found; set VMG_FEATURE_PROFILE");
        else TSMtlLog(@"feature profile %llu", profile);
#else
        profile = 10001;
#endif
    });
    return profile;
}

// Capability trace (VMG_CAPTRACE=1, also from vmg.env, or a vmg-captrace trigger file at the process's start): each distinct
// question a framework asks the device, with the answer, once, on stderr ("vmg: cap"); the selectors are the device
// queries in QuartzCore's selector references. Also every specialised function's constant values ("vmg: fn"), so the
// draw trace (pipeline names with the fragment function's address) shows what CoreAnimation asked each shader to do.
BOOL VMCapTraceOn(void) {
    static int on = -1;
    if (on < 0) {
        vmg_load_env();         // asked from +initialize, before any device has read vmg.env
        on = getenv("VMG_CAPTRACE") != NULL || VMCaptureFile("vmg-captrace");
        if (on) fprintf(stderr, "vmg: capture trigger files looked for in %s, then %s\n", VMCaptureDir(0), VMCaptureDir(1));
    }
    return on;
}

// Logged the first time and whenever the answer changes, with who asked (the caller's symbol).
void VMCapNoteFrom(NSString *question, uint64_t answer, const void *caller) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static NSMutableDictionary<NSString *, NSNumber *> *last;
    static int lines;
    os_unfair_lock_lock(&lock);
    if (!last) last = [NSMutableDictionary dictionary];
    NSNumber *was = last[question];
    BOOL log = lines < 300 && (!was || was.unsignedLongLongValue != answer);
    if (log) { last[question] = @(answer); lines++; }
    os_unfair_lock_unlock(&lock);
    if (!log) return;
    Dl_info info = {0};
    const char *who = caller && dladdr(caller, &info) && info.dli_sname ? info.dli_sname : "?";
    const char *img = info.dli_fname ? strrchr(info.dli_fname, '/') : NULL;
    fprintf(stderr, "vmg: cap %s = %llu%s (from %s in %s)\n", question.UTF8String, (unsigned long long)answer,
            was ? " (changed)" : "", who, img ? img + 1 : "?");
}
void VMCapNote(NSString *question, uint64_t answer) { VMCapNoteFrom(question, answer, __builtin_return_address(0)); }

// Integer or BOOL answers with at most one integer argument.
static void VMCapWrap(Class cls, SEL sel) {
    Method m = class_getInstanceMethod(cls, sel);
    const char *types = m ? method_getTypeEncoding(m) : NULL;
    unsigned args = m ? method_getNumberOfArguments(m) - 2 : 0;
    if (!types || args > 1 || !strchr("BcCiIqQ", types[0])) return;
    IMP orig = method_getImplementation(m);
    char ret = types[0];
    IMP imp = imp_implementationWithBlock(^uint64_t(id self, uint64_t a) {
        uint64_t v = ((uint64_t (*)(id, SEL, uint64_t))orig)(self, sel, a);
        v &= strchr("BcC", ret) ? 0xff : strchr("iI", ret) ? 0xffffffffull : ~0ull;
        VMCapNoteFrom(args ? [NSString stringWithFormat:@"%s%llu", sel_getName(sel), (unsigned long long)a] : @(sel_getName(sel)), v,
                      __builtin_return_address(0));
        return v;
    });
    if (!class_addMethod(cls, sel, imp, types)) method_setImplementation(m, imp);
}

static NSString *VMConstantsLine(MTLFunctionConstantValues *values) {
    NSString *d = values.description;
    NSRange brace = [d rangeOfString:@"{"];
    if (brace.location != NSNotFound) d = [d substringFromIndex:brace.location];
    NSArray *words = [d componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [[words filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
}

static void VMFunctionNote(id<MTLFunction> f, NSString *name, MTLFunctionConstantValues *values) {
    static _Atomic int lines;
    if (!f || !values) return;
    NSString *line = VMConstantsLine(values);
    VMCaptureSetConstants(f, name, line);
    if (atomic_fetch_add(&lines, 1) < 160)
        fprintf(stderr, "vmg: fn %p %s: %s\n", (__bridge void *)f, name.UTF8String, line.UTF8String);
}

static void VMCapTraceInstall(Class device) {
    for (NSString *name in @[ @"supportsFamily:", @"supportsFeatureSet:", @"supportsExtendedXR10Formats",
                              @"supportsMemorylessRenderTargets", @"supportsNativeHardwareFP16", @"supportsRasterOrderGroups",
                              @"supportsSIMDGroup", @"supportsTileShaders", @"supportsYCBCRFormats12",
                              @"supportsYCBCRPackedFormats12", @"minimumLinearTextureAlignmentForPixelFormat:",
                              @"maxTextureWidth2D", @"maxTextureHeight2D", @"maxFragmentSamplers", @"maxFragmentTextures",
                              @"maxColorAttachments", @"minConstantBufferAlignmentBytes" ])
        VMCapWrap(device, NSSelectorFromString(name));
    Class lib = NSClassFromString(@"_MTLLibrary");
    SEL byDesc = @selector(newFunctionWithDescriptor:error:), byName = @selector(newFunctionWithName:constantValues:error:);
    Method md = lib ? class_getInstanceMethod(lib, byDesc) : NULL, mn = lib ? class_getInstanceMethod(lib, byName) : NULL;
    if (md) {
        IMP orig = method_getImplementation(md);
        method_setImplementation(md, imp_implementationWithBlock(^id(id self, MTLFunctionDescriptor *d, NSError **e) {
            id f = ((id (*)(id, SEL, id, NSError **))orig)(self, byDesc, d, e);
            VMFunctionNote(f, d.name, d.constantValues);
            return f;
        }));
    }
    if (mn) {
        IMP orig = method_getImplementation(mn);
        method_setImplementation(mn, imp_implementationWithBlock(^id(id self, NSString *n, MTLFunctionConstantValues *v, NSError **e) {
            id f = ((id (*)(id, SEL, id, id, NSError **))orig)(self, byName, n, v, e);
            VMFunctionNote(f, n, v);
            return f;
        }));
    }
}

// SPI MTLTextureLayout, asked for by ImageIO's .atx writer and reader, CoreAnimation's compressed images and CoreUI.
// This device's "tiled" memory is linear, the layout newTextureWithBytesNoCopy: reads: mip levels one after another,
// rows of blocks. The watermark is stored in every .atx file; the reader refuses files whose watermark differs (an
// Apple GPU's, or the empty files written while this device had no layout).
typedef struct { uint64_t w[2]; } VMWatermark;

@interface VMTextureLayout : NSObject
- (instancetype)initWithDescriptor:(MTLTextureDescriptor *)desc;
@end

@implementation VMTextureLayout {
    TSPixelFormatInfo _pf;
    NSUInteger _w, _h, _levels, _size;
}
- (instancetype)initWithDescriptor:(MTLTextureDescriptor *)desc {
    _pf = TSPixelFormatGetInfo(desc.pixelFormat);
    if (!_pf.bytesPerBlock || desc.textureType != MTLTextureType2D || desc.arrayLength != 1 || desc.sampleCount > 1)
        return nil;
    if (!(self = [super init])) return nil;
    _w = desc.width; _h = desc.height; _levels = MAX(desc.mipmapLevelCount, 1);
    _size = [self offsetOfLevel:_levels];
    return self;
}
- (NSUInteger)blocksWide:(NSUInteger)level { return (MAX(_w >> level, 1) + _pf.blockWidth - 1) / _pf.blockWidth; }
- (NSUInteger)blocksHigh:(NSUInteger)level { return (MAX(_h >> level, 1) + _pf.blockHeight - 1) / _pf.blockHeight; }
- (NSUInteger)offsetOfLevel:(NSUInteger)level {
    NSUInteger off = 0;
    for (NSUInteger l = 0; l < level; l++) off += [self blocksWide:l] * [self blocksHigh:l] * _pf.bytesPerBlock;
    return off;
}
- (NSUInteger)size { return _size; }
- (NSUInteger)alignment { return 16384; }
- (VMWatermark)watermark { return (VMWatermark){ { 0x4d6170706c65564dull, 0x4c696e6561723031ull } }; }   // "MappleVM" "Linear01"
- (MTLSize)copyGranularity { return MTLSizeMake(_pf.blockWidth, _pf.blockHeight, 1); }
- (void)initializeTextureMemory:(void *)memory { memset(memory, 0, _size); }
- (void)finalizeTextureMemory:(void *)memory {}
// Calls one block row at a time: copy(texture row, linear row, bytes).
- (void)rowsOfLevel:(NSUInteger)level region:(MTLRegion)r linearBytesPerRow:(NSUInteger)lbpr
               copy:(void (^)(NSUInteger tex, NSUInteger lin, NSUInteger n))copy {
    if (level >= _levels) return;
    NSUInteger bw = [self blocksWide:level], bh = [self blocksHigh:level], bpb = _pf.bytesPerBlock;
    NSUInteger x0 = r.origin.x / _pf.blockWidth, y0 = r.origin.y / _pf.blockHeight;
    NSUInteger x1 = MIN((r.origin.x + r.size.width + _pf.blockWidth - 1) / _pf.blockWidth, bw);
    NSUInteger y1 = MIN((r.origin.y + r.size.height + _pf.blockHeight - 1) / _pf.blockHeight, bh);
    if (x0 >= x1) return;
    NSUInteger base = [self offsetOfLevel:level];
    for (NSUInteger y = y0; y < y1; y++)
        copy(base + (y * bw + x0) * bpb, (y - y0) * lbpr, (x1 - x0) * bpb);
}
- (void)copyFromLinearBytes:(const void *)bytes linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)row
        linearBytesPerImage:(NSUInteger)image toTextureMemory:(void *)memory textureSlice:(NSUInteger)slice
               textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region {
    if (slice) return;
    const uint8_t *src = (const uint8_t *)bytes + offset;
    [self rowsOfLevel:level region:region linearBytesPerRow:row copy:^(NSUInteger tex, NSUInteger lin, NSUInteger n) {
        memcpy((uint8_t *)memory + tex, src + lin, n);
    }];
}
- (void)copyFromTextureMemory:(const void *)memory textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level
                textureRegion:(MTLRegion)region toLinearBytes:(void *)bytes linearOffset:(NSUInteger)offset
            linearBytesPerRow:(NSUInteger)row linearBytesPerImage:(NSUInteger)image {
    if (slice) return;
    uint8_t *dst = (uint8_t *)bytes + offset;
    [self rowsOfLevel:level region:region linearBytesPerRow:row copy:^(NSUInteger tex, NSUInteger lin, NSUInteger n) {
        memcpy(dst + lin, (const uint8_t *)memory + tex, n);
    }];
}
@end

@interface VMHeap : TSMtlInert <MTLHeap>
- (instancetype)initWithDevice:(VMDevice *)device descriptor:(MTLHeapDescriptor *)desc;
@end

@implementation VMDevice {
    NSString *_name;
    _Atomic int64_t _allocated;
    io_service_t _accelerator;
    NSMutableArray<VMBuffer *> *_inlineChunks;
}

static const void *const VMGPUQueueKey = &VMGPUQueueKey;

+ (void)initialize {
    if (self != [VMDevice class]) return;
    TSMtlInstallCatchAll(self);
    Protocol *spi = objc_getProtocol("MTLDeviceSPI");
    if (spi) class_addProtocol(self, spi);
    if (VMCapTraceOn()) VMCapTraceInstall(self);
    VMFunctionReflectionInstall();
}

- (instancetype)initWithDriver:(const char *)driver {
    if (!(self = [super init])) return nil;
    char err[256] = "";
    _vmg = vmg_device_create(driver, err, sizeof err);
    if (!_vmg) {
        TSMtlError(@"vmg device: %s", err);
        return nil;
    }
    const vmg_device_info *info = vmg_device_get_info(_vmg);
    _name = [NSString stringWithUTF8String:info->name];
    // Every frame's replay and submits run here: interactive work (it ran at whatever QoS the blocks carried).
    _gpuQueue = dispatch_queue_create("org.openmapple.metal.gpu",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_queue_set_specific(_gpuQueue, VMGPUQueueKey, (__bridge void *)self, NULL);
    _completionQueue = dispatch_queue_create("org.openmapple.metal.completion",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    [self fillLimits];
    [self initGPUFamilySupport];
    // _MTLAddDevice makes the feature queries (memoryless, native FP16, ...) only after the device exists; until then
    // they answer NO, and backboardd asks before that. Made here, they give the profile's answers from the start.
    if ([_MTLDevice instancesRespondToSelector:@selector(initFeatureQueries)]) [self initFeatureQueries];
    TSMtlInstallLayerTuning();
    VMShmStatsInit();
    VMWatchMemoryPressure(_gpuQueue);
    TSMtlLog(@"device ready: %@ (%s)", _name, info->driver);
    return self;
}

// iOS: Metal.framework (_MTLRegisterDevices) with the IOAcceleratorES service.
_Atomic uint64_t gVMPressureEvents, gVMPressureFreed;

// libdispatch's private flags: this process passed its own memory limit's warning level, or the limit itself.
#ifndef DISPATCH_MEMORYPRESSURE_PROC_LIMIT_WARN
#define DISPATCH_MEMORYPRESSURE_PROC_LIMIT_WARN 0x10
#define DISPATCH_MEMORYPRESSURE_PROC_LIMIT_CRITICAL 0x20
#endif

// A memory pressure notification gives Mesa's BO cache back to the system, unless kern.mapple_gpu_pressure is 0. GPU
// memory counts in this process's footprint (the kernel's mp_gpu_footprint), so this is what memorystatus asks for:
// system-wide pressure, or this process nearing its own jetsam limit (a separate source, so the first works without it).
static void VMWatchMemoryPressure(dispatch_queue_t queue)
{
    static dispatch_source_t sources[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const uintptr_t masks[2] = { DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
                                     DISPATCH_MEMORYPRESSURE_PROC_LIMIT_WARN | DISPATCH_MEMORYPRESSURE_PROC_LIMIT_CRITICAL };
        for (int i = 0; i < 2; i++) {
            dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, masks[i], queue);
            if (!source) continue;
            dispatch_source_set_event_handler(source, ^{
                int on = 1;
                size_t len = sizeof on;
                if (sysctlbyname("kern.mapple_gpu_pressure", &on, &len, NULL, 0) != 0) on = 1;
                if (!on) return;
                atomic_fetch_add_explicit(&gVMPressureEvents, 1, memory_order_relaxed);
                atomic_fetch_add_explicit(&gVMPressureFreed, vmg_bo_cache_empty(), memory_order_relaxed);
            });
            dispatch_resume(source);
            sources[i] = source;
        }
    });
}

- (instancetype)initWithAcceleratorPort:(io_service_t)port {
    if ((self = [self initWithDriver:NULL])) _accelerator = port;
    return self;
}

- (void)dealloc {
    // The last reference often goes away inside a release block running on the GPU queue itself.
    vmg_device *v = _vmg;
    if (!v) return;
    if (self.isOnGPUQueue) vmg_device_destroy(v);
    else dispatch_sync(_gpuQueue, ^{ vmg_device_destroy(v); });
}

- (BOOL)isOnGPUQueue { return dispatch_get_specific(VMGPUQueueKey) == (__bridge void *)self; }
- (void)gpuSync:(dispatch_block_t)block { if (self.isOnGPUQueue) block(); else dispatch_sync(_gpuQueue, block); }
- (void)gpuAsync:(dispatch_block_t)block { dispatch_async(_gpuQueue, block); }
- (VMBuffer *)takeInlineChunk:(NSUInteger)length {
    @synchronized (self) {
        VMBuffer *chunk = _inlineChunks.lastObject;
        if (chunk && chunk.length == length) { [_inlineChunks removeLastObject]; return chunk; }
    }
    return (VMBuffer *)[self newBufferWithLength:length options:MTLResourceStorageModeShared];
}
- (void)returnInlineChunk:(VMBuffer *)chunk {
    @synchronized (self) {
        if (!_inlineChunks) _inlineChunks = [NSMutableArray array];
        if (_inlineChunks.count < 16) [_inlineChunks addObject:chunk];
    }
}
- (void)trackAllocation:(int64_t)delta {
    atomic_fetch_add(&_allocated, delta);
    atomic_fetch_add_explicit(&gTSMtlAllocatedBytes, delta, memory_order_relaxed);
}

// The base class answers several limit queries from its _limits struct, whose fields differ between OS versions
// (iOS 16 lacks macOS's maxAccelerationStructureLevels, and _supportedGPUFamilies follows it there). The field
// offsets are read from the ivar's type encoding ({?="name"I"name"f..."name"Q}), so fields are set by name.
static NSDictionary<NSString *, NSNumber *> *VMLimitOffsets(Ivar ivar, size_t *size) {
    const char *enc = ivar_getTypeEncoding(ivar);
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    const char *p = enc ? strchr(enc, '=') : NULL;
    size_t off = 0;
    while (p && *++p == '"') {
        const char *end = strchr(p + 1, '"');
        if (!end) return nil;
        NSString *name = [[NSString alloc] initWithBytes:p + 1 length:(NSUInteger)(end - p - 1) encoding:NSUTF8StringEncoding];
        char t = end[1];
        size_t sz = t == 'Q' || t == 'q' || t == 'd' ? 8 : t == 'I' || t == 'i' || t == 'f' ? 4 : 0;
        if (!sz) return nil;
        off = (off + sz - 1) & ~(sz - 1);
        d[name] = @((off << 4) | sz);
        off += sz;
        p = end + 1;
    }
    if (size) *size = (off + 7) & ~(size_t)7;
    return d;
}

- (void)fillLimits {
    Ivar ivar = class_getInstanceVariable([_MTLDevice class], "_limits");
    size_t size = 0;
    NSDictionary<NSString *, NSNumber *> *offsets = ivar ? VMLimitOffsets(ivar, &size) : nil;
    if (!offsets.count) { TSMtlWarn(@"_MTLDevice _limits not found or not parsable, limits not written"); return; }
    uint8_t *base = (uint8_t *)(__bridge void *)self + ivar_getOffset(ivar);
    memset(base, 0, size);
    const vmg_device_info *info = vmg_device_get_info(_vmg);
    void (^set)(NSString *, double) = ^(NSString *name, double v) {
        NSNumber *n = offsets[name];
        if (!n) return;
        size_t off = n.unsignedLongValue >> 4, sz = n.unsignedLongValue & 15;
        if ([name isEqualToString:@"maxLineWidth"] || [name isEqualToString:@"maxPointSize"]) { float f = (float)v; memcpy(base + off, &f, 4); }
        else if (sz == 8) { uint64_t q = (uint64_t)v; memcpy(base + off, &q, 8); }
        else { uint32_t u = (uint32_t)v; memcpy(base + off, &u, 4); }
    };
    set(@"maxColorAttachments", 8);
    set(@"maxVertexAttributes", 31);
    for (NSString *stage in @[@"Vertex", @"Fragment", @"Compute"]) {
        set([NSString stringWithFormat:@"max%@Buffers", stage], 31);
        set([NSString stringWithFormat:@"max%@Textures", stage], 31);
        set([NSString stringWithFormat:@"max%@Samplers", stage], 16);
        set([NSString stringWithFormat:@"max%@InlineDataSize", stage], 4096);
    }
    set(@"maxInterpolants", 31);
    set(@"maxInterpolatedComponents", 124);
    set(@"maxComputeLocalMemorySizes", info->max_shared_memory);
    set(@"maxComputeThreadgroupMemory", info->max_shared_memory);
    set(@"maxTotalComputeThreadsPerThreadgroup", info->max_threads_per_group);
    set(@"maxComputeThreadgroupMemoryAlignmentBytes", 16);
    set(@"maxLineWidth", 1);
    set(@"maxPointSize", 511);
    set(@"maxVisibilityQueryOffset", 65528);
    set(@"minConstantBufferAlignmentBytes", 4);
    set(@"minBufferNoCopyAlignmentBytes", 16384);
    for (NSString *f in @[@"maxTextureWidth1D", @"maxTextureWidth2D", @"maxTextureHeight2D"]) set(f, info->max_texture_2d);
    for (NSString *f in @[@"maxTextureWidth3D", @"maxTextureHeight3D", @"maxTextureDepth3D"]) set(f, info->max_texture_3d);
    set(@"maxTextureDimensionCube", info->max_texture_cube);
    set(@"maxTextureLayers", info->max_texture_layers);
    for (NSString *f in @[@"linearTextureAlignmentBytes", @"linearTextureArrayAlignmentBytes", @"iosurfaceTextureAlignmentBytes",
                          @"iosurfaceReadOnlyTextureAlignmentBytes", @"deviceLinearTextureAlignmentBytes",
                          @"deviceLinearReadOnlyTextureAlignmentBytes"]) set(f, 64);
    set(@"maxFunctionConstantIndices", 65536);
    set(@"maxTessellationFactor", 16);
    set(@"maxIndirectBuffers", 31); set(@"maxIndirectTextures", 31); set(@"maxIndirectSamplers", 16);
    set(@"maxIndirectSamplersPerDevice", 1024);
    set(@"maxFenceInstances", 16384);
    set(@"maxViewportCount", 1);
    set(@"maxVertexAmplificationFactor", 1); set(@"maxVertexAmplificationCount", 1);
    set(@"maxTextureBufferWidth", 1 << 27);
    set(@"maxComputeAttributes", 31);
    set(@"maxIOCommandsInFlight", 16);
    set(@"maxConstantBufferArguments", 31);
    set(@"maxBufferLength", (double)self.maxBufferLength);
}

#pragma mark Identity and limits

- (NSString *)name { return _name; }
// SPI: the target architecture of the backend compiler ({type, subtype, name}; AGX G13G: {0x142, 0x30000, "g13g"}).
// _MTLDevice returns NULL, and MTLPipelineLibraryBuilder::newLibraryWithFile (CA::OGL::new_metal_context, i.e.
// backboardd at boot) dereferences it. Zeros + our name are what Metal itself uses for devices without it: no
// precompiled pipeline matches, everything is compiled from AIR.
typedef struct { uint64_t type; uint32_t subtype; const char *name; } VMTargetDeviceArch;
- (const VMTargetDeviceArch *)targetDeviceInfo {
    static const VMTargetDeviceArch arch = { 0, 0, "mapple_mali_g57" };
    return &arch;
}
- (NSString *)familyName { return @"Mali"; }
- (NSString *)productName { return _name; }
- (NSString *)vendorName { return @"ARM"; }
- (unsigned long long)featureProfile { return VMFeatureProfileValue(); }
// The IOAcceleratorES service's id on iOS; a stable synthetic one when there is no service (tests on the Mac).
- (uint64_t)registryID {
    uint64_t id = 0;
    if (_accelerator) IORegistryEntryGetRegistryEntryID(_accelerator, &id);
    return id ? id : 0x4d41504c47505531ull;   // 'MAPLGPU1'
}
- (unsigned int)acceleratorPort { return _accelerator; }
- (uint64_t)dedicatedMemorySize { return 0; }
- (uint64_t)sharedMemorySize { return vmg_device_get_info(_vmg)->video_memory; }
- (BOOL)metalAssertionsEnabled { return NO; }
- (void)setMetalAssertionsEnabled:(BOOL)enabled {}
#if TARGET_OS_OSX
- (MTLDeviceLocation)location { return MTLDeviceLocationBuiltIn; }
- (NSUInteger)locationNumber { return 0; }
#endif
- (BOOL)isLowPower { return YES; }
- (BOOL)isHeadless { return NO; }
- (BOOL)isRemovable { return NO; }
- (BOOL)hasUnifiedMemory { return YES; }
- (uint64_t)maxTransferRate { return 0; }
- (uint64_t)peerGroupID { return 0; }
- (uint32_t)peerIndex { return 0; }
- (uint32_t)peerCount { return 0; }
- (uint64_t)recommendedMaxWorkingSetSize { return vmg_device_get_info(_vmg)->video_memory; }
- (NSUInteger)currentAllocatedSize { return (NSUInteger)MAX(atomic_load(&_allocated), 0); }
- (NSUInteger)maxBufferLength { return 256ull << 20; }
- (MTLSize)maxThreadsPerThreadgroup {
    NSUInteger n = vmg_device_get_info(_vmg)->max_threads_per_group;
    return MTLSizeMake(n, n, 64);
}
- (NSUInteger)maxThreadgroupMemoryLength { return vmg_device_get_info(_vmg)->max_shared_memory; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { return vmg_format_supported(_vmg, (MTLPixelFormat)VM_PF_D24S8, YES, NO); }
- (BOOL)supportsSampleCount:(NSUInteger)count { return count == 1 || (count <= vmg_device_get_info(_vmg)->max_samples && vmg_device_sample_count(_vmg, (uint32_t)count) == count); }
- (BOOL)supportsTextureSampleCount:(NSUInteger)count { return [self supportsSampleCount:count]; }
- (BOOL)supportsVertexAmplificationCount:(NSUInteger)count { return count == 1; }
- (BOOL)supportsBCTextureCompression { return vmg_format_supported(_vmg, MTLPixelFormatBC1_RGBA, NO, YES); }
- (BOOL)isBCTextureCompressionSupported { return self.supportsBCTextureCompression; }
- (BOOL)areProgrammableSamplePositionsSupported { return NO; }
- (BOOL)supportsRaytracing { return NO; }
- (BOOL)supportsRaytracingFromRender { return NO; }
- (BOOL)supportsFunctionPointers { return NO; }
- (BOOL)supportsFunctionPointersFromRender { return NO; }
- (BOOL)supportsDynamicLibraries { return NO; }
- (BOOL)supportsRenderDynamicLibraries { return NO; }
- (BOOL)supports32BitFloatFiltering { return YES; }
- (BOOL)supports32BitMSAA { return YES; }
- (BOOL)supportsQueryTextureLOD { return YES; }
- (BOOL)supportsShaderBarycentricCoordinates { return NO; }
- (BOOL)supportsPrimitiveMotionBlur { return NO; }
- (BOOL)areRasterOrderGroupsSupported { return NO; }
- (BOOL)areBarycentricCoordsSupported { return NO; }
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTier1; }
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier1; }
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format { return 64; }
- (NSUInteger)minimumLinearTextureAlignmentForPixelFormat:(MTLPixelFormat)format { return 64; }
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)t pixelFormat:(MTLPixelFormat)f sampleCount:(NSUInteger)s { return MTLSizeMake(0, 0, 0); }

#pragma mark Resources

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return [[VMBuffer alloc] initWithDevice:self length:length options:options bytes:NULL deallocator:nil];
}
- (id<MTLBuffer>)newBufferWithBytes:(const void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options {
    VMBuffer *b = [[VMBuffer alloc] initWithDevice:self length:length options:options bytes:NULL deallocator:nil];
    if (b && pointer) memcpy(b.contents, pointer, length);
    return b;
}
- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length options:(MTLResourceOptions)options
                              deallocator:(void (^)(void *, NSUInteger))deallocator {
    return [[VMBuffer alloc] initWithDevice:self length:length options:options bytes:pointer deallocator:deallocator];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    return [[VMTexture alloc] initWithDevice:self descriptor:desc iosurface:NULL plane:0];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc iosurface:(IOSurfaceRef)surface plane:(NSUInteger)plane {
    return [[VMTexture alloc] initWithDevice:self descriptor:desc iosurface:surface plane:plane];
}
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)desc isHeapOrBufferBacked:(BOOL)backed {
    return [[VMTextureLayout alloc] initWithDescriptor:desc];
}
// SPI: CoreAnimation's compressed images (CA::OGL::MetalContext::update_texture, the ASTC .atx snapshots of the lock
// screen posters). On Apple GPUs the bytes are in the GPU's own tiled layout; here they are in VMTextureLayout's,
// which is linear: rows of blocks, mip levels one after another. They are copied into an ordinary texture; the
// deallocator gets them back when the texture is released.
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)desc
                                deallocator:(void (^)(void *, NSUInteger))deallocator {
    if (desc.textureType != MTLTextureType2D || desc.arrayLength != 1) {
        TSMtlError(@"newTextureWithBytesNoCopy: texture type %lu x %lu not handled", (unsigned long)desc.textureType,
                   (unsigned long)desc.arrayLength);
        return nil;
    }
    static _Atomic int logged;
    if (atomic_fetch_add(&logged, 1) < 64) {
        const uint8_t *b = bytes;
        fprintf(stderr, "vmg: compressed image %lux%lu format %lu, %lu levels, storage %lu, %lu bytes at +0x%lx: "
                "%02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x %02x%02x%02x%02x\n", (unsigned long)desc.width,
                (unsigned long)desc.height, (unsigned long)desc.pixelFormat, (unsigned long)desc.mipmapLevelCount,
                (unsigned long)desc.storageMode, (unsigned long)length, (unsigned long)((uintptr_t)bytes & 0x3fff),
                b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]);
    }
    VMTexture *t = [[VMTexture alloc] initWithDevice:self descriptor:desc iosurface:NULL plane:0];
    TSPixelFormatInfo pf = TSPixelFormatGetInfo(desc.pixelFormat);
    NSUInteger w = desc.width, h = desc.height, off = 0;
    for (NSUInteger lvl = 0; t && lvl < desc.mipmapLevelCount; lvl++) {
        NSUInteger bpr = (w + pf.blockWidth - 1) / pf.blockWidth * pf.bytesPerBlock;
        NSUInteger size = bpr * ((h + pf.blockHeight - 1) / pf.blockHeight);
        if (off + size > length) break;
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:lvl withBytes:(const uint8_t *)bytes + off bytesPerRow:bpr];
        off += size;
        w = MAX(w / 2, 1);
        h = MAX(h / 2, 1);
    }
    if (t) [t setNoCopyBytes:bytes length:length deallocator:deallocator];
    else if (deallocator) deallocator(bytes, length);
    return t;
}
- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return (MTLSizeAndAlign){ (length + 255) & ~(NSUInteger)255, 256 };
}
- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)desc {
    TSPixelFormatInfo pf = TSPixelFormatGetInfo(desc.pixelFormat);
    NSUInteger size = 0, w = desc.width, h = desc.height, d = desc.depth;
    for (NSUInteger lvl = 0; lvl < desc.mipmapLevelCount; lvl++) {
        size += ((w + pf.blockWidth - 1) / pf.blockWidth) * ((h + pf.blockHeight - 1) / pf.blockHeight) * pf.bytesPerBlock * d;
        w = MAX(w / 2, 1); h = MAX(h / 2, 1); d = MAX(d / 2, 1);
    }
    NSUInteger slices = desc.arrayLength * (desc.textureType == MTLTextureTypeCube || desc.textureType == MTLTextureTypeCubeArray ? 6 : 1);
    return (MTLSizeAndAlign){ (size * slices * desc.sampleCount + 4095) & ~(NSUInteger)4095, 4096 };
}
- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)desc {
    return (id<MTLSamplerState>)[[VMSamplerState alloc] initWithDevice:self samplerDescriptor:desc];
}
- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)desc {
    return (id<MTLDepthStencilState>)[[VMDepthStencilState alloc] initWithDevice:self depthStencilDescriptor:desc];
}
- (id<MTLFence>)newFence {
    // One serial GPU queue: fences between encoders of a queue are implied by submission order.
    return (id<MTLFence>)[[TSMtlInert alloc] initWithDevice:self protocols:@[@protocol(MTLFence)]];
}
- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)desc { return [[VMHeap alloc] initWithDevice:self descriptor:desc]; }

#pragma mark Pipelines

// VMG_ISA_STRICT=1 (tests of the ISA compiler): a pipeline the driver cannot draw with is an error, not an inert state.
static BOOL VMStrictFailure(NSString *failure, NSError **error) {
    const char *strict = getenv("VMG_ISA_STRICT"), *isa = getenv("VMG_ISA");
    if (!failure || !strict || *strict == '0' || !isa || *isa == '0') return NO;
    if (error) *error = [NSError errorWithDomain:@"MappleMetal" code:1 userInfo:@{ NSLocalizedDescriptionKey : failure }];
    return YES;
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)desc error:(NSError **)error {
    VMRenderPipelineState *p = [[VMRenderPipelineState alloc] initWithDevice:self descriptor:desc error:error];
    return VMStrictFailure(p.failure, error) ? nil : p;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)desc options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection error:(NSError **)error {
    if (reflection) *reflection = nil;
    return [self newRenderPipelineStateWithDescriptor:desc error:error];
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)desc completionHandler:(MTLNewRenderPipelineStateCompletionHandler)handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:&error];
        handler(state, error);
    });
}
- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)desc options:(MTLPipelineOption)options
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:&error];
        handler(state, nil, error);
    });
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)desc options:(MTLPipelineOption)options
                                                            reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection error:(NSError **)error {
    if (reflection) *reflection = nil;
    VMTilePipelineState *p = [[VMTilePipelineState alloc] initWithDevice:self descriptor:desc error:error];
    return VMStrictFailure(p.failure, error) ? nil : p;
}
- (void)newRenderPipelineStateWithTileDescriptor:(MTLTileRenderPipelineDescriptor *)desc options:(MTLPipelineOption)options
                               completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLRenderPipelineState> s = [self newRenderPipelineStateWithTileDescriptor:desc options:options reflection:nil error:&error];
        handler(s, nil, error);
    });
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function error:(NSError **)error {
    VMComputePipelineState *p = [[VMComputePipelineState alloc] initWithDevice:self function:function error:error];
    return VMStrictFailure(p.failure, error) ? nil : p;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error {
    if (reflection) *reflection = nil;
    return [self newComputePipelineStateWithFunction:function error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)desc options:(MTLPipelineOption)options
                                                          reflection:(MTLAutoreleasedComputePipelineReflection *)reflection error:(NSError **)error {
    if (reflection) *reflection = nil;
    MTLLinkedFunctions *linked = [desc respondsToSelector:@selector(linkedFunctions)] ? desc.linkedFunctions : nil;
    VMComputePipelineState *p = [[VMComputePipelineState alloc] initWithDevice:self function:desc.computeFunction linked:linked error:error];
    return VMStrictFailure(p.failure, error) ? nil : p;
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)function completionHandler:(MTLNewComputePipelineStateCompletionHandler)handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLComputePipelineState> s = [self newComputePipelineStateWithFunction:function error:&error];
        handler(s, error);
    });
}
- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)function options:(MTLPipelineOption)options
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)handler {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLComputePipelineState> s = [self newComputePipelineStateWithFunction:function error:&error];
        handler(s, nil, error);
    });
}
// Archives hold native binaries of other GPUs and pipelines here never read them: a file's archive opens empty.
// Refusing it (nil) aborted Camera, which puts the archive into binaryArchives unchecked (CAMLiquidShutterRenderer).
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)desc error:(NSError **)error {
    if (desc.url) desc = [MTLBinaryArchiveDescriptor new];
    return [super newBinaryArchiveWithDescriptor:desc error:error];
}
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)desc
                                                       maxCommandCount:(NSUInteger)count options:(MTLResourceOptions)options {
    return (id<MTLIndirectCommandBuffer>)[[TSMtlInert alloc] initWithDevice:self protocols:@[@protocol(MTLIndirectCommandBuffer)]];
}

#pragma mark Commands

/* MTLCommandQueueDescriptor is iOS 18 API: not in iOS 16's Metal (nor in an iOS 17 SDK), so looked up at run time. */
- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(id)desc {
    return [[VMCommandQueue alloc] initWithDevice:self descriptor:desc];
}
- (id<MTLCommandQueue>)newCommandQueue { return [self newCommandQueueWithDescriptor:[NSClassFromString(@"MTLCommandQueueDescriptor") new]]; }
- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)count {
    id desc = [NSClassFromString(@"MTLCommandQueueDescriptor") new];
    [desc setValue:@(count) forKey:@"maxCommandBufferCount"];
    return [self newCommandQueueWithDescriptor:desc];
}
@end

#pragma mark - Heap (placement not emulated: each sub-allocation is an ordinary resource)

@implementation VMHeap {
    MTLHeapDescriptor *_desc;
    _Atomic int64_t _used;
}
- (instancetype)initWithDevice:(VMDevice *)device descriptor:(MTLHeapDescriptor *)desc {
    if ((self = [super initWithDevice:device protocols:@[@protocol(MTLHeap)]])) _desc = [desc copy];
    return self;
}
- (MTLStorageMode)storageMode { return _desc.storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _desc.cpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _desc.hazardTrackingMode; }
- (MTLResourceOptions)resourceOptions { return _desc.resourceOptions; }
- (MTLHeapType)type { return _desc.type; }
- (NSUInteger)size { return _desc.size; }
- (NSUInteger)usedSize { return (NSUInteger)atomic_load(&_used); }
- (NSUInteger)currentAllocatedSize { return _desc.size; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment {
    int64_t left = (int64_t)_desc.size - atomic_load(&_used);
    return left > 0 ? (NSUInteger)left & ~(alignment ? alignment - 1 : 0) : 0;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { return MTLPurgeableStateNonVolatile; }
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    atomic_fetch_add(&_used, (int64_t)length);
    return [self.device newBufferWithLength:length options:options];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options offset:(NSUInteger)offset {
    return [self newBufferWithLength:length options:options];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    atomic_fetch_add(&_used, (int64_t)[self.device heapTextureSizeAndAlignWithDescriptor:desc].size);
    return [self.device newTextureWithDescriptor:desc];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset {
    return [self newTextureWithDescriptor:desc];
}
@end

#pragma mark - Entry points for tests and tools

id<MTLDevice> VMCreateDevice(void) NS_RETURNS_RETAINED;
id<MTLDevice> VMCreateDevice(void) { return [[VMDevice alloc] initWithDriver:NULL]; }
// metal-shim's test entry points, so its test suite runs unchanged on this driver.
id<MTLDevice> TSMtlCreateDevice(void) NS_RETURNS_RETAINED;
id<MTLDevice> TSMtlCreateDevice(void) { return VMCreateDevice(); }
void TSMtlRegisterGLSL(NSString *functionName, NSString *source) { (void)functionName; (void)source; }

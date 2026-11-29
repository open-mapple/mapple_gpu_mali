// SPDX-License-Identifier: GPL-3.0-or-later
// A refused GPU allocation is never fatal. In the mock kernel, CREATE_BO number k fails (as the kernel refuses past its
// limit), for every k a clean run makes: one child process per k builds a device and pipelines and draws frames (a
// textured, blended render pass, a compute dispatch, a blit, after a CPU upload to the texture: an AFBC texture's goes
// through a staging texture), then the failures stop and two more frames must complete without error. A crash, a hang or a broken frame after the failures fails k.
// Usage: VMG_DRIVER=panfrost VGPU_BACKEND=mock oom [window]   (window: CREATE_BO calls failing in a row, default 1)
#import <Metal/Metal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>

id<MTLDevice> TSMtlCreateDevice(void);
unsigned vgpu_mock_fail_bo(unsigned first, unsigned count);
extern char **environ;

static NSString *const kMSL = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 p [[position]]; float2 uv; };\n"
    "vertex V v(uint i [[vertex_id]], constant float2 *pos [[buffer(0)]]) { return { float4(pos[i], 0, 1), pos[i] * 0.5 + 0.5 }; }\n"
    "fragment float4 f(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 &k [[buffer(0)]]) {\n"
    "  return t.sample(s, in.uv) * k; }\n"
    "kernel void c(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i * 3; }\n";

enum { N = 64 };

// One frame; true when its command buffer completed without error.
static bool frame(id<MTLDevice> dev, id<MTLRenderPipelineState> rp, id<MTLComputePipelineState> cp, id<MTLTexture> tex,
                  id<MTLTexture> rt, id<MTLBuffer> out, id<MTLSamplerState> smp, id<MTLCommandQueue> q) {
    static uint32_t px[N * N];
    for (unsigned i = 0; i < N * N; i++) px[i] = 0xff000000u | i;
    [tex replaceRegion:MTLRegionMake2D(0, 0, N, N) mipmapLevel:0 withBytes:px bytesPerRow:N * 4];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *pd = [MTLRenderPassDescriptor renderPassDescriptor];
    pd.colorAttachments[0].texture = rt;
    pd.colorAttachments[0].loadAction = MTLLoadActionClear;
    pd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pd];
    const float pos[6] = { -1, -1, 3, -1, -1, 3 }, k[4] = { 1, 0.5f, 0.25f, 1 };
    [e setRenderPipelineState:rp];
    [e setVertexBytes:pos length:sizeof pos atIndex:0];
    [e setFragmentBytes:k length:sizeof k atIndex:0];
    [e setFragmentTexture:tex atIndex:0];
    [e setFragmentSamplerState:smp atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:cp];
    [ce setBuffer:out offset:0 atIndex:0];
    [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
    [ce endEncoding];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromTexture:rt sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(N, N, 1)
              toTexture:tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [be endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return cb.status == MTLCommandBufferStatusCompleted && cb.error == nil;
}

// Child: CREATE_BO calls first .. first + window - 1 fail. Exit 0: the frames after the failures completed; 3: no
// device or pipeline (a refusal there is reported, not fatal); anything else, or a signal, fails.
static int child(unsigned first, unsigned window) {
    @autoreleasepool {
        vgpu_mock_fail_bo(first, first ? window : 0);
        id<MTLDevice> dev = TSMtlCreateDevice();
        if (!dev) return 3;
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kMSL options:nil error:&err];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        pd.colorAttachments[0].blendingEnabled = YES;
        pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> rp = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        id<MTLComputePipelineState> cp = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"c"] error:&err];
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:N height:N mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td], rt = [dev newTextureWithDescriptor:td];
        id<MTLBuffer> out = [dev newBufferWithLength:N * 4 options:MTLResourceStorageModeShared];
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!rp || !cp || !tex || !rt || !out || !smp || !q) return 3;
        for (int i = 0; i < 3; i++) frame(dev, rp, cp, tex, rt, out, smp, q);
        vgpu_mock_fail_bo(0, 0);
        bool ok = true;
        for (int i = 0; i < 2; i++) ok = frame(dev, rp, cp, tex, rt, out, smp, q) && ok;
        if (!first) dprintf(3, "%u\n", vgpu_mock_fail_bo(0, 0));
        return ok ? 0 : 1;
    }
}

int main(int argc, char **argv) {
    if (argc == 4 && !strcmp(argv[1], "child")) {
        alarm(60);
        return child((unsigned)atoi(argv[2]), (unsigned)atoi(argv[3]));
    }
    if (!getenv("VGPU_BACKEND") || strcmp(getenv("VGPU_BACKEND"), "mock") || !getenv("VMG_DRIVER") ||
        strcmp(getenv("VMG_DRIVER"), "panfrost")) {
        fprintf(stderr, "oom: needs VMG_DRIVER=panfrost VGPU_BACKEND=mock\n");
        return 2;
    }
    const char *window = argc > 1 ? argv[1] : "1";
    // A clean child first (k = 0): it reports how many CREATE_BO calls a run makes, the indices to try.
    int failed = 0, refused = 0;
    unsigned total = 0;
    for (unsigned k = 0; k == 0 || k <= total; k++) {
        char ks[16];
        snprintf(ks, sizeof ks, "%u", k);
        char *args[] = { argv[0], "child", ks, (char *)window, NULL };
        int fds[2];
        pipe(fds);
        posix_spawn_file_actions_t fa;
        posix_spawn_file_actions_init(&fa);
        posix_spawn_file_actions_adddup2(&fa, fds[1], 3);
        pid_t pid;
        if (posix_spawn(&pid, argv[0], &fa, NULL, args, environ)) return 2;
        posix_spawn_file_actions_destroy(&fa);
        close(fds[1]);
        char buf[32] = {0};
        read(fds[0], buf, sizeof buf - 1);
        close(fds[0]);
        int st;
        waitpid(pid, &st, 0);
        bool ok = WIFEXITED(st) && (WEXITSTATUS(st) == 0 || (k && WEXITSTATUS(st) == 3));
        refused += WIFEXITED(st) && WEXITSTATUS(st) == 3;
        if (!ok) {
            failed++;
            printf("CREATE_BO %u refused: %s %d\n", k, WIFSIGNALED(st) ? "signal" : "exit",
                   WIFSIGNALED(st) ? WTERMSIG(st) : WEXITSTATUS(st));
        }
        if (k == 0) {
            if (!ok) break;
            total = (unsigned)atoi(buf);
        }
    }
    printf("oom: %u CREATE_BO calls, each refused in turn: %d ended at setup (reported), %d failed\n", total, refused, failed);
    return failed != 0;
}

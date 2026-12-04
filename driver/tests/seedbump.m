// SPDX-License-Identifier: GPL-3.0-or-later
// A two-plane 4:2:0 surface drawn by the GPU (a clear of its luma plane) has a new seed once the command buffer
// completes, as after a CPU write: backboardd's converted copy of a camera preview surface is redone only then.
// Usage: seedbump   (VMG_NO_SEED_BUMP=1: the seed may stay, when the plane is written in place)
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <stdio.h>

id<MTLDevice> TSMtlCreateDevice(void);

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = TSMtlCreateDevice();
        IOSurfaceRef s = IOSurfaceCreate((__bridge CFDictionaryRef)@{
            (id)kIOSurfaceWidth: @256, (id)kIOSurfaceHeight: @128, (id)kIOSurfacePixelFormat: @((uint32_t)'420f'),
            (id)kIOSurfacePlaneInfo: @[
                @{ (id)kIOSurfacePlaneWidth: @256, (id)kIOSurfacePlaneHeight: @128, (id)kIOSurfacePlaneBytesPerRow: @256,
                   (id)kIOSurfacePlaneBytesPerElement: @1, (id)kIOSurfacePlaneOffset: @0, (id)kIOSurfacePlaneSize: @(256 * 128) },
                @{ (id)kIOSurfacePlaneWidth: @128, (id)kIOSurfacePlaneHeight: @64, (id)kIOSurfacePlaneBytesPerRow: @256,
                   (id)kIOSurfacePlaneBytesPerElement: @2, (id)kIOSurfacePlaneOffset: @(256 * 128), (id)kIOSurfacePlaneSize: @(256 * 64) },
            ],
            (id)kIOSurfaceAllocSize: @(256 * 128 + 256 * 64),
        });
        if (!s) { printf("seedbump: no surface\n"); return 1; }
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                     width:256 height:128 mipmapped:NO];
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        d.storageMode = MTLStorageModeShared;
        id<MTLTexture> luma = [dev newTextureWithDescriptor:d iosurface:s plane:0];
        if (!luma) { printf("seedbump: no plane texture\n"); return 1; }
        uint32_t before = IOSurfaceGetSeed(s);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = luma;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0, 0, 1);
        [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        uint32_t after = IOSurfaceGetSeed(s);
        IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
        unsigned px = ((const uint8_t *)IOSurfaceGetBaseAddressOfPlane(s, 0))[256 * 64 + 128];
        IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
        CFRelease(s);
        bool ok = after != before && px >= 126 && px <= 129;
        printf("seedbump: seed %u -> %u, luma %u: %s\n", before, after, px, ok ? "ok" : "FAILED");
        return ok ? 0 : 1;
    }
}

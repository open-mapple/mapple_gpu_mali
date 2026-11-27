// SPDX-License-Identifier: GPL-3.0-or-later
// A binary archive from a file (metal/VMDevice.m) opens empty on our device instead of nil, as Camera's
// CAMLiquidShutterRenderer needs (it puts the archive into binaryArchives unchecked); a pipeline that lists it
// still compiles from its function.
#import <Metal/Metal.h>

id<MTLDevice> TSMtlCreateDevice(void);

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = TSMtlCreateDevice();
        MTLBinaryArchiveDescriptor *ad = [MTLBinaryArchiveDescriptor new];
        ad.url = [NSURL fileURLWithPath:@"/System/Library/PrivateFrameworks/CameraUI.framework/ShutterLiquid.metallib"];
        NSError *e = nil;
        id<MTLBinaryArchive> a = [dev newBinaryArchiveWithDescriptor:ad error:&e];
        int fails = 0;
        if (!a) { printf("binarchive: archive from a file is nil (%s)\n", e.localizedDescription.UTF8String); fails++; }
        MTLRenderPipelineDescriptor *rp = [MTLRenderPipelineDescriptor new];
        if (a) rp.binaryArchives = @[ a ];
        id<MTLLibrary> lib = [dev newLibraryWithSource:@"kernel void k(device uint *o [[buffer(0)]], uint i [[thread_position_in_grid]]) { o[i] = i; }"
                                               options:nil error:&e];
        MTLComputePipelineDescriptor *cd = [MTLComputePipelineDescriptor new];
        cd.computeFunction = [lib newFunctionWithName:@"k"];
        if (a) cd.binaryArchives = @[ a ];
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithDescriptor:cd options:0 reflection:nil error:&e];
        if (!ps) { printf("binarchive: pipeline with the archive failed (%s)\n", e.localizedDescription.UTF8String); fails++; }
        printf("binarchive: %s\n", fails ? "FAILED" : "ok");
        return fails ? 1 : 0;
    }
}

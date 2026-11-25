// SPDX-License-Identifier: GPL-3.0-or-later
// tests/fnrefl.m: our device as the only Metal device of the process (CoreImage picks its device from these).
#import <Metal/Metal.h>

id<MTLDevice> TSMtlCreateDevice(void);

static id<MTLDevice> device(void) {
    static id<MTLDevice> d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = TSMtlCreateDevice(); });
    return d;
}

// Both originals return +1 references.
static void *createDefault(void) { return (void *)CFBridgingRetain(device()); }
static void *copyAll(void) { return (void *)CFBridgingRetain(@[ device() ]); }

__attribute__((used, section("__DATA,__interpose"))) static const struct { const void *replacement, *original; } kInterpose[] = {
    { (const void *)createDefault, (const void *)MTLCreateSystemDefaultDevice },
    { (const void *)copyAll, (const void *)MTLCopyAllDevices },
};

// SPDX-License-Identifier: GPL-3.0-or-later
// The queue SPI CoreMedia's CMMTLCommandQueue forwards (metal/VMCommands.m): setCompletionQueue: runs completion
// handlers on the given queue, in commit order, and waitUntilCompleted still returns; the priority setters answer.
#import <Metal/Metal.h>
#import <objc/message.h>

id<MTLDevice> TSMtlCreateDevice(void);

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = TSMtlCreateDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        int fails = 0;
        const char *sels[] = { "setCompletionQueue:", "getGPUPriority", "getBackgroundGPUPriority", "setGPUPriority:offset:",
                               "setBackgroundGPUPriority:offset:", "_setGPUPriority:backgroundPriority:" };
        for (unsigned i = 0; i < sizeof sels / sizeof *sels; i++)
            if (![(id)q respondsToSelector:sel_registerName(sels[i])]) { printf("cmplqueue: no %s\n", sels[i]); fails++; }
        ((BOOL (*)(id, SEL, NSUInteger, NSUInteger))objc_msgSend)(q, sel_registerName("setGPUPriority:offset:"), 2, 0);
        if (((NSUInteger (*)(id, SEL))objc_msgSend)(q, sel_registerName("getGPUPriority")) != 2) { printf("cmplqueue: priority not kept\n"); fails++; }

        static char key;
        dispatch_queue_t cq = dispatch_queue_create("cmplqueue", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(cq, &key, &key, NULL);
        ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(q, sel_registerName("setCompletionQueue:"), cq);
        __block int onQueue = 0, order = 0, inOrder = 1;
        id<MTLCommandBuffer> last = nil;
        for (int i = 0; i < 8; i++) {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            [cb addCompletedHandler:^(id<MTLCommandBuffer> b) {
                if (dispatch_get_specific(&key) == &key) onQueue++;
                if (order++ != i) inOrder = 0;
            }];
            [cb commit];
            last = cb;
        }
        [last waitUntilCompleted];
        dispatch_sync(cq, ^{});
        printf("cmplqueue: %d of 8 handlers on the completion queue, %s\n", onQueue, inOrder ? "in order" : "OUT OF ORDER");
        if (onQueue != 8 || !inOrder || last.status != MTLCommandBufferStatusCompleted) fails++;
        printf("cmplqueue: %s\n", fails ? "FAILED" : "ok");
        return fails ? 1 : 0;
    }
}

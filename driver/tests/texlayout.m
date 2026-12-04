// SPDX-License-Identifier: GPL-3.0-or-later
// The device's texture layout (newTextureLayoutWithDescriptor:, used by ImageIO's .atx files and CoreAnimation's
// compressed images): bytes copied in by regions come back out unchanged, and the same memory handed to
// newTextureWithBytesNoCopy: gives a texture with those texels at every level.
// Usage: texlayout
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

id<MTLDevice> TSMtlCreateDevice(void);

@protocol VMLayout
- (NSUInteger)size;
- (NSUInteger)alignment;
- (struct { uint64_t w[2]; })watermark;
- (void)initializeTextureMemory:(void *)memory;
- (void)finalizeTextureMemory:(void *)memory;
- (void)copyFromLinearBytes:(const void *)bytes linearOffset:(NSUInteger)offset linearBytesPerRow:(NSUInteger)row
        linearBytesPerImage:(NSUInteger)image toTextureMemory:(void *)memory textureSlice:(NSUInteger)slice
               textureLevel:(NSUInteger)level textureRegion:(MTLRegion)region;
- (void)copyFromTextureMemory:(const void *)memory textureSlice:(NSUInteger)slice textureLevel:(NSUInteger)level
                textureRegion:(MTLRegion)region toLinearBytes:(void *)bytes linearOffset:(NSUInteger)offset
            linearBytesPerRow:(NSUInteger)row linearBytesPerImage:(NSUInteger)image;
@end

@interface NSObject (VMLayoutDevice)
- (id)newTextureLayoutWithDescriptor:(MTLTextureDescriptor *)desc isHeapOrBufferBacked:(BOOL)backed;
- (id<MTLTexture>)newTextureWithBytesNoCopy:(void *)bytes length:(NSUInteger)length descriptor:(MTLTextureDescriptor *)desc
                                deallocator:(void (^)(void *, NSUInteger))deallocator;
@end

enum { W = 37, H = 23, LEVELS = 3 };

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = TSMtlCreateDevice();
        int failed = 0;
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                     width:W height:H mipmapped:YES];
        d.mipmapLevelCount = LEVELS;
        id<VMLayout> l = [(NSObject *)dev newTextureLayoutWithDescriptor:d isHeapOrBufferBacked:NO];
        NSUInteger want = (37 * 23 + 18 * 11 + 9 * 5) * 4;
        if (!l || l.size != want || !l.alignment || !(l.watermark.w[0] | l.watermark.w[1])) {
            printf("texlayout: layout %p size %lu (want %lu)\n", l, l ? (unsigned long)l.size : 0, (unsigned long)want);
            return 1;
        }
        void *mem = NULL;
        posix_memalign(&mem, l.alignment, l.size);
        [l initializeTextureMemory:mem];
        uint8_t src[LEVELS][W * H * 4];
        for (int lv = 0; lv < LEVELS; lv++) {
            NSUInteger w = MAX(W >> lv, 1), h = MAX(H >> lv, 1);
            for (NSUInteger i = 0; i < w * h * 4; i++) src[lv][i] = (uint8_t)(i * 7 + lv * 31 + 1);
            // Two regions per level: the top rows, then the rest, as a writer working in bands would.
            NSUInteger top = h / 2;
            [l copyFromLinearBytes:src[lv] linearOffset:0 linearBytesPerRow:w * 4 linearBytesPerImage:w * h * 4
                   toTextureMemory:mem textureSlice:0 textureLevel:lv textureRegion:MTLRegionMake2D(0, 0, w, top)];
            [l copyFromLinearBytes:src[lv] linearOffset:top * w * 4 linearBytesPerRow:w * 4 linearBytesPerImage:w * h * 4
                   toTextureMemory:mem textureSlice:0 textureLevel:lv textureRegion:MTLRegionMake2D(0, top, w, h - top)];
        }
        [l finalizeTextureMemory:mem];
        for (int lv = 0; lv < LEVELS; lv++) {
            NSUInteger w = MAX(W >> lv, 1), h = MAX(H >> lv, 1);
            uint8_t back[W * H * 4] = { 0 };
            [l copyFromTextureMemory:mem textureSlice:0 textureLevel:lv textureRegion:MTLRegionMake2D(0, 0, w, h)
                       toLinearBytes:back linearOffset:0 linearBytesPerRow:w * 4 linearBytesPerImage:w * h * 4];
            if (memcmp(back, src[lv], w * h * 4)) { printf("texlayout: level %d round trip differs\n", lv); failed++; }
        }
        id<MTLTexture> t = [(NSObject *)dev newTextureWithBytesNoCopy:mem length:l.size descriptor:d deallocator:nil];
        for (int lv = 0; t && lv < LEVELS; lv++) {
            NSUInteger w = MAX(W >> lv, 1), h = MAX(H >> lv, 1);
            uint8_t back[W * H * 4] = { 0 };
            [t getBytes:back bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:lv];
            if (memcmp(back, src[lv], w * h * 4)) { printf("texlayout: texture level %d differs\n", lv); failed++; }
        }
        if (!t) { printf("texlayout: no texture from the layout's memory\n"); failed++; }
        MTLTextureDescriptor *d3 = [MTLTextureDescriptor new];
        d3.textureType = MTLTextureType3D; d3.width = d3.height = d3.depth = 4;
        if ([(NSObject *)dev newTextureLayoutWithDescriptor:d3 isHeapOrBufferBacked:NO]) {
            printf("texlayout: a 3D layout was made\n"); failed++;
        }
        t = nil;
        free(mem);
        printf("texlayout: %s\n", failed ? "FAILED" : "ok");
        return failed ? 1 : 0;
    }
}

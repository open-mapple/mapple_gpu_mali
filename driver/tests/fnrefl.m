// SPDX-License-Identifier: GPL-3.0-or-later
// Arguments and return type of [[stitchable]] functions (metal/VMFunctionReflection.m): what our device reports must
// match the system GPU's reflection for the same source, field by field. Then CoreImage's CIKL -> Metal path
// (CIKernel kernelsWithString:) on our device: fnrefl_shim.dylib makes ours the only Metal device, as on the phone.
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>

id<MTLDevice> TSMtlCreateDevice(void);

static NSString *const kSource = @
    "#include <metal_stdlib>\nusing namespace metal;\n"
    "struct P { float2 a; int b; half4 c; };\n"
    "struct S { texture2d<float> t; sampler s; constant float4x4 &m; float2 dc; };\n"
    "struct D { float2 c; };\n"
    "[[stitchable]] float4 f1(float a, float2 b, float3 c, float4 d, half e, half2 f, half4 g, int h, int2 i, uint j,\n"
    "    uint4 k, short l, ushort m, char n, uchar o, bool p, bool2 q, float2x2 r, float2x3 r3, float3x3 s, float4x4 t,\n"
    "    half3x3 u, P v, long w, D dst) { return d + float(h); }\n"
    "[[stitchable]] half4 f2(texture2d<float> t, sampler s, S x) { return half4(t.sample(s, x.dc)); }\n"
    "[[stitchable]] float2 f3(device float *p, constant P &q) { return float2(p[0]) + q.a; }\n"
    "[[stitchable]] void f4(float x) { }\n";

static long L(id o, const char *s) {
    SEL x = sel_registerName(s);
    return [o respondsToSelector:x] ? ((long (*)(id, SEL))objc_msgSend)(o, x) : -99;
}

static id O(id o, const char *s) {
    SEL x = sel_registerName(s);
    return [o respondsToSelector:x] ? ((id (*)(id, SEL))objc_msgSend)(o, x) : nil;
}

static void describeType(NSMutableString *out, id t, int depth) {
    if (!t) { [out appendString:@" -"]; return; }
    [out appendFormat:@" %ld", L(t, "dataType")];
    if ([t respondsToSelector:sel_registerName("typeName")]) [out appendFormat:@" '%@'", O(t, "typeName")];
    if (depth < 4 && [t respondsToSelector:@selector(members)])
        for (id m in O(t, "members")) {
            [out appendFormat:@"\n      .%@ @%ld %ld", [m name], L(m, "offset"), L(m, "dataType")];
            id mt = O(m, "dataTypeDescription");
            if (mt) describeType(out, mt, depth + 1);
        }
}

static NSString *describe(id<MTLDevice> dev) {
    MTLCompileOptions *o = [MTLCompileOptions new];
    NSError *e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kSource options:o error:&e];
    if (!lib) return [NSString stringWithFormat:@"library failed: %@", e];
    NSMutableString *out = [NSMutableString string];
    for (NSString *n in [lib.functionNames sortedArrayUsingSelector:@selector(compare:)]) {
        id f = [lib newFunctionWithName:n];
        [out appendFormat:@"%@ type %ld returns", n, (long)[f functionType]];
        describeType(out, O(f, "returnType"), 0);
        for (id a in O(f, "arguments")) {
            [out appendFormat:@"\n  %@ binding %ld index %ld access %ld", [a name], L(a, "type"), L(a, "index"), L(a, "access")];
            describeType(out, O(a, "dataTypeDescription"), 0);
        }
        [out appendString:@"\n"];
    }
    return out;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc > 1 && !strcmp(argv[1], "ci")) {
            NSArray *k = [CIKernel kernelsWithString:
                @"kernel vec4 k1(sampler s, float a, vec2 b, vec3 c, vec4 d, __color e) { return sample(s, samplerCoord(s)) * a + vec4(b, c.x, d.y) + e; }\n"
                 "kernel vec4 k2(__sample s, float x) { return s * x; }\n"
                 "kernel vec4 k3(sampler s, sampler t, mat2 m, int i) { vec2 c = samplerTransform(s, destCoord() + vec2(1.0, 2.0));"
                 " return sample(s, c) + sample(t, samplerCoord(t)) * float(i) + vec4(m[0], m[1]); }\n"
                 "kernel vec4 k4(vec2 d) { return vec4(destCoord() + d, 0.0, 1.0); }\n"];
            printf("fnrefl ci: %lu kernels on %s\n", (unsigned long)k.count, MTLCreateSystemDefaultDevice().name.UTF8String);
            return k.count == 4 ? 0 : 1;
        }
        NSString *apple = describe(MTLCreateSystemDefaultDevice()), *ours = describe(TSMtlCreateDevice());
        int fails = 0;
        if (![apple isEqualToString:ours]) {
            printf("fnrefl: reflection differs\n--- system GPU\n%s--- ours\n%s", apple.UTF8String, ours.UTF8String);
            fails++;
        } else {
            printf("fnrefl: %lu lines of reflection match the system GPU\n", (unsigned long)[apple componentsSeparatedByString:@"\n"].count);
        }
        char cmd[2048];
        NSString *dir = [@(argv[0]) stringByDeletingLastPathComponent];
        snprintf(cmd, sizeof cmd, "DYLD_INSERT_LIBRARIES='%s/fnrefl_shim.dylib' '%s' ci", dir.UTF8String, argv[0]);
        if (system(cmd) != 0) { printf("fnrefl: CoreImage on our device failed\n"); fails++; }
        printf("fnrefl: %s\n", fails ? "FAILED" : "ok");
        return fails ? 1 : 0;
    }
}

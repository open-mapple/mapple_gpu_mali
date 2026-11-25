// SPDX-License-Identifier: GPL-3.0-or-later
// Mapple Metal - arguments and return type of visible ([[stitchable]]) functions.
// Metal fills MTLFunction's arguments/returnType lazily (-initializeStitchableFunctionMetadata) by asking the device's
// MTLCompiler, whose answer comes from the GPU vendor's backend plugin; our device has none, so both stayed nil and
// CoreImage's CIKL -> Metal path wrote through null (CIKernelReflection::consolidate, SBRendererService). For functions
// of our device they are built here from the function's AIR (vmg_air_visible_signature), with the values Apple's
// drivers report. Only when something asks for them; VMG_NO_FN_REFLECTION=1 leaves Metal's own path.
#import "VMPrivate.h"
#import <objc/runtime.h>

@interface VMSigType : MTLType
@property (nonatomic) MTLDataType vmDataType;
@end
@implementation VMSigType
- (MTLDataType)dataType { return _vmDataType; }
@end

@interface VMSigStructType : MTLStructType
@property (nonatomic, copy) NSString *typeName;
@property (nonatomic, copy) NSArray<MTLStructMember *> *vmMembers;
@end
@implementation VMSigStructType
- (MTLDataType)dataType { return MTLDataTypeStruct; }
- (NSArray<MTLStructMember *> *)members { return _vmMembers; }
- (MTLStructMember *)memberByName:(NSString *)name {
    for (MTLStructMember *m in _vmMembers) if ([m.name isEqualToString:name]) return m;
    return nil;
}
@end

@interface VMSigPointerType : MTLPointerType
@end
@implementation VMSigPointerType
- (MTLDataType)dataType { return MTLDataTypePointer; }
@end

@interface VMSigTextureType : MTLTextureReferenceType
@end
@implementation VMSigTextureType
- (MTLDataType)dataType { return MTLDataTypeTexture; }
@end

static MTLType *VMSigTypeObject(const vmg_sig_type *t);

@interface VMSigMember : MTLStructMember
@property (nonatomic, copy) NSString *vmName;
@property (nonatomic) NSUInteger vmOffset;
@property (nonatomic) MTLDataType vmDataType;
@property (nonatomic, strong) MTLType *dataTypeDescription;
@end
@implementation VMSigMember
- (NSString *)name { return _vmName; }
- (NSUInteger)offset { return _vmOffset; }
- (MTLDataType)dataType { return _vmDataType; }
- (NSUInteger)argumentIndex { return 0; }
- (MTLStructType *)structType { return [_dataTypeDescription isKindOfClass:[MTLStructType class]] ? (MTLStructType *)_dataTypeDescription : nil; }
- (MTLPointerType *)pointerType { return [_dataTypeDescription isKindOfClass:[MTLPointerType class]] ? (MTLPointerType *)_dataTypeDescription : nil; }
- (MTLTextureReferenceType *)textureReferenceType {
    return [_dataTypeDescription isKindOfClass:[MTLTextureReferenceType class]] ? (MTLTextureReferenceType *)_dataTypeDescription : nil;
}
- (MTLArrayType *)arrayType { return nil; }
@end

@interface VMSigArgument : NSObject <MTLBinding>
@property (nonatomic, strong) NSString *name;
@property (nonatomic) MTLBindingType type;
@property (nonatomic, strong) MTLType *dataTypeDescription;
@end
@implementation VMSigArgument
- (MTLBindingAccess)access { return MTLBindingAccessReadOnly; }
- (BOOL)isUsed { return NO; }
- (BOOL)isArgument { return NO; }
- (NSUInteger)index { return 0; }
- (NSUInteger)arrayLength { return 0; }
@end

// Struct members carry a type object only for structs, pointers and textures, as in Apple's reflection.
static MTLType *VMSigTypeObject(const vmg_sig_type *t) {
    switch (t->data_type) {
    case MTLDataTypeStruct: {
        VMSigStructType *s = [VMSigStructType new];
        s.typeName = t->name ? @(t->name) : @"";
        NSMutableArray *members = [NSMutableArray arrayWithCapacity:t->field_count];
        for (unsigned i = 0; i < t->field_count; i++) {
            VMSigMember *m = [VMSigMember new];
            m.vmName = t->fields[i].name ? @(t->fields[i].name) : @"";
            m.vmOffset = t->fields[i].offset;
            m.vmDataType = (MTLDataType)t->fields[i].type.data_type;
            MTLDataType dt = m.vmDataType;
            if (dt == MTLDataTypeStruct || dt == MTLDataTypePointer || dt == MTLDataTypeTexture)
                m.dataTypeDescription = VMSigTypeObject(&t->fields[i].type);
            [members addObject:m];
        }
        s.vmMembers = members;
        return s;
    }
    case MTLDataTypePointer: return [VMSigPointerType new];
    case MTLDataTypeTexture: return [VMSigTextureType new];
    default: {
        VMSigType *v = [VMSigType new];
        v.vmDataType = (MTLDataType)t->data_type;
        return v;
    }
    }
}

static Ivar gArgumentsIvar, gReturnTypeIvar;
static void (*gInitStitchable)(id, SEL);
static const void *const VMSigTriedKey = &VMSigTriedKey;

static void VMInitializeStitchableFunctionMetadata(id self, SEL _cmd) {
    if (![[(id<MTLFunction>)self device] isKindOfClass:[VMDevice class]]) { gInitStitchable(self, _cmd); return; }
    @synchronized(self) {
        if (objc_getAssociatedObject(self, VMSigTriedKey)) return;
        objc_setAssociatedObject(self, VMSigTriedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        NSData *bc = VMBitcodeOfFunction(self);
        char *error = NULL;
        vmg_sig *sig = bc ? vmg_air_visible_signature(bc.bytes, bc.length, &error) : NULL;
        if (!sig) {
            fprintf(stderr, "vmg: %s: no stitchable reflection (%s)\n", [(id<MTLFunction>)self name].UTF8String, error ?: "no AIR");
            free(error);
            return;
        }
        NSMutableArray *args = [NSMutableArray arrayWithCapacity:sig->arg_count];
        for (unsigned i = 0; i < sig->arg_count; i++) {
            VMSigArgument *a = [VMSigArgument new];
            a.name = sig->args[i].name ? @(sig->args[i].name) : @"";
            a.type = (MTLBindingType)sig->args[i].type.binding_type;
            if (sig->args[i].type.data_type != MTLDataTypeSampler) a.dataTypeDescription = VMSigTypeObject(&sig->args[i].type);
            [args addObject:a];
        }
        object_setIvarWithStrongDefault(self, gArgumentsIvar, [args copy]);
        object_setIvarWithStrongDefault(self, gReturnTypeIvar, VMSigTypeObject(&sig->ret));
        vmg_sig_free(sig);
    }
}

void VMFunctionReflectionInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        vmg_load_env();
        if (getenv("VMG_NO_FN_REFLECTION")) return;
        Class fn = NSClassFromString(@"_MTLFunctionInternal");
        Method m = fn ? class_getInstanceMethod(fn, NSSelectorFromString(@"initializeStitchableFunctionMetadata")) : NULL;
        gArgumentsIvar = fn ? class_getInstanceVariable(fn, "_arguments") : NULL;
        gReturnTypeIvar = fn ? class_getInstanceVariable(fn, "_returnType") : NULL;
        if (!m || !gArgumentsIvar || !gReturnTypeIvar) {
            fprintf(stderr, "vmg: stitchable reflection not installed (Metal's layout differs)\n");
            return;
        }
        gInitStitchable = (void (*)(id, SEL))method_setImplementation(m, (IMP)VMInitializeStitchableFunctionMetadata);
    });
}

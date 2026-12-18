#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdio.h>

// Include the production guard so the local fixture exercises its exact signature tables and matcher.
// The fixture never calls MCVirtualDisplayRuntimeAvailable or MCVirtualDisplayCreate.
#import "../App/Sources/AgentDisplayPrivateAPI.m"

typedef enum {
    MCTestNoMutation,
    MCTestMissingMethod,
    MCTestWrongReturnType,
    MCTestWrongArgumentType,
    MCTestWrongArgumentCount,
} MCTestMutation;

static unsigned int gSyntheticClassIndex = 0;
static unsigned int gFailures = 0;

static void MCTestStub(id self, SEL selector) {
    (void)self;
    (void)selector;
}

static Class MCTestCreateSyntheticClass(void) {
    char className[64];
    snprintf(className, sizeof(className), "MCTestVirtualDisplay_%u", gSyntheticClassIndex++);
    Class cls = objc_allocateClassPair([NSObject class], className, 0);
    if (!cls) return Nil;
    objc_registerClassPair(cls);
    return cls;
}

static BOOL MCTestAddMethod(Class cls, const MCMethodSignature *signature,
                            MCTestMutation mutation) {
    const char *returnType = signature->returnType;
    const char *argumentTypes[4] = { NULL, NULL, NULL, NULL };
    size_t argumentCount = signature->argumentCount;
    for (size_t index = 0; index < argumentCount; index++) {
        argumentTypes[index] = signature->argumentTypes[index];
    }

    switch (mutation) {
        case MCTestMissingMethod:
            return YES;
        case MCTestWrongReturnType:
            returnType = strcmp(returnType, @encode(void)) == 0 ? @encode(id) : @encode(void);
            break;
        case MCTestWrongArgumentType:
            if (argumentCount == 0) return NO;
            argumentTypes[0] = "q";
            break;
        case MCTestWrongArgumentCount:
            if (argumentCount >= sizeof(argumentTypes) / sizeof(argumentTypes[0])) return NO;
            argumentTypes[argumentCount++] = @encode(uint32_t);
            break;
        case MCTestNoMutation:
            break;
    }

    NSMutableString *encoding = [NSMutableString stringWithUTF8String:returnType];
    [encoding appendString:@"@:"];
    for (size_t index = 0; index < argumentCount; index++) {
        [encoding appendString:[NSString stringWithUTF8String:argumentTypes[index]]];
    }
    return class_addMethod(cls, sel_registerName(signature->selectorName),
                           (IMP)MCTestStub, encoding.UTF8String);
}

static Class MCTestClassForSignatures(const MCMethodSignature *signatures, size_t count,
                                     MCTestMutation mutation, size_t targetIndex) {
    Class cls = MCTestCreateSyntheticClass();
    if (!cls) return Nil;
    for (size_t index = 0; index < count; index++) {
        if (mutation == MCTestMissingMethod && index == targetIndex) continue;
        MCTestMutation methodMutation = index == targetIndex ? mutation : MCTestNoMutation;
        if (!MCTestAddMethod(cls, &signatures[index], methodMutation)) return Nil;
    }
    return cls;
}

static BOOL MCTestSignatureFamilyMatches(MCTestMutation mutation, size_t classIndex,
                                         size_t methodIndex) {
    Class descriptor = MCTestClassForSignatures(
        kVirtualDisplayDescriptorMethods,
        sizeof(kVirtualDisplayDescriptorMethods) / sizeof(kVirtualDisplayDescriptorMethods[0]),
        classIndex == 0 ? mutation : MCTestNoMutation, methodIndex);
    Class display = MCTestClassForSignatures(
        kVirtualDisplayMethods,
        sizeof(kVirtualDisplayMethods) / sizeof(kVirtualDisplayMethods[0]),
        classIndex == 1 ? mutation : MCTestNoMutation, methodIndex);
    Class settings = MCTestClassForSignatures(
        kVirtualDisplaySettingsMethods,
        sizeof(kVirtualDisplaySettingsMethods) / sizeof(kVirtualDisplaySettingsMethods[0]),
        classIndex == 2 ? mutation : MCTestNoMutation, methodIndex);
    Class mode = MCTestClassForSignatures(
        kVirtualDisplayModeMethods,
        sizeof(kVirtualDisplayModeMethods) / sizeof(kVirtualDisplayModeMethods[0]),
        classIndex == 3 ? mutation : MCTestNoMutation, methodIndex);
    return descriptor && display && settings && mode
        && MCVirtualDisplaySignaturesAvailable(descriptor, display, settings, mode);
}

static void MCTestCheck(BOOL condition, const char *name) {
    if (condition) {
        printf("PASS: %s\n", name);
    } else {
        fprintf(stderr, "FAIL: %s\n", name);
        gFailures++;
    }
}

static int MCTestDumpSignatureTable(void) {
    struct {
        const char *className;
        const MCMethodSignature *methods;
        size_t count;
    } groups[] = {
        { "CGVirtualDisplayDescriptor", kVirtualDisplayDescriptorMethods,
          sizeof(kVirtualDisplayDescriptorMethods) / sizeof(kVirtualDisplayDescriptorMethods[0]) },
        { "CGVirtualDisplay", kVirtualDisplayMethods,
          sizeof(kVirtualDisplayMethods) / sizeof(kVirtualDisplayMethods[0]) },
        { "CGVirtualDisplaySettings", kVirtualDisplaySettingsMethods,
          sizeof(kVirtualDisplaySettingsMethods) / sizeof(kVirtualDisplaySettingsMethods[0]) },
        { "CGVirtualDisplayMode", kVirtualDisplayModeMethods,
          sizeof(kVirtualDisplayModeMethods) / sizeof(kVirtualDisplayModeMethods[0]) },
    };
    NSMutableArray<NSDictionary *> *records = [NSMutableArray array];
    for (size_t groupIndex = 0; groupIndex < sizeof(groups) / sizeof(groups[0]); groupIndex++) {
        NSString *className = [NSString stringWithUTF8String:groups[groupIndex].className];
        for (size_t methodIndex = 0; methodIndex < groups[groupIndex].count; methodIndex++) {
            const MCMethodSignature *signature = &groups[groupIndex].methods[methodIndex];
            NSMutableArray<NSString *> *argumentEncodings = [NSMutableArray arrayWithCapacity:signature->argumentCount];
            for (size_t argumentIndex = 0; argumentIndex < signature->argumentCount; argumentIndex++) {
                const char *encoding = signature->argumentTypes[argumentIndex];
                if (!encoding) {
                    fprintf(stderr, "invalid static virtual-display signature table\n");
                    return 1;
                }
                [argumentEncodings addObject:[NSString stringWithUTF8String:encoding]];
            }
            [records addObject:@{
                @"class_name": className,
                @"selector_name": [NSString stringWithUTF8String:signature->selectorName],
                @"argument_count": @(signature->argumentCount),
                @"return_encoding": [NSString stringWithUTF8String:signature->returnType],
                @"argument_encodings": argumentEncodings,
                @"implicit_argument_encodings": @[
                    [NSString stringWithUTF8String:@encode(id)],
                    [NSString stringWithUTF8String:@encode(SEL)]
                ],
            }];
        }
    }

    NSError *error = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:records options:NSJSONWritingSortedKeys error:&error];
    if (!json) {
        fprintf(stderr, "could not serialize static virtual-display signature table: %s\n",
                error.localizedDescription.UTF8String ?: "unknown error");
        return 1;
    }
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    return 0;
}

int main(int argc, const char *argv[]) {
    if (argc == 2 && strcmp(argv[1], "--dump-signature-table") == 0) {
        return MCTestDumpSignatureTable();
    }
    if (argc != 1) {
        fprintf(stderr, "usage: AgentDisplayPrivateAPITests [--dump-signature-table]\n");
        return 2;
    }

    MCTestCheck(MCTestSignatureFamilyMatches(MCTestNoMutation, 0, 0),
                "all expected synthetic method signatures pass");
    MCTestCheck(!MCTestSignatureFamilyMatches(MCTestMissingMethod, 0, 1),
                "a missing private selector fails closed");
    MCTestCheck(!MCTestSignatureFamilyMatches(MCTestWrongReturnType, 0, 1),
                "a wrong return type fails closed");
    MCTestCheck(!MCTestSignatureFamilyMatches(MCTestWrongArgumentType, 0, 3),
                "a wrong argument type fails closed");
    MCTestCheck(!MCTestSignatureFamilyMatches(MCTestWrongArgumentCount, 2, 2),
                "a wrong argument count fails closed");
    return gFailures == 0 ? 0 : 1;
}

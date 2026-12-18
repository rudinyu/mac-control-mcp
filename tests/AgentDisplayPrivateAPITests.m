#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdio.h>

// Include the production guard so the local fixture exercises its exact signature tables, matcher,
// and guarded create lifecycle. Runtime hooks below resolve only uniquely named synthetic classes
// and injected bounds; the fixture never looks up a real CGVirtualDisplay class or display.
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
static void MCTestCheck(BOOL condition, const char *name);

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

typedef struct {
    Class descriptorClass;
    Class displayClass;
    Class settingsClass;
    Class modeClass;
    BOOL failDescriptorInit;
    BOOL failDisplayInit;
    BOOL failSettingsInit;
    BOOL failModeInit;
    BOOL applySettingsResult;
    uint32_t displayID;
    CGRect bounds;
    NSUInteger classLookupCount;
    NSUInteger boundsLookupCount;
    uint32_t lastBoundsDisplayID;
    NSUInteger descriptorInitCount;
    NSUInteger displayInitCount;
    NSUInteger settingsInitCount;
    NSUInteger modeInitCount;
    NSUInteger applySettingsCount;
    BOOL descriptorQueueIsMain;
    BOOL descriptorNameIsExpected;
    BOOL displaySawDescriptor;
    BOOL settingsSawModes;
    BOOL settingsUsedExpectedMode;
    BOOL displayAppliedExpectedSettings;
    CGSize descriptorSize;
    uint32_t descriptorMaxWidth;
    uint32_t descriptorMaxHeight;
    uint32_t descriptorVendorID;
    uint32_t descriptorProductID;
    uint32_t descriptorSerialNumber;
    uint32_t settingsHiDPI;
    NSUInteger modeCount;
    uint32_t modeWidth;
    uint32_t modeHeight;
    double modeRefreshRate;
} MCTestFakeRuntimeState;

static MCTestFakeRuntimeState *gFakeRuntimeState = NULL;
static unsigned int gSyntheticLifecycleClassIndex = 0;
static __weak id gWeakSyntheticDisplay = nil;

static id MCTestFakeInit(id self, SEL selector) {
    (void)selector;
    if (!gFakeRuntimeState) return nil;
    Class cls = object_getClass(self);
    if (cls == gFakeRuntimeState->descriptorClass) {
        gFakeRuntimeState->descriptorInitCount++;
        return gFakeRuntimeState->failDescriptorInit ? nil : self;
    }
    if (cls == gFakeRuntimeState->settingsClass) {
        gFakeRuntimeState->settingsInitCount++;
        return gFakeRuntimeState->failSettingsInit ? nil : self;
    }
    return nil;
}

static id MCTestFakeDisplayInitWithDescriptor(id self, SEL selector, id descriptor) {
    (void)selector;
    if (!gFakeRuntimeState) return nil;
    gFakeRuntimeState->displayInitCount++;
    gFakeRuntimeState->displaySawDescriptor =
        object_getClass(descriptor) == gFakeRuntimeState->descriptorClass;
    if (gFakeRuntimeState->failDisplayInit) return nil;
    gWeakSyntheticDisplay = self;
    return self;
}

static void MCTestFakeSetObject(id self, SEL selector, id value) {
    if (!gFakeRuntimeState) return;
    Class cls = object_getClass(self);
    if (cls == gFakeRuntimeState->descriptorClass && selector == @selector(setQueue:)) {
        gFakeRuntimeState->descriptorQueueIsMain =
            value == (id)dispatch_get_main_queue();
    } else if (cls == gFakeRuntimeState->descriptorClass && selector == @selector(setName:)) {
        gFakeRuntimeState->descriptorNameIsExpected =
            [(NSString *)value isEqualToString:@"MacControl Agent Display"];
    } else if (cls == gFakeRuntimeState->settingsClass && selector == @selector(setModes:)) {
        NSArray *modes = (NSArray *)value;
        gFakeRuntimeState->settingsSawModes = modes.count == 1;
        gFakeRuntimeState->modeCount = modes.count;
        gFakeRuntimeState->settingsUsedExpectedMode = modes.count == 1
            && object_getClass(modes.firstObject) == gFakeRuntimeState->modeClass;
    }
}

static void MCTestFakeSetUInt32(id self, SEL selector, uint32_t value) {
    if (!gFakeRuntimeState) return;
    Class cls = object_getClass(self);
    if (cls == gFakeRuntimeState->descriptorClass) {
        if (selector == @selector(setMaxPixelsWide:)) gFakeRuntimeState->descriptorMaxWidth = value;
        else if (selector == @selector(setMaxPixelsHigh:)) gFakeRuntimeState->descriptorMaxHeight = value;
        else if (selector == @selector(setVendorID:)) gFakeRuntimeState->descriptorVendorID = value;
        else if (selector == @selector(setProductID:)) gFakeRuntimeState->descriptorProductID = value;
        else if (selector == @selector(setSerialNum:)) gFakeRuntimeState->descriptorSerialNumber = value;
    } else if (cls == gFakeRuntimeState->settingsClass && selector == @selector(setHiDPI:)) {
        gFakeRuntimeState->settingsHiDPI = value;
    }
}

static void MCTestFakeSetSize(id self, SEL selector, CGSize value) {
    (void)selector;
    if (gFakeRuntimeState && object_getClass(self) == gFakeRuntimeState->descriptorClass) {
        gFakeRuntimeState->descriptorSize = value;
    }
}

static id MCTestFakeModeInit(id self, SEL selector, uint32_t width, uint32_t height,
                             double refreshRate) {
    (void)selector;
    if (!gFakeRuntimeState) return nil;
    gFakeRuntimeState->modeInitCount++;
    gFakeRuntimeState->modeWidth = width;
    gFakeRuntimeState->modeHeight = height;
    gFakeRuntimeState->modeRefreshRate = refreshRate;
    return gFakeRuntimeState->failModeInit ? nil : self;
}

static BOOL MCTestFakeApplySettings(id self, SEL selector, id settings) {
    (void)selector;
    if (!gFakeRuntimeState) return NO;
    gFakeRuntimeState->applySettingsCount++;
    gFakeRuntimeState->displayAppliedExpectedSettings =
        object_getClass(self) == gFakeRuntimeState->displayClass
        && object_getClass(settings) == gFakeRuntimeState->settingsClass
        && gFakeRuntimeState->settingsHiDPI == 0
        && gFakeRuntimeState->settingsSawModes
        && gFakeRuntimeState->settingsUsedExpectedMode;
    return gFakeRuntimeState->applySettingsResult;
}

static uint32_t MCTestFakeDisplayID(id self, SEL selector) {
    (void)selector;
    if (!gFakeRuntimeState || object_getClass(self) != gFakeRuntimeState->displayClass) return 0;
    return gFakeRuntimeState->displayID;
}

static IMP MCTestFakeImplementation(const char *selectorName) {
    if (strcmp(selectorName, "init") == 0) return (IMP)MCTestFakeInit;
    if (strcmp(selectorName, "setQueue:") == 0
        || strcmp(selectorName, "setName:") == 0
        || strcmp(selectorName, "setModes:") == 0) return (IMP)MCTestFakeSetObject;
    if (strcmp(selectorName, "setMaxPixelsWide:") == 0
        || strcmp(selectorName, "setMaxPixelsHigh:") == 0
        || strcmp(selectorName, "setVendorID:") == 0
        || strcmp(selectorName, "setProductID:") == 0
        || strcmp(selectorName, "setSerialNum:") == 0
        || strcmp(selectorName, "setHiDPI:") == 0) return (IMP)MCTestFakeSetUInt32;
    if (strcmp(selectorName, "setSizeInMillimeters:") == 0) return (IMP)MCTestFakeSetSize;
    if (strcmp(selectorName, "initWithDescriptor:") == 0) return (IMP)MCTestFakeDisplayInitWithDescriptor;
    if (strcmp(selectorName, "applySettings:") == 0) return (IMP)MCTestFakeApplySettings;
    if (strcmp(selectorName, "displayID") == 0) return (IMP)MCTestFakeDisplayID;
    if (strcmp(selectorName, "initWithWidth:height:refreshRate:") == 0) return (IMP)MCTestFakeModeInit;
    return NULL;
}

static Class MCTestCreateLifecycleClass(const char *role, const MCMethodSignature *signatures,
                                        size_t count) {
    char className[80];
    snprintf(className, sizeof(className), "MCTestVDISP01_%s_%u", role,
             gSyntheticLifecycleClassIndex++);
    Class cls = objc_allocateClassPair([NSObject class], className, 0);
    if (!cls) return Nil;
    for (size_t index = 0; index < count; index++) {
        const MCMethodSignature *signature = &signatures[index];
        IMP implementation = MCTestFakeImplementation(signature->selectorName);
        if (!implementation) return Nil;
        NSMutableString *encoding = [NSMutableString stringWithUTF8String:signature->returnType];
        [encoding appendString:@"@:"];
        for (size_t argumentIndex = 0; argumentIndex < signature->argumentCount; argumentIndex++) {
            [encoding appendString:[NSString stringWithUTF8String:signature->argumentTypes[argumentIndex]]];
        }
        if (!class_addMethod(cls, sel_registerName(signature->selectorName), implementation,
                             encoding.UTF8String)) return Nil;
    }
    objc_registerClassPair(cls);
    return cls;
}

static BOOL MCTestInitializeFakeRuntime(MCTestFakeRuntimeState *state) {
    memset(state, 0, sizeof(*state));
    state->applySettingsResult = YES;
    state->displayID = 771;
    state->bounds = CGRectMake(31.5, 48.25, 1920.0, 1080.0);
    gWeakSyntheticDisplay = nil;
    gFakeRuntimeState = state;

    state->descriptorClass = MCTestCreateLifecycleClass(
        "Descriptor", kVirtualDisplayDescriptorMethods,
        sizeof(kVirtualDisplayDescriptorMethods) / sizeof(kVirtualDisplayDescriptorMethods[0]));
    state->displayClass = MCTestCreateLifecycleClass(
        "Display", kVirtualDisplayMethods,
        sizeof(kVirtualDisplayMethods) / sizeof(kVirtualDisplayMethods[0]));
    state->settingsClass = MCTestCreateLifecycleClass(
        "Settings", kVirtualDisplaySettingsMethods,
        sizeof(kVirtualDisplaySettingsMethods) / sizeof(kVirtualDisplaySettingsMethods[0]));
    state->modeClass = MCTestCreateLifecycleClass(
        "Mode", kVirtualDisplayModeMethods,
        sizeof(kVirtualDisplayModeMethods) / sizeof(kVirtualDisplayModeMethods[0]));
    return state->descriptorClass && state->displayClass && state->settingsClass && state->modeClass;
}

static Class MCTestResolveSyntheticClass(NSString *name) {
    if (!gFakeRuntimeState) return Nil;
    gFakeRuntimeState->classLookupCount++;
    if ([name isEqualToString:@"CGVirtualDisplayDescriptor"]) return gFakeRuntimeState->descriptorClass;
    if ([name isEqualToString:@"CGVirtualDisplay"]) return gFakeRuntimeState->displayClass;
    if ([name isEqualToString:@"CGVirtualDisplaySettings"]) return gFakeRuntimeState->settingsClass;
    if ([name isEqualToString:@"CGVirtualDisplayMode"]) return gFakeRuntimeState->modeClass;
    return Nil;
}

static CGRect MCTestSyntheticBounds(uint32_t displayID) {
    if (!gFakeRuntimeState) return CGRectZero;
    gFakeRuntimeState->boundsLookupCount++;
    gFakeRuntimeState->lastBoundsDisplayID = displayID;
    return displayID == gFakeRuntimeState->displayID ? gFakeRuntimeState->bounds : CGRectZero;
}

static const MCVirtualDisplayRuntimeHooks kSyntheticVirtualDisplayRuntime = {
    .classForName = MCTestResolveSyntheticClass,
    .boundsForDisplayID = MCTestSyntheticBounds,
};

typedef enum {
    MCTestFailDescriptorInit,
    MCTestFailDisplayInit,
    MCTestFailSettingsInit,
    MCTestFailModeInit,
    MCTestFailApplySettings,
    MCTestFailZeroDisplayID,
    MCTestFailBoundsX,
    MCTestFailBoundsY,
    MCTestFailBoundsWidth,
    MCTestFailBoundsWidthNonpositive,
    MCTestFailBoundsHeightNonfinite,
    MCTestFailBoundsHeight,
} MCTestCreateFailure;

static void MCTestCheckCreateFailure(MCTestCreateFailure failure, const char *name) {
    MCTestFakeRuntimeState state;
    if (!MCTestInitializeFakeRuntime(&state)) {
        MCTestCheck(NO, "synthetic lifecycle classes are available");
        gFakeRuntimeState = NULL;
        return;
    }
    switch (failure) {
        case MCTestFailDescriptorInit: state.failDescriptorInit = YES; break;
        case MCTestFailDisplayInit: state.failDisplayInit = YES; break;
        case MCTestFailSettingsInit: state.failSettingsInit = YES; break;
        case MCTestFailModeInit: state.failModeInit = YES; break;
        case MCTestFailApplySettings: state.applySettingsResult = NO; break;
        case MCTestFailZeroDisplayID: state.displayID = 0; break;
        case MCTestFailBoundsX: state.bounds.origin.x = NAN; break;
        case MCTestFailBoundsY: state.bounds.origin.y = INFINITY; break;
        case MCTestFailBoundsWidth: state.bounds.size.width = NAN; break;
        case MCTestFailBoundsWidthNonpositive: state.bounds.size.width = 0; break;
        case MCTestFailBoundsHeightNonfinite: state.bounds.size.height = NAN; break;
        case MCTestFailBoundsHeight: state.bounds.size.height = 0; break;
    }

    uint32_t displayID = 123;
    double x = 1.25;
    double y = 2.5;
    double width = 3.75;
    double height = 4.5;
    void *handle = MCVirtualDisplayCreateWithHooks(1920, 1080, &displayID, &x, &y, &width,
                                                  &height, &kSyntheticVirtualDisplayRuntime);
    MCTestCheck(handle == NULL, name);
    if (handle) MCVirtualDisplayRelease(handle);
    MCTestCheck(displayID == 123 && x == 1.25 && y == 2.5 && width == 3.75 && height == 4.5,
                "failed create leaves output values untouched");
    BOOL expectsBoundsLookup = failure >= MCTestFailBoundsX;
    MCTestCheck(state.boundsLookupCount == (expectsBoundsLookup ? 1 : 0),
                "bounds lookup occurs only after a nonzero display identifier");
    if (state.boundsLookupCount == 1) {
        MCTestCheck(state.lastBoundsDisplayID == 771, "bounds hook receives the injected display identifier");
    }
    gFakeRuntimeState = NULL;
}

static void MCTestCheckCreatePreflight(void) {
    MCTestFakeRuntimeState state;
    if (!MCTestInitializeFakeRuntime(&state)) {
        MCTestCheck(NO, "synthetic lifecycle classes are available for preflight");
        gFakeRuntimeState = NULL;
        return;
    }
    uint32_t displayID = 123;
    double x = 1.25;
    double y = 2.5;
    double width = 3.75;
    double height = 4.5;
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 1080, NULL, &x, &y, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "missing display ID output is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 1080, &displayID, NULL, &y, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "missing x output is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 1080, &displayID, &x, NULL, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "missing y output is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 1080, &displayID, &x, &y, NULL, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "missing bounds width output is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 1080, &displayID, &x, &y, &width, NULL,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "missing bounds height output is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(639, 1080, &displayID, &x, &y, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "width below the minimum is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 479, &displayID, &x, &y, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "height below the minimum is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(8193, 1080, &displayID, &x, &y, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "width above the maximum is rejected before runtime lookup");
    MCTestCheck(MCVirtualDisplayCreateWithHooks(1920, 8193, &displayID, &x, &y, &width, &height,
                                               &kSyntheticVirtualDisplayRuntime) == NULL,
                "height above the maximum is rejected before runtime lookup");
    MCTestCheck(state.classLookupCount == 0 && state.boundsLookupCount == 0,
                "argument validation does not resolve classes or bounds");
    gFakeRuntimeState = NULL;
}

static void MCTestCheckSuccessfulCreateAndRelease(void) {
    MCTestFakeRuntimeState state;
    if (!MCTestInitializeFakeRuntime(&state)) {
        MCTestCheck(NO, "synthetic lifecycle classes are available for successful create");
        gFakeRuntimeState = NULL;
        return;
    }
    uint32_t displayID = 0;
    double x = 0;
    double y = 0;
    double width = 0;
    double height = 0;
    void *handle = NULL;
    @autoreleasepool {
        handle = MCVirtualDisplayCreateWithHooks(1920, 1080, &displayID, &x, &y, &width,
                                                 &height, &kSyntheticVirtualDisplayRuntime);
    }
    MCTestCheck(handle != NULL, "synthetic guarded create returns a retained display handle");
    MCTestCheck(state.classLookupCount == 8, "guard and create use only injected synthetic class lookups");
    MCTestCheck(state.descriptorInitCount == 1 && state.displayInitCount == 1
                && state.settingsInitCount == 1 && state.modeInitCount == 1,
                "successful lifecycle initializes each synthetic object once");
    MCTestCheck(state.descriptorQueueIsMain && state.descriptorNameIsExpected
                && state.descriptorMaxWidth == 1920 && state.descriptorMaxHeight == 1080
                && CGSizeEqualToSize(state.descriptorSize, CGSizeMake(600, 340))
                && state.descriptorVendorID == 0x4D430001
                && state.descriptorProductID == 0x4D430001
                && state.descriptorSerialNumber == 0x4D430001,
                "successful lifecycle configures the descriptor through synthetic methods");
    MCTestCheck(state.displaySawDescriptor && state.settingsHiDPI == 0
                && state.settingsSawModes && state.modeCount == 1 && state.settingsUsedExpectedMode
                && state.modeWidth == 1920 && state.modeHeight == 1080
                && state.modeRefreshRate == 60.0 && state.displayAppliedExpectedSettings
                && state.applySettingsCount == 1,
                "successful lifecycle creates and applies the requested synthetic mode");
    MCTestCheck(state.boundsLookupCount == 1 && state.lastBoundsDisplayID == 771,
                "successful lifecycle validates bounds through injected metadata");
    MCTestCheck(displayID == 771 && x == 31.5 && y == 48.25 && width == 1920 && height == 1080,
                "successful lifecycle copies validated injected metadata to outputs");
    BOOL syntheticClassNames = YES;
    Class classes[] = { state.descriptorClass, state.displayClass, state.settingsClass, state.modeClass };
    const char *prefix = "MCTestVDISP01_";
    for (size_t index = 0; index < sizeof(classes) / sizeof(classes[0]); index++) {
        syntheticClassNames = syntheticClassNames && classes[index]
            && strncmp(class_getName(classes[index]), prefix, strlen(prefix)) == 0;
    }
    MCTestCheck(syntheticClassNames, "runtime fixture classes have unique synthetic names");
    MCTestCheck(gWeakSyntheticDisplay != nil, "retained display stays alive while caller owns its handle");
    if (handle) MCVirtualDisplayRelease(handle);
    MCTestCheck(gWeakSyntheticDisplay == nil, "releasing the returned handle deallocates the fake display");
    gFakeRuntimeState = NULL;
}

static void MCTestCheckStandaloneHandleRelease(void) {
    Class cls = MCTestCreateSyntheticClass();
    __weak id weakObject = nil;
    void *handle = NULL;
    @autoreleasepool {
        id object = [[cls alloc] init];
        weakObject = object;
        handle = (__bridge_retained void *)object;
        object = nil;
    }
    MCTestCheck(weakObject != nil, "standalone retained handle keeps a synthetic object alive");
    MCVirtualDisplayRelease(handle);
    MCTestCheck(weakObject == nil, "release function consumes a retained synthetic handle");
}

static void MCTestVirtualDisplayLifecycle(void) {
    MCTestCheckCreatePreflight();
    MCTestCheckCreateFailure(MCTestFailDescriptorInit, "descriptor init failure returns NULL");
    MCTestCheckCreateFailure(MCTestFailDisplayInit, "display constructor failure returns NULL");
    MCTestCheckCreateFailure(MCTestFailSettingsInit, "settings init failure returns NULL");
    MCTestCheckCreateFailure(MCTestFailModeInit, "mode constructor failure returns NULL");
    MCTestCheckCreateFailure(MCTestFailApplySettings, "settings rejection returns NULL");
    MCTestCheckCreateFailure(MCTestFailZeroDisplayID, "zero display identifier returns NULL");
    MCTestCheckCreateFailure(MCTestFailBoundsX, "nonfinite bounds x returns NULL");
    MCTestCheckCreateFailure(MCTestFailBoundsY, "nonfinite bounds y returns NULL");
    MCTestCheckCreateFailure(MCTestFailBoundsWidth, "nonfinite bounds width returns NULL");
    MCTestCheckCreateFailure(MCTestFailBoundsWidthNonpositive, "nonpositive bounds width returns NULL");
    MCTestCheckCreateFailure(MCTestFailBoundsHeightNonfinite, "nonfinite bounds height returns NULL");
    MCTestCheckCreateFailure(MCTestFailBoundsHeight, "nonpositive bounds height returns NULL");
    MCTestCheckSuccessfulCreateAndRelease();
    MCTestCheckStandaloneHandleRelease();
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
    @autoreleasepool {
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
        MCTestVirtualDisplayLifecycle();
        return gFailures == 0 ? 0 : 1;
    }
}

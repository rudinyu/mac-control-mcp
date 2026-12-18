#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// Use typed Objective-C sends for init-family methods so ARC observes their +1 return convention.
@protocol MCVirtualDisplayConstructors
- (instancetype)initWithDescriptor:(id)descriptor;
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

static id MCAllocInit(Class cls) {
    id allocated = [(id)cls alloc];
    return allocated ? [allocated init] : nil;
}

typedef struct {
    const char *selectorName;
    const char *returnType;
    size_t argumentCount;
    const char *argumentTypes[3];
} MCMethodSignature;

static BOOL MCHasMethodSignature(Class cls, const MCMethodSignature *expected) {
    if (!cls || !expected) return NO;
    Method method = class_getInstanceMethod(cls, sel_registerName(expected->selectorName));
    if (!method || method_getNumberOfArguments(method) != expected->argumentCount + 2) return NO;

    char *actualReturnType = method_copyReturnType(method);
    BOOL returnTypeMatches = actualReturnType && strcmp(actualReturnType, expected->returnType) == 0;
    free(actualReturnType);
    if (!returnTypeMatches) return NO;

    const char *implicitArgumentTypes[] = { @encode(id), @encode(SEL) };
    for (unsigned int index = 0; index < 2; index++) {
        char *actualArgumentType = method_copyArgumentType(method, index);
        BOOL argumentTypeMatches = actualArgumentType
            && strcmp(actualArgumentType, implicitArgumentTypes[index]) == 0;
        free(actualArgumentType);
        if (!argumentTypeMatches) return NO;
    }

    for (size_t index = 0; index < expected->argumentCount; index++) {
        char *actualArgumentType = method_copyArgumentType(method, (unsigned int)index + 2);
        BOOL argumentTypeMatches = actualArgumentType
            && strcmp(actualArgumentType, expected->argumentTypes[index]) == 0;
        free(actualArgumentType);
        if (!argumentTypeMatches) return NO;
    }
    return YES;
}

static BOOL MCClassHasMethodSignatures(Class cls, const MCMethodSignature *expected, size_t count) {
    if (!cls) return NO;
    for (size_t index = 0; index < count; index++) {
        if (!MCHasMethodSignature(cls, &expected[index])) return NO;
    }
    return YES;
}

// These exact ABI shapes match the private selector invocations guarded by MCVirtualDisplayCreate below.
// Any runtime drift disables creation before the first private selector is invoked.
static const MCMethodSignature kVirtualDisplayDescriptorMethods[] = {
    { "init", @encode(id), 0, { NULL, NULL, NULL } },
    { "setQueue:", @encode(void), 1, { @encode(id), NULL, NULL } },
    { "setName:", @encode(void), 1, { @encode(id), NULL, NULL } },
    { "setMaxPixelsWide:", @encode(void), 1, { @encode(uint32_t), NULL, NULL } },
    { "setMaxPixelsHigh:", @encode(void), 1, { @encode(uint32_t), NULL, NULL } },
    { "setSizeInMillimeters:", @encode(void), 1, { @encode(CGSize), NULL, NULL } },
    { "setVendorID:", @encode(void), 1, { @encode(uint32_t), NULL, NULL } },
    { "setProductID:", @encode(void), 1, { @encode(uint32_t), NULL, NULL } },
    { "setSerialNum:", @encode(void), 1, { @encode(uint32_t), NULL, NULL } },
};

static const MCMethodSignature kVirtualDisplayMethods[] = {
    { "initWithDescriptor:", @encode(id), 1, { @encode(id), NULL, NULL } },
    { "applySettings:", @encode(BOOL), 1, { @encode(id), NULL, NULL } },
    { "displayID", @encode(uint32_t), 0, { NULL, NULL, NULL } },
};

static const MCMethodSignature kVirtualDisplaySettingsMethods[] = {
    { "init", @encode(id), 0, { NULL, NULL, NULL } },
    { "setModes:", @encode(void), 1, { @encode(id), NULL, NULL } },
    { "setHiDPI:", @encode(void), 1, { @encode(uint32_t), NULL, NULL } },
};

static const MCMethodSignature kVirtualDisplayModeMethods[] = {
    { "initWithWidth:height:refreshRate:", @encode(id), 3,
      { @encode(uint32_t), @encode(uint32_t), @encode(double) } },
};

static BOOL MCVirtualDisplaySignaturesAvailable(Class descriptor, Class display,
                                                Class settings, Class mode) {
    return MCClassHasMethodSignatures(
               descriptor, kVirtualDisplayDescriptorMethods,
               sizeof(kVirtualDisplayDescriptorMethods) / sizeof(kVirtualDisplayDescriptorMethods[0]))
        && MCClassHasMethodSignatures(
               display, kVirtualDisplayMethods,
               sizeof(kVirtualDisplayMethods) / sizeof(kVirtualDisplayMethods[0]))
        && MCClassHasMethodSignatures(
               settings, kVirtualDisplaySettingsMethods,
               sizeof(kVirtualDisplaySettingsMethods) / sizeof(kVirtualDisplaySettingsMethods[0]))
        && MCClassHasMethodSignatures(
               mode, kVirtualDisplayModeMethods,
               sizeof(kVirtualDisplayModeMethods) / sizeof(kVirtualDisplayModeMethods[0]));
}

typedef struct {
    Class (*classForName)(NSString *name);
    CGRect (*boundsForDisplayID)(uint32_t displayID);
} MCVirtualDisplayRuntimeHooks;

static Class MCSystemClassForName(NSString *name) {
    return NSClassFromString(name);
}

static CGRect MCSystemBoundsForDisplayID(uint32_t displayID) {
    return CGDisplayBounds(displayID);
}

static const MCVirtualDisplayRuntimeHooks kSystemVirtualDisplayRuntime = {
    .classForName = MCSystemClassForName,
    .boundsForDisplayID = MCSystemBoundsForDisplayID,
};

static BOOL MCVirtualDisplayRuntimeAvailableWithHooks(const MCVirtualDisplayRuntimeHooks *hooks) {
    if (!hooks || !hooks->classForName) return NO;
    Class descriptor = hooks->classForName(@"CGVirtualDisplayDescriptor");
    Class display = hooks->classForName(@"CGVirtualDisplay");
    Class settings = hooks->classForName(@"CGVirtualDisplaySettings");
    Class mode = hooks->classForName(@"CGVirtualDisplayMode");
    return MCVirtualDisplaySignaturesAvailable(descriptor, display, settings, mode);
}

BOOL MCVirtualDisplayRuntimeAvailable(void) {
    return MCVirtualDisplayRuntimeAvailableWithHooks(&kSystemVirtualDisplayRuntime);
}

// Returned handle is retained across the C/Swift boundary and must be released by MacControl.app.
static void *MCVirtualDisplayCreateWithHooks(uint32_t width, uint32_t height, uint32_t *displayID,
                                            double *x, double *y, double *boundsWidth,
                                            double *boundsHeight,
                                            const MCVirtualDisplayRuntimeHooks *hooks) {
    if (!displayID || !x || !y || !boundsWidth || !boundsHeight
        || width < 640 || height < 480 || width > 8192 || height > 8192
        || !hooks || !hooks->classForName || !hooks->boundsForDisplayID
        || !MCVirtualDisplayRuntimeAvailableWithHooks(hooks)) return NULL;

    @try {
        Class descriptorClass = hooks->classForName(@"CGVirtualDisplayDescriptor");
        Class displayClass = hooks->classForName(@"CGVirtualDisplay");
        Class settingsClass = hooks->classForName(@"CGVirtualDisplaySettings");
        Class modeClass = hooks->classForName(@"CGVirtualDisplayMode");

        id descriptor = MCAllocInit(descriptorClass);
        if (!descriptor) return NULL;
        ((void (*)(id, SEL, id))objc_msgSend)(descriptor, @selector(setQueue:), dispatch_get_main_queue());
        ((void (*)(id, SEL, id))objc_msgSend)(descriptor, @selector(setName:), @"MacControl Agent Display");
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, @selector(setMaxPixelsWide:), width);
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, @selector(setMaxPixelsHigh:), height);
        ((void (*)(id, SEL, CGSize))objc_msgSend)(descriptor, @selector(setSizeInMillimeters:),
                                                  CGSizeMake(600.0, 340.0));
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, @selector(setVendorID:), 0x4D430001);
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, @selector(setProductID:), 0x4D430001);
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(descriptor, @selector(setSerialNum:), 0x4D430001);

        id allocatedDisplay = [(id)displayClass alloc];
        id display = [(id<MCVirtualDisplayConstructors>)allocatedDisplay initWithDescriptor:descriptor];
        if (!display) return NULL;

        id settings = MCAllocInit(settingsClass);
        id allocatedMode = [(id)modeClass alloc];
        id mode = [(id<MCVirtualDisplayConstructors>)allocatedMode
            initWithWidth:width height:height refreshRate:60.0];
        if (!settings || !mode) return NULL;
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(settings, @selector(setHiDPI:), 0);
        ((void (*)(id, SEL, id))objc_msgSend)(settings, @selector(setModes:), @[mode]);
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(display, @selector(applySettings:), settings)) return NULL;

        uint32_t identifier = ((uint32_t (*)(id, SEL))objc_msgSend)(display, @selector(displayID));
        if (identifier == 0) return NULL;
        CGRect bounds = hooks->boundsForDisplayID(identifier);
        if (!isfinite(bounds.origin.x) || !isfinite(bounds.origin.y)
            || !isfinite(bounds.size.width) || !isfinite(bounds.size.height)
            || bounds.size.width <= 0 || bounds.size.height <= 0) return NULL;
        *displayID = identifier;
        *x = bounds.origin.x;
        *y = bounds.origin.y;
        *boundsWidth = bounds.size.width;
        *boundsHeight = bounds.size.height;
        return (__bridge_retained void *)display;
    } @catch (__unused NSException *exception) {
        return NULL;
    }
}

void *MCVirtualDisplayCreate(uint32_t width, uint32_t height, uint32_t *displayID,
                             double *x, double *y, double *boundsWidth, double *boundsHeight) {
    return MCVirtualDisplayCreateWithHooks(width, height, displayID, x, y, boundsWidth,
                                          boundsHeight, &kSystemVirtualDisplayRuntime);
}

void MCVirtualDisplayRelease(void *handle) {
    if (handle) (void)(__bridge_transfer id)handle;
}

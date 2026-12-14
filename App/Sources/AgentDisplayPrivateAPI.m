#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import <math.h>
#include <stdint.h>

static id MCAllocInit(Class cls) {
    id allocated = ((id (*)(id, SEL))objc_msgSend)((id)cls, @selector(alloc));
    return allocated ? ((id (*)(id, SEL))objc_msgSend)(allocated, @selector(init)) : nil;
}

static BOOL MCHasMethods(Class cls, const SEL *selectors, size_t count) {
    if (!cls) return NO;
    for (size_t index = 0; index < count; index++) {
        if (!class_getInstanceMethod(cls, selectors[index])) return NO;
    }
    return YES;
}

BOOL MCVirtualDisplayRuntimeAvailable(void) {
    Class descriptor = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class display = NSClassFromString(@"CGVirtualDisplay");
    Class settings = NSClassFromString(@"CGVirtualDisplaySettings");
    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    const SEL descriptorSelectors[] = {
        @selector(init), @selector(setQueue:), @selector(setName:), @selector(setMaxPixelsWide:),
        @selector(setMaxPixelsHigh:), @selector(setSizeInMillimeters:), @selector(setVendorID:),
        @selector(setProductID:), @selector(setSerialNum:)
    };
    const SEL displaySelectors[] = { @selector(initWithDescriptor:), @selector(applySettings:), @selector(displayID) };
    const SEL settingsSelectors[] = { @selector(init), @selector(setModes:), @selector(setHiDPI:) };
    const SEL modeSelectors[] = { @selector(initWithWidth:height:refreshRate:) };
    return MCHasMethods(descriptor, descriptorSelectors, sizeof(descriptorSelectors) / sizeof(SEL))
        && MCHasMethods(display, displaySelectors, sizeof(displaySelectors) / sizeof(SEL))
        && MCHasMethods(settings, settingsSelectors, sizeof(settingsSelectors) / sizeof(SEL))
        && MCHasMethods(mode, modeSelectors, sizeof(modeSelectors) / sizeof(SEL));
}

// Returned handle is retained across the C/Swift boundary and must be released by MacControl.app.
void *MCVirtualDisplayCreate(uint32_t width, uint32_t height, uint32_t *displayID,
                             double *x, double *y, double *boundsWidth, double *boundsHeight) {
    if (!displayID || !x || !y || !boundsWidth || !boundsHeight
        || width < 640 || height < 480 || width > 8192 || height > 8192
        || !MCVirtualDisplayRuntimeAvailable()) return NULL;

    @try {
        Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class displayClass = NSClassFromString(@"CGVirtualDisplay");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");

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

        id display = ((id (*)(id, SEL, id))objc_msgSend)(
            ((id (*)(id, SEL))objc_msgSend)((id)displayClass, @selector(alloc)),
            @selector(initWithDescriptor:), descriptor);
        if (!display) return NULL;

        id settings = MCAllocInit(settingsClass);
        id mode = ((id (*)(id, SEL, uint32_t, uint32_t, double))objc_msgSend)(
            ((id (*)(id, SEL))objc_msgSend)((id)modeClass, @selector(alloc)),
            @selector(initWithWidth:height:refreshRate:), width, height, 60.0);
        if (!settings || !mode) return NULL;
        ((void (*)(id, SEL, uint32_t))objc_msgSend)(settings, @selector(setHiDPI:), 0);
        ((void (*)(id, SEL, id))objc_msgSend)(settings, @selector(setModes:), @[mode]);
        if (!((BOOL (*)(id, SEL, id))objc_msgSend)(display, @selector(applySettings:), settings)) return NULL;

        uint32_t identifier = ((uint32_t (*)(id, SEL))objc_msgSend)(display, @selector(displayID));
        if (identifier == 0) return NULL;
        CGRect bounds = CGDisplayBounds(identifier);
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

void MCVirtualDisplayRelease(void *handle) {
    if (handle) (void)(__bridge_transfer id)handle;
}

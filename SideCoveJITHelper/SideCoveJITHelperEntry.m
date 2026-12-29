//
//  SideCoveJITHelperEntry.m
//  SideCoveJITHelper
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void sidecove_noop_validateAllowedClass(id self, SEL _cmd, Class cls, NSString *key, BOOL allowingInvocations) {
    (void)self;
    (void)_cmd;
    (void)cls;
    (void)key;
    (void)allowingInvocations;
}

/// Runs before dyld jumps to `_NSExtensionMain` so `NSExtensionItem.userInfo`
/// can decode the host's anonymous `NSXPCListenerEndpoint` without requiring
/// an App Group entitlement.
__attribute__((constructor))
static void SideCoveJITHelperInstallXPCDecoderShim(void) {
    Class decoderClass = NSClassFromString(@"NSXPCDecoder");
    if (!decoderClass) {
        return;
    }
    SEL selector = NSSelectorFromString(@"_validateAllowedClass:forKey:allowingInvocations:");
    Method method = class_getInstanceMethod(decoderClass, selector);
    if (!method) {
        return;
    }
    method_setImplementation(method, (IMP)sidecove_noop_validateAllowedClass);
}

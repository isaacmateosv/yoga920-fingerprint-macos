// secure_target.m — Fail-closed check that the frontmost Secure Input process is an Apple auth UI.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <Security/Security.h>

int yogafp_verify_secure_target(void) {
    @autoreleasepool {
        if (!IsSecureEventInputEnabled()) {
            return 1;
        }
        NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
        pid_t pid = front ? front.processIdentifier : -1;
        if (pid <= 0) {
            return 1;
        }

        CFDictionaryRef attrs = (__bridge CFDictionaryRef)@{
            (__bridge id)kSecGuestAttributePid: @(pid)
        };
        SecCodeRef code = NULL;
        OSStatus st = SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &code);
        if (st != errSecSuccess || !code) {
            if (code) CFRelease(code);
            return 1;
        }

        SecRequirementRef req = NULL;
        CFStringRef reqStr = CFSTR(
            "anchor apple and ("
            "identifier \"com.apple.Passwords\" or "
            "identifier \"com.apple.CoreAuthUI\" or "
            "identifier \"com.apple.LocalAuthentication.UIAgent\" or "
            "identifier \"com.apple.keychainaccess\" or "
            "identifier \"com.apple.SecurityAgent\")"
        );
        st = SecRequirementCreateWithString(reqStr, kSecCSDefaultFlags, &req);
        if (st != errSecSuccess || !req) {
            if (req) CFRelease(req);
            CFRelease(code);
            return 1;
        }

        OSStatus valid = SecCodeCheckValidity(code, kSecCSDefaultFlags, req);
        CFRelease(req);
        CFRelease(code);
        return (valid == errSecSuccess) ? 0 : 1;
    }
}

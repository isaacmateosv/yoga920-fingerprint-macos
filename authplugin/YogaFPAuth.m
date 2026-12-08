// YogaFPAuth - macOS authorization plugin: one dialog offering fingerprint (yoga-fp) or password for admin rights.
//
// Right definition (class evaluate-mechanisms), in this order:
//   YogaFPAuth:ui               SecurityAgent (runs as the logged-in user, has UI). One window with a password field
//                               and a live fingerprint status line. As soon as it appears it asks yogafpd to verify the
//                               user's own finger, tagged with a random one-time nonce. The user may type a password or
//                               touch the sensor. It decides NOTHING: it only passes method + username + (nonce or
//                               password) to the next step through the authorization context.
//   YogaFPAuth:grant,privileged authorizationhost (root, no UI). The actual decision:
//                               fingerprint -> asks yogafpd (root-owned socket) to consume the nonce: valid only if the
//                                              daemon itself recorded a real match for that user within 60 s, once.
//                               password    -> OpenDirectory password check.
//                               Both require membership in the admin group.
// Nothing in the user session can fake a fingerprint approval: it would need a match recorded by the root daemon.
// Logs (no secrets): root step -> /var/log/yogafp-auth.log ; dialog step -> ~/Library/Logs/yogafp-auth.log
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenDirectory/OpenDirectory.h>
#include <Security/AuthorizationPlugin.h>
#include <Security/AuthorizationTags.h>
#include <Security/SecRandom.h>
#include <membership.h>
#include <pwd.h>
#include <grp.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define SOCK_PATH   "/var/run/yogafpd.sock"
#define CTX_METHOD  "yogafp-method"     // "fingerprint" | "password"
#define CTX_NONCE   "yogafp-nonce"
#define CTX_PASS    "yogafp-password"   // not extractable; cleared after use
#define CTX_FAILED  "yogafp-failed"     // set by grant on a failed attempt, read by ui on retry

typedef struct { const AuthorizationCallbacks *cb; } Plugin;

typedef struct {
    Plugin *plugin;
    AuthorizationEngineRef engine;
    int kind;                       // 0 = ui, 1 = grant
    volatile int deactivated;
    void *dialog;                   // retained YFPDialog (ui)
} Mech;

// ------------------------------------------------------------------ logging (no secrets)
static void logline(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void logline(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSString *path = getuid() == 0 ? @"/var/log/yogafp-auth.log"
                                   : [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/yogafp-auth.log"];
    NSDateFormatter *df = [NSDateFormatter new]; df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    NSString *line = [NSString stringWithFormat:@"%@ [%d] %@\n", [df stringFromDate:[NSDate date]], (int)getpid(), s];
    FILE *f = fopen(path.fileSystemRepresentation, "a");
    if (f) { fputs(line.UTF8String, f); fclose(f); chmod(path.fileSystemRepresentation, 0600); }
}

// ------------------------------------------------------------------ context helpers
static NSString *ctx_string(Mech *m, const char *key) {
    const AuthorizationValue *v = NULL; AuthorizationContextFlags fl = 0;
    if (m->plugin->cb->GetContextValue(m->engine, key, &fl, &v) != errAuthorizationSuccess || !v || !v->data || !v->length) return nil;
    NSString *s = [[NSString alloc] initWithBytes:v->data length:v->length encoding:NSUTF8StringEncoding];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0"]];
}

static void ctx_set(Mech *m, const char *key, NSString *val, AuthorizationContextFlags flags) {
    const char *c = (val ?: @"").UTF8String;
    AuthorizationValue v = { strlen(c) + 1, (void *)c };
    m->plugin->cb->SetContextValue(m->engine, key, flags, &v);
}

static NSString *hint_string(Mech *m, const char *key) {
    const AuthorizationValue *v = NULL;
    if (m->plugin->cb->GetHintValue(m->engine, key, &v) != errAuthorizationSuccess || !v || !v->data) return nil;
    NSString *s = [[NSString alloc] initWithBytes:v->data length:v->length encoding:NSUTF8StringEncoding];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\0"]];
}

static NSString *requesting_app_bundle_path(Mech *m) {
    NSString *p = hint_string(m, "client-path");
    if (!p.length) return nil;
    NSMutableArray *acc = [NSMutableArray array];
    for (NSString *c in p.pathComponents) {
        [acc addObject:c];
        if ([c hasSuffix:@".app"]) return [NSString pathWithComponents:acc];
    }
    return nil;
}

static NSString *requesting_app(Mech *m) {
    NSString *p = hint_string(m, "client-path");
    if (!p.length) return @"An application";
    for (NSString *c in p.pathComponents) if ([c hasSuffix:@".app"]) return c.stringByDeletingPathExtension;
    // Apple background services are plain programs; show the names people know (Apple's own dialog does the same).
    static NSDictionary *friendly;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        friendly = @{@"appstoreagent": @"App Store", @"storedownloadd": @"App Store", @"installd": @"Installer",
                     @"system_installd": @"Installer", @"softwareupdated": @"Software Update",
                     @"SoftwareUpdateNotificationManager": @"Software Update", @"writeconfig": @"System Settings",
                     @"writeconfig.xpc": @"System Settings", @"security_authtrampoline": @"A script",
                     @"osascript": @"A script", @"sudo": @"sudo"};
    });
    NSString *last = p.lastPathComponent;
    for (NSString *c in p.pathComponents) if ([c hasSuffix:@".xpc"] && friendly[c]) return friendly[c];
    return friendly[last] ?: (last.length ? last : @"An application");
}

// Who is asking, from the requester's code signature: helps spot a strange request ("appstoreagent?").
static NSString *requester_origin(Mech *m, BOOL *warn) {
    *warn = NO;
    NSString *p = hint_string(m, "client-path");
    if (!p.length) return @"Requester unknown";
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:p], kSecCSDefaultFlags, &code) != errSecSuccess || !code) {
        *warn = YES; return [NSString stringWithFormat:@"Unverified program: %@", p];
    }
    NSString *res = nil;
    SecRequirementRef apple = NULL;
    if (SecRequirementCreateWithString(CFSTR("anchor apple"), kSecCSDefaultFlags, &apple) == errSecSuccess &&
        SecStaticCodeCheckValidity(code, kSecCSDefaultFlags, apple) == errSecSuccess) {
        res = @"Apple system component";
    } else {
        CFDictionaryRef info = NULL;
        if (SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info) == errSecSuccess && info) {
            NSArray *certs = (__bridge NSArray *)CFDictionaryGetValue(info, kSecCodeInfoCertificates);
            if (certs.count) {
                CFStringRef cn = NULL;
                SecCertificateCopyCommonName((__bridge SecCertificateRef)certs[0], &cn);
                NSString *name = cn ? (__bridge_transfer NSString *)cn : @"a developer";
                name = [name stringByReplacingOccurrencesOfString:@"Developer ID Application: " withString:@""];
                res = [NSString stringWithFormat:@"Signed by %@", name];
            }
            CFRelease(info);
        }
        if (!res) { *warn = YES; res = [NSString stringWithFormat:@"Unsigned program: %@", p]; }
    }
    if (apple) CFRelease(apple);
    CFRelease(code);
    return res;
}

static BOOL user_is_admin(uid_t uid) {
    uuid_t uu, gu; int member = 0;
    struct group *g = getgrnam("admin");
    if (!g || mbr_uid_to_uuid(uid, uu) || mbr_gid_to_uuid(g->gr_gid, gu) || mbr_check_membership(uu, gu, &member)) return NO;
    return member != 0;
}

// ------------------------------------------------------------------ daemon socket
static int daemon_connect(void) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un sa; memset(&sa, 0, sizeof sa);
    sa.sun_family = AF_UNIX; strlcpy(sa.sun_path, SOCK_PATH, sizeof sa.sun_path);
    if (connect(fd, (struct sockaddr *)&sa, sizeof sa) != 0) { close(fd); return -1; }
    uid_t pe; gid_t pg;
    if (getpeereid(fd, &pe, &pg) != 0 || pe != 0) { logline(@"daemon socket not owned by root; refusing"); close(fd); return -1; }
    return fd;
}

static BOOL send_json(int fd, NSDictionary *req) {
    NSMutableData *d = [[NSJSONSerialization dataWithJSONObject:req options:0 error:nil] mutableCopy];
    [d appendBytes:"\n" length:1];
    return write(fd, d.bytes, d.length) == (ssize_t)d.length;
}

static NSDictionary *daemon_call_once(NSDictionary *req, int timeout_s) {   // one request -> final message
    int fd = daemon_connect();
    if (fd < 0) return nil;
    struct timeval tv = { timeout_s, 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    if (!send_json(fd, req)) { close(fd); return nil; }
    FILE *f = fdopen(fd, "r"); if (!f) { close(fd); return nil; }
    NSDictionary *res = nil; char line[4096];
    while (fgets(line, sizeof line, f)) {
        NSDictionary *o = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:strlen(line)] options:0 error:nil];
        memset_s(line, sizeof line, 0, sizeof line);
        if ([o[@"done"] boolValue]) { res = o; break; }
    }
    fclose(f);
    return res;
}

// Attempts per authorization evaluation, kept in the SecurityAgent process: authd re-runs the ui mechanism for
// each try with the same engine, but does not hand the grant step's "failed" marker back to it.
static NSMutableDictionary<NSString *, NSArray *> *gAttempts;     // engine -> @[count, last time]
static int next_attempt(AuthorizationEngineRef engine) {
    static dispatch_once_t once; dispatch_once(&once, ^{ gAttempts = [NSMutableDictionary dictionary]; });
    NSString *k = [NSString stringWithFormat:@"%p", (void *)engine];
    NSArray *prev = gAttempts[k];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    // an engine address can be reused by a later, unrelated request: only count attempts within 2 minutes
    int n = (prev && now - [prev[1] doubleValue] < 120) ? [prev[0] intValue] + 1 : 1;
    gAttempts[k] = @[@(n), @(now)];
    if (gAttempts.count > 64) [gAttempts removeAllObjects];
    return n;
}

// ------------------------------------------------------------------ the dialog (SecurityAgent, runs as the user)
@interface YFPDialog : NSObject <NSWindowDelegate>
@property (assign) Mech *mech;
@property (strong) NSWindow *window;
@property (strong) NSTextField *userField, *status;
@property (strong) NSSecureTextField *passField;
@property (strong) NSImageView *icon;
@property (strong) NSView *iconBadge;
@property (copy) NSString *nonce, *selfUser;
@property (assign) int fpfd;
@property (assign) BOOL finished;
@end

@implementation YFPDialog

- (void)stopFingerprint {
    int fd = self.fpfd;
    if (fd > 0) { self.fpfd = -1; shutdown(fd, SHUT_RDWR); }   // the daemon cancels the verify on disconnect
}

- (void)finish:(AuthorizationResult)r {
    if (self.finished) return;
    self.finished = YES;
    [self stopFingerprint];
    [self.icon.layer removeAllAnimations];
    [self.window orderOut:nil];
    if (!self.mech->deactivated) self.mech->plugin->cb->SetResult(self.mech->engine, r);
}

- (void)pulseBadge {
    [self.icon.superview layoutSubtreeIfNeeded];
    CALayer *layer = self.icon.layer;
    if (!layer) return;
    [layer removeAllAnimations];
    layer.opacity = 1.0f;
    layer.transform = CATransform3DIdentity;
    CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
    pulse.fromValue = @(1.0);
    pulse.toValue = @(0.40);
    pulse.duration = 0.85;
    pulse.autoreverses = YES;
    pulse.repeatCount = HUGE_VALF;
    pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:pulse forKey:@"yogafp.auth.pulse"];
}

- (void)popBadgeSuccess {
    [self.icon.superview layoutSubtreeIfNeeded];
    CALayer *layer = self.icon.layer;
    if (!layer) return;
    [layer removeAllAnimations];
    layer.opacity = 1.0f;
    CGFloat cx = CGRectGetMidX(layer.bounds), cy = CGRectGetMidY(layer.bounds);
    CATransform3D scale = CATransform3DScale(CATransform3DMakeTranslation(cx, cy, 0), 0.62, 0.62, 1.0);
    CATransform3D fromT = CATransform3DTranslate(scale, -cx, -cy, 0);
    CASpringAnimation *pop = [CASpringAnimation animationWithKeyPath:@"transform"];
    pop.fromValue = [NSValue valueWithCATransform3D:fromT];
    pop.toValue = [NSValue valueWithCATransform3D:CATransform3DIdentity];
    pop.damping = 11.0;
    pop.stiffness = 280.0;
    pop.mass = 0.8;
    pop.duration = pop.settlingDuration;
    [layer addAnimation:pop forKey:@"yogafp.auth.pop"];
}

- (void)shakeBadgeError {
    [self.icon.superview layoutSubtreeIfNeeded];
    CALayer *layer = self.icon.layer;
    if (!layer) return;
    [layer removeAllAnimations];
    layer.opacity = 1.0f;
    CAKeyframeAnimation *shake = [CAKeyframeAnimation animationWithKeyPath:@"transform.translation.x"];
    shake.values = @[@0, @(-5), @5, @(-3), @3, @0];
    shake.duration = 0.28;
    [layer addAnimation:shake forKey:@"yogafp.auth.shake"];
}

- (void)setStatus:(NSString *)s ok:(BOOL)ok {
    self.status.stringValue = s ?: @"";
    if (ok) {
        self.status.textColor = NSColor.systemGreenColor;
        self.icon.image = [NSImage imageWithSystemSymbolName:@"checkmark.circle.fill" accessibilityDescription:@"Recognized"];
        self.icon.contentTintColor = NSColor.systemGreenColor;
        if (self.iconBadge) self.iconBadge.layer.backgroundColor = [NSColor.systemGreenColor colorWithAlphaComponent:0.16].CGColor;
        [self popBadgeSuccess];
    } else if ([s containsString:@"not recognized"] || [s containsString:@"Incorrect"] || [s containsString:@"Try again"]) {
        self.status.textColor = NSColor.systemOrangeColor;
        [self shakeBadgeError];
    } else {
        self.status.textColor = NSColor.secondaryLabelColor;
    }
}

- (void)okPressed:(id)sender {
    NSString *u = [self.userField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!u.length || !self.passField.stringValue.length) { NSBeep(); return; }
    ctx_set(self.mech, CTX_METHOD, @"password", 0);
    ctx_set(self.mech, kAuthorizationEnvironmentUsername, u, kAuthorizationContextFlagExtractable);
    ctx_set(self.mech, CTX_PASS, self.passField.stringValue, 0);
    logline(@"dialog: password submitted for %@", u);
    [self finish:kAuthorizationResultAllow];          // "continue": the root grant step decides
}

- (void)cancelPressed:(id)sender { logline(@"dialog: cancelled"); [self finish:kAuthorizationResultUserCanceled]; }
- (BOOL)windowShouldClose:(NSWindow *)w { (void)w; [self cancelPressed:nil]; return NO; }

- (void)startFingerprint {
    struct passwd *p = getpwuid(getuid());
    if (!p || !user_is_admin(getuid())) { [self setStatus:@"Enter an administrator's name and password." ok:NO]; return; }
    NSDictionary *st = daemon_call_once(@{@"op": @"status"}, 3);
    if (![st[@"enrolled"] boolValue] || ![st[@"sensor_ready"] boolValue]) {
        logline(@"dialog: fingerprint unavailable (enrolled=%@ ready=%@)", st[@"enrolled"], st[@"sensor_ready"]);
        [self setStatus:@"Fingerprint not available - enter your password." ok:NO]; return;
    }
    uint8_t rnd[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof rnd, rnd) != errSecSuccess) { [self setStatus:@"" ok:NO]; return; }
    NSMutableString *n = [NSMutableString string];
    for (int i = 0; i < 16; i++) [n appendFormat:@"%02x", rnd[i]];
    self.nonce = n;
    int fd = daemon_connect();
    if (fd < 0) { [self setStatus:@"Fingerprint not available - enter your password." ok:NO]; return; }
    self.fpfd = fd;
    [self setStatus:@"Touch the fingerprint sensor" ok:NO];
    [self pulseBadge];
    logline(@"dialog: fingerprint started for %s", p->pw_name);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        send_json(fd, @{@"op": @"verify", @"tries": @5, @"timeout": @20, @"nonce": n});
        int rfd = dup(fd);
        FILE *f = rfd >= 0 ? fdopen(rfd, "r") : NULL;
        char line[4096]; NSDictionary *done = nil;
        while (f && fgets(line, sizeof line, f)) {
            NSDictionary *o = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:strlen(line)] options:0 error:nil];
            if (!o) continue;
            if ([o[@"done"] boolValue]) { done = o; break; }
            NSString *ev = o[@"event"], *msg = o[@"msg"];
            NSString *show = [ev isEqualToString:@"place"] ? @"Touch the fingerprint sensor"
                           : ([ev isEqualToString:@"nomatch"] || [ev isEqualToString:@"partial"] || [ev isEqualToString:@"lift"]) ? msg : nil;
            if (show) dispatch_async(dispatch_get_main_queue(), ^{ if (!self.finished) [self setStatus:show ok:NO]; });
        }
        if (f) fclose(f);
        close(fd);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.finished) return;
            if ([done[@"ok"] boolValue] && [done[@"match"] boolValue]) {
                NSString *finger = [done[@"finger"] isKindOfClass:[NSString class]] ? done[@"finger"] : nil;
                logline(@"dialog: fingerprint matched; handing the nonce to the root step");
                [self setStatus:(finger.length ? [NSString stringWithFormat:@"Recognized · %@", finger] : @"Recognized") ok:YES];
                ctx_set(self.mech, CTX_METHOD, @"fingerprint", 0);
                ctx_set(self.mech, CTX_NONCE, self.nonce, 0);
                ctx_set(self.mech, kAuthorizationEnvironmentUsername, self.selfUser, kAuthorizationContextFlagExtractable);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    [self finish:kAuthorizationResultAllow];
                });
            } else {
                NSString *why = done[@"reason"] ?: done[@"error"] ?: @"no reply";
                logline(@"dialog: fingerprint ended without a match (%@)", why);
                [self setStatus:@"Fingerprint not recognized - enter your password." ok:NO];
            }
        });
    });
}

- (void)showFor:(Mech *)m {
    self.mech = m; self.fpfd = -1;
    struct passwd *p = getpwuid(getuid());
    self.selfUser = p ? @(p->pw_name) : @"";
    BOOL retry = [ctx_string(m, CTX_FAILED) isEqualToString:@"1"] || next_attempt(m->engine) > 1;

    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 444, 290)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView
                                                backing:NSBackingStoreBuffered defer:NO];
    w.title = @"";
    w.titlebarAppearsTransparent = YES;
    w.titleVisibility = NSWindowTitleHidden;
    w.delegate = self;
    w.level = NSModalPanelWindowLevel + 1;
    w.releasedWhenClosed = NO;
    w.movableByWindowBackground = YES;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 444, 290)];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    w.contentView = bg;

    NSView *iconHost = [NSView new];
    iconHost.translatesAutoresizingMaskIntoConstraints = NO;
    [bg addSubview:iconHost];

    NSString *appBundle = requesting_app_bundle_path(m);
    if (appBundle.length) {
        NSImageView *appIcon = [NSImageView imageViewWithImage:[NSWorkspace.sharedWorkspace iconForFile:appBundle]];
        appIcon.translatesAutoresizingMaskIntoConstraints = NO;
        appIcon.imageScaling = NSImageScaleProportionallyUpOrDown;
        appIcon.wantsLayer = YES;
        appIcon.layer.cornerRadius = 12;
        appIcon.layer.masksToBounds = YES;
        [iconHost addSubview:appIcon];

        NSView *badgeBg = [NSView new];
        badgeBg.translatesAutoresizingMaskIntoConstraints = NO;
        badgeBg.wantsLayer = YES;
        badgeBg.layer.cornerRadius = 14;
        badgeBg.layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.16].CGColor;
        badgeBg.layer.borderWidth = 1;
        badgeBg.layer.borderColor = [NSColor.windowBackgroundColor colorWithAlphaComponent:0.85].CGColor;
        [iconHost addSubview:badgeBg];
        self.iconBadge = badgeBg;

        self.icon = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"touchid" accessibilityDescription:@"Fingerprint"]];
        self.icon.translatesAutoresizingMaskIntoConstraints = NO;
        self.icon.wantsLayer = YES;
        self.icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:16 weight:NSFontWeightMedium];
        self.icon.contentTintColor = NSColor.controlAccentColor;
        [badgeBg addSubview:self.icon];

        [NSLayoutConstraint activateConstraints:@[
            [appIcon.topAnchor constraintEqualToAnchor:iconHost.topAnchor],
            [appIcon.leadingAnchor constraintEqualToAnchor:iconHost.leadingAnchor],
            [appIcon.widthAnchor constraintEqualToConstant:54],
            [appIcon.heightAnchor constraintEqualToConstant:54],
            [badgeBg.trailingAnchor constraintEqualToAnchor:iconHost.trailingAnchor],
            [badgeBg.bottomAnchor constraintEqualToAnchor:iconHost.bottomAnchor],
            [badgeBg.widthAnchor constraintEqualToConstant:28],
            [badgeBg.heightAnchor constraintEqualToConstant:28],
            [self.icon.centerXAnchor constraintEqualToAnchor:badgeBg.centerXAnchor],
            [self.icon.centerYAnchor constraintEqualToAnchor:badgeBg.centerYAnchor],
            [self.icon.widthAnchor constraintEqualToConstant:20],
            [self.icon.heightAnchor constraintEqualToConstant:20],
        ]];
    } else {
        NSView *badgeBg = [NSView new];
        badgeBg.translatesAutoresizingMaskIntoConstraints = NO;
        badgeBg.wantsLayer = YES;
        badgeBg.layer.cornerRadius = 27;
        badgeBg.layer.backgroundColor = [NSColor.controlAccentColor colorWithAlphaComponent:0.15].CGColor;
        [iconHost addSubview:badgeBg];
        self.iconBadge = badgeBg;

        self.icon = [NSImageView imageViewWithImage:[NSImage imageWithSystemSymbolName:@"touchid" accessibilityDescription:@"Fingerprint"]];
        self.icon.translatesAutoresizingMaskIntoConstraints = NO;
        self.icon.wantsLayer = YES;
        self.icon.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:30 weight:NSFontWeightMedium];
        self.icon.contentTintColor = NSColor.controlAccentColor;
        [badgeBg addSubview:self.icon];

        [NSLayoutConstraint activateConstraints:@[
            [badgeBg.centerXAnchor constraintEqualToAnchor:iconHost.centerXAnchor],
            [badgeBg.centerYAnchor constraintEqualToAnchor:iconHost.centerYAnchor],
            [badgeBg.widthAnchor constraintEqualToConstant:54],
            [badgeBg.heightAnchor constraintEqualToConstant:54],
            [self.icon.centerXAnchor constraintEqualToAnchor:badgeBg.centerXAnchor],
            [self.icon.centerYAnchor constraintEqualToAnchor:badgeBg.centerYAnchor],
            [self.icon.widthAnchor constraintEqualToConstant:34],
            [self.icon.heightAnchor constraintEqualToConstant:34],
        ]];
    }

    NSTextField *title = [NSTextField wrappingLabelWithString:[NSString stringWithFormat:@"%@ wants to make changes.", requesting_app(m)]];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
    [bg addSubview:title];

    BOOL warn = NO;
    NSString *origin = requester_origin(m, &warn);
    NSTextField *orig = [NSTextField labelWithString:[NSString stringWithFormat:@"%@%@", warn ? @"⚠︎ " : @"", origin]];
    orig.translatesAutoresizingMaskIntoConstraints = NO;
    orig.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    orig.lineBreakMode = NSLineBreakByTruncatingMiddle;
    orig.textColor = warn ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor;
    orig.toolTip = hint_string(m, "client-path");
    [bg addSubview:orig];

    NSTextField *info = [NSTextField wrappingLabelWithString:@"Touch the fingerprint sensor or enter an administrator's password to allow this."];
    info.translatesAutoresizingMaskIntoConstraints = NO;
    info.font = [NSFont systemFontOfSize:11.5];
    info.textColor = NSColor.secondaryLabelColor;
    [bg addSubview:info];

    self.userField = [NSTextField new];
    self.userField.translatesAutoresizingMaskIntoConstraints = NO;
    self.userField.bezelStyle = NSTextFieldRoundedBezel;
    self.userField.placeholderString = @"User Name";
    self.userField.stringValue = self.selfUser;
    [bg addSubview:self.userField];

    self.passField = [NSSecureTextField new];
    self.passField.translatesAutoresizingMaskIntoConstraints = NO;
    self.passField.bezelStyle = NSTextFieldRoundedBezel;
    self.passField.placeholderString = @"Password";
    self.passField.target = self;
    self.passField.action = @selector(okPressed:);
    [bg addSubview:self.passField];

    self.status = [NSTextField labelWithString:@""];
    self.status.translatesAutoresizingMaskIntoConstraints = NO;
    self.status.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    self.status.textColor = NSColor.secondaryLabelColor;
    self.status.lineBreakMode = NSLineBreakByTruncatingTail;
    [bg addSubview:self.status];

    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:self action:@selector(okPressed:)];
    ok.translatesAutoresizingMaskIntoConstraints = NO;
    ok.bezelStyle = NSBezelStyleRounded;
    ok.keyEquivalent = @"\r";
    [bg addSubview:ok];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelPressed:)];
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    cancel.bezelStyle = NSBezelStyleRounded;
    cancel.keyEquivalent = @"\033";
    [bg addSubview:cancel];

    [NSLayoutConstraint activateConstraints:@[
        [iconHost.leadingAnchor constraintEqualToAnchor:bg.leadingAnchor constant:20],
        [iconHost.topAnchor constraintEqualToAnchor:bg.topAnchor constant:26],
        [iconHost.widthAnchor constraintEqualToConstant:62],
        [iconHost.heightAnchor constraintEqualToConstant:62],

        [title.leadingAnchor constraintEqualToAnchor:iconHost.trailingAnchor constant:16],
        [title.trailingAnchor constraintEqualToAnchor:bg.trailingAnchor constant:-22],
        [title.topAnchor constraintEqualToAnchor:bg.topAnchor constant:26],

        [orig.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [orig.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [orig.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:4],

        [info.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [info.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [info.topAnchor constraintEqualToAnchor:orig.bottomAnchor constant:8],

        [self.userField.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [self.userField.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [self.userField.topAnchor constraintEqualToAnchor:info.bottomAnchor constant:14],
        [self.userField.heightAnchor constraintEqualToConstant:24],

        [self.passField.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [self.passField.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [self.passField.topAnchor constraintEqualToAnchor:self.userField.bottomAnchor constant:8],
        [self.passField.heightAnchor constraintEqualToConstant:24],

        [self.status.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [self.status.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [self.status.topAnchor constraintEqualToAnchor:self.passField.bottomAnchor constant:10],

        [ok.trailingAnchor constraintEqualToAnchor:bg.trailingAnchor constant:-22],
        [ok.bottomAnchor constraintEqualToAnchor:bg.bottomAnchor constant:-18],
        [ok.widthAnchor constraintEqualToConstant:84],

        [cancel.trailingAnchor constraintEqualToAnchor:ok.leadingAnchor constant:-10],
        [cancel.bottomAnchor constraintEqualToAnchor:ok.bottomAnchor],
        [cancel.widthAnchor constraintEqualToConstant:84],
    ]];

    [w center];
    w.initialFirstResponder = self.passField;
    self.window = w;
    [NSApp activateIgnoringOtherApps:YES];
    [w makeKeyAndOrderFront:nil];
    logline(@"dialog: shown for %@ (retry=%d)", requesting_app(m), retry);
    [self startFingerprint];
    if (retry) [self setStatus:@"Incorrect password. Try again, or touch the sensor." ok:NO];
}
@end

// ------------------------------------------------------------------ grant step (root, authorizationhost)
static BOOL od_password_ok(NSString *user, NSString *pw) {
    NSError *e = nil;
    ODNode *node = [ODNode nodeWithSession:[ODSession defaultSession] type:kODNodeTypeAuthentication error:&e];
    ODRecord *rec = [node recordWithRecordType:kODRecordTypeUsers name:user attributes:nil error:&e];
    return rec && [rec verifyPassword:pw error:&e];
}

static void set_identity(Mech *m, NSString *user, struct passwd *p) {
    uid_t uid = p->pw_uid; gid_t gid = p->pw_gid;
    ctx_set(m, kAuthorizationEnvironmentUsername, user, kAuthorizationContextFlagExtractable);
    AuthorizationValue vu = { sizeof(uid), &uid }; m->plugin->cb->SetContextValue(m->engine, "uid", kAuthorizationContextFlagExtractable, &vu);
    AuthorizationValue vg = { sizeof(gid), &gid }; m->plugin->cb->SetContextValue(m->engine, "gid", kAuthorizationContextFlagExtractable, &vg);
}

static void invoke_grant(Mech *m) {
    NSString *method = ctx_string(m, CTX_METHOD);
    NSString *user = ctx_string(m, kAuthorizationEnvironmentUsername);
    NSString *rightName = hint_string(m, "authorize-right");
    BOOL needsCred = [rightName isEqualToString:@"system.preferences.accounts"] ||
                     [rightName isEqualToString:@"system.preferences.security"];
    struct passwd *p = user.length ? getpwnam(user.UTF8String) : NULL;
    BOOL ok = NO;
    NSString *fpPass = nil;
    if (p && user_is_admin(p->pw_uid)) {
        if ([method isEqualToString:@"fingerprint"]) {
            NSString *nonce = ctx_string(m, CTX_NONCE);
            NSDictionary *r = nonce.length ? daemon_call_once(@{@"op": @"consume_match", @"nonce": nonce, @"uid": @(p->pw_uid), @"include_cred": @(needsCred)}, 5) : nil;
            ok = [r[@"ok"] boolValue] && [r[@"valid"] boolValue];
            if (needsCred && ok && [r[@"password"] isKindOfClass:[NSString class]]) {
                NSString *cand = r[@"password"];
                if (cand.length) fpPass = cand;
            }
            logline(@"grant: fingerprint for %@ (right=%@ cred=%d) -> %@", user, rightName ?: @"(unknown)", needsCred ? 1 : 0, ok ? @"accepted (daemon confirmed the match)" : @"rejected");
        } else if ([method isEqualToString:@"password"]) {
            NSString *pw = ctx_string(m, CTX_PASS);
            ok = pw.length && od_password_ok(user, pw);
            logline(@"grant: password for %@ -> %@", user, ok ? @"accepted" : @"rejected");
            if (ok) daemon_call_once(@{@"op": @"password_ok", @"uid": @(p->pw_uid)}, 3);   // Touch ID-style policy
        } else {
            logline(@"grant: no method in context -> rejected");
        }
    } else {
        logline(@"grant: %@ is not an administrator (method %@) -> rejected", user ?: @"(none)", method ?: @"(none)");
    }
    NSString *pwOK = fpPass ?: ((ok && [method isEqualToString:@"password"]) ? ctx_string(m, CTX_PASS) : nil);
    ctx_set(m, CTX_PASS, @"", 0);                     // our private copy is always cleared
    ctx_set(m, CTX_NONCE, @"", 0);
    ctx_set(m, CTX_FAILED, ok ? @"0" : @"1", 0);
    if (ok) set_identity(m, user, p);
    // Password approvals (and fingerprint approvals backed by the opt-in Root Vault) provide an extractable password.
    if (pwOK.length) ctx_set(m, kAuthorizationEnvironmentPassword, pwOK, kAuthorizationContextFlagExtractable);
    fpPass = nil;
    pwOK = nil;
    m->plugin->cb->SetResult(m->engine, ok ? kAuthorizationResultAllow : kAuthorizationResultDeny);
}

// ------------------------------------------------------------------ plugin interface
static OSStatus PluginDestroy(AuthorizationPluginRef inPlugin) { free(inPlugin); return errAuthorizationSuccess; }

static OSStatus MechanismCreate(AuthorizationPluginRef inPlugin, AuthorizationEngineRef inEngine,
                                AuthorizationMechanismId mechanismId, AuthorizationMechanismRef *outMechanism) {
    Mech *m = calloc(1, sizeof(Mech));
    if (!m) return errAuthorizationInternal;
    m->plugin = (Plugin *)inPlugin; m->engine = inEngine;
    if (strcmp(mechanismId, "ui") == 0) m->kind = 0;
    else if (strcmp(mechanismId, "grant") == 0) m->kind = 1;
    else { logline(@"unknown mechanism %s", mechanismId); free(m); return errAuthorizationInternal; }
    *outMechanism = m;
    return errAuthorizationSuccess;
}

static OSStatus MechanismInvoke(AuthorizationMechanismRef inMechanism) {
    Mech *m = (Mech *)inMechanism;
    @autoreleasepool {
        if (m->kind == 1) { invoke_grant(m); return errAuthorizationSuccess; }

        // Non-interactive callers (e.g. loginwindow right after the FileVault unlock) pass the credentials in the
        // authorization environment and expect no UI. Behave like Apple's rule: hand them to the root step, which
        // verifies them. Never show a window for these.
        NSString *hu = hint_string(m, kAuthorizationEnvironmentUsername);
        NSString *hp = hint_string(m, kAuthorizationEnvironmentPassword);
        if (hu.length && hp.length) {
            ctx_set(m, CTX_METHOD, @"password", 0);
            ctx_set(m, kAuthorizationEnvironmentUsername, hu, kAuthorizationContextFlagExtractable);
            ctx_set(m, CTX_PASS, hp, 0);
            logline(@"ui: credentials supplied by the caller for %@; no dialog", hu);
            m->plugin->cb->SetResult(m->engine, kAuthorizationResultAllow);
            return errAuthorizationSuccess;
        }

        __block BOOL shown = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            shown = YES;
            YFPDialog *dlg = [YFPDialog new];
            m->dialog = (__bridge_retained void *)dlg;
            [dlg showFor:m];
        });
        // No desktop / UI session yet (e.g. during login): never block the caller. If the dialog could not even
        // be put on screen within 6 s, decline so macOS continues immediately instead of waiting minutes.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
            if (!shown && !m->deactivated) {
                logline(@"ui: no UI session to show the dialog; declining");
                m->deactivated = 1;
                m->plugin->cb->SetResult(m->engine, kAuthorizationResultUndefined);
            }
        });
    }
    return errAuthorizationSuccess;
}

static OSStatus MechanismDeactivate(AuthorizationMechanismRef inMechanism) {
    Mech *m = (Mech *)inMechanism;
    m->deactivated = 1;
    void *dp = m->dialog;
    if (dp) dispatch_async(dispatch_get_main_queue(), ^{
        YFPDialog *dlg = (__bridge YFPDialog *)dp;
        dlg.finished = YES; [dlg stopFingerprint]; [dlg.window orderOut:nil];
    });
    return m->plugin->cb->DidDeactivate(m->engine);
}

static OSStatus MechanismDestroy(AuthorizationMechanismRef inMechanism) {
    Mech *m = (Mech *)inMechanism;
    m->deactivated = 1;
    void *dp = m->dialog; m->dialog = NULL;
    dispatch_async(dispatch_get_main_queue(), ^{     // free on the main queue, after any pending UI blocks
        if (dp) {
            YFPDialog *dlg = (__bridge_transfer YFPDialog *)dp;
            dlg.finished = YES; [dlg stopFingerprint]; [dlg.window orderOut:nil];
        }
        free(m);
    });
    return errAuthorizationSuccess;
}

static AuthorizationPluginInterface gInterface = {
    kAuthorizationPluginInterfaceVersion, PluginDestroy, MechanismCreate, MechanismInvoke, MechanismDeactivate, MechanismDestroy
};

extern OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *, AuthorizationPluginRef *,
                                          const AuthorizationPluginInterface **) __attribute__((visibility("default")));

OSStatus AuthorizationPluginCreate(const AuthorizationCallbacks *callbacks, AuthorizationPluginRef *outPlugin,
                                   const AuthorizationPluginInterface **outPluginInterface) {
    Plugin *p = calloc(1, sizeof(Plugin));
    if (!p) return errAuthorizationInternal;
    p->cb = callbacks;
    logline(@"plugin loaded");
    *outPlugin = p;
    *outPluginInterface = &gInterface;
    return errAuthorizationSuccess;
}

#import <AppKit/AppKit.h>
#import <Security/Security.h>
#import <Sparkle/Sparkle.h>
#import <os/log.h>
#import <unistd.h>

static os_log_t updaterLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("dev.nearclip.mac", "updater"); });
    return log;
}

static BOOL retryableUpdateError(NSError *error) {
    // Never turn a validation/signing failure into a retry shortcut.
    NSError *cause = error;
    for (NSUInteger depth = 0; cause && depth < 8; depth++, cause = cause.userInfo[NSUnderlyingErrorKey]) {
        if ([cause.domain isEqualToString:SUSparkleErrorDomain] &&
            (cause.code == SUSignatureError || cause.code == SUValidationError || cause.code == SUInsufficientSigningError ||
             cause.code == SUDowngradeError || cause.code == SUNotValidUpdateError)) return NO;
    }
    return ([error.domain isEqualToString:NSURLErrorDomain] && error.code != NSURLErrorCancelled) ||
        ([error.domain isEqualToString:SUSparkleErrorDomain] &&
         (error.code == SUInstallationError || error.code == SUAgentInvalidationError ||
          error.code == SUDownloadError || error.code == SUAppcastError));
}

@interface NearClipUserDriver : SPUStandardUserDriver
@property(nonatomic) BOOL background;
@property(nonatomic, copy) void (^requestRetry)(void);
@end
@implementation NearClipUserDriver
- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)item state:(SPUUserUpdateState *)state reply:(void (^)(SPUUserUpdateChoice))reply {
    if (self.background) { reply(SPUUserUpdateChoiceDismiss); return; }
    [super showUpdateFoundWithAppcastItem:item state:state reply:reply];
}
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))acknowledgement {
    if (self.background) { acknowledgement(); return; }
    if (!retryableUpdateError(error)) { [super showUpdaterError:error acknowledgement:acknowledgement]; return; }
    [self dismissUpdateInstallation];
    NSAlert *alert = [NSAlert new];
    BOOL install = [error.domain isEqualToString:SUSparkleErrorDomain] &&
        (error.code == SUInstallationError || error.code == SUAgentInvalidationError);
    alert.messageText = install ? NSLocalizedString(@"Couldn’t finish installing the update.", nil) : NSLocalizedString(@"Couldn’t reach the update server.", nil);
    alert.informativeText = install
        ? NSLocalizedString(@"The installer may have disconnected or timed out. Retry to check for updates and verify the signature again.", nil)
        : NSLocalizedString(@"Check your network connection and try again.", nil);
    [alert addButtonWithTitle:NSLocalizedString(@"Retry", nil)]; [alert addButtonWithTitle:NSLocalizedString(@"Close", nil)];
    if ([alert runModal] == NSAlertFirstButtonReturn && self.requestRetry) self.requestRetry();
    acknowledgement();
}
@end

static NSString * const Feed = @"https://raw.githubusercontent.com/iyk2h/nearclip-releases/main/updates/appcast.xml";
static BOOL validHost(NSURL *url) {
    SecCodeRef own = NULL; SecStaticCodeRef ownStatic = NULL, host = NULL;
    SecRequirementRef requirement = NULL, hostRequirement = NULL; CFStringRef raw = NULL;
    BOOL valid = NO;
    NSString *text = nil;
    if (SecCodeCopySelf(kSecCSDefaultFlags, &own) != errSecSuccess ||
        SecCodeCopyStaticCode(own, kSecCSDefaultFlags, &ownStatic) != errSecSuccess ||
        SecCodeCopyDesignatedRequirement(ownStatic, kSecCSDefaultFlags, &requirement) != errSecSuccess ||
        SecRequirementCopyString(requirement, kSecCSDefaultFlags, &raw) != errSecSuccess) goto done;
    text = (__bridge NSString *)raw;
    if (![text containsString:@"identifier \"dev.nearclip.updater\""] ||
        ![text containsString:@"certificate"] || [text containsString:@"cdhash"]) goto done;
    text = [text stringByReplacingOccurrencesOfString:@"identifier \"dev.nearclip.updater\"" withString:@"identifier \"dev.nearclip.mac\""];
    if (SecRequirementCreateWithString((__bridge CFStringRef)text, kSecCSDefaultFlags, &hostRequirement) != errSecSuccess ||
        SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &host) != errSecSuccess) goto done;
    valid = SecStaticCodeCheckValidity(host, kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode,
                                      hostRequirement) == errSecSuccess;
done:
    if (own) CFRelease(own); if (ownStatic) CFRelease(ownStatic); if (host) CFRelease(host);
    if (requirement) CFRelease(requirement); if (hostRequirement) CFRelease(hostRequirement); if (raw) CFRelease(raw);
    return valid;
}
static BOOL validAutomaticParent(void) {
    pid_t parent = getppid();
    if (parent <= 1) return NO;
    SecCodeRef own = NULL, caller = NULL; SecStaticCodeRef ownStatic = NULL;
    SecRequirementRef requirement = NULL, hostRequirement = NULL; CFStringRef raw = NULL;
    BOOL valid = NO;
    NSString *text = nil;
    NSDictionary *attributes = @{(__bridge id)kSecGuestAttributePid: @(parent)};
    if (SecCodeCopySelf(kSecCSDefaultFlags, &own) != errSecSuccess ||
        SecCodeCopyStaticCode(own, kSecCSDefaultFlags, &ownStatic) != errSecSuccess ||
        SecCodeCopyDesignatedRequirement(ownStatic, kSecCSDefaultFlags, &requirement) != errSecSuccess ||
        SecRequirementCopyString(requirement, kSecCSDefaultFlags, &raw) != errSecSuccess) goto done;
    text = (__bridge NSString *)raw;
    if (![text containsString:@"identifier \"dev.nearclip.updater\""] ||
        ![text containsString:@"certificate"] || [text containsString:@"cdhash"]) goto done;
    text = [text stringByReplacingOccurrencesOfString:@"identifier \"dev.nearclip.updater\"" withString:@"identifier \"dev.nearclip.mac\""];
    if (SecRequirementCreateWithString((__bridge CFStringRef)text, kSecCSDefaultFlags, &hostRequirement) != errSecSuccess ||
        SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes, kSecCSDefaultFlags, &caller) != errSecSuccess) goto done;
    valid = SecCodeCheckValidity(caller, kSecCSStrictValidate, hostRequirement) == errSecSuccess && getppid() == parent;
done:
    if (own) CFRelease(own); if (ownStatic) CFRelease(ownStatic); if (caller) CFRelease(caller);
    if (requirement) CFRelease(requirement); if (hostRequirement) CFRelease(hostRequirement); if (raw) CFRelease(raw);
    return valid;
}

@interface UpdaterDelegate : NSObject <NSApplicationDelegate, SPUUpdaterDelegate>
@property(nonatomic, strong) SPUUpdater *updater;
@property(nonatomic, strong) NSBundle *host;
@property(nonatomic) BOOL automatic;
@property(nonatomic) BOOL committed;
@property(nonatomic, strong) dispatch_source_t commands;
@property(nonatomic, copy) void (^installWhenIdle)(void);
@property(nonatomic) BOOL probe;
@property(nonatomic) BOOL found;
@property(nonatomic) BOOL retryRequested;
@property(nonatomic) NSTimeInterval cycleStarted;
@end
@implementation UpdaterDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    NSArray *args = NSProcessInfo.processInfo.arguments;
    self.probe = [args containsObject:@"--probe"];
    self.automatic = [args containsObject:@"--automatic"];
    BOOL diagnostic = self.automatic || self.probe || [args containsObject:@"--configuration-check"] || [args containsObject:@"--error-policy-check"];
    [NSApp setActivationPolicy:diagnostic ? NSApplicationActivationPolicyProhibited : NSApplicationActivationPolicyAccessory];
    // The only target is the signed app containing this helper. No arbitrary
    // target paths, executable commands, or update URLs are accepted.
    NSURL *url = NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    self.host = [NSBundle bundleWithURL:url];
    NSDictionary *info = self.host.infoDictionary;
    BOOL configured = [self.host.bundleIdentifier isEqualToString:@"dev.nearclip.mac"] &&
        [info[@"SUFeedURL"] isEqualToString:Feed] &&
        [[NSData alloc] initWithBase64EncodedString:info[@"SUPublicEDKey"] ?: @"" options:0].length == 32 &&
        [info[@"SUVerifyUpdateBeforeExtraction"] boolValue] && [info[@"SURequireSignedFeed"] boolValue] &&
        [info[@"SURequireFeedBundleIdentifier"] boolValue] &&
        [info[@"SUSignedFeedFailureExpirationInterval"] isEqual:@0];
    if (!configured || !validHost(url)) {
        if (!diagnostic) {
            NSAlert *alert = [NSAlert new];
            alert.alertStyle = NSAlertStyleCritical;
            alert.messageText = NSLocalizedString(@"Couldn’t verify the updater.", nil);
            alert.informativeText = NSLocalizedString(@"Reinstall NearClip from its official release.", nil);
            [alert addButtonWithTitle:NSLocalizedString(@"OK", nil)];
            [alert runModal];
        }
        fprintf(stderr, "FAIL: update configuration or host signature invalid.\n"); exit(2);
    }
    if ([args containsObject:@"--configuration-check"]) {
        printf("PASS: signed host, pinned feed, archive verification and signed-feed policy.\n"); exit(0);
    }
    if ([args containsObject:@"--error-policy-check"]) {
        NSError *timeout = [NSError errorWithDomain:SUSparkleErrorDomain code:SUInstallationError userInfo:nil];
        NSError *signature = [NSError errorWithDomain:SUSparkleErrorDomain code:SUSignatureError userInfo:nil];
        NSError *wrapped = [NSError errorWithDomain:SUSparkleErrorDomain code:SUInstallationError userInfo:@{NSUnderlyingErrorKey:signature}];
        NSError *cancelled = [NSError errorWithDomain:SUSparkleErrorDomain code:SUInstallationCanceledError userInfo:nil];
        if (!retryableUpdateError(timeout) || retryableUpdateError(signature) || retryableUpdateError(wrapped) || retryableUpdateError(cancelled)) exit(2);
        printf("PASS: retry permits transient installation failure and rejects nested signature failures and cancellation.\n"); exit(0);
    }
    NearClipUserDriver *driver = [[NearClipUserDriver alloc] initWithHostBundle:self.host delegate:nil];
    driver.background = self.automatic;
    __weak typeof(self) weakSelf = self;
    driver.requestRetry = ^{ weakSelf.retryRequested = YES; };
    self.updater = [[SPUUpdater alloc] initWithHostBundle:self.host applicationBundle:self.host userDriver:driver delegate:self];
    NSError *error = nil;
    if (![self.updater startUpdater:&error]) {
        if (!diagnostic) { NSAlert *alert = [NSAlert alertWithError:error]; [alert runModal]; }
        fprintf(stderr, "FAIL: updater could not start.\n"); exit(2);
    }
    if (self.automatic) {
        if (!validAutomaticParent()) {
            fprintf(stderr, "FAIL: unauthorized automatic updater caller.\n"); exit(2);
        }
        if (!self.updater.automaticallyDownloadsUpdates) exit(3);
        self.commands = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(self.commands, ^{
            char command;
            ssize_t count = read(STDIN_FILENO, &command, 1);
            if (count <= 0) {
                dispatch_source_cancel(weakSelf.commands);
                if (!weakSelf.committed) [NSApp terminate:nil];
            } else if (command == 'C') {
                [NSApp terminate:nil];
            } else if (command == 'I' && weakSelf.installWhenIdle && weakSelf.updater.automaticallyDownloadsUpdates) {
                weakSelf.committed = YES;
                weakSelf.installWhenIdle();
            }
        });
        dispatch_resume(self.commands);
        self.cycleStarted = NSProcessInfo.processInfo.systemUptime;
        [self.updater checkForUpdatesInBackground];
    } else if (self.probe) [self.updater checkForUpdateInformation];
    else { self.cycleStarted = NSProcessInfo.processInfo.systemUptime; [NSApp activateIgnoringOtherApps:YES]; [self.updater checkForUpdates]; }
}
- (BOOL)updater:(SPUUpdater *)updater willInstallUpdateOnQuit:(SUAppcastItem *)item immediateInstallationBlock:(void (^)(void))handler {
    (void)updater; (void)item;
    if (!self.automatic) return NO;
    self.installWhenIdle = handler;
    fputc('R', stdout); fflush(stdout);
    return YES;
}
- (NSString *)feedURLStringForUpdater:(SPUUpdater *)updater {
    (void)updater;
#ifdef NEARCLIP_UPDATE_TESTING
    // Used only in a separately signed local test fixture, never distribution.
    NSString *test = self.host.infoDictionary[@"NearClipTestFeedURL"];
    if ([test hasPrefix:@"http://127.0.0.1:"]) return test;
#endif
    return Feed;
}
- (BOOL)updater:(SPUUpdater *)updater shouldProceedWithUpdate:(SUAppcastItem *)item updateCheck:(SPUUpdateCheck)check error:(NSError **)error {
    (void)updater; (void)check;
    NSURL *url = item.fileURL;
    NSString *lowerAbs = url.absoluteString.lowercaseString;
    BOOL hasTraversal = [url.pathComponents containsObject:@".."] ||
        [lowerAbs containsString:@"%2e%2e"] || [lowerAbs containsString:@"%2f.."] || [lowerAbs containsString:@"..%2f"];
    BOOL trusted = !hasTraversal && [url.scheme isEqualToString:@"https"] && [url.host isEqualToString:@"github.com"] &&
        [url.path hasPrefix:@"/iyk2h/nearclip-releases/releases/download/"] && !url.user && !url.password && !url.port && !url.query && !url.fragment;
#ifdef NEARCLIP_UPDATE_TESTING
    trusted = trusted || ([url.scheme isEqualToString:@"http"] && [url.host isEqualToString:@"127.0.0.1"]);
#endif
    if (!trusted && error) *error = [NSError errorWithDomain:@"dev.nearclip.updater" code:1 userInfo:@{NSLocalizedDescriptionKey:NSLocalizedString(@"Choose an update from the official release feed.", nil)}];
    return trusted;
}
- (void)updater:(SPUUpdater *)updater didFindValidUpdate:(SUAppcastItem *)item { (void)updater; (void)item; self.found = YES; }
- (void)logPhase:(NSString *)phase {
    os_log_info(updaterLog(), "nearclip_update_phase phase=%{public}@ elapsed_ms=%ld", phase,
        (long)((NSProcessInfo.processInfo.systemUptime - self.cycleStarted) * 1000));
}
- (void)updater:(SPUUpdater *)updater didDownloadUpdate:(SUAppcastItem *)item { (void)updater; (void)item; [self logPhase:@"downloaded"]; }
- (void)updater:(SPUUpdater *)updater willExtractUpdate:(SUAppcastItem *)item { (void)updater; (void)item; [self logPhase:@"extracting"]; }
- (void)updater:(SPUUpdater *)updater didExtractUpdate:(SUAppcastItem *)item { (void)updater; (void)item; [self logPhase:@"extracted"]; }
- (void)updater:(SPUUpdater *)updater willInstallUpdate:(SUAppcastItem *)item { (void)updater; (void)item; [self logPhase:@"installing"]; }
- (void)updater:(SPUUpdater *)updater didAbortWithError:(NSError *)error {
    (void)updater;
    // Fixed event + domain/code only: no downloaded paths, keys, or user content.
    os_log_error(updaterLog(), "nearclip_update_failed domain=%{public}@ code=%ld retryable=%d", error.domain, (long)error.code, retryableUpdateError(error));
}
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)check error:(NSError *)error {
    (void)updater; (void)check;
    if (self.probe) {
        if (self.found && !error) { printf("PASS: authenticated update available.\n"); exit(0); }
        if (error && error.code != SUNoUpdateError) { fprintf(stderr, "FAIL: update feed rejected (%ld).\n", (long)error.code); exit(2); }
        printf("PASS: no newer eligible update.\n"); exit(1);
    }
    if (self.automatic) {
        BOOL noUpdate = [error.domain isEqualToString:SUSparkleErrorDomain] && error.code == SUNoUpdateError;
        exit(noUpdate || (!error && (self.committed || !self.found)) ? 0 : 3);
    }
    if (self.retryRequested) {
        self.retryRequested = NO; self.found = NO;
        // The previous Sparkle cycle must finish before a new one can start.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.updater.canCheckForUpdates) { self.cycleStarted = NSProcessInfo.processInfo.systemUptime; [self.updater checkForUpdates]; }
            else [NSApp terminate:nil];
        });
        return;
    }
    [NSApp terminate:nil];
}
@end
int main(void) {
    @autoreleasepool { NSApplication *app = NSApplication.sharedApplication; UpdaterDelegate *delegate = [UpdaterDelegate new]; app.delegate = delegate; [app run]; }
    return 0;
}

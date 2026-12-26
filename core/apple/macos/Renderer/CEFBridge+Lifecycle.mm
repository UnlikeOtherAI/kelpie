#import "CEFBridgeSupport.h"
#import <objc/runtime.h>
#include <atomic>
#include <libproc.h>

namespace {
template <typename Owner>
void AddReference(cef_base_ref_counted_t* base) {
    reinterpret_cast<Owner*>(base)->references.fetch_add(1);
}
template <typename Owner>
int ReleaseReference(cef_base_ref_counted_t* base) {
    reinterpret_cast<Owner*>(base)->references.fetch_sub(1);
    // The process owns one permanent reference; CEF borrows balanced refs.
    return 0;
}
template <typename Owner>
int HasOneReference(cef_base_ref_counted_t* base) {
    return reinterpret_cast<Owner*>(base)->references.load() == 1;
}
template <typename Owner>
int HasReference(cef_base_ref_counted_t* base) {
    return reinterpret_cast<Owner*>(base)->references.load() > 0;
}
template <typename Owner>
void ConfigureReferences(Owner& owner) {
    auto& base = owner.api.base;
    base.size = sizeof(owner.api);
    base.add_ref = AddReference<Owner>;
    base.release = ReleaseReference<Owner>;
    base.has_one_ref = HasOneReference<Owner>;
    base.has_at_least_one_ref = HasReference<Owner>;
}
struct PumpApplication { cef_app_t api{}; std::atomic<int> references{1}; };
struct PumpHandler { cef_browser_process_handler_t api{}; std::atomic<int> references{1}; };
PumpApplication application;
PumpHandler handler;
static void (^gPumpWorkScheduler)(int64_t) = nil;
static id gPumpWorkLock = nil;

void AppendSwitch(cef_command_line_t* commandLine, NSString* name) {
    cef_string_t option = CEFBridgeStringCreate(name);
    commandLine->append_switch(commandLine, &option);
    CEFBridgeStringClear(&option);
}

void AppendSwitchWithValue(cef_command_line_t* commandLine, NSString* name, NSString* value) {
    cef_string_t option = CEFBridgeStringCreate(name);
    cef_string_t val = CEFBridgeStringCreate(value);
    commandLine->append_switch_with_value(commandLine, &option, &val);
    CEFBridgeStringClear(&val);
    CEFBridgeStringClear(&option);
}

void ConfigureBrowserCommandLine(cef_app_t*, const cef_string_t* processType, cef_command_line_t* commandLine) {
    if (commandLine == nullptr) { return; }

    if (processType == nullptr || processType->length == 0) {
        // CEF #4373: an embedded Alloy tab has no BrowserWindowInterface for
        // Chromium's FedCM account chooser. Also disable memory-heavy Chromium
        // background/caching features that Kelpie does not use.
        cef_string_t option = CEFBridgeStringCreate(@"disable-features");
        NSString *existing = CEFBridgeStringFromUserFree(commandLine->get_switch_value(commandLine, &option));
        NSString *extra = @"FedCm,BackForwardCache,SpareRendererForSitePerProcess,Translate,"
                          @"OptimizationHints,MediaRouter,DialMediaRouteProvider,InterestFeedContentSuggestions,"
                          @"AutofillServerCommunication,SafeBrowsingEnhancedProtection,ClientSideDetection,"
                          @"OptimizationTargetPrediction,PreloadMediaEngagementData,NetworkPrediction,"
                          @"Prerender2,HeavyAdMitigation";
        cef_string_t features = CEFBridgeStringCreate(
            existing.length > 0 ? [NSString stringWithFormat:@"%@,%@", existing, extra] : extra);
        commandLine->append_switch_with_value(commandLine, &option, &features);
        CEFBridgeStringClear(&features);
        CEFBridgeStringClear(&option);

        AppendSwitchWithValue(commandLine, @"renderer-process-limit", @"4");
        AppendSwitchWithValue(commandLine, @"num-raster-threads", @"2");
        AppendSwitchWithValue(commandLine, @"disk-cache-size", @"33554432");
        AppendSwitchWithValue(commandLine, @"media-cache-size", @"16777216");
        AppendSwitchWithValue(commandLine, @"js-flags", @"--optimize-for-size");
        AppendSwitch(commandLine, @"disable-component-extensions-with-background-pages");
        AppendSwitch(commandLine, @"disable-background-networking");
        AppendSwitch(commandLine, @"disable-component-update");
        AppendSwitch(commandLine, @"disable-domain-reliability");
        AppendSwitch(commandLine, @"disable-default-apps");
        AppendSwitch(commandLine, @"disable-extensions");
        AppendSwitch(commandLine, @"disable-client-side-phishing-detection");
        AppendSwitch(commandLine, @"disable-hang-monitor");
        AppendSwitch(commandLine, @"no-first-run");
        AppendSwitch(commandLine, @"disable-sync");
        AppendSwitch(commandLine, @"disable-breakpad");
        AppendSwitch(commandLine, @"disable-spell-checking");
        AppendSwitch(commandLine, @"disable-speech-api");
        AppendSwitch(commandLine, @"disable-print-preview");
    }
    commandLine->base.release(&commandLine->base);
}

cef_app_t* MessagePumpApplication() {
    static const bool configured = [] {
        gPumpWorkLock = [NSObject new];
        ConfigureReferences(application);
        ConfigureReferences(handler);
        application.api.on_before_command_line_processing = ConfigureBrowserCommandLine;
        application.api.get_browser_process_handler = [](cef_app_t*) {
            AddReference<PumpHandler>(&handler.api.base);
            return &handler.api;
        };
        handler.api.on_schedule_message_pump_work = [](cef_browser_process_handler_t*, int64_t delayMs) {
            void (^scheduler)(int64_t) = nil;
            @synchronized (gPumpWorkLock) {
                scheduler = gPumpWorkScheduler;
            }
            if (scheduler != nil) {
                scheduler(delayMs);
            }
        };
        return true;
    }();
    (void)configured;
    return &application.api;
}
}

static BOOL gCEFInitialized = NO;

BOOL CEFBridgeIsCEFInitialized(void) {
    return gCEFInitialized;
}

static BOOL ProfileLockedByRunningApp(NSString *root) {
    NSString *lock = [root stringByAppendingPathComponent:@"SingletonLock"];
    NSString *owner = [[NSFileManager defaultManager] destinationOfSymbolicLinkAtPath:lock error:nil];
    if (owner == nil) { return NO; }
    int pid = [owner componentsSeparatedByString:@"-"].lastObject.intValue;
    if (pid <= 0) { return NO; }
    char holder[PROC_PIDPATHINFO_MAXSIZE] = {}, own[PROC_PIDPATHINFO_MAXSIZE] = {};
    if (proc_pidpath(pid, holder, sizeof(holder)) <= 0 || proc_pidpath(getpid(), own, sizeof(own)) <= 0) { return NO; }
    return strcmp(holder, own) == 0;
}

void CEFBridgeAdoptTemporaryProfile(NSString *temporary, NSString *root) {
    NSFileManager *files = [NSFileManager defaultManager];
    if ([files fileExistsAtPath:root] || ![files fileExistsAtPath:temporary] || ProfileLockedByRunningApp(temporary)) { return; }
    CEFBridgeRemoveAbandonedProfileLock(temporary);
    [files createDirectoryAtPath:root.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *error = nil;
    if (![files moveItemAtPath:temporary toPath:root error:&error]) {
        NSLog(@"[CEF] Could not move the Chromium profile out of the temporary folder: %@", error);
        return;
    }
    [files setAttributes:@{NSFilePosixPermissions: @0700} ofItemAtPath:root error:nil];
}

NSString *_Nullable CEFBridgeCacheRootPath(void) {
    static NSString *root = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *identifier = [NSBundle mainBundle].bundleIdentifier ?: @"kelpie-host";
        NSString *support = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory
                                                                   inDomains:NSUserDomainMask].firstObject.path
            ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
        root = [[support stringByAppendingPathComponent:identifier] stringByAppendingPathComponent:@"kelpie-cef-cache"];
        if ([identifier isEqualToString:@"com.kelpie.browser.macos"]) {
            CEFBridgeAdoptTemporaryProfile([NSTemporaryDirectory() stringByAppendingPathComponent:@"kelpie-cef-cache"], root);
        }
    });
    return root;
}

void CEFBridgeRemoveAbandonedProfileLock(NSString *root) {
    NSFileManager *files = [NSFileManager defaultManager];
    NSString *lock = [root stringByAppendingPathComponent:@"SingletonLock"];
    if ([files destinationOfSymbolicLinkAtPath:lock error:nil] == nil || ProfileLockedByRunningApp(root)) { return; }
    for (NSString *name in @[@"SingletonLock", @"SingletonCookie", @"SingletonSocket"]) {
        [files removeItemAtPath:[root stringByAppendingPathComponent:name] error:nil];
    }
}

static const void *kCEFHandlingSendEventKey = &kCEFHandlingSendEventKey;

@protocol CrAppProtocol
- (BOOL)isHandlingSendEvent;
@end

@protocol CrAppControlProtocol <CrAppProtocol>
- (void)setHandlingSendEvent:(BOOL)handlingSendEvent;
@end

@protocol CefAppProtocol <CrAppControlProtocol>
@end

@interface NSApplication (KelpieCEFAppProtocol) <CefAppProtocol>
@end

@implementation NSApplication (KelpieCEFAppProtocol)

- (BOOL)isHandlingSendEvent {
    return [objc_getAssociatedObject(self, kCEFHandlingSendEventKey) boolValue];
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
    objc_setAssociatedObject(
        self,
        kCEFHandlingSendEventKey,
        @(handlingSendEvent),
        OBJC_ASSOCIATION_RETAIN_NONATOMIC
    );
}

@end

@implementation CEFBridge (Lifecycle)

+ (BOOL)initializeCEFWithUserAgent:(NSString *)userAgent {
    if (gCEFInitialized) {
        return YES;
    }

    const char *apiHash = cef_api_hash(CEF_API_VERSION, 0);
    NSLog(@"[CEF] Configured API version=%d hash=%s", cef_api_version(), apiHash != nullptr ? apiHash : "");

    NSString *helperExecutable = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"Kelpie Helper.app/Contents/MacOS/Kelpie Helper"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:helperExecutable]) {
        NSLog(@"[CEF] FATAL: Kelpie Helper.app not found at expected path: %@", helperExecutable);
        return NO;
    }

    cef_main_args_t mainArgs = CEFBridgeMainArgs();
    int exitCode = cef_execute_process(&mainArgs, nullptr, nullptr);
    if (exitCode >= 0) {
        return NO;
    }

    cef_settings_t settings = {};
    settings.size = sizeof(settings);
    settings.no_sandbox = 1;
    settings.multi_threaded_message_loop = 0;
    // SwiftUI owns an already-running NSApplication loop. Use the independent
    // CEF external pump instead of Apple observers that missed loop entry.
    settings.external_message_pump = 1;
    if (userAgent.length > 0) {
        settings.user_agent = CEFBridgeStringCreate(userAgent);
    }

    cef_string_t subprocessPath = CEFBridgeStringCreate(helperExecutable);
    settings.browser_subprocess_path = subprocessPath;

    NSString *frameworkPath = [[NSBundle mainBundle].privateFrameworksPath stringByAppendingPathComponent:@"Chromium Embedded Framework.framework"];
    cef_string_t frameworkPathCEF = CEFBridgeStringCreate(frameworkPath);
    settings.framework_dir_path = frameworkPathCEF;

    NSString *bundlePath = [NSBundle mainBundle].bundlePath;
    cef_string_t bundlePathCEF = CEFBridgeStringCreate(bundlePath);
    settings.main_bundle_path = bundlePathCEF;

    NSString *cachePath = CEFBridgeCacheRootPath();
    NSFileManager *files = [NSFileManager defaultManager];
    [files createDirectoryAtPath:cachePath withIntermediateDirectories:YES
                      attributes:@{NSFilePosixPermissions: @0700} error:nil];
    [files setAttributes:@{NSFilePosixPermissions: @0700} ofItemAtPath:cachePath error:nil];
    CEFBridgeRemoveAbandonedProfileLock(cachePath);
    CEFBridgePurgePartitionTrash(cachePath);
    cef_string_t rootCachePathCEF = CEFBridgeStringCreate(cachePath);
    cef_string_t cachePathCEF = CEFBridgeStringCreate(cachePath);
    settings.root_cache_path = rootCachePathCEF;
    settings.cache_path = cachePathCEF;

    const int ok = cef_initialize(&mainArgs, &settings, MessagePumpApplication(), nullptr);
    CEFBridgeStringClear(&settings.browser_subprocess_path);
    CEFBridgeStringClear(&settings.framework_dir_path);
    CEFBridgeStringClear(&settings.main_bundle_path);
    CEFBridgeStringClear(&settings.root_cache_path);
    CEFBridgeStringClear(&settings.cache_path);
    CEFBridgeStringClear(&settings.user_agent);
    gCEFInitialized = ok != 0;
    return gCEFInitialized;
}

+ (void)shutdownCEF {
    if (!gCEFInitialized) {
        return;
    }
    cef_shutdown();
    gCEFInitialized = NO;
}

+ (void)doMessageLoopWork {
    if (gCEFInitialized) {
        cef_do_message_loop_work();
    }
}

+ (void)setMessagePumpWorkScheduler:(nullable void (^)(int64_t delayMs))scheduler {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (gPumpWorkLock == nil) gPumpWorkLock = [NSObject new];
    });
    @synchronized (gPumpWorkLock) {
        gPumpWorkScheduler = [scheduler copy];
    }
}

@end

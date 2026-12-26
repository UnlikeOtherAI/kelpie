#import "CEFBridge+Partitions.h"
#import "CEFBridgeSupport.h"

#include "include/capi/cef_request_context_handler_capi.h"

#include <atomic>
#include <mutex>
#include <string.h>

static NSString *const kCEFPartitionPrefix = @"partition-";
static NSString *const kCEFPartitionTrashName = @".kelpie-partition-trash";
static const NSTimeInterval kPartitionInitTimeout = 10.0;

// Short pump boost while waiting for CEF's on_request_context_initialized callback.
static NSInteger sPendingPartitionInits = 0;
static NSTimer *sPartitionPump = nil;

static void BeginPartitionPumpBoost(void) {
    if (sPendingPartitionInits++ > 0) { return; }
    sPartitionPump = [NSTimer scheduledTimerWithTimeInterval:0.004 repeats:YES block:^(NSTimer *) {
        [CEFBridge doMessageLoopWork];
    }];
}

static void EndPartitionPumpBoost(void) {
    if (--sPendingPartitionInits > 0) { return; }
    [sPartitionPump invalidate];
    sPartitionPump = nil;
}

@interface CEFPartitionEntry : NSObject
@property (nonatomic, copy) NSString *partitionId;
@property (nonatomic) BOOL persistent;
@property (nonatomic) BOOL ready;
@property (nonatomic) cef_request_context_t *context;
@property (nonatomic, strong) NSMutableArray<void (^)(BOOL, BOOL)> *waiters;
@end

@implementation CEFPartitionEntry

- (instancetype)initWithPartitionId:(NSString *)partitionId persistent:(BOOL)persistent {
    if ((self = [super init])) {
        _partitionId = [partitionId copy];
        _persistent = persistent;
        _waiters = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    if (_context != nullptr) {
        _context->base.base.release(&_context->base.base);
        _context = nullptr;
    }
}

- (void)finishWaitersWithReady:(BOOL)ready {
    NSArray<void (^)(BOOL, BOOL)> *callbacks = [self.waiters copy];
    [self.waiters removeAllObjects];
    BOOL persistent = self.persistent;
    for (void (^cb)(BOOL, BOOL) in callbacks) {
        EndPartitionPumpBoost();
        cb(ready, persistent);
    }
}

@end

static NSMutableDictionary<NSString *, CEFPartitionEntry *> *sCEFPartitions = nil;

static NSMutableDictionary<NSString *, CEFPartitionEntry *> *PartitionMapStore(void) {
    if (sCEFPartitions == nil) {
        sCEFPartitions = [NSMutableDictionary dictionary];
    }
    return sCEFPartitions;
}

namespace {

struct PartitionContextHandler {
    cef_request_context_handler_t api;
    std::atomic<int> references;
    __weak CEFPartitionEntry *entry;  // The entry already owns this context.
};

PartitionContextHandler *HandlerFromBase(cef_base_ref_counted_t *base) {
    return reinterpret_cast<PartitionContextHandler *>(base);
}

void HandlerAddRef(cef_base_ref_counted_t *base) {
    HandlerFromBase(base)->references.fetch_add(1, std::memory_order_relaxed);
}

int HandlerRelease(cef_base_ref_counted_t *base) {
    PartitionContextHandler *handler = HandlerFromBase(base);
    if (handler->references.fetch_sub(1, std::memory_order_acq_rel) != 1) { return 0; }
    delete handler;
    return 1;
}

int HandlerHasOneRef(cef_base_ref_counted_t *base) {
    return HandlerFromBase(base)->references.load(std::memory_order_acquire) == 1 ? 1 : 0;
}

int HandlerHasAtLeastOneRef(cef_base_ref_counted_t *base) {
    return HandlerFromBase(base)->references.load(std::memory_order_acquire) >= 1 ? 1 : 0;
}

void OnRequestContextInitialized(cef_request_context_handler_t *self, cef_request_context_t *context) {
    PartitionContextHandler *handler = reinterpret_cast<PartitionContextHandler *>(self);
    CEFPartitionEntry *entry = handler->entry;
    if (context != nullptr) {
        context->base.base.release(&context->base.base);
    }
    if (entry == nil) { return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        entry.ready = YES;
        [entry finishWaitersWithReady:YES];
    });
}

PartitionContextHandler *CreatePartitionContextHandler(CEFPartitionEntry *entry) {
    PartitionContextHandler *handler = new PartitionContextHandler();
    memset(&handler->api, 0, sizeof(handler->api));
    handler->api.base.size = sizeof(handler->api);
    handler->api.base.add_ref = HandlerAddRef;
    handler->api.base.release = HandlerRelease;
    handler->api.base.has_one_ref = HandlerHasOneRef;
    handler->api.base.has_at_least_one_ref = HandlerHasAtLeastOneRef;
    handler->api.on_request_context_initialized = OnRequestContextInitialized;
    handler->references.store(1, std::memory_order_relaxed);
    handler->entry = entry;
    return handler;
}

NSString *_Nullable DirectoryForPartition(NSString *partitionId) {
    NSString *root = CEFBridgeCacheRootPath();
    if (root.length == 0 || partitionId.length == 0) { return nil; }
    return [root stringByAppendingPathComponent:[kCEFPartitionPrefix stringByAppendingString:partitionId]];
}

}  // namespace

void CEFBridgePurgePartitionTrash(NSString *cacheRoot) {
    if (cacheRoot.length == 0) { return; }
    NSString *trash = [cacheRoot stringByAppendingPathComponent:kCEFPartitionTrashName];
    [[NSFileManager defaultManager] removeItemAtPath:trash error:nil];
}

cef_request_context_t *_Nullable CEFBridgeCopyPartitionRequestContext(NSString *_Nullable partitionId) {
    if (partitionId.length == 0) { return nullptr; }
    NSMutableDictionary<NSString *, CEFPartitionEntry *> *store = PartitionMapStore();
    CEFPartitionEntry *entry = store[partitionId];
    if (entry == nil && CEFBridgeIsCEFInitialized()) {
        // Fallback for synchronous session restore before preparePartition completes.
        NSString *cacheDir = DirectoryForPartition(partitionId);
        if (cacheDir.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:cacheDir]) {
            entry = [[CEFPartitionEntry alloc] initWithPartitionId:partitionId persistent:YES];
            cef_request_context_settings_t settings = {};
            settings.size = sizeof(settings);
            settings.cache_path = CEFBridgeStringCreate(cacheDir);
            PartitionContextHandler *handler = CreatePartitionContextHandler(entry);
            cef_request_context_t *context = cef_request_context_create_context(&settings, &handler->api);
            CEFBridgeStringClear(&settings.cache_path);
            if (context != nullptr) {
                entry.context = context;
                store[partitionId] = entry;
            } else {
                entry = nil;
            }
        }
    }
    if (entry == nil || entry.context == nullptr) { return nullptr; }
    entry.context->base.base.add_ref(&entry.context->base.base);
    return entry.context;
}

cef_cookie_manager_t *_Nullable CEFBridgeCopyPartitionCookieManager(NSString *_Nullable partitionId) {
    if (partitionId.length == 0) {
        return CEFBridgeIsCEFInitialized() ? cef_cookie_manager_get_global_manager(nullptr) : nullptr;
    }
    cef_request_context_t *context = CEFBridgeCopyPartitionRequestContext(partitionId);
    if (context == nullptr) { return nullptr; }
    cef_cookie_manager_t *manager = context->get_cookie_manager != nullptr
        ? context->get_cookie_manager(context, nullptr)
        : nullptr;
    context->base.base.release(&context->base.base);
    return manager;
}

@implementation CEFBridge (Partitions)

+ (void)preparePartition:(NSString *)partitionId
              persistent:(BOOL)persistent
              completion:(void (^)(BOOL ready, BOOL actualPersistent))completion {
    if (!CEFBridgeIsCEFInitialized() || partitionId.length == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, persistent); });
        return;
    }

    NSMutableDictionary<NSString *, CEFPartitionEntry *> *store = PartitionMapStore();
    CEFPartitionEntry *existing = store[partitionId];
    if (existing != nil) {
        if (existing.ready) {
            BOOL actual = existing.persistent;
            dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, actual); });
            return;
        }
        BeginPartitionPumpBoost();
        [existing.waiters addObject:[completion copy]];
        return;
    }

    NSString *cacheDir = persistent ? DirectoryForPartition(partitionId) : nil;
    BOOL onDisk = cacheDir.length > 0;
    if (onDisk) {
        NSError *dirError = nil;
        if (![[NSFileManager defaultManager] createDirectoryAtPath:cacheDir
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:&dirError]) {
            NSLog(@"[CEFBridge] failed to create partition directory %@: %@", cacheDir, dirError);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, NO); });
            return;
        }
    }

    CEFPartitionEntry *entry = [[CEFPartitionEntry alloc] initWithPartitionId:partitionId persistent:onDisk];
    cef_request_context_settings_t settings = {};
    settings.size = sizeof(settings);
    if (onDisk) {
        settings.cache_path = CEFBridgeStringCreate(cacheDir);
    }

    PartitionContextHandler *handler = CreatePartitionContextHandler(entry);
    cef_request_context_t *context = cef_request_context_create_context(&settings, &handler->api);
    CEFBridgeStringClear(&settings.cache_path);
    if (context == nullptr) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, onDisk); });
        return;
    }

    entry.context = context;
    store[partitionId] = entry;

    if (entry.ready) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, onDisk); });
        return;
    }

    BeginPartitionPumpBoost();
    [entry.waiters addObject:[completion copy]];
    __weak CEFPartitionEntry *pending = entry;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPartitionInitTimeout * NSEC_PER_SEC)),
        dispatch_get_main_queue(),
        ^{
            CEFPartitionEntry *entry = pending;
            if (entry != nil && !entry.ready) {
                NSLog(@"[CEFBridge] partition context init timed out for %@", partitionId);
                [CEFBridge releasePartition:partitionId];
            }
        }
    );
}

+ (void)releasePartition:(NSString *)partitionId {
    if (partitionId.length == 0) { return; }
    NSMutableDictionary<NSString *, CEFPartitionEntry *> *store = PartitionMapStore();
    CEFPartitionEntry *entry = store[partitionId];
    if (entry != nil) {
        [entry finishWaitersWithReady:NO];
        [store removeObjectForKey:partitionId];
    }
}

+ (BOOL)removePartitionStorage:(NSString *)partitionId {
    NSString *directory = DirectoryForPartition(partitionId);
    if (directory.length == 0) { return YES; }
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:directory]) { return YES; }
    if ([fm removeItemAtPath:directory error:nil]) { return YES; }

    NSString *root = CEFBridgeCacheRootPath();
    if (root.length == 0) { return NO; }
    NSString *trash = [root stringByAppendingPathComponent:kCEFPartitionTrashName];
    if (![fm createDirectoryAtPath:trash withIntermediateDirectories:YES attributes:nil error:nil]) {
        return NO;
    }
    long long ms = (long long)([[NSDate date] timeIntervalSince1970] * 1000.0);
    NSString *grave = [trash stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@%@-%lld", kCEFPartitionPrefix, partitionId, ms]];
    return [fm moveItemAtPath:directory toPath:grave error:nil];
}

+ (nullable NSString *)storageDirectoryForPartition:(nullable NSString *)partitionId {
    return partitionId.length > 0 ? DirectoryForPartition(partitionId) : CEFBridgeCacheRootPath();
}

+ (NSArray<NSString *> *)diskPartitionIdentifiers {
    NSString *root = CEFBridgeCacheRootPath();
    if (root.length == 0) { return @[]; }
    NSArray<NSString *> *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:nil];
    if (items.count == 0) { return @[]; }
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    for (NSString *name in items) {
        if ([name hasPrefix:kCEFPartitionPrefix] && name.length > kCEFPartitionPrefix.length) {
            [ids addObject:[name substringFromIndex:kCEFPartitionPrefix.length]];
        }
    }
    [ids sortUsingSelector:@selector(compare:)];
    return ids;
}

@end

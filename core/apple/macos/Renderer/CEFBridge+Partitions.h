#import "CEFBridge.h"

NS_ASSUME_NONNULL_BEGIN

/// Per-partition `CefRequestContext` management implemented in `CEFBridge+Partitions.mm`.
///
/// Persistent partitions use `<cacheRoot>/partition-<id>` directly under CEF's
/// `root_cache_path` (matching Windows and Linux CEF). Non-persistent partitions
/// use an empty `cache_path` (CEF's in-memory context).
@interface CEFBridge (Partitions)

/// Ensures the CEF request context for `partitionId` exists and is initialized.
/// `actualPersistent` reports the persistence of the existing or newly created
/// context; `ready` is NO only if CEF is uninitialized or context creation failed.
+ (void)preparePartition:(NSString *)partitionId
              persistent:(BOOL)persistent
              completion:(void (^)(BOOL ready, BOOL actualPersistent))completion;

/// Releases the cached CEF request context for `partitionId` after its tabs close.
+ (void)releasePartition:(NSString *)partitionId;

/// Deletes `<cacheRoot>/partition-<id>` (moving it to `.kelpie-partition-trash` if
/// still locked). Returns YES when removed, moved to trash, or already absent.
+ (BOOL)removePartitionStorage:(NSString *)partitionId;

/// The folder that holds a partition's Chromium storage, or with nil the default store's.
/// It is not created here.
+ (nullable NSString *)storageDirectoryForPartition:(nullable NSString *)partitionId;

/// Lists partition IDs discovered on disk under `<cacheRoot>/partition-*`.
+ (NSArray<NSString *> *)diskPartitionIdentifiers;

@end

NS_ASSUME_NONNULL_END

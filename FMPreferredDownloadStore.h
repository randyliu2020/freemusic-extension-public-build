#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Read-only access to completed, manually downloaded recordings.
@interface FMPreferredDownloadStore : NSObject
+ (instancetype)sharedStore;
- (instancetype)initWithApplicationSupport:(NSURL *)support documents:(NSURL *)documents caches:(NSURL *)caches;
/// Cheap protocol predicate. A changed registry is a possible hit until it is read on the worker.
- (BOOL)hasRegisteredCandidateForTrack:(NSDictionary *)request;
/// Completes on main, including cancelled/stale selections (nil).
- (void)lookupTrack:(NSDictionary *)request forSelection:(NSUInteger)selection completion:(void (^)(NSURL * _Nullable url))completion;
- (void)lookupReplacementForNativeFile:(NSURL *)file forSelection:(NSUInteger)selection
                            completion:(void (^)(NSDictionary * _Nullable track, NSURL * _Nullable url))completion;
/// Synchronous inspection for command-line tests. Playback uses the asynchronous methods.
- (nullable NSURL *)lookupTrack:(NSDictionary *)request;
- (nullable NSURL *)lookupServer:(NSString *)server trackID:(NSString *)trackID;
/// Find the registered identity of a file selected directly by the native player.
- (nullable NSDictionary *)registeredTrackForNativeFile:(NSURL *)file;
/// Begin one new user selection. Internal playback retries use the same selection.
- (NSUInteger)beginPlaybackSelection;
- (NSUInteger)playbackSelection;
/// Retire a failed file revision for this selection. Stale callbacks are ignored.
- (void)rejectURL:(NSURL *)URL forSelection:(NSUInteger)selection;
@end
NS_ASSUME_NONNULL_END

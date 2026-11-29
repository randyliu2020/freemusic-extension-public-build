#import "FMPreferredDownloadStore.h"
#import "FMDownloadFiles.h"
#import "FMRecordingMatch.h"
#import <AVFoundation/AVFoundation.h>
#import <errno.h>
#import <math.h>
#import <stdio.h>

static NSArray *FMFileStamp(struct stat value) {
    return @[@(value.st_dev), @(value.st_ino), @(value.st_size), @(value.st_mtimespec.tv_sec), @(value.st_mtimespec.tv_nsec)];
}

static NSString *FMDirectoryPath(NSURL *directory) {
    NSString *path = directory.path.stringByStandardizingPath;
    return [path hasPrefix:@"/private/var/"] ? [path substringFromIndex:8] : path;
}

// Re-signing or an update can change the container UUID. Accept the old URL
// only as a track identity. Always reopen under the current container roots.
static BOOL FMFormerContainerDirectory(NSString *path, NSString *current) {
    NSArray *a = path.pathComponents, *b = current.pathComponents;
    if (a.count != b.count) return NO;
    BOOL different = NO;
    for (NSUInteger i=0; i<a.count; i++) {
        if ([a[i] isEqual:b[i]]) continue;
        if (different || i == 0 || i+1 >= a.count || ![b[i-1] isEqual:@"Application"] ||
            ![@[@"Library",@"Documents"] containsObject:b[i+1]] ||
            ![[NSUUID alloc] initWithUUIDString:a[i]] || ![[NSUUID alloc] initWithUUIDString:b[i]]) return NO;
        different = YES;
    }
    return different;
}

static BOOL FMAudioDurationFits(double seconds, id declaration) {
    if (!isfinite(seconds) || seconds <= 0) return NO;
    double expected = [declaration isKindOfClass:NSNumber.class] ? [declaration doubleValue] : 0;
    return !(isfinite(expected) && expected > 0 && seconds + MAX(2, MIN(5, expected * 0.015)) < expected);
}

// A compressed stream may not yield a full PCM read starting exactly 128
// frames before its estimated end. Ask the player's own media framework for
// decoded samples near both ends before excluding this registered file.
static BOOL FMAssetSample(AVAsset *asset, AVAssetTrack *track, double start, double length) {
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:nil];
    if (!reader) return NO;
    NSDictionary *pcm = @{AVFormatIDKey:@(kAudioFormatLinearPCM), AVLinearPCMBitDepthKey:@16,
                           AVLinearPCMIsFloatKey:@NO, AVLinearPCMIsNonInterleaved:@NO};
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:pcm];
    if (![reader canAddOutput:output]) return NO;
    [reader addOutput:output];
    reader.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(start, 60000), CMTimeMakeWithSeconds(length, 60000));
    if (![reader startReading]) return NO;
    CMSampleBufferRef buffer = [output copyNextSampleBuffer];
    BOOL decoded = buffer && CMSampleBufferGetNumSamples(buffer) > 0;
    if (buffer) CFRelease(buffer);
    [reader cancelReading];
    return decoded;
}

static BOOL FMReadPlayerAsset(NSURL *URL, id declaredSeconds) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:URL options:@{AVURLAssetReferenceRestrictionsKey:@(AVAssetReferenceRestrictionForbidAll)}];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!track || !asset.playable || asset.hasProtectedContent) return NO;
    double start = CMTimeGetSeconds(track.timeRange.start);
    double length = CMTimeGetSeconds(track.timeRange.duration);
    if (!isfinite(start) || start < 0 || !FMAudioDurationFits(length,declaredSeconds)) return NO;
    double window = MIN(0.35,length);
    return FMAssetSample(asset,track,start,window) &&
           (length <= window || FMAssetSample(asset,track,start + length - window,window));
}

// Require readable audio at both ends. A completed registry entry is necessary;
// when the original duration is known, reject substantially truncated audio.
static BOOL FMReadAudioEnds(NSURL *URL, id declaredSeconds) {
    AVAudioFile *file = [[AVAudioFile alloc] initForReading:URL error:nil];
    if (!file || file.length <= 0 || !isfinite(file.processingFormat.sampleRate) || file.processingFormat.sampleRate <= 0) return NO;
    double seconds = (double)file.length / file.processingFormat.sampleRate;
    if (!FMAudioDurationFits(seconds,declaredSeconds)) return NO;
    AVAudioFrameCount frames = (AVAudioFrameCount)MIN((AVAudioFramePosition)128, file.length);
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:file.processingFormat frameCapacity:frames];
    if (!buffer || ![file readIntoBuffer:buffer frameCount:frames error:nil] || buffer.frameLength != frames) return NO;
    file.framePosition = file.length - frames;
    return [file readIntoBuffer:buffer frameCount:frames error:nil] && buffer.frameLength == frames;
}

static const void *FMDownloadWorkerKey = &FMDownloadWorkerKey;
@interface FMPreferredDownloadStore ()
@property(atomic,strong) NSDictionary *registrySnapshot;
@end

@implementation FMPreferredDownloadStore {
    NSURL *_index, *_legacy, *_downloads, *_assets, *_legacyAudio, *_hints;
    NSURL *_lastIndex;
    NSArray *_indexStamp, *_registeredRows;
    NSDictionary *_byID, *_byAlias;
    NSCache *_matches, *_audioChecks, *_directoryNames;
    NSMutableDictionary<NSURL *,NSArray *> *_rejected;
    NSObject *_selectionLock;
    dispatch_queue_t _fileQueue;
    NSCache *_lastDeliveredStamps;
    NSUInteger _playbackSelection, _rejectionSelection;
}

+ (instancetype)sharedStore {
    static FMPreferredDownloadStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *files = NSFileManager.defaultManager;
        store = [[self alloc] initWithApplicationSupport:[files URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                                                documents:[files URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject
                                                   caches:[files URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject];
    });
    return store;
}

- (instancetype)initWithApplicationSupport:(NSURL *)support documents:(NSURL *)documents caches:(NSURL *)caches {
    if ((self = [super init])) {
        _index = [support URLByAppendingPathComponent:@"downloaded_tracks.json"];
        _legacy = [caches URLByAppendingPathComponent:@"downloaded_tracks.json"];
        _legacyAudio = [caches URLByAppendingPathComponent:@"MusicCache" isDirectory:YES];
        _downloads = [documents URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
        _assets = [support URLByAppendingPathComponent:@"DownloadAssets" isDirectory:YES];
        _hints = [caches URLByAppendingPathComponent:@"FreeMusicDownloadFormatHints" isDirectory:YES];
        _matches = [NSCache new]; _matches.countLimit = 512;
        _audioChecks = [NSCache new]; _audioChecks.countLimit = 512;
        _directoryNames = [NSCache new]; _directoryNames.countLimit = 8;
        _rejected = [NSMutableDictionary dictionary];
        _selectionLock = NSObject.new;
        _lastDeliveredStamps = NSCache.new; _lastDeliveredStamps.countLimit = 512;
        _fileQueue = dispatch_queue_create("FreeMusic.downloaded-recordings", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_fileQueue,FMDownloadWorkerKey,(__bridge void *)self,NULL);
    }
    return self;
}

- (void)refreshIndex {
    struct stat stamp;
    NSURL *index = _index;
    if (lstat(index.fileSystemRepresentation, &stamp) && errno == ENOENT) index = _legacy;
    NSArray *version = FMDARegular(index, &stamp) ? FMFileStamp(stamp) : @[];
    if ([_lastIndex isEqual:index] && [_indexStamp isEqual:version]) return;
    _lastIndex = index; _indexStamp = nil; _registeredRows = @[]; _byID = @{}; _byAlias = @{};
    [_matches removeAllObjects];
    NSArray *records = version.count ? FMDAReadIndex(index) : nil;
    // A protected or temporarily unreadable index must be tried again even
    // when the underlying inode and modification time have not changed.
    if (version.count && (!records || !FMDARegular(index, &stamp) || ![version isEqual:FMFileStamp(stamp)])) return;
    _indexStamp = version;
    NSMutableDictionary *rows = [NSMutableDictionary dictionary];
    NSMutableDictionary *aliases = [NSMutableDictionary dictionary];
    NSMutableArray *allRows = [NSMutableArray array];
    for (id row in records) {
        if (![row isKindOfClass:NSDictionary.class]) continue;
        NSString *server = FMDASource(row[@"server"]), *identifier = FMDownloadLookupID(server, row[@"id"]);
        if (!server || !identifier) continue;
        NSArray *key = @[server, identifier];
        NSMutableArray *group = rows[key];
        if (!group) rows[key] = group = [NSMutableArray array];
        [group addObject:row]; [allRows addObject:row];
        NSString *alias = FMDownloadLookupID(server,FMDownloadRowAlias(row,server));
        if (alias && ![alias isEqual:identifier]) {
            NSArray *aliasKey = @[server,alias];
            NSMutableArray *groupForAlias = aliases[aliasKey];
            if (!groupForAlias) aliases[aliasKey] = groupForAlias = [NSMutableArray array];
            [groupForAlias addObject:row];
        }
    }
    _registeredRows = allRows.copy;
    _byID = rows.copy;
    _byAlias = aliases.copy;
    self.registrySnapshot = @{@"index":index, @"version":version, @"ids":_byID, @"aliases":_byAlias, @"any":@(_registeredRows.count != 0)};
}

// A case-insensitive volume can open an opaque QQ MID using a different
// spelling. Check the actual directory entry, and let the caller try the
// explicitly allowed alternate spellings of a 32-digit Kugou hash.
- (NSDictionary *)directoryEntries:(NSURL *)directory {
    struct stat stamp;
    if (lstat(directory.fileSystemRepresentation,&stamp) || !S_ISDIR(stamp.st_mode)) return nil;
    NSArray *key = @[directory, FMFileStamp(stamp), @(stamp.st_ctimespec.tv_sec), @(stamp.st_ctimespec.tv_nsec)];
    NSDictionary *cached = [_directoryNames objectForKey:key];
    if (cached) return cached;
    NSArray *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:directory.path error:nil];
    if (!entries) return nil;
    NSMutableDictionary *variants = [NSMutableDictionary dictionary];
    for (NSString *name in entries) {
        NSString *ext = name.pathExtension.lowercaseString;
        if (![ext isEqual:@"media"] && ([name.pathExtension isEqual:ext] || ![FMDAExtensions() containsObject:ext])) continue;
        NSString *base = name.stringByDeletingPathExtension;
        NSMutableArray *group = variants[base];
        if (!group) variants[base] = group = [NSMutableArray array];
        [group addObject:name];
    }
    for (NSMutableArray *group in variants.allValues) [group sortUsingSelector:@selector(compare:)];
    cached = @{@"names":[NSSet setWithArray:entries], @"variants":variants};
    [_directoryNames setObject:cached forKey:key];
    return cached;
}

- (NSURL *)sourceForHint:(NSURL *)hint {
    NSURL *dir = hint.URLByDeletingLastPathComponent;
    if (![FMDirectoryPath(dir.URLByDeletingLastPathComponent) isEqual:FMDirectoryPath(_hints)]) return nil;
    NSUInteger root = [@[@"0",@"1",@"2"] indexOfObject:dir.lastPathComponent];
    if (root == NSNotFound || ![FMDAExtensions() containsObject:hint.pathExtension]) return nil;
    struct stat s;
    if (lstat(hint.fileSystemRepresentation,&s) || !S_ISLNK(s.st_mode)) return nil;
    NSURL *sourceDir = @[_downloads,_assets,_legacyAudio][root];
    return [sourceDir URLByAppendingPathComponent:hint.lastPathComponent.stringByDeletingPathExtension];
}

// A symbolic alias supplies AVURLAsset with its container hint without consuming
// another copy of the download. Removing the user's file also breaks the alias.
- (NSURL *)hintForFile:(NSURL *)file extension:(NSString *)extension {
    NSArray *roots = @[_downloads,_assets,_legacyAudio];
    NSUInteger root = [roots indexOfObject:file.URLByDeletingLastPathComponent];
    if (root == NSNotFound) return nil;
    NSURL *dir = [_hints URLByAppendingPathComponent:@(root).stringValue isDirectory:YES];
    NSFileManager *files = NSFileManager.defaultManager;
    if (![files createDirectoryAtURL:_hints withIntermediateDirectories:YES attributes:nil error:nil] || !FMDADirectory(_hints) ||
        ![files createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil] || !FMDADirectory(dir)) return nil;
    NSURL *hint = [dir URLByAppendingPathComponent:[file.lastPathComponent stringByAppendingPathExtension:extension]];
    NSString *dest = [files destinationOfSymbolicLinkAtPath:hint.path error:nil];
    if ([dest isEqual:file.path]) return hint;
    if (!dest) return symlink(file.fileSystemRepresentation,hint.fileSystemRepresentation) == 0 ? hint : nil;
    // An app update can move the sandbox. Replace only an alias in our cache.
    NSURL *temp = [dir URLByAppendingPathComponent:NSUUID.UUID.UUIDString];
    if (symlink(file.fileSystemRepresentation,temp.fileSystemRepresentation)) return nil;
    if (rename(temp.fileSystemRepresentation,hint.fileSystemRepresentation) == 0) return hint;
    unlink(temp.fileSystemRepresentation);
    return nil;
}

- (NSURL *)playableFile:(NSURL *)file duration:(id)duration {
    struct stat stamp;
    if (!FMDARegular(file,&stamp) || ![[self directoryEntries:file.URLByDeletingLastPathComponent][@"names"] containsObject:file.lastPathComponent]) return nil;
    NSArray *version = FMFileStamp(stamp);
    NSArray *formatKey = @[@"format",file,version];
    id format = [_audioChecks objectForKey:formatKey];
    if (!format) {
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
        NSData *prefix = [handle readDataUpToLength:64 error:nil];
        [handle closeAndReturnError:nil];
        if (!prefix.length) return nil;
        format = FMDAAudioExtension(prefix) ?: NSNull.null;
        [_audioChecks setObject:format forKey:formatKey];
    }
    NSString *ext = file.pathExtension.lowercaseString;
    BOOL opaque = [ext isEqual:@"media"];
    if (opaque && format == NSNull.null) return nil;
    BOOL mismatch = format != NSNull.null && ![format isEqual:ext] &&
        !([format isEqual:@"m4a"] && [ext isEqual:@"mp4"]) &&
        !([format isEqual:@"aiff"] && [@[@"aif",@"aifc"] containsObject:ext]);
    NSURL *candidate = mismatch ? [self hintForFile:file extension:format] : file;
    if (candidate && [_rejected[candidate] isEqual:version]) return nil;
    // An ID3 tag can precede several codecs. If the guessed suffix fails to
    // decode, preserve a valid registered file whose original suffix is usable.
    NSMutableArray *options = [NSMutableArray array];
    if (candidate) [options addObject:candidate];
    if (mismatch && !opaque) [options addObject:file];
    for (NSURL *option in options) {
        if ([_rejected[option] isEqual:version]) continue;
        NSArray *key = @[@"playable",file,version,duration ?: NSNull.null,option];
        if ([_audioChecks objectForKey:key]) { [_lastDeliveredStamps setObject:version forKey:option]; return option; }
        BOOL playable = NO;
        @try { playable = (!mismatch && FMReadAudioEnds(option,duration)) || FMReadPlayerAsset(option,duration); }
        @catch (__unused NSException *exception) { playable = NO; }
        if (!FMDARegular(file,&stamp) || ![version isEqual:FMFileStamp(stamp)]) return nil;
        if (playable) { [_audioChecks setObject:@YES forKey:key]; [_lastDeliveredStamps setObject:version forKey:option]; return option; }
    }
    return nil;
}

- (NSURL *)fileForRow:(NSDictionary *)row request:(NSDictionary *)request {
    NSString *server = row[@"server"], *identifier = FMDAIdentifier(row[@"id"]);
    NSString *platform = FMDASource(server);
    if (!platform || !identifier) return nil;
    id duration = row[@"duration"];
    if (![duration isKindOfClass:NSNumber.class] && [platform isEqual:FMDASource(request[@"server"])])
        duration = request[@"duration"];
    // New native downloads use qq_<MID> for the LX tx provider. Registered
    // imports and older versions can spell the provider differently.
    NSString *native = [platform isEqual:@"tx"] ? @"qq" : ([platform isEqual:@"qishui"] ? @"qs" : platform);
    NSMutableOrderedSet *servers = [NSMutableOrderedSet orderedSetWithArray:@[server,native,platform]];
    NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSetWithObject:identifier];
    NSString *alias = FMDownloadRowAlias(row,platform);
    if (alias) {
        NSArray *aliasKey = @[platform,FMDownloadLookupID(platform,alias)];
        if (!_byID[aliasKey] && [_byAlias[aliasKey] count] == 1) [ids addObject:alias];
    }
    for (NSString *value in ids.array.copy) if (FMDownloadHash(platform,value)) {
        [ids addObject:value.uppercaseString]; [ids addObject:value.lowercaseString];
    }
    NSMutableArray *bases = [NSMutableArray array];
    for (NSString *source in servers) for (NSString *trackID in ids)
        [bases addObject:[NSString stringWithFormat:@"%@_%@",source,trackID]];
    // The original player first tries the ready-to-play sidecar under
    // Application Support. A replacement native download retires its old CAF.
    if (FMDADirectory(_assets)) for (NSString *base in bases) {
        NSURL *decoded = [_assets URLByAppendingPathComponent:[base stringByAppendingString:@"_playback.caf"]];
        NSURL *playable = [self playableFile:decoded duration:duration];
        if (playable) return playable;
    }
    // Old manually registered media can still be in Library/Caches/MusicCache.
    // Reach it only from a matching downloaded_tracks.json record.
    for (NSURL *root in @[_downloads, _assets, _legacyAudio]) {
        if (!FMDADirectory(root)) continue;
        NSDictionary *entries = [self directoryEntries:root];
        NSSet *names = entries[@"names"];
        for (NSString *base in bases) {
            for (NSString *ext in FMDAExtensions()) {
                NSString *name = [base stringByAppendingPathExtension:ext];
                if (![names containsObject:name]) continue;
                NSURL *playable = [self playableFile:[root URLByAppendingPathComponent:name] duration:duration];
                if (playable) return playable;
            }
            // Preserve the spelling of opaque song IDs, including on a
            // case-insensitive volume. Only the extension can vary in case.
            for (NSString *name in entries[@"variants"][base]) {
                NSURL *playable = [self playableFile:[root URLByAppendingPathComponent:name] duration:duration];
                if (playable) return playable;
            }
        }
    }
    return nil;
}

- (BOOL)hasRegisteredCandidateForTrack:(NSDictionary *)request {
    NSString *platform = FMDASource(request[@"server"]);
    NSString *identifier = FMDownloadLookupID(platform,request[@"id"]);
    if (!platform || !identifier) return NO;
    struct stat st;
    NSURL *index = _index;
    if (lstat(index.fileSystemRepresentation,&st) < 0 && errno == ENOENT) index = _legacy;
    if (!FMDARegular(index,&st) || st.st_size < 3) return NO;
    NSDictionary *snapshot = self.registrySnapshot;
    if (![snapshot[@"index"] isEqual:index] || ![snapshot[@"version"] isEqual:FMFileStamp(st)]) return YES;
    NSArray *key = @[platform,identifier];
    if (snapshot[@"ids"][key] || [snapshot[@"aliases"][key] count] == 1) return YES;
    // An exact cross-platform match is confirmed by the worker before playback.
    return [snapshot[@"any"] boolValue] && (request[@"isrc"] || (request[@"title"] && request[@"singer"] && request[@"album"] && request[@"duration"]));
}

- (void)prepareRejections {
    NSUInteger selection = self.playbackSelection;
    if (selection != _rejectionSelection) {
        [_rejected removeAllObjects];
        _rejectionSelection = selection;
    }
}

- (void)lookupTrack:(NSDictionary *)request forSelection:(NSUInteger)selection completion:(void (^)(NSURL *))completion {
    NSDictionary *track = request.copy;
    dispatch_async(_fileQueue,^{
        NSURL *url = self.playbackSelection == selection ? [self lookupTrack:track] : nil;
        dispatch_async(dispatch_get_main_queue(),^{ completion(self.playbackSelection == selection ? url : nil); });
    });
}

- (void)lookupReplacementForNativeFile:(NSURL *)file forSelection:(NSUInteger)selection completion:(void (^)(NSDictionary *,NSURL *))completion {
    dispatch_async(_fileQueue,^{
        NSDictionary *track;
        NSURL *url;
        if (self.playbackSelection == selection) {
            track = [self registeredTrackForNativeFile:file];
            if (track && self.playbackSelection == selection) {
                [self rejectURL:file forSelection:selection];
                url = [self lookupTrack:track];
            }
        }
        dispatch_async(dispatch_get_main_queue(),^{
            if (self.playbackSelection == selection) completion(track,url);
            else completion(nil,nil);
        });
    });
}

- (NSURL *)lookupTrack:(NSDictionary *)request {
    if (dispatch_get_specific(FMDownloadWorkerKey) != (__bridge void *)self) {
        __block NSURL *url;
        dispatch_sync(_fileQueue,^{ url = [self lookupTrack:request]; });
        return url;
    }
    [self prepareRejections];
    NSString *server = FMDASource(request[@"server"]), *identifier = FMDownloadLookupID(server, request[@"id"]);
    if (!server || !identifier) return nil;
    [self refreshIndex];
    NSArray *lookup = @[server,identifier];
    NSArray *directRows = _byID[lookup];
    if (!directRows.count && [_byAlias[lookup] count] == 1) directRows = _byAlias[lookup];
    for (NSDictionary *direct in directRows) {
        NSURL *file = [self fileForRow:direct request:request];
        if (file) return file;
    }
    if (!_registeredRows.count) return nil;
    NSMutableDictionary *key = [NSMutableDictionary dictionaryWithObjectsAndKeys:server, @"server", identifier, @"id", nil];
    for (NSString *field in @[@"title", @"singer", @"album", @"duration", @"isrc"]) {
        id value = request[field];
        if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) key[field] = value;
    }
    if (!key[@"title"] && !key[@"isrc"]) return nil;
    id cross = [_matches objectForKey:key];
    if (!cross) {
        cross = FMConfirmedLocalRecording(request, _registeredRows) ?: NSNull.null;
        [_matches setObject:cross forKey:key.copy];
    }
    return [cross isKindOfClass:NSDictionary.class] ? [self fileForRow:cross request:request] : nil;
}

- (NSURL *)lookupServer:(NSString *)server trackID:(NSString *)trackID {
    return [self lookupTrack:@{@"server":server ?: @"", @"id":trackID ?: @""}];
}

- (NSDictionary *)registeredTrackForNativeFile:(NSURL *)file {
    if (!file.isFileURL) return nil;
    if (dispatch_get_specific(FMDownloadWorkerKey) != (__bridge void *)self) {
        __block NSDictionary *track;
        dispatch_sync(_fileQueue,^{ track = [self registeredTrackForNativeFile:file]; });
        return track;
    }
    file = [self sourceForHint:file] ?: file;
    NSString *name = file.lastPathComponent;
    NSString *ext = name.pathExtension.lowercaseString;
    if (![FMDAExtensions() containsObject:ext] && ![ext isEqual:@"media"]) return nil;
    NSString *path = FMDirectoryPath(file.URLByDeletingLastPathComponent);
    NSURL *dir = nil;
    BOOL relocated = NO;
    for (NSURL *current in @[_downloads,_assets,_legacyAudio]) {
        NSString *directory = FMDirectoryPath(current);
        if ([path isEqual:directory]) { dir = current; break; }
        if (FMFormerContainerDirectory(path,directory)) { dir = current; relocated = YES; break; }
    }
    if (!dir) return nil;
    if (!relocated) {
        NSURL *owned = [dir URLByAppendingPathComponent:name];
        struct stat stamp;
        if (lstat(owned.fileSystemRepresentation,&stamp) == 0) {
            if (!S_ISREG(stamp.st_mode) || ![[self directoryEntries:dir][@"names"] containsObject:name]) return nil;
        } else if (errno != ENOENT) return nil;
        // The host may remember a previous suffix after a format-correct
        // replacement. The registry and current validated media own recovery.
    }
    [self refreshIndex];
    NSString *base = name.stringByDeletingPathExtension;
    NSArray *bases = @[base];
    if ([dir isEqual:_assets] && [name hasSuffix:@"_playback.caf"])
        bases = @[base,[base substringToIndex:base.length-@"_playback".length]];
    NSMutableSet *found = [NSMutableSet set];
    for (NSString *value in bases) {
        NSRange split = [value rangeOfString:@"_"];
        if (!split.length) continue;
        NSString *platform = FMDASource([value substringToIndex:split.location]);
        NSString *identifier = FMDownloadLookupID(platform,[value substringFromIndex:NSMaxRange(split)]);
        if (!platform || !identifier) continue;
        NSArray *key = @[platform,identifier];
        NSArray *rows = _byID[key] ?: _byAlias[key];
        if (rows.count == 1) [found addObject:rows.firstObject];
        else if (rows.count > 1) return nil;
    }
    return found.count == 1 ? found.anyObject : nil;
}

- (NSUInteger)beginPlaybackSelection {
    @synchronized (_selectionLock) { return ++_playbackSelection; }
}

- (NSUInteger)playbackSelection {
    @synchronized (_selectionLock) { return _playbackSelection; }
}

- (void)rejectURL:(NSURL *)URL forSelection:(NSUInteger)selection {
    if (!URL.isFileURL) return;
    // Capture the revision that was delivered before a redownload can replace
    // the file at this path. Resolving aliases and checking disk stay off main.
    NSArray *delivered = [_lastDeliveredStamps objectForKey:URL];
    dispatch_block_t reject = ^{
        if (selection != self.playbackSelection) return;
        [self prepareRejections];
        NSURL *source = [self sourceForHint:URL] ?: URL;
        for (NSURL *root in @[self->_downloads,self->_assets,self->_legacyAudio]) {
            if (![FMDirectoryPath(root) isEqual:FMDirectoryPath(source.URLByDeletingLastPathComponent)]) continue;
            NSURL *owned = [root URLByAppendingPathComponent:source.lastPathComponent];
            NSURL *key = [source isEqual:URL] ? owned : URL;
            struct stat stamp;
            if (delivered) self->_rejected[key] = delivered;
            else if (FMDARegular(owned,&stamp)) self->_rejected[key] = FMFileStamp(stamp);
            break;
        }
    };
    if (dispatch_get_specific(FMDownloadWorkerKey) == (__bridge void *)self) reject();
    else dispatch_async(_fileQueue,reject);
}
@end

#import "FMRecordingMatch.h"
#import "FMPreferredDownloadStore.h"
#import <AVFoundation/AVFoundation.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>

static NSMutableArray *checks;
static void Check(BOOL condition, NSString *name) {
    [checks addObject:@{@"name":name, @"passed":@(condition)}];
    if (!condition) fprintf(stderr, "FAILED %s\n", name.UTF8String);
}
static NSDictionary *With(NSDictionary *base, NSDictionary *changes) {
    NSMutableDictionary *row = base.mutableCopy;
    [row addEntriesFromDictionary:changes];
    return row.copy;
}
static void Sound(NSURL *url, NSUInteger seconds) {
    uint32_t count = (uint32_t)seconds * 16000;
    NSMutableData *wav = [NSMutableData dataWithLength:44 + count];
    uint8_t *p = wav.mutableBytes;
    memcpy(p, "RIFF", 4); memcpy(p+8, "WAVEfmt ", 8); memcpy(p+36, "data", 4);
    uint32_t riff = count + 36, fmt = 16, sampleRate = 8000, byteRate = 16000;
    uint16_t pcm = 1, channels = 1, block = 2, bits = 16;
    memcpy(p+4,&riff,4); memcpy(p+16,&fmt,4); memcpy(p+20,&pcm,2); memcpy(p+22,&channels,2);
    memcpy(p+24,&sampleRate,4); memcpy(p+28,&byteRate,4); memcpy(p+32,&block,2);
    memcpy(p+34,&bits,2); memcpy(p+40,&count,4);
    if (![wav writeToURL:url atomically:YES]) abort();
}
static void Registry(NSURL *index, NSArray *rows) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:rows options:0 error:nil];
    if (![data writeToURL:index atomically:YES]) abort();
}
static void SilentMP3(NSURL *url) {
    // One independent frame of authored 16 kHz mono silence, bit reservoir
    // disabled. 86 repetitions form a real 3.096 s Layer III stream.
    NSData *frame = [[NSData alloc] initWithBase64EncodedString:@"//MoxAAAAANIAAAAAExBTUUzLjEwMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" options:0];
    NSMutableData *data = [NSMutableData data];
    for (int i=0; i<86; i++) [data appendData:frame];
    if (![data writeToURL:url atomically:YES]) abort();
}

static void EncodedSound(NSURL *url, BOOL caf) {
    AVAudioFormat *pcm = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:1];
    NSDictionary *settings = caf ? pcm.settings : @{AVFormatIDKey:@(kAudioFormatMPEG4AAC), AVSampleRateKey:@44100,
                                                     AVNumberOfChannelsKey:@1, AVEncoderBitRateKey:@64000};
    AVAudioFile *out = [[AVAudioFile alloc] initForWriting:url settings:settings
                                             commonFormat:AVAudioPCMFormatFloat32 interleaved:NO error:nil];
    if (!out) abort();
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:out.processingFormat frameCapacity:4410];
    buf.frameLength = 4410; memset(buf.floatChannelData[0],0,4410*sizeof(float));
    for (int i=0; i<30; i++) if (![out writeFromBuffer:buf error:nil]) abort();
}

// Return an index to exactly the same inode, size and timestamps after an
// unsuccessful read, as happens when protected files become accessible.
static void RestoreFirstByte(NSURL *url, unsigned char byte, const struct stat *stamp) {
    int fd = open(url.fileSystemRepresentation,O_WRONLY);
    struct timespec times[2] = {stamp->st_atimespec,stamp->st_mtimespec};
    if (fd < 0 || pwrite(fd,&byte,1,0) != 1 || futimens(fd,times) != 0 || close(fd)) abort();
}

// Hold the exact worker entry that validates a file. UI responsiveness is
// deterministic even on a runner with an unusually fast filesystem/decoder.
@interface FMPreferredDownloadStore (PerformanceFixture)
- (NSURL *)playableFile:(NSURL *)url duration:(id)duration;
- (NSDictionary *)directoryEntries:(NSURL *)directory;
- (void)refreshIndex;
@end

@interface FMProbeDownloadStore : FMPreferredDownloadStore
@property(nonatomic,strong) dispatch_semaphore_t arrived, gate;
@property(nonatomic) BOOL waited, wrongThread, gateTimedOut;
@property(nonatomic) NSUInteger probes, indexChecks, directoryChecks;
@end
@implementation FMProbeDownloadStore
- (void)refreshIndex {
    self.indexChecks++;
    if (NSThread.isMainThread) self.wrongThread=YES;
    [super refreshIndex];
}
- (NSDictionary *)directoryEntries:(NSURL *)directory {
    self.directoryChecks++;
    if (NSThread.isMainThread) self.wrongThread=YES;
    return [super directoryEntries:directory];
}
- (NSURL *)playableFile:(NSURL *)url duration:(id)duration {
    self.probes++;
    if (NSThread.isMainThread) self.wrongThread=YES;
    if (!self.waited && [url.pathExtension isEqual:@"wav"]) {
        self.waited=YES;
        dispatch_semaphore_signal(self.arrived);
        self.gateTimedOut = dispatch_semaphore_wait(self.gate,dispatch_time(DISPATCH_TIME_NOW,6*NSEC_PER_SEC)) != 0;
    }
    return [super playableFile:url duration:duration];
}
@end

static NSDictionary *PerformanceFixture(NSURL *root) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *support = [root URLByAppendingPathComponent:@"perf-support" isDirectory:YES];
    NSURL *docs = [root URLByAppendingPathComponent:@"perf-docs" isDirectory:YES];
    NSURL *cache = [root URLByAppendingPathComponent:@"perf-cache" isDirectory:YES];
    NSURL *audio = [docs URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
    for (NSURL *dir in @[support,audio,cache])
        if (![files createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) abort();
    NSDictionary *track = @{@"server":@"qq",@"id":@"fixture-current",@"duration":@3};
    NSMutableArray *rows = [NSMutableArray arrayWithObject:track];
    for (NSUInteger i=0; i<4096; i++) {
        NSString *identifier = @(i+10000).stringValue;
        [rows addObject:@{@"server":@"wy",@"id":identifier}];
        if (i<1024) {
            NSURL *unrelated=[audio URLByAppendingPathComponent:[NSString stringWithFormat:@"wy_%@.mp3",identifier]];
            if (![NSData.data writeToURL:unrelated options:0 error:nil]) abort();
        }
    }
    Registry([support URLByAppendingPathComponent:@"downloaded_tracks.json"],rows);
    NSURL *file = [audio URLByAppendingPathComponent:@"qq_fixture-current.wav"]; Sound(file,3);
    FMProbeDownloadStore *store = [[FMProbeDownloadStore alloc] initWithApplicationSupport:support documents:docs caches:cache];
    store.arrived=dispatch_semaphore_create(0); store.gate=dispatch_semaphore_create(0);
    __block NSUInteger stale=0, wrong=0;
    __block NSURL *last;
    NSUInteger first=[store beginPlaybackSelection];
    void (^staleCallback)(NSURL *) = ^(NSURL *url){ if(url || !NSThread.isMainThread) wrong++; stale++; };
    NSTimeInterval start=NSProcessInfo.processInfo.systemUptime;
    Check([store hasRegisteredCandidateForTrack:track],@"cold routing predicate allows an unindexed registered download");
    [store lookupTrack:track forSelection:first completion:staleCallback];
    double coldMS=(NSProcessInfo.processInfo.systemUptime-start)*1000;
    BOOL running=dispatch_semaphore_wait(store.arrived,dispatch_time(DISPATCH_TIME_NOW,8*NSEC_PER_SEC))==0;
    NSUInteger pending=64;
    start=NSProcessInfo.processInfo.systemUptime;
    for (NSUInteger i=0; i<pending; i++) {
        NSUInteger selection=[store beginPlaybackSelection];
        [store lookupTrack:track forSelection:selection completion:staleCallback];
    }
    NSUInteger finalSelection=[store beginPlaybackSelection];
    BOOL canRoute=[store hasRegisteredCandidateForTrack:track];
    [store lookupTrack:track forSelection:finalSelection completion:^(NSURL *url){ if(!NSThread.isMainThread) wrong++; last=url; }];
    double switchMS=(NSProcessInfo.processInfo.systemUptime-start)*1000;
    dispatch_semaphore_signal(store.gate);
    NSDate *end=[NSDate dateWithTimeIntervalSinceNow:12];
    while ((stale<pending+1 || !last) && end.timeIntervalSinceNow>0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    Check(running && !store.gateTimedOut && coldMS<1500 && switchMS<1500 && canRoute,
          @"64 new selections and cold routing remain responsive while real media validation is blocked");
    Check(!store.wrongThread && !wrong && stale==pending+1 && [last isEqual:file] && store.indexChecks==2,
          @"index directory and decoder inspection execute off-main; only the latest queued song performs file work");
    return @{@"registry_rows":@(rows.count),@"directory_entries":@1025,@"superseded_callbacks":@(stale),
             @"index_checks":@(store.indexChecks),@"file_probes":@(store.probes),@"directory_checks":@(store.directoryChecks),
             @"main_thread_file_work":@(store.wrongThread),@"cold_submit_ms":@(coldMS),@"switch_64_submit_ms":@(switchMS)};
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2) return 2;
        checks = [NSMutableArray array];
        NSDictionary *fav = @{@"server":@"wy", @"id":@"123", @"title":@"Test （Radio Edit）",
                              @"singer":@"Artist A、Artist B", @"album":@"Volume One", @"duration":@8};
        NSDictionary *download = @{@"server":@"qq", @"id":@"mid001", @"title":@"TEST (Radio Edit)",
                                   @"singer":@"Artist B / Artist A", @"album":@"Volume One", @"duration":@9};
        Check([FMConfirmedLocalRecording(fav,@[download]) isEqual:download], @"full version title credits album and duration");
        for (NSString *changed in @[@"Test (Live)",@"Test (Instrumental)",@"Test (Remix)",@"Test"]) {
            Check(!FMConfirmedLocalRecording(fav,@[With(download,@{@"title":changed})]), changed);
        }
        Check(!FMConfirmedLocalRecording(fav,@[With(download,@{@"singer":@"Artist A"})]), @"solo and duet stay separate");
        Check(!FMConfirmedLocalRecording(fav,@[With(download,@{@"album":@"Another Release"})]), @"different album without recording identifier");
        Check(!FMConfirmedLocalRecording(fav,@[With(download,@{@"duration":@13})]), @"duration discrepancy");
        Check(!FMConfirmedLocalRecording(fav,@[With(download,@{@"duration":@0})]), @"absent duration");
        Check(!FMConfirmedLocalRecording(fav,@[download, With(download,@{@"id":@"mid002"})]), @"two plausible recordings");
        Check(!FMConfirmedLocalRecording(fav,@[With(download,@{@"server":@"netease"})]), @"same platform different identifier");
        Check(!FMConfirmedLocalRecording(@{@"server":@"wy",@"id":@"123",@"title":fav[@"title"]},@[download]), @"insufficient metadata");
        NSDictionary *isrc = With(fav,@{@"isrc":@"US-ABC-24-12345"});
        NSDictionary *otherLabel = With(download,@{@"isrc":@"USABC2412345",@"title":@"Alternate title",@"album":@"Anthology"});
        Check([FMConfirmedLocalRecording(isrc,@[download,otherLabel]) isEqual:otherLabel], @"shared recording identifier outranks metadata");
        Check(!FMConfirmedLocalRecording(isrc,@[With(download,@{@"isrc":@"USABC2412355"})]), @"conflicting identifiers");
        Check(!FMConfirmedLocalRecording(With(isrc,@{@"isrc":@"invalid"}),@[With(otherLabel,@{@"isrc":@"invalid"})]), @"malformed identifiers carry no evidence");
        NSURL *root = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSURL *support = [root URLByAppendingPathComponent:@"support" isDirectory:YES];
        NSURL *documents = [root URLByAppendingPathComponent:@"docs" isDirectory:YES];
        NSURL *caches = [root URLByAppendingPathComponent:@"caches" isDirectory:YES];
        NSURL *music = [documents URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
        for (NSURL *dir in @[music,support,caches]) if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) abort();
        NSURL *index = [support URLByAppendingPathComponent:@"downloaded_tracks.json"];
        NSURL *qqFile = [music URLByAppendingPathComponent:@"qq_mid001.wav"];
        NSURL *wyFile = [music URLByAppendingPathComponent:@"wy_123.wav"];
        FMPreferredDownloadStore *store = [[FMPreferredDownloadStore alloc] initWithApplicationSupport:support documents:documents caches:caches];
        Registry(index,@[download]); Sound(qqFile,9);
        Check([[store lookupTrack:fav] isEqual:qqFile], @"cross-platform registered and validated audio");
        Check([[store lookupServer:@"tx" trackID:@"mid001"] isEqual:qqFile], @"same platform alias needs no metadata");
        Check(![store lookupTrack:With(fav,@{@"title":@"Test (Live)"})], @"same identifier changed credits are re-evaluated");
        Registry(index,@[fav,download]); Sound(wyFile,8);
        Check([[store lookupTrack:fav] isEqual:wyFile], @"exact identifier wins over cross-platform match");
        NSUInteger first = [store beginPlaybackSelection];
        [store rejectURL:wyFile forSelection:first];
        Check([[store lookupTrack:fav] isEqual:qqFile] && [NSFileManager.defaultManager fileExistsAtPath:wyFile.path], @"rejected exact file retained while confirmed alternate plays");
        Check(store.playbackSelection == first && [[store lookupTrack:fav] isEqual:qqFile], @"internal retries keep the failed local revision retired");
        [store beginPlaybackSelection];
        Check([[store lookupTrack:download] isEqual:qqFile], @"second selection plays the other local recording");
        NSUInteger back = [store beginPlaybackSelection];
        Check(back != first && [[store lookupTrack:fav] isEqual:wyFile], @"returning to a track retries its unchanged healthy manual file");
        [store rejectURL:wyFile forSelection:first];
        Check(store.playbackSelection == back && [[store lookupTrack:fav] isEqual:wyFile], @"late previous selection rejection cannot suppress current local file");
        [store rejectURL:wyFile forSelection:back];
        Sound(wyFile,8);
        Check([[store lookupTrack:fav] isEqual:wyFile], @"replaced previously rejected file");
        Sound(wyFile,1); [@"invalid" writeToURL:qqFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
        Check(![store lookupTrack:fav], @"truncated and unreadable files fall through");
        NSURL *legacyAudio = [caches URLByAppendingPathComponent:@"MusicCache" isDirectory:YES];
        NSURL *assets = [support URLByAppendingPathComponent:@"DownloadAssets" isDirectory:YES];
        for (NSURL *dir in @[legacyAudio,assets])
            if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) abort();
        NSDictionary *old = @{@"server":@"tx", @"id":@"MiD", @"title":@"fixture", @"duration":@3};
        NSURL *oldFile = [legacyAudio URLByAppendingPathComponent:@"qq_MiD.m4a"];
        EncodedSound(oldFile,NO); Registry(index,@[old]);
        Check([[store lookupServer:@"qq" trackID:@"MiD"] isEqual:oldFile], @"registered legacy MusicCache AAC found by native filename alias");
        Check(![store lookupServer:@"qq" trackID:@"mid"], @"case-distinct QQ recording never inherits legacy file");
        Registry(index,@[old,With(old,@{@"id":@"mid"})]);
        Check([[store lookupServer:@"qq" trackID:@"MiD"] isEqual:oldFile] &&
              ![store lookupServer:@"qq" trackID:@"mid"],
              @"case-distinct registered QQ MIDs cannot share a differently spelled audio file");
        NSURL *unregistered = [legacyAudio URLByAppendingPathComponent:@"qq_absent.wav"]; Sound(unregistered,3);
        Check(![store lookupServer:@"qq" trackID:@"absent"], @"unregistered legacy automatic file cannot act as manual download");
        NSURL *sidecar = [assets URLByAppendingPathComponent:@"qq_MiD_playback.caf"]; EncodedSound(sidecar,YES);
        Check([[store lookupServer:@"qq" trackID:@"MiD"] isEqual:sidecar], @"native decoded playback CAF takes priority over old cached audio");
        NSURL *wyLegacyMP3 = [legacyAudio URLByAppendingPathComponent:@"wy_301.mp3"]; SilentMP3(wyLegacyMP3);
        NSURL *qqAutoMP3 = [legacyAudio URLByAppendingPathComponent:@"qq_301.mp3"]; SilentMP3(qqAutoMP3);
        NSDictionary *registeredWY = @{@"server":@"wy",@"id":@"301",@"duration":@3};
        Registry(index,@[registeredWY,old]);
        Check([[store lookupServer:@"wy" trackID:@"301"] isEqual:wyLegacyMP3],
              @"registered legacy MusicCache MP3 selected by exact provider and track ID");
        Check(![store lookupServer:@"qq" trackID:@"301"] && [NSFileManager.defaultManager fileExistsAtPath:qqAutoMP3.path],
              @"unregistered MP3 for same ID on other platform stays separate from registered manual file");
        NSDictionary *alias = @{@"server":@"qq",@"id":@"list-row",@"song_id":@"download-MID",@"platform":@3,@"duration":@3};
        NSURL *aliasMP3 = [music URLByAppendingPathComponent:@"qq_download-MID.mp3"]; SilentMP3(aliasMP3);
        Registry(index,@[alias]);
        Check([[store lookupServer:@"qq" trackID:@"list-row"] isEqual:aliasMP3] &&
              [[store lookupServer:@"qq" trackID:@"download-MID"] isEqual:aliasMP3],
              @"unique documented song_id binds a native list row to its download");
        Registry(index,@[alias,With(alias,@{@"id":@"another-list-row"})]);
        Check(![store lookupServer:@"qq" trackID:@"download-MID"], @"ambiguous alternate song_id is skipped");
        Registry(index,@[With(alias,@{@"platform":@0})]);
        Check(![store lookupServer:@"qq" trackID:@"download-MID"], @"contradictory platform never supplies a song_id alias");
        NSDictionary *opaqueRow = @{@"server":@"qq", @"id":@"OldMedia", @"duration":@3};
        NSURL *opaque = [music URLByAppendingPathComponent:@"qq_OldMedia.media"];
        Sound(opaque,3); Registry(index,@[opaqueRow]);
        NSURL *hint = [store lookupTrack:opaqueRow];
        NSData *original = [NSData dataWithContentsOfURL:opaque], *registryBefore = [NSData dataWithContentsOfURL:index];
        Check([hint.pathExtension isEqual:@"wav"] && [original isEqual:[NSData dataWithContentsOfURL:hint]] &&
              [[store registeredTrackForNativeFile:opaque] isEqual:opaqueRow],
              @"registered opaque WAV resolves to the same bytes with its playable suffix");
        Check([[store lookupTrack:opaqueRow] isEqual:hint] && [[NSData dataWithContentsOfURL:index] isEqual:registryBefore],
              @"repeat resolution preserves the manual media, identity and registry");
        NSUInteger epoch = [store beginPlaybackSelection];
        [store rejectURL:hint forSelection:epoch];
        Check(![store lookupTrack:opaqueRow] && [[NSData dataWithContentsOfURL:opaque] isEqual:original],
              @"rejected format hint cannot loop or delete its manual download");
        [store beginPlaybackSelection];
        Check([[store lookupTrack:opaqueRow] isEqual:hint], @"next selection retries its registered format hint");
        [NSFileManager.defaultManager removeItemAtURL:opaque error:nil];
        Check(![store lookupTrack:opaqueRow] && ![NSData dataWithContentsOfURL:hint],
              @"deleting the manual download makes its format alias unreadable too");
        NSURL *wrong = [music URLByAppendingPathComponent:@"qq_OldMedia.MP3"];
        Sound(wrong,3);
        NSURL *fromWrong = [store lookupTrack:opaqueRow];
        Check([fromWrong.pathExtension isEqual:@"wav"] && [[NSData dataWithContentsOfURL:fromWrong] isEqual:original] &&
              ![store lookupServer:@"qq" trackID:@"oldmedia"],
              @"actual container repairs a mislabeled uppercase suffix, keeping MID case exact");
        NSURL *m4aSource = [music URLByAppendingPathComponent:@"authored-encoder-output.m4a"];
        EncodedSound(m4aSource,NO);
        NSData *aac = [NSData dataWithContentsOfURL:m4aSource];
        [aac writeToURL:wrong atomically:YES];
        NSURL *newHint = [store lookupTrack:opaqueRow];
        Check([newHint.pathExtension isEqual:@"m4a"] && [[NSData dataWithContentsOfURL:newHint] isEqual:aac],
              @"replacement audio container invalidates the old hint");
        NSURL *containerParent = [root URLByAppendingPathComponent:@"Containers/Data/Application" isDirectory:YES];
        NSURL *currentContainer = [containerParent URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSURL *formerContainer = [containerParent URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
        NSURL *newSupport = [currentContainer URLByAppendingPathComponent:@"Library/Application Support" isDirectory:YES];
        NSURL *newDocs = [currentContainer URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        NSURL *newMusic = [newDocs URLByAppendingPathComponent:@"Downloads" isDirectory:YES];
        NSURL *newCaches = [currentContainer URLByAppendingPathComponent:@"Library/Caches" isDirectory:YES];
        for (NSURL *dir in @[newSupport,newMusic,newCaches])
            if (![NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil]) abort();
        Registry([newSupport URLByAppendingPathComponent:@"downloaded_tracks.json"],@[opaqueRow]);
        NSURL *currentFile = [newMusic URLByAppendingPathComponent:@"qq_OldMedia.wav"]; Sound(currentFile,3);
        NSURL *formerFile = [formerContainer URLByAppendingPathComponent:@"Documents/Downloads/qq_OldMedia.mp3"];
        FMPreferredDownloadStore *migrated = [[FMPreferredDownloadStore alloc] initWithApplicationSupport:newSupport documents:newDocs caches:newCaches];
        NSDictionary *migratedTrack = [migrated registeredTrackForNativeFile:formerFile];
        Check([migratedTrack isEqual:opaqueRow] && [[migrated lookupTrack:migratedTrack] isEqual:currentFile] &&
              ![migrated registeredTrackForNativeFile:[formerContainer URLByAppendingPathComponent:@"Documents/Other/qq_OldMedia.mp3"]],
              @"superseded container URL recovers only its exact registered identity under the current download root");
        NSURL *oldSuffix = [newMusic URLByAppendingPathComponent:@"qq_OldMedia.mp3"];
        NSDictionary *renamedTrack = [migrated registeredTrackForNativeFile:oldSuffix];
        Check([renamedTrack isEqual:opaqueRow] && [[migrated lookupTrack:renamedTrack] isEqual:currentFile],
              @"obsolete filename in the same container recovers the registered playable replacement");
        NSURL *unrelated = [root URLByAppendingPathComponent:@"qq_OldMedia.MP3"];
        Sound(unrelated,3);
        Check(![store registeredTrackForNativeFile:unrelated] && ![store registeredTrackForNativeFile:unregistered],
              @"only files in manual directories with a unique registration receive native recovery");
        NSData *junk = [@"not audio" dataUsingEncoding:NSUTF8StringEncoding];
        [junk writeToURL:wrong atomically:YES];
        Check(![store lookupTrack:opaqueRow] && [[NSData dataWithContentsOfURL:wrong] isEqual:junk],
              @"unreadable registered data is preserved and cannot use an old decoder result");
        NSString *hash = @"1234567890ABCDEF1234567890ABCDEF";
        NSDictionary *kg = @{@"server":@"kg", @"id":hash, @"duration":@3};
        NSURL *kgFile = [music URLByAppendingPathComponent:[NSString stringWithFormat:@"kg_%@.wav",hash.lowercaseString]]; Sound(kgFile,3);
        Registry(index,@[old,kg]);
        Check([[store lookupServer:@"kugou" trackID:hash] isEqual:kgFile], @"case variants apply only to a true 32-character Kugou hash");
        struct stat stamp; if (stat(index.fileSystemRepresentation,&stamp)) abort();
        unsigned char good; int fd = open(index.fileSystemRepresentation,O_RDONLY);
        if (fd < 0 || read(fd,&good,1) != 1 || close(fd)) abort();
        FMPreferredDownloadStore *retry = [[FMPreferredDownloadStore alloc] initWithApplicationSupport:support documents:documents caches:caches];
        RestoreFirstByte(index,'!',&stamp);
        Check(![retry lookupServer:@"qq" trackID:@"MiD"], @"temporarily unreadable registry does not expose arbitrary files");
        RestoreFirstByte(index,good,&stamp);
        Check([[retry lookupServer:@"qq" trackID:@"MiD"] isEqual:sidecar], @"same-stamp recovered index is retried without relaunch");
        [NSFileManager.defaultManager removeItemAtURL:index error:nil];
        Registry([caches URLByAppendingPathComponent:@"downloaded_tracks.json"],@[old]);
        Check([[store lookupServer:@"qq" trackID:@"MiD"] isEqual:sidecar], @"older registry used when primary is absent");
        NSDictionary *performance=PerformanceFixture(root);
        [NSFileManager.defaultManager removeItemAtURL:root error:nil];
        BOOL passed = YES; for (NSDictionary *item in checks) if (![item[@"passed"] boolValue]) passed=NO;
        NSDictionary *report = @{@"passed":@(passed), @"assertion_count":@(checks.count), @"checks":checks,@"performance":performance};
        NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
        return [json writeToFile:[NSString stringWithUTF8String:argv[1]] atomically:YES] && passed ? 0 : 1;
    }
}

#pragma once
#import <Foundation/Foundation.h>
#import <sys/stat.h>
#import <unistd.h>
#import <string.h>

static inline BOOL FMDARegular(NSURL *url, struct stat *result) {
    struct stat s;
    if (!url.isFileURL || lstat(url.fileSystemRepresentation, &s) || !S_ISREG(s.st_mode) || s.st_size <= 0) return NO;
    if (result) *result = s;
    return YES;
}
static inline BOOL FMDASameFile(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec;
}
static inline BOOL FMDADirectory(NSURL *url) {
    struct stat s;
    return url.isFileURL && !lstat(url.fileSystemRepresentation,&s) && S_ISDIR(s.st_mode);
}
static inline NSString *FMDAIdentifier(id value) {
    if ([value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) value=[value stringValue];
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > 220) return nil;
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invalid=[[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-."]
                 invertedSet];
    });
    return [value rangeOfCharacterFromSet:invalid].location == NSNotFound ? value : nil;
}
static inline NSString *FMDASource(id server) {
    if (![server isKindOfClass:NSString.class]) return nil;
    return @{@"wy":@"wy", @"netease":@"wy", @"qq":@"tx", @"tx":@"tx", @"kg":@"kg", @"kugou":@"kg",
             @"kw":@"kw", @"kuwo":@"kw", @"mg":@"mg", @"migu":@"mg", @"qs":@"qishui", @"qishui":@"qishui"}[server];
}
static inline BOOL FMDownloadHash(NSString *server, NSString *identifier) {
    if (![server isEqual:@"kg"] || identifier.length != 32) return NO;
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        invalid = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet;
    });
    return [identifier rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static inline NSString *FMDownloadLookupID(NSString *server, id value) {
    NSString *identifier = FMDAIdentifier(value);
    return FMDownloadHash(server,identifier) ? identifier.uppercaseString : identifier;
}

// Track has a separate optional song_id (the original playlist APIs call it
// song_id as well). A visible row ID or record_id alone is not a substitute.
static inline NSString *FMDownloadRowAlias(NSDictionary *row, NSString *platform) {
    NSString *alias = FMDAIdentifier(row[@"song_id"]);
    if (!alias) return nil;
    id code = row[@"platform"];
    if (code && code != NSNull.null) {
        NSDictionary *codes = @{@0:@"wy", @2:@"kg", @3:@"tx", @4:@"qishui"};
        if (![code isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)code) == CFBooleanGetTypeID() ||
            ![codes[code] isEqual:platform]) return nil;
    }
    return alias;
}

// AVFoundation uses local filename extensions when opening some audio files.
// Only an internally selected suffix is used: never a server-supplied filename.
// This is a decoder hint, not acceptance; every file still has to decode to EOF.
static inline NSString *FMDAAudioExtension(NSData *prefix) {
    const uint8_t *p=prefix.bytes;NSUInteger n=prefix.length;
    if(n>=12 && !memcmp(p,"RIFF",4) && !memcmp(p+8,"WAVE",4))return @"wav";
    if(n>=4 && !memcmp(p,"fLaC",4))return @"flac";
    if(n>=12 && !memcmp(p+4,"ftyp",4)){
        uint32_t size=((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];
        if(size==1 || size>=12)return @"m4a";
    }
    if(n>=10 && !memcmp(p,"ID3",3) && p[3]<0xff && !(p[6]&0x80) && !(p[7]&0x80) && !(p[8]&0x80) && !(p[9]&0x80))return @"mp3";
    if(n>=7 && p[0]==0xff && (p[1]&0xf6)==0xf0 && ((p[2]>>2)&15)<=12){
        NSUInteger frameLength=((NSUInteger)(p[3]&3)<<11)|((NSUInteger)p[4]<<3)|(p[5]>>5);
        if(frameLength>=7)return @"aac";
    }
    if(n>=4 && p[0]==0xff && (p[1]&0xe0)==0xe0 && ((p[1]>>3)&3)!=1 && ((p[1]>>1)&3)!=0
       && ((p[2]>>4)&15)>0 && ((p[2]>>4)&15)<15 && ((p[2]>>2)&3)!=3)return @"mp3";
    if(n>=12 && !memcmp(p,"FORM",4) && (!memcmp(p+8,"AIFF",4) || !memcmp(p+8,"AIFC",4)))return @"aiff";
    if(n>=4 && !memcmp(p,"caff",4))return @"caf";
    return nil;
}
static inline NSArray *FMDAExtensions(void) {
    static NSArray *extensions;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ extensions = @[@"mp3",@"flac",@"m4a",@"wav",@"ogg",@"opus",@"aac",@"aif",@"aiff",@"aifc",@"caf",@"mp4",@"ape",@"wv",@"mpc",@"tta",@"spx",@"dsf",@"dff"]; });
    return extensions;
}
static inline NSArray *FMDAReadIndex(NSURL *url) {
    struct stat s;
    if (!FMDARegular(url, &s) || s.st_size > 64 * 1024 * 1024) return nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:NSDataReadingUncached error:nil];
    if (!data.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [json isKindOfClass:NSArray.class] ? json : nil;
}


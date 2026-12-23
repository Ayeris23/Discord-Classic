//
//  DCCacheManager.m
//  Discord Classic
//
//  Created by Ayeris on 3/20/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import "DCCacheManager.h"
#import "DCMessageLayout.h"
#import "DTCoreTextLayoutFrame.h"
#import "DCUser.h"
#import "DCMessage.h"
#import "DCChannel.h"
#import "DCGuild.h"
#import "DCGuildFolder.h"
#import "DCUserInfo.h"
#import "DCRole.h"
#import "DCEmoji.h"
#import "DCEmojiStore.h"
#import "DCChannelWindow.h"
#import "DCServerCommunicator.h"
#import "DCTools.h"
#include <string.h>
#import <CommonCrypto/CommonDigest.h>

@interface DCChannel (CompactOverwriteCacheStats)
+ (void)resetCompactOverwriteCacheStats;
+ (void)finishCompactOverwriteCacheDecode;
+ (void)getCompactOverwriteCacheChannels:(NSUInteger *)channels
                                 entries:(NSUInteger *)entries
                                  bytes:(NSUInteger *)bytes;
@end

// Profiling is owned by the thread decoding the cold-start guild archive.
static NSThread *DCGuildProfileThread = nil;
static NSUInteger DCGuildProfileCounts[4];
static CFTimeInterval DCGuildProfileTimes[4];
static CFTimeInterval DCGuildProfileStepTimes[4];

CFAbsoluteTime DCCacheGuildProfileBegin(void) {
    return (DCGuildProfileThread == [NSThread currentThread])
        ? CFAbsoluteTimeGetCurrent() : 0;
}

void DCCacheGuildProfileEnd(DCCacheGuildObjectType type, CFAbsoluteTime start) {
    if (start == 0 || DCGuildProfileThread != [NSThread currentThread] ||
        type > DCCacheGuildObjectTypeEmoji) return;
    DCGuildProfileCounts[type]++;
    DCGuildProfileTimes[type] += CFAbsoluteTimeGetCurrent() - start;
}

void DCCacheGuildProfileStep(DCCacheGuildDecodeStep step, CFAbsoluteTime start) {
    if (start == 0 || DCGuildProfileThread != [NSThread currentThread] ||
        step > DCCacheGuildDecodeStepOverwrites) return;
    DCGuildProfileStepTimes[step] += CFAbsoluteTimeGetCurrent() - start;
}

@implementation DCMessageCacheEntry
@end

@interface DCCacheManager ()
@property (strong, nonatomic) NSMutableDictionary *messageCache;
@property (strong, nonatomic) NSMutableDictionary *avatarCache;
@property (strong, nonatomic) NSMutableDictionary *decorationCache;
@property (strong, nonatomic) NSMutableDictionary *emojiCache;
@property (strong, nonatomic) NSMutableDictionary *layoutCache;
@property (strong, nonatomic) NSMutableDictionary *textLayoutFrameCache;
@property (nonatomic, assign) dispatch_queue_t cacheQueue;
@property (nonatomic, strong) NSObject *gatewayCheckpointLock;
@property (nonatomic, assign) NSUInteger checkpointGeneration;
@property (nonatomic, strong) NSDictionary *lastSavedUserRecords;
@property (nonatomic, copy) NSString *userCacheBaseID;
@property (nonatomic, copy) NSString *userCacheAccountID;
@property (nonatomic, strong) NSDictionary *userCacheChanges;
@property (nonatomic, assign) NSUInteger userCacheDeltaWrites;
@property (nonatomic, assign) NSUInteger userCacheComparisonEpoch;
@property (nonatomic, assign) dispatch_queue_t layoutCacheQueue;
- (BOOL)writeDurableArchive:(id)root path:(NSString *)path label:(NSString *)label;
- (NSString *)userInfoCachePath;
- (void)resetUserCacheComparison;
@end

static NSComparisonResult DCCacheCompareSnowflakes(NSString *left, NSString *right) {
    if (left.length < right.length) return NSOrderedAscending;
    if (left.length > right.length) return NSOrderedDescending;
    return [left compare:right options:NSLiteralSearch];
}

static NSString *DCCacheMessageIDFromJSON(NSDictionary *json) {
    id value = [json objectForKey:@"id"];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static NSString *DCCacheChannelIDFromJSON(NSDictionary *json) {
    id value = [json objectForKey:@"channel_id"];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

// Copy only durable fields. These objects are never published to the live registries.
static id DCCacheCopyValue(id value) {
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *result = [NSMutableArray arrayWithCapacity:[value count]];
        for (id item in value) [result addObject:DCCacheCopyValue(item)];
        return [result copy];
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:[value count]];
        for (id key in value) [result setObject:DCCacheCopyValue([value objectForKey:key]) forKey:key];
        return [result copy];
    }
    return [value copy];
}

static DCChannel *DCCacheChannelSnapshot(DCChannel *channel) {
    DCChannel *copy = [DCChannel new];
    // Set the count before the ID so no live mention notification is posted.
    copy.mentionCount = channel.mentionCount;
    copy.snowflake = [channel.snowflake copy];
    copy.parentID = [channel.parentID copy];
    copy.name = [channel.name copy];
    copy.lastMessageId = [channel.lastMessageId copy];
    copy.lastReadMessageId = [channel.lastReadMessageId copy];
    copy.muted = channel.muted;
    copy.readable = channel.readable;
    copy.writeable = channel.writeable;
    // Overwrite entries are immutable JSON records; channel updates replace the array.
    [channel copyPermissionOverwritesToChannel:copy];
    copy.type = channel.type;
    copy.position = channel.position;
    copy.iconID = [channel.iconID copy];
    copy.recipientIDs = DCCacheCopyValue(channel.recipientIDs);
    if (channel.recipients.count) {
        copy.recipients = [NSMutableArray arrayWithCapacity:channel.recipients.count];
        for (DCUser *recipient in [channel.recipients copy]) {
            if (![recipient isKindOfClass:[DCUser class]]) continue;
            DCUser *identity = [DCUser new];
            identity.snowflake = [recipient.snowflake copy];
            identity.username = [[recipient displayName] copy];
            [copy.recipients addObject:identity];
        }
    }
    return copy;
}

static NSArray *DCCacheGuildSnapshot(NSArray *guilds) {
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:guilds.count];
    for (DCGuild *guild in guilds) {
        @autoreleasepool {
            DCGuild *copy = [DCGuild new];
            copy.snowflake = [guild.snowflake copy];
            copy.name = [guild.name copy];
            copy.ownerID = [guild.ownerID copy];
            copy.memberCount = guild.memberCount;
            copy.muted = guild.muted;
            copy.iconID = [guild.iconID copy];
            copy.iconURL = [guild.iconURL copy];
            copy.bannerID = [guild.bannerID copy];
            [guild refreshMetadataFingerprintStates];
            NSMutableDictionary *channelState = guild.channelFingerprintState;
            NSMutableDictionary *roleState = guild.roleFingerprintState;
            NSArray *channels = [guild channelsSnapshot];
            copy.channels = [NSMutableArray arrayWithCapacity:channels.count];
            for (DCChannel *channel in channels)
                [copy.channels addObject:DCCacheChannelSnapshot(channel)];
            [copy restoreRoleRecords:[guild roleRecordsSnapshot]];
            [guild refreshMetadataFingerprintStates];
            copy.channelFingerprintState = channelState == guild.channelFingerprintState ? channelState : [NSMutableDictionary dictionary];
            copy.roleFingerprintState = roleState == guild.roleFingerprintState ? roleState : [NSMutableDictionary dictionary];
            copy.emojiStore = guild.emojiStore;
            copy.userRoles = [DCCacheCopyValue(guild.userRoles) mutableCopy];
            [result addObject:copy];
        }
    }
    return [result copy];
}

// Buffer small fields to avoid a digest update for every property.
typedef struct {
    CC_SHA256_CTX digest;
    unsigned char buffer[4096];
    size_t used;
} DCGuildHasher;

static void DCGuildHashBytes(DCGuildHasher *hasher, const void *bytes, size_t length) {
    const unsigned char *source = bytes;
    while (length) {
        size_t available = sizeof(hasher->buffer) - hasher->used;
        size_t count = length < available ? length : available;
        memcpy(hasher->buffer + hasher->used, source, count);
        hasher->used += count;
        source += count;
        length -= count;
        if (hasher->used == sizeof(hasher->buffer)) {
            CC_SHA256_Update(&hasher->digest, hasher->buffer, (CC_LONG)hasher->used);
            hasher->used = 0;
        }
    }
}

static void DCGuildHashTag(DCGuildHasher *hasher, unsigned char tag) {
    DCGuildHashBytes(hasher, &tag, sizeof(tag));
}

static void DCGuildHashInteger(DCGuildHasher *hasher, uint64_t value) {
    DCGuildHashBytes(hasher, &value, sizeof(value));
}

static void DCGuildHashString(DCGuildHasher *hasher, NSString *value) {
    if (!value || (id)value == [NSNull null]) {
        DCGuildHashTag(hasher, value ? 6 : 0);
        return;
    }
    if (![value isKindOfClass:[NSString class]]) {
        [NSException raise:NSInvalidArgumentException format:@"Unsupported guild cache string value: %@", [value class]];
    }
    DCGuildHashTag(hasher, 3);
    CFStringRef string = (__bridge CFStringRef)value;
    CFIndex length = CFStringGetLength(string);
    DCGuildHashInteger(hasher, (uint64_t)length);
    const UniChar *direct = CFStringGetCharactersPtr(string);
    if (direct) {
        DCGuildHashBytes(hasher, direct, (size_t)length * sizeof(UniChar));
        return;
    }
    UniChar characters[128];
    for (CFIndex offset = 0; offset < length;) {
        CFIndex count = MIN((CFIndex)128, length - offset);
        CFStringGetCharacters(string, CFRangeMake(offset, count), characters);
        DCGuildHashBytes(hasher, characters, (size_t)count * sizeof(UniChar));
        offset += count;
    }
}

static void DCGuildHashValue(DCGuildHasher *hasher, id value) {
    if (!value || value == [NSNull null]) {
        DCGuildHashTag(hasher, value ? 6 : 0);
    } else if ([value isKindOfClass:[NSString class]]) {
        DCGuildHashString(hasher, value);
    } else if ([value isKindOfClass:[NSArray class]]) {
        DCGuildHashTag(hasher, 1);
        DCGuildHashInteger(hasher, [value count]);
        for (id item in value) DCGuildHashValue(hasher, item);
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        DCGuildHashTag(hasher, 2);
        DCGuildHashInteger(hasher, [value count]);
        for (NSString *key in [[value allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
            DCGuildHashString(hasher, key);
            DCGuildHashValue(hasher, [value objectForKey:key]);
        }
    } else if ([value isKindOfClass:[NSNumber class]]) {
        DCGuildHashTag(hasher, 4);
        DCGuildHashString(hasher, [value stringValue]);
    } else if ([value isKindOfClass:[NSData class]]) {
        DCGuildHashTag(hasher, 5);
        DCGuildHashInteger(hasher, [value length]);
        DCGuildHashBytes(hasher, [value bytes], [value length]);
    } else {
        [NSException raise:NSInvalidArgumentException format:@"Unsupported guild cache fingerprint value: %@", [value class]];
    }
}

static NSData *DCGuildFinishHash(DCGuildHasher *hasher) {
    if (hasher->used) CC_SHA256_Update(&hasher->digest, hasher->buffer, (CC_LONG)hasher->used);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &hasher->digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSData *DCGuildCollectionFingerprint(NSMutableDictionary *state, id (^records)(void), NSUInteger *reused) {
    @synchronized(state) {
        NSData *digest = state[@"digest"];
        if (digest) { (*reused)++; return digest; }
        DCGuildHasher hasher;
        hasher.used = 0;
        CC_SHA256_Init(&hasher.digest);
        DCGuildHashValue(&hasher, records());
        digest = DCGuildFinishHash(&hasher);
        state[@"digest"] = digest;
        return digest;
    }
}

// Fingerprint only the fields written by the guild, channel, role and emoji coders.
static NSData *DCGuildFingerprint(DCGuild *guild, NSUInteger *reused) {
    const char *field = "initialization";
    id objectID = guild.snowflake;
    @try {
        DCGuildHasher hasher;
        hasher.used = 0;
        CC_SHA256_Init(&hasher.digest);
#define DC_HASH(value) do { field = #value; DCGuildHashValue(&hasher, (value)); } while (0)
#define DC_STRING(value) do { field = #value; DCGuildHashString(&hasher, (value)); } while (0)
#define DC_INTEGER(value) do { field = #value; DCGuildHashInteger(&hasher, (uint64_t)(value)); } while (0)
        DC_STRING(guild.snowflake); DC_STRING(guild.name); DC_STRING(guild.ownerID);
        DC_INTEGER(guild.memberCount); DC_INTEGER(guild.muted);
        DC_STRING(guild.iconID); DC_STRING(guild.iconURL); DC_STRING(guild.bannerID);
        DC_HASH(guild.userRoles);
        DC_INTEGER(guild.channels.count);
        for (DCChannel *channel in guild.channels) {
            @autoreleasepool {
                objectID = channel.snowflake;
                DC_STRING(channel.snowflake);
                DC_STRING(channel.lastMessageId); DC_STRING(channel.lastReadMessageId);
                DC_INTEGER(channel.mentionCount); DC_INTEGER(channel.muted);
                DC_INTEGER(channel.readable); DC_INTEGER(channel.writeable);
                DC_HASH(channel.recipientIDs);
                DC_INTEGER(channel.recipients.count);
                for (DCUser *recipient in channel.recipients) {
                    objectID = recipient.snowflake;
                    DC_STRING(recipient.snowflake); DC_STRING(recipient.username);
                }
            }
        }
        field = "channel metadata";
        NSData *channelDigest = DCGuildCollectionFingerprint(guild.channelFingerprintState, ^id{
            NSMutableArray *metadata = [NSMutableArray arrayWithCapacity:guild.channels.count];
            for (DCChannel *channel in guild.channels) {
                [metadata addObject:@[channel.snowflake ?: (id)@[], channel.parentID ?: (id)@[],
                    channel.name ?: (id)@[], @(channel.type), @(channel.position),
                    channel.iconID ?: (id)@[], [channel permissionOverwriteCacheValue]]];
            }
            return metadata;
        }, reused);
        DC_HASH(channelDigest);
        field = "role records";
        NSData *roleDigest = DCGuildCollectionFingerprint(guild.roleFingerprintState, ^id{ return [guild roleRecordsSnapshot]; }, reused);
        DC_HASH(roleDigest);
        DC_STRING(guild.emojiStore.fingerprint);
#undef DC_HASH
#undef DC_STRING
#undef DC_INTEGER
        if (hasher.used) CC_SHA256_Update(&hasher.digest, hasher.buffer, (CC_LONG)hasher.used);
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &hasher.digest);
        return [NSData dataWithBytes:digest length:sizeof(digest)];
    } @catch (NSException *exception) {
        NSLog(@"[DCCacheManager] Guild fingerprint failed guild=%@ object=%@ field=%s: %@", guild.snowflake, objectID, field, exception);
        @throw;
    }
}

static NSString *DCGuildCacheKey(DCGuild *guild) {
    id identifier = guild.snowflake;
    if (!identifier || identifier == [NSNull null]) return @"private";
    if (![identifier isKindOfClass:[NSString class]]) {
        [NSException raise:NSInvalidArgumentException format:@"Invalid guild cache identifier type: %@", [identifier class]];
    }
    return [identifier length] ? identifier : @"private";
}

static BOOL DCGuildCacheValidFilename(id name) {
    if (![name isKindOfClass:[NSString class]] || [name length] != 44 || ![name hasSuffix:@".archive"]) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEFabcdef-"];
    return [[name substringToIndex:36] rangeOfCharacterFromSet:[allowed invertedSet]].location == NSNotFound;
}

static DCUserInfo *DCCacheUserInfoSnapshot(DCUserInfo *info) {
    if (!info) return nil;
    DCUserInfo *copy = [DCUserInfo new];
    copy.username = [info.username copy];
    copy.globalName = [info.globalName copy];
    copy.id = [info.id copy];
    copy.avatar = [info.avatar copy];
    copy.avatarDecorationID = [info.avatarDecorationID copy];
    copy.discriminator = info.discriminator;
    copy.guildPositions = [DCCacheCopyValue(info.guildPositions) mutableCopy];
    if (info.guildFolders) {
        copy.guildFolders = [NSMutableArray arrayWithCapacity:info.guildFolders.count];
        for (DCGuildFolder *folder in [info.guildFolders copy]) {
            DCGuildFolder *entry = [DCGuildFolder new];
            entry.name = [folder.name copy];
            entry.color = folder.color;
            entry.id = folder.id;
            entry.guildIds = DCCacheCopyValue(folder.guildIds);
            entry.opened = folder.opened;
            [copy.guildFolders addObject:entry];
        }
    }
    return copy;
}

@implementation DCCacheManager

+ (instancetype)sharedInstance {
    static DCCacheManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [DCCacheManager new];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _messageCache    = [NSMutableDictionary dictionary];
        _avatarCache     = [NSMutableDictionary dictionary];
        _decorationCache = [NSMutableDictionary dictionary];
        _emojiCache      = [NSMutableDictionary dictionary];
        _layoutCache     = [NSMutableDictionary dictionary];
        _textLayoutFrameCache = [NSMutableDictionary dictionary];
        self.gatewayCheckpointLock = [NSObject new];
        self.cacheQueue = dispatch_queue_create("com.discordclassic.cacheQueue", DISPATCH_QUEUE_SERIAL);
        self.layoutCacheQueue = dispatch_queue_create("com.discordclassic.layoutCacheQueue", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc {
    if (self.cacheQueue) {
        dispatch_release(self.cacheQueue);
    }
    if (self.layoutCacheQueue) {
        dispatch_release(self.layoutCacheQueue);
    }
}

// --- Message cache ---

// DCMessageCahceEntry contains  4 properties: 
// cellHeight, contentHeight, textHeight, attributedContent

// Private helper
- (NSString *)cacheKeyForSnowflake:(NSString *)snowflake width:(CGFloat)width {
    return [NSString stringWithFormat:@"%@_%.0f", snowflake, width];
}

// Private helper — composite key for the layout cache. Shares the
// "<snowflake>_..." prefix convention with cacheKeyForSnowflake:width:
// so -invalidateSnowflake: can sweep both dictionaries the same way.
- (NSString *)textLayoutFrameCacheKeyForSnowflake:(NSString *)snowflake
                                         contentWidth:(CGFloat)contentWidth
                                      editedTimestamp:(NSDate *)editedTimestamp {
    if (!snowflake) return nil;
    NSTimeInterval edited = editedTimestamp ? [editedTimestamp timeIntervalSince1970] : 0;
    return [NSString stringWithFormat:@"%@_text_w%.0f_e%.0f",
            snowflake, contentWidth, edited];
}

- (NSString *)layoutCacheKeyForSnowflake:(NSString *)snowflake
                                tableWidth:(CGFloat)tableWidth
                         previousSnowflake:(NSString *)previousSnowflake
                             nextSnowflake:(NSString *)nextSnowflake
                           editedTimestamp:(NSDate *)editedTimestamp {
    if (!snowflake) return nil;
    NSString *prev = previousSnowflake ?: @"-";
    NSString *next = nextSnowflake ?: @"-";
    NSTimeInterval edited = editedTimestamp ? [editedTimestamp timeIntervalSince1970] : 0;
    return [NSString stringWithFormat:@"%@_layout_w%.0f_p%@_n%@_e%.0f",
            snowflake, tableWidth, prev, next, edited];
}

- (DCMessageLayout *)layoutForSnowflake:(NSString *)snowflake
                              tableWidth:(CGFloat)tableWidth
                       previousSnowflake:(NSString *)previousSnowflake
                           nextSnowflake:(NSString *)nextSnowflake
                         editedTimestamp:(NSDate *)editedTimestamp {
    NSString *key = [self layoutCacheKeyForSnowflake:snowflake
                                           tableWidth:tableWidth
                                   previousSnowflake:previousSnowflake
                                       nextSnowflake:nextSnowflake
                                     editedTimestamp:editedTimestamp];
    if (!key) return nil;
    __block DCMessageLayout *result = nil;
    CFAbsoluteTime waitStart = CFAbsoluteTimeGetCurrent();
    dispatch_sync(self.layoutCacheQueue, ^{
        result = self.layoutCache[key];
    });
    NSTimeInterval wait = CFAbsoluteTimeGetCurrent() - waitStart;
    if (wait >= 0.008) {
        NSLog(@"[CachePerf] hot layout read %@ waited %.1fms",
              snowflake ?: @"?", wait * 1000.0);
    }
    return result;
}

- (void)setLayout:(DCMessageLayout *)layout
       forSnowflake:(NSString *)snowflake
         tableWidth:(CGFloat)tableWidth
  previousSnowflake:(NSString *)previousSnowflake
      nextSnowflake:(NSString *)nextSnowflake
    editedTimestamp:(NSDate *)editedTimestamp {
    NSString *key = [self layoutCacheKeyForSnowflake:snowflake
                                           tableWidth:tableWidth
                                   previousSnowflake:previousSnowflake
                                       nextSnowflake:nextSnowflake
                                     editedTimestamp:editedTimestamp];
    if (!key || !layout) return;
    /*
     * A prewarm is only useful if the entry is guaranteed to exist before
     * UIKit starts asking for row heights.  The previous asynchronous write
     * let prewarmLayoutCache... return while these writes were still queued,
     * so the main thread could immediately observe a miss and rebuild the
     * wrapper layout.
     */
    dispatch_sync(self.layoutCacheQueue, ^{
        self.layoutCache[key] = layout;
    });
}

- (DTCoreTextLayoutFrame *)textLayoutFrameForSnowflake:(NSString *)snowflake
                                          contentWidth:(CGFloat)contentWidth
                                       editedTimestamp:(NSDate *)editedTimestamp {
    NSString *key = [self textLayoutFrameCacheKeyForSnowflake:snowflake
                                                   contentWidth:contentWidth
                                                editedTimestamp:editedTimestamp];
    if (!key) return nil;
    __block DTCoreTextLayoutFrame *result = nil;
    dispatch_sync(self.layoutCacheQueue, ^{
        result = self.textLayoutFrameCache[key];
    });
    return result;
}

- (void)setTextLayoutFrame:(DTCoreTextLayoutFrame *)layoutFrame
               forSnowflake:(NSString *)snowflake
                contentWidth:(CGFloat)contentWidth
             editedTimestamp:(NSDate *)editedTimestamp {
    NSString *key = [self textLayoutFrameCacheKeyForSnowflake:snowflake
                                                   contentWidth:contentWidth
                                                editedTimestamp:editedTimestamp];
    if (!key || !layoutFrame) return;
    /* See setLayout: above: publishing the expensive DTCoreText frame is part
     * of completing the prewarm, not deferred bookkeeping. */
    dispatch_sync(self.layoutCacheQueue, ^{
        self.textLayoutFrameCache[key] = layoutFrame;
    });
}

- (id)performCacheOperation:(id (^)(void))block {
    __block id result = nil;
    dispatch_sync(self.cacheQueue, ^{ result = block(); });
    return result;
}

- (void)performAsyncCacheOperation:(void (^)(void))block {
    dispatch_async(self.cacheQueue, ^{ block(); });
}

// Width-aware read
- (DCMessageCacheEntry *)cacheEntryForSnowflake:(NSString *)snowflake width:(CGFloat)width {
    if (!snowflake) return nil;
    __block DCMessageCacheEntry *result = nil;
    dispatch_sync(self.layoutCacheQueue, ^{
        result = self.messageCache[[self cacheKeyForSnowflake:snowflake width:width]];
    });
    return result;
}

// Width-aware write
- (void)setCacheEntry:(DCMessageCacheEntry *)entry forSnowflake:(NSString *)snowflake width:(CGFloat)width {
    if (!snowflake || !entry) return;
    dispatch_sync(self.layoutCacheQueue, ^{
        self.messageCache[[self cacheKeyForSnowflake:snowflake width:width]] = entry;
    });
}

// Updated invalidateSnowflake — clears all width/layout variants
- (void)invalidateSnowflake:(NSString *)snowflake {
    if (!snowflake) return;
    [self invalidateSnowflakes:@[ snowflake ]];
}

- (void)invalidateSnowflakes:(NSArray *)snowflakes {
    if (!snowflakes.count) return;
    NSSet *snowflakeSet = [NSSet setWithArray:snowflakes];

    CFAbsoluteTime invalidateStart = CFAbsoluteTimeGetCurrent();
    dispatch_sync(self.layoutCacheQueue, ^{
        NSArray *dictionaries = @[
            self.messageCache,
            self.layoutCache,
            self.textLayoutFrameCache
        ];

        for (NSMutableDictionary *dictionary in dictionaries) {
            NSArray *keys = [dictionary.allKeys copy];
            for (NSString *key in keys) {
                NSRange separator = [key rangeOfString:@"_"];
                if (separator.location == NSNotFound) continue;
                NSString *messageID = [key substringToIndex:separator.location];
                if ([snowflakeSet containsObject:messageID]) {
                    [dictionary removeObjectForKey:key];
                }
            }
        }
    });
    NSTimeInterval invalidateTime = CFAbsoluteTimeGetCurrent() - invalidateStart;
    if (invalidateTime >= 0.008) {
        NSLog(@"[CachePerf] hot layout invalidate %lu ids %.1fms",
              (unsigned long)snowflakes.count, invalidateTime * 1000.0);
    }
}

- (void)removeKeysWithPrefix:(NSString *)prefix fromDictionary:(NSMutableDictionary *)dictionary {
    NSArray *keys = [dictionary.allKeys copy];
    for (NSString *key in keys) {
        if ([key hasPrefix:prefix]) {
            [dictionary removeObjectForKey:key];
        }
    }
}

- (void)invalidateAllMessages {
    dispatch_sync(self.layoutCacheQueue, ^{
        [self.messageCache removeAllObjects];
        [self.layoutCache removeAllObjects];
        [self.textLayoutFrameCache removeAllObjects];
    });
}

// --- Avatar cache ---

- (UIImage *)avatarForUserSnowflake:(NSString *)snowflake {
    if (!snowflake) return nil;
    return self.avatarCache[snowflake];
}

- (void)setAvatar:(UIImage *)image forUserSnowflake:(NSString *)snowflake {
    if (!snowflake || !image) return;
    self.avatarCache[snowflake] = image;
}

// --- Avatar decoration cache ---

- (UIImage *)decorationForUserSnowflake:(NSString *)snowflake {
    if (!snowflake) return nil;
    return self.decorationCache[snowflake];
}

- (void)setDecoration:(UIImage *)image forUserSnowflake:(NSString *)snowflake {
    if (!snowflake || !image) return;
    self.decorationCache[snowflake] = image;
}

// --- Emoji cache ---

- (UIImage *)imageForEmojiSnowflake:(NSString *)snowflake {
    if (!snowflake) return nil;
    return self.emojiCache[snowflake];
}

- (void)setImage:(UIImage *)image forEmojiSnowflake:(NSString *)snowflake {
    if (!snowflake || !image) return;
    self.emojiCache[snowflake] = image;
}

// --- Memory management ---

- (void)handleMemoryWarning {
    dispatch_async(self.cacheQueue, ^{ [self resetUserCacheComparison]; });
    dispatch_sync(self.layoutCacheQueue, ^{
        // Flush attributed content from message entries but keep heights.
        for (DCMessageCacheEntry *entry in self.messageCache.allValues) {
            entry.attributedContent = nil;
        }
        [self.layoutCache removeAllObjects];
        [self.textLayoutFrameCache removeAllObjects];
    });

    // Flush emoji images — these re-download automatically when needed.
    [self.emojiCache removeAllObjects];
    // SDWebImage memory cache is handled separately by the app delegate.
}

- (void)handleMemoryWarningPreservingSnowflakes:(NSSet *)preservedSnowflakes {
    dispatch_async(self.cacheQueue, ^{ [self resetUserCacheComparison]; });
    NSSet *keep = [preservedSnowflakes isKindOfClass:[NSSet class]]
        ? preservedSnowflakes : [NSSet set];

    dispatch_sync(self.layoutCacheQueue, ^{
        NSArray *messageKeys = [self.messageCache.allKeys copy];
        for (NSString *key in messageKeys) {
            NSRange sep = [key rangeOfString:@"_"];
            NSString *messageID = (sep.location == NSNotFound)
                ? nil : [key substringToIndex:sep.location];
            DCMessageCacheEntry *entry = self.messageCache[key];
            if (![keep containsObject:messageID]) {
                // Heights are tiny/useful; release only the attributed payload.
                entry.attributedContent = nil;
            }
        }

        NSArray *layoutKeys = [self.layoutCache.allKeys copy];
        for (NSString *key in layoutKeys) {
            NSRange sep = [key rangeOfString:@"_"];
            NSString *messageID = (sep.location == NSNotFound)
                ? nil : [key substringToIndex:sep.location];
            if (![keep containsObject:messageID]) {
                [self.layoutCache removeObjectForKey:key];
            }
        }

        NSArray *frameKeys = [self.textLayoutFrameCache.allKeys copy];
        for (NSString *key in frameKeys) {
            NSRange sep = [key rangeOfString:@"_"];
            NSString *messageID = (sep.location == NSNotFound)
                ? nil : [key substringToIndex:sep.location];
            if (![keep containsObject:messageID]) {
                [self.textLayoutFrameCache removeObjectForKey:key];
            }
        }
    });

    [self.emojiCache removeAllObjects];
}


// --- Message window cache (disk-backed) ---

static const NSInteger DCMessageWindowCacheVersion = 5;
static const NSUInteger DCMessageWindowDiskLimit = 10;
static const NSUInteger DCMessageWindowMessageLimit = 80;

- (NSString *)messageWindowCacheDirectory {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    return [[paths objectAtIndex:0]
        stringByAppendingPathComponent:@"dc_message_windows"];
}

- (NSString *)messageWindowCachePathForChannel:(NSString *)channelSnowflake {
    if (![channelSnowflake isKindOfClass:[NSString class]] ||
        channelSnowflake.length == 0) return nil;
    return [[self messageWindowCacheDirectory]
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@.archive", channelSnowflake]];
}

- (NSDictionary *)persistentRecordForMessage:(DCMessage *)message {
    if (!message.snowflake.length ||
        ![message.sourceJSON isKindOfClass:[NSDictionary class]]) {
        return nil;
    }

    /*
     * Persist the original Discord message dictionary, not a second rendering
     * model. Cold restore replays it through DCTools convertJsonMessage:, exactly
     * like REST/Gateway data. That means Markdown, custom emoji, embeds, media
     * XIBs, stickers, replies, and future renderer changes stay in one code path.
     *
     * Preserve pingingUser as a tiny derived override because cached guilds do
     * not yet persist userRoles; role-mention detection may otherwise differ
     * briefly before READY repopulates that list.
     */
    return [NSDictionary dictionaryWithObjectsAndKeys:
        message.sourceJSON, @"json",
        [NSNumber numberWithBool:message.pingingUser], @"pingingUser",
        nil];
}

- (DCMessage *)messageFromPersistentRecord:(NSDictionary *)record
                                      channel:(DCChannel *)channel {
    if (![record isKindOfClass:[NSDictionary class]]) return nil;

    NSDictionary *json = [record objectForKey:@"json"];
    if (![json isKindOfClass:[NSDictionary class]]) return nil;

    __block DCMessage *message = nil;
    void (^convert)(void) = ^{
        message = [DCTools convertJsonMessage:json
                             deferLegacyLayout:NO
                                       channel:channel];
    };

    // convertJsonMessage builds UIKit/DTCoreText state and attachment XIBs. Use
    // the same main-thread environment as the normal downloaded-message path.
    if ([NSThread isMainThread]) {
        convert();
    } else {
        dispatch_sync(dispatch_get_main_queue(), convert);
    }

    if (!message) return nil;

    id ping = [record objectForKey:@"pingingUser"];
    if ([ping respondsToSelector:@selector(boolValue)]) {
        message.pingingUser = [ping boolValue];
    }

    return message;
}

- (NSDictionary *)persistentRecordForMessageWindow:(DCChannelWindow *)window {
    if (!window.channelSnowflake.length) return nil;

    NSMutableDictionary *recordsBySnowflake = [NSMutableDictionary dictionary];
    NSMutableDictionary *messagesBySnowflake = [NSMutableDictionary dictionary];
    for (DCMessage *message in window.messages) {
        NSDictionary *record = [self persistentRecordForMessage:message];
        NSDictionary *json = [record objectForKey:@"json"];
        if (![json isKindOfClass:[NSDictionary class]]) continue;

        NSString *messageID = DCCacheMessageIDFromJSON(json);
        if (!messageID.length) continue;

        NSString *sourceChannelID = DCCacheChannelIDFromJSON(json);
        if (sourceChannelID.length &&
            ![sourceChannelID isEqualToString:window.channelSnowflake]) {
            NSLog(@"[DCCacheManager] Refusing to persist message %@ from channel %@ in window %@",
                  messageID, sourceChannelID, window.channelSnowflake);
            continue;
        }

        [recordsBySnowflake setObject:record forKey:messageID];
        [messagesBySnowflake setObject:message forKey:messageID];
    }

    NSArray *records = [[recordsBySnowflake allValues]
        sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
            NSDictionary *leftJSON = [left objectForKey:@"json"];
            NSDictionary *rightJSON = [right objectForKey:@"json"];
            return DCCacheCompareSnowflakes(DCCacheMessageIDFromJSON(leftJSON),
                                             DCCacheMessageIDFromJSON(rightJSON));
        }];

    if (records.count > DCMessageWindowMessageLimit) {
        records = [records subarrayWithRange:
            NSMakeRange(records.count - DCMessageWindowMessageLimit,
                        DCMessageWindowMessageLimit)];
    }

    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    DCChannel *channel = [communicator.channels objectForKey:window.channelSnowflake];
    if (!channel && [communicator.selectedChannel.snowflake isEqualToString:window.channelSnowflake])
        channel = communicator.selectedChannel;
    NSString *guildID = channel.parentGuild.snowflake;
    NSMutableDictionary *profiles = [NSMutableDictionary dictionary];
    if (guildID.length) {
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *record in records) {
            DCMessage *message = [messagesBySnowflake objectForKey:
                DCCacheMessageIDFromJSON([record objectForKey:@"json"])];
            for (DCUser *author in @[message.author ?: (id)[NSNull null],
                                     message.referencedMessage.author ?: (id)[NSNull null]]) {
                if (![author isKindOfClass:[DCUser class]] || !author.snowflake.length ||
                    [seen containsObject:author.snowflake]) continue;
                [seen addObject:author.snowflake];
                DCUser *canonical = [communicator userForSnowflake:author.snowflake] ?: author;
                NSDictionary *profile = [communicator cachedGuildProfileForUser:canonical guildID:guildID];
                if (profile) [profiles setObject:profile forKey:author.snowflake];
            }
        }
    }

    NSMutableDictionary *root = [NSMutableDictionary dictionaryWithDictionary:@{
        @"version" : [NSNumber numberWithInteger:DCMessageWindowCacheVersion],
        @"channelID" : window.channelSnowflake,
        @"messages" : records,
        @"atPresentTime" : [NSNumber numberWithBool:window.atPresentTime],
        @"hasMoreBefore" : [NSNumber numberWithBool:window.hasMoreBefore],
        @"hasMoreAfter" : [NSNumber numberWithBool:window.hasMoreAfter],
        @"savedContentOffsetY" : [NSNumber numberWithDouble:window.savedContentOffsetY],
        @"hasSavedContentOffset" : [NSNumber numberWithBool:window.hasSavedContentOffset]
    }];
    if (profiles.count) {
        [root setObject:guildID forKey:@"memberGuildID"];
        [root setObject:[NSDictionary dictionaryWithDictionary:profiles] forKey:@"memberProfiles"];
    }
    return root;
}

- (void)pruneMessageWindowCacheDirectory {
    NSString *directory = [self messageWindowCacheDirectory];
    NSArray *files = [[NSFileManager defaultManager]
        contentsOfDirectoryAtPath:directory error:nil];
    if (files.count <= DCMessageWindowDiskLimit) return;

    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:files.count];
    for (NSString *filename in files) {
        NSString *path = [directory stringByAppendingPathComponent:filename];
        NSDictionary *attributes = [[NSFileManager defaultManager]
            attributesOfItemAtPath:path error:nil];
        NSDate *date = [attributes objectForKey:NSFileModificationDate] ?: [NSDate distantPast];
        [entries addObject:@{ @"path": path, @"date": date }];
    }
    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[a objectForKey:@"date"] compare:[b objectForKey:@"date"]];
    }];

    NSUInteger removeCount = entries.count - DCMessageWindowDiskLimit;
    for (NSUInteger i = 0; i < removeCount; i++) {
        [[NSFileManager defaultManager]
            removeItemAtPath:[[entries objectAtIndex:i] objectForKey:@"path"]
                       error:nil];
    }
}

- (void)saveMessageWindow:(DCChannelWindow *)window {
    if (!window.channelSnowflake.length) return;
    if (window.messages.count == 0) {
        [self invalidateMessageWindowForChannel:window.channelSnowflake];
        return;
    }

    // Materialize immutable primitive records before hopping queues; live
    // DCMessage objects continue mutating on the UI thread.
    NSDictionary *root = [self persistentRecordForMessageWindow:window];
    NSString *path = [self messageWindowCachePathForChannel:window.channelSnowflake];
    if (!root || !path) return;
    NSArray *records = [root objectForKey:@"messages"];
    if (![records isKindOfClass:[NSArray class]] || records.count == 0) {
        [self invalidateMessageWindowForChannel:window.channelSnowflake];
        return;
    }

    dispatch_async(self.cacheQueue, ^{
        @autoreleasepool {
            CFAbsoluteTime diskStart = CFAbsoluteTimeGetCurrent();
            @try {
                NSString *directory = [self messageWindowCacheDirectory];
                [[NSFileManager defaultManager]
                    createDirectoryAtPath:directory
                    withIntermediateDirectories:YES
                    attributes:nil
                    error:nil];
                NSData *data = [NSKeyedArchiver archivedDataWithRootObject:root];
                if (![data writeToFile:path atomically:YES]) {
                    NSLog(@"[DCCacheManager] Message window save failed for %@", path);
                    return;
                }
                [self pruneMessageWindowCacheDirectory];
                NSTimeInterval diskTime = CFAbsoluteTimeGetCurrent() - diskStart;
                if (diskTime >= 0.050) {
                    NSLog(@"[CachePerf] message window disk save %@ %.3fs",
                          path.lastPathComponent ?: @"?", diskTime);
                }
            }
            @catch (NSException *e) {
                NSLog(@"[DCCacheManager] Message window save failed: %@", e);
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            }
        }
    });
}

- (DCChannelWindow *)loadMessageWindowForChannel:(NSString *)channelSnowflake {
    NSString *path = [self messageWindowCachePathForChannel:channelSnowflake];
    if (!path || ![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;

    CFAbsoluteTime restoreStart = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime unarchiveStart = restoreStart;

    @try {
        NSDictionary *root = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
        CFAbsoluteTime unarchiveElapsed = CFAbsoluteTimeGetCurrent() - unarchiveStart;
        if (![root isKindOfClass:[NSDictionary class]]) {
            [self invalidateMessageWindowForChannel:channelSnowflake];
            return nil;
        }
        NSNumber *version = [root objectForKey:@"version"];
        if (![version respondsToSelector:@selector(integerValue)] ||
            [version integerValue] != DCMessageWindowCacheVersion) {
            [self invalidateMessageWindowForChannel:channelSnowflake];
            return nil;
        }

        NSString *storedChannelID = [root objectForKey:@"channelID"];
        if (![storedChannelID isKindOfClass:[NSString class]] ||
            ![storedChannelID isEqualToString:channelSnowflake]) {
            NSLog(@"[DCCacheManager] Message window %@ had mismatched channel identity %@",
                  channelSnowflake, storedChannelID);
            [self invalidateMessageWindowForChannel:channelSnowflake];
            return nil;
        }

        DCChannelWindow *window = [[DCChannelWindow alloc]
            initWithChannelSnowflake:channelSnowflake];

        NSArray *rawRecords = [root objectForKey:@"messages"];
        if (![rawRecords isKindOfClass:[NSArray class]]) {
            rawRecords = [NSArray array];
        }
        NSUInteger rawRecordCount = rawRecords.count;
        NSMutableDictionary *recordsBySnowflake = [NSMutableDictionary dictionary];
        for (NSDictionary *record in rawRecords) {
            if (![record isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *json = [record objectForKey:@"json"];
            if (![json isKindOfClass:[NSDictionary class]]) continue;

            NSString *messageID = DCCacheMessageIDFromJSON(json);
            if (!messageID.length) continue;

            NSString *sourceChannelID = DCCacheChannelIDFromJSON(json);
            if (sourceChannelID.length &&
                ![sourceChannelID isEqualToString:channelSnowflake]) {
                NSLog(@"[DCCacheManager] Dropping cached message %@ from channel %@ while restoring %@",
                      messageID, sourceChannelID, channelSnowflake);
                continue;
            }

            [recordsBySnowflake setObject:record forKey:messageID];
        }

        NSArray *records = [[recordsBySnowflake allValues]
            sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
                return DCCacheCompareSnowflakes(
                    DCCacheMessageIDFromJSON([left objectForKey:@"json"]),
                    DCCacheMessageIDFromJSON([right objectForKey:@"json"]));
            }];

        NSUInteger availableRecordCount = records.count;
        NSUInteger restoreLimit = [DCTools isOriginalIPad]
            ? 24
            : (([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) ? 24 : 12);
        BOOL trimmedRestore = availableRecordCount > restoreLimit;
        if (trimmedRestore) {
            records = [records subarrayWithRange:NSMakeRange(availableRecordCount - restoreLimit, restoreLimit)];
        }

        DCChannel *contextChannel =
            [DCServerCommunicator.sharedInstance.channels objectForKey:channelSnowflake];
        if (!contextChannel &&
            [DCServerCommunicator.sharedInstance.selectedChannel.snowflake
                isEqualToString:channelSnowflake]) {
            contextChannel = DCServerCommunicator.sharedInstance.selectedChannel;
        }
        if (!contextChannel) {
            /*
             * READY may not have rebuilt the canonical channel table yet. A
             * minimal channel object is safer than allowing cached messages
             * to inherit rendering context from some other selected channel.
             */
            contextChannel = [DCChannel new];
            contextChannel.snowflake = channelSnowflake;
        }
        if (availableRecordCount != rawRecordCount) {
            NSLog(@"[DCCacheManager] Repaired message window %@ records %lu -> %lu",
                  channelSnowflake,
                  (unsigned long)rawRecordCount,
                  (unsigned long)availableRecordCount);
        }

        NSString *memberGuildID = [root objectForKey:@"memberGuildID"];
        NSDictionary *profiles = [root objectForKey:@"memberProfiles"];
        if ([memberGuildID isKindOfClass:[NSString class]] &&
            [memberGuildID isEqualToString:contextChannel.parentGuild.snowflake] &&
            [profiles isKindOfClass:[NSDictionary class]]) {
            NSMutableDictionary *visibleProfiles = [NSMutableDictionary dictionary];
            for (NSDictionary *record in records) {
                NSDictionary *json = [record objectForKey:@"json"];
                id reference = [json objectForKey:@"referenced_message"];
                for (id entry in @[json, reference ?: (id)[NSNull null]]) {
                    if (![entry isKindOfClass:[NSDictionary class]]) continue;
                    id author = [entry objectForKey:@"author"];
                    if (![author isKindOfClass:[NSDictionary class]]) continue;
                    id userID = [author objectForKey:@"id"];
                    if (![userID isKindOfClass:[NSString class]]) continue;
                    id profile = [profiles objectForKey:userID];
                    if ([profile isKindOfClass:[NSDictionary class]])
                        [visibleProfiles setObject:profile forKey:userID];
                }
            }
            void (^restoreProfiles)(void) = ^{
                [DCServerCommunicator.sharedInstance restoreCachedGuildProfiles:visibleProfiles guildID:memberGuildID];
            };
            if ([NSThread isMainThread]) restoreProfiles();
            else dispatch_sync(dispatch_get_main_queue(), restoreProfiles);
        }

        CFAbsoluteTime conversionStart = CFAbsoluteTimeGetCurrent();
        CFAbsoluteTime slowestConversion = 0.0;
        NSDictionary *slowestJSON = nil;
        NSUInteger convertedCount = 0;
        if ([records isKindOfClass:[NSArray class]]) {
            for (NSDictionary *record in records) {
                CFAbsoluteTime oneStart = CFAbsoluteTimeGetCurrent();
                DCMessage *message = [self messageFromPersistentRecord:record
                                                            channel:contextChannel];
                CFAbsoluteTime oneElapsed = CFAbsoluteTimeGetCurrent() - oneStart;
                if (oneElapsed > slowestConversion) {
                    slowestConversion = oneElapsed;
                    id candidateJSON = [record objectForKey:@"json"];
                    slowestJSON = [candidateJSON isKindOfClass:[NSDictionary class]]
                        ? candidateJSON : nil;
                }
                if (message) {
                    [window.messages addObject:message];
                    convertedCount++;
                }
            }
        }
        CFAbsoluteTime conversionElapsed = CFAbsoluteTimeGetCurrent() - conversionStart;
        if (window.messages.count == 0) {
            [self invalidateMessageWindowForChannel:channelSnowflake];
            return nil;
        }

        id value = [root objectForKey:@"atPresentTime"];
        if ([value respondsToSelector:@selector(boolValue)])
            window.atPresentTime = [value boolValue];
        value = [root objectForKey:@"hasMoreBefore"];
        if ([value respondsToSelector:@selector(boolValue)])
            window.hasMoreBefore = [value boolValue];
        value = [root objectForKey:@"hasMoreAfter"];
        if ([value respondsToSelector:@selector(boolValue)])
            window.hasMoreAfter = [value boolValue];
        value = [root objectForKey:@"savedContentOffsetY"];
        if ([value respondsToSelector:@selector(doubleValue)])
            window.savedContentOffsetY = [value doubleValue];
        value = [root objectForKey:@"hasSavedContentOffset"];
        if ([value respondsToSelector:@selector(boolValue)])
            window.hasSavedContentOffset = [value boolValue];

        if (trimmedRestore) {
            // The file may retain a deeper snapshot, but only the hot tail is
            // hydrated. Older history will come back through normal proximity
            // loading, so a saved pixel offset into the old 80-row window is no
            // longer meaningful.
            window.hasMoreBefore = YES;
            window.hasSavedContentOffset = NO;
            window.savedContentOffsetY = 0.0f;
        }

        CFAbsoluteTime restoreElapsed = CFAbsoluteTimeGetCurrent() - restoreStart;
        double averageMS = convertedCount
            ? (conversionElapsed * 1000.0 / (double)convertedCount)
            : 0.0;
        NSString *slowestID = [[slowestJSON objectForKey:@"id"] isKindOfClass:[NSString class]]
            ? [slowestJSON objectForKey:@"id"] : @"?";
        NSString *slowestContent = [[slowestJSON objectForKey:@"content"] isKindOfClass:[NSString class]]
            ? [slowestJSON objectForKey:@"content"] : @"";
        NSArray *slowestEmbeds = [[slowestJSON objectForKey:@"embeds"] isKindOfClass:[NSArray class]]
            ? [slowestJSON objectForKey:@"embeds"] : nil;
        NSArray *slowestAttachments = [[slowestJSON objectForKey:@"attachments"] isKindOfClass:[NSArray class]]
            ? [slowestJSON objectForKey:@"attachments"] : nil;
        NSArray *slowestStickers = [[slowestJSON objectForKey:@"sticker_items"] isKindOfClass:[NSArray class]]
            ? [slowestJSON objectForKey:@"sticker_items"] : nil;

        NSLog(@"[ColdStartPerf] Message cache detail %@ unarchive %.3fs, convert %.3fs (%lu/%lu hydrated, avg %.1fms, max %.1fms id %@ text %lu embeds %lu attachments %lu stickers %lu), bookkeeping %.3fs, total %.3fs",
              channelSnowflake,
              unarchiveElapsed,
              conversionElapsed,
              (unsigned long)convertedCount,
              (unsigned long)availableRecordCount,
              averageMS,
              slowestConversion * 1000.0,
              slowestID,
              (unsigned long)slowestContent.length,
              (unsigned long)slowestEmbeds.count,
              (unsigned long)slowestAttachments.count,
              (unsigned long)slowestStickers.count,
              MAX(0.0, restoreElapsed - unarchiveElapsed - conversionElapsed),
              restoreElapsed);

        return window;
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] Message window %@ corrupt, discarding: %@",
              channelSnowflake, e);
        [self invalidateMessageWindowForChannel:channelSnowflake];
        return nil;
    }
}

- (void)invalidateMessageWindowForChannel:(NSString *)channelSnowflake {
    NSString *path = [self messageWindowCachePathForChannel:channelSnowflake];
    if (!path) return;
    dispatch_async(self.cacheQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}

- (void)invalidateAllMessageWindows {
    NSString *directory = [self messageWindowCacheDirectory];
    dispatch_async(self.cacheQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:directory error:nil];
    });
}

// --- Last active screen ---

static NSString * const DCLastActiveChatChannelIDKey =
    @"DCLastActiveChatChannelID";

- (void)saveLastActiveChatChannelID:(NSString *)channelSnowflake {
    if (![channelSnowflake isKindOfClass:[NSString class]] ||
        channelSnowflake.length == 0) {
        [self clearLastActiveChatChannel];
        return;
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([[defaults objectForKey:DCLastActiveChatChannelIDKey] isEqual:channelSnowflake]) return;
    [defaults setObject:channelSnowflake forKey:DCLastActiveChatChannelIDKey];

    // Navigation changes are infrequent, so make this crash-safe rather than
    // waiting for the next background transition to flush NSUserDefaults.
    [defaults synchronize];
}

- (NSString *)loadLastActiveChatChannelID {
    id value = [[NSUserDefaults standardUserDefaults]
        objectForKey:DCLastActiveChatChannelIDKey];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

- (void)clearLastActiveChatChannel {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults removeObjectForKey:DCLastActiveChatChannelIDKey];
    [defaults synchronize];
}

static NSString * const DCLastSelectedGuildIDKey = @"DCLastSelectedGuildID";

- (void)saveLastSelectedGuildID:(NSString *)guildSnowflake {
    if (![guildSnowflake isKindOfClass:[NSString class]] || guildSnowflake.length == 0) {
        [self clearLastSelectedGuild];
        return;
    }

    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    id existing = [defaults objectForKey:DCLastSelectedGuildIDKey];
    if ([existing isKindOfClass:[NSString class]] &&
        [(NSString *)existing isEqualToString:guildSnowflake]) {
        return;
    }

    [defaults setObject:guildSnowflake forKey:DCLastSelectedGuildIDKey];
    [defaults synchronize];
}

- (NSString *)loadLastSelectedGuildID {
    id value = [[NSUserDefaults standardUserDefaults]
        objectForKey:DCLastSelectedGuildIDKey];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

- (void)clearLastSelectedGuild {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if (![defaults objectForKey:DCLastSelectedGuildIDKey]) return;
    [defaults removeObjectForKey:DCLastSelectedGuildIDKey];
    [defaults synchronize];
}

// --- Gateway resume checkpoint (disk-backed) ---

static const NSInteger DCGatewayCheckpointVersion = 1;

- (NSString *)gatewayCheckpointPath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    return [[paths objectAtIndex:0]
        stringByAppendingPathComponent:@"dc_gateway_checkpoint.archive"];
}

- (BOOL)writeGatewayCheckpointWithSessionID:(NSString *)sessionID
                                  resumeURL:(NSString *)resumeURL
                                   sequence:(NSInteger)sequence
                                     userID:(NSString *)userID
                                 generation:(NSUInteger)generation {
    @synchronized(self.gatewayCheckpointLock) {
        if (generation != self.checkpointGeneration) return NO;
        NSDictionary *root = @{
            @"version" : @(DCGatewayCheckpointVersion),
            @"sessionID" : sessionID,
            @"resumeURL" : resumeURL,
            @"sequence" : @(sequence),
            @"userID" : userID,
            @"savedAt" : [NSDate date]
        };
        return [self writeDurableArchive:root path:[self gatewayCheckpointPath] label:@"gateway checkpoint"];
    }
}

// Retire the previous cursor before changing any of its backing archives.
- (BOOL)beginGatewayCacheWriteForGeneration:(NSUInteger)generation {
    @synchronized(self.gatewayCheckpointLock) {
        if (generation != self.checkpointGeneration) return NO;
        NSString *path = [self gatewayCheckpointPath];
        NSFileManager *files = [NSFileManager defaultManager];
        if ([files fileExistsAtPath:path] && ![files removeItemAtPath:path error:nil]) {
            NSLog(@"[DCCacheManager] Could not retire previous gateway checkpoint");
            return NO;
        }
        return YES;
    }
}

- (BOOL)writeDurableArchive:(id)root path:(NSString *)path label:(NSString *)label {
    if (!root) return NO;
    CFTimeInterval started = DCPerfNow();
    BOOL success = NO;
    CFTimeInterval encodedAt = started;
    @autoreleasepool {
        @try {
            NSData *data = [NSKeyedArchiver archivedDataWithRootObject:root];
            encodedAt = DCPerfNow();
            success = [data writeToFile:path atomically:YES];
        }
        @catch (NSException *e) {
            NSLog(@"[DCCacheManager] %@ save failed: %@", label, e);
        }
    }
    if (!success) NSLog(@"[DCCacheManager] %@ save failed writing %@", label, path);
    CFTimeInterval finished = DCPerfNow();
    DCPerfLog(@"CachePerf", @"%@ disk save %.3fs (encode %.3fs write/cleanup %.3fs) success=%d",
              label, finished - started, encodedAt - started, finished - encodedAt, success);
    return success;
}

- (NSDictionary *)loadGatewayCheckpoint {
    @synchronized(self.gatewayCheckpointLock) {
        NSString *path = [self gatewayCheckpointPath];
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;

        @try {
            NSDictionary *root = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
            if (![root isKindOfClass:[NSDictionary class]]) {
                [self invalidateGatewayCheckpoint];
                return nil;
            }

            id version = [root objectForKey:@"version"];
            if (![version respondsToSelector:@selector(integerValue)] ||
                [version integerValue] != DCGatewayCheckpointVersion) {
                [self invalidateGatewayCheckpoint];
                return nil;
            }

            NSString *sessionID = [root objectForKey:@"sessionID"];
            NSString *resumeURL = [root objectForKey:@"resumeURL"];
            id sequence = [root objectForKey:@"sequence"];
            NSString *userID = [root objectForKey:@"userID"];
            if (![sessionID isKindOfClass:[NSString class]] || sessionID.length == 0 ||
                ![resumeURL isKindOfClass:[NSString class]] || resumeURL.length == 0 ||
                ![sequence respondsToSelector:@selector(integerValue)] ||
                [sequence integerValue] <= 0 ||
                ![userID isKindOfClass:[NSString class]] || userID.length == 0) {
                [self invalidateGatewayCheckpoint];
                return nil;
            }
            return root;
        }
        @catch (NSException *e) {
            NSLog(@"[DCCacheManager] Gateway checkpoint corrupt, discarding: %@", e);
            [self invalidateGatewayCheckpoint];
            return nil;
        }
    }
}

- (NSUInteger)gatewayCheckpointGeneration {
    @synchronized(self.gatewayCheckpointLock) {
        return self.checkpointGeneration;
    }
}

- (void)invalidateGatewayCheckpoint {
    NSString *path = [self gatewayCheckpointPath];
    // Reject older queued writes without waiting for unrelated cache archives.
    @synchronized(self.gatewayCheckpointLock) {
        self.checkpointGeneration++;
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

// --- Guild/structure cache (disk-backed) ---

- (NSString *)guildCachePath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *documents = [paths objectAtIndex:0];
    return [documents stringByAppendingPathComponent:@"dc_guild_cache.archive"];
}

- (NSString *)guildRecordsPath {
    return [[self guildCachePath] stringByAppendingString:@".records"];
}

- (NSArray *)decodeGuildManifest:(NSDictionary *)manifest {
    if (![manifest isKindOfClass:[NSDictionary class]] || ![[manifest objectForKey:@"version"] isEqual:@1]) return nil;
    NSArray *entries = [manifest objectForKey:@"entries"];
    if (![entries isKindOfClass:[NSArray class]] || !entries.count) return nil;
    NSMutableArray *guilds = [NSMutableArray arrayWithCapacity:entries.count];
    NSMutableSet *keys = [NSMutableSet set];
    for (NSDictionary *entry in entries) {
        @autoreleasepool {
            if (![entry isKindOfClass:[NSDictionary class]]) return nil;
            NSString *key = [entry objectForKey:@"key"];
            NSString *file = [entry objectForKey:@"file"];
            if (![key isKindOfClass:[NSString class]] || !key.length || [keys containsObject:key] ||
                !DCGuildCacheValidFilename(file)) return nil;
            id guild = [NSKeyedUnarchiver unarchiveObjectWithFile:[[self guildRecordsPath] stringByAppendingPathComponent:file]];
            if (![guild isKindOfClass:[DCGuild class]] || ![DCGuildCacheKey(guild) isEqualToString:key]) return nil;
            [keys addObject:key];
            [guilds addObject:guild];
        }
    }
    if (([[manifest objectForKey:@"recordFormat"] isEqual:@3] || [[manifest objectForKey:@"recordFormat"] isEqual:@4] || [[manifest objectForKey:@"recordFormat"] isEqual:@5])) {
        NSMutableSet *retained = [NSMutableSet set];
        for (DCGuild *guild in guilds) if (guild.emojiStore.fingerprint)
            [retained addObject:[guild.emojiStore.fingerprint stringByAppendingString:@".emoji"]];
        NSFileManager *files = [NSFileManager defaultManager];
        for (NSString *file in [files contentsOfDirectoryAtPath:[self guildRecordsPath] error:nil]) {
            if ([[file pathExtension] isEqualToString:@"emoji"] && ![retained containsObject:file])
                [files removeItemAtPath:[[self guildRecordsPath] stringByAppendingPathComponent:file] error:nil];
        }
    }
    return guilds;
}

- (BOOL)writeGuildRecords:(NSArray *)guilds accountID:(NSString *)accountID generation:(NSUInteger)generation {
    CFTimeInterval started = DCPerfNow();
    NSString *path = [self guildCachePath];
    NSString *directory = [self guildRecordsPath];
    NSFileManager *files = [NSFileManager defaultManager];
    NSMutableArray *created = [NSMutableArray array];
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:guilds.count];
    NSMutableDictionary *previous = [NSMutableDictionary dictionary];
    NSMutableSet *keys = [NSMutableSet set];
    BOOL success = NO;
    NSUInteger reused = 0;
    NSUInteger collectionsReused = 0;
    NSUInteger collectionsChecked = 0;
    CFTimeInterval fingerprintTime = 0;
    NSString *currentKey = nil;
    NSString *phase = @"manifest read";
    @try {
        // Legacy archives have no manifest. Avoid decoding their entire graph again.
        NSString *manifestPath = [directory stringByAppendingPathComponent:@"manifest.plist"];
        NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:manifestPath];
        if ([[old objectForKey:@"version"] isEqual:@1] && [[old objectForKey:@"fingerprintVersion"] isEqual:@7] && [[old objectForKey:@"recordFormat"] isEqual:@4] && [[old objectForKey:@"accountID"] isEqual:accountID]) {
            for (NSDictionary *entry in [old objectForKey:@"entries"]) {
                if ([entry isKindOfClass:[NSDictionary class]] && [[entry objectForKey:@"key"] isKindOfClass:[NSString class]])
                    [previous setObject:entry forKey:[entry objectForKey:@"key"]];
            }
        }
        if (![files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
        BOOL complete = YES;
        for (DCGuild *guild in guilds) {
            @autoreleasepool {
                if (generation != [self gatewayCheckpointGeneration]) { complete = NO; break; }
                phase = @"cache key";
                currentKey = nil;
                NSString *key = DCGuildCacheKey(guild);
                currentKey = key;
                if ([keys containsObject:key]) { complete = NO; break; }
                [keys addObject:key];
                phase = @"fingerprint";
                CFTimeInterval hashStarted = DCPerfNow();
                NSData *fingerprint = DCGuildFingerprint(guild, &collectionsReused);
                collectionsChecked += 2;
                fingerprintTime += DCPerfNow() - hashStarted;
                phase = @"record comparison";
                NSDictionary *entry = [previous objectForKey:key];
                NSString *file = [entry objectForKey:@"file"];
                if (DCGuildCacheValidFilename(file) && [fingerprint isEqual:[entry objectForKey:@"fingerprint"]] &&
                    [files fileExistsAtPath:[directory stringByAppendingPathComponent:file]]) {
                    [entries addObject:entry];
                    reused++;
                    continue;
                }
                phase = @"record write";
                CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
                NSString *identifier = CFBridgingRelease(CFUUIDCreateString(kCFAllocatorDefault, uuid));
                CFRelease(uuid);
                file = [identifier stringByAppendingString:@".archive"];
                NSString *recordPath = [directory stringByAppendingPathComponent:file];
                [created addObject:recordPath];
                if (![self writeDurableArchive:guild path:recordPath label:@"guild record"]) { complete = NO; break; }
                [entries addObject:@{@"key": key, @"file": file, @"fingerprint": fingerprint}];
            }
        }
        if (complete && entries.count == guilds.count && generation == [self gatewayCheckpointGeneration]) {
            phase = @"manifest publication";
            NSDictionary *manifest = @{@"version": @1, @"fingerprintVersion": @7, @"recordFormat": @4, @"accountID": accountID, @"entries": entries};
            // Publish the manifest last; old records remain intact until publication succeeds.
            success = [manifest writeToFile:manifestPath atomically:YES];
            if (success) {
                [files removeItemAtPath:path error:nil];
                NSMutableSet *retained = [NSMutableSet set];
                for (NSDictionary *entry in entries) [retained addObject:[entry objectForKey:@"file"]];
                for (NSString *file in [files contentsOfDirectoryAtPath:directory error:nil]) {
                    if (DCGuildCacheValidFilename(file) && ![retained containsObject:file])
                        [files removeItemAtPath:[directory stringByAppendingPathComponent:file] error:nil];
                }
            }
        }
    }
    @catch (NSException *exception) {
        NSLog(@"[DCCacheManager] Guild record save failed key=%@ phase=%@: %@", currentKey, phase, exception);
    }
    if (!success) for (NSString *file in created) [files removeItemAtPath:file error:nil];
    DCPerfLog(@"CachePerf", @"guild collection fingerprints %lu reused / %lu checked",
              (unsigned long)collectionsReused, (unsigned long)collectionsChecked);
    DCPerfLog(@"CachePerf", @"guild incremental %lu reused / %lu written fingerprint %.3fs total %.3fs success=%d",
              (unsigned long)reused, (unsigned long)created.count, fingerprintTime, DCPerfNow() - started, success);
    return success;
}

- (NSArray *)loadCachedGuilds {
    NSString *path = [self guildCachePath];
    NSString *manifestPath = [[self guildRecordsPath] stringByAppendingPathComponent:@"manifest.plist"];
    BOOL incremental = [[NSFileManager defaultManager] fileExistsAtPath:manifestPath];
    if (!incremental && ![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    @try {
        NSArray *guilds = nil;
        @autoreleasepool {
            CFAbsoluteTime readStart = CFAbsoluteTimeGetCurrent();
            NSData *data = [NSData dataWithContentsOfFile:incremental ? manifestPath : path];
            CFTimeInterval readTime = CFAbsoluteTimeGetCurrent() - readStart;
            if (!data) {
                NSLog(@"[GuildCachePerf] Could not read guild archive");
                if (incremental) [self invalidateGuildCache];
                return nil;
            }

            [DCChannel resetCompactOverwriteCacheStats];
            memset(DCGuildProfileCounts, 0, sizeof(DCGuildProfileCounts));
            memset(DCGuildProfileTimes, 0, sizeof(DCGuildProfileTimes));
            memset(DCGuildProfileStepTimes, 0, sizeof(DCGuildProfileStepTimes));
            CFAbsoluteTime decodeStart = CFAbsoluteTimeGetCurrent();
            DCGuildProfileThread = [NSThread currentThread];
            id decoded = nil;
            @try {
                if (incremental) {
                    NSDictionary *manifest = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:nil];
                    decoded = [self decodeGuildManifest:manifest];
                    if (!decoded) [NSException raise:NSInvalidArgumentException format:@"Invalid guild manifest or record"];
                    DCPerfLog(@"GuildCachePerf", @"guild incremental restored %lu records", (unsigned long)[decoded count]);
                } else {
                    decoded = [NSKeyedUnarchiver unarchiveObjectWithData:data];
                }
            }
            @finally {
                DCGuildProfileThread = nil;
                [DCChannel finishCompactOverwriteCacheDecode];
            }
            CFTimeInterval decodeTime = CFAbsoluteTimeGetCurrent() - decodeStart;
            NSLog(@"[GuildCachePerf] %@ %lu bytes read %.3fs decode %.3fs total %.3fs",
                  incremental ? @"manifest (record reads included in decode)" : @"archive",
                  (unsigned long)data.length, readTime, decodeTime,
                  readTime + decodeTime);
            NSLog(@"[GuildCachePerf] objects guild %lu/%.1fms channel %lu/%.1fms role %lu/%.1fms emoji %lu/%.1fms (inclusive)",
                  (unsigned long)DCGuildProfileCounts[DCCacheGuildObjectTypeGuild],
                  1000.0 * DCGuildProfileTimes[DCCacheGuildObjectTypeGuild],
                  (unsigned long)DCGuildProfileCounts[DCCacheGuildObjectTypeChannel],
                  1000.0 * DCGuildProfileTimes[DCCacheGuildObjectTypeChannel],
                  (unsigned long)DCGuildProfileCounts[DCCacheGuildObjectTypeRole],
                  1000.0 * DCGuildProfileTimes[DCCacheGuildObjectTypeRole],
                  (unsigned long)DCGuildProfileCounts[DCCacheGuildObjectTypeEmoji],
                  1000.0 * DCGuildProfileTimes[DCCacheGuildObjectTypeEmoji]);
            NSLog(@"[GuildCachePerf] nested channel lists %.1fms roles %.1fms emojis %.1fms channel overwrites %.1fms (inclusive)",
                  1000.0 * DCGuildProfileStepTimes[DCCacheGuildDecodeStepChannels],
                  1000.0 * DCGuildProfileStepTimes[DCCacheGuildDecodeStepRoles],
                  1000.0 * DCGuildProfileStepTimes[DCCacheGuildDecodeStepEmojis],
                  1000.0 * DCGuildProfileStepTimes[DCCacheGuildDecodeStepOverwrites]);
            NSUInteger compactChannels = 0, compactEntries = 0, compactBytes = 0;
            [DCChannel getCompactOverwriteCacheChannels:&compactChannels
                                                entries:&compactEntries
                                                  bytes:&compactBytes];
            NSLog(@"[GuildCachePerf] compact overwrites %lu channels, %lu entries, %lu bytes",
                  (unsigned long)compactChannels, (unsigned long)compactEntries,
                  (unsigned long)compactBytes);
            if ([decoded isKindOfClass:[NSArray class]]) guilds = decoded;
        }
        return guilds;
    }
    @catch (NSException *e) {
        DCGuildProfileThread = nil;
        NSLog(@"[DCCacheManager] Guild cache corrupt, discarding: %@", e);
        [self invalidateGuildCache];
        return nil;
    }
}

- (void)invalidateGuildCache {
    [self invalidateGatewayCheckpoint];
    NSString *path = [self guildCachePath];
    dispatch_sync(self.cacheQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:[self guildRecordsPath] error:nil];
    });
}

// --- Display Layout cache (disk-backed) ---

- (NSString *)displayLayoutCachePath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return [[paths objectAtIndex:0] stringByAppendingPathComponent:@"dc_layout_cache.archive"];
}

- (void)saveDisplayLayout:(NSArray *)displayGuilds {
    if (!displayGuilds.count) return;
    NSString *path = [self displayLayoutCachePath];
    @try {
        [NSKeyedArchiver archiveRootObject:displayGuilds toFile:path];
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] Layout cache save failed: %@", e);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    }
}

- (NSArray *)loadDisplayLayout {
    NSString *path = [self displayLayoutCachePath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    @try {
        return [NSKeyedUnarchiver unarchiveObjectWithFile:path];
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] Layout cache corrupt, discarding: %@", e);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return nil;
    }
}

- (void)invalidateDisplayLayout {
    NSString *path = [self displayLayoutCachePath];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}


// --- Folder composite cache (disk-backed derived UI asset) ---

- (NSString *)folderCompositeCacheDirectory {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSCachesDirectory, NSUserDomainMask, YES);
    NSString *base = [paths objectAtIndex:0];
    return [base stringByAppendingPathComponent:@"dc_folder_composites"];
}

- (NSString *)folderCompositePathForFolderID:(NSInteger)folderID {
    NSString *directory = [self folderCompositeCacheDirectory];
    return [directory stringByAppendingPathComponent:
        [NSString stringWithFormat:@"folder_%ld.archive", (long)folderID]];
}

- (UIImage *)cachedFolderCompositeForFolderID:(NSInteger)folderID
                                      cacheKey:(NSString *)cacheKey {
    if (![cacheKey isKindOfClass:[NSString class]] || cacheKey.length == 0)
        return nil;

    NSString *path = [self folderCompositePathForFolderID:folderID];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;

    @try {
        NSDictionary *record = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
        if (![record isKindOfClass:[NSDictionary class]]) return nil;
        NSString *storedKey = [record objectForKey:@"key"];
        NSData *pngData = [record objectForKey:@"png"];
        if (![storedKey isEqualToString:cacheKey] ||
            ![pngData isKindOfClass:[NSData class]]) return nil;

        return [UIImage imageWithData:pngData];
    }
    @catch (NSException *e) {
        DBGLOG(@"[FolderCache] Corrupt composite for folder %ld: %@",
               (long)folderID, e);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return nil;
    }
}

- (void)saveFolderComposite:(UIImage *)image
                forFolderID:(NSInteger)folderID
                   cacheKey:(NSString *)cacheKey {
    if (!image || !cacheKey.length) return;

    // Materialize PNG bytes on the caller while the UIImage is known-valid,
    // then serialize the tiny record behind the existing cache queue.
    NSData *pngData = UIImagePNGRepresentation(image);
    if (!pngData.length) return;
    NSString *directory = [self folderCompositeCacheDirectory];
    NSString *path = [self folderCompositePathForFolderID:folderID];
    NSDictionary *record = @{
        @"key" : cacheKey,
        @"png" : pngData
    };

    dispatch_async(self.cacheQueue, ^{
        @autoreleasepool {
            [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                      withIntermediateDirectories:YES
                                                       attributes:nil
                                                            error:nil];
            @try {
                [NSKeyedArchiver archiveRootObject:record toFile:path];
            }
            @catch (NSException *e) {
                DBGLOG(@"[FolderCache] Failed saving folder %ld: %@",
                       (long)folderID, e);
                [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
            }
        }
    });
}

- (void)invalidateFolderCompositeCache {
    NSString *directory = [self folderCompositeCacheDirectory];
    dispatch_async(self.cacheQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:directory error:nil];
    });
}

// --- User cache (disk-backed) ---

static const NSInteger DCUserCacheVersion = 1;

- (NSString *)userCachePath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    return [[paths objectAtIndex:0]
        stringByAppendingPathComponent:@"dc_users_cache.archive"];
}

- (NSDictionary *)persistentRecordForUser:(DCUser *)user {
    if (!user) return nil;
    @synchronized(user) {
        NSString *userID = [user.snowflake copy];
        if (!userID.length) return nil;
        NSMutableDictionary *record = [NSMutableDictionary dictionary];
        [record setObject:userID forKey:@"id"];
        NSString *username = [user.username copy];
        NSString *globalName = [user.globalName copy];
        NSString *nickname = [user.relationshipNickname copy];
        id avatar = [user.avatarID copy];
        id decoration = [user.avatarDecorationID copy];
        NSString *biography = [user.biography copy];
        if (username) [record setObject:username forKey:@"username"];
        if (globalName) [record setObject:globalName forKey:@"globalName"];
        if (nickname.length) [record setObject:nickname forKey:@"relationshipNickname"];
        if (avatar && avatar != [NSNull null]) [record setObject:avatar forKey:@"avatar"];
        if (decoration && decoration != [NSNull null]) [record setObject:decoration forKey:@"avatarDecoration"];
        if (biography) [record setObject:biography forKey:@"biography"];
        if (user.guildNicknames.count)
            [record setObject:DCCacheCopyValue(user.guildNicknames) forKey:@"guildNicknames"];
        if (user.guildAvatarIDs.count)
            [record setObject:DCCacheCopyValue(user.guildAvatarIDs) forKey:@"guildAvatarIDs"];
        if (user.guildAvatarDecorationIDs.count)
            [record setObject:DCCacheCopyValue(user.guildAvatarDecorationIDs) forKey:@"guildAvatarDecorationIDs"];
        if (user.guildRoleIDs.count)
            [record setObject:DCCacheCopyValue(user.guildRoleIDs) forKey:@"guildRoleIDs"];
        [record setObject:@(user.discriminator) forKey:@"discriminator"];
        [record setObject:@(user.status) forKey:@"status"];
        return [record copy];
    }
}

- (DCUser *)userFromPersistentRecord:(NSDictionary *)record {
    if (![record isKindOfClass:[NSDictionary class]]) return nil;

    NSString *snowflake = [record objectForKey:@"id"];
    if (![snowflake isKindOfClass:[NSString class]] || snowflake.length == 0)
        return nil;

    DCUser *user = [DCUser new];
    user.snowflake = snowflake;

    id value = [record objectForKey:@"username"];
    if ([value isKindOfClass:[NSString class]]) user.username = value;

    value = [record objectForKey:@"globalName"];
    if ([value isKindOfClass:[NSString class]]) user.globalName = value;

    value = [record objectForKey:@"relationshipNickname"];
    if ([value isKindOfClass:[NSString class]]) user.relationshipNickname = value;

    value = [record objectForKey:@"avatar"];
    if ([value isKindOfClass:[NSString class]]) user.avatarID = value;

    value = [record objectForKey:@"avatarDecoration"];
    if ([value isKindOfClass:[NSString class]]) user.avatarDecorationID = value;

    value = [record objectForKey:@"biography"];
    if ([value isKindOfClass:[NSString class]]) user.biography = value;

    value = [record objectForKey:@"guildNicknames"];
    if ([value isKindOfClass:[NSDictionary class]])
        user.guildNicknames = [value mutableCopy];
    else
        user.guildNicknames = [NSMutableDictionary dictionary];

    value = [record objectForKey:@"guildAvatarIDs"];
    if ([value isKindOfClass:[NSDictionary class]])
        user.guildAvatarIDs = [value mutableCopy];
    else
        user.guildAvatarIDs = [NSMutableDictionary dictionary];

    value = [record objectForKey:@"guildAvatarDecorationIDs"];
    if ([value isKindOfClass:[NSDictionary class]])
        user.guildAvatarDecorationIDs = [value mutableCopy];
    else
        user.guildAvatarDecorationIDs = [NSMutableDictionary dictionary];

    value = [record objectForKey:@"guildRoleIDs"];
    if ([value isKindOfClass:[NSDictionary class]])
        user.guildRoleIDs = [value mutableCopy];
    else
        user.guildRoleIDs = [NSMutableDictionary dictionary];

    value = [record objectForKey:@"discriminator"];
    if ([value respondsToSelector:@selector(integerValue)])
        user.discriminator = [value integerValue];

    // Preserve the last status that belonged to the durable Gateway baseline.
    // Older cache records do not contain this key and safely default offline.
    value = [record objectForKey:@"status"];
    if ([value respondsToSelector:@selector(integerValue)])
        user.status = (DCUserStatus)[value integerValue];
    else
        user.status = DCUserStatusOffline;
    return user;
}

- (NSDictionary *)userRecordsSnapshot:(NSDictionary *)users {
    NSMutableDictionary *records = [NSMutableDictionary dictionaryWithCapacity:users.count];
    for (NSString *snowflake in users) {
        @autoreleasepool {
            NSDictionary *record = [self persistentRecordForUser:[users objectForKey:snowflake]];
            if (record) [records setObject:record forKey:snowflake];
        }
    }
    return [records copy];
}

- (NSString *)userCacheDeltaPath {
    return [[self userCachePath] stringByAppendingString:@".delta"];
}

- (void)resetUserCacheComparison {
    self.userCacheComparisonEpoch++;
    self.lastSavedUserRecords = nil;
    self.userCacheBaseID = nil;
    self.userCacheAccountID = nil;
    self.userCacheChanges = nil;
    self.userCacheDeltaWrites = 0;
}

- (BOOL)writeUserRecords:(NSDictionary *)records accountID:(NSString *)accountID {
    if (!records.count || !accountID.length) return NO;
    NSString *path = [self userCachePath];
    NSString *deltaPath = [self userCacheDeltaPath];
    NSFileManager *files = [NSFileManager defaultManager];
    BOOL retainComparison = [[NSProcessInfo processInfo] physicalMemory] >= (512ULL * 1024ULL * 1024ULL) &&
        records.count <= 10000;
    NSDictionary *previous = self.lastSavedUserRecords;
    BOOL canIncrement = retainComparison && previous && self.userCacheBaseID.length &&
        [self.userCacheAccountID isEqualToString:accountID] && [files fileExistsAtPath:path] &&
        (!self.userCacheChanges.count || [files fileExistsAtPath:deltaPath]);
    CFTimeInterval comparisonStarted = DCPerfNow();
    NSMutableDictionary *changes = canIncrement ? [self.userCacheChanges mutableCopy] : nil;
    NSUInteger changed = 0, removed = 0;
    if (canIncrement) {
        for (NSString *key in records) {
            id record = [records objectForKey:key];
            if (![record isEqual:[previous objectForKey:key]]) {
                [changes setObject:record forKey:key];
                changed++;
            }
        }
        for (NSString *key in previous) {
            if (![records objectForKey:key]) {
                [changes setObject:[NSNull null] forKey:key];
                removed++;
            }
        }
    } else {
        changed = records.count;
    }
    BOOL unchanged = canIncrement && !changed && !removed;
    DCPerfLog(@"CachePerf", @"user comparison %lu users changed=%lu removed=%lu %.3fs%@",
              (unsigned long)records.count, (unsigned long)changed, (unsigned long)removed,
              DCPerfNow() - comparisonStarted, unchanged ? @" (skip archive)" : @"");
    if (unchanged) return YES;

    NSUInteger limit = MIN((NSUInteger)256, MAX((NSUInteger)1, records.count / 5));
    if (canIncrement && changes.count <= limit && self.userCacheDeltaWrites < 32) {
        NSDictionary *delta = @{@"version": @1, @"baseID": self.userCacheBaseID, @"changes": changes,
                                @"writes": @(self.userCacheDeltaWrites + 1)};
        BOOL success = [self writeDurableArchive:delta path:deltaPath label:@"user delta"];
        if (success) {
            self.lastSavedUserRecords = records;
            self.userCacheChanges = changes;
            self.userCacheDeltaWrites++;
        } else {
            [self resetUserCacheComparison];
        }
        DCPerfLog(@"CachePerf", @"user incremental %lu cumulative records / %lu writes success=%d",
                  (unsigned long)changes.count, (unsigned long)self.userCacheDeltaWrites, success);
        return success;
    }

    CFUUIDRef uuid = CFUUIDCreate(kCFAllocatorDefault);
    NSString *baseID = CFBridgingRelease(CFUUIDCreateString(kCFAllocatorDefault, uuid));
    CFRelease(uuid);
    NSDictionary *root = @{@"version": @(DCUserCacheVersion), @"users": records, @"baseID": baseID, @"accountID": accountID};
    NSString *label = [NSString stringWithFormat:@"user base (%lu users)", (unsigned long)records.count];
    BOOL success = [self writeDurableArchive:root path:path label:label];
    [self resetUserCacheComparison];
    if (success) {
        // A delta belonging to the old base cannot be applied to the new base.
        [files removeItemAtPath:deltaPath error:nil];
        if (retainComparison) {
            self.lastSavedUserRecords = records;
            self.userCacheBaseID = baseID;
            self.userCacheAccountID = accountID;
            self.userCacheChanges = @{};
        }
    }
    DCPerfLog(@"CachePerf", @"user incremental base rewrite success=%d", success);
    return success;
}

- (void)saveGatewayStateWithGuilds:(NSArray *)guilds
                         userInfo:(DCUserInfo *)userInfo
                            users:(NSDictionary *)users
                        sessionID:(NSString *)sessionID
                        resumeURL:(NSString *)resumeURL
                         sequence:(NSInteger)sequence
                       generation:(NSUInteger)generation
                       completion:(void (^)(BOOL success))completion {
    CFTimeInterval started = DCPerfNow();
    NSArray *guildSnapshot = nil;
    DCUserInfo *infoSnapshot = nil;
    NSDictionary *userRecords = nil;
    @try {
        guildSnapshot = DCCacheGuildSnapshot(guilds);
        infoSnapshot = DCCacheUserInfoSnapshot(userInfo);
        CFTimeInterval guildFinished = DCPerfNow();
        userRecords = [self userRecordsSnapshot:users];
        DCPerfLog(@"CachePerf", @"gateway snapshot guilds/info %.3fs users %.3fs total %.3fs",
                  guildFinished - started, DCPerfNow() - guildFinished, DCPerfNow() - started);
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] Gateway snapshot failed: %@", e);
        guildSnapshot = nil;
    }
    if (!guildSnapshot.count || !infoSnapshot.id.length || !userRecords.count ||
        !sessionID.length || !resumeURL.length || sequence <= 0) {
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
        return;
    }
    NSString *session = [sessionID copy];
    NSString *url = [resumeURL copy];
    NSString *userID = [infoSnapshot.id copy];
    CFTimeInterval queuedAt = DCPerfNow();
    dispatch_async(self.cacheQueue, ^{
        @autoreleasepool {
            CFTimeInterval diskStarted = DCPerfNow();
            BOOL success = [self beginGatewayCacheWriteForGeneration:generation];
            if (success) success = [self writeGuildRecords:guildSnapshot accountID:userID generation:generation];
            if (success && generation == [self gatewayCheckpointGeneration])
                success = [self writeDurableArchive:infoSnapshot path:[self userInfoCachePath] label:@"user info"];
            else success = NO;
            if (success && generation == [self gatewayCheckpointGeneration])
                success = [self writeUserRecords:userRecords accountID:userID];
            else success = NO;
            if (success) success = [self writeGatewayCheckpointWithSessionID:session resumeURL:url
                                                                    sequence:sequence userID:userID generation:generation];
            DCPerfLog(@"CachePerf", @"gateway persistence queue wait %.3fs disk %.3fs sequence %li success=%d",
                      diskStarted - queuedAt, DCPerfNow() - diskStarted, (long)sequence, success);
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(success); });
        }
    });
}

- (NSDictionary *)loadCachedUsers {
    return [self loadCachedUsersForAccountID:nil];
}

- (NSDictionary *)loadCachedUsersForAccountID:(NSString *)expectedAccountID {
    NSString *path = [self userCachePath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;

    NSUInteger generation = [self gatewayCheckpointGeneration];
    __block NSUInteger comparisonEpoch;
    dispatch_sync(self.cacheQueue, ^{ comparisonEpoch = self.userCacheComparisonEpoch; });
    CFTimeInterval started = DCPerfNow();
    @try {
        NSDictionary *root = [NSKeyedUnarchiver unarchiveObjectWithFile:path];
        if (![root isKindOfClass:[NSDictionary class]]) {
            [self invalidateUserCache];
            return nil;
        }

        NSNumber *version = [root objectForKey:@"version"];
        if (![version respondsToSelector:@selector(integerValue)] ||
            [version integerValue] != DCUserCacheVersion) {
            NSLog(@"[DCCacheManager] Unsupported user cache version %@, discarding", version);
            [self invalidateUserCache];
            return nil;
        }

        NSDictionary *records = [root objectForKey:@"users"];
        if (![records isKindOfClass:[NSDictionary class]]) return nil;

        NSString *baseID = [root objectForKey:@"baseID"];
        NSString *accountID = [root objectForKey:@"accountID"];
        if (expectedAccountID.length && ![expectedAccountID isEqual:accountID]) return nil;
        NSDictionary *restoredChanges = @{};
        NSUInteger restoredWrites = 0;
        NSString *deltaPath = [self userCacheDeltaPath];
        if ([baseID isKindOfClass:[NSString class]] && baseID.length &&
            [[NSFileManager defaultManager] fileExistsAtPath:deltaPath]) {
            NSDictionary *delta = [NSKeyedUnarchiver unarchiveObjectWithFile:deltaPath];
            if (![delta isKindOfClass:[NSDictionary class]] ||
                ![[delta objectForKey:@"baseID"] isKindOfClass:[NSString class]]) {
                [self invalidateUserCache];
                return nil;
            }
            if ([[delta objectForKey:@"baseID"] isEqualToString:baseID]) {
                NSDictionary *changes = [delta objectForKey:@"changes"];
                if (![[delta objectForKey:@"version"] isEqual:@1] ||
                    ![changes isKindOfClass:[NSDictionary class]]) {
                    [self invalidateUserCache];
                    return nil;
                }
                NSMutableDictionary *merged = [records mutableCopy];
                for (NSString *key in changes) {
                    id record = [changes objectForKey:key];
                    if (![key isKindOfClass:[NSString class]] ||
                        (record != [NSNull null] && (![record isKindOfClass:[NSDictionary class]] ||
                         ![[record objectForKey:@"id"] isEqual:key]))) {
                        [self invalidateUserCache];
                        return nil;
                    }
                    if (record == [NSNull null]) [merged removeObjectForKey:key];
                    else [merged setObject:record forKey:key];
                }
                records = merged;
                restoredChanges = changes;
                NSNumber *writes = [delta objectForKey:@"writes"];
                restoredWrites = [writes isKindOfClass:[NSNumber class]] &&
                    [writes integerValue] > 0 && [writes integerValue] <= 32 ? [writes unsignedIntegerValue] : 32;
                DCPerfLog(@"CachePerf", @"user incremental restored %lu delta records", (unsigned long)changes.count);
            }
        }

        CFTimeInterval decoded = DCPerfNow();
        NSMutableDictionary *users = [NSMutableDictionary dictionaryWithCapacity:records.count];
        for (NSString *snowflake in records) {
            DCUser *user = [self userFromPersistentRecord:[records objectForKey:snowflake]];
            if (user) [users setObject:user forKey:user.snowflake];
        }
        DCPerfLog(@"HydrationPerf", @"user archive %lu records decode %.3fs construct %.3fs", (unsigned long)users.count, decoded - started, DCPerfNow() - decoded);
        if (users.count == records.count && records.count && records.count <= 10000 &&
            [[NSProcessInfo processInfo] physicalMemory] >= (512ULL * 1024ULL * 1024ULL) &&
            [baseID isKindOfClass:[NSString class]] && baseID.length &&
            [accountID isKindOfClass:[NSString class]] && accountID.length) {
            NSDictionary *savedRecords = [records copy];
            dispatch_async(self.cacheQueue, ^{
                if (generation != [self gatewayCheckpointGeneration] ||
                    comparisonEpoch != self.userCacheComparisonEpoch || self.lastSavedUserRecords) return;
                self.lastSavedUserRecords = savedRecords;
                self.userCacheBaseID = baseID;
                self.userCacheAccountID = accountID;
                self.userCacheChanges = restoredChanges;
                self.userCacheDeltaWrites = restoredWrites;
                DCPerfLog(@"CachePerf", @"user comparison restored %lu records / %lu cumulative changes / %lu writes",
                          (unsigned long)savedRecords.count, (unsigned long)restoredChanges.count,
                          (unsigned long)restoredWrites);
            });
        }
        if (expectedAccountID.length && users.count != records.count) return nil;
        return users;
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] User cache corrupt, discarding: %@", e);
        [self invalidateUserCache];
        return nil;
    }
}

- (void)invalidateUserCache {
    [self invalidateGatewayCheckpoint];
    NSString *path = [self userCachePath];
    // Serialize invalidation behind any queued save so logout cannot leave a
    // just-written cache file behind.
    dispatch_sync(self.cacheQueue, ^{
        [self resetUserCacheComparison];
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:[self userCacheDeltaPath] error:nil];
    });
}

// --- User Info cache (disk-backed) ---

- (NSString *)userInfoCachePath {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES);
    return [[paths objectAtIndex:0]
        stringByAppendingPathComponent:@"dc_userinfo_cache.archive"];
}

- (void)saveUserInfo:(DCUserInfo *)userInfo {
    if (!userInfo) return;
    NSUInteger generation = [self gatewayCheckpointGeneration];
    DCUserInfo *snapshot = nil;
    @try {
        snapshot = DCCacheUserInfoSnapshot(userInfo);
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] User info snapshot failed: %@", e);
        return;
    }
    dispatch_async(self.cacheQueue, ^{
        @autoreleasepool {
            if ([self beginGatewayCacheWriteForGeneration:generation])
                [self writeDurableArchive:snapshot path:[self userInfoCachePath] label:@"user info"];
        }
    });
}

- (DCUserInfo *)loadCachedUserInfo {
    NSString *path = [self userInfoCachePath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return nil;
    @try {
        return [NSKeyedUnarchiver unarchiveObjectWithFile:path];
    }
    @catch (NSException *e) {
        NSLog(@"[DCCacheManager] UserInfo cache corrupt, discarding: %@", e);
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        return nil;
    }
}

- (void)invalidateUserInfoCache {
    [self invalidateGatewayCheckpoint];
    NSString *path = [self userInfoCachePath];
    dispatch_sync(self.cacheQueue, ^{
        [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    });
}
@end
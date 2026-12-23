//
//  DCGuild.m
//  Discord Classic
//
//  Created by bag.xml on 3/12/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

#import "DCGuild.h"
#import "DCCacheManager.h"
#import "DCChannel.h"
#import "DCRole.h"
#import "DCEmoji.h"
#import "DCEmojiStore.h"
#import "DCContentManager.h"

@interface DCLazyRoleMap : NSMutableDictionary
@property (nonatomic, strong) NSMutableDictionary *entries;
@end

@implementation DCLazyRoleMap
- (instancetype)init { if ((self = [super init])) self.entries = [NSMutableDictionary dictionary]; return self; }
- (NSUInteger)count { @synchronized(self) { return self.entries.count; } }
- (NSEnumerator *)keyEnumerator { @synchronized(self) { return [[self.entries allKeys] objectEnumerator]; } }
- (id)objectForKey:(id)key {
    @synchronized(self) {
        id value = [self.entries objectForKey:key];
        if (![value isKindOfClass:[NSDictionary class]]) return value;
        NSDictionary *record = value;
        DCRole *role = [DCRole new];
        role.snowflake = record[@"id"]; role.name = record[@"name"];
        role.iconID = record[@"icon"]; role.unicodeEmoji = record[@"emoji"];
        role.permissions = record[@"permissions"];
        role.color = [record[@"color"] integerValue]; role.position = [record[@"position"] integerValue];
        role.flags = [record[@"flags"] integerValue]; role.hoist = [record[@"hoist"] boolValue];
        role.managed = [record[@"managed"] boolValue]; role.mentionable = [record[@"mentionable"] boolValue];
        [role restoreMetadataRevision:record];
        [self.entries setObject:role forKey:key];
        return role;
    }
}
- (void)setObject:(id)object forKey:(id<NSCopying>)key { @synchronized(self) { [self.entries setObject:object forKey:key]; } }
- (void)removeObjectForKey:(id)key { @synchronized(self) { [self.entries removeObjectForKey:key]; } }
@end

static NSDictionary *DCRoleRecord(DCRole *role) {
    NSMutableDictionary *record = [NSMutableDictionary dictionaryWithDictionary:@{@"color": @(role.color), @"position": @(role.position), @"flags": @(role.flags), @"hoist": @(role.hoist), @"managed": @(role.managed), @"mentionable": @(role.mentionable)}];
    [record setValue:role.snowflake forKey:@"id"]; [record setValue:role.name forKey:@"name"];
    [record setValue:role.iconID forKey:@"icon"]; [record setValue:role.unicodeEmoji forKey:@"emoji"];
    [record setValue:role.permissions forKey:@"permissions"];
    for (NSString *key in [record allKeys]) if (record[key] == [NSNull null]) [record removeObjectForKey:key];
    return [record copy];
}

static NSMutableDictionary *DCDecodeGuildMetadata(id data, BOOL roles) {
    if (![data isKindOfClass:[NSData class]]) return nil;
    NSDictionary *records = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if (![records isKindOfClass:[NSDictionary class]]) return nil;
    NSMutableDictionary *objects = roles ? [DCLazyRoleMap new] : [NSMutableDictionary dictionaryWithCapacity:records.count];
    NSArray *strings = roles ? @[@"id", @"name", @"icon", @"emoji", @"permissions"] : @[@"id", @"name"];
    NSArray *numbers = roles ? @[@"color", @"position", @"flags", @"hoist", @"managed", @"mentionable"] : @[@"animated"];
    for (NSString *key in records) {
        @autoreleasepool {
            NSDictionary *record = [records objectForKey:key];
            if (![record isKindOfClass:[NSDictionary class]]) return nil;
            for (NSString *field in strings) {
                id value = [record objectForKey:field];
                if (value && ![value isKindOfClass:[NSString class]]) return nil;
            }
            for (NSString *field in numbers) {
                if (![[record objectForKey:field] isKindOfClass:[NSNumber class]]) return nil;
            }
            CFAbsoluteTime started = DCCacheGuildProfileBegin();
            if (roles) {
                [objects setObject:record forKey:key];
            } else {
                DCEmoji *emoji = [[DCEmoji alloc] init];
                emoji.snowflake = [record objectForKey:@"id"];
                emoji.name = [record objectForKey:@"name"];
                emoji.animated = [[record objectForKey:@"animated"] boolValue];
                [objects setObject:emoji forKey:key];
                DCCacheGuildProfileEnd(DCCacheGuildObjectTypeEmoji, started);
            }
        }
    }
    return objects;
}

static NSMutableDictionary *DCDecodeRoleRecords(id data) {
    if (![data isKindOfClass:[NSData class]]) return nil;
    id records = [NSPropertyListSerialization propertyListWithData:data
        options:NSPropertyListImmutable format:NULL error:NULL];
    if (![records isKindOfClass:[NSArray class]]) return nil;
    NSMutableDictionary *roles = [DCLazyRoleMap new];
    for (NSArray *record in records) {
        @autoreleasepool {
            if (![record isKindOfClass:[NSArray class]] || record.count != 9) return nil;
            NSString *roleID = [record objectAtIndex:0];
            if (![roleID isKindOfClass:[NSString class]] || !roleID.length || [((DCLazyRoleMap *)roles).entries objectForKey:roleID]) return nil;
            NSString *strings[4] = {nil, nil, nil, nil};
            for (NSUInteger index = 0; index < 4; index++) {
                id value = [record objectAtIndex:index + 1];
                if ([value isKindOfClass:[NSString class]]) strings[index] = value;
                else if (![value isKindOfClass:[NSArray class]] || [value count]) return nil;
            }
            for (NSUInteger index = 5; index < 9; index++)
                if (![[record objectAtIndex:index] isKindOfClass:[NSNumber class]]) return nil;
            NSUInteger attributes = [[record objectAtIndex:8] unsignedIntegerValue];
            if (attributes > 7) return nil;
            NSMutableDictionary *recordMap = [NSMutableDictionary dictionaryWithDictionary:@{@"id": roleID, @"color": record[5], @"position": record[6], @"flags": record[7], @"hoist": @((attributes & 1) != 0), @"managed": @((attributes & 2) != 0), @"mentionable": @((attributes & 4) != 0)}];
            NSArray *keys = @[@"name", @"icon", @"emoji", @"permissions"];
            for (NSUInteger i = 0; i < 4; i++) if (strings[i]) recordMap[keys[i]] = strings[i];
            [roles setObject:[recordMap copy] forKey:roleID];
        }
    }
    return roles;
}

@implementation DCGuild

static NSMutableDictionary *DCMetadataFingerprintState(NSMutableDictionary *previous, id revision) {
    @synchronized(previous) { if ([previous[@"revision"] isEqual:revision]) return previous; }
    return [NSMutableDictionary dictionaryWithObject:revision forKey:@"revision"];
}

- (void)refreshMetadataFingerprintStates {
    NSMutableArray *channels = [NSMutableArray arrayWithCapacity:self.channels.count];
    for (DCChannel *channel in [self channelsSnapshot]) [channels addObject:[channel metadataRevision]];
    self.channelFingerprintState = DCMetadataFingerprintState(self.channelFingerprintState, [channels copy]);
    NSDictionary *source = self.roles;
    if ([source isKindOfClass:[DCLazyRoleMap class]]) {
        @synchronized(source) { source = [((DCLazyRoleMap *)source).entries copy]; }
    }
    NSMutableDictionary *roles = [NSMutableDictionary dictionaryWithCapacity:source.count];
    for (NSString *key in source) {
        id value = source[key];
        roles[key] = [value isKindOfClass:[NSDictionary class]] ? value : [value metadataRevision];
    }
    self.roleFingerprintState = DCMetadataFingerprintState(self.roleFingerprintState, [roles copy]);
}

- (NSDictionary *)roleRecordsSnapshot {
    NSMutableDictionary *records = [NSMutableDictionary dictionaryWithCapacity:self.roles.count];
    NSDictionary *source = self.roles;
    if ([source isKindOfClass:[DCLazyRoleMap class]]) {
        @synchronized(source) { source = [((DCLazyRoleMap *)source).entries copy]; }
    }
    for (NSString *key in source) {
        id value = [source objectForKey:key];
        records[key] = [value isKindOfClass:[NSDictionary class]] ? value : DCRoleRecord(value);
    }
    return [records copy];
}
- (void)restoreRoleRecords:(NSDictionary *)records {
    DCLazyRoleMap *map = [DCLazyRoleMap new];
    [map.entries addEntriesFromDictionary:records];
    self.roles = map;
}

- (NSArray *)deferredEmojiIDs { return self.emojiStore.emojiIDs ?: @[]; }
- (NSMutableDictionary *)emojis { return [self.emojiStore allEmojis] ?: [NSMutableDictionary dictionary]; }
- (void)setEmojis:(NSMutableDictionary *)emojis { self.emojiStore = [DCEmojiStore storeWithObjects:emojis]; }

@synthesize icon = _icon;

- (id)init {
    self = [super init];
    if (self) {
        self.members = [NSMutableArray array];
    }
    return self;
}

- (void)setIcon:(UIImage *)icon {
    if (_icon == icon) return;
    _icon = icon;
    self.compositedIcon = icon ? [DCContentManager processedGuildIcon:icon] : nil;
    if (icon) [DCContentManager processedFolderMiniGuildIcon:icon];
}

- (NSString*)description {
    return [NSString
        stringWithFormat:
            @"[Guild] Snowflake: %@, Read: %d, Name: %@, Channels: %@",
            self.snowflake, self.unread, self.name, [self channelsSnapshot]];
}

- (void)checkIfRead {
    BOOL oldUnread;
    BOOL isUnread = NO;
    @synchronized (self) {
        oldUnread = self.unread;
        if (!self.muted || self.mentionCount > 0) {
            for (DCChannel *channel in self.channels) {
                if (channel.unread) {
                    isUnread = YES;
                    break;
                }
            }
        }
        self.unread = isUnread;
    }
    if (isUnread != oldUnread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter
                postNotificationName:@"RELOAD GUILD"
                              object:self];
        });
    }
}

- (NSInteger)mentionCount {
    NSInteger total = 0;
    @synchronized (self) {
        for (DCChannel *channel in self.channels) {
            total += channel.mentionCount;
        }
    }
    return total;
}

- (NSArray *)channelsSnapshot {
    @synchronized (self) {
        return [self.channels copy] ?: [NSArray array];
    }
}

#pragma mark - NSCoding

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.snowflake   forKey:@"snowflake"];
    [aCoder encodeObject:self.name        forKey:@"name"];
    [aCoder encodeObject:self.ownerID     forKey:@"ownerID"];
    [aCoder encodeInteger:self.memberCount forKey:@"memberCount"];
    [aCoder encodeBool:self.muted         forKey:@"muted"];
    NSMutableArray *channelsToEncode;
    @synchronized (self) {
        channelsToEncode = [self.channels mutableCopy];
    }
    NSMutableArray *records = [NSMutableArray arrayWithCapacity:channelsToEncode.count];
    BOOL compactChannels = YES;
    for (DCChannel *channel in channelsToEncode) {
        NSArray *record = [channel compactCacheRecord];
        if (!record) { compactChannels = NO; break; }
        [records addObject:record];
    }
    NSData *channelData = compactChannels ? [NSPropertyListSerialization dataWithPropertyList:records
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL] : nil;
    if (channelData) [aCoder encodeObject:channelData forKey:@"channelsCompactV1"];
    else [aCoder encodeObject:channelsToEncode forKey:@"channels"];
    NSData *rolesData = [NSPropertyListSerialization dataWithPropertyList:[self roleRecordsSnapshot] format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (rolesData) [aCoder encodeObject:rolesData forKey:@"rolesCompactV1"];
    else [aCoder encodeObject:self.roles forKey:@"roles"];
    [aCoder encodeObject:self.userRoles   forKey:@"userRoles"];
    if (self.emojiStore) {
        NSDictionary *reference = [self.emojiStore durableReference];
        if (!reference) [NSException raise:NSInternalInconsistencyException format:@"Emoji record write failed"];
        [aCoder encodeObject:reference forKey:@"emojiStoreV1"];
    }
    [aCoder encodeObject:self.iconID      forKey:@"iconID"];
    [aCoder encodeObject:self.iconURL     forKey:@"iconURL"];
    [aCoder encodeObject:self.bannerID    forKey:@"bannerID"];
    @synchronized(self.channelFingerprintState) {
        [aCoder encodeObject:self.channelFingerprintState[@"digest"] forKey:@"channelFingerprintV1"];
    }
    @synchronized(self.roleFingerprintState) {
        [aCoder encodeObject:self.roleFingerprintState[@"digest"] forKey:@"roleFingerprintV1"];
    }
}

- (id)initWithCoder:(NSCoder *)aDecoder {
    CFAbsoluteTime decodeStart = DCCacheGuildProfileBegin();
    self = [super init];
    if (self) {
        self.snowflake   = [aDecoder decodeObjectForKey:@"snowflake"];
        self.name        = [aDecoder decodeObjectForKey:@"name"];
        self.ownerID     = [aDecoder decodeObjectForKey:@"ownerID"];
        self.memberCount = [aDecoder decodeIntegerForKey:@"memberCount"];
        self.muted       = [aDecoder decodeBoolForKey:@"muted"];
        CFAbsoluteTime stepStart = DCCacheGuildProfileBegin();
        id channelData = [aDecoder decodeObjectForKey:@"channelsCompactV1"];
        if (channelData) {
            if (![channelData isKindOfClass:[NSData class]])
                [NSException raise:NSInvalidArgumentException format:@"Invalid compact channel data"];
            id records = [NSPropertyListSerialization propertyListWithData:channelData
                options:NSPropertyListImmutable format:NULL error:NULL];
            if (![records isKindOfClass:[NSArray class]])
                [NSException raise:NSInvalidArgumentException format:@"Invalid compact channel records"];
            self.channels = [NSMutableArray arrayWithCapacity:[records count]];
            for (NSArray *record in records) {
                @autoreleasepool {
                    DCChannel *channel = [[DCChannel alloc] initWithCompactCacheRecord:record];
                    if (!channel) [NSException raise:NSInvalidArgumentException format:@"Invalid compact channel record"];
                    [self.channels addObject:channel];
                }
            }
        } else {
            id cachedChannels = [aDecoder decodeObjectForKey:@"channels"];
            if ([cachedChannels isKindOfClass:[NSMutableArray class]]) {
                self.channels = cachedChannels;
            } else if ([cachedChannels isKindOfClass:[NSArray class]]) {
                self.channels = [cachedChannels mutableCopy];
            } else {
                self.channels = [NSMutableArray array];
            }
        }
        DCCacheGuildProfileStep(DCCacheGuildDecodeStepChannels, stepStart);

        stepStart = DCCacheGuildProfileBegin();
        id roleRecords = [aDecoder decodeObjectForKey:@"rolesCompactV2"];
        id rolesData = roleRecords ? nil : [aDecoder decodeObjectForKey:@"rolesCompactV1"];
        if (roleRecords) {
            self.roles = DCDecodeRoleRecords(roleRecords);
            if (!self.roles) [NSException raise:NSInvalidArgumentException format:@"Invalid role records"];
        } else if (rolesData) {
            self.roles = DCDecodeGuildMetadata(rolesData, YES);
            if (!self.roles) [NSException raise:NSInvalidArgumentException format:@"Invalid compact guild roles"];
        } else {
            id cachedRoles = [aDecoder decodeObjectForKey:@"roles"];
            self.roles = [cachedRoles isKindOfClass:[NSMutableDictionary class]]
                ? cachedRoles : [cachedRoles mutableCopy];
        }
        DCCacheGuildProfileStep(DCCacheGuildDecodeStepRoles, stepStart);

        id cachedUserRoles = [aDecoder decodeObjectForKey:@"userRoles"];
        self.userRoles = [cachedUserRoles isKindOfClass:[NSMutableArray class]]
            ? cachedUserRoles : [cachedUserRoles mutableCopy];

        stepStart = DCCacheGuildProfileBegin();
        id reference = [aDecoder decodeObjectForKey:@"emojiStoreV1"];
        id emojisData = [aDecoder decodeObjectForKey:@"emojisCompactV1"];
        if (reference) {
            self.emojiStore = [DCEmojiStore storeWithReference:reference];
            if (!self.emojiStore) [NSException raise:NSInvalidArgumentException format:@"Missing emoji record"];
        } else if (emojisData) {
            self.emojiStore = [DCEmojiStore storeWithLegacyData:emojisData];
            if (!self.emojiStore) [NSException raise:NSInvalidArgumentException format:@"Invalid legacy emoji record"];
        } else {
            self.emojis = [aDecoder decodeObjectForKey:@"emojis"];
        }
        DCCacheGuildProfileStep(DCCacheGuildDecodeStepEmojis, stepStart);
        self.iconID    = [aDecoder decodeObjectForKey:@"iconID"];
        self.iconURL   = [aDecoder decodeObjectForKey:@"iconURL"];
        self.bannerID  = [aDecoder decodeObjectForKey:@"bannerID"];

        // Migrate pre-hash caches. The old archive retained the hash-bearing
        // CDN URL but not the hash as a first-class field. Recover it once so
        // the first GUILD_UPDATE after upgrading does not falsely look like an
        // icon change.
        if (!self.iconID.length && self.iconURL.length) {
            NSURL *url = [NSURL URLWithString:self.iconURL];
            NSString *filename = [[url path] lastPathComponent];
            NSString *hash = [filename stringByDeletingPathExtension];
            if (hash.length) self.iconID = hash;
        }

        // Full member lists remain live/lazy state. Roles, the signed-in user's
        // role set, and emoji metadata are durable because a successful cold
        // Gateway RESUME does not send another READY to repopulate them.
        self.members = [NSMutableArray array];
        if (!self.roles) self.roles = [NSMutableDictionary dictionary];
        if (!self.userRoles) self.userRoles = [NSMutableArray array];
        NSData *channelDigest = [aDecoder decodeObjectForKey:@"channelFingerprintV1"];
        NSData *roleDigest = [aDecoder decodeObjectForKey:@"roleFingerprintV1"];
        if (([channelDigest isKindOfClass:[NSData class]] && channelDigest.length == 32) ||
            ([roleDigest isKindOfClass:[NSData class]] && roleDigest.length == 32)) {
            [self refreshMetadataFingerprintStates];
            if ([channelDigest isKindOfClass:[NSData class]] && channelDigest.length == 32)
                self.channelFingerprintState[@"digest"] = channelDigest;
            if ([roleDigest isKindOfClass:[NSData class]] && roleDigest.length == 32)
                self.roleFingerprintState[@"digest"] = roleDigest;
        }

    }
    DCCacheGuildProfileEnd(DCCacheGuildObjectTypeGuild, decodeStart);
    return self;
}

@end

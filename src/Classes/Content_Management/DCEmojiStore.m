//
//  DCEmojiStore.m
//  Discord Classic
//
//  Created by Ayeris on 12/21/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import "DCEmojiStore.h"
#import "DCEmoji.h"
#import <CommonCrypto/CommonDigest.h>

@interface DCEmojiStore ()
@property (nonatomic, readwrite) NSArray *emojiIDs;
@property (nonatomic, readwrite) NSString *fingerprint;
@property (nonatomic, strong) NSData *pendingData;

@end

@implementation DCEmojiStore
+ (NSString *)directory {
    NSString *documents = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) objectAtIndex:0];
    return [documents stringByAppendingPathComponent:@"dc_guild_cache.archive.records"];
}
+ (NSString *)digest:(NSData *)data {
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, bytes);
    NSMutableString *result = [NSMutableString stringWithCapacity:64];
    for (NSUInteger i = 0; i < sizeof(bytes); i++) [result appendFormat:@"%02x", bytes[i]];
    return result;
}
+ (instancetype)storeWithJSON:(NSArray *)json {
    NSMutableDictionary *records = [NSMutableDictionary dictionary];
    for (id item in json) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *key = [item objectForKey:@"id"];
        if (![key isKindOfClass:[NSString class]] || !key.length) continue;
        id name = [item objectForKey:@"name"];
        id animated = [item objectForKey:@"animated"];
        [records setObject:@[key, [name isKindOfClass:[NSString class]] ? name : @"", @([animated respondsToSelector:@selector(boolValue)] && [animated boolValue])] forKey:key];
    }
    NSArray *ids = [[records allKeys] sortedArrayUsingSelector:@selector(compare:)];
    NSArray *rows = [records objectsForKeys:ids notFoundMarker:[NSNull null]];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:rows format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (!data) return nil;
    DCEmojiStore *store = [self new];
    store.emojiIDs = ids;
    store.fingerprint = [self digest:data];
    store.pendingData = data;
    return store;
}
+ (instancetype)storeWithObjects:(NSDictionary *)objects {
    NSMutableArray *rows = [NSMutableArray array];
    for (DCEmoji *emoji in [objects allValues]) {
        if (emoji.snowflake.length) [rows addObject:@{@"id":emoji.snowflake, @"name":emoji.name ?: @"", @"animated":@(emoji.animated)}];
    }
    return [self storeWithJSON:rows];
}
+ (instancetype)storeWithLegacyData:(NSData *)data {
    id records = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if (![records isKindOfClass:[NSDictionary class]]) return nil;
    return [self storeWithJSON:[records allValues]];
}
+ (instancetype)storeWithReference:(NSDictionary *)reference {
    if (![reference isKindOfClass:[NSDictionary class]]) return nil;
    NSString *digest = [reference objectForKey:@"digest"];
    NSArray *ids = [reference objectForKey:@"ids"];
    if (![digest isKindOfClass:[NSString class]] || digest.length != 64 || [digest rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location != NSNotFound || ![ids isKindOfClass:[NSArray class]]) return nil;
    for (id key in ids) if (![key isKindOfClass:[NSString class]]) return nil;
    DCEmojiStore *store = [self new];
    store.fingerprint = digest;
    store.emojiIDs = ids;
    if (![[NSFileManager defaultManager] fileExistsAtPath:[store path]]) return nil;
    return store;
}
- (NSString *)path {
    return [[[self class] directory] stringByAppendingPathComponent:[self.fingerprint stringByAppendingString:@".emoji"]];
}
- (NSDictionary *)durableReference {
    NSData *pending;
    @synchronized (self) { pending = self.pendingData; }
    if (pending) {
        if (![[NSFileManager defaultManager] createDirectoryAtPath:[[self class] directory] withIntermediateDirectories:YES attributes:nil error:NULL] || ![pending writeToFile:[self path] atomically:YES]) return nil;
        @synchronized (self) { if (self.pendingData == pending) self.pendingData = nil; }
        NSLog(@"[EmojiStore] persisted %lu records", (unsigned long)self.emojiIDs.count);
    }
    if (![[NSFileManager defaultManager] fileExistsAtPath:[self path]]) return nil;
    return @{@"digest":self.fingerprint, @"ids":self.emojiIDs};
}
- (NSArray *)rows {
    static NSCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSCache new]; cache.totalCostLimit = 512 * 1024; });
    NSArray *rows = [cache objectForKey:self.fingerprint];
    if (rows) return rows;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSData *pending;
    @synchronized (self) { pending = self.pendingData; }
    NSData *data = pending ?: [NSData dataWithContentsOfFile:[self path]];
    if (!data || ![[[self class] digest:data] isEqualToString:self.fingerprint]) return nil;
    rows = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    if (![rows isKindOfClass:[NSArray class]]) return nil;
    for (id row in rows) {
        if (![row isKindOfClass:[NSArray class]] || [row count] != 3 || ![[row objectAtIndex:0] isKindOfClass:[NSString class]] || ![[row objectAtIndex:1] isKindOfClass:[NSString class]] || ![[row objectAtIndex:2] isKindOfClass:[NSNumber class]]) return nil;
    }
    [cache setObject:rows forKey:self.fingerprint cost:data.length + rows.count * 160];
    NSLog(@"[EmojiStore] loaded %lu records (%@) %.1fms main=%d", (unsigned long)rows.count, pending ? @"memory" : @"disk", (CFAbsoluteTimeGetCurrent() - started) * 1000, [NSThread isMainThread]);
    return rows;
}
- (DCEmoji *)emojiFromRow:(NSArray *)row {
    DCEmoji *emoji = [DCEmoji new];
    emoji.snowflake = [row objectAtIndex:0];
    emoji.name = [row objectAtIndex:1];
    emoji.animated = [[row objectAtIndex:2] boolValue];
    return emoji;
}
- (DCEmoji *)emojiForID:(NSString *)emojiID {
    for (NSArray *row in [self rows]) if ([[row objectAtIndex:0] isEqualToString:emojiID]) return [self emojiFromRow:row];
    return nil;
}
- (DCEmoji *)emojiNamed:(NSString *)name {
    for (NSArray *row in [self rows]) if ([[row objectAtIndex:1] isEqualToString:name]) return [self emojiFromRow:row];
    return nil;
}
- (NSMutableDictionary *)allEmojis {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSArray *row in [self rows]) [result setObject:[self emojiFromRow:row] forKey:[row objectAtIndex:0]];
    return result;
}
@end

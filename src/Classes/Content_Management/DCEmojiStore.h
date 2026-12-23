//
//  DCEmojiStore.h
//  Discord Classic
//
//  Created by Ayeris on 12/21/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import <Foundation/Foundation.h>
@class DCEmoji;
@interface DCEmojiStore : NSObject
@property (nonatomic, readonly) NSArray *emojiIDs;
@property (nonatomic, readonly) NSString *fingerprint;
+ (instancetype)storeWithJSON:(NSArray *)json;
+ (instancetype)storeWithObjects:(NSDictionary *)objects;
+ (instancetype)storeWithLegacyData:(NSData *)data;
+ (instancetype)storeWithReference:(NSDictionary *)reference;
- (NSDictionary *)durableReference;
- (DCEmoji *)emojiForID:(NSString *)emojiID;
- (DCEmoji *)emojiNamed:(NSString *)name;
- (NSMutableDictionary *)allEmojis;
@end

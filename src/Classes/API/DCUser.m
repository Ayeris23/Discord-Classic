//
//  DCUser.m
//  Discord Classic
//
//  Created by Trevir on 11/17/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

#import "DCUser.h"
#import "DCInterfaceStyle.h"
#import "DCGuild.h"

@implementation DCUser

- (id)init {
    self = [super init];
    if (self) {
        _status = DCUserStatusOffline;
        _guildNicknames = [NSMutableDictionary dictionary];
        _guildAvatarIDs = [NSMutableDictionary dictionary];
        _guildAvatarDecorationIDs = [NSMutableDictionary dictionary];
        _guildRoleIDs = [NSMutableDictionary dictionary];
    }
    return self;
}

+ (NSArray *)defaultAvatars {
    static NSArray *_defaultAvatars;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        _defaultAvatars = @[
            [DCInterfaceStyle defaultAvatarImageAtIndex:0],
            [DCInterfaceStyle defaultAvatarImageAtIndex:1],
            [DCInterfaceStyle defaultAvatarImageAtIndex:2],
            [DCInterfaceStyle defaultAvatarImageAtIndex:3],
            [DCInterfaceStyle defaultAvatarImageAtIndex:4],
            [DCInterfaceStyle defaultAvatarImageAtIndex:5],
        ];
    });
    return _defaultAvatars;
}

+ (DCUserStatus)statusFromString:(NSString *)statusString {
    if ([statusString isEqualToString:@"online"]) {
        return DCUserStatusOnline;
    } else if ([statusString isEqualToString:@"idle"]) {
        return DCUserStatusIdle;
    } else if ([statusString isEqualToString:@"dnd"]) {
        return DCUserStatusDoNotDisturb;
    } else {
        return DCUserStatusOffline;
    }
}

+ (NSString *)stringFromStatus:(DCUserStatus)status {
    switch (status) {
        case DCUserStatusOnline:
            return @"online";
        case DCUserStatusIdle:
            return @"idle";
        case DCUserStatusDoNotDisturb:
            return @"dnd";
        case DCUserStatusOffline:
        default:
            return @"offline";
    }
}

- (NSString *)description {
    return [NSString
        stringWithFormat:@"[User] Snowflake: %@, Username: %@, Display name %@",
                         self.snowflake, self.username, self.globalName];
}

- (NSString *)displayName {
    NSString *nickname = self.relationshipNickname;
    if (nickname.length) return nickname;
    NSString *globalName = self.globalName;
    if (globalName.length) return globalName;
    return self.username;
}

- (NSString *)displayNameInGuild:(DCGuild *)guild {
    if (guild && self.guildNicknames) {
        NSString *nick = self.guildNicknames[guild.snowflake];
        if (nick && nick.length > 0) {
            return nick;
        }
    }
    return [self displayName];
}
@end

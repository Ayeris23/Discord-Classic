//
//  DCChannel.h
//  Discord Classic
//
//  Created by bag.xml on 3/12/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

/*DCChannel is a representation of a Discord API Channel object.
 Its easier to work with than raw JSON data and has some handy
 built in functions*/

#import "DCTools.h"
#import <Foundation/Foundation.h>
#import "DCGuild.h"
#import "DCMessage.h"

extern NSString * const DCChannelMentionCountDidChangeNotification;
extern NSComparisonResult DCCompareMessageIDs(id left, id right);

typedef void (^DCAttachmentUploadProgressBlock)(CGFloat progress);
typedef void (^DCAttachmentUploadCompletionBlock)(NSString *messageSnowflake, NSError *error);

typedef NS_ENUM(NSInteger, DCChannelType) {
    DCChannelTypeGuildText          = 0,  // A text channel within a server
    DCChannelTypeDM                 = 1,  // A direct message between users
    DCChannelTypeGuildVoice         = 2,  // A voice channel within a server
    DCChannelTypeGroupDM            = 3,  // A direct message between multiple users
    DCChannelTypeGuildCategory      = 4,  // An organizational category that contains up to 50 channels
    DCChannelTypeGuildAnnouncement  = 5,  // A channel that users can follow and crosspost into their own server (formerly news channels)
    DCChannelTypeAnnouncementThread = 10, // A temporary sub-channel within a GUILD_ANNOUNCEMENT channel
    DCChannelTypePublicThread       = 11, // A temporary sub-channel within a GUILD_TEXT or GUILD_FORUM channel
    DCChannelTypePrivateThread      = 12, // A temporary sub-channel within a GUILD_TEXT channel that is only viewable by those invited and those with the MANAGE_THREADS permission
    DCChannelTypeGuildStageVoice    = 13, // A voice channel for hosting events with an audience
    DCChannelTypeGuildDirectory     = 14, // The channel in a hub containing the listed servers
    DCChannelTypeGuildForum         = 15, // Channel that can only contain threads
    DCChannelTypeGuildMedia         = 16, // Channel that can only contain threads, similar to GUILD_FORUM channels
};

@interface DCChannel : NSObject<NSURLConnectionDelegate, NSCoding>
@property (strong, nonatomic) DCSnowflake* snowflake;
// parent category (for channels) or id of text channel (for threads)
@property (strong, nonatomic) DCSnowflake* parentID;
@property (strong, atomic) NSString* name;
@property (strong, nonatomic) DCSnowflake* lastMessageId;
@property (strong, nonatomic) DCSnowflake* lastReadMessageId;
// Runtime activity watermarks; not part of the durable channel archive.
@property (copy, nonatomic) NSString *lastGatewayActivityMessageID;
@property (copy, nonatomic) NSString *retrievedActivityMessageID;
@property (assign, nonatomic) NSUInteger retrievedActivityGeneration;
// Icon for a DM
@property (strong, nonatomic) UIImage* icon;
// Durable CDN hash for group-DM/channel icons. Runtime UIImage stays memory-only.
@property (strong, nonatomic) NSString* iconID;
@property (assign, nonatomic) BOOL unread;
@property (nonatomic) NSInteger mentionCount;
@property (assign, nonatomic) BOOL muted;
@property (assign, nonatomic) BOOL readable;
@property (assign, nonatomic) BOOL writeable;
@property (strong, nonatomic) NSArray *permissionOverwrites;
- (void)copyPermissionOverwritesToChannel:(DCChannel *)channel;
- (id)permissionOverwriteCacheValue;
- (NSArray *)compactCacheRecord;
- (id)initWithCompactCacheRecord:(NSArray *)record;
@property (assign, nonatomic) enum DCChannelType type;
@property (assign, nonatomic) NSInteger position;
// Canonical DCUser objects participating in a DM/group DM (excluding self).
@property (strong, atomic) NSMutableArray* recipients;
// Durable relationship keys used to relink recipients after a cold launch.
@property (strong, atomic) NSArray* recipientIDs;
@property (weak, nonatomic) DCGuild* parentGuild;
// Holds NSDictionary* of Users
@property (strong, atomic) NSArray* users;

- (void)refreshUnreadState;
- (void)checkIfRead;
- (void)sendTypingIndicator;
- (void)sendMessage:(NSString*)message referencingMessage:(DCMessage*)referencedMessage disablePing:(BOOL)disablePing;
- (void)editMessage:(DCMessage*)message withContent:(NSString*)content;
- (void)deleteMessage:(DCMessage *)message;
- (void)ackMessage:(NSString*)message;
- (void)updateMuteState:(BOOL)muted duration:(NSInteger)durationSeconds;
- (void)sendImage:(UIImage*)image mimeType:(NSString*)type;
- (void)sendImage:(UIImage*)image
         mimeType:(NSString*)type
         progress:(DCAttachmentUploadProgressBlock)progress
       completion:(DCAttachmentUploadCompletionBlock)completion;
- (void)sendData:(NSData*)data mimeType:(NSString*)type;
- (void)sendData:(NSData*)data
        mimeType:(NSString*)type
        progress:(DCAttachmentUploadProgressBlock)progress
      completion:(DCAttachmentUploadCompletionBlock)completion;
- (void)sendVideo:(NSURL*)videoURL mimeType:(NSString*)type;
- (void)sendVideo:(NSURL*)videoURL
         mimeType:(NSString*)type
         progress:(DCAttachmentUploadProgressBlock)progress
       completion:(DCAttachmentUploadCompletionBlock)completion;
- (void)sendTemporaryFileURLs:(NSArray*)fileURLs
           mimeTypes:(NSArray*)mimeTypes
           filenames:(NSArray*)filenames
            progress:(DCAttachmentUploadProgressBlock)progress
          completion:(DCAttachmentUploadCompletionBlock)completion;
- (void)sendTemporaryFileURLs:(NSArray*)fileURLs
           mimeTypes:(NSArray*)mimeTypes
           filenames:(NSArray*)filenames
             content:(NSString*)content
  referencingMessage:(DCMessage*)referencedMessage
         disablePing:(BOOL)disablePing
            progress:(DCAttachmentUploadProgressBlock)progress
          completion:(DCAttachmentUploadCompletionBlock)completion;
- (NSArray*)getMessages:(int)numberOfMessages beforeMessage:(DCMessage*)message;
- (NSArray*)getMessages:(int)numberOfMessages afterMessage:(DCMessage*)message;
- (NSArray *)getMessages:(int)numberOfMessages aroundMessageID:(NSString *)messageID;
+ (NSData *)packedOverwritesForArray:(NSArray *)overwrites;
+ (NSData *)packedOverwritesForArray:(NSArray *)overwrites reusingData:(NSData *)cachedData;
- (NSData *)packedOverwriteSnapshot;
- (void)applyPreparedOverwrites:(NSArray *)overwrites packedData:(NSData *)packedData;
- (id)metadataRevision;
@end

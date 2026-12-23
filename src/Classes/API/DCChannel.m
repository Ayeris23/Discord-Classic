//
//  DCChannel.m
//  Discord Classic
//
//  Created by bag.xml on 3/12/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

#import "DCChannel.h"
#import "DCCacheManager.h"
#include <objc/NSObjCRuntime.h>
#include <CoreFoundation/CFBase.h>
#include <stdint.h>
#include <string.h>
#include <Foundation/Foundation.h>
#include "DCChatViewController.h"
#include "DCMessage.h"
#import "DCServerCommunicator.h"
#import "DCTools.h"
#import "NSString+Emojize.h"

@interface DCAttachmentUploadConnection : NSObject <NSURLConnectionDataDelegate>
@property (nonatomic, strong) NSURLConnection *connection;
@property (nonatomic, strong) NSHTTPURLResponse *response;
@property (nonatomic, strong) NSMutableData *responseData;
@property (nonatomic, strong) NSURL *bodyFileURL;
@property (nonatomic, copy) DCAttachmentUploadProgressBlock progressBlock;
@property (nonatomic, copy) DCAttachmentUploadCompletionBlock completionBlock;
- (id)initWithRequest:(NSURLRequest *)request
           bodyFileURL:(NSURL *)bodyFileURL
             progress:(DCAttachmentUploadProgressBlock)progress
           completion:(DCAttachmentUploadCompletionBlock)completion;
- (void)start;
@end

static NSMutableSet *DCActiveAttachmentUploads(void) {
    static NSMutableSet *uploads = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        uploads = [NSMutableSet set];
    });
    return uploads;
}

@implementation DCAttachmentUploadConnection

- (id)initWithRequest:(NSURLRequest *)request
           bodyFileURL:(NSURL *)bodyFileURL
             progress:(DCAttachmentUploadProgressBlock)progress
           completion:(DCAttachmentUploadCompletionBlock)completion {
    self = [super init];
    if (!self) return nil;

    _responseData = [NSMutableData data];
    _bodyFileURL = [bodyFileURL copy];
    _progressBlock = [progress copy];
    _completionBlock = [completion copy];
    _connection = [[NSURLConnection alloc] initWithRequest:request
                                                   delegate:self
                                           startImmediately:NO];
    return self;
}

- (void)start {
    NSAssert([NSThread isMainThread], @"Attachment uploads must start on the main thread");
    if (!self.connection) {
        NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                             code:NSURLErrorUnknown
                                         userInfo:nil];
        if (self.completionBlock) self.completionBlock(nil, error);
        return;
    }

    [DCActiveAttachmentUploads() addObject:self];
    [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
    [self.connection start];
}

- (NSInputStream *)connection:(NSURLConnection *)connection
                 needNewBodyStream:(NSURLRequest *)request {
    if (!self.bodyFileURL.path.length) return nil;
    return [NSInputStream inputStreamWithFileAtPath:self.bodyFileURL.path];
}

- (void)connection:(NSURLConnection *)connection
   didSendBodyData:(NSInteger)bytesWritten
 totalBytesWritten:(NSInteger)totalBytesWritten
totalBytesExpectedToWrite:(NSInteger)totalBytesExpectedToWrite {
    if (!self.progressBlock || totalBytesExpectedToWrite <= 0) return;
    CGFloat progress = (CGFloat)totalBytesWritten / (CGFloat)totalBytesExpectedToWrite;
    self.progressBlock(MIN(1.0f, MAX(0.0f, progress)));
}

- (void)connection:(NSURLConnection *)connection
 didReceiveResponse:(NSURLResponse *)response {
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        self.response = (NSHTTPURLResponse *)response;
    }
    [self.responseData setLength:0];
}

- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data {
    if (data.length) [self.responseData appendData:data];
}

- (void)dc_finishWithMessageSnowflake:(NSString *)messageSnowflake
                                error:(NSError *)error {
    DCAttachmentUploadCompletionBlock completion = self.completionBlock;
    self.progressBlock = nil;
    self.completionBlock = nil;
    self.connection = nil;
    self.bodyFileURL = nil;

    [DCActiveAttachmentUploads() removeObject:self];
    [UIApplication sharedApplication].networkActivityIndicatorVisible =
        DCActiveAttachmentUploads().count > 0;

    if (completion) completion(messageSnowflake, error);
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection {
    NSInteger statusCode = self.response.statusCode;
    if (statusCode < 200 || statusCode >= 300) {
        NSError *error = [NSError errorWithDomain:@"DiscordClassicAttachmentUpload"
                                             code:statusCode ?: NSURLErrorBadServerResponse
                                         userInfo:nil];
        [self dc_finishWithMessageSnowflake:nil error:error];
        return;
    }

    NSString *messageSnowflake = nil;
    if (self.responseData.length) {
        id responseObject =
            [NSJSONSerialization JSONObjectWithData:self.responseData options:0 error:nil];
        if ([responseObject isKindOfClass:[NSDictionary class]]) {
            id value = [(NSDictionary *)responseObject objectForKey:@"id"];
            if ([value isKindOfClass:[NSString class]]) {
                messageSnowflake = value;
            }
        }
    }

    if (self.progressBlock) self.progressBlock(1.0f);
    [self dc_finishWithMessageSnowflake:messageSnowflake error:nil];
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error {
    [self dc_finishWithMessageSnowflake:nil error:error];
}

@end

@interface DCChannel ()

@property NSURLConnection *connection;
@property (nonatomic, strong) NSData *packedPermissionOverwrites;
- (NSArray *)getMessages:(int)numberOfMessages
                cursorID:(NSString *)cursorID
               parameter:(NSString *)parameter;

@end

NSString * const DCChannelMentionCountDidChangeNotification = @"DCChannelMentionCountDidChange";

NSComparisonResult DCCompareMessageIDs(id left, id right) {
    NSString *a = [left isKindOfClass:[NSString class]] ? left : @"";
    NSString *b = [right isKindOfClass:[NSString class]] ? right : @"";
    if (a.length < b.length) return NSOrderedAscending;
    if (a.length > b.length) return NSOrderedDescending;
    return [a compare:b options:NSLiteralSearch];
}

@interface DCChannel ( )
@property (nonatomic, strong) id metadataRevisionToken;
@end

@implementation DCChannel

- (id)metadataRevision {
    @synchronized (self) {
        if (!self.metadataRevisionToken) self.metadataRevisionToken = [NSObject new];
        return self.metadataRevisionToken;
    }
}
@synthesize snowflake = _snowflake;
- (void)setSnowflake:(DCSnowflake *)value {
    @synchronized (self) {
        if (_snowflake == value || [_snowflake isEqual:value]) return;
        _snowflake = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize parentID = _parentID;
- (void)setParentID:(DCSnowflake *)value {
    @synchronized (self) {
        if (_parentID == value || [_parentID isEqual:value]) return;
        _parentID = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize name = _name;
- (void)setName:(NSString *)value {
    @synchronized (self) {
        if (_name == value || [_name isEqual:value]) return;
        _name = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize iconID = _iconID;
- (void)setIconID:(NSString *)value {
    @synchronized (self) {
        if (_iconID == value || [_iconID isEqual:value]) return;
        _iconID = [value copy];
        self.metadataRevisionToken = nil;
    }
}
@synthesize type = _type;
- (void)setType:(DCChannelType)value {
    @synchronized (self) {
        if (_type == value) return;
        _type = value;
        self.metadataRevisionToken = nil;
    }
}
@synthesize position = _position;
- (void)setPosition:(NSInteger)value {
    @synchronized (self) {
        if (_position == value) return;
        _position = value;
        self.metadataRevisionToken = nil;
    }
}
- (NSString *)name { @synchronized (self) { return _name; } }
@synthesize users;
@synthesize permissionOverwrites = _permissionOverwrites;

- (void)setMentionCount:(NSInteger)mentionCount {
    NSInteger normalized = MAX(0, mentionCount);
    if (_mentionCount == normalized) return;
    _mentionCount = normalized;

    if (self.snowflake.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:DCChannelMentionCountDidChangeNotification
                          object:self];
    });
}

static dispatch_queue_t channel_event_queue;
- (dispatch_queue_t)get_channel_event_queue {
    if (channel_event_queue == nil) {
        channel_event_queue = dispatch_queue_create(
            [@"Discord::API::Channel::Event" UTF8String],
            DISPATCH_QUEUE_CONCURRENT
        );
    }
    return channel_event_queue;
}

static UIImage *DCNormalizedUploadImage(UIImage *image) {
    if (!image || image.imageOrientation == UIImageOrientationUp) {
        return image;
    }

    UIGraphicsBeginImageContextWithOptions(image.size, NO, image.scale);
    [image drawInRect:CGRectMake(0, 0, image.size.width, image.size.height)];
    UIImage *normalized = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return normalized ?: image;
}

static BOOL DCWriteBytesToStream(NSOutputStream *stream,
                                 const uint8_t *bytes,
                                 NSUInteger length) {
    NSUInteger offset = 0;
    while (offset < length) {
        NSInteger written = [stream write:&bytes[offset] maxLength:length - offset];
        if (written <= 0) return NO;
        offset += (NSUInteger)written;
    }
    return YES;
}

static BOOL DCWriteDataToStream(NSOutputStream *stream, NSData *data) {
    if (!data.length) return YES;
    return DCWriteBytesToStream(stream, data.bytes, data.length);
}

static BOOL DCWriteStringToStream(NSOutputStream *stream, NSString *string) {
    return DCWriteDataToStream(stream, [string dataUsingEncoding:NSUTF8StringEncoding]);
}

static BOOL DCAppendFileToStream(NSOutputStream *output, NSURL *fileURL) {
    NSInputStream *input = [NSInputStream inputStreamWithFileAtPath:fileURL.path];
    if (!input) return NO;

    [input open];
    uint8_t buffer[64 * 1024];
    BOOL success = YES;

    while (YES) {
        NSInteger count = [input read:buffer maxLength:sizeof(buffer)];
        if (count < 0) {
            success = NO;
            break;
        }
        if (count == 0) break;
        if (!DCWriteBytesToStream(output, buffer, (NSUInteger)count)) {
            success = NO;
            break;
        }
    }

    [input close];
    return success;
}

static dispatch_queue_t channel_send_queue;
- (dispatch_queue_t)get_channel_send_queue {
    if (channel_send_queue == nil) {
        channel_send_queue = dispatch_queue_create(
            [@"Discord::API::Channel::Send" UTF8String], DISPATCH_QUEUE_SERIAL
        );
    }
    return channel_send_queue;
}

- (NSString *)description {
    return
        [NSString stringWithFormat:
                      @"[Channel] Snowflake: %@, Type: %li, Read: %d, Name: %@",
                      self.snowflake, (long)self.type, self.unread, self.name];
}

- (void)refreshUnreadState {
    self.unread = self.mentionCount > 0 ||
        DCCompareMessageIDs(self.lastMessageId, self.lastReadMessageId) == NSOrderedDescending;
}

- (void)checkIfRead {
    [self refreshUnreadState];
    [self.parentGuild checkIfRead];
}

- (void)publishRetrievedMessageActivity:(NSArray *)payloads token:(NSString *)token {
    NSString *latestID = nil;
    for (id payload in payloads) {
        if (![payload isKindOfClass:[NSDictionary class]]) continue;
        if (![[payload objectForKey:@"channel_id"] isEqual:self.snowflake]) continue;
        id messageID = [payload objectForKey:@"id"];
        if (DCCompareMessageIDs(messageID, latestID) == NSOrderedDescending)
            latestID = messageID;
    }
    if (!latestID.length || !token.length) return;
    dispatch_sync(dispatch_get_main_queue(), ^{
        DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
        if (![communicator.token isEqualToString:token]) return;
        [communicator recordRetrievedMessageID:latestID forChannel:self];
    });
}

// copied straight from https://stackoverflow.com/a/7935625, thanks!
+ (NSString*)escapeUnicodeString:(NSString*)string {
    // lastly escaped quotes and back slash
    // note that the backslash has to be escaped before the quote
    // otherwise it will end up with an extra backslash
    NSString* escapedString = [string stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];

    // convert to encoded unicode
    // do this by getting the data for the string
    // in UTF16 little endian (for network byte order)
    NSData* data = [escapedString dataUsingEncoding:NSUTF16LittleEndianStringEncoding allowLossyConversion:YES];
    size_t bytesRead = 0;
    const char* bytes = data.bytes;
    NSMutableString* encodedString = [NSMutableString string];

    // loop through the byte array
    // read two bytes at a time, if the bytes
    // are above a certain value they are unicode
    // otherwise the bytes are ASCII characters
    // the %C format will write the character value of bytes
    while (bytesRead < data.length)
    {
        uint16_t code = *((uint16_t*) &bytes[bytesRead]);
        if (code > 0x007E)
        {
            [encodedString appendFormat:@"\\u%04X", code];
        }
        else
        {
            [encodedString appendFormat:@"%C", code];
        }
        bytesRead += sizeof(uint16_t);
    }

    // done
    return encodedString;
}

- (void)sendMessage:(NSString *)message
    referencingMessage:(DCMessage *)referencedMessage
           disablePing:(BOOL)disablePing {
    dispatch_async([self get_channel_send_queue], ^{
        NSString *requestToken = [DCServerCommunicator.sharedInstance.token copy];
        NSMutableURLRequest *urlRequest = [DCServerCommunicator
            requestWithPath:[NSString stringWithFormat:@"/channels/%@/messages", self.snowflake]
                      token:requestToken];
        [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];

            NSString *escapedMessage = message;
        CFStringRef transform = CFSTR("Any-Hex/Java");
        NSMutableString *mutableMessage = [escapedMessage mutableCopy];
        CFStringTransform((__bridge CFMutableStringRef)mutableMessage, NULL, transform, NO);
        NSMutableDictionary *dictionary = [@{
            @"content" : mutableMessage
        } mutableCopy];

        if (referencedMessage) {
            [dictionary addEntriesFromDictionary:@{
                @"type" : @(DCMessageTypeReply),
                @"message_reference" : @{
                    @"type" : @(DCMessageReferenceTypeDefault),
                    @"message_id" : referencedMessage.snowflake,
                    @"channel_id" : DCServerCommunicator.sharedInstance.selectedChannel.snowflake,
                    @"fail_if_not_exists" : @YES
                }
            }];
            if (disablePing) {
                [dictionary addEntriesFromDictionary:@{
                    @"allowed_mentions" : @{
                        @"parse" : @[ @"users", @"roles", @"everyone" ],
                        @"replied_user" : @NO
                    }
                }];
            }
        } else {
            [dictionary addEntriesFromDictionary:@{
                @"type" : @(DCMessageTypeDefault)
            }];
        }
        NSError *writeError = nil;
        NSData *jsonData    = [NSJSONSerialization dataWithJSONObject:dictionary options:NSJSONWritingPrettyPrinted error:&writeError];
        if (writeError) {
            DBGLOG(@"Error serializing message to JSON: %@", writeError);
            return;
        }
        NSString *messageString = [[[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] stringByReplacingOccurrencesOfString:@"\\\\u" withString:@"\\u"];
        DBGLOG(@"[DCChannel] Sending message: %@", messageString);

        [urlRequest setHTTPMethod:@"POST"];

        [urlRequest setHTTPBody:[NSData dataWithBytes:[messageString UTF8String]
                                               length:[messageString length]]];

        NSError *error                  = nil;
        NSHTTPURLResponse *responseCode = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
        });
        NSData *responseData = nil;
        NSInteger maxRetries = 3;
        NSInteger attempt = 0;

        while (attempt < maxRetries) {
            responseData = [DCTools checkData:[NSURLConnection sendSynchronousRequest:urlRequest
                                                                   returningResponse:&responseCode
                                                                               error:&error]
                                    withError:error];
            if (responseData && responseCode.statusCode == 200) {
                break;
            }
            attempt++;
            if (attempt < maxRetries) {
                [NSThread sleepForTimeInterval:1.0];
            }
        }

        if (responseData && responseCode.statusCode == 200) {
            id payload = [NSJSONSerialization JSONObjectWithData:responseData options:0 error:nil];
            if ([payload isKindOfClass:[NSDictionary class]])
                [self publishRetrievedMessageActivity:@[payload] token:requestToken];
        } else {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertView *alert = [[UIAlertView alloc]
                    initWithTitle:@"Failed to Send"
                          message:@"Your message could not be sent. Please check your connection and try again."
                         delegate:nil
                cancelButtonTitle:@"OK"
                otherButtonTitles:nil];
                [alert show];
            });
        }
        dispatch_sync(dispatch_get_main_queue(), ^{
            [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
        });
    });
}

- (void)editMessage:(DCMessage *)message withContent:(NSString *)content {
    dispatch_async([self get_channel_send_queue], ^{

        NSMutableURLRequest *urlRequest = [DCServerCommunicator 
            requestWithPath:[NSString stringWithFormat:@"/channels/%@/messages/%@", 
                self.snowflake, message.snowflake]
                      token:DCServerCommunicator.sharedInstance.token];
        [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
        [urlRequest setHTTPMethod:@"PATCH"];

        // Match normal sends: encode Unicode as JSON-safe Java escapes.
        NSMutableString *mutableContent = [content mutableCopy];
        CFStringTransform((__bridge CFMutableStringRef)mutableContent,
                          NULL, CFSTR("Any-Hex/Java"), NO);

        NSDictionary *dictionary = @{@"content" : mutableContent};
        NSError *writeError = nil;
        NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dictionary
                                                           options:NSJSONWritingPrettyPrinted
                                                             error:&writeError];
        if (writeError) {
            DBGLOG(@"Error serializing message to JSON: %@", writeError);
            return;
        }
        NSString *messageString = [[[NSString alloc] initWithData:jsonData
                                                         encoding:NSUTF8StringEncoding]
            stringByReplacingOccurrencesOfString:@"\\\\u" withString:@"\\u"];
        [urlRequest setHTTPBody:[messageString dataUsingEncoding:NSUTF8StringEncoding]];

        NSError *error                  = nil;
        NSHTTPURLResponse *responseCode = nil;
        dispatch_sync(dispatch_get_main_queue(), ^{
            [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
        });
        NSData *responseData = nil;
        NSInteger maxRetries = 3;
        NSInteger attempt = 0;

        while (attempt < maxRetries) {
            responseData = [DCTools checkData:[NSURLConnection sendSynchronousRequest:urlRequest
                                                                   returningResponse:&responseCode
                                                                               error:&error]
                                    withError:error];
            if (responseData && responseCode.statusCode == 200) {
                break;
            }
            attempt++;
            if (attempt < maxRetries) {
                [NSThread sleepForTimeInterval:1.0];
            }
        }

        if (!responseData || responseCode.statusCode != 200) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIAlertView *alert = [[UIAlertView alloc]
                    initWithTitle:@"Failed to Edit"
                          message:@"Your message could not be edited. Please check your connection and try again."
                         delegate:nil
                cancelButtonTitle:@"OK"
                otherButtonTitles:nil];
                [alert show];
            });
        }
        dispatch_sync(dispatch_get_main_queue(), ^{
            [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
        });
    });
}

- (void)deleteMessage:(DCMessage *)message {
    dispatch_async([self get_channel_send_queue], ^{
        NSMutableURLRequest *urlRequest = [DCServerCommunicator
            requestWithPath:[NSString stringWithFormat:@"/channels/%@/messages/%@",
                self.snowflake, message.snowflake]
                      token:DCServerCommunicator.sharedInstance.token];
        [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
        [urlRequest setHTTPMethod:@"DELETE"];

        dispatch_sync(dispatch_get_main_queue(), ^{
            [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
        });
        __block NSInteger attempt = 0;
        NSInteger maxRetries = 3;

        __block void (^retryBlock)(void) = ^{
            [NSURLConnection
                sendAsynchronousRequest:urlRequest
                                  queue:[NSOperationQueue currentQueue]
                      completionHandler:^(NSURLResponse *response, NSData *data, NSError *connError) {
                          NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
                          if ((!connError && httpResponse.statusCode == 204) || attempt >= maxRetries) {
                              dispatch_async(dispatch_get_main_queue(), ^{
                                  [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
                                  if (connError || httpResponse.statusCode != 204) {
                                      UIAlertView *alert = [[UIAlertView alloc]
                                          initWithTitle:@"Failed to Delete"
                                                message:@"Your message could not be deleted. Please check your connection and try again."
                                               delegate:nil
                                      cancelButtonTitle:@"OK"
                                      otherButtonTitles:nil];
                                      [alert show];
                                  }
                              });
                          } else {
                              attempt++;
                              [NSThread sleepForTimeInterval:1.0];
                              retryBlock();
                          }
                      }];
        };
        retryBlock();
    });
}

- (NSMutableURLRequest *)dc_attachmentRequestForChannelID:(NSString *)channelID
                                                      data:(NSData *)data
                                                  mimeType:(NSString *)mimeType
                                                  filename:(NSString *)filename {
    if (!channelID.length || !data.length || !mimeType.length || !filename.length) {
        return nil;
    }

    NSMutableURLRequest *urlRequest = [DCServerCommunicator
        requestWithPath:[NSString stringWithFormat:@"/channels/%@/messages", channelID]
                  token:DCServerCommunicator.sharedInstance.token];
    [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
    [urlRequest setHTTPMethod:@"POST"];

    NSString *boundary = @"---------------------------14737809831466499882746641449";
    NSString *contentType = [NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary];
    [urlRequest setValue:contentType forHTTPHeaderField:@"Content-Type"];

    NSMutableData *postbody = [NSMutableData data];
    [postbody appendData:[[NSString stringWithFormat:@"\r\n--%@\r\n", boundary]
                             dataUsingEncoding:NSUTF8StringEncoding]];
    [postbody appendData:[[NSString stringWithFormat:
        @"Content-Disposition: form-data; name=\"file\"; filename=\"%@\"\r\n",
        filename] dataUsingEncoding:NSUTF8StringEncoding]];
    [postbody appendData:[[NSString stringWithFormat:@"Content-Type: %@\r\n\r\n", mimeType]
                             dataUsingEncoding:NSUTF8StringEncoding]];
    [postbody appendData:data];
    [postbody appendData:[[NSString stringWithFormat:@"\r\n--%@\r\n", boundary]
                             dataUsingEncoding:NSUTF8StringEncoding]];
    [postbody appendData:[@"Content-Disposition: form-data; name=\"content\"\r\n\r\n "
                             dataUsingEncoding:NSUTF8StringEncoding]];
    [postbody appendData:[[NSString stringWithFormat:@"\r\n--%@--", boundary]
                             dataUsingEncoding:NSUTF8StringEncoding]];
    [urlRequest setHTTPBody:postbody];
    return urlRequest;
}

- (NSMutableURLRequest *)dc_attachmentRequestForChannelID:(NSString *)channelID
                                                 fileURLs:(NSArray *)fileURLs
                                                mimeTypes:(NSArray *)mimeTypes
                                                filenames:(NSArray *)filenames
                                                  content:(NSString *)content
                                       referencingMessage:(DCMessage *)referencedMessage
                                             disablePing:(BOOL)disablePing
                                              bodyFileURL:(NSURL **)bodyFileURL {
    NSUInteger count = fileURLs.count;
    if (!channelID.length || count == 0 || count > 10 ||
        mimeTypes.count != count || filenames.count != count) {
        return nil;
    }

    NSString *boundary = [NSString stringWithFormat:@"DiscordClassic-%@",
                          [[NSProcessInfo processInfo] globallyUniqueString]];
    NSString *bodyFilename = [NSString stringWithFormat:@"discord-upload-%@.multipart",
                              [[NSProcessInfo processInfo] globallyUniqueString]];
    NSString *bodyPath = [NSTemporaryDirectory() stringByAppendingPathComponent:bodyFilename];
    NSOutputStream *output = [NSOutputStream outputStreamToFileAtPath:bodyPath append:NO];
    [output open];

    NSMutableArray *attachments = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; i++) {
        NSString *filename = [filenames objectAtIndex:i];
        if (![filename isKindOfClass:[NSString class]] || !filename.length) {
            [output close];
            [[NSFileManager defaultManager] removeItemAtPath:bodyPath error:nil];
            return nil;
        }
        [attachments addObject:@{ @"id" : @(i), @"filename" : filename }];
    }

    NSMutableDictionary *payload = [@{
        @"content" : content ?: @"",
        @"attachments" : attachments
    } mutableCopy];

    if (referencedMessage.snowflake.length) {
        [payload addEntriesFromDictionary:@{
            @"type" : @(DCMessageTypeReply),
            @"message_reference" : @{
                @"type" : @(DCMessageReferenceTypeDefault),
                @"message_id" : referencedMessage.snowflake,
                @"channel_id" : channelID,
                @"fail_if_not_exists" : @YES
            }
        }];
        if (disablePing) {
            [payload setObject:@{
                @"parse" : @[ @"users", @"roles", @"everyone" ],
                @"replied_user" : @NO
            } forKey:@"allowed_mentions"];
        }
    } else {
        [payload setObject:@(DCMessageTypeDefault) forKey:@"type"];
    }

    NSData *payloadData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    BOOL success = payloadData != nil;

    if (success) {
        success = DCWriteStringToStream(output,
            [NSString stringWithFormat:@"--%@\r\n"
                                       "Content-Disposition: form-data; name=\"payload_json\"\r\n"
                                       "Content-Type: application/json\r\n\r\n",
                                       boundary]);
    }
    if (success) success = DCWriteDataToStream(output, payloadData);
    if (success) success = DCWriteStringToStream(output, @"\r\n");

    for (NSUInteger i = 0; success && i < count; i++) {
        NSURL *fileURL = [fileURLs objectAtIndex:i];
        NSString *mimeType = [mimeTypes objectAtIndex:i];
        NSString *filename = [filenames objectAtIndex:i];
        if (![fileURL isKindOfClass:[NSURL class]] ||
            ![mimeType isKindOfClass:[NSString class]] || !mimeType.length) {
            success = NO;
            break;
        }

        success = DCWriteStringToStream(output,
            [NSString stringWithFormat:@"--%@\r\n"
                                       "Content-Disposition: form-data; name=\"files[%lu]\"; filename=\"%@\"\r\n"
                                       "Content-Type: %@\r\n\r\n",
                                       boundary,
                                       (unsigned long)i,
                                       filename,
                                       mimeType]);
        if (success) success = DCAppendFileToStream(output, fileURL);
        if (success) success = DCWriteStringToStream(output, @"\r\n");
    }

    if (success) {
        success = DCWriteStringToStream(output,
            [NSString stringWithFormat:@"--%@--\r\n", boundary]);
    }
    [output close];

    if (!success) {
        [[NSFileManager defaultManager] removeItemAtPath:bodyPath error:nil];
        return nil;
    }

    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:bodyPath
                                                                                 error:nil];
    unsigned long long bodyLength = [[attributes objectForKey:NSFileSize] unsignedLongLongValue];
    if (bodyLength == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:bodyPath error:nil];
        return nil;
    }

    NSMutableURLRequest *request = [DCServerCommunicator
        requestWithPath:[NSString stringWithFormat:@"/channels/%@/messages", channelID]
                  token:DCServerCommunicator.sharedInstance.token];
    [request setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
    [request setHTTPMethod:@"POST"];
    request.timeoutInterval = 120.0;
    [request setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary]
   forHTTPHeaderField:@"Content-Type"];
    [request setValue:[NSString stringWithFormat:@"%llu", bodyLength]
   forHTTPHeaderField:@"Content-Length"];
    [request setHTTPBodyStream:[NSInputStream inputStreamWithFileAtPath:bodyPath]];

    if (bodyFileURL) *bodyFileURL = [NSURL fileURLWithPath:bodyPath];
    return request;
}

- (void)dc_startAttachmentRequest:(NSURLRequest *)request
                       bodyFileURL:(NSURL *)bodyFileURL
                         progress:(DCAttachmentUploadProgressBlock)progress
                       completion:(DCAttachmentUploadCompletionBlock)completion {
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);

    dispatch_async(dispatch_get_main_queue(), ^{
        DCAttachmentUploadCompletionBlock finishedBlock =
            ^(NSString *messageSnowflake, NSError *error) {
                DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
                NSString *requestToken = [request valueForHTTPHeaderField:@"Authorization"];
                if (!error && messageSnowflake.length && requestToken.length &&
                    [communicator.token isEqualToString:requestToken]) {
                    [communicator recordRetrievedMessageID:messageSnowflake forChannel:self];
                }
                if (completion) completion(messageSnowflake, error);
                dispatch_semaphore_signal(finished);
            };

        if (!request) {
            NSError *error = [NSError errorWithDomain:@"DiscordClassicAttachmentUpload"
                                                 code:NSURLErrorUnknown
                                             userInfo:nil];
            finishedBlock(nil, error);
            return;
        }

        DCAttachmentUploadConnection *upload =
            [[DCAttachmentUploadConnection alloc] initWithRequest:request
                                                      bodyFileURL:bodyFileURL
                                                         progress:progress
                                                       completion:finishedBlock];
        [upload start];
    });

    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
#if !OS_OBJECT_USE_OBJC
    dispatch_release(finished);
#endif
}

- (void)sendImage:(UIImage *)image mimeType:(NSString *)type {
    [self sendImage:image mimeType:type progress:nil completion:nil];
}

- (void)sendImage:(UIImage *)image
         mimeType:(NSString *)type
         progress:(DCAttachmentUploadProgressBlock)progress
       completion:(DCAttachmentUploadCompletionBlock)completion {
    if (!image) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *error = [NSError errorWithDomain:@"DiscordClassicAttachmentUpload"
                                                     code:NSURLErrorUnknown
                                                 userInfo:nil];
                completion(nil, error);
            });
        }
        return;
    }

    NSString *channelID = [self.snowflake copy];
    __block UIImage *sourceImage = image;
    dispatch_async([self get_channel_send_queue], ^{
        @autoreleasepool {
            UIImage *uploadImage = DCNormalizedUploadImage(sourceImage);
            NSData *imageData = nil;
            NSString *extension = @"jpg";
            NSString *uploadType = @"image/jpeg";

            if ([type isEqualToString:@"image/png"]) {
                imageData = UIImagePNGRepresentation(uploadImage);
                extension = @"png";
                uploadType = @"image/png";
            } else {
                imageData = UIImageJPEGRepresentation(uploadImage, 0.8f);
            }

            NSMutableURLRequest *request =
                [self dc_attachmentRequestForChannelID:channelID
                                                  data:imageData
                                              mimeType:uploadType
                                              filename:[NSString stringWithFormat:@"upload.%@", extension]];
            uploadImage = nil;
            imageData = nil;
            sourceImage = nil;
            [self dc_startAttachmentRequest:request
                                bodyFileURL:nil
                                   progress:progress
                                 completion:completion];
        }
    });
}

- (void)sendData:(NSData *)data mimeType:(NSString *)type {
    [self sendData:data mimeType:type progress:nil completion:nil];
}

- (void)sendData:(NSData *)data
        mimeType:(NSString *)type
        progress:(DCAttachmentUploadProgressBlock)progress
      completion:(DCAttachmentUploadCompletionBlock)completion {
    NSString *channelID = [self.snowflake copy];
    __block NSData *uploadData = [data copy];
    NSString *uploadType = [type copy];

    dispatch_async([self get_channel_send_queue], ^{
        @autoreleasepool {
            NSString *extension = [[uploadType componentsSeparatedByString:@"/"] lastObject];
            if (!extension.length) extension = @"bin";

            NSMutableURLRequest *request =
                [self dc_attachmentRequestForChannelID:channelID
                                                  data:uploadData
                                              mimeType:uploadType
                                              filename:[NSString stringWithFormat:@"upload.%@", extension]];
            uploadData = nil;
            [self dc_startAttachmentRequest:request
                                bodyFileURL:nil
                                   progress:progress
                                 completion:completion];
        }
    });
}

- (void)sendVideo:(NSURL *)videoURL mimeType:(NSString *)type {
    [self sendVideo:videoURL mimeType:type progress:nil completion:nil];
}

- (void)sendVideo:(NSURL *)videoURL
         mimeType:(NSString *)type
         progress:(DCAttachmentUploadProgressBlock)progress
       completion:(DCAttachmentUploadCompletionBlock)completion {
    NSString *channelID = [self.snowflake copy];
    NSURL *uploadURL = [videoURL copy];
    NSString *requestedType = [type copy];

    dispatch_async([self get_channel_send_queue], ^{
        @autoreleasepool {
            NSData *videoData = [NSData dataWithContentsOfURL:uploadURL];
            BOOL isQuickTime =
                [requestedType isEqualToString:@"mov"] ||
                [requestedType isEqualToString:@"video/mov"] ||
                [requestedType isEqualToString:@"video/quicktime"] ||
                [[uploadURL.pathExtension lowercaseString] isEqualToString:@"mov"];

            NSString *filename = isQuickTime ? @"upload.mov" : @"upload.mp4";
            NSString *videoContentType = isQuickTime ? @"video/quicktime" : @"video/mp4";

            NSMutableURLRequest *request =
                [self dc_attachmentRequestForChannelID:channelID
                                                  data:videoData
                                              mimeType:videoContentType
                                              filename:filename];
            videoData = nil;
            [self dc_startAttachmentRequest:request
                                bodyFileURL:nil
                                   progress:progress
                                 completion:completion];
        }
    });
}

- (void)sendTemporaryFileURLs:(NSArray *)fileURLs
           mimeTypes:(NSArray *)mimeTypes
           filenames:(NSArray *)filenames
            progress:(DCAttachmentUploadProgressBlock)progress
          completion:(DCAttachmentUploadCompletionBlock)completion {
    [self sendTemporaryFileURLs:fileURLs
                      mimeTypes:mimeTypes
                      filenames:filenames
                        content:@""
             referencingMessage:nil
                    disablePing:NO
                       progress:progress
                     completion:completion];
}

- (void)sendTemporaryFileURLs:(NSArray *)fileURLs
           mimeTypes:(NSArray *)mimeTypes
           filenames:(NSArray *)filenames
             content:(NSString *)content
  referencingMessage:(DCMessage *)referencedMessage
         disablePing:(BOOL)disablePing
            progress:(DCAttachmentUploadProgressBlock)progress
          completion:(DCAttachmentUploadCompletionBlock)completion {
    if (fileURLs.count == 0 || fileURLs.count > 10 ||
        mimeTypes.count != fileURLs.count || filenames.count != fileURLs.count) {
        for (NSURL *URL in fileURLs) {
            if ([URL isKindOfClass:[NSURL class]]) {
                [[NSFileManager defaultManager] removeItemAtURL:URL error:nil];
            }
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSError *error = [NSError errorWithDomain:@"DiscordClassicAttachmentUpload"
                                                     code:NSURLErrorBadURL
                                                 userInfo:nil];
                completion(nil, error);
            });
        }
        return;
    }

    NSString *channelID = [self.snowflake copy];
    NSArray *URLs = [fileURLs copy];
    NSArray *types = [mimeTypes copy];
    NSArray *names = [filenames copy];
    NSString *messageContent = [content copy] ?: @"";
    DCMessage *reference = referencedMessage;

    dispatch_async([self get_channel_send_queue], ^{
        @autoreleasepool {
            NSURL *bodyFileURL = nil;
            NSMutableURLRequest *request =
                [self dc_attachmentRequestForChannelID:channelID
                                              fileURLs:URLs
                                             mimeTypes:types
                                             filenames:names
                                               content:messageContent
                                    referencingMessage:reference
                                          disablePing:disablePing
                                           bodyFileURL:&bodyFileURL];
            for (NSURL *URL in URLs) {
                if ([URL isKindOfClass:[NSURL class]]) {
                    [[NSFileManager defaultManager] removeItemAtURL:URL error:nil];
                }
            }
            [self dc_startAttachmentRequest:request
                                bodyFileURL:bodyFileURL
                                   progress:progress
                                 completion:completion];
            if (bodyFileURL) {
                [[NSFileManager defaultManager] removeItemAtURL:bodyFileURL error:nil];
            }
        }
    });
}

- (void)sendTypingIndicator {
    dispatch_async([self get_channel_event_queue], ^{
        NSMutableURLRequest *urlRequest = [DCServerCommunicator
            requestWithPath:[NSString stringWithFormat:@"/channels/%@/typing", self.snowflake]
                      token:DCServerCommunicator.sharedInstance.token];
        [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
        [urlRequest setHTTPMethod:@"POST"];
        NSError *error                  = nil;
        NSHTTPURLResponse *responseCode = nil;

        // YES; [DCTools checkData:[NSURLConnection
        // sendSynchronousRequest:urlRequest
        [NSURLConnection sendSynchronousRequest:urlRequest
                              returningResponse:&responseCode
                                          error:&error];
        /*[UIApplication sharedApplication].networkActivityIndicatorVisible =
         * NO;*/
    });
}

- (void)ackMessage:(NSString *)messageId {
    if (messageId.length == 0) return;

    self.lastReadMessageId = messageId;
    self.mentionCount = 0;
    [self checkIfRead];
    dispatch_async([self get_channel_event_queue], ^{
        NSMutableURLRequest *urlRequest = [DCServerCommunicator
            requestWithPath:[NSString stringWithFormat:@"/channels/%@/messages/%@/ack", 
                self.snowflake, messageId]
                      token:DCServerCommunicator.sharedInstance.token];
        [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
        [urlRequest setHTTPMethod:@"POST"];

        NSMutableData *postbody = NSMutableData.new;
        [postbody appendData:[@"{\"token\":null,\"last_viewed\":3287}"
            dataUsingEncoding:NSUTF8StringEncoding]];
        NSError *error                  = nil;
        NSHTTPURLResponse *responseCode = nil;

        [urlRequest setHTTPBody:postbody];

        // YES; [DCTools checkData:[NSURLConnection
        // sendSynchronousRequest:urlRequest
        [NSURLConnection sendSynchronousRequest:urlRequest
                              returningResponse:&responseCode
                                          error:&error];
        DCPerfLog(@"ActivityPerf", @"read ACK HTTP status=%ld error=%ld",
                  (long)responseCode.statusCode, (long)error.code);
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.snowflake.length) {
            [NSNotificationCenter.defaultCenter
                postNotificationName:@"MESSAGE ACK"
                              object:self
                            userInfo:@{ @"channelId" : self.snowflake }];
        }
    });
}

- (void)updateMuteState:(BOOL)muted duration:(NSInteger)durationSeconds {
    if (self.snowflake.length == 0) return;

    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    NSString *guildID = self.parentGuild.snowflake.length > 0
        ? self.parentGuild.snowflake : @"@me";

    NSMutableDictionary *channelOverride = [NSMutableDictionary dictionary];
    [channelOverride setObject:[NSNumber numberWithBool:muted] forKey:@"muted"];

    if (muted) {
        NSMutableDictionary *muteConfig = [NSMutableDictionary dictionary];
        [muteConfig setObject:[NSNumber numberWithInteger:durationSeconds]
                       forKey:@"selected_time_window"];

        if (durationSeconds < 0) {
            [muteConfig setObject:[NSNull null] forKey:@"end_time"];
        } else {
            NSDate *endDate = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)durationSeconds];
            NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
            formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
            formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
            formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
            NSString *endTime = [formatter stringFromDate:endDate];
            if (endTime.length > 0) [muteConfig setObject:endTime forKey:@"end_time"];
        }
        [channelOverride setObject:muteConfig forKey:@"mute_config"];
    } else {
        [channelOverride setObject:[NSNull null] forKey:@"mute_config"];
    }

    NSDictionary *body = [NSDictionary dictionaryWithObject:
        [NSDictionary dictionaryWithObject:channelOverride forKey:self.snowflake]
                                                  forKey:@"channel_overrides"];
    NSError *jsonError = nil;
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonError];
    if (!bodyData || jsonError) return;

    BOOL previousMuted = self.muted;
    self.muted = muted;
    [communicator.userChannelSettings setObject:[NSNumber numberWithBool:muted]
                                         forKey:self.snowflake];

    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:@"RELOAD CHANNEL LIST"
                          object:self
                        userInfo:@{ @"channelId" : self.snowflake }];
    });

    dispatch_async([self get_channel_event_queue], ^{
        NSString *path = [NSString stringWithFormat:@"/users/@me/guilds/%@/settings", guildID];
        NSMutableURLRequest *urlRequest = [DCServerCommunicator
            requestWithPath:path token:communicator.token];
        [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];
        [urlRequest setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [urlRequest setHTTPMethod:@"PATCH"];
        [urlRequest setHTTPBody:bodyData];

        NSError *error = nil;
        NSHTTPURLResponse *response = nil;
        [NSURLConnection sendSynchronousRequest:urlRequest
                              returningResponse:&response
                                          error:&error];

        NSInteger statusCode = response ? response.statusCode : 0;
        if (error || statusCode < 200 || statusCode >= 300) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.muted = previousMuted;
                [communicator.userChannelSettings
                    setObject:[NSNumber numberWithBool:previousMuted]
                       forKey:self.snowflake];
                [NSNotificationCenter.defaultCenter
                    postNotificationName:@"RELOAD CHANNEL LIST"
                                  object:self
                                userInfo:@{ @"channelId" : self.snowflake }];
            });
        }
    });
}


- (NSArray *)getMessages:(int)numberOfMessages
           beforeMessage:(DCMessage *)message {
    return [self getMessages:numberOfMessages
                  cursorID:message.snowflake
                 parameter:@"before"];
}

- (NSArray *)getMessages:(int)numberOfMessages
         aroundMessageID:(NSString *)messageID {
    if (!messageID.length) return nil;
    return [self getMessages:numberOfMessages
                  cursorID:messageID
                 parameter:@"around"];
}

- (NSArray *)getMessages:(int)numberOfMessages
                cursorID:(NSString *)cursorID
               parameter:(NSString *)parameter {
    NSMutableArray *messages = NSMutableArray.new;
    NSData *response         = nil;
    // Generate URL from args
    NSMutableString *path = [NSMutableString
        stringWithFormat:@"/channels/%@/messages?", self.snowflake];

    if (numberOfMessages) {
        [path appendString:[NSString stringWithFormat:@"limit=%d", numberOfMessages]];
    }
    if (numberOfMessages && cursorID.length) {
        [path appendString:@"&"];
    }
    if (cursorID.length) {
        [path appendFormat:@"%@=%@", parameter, cursorID];
    }

    NSString *requestToken = [DCServerCommunicator.sharedInstance.token copy];
    NSMutableURLRequest *urlRequest = [DCServerCommunicator
        requestWithPath:path
                  token:requestToken];
    [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];

    NSError *error                  = nil;
    NSHTTPURLResponse *responseCode = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
    });
    NSData *uncheckedResponse = nil;
    NSInteger maxRetries = 3;
    NSInteger attempt = 0;

    while (attempt < maxRetries && !uncheckedResponse) {
        uncheckedResponse = [NSURLConnection sendSynchronousRequest:urlRequest
                                                  returningResponse:&responseCode
                                                              error:&error];
        if (!uncheckedResponse || responseCode.statusCode != 200) {
            attempt++;
            if (attempt < maxRetries) {
                NSLog(@"[DCChannel] Request failed, retrying (%ld/%ld)...", (long)attempt, (long)maxRetries);
                [NSThread sleepForTimeInterval:1.0];
                uncheckedResponse = nil;
            }
        } else {
            break;
        }
    }

    response = [DCTools checkData:uncheckedResponse withError:error];
    dispatch_sync(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
    });
    if (!response || responseCode == nil || responseCode.statusCode != 200) {
        return nil;
    }

    // JSON decoding is pure Foundation work; keep it off the UI thread.
    CFAbsoluteTime jsonStart = CFAbsoluteTimeGetCurrent();
    NSError *parseError = nil;
    NSArray *parsedResponse =
        [NSJSONSerialization JSONObjectWithData:response
                                        options:0
                                          error:&parseError];

    if (parseError) {
        NSLog(@"Error: %@", parseError);
        return nil;
    }
    if (![parsedResponse isKindOfClass:[NSArray class]]) return nil;
    if (parsedResponse.count <= 0) {
        return [NSArray array];
    }

    CFAbsoluteTime jsonElapsed = CFAbsoluteTimeGetCurrent() - jsonStart;
    if (!cursorID.length)
        [self publishRetrievedMessageActivity:parsedResponse token:requestToken];

    // Model/UI-backed message construction still commits on main, but REST
    // history defers the legacy screen-width height pass. Convert one message
    // per main-queue slice so input and scrolling are not blocked by an entire
    // history page at once on slower hardware.
    CFAbsoluteTime convertStart = CFAbsoluteTimeGetCurrent();
    NSUInteger messageIndex = 0;
    for (NSDictionary *jsonMessage in parsedResponse) {
        @autoreleasepool {
            __block DCMessage *convertedMessage = nil;
            dispatch_sync(dispatch_get_main_queue(), ^{
                convertedMessage =
                    [DCTools convertJsonMessage:jsonMessage
                                     deferLegacyLayout:YES
                                               channel:self];
            });

            if (convertedMessage) {
                [messages insertObject:convertedMessage atIndex:0];
            }
        }

        messageIndex++;
        if ([DCTools isOriginalIPad] && messageIndex < parsedResponse.count) {
            [NSThread sleepForTimeInterval:0.001];
        }
    }
    NSLog(@"[ChatPerf] REST older parse %.3fs off-main, convert %.3fs sliced-main (%lu msgs)",
          jsonElapsed,
          CFAbsoluteTimeGetCurrent() - convertStart,
          (unsigned long)messages.count);

    if (messages.count > 0) {
        return messages;
    }

    if ([parameter isEqualToString:@"before"]) {
        [DCTools alert:@"No messages!"
            withMessage:@"No further messages could be found"];
    }

    return nil;
}

- (NSArray *)getMessages:(int)numberOfMessages
            afterMessage:(DCMessage *)message {
    NSMutableArray *messages = NSMutableArray.new;
    NSData *response         = nil;

    NSMutableString *path = [NSMutableString
        stringWithFormat:@"/channels/%@/messages?", self.snowflake];

    if (numberOfMessages) {
        [path appendString:[NSString stringWithFormat:@"limit=%d", numberOfMessages]];
    }
    if (numberOfMessages && message) {
        [path appendString:@"&"];
    }
    if (message) {
        [path appendString:[NSString stringWithFormat:@"after=%@", message.snowflake]];
    }

    NSString *requestToken = [DCServerCommunicator.sharedInstance.token copy];
    NSMutableURLRequest *urlRequest = [DCServerCommunicator
        requestWithPath:path
                  token:requestToken];
    [urlRequest setValue:@"no-store" forHTTPHeaderField:@"Cache-Control"];

    NSError *error                  = nil;
    NSHTTPURLResponse *responseCode = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].networkActivityIndicatorVisible = YES;
    });

    NSData *uncheckedResponse = nil;
    NSInteger maxRetries      = 3;
    NSInteger attempt         = 0;
    while (attempt < maxRetries && !uncheckedResponse) {
        uncheckedResponse = [NSURLConnection sendSynchronousRequest:urlRequest
                                                  returningResponse:&responseCode
                                                              error:&error];
        if (!uncheckedResponse || responseCode.statusCode != 200) {
            attempt++;
            if (attempt < maxRetries) {
                NSLog(@"[DCChannel] afterMessage request failed, retrying (%ld/%ld)...", (long)attempt, (long)maxRetries);
                [NSThread sleepForTimeInterval:1.0];
                uncheckedResponse = nil;
            }
        } else {
            break;
        }
    }

    response = [DCTools checkData:uncheckedResponse withError:error];
    dispatch_sync(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].networkActivityIndicatorVisible = NO;
    });

    if (!response || responseCode == nil || responseCode.statusCode != 200) {
        return nil;
    }

   // JSON decoding is pure Foundation work; keep it off the UI thread.
   CFAbsoluteTime jsonStart = CFAbsoluteTimeGetCurrent();
   NSError *parseError = nil;
   NSArray *parsedResponse =
       [NSJSONSerialization JSONObjectWithData:response
                                       options:0
                                         error:&parseError];

   if (parseError) {
       NSLog(@"Error: %@", parseError);
       return nil;
   }
   if (![parsedResponse isKindOfClass:[NSArray class]]) return nil;
   if (parsedResponse.count <= 0) {
       return [NSArray array];
   }

   CFAbsoluteTime jsonElapsed = CFAbsoluteTimeGetCurrent() - jsonStart;
   [self publishRetrievedMessageActivity:parsedResponse token:requestToken];

   // Keep model/UI-backed conversion on main, but defer legacy sizing.
   // Each message is its own main-queue slice so slow message parsing does not
   // monopolize the UI thread for the full history page.
   CFAbsoluteTime convertStart = CFAbsoluteTimeGetCurrent();

   static NSArray *joinMessages;
   static dispatch_once_t onceToken;
   dispatch_once(&onceToken, ^{
       joinMessages = @[
           @"%@ joined the party.",
           @"%@ is here.",
           @"Welcome, %@. We hope you brought pizza.",
           @"A wild %@ appeared.",
           @"%@ just landed.",
           @"%@ just slid into the server.",
           @"%@ just showed up!",
           @"Welcome %@. Say hi!",
           @"%@ hopped into the server.",
           @"Everyone welcome %@!",
           @"Glad you're here, %@.",
           @"Good to see you, %@.",
           @"Yay you made it, %@!",
       ];
   });

   NSUInteger messageIndex = 0;
   for (NSDictionary *jsonMessage in parsedResponse) {
       @autoreleasepool {
           __block DCMessage *convertedMessage = nil;
           dispatch_sync(dispatch_get_main_queue(), ^{
               convertedMessage =
                    [DCTools convertJsonMessage:jsonMessage
                                     deferLegacyLayout:YES
                                               channel:self];

                NSString *messageType = [jsonMessage objectForKey:@"type"];

                if ([messageType intValue] == DCMessageTypeRecipientAdd) {
                    NSArray *mentions     = [jsonMessage objectForKey:@"mentions"];
                    NSDictionary *mention = mentions.firstObject;
                    // NSString *targetName = [mentions
                            NSString *targetUsername =
                        [mention objectForKey:@"global_name"];
                    if ([targetUsername isKindOfClass:[NSNull class]]) {
                        targetUsername = @"Deleted User";
                    }
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ added %@ to the group conversation.",
                                         [convertedMessage.author displayName],
                                         targetUsername];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 40;
                } else if ([messageType intValue] == DCMessageTypeRecipientRemove) {
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ left the group conversation.",
                                         [convertedMessage.author displayName]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 40;
                } else if ([messageType intValue] == DCMessageTypeChannelNameChange) {
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ changed the group name to %@.",
                                         [convertedMessage.author displayName],
                                         [jsonMessage objectForKey:@"content"]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 30;
                } else if ([messageType intValue] == DCMessageTypeChannelIconChange) {
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ changed the group icon.",
                                         [convertedMessage.author displayName]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 15;
                } else if ([messageType intValue] == DCMessageTypeChannelPinnedMessage) {
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ pinned a message to this channel.",
                                         [convertedMessage.author displayName]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 40;
                } else if ([messageType intValue] == DCMessageTypeUserJoin) {
                    static dispatch_once_t dateFormatOnceToken;
                    static NSDateFormatter *dateFormatter;
                    dispatch_once(&dateFormatOnceToken, ^{
                        dateFormatter = [NSDateFormatter new];
                        dateFormatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSSSS+00':'00";
                        dateFormatter.timeZone     = [NSTimeZone timeZoneWithName:@"GMT"];
                        dateFormatter.locale     = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
                    });
                    NSDate *timestamp = [dateFormatter dateFromString:[jsonMessage objectForKey:@"timestamp"]];
                    uint64_t time = [timestamp timeIntervalSince1970] * 1000; // ms
                    convertedMessage.content       = [NSString
                        stringWithFormat:joinMessages[time % joinMessages.count],
                                         [convertedMessage.author displayName]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 20;
                } else if ([messageType intValue] == DCMessageTypeGuildBoost) {
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ just boosted the server!",
                                         [convertedMessage.author displayName]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 20;
                } else if ([messageType intValue] == DCMessageTypeThreadCreated) {
                    convertedMessage.content       = [NSString
                        stringWithFormat:@"%@ started a thread: 'placeholder'. See all 'placeholder'.",
                                         [convertedMessage.author displayName]];
                    float contentWidth             = UIScreen.mainScreen.bounds.size.width - 63;
                    CGSize textSize                = [convertedMessage.content
                             sizeWithFont:[UIFont systemFontOfSize:14]
                        constrainedToSize:CGSizeMake(contentWidth, MAXFLOAT)
                            lineBreakMode:NSLineBreakByWordWrapping];
                    convertedMessage.contentHeight = textSize.height + 20;
                }
               if (convertedMessage) {
                   [messages insertObject:convertedMessage atIndex:0];
               }
           });
       }

       messageIndex++;
       if ([DCTools isOriginalIPad] && messageIndex < parsedResponse.count) {
           [NSThread sleepForTimeInterval:0.001];
       }
   }
    NSLog(@"[ChatPerf] REST newer parse %.3fs off-main, convert %.3fs sliced-main (%lu msgs)",
          jsonElapsed,
          CFAbsoluteTimeGetCurrent() - convertStart,
          (unsigned long)messages.count);

    return messages.count > 0 ? messages : nil;
}

// Fixed-width cache representation of Discord's permission-overwrite entries.
// Runtime permissionOverwrites remains an NSArray of API-shaped dictionaries.
// Each record stores type (1 byte), id, allow and deny (8 bytes each).
static NSUInteger DCCompactOverwritesDecodedChannels = 0;
static NSUInteger DCCompactOverwritesDecodedEntries = 0;
static NSUInteger DCCompactOverwritesDecodedBytes = 0;


static NSString *DCCacheDecimalString(uint64_t value) {
    char buffer[20];
    char *end = buffer + sizeof(buffer);
    char *cursor = end;
    do {
        *--cursor = (char)('0' + value % 10);
        value /= 10;
    } while (value);
    return [[NSString alloc] initWithBytes:cursor length:(NSUInteger)(end - cursor)
                                 encoding:NSASCIIStringEncoding];
}

static BOOL DCParseCacheUnsigned64(id value, uint64_t *number) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    const char *digits = [(NSString *)value UTF8String];
    if (!digits || !*digits || (digits[0] == '0' && digits[1] != '\0')) return NO;
    uint64_t result = 0;
    for (const unsigned char *p = (const unsigned char *)digits; *p; ++p) {
        if (*p < '0' || *p > '9') return NO;
        uint64_t digit = *p - '0';
        if (result > UINT64_MAX / 10 ||
            (result == UINT64_MAX / 10 && digit > UINT64_MAX % 10)) return NO;
        result = result * 10 + digit;
    }
    *number = result;
    return YES;
}

static void DCWriteCacheUInt64(uint8_t *bytes, uint64_t value) {
    for (NSUInteger i = 0; i < 8; ++i) {
        bytes[i] = (uint8_t)(value & 0xff);
        value >>= 8;
    }
}

static uint64_t DCReadCacheUInt64(const uint8_t *bytes) {
    uint64_t value = 0;
    for (NSInteger i = 7; i >= 0; --i) value = (value << 8) | bytes[i];
    return value;
}

static BOOL DCEncodeOverwrite(id object, uint8_t *bytes) {
    if (![object isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *entry = object;
    if (entry.count != 4) return NO;
    id typeValue = [entry objectForKey:@"type"];
    if (![typeValue isKindOfClass:[NSNumber class]]) return NO;
    NSInteger type = [typeValue integerValue];
    if (type != 0 && type != 1) return NO;
    uint64_t identifier = 0, allow = 0, deny = 0;
    if (!DCParseCacheUnsigned64([entry objectForKey:@"id"], &identifier) ||
        !DCParseCacheUnsigned64([entry objectForKey:@"allow"], &allow) ||
        !DCParseCacheUnsigned64([entry objectForKey:@"deny"], &deny)) return NO;
    bytes[0] = (uint8_t)type;
    DCWriteCacheUInt64(bytes + 1, identifier);
    DCWriteCacheUInt64(bytes + 9, allow);
    DCWriteCacheUInt64(bytes + 17, deny);
    return YES;
}

static NSData *DCPackChannelOverwritesReusingData(NSArray *overwrites, NSData *cachedData) {
    if (!overwrites.count || overwrites.count > 100000) return nil;
    NSUInteger length = 5 + overwrites.count * 25;
    const uint8_t *cachedBytes = cachedData.length == length ? cachedData.bytes : NULL;
    if (cachedBytes && memcmp(cachedBytes, "DCOW\x01", 5) != 0) cachedBytes = NULL;
    NSMutableData *packed = nil;
    NSUInteger offset = 5;
    for (id object in overwrites) {
        uint8_t record[25];
        if (!DCEncodeOverwrite(object, record)) return nil;
        if (!packed && (!cachedBytes || memcmp(cachedBytes + offset, record, 25) != 0)) {
            packed = [NSMutableData dataWithLength:length];
            memcpy(packed.mutableBytes, cachedBytes ? cachedBytes : (const uint8_t *)"DCOW\x01", offset);
        }
        if (packed) memcpy((uint8_t *)packed.mutableBytes + offset, record, 25);
        offset += 25;
    }
    return packed ? [packed copy] : cachedData;
}

static NSData *DCPackChannelOverwrites(NSArray *overwrites) {
    return DCPackChannelOverwritesReusingData(overwrites, nil);
}

static BOOL DCValidatePackedOverwrites(NSData *data) {
    NSUInteger length = data.length;
    if (length < 5 || (length - 5) % 25 != 0 || (length - 5) / 25 > 100000) return NO;
    const uint8_t *bytes = data.bytes;
    if (memcmp(bytes, "DCOW\x01", 5) != 0) return NO;
    for (NSUInteger offset = 5; offset < length; offset += 25) {
        if (bytes[offset] > 1) return NO;
    }
    return YES;
}

static NSArray *DCUnpackChannelOverwrites(NSData *data) {
    const NSUInteger headerSize = 5;
    const NSUInteger recordSize = 25;
    NSUInteger length = data.length;
    const uint8_t *bytes = data.bytes;
    NSUInteger count = (length - headerSize) / recordSize;
    NSMutableArray *overwrites = [NSMutableArray arrayWithCapacity:count];
    for (NSUInteger i = 0; i < count; ++i) {
        const uint8_t *record = bytes + headerSize + i * recordSize;
        [overwrites addObject:@{@"id": DCCacheDecimalString(DCReadCacheUInt64(record + 1)),
                                @"allow": DCCacheDecimalString(DCReadCacheUInt64(record + 9)),
                                @"deny": DCCacheDecimalString(DCReadCacheUInt64(record + 17)),
                                @"type": record[0] ? @1 : @0}];
    }
    return [overwrites copy];
}

- (NSArray *)permissionOverwrites {
    @synchronized (self) {
        if (!_permissionOverwrites && self.packedPermissionOverwrites) {
            _permissionOverwrites = DCUnpackChannelOverwrites(self.packedPermissionOverwrites);
            NSLog(@"[OverwritePerf] hydrated %lu entries main=%d",
                  (unsigned long)_permissionOverwrites.count, [NSThread isMainThread]);
        }
        return _permissionOverwrites;
    }
}

+ (NSData *)packedOverwritesForArray:(NSArray *)overwrites {
    return DCPackChannelOverwrites(overwrites);
}

+ (NSData *)packedOverwritesForArray:(NSArray *)overwrites reusingData:(NSData *)cachedData {
    return DCPackChannelOverwritesReusingData(overwrites, cachedData);
}

- (NSData *)packedOverwriteSnapshot {
    @synchronized (self) {
        return self.packedPermissionOverwrites;
    }
}

- (void)applyPreparedOverwrites:(NSArray *)overwrites packedData:(NSData *)packedData {
    @synchronized (self) {
        if (packedData) {
            if ([self.packedPermissionOverwrites isEqual:packedData]) return;
            _permissionOverwrites = nil;
            self.packedPermissionOverwrites = packedData;
        } else {
            if (!self.packedPermissionOverwrites &&
                (_permissionOverwrites == overwrites || [_permissionOverwrites isEqual:overwrites])) return;
            _permissionOverwrites = [overwrites copy];
            self.packedPermissionOverwrites = nil;
        }
        self.metadataRevisionToken = nil;
    }
}

- (void)setPermissionOverwrites:(NSArray *)overwrites {
    @synchronized (self) {
        if (_permissionOverwrites == overwrites && !self.packedPermissionOverwrites) return;
        if (_permissionOverwrites && [_permissionOverwrites isEqual:overwrites]) return;
        if (self.packedPermissionOverwrites && overwrites) {
            NSData *packed = DCPackChannelOverwrites(overwrites);
            if ([packed isEqual:self.packedPermissionOverwrites]) return;
        }
        _permissionOverwrites = [overwrites copy];
        self.packedPermissionOverwrites = nil;
        self.metadataRevisionToken = nil;
    }
}

- (void)copyPermissionOverwritesToChannel:(DCChannel *)channel {
    @synchronized (self) {
        channel.permissionOverwrites = _permissionOverwrites;
        channel.packedPermissionOverwrites = self.packedPermissionOverwrites;
        channel.metadataRevisionToken = nil;
    }
}

- (id)permissionOverwriteCacheValue {
    @synchronized (self) {
        if (self.packedPermissionOverwrites.length > 5) return self.packedPermissionOverwrites;
        if (!_permissionOverwrites.count) return @[];
        return DCPackChannelOverwrites(_permissionOverwrites) ?: (id)_permissionOverwrites;
    }
}

+ (void)resetCompactOverwriteCacheStats {
    DCCompactOverwritesDecodedChannels = 0;
    DCCompactOverwritesDecodedEntries = 0;
    DCCompactOverwritesDecodedBytes = 0;
}

+ (void)finishCompactOverwriteCacheDecode {
    NSLog(@"[GuildCachePerf] deferred overwrites %lu channels, %lu entries",
          (unsigned long)DCCompactOverwritesDecodedChannels,
          (unsigned long)DCCompactOverwritesDecodedEntries);
}

+ (void)getCompactOverwriteCacheChannels:(NSUInteger *)channels
                                 entries:(NSUInteger *)entries
                                  bytes:(NSUInteger *)bytes {
    if (channels) *channels = DCCompactOverwritesDecodedChannels;
    if (entries) *entries = DCCompactOverwritesDecodedEntries;
    if (bytes) *bytes = DCCompactOverwritesDecodedBytes;
}

#pragma mark - Compact guild channel records

- (NSArray *)compactCacheRecord {
    if (self.type == DCChannelTypeDM || self.type == DCChannelTypeGroupDM ||
        self.recipients.count || self.recipientIDs.count) return nil;
    if (![self.snowflake isKindOfClass:[NSString class]] || !self.snowflake.length) return nil;
    // Empty arrays represent absent optional strings without losing empty strings.
    NSUInteger flags = (self.muted ? 1 : 0) | (self.readable ? 2 : 0) | (self.writeable ? 4 : 0);
    return @[self.snowflake, self.parentID ?: (id)@[], self.name ?: (id)@[],
             self.lastMessageId ?: (id)@[], self.lastReadMessageId ?: (id)@[],
             @(self.mentionCount), @(flags), @(self.type), @(self.position),
             self.iconID ?: (id)@[], [self permissionOverwriteCacheValue]];
}

- (id)initWithCompactCacheRecord:(NSArray *)record {
    CFAbsoluteTime decodeStart = DCCacheGuildProfileBegin();
    if (![record isKindOfClass:[NSArray class]] || record.count != 11) return nil;
    if (![[record objectAtIndex:0] isKindOfClass:[NSString class]] || ![[record objectAtIndex:0] length]) return nil;
    for (NSUInteger i = 1; i <= 9; ++i) {
        id value = [record objectAtIndex:i];
        if (i >= 5 && i <= 8) {
            if (![value isKindOfClass:[NSNumber class]]) return nil;
        } else if (![value isKindOfClass:[NSString class]] &&
                   !([value isKindOfClass:[NSArray class]] && ![value count])) return nil;
    }
    NSUInteger flags = [[record objectAtIndex:6] unsignedIntegerValue];
    if (flags > 7) return nil;
    NSInteger type = [[record objectAtIndex:7] integerValue];
    if (type == DCChannelTypeDM || type == DCChannelTypeGroupDM) return nil;
    self = [super init];
    if (self) {
        _mentionCount = MAX(0, [[record objectAtIndex:5] integerValue]);
        self.snowflake = [record objectAtIndex:0];
        self.parentID = [[record objectAtIndex:1] isKindOfClass:[NSString class]] ? [record objectAtIndex:1] : nil;
        self.name = [[record objectAtIndex:2] isKindOfClass:[NSString class]] ? [record objectAtIndex:2] : nil;
        self.lastMessageId = [[record objectAtIndex:3] isKindOfClass:[NSString class]] ? [record objectAtIndex:3] : nil;
        self.lastReadMessageId = [[record objectAtIndex:4] isKindOfClass:[NSString class]] ? [record objectAtIndex:4] : nil;
        self.muted = (flags & 1) != 0;
        self.readable = (flags & 2) != 0;
        self.writeable = (flags & 4) != 0;
        self.type = (DCChannelType)type;
        self.position = [[record objectAtIndex:8] integerValue];
        self.iconID = [[record objectAtIndex:9] isKindOfClass:[NSString class]] ? [record objectAtIndex:9] : nil;
        CFAbsoluteTime overwritesStart = DCCacheGuildProfileBegin();
        id overwrites = [record objectAtIndex:10];
        if ([overwrites isKindOfClass:[NSData class]]) {
            if (!DCValidatePackedOverwrites(overwrites)) return nil;
            self.packedPermissionOverwrites = overwrites;
            ++DCCompactOverwritesDecodedChannels;
            DCCompactOverwritesDecodedEntries += ([overwrites length] - 5) / 25;
            DCCompactOverwritesDecodedBytes += [overwrites length];
        } else if ([overwrites isKindOfClass:[NSArray class]]) {
            self.permissionOverwrites = overwrites;
        } else return nil;
        DCCacheGuildProfileStep(DCCacheGuildDecodeStepOverwrites, overwritesStart);
    }
    DCCacheGuildProfileEnd(DCCacheGuildObjectTypeChannel, decodeStart);
    return self;
}

#pragma mark - NSCoding

- (void)encodeWithCoder:(NSCoder *)aCoder {
    [aCoder encodeObject:self.snowflake         forKey:@"snowflake"];
    [aCoder encodeObject:self.parentID          forKey:@"parentID"];
    [aCoder encodeObject:self.name              forKey:@"name"];
    [aCoder encodeObject:self.lastMessageId     forKey:@"lastMessageId"];
    [aCoder encodeObject:self.lastReadMessageId forKey:@"lastReadMessageId"];
    [aCoder encodeInteger:self.mentionCount     forKey:@"mentionCount"];
    [aCoder encodeBool:self.muted               forKey:@"muted"];
    [aCoder encodeBool:self.readable            forKey:@"readable"];
    [aCoder encodeBool:self.writeable           forKey:@"writeable"];
    id overwrites = [self permissionOverwriteCacheValue];
    if ([overwrites isKindOfClass:[NSData class]]) {
        [aCoder encodeObject:overwrites forKey:@"permissionOverwritesCompact"];
    } else if ([overwrites count]) {
        [aCoder encodeObject:overwrites forKey:@"permissionOverwrites"];
    }
    [aCoder encodeInteger:self.type             forKey:@"type"];
    [aCoder encodeInteger:self.position         forKey:@"position"];
    [aCoder encodeObject:self.iconID            forKey:@"iconID"];

    // Persist DM relationships by snowflake, never by archiving DCUser objects.
    // Preserve the durable ID set when present; otherwise derive it from the
    // live canonical recipients before archiving.
    NSMutableArray *recipientIDs = [NSMutableArray array];
    if (self.recipientIDs.count > 0) {
        // Keep the full durable relationship set even if a cold restore could
        // only relink a subset of users from an older/incomplete user cache.
        [recipientIDs addObjectsFromArray:self.recipientIDs];
    } else {
        for (id recipient in self.recipients) {
            if ([recipient respondsToSelector:@selector(snowflake)]) {
                NSString *userID = [recipient snowflake];
                if (userID.length > 0) [recipientIDs addObject:userID];
            }
        }
    }
    [aCoder encodeObject:recipientIDs forKey:@"recipientIDs"];

    // Keep the old display-name field for backwards compatibility with older
    // Discord Classic builds that may read this archive. It is not used for
    // relationship reconstruction because names are not stable identifiers.
    NSMutableArray *recipientNames = [NSMutableArray array];
    for (id recipient in self.recipients) {
        if ([recipient respondsToSelector:@selector(displayName)]) {
            NSString *name = [recipient displayName];
            if (name) [recipientNames addObject:name];
        }
    }
    [aCoder encodeObject:recipientNames forKey:@"recipientNames"];
}

- (id)initWithCoder:(NSCoder *)aDecoder {
    CFAbsoluteTime decodeStart = DCCacheGuildProfileBegin();
    self = [super init];
    if (self) {
        self.mentionCount      = [aDecoder decodeIntegerForKey:@"mentionCount"];
        self.snowflake         = [aDecoder decodeObjectForKey:@"snowflake"];
        id decodedParentID     = [aDecoder decodeObjectForKey:@"parentID"];
        self.parentID          = [decodedParentID isKindOfClass:[NSString class]] ? decodedParentID : nil;
        self.name              = [aDecoder decodeObjectForKey:@"name"];
        self.lastMessageId     = [aDecoder decodeObjectForKey:@"lastMessageId"];
        self.lastReadMessageId = [aDecoder decodeObjectForKey:@"lastReadMessageId"];
        self.muted             = [aDecoder decodeBoolForKey:@"muted"];
        self.readable          = [aDecoder containsValueForKey:@"readable"]
            ? [aDecoder decodeBoolForKey:@"readable"] : YES;
        self.writeable         = [aDecoder containsValueForKey:@"writeable"]
            ? [aDecoder decodeBoolForKey:@"writeable"] : YES;
        CFAbsoluteTime overwritesStart = DCCacheGuildProfileBegin();
        id compact = [aDecoder decodeObjectForKey:@"permissionOverwritesCompact"];
        if (compact) {
            if (![compact isKindOfClass:[NSData class]]) {
                [NSException raise:NSInvalidArgumentException
                            format:@"Invalid compact channel permission cache type"];
            }
            if (!DCValidatePackedOverwrites(compact)) {
                [NSException raise:NSInvalidArgumentException
                            format:@"Invalid compact channel permission cache data"];
            }
            self.packedPermissionOverwrites = [compact copy];
            ++DCCompactOverwritesDecodedChannels;
            DCCompactOverwritesDecodedEntries += ([compact length] - 5) / 25;
            DCCompactOverwritesDecodedBytes += [compact length];
        } else {
            id decodedOverwrites = [aDecoder decodeObjectForKey:@"permissionOverwrites"];
            self.permissionOverwrites = [decodedOverwrites isKindOfClass:[NSArray class]]
                ? decodedOverwrites : [NSArray array];
        }
        DCCacheGuildProfileStep(DCCacheGuildDecodeStepOverwrites, overwritesStart);
        self.type              = (DCChannelType)[aDecoder decodeIntegerForKey:@"type"];
        self.position          = [aDecoder decodeIntegerForKey:@"position"];
        self.iconID            = [aDecoder decodeObjectForKey:@"iconID"];
        self.recipientIDs      = [aDecoder decodeObjectForKey:@"recipientIDs"];
        // Recipient objects are linked after cached users are hydrated.
        // Guild channels do not need empty recipient or user arrays.
        // Older archives contain only recipientNames. Those names are left as
        // display fallback in self.name; after one live READY the archive will
        // be rewritten with stable recipientIDs.
    }
    DCCacheGuildProfileEnd(DCCacheGuildObjectTypeChannel, decodeStart);
    return self;
}

@end

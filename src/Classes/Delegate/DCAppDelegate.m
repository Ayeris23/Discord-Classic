//
//  DCAppDelegate.m
//  Discord Classic
//
//  Created by bag.xml on 3/2/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

#import "DCFontManager.h"
#import "DCInterfaceStyle.h"
#import "DCAppDelegate.h"
#include "SDWebImageManager.h"
#include <UIKit/UIKit.h>
#import "UIDeviceAdditions.h"
#import "DCServerCommunicator.h"
#import "DCUser.h"
#import "DCRole.h"
#import "DCCacheManager.h"
#import "DCResourceManager.h"
#import "DCChatMediaManager.h"
#import "DCGuild.h"
#import "DCChannel.h"
#import "DCContentManager.h"
#import "DCMessageStore.h"
#import "DCMenuViewController.h"
#import "APLSlideMenuViewController.h"
#import "DCChatViewController.h"
#import "DCMarkdownParser.h"
#import "NSString+Emojize.h"
#import "DCTools.h"
#import "DCImageViewController.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioSession.h>

#if defined(DEBUG) && defined(__arm__) && !defined(__arm64__)
#import <mach/mach.h>
#import <mach/arm/thread_status.h>
#import <libkern/OSAtomic.h>
#import <pthread.h>
#import <dlfcn.h>
#import <string.h>

static volatile int32_t DCRuntimeWatchActive = 0;
static volatile int32_t DCRuntimeWatchAcknowledged = 0;

static NSUInteger DCRuntimeCaptureMainStack(thread_t thread, uintptr_t low, uintptr_t high,
                                          uintptr_t *frames, NSUInteger capacity) {
    NSUInteger count = 0;
    if (thread_suspend(thread) != KERN_SUCCESS) return 0;
    arm_thread_state_t state;
    mach_msg_type_number_t stateCount = ARM_THREAD_STATE_COUNT;
    if (thread_get_state(thread, ARM_THREAD_STATE, (thread_state_t)&state, &stateCount) == KERN_SUCCESS) {
#if __DARWIN_UNIX03
        uintptr_t fp = state.__r[7];
        frames[count++] = state.__pc;
        frames[count++] = state.__lr;
#else
        uintptr_t fp = state.r[7];
        frames[count++] = state.pc;
        frames[count++] = state.lr;
#endif
        while (count < capacity && fp >= low && fp <= high - 2 * sizeof(uintptr_t) && !(fp & 3)) {
            uintptr_t record[2];
            vm_size_t bytes = 0;
            if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof(record),
                                  (vm_address_t)record, &bytes) != KERN_SUCCESS || bytes != sizeof(record)) break;
            if (!record[1]) break;
            frames[count++] = record[1];
            if (record[0] <= fp) break;
            fp = record[0];
        }
    }
    thread_resume(thread);
    return count;
}

static void DCRuntimeWatchStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        thread_t mainThread = mach_thread_self();
        uintptr_t high = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
        uintptr_t low = high - pthread_get_stacksize_np(pthread_self());
        dispatch_queue_t queue = dispatch_queue_create("discord.runtime.watch", DISPATCH_QUEUE_SERIAL);
        static dispatch_source_t timer;
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
        __block CFAbsoluteTime queued = 0;
        __block NSUInteger samples = 0;
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(timer, ^{
            if (!DCConsoleLoggingEnabled() || !OSAtomicAdd32Barrier(0, &DCRuntimeWatchActive)) {
                queued = 0;
                samples = 0;
                return;
            }
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (!queued || OSAtomicAdd32Barrier(0, &DCRuntimeWatchAcknowledged)) {
                if (samples) NSLog(@"[RuntimeStack] main recovered after %.3fs (upper bound)", now - queued);
                queued = now;
                samples = 0;
                OSAtomicAnd32Barrier(0, (volatile uint32_t *)&DCRuntimeWatchAcknowledged);
                dispatch_async(dispatch_get_main_queue(), ^{ OSAtomicOr32Barrier(1, (volatile uint32_t *)&DCRuntimeWatchAcknowledged); });
                return;
            }
            CFTimeInterval elapsed = now - queued;
            if (samples >= 5 || elapsed < (1U << samples)) return;
            uintptr_t frames[20];
            NSUInteger count = DCRuntimeCaptureMainStack(mainThread, low, high, frames, 20);
            samples++;
            @autoreleasepool {
                NSMutableString *line = [NSMutableString stringWithFormat:@"[RuntimeStack] main wait %.3fs sample %lu frames %lu", elapsed, (unsigned long)samples, (unsigned long)count];
                for (NSUInteger i = 0; i < count; i++) {
                    uintptr_t address = frames[i] & ~(uintptr_t)1;
                    Dl_info info;
                    if (dladdr((void *)address, &info) && info.dli_fbase) {
                        const char *image = info.dli_fname ? strrchr(info.dli_fname, '/') : NULL;
                        [line appendFormat:@" | %lu %s+0x%lx %s", (unsigned long)i, image ? image + 1 : (info.dli_fname ?: "?"), (unsigned long)(address - (uintptr_t)info.dli_fbase), info.dli_sname ?: "?"];
                    } else [line appendFormat:@" | %lu 0x%lx", (unsigned long)i, (unsigned long)address];
                }
                NSLog(@"%@", line);
            }
        });
        dispatch_resume(timer);
    });
}
#endif

@interface DCAppDelegate ()
@property (assign, nonatomic) BOOL shouldReload;
@property (strong, nonatomic) NSMutableDictionary *badgeMentionsByChannel;
@property (assign, nonatomic) NSInteger totalBadgeMentions;
@property (nonatomic, copy) NSString *coldStartHydrationToken;
@property (nonatomic, strong) NSArray *coldStartIconGuilds;
@property (nonatomic, assign) BOOL coldStartHydrationPending;
@property (nonatomic, assign) BOOL remoteNotificationRegistrationPending;
@property (nonatomic, assign) BOOL coldStartPriorityPending;
@property (nonatomic, assign) BOOL chatParserPrewarmPending;
@property (nonatomic, assign) BOOL coldStartPriorityTimerScheduled;
@property (nonatomic, copy) void (^pendingCachedUserPublication)(void);
@end

static volatile int32_t DCConsoleLogEnabledFlag = 0;
static DTLogBlock DCOriginalDTLogHandler = nil;

BOOL DCConsoleLoggingEnabled(void) {
    return DCConsoleLogEnabledFlag != 0;
}

void DCSetConsoleLoggingEnabled(BOOL enabled) {
    static dispatch_once_t handlerToken;
    dispatch_once(&handlerToken, ^{
        DCOriginalDTLogHandler = [DTLogHandler copy];
    });
    DCConsoleLogEnabledFlag = enabled ? 1 : 0;
    DTLogSetLoggerBlock(enabled ? DCOriginalDTLogHandler : nil);
}

static void DCConfigureMediaAudioSession(void) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;

    if ([session respondsToSelector:@selector(setCategory:withOptions:error:)]) {
        [session setCategory:AVAudioSessionCategoryPlayback
                 withOptions:AVAudioSessionCategoryOptionMixWithOthers
                       error:&error];
    } else {
        [session setCategory:AVAudioSessionCategoryPlayback error:&error];

        UInt32 allowMixing = 1;
        OSStatus status = AudioSessionSetProperty(
            kAudioSessionProperty_OverrideCategoryMixWithOthers,
            sizeof(allowMixing),
            &allowMixing);
        if (status != noErr) {
            NSLog(@"[Audio] Could not enable media mixing: %ld", (long)status);
        }
    }

    if (error) {
        NSLog(@"[Audio] Could not configure media audio session: %@", error);
    }
}

static UIImage *DCDefaultPrivateChannelIcon(DCChannel *channel) {
    if (!channel.snowflake.length) return nil;

    // All fallback DM icons share six source images. Build each list tile once.
    static NSArray *processedDefaults = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray *images = [NSMutableArray arrayWithCapacity:6];
        for (UIImage *avatar in [DCUser defaultAvatars]) {
            UIImage *processed = [DCContentManager processedIcon:avatar
                                                        context:DCAssetContextList];
            [images addObject:processed ?: avatar];
        }
        processedDefaults = [images copy];
    });

    unsigned long long channelID = [channel.snowflake longLongValue];
    NSUInteger selector = (NSUInteger)((channelID >> 22) % 6);
    return selector < processedDefaults.count
        ? [processedDefaults objectAtIndex:selector] : nil;
}

static void DCHydrateCachedPrivateChannelIcon(DCChannel *channel) {
    if (!channel || !channel.snowflake.length) return;

    channel.icon = DCDefaultPrivateChannelIcon(channel);

    NSString *assetURLString = nil;
    if (channel.iconID.length > 0) {
        assetURLString = [NSString stringWithFormat:
            @"https://cdn.discordapp.com/channel-icons/%@/%@.png?size=64",
            channel.snowflake, channel.iconID];
    } else if (channel.recipients.count > 0) {
        DCUser *recipient = [channel.recipients objectAtIndex:0];
        if (recipient.avatarID.length > 0) {
            assetURLString = [NSString stringWithFormat:
                @"https://cdn.discordapp.com/avatars/%@/%@.png?size=64",
                recipient.snowflake, recipient.avatarID];
        } else {
            int selector = 0;
            if (recipient.discriminator == 0) {
                NSNumber *longId = @([recipient.snowflake longLongValue]);
                selector = (int)(([longId longLongValue] >> 22) % 6);
            } else {
                selector = (int)(recipient.discriminator % 5);
            }
            channel.icon = [DCContentManager processedIcon:
                [[DCUser defaultAvatars] objectAtIndex:selector]
                                                  context:DCAssetContextList];
        }
    }

    if (!assetURLString.length) return;
    NSURL *assetURL = [NSURL URLWithString:assetURLString];
    if (!assetURL) return;

    [[SDWebImageManager sharedManager]
        downloadImageWithURL:assetURL
                     options:0
                    progress:nil
                   completed:^(UIImage *image, NSError *error, SDImageCacheType cacheType,
                               BOOL finished, NSURL *imageURL) {
                       if (!image || !finished) return;
                       dispatch_async(dispatch_get_main_queue(), ^{
                           channel.icon = [DCContentManager processedIcon:image
                                                                  context:DCAssetContextList];
                           [NSNotificationCenter.defaultCenter
                               postNotificationName:@"RELOAD CHANNEL LIST"
                                             object:nil];
                       });
                   }];
}

@implementation DCAppDelegate

- (NSUInteger)application:(UIApplication *)application
    supportedInterfaceOrientationsForWindow:(UIWindow *)window {
    if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad) {
        return UIInterfaceOrientationMaskAllButUpsideDown;
    }

    // Full-screen media may rotate on phones while the rest of the app remains
    // portrait-only. The presenting controller restores the portrait policy when
    // the viewer or player closes.
    if ([DCImageViewController isImageViewerActive] ||
        [DCChatViewController isVideoPlayerActive]) {
        return UIInterfaceOrientationMaskAllButUpsideDown;
    }

    return UIInterfaceOrientationMaskPortrait;
}

- (DCMenuViewController *)mainMenuViewControllerForRoot:(UIViewController *)root {
    UIViewController *menuContainer = root;

    if ([root isKindOfClass:[APLSlideMenuViewController class]]) {
        menuContainer = ((APLSlideMenuViewController *)root).leftMenuViewController;
    } else if ([root isKindOfClass:[UISplitViewController class]]) {
        UISplitViewController *splitViewController = (UISplitViewController *)root;
        if (splitViewController.viewControllers.count == 0) return nil;
        menuContainer = [splitViewController.viewControllers objectAtIndex:0];
    }

    if ([menuContainer isKindOfClass:[UINavigationController class]]) {
        UINavigationController *navigationController =
            (UINavigationController *)menuContainer;
        if (navigationController.viewControllers.count == 0) return nil;
        menuContainer = [navigationController.viewControllers objectAtIndex:0];
    }

    return [menuContainer isKindOfClass:[DCMenuViewController class]]
        ? (DCMenuViewController *)menuContainer
        : nil;
}

- (DCChatViewController *)mainSplitChatViewController {
    UIViewController *root = self.window.rootViewController;
    if (![root isKindOfClass:[UISplitViewController class]]) return nil;

    UISplitViewController *splitViewController = (UISplitViewController *)root;
    if (splitViewController.viewControllers.count < 2) return nil;

    UIViewController *detailContainer =
        [splitViewController.viewControllers objectAtIndex:1];
    if ([detailContainer isKindOfClass:[UINavigationController class]]) {
        UINavigationController *navigationController =
            (UINavigationController *)detailContainer;
        if (navigationController.viewControllers.count == 0) return nil;
        detailContainer = [navigationController.viewControllers objectAtIndex:0];
    }

    return [detailContainer isKindOfClass:[DCChatViewController class]]
        ? (DCChatViewController *)detailContainer
        : nil;
}

// Restore the last server/DM list from the already-decoded cached guild graph
// before the menu is ever presented. A missing saved snowflake means DMs.
- (void)restoreCachedMenuGuildSelectionIfPossibleForRoot:(UIViewController *)root {
    DCMenuViewController *menu = [self mainMenuViewControllerForRoot:root];
    if (!menu) return;

    NSString *savedGuildID = [[DCCacheManager sharedInstance] loadLastSelectedGuildID];
    DCGuild *selectedGuild = nil;
    DCGuild *privateGuild = nil;

    for (DCGuild *guild in DCServerCommunicator.sharedInstance.guilds) {
        BOOL isPrivateGuild = (guild.snowflake == nil &&
            [guild.name isEqualToString:@"Direct Messages"]);
        if (isPrivateGuild) privateGuild = guild;

        if (savedGuildID.length > 0 &&
            [guild.snowflake isEqualToString:savedGuildID]) {
            selectedGuild = guild;
            break;
        }
    }

    if (!selectedGuild) {
        selectedGuild = privateGuild;
        if (savedGuildID.length > 0) {
            DBGLOG(@"[ColdStart] Saved guild %@ is not in cache; using Direct Messages",
                   savedGuildID);
            [[DCCacheManager sharedInstance] clearLastSelectedGuild];
        }
    }

    if (!selectedGuild) return;

    menu.selectedGuild = selectedGuild;
    DCServerCommunicator.sharedInstance.selectedGuild = selectedGuild;

    if (selectedGuild.snowflake.length > 0)
        DBGLOG(@"[ColdStart] Restored last selected guild %@", selectedGuild.snowflake);
}

// Build the initial navigation state before UIKit presents the storyboard.
- (BOOL)restoreCachedChatNavigationStackIfPossibleForRoot:(UIViewController *)root {
    if (self.hackyMode) {
        return NO;
    }

    NSString *channelID =
        [[DCCacheManager sharedInstance] loadLastActiveChatChannelID];
    if (channelID.length == 0) {
        return NO;
    }

    DCMenuViewController *menu = [self mainMenuViewControllerForRoot:root];
    if (!menu) {
        return NO;
    }

    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    DCChannel *restoredChannel = [communicator.channels objectForKey:channelID];
    DCGuild *restoredGuild = restoredChannel.parentGuild;
    if (!restoredChannel || !restoredGuild) return NO;

    DCChatViewController *chat = nil;
    if ([root isKindOfClass:[APLSlideMenuViewController class]]) {
        UIViewController *content = ((APLSlideMenuViewController *)root).contentViewController;
        if ([content isKindOfClass:[UINavigationController class]]) {
            content = [[(UINavigationController *)content viewControllers] firstObject];
        }
        if (![content isKindOfClass:[DCChatViewController class]]) return NO;
        chat = (DCChatViewController *)content;
    } else {
        chat = [self mainSplitChatViewController];
    }
    if (chat) {
        menu.selectedGuild = restoredGuild;
        menu.selectedChannel = restoredChannel;
        communicator.selectedGuild = restoredGuild;
        communicator.selectedChannel = restoredChannel;
        [menu markColdChatRestoreHandled];
        [DCInterfaceStyle setNavigationTitle:restoredChannel.name forItem:chat.navigationItem];
        DBGLOG(@"[ColdStart] Preloaded detail for chat %@", channelID);
        return YES;
    }

    if (![root isKindOfClass:[UINavigationController class]]) return NO;

    UINavigationController *navigationController =
        (UINavigationController *)root;
    UIStoryboard *storyboard = menu.storyboard;
    if (!storyboard) {
        return NO;
    }

    @try {
        UIViewController *candidate =
            [storyboard instantiateViewControllerWithIdentifier:
                @"DiscordChatViewController"];
        if ([candidate isKindOfClass:[DCChatViewController class]]) {
            chat = (DCChatViewController *)candidate;
        }
    }
    @catch (NSException *exception) {
        DBGLOG(@"[ColdStart] Could not instantiate chat storyboard identifier: %@",
               exception);
        return NO;
    }

    if (!chat) {
        return NO;
    }

    menu.selectedGuild = restoredGuild;
    menu.selectedChannel = restoredChannel;
    communicator.selectedGuild = restoredGuild;
    communicator.selectedChannel = restoredChannel;
    [menu markColdChatRestoreHandled];
    [DCInterfaceStyle setNavigationTitle:restoredChannel.name forItem:chat.navigationItem];
    [navigationController setViewControllers:
        [NSArray arrayWithObjects:menu, chat, nil]
                                     animated:NO];

    DBGLOG(@"[ColdStart] Preloaded navigation stack for chat %@", channelID);
    return YES;
}

- (BOOL)isCurrentHydrationToken:(NSString *)token {
    return token.length && [self.coldStartHydrationToken isEqualToString:token] &&
        [DCServerCommunicator.sharedInstance.token isEqualToString:token];
}

- (void)relinkCachedPrivateChannels:(NSArray *)channels fromIndex:(NSUInteger)index
                             token:(NSString *)token changed:(NSUInteger)changed
                             icons:(NSUInteger)icons {
    if (![self isCurrentHydrationToken:token]) return;
    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    if ([communicator isReadyReconciliationInProgress] && ![communicator isColdResumePending]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self relinkCachedPrivateChannels:channels fromIndex:index token:token changed:changed icons:icons];
        });
        return;
    }
    CFTimeInterval started = DCPerfNow();
    NSUInteger end = MIN(index + 8, channels.count);
    for (NSUInteger i = index; i < end; i++) {
        DCChannel *channel = [channels objectAtIndex:i];
        if (!channel.recipientIDs.count || !channel.parentGuild ||
            ![communicator.guilds containsObject:channel.parentGuild] ||
            ![[channel.parentGuild channelsSnapshot] containsObject:channel]) continue;
        NSMutableArray *recipients = [NSMutableArray array];
        for (NSString *recipientID in channel.recipientIDs) {
            DCUser *recipient = [communicator userForSnowflake:recipientID];
            if (recipient) [recipients addObject:recipient];
        }
        NSMutableArray *users = [recipients mutableCopy];
        DCUser *currentUser = [communicator userForSnowflake:communicator.snowflake];
        if (currentUser) [users addObject:currentUser];
        BOOL same = channel.recipients.count == recipients.count && channel.users.count == users.count;
        if (same) {
            for (NSUInteger j = 0; j < recipients.count; j++)
                if ([channel.recipients objectAtIndex:j] != [recipients objectAtIndex:j]) { same = NO; break; }
            for (NSUInteger j = 0; same && j < users.count; j++)
                if ([channel.users objectAtIndex:j] != [users objectAtIndex:j]) { same = NO; break; }
        }
        if (!same) {
            channel.recipients = recipients;
            channel.users = users;
            changed++;
        }
        if (channel.type == DCChannelTypeDM && recipients.count == 1) {
            NSString *oldName = channel.name;
            [communicator updateDirectMessageNameForChannel:channel recipient:[recipients objectAtIndex:0]];
            if (same && ![oldName isEqualToString:channel.name]) changed++;
        }
        if (recipients.count && icons < 12 && (!channel.icon || channel.icon == DCDefaultPrivateChannelIcon(channel))) {
            DCHydrateCachedPrivateChannelIcon(channel);
            icons++;
        } else if (!channel.icon) {
            channel.icon = DCDefaultPrivateChannelIcon(channel);
        }
        if (DCPerfNow() - started >= 0.008) { end = i + 1; break; }
    }
    CFTimeInterval elapsed = DCPerfNow() - started;
    if (elapsed >= 0.012) DCPerfLog(@"HydrationPerf", @"private relink slice %.3fs", elapsed);
    if (end < channels.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self relinkCachedPrivateChannels:channels fromIndex:end token:token changed:changed icons:icons];
        });
    } else {
        DCPerfLog(@"HydrationPerf", @"private relink %lu checked %lu changed %lu icons", (unsigned long)channels.count, (unsigned long)changed, (unsigned long)icons);
        if (changed) [NSNotificationCenter.defaultCenter postNotificationName:@"RELOAD CHANNEL LIST" object:nil];
        [communicator finishCachedUserHydration];
    }
}

- (void)publishCachedUsers:(NSDictionary *)cachedUsers keys:(NSArray *)keys
                 fromIndex:(NSUInteger)index token:(NSString *)token
                   started:(CFTimeInterval)started active:(CFTimeInterval)active {
    if (![self isCurrentHydrationToken:token]) return;
    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    if ([communicator isReadyReconciliationInProgress] && ![communicator isColdResumePending]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self publishCachedUsers:cachedUsers keys:keys fromIndex:index token:token started:started active:active];
        });
        return;
    }
    CFTimeInterval sliceStarted = DCPerfNow();
    NSUInteger end = MIN(index + 32, keys.count);
    NSMutableDictionary *batch = [NSMutableDictionary dictionaryWithCapacity:end - index];
    for (NSUInteger i = index; i < end; i++) {
        NSString *key = [keys objectAtIndex:i];
        [batch setObject:[cachedUsers objectForKey:key] forKey:key];
    }
    [communicator mergeCachedUsers:batch];
    active += DCPerfNow() - sliceStarted;
    if (end < keys.count) {
        int64_t delay = [communicator isReadyReconciliationInProgress] ? 8 : 2;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self publishCachedUsers:cachedUsers keys:keys fromIndex:end token:token started:started active:active];
        });
        return;
    }
    DCPerfLog(@"HydrationPerf", @"user publication %lu records active %.3fs elapsed %.3fs", (unsigned long)keys.count, active, DCPerfNow() - started);
    NSMutableArray *channels = [NSMutableArray array];
    for (DCGuild *guild in communicator.guilds) {
        if (!guild.snowflake && [guild.name isEqualToString:@"Direct Messages"])
            [channels addObjectsFromArray:[guild channelsSnapshot]];
    }
    [self relinkCachedPrivateChannels:channels fromIndex:0 token:token changed:0 icons:0];
}

- (void)hydrateCachedUsersAfterFirstPaint {
    NSString *token = [DCServerCommunicator.sharedInstance.token copy];
    if (!token.length) return;
    DCCacheManager *cache = [DCCacheManager sharedInstance];
    NSString *resumeAccountID = [DCServerCommunicator.sharedInstance isColdResumePending] ? [DCServerCommunicator.sharedInstance.currentUserInfo.id copy] : nil;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        @autoreleasepool {
            NSDictionary *cachedUsers = [cache loadCachedUsersForAccountID:resumeAccountID];
            NSArray *keys = [cachedUsers allKeys];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self isCurrentHydrationToken:token]) return;
                if (!keys.count) {
                    if ([DCServerCommunicator.sharedInstance isColdResumePending])
                        [cache invalidateGatewayCheckpoint];
                    [DCServerCommunicator.sharedInstance finishCachedUserHydration];
                    return;
                }
                __weak DCAppDelegate *weakSelf = self;
                void (^publish)(void) = ^{
                    DCAppDelegate *delegate = weakSelf;
                    if (![delegate isCurrentHydrationToken:token]) return;
                    [delegate publishCachedUsers:cachedUsers keys:keys fromIndex:0 token:token started:DCPerfNow() active:0];
                };
                if (self.coldStartPriorityPending && ![DCServerCommunicator.sharedInstance isColdResumePending]) {
                    self.pendingCachedUserPublication = publish;
                    DCPerfLog(@"LaunchPerf", @"cached user publication waiting for startup priority release");
                } else {
                    publish();
                }
            });
        }
    });
}

- (void)hydrateCachedGuildIcons:(NSArray *)guilds fromIndex:(NSUInteger)index token:(NSString *)token {
    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    if (![self.coldStartHydrationToken isEqualToString:token] ||
        ![communicator.token isEqualToString:token]) return;
    if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
        self.coldStartIconGuilds = [guilds subarrayWithRange:NSMakeRange(index, guilds.count - index)];
        return;
    }
    if ([communicator isReadyReconciliationInProgress]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [self hydrateCachedGuildIcons:guilds fromIndex:index token:token];
        });
        return;
    }
    NSUInteger end = MIN(index + 2, guilds.count);
    NSArray *defaults = [DCUser defaultAvatars];
    for (NSUInteger i = index; i < end; i++) {
        DCGuild *guild = [guilds objectAtIndex:i];
        if (!guild.iconID.length || !guild.iconURL.length ||
            ![communicator.guilds containsObject:guild]) continue;
        // A real icon may already have arrived through live reconciliation.
        NSUInteger selector = (NSUInteger)(([guild.snowflake longLongValue] >> 22) % 6);
        if (guild.icon && selector < defaults.count && guild.icon != [defaults objectAtIndex:selector]) continue;
        [communicator loadGuildIconHash:guild.iconID forGuild:guild];
    }
    if (end < guilds.count) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self hydrateCachedGuildIcons:guilds fromIndex:end token:token];
        });
    }
}

- (void)registerDeferredRemoteNotifications {
    UIApplication *application = [UIApplication sharedApplication];
    if (!self.remoteNotificationRegistrationPending || application.applicationState != UIApplicationStateActive) return;
    self.remoteNotificationRegistrationPending = NO;
    CFTimeInterval started = DCPerfNow();
    [application registerForRemoteNotificationTypes:UIRemoteNotificationTypeBadge |
        UIRemoteNotificationTypeSound | UIRemoteNotificationTypeAlert];
    DCPerfLog(@"LaunchPerf", @"deferred remote notification registration %.3fs", DCPerfNow() - started);
}

- (void)scheduleChatParserPrewarm {
    if (self.coldStartPriorityPending) {
        self.chatParserPrewarmPending = YES;
        DCPerfLog(@"LaunchPerf", @"chat parser prewarm waiting for startup priority release");
        return;
    }
    self.chatParserPrewarmPending = NO;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        CFTimeInterval started = DCPerfNow();
        DCPerfLog(@"ChatPerf", @"Markdown/Emojize prewarm begin");
        [[DCMarkdownParser sharedParser] prewarmReusableMatchers];
        [NSString prewarmEmojizeLookup];
        DCPerfLog(@"ChatPerf", @"Markdown/Emojize prewarm %.3fs", DCPerfNow() - started);
    });
}

- (void)releaseColdStartPriorityWithReason:(NSString *)reason {
    if (!self.coldStartPriorityPending) return;
    self.coldStartPriorityPending = NO;
    DCPerfLog(@"LaunchPerf", @"startup priority released (%@)", reason);
    void (^publish)(void) = self.pendingCachedUserPublication;
    self.pendingCachedUserPublication = nil;
    if (publish) {
        if (([reason isEqualToString:@"READY"] || [reason isEqualToString:@"RESUMED"]) &&
            ![DCServerCommunicator.sharedInstance isColdResumePending])
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), publish);
        else
            publish();
    }
    [self startDeferredColdStartHydration];
    if (self.chatParserPrewarmPending) [self scheduleChatParserPrewarm];
}

- (void)handleStartupReady:(NSNotification *)notification {
    if (notification.object != DCServerCommunicator.sharedInstance ||
        !DCServerCommunicator.sharedInstance.didAuthenticate) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (DCServerCommunicator.sharedInstance.didAuthenticate &&
            [self isCurrentHydrationToken:self.coldStartHydrationToken])
            [self releaseColdStartPriorityWithReason:
                [notification.name isEqualToString:@"CONNECTION_RESTORED"] ? @"RESUMED" : @"READY"];
    });
}

- (void)startDeferredColdStartHydration {
    NSString *token = self.coldStartHydrationToken;
    BOOL validToken = [self isCurrentHydrationToken:token];
    if (!validToken) {
        self.coldStartHydrationPending = NO;
        self.coldStartIconGuilds = nil;
        self.coldStartHydrationToken = nil;
        self.coldStartPriorityPending = NO;
        self.pendingCachedUserPublication = nil;
    }
    if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) return;
    if (self.coldStartHydrationPending) {
        self.coldStartHydrationPending = NO;
        DCPerfLog(@"LaunchPerf", @"deferred cached user hydration started");
        [self hydrateCachedUsersAfterFirstPaint];
    }
    if (self.coldStartPriorityPending) {
        if (DCServerCommunicator.sharedInstance.didAuthenticate) {
            [self releaseColdStartPriorityWithReason:@"READY"];
        } else if (!self.coldStartPriorityTimerScheduled) {
            self.coldStartPriorityTimerScheduled = YES;
            DCPerfLog(@"LaunchPerf", @"startup priority waiting for READY (30s fallback)");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                if ([self isCurrentHydrationToken:token])
                    [self releaseColdStartPriorityWithReason:@"timeout"];
            });
        }
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self registerDeferredRemoteNotifications];
    });
    if (self.chatParserPrewarmPending) [self scheduleChatParserPrewarm];
    if (!validToken) return;
    NSArray *guilds = self.coldStartIconGuilds;
    self.coldStartIconGuilds = nil;
    if (guilds.count) {
        DCPerfLog(@"LaunchPerf", @"deferred guild icon hydration started (%lu guilds)", (unsigned long)guilds.count);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [self hydrateCachedGuildIcons:guilds fromIndex:0 token:token];
        });
    }
}

- (BOOL)application:(UIApplication *)application
    didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    DC_LAUNCH_SCOPE("delegate didFinishLaunching");
    CFTimeInterval phaseStarted = DCPerfNow();
    DCSetConsoleLoggingEnabled([[NSUserDefaults standardUserDefaults] boolForKey:@"developerConsoleLogging"]);
    DCConfigureMediaAudioSession();

    DC_LAUNCH_MARK(@"console/audio configuration %.3fs", DCPerfNow() - phaseStarted);
    phaseStarted = DCPerfNow();

    // App version reporting
    NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    [[NSUserDefaults standardUserDefaults] setObject:[NSString stringWithFormat:@"%@", version]
                                              forKey:@"version"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleLogOut)
                                                 name:@"DCUserDidLogOut"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(updateAppBadge)
                                                 name:@"READY"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleStartupReady:)
                                                 name:@"READY"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleStartupReady:)
                                                 name:@"CONNECTION_RESTORED"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(mentionCountDidChange:)
                                                 name:DCChannelMentionCountDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(removeBadgeChannels:)
                                                 name:@"DCBadgeChannelsRemoved"
                                               object:nil];

    self.window.backgroundColor = [UIColor clearColor];
    self.window.opaque          = NO;
    self.shouldReload           = false;
    [[NSUserDefaults standardUserDefaults] synchronize];

    self.experimental = [[NSUserDefaults standardUserDefaults] boolForKey:@"experimentalMode"];
    self.hackyMode = [[NSUserDefaults standardUserDefaults] boolForKey:@"hackyMode"];

    if (self.experimental && self.hackyMode) {
        [[NSUserDefaults standardUserDefaults] setBool:NO forKey:@"hackyMode"];
        self.hackyMode = NO;
    }

    DCServerCommunicator *communicator = DCServerCommunicator.sharedInstance;
    DCCacheManager *cache = communicator.token.length ? [DCCacheManager sharedInstance] : nil;
    UIViewController *experimentalRoot = nil;
    __block NSArray *decodedGuilds = nil;
    __block CFTimeInterval decodeElapsed = 0;
    dispatch_group_t decodeGroup = NULL;
    if (communicator.token.length && !self.hackyMode) {
        [communicator ensureLoadedUsersRegistry];
        DC_LAUNCH_MARK(@"early Gateway transport begin");
        [communicator beginColdStartConnection];
        DC_LAUNCH_MARK(@"early Gateway transport end");

        // Keep single-core and lower-memory devices on the sequential path.
        NSProcessInfo *process = [NSProcessInfo processInfo];
        if (self.experimental && process.physicalMemory >= 768ULL * 1024ULL * 1024ULL &&
            [process respondsToSelector:@selector(processorCount)] && process.processorCount > 1) {
            decodeGroup = dispatch_group_create();
            dispatch_group_async(decodeGroup, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                @autoreleasepool {
                    CFTimeInterval started = DCPerfNow();
                    decodedGuilds = [cache loadCachedGuilds];
                    decodeElapsed = DCPerfNow() - started;
                    DCPerfLog(@"LaunchPerf", @"parallel guild archive decoded (%.3fs)", decodeElapsed);
                }
            });
        }
    }

    if (self.experimental || !self.hackyMode) {
        [[DCFontManager sharedManager] prepareBundledFontsWithCompletion:nil];
    }

    if (self.experimental) {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"Experimental" bundle:nil];
        experimentalRoot = [storyboard instantiateInitialViewController];
        if (communicator.token.length) {
            // Resolve storyboard children without presenting the empty chat.
            (void)experimentalRoot.view;
        } else {
            self.window.rootViewController = experimentalRoot;
            [self.window makeKeyAndVisible];
        }
    } else if (self.hackyMode) {
        UIStoryboard *storyboard = [UIStoryboard storyboardWithName:@"Throwback" bundle:nil];
        UIViewController *initialViewController = [storyboard instantiateInitialViewController];
        self.window.rootViewController = initialViewController;
        [self.window makeKeyAndVisible];
        [UINavigationBar.appearance
            setBackgroundImage:[UIImage imageNamed:@"OldTitlebarTexture"]
                 forBarMetrics:UIBarMetricsDefault];
    }

    DC_LAUNCH_MARK(@"preferences, observers, root setup and font scheduling %.3fs", DCPerfNow() - phaseStarted);
    phaseStarted = DCPerfNow();

    // Resource budgets scale with physical memory.
    DCResourceManager *resourceManager = [DCResourceManager sharedManager];
    NSURLCache *urlCache = [[NSURLCache alloc]
        initWithMemoryCapacity:resourceManager.URLMemoryCacheBudget
                  diskCapacity:1024 * 1024 * 60
                      diskPath:nil];
    [NSURLCache setSharedURLCache:urlCache];

    SDImageCache *imageCache = [SDWebImageManager sharedManager].imageCache;
    imageCache.shouldCacheImagesInMemory = YES;
    imageCache.maxMemoryCost = resourceManager.imageMemoryCacheBudget;
    imageCache.maxMemoryCountLimit = resourceManager.imageMemoryCacheCountLimit;
    [resourceManager logResourceProfileWithReason:@"launch"];

    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFSTR("dis.cord.Discord.badgeReset"), NULL, NULL, true
    );

    DC_LAUNCH_MARK(@"resource budgets, caches and badge reset %.3fs", DCPerfNow() - phaseStarted);
    phaseStarted = DCPerfNow();
    __block BOOL launchNotificationRestored = NO;
    if (launchOptions[UIApplicationLaunchOptionsRemoteNotificationKey]) {
        NSDictionary *notification = launchOptions[UIApplicationLaunchOptionsRemoteNotificationKey];
        NSDictionary *aps          = notification[@"aps"];
        NSString *channelId        = aps[@"channelId"];
        if (channelId) {
            // A notification tap is an explicit navigation request and should
            // override whichever chat happened to be active before termination.
            [[DCCacheManager sharedInstance]
                saveLastActiveChatChannelID:channelId];

            dispatch_after(
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                dispatch_get_main_queue(),
                ^{
                    if (launchNotificationRestored) return;
                    [[NSNotificationCenter defaultCenter]
                        postNotificationName:@"NavigateToChannel"
                                      object:nil
                                    userInfo:@{@"channelId" : channelId}];
                }
            );
        }
    }

    DC_LAUNCH_MARK(@"launch notification handling %.3fs", DCPerfNow() - phaseStarted);
    DC_LAUNCH_MARK(@"communicator/token lookup begin");
    if (DCServerCommunicator.sharedInstance.token.length) {
        DC_LAUNCH_MARK(@"communicator/token lookup end (signed in)");

        // Keep first paint independent of the potentially large user archive.
        // Guild/channel records and message snapshots contain enough identity to
        // render immediately; the canonical user database hydrates just after
        // presentation and merges in place.
        [DCServerCommunicator.sharedInstance ensureLoadedUsersRegistry];

        CFAbsoluteTime guildCacheStart = CFAbsoluteTimeGetCurrent();
        DC_LAUNCH_MARK(@"guild archive begin");
        NSArray *cachedGuilds = nil;
        if (decodeGroup) {
            CFTimeInterval waitStarted = DCPerfNow();
            dispatch_group_wait(decodeGroup, DISPATCH_TIME_FOREVER);
#if !OS_OBJECT_USE_OBJC
            dispatch_release(decodeGroup);
#endif
            decodeGroup = NULL;
            cachedGuilds = decodedGuilds;
            decodedGuilds = nil;
            DC_LAUNCH_MARK(@"parallel guild archive join %.3fs (decode %.3fs)", DCPerfNow() - waitStarted, decodeElapsed);
        } else {
            cachedGuilds = [cache loadCachedGuilds];
            decodeElapsed = CFAbsoluteTimeGetCurrent() - guildCacheStart;
        }
        DC_LAUNCH_MARK(@"guild archive end (%.3fs blocking, %.3fs decode, %lu guilds)", CFAbsoluteTimeGetCurrent() - guildCacheStart, decodeElapsed, (unsigned long)cachedGuilds.count);
        DBGLOG(@"[ColdStartPerf] Guild/channel cache restore: %.3fs", decodeElapsed);
        if (cachedGuilds.count) {
            CFAbsoluteTime setupStart = CFAbsoluteTimeGetCurrent();
            DCServerCommunicator.sharedInstance.guilds = [cachedGuilds mutableCopy];
            // Persist guild ordering/folder settings with user info.
            // Rebuild displayGuilds from those IDs instead of unarchiving a second
            // complete guild/channel object graph from dc_layout_cache.archive.
            DCServerCommunicator.sharedInstance.cachedDisplayLayout = nil;
            DCServerCommunicator.sharedInstance.guildsIsSorted = NO;

            DC_LAUNCH_MARK(@"cached identity begin");
            DCUserInfo *cachedUserInfo = [[DCCacheManager sharedInstance] loadCachedUserInfo];
            if (cachedUserInfo) {
                DCServerCommunicator.sharedInstance.currentUserInfo = cachedUserInfo;
                // READY normally establishes this value. Restore it early so
                // cached DM channel.users can be reconstructed before networking.
                if (cachedUserInfo.id.length > 0) {
                    DCServerCommunicator.sharedInstance.snowflake = cachedUserInfo.id;

                    /*
                     * Keep the signed-in user on the synchronous startup path.
                     * The rest of dc_users_cache.archive can hydrate later, but
                     * the current user's identity/avatar hash is tiny and is
                     * required immediately by restored chats and profile UI.
                     */
                    DCUser *cachedSelf = [DCUser new];
                    cachedSelf.snowflake = cachedUserInfo.id;
                    cachedSelf.username = cachedUserInfo.username;
                    cachedSelf.globalName = cachedUserInfo.globalName;
                    cachedSelf.avatarID = cachedUserInfo.avatar;
                    cachedSelf.avatarDecorationID = cachedUserInfo.avatarDecorationID;
                    cachedSelf.discriminator = cachedUserInfo.discriminator;
                    cachedSelf.guildNicknames = [NSMutableDictionary dictionary];
                    cachedSelf.guildAvatarIDs = [NSMutableDictionary dictionary];
                    cachedSelf.guildAvatarDecorationIDs = [NSMutableDictionary dictionary];
                    cachedSelf.status = DCUserStatusOffline;
                    [DCServerCommunicator.sharedInstance
                        mergeCachedUsers:@{ cachedSelf.snowflake : cachedSelf }];
                }
            } else {
                DCUserInfo *stub = [DCUserInfo new];
                stub.guildPositions = [NSMutableArray array];
                stub.guildFolders   = [NSMutableArray array];
                DCServerCommunicator.sharedInstance.currentUserInfo = stub;
            }

            CFTimeInterval identityTime = CFAbsoluteTimeGetCurrent() - setupStart;
            DC_LAUNCH_MARK(@"cached identity end (%.3fs); registry graph begin", identityTime);
            CFAbsoluteTime graphStart = CFAbsoluteTimeGetCurrent();
            CFTimeInterval iconTime = 0;
            CFTimeInterval privateIconTime = 0;
            NSUInteger privateIconCount = 0;
            NSUInteger restoredChannelCount = 0;
            NSMutableDictionary *channels = [NSMutableDictionary dictionary];
            NSMutableDictionary *roles = [NSMutableDictionary dictionary];
            NSMutableDictionary *emojis = [NSMutableDictionary dictionary];
            NSMutableDictionary *emojiGuilds = [NSMutableDictionary dictionary];
            NSArray *defaultGuildIcons = [DCUser defaultAvatars];
            for (DCGuild *guild in cachedGuilds) {
                for (NSString *roleID in guild.roles) roles[roleID] = guild;
                for (NSString *emojiID in [guild deferredEmojiIDs]) [emojiGuilds setObject:guild forKey:emojiID];
                BOOL isPrivateGuild = (guild.snowflake == nil &&
                    [guild.name isEqualToString:@"Direct Messages"]);

                // UIImage objects are intentionally absent from the durable guild
                // archive. Rebuild a cheap local source immediately so the first
                // menu paint already has a finished 48pt composite. Hash-backed
                // guilds show this default only until SDWebImage hydrates the real
                // icon below.
                CFAbsoluteTime iconStart = CFAbsoluteTimeGetCurrent();
                if (isPrivateGuild) {
                    guild.icon = [DCInterfaceStyle privateGuildIconImage];
                } else if (guild.snowflake.length > 0) {
                    unsigned long long value = [guild.snowflake longLongValue];
                    NSUInteger selector = (NSUInteger)((value >> 22) % 6);
                    if (selector < defaultGuildIcons.count)
                        guild.icon = [defaultGuildIcons objectAtIndex:selector];
                }
                iconTime += CFAbsoluteTimeGetCurrent() - iconStart;

                for (DCChannel *channel in [guild channelsSnapshot]) {
                    restoredChannelCount++;
                    channel.parentGuild = guild;

                    // Rebuild channel flags from the cached read cursor and latest message.
                    // Guild aggregates are recomputed after restoring their channel graph.
                    [channel refreshUnreadState];

                    if (isPrivateGuild && channel.recipientIDs.count > 0) {
                        // User records are intentionally hydrated after first paint.
                        // Keep the persisted channel name immediately available and
                        // defer recipient-object relinking/avatar work until then.
                        if (channel.type == DCChannelTypeDM && channel.recipientIDs.count > 1)
                            channel.type = DCChannelTypeGroupDM;
                        channel.recipients = [NSMutableArray array];
                        channel.users = [NSMutableArray array];
                        CFAbsoluteTime privateIconStart = CFAbsoluteTimeGetCurrent();
                        channel.icon = DCDefaultPrivateChannelIcon(channel);
                        privateIconTime += CFAbsoluteTimeGetCurrent() - privateIconStart;
                        privateIconCount++;
                    }

                    if (channel.snowflake) {
                        [channels setObject:channel forKey:channel.snowflake];
                    }
                }

                // Guild unread is also derived from its child channels and is not
                // itself part of the durable archive. Recompute once after every
                // child channel has been relinked/rebuilt.
                [guild checkIfRead];
            }
            DCServerCommunicator.sharedInstance.channels = channels;
            DCServerCommunicator.sharedInstance.loadedRoles = [NSMutableDictionary dictionary];
            DCServerCommunicator.sharedInstance.cachedRoleGuilds = roles;
            DCServerCommunicator.sharedInstance.loadedEmojis = emojis;
            DCServerCommunicator.sharedInstance.cachedEmojiGuilds = [emojiGuilds copy];
            NSLog(@"[GuildCachePerf] deferred emoji objects %lu", (unsigned long)emojiGuilds.count);
            NSLog(@"[GuildCachePerf] setup identity %.3fs graph %.3fs (guildIcons %.3fs, dmIcons %.3fs/%lu), guilds %lu channels %lu roles %lu emojis %lu",
                  identityTime, CFAbsoluteTimeGetCurrent() - graphStart,
                  iconTime, privateIconTime, (unsigned long)privateIconCount,
                  (unsigned long)cachedGuilds.count,
                  (unsigned long)restoredChannelCount, (unsigned long)roles.count,
                  (unsigned long)emojis.count);

            DC_LAUNCH_MARK(@"registry graph end (%.3fs); navigation begin", CFAbsoluteTimeGetCurrent() - graphStart);
            CFAbsoluteTime navigationStart = CFAbsoluteTimeGetCurrent();
            // Restore main-menu server selection first. If a saved chat exists,
            // restoreCachedChatNavigationStackIfPossible intentionally overrides
            // this with that chat's parent guild immediately afterward.
            UIViewController *launchRoot = experimentalRoot ?: self.window.rootViewController;
            [self restoreCachedMenuGuildSelectionIfPossibleForRoot:launchRoot];

            // Resolve and preload the saved chat before the storyboard's first
            // visible presentation. The chat's viewWillAppear then restores its
            // DCChannelWindow normally, so there is no menu frame or push animation.
            BOOL restoredChat = [self restoreCachedChatNavigationStackIfPossibleForRoot:launchRoot];
            launchNotificationRestored = restoredChat;
            DC_LAUNCH_MARK(@"navigation end (%.3fs)", CFAbsoluteTimeGetCurrent() - navigationStart);
            NSLog(@"[GuildCachePerf] navigation %.3fs, total post-decode %.3fs",
                  CFAbsoluteTimeGetCurrent() - navigationStart,
                  CFAbsoluteTimeGetCurrent() - setupStart);

            // If cold launch restored directly into a server chat, start rehydrating
            // that server's persisted banner hash immediately. SDWebImage will use
            // its disk cache when available, so this does not require READY and does
            // not serialize UIImage objects into the guild archive.
            DCGuild *selectedGuild = DCServerCommunicator.sharedInstance.selectedGuild;
            if (selectedGuild && !selectedGuild.banner &&
                [selectedGuild.bannerID isKindOfClass:[NSString class]] &&
                selectedGuild.bannerID.length > 0 &&
                [selectedGuild.snowflake isKindOfClass:[NSString class]] &&
                selectedGuild.snowflake.length > 0) {
                [DCServerCommunicator.sharedInstance
                    loadGuildBannerHash:selectedGuild.bannerID forGuild:selectedGuild];
            }

            DC_LAUNCH_MARK(@"cached READY notification begin");
            if (experimentalRoot) {
                // The first appearance reads the installed model directly.
                [self updateAppBadge];
            } else {
                [NSNotificationCenter.defaultCenter
                    postNotificationName:@"READY"
                                  object:communicator];
            }
            DC_LAUNCH_MARK(@"cached READY notification end");

            // DM icon is synchronous — safe to set immediately
            DCGuild *dmGuild = DCServerCommunicator.sharedInstance.guilds.firstObject;
            if ([dmGuild.name isEqualToString:@"Direct Messages"]) {
                dmGuild.icon = [DCInterfaceStyle privateGuildIconImage];
            }

            NSMutableArray *iconGuilds = [NSMutableArray arrayWithCapacity:cachedGuilds.count];
            if (selectedGuild.iconURL.length) [iconGuilds addObject:selectedGuild];
            for (DCGuild *guild in cachedGuilds) {
                if (guild != selectedGuild && guild.iconURL.length) [iconGuilds addObject:guild];
            }
            self.coldStartIconGuilds = iconGuilds;
            self.coldStartPriorityPending = !self.hackyMode && cachedGuilds.count > 0;
        }

        if (experimentalRoot) {
            DC_LAUNCH_MARK(@"experimental root presentation begin");
            self.window.rootViewController = experimentalRoot;
            [self.window makeKeyAndVisible];
            DC_LAUNCH_MARK(@"experimental root presentation end");
        }

        self.coldStartHydrationToken = [communicator.token copy];
        self.coldStartHydrationPending = !self.hackyMode;
        if (self.hackyMode) {
            [self hydrateCachedUsersAfterFirstPaint];
            DC_LAUNCH_MARK(@"startCommunicator begin");
            [communicator startCommunicator];
            DC_LAUNCH_MARK(@"startCommunicator end");
        } else {
            [communicator finishColdStartConnection];
        }
    }
    
    self.remoteNotificationRegistrationPending = YES;
    DC_LAUNCH_MARK(@"remote notification registration deferred; delegate returning");

    return YES;
}


- (void)application:(UIApplication *)application
    didReceiveRemoteNotification:(NSDictionary *)userInfo {

    NSDictionary *aps   = userInfo[@"aps"];
    NSString *channelId = aps[@"channelId"];

    if (channelId) {
        UIApplicationState state = [application applicationState];
        if (state == UIApplicationStateInactive
            || state == UIApplicationStateBackground) {
            // App was in the background or not running, meaning the user tapped
            // the notification
            dispatch_async(dispatch_get_main_queue(), ^{
                [[NSNotificationCenter defaultCenter]
                    postNotificationName:@"NavigateToChannel"
                                  object:nil
                                userInfo:@{@"channelId" : channelId}];
            });
        } else {
            // ok requis
        }
    }
}

- (void)application:(UIApplication *)application
didRegisterForRemoteNotificationsWithDeviceToken:(NSData *)deviceToken {
    
    NSMutableString *token = [NSMutableString stringWithCapacity:deviceToken.length * 2];
    const unsigned char *bytes = deviceToken.bytes;
    for (NSInteger i = 0; i < deviceToken.length; i++) {
        [token appendFormat:@"%02x", bytes[i]];
    }
    
    NSLog(@"APNs device token: %@", token);
    [DCServerCommunicator.sharedInstance registerPushToken:token];
}

- (void)application:(UIApplication *)application
didFailToRegisterForRemoteNotificationsWithError:(NSError *)error {
    NSLog(@"Failed to register for push: %@", error);
}

- (void)updateAppBadge {
    // Establish a baseline at launch or READY; live changes use per-channel deltas.
    NSMutableDictionary *counts = [NSMutableDictionary dictionary];
    NSInteger total = 0;
    for (DCGuild *guild in DCServerCommunicator.sharedInstance.guilds) {
        for (DCChannel *channel in [guild channelsSnapshot]) {
            if (channel.snowflake.length == 0 || channel.mentionCount <= 0) continue;
            NSInteger previous = [[counts objectForKey:channel.snowflake] integerValue];
            [counts setObject:@(channel.mentionCount) forKey:channel.snowflake];
            total += channel.mentionCount - previous;
        }
    }
    self.badgeMentionsByChannel = counts;
    self.totalBadgeMentions = total;
    [UIApplication sharedApplication].applicationIconBadgeNumber = total;
}

- (void)mentionCountDidChange:(NSNotification *)notification {
    if (!self.badgeMentionsByChannel) return;

    DCChannel *channel = notification.object;
    NSString *channelID = channel.snowflake;
    if (!channelID.length ||
        [DCServerCommunicator.sharedInstance.channels objectForKey:channelID] != channel) {
        return;
    }

    NSInteger previous = [[self.badgeMentionsByChannel objectForKey:channelID] integerValue];
    NSInteger current = MAX(0, channel.mentionCount);
    if (current == previous) return;

    if (current > 0) {
        [self.badgeMentionsByChannel setObject:@(current) forKey:channelID];
    } else {
        [self.badgeMentionsByChannel removeObjectForKey:channelID];
    }
    self.totalBadgeMentions = MAX(0, self.totalBadgeMentions + current - previous);
    [UIApplication sharedApplication].applicationIconBadgeNumber = self.totalBadgeMentions;
}

- (void)removeBadgeChannels:(NSNotification *)notification {
    if (!self.badgeMentionsByChannel) return;
    NSArray *channelIDs = [notification.userInfo objectForKey:@"channelIds"];
    NSInteger removed = 0;
    for (NSString *channelID in channelIDs) {
        removed += [[self.badgeMentionsByChannel objectForKey:channelID] integerValue];
        [self.badgeMentionsByChannel removeObjectForKey:channelID];
    }
    if (removed == 0) return;
    self.totalBadgeMentions = MAX(0, self.totalBadgeMentions - removed);
    [UIApplication sharedApplication].applicationIconBadgeNumber = self.totalBadgeMentions;
}

- (void)handleLogOut {
    self.coldStartPriorityPending = NO;
    self.pendingCachedUserPublication = nil;
    self.coldStartHydrationPending = NO;
    self.coldStartHydrationToken = nil;
    self.coldStartIconGuilds = nil;
    self.badgeMentionsByChannel = nil;
    self.totalBadgeMentions = 0;
    [UIApplication sharedApplication].applicationIconBadgeNumber = 0;
    [[DCMessageStore sharedInstance] removeAllWindows];
    [[DCCacheManager sharedInstance] invalidateFolderCompositeCache];
    [[DCCacheManager sharedInstance] clearLastActiveChatChannel];
    [[DCCacheManager sharedInstance] clearLastSelectedGuild];
    UIStoryboard *storyboard = [UIStoryboard storyboardWithName:self.experimental ? @"Experimental" : @"Storyboard" bundle:nil];
    UIViewController *freshRoot = [storyboard instantiateInitialViewController];

    self.loggingOut = YES;
    [freshRoot view];
    [freshRoot.view layoutIfNeeded];
    
    [UIView transitionWithView:self.window
                      duration:0.8
                       options:UIViewAnimationOptionTransitionFlipFromLeft
                    animations:^{
                        self.window.rootViewController = freshRoot;
                    }
                    completion:nil];
}

- (void)applicationWillResignActive:(UIApplication *)application {
#if defined(DEBUG) && defined(__arm__) && !defined(__arm64__)
    OSAtomicAnd32Barrier(0, (volatile uint32_t *)&DCRuntimeWatchActive);
#endif
    [[NSUserDefaults standardUserDefaults] synchronize];
}


- (void)applicationDidEnterBackground:(UIApplication *)application {
    [[NSUserDefaults standardUserDefaults] synchronize];
    self.shouldReload = DCServerCommunicator.sharedInstance.didAuthenticate;

    // Drop decoded image residency on background while keeping compressed disk caches.
    SDImageCache *imageCache = [SDWebImageManager sharedManager].imageCache;
    imageCache.shouldCacheImagesInMemory = NO;
    [imageCache clearMemory];
    [[DCChatMediaManager sharedManager] enterBackground];
    [[DCResourceManager sharedManager] logResourceProfileWithReason:@"entered background"];
    // Flush cold-start state and publish the Gateway sequence only after those
    // writes are durable. A short background task prevents iOS from suspending
    // the process halfway through the checkpoint. Message windows remain an
    // opportunistic UI cache; their queued writes naturally run before the
    // Gateway checkpoint because DCCacheManager uses one serial disk queue.
    if (DCServerCommunicator.sharedInstance.didAuthenticate
        && DCServerCommunicator.sharedInstance.guilds.count > 0) {
        [[DCMessageStore sharedInstance] checkpointAllWindows];

        __block UIBackgroundTaskIdentifier checkpointTask = UIBackgroundTaskInvalid;
        checkpointTask = [application beginBackgroundTaskWithExpirationHandler:^{
            if (checkpointTask != UIBackgroundTaskInvalid) {
                [application endBackgroundTask:checkpointTask];
                checkpointTask = UIBackgroundTaskInvalid;
            }
        }];

        [DCServerCommunicator.sharedInstance
            persistDurableGatewayStateWithCompletion:^(BOOL success) {
                if (!success) {
                    DBGLOG(@"[GatewayCheckpoint] Background checkpoint was not saved");
                }
                if (checkpointTask != UIBackgroundTaskInvalid) {
                    [application endBackgroundTask:checkpointTask];
                    checkpointTask = UIBackgroundTaskInvalid;
                }
            }];
    }
}


- (void)applicationWillEnterForeground:(UIApplication *)application {
    CFTimeInterval foregroundStarted = DCPerfNow();
    DCPerfLog(@"RecoveryPerf", @"delegate willEnterForeground begin");
    [[NSUserDefaults standardUserDefaults] synchronize];

    DCResourceManager *resourceManager = [DCResourceManager sharedManager];
    SDImageCache *imageCache = [SDWebImageManager sharedManager].imageCache;
    imageCache.maxMemoryCost = resourceManager.imageMemoryCacheBudget;
    imageCache.maxMemoryCountLimit = resourceManager.imageMemoryCacheCountLimit;
    imageCache.shouldCacheImagesInMemory = YES;
    [[DCChatMediaManager sharedManager] enterForeground];
    [resourceManager logResourceProfileWithReason:@"entering foreground"];
    DCPerfLog(@"RecoveryPerf", @"delegate willEnterForeground end (%.3fs)", DCPerfNow() - foregroundStarted);
}


- (void)applicationDidBecomeActive:(UIApplication *)application {
#if defined(DEBUG) && defined(__arm__) && !defined(__arm64__)
    DCRuntimeWatchStart();
    OSAtomicOr32Barrier(1, (volatile uint32_t *)&DCRuntimeWatchActive);
#endif
    DC_LAUNCH_SCOPE("delegate didBecomeActive");
    CFTimeInterval activeStarted = DCPerfNow();
    DCPerfLog(@"RecoveryPerf", @"delegate didBecomeActive begin");
    [[NSUserDefaults standardUserDefaults] synchronize];
    DCConfigureMediaAudioSession();
    DCPerfLog(@"RecoveryPerf", @"delegate didBecomeActive end (%.3fs)", DCPerfNow() - activeStarted);
    if (DCLaunchPerfIsActive()) {
        CFRunLoopObserverRef observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, kCFRunLoopBeforeWaiting, false, 0,
            ^(CFRunLoopObserverRef observer, CFRunLoopActivity activity) {
                DCLaunchPerfFinish();
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self startDeferredColdStartHydration];
                });
            });
        if (observer) {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, kCFRunLoopCommonModes);
            CFRelease(observer);
        } else {
            DCLaunchPerfFinish();
            dispatch_async(dispatch_get_main_queue(), ^{
                [self startDeferredColdStartHydration];
            });
        }
    } else if (self.remoteNotificationRegistrationPending || self.coldStartHydrationPending || self.coldStartIconGuilds.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startDeferredColdStartHydration];
        });
    }
}


- (void)applicationWillTerminate:(UIApplication *)application {
    [[NSUserDefaults standardUserDefaults] synchronize];
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    NSLog(@"Memory warning received, clearing image cache!");
    [[DCResourceManager sharedManager] noteMemoryWarning];
    [SDWebImageManager.sharedManager.imageCache clearMemory];
    [DCTools purgeGuildAvatarCache];
    [[DCChatMediaManager sharedManager] handleMemoryWarning];
}

@end

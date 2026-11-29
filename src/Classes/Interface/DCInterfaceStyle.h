//
//  DCInterfaceStyle.h
//  Discord Classic
//
//  Created by Ayeris on 9/13/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import <UIKit/UIKit.h>

@class DCUser;
@class DCGuild;

@interface DCInterfaceStyle : NSObject

+ (UIImage *)navigationBarBackgroundImage;
+ (void)applyNavigationTitleStyleToBar:(UINavigationBar *)navigationBar;
+ (void)setNavigationTitle:(NSString *)title forItem:(UINavigationItem *)item;
+ (UIImage *)primaryBarButtonBackgroundImage;
+ (UIImage *)primaryBarButtonPressedBackgroundImage;
+ (UIImage *)barButtonBackgroundImage;
+ (UIImage *)barButtonPressedBackgroundImage;
+ (UIImage *)toolbarBackgroundImage;
+ (UIImage *)messageFieldBackgroundImage;
+ (UIImage *)threadTitleFieldBackgroundImage;
+ (UIImage *)sendButtonBackgroundImage;
+ (UIImage *)sendButtonPressedBackgroundImage;
+ (UIImage *)sendButtonDisabledBackgroundImage;
+ (UIImage *)cameraButtonBackgroundImage;
+ (UIImage *)cameraButtonPressedBackgroundImage;
+ (UIImage *)cameraButtonStagedAttachmentsBackgroundImage;
+ (UIImage *)cameraButtonStagedAttachmentsPressedBackgroundImage;
+ (UIImage *)downButtonBackgroundImage;
+ (UIImage *)downButtonPressedBackgroundImage;
+ (UIImage *)navigationBackButtonBackgroundImage;
+ (UIImage *)navigationBackButtonPressedBackgroundImage;
+ (UIBarButtonItem *)navigationBackButtonItemWithTitle:(NSString *)title;

+ (UIImage *)guildBannerPlaceholderImage;
+ (UIImage *)notificationBackgroundImage;
+ (UIImage *)guildIconBaseImage;
+ (UIImage *)guildFolderImage;
+ (UIImage *)sectionHeaderSeparatorImage;
+ (UIImage *)mentionBadgeImage;
+ (UIImage *)privateGuildIconImage;
+ (UIImage *)videoPlayOverlayImage;
+ (UIImage *)chatAvatarChromeImage;
+ (UIImage *)listAvatarChromeImage;
+ (UIImage *)profileAvatarChromeImage;

+ (UIImage *)statusImageForStatus:(NSInteger)status;
+ (UIImage *)connectedAccountIconForType:(NSString *)accountType;
+ (UIImage *)defaultAvatarImageAtIndex:(NSUInteger)index;

+ (UIColor *)roleColorForUser:(DCUser *)user inGuild:(DCGuild *)guild;

+ (UIImage *)universalAddImage;
+ (UIImage *)universalRemoveImage;
+ (UIImage *)universalEditImage;
+ (UIImage *)universalPinImage;
+ (UIImage *)universalBoostImage;

@end

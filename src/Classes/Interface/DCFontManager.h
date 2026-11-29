//
//  DCFontManager.h
//  Discord Classic
//
//  Created by Ayeris on 11/25/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>

extern NSString * const DCFontManagerDidPrepareNotification;

@interface DCFontManager : NSObject

@property (atomic, readonly, getter=isPrepared) BOOL prepared;
@property (nonatomic, readonly) BOOL hasCascadeFonts;

+ (DCFontManager *)sharedManager;

// Call on the main thread. Completion is delivered on the main thread.
- (void)prepareBundledFontsWithCompletion:(void (^)(void))completion;
// Thread-safe cache. The caller owns the returned font.
- (CTFontRef)copyCascadeFontForFont:(UIFont *)baseFont CF_RETURNS_RETAINED;
- (CTFontRef)copyCascadeFontForName:(NSString *)name size:(CGFloat)size CF_RETURNS_RETAINED;

+ (BOOL)textNeedsCascade:(NSString *)text;
- (NSAttributedString *)attributedStringByApplyingCascade:(NSAttributedString *)text;
- (BOOL)bundledFontsCoverScalar:(UTF32Char)scalar;

@end

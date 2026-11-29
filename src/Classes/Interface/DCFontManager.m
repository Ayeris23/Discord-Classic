//
//  DCFontManager.m
//  Discord Classic
//
//  Created by Ayeris on 11/25/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import "DCFontManager.h"
#import <dispatch/dispatch.h>

NSString * const DCFontManagerDidPrepareNotification = @"DCFontManagerDidPrepareNotification";

@interface DCFontManager ()
@property (nonatomic, assign) BOOL preparing;
@property (atomic, assign, readwrite, getter=isPrepared) BOOL prepared;
@property (nonatomic, strong) NSMutableArray *preparationCompletions;
@property (atomic, copy) NSArray *fallbackFontNames;
@property (atomic, strong) NSCharacterSet *bundledCoverage;
@property (nonatomic, strong) NSCache *cascadeFonts;
@end

static NSArray *DCFontKey(NSString *name, CGFloat size) {
    return @[name, @(size)];
}

static CTFontRef DCCreateCascadeFont(NSString *name, CGFloat size, NSArray *fallbackNames) {
    if (!name.length || size <= 0.0f || !fallbackNames.count) return NULL;
    CTFontRef base = CTFontCreateWithName((__bridge CFStringRef)name, size, NULL);
    if (!base) return NULL;
    NSString *actual = CFBridgingRelease(CTFontCopyPostScriptName(base));
    if (![actual isEqualToString:name]) {
        CFRelease(base);
        return NULL;
    }

    NSMutableArray *descriptors = [NSMutableArray arrayWithCapacity:fallbackNames.count];
    for (NSString *fallbackName in fallbackNames) {
        CTFontDescriptorRef descriptor = CTFontDescriptorCreateWithNameAndSize(
            (__bridge CFStringRef)fallbackName, size);
        if (descriptor) [descriptors addObject:CFBridgingRelease(descriptor)];
    }
    CTFontRef font = NULL;
    if (descriptors.count) {
        NSDictionary *attributes = @{
            (__bridge NSString *)kCTFontCascadeListAttribute: descriptors
        };
        CTFontDescriptorRef descriptor = CTFontDescriptorCreateWithAttributes(
            (__bridge CFDictionaryRef)attributes);
        if (descriptor) {
            font = CTFontCreateCopyWithAttributes(base, 0.0f, NULL, descriptor);
            CFRelease(descriptor);
        }
    }
    CFRelease(base);
    return font;
}

static void DCWarmCascadeFont(CTFontRef font, NSArray *registeredNames) {
    NSMutableString *sample = [NSMutableString string];
    if ([registeredNames containsObject:@"NotoSansMath-Regular"])
        [sample appendString:@"A \U0001D509\U0001D52F Z"];
    if ([registeredNames containsObject:@"NotoSansSymbols-Regular"])
        [sample appendString:@" \U0001F70F"];
    if ([registeredNames containsObject:@"NotoSansSymbols2-Regular"])
        [sample appendString:@" \U0001F8B0"];
    if (!sample.length) return;

    NSDictionary *attributes = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font
    };
    NSAttributedString *text = [[NSAttributedString alloc] initWithString:sample attributes:attributes];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    if (line) {
        CTLineGetTypographicBounds(line, NULL, NULL, NULL);
        CFRelease(line);
    }
    NSLog(@"[Fonts] Cascade prewarm %.1fpt %.2fms", CTFontGetSize(font),
          (CFAbsoluteTimeGetCurrent() - start) * 1000.0);
}

@implementation DCFontManager

+ (DCFontManager *)sharedManager {
    static DCFontManager *manager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[DCFontManager alloc] init];
    });
    return manager;
}

- (id)init {
    self = [super init];
    if (self) {
        _preparationCompletions = [[NSMutableArray alloc] init];
        _cascadeFonts = [[NSCache alloc] init];
        _cascadeFonts.countLimit = 32;
    }
    return self;
}

- (NSURL *)bundleURLForFont:(NSString *)fileName {
    NSBundle *bundle = [NSBundle mainBundle];
    NSURL *url = [bundle URLForResource:fileName withExtension:@"ttf"];
    if (!url) url = [bundle URLForResource:fileName withExtension:@"ttf" subdirectory:@"Fonts"];
    if (!url) url = [bundle URLForResource:fileName withExtension:@"ttf" subdirectory:@"Assets/Fonts"];
    return url;
}

- (BOOL)registerFontAtURL:(NSURL *)url expectedName:(NSString *)name {
    CFErrorRef error = NULL;
    BOOL registered = CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url,
                                                       kCTFontManagerScopeProcess, &error);
    BOOL available = registered || (error && CFErrorGetCode(error) == kCTFontManagerErrorAlreadyRegistered);
    if (!available) NSLog(@"[Fonts] Registration failed for %@: %@", url.lastPathComponent,
                          (__bridge NSError *)error);
    if (error) CFRelease(error);
    if (!available) return NO;

    CTFontRef font = CTFontCreateWithName((__bridge CFStringRef)name, 12.0f, NULL);
    if (!font) return NO;
    NSString *actual = CFBridgingRelease(CTFontCopyPostScriptName(font));
    CFRelease(font);
    if (![actual isEqualToString:name]) {
        NSLog(@"[Fonts] Core Text could not resolve %@", name);
        return NO;
    }
    return YES;
}

- (void)prepareBundledFontsWithCompletion:(void (^)(void))completion {
    if (self.prepared) {
        if (completion) completion();
        return;
    }
    if (completion) [self.preparationCompletions addObject:[completion copy]];
    if (self.preparing) return;
    self.preparing = YES;

    UIFont *primary = [UIFont boldSystemFontOfSize:17.0f];
    UIFont *secondary = [UIFont boldSystemFontOfSize:16.0f];
    NSArray *baseSpecs = @[DCFontKey(primary.fontName, primary.pointSize),
                           DCFontKey(secondary.fontName, secondary.pointSize)];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        @autoreleasepool {
            CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
            NSArray *files = @[@"NotoSansMath-Regular", @"NotoSansSymbols-Regular",
                               @"NotoSansSymbols2-Regular"];
            NSMutableArray *names = [NSMutableArray arrayWithCapacity:files.count];
            NSMutableCharacterSet *coverage = [[NSMutableCharacterSet alloc] init];
            for (NSString *name in files) {
                NSURL *url = [self bundleURLForFont:name];
                if (!url) {
                    NSLog(@"[Fonts] Missing bundle resource: %@.ttf", name);
                    continue;
                }
                if ([self registerFontAtURL:url expectedName:name]) {
                    [names addObject:name];
                    CTFontRef registeredFont = CTFontCreateWithName((__bridge CFStringRef)name, 12.0f, NULL);
                    if (registeredFont) {
                        CFCharacterSetRef characters = CTFontCopyCharacterSet(registeredFont);
                        if (characters) {
                            [coverage formUnionWithCharacterSet:(__bridge NSCharacterSet *)characters];
                            CFRelease(characters);
                        }
                        CFRelease(registeredFont);
                    }
                    NSLog(@"[Fonts] Registered %@", name);
                }
            }

            NSMutableArray *ordered = [NSMutableArray array];
            NSMutableDictionary *fonts = [NSMutableDictionary dictionary];
            if (names.count) {
                CTFontRef emoji = CTFontCreateWithName(CFSTR("AppleColorEmoji"), 17.0f, NULL);
                if (emoji) {
                    NSString *actual = CFBridgingRelease(CTFontCopyPostScriptName(emoji));
                    if ([actual isEqualToString:@"AppleColorEmoji"]) [ordered addObject:actual];
                    CFRelease(emoji);
                }
                [ordered addObjectsFromArray:names];

                for (NSArray *key in baseSpecs) {
                    if ([fonts objectForKey:key]) continue;
                    CTFontRef font = DCCreateCascadeFont([key objectAtIndex:0],
                        [[key objectAtIndex:1] floatValue], ordered);
                    if (!font) continue;
                    DCWarmCascadeFont(font, names);
                    [fonts setObject:CFBridgingRelease(font) forKey:key];
                }
            }

            self.bundledCoverage = [coverage copy];
            for (NSArray *key in fonts) {
                [self.cascadeFonts setObject:[fonts objectForKey:key] forKey:key];
            }
            self.fallbackFontNames = [ordered copy];
            NSUInteger preparedCount = fonts.count;
            CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - start;
            dispatch_async(dispatch_get_main_queue(), ^{
                self.preparing = NO;
                self.prepared = YES;
                NSLog(@"[Fonts] Ready: %lu/%lu fonts, %lu cascades, %.2fms preparation",
                      (unsigned long)names.count, (unsigned long)files.count,
                      (unsigned long)preparedCount, elapsed * 1000.0);
                [[NSNotificationCenter defaultCenter] postNotificationName:DCFontManagerDidPrepareNotification
                                                                    object:self];
                NSArray *completions = [self.preparationCompletions copy];
                [self.preparationCompletions removeAllObjects];
                for (void (^block)(void) in completions) block();
            });
        }
    });
}

- (BOOL)hasCascadeFonts {
    return self.fallbackFontNames.count > 0;
}

+ (BOOL)textNeedsCascade:(NSString *)text {
    NSUInteger length = text.length;
    for (NSUInteger i = 0; i < length; i++) {
        if ([text characterAtIndex:i] > 0x7F) return YES;
    }
    return NO;
}

- (BOOL)bundledFontsCoverScalar:(UTF32Char)scalar {
    return [self.bundledCoverage longCharacterIsMember:scalar];
}

- (CTFontRef)copyCascadeFontForFont:(UIFont *)baseFont {
    return [self copyCascadeFontForName:baseFont.fontName size:baseFont.pointSize];
}

- (CTFontRef)copyCascadeFontForName:(NSString *)name size:(CGFloat)size {
    NSArray *names = self.fallbackFontNames;
    if (!names.count || !name.length || size <= 0.0f) return NULL;
    NSArray *key = DCFontKey(name, size);
    id cached = [self.cascadeFonts objectForKey:key];
    if (cached) return (CTFontRef)CFRetain((__bridge CFTypeRef)cached);

    CTFontRef font = DCCreateCascadeFont(name, size, names);
    if (font) [self.cascadeFonts setObject:(__bridge id)font forKey:key];
    return font;
}

- (NSAttributedString *)attributedStringByApplyingCascade:(NSAttributedString *)text {
    NSString *plain = text.string;
    if (!self.hasCascadeFonts || ![DCFontManager textNeedsCascade:plain]) return text;

    __block NSMutableAttributedString *result = nil;
    NSString *fontKey = (__bridge NSString *)kCTFontAttributeName;
    [text enumerateAttribute:fontKey inRange:NSMakeRange(0, text.length) options:0
                  usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (!value || CFGetTypeID((__bridge CFTypeRef)value) != CTFontGetTypeID()) return;
        // Leave ASCII-only font runs unchanged.
        BOOL needsCascade = NO;
        for (NSUInteger i = range.location; i < NSMaxRange(range); i++) {
            unichar ch = [plain characterAtIndex:i];
            if (ch > 0x7F && ch != 0xFFFC) {
                needsCascade = YES;
                break;
            }
        }
        if (!needsCascade) return;
        CTFontRef base = (__bridge CTFontRef)value;
        NSString *name = CFBridgingRelease(CTFontCopyPostScriptName(base));
        // Explicit emoji fonts must retain their original glyph mappings.
        if ([name isEqualToString:@"AppleColorEmoji"]) return;
        CTFontRef font = [self copyCascadeFontForName:name size:CTFontGetSize(base)];
        if (!font) return;
        if (!result) result = [text mutableCopy];
        [result addAttribute:fontKey value:(__bridge id)font range:range];
        CFRelease(font);
    }];
    if (result) {
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{ NSLog(@"[Fonts] Rich text cascade active"); });
        return [result copy];
    }
    return text;
}

@end

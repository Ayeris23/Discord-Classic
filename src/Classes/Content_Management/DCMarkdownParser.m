//
//  DCMarkdownParser.m
//  Discord Classic
//
//  Created by Ayeris on 5/23/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//
//  Parses Discord markdown into CoreText-compatible NSAttributedStrings.
//  Safe for use on iOS 5+.
//

#import "DCMarkdownParser.h"
#import "DCFontManager.h"
#import "DTCoreTextConstants.h"
#import "DCServerCommunicator.h"
#import "DCUser.h"
#import "DCEmoji.h"
#import "DTImageTextAttachment.h"
#import "DCContentManager.h"
#import <CoreText/CoreText.h>

// Constants defined here, declared extern in header
NSString *const DCMarkdownBlockTypeAttributeName = @"DCMarkdownBlockType";
NSString *const DCMarkdownSpoilerAttributeName   = @"DCMarkdownSpoiler";

// Internal spoiler URL scheme used with DTCoreText link delegate
static NSString *const kDCSpoilerScheme = @"discord-spoiler";
static NSString *const kDCMarkdownCodeLinkAttribute = @"DCMarkdownCodeLink";
static NSString *const kDCMarkdownStandardLinkAttribute = @"DCMarkdownStandardLink";
static NSString *const kDCMarkdownLiteralCodeAttribute = @"DCMarkdownLiteralCode";

// Emoji Callbacks
static CGFloat DCEmojiGetAscent(void *refCon)  { return 14.0f; }
static CGFloat DCEmojiGetDescent(void *refCon) { return 4.0f;  }
static CGFloat DCEmojiGetWidth(void *refCon)   { return 20.0f; }

typedef NS_OPTIONS(NSUInteger, DCMarkdownFeatures) {
    DCMarkdownFeatureCode       = 1 << 0,
    DCMarkdownFeatureBlock      = 1 << 1,
    DCMarkdownFeatureInline     = 1 << 2,
    DCMarkdownFeatureCustomEmoji= 1 << 3,
    DCMarkdownFeatureMention    = 1 << 4,
    DCMarkdownFeatureURL        = 1 << 5,
    DCMarkdownFeatureEscape     = 1 << 6,
    DCMarkdownFeatureStrip      = 1 << 7,
};

/*
 * One cheap pass over the raw message lets the parser skip whole stages that
 * cannot possibly match.  The flags intentionally allow false positives; a
 * false positive only runs the existing parser stage, while a false negative
 * could change rendering.  This keeps the optimization semantics-neutral.
 */
static DCMarkdownFeatures DCScanMarkdownFeatures(NSString *text) {
    DCMarkdownFeatures features = 0;
    NSUInteger length = text.length;

    for (NSUInteger i = 0; i < length; i++) {
        unichar ch = [text characterAtIndex:i];
        switch (ch) {
            case '`':
                features |= DCMarkdownFeatureCode | DCMarkdownFeatureInline;
                break;
            case '#':
            case '>':
            case '-':
                features |= DCMarkdownFeatureBlock;
                break;
            case '*':
                features |= DCMarkdownFeatureBlock | DCMarkdownFeatureInline | DCMarkdownFeatureStrip;
                break;
            case '_':
            case '~':
                features |= DCMarkdownFeatureInline | DCMarkdownFeatureStrip;
                break;
            case '|':
            case '[':
                features |= DCMarkdownFeatureInline;
                break;
            case '<':
                features |= DCMarkdownFeatureMention;
                if (i + 1 < length) {
                    unichar next = [text characterAtIndex:i + 1];
                    if (next == ':') {
                        features |= DCMarkdownFeatureCustomEmoji;
                    } else if (next == 'a' && i + 2 < length && [text characterAtIndex:i + 2] == ':') {
                        features |= DCMarkdownFeatureCustomEmoji;
                    }
                }
                break;
            case '@':
                features |= DCMarkdownFeatureMention;
                break;
            case '.': {
                // Require token-like characters around a dot before invoking NSDataDetector.
                if (i > 0 && i + 1 < length) {
                    unichar prev = [text characterAtIndex:i - 1];
                    unichar next = [text characterAtIndex:i + 1];
                    NSCharacterSet *alphaNum = [NSCharacterSet alphanumericCharacterSet];
                    if ([alphaNum characterIsMember:prev] &&
                        [alphaNum characterIsMember:next]) {
                        features |= DCMarkdownFeatureURL;
                    }
                }
                break;
            }
            case ':':
                if (i + 2 < length &&
                    [text characterAtIndex:i + 1] == '/' &&
                    [text characterAtIndex:i + 2] == '/') {
                    features |= DCMarkdownFeatureURL;
                }
                break;
            case '/':
                // A slash alone is not something NSDataDetector can linkify.
                // Schemed URLs are caught by the preceding :// and domains by '.'.
                break;
            case '\\':
                features |= DCMarkdownFeatureEscape;
                break;
            default:
                break;
        }
    }
    return features;
}


@interface DCMarkdownParser ()
@property (nonatomic, strong) NSMutableDictionary *compiledRegexCache;
@property (nonatomic, strong) NSDataDetector *cachedLinkDetector;
@end

static BOOL DCMarkdownGuildsMatch(DCGuild *a, DCGuild *b) {
    if (a == b) return YES;
    return a.snowflake.length && b.snowflake.length &&
        [a.snowflake isEqualToString:b.snowflake];
}

@implementation DCMarkdownParser

#pragma mark - Singleton

+ (instancetype)sharedParser {
    static DCMarkdownParser *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[DCMarkdownParser alloc] init];
    });
    return instance;
}

#pragma mark - Init

- (instancetype)init {
    self = [super init];
    if (self) {
        _compiledRegexCache = [NSMutableDictionary dictionary];
        [self setupDefaults];
    }
    return self;
}

- (void)setupDefaults {
    _defaultFont    = [UIFont systemFontOfSize:14];
    _boldFont       = [UIFont boldSystemFontOfSize:14];
    _italicFont     = [UIFont italicSystemFontOfSize:14];
    _boldItalicFont = [UIFont fontWithName:@"Helvetica-BoldOblique" size:14];
    _codeFont       = [UIFont fontWithName:@"Courier" size:13];
    _underlineFont  = [UIFont systemFontOfSize:14];
    _h1Font         = [UIFont boldSystemFontOfSize:22];
    _h2Font         = [UIFont boldSystemFontOfSize:18];
    _h3Font         = [UIFont boldSystemFontOfSize:16];
    _subtextFont    = [UIFont systemFontOfSize:11];

    _defaultColor       = [UIColor colorWithRed:230/255.0f green:230/255.0f blue:230/255.0f alpha:1.0f];
    _linkColor          = [UIColor colorWithRed:148/255.0f green:197/255.0f blue:250/255.0f alpha:1.0f];
    _mentionColor       = [UIColor colorWithRed:150/255.0f  green:164/255.0f blue:244/255.0f alpha:1.0f];
    _codeTextColor      = [UIColor colorWithRed:186/255.0f green:186/255.0f blue:186/255.0f alpha:1.0f];
    _spoilerHiddenColor = [UIColor colorWithRed:80/255.0f  green:80/255.0f  blue:80/255.0f  alpha:1.0f];
    _blockquoteColor    = [UIColor colorWithRed:163/255.0f green:166/255.0f blue:170/255.0f alpha:1.0f];
    _subtextColor       = [UIColor colorWithRed:230/255.0f green:230/255.0f blue:230/255.0f alpha:1.0f];
    _strikethroughColor = _defaultColor;

    _minimumLineHeight = 18.0f;
}



#pragma mark - Cached Text Checking

- (NSRegularExpression *)cachedRegexWithPattern:(NSString *)pattern
                                        options:(NSRegularExpressionOptions)options {
    if (!pattern.length) return nil;
    NSString *key = [NSString stringWithFormat:@"%lu:%@", (unsigned long)options, pattern];
    @synchronized (self.compiledRegexCache) {
        NSRegularExpression *regex = [self.compiledRegexCache objectForKey:key];
        if (!regex) {
            regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                              options:options
                                                                error:nil];
            if (regex) [self.compiledRegexCache setObject:regex forKey:key];
        }
        return regex;
    }
}

- (NSDataDetector *)cachedURLDetector {
    @synchronized (self) {
        if (!self.cachedLinkDetector) {
            self.cachedLinkDetector = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink
                                                                       error:nil];
        }
        return self.cachedLinkDetector;
    }
}


- (void)prewarmReusableMatchers {
    /*
     * Compile the fixed parser regexes and create NSDataDetector away from the
     * first user-driven scroll.  cachedRegexWithPattern: is synchronized, so
     * this is safe to run from the chat controller's low-priority queue.
     */
    NSArray *plainPatterns = @[
        @"\\\\([^0-9A-Za-z\\s])",
        @"`([^`\\n]+)`",
        @"\\[([^\\]]+)\\]\\(([^\\)]+)\\)",
        @"<((?:https?|ftp)://[^\\s<>]+)>",
        @"\\bhttps?\\\\://[^\\s<>]+",
        @"\\\\(<@(?:!?[0-9]+|&[0-9]+)>)",
        @"\\\\@",
        @"<@!?([0-9]+)>",
        @"<#([0-9]+)>",
        @"<@&([0-9]+)>",
        @"<:[a-zA-Z0-9_]+:[0-9]+>",
        @"<t:([0-9]+)(?::([tTdDfFR]))?>",
        @"<(a?):(\\w+):(\\d+)>"
    ];
    for (NSString *pattern in plainPatterns) {
        [self cachedRegexWithPattern:pattern options:0];
    }

    NSArray *dotPatterns = @[
        @"(?<!\\\\)(\\*\\*\\*)(.+?)(\\*\\*\\*)",
        @"(?<!\\\\)(\\*\\*)(.+?)(\\*\\*)",
        @"(?<!\\\\)(__)(.+?)(__)",
        @"(?<!\\\\)(~~)(.+?)(~~)",
        @"(?<!\\\\)(?<!\\*)(\\*)(?!\\*).+?(?<!\\*)(\\*)(?!\\*)",
        @"(?<!\\\\)\\*\\*\\*(.+?)\\*\\*\\*",
        @"(?<!\\\\)\\*\\*(.+?)\\*\\*",
        @"(?<!\\\\)__(.+?)__",
        @"(?<!\\*)(?<!\\\\)\\*(?!\\*)(.*?)(?<!\\*)\\*(?!\\*)|(?<!_)_(?!_)(.*?)_",
        @"(?<![a-zA-Z0-9])(?<!\\\\)_(.+?)_(?![a-zA-Z0-9])",
        @"(?<!\\\\)~~(.+?)~~",
        @"\\|\\|(.+?)\\|\\|"
    ];
    for (NSString *pattern in dotPatterns) {
        [self cachedRegexWithPattern:pattern
                             options:NSRegularExpressionDotMatchesLineSeparators];
    }

    (void)[self cachedURLDetector];
}


#pragma mark - CTFont Helper

// UIFont is NOT toll-free bridged to CTFontRef.
// This helper creates a proper CTFontRef and transfers ownership to ARC
// so it can be safely stored in NSDictionary attribute values.
- (id)ctFontRef:(UIFont *)font {
    CTFontRef ctFont = CTFontCreateWithName((__bridge CFStringRef)font.fontName,
                                            font.pointSize, NULL);
    return CFBridgingRelease(ctFont);
}


#pragma mark - Attribute Helpers

// All attribute dictionaries use CoreText keys and CGColorRef for colors
// so they are safe on iOS 5 and consumed natively by DTAttributedLabel.

- (NSDictionary *)baseAttributes {
    CGFloat minLineHeight = _minimumLineHeight;
    CTParagraphStyleSetting settings[] = {
        { kCTParagraphStyleSpecifierMinimumLineHeight, sizeof(CGFloat), &minLineHeight }
    };
    CTParagraphStyleRef paraStyle = CTParagraphStyleCreate(settings, 1);
    
    NSDictionary *attrs = @{
        (NSString *)kCTFontAttributeName:            [self ctFontRef:_defaultFont],
        (NSString *)kCTForegroundColorAttributeName: (__bridge id)_defaultColor.CGColor,
        (NSString *)kCTParagraphStyleAttributeName:  (__bridge id)paraStyle
    };
    CFRelease(paraStyle);
    return attrs;
}

- (NSDictionary *)attributesForFont:(UIFont *)font color:(UIColor *)color {
    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    if (font)  attrs[(NSString *)kCTFontAttributeName]            = [self ctFontRef:font];
    if (color) attrs[(NSString *)kCTForegroundColorAttributeName] = (__bridge id)color.CGColor;
    return attrs;
}

- (void)addAttributes:(NSDictionary *)attributes
              toRange:(NSRange)range
             inString:(NSMutableAttributedString *)string {
    if (range.location == NSNotFound || range.length == 0) return;
    if (NSMaxRange(range) > string.length) return;
    [string addAttributes:attributes range:range];
}


#pragma mark - Protected Range Helpers

- (BOOL)location:(NSUInteger)loc isProtectedBy:(NSArray *)protectedRanges {
    for (NSValue *val in protectedRanges) {
        NSRange r = val.rangeValue;
        if (loc >= r.location && loc < NSMaxRange(r)) return YES;
    }
    return NO;
}

- (BOOL)range:(NSRange)range isProtectedBy:(NSArray *)protectedRanges {
    for (NSValue *val in protectedRanges) {
        NSRange r = val.rangeValue;
        if (range.location < NSMaxRange(r) && NSMaxRange(range) > r.location) return YES;
    }
    return NO;
}

- (void)replaceCharactersInRange:(NSRange)range
                      withString:(NSString *)replacement
                        inString:(NSMutableAttributedString *)string
                 protectedRanges:(NSMutableArray *)protectedRanges {
    if (range.location == NSNotFound || NSMaxRange(range) > string.length) return;

    NSUInteger oldEnd = NSMaxRange(range);
    NSInteger delta = (NSInteger)replacement.length - (NSInteger)range.length;
    [string replaceCharactersInRange:range withString:replacement];

    if (delta == 0 || protectedRanges.count == 0) return;

    for (NSUInteger i = 0; i < protectedRanges.count; i++) {
        NSRange protected = [protectedRanges[i] rangeValue];
        if (protected.location >= oldEnd) {
            protected.location = (NSUInteger)((NSInteger)protected.location + delta);
            protectedRanges[i] = [NSValue valueWithRange:protected];
        }
    }
}

- (BOOL)rangeContainsLinkedText:(NSRange)range
                       inString:(NSAttributedString *)string {
    if (range.location == NSNotFound || range.length == 0 ||
        NSMaxRange(range) > string.length) return NO;

    __block BOOL linked = NO;
    [string enumerateAttribute:DTLinkAttribute
                       inRange:range
                       options:0
                    usingBlock:^(id value, NSRange attributeRange, BOOL *stop) {
        if (value) {
            linked = YES;
            *stop = YES;
        }
    }];
    return linked;
}

- (BOOL)characterAtIndex:(NSUInteger)index isEscapedInString:(NSString *)text {
    if (index == 0 || index >= text.length) return NO;

    NSUInteger slashCount = 0;
    NSUInteger cursor = index;
    while (cursor > 0 && [text characterAtIndex:cursor - 1] == '\\') {
        slashCount++;
        cursor--;
    }
    return (slashCount & 1) != 0;
}

- (BOOL)rangeContainsLiteralCode:(NSRange)range
                        inString:(NSAttributedString *)string {
    if (range.location == NSNotFound || range.length == 0 ||
        NSMaxRange(range) > string.length) return NO;

    __block BOOL literalCode = NO;
    [string enumerateAttribute:kDCMarkdownLiteralCodeAttribute
                       inRange:range
                       options:0
                    usingBlock:^(id value, NSRange attributeRange, BOOL *stop) {
        if (value) {
            literalCode = YES;
            *stop = YES;
        }
    }];
    return literalCode;
}

- (BOOL)clusterLooksLikeEmoji:(NSString *)cluster {
    for (NSUInteger i = 0; i < cluster.length; i++) {
        unichar ch = [cluster characterAtIndex:i];
        if ((ch >= 0xD800 && ch <= 0xDFFF) ||
            ch == 0xFE0F ||
            (ch >= 0x2300 && ch <= 0x23FF) ||
            (ch >= 0x2600 && ch <= 0x27BF) ||
            (ch >= 0x2B00 && ch <= 0x2BFF)) {
            return YES;
        }
    }
    return NO;
}

- (void)capEmojiGlyphsInRange:(NSRange)range
                      inString:(NSMutableAttributedString *)string {
    if (range.location == NSNotFound || range.length == 0 ||
        NSMaxRange(range) > string.length) return;

    NSString *plain = string.string;
    CGFloat pointSize = MIN(_boldFont.pointSize, 12.0f);
    UIFont *emojiFont = [UIFont systemFontOfSize:pointSize];

    [plain enumerateSubstringsInRange:range
                              options:NSStringEnumerationByComposedCharacterSequences
                           usingBlock:^(NSString *substring, NSRange substringRange,
                                        NSRange enclosingRange, BOOL *stop) {
        if ([self clusterLooksLikeEmoji:substring]) {
            [string addAttribute:(NSString *)kCTFontAttributeName
                           value:[self ctFontRef:emojiFont]
                           range:substringRange];
        }
    }];
}


#pragma mark - Main Entry Point

- (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown {
    return [self attributedStringFromMarkdown:markdown inGuild:nil];
}

- (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                              inGuild:(DCGuild *)guild {
    if (!markdown || markdown.length == 0) {
        return [[NSAttributedString alloc] initWithString:@""];
    }

    NSMutableAttributedString *result = [[NSMutableAttributedString alloc]
        initWithString:markdown
            attributes:[self baseAttributes]];

    NSMutableArray *protectedRanges = [NSMutableArray array];
    DCMarkdownFeatures features = DCScanMarkdownFeatures(markdown);

    // Code is protected before semantic tokens so URLs and mentions inside it stay literal.
    if (features & DCMarkdownFeatureCode) {
        [self applyMultilineCodeBlocks:result protectedRanges:protectedRanges];
    }
    if (features & DCMarkdownFeatureInline) {
        [self applyInlineCode:result protectedRanges:protectedRanges];
        [self applyMarkdownLinks:result protectedRanges:protectedRanges];
    }

    // Resolve semantic tokens before decorative markdown can interpret characters
    // inside URLs, mentions, channel names, role names, or guild links.
    if (features & DCMarkdownFeatureURL) {
        [self applyEscapedURLSchemes:result protectedRanges:protectedRanges];
        [self applyAngleBracketURLs:result protectedRanges:protectedRanges];
        [self applyURLDetection:result inGuild:guild protectedRanges:protectedRanges];
    }
    if ((features & DCMarkdownFeatureMention) && (features & DCMarkdownFeatureEscape)) {
        [self applyEscapedMentions:result protectedRanges:protectedRanges];
    }
    if (features & DCMarkdownFeatureMention) {
        [self applyMentions:result inGuild:guild protectedRanges:protectedRanges];
    }
    if (features & DCMarkdownFeatureCustomEmoji) {
        [self applyCustomEmojis:result protectedRanges:protectedRanges];
    }

    if (features & DCMarkdownFeatureBlock) {
        [self applyBlockLevelFormatting:result protectedRanges:protectedRanges];
    }
    if (features & (DCMarkdownFeatureURL | DCMarkdownFeatureInline)) {
        [self applyStandardLinkFinalColoring:result];
    }
    if (features & DCMarkdownFeatureInline) {
        [self applyCodeLinkFinalStyling:result];
        [self applyInlineFormatting:result protectedRanges:protectedRanges];
    }
    if (features & DCMarkdownFeatureStrip) {
        [self stripSyntaxMarkers:result];
    }
    if (features & DCMarkdownFeatureEscape) {
        [self applyEscapes:result protectedRanges:protectedRanges];
    }
    if (result.length) {
        [result removeAttribute:kDCMarkdownLiteralCodeAttribute
                          range:NSMakeRange(0, result.length)];
    }
        
    return [[[DCFontManager sharedManager] attributedStringByApplyingCascade:result] copy];
}

- (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                         maxFontSize:(CGFloat)maxFontSize
                                               color:(UIColor *)color {
    return [self attributedStringFromMarkdown:markdown
                                  maxFontSize:maxFontSize
                                        color:color
                                      inGuild:nil];
}

- (NSAttributedString *)attributedStringFromMarkdown:(NSString *)markdown
                                         maxFontSize:(CGFloat)maxFontSize
                                               color:(UIColor *)color
                                             inGuild:(DCGuild *)guild {
    // Cache compact reply parsers by rendering style.
    static NSMutableDictionary *compactParserCache = nil;
    static dispatch_once_t compactParserCacheOnce;
    dispatch_once(&compactParserCacheOnce, ^{
        compactParserCache = [NSMutableDictionary dictionary];
    });

    CGFloat red = 0.0f, green = 0.0f, blue = 0.0f, alpha = 1.0f;
    if (![color getRed:&red green:&green blue:&blue alpha:&alpha]) {
        CGFloat white = 0.0f;
        if ([color getWhite:&white alpha:&alpha]) {
            red = green = blue = white;
        }
    }

    NSString *styleKey = [NSString stringWithFormat:@"%.2f:%u:%u:%u:%u",
                          maxFontSize,
                          (unsigned int)(red * 255.0f + 0.5f),
                          (unsigned int)(green * 255.0f + 0.5f),
                          (unsigned int)(blue * 255.0f + 0.5f),
                          (unsigned int)(alpha * 255.0f + 0.5f)];

    DCMarkdownParser *p = nil;
    @synchronized (compactParserCache) {
        p = [compactParserCache objectForKey:styleKey];
        if (!p) {
            p = [[DCMarkdownParser alloc] init];

            // Cap every font variant at maxFontSize
            p.defaultFont    = [UIFont systemFontOfSize:maxFontSize];
            p.boldFont       = [UIFont boldSystemFontOfSize:maxFontSize];
            p.italicFont     = [UIFont italicSystemFontOfSize:maxFontSize];
            p.boldItalicFont = [UIFont fontWithName:@"Helvetica-BoldOblique" size:maxFontSize];
            p.codeFont       = [UIFont fontWithName:@"Courier" size:maxFontSize];
            p.underlineFont  = [UIFont systemFontOfSize:maxFontSize];
            p.h1Font         = [UIFont boldSystemFontOfSize:maxFontSize];
            p.h2Font         = [UIFont boldSystemFontOfSize:maxFontSize];
            p.h3Font         = [UIFont boldSystemFontOfSize:maxFontSize];
            p.subtextFont    = [UIFont systemFontOfSize:maxFontSize];

            // Override all color slots with the requested color
            p.defaultColor       = color;
            p.linkColor          = color;
            p.mentionColor       = color;
            p.codeTextColor      = color;
            p.spoilerHiddenColor = color;
            p.blockquoteColor    = color;
            p.subtextColor       = color;
            p.strikethroughColor = color;

            // Reply labels are only 16pt tall; use natural CoreText metrics.
            p.minimumLineHeight = 0.0f;

            [compactParserCache setObject:p forKey:styleKey];
        }
    }

    NSAttributedString *parsed = nil;
    @synchronized (p) {
        parsed = [p attributedStringFromMarkdown:markdown inGuild:guild];
    }
    NSMutableAttributedString *result = [parsed mutableCopy];

    NSDictionary *shadowDict = @{
        @"Offset": [NSValue valueWithCGSize:CGSizeMake(0, 1)],
        @"Blur":   @(0.0f),
        @"Color":  [UIColor blackColor]
    };
    if (result.length) {
        NSMutableArray *shadowRanges = [NSMutableArray array];
        [result enumerateAttribute:DCMarkdownSpoilerAttributeName
                           inRange:NSMakeRange(0, result.length)
                           options:0
                        usingBlock:^(id value, NSRange range, BOOL *stop) {
            if (!value && range.length) {
                [shadowRanges addObject:[NSValue valueWithRange:range]];
            }
        }];
        for (NSValue *value in shadowRanges) {
            [result addAttribute:DTShadowsAttribute
                           value:@[ shadowDict ]
                           range:value.rangeValue];
        }
    }

    return [result copy];
}

- (void)stripSyntaxMarkers:(NSMutableAttributedString *)string {
    static NSCharacterSet *stripMarkerSet = nil;
    static dispatch_once_t stripMarkerOnce;
    dispatch_once(&stripMarkerOnce, ^{
        stripMarkerSet = [NSCharacterSet characterSetWithCharactersInString:@"*_~"];
    });
    if ([string.string rangeOfCharacterFromSet:stripMarkerSet].location == NSNotFound) return;
    NSArray *patterns = @[
        @"(?<!\\\\)(\\*\\*\\*)(.+?)(\\*\\*\\*)",
        @"(?<!\\\\)(\\*\\*)(.+?)(\\*\\*)",
        @"(?<!\\\\)(__)(.+?)(__)",
        @"(?<!\\\\)(~~)(.+?)(~~)",
        @"(?<!\\\\)(?<!\\*)(\\*)(?!\\*).+?(?<!\\*)(\\*)(?!\\*)",
        @"(?<![a-zA-Z0-9])(?<!\\\\)(_)(?!_).+?(?<!_)(_)(?!_)(?![a-zA-Z0-9])",
    ];
    
    for (NSString *pattern in patterns) {
        NSRegularExpression *regex = [self cachedRegexWithPattern:pattern
                                                      options:NSRegularExpressionDotMatchesLineSeparators];
        NSArray *matches = [regex matchesInString:string.string
                                          options:0
                                            range:NSMakeRange(0, string.string.length)];
        for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
            NSRange trailingRange = [match rangeAtIndex:match.numberOfRanges - 1];
            NSRange leadingRange  = [match rangeAtIndex:1];

            if ([self rangeContainsLiteralCode:match.range inString:string]) {
                continue;
            }

            if ([self rangeContainsLinkedText:leadingRange inString:string] ||
                [self rangeContainsLinkedText:trailingRange inString:string]) {
                continue;
            }
            
            if ([self characterAtIndex:leadingRange.location isEscapedInString:string.string] ||
                [self characterAtIndex:trailingRange.location isEscapedInString:string.string]) {
                continue;
            }
            
            if (NSMaxRange(trailingRange) <= string.length) {
                [string replaceCharactersInRange:trailingRange withString:@""];
            }
            if (leadingRange.location != NSNotFound && 
                NSMaxRange(leadingRange) <= string.length) {
                [string replaceCharactersInRange:leadingRange withString:@""];
            }
        }
    }
}


#pragma mark - Step 2: Multiline Code Blocks

- (void)applyMultilineCodeBlocks:(NSMutableAttributedString *)string
                  protectedRanges:(NSMutableArray *)protectedRanges {
    NSString *text = string.string;
    NSUInteger length = text.length;
    NSUInteger i = 0;
    NSMutableArray *rangesToStrip = [NSMutableArray array];

    while (i + 2 < length) {
        if ([text characterAtIndex:i]     == '`' &&
            [text characterAtIndex:i + 1] == '`' &&
            [text characterAtIndex:i + 2] == '`' &&
            ![self characterAtIndex:i isEscapedInString:text]) {

            NSUInteger openTick = i;
            NSUInteger contentStart = i + 3;

            NSRange closeRange = [text rangeOfString:@"```"
                                             options:0
                                               range:NSMakeRange(contentStart, length - contentStart)];

            NSUInteger lineEnd = contentStart;
            NSUInteger headerLimit = closeRange.location == NSNotFound ? length : closeRange.location;
            while (lineEnd < headerLimit && [text characterAtIndex:lineEnd] != '\n') {
                lineEnd++;
            }

            // A language header is a single token followed by a newline.
            // If content begins on the opening line, it belongs to the code block.
            if (lineEnd < headerLimit) {
                NSString *header = [text substringWithRange:NSMakeRange(contentStart,
                                                                        lineEnd - contentStart)];
                NSRegularExpression *language = [self cachedRegexWithPattern:@"^[A-Za-z0-9_+.-]{1,32}$"
                                                                       options:0];
                if (header.length == 0 ||
                    [language firstMatchInString:header options:0
                                           range:NSMakeRange(0, header.length)]) {
                    contentStart = lineEnd + 1;
                }
            }
            if (closeRange.location == NSNotFound) {
                closeRange = NSMakeRange(length, 0);
            }

            NSRange contentRange = NSMakeRange(contentStart, closeRange.location - contentStart);

            NSDictionary *codeAttrs = @{
                (NSString *)kCTFontAttributeName: [self ctFontRef:_codeFont],
                DCMarkdownBlockTypeAttributeName: @(DCMarkdownBlockTypeCode),
                kDCMarkdownLiteralCodeAttribute: @YES
            };
            if (contentRange.length > 0 && NSMaxRange(contentRange) <= string.length) {
                [self applyBackgroundStyle:DCMarkdownBackgroundStyleCode
                                  toRange:contentRange
                                 inString:string
                            overrideColor:nil];
                [string addAttributes:codeAttrs range:contentRange];
            }

            [protectedRanges addObject:[NSValue valueWithRange:contentRange]];

            // Queue fence ranges for stripping after the loop
            if (closeRange.location != length) {
                [rangesToStrip addObject:[NSValue valueWithRange:closeRange]];
            }
            [rangesToStrip addObject:[NSValue valueWithRange:NSMakeRange(openTick, contentStart - openTick)]];

            i = NSMaxRange(closeRange) > 0 ? NSMaxRange(closeRange) : length;
        } else {
            i++;
        }
    }

    // Strip fence markers in reverse order to preserve positions
    NSArray *sorted = [rangesToStrip sortedArrayUsingComparator:^NSComparisonResult(NSValue *a, NSValue *b) {
        return a.rangeValue.location < b.rangeValue.location ? NSOrderedDescending : NSOrderedAscending;
    }];
    for (NSValue *val in sorted) {
        NSRange range = val.rangeValue;
        if (NSMaxRange(range) <= string.length) {
            [self replaceCharactersInRange:range
                                withString:@""
                                  inString:string
                           protectedRanges:protectedRanges];
        }
    }
}


#pragma mark - Step 3: Block Level Formatting

- (void)applyBlockLevelFormatting:(NSMutableAttributedString *)string
                   protectedRanges:(NSMutableArray *)protectedRanges {
    NSString *text = string.string;
    NSArray *lines = [text componentsSeparatedByString:@"\n"];
    NSUInteger lineStart = 0;
    NSInteger cumulativeDelta = 0;

    for (NSString *line in lines) {
        NSUInteger lineLength = line.length;
        NSRange lineRange = NSMakeRange(lineStart + cumulativeDelta, lineLength);

        if (lineRange.location + lineLength > string.length) {
            lineStart += lineLength + 1;
            continue;
        }

        if (![self location:lineRange.location isProtectedBy:protectedRanges]) {
            NSUInteger lengthBefore = string.length;
            [self applyBlockFormattingToLine:line
                                       range:lineRange
                                    inString:string
                             protectedRanges:protectedRanges];
            NSInteger delta = (NSInteger)string.length - (NSInteger)lengthBefore;
            cumulativeDelta += delta;
        }
        lineStart += lineLength + 1;
    }
}

- (void)applyBlockFormattingToLine:(NSString *)line
                              range:(NSRange)lineRange
                           inString:(NSMutableAttributedString *)string
                    protectedRanges:(NSMutableArray *)protectedRanges {
    if (line.length == 0) return;

    if ([line hasPrefix:@"### "]) {
        [self addAttributes:[self attributesForFont:_h3Font color:_defaultColor]
                    toRange:lineRange inString:string];
        [self replaceCharactersInRange:NSMakeRange(lineRange.location, 4) withString:@"" inString:string protectedRanges:protectedRanges];
        return;
    }
    if ([line hasPrefix:@"## "]) {
        [self addAttributes:[self attributesForFont:_h2Font color:_defaultColor]
                    toRange:lineRange inString:string];
        [self replaceCharactersInRange:NSMakeRange(lineRange.location, 3) withString:@"" inString:string protectedRanges:protectedRanges];
        return;
    }
    if ([line hasPrefix:@"# "]) {
        [self addAttributes:[self attributesForFont:_h1Font color:_defaultColor]
                    toRange:lineRange inString:string];
        [self replaceCharactersInRange:NSMakeRange(lineRange.location, 2) withString:@"" inString:string protectedRanges:protectedRanges];
        return;
    }
    if ([line hasPrefix:@"-# "]) {
        [self addAttributes:[self attributesForFont:_subtextFont color:_subtextColor]
                    toRange:lineRange inString:string];
        [self replaceCharactersInRange:NSMakeRange(lineRange.location, 3) withString:@"" inString:string protectedRanges:protectedRanges];
        // Don't return — let inline formatting run on this line
    }
    if ([line hasPrefix:@">>> "] || [line hasPrefix:@"> "]) {
        NSUInteger prefixLength = [line hasPrefix:@">>> "] ? 4 : 2;
        NSRange prefixRange = NSMakeRange(lineRange.location, prefixLength);
        
        // Replace prefix with bar character + space
        [self replaceCharactersInRange:prefixRange withString:@"▎ " inString:string protectedRanges:protectedRanges];
        
        // Adjust lineRange for the replacement
        NSInteger lengthDelta = 2 - (NSInteger)prefixLength;
        NSRange adjustedRange = NSMakeRange(lineRange.location, lineRange.length + lengthDelta);
        
        // Style the bar character with default color
        [string addAttribute:(NSString *)kCTForegroundColorAttributeName
                       value:(__bridge id)_defaultColor.CGColor
                       range:NSMakeRange(lineRange.location, 1)];
        
        // Style the text with blockquote color and indent
        CGFloat indent = 12.0f;
        CGFloat firstLine = 0.0f;
        CTParagraphStyleSetting settings[] = {
            { kCTParagraphStyleSpecifierHeadIndent,          sizeof(CGFloat), &indent },
            { kCTParagraphStyleSpecifierFirstLineHeadIndent, sizeof(CGFloat), &firstLine }
        };
        CTParagraphStyleRef paraStyle = CTParagraphStyleCreate(settings, 2);
        [string addAttribute:(NSString *)kCTParagraphStyleAttributeName
                       value:(__bridge id)paraStyle
                       range:adjustedRange];
        CFRelease(paraStyle);
        
        [string addAttribute:(NSString *)kCTForegroundColorAttributeName
                       value:(__bridge id)_blockquoteColor.CGColor
                       range:adjustedRange];
        
        [string addAttribute:DCMarkdownBlockTypeAttributeName
                       value:@(DCMarkdownBlockTypeBlockquote)
                       range:adjustedRange];

        // Check for subtext inside blockquote
        NSString *afterPrefix = [line substringFromIndex:prefixLength];
        if ([afterPrefix hasPrefix:@"-# "]) {
            NSRange subtextRange = NSMakeRange(lineRange.location + 2, adjustedRange.length - 2);
            [self addAttributes:[self attributesForFont:_subtextFont color:_subtextColor]
                        toRange:subtextRange inString:string];
            // Strip the -# marker
            NSRange markerRange = NSMakeRange(lineRange.location + 2, 3);
            if (NSMaxRange(markerRange) <= string.length) {
                [self replaceCharactersInRange:markerRange withString:@"" inString:string protectedRanges:protectedRanges];
            }
        }
    }

    if ([line hasPrefix:@"  - "] || [line hasPrefix:@"  * "]) {
        NSRange markerRange = NSMakeRange(lineRange.location + 2, 1);
        [self replaceCharactersInRange:markerRange withString:@"◦" inString:string protectedRanges:protectedRanges];
        
        [string addAttribute:(NSString *)kCTFontAttributeName
                       value:[self ctFontRef:[UIFont systemFontOfSize:14]]
                       range:NSMakeRange(lineRange.location + 2, 1)];
        
        CGFloat hangIndent = 28.0f;
        CGFloat firstLine  = 0.0f;
        CTParagraphStyleSetting settings[] = {
            { kCTParagraphStyleSpecifierHeadIndent,          sizeof(CGFloat), &hangIndent },
            { kCTParagraphStyleSpecifierFirstLineHeadIndent, sizeof(CGFloat), &firstLine  }
        };
        CTParagraphStyleRef paraStyle = CTParagraphStyleCreate(settings, 2);
        [string addAttribute:(NSString *)kCTParagraphStyleAttributeName
                       value:(__bridge id)paraStyle
                       range:lineRange];
        CFRelease(paraStyle);
        return;
    }

    if ([line hasPrefix:@"- "] || [line hasPrefix:@"* "]) {
        NSRange markerRange = NSMakeRange(lineRange.location, 1);
        [self replaceCharactersInRange:markerRange withString:@"•" inString:string protectedRanges:protectedRanges];
        
        [string addAttribute:(NSString *)kCTFontAttributeName
                       value:[self ctFontRef:[UIFont systemFontOfSize:15]]
                       range:NSMakeRange(lineRange.location, 1)];
        
        CGFloat hangIndent = 14.0f;
        CGFloat firstLine  = 0.0f;
        CTParagraphStyleSetting settings[] = {
            { kCTParagraphStyleSpecifierHeadIndent,          sizeof(CGFloat), &hangIndent },
            { kCTParagraphStyleSpecifierFirstLineHeadIndent, sizeof(CGFloat), &firstLine  },
        };
        CTParagraphStyleRef paraStyle = CTParagraphStyleCreate(settings, 2);
        [string addAttribute:(NSString *)kCTParagraphStyleAttributeName
                       value:(__bridge id)paraStyle
                       range:lineRange];
        CFRelease(paraStyle);
        return;
    }
}


#pragma mark - Step 4: Inline Formatting

- (void)applyInlineFormatting:(NSMutableAttributedString *)string
               protectedRanges:(NSMutableArray *)protectedRanges {
    static NSCharacterSet *inlineMarkerSet = nil;
    static dispatch_once_t inlineMarkerOnce;
    dispatch_once(&inlineMarkerOnce, ^{
        inlineMarkerSet = [NSCharacterSet characterSetWithCharactersInString:@"*_~`|["];
    });
    if ([string.string rangeOfCharacterFromSet:inlineMarkerSet].location == NSNotFound) return;

    [self applyPattern:@"(?<!\\\\)\\*\\*\\*(.+?)\\*\\*\\*"
                  font:_boldItalicFont color:nil strikethrough:NO underline:NO
                string:string protectedRanges:protectedRanges];

    [self applyPattern:@"(?<!\\\\)\\*\\*(.+?)\\*\\*"
                  font:_boldFont color:nil strikethrough:NO underline:NO
                string:string protectedRanges:protectedRanges];

    [self applyPattern:@"(?<!\\\\)__(.+?)__"
                  font:_underlineFont color:nil strikethrough:NO underline:YES
                string:string protectedRanges:protectedRanges];

    [self applyPattern:@"(?<!\\*)(?<!\\\\)\\*(?!\\*)(.*?)(?<!\\*)\\*(?!\\*)"
                  font:_italicFont color:nil strikethrough:NO underline:NO
                string:string protectedRanges:protectedRanges];

    [self applyPattern:@"(?<![a-zA-Z0-9])(?<!\\\\)_(?!_)(.+?)(?<!_)_(?!_)(?![a-zA-Z0-9])"
                  font:_italicFont color:nil strikethrough:NO underline:NO
                string:string protectedRanges:protectedRanges];

    [self applyPattern:@"(?<!\\\\)~~(.+?)~~"
                  font:nil color:_strikethroughColor strikethrough:YES underline:NO
                string:string protectedRanges:protectedRanges];

    [self applySpoilers:string protectedRanges:protectedRanges];
}

- (void)applyEscapes:(NSMutableAttributedString *)string
      protectedRanges:(NSMutableArray *)protectedRanges {
    if ([string.string rangeOfString:@"\\"].location == NSNotFound) return;

    NSRegularExpression *regex = [self cachedRegexWithPattern:@"\\\\([^0-9A-Za-z\\s])"
                                                      options:0];
    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self rangeContainsLiteralCode:match.range inString:string]) continue;

        NSRange backslashRange = NSMakeRange(match.range.location, 1);
        [self replaceCharactersInRange:backslashRange
                            withString:@""
                              inString:string
                       protectedRanges:protectedRanges];
    }
}

- (void)applyInlineCode:(NSMutableAttributedString *)string
         protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:@"`([^`\\n]+)`"
                                                      options:0];

    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        if ([self characterAtIndex:match.range.location isEscapedInString:string.string]) continue;

        NSUInteger codeEnd = NSMaxRange(match.range);
        BOOL isMarkdownLinkLabel = match.range.location > 0 &&
            codeEnd + 1 < string.length &&
            [string.string characterAtIndex:match.range.location - 1] == '[' &&
            [string.string characterAtIndex:codeEnd] == ']' &&
            [string.string characterAtIndex:codeEnd + 1] == '(';
        if (isMarkdownLinkLabel) continue;

        NSDictionary *codeAttrs = @{
            (NSString *)kCTFontAttributeName: [self ctFontRef:_codeFont]
        };
        [self applyBackgroundStyle:DCMarkdownBackgroundStyleCode
                          toRange:match.range
                         inString:string
                    overrideColor:nil];
        [string addAttributes:codeAttrs range:match.range];

        // Strip markers — trailing first to preserve leading position
        NSRange trailingTick = NSMakeRange(NSMaxRange(match.range) - 1, 1);
        [self replaceCharactersInRange:trailingTick withString:@"" inString:string protectedRanges:protectedRanges];
        NSRange leadingTick = NSMakeRange(match.range.location, 1);
        [self replaceCharactersInRange:leadingTick withString:@"" inString:string protectedRanges:protectedRanges];

        NSRange strippedRange = NSMakeRange(match.range.location, match.range.length - 2);
        [string addAttribute:kDCMarkdownLiteralCodeAttribute
                       value:@YES
                       range:strippedRange];
        [protectedRanges addObject:[NSValue valueWithRange:strippedRange]];
    }
}

- (void)applyPattern:(NSString *)pattern
                font:(id)font
               color:(UIColor *)color
       strikethrough:(BOOL)strikethrough
           underline:(BOOL)underline
              string:(NSMutableAttributedString *)string
     protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:pattern
                                                      options:NSRegularExpressionDotMatchesLineSeparators];
    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        NSUInteger trailingLocation = NSMaxRange(match.range) - 1;
        if ([self location:match.range.location isProtectedBy:protectedRanges] ||
            [self location:trailingLocation isProtectedBy:protectedRanges]) {
            continue;
        }

        NSUInteger markerLength = 1;
        NSString *plain = string.string;
        if (match.range.length >= 6 &&
            [plain characterAtIndex:match.range.location] == '*' &&
            [plain characterAtIndex:match.range.location + 1] == '*' &&
            [plain characterAtIndex:match.range.location + 2] == '*') {
            markerLength = 3;
        } else if (match.range.length >= 4) {
            unichar first = [plain characterAtIndex:match.range.location];
            unichar second = [plain characterAtIndex:match.range.location + 1];
            if ((first == '*' && second == '*') ||
                (first == '_' && second == '_') ||
                (first == '~' && second == '~')) {
                markerLength = 2;
            }
        }
        NSUInteger closingMarker = NSMaxRange(match.range) - markerLength;
        if ([self characterAtIndex:match.range.location isEscapedInString:plain] ||
            [self characterAtIndex:closingMarker isEscapedInString:plain]) {
            continue;
        }
        NSRange contentRange = [match rangeAtIndex:1];
        if (contentRange.location == NSNotFound) {
            contentRange = [match rangeAtIndex:2];
        }
        if (contentRange.location == NSNotFound) continue;
        NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
        if (font) {
            attrs[(NSString *)kCTFontAttributeName] = [self ctFontRef:(UIFont *)font];
        }
        if (color) attrs[(NSString *)kCTForegroundColorAttributeName] = (__bridge id)color.CGColor;
        if (underline) attrs[(NSString *)kCTUnderlineStyleAttributeName] = @(kCTUnderlineStyleSingle);
        if (strikethrough) attrs[DTStrikeOutAttribute] = @YES;
        [string addAttributes:attrs range:match.range];
        [protectedRanges addObject:[NSValue valueWithRange:match.range]];
    }
}

- (void)applySpoilers:(NSMutableAttributedString *)string
       protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:@"\\|\\|(.+?)\\|\\|"
                                                      options:NSRegularExpressionDotMatchesLineSeparators];

    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        NSUInteger closingLocation = NSMaxRange(match.range) - 2;
        if ([self location:match.range.location isProtectedBy:protectedRanges] ||
            [self location:closingLocation isProtectedBy:protectedRanges] ||
            [self characterAtIndex:match.range.location isEscapedInString:string.string] ||
            [self characterAtIndex:closingLocation isEscapedInString:string.string]) {
            continue;
        }

        NSRange innerRange = [match rangeAtIndex:1];
        NSString *innerText = [string.string substringWithRange:innerRange];

        NSRange trailingMarker = NSMakeRange(NSMaxRange(match.range) - 2, 2);
        [self replaceCharactersInRange:trailingMarker
                            withString:@""
                              inString:string
                       protectedRanges:protectedRanges];
        NSRange leadingMarker = NSMakeRange(match.range.location, 2);
        [self replaceCharactersInRange:leadingMarker
                            withString:@""
                              inString:string
                       protectedRanges:protectedRanges];

        NSRange spoilerRange = NSMakeRange(match.range.location, innerText.length);
        NSString *encoded = [innerText stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
        NSString *urlString = [NSString stringWithFormat:@"%@://%@", kDCSpoilerScheme, encoded];
        NSURL *spoilerURL = [NSURL URLWithString:urlString];

        [self applyBackgroundStyle:DCMarkdownBackgroundStyleSpoilerHidden
                          toRange:spoilerRange
                         inString:string
                    overrideColor:nil];
        NSURL *originalLink = [string attribute:DTLinkAttribute
                                       atIndex:spoilerRange.location
                                effectiveRange:NULL];
        if ([originalLink isKindOfClass:[NSURL class]]) {
            [string addAttribute:@"DCMarkdownSpoilerOriginalLink"
                           value:originalLink
                           range:spoilerRange];
        }
        [string addAttribute:DTLinkAttribute
                       value:spoilerURL ?: [NSNull null]
                       range:spoilerRange];
        [string addAttribute:DCMarkdownSpoilerAttributeName
                       value:innerText
                       range:spoilerRange];
        [protectedRanges addObject:[NSValue valueWithRange:spoilerRange]];
    }
}

- (void)applyMarkdownLinks:(NSMutableAttributedString *)string
            protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:@"\\[([^\\]]+)\\]\\(([^\\)]+)\\)"
                                                      options:0];

    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        if ([self characterAtIndex:match.range.location isEscapedInString:string.string]) continue;

        NSRange textRange = [match rangeAtIndex:1];
        NSRange urlRange  = [match rangeAtIndex:2];
        NSString *urlString = [string.string substringWithRange:urlRange];

        // Strip angle brackets
        if ([urlString hasPrefix:@"<"] && [urlString hasSuffix:@">"]) {
            urlString = [urlString substringWithRange:NSMakeRange(1, urlString.length - 2)];
        }

        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) continue;

        // Capture existing font before replacement
        id existingFont = [string attribute:(NSString *)kCTFontAttributeName
                                    atIndex:match.range.location
                             effectiveRange:NULL];

        CTFontRef existing = (__bridge CTFontRef)existingFont;
        CGFloat existingSize = existing ? CTFontGetSize(existing) : 14.0f;

        NSString *linkText = [string.string substringWithRange:textRange];
        BOOL isInlineCodeLink = linkText.length >= 2 &&
            [linkText hasPrefix:@"`"] && [linkText hasSuffix:@"`"];
        if (isInlineCodeLink) {
            linkText = [linkText substringWithRange:NSMakeRange(1, linkText.length - 2)];
        }

        [self replaceCharactersInRange:match.range withString:linkText inString:string protectedRanges:protectedRanges];
        NSRange linkRange = NSMakeRange(match.range.location, linkText.length);

        NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
        attrs[(NSString *)kCTForegroundColorAttributeName] = (__bridge id)_linkColor.CGColor;
        UIFont *boldAtSize = [UIFont boldSystemFontOfSize:existingSize];
        attrs[(NSString *)kCTFontAttributeName] = [self ctFontRef:boldAtSize];
        attrs[DTLinkAttribute] = url;
        if (isInlineCodeLink) {
            attrs[kDCMarkdownCodeLinkAttribute] = @YES;
        }

        [string addAttributes:attrs range:linkRange];

        BOOL isAttachmentTag = [linkText hasPrefix:@"📄 "] &&
            [url.path rangeOfString:@"/attachments/" options:NSCaseInsensitiveSearch].location != NSNotFound;
        if (isAttachmentTag) {
            [self applyBackgroundStyle:DCMarkdownBackgroundStyleTag
                              toRange:linkRange
                             inString:string
                        overrideColor:nil];
        } else if (!isInlineCodeLink) {
            [string addAttribute:kDCMarkdownStandardLinkAttribute value:@YES range:linkRange];
        }

        [protectedRanges addObject:[NSValue valueWithRange:linkRange]];
    }
}

- (void)applyCodeLinkFinalStyling:(NSMutableAttributedString *)string {
    if (string.length == 0) return;

    NSMutableArray *ranges = [NSMutableArray array];
    [string enumerateAttribute:kDCMarkdownCodeLinkAttribute
                       inRange:NSMakeRange(0, string.length)
                       options:0
                    usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value && range.length > 0) {
            [ranges addObject:[NSValue valueWithRange:range]];
        }
    }];

    for (NSValue *value in ranges) {
        NSRange range = [value rangeValue];
        [self applyBackgroundStyle:DCMarkdownBackgroundStyleCode
                          toRange:range
                         inString:string
                    overrideColor:nil];
        [string addAttribute:(NSString *)kCTFontAttributeName
                       value:[self ctFontRef:_codeFont]
                       range:range];
        [string addAttribute:(NSString *)kCTForegroundColorAttributeName
                       value:(__bridge id)_linkColor.CGColor
                       range:range];
        [string removeAttribute:kDCMarkdownCodeLinkAttribute range:range];
    }
}

- (void)applyStandardLinkFinalColoring:(NSMutableAttributedString *)string {
    if (string.length == 0) return;

    NSMutableArray *ranges = [NSMutableArray array];
    [string enumerateAttribute:kDCMarkdownStandardLinkAttribute
                       inRange:NSMakeRange(0, string.length)
                       options:0
                    usingBlock:^(id value, NSRange range, BOOL *stop) {
        if (value && range.length > 0) {
            [ranges addObject:[NSValue valueWithRange:range]];
        }
    }];

    for (NSValue *value in ranges) {
        NSRange range = value.rangeValue;
        [string addAttribute:(NSString *)kCTForegroundColorAttributeName
                       value:(__bridge id)_linkColor.CGColor
                       range:range];
        [string removeAttribute:kDCMarkdownStandardLinkAttribute range:range];
    }
}

- (void)applyBackgroundStyle:(DCMarkdownBackgroundStyle)style
                     toRange:(NSRange)range
                    inString:(NSMutableAttributedString *)string
               overrideColor:(UIColor *)overrideColor {
    if (range.location == NSNotFound || range.length == 0) return;
    if (NSMaxRange(range) > string.length) return;

    UIColor *backgroundColor = nil;
    UIColor *foregroundColor = nil;
    CGFloat cornerRadius = 3.0f;

    switch (style) {
        case DCMarkdownBackgroundStyleTag:
            backgroundColor = overrideColor 
                ?: [UIColor colorWithRed:88/255.0f green:101/255.0f blue:242/255.0f alpha:0.3f];
            foregroundColor = overrideColor
                ?: _mentionColor;
            break;

        case DCMarkdownBackgroundStyleTimestamp:
            backgroundColor = [UIColor colorWithRed:60/255.0f green:62/255.0f blue:68/255.0f alpha:1.0f];
            foregroundColor = [UIColor colorWithRed:180/255.0f green:182/255.0f blue:188/255.0f alpha:1.0f];
            break;

        case DCMarkdownBackgroundStyleCode:
            backgroundColor = [UIColor colorWithRed:30/255.0f green:31/255.0f blue:34/255.0f alpha:1.0f];
            foregroundColor = _codeTextColor;
            break;

        case DCMarkdownBackgroundStyleSpoilerHidden:
            backgroundColor = [UIColor colorWithRed:30/255.0f green:31/255.0f blue:34/255.0f alpha:1.0f];
            foregroundColor = [UIColor colorWithRed:30/255.0f green:31/255.0f blue:34/255.0f alpha:1.0f];
            break;

        case DCMarkdownBackgroundStyleSpoilerRevealed:
            backgroundColor = [UIColor colorWithRed:60/255.0f green:62/255.0f blue:68/255.0f alpha:1.0f];
            foregroundColor = _defaultColor;
            break;
    }

    NSMutableDictionary *attrs = [NSMutableDictionary dictionary];
    
    if (backgroundColor) {
        attrs[DTBackgroundColorAttribute] = 
            (__bridge id)backgroundColor.CGColor;
        attrs[DTBackgroundCornerRadiusAttribute] = @(cornerRadius);
    }
    if (foregroundColor) {
        attrs[(NSString *)kCTForegroundColorAttributeName] = 
            (__bridge id)foregroundColor.CGColor;
    }

    [string addAttributes:attrs range:range];
}


#pragma mark - Step 5: Mentions and Timestamps

- (void)applyEscapedMentions:(NSMutableAttributedString *)string
               protectedRanges:(NSMutableArray *)protectedRanges {
    if ([string.string rangeOfString:@"\\"].location == NSNotFound) return;

    NSRegularExpression *rawMentionRegex = [self cachedRegexWithPattern:@"\\\\(<@(?:!?[0-9]+|&[0-9]+)>)"
                                                                 options:0];
    NSArray *rawMatches = [rawMentionRegex matchesInString:string.string
                                                 options:0
                                                   range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [rawMatches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;

        NSRange backslashRange = NSMakeRange(match.range.location, 1);
        [self replaceCharactersInRange:backslashRange
                            withString:@""
                              inString:string
                       protectedRanges:protectedRanges];

        NSRange rawMentionRange = NSMakeRange(match.range.location, match.range.length - 1);
        [protectedRanges addObject:[NSValue valueWithRange:rawMentionRange]];
    }

    if ([string.string rangeOfString:@"\\@"].location == NSNotFound) return;

    NSRegularExpression *literalMentionRegex = [self cachedRegexWithPattern:@"\\\\@" options:0];
    NSArray *literalMatches = [literalMentionRegex matchesInString:string.string
                                                    options:0
                                                      range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [literalMatches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;

        NSRange backslashRange = NSMakeRange(match.range.location, 1);
        [self replaceCharactersInRange:backslashRange
                            withString:@""
                              inString:string
                       protectedRanges:protectedRanges];

        NSRange mentionPrefixRange = NSMakeRange(match.range.location, 1);
        [protectedRanges addObject:[NSValue valueWithRange:mentionPrefixRange]];
    }
}

- (void)applyMentions:(NSMutableAttributedString *)string
                inGuild:(DCGuild *)guild
       protectedRanges:(NSMutableArray *)protectedRanges {
    NSString *plain = string.string;
    if ([plain rangeOfString:@"<"].location == NSNotFound &&
        [plain rangeOfString:@"@"].location == NSNotFound) return;
    [self applyMentionPattern:@"<@!?([0-9]+)>"
                    urlPrefix:@"discord-user://"
                       string:string inGuild:guild protectedRanges:protectedRanges];

    [self applyMentionPattern:@"<#([0-9]+)>"
                    urlPrefix:@"discord-channel://"
                       string:string inGuild:guild protectedRanges:protectedRanges];

    [self applyMentionPattern:@"<@&([0-9]+)>"
                    urlPrefix:@"discord-role://"
                       string:string inGuild:guild protectedRanges:protectedRanges];

    [self applyLiteralMention:@"@everyone" string:string protectedRanges:protectedRanges];
    [self applyLiteralMention:@"@here"     string:string protectedRanges:protectedRanges];

    [self applyTimestamps:string protectedRanges:protectedRanges];
}

- (void)applyMentionPattern:(NSString *)pattern
                  urlPrefix:(NSString *)urlPrefix
                     string:(NSMutableAttributedString *)string
                    inGuild:(DCGuild *)guild
             protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:pattern options:0];

    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        if ([self characterAtIndex:match.range.location isEscapedInString:string.string]) continue;

        NSRange idRange = [match rangeAtIndex:1];
        NSString *entityID = [string.string substringWithRange:idRange];

        // Look up display name
        NSString *displayText = nil;
        if ([urlPrefix isEqualToString:@"discord-user://"]) {
            DCUser *user = [DCServerCommunicator.sharedInstance userForSnowflake:entityID];
            NSString *name = [user displayNameInGuild:guild];
            displayText = name.length ? [@"@" stringByAppendingString:name] : @"@unknown";
        } else if ([urlPrefix isEqualToString:@"discord-channel://"]) {
            DCChannel *channel = [DCServerCommunicator.sharedInstance.channels objectForKey:entityID];
            BOOL canResolveChannel = channel &&
                (!channel.parentGuild.snowflake.length || channel.readable);
            if (canResolveChannel) {
                if (channel.parentGuild &&
                    !DCMarkdownGuildsMatch(channel.parentGuild, guild)) {
                    displayText = [NSString stringWithFormat:@"%@ > #%@",
                        channel.parentGuild.name, channel.name];
                } else {
                    displayText = [NSString stringWithFormat:@"#%@", channel.name];
                }
            } else {
                displayText = @"#unknown";
            }
        } else if ([urlPrefix isEqualToString:@"discord-role://"]) {
            DCRole *role = [DCServerCommunicator.sharedInstance roleForSnowflake:entityID];
            displayText = role ? [NSString stringWithFormat:@"@%@", role.name] : @"@role";
        }

        if (displayText) {
            [self replaceCharactersInRange:match.range withString:displayText inString:string protectedRanges:protectedRanges];
        }
        NSRange replacedRange = NSMakeRange(match.range.location, displayText.length);

        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@%@", urlPrefix, entityID]];

        [self applyBackgroundStyle:DCMarkdownBackgroundStyleTag
                          toRange:replacedRange
                         inString:string
                    overrideColor:nil];
        [string addAttribute:(NSString *)kCTFontAttributeName
                       value:[self ctFontRef:_boldFont]
                       range:replacedRange];
        [self capEmojiGlyphsInRange:replacedRange inString:string];
        [string addAttribute:DTLinkAttribute
                       value:url ?: [NSNull null]
                       range:replacedRange];
        [protectedRanges addObject:[NSValue valueWithRange:replacedRange]];
    }
}

- (void)applyLiteralMention:(NSString *)literal
                     string:(NSMutableAttributedString *)string
             protectedRanges:(NSMutableArray *)protectedRanges {
    NSString *text = string.string;
    NSRange searchRange = NSMakeRange(0, text.length);
    NSRange found;

    while ((found = [text rangeOfString:literal options:0 range:searchRange]).location != NSNotFound) {
        if (![self range:found isProtectedBy:protectedRanges] &&
            ![self characterAtIndex:found.location isEscapedInString:text]) {
            [self applyBackgroundStyle:DCMarkdownBackgroundStyleTag
                              toRange:found
                             inString:string
                        overrideColor:nil];
            [string addAttribute:(NSString *)kCTFontAttributeName
                           value:[self ctFontRef:_boldFont]
                           range:found];
            [protectedRanges addObject:[NSValue valueWithRange:found]];
        }
        searchRange.location = NSMaxRange(found);
        searchRange.length = text.length - searchRange.location;
    }
}

- (void)applyTimestamps:(NSMutableAttributedString *)string
         protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:@"<t:([0-9]+)(?::([tTdDfFR]))?>"
                                                      options:0];

    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        if ([self characterAtIndex:match.range.location isEscapedInString:string.string]) continue;

        NSRange tsRange    = [match rangeAtIndex:1];
        NSRange styleRange = [match rangeAtIndex:2];

        NSString *unixString = [string.string substringWithRange:tsRange];
        NSTimeInterval ts = [unixString doubleValue];
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:ts];

        NSString *style = (styleRange.location != NSNotFound)
            ? [string.string substringWithRange:styleRange]
            : @"f";

        NSString *formatted = [self formattedTimestamp:date style:style];

        [self replaceCharactersInRange:match.range withString:formatted inString:string protectedRanges:protectedRanges];
        NSRange replacedRange = NSMakeRange(match.range.location, formatted.length);

        [self applyBackgroundStyle:DCMarkdownBackgroundStyleTimestamp
                          toRange:replacedRange
                         inString:string
                    overrideColor:nil];
        [protectedRanges addObject:[NSValue valueWithRange:replacedRange]];
    }
}

- (NSString *)formattedTimestamp:(NSDate *)date style:(NSString *)style {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];

    if ([style isEqualToString:@"t"]) {
        fmt.timeStyle = NSDateFormatterShortStyle;
        fmt.dateStyle = NSDateFormatterNoStyle;
    } else if ([style isEqualToString:@"T"]) {
        fmt.timeStyle = NSDateFormatterMediumStyle;
        fmt.dateStyle = NSDateFormatterNoStyle;
    } else if ([style isEqualToString:@"d"]) {
        fmt.timeStyle = NSDateFormatterNoStyle;
        fmt.dateStyle = NSDateFormatterShortStyle;
    } else if ([style isEqualToString:@"D"]) {
        fmt.timeStyle = NSDateFormatterNoStyle;
        fmt.dateStyle = NSDateFormatterLongStyle;
    } else if ([style isEqualToString:@"F"]) {
        fmt.timeStyle = NSDateFormatterShortStyle;
        fmt.dateStyle = NSDateFormatterFullStyle;
    } else if ([style isEqualToString:@"R"]) {
        NSTimeInterval delta = [[NSDate date] timeIntervalSinceDate:date];
        if (fabs(delta) < 60)       return @"just now";
        if (fabs(delta) < 3600)     return [NSString stringWithFormat:@"%d minutes ago", (int)round(delta / 60)];
        if (fabs(delta) < 86400)    return [NSString stringWithFormat:@"%d hours ago",   (int)round(delta / 3600)];
        if (fabs(delta) < 2592000)  return [NSString stringWithFormat:@"%d days ago",    (int)round(delta / 86400)];
        if (fabs(delta) < 31536000) return [NSString stringWithFormat:@"%d months ago",  (int)round(delta / 2592000)];
        return [NSString stringWithFormat:@"%d years ago", (int)round(delta / 31536000)];
    } else {
        fmt.timeStyle = NSDateFormatterShortStyle;
        fmt.dateStyle = NSDateFormatterLongStyle;
    }

    return [fmt stringFromDate:date];
}


#pragma mark - Step 6: URL Detection

- (void)applyAngleBracketURLs:(NSMutableAttributedString *)string
              protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:@"<((?:https?|ftp)://[^\\s<>]+)>"
                                                      options:NSRegularExpressionCaseInsensitive];
    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        if ([self characterAtIndex:match.range.location isEscapedInString:string.string]) continue;

        NSRange urlRange = [match rangeAtIndex:1];
        NSString *urlString = [string.string substringWithRange:urlRange];
        NSURL *url = [NSURL URLWithString:urlString];
        if (!url) continue;

        [self replaceCharactersInRange:match.range
                            withString:urlString
                              inString:string
                       protectedRanges:protectedRanges];

        NSRange linkedRange = NSMakeRange(match.range.location, urlString.length);
        NSDictionary *attrs = @{
            (NSString *)kCTForegroundColorAttributeName: (__bridge id)_linkColor.CGColor,
            (NSString *)kCTFontAttributeName:            [self ctFontRef:_boldFont],
            DTLinkAttribute:                             url,
            kDCMarkdownStandardLinkAttribute:            @YES
        };
        [string addAttributes:attrs range:linkedRange];
        [protectedRanges addObject:[NSValue valueWithRange:linkedRange]];
    }
}

- (void)applyEscapedURLSchemes:(NSMutableAttributedString *)string
                 protectedRanges:(NSMutableArray *)protectedRanges {
    if ([string.string rangeOfString:@"\\://"].location == NSNotFound) return;

    NSRegularExpression *regex = [self cachedRegexWithPattern:@"\\bhttps?\\\\://[^\\s<>]+"
                                                      options:NSRegularExpressionCaseInsensitive];
    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;

        NSString *escapedURL = [string.string substringWithRange:match.range];
        NSRange escapeRange = [escapedURL rangeOfString:@"\\"];
        if (escapeRange.location == NSNotFound) continue;

        NSRange backslashRange = NSMakeRange(match.range.location + escapeRange.location, 1);
        [self replaceCharactersInRange:backslashRange
                            withString:@""
                              inString:string
                       protectedRanges:protectedRanges];

        NSRange plainURLRange = NSMakeRange(match.range.location, match.range.length - 1);
        [protectedRanges addObject:[NSValue valueWithRange:plainURLRange]];
    }
}

- (void)applyURLDetection:(NSMutableAttributedString *)string
                  inGuild:(DCGuild *)guild
          protectedRanges:(NSMutableArray *)protectedRanges {
    /*
     * NSDataDetector is surprisingly expensive to initialize on iOS 5/6.
     * Most chat messages cannot contain a URL at all, so reject those before
     * touching the system text-checking stack.  Any normal URL/domain has at
     * least a dot, slash, or scheme colon.
     */
    NSString *plain = string.string;
    if ([plain rangeOfString:@"."].location == NSNotFound &&
        [plain rangeOfString:@"/"].location == NSNotFound &&
        [plain rangeOfString:@":"].location == NSNotFound) {
        return;
    }

    NSDataDetector *detector = [self cachedURLDetector];
    if (!detector) return;

    NSArray *matches = [detector matchesInString:string.string
                                         options:0
                                           range:NSMakeRange(0, string.string.length)];

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        
        // Angle-bracket URLs are handled by applyAngleBracketURLs: first.
        NSUInteger loc = match.range.location;
        if (loc > 0 && [string.string characterAtIndex:loc - 1] == '<') continue;
        
        NSURL *url = match.URL;
        if (!url) {
            NSString *urlString = [string.string substringWithRange:match.range];
            url = [NSURL URLWithString:urlString];
        }
        if (!url) continue;

        // Check for Discord channel deep link
        NSString *displayText = nil;
        if ([[url host] isEqualToString:@"discord.com"] &&
            [[url path] hasPrefix:@"/channels/"]) {
            NSArray *components = [url.path componentsSeparatedByString:@"/"];
            
            if (components.count >= 4) {
                // Channel link — existing handling
                NSString *channelId = components[3];
                DCChannel *channel = [DCServerCommunicator.sharedInstance.channels 
                    objectForKey:channelId];
                BOOL canResolveChannel = channel &&
                    (!channel.parentGuild.snowflake.length || channel.readable);
                if (canResolveChannel) {
                    if (channel.parentGuild &&
                        !DCMarkdownGuildsMatch(channel.parentGuild, guild)) {
                        displayText = [NSString stringWithFormat:@"%@ > #%@",
                            channel.parentGuild.name, channel.name];
                    } else {
                        displayText = [NSString stringWithFormat:@"#%@", channel.name];
                    }
                }
            } else if (components.count == 3) {
                // Guild-only link
                NSString *guildId = components[2];
                DCGuild *guild = nil;
                for (DCGuild *g in DCServerCommunicator.sharedInstance.guilds) {
                    if ([g.snowflake isEqualToString:guildId]) {
                        guild = g;
                        break;
                    }
                }
                if (guild) {
                    displayText = [NSString stringWithFormat:@"🏠 %@", guild.name];
                }
            }
        }

        if (displayText) {
            [self replaceCharactersInRange:match.range withString:displayText inString:string protectedRanges:protectedRanges];
            NSRange replacedRange = NSMakeRange(match.range.location, displayText.length);
            [self applyBackgroundStyle:DCMarkdownBackgroundStyleTag
                              toRange:replacedRange
                             inString:string
                        overrideColor:nil];
            [string addAttribute:(NSString *)kCTFontAttributeName
                           value:[self ctFontRef:_boldFont]
                           range:replacedRange];
            [self capEmojiGlyphsInRange:replacedRange inString:string];
            [string addAttribute:DTLinkAttribute
                           value:url
                           range:replacedRange];
            [protectedRanges addObject:[NSValue valueWithRange:replacedRange]];
        } else {
            NSDictionary *attrs = @{
                (NSString *)kCTForegroundColorAttributeName: (__bridge id)_linkColor.CGColor,
                (NSString *)kCTFontAttributeName:            [self ctFontRef:_boldFont],
                DTLinkAttribute:                             url,
                kDCMarkdownStandardLinkAttribute:            @YES
            };
            [string addAttributes:attrs range:match.range];
            [protectedRanges addObject:[NSValue valueWithRange:match.range]];
        }
    }
}

#pragma mark - Custom Emoji Attachments

- (void)applyCustomEmojis:(NSMutableAttributedString *)string
           protectedRanges:(NSMutableArray *)protectedRanges {
    NSString *plain = string.string;
    if ([plain rangeOfString:@"<:"].location == NSNotFound &&
        [plain rangeOfString:@"<a:"].location == NSNotFound) return;
    NSRegularExpression *regex = [self cachedRegexWithPattern:@"<(a?):(\\w+):(\\d+)>"
                                                      options:0];

    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];

    NSArray *spoilerMatches = nil;
    if ([plain rangeOfString:@"||"].location != NSNotFound) {
        NSRegularExpression *spoilerRegex = [self cachedRegexWithPattern:@"\\|\\|(.+?)\\|\\|"
                                                               options:NSRegularExpressionDotMatchesLineSeparators];
        spoilerMatches = [spoilerRegex matchesInString:string.string
                                              options:0
                                                range:NSMakeRange(0, string.string.length)];
    }

    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if ([self range:match.range isProtectedBy:protectedRanges]) continue;
        if ([self characterAtIndex:match.range.location isEscapedInString:string.string]) continue;

        BOOL insideSpoiler = NO;
        for (NSTextCheckingResult *spoilerMatch in spoilerMatches) {
            if (NSIntersectionRange(match.range, spoilerMatch.range).length > 0) {
                insideSpoiler = YES;
                break;
            }
        }
        if (insideSpoiler) continue;

        NSString *emojiID   = [string.string substringWithRange:[match rangeAtIndex:3]];
        NSString *emojiName = [string.string substringWithRange:[match rangeAtIndex:2]];
        BOOL animated       = [match rangeAtIndex:1].length > 0;
        DCEmoji *emoji      = [DCServerCommunicator.sharedInstance emojiForSnowflake:emojiID];

        /*
         * The Discord token contains everything required to resolve the CDN
         * object.  Do not require READY/guild emoji state to exist first: a
         * cold-restored chat is intentionally rendered before IDENTIFY/READY,
         * and external emojis may not belong to the selected guild anyway.
         */
        if (!emoji) {
            emoji = [DCEmoji new];
            emoji.snowflake = emojiID;
            emoji.name = emojiName;
            emoji.animated = animated;
            [DCServerCommunicator.sharedInstance setEmoji:emoji forSnowflake:emojiID];
        } else {
            if (!emoji.name.length) emoji.name = emojiName;
            emoji.animated = animated;
        }

        // SDWebImage handles the disk hit/miss.  If it completes later, the
        // existing EMOJI IMAGE READY notification relayouts visible cells.
        [DCContentManager fetchEmojiImage:emoji];

        // Build the inline attachment. Image may be nil if the fetch hasn't
        // completed yet — the view will be empty until EMOJI IMAGE READY fires
        // and attributedContent is invalidated and rebuilt.
        DTImageTextAttachment *attachment = [[DTImageTextAttachment alloc] init];
        attachment.displaySize = CGSizeMake(18.0f, 18.0f);
        attachment.contentURL = [NSURL URLWithString:
            [NSString stringWithFormat:@"discord-emoji://%@", emojiID]];

        // CTRunDelegate tells CoreText to reserve the correct inline space
        CTRunDelegateCallbacks callbacks;
        memset(&callbacks, 0, sizeof(callbacks));
        callbacks.version    = kCTRunDelegateVersion1;
        callbacks.getAscent  = DCEmojiGetAscent;
        callbacks.getDescent = DCEmojiGetDescent;
        callbacks.getWidth   = DCEmojiGetWidth;
        CTRunDelegateRef runDelegate = CTRunDelegateCreate(&callbacks, NULL);

        // Replace the token with the Unicode attachment placeholder
        [self replaceCharactersInRange:match.range withString:@"\uFFFC" inString:string protectedRanges:protectedRanges];
        NSRange attachRange = NSMakeRange(match.range.location, 1);

        [string addAttributes:@{
            NSAttachmentAttributeName:                   attachment,
            (NSString *)kCTRunDelegateAttributeName:     CFBridgingRelease(runDelegate),
            (NSString *)kCTForegroundColorAttributeName: (__bridge id)[UIColor clearColor].CGColor
        } range:attachRange];

        [protectedRanges addObject:[NSValue valueWithRange:attachRange]];
    }
}


#pragma mark - Utility

- (void)protectPattern:(NSString *)pattern
                string:(NSMutableAttributedString *)string
        protectedRanges:(NSMutableArray *)protectedRanges {
    NSRegularExpression *regex = [self cachedRegexWithPattern:pattern options:0];
    NSArray *matches = [regex matchesInString:string.string
                                      options:0
                                        range:NSMakeRange(0, string.string.length)];
    for (NSTextCheckingResult *match in matches) {
        [protectedRanges addObject:[NSValue valueWithRange:match.range]];
    }
}

@end

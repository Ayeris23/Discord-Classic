//
//  DCLabel.m
//  Discord Classic
//
//  Created by Ayeris on 11/28/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import "DCFontManager.h"
#import "DCLabel.h"
#import <CoreText/CoreText.h>
#import <math.h>

@implementation DCLabel {
    CTFontRef _coreTextFont;
    CTLineRef _fallbackLine;
    CTLineRef _truncatedLine;
    CGFloat _truncatedWidth;
    BOOL _evaluated;
    BOOL _waitingForFonts;
    BOOL _attributedTextSet;
    BOOL _updatingProperties;
}

- (void)clearFallbackLine {
    if (_truncatedLine) CFRelease(_truncatedLine);
    if (_fallbackLine) CFRelease(_fallbackLine);
    if (_coreTextFont) CFRelease(_coreTextFont);
    _coreTextFont = NULL;
    _truncatedLine = NULL;
    _fallbackLine = NULL;
    _truncatedWidth = -1.0f;
}

- (void)stopWaitingForFonts {
    if (!_waitingForFonts) return;
    [[NSNotificationCenter defaultCenter] removeObserver:self
        name:DCFontManagerDidPrepareNotification object:nil];
    _waitingForFonts = NO;
}

- (void)dealloc {
    [self stopWaitingForFonts];
    [self clearFallbackLine];
}

+ (BOOL)textNeedsCascade:(NSString *)text {
    return [DCFontManager textNeedsCascade:text];
}

- (void)invalidateFallbackLine {
    [self stopWaitingForFonts];
    [self clearFallbackLine];
    _evaluated = NO;
    [self setNeedsDisplay];
}

- (void)fontsDidPrepare:(NSNotification *)notification {
    if (!_waitingForFonts) return;
    [self stopWaitingForFonts];
    [self setNeedsDisplay];
    [self setNeedsLayout];
    [self.superview setNeedsLayout];
}

- (void)awakeFromNib {
    [super awakeFromNib];
    [self invalidateFallbackLine];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (!self.window) [self stopWaitingForFonts];
    else if (!_evaluated) {
        [self setNeedsDisplay];
        [self.superview setNeedsLayout];
    }
}

- (void)setText:(NSString *)text {
    if (_updatingProperties) {
        [super setText:text];
        return;
    }
    BOOL changed = _attributedTextSet || !(self.text == text || [self.text isEqualToString:text]);
    if (!changed && _evaluated) return;
    if (changed) [self invalidateFallbackLine];
    _updatingProperties = YES;
    _attributedTextSet = NO;
    [super setText:text];
    _updatingProperties = NO;
}

- (void)setAttributedText:(NSAttributedString *)text {
    if (![UILabel instancesRespondToSelector:@selector(setAttributedText:)]) return;
    if (_updatingProperties) {
        [super setAttributedText:text];
        return;
    }
    [self invalidateFallbackLine];
    _updatingProperties = YES;
    [super setAttributedText:text];
    _updatingProperties = NO;
    _attributedTextSet = text != nil;
}

- (void)setFont:(UIFont *)font {
    BOOL changed = (_evaluated || _waitingForFonts) && ![self.font isEqual:font];
    if (changed) [self invalidateFallbackLine];
    BOOL wasUpdating = _updatingProperties;
    _updatingProperties = YES;
    [super setFont:font];
    _updatingProperties = wasUpdating;
}

- (void)setNumberOfLines:(NSInteger)numberOfLines {
    BOOL changed = (_evaluated || _waitingForFonts) && self.numberOfLines != numberOfLines;
    if (changed) [self invalidateFallbackLine];
    BOOL wasUpdating = _updatingProperties;
    _updatingProperties = YES;
    [super setNumberOfLines:numberOfLines];
    _updatingProperties = wasUpdating;
}

- (void)setAdjustsFontSizeToFitWidth:(BOOL)adjusts {
    BOOL changed = (_evaluated || _waitingForFonts) && self.adjustsFontSizeToFitWidth != adjusts;
    if (changed) [self invalidateFallbackLine];
    BOOL wasUpdating = _updatingProperties;
    _updatingProperties = YES;
    [super setAdjustsFontSizeToFitWidth:adjusts];
    _updatingProperties = wasUpdating;
}

- (void)setLineBreakMode:(NSLineBreakMode)mode {
    BOOL changed = (_evaluated || _waitingForFonts) && self.lineBreakMode != mode;
    if (changed) [self invalidateFallbackLine];
    BOOL wasUpdating = _updatingProperties;
    _updatingProperties = YES;
    [super setLineBreakMode:mode];
    _updatingProperties = wasUpdating;
}

- (void)ensureFallbackLine {
    if (_evaluated || _updatingProperties) return;
    NSString *text = self.text;
    if (_attributedTextSet || self.numberOfLines != 1 || self.adjustsFontSizeToFitWidth ||
        ![DCLabel textNeedsCascade:text] ||
        (self.lineBreakMode != UILineBreakModeTailTruncation &&
         self.lineBreakMode != UILineBreakModeHeadTruncation &&
         self.lineBreakMode != UILineBreakModeMiddleTruncation &&
         self.lineBreakMode != UILineBreakModeClip) ||
        [text rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]].location != NSNotFound) {
        _evaluated = YES;
        return;
    }

    DCFontManager *manager = [DCFontManager sharedManager];
    if (!manager.isPrepared) {
        if ([[NSUserDefaults standardUserDefaults] boolForKey:@"hackyMode"]) {
            _evaluated = YES;
            return;
        }
        if (self.window && !_waitingForFonts) {
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(fontsDidPrepare:)
                name:DCFontManagerDidPrepareNotification object:nil];
            _waitingForFonts = YES;
        }
        return;
    }
    [self stopWaitingForFonts];
    _evaluated = YES;
    CTFontRef font = [manager copyCascadeFontForFont:self.font];
    if (!font) return;
    NSDictionary *attributes = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)font,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName: @YES
    };
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:text attributes:attributes];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    _fallbackLine = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)attributed);
    if (_fallbackLine) _coreTextFont = font;
    else CFRelease(font);
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - start;
    if (elapsed >= 0.020) {
        NSLog(@"[Fonts] Slow label layout %.2fms (%lu UTF-16 units)",
              elapsed * 1000.0, (unsigned long)text.length);
    }
}

- (CGSize)cascadeNaturalSize {
    CGFloat ascent = 0.0f, descent = 0.0f;
    CGFloat width = (CGFloat)CTLineGetTypographicBounds(_fallbackLine, &ascent, &descent, NULL);
    return CGSizeMake(ceilf(width), ceilf(ascent + descent));
}

+ (CGSize)naturalSizeForLabel:(UILabel *)label {
    if (!label || !label.text.length || !label.font) return CGSizeZero;
    if ([label isKindOfClass:[DCLabel class]]) {
        DCLabel *dcLabel = (DCLabel *)label;
        [dcLabel ensureFallbackLine];
        if (dcLabel->_fallbackLine) return [dcLabel cascadeNaturalSize];
    }
    return [label.text sizeWithFont:label.font];
}

- (CGSize)sizeThatFits:(CGSize)size {
    [self ensureFallbackLine];
    if (_updatingProperties || !_fallbackLine) return [super sizeThatFits:size];
    CGSize natural = [self cascadeNaturalSize];
    if (size.width > 0.0f) natural.width = MIN(natural.width, size.width);
    if (size.height > 0.0f) natural.height = MIN(natural.height, size.height);
    return natural;
}

- (CGRect)textRectForBounds:(CGRect)bounds limitedToNumberOfLines:(NSInteger)numberOfLines {
    [self ensureFallbackLine];
    if (_updatingProperties || !_fallbackLine || numberOfLines != 1 || self.adjustsFontSizeToFitWidth)
        return [super textRectForBounds:bounds limitedToNumberOfLines:numberOfLines];

    CGFloat ascent = 0.0f, descent = 0.0f;
    CGFloat width = (CGFloat)CTLineGetTypographicBounds(_fallbackLine, &ascent, &descent, NULL);
    width = MIN(MAX(0.0f, CGRectGetWidth(bounds)), ceilf(width));
    CGFloat height = MIN(MAX(0.0f, CGRectGetHeight(bounds)), ceilf(ascent + descent));
    CGFloat x = CGRectGetMinX(bounds);
    if (self.textAlignment == UITextAlignmentCenter) x = CGRectGetMidX(bounds) - width * 0.5f;
    else if (self.textAlignment == UITextAlignmentRight) x = CGRectGetMaxX(bounds) - width;
    return CGRectMake(x, CGRectGetMidY(bounds) - height * 0.5f, width, height);
}

- (void)setFrame:(CGRect)frame {
    if (!_fallbackLine) {
        [super setFrame:frame];
        return;
    }
    CGSize oldSize = self.bounds.size;
    [super setFrame:frame];
    if (_fallbackLine && !CGSizeEqualToSize(oldSize, self.bounds.size)) [self setNeedsDisplay];
}

- (void)setBounds:(CGRect)bounds {
    if (!_fallbackLine) {
        [super setBounds:bounds];
        return;
    }
    CGRect oldBounds = self.bounds;
    [super setBounds:bounds];
    if (_fallbackLine && !CGRectEqualToRect(oldBounds, bounds)) [self setNeedsDisplay];
}

- (CTLineRef)fallbackLineForWidth:(CGFloat)width {
    if (CTLineGetTypographicBounds(_fallbackLine, NULL, NULL, NULL) <= width)
        return _fallbackLine;
    if (self.lineBreakMode == UILineBreakModeClip) return _fallbackLine;
    CTLineTruncationType truncation = kCTLineTruncationEnd;
    if (self.lineBreakMode == UILineBreakModeHeadTruncation) truncation = kCTLineTruncationStart;
    else if (self.lineBreakMode == UILineBreakModeMiddleTruncation) truncation = kCTLineTruncationMiddle;
    if (_truncatedWidth == width) return _truncatedLine;
    if (_truncatedLine) CFRelease(_truncatedLine);
    _truncatedLine = NULL;
    _truncatedWidth = width;

    if (!_coreTextFont) return _fallbackLine;
    NSDictionary *attributes = @{
        (__bridge NSString *)kCTFontAttributeName: (__bridge id)_coreTextFont,
        (__bridge NSString *)kCTForegroundColorFromContextAttributeName: @YES
    };
    NSAttributedString *ellipsis = [[NSAttributedString alloc] initWithString:@"\u2026"
                                                                  attributes:attributes];
    CTLineRef token = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)ellipsis);
    if (token) {
        _truncatedLine = CTLineCreateTruncatedLine(_fallbackLine, width,
                                                   truncation, token);
        CFRelease(token);
    }
    return _truncatedLine;
}

- (void)drawTextInRect:(CGRect)rect {
    [self ensureFallbackLine];
    if (_updatingProperties || !_fallbackLine || self.numberOfLines != 1 || self.adjustsFontSizeToFitWidth) {
        [super drawTextInRect:rect];
        return;
    }
    CGRect bounds = self.bounds;
    CGFloat width = CGRectGetWidth(bounds);
    if (width <= 0.0f || CGRectGetHeight(bounds) <= 0.0f) return;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    CTLineRef line = [self fallbackLineForWidth:width];
    if (!line) return;
    CGContextRef context = UIGraphicsGetCurrentContext();
    if (!context) return;

    static BOOL reportedDraw = NO;
    if (!reportedDraw) {
        reportedDraw = YES;
        NSLog(@"[Fonts] DCLabel cascade draw active");
    }

    CGFloat ascent = 0.0f, descent = 0.0f;
    CGFloat lineWidth = (CGFloat)CTLineGetTypographicBounds(line, &ascent, &descent, NULL);
    CGFloat x = 0.0f;
    if (self.textAlignment == UITextAlignmentCenter) x = (width - lineWidth) * 0.5f;
    else if (self.textAlignment == UITextAlignmentRight) x = width - lineWidth;
    CGFloat y = (CGRectGetHeight(bounds) - ascent - descent) * 0.5f + descent;
    CGFloat scale = self.contentScaleFactor;
    if (scale <= 0.0f) scale = 1.0f;
    x = roundf(x * scale) / scale;
    y = roundf(y * scale) / scale;
    UIColor *color = (self.highlighted ? self.highlightedTextColor : nil)
        ?: self.textColor ?: [UIColor blackColor];

    CGContextSaveGState(context);
    CGContextClipToRect(context, bounds);
    CGContextTranslateCTM(context, CGRectGetMinX(bounds), CGRectGetMaxY(bounds));
    CGContextScaleCTM(context, 1.0f, -1.0f);
    CGContextSetTextMatrix(context, CGAffineTransformIdentity);
    CGContextSetTextDrawingMode(context, kCGTextFill);
    if (self.shadowColor) {
        CGContextSetFillColorWithColor(context, self.shadowColor.CGColor);
        CGContextSetTextPosition(context, x + self.shadowOffset.width, y - self.shadowOffset.height);
        CTLineDraw(line, context);
    }
    CGContextSetFillColorWithColor(context, color.CGColor);
    CGContextSetTextPosition(context, x, y);
    CTLineDraw(line, context);
    CGContextRestoreGState(context);
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - start;
    if (elapsed >= 0.020) {
        NSLog(@"[Fonts] Slow label draw %.2fms (%lu UTF-16 units)",
              elapsed * 1000.0, (unsigned long)self.text.length);
    }
}

@end

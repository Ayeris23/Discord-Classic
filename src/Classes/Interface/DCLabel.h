//
//  DCLabel.h
//  Discord Classic
//
//  Created by Ayeris on 11/28/26.
//  Copyright (c) 2026 Ayeris All rights reserved.
//

#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>

@interface DCLabel : UILabel

// Measures the current text using the same font as the drawing path.
+ (CGSize)naturalSizeForLabel:(UILabel *)label;
+ (BOOL)textNeedsCascade:(NSString *)text;

@end

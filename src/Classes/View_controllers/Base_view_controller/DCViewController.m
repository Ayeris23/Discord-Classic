//
//  DCViewController.m
//  Discord Classic
//
//  Created by bag.xml on 3/4/18.
//  Copyright (c) 2018 bag.xml. All rights reserved.
//

#import "DCViewController.h"
#import "DCGuildListViewController.h"
#import "DCServerCommunicator.h"
#import "DCImageViewController.h"
#import "DCInterfaceStyle.h"
#import "DCFontManager.h"
#import "DCLabel.h"
#import <math.h>

@interface DCNavigationBackButton : UIButton
- (BOOL)updateTitle:(NSString *)title maximumWidth:(CGFloat)maximumWidth;
@end

@implementation DCNavigationBackButton {
    DCLabel *_captionLabel;
    CGFloat _naturalWidth;
}

- (id)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self setBackgroundImage:[DCInterfaceStyle navigationBackButtonBackgroundImage]
                         forState:UIControlStateNormal];
        [self setBackgroundImage:[DCInterfaceStyle navigationBackButtonPressedBackgroundImage]
                         forState:UIControlStateHighlighted];
        self.adjustsImageWhenHighlighted = NO;
        _captionLabel = [[DCLabel alloc] initWithFrame:CGRectZero];
        _captionLabel.backgroundColor = [UIColor clearColor];
        _captionLabel.font = [UIFont boldSystemFontOfSize:12.0f];
        _captionLabel.textColor = [UIColor whiteColor];
        _captionLabel.shadowColor = [UIColor blackColor];
        _captionLabel.shadowOffset = CGSizeMake(0.0f, -1.0f);
        _captionLabel.textAlignment = UITextAlignmentCenter;
        _captionLabel.lineBreakMode = UILineBreakModeTailTruncation;
        _captionLabel.userInteractionEnabled = NO;
        _captionLabel.isAccessibilityElement = NO;
        [self addSubview:_captionLabel];
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
    }
    return self;
}

- (BOOL)updateTitle:(NSString *)title maximumWidth:(CGFloat)maximumWidth {
    if (![_captionLabel.text isEqualToString:title]) {
        _captionLabel.text = title;
        self.accessibilityLabel = title;
        _naturalWidth = [DCLabel naturalSizeForLabel:_captionLabel].width + 27.0f;
    }
    CGFloat width = MIN(MAX(40.0f, _naturalWidth), maximumWidth);
    if (self.frame.size.width == width && self.frame.size.height == 30.0f) return NO;
    CGRect frame = self.frame;
    frame.size = CGSizeMake(width, 30.0f);
    self.frame = frame;
    [self setNeedsLayout];
    return YES;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _captionLabel.frame = CGRectMake(15.0f, 0.0f,
        MAX(0.0f, self.bounds.size.width - 27.0f), self.bounds.size.height);
}

@end

@implementation DCViewController

+ (void)initialize {
    if (self != [DCViewController class]) {
        return;
    }

    UIBarButtonItem *navigationBarButtons =
        [UIBarButtonItem appearanceWhenContainedIn:[UINavigationBar class],
                                                [DCViewController class],
                                                nil];

    [navigationBarButtons
        setBackButtonBackgroundImage:[DCInterfaceStyle navigationBackButtonBackgroundImage]
                            forState:UIControlStateNormal
                          barMetrics:UIBarMetricsDefault];
    [navigationBarButtons
        setBackButtonBackgroundImage:[DCInterfaceStyle navigationBackButtonPressedBackgroundImage]
                            forState:UIControlStateHighlighted
                          barMetrics:UIBarMetricsDefault];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center removeObserver:self name:DCFontManagerDidPrepareNotification object:nil];
    [center addObserver:self selector:@selector(navigationFontsDidPrepare:)
                   name:DCFontManagerDidPrepareNotification object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)navigationFontsDidPrepare:(NSNotification *)notification {
    if ([self isViewLoaded]) [self.view setNeedsLayout];
}

- (void)popUnicodeBackButton:(DCNavigationBackButton *)sender {
    if (self.viewControllers.count < 2 ||
        self.topViewController.navigationItem.leftBarButtonItem.customView != sender ||
        self.topViewController.navigationItem.hidesBackButton) return;
    [self popViewControllerAnimated:YES];
}

- (void)updateBackButtonForController:(UIViewController *)controller
                  previousController:(UIViewController *)previous {
    if (!controller) return;
    UINavigationItem *item = controller.navigationItem;
    UIBarButtonItem *left = item.leftBarButtonItem;
    BOOL ownsLeft = [left.customView isKindOfClass:[DCNavigationBackButton class]];
    NSArray *leftItems = item.leftBarButtonItems;
    if (leftItems.count > 1) {
        NSMutableArray *remaining = nil;
        for (UIBarButtonItem *candidate in leftItems) {
            if ([candidate.customView isKindOfClass:[DCNavigationBackButton class]]) {
                if (!remaining) remaining = [leftItems mutableCopy];
                [remaining removeObjectIdenticalTo:candidate];
            }
        }
        if (remaining) item.leftBarButtonItems = remaining;
        return;
    }
    UIBarButtonItem *source = previous.navigationItem.backBarButtonItem;
    NSString *title = source ? source.title : (previous.navigationItem.title ?: previous.title);
    BOOL useCascade = previous && !item.hidesBackButton && !item.leftItemsSupplementBackButton &&
        (!left || ownsLeft) &&
        !source.image && !source.customView && [DCLabel textNeedsCascade:title] &&
        ![[NSUserDefaults standardUserDefaults] boolForKey:@"hackyMode"] &&
        [DCFontManager sharedManager].isPrepared;

    if (!useCascade) {
        if (ownsLeft) item.leftBarButtonItem = nil;
        return;
    }

    CGFloat barWidth = self.navigationBar.bounds.size.width;
    if (barWidth <= 0.0f) barWidth = 320.0f;
    CGFloat maximumWidth = MAX(40.0f, floorf(barWidth * 0.45f));
    DCNavigationBackButton *button = ownsLeft ? (DCNavigationBackButton *)left.customView :
        [[DCNavigationBackButton alloc] initWithFrame:CGRectZero];
    BOOL resized = [button updateTitle:title maximumWidth:maximumWidth];
    BOOL enabled = !source || source.enabled;
    if (button.enabled != enabled) button.enabled = enabled;
    if (!ownsLeft) {
        [button addTarget:self action:@selector(popUnicodeBackButton:)
         forControlEvents:UIControlEventTouchUpInside];
        left = [[UIBarButtonItem alloc] initWithCustomView:button];
        left.width = button.frame.size.width;
        left.enabled = enabled;
        item.leftBarButtonItem = left;
    } else {
        if (left.enabled != enabled) left.enabled = enabled;
        if (resized) {
            left.width = button.frame.size.width;
            [self.navigationBar setNeedsLayout];
        }
    }
}

- (void)pushViewController:(UIViewController *)viewController animated:(BOOL)animated {
    if ([self isViewLoaded] && self.topViewController != viewController) {
        [self updateBackButtonForController:viewController previousController:self.topViewController];
    }
    [super pushViewController:viewController animated:animated];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    NSArray *stack = self.viewControllers;
    NSUInteger count = stack.count;
    UIViewController *previous = count > 1 ? [stack objectAtIndex:count - 2] : nil;
    [self updateBackButtonForController:self.topViewController previousController:previous];
}

- (BOOL)shouldAutorotateToInterfaceOrientation:(UIInterfaceOrientation)interfaceOrientation {
    if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad ||
        [DCImageViewController isImageViewerActive]) {
        return (interfaceOrientation != UIInterfaceOrientationPortraitUpsideDown);
    }
    return (interfaceOrientation == UIInterfaceOrientationPortrait);
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (NSUInteger)supportedInterfaceOrientations {
    if ([[UIDevice currentDevice] userInterfaceIdiom] == UIUserInterfaceIdiomPad ||
        [DCImageViewController isImageViewerActive]) {
        return UIInterfaceOrientationMaskAllButUpsideDown;
    }
    return UIInterfaceOrientationMaskPortrait;
}

@end

#import "SLUISceneSupport.h"
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>

Class SLPrivateClass(NSString *name) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *paths = @[
            @"/System/Library/PrivateFrameworks/FrontBoard.framework/FrontBoard",
            @"/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices",
            @"/System/Library/PrivateFrameworks/BoardServices.framework/BoardServices",
            @"/System/Library/PrivateFrameworks/UIKitCore.framework/UIKitCore",
        ];
        for (NSString *path in paths) {
            dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL);
        }
    });
    return NSClassFromString(name);
}

id SLSceneObject(id object, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, sel);
}

void SLSceneSetInteger(id object, NSString *selectorName, NSInteger value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(object, sel, value);
}

void SLSceneSetEdgeInsets(id object, NSString *selectorName, UIEdgeInsets value) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return;
    ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(object, sel, value);
}

static UIEdgeInsets SLRotateInsets(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return UIEdgeInsetsMake(insets.left, 0, insets.right, insets.bottom);
        case UIInterfaceOrientationLandscapeRight:
            return UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, 0);
        default:
            return insets;
    }
}

/// 上游 UIKitHooks.m 的等价实现，逐行对照：
/// swizzle FBScene 的 _performUpdateWithoutActivation:，用 sceneView.superview
/// 的 safeAreaInsets 除以缩放比例写回 guest。
static BOOL SLHasRemoteSheetProviderSelector = NO;

static void SLHookFBScenePerformUpdateWithoutActivation(id self, SEL _cmd,
                                                       void (^updateBlock)(id, id)) {
    if (SLHasRemoteSheetProviderSelector &&
        [self respondsToSelector:NSSelectorFromString(@"ui_viewServiceComponent")]) {
        id component = SLSceneObject(self, @"ui_viewServiceComponent");
        if (component) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), updateBlock);
            return;
        }
    }
    id controller = SLSceneObject(self, @"delegate");
    UIView *view = nil;
    if ([controller respondsToSelector:NSSelectorFromString(@"sceneView")]) {
        view = ((id (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"sceneView"));
    }
    if (!view) {
        ((void (*)(id, SEL, id))objc_msgSend)(
            self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), updateBlock);
        return;
    }
    void (^wrapped)(id, id) = ^(id settings, id context) {
        updateBlock(settings, context);
        CGAffineTransform transform = view.transform;
        UIEdgeInsets orig = view.superview.safeAreaInsets;
        NSInteger orientation = 0;
        SEL oiSel = NSSelectorFromString(@"interfaceOrientation");
        if ([settings respondsToSelector:oiSel]) {
            orientation = ((NSInteger (*)(id, SEL))objc_msgSend)(settings, oiSel);
        }
        if (SLHasRemoteSheetProviderSelector &&
            UIInterfaceOrientationIsLandscape((UIInterfaceOrientation)orientation)) {
            orig.top = 0;
        }
        CGFloat sx = fabs(transform.a) > 0.01 ? fabs(transform.a) : 1.0;
        CGFloat sy = fabs(transform.d) > 0.01 ? fabs(transform.d) : 1.0;
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / sy, orig.left / sx,
                                              orig.bottom / sy, orig.right / sx);
        if (@available(iOS 19.0, *)) {
            SEL edgeSel = NSSelectorFromString(@"setSafeAreaEdgeInsets:");
            if ([settings respondsToSelector:edgeSel]) {
                ((void (*)(id, SEL, UIEdgeInsets))objc_msgSend)(settings, edgeSel, insets);
            }
            SLSceneSetEdgeInsets(settings, @"setSafeAreaInsetsPortrait:",
                                 SLRotateInsets(insets, (UIInterfaceOrientation)orientation));
        } else {
            SLSceneSetEdgeInsets(settings, @"setSafeAreaInsetsPortrait:", insets);
        }
    };
    ((void (*)(id, SEL, id))objc_msgSend)(
        self, NSSelectorFromString(@"hook__performUpdateWithoutActivation:"), wrapped);
}

void SLUIKitFixesInit(void) {
    Class fbSceneClass = SLPrivateClass(@"FBScene");
    if (!fbSceneClass) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SLHasRemoteSheetProviderSelector =
            [fbSceneClass instancesRespondToSelector:NSSelectorFromString(@"ui_viewServiceComponent")];
        SEL originalSel = NSSelectorFromString(@"_performUpdateWithoutActivation:");
        SEL hookSel = NSSelectorFromString(@"hook__performUpdateWithoutActivation:");
        Method original = class_getInstanceMethod(fbSceneClass, originalSel);
        if (!original) return;
        class_addMethod(fbSceneClass, hookSel,
                        (IMP)SLHookFBScenePerformUpdateWithoutActivation, "v@:@");
        Method hook = class_getInstanceMethod(fbSceneClass, hookSel);
        if (hook) method_exchangeImplementations(original, hook);
    });
}

@implementation SLResizeHandleView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin |
                                UIViewAutoresizingFlexibleTopMargin;
        self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.82];
        self.layer.cornerRadius = 9;
        self.layer.borderWidth = 0.8;
        self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.25;
        self.layer.shadowRadius = 4;
        self.layer.shadowOffset = CGSizeMake(0, 2);

        UIImageView *icon = [[UIImageView alloc]
            initWithImage:[UIImage systemImageNamed:@"arrow.down.right"]];
        icon.tintColor = UIColor.whiteColor;
        icon.contentMode = UIViewContentModeScaleAspectFit;
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:icon];
        [NSLayoutConstraint activateConstraints:@[
            [icon.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [icon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [icon.widthAnchor constraintEqualToConstant:fmax(14, frame.size.width * 0.55)],
            [icon.heightAnchor constraintEqualToAnchor:icon.widthAnchor],
        ]];
    }
    return self;
}
@end

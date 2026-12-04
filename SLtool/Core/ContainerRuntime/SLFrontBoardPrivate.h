//
//  SLFrontBoardPrivate.h
//  SLtool
//
//  编译期强类型声明，逐行对照 LiveContainer 3.7.2 的
//  MultitaskSupport/UIKitPrivate+MultitaskSupport.h。
//
//  这里的类名一律用 SLSL* 前缀做「编译期占位」：运行时通过 NSClassFromString
//  拿到同名真类再 cast 过来。这样既能让编译器按正确 ABI 传递 audit_token_t /
//  CGRect / UIEdgeInsets 这些结构体（objc_msgSend 变参转发在 arm64 上对大
//  结构体有隐患），又不需要在 target 里链接 FrontBoard / RunningBoardServices。
//
//  上游的等价写法：
//    RBSSceneIdentity *id = [PrivClass(FBSSceneIdentity) identityForIdentifier:...];
//    settings.frame = CGRectMake(0, 0, w, h);
//    [manager registerProcessForAuditToken:processHandle.auditToken];
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <bsm/audit.h>

NS_ASSUME_NONNULL_BEGIN

// RunningBoardServices -----------------------------------------------------
@interface SLRBSProcessPredicate : NSObject
+ (instancetype)predicateMatchingIdentifier:(NSNumber *)identifier;
@end

@interface SLRBSProcessHandle : NSObject
@property (nonatomic, readonly) audit_token_t auditToken;
@property (nonatomic, readonly, nullable) id identity;
@end

// BoardServices ------------------------------------------------------------
@interface SLBSCornerRadiusConfiguration : NSObject
- (instancetype)initWithTopLeft:(CGFloat)tl
                     bottomLeft:(CGFloat)bl
                    bottomRight:(CGFloat)br
                        topRight:(CGFloat)tr;
@end

// FrontBoard ---------------------------------------------------------------
@interface SLFBProcessManager : NSObject
+ (instancetype)sharedInstance;
- (void)registerProcessForAuditToken:(audit_token_t)token;
@end

@interface SLFBScene : NSObject
- (nullable id)settings;
- (void)configureParameters:(void (^)(id parameters))block;
- (void)updateSettingsWithBlock:(void (^)(id settings))block;
@end

// hosting 路径的 shutdown 仍用 destroyScene 清理，保留这个类声明。
@interface SLFBSceneManager : NSObject
+ (instancetype)sharedInstance;
- (void)destroyScene:(id)sceneID withTransitionContext:(nullable id)context;
@end

// UIKit scene settings -----------------------------------------------------
// 用占位类名，避免和 iOS 16+ SDK 里公开的 UIMutableApplicationSceneSettings
// 声明冲突；运行时实例来自 NSClassFromString(@"UIMutableApplicationSceneSettings")。
@interface SLSLApplicationSceneSpecification : NSObject
+ (instancetype)specification;
@end

@interface SLSLApplicationSceneSettings : NSObject
@property (nonatomic) BOOL canShowAlerts;
@property (nonatomic, strong, nullable) id cornerRadiusConfiguration;
@property (nonatomic, strong, nullable) id displayConfiguration;
/// 上游 UIKitPrivate+MultitaskSupport.h:169 声明为 getter=isForeground。
/// 不写 getter= 点语法会发 foreground 消息，真实类不响应该 selector，
/// 导致读回前台状态永远失败。setter 仍是 setForeground:。
@property (nonatomic, getter=isForeground) BOOL foreground;
/// 对齐上游 UIMutableApplicationSceneSettings.deactivationReasons：
/// 上游 setBackgroundNotificationEnabled 的 hosting 路径直接点语法清零，
/// 必须声明属性才能编译出 setter 调用（SLSceneSetInteger 的 respondsToSelector
/// 对私有 setter 会返回 NO 而静默跳过，导致 deactivationReasons 清不掉）。
@property (nonatomic) NSUInteger deactivationReasons;
@property (nonatomic) NSInteger deviceOrientation;
@property (nonatomic) NSInteger interfaceOrientation;
@property (nonatomic) CGRect frame;
@property (nonatomic) NSInteger level;
@property (nonatomic, strong, nullable) id persistenceIdentifier;
@property (nonatomic) BOOL statusBarDisabled;
@property (nonatomic) UIEdgeInsets safeAreaInsetsPortrait;
@property (nonatomic) UIEdgeInsets safeAreaInsetsPortraitUpsideDown;
@property (nonatomic) UIEdgeInsets safeAreaInsetsLandscapeLeft;
@property (nonatomic) UIEdgeInsets safeAreaInsetsLandscapeRight;
@property (nonatomic) UIEdgeInsets peripheryInsets;
@property (nonatomic) NSInteger userInterfaceStyle;
@end

// iOS 18+ hosting controller 路径（上游 AppSceneViewController 在 18+ 走这条，
// legacy FBSceneManager createScene 只在 17 及以下使用）。
@interface SLSLSceneHostingControllerAdvancedConfiguration : NSObject
- (instancetype)initWithProcessIdentity:(id)identity;
@property (nonatomic, strong, nullable) id sceneSpecification;
@property (nonatomic, strong, nullable) NSOrderedSet<Class> *additionalExtensions;
@end

@interface SLSLSceneHostingController : NSObject
- (instancetype)initWithAdvancedConfiguration:(SLSLSceneHostingControllerAdvancedConfiguration *)config;
- (nullable UIViewController *)sceneViewController;
- (nullable UIView *)sceneView;
- (nullable id)_eventDeferringComponent;
- (void)invalidate;
@end

@interface SLSLSceneEventDeferringHostComponent : NSObject
@property (nonatomic) NSInteger grantBehavior;
@property (nonatomic) NSInteger selectionRequestBehavior;
- (void)setFirstResponderTrackingSelectionPath:(id)path;
@end

@interface SLSLApplicationSceneClientSettings : NSObject
@property (nonatomic) NSInteger interfaceOrientation;
@property (nonatomic) NSInteger statusBarStyle;
@end

@interface SLSLScenePresentationManager : NSObject
- (nullable id)createPresenterWithIdentifier:(NSString *)identifier;
@end

@interface SLSLScenePresenter : NSObject
- (void)modifyPresentationContext:(void (^)(id context))block;
- (void)activate;
- (void)deactivate;
- (void)invalidate;
- (nullable UIView *)presentationView;
@end

@interface SLSLScenePresentationContext : NSObject
@property (nonatomic) NSInteger appearanceStyle;
@end

NS_ASSUME_NONNULL_END

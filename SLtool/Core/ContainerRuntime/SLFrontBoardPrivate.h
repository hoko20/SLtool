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

@interface SLFBSSceneIdentity : NSObject
+ (instancetype)identityForIdentifier:(NSString *)identifier;
@end

@interface SLFBSSceneClientIdentity : NSObject
+ (instancetype)identityForProcessIdentity:(id)identity;
@end

@interface SLFBSMutableSceneDefinition : NSObject
+ (instancetype)definition;
@property (nonatomic, strong, nullable) id identity;
@property (nonatomic, strong, nullable) id clientIdentity;
@property (nonatomic, strong, nullable) id specification;
@end

@interface SLFBSMutableSceneParameters : NSObject
+ (instancetype)parametersForSpecification:(id)specification;
@property (nonatomic, strong, nullable) id settings;
@property (nonatomic, strong, nullable) id clientSettings;
@end

@interface SLFBScene : NSObject
- (nullable id)uiPresentationManager;
- (nullable id)settings;
- (void)configureParameters:(void (^)(id parameters))block;
- (void)updateSettingsWithBlock:(void (^)(id settings))block;
@end

@interface SLFBSceneManager : NSObject
+ (instancetype)sharedInstance;
- (nullable id)createSceneWithDefinition:(id)definition
                        initialParameters:(id)parameters;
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
@property (nonatomic) BOOL foreground;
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

@interface SLSLFBSMutableSceneParameters : NSObject
- (void)updateSettingsWithBlock:(void (^)(id settings))block;
- (void)updateClientSettingsWithBlock:(void (^)(id clientSettings))block;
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

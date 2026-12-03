#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 运行期解析 FrontBoard / RunningBoardServices / BoardServices 私有类。
Class _Nullable SLPrivateClass(NSString *name);

/// 通用的私有方法转发。只用于确定 ABI 的标量/对象参数。
id _Nullable SLSceneObject(id object, NSString *selectorName);
void SLSceneSetInteger(id object, NSString *selectorName, NSInteger value);
void SLSceneSetEdgeInsets(id object, NSString *selectorName, UIEdgeInsets value);

/// 对应 LiveContainer UIKitHooks.m 的 UIKitFixesInit，必须严格早于
/// beginExtensionRequest 安装（swizzle FBScene 的 _performUpdateWithoutActivation:）。
void SLUIKitFixesInit(void);

/// 对应上游 ResizeHandleView：右下角的缩放把手。
@interface SLResizeHandleView : UIView
@end

NS_ASSUME_NONNULL_END

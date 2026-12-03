#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 逐行对照 LiveContainer 的 VirtualWindowsHostView。
/// 所有虚拟窗口都作为它的子视图叠加；自身只把落在空白处的触摸透传给下面
/// 的 SwiftUI 根界面，落在子窗口上的触摸正常命中。
@interface SLVirtualWindowsHostView : UIView
@property (nonatomic) BOOL shouldForwardTapAction;
@end

NS_ASSUME_NONNULL_END

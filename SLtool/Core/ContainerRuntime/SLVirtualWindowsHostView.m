#import "SLVirtualWindowsHostView.h"

@implementation SLVirtualWindowsHostView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.backgroundColor = UIColor.clearColor;
        self.shouldForwardTapAction = YES;
    }
    return self;
}

/// 与上游完全一致：hitTest 命中的是 self 时返回 nil，让触摸继续往下传给
/// SwiftUI 界面；命中子窗口时正常返回子视图。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hitView = [super hitTest:point withEvent:event];
    if (hitView == self) {
        self.shouldForwardTapAction = NO;
        return nil;
    }
    self.shouldForwardTapAction = YES;
    return hitView;
}

@end

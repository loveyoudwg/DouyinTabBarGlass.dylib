Objective-C
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

__attribute__((constructor))
static void initWeChatTweak(void) {
    NSLog(@"[WeChatTweak] 插件已加载");
    // 在这里写你的 Hook 或初始化逻辑
}

// WCPopDiag.m — v1
// 微信分享弹窗闪退诊断库（只记录、不修复、不改任何原行为）
//
// 目标：抓到点分享闪退那一刻的现场 ——
//   1. 谁（哪个类/哪个插件）在 presentViewController 弹什么控制器
//   2. 弹窗的 popover 锚点（sourceView / barButtonItem）在弹出时是不是空的
//   3. 未捕获 NSException 的 name + reason 原文（.ips 崩溃日志里没有这一项）
//   4. 本次运行加载了哪些第三方 dylib
//
// 日志写在微信 Documents/WCPopDiag.log；微信界面右下角有一个小的「诊」
// 悬浮按钮（可拖动），点它用系统分享把日志发出去 —— 分享的锚点就是
// 按钮本身，不走会崩的那条无锚点 popover 路径。长按按钮清空日志。
//
// 构建：clang -target arm64-apple-ios15.0，链接 Foundation / UIKit。
// 纯运行时 swizzle，不依赖 Substrate / ElleKit，LCSign 注入可用。
// 注入位置：和跳转修复一样注入 ProtobufLite3 / ProtobufLite，
// 或直接注入微信主程序均可（本库只在主 App 进程装 UI 和弹窗钩子，
// 扩展进程只写一行加载记录）。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <unistd.h>
#import <fcntl.h>

// ---------------------------------------------------------------------------
// 日志（同步落盘，异常处理函数里也能写）
// ---------------------------------------------------------------------------
static NSString *WPDLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        path = [docs stringByAppendingPathComponent:@"WCPopDiag.log"];
    });
    return path;
}

static void WPDLog(NSString *line) {
    NSString *entry = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], line];
    const char *utf8 = [entry UTF8String];
    int fd = open([WPDLogPath() fileSystemRepresentation], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) { write(fd, utf8, strlen(utf8)); close(fd); }
    NSLog(@"[WCPopDiag] %@", line);
}

// ---------------------------------------------------------------------------
// 未捕获异常：记 name + reason + 调用栈，然后交给之前的处理函数
// ---------------------------------------------------------------------------
static NSUncaughtExceptionHandler *gPrevHandler = NULL;

static void WPDExceptionHandler(NSException *exception) {
    WPDLog([NSString stringWithFormat:@"EXCEPTION name=%@ reason=%@", exception.name, exception.reason]);
    WPDLog([NSString stringWithFormat:@"EXCEPTION stack=%@", [exception.callStackSymbols componentsJoinedByString:@" | "]]);
    if (gPrevHandler) gPrevHandler(exception);
}

// ---------------------------------------------------------------------------
// Hook：presentViewController —— 抓弹出者和 popover 锚点
// ---------------------------------------------------------------------------
static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void)) = NULL;

static void hook_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    @try {
        NSMutableString *info = [NSMutableString stringWithFormat:@"PRESENT presenter=%@ presented=%@",
                                 NSStringFromClass([self class]), NSStringFromClass([vc class])];
        UIPopoverPresentationController *pop = vc.popoverPresentationController;
        if (pop) {
            [info appendFormat:@" popover sourceView=%@ sourceRect=%@ barButtonItem=%@ delegate=%@",
             pop.sourceView ? NSStringFromClass([pop.sourceView class]) : @"nil",
             NSStringFromCGRect(pop.sourceRect),
             pop.barButtonItem ? @"set" : @"nil",
             pop.delegate ? NSStringFromClass([(id)pop.delegate class]) : @"nil"];
        }
        if ([vc isKindOfClass:[UIActivityViewController class]] ||
            [vc isKindOfClass:[UIAlertController class]]) {
            [info appendFormat:@" kind=%@", [vc isKindOfClass:[UIActivityViewController class]] ? @"ActivityShare" : @"Alert"];
        }
        WPDLog(info);
        WPDLog([NSString stringWithFormat:@"PRESENT stack=%@",
                [[NSThread callStackSymbols] componentsJoinedByString:@" | "]]);
    } @catch (__unused id e) {}
    orig_present(self, _cmd, vc, animated, completion);
}

// ---------------------------------------------------------------------------
// Hook：UIPopoverPresentationController presentationTransitionWillBegin
// （.ips 里抛异常的方法；在它执行前把现场再记一份）
// ---------------------------------------------------------------------------
static void (*orig_popTransition)(id, SEL) = NULL;

static void hook_popTransition(id self, SEL _cmd) {
    @try {
        UIPopoverPresentationController *pop = (UIPopoverPresentationController *)self;
        WPDLog([NSString stringWithFormat:@"POPOVER-WILL-BEGIN sourceView=%@ sourceRect=%@ barButtonItem=%@ presented=%@",
                pop.sourceView ? NSStringFromClass([pop.sourceView class]) : @"nil",
                NSStringFromCGRect(pop.sourceRect),
                pop.barButtonItem ? @"set" : @"nil",
                NSStringFromClass([pop.presentedViewController class])]);
    } @catch (__unused id e) {}
    orig_popTransition(self, _cmd);
}

static void WPDSwizzle(Class cls, SEL sel, IMP replacement, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { WPDLog([NSString stringWithFormat:@"method not found %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel)]); return; }
    *origOut = method_getImplementation(m);
    class_addMethod(cls, sel, replacement, method_getTypeEncoding(m));
    method_setImplementation(class_getInstanceMethod(cls, sel), replacement);
}

// ---------------------------------------------------------------------------
// 悬浮「诊」按钮：点 = 分享日志，长按 = 清空日志
// ---------------------------------------------------------------------------
static UIButton *gDiagButton = nil;

static void WPDShareLog(void) {
    NSString *path = WPDLogPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) { WPDLog(@"share tapped but no log file"); return; }
    UIViewController *top = nil;
    UIWindow *key = nil;
    for (UIWindow *w in [UIApplication sharedApplication].windows) if (w.isKeyWindow) { key = w; break; }
    top = key.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top) return;
    UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    // 锚点 = 悬浮按钮本身，避开无锚点 popover 崩溃路径
    avc.popoverPresentationController.sourceView = gDiagButton;
    avc.popoverPresentationController.sourceRect = gDiagButton.bounds;
    [top presentViewController:avc animated:YES completion:nil];
}

@interface WPDButtonTarget : NSObject
@end
@implementation WPDButtonTarget
- (void)onTap { WPDShareLog(); }
- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        [[NSFileManager defaultManager] removeItemAtPath:WPDLogPath() error:NULL];
        WPDLog(@"log cleared by long press");
    }
}
- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *v = g.view;
    CGPoint t = [g translationInView:v.superview];
    v.center = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    [g setTranslation:CGPointMake(0, 0) inView:v.superview];
}
@end

static void WPDInstallButton(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *key = nil;
        for (UIWindow *w in [UIApplication sharedApplication].windows) if (w.isKeyWindow) { key = w; break; }
        if (!key) { dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ WPDInstallButton(); }); return; }
        if (gDiagButton) return;
        static WPDButtonTarget *target = nil;
        target = [WPDButtonTarget new];
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(key.bounds.size.width - 56, key.bounds.size.height - 180, 44, 44);
        b.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.75];
        b.layer.cornerRadius = 22;
        [b setTitle:@"诊" forState:UIControlStateNormal];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        [b addTarget:target action:@selector(onTap) forControlEvents:UIControlEventTouchUpInside];
        [b addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:target action:@selector(onLongPress:)]];
        [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:target action:@selector(onPan:)]];
        [key addSubview:b];
        gDiagButton = b;
        WPDLog(@"diag button installed");
    });
}

// ---------------------------------------------------------------------------
// 入口
// ---------------------------------------------------------------------------
__attribute__((constructor))
static void WCPopDiagInit(void) {
    @autoreleasepool {
        NSString *proc = [[NSProcessInfo processInfo] processName];
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        // 本次加载的第三方 dylib 清单
        NSMutableArray *third = [NSMutableArray array];
        uint32_t count = _dyld_image_count();
        for (uint32_t i = 0; i < count; i++) {
            const char *n = _dyld_get_image_name(i);
            if (n && strstr(n, "/WeChat.app/")) {
                NSString *s = [NSString stringWithUTF8String:n];
                if ([s containsString:@".dylib"]) [third addObject:[s lastPathComponent]];
            }
        }
        WPDLog([NSString stringWithFormat:@"LOADED proc=%@ bundle=%@ thirdDylibs=%@", proc, bid, third]);

        gPrevHandler = NSGetUncaughtExceptionHandler();
        NSSetUncaughtExceptionHandler(WPDExceptionHandler);

        // UI 相关钩子只装主 App 进程（进程名 WeChat），扩展进程到此为止
        if (![proc isEqualToString:@"WeChat"]) return;

        WPDSwizzle([UIViewController class],
                   @selector(presentViewController:animated:completion:),
                   (IMP)hook_present, (IMP *)&orig_present);
        WPDSwizzle([UIPopoverPresentationController class],
                   NSSelectorFromString(@"presentationTransitionWillBegin"),
                   (IMP)hook_popTransition, (IMP *)&orig_popTransition);
        WPDLog(@"hooks installed (present + popover)");

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *n) { WPDInstallButton(); }];
    }
}

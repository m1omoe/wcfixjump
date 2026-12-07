// WCFixJump.m — v1
// 微信自签「分享跳转」修复库（只做这一件事，不带任何其他功能）
//
// 病根：微信用自己的证书重签后，Bundle ID / App Group 全变了。
// 微信主程序、分享扩展、通知扩展之间靠写死的原应用组
// （group.com.tencent.xin 等）对应的共享容器传数据（分享内容、
// 消息详情头像缓存等）。重签后的描述文件里没有原应用组，
// containerURLForSecurityApplicationGroupIdentifier: 对原组返回 nil，
// 共享容器拿不到，于是：从相册/文件分享到微信跳不过去或跳了没内容、
// 无后台时消息详情头像不显示。WCRefine 设置里那个开关管的是主进程，
// 扩展进程加载不到主插件，所以说明里要求另把一份修复注入
// ProtobufLite3 / ProtobufLite —— 因为这个 framework 主程序和
// 各个扩展都链接，注入它等于每个微信进程都会加载本库。
//
// 本库的做法（全部是「原调用失败才介入」，签名正常时零影响）：
//   1. 启动时读本进程真实签名权益里的 application-groups
//      （SecTask 私有符号 dlsym 读取，失败则解析 embedded.mobileprovision），
//      这就是重签后实际可用的应用组列表；另支持 Info.plist 里
//      WCFixJumpGroup 键手动指定（多开时可用来和 WCRefine 里选的组对齐）。
//   2. Hook -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
//      原组返回 nil 时，依次用实际应用组重试，返回第一个成功的容器。
//   3. Hook NSUserDefaults 的 suite 初始化：suite 名是原应用组、
//      且不在实际组列表里时，换成实际主应用组。
//
// 构建：clang -target arm64-apple-ios15.0，只链接 Foundation。
// 纯 ObjC 运行时 swizzle，不依赖 Substrate / ElleKit，LCSign 注入可用。

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSArray<NSString *> *gActualGroups = nil;   // 本进程权益里的真实应用组
static NSString *gPrimaryGroup = nil;              // 实际主应用组（重映射目标）

// ---------------------------------------------------------------------------
// 实际应用组读取
// ---------------------------------------------------------------------------
typedef void *(*SecTaskCreateFn)(CFAllocatorRef);
typedef CFTypeRef (*SecTaskCopyFn)(void *, CFStringRef, CFErrorRef *);

static NSArray<NSString *> *WCFJGroupsFromSecTask(void) {
    SecTaskCreateFn create = (SecTaskCreateFn)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    SecTaskCopyFn copy = (SecTaskCopyFn)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    if (!create || !copy) return nil;
    void *task = create(NULL);
    if (!task) return nil;
    CFTypeRef value = copy(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (!value) return nil;
    NSArray<NSString *> *result = nil;
    if (CFGetTypeID(value) == CFArrayGetTypeID()) {
        result = [(__bridge NSArray *)value copy];
    }
    CFRelease(value);
    return result;
}

static NSArray<NSString *> *WCFJGroupsFromProvision(void) {
    // embedded.mobileprovision 在 .app 根目录；扩展里 mainBundle 是 .appex，
    // 沿路径上溯到 .app 再找。
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *appPath = bundlePath;
    while (appPath.length > 1 && ![appPath.pathExtension isEqualToString:@"app"]) {
        appPath = [appPath stringByDeletingLastPathComponent];
    }
    NSString *provPath = [appPath stringByAppendingPathComponent:@"embedded.mobileprovision"];
    NSData *data = [NSData dataWithContentsOfFile:provPath];
    if (!data) return nil;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSASCIIStringEncoding];
    NSRange start = [text rangeOfString:@"<?xml"];
    NSRange end = [text rangeOfString:@"</plist>"];
    if (start.location == NSNotFound || end.location == NSNotFound) return nil;
    NSString *xml = [text substringWithRange:NSMakeRange(start.location, end.location + end.length - start.location)];
    id plist = [NSPropertyListSerialization propertyListWithData:[xml dataUsingEncoding:NSUTF8StringEncoding]
                                                           options:0 format:NULL error:NULL];
    if (![plist isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *ent = plist[@"Entitlements"];
    NSArray *groups = ent[@"com.apple.security.application-groups"];
    return [groups isKindOfClass:[NSArray class]] ? groups : nil;
}

static void WCFJLoadActualGroups(void) {
    // Info.plist 手动指定优先（多开对齐 WCRefine 所选组时用）
    NSString *manual = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"WCFixJumpGroup"];
    NSArray<NSString *> *groups = WCFJGroupsFromSecTask();
    if (!groups.count) groups = WCFJGroupsFromProvision();
    if ([manual isKindOfClass:[NSString class]] && manual.length) {
        NSMutableArray *reordered = [NSMutableArray arrayWithObject:manual];
        for (NSString *g in groups) if (![g isEqualToString:manual]) [reordered addObject:g];
        groups = reordered;
    }
    gActualGroups = [groups copy];
    gPrimaryGroup = gActualGroups.firstObject;
    NSLog(@"[WCFixJump] process=%@ actualGroups=%@ primary=%@",
          [[NSProcessInfo processInfo] processName], gActualGroups, gPrimaryGroup);
}

// ---------------------------------------------------------------------------
// Hook 1：共享容器
// ---------------------------------------------------------------------------
static NSURL *(*orig_containerURL)(id, SEL, NSString *) = NULL;

static NSURL *hook_containerURL(id self, SEL _cmd, NSString *groupIdentifier) {
    NSURL *url = orig_containerURL(self, _cmd, groupIdentifier);
    if (url || !groupIdentifier) return url;
    // 原组在本进程权益里不存在（重签后必然如此）才介入
    for (NSString *candidate in gActualGroups) {
        NSURL *fixed = orig_containerURL(self, _cmd, candidate);
        if (fixed) {
            NSLog(@"[WCFixJump] container remap %@ -> %@ (%@)", groupIdentifier, candidate, fixed.path);
            return fixed;
        }
    }
    NSLog(@"[WCFixJump] container remap FAILED for %@", groupIdentifier);
    return nil;
}

// ---------------------------------------------------------------------------
// Hook 2：NSUserDefaults suite（suite 名常直接用应用组）
// ---------------------------------------------------------------------------
static id (*orig_initWithSuiteName)(id, SEL, NSString *) = NULL;

static NSString *WCFJMapSuiteName(NSString *suiteName) {
    if (!suiteName || !gPrimaryGroup) return suiteName;
    if (![suiteName hasPrefix:@"group."]) return suiteName;
    if ([gActualGroups containsObject:suiteName]) return suiteName;
    NSLog(@"[WCFixJump] suite remap %@ -> %@", suiteName, gPrimaryGroup);
    return gPrimaryGroup;
}

static id hook_initWithSuiteName(id self, SEL _cmd, NSString *suiteName) {
    return orig_initWithSuiteName(self, _cmd, WCFJMapSuiteName(suiteName));
}

// ---------------------------------------------------------------------------
// 安装
// ---------------------------------------------------------------------------
static void WCFJSwizzle(Class cls, SEL sel, IMP replacement, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { NSLog(@"[WCFixJump] method not found: %@ %@", NSStringFromClass(cls), NSStringFromSelector(sel)); return; }
    *origOut = method_getImplementation(m);
    // 先往本类加同名方法再换，避免换到继承来的 IMP 污染父类（本类自有方法时 add 失败、无妨）
    class_addMethod(cls, sel, replacement, method_getTypeEncoding(m));
    Method m2 = class_getInstanceMethod(cls, sel);
    method_setImplementation(m2, replacement);
}

__attribute__((constructor))
static void WCFixJumpInit(void) {
    @autoreleasepool {
        WCFJLoadActualGroups();
        if (!gActualGroups.count) {
            NSLog(@"[WCFixJump] no application-groups found in entitlements, hooks not installed");
            return;
        }
        WCFJSwizzle([NSFileManager class],
                    @selector(containerURLForSecurityApplicationGroupIdentifier:),
                    (IMP)hook_containerURL, (IMP *)&orig_containerURL);
        WCFJSwizzle([NSUserDefaults class],
                    @selector(initWithSuiteName:),
                    (IMP)hook_initWithSuiteName, (IMP *)&orig_initWithSuiteName);
        NSLog(@"[WCFixJump] hooks installed (container + suite)");
    }
}

//
//  VidoraBypassProbe.mm — 探针版
//
//  ═══════════════════════════════════════════════════════════════
//  目的：判定 SwiftData 是否真的调用我们 hook 的那个 ObjC 方法
//  ═══════════════════════════════════════════════════════════════
//
//  背景：之前十几版都在改 GroupContainer.identifier / CloudKitDatabase，
//        但都失败。有可能是 SwiftData 内部根本不走 ObjC 的
//        -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]，
//        那么所有 hook 从头到尾都是空转。
//
//  探针：hook 一旦被调用，立刻崩在固定地址 0xAABB0001。
//        读 ips 就能知道有没有被调用。
//
//  ips 判定：
//    0xAABB0001        → hook 被调用了（SwiftData 走这条路）
//    0x10003AAAC 附近   → hook 没被调用（SwiftData 走了别的路径）
//
//  同时本次所有诊断都延后到「第一次 hook 被调用时」，
//  避免在 +load 阶段误判沙盒（那时容器还没建好）。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// ---------------------------------------------------------------------------
// 崩溃地址回传
// ---------------------------------------------------------------------------
static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

// ---------------------------------------------------------------------------
// 钩子：containerURLForSecurityApplicationGroupIdentifier:
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    // 被调用即崩，回传标记
    VBCrash(0xAABB0001ULL);

    // 以下不会执行，仅为保持签名完整
    NSFileManager *fm = [NSFileManager defaultManager];
    return [[fm URLsForDirectory:NSDocumentDirectory
                       inDomains:NSUserDomainMask] lastObject];
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) { return 0; }
int vb_version(void) { return 0x030000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        Class fm = objc_getClass("NSFileManager");
        if (!fm) return;
        SEL sel = sel_registerName("containerURLForSecurityApplicationGroupIdentifier:");
        Method m = class_getInstanceMethod(fm, sel);
        if (!m) return;
        method_setImplementation(m, (IMP)VBAppGroupURL);
    }
}

@end

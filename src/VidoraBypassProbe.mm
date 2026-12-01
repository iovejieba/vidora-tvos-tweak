//
//  VidoraBypassProbe.mm — 探针 v3
//
//  ═══════════════════════════════════════════════════════════════
//  已确认的事实（ips 实测）
//  ═══════════════════════════════════════════════════════════════
//    v1: 0xAABB0001 → SwiftData 确实调用 ObjC 的
//                     -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
//                     调用链：VBAppGroupURL ← 0x10047BE8 ← 0x10003A120 (c1)
//    v2: 0xAABB0004 → Documents 目录存在，但写文件失败
//
//  ═══════════════════════════════════════════════════════════════
//  v3 要判定：写失败是「时机问题」还是「真不可写」
//  ═══════════════════════════════════════════════════════════════
//
//  在 +load（dyld 初始化阶段）测试，沙盒可能还没挂载。
//  这次改成：**不在 +load 测试**，只做 hook；
//  在 hook 被 SwiftData 调用时（App 已跑到 main 之后）再测。
//
//  编码：
//    0xAABB0001  hook 被调用（时机标记）
//    0xAABB0004  Documents 写失败
//    0xAABB0006  Documents 可写但 store 文件建不出来
//    0xAABB0007  Application Support 建不出来
//    其它/App 崩  全部通过
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) VBCrash(0xAABB0002ULL);

    // 写入测试（此时 App 已跑到 main，沙盒应已就绪）
    NSString *probe = [docs.path stringByAppendingPathComponent:@"vbprobe.txt"];
    NSError *err = nil;
    BOOL ok = [@"x" writeToFile:probe atomically:YES
                       encoding:NSUTF8StringEncoding error:&err];
    if (!ok) {
        // 换个方式再试：直接用 NSData 写
        BOOL ok2 = [[NSData dataWithBytes:"x" length:1] writeToFile:probe atomically:YES];
        if (!ok2) VBCrash(0xAABB0004ULL);
    }
    [fm removeItemAtPath:probe error:NULL];

    // SwiftData 会拼 Library/Application Support
    NSURL *support = [docs URLByAppendingPathComponent:@"Library/Application Support"
                                           isDirectory:YES];
    if (![fm createDirectoryAtURL:support withIntermediateDirectories:YES
                       attributes:nil error:&err]) {
        VBCrash(0xAABB0007ULL);
    }

    // 试着在 support 下建一个 .store
    NSString *store = [support.path stringByAppendingPathComponent:@"vbprobe.store"];
    if (![fm createFileAtPath:store contents:[NSData data] attributes:nil]) {
        VBCrash(0xAABB0006ULL);
    }
    [fm removeItemAtPath:store error:NULL];

    return docs;
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) { return 0; }
int vb_version(void) { return 0x030002; }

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

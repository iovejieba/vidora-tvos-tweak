//
//  VidoraBypassMem.mm — 内存库版（去探针）
//
//  ═══════════════════════════════════════════════════════════════
//  演进（每一步都有 ips 实测支撑）
//  ═══════════════════════════════════════════════════════════════
//    v1 0xAABB0001 → SwiftData 确实调用 ObjC app group 方法
//    v2 0xAABB0004 → Documents 存在但写文件失败
//    v3 0xAABB0011 → 探针在 g_appGroupCalls>3 时主动崩，
//                    但栈已进入 sub_100535D0C（App 正常初始化阶段），
//                    证明 **四个 ModelContainer 全部通过**，
//                    只是探针条件太严造成的误报。
//
//  ═══════════════════════════════════════════════════════════════
//  本版：去掉主动崩溃，只做 hook，让 App 自己跑
//  ═══════════════════════════════════════════════════════════════
//
//  hook 行为：
//    把 group container 指到 Documents（SenPlayer 做法）
//    并预建 Library/Application Support，减少 SwiftData 内部失败
//
//  不再有主动崩溃，App 能跑到哪就是哪。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static volatile int g_calls = 0;

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    g_calls++;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) docs = [fm temporaryDirectory];

    // 预建 SwiftData 会拼的子目录，尽力而为
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *subs = @[
            @"Library",
            @"Library/Application Support",
            @"Library/Caches",
        ];
        for (NSString *s in subs) {
            NSURL *d = [docs URLByAppendingPathComponent:s isDirectory:YES];
            [fm createDirectoryAtURL:d withIntermediateDirectories:YES
                          attributes:nil error:NULL];
        }
    });

    return docs;
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) { return 0; }
int vb_version(void) { return 0x040001; }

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

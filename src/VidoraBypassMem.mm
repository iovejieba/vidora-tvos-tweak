//
//  VidoraBypassMem.mm — 内存库 + 诊断
//
//  ═══════════════════════════════════════════════════════════════
//  已确认的事实（ips 实测，勿再猜）
//  ═══════════════════════════════════════════════════════════════
//    v1  0xAABB0001 → SwiftData **确实**调用 ObjC 的
//         -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
//         调用链 VBAppGroupURL ← 0x10047BE8 ← 0x10003A120(c1)
//    v2  0xAABB0004 → Documents 拿到、目录存在，但**写文件失败**
//
//  所以：问题不在 GroupContainer / CloudKit，而在磁盘写入。
//
//  ═══════════════════════════════════════════════════════════════
//  本版策略：全容器切纯内存库 + 探针
//  ═══════════════════════════════════════════════════════════════
//
//  二进制侧（不改 dylib 也能测）：
//    c1 主/回退、c2 主/回退 的 isStoredInMemoryOnly: 0 → 1
//    c3 的 a1（来自 0x3B6A0 MOV W0,#0）→ MOV W0,#1
//    c4 本来就是 1
//
//  dylib 侧只做探针：
//    0xAABB0010  内存库路径走到了 hook（说明 SwiftData 仍解析 group）
//    0xAABB0011  hook 返回 Documents 后，SwiftData 又要求写盘（不该发生）
//
//  如果 c1 成功启动，App.main 会继续 → 主界面
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

// 只统计调用次数，不写盘、不阻塞
static volatile int g_appGroupCalls = 0;

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    g_appGroupCalls++;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];

    // 纯内存库下，SwiftData 理论上不该走到这里要写盘。
    // 如果走到这里，说明内存开关没完全生效 —— 用地址标记出来。
    if (g_appGroupCalls > 3) {
        VBCrash(0xAABB0011ULL);
    }

    return docs;
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) { return 0; }
int vb_version(void) { return 0x040000; }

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

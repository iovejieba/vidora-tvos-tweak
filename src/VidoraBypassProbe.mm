//
//  VidoraBypassProbe.mm — 探针 v2
//
//  v1 实验结论：SwiftData **确实**调用
//      -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
//    （ips 显示 0xAABB0001，栈里有 VBAppGroupURL ← sub_100047AF4 ← c1）
//
//  所以 ObjC hook 有效，之前的方向没错。
//
//  现在要查：hook 返回 Documents 之后，SwiftData 为什么还是建不起来。
//
//  探针策略（结果全部通过崩溃地址回传）：
//
//    0xAABB0001  hook 被调用
//    0xAABB0002  返回的 URL 是 nil
//    0xAABB0003  Documents 不存在 / 不是目录
//    0xAABB0004  Documents 不可写
//    0xAABB0005  Library/Application Support 建不出来
//    0xAABB00FF  以上全部正常（继续往下跑，让 App 自己崩）
//
//  这样一次侧载就能定位到具体环节。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void VBCrash(uint64_t code) {
    volatile uint64_t *p = (volatile uint64_t *)code;
    *p = 1;
}

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];

    // 依次判定
    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) VBCrash(0xAABB0002ULL);

    BOOL isDir = NO;
    if (![fm fileExistsAtPath:docs.path isDirectory:&isDir] || !isDir) {
        VBCrash(0xAABB0003ULL);
    }

    NSString *probe = [docs.path stringByAppendingPathComponent:@".vbprobe"];
    BOOL canWrite = [@"x" writeToFile:probe atomically:YES
                            encoding:NSUTF8StringEncoding error:NULL];
    if (canWrite) [fm removeItemAtPath:probe error:NULL];
    if (!canWrite) VBCrash(0xAABB0004ULL);

    // SwiftData 会在容器下拼 "Library/Application Support"
    NSURL *support = [docs URLByAppendingPathComponent:@"Library/Application Support"
                                           isDirectory:YES];
    NSError *err = nil;
    if (![fm createDirectoryAtURL:support withIntermediateDirectories:YES
                       attributes:nil error:&err]) {
        VBCrash(0xAABB0005ULL);
    }

    // 全部通过 → 返回 Documents，让 App 继续
    return docs;
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) { return 0; }
int vb_version(void) { return 0x030001; }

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

//
//  VidoraBypassMem.mm — 五层（E 层保证目录每次都可用）
//
//  ═══════════════════════════════════════════════════════════════════════
//  IDA 反编译还原出的真实调用链
//  ═══════════════════════════════════════════════════════════════════════
//
//  c1 (sub_100039EF0) @ 0x10003A11C
//    └─ sub_100047AF4()
//         obj = "group.date.wwmm.vidora"
//         url = [[NSFileManager defaultManager]
//                  containerURLForSecurityApplicationGroupIdentifier:obj]
//         if (url) {
//             url2 = [url URLByAppendingPathComponent:"Library/Application Support"]
//             ok = [fm createDirectoryAtURL:url2
//                      withIntermediateDirectories:YES attributes:nil error:&err]
//             if (!ok) swift_willThrow();      // ← c1 的 ModelContainer 死在这
//         }
//
//  ⇒ 只要 "Library/Application Support" 建不出来，c1 就 throw，
//    上层 catch 后 fatalError("Could not create ModelContainer: ...")
//
//  ═══════════════════════════════════════════════════════════════════════
//  之前的错误
//  ═══════════════════════════════════════════════════════════════════════
//    E 层预建目录用了 dispatch_once —— 只跑一次。
//    如果第一次执行时文件系统还没就绪，后续永远不会重试。
//
//  ═══════════════════════════════════════════════════════════════════════
//  本版修复
//  ═══════════════════════════════════════════════════════════════════════
//    E 层每次被调用都确保目录存在（去掉 dispatch_once）。
//    目录已存在时 createDirectory 是幂等的，开销极小。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

// ===========================================================================
// 钩子工具
// ===========================================================================

static BOOL VBHookInst(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (method_getImplementation(m) == newImp) return YES;
    method_setImplementation(m, newImp);
    return YES;
}

static BOOL VBHookClass(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    if (method_getImplementation(m) == newImp) return YES;
    method_setImplementation(m, newImp);
    return YES;
}

// ===========================================================================
// B/C/D 层
// ===========================================================================

static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

// ===========================================================================
// E 层：App Group -> Documents（每次调用都保证目录可用）
// ===========================================================================

static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSURL *docs = [[fm URLsForDirectory:NSDocumentDirectory
                             inDomains:NSUserDomainMask] lastObject];
    if (!docs) docs = [fm temporaryDirectory];
    if (!docs) return nil;

    // 每次都检查（不进 dispatch_once）
    NSArray<NSString *> *subs = @[
        @"Library",
        @"Library/Application Support",
        @"Library/Application Support/default.store",
        @"Library/Caches",
    ];
    for (NSString *s in subs) {
        if ([s hasSuffix:@".store"]) continue;   // 只建目录，不建文件
        NSURL *d = [docs URLByAppendingPathComponent:s isDirectory:YES];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:d.path isDirectory:&isDir] || !isDir) {
            [fm createDirectoryAtURL:d withIntermediateDirectories:YES
                          attributes:nil error:NULL];
        }
    }
    return docs;
}

// ===========================================================================
// E2 层：initWithSuiteName:（+1 引用契约）
// ===========================================================================

typedef id (*VBInitSuiteFn)(id, SEL, NSString *);
static VBInitSuiteFn g_origInitSuite = NULL;

static id VBInitWithSuiteName(id self, SEL _cmd, NSString *suite) {
    if ([suite isKindOfClass:[NSString class]] && [suite hasPrefix:@"group."]) {
        NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
        return (__bridge id)CFRetain((__bridge CFTypeRef)u);
    }
    if (g_origInitSuite) return g_origInitSuite(self, _cmd, suite);
    return nil;
}

// ===========================================================================
// 安装
// ===========================================================================

static void VBInstallAll(void) {
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookClass(ck, "defaultContainer", (IMP)VBNilCK0);
        VBHookClass(ck, "containerWithIdentifier:", (IMP)VBNilCK1);
    }

    Class pf = objc_getClass("PFCloudKitContainerProvider");
    if (pf) {
        VBHookInst(pf, "containerWithIdentifier:options:", (IMP)VBNilPF2);
    }

    Class fm = objc_getClass("NSFileManager");
    if (fm) {
        VBHookInst(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                   (IMP)VBAppGroupURL);
    }

    Class ud = objc_getClass("NSUserDefaults");
    if (ud) {
        SEL sel = sel_registerName("initWithSuiteName:");
        Method m = class_getInstanceMethod(ud, sel);
        if (m) {
            g_origInitSuite = (VBInitSuiteFn)method_getImplementation(m);
            method_setImplementation(m, (IMP)VBInitWithSuiteName);
        }
    }
}

@interface VidoraBypassLoader : NSObject
@end

int vb_install(void) {
    @autoreleasepool { VBInstallAll(); }
    return 0;
}
int vb_version(void) { return 0x080000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        // 先建一次，尽早让目录就绪
        VBInstallAll();
        (void)VBAppGroupURL(nil, nil, @"group.date.wwmm.vidora");
    }
}

@end

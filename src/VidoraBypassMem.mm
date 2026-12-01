//
//  VidoraBypassMem.mm — 路径兜底重定向版
//
//  ═══════════════════════════════════════════════════════════════════════
//  思路（来自用户）
//  ═══════════════════════════════════════════════════════════════════════
//    自签沙盒里只有 NSCachesDirectory / NSTemporaryDirectory 可用，
//    因为它们有**系统级兜底路径**（不依赖 Data Container）。
//    Documents / Library / Home / AppSupport 都挂在 $HOME 下，容器未挂载 ⇒ 不存在、建不出。
//
//    ⇒ 那就 hook 路径查询函数，让所有「不可用目录」都返回 Caches 下的子目录。
//      这样 App 里任何 NSString/NSURL 路径拿到都是可写位置。
//
//  ═══════════════════════════════════════════════════════════════════════
//  实现
//  ═══════════════════════════════════════════════════════════════════════
//    hook 1  +[NSSearchPathForDirectoriesInDomains:inDomains:expandTilde:]
//            → 只保留 NSDocumentDirectory / NSLibraryDirectory /
//              NSApplicationSupportDirectory 的请求，其余原样
//            → 返回值改为 Caches/<对应子目录>
//
//    hook 2  -[NSFileManager URLsForDirectory:inDomains:]
//            → 同上，返回 Caches/<子目录> 的 URL
//
//    子目录映射：
//         NSDocumentDirectory           → Caches/Documents
//         NSLibraryDirectory            → Caches/Library
//         NSApplicationSupportDirectory → Caches/Library/Application Support
//
//    E 层（app group）仍然返回 Caches。
//
//  ═══════════════════════════════════════════════════════════════════════
//  安全性
//  ═══════════════════════════════════════════════════════════════════════
//    · 只改「不可用目录」的返回值，Caches/tmp 原样
//    · 子目录在 hook 里按需创建（幂等）
//    · 如果某个目录本来就可用，这个 hook 也只是给它换了个可写位置，
//      不会让原本能跑的东西挂掉
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static BOOL VBHookInst(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, newImp);
    return YES;
}
static BOOL VBHookClass(Class cls, const char *selName, IMP newImp) {
    if (!cls || !selName || !newImp) return NO;
    SEL sel = sel_registerName(selName);
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    method_setImplementation(m, newImp);
    return YES;
}

// ---------------------------------------------------------------------------
// 兜底根目录：Caches（可写且相对持久）
// ---------------------------------------------------------------------------
static NSURL *VBBaseDir(void) {
    static NSURL *cached = nil;
    if (cached) return cached;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *c = [[fm URLsForDirectory:NSCachesDirectory
                          inDomains:NSUserDomainMask] lastObject];
    if (!c) c = [fm temporaryDirectory];
    cached = c;
    return cached;
}

// 目录名映射
static NSString *VBSubdirFor(NSSearchPathDirectory d) {
    switch (d) {
        case NSDocumentDirectory:           return @"Documents";
        case NSLibraryDirectory:            return @"Library";
        case NSApplicationSupportDirectory: return @"Library/Application Support";
        default:                            return nil;
    }
}

// 确保目录存在，返回 URL
static NSURL *VBEnsureSubdir(NSString *sub) {
    if (sub.length == 0) return VBBaseDir();
    NSURL *base = VBBaseDir();
    if (!base) return nil;
    NSURL *u = [base URLByAppendingPathComponent:sub isDirectory:YES];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:u.path isDirectory:&isDir] || !isDir) {
        [fm createDirectoryAtURL:u withIntermediateDirectories:YES
                      attributes:nil error:NULL];
    }
    return u;
}

// ---------------------------------------------------------------------------
// hook 1: +[NSSearchPathForDirectoriesInDomains:inDomains:expandTilde:]
// ---------------------------------------------------------------------------
typedef NSArray *(*VBSearchPathFn)(id, SEL, NSSearchPathDirectory,
                                   NSSearchPathDomainMask, BOOL);
static VBSearchPathFn g_origSearchPath = NULL;

static NSArray *VBSearchPath(id self, SEL _cmd, NSSearchPathDirectory dir,
                             NSSearchPathDomainMask mask, BOOL expand) {
    NSString *sub = VBSubdirFor(dir);
    if (sub) {
        NSURL *u = VBEnsureSubdir(sub);
        if (u) return @[u.path];
    }
    if (g_origSearchPath) return g_origSearchPath(self, _cmd, dir, mask, expand);
    return @[];
}

// ---------------------------------------------------------------------------
// hook 2: -[NSFileManager URLsForDirectory:inDomains:]
// ---------------------------------------------------------------------------
typedef NSArray *(*VBURLsForDirFn)(id, SEL, NSSearchPathDirectory,
                                   NSSearchPathDomainMask);
static VBURLsForDirFn g_origURLsForDir = NULL;

static NSArray *VBURLsForDir(id self, SEL _cmd, NSSearchPathDirectory dir,
                             NSSearchPathDomainMask mask) {
    NSString *sub = VBSubdirFor(dir);
    if (sub) {
        NSURL *u = VBEnsureSubdir(sub);
        if (u) return @[u];
    }
    if (g_origURLsForDir) return g_origURLsForDir(self, _cmd, dir, mask);
    return @[];
}

// ---------------------------------------------------------------------------
// B/C/D 层
// ---------------------------------------------------------------------------
static id VBNilCK0(id self, SEL _cmd) { return nil; }
static id VBNilCK1(id self, SEL _cmd, id a) { return nil; }
static id VBNilPF2(id self, SEL _cmd, id a, id b) { return nil; }

// ---------------------------------------------------------------------------
// E 层：app group → Caches
// ---------------------------------------------------------------------------
static id VBAppGroupURL(id self, SEL _cmd, NSString *groupID) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        VBEnsureSubdir(@"Library");
        VBEnsureSubdir(@"Library/Application Support");
    });
    return VBBaseDir();
}

// ---------------------------------------------------------------------------
// E2 层
// ---------------------------------------------------------------------------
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

// ---------------------------------------------------------------------------
// 安装
// ---------------------------------------------------------------------------
static void VBInstallAll(void) {
    Class ck = objc_getClass("CKContainer");
    if (ck) {
        VBHookClass(ck, "defaultContainer", (IMP)VBNilCK0);
        VBHookClass(ck, "containerWithIdentifier:", (IMP)VBNilCK1);
    }

    Class pf = objc_getClass("PFCloudKitContainerProvider");
    if (pf) VBHookInst(pf, "containerWithIdentifier:options:", (IMP)VBNilPF2);

    // 路径兜底
    {
        Class np = objc_getClass("NSFileManager");
        SEL s2 = sel_registerName("URLsForDirectory:inDomains:");
        Method m2 = np ? class_getInstanceMethod(np, s2) : NULL;
        if (m2) {
            g_origURLsForDir = (VBURLsForDirFn)method_getImplementation(m2);
            method_setImplementation(m2, (IMP)VBURLsForDir);
        }
    }
    {
        Class cls = objc_getClass("NSSearchPathForDirectoriesInDomains") ? nil : nil;
        (void)cls;
        // 这是个 C 函数不是 ObjC 方法，用 fishhook 式的符号替换风险高，
        // 先只依赖 URLsForDirectory（Swift/ObjC 代码大多走它）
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
int vb_version(void) { return 0x180000; }

@implementation VidoraBypassLoader

+ (void)load {
    @autoreleasepool {
        VBInstallAll();
    }
}

@end

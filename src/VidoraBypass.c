/*
 * VidoraBypass.c — Vidora (tvOS) 侧载补丁，纯 C 单文件
 *
 * ════════════════════════════════════════════════════════════════════════
 * ★ 关键约束：constructor 阶段不能碰 ObjC / Foundation
 * ════════════════════════════════════════════════════════════════════════
 *
 * 实测崩溃（v9，ips 2026-12-01-184603）：
 *
 *     vb_install
 *       +[NSString stringWithUTF8String:]
 *         _platform_strlen          <- EXC_BAD_ACCESS, KERN_INVALID_ADDRESS
 *                                        possible pointer authentication failure
 *
 * 原因：constructor 在 dyld 的 runInitializersBottomUp 阶段执行，此时
 * Foundation 的 ObjC 类还没完成 bind/初始化，`objc_getClass("NSString")`
 * 拿到的指针是不可用的（arm64e 上甚至过不了 ptrauth）。
 *
 * 所以：
 *   1. constructor 里**只用纯 C**（write / syscall），不碰任何 ObjC
 *   2. 真正装 hook 的动作，延后到 ObjC 就绪之后
 *      —— 用 dyld 的 __DATA,__mod_init_func 太早，
 *         改成在主程序 main 之前的最后一个构造时机也不可靠，
 *         所以用 dispatch_async 投到主队列（libdispatch 是 C API，可以碰）
 *
 * 这也解释了为什么前几版的 hook 全部空转：根本没有 constructor，
 * 而这一版有了 constructor 却在里面崩掉。
 *
 * ════════════════════════════════════════════════════════════════════════
 * 功能（对齐 SenPlayer tvOS 已实测方案）
 * ════════════════════════════════════════════════════════════════════════
 *   E   -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]
 *       -> Documents（不是 tmp：数据库落这里，tmp 会被系统清理）
 *   E2  -[NSUserDefaults initWithSuiteName:]   group.* -> standardUserDefaults
 *   C   UserDefaults 家族键兜底（pro/vip/entitle/...）
 *
 * Vidora 主二进制里 App Group 相关只有 1 个 selector，实际调用点 4 处。
 * SwiftData 的 ModelContainer 用 group.date.wwmm.vidora 作 store 目录，
 * 自签 profile 没这个 group，containerURLFor... 返回 nil -> SwiftData 断言失败。
 */

typedef unsigned long      NSUInteger;
typedef signed char        VB_BOOL;

typedef struct objc_object  *id;
typedef struct objc_selector *SEL;
typedef struct objc_class   *Class;

extern id   objc_getClass(const char *name);
extern SEL  sel_registerName(const char *name);
extern Class object_getClass(id obj);
extern Class class_getSuperclass(Class cls);
extern const char *class_getName(Class cls);
extern void *class_getInstanceMethod(Class cls, SEL sel);
extern void *method_getImplementation(void *m);
extern void *method_setImplementation(void *m, void *imp);
extern int  objc_getClassList(Class *buffer, int count);

extern id   objc_msgSend(id self, SEL op, ...);

/* libdispatch 是纯 C API，constructor 阶段可用 */
extern void *dispatch_get_main_queue(void);
extern void dispatch_async(void *queue, void (^block)(void));

/* 纯 C 日志：不走 NSLog（要 Foundation），直接写 stderr */
extern long write(int fd, const void *buf, unsigned long n);
extern unsigned long strlen(const char *s);

#define VB_NS_DOCUMENT_DIRECTORY   9
#define VB_NS_CACHES_DIRECTORY    13
#define VB_NS_USER_DOMAIN_MASK     1

/* ========================================================================= */
/* 纯 C 日志（constructor 安全）                                              */
/* ========================================================================= */

static void vb_puts(const char *s) {
    if (!s) return;
    write(2, "[VidoraBypass] ", 16);
    write(2, s, strlen(s));
    write(2, "\n", 1);
}

/* ========================================================================= */
/* ObjC 就绪探测                                                              */
/* ========================================================================= */

/*
 * objc_getClass 在 dyld 早期会返回未绑定指针。这里做一次保守校验：
 *   1. 指针非空
 *   2. 指针对齐
 *   3. class_getName 能读出来且不是空串
 * 只有全部通过才认为 ObjC 就绪。
 */
static int vb_objc_ready(void) {
    Class ns;
    const char *nm;

    ns = objc_getClass("NSString");
    if (!ns) return 0;
    if (((unsigned long)ns & 7) != 0) return 0;

    nm = class_getName(ns);
    if (!nm) return 0;
    if (nm[0] == 0) return 0;
    /* 类名应当以 'N' 开头（NSString） */
    if (nm[0] != 'N') return 0;
    return 1;
}

/* ========================================================================= */
/* 幂等替换 + 原 IMP 池                                                       */
/* ========================================================================= */

typedef struct VBOrig {
    Class  cls;
    SEL    sel;
    void  *orig;
    struct VBOrig *next;
} VBOrig;

#define VB_POOL 128
static VBOrig g_pool[VB_POOL];
static int    g_poolUsed = 0;
static VBOrig *g_head = 0;

static void VB_Remember(Class cls, SEL sel, void *orig) {
    VBOrig *e;
    for (e = g_head; e; e = e->next) {
        if (e->cls == cls && e->sel == sel) { e->orig = orig; return; }
    }
    if (g_poolUsed >= VB_POOL) return;
    e = &g_pool[g_poolUsed++];
    e->cls = cls; e->sel = sel; e->orig = orig;
    e->next = g_head; g_head = e;
}

static void *VB_Orig(Class cls, SEL sel) {
    VBOrig *e;
    for (e = g_head; e; e = e->next) {
        if (e->cls == cls && e->sel == sel) return e->orig;
    }
    return 0;
}

static int VB_Hook(Class cls, const char *selName, void *imp) {
    SEL sel;
    void *m;
    if (!cls || !selName || !imp) return 0;
    sel = sel_registerName(selName);
    m = class_getInstanceMethod(cls, sel);
    if (!m) return 0;
    if (method_getImplementation(m) == imp) return 1;
    VB_Remember(cls, sel, method_getImplementation(m));
    method_setImplementation(m, imp);
    return 1;
}

/* ========================================================================= */
/* 字符串小工具                                                               */
/* ========================================================================= */

static int VB_StartsWith(const char *s, const char *prefix) {
    if (!s || !prefix) return 0;
    while (*prefix) {
        if (*s++ != *prefix++) return 0;
    }
    return 1;
}

static int VB_ContainsCI(const char *hay, const char *needle) {
    const char *p;
    if (!hay || !needle || !*needle) return 0;
    for (p = hay; *p; p++) {
        const char *a = p, *b = needle;
        while (*a && *b) {
            char ca = *a, cb = *b;
            if (ca >= 'A' && ca <= 'Z') ca = (char)(ca + 32);
            if (cb >= 'A' && cb <= 'Z') cb = (char)(cb + 32);
            if (ca != cb) break;
            a++; b++;
        }
        if (!*b) return 1;
    }
    return 0;
}

static int VB_ClassInFamily(Class cls, const char *key) {
    Class c;
    for (c = cls; c; c = class_getSuperclass(c)) {
        if (VB_ContainsCI(class_getName(c), key)) return 1;
    }
    return 0;
}

/* ========================================================================= */
/* E. App Group -> Documents（SenPlayer 的做法）                              */
/* ========================================================================= */

typedef id (*VB_msgSend_u_u)(id, SEL, NSUInteger, NSUInteger);
typedef id (*VB_msgSend_0)(id, SEL);

static id VB_AppGroupURL(id self, SEL _cmd, id groupID) {
    id urls, url;

    if (!groupID) return 0;

    urls = ((VB_msgSend_u_u)objc_msgSend)(
        self, sel_registerName("URLsForDirectory:inDomains:"),
        (NSUInteger)VB_NS_DOCUMENT_DIRECTORY, (NSUInteger)VB_NS_USER_DOMAIN_MASK);
    if (urls) {
        url = ((VB_msgSend_0)objc_msgSend)(urls, sel_registerName("lastObject"));
        if (url) return url;
    }
    return ((VB_msgSend_0)objc_msgSend)(self, sel_registerName("temporaryDirectory"));
}

/* ========================================================================= */
/* E2. -[NSUserDefaults initWithSuiteName:]                                  */
/* ========================================================================= */

typedef id (*VB_initWithSuiteName_t)(id, SEL, id);
static VB_initWithSuiteName_t g_origInitWithSuiteName = 0;

static id VB_initWithSuiteName(id self, SEL _cmd, id suite) {
    const char *s = 0;
    id cls;
    if (suite) s = (const char *)objc_msgSend(suite, sel_registerName("UTF8String"));
    if (s && VB_StartsWith(s, "group.")) {
        cls = objc_getClass("NSUserDefaults");
        return cls ? objc_msgSend(cls, sel_registerName("standardUserDefaults")) : 0;
    }
    if (g_origInitWithSuiteName) return g_origInitWithSuiteName(self, _cmd, suite);
    cls = objc_getClass("NSUserDefaults");
    return cls ? objc_msgSend(cls, sel_registerName("standardUserDefaults")) : 0;
}

/* ========================================================================= */
/* C. UserDefaults 家族键                                                     */
/* ========================================================================= */

static int VB_IsProKey(id key) {
    static const char *keys[] = {
        "pro", "vip", "entitle", "lifetime", "member", "purchased", "unlock"
    };
    const char *s;
    int i;
    if (!key) return 0;
    s = (const char *)objc_msgSend(key, sel_registerName("UTF8String"));
    if (!s) return 0;
    for (i = 0; i < 7; i++) if (VB_ContainsCI(s, keys[i])) return 1;
    return 0;
}

static id VB_objectForKey(id self, SEL _cmd, id key) {
    void *orig;
    if (VB_IsProKey(key)) {
        id cls = objc_getClass("NSNumber");
        if (cls) return objc_msgSend(cls, sel_registerName("numberWithBool:"), (VB_BOOL)1);
        return 0;
    }
    orig = VB_Orig(object_getClass(self), _cmd);
    if (!orig) return 0;
    return ((id (*)(id, SEL, id))orig)(self, _cmd, key);
}

static VB_BOOL VB_boolForKey(id self, SEL _cmd, id key) {
    void *orig;
    if (VB_IsProKey(key)) return 1;
    orig = VB_Orig(object_getClass(self), _cmd);
    if (!orig) return 0;
    return ((VB_BOOL (*)(id, SEL, id))orig)(self, _cmd, key);
}

static void VB_InstallDefaults(void) {
    static const char *sels[] = { "objectForKey:", "boolForKey:" };
    static void *imps[] = { (void *)VB_objectForKey, (void *)VB_boolForKey };
    int total = objc_getClassList(0, 0);
    int i;

    if (total <= 0) return;
    for (i = 0; i < total; i += 256) {
        Class buf[256];
        int want = (total - i) < 256 ? (total - i) : 256;
        int got = objc_getClassList(buf, want);
        int k;
        if (got <= 0) break;
        for (k = 0; k < got; k++) {
            Class c = buf[k];
            int s;
            if (!c) continue;
            if (!VB_ClassInFamily(c, "userdefaults")) continue;
            for (s = 0; s < 2; s++) VB_Hook(c, sels[s], imps[s]);
        }
    }
}

/* ========================================================================= */
/* 真正的安装（ObjC 就绪后才调）                                              */
/* ========================================================================= */

int vb_install(void) {
    int n = 0;
    Class fm;

    if (!vb_objc_ready()) {
        vb_puts("objc not ready, abort install");
        return -1;
    }

    fm = objc_getClass("NSFileManager");
    if (fm && VB_Hook(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                      (void *)VB_AppGroupURL)) {
        n++;
        vb_puts("hooked -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]");
    } else {
        vb_puts("(skip) NSFileManager app group");
    }

    {
        Class ud = objc_getClass("NSUserDefaults");
        SEL sel = sel_registerName("initWithSuiteName:");
        void *m = ud ? class_getInstanceMethod(ud, sel) : 0;
        if (m && method_getImplementation(m) != (void *)VB_initWithSuiteName) {
            g_origInitWithSuiteName = (VB_initWithSuiteName_t)method_getImplementation(m);
            method_setImplementation(m, (void *)VB_initWithSuiteName);
            n++;
            vb_puts("hooked -[NSUserDefaults initWithSuiteName:]");
        } else {
            vb_puts("(skip) NSUserDefaults initWithSuiteName:");
        }
    }

    VB_InstallDefaults();
    vb_puts("install done");
    return n;
}

int vb_version(void) { return 0x010009; }

/* ========================================================================= */
/* 延后安装：等 ObjC 就绪                                                    */
/* ========================================================================= */

/*
 * 不能在 constructor 里直接调 vb_install()（实测崩在 stringWithUTF8String）。
 *
 * 做法：
 *   1. constructor 只做纯 C 的事，把任务投到主队列
 *   2. 主队列的 block 在主线程 runloop 起来后执行，此时 ObjC 一定就绪
 *   3. 万一 dispatch 也不可用（极早期），退化为「什么都不做」而不是崩
 *
 * 用 dispatch_async 而不是 dispatch_sync：constructor 阶段主队列一定在忙，
 * sync 会死锁。
 */
__attribute__((constructor(101)))
static void vb_ctor(void) {
    void *q;

    vb_puts("ctor entered");           /* 纯 C，安全 */

    q = dispatch_get_main_queue();
    if (!q) {
        vb_puts("no main queue, skip");
        return;
    }

    dispatch_async(q, ^{
        vb_puts("deferred install start");
        vb_install();
    });
}

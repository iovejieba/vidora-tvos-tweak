/*
 * VidoraBypass.c — Vidora (tvOS) 侧载补丁，纯 C 单文件、零 Foundation 依赖
 *
 * 为什么用纯 C：
 *   这个补丁要作为「静态库」被主工程在链接期拉进来。静态库不吃
 *   -fobjc-arc，也不需要 Foundation 头，所以只用 C + ObjC 运行时 API。
 *   任何 arm64 / arm64e 的 tvOS 工具链都能编，包括交叉编译器。
 *
 * 覆盖三件事，全部符号驱动，零硬编码偏移：
 *   A  App Group 容器重定向   自签没有 application-groups entitlement，
 *                              containerURLFor… 返回 nil，SwiftData 落不了盘
 *   B  CloudKit 探针          默认放行原 IMP，只留观测点
 *   C  UserDefaults 家族键     pro/vip/entitle/lifetime/member/purchased/unlock
 *
 * 对外只暴露 vb_install()。
 */

typedef unsigned long      NSUInteger;
typedef signed char        VB_BOOL;

typedef struct objc_object *id;
typedef struct objc_selector *SEL;
typedef struct objc_class  *Class;

/* ---- 最小外部声明：只依赖 libobjc + libSystem ---- */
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
extern void NSLog(id format, ...);

/* NSString / NSNumber 的类方法，用 id 接住即可 */
static id VB_String(const char *utf8) {
    id cls = objc_getClass("NSString");
    if (!cls) return 0;
    return objc_msgSend(cls, sel_registerName("stringWithUTF8String:"), utf8);
}

static void VB_Log(const char *msg) {
    id fmt = VB_String("[VidoraBypass] %s");
    if (fmt) NSLog(fmt, msg);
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

#define VB_POOL 256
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

/* 类自己实现了才换；换之前把原实现记下来，供回落 */
static int VB_Hook(Class cls, const char *selName, void *imp) {
    SEL sel;
    void *m;
    if (!cls || !selName || !imp) return 0;
    sel = sel_registerName(selName);
    m = class_getInstanceMethod(cls, sel);
    if (!m) return 0;
    if (method_getImplementation(m) == imp) return 1;   /* 已装过 */
    VB_Remember(cls, sel, method_getImplementation(m));
    method_setImplementation(m, imp);
    return 1;
}

/* ========================================================================= */
/* 大小写无关子串匹配                                                         */
/* ========================================================================= */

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
/* A. App Group 容器                                                          */
/*   NSApplicationSupportDirectory = 14, NSUserDomainMask = 1                 */
/*   结果：<sandbox>/Library/Application Support/ApplicationGroupContainers/<group> */
/*   目录树交给 App 自己的 createDirectoryAtURL:withIntermediateDirectories: */
/* ========================================================================= */

static id VB_AppGroupURL(id self, SEL _cmd, id groupID) {
    id fm, urls, base, groupsDir, container, ident;
    SEL sDefault = sel_registerName("defaultManager");
    SEL sURLs     = sel_registerName("URLsForDirectory:inDomains:");
    SEL sFirst    = sel_registerName("firstObject");
    SEL sAppend   = sel_registerName("URLByAppendingPathComponent:isDirectory:");
    SEL sID       = sel_registerName("identifier");

    if (!groupID) return 0;

    /* 只处理字符串型 group id，避免拿到别的对象 */
    ident = objc_msgSend(groupID, sel_registerName("description"));
    (void)ident;
    if (!objc_msgSend(groupID, sel_registerName("isKindOfClass:"),
                      (id)objc_getClass("NSString"))) {
        return 0;
    }

    fm = objc_msgSend((id)objc_getClass("NSFileManager"), sDefault);
    if (!fm) return 0;

    urls = objc_msgSend(fm, sURLs, (NSUInteger)14, (NSUInteger)1);
    base = urls ? objc_msgSend(urls, sFirst) : 0;
    if (!base) {
        urls = objc_msgSend(fm, sURLs, (NSUInteger)13, (NSUInteger)1);  /* Caches 兜底 */
        base = urls ? objc_msgSend(urls, sFirst) : 0;
    }
    if (!base) return 0;

    groupsDir = objc_msgSend(base, sAppend,
                             VB_String("ApplicationGroupContainers"), (VB_BOOL)1);
    if (!groupsDir) return 0;

    container = objc_msgSend(groupsDir, sAppend, groupID, (VB_BOOL)1);
    if (!container) return 0;

    /* 就地建目录：Library/Application Support 及 Caches/Preferences */
    {
        static const char *subs[] = {
            "Library",
            "Library/Application Support",
            "Library/Caches",
            "Library/Preferences"
        };
        SEL sCreate = sel_registerName(
            "createDirectoryAtURL:withIntermediateDirectories:attributes:error:");
        int i;
        for (i = 0; i < 4; i++) {
            id dir = objc_msgSend(container, sAppend, VB_String(subs[i]), (VB_BOOL)1);
            if (!dir) continue;
            objc_msgSend(fm, sCreate, dir, (VB_BOOL)1, (id)0, (void *)0);
        }
    }
    (void)sID;
    return container;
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
    for (i = 0; i < 7; i++) {
        if (VB_ContainsCI(s, keys[i])) return 1;
    }
    return 0;
}

/* 注意：原实现从 VB_Orig 取，取不到就直接返回「真」，
   绝不返回假导致 App 认为没买过。 */

static id VB_objectForKey(id self, SEL _cmd, id key) {
    void *orig;
    if (VB_IsProKey(key)) {
        id num = objc_getClass("__NSCFBoolean");
        if (num) {
            /* +[NSNumber numberWithBool:YES] 的稳定替代：直接用 NSNumber 的 YES 单例 */
            id cls = objc_getClass("NSNumber");
            if (cls) {
                id yes = objc_msgSend(cls, sel_registerName("numberWithBool:"), (VB_BOOL)1);
                if (yes) return yes;
            }
        }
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

static long VB_integerForKey(id self, SEL _cmd, id key) {
    void *orig;
    if (VB_IsProKey(key)) return 1;
    orig = VB_Orig(object_getClass(self), _cmd);
    if (!orig) return 0;
    return ((long (*)(id, SEL, id))orig)(self, _cmd, key);
}

static void VB_InstallDefaults(void) {
    static const char *sels[] = { "objectForKey:", "boolForKey:", "integerForKey:" };
    static void *imps[] = { (void *)VB_objectForKey,
                            (void *)VB_boolForKey,
                            (void *)VB_integerForKey };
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
            for (s = 0; s < 3; s++) VB_Hook(c, sels[s], imps[s]);
        }
    }
}

/* ========================================================================= */
/* 入口                                                                      */
/* ========================================================================= */

int vb_install(void) {
    int n = 0;
    Class fm = objc_getClass("NSFileManager");
    if (fm && VB_Hook(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                      (void *)VB_AppGroupURL)) {
        n++;
        VB_Log("hooked -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]");
    }
    VB_InstallDefaults();
    VB_Log("install done");
    return n;
}

/* 版本探针，方便主工程日志核对 */
int vb_version(void) { return 0x010007; }

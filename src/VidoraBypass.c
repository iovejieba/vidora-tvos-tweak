/*
 * VidoraBypass.c — Vidora (tvOS) 侧载补丁，纯 C 单文件
 *
 * 参考 SenPlayer tvOS 已实测通过的方案（src/SenPlayerTv.m），
 * 逐条对齐，只保留 Vidora 用得上的部分。
 *
 * ─────────────────────────────────────────────────────────────
 * SenPlayer 的教训（照抄）
 * ─────────────────────────────────────────────────────────────
 *   1. App Group 要返回 **Documents**，不是 tmp。
 *      数据库落在这里；tmp 会被系统在空间紧张时清理，表现为数据丢失。
 *   2. 必须同时兜住 `-[NSUserDefaults initWithSuiteName:]`。
 *      App 里硬编码 group.* 时，自签拿到的空域会让"设置存不住"甚至崩。
 *      处理方式：group.* 一律回落 standardUserDefaults。
 *   3. hook 必须保存原 IMP，**绝不能** `objc_msgSend(self, _cmd, ...)` ——
 *      _cmd 就是 hook 自己，会无限递归炸栈。
 *
 * ─────────────────────────────────────────────────────────────
 * Vidora 的具体情况
 * ─────────────────────────────────────────────────────────────
 *   主二进制里 App Group 相关只有 1 处：
 *       0x102356831  "containerURLForSecurityApplicationGroupIdentifier:"
 *   实际调用点 4 处（0x10003A11C / 0x100047BE4 / 0x100047E2C / 0x10027DD38）。
 *
 *   SwiftData 的 ModelContainer 会用 group.date.wwmm.vidora 作为
 *   store 目录。自签 profile 没这个 group，containerURLFor... 返回 nil，
 *   SwiftData 内部断言失败 → App.main() 里 fatalError。
 *
 *   所以这里返回 Documents，路径结构与 group 容器一致（有 Library 等），
 *   SwiftData 在 Documents 下建库即可。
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
extern void NSLog(id format, ...);

/* NSFileManager 目录常量 */
#define VB_NS_DOCUMENT_DIRECTORY   9
#define VB_NS_CACHES_DIRECTORY    13
#define VB_NS_USER_DOMAIN_MASK     1

static id VB_String(const char *utf8) {
    id cls = objc_getClass("NSString");
    return cls ? objc_msgSend(cls, sel_registerName("stringWithUTF8String:"), utf8) : 0;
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
/* 大小写无关子串匹配                                                         */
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
/* E. App Group → Documents（SenPlayer 的做法）
 *
 * 返回 Documents 而不是 tmp：SwiftData / CoreData 的库文件落在这里，
 * tmp 会被系统在空间紧张时清掉。
 * ========================================================================= */

typedef id (*VB_msgSend_u_u)(id, SEL, NSUInteger, NSUInteger);
typedef id (*VB_msgSend_0)(id, SEL);

static id VB_AppGroupURL(id self, SEL _cmd, id groupID) {
    id urls, url;

    if (!groupID) return 0;
    /* 只处理字符串型 group id */
    if (!objc_msgSend(groupID, sel_registerName("isKindOfClass:"),
                      (id)objc_getClass("NSString"))) {
        return 0;
    }

    urls = ((VB_msgSend_u_u)objc_msgSend)(
        self, sel_registerName("URLsForDirectory:inDomains:"),
        (NSUInteger)VB_NS_DOCUMENT_DIRECTORY, (NSUInteger)VB_NS_USER_DOMAIN_MASK);
    if (urls) {
        url = ((VB_msgSend_0)objc_msgSend)(urls, sel_registerName("lastObject"));
        if (url) {
            VB_Log("containerURLForSecurityApplicationGroupIdentifier: -> Documents");
            return url;
        }
    }

    url = ((VB_msgSend_0)objc_msgSend)(self, sel_registerName("temporaryDirectory"));
    VB_Log("containerURLForSecurityApplicationGroupIdentifier: -> tmp (fallback)");
    return url;
}

/* ========================================================================= */
/* E2. -[NSUserDefaults initWithSuiteName:] 兜底
 *
 * Vidora 可能通过 group.date.wwmm.vidora 读写共享配置。自签时该 group
 * 不存在，拿到的是空域 → 设置存不住 / 崩溃。
 * 处理：group.* 一律回落 standardUserDefaults。
 *
 * ★ 必须保存原 IMP，绝不能 objc_msgSend(self, _cmd, suite) —— 会无限递归。
 * ========================================================================= */

typedef id (*VB_initWithSuiteName_t)(id, SEL, id);
static VB_initWithSuiteName_t g_origInitWithSuiteName = 0;

static id VB_initWithSuiteName(id self, SEL _cmd, id suite) {
    const char *s = 0;
    if (suite) {
        s = (const char *)objc_msgSend(suite, sel_registerName("UTF8String"));
    }
    if (s && VB_StartsWith(s, "group.")) {
        VB_Log("initWithSuiteName:group.* -> standardUserDefaults");
        id cls = objc_getClass("NSUserDefaults");
        return cls ? objc_msgSend(cls, sel_registerName("standardUserDefaults")) : 0;
    }
    if (g_origInitWithSuiteName) {
        return g_origInitWithSuiteName(self, _cmd, suite);
    }
    id cls = objc_getClass("NSUserDefaults");
    return cls ? objc_msgSend(cls, sel_registerName("standardUserDefaults")) : 0;
}

/* ========================================================================= */
/* C. UserDefaults 家族键（Vidora 的 Pro 状态不在 UserDefaults，
 *    这一层是给设置项兜底，保持无害）
 * ========================================================================= */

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
/* 入口                                                                      */
/* ========================================================================= */

int vb_install(void) {
    int n = 0;

    /* E. App Group -> Documents */
    Class fm = objc_getClass("NSFileManager");
    if (fm && VB_Hook(fm, "containerURLForSecurityApplicationGroupIdentifier:",
                      (void *)VB_AppGroupURL)) {
        n++;
        VB_Log("hooked -[NSFileManager containerURLForSecurityApplicationGroupIdentifier:]");
    }

    /* E2. NSUserDefaults initWithSuiteName: 兜底（必须保存原 IMP） */
    {
        Class ud = objc_getClass("NSUserDefaults");
        SEL sel = sel_registerName("initWithSuiteName:");
        void *m = ud ? class_getInstanceMethod(ud, sel) : 0;
        if (m && method_getImplementation(m) != (void *)VB_initWithSuiteName) {
            g_origInitWithSuiteName = (VB_initWithSuiteName_t)method_getImplementation(m);
            method_setImplementation(m, (void *)VB_initWithSuiteName);
            n++;
            VB_Log("hooked -[NSUserDefaults initWithSuiteName:]");
        }
    }

    VB_InstallDefaults();
    VB_Log("install done");
    return n;
}

int vb_version(void) { return 0x010008; }

/* ========================================================================= */
/* ★ 必须的自动入口
 *
 * dylib 被 dyld 加载后不会自动调 vb_install() —— 纯 C 没有 +load。
 * 必须靠 constructor 段（__mod_init_func）让 dyld 在加载时调用。
 *
 * 之前所有版本的 hook 都是空转，就是因为漏了这个：没有 constructor，
 * 也没有任何地方调 vb_install()，整个 dylib 等于没装。
 * ========================================================================= */
__attribute__((constructor(101)))
static void vb_ctor(void) {
    vb_install();
}

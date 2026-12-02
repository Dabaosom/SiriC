// 0DSStage — the single Dynamic Stage tweak on iOS 17.
//
// One injected dylib (SpringBoard only). It:
//   1. swizzles -[UIDevice systemVersion] answer "16.6" for DynamicStage callers
//      (release-address scoped) so the plugin's >=17.0 gate lets hooks install;
//   2. adds the missing scene-settings setters on UIMutableApplicationSceneSettings
//      (setBackgrounded: / setLevel: / setInterruptionPolicy:);
//   3. sanitises the plugin's per-app behaviour table;
//   4. then dlopens the untouched plugin binary itself.
//
// The plugin dylib and its bytes are never modified; its own .plist is retired so
// it is only loaded through this dylib (no double injection).

#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <string.h>

typedef unsigned int u32;
typedef unsigned long usize;
typedef void *id;
typedef void *SEL;
typedef void *Method;
typedef void *IMP;

extern const char *_dyld_get_image_name(u32 index);
extern void *_dyld_get_image_header(u32 index);
extern u32 _dyld_image_count(void);
extern void *dlopen(const char *path, int mode);

extern id objc_getClass(const char *name);
extern SEL sel_registerName(const char *name);
extern Method class_getInstanceMethod(id cls, SEL sel);
extern IMP method_getImplementation(Method m);
extern IMP method_setImplementation(Method m, IMP imp);
extern id objc_msgSend(id self, SEL op, ...);
extern char *class_addMethod(id cls, SEL sel, IMP imp, const char *types);

/* CoreFoundation, declared by hand so this file stays header-free for ObjC. */
typedef const void *CFTypeRef;
typedef unsigned long CFTypeID;

extern CFTypeID CFGetTypeID(CFTypeRef cf);
extern CFTypeID CFDictionaryGetTypeID(void);
extern CFTypeRef CFDataCreate(void *alloc, const unsigned char *bytes, long length);
extern const unsigned char *CFDataGetBytePtr(CFTypeRef data);
extern long CFDataGetLength(CFTypeRef data);
extern CFTypeRef CFPropertyListCreateWithData(void *alloc, CFTypeRef data,
                                              unsigned long options, void *format, void **error);
extern CFTypeRef CFPropertyListCreateData(void *alloc, CFTypeRef plist,
                                          unsigned long format, unsigned long options, void **error);
extern long CFDictionaryGetCount(CFTypeRef dict);
extern void CFDictionaryGetKeysAndValues(CFTypeRef dict, const void **keys, const void **values);
extern void CFDictionaryRemoveValue(void *dict, const void *key);
extern void CFRelease(CFTypeRef cf);

#define PLUGIN_PATH "/usr/lib/TweakInject/DynamicStage.dylib"
#define OTHER_PLIST "/var/mobile/Library/Preferences/me.tomt000.stageduo.other.plist"
#define RTLD_LAZY 0x1
#define RTLD_GLOBAL 0x8

/* kCFPropertyListMutableContainersAndLeaves / kCFPropertyListBinaryFormat_v1_0 */
#define PLIST_MUTABLE 2
#define PLIST_BINARY 200

static char *g_ds_base;
static usize g_ds_size;
static IMP g_orig_sysversion;
static id g_fake_version;

/* 诊断用：注入/清洗是否真的执行，只能靠文件自己说。
 * 1.0.1 装上去后 other.plist 没被清洗、也没有 .bak，需要区分是 dylib 没加载
 * 还是 CF 解析失败。日志写 /tmp 是因为它对所有进程可写。 */
static void dslog(const char *msg) {
    int fd = open("/tmp/dsstage.log", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    write(fd, msg, strlen(msg));
    write(fd, "\n", 1);
    close(fd);
}

static int strhas(const char *s, const char *needle) {
    if (!s || !needle) return 0;
    while (*s) {
        const char *a = s, *b = needle;
        while (*a && *b && *a == *b) { a++; b++; }
        if (!*b) return 1;
        s++;
    }
    return 0;
}

static int locate_ds(void) {
    if (g_ds_base) return 1;
    u32 n = _dyld_image_count();
    for (u32 i = 0; i < n; i++) {
        const char *nm = _dyld_get_image_name(i);
        if (strhas(nm, "DynamicStage.dylib")) {
            g_ds_base = (char *)_dyld_get_image_header(i);
            g_ds_size = 0x400000;
            return 1;
        }
    }
    return 0;
}

static int caller_is_ds(void *ra) {
    if (!g_ds_base) return 0;
    char *p = (char *)ra;
    return (p >= g_ds_base && p < g_ds_base + g_ds_size);
}

static id hooked_systemVersion(id self, SEL _cmd) {
    if (!g_ds_base) locate_ds();
    if (caller_is_ds(__builtin_return_address(0)) && g_fake_version)
        return g_fake_version;
    return ((id (*)(id, SEL))g_orig_sysversion)(self, _cmd);
}

static void shim_void_obj(id self, SEL _cmd, id a) { }
static void shim_void_dbl(id self, SEL _cmd, double a) { }
static void shim_void_int(id self, SEL _cmd, int a) { }

static void add_if_absent(id cls, const char *name, IMP imp, const char *types) {
    SEL sel = sel_registerName(name);
    if (class_getInstanceMethod(cls, sel)) return;
    class_addMethod(cls, sel, imp, types);
}

static void patch_scene_settings(void) {
    id cls = objc_getClass("UIMutableApplicationSceneSettings");
    if (!cls) return;
    add_if_absent(cls, "setBackgrounded:", (IMP)shim_void_obj, "v@:B");
    add_if_absent(cls, "setLevel:", (IMP)shim_void_dbl, "v@:d");
    add_if_absent(cls, "setInterruptionPolicy:", (IMP)shim_void_int, "v@:i");
}

/* 保险层：万一还有别处把布尔当字典取下标，至少不抛异常进安全模式。
 * 主修在 sanitise_stage_config()；这一层只在漏网时兜住。 */
static id shim_nil_obj(id self, SEL _cmd, id key) { return (id)0; }

static void patch_number_subscript(void) {
    const char *names[] = { "NSNumber", "__NSCFBoolean", "__NSCFNumber", 0 };
    for (int i = 0; names[i]; i++) {
        id cls = objc_getClass(names[i]);
        if (!cls) continue;
        add_if_absent(cls, "objectForKeyedSubscript:", (IMP)shim_nil_obj, "@@:@");
    }
}

/* 1.0.1 —— 「切 iPad 模式」和「点禁用」都会进安全模式的真因。
 *
 * 真机栈（DSCatch 抓到的，两次操作完全一致）：
 *   NSInvalidArgumentException: -[__NSCFBoolean objectForKeyedSubscript:]
 *     DynamicStage.dylib + 266992 / +268036 / +267700 / +452372 / +297200
 *
 * me.tomt000.stageduo.other.plist 这张表本身是 bundleid -> {disabled, type}，
 * 插件刷新 App 列表时把每个键都当成 App 记录去取 [@"disabled"]。但表里混进了
 * 一个裸布尔 DidShowSetup，于是对 @YES 发 objectForKeyedSubscript: → 抛异常，
 * GCD 块里没人接 → SIGABRT → SpringBoard 进安全模式。
 * 两个动作都会重建这张列表，所以栈完全一样。
 *
 * 这里在插件加载之前把表里所有非字典的值移掉（原文件留 .bak）。
 * 功能不受影响：那些键本来就不是 App 记录，插件读到干净表后照常工作。
 */
static int copy_file(const char *src, const char *dst) {
    int in = open(src, O_RDONLY);
    if (in < 0) return 0;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (out < 0) { close(in); return 0; }
    char b[4096];
    long n = 0;
    int ok = 1;
    while ((n = read(in, b, sizeof b)) > 0) {
        long off = 0;
        while (off < n) {
            long w = write(out, b + off, n - off);
            if (w <= 0) { ok = 0; break; }
            off += w;
        }
        if (!ok) break;
    }
    if (n < 0) ok = 0;
    close(in);
    close(out);
    return ok;
}

static void sanitise_stage_config(void) {
    struct stat st;
    if (stat(OTHER_PLIST, &st) != 0) { dslog("san: stat fail"); return; }
    if (st.st_size <= 0 || st.st_size > 1048576) { dslog("san: bad size"); return; }

    int fd = open(OTHER_PLIST, O_RDONLY);
    if (fd < 0) { dslog("san: open fail"); return; }
    long len = (long)st.st_size;
    unsigned char *buf = malloc(len);
    if (!buf) { close(fd); dslog("san: malloc fail"); return; }
    long got = read(fd, buf, len);
    close(fd);
    if (got != len) { free(buf); dslog("san: read fail"); return; }

    CFTypeRef data = CFDataCreate(0, buf, len);
    free(buf);
    if (!data) { dslog("san: CFData fail"); return; }

    CFTypeRef pl = CFPropertyListCreateWithData(0, data, PLIST_MUTABLE, 0, 0);
    CFRelease(data);
    if (!pl) { dslog("san: parse fail"); return; }

    CFTypeID dict_t = CFDictionaryGetTypeID();
    if (CFGetTypeID(pl) != dict_t) { CFRelease(pl); dslog("san: not a dict"); return; }

    long cnt = CFDictionaryGetCount(pl);
    dslog("san: dict ok");
    if (cnt <= 0 || cnt > 4096) { CFRelease(pl); dslog("san: bad count"); return; }

    const void **keys = malloc(sizeof(void *) * (usize)cnt);
    const void **vals = malloc(sizeof(void *) * (usize)cnt);
    if (!keys || !vals) { free(keys); free(vals); CFRelease(pl); return; }

    CFDictionaryGetKeysAndValues(pl, keys, vals);
    int dirty = 0;
    for (long i = 0; i < cnt; i++) {
        if (CFGetTypeID(vals[i]) != dict_t) {
            CFDictionaryRemoveValue((void *)pl, keys[i]);
            dirty = 1;
        }
    }
    free(keys);
    free(vals);

    if (!dirty) { CFRelease(pl); dslog("san: clean, nothing to do"); return; }
    dslog("san: dirty, rewriting");

    CFTypeRef out = CFPropertyListCreateData(0, pl, PLIST_BINARY, 0, 0);
    CFRelease(pl);
    if (!out) { dslog("san: encode fail"); return; }

    const unsigned char *bytes = CFDataGetBytePtr(out);
    long olen = CFDataGetLength(out);

    char bak[512];
    long plen = (long)strlen(OTHER_PLIST);
    if (plen + 5 > (long)sizeof bak) { CFRelease(out); return; }
    memcpy(bak, OTHER_PLIST, plen);
    memcpy(bak + plen, ".bak", 5);
    copy_file(OTHER_PLIST, bak);

    int wfd = open(OTHER_PLIST, O_WRONLY | O_TRUNC);
    if (wfd >= 0) {
        long off = 0;
        while (off < olen) {
            long w = write(wfd, bytes + off, olen - off);
            if (w <= 0) break;
            off += w;
        }
        close(wfd);
        dslog(off == olen ? "san: written" : "san: short write");
    } else {
        dslog("san: write open fail");
    }
    CFRelease(out);
}

__attribute__((constructor)) static void dsstage_init(void) {
    dslog("=== 0DSStage ctor ===");

    /* 1. version gate first: the plugin's constructor reads systemVersion */
    id nsstring = objc_getClass("NSString");
    g_fake_version = ((id (*)(id, SEL, const char *))objc_msgSend)(
        nsstring, sel_registerName("stringWithUTF8String:"), "16.6");

    id uidevice = objc_getClass("UIDevice");
    if (uidevice) {
        Method m = class_getInstanceMethod(uidevice, sel_registerName("systemVersion"));
        if (m) {
            g_orig_sysversion = method_getImplementation(m);
            method_setImplementation(m, (IMP)hooked_systemVersion);
        }
    }

    /* 2. missing scene-settings setters (second stage window) */
    patch_scene_settings();

    /* 2b. 保险层：布尔被当字典取下标时返回 nil，不再抛 NSInvalidArgumentException */
    patch_number_subscript();
    dslog("stage2b subscript shim");

    /* 3. drop non-dictionary entries before the plugin ever reads the table */
    dslog("stage3 sanitise");
    sanitise_stage_config();
    dslog("stage3 done");

    /* 4. load the untouched plugin (try the jb-root path, then the real path) */
    void *h = dlopen(PLUGIN_PATH, RTLD_LAZY | RTLD_GLOBAL);
    if (!h) {
        dslog("plugin: first dlopen failed");
        h = dlopen("/var/jb" PLUGIN_PATH, RTLD_LAZY | RTLD_GLOBAL);
        dslog(h ? "plugin: loaded via jb path" : "plugin: both paths failed");
    } else {
        dslog("plugin: loaded");
    }
    locate_ds();
}

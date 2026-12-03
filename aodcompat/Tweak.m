// AODCompat —— 给 iOS 17 的 BBBulletin 补回 -sectionInfo
// AODShortLook 只用到 [sectionInfo displayName]；iOS 17 已删掉这个选择子，
// 消息一发就抛 NSInvalidArgumentException，把 SpringBoard 一起带走。
//
// 这里刻意不写 @interface / @implementation：Linux cctools 产出的静态 ObjC 类
// 元数据在 SpringBoard 的 map_images/readClass 阶段会 SIGBUS（15:15 的 ips 就是
// 崩在 readClass + map_images_nolock）。所以替身类也在运行时用
// objc_allocateClassPair 建，只挂两个 C IMP，元数据全部由 dyld 自己填。

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdarg.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <stdio.h>

static const char *kLogPath = "/var/mobile/Library/AODCompat/aodcompat.log";

static void aodLog(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    int fd = open(kLogPath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    char head[64];
    int hn = snprintf(head, sizeof(head), "%ld.%03d ", (long)tv.tv_sec, (int)(tv.tv_usec / 1000));
    write(fd, head, (size_t)hn);
    write(fd, buf, (size_t)n);
    write(fd, "\n", 1);
    close(fd);
}

static id aodGet0(id obj, const char *name) {
    if (!obj) return nil;
    SEL s = sel_registerName(name);
    if (![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static id aodGet1(id obj, const char *name, id arg) {
    if (!obj) return nil;
    SEL s = sel_registerName(name);
    if (![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(obj, s, arg);
}

// 替身对象：只有 displayName / sectionID，值挂在关联对象上
static char kDNKey, kSIDKey;

static id aodFakeDisplayName(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kDNKey);
}

static id aodFakeSectionID(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, &kSIDKey);
}

static Class aodFakeClass(void) {
    static Class cls = Nil;
    if (cls) return cls;
    Class nso = objc_getClass("NSObject");
    if (!nso) return Nil;
    cls = objc_allocateClassPair(nso, "AODFakeSectionInfo", 0);
    if (!cls) return Nil;
    class_addMethod(cls, sel_registerName("displayName"), (IMP)aodFakeDisplayName, "@@:");
    class_addMethod(cls, sel_registerName("sectionID"), (IMP)aodFakeSectionID, "@@:");
    objc_registerClassPair(cls);
    aodLog("fake class registered");
    return cls;
}

static id aodMakeFake(NSString *sid) {
    Class cls = aodFakeClass();
    if (!cls) return nil;
    id obj = ((id (*)(id, SEL))objc_msgSend)((id)cls, sel_registerName("new"));
    if (!obj) return nil;
    NSString *name = sid.length ? sid : @"通知";
    objc_setAssociatedObject(obj, &kDNKey, name, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (sid) objc_setAssociatedObject(obj, &kSIDKey, sid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return obj;
}

static id aodLookupSectionInfo(NSString *sid) {
    if (sid.length == 0) return nil;
    static const char *stores[] = { "BBSectionInfoStore", "BLTSectionInfoList", NULL };
    static const char *getters[] = { "sharedStore", "sharedInstance", "defaultStore", "shared", NULL };
    static const char *byID[] = { "sectionInfoForSectionID:", "sectionInfoForSectionID", NULL };
    static const char *dicts[] = { "allSectionInfo", "sectionInfoById", "sectionInfos", NULL };
    for (int i = 0; stores[i]; i++) {
        Class c = objc_getClass(stores[i]);
        if (!c) continue;
        id store = nil;
        for (int j = 0; getters[j] && !store; j++) {
            store = aodGet0((id)c, getters[j]);
        }
        if (!store) continue;
        for (int j = 0; byID[j]; j++) {
            id r = aodGet1(store, byID[j], sid);
            if (r) {
                aodLog("sectionInfo via %s", stores[i]);
                return r;
            }
        }
        for (int j = 0; dicts[j]; j++) {
            id dict = aodGet0(store, dicts[j]);
            if ([dict isKindOfClass:objc_getClass("NSDictionary")]) {
                id r = ((id (*)(id, SEL, id))objc_msgSend)(dict, sel_registerName("objectForKey:"), sid);
                if (r) {
                    aodLog("sectionInfo via %s.%s", stores[i], dicts[j]);
                    return r;
                }
            }
        }
    }
    return nil;
}

static id aodSectionInfo(id self, SEL _cmd) {
    (void)_cmd;
    NSString *sid = aodGet0(self, "sectionID");
    id real = aodLookupSectionInfo(sid);
    if (real) return real;
    aodLog("fallback sid=%s", sid.length ? [sid UTF8String] : "(nil)");
    return aodMakeFake(sid);
}

static void aodInstall(void) {
    Class c = objc_getClass("BBBulletin");
    if (!c) {
        dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
        c = objc_getClass("BBBulletin");
    }
    if (!c) {
        aodLog("BBBulletin not loaded yet");
        return;
    }
    if (class_getInstanceMethod(c, sel_registerName("sectionInfo"))) {
        aodLog("sectionInfo already present");
        return;
    }
    BOOL ok = class_addMethod(c, sel_registerName("sectionInfo"), (IMP)aodSectionInfo, "@@:");
    aodLog("add sectionInfo ok=%d", ok);
}

__attribute__((constructor)) static void AODCompatCtor(void) {
    mkdir("/var/mobile/Library/AODCompat", 0755);
    aodLog("ctor");
    aodInstall();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        aodInstall();
    });
}

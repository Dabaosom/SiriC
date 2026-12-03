// AODCompat —— 给 iOS 17 的 BBBulletin 补回 -sectionInfo
// AODShortLook 只用到 [sectionInfo displayName]，iOS 17 里 BBBulletin 已无此方法，
// 直接发消息抛 NSInvalidArgumentException，把 SpringBoard 一起带走。
// 这里用 runtime 把方法补上：优先从 BulletinBoard 的 section store 取真实对象，
// 取不到就返回一个只带 displayName 的替身，保证不认识的选择子不会落到 nil 之外。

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
    if (fd >= 0) {
        struct timeval tv;
        gettimeofday(&tv, NULL);
        char head[64];
        int hn = snprintf(head, sizeof(head), "%ld.%03d ", (long)tv.tv_sec, (int)(tv.tv_usec / 1000));
        write(fd, head, hn);
        write(fd, buf, (size_t)n);
        write(fd, "\n", 1);
        close(fd);
    }
}

@interface AODFakeSectionInfo : NSObject
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *sectionID;
@end

@implementation AODFakeSectionInfo
@end

static id aodCall0(id obj, const char *name) {
    SEL s = sel_registerName(name);
    if ([obj respondsToSelector:s]) return ((id (*)(id, SEL))objc_msgSend)(obj, s);
    return nil;
}

static id aodCall1(id obj, const char *name, id arg) {
    SEL s = sel_registerName(name);
    if ([obj respondsToSelector:s]) return ((id (*)(id, SEL, id))objc_msgSend)(obj, s, arg);
    return nil;
}

static id aodLookupSectionInfo(NSString *sid) {
    if (sid.length == 0) return nil;
    static const char *stores[] = { "BBSectionInfoStore", "BLTSectionInfoList", "BBSectionInfoStore", NULL };
    static const char *getters[] = { "sharedStore", "sharedInstance", "defaultStore", "shared", NULL };
    static const char *byID[] = { "sectionInfoForSectionID:", "sectionInfoForSectionID", "sectionInfoForSectionID:createIfNecessary:", NULL };
    static const char *dicts[] = { "allSectionInfo", "sectionInfoById", "sectionInfos", NULL };
    for (int i = 0; stores[i]; i++) {
        Class c = objc_getClass(stores[i]);
        if (!c) continue;
        id store = nil;
        for (int j = 0; getters[j] && !store; j++) {
            SEL s = sel_registerName(getters[j]);
            if ([c respondsToSelector:s]) store = ((id (*)(id, SEL))objc_msgSend)(c, s);
        }
        if (!store) continue;
        for (int j = 0; byID[j]; j++) {
            id r = aodCall1(store, byID[j], sid);
            if (r) {
                aodLog("sectionInfo via %s -> %s", stores[i], class_getName([r class]));
                return r;
            }
        }
        for (int j = 0; dicts[j]; j++) {
            id dict = aodCall0(store, dicts[j]);
            if ([dict isKindOfClass:[NSDictionary class]]) {
                id r = dict[sid];
                if (r) {
                    aodLog("sectionInfo via %s.%s -> %s", stores[i], dicts[j], class_getName([r class]));
                    return r;
                }
            }
        }
    }
    return nil;
}

static id aodSectionInfo(id self, SEL _cmd) {
    NSString *sid = nil;
    SEL s = sel_registerName("sectionID");
    if ([self respondsToSelector:s]) sid = ((id (*)(id, SEL))objc_msgSend)(self, s);
    id real = aodLookupSectionInfo(sid);
    if (real) return real;
    AODFakeSectionInfo *f = [AODFakeSectionInfo new];
    f.displayName = sid.length ? sid : @"通知";
    f.sectionID = sid;
    aodLog("sectionInfo fallback sid=%s", sid.length ? [sid UTF8String] : "(nil)");
    return f;
}

static void aodInstall(void) {
    Class c = objc_getClass("BBBulletin");
    if (!c) {
        dlopen("/System/Library/PrivateFrameworks/BulletinBoard.framework/BulletinBoard", RTLD_LAZY);
        c = objc_getClass("BBBulletin");
    }
    if (!c) {
        aodLog("BBBulletin not loaded, will retry");
        return;
    }
    if (class_getInstanceMethod(c, sel_registerName("sectionInfo"))) {
        aodLog("BBBulletin already has sectionInfo, skip");
        return;
    }
    BOOL ok = class_addMethod(c, sel_registerName("sectionInfo"), (IMP)aodSectionInfo, "@@:");
    aodLog("add -[BBBulletin sectionInfo] ok=%d", ok);
}

__attribute__((constructor)) static void AODCompatCtor(void) {
    mkdir("/var/mobile/Library/AODCompat", 0755);
    aodInstall();
    // BulletinBoard 可能懒加载，1 秒后补一次
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        aodInstall();
    });
}

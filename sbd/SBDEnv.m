//
//  SBDEnv.m —— sbd 侧的系统状态采样（0.5.4）
//
//  为什么放这里：电量、充电、低电量模式、蓝牙、静音、耳机这六项原来在 SpringBoard
//  里读，但它们要碰 battery/AVSystemController/BluetoothManager 这类单例，第一次读
//  就把 SpringBoard 主线程卡死（实测整机黑屏，日志停在 thread enter 之后）。
//
//  sbd 是独立 daemon，这些读崩了最多是它自己重启一次，界面完全不受影响。
//  SpringBoard 只保留它独有的四件事：锁屏、屏幕亮灭、前台 App、通知 hook。
//
//  0.5.4 改动：
//  1) 蓝牙原来只读 com.apple.bluetooth 的 Enabled，daemon 里读不到（bt=-1）。
//     改成三条路依次试：BluetoothManager 单例 powerState → SystemConfiguration 的
//     com.apple.Bluetooth.plist → CFPreferences。
//  2) 耳机原来用 valueForKey:@"audioRoute"，iOS 17 上这个 key 不返回字符串，
//     KVC 直接抛异常（hp=-1）。改成 getActiveCategoryVolume:andName: 取路由名，
//     取不到再退到 AVAudioSession.currentRoute 的 outputs.portType。
//  3) 蓝牙和耳机这两项的首次初始化可能阻塞（要建 XPC 连接），所以从 5 秒主轮询
//     线程里拆出来，单独一个 aux 线程跑。它卡住只影响这两项，电量/充电/低电量/
//     静音四类事件照常派发。
//
//  触发路径和原来一样：这里读出变化就直接调 SBDJobsEvent2 本地派发，不用走 socket。
//

#import <Foundation/Foundation.h>
#import "SBDJobs.h"

#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>

#include <objc/runtime.h>
#include <objc/message.h>
#include <pthread.h>
#include <unistd.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

static volatile int g_envRun = 0;

static void envLog(const char *fmt, ...) {
    const char *home = getenv("HOME");
    char path[512];
    snprintf(path, sizeof path, "%s/Library/SiriBridge/sbd.log", home ? home : "/var/mobile");
    FILE *f = fopen(path, "a");
    if (!f) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(f, fmt, ap);
    va_end(ap);
    fputc('\n', f);
    fclose(f);
}

// 电量（0-100）与是否在充电。IOKit 的电源快照，不依赖 UIKit，daemon 里可用。
// 返回 1=充电/满、0=未充电、-1=读不到；pct 通过出参带回，-1 表示读不到。
static int envBattery(int *outPct) {
    if (outPct) *outPct = -1;
    CFTypeRef blob = IOPSCopyPowerSourcesInfo();
    if (!blob) return -1;

    int pct = -1, charging = -1;
    CFArrayRef list = IOPSCopyPowerSourcesList(blob);
    if (list) {
        CFIndex n = CFArrayGetCount(list);
        for (CFIndex i = 0; i < n; i++) {
            CFTypeRef ps = CFArrayGetValueAtIndex(list, i);
            CFDictionaryRef d = IOPSGetPowerSourceDescription(blob, ps);
            if (!d) continue;

            CFNumberRef cap = (CFNumberRef)CFDictionaryGetValue(d, CFSTR(kIOPSCurrentCapacityKey));
            CFNumberRef mx = (CFNumberRef)CFDictionaryGetValue(d, CFSTR(kIOPSMaxCapacityKey));
            int c = 0, m = 0;
            if (cap) CFNumberGetValue(cap, kCFNumberIntType, &c);
            if (mx) CFNumberGetValue(mx, kCFNumberIntType, &m);
            if (m > 0 && pct < 0) pct = (int)((double)c * 100.0 / (double)m + 0.5);

            CFStringRef st = (CFStringRef)CFDictionaryGetValue(d, CFSTR(kIOPSPowerSourceStateKey));
            if (st) {
                charging = (CFStringCompare(st, CFSTR(kIOPSACPowerValue), 0) == kCFCompareEqualTo) ? 1 : 0;
            }
            if (pct >= 0 && charging >= 0) break;
        }
        CFRelease(list);
    }
    CFRelease(blob);

    if (outPct) *outPct = pct;
    return charging;
}

static int envLowPower(void) {
    return [[NSProcessInfo processInfo] isLowPowerModeEnabled] ? 1 : 0;
}

#pragma mark - 蓝牙

// 从 CFPreferences 读一个布尔。返回 -1 表示这个域/键不存在。
static int envPrefBool(CFStringRef domain, CFStringRef key) {
    CFStringRef v = CFPreferencesCopyValue(key, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost);
    if (!v) v = CFPreferencesCopyValue(key, domain, CFSTR("mobile"), kCFPreferencesAnyHost);
    if (!v) v = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!v) return -1;

    int on = -1;
    CFTypeID t = CFGetTypeID(v);
    if (t == CFBooleanGetTypeID()) {
        on = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    } else if (t == CFNumberGetTypeID()) {
        int x = 0;
        CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &x);
        on = x ? 1 : 0;
    } else if (t == CFStringGetTypeID()) {
        CFStringRef s = (CFStringRef)v;
        if (CFStringCompare(s, CFSTR("1"), 0) == kCFCompareEqualTo ||
            CFStringCompare(s, CFSTR("true"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) on = 1;
        else if (CFStringCompare(s, CFSTR("0"), 0) == kCFCompareEqualTo ||
                 CFStringCompare(s, CFSTR("false"), kCFCompareCaseInsensitive) == kCFCompareEqualTo) on = 0;
    }
    CFRelease(v);
    return on;
}

// 系统级蓝牙 plist（越狱设备上 root 可读）。键名在 15/16/17 之间变过，都试一遍。
static int envBtFromPlistFile(void) {
    const char *paths[] = {
        "/var/preferences/SystemConfiguration/com.apple.Bluetooth.plist",
        "/var/mobile/Library/Preferences/com.apple.Bluetooth.plist",
        "/var/mobile/Library/Preferences/com.apple.bluetooth.plist",
        "/var/preferences/com.apple.Bluetooth.plist",
        NULL
    };
    const char *keys[] = { "BluetoothPowerEnabled", "BluetoothPower", "Enabled", "PowerEnabled", NULL };

    for (int i = 0; paths[i]; i++) {
        FILE *f = fopen(paths[i], "rb");
        if (!f) continue;
        fclose(f);

        CFStringRef p = CFStringCreateWithCString(NULL, paths[i], kCFStringEncodingUTF8);
        if (!p) continue;
        CFURLRef url = CFURLCreateWithFileSystemPath(NULL, p, kCFURLPOSIXPathStyle, false);
        CFRelease(p);
        if (!url) continue;

        CFReadStreamRef rs = CFReadStreamCreateWithFile(NULL, url);
        CFRelease(url);
        if (!rs) continue;

        int result = -1;
        if (CFReadStreamOpen(rs)) {
            CFPropertyListRef pl = CFPropertyListCreateWithStream(NULL, rs, 0,
                                                                  kCFPropertyListImmutable, NULL, NULL);
            CFReadStreamClose(rs);
            if (pl) {
                if (CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
                    for (int k = 0; keys[k] && result < 0; k++) {
                        CFStringRef key = CFStringCreateWithCString(NULL, keys[k], kCFStringEncodingUTF8);
                        if (!key) continue;
                        CFTypeRef v = CFDictionaryGetValue((CFDictionaryRef)pl, key);
                        if (v) {
                            CFTypeID t = CFGetTypeID(v);
                            if (t == CFBooleanGetTypeID()) result = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
                            else if (t == CFNumberGetTypeID()) {
                                int x = 0;
                                CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &x);
                                result = x ? 1 : 0;
                            }
                        }
                        CFRelease(key);
                    }
                }
                CFRelease(pl);
            }
        } else {
            CFRelease(rs);
        }
        if (result >= 0) {
            envLog("ENV bt file hit=%s val=%d", paths[i], result);
            return result;
        }
    }
    return -1;
}

// BluetoothManager 单例。只在 aux 线程里调，卡住不影响主轮询。
static id envBtMgr(void) {
    static id inst = nil;
    static int tried = 0;
    if (!tried) {
        tried = 1;
        void *h = dlopen("/System/Library/PrivateFrameworks/BluetoothManager.framework/BluetoothManager", RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/CoreBluetooth.framework/CoreBluetooth", RTLD_LAZY);
        Class c = objc_getClass("BluetoothManager");
        if (c && [c respondsToSelector:sel_registerName("sharedInstance")]) {
            @try {
                inst = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedInstance"));
            } @catch (NSException *e) {
                inst = nil;
            }
        }
        envLog("ENV bt mgr %s", inst ? "ok" : "unavailable");
    }
    return inst;
}

// 蓝牙总开关。三条路：单例 → 系统 plist → 偏好域。
static int envBt(void) {
    id m = envBtMgr();
    if (m) {
        @try {
            if ([m respondsToSelector:sel_registerName("powerState")]) {
                // CBManagerState: 5=poweredOn 4=poweredOff 2=unsupported 3=unauthorized
                NSInteger ps = ((NSInteger (*)(id, SEL))objc_msgSend)(m, sel_registerName("powerState"));
                if (ps == 5) return 1;
                if (ps == 4) return 0;
            }
            if ([m respondsToSelector:sel_registerName("enabled")]) {
                BOOL e = ((BOOL (*)(id, SEL))objc_msgSend)(m, sel_registerName("enabled"));
                return e ? 1 : 0;
            }
            if ([m respondsToSelector:sel_registerName("isEnabled")]) {
                BOOL e = ((BOOL (*)(id, SEL))objc_msgSend)(m, sel_registerName("isEnabled"));
                return e ? 1 : 0;
            }
        } @catch (NSException *e) {}
    }

    int v = envBtFromPlistFile();
    if (v >= 0) return v;

    CFStringRef domains[] = { CFSTR("com.apple.bluetooth"), CFSTR("com.apple.MobileBluetooth"),
                              CFSTR("com.apple.Bluetooth"), NULL };
    CFStringRef keys[] = { CFSTR("Enabled"), CFSTR("BluetoothPowerEnabled"), CFSTR("BluetoothPower"), NULL };
    for (int i = 0; domains[i]; i++) {
        for (int k = 0; keys[k]; k++) {
            int r = envPrefBool(domains[i], keys[k]);
            if (r >= 0) return r;
        }
    }
    return -1;
}

#pragma mark - 静音 / 耳机

// AVSystemController 只在 sbd 里碰。拿不到单例就返回 nil（当作未知，不触发），
// 一次进程生命周期里只试一次。
static id envAVCtl(void) {
    static id inst = nil;
    static int tried = 0;
    if (!tried) {
        tried = 1;
        void *h = dlopen("/System/Library/PrivateFrameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        Class c = objc_getClass("AVSystemController");
        if (c && [c respondsToSelector:sel_registerName("sharedAVSystemController")]) {
            @try {
                inst = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("sharedAVSystemController"));
            } @catch (NSException *e) {
                inst = nil;
            }
        }
        envLog("ENV avctl %s", inst ? "ok" : "unavailable");
    }
    return inst;
}

static int envSilent(void) {
    id ctl = envAVCtl();
    if (!ctl) return -1;
    @try {
        if ([ctl respondsToSelector:sel_registerName("silentMode")]) {
            BOOL s = ((BOOL (*)(id, SEL))objc_msgSend)(ctl, sel_registerName("silentMode"));
            return s ? 1 : 0;
        }
        id v = [ctl valueForKey:@"silentMode"];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue] ? 1 : 0;
    } @catch (NSException *e) {}
    return -1;
}

// 路由名里出现这些关键字就算「耳机在里面」
static int envRouteNameIsHeadphone(NSString *n) {
    if (![n isKindOfClass:[NSString class]] || [n length] == 0) return -1;
    NSArray *keys = @[ @"Headphone", @"Headset", @"Bluetooth", @"AirPod", @"Beats",
                       @"USBAudio", @"USB Audio", @"LineOut", @"Line Out" ];
    for (NSString *k in keys) {
        if ([n rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) return 1;
    }
    // 明确是外放/听筒
    if ([n rangeOfString:@"Speaker" options:NSCaseInsensitiveSearch].location != NSNotFound) return 0;
    if ([n rangeOfString:@"Receiver" options:NSCaseInsensitiveSearch].location != NSNotFound) return 0;
    return -1;
}

// 路一：AVSystemController 的 getActiveCategoryVolume:andName:，name 出参就是当前路由名。
// 这是原来 valueForKey:@"audioRoute" 的正确替代（那个 key 不返回字符串，KVC 直接抛）。
static int envHpViaAVCtl(void) {
    id ctl = envAVCtl();
    if (!ctl) return -1;
    if (![ctl respondsToSelector:sel_registerName("getActiveCategoryVolume:andName:")]) return -1;

    @try {
        float vol = 0.0f;
        id name = nil;
        BOOL ok = ((BOOL (*)(id, SEL, float *, id *))objc_msgSend)(
            ctl, sel_registerName("getActiveCategoryVolume:andName:"), &vol, &name);
        if (!ok) return -1;
        return envRouteNameIsHeadphone(name);
    } @catch (NSException *e) {}
    return -1;
}

// 路二：AVAudioSession 的 currentRoute.outputs.portType。
// 注意：daemon 里 session 没激活时 outputs 可能是空数组，那种情况返回 -1（未知），
// 不能当成「耳机拔出」，否则会误触发 headphone_out。
static int envHpViaSession(void) {
    static int tried = 0;
    static Class sessionCls = Nil;
    if (!tried) {
        tried = 1;
        void *h = dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY);
        sessionCls = objc_getClass("AVAudioSession");
        envLog("ENV avsession %s", sessionCls ? "ok" : "unavailable");
    }
    if (!sessionCls) return -1;

    @try {
        id s = ((id (*)(id, SEL))objc_msgSend)((id)sessionCls, sel_registerName("sharedInstance"));
        if (!s) return -1;
        id route = ((id (*)(id, SEL))objc_msgSend)(s, sel_registerName("currentRoute"));
        if (!route) return -1;
        id outs = ((id (*)(id, SEL))objc_msgSend)(route, sel_registerName("outputs"));
        if (![outs isKindOfClass:[NSArray class]]) return -1;
        if ([outs count] == 0) return -1;

        int sawOther = 0;
        for (id port in outs) {
            id pt = ((id (*)(id, SEL))objc_msgSend)(port, sel_registerName("portType"));
            int r = envRouteNameIsHeadphone(pt);
            if (r == 1) return 1;
            if (r == 0) sawOther = 1;
        }
        return sawOther ? 0 : -1;
    } @catch (NSException *e) {}
    return -1;
}

static int envHeadphone(void) {
    int v = envHpViaAVCtl();
    if (v >= 0) return v;
    return envHpViaSession();
}

#pragma mark - 线程

// 主轮询：电量 / 充电 / 低电量 / 静音（都是轻量读，5 秒一次）
static void *envThread(void *p) {
    (void)p;
    int lastPct = -1, lastChg = -1, lastLpm = -1, lastSil = -1;
    envLog("ENV thread enter (5s)");

    while (g_envRun) {
        int pct = -1;
        int chg = envBattery(&pct);

        if (pct >= 0) {
            if (lastPct < 0) {
                lastPct = pct;
                envLog("ENV battery baseline=%d", pct);
            } else if (pct != lastPct) {
                lastPct = pct;
                SBDJobsEvent2("battery", NULL, pct);
            }
        }

        if (chg >= 0) {
            if (lastChg < 0) {
                lastChg = chg;
                envLog("ENV charge baseline=%d", chg);
            } else if (chg != lastChg) {
                lastChg = chg;
                SBDJobsEvent2(chg ? "charging" : "unplug", NULL, -1);
            }
        }

        int lpm = envLowPower();
        if (lastLpm < 0) lastLpm = lpm;
        else if (lpm != lastLpm) {
            lastLpm = lpm;
            SBDJobsEvent2(lpm ? "lowpower_on" : "lowpower_off", NULL, -1);
        }

        int sil = envSilent();
        if (sil >= 0) {
            if (lastSil < 0) {
                lastSil = sil;
                envLog("ENV silent baseline=%d", sil);
            } else if (sil != lastSil) {
                lastSil = sil;
                SBDJobsEvent2(sil ? "silent_on" : "silent_off", NULL, -1);
            }
        }

        usleep(5 * 1000 * 1000);
    }
    envLog("ENV thread exit");
    return NULL;
}

// 辅助轮询：蓝牙 / 耳机（要建私有单例，首次可能慢，8 秒一次，独立线程）
static void *envAuxThread(void *p) {
    (void)p;
    int lastBt = -1, lastHp = -1;
    int btReported = 0, hpReported = 0;
    envLog("ENV aux thread enter (8s)");

    while (g_envRun) {
        int bt = envBt();
        if (bt >= 0) {
            if (lastBt < 0) {
                lastBt = bt;
            } else if (bt != lastBt) {
                lastBt = bt;
                SBDJobsEvent2(bt ? "bt_on" : "bt_off", NULL, -1);
            }
        }
        if (!btReported) {
            btReported = 1;
            envLog("ENV bt probe=%d", bt);
        }

        int hp = envHeadphone();
        if (hp >= 0) {
            if (lastHp < 0) {
                lastHp = hp;
            } else if (hp != lastHp) {
                lastHp = hp;
                SBDJobsEvent2(hp ? "headphone_in" : "headphone_out", NULL, -1);
            }
        }
        if (!hpReported) {
            hpReported = 1;
            envLog("ENV hp probe=%d", hp);
        }

        // 两项都拿到值以后就不用每轮都打了
        static int done = 0;
        if (!done && btReported && hpReported) {
            done = 1;
            envLog("ENV aux baseline bt=%d hp=%d", bt, hp);
        }

        usleep(8 * 1000 * 1000);
    }
    envLog("ENV aux thread exit");
    return NULL;
}

static int envSpawn(void *(*fn)(void *), const char *tag) {
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&th, &at, fn, NULL);
    pthread_attr_destroy(&at);
    if (rc != 0) envLog("ENV %s thread fail rc=%d", tag, rc);
    return rc;
}

void SBDEnvStart(void) {
    if (__sync_lock_test_and_set(&g_envRun, 1)) return;
    envSpawn(envThread, "main");
    envSpawn(envAuxThread, "aux");
}

void SBDEnvStop(void) {
    g_envRun = 0;
}

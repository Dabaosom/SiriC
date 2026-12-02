//
//  SBDEnv.m —— sbd 侧的系统状态采样（1.8.181）
//
//  为什么放这里：电量、充电、低电量模式、蓝牙、静音、耳机这六项原来在 SpringBoard
//  里读，但它们要碰 battery/AVSystemController/BluetoothManager 这类单例，第一次读
//  就把 SpringBoard 主线程卡死（实测整机黑屏，日志停在 thread enter 之后）。
//
//  sbd 是独立 daemon，这些读崩了最多是它自己重启一次，界面完全不受影响。
//  SpringBoard 只保留它独有的四件事：锁屏、屏幕亮灭、前台 App、通知 hook。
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

// 蓝牙总开关：只读系统偏好，不去碰 BluetoothManager 单例
static int envBt(void) {
    CFStringRef v = CFPreferencesCopyValue(CFSTR("Enabled"),
                                           CFSTR("com.apple.bluetooth"),
                                           kCFPreferencesAnyUser,
                                           kCFPreferencesAnyHost);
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
        on = CFStringCompare((CFStringRef)v, CFSTR("1"), 0) == kCFCompareEqualTo ? 1 : 0;
    }
    CFRelease(v);
    return on;
}

// 静音拨片与音频路由：AVSystemController 只在 sbd 里碰。
// 拿不到单例就返回 -1（当作未知，不触发），一次进程生命周期里只试一次。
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
        id v = [ctl valueForKey:@"silentMode"];
        if ([v isKindOfClass:[NSNumber class]]) return [v boolValue] ? 1 : 0;
    } @catch (NSException *e) {}
    return -1;
}

static int envHeadphone(void) {
    id ctl = envAVCtl();
    if (!ctl) return -1;
    @try {
        id v = [ctl valueForKey:@"audioRoute"];
        if ([v isKindOfClass:[NSString class]])
            return (([v rangeOfString:@"Headphone"].location != NSNotFound) ||
                    ([v rangeOfString:@"Headset"].location != NSNotFound)) ? 1 : 0;
    } @catch (NSException *e) {}
    return -1;
}

static void *envThread(void *p) {
    (void)p;
    int lastPct = -1, lastChg = -1, lastLpm = -1, lastBt = -1, lastSil = -1, lastHp = -1;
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

        int bt = envBt();
        if (bt >= 0) {
            if (lastBt < 0) lastBt = bt;
            else if (bt != lastBt) {
                lastBt = bt;
                SBDJobsEvent2(bt ? "bt_on" : "bt_off", NULL, -1);
            }
        }

        int sil = envSilent();
        if (sil >= 0) {
            if (lastSil < 0) lastSil = sil;
            else if (sil != lastSil) {
                lastSil = sil;
                SBDJobsEvent2(sil ? "silent_on" : "silent_off", NULL, -1);
            }
        }

        int hp = envHeadphone();
        if (hp >= 0) {
            if (lastHp < 0) lastHp = hp;
            else if (hp != lastHp) {
                lastHp = hp;
                SBDJobsEvent2(hp ? "headphone_in" : "headphone_out", NULL, -1);
            }
        }

        static int firstRound = 1;
        if (firstRound) {
            firstRound = 0;
            // 六项都在这一行里，读不到的就是 -1，日志里一眼能看出哪项在这个进程里不可用
            envLog("ENV baseline pct=%d chg=%d lpm=%d bt=%d sil=%d hp=%d",
                   pct, chg, lpm, bt, sil, hp);
        }

        usleep(5 * 1000 * 1000);
    }
    envLog("ENV thread exit");
    return NULL;
}

void SBDEnvStart(void) {
    if (__sync_lock_test_and_set(&g_envRun, 1)) return;
    pthread_t th;
    pthread_attr_t at;
    pthread_attr_init(&at);
    pthread_attr_setdetachstate(&at, PTHREAD_CREATE_DETACHED);
    int rc = pthread_create(&th, &at, envThread, NULL);
    pthread_attr_destroy(&at);
    if (rc != 0) {
        g_envRun = 0;
        envLog("ENV thread fail rc=%d", rc);
    }
}

void SBDEnvStop(void) {
    g_envRun = 0;
}

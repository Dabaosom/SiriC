ARCHS = arm64e arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TOOL_NAME = sbd
sbd_FILES = SBDMain.m SBDJobs.m SBDEnv.m
sbd_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
sbd_FRAMEWORKS = Foundation IOKit
sbd_INSTALL_PATH = /usr/libexec
# 0.1.4：实测以 user/501 域拉起时进程被塞进应用容器，/var/mobile 下 7 个候选
# 全部被沙箱拒（sandbox_check 返回 1）。容器化无法在运行时摘掉，只能在构建期
# 签上 no-sandbox / no-container。设备上的 ldid 重签会把这枚 fat 二进制签死，
# 所以 entitlements 必须走 CI。
sbd_CODESIGN_FLAGS = -Sents.plist

include $(THEOS_MAKE_PATH)/tool.mk

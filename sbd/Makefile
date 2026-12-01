ARCHS = arm64e arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TOOL_NAME = sbd
sbd_FILES = SBDMain.m
sbd_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
sbd_FRAMEWORKS = Foundation
sbd_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tool.mk

TARGET := iphone:clang:latest:14.0
ARCHS = arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DSCatch
DSCatch_FILES = DSCatch.m
DSCatch_FRAMEWORKS = Foundation UIKit
DSCatch_CFLAGS = -fobjc-arc -Wno-deprecated-declarations

include $(THEOS)/makefiles/tweak.mk

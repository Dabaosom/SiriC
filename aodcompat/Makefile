ARCHS = arm64e arm64
TARGET = iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AODCompat
AODCompat_FILES = Tweak.x
AODCompat_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
AODCompat_FRAMEWORKS = Foundation UIKit

include $(THEOS_MAKE_PATH)/tweak.mk

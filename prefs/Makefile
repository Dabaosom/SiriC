ARCHS = arm64e arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = SiriBridgePrefs
SiriBridgePrefs_FILES = SBPrefRootListController.m SBTasksListController.m \
                        SBTaskEditorController.m SBInterfaceController.m SBPrefStore.m
SiriBridgePrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
SiriBridgePrefs_FRAMEWORKS = UIKit Foundation
# 只用 PSListController / PSSpecifier，链接期需要 Preferences
SiriBridgePrefs_PRIVATE_FRAMEWORKS = Preferences
SiriBridgePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

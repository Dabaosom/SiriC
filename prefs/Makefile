# 只出 arm64 单切片。
# 之前是 "arm64e arm64"，但当前 theos/clang 那条链打出来的 arm64e 切片
# cpusubtype=2，缺 0x80000002 的 ptrauth ABI 位，属"假 arm64e"。
# iOS 15+ 的 dyld 会优先挑这个切片按 arm64e ABI 装载，然后直接失败 ——
# 表现就是设置里点进去闪退，且 bundle 里的代码一行都不会执行。
# arm64e 进程加载 arm64 库是官方支持的回退，去掉假切片即可。
ARCHS = arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = SiriBridgePrefs
SiriBridgePrefs_FILES = SBPrefRootListController.m SBTasksListController.m \
                        SBTaskEditorController.m SBInterfaceController.m SBPrefStore.m \
                        SBPrefTrace.m
SiriBridgePrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
SiriBridgePrefs_FRAMEWORKS = UIKit Foundation
# 只用 PSListController / PSSpecifier，链接期需要 Preferences
SiriBridgePrefs_PRIVATE_FRAMEWORKS = Preferences
SiriBridgePrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk

# RootHide 硬性要求：PreferenceBundle 目录里必须有 .jbroot -> / 软链，
# 否则 Preferences 进程加载 bundle 失败，设置里那一行直接不出现、也不报错。
# 1.0.0/1.0.1 就是漏了这个链接，设置里一直空白。
before-package::
	@B="$(THEOS_STAGING_DIR)/Library/PreferenceBundles/$(BUNDLE_NAME).bundle"; \
	if [ -d "$$B" ]; then \
	  ln -sfn / "$$B/.jbroot"; \
	  ln -sfn /usr/lib/DynamicPatches/AutoPatches.dylib "$$B/$(BUNDLE_NAME).roothidepatch"; \
	  echo "roothide: links ok in $$B"; \
	else echo "roothide: WARN bundle dir missing $$B"; fi

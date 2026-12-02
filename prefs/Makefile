# 必须出真 arm64e（cpusubtype=0x80000002）。
# 设置进程 dlopen 时的错误原文是：
#   "mach-o file, but is an incompatible architecture (have 'arm64', need 'arm64e')"
# 也就是说 Preferences 不接受 arm64 回退，只认 arm64e。
# 而 Linux 上的 cctools 打出来的 arm64e 切片 cpusubtype=2，缺 ptrauth ABI 位，
# dyld 按 arm64e ABI 装载会立刻崩 —— 所以 prefs 改到 macOS runner 编译（见 build.yml）。
ARCHS = arm64e arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = SiriBridgePrefs
SiriBridgePrefs_FILES = SBPrefRootListController.m SBTasksListController.m \
                        SBTaskEditorController.m SBInterfaceController.m SBPrefStore.m \
                        SBPrefTrace.m SBPrefStyle.m
SiriBridgePrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
SiriBridgePrefs_FRAMEWORKS = UIKit Foundation
# 1.0.6 起界面改成 UIKit 自绘，代码里不再引用 PSListController / PSSpecifier，
# 因此不再链接私有的 Preferences.framework。macOS 构建机上没有这个私有 tbd，
# 继续链会直接报 "ld: framework 'Preferences' not found"。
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

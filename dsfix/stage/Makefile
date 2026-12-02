TARGET := iphone:clang:latest:14.0
ARCHS = arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DSStage17
DSStage17_FILES = 0DSStage.c
DSStage17_FRAMEWORKS = CoreFoundation
DSStage17_CFLAGS = -O2 -Wno-unused-parameter

include $(THEOS)/makefiles/tweak.mk

# 原包把 dylib 放在 /usr/lib/TweakInject/（RootHide 的注入目录），
# 这里把 Theos 默认产出的 DynamicLibraries 路径改过去，保持与已装 1.0.0 一致，
# 这样升级是覆盖同一个文件，不会出现两份 dylib 同时注入。
after-stage::
	@mkdir -p $(THEOS_STAGING_DIR)/usr/lib/TweakInject
	@if [ -f "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/DSStage17.dylib" ]; then \
		mv -f "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/DSStage17.dylib" \
		      "$(THEOS_STAGING_DIR)/usr/lib/TweakInject/0DSStage.dylib"; \
	fi
	@cp -f "$(THEOS_PROJECT_DIR)/DSStage17.plist" "$(THEOS_STAGING_DIR)/usr/lib/TweakInject/0DSStage.plist"
	@rm -f "$(THEOS_STAGING_DIR)/Library/MobileSubstrate/DynamicLibraries/DSStage17.plist"

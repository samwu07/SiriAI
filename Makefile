# Build with Theos as an alternative to build.sh:
#   make package THEOS_PACKAGE_SCHEME=rootless FINALPACKAGE=1
TARGET := iphone:clang:16.5:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = Siri assistantd assistant_service

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = SiriAI
SiriAI_FILES = SiriAI.m SAIConfig.m SAIClient.m
SiriAI_FRAMEWORKS = Foundation
SiriAI_CFLAGS = -fobjc-arc -Wno-unused-function

include $(THEOS_MAKE_PATH)/tweak.mk

TOOL_NAME = saircfg
saircfg_FILES = saircfg.m SAIConfig.m SAIClient.m
saircfg_FRAMEWORKS = Foundation
saircfg_CFLAGS = -fobjc-arc
saircfg_CODESIGN_FLAGS = -Ssaircfg.entitlements
include $(THEOS_MAKE_PATH)/tool.mk

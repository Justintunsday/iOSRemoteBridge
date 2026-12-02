THEOS_PACKAGE_SCHEME = rootless
TARGET = iphone:clang:latest:16.1
ARCHS = arm64
include $(THEOS)/makefiles/common.mk
TOOL_NAME = iosremotebridge-opencoded
iosremotebridge-opencoded_FILES = main.m ../common/IRBLocalPeer.m
iosremotebridge-opencoded_FRAMEWORKS = Foundation Network Security
iosremotebridge-opencoded_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-deprecated-declarations
iosremotebridge-opencoded_CODESIGN_FLAGS = -Sentitlements.plist
iosremotebridge-opencoded_INSTALL_PATH = /usr/bin
include $(THEOS_MAKE_PATH)/tool.mk

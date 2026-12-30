THEOS_PACKAGE_SCHEME ?= rootless
TARGET ?= iphone:clang:latest:16.1
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS ?= arm64e
else
ARCHS ?= arm64
endif
include $(THEOS)/makefiles/common.mk
TOOL_NAME = iosremotebridge-opencoded
iosremotebridge-opencoded_FILES = main.m ../common/IRBLocalPeer.m
iosremotebridge-opencoded_FRAMEWORKS = Foundation Network Security
iosremotebridge-opencoded_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-deprecated-declarations
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
iosremotebridge-opencoded_LDFLAGS += -weak-lroothide
endif
iosremotebridge-opencoded_CODESIGN_FLAGS = -Sentitlements.plist
iosremotebridge-opencoded_INSTALL_PATH = /usr/bin
include $(THEOS_MAKE_PATH)/tool.mk


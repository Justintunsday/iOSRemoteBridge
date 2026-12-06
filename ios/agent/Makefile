THEOS_PACKAGE_SCHEME = rootless
TARGET = iphone:clang:latest:16.1
ARCHS = arm64 arm64e
include $(THEOS)/makefiles/common.mk
LIBRARY_NAME = IRBOpenCodeSpringBoard
IRBOpenCodeSpringBoard_FILES = Bridge.m ../capture/IRBCapture.m ../input/IRBInput.m ../common/IRBLocalPeer.m
IRBOpenCodeSpringBoard_FRAMEWORKS = UIKit Foundation CoreGraphics CoreVideo IOSurface CoreImage ImageIO
# Both libraries load in SpringBoard. Class names must be unique process-wide.
IRBOpenCodeSpringBoard_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-deprecated-declarations \
	-DIRBCapture=IRBOpenCodeCapture -DIRBInput=IRBOpenCodeInput -DIRBLocalPeer=IRBOpenCodeLocalPeer
IRBOpenCodeSpringBoard_INSTALL_PATH = /Library/MobileSubstrate/DynamicLibraries
include $(THEOS_MAKE_PATH)/library.mk

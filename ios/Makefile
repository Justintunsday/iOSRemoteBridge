THEOS_PACKAGE_SCHEME ?= rootless
TARGET ?= iphone:clang:latest:16.1
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS ?= arm64e
else
ARCHS ?= arm64
endif
include $(THEOS)/makefiles/common.mk
SUBPROJECTS = daemon agent
include $(THEOS_MAKE_PATH)/aggregate.mk

# Optional Python client, shared by desktop OpenCode and Python 3.9 on iOS.
# A fixed source inventory excludes tests, caches and private pairing files.
IRB_AUTOMATION_FILES = __init__.py __main__.py client.py paths.py protocol.py mcp_tools.py mcp_stdio.py mcp_server.py opencode.py
IRB_PACKAGE_LIB = $(THEOS_STAGING_DIR)/usr/lib/iosremotebridge-opencode
IRB_SKILL_FILES = SKILL.md references/backend.md
IRB_LAUNCHD_PLIST = $(THEOS_STAGING_DIR)/Library/LaunchDaemons/io.github.justintunsday.iosremotebridge.opencode.plist
after-stage::
	mkdir -p "$(IRB_PACKAGE_LIB)/automation" "$(IRB_PACKAGE_LIB)/skills/mobile-use/references"
	set -e; for file in $(IRB_AUTOMATION_FILES); do install -m 0644 "$(THEOS_PROJECT_DIR)/../automation/$$file" "$(IRB_PACKAGE_LIB)/automation/"; done
	set -e; for file in $(IRB_SKILL_FILES); do install -m 0644 "$(THEOS_PROJECT_DIR)/../skills/mobile-use/$$file" "$(IRB_PACKAGE_LIB)/skills/mobile-use/$$file"; done
ifeq ($(THEOS_PACKAGE_SCHEME),rootless)
	sed -i.bak 's|<string>/usr/bin/iosremotebridge-opencoded</string>|<string>/var/jb/usr/bin/iosremotebridge-opencoded</string>|' "$(IRB_LAUNCHD_PLIST)" && rm -f "$(IRB_LAUNCHD_PLIST).bak"
endif
	chmod 0755 "$(THEOS_STAGING_DIR)/DEBIAN/postinst" "$(THEOS_STAGING_DIR)/DEBIAN/prerm" 2>/dev/null || true


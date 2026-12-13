TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TOOL_NAME = rewind17helper
rewind17helper_FILES = main.c
rewind17helper_INSTALL_PATH = /usr/libexec
rewind17helper_CFLAGS = -Wno-unused-result -Wno-error
rewind17helper_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk

internal-stage::
	$(ECHO_NOTHING)chmod 4755 "$(THEOS_STAGING_DIR)/usr/libexec/rewind17helper"$(ECHO_END)

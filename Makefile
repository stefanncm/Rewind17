TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME ?= roothide

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += rewind17app rewind17helper
include $(THEOS_MAKE_PATH)/aggregate.mk

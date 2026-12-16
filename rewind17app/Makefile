TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = rewind17
rewind17_FILES = main.m RWCore.m RWUI.m RWZip.c miniz/miniz.c miniz/miniz_tdef.c miniz/miniz_tinfl.c miniz/miniz_zip.c
rewind17_FRAMEWORKS = UIKit Foundation UniformTypeIdentifiers
rewind17_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Wno-error
rewind17_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/application.mk

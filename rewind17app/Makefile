TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = Rewind17
Rewind17_FILES = main.m RWCore.m RWUI.m RWZip.c miniz/miniz.c miniz/miniz_tdef.c miniz/miniz_tinfl.c miniz/miniz_zip.c
Rewind17_FRAMEWORKS = UIKit Foundation UniformTypeIdentifiers
Rewind17_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function -Wno-error
Rewind17_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/application.mk

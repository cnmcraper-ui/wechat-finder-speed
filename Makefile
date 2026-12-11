ARCHS = arm64 arm64e
TARGET := iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FinderSpeed

FinderSpeed_FILES = Tweak.x
FinderSpeed_CFLAGS = -fobjc-arc -O2
FinderSpeed_FRAMEWORKS = UIKit AVFoundation

include $(THEOS_MAKE_PATH)/tweak.mk

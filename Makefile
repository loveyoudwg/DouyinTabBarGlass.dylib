TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = DouyinTabBarGlass
DouyinTabBarGlass_FILES = Tweak.m
DouyinTabBarGlass_CFLAGS = -fobjc-arc -Wno-unused-function -Wno-deprecated-declarations
DouyinTabBarGlass_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore

include $(THEOS_MAKE_PATH)/tweak.mk

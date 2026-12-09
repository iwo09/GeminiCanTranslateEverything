TARGET := iphone:clang:latest:14.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GeminiTranslate
GeminiTranslate_FILES = Tweak.x
GeminiTranslate_CFLAGS = -fobjc-arc
GeminiTranslate_FRAMEWORKS = UIKit Foundation

include $(THEOS_MAKE_PATH)/tweak.mk

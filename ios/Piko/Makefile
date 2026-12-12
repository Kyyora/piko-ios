# Piko for iOS: a Theos tweak next to NeoFreeBird. The rules are the shared Rust
# core (../../core, built as a static library by ../build-ios.sh); the settings,
# settings screen and strings are generated from the Android sources
# (scripts/gen-platforms.py → generated/, layout/).
ARCHS = arm64
TARGET := iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES = Twitter
include $(THEOS)/makefiles/common.mk

CORE_DIR = ../../core
CORE_LIB = $(CORE_DIR)/target/aarch64-apple-ios/release/libpiko_core.a

TWEAK_NAME = Piko
Piko_FILES = PikoHook.m PikoSideload.x vendor/fishhook/fishhook.c Tweak.x PikoVoice.x PikoMenu.x PikoPostMenu.m PikoShareSheet.m PikoMetrics.m PikoActionBar.x PikoTabs.x PikoSource.x PikoSwitches.x PikoReader.m PikoAdvancedSearch.x PikoMuteSelection.x PikoMediaLinks.x PikoLoginToken.x PikoFlags.x PikoDownloadButton.x PikoLazyFlex.m PikoBuildID.m PikoBridge.m PikoLookup.m PikoHiddenLog.m PikoSettingsViewController.m PikoCountryList.m PikoCountryPickerViewController.m PikoNFB.m PikoSettingsEntry.m PikoBackup.m PikoUpdates.m PikoFonts.x PikoProfileInfo.x PikoSpeed.x PikoMediaRows.x PikoMediaSwipe.x PikoAlbum.m PikoVoicePost.m PikoFeatureFlags.m PikoObjectBrowser.m PikoDeletedPage.m generated/PikoSettings.gen.m
Piko_CFLAGS = -fobjc-arc -I$(CORE_DIR)/include -Igenerated -Wno-deprecated-declarations -Wno-unused-function
Piko_LDFLAGS = $(CORE_LIB) -lsqlite3 -Wl,-ignore_auto_link
PIKO_VERSION ?= $(shell sed -n 's/^Version: //p' control)
Piko_CFLAGS += -DPIKO_VERSION=\"$(PIKO_VERSION)\"
Piko_FRAMEWORKS = UIKit Foundation Security CoreGraphics WebKit QuartzCore UniformTypeIdentifiers AVFoundation AVKit ImageIO Photos CoreMedia CoreVideo
ifeq ($(PIKO_DEV),1)
Piko_FILES += PikoDevLogin.m PikoViewProbe.m
Piko_FRAMEWORKS += ImageIO
Piko_CFLAGS += -DPIKO_DEV
ifdef PIKO_BUILD_ID
Piko_CFLAGS += -DPIKO_BUILD_ID=\"$(PIKO_BUILD_ID)\"
endif
endif
# Speed probe (ios/probe/run.sh): the same timing code as the baseline's stand-in dylib.
ifeq ($(PIKO_PROBE),1)
Piko_FILES += PikoProbe.m
Piko_CFLAGS += -DPIKO_PROBE_LABEL=\"piko\"
endif
ifeq ($(PIKO_SELFTEST),1)
Piko_CFLAGS += -DPIKO_SELFTEST
endif

include $(THEOS_MAKE_PATH)/tweak.mk

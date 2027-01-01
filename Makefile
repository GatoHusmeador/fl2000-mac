# Needs: Xcode command line tools, libusb (brew install libusb)
BREW ?= /opt/homebrew
INC = -I$(BREW)/include/libusb-1.0
LIBS = -L$(BREW)/lib -lusb-1.0
FW = -framework Foundation -framework CoreGraphics -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo -framework Metal -framework IOKit -framework DiskArbitration
APP = FL2000Display.app

all: usbdisplay $(APP) tools/probe tools/i2c_id tools/nightshade_status tools/movewin tools/gpustress

engine.o: engine.m engine.h
	clang -c -fobjc-arc -O2 -Wall $(INC) engine.m -o $@

usbdisplay: cli.m engine.o
	clang -fobjc-arc -O2 -Wall $(INC) cli.m engine.o $(LIBS) $(FW) -o $@

# Menu-bar app: libusb is copied into the bundle so it runs without Homebrew.
$(APP): app/main.m app/logtrim.h app/Info.plist app/icons/AppIcon.icns $(wildcard app/icons/menu-*.png) engine.o engine.h
	rm -rf $(APP) && mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Frameworks $(APP)/Contents/Resources
	clang -fobjc-arc -O2 -Wall $(INC) app/main.m engine.o $(LIBS) $(FW) -framework AppKit -framework ServiceManagement -o $(APP)/Contents/MacOS/FL2000Display
	cp app/Info.plist $(APP)/Contents/Info.plist
	/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $$(git rev-parse --short HEAD 2>/dev/null || echo unknown)$$(git diff --quiet HEAD 2>/dev/null || echo -dirty)" $(APP)/Contents/Info.plist
	cp app/icons/AppIcon.icns app/icons/menu-*.png $(APP)/Contents/Resources/
	cp LICENSE $(APP)/Contents/Resources/LICENSE.txt
	cp $(BREW)/opt/libusb/COPYING $(APP)/Contents/Resources/libusb-LICENSE.txt
	cp $$(readlink -f $(BREW)/lib/libusb-1.0.dylib) $(APP)/Contents/Frameworks/libusb-1.0.0.dylib
	install_name_tool -id @rpath/libusb-1.0.0.dylib $(APP)/Contents/Frameworks/libusb-1.0.0.dylib
	install_name_tool -change $$(otool -L $(APP)/Contents/MacOS/FL2000Display | awk '/libusb/{print $$1}') @rpath/libusb-1.0.0.dylib $(APP)/Contents/MacOS/FL2000Display
	install_name_tool -add_rpath @executable_path/../Frameworks $(APP)/Contents/MacOS/FL2000Display
	codesign --force --deep --sign - --identifier com.gatohusmeador.fl2000display $(APP)

# A copy for testing that macOS treats as a different app: its own name and bundle identifier, so Screen Recording
# permission for it does not mix with the installed FL2000 Display. Never release this one.
TESTAPP = FL2000 Display - Test Build.app
test-app: $(APP)
	rm -rf "$(TESTAPP)" && cp -R $(APP) "$(TESTAPP)"
	/usr/libexec/PlistBuddy -c "Set :CFBundleName FL2000 Display - Test Build" -c "Set :CFBundleDisplayName FL2000 Display - Test Build" -c "Set :CFBundleIdentifier com.gatohusmeador.fl2000display.test" "$(TESTAPP)/Contents/Info.plist"
	codesign --force --deep --sign - --identifier com.gatohusmeador.fl2000display.test "$(TESTAPP)"

# The zip attached to a release. The in-app updater only accepts an app named "FL2000 Display.app" inside it, with the
# same bundle identifier and a newer version, so the zip is unpacked and checked for that here.
VERSION = $(shell /usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" app/Info.plist)
ZIP = FL2000-Display-$(VERSION)-macos-arm64.zip
release-zip: $(APP)
	rm -rf release "$(ZIP)" && mkdir -p release/stage release/check
	ditto $(APP) "release/stage/FL2000 Display.app"
	ditto -c -k --keepParent "release/stage/FL2000 Display.app" "$(ZIP)"
	ditto -x -k "$(ZIP)" release/check
	test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' 'release/check/FL2000 Display.app/Contents/Info.plist')" = com.gatohusmeador.fl2000display
	test "$$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' 'release/check/FL2000 Display.app/Contents/Info.plist')" = "$(VERSION)"
	codesign --verify --deep --strict "release/check/FL2000 Display.app"
	rm -rf release
	@echo "release-zip: $(ZIP) OK"

tools/probe: tools/probe.c
	clang -O2 -Wall $(INC) $< $(LIBS) -o $@

tools/i2c_id: tools/i2c_id.c
	clang -O2 -Wall $(INC) $< $(LIBS) -o $@

tools/gpustress: tools/gpustress.m
	clang -fobjc-arc -O2 $< -framework Metal -framework Foundation -o $@

tools/gpucomp_test: tools/gpucomp_test.m engine.m
	clang -fobjc-arc -O2 -w $(INC) $< $(LIBS) $(FW) -o $@

# Needs a Mac with a GPU, no adapter: checks the GPU compression against the CPU encoder.
gpu-test: tools/gpucomp_test
	tools/gpucomp_test

tools/movewin: tools/movewin.m
	clang -fobjc-arc -O2 $< -framework Cocoa -o $@

tools/nightshade_status: tools/nightshade_status.m
	clang -fobjc-arc -O2 $< -framework Foundation -o $@

clean:
	rm -rf usbdisplay engine.o $(APP) "$(TESTAPP)" release FL2000-Display-*.zip tools/probe tools/i2c_id tools/nightshade_status tools/gpucomp_test tests/unit_test

# Quick gate before a release (see TESTING.md): builds with warnings as errors,
# and refuses test switches in the release code.
tests/unit_test: tests/unit_test.m engine.m app/version.h app/logtrim.h
	clang -fobjc-arc -O2 -w $(INC) tests/unit_test.m $(LIBS) $(FW) -o $@

# No adapter, no GPU: version comparison, modes from an EDID, the order of the weak-link steps, the compressed
# stream, log trimming and the stall counters.
unit-test: tests/unit_test
	tests/unit_test

check: engine.o usbdisplay
	clang -c -fobjc-arc -O2 -Wall -Werror $(INC) engine.m -o /dev/null
	clang -fobjc-arc -O2 -Wall -Werror $(INC) -fsyntax-only cli.m
	clang -fobjc-arc -O2 -Wall -Werror $(INC) -I. -fsyntax-only app/main.m
	$(MAKE) unit-test
	@if grep -n 'getenv("FL_' engine.m cli.m; then echo "check: test switches found in release code"; exit 1; fi
	@if [ -f tools/private-words.txt ] && git grep -n -i -f tools/private-words.txt -- . ':!tools/private-words.txt' ; then echo "check: a private word is in a tracked file"; exit 1; fi
	@tools/check-content.sh
	@echo "check: OK"

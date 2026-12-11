# Needs: Xcode command line tools, libusb (brew install libusb)
BREW ?= /opt/homebrew
CFLAGS = -fobjc-arc -O2 -Wall -I$(BREW)/include/libusb-1.0
FRAMEWORKS = -framework Foundation -framework CoreGraphics -framework ScreenCaptureKit -framework CoreMedia -framework CoreVideo

all: usbdisplay tools/probe tools/i2c_id tools/nightshade_status

usbdisplay: usbdisplay.m
	clang $(CFLAGS) usbdisplay.m -L$(BREW)/lib -lusb-1.0 $(FRAMEWORKS) -o $@

tools/probe: tools/probe.c
	clang -O2 -Wall -I$(BREW)/include/libusb-1.0 $< -L$(BREW)/lib -lusb-1.0 -o $@

tools/i2c_id: tools/i2c_id.c
	clang -O2 -Wall -I$(BREW)/include/libusb-1.0 $< -L$(BREW)/lib -lusb-1.0 -o $@

tools/nightshade_status: tools/nightshade_status.m
	clang -fobjc-arc -O2 $< -framework Foundation -o $@

clean:
	rm -f usbdisplay tools/probe tools/i2c_id tools/nightshade_status

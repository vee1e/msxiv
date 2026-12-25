CC         = clang
OBJCFLAGS  = -O3 -flto -fvisibility=hidden -Wall -Wextra -fobjc-arc
LDFLAGS    = -Wl,-dead_strip
FRAMEWORKS = -framework Cocoa -framework CoreImage -framework QuartzCore -framework ImageIO -framework CoreGraphics
PREFIX    ?= $(HOME)/.local
APPDIR    ?= $(HOME)/Applications/msxiv.app

all: msxiv

msxiv: msxiv.m
	$(CC) $(OBJCFLAGS) msxiv.m $(LDFLAGS) $(FRAMEWORKS) -o msxiv
	strip -x msxiv

app: msxiv Info.plist assets/AppIcon.icns
	mkdir -p $(APPDIR)/Contents/MacOS $(APPDIR)/Contents/Resources
	cp -f msxiv $(APPDIR)/Contents/MacOS/msxiv
	cp -f Info.plist $(APPDIR)/Contents/Info.plist
	cp -f assets/AppIcon.icns $(APPDIR)/Contents/Resources/AppIcon.icns
	chmod 755 $(APPDIR)/Contents/MacOS/msxiv
	codesign --force --deep --sign - $(APPDIR)

install: app
	mkdir -p $(PREFIX)/bin
	cp -f msxiv $(PREFIX)/bin/msxiv
	chmod 755 $(PREFIX)/bin/msxiv

clean:
	rm -f msxiv

.PHONY: all app install clean

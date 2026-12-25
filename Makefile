CC         = clang
OBJCFLAGS  = -O3 -Wall -Wextra -fobjc-arc
FRAMEWORKS = -framework Cocoa -framework CoreImage -framework QuartzCore -framework ImageIO -framework CoreGraphics
PREFIX    ?= $(HOME)/.local
APPDIR    ?= $(HOME)/Applications/msxiv.app

all: msxiv

msxiv: msxiv.m
	$(CC) $(OBJCFLAGS) msxiv.m $(FRAMEWORKS) -o msxiv

app: msxiv Info.plist
	mkdir -p $(APPDIR)/Contents/MacOS
	cp -f msxiv $(APPDIR)/Contents/MacOS/msxiv
	cp -f Info.plist $(APPDIR)/Contents/Info.plist
	chmod 755 $(APPDIR)/Contents/MacOS/msxiv
	codesign --force --deep --sign - $(APPDIR)

install: app
	mkdir -p $(PREFIX)/bin
	cp -f msxiv $(PREFIX)/bin/msxiv
	chmod 755 $(PREFIX)/bin/msxiv

clean:
	rm -f msxiv

.PHONY: all app install clean

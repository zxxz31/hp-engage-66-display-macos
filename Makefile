.PHONY: build app clean

build:
	clang -O2 -c src/Trigger6USB.c -o Trigger6USB.o
	swiftc -O -import-objc-header src/BridgingHeader.h src/main.swift src/TouchInput.swift Trigger6USB.o \
		-o HP66Display \
		-framework IOKit -framework CoreFoundation -framework CoreGraphics \
		-framework CoreMedia -framework CoreVideo -framework ScreenCaptureKit \
		-framework Foundation -framework Accelerate -framework ImageIO -framework UniformTypeIdentifiers

app: build
	rm -rf HP66Display.app
	mkdir -p HP66Display.app/Contents/MacOS
	cp HP66Display HP66Display.app/Contents/MacOS/HP66Display
	printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0"><dict><key>CFBundleExecutable</key><string>HP66Display</string><key>CFBundleIdentifier</key><string>com.local.hp66display</string><key>CFBundleName</key><string>HP66Display</string><key>CFBundlePackageType</key><string>APPL</string><key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string><key>LSUIElement</key><true/></dict></plist>\n' > HP66Display.app/Contents/Info.plist
	codesign --force --deep --sign - HP66Display.app

clean:
	rm -f Trigger6USB.o HP66Display
	rm -rf HP66Display.app

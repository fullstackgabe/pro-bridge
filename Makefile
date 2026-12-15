# SDL3 local, compilado com libusb (o do Homebrew não tem libusb e por isso
# não traz o driver dos controles de Switch 2), com patch para o macOS abrir o
# HID pelo sistema e usar libusb só na interface bulk. Ver `make sdl3`.
SDL_PREFIX := $(CURDIR)/third_party/sdl3
SDL_BRANCH := release-3.4.x
CFLAGS := -O2 -Wall -Wextra -std=c11 -I$(SDL_PREFIX)/include
LDFLAGS := -L$(SDL_PREFIX)/lib -Wl,-rpath,$(SDL_PREFIX)/lib -lSDL3 -lz

# ble.m: Switch 2 Pro Controller over Bluetooth LE. Info.plist goes into the binary: macOS asks for the
# Bluetooth permission by its usage description, and kills a process that has none.
pro-bridge: src/main.c src/ble.m src/ble.h Info.plist | $(SDL_PREFIX)/lib/libSDL3.dylib
	$(CC) $(CFLAGS) -c -o main.o src/main.c
	$(CC) -O2 -Wall -Wextra -fobjc-arc -c -o ble.o src/ble.m
	$(CC) -o $@ main.o ble.o $(LDFLAGS) -framework Foundation -framework CoreBluetooth -Wl,-sectcreate,__TEXT,__info_plist,Info.plist
	rm -f main.o ble.o
	codesign -f -s - --identifier com.fullstackgabe.pro-bridge $@

$(SDL_PREFIX)/lib/libSDL3.dylib: patches/sdl-switch2-macos-usb.patch
	rm -rf third_party/SDL-src
	git clone --depth 1 --branch $(SDL_BRANCH) https://github.com/libsdl-org/SDL.git third_party/SDL-src
	git -C third_party/SDL-src apply $(CURDIR)/patches/sdl-switch2-macos-usb.patch
	cmake -S third_party/SDL-src -B third_party/SDL-src/build -DCMAKE_BUILD_TYPE=Release \
		-DSDL_HIDAPI_LIBUSB=ON -DSDL_HIDAPI_LIBUSB_SHARED=OFF -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF \
		-DCMAKE_INSTALL_PREFIX=$(SDL_PREFIX) -DCMAKE_INSTALL_NAME_DIR=$(SDL_PREFIX)/lib
	cmake --build third_party/SDL-src/build -j8
	cmake --install third_party/SDL-src/build
	rm -rf third_party/SDL-src

sdl3: $(SDL_PREFIX)/lib/libSDL3.dylib

run: pro-bridge
	./pro-bridge

clean:
	rm -f pro-bridge

.PHONY: run clean sdl3

AGENT_LABEL := com.fullstackgabe.pro-bridge
AGENT_PLIST := $(HOME)/Library/LaunchAgents/$(AGENT_LABEL).plist

# Starts pro-bridge at login and restarts it if it exits.
install-agent: pro-bridge
	mkdir -p $(HOME)/Library/LaunchAgents
	sed -e 's|@BINARY@|$(CURDIR)/pro-bridge|' -e 's|@LOG@|$(HOME)/Library/Logs/pro-bridge.log|' -e 's|@LABEL@|$(AGENT_LABEL)|' launchd.plist.in > $(AGENT_PLIST)
	launchctl bootout gui/$$(id -u) $(AGENT_PLIST) 2>/dev/null || true
	launchctl bootstrap gui/$$(id -u) $(AGENT_PLIST)

uninstall-agent:
	launchctl bootout gui/$$(id -u) $(AGENT_PLIST) 2>/dev/null || true
	rm -f $(AGENT_PLIST)

.PHONY: install-agent uninstall-agent

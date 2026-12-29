APP := build/TV Remote.app
INSTALL_DIR ?= $(HOME)/Applications

.PHONY: app install run test ui-tour fake probe clean

app:
	./scripts/build-app.sh

install: app
	mkdir -p "$(INSTALL_DIR)"
	-pkill -x TVRemote
	rm -rf "$(INSTALL_DIR)/TV Remote.app"
	mv "$(APP)" "$(INSTALL_DIR)/"
	open "$(INSTALL_DIR)/TV Remote.app"
	@echo "Installed to $(INSTALL_DIR)/TV Remote.app"

run: app
	-pkill -x TVRemote
	open "$(APP)"

test:
	swift test --parallel

# Drives the built app through every screen and control against the pretend Apple TV.
ui-tour: app
	./scripts/ui-tour.sh

# A pretend Apple TV on this Mac, for working on the app without a real one.
fake:
	swift run fake-apple-tv

# Checks that the Apple TVs on your network answer. Shows nothing on the TVs.
probe: app
	"$(APP)/Contents/MacOS/TVRemote" --probe

clean:
	rm -rf .build build TVRemote.xcodeproj

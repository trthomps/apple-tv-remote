APP := build/TV Remote.app
# Everything but `install` uses a build with its own bundle ID, so that macOS never knows two
# copies of the installed app.
DEV_APP := build/TV Remote Dev.app
INSTALL_DIR ?= $(HOME)/Applications

.PHONY: app install run test ui-tour fake probe update-tour dmg release clean

app:
	./scripts/build-app.sh --dev

install:
	./scripts/build-app.sh
	mkdir -p "$(INSTALL_DIR)"
	-pkill -x TVRemote
	rm -rf "$(INSTALL_DIR)/TV Remote.app"
	mv "$(APP)" "$(INSTALL_DIR)/"
	open "$(INSTALL_DIR)/TV Remote.app"
	@echo "Installed to $(INSTALL_DIR)/TV Remote.app"

run: app
	-pkill -x TVRemote
	open "$(DEV_APP)"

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
	"$(DEV_APP)/Contents/MacOS/TVRemote" --probe

# Updates the development build from a feed on this Mac, clicking through it by itself.
# For clicking yourself: ./scripts/try-update.sh
update-tour:
	./scripts/try-update.sh --tour

# A disk image for other people's Macs. Sends the app to Apple to be notarized; see the script.
dmg:
	./scripts/make-dmg.sh

# Publishes a new version on GitHub, which installed copies then offer as an update.
release:
	./scripts/release.sh

clean:
	rm -rf .build build TVRemote.xcodeproj

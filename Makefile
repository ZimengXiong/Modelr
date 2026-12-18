DERIVED    := .derived
XCODEBUILD := xcodebuild -project Modelr.xcodeproj -scheme Modelr \
              -derivedDataPath $(DERIVED)

DEV_APP    := $(DERIVED)/Build/Products/Debug/Modelr.app
ENGINE     := ../Hunyuan3D-Swift

.PHONY: run install build release package test smoke gen clean vendor-engine cli

# Build (Debug) and launch the app
run: build
	open "$(DEV_APP)"

# Build (Debug) and install to /Applications so Spotlight/Raycast find it (symlinks are not
# indexed). Quits a running copy first so the new build is what opens.
install: build
	-osascript -e 'quit app id "com.zimeng.Modelr"'
	@sleep 1
	rm -rf /Applications/Modelr.app
	ditto "$(DEV_APP)" /Applications/Modelr.app
	mdimport /Applications/Modelr.app
	open /Applications/Modelr.app

# Headless CLI (hy3d) from the engine checkout; xcodebuild so MLX's Metal kernels are bundled.
cli:
	cd $(ENGINE) && xcodebuild -scheme hy3d -configuration Release \
		-destination 'platform=macOS,arch=arm64' -derivedDataPath .xcbuild build
	@echo "cli: $(ENGINE)/.xcbuild/Build/Products/Release/hy3d"

# Copy the engine sources into Packages/ (self-contained release tree, like upstream).
vendor-engine:
	rsync -a --delete $(ENGINE)/Sources/Hy3DMLX/ Packages/Hy3DMLX/Sources/Hy3DMLX/
	rsync -a --delete --exclude CXatlas $(ENGINE)/Sources/HunyuanPaintMLX/ Packages/HunyuanPaintMLX/Sources/HunyuanPaintMLX/

# Regenerate the Xcode project from project.yml
gen:
	xcodegen generate

build: gen
	$(XCODEBUILD) -configuration Debug CODE_SIGNING_ALLOWED=NO build

# Apple-silicon-only Release build (Float16 has no x86_64 slice)
release: gen
	$(XCODEBUILD) -configuration Release ARCHS=arm64 CODE_SIGNING_ALLOWED=YES build
	@echo "app: $(DERIVED)/Build/Products/Release/Modelr.app"

# Zip a signed Release app for distribution. `ditto` preserves the app bundle's
# metadata and resource forks, unlike a plain `zip` invocation.
package: release
	rm -rf dist
	mkdir -p dist
	ditto -c -k --sequesterRsrc --keepParent \
		$(DERIVED)/Build/Products/Release/Modelr.app dist/Modelr.zip

test: gen
	$(XCODEBUILD) CODE_SIGNING_ALLOWED=NO test

# Headless self-drive: onboarding -> import -> generate -> paint -> export -> screenshots
smoke: build
	MODELR_UI_SMOKE=1 MODELR_SMOKE_MODEL=small \
	MODELR_SMOKE_OUT=$(CURDIR)/docs/e2e/smoke-make \
	"$(DEV_APP)/Contents/MacOS/Modelr"

clean:
	rm -rf $(DERIVED)

DERIVED    := .derived
XCODEBUILD := xcodebuild -project Modelr.xcodeproj -scheme Modelr \
              -derivedDataPath $(DERIVED)

DEV_APP    := $(DERIVED)/Build/Products/Debug/Modelr Dev.app
ENGINE     := ../Hunyuan3D-Swift

.PHONY: run build release package test smoke gen clean vendor-engine cli

# Build (Debug = "Modelr Dev", bundle id com.zimeng.Modelr.dev, data in
# ~/Library/Application Support/Modelr-Dev) and launch it next to any installed Modelr.
run: build
	open "$(DEV_APP)"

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
	"$(DEV_APP)/Contents/MacOS/Modelr Dev"

clean:
	rm -rf $(DERIVED)

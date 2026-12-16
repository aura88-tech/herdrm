# Fork-only deploy settings (aura88-tech/herdrm). GNU make reads this file
# instead of Makefile, so `make <target>` picks these up and the upstream
# Makefile stays untouched. Don't include this file in PRs to upstream.
include Makefile

# AURA 88 TECH PTE. LTD. (paid team: 1-year provisioning profiles).
IOS_TEAM   ?= G7BJ4PL2D7
# The upstream ID (sb.moe.herdrm-ios) belongs to another team.
IOS_BUNDLE ?= com.aura88.herdrm-ios
# `xcrun devicectl list devices`
IOS_DEVICE ?= 00008140-001C658E3662801C

IOS_APP = build-ios/Build/Products/Debug-iphoneos/HerdrMobile.app

.PHONY: ios-device-build ios-install ios-run

# Debug build for the physical iPhone, signed with the fork's team.
ios-device-build: gen
	xcodebuild -project HerdrM.xcodeproj -scheme HerdrMobile -configuration Debug \
		-destination 'id=$(IOS_DEVICE)' -derivedDataPath build-ios \
		-skipPackagePluginValidation -allowProvisioningUpdates build \
		DEVELOPMENT_TEAM=$(IOS_TEAM) PRODUCT_BUNDLE_IDENTIFIER=$(IOS_BUNDLE)

ios-install: ios-device-build
	xcrun devicectl device install app --device $(IOS_DEVICE) $(IOS_APP)

# Build, install, launch.
ios-run: ios-install
	xcrun devicectl device process launch --terminate-existing \
		--device $(IOS_DEVICE) $(IOS_BUNDLE)

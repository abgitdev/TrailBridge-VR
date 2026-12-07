SHELL := /bin/zsh
.DEFAULT_GOAL := help

REPO_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))

.PHONY: help doctor doctor-runtime doctor-dxmt check test build app runtime-build runtime-test dxmt-verify dxmt-test opencomposite-build opencomposite-verify opencomposite-test release

help: ## Show the supported contributor commands.
	@awk 'BEGIN {FS = ":.*## "; print "TrailBridge VR contributor commands:"} /^[a-zA-Z0-9_-]+:.*## / {printf "  %-22s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

doctor: ## Check the core macOS and Swift development environment.
	@scripts/doctor.zsh --core

doctor-runtime: ## Check prerequisites for cross-building the OpenXR runtime.
	@scripts/doctor.zsh --runtime

doctor-dxmt: ## Check the complete Wine/DXMT development environment.
	@scripts/doctor.zsh --dxmt

check: ## Run the same repository and Swift checks used by CI.
	@scripts/check.zsh

test: ## Run all deterministic Swift tests.
	@swift test --package-path streamer

build: ## Build all native executables for Apple Silicon.
	@swift build -c release --arch arm64 --package-path streamer

app: build ## Run the management app from source.
	@swift run -c release --skip-build --arch arm64 --package-path streamer BasaltVR

runtime-build: ## Cross-build the Windows OpenXR runtime without running Wine.
	@cmake -S runtime --preset mingw-release
	@cmake --build runtime/build --parallel

runtime-test: ## Run the Wine loader and ABI smoke suite.
	@runtime/scripts/test-wine.zsh

dxmt-verify: ## Inspect built DXMT artifacts without requiring physical Metal access.
	@runtime/scripts/verify-dxmt-artifacts.zsh

dxmt-test: ## Run the complete pinned Wine/DXMT graphics suite.
	@runtime/scripts/test-dxmt.zsh

opencomposite-build: ## Build the bundled OpenComposite fork (Windows x64 DLL).
	@runtime/scripts/build-opencomposite-fork.zsh

opencomposite-verify: ## Inspect the built OpenComposite fork.
	@runtime/scripts/verify-opencomposite-artifacts.zsh

opencomposite-test: ## Load the built OpenComposite fork in Wine.
	@runtime/scripts/test-opencomposite.zsh

release: ## Build the TrailBridge VR DMG
	@packaging/build-dmg.zsh

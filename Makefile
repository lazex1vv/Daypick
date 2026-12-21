.PHONY: build install-local test test-native test-sync test-updates check-live live package release

build:
	bash macos/build.sh

install-local:
	bash macos/install-local.sh

test: test-native test-sync test-updates

test-native:
	bash macos/test-native.sh

test-sync:
	bash macos/test.sh

test-updates:
	bash macos/test-updates.sh

check-live:
	xcrun swift macos/Live/Launcher.swift --check

live:
	xcrun swift macos/Live/Launcher.swift

package:
	bash macos/package.sh local "$(VERSION)" "$(BUILD)"

release:
	bash macos/release.sh "$(VERSION)" "$(BUILD)"

.PHONY: test-package
test-package:
	bash macos/test-package.sh

.PHONY: package-windows release-windows test-windows check-windows
test-windows:
	python3 -B -m unittest windows.Native.Tests.test_package
	bash windows/Native/test.sh

check-windows:
	dotnet build windows/Native/Desktop/Daypick.csproj -c Release -r win-x64 --self-contained true
	python3 -B -c "from windows.package import verify_native, HERE; verify_native(HERE / 'Native/Desktop/bin/Release/net10.0-windows/win-x64')"

WINDOWS_ARGS = --version "$(VERSION)" --build "$(BUILD)"
release-windows:
	python3 windows/package.py --release $(WINDOWS_ARGS)

PACKAGE_WINDOWS = python3 windows/package.py $(WINDOWS_ARGS)
package-windows:
	$(PACKAGE_WINDOWS)

-include Makefile.local

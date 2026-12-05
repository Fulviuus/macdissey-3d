#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/settings-checks
swiftc -parse-as-library Sources/OdysseyMonitor/OdysseyDisplay.swift \
    Tests/OdysseyDisplayChecks/main.swift -o .build/settings-checks/OdysseyDisplayChecks
.build/settings-checks/OdysseyDisplayChecks
swiftc -parse-as-library Sources/OdysseyMenu/KeyboardShortcut.swift Sources/OdysseyMenu/HotKey.swift \
    Sources/OdysseyMenu/AppHotKeys.swift \
    Tests/AppSettingsChecks/main.swift -o .build/settings-checks/AppSettingsChecks
.build/settings-checks/AppSettingsChecks
swiftc -parse-as-library Sources/OdysseyMenu/KeyboardShortcut.swift \
    Sources/OdysseyMenu/SBSLayout.swift \
    Sources/OdysseyMenu/SettingsWindowController.swift Tests/SettingsLayoutChecks/main.swift \
    -o .build/settings-checks/SettingsLayoutChecks
.build/settings-checks/SettingsLayoutChecks .build/settings-checks/settings-layout.png
swiftc -parse-as-library Sources/OdysseyMenu/OutputDisplayState.swift \
    Tests/OutputDisplayStateChecks/main.swift -o .build/settings-checks/OutputDisplayStateChecks
.build/settings-checks/OutputDisplayStateChecks
swiftc -parse-as-library Sources/OdysseyMenu/OutputDisplayState.swift \
    Sources/OdysseyMenu/DisplayModeConfiguration.swift Tests/DisplayModeChecks/main.swift \
    -o .build/settings-checks/DisplayModeChecks
.build/settings-checks/DisplayModeChecks
swiftc -parse-as-library Sources/OdysseyMenu/DisplayFrameClock.swift \
    Tests/DisplayFrameChecks/main.swift -o .build/settings-checks/DisplayFrameChecks
.build/settings-checks/DisplayFrameChecks
swiftc -parse-as-library Sources/OdysseyMenu/AlertPresenter.swift \
    Tests/AlertLifecycleChecks/main.swift -o .build/settings-checks/AlertLifecycleChecks
python3 - <<'PY'
import subprocess
result = subprocess.run([".build/settings-checks/AlertLifecycleChecks"],
                        capture_output=True, text=True, timeout=10, check=True)
assert "PASS: Quit reaches" in result.stdout, result.stdout + result.stderr
print(result.stdout, end="")
PY

# The settings model has no GPU dependencies; compile it alone for the AppKit check.
swiftc -emit-library -emit-module -module-name OdysseyConversion \
    Sources/OdysseyConversion/StereoInput.swift \
    -emit-module-path .build/settings-checks/OdysseyConversion.swiftmodule \
    -o .build/settings-checks/libOdysseyConversion.dylib
swiftc -parse-as-library -I .build/settings-checks -L .build/settings-checks \
    -lOdysseyConversion -Xlinker -rpath -Xlinker "$PWD/.build/settings-checks" \
    Sources/OdysseyMenu/StereoURLCommand.swift \
    Tests/StereoURLCommandChecks/main.swift -o .build/settings-checks/StereoURLCommandChecks
.build/settings-checks/StereoURLCommandChecks
swiftc -parse-as-library -I .build/settings-checks -L .build/settings-checks \
    -lOdysseyConversion -Xlinker -rpath -Xlinker "$PWD/.build/settings-checks" \
    Sources/OdysseyMenu/StereoInputSettingsWindowController.swift \
    Tests/StereoSettingsLayoutChecks/main.swift -o .build/settings-checks/StereoSettingsLayoutChecks
.build/settings-checks/StereoSettingsLayoutChecks .build/settings-checks/stereo-settings.png

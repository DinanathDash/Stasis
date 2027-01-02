#!/bin/bash
set -e

app="./build/Build/Products/Debug/Stasis.app"
signing=()
if [[ -n ${STASIS_DEVELOPMENT_TEAM+x} ]]; then
    if [[ ! $STASIS_DEVELOPMENT_TEAM =~ ^[A-Z0-9]{10}$ ]]; then
        echo "STASIS_DEVELOPMENT_TEAM must be a ten-character Apple Team ID." >&2
        exit 1
    fi
    signing=("DEVELOPMENT_TEAM=$STASIS_DEVELOPMENT_TEAM" "CODE_SIGN_STYLE=Automatic" "CODE_SIGN_IDENTITY=Apple Development")
fi

echo "Building Stasis..."
xcodebuild -scheme stasis -configuration Debug -derivedDataPath ./build "${signing[@]}"

# Check the actual products before interrupting the installed copy. Ad hoc
# signatures can include the actions catalog but lack the team used by Shortcuts.
if [[ ${#signing[@]} -gt 0 ]]; then
    codesign --verify --deep --strict "$app"
    for product in "$app" \
        "$app/Contents/XPCServices/helper.xpc" \
        "$app/Contents/Library/LaunchServices/com.dinanathdash.stasis.charging-helper" \
        "$app/Contents/Frameworks/smc_power.framework"; do
        if ! codesign -dv "$product" 2>&1 | grep -Fxq "TeamIdentifier=$STASIS_DEVELOPMENT_TEAM"; then
            echo "Unexpected or missing signing team on $product. Installation stopped." >&2
            exit 1
        fi
    done
    metadata="$app/Contents/Resources/Metadata.appintents/extract.actionsdata"
    for action in GetBatteryStatusIntent StartCalibrationIntent; do
        if [[ $(plutil -extract "actions.$action.identifier" raw -o - "$metadata") != "$action" ]]; then
            echo "Missing $action metadata. Installation stopped." >&2
            exit 1
        fi
    done
fi

echo "Killing existing Stasis processes..."
pkill -f "stasis.app/Contents/MacOS/stasis" || true
# Alternatively, match the app name exactly:
pkill -x "stasis" || true
pkill -x "Stasis" || true
sleep 1

echo "Removing old Stasis from /Applications..."
rm -rf /Applications/Stasis.app

echo "Copying new Stasis to /Applications..."
cp -R "$app" /Applications/Stasis.app

echo "Registering app with Launch Services..."
xattr -cr /Applications/Stasis.app 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Stasis.app 2>/dev/null || true
sleep 1

echo "Launching new Stasis app..."
open /Applications/Stasis.app

echo "Done!"

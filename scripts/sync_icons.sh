#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="${SRCROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
ICONS_DIR="$REPO_ROOT/assets/icons"
ASSETS_DIR="$REPO_ROOT/Stasis/Assets.xcassets"

resolve_ictool() {
    if [ -n "${ICTOOL:-}" ]; then
        [ -x "$ICTOOL" ] && echo "$ICTOOL" && return 0
        return 1
    fi

    local candidates=()
    if command -v xcode-select >/dev/null 2>&1; then
        local dev_dir
        dev_dir="$(xcode-select -p 2>/dev/null || true)"
        if [ -n "$dev_dir" ]; then
            candidates+=("$dev_dir/../Applications/Icon Composer.app/Contents/Executables/ictool")
        fi
    fi
    candidates+=(
        "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"
        "/Applications/Icon Composer.app/Contents/Executables/ictool"
    )

    local candidate
    for candidate in "${candidates[@]}"; do
        if [ -x "$candidate" ]; then
            echo "$candidate"
            return 0
        fi
    done
    return 1
}

if ! ICTOOL_BIN="$(resolve_ictool)"; then
    echo "note: Icon Composer ictool not found; using committed imagesets."
    exit 0
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/stasis-icon-sync.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT

needs_sync() {
    local icon_dir="$1"
    local imageset_dir="$2"

    [ -d "$icon_dir" ] || return 1

    local req
    for req in Contents.json light-1x.png light-2x.png dark-1x.png dark-2x.png; do
        [ -f "$imageset_dir/$req" ] || return 0
    done

    if find "$icon_dir" -type f -newer "$imageset_dir/dark-2x.png" -print -quit | grep -q .; then
        return 0
    fi
    return 1
}

write_contents_json() {
    local dst_file="$1"
    cat > "$dst_file" <<'JSON'
{
  "images" : [
    {
      "filename" : "light-1x.png",
      "idiom" : "universal",
      "scale" : "1x"
    },
    {
      "filename" : "light-2x.png",
      "idiom" : "universal",
      "scale" : "2x"
    },
    {
      "appearances" : [
        {
          "appearance" : "luminosity",
          "value" : "dark"
        }
      ],
      "filename" : "dark-1x.png",
      "idiom" : "universal",
      "scale" : "1x"
    },
    {
      "appearances" : [
        {
          "appearance" : "luminosity",
          "value" : "dark"
        }
      ],
      "filename" : "dark-2x.png",
      "idiom" : "universal",
      "scale" : "2x"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  },
  "properties" : {
    "template-rendering-intent" : "original"
  }
}
JSON
}

clip_circles() {
    # Args: <src> <dst> <px> <inset> ...
    env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="${HOME:-/tmp}" \
        xcrun --sdk macosx swift -e '
import AppKit

let args = Array(CommandLine.arguments.dropFirst())
guard args.count % 4 == 0 else { exit(1) }

func clipCircle(src: String, dst: String, px: Int, inset: CGFloat) -> Bool {
    guard let img = NSImage(contentsOfFile: src),
          let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: px,
            pixelsHigh: px,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
          ) else { return false }
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let rect = NSRect(x: 0, y: 0, width: px, height: px)
    let circlePath = NSBezierPath(ovalIn: rect.insetBy(dx: inset, dy: inset))
    circlePath.addClip()
    img.draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    do {
        try png.write(to: URL(fileURLWithPath: dst))
        return true
    } catch {
        return false
    }
}

for i in stride(from: 0, to: args.count, by: 4) {
    let src = args[i]
    let dst = args[i + 1]
    guard let px = Int(args[i + 2]), let inset = Double(args[i + 3]) else { exit(1) }
    if !clipCircle(src: src, dst: dst, px: px, inset: CGFloat(inset)) {
        exit(1)
    }
}
' "$@"
}

synced_count=0

for pair in \
    "General:SettingsIconGeneral" \
    "Dashboard:SettingsIconDashboard" \
    "Charging:SettingsIconCharging" \
    "Advanced:SettingsIconAdvanced" \
    "Shortcuts:SettingsIconShortcuts" \
    "About:SettingsIconAbout"; do
    src="${pair%%:*}"
    dst="${pair##*:}"
    icon_dir="$ICONS_DIR/${src}.icon"
    imageset_dir="$ASSETS_DIR/${dst}.imageset"

    if ! needs_sync "$icon_dir" "$imageset_dir"; then
        continue
    fi

    echo "Syncing ${src}.icon -> ${dst}.imageset"
    work="$TMP_ROOT/${dst}"
    mkdir -p "$work" "$imageset_dir"

    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/light-1x.png" --platform macOS --rendition Default --width 64 --height 64 --scale 1 >/dev/null
    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/light-2x.png" --platform macOS --rendition Default --width 64 --height 64 --scale 2 >/dev/null
    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/dark-1x.png" --platform macOS --rendition Dark --width 64 --height 64 --scale 1 >/dev/null
    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/dark-2x.png" --platform macOS --rendition Dark --width 64 --height 64 --scale 2 >/dev/null
    write_contents_json "$work/Contents.json"

    mv -f "$work"/* "$imageset_dir/"
    synced_count=$((synced_count + 1))
done

circle_args=()
circle_work_dirs=()

for pair in \
    "Language:SidebarIconLanguage" \
    "Permission:SidebarIconPermission" \
    "Reset:SidebarIconReset"; do
    src="${pair%%:*}"
    dst="${pair##*:}"
    icon_dir="$ICONS_DIR/${src}.icon"
    imageset_dir="$ASSETS_DIR/${dst}.imageset"

    if ! needs_sync "$icon_dir" "$imageset_dir"; then
        continue
    fi

    echo "Syncing ${src}.icon -> ${dst}.imageset"
    work="$TMP_ROOT/${dst}"
    mkdir -p "$work" "$imageset_dir"

    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/light-1x.png" --platform watchOS --rendition Default --width 64 --height 64 --scale 1 >/dev/null
    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/light-2x.png" --platform watchOS --rendition Default --width 64 --height 64 --scale 2 >/dev/null
    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/dark-1x-raw.png" --platform macOS --rendition Dark --width 64 --height 64 --scale 1 >/dev/null
    "$ICTOOL_BIN" "$icon_dir" --export-image --output-file "$work/dark-2x-raw.png" --platform macOS --rendition Dark --width 64 --height 64 --scale 2 >/dev/null
    write_contents_json "$work/Contents.json"

    circle_args+=(
        "$work/dark-1x-raw.png" "$work/dark-1x.png" "64" "1"
        "$work/dark-2x-raw.png" "$work/dark-2x.png" "128" "2"
    )
    circle_work_dirs+=("$work:$imageset_dir")
    synced_count=$((synced_count + 1))
done

if [ "${#circle_args[@]}" -gt 0 ]; then
    clip_circles "${circle_args[@]}"
    for entry in "${circle_work_dirs[@]}"; do
        work="${entry%%:*}"
        imageset_dir="${entry##*:}"
        rm -f "$work/dark-1x-raw.png" "$work/dark-2x-raw.png"
        mv -f "$work"/* "$imageset_dir/"
    done
fi

if [ "$synced_count" -gt 0 ]; then
    echo "Synced $synced_count icon imageset(s)."
fi

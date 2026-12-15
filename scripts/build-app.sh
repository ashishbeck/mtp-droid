#!/bin/bash
# Builds build/MTPdroid.app with libusb inside it, so it runs on macOS 14+ without Homebrew.
# Needs Homebrew and Xcode's command-line tools to build. shortcut: Apple silicon only; Intel needs a universal build.
set -euo pipefail
cd "$(dirname "$0")/.."
min_macos=14.0

# Homebrew's .pc files, in case another pkg-config (e.g. MacPorts) comes first in PATH.
export PKG_CONFIG_PATH="${PKG_CONFIG_PATH:+$PKG_CONFIG_PATH:}$(brew --prefix)/lib/pkgconfig"
swift build -c release --product MTPdroidApp

# Homebrew's libusb only runs on the macOS it was built for, so build our own from the same
# source tarball, which Homebrew downloads and checks against its formula's checksum.
version=$(brew info --json=v2 libusb | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["formulae"][0]["versions"]["stable"])')
libusb="$PWD/build/libusb-$version"
if [ ! -f "$libusb/lib/libusb-1.0.0.dylib" ]; then
    HOMEBREW_NO_AUTO_UPDATE=1 brew fetch --build-from-source libusb >/dev/null
    work=$(mktemp -d)
    tar -xjf "$(brew --cache --build-from-source libusb)" -C "$work"
    (
        cd "$work/libusb-$version"
        # pipe2 is only in macOS 27+, but newer SDKs declare it, so configure would pick it and
        # libusb would crash at startup on older macOS. The -Werror turns any other such call into a build error.
        ./configure --prefix="$libusb" --disable-static --quiet ac_cv_func_pipe2=no \
            CFLAGS="-O2 -mmacosx-version-min=$min_macos -Werror=unguarded-availability-new" \
            LDFLAGS="-mmacosx-version-min=$min_macos"
        make -j"$(sysctl -n hw.ncpu)" --quiet install >/dev/null
    )
    rm -rf "$work"
fi

app=build/MTPdroid.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
cp .build/release/MTPdroidApp "$app/Contents/MacOS/MTPdroid"
cp "$libusb/lib/libusb-1.0.0.dylib" "$app/Contents/Frameworks/"
cp "$(brew --prefix libusb)/COPYING" "$app/Contents/Resources/libusb-LICENSE.txt"  # LGPL-2.1 notice
cp assets/AppIcon.icns "$app/Contents/Resources/"  # rebuild it with scripts/make-icon.sh

# Point the app at its own copy of libusb instead of Homebrew's.
bin="$app/Contents/MacOS/MTPdroid"
lib="$app/Contents/Frameworks/libusb-1.0.0.dylib"
chmod u+w "$lib"
install_name_tool -id @rpath/libusb-1.0.0.dylib "$lib"
install_name_tool -change "$(otool -L "$bin" | awk '/libusb/ {print $1}')" @rpath/libusb-1.0.0.dylib "$bin"
install_name_tool -add_rpath @executable_path/../Frameworks "$bin"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>MTPdroid</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>io.github.mtpdroid.MTPdroid</string>
    <key>CFBundleName</key><string>MTPdroid</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key><string>$min_macos</string>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --sign - "$lib"
codesign --force --sign - "$app"
echo "Built $app"

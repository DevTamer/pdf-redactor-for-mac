#!/bin/bash
# Builds PDF Redactor.app and a distributable PDF Redactor.dmg.
#
# Runs the test suite against the exact pinned dependencies first (including
# the pinned pdfcore release) and refuses to build if anything fails.
#
# Requires the same Homebrew Python that setup.sh uses (python-tk@3.11),
# plus its tcl-tk@8 dependency — setup_app.py bundles that Tcl/Tk's script
# library into the app so the built .app works on Macs that don't have
# Homebrew installed at all. See setup_app.py's module docstring for why
# that's necessary.
#
# Then installs the app as /Applications/PDF Redactor.app, replacing the copy
# there, and removes the build's own copy, so the app Spotlight and Open
# With find is always this build. With --no-install the app stays in
# packaging/dist instead.
#
# Refuses to start while the app is open, since replacing it would pull it
# out from under unsaved work. (With --no-install, an open installed copy
# is fine: it isn't touched.) If it's opened during the build, waits for it
# to be quit before installing.

set -e

cd "$(dirname "$0")/.."  # project root
ROOT="$PWD"

APP_NAME="PDF Redactor"
BUNDLE_ID="com.devtamer.pdfredactor"  # as in setup_app.py
BUILD_VENV=".build-venv"

INSTALL=1
for arg in "$@"; do
    case "$arg" in
        --no-install) INSTALL=0 ;;
        *) echo "Usage: $0 [--no-install]"; exit 2 ;;
    esac
done
INSTALL_DIR="/Applications"
TARGET="$INSTALL_DIR/$APP_NAME.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# Where each open copy of this app is, wherever it was opened from (a
# mounted DMG, packaging/dist, /Applications): the ones LaunchServices
# knows by bundle id, however they were started, and any process whose
# argv[0] is in a bundle of this name and id. (Not matched against whole
# command lines, which merely mentioning the path would match, and not by
# name alone, which another app can share.)
open_copies() {
    local asn exe bundle id
    for asn in $(lsappinfo find bundleID="$BUNDLE_ID" 2>/dev/null \
                 | grep -o 'ASN:0x[0-9a-fA-F]*-0x[0-9a-fA-F]*'); do
        bundle="$(lsappinfo info "$asn" 2>/dev/null \
                  | sed -n 's/^ *bundle path="\(.*\)" *$/\1/p' | head -1)"
        echo "${bundle:-(location unknown)}"
    done
    ps -axo comm= | grep -F "/$APP_NAME.app/Contents/MacOS/" | while IFS= read -r exe; do
        bundle="${exe%%/Contents/MacOS/*}"
        id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$bundle/Contents/Info.plist" 2>/dev/null || true)"
        if [ -z "$id" ] || [ "$id" = "$BUNDLE_ID" ]; then echo "$bundle"; fi
    done
    return 0
}

# The first open copy this run would replace: any of them, except that
# with --no-install the installed one isn't touched.
blocking_copy() {
    local bundle
    while IFS= read -r bundle; do
        [ -n "$bundle" ] || continue
        if [ "$INSTALL" = 0 ] && [ "$bundle" = "$TARGET" ]; then continue; fi
        echo "$bundle"
        return 0
    done < <(open_copies)
    return 0
}

refuse_if_running() {
    local bundle
    bundle="$(blocking_copy)"
    if [ -n "$bundle" ]; then
        echo "Error: $APP_NAME is open ($bundle)."
        echo "Save your work and quit it, then run this again."
        exit 1
    fi
}

# At install time, after the build: wait for the app to be quit, rather
# than stop and leave the new build in packaging/dist next to the old
# installed copy for Spotlight to show both.
wait_until_closed() {
    local bundle
    while bundle="$(blocking_copy)"; [ -n "$bundle" ]; do
        if [ -t 0 ]; then
            echo "$APP_NAME is open ($bundle)."
            echo "Save your work and quit it, then press Enter to install (Ctrl-C to stop)."
            if ! read -r _; then
                echo ""
                echo "Stopped: not installed. The new build is in packaging/dist/$APP_NAME.app."
                exit 1
            fi
        else
            echo "Error: $APP_NAME is open ($bundle), so it wasn't replaced."
            echo "The new build is in packaging/dist/$APP_NAME.app, which Spotlight may show"
            echo "next to the old copy. Quit $APP_NAME and run this again."
            exit 1
        fi
    done
}

# A mounted copy of the DMG this replaces would be left showing the old
# app, and Spotlight would keep finding it there.
eject_old_dmg() {
    local dmg="$ROOT/packaging/$APP_NAME.dmg" devs dev
    # (Assigned first, so a failure here stops the build: set -e can't see
    # one inside a for loop's list.)
    devs="$(hdiutil info -plist | "$PY_BIN" -c '
import os, plistlib, sys
target = os.path.realpath(sys.argv[1])
for image in plistlib.loads(sys.stdin.buffer.read()).get("images", []):
    if os.path.realpath(image.get("image-path", "")) == target:
        # The image'"'"'s own disk, listed first. (An APFS image also has a
        # container disk, which goes with it.)
        disks = [e.get("dev-entry", "") for e in image.get("system-entities", [])]
        disks = [d for d in disks if d.rstrip("0123456789").endswith("/disk")]
        if disks:
            print(disks[0])
' "$dmg")"
    for dev in $devs; do
        echo "Ejecting the old $APP_NAME.dmg ($dev)..."
        if ! hdiutil detach "$dev" -quiet; then
            echo "Error: couldn't eject the old $APP_NAME.dmg. Eject it, then run this again."
            exit 1
        fi
    done
}

# Never replace another app that happens to have the same name.
check_target() {
    [ "$INSTALL" = 1 ] || return 0
    if [ ! -w "$INSTALL_DIR" ]; then
        echo "Error: can't write to $INSTALL_DIR. Use --no-install to leave the app in packaging/dist."
        exit 1
    fi
    if [ -e "$TARGET" ]; then
        local id
        id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TARGET/Contents/Info.plist" 2>/dev/null || true)"
        if [ "$id" != "$BUNDLE_ID" ]; then
            echo "Error: $TARGET is a different app (${id:-no bundle id}), not replacing it."
            echo "Move it away, or use --no-install."
            exit 1
        fi
    fi
}

refuse_if_running
check_target

PY_PREFIX="$(brew --prefix python@3.11 2>/dev/null || true)"
PY_BIN="${PY_PREFIX}/bin/python3.11"
if [ ! -x "$PY_BIN" ]; then
    echo "Error: Homebrew's python-tk@3.11 wasn't found."
    echo "Run ./setup.sh first (or: brew install python-tk@3.11)."
    exit 1
fi

echo "Setting up a fresh, isolated build environment ($BUILD_VENV)..."
# --clear: always start from scratch, so the app is built from exactly the
# versions pinned in requirements.txt (in particular the pdfcore tag), never
# from something left over in the venv, like an editable dev install.
"$PY_BIN" -m venv --clear "$BUILD_VENV"
"$BUILD_VENV/bin/pip" install --upgrade pip -q
"$BUILD_VENV/bin/pip" install -q -r requirements.txt -r requirements-dev.txt py2app

echo "Running the test suite against the pinned dependencies..."
"$BUILD_VENV/bin/python" -m pytest -q

refuse_if_running            # (it may have been opened during the tests)
eject_old_dmg

echo "Building $APP_NAME.app..."
cd packaging
rm -rf build dist
"../$BUILD_VENV/bin/python3" setup_app.py py2app

echo "Packaging into a DMG..."
DMG_STAGING="$(mktemp -d)"
trap 'rm -rf "$DMG_STAGING"' EXIT
cp -R "dist/$APP_NAME.app" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"

rm -f "$APP_NAME.dmg"
hdiutil create -volname "$APP_NAME" -srcfolder "$DMG_STAGING" -ov -format UDZO "$APP_NAME.dmg"
rm -rf "$DMG_STAGING"        # (now, not at exit: it's a copy of the app too)

if [ "$INSTALL" = 1 ]; then
    check_target
    echo "Installing $TARGET..."
    # Copied in under a hidden name and swapped in by renaming, so a failed
    # copy leaves the old app as it was.
    STAGED="$INSTALL_DIR/.$APP_NAME.app.installing"
    OLD="$INSTALL_DIR/.$APP_NAME.app.old"
    trap 'rm -rf "$DMG_STAGING" "$STAGED"' EXIT
    rm -rf "$STAGED" "$OLD"
    ditto "dist/$APP_NAME.app" "$STAGED"
    # Checked after the copy, which takes a while, so the app can't be
    # opened in between and then replaced while it runs.
    wait_until_closed
    if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then mv "$TARGET" "$OLD"; fi
    mv "$STAGED" "$TARGET"
    if [ -n "$(open_copies)" ]; then
        # Opened in the instant of the swap: leave the old files for it.
        echo "Warning: $APP_NAME was opened during the install. Its old files"
        echo "are left at $OLD; delete that once it's quit."
    else
        rm -rf "$OLD" || echo "Warning: couldn't remove $OLD; delete it yourself."
    fi

    # Leave no other copy for Spotlight or Open With to offer: not the
    # build's, and none LaunchServices remembers that's gone since (an
    # ejected DMG, an older build).
    "$LSREGISTER" -u "$ROOT/packaging/dist/$APP_NAME.app" 2>/dev/null || true
    rm -rf "dist/$APP_NAME.app"
    "$LSREGISTER" -dump 2>/dev/null \
        | sed -n "s|^path: *\(/.*/$APP_NAME\.app\) (0x[0-9a-f]*)\$|\1|p" \
        | sort -u | while IFS= read -r old; do
            [ -e "$old" ] || "$LSREGISTER" -u "$old" 2>/dev/null || true
        done
    "$LSREGISTER" -f "$TARGET" || true
    mdimport "$TARGET" 2>/dev/null || true

    # Copies elsewhere (dragged out of a DMG, a mounted DMG) are the
    # user's to remove: just name them.
    OTHERS="$(mdfind "kMDItemCFBundleIdentifier == '$BUNDLE_ID'" 2>/dev/null \
        | while IFS= read -r p; do
            if [ "$p" != "$TARGET" ] && [ -e "$p" ]; then echo "  $p"; fi
        done || true)"
fi

echo ""
echo "Built: packaging/$APP_NAME.dmg"
if [ "$INSTALL" = 1 ]; then
    echo "Installed: $TARGET (the copy Spotlight finds)"
    if [ -n "$OTHERS" ]; then
        echo ""
        echo "Spotlight also finds these other copies. Delete them (or eject"
        echo "the DMG) so only the installed one comes up:"
        echo "$OTHERS"
    fi
else
    echo "Not installed: the app is in packaging/dist/$APP_NAME.app"
fi
echo ""
echo "Before publishing, actually test it:"
echo "  open \"packaging/$APP_NAME.dmg\""
echo "then drag the app to Applications, choosing Replace (not Keep Both),"
echo "and right-click -> Open it (it's unsigned, so a plain double-click will"
echo "be refused the first time)."
echo "Eject the DMG afterwards, or Spotlight finds the app on it too."

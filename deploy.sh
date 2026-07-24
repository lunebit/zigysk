#!/bin/bash
# deploy.sh — Build and deploy zigysk example module to device.
set -e

cd "$(dirname "$0")"

# Find NDK sysroot
NDK_SYSROOT="${ANDROID_NDK_HOME}/toolchains/llvm/prebuilt/darwin-x86_64/sysroot"
if [ ! -d "$NDK_SYSROOT" ]; then
    echo "ERROR: NDK sysroot not found at $NDK_SYSROOT"
    exit 1
fi


echo "=== Building both ABIs ==="
rm -rf zig-out
zig build -Dndk="$NDK_SYSROOT" -Doptimize=ReleaseSafe

echo "=== Packaging zip ==="
zig build zip -Dndk="$NDK_SYSROOT" -Doptimize=ReleaseSafe

echo "=== Deploying to device ==="
adb push zig-out/zigysk_example.zip /data/local/tmp/
adb shell su -c "magisk --install-module /data/local/tmp/zigysk_example.zip"

echo "=== Reboot ==="
adb reboot
adb wait-for-device
sleep 5
adb shell 'while [[ "$(getprop sys.boot_completed)" != "1" ]]; do sleep 1; done'

echo "=== Done! Module installed. ==="
echo "Check logs: adb logcat -d -s ZigyskTest"
echo ""
echo "NOTE: preServerSpecialize/postServerSpecialize fire before logd starts."
echo "They are confirmed working (if postServerSpecialize appears in logcat after boot)."

#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# cross-casyncfix.sh <CASyncFix repo dir> <out dir> — CASyncFix.kext (Lilu plugin) cross-built on Linux.
#
# Linux cross-build equivalent of kexts/CASyncFix/build.sh:
#   - headers: acidanthera MacKernelSDK (3f750085) + Lilu 1.7.2 DEBUG SDK (plugin_start.hpp/.cpp, Headers/)
#     + macOS SDK Kernel.framework/PrivateHeaders;
#   - compiles CASyncFix/kmod_info.c, CASyncFix/kern_start.cpp, and Lilu's plugin_start.cpp;
#   - links MH_KEXT_BUNDLE with Apple ld64 -kext -static + libkmodc++/libkmod;
#   - audits every imported symbol against xnu-12377 KPIs + Lilu 1.7.2 exports via tools/kpi-audit.py.
# Exit: 0 built + audited, 1 failure, 77 tools missing.
set -euo pipefail
SRC="$(cd "${1:?CASyncFix repo dir}" && pwd)"; OUT="${2:?out dir}"
HERE="$(cd "$(dirname "$0")" && pwd)"; TOOLS="$(cd "$HERE/.." && pwd)"
CROSS="${HELIOS_CROSS:-$HOME/.local/share/helios300-cross}"
SDK="${MACOS_SDK:-$HOME/.config/swiftpm/swift-sdks/darwin.artifactbundle/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26.5.sdk}"
LD64="${LD64:-$CROSS/cctools/bin/x86_64-apple-darwin17-ld}"
XNU_CONFIG="${XNU_CONFIG:-$CROSS/xnu-12377.1.9/config}"
CACHE="${RELEASE_CACHE:-$HOME/.cache/helios300-release}"
MIN=15.0
LILU_VER=1.7.2
LILU_ZIP="Lilu-$LILU_VER-DEBUG.zip"
LILU_URL="https://github.com/acidanthera/Lilu/releases/download/$LILU_VER/$LILU_ZIP"
LILU_SHA=e95df95d82e8b151047abf359ecd9c853755c59293e19dfcc3907da8fbd8cf89
MKSDK_URL=https://github.com/acidanthera/MacKernelSDK
MKSDK_COMMIT=3f750085caa17ec3a7880f11c11bf4f48cd6a164

skip() { echo "cross-casyncfix: SKIP — $*"; exit 77; }
die() { echo "cross-casyncfix: FAIL — $*"; exit 1; }
[ -x "$LD64" ] || skip "Apple ld64 not found at $LD64"
[ -f "$SDK/usr/lib/libkmod.a" ] || skip "macOS SDK not found at $SDK"
[ -d "$XNU_CONFIG" ] || skip "xnu config not found at $XNU_CONFIG"
command -v clang >/dev/null && command -v llvm-nm >/dev/null || skip "clang/llvm-nm missing"
SDK_VER="$(grep -oE '"Version":"[0-9.]+"' "$SDK/SDKSettings.json" | head -1 | cut -d'"' -f4)"

export LD_LIBRARY_PATH="$CROSS/cctools/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

mkdir -p "$CACHE"
if [ ! -f "$CACHE/$LILU_ZIP" ] || [ "$(sha256sum "$CACHE/$LILU_ZIP" | cut -d' ' -f1)" != "$LILU_SHA" ]; then
	curl -fsSL -o "$CACHE/$LILU_ZIP.part" "$LILU_URL" || die "download $LILU_URL"
	[ "$(sha256sum "$CACHE/$LILU_ZIP.part" | cut -d' ' -f1)" = "$LILU_SHA" ] || { rm -f "$CACHE/$LILU_ZIP.part"; die "$LILU_ZIP sha256 mismatch"; }
	mv "$CACHE/$LILU_ZIP.part" "$CACHE/$LILU_ZIP"
fi
MK="$CACHE/MacKernelSDK-$MKSDK_COMMIT"
if [ ! -d "$MK/Headers" ]; then
	rm -rf "$MK"; git init -q "$MK"
	git -C "$MK" fetch -q --depth 1 "$MKSDK_URL" "$MKSDK_COMMIT" && git -C "$MK" checkout -q FETCH_HEAD || die "fetch MacKernelSDK"
fi
[ "$(git -C "$MK" rev-parse HEAD)" = "$MKSDK_COMMIT" ] || die "MacKernelSDK cache is not at $MKSDK_COMMIT"

KSRC="$SRC/CASyncFix"
[ -f "$KSRC/kern_start.cpp" ] && [ -f "$KSRC/Info.plist" ] || die "missing CASyncFix sources in $KSRC"

WORK="$OUT/.casyncfix-work"; rm -rf "$WORK" "$OUT/CASyncFix.kext"; mkdir -p "$WORK/lilu" "$OUT/CASyncFix.kext/Contents/MacOS"
python3 -I -m zipfile -e "$CACHE/$LILU_ZIP" "$WORK/lilu" >/dev/null
L="$WORK/lilu/Lilu.kext"; LSDK="$L/Contents/Resources"
[ -f "$LSDK/Headers/plugin_start.hpp" ] && [ -f "$LSDK/Library/plugin_start.cpp" ] || die "no Lilu SDK in $LILU_ZIP"

BVER="$(python3 -I -c 'import plistlib,sys; d=plistlib.load(open(sys.argv[1],"rb")); print(d.get("CFBundleVersion") or d["CFBundleShortVersionString"])' "$KSRC/Info.plist")"
COMMON=(-target "x86_64-apple-macos$MIN" -c -Os -g0 -mkernel -nostdinc -fno-builtin -fno-common
        -fno-stack-protector -mllvm --disable-atexit-based-global-dtor-lowering
        -I"$LSDK" -I"$SDK/System/Library/Frameworks/Kernel.framework/PrivateHeaders" -I"$MK/Headers"
        -DKERNEL -DKERNEL_PRIVATE -DDRIVER_PRIVATE -DAPPLE -DNeXT -DPRODUCT_NAME=CASyncFix "-DMODULE_VERSION=$BVER")
CXXFLAGS=(-nostdinc++ -std=gnu++14 -fno-rtti -fno-exceptions -fno-sanitize=vptr -fapple-kext)

clang "${COMMON[@]}" -std=gnu11 -Wall "$KSRC/kmod_info.c" -o "$WORK/kmod_info.o" || die "compile kmod_info.c"
echo "PASS compile kmod_info.c"
clang++ "${COMMON[@]}" "${CXXFLAGS[@]}" -Wall "$KSRC/kern_start.cpp" -o "$WORK/kern_start.o" || die "compile kern_start.cpp"
echo "PASS compile kern_start.cpp"
clang++ "${COMMON[@]}" "${CXXFLAGS[@]}" -Wno-sign-conversion -Wno-shadow "$LSDK/Library/plugin_start.cpp" -o "$WORK/plugin_start.o" || die "compile plugin_start.cpp"
echo "PASS compile plugin_start.cpp (Lilu $LILU_VER SDK)"

BIN="$OUT/CASyncFix.kext/Contents/MacOS/CASyncFix"
"$LD64" -arch x86_64 -platform_version macos "$MIN" "$SDK_VER" -syslibroot "$SDK" -kext -static -o "$BIN" \
	"$WORK/kmod_info.o" "$WORK/kern_start.o" "$WORK/plugin_start.o" -L"$SDK/usr/lib" -lkmodc++ -lkmod \
	2> >(grep -v -e "directory not found" -e "was built for newer macOS version" >&2) || die "link"
cp "$KSRC/Info.plist" "$OUT/CASyncFix.kext/Contents/Info.plist"
[ "$(od -An -tu4 -j12 -N4 "$BIN" | tr -d ' ')" = 11 ] || die "not MH_KEXT_BUNDLE"
SYMS="$(llvm-nm "$BIN")"
grep -q " _kmod_info$" <<<"$SYMS" || die "no _kmod_info"
echo "PASS link MH_KEXT_BUNDLE, macOS $MIN, SDK $SDK_VER"

llvm-nm -u "$BIN" | sed 's/^ *U //' | sort -u >"$WORK/imports.txt"
llvm-nm -gU "$L/Contents/MacOS/Lilu" | awk '{print "sym as.vit9696.Lilu " $3}' >"$WORK/lilu.allow"
python3 -I "$TOOLS/kpi-audit.py" --xnu-config "$XNU_CONFIG" --sdk-headers "$SDK/System/Library/Frameworks/Kernel.framework/Headers" \
	--plist "$OUT/CASyncFix.kext/Contents/Info.plist" --imports "$WORK/imports.txt" --allow "$WORK/lilu.allow" || die "KPI audit"
rm -rf "$WORK"
echo "cross-casyncfix: OK — $OUT/CASyncFix.kext ($(sha256sum "$BIN" | cut -c1-16)…)"

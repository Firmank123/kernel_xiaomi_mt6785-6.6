#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/chuck/kernel/616"
cd "$ROOT"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

[[ -x "$ROOT/build.sh" ]] || fail "build.sh missing or not executable"
[[ -f "$ROOT/arch/arm64/configs/rosemary_66_defconfig" ]] || fail "rosemary_66_defconfig missing"
[[ -x "$ROOT/scripts/mkdtboimg.py" ]] || fail "scripts/mkdtboimg.py missing or not executable"

echo "==> Step 1: ./build.sh -d"
"$ROOT/build.sh" -d

CFG="$ROOT/out/.config"
[[ -f "$CFG" ]] || fail "out/.config not generated"

for sym in \
	CONFIG_DEVICE_MODULES_ALLOW_BUILTIN=y \
	CONFIG_EROFS_FS=y \
	CONFIG_F2FS_FS=y \
	CONFIG_FS_ENCRYPTION=y \
	CONFIG_FS_ENCRYPTION_INLINE_CRYPT=y \
	CONFIG_PSTORE_RAM=y \
	CONFIG_SECURITY_SELINUX_DEVELOP=y \
	CONFIG_LTO_NONE=y; do
	grep -qx "$sym" "$CFG" || fail "missing $sym in out/.config"
done

grep -qx '# CONFIG_MODULES is not set' "$CFG" || fail "CONFIG_MODULES must be disabled"
grep -qx '# CONFIG_CFI_CLANG is not set' "$CFG" || ! grep -qx 'CONFIG_CFI_CLANG=y' "$CFG" || fail "CONFIG_CFI_CLANG must be disabled"

echo "==> Step 2: ./build.sh -k"
"$ROOT/build.sh" -k

IMG="$ROOT/out/arch/arm64/boot/Image.gz"
[[ -f "$IMG" ]] || fail "Image.gz missing"
IMG_SIZE="$(stat -c %s "$IMG")"
(( IMG_SIZE > 0 && IMG_SIZE <= 67108864 )) || fail "Image.gz size out of bounds: $IMG_SIZE"
echo "Image.gz size: $IMG_SIZE bytes"

echo "==> Step 3: ./build.sh (AnyKernel3 zip)"
rm -f "$ROOT"/release/*.zip
"$ROOT/build.sh"

ZIP="$(ls -1t "$ROOT"/release/*.zip 2>/dev/null | head -n1 || true)"
[[ -f "$ZIP" ]] || fail "no AnyKernel3 zip produced in release/"

unzip -l "$ZIP" | grep -q 'Image.gz' || fail "Image.gz missing from $ZIP"
AK_SH="$(unzip -p "$ZIP" anykernel.sh)"
grep -q 'is_slot_device=1' <<<"$AK_SH" || fail "anykernel.sh missing is_slot_device=1"
grep -q 'device.name1=rosemary' <<<"$AK_SH" || fail "anykernel.sh missing device.name1=rosemary"

echo "==> Step 4: Verify 4.19 workspace untouched"
for repo in /home/chuck/kernel /home/chuck/kernel/dt /home/chuck/kernel/vt /home/chuck/kernel/AnyKernel3; do
	if [[ -d "$repo/.git" ]] && [[ -n "$(git -C "$repo" status --porcelain --untracked-files=no)" ]]; then
		fail "4.19 tree modified: $repo"
	fi
done

echo "PASS: M0 verification succeeded ($ZIP)"

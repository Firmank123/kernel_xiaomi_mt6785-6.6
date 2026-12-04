#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/chuck/kernel/616"
CFG="$ROOT/out/.config"
SYSMAP="$ROOT/out/System.map"
DTS_OUT="$ROOT/out/kernel_device_modules-6.6/arch/arm64/boot/dts/mediatek"
DTB="$DTS_OUT/mt6785.dtb"
DTBO="$DTS_OUT/rosemary.dtbo"
UFDT_APPLY="/home/chuck/kernel/scripts/dtc/ufdt_apply_overlay"
DTC="$ROOT/out/scripts/dtc/dtc"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

echo "==> Step 1: Verify M1a invariants remain intact"
bash "$ROOT/scripts/verify_m1a_config.sh"

[[ -f "$CFG" ]] || fail "missing $CFG"
[[ -f "$SYSMAP" ]] || fail "missing $SYSMAP"
[[ -f "$DTB" ]] || fail "missing $DTB"
[[ -f "$DTBO" ]] || fail "missing $DTBO"

echo "==> Step 2: Required M1b Kconfig options (TEEI 400, GenieZone, KernelSU-Next, UFS BSG)"
! grep -q '=m$' "$CFG" || fail "modular (=m) options forbidden in monolithic build: $(grep '=m$' "$CFG")"
grep -qx 'CONFIG_MICROTRUST_TEE_VERSION="400"' "$CFG" ||
	fail "CONFIG_MICROTRUST_TEE_VERSION must be \"400\" (rejecting 510/unset)"
grep -qE '^# CONFIG_MICROTRUST_UNITTEST_SUPPORT is not set$' "$CFG" ||
	fail "CONFIG_MICROTRUST_UNITTEST_SUPPORT must be disabled"

for sym in \
	CONFIG_TEE=y \
	CONFIG_MICROTRUST_TEE_SUPPORT=y \
	CONFIG_MICROTRUST_TZ_DRIVER=y \
	CONFIG_MICROTRUST_KEYMASTER_DRIVER=y \
	CONFIG_MICROTRUST_VFS_DRIVER=y \
	CONFIG_HAVE_MTK_ENABLE_GENIEZONE=y \
	CONFIG_MTK_ENABLE_GENIEZONE=y \
	CONFIG_MTK_GZ_MAIN=y \
	CONFIG_MTK_GZ_IRQ=y \
	CONFIG_MTK_GZ_VIRTIO=y \
	CONFIG_MTK_GZ_VIRTIO_IPC=y \
	CONFIG_MTK_GZ_TZ_SYSTEM=y \
	CONFIG_KSU=y \
	CONFIG_KPROBES=y \
	CONFIG_KRETPROBES=y \
	CONFIG_BLK_DEV_BSG=y \
	CONFIG_SCSI_UFS_BSG=y; do
	grep -qx "$sym" "$CFG" || fail "missing $sym in $CFG"
done

echo "==> Step 3: Required M1b symbols in System.map"
for fn in \
	teei_client_init \
	teei_keymaster_init \
	teei_vfs_init \
	soter_driver_init \
	gz_main_probe \
	trusty_irq_probe \
	tz_system_probe \
	kernelsu_init; do
	grep -qE " [TtDdRr] ${fn}$" "$SYSMAP" || fail "missing symbol $fn in System.map"
done

echo "==> Step 4: Verify TEEI + GenieZone DT nodes in merged DTB"
MERGED_DTB="$(mktemp /tmp/antigravity/m1b-merged-XXXXXX.dtb)"
MERGED_DTS="$(mktemp /tmp/antigravity/m1b-merged-XXXXXX.dts)"
trap 'rm -f "$MERGED_DTB" "$MERGED_DTS"' EXIT

"$UFDT_APPLY" "$DTB" "$DTBO" "$MERGED_DTB"
"$DTC" -q -I dtb -O dts -o "$MERGED_DTS" "$MERGED_DTB"

for pattern in \
	'soter-shared-mem' \
	'microtrust,shared_mem' \
	'microtrust,utos' \
	'microtrust,real-drv' \
	'android,trusty-smc-v1' \
	'mediatek,trusty-mtee-v1' \
	'android,trusty-irq-v1' \
	'mediatek,trusty-tz'; do
	grep -qE "$pattern" "$MERGED_DTS" || fail "missing DT pattern in merged DTS: $pattern"
done

echo "PASS: M1b config, TEEI 400, GenieZone, KernelSU-Next symbols, and DT nodes verified"

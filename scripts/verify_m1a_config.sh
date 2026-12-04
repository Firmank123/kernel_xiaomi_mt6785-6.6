#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/chuck/kernel/616"
CFG="$ROOT/out/.config"
SYSMAP="$ROOT/out/System.map"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

[[ -f "$CFG" ]] || fail "missing $CFG"
[[ -f "$SYSMAP" ]] || fail "missing $SYSMAP"

check_mutex() {
	local a="$1" b="$2"
	local has_a=0 has_b=0
	grep -qx "${a}=y" "$CFG" && has_a=1 || true
	grep -qx "${b}=y" "$CFG" && has_b=1 || true
	if (( has_a + has_b != 1 )); then
		fail "mutual exclusion violated for ($a=$has_a, $b=$has_b)"
	fi
}

echo "==> Step 1: Mutual exclusion checks"
check_mutex CONFIG_SCSI_UFS_MEDIATEK CONFIG_DEVICE_MODULES_SCSI_UFS_MEDIATEK
check_mutex CONFIG_PHY_MTK_UFS CONFIG_DEVICE_MODULES_PHY_MTK_UFS
check_mutex CONFIG_USB_MTU3 CONFIG_DEVICE_MODULES_USB_MTU3
check_mutex CONFIG_PHY_MTK_TPHY CONFIG_DEVICE_MODULES_PHY_MTK_TPHY
check_mutex CONFIG_MFD_MT6397 CONFIG_DEVICE_MODULES_MFD_MT6397
check_mutex CONFIG_MFD_MT6360 CONFIG_DEVICE_MODULES_MFD_MT6360
check_mutex CONFIG_REGULATOR_MT6359 CONFIG_REGULATOR_MT6359P
check_mutex CONFIG_REGULATOR_MT6360 CONFIG_DEVICE_MODULES_REGULATOR_MT6360
check_mutex CONFIG_I2C_MT65XX CONFIG_DEVICE_MODULES_I2C_MT65XX
check_mutex CONFIG_MEDIATEK_WATCHDOG CONFIG_DEVICE_MODULES_MEDIATEK_WATCHDOG
check_mutex CONFIG_MTK_PMIC_WRAP CONFIG_DEVICE_MODULES_MTK_PMIC_WRAP
check_mutex CONFIG_MTK_INFRACFG CONFIG_COMMON_CLK_MT6785
check_mutex CONFIG_RESET_TI_SYSCON CONFIG_DEVICE_MODULES_RESET_TI_SYSCON
check_mutex CONFIG_MTK_TIMER CONFIG_DEVICE_MODULES_MTK_TIMER
check_mutex CONFIG_SERIAL_8250_MT6577 CONFIG_DEVICE_MODULES_SERIAL_8250_MT6577

echo "==> Step 2: Required M1a Kconfig options"
for sym in \
	CONFIG_SCSI_UFS_CRYPTO=y \
	CONFIG_SCSI_UFS_BSG=y \
	CONFIG_BLK_INLINE_ENCRYPTION=y \
	CONFIG_USB_CONFIGFS=y \
	CONFIG_USB_CONFIGFS_F_FS=y \
	CONFIG_PSTORE_RAM=y \
	CONFIG_PSTORE_CONSOLE=y \
	CONFIG_PSTORE_PMSG=y \
	CONFIG_DEVICE_MODULES_MEDIATEK_WATCHDOG=y \
	CONFIG_MTK_DRAM_LOG_STORE=y \
	CONFIG_EROFS_FS=y \
	CONFIG_F2FS_FS=y \
	CONFIG_UNIX=y; do
	grep -qx "$sym" "$CFG" || fail "missing $sym in $CFG"
done
grep -qE '^CONFIG_CMDLINE=.*printk\.devkmsg=on' "$CFG" || fail "missing printk.devkmsg=on in CONFIG_CMDLINE"

echo "==> Step 3: Required M1a symbols in System.map"
for fn in \
	clk_mt6785_probe \
	mt6785_pinctrl_init \
	mt6785_scpsys_probe \
	ufs_mtk_probe \
	mtu3_probe \
	mt6397_probe \
	mt6360_probe \
	ramoops_probe \
	af_unix_init \
	erofs_fs_type \
	f2fs_fs_type; do
	grep -qE " [TtDdRr] ${fn}$" "$SYSMAP" || fail "missing symbol $fn in System.map"
done

echo "==> Step 4: Verify AnyKernel3 zip contents"
ZIP="$(ls -1t "$ROOT"/release/*.zip 2>/dev/null | head -n1 || true)"
[[ -f "$ZIP" ]] || fail "no release/*.zip found"
ZIP_LIST="$(unzip -l "$ZIP")"
for f in Image.gz dtb dtbo.img anykernel.sh; do
	grep -qE "[[:space:]]${f}$" <<<"$ZIP_LIST" || fail "missing $f in $ZIP"
done

echo "PASS: M1a config, mutual-exclusion, symbols, and AnyKernel3 zip verified ($ZIP)"

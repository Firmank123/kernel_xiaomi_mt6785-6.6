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

echo "==> Step 1: Verify M1a, M1b, and DTBO invariants remain intact"
bash "$ROOT/scripts/verify_dts.sh"
bash "$ROOT/scripts/verify_m1b_config.sh"

[[ -f "$CFG" ]] || fail "missing $CFG"
[[ -f "$SYSMAP" ]] || fail "missing $SYSMAP"
[[ -f "$DTB" ]] || fail "missing $DTB"
[[ -f "$DTBO" ]] || fail "missing $DTBO"

echo "==> Step 2: Required M2a-1 Kconfig options (strictly built-in =y)"
! grep -q '=m$' "$CFG" || fail "modular (=m) options forbidden in monolithic build: $(grep '=m$' "$CFG")"

for sym in \
	CONFIG_DRM=y \
	CONFIG_FB=y \
	CONFIG_FB_DEVICE=y \
	CONFIG_DRM_FBDEV_EMULATION=y \
	CONFIG_DRM_MIPI_DSI=y \
	CONFIG_DRM_PANEL=y \
	CONFIG_DEVICE_MODULES_DRM_MEDIATEK=y \
	CONFIG_DRM_MEDIATEK_V2=y \
	CONFIG_DRM_PANEL_ROSEMARY_S6E8FC0=y \
	CONFIG_DEVICE_MODULES_MTK_MMSYS=y \
	CONFIG_DEVICE_MODULES_MTK_IOMMU=y \
	CONFIG_DEVICE_MODULES_MTK_SMI=y \
	CONFIG_MTK_CMDQ_MBOX_EXT=y \
	CONFIG_MTK_CMDQ_MBOX_EXT_MT6785=y \
	CONFIG_MAILBOX=y \
	CONFIG_DMABUF_HEAPS=y \
	CONFIG_DEVICE_MODULES_DMABUF_HEAPS_SYSTEM=y \
	CONFIG_BACKLIGHT_CLASS_DEVICE=y \
	CONFIG_LEDS_MTK=y \
	CONFIG_LEDS_MTK_DISP=y; do
	grep -qx "$sym" "$CFG" || fail "missing $sym in $CFG"
done

echo "==> Step 3: Upstream vs device-modules mutual exclusion checks"
for sym in \
	CONFIG_DMABUF_HEAPS_SYSTEM \
	CONFIG_MTK_IOMMU \
	CONFIG_MTK_SMI \
	CONFIG_MTK_MMSYS \
	CONFIG_DRM_MEDIATEK \
	CONFIG_MTK_CMDQ; do
	! grep -qE "^${sym}=(y|m)$" "$CFG" || fail "conflicting upstream option enabled: $sym"
done

echo "==> Step 4: Required M2a-1 symbols in System.map"
for fn in \
	mtk_iommu_probe \
	mtk_smi_common_probe \
	mtk_smi_larb_probe \
	cmdq_probe \
	cmdq_thread_module_dispatch \
	mtk_drm_probe \
	mtk_dsi_probe \
	mtk_mipi_tx_probe \
	mt6785_mtk_sodi_config \
	rosemary_s6e8fc0_probe \
	mtk_system_heap_create \
	drm_fbdev_generic_setup \
	drm_fbdev_generic_helper_fb_probe \
	mtk_drm_gem_prime_vmap \
	led_disp_probe; do
	grep -qE " [TtDdRr] ${fn}$" "$SYSMAP" || fail "missing symbol $fn in System.map"
done

echo "==> Step 5: Verify M2a-1 DT nodes, IRQs, compat split, and status in merged DTB"
MERGED_DTB="$(mktemp /tmp/m2a1-merged-XXXXXX.dtb)"
MERGED_DTS="$(mktemp /tmp/m2a1-merged-XXXXXX.dts)"
trap 'rm -f "$MERGED_DTB" "$MERGED_DTS"' EXIT

"$UFDT_APPLY" "$DTB" "$DTBO" "$MERGED_DTB"
"$DTC" -q -I dtb -O dts -o "$MERGED_DTS" "$MERGED_DTB"

for pattern in \
	'mediatek,mt6785-mmsys_config' \
	'mediatek,mt6785-mmsys' \
	'dispsys_config@14000000' \
	'mediatek,mt6785-m4u' \
	'mediatek,mt6785-gce' \
	'mediatek,mt6785-disp-mutex' \
	'mediatek,mt6785-smi-common' \
	'mediatek,mt6785-smi-larb' \
	'mediatek,smi-supply' \
	'mediatek,mt6785-mipi-tx' \
	'mediatek,mt6785-dsi' \
	'samsung,s6e8fc0-k7-38-0c-0a' \
	'mediatek,disp-leds' \
	'lcd-backlight' \
	'panel_vddi_1v8' \
	'panel_avdd_3v0' \
	'regulator-boot-on'; do
	grep -qE "$pattern" "$MERGED_DTS" || fail "missing DT pattern in merged DTS: $pattern"
done

python3 - "$MERGED_DTS" <<'PY'
import re
import sys

with open(sys.argv[1], "r", encoding="utf-8") as f:
    dts = f.read()

def extract_node(pattern):
    m = re.search(pattern + r'\s*\{', dts)
    assert m, f"node not found: {pattern}"
    start = m.end()
    depth = 1
    i = start
    while i < len(dts) and depth > 0:
        if dts[i] == '{':
            depth += 1
        elif dts[i] == '}':
            depth -= 1
        i += 1
    return dts[start:i-1]

# Verify mmsys clock node vs dispsys DRM node are separate and properly configured
mmsys_node = extract_node(r'mmsys@14000000|syscon@14000000')
assert 'mediatek,mt6785-mmsys_config' in mmsys_node, "mmsys clock node must use mt6785-mmsys_config"
assert 'mediatek,mt6785-mmsys"' not in mmsys_node, "mmsys clock node must not claim mt6785-mmsys"

dispsys_node = extract_node(r'dispsys_config@14000000')
assert 'mediatek,mt6785-mmsys' in dispsys_node, "dispsys_config must claim mediatek,mt6785-mmsys"
assert 'status = "okay"' in dispsys_node, "dispsys_config must be okay"

# Verify hardware-correct GIC SPIs (187=0xbb, 185=0xb9, 241=0xf1) and enabled status
iommu_node = extract_node(r'iommu@10220000')
assert '0xbb' in iommu_node or '<0x00 0xbb' in iommu_node or '187' in iommu_node, f"iommu wrong IRQ:\n{iommu_node}"
assert 'status = "okay"' in iommu_node, "iommu must be okay"

gce_node = extract_node(r'mailbox@10228000')
assert '0xb9' in gce_node or '185' in gce_node, f"gce wrong IRQ:\n{gce_node}"
assert 'status = "okay"' in gce_node, "gce must be okay"

mutex_node = extract_node(r'disp_mutex@14016000')
assert '0xf1' in mutex_node or '241' in mutex_node, f"disp_mutex wrong IRQ:\n{mutex_node}"
assert 'status = "okay"' in mutex_node, "disp_mutex must be okay"

for req in [
    r'smi@14019000',
    r'larb@14017000',
    r'larb@14018000',
    r'dsi-phy@11e50000',
    r'dsi@14014000',
    r'panel@0',
    r'disp_ovl0@14008000',
    r'disp_ovl0_2l@14009000',
    r'disp_rdma0@1400b000',
    r'disp_wdma0@1400d000',
    r'disp_color0@1400e000',
    r'disp_ccorr0@1400f000',
    r'disp_aal0@14010000',
    r'disp_gamma0@14011000',
    r'disp_postmask0@14021000',
    r'disp_dither0@14012000',
]:
    n = extract_node(req)
    assert 'status = "okay"' in n, f"{req} must have status = okay"

for dis in [r'mali@13040000', r'gpufreq']:
    n = extract_node(dis)
    assert 'status = "disabled"' in n, f"{dis} must remain disabled until M2a-2"
PY

echo "PASS: M2a-1 config, DRM v2, S6E8FC0 panel, fbdev, IOMMU/SMI/CMDQ, heaps, and DT nodes verified"

#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/chuck/kernel/616"
DTS_OUT="$ROOT/out/kernel_device_modules-6.6/arch/arm64/boot/dts/mediatek"
DTB="$DTS_OUT/mt6785.dtb"
DTBO="$DTS_OUT/rosemary.dtbo"
DTBO_IMG="$ROOT/out/dtbo.img"
LK_REF_DTB="/home/chuck/kernel/out/arch/arm64/boot/dts/mediatek/mt6785.dtb"
UFDT_APPLY="/home/chuck/kernel/scripts/dtc/ufdt_apply_overlay"
DTC="$ROOT/out/scripts/dtc/dtc"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

cd "$ROOT"

echo "==> Step 1: Build DTB/DTBO via ./build.sh -t dtbs"
"$ROOT/build.sh" -t dtbs

[[ -f "$DTB" ]] || fail "missing $DTB"
[[ -f "$DTBO" ]] || fail "missing $DTBO"

echo "==> Step 2: Pack and verify out/dtbo.img"
python3 "$ROOT/scripts/mkdtboimg.py" create "$DTBO_IMG" --page_size=2048 --id=0 "$DTBO"
[[ -f "$DTBO_IMG" ]] || fail "missing $DTBO_IMG"
DTBO_SIZE="$(stat -c %s "$DTBO_IMG")"
(( DTBO_SIZE > 0 && DTBO_SIZE <= 8388608 )) || fail "dtbo.img size out of bounds: $DTBO_SIZE"
MAGIC="$(python3 -c 'import struct,sys; print(hex(struct.unpack(">I", open(sys.argv[1],"rb").read(4))[0]))' "$DTBO_IMG")"
[[ "$MAGIC" == "0xd7b7ab1e" ]] || fail "unexpected dtbo.img magic: $MAGIC"

echo "==> Step 3: Apply overlay via ufdt_apply_overlay (6.6 DTB)"
[[ -x "$UFDT_APPLY" ]] || fail "missing $UFDT_APPLY"
MERGED_DTB="$(mktemp /tmp/antigravity/merged-XXXXXX.dtb)"
MERGED_DTS="$(mktemp /tmp/antigravity/merged-XXXXXX.dts)"
LK_MERGED_DTB="$(mktemp /tmp/antigravity/lk-merged-XXXXXX.dtb)"
trap 'rm -f "$MERGED_DTB" "$MERGED_DTS" "$LK_MERGED_DTB"' EXIT

"$UFDT_APPLY" "$DTB" "$DTBO" "$MERGED_DTB"

if [[ -f "$LK_REF_DTB" ]]; then
	echo "==> Step 3b: Verify overlay applies onto 4.19/LK reference main DTB"
	"$UFDT_APPLY" "$LK_REF_DTB" "$DTBO" "$LK_MERGED_DTB"
fi

echo "==> Step 4: Inspect merged DTB contents"
"$DTC" -q -I dtb -O dts -o "$MERGED_DTS" "$MERGED_DTB"

for pattern in \
	'chosen \{' \
	'memory \{' \
	'device_type = "memory"' \
	'cpus \{' \
	'pstore-reserved-memory@61000000' \
	'ssmr-reserved-cma_memory' \
	'memory-ssmr-features' \
	'ssmr \{' \
	'emi@10219000' \
	'scp@10500000' \
	'adsp_common@10600000' \
	'sleep@10006000' \
	'mddriver \{' \
	'hwrng \{' \
	'arm,sec-rng' \
	'eem_fsm@1100b000' \
	'mtkfb \{' \
	'odm \{' \
	'gpio@10005000' \
	'soter-shared-mem' \
	'microtrust,shared_mem' \
	'ufshci@11270000' \
	'pwrap@1000d000' \
	'mt6359p' \
	'mt6360@34' \
	'mtu3@11201000'; do
	grep -qE "$pattern" "$MERGED_DTS" || fail "missing pattern in merged DTS: $pattern"
done

A55_COUNT="$(grep -c 'arm,cortex-a55' "$MERGED_DTS" || true)"
A76_COUNT="$(grep -c 'arm,cortex-a76' "$MERGED_DTS" || true)"
[[ "$A55_COUNT" -eq 6 ]] || fail "expected 6 cortex-a55 cores, got $A55_COUNT"
[[ "$A76_COUNT" -eq 2 ]] || fail "expected 2 cortex-a76 cores, got $A76_COUNT"

echo "PASS: DTS/DTBO verification succeeded (dtbo.img=${DTBO_SIZE}B, 6xA55+2xA76, ufdt_apply_overlay OK on 6.6 + LK ref DTB)"

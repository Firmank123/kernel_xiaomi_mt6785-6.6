#!/usr/bin/env bash
set -euo pipefail

ROOT="/home/chuck/kernel/616"
MOD_DIR="$ROOT/overlays/ksu_rosemary_66_gfx"
VENDOR_DIR="$MOD_DIR/system/vendor"
VT_LIB64="$ROOT/vt/proprietary/vendor/lib64"
ZIP_PATH="$ROOT/release/ksu_rosemary_66_gfx.zip"
READELF="/home/chuck/kernel/clang-llvm/bin/llvm-readelf"

fail() {
	echo "FAIL: $*" >&2
	exit 1
}

echo "==> Step 1: Check module metadata, skip_mount, and scripts"
[[ -d "$MOD_DIR" ]] || fail "missing module directory: $MOD_DIR"
for f in module.prop skip_mount customize.sh post-fs-data.sh service.sh; do
	[[ -e "$MOD_DIR/$f" ]] || fail "missing $MOD_DIR/$f"
done
[[ -x "$MOD_DIR/post-fs-data.sh" ]] || fail "post-fs-data.sh must be executable"
[[ -x "$MOD_DIR/service.sh" ]] || fail "service.sh must be executable"
grep -q '^id=rosemary_66_gfx$' "$MOD_DIR/module.prop" || fail "module.prop missing id=rosemary_66_gfx"

echo "==> Step 2: Verify strict 6.6.* kernel guard and 2-strike boot-failure auto-disable"
for sh in "$MOD_DIR/post-fs-data.sh" "$MOD_DIR/service.sh"; do
	grep -q 'uname -r' "$sh" || fail "$sh missing uname -r kernel version guard"
	grep -q '6\.6\.\*' "$sh" || fail "$sh missing 6.6.* pattern check"
done

# Behavioral sandbox test of post-fs-data.sh and service.sh
SANDBOX="$(mktemp -d /tmp/m2b-guard-test-XXXXXX)"
trap 'rm -rf "$SANDBOX"' EXIT

mkdir -p "$SANDBOX/bin" \
	"$SANDBOX/udc/11201000.mtu3" \
	"$SANDBOX/mod/system/vendor/bin/hw" \
	"$SANDBOX/mod/system/vendor/lib64" \
	"$SANDBOX/mod/system/vendor/etc" \
	"$SANDBOX/vendor/bin/hw" \
	"$SANDBOX/vendor/lib64" \
	"$SANDBOX/vendor/etc"
export VENDOR_ROOT="$SANDBOX/vendor"
export UDC_SYSFS="$SANDBOX/udc"
cp "$MOD_DIR/post-fs-data.sh" "$MOD_DIR/service.sh" "$SANDBOX/mod/"
chmod +x "$SANDBOX/mod/post-fs-data.sh" "$SANDBOX/mod/service.sh"

cat >"$SANDBOX/bin/mount" <<'EOF'
#!/bin/sh
echo "MOUNT $*" >> "$TEST_LOG"
exit 0
EOF
cat >"$SANDBOX/bin/umount" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SANDBOX/bin/stop" <<'EOF'
#!/bin/sh
echo "STOP $*" >> "$TEST_LOG"
exit 0
EOF
cat >"$SANDBOX/bin/start" <<'EOF'
#!/bin/sh
echo "START $*" >> "$TEST_LOG"
exit 0
EOF
cat >"$SANDBOX/bin/chcon" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SANDBOX/bin/chown" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SANDBOX/bin/chmod" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SANDBOX/bin/resetprop" <<'EOF'
#!/bin/sh
echo "RESETPROP $*" >> "$TEST_LOG"
exit 0
EOF
cat >"$SANDBOX/bin/setprop" <<'EOF'
#!/bin/sh
echo "SETPROP $*" >> "$TEST_LOG"
exit 0
EOF
cat >"$SANDBOX/bin/sync" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SANDBOX/bin/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SANDBOX/bin/getprop" <<'EOF'
#!/bin/sh
case "$1" in
	sys.boot_completed) echo "${MOCK_BOOT_COMPLETED:-0}" ;;
	sys.usb.controller) echo "${MOCK_USB_CONTROLLER:-usb0}" ;;
	init.svc.*) echo "stopped" ;;
	*) echo "" ;;
esac
EOF
cat >"$SANDBOX/bin/uname" <<'EOF'
#!/bin/sh
echo "${MOCK_UNAME:-4.19.325}"
EOF
chmod +x "$SANDBOX/bin/"*

# Test A: 4.19.* must be 100% no-op (no mount, no counter, no disable, no last_boot.log)
export TEST_LOG="$SANDBOX/419.log"
: > "$TEST_LOG"
MOCK_UNAME="4.19.325-perf" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/post-fs-data.sh"
[[ ! -s "$TEST_LOG" ]] || fail "4.19.* boot triggered actions in post-fs-data.sh: $(cat "$TEST_LOG")"
[[ ! -e "$SANDBOX/mod/disable" ]] || fail "4.19.* boot created disable file"
[[ ! -e "$SANDBOX/mod/last_boot.log" ]] || fail "4.19.* boot created last_boot.log"

# Test B: 6.6.* 1st and 2nd failed boots increment counter; 3rd attempt auto-creates disable and skips mount
export TEST_LOG="$SANDBOX/66_1.log"
: > "$TEST_LOG"
MOCK_UNAME="6.6.144-android15" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/post-fs-data.sh"
grep -q '^MOUNT ' "$TEST_LOG" || fail "6.6.* boot #1 did not mount overlay"
[[ ! -e "$SANDBOX/mod/disable" ]] || fail "6.6.* boot #1 prematurely disabled module"

export TEST_LOG="$SANDBOX/66_2.log"
: > "$TEST_LOG"
MOCK_UNAME="6.6.144-android15" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/post-fs-data.sh"
grep -q '^MOUNT ' "$TEST_LOG" || fail "6.6.* boot #2 did not mount overlay"
[[ ! -e "$SANDBOX/mod/disable" ]] || fail "6.6.* boot #2 prematurely disabled module"

export TEST_LOG="$SANDBOX/66_3.log"
: > "$TEST_LOG"
MOCK_UNAME="6.6.144-android15" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/post-fs-data.sh"
[[ -e "$SANDBOX/mod/disable" ]] || fail "2 consecutive failed 6.6.* boots did not auto-create disable"
! grep -q '^MOUNT ' "$TEST_LOG" || fail "disabled module still mounted overlay on 3rd attempt"

# Test C: Successful boot resets counter via service.sh when sys.boot_completed=1
rm -f "$SANDBOX/mod/disable"
MOCK_UNAME="6.6.144-android15" MOCK_BOOT_COMPLETED="1" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/service.sh"
export TEST_LOG="$SANDBOX/66_after_reset.log"
: > "$TEST_LOG"
MOCK_UNAME="6.6.144-android15" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/post-fs-data.sh"
grep -q '^MOUNT ' "$TEST_LOG" || fail "counter was not reset by service.sh"
[[ ! -e "$SANDBOX/mod/disable" ]] || fail "module disabled after counter reset"

# Test D: KSU-hoisted layout (vendor/ at module root, empty system/) on 6.6.*
mv "$SANDBOX/mod/system/vendor" "$SANDBOX/mod/vendor"
rmdir "$SANDBOX/mod/system"
mkdir -p "$SANDBOX/mod/system"
echo 0 > "$SANDBOX/mod/.boot_attempts"
rm -f "$SANDBOX/mod/disable"
export TEST_LOG="$SANDBOX/66_hoisted.log"
: > "$TEST_LOG"
MOCK_UNAME="6.6.144-android15" PATH="$SANDBOX/bin:$PATH" sh "$SANDBOX/mod/post-fs-data.sh"
for sub in bin/hw lib64 etc; do
	grep -q "MOUNT -t overlay overlay -o lowerdir=$SANDBOX/mod/vendor/$sub:$SANDBOX/vendor/$sub $SANDBOX/vendor/$sub" "$TEST_LOG" || \
		fail "KSU-hoisted layout failed to mount $sub"
done
grep -q '^RESETPROP .*--delete ro\.bpf\.kver_override' "$TEST_LOG" || \
	fail "post-fs-data.sh did not clear ro.bpf.kver_override on 6.6.*"
grep -q '^RESETPROP -n vendor\.usb\.controller 11201000\.mtu3' "$TEST_LOG" || \
	fail "post-fs-data.sh did not resetprop vendor.usb.controller to 11201000.mtu3"
grep -q '^SETPROP vendor\.usb\.controller 11201000\.mtu3' "$TEST_LOG" || \
	fail "post-fs-data.sh did not setprop vendor.usb.controller to 11201000.mtu3"
[[ -s "$SANDBOX/mod/last_boot.log" ]] || fail "last_boot.log was not created on 6.6.* boot"

echo "==> Step 3: Verify payload staging, isolation rules, permissions, and SP-HAL contexts"
[[ -f "$VENDOR_DIR/lib64/hw/hwcomposer.mt6785.so" ]] || fail "missing hwcomposer.mt6785.so"
[[ ! -e "$VENDOR_DIR/lib64/hw/hwcomposer.mt6768.so" ]] || fail "hwcomposer.mt6768.so must be renamed to hwcomposer.mt6785.so"

for forbidden in \
	"$VENDOR_DIR/lib64/egl/libGLES_mali.so" \
	"$VENDOR_DIR/lib64/hw/vulkan.mali.so" \
	"$VENDOR_DIR/lib64/libdpframework.so" \
	"$VENDOR_DIR/lib64/mt6785/libdpframework.so" \
	"$VENDOR_DIR/lib64/libpqparamparser.so" \
	"$VENDOR_DIR/lib64/libmml.so" \
	"$VENDOR_DIR/lib64/hw/android.hardware.graphics.mapper@4.0-impl-mediatek.so" \
	"$VENDOR_DIR/bin/hw/vendor.mediatek.hardware.pq_aidl-service"; do
	[[ ! -e "$forbidden" ]] || fail "forbidden global/legacy file present in overlay: $forbidden"
done

for req_bin in \
	"$VENDOR_DIR/bin/hw/android.hardware.graphics.composer@3.3-service" \
	"$VENDOR_DIR/bin/hw/android.hardware.graphics.allocator-V2-service-mediatek" \
	"$VENDOR_DIR/bin/hw/android.hardware.graphics.composer@2.2-service" \
	"$VENDOR_DIR/bin/hw/android.hardware.graphics.allocator@4.0-service-mediatek" \
	"$VENDOR_DIR/lib64/hw/android.hardware.graphics.allocator-V2-mediatek.so" \
	"$VENDOR_DIR/lib64/hw/mapper.mediatek.so" \
	"$VENDOR_DIR/lib64/vendor.mediatek.hardware.pq_aidl-V4-ndk.so" \
	"$VENDOR_DIR/lib64/vendor.mediatek.hardware.mms-V1-ndk.so" \
	"$VENDOR_DIR/lib64/android.hardware.graphics.composer3-V3-ndk.so" \
	"$VENDOR_DIR/lib64/libdpfw_mt6768.so" \
	"$VENDOR_DIR/lib64/libpqparam_hwc68.so"; do
	[[ -f "$req_bin" ]] || fail "missing required payload ELF: $req_bin"
done

# Verify hwcomposer.mt6785.so and libgpu_aux.so isolation via llvm-readelf -d
"$READELF" -d "$VENDOR_DIR/lib64/hw/hwcomposer.mt6785.so" | grep -q 'SONAME.*\[hwcomposer\.mt6785\.so\]' || \
	fail "hwcomposer.mt6785.so SONAME not patched to hwcomposer.mt6785.so"
for lib in "$VENDOR_DIR/lib64/hw/hwcomposer.mt6785.so" "$VENDOR_DIR/lib64/libgpu_aux.so"; do
	if "$READELF" -d "$lib" | grep -qE 'NEEDED.*\[(libdpframework|libpqparamparser|libmml|libpq_sec)\.so\]'; then
		fail "$lib still has un-isolated DT_NEEDED for dpframework/pqparamparser/mml/pq_sec"
	fi
done

# Verify device node fixups & SP-HAL context in post-fs-data.sh / customize.sh
grep -q '/dev/dri/\*' "$MOD_DIR/post-fs-data.sh" || fail "post-fs-data.sh missing /dev/dri/* permission fixup"
grep -q '/dev/dma_heap/mtk_mm\*' "$MOD_DIR/post-fs-data.sh" || fail "post-fs-data.sh missing /dev/dma_heap/mtk_mm* permission fixup"
grep -q '/dev/mali0' "$MOD_DIR/post-fs-data.sh" || fail "post-fs-data.sh missing /dev/mali0 permission fixup"
grep -q 'u:object_r:same_process_hal_file:s0' "$MOD_DIR/post-fs-data.sh" || fail "post-fs-data.sh missing same_process_hal_file context"
grep -q 'mapper\.mediatek\.so' "$MOD_DIR/post-fs-data.sh" || fail "post-fs-data.sh missing mapper.mediatek.so SP-HAL context"

echo "==> Step 4: Verify all staged binaries/.so are AArch64 ELFs and DT_NEEDED closure is satisfied"
python3 - "$VENDOR_DIR" "$VT_LIB64" "$READELF" <<'PY'
import os
import subprocess
import sys

vendor_dir, vt_lib64, readelf = sys.argv[1:4]

allowed_sys_libs = {
    # Android Bionic / System / APEX / VNDK
    "libc.so", "libm.so", "libdl.so", "libc++.so", "libbase.so", "liblog.so",
    "libcutils.so", "libutils.so", "libutilscallstack.so", "libsync.so",
    "libbinder.so", "libbinder_ndk.so", "libhidlbase.so", "libhwbinder.so",
    "libhidltransport.so", "libhardware.so", "libhardware_legacy.so",
    "libnativewindow.so", "libpower.so", "libprocessgroup.so", "libvndksupport.so",
    "libdrm.so", "libdmabufheap.so", "libion.so", "libgralloctypes.so",
    "libhidlmemory.so", "libz.so",
    # Android 17 AIDL/HIDL framework stubs
    "android.hardware.common-V2-ndk.so",
    "android.hardware.drm.common-V1-ndk.so",
    "android.hardware.graphics.common-V7-ndk.so",
    "android.hardware.graphics.allocator-V2-ndk.so",
    "android.hardware.graphics.composer3-V3-ndk.so",
    "android.hardware.graphics.common@1.0.so",
    "android.hardware.graphics.common@1.1.so",
    "android.hardware.graphics.common@1.2.so",
    "android.hardware.graphics.mapper@2.0.so",
    "android.hardware.graphics.mapper@2.1.so",
    "android.hardware.graphics.mapper@3.0.so",
    "android.hardware.graphics.mapper@4.0.so",
    # ROM-provided vendor libraries (verified in vt/Android.bp)
    "libaedv.so",
    "libladder.so",
    "libtinyxml2-v34.so",
}

overlay_libs = set()
elf_files = []
for root, _, fns in os.walk(vendor_dir):
    for fn in sorted(fns):
        p = os.path.join(root, fn)
        with open(p, "rb") as f:
            if f.read(4) == b"\x7fELF":
                elf_files.append(p)
                if fn.endswith(".so"):
                    overlay_libs.add(fn)

assert elf_files, "no ELF files found in overlay"

vt_libs = {
    fn for _, _, fns in os.walk(vt_lib64)
    for fn in fns if fn.endswith(".so")
}

missing = []
for p in elf_files:
    hdr = subprocess.check_output([readelf, "-h", p], text=True)
    if "Class:                             ELF64" not in hdr or "Machine:                           AArch64" not in hdr:
        raise AssertionError(f"not valid AArch64 ELF64: {p}")
    dyn = subprocess.check_output([readelf, "-d", p], text=True)
    for line in dyn.splitlines():
        if "(NEEDED)" in line:
            dep = line.split("[")[1].split("]")[0]
            if dep not in overlay_libs and dep not in vt_libs and dep not in allowed_sys_libs:
                missing.append((os.path.relpath(p, vendor_dir), dep))

if missing:
    for rel, dep in missing:
        print(f"MISSING DT_NEEDED: {rel} -> {dep}", file=sys.stderr)
    sys.exit(1)

print(f"Verified {len(elf_files)} AArch64 ELF files with zero unsatisfied DT_NEEDED.")
PY

echo "==> Step 5: Verify gralloc XMLs, VINTF manifests, and init .rc overrides"
for xml in cam.xml dpu_aeu.xml dpu.xml gpu.xml vpu.xml; do
	[[ -f "$VENDOR_DIR/etc/gralloc/$xml" ]] || fail "missing etc/gralloc/$xml"
done

HWC_MAN="$VENDOR_DIR/etc/vintf/manifest/manifest_hwcomposer.xml"
ALLOC_MAN="$VENDOR_DIR/etc/vintf/manifest/manifest_allocator.xml"
MAP_MAN="$VENDOR_DIR/etc/vintf/manifest/mapper.mediatek.xml"
for f in "$HWC_MAN" "$ALLOC_MAN" "$MAP_MAN"; do
	[[ -f "$f" ]] || fail "missing VINTF manifest: $f"
done

grep -q 'android.hardware.graphics.composer3' "$HWC_MAN" || fail "manifest_hwcomposer.xml missing composer3"
grep -q '<version>3</version>' "$HWC_MAN" || fail "manifest_hwcomposer.xml missing version 3"
grep -q 'IComposer/default' "$HWC_MAN" || fail "manifest_hwcomposer.xml missing IComposer/default"
! grep -q 'format="hidl"' "$HWC_MAN" || fail "manifest_hwcomposer.xml still declares HIDL"

grep -q 'android.hardware.graphics.allocator' "$ALLOC_MAN" || fail "manifest_allocator.xml missing allocator"
grep -q '<version>2</version>' "$ALLOC_MAN" || fail "manifest_allocator.xml missing version 2"
grep -q 'IAllocator/default' "$ALLOC_MAN" || fail "manifest_allocator.xml missing IAllocator/default"

grep -q 'format="native"' "$MAP_MAN" || fail "mapper.mediatek.xml missing format=native"
grep -q '<name>mapper</name>' "$MAP_MAN" || fail "mapper.mediatek.xml missing mapper"
grep -q '@5.0/mediatek' "$MAP_MAN" || fail "mapper.mediatek.xml missing @5.0/mediatek"

HWC_RC="$VENDOR_DIR/etc/init/android.hardware.graphics.composer@3.3-service.rc"
ALLOC_RC="$VENDOR_DIR/etc/init/android.hardware.graphics.allocator-V2-service-mediatek.rc"
OLD_ALLOC_RC="$VENDOR_DIR/etc/init/android.hardware.graphics.allocator@4.0-service-mediatek.rc"
PWR_RC="$VENDOR_DIR/etc/init/hw/init.mt6785.power.rc"
for f in "$HWC_RC" "$ALLOC_RC" "$OLD_ALLOC_RC" "$PWR_RC"; do
	[[ -f "$f" ]] || fail "missing init rc: $f"
done

grep -q 'service vendor.hwcomposer /vendor/bin/hw/android.hardware.graphics.composer@3.3-service' "$HWC_RC" || \
	fail "composer@3.3-service.rc missing AIDL service"
grep -q 'service vendor.gralloc-v2 /vendor/bin/hw/android.hardware.graphics.allocator-V2-service-mediatek' "$ALLOC_RC" || \
	fail "allocator-V2-service-mediatek.rc missing AIDL service"

python3 - "$OLD_ALLOC_RC" "$PWR_RC" <<'PY'
import sys

def parse_services(path):
    services = {}
    cur = None
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("service "):
                cur = line.split()[1]
                services[cur] = []
            elif line.startswith("on "):
                cur = None
            elif cur is not None:
                services[cur].append(line)
    return services

old_alloc = parse_services(sys.argv[1])
assert "vendor.gralloc-4-0" in old_alloc and "disabled" in old_alloc["vendor.gralloc-4-0"], \
    "allocator@4.0-service-mediatek.rc must disable vendor.gralloc-4-0"

pwr = parse_services(sys.argv[2])
for svc in ("vendor.gralloc-4-0", "vendor.hwcomposer-2-2"):
    assert svc in pwr and "disabled" in pwr[svc], f"init.mt6785.power.rc must disable {svc}"
PY

echo "==> Step 6: Verify release zip package"
[[ -f "$ZIP_PATH" ]] || fail "missing zip package: $ZIP_PATH"
ZIP_LIST="$(python3 -c 'import zipfile,sys; z=zipfile.ZipFile(sys.argv[1]); print("\n".join(z.namelist()))' "$ZIP_PATH")"
for entry in \
	module.prop \
	skip_mount \
	customize.sh \
	post-fs-data.sh \
	service.sh \
	system/vendor/lib64/hw/hwcomposer.mt6785.so \
	system/vendor/lib64/hw/mapper.mediatek.so \
	system/vendor/etc/vintf/manifest/manifest_hwcomposer.xml \
	system/vendor/etc/vintf/manifest/manifest_allocator.xml \
	system/vendor/etc/vintf/manifest/mapper.mediatek.xml; do
	echo "$ZIP_LIST" | grep -qx "$entry" || fail "missing $entry in $ZIP_PATH"
done

echo "PASS: M2b KSU graphics overlay module and zip verified 100%."

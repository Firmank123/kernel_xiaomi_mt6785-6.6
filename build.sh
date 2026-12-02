#!/usr/bin/env bash
#
# Monolithic Linux 6.6 (android15-6.6) kernel build driver for rosemary (MT6785).
#
set -euo pipefail

readonly SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ARCH="${ARCH:-arm64}"
DEFCONFIG="${DEFCONFIG:-rosemary_66_defconfig}"
OUT="${OUT:-out}"
JOBS="${JOBS:-$(nproc --all)}"
IMAGE="${IMAGE:-Image.gz}"

CODENAME="${CODENAME:-rosemary}"
KERNEL_NAME="${KERNEL_NAME:-Frile66}"

CLANG_DIR="${CLANG_DIR:-/home/chuck/kernel/clang-llvm/bin}"
GCC64_DIR="${GCC64_DIR:-/home/chuck/kernel/gcc64/bin}"
GCC32_DIR="${GCC32_DIR:-/home/chuck/kernel/gcc32/bin}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32:-arm-linux-gnueabihf-}"

AK3_DIR="${AK3_DIR:-/home/chuck/kernel/AnyKernel3}"
ZIP_DIR="${ZIP_DIR:-release}"
LOG="${LOG:-$OUT/build.log}"

KCONFIG_EXT_PREFIX="${KCONFIG_EXT_PREFIX:-kernel_device_modules-6.6/}"
DEVICE_MODULES_REL_DIR="${DEVICE_MODULES_REL_DIR:-kernel_device_modules-6.6}"
MTK_DTSTREE="${MTK_DTSTREE:-$DEVICE_MODULES_REL_DIR/arch/$ARCH/boot/dts}"

export TZ="${TZ:-Asia/Jakarta}"
export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-$(date -u)}"

msg()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m==>\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m==>\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
	cat <<EOF
Usage: ${0##*/} [options]

  -j, --jobs N             parallel jobs (default: $JOBS)
  -d, --defconfig          regenerate .config and stop
  -k, --kernel             build kernel (+ DTB/DTBO if configured), skip zip
  -c, --clean              remove $OUT/ before building
  -t, --target T           build specific make targets (e.g. -t dtbs)
  -o, --object F           compile single object with MTK include paths
      --bootimg IMG        placeholder/helper for raw boot.img repack
  -h, --help               this message
EOF
}

DO_CLEAN=0
DEFCONFIG_ONLY=0
DO_ZIP=1
BOOTIMG_IN=""
TARGETS=()
OBJECTS=()

while (($#)); do
	case "$1" in
	-j | --jobs)      JOBS="${2:?missing job count}"; shift 2 ;;
	-d | --defconfig) DEFCONFIG_ONLY=1; shift ;;
	-k | --kernel)    DO_ZIP=0; shift ;;
	-c | --clean)     DO_CLEAN=1; shift ;;
	-t | --target)    TARGETS+=("${2:?missing target}"); DO_ZIP=0; shift 2 ;;
	-o | --object)    OBJECTS+=("${2:?missing object}"); DO_ZIP=0; shift 2 ;;
	--bootimg)        BOOTIMG_IN="${2:?missing boot.img path}"; shift 2 ;;
	-h | --help)      usage; exit 0 ;;
	*)                usage >&2; die "unknown option: $1" ;;
	esac
done

setup_toolchain() {
	local clang="$CLANG_DIR/clang"
	[[ -x $clang ]] || die "missing clang: $clang"
	[[ -x "$GCC64_DIR/${CROSS_COMPILE}gcc" ]] || die "missing gcc64 in $GCC64_DIR"
	[[ -x "$GCC32_DIR/${CROSS_COMPILE_ARM32}gcc" ]] || die "missing gcc32 in $GCC32_DIR"

	export PATH="$CLANG_DIR:$GCC64_DIR:$GCC32_DIR:$PATH"
	CC_VERSION="$("$clang" --version | head -1)"
	export KBUILD_COMPILER_STRING="$CC_VERSION"

	MAKE_ARGS=(
		"ARCH=$ARCH"
		"O=$OUT"
		LLVM=1
		LLVM_IAS=1
		CC=clang
		LD=ld.lld
		"CLANG_TRIPLE=$CROSS_COMPILE"
		"CROSS_COMPILE=$CROSS_COMPILE"
		"CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32"
		"CROSS_COMPILE_COMPAT=$CROSS_COMPILE_ARM32"
		"KCONFIG_EXT_PREFIX=$KCONFIG_EXT_PREFIX"
		"DEVICE_MODULES_REL_DIR=$DEVICE_MODULES_REL_DIR"
		HOSTCC=gcc
		HOSTCXX=g++
	)
}

configure() {
	mkdir -p "$OUT"
	msg "Generating .config from $DEFCONFIG"
	make -C "$SRC_DIR" "${MAKE_ARGS[@]}" "$DEFCONFIG"
}

run_make() {
	mkdir -p "$OUT"
	make -C "$SRC_DIR" -j"$JOBS" "${MAKE_ARGS[@]}" "$@" 2>&1 | tee "$LOG"
}

mtk_kcflags() {
	printf -- '-I%s/%s/include -I%s/%s/include/uapi' \
		"$SRC_DIR" "$DEVICE_MODULES_REL_DIR" \
		"$SRC_DIR" "$DEVICE_MODULES_REL_DIR"
}

mtk_dts_configured() {
	[[ -f "$SRC_DIR/$MTK_DTSTREE/mediatek/mt6785.dts" ]]
}

build_mtk_dtbs() {
	mtk_dts_configured || return 0
	msg "Building MT6785 DTB and rosemary DTBO"
	run_make "dtstree=$MTK_DTSTREE" dtbs
	local dtbo="$OUT/$MTK_DTSTREE/mediatek/rosemary.dtbo"
	if [[ -f "$dtbo" ]]; then
		python3 "$SRC_DIR/scripts/mkdtboimg.py" create "$OUT/dtbo.img" \
			--page_size=2048 --id=0 "$dtbo"
		msg "Packed $OUT/dtbo.img"
	fi
}

package() {
	local image="$OUT/arch/$ARCH/boot/$IMAGE"
	[[ -f $image ]] || die "$image was not produced"
	[[ -d $AK3_DIR ]] || die "AnyKernel3 template missing at $AK3_DIR"

	local stamp zip stage
	stamp="$(date +%Y%m%d-%H%M)"
	ZIP_NAME="$KERNEL_NAME-$CODENAME-$(git -C "$SRC_DIR" rev-parse --short HEAD)-$stamp.zip"
	stage="$(mktemp -d)"
	trap 'rm -rf "$stage"; trap - RETURN' RETURN

	git -C "$AK3_DIR" archive HEAD 2>/dev/null | tar -x -C "$stage" ||
		cp -a "$AK3_DIR"/. "$stage"
	rm -rf "$stage/.git" "$stage/.gitignore" "$stage/README.md"
	cp "$image" "$stage/$IMAGE"

	local dtb="$OUT/$MTK_DTSTREE/mediatek/mt6785.dtb"
	[[ -f $dtb ]] && cp "$dtb" "$stage/dtb"
	[[ -f "$OUT/dtbo.img" ]] && cp "$OUT/dtbo.img" "$stage/dtbo.img"

	sed -i "s|kernel.string=.*|kernel.string=$KERNEL_NAME|" "$stage/anykernel.sh"

	mkdir -p "$SRC_DIR/$ZIP_DIR"
	zip="$SRC_DIR/$ZIP_DIR/$ZIP_NAME"
	(cd "$stage" && zip -qr9 "$zip" . -x '*placeholder' '*.zip')
	msg "Packaged $ZIP_DIR/$ZIP_NAME"
}

main() {
	cd "$SRC_DIR"

	((DO_CLEAN)) && { msg "Removing $OUT/"; rm -rf "$OUT"; }

	setup_toolchain

	if ((${#TARGETS[@]} + ${#OBJECTS[@]})); then
		[[ -f $OUT/.config ]] || configure
		local extra=()
		((${#OBJECTS[@]})) && extra+=("KCFLAGS=$(mtk_kcflags)")
		if ((${#TARGETS[@]})) && mtk_dts_configured; then
			local t
			for t in "${TARGETS[@]}"; do
				if [[ $t == dtbs || $t == *.dtb || $t == *.dtbo ]]; then
					extra+=("dtstree=$MTK_DTSTREE")
					break
				fi
			done
		fi
		run_make "${TARGETS[@]}" "${OBJECTS[@]}" "${extra[@]}"
		if ((${#TARGETS[@]})) && printf '%s\n' "${TARGETS[@]}" | grep -qx 'dtbs' && mtk_dts_configured; then
			local dtbo="$OUT/$MTK_DTSTREE/mediatek/rosemary.dtbo"
			[[ -f "$dtbo" ]] && python3 "$SRC_DIR/scripts/mkdtboimg.py" create "$OUT/dtbo.img" --page_size=2048 --id=0 "$dtbo"
		fi
		msg "Built:${TARGETS[*]:+ ${TARGETS[*]}}${OBJECTS[*]:+ ${OBJECTS[*]}}"
		return 0
	fi

	configure
	((DEFCONFIG_ONLY)) && { msg "Wrote $OUT/.config"; return 0; }

	local start=$SECONDS
	msg "Building $IMAGE with $JOBS jobs ($CC_VERSION)"
	run_make "$IMAGE"
	build_mtk_dtbs

	local elapsed=$((SECONDS - start))
	msg "Kernel built in $((elapsed / 60))m $((elapsed % 60))s"

	((DO_ZIP)) || return 0
	package
}

main "$@"

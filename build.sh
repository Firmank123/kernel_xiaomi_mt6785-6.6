#!/usr/bin/env bash
#
# Monolithic Linux 6.6 (android15-6.6) kernel build driver for rosemary (MT6785).
#
set -euo pipefail

readonly SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ------------------------------------------------------------------- .env ----
# Optional untracked file with local settings — Telegram credentials, JOBS, a
# different DEFCONFIG, anything listed below. Plain KEY=value lines, '#'
# comments, optional quotes around the value. A variable that is already set
# is left alone, so the environment and the command line still win over the file.
ENV_FILE="${ENV_FILE:-$SRC_DIR/.env}"

load_env() {
	[[ -f $ENV_FILE ]] || return 0

	local line key val
	while IFS= read -r line || [[ -n $line ]]; do
		line="${line%$'\r'}"
		line="${line#"${line%%[![:space:]]*}"}"	# ltrim
		[[ -z $line || $line == '#'* ]] && continue

		line="${line#export }"
		[[ $line == *=* ]] || continue
		key="${line%%=*}" val="${line#*=}"
		key="${key%"${key##*[![:space:]]}"}"	# rtrim key
		val="${val#"${val%%[![:space:]]*}"}"	# ltrim value
		[[ $key =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue

		# One layer of matching quotes is dropped and what is inside kept
		# verbatim; an unquoted value loses trailing blanks. Nothing is
		# expanded — a value is never run through the shell.
		if ((${#val} >= 2)) && [[ ${val:0:1} == "${val: -1}" &&
			(${val:0:1} == '"' || ${val:0:1} == "'") ]]; then
			val="${val:1:${#val}-2}"
		else
			val="${val%"${val##*[![:space:]]}"}"	# rtrim value
		fi

		[[ -n ${!key+x} ]] || export "$key=$val"
	done <"$ENV_FILE"
}
load_env

ARCH="${ARCH:-arm64}"
DEFCONFIG="${DEFCONFIG:-rosemary_66_defconfig}"
OUT="${OUT:-out}"
JOBS="${JOBS:-$(nproc --all)}"
IMAGE="${IMAGE:-Image.gz}"

CODENAME="${CODENAME:-rosemary}"
DEVICE_MODEL="${DEVICE_MODEL:-POCO M5s}"
KERNEL_NAME="${KERNEL_NAME:-Frile66}"

CLANG_DIR="${CLANG_DIR:-$SRC_DIR/clang-llvm/bin}"
GCC64_DIR="${GCC64_DIR:-$SRC_DIR/gcc64/bin}"
GCC32_DIR="${GCC32_DIR:-$SRC_DIR/gcc32/bin}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
CROSS_COMPILE_ARM32="${CROSS_COMPILE_ARM32:-arm-linux-gnueabihf-}"

AK3_DIR="${AK3_DIR:-$SRC_DIR/AnyKernel3}"
ZIP_DIR="${ZIP_DIR:-release}"
LOG="${LOG:-$OUT/build.log}"

KCONFIG_EXT_PREFIX="${KCONFIG_EXT_PREFIX:-kernel_device_modules-6.6/}"
DEVICE_MODULES_REL_DIR="${DEVICE_MODULES_REL_DIR:-kernel_device_modules-6.6}"
MTK_DTSTREE="${MTK_DTSTREE:-$DEVICE_MODULES_REL_DIR/arch/$ARCH/boot/dts}"

export TZ="${TZ:-Asia/Jakarta}"
#export KBUILD_BUILD_TIMESTAMP="${KBUILD_BUILD_TIMESTAMP:-$(date)}"
[[ -n "${KBUILD_BUILD_USER:-}"  ]] && export KBUILD_BUILD_USER
[[ -n "${KBUILD_BUILD_HOST:-}"  ]] && export KBUILD_BUILD_HOST

# Telegram reporting is opt-in: set both in $ENV_FILE (or the environment) to
# enable it. Uses telegram.sh (.tools/telegram, PATH, or $TELEGRAM_BIN) when
# available, and falls back to curl against the Telegram Bot API.
TELEGRAM_TOKEN="${TELEGRAM_TOKEN:-}"
TELEGRAM_CHAT="${TELEGRAM_CHAT:-}"
TELEGRAM_BIN="${TELEGRAM_BIN:-$SRC_DIR/.tools/telegram}"
[[ -x $TELEGRAM_BIN ]] || TELEGRAM_BIN="$(command -v telegram || true)"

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
      --adb-insecure       set ro.adb.secure=0 in staged AnyKernel3 ramdisk (bring-up only)
  -h, --help               this message

Environment overrides: DEFCONFIG OUT JOBS KERNEL_NAME CODENAME DEVICE_MODEL
  CLANG_DIR GCC64_DIR GCC32_DIR AK3_DIR ZIP_DIR LOG
  KBUILD_BUILD_USER KBUILD_BUILD_HOST TELEGRAM_TOKEN TELEGRAM_CHAT
  TELEGRAM_BIN

Any of those can also live in $ENV_FILE as KEY=value lines; the environment
takes precedence over the file.
EOF
}

DO_CLEAN=0
DEFCONFIG_ONLY=0
DO_ZIP=1
ADB_INSECURE="${ADB_INSECURE:-0}"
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
	--adb-insecure)   ADB_INSECURE=1; shift ;;
	-h | --help)      usage; exit 0 ;;
	*)                usage >&2; die "unknown option: $1" ;;
	esac
done

setup_toolchain() {
	local clang="$CLANG_DIR/clang"
	[[ -x $clang ]] || die "missing clang: $clang"

	local has_gcc64=0 has_gcc32=0
	[[ -x "$GCC64_DIR/${CROSS_COMPILE}gcc" ]] && has_gcc64=1
	[[ -x "$GCC32_DIR/${CROSS_COMPILE_ARM32}gcc" ]] && has_gcc32=1

	local tc_path="$CLANG_DIR"
	((has_gcc64)) && tc_path="$tc_path:$GCC64_DIR"
	((has_gcc32)) && tc_path="$tc_path:$GCC32_DIR"
	export PATH="$tc_path:$PATH"

	CC_VERSION="$("$clang" --version | head -1)"
	export KBUILD_COMPILER_STRING="$CC_VERSION"

	MAKE_ARGS=(
		"ARCH=$ARCH"
		"O=$OUT"
		LLVM=1
		LLVM_IAS=1
		CC=clang
		LD=ld.lld
		"KCONFIG_EXT_PREFIX=$KCONFIG_EXT_PREFIX"
		"DEVICE_MODULES_REL_DIR=$DEVICE_MODULES_REL_DIR"
	)

	if ((has_gcc64 || has_gcc32)); then
		msg "Toolchain: Clang + GCC${has_gcc64:+ (64-bit)}${has_gcc32:+ (32-bit)}"
		((has_gcc64)) && MAKE_ARGS+=(
			"CLANG_TRIPLE=$CROSS_COMPILE"
			"CROSS_COMPILE=$CROSS_COMPILE"
		)
		((has_gcc32)) && MAKE_ARGS+=(
			"CROSS_COMPILE_ARM32=$CROSS_COMPILE_ARM32"
			"CROSS_COMPILE_COMPAT=$CROSS_COMPILE_ARM32"
		)
		if command -v gcc >/dev/null 2>&1 && command -v g++ >/dev/null 2>&1; then
			MAKE_ARGS+=(HOSTCC=gcc HOSTCXX=g++)
		else
			MAKE_ARGS+=(HOSTCC=clang HOSTCXX=clang++)
		fi
	else
		msg "Toolchain: Full Clang/LLVM (no GCC cross-toolchain found)"
		MAKE_ARGS+=(
			AR=llvm-ar
			NM=llvm-nm
			OBJCOPY=llvm-objcopy
			OBJDUMP=llvm-objdump
			READELF=llvm-readelf
			STRIP=llvm-strip
			HOSTCC=clang
			HOSTCXX=clang++
		)
	fi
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
	run_make "dtstree=$MTK_DTSTREE" dtbs || return 1
	local dtbo="$OUT/$MTK_DTSTREE/mediatek/rosemary.dtbo"
	if [[ -f "$dtbo" ]]; then
		python3 "$SRC_DIR/scripts/mkdtboimg.py" create "$OUT/dtbo.img" \
			--page_size=2048 --id=0 "$dtbo" || return 1
		msg "Packed $OUT/dtbo.img"
	fi
}

package() {
	local image="$OUT/arch/$ARCH/boot/$IMAGE"
	[[ -f $image ]] || die "$image was not produced"
	[[ -d $AK3_DIR ]] || die "AnyKernel3 template missing at $AK3_DIR"

	local stamp zip stage
	stamp="$(date +%Y%m%d-%H%M)"
	local suffix=""
	((ADB_INSECURE)) && suffix="-insecure_adb"
	ZIP_NAME="$KERNEL_NAME-$CODENAME-$(git -C "$SRC_DIR" rev-parse --short HEAD)-$stamp$suffix.zip"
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
	if [[ -f "$stage/dtb" ]] && ! grep -q 'SPLITIMG/dtb' "$stage/anykernel.sh"; then
		grep -q '^write_boot;' "$stage/anykernel.sh" ||
			die "cannot inject dtb handling: '^write_boot;' not found in $stage/anykernel.sh"
		sed -i '/^write_boot;/i \
if [ -f "$AKHOME/dtb" ]; then\
  rm -f "$SPLITIMG/kernel_dtb";\
  cp -f "$AKHOME/dtb" "$SPLITIMG/dtb";\
fi;' "$stage/anykernel.sh"
	fi
	if ((ADB_INSECURE)); then
		grep -q '^write_boot;' "$stage/anykernel.sh" ||
			die "cannot inject adb insecure patch: '^write_boot;' not found in $stage/anykernel.sh"
		sed -i '/^write_boot;/i \
for p in $(grep -rl "^ro\\.adb\\.secure=" "$RAMDISK" 2>/dev/null); do\
  patch_prop "$p" ro.adb.secure 0;\
done;\
[ -f "$RAMDISK/prop.default" ] && patch_prop "$RAMDISK/prop.default" ro.adb.secure 0;\
[ -f "$RAMDISK/system/etc/ramdisk/build.prop" ] && patch_prop "$RAMDISK/system/etc/ramdisk/build.prop" ro.adb.secure 0;' "$stage/anykernel.sh"
	fi

	mkdir -p "$SRC_DIR/$ZIP_DIR"
	zip="$SRC_DIR/$ZIP_DIR/$ZIP_NAME"
	(cd "$stage" && zip -qr9 "$zip" . -x '*placeholder' '*.zip')
	msg "Packaged $ZIP_DIR/$ZIP_NAME"
}

# ---------------------------------------------------------------- notify ----
telegram_enabled() {
	[[ -n $TELEGRAM_TOKEN && -n $TELEGRAM_CHAT ]] || return 1
	[[ -x ${TELEGRAM_BIN:-} ]] || command -v curl >/dev/null 2>&1
}

html_escape() {
	local s="$1"
	if shopt -q patsub_replacement 2>/dev/null; then
		s="${s//&/\&amp;}"
		s="${s//</\&lt;}"
		s="${s//>/\&gt;}"
	else
		s="${s//&/&amp;}"
		s="${s//</&lt;}"
		s="${s//>/&gt;}"
	fi
	printf '%s' "$s"
}

tg_api_ok() {
	grep -q '"ok"[[:space:]]*:[[:space:]]*true' <<<"$1"
}

notify() { # notify <text>
	telegram_enabled || return 0
	if [[ -x ${TELEGRAM_BIN:-} ]]; then
		TELEGRAM_TOKEN="$TELEGRAM_TOKEN" TELEGRAM_CHAT="$TELEGRAM_CHAT" \
			"$TELEGRAM_BIN" -H -D "$1" || warn "telegram message failed"
		return 0
	fi

	local resp
	resp="$(curl -sS --max-time 30 \
		"https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage" \
		--data-urlencode "chat_id=$TELEGRAM_CHAT" \
		--data-urlencode "parse_mode=HTML" \
		--data-urlencode "disable_web_page_preview=true" \
		--data-urlencode "text=$1" 2>&1)" && tg_api_ok "$resp" ||
		warn "telegram message failed: $resp"
}

notify_file() { # notify_file <path> <caption>
	telegram_enabled || return 0
	if [[ -x ${TELEGRAM_BIN:-} ]]; then
		TELEGRAM_TOKEN="$TELEGRAM_TOKEN" TELEGRAM_CHAT="$TELEGRAM_CHAT" \
			"$TELEGRAM_BIN" -H -f "$1" "$2" || warn "telegram upload failed"
		return 0
	fi

	local resp
	resp="$(curl -sS --max-time 300 \
		"https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendDocument" \
		--form-string "chat_id=$TELEGRAM_CHAT" \
		--form-string "parse_mode=HTML" \
		--form-string "caption=$2" \
		-F "document=@$1" 2>&1)" && tg_api_ok "$resp" ||
		warn "telegram upload failed: $resp"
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

	if [[ -n $TELEGRAM_TOKEN && -n $TELEGRAM_CHAT ]] && ! telegram_enabled; then
		warn "neither telegram.sh nor curl found; Telegram reporting is off"
	fi

	local start=$SECONDS
	if telegram_enabled; then
		notify "<b>$(html_escape "$DEVICE_MODEL") [$(html_escape "$CODENAME")]</b>
kernel:   <code>$(html_escape "$KERNEL_NAME")</code>
version:  <code>$(html_escape "$(make -s kernelversion)")</code>
branch:   <code>$(html_escape "$(git rev-parse --abbrev-ref HEAD)")</code>
commit:   <code>$(html_escape "$(git log -1 --pretty='%h %s')")</code>
compiler: <code>$(html_escape "$CC_VERSION")</code>"
	fi

	msg "Building $IMAGE with $JOBS jobs ($CC_VERSION)"
	if ! { run_make "$IMAGE" && build_mtk_dtbs; }; then
		notify_file "$LOG" "❌ <b>$(html_escape "$CODENAME")</b> build failed"
		die "build failed — see $LOG"
	fi

	local elapsed=$((SECONDS - start))
	msg "Kernel built in $((elapsed / 60))m $((elapsed % 60))s"

	((DO_ZIP)) || return 0
	package
	notify_file "$ZIP_DIR/$ZIP_NAME" \
		"✅ <b>$(html_escape "$CODENAME")</b> in $((elapsed / 60))m $((elapsed % 60))s | SHA1 <code>$(sha1sum "$ZIP_DIR/$ZIP_NAME" | cut -d' ' -f1)</code>"
}

main "$@"

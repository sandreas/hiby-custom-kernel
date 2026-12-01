
#!/bin/bash
# Builds the HiBy X1600 kernel or a single external kernel module.
#
# Usage:
#   ./build.sh --model r1
#   ./build.sh --model r1 --module sa_earpods_adc
#
# Options:
#   --model MODEL      Board (required)
#   --name NAME        Build name (default: model)
#   --module NAME      Build only this external module
#   --fragment FILE    Additional config fragment (repeatable)
#   --patch FILE       Additional patch (repeatable)
#   --menuconfig       Open menuconfig before building
#   --jobs N           Parallel jobs (default: CPUs)

set -euo pipefail

KIT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=$(dirname "$KIT")
OUT=$KIT/out

# Build directory
if [ -n "${BUILD_DIR:-}" ]; then
    BUILD=$BUILD_DIR
elif [ -d /build ] && [ -w /build ]; then
    BUILD=/build
else
    BUILD=$KIT/build
fi

mkdir -p "$BUILD"
BUILD=$(cd "$BUILD" && pwd)

# Arguments
MODEL=
NAME=
MODULE=
FRAGMENTS=()
PATCHES=()
MENUCONFIG=0
JOBS=$(nproc)

usage() {
    echo "Usage: $0 --model MODEL [options]"
    echo
    echo "Options:"
    echo "  --model MODEL      Board (required)"
    echo "  --name NAME        Build name"
    echo "  --module NAME      Build only one external module"
    echo "  --fragment FILE    Additional config fragment"
    echo "  --patch FILE       Additional patch"
    echo "  --menuconfig       Open menuconfig"
    echo "  --jobs N           Parallel jobs"
}

require_value() {
    if [ $# -lt 2 ] || [ -z "$2" ]; then
        echo "Missing value for $1" >&2
        exit 2
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --model)
            require_value "$@"
            MODEL=$2
            shift
            ;;
        --name)
            require_value "$@"
            NAME=$2
            shift
            ;;
        --module)
            require_value "$@"
            MODULE=$2
            shift
            ;;
        --fragment)
            require_value "$@"
            FRAGMENTS+=("$2")
            shift
            ;;
        --patch)
            require_value "$@"
            PATCHES+=("$2")
            shift
            ;;
        --menuconfig)
            MENUCONFIG=1
            ;;
        --jobs)
            require_value "$@"
            JOBS=$2
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

# Validate model
if [ -z "$MODEL" ] || [ ! -d "$KIT/boards/$MODEL" ]; then
    echo "--model is one of: $(ls "$KIT/boards" | tr '\n' ' ')" >&2
    exit 2
fi

BOARD=$KIT/boards/$MODEL
NAME=${NAME:-$MODEL}

# Validate module name
if [ -n "$MODULE" ]; then
    if [[ ! "$MODULE" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        echo "Invalid module name: $MODULE" >&2
        exit 2
    fi

    if [ ! -f "$KIT/modules/$MODULE/Makefile" ] &&
       [ ! -f "$BOARD/modules/$MODULE/Makefile" ]; then
        echo "Module not found: $MODULE" >&2
        exit 2
    fi
fi

mkdir -p "$OUT"

LOG=$OUT/build-$NAME.log
exec > >(tee "$LOG") 2>&1

echo "=== build $NAME ($MODEL) ==="
echo "=== date: $(date) ==="

if [ -n "$MODULE" ]; then
    echo "=== MODULE-ONLY BUILD: $MODULE ==="
else
    echo "=== FULL KERNEL BUILD ==="
fi

# ---------------------------------------------------------------------------
# SDK
# ---------------------------------------------------------------------------

SDK=$(ls -d "$BUILD"/sdk/*/ 2>/dev/null | head -1 || true)

if [ -z "$SDK" ] || [ ! -d "$SDK/kernel/kernel-4.4.94" ]; then

    TAR=$(ls \
        "$WORK"/ingenic-linux-kernel4.4.94-x1600-*.tar.bz2 \
        "$KIT"/ingenic-linux-kernel4.4.94-x1600-*.tar.bz2 \
        2>/dev/null | head -1 || true)

    [ -n "$TAR" ] || {
        echo "No SDK tarball found." >&2
        exit 1
    }

    BZ=bzip2
    command -v lbzip2 >/dev/null && BZ=lbzip2

    echo "=== extracting SDK ==="

    rm -rf "$BUILD/sdk"
    mkdir -p "$BUILD/sdk"

    tar -I "$BZ" -xf "$TAR" -C "$BUILD/sdk" --wildcards \
        '*/kernel/kernel-4.4.94/*' \
        '*/prebuilts/toolchains/mips-gcc720-glibc229/*'

    SDK=$(ls -d "$BUILD"/sdk/*/ | head -1)
fi

SDK=${SDK%/}

TOOLCHAIN=$SDK/prebuilts/toolchains/mips-gcc720-glibc229

[ -x "$TOOLCHAIN/bin/mips-linux-gnu-gcc" ] || {
    echo "Toolchain missing: $TOOLCHAIN" >&2
    exit 1
}

export PATH=$TOOLCHAIN/bin:$PATH

# ---------------------------------------------------------------------------
# Kernel source tree
# ---------------------------------------------------------------------------

SRC=$BUILD/src

echo "=== preparing kernel source tree ==="

rsync -a --delete "$SDK/kernel/kernel-4.4.94/" "$SRC/"

cd "$SRC"

MK=(
    make
    ARCH=mips
    CROSS_COMPILE=mips-linux-gnu-
    "HOSTCC=gcc -fcommon"
)

"${MK[@]}" mrproper >/dev/null

# Match stock kernel vermagic
printf '+\n' > .scmversion

# ---------------------------------------------------------------------------
# Patches
# ---------------------------------------------------------------------------

echo "=== patches ==="

for p in "$KIT"/patches/0*.patch; do
    [ -f "$p" ] || continue
    echo "  $(basename "$p")"
    patch -p1 -s < "$p"
done

for p in "${PATCHES[@]}"; do
    echo "  $p"
    patch -p1 -s < "$KIT/patches/$p"
done

# ---------------------------------------------------------------------------
# Kernel configuration and device tree
# ---------------------------------------------------------------------------

echo "=== defconfig + device tree: $MODEL ==="

"${MK[@]}" x1600_halley6_module_base_linux_sfc_nand_defconfig >/dev/null

DTS=arch/mips/boot/dts/ingenic/x1600_halley6_module_base.dts

[ -f "$DTS" ] || {
    echo "Missing device tree: $DTS" >&2
    exit 1
}

if [ ! -f "$BOARD/stock.dtb" ]; then
    echo "Missing boards/$MODEL/stock.dtb" >&2
    echo "Extract it using tools/extract-stock.py $MODEL"
    exit 1
fi

dtc -q -I dtb -O dts -o "$DTS" "$BOARD/stock.dtb"

sed -i 's/\\0/", "/g' "$DTS"

# ---------------------------------------------------------------------------
# Config fragments
# ---------------------------------------------------------------------------

echo "=== config fragments ==="

"${MK[@]}" olddefconfig >/dev/null

MERGE=("$KIT/configs/$MODEL-required.config")

for f in "${FRAGMENTS[@]}"; do
    MERGE+=("$KIT/configs/$f")
done

for f in "${MERGE[@]}"; do
    [ -f "$f" ] || {
        echo "Missing config fragment: $f" >&2
        exit 1
    }
done

./scripts/kconfig/merge_config.sh \
    -m -O . .config "${MERGE[@]}" |
    grep -E "^(Value|Previous|New|WARNING|warning)" || true

"${MK[@]}" olddefconfig >/dev/null

if [ "$MENUCONFIG" = 1 ]; then
    "${MK[@]}" menuconfig

    ./scripts/kconfig/merge_config.sh \
        -m -O . .config "${MERGE[@]}" >/dev/null

    "${MK[@]}" olddefconfig >/dev/null
fi

# ---------------------------------------------------------------------------
# Verify requested configuration
# ---------------------------------------------------------------------------

echo "=== requested config options ==="

LOST=0

for f in "${MERGE[@]}"; do
    while IFS= read -r line; do

        case "$line" in
            CONFIG_*=*)
                opt=${line%%=*}
                want=$line
                ;;
            "# CONFIG_"*" is not set")
                opt=${line#\# }
                opt=${opt%% *}
                want=""
                ;;
            *)
                continue
                ;;
        esac

        have=$(grep -E "^$opt=" .config || true)

        if [ "$have" != "$want" ]; then
            echo "  $(basename "$f"): requested '${want:-$opt off}', got '${have:-off}'"
            LOST=1
        fi

    done < "$f"
done

[ "$LOST" = 0 ] && echo "  none"

# ---------------------------------------------------------------------------
# Verify kernel configuration
# ---------------------------------------------------------------------------

echo "=== vermagic options ==="

for o in PREEMPT MODULE_UNLOAD CPU_MIPS32_R2 32BIT; do
    grep -q "^CONFIG_$o=y" .config || {
        echo "ABORT: CONFIG_$o must be y" >&2
        exit 1
    }
done

grep -q "^CONFIG_MODVERSIONS=y" .config && {
    echo "ABORT: MODVERSIONS would refuse the HiBy modules" >&2
    exit 1
}

echo "  ok"

# ---------------------------------------------------------------------------
# Output directories
# ---------------------------------------------------------------------------

MODDIR=$OUT/modules-$NAME
EXTDIR=$BUILD/ext

rm -rf "$MODDIR" "$EXTDIR"
mkdir -p "$MODDIR" "$EXTDIR"

# ---------------------------------------------------------------------------
# MODULE-ONLY BUILD
# ---------------------------------------------------------------------------

if [ -n "$MODULE" ]; then

    echo "=== preparing kernel build environment ==="

    # Generate headers and scripts without compiling xImage.
    "${MK[@]}" modules_prepare

    # Locate external module
    MODSRC=

    if [ -f "$KIT/modules/$MODULE/Makefile" ]; then
        MODSRC=$KIT/modules/$MODULE
    elif [ -f "$BOARD/modules/$MODULE/Makefile" ]; then
        MODSRC=$BOARD/modules/$MODULE
    fi

    [ -n "$MODSRC" ] || {
        echo "Module source not found: $MODULE" >&2
        exit 1
    }

    echo "=== building external module: $MODULE ==="

    cp -a "$MODSRC" "$EXTDIR/$MODULE"

    "${MK[@]}" \
        M="$EXTDIR/$MODULE" \
        HIBY_MODEL="$MODEL" \
        modules

    MODULE_KO="$EXTDIR/$MODULE/$MODULE.ko"

    [ -f "$MODULE_KO" ] || {
        echo "ERROR: expected module not generated: $MODULE_KO" >&2
        exit 1
    }

    cp "$MODULE_KO" "$MODDIR/"

    echo "=== module build complete ==="

    # modules_prepare does not generate a complete System.map or
    # kernel Module.symvers. Therefore the full-build symbol audit
    # is intentionally skipped here.
    echo "NOTE: full kernel symbol audit skipped in module-only mode."
    echo "      Verify unresolved symbols against the target kernel."

    echo
    echo "BUILD_OK -> $MODDIR/$MODULE.ko"

# ---------------------------------------------------------------------------
# FULL KERNEL BUILD
# ---------------------------------------------------------------------------

else

    echo "=== building xImage with $JOBS jobs ==="

    time "${MK[@]}" -j"$JOBS" xImage

    cp arch/mips/boot/zcompressed/xImage "$OUT/xImage-$NAME"
    cp System.map "$OUT/System.map-$NAME"
    cp .config "$OUT/config-$NAME"

    # In-tree kernel modules
    if grep -q '=m$' .config; then
        echo "=== building kernel modules ==="

        "${MK[@]}" -j"$JOBS" modules

        find . -name '*.ko' -exec cp {} "$MODDIR/" \;
    fi

    # External modules
    for d in "$KIT"/modules/*/ "$BOARD"/modules/*/; do

        [ -f "$d/Makefile" ] || continue

        m=$(basename "$d")

        echo "=== building external module: $m ==="

        cp -a "$d" "$EXTDIR/$m"

        "${MK[@]}" \
            M="$EXTDIR/$m" \
            HIBY_MODEL="$MODEL" \
            modules

        cp "$EXTDIR/$m"/*.ko "$MODDIR/"
    done

    # -----------------------------------------------------------------------
    # Symbol audit
    # -----------------------------------------------------------------------

    if compgen -G "$MODDIR/*.ko" >/dev/null; then

        echo "=== checking unresolved module symbols ==="

        PROVIDED=$(mktemp)

        {
            awk '{print $3}' System.map

            for k in "$MODDIR"/*.ko; do
                mips-linux-gnu-nm "$k" |
                    sed -n 's/.* __ksymtab_//p'
            done

            grep -v '^#' "$BOARD/hiby-exports.txt"

        } | sort -u > "$PROVIDED"

        MISSING=0

        for k in "$MODDIR"/*.ko; do

            for s in $(
                mips-linux-gnu-nm -u "$k" |
                awk '{print $2}' |
                sort -u |
                comm -23 - "$PROVIDED"
            ); do
                echo "  $(basename "$k"): $s"
                MISSING=1
            done

        done

        [ "$MISSING" = 0 ] && echo "  none"

        rm -f "$PROVIDED"
    fi

    # -----------------------------------------------------------------------
    # Compare against stock kernel
    # -----------------------------------------------------------------------

    echo "=== checking against stock kernel ==="

    python3 "$KIT/tools/compare.py" \
        --kit "$KIT" \
        --tree "$SRC" \
        --name "$NAME" \
        --model "$MODEL" |
        tee "$OUT/report-$NAME.txt"

    echo
    echo "BUILD_OK -> out/xImage-$NAME"
    echo "            out/report-$NAME.txt"
    echo "            out/modules-$NAME"

fi


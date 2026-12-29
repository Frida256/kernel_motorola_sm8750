#!/usr/bin/env bash
#
# Standalone kernel build script
# Motorola Edge 70 (roadstr) - SM8750
#

set -Eeuo pipefail

KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$KERNEL_DIR"

# Paths
OUT="$KERNEL_DIR/out"
CLANG_DIR="$KERNEL_DIR/.clang"
TOOLS_DIR="$KERNEL_DIR/.tools/kernel-build-tools"
BASELINE_DIR="${BASELINE_DIR:-$KERNEL_DIR/.baseline}"

# Pinned Clang toolchain
CLANG_URL="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86"
CLANG_REF="29182889399818f97baa65ea238c80e8117981eb"
CLANG_TREE="95fa94380c2c7cc6632328f2bd9c39a8fdad9d31"
CLANG_VERSION="clang-r596125"

# Android kernel build tools
TOOLS_URL="https://android.googlesource.com/kernel/prebuilts/build-tools"

# Build options
JOBS="$(nproc)"
CLEAN=false
CONFIG_ONLY=false
PACKAGE=true
KSU=false

# Colours
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

die() {
    echo -e "${RED}ERROR: $*${NC}" >&2
    exit 1
}

# Parse arguments
while (( $# )); do
    case "$1" in
        --clean)
            CLEAN=true
            shift
            ;;
        --config-only)
            CONFIG_ONLY=true
            shift
            ;;
        --no-zip)
            PACKAGE=false
            shift
            ;;
        --jobs|-j)
            [[ $# -ge 2 && "$2" =~ ^[1-9][0-9]*$ ]] ||
                die "Specify a positive job count"
            JOBS="$2"
            shift 2
            ;;
        --help|-h)
            echo "Usage: ./build.sh [OPTIONS]"
            echo
            echo "  --clean        Clean build"
            echo "  --config-only  Generate and verify configuration"
            echo "  --no-zip       Compile without packaging"
            echo "  --ksu          Enable BakaSU"
            echo "  --jobs N       Set compilation threads"
            exit 0
            ;;
        --ksu)
            KSU=true
            shift
            ;;
        --susfs)
            die "SUSFS is not integrated yet"
            ;;
        *)
            die "Unknown option: $1"
            ;;
    esac
done

# Verify environment
[[ "$(uname -m)" == x86_64 ]] ||
    die "This toolchain requires an x86_64 Linux host"

[[ -f Makefile && -f scripts/kconfig/merge_config.sh ]] ||
    die "Kernel source tree not found"

[[ -s kernel-build-tools.ref ]] ||
    die "Missing kernel-build-tools.ref"

read -r TOOLS_REF < kernel-build-tools.ref

[[ "$TOOLS_REF" =~ ^[0-9a-f]{40}$ ]] ||
    die "Invalid kernel-build-tools revision"

# Check host dependencies
for cmd in git make gcc python3 bc bison flex openssl \
           perl file ld tar awk sed sha256sum; do
    command -v "$cmd" >/dev/null ||
        die "Missing dependency: $cmd"
done

# Clean build
if "$CLEAN"; then
    echo -e "${YELLOW}Cleaning old build output...${NC}"
    rm -rf -- "$OUT"
fi

mkdir -p "$OUT" "$(dirname "$TOOLS_DIR")"

START=$(date +%s)
LOG="$OUT/build-$(date +%Y%m%d-%H%M%S).log"

exec > >(tee "$LOG") 2>&1

trap 'echo "Build failed at line $LINENO; see $LOG" >&2' ERR

# Fetch only required toolchain subtree
fetch_tools() {
    local dir="$1" url="$2" ref="$3" subtree="$4"

    if [[ ! -d "$dir/.git" ]]; then
        [[ ! -e "$dir" ]] ||
            die "$dir exists but is not a Git checkout"

        git init -q "$dir"
        git -C "$dir" remote add origin "$url"
        git -C "$dir" config remote.origin.promisor true
        git -C "$dir" config remote.origin.partialclonefilter blob:none
    fi

    if [[ "$(git -C "$dir" rev-parse --verify HEAD 2>/dev/null || true)" != "$ref" ]]; then
        git -C "$dir" fetch --depth=1 \
            --filter=blob:none --no-tags origin "$ref"

        git -C "$dir" sparse-checkout set --cone "$subtree"
        git -C "$dir" checkout --detach "$ref"
    fi

    [[ "$(git -C "$dir" rev-parse HEAD)" == "$ref" ]] ||
        die "Tool revision mismatch: $dir"
}

# Initialize pinned BakaSU source
echo -e "${BLUE}===== SETTING UP BAKASU =====${NC}"

git submodule update --init --checkout -- KernelSU

BAKASU_REF=$(git ls-files --stage -- KernelSU | awk '{print $2}')

[[ "$(git -C KernelSU rev-parse HEAD)" == "$BAKASU_REF" ]] ||
    die "BakaSU revision mismatch"

[[ -z "$(git -C KernelSU status --porcelain)" ]] ||
    die "BakaSU submodule has local changes"

[[ -f drivers/kernelsu/Kconfig ]] ||
    die "BakaSU driver integration missing"

echo "BakaSU revision: $BAKASU_REF"

# Download toolchains
echo -e "${BLUE}===== SETTING UP TOOLCHAINS =====${NC}"

fetch_tools "$CLANG_DIR" "$CLANG_URL" "$CLANG_REF" "$CLANG_VERSION"

fetch_tools "$TOOLS_DIR" "$TOOLS_URL" "$TOOLS_REF" linux-x86

# Verify exact Clang subtree
[[ "$(git -C "$CLANG_DIR" rev-parse "$CLANG_REF:$CLANG_VERSION")" == "$CLANG_TREE" ]] ||
    die "Clang subtree hash mismatch"

export PATH="$CLANG_DIR/$CLANG_VERSION/bin:$PATH"

PAHOLE="$TOOLS_DIR/linux-x86/bin/pahole"

[[ -x "$CLANG_DIR/$CLANG_VERSION/bin/clang" ]] ||
    die "Clang missing"

[[ -x "$PAHOLE" ]] ||
    die "Pahole missing"

clang --version
"$PAHOLE" --version

"$PAHOLE" --version |
    grep -Eq '(^|[^0-9])v?1\.25([^0-9.]|$)' ||
    die "Expected Pahole 1.25"

# Kernel make arguments
MAKE_ARGS=(
    "O=$OUT"
    ARCH=arm64
    LLVM=1
    LLVM_IAS=1
    "PAHOLE=$PAHOLE"
    KBUILD_BUILD_USER=build-user
    KBUILD_BUILD_HOST=build-host
)

# Motorola configuration fragments
FRAGMENTS=(
    arch/arm64/configs/vendor/sun_perf.config
    arch/arm64/configs/vendor/ext_config/moto-sun.config
    arch/arm64/configs/vendor/ext_config/moto-sun-roadstr.config
)

for f in "${FRAGMENTS[@]}"; do
    [[ -f "$f" ]] || die "Missing configuration fragment: $f"
done

# Generate defconfig
echo -e "${BLUE}===== CONFIGURING KERNEL =====${NC}"

make "${MAKE_ARGS[@]}" gki_defconfig

scripts/kconfig/merge_config.sh \
    -m \
    -O "$OUT" \
    "$OUT/.config" \
    "${FRAGMENTS[@]}"

# Select kernel build variant
if "$KSU"; then
    echo -e "${BLUE}Enabling BakaSU tracepoint support${NC}"

    scripts/config --file "$OUT/.config" \
        --enable KSU \
        --enable KSU_TRACEPOINT_HOOK \
        --disable KSU_MANUAL_HOOK \
        --disable KSU_SUSFS
else
    echo -e "${BLUE}Building vanilla kernel${NC}"

    scripts/config --file "$OUT/.config" --disable KSU
fi

make "${MAKE_ARGS[@]}" olddefconfig

# Verify selected root configuration
if "$KSU"; then
    grep -Fxq 'CONFIG_KSU=y' "$OUT/.config" ||
        die "BakaSU was not enabled"

    grep -Fxq 'CONFIG_KSU_TRACEPOINT_HOOK=y' "$OUT/.config" ||
        die "BakaSU tracepoint hook was not enabled"

    if grep -Eq '^CONFIG_KSU_(SUSFS|MANUAL_HOOK)=y$' "$OUT/.config"; then
        die "Unexpected BakaSU hooking method"
    fi
else
    grep -Fxq '# CONFIG_KSU is not set' "$OUT/.config" ||
        die "BakaSU must remain disabled in vanilla builds"
fi

# Verify critical configuration
for setting in \
    'CONFIG_CLANG_VERSION=220002' \
    'CONFIG_LLD_VERSION=220002' \
    'CONFIG_PAHOLE_VERSION=125' \
    'CONFIG_LOCALVERSION="-4k"' \
    'CONFIG_ARM64_4K_PAGES=y' \
    'CONFIG_LTO_NONE=y' \
    'CONFIG_MODULES=y' \
    'CONFIG_MODVERSIONS=y' \
    'CONFIG_MODULE_SIG=y' \
    '# CONFIG_MODULE_SIG_FORCE is not set' \
    'CONFIG_DEBUG_INFO_BTF=y' \
    'CONFIG_DEBUG_INFO_BTF_MODULES=y'; do

    grep -Fxq "$setting" "$OUT/.config" ||
        die "Configuration mismatch: $setting"
done

if grep -Fxq 'CONFIG_RUST=y' "$OUT/.config"; then
    die "Unexpected Rust configuration; toolchain review required"
fi

# Compare against working ROM configuration
if [[ -f "$BASELINE_DIR/config" ]]; then

    scripts/diffconfig \
        "$BASELINE_DIR/config" \
        "$OUT/.config" > "$OUT/config.diff"

    # Ignore Rust toolchain availability only when Rust is disabled
    if ! grep -Fxq 'CONFIG_RUST=y' "$BASELINE_DIR/config" &&
       ! grep -Fxq 'CONFIG_RUST=y' "$OUT/.config"; then

        sed '/^-RUST_IS_AVAILABLE y$/d'             "$OUT/config.diff" > "$OUT/config.effective.diff"

    else
        cp "$OUT/config.diff" "$OUT/config.effective.diff"
    fi

    if "$KSU"; then
        sed -E '/^\+(KSU|KSU_DEBUG|KSU_FULL_NAME_FORMAT|KSU_DISABLE_MANAGER|KSU_DISABLE_POLICY|KSU_X86_PATCH_SYSCALL_DISPATCHER|KSU_MULTI_MANAGER_SUPPORT|KSU_TRACEPOINT_HOOK|KSU_MANUAL_HOOK|KSU_SUSFS) /d' \
            "$OUT/config.effective.diff" > "$OUT/config.checked.diff"
    else
        sed '/^+KSU n$/d' \
            "$OUT/config.effective.diff" > "$OUT/config.checked.diff"
    fi

    mv "$OUT/config.checked.diff" "$OUT/config.effective.diff"

    if [[ -s "$OUT/config.effective.diff" ]]; then
        cat "$OUT/config.effective.diff"
        die "Generated configuration differs from ROM baseline"
    fi

    echo -e "${GREEN}PASS: ROM configuration matches permitted build variant${NC}"
else
    echo -e "${YELLOW}WARNING: No reference configuration available${NC}"
fi

# Configuration-only mode
if "$CONFIG_ONLY"; then
    echo -e "${GREEN}Configuration successful!${NC}"
    echo "Log: $LOG"
    exit 0
fi

[[ -x pack-ak3.sh || "$PACKAGE" == false ]] ||
    die "Missing executable pack-ak3.sh"

# Compile kernel and in-tree modules
echo -e "${BLUE}===== BUILDING KERNEL =====${NC}"
echo "Using $JOBS threads"

make "${MAKE_ARGS[@]}" -j"$JOBS" Image modules

IMAGE="$OUT/arch/arm64/boot/Image"

[[ -s "$IMAGE" ]] ||
    die "Kernel compilation failed: Image missing"

# Compare exported symbol CRCs against original kernel
if [[ -f "$BASELINE_DIR/Module.symvers" ]]; then

    echo -e "${BLUE}===== VERIFYING MODULE ABI =====${NC}"

    python3 - "$BASELINE_DIR/Module.symvers" "$OUT/Module.symvers" <<'PY'
import sys

def load(path):
    result = {}
    with open(path) as stream:
        for line in stream:
            fields = line.split()
            if len(fields) >= 2:
                result[fields[1]] = fields[0].lower()
    return result

old = load(sys.argv[1])
new = load(sys.argv[2])

missing = sorted(old.keys() - new.keys())
changed = sorted(
    k for k in old.keys() & new.keys()
    if old[k] != new[k]
)

added = len(new.keys() - old.keys())

print("Reference symbols:", len(old))
print("Missing symbols:", len(missing))
print("Changed CRCs:", len(changed))
print("Added symbols:", added)

for name in missing[:30]:
    print("MISSING", name)

for name in changed[:30]:
    print("CHANGED", name, old[name], new[name])

if missing or changed:
    sys.exit("Export CRC comparison failed; do not flash")

print("PASS: Reference exports and CRCs preserved")
PY

else
    echo -e "${YELLOW}WARNING: No ABI baseline available${NC}"
fi

echo -e "${GREEN}===== KERNEL BUILD SUCCESSFUL =====${NC}"

cat "$OUT/include/config/kernel.release"
ls -lh "$IMAGE"
sha256sum "$IMAGE"

# Automatically package flashable ZIP
if "$PACKAGE"; then
    echo -e "${BLUE}Generating AnyKernel3 ZIP...${NC}"
    BUILD_VARIANT=Vanilla

    if "$KSU"; then
        BUILD_VARIANT=BakaSU
    fi

    KERNEL_VARIANT="$BUILD_VARIANT" ./pack-ak3.sh "$IMAGE"
fi

END=$(date +%s)

echo -e "${GREEN}Completed in $((END - START)) seconds${NC}"
echo "Log: $LOG"


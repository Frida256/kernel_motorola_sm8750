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
SUSFS=false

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

# Standalone cleanup command
if [[ "${1:-}" == "--cleanup" ]]; then
    [[ $# -eq 1 ]] || die "Cleanup must be run separately"

    echo -e "${BLUE}===== EQUINOX CLEANUP =====${NC}"

    # Back up flashable ZIPs, checksums and logs
    if [[ -d "$OUT" ]]; then
        BACKUP="$HOME/roadstr-work/kernel-backups/$(date +%Y%m%d-%H%M%S)"

        mkdir -p "$BACKUP"

        find "$OUT" -maxdepth 1 -type f \
            \( -name '*.zip' -o -name '*.sha256' -o -name '*.log' \) \
            -exec cp -a -t "$BACKUP" -- {} +

        echo "Artifacts backed up to: $BACKUP"
    fi

    # Remove generated output and cached tools
    rm -rf -- "$OUT" "$CLANG_DIR" "$KERNEL_DIR/.tools"

    echo "Build output removed"
    echo "Clang toolchain removed"
    echo "Cached utilities removed"

    echo -e "${GREEN}Cleanup completed successfully!${NC}"
    exit 0
fi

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
            echo "  --cleanup      Remove build output and cached tools, then exit"
            echo "  --config-only  Generate and verify configuration"
            echo "  --no-zip       Compile without packaging"
            echo "  --ksu          Enable BakaSU + SUSFS"
            echo "  --ksu-only     Enable BakaSU without SUSFS"
            echo "  --jobs N       Set compilation threads"
            exit 0
            ;;
        --ksu)
            KSU=true
            SUSFS=true
            shift
            ;;
        --ksu-only)
            KSU=true
            SUSFS=false
            shift
            ;;
        --susfs)
            die "Use --ksu to enable BakaSU + SUSFS"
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
if "$SUSFS"; then
    echo -e "${BLUE}Enabling BakaSU + SUSFS${NC}"

    scripts/config --file "$OUT/.config" \
        --enable KSU \
        --disable KSU_TRACEPOINT_HOOK \
        --disable KSU_MANUAL_HOOK \
        --enable KSU_SUSFS \
        --disable KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS

elif "$KSU"; then
    echo -e "${BLUE}Enabling BakaSU tracepoint support${NC}"

    scripts/config --file "$OUT/.config" \
        --enable KSU \
        --enable KSU_TRACEPOINT_HOOK \
        --disable KSU_MANUAL_HOOK \
        --disable KSU_SUSFS
else
    echo -e "${BLUE}Building Equinox vanilla kernel${NC}"

    scripts/config --file "$OUT/.config" --disable KSU
fi

make "${MAKE_ARGS[@]}" olddefconfig

# Verify selected build variant
if "$KSU"; then
    grep -Fxq 'CONFIG_KSU=y' "$OUT/.config" ||
        die "BakaSU was not enabled"

    if "$SUSFS"; then
        grep -Fxq 'CONFIG_KSU_SUSFS=y' "$OUT/.config" ||
            die "SUSFS was not enabled"

        if grep -Eq '^CONFIG_KSU_(TRACEPOINT_HOOK|MANUAL_HOOK)=y$' "$OUT/.config"; then
            die "Unexpected BakaSU hook selected"
        fi

        grep -Fxq '# CONFIG_KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS is not set' \
            "$OUT/.config" ||
            die "Unexpected compile-time symbol hiding"

        for feature in SUS_PATH SUS_MOUNT SUS_KSTAT SPOOF_UNAME \
                       ENABLE_LOG SPOOF_CMDLINE_OR_BOOTCONFIG \
                       OPEN_REDIRECT SUS_MAP PRIORITY_UID_FILTER; do
            grep -Fxq "CONFIG_KSU_SUSFS_${feature}=y" "$OUT/.config" ||
                die "Missing SUSFS feature: $feature"
        done
    else
        grep -Fxq 'CONFIG_KSU_TRACEPOINT_HOOK=y' "$OUT/.config" ||
            die "BakaSU tracepoint hook was not enabled"

        if grep -Eq '^CONFIG_KSU_(SUSFS|MANUAL_HOOK)=y$' "$OUT/.config"; then
            die "Unexpected BakaSU hook selected"
        fi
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
    'CONFIG_LOCALVERSION="-4k-Equinox"' \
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

    # Permit the Equinox kernel branding
    sed -i -E '/^[[:space:]]*LOCALVERSION "-4k" -> "-4k-Equinox"$/d' \
        "$OUT/config.effective.diff"

    if "$SUSFS"; then
        sed -i -E \
            '/^\+KSU_SUSFS_(SUS_PATH|SUS_MOUNT|SUS_KSTAT|SPOOF_UNAME|ENABLE_LOG|SPOOF_CMDLINE_OR_BOOTCONFIG|OPEN_REDIRECT|SUS_MAP|PRIORITY_UID_FILTER) y$/d; /^\+KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS n$/d' \
            "$OUT/config.effective.diff"
    fi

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

# Package kernel using our pinned AnyKernel3 fork
package_kernel() (
    set -Eeuo pipefail

    local image="$1"
    local variant="$2"
    local url="https://github.com/Frida256/AnyKernel3.git"
    local cache="$KERNEL_DIR/.tools/AnyKernel3"
    local ref stage version zip_path

    for cmd in zip unzip; do
        command -v "$cmd" >/dev/null ||
            die "Missing packaging dependency: $cmd"
    done

    [[ -s anykernel3.ref ]] ||
        die "Missing anykernel3.ref"

    read -r ref < anykernel3.ref

    [[ "$ref" =~ ^[0-9a-f]{40}$ ]] ||
        die "Invalid AnyKernel3 revision"

    echo -e "${BLUE}===== PACKAGING KERNEL =====${NC}"

    # Validate ARM64 kernel Image
    python3 - "$image" <<'IMG_CHECK'
import sys

with open(sys.argv[1], "rb") as f:
    f.seek(56)
    if f.read(4) != b"ARM\x64":
        sys.exit("Invalid ARM64 kernel Image")

print("PASS: ARM64 kernel Image verified")
IMG_CHECK

    # Clone our device-specific fork
    if [[ ! -d "$cache/.git" ]]; then
        git clone --depth=1 --no-checkout \
            --branch roadstr-arm64 \
            "$url" "$cache"
    fi

    [[ "$(git -C "$cache" remote get-url origin)" == "$url" ]] ||
        die "Incorrect AnyKernel3 remote"

    # Fetch pinned revision if missing
    if ! git -C "$cache" cat-file -e "${ref}^{commit}" 2>/dev/null; then
        git -C "$cache" fetch --depth=1 origin "$ref"
    fi

    stage="$(mktemp -d "$OUT/stage.XXXXXX")"
    trap 'rm -rf -- "$stage"' EXIT

    # Extract only the required installer files
    git -C "$cache" archive "$ref" \
        anykernel.sh META-INF tools LICENSE ARM64-TOOLS.sha256 |
        tar -xf - -C "$stage"

    # Verify bundled utilities
    (
        cd "$stage"
        sha256sum -c ARM64-TOOLS.sha256
    )

    for tool in busybox magiskboot magiskpolicy; do
        [[ -x "$stage/tools/$tool" ]] ||
            die "Missing executable: $tool"

        file "$stage/tools/$tool" |
            grep -q 'ELF 64-bit.*ARM aarch64' ||
            die "$tool is not ARM64"
    done

    cp "$image" "$stage/Image"

    version="$(make -s -C "$KERNEL_DIR" kernelversion)"
    local suffix=""

    case "$variant" in
        Vanilla)
            suffix=""
            ;;
        BakaSU|BakaSU-SUSFS)
            suffix="-$variant"
            ;;
        *)
            die "Unknown kernel variant: $variant"
            ;;
    esac

    zip_path="$OUT/Equinox-Roadstr-${version}${suffix}-$(date +%Y%m%d-%H%M%S).zip"

    [[ ! -e "$zip_path" ]] ||
        die "ZIP already exists"

    (
        cd "$stage"

        zip -qr9 package.zip \
            Image anykernel.sh META-INF tools LICENSE
    )

    unzip -tq "$stage/package.zip"

    mv "$stage/package.zip" "$zip_path"

    sha256sum "$zip_path" > "$zip_path.sha256"

    echo -e "${GREEN}===== PACKAGING SUCCESSFUL =====${NC}"
    echo "AnyKernel3 revision: $ref"
    ls -lh "$zip_path"
)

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

    if "$SUSFS"; then
        BUILD_VARIANT=BakaSU-SUSFS
    elif "$KSU"; then
        BUILD_VARIANT=BakaSU
    fi

    package_kernel "$IMAGE" "$BUILD_VARIANT"
fi

END=$(date +%s)

echo -e "${GREEN}Completed in $((END - START)) seconds${NC}"
echo "Log: $LOG"


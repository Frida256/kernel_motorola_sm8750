#!/usr/bin/env bash
#
# AnyKernel3 packaging script for Motorola Edge 70 (roadstr)
#

set -euo pipefail

# Paths
KERNEL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${1:-$KERNEL_DIR/out/arch/arm64/boot/Image}"
OUT_DIR="$KERNEL_DIR/out"
AK3_DIR="$KERNEL_DIR/AnyKernel3"
TOOLS_DIR="$KERNEL_DIR/.tools"

# Tool versions
AK3_REF="41f04bdb4ee30a44e429c2c1131d5e8bb32b15f1"
MAGISK_VERSION="30.7"
MAGISK_APK="$TOOLS_DIR/Magisk-v${MAGISK_VERSION}.apk"

# Colours
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

START=$(date +%s)

mkdir -p "$OUT_DIR" "$TOOLS_DIR"

# Check dependencies
for cmd in git zip unzip curl file python3 tar make sha256sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo -e "${RED}Missing dependency: $cmd${NC}"
        exit 1
    fi
done

# Validate kernel image
if [[ ! -s "$IMAGE" ]]; then
    echo -e "${RED}Kernel Image not found: $IMAGE${NC}"
    exit 1
fi

echo -e "${BLUE}Validating kernel Image...${NC}"

python3 - "$IMAGE" <<'PY'
import sys

with open(sys.argv[1], "rb") as f:
    f.seek(56)

    if f.read(4) != b"ARM\x64":
        sys.exit("ERROR: Invalid uncompressed ARM64 kernel Image")

print("ARM64 kernel Image verified")
PY

# Clone AnyKernel3
if [[ ! -d "$AK3_DIR/.git" ]]; then
    echo -e "${YELLOW}Cloning AnyKernel3...${NC}"

    git clone --depth=1 \
        https://github.com/osm0sis/AnyKernel3.git \
        "$AK3_DIR"
else
    echo -e "${GREEN}AnyKernel3 already exists!${NC}"
fi

# Ensure the tested AnyKernel3 revision is available
if ! git -C "$AK3_DIR" cat-file -e "${AK3_REF}^{commit}" 2>/dev/null; then
    git -C "$AK3_DIR" fetch --depth=1 origin "$AK3_REF"
fi

# Download ARM64 tools
if [[ ! -s "$MAGISK_APK" ]]; then
    echo -e "${YELLOW}Downloading ARM64 utilities...${NC}"

    curl -fL --retry 3 \
        "https://github.com/topjohnwu/Magisk/releases/download/v${MAGISK_VERSION}/Magisk-v${MAGISK_VERSION}.apk" \
        -o "$MAGISK_APK.tmp"

    unzip -tq "$MAGISK_APK.tmp"
    mv "$MAGISK_APK.tmp" "$MAGISK_APK"
else
    echo -e "${GREEN}ARM64 utilities already available!${NC}"
fi

# Prepare clean staging directory
STAGE="$(mktemp -d "$OUT_DIR/stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

# Copy required AnyKernel3 files without 32-bit binaries
git -C "$AK3_DIR" archive "$AK3_REF" \
    META-INF tools/ak3-core.sh LICENSE \
    | tar -xf - -C "$STAGE"

# Copy kernel Image
cp "$IMAGE" "$STAGE/Image"

# Extract native ARM64 executables
for tool in busybox magiskboot magiskpolicy; do
    echo -e "${BLUE}Extracting ARM64 $tool...${NC}"

    unzip -p "$MAGISK_APK" \
        "lib/arm64-v8a/lib${tool}.so" \
        > "$STAGE/tools/$tool"

    chmod 755 "$STAGE/tools/$tool"

    if ! file "$STAGE/tools/$tool" | grep -q "ELF 64-bit.*ARM aarch64"; then
        echo -e "${RED}ERROR: $tool is not ARM64${NC}"
        exit 1
    fi
done

echo -e "${GREEN}===== ARM64 TOOLS VERIFIED =====${NC}"
file "$STAGE"/tools/*

# Generate roadstr-specific AnyKernel3 configuration
cat > "$STAGE/anykernel.sh" <<'AK3'
### AnyKernel3 - Motorola Edge 70 (roadstr)

properties() { '
kernel.string=Roadstr Linux Kernel
do.devicecheck=1
do.modules=0
do.systemless=0
do.cleanup=1
do.cleanuponabort=0
device.name1=roadstr
device.name2=
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; }

BLOCK=boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=0;
NO_VBMETA_PARTITION_PATCH=1;
NO_MAGISK_CHECK=1;

. tools/ak3-core.sh;

split_boot;
flash_boot;
AK3

chmod +x "$STAGE/anykernel.sh"

# Generate ZIP name
KERNEL_VERSION="$(make -s -C "$KERNEL_DIR" kernelversion)"
DATE="$(date +%Y%m%d-%H%M%S)"

KERNEL_VARIANT="${KERNEL_VARIANT:-Vanilla}"

case "$KERNEL_VARIANT" in
    Vanilla|BakaSU)
        ;;
    *)
        echo "ERROR: Invalid kernel variant: $KERNEL_VARIANT" >&2
        exit 1
        ;;
esac

ZIP_NAME="Roadstr-${KERNEL_VERSION}-${KERNEL_VARIANT}-${DATE}.zip"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"

# Create flashable ZIP
echo -e "${BLUE}Creating AnyKernel3 ZIP...${NC}"

(
    cd "$STAGE"

    zip -qr9 "$ZIP_PATH" \
        Image \
        anykernel.sh \
        META-INF \
        tools \
        LICENSE
)

# Verify ZIP integrity
unzip -tq "$ZIP_PATH"

# Generate checksum
sha256sum "$ZIP_PATH" > "$ZIP_PATH.sha256"

END=$(date +%s)

echo
echo -e "${GREEN}==========================================${NC}"
echo -e "${GREEN}AnyKernel3 packaging successful!${NC}"
echo -e "${GREEN}==========================================${NC}"
echo "Kernel version: $KERNEL_VERSION"
echo "AnyKernel3 revision: $AK3_REF"
echo "Magisk tools: v$MAGISK_VERSION (ARM64)"
echo "ZIP: $ZIP_PATH"
echo "Completed in $((END - START)) seconds"
echo

ls -lh "$ZIP_PATH"


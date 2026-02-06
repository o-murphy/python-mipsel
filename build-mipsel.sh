#!/usr/bin/env bash
# Build CPython for mipsel-linux-gnu using the repo's build system,
# patch it for Ingenic xburst2 devices, and package as ext2 image.
#
# Usage:
#   ./build_mips.sh [PYTHON_VERSION]
#
# Examples:
#   ./build_mips.sh              # defaults to cpython-3.11
#   ./build_mips.sh cpython-3.12
#   ./build_mips.sh cpython-3.13
#
# Prerequisites:
#   - Docker
#   - patchelf
#   - zstd
#   - mkfs.ext2 (e2fsprogs)
#
# Output:
#   dist/python-mipsel.img — ext2 image ready for FAT32 deployment

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "${SCRIPT_DIR}"

PYTHON="${1:-cpython-3.11}"
PYTHON_MAJMIN="${PYTHON#cpython-}"
TARGET=mipsel-unknown-linux-gnu

# Device-specific dynamic linker path (Ingenic xburst2 / glibc MIPS O32 FP64)
DEVICE_INTERP="/lib/ld-linux-mipsn8.so.1"

DIST="${SCRIPT_DIR}/dist"
EXTRACT_DIR="${DIST}/python"
IMG_FILE="${DIST}/python-${PYTHON_MAJMIN}-mipsel.img"
MNT_DIR="${DIST}/mnt_python"

# ─── Step 1: Build via the repo's build system ──────────────────────────────

echo "==> Building ${PYTHON} for ${TARGET}..."
python3 build-linux.py \
    --target-triple "${TARGET}" \
    --python "${PYTHON}" \
    --options noopt

# ─── Step 2: Extract the tarball ─────────────────────────────────────────────

echo "==> Extracting build artifact..."
rm -rf "${EXTRACT_DIR}"
mkdir -p "${EXTRACT_DIR}"

TARBALL=$(ls -t "${DIST}"/cpython-*-${TARGET}-*.tar.zst 2>/dev/null | head -1)
if [ -z "${TARBALL}" ]; then
    echo "ERROR: No tarball found in ${DIST}/"
    exit 1
fi
echo "  Tarball: ${TARBALL}"
tar -I zstd -xf "${TARBALL}" -C "${EXTRACT_DIR}"

# ─── Step 3: Patch dynamic linker for the device ────────────────────────────

PYTHON_BIN="${EXTRACT_DIR}/python/install/bin/python${PYTHON_MAJMIN}"
if [ ! -f "${PYTHON_BIN}" ]; then
    # Try without minor version
    PYTHON_BIN=$(ls "${EXTRACT_DIR}"/python/install/bin/python${PYTHON_MAJMIN%%.*}* 2>/dev/null | head -1)
fi

if [ -f "${PYTHON_BIN}" ]; then
    echo "==> Patching interpreter to ${DEVICE_INTERP}..."
    CURRENT_INTERP=$(patchelf --print-interpreter "${PYTHON_BIN}" 2>/dev/null || true)
    echo "  Current: ${CURRENT_INTERP}"
    patchelf --set-interpreter "${DEVICE_INTERP}" "${PYTHON_BIN}"
    echo "  Patched: ${DEVICE_INTERP}"

    # Patch all other ELF executables in bin/
    for bin in "${EXTRACT_DIR}"/python/install/bin/*; do
        if file "${bin}" | grep -q "ELF.*MIPS" 2>/dev/null; then
            patchelf --set-interpreter "${DEVICE_INTERP}" "${bin}" 2>/dev/null || true
        fi
    done
else
    echo "WARNING: Python binary not found, skipping interpreter patch"
fi

# ─── Step 4: Create ext2 image ──────────────────────────────────────────────

echo "==> Creating ext2 image..."
INSTALL_SIZE_KB=$(du -sk "${EXTRACT_DIR}/python" | awk '{print $1}')
IMG_SIZE_MB=$(( (INSTALL_SIZE_KB * 120 / 100) / 1024 ))  # +20% headroom
if [ "${IMG_SIZE_MB}" -lt 64 ]; then
    IMG_SIZE_MB=64
fi
echo "  Install size: $(( INSTALL_SIZE_KB / 1024 )) MiB"
echo "  Image size:   ${IMG_SIZE_MB} MiB"

rm -f "${IMG_FILE}"
dd if=/dev/zero of="${IMG_FILE}" bs=1M count=${IMG_SIZE_MB} 2>/dev/null
mkfs.ext2 -F -m 0 -L "python-mipsel" "${IMG_FILE}" > /dev/null 2>&1

mkdir -p "${MNT_DIR}"
sudo mount -o loop "${IMG_FILE}" "${MNT_DIR}"
sudo cp -a "${EXTRACT_DIR}/python/." "${MNT_DIR}/"
sudo chown -R 0:0 "${MNT_DIR}/"
sudo umount "${MNT_DIR}"
rmdir "${MNT_DIR}"

# ─── Step 5: Verify ─────────────────────────────────────────────────────────

echo ""
echo "==> Verifying..."
if [ -f "${PYTHON_BIN}" ]; then
    FILE_INFO=$(file "${PYTHON_BIN}")
    echo "  ${FILE_INFO}"

    echo -n "  Architecture: " && echo "${FILE_INFO}" | grep -q "MIPS" && echo "OK (MIPS)" || echo "FAIL"
    echo -n "  Endianness:   " && echo "${FILE_INFO}" | grep -qi "LSB" && echo "OK (little-endian)" || echo "FAIL"
    echo -n "  Format:       " && echo "${FILE_INFO}" | grep -q "ELF 32-bit" && echo "OK (ELF 32-bit)" || echo "WARN"
    echo -n "  Interpreter:  " && patchelf --print-interpreter "${PYTHON_BIN}" 2>/dev/null || echo "N/A"

    if command -v qemu-mipsel-static &>/dev/null || command -v qemu-mipsel &>/dev/null; then
        QEMU=$(command -v qemu-mipsel-static 2>/dev/null || command -v qemu-mipsel)
        echo -n "  QEMU test:    "
        "${QEMU}" "${PYTHON_BIN}" --version 2>&1 || echo "FAILED"
    fi
fi

IMG_SIZE=$(stat --printf="%s" "${IMG_FILE}" 2>/dev/null || stat -f%z "${IMG_FILE}" 2>/dev/null)
echo ""
echo "============================================================"
echo " Build complete!"
echo ""
echo " Image:   ${IMG_FILE} (${IMG_SIZE_MB} MiB)"
echo " Tarball: ${TARBALL}"
echo ""
echo " Deploy to device:"
echo "   1. Copy python-${PYTHON_MAJMIN}-mipsel.img to FAT32 USB/SD"
echo "   2. mount -o loop /mnt/sdcard/python-${PYTHON_MAJMIN}-mipsel.img /opt/python"
echo "   3. export PATH=/opt/python/install/bin:\$PATH"
echo "   4. python${PYTHON_MAJMIN} --version"
echo "============================================================"

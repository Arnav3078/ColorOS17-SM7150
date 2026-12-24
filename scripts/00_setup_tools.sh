#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLS_BIN="${TOOLS_BIN:-$ROOT_DIR/tools_bin}"
mkdir -p "$TOOLS_BIN"

# Switch away from flaky azure.archive.ubuntu.com mirror when present
sudo sed -i 's|http://azure\.archive\.ubuntu\.com/ubuntu|http://archive.ubuntu.com/ubuntu|g' \
  /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true

APT_OPTS=(-o Acquire::Retries=5 -o Acquire::http::Timeout=20 -o Acquire::ForceIPv4=true)

echo "==> Installing runtime dependencies..."
sudo apt-get "${APT_OPTS[@]}" update -qq
DEBIAN_FRONTEND=noninteractive sudo apt-get "${APT_OPTS[@]}" install -yq --no-install-recommends \
  android-sdk-libsparse-utils attr binutils binutils-aarch64-linux-gnu brotli ca-certificates cpio curl erofs-utils \
  file git gzip jq lz4 python3 python3-pip unzip zip

echo "==> Installing gdown..."
python3 -m pip install --break-system-packages -q gdown requests || \
  python3 -m pip install -q gdown requests

# Fetch AOSP mkbootimg / unpack_bootimg + gki package (required by mkbootimg.py)
if [ ! -x "$TOOLS_BIN/mkbootimg" ] || [ ! -x "$TOOLS_BIN/unpack_bootimg" ] || [ ! -f "$TOOLS_BIN/gki/generate_gki_certificate.py" ]; then
  echo "==> Fetching mkbootimg, unpack_bootimg, and gki module..."
  MKBOOT_TMP="$(mktemp -d)"
  git clone --depth=1 -b lineage-22.2 https://github.com/LineageOS/android_system_tools_mkbootimg.git "$MKBOOT_TMP/mkbootimg"
  cp -a "$MKBOOT_TMP/mkbootimg/mkbootimg.py" "$TOOLS_BIN/mkbootimg"
  cp -a "$MKBOOT_TMP/mkbootimg/unpack_bootimg.py" "$TOOLS_BIN/unpack_bootimg"
  rm -rf "$TOOLS_BIN/gki"
  cp -a "$MKBOOT_TMP/mkbootimg/gki" "$TOOLS_BIN/gki"
  chmod +x "$TOOLS_BIN/mkbootimg" "$TOOLS_BIN/unpack_bootimg"
  rm -rf "$MKBOOT_TMP"
fi

# Build lpmake only when not already restored from actions/cache
if ! command -v lpmake >/dev/null 2>&1 && [ ! -x "$TOOLS_BIN/lpmake" ]; then
  echo "==> Installing build dependencies for lpmake..."
  DEBIAN_FRONTEND=noninteractive sudo apt-get "${APT_OPTS[@]}" install -yq --no-install-recommends \
    cmake g++ libabsl-dev libbrotli-dev libbz2-dev libfmt-dev liblz4-dev \
    libpcre2-dev libprotobuf-dev libudev-dev libusb-1.0-0-dev libzstd-dev \
    ninja-build pkg-config protobuf-compiler zlib1g-dev

  echo "==> Building lpmake from nmeum/android-tools..."
  if ! git config --global user.email >/dev/null 2>&1; then
    git config --global user.name "github-actions[bot]"
    git config --global user.email "41898282+github-actions[bot]@users.noreply.github.com"
  fi
  AT_TMP="$(mktemp -d)"
  git clone --depth=1 --recurse-submodules --shallow-submodules \
    https://github.com/nmeum/android-tools.git "$AT_TMP/android-tools"
  cmake -S "$AT_TMP/android-tools" -B "$AT_TMP/build" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DANDROID_TOOLS_USE_BUNDLED_FMT=ON \
    -DANDROID_TOOLS_ADB_ENABLE_MDNS=OFF
  cmake --build "$AT_TMP/build" --target lpmake lpunpack lpdump -j"$(nproc)"
  cp -a "$AT_TMP/build/vendor/lpmake" "$TOOLS_BIN/lpmake"
  cp -a "$AT_TMP/build/vendor/lpunpack" "$TOOLS_BIN/lpunpack"
  cp -a "$AT_TMP/build/vendor/lpdump" "$TOOLS_BIN/lpdump"
  chmod +x "$TOOLS_BIN/lpmake" "$TOOLS_BIN/lpunpack" "$TOOLS_BIN/lpdump"
  rm -rf "$AT_TMP"
else
  echo "==> Using cached lpmake from $TOOLS_BIN"
fi

echo "==> Verifying required tools..."
for t in brotli mkfs.erofs fsck.erofs dump.erofs simg2img img2simg unzip zip python3 cpio gzip lz4; do
  command -v "$t" >/dev/null 2>&1 || { echo "ERROR: Missing tool $t" >&2; exit 1; }
done
for t in mkbootimg unpack_bootimg lpmake; do
  if ! command -v "$t" >/dev/null 2>&1 && [ ! -x "$TOOLS_BIN/$t" ]; then
    echo "ERROR: Missing tool $t" >&2
    exit 1
  fi
done
echo "==> All tools ready in $TOOLS_BIN"

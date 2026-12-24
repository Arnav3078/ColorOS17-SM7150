#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

DL_DIR="${DL_DIR:-$ROOT_DIR/downloads}"
mkdir -p "$DL_DIR"

DONOR_URL="${DONOR_URL:-}"
BASE_URL="${BASE_URL:-}"
KERNEL_VARIANT="${KERNEL_VARIANT:-ksu}"
KERNEL_TAG="${KERNEL_TAG:-latest}"
INCLUDE_VBMETA="${INCLUDE_VBMETA:-true}"
INCLUDE_FULL_FIRMWARE="${INCLUDE_FULL_FIRMWARE:-false}"

DONOR_ZIP="$DL_DIR/donor_coloros17_a51.zip"
BASE_ZIP="$DL_DIR/base_m51_los.zip"
KERNEL_ZIP="$DL_DIR/lostprime_m51.zip"
FW_DIR="$DL_DIR/m51_firmwares"

download_gdrive() {
  local target="$1"
  local dest="$2"
  local file_id="$target"
  if [[ "$target" =~ /d/([a-zA-Z0-9_-]+) ]]; then
    file_id="${BASH_REMATCH[1]}"
  elif [[ "$target" == *"id="* ]]; then
    file_id="$(echo "$target" | sed -nE 's/.*[?&]id=([a-zA-Z0-9_-]+).*/\1/p')"
  fi
  echo "    Downloading GDrive ID ${file_id} via direct usercontent endpoint..."
  if curl -fSL --retry 3 --retry-delay 5 -o "$dest" "https://drive.usercontent.google.com/download?id=${file_id}&export=download&confirm=t"; then
    if unzip -tqq "$dest" >/dev/null 2>&1; then
      return 0
    fi
    echo "    WARN: Direct GDrive endpoint did not return a valid zip; trying gdown..."
    rm -f "$dest"
  fi
  python3 -m gdown -O "$dest" --retries 3 "$target"
}

echo "==> [1/4] Fetching ColorOS 17 A51 donor zip..."
if [ -n "$DONOR_URL" ]; then
  if [[ "$DONOR_URL" == *"drive.google.com"* ]]; then
    download_gdrive "$DONOR_URL" "$DONOR_ZIP"
  elif [[ "$DONOR_URL" == *"gofile.io"* ]]; then
    python3 "$ROOT_DIR/scripts/download_gofile.py" "$DONOR_URL" "$DONOR_ZIP"
  else
    curl -fSL --retry 3 --retry-delay 5 -o "$DONOR_ZIP" "$DONOR_URL"
  fi
else
  download_gdrive "$DEFAULT_DONOR_GDRIVE_ID" "$DONOR_ZIP"
fi
[ -s "$DONOR_ZIP" ] || { echo "ERROR: Donor zip empty/missing!" >&2; exit 1; }
unzip -tqq "$DONOR_ZIP" >/dev/null || { echo "ERROR: Donor zip corrupted!" >&2; exit 1; }
ls -lh "$DONOR_ZIP"

echo "==> [2/4] Fetching M51 Qualcomm base ROM (LineageOS 23.2 / Android 16 QPR2)..."
VERIFY_BASE_SHA=false
if [ -n "$BASE_URL" ]; then
  if [[ "$BASE_URL" == *"drive.google.com"* ]]; then
    download_gdrive "$BASE_URL" "$BASE_ZIP"
  elif [[ "$BASE_URL" == *"gofile.io"* ]]; then
    python3 "$ROOT_DIR/scripts/download_gofile.py" "$BASE_URL" "$BASE_ZIP"
  else
    curl -fSL --retry 3 --retry-delay 5 -o "$BASE_ZIP" "$BASE_URL"
  fi
else
  VERIFY_BASE_SHA=true
  echo "    Trying fast Google Drive mirror (${DEFAULT_BASE_GDRIVE_ID})..."
  if ! download_gdrive "$DEFAULT_BASE_GDRIVE_ID" "$BASE_ZIP"; then
    echo "    WARN: Google Drive mirror failed; falling back to SourceForge..."
    curl -fSL --retry 3 --retry-delay 5 -o "$BASE_ZIP" "$DEFAULT_BASE_URL"
  fi
fi
[ -s "$BASE_ZIP" ] || { echo "ERROR: Base M51 zip empty/missing!" >&2; exit 1; }
if [ "$VERIFY_BASE_SHA" = "true" ] || [ "$BASE_URL" = "$DEFAULT_BASE_URL" ]; then
  GOT_SHA="$(sha256sum "$BASE_ZIP" | awk '{print $1}')"
  if [ "$GOT_SHA" != "$DEFAULT_BASE_SHA256" ]; then
    echo "ERROR: Base zip SHA256 mismatch! got=$GOT_SHA expected=$DEFAULT_BASE_SHA256" >&2
    exit 1
  fi
  echo "    SHA256 verified: $GOT_SHA"
fi
unzip -tqq "$BASE_ZIP" >/dev/null || { echo "ERROR: Base M51 zip corrupted!" >&2; exit 1; }
ls -lh "$BASE_ZIP"

echo "==> [3/4] Fetching kurtnettle LostPrime kernel ONLY ($LOSTPRIME_REPO, variant=$KERNEL_VARIANT, tag=$KERNEL_TAG)..."
if [ "$KERNEL_TAG" = "latest" ]; then
  API_URL="https://api.github.com/repos/${LOSTPRIME_REPO}/releases/latest"
else
  API_URL="https://api.github.com/repos/${LOSTPRIME_REPO}/releases/tags/${KERNEL_TAG}"
fi

AUTH_ARGS=()
if [ -n "${GH_TOKEN:-}" ]; then
  AUTH_ARGS=(-H "Authorization: Bearer ${GH_TOKEN}")
fi

RELEASE_JSON="$(curl -fsSL "${AUTH_ARGS[@]}" "$API_URL" || true)"
if [ "$KERNEL_VARIANT" = "non-ksu" ]; then
  PATTERN="LostPrime-m51-non-ksu_"
else
  PATTERN="LostPrime-m51-ksu_"
fi

KERNEL_URL=""
RESOLVED_TAG=""
if [ -n "$RELEASE_JSON" ]; then
  RESOLVED_TAG="$(echo "$RELEASE_JSON" | jq -r '.tag_name // empty')"
  KERNEL_URL="$(echo "$RELEASE_JSON" | jq -r --arg p "$PATTERN" '.assets[] | select(.name | startswith($p) and endswith(".zip")) | .browser_download_url' | head -n1)"
fi

if [ -z "$KERNEL_URL" ]; then
  RESOLVED_TAG="$LOSTPRIME_FALLBACK_TAG"
  KERNEL_URL="https://github.com/${LOSTPRIME_REPO}/releases/download/${RESOLVED_TAG}/${PATTERN}${RESOLVED_TAG}.zip"
  echo "    Using LostPrime fallback tag: $RESOLVED_TAG"
fi

# Safety assertion: strictly enforce kurtnettle LostPrime kernel source
case "$KERNEL_URL" in
  "https://github.com/${LOSTPRIME_REPO}/releases/download/"*) ;;
  *) echo "ERROR: Refusing non-LostPrime kernel URL: $KERNEL_URL" >&2; exit 1 ;;
esac

echo "    Downloading: $KERNEL_URL"
curl -fSL --retry 3 --retry-delay 5 -o "$KERNEL_ZIP" "$KERNEL_URL"
unzip -tqq "$KERNEL_ZIP" >/dev/null || { echo "ERROR: LostPrime kernel zip corrupted!" >&2; exit 1; }
echo "$RESOLVED_TAG" > "$DL_DIR/lostprime_tag.txt"
ls -lh "$KERNEL_ZIP"

if [ "$INCLUDE_VBMETA" = "true" ] || [ "$INCLUDE_FULL_FIRMWARE" = "true" ]; then
  echo "==> [4/4] Fetching M51 stock firmware package ($M51_FIRMWARE_REPO)..."
  rm -rf "$FW_DIR"
  git clone --depth=1 "$M51_FIRMWARE_REPO" "$FW_DIR"
  rm -rf "$FW_DIR/.git"
  # Reassemble split firmware blobs (.00, .01, ...)
  find "$FW_DIR" -maxdepth 1 -type f -name '*.00' | while read -r first_part; do
    base="${first_part%.00}"
    cat "${base}".?? > "$base"
    rm -f "${base}".??
  done
  # NEVER package or overwrite user's custom recovery (twrp-3.7.0_11.1-m51-erofsodin.tar)
  rm -f "$FW_DIR/recovery.img"
  # Patch vbmeta.img to AVB flag 0x03 (verification + dm-verity disabled)
  if [ -f "$FW_DIR/vbmeta.img" ]; then
    printf '\x03' | dd of="$FW_DIR/vbmeta.img" bs=1 seek=123 count=1 conv=notrunc status=none
    echo "    Patched vbmeta.img with AVB flags=0x03 (verification disabled)"
  fi
  ls -lh "$FW_DIR"
else
  echo "==> [4/4] Skipping M51 firmware fetch (include_vbmeta=false, include_full_firmware=false)"
fi

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DL_DIR="${DL_DIR:-$ROOT_DIR/downloads}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
DONOR_ZIP="$DL_DIR/donor_coloros17_a51.zip"
BASE_ZIP="$DL_DIR/base_m51_los.zip"

DONOR_RAW="$WORK_DIR/donor_raw"
BASE_RAW="$WORK_DIR/base_raw"
ROOTFS_DIR="$WORK_DIR/rootfs"

sudo rm -rf "$WORK_DIR"
mkdir -p "$DONOR_RAW" "$BASE_RAW" "$ROOTFS_DIR" "$WORK_DIR/meta"

extract_zip_part_to_raw() {
  local zip="$1"
  local part="$2"
  local out_dir="$3"

  echo "    Extracting $part from $(basename "$zip")..."
  if unzip -l "$zip" | awk '{print $4}' | grep -qx "${part}.new.dat.br"; then
    unzip -oq "$zip" "${part}.new.dat.br" "${part}.transfer.list" -d "$out_dir"
    brotli -d -f "$out_dir/${part}.new.dat.br" -o "$out_dir/${part}.new.dat"
    rm -f "$out_dir/${part}.new.dat.br"
    python3 "$ROOT_DIR/tools/sdat2img.py" \
      "$out_dir/${part}.transfer.list" "$out_dir/${part}.new.dat" "$out_dir/${part}.img"
    rm -f "$out_dir/${part}.new.dat" "$out_dir/${part}.transfer.list"
  elif unzip -l "$zip" | awk '{print $4}' | grep -qx "${part}.new.dat"; then
    unzip -oq "$zip" "${part}.new.dat" "${part}.transfer.list" -d "$out_dir"
    python3 "$ROOT_DIR/tools/sdat2img.py" \
      "$out_dir/${part}.transfer.list" "$out_dir/${part}.new.dat" "$out_dir/${part}.img"
    rm -f "$out_dir/${part}.new.dat" "$out_dir/${part}.transfer.list"
  elif unzip -l "$zip" | awk '{print $4}' | grep -qx "${part}.img"; then
    unzip -oq "$zip" "${part}.img" -d "$out_dir"
    if file "$out_dir/${part}.img" | grep -qi "Android sparse image"; then
      simg2img "$out_dir/${part}.img" "$out_dir/${part}.raw.img"
      mv -f "$out_dir/${part}.raw.img" "$out_dir/${part}.img"
    fi
  else
    echo "ERROR: Partition $part not found inside $(basename "$zip")" >&2
    exit 1
  fi
}

extract_fs_to_dir() {
  local img="$1"
  local dest="$2"
  local fstype
  fstype="$(file -b "$img")"
  sudo rm -rf "$dest"
  sudo mkdir -p "$dest"

  if echo "$fstype" | grep -qi "EROFS"; then
    echo "    Extracting EROFS $(basename "$img") -> $dest (preserving SELinux xattrs via kernel loop mount)..."
    sudo modprobe erofs || true
    local mnt
    mnt="$(mktemp -d)"
    if sudo mount -t erofs -o ro,loop "$img" "$mnt"; then
      sudo cp -a --preserve=all "$mnt/." "$dest/"
      sudo umount "$mnt"
      rmdir "$mnt"
    else
      rmdir "$mnt"
      echo "    WARN: kernel erofs mount failed; falling back to fsck.erofs..."
      sudo fsck.erofs --extract="$dest" --overwrite --preserve "$img"
    fi
  elif echo "$fstype" | grep -qi "ext[234]"; then
    echo "    Extracting EXT4 $(basename "$img") -> $dest (preserving SELinux xattrs)..."
    local mnt
    mnt="$(mktemp -d)"
    sudo mount -o ro,loop "$img" "$mnt"
    sudo cp -a --preserve=all "$mnt/." "$dest/"
    sudo umount "$mnt"
    rmdir "$mnt"
  else
    echo "ERROR: Unsupported filesystem in $img: $fstype" >&2
    exit 1
  fi
}

echo "==> Extracting ColorOS 17 donor partitions (system, system_ext, product)..."
for p in system system_ext product; do
  extract_zip_part_to_raw "$DONOR_ZIP" "$p" "$DONOR_RAW"
  extract_fs_to_dir "$DONOR_RAW/${p}.img" "$ROOTFS_DIR/$p"
  rm -f "$DONOR_RAW/${p}.img"
done

echo "==> Saving donor update-binary fallback..."
unzip -ojq "$DONOR_ZIP" "META-INF/com/google/android/update-binary" -d "$WORK_DIR/meta" || true
if [ -f "$WORK_DIR/meta/update-binary" ]; then
  mv -f "$WORK_DIR/meta/update-binary" "$WORK_DIR/meta/donor_update-binary"
fi

echo "==> Extracting M51 LineageOS 23.2 Qualcomm base partitions (vendor, odm, boot.img)..."
for p in vendor odm; do
  extract_zip_part_to_raw "$BASE_ZIP" "$p" "$BASE_RAW"
  extract_fs_to_dir "$BASE_RAW/${p}.img" "$ROOTFS_DIR/$p"
  rm -f "$BASE_RAW/${p}.img"
done
echo "==> Extracting M51 LineageOS 23.2 netbpfload (4.14 kver_override compatible)..."
extract_zip_part_to_raw "$BASE_ZIP" "system" "$BASE_RAW"
extract_fs_to_dir "$BASE_RAW/system.img" "$BASE_RAW/los_system"
rm -f "$BASE_RAW/system.img"
LOS_TETHER_APEX="$(sudo find "$BASE_RAW/los_system" \( -name "com.android.tethering*.apex" -o -name "com.android.tethering*.capex" \) 2>/dev/null | head -n1 || true)"
echo "    Found LineageOS tethering apex: ${LOS_TETHER_APEX:-NONE}"
if [ -n "$LOS_TETHER_APEX" ] && [ -f "$LOS_TETHER_APEX" ]; then
  LOS_APEX_TMP="$(mktemp -d)"
  TARGET_APEX="$LOS_TETHER_APEX"
  if [[ "$LOS_TETHER_APEX" == *.capex ]]; then
    sudo unzip -oq "$LOS_TETHER_APEX" original_apex -d "$LOS_APEX_TMP" || true
    [ -f "$LOS_APEX_TMP/original_apex" ] && TARGET_APEX="$LOS_APEX_TMP/original_apex"
  fi
  sudo unzip -oq "$TARGET_APEX" apex_payload.img -d "$LOS_APEX_TMP" || true
  if [ -f "$LOS_APEX_TMP/apex_payload.img" ]; then
    LOS_APEX_MNT="$(mktemp -d)"
    if sudo mount -o ro,loop "$LOS_APEX_TMP/apex_payload.img" "$LOS_APEX_MNT"; then
      echo "    Mounted LOS tethering payload; bin contents: $(sudo ls "$LOS_APEX_MNT/bin" 2>/dev/null | tr '\n' ' ')"
      if [ -f "$LOS_APEX_MNT/bin/netbpfload" ]; then
        sudo cp -a "$LOS_APEX_MNT/bin/netbpfload" "$WORK_DIR/meta/los_netbpfload"
        sudo chmod 755 "$WORK_DIR/meta/los_netbpfload"
        echo "    OK: Extracted LineageOS 23.2 netbpfload -> meta/los_netbpfload"
      fi
      sudo umount "$LOS_APEX_MNT"
    else
      echo "    WARN: Failed to mount LOS tethering apex_payload.img (type=$(file -b "$LOS_APEX_TMP/apex_payload.img"))"
    fi
    rmdir "$LOS_APEX_MNT"
  fi
  sudo rm -rf "$LOS_APEX_TMP"
fi
sudo rm -rf "$BASE_RAW/los_system"

unzip -oq "$BASE_ZIP" "boot.img" -d "$WORK_DIR/meta"
mv -f "$WORK_DIR/meta/boot.img" "$WORK_DIR/meta/base_boot.img"

# Prefer M51 LineageOS 23.2's own arm64 update-binary if present
if unzip -l "$BASE_ZIP" | awk '{print $4}' | grep -qx "META-INF/com/google/android/update-binary"; then
  unzip -ojq "$BASE_ZIP" "META-INF/com/google/android/update-binary" -d "$WORK_DIR/meta"
  mv -f "$WORK_DIR/meta/update-binary" "$WORK_DIR/meta/base_update-binary"
fi


echo "==> Verifying SELinux xattrs were preserved..."
if command -v getfattr >/dev/null 2>&1; then
  INIT_LABEL="$(sudo getfattr --only-values -n security.selinux "$ROOTFS_DIR/system/system/bin/init" 2>/dev/null | tr -d '\0' || true)"
  echo "    /system/bin/init security.selinux = '${INIT_LABEL:-MISSING}'"
  if [ -z "$INIT_LABEL" ]; then
    echo "ERROR: security.selinux xattr missing on /system/bin/init! Aborting to prevent InitFatalReboot." >&2
    exit 1
  fi
fi

rm -rf "$DONOR_RAW" "$BASE_RAW"
rm -f "$DONOR_ZIP" "$BASE_ZIP"
echo "==> Extraction complete. Disk usage:"
df -h "$WORK_DIR"

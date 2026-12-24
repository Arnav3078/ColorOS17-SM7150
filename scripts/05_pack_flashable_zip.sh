#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

DL_DIR="${DL_DIR:-$ROOT_DIR/downloads}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/out}"
TOOLS_BIN="${TOOLS_BIN:-$ROOT_DIR/tools_bin}"
PATH="$TOOLS_BIN:$PATH"

BUILD_TAG="${BUILD_TAG:-v1.0.1-Beta}"
INCLUDE_VBMETA="${INCLUDE_VBMETA:-true}"
INCLUDE_FULL_FIRMWARE="${INCLUDE_FULL_FIRMWARE:-false}"
LP_TAG="$(cat "$DL_DIR/lostprime_tag.txt" 2>/dev/null || echo "LostPrime")"

ROOTFS="$WORK_DIR/rootfs"
IMGS_DIR="$WORK_DIR/packed_imgs"
STAGE_DIR="$WORK_DIR/zip_stage"

sudo rm -rf "$IMGS_DIR" "$STAGE_DIR"
mkdir -p "$IMGS_DIR" "$STAGE_DIR/META-INF/com/google/android" "$OUT_DIR"

echo "==> [1/5] Packing logical partitions as EROFS ($EROFS_COMPRESSION)..."
declare -A PART_SIZES
TOTAL_BYTES=0

for part in $LOGICAL_PARTITIONS; do
  src="$ROOTFS/$part"
  out_img="$IMGS_DIR/${part}.img"
  [ -d "$src" ] || { echo "ERROR: Missing rootfs dir $src" >&2; exit 1; }
  echo "    Packing $part -> ${part}.img..."
  sudo mkfs.erofs \
    -z "$EROFS_COMPRESSION" \
    -T "$EROFS_TIMESTAMP" \
    --mount-point="/$part" \
    "$out_img" \
    "$src"
  sudo fsck.erofs "$out_img" >/dev/null
  if [ "$part" = "system" ]; then
    INIT_META="$(sudo dump.erofs --path=/system/bin/init "$out_img" 2>&1 || true)"
    echo "    verify /system/bin/init: $(echo "$INIT_META" | grep -E 'Xattr size|Uid:' | tr '\n' ' ')"
    if ! echo "$INIT_META" | grep -qE 'Xattr size: [1-9]'; then
      echo "ERROR: packed system.img has NO SELinux xattrs on /system/bin/init!" >&2
      exit 1
    fi
  fi
  sz="$(stat -c %s "$out_img")"
  aligned=$(( (sz + 4095) / 4096 * 4096 ))
  if [ "$aligned" -ne "$sz" ]; then
    sudo truncate -s "$aligned" "$out_img"
  fi
  PART_SIZES["$part"]="$aligned"
  TOTAL_BYTES=$(( TOTAL_BYTES + aligned ))
  printf "    %-12s %12d bytes (%.2f MB)\n" "$part" "$aligned" "$(awk "BEGIN{print $aligned/1048576}")"
  sudo rm -rf "$src"
done

echo "    Total logical size: $TOTAL_BYTES / $SUPER_GROUP_MAX_SIZE bytes"
if [ "$TOTAL_BYTES" -gt "$SUPER_GROUP_MAX_SIZE" ]; then
  echo "ERROR: Total partition size ($TOTAL_BYTES) exceeds M51 qti_dynamic_partitions ($SUPER_GROUP_MAX_SIZE)!" >&2
  exit 1
fi

echo "==> [2/5] Generating unsparse_super_empty.img & dynamic_partitions_op_list..."
LPMAKE_ARGS=(
  --metadata-size "$SUPER_METADATA_SIZE"
  --super-name super
  --metadata-slots "$SUPER_METADATA_SLOTS"
  --device "super:${SUPER_PARTITION_SIZE}"
  --group "${SUPER_GROUP_NAME}:${SUPER_GROUP_MAX_SIZE}"
)
for part in $LOGICAL_PARTITIONS; do
  LPMAKE_ARGS+=(--partition "${part}:readonly:0:${SUPER_GROUP_NAME}")
done
LPMAKE_ARGS+=(--output "$STAGE_DIR/unsparse_super_empty.img")
lpmake "${LPMAKE_ARGS[@]}"

OP_LIST="$STAGE_DIR/dynamic_partitions_op_list"
{
  echo "# Generated for Samsung Galaxy M51 (SM-M515F / SM7150)"
  echo "remove_all_groups"
  echo "add_group ${SUPER_GROUP_NAME} ${SUPER_GROUP_MAX_SIZE}"
  for part in $LOGICAL_PARTITIONS; do
    echo "add ${part} ${SUPER_GROUP_NAME}"
  done
  for part in $LOGICAL_PARTITIONS; do
    echo "resize ${part} ${PART_SIZES[$part]}"
  done
} > "$OP_LIST"

echo "==> [3/5] Converting EROFS images -> .new.dat.br + .transfer.list..."
for part in $LOGICAL_PARTITIONS; do
  echo "    Processing $part..."
  python3 "$ROOT_DIR/tools/raw2sdat.py" "$IMGS_DIR/${part}.img" "$STAGE_DIR" "$part"
  rm -f "$IMGS_DIR/${part}.img"
  brotli -q "$BROTLI_QUALITY" -f "$STAGE_DIR/${part}.new.dat" -o "$STAGE_DIR/${part}.new.dat.br"
  rm -f "$STAGE_DIR/${part}.new.dat"
done

echo "==> [4/5] Staging kernel, update-binary, optional firmware, and updater-script..."
cp -af "$WORK_DIR/kernel_out/boot.img" "$STAGE_DIR/boot.img"
cp -af "$WORK_DIR/kernel_out/dtbo.img" "$STAGE_DIR/dtbo.img"

if [ -f "$WORK_DIR/meta/base_update-binary" ]; then
  cp -af "$WORK_DIR/meta/base_update-binary" "$STAGE_DIR/META-INF/com/google/android/update-binary"
  echo "    Using M51 LineageOS 23.2 update-binary"
elif [ -f "$WORK_DIR/meta/donor_update-binary" ]; then
  cp -af "$WORK_DIR/meta/donor_update-binary" "$STAGE_DIR/META-INF/com/google/android/update-binary"
  echo "    Using donor update-binary"
else
  echo "ERROR: No update-binary found!" >&2
  exit 1
fi
chmod 755 "$STAGE_DIR/META-INF/com/google/android/update-binary"

FW_DIR="$DL_DIR/m51_firmwares"
FW_EDIFY=""
if [ "$INCLUDE_VBMETA" = "true" ] && [ -f "$FW_DIR/vbmeta.img" ]; then
  cp -af "$FW_DIR/vbmeta.img" "$STAGE_DIR/vbmeta.img"
  FW_EDIFY+=$'ui_print("Flashing AVB-disabled vbmeta.img (flag 0x03)...");\n'
  FW_EDIFY+=$'package_extract_file("vbmeta.img", "/dev/block/by-name/vbmeta");\n'
fi

if [ "$INCLUDE_FULL_FIRMWARE" = "true" ] && [ -d "$FW_DIR" ]; then
  declare -A FW_MAP=(
    ["modem.bin"]="modem"
    ["NON-HLOS.bin"]="apnhlos"
    ["abl.elf"]="abl"
    ["aop.mbn"]="aop"
    ["apdp.mbn"]="apdp"
    ["bksecapp.mbn"]="bksecapp"
    ["cmnlib.mbn"]="cmnlib"
    ["cmnlib64.mbn"]="cmnlib64"
    ["devcfg.mbn"]="devcfg"
    ["dspso.bin"]="dsp"
    ["hyp.mbn"]="hyp"
    ["keymaster64.mbn"]="keymaster"
    ["msadp.mbn"]="msadp"
    ["optics.img"]="optics"
    ["prism.img"]="prism"
    ["qupv3fw.elf"]="qupfw"
    ["sec.elf"]="secdata"
    ["storsec.mbn"]="storsec"
    ["tz.mbn"]="tz"
    ["uefi_sec.mbn"]="uefisecapp"
    ["vaultkeeper.mbn"]="vk"
    ["xbl.elf"]="xbl"
    ["xbl_config.elf"]="xbl_config"
  )
  for fname in "${!FW_MAP[@]}"; do
    if [ -f "$FW_DIR/$fname" ]; then
      cp -af "$FW_DIR/$fname" "$STAGE_DIR/$fname"
      FW_EDIFY+="ui_print(\"Flashing ${fname}...\");"$'\n'
      FW_EDIFY+="package_extract_file(\"${fname}\", \"/dev/block/by-name/${FW_MAP[$fname]}\");"$'\n'
    fi
  done
fi

cat > "$STAGE_DIR/META-INF/com/google/android/updater-script" << EOF
assert(getprop("ro.product.device") == "m51" || getprop("ro.build.product") == "m51" ||
       getprop("ro.product.device") == "m51nsxx" || getprop("ro.build.product") == "m51nsxx" ||
       abort("E3004: This package is for Galaxy M51 (m51/m51nsxx); this device is " + getprop("ro.product.device") + "."));

ui_print("================================================");
ui_print("  ColorOS 17.0.1 for Galaxy M51 (SM-M515F)      ");
ui_print("  Version: ${BUILD_TAG}                         ");
ui_print("  Base: LineageOS 23.2 M51 Qualcomm vendor      ");
ui_print("  Kernel: kurtnettle LostPrime (${LP_TAG})      ");
ui_print("  Recovery: TWRP EROFS compatible               ");
ui_print("================================================");

ui_print("Updating dynamic partition metadata...");
assert(update_dynamic_partitions(package_extract_file("dynamic_partitions_op_list"), package_extract_file("unsparse_super_empty.img")));

ui_print("Patching system image (EROFS)...");
show_progress(0.500000, 0);
block_image_update(map_partition("system"), package_extract_file("system.transfer.list"), "system.new.dat.br", "system.patch.dat") ||
  abort("E1001: Failed to update system image.");

ui_print("Patching system_ext image (EROFS)...");
show_progress(0.150000, 0);
block_image_update(map_partition("system_ext"), package_extract_file("system_ext.transfer.list"), "system_ext.new.dat.br", "system_ext.patch.dat") ||
  abort("E2001: Failed to update system_ext image.");

ui_print("Patching product image (EROFS)...");
show_progress(0.080000, 0);
block_image_update(map_partition("product"), package_extract_file("product.transfer.list"), "product.new.dat.br", "product.patch.dat") ||
  abort("E2001: Failed to update product image.");

ui_print("Patching vendor image (M51 Qualcomm EROFS)...");
show_progress(0.120000, 0);
block_image_update(map_partition("vendor"), package_extract_file("vendor.transfer.list"), "vendor.new.dat.br", "vendor.patch.dat") ||
  abort("E2001: Failed to update vendor image.");

ui_print("Patching odm image (EROFS)...");
show_progress(0.020000, 0);
block_image_update(map_partition("odm"), package_extract_file("odm.transfer.list"), "odm.new.dat.br", "odm.patch.dat") ||
  abort("E2001: Failed to update odm image.");

ui_print("Flashing LostPrime boot.img...");
show_progress(0.050000, 5);
package_extract_file("boot.img", "/dev/block/by-name/boot");

ui_print("Flashing LostPrime dtbo.img...");
show_progress(0.040000, 5);
package_extract_file("dtbo.img", "/dev/block/by-name/dtbo");

${FW_EDIFY}

ui_print("Cleaning stale caches...");
delete_recursive("/data/dalvik-cache");
delete_recursive("/data/system/package_cache");
delete("/data/system/display-manager-state.xml");
delete("/data/system/display-manager-state-v2.xml");
delete_recursive("/metadata/bootstat");

ui_print("================================================");
ui_print(" Done! Format Data (yes) -> Reboot System.      ");
ui_print(" Note: Your custom recovery was NOT modified.   ");
ui_print("================================================");
set_progress(1.000000);
EOF

ZIP_NAME="ColorOS17_M515F_${BUILD_TAG}_${LP_TAG}.zip"
ZIP_PATH="$OUT_DIR/$ZIP_NAME"

echo "==> [5/5] Creating flashable zip (STORE mode): $ZIP_NAME..."
(cd "$STAGE_DIR" && zip -0 -r -q "$ZIP_PATH" .)
rm -rf "$STAGE_DIR" "$IMGS_DIR"

ZIP_SHA="$(sha256sum "$ZIP_PATH" | awk '{print $1}')"
echo "$ZIP_SHA  $ZIP_NAME" > "${ZIP_PATH}.sha256"
ls -lh "$ZIP_PATH"
echo "SHA256: $ZIP_SHA"

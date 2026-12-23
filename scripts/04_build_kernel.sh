#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

DL_DIR="${DL_DIR:-$ROOT_DIR/downloads}"
WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
TOOLS_BIN="${TOOLS_BIN:-$ROOT_DIR/tools_bin}"
PATH="$TOOLS_BIN:$PATH"

SELINUX_MODE="${SELINUX_MODE:-permissive}"
ANDROID_IS_AOSP="${ANDROID_IS_AOSP:-true}"

KERNEL_ZIP="$DL_DIR/lostprime_m51.zip"
BASE_BOOT="$WORK_DIR/meta/base_boot.img"
OUT_DIR="$WORK_DIR/kernel_out"
K_EXT="$WORK_DIR/lp_extracted"
UNPACK_DIR="$WORK_DIR/boot_unpack"

rm -rf "$OUT_DIR" "$K_EXT" "$UNPACK_DIR"
mkdir -p "$OUT_DIR" "$K_EXT" "$UNPACK_DIR"

echo "==> Extracting kurtnettle LostPrime kernel zip..."
unzip -oq "$KERNEL_ZIP" -d "$K_EXT"
LP_TAG="$(cat "$DL_DIR/lostprime_tag.txt" 2>/dev/null || echo "unknown")"
echo "    LostPrime tag: $LP_TAG"

KERNEL_IMG="$(find "$K_EXT" -maxdepth 2 -type f \( -name "Image" -o -name "Image.gz" -o -name "Image.lz4" -o -name "zImage" \) | sort | head -n1)"
DTB_IMG="$K_EXT/dtb"
DTBO_IMG="$K_EXT/dtbo.img"

[ -f "$KERNEL_IMG" ] || { echo "ERROR: Kernel Image not found in LostPrime zip!" >&2; exit 1; }
[ -f "$DTB_IMG" ] || { echo "ERROR: dtb not found in LostPrime zip!" >&2; exit 1; }
[ -f "$DTBO_IMG" ] || { echo "ERROR: dtbo.img not found in LostPrime zip!" >&2; exit 1; }

echo "==> Unpacking M51 LineageOS 23.2 base boot.img..."
MKBOOT_ARGS="$(unpack_bootimg --boot_img "$BASE_BOOT" --out "$UNPACK_DIR" --format mkbootimg)"
echo "    Original mkbootimg args: $MKBOOT_ARGS"

OUT_KERNEL="$UNPACK_DIR/kernel"
OUT_DTB="$UNPACK_DIR/dtb"
OUT_RAMDISK="$UNPACK_DIR/ramdisk"

detect_fmt() {
  local f="$1"
  local magic
  magic="$(od -An -tx1 -N4 "$f" | tr -d ' \n')"
  case "$magic" in
    1f8b*) echo "gz" ;;
    04224d18*) echo "lz4" ;;
    *) echo "raw" ;;
  esac
}

WORK_FMT="$(detect_fmt "$OUT_KERNEL")"
NEW_FMT="$(detect_fmt "$KERNEL_IMG")"
echo "    Kernel format: base=$WORK_FMT lostprime=$NEW_FMT"

FINAL_KERNEL="$KERNEL_IMG"
if [ "$WORK_FMT" != "$NEW_FMT" ]; then
  case "$WORK_FMT" in
    gz)
      if [ "$NEW_FMT" = "raw" ]; then
        gzip -9 -c "$KERNEL_IMG" > "$UNPACK_DIR/lp_kernel.gz"
      else
        lz4 -d -c "$KERNEL_IMG" | gzip -9 > "$UNPACK_DIR/lp_kernel.gz"
      fi
      FINAL_KERNEL="$UNPACK_DIR/lp_kernel.gz"
      ;;
    lz4)
      if [ "$NEW_FMT" = "raw" ]; then
        lz4 -9 -f "$KERNEL_IMG" "$UNPACK_DIR/lp_kernel.lz4"
      else
        gzip -d -c "$KERNEL_IMG" | lz4 -9 -f - "$UNPACK_DIR/lp_kernel.lz4"
      fi
      FINAL_KERNEL="$UNPACK_DIR/lp_kernel.lz4"
      ;;
    raw)
      if [ "$NEW_FMT" = "gz" ]; then
        gzip -d -c "$KERNEL_IMG" > "$UNPACK_DIR/lp_kernel"
      else
        lz4 -d -c "$KERNEL_IMG" > "$UNPACK_DIR/lp_kernel"
      fi
      FINAL_KERNEL="$UNPACK_DIR/lp_kernel"
      ;;
  esac
fi

cp -af "$FINAL_KERNEL" "$OUT_KERNEL"
cp -af "$DTB_IMG" "$OUT_DTB"

if [ -f "$OUT_RAMDISK" ]; then
  RD_FMT="$(detect_fmt "$OUT_RAMDISK")"
  RD_DIR="$WORK_DIR/rd_patch"
  mkdir -p "$RD_DIR"
  case "$RD_FMT" in
    gz) gzip -dc "$OUT_RAMDISK" | (cd "$RD_DIR" && sudo cpio -idmu 2>/dev/null) || true ;;
    lz4) lz4 -dc "$OUT_RAMDISK" | (cd "$RD_DIR" && sudo cpio -idmu 2>/dev/null) || true ;;
    *) (cd "$RD_DIR" && sudo cpio -idmu < "$OUT_RAMDISK" 2>/dev/null) || true ;;
  esac
  if sudo find "$RD_DIR" -name "fstab.*" | grep -q .; then
    echo "    Found ramdisk fstab(s); ensuring EROFS entries and AVB stripped..."
    sudo python3 - "$RD_DIR" << 'PY'
import glob, os, re, sys
root = sys.argv[1]
logical = {"system", "system_ext", "product", "vendor", "odm"}
for path in glob.glob(os.path.join(root, "**", "fstab.*"), recursive=True):
    if not os.path.isfile(path) or path.endswith(".postinstall"):
        continue
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        lines = f.read().splitlines()
    out, changed, has_erofs = [], False, set()
    for line in lines:
        s = line.strip()
        if s and not s.startswith("#"):
            cols = re.split(r"\s+", s)
            if len(cols) >= 5 and cols[0] in logical and "logical" in cols[4]:
                part, mnt, fstype, flags, mgr = cols[:5]
                new_mgr = ",".join(
                    p for p in mgr.split(",")
                    if p and not p.startswith("avb=") and p != "avb" and not p.startswith("avb_keys=")
                )
                if new_mgr != mgr:
                    line = f"{part}\t{mnt}\t{fstype}\t{flags}\t{new_mgr}"
                    changed = True
                if fstype == "erofs":
                    has_erofs.add(part)
                out.append(line)
                if fstype == "ext4" and part not in has_erofs:
                    out.append(f"{part}\t{mnt}\terofs\tro\t{new_mgr}")
                    has_erofs.add(part)
                    changed = True
                continue
        out.append(line)
    if changed:
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(out) + "\n")
        print(f"    Patched ramdisk {path}")
PY
    case "$RD_FMT" in
      gz) (cd "$RD_DIR" && sudo find . | sudo cpio -o -H newc --quiet | gzip -9 > "$OUT_RAMDISK") ;;
      lz4) (cd "$RD_DIR" && sudo find . | sudo cpio -o -H newc --quiet | lz4 -l -9 -f - "$OUT_RAMDISK") ;;
      *) (cd "$RD_DIR" && sudo find . | sudo cpio -o -H newc --quiet > "$OUT_RAMDISK") ;;
    esac
  fi
  sudo rm -rf "$RD_DIR"
fi

python3 - "$MKBOOT_ARGS" "$SELINUX_MODE" "$ANDROID_IS_AOSP" "$OUT_DIR/boot.img" << 'PY'
import shlex, subprocess, sys

raw_args, selinux_mode, is_aosp, out_boot = sys.argv[1:5]
args = shlex.split(raw_args)

cmdline_idx = None
for i, a in enumerate(args):
    if a == "--cmdline" and i + 1 < len(args):
        cmdline_idx = i + 1
        break

if cmdline_idx is not None:
    tokens = [
        t for t in args[cmdline_idx].split()
        if not t.startswith("androidboot.selinux=")
        and not t.startswith("android.is_aosp=")
        and not t.startswith("loop.max_part=")
    ]
    if selinux_mode == "permissive":
        tokens.append("androidboot.selinux=permissive")
    if is_aosp == "true":
        tokens.append("android.is_aosp=1")
    tokens.append("loop.max_part=7")
    args[cmdline_idx] = " ".join(tokens)
    print("    Final cmdline:", args[cmdline_idx])

cmd = ["mkbootimg"] + args + ["-o", out_boot]
subprocess.check_call(cmd)
PY

cp -af "$DTBO_IMG" "$OUT_DIR/dtbo.img"

BOOT_SZ="$(stat -c %s "$OUT_DIR/boot.img")"
DTBO_SZ="$(stat -c %s "$OUT_DIR/dtbo.img")"
echo "    boot.img size: $BOOT_SZ / $BOOT_PARTITION_SIZE"
echo "    dtbo.img size: $DTBO_SZ / $DTBO_PARTITION_SIZE"

if [ "$BOOT_SZ" -gt "$BOOT_PARTITION_SIZE" ]; then
  echo "ERROR: boot.img exceeds M51 boot partition size!" >&2
  exit 1
fi
if [ "$DTBO_SZ" -gt "$DTBO_PARTITION_SIZE" ]; then
  echo "ERROR: dtbo.img exceeds M51 dtbo partition size!" >&2
  exit 1
fi

rm -rf "$K_EXT" "$UNPACK_DIR"
echo "==> LostPrime boot.img & dtbo.img built successfully!"

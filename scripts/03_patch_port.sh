#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/config/m51.env"

WORK_DIR="${WORK_DIR:-$ROOT_DIR/work}"
ROOTFS="$WORK_DIR/rootfs"
SELINUX_MODE="${SELINUX_MODE:-permissive}"
ENABLE_ADB_DEBUG="${ENABLE_ADB_DEBUG:-true}"

set_prop_file() {
  local prop_file="$1"
  local patch_file="$2"
  [ -f "$prop_file" ] || { echo "WARN: Missing prop file $prop_file" >&2; return 0; }
  echo "    Applying $(basename "$patch_file") -> ${prop_file#$ROOTFS}"
  sudo python3 - "$prop_file" "$patch_file" << 'PY'
import sys

target_path, patch_path = sys.argv[1], sys.argv[2]
with open(target_path, "r", encoding="utf-8", errors="ignore") as f:
    lines = f.read().splitlines()

updates = {}
order = []
with open(patch_path, "r", encoding="utf-8") as f:
    for raw in f:
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        if k not in updates:
            order.append(k)
        updates[k] = v

seen = set()
new_lines = []
for line in lines:
    stripped = line.strip()
    if stripped and not stripped.startswith("#") and "=" in stripped:
        k = stripped.split("=", 1)[0].strip()
        if k in updates:
            if k not in seen:
                new_lines.append(f"{k}={updates[k]}")
                seen.add(k)
            continue
    new_lines.append(line)

missing = [k for k in order if k not in seen]
if missing:
    new_lines.append("")
    new_lines.append("# ColorOS 17 SM7150 (Galaxy M51) overrides")
    for k in missing:
        new_lines.append(f"{k}={updates[k]}")

with open(target_path, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(new_lines) + "\n")
PY
}

set_single_prop() {
  local prop_file="$1"
  local key="$2"
  local val="$3"
  local tmp
  tmp="$(mktemp)"
  echo "${key}=${val}" > "$tmp"
  set_prop_file "$prop_file" "$tmp"
  rm -f "$tmp"
}

echo "==> [1/7] Applying M51 Qualcomm build.prop overrides..."
SYS_PROP="$ROOTFS/system/system/build.prop"
SYSEXT_PROP="$ROOTFS/system_ext/etc/build.prop"
PROD_PROP="$ROOTFS/product/etc/build.prop"
VEND_PROP="$ROOTFS/vendor/build.prop"

set_prop_file "$SYS_PROP" "$ROOT_DIR/patches/props/system.prop"
set_prop_file "$SYSEXT_PROP" "$ROOT_DIR/patches/props/system_ext.prop"
set_prop_file "$PROD_PROP" "$ROOT_DIR/patches/props/product.prop"
set_prop_file "$VEND_PROP" "$ROOT_DIR/patches/props/vendor.prop"

if [ "$ENABLE_ADB_DEBUG" = "true" ]; then
  echo "    Enabling bringup ADB debugging (ro.adb.secure=0, mtp,adb)..."
  set_single_prop "$SYS_PROP" "ro.adb.secure" "0"
  set_single_prop "$SYS_PROP" "persist.sys.usb.config" "mtp,adb"
  set_single_prop "$VEND_PROP" "ro.adb.secure" "0"
  set_single_prop "$VEND_PROP" "persist.sys.usb.config" "mtp,adb"
else
  set_single_prop "$SYS_PROP" "ro.adb.secure" "1"
  set_single_prop "$SYS_PROP" "persist.sys.usb.config" "mtp"
fi

echo "==> [2/7] Removing conflicting Exynos/S10+ overlays..."
if [ -d "$ROOTFS/product/overlay" ]; then
  while IFS= read -r line; do
    line="${line%%#*}"
    line="$(echo "$line" | xargs)"
    [ -z "$line" ] && continue
    if [ -e "$ROOTFS/product/overlay/$line" ]; then
      echo "    Removing /product/overlay/$line"
      sudo rm -rf "$ROOTFS/product/overlay/$line"
    fi
  done < "$ROOT_DIR/patches/overlays_remove.txt"
fi

echo "==> [3/7] Patching vendor fstab(s) for EROFS + logical system_ext + AVB disabled..."
sudo python3 - "$ROOTFS/vendor/etc" << 'PY'
import glob, os, re, sys

etc_dir = sys.argv[1]
fstabs = sorted(glob.glob(os.path.join(etc_dir, "fstab.*")))
if not fstabs:
    print(f"ERROR: No fstab.* found in {etc_dir}", file=sys.stderr)
    sys.exit(1)

logical_parts = ["system", "system_ext", "product", "vendor", "odm"]

for path in fstabs:
    if path.endswith(".postinstall"):
        continue
    with open(path, "r", encoding="utf-8", errors="ignore") as f:
        lines = f.read().splitlines()

    changed = False
    out = []
    has_erofs = set()
    has_logical = set()

    for line in lines:
        s = line.strip()
        if s and not s.startswith("#"):
            cols = re.split(r"\s+", s)
            if len(cols) >= 5 and cols[0] in logical_parts and "logical" in cols[4]:
                part, mnt, fstype, flags, mgr = cols[0], cols[1], cols[2], cols[3], cols[4]
                has_logical.add(part)
                mgr_parts = [
                    p for p in mgr.split(",")
                    if p and not p.startswith("avb=") and p != "avb" and not p.startswith("avb_keys=")
                ]
                new_mgr = ",".join(mgr_parts)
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

    dedup = []
    seen_erofs = set()
    for line in out:
        s = line.strip()
        if s and not s.startswith("#"):
            cols = re.split(r"\s+", s)
            if len(cols) >= 5 and cols[0] in logical_parts and cols[2] == "erofs":
                if cols[0] in seen_erofs:
                    continue
                seen_erofs.add(cols[0])
        dedup.append(line)

    if changed:
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(dedup) + "\n")
        print(f"    Patched {path} (logical={sorted(has_logical)}, erofs={sorted(seen_erofs)})")
    else:
        print(f"    Unchanged {path}")
PY

echo "==> [4/7] Checking vendor/etc/ueventd.rc and Qualcomm device nodes..."
if [ ! -f "$ROOTFS/vendor/etc/ueventd.rc" ] && [ -f "$ROOTFS/vendor/ueventd.rc" ]; then
  sudo cp -a "$ROOTFS/vendor/ueventd.rc" "$ROOTFS/vendor/etc/ueventd.rc"
  echo "    Copied /vendor/ueventd.rc -> /vendor/etc/ueventd.rc"
fi
SYS_UEVENTD="$ROOTFS/system/system/etc/ueventd.rc"
if [ -f "$SYS_UEVENTD" ]; then
  if ! sudo grep -q "/dev/kgsl-3d0" "$SYS_UEVENTD"; then
    echo "    Adding Qualcomm core device node permissions to /system/etc/ueventd.rc..."
    sudo tee -a "$SYS_UEVENTD" >/dev/null << 'UEOF'

# Qualcomm SM7150 Core Hardware Nodes (ColorOS 17 M51 port)
/dev/kgsl                 0666   system     system
/dev/kgsl-3d0             0666   system     graphics
/dev/ion                  0664   system     system
/dev/qseecom              0660   system     drmrpc
/dev/adsprpc-smd          0664   system     system
/dev/adsprpc-smd-secure   0664   system     system
/dev/msm_rotator          0660   system     graphics
/dev/hw_random            0660   system     system
/dev/media*               0660   system     camera
/dev/v4l-subdev*          0660   system     camera
/dev/video*               0660   system     camera
UEOF
  fi
fi

echo "==> [5/7] Checking SELinux policy version compatibility..."
VENDOR_SE_VER_FILE="$ROOTFS/vendor/etc/selinux/plat_sepolicy_vers.txt"
if [ -f "$VENDOR_SE_VER_FILE" ]; then
  VENDOR_SE_VER="$(head -n 1 "$VENDOR_SE_VER_FILE" | tr -d '[:space:]')"
  echo "    M51 vendor plat_sepolicy_vers = $VENDOR_SE_VER"
  for part_map in \
    "$ROOTFS/system/system/etc/selinux/mapping" \
    "$ROOTFS/system_ext/etc/selinux/mapping" \
    "$ROOTFS/product/etc/selinux/mapping"; do
    if [ -d "$part_map" ]; then
      if [ -f "$part_map/${VENDOR_SE_VER}.cil" ]; then
        echo "    OK: Found mapping ${part_map#$ROOTFS}/${VENDOR_SE_VER}.cil"
      else
        echo "    WARN: Missing ${part_map#$ROOTFS}/${VENDOR_SE_VER}.cil (available: $(ls "$part_map" | tr '\n' ' '))"
      fi
    fi
  done
else
  echo "    WARN: vendor/etc/selinux/plat_sepolicy_vers.txt not found!"
fi

PLAT_FC="$ROOTFS/system/system/etc/selinux/plat_file_contexts"
if [ -f "$PLAT_FC" ] && ! sudo grep -q "/dev/kgsl-3d0" "$PLAT_FC"; then
  echo "    Adding GPU & ION contexts to plat_file_contexts..."
  sudo tee -a "$PLAT_FC" >/dev/null << 'FCEOF'
/dev/kgsl-3d0            u:object_r:gpu_device:s0
/dev/kgsl                u:object_r:gpu_device:s0
/dev/kgsl-[0-9a-z]*      u:object_r:gpu_device:s0
/dev/ion                 u:object_r:ion_device:s0
/dev/genlock             u:object_r:gpu_device:s0
FCEOF
fi

if [ "$SELINUX_MODE" = "permissive" ]; then
  SYSEXT_CIL="$ROOTFS/system_ext/etc/selinux/system_ext_sepolicy.cil"
  if [ -f "$SYSEXT_CIL" ] && ! sudo grep -q "(allow init kernel (security (setenforce)))" "$SYSEXT_CIL"; then
    sudo tee -a "$SYSEXT_CIL" >/dev/null < "$ROOT_DIR/patches/selinux/m51_sepolicy_additions.cil"
    echo "    Added setenforce allow rule to system_ext_sepolicy.cil"
  fi
else
  echo "    SELINUX_MODE=enforcing: removing co17/s10p permissive early-init scripts..."
  sudo rm -f "$ROOTFS/system/system/etc/init/co17_selinux.rc" \
             "$ROOTFS/system/system/etc/init/s10p_selinux.rc"
fi

echo "==> [6/7] Adapting A51/S10p scripts for M51..."
DEFAULTS_SH="$ROOTFS/system/system/etc/s10p_defaults.sh"
if [ -f "$DEFAULTS_SH" ]; then
  sudo sed -i 's/put secure show_fingerprint_when_screen_off 1/put secure show_fingerprint_when_screen_off 0/' "$DEFAULTS_SH"
  echo "    Updated show_fingerprint_when_screen_off=0 in s10p_defaults.sh (side capacitive FP)"
fi


echo "==> [6.5/7] Patching netbpfload for Linux 4.14.357 LostPrime kernel..."
NETBPF_RC="$ROOTFS/system/system/etc/init/netbpfload.rc"
M51_BPF_SH="$ROOTFS/system/system/etc/m51_bpfload.sh"
M51_NETBPF_BIN="$ROOTFS/system/system/bin/netbpfload_m51"

if [ -f "$WORK_DIR/meta/los_netbpfload" ]; then
  sudo cp -a "$WORK_DIR/meta/los_netbpfload" "$M51_NETBPF_BIN"
  sudo chown 0:2000 "$M51_NETBPF_BIN"
  sudo chmod 755 "$M51_NETBPF_BIN"
  if command -v chcon >/dev/null 2>&1; then
    sudo chcon --reference="$ROOTFS/system/system/bin/bpfloader" "$M51_NETBPF_BIN" 2>/dev/null ||       sudo chcon u:object_r:bpfloader_exec:s0 "$M51_NETBPF_BIN" 2>/dev/null || true
  fi
  echo "    Installed /system/bin/netbpfload_m51 from LineageOS 23.2"
fi

sudo tee "$M51_BPF_SH" >/dev/null << 'BPFEOF'
#!/system/bin/sh
# ColorOS 17 M51 (Linux 4.14.357): avoid Android 17 netbpfload kver>=4.19 fatal reboot
mkdir -p /cache/cos17 2>/dev/null || true
BPF_LOG=/cache/cos17/bpf.log
echo "=== m51_bpfload start $(date) kver=$(uname -r) ===" >> "$BPF_LOG"
if [ -x /system/bin/netbpfload_m51 ]; then
  /system/bin/netbpfload_m51 >> "$BPF_LOG" 2>&1
  rc=$?
  echo "netbpfload_m51 rc=$rc" >> "$BPF_LOG"
  log -t m51_bpf "netbpfload_m51 exited with rc=$rc"
fi
if [ "$(getprop bpf.progs_loaded)" != "1" ] && [ -x /system/bin/bpfloader ]; then
  /system/bin/bpfloader >> "$BPF_LOG" 2>&1
  rc2=$?
  echo "fallback bpfloader rc=$rc2" >> "$BPF_LOG"
  log -t m51_bpf "fallback bpfloader exited with rc=$rc2"
fi
echo "bpf.progs_loaded=$(getprop bpf.progs_loaded)" >> "$BPF_LOG"
ls -la /sys/fs/bpf/ /sys/fs/bpf/netd_shared/ >> "$BPF_LOG" 2>&1 || true
setprop bpf.progs_loaded 1
exit 0
BPFEOF
sudo chown 0:0 "$M51_BPF_SH"
sudo chmod 755 "$M51_BPF_SH"
if command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_file:s0 "$M51_BPF_SH" 2>/dev/null || true
fi

# Patch donor libnetd_updatable.so from com.android.tethering.apex to bypass 4.19/5.4 abort on LostPrime 4.14.357
DONOR_TETHER_APEX="$(sudo find "$ROOTFS/system" -maxdepth 4 \( -name "com.android.tethering.apex" -o -name "com.android.tethering.capex" \) 2>/dev/null | head -n1 || true)"
M51_NETD_LIB="$ROOTFS/system/system/lib64/libnetd_updatable_m51.so"
if [ -z "$DONOR_TETHER_APEX" ] || [ ! -f "$DONOR_TETHER_APEX" ]; then
  echo "ERROR: donor com.android.tethering.(c)apex not found under $ROOTFS/system" >&2
  exit 1
fi
DT_TMP="$(mktemp -d)"
INNER_APEX="$DONOR_TETHER_APEX"
if [[ "$DONOR_TETHER_APEX" == *.capex ]]; then
  sudo unzip -oq "$DONOR_TETHER_APEX" original_apex -d "$DT_TMP"
  INNER_APEX="$DT_TMP/original_apex"
fi
sudo unzip -oq "$INNER_APEX" apex_payload.img -d "$DT_TMP"
if [ ! -f "$DT_TMP/apex_payload.img" ]; then
  echo "ERROR: apex_payload.img missing inside $DONOR_TETHER_APEX" >&2
  sudo rm -rf "$DT_TMP"
  exit 1
fi

SRC_NETD_SO=""
DT_MNT="$(mktemp -d)"
if sudo mount -o ro,loop "$DT_TMP/apex_payload.img" "$DT_MNT" 2>/dev/null; then
  if [ -f "$DT_MNT/lib64/libnetd_updatable.so" ]; then
    sudo cp -a "$DT_MNT/lib64/libnetd_updatable.so" "$DT_TMP/libnetd_updatable.so"
    SRC_NETD_SO="$DT_TMP/libnetd_updatable.so"
  fi
  sudo umount "$DT_MNT"
elif command -v fsck.erofs >/dev/null 2>&1; then
  echo "    (mount -o ro,loop unavailable; extracting apex_payload.img via fsck.erofs...)"
  DT_EXT="$(mktemp -d)"
  sudo fsck.erofs --extract="$DT_EXT" --force "$DT_TMP/apex_payload.img"
  FOUND_SO="$(sudo find "$DT_EXT" -name "libnetd_updatable.so" | head -n1 || true)"
  if [ -n "$FOUND_SO" ] && [ -f "$FOUND_SO" ]; then
    sudo cp -a "$FOUND_SO" "$DT_TMP/libnetd_updatable.so"
    SRC_NETD_SO="$DT_TMP/libnetd_updatable.so"
  fi
  sudo rm -rf "$DT_EXT"
fi
rmdir "$DT_MNT" 2>/dev/null || true

if [ -z "$SRC_NETD_SO" ] || [ ! -f "$SRC_NETD_SO" ]; then
  echo "ERROR: Failed to extract libnetd_updatable.so from $DONOR_TETHER_APEX" >&2
  sudo rm -rf "$DT_TMP"
  exit 1
fi

sudo cp -a "$SRC_NETD_SO" "$M51_NETD_LIB"
sudo rm -rf "$DT_TMP"

sudo python3 - "$M51_NETD_LIB" << 'LPY'
import re, struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())

# 1. Make libnetd_updatable_init return 0 cleanly (prevents abort when A17 prog_netd_egress_stats absent)
init_off = None
nm_out = subprocess.check_output(["nm", "-D", path], text=True)
for line in nm_out.splitlines():
    parts = line.split()
    if len(parts) >= 3 and parts[2].startswith("libnetd_updatable_init"):
        init_off = int(parts[0], 16)
        break
assert init_off is not None, "libnetd_updatable_init symbol not found!"
struct.pack_into("<II", d, init_off, 0x52800000, 0xd65f03c0)  # mov w0, #0 ; ret
print(f"    Patched libnetd_updatable_init @ {hex(init_off)} -> return 0")

# 2. Patch BpfHandler kver b.hi checks (4.19 / 5.4) dynamically via objdump if available
patched_kver = 0
for od_bin in ["aarch64-linux-gnu-objdump", "llvm-objdump"]:
    try:
        dis = subprocess.check_output([od_bin, "-d", path], text=True)
        lines = dis.splitlines()
        for i, ln in enumerate(lines):
            if re.search(r"cmp\s+w8,\s+#0x(412|140)\b", ln) and i + 1 < len(lines):
                m = re.search(r"^\s*([0-9a-f]+):.* b\.hi\s+([0-9a-f]+)", lines[i + 1])
                if m:
                    off = int(m.group(1), 16)
                    tgt = int(m.group(2), 16)
                    branch = 0x14000000 | (((tgt - off) >> 2) & 0x03FFFFFF)
                    struct.pack_into("<I", d, off, branch)
                    patched_kver += 1
                    print(f"    Patched kver check @ {hex(off)} -> b {hex(tgt)}")
        break
    except FileNotFoundError:
        continue

# Fallback exact offset check for ColorOS 17 BuildId 97ffeaf3cb7c3b1228460563e2887f9b
if patched_kver == 0:
    for off, expected, target in [(0x61d4, 0x540008c8, 0x62ec), (0x62f4, 0x54001ce8, 0x6690)]:
        if off + 4 <= len(d) and struct.unpack_from("<I", d, off)[0] == expected:
            struct.pack_into("<I", d, off, 0x14000000 | (((target - off) >> 2) & 0x03FFFFFF))
            patched_kver += 1
            print(f"    Patched kver check (fallback) @ {hex(off)} -> b {hex(target)}")

print(f"    Total kver checks patched: {patched_kver}")
open(path, "wb").write(d)
LPY

sudo chown 0:0 "$M51_NETD_LIB"
sudo chmod 644 "$M51_NETD_LIB"
if command -v setfattr >/dev/null 2>&1; then
  sudo setfattr -n security.selinux -v "u:object_r:system_lib_file:s0" "$M51_NETD_LIB" 2>/dev/null || true
elif command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_lib_file:s0 "$M51_NETD_LIB" 2>/dev/null || true
fi
echo "    Installed /system/lib64/libnetd_updatable_m51.so"

# Patch donor libservice-connectivity.so from com.android.tethering.apex to bypass BPF_MAP_TYPE_RINGBUF (Linux 5.8+) abort on 4.14.357
M51_SC_LIB="$ROOTFS/system/system/lib64/libservice-connectivity_m51.so"
SC_TMP="$(mktemp -d)"
SC_INNER="$DONOR_TETHER_APEX"
if [[ "$DONOR_TETHER_APEX" == *.capex ]]; then
  sudo unzip -oq "$DONOR_TETHER_APEX" original_apex -d "$SC_TMP"
  SC_INNER="$SC_TMP/original_apex"
fi
sudo unzip -oq "$SC_INNER" apex_payload.img -d "$SC_TMP"
SRC_SC_SO=""
SC_MNT="$(mktemp -d)"
if sudo mount -o ro,loop "$SC_TMP/apex_payload.img" "$SC_MNT" 2>/dev/null; then
  if [ -f "$SC_MNT/lib64/libservice-connectivity.so" ]; then
    sudo cp -a "$SC_MNT/lib64/libservice-connectivity.so" "$SC_TMP/libservice-connectivity.so"
    SRC_SC_SO="$SC_TMP/libservice-connectivity.so"
  fi
  sudo umount "$SC_MNT"
elif command -v fsck.erofs >/dev/null 2>&1; then
  SC_EXT="$(mktemp -d)"
  sudo fsck.erofs --extract="$SC_EXT" --force "$SC_TMP/apex_payload.img"
  FOUND_SC="$(sudo find "$SC_EXT" -name "libservice-connectivity.so" | head -n1 || true)"
  if [ -n "$FOUND_SC" ] && [ -f "$FOUND_SC" ]; then
    sudo cp -a "$FOUND_SC" "$SC_TMP/libservice-connectivity.so"
    SRC_SC_SO="$SC_TMP/libservice-connectivity.so"
  fi
  sudo rm -rf "$SC_EXT"
fi
rmdir "$SC_MNT" 2>/dev/null || true

if [ -z "$SRC_SC_SO" ] || [ ! -f "$SRC_SC_SO" ]; then
  echo "ERROR: Failed to extract libservice-connectivity.so from $DONOR_TETHER_APEX" >&2
  sudo rm -rf "$SC_TMP"
  exit 1
fi

sudo cp -a "$SRC_SC_SO" "$M51_SC_LIB"
sudo rm -rf "$SC_TMP"

sudo python3 - "$M51_SC_LIB" << 'SCPY'
import struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())

def sym_off(needle):
    out = subprocess.check_output(["nm", "-DC", path], text=True)
    for ln in out.splitlines():
        parts = ln.split(None, 2)
        if len(parts) == 3 and needle in parts[2]:
            return int(parts[0], 16)
    return None

patched = 0
# 1. LocalNetEventHandler::GetRingbuf()::$_0 abort branch @ 0xf450 (cbnz w8, 0xf48c -> nop)
getrb = sym_off("LocalNetEventHandler::GetRingbuf()")
if getrb == 0xf378 and struct.unpack_from("<I", d, 0xf450)[0] == 0x350001e8:
    struct.pack_into("<I", d, 0xf450, 0xd503201f)  # nop
    patched += 1
    print("    Patched GetRingbuf abort branch @ 0xf450 -> nop")
elif getrb is not None:
    # Dynamic search for cbnz w8 near GetRingbuf+0xd8
    for off in range(getrb, min(getrb + 0x160, len(d) - 4), 4):
        insn = struct.unpack_from("<I", d, off)[0]
        if (insn & 0xFF00001F) == 0x35000008 and struct.unpack_from("<I", d, off - 4)[0] == 0xb94023e8:
            struct.pack_into("<I", d, off, 0xd503201f)
            patched += 1
            print(f"    Patched GetRingbuf abort branch (dyn) @ {hex(off)} -> nop")
            break

# 2. nativeGetLocalNetAccessRingbufFd @ 0xdfb0 -> return nullptr cleanly
if struct.unpack_from("<I", d, 0xdfb0)[0] == 0xd503233f and struct.unpack_from("<I", d, 0xdfdc)[0] == 0x94001c47:
    struct.pack_into("<II", d, 0xdfb0, 0xaa1f03e0, 0xd65f03c0)  # mov x0, xzr ; ret
    patched += 1
    print("    Patched nativeGetLocalNetAccessRingbufFd @ 0xdfb0 -> return nullptr")

# 3. LoopbackEventHandler::Start()/Stop() -> return cleanly (fixes ConnectivityService.systemReadyInternal abort in AMS.systemReady)
lb_start = sym_off("LoopbackEventHandler::Start()")
if lb_start is not None:
    struct.pack_into("<II", d, lb_start, 0x52800000, 0xd65f03c0)  # mov w0, #0 ; ret
    patched += 1
    print(f"    Patched LoopbackEventHandler::Start @ {hex(lb_start)} -> return 0")
lb_stop = sym_off("LoopbackEventHandler::Stop()")
if lb_stop is not None:
    struct.pack_into("<I", d, lb_stop, 0xd65f03c0)  # ret
    patched += 1
    print(f"    Patched LoopbackEventHandler::Stop @ {hex(lb_stop)} -> ret")

# 3. RingbufEventPoller<LoopbackAccessEvent>::RunEventLoop() -> ret cleanly
run_off = sym_off("RingbufEventPoller<LoopbackAccessEvent>::RunEventLoop()")
if run_off is not None:
    struct.pack_into("<I", d, run_off, 0xd65f03c0)  # ret
    patched += 1
    print(f"    Patched RingbufEventPoller::RunEventLoop @ {hex(run_off)} -> ret")

assert patched >= 2, f"Expected >=2 patches in libservice-connectivity.so, got {patched}"
print(f"    Total libservice-connectivity patches: {patched}")
open(path, "wb").write(d)
SCPY

sudo chown 0:0 "$M51_SC_LIB"
sudo chmod 644 "$M51_SC_LIB"
if command -v setfattr >/dev/null 2>&1; then
  sudo setfattr -n security.selinux -v "u:object_r:system_lib_file:s0" "$M51_SC_LIB" 2>/dev/null || true
elif command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_lib_file:s0 "$M51_SC_LIB" 2>/dev/null || true
fi
echo "    Installed /system/lib64/libservice-connectivity_m51.so"

if [ -f "$NETBPF_RC" ]; then
  sudo tee "$NETBPF_RC" >/dev/null << 'RCEOF'
# 2026 2 37 0 0 # 26q2 sdk/api level 37.0 - Android 17 Cinnamon Bun QPR0
# CRITICAL: Keep line 1 intact! libbpf_android, libmemevents, and libnetd_updatable sscanf() line 1.
# Patched for Galaxy M51 (SM7150 / LostPrime 4.14.357)
on load-bpf-programs
    write /proc/sys/kernel/kptr_restrict 1
    exec - root root -- /system/bin/sh /system/etc/m51_bpfload.sh
    mount none /system/lib64/libnetd_updatable_m51.so /apex/com.android.tethering/lib64/libnetd_updatable.so bind
    mount none /system/lib64/libservice-connectivity_m51.so /apex/com.android.tethering/lib64/libservice-connectivity.so bind
    setprop bpf.progs_loaded 1
    write /proc/sys/kernel/kptr_restrict 2
    start netd

service bpfloader /system/bin/sh /system/etc/m51_bpfload.sh
    disabled
    user root
    oneshot
    updatable
RCEOF
  sudo chown 0:0 "$NETBPF_RC"
  sudo chmod 644 "$NETBPF_RC"
  if command -v chcon >/dev/null 2>&1; then
    sudo chcon u:object_r:system_file:s0 "$NETBPF_RC" 2>/dev/null || true
  fi
  echo "    Patched /system/etc/init/netbpfload.rc"
fi
NETD_RC="$ROOTFS/system/system/etc/init/netd.rc"
if [ -f "$NETD_RC" ]; then
  sudo sed -i 's/^[[:space:]]*reboot_on_failure[[:space:]]\+reboot,netd1shot-fail/# disabled for M51 port: reboot_on_failure reboot,netd1shot-fail/' "$NETD_RC"
  echo "    Disabled netd1shot reboot_on_failure in /system/etc/init/netd.rc"
fi



echo "==> [6.8/7] Adding /cache/cos17/boot.log capture & softening lmkd critical flag for bringup..."
BOOTLOG_RC="$ROOTFS/system/system/etc/init/m51_bootlog.rc"
sudo tee "$BOOTLOG_RC" >/dev/null << 'BLEOF'
# Capture full boot logcat to unencrypted /cache (readable in TWRP even if /data is encrypted)
on post-fs-data
    mkdir /cache/cos17 0770 root root
    start m51_bootlog

service m51_bootlog /system/bin/logcat -b all -v threadtime -f /cache/cos17/boot.log
    class core
    user root
    group root log system
    seclabel u:r:shell:s0
    oneshot
    disabled
BLEOF
sudo chown 0:0 "$BOOTLOG_RC"
sudo chmod 644 "$BOOTLOG_RC"
if command -v chcon >/dev/null 2>&1; then
  sudo chcon u:object_r:system_file:s0 "$BOOTLOG_RC" 2>/dev/null || true
fi

LMKD_RC="$ROOTFS/system/system/etc/init/lmkd.rc"
if [ -f "$LMKD_RC" ]; then
  sudo sed -i '/^[[:space:]]*critical$/d' "$LMKD_RC"
  echo "    Removed 'critical' from /system/etc/init/lmkd.rc (prevents reboot-to-bootloader on bringup)"
fi

echo "==> [6.9/7] Patching SoundTriggerMiddlewareService Lifecycle.onStart (prevents infinite ISoundTriggerHw loop on M51)..."
SERVICES_JAR="$ROOTFS/system/system/framework/services.jar"
if [ -f "$SERVICES_JAR" ]; then
  sudo python3 - "$SERVICES_JAR" << 'STPY'
import hashlib, struct, sys, zipfile, zlib

jar_path = sys.argv[1]

def uleb128(buf, off):
    res = 0
    shift = 0
    while True:
        b = buf[off]
        off += 1
        res |= (b & 0x7F) << shift
        if not (b & 0x80):
            return res, off
        shift += 7

def patch_dex_onstart(dex_bytes):
    d = bytearray(dex_bytes)
    _, string_ids_off = struct.unpack_from("<II", d, 0x38)
    _, type_ids_off = struct.unpack_from("<II", d, 0x40)
    _, method_ids_off = struct.unpack_from("<II", d, 0x58)
    class_defs_size, class_defs_off = struct.unpack_from("<II", d, 0x60)

    def get_str(idx):
        off = struct.unpack_from("<I", d, string_ids_off + idx * 4)[0]
        _, off = uleb128(d, off)
        end = d.index(0, off)
        return d[off:end].decode("utf-8", errors="replace")

    def get_type(idx):
        return get_str(struct.unpack_from("<I", d, type_ids_off + idx * 4)[0])

    def get_method(idx):
        cidx, _, nidx = struct.unpack_from("<HHI", d, method_ids_off + idx * 8)
        return get_type(cidx), get_str(nidx)

    patched_count = 0
    for i in range(class_defs_size):
        base = class_defs_off + i * 32
        class_idx, _, _, _, _, _, class_data_off, _ = struct.unpack_from("<IIIIIIII", d, base)
        cname = get_type(class_idx)
        target_methods = {
            "Lcom/android/server/soundtrigger_middleware/SoundTriggerMiddlewareService$Lifecycle;": ("onStart",),
            "Lcom/android/server/soundtrigger/SoundTriggerService;": ("onBootPhase",),
        }
        if cname not in target_methods:
            continue
        off = class_data_off
        sf, off = uleb128(d, off)
        inf, off = uleb128(d, off)
        dm, off = uleb128(d, off)
        vm, off = uleb128(d, off)
        for _ in range(sf + inf):
            _, off = uleb128(d, off)
            _, off = uleb128(d, off)
        for label, cnt in [("direct", dm), ("virtual", vm)]:
            midx = 0
            for _ in range(cnt):
                diff, off = uleb128(d, off)
                _, off = uleb128(d, off)
                code_off, off = uleb128(d, off)
                midx += diff
                _, mname = get_method(midx)
                if mname in target_methods[cname] and code_off != 0:
                    _, _, _, tries_sz, _, insns_sz = struct.unpack_from("<HHHHII", d, code_off)
                    assert tries_sz == 0, f"Unexpected tries_sz={tries_sz}"
                    # Replace method body with return-void (0x000e) + nops (0x0000)
                    struct.pack_into("<H", d, code_off + 16, 0x000E)
                    for j in range(1, insns_sz):
                        struct.pack_into("<H", d, code_off + 16 + j * 2, 0x0000)
                    # Clear debug_info_off so verifier/stack traces never mismatch
                    struct.pack_into("<I", d, code_off + 8, 0)
                    print(f"    Patched {cname}.{mname} @ {hex(code_off)} (insns_sz={insns_sz}) -> return-void")
                    patched_count += 1
    if patched_count > 0:
        d[12:32] = hashlib.sha1(d[32:]).digest()
        struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xFFFFFFFF)
        return bytes(d), True
    return dex_bytes, False

tmp_jar = jar_path + ".tmp"
patched_any = False
with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_jar, "w") as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename.endswith(".dex") and not patched_any:
            data, did = patch_dex_onstart(data)
            if did:
                patched_any = True
        # Store .dex uncompressed (matches Android ART zipalign expectations)
        zinfo = zipfile.ZipInfo(item.filename, date_time=item.date_time)
        zinfo.external_attr = item.external_attr
        zinfo.compress_type = zipfile.ZIP_STORED if item.filename.endswith(".dex") else item.compress_type
        zout.writestr(zinfo, data)

assert patched_any, "SoundTriggerMiddlewareService$Lifecycle.onStart not found in services.jar!"
import os
os.replace(tmp_jar, jar_path)
print("    Updated services.jar successfully")
STPY
  sudo chown 0:0 "$SERVICES_JAR"
  sudo chmod 644 "$SERVICES_JAR"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SERVICES_JAR" 2>/dev/null || true
  fi
  # Drop stale precompiled odex/vdex/art for services.jar so ART executes the patched DEX
  sudo rm -f "$ROOTFS/system/system/framework/oat/arm64/services.odex"              "$ROOTFS/system/system/framework/oat/arm64/services.vdex"              "$ROOTFS/system/system/framework/oat/arm64/services.art"
  echo "    Removed stale services.{odex,vdex,art}"
fi

echo "==> [6.92/7] Patching system libmeminfo.so GPU BPF abortOnMismatch (clears ActivityManager crash after Launcher starts)..."
MEMINFO_SO="$ROOTFS/system/system/lib64/libmeminfo.so"
if [ -f "$MEMINFO_SO" ]; then
  sudo python3 - "$MEMINFO_SO" << 'MEMPY'
import struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())
nm_out = subprocess.check_output(["nm", "-DC", path], text=True)
patched = 0
for ln in nm_out.splitlines():
    parts = ln.split(None, 2)
    if len(parts) != 3:
        continue
    sym = parts[2]
    if any(k in sym for k in ["ReadGpuTotalUsageKb(", "ReadPerProcessGpuMem(", "ReadProcessGpuUsageKb("]):
        off = int(parts[0], 16)
        struct.pack_into("<II", d, off, 0x52800000, 0xd65f03c0)  # mov w0, #0 ; ret
        print(f"    Patched {sym} @ {hex(off)} -> return 0")
        patched += 1

assert patched >= 1, "No GPU BPF functions found in libmeminfo.so!"
print(f"    Total libmeminfo.so patches: {patched}")
open(path, "wb").write(d)
MEMPY
  sudo chown 0:0 "$MEMINFO_SO"
  sudo chmod 644 "$MEMINFO_SO"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_lib_file:s0" "$MEMINFO_SO" 2>/dev/null || true
  fi
fi

echo "==> [6.95/7] Patching vendor hwcomposer.qcom.so SetClientTarget dataspace check (fixes stuck logo)..."
HWC_SO="$ROOTFS/vendor/lib64/hw/hwcomposer.qcom.so"
if [ -f "$HWC_SO" ]; then
  sudo python3 - "$HWC_SO" << 'HWCPY'
import struct, subprocess, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())

# Find sdm::HWCDisplay::SetClientTarget(native_handle const*, int, int, hwc_region)
fn_off = None
nm_out = subprocess.check_output(["nm", "-DC", path], text=True)
for ln in nm_out.splitlines():
    if "HWCDisplay::SetClientTarget(" in ln:
        fn_off = int(ln.split()[0], 16)
        break

patched = False
if fn_off is not None:
    # Look for: cmp w4, w0 (0x6b00009f) followed by b.ne <offset> (0x540000e1 or any b.ne)
    for off in range(fn_off, min(fn_off + 0x160, len(d) - 8), 4):
        c_insn, b_insn = struct.unpack_from("<II", d, off)
        if c_insn == 0x6b00009f and (b_insn & 0xFF00001F) == 0x54000001:
            struct.pack_into("<I", d, off + 4, 0xd503201f)  # nop
            print(f"    Patched HWCDisplay::SetClientTarget dataspace b.ne @ {hex(off + 4)} -> nop")
            patched = True
            break

assert patched, "Failed to locate HWCDisplay::SetClientTarget dataspace b.ne!"
open(path, "wb").write(d)
HWCPY
  sudo chown 0:0 "$HWC_SO"
  sudo chmod 644 "$HWC_SO"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:same_process_hal_file:s0" "$HWC_SO" 2>/dev/null || true
  fi
fi

echo "==> [6.96/7] Patching vendor composer@2.4-service to skip unknown ColorOS 17 commands (0x8000000)..."
COMP_BIN="$ROOTFS/vendor/bin/hw/android.hardware.graphics.composer@2.4-service"
if [ -f "$COMP_BIN" ]; then
  sudo python3 - "$COMP_BIN" << 'CMPY'
import struct, sys

path = sys.argv[1]
d = bytearray(open(path, "rb").read())
# At 0x18d88: tbz w0, #0, 0x18e6c (0x36000720) aborts the frame command queue on unknown cmd 0x8000000.
# Replace with nop (0xd503201f) so the loop advances past payload and processes the next command cleanly.
off = 0x18d88
if off + 4 <= len(d) and struct.unpack_from("<I", d, off)[0] == 0x36000720:
    struct.pack_into("<I", d, off, 0xd503201f)
    print(f"    Patched composer@2.4-service unknown-cmd abort @ {hex(off)} -> nop")
else:
    raise AssertionError(f"Unexpected insn at {hex(off)}: {hex(struct.unpack_from('<I', d, off)[0])}")
open(path, "wb").write(d)
CMPY
  sudo chown 0:2000 "$COMP_BIN"
  sudo chmod 755 "$COMP_BIN"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:hal_graphics_composer_default_exec:s0" "$COMP_BIN" 2>/dev/null || true
  fi
fi

echo "==> [6.97/7] Applying M51 live-verified bug fixes (drawer, Play Store, camera, facehal, UDFPS cleanup, About Phone)..."

# 1. Default App Drawer mode (launcher_mode=1) on first boot after wipe
if [ -f "$DEFAULTS_SH" ] && ! sudo grep -q "m51_fixes_v1.done" "$DEFAULTS_SH"; then
  sudo tee -a "$DEFAULTS_SH" >/dev/null << 'M51DEF'

# ColorOS 17 M51: default to App Drawer mode (launcher_mode=1) once per data wipe
M51M=/data/misc/m51_fixes_v1.done
if [ ! -f "$M51M" ]; then
  LPREF=/data/user_de/0/com.android.launcher/shared_prefs/com.android.launcher_unique_shared_prefs.xml
  if [ -f "$LPREF" ]; then
    /system/bin/am force-stop com.android.launcher 2>/dev/null || true
    sleep 1
    LOWNER=$(stat -c '%u:%g' "$LPREF" 2>/dev/null || echo "")
    if grep -q 'name="launcher_mode"' "$LPREF"; then
      sed -i 's/<int name="launcher_mode" value="[0-9]*" \/>/<int name="launcher_mode" value="1" \/>/' "$LPREF"
    else
      sed -i 's|</map>|    <int name="launcher_mode" value="1" />\n</map>|' "$LPREF"
    fi
    [ -n "$LOWNER" ] && chown "$LOWNER" "$LPREF" 2>/dev/null || true
    chmod 660 "$LPREF" 2>/dev/null || true
    restorecon "$LPREF" 2>/dev/null || true
    touch "$M51M"
    log -t s10p_defaults "m51_fixes_v1: enabled launcher drawer mode (launcher_mode=1)"
  fi
fi
M51DEF
  echo "    Added one-time launcher drawer mode default (launcher_mode=1) to s10p_defaults.sh"
fi

# 1b. Guard against OplusBootReg WelcomePage re-launching on every reboot after setup completes
#     (inserted before `[ -f "$M" ] && exit 0` so it runs on subsequent boots too).
if [ -f "$DEFAULTS_SH" ] && ! sudo grep -q "m51_bootreg_done.flag" "$DEFAULTS_SH"; then
  sudo python3 - "$DEFAULTS_SH" << 'BRPY'
import sys
path = sys.argv[1]
txt = open(path, "r", encoding="utf-8").read()
marker = '[ -f "$M" ] && exit 0'
guard = """# ColorOS 17 M51: once setup is complete, ensure OplusBootReg WelcomePage stays disabled
# so a native crash or incomplete flag cannot relaunch setup on every reboot.
M51BR=/data/misc/m51_bootreg_done.flag
if [ ! -f "$M51BR" ] && [ "$(/system/bin/settings get secure user_setup_complete 2>/dev/null)" = "1" ]; then
  /system/bin/settings put global device_provisioned 1 2>/dev/null || true
  /system/bin/settings put secure oppo_user_setup_complete 1 2>/dev/null || true
  /system/bin/settings put secure boot_reg_ota 0 2>/dev/null || true
  /system/bin/pm disable com.coloros.bootreg/.activity.WelcomePage 2>/dev/null || true
  touch "$M51BR"
  log -t s10p_defaults "m51_bootreg_done: disabled WelcomePage after setup completion"
fi
"""
if marker in txt:
    txt = txt.replace(marker, guard + marker, 1)
else:
    txt += "\n" + guard
open(path, "w", encoding="utf-8", newline="\n").write(txt)
BRPY
  echo "    Added post-setup OplusBootReg WelcomePage guard to s10p_defaults.sh"
fi

# 2. Replace 25 KB CN01 GooglePlayServicesUpdater stub with real ARM64 Google Play Store (Phonesky.apk)
PHONESKY_SRC="${DL_DIR:-$ROOT_DIR/downloads}/Phonesky.apk"
if [ -f "$PHONESKY_SRC" ]; then
  if [ -d "$ROOTFS/system/my_product/priv-app/GooglePlayServicesUpdater" ]; then
    sudo rm -rf "$ROOTFS/system/my_product/priv-app/GooglePlayServicesUpdater"
    echo "    Removed CN01 stub /my_product/priv-app/GooglePlayServicesUpdater"
  fi
  sudo mkdir -p "$ROOTFS/product/priv-app/Phonesky"
  sudo cp -f "$PHONESKY_SRC" "$ROOTFS/product/priv-app/Phonesky/Phonesky.apk"
  sudo chown 0:0 "$ROOTFS/product/priv-app/Phonesky" "$ROOTFS/product/priv-app/Phonesky/Phonesky.apk"
  sudo chmod 755 "$ROOTFS/product/priv-app/Phonesky"
  sudo chmod 644 "$ROOTFS/product/priv-app/Phonesky/Phonesky.apk"
  # Extract ARM64 native libs (e.g. libmappedcountercacheversionjni.so) so Play Store doesn't crash with UnsatisfiedLinkError
  sudo mkdir -p "$ROOTFS/product/priv-app/Phonesky/lib/arm64"
  sudo unzip -oq -j "$PHONESKY_SRC" "lib/arm64-v8a/*.so" -d "$ROOTFS/product/priv-app/Phonesky/lib/arm64" 2>/dev/null || true
  sudo chown -R 0:0 "$ROOTFS/product/priv-app/Phonesky/lib"
  sudo chmod 755 "$ROOTFS/product/priv-app/Phonesky/lib" "$ROOTFS/product/priv-app/Phonesky/lib/arm64"
  sudo chmod 644 "$ROOTFS/product/priv-app/Phonesky/lib/arm64/"*.so 2>/dev/null || true
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" \
      "$ROOTFS/product/priv-app/Phonesky" "$ROOTFS/product/priv-app/Phonesky/Phonesky.apk" \
      "$ROOTFS/product/priv-app/Phonesky/lib" "$ROOTFS/product/priv-app/Phonesky/lib/arm64" \
      "$ROOTFS/product/priv-app/Phonesky/lib/arm64/"*.so 2>/dev/null || true
  fi
  PK_PERM_SRC="$ROOT_DIR/patches/permissions/privapp-permissions-phonesky-m51.xml"
  if [ -f "$PK_PERM_SRC" ]; then
    sudo mkdir -p "$ROOTFS/product/etc/permissions"
    sudo cp -f "$PK_PERM_SRC" "$ROOTFS/product/etc/permissions/privapp-permissions-phonesky-m51.xml"
    sudo chown 0:0 "$ROOTFS/product/etc/permissions/privapp-permissions-phonesky-m51.xml"
    sudo chmod 644 "$ROOTFS/product/etc/permissions/privapp-permissions-phonesky-m51.xml"
    if command -v setfattr >/dev/null 2>&1; then
      sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$ROOTFS/product/etc/permissions/privapp-permissions-phonesky-m51.xml" 2>/dev/null || true
    fi
  fi
  echo "    Installed real ARM64 Google Play Store -> /product/priv-app/Phonesky/Phonesky.apk"
else
  echo "    WARN: $PHONESKY_SRC not found; Play Store stub left unchanged"
fi

# 3a. Fix OplusCamera camera_unit_config for Samsung SM7150 HAL:
#     - camera_id_list: ["0", "1", "2"] (rear_main, front_main, rear_wide; "52" doesn't exist on M51)
#     - mode_operation_mode & feature_operation_mode -> "0" (OnePlus vendor opmode 0x8001 crashes
#       com.samsung.chi.override.so in AdvancedCameraUsecase::Destroy)
CAM_CFG="$ROOTFS/product/framework/coloros-camera-donor/etc/camera/config/camera_unit_config"
if [ -f "$CAM_CFG" ]; then
  sudo python3 - "$CAM_CFG" << 'CAMPY'
import json, sys
p = sys.argv[1]
cfg = json.load(open(p, "r", encoding="utf-8", errors="ignore"))
cfg["camera_id_list"] = ["0", "1", "2"]
for k in list(cfg.get("mode_operation_mode", {}).keys()):
    cfg["mode_operation_mode"][k] = "0"
for mode, feats in cfg.get("feature_operation_mode", {}).items():
    for feat, vals in feats.items():
        for vk in list(vals.keys()):
            vals[vk] = "0"
with open(p, "w", encoding="utf-8", newline="\n") as f:
    json.dump(cfg, f, indent=2)
print("    Patched camera_unit_config: camera_id_list=[0,1,2] and operation modes -> 0")
CAMPY
  sudo chown 0:0 "$CAM_CFG"
  sudo chmod 644 "$CAM_CFG"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$CAM_CFG" 2>/dev/null || true
  fi
fi

# 3b. Patch com.oplus.camera.unit.sdk.jar (classes.dex) for Samsung SM7150 Camera2 capture:
#     - Swap 31 const-string "exynos9611" -> "qcom" (enables m30s camera mapping & compat paths)
#     - BaseMode.checkPreviewResult -> return true (don't block shutter when APS preview decision is missing)
#     - BaseMode.isNeedAPSProcess -> return false (skip missing OnePlus APS)
#     - BaseMode/PhotoMode mRequestNum -> 1 (avoids captureBurst([]) empty-list IllegalArgumentException)
#     - PhotoMode/PortraitMode/ProfessionalMode/InnerCameraPictureCallbackAdapter bypass mRequestFormat==256
#       check so surface_key_picture (JPEG 0x100) attaches and finishExynosJpeg writes the photo to DCIM/Camera
UNIT_SDK="$ROOTFS/product/framework/com.oplus.camera.unit.sdk.jar"
if [ -f "$UNIT_SDK" ]; then
  sudo python3 - "$UNIT_SDK" << 'SDKPY'
import hashlib, os, struct, sys, zipfile, zlib

jar_path = sys.argv[1]
tmp_path = jar_path + ".m51tmp"

def read_uleb128(d, pos):
    res = shift = 0
    while True:
        b = d[pos]; pos += 1
        res |= (b & 0x7f) << shift
        if not (b & 0x80): return res, pos
        shift += 7

def patch_dex(d: bytearray):
    str_ids_size, str_ids_off = struct.unpack_from("<II", d, 56)
    type_ids_size, type_ids_off = struct.unpack_from("<II", d, 64)
    field_ids_size, field_ids_off = struct.unpack_from("<II", d, 80)
    method_ids_size, method_ids_off = struct.unpack_from("<II", d, 88)
    class_defs_size, class_defs_off = struct.unpack_from("<II", d, 96)

    def read_str(idx):
        off = struct.unpack_from("<I", d, str_ids_off + idx * 4)[0]
        while d[off] & 0x80: off += 1
        off += 1
        return bytes(d[off:d.index(b"\x00", off)])

    def read_type(idx):
        return read_str(struct.unpack_from("<I", d, type_ids_off + idx * 4)[0])

    def read_field(idx):
        cidx, tidx, nidx = struct.unpack_from("<HHI", d, field_ids_off + idx * 8)
        return read_type(cidx), read_str(nidx)

    def read_method(idx):
        cidx, pidx, nidx = struct.unpack_from("<HHI", d, method_ids_off + idx * 8)
        return read_type(cidx), read_str(nidx)

    mreq_fidx = mfmt_fidx = kmfc_fidx = None
    for i in range(field_ids_size):
        fc, fn = read_field(i)
        if fc == b"Lcom/oplus/ocs/camera/common/util/CameraRequestTag;" and fn == b"mRequestNum":
            mreq_fidx = i
        elif fc == b"Lcom/oplus/ocs/camera/common/util/CameraRequestTag;" and fn == b"mRequestFormat":
            mfmt_fidx = i
        elif fc == b"Lcom/oplus/ocs/camera/common/parameter/apsadapter/ApsDecisionParameter;" and fn == b"KEY_PREVIEW_MULTI_FRAME_COUNT":
            kmfc_fidx = i

    old_idx = new_idx = None
    for i in range(str_ids_size):
        s = read_str(i)
        if s == b"exynos9611": old_idx = i
        elif s == b"qcom": new_idx = i
    assert old_idx is not None and new_idx is not None
    assert mreq_fidx is not None and mfmt_fidx is not None and kmfc_fidx is not None

    seen = set()
    str_p = chk_p = aps_p = req_p = fmt_p = fin_p = 0
    for c in range(class_defs_size):
        cd_off = class_defs_off + c * 32
        cname = read_type(struct.unpack_from("<I", d, cd_off)[0])
        class_data_off = struct.unpack_from("<I", d, cd_off + 24)[0]
        if not class_data_off: continue
        pos = class_data_off
        sf, pos = read_uleb128(d, pos)
        inf, pos = read_uleb128(d, pos)
        dm, pos = read_uleb128(d, pos)
        vm, pos = read_uleb128(d, pos)
        for _ in range(sf + inf):
            _, pos = read_uleb128(d, pos); _, pos = read_uleb128(d, pos)
        for section in (dm, vm):
            midx = 0
            for _ in range(section):
                diff, pos = read_uleb128(d, pos)
                midx += diff
                _, pos = read_uleb128(d, pos)
                code_off, pos = read_uleb128(d, pos)
                if not code_off or code_off in seen: continue
                seen.add(code_off)
                insns_size = struct.unpack_from("<I", d, code_off + 12)[0]
                insns_start = code_off + 16
                mc, mn = read_method(midx)
                if cname == b"Lcom/oplus/ocs/camera/producer/mode/BaseMode;" and mn == b"checkPreviewResult":
                    d[insns_start : insns_start + insns_size * 2] = b"\x00" * (insns_size * 2)
                    struct.pack_into("<HH", d, insns_start, 0x1012, 0x000f)
                    chk_p += 1
                    continue
                if cname == b"Lcom/oplus/ocs/camera/producer/mode/BaseMode;" and mn == b"isNeedAPSProcess":
                    struct.pack_into("<HH", d, insns_start, 0x0012, 0x000f)
                    aps_p += 1
                    continue
                u = 0
                while u < insns_size:
                    word = struct.unpack_from("<H", d, insns_start + u * 2)[0]
                    op = word & 0xff
                    if op == 0x1a:
                        if struct.unpack_from("<H", d, insns_start + u * 2 + 2)[0] == old_idx:
                            struct.pack_into("<H", d, insns_start + u * 2 + 2, new_idx)
                            str_p += 1
                        u += 2
                    elif op == 0x1b:
                        if struct.unpack_from("<I", d, insns_start + u * 2 + 2)[0] == old_idx:
                            struct.pack_into("<I", d, insns_start + u * 2 + 2, new_idx)
                            str_p += 1
                        u += 3
                    elif op == 0x52 and cname in (
                        b"Lcom/oplus/ocs/camera/producer/mode/PhotoMode;",
                        b"Lcom/oplus/ocs/camera/producer/mode/PortraitMode;",
                        b"Lcom/oplus/ocs/camera/producer/mode/ProfessionalMode;",
                        b"Lcom/oplus/ocs/camera/consumer/ConsumerImpl$InnerCameraPictureCallbackAdapter;",
                    ):
                        fidx = struct.unpack_from("<H", d, insns_start + u * 2 + 2)[0]
                        if fidx == mfmt_fidx and u + 4 < insns_size:
                            for off in (u + 2, u + 4):
                                if off + 2 <= insns_size and (struct.unpack_from("<H", d, insns_start + off * 2)[0] & 0xff) == 0x33:
                                    struct.pack_into("<HH", d, insns_start + off * 2, 0x0000, 0x0000)
                                    if b"InnerCameraPictureCallbackAdapter" in cname:
                                        fin_p += 1
                                    else:
                                        fmt_p += 1
                                    break
                        u += 2
                    elif op == 0x62 and cname in (
                        b"Lcom/oplus/ocs/camera/producer/mode/PhotoMode;",
                        b"Lcom/oplus/ocs/camera/producer/mode/BaseMode;",
                    ):
                        fidx = struct.unpack_from("<H", d, insns_start + u * 2 + 2)[0]
                        if fidx == kmfc_fidx and u + 11 < insns_size:
                            for k in range(u + 2, min(u + 14, insns_size - 1)):
                                w2 = struct.unpack_from("<H", d, insns_start + k * 2)[0]
                                if (w2 & 0xff) == 0x59 and struct.unpack_from("<H", d, insns_start + k * 2 + 2)[0] == mreq_fidx:
                                    w1 = struct.unpack_from("<H", d, insns_start + (k - 1) * 2)[0]
                                    if (w1 & 0xff) == 0x0a:
                                        reg = w1 >> 8
                                        struct.pack_into("<H", d, insns_start + (k - 1) * 2, 0x0012 | (reg << 8) | (1 << 12))
                                        req_p += 1
                                    break
                        u += 2
                    elif op == 0x00:
                        hi = word >> 8
                        if hi == 0x01: u += struct.unpack_from("<H", d, insns_start + u * 2 + 2)[0] * 2 + 4
                        elif hi == 0x02: u += struct.unpack_from("<H", d, insns_start + u * 2 + 2)[0] * 4 + 2
                        elif hi == 0x03:
                            ew = struct.unpack_from("<H", d, insns_start + u * 2 + 2)[0]
                            sz = struct.unpack_from("<I", d, insns_start + u * 2 + 4)[0]
                            u += (sz * ew + 1) // 2 + 4
                        else: u += 1
                    elif op in (0x01,0x04,0x07,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f,0x10,0x11,0x12,0x1d,0x1e,0x21,0x27,0x28,0x7b,0x7c,0x7d,0x7e,0x7f,0x80,0x81,0x82,0x83,0x84,0x85,0x86,0x87,0x88,0x89,0x8a,0x8b,0x8c,0x8d,0x8e,0x8f,0xb0,0xb1,0xb2,0xb3,0xb4,0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xbb,0xbc,0xbd,0xbe,0xbf,0xc0,0xc1,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xcb,0xcc,0xcd,0xce,0xcf): u += 1
                    elif op in (0x02,0x05,0x08,0x13,0x15,0x16,0x19,0x1c,0x1f,0x20,0x22,0x23,0x29,0x2d,0x2e,0x2f,0x30,0x31,0x32,0x33,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x3b,0x3c,0x3d,0x44,0x45,0x46,0x47,0x48,0x49,0x4a,0x4b,0x4c,0x4d,0x4e,0x4f,0x50,0x51,0x52,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5a,0x5b,0x5c,0x5d,0x5e,0x5f,0x60,0x61,0x62,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x6b,0x6c,0x6d,0x90,0x91,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0x9b,0x9c,0x9d,0x9e,0x9f,0xa0,0xa1,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,0xa8,0xa9,0xaa,0xab,0xac,0xad,0xae,0xaf,0xd0,0xd1,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xdb,0xdc,0xdd,0xde,0xdf,0xe0,0xe1,0xe2): u += 2
                    elif op in (0x03,0x06,0x09,0x14,0x17,0x24,0x25,0x26,0x2a,0x2b,0x2c,0x6e,0x6f,0x70,0x71,0x72,0x74,0x75,0x76,0x77,0x78,0xfe,0xff): u += 3
                    elif op in (0xfa,0xfb): u += 4
                    elif op == 0x18: u += 5
                    else: u += 1

    assert str_p >= 20 and chk_p == 1 and aps_p == 1 and req_p >= 1 and fmt_p >= 2 and fin_p >= 1
    d[12:32] = hashlib.sha1(d[32:]).digest()
    struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xffffffff)
    print(f"    Patched unit_sdk.jar: {str_p} exynos9611->qcom, checkPreviewResult=true, isNeedAPSProcess=false, {req_p} mRequestNum->1, {fmt_p} mode fmt, {fin_p} finishExynosJpeg fmt")

with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_path, "w") as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename == "classes.dex":
            d = bytearray(data)
            patch_dex(d)
            data = bytes(d)
        zout.writestr(item, data)
os.replace(tmp_path, jar_path)
SDKPY
  sudo chown 0:0 "$UNIT_SDK"
  sudo chmod 644 "$UNIT_SDK"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$UNIT_SDK" 2>/dev/null || true
  fi
  sudo rm -f "$ROOTFS/product/framework/oat/arm64/com.oplus.camera.unit.sdk."* 2>/dev/null || true
fi

# 3c. Patch OplusCamera.apk (classes12.dex) with 16 KB page alignment for stored .so libs:
#     - BaseMode.K6 -> (p1 != null) (allows shutter click even when decisionResult.mCameraId mismatches)
#     - PortraitCapMode (yh/r0.Ed) -> return-void (mirrors A51 exynos9611 guard on M51 qcom)
OCAM_APK="$ROOTFS/system/my_product/app/OplusCamera/OplusCamera.apk"
if [ -f "$OCAM_APK" ]; then
  sudo python3 - "$OCAM_APK" << 'OCAMPY'
import hashlib, os, struct, sys, zipfile, zlib

src_apk = sys.argv[1]
tmp_apk = src_apk + ".m51tmp"

def read_uleb128(d, pos):
    res = shift = 0
    while True:
        b = d[pos]; pos += 1
        res |= (b & 0x7f) << shift
        if not (b & 0x80): return res, pos
        shift += 7

def patch_classes12(d: bytearray):
    str_ids_size, str_ids_off = struct.unpack_from("<II", d, 56)
    type_ids_size, type_ids_off = struct.unpack_from("<II", d, 64)
    method_ids_size, method_ids_off = struct.unpack_from("<II", d, 88)
    class_defs_size, class_defs_off = struct.unpack_from("<II", d, 96)

    def read_str(idx):
        off = struct.unpack_from("<I", d, str_ids_off + idx * 4)[0]
        while d[off] & 0x80: off += 1
        off += 1
        return bytes(d[off:d.index(b"\x00", off)])

    def read_type(idx):
        return read_str(struct.unpack_from("<I", d, type_ids_off + idx * 4)[0])

    def read_method(idx):
        cidx, pidx, nidx = struct.unpack_from("<HHI", d, method_ids_off + idx * 8)
        return read_type(cidx), read_str(nidx)

    patched = []
    for c in range(class_defs_size):
        cd_off = class_defs_off + c * 32
        cname = read_type(struct.unpack_from("<I", d, cd_off)[0])
        if cname not in (b"Lyh/r0;", b"Lcom/oplus/camera/module/BaseMode;"):
            continue
        class_data_off = struct.unpack_from("<I", d, cd_off + 24)[0]
        if not class_data_off: continue
        pos = class_data_off
        sf, pos = read_uleb128(d, pos)
        inf, pos = read_uleb128(d, pos)
        dm, pos = read_uleb128(d, pos)
        vm, pos = read_uleb128(d, pos)
        for _ in range(sf + inf):
            _, pos = read_uleb128(d, pos); _, pos = read_uleb128(d, pos)
        for section in (dm, vm):
            midx = 0
            for _ in range(section):
                diff, pos = read_uleb128(d, pos)
                midx += diff
                _, pos = read_uleb128(d, pos)
                code_off, pos = read_uleb128(d, pos)
                if not code_off: continue
                mc, mn = read_method(midx)
                insns_start = code_off + 16
                insns_sz = struct.unpack_from("<I", d, code_off + 12)[0]
                if cname == b"Lyh/r0;" and mn == b"Ed":
                    d[insns_start : insns_start + insns_sz * 2] = b"\x00" * (insns_sz * 2)
                    struct.pack_into("<H", d, insns_start, 0x000e)
                    patched.append("yh/r0.Ed -> return-void")
                elif cname == b"Lcom/oplus/camera/module/BaseMode;" and mn == b"K6":
                    regs_sz, ins_sz = struct.unpack_from("<HH", d, code_off)
                    p1_reg = regs_sz - ins_sz + 1
                    struct.pack_into("<H", d, code_off + 6, 0)
                    d[insns_start : insns_start + insns_sz * 2] = b"\x00" * (insns_sz * 2)
                    struct.pack_into("<HHHHHH", d, insns_start,
                        0x0012,
                        0x0039 | (p1_reg << 8), 0x0003,
                        0x000f,
                        0x1012,
                        0x000f,
                    )
                    patched.append("BaseMode.K6 -> (p1 != null)")

    assert len(patched) == 2, f"Expected 2 patches in OplusCamera classes12.dex, got {patched}"
    d[12:32] = hashlib.sha1(d[32:]).digest()
    struct.pack_into("<I", d, 8, zlib.adler32(d[12:]) & 0xffffffff)
    print("    Patched OplusCamera.apk (classes12.dex):", ", ".join(patched))

with zipfile.ZipFile(src_apk, "r") as zin, zipfile.ZipFile(tmp_apk, "w") as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename == "classes12.dex":
            d = bytearray(data)
            patch_classes12(d)
            data = bytes(d)
        zi = zipfile.ZipInfo(item.filename, date_time=item.date_time)
        zi.compress_type = item.compress_type
        zi.external_attr = item.external_attr
        if item.compress_type == zipfile.ZIP_STORED:
            align = 16384 if item.filename.endswith(".so") else 4
            hdr_end = zout.fp.tell() + 30 + len(zi.filename.encode("utf-8"))
            pad = (align - (hdr_end % align)) % align
            if pad:
                zi.extra = b"\x00" * pad
        zout.writestr(zi, data)
# Preserve donor's original APK Sig Block 42 (SignType:oplus_app_sha1 / cert B0A9BBFC...)
# so clean flashes install OplusCamera.apk AND retain all Oplus signature permissions
# (re-signing with a new key turns it into SignType:UNKNOWN and crashes on
# SUBSCRIBE_TO_KEYGUARD_LOCKED_STATE).
with open(src_apk, "rb") as _df:
    _donor_bytes = _df.read()
_deocd = _donor_bytes.rfind(b"PK\x05\x06")
assert _deocd != -1, "Missing EOCD in donor OplusCamera.apk"
_dcd_size, _dcd_off = struct.unpack_from("<II", _donor_bytes, _deocd + 12)
assert _donor_bytes[_dcd_off - 16 : _dcd_off] == b"APK Sig Block 42", "Missing APK Sig Block 42 in donor OplusCamera.apk"
_dblk_sz = struct.unpack_from("<Q", _donor_bytes, _dcd_off - 24)[0]
_sig_block = _donor_bytes[_dcd_off - 8 - _dblk_sz : _dcd_off]

with open(tmp_apk, "rb") as _pf:
    _patched_bytes = bytearray(_pf.read())
_peocd = _patched_bytes.rfind(b"PK\x05\x06")
assert _peocd != -1, "Missing EOCD in patched OplusCamera.apk"
_pcd_size, _pcd_off = struct.unpack_from("<II", _patched_bytes, _peocd + 12)
if _pcd_off >= 16 and _patched_bytes[_pcd_off - 16 : _pcd_off] == b"APK Sig Block 42":
    _old_sz = struct.unpack_from("<Q", _patched_bytes, _pcd_off - 24)[0]
    _old_start = _pcd_off - 8 - _old_sz
    del _patched_bytes[_old_start : _pcd_off]
    _pcd_off = _old_start
    _peocd -= (_old_sz + 8)
struct.pack_into("<I", _patched_bytes, _peocd + 16, _pcd_off + len(_sig_block))
with open(tmp_apk, "wb") as _of:
    _of.write(_patched_bytes[:_pcd_off])
    _of.write(_sig_block)
    _of.write(_patched_bytes[_pcd_off:])
print(f"    Preserved donor APK Sig Block 42 ({len(_sig_block)} bytes, SignType:oplus_app_sha1)")
os.replace(tmp_apk, src_apk)
OCAMPY
  sudo chown 0:0 "$OCAM_APK"
  sudo chmod 644 "$OCAM_APK"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$OCAM_APK" 2>/dev/null || true
  fi
  sudo rm -rf "$ROOTFS/system/my_product/app/OplusCamera/oat" 2>/dev/null || true
fi

# 4a. Remove A51 optical UDFPS fingerprint animation overlays (M51 uses side-mounted capacitive sensor)
UDFPS_REMOVED=0
while IFS= read -r -d '' ovl; do
  echo "    Removing optical UDFPS overlay: ${ovl#$ROOTFS}"
  sudo rm -rf "$ovl"
  UDFPS_REMOVED=$((UDFPS_REMOVED + 1))
done < <(sudo find "$ROOTFS" \( -iname "*fingerprint*anim*" -o -iname "*udfps*overlay*" \) -print0 2>/dev/null || true)
echo "    Removed $UDFPS_REMOVED optical UDFPS overlay path(s)"

# 4b. Port donor's standalone SoC-independent software Face Unlock AIDL v4 HAL (SenseTime/TFLite + Camera2)
DONOR_ZIP_PATH="${DL_DIR:-$ROOT_DIR/downloads}/donor_coloros17_a51.zip"
if [ -f "$DONOR_ZIP_PATH" ]; then
  echo "    Extracting Face Unlock AIDL v4 HAL (facehal) from donor vendor..."
  FH_TMP="$(mktemp -d)"
  unzip -oq "$DONOR_ZIP_PATH" "vendor.new.dat.br" "vendor.transfer.list" -d "$FH_TMP"
  brotli -d -o "$FH_TMP/vendor.new.dat" "$FH_TMP/vendor.new.dat.br"
  rm -f "$FH_TMP/vendor.new.dat.br"
  python3 "$ROOT_DIR/tools/sdat2img.py" "$FH_TMP/vendor.transfer.list" "$FH_TMP/vendor.new.dat" "$FH_TMP/vendor.img" >/dev/null
  rm -f "$FH_TMP/vendor.transfer.list" "$FH_TMP/vendor.new.dat"
  mkdir -p "$FH_TMP/vdir"
  fsck.erofs --extract="$FH_TMP/vdir" --force "$FH_TMP/vendor.img" >/dev/null 2>&1
  rm -f "$FH_TMP/vendor.img"

  VSRC="$FH_TMP/vdir"
  VDST="$ROOTFS/vendor"
  if [ -f "$VSRC/bin/hw/android.hardware.biometrics.face-service.facehal" ]; then
    sudo install -D -o 0 -g 2000 -m 0755 \
      "$VSRC/bin/hw/android.hardware.biometrics.face-service.facehal" \
      "$VDST/bin/hw/android.hardware.biometrics.face-service.facehal"
    sudo install -D -o 0 -g 0 -m 0644 \
      "$VSRC/etc/init/android.hardware.biometrics.face-service.facehal.rc" \
      "$VDST/etc/init/android.hardware.biometrics.face-service.facehal.rc"
    sudo install -D -o 0 -g 0 -m 0644 \
      "$VSRC/etc/vintf/manifest/android.hardware.biometrics.face-service.facehal.xml" \
      "$VDST/etc/vintf/manifest/android.hardware.biometrics.face-service.facehal.xml"

    for lib in \
      libjni_stfaceunlock_api.so \
      libfacehal_jni.so \
      libtensorflowlite.so \
      libtensorflowlite_gpu_delegate.so \
      libcamera2ndk_vendor.so \
      libsf_foundation_old.so; do
      if [ -f "$VSRC/lib64/$lib" ]; then
        sudo install -D -o 0 -g 0 -m 0644 "$VSRC/lib64/$lib" "$VDST/lib64/$lib"
        if command -v setfattr >/dev/null 2>&1; then
          sudo setfattr -n security.selinux -v "u:object_r:vendor_file:s0" "$VDST/lib64/$lib" 2>/dev/null || true
        fi
        echo "      Installed /vendor/lib64/$lib"
      else
        echo "      WARN: Missing $lib in donor vendor!" >&2
      fi
    done

    # facehal -> libcamera2ndk_vendor.so requires cameraservice HIDL 2.1/2.2 in /vendor/lib64/
    for hlib in android.frameworks.cameraservice.device@2.1.so android.frameworks.cameraservice.service@2.2.so; do
      HSRC=""
      if [ -f "$VSRC/lib64/$hlib" ]; then
        HSRC="$VSRC/lib64/$hlib"
      elif [ -f "$ROOTFS/system/system/lib64/$hlib" ]; then
        HSRC="$ROOTFS/system/system/lib64/$hlib"
      fi
      if [ -n "$HSRC" ]; then
        sudo install -D -o 0 -g 0 -m 0644 "$HSRC" "$VDST/lib64/$hlib"
        if command -v setfattr >/dev/null 2>&1; then
          sudo setfattr -n security.selinux -v "u:object_r:vendor_file:s0" "$VDST/lib64/$hlib" 2>/dev/null || true
        fi
        echo "      Installed /vendor/lib64/$hlib (from ${HSRC#$ROOTFS})"
      else
        echo "      WARN: Missing $hlib for facehal!" >&2
      fi
    done

    # facehal also checks /vendor/lib64/facehal/libjni_stfaceunlock_api.so
    sudo mkdir -p "$VDST/lib64/facehal"
    sudo ln -sf ../libjni_stfaceunlock_api.so "$VDST/lib64/facehal/libjni_stfaceunlock_api.so"

    if command -v setfattr >/dev/null 2>&1; then
      sudo setfattr -n security.selinux -v "u:object_r:hal_face_default_exec:s0" \
        "$VDST/bin/hw/android.hardware.biometrics.face-service.facehal" 2>/dev/null || true
      sudo setfattr -n security.selinux -v "u:object_r:vendor_configs_file:s0" \
        "$VDST/etc/init/android.hardware.biometrics.face-service.facehal.rc" \
        "$VDST/etc/vintf/manifest/android.hardware.biometrics.face-service.facehal.xml" 2>/dev/null || true
    fi

    V_FC="$VDST/etc/selinux/vendor_file_contexts"
    if [ -f "$V_FC" ] && ! sudo grep -q "face-service\\\\.facehal" "$V_FC"; then
      echo '/vendor/bin/hw/android\.hardware\.biometrics\.face-service\.facehal u:object_r:hal_face_default_exec:s0' | sudo tee -a "$V_FC" >/dev/null
    fi
    echo "    Installed Face Unlock AIDL v4 HAL (facehal + SenseTime/TFLite libs)"
  else
    echo "    WARN: facehal not found in donor vendor"
  fi
  rm -rf "$FH_TMP"
fi

# 5. Update About Phone device info & maintainer (Arnav3078, Galaxy M51, Snapdragon 730G, 64MP, 6.7")
MY_MANIFEST_PROP="$ROOTFS/system/my_manifest/build.prop"
MY_PRODUCT_PROP="$ROOTFS/system/my_product/build.prop"
if [ -f "$MY_MANIFEST_PROP" ]; then
  set_single_prop "$MY_MANIFEST_PROP" "ro.build.version.oplusrom.display" "17.0.1 | Arnav3078"
  set_single_prop "$MY_MANIFEST_PROP" "ro.vendor.oplus.market.name" "Galaxy M51"
  set_single_prop "$MY_MANIFEST_PROP" "ro.vendor.oplus.market.enname" "Galaxy M51"
fi
if [ -f "$MY_PRODUCT_PROP" ]; then
  set_single_prop "$MY_PRODUCT_PROP" "ro.build.version.oplusrom.display" "17.0.1 | Arnav3078"
  set_single_prop "$MY_PRODUCT_PROP" "ro.oplus.display.screenSizeInches.primary" "6.7"
  set_single_prop "$MY_PRODUCT_PROP" "ro.oplus.display.screenSizeCentimeter.primary" "17.02"
  set_single_prop "$MY_PRODUCT_PROP" "ro.vendor.oplus.camera.backCamSize" "64MP+12MP+5MP+5MP"
  set_single_prop "$MY_PRODUCT_PROP" "ro.vendor.oplus.camera.frontCamSize" "32MP"
  set_single_prop "$MY_PRODUCT_PROP" "ro.product.cpuinfo" "Snapdragon 730G"
  set_single_prop "$MY_PRODUCT_PROP" "ro.product.oplus.cpuinfo" "Snapdragon 730G"
fi

# 6. Fix DT2W infinite wake loop on M51 sec_ts (aot_enable,1 fires phantom EV_KEY 455/F4 on LPM entry,
#    which also prevents Tilt Detector / Raise to Wake from staying armed while asleep)
DT2W_RC="$ROOTFS/system/system/etc/init/s10p_dt2w.rc"
if [ -f "$DT2W_RC" ]; then
  sudo tee "$DT2W_RC" >/dev/null << 'DT2WEOF'
# M51 ColorOS 17: keep sec_ts aot_enable disabled so LPM entry doesn't emit phantom 0x01c7 wake events
on property:sys.boot_completed=1
    write /sys/class/sec/tsp/cmd aot_enable,0
DT2WEOF
  sudo chown 0:0 "$DT2W_RC"
  sudo chmod 644 "$DT2W_RC"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$DT2W_RC" 2>/dev/null || true
  fi
  echo "    Patched s10p_dt2w.rc -> aot_enable,0 (fixes DT2W wake loop & unblocks Raise to Wake)"
fi

SEC_KL="$ROOTFS/system/system/usr/keylayout/sec_touchscreen.kl"
if [ -f "$SEC_KL" ]; then
  sudo sed -i 's/^[[:space:]]*key[[:space:]]\+455[[:space:]]\+F4/# key 455   F4 (disabled on M51: phantom LPM wake event)/' "$SEC_KL"
  sudo chown 0:0 "$SEC_KL"
  sudo chmod 644 "$SEC_KL"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$SEC_KL" 2>/dev/null || true
  fi
  echo "    Commented out key 455 F4 in sec_touchscreen.kl"
fi

# 7. Fix About Phone battery capacity (6000 -> 7000 mAh) and strip OnePlus 13 wireless charging features
PWR_PROF="$ROOTFS/system/my_product/cust/CN/etc/power_profile/power_profile.xml"
if [ -f "$PWR_PROF" ]; then
  sudo sed -i 's|<item name="battery.capacity">6000</item>|<item name="battery.capacity">7000</item>|' "$PWR_PROF"
  sudo chown 0:0 "$PWR_PROF"
  sudo chmod 644 "$PWR_PROF"
  if command -v setfattr >/dev/null 2>&1; then
    sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$PWR_PROF" 2>/dev/null || true
  fi
  echo "    Patched power_profile.xml -> battery.capacity 7000 mAh"
fi

for FXML in \
  "$ROOTFS/system/my_product/etc/extension/com.oplus.app-features.xml" \
  "$ROOTFS/system/my_product/etc/extension/feature_com.android.battery.xml" \
  "$ROOTFS/system/my_product/etc/permissions/com.oppo.features_allnet_android.xml"; do
  if [ -f "$FXML" ]; then
    sudo python3 - "$FXML" << 'WLPY'
import sys
p = sys.argv[1]
drop = (
    "oplus.power.onwirelesscharger.support",
    "os.charge.settings.wirelesscharge.support",
    "oplus.power.wirelesschgwhenwired.support",
    "os.charge.settings.wirelesschargingcoil.position",
    "os.charge.settings.wirelesscharging.power",
)
lines = open(p, "r", encoding="utf-8", errors="ignore").readlines()
kept = [ln for ln in lines if not any(k in ln for k in drop)]
if len(kept) != len(lines):
    open(p, "w", encoding="utf-8", newline="\n").writelines(kept)
    print(f"    Stripped {len(lines) - len(kept)} wireless charging line(s) from {p}")
WLPY
    sudo chown 0:0 "$FXML"
    sudo chmod 644 "$FXML"
    if command -v setfattr >/dev/null 2>&1; then
      sudo setfattr -n security.selinux -v "u:object_r:system_file:s0" "$FXML" 2>/dev/null || true
    fi
  fi
done

echo "==> [7/7] Verifying zygote64 & key anti-bootloop properties..."
if sudo grep -q "^ro.zygote=zygote64_32" "$VEND_PROP"; then
  echo "ERROR: vendor/build.prop still has zygote64_32!" >&2
  exit 1
fi
echo "    vendor ro.zygote = $(sudo grep '^ro.zygote=' "$VEND_PROP" | head -n1)"
echo "    system abilist   = $(sudo grep '^ro.system.product.cpu.abilist=' "$SYS_PROP" | head -n1)"
echo "    sysext fp aidl   = $(sudo grep '^vendor.fingerprint.aidl.support=' "$SYSEXT_PROP" | head -n1)"
echo "    product bpf kver = $(sudo grep '^ro.bpf.kver_override=' "$PROD_PROP" | head -n1)"
echo "==> Patching complete!"

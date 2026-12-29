<p align="center">
  <img src="./assets/banner.jpg" alt="ColorOS 17 for Samsung Galaxy M51" width="100%" />
</p>

<p align="center">
  <img src="https://img.shields.io/badge/ColorOS-17.0.1-blue?style=for-the-badge" alt="ColorOS 17.0.1" />
  <img src="https://img.shields.io/badge/Android-17-3DDC84?style=for-the-badge&logo=android&logoColor=white" alt="Android 17" />
  <img src="https://img.shields.io/badge/Device-Galaxy%20M51%20(SM--M515F)-1428A0?style=for-the-badge&logo=samsung&logoColor=white" alt="Galaxy M51" />
  <img src="https://img.shields.io/badge/Kernel-LostPrime%204.14.357-orange?style=for-the-badge&logo=linux&logoColor=white" alt="LostPrime Kernel" />
</p>

<h1 align="center">ColorOS 17 for Samsung Galaxy M51</h1>

<p align="center">
  <b>ColorOS 17.0.1 (Android 17)</b> binary port for the <b>Samsung Galaxy M51 (SM-M515F / SM7150)</b>, powered by the <b>LostPrime</b> kernel and built with an automated EROFS patching pipeline.
</p>

---

> [!WARNING]
> **Flashing custom firmware voids your warranty and carries a risk of bricking your device.** Back up all important data before proceeding. This is an unofficial **beta** port — you are responsible for what you flash.

## Overview

**ColorOS17-SM7150** adapts the **OnePlus 13 → Galaxy S10 → Galaxy A51 (`v1.2.1`)** ColorOS 17.0.1 port to run on the **Samsung Galaxy M51 (`SM-M515F`)**.

- **Donor system:** ColorOS 17.0.1 (`system`, `system_ext`, `product` — EROFS)
- **Device base:** LineageOS 23.2 for `m51` (`vendor`, `odm`, `netbpfload`)
- **Kernel:** [LostPrime](https://github.com/kurtnettle/android_kernel_samsung_sm7150) by `kurtnettle` (Linux `4.14.357`, KernelSU)
- **Maintainer:** [@Arnav3078](https://github.com/Arnav3078)

## Features & What Works

- **Display & Graphics:** Smooth rendering via Qualcomm `hwcomposer.qcom.so` and `composer@2.4` dataspace patches
- **Launcher:** App Drawer mode enabled by default (`launcher_mode=1`)
- **Google Play Store:** Real ARM64 `Phonesky.apk` with extracted native libraries
- **Biometrics:**
  - Side-mounted capacitive fingerprint (`vendor.fingerprint.aidl.support=1`, optical UDFPS overlays removed)
  - Software Face Unlock (`vendor.facehal` AIDL v4 + HIDL `cameraservice` libraries)
- **Camera (`com.oplus.camera` `6.020.876`):**
  - Rear Main (`0`), Front (`1`), and Ultrawide (`2`) lenses
  - Photo capture & saving, Portrait mode, Pro mode, and Video
  - Clean-flash safe (`APK Sig Block 42` / `SignType:oplus_app_sha1` preserved)
- **Device Info & Battery:** Correct About Phone details (`Galaxy M51`, `Snapdragon 730G`, `64MP+12MP+5MP+5MP`, `32MP`, `6.7"`, `17.0.1 | Arnav3078`, `7000 mAh`), wireless charging flags removed
- **Power & Sleep:** Fixed `sec_ts` phantom wake loop (`s10p_dt2w.rc` + `sec_touchscreen.kl`)
- **Kernel 4.14 Compatibility:** Patched `netbpfload`, `libservice-connectivity.so`, and `libmeminfo.so` for Linux `4.14.357`
- **Setup Wizard Guard *(next build, commit `8a71245`)*:** Disables `OplusBootReg` `WelcomePage` once `user_setup_complete=1` so setup cannot loop on reboots

## Known Bugs

- **VoLTE** does not work (inherent to the port)
- **Double Tap to Wake (DT2W)** is disabled to prevent a `sec_ts` LPM wake loop
- **Raise to Wake** is currently inactive
- **Camera JPEG file size:** Saved photos are padded to ~92 MB due to Qualcomm HAL `Image_getBlobSize` (actual image data is normal and opens fine in Gallery)

## Installation

### Requirements
- Unlocked bootloader on **Galaxy M51 (`SM-M515F`)**
- EROFS-capable custom recovery (`twrp-3.7.0_11.1-m51-erofsodin.tar`)

### Clean Flash
1. Boot into TWRP recovery.
2. Perform **Format Data** (type `yes`) and reboot back to recovery.
3. Flash `ColorOS17_M515F_v1.0.3-Beta_20261216-210138.zip`.
4. Reboot to system.

> **Upgrading from `v1.0.2-Beta` without wiping?** You can install `OplusCamera_ColorOS17_M51_v1.0.3.apk` directly to get the working Camera fix.

### Current Release Checksums (`v1.0.3-Beta`)
- **ROM Zip:** `ColorOS17_M515F_v1.0.3-Beta_20261216-210138.zip`
  - SHA-256: `4bfae0b8e73363171a2a3d82cefc6f8651f08c16905366a8a004231c69385a92`
- **Camera APK:** `OplusCamera_ColorOS17_M51_v1.0.3.apk`
  - SHA-256: `6245c247cd54676f04a1837952a1d8945c57e37d7279ed613089aa6f5cf2c2d4`

## Credits

- **[@kurtnettle](https://github.com/kurtnettle)** — LostPrime kernel for Samsung SM7150
- **4pda**, **@dsr9611**, **@Freddel15** — Original OnePlus 13 → Galaxy S10 / Galaxy A51 ColorOS 17.0.1 port
- **LineageOS Team** — Galaxy M51 LineageOS 23.2 base (`vendor`, `odm`, `netbpfload`)

## License

This project is licensed under the terms of the [LICENSE](LICENSE) file in this repository.

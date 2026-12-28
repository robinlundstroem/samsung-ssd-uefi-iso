# Samsung SSD Firmware ISO → UEFI Bootable Converter

**Disclaimer** Made with Google Antigravity.

Converts official Samsung SSD firmware update ISOs (tested on **Samsung SSD 990 PRO `8B2QJXD7`**) into **UEFI + Legacy BIOS hybrid bootable ISOs** on Windows, with zero external dependencies.

> **Note:** This repository does **not** include any Samsung firmware or binaries. Download the official ISO directly from [Samsung's Semiconductor Download Center](https://semiconductor.samsung.com/consumer-storage/support/tools/) and run this script on your own copy.

---

## Why Samsung's Official ISO Fails to Boot in UEFI Mode

Inspecting Samsung's official `Samsung_SSD_990_PRO_8B2QJXD7.iso` reveals five separate issues that break UEFI booting on modern PCs:

1. **Missing El Torito UEFI (`0xEF`) boot catalog entry:** The ISO only registers Legacy BIOS (`ISOLINUX`) in its boot catalog, leaving a stale `[BOOT]/2-Boot-NoEmul.img` unreferenced.
2. **Missing MBR EFI System Partition (`0xEF`):** Writing the ISO to USB in raw/DD mode leaves no EFI partition for UEFI firmware to boot.
3. **Missing `/.disk/info` for GRUB:** Samsung bundled Ubuntu's GRUB 2.06 EFI binary, whose embedded `(memdisk)/grub.cfg` searches for `/.disk/info` to locate `/boot/grub/grub.cfg`. Without it, GRUB drops to a `grub>` prompt.
4. **Revoked 2021 Secure Boot shim:** The bundled `bootx64.efi` is Ubuntu `shim 15.4`, which is revoked by modern UEFI SBAT/DBX updates (and Samsung's `bzImage` kernel is unsigned anyway).
5. **Modern UEFI kernel compatibility gaps in Samsung's Linux 5.15.39 kernel:**
   - The kernel only includes `efifb` for UEFI display output (no `simpledrm` or GPU DRM drivers), so switching GRUB to `gfxterm` or using GRUB's non-EFI `linux` loader frequently causes a black screen.
   - `CONFIG_X86_X2APIC` is disabled in Samsung's kernel, causing an immediate silent freeze at `Booting...` on modern AMD/Intel motherboards unless **x2APIC** is disabled in BIOS.
   - Newer UEFI BIOSes can hang during `SetVirtualAddressMap` unless **`efi=noruntime`** is passed.

---

## What This Script Does

`Convert-SamsungIsoToUefi.ps1` uses only built-in Windows tools (`tar.exe`, `IMAPI2FS`, `ADODB.Stream`, and .NET):

- Extracts your official Samsung ISO and keeps `bzImage` and `initrd` **byte-for-byte untouched** (verified via SHA-256).
- Builds a spec-compliant **4 MB FAT16 EFI System Partition** (`efiboot.img`).
- Replaces the revoked shim with the ISO's GRUB 2.06 EFI binary (`grubx64.efi`) directly as `EFI/boot/bootx64.efi`.
- Adds `/.disk/info`, a fallback `/EFI/boot/grub.cfg`, and a clean `/boot/grub/grub.cfg` using native UEFI console (`terminal_output console`) and **`linuxefi` + `initrdefi`** with `efi=noruntime intel_iommu=off amd_iommu=off iommu=off` as the default boot entry (plus 3 fallback entries).
- Masters an ISO9660 + Joliet image with a dual **BIOS + UEFI (`0xEF`) El Torito catalog** and a non-overlapping **Hybrid MBR** (Partition 1 = `0x17` ISO, Partition 2 = `0xEF` FAT16 ESP).

---

## Quick Start (Windows 10 / 11)

1. Download the official firmware `.iso` for your drive from Samsung.
2. Open PowerShell in this folder and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\Convert-SamsungIsoToUefi.ps1 -InputIso "C:\path\to\Samsung_SSD_990_PRO_8B2QJXD7.iso"
   ```

   This generates `Samsung_SSD_990_PRO_8B2QJXD7_UEFI.iso` in the same folder and verifies that `bzImage` and `initrd` match their original SHA-256 hashes.

3. Flash the generated `*_UEFI.iso` to a USB drive using **Rufus** (GPT / UEFI non-CSM, ISO or DD mode), **Ventoy**, or **BalenaEtcher** (or simply copy all files from the ISO onto a FAT32-formatted USB drive).
(I used Ventoy)

---

## Required Temporary BIOS / UEFI Settings

Because Samsung's 2022 Linux 5.15.39 kernel is unsigned, built without `CONFIG_X86_X2APIC`, and uses `efifb` only, temporarily disable the following in BIOS/UEFI before booting the USB:

- **Secure Boot** → Disabled *(Samsung's kernel is unsigned)*
- **Intel VMD / RAID mode** → Disabled *(so `fumagician` can detect the NVMe drive directly)*
- **x2APIC** → Disabled *(prevents early-boot freeze right after `Booting...`)*
  - *AMD:* Advanced → AMD CBS → CPU/NBIO Common Options → Local APIC Mode / x2APIC
  - *Intel:* Advanced → CPU Configuration / System Agent → x2APIC
- **IOMMU / VT-d / Interrupt Remapping** → Disabled
- **Resizable BAR / Above 4G Decoding** → Disabled *(prevents `efifb` black screen on >4 GB GPU framebuffers)*

### Flashing & Cleanup

1. Boot the USB drive in **UEFI mode**.
2. Ventoy memdisk mode
3. Choose **Option 1 (`UEFI EFI-Stub + efi=noruntime - Recommended`)** in the GRUB menu.
4. Complete the firmware update inside Samsung's `fumagician` utility and reboot/power cycle as prompted.
5. **Re-enable** Secure Boot, x2APIC, IOMMU / VT-d, Resizable BAR / Above 4G Decoding, and Intel VMD (if your Windows installation relies on it) before booting back into Windows.

---

## Alternative: Running From a Modern Linux Live USB (If BIOS Has No x2APIC Toggle)

If your laptop/motherboard BIOS does not expose an **x2APIC** toggle, Samsung's 2022 kernel cannot boot natively in UEFI mode. Instead, pass `-ExtractLinuxPackage`:

```powershell
powershell -ExecutionPolicy Bypass -File .\Convert-SamsungIsoToUefi.ps1 -InputIso "C:\path\to\Samsung_SSD_990_PRO_8B2QJXD7.iso" -ExtractLinuxPackage
```

This also creates a `*_Linux` folder containing Samsung's statically linked `fumagician` binary, `.enc` firmware files, and a `run_update.sh` helper script. Copy that folder to a USB drive, boot any modern 64-bit **Ubuntu** or **Fedora** Live USB in UEFI mode (with Intel VMD disabled), open a terminal in the folder, and run:

```bash
sudo bash run_update.sh
```

---

## Disclaimer

Updating SSD firmware always carries a small risk—back up important data first and ensure your system will not lose power during flashing. This tool never modifies Samsung's kernel (`bzImage`), `initrd`, or firmware payload (`*.enc`); it only repairs the UEFI bootloader packaging. Provided under the [MIT License](LICENSE).

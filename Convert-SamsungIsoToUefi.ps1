<#
.SYNOPSIS
    Converts an official Samsung SSD firmware ISO into a UEFI + Legacy BIOS hybrid bootable ISO.

.DESCRIPTION
    Samsung's official SSD firmware ISOs (such as the 990 PRO 8B2QJXD7 ISO) ship with broken
    UEFI boot metadata:
      1. Missing El Torito UEFI (0xEF) boot catalog entry.
      2. Missing MBR EFI System Partition (0xEF) for raw/DD USB flashing.
      3. Missing /.disk/info required by Ubuntu GRUB's embedded memdisk config.
      4. Revoked 2021 Secure Boot shim (shim 15.4).
      5. GRUB config lacking UEFI EFI-stub handover (linuxefi/initrdefi) and efi=noruntime /
         IOMMU-off options needed by Samsung's Linux 5.15 kernel on modern UEFI motherboards.

    This script repacks the user's own official Samsung ISO on Windows (using built-in tar.exe
    and Windows IMAPI2FS—no external tools required), keeping bzImage and initrd byte-for-byte
    identical (verified via SHA-256).

    Optionally pass -ExtractLinuxPackage to also extract Samsung's statically linked fumagician
    updater and .enc firmware files from initrd for running on any modern Linux Live USB.

.PARAMETER InputIso
    Path to the official Samsung SSD firmware .iso file downloaded from Samsung.

.PARAMETER OutputIso
    Optional output path for the UEFI-bootable .iso file. Defaults to <InputName>_UEFI.iso
    in the same directory as InputIso.

.PARAMETER ExtractLinuxPackage
    If specified, also extracts fumagician, *.enc, and a helper run_update.sh into a
    <InputName>_Linux folder for running from any modern 64-bit Linux Live USB.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Convert-SamsungIsoToUefi.ps1 -InputIso "C:\Downloads\Samsung_SSD_990_PRO_8B2QJXD7.iso"

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\Convert-SamsungIsoToUefi.ps1 -InputIso ".\Samsung_SSD_990_PRO_8B2QJXD7.iso" -ExtractLinuxPackage
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$InputIso,

    [Parameter(Mandatory = $false)]
    [string]$OutputIso,

    [Parameter(Mandatory = $false)]
    [switch]$ExtractLinuxPackage
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Resolve paths cleanly
$InputIsoFull = (Resolve-Path -LiteralPath $InputIso).Path
$InputDir     = Split-Path -Path $InputIsoFull -Parent
$InputBase    = [System.IO.Path]::GetFileNameWithoutExtension($InputIsoFull)
$CleanLabel   = (($InputBase -replace '[^A-Za-z0-9_]', '_') -replace '_+', '_').Trim('_').ToUpperInvariant()
if ($CleanLabel.Length -gt 16) { $CleanLabel = $CleanLabel.Substring(0, 16) }
if ([string]::IsNullOrWhiteSpace($CleanLabel)) { $CleanLabel = 'SAMSUNG_SSD_FW' }

if ([string]::IsNullOrWhiteSpace($OutputIso)) {
    $OutputIsoFull = Join-Path $InputDir ($InputBase + '_UEFI.iso')
} else {
    $OutputIsoFull = [System.IO.Path]::GetFullPath($OutputIso)
}

# Helper class to stream IMAPI2FS IStream directly to disk
if (-not ('SamsungUefiIso.StreamHelper' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace SamsungUefiIso {
    public static class StreamHelper {
        public static void SaveStreamToFile(object comStream, string outPath) {
            IStream stm = (IStream)comStream;
            byte[] buf = new byte[1024 * 1024];
            IntPtr readPtr = Marshal.AllocHGlobal(sizeof(int));
            try {
                using (FileStream fs = new FileStream(outPath, FileMode.Create, FileAccess.Write)) {
                    while (true) {
                        stm.Read(buf, buf.Length, readPtr);
                        int n = Marshal.ReadInt32(readPtr);
                        if (n <= 0) break;
                        fs.Write(buf, 0, n);
                    }
                }
            } finally {
                Marshal.FreeHGlobal(readPtr);
                Marshal.ReleaseComObject(stm);
            }
        }
    }
}
"@
}

function Set-U16LE([byte[]]$buf, [int]$off, [uint16]$val) {
    $buf[$off]     = [byte]($val -band 0xFF)
    $buf[$off + 1] = [byte](($val -shr 8) -band 0xFF)
}

function Set-U32LE([byte[]]$buf, [int]$off, [uint32]$val) {
    $buf[$off]     = [byte]($val -band 0xFF)
    $buf[$off + 1] = [byte](($val -shr 8) -band 0xFF)
    $buf[$off + 2] = [byte](($val -shr 16) -band 0xFF)
    $buf[$off + 3] = [byte](($val -shr 24) -band 0xFF)
}

function Set-U32BE([byte[]]$buf, [int]$off, [uint32]$val) {
    $buf[$off]     = [byte](($val -shr 24) -band 0xFF)
    $buf[$off + 1] = [byte](($val -shr 16) -band 0xFF)
    $buf[$off + 2] = [byte](($val -shr 8) -band 0xFF)
    $buf[$off + 3] = [byte]($val -band 0xFF)
}

function Set-Ascii([byte[]]$buf, [int]$off, [string]$text) {
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($text)
    [Array]::Copy($bytes, 0, $buf, $off, $bytes.Length)
}

function New-Fat16EfiImage([byte[]]$bootEfiBytes, [byte[]]$grubCfgBytes, [string]$outPath) {
    # Build a spec-compliant 4 MB FAT16 image (8192 sectors of 512 bytes = 2048 ISO blocks,
    # 1 sector/cluster -> 8095 data clusters, strictly within FAT16 range 4085..65524)
    $bps = 512; $spc = 1; $rsvd = 1; $numFats = 2; $rootEnt = 512; $totSec = 8192; $fatSz = 32
    $rootSec = ($rootEnt * 32) / $bps
    $dataStartSec = $rsvd + ($numFats * $fatSz) + $rootSec
    $maxDataBytes = ($totSec - $dataStartSec - 2) * $bps
    if (($bootEfiBytes.Length + $grubCfgBytes.Length + 1024) -gt $maxDataBytes) {
        throw "EFI boot payload ($($bootEfiBytes.Length) bytes) exceeds 4 MB FAT16 capacity."
    }

    $img = New-Object byte[] ($totSec * $bps)

    # Boot Sector / FAT16 BPB
    $img[0] = 0xEB; $img[1] = 0x3C; $img[2] = 0x90
    Set-Ascii $img 3 'MSDOS5.0'
    Set-U16LE $img 11 $bps
    $img[13] = $spc
    Set-U16LE $img 14 $rsvd
    $img[16] = $numFats
    Set-U16LE $img 17 $rootEnt
    Set-U16LE $img 19 $totSec
    $img[21] = 0xF8
    Set-U16LE $img 22 $fatSz
    Set-U16LE $img 24 32
    Set-U16LE $img 26 64
    Set-U32LE $img 28 0
    Set-U32LE $img 32 0
    $img[36] = 0x80
    $img[37] = 0x00
    $img[38] = 0x29
    Set-U32LE $img 39 0x53414D39
    Set-Ascii $img 43 'EFI        '
    Set-Ascii $img 54 'FAT16   '
    $img[510] = 0x55; $img[511] = 0xAA

    $fat1Off = $rsvd * $bps
    $fat2Off = ($rsvd + $fatSz) * $bps
    $setFat = {
        param([int]$cluster, [uint16]$val)
        Set-U16LE $img ($fat1Off + $cluster * 2) $val
        Set-U16LE $img ($fat2Off + $cluster * 2) $val
    }

    & $setFat 0 0xFFF8
    & $setFat 1 0xFFFF
    & $setFat 2 0xFFFF # /EFI
    & $setFat 3 0xFFFF # /EFI/BOOT

    $clusBytes     = $spc * $bps
    $bootClusStart = 4
    $bootClusCount = [int][math]::Ceiling($bootEfiBytes.Length / $clusBytes)
    for ($i = 0; $i -lt $bootClusCount; $i++) {
        $c = $bootClusStart + $i
        if ($i -lt $bootClusCount - 1) { & $setFat $c ([uint16]($c + 1)) } else { & $setFat $c 0xFFFF }
    }

    $cfgClusStart = $bootClusStart + $bootClusCount
    $cfgClusCount = [int][math]::Ceiling($grubCfgBytes.Length / $clusBytes)
    for ($i = 0; $i -lt $cfgClusCount; $i++) {
        $c = $cfgClusStart + $i
        if ($i -lt $cfgClusCount - 1) { & $setFat $c ([uint16]($c + 1)) } else { & $setFat $c 0xFFFF }
    }

    $now     = Get-Date
    $dosDate = [uint16](((($now.Year - 1980) -band 0x7F) -shl 9) -bor ($now.Month -shl 5) -bor $now.Day)
    $dosTime = [uint16](($now.Hour -shl 11) -bor ($now.Minute -shl 5) -bor [math]::Floor($now.Second / 2))
    $setDirEnt = {
        param([int]$off, [string]$name11, [byte]$attr, [uint16]$cluster, [uint32]$size)
        Set-Ascii $img $off $name11
        $img[$off + 11] = $attr
        Set-U16LE $img ($off + 14) $dosTime
        Set-U16LE $img ($off + 16) $dosDate
        Set-U16LE $img ($off + 18) $dosDate
        Set-U16LE $img ($off + 22) $dosTime
        Set-U16LE $img ($off + 24) $dosDate
        Set-U16LE $img ($off + 26) $cluster
        Set-U32LE $img ($off + 28) $size
    }

    $rootOff = ($rsvd + $numFats * $fatSz) * $bps
    & $setDirEnt ($rootOff + 0)  'EFI        ' 0x08 0 0
    & $setDirEnt ($rootOff + 32) 'EFI        ' 0x10 2 0

    $efiDirOff = ($dataStartSec + (2 - 2) * $spc) * $bps
    & $setDirEnt ($efiDirOff + 0)  '.          ' 0x10 2 0
    & $setDirEnt ($efiDirOff + 32) '..         ' 0x10 0 0
    & $setDirEnt ($efiDirOff + 64) 'BOOT       ' 0x10 3 0

    $bootDirOff = ($dataStartSec + (3 - 2) * $spc) * $bps
    & $setDirEnt ($bootDirOff + 0)  '.          ' 0x10 3 0
    & $setDirEnt ($bootDirOff + 32) '..         ' 0x10 2 0
    & $setDirEnt ($bootDirOff + 64) 'BOOTX64 EFI' 0x20 ([uint16]$bootClusStart) ([uint32]$bootEfiBytes.Length)
    & $setDirEnt ($bootDirOff + 96) 'GRUB    CFG' 0x20 ([uint16]$cfgClusStart)  ([uint32]$grubCfgBytes.Length)

    [Array]::Copy($bootEfiBytes, 0, $img, ($dataStartSec + ($bootClusStart - 2) * $spc) * $bps, $bootEfiBytes.Length)
    [Array]::Copy($grubCfgBytes, 0, $img, ($dataStartSec + ($cfgClusStart - 2) * $spc) * $bps, $grubCfgBytes.Length)

    [System.IO.File]::WriteAllBytes($outPath, $img)
}

function Set-MbrPartition([byte[]]$buf, [int]$off, [byte]$status, [byte]$type, [uint32]$startLba, [uint32]$secCount) {
    $buf[$off]     = $status
    $buf[$off + 4] = $type
    Set-U32LE $buf ($off + 8)  $startLba
    Set-U32LE $buf ($off + 12) $secCount

    $sC = [math]::Floor($startLba / (64 * 32))
    $sR = $startLba % (64 * 32)
    $sH = [math]::Floor($sR / 32)
    $sS = ($sR % 32) + 1
    if ($sC -gt 1023) { $sC = 1023; $sH = 254; $sS = 63 }
    $buf[$off + 1] = [byte]$sH
    $buf[$off + 2] = [byte](($sS -band 0x3F) -bor (($sC -shr 2) -band 0xC0))
    $buf[$off + 3] = [byte]($sC -band 0xFF)

    $endLba = $startLba + $secCount - 1
    $eC = [math]::Floor($endLba / (64 * 32))
    $eR = $endLba % (64 * 32)
    $eH = [math]::Floor($eR / 32)
    $eS = ($eR % 32) + 1
    if ($eC -gt 1023) { $eC = 1023; $eH = 254; $eS = 63 }
    $buf[$off + 5] = [byte]$eH
    $buf[$off + 6] = [byte](($eS -band 0x3F) -bor (($eC -shr 2) -band 0xC0))
    $buf[$off + 7] = [byte]($eC -band 0xFF)
}

function Export-LinuxUpdaterPackage([string]$initrdPath, [string]$destDir, [string]$title) {
    Write-Host "`n[Linux Package] Extracting fumagician & firmware files from initrd..."
    $fs = [System.IO.File]::OpenRead($initrdPath)
    $gz = New-Object System.IO.Compression.GzipStream($fs, [System.IO.Compression.CompressionMode]::Decompress)
    $ms = New-Object System.IO.MemoryStream
    try {
        $gz.CopyTo($ms)
    } finally {
        $gz.Close()
        $fs.Close()
    }
    $cpio = $ms.ToArray()

    if (Test-Path -LiteralPath $destDir) { Remove-Item -LiteralPath $destDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null

    $pos = 0
    $extractedFiles = @()
    while ($pos + 110 -le $cpio.Length) {
        $magic = [System.Text.Encoding]::ASCII.GetString($cpio, $pos, 6)
        if ($magic -ne '070701' -and $magic -ne '070702') { break }
        $filesize = [Convert]::ToInt32([System.Text.Encoding]::ASCII.GetString($cpio, $pos + 54, 8), 16)
        $namesize = [Convert]::ToInt32([System.Text.Encoding]::ASCII.GetString($cpio, $pos + 94, 8), 16)
        $name = [System.Text.Encoding]::ASCII.GetString($cpio, $pos + 110, $namesize - 1)
        $dataStart = $pos + 110 + $namesize
        if ($dataStart % 4 -ne 0) { $dataStart += (4 - ($dataStart % 4)) }
        if ($name -eq 'TRAILER!!!') { break }

        if ($name -like 'root/fumagician/*' -and $filesize -gt 0 -and -not $name.EndsWith('.sh')) {
            $leaf = Split-Path $name -Leaf
            $bytes = New-Object byte[] $filesize
            [Array]::Copy($cpio, $dataStart, $bytes, 0, $filesize)
            [System.IO.File]::WriteAllBytes((Join-Path $destDir $leaf), $bytes)
            $extractedFiles += $leaf
        }
        $pos = $dataStart + $filesize
        if ($pos % 4 -ne 0) { $pos += (4 - ($pos % 4)) }
    }

    if ($extractedFiles -notcontains 'fumagician') {
        throw "Could not locate root/fumagician/fumagician inside initrd."
    }

    $runSh = @'
#!/usr/bin/env bash
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
    exec sudo bash "$0" "$@"
fi

if ! command -v unzip >/dev/null 2>&1; then
    echo "ERROR: 'unzip' is required by Samsung's fumagician updater."
    echo "Install it first (e.g. 'sudo apt update && sudo apt install -y unzip') and re-run."
    exit 1
fi

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="/tmp/samsung_ssd_fw_update"

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

cp "$SRC_DIR/fumagician" "$SRC_DIR"/*.enc "$WORK_DIR/"
chmod +x "$WORK_DIR/fumagician"

echo "Starting Samsung SSD Firmware Updater..."
echo "NOTE: Make sure Intel VMD / RAID is disabled in BIOS if your drive is not detected."
echo ""
cd "$WORK_DIR"
./fumagician
'@ -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText((Join-Path $destDir 'run_update.sh'), $runSh, [System.Text.UTF8Encoding]::new($false))
    Write-Host "[Linux Package] Created: $destDir (files: $($extractedFiles -join ', '), run_update.sh)"
}

# Create isolated temp workspace
$tempRoot   = Join-Path ([System.IO.Path]::GetTempPath()) ("samsung_uefi_" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$stagingDir = Join-Path $tempRoot 'staging'
$verifyDir  = Join-Path $tempRoot 'verify'
$efiImgPath = Join-Path $tempRoot 'efiboot.img'
$rawIsoPath = Join-Path $tempRoot 'raw_imapi.iso'

try {
    New-Item -ItemType Directory -Force -Path $stagingDir | Out-Null

    Write-Host "[1/5] Extracting original ISO: $InputIsoFull"
    & tar.exe -xf $InputIsoFull -C $stagingDir
    if ($LASTEXITCODE -ne 0) { throw "tar.exe failed to extract ISO (exit code $LASTEXITCODE)." }

    # Verify required Samsung files exist
    $bzPath     = Join-Path $stagingDir 'bzImage'
    $initrdPath = Join-Path $stagingDir 'initrd'
    $grubEfi    = Join-Path $stagingDir 'EFI\boot\grubx64.efi'
    $isoBinPath = Join-Path $stagingDir 'isolinux\isolinux.bin'

    foreach ($req in @($bzPath, $initrdPath, $grubEfi)) {
        if (-not (Test-Path -LiteralPath $req)) {
            throw "Required file not found in ISO: $req. Make sure this is an official Samsung SSD firmware ISO containing GRUB EFI."
        }
    }

    # Record original SHA-256 hashes of bzImage and initrd
    $origBzHash     = (Get-FileHash -LiteralPath $bzPath -Algorithm SHA256).Hash
    $origInitrdHash = (Get-FileHash -LiteralPath $initrdPath -Algorithm SHA256).Hash
    Write-Host "      bzImage SHA-256: $origBzHash"
    Write-Host "      initrd  SHA-256: $origInitrdHash"

    # Remove stale [BOOT] folder and old boot.cat if present
    $staleBootDir = Join-Path $stagingDir '[BOOT]'
    if (Test-Path -LiteralPath $staleBootDir) { Remove-Item -LiteralPath $staleBootDir -Recurse -Force }
    $oldBootCat = Join-Path $stagingDir 'isolinux\boot.cat'
    if (Test-Path -LiteralPath $oldBootCat) { Remove-Item -LiteralPath $oldBootCat -Force }

    Write-Host "[2/5] Preparing UEFI GRUB configs and FAT16 EFI boot image..."
    # Add /.disk/info so Ubuntu GRUB's embedded memdisk config finds /boot/grub/grub.cfg
    $diskDir = Join-Path $stagingDir '.disk'
    New-Item -ItemType Directory -Force -Path $diskDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $diskDir 'info'), "$InputBase UEFI`n", [System.Text.UTF8Encoding]::new($false))

    # Replace revoked 2021 shim with grubx64.efi directly
    $bootX64Path = Join-Path $stagingDir 'EFI\boot\bootx64.efi'
    Copy-Item -LiteralPath $grubEfi -Destination $bootX64Path -Force
    $mmX64Path = Join-Path $stagingDir 'EFI\boot\mmx64.efi'
    if (Test-Path -LiteralPath $mmX64Path) { Remove-Item -LiteralPath $mmX64Path -Force }

    # Main /boot/grub/grub.cfg (default = proven UEFI EFI-stub + efi=noruntime + IOMMU off)
    $grubDir = Join-Path $stagingDir 'boot\grub'
    New-Item -ItemType Directory -Force -Path $grubDir | Out-Null
    $mainGrubCfg = @"
set default=0
set timeout=10

insmod linuxefi
insmod all_video
insmod efi_gop
insmod efi_uga

terminal_output console

menuentry "1. $InputBase (UEFI EFI-Stub + efi=noruntime - Recommended)" {
    echo "Loading Samsung kernel (EFI handover + efi=noruntime)..."
    linuxefi /bzImage efi=noruntime intel_iommu=off amd_iommu=off iommu=off console=tty0 loglevel=7
    echo "Loading initrd..."
    initrdefi /initrd
    echo "Booting..."
}

menuentry "2. $InputBase (UEFI EFI-Stub - Standard)" {
    echo "Loading Samsung kernel (EFI handover)..."
    linuxefi /bzImage console=tty0 loglevel=7
    echo "Loading initrd..."
    initrdefi /initrd
    echo "Booting..."
}

menuentry "3. $InputBase (UEFI 1024x768 GOP + efi=noruntime)" {
    set gfxpayload=1024x768x32,1024x768,800x600x32,keep
    echo "Loading Samsung kernel (1024x768 GOP)..."
    linuxefi /bzImage efi=noruntime nomodeset intel_iommu=off amd_iommu=off iommu=off console=tty0 loglevel=7
    echo "Loading initrd..."
    initrdefi /initrd
    echo "Booting..."
}

menuentry "4. $InputBase (GRUB linux loader + 1024x768 + efi=noruntime)" {
    set gfxpayload=1024x768x32,1024x768,keep
    echo "Loading Samsung kernel (GRUB linux loader)..."
    linux /bzImage efi=noruntime nomodeset intel_iommu=off amd_iommu=off iommu=off console=tty0 loglevel=7
    echo "Loading initrd..."
    initrd /initrd
    echo "Booting..."
}
"@ -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText((Join-Path $grubDir 'grub.cfg'), $mainGrubCfg, [System.Text.UTF8Encoding]::new($false))

    # Fallback /EFI/boot/grub.cfg (placed in both ISO and FAT16 efiboot.img)
    $fallbackGrubCfg = @"
search --no-floppy --file --set=root /bzImage
set prefix=(`$root)/boot/grub
if [ -e `$prefix/grub.cfg ]; then
    source `$prefix/grub.cfg
else
    insmod linuxefi
    terminal_output console
    linuxefi /bzImage efi=noruntime intel_iommu=off amd_iommu=off iommu=off console=tty0 loglevel=7
    initrdefi /initrd
    boot
fi
"@ -replace "`r`n", "`n"
    $efiGrubCfgPath = Join-Path $stagingDir 'EFI\boot\grub.cfg'
    [System.IO.File]::WriteAllText($efiGrubCfgPath, $fallbackGrubCfg, [System.Text.UTF8Encoding]::new($false))

    # Build 4 MB FAT16 efiboot.img
    $bootEfiBytes = [System.IO.File]::ReadAllBytes($bootX64Path)
    $grubCfgBytes = [System.IO.File]::ReadAllBytes($efiGrubCfgPath)
    New-Fat16EfiImage -bootEfiBytes $bootEfiBytes -grubCfgBytes $grubCfgBytes -outPath $efiImgPath

    Write-Host "[3/5] Mastering ISO9660 + Joliet image with Windows IMAPI2FS..."
    $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
    $fsi.FileSystemsToCreate     = 3 # ISO9660 | Joliet
    $fsi.ISO9660InterchangeLevel = 2
    $fsi.VolumeName              = $CleanLabel
    $fsi.FreeMediaBlocks         = 0x100000
    $fsi.Root.AddTree($stagingDir, $false)

    $hasIsolinux = Test-Path -LiteralPath $isoBinPath
    $biosStream  = $null
    if ($hasIsolinux) {
        $biosStream = New-Object -ComObject ADODB.Stream
        $biosStream.Type = 1 # Binary
        $biosStream.Open()
        $biosStream.LoadFromFile($isoBinPath)

        $biosBoot = New-Object -ComObject IMAPI2FS.BootOptions
        $biosBoot.PlatformId   = 0 # x86 BIOS
        $biosBoot.Emulation    = 0 # No Emulation
        $biosBoot.Manufacturer = 'Samsung'
        $biosBoot.AssignBootImage($biosStream)
        $fsi.BootImageOptions  = $biosBoot
    } else {
        $efiStream = New-Object -ComObject ADODB.Stream
        $efiStream.Type = 1
        $efiStream.Open()
        $efiStream.LoadFromFile($efiImgPath)

        $efiBoot = New-Object -ComObject IMAPI2FS.BootOptions
        $efiBoot.PlatformId   = 0xEF # EFI
        $efiBoot.Emulation    = 0
        $efiBoot.Manufacturer = 'Samsung'
        $efiBoot.AssignBootImage($efiStream)
        $fsi.BootImageOptions = $efiBoot
        $biosStream = $efiStream
    }

    $result = $fsi.CreateResultImage()
    [SamsungUefiIso.StreamHelper]::SaveStreamToFile($result.ImageStream, $rawIsoPath)
    if ($biosStream) { $biosStream.Close() }

    Write-Host "[4/5] Appending FAT16 ESP and patching El Torito, ISOLINUX, and Hybrid MBR..."
    $rawBytes = [System.IO.File]::ReadAllBytes($rawIsoPath)
    $efiBytes = [System.IO.File]::ReadAllBytes($efiImgPath)
    if ($rawBytes.Length % 2048 -ne 0) { throw "Raw ISO size is not 2048-byte aligned." }
    if ($efiBytes.Length % 2048 -ne 0) { throw "efiboot.img size is not 2048-byte aligned." }

    $isoBlocks   = [uint32]($rawBytes.Length / 2048)
    $efiBlocks   = [uint32]($efiBytes.Length / 2048)
    $totalBlocks = $isoBlocks + $efiBlocks

    $finalBytes = New-Object byte[] ($rawBytes.Length + $efiBytes.Length)
    [Array]::Copy($rawBytes, 0, $finalBytes, 0, $rawBytes.Length)
    [Array]::Copy($efiBytes, 0, $finalBytes, $rawBytes.Length, $efiBytes.Length)

    # Update PVD & SVD Volume Space Size and find El Torito Boot Catalog LBA
    $bootCatLba = 0
    for ($sec = 16; $sec -lt 32; $sec++) {
        $off  = $sec * 2048
        $type = $finalBytes[$off]
        $id   = [System.Text.Encoding]::ASCII.GetString($finalBytes, $off + 1, 5)
        if ($id -ne 'CD001') { break }
        if ($type -eq 1 -or $type -eq 2) {
            Set-U32LE $finalBytes ($off + 80) $totalBlocks
            Set-U32BE $finalBytes ($off + 84) $totalBlocks
        } elseif ($type -eq 0) {
            $bootCatLba = [BitConverter]::ToUInt32($finalBytes, $off + 71)
        } elseif ($type -eq 255) {
            break
        }
    }
    if ($bootCatLba -eq 0) { throw "Could not find El Torito Boot Record in generated ISO." }

    $catOff = $bootCatLba * 2048
    $biosLba = [uint32]0
    if ($hasIsolinux) {
        $biosLba = [BitConverter]::ToUInt32($finalBytes, $catOff + 0x20 + 8)
        Set-U16LE $finalBytes ($catOff + 0x20 + 6) 4 # standard ISOLINUX 4-sector load

        # Write El Torito UEFI Section Header (+0x40) and UEFI Boot Entry (+0x60)
        for ($z = 0x40; $z -lt 0x80; $z++) { $finalBytes[$catOff + $z] = 0 }
        $finalBytes[$catOff + 0x40] = 0x91 # Final Section Header
        $finalBytes[$catOff + 0x41] = 0xEF # Platform = EFI
        Set-U16LE $finalBytes ($catOff + 0x42) 1

        $finalBytes[$catOff + 0x60] = 0x88 # Bootable
        $finalBytes[$catOff + 0x61] = 0x00 # No Emulation
        Set-U16LE $finalBytes ($catOff + 0x60 + 6) ([uint16]($efiBytes.Length / 512))
        Set-U32LE $finalBytes ($catOff + 0x60 + 8) $isoBlocks

        # Patch ISOLINUX Boot Info Table (bytes 8..63)
        $isoBinLen = (Get-Item -LiteralPath $isoBinPath).Length
        $isoBinOff = $biosLba * 2048
        [uint64]$csum = 0
        for ($p = 64; $p -lt $isoBinLen; $p += 4) {
            $w = [BitConverter]::ToUInt32($finalBytes, $isoBinOff + $p)
            $csum = ($csum + $w) % 4294967296
        }
        Set-U32LE $finalBytes ($isoBinOff + 8)  16
        Set-U32LE $finalBytes ($isoBinOff + 12) $biosLba
        Set-U32LE $finalBytes ($isoBinOff + 16) ([uint32]$isoBinLen)
        Set-U32LE $finalBytes ($isoBinOff + 20) ([uint32]$csum)
        for ($z = 24; $z -lt 64; $z++) { $finalBytes[$isoBinOff + $z] = 0 }

        # Copy SYSLINUX isohybrid MBR boot code (bytes 0..431) from original ISO
        $origFs = [System.IO.File]::OpenRead($InputIsoFull)
        try {
            $origMbr = New-Object byte[] 512
            $origFs.Read($origMbr, 0, 512) | Out-Null
        } finally {
            $origFs.Close()
        }
        [Array]::Copy($origMbr, 0, $finalBytes, 0, 432)
        Set-U32LE $finalBytes 432 ($biosLba * 4)
        Set-U32LE $finalBytes 436 0
    } else {
        # Point single EFI entry to appended efiboot.img
        Set-U16LE $finalBytes ($catOff + 0x20 + 6) ([uint16]($efiBytes.Length / 512))
        Set-U32LE $finalBytes ($catOff + 0x20 + 8) $isoBlocks
    }

    # Write non-overlapping Hybrid MBR: Partition 1 (0x17 ISO) + Partition 2 (0xEF FAT16 ESP)
    Set-U32LE $finalBytes 440 0x53414D39
    Set-U16LE $finalBytes 444 0x0000
    for ($i = 446; $i -lt 510; $i++) { $finalBytes[$i] = 0 }
    $part1Status = if ($hasIsolinux) { [byte]0x80 } else { [byte]0x00 }
    Set-MbrPartition $finalBytes 446 $part1Status 0x17 0 ($isoBlocks * 4)
    Set-MbrPartition $finalBytes 462 0x00         0xEF ($isoBlocks * 4) ($efiBlocks * 4)
    $finalBytes[510] = 0x55
    $finalBytes[511] = 0xAA

    $outParent = Split-Path -Path $OutputIsoFull -Parent
    if ($outParent -and -not (Test-Path -LiteralPath $outParent)) {
        New-Item -ItemType Directory -Force -Path $outParent | Out-Null
    }
    [System.IO.File]::WriteAllBytes($OutputIsoFull, $finalBytes)

    Write-Host "[5/5] Verifying output ISO integrity and SHA-256 checksums..."
    New-Item -ItemType Directory -Force -Path $verifyDir | Out-Null
    & tar.exe -xf $OutputIsoFull -C $verifyDir 'bzImage' 'initrd' 'boot/grub/grub.cfg' 'EFI/boot/bootx64.efi' '.disk/info'
    if ($LASTEXITCODE -ne 0) { throw "Verification extraction failed." }

    $newBzHash     = (Get-FileHash -LiteralPath (Join-Path $verifyDir 'bzImage') -Algorithm SHA256).Hash
    $newInitrdHash = (Get-FileHash -LiteralPath (Join-Path $verifyDir 'initrd')  -Algorithm SHA256).Hash
    if ($newBzHash -ne $origBzHash)         { throw "bzImage SHA-256 verification failed!" }
    if ($newInitrdHash -ne $origInitrdHash) { throw "initrd SHA-256 verification failed!" }

    # Optional Linux Live USB package extraction
    if ($ExtractLinuxPackage) {
        $linuxOutDir = Join-Path $InputDir ($InputBase + '_Linux')
        Export-LinuxUpdaterPackage -initrdPath $initrdPath -destDir $linuxOutDir -title $InputBase
    }

    Write-Host ""
    Write-Host "SUCCESS! UEFI-bootable ISO created and verified:" -ForegroundColor Green
    Write-Host "  Output:  $OutputIsoFull ($($finalBytes.Length) bytes)"
    Write-Host "  bzImage: SHA-256 matched ($newBzHash)"
    Write-Host "  initrd:  SHA-256 matched ($newInitrdHash)"
    Write-Host ""
    Write-Host "Before booting in UEFI mode, temporarily disable in BIOS:" -ForegroundColor Yellow
    Write-Host "  - Secure Boot"
    Write-Host "  - Intel VMD / RAID mode"
    Write-Host "  - x2APIC and IOMMU / VT-d / Interrupt Remapping"
    Write-Host "  - Resizable BAR / Above 4G Decoding"
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

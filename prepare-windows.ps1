#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Prepare')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Plan')]
    [switch] $Plan,

    [Parameter(Mandatory, ParameterSetName = 'VerifyImage')]
    [switch] $VerifyImage,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string] $ManifestPath = (Join-Path $PSScriptRoot 'assets/keenusb-mbr512.json')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-VerifiedManifest {
    param([string] $Path)

    $manifestFile = Get-Item -LiteralPath $Path
    if ($manifestFile.PSIsContainer) {
        throw 'Expected a manifest file.'
    }

    $manifest = Get-Content -LiteralPath $manifestFile.FullName -Raw | ConvertFrom-Json
    if ($manifest.schema_version -ne 1 -or
        [string] $manifest.image -cne 'keenusb-mbr512.img.gz' -or
        $manifest.image_bytes -ne 1073741824 -or $manifest.logical_sector_bytes -ne 512 -or
        $manifest.partition_start_lba -ne 2048 -or [string] $manifest.label -cne 'KEENUSB' -or
        [string] $manifest.filesystem_uuid -notmatch '^[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}$' -or
        [string] $manifest.image_sha256 -notmatch '^[a-fA-F0-9]{64}$' -or
        [string] $manifest.gzip_sha256 -notmatch '^[a-fA-F0-9]{64}$') {
        throw 'The manifest does not describe the supported 1 GiB, 512-byte-sector KEENUSB image.'
    }

    $archive = Get-Item -LiteralPath (Join-Path $manifestFile.DirectoryName $manifest.image)
    if ($archive.PSIsContainer -or (Get-FileHash -LiteralPath $archive.FullName -Algorithm SHA256).Hash -ne $manifest.gzip_sha256) {
        throw 'The USB image archive fails the SHA-256 check.'
    }

    [pscustomobject] @{
        ManifestFile = $manifestFile.FullName
        ArchiveFile = $archive.FullName
        Length = [long] $manifest.image_bytes
        PartitionStartLba = [uint32] $manifest.partition_start_lba
        Label = [string] $manifest.label
        FileSystemUuid = [string] $manifest.filesystem_uuid
        ImageHash = [string] $manifest.image_sha256
    }
}

function Read-ImageBytes {
    param(
        [System.IO.Stream] $Stream,
        [long] $Offset,
        [int] $Count
    )

    $Stream.Position = $Offset
    $bytes = [byte[]]::new($Count)
    $length = 0
    while ($length -lt $Count) {
        $read = $Stream.Read($bytes, $length, $Count - $length)
        if ($read -eq 0) {
            throw 'The raw USB image ended before its expected metadata.'
        }
        $length += $read
    }

    return ,$bytes
}

function Expand-VerifiedImage {
    param($Manifest, [string] $OutputPath)

    $archive = [System.IO.File]::OpenRead($Manifest.ArchiveFile)
    try {
        $gzip = [System.IO.Compression.GZipStream]::new($archive, [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $output = [System.IO.File]::Open($OutputPath, [System.IO.FileMode]::Truncate, [System.IO.FileAccess]::Write)
            try {
                $buffer = [byte[]]::new(1MB)
                $length = 0L
                while (($read = $gzip.Read($buffer, 0, $buffer.Length)) -gt 0) {
                    $length += $read
                    if ($length -gt $Manifest.Length) {
                        throw 'The archive expands beyond the expected size.'
                    }
                    $output.Write($buffer, 0, $read)
                }
            }
            finally {
                $output.Dispose()
            }
        }
        finally {
            $gzip.Dispose()
        }
    }
    finally {
        $archive.Dispose()
    }

    if ($length -ne $Manifest.Length -or
        (Get-FileHash -LiteralPath $OutputPath -Algorithm SHA256).Hash -ne $Manifest.ImageHash) {
        throw 'The raw USB image fails the length or SHA-256 check.'
    }

    $raw = [System.IO.File]::OpenRead($OutputPath)
    try {
        $mbr = Read-ImageBytes $raw 0 512
        $start = [BitConverter]::ToUInt32($mbr, 454)
        $sectors = [BitConverter]::ToUInt32($mbr, 458)
        if ($mbr[510] -ne 0x55 -or $mbr[511] -ne 0xaa -or
            $mbr[446] -ne 0 -or $mbr[450] -ne 0x83 -or $start -ne $Manifest.PartitionStartLba -or
            (([long] $start + $sectors) * 512) -ne $Manifest.Length -or
            @($mbr[462..509] | Where-Object { $_ -ne 0 }).Count -ne 0) {
            throw 'Expected one non-bootable Linux partition in the raw MBR image.'
        }

        $superblock = Read-ImageBytes $raw (([long] $start * 512) + 1024) 1024
        $label = [System.Text.Encoding]::ASCII.GetString($superblock, 120, 16).TrimEnd([char] 0)
        $uuid = [BitConverter]::ToString($superblock, 104, 16).Replace('-', '')
        $hasExtents = ([BitConverter]::ToUInt32($superblock, 96) -band 0x40) -ne 0
        if ([BitConverter]::ToUInt16($superblock, 56) -ne 0xef53 -or
            -not $hasExtents -or $label -cne $Manifest.Label -or
            $uuid -ne $Manifest.FileSystemUuid.Replace('-', '')) {
            throw 'The EXT4 superblock does not match the release manifest.'
        }
    }
    finally {
        $raw.Dispose()
    }
}

function Assert-WindowsStorageAvailable {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'Disk preparation requires Windows. Use -VerifyImage for an image-only check.'
    }

    foreach ($name in 'Get-Disk', 'Get-Partition', 'Clear-Disk', 'Get-CimInstance') {
        if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
            throw "Missing Windows command: $name. Use 64-bit Windows PowerShell 5.1 with the Windows Storage module."
        }
    }

    $currentUser = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($currentUser)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Open Windows PowerShell as administrator to inspect the disks and prepare the selected USB.'
        }
    }
    finally {
        $currentUser.Dispose()
    }
}

function Test-EligibleDisk {
    param($Disk, [long] $RequiredBytes)

    return (
        [string] $Disk.BusType -eq 'USB' -and
        [string] $Disk.HealthStatus -eq 'Healthy' -and
        $null -ne $Disk.IsBoot -and -not $Disk.IsBoot -and
        $null -ne $Disk.IsSystem -and -not $Disk.IsSystem -and
        $null -ne $Disk.IsOffline -and -not $Disk.IsOffline -and
        $null -ne $Disk.IsReadOnly -and -not $Disk.IsReadOnly -and
        -not $Disk.IsClustered -and
        -not [string]::IsNullOrWhiteSpace([string] $Disk.Path) -and
        [long] $Disk.LogicalSectorSize -eq 512 -and
        [long] $Disk.Size -ge $RequiredBytes
    )
}

function Get-UsbIdentity {
    param($Disk)

    $cimDisks = @(Get-CimInstance Win32_DiskDrive -Filter "Index = $($Disk.Number)")
    if ($cimDisks.Count -ne 1 -or
        [string]::IsNullOrWhiteSpace([string] $cimDisks[0].PNPDeviceID) -or
        [string] $cimDisks[0].DeviceID -ne ('\\.\PHYSICALDRIVE{0}' -f $Disk.Number)) {
        throw 'Windows could not match this disk to one physical USB device.'
    }

    [pscustomobject] @{
        Number = [int] $Disk.Number
        Size = [long] $Disk.Size
        LogicalSectorSize = [uint32] $Disk.LogicalSectorSize
        Path = [string] $Disk.Path
        SerialNumber = ([string] $Disk.SerialNumber).Trim()
        PnpDeviceId = [string] $cimDisks[0].PNPDeviceID
    }
}

function Get-MatchingUsbDisk {
    param($Expected, [long] $RequiredBytes)

    $matches = @(Get-Disk | Where-Object { [string] $_.Path -eq $Expected.Path })
    if ($matches.Count -ne 1 -or -not (Test-EligibleDisk $matches[0] $RequiredBytes)) {
        throw 'The selected USB was removed or its identity, health or access status changed.'
    }

    $actual = Get-UsbIdentity $matches[0]
    foreach ($field in 'Number', 'Size', 'LogicalSectorSize', 'Path', 'SerialNumber', 'PnpDeviceId') {
        if ($actual.$field -ne $Expected.$field) {
            throw "The selected USB changed its $field. Restart the script and select the device again."
        }
    }

    return $matches[0]
}

function Get-TargetPartitions {
    param($Disk)

    Get-Partition | Where-Object { $_.DiskNumber -eq $Disk.Number }
}

function Assert-SafePartitions {
    param(
        [AllowEmptyCollection()]
        [object[]] $Partitions,
        [string[]] $ProtectedPaths
    )

    foreach ($partition in $Partitions) {
        if ($partition.IsBoot -or $partition.IsSystem) {
            throw 'A partition on the selected drive is used to start Windows.'
        }
        foreach ($mountPath in @($partition.AccessPaths)) {
            if ($mountPath -match '^[a-zA-Z]:\\') {
                foreach ($path in $ProtectedPaths) {
                    if ([System.IO.Path]::GetFullPath($path).StartsWith($mountPath, [StringComparison]::OrdinalIgnoreCase)) {
                        throw 'The selected USB holds the running script, the release files or the temporary image.'
                    }
                }
            }
        }
    }
}

function New-ConfirmationCode {
    param($Identity)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $identityText = $Identity.Path + '|' + $Identity.PnpDeviceId + '|' + $Identity.SerialNumber + '|' + $Identity.Size
        $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identityText))
        return 'ERASE {0} {1}' -f $Identity.Number, [BitConverter]::ToString($digest, 0, 4).Replace('-', '')
    }
    finally {
        $sha.Dispose()
    }
}

function New-DiskSignature {
    $attachedSignatures = @(Get-Disk | Where-Object { $_.PartitionStyle -eq 'MBR' } | ForEach-Object { $_.Signature })
    $numberBytes = [byte[]]::new(4)
    $random = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        do {
            $random.GetBytes($numberBytes)
            $signature = [BitConverter]::ToUInt32($numberBytes, 0)
        } while ($signature -eq 0 -or $signature -in $attachedSignatures)
    }
    finally {
        $random.Dispose()
    }
    return $signature
}

function Add-NativeImageWriter {
    if ('KeeneticUsbPrep.ImageWriter' -as [type]) {
        return
    }

    # The Win32 interface works in Windows PowerShell 5.1, including disk handles
    # that the .NET Framework path APIs may not accept as ordinary files.
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using Microsoft.Win32.SafeHandles;

namespace KeeneticUsbPrep
{
    public static class ImageWriter
    {
        private const uint ReadWrite = 0xc0000000;
        private const uint ShareReadWrite = 3;
        private const uint OpenExisting = 3;
        private const uint WriteThrough = 0x80000000;
        private const uint ReserveAndCommit = 0x3000;
        private const uint PageReadWrite = 4;
        private const uint Release = 0x8000;
        private const uint GetDeviceNumber = 0x002d1080;
        private const uint GetLengthInfo = 0x0007405c;
        private const uint UpdateDiskProperties = 0x00070140;
        private const uint DiskDeviceType = 7;
        private const int SectorBytes = 512;
        private const int BufferBytes = 1024 * 1024;

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern SafeFileHandle CreateFileW(string name, uint access, uint shareMode,
            IntPtr security, uint disposition, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool DeviceIoControl(SafeFileHandle handle, uint controlCode,
            IntPtr input, uint inputLength, [Out] byte[] output, uint outputLength,
            out uint received, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetFilePointerEx(SafeFileHandle handle, long distance,
            out long position, uint moveMethod);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool WriteFile(SafeFileHandle handle, IntPtr data, int size,
            out int written, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadFile(SafeFileHandle handle, IntPtr data, int size,
            out int read, IntPtr overlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool FlushFileBuffers(SafeFileHandle handle);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern IntPtr VirtualAlloc(IntPtr address, UIntPtr size, uint allocationType, uint protect);

        [DllImport("kernel32.dll")]
        private static extern bool VirtualFree(IntPtr address, UIntPtr size, uint freeType);

        private static Win32Exception Failure(string operation)
        {
            int code = Marshal.GetLastWin32Error();
            return new Win32Exception(code, operation + ": " + new Win32Exception(code).Message);
        }

        private static byte[] Query(SafeFileHandle disk, uint operation, int size)
        {
            byte[] buffer = new byte[size];
            uint received;
            if (!DeviceIoControl(disk, operation, IntPtr.Zero, 0, buffer, (uint)size, out received, IntPtr.Zero))
                throw Failure("Inspecting the physical device");
            if (received != size)
                throw new IOException("Windows returned incomplete physical device metadata.");
            return buffer;
        }

        private static void Seek(SafeFileHandle disk, long offset)
        {
            long position;
            if (!SetFilePointerEx(disk, offset, out position, 0))
                throw Failure("Seeking on the physical USB device");
            if (position != offset)
                throw new IOException("Windows did not seek to the requested USB sector.");
        }

        private static void Write(SafeFileHandle disk, IntPtr buffer, byte[] data, int size)
        {
            Marshal.Copy(data, 0, buffer, size);
            int written;
            if (!WriteFile(disk, buffer, size, out written, IntPtr.Zero))
                throw Failure("Writing the physical USB device");
            if (written != size)
                throw new IOException("The USB device did not accept a complete block.");
        }

        private static void Read(SafeFileHandle disk, IntPtr buffer, byte[] data, int size)
        {
            int read;
            if (!ReadFile(disk, buffer, size, out read, IntPtr.Zero))
                throw Failure("Reading the physical USB device");
            if (read != size)
                throw new IOException("The USB device did not return a complete block.");
            Marshal.Copy(buffer, data, 0, size);
        }

        private static void ReadSource(Stream source, byte[] buffer, int size)
        {
            int offset = 0;
            while (offset < size)
            {
                int read = source.Read(buffer, offset, size - offset);
                if (read == 0)
                    throw new IOException("The staged USB image ended unexpectedly.");
                offset += read;
            }
        }

        private static string HashHex(byte[] hash)
        {
            return BitConverter.ToString(hash).Replace("-", "");
        }

        private static SafeFileHandle OpenDisk(string devicePath, int diskNumber, long diskSize)
        {
            // Use MSFT_Disk.Path rather than reopening by number. A different
            // plugged-in disk can be assigned the same PhysicalDrive number.
            SafeFileHandle handle = CreateFileW(devicePath, ReadWrite, ShareReadWrite,
                IntPtr.Zero, OpenExisting, WriteThrough, IntPtr.Zero);
            try
            {
                if (handle.IsInvalid)
                    throw Failure("Opening the physical USB device");
                byte[] device = Query(handle, GetDeviceNumber, 12);
                if (BitConverter.ToUInt32(device, 0) != DiskDeviceType ||
                    BitConverter.ToUInt32(device, 4) != (uint)diskNumber ||
                    BitConverter.ToInt64(Query(handle, GetLengthInfo, 8), 0) != diskSize ||
                    diskSize % SectorBytes != 0)
                    throw new IOException("The opened physical handle does not match the selected USB.");
                return handle;
            }
            catch
            {
                handle.Dispose();
                throw;
            }
        }

        public static void VerifyWritableHandle(string devicePath, int diskNumber, long diskSize)
        {
            // Opening and inspecting the handle does not change the disk.
            using (SafeFileHandle disk = OpenDisk(devicePath, diskNumber, diskSize)) { }
        }

        public static string WriteAndVerify(string devicePath, int diskNumber, long diskSize,
            string imageFile, long imageSize, string imageHash, uint signature)
        {
            if (diskSize < imageSize || imageSize <= SectorBytes)
                throw new IOException("The selected USB cannot contain the image.");
            using (FileStream source = File.Open(imageFile, FileMode.Open, FileAccess.Read, FileShare.Read))
            {
                // Hash the locked source again so even a change after staging cannot
                // alter what is written to the selected disk.
                using (SHA256 verifier = SHA256.Create())
                {
                    if (source.Length != imageSize || imageSize % SectorBytes != 0 ||
                        !String.Equals(HashHex(verifier.ComputeHash(source)), imageHash, StringComparison.OrdinalIgnoreCase))
                        throw new IOException("The staged image no longer matches the verified release.");
                    source.Position = 0;
                }

                using (SafeFileHandle disk = OpenDisk(devicePath, diskNumber, diskSize))
                {
                    IntPtr nativeBuffer = VirtualAlloc(IntPtr.Zero, (UIntPtr)BufferBytes, ReserveAndCommit, PageReadWrite);
                    if (nativeBuffer == IntPtr.Zero)
                        throw Failure("Allocating the disk I/O buffer");
                    try
                    {
                        return WriteAndCheck(source, disk, nativeBuffer, diskSize, imageSize, signature);
                    }
                    finally
                    {
                        VirtualFree(nativeBuffer, UIntPtr.Zero, Release);
                    }
                }
            }
        }

        private static string WriteAndCheck(Stream image, SafeFileHandle disk, IntPtr nativeBuffer,
            long diskSize, long imageSize, uint signature)
        {
            byte[] bootSector = new byte[SectorBytes];
            byte[] bytes = new byte[BufferBytes];
            ReadSource(image, bootSector, bootSector.Length);
            Array.Copy(BitConverter.GetBytes(signature), 0, bootSector, 440, 4);
            using (SHA256 expected = SHA256.Create())
            using (SHA256 observed = SHA256.Create())
            {
                // Invalidate a stale secondary GPT header even on a disk that
                // Windows already classified as RAW. All partitions were cleared.
                Seek(disk, diskSize - SectorBytes);
                Write(disk, nativeBuffer, bytes, SectorBytes);
                Seek(disk, SectorBytes);

                expected.TransformBlock(bootSector, 0, bootSector.Length, bootSector, 0);
                long remaining = imageSize - SectorBytes;
                while (remaining > 0)
                {
                    int count = (int)Math.Min(remaining, BufferBytes);
                    ReadSource(image, bytes, count);
                    expected.TransformBlock(bytes, 0, count, bytes, 0);
                    Write(disk, nativeBuffer, bytes, count);
                    remaining -= count;
                }

                // Publish the new partition table only after writing the payload.
                Seek(disk, 0);
                Write(disk, nativeBuffer, bootSector, bootSector.Length);
                if (!FlushFileBuffers(disk))
                    throw Failure("Flushing the USB device after writing");

                Seek(disk, 0);
                remaining = imageSize;
                while (remaining > 0)
                {
                    int count = (int)Math.Min(remaining, BufferBytes);
                    Read(disk, nativeBuffer, bytes, count);
                    observed.TransformBlock(bytes, 0, count, bytes, 0);
                    remaining -= count;
                }

                expected.TransformFinalBlock(new byte[0], 0, 0);
                observed.TransformFinalBlock(new byte[0], 0, 0);
                if (!String.Equals(HashHex(expected.Hash), HashHex(observed.Hash), StringComparison.Ordinal))
                    throw new IOException("USB readback SHA-256 did not match what was written.");

                uint received;
                if (!DeviceIoControl(disk, UpdateDiskProperties, IntPtr.Zero, 0,
                    null, 0, out received, IntPtr.Zero))
                    return "not refreshed by Windows";
                return "refreshed by Windows";
            }
        }
    }
}
'@
}

$manifest = Get-VerifiedManifest $ManifestPath
$temporaryImage = $null
try {
    if ($VerifyImage) {
        $temporaryImage = [System.IO.Path]::GetTempFileName()
        Expand-VerifiedImage $manifest $temporaryImage
        Write-Host "Verified archive, raw image, MBR and EXT4 label $($manifest.Label)."
        return
    }

    Assert-WindowsStorageAvailable

    $allUsb = @(Get-Disk | Where-Object { [string] $_.BusType -eq 'USB' })
    if ($allUsb.Count -eq 0) {
        throw 'Windows did not detect a physical USB disk. Connect the USB drive and run again.'
    }
    $eligible = @($allUsb | Where-Object { Test-EligibleDisk $_ $manifest.Length })
    $allUsb | Select-Object Number, FriendlyName, SerialNumber, PartitionStyle, LogicalSectorSize,
        @{Name = 'SizeGiB'; Expression = { [Math]::Round($_.Size / 1GB, 2) }},
        @{Name = 'Eligible'; Expression = { Test-EligibleDisk $_ $manifest.Length }} |
        Format-Table -AutoSize | Out-Host

    Write-Host 'Preparation writes a 1 GiB EXT4 partition image. A USB with 512-byte logical sectors is required.'
    if ($Plan) {
        Write-Host 'Plan only. No disk writes or formatting were performed.'
        return
    }
    if ($eligible.Count -eq 0) {
        throw 'No supported, healthy, online, writable USB disk was found. System and boot disks are excluded.'
    }

    $selection = Read-Host 'Enter the Number of the USB disk to prepare, or press Enter to cancel'
    if ([string]::IsNullOrWhiteSpace($selection)) {
        Write-Host 'Cancelled. No disk writes were performed.'
        return
    }
    $diskNumber = 0
    if (-not [int]::TryParse($selection, [ref] $diskNumber)) {
        throw 'Enter the numeric disk Number shown above.'
    }
    $selected = @($eligible | Where-Object { $_.Number -eq $diskNumber })
    if ($selected.Count -ne 1) {
        throw 'That disk was not eligible for preparation.'
    }
    $identity = Get-UsbIdentity $selected[0]
    $fresh = Get-MatchingUsbDisk $identity $manifest.Length
    $existing = @(Get-TargetPartitions $fresh)
    $protectedPaths = @($PSCommandPath, $manifest.ManifestFile, $manifest.ArchiveFile,
        [System.IO.Path]::GetTempPath())
    Assert-SafePartitions $existing $protectedPaths

    Write-Host "Selected disk $($fresh.Number), $($fresh.FriendlyName), $($fresh.Size) bytes."
    Write-Host "USB identity: $($identity.PnpDeviceId)"
    if ($identity.SerialNumber) {
        Write-Host "Reported serial number: $($identity.SerialNumber)"
    }
    if ($existing.Count -gt 0) {
        $existing | Select-Object PartitionNumber, DriveLetter, Size, Type | Format-Table -AutoSize | Out-Host
    }
    Write-Host 'All partitions and files on that USB will be removed. The remaining capacity will be unallocated.'
    $phrase = New-ConfirmationCode $identity
    $confirmation = Read-Host "Type $phrase to confirm, or press Enter to cancel"
    if ($confirmation -cne $phrase) {
        Write-Host 'Cancelled. No disk writes were performed.'
        return
    }

    $temporaryImage = [System.IO.Path]::GetTempFileName()
    Write-Host 'Verifying the image and expanding it into the local temporary directory.'
    Expand-VerifiedImage $manifest $temporaryImage
    Add-NativeImageWriter
    $signature = New-DiskSignature
    $fresh = Get-MatchingUsbDisk $identity $manifest.Length
    $existing = @(Get-TargetPartitions $fresh)
    Assert-SafePartitions $existing ($protectedPaths + $temporaryImage)
    [KeeneticUsbPrep.ImageWriter]::VerifyWritableHandle($identity.Path, $identity.Number, $identity.Size)
    if ([string] $fresh.PartitionStyle -ne 'RAW' -or $existing.Count -gt 0) {
        Clear-Disk -Path $identity.Path -RemoveData -RemoveOEM -Confirm:$false
    }

    $fresh = Get-MatchingUsbDisk $identity $manifest.Length
    if ([string] $fresh.PartitionStyle -ne 'RAW' -or @(Get-TargetPartitions $fresh).Count -ne 0) {
        throw 'Windows did not finish clearing the USB partition table. The new image was not written.'
    }

    Write-Host 'Writing the USB. Keep it connected while the complete image is read back and checked.'
    $refresh = [KeeneticUsbPrep.ImageWriter]::WriteAndVerify(
        $identity.Path, $identity.Number, $identity.Size, $temporaryImage, $manifest.Length, $manifest.ImageHash, $signature
    )
    Write-Host "USB prepared. The complete 1 GiB image passed readback verification ($refresh)."
    Write-Host 'Safely eject the USB in Windows. If Windows offers to format it, cancel that prompt.'
}
finally {
    if ($temporaryImage) {
        Remove-Item -LiteralPath $temporaryImage -Force
    }
}

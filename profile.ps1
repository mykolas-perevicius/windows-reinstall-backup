# Get-Item -Stream can fail at MAX_PATH. Ask NTFS directly using an extended
# local path and distinguish end-of-stream enumeration from an I/O failure.
function Initialize-StreamCheck {
    if ('ProfileStreamCheck' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class ProfileStreamCheck {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct StreamData {
        public long Size;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)]
        public string Name;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr FindFirstStreamW(string file, int level, out StreamData data, int flags);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool FindNextStreamW(IntPtr handle, out StreamData data);
    [DllImport("kernel32.dll")]
    static extern bool FindClose(IntPtr handle);

    public static bool HasNamedStreams(string path) {
        StreamData data;
        var handle = FindFirstStreamW(@"\\?\" + path, 0, out data, 0);
        if (handle == new IntPtr(-1)) throw new Win32Exception(Marshal.GetLastWin32Error());
        try {
            do {
                if (data.Name != "::$DATA") return true;
            } while (FindNextStreamW(handle, out data));
            int error = Marshal.GetLastWin32Error();
            if (error != 38) throw new Win32Exception(error); // ERROR_HANDLE_EOF
            return false;
        } finally { FindClose(handle); }
    }
}
'@
}

# Inspect every profile entry independently of the original backup selection.
# A blocked subtree counts as one unknown location, never as zero missing files.
$comparison = @{ Seen=0; Unknown=0; Complete=$false }
$misses = [Collections.Generic.List[object]]::new()
$warnings = [Collections.Generic.List[string]]::new()
$reasons = 'Skipped on purpose','Sensitive','Cloud-only','Unreadable','Newer since the backup','Missing or changed'

function Add-Miss($reason, $note, $candidate=$null) {
    if ($null -eq $size) { $comparison.Unknown++ }
    $misses.Add([pscustomobject]@{
        Path=$relative; Reason=$reason; Note=$note; Size=$size; Modified=$modified
        Candidate=$candidate
    })
}

function Inspect-ProfileItem($relative, $path) {
    $size = $null
    $modified = $null
    try {
        $attr = Get-Attributes $path
        if ($null -eq $attr) { throw 'Disappeared during the check' }
        $directory = [bool]($attr -band 16)
        if (!$directory) {
            $info = [IO.FileInfo]::new($path)
            $size = $info.Length
            $modified = $info.LastWriteTimeUtc
            $comparison.Seen++
        }
        if ([int]$attr -band 0x441000) {
            Add-Miss 'Cloud-only' 'Offline or recall flag. Download a local copy.'
            return
        }
        Assert-Local $attr $relative
        Assert-Name ([IO.Path]::GetFileName($path))
        if (!$names.Add($relative)) { throw 'Ambiguous Windows name' }
        if ($directory) {
            foreach ($child in [IO.Directory]::GetFileSystemEntries($path)) {
                Inspect-ProfileItem "$relative/$([IO.Path]::GetFileName($child))" $child
            }
            return
        }
        if ($IsWindows -and [ProfileStreamCheck]::HasNamedStreams($path)) {
            throw 'Additional NTFS data streams are not backed up'
        }
        $prior = $index[$relative]
        # No need to read the contents of excluded files just to report their absence.
        if (!$prior -and !$IncludeSensitive -and (Test-Sensitive $relative)) {
            Add-Miss 'Sensitive' 'Excluded. No verified copy.'
            return
        }
        if (!$prior -and !$IncludeSkipped -and !(Test-SelectedFile $relative $excludedDownloads)) {
            Add-Miss 'Skipped on purpose' 'Excluded. No verified copy.'
            return
        }
        $digest = Get-Digest $path
        $info.Refresh()
        if (!$info.Exists -or $size -ne $info.Length -or $modified -ne $info.LastWriteTimeUtc) {
            throw 'Changed during the check'
        }
        if ($prior -and $prior.Path -cne $relative) { throw 'Name differs by case' }
        if ($prior -and $prior.Directory) { throw 'Folder in backup, file in profile' }
        if ($prior -and $prior.Size -eq $size -and $prior.SHA256 -eq $digest) { return }

        $item = [ordered]@{ Path=$relative; Size=$size; SHA256=$digest; Directory=$false }
        if ($IsWindows) { $item.WindowsFlags = [int]$attr -band 3 }
        if (!(Get-Group $relative)) { $item.Supplemental = $true }
        $sensitive = Test-Sensitive $relative
        $skipped = !$prior -and !(Test-SelectedFile $relative $excludedDownloads)
        if (($sensitive -and !$IncludeSensitive) -or ($skipped -and !$IncludeSkipped)) { $item = $null }
        $note = if ($prior) { 'Contents differ' } else { 'No verified copy' }
        if ($sensitive) { Add-Miss 'Sensitive' $note $item }
        elseif ($skipped) { Add-Miss 'Skipped on purpose' $note $item }
        elseif ($started -and $modified.Ticks -gt $started) { Add-Miss 'Newer since the backup' $note $item }
        else { Add-Miss 'Missing or changed' $note $item }
    } catch { Add-Miss 'Unreadable' $_.Exception.Message }
}

function Compare-Profile {
    $comparison.Complete = $false
    $comparison.Seen = $comparison.Unknown = 0
    $misses.Clear()
    $index = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries) {
        if (!$inspection.Bad.Contains($entry.Path)) { $index.Add($entry.Path,$entry) }
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $manifest = $inspection.Manifest
    $excludedDownloads = $manifest.PSObject.Properties['ExcludeDownloads'] -and $manifest.ExcludeDownloads
    $started = if ($manifest.PSObject.Properties['StartedUtcTicks']) { $manifest.StartedUtcTicks } else { 0 }
    foreach ($child in [IO.Directory]::GetFileSystemEntries($original)) {
        Inspect-ProfileItem ([IO.Path]::GetFileName($child)) $child
    }
    if (!$comparison.Seen) { $warnings.Add('No original files could be confirmed.') }
    $comparison.Complete = $true
    return ,$names
}

function Invoke-ProfileCheck {
    $manifest = $inspection.Manifest
    if (!$manifest -or !$entries.Count) { throw 'No usable inventory for comparison.' }
    if (!$manifest.PSObject.Properties['ProfileId']) {
        $warnings.Add('This older backup cannot confirm the original profile path. Make a fresh backup.')
    } elseif ($manifest.ProfileId -ne (Get-ProfileId $original)) {
        $warnings.Add('The original profile path does not match this backup.')
    }
    Assert-Separate $original ($checkedPath + $separator)
    if ($IsWindows) {
        Initialize-StreamCheck
        try {
            $sourceDisk = (Get-Partition -DriveLetter $original[0] -ErrorAction Stop).DiskNumber
            $copyDisk = (Get-Partition -DriveLetter $checkedPath[0] -ErrorAction Stop).DiskNumber
            if ($null -eq $sourceDisk -or $null -eq $copyDisk -or $sourceDisk -eq $copyDisk) {
                $warnings.Add('Cannot confirm a separate backup disk.')
            }
        } catch { $warnings.Add('Cannot identify the disks. Check the drive letters and permissions.') }
    }
    $before = Compare-Profile
    if ($AddMissing) {
        if ($isZip) { throw 'Top up the original folder. ZIP files are read-only.' }
        if ($issues.Count -or $warnings.Count) { throw 'Cannot update an unverified backup or source.' }
        $eligible = @($misses | Where-Object { $null -ne $_.Candidate })
        if ($eligible.Count) {
            foreach ($miss in $eligible) { Write-Host "Would add or update $($miss.Path)" }
            if (!$WhatIfPreference) {
                if (!$PSCmdlet.ShouldProcess($checkedPath,'Add missing files and keep previous versions')) { throw 'Cancelled' }
                if (!$Yes -and (Read-Host 'Add these files to this unencrypted backup [y/N]') -ne 'y') { throw 'Cancelled' }
                Publish-TopUp $eligible
                $entries = @(Read-Inventory)
                $before = Compare-Profile
            }
        } else { Write-Host 'No eligible files to add.' }
    }
    # A second enumeration and hash pass catches changes to already visited folders.
    if (!$misses.Count -and !$warnings.Count -and !$issues.Count) {
        $after = Compare-Profile
        if (!$before.SetEquals($after)) { $warnings.Add('Profile entries changed during comparison.') }
        $sealBefore = $inspection.Seal
        $archive = $null
        try {
            if ($isZip) {
                Assert-Local (Get-Attributes $checkedPath) $checkedPath
                $archive = [IO.Compression.ZipFile]::OpenRead($checkedPath)
            }
            $null = Read-Inventory
        } finally { if ($archive) { $archive.Dispose() } }
        if ($sealBefore -ne $inspection.Seal) { $warnings.Add('The backup changed during comparison.') }
    }
}

# Watch for writes after an entry has already been hashed. A notification buffer
# overflow or a watcher error is also evidence that the scan cannot be trusted.
function Watch-ProfileCheck {
    $watch = [IO.FileSystemWatcher]::new($original)
    $prefix = [guid]::NewGuid().ToString('N')
    $subscriptions = [Collections.Generic.List[string]]::new()
    try {
        $watch.IncludeSubdirectories = $true
        $watch.NotifyFilter = 'FileName, DirectoryName, LastWrite, Size, Attributes'
        foreach ($eventName in 'Changed','Created','Deleted','Renamed','Error') {
            $id = "$prefix-$eventName"
            Register-ObjectEvent -InputObject $watch -EventName $eventName -SourceIdentifier $id
            $subscriptions.Add($id)
        }
        $watch.EnableRaisingEvents = $true
        Invoke-ProfileCheck
        if (Get-Event | Where-Object { $_.SourceIdentifier -in $subscriptions }) {
            $warnings.Add('The profile changed or monitoring was interrupted. Close apps and check again.')
        }
    } finally {
        $watch.Dispose()
        foreach ($id in $subscriptions) {
            Unregister-Event -SourceIdentifier $id -WhatIf:$false -Confirm:$false
            Get-Event | Where-Object SourceIdentifier -eq $id | Remove-Event -WhatIf:$false -Confirm:$false
        }
    }
}

function Format-Miss($miss) {
    $length = if ($null -eq $miss.Size) { 'unknown size' } else { "$($miss.Size) bytes" }
    $date = if ($miss.Modified) { $miss.Modified.ToString('u') } else { 'unknown date' }
    "  $($miss.Path) | $length | $date | $($miss.Note)"
}

function Get-ComparisonLines {
    $warnings
    if (!$comparison.Complete) { 'The original profile was not fully compared.'; return }
    "Profile files found: $($comparison.Seen). Missing or different files: $($misses.Count - $comparison.Unknown). Unchecked locations: $($comparison.Unknown)."
    if (!$misses.Count) { return }
    $ranked = @($misses | Where-Object { $null -ne $_.Size })
    'Ten biggest misses (known sizes)'
    $ranked | Sort-Object @{Expression='Size';Descending=$true},Path | Select-Object -First 10 | ForEach-Object { Format-Miss $_ }
    'Ten most recent misses (last written, UTC)'
    $ranked | Sort-Object @{Expression='Modified';Descending=$true},Path | Select-Object -First 10 | ForEach-Object { Format-Miss $_ }
    foreach ($reason in $reasons) {
        $group = @($misses | Where-Object Reason -eq $reason)
        "$reason ($($group.Count))"
        foreach ($miss in $group) { Format-Miss $miss }
    }
}

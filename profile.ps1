# Inspect every profile entry independently of the original backup selection.
# A blocked subtree counts as one unknown location, never as zero missing files.
$comparison = @{ Verified=$false; Disks=$null; Empty=0; Seen=0; Unknown=0; Complete=$false }
$misses = [Collections.Generic.List[object]]::new()
$warnings = [Collections.Generic.List[string]]::new()
$reasons = 'Skipped on purpose','Sensitive','Cloud-only','Unreadable','Newer since the backup','Missing or changed'

function Add-Miss($reason, $note, $candidate=$null, [switch]$Empty) {
    if ($Empty) { $comparison.Empty++ }
    elseif ($null -eq $size) { $comparison.Unknown++ }
    $misses.Add([pscustomobject]@{
        Path=$relative; Reason=$reason; Note=$note; Size=$size; Modified=$modified
        Candidate=$candidate; Empty=[bool]$Empty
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
        if ($IsWindows -and [ProfileStreamCheck]::HasNamedStreams($path)) {
            throw 'Additional NTFS data streams are not backed up'
        }
        $prior = $index[$relative]
        if ($prior -and $prior.Directory -ne $directory) { throw 'Entry type mismatch between file and folder' }
        if ($prior -and ![string]::Equals($prior.Path,$relative,[StringComparison]::Ordinal)) {
            throw 'Name differs by case or spelling'
        }
        if ($directory) {
            $children = [IO.Directory]::GetFileSystemEntries($path)
            if (!$children.Count -and !$index.ContainsKey($relative)) {
                $modified = [IO.Directory]::GetLastWriteTimeUtc($path)
                $record = [ordered]@{ Path=$relative; Directory=$true; Size=0; SHA256='' }
                if (!(Get-Group $relative)) { $record.Supplemental = $true }
                $reason = 'Missing or changed'
                if (!(Test-SelectedFile $relative $excludedDownloads)) {
                    $reason = 'Skipped on purpose'
                    if (!$IncludeSkipped) { $record = $null }
                }
                if (Test-Sensitive $relative) {
                    $reason = 'Sensitive'
                    if (!$IncludeSensitive) { $record = $null }
                }
                Add-Miss $reason 'Empty folder missing' $record -Empty
            }
            foreach ($child in $children) {
                Inspect-ProfileItem "$relative/$([IO.Path]::GetFileName($child))" $child
            }
            return
        }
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
    $comparison.Seen = $comparison.Unknown = $comparison.Empty = 0
    $misses.Clear()
    $index = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries) {
        if (!$inspection.Bad.Contains($entry.Path)) { $index.Add($entry.Path,$entry) }
    }
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $manifest = $inspection.Manifest
    $excludedDownloads = $manifest.PSObject.Properties['ExcludeDownloads'] -and $manifest.ExcludeDownloads
    $started = if ($manifest.PSObject.Properties['StartedUtcTicks']) { $manifest.StartedUtcTicks } else { 0 }
    if ($IsWindows -and [ProfileStreamCheck]::HasNamedStreams($original.TrimEnd($separator))) {
        $warnings.Add('The profile root contains additional NTFS data streams.')
    }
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
        try { $comparison.Disks = Get-DiskPair }
        catch { $warnings.Add("Cannot confirm a separate backup disk. $_") }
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
                # This is our only planned change to the backup. Reject unexpected
                # activity before publication, then watch the new complete pass.
                if ($IsWindows) {
                    Assert-Monitors
                    $script:backupGuard.Dispose()
                }
                Publish-TopUp $eligible
                if ($IsWindows) {
                    [TreeGuard]::PrepareDirectories($checkedPath)
                    $script:backupGuard = [TreeGuard]::new($checkedPath,$false)
                }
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
        $comparison.Verified = $true
    }
    if (!$IsWindows) { $warnings.Add('Only Windows can verify separate disks and NTFS streams. No wipe clearance.') }
}

function Get-DiskPair {
    if (!$IsWindows) { throw 'Windows disk checks unavailable' }
    $numbers = foreach ($letter in $original[0],$checkedPath[0]) {
        $partitions = @(Get-Partition -DriveLetter $letter -ErrorAction Stop)
        if ($partitions.Count -ne 1 -or $null -eq $partitions[0].DiskNumber -or
            [string]$partitions[0].DiskNumber -notmatch '^[0-9]+$') { throw 'Ambiguous disk lookup' }
        [uint32]$partitions[0].DiskNumber
    }
    if ($numbers[0] -eq $numbers[1]) { throw 'Both paths use the same disk' }
    $numbers -join '/'
}

function Assert-Monitors {
    if (!$sourceGuard -or !$backupGuard) { throw 'Monitoring could not start.' }
    if (!$sourceGuard.Reliable) { throw "Source monitoring detected a change or error. $($sourceGuard.Reason)" }
    if (!$backupGuard.Reliable) { throw "Backup monitoring detected a change or error. $($backupGuard.Reason)" }
}

function Get-WipeVerdict {
    if (!$IsWindows -or !$comparison.Disks -or !$comparison.Complete -or !$comparison.Verified -or
        $misses.Count -or $warnings.Count -or $issues.Count) { return $unsafe }
    if ($comparison.Disks -ne (Get-DiskPair)) { throw 'Disk assignments changed during the check.' }
    [void](Get-Root $original)
    if ($isZip) {
        Assert-Local (Get-Attributes $checkedPath) $checkedPath
        if (![IO.File]::Exists($checkedPath)) { throw 'Archive disappeared.' }
    } else {
        [void](Get-Root $checkedPath)
        if ((Get-Digest (Resolve-Entry $backup 'manifest.json')) -ne $inspection.Seal -or
            [IO.File]::ReadAllText((Resolve-Entry $backup 'manifest.json.sha256')) -ne $inspection.Seal) {
            throw 'The file list or checksum changed during verification.'
        }
    }
    # Allow queued filesystem notifications to arrive before reading the latch.
    [Threading.Thread]::Sleep(100)
    Assert-Monitors
    return 'SAFE TO WIPE this profile only if it stays unchanged and the backup disk is kept.'
}

function Format-Miss($miss) {
    $length = if ($miss.Empty) { 'empty folder' } elseif ($null -eq $miss.Size) { 'unknown size' } else { "$($miss.Size) bytes" }
    $date = if ($miss.Modified) { $miss.Modified.ToString('u') } else { 'unknown date' }
    "  $($miss.Path) | $length | $date | $($miss.Note)"
}

function Get-ComparisonLines {
    $warnings
    if (!$comparison.Complete) { 'The original profile was not fully compared.'; return }
    "Profile files found: $($comparison.Seen). Missing or different files: $($misses.Count - $comparison.Unknown - $comparison.Empty). Missing empty folders: $($comparison.Empty). Unchecked locations: $($comparison.Unknown)."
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

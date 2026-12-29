[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$BackupPath,
    [string]$TargetUser,
    [switch]$SelectiveRestore,
    [switch]$SkipUserFiles,
    [switch]$SkipConfigs,
    [string]$ProfilePath,
    [switch]$Yes
)
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host "This command requires PowerShell 7. Open pwsh instead of Windows PowerShell 5.1."
    exit 1
}
. "$PSScriptRoot/common.ps1"

function Assert-Inventory($directory, $prefix) {
    foreach ($item in [IO.Directory]::GetFileSystemEntries($directory)) {
        $relative = $prefix + [IO.Path]::GetFileName($item)
        $attr = Get-Attributes $item
        Assert-Local $attr $item
        if (!$known.Contains($relative)) { throw "Unlisted entry $relative" }
        if ($attr -band 16) { Assert-Inventory $item "$relative/" }
    }
}

function Read-Inventory {
    $manifest = Resolve-Entry $backup 'manifest.json'
    $seal = Resolve-Entry $backup 'manifest.json.sha256'
    if (![IO.File]::Exists($seal)) { throw 'Missing manifest checksum. Incomplete or older backup.' }
    if ([IO.File]::ReadAllText($seal) -ne (Get-Digest $manifest)) { throw 'Manifest checksum mismatch' }
    $data = [IO.File]::ReadAllText($manifest) | ConvertFrom-Json
    if ($data.Version -ne 1 -or $data.Entries -isnot [array] -or !$data.Entries.Count) { throw 'Invalid manifest' }
    $listed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $known = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $data.Entries) {
        $relative = $entry.Path
        if ($relative -isnot [string] -or !(Get-Group $relative) -or !$listed.Add($relative) -or
            $entry.Directory -isnot [bool] -or ($entry.Size -isnot [long] -and $entry.Size -isnot [int]) -or
            $entry.Size -lt 0 -or $entry.SHA256 -isnot [string]) { throw "Invalid or duplicate entry $relative" }
        [void]$known.Add($relative)
        $source = Resolve-Entry $payload $relative
        $attr = Get-Attributes $source
        if ($null -eq $attr -or [bool]($attr -band 16) -ne $entry.Directory) { throw "Missing or wrong type at $relative" }
        if ($entry.Directory) {
            if ($entry.Size -or $entry.SHA256) { throw "Invalid directory entry $relative" }
        } else {
            if ($entry.SHA256 -notmatch '^[a-f0-9]{64}$') { throw "Invalid checksum $relative" }
            Assert-Content $source $entry
        }
        # Application settings can have unlisted parent directories.
        $parent = [IO.Path]::GetDirectoryName($relative).Replace($separator,'/')
        while ($parent) {
            if (!$known.Add($parent)) { break }
            $parent = [IO.Path]::GetDirectoryName($parent).Replace($separator,'/')
        }
    }
    Assert-Inventory $payload ''
    $data.Entries
}

function Restore-Entry($entry) {
    $relative = $entry.Path
    $group = Get-Group $relative
    # My Games is selectable separately and also belongs to Documents.
    if ($relative -match '^Documents/My Games(/|$)' -and 'Documents' -in $selected -and !$SkipUserFiles) {
        $group = 'Documents'
    }
    if ($group -notin $selected -or ($SkipUserFiles -and $group -in $folders) -or
        ($SkipConfigs -and $group -notin $folders)) {
        Report Skipped "$relative excluded by selection"
        return
    }
    $dest = Resolve-Entry $target $relative
    $attr = Get-Attributes $dest
    if ($null -ne $attr -and [bool]($attr -band 16) -ne $entry.Directory) {
        throw "Destination type conflict at $dest"
    }
    if ($entry.Directory) {
        if ($null -eq $attr) {
            if ($WhatIfPreference) { Report Planned "create $dest" }
            else { [void][IO.Directory]::CreateDirectory($dest) }
        }
        return
    }
    $previous = $null
    $source = Resolve-Entry $payload $relative
    if ($null -ne $attr) {
        $previous = Get-Digest $dest
        if ($previous -eq $entry.SHA256) {
            Report Skipped "$relative identical"
            return
        }
        $kind = 'different'
        if ([IO.File]::GetLastWriteTimeUtc($dest) -gt [IO.File]::GetLastWriteTimeUtc($source)) { $kind = 'newer' }
        if ($WhatIfPreference) {
            Report Planned "ask before replacing $kind file $dest"
            return
        }
        if ((Read-Host "Save previous copy and replace $kind file $dest [y/N]") -ne 'y') {
            Report Skipped "$relative kept $kind file"
            return
        }
    }
    if ($WhatIfPreference) { Report Planned "restore $dest"; return }
    Copy-Verified $source $dest $entry $previous
    Report Copied $relative
}

try {
    if (!$BackupPath) {
        foreach ($drive in [IO.DriveInfo]::GetDrives()) {
            if ($drive.IsReady) {
                try { [IO.Directory]::GetDirectories($drive.RootDirectory.FullName,'WindowsBackup_*') | Out-Host }
                catch { Write-Warning "Cannot search $drive - $_" }
            }
        }
        $BackupPath = Read-Host 'Enter full backup folder path'
    }
    $backup = Get-Root $BackupPath
    if ($null -eq (Get-Attributes ($backup + "manifest.json"))) { throw "Missing manifest. Incomplete or legacy backup. Recover manually into an empty folder." }
    $payload = Get-Root ($backup + 'Files')
    if ($ProfilePath -and $TargetUser) { throw 'Choose one target profile' }
    if ($ProfilePath) { $target = Get-Root $ProfilePath }
    else { $target = Get-Profile C $TargetUser }
    Assert-Separate $backup $target
    Write-Host "Restore from $backup to $target"
    $selected = $groups
    if ($SelectiveRestore) {
        for ($i=0; $i -lt $groups.Count; $i++) { Write-Host "$($i+1) $($groups[$i])" }
        $choice = Read-Host 'Comma-separated numbers, A for all or N to cancel'
        if ($choice -eq 'N') { throw 'Cancelled' }
        if ($choice -ne 'A') {
            $selected = foreach ($number in $choice.Split(',')) {
                if ($number.Trim() -notmatch '^([1-9]|1[0-3])$') { throw 'Invalid selection' }
                $groups[[int]$number-1]
            }
        }
    }
    $entries = @(Read-Inventory)
    Write-Host "Verified $($entries.Count) entries"
    if (!$WhatIfPreference -and (!$PSCmdlet.ShouldProcess($target,'Restore verified backup') -or
        (!$Yes -and (Read-Host 'Confirm backup and target profile [y/N]') -ne 'y'))) { throw 'Cancelled' }
    foreach ($entry in $entries) {
        try { Restore-Entry $entry }
        catch { Report Failed "$($entry.Path) - $_" }
    }
} catch { Report Failed "$_" }
Finish

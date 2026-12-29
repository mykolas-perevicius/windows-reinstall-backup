[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$BackupPath,
    [string]$TargetUser,
    [switch]$SelectiveRestore,
    [switch]$SkipUserFiles,
    [switch]$SkipConfigs,
    [string]$ProfilePath,
    [switch]$Check,
    [switch]$AddMissing,
    [switch]$IncludeSkipped,
    [switch]$IncludeSensitive,
    [string]$ReportPath,
    [switch]$Quiet,
    [switch]$Yes
)
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host "This command requires PowerShell 7. Open pwsh instead of Windows PowerShell 5.1."
    exit 1
}
. "$PSScriptRoot/common.ps1"

. "$PSScriptRoot/inventory.ps1"
. "$PSScriptRoot/profile.ps1"
. "$PSScriptRoot/recovery.ps1"
$original = $null
$entries = @()
$unsafe = 'NOT SAFE TO WIPE - keep the originals.'
if ($AddMissing) { $Check = $true }

function Restore-Entry($entry) {
    $relative = $entry.Path
    $group = Get-Group $relative
    if (!$group) { $group = 'Additional' }
    # My Games is selectable separately and also belongs to Documents.
    if ($relative -match '^Documents/My Games(/|$)' -and 'Documents' -in $selected -and !$SkipUserFiles) {
        $group = 'Documents'
    }
    if ($group -notin $selected -or ($SkipUserFiles -and ($group -in $folders -or $group -eq 'Additional')) -or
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
        Write-Host "Conflict - $kind file $dest"
        if ((Read-Host "Save previous copy and replace it [y/N]") -ne 'y') {
            Report Skipped "$relative kept $kind file"
            return
        }
    }
    if ($WhatIfPreference) { Report Planned "restore $dest"; return }
    Copy-Verified $source $dest $entry $previous -Restoring
    if ($IsWindows -and $entry.PSObject.Properties['WindowsFlags']) {
        $flags = [int][IO.File]::GetAttributes($dest) -band (-bnot 3)
        [IO.File]::SetAttributes($dest,($flags -bor [int]$entry.WindowsFlags))
    }
    Report Copied $relative
}

try {
    if ($AddMissing -and !$ProfilePath) { throw 'AddMissing requires the original -ProfilePath.' }
    if (($IncludeSkipped -or $IncludeSensitive) -and !$AddMissing) { throw 'Inclusion options require -AddMissing.' }
    if (!$BackupPath) {
        foreach ($drive in [IO.DriveInfo]::GetDrives()) {
            if ($drive.IsReady) {
                try { [IO.Directory]::GetDirectories($drive.RootDirectory.FullName,'WindowsBackup_*') | Out-Host }
                catch { Write-Warning "Cannot search $drive - $_" }
            }
        }
        $BackupPath = Read-Host 'Enter full backup folder path'
    }
    if ($Check -and ($TargetUser -or $SelectiveRestore -or $SkipConfigs -or $SkipUserFiles)) {
        throw 'Check inspects the entire backup. Omit restore options.'
    }
    if ($ReportPath -and !$Check) { throw 'ReportPath requires -Check' }
    $checkedPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BackupPath).TrimEnd($separator)
    if (!$checkedPath -or $checkedPath -match '^[a-z]:$') { throw 'Choose a backup folder or ZIP, not a drive root' }
    $isZip = [IO.File]::Exists($checkedPath) -and $checkedPath.EndsWith('.zip',[StringComparison]::OrdinalIgnoreCase)
    try {
        if ($isZip) {
            if (!$Check) { throw 'Extract the ZIP to an empty folder before restoring' }
            [void](Get-Root ([IO.Path]::GetDirectoryName($checkedPath)))
            Assert-Local (Get-Attributes $checkedPath) $checkedPath
            $archive = [IO.Compression.ZipFile]::OpenRead($checkedPath)
        } else {
            $backup = Get-Root $checkedPath
            $payload = Resolve-Entry $backup 'Files'
            Repair-InterruptedUpdate
        }
        $entries = @(Read-Inventory)
    } catch [IO.InvalidDataException] {
        $issues.Add('The ZIP is damaged or cannot be opened. Try the original backup folder.')
    } catch { $issues.Add("Cannot verify this backup. $_") }
    finally { if ($archive) { $archive.Dispose() } }
    if ($Check) {
        if ($ProfilePath) {
            try {
                $original = Get-Root $ProfilePath
                Watch-ProfileCheck
            } catch { $warnings.Add("Comparison or top-up failed. $_") }
        }
        $verdict = $unsafe
        if ($comparison.Complete -and !$misses.Count -and !$warnings.Count -and !$issues.Count) {
            $verdict = 'SAFE TO WIPE this profile only if it stays unchanged and the backup disk is kept.'
        }
        Write-CheckReport
        Write-Host $verdict
        if ($issues.Count -or ($ProfilePath -and $verdict -eq $unsafe)) { exit 1 }
        exit 0
    }
    if ($issues.Count) { throw ($issues -join [Environment]::NewLine) }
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
                if ($number.Trim() -notmatch '^([1-9]|1[0-4])$') { throw 'Invalid selection' }
                $groups[[int]$number-1]
            }
        }
    }
    Write-Host "Verified $($entries.Count) entries"
    if (!$WhatIfPreference -and (!$PSCmdlet.ShouldProcess($target,'Restore verified backup') -or
        (!$Yes -and (Read-Host 'Confirm backup and target profile [y/N]') -ne 'y'))) { throw 'Cancelled' }
    foreach ($entry in $entries) {
        try { Restore-Entry $entry }
        catch { Report Failed "$($entry.Path) - $_" }
    }
} catch {
    Report Failed "$_"
    if ($Check) { Write-Host $unsafe; exit 1 }
}
Finish

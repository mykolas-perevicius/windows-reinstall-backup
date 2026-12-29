[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidatePattern('^[A-Z]$')][string]$TargetDrive,
    [ValidatePattern('^[A-Z]$')][string]$SourceDrive = 'C',
    [string]$Username,
    [switch]$ExcludeDownloads,
    [switch]$Compress,
    [string]$ProfilePath,
    [string]$DestinationPath,
    [switch]$IncludeSensitive,
    [switch]$Estimate,
    [switch]$PassThru,
    [switch]$Quiet,
    [switch]$Yes
)
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host "This command requires PowerShell 7. Open pwsh instead of Windows PowerShell 5.1."
    exit 1
}
. "$PSScriptRoot/common.ps1"

if ($Estimate) { $WhatIfPreference = $true }

# Walk only these parents to reach the selected application settings.
$appParents = @(
    'AppData', 'AppData/Roaming', 'AppData/Roaming/Code', 'AppData/Roaming/Code/User',
    'AppData/Roaming/Mozilla', 'AppData/Roaming/Mozilla/Firefox',
    'AppData/Local', 'AppData/Local/Google', 'AppData/Local/Google/Chrome',
    'AppData/Local/Google/Chrome/User Data', 'AppData/Local/Google/Chrome/User Data/Default',
    'AppData/Local/Packages'
)

function Flush-SmallFiles {
    if (!$pending.Count) { return }
    [ProfileTransfer]::SaveBatch($pending.ToArray(),$profileRoot)
    for ($i=0; $i -lt $pending.Count; $i++) {
        $job = $pending[$i]
        $record = $records[$i]
        if ($job.Error) {
            Report Failed "$($record.Path) - $($job.Error)"
        } else {
            $record.SHA256 = $job.Digest
            if ($IsWindows) { $record.WindowsFlags = $job.Flags }
            Report Copied $record.Path
        }
    }
    $pending.Clear()
    $records.Clear()
}

function Add-Entry($relative, $leaf=$null) {
    try {
        $group = Get-Group $relative
        if (!$group -and $relative -notin $appParents -and
            $relative -notmatch '^AppData/Local/Packages/Microsoft\.WindowsTerminal[^/]*(/LocalState)?$') {
            Report Skipped "$relative outside selected folders"
            return
        }
        if ($ExcludeDownloads -and $group -eq 'Downloads') {
            Report Skipped "$relative excluded by request"
            return
        }
        if (!$IncludeSensitive -and (Test-Sensitive $relative)) {
            Report Skipped "$relative potentially sensitive"
            return
        }
        # FileInfo from directory enumeration already carries size and flags.
        # Workers check the live path and stream before opening the new destination.
        $bulk = $leaf -is [IO.FileInfo] -and !([int]$leaf.Attributes -band 0x445600) -and $leaf.Length -le 1MB
        if ($bulk) {
            Assert-Name $leaf.Name
            $source = $leaf.FullName
            $attributes = $leaf.Attributes
            $directory = $false
        } else {
            $source = Resolve-Entry $profileRoot $relative
            $attributes = Get-Attributes $source
            if ($null -eq $attributes) { throw "Source disappeared at $relative" }
            if ($IsWindows -and [ProfileStreamCheck]::HasNamedStreams($source)) {
                throw 'Additional NTFS data streams cannot be saved. Preserve this item separately.'
            }
            $directory = [bool]($attributes -band 16)
        }
        if ($relative -in $folders -and !$directory) { throw "Expected folder at $relative" }
        if (!$group -and !$directory) { throw "Expected directory at $relative" }
        if (!$directory -and $group -eq 'GameConfigs' -and !(Test-SelectedFile $relative $ExcludeDownloads)) {
            Report Skipped "$relative outside game config types"
            return
        }
        if ($group) {
            if (!$seen.Add($relative)) { throw "Duplicate path $relative" }
            $dest = [IO.Path]::Combine($payload,$relative.Replace('/',$separator))
            $entry = [ordered]@{ Path=$relative; Directory=$directory; Size=0; SHA256='' }
            if (!$directory) {
                $script:fileCount++
                if ($IsWindows) { $entry.WindowsFlags = [int]$attributes -band 3 }
                $entry.Size = if ($bulk) { $leaf.Length } else { [IO.FileInfo]::new($source).Length }
                $script:logicalBytes += $entry.Size
                if ($WhatIfPreference -and !$Estimate) { $entry.SHA256 = Get-Digest $source }
            }
            if ($WhatIfPreference) {
                Report Planned "back up $relative ($($entry.Size) bytes)"
            } elseif ($directory) {
                [void][IO.Directory]::CreateDirectory($dest)
            } elseif ($bulk) {
                $pending.Add([ProfileTransfer+Job]@{ Source=$source; Destination=$dest; Length=$entry.Size })
                $records.Add($entry)
                if ($pending.Count -ge 32) { Flush-SmallFiles }
            } else {
                Copy-Verified $source $dest $entry $null
                Report Copied $relative
            }
            if (!$Estimate) { $entries.Add($entry) }
            $script:itemCount++
        }
        if ($directory) {
            $children = [IO.DirectoryInfo]::new($source).GetFileSystemInfos()
            $batchFiles = $group -and !$WhatIfPreference -and $children.Count -ge 64
            if ($batchFiles) {
                if (!('ProfileTransfer' -as [type])) { Add-Type -Path "$PSScriptRoot/FileTransfer.cs" }
                $pending = [Collections.Generic.List[ProfileTransfer+Job]]::new()
                $records = [Collections.Generic.List[object]]::new()
            }
            foreach ($child in $children) {
                if ($batchFiles) { Add-Entry "$relative/$($child.Name)" $child }
                else { Add-Entry "$relative/$($child.Name)" }
            }
            if ($batchFiles) { Flush-SmallFiles }
        }
    } catch { Report Failed "$relative - $_" }
}

try {
    if ($ProfilePath -and ($Username -or $PSBoundParameters.ContainsKey('SourceDrive'))) { throw 'Choose one source' }
    if ($DestinationPath -and $TargetDrive) { throw 'Choose one destination' }
    if ($ProfilePath) { $profileRoot = Get-Root $ProfilePath }
    else { $profileRoot = Get-Profile $SourceDrive $Username }
    if (!$DestinationPath) {
        if (!$TargetDrive) {
            Get-PSDrive -PSProvider FileSystem | Out-Host
            $TargetDrive = Read-Host 'Target drive letter'
        }
        if ($TargetDrive -notmatch '^[A-Z]$') { throw 'Invalid drive' }
        $DestinationPath = "${TargetDrive}:\"
    }
    $destination = Get-Root $DestinationPath
    Assert-Separate $profileRoot $destination
    if ($separator -eq '\' -and [IO.Path]::GetPathRoot($profileRoot) -eq [IO.Path]::GetPathRoot($destination)) {
        throw 'Use a different backup drive'
    }
    $computer = 'PC-' + (Get-ProfileId ([Environment]::MachineName)).Substring(0,10)
    if (!$Estimate) { Write-Host "Computer label $computer" }
    $backup = $destination + 'WindowsBackup_' + (Get-Date -Format yyyyMMdd_HHmmss) + '_' + [guid]::NewGuid().ToString('N')
    $payload = [IO.Path]::Combine($backup,'Files')
    if (!$Estimate) { Write-Host "Backup from $profileRoot to $backup" }
    Write-Warning 'Backup and ZIP are unencrypted. Use private encrypted storage. Check all skips before wiping.'
    if ($IncludeSensitive) { Write-Warning 'Sensitive stores including private keys may be copied in clear text.' }
    if (!$WhatIfPreference) {
        if (!$PSCmdlet.ShouldProcess($backup,'Back up profile') -or
            (!$Yes -and (Read-Host 'Confirm these drives and profile [y/N]') -ne 'y')) { throw 'Cancelled' }
        if ($null -ne (Get-Attributes $backup)) { throw 'Backup already exists' }
        [void][IO.Directory]::CreateDirectory($payload)
    }
    if ($IsWindows) { Initialize-StreamCheck }
    $started = [datetime]::UtcNow.Ticks
    $script:logicalBytes = 0L
    $script:itemCount = 0
    $script:fileCount = 0
    $entries = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($child in [IO.Directory]::GetFileSystemEntries($profileRoot)) {
        Add-Entry ([IO.Path]::GetFileName($child))
    }
    foreach ($folder in $folders) {
        if ($null -eq (Get-Attributes ($profileRoot + $folder))) { Report Skipped "$folder missing or redirected" }
    }
    if (!$counts.Failed -and !$fileCount) { throw 'No selected files found' }
    if (!$counts.Failed -and !$WhatIfPreference) {
        $manifest = [IO.Path]::Combine($backup,'manifest.json')
        $json = ConvertTo-Json -Compress -Depth 5 -InputObject @{
            Version=1; Skipped=$skips.ToArray(); Entries=$entries.ToArray()
            Computer=$computer; StartedUtcTicks=$started; ProfileId=(Get-ProfileId $profileRoot)
            ExcludeDownloads=[bool]$ExcludeDownloads
        }
        [IO.File]::WriteAllText($manifest,$json)
        if (![string]::Equals([IO.File]::ReadAllText($manifest),$json)) { throw 'Manifest write failed' }
        [IO.File]::WriteAllText("$manifest.sha256",(Get-Digest $manifest))
        if ($Compress) {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $partial = "$backup.zip.partial"
            [IO.Compression.ZipFile]::CreateFromDirectory($backup,$partial)
            [IO.File]::Move($partial,"$backup.zip")
            Write-Host "Extra archive $backup.zip (keep verified folder)"
        }
    } elseif ($WhatIfPreference -and $Compress) { Write-Host "Would also create $backup.zip" }
    if (!$counts.Failed -and ($Estimate -or $PassThru)) {
        [pscustomobject]@{
            Files=$fileCount; Items=$itemCount; Bytes=$logicalBytes; Skipped=$counts.Skipped
            Path=$(if (!$WhatIfPreference) { $backup })
        }
    }
    if ($counts.Failed) { Write-Warning 'Incomplete backup. Keep the originals.' }
} catch { Report Failed "$_" }
Finish

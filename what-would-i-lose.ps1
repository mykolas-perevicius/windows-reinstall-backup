# Metadata only. Do not call the copy, restore, checking or recovery engines here.
[CmdletBinding()]
param(
    [string]$BackupPath,
    [Alias('OutputPath')][string]$ReportPath,
    [string]$ProfilePath = $env:USERPROFILE,
    [string[]]$ScanRoot
)
if ($PSVersionTable.PSVersion.Major -lt 7) { Write-Host 'Run this command with PowerShell 7.'; exit 1 }
if (!$BackupPath -or !$ReportPath) { throw 'Specify -BackupPath and -ReportPath.' }
. "$PSScriptRoot/common.ps1"
. "$PSScriptRoot/loss-inventory.ps1"

$original = Get-Root $ProfilePath
$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath)
$parent = Get-Root ([IO.Path]::GetDirectoryName($destination))
Assert-Name ([IO.Path]::GetFileName($destination))
# Reject alternate spellings of backup paths too (including Windows short names).
for ($dir = [IO.DirectoryInfo]::new($parent); $dir; $dir = $dir.Parent) {
    if ([IO.File]::Exists([IO.Path]::Combine($dir.FullName,'manifest.json.sha256')) -or
        ($dir.Name -like 'WindowsBackup_*' -and [IO.Directory]::Exists([IO.Path]::Combine($dir.FullName,'Files')))) {
        throw 'Choose a report location outside backup folders.'
    }
}
if ([IO.Path]::GetExtension($destination) -ne '.html' -or $null -ne (Get-Attributes $destination)) {
    throw 'Choose a new .html file in an existing folder.'
}
$chosen = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BackupPath).TrimEnd($separator)
if (!$chosen -or $chosen -match '^[a-z]:$') { throw 'Choose a backup folder or ZIP.' }
[void](Get-Root ([IO.Path]::GetDirectoryName($chosen)))
Assert-Local (Get-Attributes $chosen) $chosen
if ($parent.StartsWith($chosen + $separator,[StringComparison]::OrdinalIgnoreCase)) {
    throw 'Save the report outside the backup.'
}
if (![IO.Directory]::Exists($chosen) -and
    (![IO.File]::Exists($chosen) -or [IO.Path]::GetExtension($chosen) -ne '.zip')) {
    throw 'Choose an existing backup folder or ZIP.'
}

if ($original -eq [IO.Path]::GetPathRoot($original)) { throw 'Select a user profile rather than a drive.' }
Assert-Name ([IO.Path]::GetFileName($chosen))
Assert-Separate $original ($chosen + $separator)
if ($PSBoundParameters.ContainsKey('ScanRoot')) {
    if (!$ScanRoot -or @($ScanRoot | Where-Object { [string]::IsNullOrWhiteSpace($_) }).Count) { throw 'Specify at least one scan folder.' }
    $roots = @($ScanRoot | ForEach-Object { Get-Root $_ })
    if (!($roots | Where-Object { $original.StartsWith($_,[StringComparison]::OrdinalIgnoreCase) })) {
        throw 'The scan must include the selected profile.'
    }
    $notes.Add('Limited scan. System-wide registration lists and locations outside the selected folders were not inspected.')
} else {
    if (!$IsWindows) { throw 'Specify -ScanRoot and -ProfilePath outside Windows.' }
    $roots = @(foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if ($drive.DriveType -ne 'Fixed') { continue }
        if ($drive.IsReady) { $drive.RootDirectory.FullName }
        else { Add-Gap 'Unavailable locations' $drive.Name 0 $true }
    })
    $roots += $original
    Read-InstalledNames
}
Read-Coverage
$scanned = [Collections.Generic.List[string]]::new()
foreach ($root in ($roots | Sort-Object Length)) {
    if ($scanned | Where-Object { $root.StartsWith($_,[StringComparison]::OrdinalIgnoreCase) }) { continue }
    $scanned.Add($root)
    Read-Tree $root
}
# Only write after all scanning and HTML generation. CreateNew also rejects a
# file appearing between path validation and this point.
$page = New-LossPage
[void](Get-Root $parent)
$bytes = [Text.Encoding]::UTF8.GetBytes($page)
$file = [IO.File]::Open($destination,'CreateNew','Write','None')
try { $file.Write($bytes,0,$bytes.Length); $file.Flush($true) }
finally { $file.Dispose() }
Write-Host 'Report created. Keep it private because it contains names.'

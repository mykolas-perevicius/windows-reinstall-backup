# Run only in an ephemeral GitHub-hosted Windows job.
param([ValidateSet('Recovery','Small','Sparse','BackupKill','RestoreKill','UpdateKill','Guide','RandomA','RandomB','History','ReturnGuide','Clearance','LossReport')][string]$Suite='Recovery')
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Requires a GitHub-hosted Windows runner'
}
Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$work = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($work)
$disk = "$work\sample.vhdx"
$src = "$work\sample"
$repo = Split-Path $PSScriptRoot

function Require($condition, $message) {
    if (!$condition) { throw $message }
    Write-Host "Passed - $message"
}
function DiskPart-Script([string[]]$commands) {
    [IO.File]::WriteAllLines("$work\disk.txt",$commands,[Text.Encoding]::ASCII)
    & diskpart.exe /s "$work\disk.txt"
    if ($LASTEXITCODE) { throw 'Virtual disk operation failed' }
}
function Invoke-TestCommand($name, $options, $expected=0) {
    $lines = & pwsh -NoProfile -NonInteractive -File "$repo\$name.ps1" @options
    $code = $LASTEXITCODE
    $lines | Write-Host
    Require ($code -eq $expected) "$name returned $expected"
}
function Get-Snapshot($folder) {
    $dirs = [IO.Directory]::GetDirectories($folder,'WindowsBackup_*')
    if ($dirs.Count -ne 1) { throw 'Expected exactly one snapshot' }
    $dirs[0]
}
function Save-Sample($folder, $expected=0, $extra=@()) {
    [void][IO.Directory]::CreateDirectory($folder)
    Invoke-TestCommand backup (@('-ProfilePath',$src,'-DestinationPath',$folder,'-Yes') + $extra) $expected
    Get-Snapshot $folder
}

foreach ($letter in 'Q','R') {
    if ([IO.DriveInfo]::GetDrives().Name -contains "${letter}:\") { throw 'Test drive already in use' }
}
$capacity = if ($Suite -in 'Small','Sparse','BackupKill','RestoreKill','UpdateKill') { 1536 } else { 128 }
try {
    DiskPart-Script @("create vdisk file=`"$disk`" maximum=$capacity type=expandable",
        'attach vdisk','create partition primary','format fs=ntfs quick label=SampleOnly','assign letter=Q')
    Require ([IO.DriveInfo]::new('Q').VolumeLabel -eq 'SampleOnly') 'Isolated NTFS volume'
    if ($Suite -in 'Small','Sparse') { . "$PSScriptRoot/Measure.ps1"; return }
    if ($Suite -eq 'LossReport') { . "$PSScriptRoot/LossReport.ps1"; return }
    if ($Suite -eq 'Clearance') { . "$PSScriptRoot/Clearance.ps1"; return }
    if ($Suite -eq 'ReturnGuide') { . "$PSScriptRoot/ReturnGuide.ps1"; return }
    if ($Suite -eq 'History') { . "$PSScriptRoot/History.ps1"; return }
    if ($Suite -like 'Random*') { . "$PSScriptRoot/RandomProfiles.ps1"; return }
    if ($Suite -like '*Kill') { . "$PSScriptRoot/Interrupt.ps1"; return }
    if ($Suite -eq 'Guide') { . "$PSScriptRoot/Guide.ps1"; return }
    $files = @{}
    foreach ($name in 'Documents\[x] café 📚.txt','Desktop\empty','Pictures\tiny.bin',
        ('Music\' + ('longfolder\' * 28) + 'song.bin')) {
        $path = "$src\$name"
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $bytes = [byte[]]::new($(if ($name -eq 'Desktop\empty') { 0 } else { 8193 }))
        [Random]::new($files.Count).NextBytes($bytes)
        [IO.File]::WriteAllBytes($path,$bytes)
        $files[$name] = $bytes
    }
    $special = 'Documents\[x] café 📚.txt'
    [IO.File]::SetAttributes("$src\$special",3)
    $snapshot = Save-Sample 'Q:\good' 0 @('-Compress')
    $manifest = [IO.File]::ReadAllText("$snapshot\manifest.json") | ConvertFrom-Json
    $listed = @($manifest.Entries | Where-Object { !$_.Directory })
    Require ($listed.Count -eq $files.Count) 'Manifest file count'
    foreach ($item in $listed) {
        $bytes = $files[$item.Path.Replace('/','\')]
        $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
        Require ($item.Size -eq $bytes.Length -and $item.SHA256 -ceq $hash) "Size and SHA-256 of $($item.Path)"
    }
    DiskPart-Script @("select vdisk file=`"$disk`"",'select partition 1','remove letter=Q','assign letter=R')
    $snapshot = Get-Snapshot 'R:\good'
    . "$PSScriptRoot/WindowsProfile.ps1"
    Test-ProfileCoverage
    Test-BatchFailure
    Invoke-TestCommand restore @('-Check','-BackupPath',"$snapshot.zip",'-ProfilePath',$src,'-ReportPath',"$work\zip-check.txt")
    Require ([IO.File]::ReadAllText("$work\zip-check.txt") -match '(?m)^SAFE TO WIPE') 'Original long and hidden filenames verified against the ZIP'
    $longFile = @($files.Keys | Where-Object { $_.Length -gt 260 })[0]
    $streamPath = "$src\$longFile" + ':extra'
    [IO.File]::WriteAllText($streamPath,'additional bytes')
    try {
        Invoke-TestCommand restore @('-Check','-BackupPath',$snapshot,'-ProfilePath',$src,'-ReportPath',"$work\streams.txt") 1
        Require ([IO.File]::ReadAllText("$work\streams.txt") -match 'Additional NTFS data streams') 'Named stream on a long path prevents clearance'
    } finally { [IO.File]::Delete($streamPath) }
    $report = "$work\folder.txt"
    Invoke-TestCommand restore @('-Check','-BackupPath',$snapshot,'-ReportPath',$report)
    Require ([IO.File]::ReadAllText($report).StartsWith('Backup check') -and
        [IO.File]::ReadAllText($report) -match 'COMPLETE for the recorded') 'Readable folder report'
    Invoke-TestCommand restore @('-Check','-BackupPath',"$snapshot.zip")

    # Change the payload while leaving the archive readable and its manifest intact.
    $damaged = "$work\damaged.zip"
    [IO.File]::Copy("$snapshot.zip",$damaged)
    $zip = [IO.Compression.ZipFile]::Open($damaged,'Update')
    try {
        $stream = $zip.GetEntry('Files/Pictures/tiny.bin').Open()
        try {
            $different = $stream.ReadByte() -bxor 1
            $stream.Position = 0
            $stream.WriteByte($different)
        } finally { $stream.Dispose() }
    } finally { $zip.Dispose() }
    Invoke-TestCommand restore @('-Check','-BackupPath',$damaged,'-ReportPath',"$work\damage.txt") 1
    Require ([IO.File]::ReadAllText("$work\damage.txt") -match 'Damaged file Pictures/tiny.bin') 'Damaged ZIP member identified'
    $stream = [IO.File]::OpenWrite($damaged)
    try { $stream.SetLength(20) } finally { $stream.Dispose() }
    Invoke-TestCommand restore @('-Check','-BackupPath',$damaged) 1
    [IO.File]::SetAttributes("$src\$special",'Normal')
    [IO.Directory]::Delete($src,$true)
    [void][IO.Directory]::CreateDirectory($src)
    Invoke-TestCommand restore @('-BackupPath',$snapshot,'-ProfilePath',$src,'-Yes')
    $actual = [IO.Directory]::GetFiles($src,'*','AllDirectories')
    Require ($actual.Count -eq $files.Count) 'Restored file count'
    foreach ($name in $files.Keys) {
        $bytes = [IO.File]::ReadAllBytes("$src\$name")
        Require ([Linq.Enumerable]::SequenceEqual[byte]($bytes,$files[$name])) "Every byte of $name"
    }
    Require (([int][IO.File]::GetAttributes("$src\$special") -band 3) -eq 3) 'Hidden and read-only flags restored'
    $edit = "$src\Pictures\tiny.bin"
    [IO.File]::WriteAllText($edit,'new work')
    [IO.File]::SetLastWriteTimeUtc($edit,[datetime]::UtcNow.AddHours(1))
    foreach ($answer in 'n','y') {
        $output = $answer | & pwsh -NoProfile -File "$repo\restore.ps1" -BackupPath $snapshot -ProfilePath $src -Yes
        $output | Write-Host
        Require ($LASTEXITCODE -eq 0 -and "$output" -match 'Conflict - newer file') "Prompt for newer file with answer $answer"
        if ($answer -eq 'n') {
            Require ([IO.File]::ReadAllText($edit) -eq 'new work') 'Declining keeps the newer bytes'
        }
    }
    $saved = [IO.Directory]::GetFiles("$src\Pictures",'tiny.bin.previous-*')
    Require ($saved.Count -eq 1 -and [IO.File]::ReadAllText($saved[0]) -eq 'new work') 'Approval saves previous version'
    Require ([Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes($edit),$files['Pictures\tiny.bin'])) 'Approval restores original bytes'

    $lock = [IO.File]::Open("$src\Pictures\tiny.bin",'Open','ReadWrite','None')
    try {
        $failed = Save-Sample 'R:\locked' 1
        Require (![IO.File]::Exists("$failed\manifest.json.sha256")) 'Locked file prevents completion'
    } finally { $lock.Dispose() }

    $outside = [IO.Directory]::CreateDirectory("$work\outside")
    [IO.File]::WriteAllText("$outside\sentinel",'untouched')
    $link = "$src\Documents\junction"
    [void](New-Item -ItemType Junction -Path $link -Target $outside.FullName)
    try {
        $failed = Save-Sample 'R:\junction' 1
        Require (![IO.File]::Exists("$failed\Files\Documents\junction\sentinel")) 'Junction was not followed'
    } finally { [IO.Directory]::Delete($link) }

    # Kill only our own backup child, after its first successful copy.
    $interruptedSource = "$work\unfinished"
    [void][IO.Directory]::CreateDirectory("$interruptedSource\Documents")
    [void][IO.Directory]::CreateDirectory('R:\interrupted')
    foreach ($n in 1..512) { [IO.File]::WriteAllText("$interruptedSource\Documents\$n.txt",'invented') }
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    foreach ($arg in '-NoProfile','-NonInteractive','-File',"$repo\backup.ps1",'-Yes','-ProfilePath',$interruptedSource,'-DestinationPath','R:\interrupted') {
        $start.ArgumentList.Add($arg)
    }
    $child = [Diagnostics.Process]::Start($start)
    try {
        while ($null -ne ($line = $child.StandardOutput.ReadLine())) {
            if ($line -match 'Copied - Documents/') { break }
        }
        Require ($null -ne $line -and !$child.HasExited) 'Backup interrupted after copying started'
    } finally {
        if (!$child.HasExited) { $child.Kill() }
        $child.WaitForExit()
        $child.Dispose()
    }
    $partial = Get-Snapshot 'R:\interrupted'
    Invoke-TestCommand restore @('-Check','-BackupPath',$partial,'-ReportPath',"$work\partial.txt") 1
    Require ([IO.File]::ReadAllText("$work\partial.txt") -match 'INCOMPLETE.*unreadable') 'Interrupted backup rejected'
    Invoke-TestCommand restore @('-BackupPath',$partial,'-ProfilePath',$src,'-Yes') 1

    [IO.File]::Delete("$snapshot\Files\Desktop\empty")
    [IO.File]::Delete("$snapshot\Files\Pictures\tiny.bin")
    Invoke-TestCommand restore @('-Check','-BackupPath',$snapshot,'-ReportPath',"$work\missing.txt") 1
    $missing = [IO.File]::ReadAllText("$work\missing.txt")
    Require ($missing -match 'Desktop/empty' -and $missing -match 'Pictures/tiny.bin') 'Both missing files reported'

    # Leave less room than the next staged restore and check its old file survives.
    $medium = [IO.File]::Create("$src\Documents\medium.bin")
    try { $medium.SetLength(12MB) } finally { $medium.Dispose() }
    $limited = Save-Sample 'R:\limited'
    [void][IO.Directory]::CreateDirectory('R:\trial\Documents')
    $existing = 'R:\trial\Documents\medium.bin'
    [IO.File]::WriteAllText($existing,'keep this')
    $filler = [IO.File]::Create('R:\space.bin')
    try { $filler.SetLength([IO.DriveInfo]::new('R').AvailableFreeSpace - 4MB) } finally { $filler.Dispose() }
    try {
        $output = 'y' | & pwsh -NoProfile -File "$repo\restore.ps1" -BackupPath $limited -ProfilePath R:\trial -Yes
        $output | Write-Host
        Require ($LASTEXITCODE -eq 1 -and "$output" -match 'Failed - Documents/medium.bin.*space') 'Real disk-full error on restore'
        Require ([IO.File]::ReadAllText($existing) -eq 'keep this') 'Full disk leaves the previous file intact'
        Require ([IO.Directory]::GetFiles('R:\trial\Documents').Count -eq 2) 'No partial file left alongside the two documents'
    } finally { [IO.File]::Delete('R:\space.bin') }

    # The file exceeds the entire 128 MiB test volume. Never fill a host drive.
    $large = [IO.File]::Create("$src\Documents\big.bin")
    try { $large.SetLength(135MB) } finally { $large.Dispose() }
    Require ([IO.DriveInfo]::new('R').VolumeLabel -eq 'SampleOnly') 'Only fill the disposable volume'
    $failed = Save-Sample 'R:\full' 1
    Require (![IO.File]::Exists("$failed\manifest.json.sha256")) 'Insufficient space prevents completion'
} finally {
    if ([IO.File]::Exists($disk)) {
        DiskPart-Script @("select vdisk file=`"$disk`"",'detach vdisk')
    }
}

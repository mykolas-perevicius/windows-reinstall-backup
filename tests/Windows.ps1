# Run only in an ephemeral GitHub-hosted Windows job.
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
try {
    DiskPart-Script @("create vdisk file=`"$disk`" maximum=128 type=expandable",
        'attach vdisk','create partition primary','format fs=ntfs quick label=SampleOnly','assign letter=Q')
    Require ([IO.DriveInfo]::new('Q').VolumeLabel -eq 'SampleOnly') 'Isolated NTFS volume'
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
    [IO.Directory]::Delete($src,$true)
    [void][IO.Directory]::CreateDirectory($src)
    Invoke-TestCommand restore @('-BackupPath',$snapshot,'-ProfilePath',$src,'-Yes')
    $actual = [IO.Directory]::GetFiles($src,'*','AllDirectories')
    Require ($actual.Count -eq $files.Count) 'Restored file count'
    foreach ($name in $files.Keys) {
        $bytes = [IO.File]::ReadAllBytes("$src\$name")
        Require ([Linq.Enumerable]::SequenceEqual[byte]($bytes,$files[$name])) "Every byte of $name"
    }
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

# Run from Windows.ps1 on a fresh virtual disk.
Add-Type -Path "$repo/FileTransfer.cs"
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.IO;
public static class SampleStorage {
    [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
    static extern uint GetCompressedFileSizeW(string path, out uint high);
    public static long Allocated(string path) {
        uint high;
        uint low = GetCompressedFileSizeW(path, out high);
        if (low == uint.MaxValue && Marshal.GetLastWin32Error() != 0) throw new IOException(path);
        return ((long)high << 32) + low;
    }
    public static void MakeSmall(string root) {
        for (int d=0; d<100; d++) {
            string dir = Directory.CreateDirectory(Path.Combine(root,d.ToString())).FullName;
            for (int f=0; f<500; f++) {
                byte[] bytes = new byte[512];
                new Random(500*d+f).NextBytes(bytes);
                File.WriteAllBytes(Path.Combine(dir,f+".bin"), bytes);
            }
        }
    }
}
'@
$docs = [IO.Directory]::CreateDirectory("$src\Documents").FullName
if ($Suite -eq 'Small') {
    [SampleStorage]::MakeSmall($docs)
    $count = 50000
    $logical = 512L * $count
} else {
    $count = 1
    $logical = 5GB
    $stream = [IO.File]::Create("$docs\large.bin")
    try {
        [ProfileTransfer]::MarkSparse($stream)
        $stream.SetLength($logical)
        foreach ($offset in 0L,2147483650L,($logical-1)) {
            $stream.Position = $offset
            $stream.WriteByte(127)
        }
    } finally { $stream.Dispose() }
}
function Measure-CommandRun($name,$options,$label) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    Invoke-TestCommand $name ($options + @('-Yes','-Quiet'))
    $timer.Stop()
    Write-Host "MEASURE $Suite $label seconds=$([math]::Round($timer.Elapsed.TotalSeconds,2))"
}
[void][IO.Directory]::CreateDirectory('Q:\sample')
Measure-CommandRun backup @('-ProfilePath',$src,'-DestinationPath','Q:\sample') backup
$snapshot = Get-Snapshot 'Q:\sample'
Measure-CommandRun restore @('-ProfilePath',$src,'-BackupPath',$snapshot,'-Check') compare
$trial = [IO.Directory]::CreateDirectory("$work\trial").FullName
Measure-CommandRun restore @('-BackupPath',$snapshot,'-ProfilePath',$trial) restore
$actual = [IO.Directory]::GetFiles($trial,'*','AllDirectories')
Require ($actual.Count -eq $count) 'Restored file count'
$manifestBytes = [IO.FileInfo]::new("$snapshot\manifest.json").Length + 64
$payloadBytes = 0L
$allocated = 0L
foreach ($file in [IO.Directory]::EnumerateFiles("$snapshot\Files",'*','AllDirectories')) {
    $payloadBytes += [IO.FileInfo]::new($file).Length
    $allocated += [SampleStorage]::Allocated($file)
}
Require ($payloadBytes -eq $logical) 'Logical size'
if ($Suite -eq 'Sparse') {
    Require ($allocated -lt 1MB -and [SampleStorage]::Allocated($actual[0]) -lt 1MB) 'NTFS sparse ranges preserved'
    Require ((Get-FileHash "$docs\large.bin").Hash -eq (Get-FileHash $actual[0]).Hash) 'All five GiB match'
}
Write-Host "MEASURE $Suite count=$count logicalBytes=$logical allocatedPayloadBytes=$allocated manifestAndSealBytes=$manifestBytes"

# Repeat the previous branch writer on the same already-read input and disk.
# This includes its startup, flush, verification and manifest time, just like backup.
if ($Suite -eq 'Small') {
    foreach ($item in '0\0.bin','50\250.bin','99\499.bin') {
        Require ([IO.File]::GetLastWriteTimeUtc("$docs\$item") -eq [IO.File]::GetLastWriteTimeUtc("$trial\Documents\$item")) "Batch timestamp matches for $item"
    }
    $oldWriter = "$work\round4"
    git -C $repo archive --format=zip -o "$oldWriter.zip" b229fe2
    if ($LASTEXITCODE) { throw 'Cannot obtain the round 4 baseline' }
    [IO.Compression.ZipFile]::ExtractToDirectory("$oldWriter.zip",$oldWriter)
    [void][IO.Directory]::CreateDirectory('Q:\baseline')
    $timer = [Diagnostics.Stopwatch]::StartNew()
    & pwsh -NoProfile -NonInteractive -File "$oldWriter\backup.ps1" -ProfilePath $src -DestinationPath Q:\baseline -Quiet -Yes
    $timer.Stop()
    if ($LASTEXITCODE) { throw 'The baseline did not finish' }
    $baseline = Get-Snapshot 'Q:\baseline'
    $oldList = ([IO.File]::ReadAllText("$baseline\manifest.json") | ConvertFrom-Json).Entries
    $newList = ([IO.File]::ReadAllText("$snapshot\manifest.json") | ConvertFrom-Json).Entries
    $lookup = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach ($record in $oldList) { $lookup.Add($record.Path,$record.SHA256) }
    Require ($newList.Count -eq $lookup.Count) 'Same inventory count as round 4'
    foreach ($record in $newList) {
        if (!$lookup.ContainsKey($record.Path) -or $lookup[$record.Path] -ne $record.SHA256) { throw 'Baseline content mismatch' }
    }
    Write-Host "MEASURE Small baseline seconds=$([math]::Round($timer.Elapsed.TotalSeconds,2))"
}

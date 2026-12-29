# Pause a disposable copy at a precise boundary and kill it from the parent.
# Only the barrier is inserted. Recovery and retry always run the real scripts.
function Stop-AtBoundary($name,$command,$options,$file,$anchor,$condition='$true') {
    $mirror = [IO.Directory]::CreateDirectory("$work\barrier-$name").FullName
    foreach ($source in [IO.Directory]::GetFiles($repo)) {
        if ([IO.Path]::GetExtension($source) -in '.cs','.ps1') {
            [IO.File]::Copy($source,"$mirror\$([IO.Path]::GetFileName($source))")
        }
    }
    $script = "$mirror\$file"
    $lines = [IO.File]::ReadAllLines($script)
    $index = @(for ($n=0; $n -lt $lines.Count; $n++) {
        if ($lines[$n].Trim() -ceq $anchor) { $n }
    })
    if ($name -eq "gate") { $index = @($index[-1]) }
    if ($index.Count -ne 1) { throw "Expected one anchor for $name in $file" }
    $signal = "$mirror\ready"
    if ($file -eq 'FileTransfer.cs') {
        $lines[$index[0]] = 'if (!sparse) { output.Write(buffer, 0, n); output.Flush(); if(input.Position < input.Length) { File.WriteAllText(@"' + $signal + '","partial"); System.Threading.Thread.Sleep(-1); } }'
    } else {
        $lines[$index[0]] += "`nif ($condition) { [IO.File]::WriteAllText('$signal','ready'); [Threading.Thread]::Sleep(-1) }"
    }
    [IO.File]::WriteAllLines($script,$lines)
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    foreach ($arg in @('-NoProfile','-File',"$mirror\$command.ps1") + $options) { $start.ArgumentList.Add($arg) }
    $child = [Diagnostics.Process]::Start($start)
    try {
        if ($command -eq 'restore' -and $options -notcontains '-AddMissing') { $child.StandardInput.WriteLine('y') }
        $end = [datetime]::UtcNow.AddSeconds(55)
        while (![IO.File]::Exists($signal)) {
            if ($child.HasExited -or [datetime]::UtcNow -gt $end) { throw "Did not reach $name" }
            Start-Sleep -Milliseconds 40
        }
        $child.Kill()
        $child.WaitForExit()
        Require ($child.ExitCode -ne 0) "Killed child at $name"
    } finally {
        if (!$child.HasExited) { $child.Kill() }
        $child.Dispose()
    }
}
function Run-Real($command,$options) {
    function Read-Host { 'y' }
    $parameters = @{}
    for ($n=0; $n -lt $options.Length; $n++) {
        $key = $options[$n].TrimStart('-')
        if ($key -in 'ProfilePath','DestinationPath','BackupPath') { $parameters[$key] = $options[++$n] }
        else { $parameters[$key] = $true }
    }
    & "$repo\$command.ps1" @parameters
    if ($LASTEXITCODE -ne 0) { throw "Retry failed for $command" }
}
function Assert-Bytes($folder,$expected,$label) {
    $all = [IO.Directory]::GetFiles($folder,'*','AllDirectories')
    if ($all.Count -ne $expected.Count) { throw "Unexpected file count in $label" }
    foreach ($relative in $expected.Keys) {
        $actual = [IO.File]::ReadAllBytes("$folder\$relative")
        if (![Linq.Enumerable]::SequenceEqual[byte]($actual,$expected[$relative])) { throw "Mismatch in $label at $relative" }
    }
    Write-Host "Passed - byte comparison for $label"
}
function Prove-Snapshot($folder,$expected,$label) {
    $trial = [IO.Directory]::CreateDirectory("$work\$label").FullName
    Run-Real restore @('-BackupPath',$folder,'-ProfilePath',$trial,'-Yes')
    Assert-Bytes $trial $expected $label
}
function Write-Sample($root,$map) {
    foreach ($relative in $map.Keys) {
        $path = "$root\$relative"
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::WriteAllBytes($path,$map[$relative])
    }
}

$transfer = @(
    @('partial','FileTransfer.cs','if (!sparse) output.Write(buffer, 0, n);'),
    @('flushed','common.ps1','$output.Flush($true)'),
    @('staged','common.ps1','[IO.File]::SetLastWriteTimeUtc($temp,[IO.File]::GetLastWriteTimeUtc($source))')
)
$cases = switch ($Suite) {
    'BackupKill' {
        $transfer
        @(
            @('selection','backup.ps1','$destination = Get-Root $DestinationPath'),
            @('created','backup.ps1','[void][IO.Directory]::CreateDirectory($payload)'),
            @('copied','backup.ps1','Report Copied $relative'),
            @('enumerated','backup.ps1','if (!$counts.Failed -and !$fileCount) { throw ''No selected files found'' }'),
            @('manifest','backup.ps1','[IO.File]::WriteAllText($manifest,$json)'),
            @('sealed','backup.ps1','[IO.File]::WriteAllText("$manifest.sha256",(Get-Digest $manifest))'),
            @('compressed','backup.ps1','[IO.Compression.ZipFile]::CreateFromDirectory($backup,$partial)'),
            @('published','backup.ps1','[IO.File]::Move($partial,"$backup.zip")')
        )
    }
    'RestoreKill' {
        $transfer
        @(
            @('preflight','restore.ps1','$entries = @(Read-Inventory)'),
            @('directory','restore.ps1','else { [void][IO.Directory]::CreateDirectory($dest) }'),
            @('conflict','restore.ps1','Write-Host "Conflict - $kind file $dest"'),
            @('replaced','common.ps1','[IO.File]::Replace($temp,$dest,$saved)'),
            @('installed','common.ps1','[IO.File]::Move($temp,$dest)'),
            @('verified','restore.ps1','Report Copied $relative')
        )
    }
    'UpdateKill' {
        $transfer
        @(
            @('compared','profile.ps1','$eligible = @($misses | Where-Object { $null -ne $_.Candidate })'),
            @('gate','recovery.ps1','$gate = Open-UpdateGate'),
            @('collected','recovery.ps1','$manifest.Entries = @($list.Values)'),
            @('metadata','recovery.ps1','[IO.File]::WriteAllText($newManifest,$json)'),
            @('plan','recovery.ps1','[IO.File]::WriteAllText($ready,$encoded)'),
            @('armed','recovery.ps1','[IO.File]::Move($ready,$marker)'),
            @('parents','recovery.ps1','[void][IO.Directory]::CreateDirectory((Resolve-Entry $payload $folder))'),
            @('changed','recovery.ps1','if ((Get-Digest $paths.Destination) -ne $item.NewHash) { throw "Failed to verify $($item.Name)" }','!$item.Metadata -and $item.OldHash'),
            @('added','recovery.ps1','[IO.File]::Move($paths.Temp,$paths.Destination)'),
            @('manifest','recovery.ps1','if ((Get-Digest $paths.Destination) -ne $item.NewHash) { throw "Failed to verify $($item.Name)" }','$item.Name -eq "manifest.json"'),
            @('checksum','recovery.ps1','if ((Get-Digest $paths.Destination) -ne $item.NewHash) { throw "Failed to verify $($item.Name)" }','$item.Name -eq "manifest.json.sha256"'),
            @('committed','recovery.ps1','Write-Host "Added or updated $($eligible.Count) files. Previous versions in $batch. Existing ZIPs are unchanged."')
        )
    }
}
$old = [byte[]]::new(2MB+17)
$new = [byte[]]::new(2MB+17)
[Random]::new(12).NextBytes($old)
[Random]::new(35).NextBytes($new)
$prior = @{'Documents\a.bin'=$old; 'Pictures\b.bin'=[byte[]](2,4,8)}
$next = @{'Documents\a.bin'=$new; 'Pictures\b.bin'=[byte[]](2,4,8); 'Documents\extra\new.bin'=[byte[]](1,2,3)}
foreach ($case in $cases) {
    $name = $case[0]
    $root = [IO.Directory]::CreateDirectory("Q:\$name").FullName
    $sourceRoot = "$work\source-$name"
    Write-Sample $sourceRoot $prior
    $save = @('-ProfilePath',$sourceRoot,'-DestinationPath',$root,'-Yes')
    Run-Real backup $save
    $base = Get-Snapshot $root
    $opts = @('-Yes','-BackupPath',$base)
    $command = 'restore'
    $expected = $prior
    if ($Suite -eq 'RestoreKill') {
        $target = "$work\target-$name"
        Write-Sample $target @{'Documents\a.bin'=$new}
        $opts += @('-ProfilePath',$target)
    } else {
        Write-Sample $sourceRoot $next
        if ($Suite -eq 'BackupKill') { $command = 'backup'; $opts = $save + '-Compress' }
        else { $opts += @('-AddMissing','-ProfilePath',$sourceRoot) }
    }
    $condition = if ($case.Count -gt 3) { $case[3] } else { '$true' }
    Stop-AtBoundary $name $command $opts $case[1] $case[2] $condition
    if ($name -eq 'committed') {
        $expected = $next
        $previous = [IO.Directory]::GetDirectories($base,'Previous-*')[0]
        Require ([Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes("$previous\old\Documents\a.bin"),$old)) 'Original bytes retained after commit'
    }
    if ($Suite -eq 'UpdateKill' -and $name -eq 'checksum') {
        $probe = [IO.Directory]::CreateDirectory("$work\probe").FullName
        Stop-AtBoundary undo restore @('-BackupPath',$base,'-ProfilePath',$probe,'-Yes') recovery.ps1 '[IO.File]::Replace($paths.Saved,$paths.Destination,$paths.Temp)'
    }
    # The recovery proof must not repair the input for the subsequent retry.
    $proof = $base
    if ($Suite -eq 'UpdateKill') {
        $proof = "$root\interrupted-copy"
        Copy-Item -LiteralPath $base -Destination $proof -Recurse -ErrorAction Stop
    }
    Prove-Snapshot $proof $expected "last-good-$name"
    $before = [IO.Directory]::GetDirectories($root)
    Run-Real $command $opts
    if ($Suite -eq 'RestoreKill') {
        $saved = [IO.Directory]::GetFiles("$target\Documents",'a.bin.previous-*')
        Require ($saved.Count -eq 1 -and [Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes($saved[0]),$new)) 'Preserved prior destination'
        [IO.File]::Move($saved[0],"$work\saved-$name")
        Assert-Bytes $target $prior "retry-$name"
    } else {
        if ($Suite -eq 'BackupKill') {
            $base = @([IO.Directory]::GetDirectories($root) | Where-Object { $_ -notin $before })[0]
            Require ([IO.File]::Exists("$base.zip")) 'Compression completed on retry'
        }
        Prove-Snapshot $base $next "retry-$name"
    }
}

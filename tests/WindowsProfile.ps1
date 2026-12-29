# Called by Windows.ps1 while its disposable volume is mounted at R:.
function Test-ProfileCoverage {
    $sample = "$work\comparison"
    $docs = "$sample\Documents"
    [void][IO.Directory]::CreateDirectory($docs)
    [void][IO.Directory]::CreateDirectory('R:\coverage')
    foreach ($n in 1..160) { [IO.File]::WriteAllText("$docs\$n.txt","invented-$n") }

    # Directory.GetFileSystemEntries has returned by the time the first copy is logged.
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    foreach ($arg in '-NoProfile','-NonInteractive','-File',"$repo\backup.ps1",'-Yes','-ProfilePath',$sample,'-DestinationPath','R:\coverage') {
        $start.ArgumentList.Add($arg)
    }
    $child = [Diagnostics.Process]::Start($start)
    try {
        while ($null -ne ($line = $child.StandardOutput.ReadLine())) {
            if ($line -match 'Copied - Documents/') { break }
        }
        [IO.File]::WriteAllText("$docs\late.txt",'created during backup')
        Require ($null -ne $line -and !$child.HasExited) 'Created a file during a running backup'
        $log = $child.StandardOutput.ReadToEnd()
        $child.WaitForExit()
        Require ($child.ExitCode -eq 0) "Source backup succeeded (exit $($child.ExitCode))"
    } finally {
        if (!$child.HasExited) { $child.Kill() }
        $child.Dispose()
    }
    $copy = Get-Snapshot 'R:\coverage'
    $options = @('-Check','-ProfilePath',$sample,'-BackupPath',$copy,'-Yes')
    Require (![IO.File]::Exists("$copy\Files\Documents\late.txt")) 'Fixture genuinely missed the late file'
    $unchanged = "$copy\Files\Documents\1.txt"
    [IO.File]::SetLastWriteTimeUtc($unchanged,[datetime]'2000-01-01')
    $stamp = [IO.File]::GetLastWriteTimeUtc($unchanged)
    $check = "$work\before.txt"
    Invoke-TestCommand restore ($options + @('-ReportPath',$check)) 1
    $text = [IO.File]::ReadAllText($check)
    Require ($text -match 'Newer since the backup \(1\)' -and $text -match 'late.txt' -and
        $text -match '(?m)^NOT SAFE TO WIPE[^\r\n]*\z') 'Profile comparison catches the late file and ends unsafe'
    [IO.File]::WriteAllText("$docs\2.txt",'invented-X')
    [IO.File]::SetLastWriteTimeUtc("$docs\2.txt",[datetime]'2000-01-01')
    Invoke-TestCommand restore ($options + @('-AddMissing','-ReportPath',"$work\after.txt"))
    Require ([IO.File]::ReadAllText("$work\after.txt") -match '(?m)^SAFE TO WIPE[^\r\n]*\z') 'Top-up passes fresh profile comparison'
    Require ([IO.File]::GetLastWriteTimeUtc($unchanged) -eq $stamp) 'Unchanged backup file was not recopied'
    $previous = [IO.Directory]::GetDirectories($copy,'Previous-*')[0]
    Require ([IO.File]::ReadAllText("$previous\old\Documents\2.txt") -eq 'invented-2') 'Previous bytes retained for a backdated same-size edit'
    $trial = "$work\trial-top-up"
    [void][IO.Directory]::CreateDirectory($trial)
    $log = & pwsh -NoProfile -NonInteractive -File "$repo\restore.ps1" -BackupPath $copy -ProfilePath $trial -Yes
    Require ($LASTEXITCODE -eq 0 -and [IO.File]::ReadAllText("$trial\Documents\late.txt") -eq 'created during backup' -and
        [IO.File]::ReadAllText("$trial\Documents\2.txt") -eq 'invented-X') 'Updated backup restores both missing and changed bytes'

    # Permit inventory reads but deny the final manifest swap after payload publication.
    [IO.File]::WriteAllText("$docs\2.txt",'another edit')
    [IO.File]::WriteAllText("$docs\pending.txt",'pending')
    $manifestLock = [IO.File]::Open("$copy\manifest.json",'Open','Read','Read')
    try {
        Invoke-TestCommand restore ($options + @('-AddMissing','-ReportPath',"$work\rollback.txt")) 1
        Require ([IO.File]::ReadAllText("$work\rollback.txt") -match 'Replace.*manifest.json') 'Manifest swap was blocked after staging'
    } finally { $manifestLock.Dispose() }
    Require ([IO.File]::ReadAllText("$copy\Files\Documents\2.txt") -eq 'invented-X' -and
        ![IO.File]::Exists("$copy\Files\Documents\pending.txt")) 'Rollback restored old bytes and removed the new file'
    Invoke-TestCommand restore @('-Check','-BackupPath',$copy)
    [IO.File]::WriteAllText("$docs\2.txt",'invented-X')
    [IO.File]::Delete("$docs\pending.txt")

    [IO.File]::WriteAllText("$sample\outside.txt",'intentionally omitted')
    [IO.File]::WriteAllText("$docs\.env",'fixture')
    [IO.File]::WriteAllText("$docs\offline.txt",'offline flag fixture')
    [IO.File]::SetAttributes("$docs\offline.txt",'Offline')
    $lock = [IO.File]::Open("$docs\1.txt",'Open','ReadWrite','None')
    try {
        Invoke-TestCommand restore ($options + @('-AddMissing','-ReportPath',"$work\blocked.txt")) 1
        $text = [IO.File]::ReadAllText("$work\blocked.txt")
        foreach ($reason in 'Skipped on purpose','Sensitive','Cloud-only','Unreadable') {
            Require ($text.Contains("$reason (1)")) "Miss counted under $reason"
        }
        Require (![IO.File]::Exists("$copy\Files\Documents\.env") -and ![IO.File]::Exists("$copy\Files\outside.txt")) 'Top-up respects exclusions'
    } finally { $lock.Dispose() }
    foreach ($n in 1..12) {
        $path = "$docs\rank-$n.bin"
        [IO.File]::WriteAllBytes($path,[byte[]]::new(2000+$n))
        [IO.File]::SetLastWriteTimeUtc($path,[datetime]::UtcNow.AddDays(15-$n))
    }
    Invoke-TestCommand restore ($options + @('-ReportPath',"$work\rank.txt")) 1
    $lines = [IO.File]::ReadAllLines("$work\rank.txt")
    $big = [Array]::IndexOf($lines,'Ten biggest misses (known sizes)')
    $recent = [Array]::IndexOf($lines,'Ten most recent misses (last written, UTC)')
    Require ($big -gt 0 -and $recent -eq $big+11 -and $lines[$recent+11] -match '^Skipped on purpose') 'Exactly ten entries in each ranking before the groups'
    foreach ($n in 1..10) {
        if (!$lines[$big+$n].Contains("rank-$(13-$n).bin") -or !$lines[$recent+$n].Contains("rank-$n.bin")) { throw 'Wrong ranking order' }
    }
    Require ($lines -match 'Missing or different files: 15\.') 'Rankings sorted independently, misses counted once'

    # Simulate an exhausted top-up with a single file larger than the entire test disk.
    $large = [IO.File]::Create("$docs\oversize.bin")
    try { $large.SetLength(135MB) } finally { $large.Dispose() }
    $before = (Get-FileHash -LiteralPath "$copy\manifest.json").Hash
    Invoke-TestCommand restore ($options + @('-AddMissing','-ReportPath',"$work\full-add.txt")) 1
    $failure = [IO.File]::ReadAllText("$work\full-add.txt")
    Require ($failure -match 'not enough space' -and $failure -match 'NOT SAFE TO WIPE') 'Failed top-up never gives wipe clearance'
    Require ((Get-FileHash -LiteralPath "$copy\manifest.json").Hash -eq $before) 'Failed staging preserved the manifest'
    Invoke-TestCommand restore @('-Check','-BackupPath',$copy)
}

function Test-BatchFailure {
    $sample = "$work\batch\Documents"
    [void][IO.Directory]::CreateDirectory($sample)
    [void][IO.Directory]::CreateDirectory('R:\batch')
    foreach ($n in 1..96) { [IO.File]::WriteAllText("$sample\$n.bin","fixture-$n") }
    [IO.File]::WriteAllText("$sample\21.bin:extra",'separate data')
    $handle = [IO.File]::Open("$sample\44.bin",'Open','ReadWrite','None')
    try {
        $log = & "$repo\backup.ps1" -ProfilePath "$work\batch" -DestinationPath R:\batch -Yes -Quiet 6>&1 3>&1
        Require ($LASTEXITCODE -eq 1 -and "$log" -match '21.bin.*streams' -and "$log" -match 'Failed - Documents/44.bin') 'Batch reports both a named stream and a locked file'
    } finally { $handle.Dispose() }
    $failed = Get-Snapshot 'R:\batch'
    Require (![IO.File]::Exists("$failed\manifest.json.sha256")) 'Partial batch cannot be restored as complete'
}

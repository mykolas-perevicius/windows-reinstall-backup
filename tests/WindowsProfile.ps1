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
}

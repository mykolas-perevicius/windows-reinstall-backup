# Synthetic data only. Where timing matters, add one deterministic mutation in
# a disposable copy of the scripts, leaving the actual verdict code untouched.
$ErrorActionPreference = 'Stop'
if ($IsWindows -and ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
    [IO.DriveInfo]::new('Q').VolumeLabel -ne 'SampleOnly')) { throw 'Run using the disposable Windows test volume' }
if (!$IsWindows) {
    $repo = Split-Path $PSScriptRoot
    $work = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N'))
}
$testDisk = if ($IsWindows) { 'Q:\' } else { "$work/disk" }
$failedTests = [Collections.Generic.List[string]]::new()

function Test-Refusal($label, $setup={}, $expectSafe=$false) {
    $caseDir = "$work/$label"
    $codeDir = "$caseDir/code"
    $sample = "$caseDir/profile"
    $outputDir = "$testDisk/$label"
    foreach ($dir in $codeDir,"$sample/Documents/Empty",$outputDir) { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($file in [IO.Directory]::GetFiles($repo)) {
        if ([IO.Path]::GetExtension($file) -in '.ps1','.cs') { [IO.File]::Copy($file,"$codeDir/$([IO.Path]::GetFileName($file))") }
    }
    [IO.File]::WriteAllText("$sample/Documents/a.txt",'first')
    [IO.File]::WriteAllText("$sample/Documents/b.txt",'other')
    $log = & "$repo/backup.ps1" -ProfilePath $sample -DestinationPath $outputDir -Yes -Compress 6>&1 3>&1
    if ($LASTEXITCODE) { throw "Fixture creation failed: $log" }
    $copy = [IO.Directory]::GetDirectories($outputDir)[0]
    $report = "$caseDir/report.txt"
    $injection = ''
    $timing = 'report'
    $trigger = "$caseDir/triggered"
    . $setup
    if ($label -like '*folder*') { Start-Sleep -Seconds 2 }
    if ($injection) {
        $file = "$codeDir/inventory.ps1"
        $code = [IO.File]::ReadAllText($file)
        $anchor = if ($timing -eq 'read') { 'if (!$entry.Directory) { $inspection.Files++ }' } else { 'function Write-CheckReport {' }
        if (!$code.Contains($anchor)) { throw "Missing mutation anchor for $label" }
        $hook = $injection + "; [IO.File]::WriteAllText('$trigger','done')"
        if ($timing -eq 'read') {
            $hook = 'if ($entry.Path -ceq "Documents/a.txt" -and (Get-PSCallStack).Command -contains "Invoke-ProfileCheck") { ' + $hook + ' }'
        }
        [IO.File]::WriteAllText($file,$code.Replace($anchor,$anchor+"`n"+$hook+"`n"))
    }
    $result = @(& "$codeDir/restore.ps1" -Check -BackupPath $copy -ProfilePath $sample -ReportPath $report 6>&1 3>&1)
    $status = $LASTEXITCODE
    $message = "$($result[-1])"
    $safe = $message -match '^SAFE TO WIPE'
    $ok = if ($expectSafe) { $safe -and !$status } else { $message -match '^NOT SAFE TO WIPE' -and $status -eq 1 }
    if ($injection -and ![IO.File]::Exists($trigger)) { $ok = $false; $message = "Mutation did not run. $result" }
    if ([IO.File]::Exists($report) -and ![IO.File]::ReadAllText($report).TrimEnd().EndsWith($message)) { $ok = $false }
    if ($label -like '*folder*') {
        $result | Write-Host
        # An unrelated watcher notification must not mask a missed type check.
        $ok = $ok -and "$result" -match 'type mismatch|folder in backup|file in backup'
    }
    Write-Host "TEST $label passed=$ok exit=$status $message"
    if (!$ok) { $result | Write-Host; $failedTests.Add($label) }
}

function Test-UnownedPartial {
    $folder = "$work/prefix"
    $target = "$folder/new"
    [void][IO.Directory]::CreateDirectory("$target/Documents")
    [void][IO.Directory]::CreateDirectory("$folder/source/Documents")
    [void][IO.Directory]::CreateDirectory("$testDisk/prefix")
    [IO.File]::WriteAllText("$folder/source/Documents/example",'invented document')
    $snapshot = & "$repo/backup.ps1" -ProfilePath "$folder/source" -DestinationPath "$testDisk/prefix" -PassThru -Yes
    if ($LASTEXITCODE) { throw 'Could not prepare partial test' }
    . "$repo/common.ps1"
    $file = [IO.Path]::GetFullPath("$target/Documents/example")
    $digest = Get-Digest "$folder/source/Documents/example"
    $key = Get-ProfileId "$file|$digest"
    $other = "$target/Documents/.reinstall-$key.partial"
    [IO.File]::WriteAllText($other,'invented')
    $log = & "$repo/restore.ps1" -BackupPath $snapshot.Path -ProfilePath $target -Yes 6>&1
    $restoreExit = $LASTEXITCODE
    $ok = [IO.File]::Exists($other) -and [IO.File]::ReadAllText($other) -ceq 'invented' -and "$log" -match 'unowned|unrecognized|preserv'
    Write-Host "TEST unowned-partial passed=$ok present=$([IO.File]::Exists($other)) restoreExit=$restoreExit"
    if (!$ok) { $failedTests.Add('unowned-partial') }
}

if (!$IsWindows) {
    Test-Refusal linux
} else {
    Test-Refusal unchanged {} $true
    Test-Refusal unchanged-again {} $true
    Test-Refusal late-backup-edit {
        $timing = 'read'
        $injection = '$stamp = [IO.File]::GetLastWriteTimeUtc($source); [IO.File]::WriteAllText($source,"wrong"); [IO.File]::SetLastWriteTimeUtc($source,$stamp)'
    }
    Test-Refusal file-to-folder {
        [IO.File]::Delete("$sample/Documents/a.txt")
        [void][IO.Directory]::CreateDirectory("$sample/Documents/a.txt")
    }
    Test-Refusal file-to-folder-move {
        [IO.File]::Move("$sample/Documents/b.txt","$caseDir/old")
        [void][IO.Directory]::CreateDirectory("$sample/Documents/b.txt")
    }
    Test-Refusal folder-to-file {
        [IO.Directory]::Delete("$sample/Documents/Empty")
        [IO.File]::WriteAllText("$sample/Documents/Empty",'file')
    }
    Test-UnownedPartial
    Test-Refusal no-windows-disk-check {
        $file = "$codeDir/profile.ps1"
        [IO.File]::WriteAllText($file,[IO.File]::ReadAllText($file).Replace('$IsWindows','$false'))
    }
    # Ten independent additional challenges.
    Test-Refusal late-source-edit { $injection = '[IO.File]::WriteAllText(($original+"Documents/b.txt"),"wrong")' }
    Test-Refusal changed-seal {
        $timing = 'read'
        $injection = '[IO.File]::WriteAllText(($backup+"manifest.json.sha256"),"broken")'
    }
    Test-Refusal moved-backup { $injection = '[IO.Directory]::Move($checkedPath,($checkedPath+"-moved"))' }
    Test-Refusal truncated-zip {
        $copy += '.zip'
        $injection = '[IO.File]::WriteAllText($checkedPath,"broken")'
    }
    Test-Refusal renamed-case {
        [IO.Directory]::Move("$sample/Documents/Empty","$sample/Documents/transit")
        [IO.Directory]::Move("$sample/Documents/transit","$sample/Documents/EMPTY")
    }
    Test-Refusal root-stream { [IO.File]::WriteAllText("${sample}:extra",'sample') }
    Test-Refusal extra-payload { $injection = '[IO.File]::WriteAllText(($payload+"\\unlisted"),"added")' }
    Test-Refusal same-disk {
        Copy-Item -LiteralPath $copy -Destination "$caseDir/local" -Recurse
        $copy = "$caseDir/local"
    }
    Test-Refusal ambiguous-disk {
        function Get-Partition { param($DriveLetter,$ErrorAction)
            if ($DriveLetter -eq 'Q') { [pscustomobject]@{DiskNumber=42} }
            else { [pscustomobject]@{DiskNumber=1}; [pscustomobject]@{DiskNumber=2} }
        }
    }
    Test-Refusal report-in-source { $report = "$sample/report.txt" }
}
if ($failedTests.Count) { throw "Failed safety assertions: $failedTests" }
exit 0

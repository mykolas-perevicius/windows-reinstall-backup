# One isolated, test-only reversion per job. Never edit the checkout.
param(
    [Parameter(Mandatory)][ValidateSet('late-backup-edit','file-to-folder','same-disk','unowned-partial')][string]$Case,
    [switch]$Revert
)
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Requires a disposable GitHub-hosted Windows runner'
}
$folder = Join-Path $env:RUNNER_TEMP ([guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory("$folder/tests")
$root = Split-Path $PSScriptRoot
foreach ($file in [IO.Directory]::GetFiles($root)) {
    if ([IO.Path]::GetExtension($file) -in '.ps1','.cs') {
        [IO.File]::Copy($file,"$folder/$([IO.Path]::GetFileName($file))")
    }
}
foreach ($file in 'Windows.ps1','Clearance.ps1') {
    [IO.File]::Copy("$PSScriptRoot/$file","$folder/tests/$file")
}
if ($Revert) {
    $file = 'profile.ps1'
    $replacement = ''
    switch ($Case) {
        'late-backup-edit' { $line = 'if (!$backupGuard.Reliable) { throw "Backup monitoring detected a change or error. $($backupGuard.Reason)" }' }
        'file-to-folder' { $line = "if (`$prior -and `$prior.Directory -ne `$directory) { throw 'Entry type mismatch between file and folder' }" }
        'same-disk' { $line = "if (`$numbers[0] -eq `$numbers[1]) { throw 'Both paths use the same disk' }" }
        'unowned-partial' {
            $file = 'FileTransfer.cs'
            # Revert to the old prefix-only rule. Leave the actual byte check intact.
            $line = 'if (!owned || ProfileStreamCheck.HasNamedStreams(path)) return false;'
            $replacement = 'if (ProfileStreamCheck.HasNamedStreams(path)) return false;'
        }
    }
    $code = [IO.File]::ReadAllText("$folder/$file")
    if ($code.Split([string[]]@($line),[StringSplitOptions]::None).Length -ne 2) {
        throw 'Expected exactly one matching guard'
    }
    [IO.File]::WriteAllText("$folder/$file",$code.Replace($line,$replacement))
    Write-Host "Isolated reversion in $file - $line"
}
$env:TEMP = $env:TMP = $folder
$log = @(& pwsh -NoProfile -NonInteractive -File "$folder/tests/Windows.ps1" -Suite Clearance 2>&1)
$status = $LASTEXITCODE
$log | Write-Host
if (!$Revert) {
    if ($status -ne 0 -or !($log -match "^TEST $Case passed=True")) { throw 'Intact control failed' }
    exit 0
}
$expected = if ($Case -eq 'unowned-partial') { '^TEST unowned-partial passed=False present=False restoreExit=0' }
            else { "^TEST $Case passed=False exit=0 SAFE TO WIPE" }
if ($status -eq 0 -or !($log -match $expected) -or !($log -match '^TEST unchanged passed=True exit=0')) {
    throw 'The expected specific unsafe outcome was not observed'
}
"witnessed=true" >> $env:GITHUB_OUTPUT
Write-Host "Expected red test reproduced for $Case"
exit 1

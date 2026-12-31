Describe 'Read-only loss report' {
    BeforeAll {
        $repo = Split-Path $PSScriptRoot
        $pc = "$TestDrive/PC"
        $profilePath = "$pc/Users/Demo"
        $docs = "$profilePath/Documents"
        [void][IO.Directory]::CreateDirectory($docs)
        [void][IO.Directory]::CreateDirectory("$TestDrive/backup")
        [IO.File]::WriteAllText("$docs/covered.txt",'test')
        $info = & "$repo/backup.ps1" -ProfilePath $profilePath -DestinationPath "$TestDrive/backup" -Quiet -Yes -Compress -PassThru
        $snapshot = $info.Path
        $options = @{ ProfilePath=$profilePath; ScanRoot=@($pc,$profilePath); BackupPath=$snapshot }
    }
    It 'escapes active markup, suppresses sensitive names and does not double count overlapping roots' {
        [IO.File]::WriteAllText("$docs/<svg onload=alert(1)>.sav",'CONTENT-CANARY')
        [IO.File]::WriteAllText("$docs/recovery-key-1234.txt",'CONTENT-CANARY')
        [IO.File]::WriteAllText("$docs/safe to wipe.txt",'CONTENT-CANARY')
        $report = "$TestDrive/escaped.html"
        & "$repo/what-would-i-lose.ps1" @options -ReportPath $report
        $page = [IO.File]::ReadAllText($report)
        $page | Should -Match '3 scanned files'
        $page | Should -Match '&lt;svg onload=alert\(1\)&gt;'
        $page | Should -Not -Match '(?i)CONTENT-CANARY|recovery-key-1234|<svg|<script|safe to wipe|covered.txt|https?://'
    }
    It 'rejects an output symlink and leaves the destination untouched' {
        $victim = "$TestDrive/existing"
        [IO.File]::WriteAllText($victim,'keep')
        $link = "$TestDrive/output.html"
        [void][IO.File]::CreateSymbolicLink($link,$victim)
        { & "$repo/what-would-i-lose.ps1" @options -ReportPath $link } | Should -Throw
        [IO.File]::ReadAllText($victim) | Should -BeExactly keep
    }
    It 'cannot widen an explicitly empty scan or write into a missing directory' {
        { & "$repo/what-would-i-lose.ps1" -ProfilePath $profilePath -ScanRoot @() -BackupPath $snapshot -ReportPath "$TestDrive/bad.html" } | Should -Throw
        { & "$repo/what-would-i-lose.ps1" @options -ReportPath "$TestDrive/missing/bad.html" } | Should -Throw
        [IO.Directory]::Exists("$TestDrive/missing") | Should -BeFalse
    }
    It 'does not hide a missing payload or trust an invalid inventory' {
        [IO.File]::Delete("$snapshot/Files/Documents/covered.txt")
        & "$repo/what-would-i-lose.ps1" @options -ReportPath "$TestDrive/gone.html"
        [IO.File]::ReadAllText("$TestDrive/gone.html") | Should -Match 'covered.txt'
        [IO.File]::WriteAllText("$snapshot/manifest.json.sha256",'bad')
        & "$repo/what-would-i-lose.ps1" @options -ReportPath "$TestDrive/tampered.html"
        [IO.File]::ReadAllText("$TestDrive/tampered.html") | Should -Match 'unconfirmed'
        [IO.File]::ReadAllText("$snapshot/manifest.json.sha256") | Should -BeExactly bad
    }
}
Describe 'Registration metadata' {
    It 'reads display fields only and escapes them for the page' {
        . "$PSScriptRoot/RegistrationFixture.ps1"
        Test-RegistrationFixture
    }
}

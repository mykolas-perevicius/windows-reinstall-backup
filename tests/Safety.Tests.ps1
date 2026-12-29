BeforeAll {
    $repo = Split-Path $PSScriptRoot
    function Run-Script($command, $options, $answer='n') {
        $text = $answer | & pwsh -NoProfile -File "$repo/$command.ps1" @options 2>&1 | Out-String
        [pscustomobject]@{ Code=$LASTEXITCODE; Text=$text }
    }
    function Backup($flags=@()) {
        Run-Script backup (@('-ProfilePath',$src,'-DestinationPath',$out,'-Yes') + $flags)
    }
    function Restore($flags=@(), $answer='n') {
        Run-Script restore (@('-BackupPath',$snapshot,'-ProfilePath',$target,'-Yes') + $flags) $answer
    }
    function Snapshot {
        $result = Backup
        $result.Code | Should -Be 0 -Because $result.Text
        [IO.Directory]::GetDirectories($out)[0]
    }
}
Describe 'Profile copy' {
    It 'reports every missing or damaged file, and distinguishes skipped items' {
        [IO.File]::WriteAllText("$src/Documents/another",'second')
        [IO.File]::WriteAllText("$src/Documents/.env",'sample')
        $snapshot = Snapshot
        $report = "$base/report.txt"
        $options = @('-Check','-BackupPath',$snapshot,'-ReportPath',$report)
        (Run-Script restore ($options + '-WhatIf')).Code | Should -Be 0
        [IO.File]::Exists($report) | Should -BeFalse
        (Run-Script restore $options).Code | Should -Be 0
        $text = [IO.File]::ReadAllText($report)
        $text | Should -Match 'COMPLETE for the recorded'
        $text | Should -Match 'potentially sensitive'
        [IO.File]::Delete("$snapshot/Files/$file")
        [IO.File]::WriteAllText("$snapshot/Files/Documents/another",'xxxxxx')
        (Run-Script restore $options).Code | Should -Be 1
        [IO.File]::ReadAllText($report) | Should -BeExactly $text
        $result = Run-Script restore @('-Check','-BackupPath',$snapshot)
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'INCOMPLETE'
        $result.Text | Should -Match 'Missing.*\[x\]'
        $result.Text | Should -Match 'another.*checksum mismatch'
    }
    It 'refuses to place a report in the payload' {
        $snapshot = Snapshot
        $report = "$snapshot/Files/report.txt"
        (Run-Script restore @('-Check','-BackupPath',$snapshot,'-ReportPath',$report)).Code | Should -Be 1
        [IO.File]::Exists($report) | Should -BeFalse
    }
    It 'checks a ZIP without extracting and refuses a truncated copy' {
        (Backup @('-Compress')).Code | Should -Be 0
        $zip = [IO.Directory]::GetFiles($out,'*.zip')[0]
        $options = @('-Check','-BackupPath',$zip)
        (Run-Script restore $options).Code | Should -Be 0
        $writer = [IO.File]::OpenWrite($zip)
        try { $writer.SetLength(12) } finally { $writer.Dispose() }
        $result = Run-Script restore $options
        $result.Code | Should -Be 1
        $result.Text | Should -Match 'INCOMPLETE'
        [IO.Directory]::GetDirectories($out).Count | Should -Be 1
    }
    It 'refuses a legacy backup with only a log' {
        $snapshot = $out
        [IO.File]::WriteAllText("$out/BackupLog.txt",'demo')
        $r = Restore
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'legacy'
    }
    It 'keeps the selected settings separate from user files' {
        [void][IO.Directory]::CreateDirectory("$src/.ssh")
        [IO.File]::WriteAllText("$src/.ssh/sample",'demo')
        $r = Backup @('-IncludeSensitive')
        $r.Code | Should -Be 0
        $snapshot = [IO.Directory]::GetDirectories($out)[0]
        $r = Restore @('-SelectiveRestore') '7'
        $r.Code | Should -Be 0 -Because $r.Text
        [IO.File]::Exists("$target/.ssh/sample") | Should -BeTrue
        [IO.File]::Exists("$target/$file") | Should -BeFalse
    }
    It 'fails on a destination type conflict and preserves its contents' {
        $snapshot = Snapshot
        [IO.File]::WriteAllText("$target/Documents",'keep')
        $r = Restore
        $r.Code | Should -Be 1
        [IO.File]::ReadAllText("$target/Documents") | Should -Be keep
    }
    BeforeEach {
        $base = "$TestDrive/$([guid]::NewGuid())"
        $src = "$base/src"
        $out = "$base/out"
        $target = "$base/new"
        foreach ($dir in "$src/Documents",$out,$target) { [void][IO.Directory]::CreateDirectory($dir) }
        $file = "Documents/[x] a's.txt"
        [IO.File]::WriteAllText("$src/$file",'first')
    }
    It 'previews both operations without creating files or archives' {
        $r = Backup @('-WhatIf','-Compress')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'Planned.*\[x\]'
        [IO.Directory]::GetFileSystemEntries($out).Count | Should -Be 0
        $snapshot = Snapshot
        $r = Restore @('-WhatIf')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'Planned.*restore'
        [IO.Directory]::GetFileSystemEntries($target).Count | Should -Be 0
    }
    It 'round trips long, hidden, empty and literal files plus selected profile settings' {
        $deep = 'Documents/' + ('longfolder/' * 28)
        $code = 'AppData/Roaming/Code/User'
        foreach ($dir in $deep,$code) { [void][IO.Directory]::CreateDirectory("$src/$dir") }
        [IO.File]::WriteAllText("$src/$deep.hidden",'')
        [IO.File]::WriteAllText("$src/$code/settings.json",'{}')
        $snapshot = Snapshot
        $m = Get-Content "$snapshot/manifest.json" -Raw | ConvertFrom-Json
        $e = $m.Entries | Where-Object Path -EQ $file
        $e.Size | Should -Be 5
        $e.SHA256 | Should -Be (Get-FileHash -LiteralPath "$src/$file").Hash
        $r = Restore
        $r.Code | Should -Be 0 -Because $r.Text
        [IO.File]::Exists("$target/$deep.hidden") | Should -BeTrue
        [IO.File]::ReadAllText("$target/$code/settings.json") | Should -Be '{}'
        [IO.File]::ReadAllText("$target/$file") | Should -Be first
        (Restore).Text | Should -Match identical
    }
    It 'keeps both snapshots and the original folder with compression' {
        $snapshot = Snapshot
        [IO.File]::WriteAllText("$src/$file",'second')
        $r = Backup @('-Compress')
        $r.Code | Should -Be 0 -Because $r.Text
        [IO.Directory]::GetDirectories($out).Count | Should -Be 2
        [IO.File]::ReadAllText("$snapshot/Files/$file") | Should -Be first
        $zip = [IO.Compression.ZipFile]::OpenRead([IO.Directory]::GetFiles($out,'*.zip')[0])
        try { $zip.Entries.FullName | Should -Contain "Files/$file" }
        finally { $zip.Dispose() }
    }
    It 'requires explicit consent even with Yes and preserves the replaced bytes' {
        [IO.File]::SetLastWriteTimeUtc("$src/$file",[datetime]'2000-01-01')
        $snapshot = Snapshot
        [void][IO.Directory]::CreateDirectory("$target/Documents")
        [IO.File]::WriteAllText("$target/$file",'recent')
        (Restore @('-WhatIf')).Text | Should -Match 'ask.*newer'
        (Restore).Text | Should -Match 'kept newer'
        [IO.File]::ReadAllText("$target/$file") | Should -Be recent
        $r = Restore @() y
        $r.Code | Should -Be 0 -Because $r.Text
        [IO.File]::ReadAllText("$target/$file") | Should -Be first
        [IO.File]::ReadAllText([IO.Directory]::GetFiles("$target/Documents",'*.previous-*')[0]) | Should -Be recent
    }
    It 'rejects <_> before writing anything' -ForEach @('tamper','missing','extra','manifest','escape','duplicate') {
        $damage = $_
        $snapshot = Snapshot
        $path = "$snapshot/Files/$file"
        $manifest = "$snapshot/manifest.json"
        switch ($damage) {
            tamper { [IO.File]::WriteAllText($path,'other') }
            missing { [IO.File]::Delete($path) }
            extra { [IO.File]::WriteAllText("$snapshot/Files/extra",'') }
            manifest { [IO.File]::AppendAllText($manifest,' ') }
            default {
                $m = Get-Content $manifest -Raw | ConvertFrom-Json
                if ($damage -eq 'escape') { $m.Entries[1].Path = 'Documents/../../escape' }
                else { $m.Entries += $m.Entries[1] }
                [IO.File]::WriteAllText($manifest,($m | ConvertTo-Json -Depth 5))
                [IO.File]::WriteAllText("$manifest.sha256",(Get-FileHash $manifest).Hash)
            }
        }
        $r = Restore
        $r.Code | Should -Be 1 -Because $r.Text
        $r.Text | Should -Match 'failed 1'
        [IO.Directory]::GetFileSystemEntries($target).Count | Should -Be 0
    }
    It 'reports excluded downloads and sensitive paths and respects SkipUserFiles' {
        foreach ($dir in '.ssh','Downloads','Documents/.aws') {
            [void][IO.Directory]::CreateDirectory("$src/$dir")
            [IO.File]::WriteAllText("$src/$dir/sample",'demo')
        }
        $r = Backup @('-ExcludeDownloads')
        $r.Code | Should -Be 0
        $r.Text | Should -Match 'potentially sensitive'
        $snapshot = [IO.Directory]::GetDirectories($out)[0]
        [IO.Directory]::GetFiles("$snapshot/Files",'*','AllDirectories').Count | Should -Be 1
        (Restore @('-SkipUserFiles')).Text | Should -Match 'excluded by selection'
        [IO.File]::Exists("$target/$file") | Should -BeFalse
    }
    It 'rejects overlap and invalid drive choices' {
        (Run-Script backup @('-ProfilePath',$src,'-DestinationPath',"$src/Documents",'-Yes')).Code | Should -Be 1
        (Run-Script backup @('-TargetDrive','C','-SourceDrive','C','-Username','../demo','-Yes')).Code | Should -Be 1
    }
    It 'refuses links on both sides' {
        $snapshot = Snapshot
        [void][IO.Directory]::CreateSymbolicLink("$target/Documents",$out)
        (Restore).Code | Should -Be 1
        [void][IO.Directory]::CreateSymbolicLink("$src/Documents/loop",$src)
        $r = Backup
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Link or cloud'
        [IO.Directory]::GetFiles($out,'manifest.json','AllDirectories').Count | Should -Be 1
    }
    It 'reports a locked file and leaves no completed manifest' {
        $lock = [IO.File]::Open("$src/$file",'Open','ReadWrite','None')
        try { $r = Backup } finally { $lock.Dispose() }
        $r.Code | Should -Be 1
        $r.Text | Should -Match 'Failed.*\[x\]'
        [IO.Directory]::GetFiles($out,'manifest.json','AllDirectories').Count | Should -Be 0
    }
}

Describe 'Failure boundaries' {
    BeforeAll { . "$PSScriptRoot/../common.ps1" }
    It 'discards the partial file and keeps the destination when a write runs out of space' {
        $dir = "$TestDrive/stage"
        [void][IO.Directory]::CreateDirectory($dir)
        $dest = "$dir/existing"
        [IO.File]::WriteAllText($dest,'keep')
        Mock Write-Stream {
            $output.WriteByte(42)
            throw [IO.IOException]::new('disk full')
        }
        { Copy-Verified 'sample' $dest @{} (Get-Digest $dest) } | Should -Throw '*disk full*'
        [IO.File]::ReadAllText($dest) | Should -Be keep
        [IO.Directory]::GetFiles($dir).Count | Should -Be 1
    }
    It 'refuses Windows offline, recall, reparse and EFS attributes' {
        foreach ($flag in 0x1000,0x40000,0x400000,0x400,0x4000) {
            { Assert-Local $flag sample } | Should -Throw
        }
    }
    It 'rejects Windows path aliases and streams' {
        foreach ($name in 'CON','nul.txt','x:y','..','a.','b ','a\b') {
            { Assert-Name $name } | Should -Throw
        }
    }
}

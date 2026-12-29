# Shared by restore and -Check. ZIP checks stream data without extracting it.
$issues = [Collections.Generic.List[string]]::new()
$inspection = @{ Files=0; Skipped=$null }
$archive = $null

function Find-Unlisted($directory, $prefix) {
    foreach ($item in [IO.Directory]::GetFileSystemEntries($directory)) {
        $relative = $prefix + [IO.Path]::GetFileName($item)
        $attr = Get-Attributes $item
        Assert-Local $attr $item
        if (!$known.Contains($relative)) { $issues.Add("Unlisted entry $relative") }
        if ($attr -band 16) { Find-Unlisted $item "$relative/" }
    }
}

function Read-Metadata($name) {
    if ($archive) {
        $member = $archive.GetEntry($name)
        if (!$member) { throw "Missing $name. Incomplete or older backup." }
        $stream = $member.Open()
        $buffer = [IO.MemoryStream]::new()
        try {
            $stream.CopyTo($buffer)
            return ,$buffer.ToArray()
        } finally { $stream.Dispose(); $buffer.Dispose() }
    }
    $path = Resolve-Entry $backup $name
    if (![IO.File]::Exists($path)) { throw "Missing $name. Incomplete or legacy backup. Recover manually into an empty folder." }
    return ,([IO.File]::ReadAllBytes($path))
}

function Get-StreamHash($stream) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') }
    finally { $sha.Dispose(); $stream.Dispose() }
}

function Read-ZipIndex {
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($member in $archive.Entries) {
        $name = $member.FullName
        if (!$names.Add($name.TrimEnd('/'))) { throw "Duplicate ZIP entry $name" }
        if ($name -cin 'manifest.json','manifest.json.sha256') { continue }
        if (!$name.StartsWith('Files/',[StringComparison]::Ordinal)) { throw "Unexpected ZIP entry $name" }
        $relative = $name.Substring(6).TrimEnd('/')
        if (!$relative) { continue }
        if ($name.EndsWith('/')) { [void]$zipDirs.Add($relative) }
        else { $zipFiles.Add($relative,$member) }
        while ($relative.Contains('/')) {
            $relative = $relative.Substring(0,$relative.LastIndexOf('/'))
            [void]$zipDirs.Add($relative)
        }
    }
}

function Assert-Entry($entry) {
    $relative = $entry.Path
    if ($archive) {
        foreach ($part in $relative.Split('/')) { Assert-Name $part }
        if ($entry.Directory) {
            if (!$zipDirs.Contains($relative)) { throw "Missing folder $relative" }
        } else {
            if (!$zipFiles.ContainsKey($relative)) { throw "Missing file $relative" }
            $member = $zipFiles[$relative]
            if ($member.Length -ne $entry.Size -or (Get-StreamHash $member.Open()) -ne $entry.SHA256) {
                throw "Damaged file $relative"
            }
        }
    } else {
        $source = Resolve-Entry $payload $relative
        $attr = Get-Attributes $source
        if ($null -eq $attr -or [bool]($attr -band 16) -ne $entry.Directory) { throw "Missing or wrong type at $relative" }
        if (!$entry.Directory) { Assert-Content $source $entry }
    }
    if (!$entry.Directory) { $inspection.Files++ }
}

function Read-Inventory {
    $inspection.Files = 0
    $inspection.Bad = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (!$archive -and $null -ne (Get-Attributes ($backup + 'Adding.lock'))) {
        throw 'Top-up in progress or interrupted. Keep the originals and previous versions.'
    }
    if ($archive) {
        $zipFiles = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        $zipDirs = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        Read-ZipIndex
    }
    $bytes = Read-Metadata 'manifest.json'
    $seal = [Text.Encoding]::UTF8.GetString((Read-Metadata 'manifest.json.sha256'))
    if ($seal -ne (Get-StreamHash ([IO.MemoryStream]::new($bytes)))) { throw 'Manifest checksum mismatch. The file list is damaged.' }
    $inspection.Seal = $seal
    $data = [Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json
    if ($data.Version -ne 1 -or $data.Entries -isnot [array] -or !$data.Entries.Count) { throw 'Invalid manifest' }
    $inspection.Manifest = $data
    if ($data.PSObject.Properties['Skipped']) { $inspection.Skipped = $data.Skipped }
    $listed = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $known = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $data.Entries) {
        $relative = $entry.Path
        $extra = $entry.PSObject.Properties['Supplemental'] -and $entry.Supplemental -is [bool] -and $entry.Supplemental
        if ($relative -isnot [string] -or (!(Get-Group $relative) -and !$extra) -or !$listed.Add($relative) -or
            $entry.Directory -isnot [bool] -or ($entry.Size -isnot [long] -and $entry.Size -isnot [int]) -or
            $entry.Size -lt 0 -or $entry.SHA256 -isnot [string]) { throw "Invalid or duplicate entry $relative" }
        if ($entry.PSObject.Properties['WindowsFlags'] -and $entry.WindowsFlags -notin 0,1,2,3) { throw 'Invalid file attributes' }
        if ($entry.Directory) {
            if ($entry.Size -or $entry.SHA256) { throw "Invalid directory entry $relative" }
        } elseif ($entry.SHA256 -notmatch '^[a-f0-9]{64}$') { throw "Invalid checksum $relative" }
        [void]$known.Add($relative)
        try { Assert-Entry $entry }
        catch { [void]$inspection.Bad.Add($relative); $issues.Add("$relative - $_") }
        # Application settings can have unlisted parent directories.
        $parent = [IO.Path]::GetDirectoryName($relative).Replace($separator,'/')
        while ($parent) {
            if (!$known.Add($parent)) { break }
            $parent = [IO.Path]::GetDirectoryName($parent).Replace($separator,'/')
        }
    }
    if ($archive) {
        foreach ($name in $zipFiles.Keys) {
            if (!$known.Contains($name) -or $zipDirs.Contains($name)) { $issues.Add("Unexpected file $name") }
        }
        foreach ($name in $zipDirs) {
            if (!$known.Contains($name)) { $issues.Add("Unexpected folder $name") }
        }
    } else { Find-Unlisted $payload '' }
    if (!$inspection.Files -and !$issues.Count) { throw 'No files were listed' }
    $data.Entries
}

function Write-CheckReport {
    $lines = @("Backup check - $([IO.Path]::GetFileName($checkedPath)) - $([datetime]::Now.ToString('s'))")
    if ($issues.Count) {
        $lines += 'INCOMPLETE or unreadable. Keep your originals. Make another backup before reinstalling.'
        $lines += $issues | Select-Object -First 10
        if ($issues.Count -gt 10) { $lines += 'More problems are listed in the console.' }
    } elseif ($ProfilePath) {
        $lines += "Files verified against the recorded list: $($inspection.Files)."
    } else {
        $lines += "COMPLETE for the recorded file list. Files verified: $($inspection.Files)."
    }
    if ($ProfilePath) {
        $lines += @(Get-ComparisonLines)
    } else {
        $lines += 'Use -Check with -ProfilePath to compare your originals before erasing anything.'
        if ($null -ne $inspection.Skipped) {
            $lines += "Left out at initial backup ($($inspection.Skipped.Count) items or folders):"
            $lines += $inspection.Skipped | Select-Object -First 5
            if ($inspection.Skipped.Count -gt 5) { $lines += 'See console for the full list.' }
        } else { $lines += 'No record of skipped files is available.' }
    }
    $lines | Write-Host
    $issues | Select-Object -Skip 10 | Write-Host
    if (!$ProfilePath) { $inspection.Skipped | Select-Object -Skip 5 | Write-Host }
    if ($WhatIfPreference) {
        $script:verdict = Get-WipeVerdict
        return
    }
    if (!$ReportPath) {
        $ReportPath = [IO.Path]::Combine([IO.Path]::GetDirectoryName($checkedPath),"Backup-check-$([guid]::NewGuid().ToString('N')).txt")
    }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath)
    $parent = Get-Root ([IO.Path]::GetDirectoryName($path))
    Assert-Name ([IO.Path]::GetFileName($path))
    if ($original -and $parent.StartsWith($original,[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Save the report outside the original profile'
    }
    if (!$isZip -and $parent.StartsWith(($checkedPath + $separator),[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Save the report outside the backup'
    }
    $file = [IO.File]::Open($path,'CreateNew','Write','None')
    try {
        $text = [Text.Encoding]::UTF8.GetBytes(($lines -join [Environment]::NewLine))
        $file.Write($text,0,$text.Length)
        $file.Flush($true)
        # Keep both guards active through report preparation. No positive line
        # is written until the final disk and notification checks have passed.
        $script:verdict = $unsafe
        try { $script:verdict = Get-WipeVerdict }
        catch {
            Write-Host "Clearance refused - $_"
            $note = [Text.Encoding]::UTF8.GetBytes([Environment]::NewLine + "Clearance refused - $_")
            $file.Write($note,0,$note.Length)
        }
        $end = [Text.Encoding]::UTF8.GetBytes([Environment]::NewLine + $script:verdict)
        $file.Write($end,0,$end.Length)
        $file.Flush($true)
    } finally { $file.Dispose() }
    Write-Host "Report saved to $path"
}

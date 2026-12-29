function Ask-Restore($number, $question) {
    Write-Host "Question $number of 4. $question"
    $response = [string](Read-Host 'Answer')
    $response = $response.Trim()
    if (!$response -or $response -eq 'cancel') { throw 'Restore cancelled.' }
    $response
}

# Do not follow a junction into another tree or open a cloud-only archive.
function Find-Backups {
    $roots = $SearchRoot
    if (!$roots) {
        if (!$IsWindows) { throw 'Specify -SearchRoot on this operating system.' }
        $roots = foreach ($drive in [IO.DriveInfo]::GetDrives()) {
            if ($drive.IsReady) { $drive.RootDirectory.FullName }
        }
    }
    $stack = [Collections.Generic.Stack[string]]::new()
    $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $blocked = 0
    foreach ($root in $roots) {
        try { $stack.Push((Get-Root $root).TrimEnd($separator) + $separator) }
        catch { $blocked++ }
    }
    while ($stack.Count) {
        $dir = $stack.Pop()
        if (!$visited.Add($dir)) { continue }
        try {
            Assert-Local (Get-Attributes $dir) $dir
            $name = [IO.DirectoryInfo]::new($dir).Name
            if ($name -like 'WindowsBackup_*' -or
                ([IO.File]::Exists($dir+'manifest.json') -and [IO.Directory]::Exists($dir+'Files'))) {
                $dir.TrimEnd($separator)
                continue
            }
            foreach ($child in [IO.Directory]::EnumerateDirectories($dir)) {
                $stack.Push($child + $separator)
            }
            foreach ($file in [IO.Directory]::EnumerateFiles($dir,'WindowsBackup_*.zip')) { $file }
        } catch { $blocked++ }
    }
    if ($blocked) { Write-Warning "$blocked locations could not be searched, including links or offline folders." }
}

function Get-BackupInfo($path) {
    $issues = [Collections.Generic.List[string]]::new()
    $inspection = @{ Files=0; Skipped=$null }
    $archive = $null
    $date = [IO.File]::GetLastWriteTimeUtc($path)
    $computer = 'unknown (older or unreadable backup)'
    $size = 'unknown size'
    $seal = ''
    $state = 'INCOMPLETE'
    try {
        Assert-Local (Get-Attributes $path) $path
        if ([IO.File]::Exists($path)) {
            $archive = [IO.Compression.ZipFile]::OpenRead($path)
        } else {
            $backup = Get-Root $path
            $payload = Resolve-Entry $backup 'Files'
            if ([IO.File]::Exists($backup+'Adding.lock')) { $state = 'INTERRUPTED - retry the top-up' }
        }
        $null = Read-Inventory
        $manifest = $inspection.Manifest
        if ($manifest.PSObject.Properties['UpdatedUtcTicks']) {
            $date = [datetime]::new($manifest.UpdatedUtcTicks,[DateTimeKind]::Utc)
        } elseif ($manifest.PSObject.Properties['StartedUtcTicks']) {
            $date = [datetime]::new($manifest.StartedUtcTicks,[DateTimeKind]::Utc)
        } elseif ([IO.Path]::GetFileName($path) -match '^WindowsBackup_(\d{8}_\d{6})') {
            $date = [datetime]::ParseExact($Matches[1],'yyyyMMdd_HHmmss',[cultureinfo]::InvariantCulture).ToUniversalTime()
        }
        if ($manifest.PSObject.Properties['Computer'] -and $manifest.Computer -cmatch '^PC-[0-9A-F]{10}$') {
            $computer = $manifest.Computer
        }
        $total = 0L
        foreach ($entry in $manifest.Entries) { $total += $entry.Size }
        $size = "$total bytes"
        if (!$issues.Count) {
            $state = 'Complete for recorded files'
            $seal = $inspection.Seal
        }
    } catch { Write-Host "Cannot verify $path - $_" }
    finally { if ($archive) { $archive.Dispose() } }
    [pscustomobject]@{ Path=$path; Date=$date; Computer=$computer; Size=$size; State=$state; Seal=$seal }
}

function Choose-Backup {
    Write-Host 'Searching connected drives and checking file contents. Type CANCEL at any question to stop.'
    $candidates = @(Find-Backups | ForEach-Object { Get-BackupInfo $_ } | Sort-Object @{Expression='Date';Descending=$true},Path)
    if (!$candidates.Count) { throw 'No backup found. Connect the drive and try again.' }
    for ($i=0; $i -lt $candidates.Count; $i++) {
        $row = $candidates[$i]
        Write-Host "[$($i+1)] $($row.Date.ToString('u')) | $($row.Computer) | $($row.Size) | $($row.State)"
        Write-Host "    $($row.Path)"
    }
    $number = Ask-Restore 1 'Which backup number should I use?'
    if ($number -notmatch '^[1-9][0-9]*$' -or [int]$number -gt $candidates.Count) { throw 'Invalid backup number.' }
    $choice = $candidates[[int]$number-1]
    if (!$choice.Seal) { throw 'That backup is incomplete. Choose a verified backup.' }
    if ($choice.Date -lt $candidates[0].Date) { Write-Warning 'A newer backup exists. Check the computer label and date before continuing.' }
    Write-Host "Selected $($choice.Path)"
    $choice
}

function Get-RestoreDestination {
    $answer = (Ask-Restore 2 'Which existing account should receive the files? Enter its folder name or full profile path.').Trim('"')
    if ([IO.Path]::IsPathFullyQualified($answer)) { $path = Get-Root $answer }
    else { Assert-Name $answer; $path = Get-Profile C $answer }
    if ($path -eq [IO.Path]::GetPathRoot($path)) { throw 'Choose a user folder, not an entire drive.' }
    $path
}

function Get-RestorePlan($entries,$target) {
    $query = Ask-Restore 3 'What do you need? Type ALL or part of a file or folder name.'
    $choices = [Collections.Generic.List[string]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $scope = [Collections.Generic.List[object]]::new()
    $differences = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    if ($query -eq 'all') { $choices.Add('') }
    foreach ($entry in $entries) {
        $found = $query -eq 'all'
        if (!$found) {
            $prefix = ''
            foreach ($part in $entry.Path.Split('/')) {
                $prefix = if ($prefix) { "$prefix/$part" } else { $part }
                if ($part.IndexOf($query,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
                    if ($seen.Add($prefix)) { $choices.Add($prefix) }
                    $found = $true
                }
            }
        }
        if ($found) { $scope.Add($entry) }
    }
    if (!$choices.Count) { throw 'No matching file or folder. Try a shorter name.' }
    $choices.Sort([StringComparer]::Ordinal)
    Write-Host "Restore to $target"
    for ($i=0; $i -lt $choices.Count; $i++) {
        $label = if ($choices[$i]) { $choices[$i] } else { 'All recorded files and folders' }
        Write-Host "[$($i+1)] $label"
    }
    foreach ($entry in $scope) {
        if ($entry.Directory) { continue }
        $dest = Resolve-Entry $target $entry.Path
        if (![IO.File]::Exists($dest)) { continue }
        $time = [IO.File]::GetLastWriteTimeUtc($dest)
        $digest = Get-Digest $dest
        if ($digest -eq $entry.SHA256) { continue }
        $differences.Add($entry.Path,@{ Digest=$digest; Time=$time })
        $kind = 'different'
        $savedTime = if ($isZip) { $archive.GetEntry("Files/$($entry.Path)").LastWriteTime.UtcDateTime }
                     else { [IO.File]::GetLastWriteTimeUtc((Resolve-Entry $payload $entry.Path)) }
        if ($time -gt $savedTime) { $kind = 'newer' }
        Write-Host "Keep $kind destination unless approved - $($entry.Path) ($($time.ToString('u')))"
    }
    if ($differences.Count) {
        Write-Host 'A number alone keeps differing files. Add REPLACE to save the previous versions and replace only listed conflicts in that choice.'
    }
    $answer = Ask-Restore 4 'Which number should I restore? Type the number, optionally followed by REPLACE, or CANCEL.'
    if ($answer -notmatch '^([1-9][0-9]*)( REPLACE)?$' -or [int]$Matches[1] -gt $choices.Count) { throw 'Invalid choice.' }
    $path = $choices[[int]$Matches[1]-1]
    if (!$Matches.ContainsKey(2)) { $differences.Clear() }
    $picked = @($scope | Where-Object {
        !$path -or [string]::Equals($_.Path,$path,[StringComparison]::Ordinal) -or
            $_.Path.StartsWith("$path/",[StringComparison]::Ordinal)
    })
    if (!$picked.Count) { throw 'Nothing selected.' }
    @{ Entries=$picked; Approved=$differences }
}

function Confirm-RestoredFiles($entries,$target) {
    Write-Host 'Reading the destination again to check the selected files and folders.'
    foreach ($entry in $entries) {
        try {
            $path = Resolve-Entry $target $entry.Path
            if ($entry.Directory) {
                if (![IO.Directory]::Exists($path)) { throw 'Missing folder' }
            } else { Assert-Content $path $entry }
        } catch { Report Failed "$($entry.Path) - $_" }
    }
}

# Deterministic seeds. Build the expected tree independently of the backup manifest.
function Test-GeneratedProfile([int]$seed) {
    $random = [Random]::new($seed)
    $root = "$work\seed-$seed"
    $source = "$root\invented"
    $dest = "$root\trial"
    $driveFolder = "Q:\seed-$seed"
    $docs = "$source\Documents"
    foreach ($dir in $docs,$dest,$driveFolder) { [void][IO.Directory]::CreateDirectory($dir) }
    $alphabet = @('café','résumé','東京','📚','[draft]',"O'Brien",'#1 + 2','Δοκιμή',' leading','a;b','dollar$','é')
    $depth = $random.Next(1,5)
    if ($seed % 4 -eq 0) { $depth = $random.Next(24,34) }
    $branch = "$docs\" + ('long folder\' * $depth)
    [void][IO.Directory]::CreateDirectory($branch + 'empty')
    $items = $random.Next(3,10)
    foreach ($i in 1..$items) {
        $prefix = $alphabet[$random.Next($alphabet.Count)]
        $parent = if ($i % 2) { $branch } else { "$docs\" }
        $path = "$parent$prefix-$i.bin"
        $bytes = [byte[]]::new($(if ($i -eq 1) { 0 } else { $random.Next(1,12000) }))
        $random.NextBytes($bytes)
        [IO.File]::WriteAllBytes($path,$bytes)
        [IO.File]::SetLastWriteTimeUtc($path,[datetime]::UtcNow.AddDays($random.Next(2,3000)))
    }
    $awkward = [IO.Directory]::CreateDirectory("$docs\edge").FullName
    $special = "$awkward\pair"
    [IO.File]::WriteAllText($special,"original $seed")
    $kind = $seed % 10
    switch ($kind) {
        0 { [void](New-Item -ItemType Junction -Path "$awkward\loop" -Target $source) }
        1 { [IO.File]::WriteAllText("${special}:extra","second stream $seed") }
        2 { [IO.File]::WriteAllText("\\?\$special.",'other bytes') }
        3 { [IO.File]::WriteAllText("\\?\$special ",'other bytes') }
        4 {
            $case = [IO.Directory]::CreateDirectory("$awkward\case").FullName
            & fsutil.exe file setCaseSensitiveInfo $case enable | Out-Null
            if ($LASTEXITCODE) { throw 'Cannot create the case-sensitive NTFS fixture' }
            [IO.File]::WriteAllText("$case\Name",'one')
            [IO.File]::WriteAllText("$case\name",'two')
            if ([IO.Directory]::GetFiles($case).Count -ne 2) { throw 'Case pair was not created' }
        }
    }
    if ($kind -in 2,3 -and [IO.Directory]::GetFiles($awkward).Count -ne 2) {
        throw 'Trailing character fixture was normalized'
    }
    # Preserve the rejected fixtures as a unit outside the retry profile, so even
    # a case-sensitive subtree or a trailing-space name never needs normalizing.
    foreach ($attempt in 1,2) {
        $log = & "$repo\backup.ps1" -ProfilePath $source -DestinationPath $driveFolder -Quiet -Yes 6>&1 3>&1
        $saveCode = $LASTEXITCODE
        $snapshot = Get-Snapshot $driveFolder
        $check = & "$repo\restore.ps1" -Check -BackupPath $snapshot -ProfilePath $source 6>&1 3>&1
        $checkCode = $LASTEXITCODE
        $restore = & "$repo\restore.ps1" -BackupPath $snapshot -ProfilePath $dest -Quiet -Yes 6>&1 3>&1
        $restoreCode = $LASTEXITCODE
        if ($kind -ge 5 -or $attempt -eq 2) { break }
        if (!$saveCode -or !$checkCode -or !$restoreCode -or "$check" -notmatch 'NOT SAFE TO WIPE' -or
            [IO.Directory]::GetFileSystemEntries($dest).Count) {
            throw "Lossy success for kind $kind. Backup=$saveCode compare=$checkCode restore=$restoreCode"
        }
        if ($kind -eq 1 -and "$log" -notmatch 'Additional NTFS data streams') { throw 'Expected explicit stream warning' }
        if ([IO.File]::ReadAllText($special) -ne "original $seed") { throw 'Source changed' }
        [IO.Directory]::Move($awkward,"$root\unsupported")
        $driveFolder = [IO.Directory]::CreateDirectory("Q:\accepted-$seed").FullName
    }
    if ($saveCode -or $checkCode -or $restoreCode -or "$check" -notmatch 'SAFE TO WIPE this profile') {
        throw "Unexpected failure for kind $kind. $log $check $restore"
    }
    $expected = [IO.Directory]::GetFileSystemEntries($source,'*','AllDirectories')
    $actual = [IO.Directory]::GetFileSystemEntries($dest,'*','AllDirectories')
    if ($actual.Count -ne $expected.Count) { throw 'Entry count differs' }
    foreach ($path in $expected) {
        $relative = [IO.Path]::GetRelativePath($source,$path)
        $result = "$dest\$relative"
        if ([array]::IndexOf($actual,$result) -lt 0) { throw "Missing exact path $relative" }
        if ([IO.Directory]::Exists($path)) {
            if (![IO.Directory]::Exists($result)) { throw "Lost folder $relative" }
        } elseif (![Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes($path),[IO.File]::ReadAllBytes($result)) -or
            [IO.File]::GetLastWriteTimeUtc($path) -ne [IO.File]::GetLastWriteTimeUtc($result)) {
            throw "Bytes or time differ at $relative"
        }
    }
    if ($kind -eq 5) {
        [void][IO.Directory]::CreateDirectory("$docs\late empty")
        $check = & "$repo\restore.ps1" -Check -BackupPath $snapshot -ProfilePath $source 6>&1
        if (!$LASTEXITCODE -or "$check" -notmatch 'late empty') { throw 'Unrecorded empty folder got clearance' }
        $log = & "$repo\restore.ps1" -AddMissing -BackupPath $snapshot -ProfilePath $source -Yes 6>&1
        if ($LASTEXITCODE) { throw "Empty folder top-up failed. $log" }
        $log = & "$repo\restore.ps1" -BackupPath $snapshot -ProfilePath $dest -Yes 6>&1
        if ($LASTEXITCODE -or ![IO.Directory]::Exists("$dest\Documents\late empty")) { throw 'Empty folder lost on retry' }
    }
}

$firstSeed = if ($Suite -eq 'RandomA') { 5000 } else { 5100 }
$failures = @()
foreach ($seed in $firstSeed..($firstSeed+99)) {
    try { Test-GeneratedProfile $seed }
    catch {
        Write-Host "Seed $seed failed - $_"
        $failures += $seed
    }
    if ($seed % 10 -eq 9) { Write-Host "Completed through seed $seed" }
}
if ($failures.Count) { throw "Regression seeds: $failures" }
Write-Host "Passed 100 generated profiles starting at $firstSeed"

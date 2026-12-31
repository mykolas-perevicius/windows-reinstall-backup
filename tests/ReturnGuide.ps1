. "$PSScriptRoot/Stop.ps1"
function Drive-Restore($answers,$expected,$pattern) {
    $output = @($answers | & pwsh -NoProfile -File "$work\launch.ps1")
    $code = $LASTEXITCODE
    $output | Write-Host
    $ending = if ($expected) { '^RESTORE INCOMPLETE' } else { '^EVERYTHING SELECTED CAME BACK' }
    Require ($code -eq $expected -and $output[-1] -match $ending -and "$output" -match $pattern) "Restore result for $pattern"
    Require (@($output -match '^Question ').Count -le 4) 'Four questions or fewer'
}
foreach ($letter in 'S','T') {
    if ([IO.DriveInfo]::GetDrives().Name -contains "${letter}:\") { throw 'Test drive already in use' }
}
$other = "$work\second.vhdx"
try {
    DiskPart-Script @("create vdisk file=`"$other`" maximum=128 type=expandable",
        'attach vdisk','create partition primary','format fs=ntfs quick label=SecondSample','assign letter=S')
    Require ([IO.DriveInfo]::new('S').VolumeLabel -eq 'SecondSample') 'Second test disk'
    $src = "$work\Old Account"
    [void][IO.Directory]::CreateDirectory("$src\Documents\Sub [1]")
    [void][IO.Directory]::CreateDirectory("$src\Pictures\empty")
    [IO.File]::WriteAllText("$src\Documents\Sub [1]\résumé.txt",'early')
    [IO.File]::WriteAllText("$src\Pictures\résumé.txt",'another')
    $oldCopy = Save-Sample 'Q:\older\nested'
    [IO.File]::WriteAllText("$src\Documents\Sub [1]\résumé.txt",'latest')
    $newCopy = Save-Sample 'S:\recent'
    DiskPart-Script @("select vdisk file=`"$disk`"",'select partition 1','remove letter=Q','assign letter=R',
        "select vdisk file=`"$other`"",'select partition 1','remove letter=S','assign letter=T')
    [IO.File]::WriteAllText("$work\launch.ps1","& '$repo\start-restore.ps1' -SearchRoot 'R:\','T:\'`nexit `$LASTEXITCODE")
    $target = [IO.Directory]::CreateDirectory("$work\Other Account").FullName
    Drive-Restore @('cancel') 1 'cancelled'
    Drive-Restore @('2',$target,'ALL','cancel') 1 'newer backup exists'
    Require (![IO.Directory]::GetFileSystemEntries($target).Count) 'Cancel wrote nothing'
    Drive-Restore @('2',$target,'résumé','1') 0 'PC-[A-F0-9]{10}.*12 bytes.*Complete'
    $file = "$target\Documents\Sub [1]\résumé.txt"
    Require ([IO.File]::ReadAllText($file) -eq 'early' -and ![IO.Directory]::Exists("$target\Pictures")) 'One search match, older drive and renamed account'
    [IO.File]::WriteAllText($file,'recent work')
    [IO.File]::SetLastWriteTimeUtc($file,[datetime]::UtcNow.AddDays(1))
    Drive-Restore @('1',$target,'Sub [1]','1') 1 'Keep newer'
    Require ([IO.File]::ReadAllText($file) -eq 'recent work') 'Newer file kept by default'
    Drive-Restore @('1',$target,'Sub [1]','1 replace') 0 'Replacing'
    $saved = [IO.Directory]::GetFiles("$target\Documents\Sub [1]",'*.previous-*')
    Require ([IO.File]::ReadAllText($file) -eq 'latest' -and [IO.File]::ReadAllText($saved[0]) -eq 'recent work' -and
        ![IO.Directory]::Exists("$target\Pictures")) 'Folder-only replacement saved the previous version'
    $trial = [IO.Directory]::CreateDirectory("$work\Partial Account").FullName
    $current = Get-Snapshot 'T:\recent'
    Stop-AtBoundary half restore @('-BackupPath',$current,'-ProfilePath',$trial,'-Yes') restore.ps1 'Report Copied $relative'
    Require ([IO.Directory]::GetFiles($trial,'*','AllDirectories').Count -eq 1) 'Interrupted after one of two files'
    Drive-Restore @('1',$trial,'ALL','1') 0 'Reading the destination again'
    Require ([IO.File]::ReadAllText("$trial\Documents\Sub [1]\résumé.txt") -eq 'latest' -and
        [IO.File]::ReadAllText("$trial\Pictures\résumé.txt") -eq 'another' -and
        [IO.Directory]::Exists("$trial\Pictures\empty")) 'Half-finished restore completed, including empty folder'
    [IO.File]::WriteAllText("$current\Files\Pictures\résumé.txt",'damaged')
    Drive-Restore @('1') 1 'INCOMPLETE'
} finally {
    if ([IO.File]::Exists($other)) { DiskPart-Script @("select vdisk file=`"$other`"",'detach vdisk') }
}

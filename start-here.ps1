[CmdletBinding()]
param()
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host 'Use PowerShell 7 (pwsh) to run this guide.'
    Write-Host 'NOT SAFE TO WIPE - keep the originals.'
    exit 1
}
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/common.ps1"

function Ask($number,$question) {
    Write-Host "Question $number of 3. $question"
    $answer = (Read-Host 'Answer').Trim().Trim('"')
    if (!$answer -or $answer -in 'cancel','quit','q') { throw 'Cancelled. Nothing was copied.' }
    $answer
}

function ExistingFolder($answer) {
    if (![IO.Path]::IsPathFullyQualified($answer)) { throw 'Enter a full folder path, including the drive.' }
    Get-Root $answer
}

try {
    Write-Host 'Close apps and pause syncing. Type CANCEL at any question to stop.'
    Write-Host 'Use a private, encrypted backup drive. Never enter passwords, keys or codes here.'
    $original = ExistingFolder (Ask 1 'Which user folder do you want to save? Paste its full path.')
    if ($original -eq [IO.Path]::GetPathRoot($original) -or
        !($folders | Where-Object { [IO.Directory]::Exists($original + $_) })) {
        throw 'Choose the user folder containing Documents, Desktop or another personal folder.'
    }
    $destination = ExistingFolder (Ask 2 'Which existing folder on a different disk should hold the backup? Paste its full path.')
    Assert-Separate $original $destination
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($destination))
    if ($IsWindows) {
        $from = (Get-Partition -DriveLetter $original[0] -ErrorAction Stop).DiskNumber
        $to = (Get-Partition -DriveLetter $destination[0] -ErrorAction Stop).DiskNumber
        if ($null -eq $from -or $null -eq $to -or $from -eq $to) { throw 'Choose a different physical disk.' }
        Write-Host "Source disk $from. Backup disk $to ($($drive.VolumeLabel))."
    }
    Write-Host "Copy from $original"
    Write-Host "Save to   $destination"
    $options = @{ ProfilePath=$original; DestinationPath=$destination; Quiet=$true; Yes=$true }
    $plan = & "$PSScriptRoot/backup.ps1" @options -Estimate
    if ($LASTEXITCODE -or !$plan) { throw 'Could not measure the selected files. Review the errors above.' }
    # Budget logical length even for sparse files plus room for allocation and the inventory.
    $cluster = 65536L
    if ($IsWindows) {
        $volume = Get-Volume -DriveLetter $destination[0] -ErrorAction Stop
        if ($volume.AllocationUnitSize) { $cluster = [long]$volume.AllocationUnitSize }
    }
    $reserve = 16MB + ($cluster + 2048L) * $plan.Items
    $free = $drive.AvailableFreeSpace
    Write-Host ("Selected {0:N0} files, {1:N0} bytes ({2:N2} GiB). Free space {3:N0} bytes." -f $plan.Files,$plan.Bytes,($plan.Bytes/1GB),$free)
    Write-Host ("Estimated space needed with allowance: {0:N0} bytes." -f ($plan.Bytes + $reserve))
    if ($plan.Bytes + $reserve -gt $free) { throw 'Does not fit with the space allowance. Use a larger disk.' }
    Write-Host 'Fits with an allowance for file storage and the file list. Free space may change.'
    Write-Host 'Review skipped items above. This saves selected files only. It does not erase anything.'
    if ((Ask 3 'Are both paths correct? Type COPY to begin.') -ne 'copy') { throw 'Cancelled. Nothing was copied.' }
    $result = & "$PSScriptRoot/backup.ps1" @options -PassThru
    if ($LASTEXITCODE -or !$result.Path) { throw 'Backup did not finish.' }
    Write-Host 'Checking the saved files against the original user folder.'
    & "$PSScriptRoot/restore.ps1" -Check -BackupPath $result.Path -ProfilePath $original
    exit $LASTEXITCODE
} catch {
    Write-Host $_.Exception.Message
    Write-Host 'NOT SAFE TO WIPE - keep the originals.'
    exit 1
}

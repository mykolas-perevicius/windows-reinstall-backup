# Send the same text a person would enter. Verify the questions, final line and disk.
function Guide-Test($label, $answers, $expected, $pattern, $questions) {
    $result = @($answers | & pwsh -NoProfile -File "$repo\start-here.ps1")
    $code = $LASTEXITCODE
    $result | Write-Host
    $verdict = if ($expected) { '^NOT SAFE TO WIPE' } else { '^SAFE TO WIPE' }
    Require ($code -eq $expected -and $result[-1] -match $verdict -and "$result" -match $pattern) $label
    Require (@($result -match '^Question ').Count -eq $questions -and $questions -le 4) "Question count for $label"
}
$folder = "$work\Sample Person"
[void][IO.Directory]::CreateDirectory($src)
[void][IO.Directory]::CreateDirectory("$folder\Documents")
[IO.File]::WriteAllText("$folder\Documents\sample.txt",'invented')
$diskFolder = 'Q:\Backup Disk'
[void][IO.Directory]::CreateDirectory($diskFolder)
Guide-Test 'Cancel immediately' @('cancel') 1 'Cancelled' 1
Guide-Test 'Reject a relative answer' @('Documents') 1 'full folder path' 1
Guide-Test 'Reject a missing folder' @("$work\absent") 1 'Missing directory' 1
Guide-Test 'Reject an individual documents folder' @("$folder\Documents") 1 'user folder containing' 1
Guide-Test 'Cancel before measurement' @($folder,'cancel') 1 'Cancelled' 2
Guide-Test 'Reject an overlapping folder' @($folder,"$folder\Documents") 1 'Overlapping' 2
Guide-Test 'Reject the same disk' @($folder,$src) 1 'different physical disk' 2
Guide-Test 'Reject a wrong confirmation' @($folder,$diskFolder,'yes') 1 'Cancelled' 3
Guide-Test 'Cancel after measurement' @($folder,$diskFolder,'cancel') 1 'Selected 1 files, 8 bytes' 3
$large = [IO.File]::Create("$folder\Documents\oversize")
try { $large.SetLength(135MB) } finally { $large.Dispose() }
Guide-Test 'Refuse a full disk before confirmation' @($folder,$diskFolder) 1 'Does not fit' 2
[IO.File]::Delete("$folder\Documents\oversize")
Require ([IO.Directory]::GetFileSystemEntries($diskFolder).Count -eq 0) 'No backups from wrong answers or cancellations'
Guide-Test 'Back up and compare' @($folder,$diskFolder,'COPY') 0 'Fits with an allowance' 3
$copy = Get-Snapshot $diskFolder
Require ([IO.File]::ReadAllText("$copy\Files\Documents\sample.txt") -eq 'invented') 'Guide saved the expected bytes'
[IO.File]::WriteAllText("$folder\Documents\recovery-key.txt",'invented')
Guide-Test 'An excluded item prevents clearance' @($folder,$diskFolder,'COPY') 1 'Sensitive \(1\)' 3
Require ([IO.Directory]::GetFiles($diskFolder,'recovery-key.txt','AllDirectories').Count -eq 0) 'Guide excluded the dummy key'

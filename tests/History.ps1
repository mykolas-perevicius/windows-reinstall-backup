# Run the actual writers from this branch, each in a separate process so it
# loads that revision's helpers and compiled code. Use only synthetic input.
$versions = @(git -C $repo rev-list --reverse --first-parent c91fed5..HEAD^)
if ($LASTEXITCODE -or $versions.Count -lt 15) { throw 'Full branch history required' }
$sourceFolder = [IO.Directory]::CreateDirectory("$work\Old Account\Documents").FullName
$bytes = [byte[]]::new(1025)
[Random]::new(98).NextBytes($bytes)
[IO.File]::WriteAllBytes("$sourceFolder\[résumé] 📖.txt",$bytes)
[void][IO.Directory]::CreateDirectory("$sourceFolder\empty")
foreach ($commit in $versions) {
    $id = $commit.Substring(0,8)
    $writer = "$work\$id"
    git -C $repo archive --format=zip -o "$writer.zip" $commit
    if ($LASTEXITCODE) { throw "Cannot read $id" }
    [IO.Compression.ZipFile]::ExtractToDirectory("$writer.zip",$writer)
    $diskDir = [IO.Directory]::CreateDirectory("Q:\$id").FullName
    & pwsh -NoProfile -NonInteractive -File "$writer\backup.ps1" -ProfilePath "$work\Old Account" -DestinationPath $diskDir -Yes
    if ($LASTEXITCODE) { throw "Historical writer failed at $id" }
    $snapshot = Get-Snapshot $diskDir
    $target = [IO.Directory]::CreateDirectory("$work\new-$id").FullName
    $answers = [Collections.Generic.Queue[string]]::new()
    foreach ($answer in '1',$target,'ALL','1') { $answers.Enqueue($answer) }
    function Read-Host { $answers.Dequeue() }
    & "$repo\start-restore.ps1" -SearchRoot $diskDir
    Require ($LASTEXITCODE -eq 0 -and [IO.Directory]::Exists("$target\Documents\empty") -and
        [Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes("$target\Documents\[résumé] 📖.txt"),$bytes)) "Historical backup $id restored"
}
Write-Host "Verified all $($versions.Count) earlier branch commits."

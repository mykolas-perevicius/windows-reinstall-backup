# All input, backup and output locations are synthetic. Restrict the scanner to
# the virtual PC and keep the test's own evidence outside that tree.
$pc = 'Q:\Invented PC'
$person = "$pc\Users\Demo"
$documents = "$person\Documents"
$reports = "$work\reports"
$store = "$work\copies"
foreach ($dir in $documents,$reports,$store) { [void][IO.Directory]::CreateDirectory($dir) }
[IO.File]::WriteAllText("$documents\covered.txt",'sample')
[IO.File]::WriteAllText("$documents\changed.txt",'early')
[IO.File]::WriteAllText("$documents\edited.txt",'first')
$copy = & "$repo\backup.ps1" -ProfilePath $person -DestinationPath $store -PassThru -Compress -Quiet -Yes
if ($LASTEXITCODE) { throw 'Could not build report fixture' }
$folder = $copy.Path
$examples = @(
    'Users\Guest\Documents\private.txt',
    'Users\Demo\AppData\Local\Google\Chrome\User Data\Profile 3\Bookmarks',
    'Users\Demo\AppData\Roaming\Mozilla\Firefox\Profiles\demo.default\places.sqlite',
    'Users\Demo\.ssh\private-name',
    'Users\Demo\AppData\Roaming\gnupg\private-keys-v1.d\private-name',
    'Users\Demo\AppData\Local\wsl\DemoDistro\ext4.vhdx',
    'Users\Demo\AppData\Local\Docker\wsl\data\docker_data.vhdx',
    'ProgramData\Docker\volumes\demo-volume\_data\file',
    'Unusual\[save] & café 📚.sav','Archive\Inbox.pst','Users\Demo\Documents\cache.ost',
    'Apps\Activation.lic','System\DriverStore\FileRepository\demo.inf_01\driver.sys',
    'Photos\trip.raw','Users\Demo\Documents\locked.txt','Users\Demo\Documents\online.txt',
    'Users\Demo\Documents\safe to wipe.sav'
)
foreach ($example in $examples) {
    $path = "$pc\$example"
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    [IO.File]::WriteAllText($path,'CONTENT-CANARY-DO-NOT-PRINT')
}
[IO.File]::WriteAllText("$documents\changed.txt",'longer than the saved copy')
[IO.File]::WriteAllText("$documents\edited.txt",'other')
[IO.File]::SetLastWriteTimeUtc("$documents\edited.txt",[datetime]::UtcNow.AddDays(1))
[IO.File]::SetAttributes("$documents\online.txt",'Offline')
$outside = [IO.Directory]::CreateDirectory("$work\outside").FullName
[IO.File]::WriteAllText("$outside\do-not-follow.pst",'fixture')
[void](New-Item -ItemType Junction -Path "$pc\link" -Target $outside)
function Get-Evidence {
    foreach ($path in @($examples | ForEach-Object { "$pc\$_" }) + @("$documents\covered.txt","$documents\changed.txt","$folder\manifest.json","$folder\manifest.json.sha256","$folder.zip","$folder\Files\Documents\covered.txt")) {
        $info = [IO.FileInfo]::new($path)
        "$path $($info.Attributes) $($info.Length) $($info.LastWriteTimeUtc.Ticks)"
    }
}
$before = Get-Evidence
$lock = [IO.File]::Open("$documents\locked.txt",'Open','Read','None')
$key = [IO.File]::Open("$person\.ssh\private-name",'Open','Read','None')
$payload = [IO.File]::Open("$folder\Files\Documents\covered.txt",'Open','Read','None')
try {
    foreach ($choice in $folder,"$folder.zip") {
        $report = "$reports\$([guid]::NewGuid()).html"
        $options = @('-ProfilePath',$person,'-ScanRoot',$pc,'-BackupPath',$choice,'-ReportPath',$report)
        Invoke-TestCommand what-would-i-lose $options
        $page = [IO.File]::ReadAllText($report)
        foreach ($term in 'Guest','changed.txt','edited.txt','Firefox / demo.default','Chrome / Profile 3','SSH keys','GPG keys','WSL','Docker volumes','demo-volume','Inbox.pst','cache.ost','Possible licence','Driver files','Photos','locked.txt','online.txt','Cloud-only','Locked or unreadable',([Net.WebUtility]::HtmlEncode('[save] & café 📚.sav')),'Links or encrypted','viewport','Content-Security-Policy') {
            if (!$page.Contains($term)) { throw "Missing report term $term" }
        }
        Require ($page -notmatch 'CONTENT-CANARY|private-name|do-not-follow|safe\s+to\s+wipe|<script|covered\.txt|https?://') 'Report excludes contents, linked data, covered names and clearance wording'
        $hash = (Get-FileHash -LiteralPath $report).Hash
        Invoke-TestCommand what-would-i-lose $options 1
        Require ((Get-FileHash -LiteralPath $report).Hash -eq $hash) 'Existing report remains byte-identical'
    }
} finally { $lock.Dispose(); $key.Dispose(); $payload.Dispose() }
Require (!(Compare-Object $before (Get-Evidence))) 'Source and backup metadata unchanged'
Require ([IO.Directory]::GetFiles($reports).Count -eq 2) 'Exactly one HTML page per requested run'
$common = @('-ProfilePath',$person,'-ScanRoot',$pc,'-BackupPath',$folder,'-ReportPath')
Invoke-TestCommand what-would-i-lose ($common + "$folder\Files\forbidden.html") 1
Invoke-TestCommand what-would-i-lose ($common + "$pc\link\forbidden.html") 1
Require (![IO.File]::Exists("$outside\forbidden.html") -and ![IO.File]::Exists("$folder\Files\forbidden.html")) 'No output through a junction or inside the backup'
[IO.File]::WriteAllText("$folder\Adding.lock",'unfinished')
$interrupted = "$reports\incomplete.html"
Invoke-TestCommand what-would-i-lose ($common + $interrupted)
Require ([IO.File]::ReadAllText("$folder\Adding.lock") -eq 'unfinished' -and [IO.File]::ReadAllText($interrupted) -match 'unconfirmed') 'No repair of interrupted data'
. "$PSScriptRoot/RegistrationFixture.ps1"
Test-RegistrationFixture

# No file contents are used for coverage. Only the selected backup's two
# inventory records are read. The ZIP payload is never decompressed.
$coverage = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
$gaps = [ordered]@{}
$notes = [Collections.Generic.List[string]]::new()
$totals = @{ Files=0L; Bytes=0L; Unknown=0L }
$metadataLimit = 64MB

function Add-Gap([string]$category,[string]$name,[long]$size=0,[bool]$unknown=$false,[bool]$registration=$false) {
    if (!$gaps.Contains($category)) {
        $gaps[$category] = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    }
    $items = $gaps[$category]
    if (!$items.ContainsKey($name)) { $items[$name] = @{ Count=0L; Bytes=0L; Unknown=0L; Registration=$registration } }
    $record = $items[$name]
    if ($registration) { return }
    if ($unknown) {
        $record.Unknown++
        $totals.Unknown++
    } else {
        $record.Count++
        $record.Bytes += $size
        $totals.Files++
        $totals.Bytes += $size
    }
}

function Read-ListRecord($name,$limit) {
    if ($zip) {
        $member = $zip.GetEntry($name)
        if (!$member -or $member.Length -gt $limit) { throw 'Invalid inventory entry' }
        $length = $member.Length
        $stream = $member.Open()
    } else {
        $path = Resolve-Entry ($chosen+$separator) $name
        $length = [IO.FileInfo]::new($path).Length
        if ($length -gt $limit) { throw 'Oversize inventory' }
        $stream = [IO.File]::OpenRead($path)
    }
    try {
        $reader = [IO.BinaryReader]::new($stream)
        $bytes = $reader.ReadBytes([int]$length + 1)
        if ($bytes.Length -ne $length) { throw 'Oversize inventory' }
        return ,$bytes
    } finally { $stream.Dispose() }
}

function Read-Coverage {
    $zip = $null
    try {
        if ([IO.File]::Exists($chosen)) {
            $zip = [IO.Compression.ZipFile]::OpenRead($chosen)
            $members = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($member in $zip.Entries) {
                if (!$members.Add($member.FullName) -or $member.FullName -eq 'Adding.lock') { throw 'Ambiguous archive' }
            }
        } else {
            [void](Get-Root $chosen)
            if ($null -ne (Get-Attributes ([IO.Path]::Combine($chosen,'Adding.lock')))) { throw 'Pending update' }
            $payload = Get-Root ([IO.Path]::Combine($chosen,'Files'))
        }
        $seal = [Text.Encoding]::UTF8.GetString((Read-ListRecord 'manifest.json.sha256' 64))
        $raw = Read-ListRecord 'manifest.json' $metadataLimit
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $digest = [BitConverter]::ToString($sha.ComputeHash($raw)).Replace('-','') }
        finally { $sha.Dispose() }
        if ($seal -cne $digest) { throw 'Inventory changed' }
        $list = [Text.Encoding]::UTF8.GetString($raw) | ConvertFrom-Json -Depth 8
        if ($list.Version -ne 1 -or $list.Entries -isnot [array] -or !$list.Entries.Count) { throw 'Invalid inventory' }
        if ($list.ProfileId -isnot [string] -or $list.ProfileId -cne (Get-ProfileId $original)) {
            throw 'Unknown source'
        }
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $list.Entries) {
            if ($item.Path -isnot [string] -or !$seen.Add($item.Path) -or $item.Directory -isnot [bool] -or
                $item.Size -isnot [long] -or $item.Size -lt 0) { throw 'Malformed item' }
            foreach ($part in $item.Path.Split('/')) { Assert-Name $part }
            if ($item.Directory) { continue }
            if ($item.SHA256 -isnot [string] -or $item.SHA256 -notmatch '^[a-f0-9]{64}$') { throw 'Bad file record' }
            if ($zip) {
                $file = $zip.GetEntry('Files/' + $item.Path)
                if (!$file -or $file.Length -ne $item.Size) { continue }
                $when = $file.LastWriteTime.UtcDateTime
            } else {
                try {
                    $path = Resolve-Entry $payload $item.Path
                    $stored = [IO.FileInfo]::new($path)
                    if (!$stored.Exists -or $stored.Length -ne $item.Size) { continue }
                    $when = $stored.LastWriteTimeUtc
                } catch { continue }
            }
            $coverage.Add($item.Path,[ValueTuple[long,datetime]]::new($item.Size,$when))
        }
    } catch {
        $coverage.Clear()
        $notes.Add('The inventory was unavailable, interrupted, invalid or from a different profile. All scanned files are treated as unconfirmed.')
    } finally { if ($zip) { $zip.Dispose() } }
}

# Read only named registration fields. Never request licence IDs, product keys,
# registry exports, driver binaries, running services or virtual disk contents.
function Open-RegistrationList($hive,$path) {
    ([Microsoft.Win32.Registry]::$hive).OpenSubKey($path,$false)
}

function Read-InstalledNames {
    $sources = @(
        @('WSL distributions','CurrentUser','Software\Microsoft\Windows\CurrentVersion\Lxss','DistributionName'),
        @('Apps with unverified licences','CurrentUser','Software\Microsoft\Windows\CurrentVersion\Uninstall','DisplayName'),
        @('Apps with unverified licences','LocalMachine','Software\Microsoft\Windows\CurrentVersion\Uninstall','DisplayName'),
        @('Apps with unverified licences','LocalMachine','Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall','DisplayName')
    )
    foreach ($spec in $sources) {
        $category,$hive,$path,$field = $spec
        $key = $null
        try {
            $key = Open-RegistrationList $hive $path
            if (!$key) { continue }
            foreach ($id in $key.GetSubKeyNames()) {
                $sub = $null
                try {
                    $sub = $key.OpenSubKey($id,$false)
                    $name = $sub.GetValue($field,$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
                    if ($name -is [string] -and $name.Trim()) { Add-Gap $category $name 0 $false $true }
                } catch { Add-Gap 'Unavailable locations' $category 0 $true }
                finally { if ($sub) { $sub.Dispose() } }
            }
        } catch { Add-Gap 'Unavailable locations' $category 0 $true }
        finally { if ($key) { $key.Dispose() } }
    }
    try {
        Get-CimInstance -ClassName Win32_PnPSignedDriver -Property DeviceName -ErrorAction Stop |
            ForEach-Object { if ($_.DeviceName) { Add-Gap 'Device drivers' $_.DeviceName 0 $false $true } }
    } catch { Add-Gap 'Unavailable locations' 'Device drivers' 0 $true }
}

function Group-Uncovered($relative,$area,$leaf,[long]$size) {
    # Aggregate stores rather than printing key names or browser database filenames.
    if ($relative -match '(?:^|/)(?:\.ssh|ssh)(?:/|$)|(?:^|/)(?:id_(?:rsa|ecdsa|dsa|ed25519).*|[^/]+\.ppk)$') {
        Add-Gap 'SSH keys and settings' 'SSH files' $size
    } elseif ($relative -match '(?:^|/)(?:\.gnupg|gnupg|private-keys-v1\.d)(?:/|$)|\.(?:gpg|pgp|asc)$') {
        Add-Gap 'GPG keys and settings' 'GPG files' $size
    } elseif ($relative -match '(?:^|/)(Chrome|Chromium|Edge|Brave-Browser|Vivaldi)/User Data/([^/]+)/') {
        Add-Gap 'Browser profiles' "$($Matches[1]) / $($Matches[2])" $size
    } elseif ($relative -match '(?:^|/)(Firefox|Thunderbird)/Profiles/([^/]+)/') {
        Add-Gap 'Browser profiles' "$($Matches[1]) / $($Matches[2])" $size
    } elseif ($relative -match '(?:^|/)(Opera Stable|Opera GX Stable|Opera Developer)(?:/|$)') {
        Add-Gap 'Browser profiles' $Matches[1] $size
    } elseif ($relative -match '\.(pst|ost)$') {
        Add-Gap 'Outlook data files' $leaf $size
    } elseif ($relative -match '(?:^|/)docker/volumes/([^/]+)/') {
        Add-Gap 'Docker volumes' $Matches[1] $size
    } elseif ($relative -match '(?:^|/)(?:Docker|DockerDesktop)/.*\.vhdx?$|(?:^|/)docker_data\.vhdx$') {
        Add-Gap 'Docker volumes' "Disk image / $leaf" $size
    } elseif ($relative -match '(?:^|/)(?:wsl/.*|[^/]+/LocalState/(?:ext4|rootfs)|ext4)\.vhdx?$') {
        Add-Gap 'WSL disk images' $leaf $size
    } elseif ($relative -match '(?:^|/)(?:Saved Games|GameSaves|SaveGames|My Games|LocalLow|Steam/userdata)/([^/]+)/') {
        Add-Gap 'Possible game saves' $Matches[1] $size
    } elseif ($relative -match '\.(sav|save|savegame|ess|srm|fos|sl2|mcworld|world)$') {
        Add-Gap 'Possible game saves' $leaf $size
    } elseif ($relative -match '\.(lic|license|licence)$|(?:^|/)(?:licen[cs]es?|product[-_ ]?key)(?:[./]|$)') {
        Add-Gap 'Possible licence files' 'Licence-related files' $size
    } elseif ($relative -match '(?:^|/)DriverStore/FileRepository/([^/]+)/|\.inf$') {
        Add-Gap 'Driver files' $(if ($Matches[1]) { $Matches[1] } else { $leaf }) $size
    } elseif (Test-Sensitive $relative) {
        Add-Gap 'Other potentially sensitive files' 'Names withheld' $size
    } elseif ($area -eq 'Other profile folders' -and $relative -match '^(Documents|Desktop|Pictures|Videos|Downloads|Music)/') {
        Add-Gap 'Personal files' $relative $size
    } else {
        Add-Gap $area $relative.Split('/')[0] $size
    }
}

function Read-Tree([string]$root) {
    $homeParent = [IO.Directory]::GetParent($original.TrimEnd($separator)).FullName.TrimEnd($separator) + $separator
    $stack = [Collections.Generic.Stack[IO.DirectoryInfo]]::new()
    $stack.Push([IO.DirectoryInfo]::new($root))
    $cmp = [StringComparison]::Ordinal
    $usersDir = [IO.DirectoryInfo]::new($homeParent).Name -eq 'Users'
    $timeTolerance = if ([IO.File]::Exists($chosen)) { 2 } else { 0 }
    while ($stack.Count) {
        $dir = $stack.Pop()
        $base = $dir.FullName.TrimEnd($separator) + $separator
        if ($base.StartsWith($chosen+$separator,[StringComparison]::OrdinalIgnoreCase)) { continue }
        try {
            # A cached DirectoryInfo can predate a link substitution.
            $current = Get-Attributes $dir.FullName
            Assert-Local $current $dir.Name
            if (!($current -band 16)) { throw 'Directory unavailable' }
            foreach ($node in $dir.EnumerateFileSystemInfos()) {
                try {
                    $full = $node.FullName
                    if ($full.Equals($chosen,[StringComparison]::OrdinalIgnoreCase)) { continue }
                    $flags = [int]$node.Attributes
                    if ($flags -lt 0) { throw 'Unavailable metadata' }
                    $isFolder = [bool]($flags -band 16)
                    if ($flags -band 0x441000) {
                        $label = if (Test-Sensitive $full.Replace($separator,'/')) { 'Names withheld' } else { $node.Name }
                        if ($isFolder) { Add-Gap 'Cloud-only or offline' $label 0 $true }
                        else { Add-Gap 'Cloud-only or offline' $label $node.Length }
                        continue
                    }
                    if ($flags -band 0x4400) {
                        Add-Gap 'Links or encrypted items' $node.Name 0 $true
                        continue
                    }
                    if ($isFolder) { $stack.Push($node); continue }
                    $size = $node.Length
                    if ($full.StartsWith($original,$cmp)) {
                        $relative = $full.Substring($original.Length).Replace($separator,'/')
                        $record = $coverage[$relative]
                        if ($null -ne $record -and $record.Item1 -eq $size -and
                            [math]::Abs(($record.Item2 - $node.LastWriteTimeUtc).TotalSeconds) -le $timeTolerance) { continue }
                        # Probe sharing with a handle, never a read. Do not request a
                        # data handle on keys, browser stores, links or placeholders.
                        if ($relative -notmatch '(?:^|/)(?:\.ssh|ssh|\.gnupg|gnupg|User Data|Profiles|Docker|wsl)/|\.(?:pem|key|pfx|p12|ppk|asc|gpg|pgp|vhdx?|lic)$' -and
                            !(Test-Sensitive $relative)) {
                            try {
                                $handle = [IO.File]::OpenHandle($full,'Open','Read','ReadWrite, Delete')
                                $handle.Dispose()
                            } catch {
                                Add-Gap 'Locked or unreadable files' $node.Name $size
                                continue
                            }
                        }
                        Group-Uncovered $relative 'Other profile folders' $node.Name $size
                    } elseif ($usersDir -and $full.StartsWith($homeParent,$cmp)) {
                        Add-Gap 'Other user profiles' $full.Substring($homeParent.Length).Split($separator)[0] $size
                    } else {
                        $relative = $full.Substring($root.Length).Replace($separator,'/')
                        if ($relative -match '^Users/([^/]+)/') { Add-Gap 'Other user profiles' $Matches[1] $size }
                        else { Group-Uncovered $relative 'Outside the profile' $node.Name $size }
                    }
                } catch { Add-Gap 'Unavailable locations' $node.Name 0 $true }
            }
        } catch { Add-Gap 'Unavailable locations' $dir.Name 0 $true }
    }
}

function Escape-Label([string]$name) {
    $name = $name -replace '[\p{Cc}\p{Cf}]',' ' -replace 'safe\s+to\s+wipe','[hidden]'
    $name = $name -replace '(?i)\b(?:[a-z0-9]{5,8}-){3,}[a-z0-9]{5,8}\b|[a-z0-9+/=_-]{32,}','[hidden]'
    if ($name -match 'BEGIN .*KEY|ssh-(rsa|ed25519)|password\s*[:=]|token\s*[:=]') { return 'Name withheld' }
    [Net.WebUtility]::HtmlEncode($name)
}
function Size-Label([long]$length) {
    foreach ($unit in 'TiB','GiB','MiB','KiB') {
        $factor = @{TiB=1TB; GiB=1GB; MiB=1MB; KiB=1KB}[$unit]
        if ($length -ge $factor) { return ('{0:N1} {1}' -f ($length/$factor),$unit) }
    }
    "$length B"
}
function New-LossPage {
    $summary = if ($totals.Files) {
        $noun = if ($totals.Files -eq 1) { 'file' } else { 'files' }
        $verb = if ($totals.Files -eq 1) { 'is' } else { 'are' }
        "$($totals.Files) scanned $noun ($(Size-Label $totals.Bytes)) $verb missing or unconfirmed in this backup."
    } else { 'File contents and account access remain unverified.' }
    if ($totals.Unknown) { $notes.Add("Uninspected items or locations: $($totals.Unknown).") }
    $html = [Text.StringBuilder]::new()
    [void]$html.Append(@"
<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>What would I lose?</title>
<style>
:root{color-scheme:dark}*{box-sizing:border-box}body{background:#101619;color:#edf4f2;margin:0;font:16px/1.55 system-ui,sans-serif}
main{max-width:52rem;padding:clamp(1rem,5vw,3rem);margin:auto}header{padding-block:1rem;border-top:4px solid #ffbc80}
h1{font-size:clamp(1.55rem,5vw,2.4rem);letter-spacing:-.025em;line-height:1.2;margin:.6rem 0 1.25rem}
summary{font-size:1.12rem;font-weight:650;color:#8fe3d4;cursor:pointer;overflow-wrap:anywhere}summary small{display:block;color:#c2cecf;font-weight:400;font-size:.93rem}ul{padding-top:.5rem}p,footer{color:#c2cecf}strong{color:#ffbc80}
section{background:#192328;border:1px solid #344448;border-radius:12px;padding:1rem;margin:1rem 0}
ul{list-style:none;margin:0;padding:0}li{display:flex;gap:.5rem 1rem;justify-content:space-between;align-items:baseline;flex-wrap:wrap;border-top:1px solid #324146;padding:.6rem 0}
bdi{overflow-wrap:anywhere;min-width:0}span{font-variant-numeric:tabular-nums;color:#c2cecf;font-size:.94rem}
footer{margin-top:2rem;border-top:1px solid #344448;padding-top:1rem} @media(max-width:32rem){li{display:grid;grid-template-columns:minmax(0,1fr);gap:.1rem}}
</style></head><body><main><header><h1>$summary</h1>
<p><strong>What would I lose?</strong> Names, sizes and modification times can miss changes. File contents were not checked. Inaccessible folders can hide more files.</p>
"@)
    foreach ($note in $notes) { [void]$html.Append("<p>$(Escape-Label $note)</p>") }
    [void]$html.Append('</header>')
    $priority = 'Locked or unreadable files','Cloud-only or offline','Unavailable locations','Links or encrypted items',
        'Other user profiles','Personal files','SSH keys and settings','GPG keys and settings','Browser profiles',
        'Outlook data files','WSL distributions','WSL disk images','Docker volumes','Possible game saves'
    $ordered = @($priority | Where-Object { $gaps.Contains($_) }) + @($gaps.Keys | Where-Object { $_ -notin $priority })
    foreach ($category in $ordered) {
        $items = $gaps[$category]
        $expanded = if ($items.Count -le 6) { ' open' } else { '' }
        $sum = 0L
        $count = 0L
        foreach ($row in $items.Values) { $sum += $row.Bytes; $count += $row.Count }
        $detail = if ($count) { "Files: $count · $(Size-Label $sum)" } else { "Names: $($items.Count)" }
        [void]$html.Append("<section><details$expanded><summary>$(Escape-Label $category)<small>$detail</small></summary><ul>")
        foreach ($pair in ($items.GetEnumerator() | Sort-Object {$_.Value.Bytes} -Descending)) {
            $value = $pair.Value
            $status = if ($value.Registration) { 'Recovery unconfirmed' }
                      elseif ($value.Count -eq 1) { "1 file · $(Size-Label $value.Bytes)" }
                      elseif ($value.Count) { "$($value.Count) files · $(Size-Label $value.Bytes)" }
                      else { '' }
            if ($value.Unknown) { $status += " $($value.Unknown) uninspected" }
            [void]$html.Append("<li><bdi>$(Escape-Label $pair.Key)</bdi><span>$status</span></li>")
        }
        [void]$html.Append('</ul></details></section>')
    }
    [void]$html.Append('<footer>Names and sizes only. Cloud data, browser passwords, activation rights and working drivers cannot be confirmed. WSL and Docker images were not opened. Their contents and any data on other or disconnected disks remain unconfirmed. Keep this page private.</footer></main></body></html>')
    $html.ToString()
}

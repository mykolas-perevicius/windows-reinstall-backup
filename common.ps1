Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:counts = @{ Copied=0; Planned=0; Skipped=0; Failed=0 }
$script:skips = [Collections.Generic.List[string]]::new()
$folders = 'Documents','Desktop','Pictures','Videos','Music','Downloads'
$groups = $folders + @('SSH','Git','VSCode','Terminal','Browser','GameConfigs','Roaming','Additional')
$separator = [IO.Path]::DirectorySeparatorChar

function Report($kind, $reason) {
    $script:counts[$kind]++
    if ($kind -in 'Copied','Planned' -and $Quiet) { return }
    if ($kind -eq "Skipped") { $script:skips.Add($reason) }
    Write-Host "$kind - $reason"
}

function Finish {
    Write-Host "Copied $($counts.Copied), planned $($counts.Planned), skipped $($counts.Skipped), failed $($counts.Failed)"
    if ($counts.Failed) { exit 1 }
    exit 0
}

function Assert-Name([string]$name) {
    if (!$name -or $name -in '.','..' -or
        $name -match '[\\/:*?"<>|\x00-\x1f]|[. ]$|^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)') {
        throw "Unsafe Windows name [$name]"
    }
}

function Get-Attributes($path) {
    try { [IO.File]::GetAttributes($path) }
    catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return $null }
}

function Assert-Local($attributes, $path) {
    # ReparsePoint, Offline, RecallOnOpen and RecallOnDataAccess
    if ([int]$attributes -band 0x441400) { throw "Link or cloud placeholder at $path" }
    if ([int]$attributes -band 0x4000) { throw "Encrypted file or directory at $path" }
}

function Get-Root([string]$path) {
    if (!$path) { throw 'Missing path' }
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    if ($separator -eq '\' -and $full -notmatch '^[a-z]:\\') { throw 'Use a local drive' }
    $dir = [IO.DirectoryInfo]::new($full)
    while ($dir) {
        $attr = Get-Attributes $dir.FullName
        Assert-Local $attr $dir.FullName
        if (!($attr -band [IO.FileAttributes]::Directory)) { throw "Missing directory $dir" }
        $dir = $dir.Parent
    }
    [IO.Path]::GetFullPath($full).TrimEnd($separator) + $separator
}

function Assert-Separate($a, $b) {
    if ($a.StartsWith($b,[StringComparison]::OrdinalIgnoreCase) -or
        $b.StartsWith($a,[StringComparison]::OrdinalIgnoreCase)) { throw 'Overlapping paths' }
}

function Get-Profile($drive, $user) {
    if (!$user) {
        $user = Read-Host "Profile folder name (Enter for $env:USERNAME)"
        if (!$user) { $user = $env:USERNAME }
    }
    Assert-Name $user
    Get-Root "${drive}:\Users\$user"
}

# Inspect every component before descending, including missing destination parents.
function Resolve-Entry($root, $relative) {
    $path = $root
    $parts = $relative.Split('/')
    for ($i=0; $i -lt $parts.Length; $i++) {
        Assert-Name $parts[$i]
        $path = [IO.Path]::Combine($path,$parts[$i])
        $attr = Get-Attributes $path
        Assert-Local $attr $path
        if ($null -ne $attr -and $i -lt $parts.Length-1 -and !($attr -band 16)) {
            throw "Expected directory at $path"
        }
    }
    $path
}

function Get-Digest($path) {
    $stream = [IO.File]::OpenRead($path)
    try {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') }
        finally { $sha.Dispose() }
    } finally { $stream.Dispose() }
}

function Assert-Content($path, $entry) {
    if ([IO.FileInfo]::new($path).Length -ne $entry.Size -or
        (Get-Digest $path) -ne $entry.SHA256) { throw "Size or checksum mismatch at $path" }
}

function Get-SourceTime($source) {
    if ($source -is [IO.Compression.ZipArchiveEntry]) { return $source.LastWriteTime.UtcDateTime }
    [IO.File]::GetLastWriteTimeUtc($source)
}

function Write-Stream($source, $output) {
    if (!('ProfileTransfer' -as [type])) { Add-Type -Path "$PSScriptRoot/FileTransfer.cs" }
    $fromZip = $source -is [IO.Compression.ZipArchiveEntry]
    if ($fromZip) { $inputFile = $source.Open() }
    else { $inputFile = [IO.File]::OpenRead($source) }
    try {
        $sparse = !$fromZip -and $IsWindows -and ([IO.File]::GetAttributes($source) -band [IO.FileAttributes]::SparseFile)
        [ProfileTransfer]::Copy($inputFile,$output,$sparse)
        $output.Flush($true)
    } finally { $inputFile.Dispose() }
}

function Copy-Verified($source, $dest, $entry, $previous, [switch]$Restoring) {
    $parent = [IO.Path]::GetDirectoryName($dest)
    [void][IO.Directory]::CreateDirectory($parent)
    if ($Restoring) {
        # Identify this file's scratch copy even after an uncatchable process exit.
        $key = Get-ProfileId "$dest|$($entry.SHA256)"
        $temp = [IO.Path]::Combine($parent,".reinstall-$key.partial")
        if ($IsWindows -and !$script:restoreJournal) {
            if (!('ProfileTransfer' -as [type])) { Add-Type -Path "$PSScriptRoot/FileTransfer.cs" }
            $script:restoreJournal = [RestoreJournal]::new()
        }
        if ([IO.File]::Exists($temp)) {
            if ($IsWindows -and $script:restoreJournal.Discard($key,$temp,$true,$source)) {
                Write-Host "Removed interrupted copy verified by the restore journal: $temp"
            } else {
                Write-Host "Preserving unowned or changed file $temp. Using a new temporary name."
                $temp = [IO.Path]::Combine($parent,[IO.Path]::GetRandomFileName())
            }
        }
    } else {
        $temp = [IO.Path]::Combine($parent,[IO.Path]::GetRandomFileName())
    }
    $output = [IO.File]::Open($temp,'CreateNew','Write','None')
    try {
        try {
            if ($Restoring -and $IsWindows) { $script:restoreJournal.Track($key,$output) }
            $digest = Write-Stream $source $output
        } finally { $output.Dispose() }
        if (!$entry.SHA256) {
            # Fresh backup. The destination is new and gets read back after publishing.
            $entry.SHA256 = $digest
        } else {
            if ($entry.SHA256 -ne $digest) { throw "Source changed at $source" }
            Assert-Content $temp $entry
        }
        if ($source -is [IO.Compression.ZipArchiveEntry]) {
            [IO.File]::SetLastWriteTimeUtc($temp,(Get-SourceTime $source))
        } else {
            [IO.File]::SetLastWriteTimeUtc($temp,[IO.File]::GetLastWriteTimeUtc($source))
        }
        if ($Restoring -and $IsWindows -and $entry.PSObject.Properties['WindowsFlags']) {
            $flags = [int][IO.File]::GetAttributes($temp) -band (-bnot 3)
            [IO.File]::SetAttributes($temp,($flags -bor [int]$entry.WindowsFlags))
        }
        if ($previous) {
            Assert-Local (Get-Attributes $dest) $dest
            if ((Get-Digest $dest) -ne $previous) { throw "Destination changed at $dest" }
            $saved = "$dest.previous-$([guid]::NewGuid())"
            Write-Host "Replacing $dest and saving previous file at $saved"
            [IO.File]::Replace($temp,$dest,$saved)
        } else {
            [IO.File]::Move($temp,$dest)
        }
        Assert-Content $dest $entry
    } finally {
        if ([IO.File]::Exists($temp)) {
            if (!$Restoring) { [IO.File]::Delete($temp) }
            elseif (!$IsWindows -or !$script:restoreJournal.Discard($key,$temp,$false,$source)) {
                Write-Host "Preserving unverified temporary file $temp"
            }
        }
    }
}

# The same allowlist is applied to source enumeration and manifest entries.
function Get-Group($relative) {
    $top = $relative.Split('/')[0]
    if ($relative -match '^Documents/My Games(/|$)') { return 'GameConfigs' }
    if ($top -in $folders) { return $top }
    switch -Regex ($relative) {
        '^\.ssh(/|$)' { return 'SSH' }
        '^\.(aws|docker|kube)(/|$)|^\.(gitconfig|gitignore_global|bashrc|zshrc|bash_profile|profile|vimrc|npmrc|yarnrc)$' { return 'Git' }
        '^AppData/Roaming/Code/User/(settings\.json$|keybindings\.json$|snippets(/|$))' { return 'VSCode' }
        '^AppData/Local/Packages/Microsoft\.WindowsTerminal[^/]*/LocalState/settings\.json$' { return 'Terminal' }
        '^AppData/(Local/Google/Chrome/User Data/Default/Bookmarks$|Roaming/Mozilla/Firefox/Profiles(/|$))' { return 'Browser' }
        '^AppData/Local/(Blizzard Entertainment|Activision|Epic|NVIDIA Corporation|Steam)(/|$)' { return 'GameConfigs' }
        '^AppData/Roaming/(Spotify|Discord|Slack|obs-studio|vlc)(/|$)' { return 'Roaming' }
    }
}

function Test-Sensitive($relative) {
    # Heuristic only. Arbitrary documents and configuration files can hold secrets.
    $stores = '^AppData/Roaming/(Mozilla|Slack|Discord|Spotify|obs-studio)(/|$)'
    $dotfiles = '^\.(gitconfig|bashrc|zshrc|bash_profile|profile)$'
    $names = '(^|/)(\.(ssh|aws|kube|docker|gnupg|azure|git-credentials|npmrc|yarnrc|env(\..*)?)|id_(rsa|dsa|ecdsa|ed25519).*|[^/]*(password|credential|secret|token|bitlocker|recovery[-_ ]?key|licen[cs]e|product[-_ ]?key|login data|logins\.json|authenticator|two[-_ ]?factor)[^/]*|[^/]+\.(pem|key|pfx|p12|kdbx|ppk))(/|$)'
    $relative -match $stores -or $relative -match $dotfiles -or $relative -match $names
}

# Bind a pre-wipe comparison to its source without putting the absolute path in the manifest.
function Get-ProfileId([string]$root) {
    if ($IsWindows) { $root = $root.ToUpperInvariant() }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($root))).Replace('-','') }
    finally { $sha.Dispose() }
}

function Test-SelectedFile($relative, $excludeDownloads) {
    $group = Get-Group $relative
    if (!$group -or ($excludeDownloads -and $group -eq 'Downloads')) { return $false }
    if ($group -eq 'GameConfigs' -and $relative -like 'AppData/*') {
        return $relative -match '\.(cfg|ini|json|xml)$'
    }
    return $true
}

function Initialize-StreamCheck {
    if (!('ProfileStreamCheck' -as [type])) { Add-Type -Path "$PSScriptRoot/FileTransfer.cs" }
}

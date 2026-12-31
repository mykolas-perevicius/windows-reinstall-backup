# Exercise registration parsing without touching any real hive, device or VM.
function Test-RegistrationFixture {
    . "$PSScriptRoot/../loss-inventory.ps1"
    function Open-RegistrationList($hive,$path) {
        $list = [pscustomobject]@{ Wsl=$path.EndsWith('Lxss') }
        $list | Add-Member ScriptMethod GetSubKeyNames { 'example' }
        $list | Add-Member ScriptMethod OpenSubKey {
            param($id,$write)
            if ($write) { throw 'Write requested' }
            $this
        }
        $list | Add-Member ScriptMethod GetValue {
            param($field,$fallback,$options)
            if ($this.Wsl -and $field -eq 'DistributionName') { return 'Demo distribution' }
            if (!$this.Wsl -and $field -eq 'DisplayName') { return 'Sample app & tools' }
            throw 'Unexpected field'
        }
        $list | Add-Member ScriptMethod Dispose {}
        $list
    }
    function Get-CimInstance($ClassName,$Property,$ErrorAction) {
        if ($ClassName -ne 'Win32_PnPSignedDriver' -or $Property -ne 'DeviceName') { throw 'Unexpected device query' }
        [pscustomobject]@{DeviceName='Sample device'; Other='HIDDEN-CANARY'}
    }
    Read-InstalledNames
    $html = New-LossPage
    foreach ($term in 'WSL distributions','Demo distribution','Sample app &amp; tools','Apps with unverified licences','Device drivers','Sample device') {
        if (!$html.Contains($term)) { throw "Missing registration result $term" }
    }
    if ($html -match 'HIDDEN-CANARY|Unavailable locations') { throw 'Unexpected system field or failed registration read' }
    Write-Host 'Passed - synthetic distribution, app and driver names only'
}

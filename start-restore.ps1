[CmdletBinding()]
param([string[]]$SearchRoot)
if ($PSVersionTable.PSVersion.Major -lt 7) {
    Write-Host 'Use PowerShell 7 (pwsh) to run this guide.'
    Write-Host 'RESTORE INCOMPLETE - keep your backup.'
    exit 1
}
$ErrorActionPreference = 'Stop'
try {
    & "$PSScriptRoot/restore.ps1" -Guided -SearchRoot $SearchRoot -Quiet
    exit $LASTEXITCODE
} catch {
    Write-Host $_.Exception.Message
    Write-Host 'RESTORE INCOMPLETE - keep your backup.'
    exit 1
}

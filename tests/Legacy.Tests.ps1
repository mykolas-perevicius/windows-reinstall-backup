# Reproduce the original bugs without running the Windows-only entry point.
Describe 'Original restore helper at c91fed5' {
    BeforeAll {
        $source = (git -C "$PSScriptRoot/.." show c91fed5:restore.ps1) -join "`n"
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($source,[ref]$null,[ref]$null)
        $helper = $ast.Find({param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Copy-SingleFile'},$true)
        . ([scriptblock]::Create($helper.Extent.Text))
        function Write-ColorOutput {}
    }
    It 'overwrites newer content without a prompt' {
        $a = "$TestDrive/old"
        $b = "$TestDrive/new"
        [IO.File]::WriteAllText($a,'old')
        [IO.File]::SetLastWriteTimeUtc($a,[datetime]'2001-01-01')
        [IO.File]::WriteAllText($b,'new')
        Copy-SingleFile $a $b demo
        [IO.File]::ReadAllText($b) | Should -Be old
    }
    It 'counts a failed copy as restored under Continue' {
        $ErrorActionPreference = 'Continue'
        $script:itemsRestored = 0
        [IO.File]::WriteAllText("$TestDrive/file",'demo')
        Copy-SingleFile "$TestDrive/file" "$TestDrive/file/child" demo 2>$null
        $script:itemsRestored | Should -Be 1
        [IO.File]::Exists("$TestDrive/file/child") | Should -BeFalse
    }
    It 'misses literal brackets' {
        [IO.File]::WriteAllText("$TestDrive/[a]",'demo')
        Copy-SingleFile "$TestDrive/[a]" "$TestDrive/out" demo -SkipIfNotExist
        [IO.File]::Exists("$TestDrive/out") | Should -BeFalse
    }
}

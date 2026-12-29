# Pause a disposable copy at a precise boundary and kill it from the parent.
# Only the barrier is inserted. Recovery and retry always run the real scripts.
function Stop-AtBoundary($name,$command,$options,$file,$anchor,$condition='$true') {
    $mirror = [IO.Directory]::CreateDirectory("$work\barrier-$name").FullName
    foreach ($source in [IO.Directory]::GetFiles($repo)) {
        if ([IO.Path]::GetExtension($source) -in '.cs','.ps1') {
            [IO.File]::Copy($source,"$mirror\$([IO.Path]::GetFileName($source))")
        }
    }
    $script = "$mirror\$file"
    $lines = [IO.File]::ReadAllLines($script)
    $index = @(for ($n=0; $n -lt $lines.Count; $n++) {
        if ($lines[$n].Trim() -ceq $anchor) { $n }
    })
    if ($name -eq "gate") { $index = @($index[-1]) }
    if ($index.Count -ne 1) { throw "Expected one anchor for $name in $file" }
    $signal = "$mirror\ready"
    if ($file -eq 'FileTransfer.cs') {
        $lines[$index[0]] = 'if (!sparse) { output.Write(buffer, 0, n); output.Flush(); if(input.Position < input.Length) { File.WriteAllText(@"' + $signal + '","partial"); System.Threading.Thread.Sleep(-1); } }'
    } else {
        $lines[$index[0]] += "`nif ($condition) { [IO.File]::WriteAllText('$signal','ready'); [Threading.Thread]::Sleep(-1) }"
    }
    [IO.File]::WriteAllLines($script,$lines)
    $start = [Diagnostics.ProcessStartInfo]::new((Get-Command pwsh.exe).Source)
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    foreach ($arg in @('-NoProfile','-File',"$mirror\$command.ps1") + $options) { $start.ArgumentList.Add($arg) }
    $child = [Diagnostics.Process]::Start($start)
    try {
        if ($command -eq 'restore' -and $options -notcontains '-AddMissing') { $child.StandardInput.WriteLine('y') }
        $end = [datetime]::UtcNow.AddSeconds(55)
        while (![IO.File]::Exists($signal)) {
            if ($child.HasExited -or [datetime]::UtcNow -gt $end) { throw "Did not reach $name" }
            Start-Sleep -Milliseconds 40
        }
        $child.Kill()
        $child.WaitForExit()
        Require ($child.ExitCode -ne 0) "Killed child at $name"
    } finally {
        if (!$child.HasExited) { $child.Kill() }
        $child.Dispose()
    }
}

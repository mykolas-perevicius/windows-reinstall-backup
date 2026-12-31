# A completed staging plan is renamed to Adding.lock before the first payload
# change. Removing that marker is the commit point. A separate open handle with
# no sharing excludes another publisher or recovery while either is active.
function Open-UpdateGate {
    $gatePath = Resolve-Entry $backup 'Update.guard'
    [IO.File]::Open($gatePath,'OpenOrCreate','ReadWrite','None')
}

function Get-UpdatePaths($batch, $item, $i) {
    if ($item.Metadata) {
        if ($item.Name -cnotin 'manifest.json','manifest.json.sha256') { throw 'Invalid metadata path' }
        $dest = Resolve-Entry $backup $item.Name
        $saved = Resolve-Entry $batch "metadata/$($item.Name)"
    } else {
        $dest = Resolve-Entry $payload $item.Name
        $saved = Resolve-Entry $batch "old/$($item.Name)"
    }
    @{ Destination=$dest; Saved=$saved; Temp=(Resolve-Entry $batch "new-$i") }
}

function Undo-Update {
    $marker = Resolve-Entry $backup 'Adding.lock'
    $plan = [IO.File]::ReadAllText($marker) | ConvertFrom-Json
    if ($plan.Batch -cnotmatch '^Previous-[0-9a-f]{32}$' -or $plan.Actions.Count -lt 2) {
        throw 'Unrecognized update marker. Preserve this folder for manual recovery.'
    }
    $batch = Resolve-Entry $backup $plan.Batch
    Write-Host "Recovering interrupted top-up from $batch"
    # In reverse order, return each published file to its vacant staging slot.
    # A second interruption is safe because a populated slot is never undone twice.
    for ($i=$plan.Actions.Count-1; $i -ge 0; $i--) {
        $item = $plan.Actions[$i]
        $paths = Get-UpdatePaths $batch $item $i
        if ([IO.File]::Exists($paths.Temp)) { continue }
        if ((Get-Digest $paths.Destination) -ne $item.NewHash) {
            throw "Changed since interruption. Preserve $($item.Name) and $batch"
        }
        if ($item.OldHash) {
            if ((Get-Digest $paths.Saved) -ne $item.OldHash) { throw "Previous version damaged at $($item.Name)" }
            [IO.File]::Replace($paths.Saved,$paths.Destination,$paths.Temp)
        } else {
            [IO.File]::Move($paths.Destination,$paths.Temp)
        }
    }
    foreach ($relative in ($plan.Folders | Sort-Object Length -Descending)) {
        $dir = Resolve-Entry $payload $relative
        if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir,$false) }
    }
    [IO.File]::Delete($marker)
    Write-Host 'Previous backup recovered. Verifying its contents.'
}

function Repair-InterruptedUpdate {
    $marker = Resolve-Entry $backup 'Adding.lock'
    if ($null -eq (Get-Attributes $marker)) { return }
    if ($WhatIfPreference -or ($Check -and !$AddMissing)) {
        throw 'Interrupted top-up. Run restore or repeat -AddMissing to recover before checking.'
    }
    $gate = Open-UpdateGate
    try {
        if ([IO.File]::Exists($marker)) { Undo-Update }
    } finally { $gate.Dispose() }
}

function Publish-TopUp($eligible) {
    $gate = Open-UpdateGate
    try {
        $marker = Resolve-Entry $backup 'Adding.lock'
        if ($null -ne (Get-Attributes $marker)) { throw 'Another update requires recovery' }
        $id = 'Previous-' + [guid]::NewGuid().ToString('N')
        $batch = $backup + $id
        [void][IO.Directory]::CreateDirectory($batch)
        $actions = [Collections.Generic.List[object]]::new()
        $foldersToCreate = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $list = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($entry in $entries) { $list.Add($entry.Path,$entry) }
        foreach ($miss in $eligible) {
            $relative = $miss.Path
            $source = Resolve-Entry $original $relative
            $destination = Resolve-Entry $payload $relative
            if ($miss.Candidate.Directory) {
                if (![IO.Directory]::Exists($source) -or $null -ne (Get-Attributes $destination)) {
                    throw "Folder changed during top-up at $relative"
                }
                [void]$foldersToCreate.Add($relative)
            } else {
                $staged = [IO.Path]::Combine($batch,"new-$($actions.Count)")
                Copy-Verified $source $staged $miss.Candidate $null
                $oldHash = if ($list.ContainsKey($relative)) { $list[$relative].SHA256 } else { '' }
                $actions.Add(@{ Name=$relative; Metadata=$false; OldHash=$oldHash; NewHash=$miss.Candidate.SHA256 })
            }
            $list[$relative] = $miss.Candidate
            $parent = [IO.Path]::GetDirectoryName($destination)
            while (![IO.Directory]::Exists($parent)) {
                [void]$foldersToCreate.Add([IO.Path]::GetRelativePath($payload,$parent).Replace($separator,'/'))
                $parent = [IO.Path]::GetDirectoryName($parent)
            }
        }
        $manifest = $inspection.Manifest
        $manifest.Entries = @($list.Values)
        $manifest | Add-Member -NotePropertyName UpdatedUtcTicks -NotePropertyValue ([datetime]::UtcNow.Ticks) -Force
        $json = ConvertTo-Json -Compress -Depth 6 -InputObject $manifest
        $newManifest = [IO.Path]::Combine($batch,"new-$($actions.Count)")
        [IO.File]::WriteAllText($newManifest,$json)
        if (![string]::Equals($json,[IO.File]::ReadAllText($newManifest))) { throw 'Manifest write failed' }
        $newSeal = Get-Digest $newManifest
        $actions.Add(@{ Name='manifest.json'; Metadata=$true; OldHash=$inspection.Seal; NewHash=$newSeal })
        $checksum = [IO.Path]::Combine($batch,"new-$($actions.Count)")
        [IO.File]::WriteAllText($checksum,$newSeal)
        $sealPath = Resolve-Entry $backup 'manifest.json.sha256'
        if ([IO.File]::ReadAllText($sealPath) -ne $inspection.Seal) { throw 'Backup changed during staging' }
        $actions.Add(@{ Name='manifest.json.sha256'; Metadata=$true; OldHash=(Get-Digest $sealPath); NewHash=(Get-Digest $checksum) })
        $plan = @{ Batch=$id; Actions=$actions.ToArray(); Folders=@($foldersToCreate) }
        $ready = [IO.Path]::Combine($batch,'pending.json')
        $encoded = ConvertTo-Json -Compress -InputObject $plan -Depth 5
        [IO.File]::WriteAllText($ready,$encoded)
        if (![string]::Equals($encoded,[IO.File]::ReadAllText($ready))) { throw 'Recovery plan write failed' }
        [IO.File]::Move($ready,$marker)
        try {
            foreach ($folder in ($foldersToCreate | Sort-Object Length)) {
                [void][IO.Directory]::CreateDirectory((Resolve-Entry $payload $folder))
            }
            for ($i=0; $i -lt $actions.Count; $i++) {
                $item = $actions[$i]
                $paths = Get-UpdatePaths $batch $item $i
                if ($item.OldHash) {
                    if ((Get-Digest $paths.Destination) -ne $item.OldHash) { throw "Backup changed at $($item.Name)" }
                    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($paths.Saved))
                    try { [IO.File]::Replace($paths.Temp,$paths.Destination,$paths.Saved) }
                    catch { throw "Replace failed for $($item.Name). $_" }
                } else {
                    [IO.File]::Move($paths.Temp,$paths.Destination)
                }
                if ((Get-Digest $paths.Destination) -ne $item.NewHash) { throw "Failed to verify $($item.Name)" }
            }
            [IO.File]::Delete($marker)
        } catch {
            Undo-Update
            throw
        }
        Write-Host "Added or updated $($eligible.Count) files. Previous versions in $batch. Existing ZIPs are unchanged."
    } finally { $gate.Dispose() }
}

# Windows reinstall backup

Copy selected files from a Windows profile to another drive. **Before wiping anything, review every skip, run restore with `-WhatIf`, and open some files from a trial restore.** Keep a second copy on a separate device. A successful run only covers the files selected.

## Run

Keep all four PowerShell files together. Both commands refuse Windows PowerShell 5.1. Close apps, pause sync and use PowerShell 7 on Windows. Check the actual disks and volume labels in Disk Management. Drive letters can change after reinstall, and two letters can belong to one disk.

```powershell
.\backup.ps1 -TargetDrive D -WhatIf
.\backup.ps1 -TargetDrive D
# Or copy an old E: profile to C:
.\backup.ps1 -SourceDrive E -TargetDrive C -Username OldUser -ExcludeDownloads -Compress

# Check the exact folder printed by backup, or its ZIP, before wiping.
.\restore.ps1 -Check -BackupPath 'D:\WindowsBackup_REPLACE_ME'
.\restore.ps1 -Check -BackupPath 'D:\WindowsBackup_REPLACE_ME.zip' -ReportPath 'C:\Trial\check.txt'

# Create the target account before restoring.
.\restore.ps1 -BackupPath 'D:\WindowsBackup_REPLACE_ME' -TargetUser NewUser -WhatIf
.\restore.ps1 -BackupPath 'D:\WindowsBackup_REPLACE_ME' -TargetUser NewUser -SelectiveRestore
```

**Read the check report.** `-Check` compares every recorded file with its expected size and checksum without restoring or extracting anything. It saves a short, private text report beside the backup. Use `-ReportPath` for a new file in a writable folder or `-WhatIf` for console output only. Existing reports are never replaced. The console lists all findings. Complete means all listed files match. Review skipped items separately. An interrupted backup without a finished file list cannot tell you exactly what is missing.

Run either script without arguments for prompts. Backup defaults to C: as source. Restore uses C:\Users. For a trial use `-ProfilePath` with an existing empty folder instead of a user name. Backup also accepts an existing `-DestinationPath` instead of a drive letter. Use separate local drives on Windows. `-Yes` skips only the initial confirmation. `-WhatIf` reads files without writing and cannot guarantee space or write permissions.

- Each run creates a unique folder. `Files` mirrors profile paths. `manifest.json` records relative names, byte sizes and SHA-256 hashes. Restore checks its checksum and all contents before writing, even for selective restores. Trust only your own backups. Anyone who changes both files can forge these checks.
- `-Compress` adds an unencrypted ZIP. Keep the folder. Extract to an empty directory and verify with restore before relying on the ZIP. **Legacy backups** lack a manifest. Keep them intact, copy needed files into an empty staging folder and compare manually. Automated restore refuses them.
- Use `-SkipConfigs`, `-SkipUserFiles` or the numbered menu. Identical files stay put. Every differing file, even an older one, needs an explicit **y**. Replacement saves its predecessor alongside it as `.previous-<id>`. Check available space for both copies.
- Read the per-path reasons and final counts. Exit 0 allows intentional skips. Exit 1 means stop and inspect the failure. Fix locks, permissions, long paths, storage or missing data, then retry. Completed restores remain in place after a later error. Never rely on a partial folder or archive.

## Coverage and privacy

Includes Documents, Desktop, Pictures, Videos, Music and Downloads (unless excluded), selected shell and Git files, VS Code settings and snippets, Terminal settings, default Chrome bookmarks, selected game configs and roaming apps. My Games is also selectable separately. Check redirected folders, other browser profiles and everything outside this list independently.

**Use private encrypted storage.** Common key and password filenames, SSH, AWS, Docker, Kubernetes, Firefox profiles and several app stores are skipped by default. Back them up securely elsewhere or explicitly use `-IncludeSensitive` on protected storage. Name filters miss embedded secrets. Paths, manifests and previous copies are private too. Review restored key permissions. Environment dumps, machine inventories and automatic extension installation were removed.

This copies file contents and modification times. New Windows backups also record hidden and read-only flags for restored files. It provides no live snapshot, ACL, alternate stream or hard-link preservation. Keep both trees idle and trusted. Selected junctions, symlinks, cloud placeholders and EFS files fail the run. Export ordinary local copies securely first. Verify cloud sync and recovery keys separately.

## Checks

With Git history, PowerShell 7 and Pester 5, run `Invoke-Pester ./tests -CI`. Linux tests use temporary profiles. The Windows recovery workflow uses a disposable NTFS virtual disk on GitHub-hosted Windows. Test your own OneDrive, encryption and permissions separately before relying on any backup.

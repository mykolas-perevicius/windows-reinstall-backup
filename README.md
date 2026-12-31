# Windows reinstall backup

[Print the one-page checklist](reinstall-checklist.pdf). Keep the scripts and `FileTransfer.cs` together. From their folder, open PowerShell 7 on Windows and run the appropriate guide.

```powershell
.\start-here.ps1       # Before reinstalling
.\start-restore.ps1    # After reinstalling
```

For backup, paste the full user folder and an existing folder on a different disk. Check the sizes, drive labels and paths. Type **COPY** to proceed or **CANCEL** to stop. The guide backs up the selected files and checks the resulting folder against the entire profile. It never asks for passwords or keys. The space estimate uses logical sizes even for sparse files and includes a storage allowance. Free space can still change.

Windows PowerShell 5.1 is unsupported. Close apps and pause sync. Check physical disks and drive letters in Disk Management. **Keep a second copy on a separate device and try restoring files before wiping anything.**

## What would I lose?

Run this before reinstalling. Choose an existing backup folder or ZIP and a **new** HTML file outside the backup. The page works offline. Keep it private because it names files, profiles and applications.

```powershell
.\what-would-i-lose.ps1 -BackupPath 'D:\WindowsBackup_REPLACE_ME' -ReportPath 'D:\missing.html'
```

The report scans local fixed disks and compares the signed-in profile with the backup inventory. Use `-ProfilePath` for a different profile. Use `-ScanRoot 'C:\Users','E:\Projects'` to limit the scan to specific folders including that profile. A limited scan omits registry and device queries.

- Only the report is written. The scanner reads the selected inventory and its checksum. It compares names, sizes and modification times without reading personal file contents. For ordinary missing profile files it briefly requests a read-only handle to detect sharing errors. It skips links and offline placeholders.
- Look for other profiles, browser and key stores, possible game saves, Outlook files, Docker and WSL storage and folders outside the profile. Whole-PC scans include program and system folders. Counts are per file path. Blocked folders have unknown contents.
- App, device and current-account distribution names are reminders. Registration lists cannot establish licence rights, working drivers or the contents of virtual disks. Same-size edits with unchanged timestamps can escape detection. The report gives no wipe verdict. Use the separate comparison below for byte verification.

## Back up and compare

```powershell
.\backup.ps1 -TargetDrive D -WhatIf
.\backup.ps1 -TargetDrive D
# Or read an old profile from E:
.\backup.ps1 -SourceDrive E -TargetDrive C -Username OldUser -ExcludeDownloads -Compress

# Use the exact backup folder printed by the script and the original profile folder.
$copy = 'D:\WindowsBackup_REPLACE_ME'
$original = 'C:\Users\Sample'
.\restore.ps1 -Check -BackupPath $copy -ProfilePath $original
.\restore.ps1 -AddMissing -BackupPath $copy -ProfilePath $original -WhatIf
.\restore.ps1 -AddMissing -BackupPath $copy -ProfilePath $original
```

**Read the last line.** With `-ProfilePath`, the check walks the whole original profile, including excluded folders. The report shows the ten largest and ten most recently modified misses, then groups all misses by reason. A blocked folder counts as one unknown location. Its contents cannot be counted. A newer timestamp alone is harmless when the bytes match.

- **NOT SAFE TO WIPE** means keep the originals. Any miss, uncertainty, inaccessible location or detected activity blocks clearance. A comparison exits 1 in these cases. Close apps, download offline files, resolve permissions and check again. Even intentional exclusions count.
- **SAFE TO WIPE** applies only to the compared profile's file contents while unchanged. The checker watches both trees, checks the files again and rechecks the disk assignments before issuing its verdict. Only Windows can give clearance. Linux profile checks always end unsafe, even if all recorded bytes match. This cannot cover other accounts, redirected data outside the profile, unsaved changes, future writes or a whole drive. Windows disk numbers cannot establish that virtual disks use independent hardware.
- Without `-ProfilePath`, `-Check` verifies only the inventory. Exit 0 then means the recorded contents match. It never gives wipe clearance. Older manifests without a source path fingerprint can be compared but cannot authorize a wipe or top-up. Make a fresh backup.

Reports are private text files beside the backup. Use `-ReportPath` for a new file outside both trees or `-WhatIf` for console output only. The check accepts a folder or ZIP.

## Add missing files

`-AddMissing` includes the comparison. It stages only eligible new or changed files, saves replaced versions in `Previous-*`, updates the manifest and checks again. Unchanged files are read for verification. **Existing ZIPs stay unchanged.** Top up the folder. Review the preview first, especially before adding either option below.

- `-IncludeSkipped` expands the selection to intentionally excluded files, including unselected applications and folders.
- `-IncludeSensitive` permits likely credentials on protected storage. Files in both categories require both switches. Name filters can miss secrets.

## After an interruption

Keep both disks and all previous versions intact. Close other copies of the scripts and repeat the command.

- Backup starts a new uniquely named folder. Ignore incomplete folders and `.zip.partial` files.
- Restore verifies the backup again and skips identical files. Windows records the volume, file ID and creation time of a temporary copy in a private temporary journal. Only a matching single-link file with matching partial contents can be discarded on retry. Unrecognized copies are preserved and reported. You may need to approve a conflict again.
- Top-up stages changes before switching files. An ordinary restore or repeated `-AddMissing` first rolls back an unfinished switch using `Adding.lock`. A check or preview alone leaves it untouched. Keep `Previous-*` folders private. They can contain staged data and earlier versions. Never remove the lock by hand. If recovery reports damage, preserve everything and make a fresh backup from the originals.

Process interruption tests cannot simulate power loss, media failure or corruption inside a filesystem operation.

## Restore

Create the new account and sign in once. Run `.\start-restore.ps1` from PowerShell 7. It searches ready drives, skips inaccessible locations and links, and verifies each backup before listing it. Scanning can take time. To narrow the search, use `.\start-restore.ps1 -SearchRoot 'F:\','G:\Archives'`.

1. Choose a verified backup number. Check the date, location, logical size and computer label. The label is a short fingerprint of the computer name shown at backup time. It can repeat on similarly named machines. Older backups display **unknown**. A newer backup may belong to a different machine.
2. Enter the new account's folder name under C:\Users or paste an existing full profile path. For a trial, choose an empty folder.
3. Type **ALL** or part of a file or folder name. Search treats brackets and other punctuation literally.
4. Choose a result by number. A number alone keeps differing files. To save their previous versions alongside them and replace only the conflicts shown for that choice, type the number followed by **REPLACE**. Type **CANCEL** at any question to stop.

The guide reads back the selected destination files and checks folders again. A missing or different file means an incomplete restore and exit 1. Success covers only the selected inventory. Check any items left out at backup time separately. The guide can read a verified ZIP directly.

For the original commands, extract ZIPs into an empty folder first.

```powershell
.\restore.ps1 -BackupPath $copy -TargetUser NewUser -WhatIf
.\restore.ps1 -BackupPath $copy -TargetUser NewUser -SelectiveRestore
```

For a trial, supply `-ProfilePath` with an existing empty folder instead of a user name. Without `-Check` or `-AddMissing`, this is the **destination**. Use `-SkipConfigs`, `-SkipUserFiles` or the menu. Identical files stay put. Replacing a different file requires an explicit **y** and saves a `.previous-<id>` file alongside it. `-Yes` skips the initial confirmation only. Exit 1 means inspect the failure. Earlier completed restores remain in place.

Backup and restore prompt for missing arguments. Backup defaults to C: as source and also accepts `-ProfilePath` and an existing `-DestinationPath` on another drive. Restore defaults to C:\Users. Recover older backups without manifests manually into a separate empty folder.

## Scope and privacy

Default coverage includes Documents, Desktop, Pictures, Videos, Music, Downloads and selected developer, browser, game and app settings. **Use private encrypted storage.** The folder, reports, previous versions and ZIP are unencrypted. Common key and password filenames, SSH, AWS, Docker, Kubernetes, Firefox profiles and several app stores are excluded by default.

Each run creates a fresh folder with `Files` and `manifest.json`. SHA-256 and byte counts detect corruption. Trust only your own backups because someone can rewrite both the inventory and its checksum. Copies preserve file contents, modification times and Windows hidden/read-only file flags. Named NTFS streams, junctions, ambiguous Windows names and offline files can block completion. Secure these separately. There is no live snapshot, ACL or hard-link preservation. Check cloud sync and recovery keys separately.

Run `Invoke-Pester ./tests -CI` with Git history, PowerShell 7 and Pester 5 on Linux. Windows Actions uses invented profiles and disposable NTFS virtual disks. The clearance workflow also runs on Linux. Its timing tests inject changes at specific points in disposable copies of the scripts. The interruption jobs pause test copies at specific operations and kill the child process. Unmodified scripts perform recovery. The Small and Sparse jobs log timings, logical size and NTFS file allocation under `MEASURE`. Large folders use up to two workers for fresh small-file backups. The Small job also runs the previous writer on the same machine and compares inventories. The generated tests use seeds 5000–5199. After an expected refusal they isolate the unsupported fixture and check a complete retry. Use `-Quiet` to suppress per-file success lines during large runs.

The isolated reversion workflow runs the four outside-review regressions on intact code and with one guard removed per disposable copy. Each job requires both the expected failing exit and its specific unsafe result. The original scripts in the checkout are unchanged.

# Synology Drive Unstuckerator

![Synology Drive Unstuckerator: a dark-blue arrow beside a light-blue D](Brand/banner.png)

Synology Drive Unstuckerator is a menu-bar utility for macOS. It watches folders you choose inside Synology Drive, records permanent File Provider upload failures, and can publish one verified retry copy of a file that Synology has stopped uploading. It also finds files that macOS emptied on this Mac while the NAS still has their contents, and restores them when you ask. And when Synology Drive deletes a large download while it's still running, it downloads the file again.

The name, mark, and colors are in [docs/brand.md](docs/brand.md).

This project is not affiliated with Synology Inc. Synology, Synology Drive, and related marks belong to their owners.

## What it does

Synology Drive's File Provider sometimes leaves a file in a permanent upload failure (`NSFileProviderErrorDomain`, code `-2005`). The file is on disk and marked downloaded, but Drive does not finish the upload. Finder's Retry is not one of the documented reset conditions.

Synology Drive Unstuckerator:

1. Walks each watched folder, including nested folders, and asks `fileproviderctl evaluate` about eligible files that changed recently.
2. Treats a file as needing attention only after two matching checks at least 60 seconds apart. A single `isUploading` flag is not treated as a failure.
3. Lets you press **Fix** on that file. Fix tries a same-volume clone (APFS copy-on-write), falling back to a full copy only when the disk-space plan allows it, compares the SHA-256 of the source and the staged copy, and publishes one sibling next to the original.
4. Waits until Synology reports that sibling uploaded and the upload error is gone. Fix checks quickly for about a minute; a longer upload keeps being checked in the background (every minute at first, backing off to every 10 minutes), so other files can be fixed meanwhile.
5. Revalidates both file versions and their SHA-256 digests before archiving the original and moving the verified sibling to the original name. Local placement and final-name upload acknowledgment are separate stages. The original remains retained until the final filename also reports uploaded. If Synology reports the final filename itself failed to upload, the file returns to **Attention** with **Check Final Name** and **Undo**; no further copy is made. **Check Upload** resumes the recorded sibling; changed files and interrupted filesystem operations go to **Recovery**. If the original was replaced by a newer version that uploads, and no copy from the repair is left, that review closes itself. If the file is edited, replaced, or removed after placement but before the final name is acknowledged, it goes to **Recovery** too: **Keep Current Original** keeps the current file and resumes monitoring, and the archived original stays retained. If you moved or deleted the original yourself, **Use Repair Copy** gives the verified copy its name, and **Close Repair** clears the notice without putting anything back.
6. Offers **Undo** for 6 hours after final-name upload acknowledgment, while the replacement remains unchanged. Undo refuses to displace a newer edit. Interrupted operations, legacy archives, and parked recovery copies stay outside automatic expiry; Activity → Retained Files shows them and offers Reveal in Finder and Export Copy. After Undo, the restored original is checked again like any other file.
7. Has a separate, opt-in **Git Sync** recovery for Synology's `locked/no permission` retry loop on the files Git makes read-only: objects, packs, and commit graphs. It verifies the exact Git file, temporarily adds owner write (`0444` → `0644`), waits for Synology to confirm the download, then restores `0444`. It never writes the file's contents and does not use the retry-copy/Undo pipeline.
8. Finds files that are **empty on this Mac but not on the NAS** and offers **Restore**. A new copy with the same contents takes the empty file's place, but only after Synology Drive has uploaded it and it has survived being cleared and downloaded again. See [Files that are empty on this Mac](#files-that-are-empty-on-this-mac).
9. Notices **downloads that Synology Drive deletes** while they are still running, and starts them again at a quiet moment. See [Downloads that Synology Drive deletes](#downloads-that-synology-drive-deletes).

Nothing is removed before Synology reports the replacement uploaded. The original is not overwritten in place.

Monitoring is automatic. **Fix** stays visible while a file is being checked, with an explanation when unavailable. Other upload errors Synology reports, such as being offline or the NAS being full, are shown on a file that is already tracked but are never repaired; a file already confirmed as stuck stays listed through them. Growing exports update one observation instead of producing duplicate queue rows. The default stability wait is five minutes after the last write. A file that only waited to settle and then uploaded normally leaves no row behind.

**Settings → Folders → Auto-fix new failures** opts in to repairing new failures one at a time after baseline review, the stability wait, and two confirmations at least 60 seconds apart. Auto-fix is off by default; existing baseline failures still require **Fix**. Auto-fix also skips any file last modified before the folder's setup review, and any file version that already had a repair operation, even under another name; those need **Fix**. Pause or disabling auto-fix blocks unpublished repairs; already published copies continue verification. A stopped attempt, automatic or manual, stays in **Attention** for review instead of being retried; **Check Again** reads Synology's status again, and a staged copy it kept is listed under **Retained Files** until it is closed there or a recovery choice is made. After launch, auto-fix waits until a scan finishes, so it never acts on saved results alone.

## Requirements

- macOS 15 or later. Native controls adapt to system appearance and accessibility settings.
- The Synology Drive client, with the folder available as a File Provider volume under `~/Library/CloudStorage` for upload repair. Git Sync works in classic sync folders, which Synology Drive keeps fully on the Mac, such as `/Volumes/1TB/Code`. It can't help in on-demand folders.
- Swift 6.2 or later and a macOS SDK supporting macOS 15 to build from source.

The app is a menu-bar item. It is not sandboxed and it is not distributed through the App Store. It does not phone home.

## Download

The current build is on the [releases page](https://github.com/michaelsantos00/synology-drive-unstuckerator/releases). It is an Apple silicon app for macOS 15 or later, ad-hoc signed, and not notarized.

1. Download the macOS zip from the releases page and open it.
2. Move `Synology Drive Unstuckerator.app` to your Applications folder.
3. The first time you open it, macOS blocks it because this build is ad-hoc signed and not notarized. Allow it once: open **System Settings > Privacy & Security**, scroll to the Security section, click **Open Anyway**, then confirm with **Open**. The older Control-click > Open shortcut no longer works on macOS 15 and later.

## Build and run the tests

```bash
swift test
```

If your checkout lives inside a synced folder (for example Synology Drive), the file attributes it adds break code signing of the build products. Build outside it:

```bash
swift test --scratch-path /private/tmp/unstuckerator-build
```

## Build a local app

```bash
scripts/package-app.sh
```

That builds a release binary, assembles `Synology Drive Unstuckerator.app` in `~/Applications`, ad-hoc signs it, and opens it. Pass another destination if you want the bundle somewhere else:

```bash
scripts/package-app.sh "$HOME/Desktop/Synology Drive Unstuckerator.app"
```

The first open after signing sometimes fails with a launch-services error. The script opens the app a second time.

Quit the menu-bar app from its menu → **Quit Synology Drive Unstuckerator**, or with:

```bash
osascript -e 'tell application "Synology Drive Unstuckerator" to quit'
```

Do not signal `fileproviderd`, `cloud-drive-eventd`, or any other Synology process. Those are not part of this app.

## Using it

1. The first time you open the app, a **Welcome** window explains where it lives and asks for a folder. **Choose Folder…** opens in your Synology Drive folder; folders outside `~/Library/CloudStorage` are refused, whether chosen or dragged in, because Synology Drive does not upload them. Video files are checked by default. If you only want Git Sync, or no folder yet, choose **Not Now**; the window doesn't open by itself again. Opening the app again while it runs shows **Activity** (or **Welcome** if nothing is set up yet).
2. To add more folders, open **Settings → Folders** and click **+**, or drag a folder onto the list. Existing folders and their rules are preserved. Nested folders are included automatically; duplicate and overlapping selections are rejected. **−** stops watching the selected folder while keeping its files and recovery history; add a replacement before removing the last folder.
3. Choose **All file types** for each folder to inspect design files (including `.psb` and `.af`), images, documents, and files without extensions, or keep selected types (video, archives, PDF, and any extra extensions). Your selections are preserved when you switch back. Hidden files, empty files, temporary and lock files, conflict copies, and the app's retry copies stay excluded. Folder packages are not opened by discovery. Set how long a file must stop changing before it is checked. **All file types** changes type coverage; discovery still uses the last 7 days and rechecks older known failures. If auto-fix is on for the folder, it applies to all checked types. Broader coverage can take longer to scan.
4. Press **Apply Rules**. Monitoring and auto-fix choices save immediately; file types and rules show an unapplied indicator until applied. Switching folders offers to discard unapplied edits.
5. Click the menu-bar icon. The menu shows the state, up to five files that need attention, and **Checking**, **Repairing**, and **Recent** submenus with their counts. Each file is a submenu with its status and actions such as **Fix**, **Undo Replacement**, and **Reveal in Finder**. A small badge on the icon shows when monitoring is paused or a folder cannot be read. **Scan Now** discovers eligible files modified in the last 7 days and rechecks older known failures. To check an older file that was never found, use **Check File…** in the Activity toolbar; a failure still needs its second check a minute later. Files younger than the stability wait are listed and checked again later. They are not dropped silently. Scheduled scans skip files Synology reported uploaded within the last hour; **Scan Now** checks everything again. If folders inside a watched folder cannot be read, the scan entry in Activity says how many items were missed. If Synology Drive stops answering status checks, the scan stops early and tries again at the next pass instead of marking files unreadable. After the Mac wakes, the next check waits briefly for Synology Drive to reconnect.
6. **Fix** runs only for the file on that row. **Undo** restores an original that is still inside the 6-hour window. Click a file to open it in **Activity**.
7. **Activity** lists files by queue (Needs Attention, Checking, Repairing, Recent), retained files for recovery, files that are empty on this Mac, and history (All Activity, Found at Setup, Earlier Versions, Ignored, Errors). **Found at Setup** shows its count and offers **Mark Setup as Reviewed** while a folder's setup is unreviewed. Select a file to see what happened, what happens next, its copies, and its history in the inspector. Right-click a file for **Reveal in Finder**, **Copy Diagnostic**, **Ignore This Version**, and **Mark as Resolved**. Search filters the current list.
8. **More (…) → Clear Unprotected History…** clears local findings and activity. Active repairs, operation records, Undo access, ignored files, and files found at setup are kept.

Use **Settings → General** for opening at login, notifications, monitoring, auto-fix, and the disk warning threshold (20 GiB or more). macOS may ask you to approve the login item. Clicking a notification opens that file in Activity; each file keeps its latest notification in Notification Center. Use **Diagnostics** for privacy (saved across launches), report export, and a shortcut to the app's data folder.

## Git Sync permission recovery

Synology Drive can repeatedly fail to replace a Git object, pack, or commit graph because Git creates those files read-only (`0444`). This is a classic sync permission loop, not the File Provider `-2005` condition that **Fix** handles.

1. Open **Settings → Git Sync** and turn on **Repair Git permission loops**. Choose how much of your folder tree to cover. The folder can be on an external drive, but it must be one Synology Drive keeps fully on this Mac. The folders under `~/Library/CloudStorage` sync on demand: macOS's File Provider handles them, and the error Git Sync looks for isn't reported there. Settings says so on each chosen folder where Git Sync can't help.
   - **Add Folders…** covers all current and future repositories under each folder. Select several folders together in the picker or drop them from Finder on the **Add Folders…** row. For example, add your Code folder once to cover every project cloned beneath it.
   - **Find Repositories…** scans a directory you choose. Search the relative paths, select the repositories you want, then click **Add Selected**. Each selection covers that repository’s own Git objects and those of its submodules. Other repositories nested in it can be selected separately. The scan identifies working directories with a local `.git/objects` store and skips symbolic links and the `.git` pointer files of submodules and linked worktrees, whose objects are stored in the main repository.
2. The app watches Synology Drive's active `daemon.log` for repeated `locked/no permission` errors on one exact path. A single error is not enough to act.
3. Before changing anything, it checks that the path is under an authorized Git folder, is one of the files Git itself makes read-only in `.git/objects` (or in a submodule's store under `.git/modules`), is a user-owned regular file with mode `0444`, and passes a Git integrity check. Loose objects are inflated and checked against their object ID. Packs, their index, reverse-index, mtime, and bitmap files, and commit graphs are checked against their format and checksums. Git gives two small text files no checksum, `commit-graph-chain` and `.promisor`, so only their structure is checked.
4. The app writes a recovery record, then adds only owner write (`0444` → `0644`). It never writes, moves, renames, or copies the file. One repair runs at a time.
5. It waits for Synology to confirm the download. On completion it restores `0444`, verifies the Git file, and records the result in Activity. On timeout or failure it restores the original mode and reports the path. A mode changed independently is not overwritten.
6. If the app quits or crashes between those steps, its next launch restores any still-pending mode from the recovery record. Quitting normally restores active changes before exit. If the drive is offline, restoration resumes when the folder returns.

Git recovery is off by default. It runs while the app is running; enable **Open at Login** in General if you want it to cover unattended syncs. It does not run a launchd helper, use `sudo`, change Synology's databases, or exclude `.git` from sync. Keep using normal Git practice: let Synology finish syncing a repository before working in that same repository on another Mac.

## Files that are empty on this Mac

For some files in on-demand folders, macOS has a size of 0 bytes on record although Synology Drive has the right one. Nothing shows at first. When macOS later removes such a file's contents to free up space and downloads them again, the file comes back empty. The file on the NAS is not affected. Downloading it again does not help, and contents written back into the same file do not last, because macOS keeps the wrong size. Only a new copy gets a new record.

**Leave an empty file alone until it is restored.** Saving into it or deleting it would change the file on the NAS too.

1. Once an hour, and with **Scan Now**, the app looks for files of 0 bytes in all watched folders and compares them with Synology Drive's own records on this Mac. A file is listed when Synology Drive has contents on record for it, the modification date is unchanged, and the file has stayed that way for a minute. A file you emptied yourself has a newer date and is not listed. The search downloads nothing and does not contact the NAS.
2. A notification and the menu say how many files there are. **Activity → Empty on This Mac** lists them, with **Restore** for each file, **Restore All**, and **Ignore** in a file's menu. No restore starts by itself, with auto-fix on either.
3. **Restore** takes the contents from an identical file in the same synced folder, or from the shared folder on the NAS if it is connected in Finder. Otherwise choose **Restore from a Copy…** and pick a file, for example from a backup.
4. The contents go into the file's folder as a new copy with a temporary `.__requeued-` name, and Synology Drive uploads it. Its content hash must be the one Synology Drive has on record for the original, or nothing is replaced.
5. macOS sometimes gets the new copy's size wrong as well, and nothing shows it. So the app has macOS clear the copy and download it again, and compares the SHA-256. If the contents are gone, it starts over with another copy, up to three times. When macOS refuses to clear the copy, as it does for files that are kept downloaded, only its contents are compared.
6. Only then does the copy take the empty file's place, with its dates, permissions, and Finder tags. If the file here or on the NAS changed in the meantime, nothing is replaced. **Cancel** or quitting before that removes the copy and leaves everything as it was. After a crash, the next launch finishes or undoes the restore. If a newer version was saved on the NAS by then, that one keeps the name and the restored contents stay beside it. A copy that someone edited, moved, or has open in an app that can save to it is never deleted: it stays where it is, and Activity says so. If an app still has the old, empty file open, that file is kept until the app closes it, and other restores wait. Anything saved to it is kept beside the restored file.

Limits:

- A file with the wrong size on record looks like any other until macOS empties it. The app cannot find it earlier.
- Synology Drive sees the restored file as a new one, so older versions of it may no longer be listed with it.
- A restore needs free space for two copies of the file plus the 20 GiB reserve.
- Folders that macOS shows only as placeholders are skipped, because looking inside would download them. Folders the app is not allowed to read cannot be checked either, and the list says so.

## Downloads that Synology Drive deletes

Synology Drive keeps a download in a folder for temporary files until it is complete. It empties that folder each time one of its background tasks ends, and again 30 seconds after the task began. A download that is running at that moment loses its file. All on-demand folders share the one for temporary files, so a task for one of them can delete the downloads of another. Synology Drive only notices when everything has arrived: the file stays online-only, and macOS shows no error. The larger the file, the more likely this is. Nothing happens to the file on the NAS. This was seen with Synology Drive 4.0 (17894).

1. In watched folders, the app notices within a few seconds when a download of 50 MB or more has lost its file. It doesn't matter who started it.
2. It stops that download, because the rest would be transferred for nothing.
3. It waits at least 40 seconds, and then for a moment when none of Synology Drive's background tasks began or ended in the last half minute. If there is no such moment for 10 minutes, it goes ahead anyway.
4. It asks macOS for the file again. If that download is lost as well, it waits longer before the next one. After 10 failed downloads it stops and says so.

The menu shows the files that are downloaded again. **Don’t Download Again** there calls it off, and so does stopping the download in Finder. Activity records the lost download and how it ended. An app that was waiting for the file gets an error when the lost download is stopped, just as it would at the end; open the file again once it is here.

Turn this off in **Settings → General → Retry downloads that Synology Drive deletes**. It is also off while monitoring is paused. Downloads that fail for another reason, such as a lost connection, are left to macOS.

## Where data lives

All of this is outside the synced folder:

| Path | Contents |
| --- | --- |
| `~/Library/Application Support/Synology Drive Unstuckerator/Store` | Local finding history |
| `~/Library/Application Support/Synology Drive Unstuckerator/Staging` | Copies being prepared for publication |
| `~/Library/Application Support/Synology Drive Unstuckerator/Undo` | Verified originals with a 6-hour Undo window; unresolved recovery copies retained until reviewed |
| `~/Library/Application Support/Synology Drive Unstuckerator/Journals` | Durable JSON operation records, plus per-path process locks |
| `~/Library/Application Support/Synology Drive Unstuckerator/GitRecovery` | Git recovery settings and durable permission-change records |
| `~/Library/Application Support/Synology Drive Unstuckerator/EmptiedFiles` | Ignored empty files, the record and working copy of a restore in progress, and short-lived copies of Synology Drive's records |

Activity keeps routine scan entries for 7 days and other entries for 180 days. Operation records and retained files are not affected by that limit.

The first launch under this name moves a folder left behind by an earlier name, `Unstuckerator` or `Synology Drive Monitor`, if that folder is still there. Removing the app does not remove the folder. Delete `~/Library/Application Support/Synology Drive Unstuckerator` yourself when you want the history and the undo cache gone. Do that only after you no longer need Undo.

## Safety limits

- The only File Provider command the tool runs is `/usr/bin/fileproviderctl evaluate`. It does not run `fileproviderctl repair`.
- Git Sync does not use a shell or a Git subprocess. Its only mutation is a checked `0444` → `0644` permission grant on an authorized, integrity-checked file in a `.git` object store, followed by restoration of `0444`. The record is durable before the change, and launch/quit recovery restores interruptions.
- Restoring an empty file asks macOS to clear two kinds of file only: the new copy it just uploaded, and a restored file that was online-only before. Synology Drive's databases are never opened or changed; the app reads short-lived private copies of them.
- Exit code 0 from `evaluate` is not treated as "healthy". The parser requires one complete `fileproviderItems` dictionary and fails closed on output it does not understand.
- A fix refuses to publish on insufficient free space. When the same-volume clone check passes, the required headroom is the configured reserve (20 GiB by default, floored at 1 GiB), because a clone does not need a second full copy of the bytes. Otherwise it requires at least the greater of twice the file size and the file size plus reserve. Cross-volume staging is blocked.
- The source and the staged copy are both SHA-256 hashed and compared before publication. This is not a checksum of the file on the NAS. A hash mismatch or a failed move stops the attempt and leaves the staged file in place for inspection, listed under **Retained Files** until **Keep Current Original** (or **Retain Staged Copy and Close…** on that repair's row) moves it into retained storage; a cross-volume stage is blocked before staging begins. Undo removes the record of the archive it restored, so Retained Files lists only copies that still exist.
- To notice a deleted download, the app asks macOS which files Synology Drive's File Provider processes have open, and how far macOS says its downloads are. Before it starts one again, it reads in the system log whether one of their background tasks just began or ended. It doesn't open Synology Drive's temporary files and doesn't send anything to those processes.
- This repository must not be added as a watched root. It is source code, not a Drive library.

The current hardening work, migration behavior, and remaining acceptance checks are in [docs/hardening.md](docs/hardening.md).

More detail is in [docs/safety.md](docs/safety.md) and [docs/architecture.md](docs/architecture.md).

## License

Source is published under the [PolyForm Noncommercial License 1.0.0](LICENSE.md). That is a **source-available** license, not an OSI-approved open source license, because it does not permit commercial use.

You may use, study, modify, and share this software for noncommercial purposes, including personal use, research, hobby projects, and use by schools, charities, public research organizations, and government institutions.

You may not use it for commercial gain. That includes selling it, hosting it as a paid service, or bundling it into a product you charge for. There is no separate commercial license.

Required Notice: Copyright Michael Santos (https://github.com/digitalinksol)

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md).

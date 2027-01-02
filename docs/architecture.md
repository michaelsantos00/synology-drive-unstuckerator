# Architecture

Synology Drive Unstuckerator is a Swift package with three products. The installed app is `Synology Drive Unstuckerator.app`.

| Product | Role |
| --- | --- |
| `DriveMonitorCore` | Parsing, confirmation, watching, persistence, and the fix pipeline. No SwiftUI. |
| `DriveMonitorUI` | Menu-bar UI, settings, notifications, and the manual Fix action. Sources live in `App/`. |
| `Unstuckerator` | Build target for the launcher in `AppLauncher/`. The packaged executable is named Synology Drive Unstuckerator. |

The minimum system is macOS 15. Swift 6 language mode is on for every target. There are no third-party dependencies.

## Pipeline

```
FSEvents + periodic reconcile
        │
        ▼
Candidate rules (extension, age, ignored names)
        │
        ▼
fileproviderctl evaluate  →  FileProviderParser
        │
        ▼
ConfirmationPolicy (two checks, 60 seconds, same inode/size/mtime)
        │
        ▼
SwiftData store (findings, activity, watched roots)
        │
        ▼
Manual Fix or opted-in automatic dispatch
   plan → stage outside CloudStorage → hash → publish sibling → poll
        │
        ▼
RetryFinalizer, only after isUploaded and no upload error
   archive original to Undo/ → rename sibling to the original name
        │
        ▼
Final-name provider acknowledgment → arm 6-hour Undo retention
```

Git permission recovery is a separate pipeline. It watches the classic Synology Drive
`daemon.log`, recognizes repeated permission failures on exact Git object-store paths, verifies
the file, records the original mode, grants owner write, waits for a post-grant Synology success,
and restores the mode. It does not create `FindingSnapshot` rows or use the retry/Undo pipeline.

```
Synology daemon.log → bounded tail + strict line parser
        │
        ▼
Repeated same-path permission errors (2 within 60 seconds)
        │
        ▼
Authorized Git root + exact path/file/checksum checks
        │
        ▼
Durable GitRecovery record → 0444 → 0644
        │
        ▼
Synology success for that path (or timeout/quit) → restore 0444
```

Restoring files that are empty on this Mac is a third pipeline. It has its own store and never starts by itself.

```
Hourly search or Scan Now: files of 0 bytes in watched on-demand folders
        │
        ▼
Synology's record of the same item (private clone): has a size and a hash, same date
        │
        ▼
Still so after 60 seconds, and evaluate reports the item uploaded  →  listed in Activity
        │
        ▼
Restore: contents from an identical file, the mounted share, or a chosen copy
   stage outside CloudStorage → publish sibling → uploaded, same hash at Synology
        │
        ▼
Clear the sibling, download it again, compare SHA-256 (up to three siblings)
        │
        ▼
No app is writing to the file; the sibling, the file, and Synology's record are unchanged
        │
        ▼
Set the empty file aside → sibling takes its name → Synology records the name
        │
        ▼
No app can save to the old file anymore → delete it → result in Activity → forget the record
```

The last step also finishes or undoes a restore after a crash. It can run any number of times.

Downloading again what Synology Drive deleted is a fourth pipeline. It keeps nothing on disk.

```
Every 3 seconds: does a Synology File Provider process have a file open for writing that isn't one of its records?
        │  still there at the next look, in the synced folder of a watched folder
        ▼
Listen for macOS's download progress at every folder there with online-only files of 50 MB or more
        │
        ▼
Every second: match each reported download to the open file that is as large as what has arrived
        │
        ├─ the download ends and the file is here  →  done, nothing to say
        ├─ someone cancels it  →  forget the file
        ▼
Two looks in a row: the open file has no name anymore (or: everything arrived, but the file isn't here 20 seconds later)
        │
        ▼
Cancel the download → wait 40 seconds or more → wait until Synology Drive's background tasks are quiet
        │
        ▼
Ask macOS for the file again, up to 10 failed downloads → result in Activity
```

## Modules

- `FileProvider/` parses NeXT-style `evaluate` text and the aggregate dump summary. The parser never repairs a file.
- `Validation/` decides which names are eligible, which extensions the user enabled, and when two observations confirm a failure.
- `Monitoring/` owns FSEvents, a cancellable, batched recursive metadata walk, follow-up timers for files that are still too new, and the only production `Process` that may launch `fileproviderctl`.
- `Persistence/` is a SwiftData repository. Finding identity tolerates about a second of modification-date rounding.
- `Requeue/` plans an attempt, clones or copies, hashes, polls, finalizes, and stores the undo archive.
- `GitRecovery/` tails and parses Synology's classic sync daemon log, validates the paths and checksums of Git's read-only files, journals temporary permission changes, and restores the exact original mode. It has its own settings, journal folder, and UI scope; it never uses `FindingSnapshot`, `RequeueJournal`, or retry siblings. `GitFolderCoverage` tells whether Synology's classic engine syncs a chosen folder at all.
- `Synology/` reads what Synology Drive has on record on this Mac, always from private clones of its SQLite files: the list of synced folders and, for on-demand folders, each file's size, date, and content hash.
- `EmptiedFiles/` finds files that are empty here but not on the NAS, and restores them. `EmptiedFileService` is the actor that searches and queues, `EmptiedFileRestorer` does one restore and cleans up after it, `EmptiedFileStore` saves choices and the one restore in progress for every running copy of the app, and `EmptiedFileSystem` is everything it asks of macOS. Its records are separate from the upload repairs' so that an earlier build can still read those.
- `Downloads/` notices downloads that Synology Drive deletes while they are running, and starts them again. `InterruptedDownloadService` is the actor that decides, `SynologyTransferProbe` sees what Synology Drive is writing by the files its processes have open, `DownloadReports` receives the progress macOS publishes for downloads, and `DownloadSystem` is everything the service asks of macOS. macOS delivers progress only to those who listen at the file or at the folder it is directly in, so the service searches the watched folders first. It does that only once a download it doesn't know runs for longer than a few seconds.

`AutomaticRepairCoordinator` owns version dispatch and transient preflight cooldown policy. Durable operation records enforce committed ownership across launches. The session runs bounded follow-up for final filename acknowledgment even while new monitoring/repair dispatch is paused.

The UI reads snapshots from the repository. It does not parse `fileproviderctl` output itself.

## Menu-bar app

`LSUIElement` is set, so the running app stays in the menu bar instead of taking a Dock tile. The bundle still has an application icon. That icon is what Finder shows and what Welcome uses at the top. The menu-bar glyph is a separate template drawing of a D with a check, so it follows the menu bar's light or dark style. A small badge is drawn into that template when monitoring is paused or a folder or provider cannot be read; the attention count is shown as text beside it.

Scenes:

- `MenuBarExtra` (menu style): a native menu with the state, notices, up to five files that need attention, and Checking, Repairing, and Recent submenus with their counts, then Scan Now, Pause, Activity, Settings, and Quit. Each file is a submenu with its status and actions; Show Details opens it in Activity. Menus neither wrap nor truncate, so `MenuText` shortens long names and splits notices into lines. Clear History uses an app-modal alert, because the menu has no window for a sheet.
- `Window` "Activity": a sidebar of queues, Retained Files, Empty on This Mac, and history; a sortable `Table` of files or an event log; and an inspector with the selected file's explanation, copies, recovery choices, history, and technical details. Search filters the current list.
- `Window` "Welcome": first-run setup. It opens at launch while nothing is set up, neither a watched folder nor Git Sync, until it is closed once. Closing it doesn't count while the app quits, before the saved folders are loaded, or once a folder was chosen, even one that couldn't be used or saved. Choosing a folder also takes an earlier decision back. Otherwise it opens only from the menu's **Choose Folder…**, when the app is opened again while it runs with nothing set up, and at launch when the saved folders can't be loaded, because it shows the error. Choosing a folder then loads everything saved again before the folder joins the list, because saving replaces the whole list. Choosing one of the saved folders brings all of them back.
- `Settings`: General, Folders (a list with + and −, drag to add, and a per-folder editor), Git Sync (a separate opt-in scope and recovery status), and Diagnostics.

Activity and Welcome are not restored at login. The menu-bar label is the only view alive from launch, so it hands its `openWindow` action to `AppModel`; requests made earlier are delivered when it appears. Notification clicks and reopening the app route through the same path. File states use one vocabulary (`StatusPresentation.swift`): a symbol and a label for every state, never color alone.

Store updates fetch changed paths and bounded recent event pages. Journal lookups cache decoded records against fresh file identity metadata; mutations always reload the full inventory. Journal, manifest, and restore I/O in the session callbacks runs off the main actor. Saved offline roots are retried during reconciliation and FSEvents gap/root-change flags request a rescan. Path-only rules run before the per-path lease, so ineligible files never take a lock, and neither do files a scheduled scan has nothing to do for; a lease removes its lock file on release. A row that was only checked again, with the same result, is saved at most once an hour; the time of a confirmed upload is always saved. In between, `FindingRepository` keeps the check in memory and includes it in what it returns. It never saves such a check afterwards: by then the path's lease is gone, and another running copy of the app could have changed the row. Command admission waits briefly for a free slot. Repeat verification checks reuse a digest confirmed in the same process when a file's identity, including change time, is unchanged. Activity keeps scan entries for 7 days and other entries for 180 days.

Each check records whether it wrote to the store, and the UI refreshes only when it did; a healthy file with no row costs one provider command and nothing else. Scheduled scans skip versions Synology reported uploaded within the last hour (same path, inode, size, and modification time); Scan Now, file events, follow-ups, and targeted checks always ask Synology. A row created only for the stability wait is removed when that version reports uploaded. Three provider command failures in a row stop a scan with one Activity entry (a blocked scheduled pass is logged once per reason), and a file with no failure on record gets no "Could not read" row from a background check. A confirmed failure keeps its confirmations through paused, offline, missing, or unfinished readings. Rows that only waited to settle are removed when their file uploads normally, disappears, or becomes ineligible. Directory entries the scan cannot read are counted in the scan entry. Wake waits 45 seconds and then requests an ordinary background pass. Check File… evaluates one chosen file as a targeted check, regardless of its age.

## Tests

`swift test` covers the parser against a captured `evaluate` transcript, confirmation (including "do not demote an actionable finding"), the planner, the executor with a fake command runner, the finalizer, and the undo archive. Git recovery tests use temporary Git object-store files and synthetic daemon logs: permission transactions, checksum rejection, timeout restoration, launch recovery, and log rotation-adjacent parsing. Restore tests run against `SynologyStandIn`: real files in a temporary folder, SQLite files laid out like Synology's, and a File Provider that follows files by inode and can have the wrong size on record. Download tests let time pass one second at a time in a stand-in for macOS and Synology Drive. Tests do not talk to a live File Provider or Synology Drive.

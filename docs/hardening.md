# Repair hardening

This implements the first tranche from the September 29 review. It has not been verified against live Synology uploads or NAS-side Undo behavior.

## Guarantees enforced locally

- A repair commits the source path, inode, size, modification time, and SHA-256. It records the staged/retry digest and identity separately. Resume never substitutes today's original for the committed version.
- Publication intent is saved before the move. The actual published identity is saved afterward. A storage error stops further filesystem side effects.
- Provider evaluation is bracketed by retry-version checks. An upload response with a mismatched document size or changed retry cannot authorize finalization. Both files are hashed again under file coordination before archive/replacement.
- Moves use same-volume `renamex_np` with `RENAME_EXCL`; an occupied destination is never overwritten. Interruptions around archive/rename require explicit recovery review.
- One path lease covers monitoring, repair, and Undo, including suspension points. Production leases also use an advisory file lock shared by app instances. Pending operation records block new Fix operations after relaunch. Scan and Clear history preserve operation ownership.
- Evaluation errors after publication leave the operation published with a verification error. Upload acknowledgement is not Fixed. Success follows verified final placement and a saved completed record.
- Undo validates both the archived bytes and the current occupant. Changed or unknown occupants are retained in place. Parked copies have separate manifests and no automatic expiry. Purge checks the current replacement and archive digests again; uncertainty retains the archive.

File coordination protects against cooperating writers. Arbitrary processes that bypass coordination can still race filesystem operations; these checks are not a filesystem snapshot or proof of NAS durability.

## Recovery and migration

Operation records are independent of the findings store. Startup loads recovery evidence before attempting watched roots. Incomplete pre-publication and archive/rename phases become Recovery; the app does not automatically finish a rename simply because the original is absent. A complete published record can be verified again using Check upload.

Recovery Details offers explicit choices for what is at the original path now. With a file there: keep the current original. With an empty path: restore the verified archived original, give the verified repair copy the original's name, or close the repair because the original was moved or deleted. Remaining retry/staged payloads are moved into retained recovery storage, never deleted; completion of the user's choice releases operation ownership. A choice that leaves a file at the path creates a fresh observing row with no retry path. Closing without the original turns the row into Moved or deleted history, and the operation keeps no copy of it, so relaunch cannot bring it back. The closed operation keeps the old evidence, so the same unchanged file can be confirmed and repaired again. A changed-occupant Undo refusal performs no moves and leaves the completed operation and original expiry intact. Unknown/corrupt journal files remain visible in Recovery and block mutations, while readable history and monitoring continue.

Older pending retries lack digests and acknowledgements bound to a version. They go to Recovery without publishing another copy. Legacy Undo manifests are retained but cannot automatically displace an occupied path. Legacy Fixed rows with distinct original/retry paths are migrated to Recovery. Existing valid completed records and recovery/Undo finding IDs survive Clear history.

Activity → Recovery exposes archive size, retention, file locations, and export. Manage retained files deliberately in Finder after examining/exporting them. The app does not automatically expire unresolved unique payloads. The free-space gate uses the filesystem's available capacity, which already includes retained storage; displayed file sizes are logical sizes and may exceed APFS physical usage.

## Interface changes

- Compact Attention / Checking / Repairing / Recent groups with stable filename order.
- Watched folder, last successful scan, and seven-day discovery coverage in the header.
- Reachable searchable Activity and file Details, and Recovery locations even when the source path is absent.
- Truthful publication/verification/finalization state, without invented upload percentages.
- Clear history and Quit in the secondary menu. Cached Undo availability avoids scanning manifests in every rendered row.

## Growing exports and opt-in auto-fix

Unconfirmed observations with the same path and inode now update as an export grows. Confirmed versions and repair evidence retain their identities. Each scan retires obsolete observations before the stability wait, including duplicates saved by earlier builds. Old snapshots remain in history; media files are not deduplicated or deleted. Follow-up checks are coalesced by path. Store-change notifications run after releasing the scan lease so an automatic repair can acquire it.

Fix remains visible while unavailable and the queue shows its block reason. Settings includes a persisted, off-by-default auto-fix option; the menu shows its state. Automatic repairs run one at a time, only for opted-in roots with acknowledged baselines and newly actionable versions with two confirmations and no previous attempt or repair evidence. The executor independently checks those conditions and the live provider, writer, source-version, storage, and integrity gates. Permission is checked again after hashing before publication. Pause/disable retains an unpublished staged copy for explicit recovery; an already published operation continues verification. Existing baseline failures and interrupted retries require manual action. Startup uses the complete session callback set, including automatic repair.

## Verification and remaining work

`swift test --scratch-path /private/tmp/unstuckerator-hardening-build` runs the core suite and app integration tests. File fixtures use temporary directories; SwiftData is in memory or explicitly redirected. Tests do not open the production support store or run `fileproviderctl`.

Moves flush through a read-only file descriptor, so read-only originals and clones can still be renamed. For new operations, expiry is armed only after final-name acknowledgment. An expiry-setting failure is a retention warning, not a reversal to Recovery. Invalid recovery choices leave the existing phase unchanged.

The first implementation review identified recovery dead ends, lock ordering, busy-scan propagation, metadata-only changes, corrupt records, and upgrade gaps; these were addressed with explicit recovery choices and additional regressions.

Regression coverage includes changed-source resume, same-length retry modification, acknowledgement/version mismatch, polling failure, journal checkpoint failures, failed rename, pending repair scans, Reset ownership, legacy retries, Undo with a newer edit, expiry, unavailable-root history, post-Undo repairs, explicit recovery resolution, busy-scan continuation, metadata-only changes, corrupt-journal inventory, and transient expiry errors.

The September 30 pass adds strict complete parsing and explicit repair flags, atomic root replacement, hydrated per-folder editors, durable automatic permission revocation, pause preservation/restoration, older known-failure reconciliation, FSEvents gap handling, saved offline-root recovery, bounded command admission/output/deadlines, incremental path queries, event paging, journal decode caching, background cancellable archive export, final-name acknowledgment, and native compact menu/Activity/Details views. Timed-out children retain their admission slot until exit; they are not signaled. Production performance profiling and healthy-result caching remain measurement-driven follow-up opportunities. Live disposable-file Synology checks (including Undo's effect on the NAS), full VoiceOver/keyboard acceptance, and large-queue usability are separate release acceptance steps.

## Review notes

Two independent reviews examined the implementation. Their concrete recovery, locking, scan, migration, read-only-file, hash, and expiry findings were addressed and regression-tested. The final fixes were verified locally; the reviews did not run tests or verify Synology.

One conservative policy remains intentional: a changed original modification time requires recovery review even if its bytes might be unchanged. The original commitment is not silently refreshed. One review recommended accepting a timestamp-only change after hashing; this implementation keeps the approved stricter source-version rule and provides explicit recovery with renewed observation. Change-time-only provider metadata updates are handled separately without rejecting matching bytes.

## October 1 review

A second pass audited the engine, the repair pipeline, concurrency, and the interface. Ten findings were reproduced in scratch experiments before changes. No path was found that deletes or overwrites the user's file.

Fixed, each with a regression test:

- Auto-fix could pick up a version the user had not cleared for it once its finding row was recreated: Clear History erased ignored and setup rows, a rename created a new row, and Keep Current Original reset the attempt count. Auto-fix now also requires the file's modification time to be after the setup review and no operation record for the same inode, size, and modification time under any name. Clear History keeps ignored and setup rows.
- A moved or deleted watched file became a permanent "cannot read" block that was logged again on every reconcile and set the app's status to an error. It now becomes history once. An offline watched folder changes nothing.
- A metadata-only change (change time) during staging was reported as a hash mismatch and used the version's attempt. Staging now compares inode, size, and modification time, as finalization already did; the bytes are proven by the hashes.
- After Undo, the restored original kept a resolved row with repair evidence, so it was no longer monitored and Fix was disabled. Undo now records a fresh observation, as Keep Current Original does. That version still cannot be fixed automatically again.
- A startup scan that lost a race (a settings change, another scan) paused monitoring for the session. Monitoring now continues; auto-fix waits until a scan finishes in the session instead.
- Background verification checked the two most recently updated operations every minute, so a third could starve, and it logged an activity row on every pass. It now rotates, backs off from 1 to 10 minutes while nothing changes, and logs only changes.
- Every file event took the per-path lease before the path rules, so temporary and ineligible files left a lock file each and triggered a store refresh. Path rules now run first.
- Activity grew without limit (a scan row every 5 minutes). Scan rows now age out after 7 days and other rows after 180 days.
- Notifications re-announced every saved failure and every past repair at each launch. They now announce changes only.
- Journal, manifest, and restore I/O in the session callbacks ran on the main actor. It now runs on the concurrent pool. Engine hooks are installed before restore begins.
- Accessibility: notices read as text rather than unlabeled groups; Scan Now and Stop are one button so focus survives; scan completion, setup success, and new errors are announced while the app is in use; buttons repeated per row name their file; menu rows expose their context-menu actions; colored small text became tinted icons beside plain text.

Second round, also with regression tests:

- A readable upload error other than `-2005` (offline, storage full, sign-in) was treated as unreadable output: the row became "Could not read", the app status turned to an error, and a Fix in progress stopped polling. It is now its own classification, reported on the row, never actionable, and waited out while verifying a retry.
- A permanent failure on the final filename showed the file as placed (Recent). The operation now records it, the file returns to Attention with Check Final Name and Undo, and a notification says so. No further copy is made.
- The four-slot command cap failed immediately, so a burst of file events marked files "Could not read". A check now waits up to 15 seconds for a slot. The same check already running still fails at once.
- Each background verification re-read the original and the retry in full. A repeated check now reuses a digest confirmed in this process when the file's full identity, including change time, is unchanged. Publication, acknowledgment, and finalization still read the bytes.
- Lock files were never removed. A lease now removes its file on release, and a new holder confirms the path still names the file it locked. Unheld files left by earlier builds are removed at launch.
- Errors from event-driven checks were kept in a field nothing read. They are now recorded in Activity.
- Acknowledging a folder's setup review saved a copy of the whole folder read before an `await`, so rules applied meanwhile could be overwritten. Only the review date is written now.
- A store snapshot read before a repair started could put the row back to its pre-repair state and announce the failure again. Rows with a repair in progress keep their live state until the repair reports.

An independent review of this round found no path that lets a repair proceed when it should not and no way to wedge a repair. Its findings were fixed: Undo is offered as soon as background verification archives an original; a retry that keeps reporting another upload error hands off to the background checks after a minute instead of holding the repair for an hour, and the message clears when the error does; a final-name failure keeps its explanation through a check that cannot finish and is cleared only by a healthy upload state; while a repair, Undo, or recovery runs, its row changes only through that operation; and rows with another upload error are no longer described as confirming the stuck-upload failure.

Third round, from three independent reviews (functionality, efficiency, effectiveness, UI and UX), with regression tests:

- Editing the placed replacement before the final name was acknowledged left the path owned forever: the digest could never match, Undo correctly refused the newer edit, and recovery choices were hidden. The operation now goes to Recovery, where Keep Current Original releases it.
- Undo left the consumed archive's record behind, so Retained Files showed a "missing" file after every Undo. The emptied record is removed after the restore is verified.
- A repair that stopped before publication was made fixable again by the next background scan, and its Recovery entry could not be cleared. The stopped state now holds until Check Again or a recovery choice; a stop that left no staged copy is not listed for review, and one that did offers Keep Current Original.
- Dragging a folder onto Settings skipped the CloudStorage check that the folder panel applied. Every way of adding a folder now uses the same check.
- An offline or paused reading demoted a confirmed failure to Checking and cleared its confirmations, contrary to the rule above; it then re-alerted when confirmed again. Confirmed failures now stay listed through those readings.
- Upload error domains containing `-` or `_` were reported as uninterpretable.
- A manual Fix held the one-at-a-time gate for up to an hour while a large upload finished. It now checks for about a minute and hands off to the background checks. A background check that finds a Fix already checking the file no longer backs off.
- Every saved file left a row: Checking during the stability wait, then Recent ("fixed") after a normal upload. Those rows are removed, and Recent lists only files that were failing or repaired.
- Each file check fetched the whole findings table and refreshed the UI even when nothing changed. It now fetches one path and refreshes only after a write. Scheduled scans reuse an uploaded result for an hour instead of relaunching `fileproviderctl` for every recent healthy file every five minutes.
- A slow or stuck Synology Drive turned healthy files into "Could not read" alerts and logged an error per file per scan. Background checks of files with no failure on record stay quiet, three failures in a row stop the scan, and a file blocked for the same reason is logged once.
- Wake ran a full manual scan at once, often reading "offline" for everything and colliding with the overdue scheduled scan ("A scan is already running"). Wake now waits, then runs a background pass; Scan Now waits for a running scan instead of failing.
- Scans that could not read some folders reported success. The scan entry now says how many items were missed.
- Files stuck for more than seven days could not be found. Activity → Check File… checks one file of any age.
- Notifications all used one identifier, so each replaced the last in Notification Center. Each file now keeps its own latest notification.
- Round-2 review of these fixes found and fixed: a crash when Synology reported "sync paused" for an untracked file (a `where` clause applied only to the last pattern of a `case`); missing-item readings and failed status checks still demoting confirmed failures; edits that keep size and modification time going unnoticed after placement; closing a stopped repair after Check Again overwriting the current row or being refused because of a newer repair; rows for files saved and removed within the stability wait staying in Earlier Versions; and a blocked scheduled pass being logged every five minutes instead of once per reason.
- Round-3 review found and fixed: relaunch wrote a stopped repair's saved row back over a row that Check Again, Ignore, or a later check had moved on (and over rows whose stop made no copy at all); a folder or link placed at the original path after placement was never sent to Recovery; a stopped repair could not be closed from the inspector once its original was gone; and a stopped repair's row for a deleted file stayed in Attention instead of becoming history.
- Round-4 review found and fixed: a crash between saving a stop and updating its row could leave the row in Preparing for good once relaunch stopped rewriting stopped repairs (relaunch now repairs rows still shown in progress); an older stopped attempt hid a newer repair's retry and archive in the inspector and could be resolved in its place (choices now act on an interrupted operation, else the newest; an older stop is closed from its own row in Retained Files with Retain Staged Copy and Close…); a stop could not be closed while its row still showed it but the original was gone; Restore was offered while a folder occupied the original path; and finalizer errors had no readable text.
- Round-5 review found and fixed: on a row whose later repair succeeded, a staged copy left by an earlier stopped attempt made the inspector offer Keep Current Original, which closed the successful repair and removed its Undo. The inspector now offers only Retain Staged Copy and Close… for that copy, and recovery refuses to resolve a completed or closed operation.
- Path redaction was not saved across launches; the disk warning could not be set below 100 GiB; the Undo wording changed while another repair ran; Retained Files search ignored unreadable operation records; the menu rows' status icons were read aloud by name; Found at Setup could only be marked reviewed from Settings; and Welcome's Settings button opened the wrong tab.

## Files that turn up empty

A project on an on-demand folder had 27 files of 0 bytes whose NAS copies were intact. What was found on a live system, on December 30:

- For each of them macOS's File Provider had a size of 0 on record, while Synology's record had the right size and hash. The bytes were lost only when macOS cleared the file and downloaded it again. Low disk space probably made macOS clear them, but the wrong size is what emptied them.
- Downloading them again left them empty (4 files tried). Writing the contents back into the same item did not last: files looped between uploading and downloading, or failed with `-2005`.
- A new item with the same contents, swapped in for the old one, lasted. All 27 files were restored this way and are identical to the NAS copies by SHA-256.
- A new item's record can be wrong too. It happened to a few of this app's own repaired files, and to none of about 22 copies made by hand. Neither `evaluate` nor the size on disk shows it, which is why a restore clears its copy and downloads it again before the swap.
- Files that still have their contents can have the wrong size on record. The app cannot see this: only macOS's own File Provider database shows it, and reading that needs Full Disk Access.

Verified live, read-only: the search went through three on-demand folders with about 3 million files and listed two, both empty here with contents on record at Synology. It took 0.7 to 61 seconds a folder. An app without Full Disk Access can read Synology's records. Asking under file coordination to delete an online-only file does not download it (one file tried, not deleted), so removing a cleared copy stays quick.

Not verified live: `EmptiedFileRestorer` itself. Its steps match the ones done by hand, and its tests run against a stand-in, but the wrong size cannot be produced on demand. Renaming or removing a file while macOS has it cleared was not tried either; that happens only when a restore is canceled during its last check.

An ordinary repair does not clear and download its copy, so it can still leave a file with the wrong size on record. If macOS later empties that file, it is found and offered for restore.

A first review found, before the first release:

- Cleanup told its own copy by size and date. An edit that kept both would have been deleted, and after a crash an edited or shortened copy could have taken the file's place while the checked contents were thrown away. A copy is now deleted or placed only after its contents were compared again.
- The last look at Synology's record came before the question whether an app is writing to the file. A version saved on the NAS in between would have been replaced. It now comes last.
- The clearing at the end, for files that were online-only before, did not make sure that the file was still the restored one.
- One folder without permission inside a watched one counted as checked, and Ignore choices in it were forgotten.
- After Use Repair Copy, auto-fix could repair the same file again if the copy's date had changed since it was made.
- Found while fixing these: a recovery that was interrupted itself could have deleted the file it had just put back; what an app saved to the old file right after the swap was deleted; a missing parent folder, or contents that were changed before the record of a finished recovery could be removed, blocked every further restore; and nothing said that an interrupted restore could not be finished.

A second review found that the fixes for the first and the fifth of these were incomplete, and three more problems:

- Between the comparison and the deletion of a copy, an app could still put its own file at that path, or have the copy open and save to it. The deletion now looks once more, under file coordination, whether it is exactly the file that was checked, and a copy that is open for writing stays.
- The old, empty file was deleted while an app could still have it open. Anything saved to it later was lost. It is now kept until no app has it open for writing.
- When cleaning up was interrupted right after it moved such saved work beside the file, nothing told the user about it. The place is now on record first, and results are told before the record is removed.
- Finishing an interrupted restore did not take the per-path lease, so it could run beside an upload repair of the same file.
- A crash right after Use Repair Copy moved the copy left auto-fix without its identity. That is now saved before the move.
- Found while fixing these: a second running copy of the app could overwrite the restore record or clean up after a restore the first was still working on, and the menu said "No stuck uploads found" while files waited for a restore that could not be finished.

A third review found that one of these fixes was still incomplete, and two more problems:

- Whether an app has a copy open was asked before the deletion waited for its turn. An app that coordinates its work with others and went first could open the copy in between, and whatever it saved after that was lost. It is now asked when it is the deletion's turn.
- After a crash between the two moves of the swap, the restored contents got the file's name back even when Synology's record already showed a newer version under it. They would have replaced that version on the NAS. They now stay beside it.
- When a result could not be saved in Activity, as on a full disk, the restore's record was removed all the same. Then nothing said anymore where an app's saved work had been put. The record now stays until the result is saved.
- Found while fixing these: a copy that was moved during its upload, for example because its folder was renamed, stayed there without a word; and a restore gave up when the Mac woke from sleep, because its time limits were dates.

A fourth review found that two of these fixes were incomplete:

- A newer version on the NAS was not recognized when it was empty. The restored contents still took the name of a file someone had emptied on purpose. Any other version now keeps it.
- When a copy had been moved and another file had its old name by then, only that file was reported, not where the copy is. Both are now reported.

A fifth review found one gap left in the second of these. For a file in a folder this app has no permission for, macOS does not say where it is, and the app took that for a deleted one. Such a copy is now reported as well, without its folder. A cleanup during which the synced folder goes missing now waits for it, because macOS cannot be asked about the copy then either.

Found afterwards, in macOS's resource reports about the installed version: comparing or exporting a file kept all of its contents in memory, so a repair or restore needed as much memory as the file is large. Each block is now released before the next one is read.

Also from those reports: the app could write more to disk than the 2 GB a day macOS considers normal. Every scheduled scan wrote and removed a lock file for each recent file, thousands of them every five minutes, and saved every row it had only checked again. A scan now takes the lock only for a file that needs a check, and saves a row whose result is the same once an hour.

In first use, a restore failed at its last step after the upload, because the question whether an app has the file open got no answer within five seconds while the NAS was busy. The app now waits longer for that answer and asks again for up to half an hour, and does the same when Synology Drive's records are busy.

Welcome opened at every launch on a Mac that uses only Git Sync, because **Not Now** closed the window without being remembered.

When something saved could not be read or updated at launch, for example on a full disk, the app ran without its folders and Welcome asked for one. The chosen folder then replaced the saved list, so the others were gone with their settings. The app now loads everything again before it adds the folder, and changes nothing if that fails. History that cannot be read no longer keeps the app from watching. Welcome said "Watching" even when monitoring was paused or could not start. It now says that monitoring is paused, and why.

Found while reviewing these changes: when an answer about a file could not be read, the check put back the file's state from before the question, and with it undid an Ignore or Mark Resolved clicked in the meantime. The file was tracked again, and Auto-fix could have repaired it. The app now looks for such a decision before it saves. Also, a stuck upload whose file is not on this Mac got the same Activity entry at every scan. It now gets one.

The tests were checked by removing one safety check at a time. One of 188 removals stays unnoticed. It needs an edit in the middle of a read.

## Left as is, by policy

A timed-out `fileproviderctl` or `lsof` child keeps its slot until it exits and is not signaled. With waiting admission, other checks are delayed rather than failed, but four hung children still hold every slot.

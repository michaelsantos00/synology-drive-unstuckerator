# Safety rules

These rules are part of the product. They are not suggestions.

## The user's file

- Do not delete, overwrite, or rename the failed original until `fileproviderctl evaluate` reports the published sibling `isUploaded` and reports no upload error.
- When that report arrives, move the original into the undo cache. Do not copy it and leave the original in place, and do not delete it with no cache entry.
- The original stays retained without automatic expiry until the final filename also reports uploaded. The 6-hour Undo window starts after that acknowledgment. Restore moves the current file aside inside the cache and moves the original back to its previous path.
- Publish from a finished file staged outside `~/Library/CloudStorage`. Do not stream bytes directly into the Drive folder.
- Prefer an APFS clone on the same volume. Fall back to a full copy only when the clone fails and a copy is still allowed.
- SHA-256 the source bytes and the staged bytes before publication, and compare them. This is not a checksum of the published sibling or of the NAS copy. On mismatch, stop and keep the staged file for inspection.
- Publication, upload acknowledgment, and finalization always read the bytes. A repeated verification check may reuse a digest confirmed earlier in the same process only when the file's full identity, including change time, is unchanged. The kernel moves change time on every write and a writer cannot set it.
- If Synology reports the final filename itself failed to upload, no further copy is made. The replacement stays in place, the original stays archived without expiry, and the file needs a decision (Check Final Name or Undo).
- One published sibling uses the suffix `.__requeued-<yyyyMMdd-HHmmss>` so it cannot be mistaken for the original.
- Automatic repair is off by default and needs explicit opt-in after setup review. A committed source version gets one retry; Check Upload resumes that retry. A preflight deferred before any copy may be checked again. Interrupted operations require explicit recovery.
- Automatic repair never starts on a version whose modification time is before the folder's setup review, or on a version (same inode, size, and modification time, under any name) that already has an operation record. Finding rows can be recreated by Clear History or a rename; these checks use the file and the durable operation records instead. Manual Fix is unaffected.
- After launch, automatic repair waits until a scan finishes in that session. Saved findings alone never start a repair.
- Clear History keeps ignored rows and rows found at setup, so a cleared decision cannot turn into a new automatic candidate.

## What counts as a failure

- Require one complete `fileproviderItems` dictionary from `fileproviderctl evaluate`.
- `uploadingError` is a quoted string. The code `-2005` has to appear as `NSFileProviderErrorDomain` inside that string.
- Exit code 0 does not mean the file is healthy.
- Output the parser does not understand is incompatible and blocks repair. Duplicate safety fields, malformed values, oversized output, and incomplete lists are rejected.
- `isUploading = 1` is not a failure by itself.
- A readable upload error other than `-2005` (for example offline, storage full, or sign-in) is reported on the file and never actionable. It is not treated as unreadable output. An error next to `isUploaded = 1`, or `-2005` without `isUploaded = 0`, contradicts itself and stays incompatible.
- A permanent failure is actionable only when the file is downloaded, explicitly not excluded, and explicitly not paused. Missing repair safety flags stay blocked.
- Two observations at least 60 seconds apart must agree on inode, size, and modification time. A later observation must not demote a finding that is already actionable or waiting for review. An offline, paused, or missing reading, or a status check that cannot finish, keeps the finding and its confirmations; Fix reads the live provider state before any copy. Only uploading, not-uploaded, excluded, or uploaded readings change it.
- A repair that stopped before publication keeps its review state. Background scans and file events do not make it fixable again; only Check Again or a recovery choice does.
- A placed replacement that is edited, replaced, or removed before the final name is acknowledged goes to Recovery. Waiting could never succeed, and the path would stay owned. The archived original stays retained without expiry. Any write moves the file's change time, so an edit that keeps size and modification time is still compared by digest.
- A repair waiting in Recovery closes itself only when nothing is left to choose: neither its published nor its staged copy exists, nothing was archived, a file modified later than the original is at the path, and Synology reports that file uploaded. The local evidence is checked again after Synology answers. No file is changed, and monitoring of the path resumes. An older file at the path, a copy that remains or cannot be checked, or any other upload state keeps the review open.
- When the original is no longer at its path, Recovery offers two more choices. Neither changes a file the user moved elsewhere. **Use Repair Copy** needs an empty original path and a copy whose bytes match the original's recorded digest; it is checked before the choice is saved, again under file coordination, and after the move. The copy's identity is saved right before the move. **Close Repair** puts nothing at the path and moves remaining copies into retained storage. It is refused while the watched folder is unavailable, because an offline folder makes every file look moved.
- Automatic repair never starts on a repair copy that took the original's name in Recovery: it is the version that was already repaired once. This also holds after a crash during that choice.
- Closing a stopped repair whose row has since moved on (Check Again, a later repair) moves its staged copy into retained storage and leaves that row and any newer operation unchanged. Relaunch never writes a stopped repair's saved row over the current one; it lists the stop again only when the row is gone and a staged copy still waits for review.
- Files that already failed when monitoring started are `existingNeedsReview`. They are not auto-retried. The user can still press Fix.
- Ignore names containing `_segment_`, a `.__requeued-` token, conflict-copy names, and temporary suffixes.
- A file that is moved or deleted is not a provider failure. Its observation becomes history (Earlier Versions); ignored rows and rows with repair evidence are left as they are. If the whole watched folder is missing, nothing is changed.
- Known non-files (including folders and named pipes), empty files, hidden trees, and package contents are exclusions, not unreadable-file alerts. Event checks enforce the same exclusions as discovery and never follow symbolic links to update a target's finding. Existing unresolved observations for confirmed ineligible paths become history once, preserving decisions and repair evidence. Unknown or unreadable metadata and incompatible provider output still block verification.
- Dump output from `fileproviderctl dump` is aggregate and obfuscated. It must not choose a file to repair.

## Git permission recovery

- Git recovery is a separate, opt-in scope. It does not weaken the normal watched-root rule, discover hidden `.git` files for media monitoring, or allow a repository to become a watched upload-repair root.
- Adding a folder grants recursive coverage. Finding repositories is a read-only scan. Confirming a discovery selection grants recovery for each selected repository’s own object store and the stores of its submodules, which are inside the same `.git` folder. A nested clone requires its own selection unless a recursive folder covers it. Earlier folder settings keep their recursive coverage on upgrade.
- A log line is not authorization. The path must be under a Git folder the user added, have the exact name and place of a file Git makes read-only, resolve without symbolic links, and name a regular file owned by the current user. Those are loose objects, `pack-<hash>.(pack|idx|rev|mtimes|bitmap|promisor)`, `multi-pack-index-<hash>.bitmap`, `info/commit-graph`, and `info/commit-graphs/(graph-<hash>.graph|commit-graph-chain)`, in `.git/objects` or in `.git/modules/<name>/objects`.
- Only a mode-`0444` file is eligible. The app verifies its Git structure and checksum, writes a durable recovery record, rechecks identity, and then uses `fchmod` to add only owner write (`0444` → `0644`). It never writes the file's bytes, renames it, or creates a sibling.
- Loose objects are inflated and checked against their object ID. Packs, their companion files, and commit graphs are checked against their format and checksums. Git writes no checksum into `commit-graph-chain` and `.promisor` files, so those get a structure check only. A verification failure makes no permission change.
- Only one Git permission change is active at a time. Two recent failures for the same download are required. Event timestamps determine their age, including when the app rereads a log after launch.
- Completion must match the Synology session, path, and server event ID when available. For older logs, the app pairs a worker’s success with its reported session and download path. Missing success never counts as success. Timeout, failure, disabling the feature, removing the folder, and normal app quit all attempt restoration. The app never overwrites a mode that changed independently.
- Restoration checks the journaled file identity. If a confirmed download replaced the file, its Git contents must verify before its permissions are restored. When an external folder is offline, the app retains the record and retries restoration when the folder returns.
- A durable record is written before every `chmod`. Launch-time recovery restores any record left pending, including after a crash. If a post-change record cannot be saved, the app restores immediately.
- Git recovery never uses `sudo`, `chown`, ACL removal, immutable-flag changes, shell commands, Git subprocesses, Synology database edits, or signals to Synology processes. It runs only while the app is running; there is no privileged helper.

## Files that are empty on this Mac

- For some items macOS has a size of 0 on record while Synology has the right one. Such a file comes back with 0 bytes when macOS clears it and downloads it again. The NAS copy is unaffected, so the rules here protect two things: the file on the NAS, and anything saved here meanwhile.
- Finding is read-only. A file counts only when it has 0 bytes here, Synology's record of the same item has a size and a content hash, and both modification dates agree within 2 seconds. It has to stay that way for 60 seconds, and `evaluate` has to report that same item as uploaded. A file someone emptied on purpose has a newer date and never counts.
- The search downloads nothing. Its thread tells macOS to fail rather than download, and it skips folders that exist only as placeholders. It does not contact the NAS.
- A folder that cannot be read, a watched one or one inside it, is reported as unchecked, never as fine. Files already found there and the user's Ignore choices are kept. Everything else is still checked.
- No restore starts by itself. Automatic repair and its permission do not extend to these files.
- Never write contents into the emptied file. macOS keeps the wrong size, so the file is emptied again or stops uploading. Only a new item gets a new record.
- The contents come from a file Synology has on record with the same size and content hash, from the same path on the mounted share, or from a copy the user chooses. The server is read only after the user asks for a restore; the list of mounted shares is local.
- The contents are copied to a folder outside the synced one, read back, and published from there under a `.__requeued-<yyyyMMdd-HHmmss>` name. Nothing is replaced unless Synology's own hash of the uploaded copy equals the hash it has on record for the original.
- macOS can record the wrong size for the new copy as well, and neither `evaluate` nor the size on disk shows it. So the copy is cleared, downloaded again, and compared by SHA-256 before it replaces anything. When macOS refuses to clear the copy, as it does for a file that is kept downloaded, only the contents are compared.
- Ask macOS to clear only the copy this restore made, or a restored file that was online-only before, and make sure each time that it still is that file. Never clear any other file: it might have the wrong size on record too.
- Before the swap, no app may have the file open for writing. Then, under file coordination, the copy must be unchanged since its contents were compared, or they are compared again. Synology's record, the original's identity, and its size of 0 are checked last: an upload can take hours, and a newer version on the NAS must never be replaced. The empty file is moved out of the folder and the copy moved in; neither move overwrites anything.
- Each step is saved before it happens. After an interruption before the swap, the original is still in its place, and the copy is removed. Once the original has been set aside, its name goes to the restored contents, never back to the empty file, which macOS could send to the NAS. Those contents are compared by SHA-256 again first: the copy's, or the ones kept in the work folder when something happened to the copy. A cleanup that is interrupted itself continues from the same record.
- After such an interruption the restored contents take the name only if no other file has it here and Synology's record shows no other version under it. Someone may have saved one on the NAS in the meantime that is not in the folder yet, and an empty one may be just what they wanted. Otherwise the contents stay beside it, and that is reported. While the record cannot be read, the recovery waits. A version that Synology Drive on this Mac has not heard of yet cannot be seen.
- The restore's record is removed only after its result is saved in Activity. When that fails, as on a full disk, it is tried again every minute, and no other restore starts until then.
- Delete the copy only while it has the contents this restore gave it and no app has it open for writing. The contents are judged by SHA-256, or by Synology's hash when they are not on this Mac. An edit can keep a file's size and date, so those are never enough. Any other copy is left where it is and reported. A copy that was moved, alone or with its folder, is never deleted at its new place, only reported, even when macOS does not say where it is because this app has no permission for that folder. Nothing is said about one in the Trash or on another volume, where it is a new file. A file that has the copy's old name by then is reported as well.
- That deletion runs under file coordination and acts only on the recorded path. Whether an app has the copy open is asked only when it is the deletion's turn, because an app that went first may have opened it. After the answer, the file's full identity, including change time, must still be the one that was checked. What remains are programs that do not use file coordination: one could open the copy after macOS was asked about it, or put another file in its place in the instant after the last look.
- Delete the empty file only once no app has it open for writing, and only if it is still empty then. An app that opened it just before the swap can save to it for as long as it keeps it open. Until the app closes it, the list says so and no other restore starts. What was saved is moved beside the restored file and reported.
- Time limits count checks. A date set as a limit would pass while the Mac sleeps, and end a restore whose upload is fine.
- While the synced folder is unavailable, an interrupted restore waits, and no other starts. The list says so, and also when a restore cannot be finished for another reason. It is tried again every minute.
- A restore, its cleanup, an upload repair, and Undo take the same per-path lease, so two of them never work on one file. The leases and the restore record count for every running copy of the app: none cleans up a restore another one is still working on, or starts a second one beside it.

## Downloads that Synology Drive deletes

- Stop a download only when its file has no name anymore at two looks in a row. Synology Drive cannot finish such a download. Any other one is left alone, however slow it is.
- When two downloads are about equally far along and only one of them lost its file, wait until they can be told apart.
- Start a download again only if it was lost that way, or if everything arrived and the file still isn't here. A lost connection or a full disk is macOS's business.
- A download that someone cancels stays canceled, in Finder or from the menu, and also when the app started it.
- Ask for a file only while it is the same item (inode) in a watched folder and still online-only. This never changes a file, here or on the NAS.
- Wait at least 40 seconds before asking for a file again, and longer after each failure. The NAS turns down requests for the same file that follow each other within a few seconds. Stop after 10 failed downloads.
- Look only. The probe lists the open files of the user's own Synology File Provider processes. It does not open, link, move, or delete their temporary files, and it sends those processes nothing.
- Leave the copies of a restore alone. It asks for its own downloads again.

## Processes and commands

- The only File Provider command the app may run is `/usr/bin/fileproviderctl` with the arguments `evaluate` and one path. Arguments are passed as an array. Paths are never interpolated into a shell string.
- Do not run `fileproviderctl repair` or `fileproviderctl check`.
- Of the system log, read only whether a background task of Synology Drive's File Provider began or ended in the last 35 seconds, with `/usr/bin/log show` and a fixed filter. Only administrators may read it. Without an answer the app goes by time alone.
- Do not signal `fileproviderd`, `cloud-drive-eventd`, or any Synology process. `cloud-drive-eventd` is setuid root.
- Do not edit Synology's SQLite databases or File Provider caches.
- Do not open Synology's databases either: SQLite may write to a database it opens. Clone the database and its log on the same volume, make sure the database did not change meanwhile, read the clone, and delete it. This covers the file records and the list of synced folders, which Git Sync's settings also use.
- Do not add this source repository as a watched root.

## Disk space

- Refuse a publication on insufficient space. That check cannot be disabled.
- When the same-volume clone check passed, the required headroom is the reserve (20 GiB, floored at 1 GiB), because a clone does not need a second full copy of the bytes.
- Otherwise (no validated clone) require at least the greater of twice the source size and the source size plus the reserve.
- Cross-volume staging is blocked outright.
- Warn when free space is under 100 GiB. The warning does not by itself block a clone that passed the checks above.
- Restoring an empty file needs room for two copies plus the reserve: the working copy, and the new file that macOS downloads again during the check.

## Scope of a watched root

The path the user confirms is the top of the tree. Scans walk nested folders. Each folder can select extensions or opt into All file types, including extensionless files. Both discovery and event-driven checks use the same type rules. All file types retains exclusions for hidden, empty, temporary, lock, conflict, and retry files; discovery skips package descendants. The type choice is stored as a reserved `*` entry alongside the selected extensions, preserving existing folder records and selections without a store migration. It does not change automatic-repair permission or bypass stability and confirmation checks.

New discovery evaluates eligible files modified inside the seven-day window, including with All file types enabled. Already known unresolved files keep receiving follow-up outside that window. Files younger than the minimum stable age are listed and scheduled for a later check. They are not dropped with no trace.

## Controls and resource limits

Root configuration is replaced atomically. Each folder has its own editable rules and automatic repair permission. Applying settings preserves Pause; Pause is restored after relaunch. Disabling auto-fix writes a separate permission-revocation barrier before attempting configuration changes, so a store or engine failure cannot silently restore permission.

Provider and writer probes have caller deadlines, diagnostic size limits, and a shared admission cap. Timed-out children keep their slot until exit. The app does not signal them or Synology services. Writer-check errors and unknown modes block publication. Writer state is checked again immediately before publication.

Recovery export streams to a private temporary destination off the UI actor, checks its digest and source identity, and publishes without overwriting. Cancellation removes only the export's own temporary file. Missing or corrupt recovery records remain visible; unique retained payloads are not automatically deleted.

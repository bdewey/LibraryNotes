# Phase-one two-device release check

Use this procedure after the automated checks in the [phase-one plan](phase-one-library-implementation-plan.md#11-validation-and-release-gates). The operator needs a physical iPhone or iPad and a Catalyst Mac signed into the same **disposable test iCloud account**. Use test libraries only. Export each source library before changing files or accounts, record the app build and OS versions, and retain the exports until the checks pass. A simulator, a local merge fixture, and a successful local save cannot establish iCloud delivery or WidgetKit timing.

## Automated synchronization checks

```sh
swift test --package-path LibraryNotesCore --filter NoteStorageSynchronizationTests
xcodebuild -project LibraryNotes.xcodeproj -scheme "Dogeared Notes" \
  -destination 'platform=macOS,variant=Mac Catalyst' \
  -only-testing:CommonplaceBookAppTests/DocumentSynchronizationTests test
```

The shared storage suite checks independent creation, bidirectional convergence, replay without duplicates or changed note IDs, edits to different notes, deletion followed by replay of an older snapshot, and persistence across reopen. To run the same scenarios against a directory of text files, implement the test's `NoteReplica` adapter with snapshot delivery and reconciliation that completes before the next assertion. Same-note concurrent edits need a backend policy of their own. The existing `NoteSqliteStorageMergeTests` cover CRDT-specific behavior.

The app suite delivers a local snapshot through the open document's serialized reload path while the production notebook table and editor are subscribed. Its conflict test supplies divergent local snapshots at Dogeared's conflict-backup delegate and reloads them into the open document. It checks that both the incoming and in-memory backups reopen after a failed save. Apple's conflict-version creation, discovery, and resolution lifecycle still require device validation, along with iCloud delivery to an already-open library.

## Device scenarios

For each scenario, record the starting library files and representative note IDs, including a note in Trash, a quote, an asset, reading history, and study results. Afterward, reopen the selected library and exported copies on both devices and compare those records. Record whether iCloud produced a numbered sibling, an unresolved `NSFileVersion`, or neither; these are distinct representations.

| Scenario | Procedure | Required observation |
| --- | --- | --- |
| First-device setup and second-device adoption | Create a library with starter content on one device. Wait for `dogeared.libnotes` to appear and download on the other, then launch Dogeared there. | The second device adopts the canonical file; starter note IDs appear once and both devices use the same selected location. |
| Simultaneous setup and conflicts | With sync delayed on both devices, start setup from different test libraries. Reconnect. Inspect iCloud for `dogeared 2.libnotes` or another numbered sibling and inspect unresolved document versions. Import/recover each retained copy. | Neither source is lost, every distinct note ID remains present, and the original/numbered files remain available until the merged result is verified. Run separate reproductions if only one conflict representation appears. |
| Independent creation with both libraries open | Start with the same synced library open on both devices. Disconnect both, create a different note on each, and reconnect while the notebook lists are open. Record whether an unresolved version is created. | Both lists update in the open apps without a crash. Verify the two original note IDs and contents on each device, then save, close, and reopen both libraries and verify them again. |
| Offline edits and study | Open the shared library on both devices, disconnect both, edit the same and different notes, and complete study items. Reconnect and reopen each app. | CRDT changes, retained conflicts, prompt statistics, and study logs survive on both devices. |
| Metadata before bytes | Evict the canonical file on one device while it remains in metadata. Launch Dogeared, interrupt a download, retry, and let it finish. | Dogeared shows download/retry progress and never creates a blank replacement; after download it opens the expected note IDs. |
| External rename or deletion | Export a copy, then rename or remove the canonical iCloud file outside Dogeared. Launch again and use Retry or explicit recovery from the export. | The selected library enters recovery; no empty canonical file is silently created. Restoring the original or importing the export recovers its content. |
| Moves and interruption | Move a populated local library to an empty cloud destination, then repeat with a populated cloud destination. Interrupt the second move after staging and relaunch. | The original local and any prior cloud content remain in recovery copies; resume selects the verified merged cloud library only once. Also check a failed move leaves the local selection active. |
| Account change with pending work | With a cloud library and cached widget quote, type an unsaved note edit, then sign out or change the test account. Restore the old account afterward. | The old library is not copied into the new account, the old widget quote is invalidated, and pending text/recovery material remains accessible when the original account is restored. |
| Windows, external files, and cold widget | On Catalyst, edit a note in two windows and study in another while moving the library. Open an external native library and cancel confirmation. Cold-launch from a widget quote, then edit/import a quote on one device and reopen the receiving app. Advance the widget with the app closed. | Both windows converge without losing pending text; the canceled file is unchanged and not selected; the widget route resolves against the active library once; receiving-device cache updates after app execution and continues rotating while closed. |

Record pass/fail, device and OS, account identity used, time, filenames, note IDs, screenshots or logs, and any unresolved difference beside each scenario. Treat a check as pending until its actual device observation is recorded. Do not infer remote delivery from local unit tests or the two generic platform builds.

## Execution record

September 23, 2026: the connected iPhone, iPad, and Mac are visible as Xcode destinations. The scenarios above have **not** been run against a disposable shared iCloud account. Their outcomes are pending, including remote delivery, numbered-file and `NSFileVersion` representations, account changes, widget timing, and interrupted moves. The automated checks and platform build results are recorded in the [work-item-H implementation record](phase-one-library-implementation-plan.md#implementation-record--work-item-h-september-23-2026).

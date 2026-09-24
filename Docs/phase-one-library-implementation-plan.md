# Phase one: a single Dogeared library

September 13, 2026. Based on repository commit `2d78e9ac` and the design decisions made in this discussion. This is an implementation plan; application behavior and storage have not been changed.

**Outcome.** Dogeared opens one library automatically. Its iCloud location is `Documents/dogeared.libnotes` in the existing `iCloud.org.brians-brain.CommonplaceBookApp` ubiquity container. A person can instead use a local library, then explicitly move it to iCloud. Existing `.libnotes` files become import sources. The app refreshes the widget's existing local quote cache automatically.

The `.libnotes` schema, KeyValueCRDT reconciliation, note and prompt identities, and iCloud Documents transport remain in use. Markdown as native storage is a separate phase. This phase does not require CloudKit, SQLiteData, or a general-purpose storage abstraction.

**1. Decisions and remaining implementation defaults**

These product decisions are settled by the discussion:

| Decision | Agreed behavior |
| --- | --- |
| Canonical cloud filename | `dogeared.libnotes`, inside the existing ubiquity container's `Documents` directory. |
| Existing-library adoption | Offer a discoverable old library for one-tap import. Do not silently migrate it. Keep a file-picker route available. |
| Without iCloud | Support a local library and a later move to iCloud. |
| Import semantics | Use the existing CRDT merge, including changes and deletions for shared identities. Different IDs remain separate even if titles match. |
| Widget freshness | Keep the local cache; refresh automatically when Dogeared runs. The widget can rotate cached quotes without the app running. |
| New library content | Include the current bundled starter library. |
| Local-to-cloud transition | An explicit “Move Library to iCloud” action, merging with an existing cloud library if necessary and retaining a local recovery copy. |
| Opening another `.libnotes` | Show import confirmation. Do not open another independently editable library. |

Recommended implementation defaults, distinct from the decisions above:

- If first setup needs to create a library and iCloud is available, suggest iCloud storage. Offer “On This Device” as an explicit alternative. Remember the choice locally; never change it merely because connectivity changes. An already existing cloud canonical library is adopted directly on a new device.
- An import used to initialize a library starts from the imported content. Only “Create New Library” adds starter content. This avoids adding sample notes to a person's existing collection.
- Store the local library under the app's Application Support directory at `Library/dogeared.libnotes`. Expose its location and a full-library export action in the app. The local cache and recovery files are not additional active libraries.
- Support selecting several legacy files and import them sequentially with a result for each file. Cancellation stops before the next commit; a completed file import remains committed.
- If the canonical file is renamed, removed, or inaccessible, enter recovery. Do not silently create a replacement or adopt an arbitrary similarly named file.
- Keep a bounded set of recovery snapshots, initially the five most recent completed import/move operations. Preserve snapshots for unfinished or failed operations until recovery completes. Do not implement general version-history UI in this phase.

**2. What already exists, and the gaps this work must close**

| Existing code | Consequence for implementation |
| --- | --- |
| [SceneDelegate.swift](../LibraryNotes/SceneDelegate.swift) opens a URL directly into `NotebookViewController` as well as opening the document browser. | Reuse the notebook UI. Replace URL-based library selection with a shared library service and a launch-state screen. |
| [DocumentBrowserViewController.swift](../LibraryNotes/DocumentBrowserViewController.swift) declares `documentURLBookmarkData`, but repository searches find no reads or writes using that key. | Do not assume a reliable global “last document” preference exists. Read legacy state opportunistically. |
| Scene restoration embeds bookmarks; [QuoteWidgetStore.swift](../LibraryNotesCore/Sources/LibraryNotesCore/QuoteWidgetStore.swift) persists a preferred-library bookmark. | These are actual candidates for first-run adoption. Multiple restored scenes can identify different files. |
| [BookImporterViewController.swift](../LibraryNotes/BookImporter/BookImporterViewController.swift) already accepts `.libnotes` and `.kvcrdt` and calls `NoteDatabase.merge(other:)`. | Harden and expose this path instead of inventing a second merge implementation. Its current UI describes CSV/JSON options that do not apply to database imports. |
| [BookNoteMarkdownImporter.swift](../LibraryNotesCore/Sources/LibraryNotesCore/BookNoteMarkdownImporter.swift) is used by the CLI. | Markdown directory importing is not currently exposed by the app import screen. Wiring that UI is separable and is not necessary for this phase. Preserve the core/CLI functionality. |
| [NoteDatabaseDocumentWrapper.swift](../LibraryNotes/KVCRDT/NoteDatabaseDocumentWrapper.swift) keeps `UIDocument` behind the domain database. | Retain this boundary and give its open/close lifecycle an explicit owner. Fix save-result propagation. |
| The checked-out `UIKeyValueDocument` loads SQLite into memory and writes coordinated snapshots. | Continue opening the active library through the wrapper, including local libraries. Do not replace it with a live SQLite connection to an iCloud file. |
| [SavingTextEditViewController.swift](../LibraryNotes/SavingTextEditViewController.swift) ignores incoming versions authored by its database instance and retains pending text in a timer-driven editor buffer. | Sharing one database across windows requires revising self-change detection and flushing editor buffers before lifecycle transitions. |
| Widget publication is a manual action in [DocumentListViewController.swift](../LibraryNotes/DocumentList/DocumentListViewController.swift). | Move publication to the library lifecycle. Keep the small App Group projection. |

Two existing error paths matter particularly for this change. The wrapper currently ignores a false result from `UIDocument.save`. The checked-out KeyValueCRDT `memoryDatabaseQueue(fileURL:)` catches a failed source open/backup and can return an empty in-memory database. Before relying on automatic opening, make unreadable/corrupt existing files fail visibly, including later document reloads. A preflight check alone does not close the reload race. Fix the dependency through a tested KeyValueCRDT release/pin if necessary; do not edit the package-manager checkout as the lasting solution.

The concrete change map is:

| File or area | Planned change |
| --- | --- |
| New `LibraryNotes/Library/` types | Controller, location/discovery helper, source snapshot/import coordinator, launch/recovery host, and Library settings UI. Keep these responsibilities small; they need not each become a public abstraction. |
| `AppDelegate.swift`, `SceneDelegate.swift` | Own/inject the controller; route cold/warm launch, scenes, account changes, and menu commands through it. |
| `DocumentBrowserViewController.swift` | Retire after replacing creation, picking, commands, and restoration responsibilities. Move or remove `AppCommands` selectors with their callers. |
| `NotebookViewController.swift`, `NotebookStructureViewController.swift`, `DocumentListViewController.swift` | Library commands and settings, native import/export entry points, direct restoration, and removal of preferred-library/browser actions. |
| `SavingTextEditViewController.swift` | Throwing editor commit, dirty-state preservation, per-editor change detection, refreshed backing note state, and safe missing-note restoration. |
| `KVCRDT/NoteDatabaseDocumentWrapper.swift` | Explicit ownership hooks, truthful save failures, local-safe refresh, and lifecycle state reporting. |
| `LibraryNotesCore/.../KVCRDT/NoteDatabase.swift` and new portable import/report types | Reuse full CRDT merging and snapshots; add only the inspection/report access necessary for native imports and preservation tests. |
| `BookImporterViewController.swift`, `ImportForm.swift`, `DocumentPickerView.swift` | Source-specific forms, multiple-file selection, native import confirmation/progress/results, and a common callback into library operations. |
| `QuoteWidgetPublisher.swift`, `QuoteWidgetStore.swift`, `QuoteOfTheDayWidget.swift` | Automatic publication, source/generation metadata, selection-state preservation, and revised setup/recovery messaging. |
| `Info.plist`, project settings, package pins | Retain import document types and current cloud container; retire browser support; align activity registrations; adopt tested dependency fixes. Widget cloud entitlements remain unnecessary. |
| App/core test targets and setup/format documentation | Add the focused fixtures and lifecycle tests below; document single-library startup, native import/export, and recovery. |

In particular, `refresh()` must check the selected location before calling `startDownloadingUbiquitousItem`; a local library should not report an iCloud download error.

**3. Library ownership and persisted state**

Add a small app-layer `LibraryController` on the main actor, owned by `AppDelegate` and injected into scenes. The name is provisional. It owns one active `NoteDatabaseDocumentWrapper`, one shared open task, and one serialized sequence of import/location-changing operations. Two simultaneous scene connections must await the same open task rather than open separate documents.

Keep file discovery and coordinated snapshot operations in focused app-layer helpers. Keep portable merge/report logic in `LibraryNotesCore`. Existing views can continue receiving a `NoteDatabase`; replacing every CRDT-valued API is not a prerequisite for phase one.

Expose a small set of operations: open the selected library; initialize from starter content or an import; prepare and commit an import; save; export a recovery snapshot; move the local library to iCloud. Publish state to launch/recovery UI. These are proposed responsibilities, not a required public package API.

Persist a device-local selection record with a schema version, selected location, completed-setup state, and the relevant archived iCloud identity token. Persist a small pending-operation record for interrupted creation or moves. Save operation phase and recovery/staging URLs, not note contents, in this record. Do not use `hasRunBefore` as evidence that a particular library exists.

Do not use `NoteDatabase.instanceID` as a persistent library ID: KeyValueCRDT creates it for each open instance. For phase one, the default-library role, selected storage location/account, and existing note IDs suffice. Use a local generation token to reject callbacks from a previously closed library and to identify which active library produced the widget cache. No new cloud schema is needed.

Use the existing ubiquity container identifier, resolving its URL through Foundation each time access is established. Never construct the device's underlying iCloud filesystem path. Keep the App Group directory for the widget projection, not for the synced source library.

Observe iCloud identity changes. A signed-out account, a different account, and an ordinary offline connection are different states. Suspend access to an old account's library and invalidate its widget projection when the account changes. Preserve unsaved work in recovery storage if it cannot be flushed to the old destination. Never copy it into a new account automatically. Apple's identity token is designed for these comparisons. [Apple: ubiquityIdentityToken](https://developer.apple.com/documentation/foundation/filemanager/ubiquityidentitytoken)

**4. Launch, setup, and recovery**

Every scene starts with a lightweight library host that can display loading, setup, ready, or recovery state. It should never leave a blank window while an async open is running.

The launch procedure is:

1. Decode any incoming route, retaining it until library setup finishes. A widget quote, a study request, an external file, and a restored notebook are different routes.
2. If a local selection exists, open that local library. iCloud becoming available does not change this choice.
3. If an iCloud selection exists, establish access for the expected account and discover/download the canonical file. An available local copy can support ordinary offline use. A missing download or unavailable account does not authorize a new local library.
4. On a device without a selection, discover the cloud canonical file when iCloud is available. If found, open it and complete setup; do not import legacy candidates over it automatically.
5. If no canonical library is discovered, show setup: use the suggested existing library, choose file(s) to import, or create a new library with starter content. Include the storage choice. If cloud discovery is still unavailable, explain that and offer explicit local setup instead of treating the cloud as empty.
6. Validate and open the resulting destination. Record setup completion only after its save and reopen checks succeed. Attach scenes and publish the quote cache.

Cloud discovery must use metadata as well as coordinated access. On iOS, metadata can arrive before file contents; a `fileExists` check is not a cloud existence check. Request downloads and expose retryable progress. A timeout means “could not determine/open the library,” not “create an empty file.” [Apple: Synchronizing documents in iCloud](https://developer.apple.com/documentation/uikit/synchronizing-documents-in-the-icloud-environment)

For a previously selected library that disappears, offer retry and explicit recovery/import. Creating a new library must be a conscious recovery action. If a rename can be identified through the file presenter or saved resource identity, offer to restore it to the canonical location, checking for an existing destination first. Do not allow indefinite background writes to a moved, noncanonical path.

Legacy candidate discovery should inspect the preferred widget bookmark and incoming/restored scene activities, and may read `documentURLBookmarkData` if an older build happened to populate it. Resolve bookmarks with scoped access and deduplicate by file identity, not just path spelling. If there is one candidate, display its name and the one-tap import action. If there are several, present a choice; do not choose whichever scene connects first. A stale or missing candidate falls back to the picker.

Initializing from an old library means taking a coordinated, validated snapshot into a staging location, then publishing that content at the canonical location. Preserve its record identities and CRDT history. Leave the original file unchanged. Explain that subsequent edits in the old file require another import. If a destination appears before publication, open it and perform the agreed merge instead of overwriting it.

New library creation uses a fresh staging copy of `Content`'s bundled `library.libnotes`, validated/upgraded on the copy. Do not modify the bundle or regenerate note IDs. This retains existing sample content and lets repeated shared sample identities merge normally.

**5. Concurrent initialization and iCloud file conflicts**

Use a shared task and coordinated filesystem operations to prevent duplicate creation within one app process and to arbitrate access on one device. Recheck the destination during publication. None of these steps is a distributed lock across devices.

Two devices can still create different files at the canonical name before seeing each other. A completed metadata query does not prove global absence. Apple documents that new-file conflicts in the visible `Documents` scope can produce an additional numbered filename; existing-file conflicts can instead produce `NSFileVersion` versions. [Apple: TN2336](https://developer.apple.com/library/archive/technotes/tn2336/_index.html)

Keep the existing CRDT handling for versions of the canonical document, after addressing error preservation. Add discovery of plausible sibling copies such as `dogeared 2.libnotes`. Validate them and present a recoverable “Another library copy was found” import action. A filename is a candidate signal, not sufficient authority to merge or delete a file.

Merging such a candidate should reuse the normal import pipeline. Keep it until the merged destination is saved and verified. Record the handled snapshot so it does not prompt repeatedly; a file with new contents can be offered again. Do not silently ignore a new sibling, and do not delete every matching filename. Offer archival/cleanup only as an explicit action after successful recovery.

This is a deliberately bounded policy: recover through the established CRDT and import UI rather than introduce a second synchronization engine. Test both conflict representations on real devices before release.

**6. Import pipeline and full-library export**

The app should present import sources clearly: Dogeared library (`.libnotes`, plus compatible legacy `.kvcrdt`), Goodreads CSV, and LibraryThing JSON. Keep existing source-specific options for the latter formats. Do not show cover-download, hashtag, or debug “dry run” options as though they affect native database merging.

Route setup import, the in-app Import action, external file opening, and duplicate-file recovery through the same coordinator. `DocumentPickerView` already defaults to importing a copy; preserve source isolation. Incoming open-in-place URLs still need scoped, coordinated snapshot access.

For each native library import:

1. Capture a private snapshot with the source's access lifetime held for the whole read. Validate that the source is an existing compatible SQLite/CRDT document. Do not let an API that creates a missing SQLite database turn a bad import into an empty success. Check source version conflicts; capture and merge available versions in staging or stop with recovery, rather than silently dropping them. Apply upgrades only to the staged copy.
2. Detect the canonical file itself using resource identity where available. Treat importing it as “Already using this library.” A copied snapshot of the active library can also legitimately result in no changes.
3. Prepare a confirmation identifying the source and destination and explaining that existing records may be updated or deleted. Show useful content counts; do not confuse `noteCount` with an accurate active-note count, since it currently includes metadata keys without a trash filter and suppresses read errors.
4. Commit pending editor buffers from every window and create a recovery snapshot of the current destination. Briefly prevent conflicting location changes/import commits while this operation proceeds. Do not hold a lock across file-picker interaction or remote downloads.
5. Merge the staged database through the existing CRDT operation. Preserve note IDs, metadata, body text, cover/inline assets, trash/deletion state, prompt mappings/statistics, study logs, and concurrent versions. Do not round-trip through Markdown or rebuild notes through `createNote`.
6. Await a successful document save. If it fails, retain the source snapshot, the recovery snapshot, and the in-memory changes, and report “not yet saved” with retry. A merge in memory is not a completed import. Local save success also does not mean every remote device has received the result.
7. Compute the result from actual before/after data and refresh the widget projection. Report no changes separately from new or changed notes. Revalidate any prepared report against the current destination if edits arrived after preparation.

Merge means the same thing it means today: related snapshots reconcile by CRDT history; they do not concatenate conflicting prose. A source with a later deletion can delete a matching destination record. Importing an older backup is not a “restore deleted notes” operation. Different note IDs are retained separately even if their ISBNs/titles match.

Do not use the dependency's current `merge(dryRun: true)` as a preview: in the inspected implementation, the result set is only populated when the merge runs. If exact preview counts are needed, merge into an isolated in-memory clone and compare it. Keep source inspection simple if a full preview would delay the feature; the actual import must still return a truthful result.

Repeated import must not regenerate IDs, duplicate study entries, or create new content merely because the source was opened again. A batch needs per-file outcomes and safe retry; it does not need a distributed all-or-nothing transaction across the batch.

Add “Export Library…” alongside the current CSV/ZIP exports. Write a complete `.libnotes` snapshot, including pending editor changes, to a unique temporary location and export that file. This supplies a native backup for local users and a portable recovery path during the rollout. Do not share a live SQLite file while it is being saved. Existing CSV/ZIP exports remain unchanged.

**7. Moving a local library to iCloud**

Show the current storage location in an in-app Library settings surface. Offer “Move Library to iCloud” for a local library when an iCloud destination can be resolved. Do not automatically offer promotion on every launch after dismissal.

The operation should:

1. Resolve the current iCloud account and discover the canonical destination. If one exists, explain that its contents will be merged with the local library using the same import rules. Keep the local library active while discovery/download occurs.
2. Commit all editors and any pending review results, briefly quiesce writes, and snapshot the local library. Capture an existing cloud destination for recovery as well. A temporary study window must not continue writing through a stale database after the switch.
3. If the destination is absent, publish a validated local snapshot with create-if-absent behavior. If it appears in the meantime, switch to the merge path. If present, open it through the document wrapper and merge the local snapshot into it.
4. Save and verify the destination from disk. Preserve full CRDT semantics when validating; merged deletions may legitimately reduce visible note counts. Do not require visible-note counts to equal a simple sum.
5. Mark the cloud location active only after these steps succeed, recreate/rebind scene controllers and subscriptions, and refresh the widget cache. Retain the old local file as a recovery copy, with no second active writer.
6. On failure before the switch, continue with the local library. On relaunch after interruption, inspect the operation record and destination; safely finish or retry the merge rather than create another library or delete recovery material. Do not infer completion from a preferences flag alone.

Show a distinction between “using iCloud storage” and “upload complete.” Remote delivery is asynchronous. Once selected, a transient cloud outage must not silently reactivate the old local recovery copy and split subsequent edits between stores.

Reverse migration from an established cloud library to local storage is deferred as a normal settings feature. If account loss strands unsaved edits, offer recovery/export and an explicit local recovery action. Never silently feed account A's recovery data into account B's library.

**8. Scenes, editors, commands, and restoration**

`SceneDelegate` should orchestrate windows, not decide which database to open. Ordinary notebook windows, study windows, random-quote windows, and widget routes all acquire the active library from the controller. Retain multiwindow support, but all those windows refer to the same library.

Update the following behavior:

- Replace the normal browser root with the library host. Remove browser-only setup/restoration code once its replacements are exercised. The unused `firstLaunchURL` helper is not an existing migration implementation to extend.
- Remove Open-another-library controls from the list/sidebar. Keep New Book, Import, Export, Review, and Random Quotes. In Catalyst, make Cmd-O invoke library import; a separate New Window command can open another window on the active library.
- Keep document type registrations so Finder/Files can send supported legacy files to the app. Change their handling to import confirmation; the source does not become the active library. Remove `UISupportsDocumentBrowser` after all browser routes are gone. Audit generated build settings and the built Info.plist, not just the source plist.
- Record restoration state from the notebook/root route directly instead of casting the window root to `DocumentBrowserViewController`. Restore selection, split configuration, and scene purpose against the active library. Accept old activity names/bookmarks as compatibility input and adoption hints.
- Do not reconstruct a missing restored note as an editable blank note with its old ID. That could resurrect content from another old library. Fall back to the library list with a clear missing-note message.
- Keep current widget deep-link URLs compatible. Resolve them against the active default library, without requiring the old preferred-library bookmark. A deleted or unimported quote/note falls back gracefully.
- Update note sharing/document metadata that currently embeds the backing file URL. Avoid exposing the fixed library as something the user should rename or relocate from a document title menu.

The editor work is necessary, not optional polish. `SavingTextEditViewController` currently suppresses any version whose author matches `noteStorage.instanceID`. With one shared database, edits from another window have that same author. Replace this with editor-specific self-change detection, or tracking of the actual revision/value submitted by that editor. Do not simply discard every update from the shared database's author.

Provide an explicit throwing “commit pending edits” hook for lifecycle/import operations. Only clear the dirty state after a successful commit; the current `saveIfNeeded` clears it after a helper that catches errors. Incoming remote/import changes must not silently replace a dirty buffer. Define and test preserving the pending edit before applying incoming versions, retaining existing CRDT resolution semantics. Refresh cached note metadata as well as visible text so a later save does not restore stale fields.

Before backgrounding or changing the active location, commit editor buffers, then save the document. Keep the wrapper strongly owned while active; closing one window must not close the library underneath another. Cancel obsolete tasks/subscriptions and reject their callbacks after a location/account transition. App suspension does not require a new storage backend or an always-running service.

**9. Widget behavior**

“The widget works from `dogeared.libnotes`” means that file is the source of truth. The widget extension still reads `QuoteOfTheDay.sqlite` from the existing App Group. Its New Quote intent continues writing only its selection state. No iCloud entitlement is needed for this cache-only design.

Publish after the library opens, after successful setup/import/move, and after debounced relevant database changes, including received CRDT merges. Recheck on foregrounding. Start with the existing change publishers; avoid rebuilding the quote pool for every keystroke or unrelated study-statistics update by comparing the resulting projection before writing/reloading.

Move the manual publication code out of `DocumentListViewController` and remove “Make Preferred Library.” Eliminate the preferred bookmark as a routing prerequisite; keep it readable only for legacy discovery during rollout. Introduce cache source/generation metadata so an old asynchronous publication cannot overwrite the current library's projection.

Keep transactional replacement and downsampled thumbnails. Change `QuoteWidgetStore.replaceQuotes`, which currently deletes all manual-advance rows: automatic refreshes must not reset each widget's New Quote history on every publication. Preserve selection state for the same source/interval; reset it deliberately for an account/library replacement, and expire old intervals as needed. Test publication concurrent with the widget's intent.

Handle empty libraries, libraries with no quotes, initial setup, and unavailable libraries with appropriate widget messages. Retain the last successful same-source cache after an ordinary transient publication error. Invalidate it on account changes or explicit source replacement to avoid showing the wrong library. Request a WidgetKit reload after a successful cache change; do not describe that request as an immediate refresh guarantee. [Apple: Keeping a widget up to date](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date/)

The accepted phase-one limitation is that a remote device's edit may not enter this device's cache until Dogeared next executes here. Existing cached quotes and scheduled rotation remain usable in the meantime.

**10. Suggested implementation sequence**

| Work item | Scope | Completion evidence |
| --- | --- | --- |
| A. Make document failures reliable | Fix false-save propagation, unreadable-file handling in the dependency, snapshot validation, and editor dirty-state error handling. Add focused fixtures. | A failed open never becomes a new empty library; a failed save cannot be reported as completed import/move. |
| B. Add library ownership | Add the shared controller, injectable local/cloud location resolution, open-state host, and local selection state. Keep production launch routing unchanged until the new path is ready. | Concurrent requests share one open; teardown and retries work without stale callbacks. |
| C. Harden native import and export | Implement staged source reads, merge/report, recovery snapshots, native export, and source-specific import UI. | Related and unrelated libraries import correctly; source remains unchanged; retry is idempotent; full export reopens. |
| D. Implement default launch/setup | Canonical cloud/local locations, one-tap adoption, starter creation, metadata discovery, unavailable/recovery states, and duplicate initialization recovery. | Fresh install, upgrade, second-device adoption, and unavailable downloads follow the chosen policy. |
| E. Move scenes and editors over | Replace browser entry points and command routing; fix shared-instance editor observation and restoration; gate imports/location transitions on editor commits. | Two windows and study/quote routes work against one store without losing buffered edits. |
| F. Add local-to-cloud movement | Explicit settings action, destination merge, retained recovery copy, resumable switch, account transition handling. | Success/restart/failure cases preserve work and never silently change the selected location. |
| G. Automate widget publication | Controller-owned publication, cache source metadata, preserved manual-advance state, default-library links, and setup/error messages. | Editing/importing refreshes the correct cache; widget links require no preferred-library setup. |
| H. Complete rollout validation | Build both platforms, run focused suites, test real iCloud conflicts, document native import/recovery behavior. | All release gates below pass. |

These are reviewable work units, not a requirement to ship eight releases or build a configurable backend framework. The dependency fix can be its own upstream change. Do not remove the old browser until launch, import, and recovery replace its necessary functions.

**11. Validation and release gates**

Use unit tests for the selection/open state machine with an injected filesystem/discovery adapter, including metadata-before-content, account changes, two simultaneous acquire calls, destination appearance during creation, and interrupted move recovery. Test failures at staging, merge, save, verification, and active-selection persistence. A timeout must not create a library.

Use fixture-based import tests alongside the existing `NoteSqliteStorageMergeTests`: unrelated libraries; shared-ancestor copies; repeated import; duplicate titles with distinct IDs; updates and deletions; retained conflicting values; non-book/trashed notes; arbitrary assets; reading history; prompt statistics and study logs; compatible upgrades; unsupported/corrupt files. Verify source snapshots stay unchanged. Include an import that changes only deletion state. Test names and paths containing spaces, Unicode, and apostrophes in coordinated snapshots/export.

Use app integration tests for immediate backgrounding after typing, a failed editor save, same-note edits in two windows, incoming changes with a dirty buffer, a study window during a location move, old restoration activities, missing restored notes, external-file import cancellation, and widget navigation during a cold start. A pending route must resume once setup finishes without dispatching twice.

Use widget tests for initial publication, quote edits/deletions, cover changes, no quotes, publication failure, unchanged projections, overlapping publication tasks, account changes, and New Quote intent concurrent with cache replacement. Verify an automatic publication does not reset manual advancement unnecessarily.

Real-device release checks require at least an iPhone/iPad and a Catalyst Mac on the same test iCloud account:

- Initialize on one device and adopt on the other without duplicate sample content.
- Start setup on both devices before synchronization completes, including different imported source libraries. Exercise both numbered-file conflicts and document versions; verify neither copy is lost.
- Edit and study offline on both devices, reconnect, and verify the existing CRDT behavior remains intact.
- Open a cloud library whose metadata is available but bytes are not; test downloading, retry, and eviction.
- Rename/delete the canonical file externally, then use recovery without silent empty recreation.
- Move a populated local library into both an empty and a populated iCloud destination; interrupt and resume the operation.
- Sign out/change account with cached widget content and with pending edits; verify isolation and recovery.
- Verify widget refresh after opening the app on the receiving device and continued cached rotation while the app is closed.

Before handing off application changes, run the shared `Dogeared Notes` scheme for generic iOS and Mac Catalyst, per CONTRIBUTING.md. Run focused app/core tests and the CLI build if shared APIs change. Use SwiftFormat for Swift formatting; SwiftLint is not a required check.

```sh
xcodebuild -scheme "Dogeared Notes" -project LibraryNotes.xcodeproj -destination 'generic/platform=iOS' build
xcodebuild -scheme "Dogeared Notes" -project LibraryNotes.xcodeproj -destination 'generic/platform=macOS,variant=Mac Catalyst' build
swift test --package-path LibraryNotesCore
swift build --package-path dogeared
```

Builds and simulator tests cannot prove cloud delivery or conflict behavior. Record the two-device results separately. For rollout, retain original user libraries and native recovery exports; using an older app with an untouched original does not include edits made after adoption. A native export from the new library is the route for carrying those later edits back, subject to format compatibility.

Phase one is complete when ordinary use, import, study, multiple windows, and widgets all use the selected canonical library; local users can explicitly move to iCloud; failures have recoverable states; and every current data category survives. It does not depend on completing the future Markdown storage design.

**Implementation record — work item B (September 13, 2026).** Added app-layer library ownership without changing production launch routing. `LibraryController` now owns a single active document, coalesces concurrent open requests, publishes opening/setup/ready/recovery states, invalidates superseded generations, and provides explicit teardown and retry behavior. `LibraryLocationResolver` supplies injectable canonical local and iCloud URL resolution. A versioned `LibrarySelection` record persists the selected location, setup-completion state, and archived iCloud identity-token data. `LibraryHostViewController` can render all current open states and accept ready content without coupling the controller to notebook UI. `AppDelegate` owns the shared controller and injects it into each `SceneDelegate`; existing document-browser and URL-based routes intentionally remain active.

Work item B required no package dependency change; it builds on the work-item-A document failure safeguards already present with KeyValueCRDT 1.4.2. Remaining implementation dependencies are unchanged: later work items must connect setup/discovery and production scene routing to the controller, harden native import/export, implement location moves and account transitions, revise shared-database editor observation, and automate widget publication. Real iCloud metadata/conflict behavior remains a device-validation dependency for the rollout work.

Departure from the plan: the host currently presents a generic setup-required state rather than a setup workflow, because setup creation/adoption belongs to work item D. No other work-item-B departures are known.

**Implementation record — work item C (September 13, 2026).** Hardened the existing native `.libnotes`/`.kvcrdt` import path without changing production launch routing. `NativeLibraryTransferCoordinator` now takes security-scoped, file-coordinated private snapshots; validates sources before opening them; incorporates readable unresolved file versions in staging; rejects the active file by resource identity; commits pending text-editor buffers; creates and retains destination recovery snapshots; serializes merge/save/export commits; performs the existing full CRDT merge; verifies the saved destination; and preserves failed-operation material for a save-only retry. Portable core inspection and before/after reporting now distinguish active and trashed notes and report added, changed, removed, conflicted, and raw-record changes from actual data. Successful import recovery history is bounded to five operations. The import UI separates native libraries from Goodreads CSV and LibraryThing JSON so native imports do not show unrelated options, allows multiple native files, confirms and reports each file sequentially, and leaves completed files committed when a later file is cancelled. Added “Export Library…” to the in-app and Catalyst menus; it commits pending text edits, flushes the document, and shares a validated complete snapshot rather than the live SQLite file. Focused regressions cover unrelated libraries with duplicate titles/distinct IDs, deletion-only and repeated imports, unchanged source bytes, save failure and idempotent retry, retained recovery files, arbitrary assets, full export reopening, and paths containing spaces, Unicode, and apostrophes.

KeyValueCRDT was updated to 1.4.3 after Catalyst testing exposed a clean-document save defect: `UIKeyValueDocument.writeContents` could return without creating the temporary replacement required by `UIDocument`, causing native export to fail before snapshot creation. The dependency now always writes the requested representation and includes a Catalyst regression for explicit saves with no unsaved changes. Work item C otherwise continues to use the work-item-A validation/save safeguards. Remaining dependency work belongs to later items: work item D must route setup/adoption, external-file opening, and duplicate-cloud-file recovery into this coordinator; work item E must move all scenes to the shared `LibraryController` and extend transition quiescence to shared-window/editor and in-progress study state; work item G must trigger widget publication after a successful import; and work item H must validate real iCloud document-version and conflict representations on devices. The current browser-based launch remains intentionally in place.

Departure from the plan: because work item E has not yet made the work-item-B controller the production scene owner, serialization is shared by the current document list's import and export commands rather than being controller-owned across all future scenes. Source conflict versions are merged into staging when their version URLs are readable; an unavailable conflict URL fails preparation and retains the source rather than offering a dedicated recovery screen, which depends on the later recovery UI. Pending text editors are committed now, while pending study-session results remain part of work item E's broader transition gating. No other work-item-C departures are known.

**Implementation record — work item D (September 14, 2026).** Implemented the default launch and setup path around the work-item-B `LibraryController` and work-item-C native transfer pipeline. Ordinary launches now start in `LibraryHostViewController`, which shows explicit cloud discovery, download, setup, initialization, ready, and recovery states. A fresh device queries iCloud metadata for the canonical `Documents/dogeared.libnotes`; an existing canonical library is validated, opened, and adopted with the archived iCloud identity token, while an absent canonical library presents setup with iCloud suggested and On This Device available. An unavailable iCloud container instead explains the limitation and offers local setup. Existing completed selections remain fixed to their chosen location, missing selections enter recovery without creating replacements, and an iCloud identity mismatch blocks access to the old account's library.

Setup can copy the bundled starter library, adopt a discoverable legacy/widget/restoration library, or choose one or more native files. Sources are inspected and staged through the same coordinated snapshot implementation as normal native imports, leaving originals unchanged. Publication creates the canonical parent location, rechecks the destination under file coordination, merges through the existing CRDT importer if a destination appeared, and records staged/published/verified phases so an interrupted initialization can resume. Completion is persisted only after save, validation, and reopen checks; simultaneous setup requests share one task. Metadata-discovered numbered siblings such as `dogeared 2.libnotes` are validated and offered as retained recovery imports, with handled source generations recorded so unchanged copies do not prompt repeatedly. External native-file opens now feed this adoption/import path instead of becoming an independently editable library. Local document refreshes no longer ask iCloud to download the file. Focused regressions cover second-device adoption, metadata-before-content progress, timeout without creation, missing files, account isolation, private legacy inspection, interrupted setup, simultaneous initialization, destination appearance during publication, retained sources, and local refresh. No dependency version changed.

Remaining dependency work belongs to later items: work item E must move study/random-quote routes, full scene restoration, command routing, shared-window editor observation, and pending route replay onto the active controller session; work item F must add local-to-cloud movement plus live account-transition quiescence and recovery; work item G must automate widget publication and remove preferred-library routing; and work item H must exercise metadata/download timing, numbered siblings, and `NSFileVersion` conflicts on real iCloud devices. The existing document browser remains compiled as a compatibility fallback until work item E replaces its remaining responsibilities.

Departures from the plan: renamed-canonical restoration is not offered yet because durable file-presenter/resource-identity tracking is part of the remaining scene transition work; the current recovery surface offers retry or explicit recovery import without guessing that a renamed file is authoritative. Pending study and widget routes are not replayed after setup yet, matching their explicit work-item-E and work-item-G ownership. Duplicate placeholders are requested by iCloud discovery and are offered once their bytes validate; real-device delivery and conflict representation remain the planned work-item-H release gate. No other work-item-D departures are known.

**Implementation record — work item E (September 15, 2026).** Retired `DocumentBrowserViewController` and moved every production scene through the shared `LibraryController` host. Ordinary notebooks, random quotes, study sessions, restored scenes, widget deep links, and external-file deliveries now wait for and use the active `LibrarySession` database; pending cold-launch routes are consumed once after setup. Current activities no longer carry library bookmarks, while the former activity name and embedded bookmarks remain readable as compatibility routes and adoption/import hints. External `.libnotes`/`.kvcrdt` deliveries use the existing retained-source confirmation and native import pipeline rather than becoming editable stores. Notebook restoration now records directly from the scene root, preserves structure/split/detail state, and shows the library list with a deferred on-screen message when a restored note is missing. Widget links keep their existing URL format, fall back to the active library when their cached quote is absent, and no longer require the preferred-library bookmark. Note sharing metadata no longer exposes the backing library URL.

Catalyst command routing now keeps New Book, Import Library, Export, Review, and Random Quotes, changes Cmd-O to import, and provides Shift-Cmd-N for a new active-library window. Browser-only app and sidebar controls were removed. The source and built Info.plists retain the library document registrations and activity types, omit `UISupportsDocumentBrowser`, and declare opening in place so incoming security-scoped files can be snapshotted before confirmation without becoming the active store. `SavingTextEditViewController` now observes every note-scoped update from the shared database instead of suppressing the database author's writes. Clean editors refresh text and cached metadata; dirty editors retain their local buffer and merge it with freshly loaded metadata when committing. Explicit commits throw, keep the dirty flag on failure, and clear it only after a successful write. Import/export operations still commit matching editors in every connected scene, and scene backgrounding now commits them before flushing the controller-owned document. The controller continues to own the document strongly, and study-load/result callbacks reject obsolete session generations. Focused Catalyst regressions cover shared-instance observation, two dirty editors, incoming changes during a dirty edit, failed commit retention, missing-note restoration, one-shot route replay, legacy activities, cache-miss widget fallback, and active-store identity for notebook/quote/study routes. SwiftFormat and both required generic iOS and Mac Catalyst builds completed successfully; the built plist was audited on both platforms.

No package dependency changed for work item E. Remaining dependency work is intentionally limited to later items: work item F must implement the actual local-to-iCloud/account transition and invoke the supplied editor commit/save and generation gates, including a policy for partially answered study sessions; work item G must move widget publication into the controller, add cache source/generation metadata, preserve manual-advance state, and remove the still-present manual “Make Preferred Library” publication action; work item H must run real-device multiwindow, iCloud, external-file cancellation, cold-widget, and conflict validation and finish rollout documentation.

Departures from the plan: editor-specific revision identifiers were not added. Instead, editors accept all note-scoped notifications, reload only while clean, and reconcile a dirty buffer with the latest stored metadata at commit time; this deliberately permits a harmless clean reload after an editor's own save and avoids suppressing another window that shares the same database author. The study-window-during-location-move release scenario remains unexecutable until work item F introduces a location move; work item E provides generation rejection but does not pre-implement the later move UI or its partial-study-session policy. No other work-item-E departures are known.

**Implementation record — work item F (September 15, 2026).** Added a Library settings surface that reports “On This Device” or “iCloud Drive” and offers an explicit, confirmed “Move Library to iCloud” action only for a local library when the current iCloud account and canonical destination can be resolved. Discovery and download complete while the local session remains active. The move then commits editor buffers and partial study results, flushes the local document, invalidates the old session generation, and persists a resumable operation containing a validated local recovery snapshot and the archived iCloud identity token. An absent canonical destination is published with a coordinated create-if-absent recheck; a destination that already exists or appears during publication is first retained as a cloud recovery snapshot and then merged through the existing full CRDT native-import path. The destination is saved, validated from disk, closed, and reopened before the controller persists the iCloud selection, closes the local document, recreates scene content against a new generation, and marks the operation complete. The original local canonical file remains in place as a non-active recovery copy, and completed move recovery directories are bounded to the five most recent operations.

Move, native-import, retry-save, and native-export commits now share a database-identity operation gate so a location transition cannot overlap another destination mutation from a different scene or coordinator instance. Failed moves retain their pending operation and recovery material, keep the local selection and document active, and surface a retryable failure. Relaunch inspects a pending move before ordinary selection opening, validates that the iCloud identity still matches, and idempotently republishes or remerges before switching; a failed resume falls back to the selected local library without creating or selecting another store. iCloud identity-change notifications now commit pending editors and partial study results, preserve a standalone database recovery snapshot (plus pending editor Markdown drafts if a commit itself fails), invalidate the old generation, close the old account's document, and enter recovery without adopting the new account. Focused Catalyst regressions cover empty and populated cloud destinations, both recovery copies, interruption and relaunch resume, idempotence, verified selection switching, retained local recovery, failure remaining local, and account isolation. No package dependency changed.

Remaining dependency work is intentionally left to later work items. Work item G must publish the widget cache after a successful move, attach source/generation metadata, invalidate the old account's projection, preserve manual-advance state, and remove the existing manual “Make Preferred Library” action. Work item H must exercise actual iCloud upload/download progress, account changes, numbered files, document versions, and interrupted moves on an iPhone or iPad and a Catalyst Mac; local save and verification establish the selected store but cannot prove remote delivery. Work item H also owns the final native import/recovery workflow documentation and full rollout validation.

Departures from the plan: the settings surface does not attempt to display byte-level iCloud upload progress because the document APIs do not provide a completion guarantee; it explicitly distinguishes using iCloud storage from asynchronous delivery instead. Account-transition recovery writes pending editor text as a JSON collection of Markdown drafts beside the validated native snapshot when an editor commit fails, rather than inventing a general recovery-history UI in this work item. Widget refresh and projection invalidation remain deferred to their explicitly assigned work item G. Reverse cloud-to-local migration remains deferred as planned. No other work-item-F departures are known.

**Work item F follow-up (September 16, 2026).** Added “Library Settings…” to the Catalyst File menu and routed it through the active notebook to the same settings screen used by the iOS actions menu. The initial work-item-F implementation omitted this entry point because Catalyst hides the document-list ellipsis menu; no move semantics changed. A focused command-routing regression now covers the menu command and notebook selector.

**Cloud-to-local follow-up (September 16, 2026).** At the user's request, reverse movement is now an explicit Library settings action, available on Catalyst through File → Library Settings. Unlike local-to-cloud, this operation does not merge: after committing pending edits and study state, it captures and validates a durable snapshot of the selected iCloud library, backs up any existing canonical local file, atomically replaces that file, verifies it from disk and reopens it, and only then selects the local library. The original iCloud file remains intact. An interrupted operation is recorded separately from the local-to-cloud operation and resumes without recapturing or overwriting the previous-local backup. A failed replacement keeps the iCloud session selected. Backups live under the app's Application Support `Library/Recovery/Moves to Local` directory; they are not automatically visible in Finder. A recovery-browser/reveal affordance is still future work.

This reverses the original deferral in the work-item-F record above; it is a deliberate scope addition requested after that record, not a change to local-to-cloud merge policy. Work item G's widget publication and projection lifecycle, and work item H's real-device iCloud timing, conflict, and interrupted-move validation, remain outstanding. The move uses the existing SQLite snapshot and document-coordination dependencies; no new package dependency was added.

**Implementation record — work item G (September 22, 2026).** Moved Quote of the Day publication into a controller-owned projection manager. Opening or creating the selected library activates an immediate publication, successful setup/import/move paths request another publication, database changes are debounced, and foregrounding rechecks the projection. Candidate ordering is deterministic, unchanged projections do not rewrite the cache or request a WidgetKit timeline reload, and quote edits/deletions and cover changes update the cache. Native imports suppress publication while their exclusive commit is active and while an in-memory merge is still awaiting a successful retry. Each refresh receives a new generation fence in the cache metadata, so an older overlapping task cannot replace newer content. The cache source distinguishes the canonical local library from the selected iCloud account; switching locations/accounts clears old candidates and manual-selection rows before new content can appear. Setup and recovery publish explicit widget states, while an ordinary same-source publication failure retains the last successful projection.

The widget database schema now stores source, generation, and cache-state metadata. Transactional candidate replacement preserves New Quote advancement for the same source and current interval, expires obsolete interval rows during publication, and resets advancement only for an explicit source replacement. Empty/no-quote libraries, setup-required state, and unavailable/recovery state render specific widget guidance. The former “Make Preferred Library” action and its manual publication code were removed. The old preferred-library bookmark remains read-only compatibility input for legacy first-run discovery; widget links continue resolving against the active default library without that bookmark. Focused core regressions cover initial/edit/delete publication, covers, no quotes, unchanged projections, stale overlapping generations, source/account replacement, setup/unavailable state, and preserved manual advancement. Controller regressions cover activation, explicit post-import refresh, and setup/recovery state routing.

No package dependency changed for work item G. Remaining dependency work is work item H: real-device iCloud delivery/conflict/account-transition testing, multiwindow and cold-widget workflow validation, and final rollout/import/recovery documentation. A simulator or local build still cannot prove remote iCloud delivery or WidgetKit reload timing.

Departure from the plan: the stable cache source is derived from the default-library role plus selected storage/account identity rather than adding a persistent library identifier, consistent with phase one's single-library model. Relevant-change filtering is performed by comparing the completed quote projection before writing, so the existing broad database publisher may schedule work after unrelated study-statistics changes but does not rewrite/reload an unchanged widget cache. No other work-item-G departures are known.

# Data layer modernization proposal

Research date: September 7, 2026. Repository examined at `2d78e9ac`. Status: recommendation for discussion; no storage migration or application changes have been made.

September 13 sequencing update: start with the [phase-one library implementation plan](phase-one-library-implementation-plan.md), retaining `.libnotes`, KeyValueCRDT, and iCloud Documents. The agreed first phase adds a canonical library, explicit legacy import, local storage with an explicit move to iCloud, and automatic widget-cache publication. This supersedes the prototype-first ordering below; the Markdown research remains the basis for a separate storage phase.

The requirements clarified during this review are that almost all data lives in one main library, and that agents and ordinary text editors should be able to edit the files directly, with Dogeared picking up those edits.

**Recommendation.** Give Dogeared one default, app-managed library whose authoritative content is an ordinary directory of Markdown, structured text, and assets. Retain SQLite through GRDB as a local, rebuildable query index. Initially retain iCloud Drive as the transport for the authoritative files. Make the library service independent of windows and document selection. Validate file reconciliation and background freshness with a small prototype before committing to migration.

This is a good fit for the desired product, but is not automatically a reduction in total implementation work. It replaces an opaque replication format with an open format and a file reconciliation responsibility. If eliminating sync maintenance becomes more important than unrestricted file editing, the alternative is a local SQLite library synchronized with SQLiteData/CloudKit and a controlled editing interface.

**What the existing implementation tells us.**

Each `.libnotes` file is already a library, containing many book notes. The change to a single default library is largely about discovery, ownership, lifecycle, and system integration. It does not require putting every book into one new database or changing storage immediately.

| Area | Evidence in the repository | Architectural implication |
| --- | --- | --- |
| Document lifecycle | [NoteDatabaseDocumentWrapper.swift](../LibraryNotes/KVCRDT/NoteDatabaseDocumentWrapper.swift), [SceneDelegate.swift](../LibraryNotes/SceneDelegate.swift), [DocumentBrowserViewController.swift](../LibraryNotes/DocumentBrowserViewController.swift) | Opening content is tied to URLs, bookmarks, document wrappers, and scenes. Introduce a library service that can operate without an open notebook window. |
| Current replication | The checked-out `KeyValueCRDT` implementation of `UIKeyValueDocument` copies SQLite into memory, merges disk updates and unresolved `NSFileVersion` versions, and saves database snapshots. | This is not ordinary live SQLite replication. Replacing it with a database placed in iCloud Drive would lose essential coordination and merge behavior. |
| Storage granularity | [NoteDatabaseKey.swift](../LibraryNotesCore/Sources/LibraryNotesCore/KVCRDT/NoteDatabaseKey.swift) defines separate metadata, note text, cover, assets, prompt collections, and study-log keys. | Current independence is per scoped key, not per book and not per character. |
| Conflict display | [NoteDatabase.swift](../LibraryNotesCore/Sources/LibraryNotesCore/KVCRDT/NoteDatabase.swift) and [Version+NoteModels.swift](../LibraryNotesCore/Sources/LibraryNotesCore/KVCRDT/Version+NoteModels.swift) usually select last-writer-wins values. | The CRDT retains concurrent alternatives, while the normal model exposes one winner. There is no automatic prose merge here. |
| SQL dependencies | [NoteIdentifierRecord.swift](../LibraryNotesCore/Sources/LibraryNotesCore/KVCRDT/NoteIdentifierRecord.swift) queries JSON, reading-history arrays, tags, sorting fields, and the full-text index. | Keep SQL. Replace the CRDT-specific query schema with ordinary projection tables behind domain queries. |
| Widget integration | [DocumentListViewController.swift](../LibraryNotes/DocumentList/DocumentListViewController.swift) publishes quotes through “Make Preferred Library”; [QuoteWidgetPublisher.swift](../LibraryNotesCore/Sources/LibraryNotesCore/QuoteWidgetPublisher.swift) writes a transactional App Group cache and downsamples covers. | The small cache is useful. Manual publication and dependence on a preferred document bookmark are the parts to replace. |
| Existing interchange | [BookNoteMarkdownExporter.swift](../LibraryNotesCore/Sources/LibraryNotesCore/BookNoteMarkdownExporter.swift), [BookNoteMarkdownImporter.swift](../LibraryNotesCore/Sources/LibraryNotesCore/BookNoteMarkdownImporter.swift), [CLI](../dogeared/Sources/dogeared/main.swift), [format proposal](markdown-export.md) | There is already a useful starting point for text access, but it is not a lossless native format or a continuous file synchronization engine. |
| Review history | [Note+Markdown.swift](../LibraryNotesCore/Sources/LibraryNotesCore/Note+Markdown.swift), [ChallengeTemplateMatcher.swift](../LibraryNotesCore/Sources/LibraryNotesCore/ChallengeTemplateMatcher.swift), [PromptStatistics.swift](../LibraryNotesCore/Sources/LibraryNotesCore/Models/PromptStatistics.swift) | Prompt identities and scheduling state must survive file edits and index rebuilds. They cannot all be regenerated from Markdown. |

The current exporter excludes trashed notes and notes without book metadata. It exports selected bibliographic fields, rating, completed reading dates, body text, and covers. It does not provide a complete backup of note IDs, all book metadata, reading start dates, prompt scheduling, study history, arbitrary embedded assets, or conflicting CRDT values. The importer uses a limited YAML parser and title/author matching; those choices are useful for interchange but insufficient for authoritative files edited continuously.

The CLI also opens databases with `coordinatesFileAccess: false`. Its existence demonstrates that SQLite does not prevent agent access, but the current commands should not become a concurrent editing contract for an open, cloud-backed document. A future CLI should use the same coordinated file operations as the app, while accepting that unrelated external editors may not cooperate with those operations.

The CRDT has substantive value: causal tracking and preservation of concurrent values. Its cost includes the custom schema, domain APIs exposing `ScopedKey` and `Version`, and whole-database memory/snapshot handling. The reason to retire it would be the benefits of the replacement, rather than an assumption that iCloud already supplies equivalent semantics. See the project's [KeyValueCRDT design](https://github.com/bdewey/KeyValueCRDT).

**What Apple provides, and what a package does not establish.**

A document *package* is a directory presented as a single file. Apple's current overview distinguishes packages from bundles and leaves their internal organization to the application. Packaging is a presentation and containment mechanism. [Apple: Files and directories](https://developer.apple.com/documentation/technologyoverviews/files-and-directories)

Apple's archived iCloud guide explicitly describes incremental transfer of changed elements within packages. It separately describes document-version conflicts that applications must handle. Incremental transfer is not a promise of semantic merging, nor evidence that edits to arbitrary package children always compose into a valid document. The source is archived; its transfer explanation should not be treated as a current latency guarantee. [Apple: Designing for Documents in iCloud](https://developer.apple.com/library/archive/documentation/General/Conceptual/iCloudDesignGuide/Chapters/DesigningForDocumentsIniCloud.html)

The practical answer to the proposed equivalence is therefore: a text package improves inspectability and can improve transfer behavior, but “package” alone does not replace a key-value CRDT. Splitting two books into independent files separates their content writes. Two edits to one Markdown file still need a policy, and putting metadata plus prose together changes the conflict granularity relative to the existing separate keys.

Apple documents `UIDocument`/`NSDocument` support for coordination and versions, and `NSFilePresenter`, `NSFileCoordinator`, and `NSFileVersion` for custom arrangements. Its conflict note covers both files and packages, including duplicate names and conflicting versions. A library UI can still use these APIs; it does not need to display a document browser. Mac Catalyst follows the UIKit implementation path, so AppKit's `NSDocument` conflict UI should not be assumed to appear automatically. [Apple: TN2336](https://developer.apple.com/library/archive/technotes/tn2336/_index.html)

iOS/macOS 26 also introduce FileManager sync controls for pausing, resuming, fetching remote versions, and uploading with a conflict policy. These are useful capabilities to evaluate for package workflows, not a text merge engine. They cannot be required by the current iOS 18 deployment target without a fallback. [Apple: FileManager sync controls](https://developer.apple.com/documentation/foundation/filemanager?changes=_3_8)

For maximum compatibility with agents and editors, use an ordinary directory as the live library. Packaging an entire library adds little to its everyday use and can hide its notes from file pickers or tools that skip packages. Keep a package or archive as an optional transport/backup format. Per-note TextBundle export is also reasonable for sharing notes with images; TextBundle specifies packaging, not replication or a library index. [TextBundle specification](https://textbundle.org/spec/)

**A single library is independent of the storage and sync choices.**

The Banktivity article identifies a real lifecycle problem: system features need to locate data even when no document is selected. Its Organizer centralizes discovery while retaining multiple independent ledgers. The later progress report confirms that arrangement. These are useful product precedents, not an Apple requirement that every app use one database. [Original article](https://www.iggsoftware.com/blog/2025/04/filed-away-forever-why-we-built-the-organizer/), [Organizer progress report](https://www.iggsoftware.com/blog/2025/10/building-the-future-of-banktivity-organizer-progress-report/)

For Dogeared, provide one default library and a stable library ID. Open it automatically. Preserve the ability to import old documents and keep archives. Supporting multiple active libraries can wait; avoiding an assumption of global uniqueness outside a library costs little. Multiple windows should share the same library service rather than each owning a separate store lifecycle.

System integration should identify books and quotes by stable IDs, and resolve them through queries independent of visible views. Apple's App Intents sample uses stable, persistent entity identifiers and entity queries. This works with a file-backed library and an index as well as with a database-backed library. [Apple: Accelerating app interactions with App Intents](https://developer.apple.com/documentation/appintents/acceleratingappinteractionswithappintents/)

**Options compared against the actual requirements.**

| Option | Direct editing with arbitrary text tools | Sync responsibility | Local system integration | Assessment |
| --- | --- | --- | --- | --- |
| Keep CRDT; add a default-library service and richer export | Exported copies only unless a bridge is built | Existing CRDT + iCloud Documents | Better discovery; cached content available | Good incremental work, incomplete endpoint for the stated editing requirement. |
| CRDT authoritative with continuous two-way Markdown mirror | Possible | CRDT plus another reconciler between files and database | Good with a shared projection | Highest risk of maintaining two competing representations. Avoid as a permanent design. |
| Markdown/JSON/assets authoritative; local GRDB index; iCloud Drive | Yes | iCloud transports files; app handles local reconciliation and content conflicts | Good for local data; remote freshness is conditional | Recommended prototype and target. |
| SQLiteData/CloudKit authoritative; export and CLI/MCP | Through managed interfaces | Library provides record synchronization; app still owns domain semantics | Natural fit for a local database | Strong fallback if free file editing becomes negotiable. |
| Local authoritative files; custom CKSyncEngine transport | Yes on devices where files are exposed | App maps files, revisions, deletions, and assets to CloudKit | More control over sync callbacks | Plausible later, materially more custom work than the first file prototype. |

**Where SQLiteData fits.**

SQLiteData 1.12.0 is the release examined for the final recommendation. It builds on GRDB and wraps `CKSyncEngine` to synchronize selected tables. Its documented conflict rule is last edit wins per column, with no customizable merge strategy. A Markdown body stored in one column therefore remains one conflict unit. It supports assets and record sharing, but imposes schema constraints: single globally unique primary keys, no additional unique constraints, restricted foreign-key delete actions, and backwards-compatible schema evolution. The guide disallows removing/renaming columns and renaming tables. [SQLiteData 1.12.0 CloudKit guide](https://github.com/pointfreeco/sqlite-data/blob/1.12.0/Sources/SQLiteData/Documentation.docc/Articles/CloudKitSync.md)

Its release manifest uses Swift tools 6.4; the locally selected compiler also reports Swift 6.4. Deployment support for the package as a whole is distinct from availability of its CloudKit APIs. Any adoption should pin a tested release and compile both iOS and Catalyst targets. [Release manifest](https://github.com/pointfreeco/sqlite-data/blob/1.12.0/Package.swift)

For a database-authoritative design, SQLiteData is worth a serious prototype because Dogeared already uses GRDB and SQL. It is not a drop-in sync switch for the existing CRDT tables, and it does not implement a Markdown filesystem reconciler. For a purely derived SQLite index, CloudKit replication would synchronize information that can already be rebuilt from the files. Start with the existing GRDB dependency; consider SQLiteData's query ergonomics separately if they later earn their cost.

If CloudKit is chosen, keep the live SQLite database locally and synchronize records. Do not also replicate that database or the same authoritative content through iCloud Drive. Two transports for the same logical data would require additional loop prevention and conflict semantics.

Apple's higher-level alternatives are SwiftData/Core Data with CloudKit, or CKSyncEngine for an application that supplies its own persistence. CKSyncEngine helps with scheduling and transport but leaves application data mapping and handling to the app. SwiftData's CloudKit integration also has schema restrictions, including unique constraints and relationship optionality. Neither is a native Markdown directory store. Given this repository's SQL investment, adopting SwiftData would add a separate rewrite without fulfilling the file-editing requirement. [Apple: CKSyncEngine session](https://developer.apple.com/videos/play/wwdc2023/10188/), [Apple: SwiftData synchronization](https://developer.apple.com/documentation/swiftdata/syncing-model-data-across-a-persons-devices?changes=_5)

**Proposed file and index boundaries.**

The following is an illustrative layout, not a finalized schema:

```text
Dogeared Library/
  library.json
  notes/
    example-book--<short-id>.md
  assets/
    <note-id>/
      <content-hash>.jpg
  state/
    prompts/<note-id>.json
    review-baselines/<note-id>.json
    reviews/2026/09/<session-id>.json
    deletions/<operation-id>.json
  conflicts/
    <conflict-id>/...

Local App Group container (outside the synchronized directory):
  LibraryIndex.sqlite
  QuoteOfTheDay.sqlite
```

`library.json` contains format version and library identity, not a frequently rewritten list of every book. Each note embeds its full immutable ID. Filenames are readable conveniences; renaming a book or file does not change identity. The native frontmatter must preserve all relevant metadata, with a versioned extension to the existing interchange proposal. It must represent reading starts and finishes, reduced date precision, bibliographic identifiers, note state, and non-book notes. Avoid two independently editable representations of the same field.

Keep the body ordinary Markdown and reference assets with relative links. Preserve unknown frontmatter fields and avoid reformatting untouched text. An editor that adds a valid note without an ID should be supported through a controlled adoption path. Duplicate embedded IDs must be detected and surfaced, not silently collapsed. A copied file with the same ID is ambiguous between an intentional duplicate and a sync conflict.

| Data | Authority | Rebuild rule |
| --- | --- | --- |
| Prose, quotes, book metadata, reading history | Markdown/frontmatter | Parse files. |
| Original cover and inline assets | Asset files | Copy/reference originals; thumbnails are derived. |
| Prompt identity and imported scheduling state | Versioned JSON files | Must be preserved; not inferred solely from current text. |
| New review history | Immutable, uniquely identified session files | Deduplicate by event/session ID, not timestamp. |
| Trash/deletion intent and retained conflicts | Explicit portable state and recovery files | Must survive device changes and index rebuilds. |
| Search, tags, sorting, extracted quote text, thumbnails | Local SQLite index/projection | Rebuild from authoritative content and state. |
| Widget shuffle position, open panes, scroll state | Local preferences/cache | Keep local unless there is a specific product reason to sync. |

There must be exactly one direction of authority: files determine indexed data. App edits go through a file repository, which persists the file and then updates the index. They must not update SQLite and depend on a later exporter to make the authoritative copy current. SQL read models can retain the useful filtering and observation patterns already used by the UIKit app.

Use one serialized reconciliation pipeline per library in the app, and an explicit cross-process ownership strategy for any writers. An actor alone does not coordinate an app and an extension. Start with the app owning indexing and migrations, widgets reading the quote projection, and CLI operations using the file repository. Add richer extension writes only when needed. GRDB documents multiprocess database sharing and database observation; observations inside one process do not by themselves constitute filesystem monitoring. [GRDB documentation](https://github.com/groue/GRDB.swift)

**The file reconciler is the main engineering investment.**

Persist file revisions/content hashes alongside the index, retaining base text where a three-way merge may be useful. Subscribe to file-presenter and iCloud metadata changes, and reconcile on launch and foreground activation. Notifications should trigger reconciliation; they should not be the only record of what exists. Use bounded scans to repair missed/coalesced events. A directory disappearing, permission error, or incomplete cloud download must not be interpreted as deletion of the library.

Before saving from an open editor, compare its base with the latest available file contents under coordinated access. If the file changed externally, reconcile or preserve both versions before replacing anything. Use coordinated safe saves and avoid touching unchanged files. Filesystem coordination handles cooperating local participants; it is not a distributed lock and cannot force an arbitrary editor to follow the protocol.

Start with a conservative conflict policy: preserve both bodies, select an active version explicitly, and surface a recoverable conflict. Add automatic three-way merging only when a common ancestor is actually retained and the merge is unambiguous. Without an ancestor, keep both. Do not claim line-level merging just because the file is text. Even with a clean textual merge, validate structured metadata and cross-field invariants.

Treat malformed YAML or incomplete writes as recoverable input problems. Retain the last valid indexed revision with a visible stale/error state; do not overwrite the user's file to repair it automatically. Retry stable reads, support atomic-replacement saves from editors, and preserve unknown data. Use delayed cleanup for assets: related files can arrive at different times, so an temporarily unreferenced image is not necessarily garbage.

Ordinary file removal must also be supported, but distinguish a confirmed deletion from an unavailable item. Define trash/restore and delete-versus-edit behavior by stable ID, preserving the edited version in a conflict when needed. Durable tombstones or deletion records become necessary if an old cached copy could otherwise recreate a removed note. Do not base that decision solely on missing directory entries in a failed scan.

There is no atomic transaction spanning Markdown, assets, and SQLite over iCloud. Make updates restartable and tolerant of partial arrival. Persist assets before references when the app controls the write; publish related changes to the local index transactionally once validated. If interrupted after a file save but before indexing, the next reconciliation must repair the index without losing the save.

**Spaced repetition needs a separate preservation decision.**

The current prompt keys start with content hashes, and the matcher reuses older keys for identical or similar text. A stateless reparse can therefore change identities and disconnect review history. Preserve existing keys and enough prior prompt content/mapping in portable state to reproduce the matching behavior after rebuilding the index. Explicit prompt IDs in optional Markdown annotations are worth testing, but should not be introduced without testing common editors and duplicate/reordered prompts.

Existing scheduling is not proven reconstructible from the study log. Due dates include random fuzz; settings and bury-related-prompt decisions also affect results. Migration must preserve the current scheduling snapshot, all prompt statistics, and the original log. Do not run the historical log again over an imported snapshot and double-count reviews.

For future reviews, immutable session files avoid two devices appending to the same shared JSON/JSONL file. A deterministic replay model is attractive, but must record everything needed: IDs, order/tie-breaks, scheduler version, relevant settings, bury decisions, and randomness or resolved scheduling outcomes. Prototype this before making schedules disposable. If that is too much scope, preserve authoritative JSON schedule snapshots initially and expose conflicts when the same prompt is studied concurrently. A stronger automatic merge can follow. The migration gate is that every non-derived value survives; it is not that event sourcing must ship immediately.

**Replication and widget freshness.**

Default to a visible library directory in the app's iCloud Documents container, with a local-only library when iCloud is unavailable. Discover it by stable identity and actual container APIs, not hard-coded macOS paths. Never silently merge a newly created local fallback library into a different cloud library after account changes. Supporting arbitrary third-party provider folders can follow once their behavior has been tested separately.

iCloud Drive transports the authoritative files. Every device builds its own index. Download state is part of the model: a cloud placeholder is not an empty note, and cached content is not proof that the latest remote revision has arrived. Provide explicit availability and sync status, retain useful local content, and reconcile before editing when possible.

Keep the current widget's small App Group database and thumbnail strategy. Automatically refresh its projection after successful reconciliation and local writes, then request a timeline reload. Deep links should resolve stable library/note/quote identities rather than rely on a cached document bookmark. Accept existing quote routes through a compatibility resolver during migration.

This improves reliable local access but cannot promise that an external edit immediately appears in an iPhone widget while Dogeared remains suspended. File transport, application indexing, and widget refresh are separate stages. WidgetKit extensions are not continuously active and refreshes are budgeted; CloudKit scheduling is also conditional. Test actual device behavior with the app closed. If fresh remote widget data without launching the app is a hard requirement, this may change the chosen sync architecture. [Apple: Keeping a widget up to date](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date/), [Apple: CKSyncEngine scheduling](https://developer.apple.com/videos/play/wwdc2023/10188/)

**Open-source components worth using or studying.**

| Project | What it contributes | Fit for Dogeared |
| --- | --- | --- |
| [GRDB](https://github.com/groue/GRDB.swift) | SQLite queries, migrations, FTS, observations, and database sharing guidance | Keep as the index foundation; already a direct dependency. |
| [Yams](https://github.com/jpsim/Yams) | Swift YAML parsing through LibYAML | Candidate to replace `SimpleYAMLMapping`. Parsing does not automatically preserve comments or original formatting; test and implement round-trip preservation separately. |
| [FSNotes](https://github.com/glushchenko/fsnotes) | MIT-licensed native Swift app using portable text/Markdown, external editors, and iCloud Drive | Closest Apple-platform product precedent. Study its storage and file-watching paths. It is an application, not a drop-in SQLite-backed library engine. |
| [MarkdownDB](https://github.com/flowershow/markdowndb) | Parses Markdown/frontmatter into a queryable SQL index | Direct precedent for files plus SQLite. It is a JavaScript tool aimed at content applications, not an iOS/Catalyst synchronization library. Useful for agent tooling or design reference. |
| [Sakuin (`sakuin-md`)](https://docs.rs/sakuin-md/0.1.0/sakuin_md/) | Rust API for directory scanning, Markdown/frontmatter parsing, SQLite indexing, queries, and live filesystem watching | Closest narrow indexer found in the follow-up search. Documentation examined at 0.1.0; implementation, license, and Apple compatibility still need validation before adoption. |
| [parc / parc-core](https://github.com/luntta/parc) | MIT-licensed Rust core for Markdown/YAML records, SQLite FTS5, tags, links, history, and a CLI | More complete storage precedent, but opinionated about types, ULID filenames, and vault structure. The inspected `parc-core` manifest reports 0.4.0; the website still advertises 0.1. It is not a proven Apple document adapter. |
| [TextBundle](https://textbundle.org/spec/) | An interoperable text-and-assets package specification | Optional interchange container; does not implement indexing, identity, or merging. |

I did not find a maintained, turnkey Swift package that combines freely editable Markdown, a disposable SQLite index, iCloud coordination, lossless conflicts, and extension lifecycle management. This is a finding within the projects reviewed, not a claim that no such project exists. The practical reuse is GRDB plus a real YAML parser and platform file APIs, with an intentionally narrow Dogeared-specific reconciler.

The follow-up search found substantially closer reusable components than the initial survey, especially Sakuin and parc-core. These deserve evaluation before implementing their equivalent functionality. They have not been built, benchmarked, or tested with concurrent editors or iCloud as part of this research. [parc-core manifest](https://github.com/luntta/parc/blob/main/parc-core/Cargo.toml), [parc index implementation](https://github.com/luntta/parc/blob/main/parc-core/src/index.rs)

Another adjacent project, [centy-io/mdstore](https://github.com/centy-io/mdstore), provides Rust Markdown/frontmatter CRUD and identity conventions. Its published license is PolyForm Noncommercial, so it is not an unrestricted open-source dependency candidate. Its documented scope also differs from a live SQLite index.

The shared pattern should not be mistaken for identical implementations: [Obsidian documents an IndexedDB-backed metadata cache](https://help.obsidian.md/data-storage), while [Tolaria's current architecture documents a JSON cache and supported non-Git folders](https://github.com/refactoringhq/tolaria/blob/main/docs/ARCHITECTURE.md). Git powers additional Tolaria features but is not required for basic note editing in the current implementation. Both still support the relevant architectural principle of authoritative files with derived application state. YAML also supplies syntax, not universal relationship semantics: each app chooses what fields, links, and identifiers mean.

**Would a reusable Swift library be reasonable?**

Yes, as a small package developed through Dogeared, with a contract centered on reliable file editing and indexing. Existing libraries demonstrate that the pattern is reusable; the gap found here is an embeddable Swift implementation that fits Apple's file lifecycle. Starting a new general-purpose sync engine would undermine the simplification goal.

An initial package should cover a scoped directory tree; Markdown/frontmatter parsing with unknown-field preservation; configurable identity extraction; safe file mutations with stale-revision detection; incremental reconciliation; a disposable GRDB index with full-text search and selected metadata projections; change notifications; and diagnostics. App-specific book fields, review scheduling, and widget presentation stay in Dogeared. The Apple I/O boundary handles file coordination, availability, and version notifications. A generic filesystem watcher alone does not supply those guarantees.

Keep tagging simple and preserve other metadata without assigning it meanings. Relationship extraction can be an extension later, and automatic cross-file link rewriting should not be part of the first release. Use one SQLite backend initially. Git should remain an optional history/transport integration, not a prerequisite for reading and editing the library.

Develop this first as a local Swift package consumed by the app and CLI. Prove rebuild equivalence, preservation of unfamiliar YAML, external atomic saves, renames, deletions, incomplete cloud state, and restart recovery. Then stabilize the public API against a second small example such as a generic notes browser before extracting a separate public repository. A published package can begin experimentally; a stable release should follow evidence that these contracts hold. Bridging a Rust core is possible, but it only earns its integration cost if evaluation shows substantially more reusable, proven behavior than a small Swift implementation would provide.

MCP is optional in this design. It could later expose semantic operations such as “mark finished,” “add a quote,” or “start a review,” using the same library service as the app and CLI. It would complement editable files; it would not be required to inspect or edit ordinary notes. There is no need to build an MCP server before validating the storage decision.

**Implementation sequence and decision gates.**

1. **Inventory and define preservation.** Add a read-only audit of a coordinated snapshot of the main library: note and asset counts, all metadata fields, non-book and trashed notes, prompt IDs/stats, review logs, and unresolved CRDT values. Define the native format separately from the public interchange subset. Establish which values are authoritative and how conflicts are retained. Deliverable: a fixture and a completeness checklist tied to actual stored values.

2. **Build a bounded file prototype.** Convert a test copy containing representative books, inline images, duplicate titles, reading history, and study state into a local directory. Parse it into a small GRDB index. Edit and rename files using an external editor; demonstrate that the app sees the changes. Delete the index and recover equivalent domain data. Keep the production app on CRDT. Deliverable: evidence that file round trips, identity, and rebuilding work.

3. **Test transport and failure cases on two devices.** Use an iPhone and Catalyst Mac with iCloud Drive. Test independent-note edits, overlapping edits, rename/edit, delete/edit, duplicate IDs, app suspension, atomic editor saves, incomplete asset arrival, unavailable iCloud, and interrupted indexing. Measure reconciliation and widget freshness on a representative full library. Optionally compare a package to the ordinary folder, but do not depend on undocumented package merging. Deliverable: a go/no-go decision for iCloud Drive and a written conflict policy.

4. **Introduce a library service.** Decouple scenes, queries, and system entry points from `NoteDatabaseDocumentWrapper` and document URLs. Start with the existing backend if that makes the refactor easier. Replace CRDT-valued public APIs with domain values and targeted changes as callers move over. Establish one default library and stable entity IDs. Refresh the widget projection automatically. Deliverable: app and widget behavior no longer depends on manual document selection/publication.

5. **Add an explicit, reversible migration.** Convert a fully downloaded, coordinated source snapshot into a new destination; leave the original `.libnotes` intact. Preserve original note and prompt IDs, complete metadata, original assets, review state/logs, trash, and recoverable conflict versions. Verify counts and semantic values, hash assets, rebuild the index from the destination, and produce a machine-readable report before switching. Convert once and have other devices adopt that same library identity; do not independently convert the same library on every device. Detect and report duplicate/colliding imports. Keep old documents available for recovery and export, and make clear that subsequent edits in the old format do not automatically migrate.

6. **Retire legacy writes after a trial.** Exercise normal reading, editing, study, search, widget rotation, and device switching with backups and a clear rollback procedure. Retain legacy import support. Rollback must account for edits made after migration, either by importing them back or preserving them alongside the untouched source. Remove CRDT dependencies from normal operation only after the trial passes. Add App Intents/Spotlight and optional semantic CLI/MCP operations against the established service.

For implementation changes, validation includes the shared `Dogeared Notes` scheme for generic iOS and Mac Catalyst, focused core tests, and CLI builds where affected. Simulator/unit tests cannot establish iCloud delivery behavior. This research pass inspected code and upstream sources; it did not run an iCloud experiment, benchmark the personal library, or change app code, so no app build was required.

The first storage-format implementation task should be the bounded file prototype and preservation audit. The September 13 phase-one plan can ship the single-library experience before that format work. The later prototype's most important success condition is demonstrating that freely edited files remain the complete authority while the app, study features, and widget stay useful.

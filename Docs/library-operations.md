# Library setup, import, export, and recovery

Dogeared opens one selected library automatically. The iCloud copy is `Documents/dogeared.libnotes` in Dogeared's iCloud Drive container. The local copy is `Application Support/Library/dogeared.libnotes` inside the app container. The selected location changes after a move completes. Other `.libnotes` and `.kvcrdt` files are import sources, not separate editable libraries.

## Set up or adopt a library

On first launch, Dogeared opens an existing library if it finds one. Otherwise it creates a library in iCloud Drive when available, or on this device when iCloud Drive is unavailable. If Dogeared cannot determine whether an existing cloud library is present or cannot download it, use **Retry** when iCloud is available. A timeout does not create a replacement.

When creating a library after an upgrade, Dogeared tries the old document bookmark, the former quotes widget’s preferred document, or a document identified by scene restoration, in that order. The new library gets a copy and leaves the original file intact. If there is no usable source, Dogeared opens the bundled starter library. Use **Bulk Import** to add an older document that wasn’t brought over.

## Import and export

Use **Bulk Import** in the library list, or **File → Import Library…** on Mac, to choose native library files. Each file is inspected and confirmed separately. A native import merges CRDT records by identity, so existing notes can change or be deleted; matching titles with different identities remain separate. Dogeared reports the result for each completed file. Cancelling a later file does not undo files already imported. Opening a `.libnotes` file from Files or Finder leads to this import path and does not change the active library.

Use **Export → Library…** from the library list, or **File → Export Library…** on Mac, for a complete, validated `.libnotes` copy. Keep that export when transferring edits made after adopting an older file: the untouched older file does not acquire later edits. Markdown export is an interchange format and does not retain every native data category.

## Change storage location

On iPhone or iPad, choose **Settings** from the library list menu to open Dogeared's page in the Settings app. On Mac, choose **Dogeared Notes → Settings**. Turn on **Sync Library with iCloud** to copy the local library to iCloud. If a cloud library already exists, Dogeared merges both and keeps recovery copies before selecting the verified cloud result. The original local file remains as a recovery copy. iCloud delivery to other devices is asynchronous. Verify the result on the receiving device before retiring any originals.

Turn off **Sync Library with iCloud** to keep a verified local copy and stop syncing on this device. The iCloud library stays available to your other devices. If an older local canonical file exists, Dogeared backs it up under `Application Support/Library/Recovery/Moves to Local` before replacing it. Export the active library before switching if you need a recovery copy you can access directly.

Dogeared applies the setting when it is active and the library is open. If the move fails, Dogeared reports the error and sets the switch back to the active location.

## Recover an unavailable library

An unavailable, removed, renamed, or account-mismatched selected library enters **Library Unavailable** rather than silently creating a replacement. Use **Retry** after restoring access to the selected file or iCloud account. **Recover from File…** explicitly initializes from a chosen native library; a discovered recovery candidate may also appear as **Recover from _filename_**. Check the source file before choosing it. A numbered iCloud sibling such as `dogeared 2.libnotes` is offered for import into the active library when its content becomes available, while the sibling is retained.

Import and move operations keep private recovery material under `Application Support/Library/Recovery`. Successful import and move history is bounded; unfinished or failed operation material is retained for retry. If an import reports **Import Not Yet Saved**, choose **Retry Save** rather than importing the same file again. An interrupted move is resumed on the next launch when its recorded account still matches. A different iCloud account is never adopted automatically; pending edits are preserved in recovery storage when possible.

## Rollout check

The [phase-one release gates](phase-one-library-implementation-plan.md#11-validation-and-release-gates) require a disposable iCloud test account on an iPhone or iPad and a Catalyst Mac. Use test libraries and retain exports of every source before simulating conflicts, renames, deletion, eviction, account changes, or interrupted moves. Record the source note IDs and representative study, prompt, asset, and Trash data before each scenario, then reopen the selected library and exported recovery copies to compare them afterward. A successful local save or build does not establish that iCloud delivered the same bytes to another device.

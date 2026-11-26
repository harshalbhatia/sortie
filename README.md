# Sortie

Sortie organizes original files in one local Finder folder. It runs on Apple silicon with macOS 26 or later. Every launch opens **Home**. Open a saved folder with **Return**, or use **Choose folder** to select another. Click **Sortie** in the breadcrumb or press **⇧⌘H** to return Home. During setup and destination review, **Back to Home (Esc)** also exits. If you have unapproved edits, you can discard them or keep reviewing.

## Build and open Sortie

Use an Apple silicon Mac with macOS 26 or later, a macOS 26 SDK, the Swift compiler, and Python 3. From the repository root, run:

```sh
sh build.sh release
open build/release/Sortie.app
```

The build uses Apple’s system frameworks and signs the app locally. To try the workflow, choose a local folder that contains copies of a few files. You can preview the proposed destinations before you approve any moves.

Choosing a folder starts a preview. Sortie checks the local APFS disk. Confirm separately that your own sync and backup jobs keep this folder on the Mac, or choose another folder. Approve the top-level category names. Existing project folders are protected.

**Finder spread** shows each original path and its proposed destination. Both trees open for batches with up to 12 files. Larger batches show exceptions first and give examples for collapsed groups. Select a file to highlight its path on both sides. Each destination keeps its number across setup and review. Press **1–9** directly. For larger numbers, press **;**, type the number, and press **Return**. An undecided file has destination keys and **Keep here (0)** in its inspector. **J** and **K** select a file. **Space** opens a local preview, **C** changes its destination, and **T** stages or unstages Finder Trash. **⌘K** opens the commands for the current screen. The fixed approval bar shows how many files will move, go to Trash, or stay. Within the stay count, it shows how many are kept and how many still need a decision. Click the undecided count or press **N** to jump to the next undecided file in both trees. You can approve a batch with decisions still open. It names staged Trash files and lets you unstage them. **⌘↩** approves the displayed batch once.

In **Review destinations**, **Catch-all folder… (⌥M)** lets you send unmatched loose files to **Miscellaneous** or a name you choose. The choice is saved for that source folder when you select **Review Finder changes**. The Finder spread shows each proposed move. The folder is created only when an approved move needs it. Choose **Keep unmatched files here (⌘0)** in the same sheet to turn this off. Smart Organize uses its separately approved destinations.

**Filing instructions… (⌘I)** gives each checked destination an optional description. In the installed app, enter a phrase or a comma-separated list, such as `boarding pass, train ticket` for Trips. Sortie matches whole words in the name or a readable local excerpt. The Apple model build also interprets prose such as “Use Trips for travel bookings. Put reimbursement claims in Expenses.” A blank field uses the usual matches for that destination. Select **Use instructions (⌘↩)** and **Review Finder changes** to see the result. Two matching phrase lists leave the file in **Needs decision**, even with a catch-all. Each source folder saves its own instructions.

**File by file (⌘2)** opens the selected file with its preview and proposed path. Use **J** and **K** to move through the files, **H** to keep one in place, and **⌘Z** to undo a draft edit. **R** or **⌘1** returns to Finder spread with the same file and draft. Approve the batch there.

Sortie also learns from completed moves in this source folder. If you file `Northwind retainer March.pdf` in **Client work**, Sortie can suggest that folder for `Northwind retainer April.pdf`. **Why? (I)** shows when similar files supplied the evidence. Your choices carry more weight than ordinary automatic matches. A confirmed Finder move of a tracked file into another approved destination also counts. Undo withdraws the original example. Files sent to the catch-all and suggestions based on filing history do not supply new examples. Learning uses recurring words in names and file types on this Mac. Written instructions and per-file choices take priority.

Review checks loose files for duplicates as soon as it opens. It also compares new downloads with specific files in its move history, including when only one loose file remains. A match shows the previously filed path and a Reveal action. Press **D** in either view to see the sets. Sortie compares equal-size files locally and verifies the bytes. You can stage a verified exact copy for Finder Trash after choosing its keeper. Matching file data with different or unverified Finder metadata is listed separately for inspection.

The receipt records which files moved, went to Trash, stayed in place, or need attention. Search History by filename or path. **Restore…** on a file preselects that file in the restore sheet. The batch action opens the same sheet with all available files selected. Check the current and original locations, then confirm **Restore N files**. If the original path is occupied, reveal the obstruction and retry after that path is free, or preview a unique name with **Restore as…** and approve that exact path. Sortie preserves both files if the proposed name becomes occupied. Interrupted operations with an uncertain outcome need inspection.

## Future downloads

After a successful manual move, the receipt offers **Smart Organize**. A dated example shows when an arriving file first becomes eligible and which scheduled check can move it. Choose **Not now**, or approve a daily or weekly time for this folder with **Enable**. Automatic filing can move approved matches. Only a manually approved batch can send a file to Finder Trash. An eligible download moves once after the three-day wait. The app tracks arrivals while it runs. An arrival first seen after a gap gets the full wait. Closing the window leaves the menu bar app available. Quitting stops checks. A paused folder shows a backlog before filing resumes. Daily macOS notifications are optional.

Schedule setup shows the filing instructions it will use. Name-only checks match phrases in filenames. The Apple model can use a permitted excerpt when scheduled model access is enabled. Changes to an approved destination’s instructions require a new schedule approval.

To use the same preferences for future arrivals, select **Use this folder’s filing history (H)** in Smart Organize. For an existing schedule, open **Edit schedule** to enable it.

## Local classification

The installed release suggests approved destinations from filenames and file types. During review, a short local text excerpt or the first page of a text-based PDF can identify an invoice, receipt, travel document, or meeting record. It checks document headings and combinations of facts such as “bill to” and “amount due”. An explicit project, client, department, or matter field can match a custom approved folder by its full name. **Folder → Review destinations** offers new file-type categories for approval. It has a local database, sandboxed access to user-selected folders, and app-scoped bookmarks. The signed entitlement list excludes network client and network server access.

The optional model build uses Apple’s Foundation Models framework when the installed model is available. It first tries names and types. It can read bounded local text or the first page of a supported PDF for an unclear document. Each model result must name an approved category and cite evidence from its input. This build has a separate sandbox and asks for its own folder and schedule permissions. Use one build to schedule a given folder.

The release build compiles out Foundation Models. The sandbox check covers direct network access. Verification of Apple’s shared model services on an isolated host is still pending.

## Build and verify

From this directory, run `sh build.sh release` to create the installable app at `build/release/Sortie.app`. Run `sh build.sh development` for the Apple model build. The Mac SDK supplies the frameworks. The build checks the signature and entitlements.

Run `sh Tests/run.sh` for the scanner, evidence checks, store, keyboard workflow, scheduler, executor and Finder spread integration. The tests use disposable files. macOS file coordination and bookmark services must be available. Run `python3 Tests/check_sandbox.py "build/release/Sortie.app"` for the signed package and loopback network check. Run `sh Tests/evaluate.sh acceptance` to evaluate the installed Apple model on synthetic input.

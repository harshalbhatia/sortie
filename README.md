# Sortie

**Tidy a Finder folder without losing track of a single file.**
Sortie proposes where each file should go. You review every move, approve it in one batch, and can restore it later. Everything runs on your Mac.

![macOS 26+](https://img.shields.io/badge/macOS-26%2B-black) ![Apple silicon](https://img.shields.io/badge/Apple-silicon-black) ![No network access](https://img.shields.io/badge/network-none-2ea44f) ![License: Sustainable Use](https://img.shields.io/badge/license-Sustainable%20Use%201.0-blue)

![Finder spread: current paths on the left, proposed paths on the right.](docs/images/finder-spread.webp)

**[Download the latest release](https://github.com/harshalbhatia/sortie/releases/latest)** · [Build from source](#build-from-source)

## Why Sortie

- **Preview first.** Nothing moves until you approve the batch.
- **Fully local.** Apple's on-device model suggests folders. Sandboxed, with no network entitlement. File contents stay on your Mac.
- **Learns from you.** Files you filed before guide new suggestions.
- **Undo anything.** Every batch has a receipt, and you can restore any file in it.

## How it works

```mermaid
flowchart LR
    A[Choose a folder] --> B[Approve destinations]
    B --> C[Review moves<br/>in Finder spread]
    C --> D[Approve batch]
    D --> E[Receipt]
    E -->|Restore| C
    E -.->|optional| F[Smart Organize<br/>daily or weekly]
```

| | |
|---|---|
| ![Destinations](docs/images/destinations.webp) **1. Approve destinations.** Pick the top-level folders. Existing project folders are protected. | ![Finder spread](docs/images/finder-spread.webp) **2. Review moves.** Before and after trees, side by side. |
| ![File by file](docs/images/file-by-file.webp) **3. Go file by file.** Preview each file with its proposed path. | ![Duplicates](docs/images/duplicates.webp) **4. Catch duplicates.** Exact copies are verified byte for byte. |
| ![Receipt](docs/images/receipt.webp) **5. Get a receipt.** See what moved, what went to Trash and what stayed. | ![Restore](docs/images/restore.webp) **6. Restore.** Put any file back where it was. |

## What stays on your Mac

```mermaid
flowchart LR
    F[Files in the chosen folder] --> R[Rules: names, types,<br/>short text excerpt]
    R -->|unclear| M[Apple on-device model]
    R --> S[Suggested destination]
    M --> S
    S --> Y[You approve]
```

- Sandboxed. Access is limited to the folders you choose.
- The release build has **no network client or server entitlement**. A test checks this.
- Suggestions use Apple's on-device model (Foundation Models). Each result must cite evidence from its input. If the model is not available, Sortie uses rules only.

## Keyboard

| Key | Action | Key | Action |
|---|---|---|---|
| `1`–`9` | Choose a destination | `0` | Keep here |
| `J` / `K` | Next / previous file | `Space` | Quick Look |
| `C` | Change destination | `T` | Stage for Trash |
| `N` | Next undecided file | `D` | Duplicate sets |
| `⌘1` / `⌘2` | Finder spread / File by file | `⌘K` | Commands |
| `⌘↩` | Approve batch | `⇧⌘H` | Home |

## Install

Download `Sortie.zip` from [Releases](https://github.com/harshalbhatia/sortie/releases/latest). Unzip it and move **Sortie.app** to Applications.

> The app is signed locally and **not notarized**. If macOS blocks the first launch, open **System Settings → Privacy & Security** and click **Open Anyway**.

Requires macOS 26 or later on Apple silicon. Turn on Apple Intelligence for model suggestions.

## Build from source

Requires the macOS 26 SDK, Swift and Python 3.

```sh
sh build.sh release            # build/release/Sortie.app
sh build.sh development        # build/Sortie.app ("Sortie Model Preview", separate bundle id)
open build/release/Sortie.app
```

## Test

```sh
sh Tests/run.sh                                        # unit and workflow tests
python3 Tests/check_sandbox.py build/release/Sortie.app # signature + no-network check
sh Tests/evaluate.sh acceptance                        # Apple model on synthetic input
```

## License

[Sustainable Use License 1.0](LICENSE). Free for personal and internal business use. A paid product that includes Sortie code needs a separate license.

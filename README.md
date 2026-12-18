<p align="center">
  <img src="docs/images/tilesift-icon.png" width="128" height="128" alt="">
</p>

<h1 align="center">TileSift</h1>

<p align="center">See what’s taking up space on your Mac, find what grew, and review files before moving them to Trash.</p>

<p align="center">
  <a href="https://github.com/jasondaemon/TileSift/releases/download/v1.1/TileSift-v1.1-macOS-universal.zip"><strong>Download TileSift v1.1</strong></a>
  · <a href="https://github.com/jasondaemon/TileSift/releases/tag/v1.1">Release notes and checksum</a><br>
  macOS 14 or later · Apple Silicon and Intel
</p>

![TileSift’s storage map with nested folders sized by disk usage, green free space, and cleanup suggestions](docs/images/tilesift-map.png)

## Install

Unzip the download, move **TileSift.app** to Applications, and open it. The download uses ad hoc signing. If macOS blocks the first launch and you trust the download, open **System Settings → Privacy & Security** and choose **Open Anyway**. [Apple’s first-launch instructions](https://support.apple.com/en-us/102445)

TileSift starts with a read-only scan of the startup Data volume. You can also scan your home folder or choose a folder on another mounted volume.

## Find what’s using space

- **Map** sizes files and folders by their allocated disk space. Double-click a folder to open it, or use the breadcrumb to go back. TileSift can show a saved map while rescanning.
- **Largest Files** ranks files anywhere below the current folder. Use **List** to inspect the current folder’s entries, including ones too small for individual tiles.
- **Search Files** searches the current folder and its subfolders, including files omitted from the map. Click the toolbar magnifying glass, enter a name or wildcard such as `*.dmg`, and choose a minimum size. Results appear as the search runs.
- **Scan Details** shows progress, unreadable entries, skipped mounts, and how measured file allocations compare with reported occupancy.

![Largest Files lists file names, allocated sizes, and paths in descending size order](docs/images/tilesift-largest-files.png)

## See what changed

**What Grew** compares two completed scans of the same location. **New** shows files created since the earlier scan. **Grew** shows items whose on-disk allocation increased. **First seen** shows large files missing from the earlier saved map. Open a row to inspect its folder.

![What Grew compares two scans and lists new files and folders that grew, with the username blurred in file paths](docs/images/tilesift-what-grew.png)

## Review and clean up

- **Review for Cleanup** highlights large folders and common cleanup candidates. Select eligible items in **List** or **Largest Files** to review their paths and estimated allocations before moving them to Trash.
- **Clean Up Junk** previews user diagnostic reports at least 90 days old. You can also include user cache files at least 30 days old. Quit the apps whose caches you plan to clear, then review the matches and confirm which files to move. [Apple’s cache guidance](https://developer.apple.com/documentation/foundation/using-the-file-system-effectively) · [Apple’s Console report guide](https://support.apple.com/guide/console/view-reports-cnsl664be99a/mac)
- **Cleanup History** shows what moved and what was skipped. Reveal an item in Finder Trash or restore it to its original folder. Restore refuses to overwrite an existing item.

Moving a file to Trash keeps it on disk until it’s deleted from Trash. Use **Refresh Free Space** in Scan Details to see the current volume reading and the change since cleanup.

## Disk access and scan totals

If TileSift can’t verify access to protected folders, it offers **Open Full Disk Access**, **Open Files & Folders**, or **Continue with Current Access**. You can adjust access later in **System Settings → Privacy & Security**. Choose **Quit & Reopen** if macOS offers it. An ad hoc signed rebuild may need a fresh Full Disk Access entry.

TileSift counts allocated file blocks and counts hard links once per scan. It skips other mounted filesystems and symbolic links, and measures locally stored cloud files without downloading cloud-only placeholders. The volume map shows **Unscanned space** during a scan and **Accounting difference** after completion. Other volumes, unreadable paths, filesystem overhead, and shared APFS blocks can contribute to that difference.

## Build from source

With the Xcode Command Line Tools installed on macOS 14 or later:

```sh
./build.sh
open 'build/TileSift.app'
```

The default build uses ad hoc signing. For consistent privacy permissions across local rebuilds, use the same signing identity each time:

```sh
DRIVE_CLEANER_SIGNING_IDENTITY='Apple Development: Your Name (TEAMID)' ./build.sh
```

To run a read-only scan from Terminal:

```sh
'build/TileSift.app/Contents/MacOS/TileSift' --scan
'build/TileSift.app/Contents/MacOS/TileSift' --scan "$HOME/Downloads"
```

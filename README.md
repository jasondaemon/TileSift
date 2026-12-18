<p align="center">
  <img src="docs/images/tilesift-icon.png" width="128" height="128" alt="">
</p>

<h1 align="center">TileSift</h1>

<p align="center">See what’s taking up space on your Mac and review files and folders for cleanup.</p>

<p align="center">
  <a href="https://github.com/jasondaemon/TileSift/releases/download/v1.0/TileSift-v1.0-macOS-universal.zip"><strong>Download TileSift v1.0</strong></a><br>
  macOS 14 or later · Apple Silicon and Intel
</p>

![TileSift’s storage map showing nested folders sized by disk usage, free space in green, and cleanup suggestions in the sidebar](docs/images/tilesift-map.png)

## Get started

Download and unzip TileSift, then move it to Applications and open it. If macOS blocks the first launch, follow the instructions in the [v1.0 release notes](https://github.com/jasondaemon/TileSift/releases/tag/v1.0).

After first-run setup, TileSift starts a read-only scan of the startup Data volume.

## Build from source

On macOS 14 or later with the Xcode Command Line Tools installed, run:

```sh
./build.sh
open 'build/TileSift.app'
```

## Full Disk Access

TileSift checks whether it can list local protected folders on every launch. If it cannot verify access, choose **Open Full Disk Access**, configure individual permissions under **Files & Folders**, or choose **Continue with Current Access** for that session. In **System Settings → Privacy & Security → Full Disk Access**, add or enable TileSift. Choose **Quit & Reopen** if macOS offers it. TileSift uses its own bundle identifier so macOS can distinguish it from the earlier Drive Cleaner build. The **Full Disk Access** button in the sidebar is available later.

The default local build uses ad hoc signing. macOS can treat a rebuild as a different app for privacy permissions. If access stops working after a rebuild, remove the old entry from **Full Disk Access**, add the current `build/TileSift.app`, and reopen it. To keep a consistent code identity across builds, use the same Apple Development or Developer ID signing identity each time:

```sh
DRIVE_CLEANER_SIGNING_IDENTITY='Apple Development: Your Name (TEAMID)' ./build.sh
```

## Review and clean up

- TileSift keeps recent scan snapshots locally and shows them while refreshing in the background. Moving an item to Trash or deleting it updates the displayed snapshot immediately. The macOS capacity reading controls the reported free space.
- Results appear while the scan runs. Select items, open folders, or use the breadcrumb while other scans continue in the background. **Stop** leaves any measured results visible as a partial scan. The occupied portion of the storage bar turns green as the current scan progresses.
- The map sizes each box by allocated disk space and shows deeper levels wherever there is room for readable tiles, grouping smaller entries. Double-click a folder or its heading to fill the map with its contents. Use the breadcrumb to return to a parent.
- The volume map shows free space in green and occupied space the scan has not accounted for in gray. During an active or partial scan, the gray area is labeled **Unscanned space**. When the scan completes, **Accounting difference** shows the gap between macOS-reported occupancy and measured file allocations. Other volumes, filesystem overhead, unreadable files, and shared blocks can affect the comparison. Tile details show size and percentage of drive capacity.
- Use **List** for entries too small to see on the map, and **Largest Files** to find large files anywhere within the current folder.
- **Review for Cleanup** uses measured folders from the latest scan of a sidebar location. It surfaces large folders and recognizes names commonly used for caches, logs, downloads, backups, and build data. Choose a folder to inspect its contents. Use the refresh button to update the suggestions after external changes.
- Select an eligible item and choose **Move to Trash…**. Cleanup is available for personal files, supported folders in your user Library, and standalone apps in `/Applications`. Use the vendor's uninstaller for software that supplies one.
- Choose **Delete Last Trashed Item…** to permanently delete the item most recently moved by this window, or open Finder Trash to review older items. Moving an item to Trash keeps it on the volume. Permanent deletion can release space, depending on whether other files or snapshots reference those blocks.

The scanner counts allocated file blocks, skips other mounted filesystems, and does not follow symbolic links inside a scan. It measures locally stored cloud files without downloading cloud-only placeholders. Hard links are counted once per scan. APFS clones and inaccessible paths can make the measured total differ from the volume's reported usage.

The same scanner also runs from Terminal:

```sh
'build/TileSift.app/Contents/MacOS/TileSift' --scan
'build/TileSift.app/Contents/MacOS/TileSift' --scan "$HOME/Downloads"
```

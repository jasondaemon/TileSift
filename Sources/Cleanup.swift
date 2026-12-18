import Darwin
import Foundation

struct TrashedItem {
    let original: StorageItem
    let url: URL
}

enum Cleanup {
    private static let permittedLibraryFolders = [
        "Library/Caches",
        "Library/Logs",
        "Library/Application Support/MobileSync/Backup",
        "Library/Developer/Xcode/DerivedData",
        "Library/Developer/Xcode/Archives"
    ]

    static func userPath(_ path: String) -> String {
        let prefix = StorageScanner.dataVolume + StorageScanner.home + "/"
        if path.hasPrefix(prefix) || path.hasPrefix(StorageScanner.dataVolume + "/Applications/") {
            return String(path.dropFirst(StorageScanner.dataVolume.count))
        }
        return path
    }

    static func eligible(_ item: StorageItem) -> Bool {
        let path = userPath(item.path)
        let home = StorageScanner.home
        let prefix = home + "/"
        guard let identity = item.identity,
              identity.kind == mode_t(S_IFREG) || identity.kind == mode_t(S_IFDIR) else { return false }
        let url = URL(fileURLWithPath: path)
        if url.deletingLastPathComponent().path == "/Applications" {
            return item.isDirectory && url.pathExtension.lowercased() == "app" && path != Bundle.main.bundlePath
        }
        guard path.hasPrefix(prefix) else { return false }
        let components = path.dropFirst(prefix.count).split(separator: "/")
        guard let first = components.first, first != ".Trash" else { return false }
        let protectedRoots = ["Library", "Desktop", "Documents", "Downloads", "Applications",
                              "Movies", "Music", "Pictures", "Public"]
        if components.count == 1, protectedRoots.contains(String(first)) { return false }
        if first == "Library" {
            return permittedLibraryFolders.contains { path.hasPrefix(prefix + $0 + "/") }
        }
        return true
    }

    static func trash(_ item: StorageItem) throws -> TrashedItem? {
        let path = userPath(item.path)
        let url = URL(fileURLWithPath: path, isDirectory: item.isDirectory)
        guard eligible(item),
              url.resolvingSymlinksInPath().path == path,
              FileIdentity.at(path) == item.identity,
              item.identity?.device == FileIdentity.at(StorageScanner.home)?.device else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "The item changed or is outside the supported cleanup locations. Scan the folder again."
            ])
        }
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        guard let destination = destination as URL? else { return nil }
        return TrashedItem(original: item, url: destination)
    }

    static func deleteFromTrash(_ item: TrashedItem) throws {
        let trash = StorageScanner.home + "/.Trash"
        let path = item.url.path
        guard item.url.deletingLastPathComponent().path == trash,
              item.url.resolvingSymlinksInPath().path == path,
              let identity = item.original.identity,
              FileIdentity.at(path) == identity else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [
                NSLocalizedDescriptionKey: "The item could not be verified in your Trash."
            ])
        }
        guard removefile(path, nil, removefile_flags_t(REMOVEFILE_RECURSIVE)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

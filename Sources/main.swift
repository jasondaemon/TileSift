import Foundation

let arguments = CommandLine.arguments
if arguments.count > 1, arguments[1] == "--scan" {
    let path = arguments.count > 2 ? arguments[2] : StorageScanner.dataVolume
    let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().path
    do {
        let result = try StorageScanner.scan(root)
        if let space = VolumeSpace(root) {
            print("Disk capacity: \(formatBytes(space.capacity)) total · \(formatBytes(space.used)) occupied · \(formatBytes(space.available)) available")
        }
        print("Scanned \(root): \(formatBytes(result.bytes)) allocated across \(result.visited) entries")
        print("\(result.unreadable) unreadable entries · \(result.mountPoints) other filesystems skipped · \(result.cloudPlaceholders) cloud placeholders")
        for (heading, items) in [("Immediate items", result.folders), ("Largest files", result.largest)] {
            print("\n\(heading)")
            for item in items.prefix(20) { print("\(formatBytes(item.bytes))\t\(item.path)") }
        }
        print("\nReview for Cleanup")
        for folder in result.review {
            print("\(formatBytes(folder.bytes))\t\(folder.kind.rawValue)\t\(folder.path)")
        }
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
} else {
    TileSiftApp.main()
}

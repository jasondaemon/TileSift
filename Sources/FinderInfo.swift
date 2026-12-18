import AppKit
import Carbon

@MainActor
enum FinderInfo {
    private static let script = NSAppleScript(source: """
        on showinfo(filePath)
            set selectedItem to POSIX file filePath as alias
            tell application id "com.apple.finder"
                open information window of selectedItem
                activate
            end tell
        end showinfo
        """)

    static func show(_ url: URL) throws {
        guard let script else { throw CocoaError(.featureUnsupported) }

        // Pass the path as data so filenames cannot affect the script.
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
                                           eventID: AEEventID(kASSubroutineEvent),
                                           targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "showinfo"), forKeyword: AEKeyword(keyASSubroutineName))
        let arguments = NSAppleEventDescriptor.list()
        arguments.insert(NSAppleEventDescriptor(string: url.path), at: 1)
        event.setParam(arguments, forKeyword: AEKeyword(keyDirectObject))

        var error: NSDictionary?
        script.executeAppleEvent(event, error: &error)
        if let error {
            let message = error[NSAppleScript.errorMessage] as? String ?? "Finder could not open Get Info."
            let code = error[NSAppleScript.errorNumber] as? Int ?? 0
            throw NSError(domain: NSOSStatusErrorDomain, code: code,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
}

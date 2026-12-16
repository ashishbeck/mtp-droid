import Darwin
import Foundation
import IOKit

/// Says which app has the phone when we can't open it, e.g. "Preview is using the phone…", or nil if macOS doesn't say.
/// macOS records an interface's exclusive owner in the I/O registry as "pid 812, ptpcamerad".
func whoHasThePhone(_ usb: USBCandidate) -> String? {
    guard let owner = interfaceOwner(usb) else { return nil }
    let parts = owner.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count == 2, parts[0].hasPrefix("pid "), let pid = pid_t(parts[0].dropFirst(4)) else { return nil }
    // Image Capture, Photos and Preview reach cameras (which is what an Android phone looks like) through
    // macOS's camera service, ptpcamerad, so it holds the phone on behalf of whichever of them is open.
    if parts[1] == "ptpcamerad" {
        let open = Set(allProcessIDs().compactMap { appName($0, mainProgramOnly: true) })
            .intersection(["Image Capture", "Photos", "Preview"]).sorted()
        guard !open.isEmpty else {
            // It keeps the phone for up to a minute after the last of those apps quits.
            return "macOS's camera service still has the phone after Image Capture, Photos or Preview used it. It usually lets go within a minute."
        }
        let names = open.count == 1 ? open[0] : open.dropLast().joined(separator: ", ") + " and " + open.last!
        return "\(names) \(open.count == 1 ? "is" : "are") using the phone. Quit \(open.count == 1 ? "it" : "them") to use MTPdroid."
    }
    return "\(appName(pid) ?? parts[1]) is using the phone. Quit it to use MTPdroid."
}

/// The "UsbExclusiveOwner" macOS records on the phone's MTP interface.
private func interfaceOwner(_ usb: USBCandidate) -> String? {
    guard let matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary? else { return nil }
    // IOPropertyMatch compares plain properties; top-level USB keys only match in Apple's fixed USB combinations.
    matching["IOPropertyMatch"] = ["idVendor": usb.descriptor.idVendor, "idProduct": usb.descriptor.idProduct,
                                   "bInterfaceNumber": usb.interface]
    var iterator: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return nil }
    defer { IOObjectRelease(iterator) }
    while case let service = IOIteratorNext(iterator), service != 0 {
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "UsbExclusiveOwner" as CFString, kCFAllocatorDefault, 0)
        if let owner = value?.takeRetainedValue() as? String { return owner }
    }
    return nil
}

/// The app a process belongs to, from the outermost ".app" in its path: helpers inside
/// "Android File Transfer.app" count as Android File Transfer. Nil for processes outside an app.
/// With `mainProgramOnly`, only the app itself counts, not its widgets and background helpers.
private func appName(_ pid: pid_t, mainProgramOnly: Bool = false) -> String? {
    var path = [UInt8](repeating: 0, count: Int(4 * MAXPATHLEN))
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
    let parts = String(decoding: path.prefix { $0 != 0 }, as: UTF8.self).split(separator: "/")
    guard let app = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
    if mainProgramOnly, parts.count != app + 4 || parts[app + 1] != "Contents" || parts[app + 2] != "MacOS" { return nil }
    return String(parts[app].dropLast(4))
}

private func allProcessIDs() -> [pid_t] {
    var pids = [pid_t](repeating: 0, count: 4096)
    let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    return Array(pids.prefix(max(0, Int(count))))
}

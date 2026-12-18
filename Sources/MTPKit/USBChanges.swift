import Foundation
import IOKit

/// Yields whenever a USB device is plugged in or removed (a phone switching USB mode does both),
/// so the app can look for the phone at once instead of on its next check.
public func usbChanges() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
        let port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, DispatchQueue(label: "MTPdroid.usb-changes"))
        let box = Unmanaged.passRetained(ContinuationBox(continuation))
        let iterators = [kIOFirstMatchNotification, kIOTerminatedNotification].map { type in
            var iterator: io_iterator_t = 0
            IOServiceAddMatchingNotification(port, type, IOServiceMatching("IOUSBHostDevice"), { context, iterator in
                drain(iterator)  // reading the iterator re-arms the notification
                Unmanaged<ContinuationBox>.fromOpaque(context!).takeUnretainedValue().continuation.yield()
            }, box.toOpaque(), &iterator)
            drain(iterator)  // arms it; devices already plugged in aren't changes
            return iterator
        }
        nonisolated(unsafe) let unsafePort = port  // only touched again here, once the stream has ended
        continuation.onTermination = { _ in
            iterators.forEach { IOObjectRelease($0) }
            IONotificationPortDestroy(unsafePort)
            box.release()
        }
    }
}

private final class ContinuationBox: Sendable {
    let continuation: AsyncStream<Void>.Continuation
    init(_ continuation: AsyncStream<Void>.Continuation) { self.continuation = continuation }
}

private func drain(_ iterator: io_iterator_t) {
    while case let service = IOIteratorNext(iterator), service != 0 { IOObjectRelease(service) }
}

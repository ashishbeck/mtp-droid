// MTP (PTP over USB bulk endpoints) on top of libusb: one session, one transaction at a time.
import CLibUSB
import Foundation

public struct MTPError: Error, CustomStringConvertible, Sendable {
    public let description: String
    /// Why the phone can't be used, for the app to explain with more than `description`'s text.
    public var reason: Reason?

    public init(_ description: String, reason: Reason? = nil) {
        self.description = description
        self.reason = reason
    }

    public enum Reason: Sendable {
        case noPhone              // nothing on USB in File transfer mode
        case noStorage            // found, but sharing no storage: it's locked, or set to Charging only (the S23 looks the same)
        case heldBy([HoldingApp]) // these apps have the phone; empty when macOS doesn't say which
        case heldByCameraService(pid_t)  // macOS's camera service, for a while after Image Capture, Photos or Preview quit
    }
}

let usbReady = libusb_init(nil) == 0

func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
func le16(_ v: UInt16) -> [UInt8] { [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8)] }

/// MTP string: a count of UTF-16 units including the trailing NUL (0 for an empty string), then the units.
func mtpString(_ s: String) throws -> [UInt8] {
    // Precomposed (NFC), as Android and Linux expect: Mac file URLs can hand us "u" + combining "¨" for "ü".
    let units = Array(s.precomposedStringWithCanonicalMapping.utf16)
    if units.isEmpty { return [0] }
    guard units.count < 255 else { throw MTPError("Name too long for MTP (254 characters at most): \(s)") }
    return [UInt8(units.count + 1)] + units.flatMap(le16) + le16(0)
}

/// Reads MTP's little-endian data. Everything is bounds-checked: the bytes come from the phone.
struct Reader {
    let bytes: [UInt8]
    var pos = 0

    mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, pos + n <= bytes.count else { throw MTPError("Truncated MTP data from the phone.") }
        defer { pos += n }
        return bytes[pos..<pos + n]
    }
    mutating func uint(_ n: Int) throws -> UInt64 { try take(n).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func u16() throws -> UInt16 { UInt16(try uint(2)) }
    mutating func u32() throws -> UInt32 { UInt32(try uint(4)) }

    mutating func string() throws -> String {
        let units = try take(Int(try uint(1)) * 2)
        let codes = stride(from: units.startIndex, to: units.endIndex, by: 2).map { UInt16(units[$0]) | UInt16(units[$0 + 1]) << 8 }
        return String(decoding: codes.prefix(while: { $0 != 0 }), as: UTF16.self)
    }

    mutating func skip(type: UInt16) throws {
        let sizes = [1, 1, 2, 2, 4, 4, 8, 8, 16, 16]  // INT8 ... UINT128
        switch type {
        case 0xFFFF: _ = try string()
        case 1...10: _ = try take(sizes[Int(type) - 1])
        case 0x4001...0x400A: _ = try take(Int(try u32()) * sizes[Int(type & 0xFF) - 1])
        default: throw MTPError(String(format: "Unknown MTP data type 0x%04x from the phone.", type))
        }
    }
}

/// Merges a GetObjectPropList answer into `entries`, keyed by object handle.
func parsePropList(_ data: [UInt8], into entries: inout [UInt32: Entry]) throws {
    var r = Reader(bytes: data)
    for _ in 0..<(try r.u32()) {
        let handle = try r.u32(), prop = try r.u16(), type = try r.u16()
        func update(_ change: (inout Entry) throws -> Void) rethrows {
            try change(&entries[handle, default: Entry(id: handle, name: "", size: 0, isFolder: false)])
        }
        switch (prop, type) {
        case (0xDC01, 0x0006): try update { $0.storage = try r.u32() }                // StorageID
        case (0xDC02, 0x0004): try update { $0.isFolder = try r.u16() == 0x3001 }     // ObjectFormat: Association
        case (0xDC04, 0x0008): try update { $0.size = try r.uint(8) }                 // ObjectSize
        case (0xDC07, 0xFFFF): try update { $0.name = try r.string() }               // ObjectFileName
        case (0xDC09, 0xFFFF): try update { $0.modified = mtpDate(try r.string()) }  // DateModified
        default: try r.skip(type: type)
        }
    }
}

/// MTP's DateTime string, "YYYYMMDDThhmmss" plus optional tenths and zone. Android sends the phone's local
/// time with no zone, read here as the Mac's local time.
// shortcut: honours a "Z" suffix but not "+hhmm" offsets; Android sends neither, add offsets if a device does.
func mtpDate(_ s: String) -> Date? {
    let c = Array(s.utf8)
    guard c.count >= 15, (0..<15).allSatisfy({ $0 == 8 ? c[$0] == UInt8(ascii: "T") : (48...57).contains(c[$0]) }) else { return nil }
    func n(_ r: Range<Int>) -> Int { Int(String(decoding: c[r], as: UTF8.self))! }  // all digits, checked above
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = s.hasSuffix("Z") ? .gmt : .current
    return calendar.date(from: DateComponents(year: n(0..<4), month: n(4..<6), day: n(6..<8),
                                              hour: n(9..<11), minute: n(11..<13), second: n(13..<15)))
}

/// Outgoing data phase: its length and a function that fills a buffer and returns how many bytes it wrote.
struct Outgoing {
    let length: UInt64
    let fill: (UnsafeMutableRawBufferPointer) throws -> Int

    static func bytes(_ data: [UInt8]) -> Outgoing {
        var offset = 0
        return Outgoing(length: UInt64(data.count)) { buffer in
            let n = min(buffer.count, data.count - offset)
            buffer.copyBytes(from: data[offset..<offset + n])
            offset += n
            return n
        }
    }
}

/// A USB interface that looks like MTP: still-image class 6, or Android's vendor class 0xFF/0xFF/0 with
/// bulk in, bulk out and interrupt endpoints (ADB is 0xFF/0x42; serial adapters have no interrupt endpoint).
public final class USBCandidate {
    let device: OpaquePointer
    let descriptor: libusb_device_descriptor
    let interface: Int32
    let inEndpoint: UInt8
    let outEndpoint: UInt8
    let maxPacket: Int

    private init(device: OpaquePointer, descriptor: libusb_device_descriptor, interface: Int32, inEndpoint: UInt8, outEndpoint: UInt8, maxPacket: Int) {
        self.device = libusb_ref_device(device)
        self.descriptor = descriptor
        self.interface = interface
        self.inEndpoint = inEndpoint
        self.outEndpoint = outEndpoint
        self.maxPacket = maxPacket
    }

    deinit { libusb_unref_device(device) }

    /// True for two interfaces of one device, and for the same device found twice.
    public func isSameDevice(as other: USBCandidate) -> Bool { device == other.device }

    public static func all() throws -> [USBCandidate] {
        guard usbReady else { throw MTPError("Could not start libusb.") }
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(nil, &list)
        guard count >= 0 else { throw MTPError("Could not list USB devices (libusb error \(count)).") }
        defer { libusb_free_device_list(list, 1) }
        var found: [USBCandidate] = []
        for device in UnsafeBufferPointer(start: list, count: count).compactMap({ $0 }) {
            var descriptor = libusb_device_descriptor()
            var config: UnsafeMutablePointer<libusb_config_descriptor>?
            guard libusb_get_device_descriptor(device, &descriptor) == 0,
                  libusb_get_active_config_descriptor(device, &config) == 0, let config else { continue }
            defer { libusb_free_config_descriptor(config) }
            for i in 0..<Int(config.pointee.bNumInterfaces) where config.pointee.interface[i].num_altsetting > 0 {
                let alt = config.pointee.interface[i].altsetting[0]
                let isMTP = alt.bInterfaceClass == 6
                    || (alt.bInterfaceClass == 0xFF && alt.bInterfaceSubClass == 0xFF && alt.bInterfaceProtocol == 0)
                let endpoints = UnsafeBufferPointer(start: alt.endpoint, count: Int(alt.bNumEndpoints))
                let bulk = endpoints.filter { $0.bmAttributes & 3 == 2 }
                guard isMTP, endpoints.contains(where: { $0.bmAttributes & 3 == 3 }),
                      let inEP = bulk.first(where: { $0.bEndpointAddress & 0x80 != 0 }),
                      let outEP = bulk.first(where: { $0.bEndpointAddress & 0x80 == 0 }) else { continue }
                found.append(USBCandidate(device: device, descriptor: descriptor, interface: Int32(alt.bInterfaceNumber),
                                          inEndpoint: inEP.bEndpointAddress, outEndpoint: outEP.bEndpointAddress,
                                          maxPacket: Int(outEP.wMaxPacketSize & 0x7FF)))
            }
        }
        return found
    }

    /// "Manufacturer Product (vvvv:pppp)", read from the device's USB strings.
    public var label: String {
        var strings: [String] = []
        var opened: OpaquePointer?
        if libusb_open(device, &opened) == 0, let opened {
            defer { libusb_close(opened) }
            for index in [descriptor.iManufacturer, descriptor.iProduct] where index != 0 {
                var text = [UInt8](repeating: 0, count: 256)
                let n = libusb_get_string_descriptor_ascii(opened, index, &text, Int32(text.count))
                if n > 0 { strings.append(String(decoding: text.prefix(Int(n)), as: UTF8.self)) }
            }
        }
        let name = strings.isEmpty ? "USB device" : strings.joined(separator: " ")
        return name + String(format: " (%04x:%04x)", descriptor.idVendor, descriptor.idProduct)
    }
}

final class MTPSession {
    private static let chunk = 1 << 20  // a multiple of every USB max packet size, so only the last write is short
    private let handle: OpaquePointer
    private let usb: USBCandidate
    private var transactionID: UInt32 = 0
    private var buffer = [UInt8](repeating: 0, count: MTPSession.chunk)

    init(_ usb: USBCandidate, busyHint: String) throws {
        var opened: OpaquePointer?
        guard libusb_open(usb.device, &opened) == 0, let opened else {
            throw whoHasThePhone(usb) ?? MTPError("Found a phone but could not open it.\n" + busyHint)
        }
        guard libusb_claim_interface(opened, usb.interface) == 0 else {
            libusb_close(opened)
            throw whoHasThePhone(usb) ?? MTPError("The phone is in use by another app.\n" + busyHint, reason: .heldBy([]))
        }
        handle = opened
        self.usb = usb
        drainStaleData()
        do {
            try run(0x1002, [1])  // OpenSession
        } catch {
            // After an upload was cut off, the phone answers the first OpenSession with General Error; the second works.
            drainStaleData()
            try run(0x1002, [1])
        }
    }

    /// A copy cut off mid-transfer (the app quit or crashed, the cable still in) leaves the phone sending the rest
    /// of that chunk. Read until it goes quiet, or OpenSession's answer would arrive behind that stale data.
    private func drainStaleData() {
        var got: Int32 = 0
        for _ in 0..<64 {  // 64 MB at most: a chunk is 16 MB
            let rc = buffer.withUnsafeMutableBufferPointer {
                libusb_bulk_transfer(handle, usb.inEndpoint, $0.baseAddress, Int32($0.count), &got, 200)
            }
            if rc != 0 { return }  // LIBUSB_ERROR_TIMEOUT: nothing left
        }
    }

    deinit {
        _ = try? run(0x1003, [])  // CloseSession
        libusb_release_interface(handle, usb.interface)
        libusb_close(handle)
    }

    /// Runs an operation that answers with data and returns all of it.
    func data(_ code: UInt16, _ params: [UInt32]) throws -> [UInt8] {
        var bytes: [UInt8] = []
        try run(code, params, receive: { bytes += $0 })
        return bytes
    }

    /// Runs one MTP operation: command, optional data phase either way, response. Returns the response parameters.
    @discardableResult
    func run(_ code: UInt16, _ params: [UInt32], send: Outgoing? = nil,
             receive: ((UnsafeRawBufferPointer) throws -> Void)? = nil) throws -> [UInt32] {
        transactionID += 1
        var command = le(UInt32(12 + 4 * params.count)) + le16(1) + le16(code) + le(transactionID)
        for p in params { command += le(p) }
        try command.withUnsafeMutableBufferPointer { try write($0.baseAddress, $0.count) }
        if let send { try sendData(code, send) }
        while true {
            var got = try read()
            while got == 0 { got = try read() }  // zero-length packet that ended the previous data phase
            var header = Reader(bytes: Array(buffer[0..<min(got, 12)]))
            let length = try header.u32(), type = try header.u16(), response = try header.u16()
            guard length >= 12 else { throw MTPError("Bad MTP container length \(length) from the phone.") }
            switch type {
            case 2:
                try receiveData(length: length, firstRead: got, into: receive)
            case 3:
                // 0x201E "session already open" is fine: a previous run didn't close its session.
                guard response == 0x2001 || (code == 0x1002 && response == 0x201E) else {
                    throw MTPError(String(format: "The phone refused operation 0x%04x: %@", code, MTPSession.describe(response)))
                }
                var r = Reader(bytes: Array(buffer[12..<min(got, Int(length))]))
                return try (0..<(r.bytes.count / 4)).map { _ in try r.u32() }
            default:
                throw MTPError("Unexpected MTP container type \(type) from the phone.")
            }
        }
    }

    static func describe(_ response: UInt16) -> String {
        let known: [UInt16: String] = [0x2009: "no such file", 0x200C: "phone storage is full",
                                       0x200D: "file is write-protected", 0x200E: "storage is read-only",
                                       0x2019: "phone is busy", 0xA801: "property not supported"]
        return known[response] ?? String(format: "response 0x%04x", response)
    }

    private func receiveData(length: UInt32, firstRead: Int, into receive: ((UnsafeRawBufferPointer) throws -> Void)?) throws {
        func deliver(_ range: Range<Int>) throws {
            try buffer.withUnsafeBytes { try receive?(UnsafeRawBufferPointer(rebasing: $0[range])) }
        }
        // Data of 4 GB or more announces length 0xFFFFFFFF and runs until a short USB packet.
        let expected: UInt64? = length == 0xFFFF_FFFF ? nil : UInt64(length) - 12
        try deliver(12..<firstRead)
        var received = UInt64(firstRead - 12)
        var lastWasFull = firstRead == buffer.count
        while expected.map({ received < $0 }) ?? lastWasFull {
            let n = try read()
            if expected != nil, n == 0 { throw MTPError("The phone stopped sending data early.") }
            try deliver(0..<n)
            received += UInt64(n)
            lastWasFull = n == buffer.count
        }
        if let expected, received != expected {
            throw MTPError("The phone sent \(received) bytes after announcing \(expected).")
        }
    }

    private func sendData(_ code: UInt16, _ out: Outgoing) throws {
        let total = 12 + out.length
        // The header shares packets with the payload: a 12-byte write on its own is a short packet and ends the phase.
        let header = le(total > 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(total)) + le16(2) + le16(code) + le(transactionID)
        var sent: UInt64 = 0
        while sent < total {
            let n = try buffer.withUnsafeMutableBytes { raw -> Int in
                var used = 0
                if sent == 0 {
                    raw.copyBytes(from: header)
                    used = header.count
                }
                while used < raw.count, sent + UInt64(used) < total {
                    let room = min(raw.count - used, Int(total - sent - UInt64(used)))
                    let filled = try out.fill(UnsafeMutableRawBufferPointer(rebasing: raw[used..<used + room]))
                    guard filled > 0 else { throw MTPError("The file got shorter while it was being sent.") }
                    used += filled
                }
                return used
            }
            try buffer.withUnsafeMutableBufferPointer { try write($0.baseAddress, n) }
            sent += UInt64(n)
        }
        // A data phase that ends exactly on a packet boundary needs a zero-length packet to mark its end.
        if total % UInt64(usb.maxPacket) == 0 { try buffer.withUnsafeMutableBufferPointer { try write($0.baseAddress, 0) } }
    }

    private func write(_ pointer: UnsafeMutablePointer<UInt8>?, _ count: Int) throws {
        var sent: Int32 = 0
        let rc = libusb_bulk_transfer(handle, usb.outEndpoint, pointer, Int32(count), &sent, 60_000)
        guard rc == 0, sent == count else { throw usbError("write", rc) }
    }

    private func read() throws -> Int {
        var got: Int32 = 0
        let rc = buffer.withUnsafeMutableBufferPointer {
            libusb_bulk_transfer(handle, usb.inEndpoint, $0.baseAddress, Int32($0.count), &got, 120_000)
        }
        guard rc == 0 else { throw usbError("read", rc) }
        return Int(got)
    }

    /// The phone vanishing (unplugged, or switched to Charging only) gets a reason, so the app shows its connect screen.
    private func usbError(_ what: String, _ rc: Int32) -> MTPError {
        rc == LIBUSB_ERROR_NO_DEVICE.rawValue ? MTPError("The phone was disconnected.", reason: .noPhone)
            : MTPError("USB \(what) failed: \(String(cString: libusb_error_name(rc)))")
    }

    func isOn(_ other: USBCandidate) -> Bool { other.isSameDevice(as: usb) }

    /// Whether the device this session opened is still on USB. Switching the phone to Charging only (or back)
    /// re-attaches it as a new device, so a phone being plugged in doesn't mean this session still works.
    var isAttached: Bool {
        var list: UnsafeMutablePointer<OpaquePointer?>?
        let count = libusb_get_device_list(nil, &list)
        guard count >= 0 else { return false }
        defer { libusb_free_device_list(list, 1) }
        return UnsafeBufferPointer(start: list, count: count).contains { $0 == usb.device }
    }
}

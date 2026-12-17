import Foundation
import Testing
@testable import MTPKit

@Test func propListMergesPropertiesAndSkipsUnknownOnes() throws {
    // Object 7 gets a name, a size, an unrelated array property to skip, and the folder format; object 8 just a name.
    var d = le(5)
    d += le(7) + le16(0xDC07) + le16(0xFFFF) + (try mtpString("A.jpg"))
    d += le(7) + le16(0xDC04) + le16(0x0008) + le(42) + le(1)  // 4294967338: sizes over 4 GB survive
    d += le(7) + le16(0xDC99) + le16(0x4004) + le(2) + le16(1) + le16(2)
    d += le(7) + le16(0xDC02) + le16(0x0004) + le16(0x3001)
    d += le(8) + le16(0xDC07) + le16(0xFFFF) + (try mtpString("ünï 📷.mp4"))
    var entries: [UInt32: Entry] = [:]
    try parsePropList(d, into: &entries)
    #expect(entries[7] == Entry(id: 7, name: "A.jpg", size: 4_294_967_338, isFolder: true))
    #expect(entries[8]?.name == "ünï 📷.mp4")
}

@Test func truncatedDataThrowsInsteadOfCrashing() throws {
    var entries: [UInt32: Entry] = [:]
    #expect(throws: MTPError.self) { try parsePropList(le(1) + le(7) + le16(0xDC07), into: &entries) }
    var r = Reader(bytes: [9, 0x41, 0])  // claims 9 UTF-16 units, has half of one
    #expect(throws: MTPError.self) { try r.string() }
}

@Test func namesFromThePhoneCantEscapeTheDestinationFolder() {
    #expect(safeFileName("../../.ssh/authorized_keys") == ".._.._.ssh_authorized_keys")
    #expect(safeFileName("..") == "unnamed")
    #expect(safeFileName("") == "unnamed")
    #expect(safeFileName("IMG_0001.jpg") == "IMG_0001.jpg")
}

@Test func offsetsPast4GBSplitIntoLowAndHighHalves() {
    #expect(split(0) == [0, 0])
    #expect(split(0xFFFF_FFFF) == [0xFFFF_FFFF, 0])
    #expect(split(0x1_0000_0010) == [0x10, 1])  // 4 GB + 16 bytes
}

@Test func namesGoToThePhonePrecomposed() throws {
    let decomposed = "u\u{0308}.txt"  // "ü" as u + combining diaeresis
    var r = Reader(bytes: try mtpString(decomposed))
    #expect(try r.string().unicodeScalars.count == 5)  // "ü" as one scalar: ü . t x t
}

@Test func emptyStringIsOneZeroByte() throws {
    #expect(try mtpString("") == [0])
    var r = Reader(bytes: try mtpString("") + mtpString("x"))
    #expect(try r.string() == "")
    #expect(try r.string() == "x")
}

@Test func datesFromThePhoneAreLocalTimeUnlessMarkedUTC() throws {
    let d = le(1) + le(7) + le16(0xDC09) + le16(0xFFFF) + (try mtpString("20261217T145602"))
    var entries: [UInt32: Entry] = [:]
    try parsePropList(d, into: &entries)
    let local = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: try #require(entries[7]?.modified))
    #expect([local.year, local.month, local.day, local.hour, local.minute, local.second] == [2026, 12, 17, 14, 56, 2])
    #expect(mtpDate("20261217T145602.5Z") == Date(timeIntervalSince1970: 1_797_519_362))
    for bad in ["", "2026", "2026-12-17T14:56", "20261217X145602", "+0261217T145602", "2026T217T145602"] {
        #expect(mtpDate(bad) == nil)
    }
}

@Test func sortingKeepsFoldersOnTopAndBreaksTiesByName() {
    let old = Date(timeIntervalSince1970: 0), new = Date(timeIntervalSince1970: 1)
    let list = [
        Entry(id: 1, name: "b.txt", size: 5, isFolder: false, modified: new),
        Entry(id: 2, name: "Zed", size: 0, isFolder: true),
        Entry(id: 3, name: "a10.txt", size: 5, isFolder: false, modified: old),
        Entry(id: 4, name: "a9.txt", size: 9, isFolder: false),
        Entry(id: 5, name: "Alpha", size: 0, isFolder: true),
    ]
    #expect(list.sorted(by: "name", ascending: true).map(\.id) == [5, 2, 4, 3, 1])  // a9 before a10, like Finder
    #expect(list.sorted(by: "name", ascending: false).map(\.id) == [2, 5, 1, 3, 4])
    #expect(list.sorted(by: "size", ascending: false).map(\.id) == [2, 5, 4, 1, 3])
    #expect(list.sorted(by: "modified", ascending: false).map(\.id) == [2, 5, 1, 3, 4])  // no date sorts as oldest
}

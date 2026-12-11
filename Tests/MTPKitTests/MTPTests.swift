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

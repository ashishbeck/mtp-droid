import Testing
@testable import MTPKit

@Test func walkFollowsFoldersAndStopsAtFiles() {
    let tree: [UInt32: [Entry]] = [
        rootID: [Entry(id: 1, name: "DCIM", size: 0, isFolder: true), Entry(id: 2, name: "a.txt", size: 3, isFolder: false)],
        1: [Entry(id: 3, name: "Camera", size: 0, isFolder: true)],
    ]
    let children = { (id: UInt32) in tree[id] ?? [] }
    #expect(walk(["DCIM", "Camera"], children: children)?.id == 3)
    #expect(walk([], children: children)?.id == rootID)
    #expect(walk(["a.txt"], children: children)?.id == 2)
    #expect(walk(["a.txt", "x"], children: children) == nil)
    #expect(walk(["Missing"], children: children) == nil)
}

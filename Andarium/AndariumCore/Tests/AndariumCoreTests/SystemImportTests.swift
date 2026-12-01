// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import Testing

@testable import AndariumCore

@Suite struct SystemImportTests {
    private let scratch: URL
    private var carried: URL { scratch.appendingPathComponent("carried") }
    private var library: URL { scratch.appendingPathComponent("Library") }
    private var root: URL { library.appendingPathComponent("ImportedSystem") }
    private let disk = incompressible(3 << 20)

    init() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try write("release-manifest.json", manifest())
        try write("guest/partition-layout.json", layout(of: disk))
        try write("boot/kernel-command-line.txt", Data("root=1".utf8))
        try write("root/Magisk.apk", Data("apk".utf8))
    }

    private func write(_ name: String, _ data: Data) throws {
        let url = carried.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func manifest(id: String = "r1") -> Data {
        Data("""
            {"release_id":"\(id)","android":{"fingerprint":"f","build_number":1,"security_patch":"2026-11-01"}}
            """.utf8)
    }

    private func layout(of disk: Data) -> Data {
        let sha = SHA256.hash(data: disk).map { String(format: "%02x", $0) }.joined()
        return Data("""
            {"system_disk":{"sha256":"\(sha)","size_bytes":\(disk.count)},
             "data_disk":{"layout_version":1,"capacity_gib":{"minimum":4,"default":8,"maximum":64}}}
            """.utf8)
    }

    private func archive(_ disk: Data, name: String = SystemImport.archiveEntry, crc: UInt32? = nil) -> ZipDataSource {
        var item = ZipFixture.Item(name, disk)
        item.crc = crc
        return ZipDataSource(ZipFixture([.init("Payload/Andarium.app/Info.plist", Data("x".utf8)), item]).build())
    }

    private func system() throws -> SystemImport { try #require(SystemImport(carried: carried, library: library)) }

    private func cleanUp() { try? FileManager.default.removeItem(at: scratch) }

    @Test func takesTheDiskAndKeepsTheRest() throws {
        defer { cleanUp() }
        let system = try system()
        #expect(!system.isComplete)
        var shares: [Double] = []
        try system.run(from: archive(disk), availableBytes: .max) { shares.append($0) }
        #expect(system.isComplete)
        #expect(shares == shares.sorted() && shares.last == 1)
        #expect(try Data(contentsOf: system.folder.appendingPathComponent("guest/system.img")) == disk)
        for name in ["release-manifest.json", "guest/partition-layout.json", "boot/kernel-command-line.txt", "root/Magisk.apk"] {
            #expect(try Data(contentsOf: system.folder.appendingPathComponent(name))
                == Data(contentsOf: carried.appendingPathComponent(name)))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [system.folder.lastPathComponent])
        #expect(try #require(SystemImport(carried: carried, library: library)).isComplete)
    }

    @Test func anApplicationWithItsDiskImportsNothing() throws {
        defer { cleanUp() }
        try write("guest/system.img", disk)
        #expect(SystemImport(carried: carried, library: library) == nil)
    }

    @Test func aReleaseThatCannotBeReadIsNotImportedFor() throws {
        defer { cleanUp() }
        try write("release-manifest.json", Data("{}".utf8))
        #expect(SystemImport(carried: carried, library: library) == nil)
    }

    @Test func anotherReleaseIsImportedAgain() throws {
        defer { cleanUp() }
        let first = try system()
        try first.run(from: archive(disk), availableBytes: .max) { _ in }
        try write("release-manifest.json", manifest(id: "r2"))
        let second = try system()
        #expect(!second.isComplete)
        try second.run(from: archive(disk), availableBytes: .max) { _ in }
        #expect(second.isComplete && !first.isComplete)
    }

    @Test func refusesWhatIsNoFullArchive() throws {
        defer { cleanUp() }
        let system = try system()
        for source in [archive(disk, name: "Andarium-unsigned.ipa"), ZipDataSource(Data("no zip".utf8))] {
            #expect(throws: SystemImport.Problem.notFullArchive) {
                try system.run(from: source, availableBytes: .max) { _ in }
            }
        }
        #expect(!system.isComplete)
    }

    @Test func refusesAnotherDiskAndLeavesNothing() throws {
        defer { cleanUp() }
        let system = try system()
        var changed = disk
        changed[changed.count / 2] ^= 1
        #expect(throws: SystemImport.Problem.otherSystem) {
            try system.run(from: archive(changed), availableBytes: .max) { _ in }
        }
        #expect(throws: SystemImport.Problem.otherSystem) {
            try system.run(from: archive(disk.dropLast()), availableBytes: .max) { _ in }
        }
        #expect(throws: ZipError.self) {
            try system.run(from: archive(disk, crc: 1), availableBytes: .max) { _ in }
        }
        #expect(!system.isComplete)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        try system.run(from: archive(disk), availableBytes: .max) { _ in }
        #expect(system.isComplete)
    }

    @Test func refusesBeforeWritingWhenThereIsNoRoom() throws {
        defer { cleanUp() }
        let system = try system()
        let needed = UInt64(disk.count) + SystemImport.headroomBytes
        #expect(throws: SystemImport.Problem.noSpace(neededBytes: needed)) {
            try system.run(from: archive(disk), availableBytes: needed - 1) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    private func storage(from system: SystemImport) throws -> TwoDiskStorage {
        let read = { try Data(contentsOf: system.folder.appendingPathComponent($0)) }
        return TwoDiskStorage(
            locations: GuestLocations(directory: library.appendingPathComponent("Guest")),
            release: try ReleaseIdentity(
                manifest: read("release-manifest.json"), layout: read("guest/partition-layout.json")),
            releaseDirectory: system.folder)
    }

    @Test func aGuestStartsFromTheImportedSystem() async throws {
        defer { cleanUp() }
        let system = try system()
        try system.run(from: archive(disk), availableBytes: .max) { _ in }
        let storage = try storage(from: system)
        let host = HostDevice(
            name: "iPhone", processorCount: 6, memory: MemoryPolicy(maximumsMiB: [4096, 4096, 4096, 4096, 4096, 4096]),
            freeStorageBytes: 40_000_000_000)
        try await storage.prepareStart(try await storage.create(Guest.fresh(on: host)))
    }

    @Test func aSystemKeptWhereAndroidCannotStartIsMoved() throws {
        defer { cleanUp() }
        let system = try system()
        try system.run(from: archive(disk), availableBytes: .max) { _ in }
        let former = library.appendingPathComponent("Application Support/ImportedSystem")
        try FileManager.default.createDirectory(
            at: former.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: root, to: former)
        #expect(!system.isComplete)
        try system.adoptFormer()
        #expect(system.isComplete && !FileManager.default.fileExists(atPath: former.path))
        #expect(try Data(contentsOf: system.folder.appendingPathComponent("guest/system.img")) == disk)
        let excluded = try URL(fileURLWithPath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(excluded.isExcludedFromBackup == true)

        try FileManager.default.createDirectory(at: former, withIntermediateDirectories: true)
        try system.adoptFormer()
        #expect(system.isComplete && !FileManager.default.fileExists(atPath: former.path))
    }

    @Test func refusesToImportWhereAndroidCannotStart() throws {
        defer { cleanUp() }
        let spaced = scratch.appendingPathComponent("My Library")
        let system = try #require(SystemImport(carried: carried, library: spaced))
        #expect(throws: StorageError.unusableDiskPath(system.folder.path)) {
            try system.run(from: archive(disk), availableBytes: .max) { _ in }
        }
        #expect(!FileManager.default.fileExists(atPath: spaced.path))
    }
}

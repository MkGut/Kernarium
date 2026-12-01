// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

/// The system of an application that was packaged without its system disk,
/// which is most of a full archive: a sideloading tool that holds the archive
/// in memory cannot take it. The disk comes from a full archive instead, and
/// is taken only if it is the one the application's own layout names.
public struct SystemImport: Sendable {
    public enum Problem: Error, Equatable, Sendable {
        case notFullArchive
        case otherSystem
        case noSpace(neededBytes: UInt64)
    }

    private static let rootName = "ImportedSystem"
    /// Where the first build that imported a system kept it. Its path has a
    /// space, which a disk's path cannot (`DiskPath`).
    private static let formerRoot = "Application Support/ImportedSystem"

    public static let archiveEntry = "Payload/Andarium.app/andarium-system/guest/system.img"
    static let manifestName = "release-manifest.json"
    static let layoutName = "guest/partition-layout.json"
    static let diskName = "guest/system.img"
    static let headroomBytes: UInt64 = 256 << 20
    private static let stagingName = "staging"
    private static let pieceBytes = 1 << 20

    /// The release in the application, whole but for the disk.
    private let carried: URL
    /// The folder of imported releases, which holds nothing else.
    private let root: URL
    private let former: URL
    private let diskSHA256: String
    private let diskBytes: UInt64
    /// The release with its disk, named by the manifest: a changed release is
    /// another folder.
    public let folder: URL

    /// Nil for an application that carries its disk, or no release at all.
    /// The system is kept in `library`, beside the guest and for its reason:
    /// the disk's path goes to Linux in a kernel argument.
    public init?(carried: URL, library: URL) {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: carried.appendingPathComponent(Self.diskName).path),
              let manifest = try? Data(contentsOf: carried.appendingPathComponent(Self.manifestName)),
              let layout = try? Data(contentsOf: carried.appendingPathComponent(Self.layoutName)),
              let identity = try? ReleaseIdentity(manifest: manifest, layout: layout),
              let object = try? JSONSerialization.jsonObject(with: layout) as? [String: Any],
              let disk = object["system_disk"] as? [String: Any],
              let bytes = (disk["size_bytes"] as? NSNumber)?.uint64Value, bytes > 0
        else { return nil }
        self.carried = carried
        root = library.appendingPathComponent(Self.rootName, isDirectory: true)
        former = library.appendingPathComponent(Self.formerRoot, isDirectory: true)
        diskSHA256 = identity.systemDiskSHA256
        diskBytes = bytes
        folder = root.appendingPathComponent(Self.hex(SHA256.hash(data: manifest)), isDirectory: true)
    }

    /// The folder appears only once its disk is whole and checked.
    public var isComplete: Bool { FileManager.default.fileExists(atPath: folder.path) }

    /// Moves a system the first build imported to where Android can start from
    /// it. A rename, so it costs nothing and needs no space.
    public func adoptFormer() throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: former.path) else { return }
        guard !isComplete else { return try manager.removeItem(at: former) }
        if manager.fileExists(atPath: root.path) { try manager.removeItem(at: root) }
        try manager.moveItem(at: former, to: root)
    }

    /// Blocking; `progress` is the share of the disk written.
    public func run(
        from archive: any ZipSource, availableBytes: UInt64, progress: (Double) -> Void
    ) throws {
        guard let zip = try? ZipArchive(source: archive), let entry = zip.entry(named: Self.archiveEntry) else {
            throw Problem.notFullArchive
        }
        guard entry.size == diskBytes else { throw Problem.otherSystem }
        guard DiskPath.isUsable(folder.path) else { throw StorageError.unusableDiskPath(folder.path) }
        let needed = diskBytes + Self.headroomBytes
        guard availableBytes >= needed else { throw Problem.noSpace(neededBytes: needed) }

        let manager = FileManager.default
        let staging = root.appendingPathComponent(Self.stagingName, isDirectory: true)
        if manager.fileExists(atPath: root.path) { try manager.removeItem(at: root) }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        var uncounted = URLResourceValues()
        uncounted.isExcludedFromBackup = true
        var rootURL = root
        try rootURL.setResourceValues(uncounted)
        do {
            try manager.copyItem(at: carried, to: staging)
            let disk = staging.appendingPathComponent(Self.diskName)
            try write(entry, of: zip, to: disk, progress: progress)
            try manager.moveItem(at: staging, to: folder)
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    private func write(
        _ entry: ZipEntry, of zip: ZipArchive, to disk: URL, progress: (Double) -> Void
    ) throws {
        try Data().write(to: disk, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: disk)
        defer { try? file.close() }
        let reader = try zip.reader(for: entry, capacity: Self.pieceBytes)
        var digest = SHA256()
        var written: UInt64 = 0
        while let piece = try reader.read(upTo: Self.pieceBytes) {
            try autoreleasepool { try file.write(contentsOf: piece) }
            digest.update(data: piece)
            written += UInt64(piece.count)
            progress(Double(written) / Double(diskBytes))
        }
        guard reader.isComplete, Self.hex(digest.finalize()) == diskSHA256 else { throw Problem.otherSystem }
        try file.synchronize()
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

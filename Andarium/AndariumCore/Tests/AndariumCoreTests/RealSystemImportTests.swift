// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

@Suite struct RealSystemImportTests {
    static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["FULL"] != nil)) func importsTheReleasedDisk() throws {
        let carried = URL(fileURLWithPath: try #require(Self.environment["CARRIED"]))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let system = try #require(SystemImport(carried: carried, root: root))
        #expect(throws: SystemImport.Problem.notFullArchive) {
            try system.run(
                from: ZipFileSource(contentsOf: URL(fileURLWithPath: try #require(Self.environment["SLIM"]))),
                availableBytes: .max) { _ in }
        }
        let clock = ContinuousClock.now
        try system.run(
            from: ZipFileSource(contentsOf: URL(fileURLWithPath: try #require(Self.environment["FULL"]))),
            availableBytes: .max) { _ in }
        print("MARK imported in \(ContinuousClock.now - clock)")
        #expect(system.isComplete)
        #expect(FileManager.default.contentsEqual(
            atPath: system.folder.path, andPath: try #require(Self.environment["REFERENCE"])))
        print("MARK folder equals the full application's andarium-system")
    }
}

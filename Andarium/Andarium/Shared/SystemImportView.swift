// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UniformTypeIdentifiers

/// The first screen of an application packaged without its system disk.
struct SystemImportView: View {
    let system: SystemImport
    let onReady: () -> Void

    private static let fullArchive = URL(
        string: "https://github.com/imxieyi/Kernarium/releases/download/andarium-1.1/Andarium-1.1-16.ipa")

    @State private var picking = false
    @State private var progress: Double?
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "externaldrive.badge.plus")
                .font(.system(size: 52))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Add the Android system").font(.title2.bold())
            Text("Choose the full Andarium IPA (about 1.25 GB) in Files. Andarium copies the Android system from it and checks it. This happens once, and you can delete the IPA afterwards.")
                .multilineTextAlignment(.center)
            if let progress {
                ProgressView(value: progress)
                    .accessibilityLabel("Add the Android system")
            } else {
                Button("Choose IPA") { picking = true }
                    .buttonStyle(.borderedProminent)
                if let url = Self.fullArchive { Link("Download the full IPA", destination: url) }
            }
            if let failure {
                Text(failure).foregroundStyle(.red).multilineTextAlignment(.center)
            }
        }
        .padding(24)
        .frame(maxWidth: 520, maxHeight: .infinity)
        .documentCopyPicker(isPresented: $picking, types: [.item], onCompletion: take)
    }

    private func take(_ result: Result<PickedCopies, Error>) {
        switch result {
        case .failure(let error):
            failure = error.localizedDescription
        case .success(let copies):
            guard let url = copies.urls.first else { return }
            failure = nil
            progress = 0
            UIApplication.shared.isIdleTimerDisabled = true
            Task {
                defer {
                    copies.folder.discard()
                    progress = nil
                    UIApplication.shared.isIdleTimerDisabled = false
                }
                do {
                    try await importDisk(from: url)
                    onReady()
                } catch {
                    failure = Self.words(for: error)
                }
            }
        }
    }

    private func importDisk(from url: URL) async throws {
        let (shares, report) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
        let system = self.system
        let work = Task.detached(priority: .userInitiated) {
            defer { report.finish() }
            let space = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage ?? 0
            try system.run(
                from: ZipFileSource(contentsOf: url), availableBytes: UInt64(max(0, space))
            ) { share in _ = report.yield(share) }
        }
        for await share in shares { progress = share }
        try await work.value
    }

    private static func words(for error: Error) -> String {
        switch error as? SystemImport.Problem {
        case .notFullArchive:
            String(localized: "This isn\u{2019}t a full Andarium IPA. If it\u{2019}s a ZIP file, tap it in Files first and choose the IPA inside.")
        case .otherSystem:
            String(localized: "This IPA has a different Android system, or is damaged. Download the full IPA and choose it.")
        case .noSpace(let needed):
            String(localized: "There isn\u{2019}t enough storage. Free up \(Int64(needed).formatted(.byteCount(style: .file))).")
        case nil:
            error.localizedDescription
        }
    }
}

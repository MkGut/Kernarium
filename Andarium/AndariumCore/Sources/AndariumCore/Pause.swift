// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// A file that outlives the process and says Andarium was out of the
/// foreground, with a guest paused, when it ended.
///
/// iOS can end a suspended application without running any of its code, and
/// the guest it hosted is then gone: the next launch boots it again. The
/// application cannot observe that ending, so it records the edge it can
/// observe: written as the guest pauses, removed once the application is back
/// in the foreground and the guest runs again, or when it will terminate on
/// its own account. A marker found at launch therefore means the previous
/// process ended while paused.
public struct PauseMarker: Sendable {
    struct Record: Codable, Equatable {
        var pausedAt: Date
    }

    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Records that the guest paused at `date`. Returns whether the marker
    /// reached storage.
    @discardableResult
    public func arm(at date: Date = Date()) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            try encoder.encode(Record(pausedAt: date)).write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    public func disarm() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Whether a previous process left the marker, removed so that it is
    /// reported once. A file that cannot be read still counts.
    public func consume() -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        disarm()
        return true
    }
}

/// What pausing the guest does to the runtime, behind one seam so the policy
/// is tested without it. The runtime calls run on a serial queue the
/// application owns, in the order asked.
@MainActor
public protocol PauseEffects: SpacePauseEffects {
    /// Holds every guest GPU request: iOS revokes the host GPU a few seconds
    /// after the application leaves the foreground, and a request that
    /// reaches it then makes the guest's Vulkan device lost for good. A camera
    /// video the guest runs ends first, and the call waits (bounded) until the
    /// guest has stopped it, so what it takes counts against the edge's
    /// budget.
    func holdGuestGPU()
    func releaseGuestGPU()
    /// Writes the guest's storage back and leaves it running. Waits for the
    /// write-back until `deadline`, or not at all when it is nil.
    func flushGuest(until deadline: DispatchTime?)
    /// Writes the guest's storage back and suspends it.
    func quiesceGuest(reason: String, until deadline: DispatchTime?)

    /// Whether the guest may play unseen, as `BackgroundAudioLimits` says.
    var backgroundAudioAllowed: Bool { get }
    /// How long ago the host output last consumed sound, nil when it never did.
    var guestAudioIdle: Duration? { get }
    /// Keeps the audio session active, or stops keeping it. Returns whether it
    /// is kept. It plays nothing.
    @discardableResult
    func keepAudioSession(_ kept: Bool) -> Bool
    /// Turns the guest's screen off and waits for it until `deadline`.
    func turnGuestScreenOff(until deadline: DispatchTime) -> GuestScreenOff
    /// Turns it on unless it is.
    func turnGuestScreenOn()
    func sendGuestMedia(_ command: GuestMediaCommand)
    func monitorBackgroundAudio(_ monitor: BackgroundAudioMonitor?)
}

/// Decides what happens to the guest at each lifecycle edge: a guest runs in
/// the foreground only, unless the person chose that audio plays on and it was
/// playing at the edge. The edge holds
/// the GPU first and releases it only once the guest is running again, which
/// keeps the GPU safe. The edge's budget starts with the edge: the hold is
/// part of it, and the write-back gets what the hold leaves.
///
/// A guest that plays unseen has its screen turned off before the GPU is held,
/// because an application that draws when the hold lands stops answering and
/// Android ends it. A screen that stays on pauses the guest instead.
///
/// A guest can also be paused in the foreground, for want of space on the
/// device (`RunSpace`). It stays paused until the person resumes it: a
/// lifecycle edge never wakes it, and none writes its storage again, because
/// writing it back would end the suspension.
@MainActor
public final class PauseController {
    public enum Phase: Equatable, Sendable {
        case foreground
        /// Out of the foreground with the guest paused.
        case paused
        /// Out of the foreground with the guest running for its audio, its
        /// screen off and the GPU held.
        case playing
    }

    /// What an edge's own work may take: the watchdog answers to the edge
    /// handler as a whole.
    public nonisolated static let edgeBudget = DispatchTimeInterval.seconds(4)

    /// Audio heard this recently at the edge is playing.
    public nonisolated static let playingWithin = Duration.seconds(2)
    /// How long the screen may take to go off: the GPU is held after it, well
    /// before iOS revokes it.
    public nonisolated static let screenOffBudget = DispatchTimeInterval.milliseconds(1500)
    /// Quiet seconds a track gap or a buffering stream may take, and those
    /// after a pause that was asked for.
    public nonisolated static let gapTicks = 10
    public nonisolated static let pausedTicks = 3

    public private(set) var phase = Phase.foreground
    /// Whether the person chose that audio plays on out of the foreground.
    public var playsInBackground: () -> Bool = { false }
    public var isPausedForSpace: Bool { space.isPaused }
    /// The guest can be asked something: the application is in the
    /// foreground and no resume is still under way. Opening a connection to a
    /// guest that is being resumed races a frozen kernel.
    public var guestIsAwake: Bool { phase == .foreground && resumesInFlight == 0 && !guestPaused }
    private let effects: any PauseEffects
    private let marker: PauseMarker
    /// Stops while the guest is paused, so timers on the guest's running time
    /// (the adb operations') do not run out meanwhile.
    private let runClock: GuestRunClock?
    private var guestRunning = false
    private var gpuHeld = false
    private var guestPaused = false
    /// The guest paused for want of space, which only the person ends.
    private let space: SpacePauser
    private var inForeground = true
    /// Resumes that have started and not returned.
    private var resumesInFlight = 0
    private var monitor: BackgroundAudioMonitor?
    private var quietTicks = 0
    /// Playback was asked to pause, and no command has started it since.
    private var mediaPaused = false
    private var resumesAfterInterruption = false
    /// The guest paused because its audio ended, so a Play command may resume
    /// it unseen.
    private var pausedAfterAudio = false
    private var screenTurnedOff = false

    /// `spaceWait` is how the confirmation of a pause for space waits between
    /// its readings (`SpacePauser`): real time unless a test says otherwise.
    public init(
        effects: any PauseEffects, marker: PauseMarker, runClock: GuestRunClock? = nil,
        spaceWait: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.effects = effects
        self.marker = marker
        self.runClock = runClock
        space = SpacePauser(effects: effects, wait: spaceWait)
    }

    /// The runtime is running a guest. A guest not yet running when the
    /// application leaves the foreground is not paused, because nothing of it
    /// exists to pause; the runtime itself is only started in the foreground.
    public func guestDidStart() {
        guestRunning = true
    }

    public func guestDidEnd() {
        guestRunning = false
        if phase == .playing {
            stopPlaying()
            phase = .paused
        }
        pausedAfterAudio = false
        screenTurnedOff = false
        // The pause went with the guest: nothing is left to resume.
        if space.isPaused {
            space.end()
            guestPaused = false
            if resumesInFlight == 0 { runClock?.resume() }
        }
    }

    /// Focus is lost but the process runs on: storage is written back and
    /// the guest keeps running, because stalling a user about to come straight
    /// back helps nothing.
    public func willResignActive() {
        guard guestRunning, phase == .foreground, !guestPaused else { return }
        effects.flushGuest(until: nil)
    }

    public func didEnterBackground() {
        inForeground = false
        guard guestRunning, phase == .foreground else { return }
        let edge = DispatchTime.now()
        let deadline = edge + Self.edgeBudget
        if startPlaying(edge: edge, until: deadline) { return }
        effects.holdGuestGPU()
        gpuHeld = true
        // A guest already paused for space has written everything back and
        // is suspended, and stays resident, because the image a hibernation
        // would write is what the device is short of: only the application's
        // own state needs saying.
        if !space.isPaused { suspendForBackground(until: deadline) }
        phase = .paused
        marker.arm()
    }

    private func suspendForBackground(until deadline: DispatchTime?) {
        effects.quiesceGuest(reason: "background", until: deadline)
        guestPaused = true
        runClock?.pause()
    }

    /// Returns to the foreground. The marker stays while the resume is under
    /// way: a guest whose hibernated RAM cannot be restored ends the process
    /// inside it, and the next launch should still say the guest restarted.
    public func willEnterForeground() {
        inForeground = true
        if phase == .playing { stopPlaying() }
        pausedAfterAudio = false
        resumesAfterInterruption = false
        if gpuHeld {
            effects.releaseGuestGPU()
            gpuHeld = false
        }
        if guestPaused, !space.isPaused {
            guestPaused = false
            resumesInFlight += 1
            effects.resumeGuest { [weak self] in self?.resumeFinished() }
        }
        phase = .foreground
        restoreScreenWhenSettled()
        disarmWhenSettled()
    }

    /// The device is nearly out of space: the guest counts as paused for
    /// space from now, so no lifecycle edge touches it, and
    /// `settleSpacePause` suspends it. Returns whether it began: not for a
    /// guest that is not running, is already paused, or whose application is
    /// out of the foreground.
    @discardableResult
    public func beginSpacePause() -> Bool {
        guard guestRunning, phase == .foreground, !guestPaused else { return false }
        space.begin()
        guestPaused = true
        runClock?.pause()
        return true
    }

    /// Suspends the guest of a begun pause and confirms it (`SpacePauser`),
    /// without holding the GPU, because a suspended guest makes no request and
    /// the foreground's GPU is valid.
    ///
    /// Returns `.held` once the guest holds still. A guest that still runs
    /// after the last attempt is left running and no longer counts as paused,
    /// so that the next edge treats it as any running guest, and this returns
    /// `.running`. Returns nil when the pause was ended meanwhile: the guest's
    /// run ended, or the person resumed it.
    public func settleSpacePause() async -> SpaceSuspension? {
        guard let outcome = await space.settle() else { return nil }
        if outcome == .running {
            guestPaused = false
            if resumesInFlight == 0 { runClock?.resume() }
            // The application left meanwhile, with the guest running: the edge
            // that would have suspended it did not, for a guest paused for
            // space.
            if !inForeground { suspendForBackground(until: nil) }
        }
        return outcome
    }

    /// The person resumes a guest paused for space. `finished` runs on the
    /// main actor once the guest is back. Returns whether a resume began: not
    /// when no pause is held or the application is out of the foreground,
    /// and `finished` does not run then. The marker needs no change, because
    /// only a background edge arms it and a foreground resume follows none.
    @discardableResult
    public func resumeFromSpacePause(finished: @escaping @MainActor () -> Void) -> Bool {
        guard space.isPaused, inForeground else { return false }
        guestPaused = false
        resumesInFlight += 1
        return space.resume { [weak self] in
            self?.resumeFinished()
            finished()
        }
    }

    /// The application will exit: the marker goes, since the next launch is
    /// the user's own, and the guest's storage is written back with the
    /// whole of the edge budget.
    public func willTerminate() {
        marker.disarm()
        if phase == .playing {
            stopPlaying()
            phase = .paused
        }
        guard guestRunning, !guestPaused else { return }
        effects.quiesceGuest(reason: "terminating", until: DispatchTime.now() + Self.edgeBudget)
        guestPaused = true
        runClock?.pause()
    }

    private func resumeFinished() {
        resumesInFlight = max(resumesInFlight - 1, 0)
        if !guestPaused, resumesInFlight == 0 { runClock?.resume() }
        restoreScreenWhenSettled()
        disarmWhenSettled()
    }

    private func restoreScreenWhenSettled() {
        guard screenTurnedOff, inForeground, resumesInFlight == 0, !guestPaused else { return }
        screenTurnedOff = false
        effects.turnGuestScreenOn()
    }

    private func disarmWhenSettled() {
        if inForeground, resumesInFlight == 0 { marker.disarm() }
    }

    // MARK: Audio out of the foreground

    private func startPlaying(edge: DispatchTime, until deadline: DispatchTime) -> Bool {
        guard playsInBackground(), !guestPaused, resumesInFlight == 0,
              let idle = effects.guestAudioIdle, idle <= Self.playingWithin,
              effects.backgroundAudioAllowed, effects.keepAudioSession(true) else { return false }
        let screen = effects.turnGuestScreenOff(until: edge + Self.screenOffBudget)
        if screen != .wasOff { screenTurnedOff = true }
        guard screen != .stayedOn else {
            effects.keepAudioSession(false)
            return false
        }
        effects.holdGuestGPU()
        gpuHeld = true
        effects.flushGuest(until: deadline)
        mediaPaused = false
        phase = .playing
        setMonitor(.audible)
        marker.arm()
        return true
    }

    private func stopPlaying() {
        setMonitor(nil)
        effects.keepAudioSession(false)
    }

    private func pauseAfterPlaying(reason: String, mayResume: Bool) {
        effects.quiesceGuest(reason: reason, until: nil)
        stopPlaying()
        guestPaused = true
        runClock?.pause()
        pausedAfterAudio = mayResume
        phase = .paused
    }

    private func setMonitor(_ wanted: BackgroundAudioMonitor?) {
        quietTicks = 0
        guard monitor != wanted else { return }
        monitor = wanted
        effects.monitorBackgroundAudio(wanted)
    }

    /// The runtime's word that no sound reaches the output any more.
    public func audioWentQuiet() {
        guard phase == .playing, monitor == .audible else { return }
        setMonitor(.quiet)
    }

    public func backgroundAudioTick() {
        guard phase == .playing else { return }
        guard effects.backgroundAudioAllowed else {
            backgroundAudioMustEnd(reason: "background audio limit")
            return
        }
        let audible = effects.guestAudioIdle.map { $0 < .seconds(1) } ?? false
        if audible, !mediaPaused {
            setMonitor(.audible)
            return
        }
        guard monitor == .quiet else {
            setMonitor(.quiet)
            return
        }
        // A guest still being restored cannot play yet; the assertion bounds
        // the wait.
        guard resumesInFlight == 0 else { return }
        quietTicks += 1
        if quietTicks >= (mediaPaused ? Self.pausedTicks : Self.gapTicks) {
            pauseAfterPlaying(reason: "audio ended", mayResume: true)
        }
    }

    /// The device or iOS cannot keep the guest running: it pauses at once.
    public func backgroundAudioMustEnd(reason: String) {
        guard phase == .playing else { return }
        resumesAfterInterruption = false
        pauseAfterPlaying(reason: reason, mayResume: false)
    }

    /// A lock-screen or headphone command. Returns whether it was acted on.
    public func remoteCommand(_ command: GuestMediaCommand) -> Bool {
        guard guestRunning, playsInBackground() else { return false }
        resumesAfterInterruption = false
        switch phase {
        case .playing:
            send(command)
            return true
        case .paused:
            return command == .play && resumePlaying()
        case .foreground:
            guard guestIsAwake else { return false }
            effects.sendGuestMedia(command)
            return true
        }
    }

    /// The headphones are gone: playback pauses, as on any phone.
    public func audioOutputDisconnected() {
        resumesAfterInterruption = false
        if phase == .playing { send(.pause) }
    }

    public func audioInterruptionBegan() {
        guard phase == .playing else { return }
        resumesAfterInterruption = !mediaPaused
        send(.pause)
    }

    public func audioInterruptionEnded(shouldResume: Bool) {
        let resumes = resumesAfterInterruption
        resumesAfterInterruption = false
        guard shouldResume, resumes else { return }
        if phase == .playing {
            if effects.keepAudioSession(true) { send(.play) }
        } else {
            _ = resumePlaying()
        }
    }

    private func send(_ command: GuestMediaCommand) {
        mediaPaused = command == .pause
        setMonitor(.quiet)
        // A guest being restored is told once it is back (`resumePlaying`).
        if resumesInFlight == 0 { effects.sendGuestMedia(command) }
    }

    private func resumePlaying() -> Bool {
        guard guestRunning, phase == .paused, !inForeground, pausedAfterAudio, !space.isPaused,
              playsInBackground(), effects.backgroundAudioAllowed, effects.keepAudioSession(true) else { return false }
        pausedAfterAudio = false
        guestPaused = false
        mediaPaused = false
        phase = .playing
        setMonitor(.quiet)
        resumesInFlight += 1
        effects.resumeGuest { [weak self] in
            guard let self else { return }
            self.resumeFinished()
            guard self.guestRunning, !self.guestPaused else { return }
            self.effects.sendGuestMedia(self.mediaPaused ? .pause : .play)
        }
        return true
    }
}

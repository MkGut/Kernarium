// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import AndariumCore

/// A guest that plays: what the controller did to it, as state and in order.
@MainActor
private final class PlayingGuest: PauseEffects {
    var calls: [String] = []
    var backgroundAudioAllowed = true
    var guestAudioIdle: Duration? = .zero
    var sessionAvailable = true
    private(set) var sessionKept = false
    private(set) var gpuHeld = false
    private(set) var screenOn = true
    private(set) var suspended = false
    private(set) var monitor: BackgroundAudioMonitor?
    var pendingResumes: [@MainActor () -> Void] = []

    func holdGuestGPU() {
        calls.append("hold")
        gpuHeld = true
    }
    func releaseGuestGPU() {
        calls.append("release")
        gpuHeld = false
    }
    func flushGuest(until deadline: DispatchTime?) { calls.append("flush") }
    func quiesceGuest(reason: String, until deadline: DispatchTime?) {
        calls.append("quiesce")
        suspended = true
    }
    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        calls.append("resume")
        suspended = false
        pendingResumes.append(finished)
    }
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) {
        suspended = true
        finished()
    }
    func guestProcessorTime() async -> UInt64? { nil }
    func keepAudioSession(_ kept: Bool) -> Bool {
        sessionKept = kept && sessionAvailable
        calls.append(sessionKept ? "keep" : "let go")
        return sessionKept
    }
    var screenObeys = true
    func turnGuestScreenOff(until deadline: DispatchTime) -> GuestScreenOff {
        guard screenOn else { return .wasOff }
        calls.append("screen off")
        guard screenObeys else { return .stayedOn }
        screenOn = false
        return .turnedOff
    }
    func turnGuestScreenOn() {
        calls.append("screen on")
        screenOn = true
    }
    func sendGuestMedia(_ command: GuestMediaCommand) { calls.append(command.rawValue) }
    func monitorBackgroundAudio(_ monitor: BackgroundAudioMonitor?) {
        calls.append("monitor \(monitor.map { "\($0)" } ?? "off")")
        self.monitor = monitor
    }
    func finishResumes() {
        let finished = pendingResumes
        pendingResumes = []
        for finish in finished { finish() }
    }
}

@MainActor
struct BackgroundAudioTests {
    private let guest = PlayingGuest()
    private let controller: PauseController
    private let marker: PauseMarker

    init() {
        marker = PauseMarker(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("andarium-audio-\(UUID().uuidString)"))
        controller = PauseController(effects: guest, marker: marker)
        controller.playsInBackground = { true }
        controller.guestDidStart()
    }

    private func lock() {
        controller.didEnterBackground()
        guest.calls.removeAll()
    }

    private func tick(_ count: Int) {
        for _ in 0..<count { controller.backgroundAudioTick() }
    }

    private func goQuiet() {
        guest.guestAudioIdle = .seconds(1)
        controller.audioWentQuiet()
    }

    /// The guest pauses after its audio ended, as the lock screen's Pause leads to.
    private func pauseByCommand() {
        #expect(controller.remoteCommand(.pause))
        guest.guestAudioIdle = .seconds(5)
        tick(PauseController.pausedTicks)
        #expect(controller.phase == .paused)
        guest.calls.removeAll()
    }

    @Test func theScreenGoesOffBeforeTheGPUIsHeldAndTheGuestRunsOn() {
        controller.didEnterBackground()
        #expect(guest.calls == ["keep", "screen off", "hold", "flush", "monitor audible"])
        #expect(controller.phase == .playing)
        #expect(!guest.suspended)
        #expect(!controller.guestIsAwake)
        #expect(FileManager.default.fileExists(atPath: marker.url.path))
    }

    @Test(arguments: [nil, Duration.seconds(3)])
    func aGuestThatIsNotPlayingPausesAsWithTheOptionOff(idle: Duration?) {
        guest.guestAudioIdle = idle
        controller.didEnterBackground()
        #expect(guest.calls == ["hold", "quiesce"])
        #expect(controller.phase == .paused)
        #expect(!controller.remoteCommand(.play))
    }

    @Test func limitsOrARefusedSessionPauseTheGuest() {
        guest.backgroundAudioAllowed = false
        controller.didEnterBackground()
        #expect(guest.calls == ["hold", "quiesce"])
        controller.willEnterForeground()
        guest.finishResumes()
        guest.backgroundAudioAllowed = true
        guest.sessionAvailable = false
        guest.calls.removeAll()
        controller.didEnterBackground()
        #expect(guest.calls == ["let go", "hold", "quiesce"])
    }

    @Test func aScreenThatStaysOnPausesTheGuest() {
        guest.screenObeys = false
        controller.didEnterBackground()
        #expect(guest.calls == ["keep", "screen off", "let go", "hold", "quiesce"])
        #expect(controller.phase == .paused)
        controller.willEnterForeground()
        guest.finishResumes()
        #expect(guest.calls.last == "screen on")
    }

    @Test func unlockingWhileItPlaysResumesNothingAndTurnsTheScreenOn() {
        lock()
        controller.willEnterForeground()
        #expect(guest.calls == ["monitor off", "let go", "release", "screen on"])
        #expect(controller.phase == .foreground)
        #expect(controller.guestIsAwake)
        #expect(!FileManager.default.fileExists(atPath: marker.url.path))
    }

    @Test func aScreenThatWasOffStaysOff() {
        _ = guest.turnGuestScreenOff(until: .now())
        lock()
        controller.willEnterForeground()
        #expect(!guest.screenOn)
    }

    @Test func aTrackGapKeepsTheGuestAndTheSession() {
        lock()
        goQuiet()
        guest.guestAudioIdle = .seconds(9)
        tick(PauseController.gapTicks - 1)
        #expect(controller.phase == .playing)
        #expect(guest.sessionKept)
        guest.guestAudioIdle = .milliseconds(20)
        tick(1)
        #expect(guest.monitor == .audible)
        goQuiet()
        tick(PauseController.gapTicks - 1)
        #expect(controller.phase == .playing)
    }

    @Test func theEndOfPlaybackPausesTheGuestAndReleasesTheSession() {
        lock()
        goQuiet()
        guest.calls.removeAll()
        tick(PauseController.gapTicks)
        #expect(guest.calls == ["quiesce", "monitor off", "let go"])
        #expect(controller.phase == .paused)
        guest.calls.removeAll()
        tick(3)
        controller.audioWentQuiet()
        #expect(guest.calls.isEmpty)
        controller.willEnterForeground()
        #expect(guest.calls == ["release", "resume"])
        guest.finishResumes()
        #expect(guest.calls == ["release", "resume", "screen on"])
    }

    @Test func aMissedQuietEventIsFoundByTheSparseTick() {
        lock()
        guest.guestAudioIdle = .seconds(20)
        tick(1)
        #expect(guest.monitor == .quiet)
    }

    @Test func aPauseEndsSoonEvenWhenThePlayerIgnoresIt() {
        lock()
        #expect(controller.remoteCommand(.pause))
        #expect(guest.calls == ["monitor quiet", "pause"])
        tick(PauseController.pausedTicks)
        #expect(controller.phase == .paused)
    }

    @Test func playAfterAPauseWithinTheGraceKeepsTheGuest() {
        lock()
        _ = controller.remoteCommand(.pause)
        tick(PauseController.pausedTicks - 1)
        _ = controller.remoteCommand(.play)
        guest.guestAudioIdle = .zero
        tick(1)
        #expect(controller.phase == .playing)
        #expect(guest.monitor == .audible)
    }

    @Test func aPauseFromTheLockScreenDoesNotOutliveTheLock() {
        lock()
        pauseByCommand()
        controller.willEnterForeground()
        guest.finishResumes()
        guest.guestAudioIdle = .zero
        controller.didEnterBackground()
        tick(1)
        #expect(controller.phase == .playing)
        #expect(guest.monitor == .audible)
    }

    @Test func playResumesAPausedGuestUnseen() {
        lock()
        pauseByCommand()
        #expect(!controller.remoteCommand(.next))
        #expect(controller.remoteCommand(.play))
        #expect(guest.calls == ["keep", "monitor quiet", "resume"])
        tick(20)
        #expect(controller.phase == .playing)
        guest.finishResumes()
        #expect(guest.calls.last == "play")
        #expect(guest.gpuHeld)
        tick(PauseController.gapTicks)
        #expect(controller.phase == .paused)
    }

    @Test func aPauseDuringThatResumeWins() {
        lock()
        pauseByCommand()
        _ = controller.remoteCommand(.play)
        _ = controller.remoteCommand(.pause)
        guest.finishResumes()
        #expect(!guest.calls.contains("play"))
        #expect(guest.calls.last == "pause")
    }

    @Test func unlockingDuringThatResumeTurnsTheScreenOnOnceItIsBack() {
        lock()
        pauseByCommand()
        _ = controller.remoteCommand(.play)
        controller.willEnterForeground()
        #expect(!guest.screenOn)
        #expect(!controller.guestIsAwake)
        guest.finishResumes()
        #expect(guest.screenOn)
        #expect(controller.guestIsAwake)
    }

    @Test func aLimitPausesAtOnceAndPlayDoesNotUndoIt() {
        lock()
        guest.backgroundAudioAllowed = false
        tick(1)
        #expect(controller.phase == .paused)
        guest.backgroundAudioAllowed = true
        #expect(!controller.remoteCommand(.play))
    }

    @Test func losingTheHeadphonesPausesAndNothingResumesIt() {
        lock()
        controller.audioInterruptionBegan()
        controller.audioOutputDisconnected()
        guest.calls.removeAll()
        controller.audioInterruptionEnded(shouldResume: true)
        #expect(guest.calls.isEmpty)
        tick(PauseController.pausedTicks)
        #expect(controller.phase == .paused)
    }

    @Test func aShortCallResumesWhenTheSystemAdvisesIt() {
        lock()
        controller.audioInterruptionBegan()
        #expect(guest.calls == ["monitor quiet", "pause"])
        controller.audioInterruptionEnded(shouldResume: true)
        #expect(guest.calls == ["monitor quiet", "pause", "keep", "play"])
    }

    @Test func aLongCallResumesThePausedGuest() {
        lock()
        controller.audioInterruptionBegan()
        tick(PauseController.pausedTicks)
        #expect(controller.phase == .paused)
        controller.audioInterruptionEnded(shouldResume: true)
        guest.finishResumes()
        #expect(guest.calls.last == "play")
    }

    @Test func aCallResumesNothingThatThePersonPausedOrTheSystemDoesNotAdvise() {
        lock()
        _ = controller.remoteCommand(.pause)
        controller.audioInterruptionBegan()
        guest.calls.removeAll()
        controller.audioInterruptionEnded(shouldResume: true)
        #expect(guest.calls.isEmpty)
        _ = controller.remoteCommand(.play)
        controller.audioInterruptionBegan()
        controller.audioInterruptionEnded(shouldResume: false)
        controller.audioInterruptionEnded(shouldResume: true)
        #expect(guest.calls.last == "pause")
    }

    @Test func theEndOfTheGuestLeavesNothingBehind() {
        lock()
        controller.guestDidEnd()
        #expect(!guest.sessionKept)
        #expect(guest.monitor == nil)
        guest.calls.removeAll()
        tick(3)
        controller.willEnterForeground()
        #expect(guest.calls == ["release"])
    }

    @Test func terminationSuspendsAGuestThatPlays() {
        lock()
        controller.willTerminate()
        #expect(guest.calls == ["monitor off", "let go", "quiesce"])
    }

    @Test func theLimitsAreStorageHeatMemoryAndProcessor() {
        func allows(
            free: UInt64 = 64 << 30, heat: HostThermalState = .serious, memory: UInt64 = 1 << 30, cpu: Double? = 0.3
        ) -> Bool {
            BackgroundAudioLimits.allows(
                freeStorageBytes: free, thermalState: heat, availableMemoryBytes: memory, cpuShare: cpu)
        }
        #expect(allows())
        #expect(allows(cpu: nil))
        #expect(!allows(free: 1 << 20))
        #expect(!allows(heat: .critical))
        #expect(!allows(memory: 1 << 20))
        #expect(!allows(cpu: 0.7))
    }

    /// Any order of events leaves the host as its phase says.
    @Test(arguments: 1...200)
    func everyOrderOfEventsKeepsTheInvariants(seed: UInt64) {
        var state = seed &* 0x9E37_79B9_7F4A_7C15
        func next(_ bound: UInt64) -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (state >> 33) % bound
        }
        var inForeground = true
        for _ in 0..<300 {
            guest.backgroundAudioAllowed = next(12) != 0
            guest.sessionAvailable = next(12) != 0
            guest.screenObeys = next(12) != 0
            guest.guestAudioIdle = [.zero, .milliseconds(500), .seconds(1), .seconds(20), nil][Int(next(5))]
            switch next(13) {
            case 0, 1:
                inForeground.toggle()
                if inForeground { controller.willEnterForeground() } else { controller.didEnterBackground() }
            case 2, 3, 4: controller.backgroundAudioTick()
            case 5: controller.audioWentQuiet()
            case 6: _ = controller.remoteCommand(.play)
            case 7: _ = controller.remoteCommand(.pause)
            case 8: _ = controller.remoteCommand(.next)
            case 9: controller.audioInterruptionBegan()
            case 10: controller.audioInterruptionEnded(shouldResume: next(2) == 0)
            case 11: controller.audioOutputDisconnected()
            default: guest.finishResumes()
            }
            let playing = controller.phase == .playing
            #expect(guest.gpuHeld == !inForeground)
            #expect((controller.phase == .foreground) == inForeground)
            #expect((guest.monitor != nil) == playing)
            #expect(!guest.sessionKept || playing)
            #expect(guest.suspended == (controller.phase == .paused))
        }
        if !inForeground { controller.willEnterForeground() }
        guest.finishResumes()
        #expect(guest.screenOn)
        #expect(controller.guestIsAwake)
    }
}

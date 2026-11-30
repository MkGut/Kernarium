// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import AVFAudio
import Foundation
import MediaPlayer

/// The lock screen's and the headphones' controls of a guest that plays out of
/// the foreground. The audio session itself is the runtime's.
@MainActor
final class BackgroundAudioControls {
    private let controller: PauseController
    private let commands = MPRemoteCommandCenter.shared()
    private let info = MPNowPlayingInfoCenter.default()
    private var targets: [(MPRemoteCommand, Any)] = []
    private var observers: [NSObjectProtocol] = []
    private var isPlaying = false

    init(controller: PauseController) {
        self.controller = controller
    }

    /// The controls stay when the guest pauses after its audio ended: Play
    /// starts it again.
    func monitorChanged(_ monitor: BackgroundAudioMonitor?) {
        if monitor == .audible, targets.isEmpty { start() }
        // A gap between tracks is not a pause.
        guard !targets.isEmpty, monitor != .quiet else { return }
        publish(playing: monitor == .audible)
    }

    func stop() {
        guard !targets.isEmpty else { return }
        for (command, target) in targets { command.removeTarget(target) }
        targets = []
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
    }

    private func start() {
        add(commands.playCommand) { .play }
        add(commands.pauseCommand) { .pause }
        add(commands.togglePlayPauseCommand) { [weak self] in self?.isPlaying == true ? .pause : .play }
        add(commands.nextTrackCommand) { .next }
        add(commands.previousTrackCommand) { .previous }
        observeSession()
    }

    private func add(_ command: MPRemoteCommand, _ meaning: @escaping @MainActor () -> GuestMediaCommand) {
        let target = command.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return .commandFailed }
                let command = meaning()
                guard self.controller.remoteCommand(command) else { return .commandFailed }
                self.publish(playing: command != .pause)
                return .success
            }
        }
        targets.append((command, target))
    }

    private func publish(playing: Bool) {
        isPlaying = playing
        info.nowPlayingInfo = [
            MPMediaItemPropertyTitle: "Andarium",
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        info.playbackState = playing ? .playing : .paused
    }

    private func observe(_ name: Notification.Name, _ body: @escaping @MainActor (Notification) -> Void) {
        observers.append(NotificationCenter.default.addObserver(
            forName: name, object: AVAudioSession.sharedInstance(), queue: .main
        ) { notification in
            nonisolated(unsafe) let notification = notification
            MainActor.assumeIsolated { body(notification) }
        })
    }

    private func observeSession() {
        observe(AVAudioSession.routeChangeNotification) { [controller] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            if reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                controller.audioOutputDisconnected()
            }
        }
        // The same two ways of the system as the runtime's output listens to.
        if #available(iOS 27.0, *) {
            observe(AVAudioSession.didBecomeInactiveNotification) { [controller] notification in
                let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                    as? AVAudioSession.DeactivationContext
                if context?.interruptionContext != nil { controller.audioInterruptionBegan() }
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { [controller] notification in
                let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                    as? AVAudioSession.ResumptionContext
                controller.audioInterruptionEnded(shouldResume: context?.recommendation == .shouldResume)
            }
        } else {
            observe(AVAudioSession.interruptionNotification) { [controller] notification in
                let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if type == AVAudioSession.InterruptionType.began.rawValue {
                    controller.audioInterruptionBegan()
                } else {
                    let options = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    controller.audioInterruptionEnded(
                        shouldResume: AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume))
                }
            }
        }
    }
}

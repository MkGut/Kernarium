// SPDX-License-Identifier: GPL-2.0-or-later

import GuestHostCore

/// Explicit commands, never a toggle: the host does not know the player's state.
public enum GuestMediaCommand: String, Sendable {
    case play, pause, next, previous

    public var shellCommand: String { "cmd media_session dispatch \(rawValue)" }
}

/// What came of turning the guest's screen off.
public enum GuestScreenOff: Equatable, Sendable {
    case wasOff, turnedOff
    /// Asked to, and not off in time.
    case stayedOn
}

/// How closely audio that plays unseen is watched.
public enum BackgroundAudioMonitor: Equatable, Sendable {
    /// Only the limits are read, now and then: the runtime says when the audio
    /// goes quiet.
    case audible
    /// A tick a second, under a background-task assertion, until it is audible
    /// again or the guest is paused.
    case quiet
}

/// When a guest may play unseen.
public enum BackgroundAudioLimits {
    public static let minimumAvailableMemoryBytes: UInt64 = 256 << 20
    /// Of one core: iOS ends a process out of sight that averages 80% over a
    /// minute.
    public static let maximumCPUShare = 0.7

    public static func allows(
        freeStorageBytes: UInt64, thermalState: HostThermalState, availableMemoryBytes: UInt64, cpuShare: Double?
    ) -> Bool {
        RunSpace.verdict(freeBytes: freeStorageBytes) == .keepRunning
            && thermalState < .critical
            && availableMemoryBytes >= minimumAvailableMemoryBytes
            && cpuShare.map { $0 < maximumCPUShare } ?? true
    }
}

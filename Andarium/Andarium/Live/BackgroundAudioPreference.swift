// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

struct BackgroundAudioPreference {
    static let key = "andarium.backgroundAudio"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isEnabled: Bool { defaults.object(forKey: Self.key) as? Bool ?? false }

    func keep(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.key)
    }

    func launch(automated: Bool) -> Launch {
        Launch(isEnabled: automated ? false : isEnabled, keepsChanges: !automated)
    }

    struct Launch: Equatable, Sendable {
        var isEnabled: Bool
        var keepsChanges: Bool
    }
}

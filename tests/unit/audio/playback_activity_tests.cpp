// SPDX-License-Identifier: GPL-2.0-or-later

#include "playback_activity.hpp"
#include "require.hpp"

#include <cstdint>

namespace {

using uml::audio::PlaybackActivity;
using uml::testing::require;

void idleTimeTracksOnlyConsumedNonZeroPeriods()
{
    PlaybackActivity activity;
    require(activity.idleMilliseconds(1'000'000'000) == -1,
        "an empty run has no audible period");
    activity.outputAvailable();
    activity.periodConsumed(false, 2'000'000'000);
    require(activity.idleMilliseconds(2'000'000'000) == -1,
        "an all-zero period is not audible");
    activity.periodConsumed(true, 3'000'000'000);
    require(activity.idleMilliseconds(3'007'000'000) == 7,
        "idle time starts when output consumes a non-zero period");
    activity.outputUnavailable();
    require(activity.idleMilliseconds(3'009'000'000) == 9,
        "stopping output preserves the last audible time");
}

void quietTransitionsAreOneShotAndRearmOnAudio()
{
    PlaybackActivity activity;
    activity.outputAvailable();
    activity.periodConsumed(true, 1'000'000'000);
    activity.checkQuiet(1'999'999'999);
    require(activity.quietTransitions() == 0,
        "audio remains audible before one second of silence");
    activity.checkQuiet(2'000'000'000);
    activity.checkQuiet(3'000'000'000);
    require(activity.quietTransitions() == 1,
        "one second of silence delivers one quiet transition");
    activity.periodConsumed(true, 4'000'000'000);
    activity.outputUnavailable();
    activity.outputUnavailable();
    require(activity.quietTransitions() == 2,
        "a new audible period rearms the next quiet transition");
    activity.periodConsumed(true, 5'000'000'000);
    require(activity.idleMilliseconds(5'000'000'000) == 0 &&
            activity.quietTransitions() == 2,
        "a consumed period after stop updates idle time without rearming output");
}

void resetStartsANewRun()
{
    PlaybackActivity activity;
    activity.outputAvailable();
    activity.periodConsumed(true, 5'000'000'000);
    activity.checkQuiet(6'000'000'000);
    activity.reset();
    require(activity.idleMilliseconds(6'000'000'000) == -1,
        "reset clears the previous run's timestamp");
    require(activity.quietTransitions() == 0,
        "reset clears the previous run's transitions");
}

} // namespace

int main()
{
    idleTimeTracksOnlyConsumedNonZeroPeriods();
    quietTransitionsAreOneShotAndRearmOnAudio();
    resetStartsANewRun();
}

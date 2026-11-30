// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <atomic>
#include <chrono>
#include <cstdint>

#if defined(__APPLE__)
#include <mach/mach_time.h>
#endif

namespace uml::audio {

[[nodiscard]] inline std::uint64_t monotonicNanoseconds() noexcept
{
#if defined(__APPLE__)
    static const auto timebase = [] {
        mach_timebase_info_data_t value {};
        if (mach_timebase_info(&value) != 0 || value.denom == 0) {
            value.numer = 1;
            value.denom = 1;
        }
        return value;
    }();
    const auto ticks = mach_continuous_time();
    return (ticks / timebase.denom) * timebase.numer +
        ((ticks % timebase.denom) * timebase.numer) / timebase.denom;
#else
    return static_cast<std::uint64_t>(
        std::chrono::duration_cast<std::chrono::nanoseconds>(
            std::chrono::steady_clock::now().time_since_epoch()).count());
#endif
}

using AudioQuietCallback = void (*)(void* context);

class PlaybackActivity final {
public:
    static constexpr std::uint64_t quietAfterNanoseconds = 1'000'000'000;

    PlaybackActivity() = default;
    PlaybackActivity(const PlaybackActivity&) = delete;
    PlaybackActivity& operator=(const PlaybackActivity&) = delete;

    void reset() noexcept
    {
        state_.store(0, std::memory_order_release);
        quietTransitions_.store(0, std::memory_order_release);
    }

    void outputAvailable() noexcept
    {
        auto state = state_.load(std::memory_order_acquire);
        while (!state_.compare_exchange_weak(state,
                   (state & ~audibleBit) | availableBit,
                   std::memory_order_acq_rel)) {
        }
    }

    void outputUnavailable() noexcept
    {
        auto state = state_.load(std::memory_order_acquire);
        while ((state & (availableBit | audibleBit)) != 0) {
            if (state_.compare_exchange_weak(
                    state, state & ~(availableBit | audibleBit),
                    std::memory_order_acq_rel)) {
                if ((state & audibleBit) != 0)
                    quietTransitions_.fetch_add(1, std::memory_order_release);
                return;
            }
        }
    }

    void periodConsumed(bool nonZero, std::uint64_t monotonicNanoseconds) noexcept
    {
        if (!nonZero)
            return;
        const auto timestamp = (monotonicNanoseconds / clockQuantum) << stateBits;
        auto state = state_.load(std::memory_order_acquire);
        for (;;) {
            const auto next = timestamp | (state & availableBit) |
                ((state & availableBit) != 0 ? audibleBit : 0);
            if (state_.compare_exchange_weak(
                    state, next, std::memory_order_acq_rel))
                return;
        }
    }

    void checkQuiet(std::uint64_t monotonicNanoseconds) noexcept
    {
        auto state = state_.load(std::memory_order_acquire);
        while ((state & audibleBit) != 0) {
            const auto last = (state >> stateBits) * clockQuantum;
            if (monotonicNanoseconds < last ||
                monotonicNanoseconds - last < quietAfterNanoseconds)
                return;
            if (state_.compare_exchange_weak(
                    state, state & ~audibleBit, std::memory_order_acq_rel)) {
                quietTransitions_.fetch_add(1, std::memory_order_release);
                return;
            }
        }
    }

    [[nodiscard]] std::int64_t idleMilliseconds(
        std::uint64_t monotonicNanoseconds) const noexcept
    {
        const auto state = state_.load(std::memory_order_acquire);
        const auto last = (state >> stateBits) * clockQuantum;
        if (last == 0)
            return -1;
        return static_cast<std::int64_t>(
            (monotonicNanoseconds > last ? monotonicNanoseconds - last : 0) /
            1'000'000);
    }

    [[nodiscard]] std::uint64_t quietTransitions() const noexcept
    {
        return quietTransitions_.load(std::memory_order_acquire);
    }

private:
    static constexpr unsigned stateBits = 2;
    static constexpr std::uint64_t clockQuantum = 1U << stateBits;
    static constexpr std::uint64_t availableBit = 1U;
    static constexpr std::uint64_t audibleBit = 2U;
    static_assert(std::atomic<std::uint64_t>::is_always_lock_free);

    std::atomic<std::uint64_t> state_ {};
    std::atomic<std::uint64_t> quietTransitions_ {};
};

} // namespace uml::audio

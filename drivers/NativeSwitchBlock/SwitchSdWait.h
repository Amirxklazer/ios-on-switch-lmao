// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdint.h>

enum class SwitchSdWaitMode : uint8_t {
    kHardwareOnly,
    kAnyPending,
    kTier0Read,
};

inline bool switchSdShouldWakePipeline(SwitchSdWaitMode mode, bool hasPendingWork, uint32_t tier0ReadGen,
                                       uint32_t seenTier0ReadGen)
{
    switch (mode) {
    case SwitchSdWaitMode::kHardwareOnly:
        return false;
    case SwitchSdWaitMode::kAnyPending:
        return hasPendingWork;
    case SwitchSdWaitMode::kTier0Read:
        return tier0ReadGen != seenTier0ReadGen;
    }
    return false;
}

inline bool switchSdHasFlushWork(bool hasSyncs, bool hasFuaPending, uint32_t queuedTier0Reads, unsigned chainsSinceSync,
                                 unsigned syncDeferChains)
{
    return (hasSyncs || hasFuaPending) && (queuedTier0Reads == 0u || chainsSinceSync >= syncDeferChains);
}

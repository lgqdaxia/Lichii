// SPDX-FileCopyrightText: Copyright 2026 Lichii Emulator Project
// SPDX-License-Identifier: GPL-3.0-or-later

#pragma once

#include <algorithm>
#include <iterator>
#include <map>

#include "common/assert.h"
#include "common/common_types.h"

namespace VideoCommon {

/// Each boundary starts a run of guest bytes. A tick describes data already in guest memory.
/// Kept bytes are excluded from an active collector's writes; an unmap only sets this flag.
/// Active collectors have disjoint ranges. They prepare chunk edges at admission and split
/// additional boundaries on notifications, so landing a chunk never has to allocate a record.
class CollectorWritebackRanges {
    struct State {
        u64 tick{};
        u64 source_size{}; // Zero for a guest store.
        bool kept{};
        bool operator==(const State&) const = default;
    };
    using Runs = std::map<DAddr, State>;

public:
    [[nodiscard]] bool Empty() const {
        return runs.empty();
    }

    void Prepare(DAddr begin, DAddr end) {
        Split(begin);
        Split(end);
    }

    /// Keep a subrange without attributing a data write to it.
    void Keep(DAddr begin, DAddr end) {
        Update(begin, end, [](State& state) { state.kept = true; });
    }

    /// A guest store or another image wrote these bytes while a collector was pending.
    void NoteWrite(DAddr begin, DAddr end, u64 tick, u64 source_size, bool keep) {
        Update(begin, end, [&](State& state) {
            SetData(state, tick, source_size);
            state.kept |= keep;
        });
    }

    [[nodiscard]] bool HasWritable(DAddr begin, DAddr end) const {
        return std::any_of(runs.lower_bound(begin), runs.lower_bound(end),
                           [](const auto& run) { return !run.second.kept; });
    }

    template <class Func>
    void ForEachWritable(DAddr begin, DAddr end, Func&& func) const {
        DAddr cursor = begin;
        const auto limit = runs.lower_bound(end);
        for (auto it = runs.lower_bound(begin); it != limit; ++it) {
            if (it->second.kept) {
                if (cursor < it->first) {
                    func(cursor, it->first);
                }
                cursor = std::next(it)->first;
            }
        }
        if (cursor < end) {
            func(cursor, end);
        }
    }

    /// Both edges were prepared before eviction or when a write/unmap was reported.
    void Land(DAddr begin, DAddr end, u64 tick, u64 source_size) {
        auto it = runs.find(begin);
        const auto limit = runs.find(end);
        ASSERT(it != runs.end() && limit != runs.end());
        for (; it != limit; ++it) {
            SetData(it->second, tick, source_size);
        }
    }

    /// Visits the actual (possibly partial) coverage for any reader, including an alias.
    template <class Func>
    void ForEachLanded(DAddr begin, DAddr end, Func&& func) const {
        if (begin >= end || runs.empty()) {
            return;
        }
        auto it = runs.upper_bound(begin);
        if (it != runs.begin()) {
            --it;
        }
        for (; it != runs.end() && it->first < end; ++it) {
            if (it->second.tick == 0) {
                continue;
            }
            const auto next = std::next(it);
            const DAddr last = next == runs.end() ? end : (std::min)(end, next->first);
            func((std::max)(begin, it->first), last, it->second.tick, it->second.source_size);
        }
    }

    /// Regular writeback history now owns these complete runs at least as recently. As with
    /// the ordinary per-page records, leave partially covered records alone.
    void Supersede(DAddr begin, DAddr end, u64 tick) {
        bool changed = false;
        for (auto it = runs.lower_bound(begin); it != runs.end() && it->first < end; ++it) {
            const auto next = std::next(it);
            if (next != runs.end() && next->first <= end && it->second.tick != 0 &&
                it->second.tick <= tick) {
                it->second = {};
                changed = true;
            }
        }
        if (changed) {
            Finish(begin, end, false, false);
        }
    }

    /// Retire the transfer's keep flags and compact its finished runs. A neighbouring active
    /// transfer can share its boundary and still needs that key for allocation-free landing.
    void Finish(DAddr begin, DAddr end, bool keep_begin, bool keep_end) noexcept {
        auto it = runs.lower_bound(begin);
        while (it != runs.end() && it->first <= end) {
            if (it->first < end) {
                it->second.kept = false;
            }
            const bool edge = (it->first == begin && keep_begin) || (it->first == end && keep_end);
            const State before = it == runs.begin() ? State{} : std::prev(it)->second;
            if (!edge && it->second == before) {
                it = runs.erase(it);
            } else {
                ++it;
            }
        }
    }

private:
    static void SetData(State& state, u64 tick, u64 source_size) {
        if (tick >= state.tick) {
            state.tick = tick;
            state.source_size = source_size;
        }
    }

    Runs::iterator Split(DAddr at) {
        auto next = runs.lower_bound(at);
        if (next != runs.end() && next->first == at) {
            return next;
        }
        const State before = next == runs.begin() ? State{} : std::prev(next)->second;
        return runs.emplace_hint(next, at, before);
    }

    template <class Func>
    void Update(DAddr begin, DAddr end, Func&& func) {
        auto it = Split(begin);
        const auto limit = Split(end);
        for (; it != limit; ++it) {
            func(it->second);
        }
    }

    Runs runs;
};

} // namespace VideoCommon

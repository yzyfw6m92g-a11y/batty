package io.github.yzyfw6m92g_a11y.batty;

import java.util.HashMap;
import java.util.Map;

/**
 * Turns successive readings of "charge used since the last charge" into what each app is using
 * now, and decides which one (if any) is using a lot. Plain Java, tested on its own.
 *
 * Android only gives running totals, so the recent figure is the difference between now and a
 * remembered reading 10-90 minutes old, over the time between them. Two readings are kept, rolled
 * every 15 minutes, so there is nearly always one in that range.
 */
final class UsageTracker {
    /** Shorter spans are too coarse to mean anything. */
    static final long MIN_AGE_MS = 10 * 60_000L;
    static final long ROLL_MS = 15 * 60_000L;
    static final long MAX_AGE_MS = 90 * 60_000L;
    /** One app averaging this much over that span is heavy; it stays heavy until it drops under the lower mark. */
    static final double HEAVY_ENTER_WATTS = 1.0;
    static final double HEAVY_EXIT_WATTS = 0.6;
    /** No phone or tablet app draws this much, so a figure above it is a corrupt counter and is dropped. */
    static final double MAX_PLAUSIBLE_WATTS = 100.0;

    static final class Sample {
        final long timeMs;
        final Map<Integer, Double> mah;

        Sample(long timeMs, Map<Integer, Double> mah) {
            this.timeMs = timeMs;
            this.mah = mah;
        }

        double total() {
            double total = 0;
            for (double v : mah.values()) total += v;
            return total;
        }
    }

    /** What's remembered between readings. */
    static final class State {
        Sample older;
        Sample newer;
        /** The app currently called out, or -1. */
        int heavyUid = -1;
    }

    static final class Result {
        /** Average draw over the span, in watts, for each app that used any. Empty until there's a span. */
        final Map<Integer, Double> watts = new HashMap<>();
        /** How long the span is (0: none yet). */
        long spanMs;
        /** The app to call out, or -1. */
        int heavyUid = -1;
    }

    private UsageTracker() {}

    /**
     * @param ownUid never called out (an app doesn't accuse itself)
     * @param volts  what the battery runs at, to turn charge into power
     */
    static Result evaluate(State state, Sample now, double volts, int ownUid) {
        Result result = new Result();

        // A reading that totals less than the remembered one means the battery was charged and
        // Android started counting again: the old readings no longer apply.
        Sample reference = state.newer;
        if (reference != null && now.total() < reference.total() - 2) {
            state.older = null;
            state.newer = null;
            state.heavyUid = -1;
        }

        Sample base = null;
        if (usable(state.older, now)) base = state.older;
        else if (usable(state.newer, now)) base = state.newer;

        if (base != null) {
            result.spanMs = now.timeMs - base.timeMs;
            double hours = result.spanMs / 3_600_000.0;
            for (Map.Entry<Integer, Double> entry : now.mah.entrySet()) {
                double before = base.mah.getOrDefault(entry.getKey(), 0.0);
                double delta = entry.getValue() - before;
                if (delta <= 0) continue;
                double watts = delta / 1000.0 * volts / hours;
                if (Double.isFinite(watts) && watts <= MAX_PLAUSIBLE_WATTS) result.watts.put(entry.getKey(), watts);
            }
            result.heavyUid = pickHeavy(state, result.watts, ownUid);
        } else {
            state.heavyUid = -1;
        }

        // Keep the two readings rolling.
        if (state.newer == null || now.timeMs - state.newer.timeMs > MAX_AGE_MS) {
            state.older = null;
            state.newer = now;
        } else if (now.timeMs - state.newer.timeMs >= ROLL_MS) {
            state.older = state.newer;
            state.newer = now;
        }
        return result;
    }

    private static boolean usable(Sample sample, Sample now) {
        if (sample == null) return false;
        long age = now.timeMs - sample.timeMs;
        return age >= MIN_AGE_MS && age <= MAX_AGE_MS;
    }

    /** Hysteresis: an already-heavy app keeps the call-out above the lower mark. */
    private static int pickHeavy(State state, Map<Integer, Double> watts, int ownUid) {
        Double current = watts.get(state.heavyUid);
        if (state.heavyUid >= 0 && current != null && current >= HEAVY_EXIT_WATTS
                && !UsageDump.isSystem(state.heavyUid)) {
            return state.heavyUid;
        }
        int best = -1;
        double bestWatts = HEAVY_ENTER_WATTS;
        for (Map.Entry<Integer, Double> entry : watts.entrySet()) {
            int uid = entry.getKey();
            if (UsageDump.isSystem(uid) || uid == ownUid) continue;
            if (entry.getValue() >= bestWatts) {
                best = uid;
                bestWatts = entry.getValue();
            }
        }
        state.heavyUid = best;
        return best;
    }
}

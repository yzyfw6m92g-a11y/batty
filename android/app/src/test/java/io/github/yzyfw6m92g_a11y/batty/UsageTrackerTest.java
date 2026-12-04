package io.github.yzyfw6m92g_a11y.batty;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import java.util.HashMap;
import java.util.Map;
import org.junit.Test;

public class UsageTrackerTest {
    private static final long MIN = 60_000L;
    private static final double VOLTS = 3.85;
    private static final int OWN = 10999;
    private static final int APP_A = 10001, APP_B = 10002, SYSTEM = 1000;

    private static UsageTracker.Sample sample(long minutes, double a, double b, double system) {
        Map<Integer, Double> mah = new HashMap<>();
        mah.put(APP_A, a);
        mah.put(APP_B, b);
        mah.put(SYSTEM, system);
        return new UsageTracker.Sample(minutes * MIN, mah);
    }

    @Test
    public void watts_areChargeUsedTimesVoltsOverTheSpan() {
        UsageTracker.State state = new UsageTracker.State();
        UsageTracker.evaluate(state, sample(0, 100, 50, 300), VOLTS, OWN);
        // 260 mAh in 20 minutes = 0.26 Ah x 3.85 V / (1/3 h) = 3.0 W
        UsageTracker.Result result = UsageTracker.evaluate(state, sample(20, 360, 50, 300), VOLTS, OWN);
        assertEquals(20 * MIN, result.spanMs);
        assertEquals(3.003, result.watts.get(APP_A), 0.01);
        assertFalse(result.watts.containsKey(APP_B));   // used nothing in the span
    }

    @Test
    public void noSpanUntilTenMinutes() {
        UsageTracker.State state = new UsageTracker.State();
        UsageTracker.evaluate(state, sample(0, 100, 50, 300), VOLTS, OWN);
        UsageTracker.Result early = UsageTracker.evaluate(state, sample(5, 400, 50, 300), VOLTS, OWN);
        assertEquals(0, early.spanMs);
        assertEquals(-1, early.heavyUid);   // a fresh install doesn't cry wolf
        assertTrue(early.watts.isEmpty());
    }

    /** Charge that an app at `watts` uses over 20 minutes. */
    private static double mahAt(double watts) {
        return watts * (20 / 60.0) / VOLTS * 1000;
    }

    /** A tracker whose only remembered reading is from 20 minutes ago, with `heavy` already called out. */
    private static UsageTracker.State remembering(int heavy) {
        UsageTracker.State state = new UsageTracker.State();
        state.older = sample(0, 0, 0, 0);
        state.newer = sample(0, 0, 0, 0);
        state.heavyUid = heavy;
        return state;
    }

    @Test
    public void anAppBecomesHeavyAtOneWatt() {
        assertEquals(-1, UsageTracker.evaluate(remembering(-1), sample(20, mahAt(0.9), 0, 0), VOLTS, OWN).heavyUid);
        assertEquals(APP_A, UsageTracker.evaluate(remembering(-1), sample(20, mahAt(1.1), 0, 0), VOLTS, OWN).heavyUid);
    }

    @Test
    public void aHeavyAppStaysHeavyDownToSixTenthsOfAWatt() {
        // Between the marks: 0.8 W doesn't make an app heavy, but keeps it so once it is.
        assertEquals(-1, UsageTracker.evaluate(remembering(-1), sample(20, mahAt(0.8), 0, 0), VOLTS, OWN).heavyUid);
        assertEquals(APP_A, UsageTracker.evaluate(remembering(APP_A), sample(20, mahAt(0.8), 0, 0), VOLTS, OWN).heavyUid);
        // Under the lower mark it clears.
        assertEquals(-1, UsageTracker.evaluate(remembering(APP_A), sample(20, mahAt(0.5), 0, 0), VOLTS, OWN).heavyUid);
    }

    @Test
    public void aHeavyAppThatStoppedUsingPowerClears() {
        // The remembered heavy app used nothing in the span: gone from the figures, so cleared.
        assertEquals(-1, UsageTracker.evaluate(remembering(APP_A), sample(20, 0, mahAt(0.2), 0), VOLTS, OWN).heavyUid);
    }

    @Test
    public void theBiggestOfTwoHeavyAppsWins() {
        assertEquals(APP_B, UsageTracker.evaluate(remembering(-1), sample(20, mahAt(1.5), mahAt(2.5), 0), VOLTS, OWN).heavyUid);
    }

    @Test
    public void theSystemAndTheAppItselfAreNeverCalledOut() {
        UsageTracker.State state = new UsageTracker.State();
        Map<Integer, Double> start = new HashMap<>();
        start.put(SYSTEM, 0.0);
        start.put(OWN, 0.0);
        UsageTracker.evaluate(state, new UsageTracker.Sample(0, start), VOLTS, OWN);
        Map<Integer, Double> later = new HashMap<>();
        later.put(SYSTEM, 500.0);
        later.put(OWN, 500.0);
        UsageTracker.Result result = UsageTracker.evaluate(state, new UsageTracker.Sample(20 * MIN, later), VOLTS, OWN);
        assertTrue(result.watts.get(SYSTEM) > 1);
        assertEquals(-1, result.heavyUid);
    }

    @Test
    public void aCorruptCounterIsDroppedNotShownOrCalledOut() {
        UsageTracker.State state = remembering(-1);
        // One app's total jumps by a billion mAh: that's a glitch, not 10^8 watts.
        UsageTracker.Result result = UsageTracker.evaluate(state, sample(20, 1e9, mahAt(0.3), 0), VOLTS, OWN);
        assertFalse(result.watts.containsKey(APP_A));
        assertEquals(0.3, result.watts.get(APP_B), 0.01);   // its neighbours are unaffected
        assertEquals(-1, result.heavyUid);
    }

    @Test
    public void aChargeStartsTheCountOver() {
        UsageTracker.State state = new UsageTracker.State();
        UsageTracker.evaluate(state, sample(0, 500, 400, 900), VOLTS, OWN);
        UsageTracker.Result afterCharge = UsageTracker.evaluate(state, sample(30, 5, 4, 9), VOLTS, OWN);
        assertEquals(0, afterCharge.spanMs);            // old readings thrown away, not "negative use"
        assertTrue(afterCharge.watts.isEmpty());
    }

    @Test
    public void aReadingOlderThanNinetyMinutesIsNotUsed() {
        UsageTracker.State state = new UsageTracker.State();
        UsageTracker.evaluate(state, sample(0, 0, 0, 0), VOLTS, OWN);
        UsageTracker.Result result = UsageTracker.evaluate(state, sample(200, 500, 0, 0), VOLTS, OWN);
        assertEquals(0, result.spanMs);
        // …but it becomes the new starting point.
        UsageTracker.Result next = UsageTracker.evaluate(state, sample(230, 700, 0, 0), VOLTS, OWN);
        assertEquals(30 * MIN, next.spanMs);
    }

    @Test
    public void twoReadingsKeepRolling() {
        UsageTracker.State state = new UsageTracker.State();
        UsageTracker.evaluate(state, sample(0, 0, 0, 0), VOLTS, OWN);
        UsageTracker.evaluate(state, sample(16, 10, 0, 0), VOLTS, OWN);     // rolls: older = t0, newer = t16
        UsageTracker.Result result = UsageTracker.evaluate(state, sample(26, 20, 0, 0), VOLTS, OWN);
        assertEquals(26 * MIN, result.spanMs);          // measured from the oldest usable reading
    }
}

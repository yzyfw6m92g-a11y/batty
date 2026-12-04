package io.github.yzyfw6m92g_a11y.batty;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

/** The one time the widget and reports may lag: this device is nearly out of battery. */
public class SchedulerTest {

    @Test
    public void normalBatteryKeepsTheUsualPace() {
        assertEquals(Scheduler.INTERVAL_MS, Scheduler.intervalMs(80, false));
        assertEquals(Scheduler.INTERVAL_MS, Scheduler.intervalMs(11, false));
    }

    @Test
    public void nearlyEmptyAndUnpluggedSpreadsOut() {
        assertTrue(Scheduler.isSuperLimited(10, false));
        assertTrue(Scheduler.isSuperLimited(3, false));
        assertEquals(Scheduler.LOW_BATTERY_INTERVAL_MS, Scheduler.intervalMs(5, false));
    }

    @Test
    public void chargingIsNeverLimited() {
        assertFalse(Scheduler.isSuperLimited(2, true));
        assertEquals(Scheduler.INTERVAL_MS, Scheduler.intervalMs(2, true));
    }

    @Test
    public void unknownLevelIsNotLimited() {
        assertFalse(Scheduler.isSuperLimited(-1, false));
    }

    @Test
    public void spreadOutReportsStillBeatTheStaleLimit() {
        // Inexact alarms can fire up to 75% late.
        long slowest = (long) (Scheduler.LOW_BATTERY_INTERVAL_MS * 1.75);
        assertTrue(slowest < Lineup.STALE_MS);
    }
}

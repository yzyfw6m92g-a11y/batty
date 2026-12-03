package io.github.yzyfw6m92g_a11y.batty;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import org.junit.Test;

public class UsageDumpTest {

    /** A trimmed excerpt of real `dumpsys batterystats --usage` output from a tablet. */
    private static String sample() throws IOException {
        try (InputStream in = UsageDumpTest.class.getResourceAsStream("/usage-sample.txt")) {
            return new String(in.readAllBytes(), StandardCharsets.UTF_8);
        }
    }

    @Test
    public void readsCapacityAndEveryApp() throws IOException {
        UsageDump.Parsed parsed = UsageDump.parse(sample());
        assertEquals(9800, parsed.capacityMah, 0.01);
        assertEquals(2503, parsed.mahByUid.get(10237), 0.01);   // u0a237
        assertEquals(890, parsed.mahByUid.get(1000), 0.01);     // the system server
        assertEquals(634, parsed.mahByUid.get(10432), 0.01);
        assertEquals(254, parsed.mahByUid.get(0), 0.01);
        assertEquals(111, parsed.mahByUid.get(10614), 0.01);
    }

    @Test
    public void ignoresTheDetailLinesUnderEachApp() throws IOException {
        // "screen=2380 cpu=29.9 …" and "(on battery, screen on) …" are details, not apps.
        assertEquals(7, UsageDump.parse(sample()).mahByUid.size());
    }

    @Test
    public void workProfileAppsGetTheirOwnUid() {
        UsageDump.Parsed parsed = UsageDump.parse("    UID u10a237: 12.5 fg: 1.0 (1m)\n");
        assertEquals(12.5, parsed.mahByUid.get(1010237), 0.001);
    }

    @Test
    public void isolatedAndUnknownKindsAreSkipped() {
        UsageDump.Parsed parsed = UsageDump.parse("    UID u0i5: 3.0\n    UID u0s1000: 4.0\n    UID 5006: 64.4 bg: 64.4\n");
        assertEquals(1, parsed.mahByUid.size());
        assertEquals(64.4, parsed.mahByUid.get(5006), 0.001);
    }

    @Test
    public void nothingUsedIsLeftOut() {
        assertTrue(UsageDump.parse("    UID u0a1: 0.0\n    UID u0a2: 0\n").mahByUid.isEmpty());
    }

    @Test
    public void emptyOrDeniedOutputGivesNothing() {
        assertTrue(UsageDump.parse("").mahByUid.isEmpty());
        UsageDump.Parsed denied = UsageDump.parse("Permission Denial: can't dump batterystats from pid=1, uid=10500\n");
        assertTrue(denied.mahByUid.isEmpty());
        assertEquals(0, denied.capacityMah, 0);
    }

    @Test
    public void systemUidsAreBelowTenThousand() {
        assertTrue(UsageDump.isSystem(1000));
        assertTrue(UsageDump.isSystem(0));
        assertTrue(UsageDump.isSystem(1_001_000));     // system uid inside another user
        assertFalse(UsageDump.isSystem(10237));
        assertFalse(UsageDump.isSystem(1_010_237));
    }
}

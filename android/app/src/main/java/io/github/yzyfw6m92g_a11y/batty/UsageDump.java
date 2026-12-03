package io.github.yzyfw6m92g_a11y.batty;

import java.util.HashMap;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Reads the output of `dumpsys batterystats --usage`: Android's own estimate of the charge each
 * app has used since the battery was last charged. Plain Java (no Android types), so it can be
 * tested on its own.
 *
 * The lines that matter look like
 *
 *     Capacity: 9800, Rated: 10880, Typical: 11200, Computed drain: 9182, actual drain: 9182
 *     UID u0a237: 2503 fg: 53.9 (2h 18m 14s 251ms) bg: 52.8 (…) …
 *     UID 1000: 890 fg: 0.00581 (466ms) bg: 890 …
 *
 * with the number after the name in milliamp-hours. Lines of detail under each (cpu=, screen=, …)
 * are ignored.
 */
final class UsageDump {

    static final class Parsed {
        /** What the battery holds, in milliamp-hours (0 when the dump doesn't say). */
        final double capacityMah;
        /** Charge used by every app and the system since the last charge, in milliamp-hours. */
        final Map<Integer, Double> mahByUid;

        Parsed(double capacityMah, Map<Integer, Double> mahByUid) {
            this.capacityMah = capacityMah;
            this.mahByUid = mahByUid;
        }

        double totalMah() {
            double total = 0;
            for (double mah : mahByUid.values()) total += mah;
            return total;
        }
    }

    private static final Pattern CAPACITY = Pattern.compile("^\\s*Capacity: ([0-9.]+)");
    // "UID u0a237: 2503 …", "UID u10a237: …" (work profile), "UID 1000: …". Only the top-level lines,
    // indented four spaces; the per-component lines under them are deeper.
    private static final Pattern UID = Pattern.compile("^ {4}UID (u(\\d+)([a-z])(\\d+)|(\\d+)): ([0-9]+(?:\\.[0-9]+)?(?:[eE][-+]?[0-9]+)?)");

    private UsageDump() {}

    static Parsed parse(String text) {
        double capacity = 0;
        Map<Integer, Double> byUid = new HashMap<>();
        for (String line : text.split("\n")) {
            if (capacity == 0) {
                Matcher c = CAPACITY.matcher(line);
                if (c.find()) capacity = Double.parseDouble(c.group(1));
            }
            Matcher m = UID.matcher(line);
            if (!m.find()) continue;
            Integer uid = uidOf(m);
            if (uid == null) continue;
            double mah = Double.parseDouble(m.group(6));
            if (mah > 0) byUid.merge(uid, mah, Double::sum);
        }
        return new Parsed(capacity, byUid);
    }

    /** "u0a237" → 10237, "u10a237" → 1010237, "1000" → 1000. Isolated and other kinds: null. */
    private static Integer uidOf(Matcher m) {
        if (m.group(5) != null) return Integer.parseInt(m.group(5));
        if (!"a".equals(m.group(3))) return null;
        return Integer.parseInt(m.group(2)) * 100_000 + 10_000 + Integer.parseInt(m.group(4));
    }

    /** Below 10000 are the system's own (root, system server, radio, …). */
    static boolean isSystem(int uid) {
        return uid % 100_000 < 10_000;
    }
}

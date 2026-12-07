package io.github.yzyfw6m92g_a11y.batty;

import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.os.BatteryManager;
import android.util.Log;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.TimeUnit;

/**
 * Which apps are using this device's battery: Android's own estimate (the numbers behind
 * Settings → Battery usage), and which one is using a lot right now.
 *
 * Android keeps that from ordinary apps. The only door left open is the `dumpsys batterystats
 * --usage` command, and only for an app holding DUMP and PACKAGE_USAGE_STATS, which adb grants once
 * per device (see {@link #setupCommands}). Without them this says so and does nothing else.
 * Parsing is {@link UsageDump}; "using a lot right now" is {@link UsageTracker}.
 */
final class AppUsage {
    static final String DUMP = "android.permission.DUMP";
    static final String USAGE_STATS = "android.permission.PACKAGE_USAGE_STATS";
    private static final String TAG = "BatronUsage";

    enum Status { OK, NEEDS_SETUP, UNAVAILABLE }

    /** One app (or the system as a whole). */
    static final class Item {
        final int uid;
        final String name;
        /** Charge used since the last charge, in milliamp-hours. */
        final double mah;
        /** That as a share of the whole battery, 0-100. */
        final int percent;
        /** Average draw over the recent span, in watts (0: no span yet, or it used nothing). */
        final double watts;
        final boolean system;

        Item(int uid, String name, double mah, int percent, double watts, boolean system) {
            this.uid = uid;
            this.name = name;
            this.mah = mah;
            this.percent = percent;
            this.watts = watts;
            this.system = system;
        }
    }

    static final class Report {
        final Status status;
        final long atMs;
        /** Biggest first since the last charge; the heavy one is always included. */
        final List<Item> items;
        /** The app using a lot right now, or null. */
        final Item heavy;
        /** How long "right now" is measured over (0: not yet). */
        final long spanMs;

        Report(Status status, long atMs, List<Item> items, Item heavy, long spanMs) {
            this.status = status;
            this.atMs = atMs;
            this.items = items;
            this.heavy = heavy;
            this.spanMs = spanMs;
        }
    }

    private static final String KEY_REPORT = "usage_report";
    private static final String KEY_STATE = "usage_state";
    /** Asking again sooner than this just returns the last answer. */
    private static final long FRESH_MS = 5 * 60_000L;
    private static final long TIMEOUT_MS = 15_000L;
    private static final int KEEP = 7;

    private AppUsage() {}

    /** The two commands that turn it on, ready to paste. */
    static String setupCommands(Context context) {
        String pkg = context.getPackageName();
        return "adb shell pm grant " + pkg + " " + DUMP + "\n"
                + "adb shell pm grant " + pkg + " " + USAGE_STATS;
    }

    static boolean permitted(Context context) {
        return context.checkSelfPermission(DUMP) == PackageManager.PERMISSION_GRANTED;
    }

    /** What was last worked out, for drawing the screen. Null if never. */
    static Report cached(Context context) {
        String raw = Reporter.prefs(context).getString(KEY_REPORT, null);
        return raw == null ? null : fromJson(raw);
    }

    /** True when the screen should tell the user how to turn this on. */
    static boolean needsSetup(Context context) {
        if (!permitted(context)) return true;
        Report last = cached(context);
        return last != null && last.status == Status.NEEDS_SETUP;
    }

    /**
     * Works out a fresh answer (about half a second; call off the main thread), unless one is
     * under five minutes old and `force` is false.
     */
    static synchronized Report refresh(Context context, boolean force) {
        long now = System.currentTimeMillis();
        Report last = cached(context);
        if (!force && last != null && last.status == Status.OK && now - last.atMs < FRESH_MS) return last;
        if (!permitted(context)) return save(context, new Report(Status.NEEDS_SETUP, now, new ArrayList<>(), null, 0));

        try {
            return work(context, now);
        } catch (RuntimeException e) {
            Log.w(TAG, "couldn't work out app usage", e);
            return save(context, new Report(Status.UNAVAILABLE, now, new ArrayList<>(), null, 0));
        }
    }

    private static Report work(Context context, long now) {
        String output = dump();
        if (output == null) return save(context, new Report(Status.UNAVAILABLE, now, new ArrayList<>(), null, 0));
        if (output.contains("Permission Denial") || output.contains("SecurityException")) {
            return save(context, new Report(Status.NEEDS_SETUP, now, new ArrayList<>(), null, 0));
        }
        UsageDump.Parsed parsed = UsageDump.parse(output);
        if (parsed.mahByUid.isEmpty()) {
            return save(context, new Report(Status.UNAVAILABLE, now, new ArrayList<>(), null, 0));
        }

        SharedPreferences prefs = Reporter.prefs(context);
        UsageTracker.State state = stateFromJson(prefs.getString(KEY_STATE, null));
        UsageTracker.Sample sample = new UsageTracker.Sample(now, parsed.mahByUid);
        UsageTracker.Result recent = UsageTracker.evaluate(state, sample, volts(context), android.os.Process.myUid());
        prefs.edit().putString(KEY_STATE, stateToJson(state)).apply();

        return save(context, build(context, parsed, recent, now));
    }

    // MARK: - Building the answer

    private static Report build(Context context, UsageDump.Parsed parsed, UsageTracker.Result recent, long now) {
        double capacity = parsed.capacityMah > 0 ? parsed.capacityMah : Math.max(1, parsed.totalMah());
        PackageManager packages = context.getPackageManager();

        List<Item> all = new ArrayList<>();
        double systemMah = 0, systemWatts = 0, otherMah = 0, otherWatts = 0;
        int myUser = android.os.Process.myUid() / 100_000;
        for (Map.Entry<Integer, Double> entry : parsed.mahByUid.entrySet()) {
            int uid = entry.getKey();
            double watts = recent.watts.getOrDefault(uid, 0.0);
            if (UsageDump.isSystem(uid)) {
                systemMah += entry.getValue();
                systemWatts += watts;
            } else if (uid / 100_000 != myUser) {
                // Another profile's app (Secure Folder, a work profile): Android won't tell us which one.
                otherMah += entry.getValue();
                otherWatts += watts;
            } else {
                all.add(new Item(uid, nameOf(packages, uid), entry.getValue(),
                        percentOf(entry.getValue(), capacity), watts, false));
            }
        }
        if (systemMah > 0) {
            all.add(new Item(1000, "Android system", systemMah, percentOf(systemMah, capacity), systemWatts, true));
        }
        if (otherMah > 0) {
            all.add(new Item(-2, "Other profiles", otherMah, percentOf(otherMah, capacity), otherWatts, true));
        }
        all.sort((a, b) -> Double.compare(b.mah, a.mah));

        Item heavy = null;
        for (Item item : all) if (item.uid == recent.heavyUid) heavy = item;

        List<Item> kept = new ArrayList<>(all.subList(0, Math.min(KEEP, all.size())));
        if (heavy != null && !kept.contains(heavy)) kept.add(heavy);
        return new Report(Status.OK, now, kept, heavy, recent.spanMs);
    }

    private static int percentOf(double mah, double capacity) {
        return (int) Math.round(mah / capacity * 100);
    }

    private static String nameOf(PackageManager packages, int uid) {
        String[] names;
        try {
            names = packages.getPackagesForUid(uid);
        } catch (RuntimeException e) {
            return "App " + uid;
        }
        if (names == null || names.length == 0) return "App " + uid;
        try {
            ApplicationInfo info = packages.getApplicationInfo(names[0], 0);
            CharSequence label = packages.getApplicationLabel(info);
            return label != null && label.length() > 0 ? label.toString() : names[0];
        } catch (PackageManager.NameNotFoundException e) {
            return names[0];
        }
    }

    private static double volts(Context context) {
        Intent sticky = context.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        int millivolts = sticky == null ? 0 : sticky.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0);
        return millivolts > 2500 ? millivolts / 1000.0 : 3.85;
    }

    // MARK: - Running the command

    /** The command's output, or null if it couldn't run or took too long. */
    private static String dump() {
        Process process = null;
        try {
            process = new ProcessBuilder("/system/bin/dumpsys", "batterystats", "--usage")
                    .redirectErrorStream(true).start();
            final Process running = process;
            final StringBuilder out = new StringBuilder();
            Thread reader = new Thread(() -> {
                try (BufferedReader in = new BufferedReader(
                        new InputStreamReader(running.getInputStream(), StandardCharsets.UTF_8))) {
                    String line;
                    while ((line = in.readLine()) != null) out.append(line).append('\n');
                } catch (java.io.IOException ignored) {
                    // Cut short by the timeout below.
                }
            }, "batron-usage-reader");
            reader.start();
            reader.join(TIMEOUT_MS);
            if (reader.isAlive()) {
                Log.w(TAG, "dumpsys took too long");
                return null;
            }
            running.waitFor(2, TimeUnit.SECONDS);
            return out.toString();
        } catch (java.io.IOException | InterruptedException | RuntimeException e) {
            Log.w(TAG, "dumpsys failed: " + e);
            return null;
        } finally {
            if (process != null) process.destroy();
        }
    }

    // MARK: - Remembering

    private static Report save(Context context, Report report) {
        Reporter.prefs(context).edit().putString(KEY_REPORT, toJson(report)).apply();
        return report;
    }

    private static String toJson(Report report) {
        try {
            JSONArray items = new JSONArray();
            for (Item i : report.items) {
                items.put(new JSONObject().put("uid", i.uid).put("name", i.name).put("mah", i.mah)
                        .put("percent", i.percent).put("watts", i.watts).put("system", i.system));
            }
            return new JSONObject().put("status", report.status.name()).put("at", report.atMs)
                    .put("span", report.spanMs).put("items", items)
                    .put("heavy", report.heavy == null ? -1 : report.heavy.uid).toString();
        } catch (org.json.JSONException e) {
            return "{}";
        }
    }

    private static Report fromJson(String raw) {
        try {
            JSONObject json = new JSONObject(raw);
            List<Item> items = new ArrayList<>();
            JSONArray array = json.optJSONArray("items");
            for (int i = 0; array != null && i < array.length(); i++) {
                JSONObject o = array.getJSONObject(i);
                items.add(new Item(o.getInt("uid"), o.getString("name"), o.getDouble("mah"), o.getInt("percent"),
                        o.optDouble("watts", 0), o.optBoolean("system")));
            }
            int heavyUid = json.optInt("heavy", -1);
            Item heavy = null;
            for (Item item : items) if (item.uid == heavyUid) heavy = item;
            return new Report(Status.valueOf(json.getString("status")), json.getLong("at"), items, heavy,
                    json.optLong("span", 0));
        } catch (org.json.JSONException | IllegalArgumentException e) {
            return null;
        }
    }

    private static String stateToJson(UsageTracker.State state) {
        try {
            JSONObject json = new JSONObject().put("heavy", state.heavyUid);
            if (state.older != null) json.put("older", sampleToJson(state.older));
            if (state.newer != null) json.put("newer", sampleToJson(state.newer));
            return json.toString();
        } catch (org.json.JSONException e) {
            return "{}";
        }
    }

    private static JSONObject sampleToJson(UsageTracker.Sample sample) throws org.json.JSONException {
        JSONObject mah = new JSONObject();
        for (Map.Entry<Integer, Double> e : sample.mah.entrySet()) {
            if (e.getValue() >= 0.2) mah.put(String.valueOf(e.getKey()), Math.round(e.getValue() * 100) / 100.0);
        }
        return new JSONObject().put("t", sample.timeMs).put("m", mah);
    }

    private static UsageTracker.State stateFromJson(String raw) {
        UsageTracker.State state = new UsageTracker.State();
        if (raw == null) return state;
        try {
            JSONObject json = new JSONObject(raw);
            state.heavyUid = json.optInt("heavy", -1);
            state.older = sampleFromJson(json.optJSONObject("older"));
            state.newer = sampleFromJson(json.optJSONObject("newer"));
        } catch (org.json.JSONException ignored) {
            // A damaged state just starts the measuring over.
        }
        return state;
    }

    private static UsageTracker.Sample sampleFromJson(JSONObject json) throws org.json.JSONException {
        if (json == null) return null;
        Map<Integer, Double> mah = new HashMap<>();
        JSONObject m = json.getJSONObject("m");
        java.util.Iterator<String> keys = m.keys();
        while (keys.hasNext()) {
            String key = keys.next();
            mah.put(Integer.parseInt(key), m.getDouble(key));
        }
        return new UsageTracker.Sample(json.getLong("t"), mah);
    }
}

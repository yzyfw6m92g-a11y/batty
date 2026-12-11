package io.github.yzyfw6m92g_a11y.batty;

import android.content.Context;
import android.content.SharedPreferences;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;

/**
 * Every battery this device knows about, with the user's names, order and hidden choices
 * applied. The app and the home-screen widgets both read it, so they always agree.
 *
 * Two groups, like the Mac panel: "Batteries:" (this phone, the Mac, the other phones and
 * tablets) and "Bluetooth" (every accessory, whichever device it's connected to).
 *
 * A battery is identified by the name it reports ("WH-1000XM5"), so a rename or a hide
 * follows the headphones whether they're connected to this phone or to the Mac.
 * Choices are per device: the tablet can hide what the phone shows.
 */
final class Lineup {

    static final long STALE_MS = 40 * 60 * 1000L;

    private static final String PREFS = "lineup";
    private static final String KEY_ORDER = "order";
    private static final String KEY_HIDDEN = "hidden";
    private static final String KEY_NAMES = "names";
    private static final String KEY_APP_COLLAPSED = "app_bluetooth_collapsed";
    private static final String KEY_WIDGET_COLLAPSED = "widget_bluetooth_collapsed_";
    /** When a widget's hide mode was last used (0 or missing: off). */
    private static final String KEY_WIDGET_HIDING = "widget_hiding_";
    /** Hide mode ends on its own this long after the last tap, so a widget never stays in it. */
    static final long WIDGET_HIDING_MS = 5 * 60 * 1000L;

    static final class Entry {
        /** Stable identity: the reported name, lower-cased. */
        final String key;
        /** The reported name, shortened ("Sam's Tab S9 Ultra" → "Tab S9 Ultra"). */
        final String original;
        /** What to show: the user's name, or {@link #original}. */
        final String name;
        final String kind;
        final int percent;
        final boolean charging;
        /** No fresh report for a while: shown dimmed. */
        final boolean stale;
        /** When this reading came in (0 = live, read on this device). */
        final long seenAt;
        /** From the Mac (e.g. "Fully charged"), or null. */
        final String detail;
        /** Which device it is or hangs off: "This phone", "On Sam's MacBook", … */
        final String where;
        final boolean self;
        final boolean bluetooth;
        final boolean hidden;
        /** Power going into its battery when the reading was taken, in watts (0: none/unknown). */
        final double watts;

        Entry(String key, String original, String name, String kind, int percent, boolean charging,
              boolean stale, long seenAt, String detail, String where, boolean self, boolean bluetooth,
              boolean hidden, double watts) {
            this.key = key;
            this.original = original;
            this.name = name;
            this.kind = kind;
            this.percent = percent;
            // Android calls a full battery on the charger "charging": at 100% with next to nothing
            // going in, it's full, and says so.
            boolean full = charging && percent >= 100 && watts < FULL_TRICKLE_WATTS;
            this.charging = charging && !full;
            this.stale = stale;
            this.seenAt = seenAt;
            this.detail = full ? "Fully charged" : detail;
            this.where = where;
            this.self = self;
            this.bluetooth = bluetooth;
            this.hidden = hidden;
            this.watts = full ? 0 : watts;
        }

        static final double FULL_TRICKLE_WATTS = 0.5;

        /** "18 W" while charging with a fresh reading, otherwise null. */
        String chargingWatts() {
            return charging && !stale && watts > 0 ? Batteries.wattsText(watts) : null;
        }

        /** "1.2 W" while running on battery with a fresh reading (what it's using), otherwise null. */
        String drainWatts() {
            return !charging && !stale && watts > 0 ? Batteries.wattsText(watts) : null;
        }

        boolean renamed() { return !name.equals(original); }

        boolean low() { return percent <= 20 && !charging; }

        /** Full and still on the charger (charging, or "Fully charged" from the Mac). */
        boolean fullOnCharger() { return percent >= 100 && (charging || "Fully charged".equals(detail)); }

        /** Full and off the charger. */
        boolean fullOnBattery() { return percent >= 100 && !fullOnCharger(); }

        static final int FULL_ON_CHARGER = 0xFF6AD0FF;
        static final int FULL_ON_BATTERY = 0xFF2459C8;
    }

    static final class Lists {
        /** Phones, tablets and the Mac, in the user's order. */
        final List<Entry> batteries = new ArrayList<>();
        /** Bluetooth accessories, in the user's order. */
        final List<Entry> bluetooth = new ArrayList<>();
        /** How many are hidden (left out of the lists unless they were asked for). */
        int hidden;
        /** The Mac has answered at least once. */
        boolean haveMac;

        Entry first() {
            if (!batteries.isEmpty()) return batteries.get(0);
            return bluetooth.isEmpty() ? null : bluetooth.get(0);
        }

        boolean isEmpty() { return batteries.isEmpty() && bluetooth.isEmpty(); }
    }

    // MARK: - The Mac's power picture (which apps are using it)

    static final class MacApp {
        final String name;
        final double watts;
        /** Graphics-chip busy share, percent (0: negligible). */
        final int gpu;

        MacApp(String name, double watts, int gpu) {
            this.name = name;
            this.watts = watts;
            this.gpu = gpu;
        }
    }

    static final class MacHeavy {
        final String name;
        final double watts;
        final int gpu;
        /** Share of the Mac's drain, percent (0: not known). */
        final int share;
        final boolean onBattery;

        MacHeavy(String name, double watts, int gpu, int share, boolean onBattery) {
            this.name = name;
            this.watts = watts;
            this.gpu = gpu;
            this.share = share;
            this.onBattery = onBattery;
        }
    }

    static final class MacPower {
        final String macName;
        final boolean onBattery;
        /** The Mac hasn't answered for a while: its numbers are old. */
        final boolean stale;
        final List<MacApp> apps = new ArrayList<>();
        MacHeavy heavy;

        MacPower(String macName, boolean onBattery, boolean stale) {
            this.macName = macName;
            this.onBattery = onBattery;
            this.stale = stale;
        }
    }

    /** From the Mac's last answer; null when it isn't sending app power (older Mac app, a PC). */
    static MacPower macPower(Context context) {
        SharedPreferences prefs = Reporter.prefs(context);
        String raw = prefs.getString(Reporter.KEY_MAC_STATUS, null);
        if (raw == null) return null;
        try {
            JSONObject status = new JSONObject(raw);
            JSONObject power = status.optJSONObject("power");
            if (power == null) return null;
            long lastSync = prefs.getLong(Reporter.KEY_LAST_SYNC, 0);
            MacPower result = new MacPower(shortName(status.optString("macName", "your computer")),
                    power.optBoolean("onBattery"), System.currentTimeMillis() - lastSync > STALE_MS);
            JSONArray apps = power.optJSONArray("apps");
            for (int i = 0; apps != null && i < apps.length(); i++) {
                JSONObject a = apps.getJSONObject(i);
                result.apps.add(new MacApp(a.optString("name"), a.optDouble("watts", 0), a.optInt("gpu", 0)));
            }
            JSONObject heavy = power.optJSONObject("heavy");
            if (heavy != null) {
                result.heavy = new MacHeavy(heavy.optString("name"), heavy.optDouble("watts", 0),
                        heavy.optInt("gpu", 0), heavy.optInt("share", 0), heavy.optBoolean("onBattery"));
            }
            return result;
        } catch (Exception e) {
            return null;
        }
    }

    private static final String KEY_MAC_APPS_OPEN = "mac_apps_open";
    private static final String KEY_USAGE_APPS_OPEN = "usage_apps_open";

    /** The folded list of this device's own apps (Power by app · This phone). */
    static boolean usageAppsOpen(Context context) {
        return prefs(context).getBoolean(KEY_USAGE_APPS_OPEN, false);
    }

    static void setUsageAppsOpen(Context context, boolean open) {
        prefs(context).edit().putBoolean(KEY_USAGE_APPS_OPEN, open).apply();
    }

    static boolean macAppsOpen(Context context) {
        return prefs(context).getBoolean(KEY_MAC_APPS_OPEN, false);
    }

    static void setMacAppsOpen(Context context, boolean open) {
        prefs(context).edit().putBoolean(KEY_MAC_APPS_OPEN, open).apply();
    }

    private Lineup() {}

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    /** @param withHidden true for the editor: hidden batteries stay in the lists (flagged). */
    static Lists load(Context context, boolean withHidden) {
        List<Entry> all = sorted(context, collect(context));
        Lists lists = new Lists();
        lists.haveMac = Reporter.prefs(context).getString(Reporter.KEY_MAC_STATUS, null) != null;
        for (Entry e : all) {
            if (e.hidden) {
                lists.hidden++;
                if (!withHidden) continue;
            }
            (e.bluetooth ? lists.bluetooth : lists.batteries).add(e);
        }
        return lists;
    }

    // MARK: - Gathering

    /** Raw readings in the default order: this device, its accessories, the Mac, other phones. */
    private static List<Entry> collect(Context context) {
        Map<String, String> names = names(context);
        Set<String> hidden = hidden(context);
        Builder b = new Builder(names, hidden);
        boolean tablet = Batteries.isTablet(context);

        Batteries.Reading self = Batteries.phone(context);
        b.add(self.name, self.kind, self.percent, self.charging, false, 0, null,
                tablet ? "This tablet" : "This phone", true, false, self.watts);
        for (Batteries.Reading r : Batteries.accessories(context)) {
            b.add(r.name, r.kind, r.percent, r.charging, false, 0, null,
                    tablet ? "On this tablet" : "On this phone", false, true);
        }

        SharedPreferences prefs = Reporter.prefs(context);
        String raw = prefs.getString(Reporter.KEY_MAC_STATUS, null);
        if (raw == null) return b.entries;
        long now = System.currentTimeMillis();
        try {
            JSONObject status = new JSONObject(raw);
            long lastSync = prefs.getLong(Reporter.KEY_LAST_SYNC, 0);
            boolean macStale = now - lastSync > STALE_MS;
            String macName = shortName(status.optString("macName", "your computer"));
            JSONArray devices = status.optJSONArray("devices");
            for (int i = 0; devices != null && i < devices.length(); i++) {
                JSONObject d = devices.getJSONObject(i);
                // The computer itself: a Mac ("mac") or a Windows PC ("pc").
                String kind = d.optString("kind");
                boolean isMac = "mac".equals(kind) || "pc".equals(kind);
                String detail = d.isNull("detail") ? null : d.optString("detail", null);
                b.add(d.optString("name"), d.optString("kind"), d.optInt("percent"), d.optBoolean("charging"),
                        macStale, lastSync, detail, isMac ? ("pc".equals(kind) ? "PC" : "Mac") : "On " + macName, false, !isMac,
                        d.optDouble("watts", 0));
            }

            String me = Reporter.deviceId(context);
            JSONArray phones = status.optJSONArray("phones");
            for (int i = 0; phones != null && i < phones.length(); i++) {
                JSONObject phone = phones.getJSONObject(i);
                if (me.equals(phone.optString("deviceId"))) continue;
                long seen = (long) phone.optDouble("updatedAt", 0);
                boolean stale = now - seen > STALE_MS;
                JSONArray list = phone.optJSONArray("devices");
                if (list == null || list.length() == 0) continue;
                // First entry is the phone or tablet itself, the rest are its accessories.
                JSONObject main = list.getJSONObject(0);
                String owner = shortName(main.optString("name"));
                boolean isTablet = "tablet".equals(main.optString("kind"));
                for (int j = 0; j < list.length(); j++) {
                    JSONObject d = list.getJSONObject(j);
                    b.add(d.optString("name"), d.optString("kind"), d.optInt("percent"), d.optBoolean("charging"),
                            stale, seen, null, j == 0 ? (isTablet ? "Tablet" : "Phone") : "On " + owner,
                            false, j > 0, d.optDouble("watts", 0));
                }
            }
        } catch (Exception ignored) {
            // Corrupt cache: show what we have, the next sync replaces it.
        }
        return b.entries;
    }

    private static final class Builder {
        final List<Entry> entries = new ArrayList<>();
        final Set<String> seen = new HashSet<>();
        final Map<String, String> names;
        final Set<String> hidden;

        Builder(Map<String, String> names, Set<String> hidden) {
            this.names = names;
            this.hidden = hidden;
        }

        void add(String reported, String kind, int percent, boolean charging, boolean stale, long seenAt,
                 String detail, String where, boolean self, boolean bluetooth) {
            add(reported, kind, percent, charging, stale, seenAt, detail, where, self, bluetooth, 0);
        }

        void add(String reported, String kind, int percent, boolean charging, boolean stale, long seenAt,
                 String detail, String where, boolean self, boolean bluetooth, double watts) {
            if (reported == null || reported.trim().isEmpty()) return;
            String key = keyOf(reported);
            // Same headphones connected to two devices: keep the first (the most local) reading.
            if (!seen.add(key)) return;
            String original = shortName(reported.trim());
            String custom = names.get(key);
            entries.add(new Entry(key, original, custom != null ? custom : original, kind, percent, charging,
                    stale, seenAt, detail, where, self, bluetooth, hidden.contains(key), watts));
        }
    }

    /** The user's order first; anything new goes after, in the default order. */
    private static List<Entry> sorted(Context context, List<Entry> entries) {
        List<String> order = order(context);
        Map<String, Integer> rank = new HashMap<>();
        for (int i = 0; i < order.size(); i++) rank.put(order.get(i), i);
        List<Entry> result = new ArrayList<>(entries);
        Map<Entry, Integer> position = new HashMap<>();
        for (int i = 0; i < entries.size(); i++) {
            Integer r = rank.get(entries.get(i).key);
            position.put(entries.get(i), r != null ? r : order.size() + i);
        }
        result.sort((a, b) -> Integer.compare(position.get(a), position.get(b)));
        return result;
    }

    static String keyOf(String reportedName) {
        return reportedName.trim().toLowerCase(Locale.ROOT);
    }

    /** "Sam's Tab S9 Ultra" → "Tab S9 Ultra": it's all your stuff. */
    static String shortName(String name) {
        String shorter = name.replaceFirst("^\\S+['’]s\\s+", "");
        return shorter.isEmpty() ? name : shorter;
    }

    // MARK: - Choices

    static void rename(Context context, String key, String name) {
        Map<String, String> names = names(context);
        String trimmed = name == null ? "" : name.trim();
        if (trimmed.isEmpty()) names.remove(key);
        else names.put(key, trimmed);
        JSONObject json = new JSONObject();
        try {
            for (Map.Entry<String, String> e : names.entrySet()) json.put(e.getKey(), e.getValue());
        } catch (Exception ignored) {}
        prefs(context).edit().putString(KEY_NAMES, json.toString()).apply();
    }

    static void setHidden(Context context, String key, boolean hide) {
        Set<String> hidden = hidden(context);
        if (hide) hidden.add(key);
        else hidden.remove(key);
        prefs(context).edit().putString(KEY_HIDDEN, new JSONArray(hidden).toString()).apply();
    }

    /**
     * Saves a new order for the batteries on screen. Ones that aren't around right now
     * (headphones switched off) keep their place next to the battery they followed.
     */
    static void saveOrder(Context context, List<String> keys) {
        List<String> result = new ArrayList<>(keys);
        String previous = null;
        for (String key : order(context)) {
            if (!result.contains(key)) {
                int at = previous == null ? 0 : result.indexOf(previous) + 1;
                result.add(at, key);
            }
            previous = key;
        }
        prefs(context).edit().putString(KEY_ORDER, new JSONArray(result).toString()).apply();
    }

    static boolean appBluetoothCollapsed(Context context) {
        return prefs(context).getBoolean(KEY_APP_COLLAPSED, false);
    }

    static void setAppBluetoothCollapsed(Context context, boolean collapsed) {
        prefs(context).edit().putBoolean(KEY_APP_COLLAPSED, collapsed).apply();
    }

    /** Each widget has its own caret: collapsing one doesn't collapse the others. */
    static boolean widgetBluetoothCollapsed(Context context, int widgetId) {
        return prefs(context).getBoolean(KEY_WIDGET_COLLAPSED + widgetId, false);
    }

    static void toggleWidgetBluetooth(Context context, int widgetId) {
        prefs(context).edit().putBoolean(KEY_WIDGET_COLLAPSED + widgetId,
                !widgetBluetoothCollapsed(context, widgetId)).apply();
    }

    /** The widget is showing every battery with an eye, so a tap hides or shows one. */
    static boolean widgetHiding(Context context, int widgetId) {
        long since = prefs(context).getLong(KEY_WIDGET_HIDING + widgetId, 0);
        return since > 0 && System.currentTimeMillis() - since < WIDGET_HIDING_MS;
    }

    /** On (or still in use: restarts the timeout) or off. */
    static void setWidgetHiding(Context context, int widgetId, boolean on) {
        SharedPreferences.Editor edit = prefs(context).edit();
        if (on) edit.putLong(KEY_WIDGET_HIDING + widgetId, System.currentTimeMillis());
        else edit.remove(KEY_WIDGET_HIDING + widgetId);
        edit.apply();
    }

    static boolean isHidden(Context context, String key) {
        return hidden(context).contains(key);
    }

    static void forgetWidget(Context context, int widgetId) {
        prefs(context).edit().remove(KEY_WIDGET_COLLAPSED + widgetId).remove(KEY_WIDGET_HIDING + widgetId).apply();
    }

    /** Dev only (WidgetRenderReceiver): back to the reported names, default order, nothing hidden. */
    static void resetAll(Context context) {
        prefs(context).edit().remove(KEY_NAMES).remove(KEY_HIDDEN).remove(KEY_ORDER).apply();
    }

    private static Map<String, String> names(Context context) {
        Map<String, String> names = new HashMap<>();
        try {
            JSONObject json = new JSONObject(prefs(context).getString(KEY_NAMES, "{}"));
            for (java.util.Iterator<String> it = json.keys(); it.hasNext(); ) {
                String key = it.next();
                names.put(key, json.getString(key));
            }
        } catch (Exception ignored) {}
        return names;
    }

    private static Set<String> hidden(Context context) {
        return new HashSet<>(stringList(prefs(context).getString(KEY_HIDDEN, "[]")));
    }

    private static List<String> order(Context context) {
        return stringList(prefs(context).getString(KEY_ORDER, "[]"));
    }

    private static List<String> stringList(String json) {
        List<String> list = new ArrayList<>();
        try {
            JSONArray array = new JSONArray(json);
            for (int i = 0; i < array.length(); i++) list.add(array.getString(i));
        } catch (Exception ignored) {}
        return list;
    }
}

package io.github.yzyfw6m92g_a11y.batty;

import android.Manifest;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothManager;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageManager;
import android.os.BatteryManager;
import android.os.Build;
import android.provider.Settings;

import java.lang.reflect.Method;
import java.util.ArrayList;
import java.util.List;

/** Reads this phone's battery and the battery of its connected Bluetooth accessories. */
final class Batteries {

    static final class Reading {
        final String name;
        final String kind;
        final int percent;
        final boolean charging;
        final String detail;
        /**
         * Power through the battery, in watts (0: unknown). Charging: going in. Otherwise the
         * drain, i.e. what the device is using (averaged over the last several minutes).
         */
        final double watts;

        Reading(String name, String kind, int percent, boolean charging, String detail) {
            this(name, kind, percent, charging, detail, 0);
        }

        Reading(String name, String kind, int percent, boolean charging, String detail, double watts) {
            this.name = name;
            this.kind = kind;
            this.percent = percent;
            this.charging = charging;
            this.detail = detail;
            this.watts = watts;
        }
    }

    private Batteries() {}

    static Reading phone(Context context) {
        Intent sticky = context.registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        int percent = -1;
        boolean charging = false;
        double watts = 0;
        if (sticky != null) {
            int level = sticky.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
            int scale = sticky.getIntExtra(BatteryManager.EXTRA_SCALE, 100);
            if (level >= 0 && scale > 0) percent = Math.round(level * 100f / scale);
            int status = sticky.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
            charging = status == BatteryManager.BATTERY_STATUS_CHARGING
                    || status == BatteryManager.BATTERY_STATUS_FULL;
            int millivolts = sticky.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0);
            // Read even when not charging: it teaches batteryWatts which unit this device uses.
            double signed = batteryWatts(context, millivolts);
            if (charging) {
                watts = signed > 0.2 && signed < 250 ? signed : 0;
                resetDrainBaseline(context);
            } else {
                watts = drainWatts(context, millivolts, signed);
            }
        }
        if (percent < 0) {
            BatteryManager manager = context.getSystemService(BatteryManager.class);
            if (manager != null) percent = manager.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY);
        }
        return new Reading(deviceName(context), isTablet(context) ? "tablet" : "phone",
                Math.max(percent, 0), charging, null, watts);
    }

    private static final String KEY_MICROAMPS = "current_in_microamps";

    /**
     * Current into the battery × its voltage. Android says CURRENT_NOW is in microamps, but some
     * makers (Samsung) report milliamps. A device that has ever reported more than 20,000 is a
     * microamp device (20 A in milliamps is impossible), and that's remembered. Until then a small
     * number is read as milliamps. Positive means charging on both; anything else counts as none.
     */
    static double chargingWatts(Context context, int millivolts) {
        double watts = batteryWatts(context, millivolts);
        return watts > 0.2 && watts < 250 ? watts : 0;
    }

    /** Signed: positive going into the battery, negative coming out. 0 when unknown. */
    static double batteryWatts(Context context, int millivolts) {
        BatteryManager manager = context.getSystemService(BatteryManager.class);
        if (manager == null || millivolts <= 0) return 0;
        int raw = manager.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW);
        if (raw == Integer.MIN_VALUE || raw == 0) return 0;
        android.content.SharedPreferences prefs = Reporter.prefs(context);
        boolean micro = prefs.getBoolean(KEY_MICROAMPS, false);
        if (!micro && Math.abs(raw) > 20_000) {
            micro = true;
            prefs.edit().putBoolean(KEY_MICROAMPS, true).apply();
        }
        double amps = micro ? raw / 1_000_000.0 : raw / 1_000.0;
        return amps * millivolts / 1000.0;
    }

    // Drain: how much charge the battery lost over the last several minutes, from two remembered
    // readings of its charge counter. One reading of the current is skewed: the phone is awake
    // (screen on, or syncing) at exactly the moment it's looked at.
    private static final String KEY_BASE_A_T = "drain_a_t", KEY_BASE_A_C = "drain_a_c";
    private static final String KEY_BASE_B_T = "drain_b_t", KEY_BASE_B_C = "drain_b_c";
    private static final long DRAIN_MIN_AGE = 5 * 60_000L;   // shorter spans are too coarse
    private static final long DRAIN_ROLL = 10 * 60_000L;     // newer baseline replaces the older one
    private static final long DRAIN_MAX_AGE = 60 * 60_000L;

    static double drainWatts(Context context, int millivolts, double instantSigned) {
        double instant = -instantSigned > 0.05 && -instantSigned < 100 ? -instantSigned : 0;
        BatteryManager manager = context.getSystemService(BatteryManager.class);
        if (manager == null || millivolts <= 0) return instant;
        long counter = manager.getLongProperty(BatteryManager.BATTERY_PROPERTY_CHARGE_COUNTER);   // µAh
        if (counter <= 0 || counter == Long.MIN_VALUE) return instant;

        long now = System.currentTimeMillis();
        android.content.SharedPreferences prefs = Reporter.prefs(context);
        long aT = prefs.getLong(KEY_BASE_A_T, 0), aC = prefs.getLong(KEY_BASE_A_C, 0);
        long bT = prefs.getLong(KEY_BASE_B_T, 0), bC = prefs.getLong(KEY_BASE_B_C, 0);

        // The oldest baseline that's old enough (and not too old) gives the average.
        long t0 = 0, c0 = 0;
        if (aT > 0 && now - aT >= DRAIN_MIN_AGE && now - aT <= DRAIN_MAX_AGE) { t0 = aT; c0 = aC; }
        else if (bT > 0 && now - bT >= DRAIN_MIN_AGE && now - bT <= DRAIN_MAX_AGE) { t0 = bT; c0 = bC; }

        // Keep two baselines rolling, so there's always one 5–20 minutes old.
        if (bT == 0 || now - bT > DRAIN_MAX_AGE || counter > bC + 2_000) {   // first run, stale, or it charged
            prefs.edit().putLong(KEY_BASE_A_T, 0).putLong(KEY_BASE_A_C, 0)
                    .putLong(KEY_BASE_B_T, now).putLong(KEY_BASE_B_C, counter).apply();
        } else if (now - bT >= DRAIN_ROLL) {
            prefs.edit().putLong(KEY_BASE_A_T, bT).putLong(KEY_BASE_A_C, bC)
                    .putLong(KEY_BASE_B_T, now).putLong(KEY_BASE_B_C, counter).apply();
        }

        if (t0 > 0 && c0 > counter) {
            double hours = (now - t0) / 3_600_000.0;
            double watts = (c0 - counter) / 1_000_000.0 * (millivolts / 1000.0) / hours;
            if (watts > 0.02 && watts < 100) return watts;
        }
        return instant;
    }

    private static void resetDrainBaseline(Context context) {
        Reporter.prefs(context).edit().remove(KEY_BASE_A_T).remove(KEY_BASE_A_C)
                .remove(KEY_BASE_B_T).remove(KEY_BASE_B_C).apply();
    }

    /** "18 W", "4.5 W". */
    static String wattsText(double watts) {
        return watts >= 10 ? Math.round(watts) + " W" : String.format(java.util.Locale.US, "%.1f W", watts);
    }

    /**
     * Phone vs tablet by hardware, not screen size: a foldable opened up is still a phone.
     * Tablets don't have a cellular radio.
     */
    static boolean isTablet(Context context) {
        return !context.getPackageManager().hasSystemFeature(PackageManager.FEATURE_TELEPHONY);
    }

    /** Paired Bluetooth devices that currently report a battery level (i.e. connected ones). */
    @SuppressWarnings("MissingPermission")
    static List<Reading> accessories(Context context) {
        List<Reading> result = new ArrayList<>();
        if (context.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
            return result;
        }
        BluetoothManager manager = context.getSystemService(BluetoothManager.class);
        BluetoothAdapter adapter = manager == null ? null : manager.getAdapter();
        if (adapter == null || !adapter.isEnabled()) return result;

        try {
            for (BluetoothDevice device : adapter.getBondedDevices()) {
                int level = batteryLevelOf(device);
                if (level < 0 || level > 100) continue;
                String name = device.getName() != null ? device.getName() : device.getAddress();
                result.add(new Reading(name, guessKind(name), level, false, null));
            }
        } catch (SecurityException ignored) {
            // Permission revoked while running.
        }
        result.sort((a, b) -> a.name.compareToIgnoreCase(b.name));
        return result;
    }

    /**
     * BluetoothDevice.getBatteryLevel() isn't in the public SDK, but Android fills it in
     * for connected devices that report battery (HFP / BLE battery service). Read it reflectively.
     */
    private static int batteryLevelOf(BluetoothDevice device) {
        try {
            Method method = BluetoothDevice.class.getMethod("getBatteryLevel");
            Object value = method.invoke(device);
            return value instanceof Integer ? (Integer) value : -1;
        } catch (ReflectiveOperationException | RuntimeException e) {
            android.util.Log.w("BatteryBar", "getBatteryLevel blocked: " + e);
            return -1;
        }
    }

    static String deviceName(Context context) {
        String name = Settings.Global.getString(context.getContentResolver(), Settings.Global.DEVICE_NAME);
        if (name == null || name.trim().isEmpty()) name = Build.MODEL;
        return name;
    }

    static String guessKind(String name) {
        String n = name.toLowerCase();
        if (n.contains("buds") || n.contains("airpods") || n.contains("earbud")) return "earbuds";
        if (n.contains("headphone") || n.contains("headset") || n.contains("wh-") || n.contains("xm5")
                || n.contains("xm4") || n.contains("bose") || n.contains("beats")) return "headphones";
        if (n.contains("watch")) return "watch";
        if (n.contains("mouse") || n.contains("mx ")) return "mouse";
        if (n.contains("keyboard")) return "keyboard";
        if (n.contains("macbook") || n.contains("laptop")) return "mac";
        return "other";
    }

    static int iconFor(String kind) {
        switch (kind == null ? "" : kind) {
            case "phone": return R.drawable.ic_phone;
            case "tablet": return R.drawable.ic_tablet;
            case "mac":
            case "pc": return R.drawable.ic_laptop;
            case "headphones":
            case "earbuds": return R.drawable.ic_headphones;
            case "mouse":
            case "trackpad": return R.drawable.ic_mouse;
            case "watch": return R.drawable.ic_watch;
            default: return R.drawable.ic_bluetooth;
        }
    }
}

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
        /** Power going into the battery right now, in watts (0: not charging, or unknown). */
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
            // Read even while discharging: it teaches chargingWatts which unit this device uses.
            double w = chargingWatts(context, sticky.getIntExtra(BatteryManager.EXTRA_VOLTAGE, 0));
            if (charging) watts = w;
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
        if (raw <= 0) return 0;
        double amps = micro ? raw / 1_000_000.0 : raw / 1_000.0;
        double watts = amps * millivolts / 1000.0;
        return watts > 0.2 && watts < 250 ? watts : 0;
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

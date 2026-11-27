package io.github.yzyfw6m92g_a11y.batty;

import android.Manifest;
import android.content.ContentResolver;
import android.content.Context;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;
import android.net.Network;
import android.provider.Settings;

import java.net.HttpURLConnection;
import java.net.URL;

/**
 * Keeps Wireless debugging on while this device is on the same Wi‑Fi as the Mac, so the Mac can
 * install new builds (adb) without anyone opening Developer options. Android switches it off
 * whenever the Wi‑Fi network changes; this switches it back on after the next sync that reached
 * the Mac over Wi‑Fi. It's never switched on anywhere else, and never switched off here.
 *
 * Does nothing until adb grants the permission, once per device:
 *   adb shell pm grant io.github.yzyfw6m92g_a11y.batty android.permission.WRITE_SECURE_SETTINGS
 * On a Wi‑Fi access point Android doesn't trust yet, it asks "Allow wireless debugging on this
 * network?": tick "Always allow on this network" and it's silent there from then on. Only
 * computers already paired with this device (Developer options → Wireless debugging) can connect.
 */
final class WirelessDebugging {

    /** Settings.Global.ADB_WIFI_ENABLED (hidden in the SDK). */
    private static final String SETTING = "adb_wifi_enabled";
    /** The Wi‑Fi connection it was last switched on for: once per connection, so a "Cancel" sticks. */
    private static final String KEY_NETWORK = "adb_wifi_network";

    private WirelessDebugging() {}

    static boolean allowed(Context context) {
        return context.checkSelfPermission(Manifest.permission.WRITE_SECURE_SETTINGS) == PackageManager.PERMISSION_GRANTED;
    }

    /** After a sync that reached the Mac over Wi‑Fi. */
    static void keepOn(Context context) {
        long handle = wanted(context);
        if (handle != -1) switchOn(context, handle);
    }

    /**
     * After a sync that went another way (Tailscale can win the race while on the home Wi‑Fi):
     * only switched on if the Mac answers at its home Wi‑Fi address. The check is skipped
     * entirely while Wireless debugging is already on, so it costs nothing most of the time.
     */
    static void keepOnIfMacOnWifi(Context context, String lanBase) {
        long handle = wanted(context);
        if (handle == -1) return;
        HttpURLConnection connection = null;
        try {
            connection = (HttpURLConnection) new URL(lanBase + "/status").openConnection();
            connection.setConnectTimeout(1500);
            connection.setReadTimeout(1500);
            if (connection.getResponseCode() == 200) switchOn(context, handle);
        } catch (Exception ignored) {
            // Not on the Mac's Wi‑Fi.
        } finally {
            if (connection != null) connection.disconnect();
        }
    }

    /** The Wi‑Fi connection to switch it on for, or -1 when there's nothing to do. */
    private static long wanted(Context context) {
        if (!allowed(context)) return -1;
        ContentResolver resolver = context.getContentResolver();
        // Developer options off: the user turned all of this off on purpose.
        if (Settings.Global.getInt(resolver, Settings.Global.DEVELOPMENT_SETTINGS_ENABLED, 0) != 1) return -1;
        if (Settings.Global.getInt(resolver, SETTING, 0) == 1) return -1;
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        Network network = connectivity != null ? connectivity.getActiveNetwork() : null;
        long handle = network != null ? network.getNetworkHandle() : 0;
        if (handle != 0 && Reporter.prefs(context).getLong(KEY_NETWORK, 0) == handle) return -1;
        return handle;
    }

    private static void switchOn(Context context, long handle) {
        Reporter.prefs(context).edit().putLong(KEY_NETWORK, handle).apply();
        try {
            Settings.Global.putInt(context.getContentResolver(), SETTING, 1);
        } catch (SecurityException ignored) {
            // Permission taken back: nothing to do.
        }
    }
}

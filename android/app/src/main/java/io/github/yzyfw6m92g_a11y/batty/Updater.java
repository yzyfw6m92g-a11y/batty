package io.github.yzyfw6m92g_a11y.batty;

import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageInstaller;
import android.content.pm.PackageManager;
import android.net.ConnectivityManager;

import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.security.MessageDigest;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Installs newer Batron builds that the Mac offers, so an update never needs a cable or
 * Wireless debugging. Every sync reply can carry "android" (versionCode, versionName, sha256,
 * size); when that's newer than this app, the APK is downloaded from the Mac's /apk over the
 * route the sync just used, checked against the size and SHA-256, and installed.
 *
 * Android only accepts it when it's signed with the same key as this app. It installs without
 * asking once Batron is allowed to install apps (Settings → Apps → Special app access → Install
 * unknown apps); until then Android asks, and the app shows an "Install" line for that.
 *
 * Only on unmetered networks (home Wi‑Fi), and a version that failed is retried at most every
 * 6 hours.
 */
final class Updater {

    static final String ACTION_RESULT = "io.github.yzyfw6m92g_a11y.batty.UPDATE_RESULT";
    static final String EXTRA_VERSION = "version";

    private static final String KEY_TRIED_VERSION = "update_tried_version";
    private static final String KEY_TRIED_AT = "update_tried_at";
    /** A downloaded, checked APK waiting for the user's OK (versionCode, or 0). */
    private static final String KEY_WAITING_VERSION = "update_waiting_version";
    private static final String KEY_WAITING_NAME = "update_waiting_name";
    private static final String KEY_WAITING_SHA = "update_waiting_sha";
    static final String KEY_ERROR = "update_error";

    private static final long RETRY_MS = 6 * 60 * 60 * 1000L;
    private static final long MAX_BYTES = 60L * 1024 * 1024;
    private static final String FILE = "update.apk";

    private static final AtomicBoolean busy = new AtomicBoolean();
    /** True while the app's screen is showing: Android's question can be put up right away. */
    static volatile boolean inForeground;

    private Updater() {}

    /** After a sync. {@code base} and {@code token} are the route the sync just used. Non-blocking. */
    static void offer(Context context, JSONObject status, String base, String token) {
        JSONObject android = status.optJSONObject("android");
        if (android == null) return;
        long version = android.optLong("versionCode", 0);
        String name = android.optString("versionName", "");
        String sha = android.optString("sha256", "");
        long size = android.optLong("size", 0);
        if (version <= installedVersion(context) || sha.length() != 64 || size <= 0 || size > MAX_BYTES) return;

        SharedPreferences prefs = Reporter.prefs(context);
        long now = System.currentTimeMillis();
        if (prefs.getLong(KEY_TRIED_VERSION, 0) == version && now - prefs.getLong(KEY_TRIED_AT, 0) < RETRY_MS) return;
        ConnectivityManager connectivity = context.getSystemService(ConnectivityManager.class);
        if (connectivity == null || connectivity.isActiveNetworkMetered()) return;
        if (!busy.compareAndSet(false, true)) return;
        prefs.edit().putLong(KEY_TRIED_VERSION, version).putLong(KEY_TRIED_AT, now).apply();

        Context app = context.getApplicationContext();
        new Thread(() -> {
            try {
                File apk = download(app, base, token, sha, size);
                prefs.edit().putString(KEY_WAITING_SHA, sha).putString(KEY_WAITING_NAME, name).apply();
                install(app, apk, version);
            } catch (Exception e) {
                prefs.edit().putString(KEY_ERROR, "Update " + name + " failed: " + e.getMessage()).apply();
            } finally {
                busy.set(false);
            }
        }, "batron-update").start();
    }

    /** The version name of a downloaded update that needs the user's OK, or null. */
    static String waiting(Context context) {
        SharedPreferences prefs = Reporter.prefs(context);
        long version = prefs.getLong(KEY_WAITING_VERSION, 0);
        if (version == 0) return null;
        if (version <= installedVersion(context) || !new File(context.getCacheDir(), FILE).exists()) {
            clearWaiting(context);
            return null;
        }
        return prefs.getString(KEY_WAITING_NAME, "");
    }

    /** "Install" tapped in the app: try again now, while Android can show its question. */
    static void installWaiting(Context context) {
        SharedPreferences prefs = Reporter.prefs(context);
        long version = prefs.getLong(KEY_WAITING_VERSION, 0);
        String sha = prefs.getString(KEY_WAITING_SHA, "");
        if (version == 0 || !busy.compareAndSet(false, true)) return;
        Context app = context.getApplicationContext();
        new Thread(() -> {
            try {
                File apk = new File(app.getCacheDir(), FILE);
                if (!sha.equals(sha256(apk))) throw new Exception("the download is damaged");
                install(app, apk, version);
            } catch (Exception e) {
                prefs.edit().putString(KEY_ERROR, "Update failed: " + e.getMessage()).apply();
                clearWaiting(app);
            } finally {
                busy.set(false);
            }
        }, "batron-update").start();
    }

    // MARK: - Results (from UpdateReceiver)

    static void needsTap(Context context, long version) {
        Reporter.prefs(context).edit().putLong(KEY_WAITING_VERSION, version).remove(KEY_ERROR).apply();
    }

    static void failed(Context context, String message) {
        Reporter.prefs(context).edit().putString(KEY_ERROR, "Update failed: " + message).apply();
        clearWaiting(context);
    }

    private static void clearWaiting(Context context) {
        Reporter.prefs(context).edit().remove(KEY_WAITING_VERSION).remove(KEY_WAITING_NAME)
                .remove(KEY_WAITING_SHA).apply();
    }

    // MARK: - Pieces

    static long installedVersion(Context context) {
        try {
            return context.getPackageManager().getPackageInfo(context.getPackageName(), 0).getLongVersionCode();
        } catch (PackageManager.NameNotFoundException e) {
            return Long.MAX_VALUE;   // can't tell: never "update"
        }
    }

    private static File download(Context context, String base, String token, String sha, long size) throws Exception {
        File file = new File(context.getCacheDir(), FILE);
        HttpURLConnection connection = (HttpURLConnection) new URL(base + "/apk").openConnection();
        try {
            connection.setConnectTimeout(8000);
            connection.setReadTimeout(30000);
            if (token != null) connection.setRequestProperty("Authorization", "Bearer " + token);
            if (connection.getResponseCode() != 200) throw new Exception("the computer answered " + connection.getResponseCode());
            MessageDigest digest = MessageDigest.getInstance("SHA-256");
            long total = 0;
            try (InputStream in = connection.getInputStream(); OutputStream out = new FileOutputStream(file)) {
                byte[] buffer = new byte[64 * 1024];
                for (int n; (n = in.read(buffer)) > 0; ) {
                    total += n;
                    if (total > size) throw new Exception("the download is too big");
                    digest.update(buffer, 0, n);
                    out.write(buffer, 0, n);
                }
            }
            if (total != size || !sha.equals(hex(digest.digest()))) {
                file.delete();
                throw new Exception("the download is damaged");
            }
            return file;
        } finally {
            connection.disconnect();
        }
    }

    /** Hands the APK to Android. The outcome arrives in {@link UpdateReceiver}. */
    private static void install(Context context, File apk, long version) throws Exception {
        PackageInstaller installer = context.getPackageManager().getPackageInstaller();
        PackageInstaller.SessionParams params =
                new PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL);
        params.setAppPackageName(context.getPackageName());
        params.setSize(apk.length());
        params.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED);
        // Leftovers from an attempt that was turned down or interrupted.
        for (PackageInstaller.SessionInfo old : installer.getMySessions()) {
            try {
                installer.abandonSession(old.getSessionId());
            } catch (Exception ignored) {
                // Already finishing: leave it.
            }
        }
        int id = installer.createSession(params);
        try (PackageInstaller.Session session = installer.openSession(id)) {
            try (InputStream in = new FileInputStream(apk);
                 OutputStream out = session.openWrite("base.apk", 0, apk.length())) {
                byte[] buffer = new byte[64 * 1024];
                for (int n; (n = in.read(buffer)) > 0; ) out.write(buffer, 0, n);
                session.fsync(out);
            }
            Intent result = new Intent(context, UpdateReceiver.class)
                    .setAction(ACTION_RESULT)
                    .putExtra(EXTRA_VERSION, version);
            // Mutable: the installer adds the outcome to it.
            PendingIntent pending = PendingIntent.getBroadcast(context, 0, result,
                    PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
            session.commit(pending.getIntentSender());
        }
    }

    private static String sha256(File file) throws Exception {
        MessageDigest digest = MessageDigest.getInstance("SHA-256");
        try (InputStream in = new FileInputStream(file)) {
            byte[] buffer = new byte[64 * 1024];
            for (int n; (n = in.read(buffer)) > 0; ) digest.update(buffer, 0, n);
        }
        return hex(digest.digest());
    }

    private static String hex(byte[] bytes) {
        StringBuilder text = new StringBuilder(bytes.length * 2);
        for (byte b : bytes) text.append(String.format("%02x", b));
        return text.toString();
    }
}

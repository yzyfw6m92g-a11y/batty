package io.github.yzyfw6m92g_a11y.batty;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.bluetooth.BluetoothDevice;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.ServiceInfo;
import android.os.BatteryManager;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Keeps the Mac current in real time:
 * - Holds one idle "GET /wait" to the Mac. When you hit refresh (or open the panel) on the
 *   Mac, it answers and this phone reports within about a second.
 * - Reports immediately when something changes here: battery level, plugged in / unplugged,
 *   earbuds connecting or reporting a new level.
 * Runs as a quiet foreground service so Android keeps it alive in the background.
 */
public class LiveSyncService extends Service {
    private static final String CHANNEL = "live-sync";
    private static final String BT_BATTERY_CHANGED = "android.bluetooth.device.action.BATTERY_LEVEL_CHANGED";

    private final ExecutorService sender = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private volatile boolean running;
    private volatile boolean resting;
    private static volatile LiveSyncService instance;
    private Thread waiter;
    private long lastChangeReport;
    private android.net.ConnectivityManager.NetworkCallback networkCallback;
    /** Change-driven reports are at least this far apart (Bluetooth chatter, fast charging). */
    private static final long MIN_GAP_MS = 2 * 60 * 1000L;
    /** Asked of the Mac: how long it holds the idle line before we reconnect. */
    private static final int HOLD_SECONDS = 600;

    /** A report just got through: if the live line was resting after failures, try it again now. */
    static void routeWorks() {
        LiveSyncService service = instance;
        if (service != null && service.resting && service.waiter != null
                && Thread.currentThread() != service.waiter) service.waiter.interrupt();
    }
    private int lastLevel = -1;
    private boolean lastCharging;

    static void start(Context context) {
        try {
            context.startForegroundService(new Intent(context, LiveSyncService.class));
        } catch (RuntimeException ignored) {
            // Background-start limits: the next alarm or app launch starts it.
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        NotificationManager nm = getSystemService(NotificationManager.class);
        NotificationChannel channel = new NotificationChannel(CHANNEL, "Live sync", NotificationManager.IMPORTANCE_MIN);
        channel.setShowBadge(false);
        nm.createNotificationChannel(channel);
        PendingIntent open = PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class),
                PendingIntent.FLAG_IMMUTABLE);
        Notification notification = new Notification.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.ic_launcher_foreground)
                .setContentTitle("Batron")
                .setContentText("Keeping your computer up to date")
                .setContentIntent(open)
                .setOngoing(true)
                .build();
        startForeground(1, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);

        IntentFilter filter = new IntentFilter();
        filter.addAction(Intent.ACTION_BATTERY_CHANGED);
        filter.addAction(Intent.ACTION_POWER_CONNECTED);
        filter.addAction(Intent.ACTION_POWER_DISCONNECTED);
        filter.addAction(BluetoothDevice.ACTION_ACL_CONNECTED);
        filter.addAction(BluetoothDevice.ACTION_ACL_DISCONNECTED);
        filter.addAction(BT_BATTERY_CHANGED);
        registerReceiver(changes, filter, Context.RECEIVER_NOT_EXPORTED);   // system broadcasts only

        // Joined a network (got home, Wi‑Fi back): report once, which also revives the live line.
        networkCallback = new android.net.ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(android.net.Network network) { sendSoon(3000); }
        };
        try {
            getSystemService(android.net.ConnectivityManager.class).registerDefaultNetworkCallback(networkCallback);
        } catch (RuntimeException ignored) {}

        instance = this;
        running = true;
        waiter = new Thread(this::waitForMac, "batterybar-wait");
        waiter.start();
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return START_STICKY;
    }

    @Override
    public void onDestroy() {
        running = false;
        instance = null;
        if (waiter != null) waiter.interrupt();
        try {
            if (networkCallback != null) getSystemService(android.net.ConnectivityManager.class).unregisterNetworkCallback(networkCallback);
        } catch (RuntimeException ignored) {}
        try { unregisterReceiver(changes); } catch (RuntimeException ignored) {}
        main.removeCallbacksAndMessages(null);
        sender.shutdownNow();
        super.onDestroy();
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }

    private final BroadcastReceiver changes = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            String action = intent.getAction();
            if (Intent.ACTION_BATTERY_CHANGED.equals(action)) {
                int level = intent.getIntExtra(BatteryManager.EXTRA_LEVEL, -1);
                int status = intent.getIntExtra(BatteryManager.EXTRA_STATUS, -1);
                boolean charging = status == BatteryManager.BATTERY_STATUS_CHARGING
                        || status == BatteryManager.BATTERY_STATUS_FULL;
                boolean first = lastLevel < 0;
                if (level == lastLevel && charging == lastCharging) return;
                BatteryWidget.updateAll(context);   // this device's row is always current
                // On mobile data each report wakes the cellular radio (the phone's biggest
                // battery cost), so only report every 5% there; every 1% on Wi‑Fi.
                if (!first && charging == lastCharging && !onWifi() && Math.abs(level - lastLevel) < 5) return;
                lastLevel = level;
                lastCharging = charging;
                if (!first) sendSoon(500);
            } else if (BluetoothDevice.ACTION_ACL_CONNECTED.equals(action)) {
                sendSoon(5000);   // give headphones a moment to report their level
            } else {
                sendSoon(500);
            }
        }
    };

    private final Runnable sendTask = () -> {
        lastChangeReport = android.os.SystemClock.elapsedRealtime();
        sender.execute(() -> Reporter.send(getApplicationContext()));
    };

    /**
     * Coalesces bursts of events into one report, and keeps reports at least MIN_GAP_MS apart:
     * Bluetooth devices connect and disconnect all day, and each report wakes the radio.
     */
    private void sendSoon(long delayMs) {
        long sinceLast = android.os.SystemClock.elapsedRealtime() - lastChangeReport;
        if (lastChangeReport > 0 && sinceLast < MIN_GAP_MS) delayMs = Math.max(delayMs, MIN_GAP_MS - sinceLast);
        main.removeCallbacks(sendTask);
        main.postDelayed(sendTask, delayMs);
    }

    private void waitForMac() {
        long backoff = 5_000;
        while (running) {
            // Only hold the line to the Mac on Wi‑Fi: on mobile data the reconnects every few
            // minutes would keep waking the cellular radio. Change-driven reports still go out.
            // Nothing to wait on: rest. A successful report (routeWorks) ends the rest early.
            String[] endpoint = onWifi() ? Reporter.liveEndpoint(getApplicationContext()) : null;
            if (endpoint == null) {
                sleepQuietly(10 * 60_000);
                continue;
            }
            HttpURLConnection connection = null;
            try {
                connection = (HttpURLConnection) new URL(endpoint[0] + "/wait?hold=" + HOLD_SECONDS).openConnection();
                connection.setConnectTimeout(5_000);
                connection.setReadTimeout((HOLD_SECONDS + 30) * 1000);   // the Mac answers within HOLD_SECONDS
                int code = connection.getResponseCode();
                String body = readAll(connection.getInputStream());
                backoff = 5_000;
                if (code == 200 && body.contains("\"report\":true")) {
                    Reporter.send(getApplicationContext());
                }
            } catch (Exception e) {
                if (!running) break;
                // Can't reach the Mac (asleep, or we're away): back off up to 15 min and do
                // nothing else. The regular reports re-find it, and a success ends this rest.
                // (This used to run a full search every 2 minutes, all day, when away.)
                boolean woken = sleepQuietly(backoff);
                backoff = woken ? 5_000 : Math.min(backoff * 2, 15 * 60_000);
            } finally {
                if (connection != null) connection.disconnect();
            }
        }
    }

    private boolean onWifi() {
        android.net.ConnectivityManager cm = getSystemService(android.net.ConnectivityManager.class);
        android.net.NetworkCapabilities caps = cm == null ? null : cm.getNetworkCapabilities(cm.getActiveNetwork());
        return caps != null && (caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI)
                || caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET));
    }

    /** Returns true when the rest was cut short by routeWorks(). */
    private boolean sleepQuietly(long ms) {
        resting = true;
        try {
            Thread.sleep(ms);
            return false;
        } catch (InterruptedException e) {
            return true;
        } finally {
            resting = false;
        }
    }

    private static String readAll(InputStream in) throws Exception {
        try (InputStream input = in) {
            byte[] data = input.readAllBytes();
            return new String(data, StandardCharsets.UTF_8);
        }
    }
}

package io.github.yzyfw6m92g_a11y.batty;

import android.app.AlarmManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.os.SystemClock;

import androidx.work.Constraints;
import androidx.work.ExistingPeriodicWorkPolicy;
import androidx.work.NetworkType;
import androidx.work.PeriodicWorkRequest;
import androidx.work.WorkManager;

import java.util.concurrent.TimeUnit;

/**
 * Two layers so reports keep coming while the phone sleeps:
 * 1. An idle-allowed alarm every 15 min (fires even in Doze; with the battery-optimization
 *    exemption the app also gets network then).
 * 2. A 15-min periodic WorkManager job as a backup (survives reboots and app updates).
 */
final class Scheduler {
    /**
     * Android treats idle-allowed alarms as inexact: it may fire anywhere up to 75% later
     * than asked. Aiming at 10 min lands reports 10–17.5 min apart (~15 on average).
     */
    static final long INTERVAL_MS = 10 * 60 * 1000L;

    /**
     * The one time the widget and reports are allowed to lag: this device is nearly out of
     * battery (at or under this level, not charging). Then the alarm is spread out to save power.
     * 20 min lands reports 20–35 min apart, still inside {@link Lineup#STALE_MS} (40 min), so
     * rows don't flicker to "not heard from" between reports.
     */
    static final int LOW_BATTERY_PERCENT = 10;
    static final long LOW_BATTERY_INTERVAL_MS = 20 * 60 * 1000L;

    private Scheduler() {}

    static boolean isSuperLimited(int percent, boolean charging) {
        return !charging && percent >= 0 && percent <= LOW_BATTERY_PERCENT;
    }

    static long intervalMs(int percent, boolean charging) {
        return isSuperLimited(percent, charging) ? LOW_BATTERY_INTERVAL_MS : INTERVAL_MS;
    }

    /** This device's level (-1 if unknown) and whether it is charging, from the sticky broadcast. */
    private static long currentIntervalMs(Context context) {
        try {
            android.content.Intent sticky = context.registerReceiver(null,
                    new android.content.IntentFilter(Intent.ACTION_BATTERY_CHANGED));
            if (sticky == null) return INTERVAL_MS;
            int level = sticky.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1);
            int scale = sticky.getIntExtra(android.os.BatteryManager.EXTRA_SCALE, 100);
            int status = sticky.getIntExtra(android.os.BatteryManager.EXTRA_STATUS, -1);
            boolean charging = status == android.os.BatteryManager.BATTERY_STATUS_CHARGING
                    || status == android.os.BatteryManager.BATTERY_STATUS_FULL;
            int percent = level < 0 || scale <= 0 ? -1 : Math.round(level * 100f / scale);
            return intervalMs(percent, charging);
        } catch (RuntimeException e) {
            return INTERVAL_MS;
        }
    }

    static void ensureScheduled(Context context) {
        PeriodicWorkRequest request = new PeriodicWorkRequest.Builder(ReportWorker.class, 15, TimeUnit.MINUTES)
                .setConstraints(new Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build())
                .build();
        WorkManager.getInstance(context)
                .enqueueUniquePeriodicWork("battery-report", ExistingPeriodicWorkPolicy.KEEP, request);
        scheduleAlarm(context);
    }

    static void scheduleAlarm(Context context) {
        AlarmManager alarms = context.getSystemService(AlarmManager.class);
        if (alarms == null) return;
        PendingIntent pending = PendingIntent.getBroadcast(
                context, 0, new Intent(context, AlarmReceiver.class),
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        alarms.setAndAllowWhileIdle(
                AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + currentIntervalMs(context),
                pending);
    }
}

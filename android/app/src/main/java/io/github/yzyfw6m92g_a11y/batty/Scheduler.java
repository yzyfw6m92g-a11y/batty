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

    private Scheduler() {}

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
                SystemClock.elapsedRealtime() + INTERVAL_MS,
                pending);
    }
}

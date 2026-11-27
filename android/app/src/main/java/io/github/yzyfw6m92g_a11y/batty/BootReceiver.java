package io.github.yzyfw6m92g_a11y.batty;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Alarms don't survive a reboot or app update, so re-arm them. */
public class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        Scheduler.ensureScheduled(context.getApplicationContext());
        LiveSyncService.start(context.getApplicationContext());
    }
}

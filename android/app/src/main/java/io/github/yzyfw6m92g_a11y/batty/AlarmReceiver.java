package io.github.yzyfw6m92g_a11y.batty;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/** Fires every ~15 minutes (also during Doze), sends a report, and re-arms itself. */
public class AlarmReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context context, Intent intent) {
        Context app = context.getApplicationContext();
        Scheduler.scheduleAlarm(app);
        LiveSyncService.start(app);   // revive the live connection if Android stopped it
        BatteryWidget.updateAll(app); // redraw now: time passing alone can make rows stale
        PendingResult pending = goAsync();
        new Thread(() -> {
            try {
                Reporter.send(app);
            } finally {
                pending.finish();
            }
        }).start();
    }
}

package io.github.yzyfw6m92g_a11y.batty;

import android.content.Context;

import androidx.annotation.NonNull;
import androidx.work.Worker;
import androidx.work.WorkerParameters;

/** Backup 15-minute report job (WorkManager runs it in Doze maintenance windows). */
public class ReportWorker extends Worker {
    public ReportWorker(@NonNull Context context, @NonNull WorkerParameters params) {
        super(context, params);
    }

    @NonNull
    @Override
    public Result doWork() {
        // Never "retry": that reruns every 30 s–5 h with backoff whenever the Mac is asleep.
        // The next 15‑minute run is the retry.
        Reporter.send(getApplicationContext());
        return Result.success();
    }
}

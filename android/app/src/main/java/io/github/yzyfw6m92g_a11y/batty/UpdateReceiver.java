package io.github.yzyfw6m92g_a11y.batty;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInstaller;

/**
 * The outcome of an {@link Updater} install. Success needs nothing here: Android replaces the
 * app and BootReceiver (MY_PACKAGE_REPLACED) starts syncing again. When Android wants the user's
 * OK first, its question is put up straight away if Batron is on screen, otherwise the app shows
 * an "Install" line the next time it's opened.
 */
public class UpdateReceiver extends BroadcastReceiver {

    @Override
    public void onReceive(Context context, Intent intent) {
        if (!Updater.ACTION_RESULT.equals(intent.getAction())) return;
        int status = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE);
        long version = intent.getLongExtra(Updater.EXTRA_VERSION, 0);

        if (status == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            Updater.needsTap(context, version);
            Intent question = confirmation(intent);
            if (question != null && Updater.inForeground) {
                question.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                try {
                    context.startActivity(question);
                } catch (Exception ignored) {
                    // The "Install" line in the app is still there.
                }
            }
        } else if (status != PackageInstaller.STATUS_SUCCESS) {
            String message = intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE);
            Updater.failed(context, message != null ? message : "code " + status);
        }
    }

    @SuppressWarnings("deprecation")
    private static Intent confirmation(Intent intent) {
        if (android.os.Build.VERSION.SDK_INT >= 33) return intent.getParcelableExtra(Intent.EXTRA_INTENT, Intent.class);
        return intent.getParcelableExtra(Intent.EXTRA_INTENT);
    }
}

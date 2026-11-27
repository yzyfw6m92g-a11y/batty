package io.github.yzyfw6m92g_a11y.batty;

import android.appwidget.AppWidgetManager;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.LinearGradient;
import android.graphics.Paint;
import android.graphics.Shader;
import android.view.View;
import android.widget.FrameLayout;

import java.io.File;
import java.io.FileOutputStream;

/**
 * Dev only (adb, needs DUMP): draws the widget at several sizes into files/widget-preview.png
 * without showing anything on screen. Rows: Bluetooth open, Bluetooth folded, hide mode.
 */
public class WidgetRenderReceiver extends BroadcastReceiver {
    // {width dp, height dp}
    private static final int[][] SIZES = {{150, 150}, {300, 176}, {300, 214}, {300, 252}, {300, 330}, {300, 420}};

    @Override
    public void onReceive(Context context, Intent intent) {
        // Optional test choices, applied the same way the editor does:
        //   --es rename "magic trackpad=Trackpad"  --es hide "key"  --es show "key"
        //   --es order "key1|key2"  --ez reset true
        if (intent.getBooleanExtra("reset", false)) Lineup.resetAll(context);
        String rename = intent.getStringExtra("rename");
        if (rename != null && rename.contains("=")) {
            Lineup.rename(context, rename.substring(0, rename.indexOf('=')), rename.substring(rename.indexOf('=') + 1));
        }
        if (intent.getStringExtra("hide") != null) Lineup.setHidden(context, intent.getStringExtra("hide"), true);
        if (intent.getStringExtra("show") != null) Lineup.setHidden(context, intent.getStringExtra("show"), false);
        if (intent.getStringExtra("order") != null) {
            Lineup.saveOrder(context, java.util.Arrays.asList(intent.getStringExtra("order").split("\\|")));
        }

        float d = context.getResources().getDisplayMetrics().density;
        int gap = (int) (32 * d);
        int width = gap, tallest = 0;
        for (int[] s : SIZES) { width += (int) (s[0] * d) + gap; tallest = Math.max(tallest, (int) (s[1] * d)); }
        int height = gap + (tallest + gap) * 3;

        Bitmap bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
        Canvas canvas = new Canvas(bitmap);
        Paint wall = new Paint();
        wall.setShader(new LinearGradient(0, 0, width, height, new int[]{0xFF1B2A3A, 0xFF0B1220, 0xFF2A1F35}, null, Shader.TileMode.CLAMP));
        canvas.drawRect(0, 0, width, height, wall);

        Lineup.Lists lists = Lineup.load(context, false);
        Lineup.Lists everything = Lineup.load(context, true);
        FrameLayout parent = new FrameLayout(context);
        for (int pass = 0; pass < 3; pass++) {
            boolean collapsed = pass == 1;
            boolean hiding = pass == 2;
            int x = gap, y = gap + pass * (tallest + gap);
            for (int[] s : SIZES) {
                int w = (int) (s[0] * d), h = (int) (s[1] * d);
                boolean hide = hiding && s[0] >= 170;
                View view = BatteryWidget.build(context, hide ? everything : lists, s[0], s[1], collapsed,
                        AppWidgetManager.INVALID_APPWIDGET_ID, hide).apply(context, parent);
                view.measure(View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
                        View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY));
                view.layout(0, 0, w, h);
                canvas.save();
                canvas.translate(x, y);
                view.draw(canvas);
                canvas.restore();
                x += w + gap;
            }
        }
        try (FileOutputStream out = new FileOutputStream(new File(context.getFilesDir(), "widget-preview.png"))) {
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out);
        } catch (Exception ignored) {}
    }
}

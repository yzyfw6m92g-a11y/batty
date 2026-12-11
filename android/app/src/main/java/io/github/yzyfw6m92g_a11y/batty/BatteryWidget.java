package io.github.yzyfw6m92g_a11y.batty;

import android.app.AlarmManager;
import android.app.PendingIntent;
import android.appwidget.AppWidgetManager;
import android.appwidget.AppWidgetProvider;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.content.res.ColorStateList;
import android.net.Uri;
import android.text.SpannableStringBuilder;
import android.text.Spanned;
import android.text.style.AbsoluteSizeSpan;
import android.text.style.ForegroundColorSpan;
import android.util.SizeF;
import android.util.TypedValue;
import android.view.View;
import android.widget.RemoteViews;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Home-screen widget, laid out like the Mac panel: a "Batteries:" list (this phone, the Mac,
 * the other phones and tablets), then a "Bluetooth" section whose caret folds it away.
 * Names, order and hidden batteries come from {@link Lineup}, the same list the app shows;
 * the pencil opens the app's editor. Rows that haven't reported recently are dimmed.
 *
 * The crossed eye next to the pencil puts the widget in hide mode: every battery listed with an
 * eye (hidden ones dimmed), a tap on one hides or shows it, "Done" (or 5 minutes without a tap)
 * goes back.
 *
 * It adapts to its size: a single big number when small, rows without headings when short,
 * headings when there's room for them, and the first battery large on top when tall.
 * Redrawn whenever a sync lands or this device's battery changes; no polling of its own.
 */
public class BatteryWidget extends AppWidgetProvider {

    static final String ACTION_TOGGLE_BLUETOOTH = "io.github.yzyfw6m92g_a11y.batty.TOGGLE_BLUETOOTH";
    static final String ACTION_TOGGLE_HIDE_MODE = "io.github.yzyfw6m92g_a11y.batty.TOGGLE_HIDE_MODE";
    static final String ACTION_TOGGLE_HIDDEN = "io.github.yzyfw6m92g_a11y.batty.TOGGLE_HIDDEN";
    static final String ACTION_HIDE_MODE_TIMEOUT = "io.github.yzyfw6m92g_a11y.batty.HIDE_MODE_TIMEOUT";
    private static final String EXTRA_KEY = "key";

    private static final int MUTED = 0xFF8E8E89;
    private static final int BAR = 0xFFF4F4F0;
    private static final int LOW = 0xFFFF453A;
    private static final int CHARGING = 0xFF32D74B;
    private static final int TEXT = 0xFFF4F4F0;

    // Heights in dp. Vertical padding is 12dp top and bottom.
    private static final int PAD_DP = 24;
    private static final int ROW_DP = 38;
    private static final int TITLE_DP = 28;
    private static final int SECTION_DP = 30;
    private static final int HINT_DP = 20;
    /** Rows can stretch to fill spare height, up to this. */
    private static final float MAX_COMPACT_ROW_DP = 56;
    private static final float MAX_SECTION_ROW_DP = 44;
    /** Below this, headings would cost rows: plain rows only. */
    private static final int SECTIONS_MIN_DP = 170;
    /** From this height up: the first battery large on top, everything else listed below. */
    static final int TALL_DP = 300;
    /** Padding, title, and the large first battery. */
    private static final int TALL_HEADER_DP = 176;
    private static final int MAX_SIZE_ROWS = 13;

    @Override
    public void onUpdate(Context context, AppWidgetManager manager, int[] ids) {
        Lineup.Lists lists = Lineup.load(context, false);
        for (int id : ids) render(context, manager, id, lists);
        // Placed or restored: fetch fresh numbers, the sync redraws us when it lands.
        Context app = context.getApplicationContext();
        LiveSyncService.start(app);
        PendingResult pending = goAsync();
        new Thread(() -> {
            try { Reporter.send(app); } finally { pending.finish(); }
        }).start();
    }

    @Override
    public void onReceive(Context context, Intent intent) {
        String action = intent.getAction();
        int id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID);
        boolean valid = id != AppWidgetManager.INVALID_APPWIDGET_ID;
        if (ACTION_TOGGLE_BLUETOOTH.equals(action)) {
            if (valid) {
                Lineup.toggleWidgetBluetooth(context, id);
                render(context, AppWidgetManager.getInstance(context), id, Lineup.load(context, false));
            }
            return;
        }
        if (ACTION_TOGGLE_HIDE_MODE.equals(action)) {
            if (valid) {
                Lineup.setWidgetHiding(context, id, !Lineup.widgetHiding(context, id));
                endHideModeLater(context);
                render(context, AppWidgetManager.getInstance(context), id, Lineup.load(context, false));
            }
            return;
        }
        if (ACTION_TOGGLE_HIDDEN.equals(action)) {
            String key = intent.getStringExtra(EXTRA_KEY);
            if (valid && key != null) {
                Lineup.setHidden(context, key, !Lineup.isHidden(context, key));
                // Still in use: the timeout starts over.
                Lineup.setWidgetHiding(context, id, true);
                endHideModeLater(context);
                updateAll(context);
            }
            return;
        }
        if (ACTION_HIDE_MODE_TIMEOUT.equals(action)) {
            updateAll(context);
            return;
        }
        super.onReceive(context, intent);
    }

    @Override
    public void onDeleted(Context context, int[] ids) {
        for (int id : ids) Lineup.forgetWidget(context, id);
    }

    /** Takes every widget out of hide mode and redraws them. */
    static void endHideMode(Context context) {
        AppWidgetManager manager = AppWidgetManager.getInstance(context);
        for (int id : manager.getAppWidgetIds(new ComponentName(context, BatteryWidget.class))) {
            Lineup.setWidgetHiding(context, id, false);
        }
        updateAll(context);
    }

    /** Redraw every placed widget. Cheap; safe from any thread. */
    static void updateAll(Context context) {
        AppWidgetManager manager = AppWidgetManager.getInstance(context);
        int[] ids = manager.getAppWidgetIds(new ComponentName(context, BatteryWidget.class));
        if (ids.length == 0) return;
        Lineup.Lists lists = Lineup.load(context, false);
        for (int id : ids) render(context, manager, id, lists);
    }

    /**
     * @param lists without hidden batteries (the usual widget); a widget in hide mode loads its
     *              own list with them.
     */
    private static void render(Context context, AppWidgetManager manager, int id, Lineup.Lists lists) {
        boolean collapsed = Lineup.widgetBluetoothCollapsed(context, id);
        boolean hiding = Lineup.widgetHiding(context, id);
        Lineup.Lists everything = hiding ? Lineup.load(context, true) : lists;
        // Android picks the largest of these that fits the widget's current size. The smallest
        // has no title, so no hide mode either.
        Map<SizeF, RemoteViews> sizes = new HashMap<>();
        sizes.put(new SizeF(100, 100), build(context, lists, 100, 100, collapsed, id, false));
        for (int rows = 2; rows <= MAX_SIZE_ROWS; rows++) {
            float height = PAD_DP + ROW_DP * rows;
            sizes.put(new SizeF(170, height), build(context, everything, 170, height, collapsed, id, hiding));
        }
        manager.updateAppWidget(id, new RemoteViews(sizes));
    }

    /**
     * The layout for one size. Also used by {@link WidgetRenderReceiver} for previews.
     * @param hiding hide mode: {@code lists} must include the hidden batteries.
     */
    static RemoteViews build(Context context, Lineup.Lists lists, float widthDp, float heightDp,
                             boolean collapsed, int widgetId, boolean hiding) {
        PendingIntent open = openApp(context, false);
        Lineup.Entry first = lists.first();
        if (first == null) {
            return note(context, "Every battery is hidden. Tap the eye to show them.", openApp(context, true), widgetId);
        }
        if (widthDp < 170) return hero(context, first, open);
        if (hiding) return hiding(context, lists, heightDp - PAD_DP, widgetId);

        List<Lineup.Entry> rest = new ArrayList<>(lists.batteries);
        List<Lineup.Entry> restBluetooth = new ArrayList<>(lists.bluetooth);
        if (!rest.remove(first)) restBluetooth.remove(first);

        // The layout is chosen as if Bluetooth were open, so folding it only removes rows:
        // the caret never disappears from under the finger that tapped it.
        float body = heightDp - PAD_DP;
        float everything = sectionsHeight(lists.batteries, lists.bluetooth, false);
        // 1. Tall: the first battery large on top, when everything else fits under it.
        boolean more = !rest.isEmpty() || !restBluetooth.isEmpty();
        if (heightDp >= TALL_DP && more
                && sectionsHeight(rest, restBluetooth, false) <= heightDp - TALL_HEADER_DP) {
            return tall(context, first, rest, restBluetooth, heightDp - TALL_HEADER_DP, collapsed, widgetId, open);
        }
        // 2. Title, batteries, Bluetooth heading: when it all fits.
        if (TITLE_DP + everything <= body) return sections(context, lists, body, true, collapsed, widgetId, open);
        // 3. The same without the title.
        if (everything <= body) return sections(context, lists, body, false, collapsed, widgetId, open);
        // 4. Plain rows, when that's the only way to show every battery.
        if (rowsHeight(lists.batteries.size() + lists.bluetooth.size()) <= body) {
            return compact(context, lists, body, open);
        }
        // 5. Too many to show. With room, keep the headings (the caret still works) and say how
        //    many are left out; short widgets get as many plain rows as fit.
        if (heightDp >= SECTIONS_MIN_DP) {
            return sections(context, lists, body, heightDp >= TALL_DP, collapsed, widgetId, open);
        }
        return compact(context, lists, body, open);
    }

    // MARK: - Layouts

    static RemoteViews hero(Context context, Lineup.Entry item, PendingIntent open) {
        RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_hero);
        views.setImageViewResource(R.id.icon, Batteries.iconFor(item.kind));
        views.setTextViewText(R.id.percent, number(item.percent, 20, item));
        views.setTextViewText(R.id.name, withWatts(item));
        bar(views, item);
        views.setOnClickPendingIntent(android.R.id.background, open);
        return views;
    }

    /** Rows only, centred: for short widgets where headings would push batteries out. */
    private static RemoteViews compact(Context context, Lineup.Lists lists, float body, PendingIntent open) {
        RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_root);
        views.removeAllViews(R.id.rows);
        List<Lineup.Entry> all = new ArrayList<>(lists.batteries);
        all.addAll(lists.bluetooth);
        int count = Math.max(1, Math.min(all.size(), (int) (body / ROW_DP)));
        // Fewer batteries than room: give each row more air instead of leaving a gap.
        float rowDp = Math.min(MAX_COMPACT_ROW_DP, body / count);
        for (int i = 0; i < count; i++) {
            views.addView(R.id.rows, row(context, all.get(i), rowDp, false, AppWidgetManager.INVALID_APPWIDGET_ID));
        }
        views.setOnClickPendingIntent(android.R.id.background, open);
        return views;
    }

    private static RemoteViews sections(Context context, Lineup.Lists lists, float body, boolean title,
                                        boolean collapsed, int widgetId, PendingIntent open) {
        RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_sections);
        views.removeAllViews(R.id.rows);
        if (title) {
            views.addView(R.id.rows, title(context, widgetId, false));
            body -= TITLE_DP;
        }
        fill(context, views, lists.batteries, lists.bluetooth, body, collapsed, widgetId, false);
        views.setOnClickPendingIntent(android.R.id.background, open);
        return views;
    }

    /**
     * Hide mode: title with "Done", every battery (the first one too, as a plain row) with an
     * eye, Bluetooth open. A tap on a row hides or shows it; anywhere else opens the app's
     * editor (rename and reorder live there).
     */
    private static RemoteViews hiding(Context context, Lineup.Lists lists, float body, int widgetId) {
        RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_sections);
        views.removeAllViews(R.id.rows);
        views.addView(R.id.rows, title(context, widgetId, true));
        body -= TITLE_DP;
        // The hint only when it doesn't push a battery out.
        if (sectionsHeight(lists.batteries, lists.bluetooth, false) + HINT_DP <= body) {
            views.addView(R.id.rows, new RemoteViews(context.getPackageName(), R.layout.widget_hint));
            body -= HINT_DP;
        }
        fill(context, views, lists.batteries, lists.bluetooth, body, false, widgetId, true);
        views.setOnClickPendingIntent(android.R.id.background, openApp(context, true));
        return views;
    }

    private static RemoteViews tall(Context context, Lineup.Entry first, List<Lineup.Entry> batteries,
                                    List<Lineup.Entry> bluetooth, float below, boolean collapsed,
                                    int widgetId, PendingIntent open) {
        RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_tall);
        views.removeAllViews(R.id.title_slot);
        views.addView(R.id.title_slot, title(context, widgetId, false));
        views.setImageViewResource(R.id.icon, Batteries.iconFor(first.kind));
        views.setTextViewText(R.id.name, withWatts(first));
        views.setTextViewText(R.id.percent, number(first.percent, 22, first));
        bar(views, first);
        views.removeAllViews(R.id.rows);
        fill(context, views, batteries, bluetooth, below, collapsed, widgetId, false);
        views.setOnClickPendingIntent(android.R.id.background, open);
        return views;
    }

    private static RemoteViews note(Context context, String text, PendingIntent open, int widgetId) {
        RemoteViews views = new RemoteViews(context.getPackageName(), R.layout.widget_sections);
        views.removeAllViews(R.id.rows);
        views.addView(R.id.rows, title(context, widgetId, false));
        RemoteViews note = new RemoteViews(context.getPackageName(), R.layout.widget_note);
        note.setTextViewText(R.id.note, text);
        views.addView(R.id.rows, note);
        views.setOnClickPendingIntent(android.R.id.background, open);
        return views;
    }

    // MARK: - Pieces

    /**
     * Device rows, then the Bluetooth heading and its rows, within {@code body} dp.
     * When it can't all fit, batteries win and the heading says how many didn't make it.
     */
    private static void fill(Context context, RemoteViews views, List<Lineup.Entry> batteries,
                             List<Lineup.Entry> bluetooth, float body, boolean collapsed, int widgetId,
                             boolean hiding) {
        boolean hasBluetooth = !bluetooth.isEmpty();
        float forRows = body - (hasBluetooth ? SECTION_DP : 0);
        int slots = Math.max(0, (int) (forRows / ROW_DP));
        int showBatteries = Math.min(batteries.size(), slots);
        int showBluetooth = collapsed ? 0 : Math.min(bluetooth.size(), slots - showBatteries);
        int shown = showBatteries + showBluetooth;
        float rowDp = shown == 0 ? ROW_DP : Math.min(MAX_SECTION_ROW_DP, forRows / shown);

        for (int i = 0; i < showBatteries; i++) {
            views.addView(R.id.rows, row(context, batteries.get(i), rowDp, hiding, widgetId));
        }
        if (!hasBluetooth) return;
        views.addView(R.id.rows, section(context, bluetooth, collapsed, bluetooth.size() - showBluetooth, widgetId, hiding));
        for (int i = 0; i < showBluetooth; i++) {
            views.addView(R.id.rows, row(context, bluetooth.get(i), rowDp, hiding, widgetId));
        }
    }

    private static RemoteViews title(Context context, int widgetId, boolean hiding) {
        RemoteViews title = new RemoteViews(context.getPackageName(), R.layout.widget_title);
        if (hiding) {
            title.setViewVisibility(R.id.hide, View.GONE);
            title.setViewVisibility(R.id.edit, View.GONE);
            title.setViewVisibility(R.id.done, View.VISIBLE);
            if (widgetId != AppWidgetManager.INVALID_APPWIDGET_ID) {
                title.setOnClickPendingIntent(R.id.done, toggleHideMode(context, widgetId));
            }
        } else {
            title.setOnClickPendingIntent(R.id.edit, openApp(context, true));
            if (widgetId != AppWidgetManager.INVALID_APPWIDGET_ID) {
                title.setOnClickPendingIntent(R.id.hide, toggleHideMode(context, widgetId));
            }
        }
        return title;
    }

    private static RemoteViews section(Context context, List<Lineup.Entry> bluetooth, boolean collapsed,
                                       int notShown, int widgetId, boolean hiding) {
        RemoteViews section = new RemoteViews(context.getPackageName(), R.layout.widget_section);
        section.setImageViewResource(R.id.caret, collapsed ? R.drawable.ic_chevron_right : R.drawable.ic_chevron_down);
        CharSequence trailing = "";
        if (collapsed) {
            trailing = summary(bluetooth);
        } else if (notShown > 0) {
            trailing = "+" + notShown + " more";
        }
        section.setTextViewText(R.id.section_trailing, trailing);
        if (hiding) {
            // Always open in hide mode, so the caret has nothing to do.
            section.setViewVisibility(R.id.caret, View.GONE);
            return section;
        }
        section.setContentDescription(R.id.section, collapsed ? "Bluetooth, collapsed. Tap to show." : "Bluetooth. Tap to collapse.");
        if (widgetId != AppWidgetManager.INVALID_APPWIDGET_ID) {
            Intent toggle = new Intent(context, BatteryWidget.class)
                    .setAction(ACTION_TOGGLE_BLUETOOTH)
                    .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId);
            section.setOnClickPendingIntent(R.id.section, PendingIntent.getBroadcast(context, widgetId, toggle,
                    PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT));
        }
        return section;
    }

    /** "3 devices · 1 low", with the low part in red. */
    static CharSequence summary(List<Lineup.Entry> bluetooth) {
        int low = 0;
        for (Lineup.Entry e : bluetooth) if (e.low() && !e.stale) low++;
        SpannableStringBuilder text = new SpannableStringBuilder(
                bluetooth.size() + (bluetooth.size() == 1 ? " device" : " devices"));
        if (low > 0) {
            text.append(" · ");
            int start = text.length();
            text.append(low + " low");
            text.setSpan(new ForegroundColorSpan(LOW), start, text.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        }
        return text;
    }

    private static RemoteViews row(Context context, Lineup.Entry item, float rowDp, boolean hiding, int widgetId) {
        RemoteViews row = new RemoteViews(context.getPackageName(), R.layout.widget_row);
        row.setViewLayoutHeight(R.id.row, rowDp, TypedValue.COMPLEX_UNIT_DIP);
        row.setTextViewText(R.id.name, item.name);
        row.setTextViewText(R.id.percent, number(item.percent, 11, item));
        String watts = hiding ? null : item.chargingWatts();
        row.setViewVisibility(R.id.watts, watts != null ? android.view.View.VISIBLE : android.view.View.GONE);
        if (watts != null) row.setTextViewText(R.id.watts, watts);
        bar(row, item);
        if (!hiding) {
            row.setImageViewResource(R.id.icon, Batteries.iconFor(item.kind));
            row.setFloat(R.id.row, "setAlpha", item.stale ? 0.38f : 1f);
            return row;
        }
        // Hide mode: the eye takes the icon's place; hidden rows are dimmed (stale ones aren't,
        // here, so they don't read as hidden). The whole row is the button.
        row.setImageViewResource(R.id.icon, item.hidden ? R.drawable.ic_eye_off : R.drawable.ic_eye);
        row.setColorStateList(R.id.icon, "setImageTintList", ColorStateList.valueOf(item.hidden ? MUTED : TEXT));
        row.setFloat(R.id.row, "setAlpha", item.hidden ? 0.4f : 1f);
        row.setContentDescription(R.id.row, (item.hidden ? "Show " : "Hide ") + item.name);
        if (widgetId != AppWidgetManager.INVALID_APPWIDGET_ID) {
            Intent toggle = new Intent(context, BatteryWidget.class)
                    .setAction(ACTION_TOGGLE_HIDDEN)
                    // One PendingIntent per widget and battery (extras alone don't tell them apart).
                    .setData(Uri.fromParts("batty", widgetId + "/" + item.key, null))
                    .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId)
                    .putExtra(EXTRA_KEY, item.key);
            row.setOnClickPendingIntent(R.id.row, PendingIntent.getBroadcast(context, widgetId, toggle,
                    PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT));
        }
        return row;
    }

    private static PendingIntent toggleHideMode(Context context, int widgetId) {
        Intent toggle = new Intent(context, BatteryWidget.class)
                .setAction(ACTION_TOGGLE_HIDE_MODE)
                .putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, widgetId);
        return PendingIntent.getBroadcast(context, widgetId, toggle,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    /** Redraws the widgets once hide mode has run out, so none is left showing eyes. Inexact, no wakeup. */
    private static void endHideModeLater(Context context) {
        AlarmManager alarms = context.getSystemService(AlarmManager.class);
        if (alarms == null) return;
        Intent timeout = new Intent(context, BatteryWidget.class).setAction(ACTION_HIDE_MODE_TIMEOUT);
        PendingIntent pending = PendingIntent.getBroadcast(context, 0, timeout,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        alarms.set(AlarmManager.RTC, System.currentTimeMillis() + Lineup.WIDGET_HIDING_MS + 1000, pending);
    }

    private static PendingIntent openApp(Context context, boolean edit) {
        Intent intent = new Intent(context, MainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP)
                .putExtra(MainActivity.EXTRA_EDIT, edit);
        return PendingIntent.getActivity(context, edit ? 1 : 0, intent,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    /** Height the Bluetooth heading and every row would need at the normal row height. */
    private static float sectionsHeight(List<Lineup.Entry> batteries, List<Lineup.Entry> bluetooth, boolean collapsed) {
        float height = rowsHeight(batteries.size());
        if (!bluetooth.isEmpty()) height += SECTION_DP + (collapsed ? 0 : rowsHeight(bluetooth.size()));
        return height;
    }

    private static float rowsHeight(int rows) {
        return rows * ROW_DP;
    }

    /** "Tab S9 Ultra  ·  18 W" with the watts in green, while charging. */
    private static CharSequence withWatts(Lineup.Entry item) {
        String watts = item.chargingWatts();
        if (watts == null) return item.name;
        SpannableStringBuilder text = new SpannableStringBuilder(item.name).append("  ·  ");
        int start = text.length();
        text.append(watts);
        text.setSpan(new ForegroundColorSpan(CHARGING), start, text.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        return text;
    }

    /** "72" with a small, muted "%" — the number is the point. */
    private static CharSequence number(int percent, int percentSignSp, Lineup.Entry item) {
        SpannableStringBuilder text = new SpannableStringBuilder(String.valueOf(percent));
        if (item.low()) {
            text.setSpan(new ForegroundColorSpan(LOW), 0, text.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        }
        int start = text.length();
        text.append("%");
        text.setSpan(new AbsoluteSizeSpan(percentSignSp, true), start, text.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        text.setSpan(new ForegroundColorSpan(MUTED), start, text.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        return text;
    }

    private static void bar(RemoteViews views, Lineup.Entry item) {
        views.setProgressBar(R.id.bar, 100, Math.max(item.percent, 2), false);
        int color = item.fullOnCharger() ? Lineup.Entry.FULL_ON_CHARGER : item.fullOnBattery() ? Lineup.Entry.FULL_ON_BATTERY
                : item.charging ? CHARGING : item.low() ? LOW : BAR;
        views.setColorStateList(R.id.bar, "setProgressTintList", ColorStateList.valueOf(color));
    }
}

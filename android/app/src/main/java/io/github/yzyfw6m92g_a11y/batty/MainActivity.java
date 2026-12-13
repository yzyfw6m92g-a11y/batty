package io.github.yzyfw6m92g_a11y.batty;

import android.Manifest;
import android.app.Activity;
import android.appwidget.AppWidgetManager;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.provider.Settings;
import android.text.InputType;
import android.text.SpannableStringBuilder;
import android.text.Spanned;
import android.text.style.AbsoluteSizeSpan;
import android.text.style.ForegroundColorSpan;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.window.OnBackInvokedCallback;
import android.window.OnBackInvokedDispatcher;
import android.widget.EditText;
import android.widget.FrameLayout;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * Matte black dashboard, laid out like the Mac panel: "Batteries:" (this phone, the Mac, the
 * other phones and tablets), then "Bluetooth" (every accessory), which folds away with its caret.
 *
 * Edit mode (the Edit button, a long press on any battery, or the widget's pencil) is where
 * batteries are renamed, hidden and dragged into order. The widgets follow the same list.
 */
public class MainActivity extends Activity {

    /** Open straight into edit mode (the widget's pencil). */
    static final String EXTRA_EDIT = "edit";

    // Same palette as the Mac app.
    private static final int BG = 0xFF0A0A0B;
    private static final int CARD = 0xFF151516;
    private static final int BORDER = 0x0FFFFFFF;
    private static final int GLYPH = 0xFF222224;
    private static final int TRACK = 0x17FFFFFF;
    private static final int TEXT = 0xFFF4F4F0;
    private static final int TEXT2 = 0xFF8E8E93;
    private static final int TEXT3 = 0xFF58585C;
    private static final int LOW = 0xFFFF453A;
    private static final int CHARGING = 0xFF32D74B;
    private static final int STALE = 0xFFFFD60A;

    private static final int REQUEST_BT = 1;

    private final ExecutorService io = Executors.newSingleThreadExecutor();
    private final Handler main = new Handler(Looper.getMainLooper());
    private LinearLayout content;
    /** Tablet/unfolded layout: batteries on the left, Bluetooth and settings on the right. */
    private boolean wide;
    private TextView status;
    /** "Batrón 2.3.5 is ready · Tap to install" (Updater). */
    private TextView update;
    /** Back-to-leave-edit-mode callback (an OnBackInvokedCallback; Object so API 31–32 never load it). */
    private Object exitEdit;
    private View refreshButton;
    private TextView editButton;
    private boolean syncing;

    private boolean editing;
    /** Edit mode was opened from a widget: Done goes back to the home screen. */
    private boolean editFromWidget;
    /** The two lists while editing, so a drag can read the new order back. */
    private LinearLayout batteryList, bluetoothList;
    private Drag drag;
    /** A redraw that arrived mid-drag; done on drop. */
    private boolean renderPending;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);

        ScrollView scroll = new ScrollView(this);
        scroll.setBackgroundColor(BG);
        scroll.setFillViewport(true);

        // On tablets, keep a readable centred column instead of stretching edge to edge.
        FrameLayout frame = new FrameLayout(this);
        scroll.addView(frame);
        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setPadding(dp(16), dp(28), dp(16), dp(28));
        int screenDp = getResources().getConfiguration().screenWidthDp;
        wide = screenDp >= 720;
        int columnWidth = wide ? dp(Math.min(screenDp - 48, 1040))
                : screenDp > 600 ? dp(560) : ViewGroup.LayoutParams.MATCH_PARENT;
        frame.addView(root, new FrameLayout.LayoutParams(
                columnWidth, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER_HORIZONTAL));

        root.addView(header());

        status = text("", 12, TEXT3, false);
        status.setPadding(dp(4), dp(2), dp(4), dp(14));
        root.addView(status);

        // A downloaded update that Android wants an OK for (see Updater).
        update = text("", 13, TEXT, true);
        update.setPadding(dp(14), dp(12), dp(14), dp(12));
        update.setBackground(round(CARD, dp(12), 0));
        update.setVisibility(View.GONE);
        update.setOnClickListener(v -> Updater.installWaiting(this));
        LinearLayout.LayoutParams updateParams = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        updateParams.bottomMargin = dp(14);
        root.addView(update, updateParams);

        content = new LinearLayout(this);
        content.setOrientation(LinearLayout.VERTICAL);
        root.addView(content);

        // Drawn edge to edge (required from Android 15): keep clear of the status and
        // navigation bars, and of a camera cutout.
        scroll.setClipToPadding(false);
        scroll.setOnApplyWindowInsetsListener((v, insets) -> {
            android.graphics.Insets bars = insets.getInsets(
                    WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom);
            return insets;
        });

        setContentView(scroll);
        handleIntent(getIntent());

        Scheduler.ensureScheduled(getApplicationContext());
        LiveSyncService.start(getApplicationContext());
        if (checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.BLUETOOTH_CONNECT}, REQUEST_BT);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIntent(intent);
        render();
    }

    private void handleIntent(Intent intent) {
        if (intent == null) return;
        if (AppWidgetManager.ACTION_APPWIDGET_CONFIGURE.equals(intent.getAction())) {
            // Long-press on the widget → Customize / Settings. Nothing to set up: just edit.
            int id = intent.getIntExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, AppWidgetManager.INVALID_APPWIDGET_ID);
            setResult(RESULT_OK, new Intent().putExtra(AppWidgetManager.EXTRA_APPWIDGET_ID, id));
            setEditing(true, true);
        } else if (intent.getBooleanExtra(EXTRA_EDIT, false)) {
            setEditing(true, true);
        }
    }

    @Override
    protected void onResume() {
        super.onResume();
        Updater.inForeground = true;
        render();
        syncNow();
    }

    @Override
    protected void onPause() {
        Updater.inForeground = false;
        super.onPause();
    }

    @Override
    @SuppressWarnings("deprecation")
    public void onBackPressed() {
        if (editing && !editFromWidget) {
            setEditing(false, false);
            render();
            return;
        }
        super.onBackPressed();
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(requestCode, permissions, results);
        render();
        syncNow();
    }

    private void syncNow() {
        if (syncing) return;
        syncing = true;
        render();   // this device's own numbers update instantly
        if (!editing) {
            status.setText("Syncing with your computer…");
            status.setTextColor(TEXT3);
        }
        refreshButton.animate().rotationBy(360).setDuration(700).start();
        io.execute(() -> {
            Reporter.send(getApplicationContext(), true);
            main.post(() -> {
                syncing = false;
                render();
            });
        });
    }

    private void setEditing(boolean on, boolean fromWidget) {
        editing = on;
        editFromWidget = on && fromWidget;
        if (editButton != null) {
            editButton.setText(on ? "Done" : "Edit");
            editButton.setTextColor(on ? BG : TEXT);
            editButton.setBackground(round(on ? TEXT : CARD, dp(20), 0));
        }
        // Done here also ends hide mode on the widgets (one may have opened this editor).
        if (!on) BatteryWidget.endHideMode(getApplicationContext());
        updateBackHandling();
    }

    /**
     * Back leaves edit mode. From Android 13 that goes through a callback registered only while
     * it's needed (otherwise back closes the app as usual, with the system's animation).
     */
    private void updateBackHandling() {
        if (Build.VERSION.SDK_INT < 33) return;
        boolean wanted = editing && !editFromWidget;
        if (wanted && exitEdit == null) {
            exitEdit = (OnBackInvokedCallback) () -> {
                setEditing(false, false);
                render();
            };
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                    OnBackInvokedDispatcher.PRIORITY_DEFAULT, (OnBackInvokedCallback) exitEdit);
        } else if (!wanted && exitEdit != null) {
            getOnBackInvokedDispatcher().unregisterOnBackInvokedCallback((OnBackInvokedCallback) exitEdit);
            exitEdit = null;
        }
    }

    // MARK: - Rendering

    private void render() {
        if (drag != null) {
            renderPending = true;
            return;
        }
        content.removeAllViews();
        LinearLayout left = content, right = content;
        if (wide) {
            content.setOrientation(LinearLayout.HORIZONTAL);
            left = new LinearLayout(this);
            left.setOrientation(LinearLayout.VERTICAL);
            right = new LinearLayout(this);
            right.setOrientation(LinearLayout.VERTICAL);
            LinearLayout.LayoutParams leftParams = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            leftParams.rightMargin = dp(10);
            LinearLayout.LayoutParams rightParams = new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f);
            rightParams.leftMargin = dp(10);
            content.addView(left, leftParams);
            content.addView(right, rightParams);
        }
        SharedPreferences prefs = Reporter.prefs(this);

        PowerManager power = getSystemService(PowerManager.class);
        if (!editing && power != null && !power.isIgnoringBatteryOptimizations(getPackageName())) {
            View card = warning("Background updates are off",
                    "Android pauses reports while the screen is off. Tap to allow.");
            card.setOnClickListener(v -> startActivity(new Intent(
                    Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                    Uri.parse("package:" + getPackageName()))));
            left.addView(card);
        }

        // An app using a lot of the Mac's power goes first: seen at a glance, no scrolling.
        Lineup.MacPower macPower = editing ? null : Lineup.macPower(this);
        if (macPower != null && !macPower.stale && macPower.heavy != null) left.addView(heavyCard(macPower));

        // …and this device's own, when Android lets us see which app it is.
        AppUsage.Report usage = editing ? null : AppUsage.cached(this);
        boolean usageUsable = usage != null && usage.status == AppUsage.Status.OK
                && System.currentTimeMillis() - usage.atMs < Lineup.STALE_MS;
        if (usageUsable && usage.heavy != null) left.addView(ownHeavyCard(usage));

        Lineup.Lists lists = Lineup.load(this, editing);

        // Batteries: phones, tablets, the Mac. The first one is shown large.
        batteryList = vertical();
        for (int i = 0; i < lists.batteries.size(); i++) {
            Lineup.Entry entry = lists.batteries.get(i);
            batteryList.addView(editing ? editRow(entry, batteryList)
                    : i == 0 ? heroCard(entry) : row(entry));
        }
        left.addView(batteryList);

        if (!lists.haveMac && !editing) {
            left.addView(hint("Looking for your computer",
                    "Open Batrón on your Mac or PC and stay on the same Wi‑Fi."));
        }

        // The apps using the most power: the Mac's, then this device's; folded away until tapped.
        if (macPower != null && !macPower.stale) addMacApps(left, macPower);
        if (usageUsable) addOwnApps(left, usage);

        // Bluetooth: every accessory, whichever device it's connected to. Folds away.
        LinearLayout btColumn = wide ? right : left;
        bluetoothList = vertical();
        if (!lists.bluetooth.isEmpty()) {
            boolean collapsed = !editing && Lineup.appBluetoothCollapsed(this);
            btColumn.addView(firstInColumn(btColumn, bluetoothHeader(lists.bluetooth, collapsed)));
            if (!collapsed) {
                for (Lineup.Entry entry : lists.bluetooth) {
                    bluetoothList.addView(editing ? editRow(entry, bluetoothList) : row(entry));
                }
            }
            btColumn.addView(bluetoothList);
        }

        if (!editing && lists.hidden > 0) {
            TextView more = text(lists.hidden + " hidden  ·  Show", 12, TEXT3, true);
            more.setGravity(Gravity.CENTER);
            more.setPadding(dp(4), dp(10), dp(4), dp(6));
            more.setOnClickListener(v -> {
                setEditing(true, false);
                render();
            });
            (lists.bluetooth.isEmpty() ? left : btColumn).addView(more);
        }

        if (!editing && AppUsage.needsSetup(this)) right.addView(usageSetupCard());

        right.addView(firstInColumn(right, sectionTitle("Away from home Wi‑Fi", null, TEXT3)));
        right.addView(tailscaleCard(prefs));

        String waiting = Updater.waiting(this);
        update.setVisibility(waiting != null ? View.VISIBLE : View.GONE);
        if (waiting != null) update.setText("Batrón " + waiting + " is ready  ·  Tap to install");

        if (editing) {
            status.setText("Drag ≡ to reorder. Tap a name to rename it. Tap the eye to hide a battery "
                    + "here and in your widgets.");
            status.setTextColor(TEXT2);
        } else if (!syncing) {
            long lastSync = prefs.getLong(Reporter.KEY_LAST_SYNC, 0);
            String error = prefs.getString(Reporter.KEY_LAST_ERROR, null);
            if (error != null) {
                status.setText(error);
                status.setTextColor(STALE);
            } else if (lastSync > 0) {
                String route = prefs.getString(Reporter.KEY_ROUTE, null);
                boolean tailscaleOff = Reporter.ROUTE_INTERNET.equals(route) && !Reporter.vpnOn(this);
                status.setText("Synced " + ago(lastSync) + (route != null ? " via " + route : "")
                        + (tailscaleOff ? " · Tailscale is off" : " · auto every 15 min"));
                status.setTextColor(TEXT3);
            } else {
                status.setText("Not synced yet");
                status.setTextColor(TEXT3);
            }
        }
    }

    private View header() {
        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        bar.setPadding(dp(4), 0, 0, dp(6));

        TextView title = text("Batrón", 26, TEXT, true);
        bar.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        editButton = text(editing ? "Done" : "Edit", 14, editing ? BG : TEXT, true);
        editButton.setGravity(Gravity.CENTER);
        editButton.setPadding(dp(16), 0, dp(16), 0);
        editButton.setBackground(round(editing ? TEXT : CARD, dp(20), 0));
        editButton.setContentDescription("Rename, hide or reorder batteries");
        editButton.setOnClickListener(v -> {
            if (editing && editFromWidget) {
                setEditing(false, false);
                finish();   // came from the widget: back to the home screen
                return;
            }
            setEditing(!editing, false);
            render();
        });
        LinearLayout.LayoutParams editParams = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, dp(40));
        editParams.rightMargin = dp(8);
        bar.addView(editButton, editParams);

        ImageView refresh = new ImageView(this);
        refresh.setImageResource(R.drawable.ic_refresh);
        refresh.setColorFilter(TEXT2);
        refresh.setPadding(dp(9), dp(9), dp(9), dp(9));
        refresh.setBackground(round(CARD, dp(20), 0));
        refresh.setContentDescription("Refresh now");
        refresh.setOnClickListener(v -> syncNow());
        refreshButton = refresh;
        bar.addView(refresh, new LinearLayout.LayoutParams(dp(40), dp(40)));
        return bar;
    }

    /** "What it is" under a name: last seen, charging, the Mac's note, or where it's connected. */
    private CharSequence subtitle(Lineup.Entry entry) {
        if (entry.stale && entry.seenAt > 0) return "Last seen " + ago(entry.seenAt);
        if (entry.charging) {
            String watts = entry.chargingWatts();
            return watts != null ? "Charging  ·  " + watts : "Charging";
        }
        // On battery: what it's using, right after where it is ("Mac  ·  using 14 W  ·  6h 48m remaining").
        String subtitle = entry.where;
        String drain = entry.drainWatts();
        if (drain != null) subtitle += "  ·  using " + drain;
        if (entry.detail != null && !entry.detail.isEmpty()) subtitle += "  ·  " + entry.detail;
        return subtitle;
    }

    private int subtitleColor(Lineup.Entry entry) {
        if (entry.stale && entry.seenAt > 0) return STALE;
        return entry.charging ? CHARGING : TEXT2;
    }

    private View heroCard(Lineup.Entry entry) {
        LinearLayout card = card(dp(18));

        LinearLayout top = new LinearLayout(this);
        top.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout names = new LinearLayout(this);
        names.setOrientation(LinearLayout.VERTICAL);
        names.addView(text(entry.name, 15, TEXT, true));
        names.addView(text(subtitle(entry), 12, subtitleColor(entry), false));
        top.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        ImageView glyph = new ImageView(this);
        glyph.setImageResource(Batteries.iconFor(entry.kind));
        glyph.setColorFilter(TEXT3);
        top.addView(glyph, new LinearLayout.LayoutParams(dp(22), dp(22)));
        card.addView(top);

        TextView number = percentText(entry.percent, 64, entry.low() && !entry.stale, entry.stale);
        number.setPadding(0, dp(6), 0, dp(10));
        card.addView(number);

        card.addView(bar(entry.percent, barColor(entry), dp(5)));
        startEditOnLongPress(card);
        return card;
    }

    private View row(Lineup.Entry entry) {
        LinearLayout card = card(dp(14));

        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER_VERTICAL);

        line.addView(glyph(entry.kind), new LinearLayout.LayoutParams(dp(38), dp(38)));

        LinearLayout names = new LinearLayout(this);
        names.setOrientation(LinearLayout.VERTICAL);
        names.setPadding(dp(12), 0, dp(8), 0);
        TextView name = text(entry.name, 14, TEXT, true);
        name.setSingleLine(true);
        names.addView(name);
        CharSequence sub = subtitle(entry);
        if (sub != null && sub.length() > 0) {
            TextView subView = text(sub, 12, subtitleColor(entry), false);
            subView.setSingleLine(true);
            names.addView(subView);
        }
        line.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        line.addView(percentText(entry.percent, 28, entry.low() && !entry.stale, entry.stale));
        card.addView(line);

        View bar = bar(entry.percent, barColor(entry), dp(3));
        LinearLayout.LayoutParams barParams = new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(3));
        barParams.topMargin = dp(12);
        card.addView(bar, barParams);
        startEditOnLongPress(card);
        return card;
    }

    private void startEditOnLongPress(View card) {
        card.setOnLongClickListener(v -> {
            v.performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS);
            setEditing(true, false);
            render();
            return true;
        });
    }

    /** Edit mode: eye (hide/show), name (tap to rename), number, and a handle to drag. */
    private View editRow(Lineup.Entry entry, LinearLayout list) {
        LinearLayout card = card(0);
        card.setPadding(dp(4), dp(8), dp(4), dp(8));
        card.setOrientation(LinearLayout.HORIZONTAL);
        card.setGravity(Gravity.CENTER_VERTICAL);
        card.setTag(entry.key);

        ImageView eye = new ImageView(this);
        eye.setImageResource(entry.hidden ? R.drawable.ic_eye_off : R.drawable.ic_eye);
        eye.setColorFilter(entry.hidden ? TEXT3 : TEXT2);
        eye.setPadding(dp(11), dp(11), dp(11), dp(11));
        eye.setContentDescription(entry.hidden ? "Show " + entry.name : "Hide " + entry.name);
        eye.setOnClickListener(v -> {
            Lineup.setHidden(this, entry.key, !entry.hidden);
            BatteryWidget.updateAll(getApplicationContext());
            render();
        });
        card.addView(eye, new LinearLayout.LayoutParams(dp(44), dp(44)));

        float dim = entry.hidden ? 0.4f : 1f;
        View glyph = glyph(entry.kind);
        glyph.setAlpha(dim);
        card.addView(glyph, new LinearLayout.LayoutParams(dp(34), dp(34)));

        LinearLayout names = new LinearLayout(this);
        names.setOrientation(LinearLayout.VERTICAL);
        names.setPadding(dp(12), dp(4), dp(8), dp(4));
        names.setAlpha(dim);
        TextView name = text(entry.name, 14, TEXT, true);
        name.setSingleLine(true);
        names.addView(name);
        String sub = entry.hidden ? "Hidden" : entry.renamed() ? entry.original + "  ·  " + entry.where : entry.where;
        TextView subView = text(sub, 12, TEXT2, false);
        subView.setSingleLine(true);
        names.addView(subView);
        names.setOnClickListener(v -> rename(entry));
        card.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        TextView number = percentText(entry.percent, 17, entry.low() && !entry.stale, entry.stale);
        number.setAlpha(dim);
        card.addView(number);

        ImageView handle = new ImageView(this);
        handle.setImageResource(R.drawable.ic_drag);
        handle.setColorFilter(TEXT2);
        handle.setPadding(dp(12), dp(12), dp(12), dp(12));
        handle.setContentDescription("Drag to reorder " + entry.name);
        handle.setOnTouchListener((v, event) -> onHandleTouch(v, event, list, card));
        card.addView(handle, new LinearLayout.LayoutParams(dp(48), dp(48)));
        return card;
    }

    private void rename(Lineup.Entry entry) {
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setInputType(InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_WORDS);
        input.setText(entry.name);
        input.setSelectAllOnFocus(true);
        input.setHint(entry.original);
        input.setTextColor(TEXT);
        input.setHintTextColor(TEXT3);
        FrameLayout box = new FrameLayout(this);
        box.setPadding(dp(20), dp(8), dp(20), 0);
        box.addView(input);

        android.app.AlertDialog.Builder dialog = new android.app.AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
                .setTitle("Rename")
                .setMessage(entry.renamed() ? "Reports as “" + entry.original + "”." : null)
                .setView(box)
                .setPositiveButton("Save", (d, w) -> {
                    Lineup.rename(this, entry.key, input.getText().toString());
                    BatteryWidget.updateAll(getApplicationContext());
                    render();
                })
                .setNegativeButton("Cancel", null);
        if (entry.renamed()) {
            dialog.setNeutralButton("Use original", (d, w) -> {
                Lineup.rename(this, entry.key, null);
                BatteryWidget.updateAll(getApplicationContext());
                render();
            });
        }
        android.app.AlertDialog shown = dialog.create();
        shown.getWindow().setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_STATE_VISIBLE);
        shown.show();
        input.requestFocus();
    }

    // MARK: - Drag to reorder

    /** One row being dragged within its own list (batteries and Bluetooth don't mix). */
    private static final class Drag {
        final LinearLayout list;
        final View row;
        float startY;

        Drag(LinearLayout list, View row, float startY) {
            this.list = list;
            this.row = row;
            this.startY = startY;
        }
    }

    private boolean onHandleTouch(View handle, MotionEvent event, LinearLayout list, View row) {
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                handle.getParent().requestDisallowInterceptTouchEvent(true);   // don't scroll
                drag = new Drag(list, row, event.getRawY());
                row.setElevation(dp(8));
                row.animate().scaleX(1.02f).scaleY(1.02f).setDuration(120).start();
                handle.performHapticFeedback(android.view.HapticFeedbackConstants.LONG_PRESS);
                return true;
            case MotionEvent.ACTION_MOVE:
                if (drag != null) dragTo(event.getRawY());
                return true;
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_CANCEL:
                if (drag != null) drop();
                return true;
            default:
                return false;
        }
    }

    /**
     * Follows the finger. Past half of a neighbour, the neighbour hops to the other side; the
     * dragged row itself never leaves the layout (that would cancel the touch).
     */
    private void dragTo(float rawY) {
        LinearLayout list = drag.list;
        View row = drag.row;
        float dy = rawY - drag.startY;
        int index = list.indexOfChild(row);
        if (dy > 0 && index < list.getChildCount() - 1) {
            View next = list.getChildAt(index + 1);
            int step = next.getBottom() - row.getBottom();
            if (dy > step / 2f) {
                list.removeView(next);
                list.addView(next, index);
                drag.startY += step;
                dy -= step;
                row.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK);
            }
        } else if (dy < 0 && index > 0) {
            View previous = list.getChildAt(index - 1);
            int step = row.getTop() - previous.getTop();
            if (-dy > step / 2f) {
                list.removeView(previous);
                list.addView(previous, index);
                drag.startY -= step;
                dy += step;
                row.performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK);
            }
        }
        row.setTranslationY(dy);
    }

    private void drop() {
        View row = drag.row;
        row.animate().translationY(0).scaleX(1f).scaleY(1f).setDuration(150)
                .withEndAction(() -> row.setElevation(0)).start();
        drag = null;

        List<String> keys = new ArrayList<>();
        for (LinearLayout list : new LinearLayout[]{batteryList, bluetoothList}) {
            for (int i = 0; list != null && i < list.getChildCount(); i++) {
                Object key = list.getChildAt(i).getTag();
                if (key instanceof String) keys.add((String) key);
            }
        }
        Lineup.saveOrder(this, keys);
        BatteryWidget.updateAll(getApplicationContext());
        if (renderPending) {
            renderPending = false;
            main.postDelayed(this::render, 160);
        }
    }

    // MARK: - Sections and settings

    /** "BLUETOOTH ˅": tap to fold. Folded, it says how many and whether any are low. */
    private View bluetoothHeader(List<Lineup.Entry> bluetooth, boolean collapsed) {
        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER_VERTICAL);
        line.setPadding(dp(4), dp(22), dp(4), dp(8));
        TextView title = text("BLUETOOTH", 11, TEXT3, true);
        title.setLetterSpacing(0.08f);
        line.addView(title);
        if (!editing) {
            ImageView caret = new ImageView(this);
            caret.setImageResource(collapsed ? R.drawable.ic_chevron_right : R.drawable.ic_chevron_down);
            caret.setColorFilter(TEXT3);
            LinearLayout.LayoutParams caretParams = new LinearLayout.LayoutParams(dp(18), dp(18));
            caretParams.leftMargin = dp(2);
            line.addView(caret, caretParams);
        }
        TextView trailing = text(collapsed ? BatteryWidget.summary(bluetooth) : "", 11, TEXT3, false);
        trailing.setGravity(Gravity.END);
        line.addView(trailing, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        if (!editing) {
            line.setContentDescription(collapsed ? "Bluetooth, collapsed. Tap to show." : "Bluetooth. Tap to collapse.");
            line.setOnClickListener(v -> {
                Lineup.setAppBluetoothCollapsed(this, !collapsed);
                render();
            });
        }
        return line;
    }

    /** Shows the Mac's Tailscale address; tap to type or change it. */
    private View tailscaleCard(SharedPreferences prefs) {
        String host = prefs.getString(Reporter.KEY_REMOTE_HOST, null);
        boolean manual = prefs.getBoolean(Reporter.KEY_REMOTE_MANUAL, false);

        LinearLayout card = card(dp(14));
        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER_VERTICAL);

        LinearLayout names = new LinearLayout(this);
        names.setOrientation(LinearLayout.VERTICAL);
        names.addView(text("Computer's Tailscale address", 14, TEXT, true));
        String detail = host == null
                ? "Not set. Fills in by itself once you sync on the same Wi‑Fi, or tap to add"
                : host + (manual ? "  ·  set by you" : "  ·  learned from your computer");
        TextView sub = text(detail, 12, TEXT2, false);
        sub.setPadding(0, dp(2), 0, 0);
        names.addView(sub);
        line.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        line.addView(text("Edit", 13, TEXT2, true));
        card.addView(line);

        card.setOnClickListener(v -> editTailscale(host));
        return card;
    }

    private void editTailscale(String current) {
        EditText input = new EditText(this);
        input.setSingleLine(true);
        input.setHint("100.x.y.z or mac-name.tailnet.ts.net");
        input.setText(current == null ? "" : current);
        input.setTextColor(TEXT);
        input.setHintTextColor(TEXT3);
        FrameLayout box = new FrameLayout(this);
        box.setPadding(dp(20), dp(8), dp(20), 0);
        box.addView(input);

        new android.app.AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
                .setTitle("Computer's Tailscale address")
                .setMessage("In Batrón on your computer: … → Copy Tailscale address. Leave empty to learn it automatically.")
                .setView(box)
                .setPositiveButton("Save", (d, w) -> {
                    Reporter.setRemoteHost(getApplicationContext(), input.getText().toString());
                    render();
                    syncNow();
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    // MARK: - Which apps are using the Mac's power

    private void addMacApps(LinearLayout column, Lineup.MacPower power) {
        if (power.apps.isEmpty()) return;
        boolean open = Lineup.macAppsOpen(this);
        column.addView(macAppsHeader(power, open));
        if (open) column.addView(macAppsCard(power));
    }

    private View heavyCard(Lineup.MacPower power) {
        Lineup.MacHeavy heavy = power.heavy;
        List<String> parts = new ArrayList<>();
        if (heavy.onBattery && heavy.share >= 5) parts.add(heavy.share + "% of its drain");
        if (heavy.gpu >= 35) parts.add("GPU " + heavy.gpu + "%");
        if (parts.isEmpty()) parts.add("Using a lot of power");
        // Watts, or the graphics chip's busy share when processor watts are small.
        boolean watts = heavy.watts >= 1 || heavy.gpu < 5;
        return heavyView((heavy.onBattery ? "HEAVY DRAIN" : "HEAVY USE") + "  ·  " + power.macName.toUpperCase(),
                heavy.name, android.text.TextUtils.join("  ·  ", parts),
                watts ? Batteries.wattsText(heavy.watts).split(" ")[0] : String.valueOf(heavy.gpu),
                watts ? "W" : "% GPU", v -> {
                    Lineup.setMacAppsOpen(this, true);
                    render();
                });
    }

    /** The red alert card: who, what it's doing, and the big number. */
    private View heavyView(String title, String appName, String detail, String value, String unit,
                           View.OnClickListener onClick) {
        LinearLayout card = card(dp(14));
        card.setBackground(round(CARD, dp(14), 0x73FF453A));

        TextView titleView = text(title, 11, LOW, true);
        titleView.setLetterSpacing(0.08f);
        card.addView(titleView);

        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER_VERTICAL);
        line.setPadding(0, dp(10), 0, 0);

        LinearLayout names = vertical();
        TextView name = text(appName, 15, TEXT, true);
        name.setSingleLine(true);
        names.addView(name);
        TextView detailView = text(detail, 12, TEXT2, false);
        detailView.setSingleLine(true);
        names.addView(detailView);
        line.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

        SpannableStringBuilder big = new SpannableStringBuilder(value);
        big.setSpan(new ForegroundColorSpan(LOW), 0, big.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        int end = big.length();
        big.append(unit);
        big.setSpan(new AbsoluteSizeSpan(14, true), end, big.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        big.setSpan(new ForegroundColorSpan(TEXT2), end, big.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        TextView number = new TextView(this);
        number.setText(big);
        number.setTextSize(28);
        number.setTypeface(Typeface.create(Typeface.DEFAULT, 600, false));
        number.setFontFeatureSettings("tnum");
        number.setIncludeFontPadding(false);
        line.addView(number);
        card.addView(line);

        if (onClick != null) card.setOnClickListener(onClick);
        return card;
    }

    // MARK: - Which apps are using this device's battery

    /** This device's own heavy app (shown first) and its app list (folded), or the setup hint. */
    private View ownHeavyCard(AppUsage.Report usage) {
        AppUsage.Item heavy = usage.heavy;
        String where = Batteries.isTablet(this) ? "THIS TABLET" : "THIS PHONE";
        String detail = heavy.percent + "% of the battery since charge";
        return heavyView("HEAVY DRAIN  ·  " + where, heavy.name, detail,
                Batteries.wattsText(heavy.watts).split(" ")[0], "W", v -> {
                    Lineup.setUsageAppsOpen(this, true);
                    render();
                });
    }

    private void addOwnApps(LinearLayout column, AppUsage.Report usage) {
        if (usage.items.isEmpty()) return;
        boolean open = Lineup.usageAppsOpen(this);
        String where = Batteries.isTablet(this) ? "THIS TABLET" : "THIS PHONE";

        LinearLayout header = new LinearLayout(this);
        header.setOrientation(LinearLayout.HORIZONTAL);
        header.setGravity(Gravity.CENTER_VERTICAL);
        header.setPadding(dp(4), dp(18), dp(4), dp(8));
        TextView title = text("POWER BY APP  ·  " + where + (open ? "  ▾" : "  ▸"), 11, TEXT3, true);
        title.setLetterSpacing(0.08f);
        header.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        if (!open) {
            AppUsage.Item top = usage.items.get(0);
            header.addView(text(top.name + " · " + top.percent + "%", 11, TEXT3, false));
        }
        header.setOnClickListener(v -> {
            Lineup.setUsageAppsOpen(this, !open);
            render();
        });
        column.addView(header);
        if (!open) return;

        LinearLayout card = card(dp(14));
        for (int i = 0; i < usage.items.size(); i++) {
            AppUsage.Item item = usage.items.get(i);
            LinearLayout row = new LinearLayout(this);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(0, i == 0 ? 0 : dp(10), 0, 0);

            LinearLayout names = vertical();
            TextView name = text(item.name, 14, item.system ? TEXT2 : TEXT, true);
            name.setSingleLine(true);
            names.addView(name);
            if (item.watts >= 0.1) names.addView(text("now " + Batteries.wattsText(item.watts), 11, TEXT2, false));
            row.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            TextView share = text(item.percent < 1 ? "<1%" : item.percent + "%", 15,
                    usage.heavy != null && usage.heavy.uid == item.uid ? LOW : item.system ? TEXT2 : TEXT, true);
            share.setFontFeatureSettings("tnum");
            row.addView(share);
            card.addView(row);
        }
        TextView note = text("Android's own estimate of the battery each app has used since the last charge, "
                + "the same as Settings → Battery.", 10, TEXT3, false);
        note.setPadding(0, dp(12), 0, 0);
        card.addView(note);
        column.addView(card);
    }

    /** Shown only until the permission is granted: what to run, once. */
    private View usageSetupCard() {
        LinearLayout card = card(dp(14));
        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER_VERTICAL);
        LinearLayout names = vertical();
        names.addView(text("Which apps use the battery", 14, TEXT, true));
        TextView sub = text("Off. Tap to see how to turn it on.", 12, TEXT2, false);
        sub.setPadding(0, dp(2), 0, 0);
        names.addView(sub);
        line.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        line.addView(text("Set up", 13, TEXT2, true));
        card.addView(line);
        card.setOnClickListener(v -> showUsageSetup());
        return card;
    }

    private void showUsageSetup() {
        String commands = AppUsage.setupCommands(this);
        new android.app.AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
                .setTitle("Which apps use the battery")
                .setMessage("Android only shows other apps' battery use to an app it has been told to trust. "
                        + "Run these two lines once, on a computer with adb, with this device connected:\n\n"
                        + commands + "\n\nBatrón then runs one command, dumpsys batterystats --usage, and nothing else "
                        + "with them. To turn it off again, run the same lines with revoke instead of grant.")
                .setPositiveButton("Copy", (d, w) -> {
                    android.content.ClipboardManager clipboard = getSystemService(android.content.ClipboardManager.class);
                    if (clipboard != null) {
                        clipboard.setPrimaryClip(android.content.ClipData.newPlainText("adb commands", commands));
                    }
                })
                .setNegativeButton("Close", null)
                .show();
    }

    private View macAppsHeader(Lineup.MacPower power, boolean open) {
        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setGravity(Gravity.CENTER_VERTICAL);
        line.setPadding(dp(4), dp(18), dp(4), dp(8));
        TextView title = text("POWER BY APP  ·  " + power.macName.toUpperCase() + (open ? "  ▾" : "  ▸"), 11, TEXT3, true);
        title.setLetterSpacing(0.08f);
        line.addView(title, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        if (!open) {
            Lineup.MacApp top = power.apps.get(0);
            line.addView(text(top.name + " · " + Batteries.wattsText(top.watts), 11, TEXT3, false));
        }
        line.setOnClickListener(v -> {
            Lineup.setMacAppsOpen(this, !open);
            render();
        });
        return line;
    }

    private View macAppsCard(Lineup.MacPower power) {
        LinearLayout card = card(dp(14));
        for (int i = 0; i < power.apps.size(); i++) {
            Lineup.MacApp app = power.apps.get(i);
            LinearLayout row = new LinearLayout(this);
            row.setOrientation(LinearLayout.HORIZONTAL);
            row.setGravity(Gravity.CENTER_VERTICAL);
            row.setPadding(0, i == 0 ? 0 : dp(10), 0, 0);

            LinearLayout names = vertical();
            TextView name = text(app.name, 14, TEXT, true);
            name.setSingleLine(true);
            names.addView(name);
            if (app.gpu >= 15) {
                TextView gpu = text("GPU " + app.gpu + "%", 11, TEXT2, false);
                names.addView(gpu);
            }
            row.addView(names, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));

            TextView watts = text(app.watts < 0.1 ? "<0.1 W" : Batteries.wattsText(app.watts), 15,
                    app.watts >= 3 ? LOW : TEXT, true);
            watts.setFontFeatureSettings("tnum");
            row.addView(watts);
            card.addView(row);
        }
        TextView note = text("Processor energy macOS measures for each app, over the last few minutes.", 10, TEXT3, false);
        note.setPadding(0, dp(12), 0, 0);
        card.addView(note);
        return card;
    }

    private View warning(String title, String body) {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(14), dp(12), dp(14), dp(12));
        card.setBackground(round(0x14FFD60A, dp(12), 0x59FFD60A));
        card.addView(text(title, 14, STALE, true));
        TextView sub = text(body, 12, TEXT2, false);
        sub.setPadding(0, dp(2), 0, 0);
        card.addView(sub);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        params.bottomMargin = dp(10);
        card.setLayoutParams(params);
        return card;
    }

    private View hint(String title, String body) {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(dp(14), dp(14), dp(14), dp(14));
        card.setBackground(round(0, dp(12), BORDER));
        card.addView(text(title, 14, TEXT2, true));
        TextView sub = text(body, 12, TEXT3, false);
        sub.setPadding(0, dp(3), 0, 0);
        card.addView(sub);
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        params.bottomMargin = dp(8);
        card.setLayoutParams(params);
        return card;
    }

    /** A section title that opens a column sits flush with the top of the other column. */
    private View firstInColumn(LinearLayout column, View title) {
        if (wide && column.getChildCount() == 0) {
            title.setPadding(title.getPaddingLeft(), 0, title.getPaddingRight(), title.getPaddingBottom());
        }
        return title;
    }

    private View sectionTitle(String title, String trailing, int trailingColor) {
        LinearLayout line = new LinearLayout(this);
        line.setOrientation(LinearLayout.HORIZONTAL);
        line.setPadding(dp(4), dp(22), dp(4), dp(8));
        TextView left = text(title.toUpperCase(), 11, TEXT3, true);
        left.setLetterSpacing(0.08f);
        line.addView(left, new LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f));
        if (trailing != null) line.addView(text(trailing, 11, trailingColor, false));
        return line;
    }

    // MARK: - Building blocks

    private LinearLayout vertical() {
        LinearLayout list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        list.setClipChildren(false);
        return list;
    }

    private View glyph(String kind) {
        FrameLayout box = new FrameLayout(this);
        box.setBackground(round(GLYPH, dp(20), 0));
        ImageView glyph = new ImageView(this);
        glyph.setImageResource(Batteries.iconFor(kind));
        glyph.setColorFilter(TEXT);
        box.addView(glyph, new FrameLayout.LayoutParams(dp(18), dp(18), Gravity.CENTER));
        return box;
    }

    private int barColor(Lineup.Entry entry) {
        if (entry.stale) return TEXT3;
        if (entry.fullOnCharger()) return Lineup.Entry.FULL_ON_CHARGER;
        if (entry.fullOnBattery()) return Lineup.Entry.FULL_ON_BATTERY;
        return entry.charging ? CHARGING : entry.low() ? LOW : TEXT;
    }

    private LinearLayout card(int padding) {
        LinearLayout card = new LinearLayout(this);
        card.setOrientation(LinearLayout.VERTICAL);
        card.setPadding(padding, padding, padding, padding);
        card.setBackground(round(CARD, dp(14), BORDER));
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT);
        params.bottomMargin = dp(8);
        card.setLayoutParams(params);
        return card;
    }

    private View bar(int percent, int color, int height) {
        LinearLayout track = new LinearLayout(this);
        track.setOrientation(LinearLayout.HORIZONTAL);
        track.setBackground(round(TRACK, height, 0));
        track.setLayoutParams(new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, height));
        int clamped = Math.max(1, Math.min(100, percent));
        View fill = new View(this);
        fill.setBackground(round(color, height, 0));
        track.addView(fill, new LinearLayout.LayoutParams(0, height, clamped));
        if (clamped < 100) track.addView(new View(this), new LinearLayout.LayoutParams(0, height, 100 - clamped));
        return track;
    }

    /** "72" with a smaller, muted "%". Old readings are grey so they never read as live. */
    private TextView percentText(int percent, int sizeSp, boolean low, boolean stale) {
        SpannableStringBuilder s = new SpannableStringBuilder();
        s.append(String.valueOf(percent));
        int end = s.length();
        s.setSpan(new ForegroundColorSpan(stale ? TEXT2 : low ? LOW : TEXT), 0, end, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        s.append("%");
        s.setSpan(new AbsoluteSizeSpan(sizeSp / 2, true), end, s.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);
        s.setSpan(new ForegroundColorSpan(TEXT2), end, s.length(), Spanned.SPAN_EXCLUSIVE_EXCLUSIVE);

        TextView view = new TextView(this);
        view.setText(s);
        view.setTextSize(sizeSp);
        view.setTypeface(Typeface.create(Typeface.DEFAULT, 600, false));
        view.setFontFeatureSettings("tnum");
        view.setIncludeFontPadding(false);
        return view;
    }

    private TextView text(CharSequence value, int sizeSp, int color, boolean medium) {
        TextView view = new TextView(this);
        view.setText(value);
        view.setTextSize(sizeSp);
        view.setTextColor(color);
        view.setTypeface(Typeface.create(Typeface.DEFAULT, medium ? 500 : 400, false));
        return view;
    }

    private GradientDrawable round(int color, int radius, int strokeColor) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(color);
        d.setCornerRadius(radius);
        if (strokeColor != 0) d.setStroke(dp(1), strokeColor);
        return d;
    }

    private static String ago(long millis) {
        long seconds = (System.currentTimeMillis() - millis) / 1000;
        if (seconds < 60) return "just now";
        if (seconds < 3600) return (seconds / 60) + "m ago";
        if (seconds < 86400) return (seconds / 3600) + "h ago";
        return (seconds / 86400) + "d ago";
    }

    private int dp(int value) {
        return Math.round(value * getResources().getDisplayMetrics().density);
    }
}

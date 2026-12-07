package io.github.yzyfw6m92g_a11y.batty;

import android.content.Context;
import android.content.SharedPreferences;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorCompletionService;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Sends this phone's batteries to the Mac and stores the Mac's batteries from the reply.
 * The Mac is found over Bonjour/NSD (_batterybar._tcp) and its address is cached.
 */
final class Reporter {

    static final String PREFS = "batterybar";
    static final String KEY_HOST = "mac_host";
    static final String KEY_PORT = "mac_port";
    static final String KEY_LAST_SYNC = "last_sync";
    static final String KEY_MAC_STATUS = "mac_status";
    static final String KEY_LAST_ERROR = "last_error";
    /** The Mac's Tailscale address: learned automatically from the Mac, or typed in by hand. */
    static final String KEY_REMOTE_HOST = "remote_host";
    static final String KEY_REMOTE_MANUAL = "remote_manual";
    /** Public HTTPS address (Tailscale Funnel) and its secret, learned from the Mac. Works with the VPN off. */
    static final String KEY_INTERNET_URL = "internet_url";
    static final String KEY_INTERNET_TOKEN = "internet_token";
    /** "Wi‑Fi", "Tailscale" or "Internet": how the last successful sync got through. */
    static final String KEY_ROUTE = "last_route";
    private static final String KEY_DEVICE_ID = "device_id";
    private static final String KEY_LAST_SEARCH = "last_search";
    private static final long SEARCH_EVERY_MS = 30 * 60 * 1000L;

    static final int DEFAULT_PORT = 47821;
    static final String ROUTE_WIFI = "Wi‑Fi";
    static final String ROUTE_TAILSCALE = "Tailscale";
    static final String ROUTE_INTERNET = "Internet";

    private static final String SERVICE_TYPE = "_batterybar._tcp";
    private static final int TIMEOUT_MS = 2500;

    private Reporter() {}

    static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    /** Blocking. Call off the main thread. Returns true when the Mac received the report. */
    static boolean send(Context context) {
        return send(context, false);
    }

    /**
     * A report that got through redraws the widgets itself (see {@link #post}). One that didn't
     * still redraws them: the rows that haven't been heard from for a while must show as dimmed,
     * and nothing else would tell the widget that time has passed.
     */
    static synchronized boolean send(Context context, boolean userAsked) {
        boolean sent = false;
        try {
            sent = sendNow(context, userAsked);
            return sent;
        } finally {
            if (!sent) {
                try {
                    BatteryWidget.updateAll(context);
                } catch (RuntimeException e) {
                    android.util.Log.w("BatronWidget", "couldn't redraw after a failed report", e);
                }
            }
        }
    }

    /**
     * Cheapest route first, so a normal report is one small request:
     * 1. The addresses that worked before (home Wi‑Fi, Tailscale), only where they can work.
     * 2. A fresh search of the current Wi‑Fi. It keeps the Wi‑Fi radio busy for seconds, so it
     *    runs only when step 1 failed, and at most every 30 min unless the user asked.
     * 3. The public Funnel address (HTTPS over the internet).
     */
    private static boolean sendNow(Context context, boolean userAsked) {
        SharedPreferences prefs = prefs(context);
        final String report;
        try {
            report = buildReport(context).toString();
        } catch (Exception e) {
            android.util.Log.w("BatronUsage", "couldn't build the report", e);
            prefs.edit().putString(KEY_LAST_ERROR, "Couldn't read batteries").apply();
            return false;
        }

        final String lanHost = prefs.getString(KEY_HOST, null);
        final int lanPort = prefs.getInt(KEY_PORT, DEFAULT_PORT);
        final String remoteHost = prefs.getString(KEY_REMOTE_HOST, null);
        final String internetUrl = prefs.getString(KEY_INTERNET_URL, null);
        final String internetToken = prefs.getString(KEY_INTERNET_TOKEN, null);
        final boolean wifi = onWifi(context);
        final boolean vpn = vpnOn(context);

        // 1. Known private routes, side by side.
        java.util.List<java.util.concurrent.Callable<Boolean>> known = new java.util.ArrayList<>();
        if (lanHost != null && wifi) known.add(() -> post(context, base(lanHost, lanPort), null, report, ROUTE_WIFI));
        if (remoteHost != null && vpn) known.add(() -> post(context, base(remoteHost, DEFAULT_PORT), null, report, ROUTE_TAILSCALE));
        if (anySucceeds(known)) {
            if (lanHost != null && wifi) WirelessDebugging.keepOnIfMacOnWifi(context, base(lanHost, lanPort));
            return true;
        }

        // 2. Look for the Mac on this Wi‑Fi.
        long now = System.currentTimeMillis();
        boolean searchDue = lanHost == null || now - prefs.getLong(KEY_LAST_SEARCH, 0) > SEARCH_EVERY_MS;
        if (wifi && (userAsked || searchDue)) {
            prefs.edit().putLong(KEY_LAST_SEARCH, now).apply();
            InetAddress[] address = new InetAddress[1];
            int[] foundPort = new int[1];
            if (discover(context, address, foundPort)) {
                String foundHost = hostString(address[0]);
                if (!(foundHost.equals(lanHost) && foundPort[0] == lanPort)) {
                    prefs.edit().putString(KEY_HOST, foundHost).putInt(KEY_PORT, foundPort[0]).apply();
                    if (post(context, base(foundHost, foundPort[0]), null, report, ROUTE_WIFI)) return true;
                }
            }
        }

        // 3. Over the internet.
        if (internetUrl != null && internetToken != null
                && post(context, internetUrl, internetToken, report, ROUTE_INTERNET)) return true;

        String error;
        if (remoteHost == null && internetUrl == null) {
            error = "Computer not found. Same Wi‑Fi, or add its Tailscale address below";
        } else if (internetUrl == null && !vpn) {
            error = "Can't reach your computer: Tailscale is off on this device";
        } else {
            error = "Can't reach your computer. It may be asleep or offline";
        }
        prefs.edit().putString(KEY_LAST_ERROR, error).apply();
        return false;
    }

    private static boolean anySucceeds(java.util.List<java.util.concurrent.Callable<Boolean>> attempts) {
        if (attempts.isEmpty()) return false;
        ExecutorService pool = Executors.newFixedThreadPool(attempts.size());
        ExecutorCompletionService<Boolean> race = new ExecutorCompletionService<>(pool);
        for (java.util.concurrent.Callable<Boolean> attempt : attempts) race.submit(attempt);
        try {
            for (int i = 0; i < attempts.size(); i++) {
                Future<Boolean> done = race.poll(6, TimeUnit.SECONDS);
                if (done == null) break;
                if (Boolean.TRUE.equals(done.get())) return true;
            }
        } catch (Exception ignored) {
            // treated as failed
        } finally {
            pool.shutdownNow();
        }
        return false;
    }

    static boolean onWifi(Context context) {
        android.net.ConnectivityManager cm = context.getSystemService(android.net.ConnectivityManager.class);
        if (cm == null) return false;
        for (android.net.Network network : cm.getAllNetworks()) {
            android.net.NetworkCapabilities caps = cm.getNetworkCapabilities(network);
            if (caps != null && (caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI)
                    || caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_ETHERNET))) return true;
        }
        return false;
    }

    /**
     * Where the live connection should wait: whichever route reached the Mac last.
     * Returns {base URL, token or null}.
     */
    static String[] liveEndpoint(Context context) {
        SharedPreferences prefs = prefs(context);
        String lan = prefs.getString(KEY_HOST, null);
        String remote = prefs.getString(KEY_REMOTE_HOST, null);
        String route = prefs.getString(KEY_ROUTE, null);
        // Not over the internet route: holding an HTTPS connection open through a relay costs
        // battery. Away from home without Tailscale, the 15‑minute reports carry it.
        if (ROUTE_INTERNET.equals(route)) return null;
        if (ROUTE_TAILSCALE.equals(route) && remote != null) return new String[]{base(remote, DEFAULT_PORT), null};
        if (lan != null) return new String[]{base(lan, prefs.getInt(KEY_PORT, DEFAULT_PORT)), null};
        if (remote != null) return new String[]{base(remote, DEFAULT_PORT), null};
        return null;
    }

    private static String base(String host, int port) {
        return "http://" + host + ":" + port;
    }

    /** True when any VPN (Tailscale) is up on this device. */
    static boolean vpnOn(Context context) {
        android.net.ConnectivityManager cm = context.getSystemService(android.net.ConnectivityManager.class);
        if (cm == null) return false;
        for (android.net.Network network : cm.getAllNetworks()) {
            android.net.NetworkCapabilities caps = cm.getNetworkCapabilities(network);
            if (caps != null && caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)) return true;
        }
        return false;
    }

    /** Saves the address the user typed. Empty clears it (and lets the Mac fill it in again). */
    static void setRemoteHost(Context context, String host) {
        String trimmed = host == null ? "" : host.trim();
        SharedPreferences.Editor editor = prefs(context).edit();
        if (trimmed.isEmpty()) {
            editor.remove(KEY_REMOTE_HOST).putBoolean(KEY_REMOTE_MANUAL, false);
        } else {
            editor.putString(KEY_REMOTE_HOST, trimmed).putBoolean(KEY_REMOTE_MANUAL, true);
        }
        editor.apply();
    }

    private static JSONObject buildReport(Context context) throws Exception {
        Batteries.Reading phone = Batteries.phone(context);
        JSONArray accessories = new JSONArray();
        for (Batteries.Reading reading : Batteries.accessories(context)) {
            accessories.put(new JSONObject().put("name", reading.name).put("battery", reading.percent));
        }
        JSONObject report = new JSONObject()
                .put("deviceId", deviceId(context))
                .put("deviceName", phone.name)
                .put("kind", phone.kind)
                .put("battery", phone.percent)
                .put("charging", phone.charging)
                .put("watts", phone.watts > 0 ? Math.round(phone.watts * 10) / 10.0 : JSONObject.NULL)
                .put("accessories", accessories);

        // Which apps are using this device's battery, if Android lets us see (AppUsage). Whatever goes
        // wrong in there, the battery report itself must still go out.
        try {
            AppUsage.Report usage = AppUsage.refresh(context, false);
            if (usage.status == AppUsage.Status.OK) {
                JSONArray apps = new JSONArray();
                for (AppUsage.Item item : usage.items) {
                    if (item.system) continue;
                    apps.put(usageJson(item));
                    if (apps.length() == 5) break;
                }
                report.put("apps", apps);
                if (usage.heavy != null) report.put("heavy", usageJson(usage.heavy));
            }
        } catch (Exception | LinkageError e) {
            android.util.Log.w("BatronUsage", "left app usage out of the report", e);
        }
        return report;
    }

    private static JSONObject usageJson(AppUsage.Item item) throws Exception {
        return new JSONObject().put("name", item.name).put("percent", item.percent)
                .put("mah", Math.round(item.mah * 10) / 10.0)
                .put("watts", Math.round(item.watts * 10) / 10.0);
    }

    private static boolean post(Context context, String base, String token, String body, String route) {
        HttpURLConnection connection = null;
        try {
            URL url = new URL(base + "/report");
            connection = (HttpURLConnection) url.openConnection();
            // The internet route goes through Tailscale's relay over HTTPS: allow it a little longer.
            int timeout = token != null ? 8000 : TIMEOUT_MS;
            connection.setConnectTimeout(timeout);
            connection.setReadTimeout(timeout);
            if (token != null) connection.setRequestProperty("Authorization", "Bearer " + token);
            connection.setRequestMethod("POST");
            connection.setDoOutput(true);
            connection.setRequestProperty("Content-Type", "application/json");
            byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
            connection.setFixedLengthStreamingMode(bytes.length);
            try (OutputStream out = connection.getOutputStream()) {
                out.write(bytes);
            }
            if (connection.getResponseCode() != 200) return false;

            String reply = readAll(connection.getInputStream());
            JSONObject status = new JSONObject(reply);
            SharedPreferences prefs = prefs(context);
            SharedPreferences.Editor editor = prefs.edit()
                    .putString(KEY_MAC_STATUS, reply)
                    .putLong(KEY_LAST_SYNC, System.currentTimeMillis())
                    .putString(KEY_ROUTE, route)
                    .remove(KEY_LAST_ERROR);

            // Learn the Mac's Tailscale address while we can reach it, so later syncs
            // work from any network. A hand-typed address is never overwritten.
            String tailscaleIP = status.isNull("tailscaleIP") ? null : status.optString("tailscaleIP", null);
            if (tailscaleIP != null && !tailscaleIP.isEmpty() && !prefs.getBoolean(KEY_REMOTE_MANUAL, false)) {
                editor.putString(KEY_REMOTE_HOST, tailscaleIP);
            }
            // Learn the public Funnel route. The Mac only includes it over Tailscale, so a reply
            // without it (home Wi‑Fi, or the Funnel route itself) keeps what we have.
            String internetUrl = status.isNull("remoteURL") ? null : status.optString("remoteURL", null);
            String internetToken = status.isNull("remoteToken") ? null : status.optString("remoteToken", null);
            if (internetUrl != null && !internetUrl.isEmpty() && internetToken != null && !internetToken.isEmpty()) {
                editor.putString(KEY_INTERNET_URL, internetUrl).putString(KEY_INTERNET_TOKEN, internetToken);
            }
            editor.apply();
            BatteryWidget.updateAll(context);
            LiveSyncService.routeWorks();
            // Same Wi‑Fi as the Mac: keep Wireless debugging on, so the Mac can install builds.
            if (ROUTE_WIFI.equals(route)) WirelessDebugging.keepOn(context);
            // A newer Batron on offer from the Mac: fetched over this same route.
            Updater.offer(context, status, base, token);
            return true;
        } catch (Exception e) {
            return false;
        } finally {
            if (connection != null) connection.disconnect();
        }
    }

    @SuppressWarnings("deprecation")
    private static boolean discover(Context context, InetAddress[] outAddress, int[] outPort) {
        NsdManager nsd = context.getSystemService(NsdManager.class);
        if (nsd == null) return false;

        WifiManager wifi = context.getApplicationContext().getSystemService(WifiManager.class);
        WifiManager.MulticastLock lock = wifi != null ? wifi.createMulticastLock("batterybar") : null;
        if (lock != null) {
            lock.setReferenceCounted(false);
            lock.acquire();
        }

        CountDownLatch done = new CountDownLatch(1);
        AtomicReference<NsdServiceInfo> resolved = new AtomicReference<>();
        AtomicBoolean resolving = new AtomicBoolean(false);

        NsdManager.DiscoveryListener listener = new NsdManager.DiscoveryListener() {
            @Override public void onServiceFound(NsdServiceInfo info) {
                if (!info.getServiceType().contains(SERVICE_TYPE)) return;
                if (!resolving.compareAndSet(false, true)) return;
                nsd.resolveService(info, new NsdManager.ResolveListener() {
                    @Override public void onServiceResolved(NsdServiceInfo service) {
                        resolved.set(service);
                        done.countDown();
                    }
                    @Override public void onResolveFailed(NsdServiceInfo service, int errorCode) {
                        resolving.set(false);
                    }
                });
            }
            @Override public void onStartDiscoveryFailed(String type, int errorCode) { done.countDown(); }
            @Override public void onStopDiscoveryFailed(String type, int errorCode) {}
            @Override public void onDiscoveryStarted(String type) {}
            @Override public void onDiscoveryStopped(String type) {}
            @Override public void onServiceLost(NsdServiceInfo info) {}
        };

        try {
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener);
            done.await(TIMEOUT_MS, TimeUnit.MILLISECONDS);
        } catch (Exception ignored) {
            // fall through
        } finally {
            try { nsd.stopServiceDiscovery(listener); } catch (Exception ignored) {}
            if (lock != null) lock.release();
        }

        NsdServiceInfo service = resolved.get();
        if (service == null || service.getHost() == null) return false;
        outAddress[0] = service.getHost();
        outPort[0] = service.getPort();
        return true;
    }

    private static String hostString(InetAddress address) {
        String text = address.getHostAddress();
        if (address instanceof Inet6Address) return "[" + text.replace("%", "%25") + "]";
        return text;
    }

    static String deviceId(Context context) {
        SharedPreferences prefs = prefs(context);
        String id = prefs.getString(KEY_DEVICE_ID, null);
        if (id == null) {
            id = UUID.randomUUID().toString();
            prefs.edit().putString(KEY_DEVICE_ID, id).apply();
        }
        return id;
    }

    private static String readAll(InputStream in) throws Exception {
        try (InputStream input = in; ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buffer = new byte[4096];
            int n;
            while ((n = input.read(buffer)) > 0) out.write(buffer, 0, n);
            return out.toString(StandardCharsets.UTF_8.name());
        }
    }
}

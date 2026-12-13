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
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorCompletionService;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;

/**
 * Sends this phone's batteries to every computer running Batrón (the Mac app, the Windows app)
 * and stores the main computer's batteries from its reply.
 *
 * Each computer is found over Bonjour/NSD (_batterybar._tcp) on the same Wi‑Fi, and learns its
 * Tailscale address from its reply, so it is reached over Tailscale away from that Wi‑Fi too.
 * The "main" computer is the one whose batteries the app and widget show: a Mac when there is
 * one (it also offers updates and the internet route), otherwise the first computer found.
 */
final class Reporter {

    static final String PREFS = "batterybar";
    /** The main computer's Wi‑Fi address (kept in step with its entry in {@link #KEY_COMPUTERS}). */
    static final String KEY_HOST = "mac_host";
    static final String KEY_PORT = "mac_port";
    static final String KEY_LAST_SYNC = "last_sync";
    static final String KEY_MAC_STATUS = "mac_status";
    static final String KEY_LAST_ERROR = "last_error";
    /** The main computer's Tailscale address: learned automatically, or typed in by hand. */
    static final String KEY_REMOTE_HOST = "remote_host";
    static final String KEY_REMOTE_MANUAL = "remote_manual";
    /** Public HTTPS address (Tailscale Funnel) and its secret, learned from the Mac. Works with the VPN off. */
    static final String KEY_INTERNET_URL = "internet_url";
    static final String KEY_INTERNET_TOKEN = "internet_token";
    /** "Wi‑Fi", "Tailscale" or "Internet": how the last successful sync with the main computer got through. */
    static final String KEY_ROUTE = "last_route";
    /** Every computer this phone reports to: JSON [{name, lan, port, ts, mac}]. */
    static final String KEY_COMPUTERS = "computers";
    /** The name ("macName") of the main computer. */
    static final String KEY_PRIMARY = "primary_computer";
    private static final String KEY_DEVICE_ID = "device_id";
    private static final String KEY_LAST_SEARCH = "last_search";
    /** A computer that didn't answer is looked for again on the Wi‑Fi at most this often. */
    private static final long SEARCH_EVERY_MS = 30 * 60 * 1000L;
    /** Looks for computers that are new on the Wi‑Fi this often, even when all known ones answer. */
    private static final long NEW_COMPUTER_SEARCH_MS = 6 * 60 * 60 * 1000L;

    static final int DEFAULT_PORT = 47821;
    static final String ROUTE_WIFI = "Wi‑Fi";
    static final String ROUTE_TAILSCALE = "Tailscale";
    static final String ROUTE_INTERNET = "Internet";

    private static final String SERVICE_TYPE = "_batterybar._tcp";
    private static final int TIMEOUT_MS = 2500;
    private static final int SEARCH_MS = 3000;

    private Reporter() {}

    static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    /** Blocking. Call off the main thread. Returns true when a computer received the report. */
    static boolean send(Context context) {
        return send(context, false);
    }

    /**
     * A report that got through redraws the widgets itself (see {@link #learn}). One that didn't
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

    // MARK: - Computers

    /** One computer the phone reports to. */
    static final class Computer {
        String name = "";
        String lan;
        int port = DEFAULT_PORT;
        String ts;
        boolean mac;

        JSONObject toJson() throws Exception {
            JSONObject o = new JSONObject().put("name", name).put("port", port).put("mac", mac);
            if (lan != null) o.put("lan", lan);
            if (ts != null) o.put("ts", ts);
            return o;
        }

        static Computer fromJson(JSONObject o) {
            Computer c = new Computer();
            c.name = o.optString("name", "");
            c.lan = o.isNull("lan") ? null : o.optString("lan", null);
            c.port = o.optInt("port", DEFAULT_PORT);
            c.ts = o.isNull("ts") ? null : o.optString("ts", null);
            c.mac = o.optBoolean("mac", false);
            return c;
        }
    }

    /**
     * The saved computers. A phone from before this list existed has one computer in the old
     * single-computer keys: it becomes an unnamed entry, named by its first reply.
     */
    static List<Computer> loadComputers(SharedPreferences prefs) {
        List<Computer> list = new ArrayList<>();
        String raw = prefs.getString(KEY_COMPUTERS, null);
        if (raw != null) {
            try {
                JSONArray array = new JSONArray(raw);
                for (int i = 0; i < array.length(); i++) list.add(Computer.fromJson(array.getJSONObject(i)));
            } catch (Exception ignored) {
                list.clear();
            }
        }
        String lan = prefs.getString(KEY_HOST, null);
        String remote = prefs.getString(KEY_REMOTE_HOST, null);
        if (list.isEmpty() && (lan != null || remote != null)) {
            Computer seed = new Computer();
            seed.lan = lan;
            seed.port = prefs.getInt(KEY_PORT, DEFAULT_PORT);
            seed.ts = remote;
            list.add(seed);
        } else if (remote != null && prefs.getBoolean(KEY_REMOTE_MANUAL, false) && find(list, null, remote) == null) {
            // A hand-typed address no computer has yet: tried as a computer of its own.
            Computer typed = new Computer();
            typed.ts = remote;
            list.add(typed);
        }
        return list;
    }

    private static void saveComputers(SharedPreferences.Editor editor, List<Computer> list) {
        JSONArray array = new JSONArray();
        try {
            for (Computer c : list) array.put(c.toJson());
        } catch (Exception ignored) {
            return;
        }
        editor.putString(KEY_COMPUTERS, array.toString());
    }

    /** The entry with this name, or else an unnamed entry at this address. */
    private static Computer find(List<Computer> list, String name, String host) {
        if (name != null && !name.isEmpty()) {
            for (Computer c : list) if (name.equals(c.name)) return c;
        }
        if (host != null) {
            for (Computer c : list) {
                if ((name == null || c.name.isEmpty()) && (host.equals(c.lan) || host.equals(c.ts))) return c;
            }
        }
        return null;
    }

    // MARK: - Sending

    /**
     * Cheapest route first, so a normal report is one small request per computer:
     * 1. Every known computer, at the addresses that worked before (Wi‑Fi, Tailscale), only
     *    where they can work, all side by side.
     * 2. A fresh search of the current Wi‑Fi. It keeps the Wi‑Fi radio busy for seconds, so it
     *    runs when a computer didn't answer (at most every 30 min), every 6 h to find new
     *    computers, or when the user asked.
     * 3. The Mac's public Funnel address (HTTPS over the internet), when no Mac answered.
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

        final String internetUrl = prefs.getString(KEY_INTERNET_URL, null);
        final String internetToken = prefs.getString(KEY_INTERNET_TOKEN, null);
        final boolean wifi = onWifi(context);
        final boolean vpn = vpnOn(context);
        final Round round = new Round();

        // 1. Known computers, side by side; each tries its Wi‑Fi and Tailscale addresses at once.
        List<Computer> computers = loadComputers(prefs);
        List<Callable<Boolean>> perComputer = new ArrayList<>();
        boolean anyMissable = false;
        for (Computer c : computers) {
            List<Callable<Boolean>> routes = new ArrayList<>();
            if (c.lan != null && wifi) routes.add(() -> post(context, c.lan, c.port, null, null, report, ROUTE_WIFI, round));
            if (c.ts != null && vpn) routes.add(() -> post(context, c.ts, DEFAULT_PORT, null, null, report, ROUTE_TAILSCALE, round));
            if (routes.isEmpty()) continue;
            perComputer.add(() -> anySucceeds(routes));
        }
        List<Boolean> results = allOf(perComputer);
        for (Boolean ok : results) if (!Boolean.TRUE.equals(ok)) anyMissable = true;

        // 2. Look for computers on this Wi‑Fi.
        long now = System.currentTimeMillis();
        long lastSearch = prefs.getLong(KEY_LAST_SEARCH, 0);
        boolean searchDue = computers.isEmpty() || round.reached.isEmpty()
                || (anyMissable && now - lastSearch > SEARCH_EVERY_MS)
                || now - lastSearch > NEW_COMPUTER_SEARCH_MS;
        if (wifi && (userAsked || searchDue)) {
            prefs.edit().putLong(KEY_LAST_SEARCH, now).apply();
            List<Callable<Boolean>> found = new ArrayList<>();
            for (NsdServiceInfo service : discoverAll(context)) {
                if (service.getHost() == null) continue;
                String host = hostString(service.getHost());
                int port = service.getPort();
                if (round.hosts.contains(host)) continue;
                found.add(() -> post(context, host, port, null, null, report, ROUTE_WIFI, round));
            }
            allOf(found);
        }

        // 3. Over the internet, to the Mac whose Funnel address we learned.
        if (!round.reachedMac && internetUrl != null && internetToken != null) {
            post(context, null, 0, internetUrl, internetToken, report, ROUTE_INTERNET, round);
        }

        if (!round.reached.isEmpty()) {
            if (round.reachedPrimary) {
                String lan = prefs.getString(KEY_HOST, null);
                if (lan != null && wifi && ROUTE_WIFI.equals(prefs.getString(KEY_ROUTE, null))) {
                    WirelessDebugging.keepOnIfMacOnWifi(context, base(lan, prefs.getInt(KEY_PORT, DEFAULT_PORT)));
                }
            }
            return true;
        }

        String remoteHost = prefs.getString(KEY_REMOTE_HOST, null);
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

    /** What one report reached. */
    private static final class Round {
        final Set<String> reached = ConcurrentHashMap.newKeySet();
        final Set<String> hosts = ConcurrentHashMap.newKeySet();
        volatile boolean reachedMac;
        volatile boolean reachedPrimary;
    }

    private static boolean anySucceeds(List<Callable<Boolean>> attempts) {
        if (attempts.isEmpty()) return false;
        if (attempts.size() == 1) {
            try {
                return Boolean.TRUE.equals(attempts.get(0).call());
            } catch (Exception e) {
                return false;
            }
        }
        ExecutorService pool = Executors.newFixedThreadPool(attempts.size());
        ExecutorCompletionService<Boolean> race = new ExecutorCompletionService<>(pool);
        for (Callable<Boolean> attempt : attempts) race.submit(attempt);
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

    /** Runs every task side by side and waits for all of them (each gets at most 7 s). */
    private static List<Boolean> allOf(List<Callable<Boolean>> tasks) {
        List<Boolean> results = new ArrayList<>();
        if (tasks.isEmpty()) return results;
        ExecutorService pool = Executors.newFixedThreadPool(Math.min(tasks.size(), 6));
        try {
            List<Future<Boolean>> futures = new ArrayList<>();
            for (Callable<Boolean> task : tasks) futures.add(pool.submit(task));
            long deadline = System.currentTimeMillis() + 7000;
            for (Future<Boolean> f : futures) {
                try {
                    long left = Math.max(1, deadline - System.currentTimeMillis());
                    results.add(f.get(left, TimeUnit.MILLISECONDS));
                } catch (Exception e) {
                    results.add(false);
                }
            }
        } finally {
            pool.shutdownNow();
        }
        return results;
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
     * Where the live connection should wait: whichever route reached the main computer last.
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

    /** Saves the address the user typed. Empty clears it (and lets the computer fill it in again). */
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

    /**
     * POSTs the report to one computer: at host:port over Wi‑Fi or Tailscale, or at the Funnel
     * URL with its token. Returns true when it answered.
     */
    private static boolean post(Context context, String host, int port, String url, String token,
                                String body, String route, Round round) {
        String base = url != null ? url : base(host, port);
        HttpURLConnection connection = null;
        try {
            connection = (HttpURLConnection) new URL(base + "/report").openConnection();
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
            learn(context, new JSONObject(reply), reply, host, port, base, token, route, round);
            return true;
        } catch (Exception e) {
            return false;
        } finally {
            if (connection != null) connection.disconnect();
        }
    }

    /**
     * True when the computer that sent this status is a Mac: the Mac app lists its own battery
     * as kind "mac" under its own name (a PC showing a Mac's battery lists it under the Mac's name).
     */
    private static boolean isMac(JSONObject status) {
        String self = status.optString("macName", "");
        JSONArray devices = status.optJSONArray("devices");
        if (devices != null) {
            for (int i = 0; i < devices.length(); i++) {
                JSONObject d = devices.optJSONObject(i);
                if (d != null && "mac".equals(d.optString("kind")) && self.equals(d.optString("name"))) return true;
            }
        }
        return status.has("android");
    }

    /**
     * Files a computer's reply: its entry in the list (name, the address that worked, its
     * Tailscale address), and, for the main computer, its batteries and routes as before.
     */
    private static synchronized void learn(Context context, JSONObject status, String reply, String host, int port,
                                           String base, String token, String route, Round round) {
        SharedPreferences prefs = prefs(context);
        String name = status.optString("macName", "");
        if (name.isEmpty()) name = host != null ? host : base;
        boolean mac = isMac(status);
        String tailscaleIP = status.isNull("tailscaleIP") ? null : status.optString("tailscaleIP", null);
        if (tailscaleIP != null && tailscaleIP.isEmpty()) tailscaleIP = null;

        List<Computer> computers = loadComputers(prefs);
        Computer entry = find(computers, name, host);
        if (entry == null) entry = find(computers, null, host);
        if (entry == null) {
            entry = new Computer();
            computers.add(entry);
        }
        // The same computer under its old unnamed entry and a new named one: keep one.
        for (int i = computers.size() - 1; i >= 0; i--) {
            Computer other = computers.get(i);
            if (other != entry && (name.equals(other.name)
                    || (other.name.isEmpty() && host != null && (host.equals(other.lan) || host.equals(other.ts))))) {
                if (entry.lan == null) entry.lan = other.lan;
                if (entry.ts == null) entry.ts = other.ts;
                computers.remove(i);
            }
        }
        entry.name = name;
        entry.mac = mac;
        if (ROUTE_WIFI.equals(route) && host != null) {
            entry.lan = host;
            entry.port = port;
        } else if (ROUTE_TAILSCALE.equals(route) && host != null) {
            entry.ts = host;
        }
        boolean manual = prefs.getBoolean(KEY_REMOTE_MANUAL, false);
        String typed = manual ? prefs.getString(KEY_REMOTE_HOST, null) : null;
        if (tailscaleIP != null && (typed == null || !typed.equals(entry.ts))) entry.ts = tailscaleIP;

        // The main computer: a Mac when there is one, otherwise the first one heard from.
        String primary = prefs.getString(KEY_PRIMARY, null);
        Computer primaryEntry = find(computers, primary, null);
        if (primary == null || primaryEntry == null || (mac && !primaryEntry.mac)) {
            primary = name;
            primaryEntry = entry;
        }
        boolean isPrimary = name.equals(primary);

        SharedPreferences.Editor editor = prefs.edit().remove(KEY_LAST_ERROR).putString(KEY_PRIMARY, primary);
        saveComputers(editor, computers);
        if (primaryEntry.lan != null) {
            editor.putString(KEY_HOST, primaryEntry.lan).putInt(KEY_PORT, primaryEntry.port);
        } else {
            editor.remove(KEY_HOST).remove(KEY_PORT);
        }
        if (!manual) {
            if (primaryEntry.ts != null) editor.putString(KEY_REMOTE_HOST, primaryEntry.ts);
            else editor.remove(KEY_REMOTE_HOST);
        }
        if (isPrimary) {
            editor.putString(KEY_MAC_STATUS, reply)
                    .putLong(KEY_LAST_SYNC, System.currentTimeMillis())
                    .putString(KEY_ROUTE, route);
            // Learn the public Funnel route. The Mac only includes it over Tailscale, so a reply
            // without it (home Wi‑Fi, or the Funnel route itself) keeps what we have.
            String internetUrl = status.isNull("remoteURL") ? null : status.optString("remoteURL", null);
            String internetToken = status.isNull("remoteToken") ? null : status.optString("remoteToken", null);
            if (internetUrl != null && !internetUrl.isEmpty() && internetToken != null && !internetToken.isEmpty()) {
                editor.putString(KEY_INTERNET_URL, internetUrl).putString(KEY_INTERNET_TOKEN, internetToken);
            }
        }
        editor.apply();

        round.reached.add(name);
        if (host != null) round.hosts.add(host);
        if (entry.lan != null) round.hosts.add(entry.lan);
        if (mac) round.reachedMac = true;
        if (isPrimary) round.reachedPrimary = true;

        if (isPrimary) {
            BatteryWidget.updateAll(context);
            LiveSyncService.routeWorks();
        }
        // Same Wi‑Fi as the Mac: keep Wireless debugging on, so the Mac can install builds.
        if (mac && ROUTE_WIFI.equals(route)) WirelessDebugging.keepOn(context);
        // A newer Batron on offer from the Mac: fetched over this same route.
        if (mac) Updater.offer(context, status, base, token);
    }

    /**
     * Every computer advertising _batterybar._tcp on this Wi‑Fi, found within a few seconds.
     * Services are resolved one at a time (older Android refuses a second resolve at once).
     */
    @SuppressWarnings("deprecation")
    private static List<NsdServiceInfo> discoverAll(Context context) {
        List<NsdServiceInfo> out = new ArrayList<>();
        NsdManager nsd = context.getSystemService(NsdManager.class);
        if (nsd == null) return out;

        WifiManager wifi = context.getApplicationContext().getSystemService(WifiManager.class);
        WifiManager.MulticastLock lock = wifi != null ? wifi.createMulticastLock("batterybar") : null;
        if (lock != null) {
            lock.setReferenceCounted(false);
            lock.acquire();
        }

        final Object guard = new Object();
        final ArrayDeque<NsdServiceInfo> queue = new ArrayDeque<>();
        final Set<String> seen = ConcurrentHashMap.newKeySet();
        final boolean[] resolving = {false};
        final CountDownLatch failed = new CountDownLatch(1);

        final Runnable[] resolveNext = new Runnable[1];
        resolveNext[0] = () -> {
            NsdServiceInfo next;
            synchronized (guard) {
                if (resolving[0] || queue.isEmpty()) return;
                next = queue.poll();
                resolving[0] = true;
            }
            try {
                nsd.resolveService(next, new NsdManager.ResolveListener() {
                    @Override public void onServiceResolved(NsdServiceInfo service) {
                        synchronized (guard) {
                            out.add(service);
                            resolving[0] = false;
                        }
                        resolveNext[0].run();
                    }
                    @Override public void onResolveFailed(NsdServiceInfo service, int errorCode) {
                        synchronized (guard) { resolving[0] = false; }
                        resolveNext[0].run();
                    }
                });
            } catch (Exception e) {
                synchronized (guard) { resolving[0] = false; }
            }
        };

        NsdManager.DiscoveryListener listener = new NsdManager.DiscoveryListener() {
            @Override public void onServiceFound(NsdServiceInfo info) {
                if (!info.getServiceType().contains(SERVICE_TYPE)) return;
                if (!seen.add(info.getServiceName())) return;
                synchronized (guard) { queue.add(info); }
                resolveNext[0].run();
            }
            @Override public void onStartDiscoveryFailed(String type, int errorCode) { failed.countDown(); }
            @Override public void onStopDiscoveryFailed(String type, int errorCode) {}
            @Override public void onDiscoveryStarted(String type) {}
            @Override public void onDiscoveryStopped(String type) {}
            @Override public void onServiceLost(NsdServiceInfo info) {}
        };

        try {
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener);
            failed.await(SEARCH_MS, TimeUnit.MILLISECONDS);
        } catch (Exception ignored) {
            // fall through
        } finally {
            try { nsd.stopServiceDiscovery(listener); } catch (Exception ignored) {}
            if (lock != null) lock.release();
        }
        synchronized (guard) {
            return new ArrayList<>(out);
        }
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

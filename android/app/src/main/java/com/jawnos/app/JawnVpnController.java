package com.jawnos.app;

import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.util.Log;

import androidx.core.content.ContextCompat;

import org.json.JSONArray;
import org.json.JSONObject;

/**
 * The house VPN's device state for the Android client (job 00001381, parent
 * 00001361, docs/home-vpn-engine.md §11).
 *
 * <p>The embedded Tailscale client's JawnTailnetController owns its join
 * (control URL, auth key, ExitNodeIP) and the Go backend's status; this is
 * the house-VPN counterpart. It keeps the same prefs contract shape (enabled,
 * autoconnect, key, status, attempts, next_retry_at) in its own store
 * ({@code jawn_vpn}) and the same status vocabulary, so the Network card and
 * the remote_control VPN button keep working unchanged through
 * {@link JawnVpnBridge}. Nothing here writes a status file or touches the
 * Tailscale client's state: that belongs to the embedded client, which stays
 * installed until the parity gate in docs/tailnet-parity.md is green.
 *
 * <p>The VpnService itself lives in {@link JawnVpnService}; the TUN is built
 * with {@link JawnVpnBuilder} and handed to the native client
 * ({@link JawnVpnNative}, libjawn_vpn_android.so). The address plan (this
 * device's house VPN address, the route prefix, the peers and the house
 * resolver) is stored as a JSON plan the roster join (job 00001382) writes;
 * the defaults below are what a phone has before that join.
 */
public class JawnVpnController {
    public static final String PREFS = "jawn_vpn";

    // The one status vocabulary, the same strings JawnTailnetController uses:
    // the dashboard, the manager's panels and the retry loop all read these,
    // so nothing may invent a new one: setStatus() records an unknown value as
    // "error" instead.
    public static final String OFF = "off";
    public static final String STARTING = "starting";
    public static final String CONNECTED = "connected";
    public static final String DISCONNECTED = "disconnected";
    public static final String NEEDS_APPROVAL = "needs_approval";
    public static final String NEEDS_KEY = "needs_key";
    public static final String NEEDS_SERVER = "needs_server";
    public static final String NO_NETWORK = "no_network";
    public static final String ERROR = "error";

    /** The status record's "backend" value: the house VPN client itself. */
    public static final String BACKEND = "jawn-vpn";

    // The plan a phone has before the roster join (job 00001382) replaces it
    // from the remote_machines row: the house VPN range the jawnos-vpnd tests
    // use (10.77.0.0/24) and the dedicated house DNS zone (docs/house-dns.md).
    public static final String DEFAULT_ADDRESS = "10.77.0.4";
    public static final int DEFAULT_ADDRESS_PREFIX = 32;
    public static final String DEFAULT_ROUTE = "10.77.0.0";
    public static final int DEFAULT_ROUTE_PREFIX = 24;
    public static final int MTU = 1280;
    public static final String SEARCH_DOMAIN = "house.internal";

    private static final String TAG = "JawnVpn";

    // The prefs contract inside "jawn_vpn". peers is a JSON array of the
    // roster plan: {ip, name, online, exit, id (64 hex chars), addr
    // (host:port), epoch, prefixes: ["a.b.c.d/len", ...]}. The plan is
    // device-local: the key (auth_key, a roster peer key once job 00001382
    // lands) is never written to a log or the APK.
    private static final String K_ENABLED = "enabled";
    private static final String K_AUTOCONNECT = "autoconnect";
    private static final String K_AUTH_KEY = "auth_key";
    private static final String K_STATUS = "status";
    private static final String K_LAST_OK_AT = "last_ok_at";
    private static final String K_ATTEMPTS = "attempts";
    private static final String K_NEXT_RETRY_AT = "next_retry_at";
    private static final String K_EXIT = "exit";
    private static final String K_PEERS = "peers";
    private static final String K_ADDRESS = "address";
    private static final String K_ROUTE = "route";
    private static final String K_DNS = "dns";
    private static final String K_GUEST = "guest";

    private JawnVpnController() {
    }

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE);
    }

    // ------------------------------------------------------------- the switches

    public static boolean isEnabled(Context context) {
        return prefs(context).getBoolean(K_ENABLED, false);
    }

    /** The person's on/off switch. Turning it off clears the retry budget: a
     *  tunnel they stopped must not look like a failure to recover from. */
    public static void setEnabled(Context context, boolean on) {
        SharedPreferences.Editor edit = prefs(context).edit().putBoolean(K_ENABLED, on);
        if (!on) edit.putInt(K_ATTEMPTS, 0).putLong(K_NEXT_RETRY_AT, 0L);
        edit.apply();
        if (!on) setStatus(context, OFF);
    }

    /** The self-healing switch. On by default: a dropped tunnel should come
     *  back without anyone opening the dashboard. */
    public static boolean isAutoconnect(Context context) {
        return prefs(context).getBoolean(K_AUTOCONNECT, true);
    }

    public static void setAutoconnect(Context context, boolean on) {
        prefs(context).edit().putBoolean(K_AUTOCONNECT, on).apply();
        // Turning it back on should not wait out a backoff set while it was off.
        if (on) setNextRetry(context, 0L);
    }

    /** Whether this device holds a key (a roster peer key once the join in
     *  job 00001382 lands; the pref is the same slot the Tailscale client
     *  keeps its auth key in, never in the tailnet state). */
    public static boolean hasKey(Context context) {
        String key = prefs(context).getString(K_AUTH_KEY, "");
        return key != null && !key.isEmpty();
    }

    /** Store a device-local key ("" clears it). The key never leaves this
     *  pref: not a log, not a status file. */
    public static void setKey(Context context, String key) {
        String value = key == null ? "" : key.trim();
        prefs(context).edit().putString(K_AUTH_KEY, value).commit();
        if (!value.isEmpty() && NEEDS_KEY.equals(getStatus(context))) {
            // A key just arrived, so the next attempt is worth making now.
            setNextRetry(context, 0L);
        }
    }

    // ------------------------------------------------------------- the plan

    public static String getAddress(Context context) {
        String value = prefs(context).getString(K_ADDRESS, DEFAULT_ADDRESS);
        return value == null || value.isEmpty() ? DEFAULT_ADDRESS : value;
    }

    /** Store this device's house VPN address from its roster row (the join,
     *  job 00001382). An empty value keeps the stored/default address. */
    public static void setAddress(Context context, String address) {
        if (address == null || address.trim().isEmpty()) return;
        prefs(context).edit().putString(K_ADDRESS, address.trim()).apply();
    }

    public static String getRoute(Context context) {
        String value = prefs(context).getString(K_ROUTE, DEFAULT_ROUTE);
        return value == null || value.isEmpty() ? DEFAULT_ROUTE : value;
    }

    /** The house resolver (docs/house-dns.md): the house VPN address of the
     *  machine that runs jawnos_dnsd (the hub/ks5 row - the same value the
     *  plan's hub peer carries), never this phone's own tunnel address. Empty
     *  until the roster join (job 00001382) fills it: an empty DNS adds no
     *  server to the TUN rather than pushing a dead resolver. */
    public static String getDnsServer(Context context) {
        String value = prefs(context).getString(K_DNS, "");
        return value == null ? "" : value;
    }

    /** A guest gets no DNS: the house resolver refuses non-roster clients,
     *  so the TUN adds no resolver for one (guests learn IPs out of band). */
    public static boolean isGuest(Context context) {
        return prefs(context).getBoolean(K_GUEST, false);
    }

    /** The exit node this device routes its default traffic through ("" = none). */
    public static String getExit(Context context) {
        String value = prefs(context).getString(K_EXIT, "");
        return value == null ? "" : value;
    }

    /** The peer plan the roster join writes: a JSON array of {ip, name,
     *  online, exit, id, addr, epoch, prefixes}. */
    public static String getPeersJson(Context context) {
        String value = prefs(context).getString(K_PEERS, "[]");
        return value == null || value.isEmpty() ? "[]" : value;
    }

    /** How many usable peer rows the plan carries (id and addr both set). */
    public static int peerCount(Context context) {
        try {
            JSONArray plan = new JSONArray(getPeersJson(context));
            int count = 0;
            for (int i = 0; i < plan.length(); i++) {
                JSONObject peer = plan.optJSONObject(i);
                if (peer == null) continue;
                if (peer.optString("id", "").isEmpty()) continue;
                if (peer.optString("addr", "").isEmpty()) continue;
                count++;
            }
            return count;
        } catch (Exception e) {
            return 0;
        }
    }

    /**
     * Store the roster plan the join (job 00001382) resolved: the peer list,
     * the house resolver and the route prefix. Each argument is optional
     * (null leaves the stored value alone); an unparseable peer list is
     * refused rather than stored, so the TUN never gets half a plan.
     */
    public static boolean setPlan(Context context, String peersJson, String dns, String route, boolean guest) {
        SharedPreferences.Editor edit = prefs(context).edit();
        if (peersJson != null) {
            try {
                JSONArray plan = new JSONArray(peersJson);
                for (int i = 0; i < plan.length(); i++) {
                    if (plan.optJSONObject(i) == null) return false;
                }
            } catch (Exception e) {
                return false;
            }
            edit.putString(K_PEERS, peersJson);
        }
        if (dns != null) edit.putString(K_DNS, dns);
        if (route != null && !route.isEmpty()) edit.putString(K_ROUTE, route);
        edit.putBoolean(K_GUEST, guest);
        edit.apply();
        return true;
    }

    // ------------------------------------------------------------- the status

    public static String getStatus(Context context) {
        String status = prefs(context).getString(K_STATUS, OFF);
        return isStatus(status) ? status : ERROR;
    }

    /** Record a status. The value must be one of the constants above; anything
     *  else is recorded as "error" so the panel never has to understand a
     *  private dialect. A "connected" record resets the retry budget. */
    public static void setStatus(Context context, String status) {
        String next = status;
        if (!isStatus(next)) {
            Log.w(TAG, "unknown vpn status ignored");
            next = ERROR;
        }
        SharedPreferences.Editor edit = prefs(context).edit().putString(K_STATUS, next);
        if (CONNECTED.equals(next)) {
            edit.putLong(K_LAST_OK_AT, System.currentTimeMillis());
            edit.putInt(K_ATTEMPTS, 0);
            edit.putLong(K_NEXT_RETRY_AT, 0L);
        }
        edit.apply();
    }

    public static boolean isStatus(String status) {
        return OFF.equals(status) || STARTING.equals(status) || CONNECTED.equals(status)
                || DISCONNECTED.equals(status) || NEEDS_APPROVAL.equals(status)
                || NEEDS_KEY.equals(status) || NEEDS_SERVER.equals(status)
                || NO_NETWORK.equals(status) || ERROR.equals(status);
    }

    public static long lastOkAt(Context context) {
        return prefs(context).getLong(K_LAST_OK_AT, 0L);
    }

    /** 0 means "no retry scheduled", so a caller may attempt immediately. */
    public static long nextRetryAt(Context context) {
        return prefs(context).getLong(K_NEXT_RETRY_AT, 0L);
    }

    public static void setNextRetry(Context context, long at) {
        prefs(context).edit().putLong(K_NEXT_RETRY_AT, at).apply();
    }

    /** Count one start attempt, so a log that keeps repeating is visible as a
     *  number rather than inferred from timestamps. */
    public static void noteAttempt(Context context) {
        SharedPreferences p = prefs(context);
        p.edit().putInt(K_ATTEMPTS, p.getInt(K_ATTEMPTS, 0) + 1).apply();
    }

    /** True only while the native client says it is running on a TUN fd. */
    public static boolean nativeRunning() {
        if (!JawnVpnNative.isLoaded()) return false;
        try {
            return new JSONObject(JawnVpnNative.status()).optBoolean("running", false);
        } catch (Exception e) {
            return false;
        }
    }

    public static String statusText(Context context) {
        return "JawnOS VPN \u2022 " + getStatus(context);
    }

    /** The health record, small on purpose and the same keys
     *  JawnTailnetController.buildStatusJson publishes. */
    private static String buildStatusJson(Context context) {
        SharedPreferences p = prefs(context);
        String state = p.getString(K_STATUS, OFF);
        if (!isStatus(state)) state = ERROR;
        boolean key = hasKey(context);
        // "connected" is only honest while the native client says it is
        // running; a stored status from a process that died is not.
        if (CONNECTED.equals(state) && !nativeRunning()) {
            state = key ? STARTING : NEEDS_KEY;
        }
        try {
            JSONObject o = new JSONObject();
            o.put("state", state);
            o.put("online", CONNECTED.equals(state));
            o.put("has_key", key);
            o.put("attempts", p.getInt(K_ATTEMPTS, 0));
            o.put("at", System.currentTimeMillis());
            o.put("backend", BACKEND);
            o.put("next_retry_at", p.getLong(K_NEXT_RETRY_AT, 0L));
            return o.toString();
        } catch (Exception e) {
            return "{\"state\":\"" + state + "\",\"online\":" + CONNECTED.equals(state)
                    + ",\"has_key\":" + key
                    + ",\"attempts\":" + p.getInt(K_ATTEMPTS, 0)
                    + ",\"at\":" + System.currentTimeMillis()
                    + ",\"backend\":\"" + BACKEND + "\",\"next_retry_at\":"
                    + p.getLong(K_NEXT_RETRY_AT, 0L) + "}";
        }
    }

    /** The tunnel's health for the WebView bridge: the same object
     *  JawnTailnetController.statusJson returns (state, online, has_key,
     *  attempts, at, backend, next_retry_at, available, exit, peers,
     *  haveNodeKey), so the Network card and the remote_control VPN button
     *  keep working without a shape change. */
    public static String statusJson(Context context) {
        // Until the parity gate (docs/tailnet-parity.md) the person may still
        // be on Tailscale: while the house VPN is not enabled, keep answering
        // from the embedded Tailscale client exactly as before.
        if (!isEnabled(context) && JawnTailnetController.isEnabled(context)) {
            return JawnTailnetController.statusJson(context);
        }
        JSONObject result;
        try {
            result = new JSONObject(buildStatusJson(context));
        } catch (Exception e) {
            result = new JSONObject();
        }
        boolean running = nativeRunning();
        boolean live = running || isEnabled(context);
        try {
            JSONArray peers = new JSONArray();
            if (live) {
                JSONArray plan = new JSONArray(getPeersJson(context));
                for (int i = 0; i < plan.length(); i++) {
                    JSONObject peer = plan.optJSONObject(i);
                    if (peer == null) continue;
                    String ip = peer.optString("ip", "");
                    if (ip.isEmpty()) continue;
                    JSONObject o = new JSONObject();
                    o.put("ip", ip);
                    o.put("name", peer.optString("name", ""));
                    o.put("online", peer.optBoolean("online", false));
                    o.put("exit", peer.optBoolean("exit", false));
                    peers.put(o);
                }
            }
            result.put("available", live);
            result.put("exit", live ? getExit(context) : "");
            result.put("peers", peers);
            result.put("haveNodeKey", hasKey(context));
            result.put("native", new JSONObject(JawnVpnNative.status()));
        } catch (Exception e) {
            Log.e(TAG, "vpn status failed: " + e.getMessage());
            try {
                result.put("available", false);
                result.put("exit", "");
                result.put("peers", new JSONArray());
                result.put("error", String.valueOf(e.getMessage()));
            } catch (Exception ignored) {
            }
        }
        return result.toString();
    }

    /** Choose an exit node ("" clears it) from the peer plan. The default
     *  route stays inside the tunnel; the house's own addresses are direct
     *  peers, so they keep answering while an exit node is set. */
    public static String setExitNode(Context context, String ip) {
        String target = ip == null ? "" : ip;
        try {
            if (!target.isEmpty() && !target.matches("[0-9a-fA-F:.]+")) {
                return result(false, target, "not a VPN address");
            }
            if (!target.isEmpty()) {
                boolean offered = false;
                JSONArray plan = new JSONArray(getPeersJson(context));
                for (int i = 0; i < plan.length(); i++) {
                    JSONObject peer = plan.optJSONObject(i);
                    if (peer != null && target.equals(peer.optString("ip", ""))
                            && peer.optBoolean("exit", false)) {
                        offered = true;
                        break;
                    }
                }
                if (!offered) return result(false, target, "that machine does not offer an exit node");
            }
            String before = getExit(context);
            if (!before.equals(target)) {
                prefs(context).edit().putString(K_EXIT, target).apply();
                // A live tunnel has to re-plan its default route; a stopped
                // one reads the pref on the next start.
                if (isEnabled(context) && nativeRunning()) {
                    JawnVpnService.requestRetry(context);
                }
            }
            return result(true, target, null);
        } catch (Exception e) {
            Log.e(TAG, "setting the exit node failed", e);
            return result(false, target, String.valueOf(e.getMessage()));
        }
    }

    private static String result(boolean ok, String exit, String error) {
        try {
            JSONObject o = new JSONObject();
            o.put("ok", ok);
            o.put("exit", exit == null ? "" : exit);
            if (error != null) o.put("error", error);
            return o.toString();
        } catch (Exception ignored) {
            return ok ? "{\"ok\":true}" : "{\"ok\":false}";
        }
    }

    // ------------------------------------------------------------- the service

    public static void startService(Context context) {
        Intent i = new Intent(context, JawnVpnService.class);
        i.setAction(JawnVpnService.ACTION_START);
        ContextCompat.startForegroundService(context, i);
    }

    /** Ask the service to check itself. Unlike startService this never tears a
     *  healthy tunnel down: the service resumes only what is not running, and
     *  stops itself when nothing is enabled. Safe to call on every process
     *  start (an update, a wake, a person opening the app). */
    public static void supervise(Context context) {
        Intent i = new Intent(context, JawnVpnService.class);
        i.setAction(JawnVpnService.ACTION_SUPERVISE);
        try {
            ContextCompat.startForegroundService(context, i);
        } catch (RuntimeException ignored) {
            // a background start can be refused; the next event retries
        }
    }

    public static void stopService(Context context) {
        Intent i = new Intent(context, JawnVpnService.class);
        i.setAction(JawnVpnService.ACTION_STOP);
        context.startService(i);
    }
}

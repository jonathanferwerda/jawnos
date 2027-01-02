package com.jawnos.app;

import android.app.AlarmManager;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.net.ConnectivityManager;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkRequest;
import android.net.VpnService;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.util.Log;

import androidx.core.app.NotificationCompat;
import androidx.core.content.ContextCompat;

import com.jawnos.R;

import org.json.JSONArray;
import org.json.JSONObject;

/**
 * The house VPN: the Android VpnService half of the jawnos-vpnd client
 * (job 00001381, parent 00001361, docs/home-vpn-engine.md §11).
 *
 * <p>Java establishes the TUN interface ({@link JawnVpnBuilder}: this device's
 * house VPN address, the house route prefix, the dedicated house resolver -
 * none for a guest - and the IPv4 family) and hands its fd to the native
 * client ({@link JawnVpnNative}, libjawn_vpn_android.so), which frames every
 * IP packet with the house j-vpn protocol and sends it to the peers over
 * direct UDP. This service is the same kind of supervisor JawnTailnetService
 * is for the embedded Tailscale client:
 *
 * <ul>
 *   <li>chase the tunnel only while it is enabled and autoconnect is on;</li>
 *   <li>leash every start: if the native client is not running after half a
 *       minute, the attempt is over and the retry ladder takes over;</li>
 *   <li>the ladder is 5s, 15s, 60s, 5m, 15m (capped) and resets on connected;</li>
 *   <li>the short rungs live in a Handler; the same retry is mirrored into an
 *       allow-while-idle alarm, because a Handler dies with the process and
 *       freezes in Doze.</li>
 * </ul>
 *
 * <p>libtailscale.aar and the JawnTailnet* classes stay installed until the
 * parity gate in docs/tailnet-parity.md is green.
 */
public class JawnVpnService extends VpnService {
    public static final String ACTION_START = "com.jawnos.app.VPN_START";
    public static final String ACTION_STOP = "com.jawnos.app.VPN_STOP";
    /** A nudge from outside (a wake broadcast, a process start): read the
     *  stored choices and the status, and only then start anything. */
    public static final String ACTION_SUPERVISE = "com.jawnos.app.VPN_SUPERVISE";
    /** The retry alarm's own action. It is kept separate from the nudges so an
     *  alarm armed under one build is never read as "start now" by another. */
    public static final String ACTION_RETRY = "com.jawnos.app.VPN_RETRY";

    private static final String CHANNEL = "jawn_vpn";
    private static final int NOTIF_ID = 0x4A51;
    private static final int RETRY_REQUEST = 0x4A52;
    private static final String TAG = "JawnVpnService";

    /** The retry ladder, in order: rung = attempts - 1, capped at the last. */
    private static final long[] BACKOFF_MS = {
            5_000L, 15_000L, 60_000L, 5 * 60_000L, 15 * 60_000L
    };
    /** How long a start may sit at "starting" before the attempt is over. */
    private static final long START_VERIFY_MS = 30_000L;
    /** A person has to act here (approve the device, paste a key). Retrying
     *  faster only wakes the radio; the status already says what is needed. */
    private static final long SLOW_RETRY_MS = 15 * 60_000L;
    /** No physical network: the network callback is the fast path back, this is
     *  the safety net for a phone that slept through the return. */
    private static final long NO_NETWORK_RETRY_MS = 60_000L;
    /** Android spaces allow-while-idle alarms at least this far apart, so the
     *  alarm is a floor under the ladder, never the whole schedule. */
    private static final long ALARM_FLOOR_MS = 15 * 60_000L;

    /** The supervisor's own memory, separate from the controller's prefs. */
    private static final String SUPERVISOR_PREFS = "jawn_vpn_supervisor";
    private static final String KEY_ATTEMPTS = "attempts";

    private ConnectivityManager connectivityManager;
    private ConnectivityManager.NetworkCallback networkCallback;
    private volatile Network underlying;
    private final Object restartLock = new Object();
    private volatile long lastNetworkAt = 0;
    private volatile boolean restartPending = false;

    // The supervisor. Decisions and scheduling run on the main looper; the
    // work that can block (the TUN setup and the native start) runs on its
    // own thread.
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final Runnable retry = this::retryNow;
    private final Runnable verify = this::verifyStart;
    private final Object attemptLock = new Object();
    private volatile boolean attemptRunning = false;
    private volatile boolean restartInFlight = false;
    /** When the current start's leash runs out, so a retry that fires
     *  mid-wait cannot stack a second start behind the first. */
    private volatile long leashUntil = 0;

    @Override
    public void onCreate() {
        super.onCreate();
        createChannel(CHANNEL, "JawnOS VPN", NotificationManager.IMPORTANCE_LOW);
        connectivityManager = (ConnectivityManager) getSystemService(CONNECTIVITY_SERVICE);
        underlying = JawnVpnNetwork.pick(connectivityManager);
        JawnVpnNetwork.set(connectivityManager, underlying);
        applyUnderlying();
        watchNetwork();
    }

    /** A long-lived local server has no dataSync budget: Android 15 cuts a
     *  dataSync foreground service off after roughly six hours a day and then
     *  crashes the whole app. specialUse is the type for a service of this
     *  shape (the manifest declares it). */
    private void startForegroundCompat(Notification n) {
        if (android.os.Build.VERSION.SDK_INT >= 34) {
            startForeground(NOTIF_ID, n,
                android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE);
        }
        else {
            startForeground(NOTIF_ID, n);
        }
    }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        String action = intent == null ? null : intent.getAction();
        if (ACTION_STOP.equals(action)) {
            JawnVpnController.setEnabled(this, false);
            stopTunnel();
            // the person stopped it: nothing may bring it back by itself
            clearRetry();
            supervisorPrefs().edit().putInt(KEY_ATTEMPTS, 0).apply();
            stopSelf();
            return START_NOT_STICKY;
        }
        if (ACTION_START.equals(action)) {
            JawnVpnController.setEnabled(this, true);
            startForegroundCompat(notification(label(JawnVpnController.getStatus(this))));
            if (JawnVpnController.CONNECTED.equals(JawnVpnController.getStatus(this))
                    && JawnVpnController.nativeRunning()) {
                onConnected();
                return START_STICKY;
            }
            // the TUN setup and the native start can block; keep the UI thread free
            launchAttempt();
            return START_STICKY;
        }
        if (!JawnVpnController.isEnabled(this)) {
            // Android re-binds a VPN service (always-on, or a sticky restart)
            // even after the user stopped it. The stored choice, not the
            // intent, decides whether the tunnel comes back.
            clearRetry();
            stopSelf();
            return START_NOT_STICKY;
        }
        if (ACTION_RETRY.equals(action)) {
            JawnVpnController.setNextRetry(this, 0L);
        }
        if (ACTION_RETRY.equals(action) || ACTION_SUPERVISE.equals(action) || action == null) {
            startForegroundCompat(notification(label(JawnVpnController.getStatus(this))));
            if (!supervise()) {
                // nothing is enabled, or manual mode has nothing to chase
                stopSelf();
                return START_NOT_STICKY;
            }
            return START_STICKY;
        }
        startForegroundCompat(notification(label(JawnVpnController.STARTING)));
        launchAttempt();
        return START_STICKY;
    }

    // ------------------------------------------------------------- supervisor

    private SharedPreferences supervisorPrefs() {
        return getSharedPreferences(SUPERVISOR_PREFS, MODE_PRIVATE);
    }

    /** How many starts have failed since the tunnel was last connected. */
    private int attempts() {
        return supervisorPrefs().getInt(KEY_ATTEMPTS, 0);
    }

    /** The person's two switches: the tunnel is wanted, and it may heal itself.
     *  Both are checked before every automatic move, so turning either off is
     *  an immediate stop to the retry loop, not just a preference nobody reads. */
    private boolean shouldWatch() {
        return JawnVpnController.isEnabled(this)
                && JawnVpnController.isAutoconnect(this);
    }

    /** The next rung: 5s, 15s, 60s, 5m, then 15m for as long as it fails. */
    private long nextDelay() {
        int index = Math.min(Math.max(attempts(), 1) - 1, BACKOFF_MS.length - 1);
        return BACKOFF_MS[index];
    }

    /** How long to wait after a state that is not a failed start. */
    private long delayFor(String status) {
        if (JawnVpnController.NEEDS_APPROVAL.equals(status)
                || JawnVpnController.NEEDS_KEY.equals(status)
                || JawnVpnController.NEEDS_SERVER.equals(status)
                || JawnVpnController.ERROR.equals(status)) {
            return SLOW_RETRY_MS;
        }
        if (JawnVpnController.NO_NETWORK.equals(status)) return NO_NETWORK_RETRY_MS;
        return nextDelay();
    }

    /** One supervision decision, from any nudge: the retry alarm, a wake
     *  broadcast, a sticky restart. True when the service should stay up. */
    private boolean supervise() {
        if (!JawnVpnController.isEnabled(this)) {
            clearRetry();
            return false;
        }
        String status = JawnVpnController.getStatus(this);
        if (JawnVpnController.CONNECTED.equals(status)) {
            // already where autoconnect wants it; spend the ladder's memory
            onConnected();
            return true;
        }
        if (!JawnVpnController.isAutoconnect(this)) {
            // enabled but manual: keep whatever is up, never chase it back
            clearRetry();
            return false;
        }
        if (attemptRunning || restartInFlight) {
            // one attempt at a time; its own leash owns the next move
            return true;
        }
        if (JawnVpnController.STARTING.equals(status)
                && System.currentTimeMillis() < leashUntil) {
            // a start is already under its leash: let the verdict, not a timer,
            // decide whether another one is owed
            return true;
        }
        launchAttempt();
        return true;
    }

    /** Open an attempt: climb one rung and arm the leash that will end
     *  "starting" if the native client never comes up. */
    private void beginAttempt() {
        handler.removeCallbacks(retry);
        handler.removeCallbacks(verify);
        supervisorPrefs().edit().putInt(KEY_ATTEMPTS, attempts() + 1).apply();
        JawnVpnController.noteAttempt(this);
        leashUntil = System.currentTimeMillis() + START_VERIFY_MS;
        handler.postDelayed(verify, START_VERIFY_MS);
    }

    /** Run one start off the UI thread, one at a time. */
    private void launchAttempt() {
        synchronized (attemptLock) {
            if (attemptRunning) return;
            attemptRunning = true;
        }
        new Thread(() -> {
            try {
                attempt();
            } finally {
                synchronized (attemptLock) {
                    attemptRunning = false;
                }
            }
        }, "jawn-vpn-attempt").start();
    }

    /** A start that cannot begin has to say why. Calling establish() with no
     *  network, or without the VPN consent, only produces a "starting" that
     *  nothing will ever finish. */
    private void attempt() {
        try {
            if (!JawnVpnController.isEnabled(this)) {
                clearRetry();
                return;
            }
            // the roster join: the peers, this device's address, the exit grant
            // and the house resolver are read from the house database before a start
            JawnVpnJoin.join(this);
            // this attempt owns the leash: a stale one from an earlier start
            // would report on the wrong attempt
            handler.removeCallbacks(verify);
            Network network = JawnVpnNetwork.pick(connectivityManager);
            Intent prepare = VpnService.prepare(this);
            if (network == null) {
                standDown(JawnVpnController.NO_NETWORK, NO_NETWORK_RETRY_MS);
                return;
            }
            if (prepare != null) {
                // declaring the VPN is a person's tap in an Activity; a service
                // cannot post it, and without it the TUN cannot exist at all
                standDown(JawnVpnController.ERROR, SLOW_RETRY_MS);
                return;
            }
            underlying = network;
            JawnVpnNetwork.set(connectivityManager, network);
            applyUnderlying();
            beginAttempt();
            JawnVpnController.setStatus(this, JawnVpnController.STARTING);
            updateNotification(label(JawnVpnController.STARTING));
            JawnLog.append("vpn: start attempt " + attempts());
            if (!startTunnel()) {
                standDown(JawnVpnController.ERROR, SLOW_RETRY_MS);
            }
        } catch (Exception e) {
            Log.e(TAG, "vpn attempt failed: " + e.getClass().getSimpleName());
            JawnLog.append("vpn: attempt failed (" + e.getClass().getSimpleName() + ")");
            standDown(JawnVpnController.ERROR, SLOW_RETRY_MS);
        }
    }

    /** The leash. Runs on the main looper when START_VERIFY_MS has passed. */
    private void verifyStart() {
        if (!JawnVpnController.isEnabled(this)) {
            clearRetry();
            return;
        }
        if (attemptRunning) {
            // the attempt itself has not returned yet: do not stack a second one
            // and do not call it a failure, but look again when it may be done
            handler.removeCallbacks(verify);
            leashUntil = System.currentTimeMillis() + START_VERIFY_MS;
            handler.postDelayed(verify, START_VERIFY_MS);
            return;
        }
        String status = JawnVpnController.getStatus(this);
        if (JawnVpnController.CONNECTED.equals(status)) {
            // it arrived after all; the leash was only slow
            onConnected();
            return;
        }
        if (!JawnVpnController.STARTING.equals(status)) {
            // a real state was written while we waited (no network, an error, a
            // key). Adopt it rather than overwrite it.
            updateNotification(label(status));
            scheduleRetry(delayFor(status));
            return;
        }
        // Still "starting" when the leash runs out. Ask the native client; if it
        // is not running the attempt did not take.
        if (JawnVpnController.nativeRunning()) {
            JawnVpnController.setStatus(this, JawnVpnController.CONNECTED);
            updateNotification(label(JawnVpnController.CONNECTED));
            onConnected();
            return;
        }
        standDown(JawnVpnController.DISCONNECTED, delayFor(JawnVpnController.DISCONNECTED));
    }

    /** Record a real state and plan the next try. It refuses to walk a
     *  connected tunnel back: only a real drop may do that. */
    private void standDown(String status, long delayMs) {
        if (!JawnVpnController.CONNECTED.equals(status)
                && JawnVpnController.CONNECTED.equals(JawnVpnController.getStatus(this))) {
            return;
        }
        JawnVpnController.setStatus(this, status);
        updateNotification(label(status));
        JawnLog.append("vpn: " + status + "; next try in " + (delayMs / 1000) + "s");
        scheduleRetry(delayMs);
    }

    /** Persist the next try and arm both of its carriers: the Handler for the
     *  short rungs, the alarm for Doze and process death. */
    private void scheduleRetry(long delayMs) {
        if (!shouldWatch()) {
            // never chase a tunnel the person turned off, or one they asked to
            // connect by hand
            clearRetry();
            return;
        }
        long at = System.currentTimeMillis() + delayMs;
        // the absolute time is the controller's: the dashboard and the panel
        // read it from the status JSON
        JawnVpnController.setNextRetry(this, at);
        handler.removeCallbacks(retry);
        handler.postDelayed(retry, delayMs);
        armRetryAlarm(at);
    }

    /** A Handler dies with the process and freezes in Doze, so the retry is
     *  also an alarm. setAndAllowWhileIdle needs no permission and fires
     *  through Doze; it is inexact by design, which is why the Handler still
     *  carries the short rungs and this is the floor under them. */
    private void armRetryAlarm(long at) {
        AlarmManager am = (AlarmManager) getSystemService(ALARM_SERVICE);
        if (am == null) return;
        long when = Math.max(at, System.currentTimeMillis() + ALARM_FLOOR_MS);
        try {
            am.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, when, retryIntent());
        } catch (Exception e) {
            Log.w(TAG, "could not arm the vpn retry alarm", e);
        }
    }

    /** No retry is owed any more. The alarm is cancelled through the same
     *  PendingIntent it was armed with, so it cannot fire behind our back. */
    private void clearRetry() {
        handler.removeCallbacks(retry);
        handler.removeCallbacks(verify);
        leashUntil = 0;
        JawnVpnController.setNextRetry(this, 0L);
        AlarmManager am = (AlarmManager) getSystemService(ALARM_SERVICE);
        if (am == null) return;
        PendingIntent pi = retryIntent();
        am.cancel(pi);
        pi.cancel();
    }

    private PendingIntent retryIntent() {
        Intent i = new Intent(this, JawnVpnService.class).setAction(ACTION_RETRY);
        // a foreground start: the process may have been killed since the alarm
        // was armed, and onStartCommand has to post the notification at once
        return PendingIntent.getForegroundService(this, RETRY_REQUEST, i,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    /** The ladder is spent: reset it and drop the alarm. */
    private void onConnected() {
        supervisorPrefs().edit().putInt(KEY_ATTEMPTS, 0).apply();
        clearRetry();
    }

    private void retryNow() {
        if (!supervise()) stopSelf();
    }

    /** Ask a live service to try again now (an exit node changed, a key
     *  arrived). Returns at once; the service decides what to do. */
    static void requestRetry(Context context) {
        Intent i = new Intent(context, JawnVpnService.class).setAction(ACTION_RETRY);
        try {
            ContextCompat.startForegroundService(context, i);
        } catch (RuntimeException ignored) {
            // a background start can be refused; the next nudge retries
        }
    }

    // ------------------------------------------------------------- the tunnel

    /**
     * The native client's peer plan: reset, then one configPeer per roster
     * row (id, address, epoch, allow_exit) and one configPrefix per routed
     * prefix. A peer is an exit node when its row says so or when its address
     * is the chosen exit node (JawnVpnController.setExitNode).
     */
    private boolean configureNative() {
        if (!JawnVpnNative.isLoaded()) {
            JawnLog.append("vpn: the native VPN library is not in this build ("
                    + JawnVpnNative.error() + ")");
            return false;
        }
        if (JawnVpnNative.configReset() != 1) {
            JawnLog.append("vpn: the native client refused its configuration ("
                    + JawnVpnNative.error() + ")");
            return false;
        }
        JawnVpnNative.configListen("0.0.0.0:0");
        JSONArray plan;
        try {
            plan = new JSONArray(JawnVpnController.getPeersJson(this));
        } catch (Exception e) {
            plan = new JSONArray();
        }
        String exit = JawnVpnController.getExit(this);
        int added = 0;
        for (int i = 0; i < plan.length(); i++) {
            JSONObject peer = plan.optJSONObject(i);
            if (peer == null) continue;
            String id = peer.optString("id", "");
            String addr = peer.optString("addr", "");
            if (id.isEmpty() || addr.isEmpty()) continue;
            boolean isExit = peer.optBoolean("exit", false)
                    || (!exit.isEmpty() && exit.equals(peer.optString("ip", "")));
            int index = JawnVpnNative.configPeer(id, addr, peer.optInt("epoch", 1), isExit);
            if (index < 0) {
                JawnLog.append("vpn: peer " + peer.optString("name", "?") + " refused ("
                        + JawnVpnNative.error() + ")");
                continue;
            }
            JSONArray prefixes = peer.optJSONArray("prefixes");
            if (prefixes != null) {
                for (int j = 0; j < prefixes.length(); j++) {
                    String prefix = prefixes.optString(j, "");
                    if (prefix.isEmpty()) continue;
                    if (JawnVpnNative.configPrefix(index, prefix) != 1) {
                        JawnLog.append("vpn: prefix " + prefix + " refused ("
                                + JawnVpnNative.error() + ")");
                    }
                }
            }
            added++;
        }
        if (added == 0) {
            // the native client refuses to start with no peers; say so here
            JawnLog.append("vpn: no peers in the plan (join the house roster first)");
            return false;
        }
        return true;
    }

    /** The native client's last refusal text, from its status record (the JNI
     *  shim's error() carries only the library load error). */
    private static String nativeError() {
        try {
            return new JSONObject(JawnVpnNative.status()).optString("error", "");
        } catch (Exception e) {
            return "";
        }
    }

    /** Establish the TUN, hand its fd to the native client and report the
     *  connected state. The native start takes the fd only after every
     *  fallible check, and closes it on drop if its own engine construction
     *  fails after taking it; on a refusal this closes the fd only when the
     *  client did not take it (closing an fd number the client already
     *  closed could hit another socket that reused it). */
    private boolean startTunnel() {
        stopTunnel();
        if (!configureNative()) return false;
        VpnService.Builder raw = new Builder().setSession("JawnOS VPN");
        JawnVpnBuilder builder = new JawnVpnBuilder(raw);
        builder.configureHouse(
                JawnVpnController.getAddress(this),
                JawnVpnController.DEFAULT_ADDRESS_PREFIX,
                JawnVpnController.getRoute(this),
                JawnVpnController.DEFAULT_ROUTE_PREFIX,
                JawnVpnController.getDnsServer(this),
                JawnVpnController.isGuest(this));
        if (!JawnVpnController.getExit(this).isEmpty()) {
            // an exit node carries the default route; the house prefixes above
            // are more specific and stay direct peers
            builder.addRoute("0.0.0.0", 0);
        }
        JawnVpnParcel parcel;
        try {
            parcel = builder.establish();
        } catch (Throwable t) {
            JawnLog.append("vpn: the TUN interface could not be established ("
                    + t.getClass().getSimpleName() + ")");
            return false;
        }
        if (parcel == null) {
            JawnLog.append("vpn: VpnService refused the TUN interface");
            return false;
        }
        int fd = parcel.detach();
        if (fd < 0) {
            parcel.close();
            JawnLog.append("vpn: the TUN fd was not detachable");
            return false;
        }
        int started = JawnVpnNative.start(fd);
        if (started != 1) {
            // The native start takes the fd LAST, after every fallible check
            // (no crypto suite yet, no peers, a bad peer row), and leaves it
            // open; if its own engine construction fails after taking it,
            // FdTun's File closes it and the error says so ("the tun fd was
            // taken and closed"). Closing the same fd number again here could
            // close another socket that reused it, so only close when the
            // client did not take it.
            if (!nativeError().contains("taken and closed")) {
                try {
                    ParcelFileDescriptor.adoptFd(fd).close();
                } catch (Exception ignored) {
                }
            }
            JawnLog.append("vpn: native start refused (" + JawnVpnNative.status() + ")");
            return false;
        }
        JawnVpnController.setStatus(this, JawnVpnController.CONNECTED);
        updateNotification(label(JawnVpnController.CONNECTED));
        onConnected();
        return true;
    }

    private void stopTunnel() {
        try {
            JawnVpnNative.stop();
        } catch (Throwable ignored) {
        }
    }

    // ------------------------------------------------------------- lifecycle

    @Override
    public void onDestroy() {
        unwatchNetwork();
        handler.removeCallbacks(retry);
        handler.removeCallbacks(verify);
        // An enabled tunnel keeps its retry alarm: it is what brings this
        // service back after the system kills the process. A person's stop
        // (ACTION_STOP) and onRevoke() have already cleared it.
        if (!JawnVpnController.isEnabled(this)) {
            clearRetry();
            stopTunnel();
        }
        super.onDestroy();
    }

    @Override
    public void onRevoke() {
        unwatchNetwork();
        JawnVpnController.setEnabled(this, false);
        stopTunnel();
        // the consent is gone, so nothing is owed
        clearRetry();
        stopSelf();
        super.onRevoke();
    }

    /** The phone can change its default network (Wi-Fi to cellular, a new
     *  Wi-Fi) while the tunnel is up. Keep the VpnService pointed at the
     *  network underneath and restart the client when the network itself
     *  changed. The request excludes VPN transports, so the tunnel's own
     *  coming and going is not a network change. */
    private void watchNetwork() {
        if (connectivityManager == null) return;
        NetworkRequest request = new NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build();
        networkCallback = new ConnectivityManager.NetworkCallback() {
            @Override
            public void onAvailable(Network network) {
                refreshUnderlying();
            }

            @Override
            public void onCapabilitiesChanged(Network network, NetworkCapabilities capabilities) {
                if (capabilities != null && capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return;
                refreshUnderlying();
            }

            @Override
            public void onLost(Network network) {
                refreshUnderlying();
            }
        };
        try {
            connectivityManager.registerNetworkCallback(request, networkCallback);
        } catch (Exception e) {
            networkCallback = null;
        }
    }

    private void unwatchNetwork() {
        if (networkCallback == null) return;
        if (connectivityManager != null) {
            try {
                connectivityManager.unregisterNetworkCallback(networkCallback);
            } catch (Exception ignored) {
            }
        }
        networkCallback = null;
    }

    /** Adopt the physical network under the tunnel, tell Android about it and
     *  restart the client only when the network itself changed. */
    private void refreshUnderlying() {
        Network next = JawnVpnNetwork.pick(connectivityManager);
        if (next != null && next.equals(underlying)) return;
        if (next == null && underlying == null) return;
        underlying = next;
        JawnVpnNetwork.set(connectivityManager, next);
        applyUnderlying();
        if (next == null) {
            // No physical network to ride: that is a state of its own, not a
            // slow start. The tunnel cannot come up until one returns, so say so
            // and let the retry ladder (or the next callback) pick it up.
            if (JawnVpnController.isEnabled(this)
                    && !JawnVpnController.CONNECTED.equals(JawnVpnController.getStatus(this))) {
                standDown(JawnVpnController.NO_NETWORK, NO_NETWORK_RETRY_MS);
            }
            return;
        }
        scheduleRestart();
    }

    /** Tell Android which network carries the tunnel. The system keeps the
     *  underlying network alive and routes the VPN's own sockets over it;
     *  leaving it null leaves the tunnel with no physical network to lean on
     *  after a switch. */
    private void applyUnderlying() {
        try {
            setUnderlyingNetworks(underlying == null ? new Network[0] : new Network[]{underlying});
        } catch (Exception ignored) {
            // an unestablished VpnService refuses the call; the next update
            // carries the value anyway
        }
    }

    /** Debounce a switch (a Wi-Fi change often arrives as a loss and an
     *  availability seconds apart), then restart the tunnel once the network
     *  has been stable for two seconds. Only one restart runs at a time. */
    private void scheduleRestart() {
        lastNetworkAt = System.currentTimeMillis();
        synchronized (restartLock) {
            if (restartPending) return;
            restartPending = true;
        }
        new Thread(() -> {
            try {
                while (true) {
                    try {
                        Thread.sleep(3000);
                    } catch (InterruptedException e) {
                        Thread.currentThread().interrupt();
                        break;
                    }
                    if (System.currentTimeMillis() - lastNetworkAt < 2000) continue;
                    break;
                }
                // The person's two choices gate a network restart: a tunnel they
                // stopped, or one they connect by hand, is left alone.
                if (!JawnVpnController.isEnabled(JawnVpnService.this)
                        || !JawnVpnController.isAutoconnect(JawnVpnService.this)) {
                    return;
                }
                restartInFlight = true;
                try {
                    JawnLog.append("vpn: network changed; restarting");
                    stopTunnel();
                    JawnVpnController.setStatus(JawnVpnService.this, JawnVpnController.STARTING);
                    updateNotification(label(JawnVpnController.STARTING));
                    launchAttempt();
                } finally {
                    restartInFlight = false;
                }
            } finally {
                synchronized (restartLock) {
                    restartPending = false;
                }
            }
        }, "jawn-vpn-network").start();
    }

    // ------------------------------------------------------------- notification

    /** The one place a status becomes words on the notification. */
    private String label(String status) {
        if (JawnVpnController.CONNECTED.equals(status)) return "Connected";
        if (JawnVpnController.STARTING.equals(status)) return "Starting";
        if (JawnVpnController.NO_NETWORK.equals(status)) return "Waiting for network";
        if (JawnVpnController.NEEDS_APPROVAL.equals(status)) return "Waiting for approval";
        if (JawnVpnController.NEEDS_KEY.equals(status)) return "Needs a key";
        if (JawnVpnController.ERROR.equals(status)) return "VPN error";
        if (JawnVpnController.OFF.equals(status)) return "Stopped";
        return shouldWatch() ? "Reconnecting" : "Disconnected";
    }

    private Notification notification(String text) {
        Intent open = new Intent(this, JawnDashboardActivity.class);
        PendingIntent pi = PendingIntent.getActivity(this, 0, open,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        Intent stop = new Intent(this, JawnVpnService.class).setAction(ACTION_STOP);
        PendingIntent sp = PendingIntent.getService(this, 1, stop,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
        return new NotificationCompat.Builder(this, CHANNEL)
                .setSmallIcon(R.drawable.jawn_logo)
                .setContentTitle("JawnOS VPN")
                .setContentText(text)
                .setOngoing(true)
                .setContentIntent(pi)
                .addAction(0, "Stop", sp)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .build();
    }

    private void updateNotification(String text) {
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) nm.notify(NOTIF_ID, notification(text));
    }

    private void createChannel(String channelId, String name, int importance) {
        NotificationManager nm = (NotificationManager) getSystemService(NOTIFICATION_SERVICE);
        if (nm != null) {
            nm.createNotificationChannel(new NotificationChannel(channelId, name, importance));
        }
    }
}

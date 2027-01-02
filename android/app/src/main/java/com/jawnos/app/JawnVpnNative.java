package com.jawnos.app;

/**
 * The JNI facade for libjawn_vpn_android.so, the native half of the Android
 * VpnService client that replaces the embedded Tailscale AAR (job 00001384,
 * parent 00001361, docs/home-vpn-engine.md).
 *
 * <p>Java establishes the TUN interface with {@code VpnService.Builder
 * .establish()} and passes the parcel fd here; the Rust client wraps every IP
 * packet with the house j-vpn protocol (60-byte header, AEAD tag, 64-counter
 * replay window, per-peer grants) and sends it to the peer over direct UDP.
 * The AEAD is injected as two native function pointers over the j-vpn header
 * AAD ({@link #setCrypto}); this class never implements a cipher itself.
 *
 * <p>libtailscale.aar stays packaged until the parity gate in
 * docs/tailnet-parity.md decides when Tailscale is retired (do not remove it
 * from this build).
 */
public final class JawnVpnNative {

    private static final boolean LOADED;
    private static final String LOAD_ERROR;

    static {
        boolean loaded = false;
        String error = "";
        try {
            System.loadLibrary("jawnaudio");
            loaded = true;
        } catch (UnsatisfiedLinkError e) {
            error = e.getMessage() == null ? "the JNI shim library is missing" : e.getMessage();
        }
        LOADED = loaded;
        LOAD_ERROR = error;
    }

    private JawnVpnNative() { }

    public static boolean isLoaded() { return LOADED; }

    /** The shim's error text, or the engine library error when it is absent. */
    public static String error() {
        if (!LOADED) return LOAD_ERROR;
        try {
            String value = nativeError();
            return value == null ? "" : value;
        } catch (Throwable t) {
            return "the vpn engine question failed: " + t;
        }
    }

    /** Clear the pending client configuration; call before adding peers. */
    public static int configReset() {
        if (!LOADED) return 0;
        try { return nativeConfigReset(); } catch (Throwable t) { return 0; }
    }

    /** Bind address for direct UDP (default 0.0.0.0:0). */
    public static int configListen(String address) {
        if (!LOADED || address == null) return 0;
        try { return nativeConfigListen(address); } catch (Throwable t) { return 0; }
    }

    /**
     * Add one peer: 64 hex chars (the 32-byte peer id), its UDP ip:port, the
     * key epoch and whether it is an exit node. Returns the peer index for
     * {@link #configPrefix}, or -1.
     */
    public static int configPeer(String peerHex, String address, int epoch, boolean allowExit) {
        if (!LOADED || peerHex == null || address == null) return -1;
        try {
            return nativeConfigPeer(peerHex, address, epoch, allowExit);
        } catch (Throwable t) {
            return -1;
        }
    }

    /** Add a routed prefix (e.g. 10.0.0.0/24) to a peer's capability grant. */
    public static int configPrefix(int peerIndex, String prefix) {
        if (!LOADED || prefix == null) return 0;
        try { return nativeConfigPrefix(peerIndex, prefix); } catch (Throwable t) { return 0; }
    }

    /**
     * Inject the house AEAD: the cipher alg id and the native seal/open
     * function pointers over the j-vpn header AAD (with an opaque user
     * pointer). Until a suite is injected start() refuses.
     */
    public static int setCrypto(int algId, long user, long sealPtr, long openPtr) {
        if (!LOADED) return 0;
        try { return nativeSetCrypto(algId, user, sealPtr, openPtr); } catch (Throwable t) { return 0; }
    }

    /** Start the client on a TUN fd (1 started, 0 refused: see status()). */
    public static int start(int tunFd) {
        if (!LOADED || tunFd < 0) return 0;
        try { return nativeStart(tunFd); } catch (Throwable t) { return 0; }
    }

    /** Stop the client; the TUN fd closes with it. */
    public static int stop() {
        if (!LOADED) return 0;
        try { return nativeStop(); } catch (Throwable t) { return 0; }
    }

    /** The status JSON (running, remote udp, relay unavailable, counters). */
    public static String status() {
        if (!LOADED) return "{\"running\":false,\"remote\":\"udp\",\"relay\":\"unavailable\",\"error\":\"unloaded\"}";
        try {
            String value = nativeStatus();
            return value == null ? "{}" : value;
        } catch (Throwable t) {
            return "{\"running\":false,\"error\":\"" + t + "\"}";
        }
    }

    private static native int nativeConfigReset();
    private static native int nativeConfigListen(String address);
    private static native int nativeConfigPeer(String peerHex, String address, int epoch, boolean allowExit);
    private static native int nativeConfigPrefix(int index, String prefix);
    private static native int nativeSetCrypto(int algId, long user, long sealPtr, long openPtr);
    private static native int nativeStart(int tunFd);
    private static native int nativeStop();
    private static native String nativeStatus();
    private static native String nativeError();
}

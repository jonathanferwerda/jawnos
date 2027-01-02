package com.jawnos.app;

import android.content.Context;
import android.webkit.JavascriptInterface;

/**
 * The remote_control VPN button's native half (job 00001381). The house
 * VPN client owns the VpnService ({@link JawnVpnService} /
 * {@link JawnVpnController}), so the page asks this bridge to read the VPN
 * status and to choose the exit node. While the house VPN has not been
 * switched on, {@link JawnVpnController#statusJson} keeps answering from the
 * embedded Tailscale client so the button works on a phone still on the
 * tailnet (docs/tailnet-parity.md). A Linux peer uses the manager route
 * instead; the page prefers this bridge whenever it is present.
 */
public class JawnVpnBridge {
    private final Context context;

    public JawnVpnBridge(Context context) {
        this.context = context.getApplicationContext();
    }

    @JavascriptInterface
    public String status() {
        return JawnVpnController.statusJson(context);
    }

    @JavascriptInterface
    public String setExitNode(String ip) {
        return JawnVpnController.setExitNode(context, ip == null ? "" : ip);
    }
}

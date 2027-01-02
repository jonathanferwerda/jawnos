package com.jawnos.app;

import android.os.ParcelFileDescriptor;

/**
 * The established house VPN TUN interface (job 00001381).
 *
 * {@link #detach()} hands the raw fd to the Rust VPN client
 * (`libjawn_vpn_android.so`, JawnVpnNative.start(fd)); that client takes
 * ownership (its FdTun closes the fd when the VPN stops), so this uses
 * ParcelFileDescriptor.detachFd() and never getFd().
 */
public final class JawnVpnParcel {
    private final ParcelFileDescriptor pfd;

    public JawnVpnParcel(ParcelFileDescriptor pfd) {
        this.pfd = pfd;
    }

    /** Transfer the raw TUN fd to the native client. */
    public int detach() {
        return pfd == null ? -1 : pfd.detachFd();
    }

    /** Close the interface handle (only when it was never detached). */
    public void close() {
        if (pfd == null) return;
        try {
            pfd.close();
        } catch (Exception ignored) {
        }
    }
}

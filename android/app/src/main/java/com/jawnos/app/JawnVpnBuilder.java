package com.jawnos.app;

import android.net.VpnService;
import android.os.ParcelFileDescriptor;
import android.system.OsConstants;
import android.util.Log;

/**
 * Builds the house VPN's Android {@link VpnService.Builder} interface
 * (job 00001381): the tunnel address, the house route prefix, the MTU, the
 * IPv4 family and the house resolver as the only DNS server. Mirrors
 * JawnTailnetBuilder's role for the Go Tailscale backend.
 *
 * Guests (untrusted, non-roster clients) are refused DNS: the house resolver
 * already refuses non-roster clients (docs/house-dns.md), and the Android
 * interface simply adds no DNS server for a guest so the phone never sends a
 * house name query through a tunnel that would not answer it.
 */
public final class JawnVpnBuilder {
    private static final String TAG = "JawnVpnBuilder";

    private final VpnService.Builder builder;

    public JawnVpnBuilder(VpnService.Builder builder) {
        this.builder = builder;
    }

    public JawnVpnBuilder setMtu(int mtu) {
        builder.setMtu(mtu);
        return this;
    }

    public JawnVpnBuilder addAddress(String address, int prefixLength) {
        if (address != null && !address.isEmpty()) builder.addAddress(address, prefixLength);
        return this;
    }

    public JawnVpnBuilder addRoute(String address, int prefixLength) {
        if (address != null && !address.isEmpty()) builder.addRoute(address, prefixLength);
        return this;
    }

    /** Add the house resolver; empty or guest adds nothing. */
    public JawnVpnBuilder addDnsServer(String address) {
        if (address != null && !address.isEmpty()) builder.addDnsServer(address);
        return this;
    }

    public JawnVpnBuilder addSearchDomain(String domain) {
        if (domain != null && !domain.isEmpty()) builder.addSearchDomain(domain);
        return this;
    }

    /** Allow IPv4 traffic through the tunnel (the house VPN carries IPv4 first). */
    public JawnVpnBuilder allowFamily(int family) {
        builder.allowFamily(family);
        return this;
    }

    public JawnVpnBuilder allowIpv4() {
        return allowFamily(OsConstants.AF_INET);
    }

    public JawnVpnBuilder excludeRoute(String address, int prefixLength) {
        // VpnService.Builder.excludeRoute needs API 33; the house has no split
        // routes that require it yet.
        return this;
    }

    public JawnVpnBuilder setSession(String session) {
        builder.setSession(session);
        return this;
    }

    /** Apply the house plan: address, house route, MTU, IPv4 family, search
     *  domain house.internal and the house resolver as DNS unless the client is
     *  a guest. */
    public JawnVpnBuilder configureHouse(String address, int addressPrefix,
                                         String route, int routePrefix,
                                         String dnsServer, boolean guest) {
        setMtu(JawnVpnController.MTU);
        addAddress(address, addressPrefix);
        addRoute(route, routePrefix);
        if (!guest) addDnsServer(dnsServer);
        addSearchDomain(JawnVpnController.SEARCH_DOMAIN);
        allowIpv4();
        return this;
    }

    public JawnVpnParcel establish() {
        ParcelFileDescriptor pfd;
        try {
            pfd = builder.establish();
        } catch (Throwable t) {
            Log.e(TAG, "establish threw " + t.getClass().getSimpleName() + ": " + t.getMessage());
            throw t;
        }
        return pfd == null ? null : new JawnVpnParcel(pfd);
    }
}

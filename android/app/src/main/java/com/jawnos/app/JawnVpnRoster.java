package com.jawnos.app;

import java.util.ArrayList;
import java.util.Base64;
import java.util.List;

/**
 * The house VPN's join from the roster (job 00001382, parent 00001361,
 * docs/home-vpn-engine.md §14, docs/house-dns.md "Clients"): the pure half
 * that turns {@code remote_machines} rows into the peer plan
 * {@link JawnVpnController#setPlan} stores. No Android platform call lives
 * here, so a plain JVM test pins the row parsing (JawnVpnRosterTest).
 *
 * <p>What a row gives the VPN:
 * <ul>
 *   <li><b>identity</b>: the row's {@code pubkey} (the pinned Ed25519 SPKI
 *       PEM) - the j-vpn peer id is its 32-byte key, 64 hex characters, the
 *       same "existing peer key" the house already trusts (no node keys in a
 *       second database, docs/home-vpn-engine.md §4);</li>
 *   <li><b>address</b>: {@code vpn_ip} when the roster carries it, else
 *       {@code tailnet_ip} (the legacy address column the VPN path reads,
 *       docs/house-dns.md {@code house_dns_row_addresses});</li>
 *   <li><b>endpoint</b>: the row's LAN {@code ip}, else its VPN address, on
 *       the house VPN transport port 41820 (j-vpn-l3 {@code VPN_TRANSPORT_PORT});</li>
 *   <li><b>online</b>: {@code connection} is {@code active};</li>
 *   <li><b>exit grant</b>: the designated exit row (the person's chosen exit
 *       in {@link JawnVpnController#getExit}, else the resolver/hub row);</li>
 *   <li><b>DNS</b>: the resolver row's VPN address (the machine that runs the
 *       house resolver, never this phone's TUN address) - a guest gets none.</li>
 * </ul>
 */
public final class JawnVpnRoster {
    /** The house VPN direct-UDP port (kernel j-vpn-l3 VPN_TRANSPORT_PORT). */
    public static final int VPN_PORT = 41820;
    /** The address prefix every peer row carries: its own host route. */
    public static final int HOST_PREFIX = 32;
    /** The key epoch a roster join starts at (config.rs build_peer_table). */
    public static final int EPOCH = 1;
    /** The row that runs the house resolver (docs/house-dns.md) unless told otherwise. */
    public static final String DEFAULT_RESOLVER = "hub";

    /** Column order of a roster row as {@link JawnVpnJoin} reads it. */
    public static final String[] COLUMNS = {
            "hostname", "signatorial", "pubkey", "vpn_ip", "tailnet_ip", "ip", "connection"
    };
    public static final int COL_NAME = 0;
    public static final int COL_SIGNATORIAL = 1;
    public static final int COL_PUBKEY = 2;
    public static final int COL_VPN_IP = 3;
    public static final int COL_TAILNET_IP = 4;
    public static final int COL_IP = 5;
    public static final int COL_CONNECTION = 6;

    private JawnVpnRoster() {
    }

    /** One roster peer that can carry house VPN traffic. */
    public static final class Peer {
        public final String name;
        public final String ip;
        public final String peerId;
        public final String endpoint;
        public final String prefix;
        public final boolean online;

        Peer(String name, String ip, String peerId, String endpoint, String prefix, boolean online) {
            this.name = name;
            this.ip = ip;
            this.peerId = peerId;
            this.endpoint = endpoint;
            this.prefix = prefix;
            this.online = online;
        }
    }

    /**
     * The j-vpn peer id of a roster pubkey: the 32-byte Ed25519 key of an
     * SPKI PEM, as 64 lowercase hex characters ("" when the value is not an
     * Ed25519 SPKI PEM: an RSA key, a hybrid blob or garbage never becomes an
     * identity).
     */
    public static String peerIdHex(String pubkeyPem) {
        if (pubkeyPem == null) return "";
        String pem = pubkeyPem.trim();
        String begin = "-----BEGIN PUBLIC KEY-----";
        String end = "-----END PUBLIC KEY-----";
        if (!pem.startsWith(begin) || !pem.endsWith(end)) return "";
        String body = pem.substring(begin.length(), pem.length() - end.length());
        byte[] der;
        try {
            der = Base64.getMimeDecoder().decode(body);
        } catch (Exception e) {
            return "";
        }
        // An Ed25519 SPKI DER is the 12-byte AlgorithmIdentifier prefix
        // (30 2a 30 05 06 03 2b 65 70 03 21 00) plus the 32-byte key.
        if (der.length != 44) return "";
        int[] head = {0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00};
        for (int i = 0; i < head.length; i++) {
            if ((der[i] & 0xff) != head[i]) return "";
        }
        StringBuilder hex = new StringBuilder(64);
        for (int i = 12; i < 44; i++) {
            int b = der[i] & 0xff;
            hex.append(Character.forDigit(b >> 4, 16));
            hex.append(Character.forDigit(b & 0xf, 16));
        }
        return hex.toString();
    }

    /** True for a dotted-quad IPv4 literal with every octet 0..255. */
    public static boolean ipv4(String value) {
        if (value == null) return false;
        String[] parts = value.trim().split("\\.", -1);
        if (parts.length != 4) return false;
        for (String part : parts) {
            if (part.isEmpty() || part.length() > 3) return false;
            for (int i = 0; i < part.length(); i++) {
                if (part.charAt(i) < '0' || part.charAt(i) > '9') return false;
            }
            int n = Integer.parseInt(part);
            if (n < 0 || n > 255) return false;
        }
        return true;
    }

    /** A row's house VPN address: {@code vpn_ip} when set, else the legacy
     *  {@code tailnet_ip}; "" when neither is an IPv4 literal. */
    public static String vpnAddress(String vpnIp, String tailnetIp) {
        if (ipv4(vpnIp)) return vpnIp.trim();
        if (ipv4(tailnetIp)) return tailnetIp.trim();
        return "";
    }

    /** The /24 network an address sits in ("a.b.c.0"), or "" when it is not
     *  an IPv4 literal: the house prefix the TUN routes through the tunnel. */
    public static String network24(String address) {
        if (!ipv4(address)) return "";
        String[] parts = address.trim().split("\\.");
        return parts[0] + "." + parts[1] + "." + parts[2] + ".0";
    }

    /** The row's UDP endpoint: LAN {@code ip} when it is an IPv4 literal,
     *  else the VPN address, on {@link #VPN_PORT}. "" without an address. */
    public static String endpoint(String lanIp, String vpnIp) {
        String host = ipv4(lanIp) ? lanIp.trim() : (ipv4(vpnIp) ? vpnIp.trim() : "");
        return host.isEmpty() ? "" : host + ":" + VPN_PORT;
    }

    /**
     * Parse one roster row (in {@link #COLUMNS} order) into a peer, or null
     * when the row cannot carry VPN traffic: no usable Ed25519 pubkey, no
     * house VPN address, or the row is this device itself.
     */
    public static Peer parseRow(String[] row, String selfSignatorial) {
        if (row == null || row.length < COLUMNS.length) return null;
        String name = clean(row[COL_NAME]);
        String signatorial = clean(row[COL_SIGNATORIAL]);
        if (!selfSignatorial.isEmpty() && signatorial.equals(selfSignatorial)) return null;
        String peerId = peerIdHex(row[COL_PUBKEY]);
        if (peerId.isEmpty()) return null;
        String ip = vpnAddress(row[COL_VPN_IP], row[COL_TAILNET_IP]);
        if (ip.isEmpty()) return null;
        String endpoint = endpoint(row[COL_IP], ip);
        boolean online = "active".equalsIgnoreCase(clean(row[COL_CONNECTION]));
        if (name.isEmpty()) name = ip;
        return new Peer(name, ip, peerId, endpoint, ip + "/" + HOST_PREFIX, online);
    }

    /** Every peer a list of roster rows yields (rows this device or a guest
     *  cannot use are skipped). */
    public static List<Peer> peers(String[][] rows, String selfSignatorial) {
        List<Peer> out = new ArrayList<>();
        if (rows == null) return out;
        for (String[] row : rows) {
            Peer peer = parseRow(row, selfSignatorial);
            if (peer != null) out.add(peer);
        }
        return out;
    }

    /** This device's own house VPN address from its roster row (matched by
     *  signatorial), or "" when the roster has no row for it. */
    public static String selfAddress(String[][] rows, String selfSignatorial) {
        if (rows == null || selfSignatorial == null || selfSignatorial.isEmpty()) return "";
        for (String[] row : rows) {
            if (row == null || row.length < COLUMNS.length) continue;
            if (!clean(row[COL_SIGNATORIAL]).equals(selfSignatorial)) continue;
            return vpnAddress(row[COL_VPN_IP], row[COL_TAILNET_IP]);
        }
        return "";
    }

    /** The house resolver's VPN address: the VPN address of the resolver row
     *  (by name, default {@link #DEFAULT_RESOLVER}), else "". The phone never
     *  sends DNS to its own tunnel address. */
    public static String resolverAddress(List<Peer> peers, String resolverName) {
        if (peers == null) return "";
        String want = resolverName == null || resolverName.isEmpty() ? DEFAULT_RESOLVER : resolverName;
        for (Peer peer : peers) {
            if (peer.name.equalsIgnoreCase(want)) return peer.ip;
        }
        return "";
    }

    /** The exit node the plan grants: the chosen exit address when it matches
     *  a peer, else the resolver/hub row's address (the always-on exit), else "". */
    public static String exitAddress(List<Peer> peers, String chosenExit, String exitName) {
        if (peers == null) return "";
        if (chosenExit != null && !chosenExit.isEmpty()) {
            for (Peer peer : peers) {
                if (peer.ip.equals(chosenExit)) return peer.ip;
            }
        }
        String want = exitName == null || exitName.isEmpty() ? DEFAULT_RESOLVER : exitName;
        for (Peer peer : peers) {
            if (peer.name.equalsIgnoreCase(want)) return peer.ip;
        }
        return "";
    }

    /** The join decisions resolved from the peer list: the exit-node grant,
     *  the house resolver address ("" for a guest), this device address and
     *  its route prefix, and whether the device is a guest. */
    public static final class Join {
        public final String exit;
        public final String dns;
        public final String address;
        public final String route;
        public final boolean guest;

        Join(String exit, String dns, String address, String route, boolean guest) {
            this.exit = exit;
            this.dns = dns;
            this.address = address;
            this.route = route;
            this.guest = guest;
        }
    }

    /** Resolve the peer list into the join decisions: the exit grant (the
     *  chosen exit when the roster has it, else the resolver/hub row), the
     *  house resolver address as DNS (none for a guest: no roster row of its
     *  own), this device address and its /24 route prefix. */
    public static Join resolve(List<Peer> peers, String address, String chosenExit) {
        String own = address == null ? "" : address.trim();
        boolean guest = own.isEmpty();
        return new Join(exitAddress(peers, chosenExit, ""),
                guest ? "" : resolverAddress(peers, ""),
                own, network24(own), guest);
    }

    /** The plan JSON {@link JawnVpnController#setPlan} stores:
     *  {@code [{ip, name, online, exit, id, addr, epoch, prefixes}]}. */
    public static String peersJson(List<Peer> peers, String exitIp) {
        StringBuilder out = new StringBuilder("[");
        if (peers != null) {
            for (Peer peer : peers) {
                if (out.length() > 1) out.append(',');
                boolean exit = exitIp != null && !exitIp.isEmpty() && peer.ip.equals(exitIp);
                out.append("{\"ip\":\"").append(json(peer.ip)).append('"')
                        .append(",\"name\":\"").append(json(peer.name)).append('"')
                        .append(",\"online\":").append(peer.online)
                        .append(",\"exit\":").append(exit)
                        .append(",\"id\":\"").append(json(peer.peerId)).append('"')
                        .append(",\"addr\":\"").append(json(peer.endpoint)).append('"')
                        .append(",\"epoch\":").append(EPOCH)
                        .append(",\"prefixes\":[\"").append(json(peer.prefix)).append("\"]}");
            }
        }
        return out.append(']').toString();
    }

    private static String clean(String value) {
        return value == null ? "" : value.trim();
    }

    private static String json(String value) {
        if (value == null) return "";
        StringBuilder out = new StringBuilder(value.length());
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c == '"' || c == '\\') out.append('\\').append(c);
            else if (c == '\n') out.append("\\n");
            else if (c == '\r') out.append("\\r");
            else if (c >= 0x20) out.append(c);
        }
        return out.toString();
    }
}

package com.jawnos.app;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.util.Base64;
import java.util.List;

/**
 * The house VPN roster join's row parsing (job 00001382): the pure
 * JawnVpnRoster helpers only - no platform method - so it runs on a plain
 * JVM (see scripts/t/sensors.t).
 */
public class JawnVpnRosterTest {

    private static final byte[] DER_HEAD = {
            0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00
    };

    private static String pemFor(byte[] key) {
        byte[] der = new byte[12 + key.length];
        System.arraycopy(DER_HEAD, 0, der, 0, 12);
        System.arraycopy(key, 0, der, 12, key.length);
        String body = Base64.getEncoder().encodeToString(der);
        return "-----BEGIN PUBLIC KEY-----\n" + body + "\n-----END PUBLIC KEY-----\n";
    }

    private static byte[] keyBytes() {
        byte[] key = new byte[32];
        for (int i = 0; i < key.length; i++) key[i] = (byte) (i + 1);
        return key;
    }

    private static String hex(byte[] bytes) {
        StringBuilder out = new StringBuilder();
        for (byte b : bytes) {
            out.append(Character.forDigit((b >> 4) & 0xf, 16));
            out.append(Character.forDigit(b & 0xf, 16));
        }
        return out.toString();
    }

    @Test
    public void peerIdIsTheRowsEd25519Key() {
        String pem = pemFor(keyBytes());
        assertEquals(hex(keyBytes()), JawnVpnRoster.peerIdHex(pem));
        assertEquals(64, JawnVpnRoster.peerIdHex(pem).length());
    }

    @Test
    public void peerIdRefusesWhatIsNotAnEd25519SpkiPem() {
        assertEquals("", JawnVpnRoster.peerIdHex(null));
        assertEquals("", JawnVpnRoster.peerIdHex("garbage"));
        assertEquals("", JawnVpnRoster.peerIdHex("-----BEGIN PUBLIC KEY-----\nAAAA\n-----END PUBLIC KEY-----"));
        // an RSA SPKI: valid PEM, wrong key kind, never an identity
        assertEquals("", JawnVpnRoster.peerIdHex(
                "-----BEGIN PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8A\n-----END PUBLIC KEY-----"));
    }

    @Test
    public void vpnAddressPrefersVpnIpThenTailnetIp() {
        assertTrue(JawnVpnRoster.ipv4("10.77.0.2"));
        assertFalse(JawnVpnRoster.ipv4("10.77.0.256"));
        assertFalse(JawnVpnRoster.ipv4("not an address"));
        assertFalse(JawnVpnRoster.ipv4(null));
        assertEquals("10.77.0.2", JawnVpnRoster.vpnAddress("10.77.0.2", "100.64.0.9"));
        assertEquals("100.64.0.9", JawnVpnRoster.vpnAddress("", "100.64.0.9"));
        assertEquals("", JawnVpnRoster.vpnAddress("", ""));
    }

    @Test
    public void endpointIsTheLanIpElseTheVpnAddressOnTheVpnPort() {
        assertEquals("10.77.0.2:41820", JawnVpnRoster.endpoint("10.77.0.2", "100.64.0.2"));
        assertEquals("100.64.0.2:41820", JawnVpnRoster.endpoint("", "100.64.0.2"));
        assertEquals("", JawnVpnRoster.endpoint("", ""));
        assertEquals(41820, JawnVpnRoster.VPN_PORT);
    }

    @Test
    public void network24IsTheHousePrefixOfAnAddress() {
        assertEquals("10.77.0.0", JawnVpnRoster.network24("10.77.0.4"));
        assertEquals("100.64.0.0", JawnVpnRoster.network24("100.64.0.9"));
        assertEquals("", JawnVpnRoster.network24(""));
    }

    @Test
    public void aRowWithAPinnedKeyAndAddressBecomesAPeer() {
        String[] row = {
                "ks5", "sig-ks5", pemFor(keyBytes()), "", "100.64.0.3", "10.77.0.3", "active"
        };
        JawnVpnRoster.Peer peer = JawnVpnRoster.parseRow(row, "sig-phone");
        assertNotNull(peer);
        assertEquals("ks5", peer.name);
        assertEquals("100.64.0.3", peer.ip);
        assertEquals(hex(keyBytes()), peer.peerId);
        assertEquals("10.77.0.3:41820", peer.endpoint);
        assertEquals("100.64.0.3/32", peer.prefix);
        assertTrue(peer.online);
    }

    @Test
    public void theSelfRowAndRowsWithoutAUsableKeyOrAddressAreSkipped() {
        String pem = pemFor(keyBytes());
        assertNull("this device's own row is not a peer",
                JawnVpnRoster.parseRow(new String[] {
                        "Phone", "sig-phone", pem, "", "100.64.0.2", "10.77.0.2", "active" }, "sig-phone"));
        assertNull("no pinned key",
                JawnVpnRoster.parseRow(new String[] {
                        "guest", "sig-guest", "", "", "100.64.0.9", "10.77.0.9", "active" }, "sig-phone"));
        assertNull("no address",
                JawnVpnRoster.parseRow(new String[] {
                        "x", "sig-x", pem, "", "", "", "active" }, "sig-phone"));
        assertNull(JawnVpnRoster.parseRow(new String[] { "short" }, "sig-phone"));

        String[][] rows = {
                { "ks5", "sig-ks5", pem, "", "100.64.0.3", "10.77.0.3", "active" },
                { "Phone", "sig-phone", pem, "", "100.64.0.2", "10.77.0.2", "active" },
                { "hub", "sig-hub", pemFor(new byte[] { 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9,
                        9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 }), "", "100.64.0.1", "10.77.0.1", "away" },
        };
        List<JawnVpnRoster.Peer> peers = JawnVpnRoster.peers(rows, "sig-phone");
        assertEquals(2, peers.size());
        assertEquals("100.64.0.2", JawnVpnRoster.selfAddress(rows, "sig-phone"));
        assertEquals("", JawnVpnRoster.selfAddress(rows, "sig-stranger"));
    }

    @Test
    public void theResolverRowAnswersDnsAndTheExitRowCarriesTheGrant() {
        String[][] rows = {
                { "ks5", "sig-ks5", pemFor(keyBytes()), "", "100.64.0.3", "10.77.0.3", "active" },
                { "hub", "sig-hub", pemFor(new byte[] { 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
                        7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7 }), "", "100.64.0.1", "10.77.0.1", "active" },
        };
        List<JawnVpnRoster.Peer> peers = JawnVpnRoster.peers(rows, "sig-phone");
        assertEquals("100.64.0.1", JawnVpnRoster.resolverAddress(peers, ""));
        assertEquals("100.64.0.1", JawnVpnRoster.resolverAddress(peers, "hub"));
        assertEquals("", JawnVpnRoster.resolverAddress(peers, "nobody"));
        assertEquals("100.64.0.3", JawnVpnRoster.exitAddress(peers, "100.64.0.3", ""));
        assertEquals("100.64.0.1", JawnVpnRoster.exitAddress(peers, "100.64.0.99", ""));
        assertEquals("", JawnVpnRoster.exitAddress(peers, "", "nobody"));

        String json = JawnVpnRoster.peersJson(peers, "100.64.0.3");
        assertTrue(json.contains("\"ip\":\"100.64.0.3\""));
        assertTrue(json.contains("\"name\":\"ks5\""));
        assertTrue(json.contains("\"exit\":true"));
        assertTrue(json.contains("\"id\":\"" + hex(keyBytes()) + "\""));
        assertTrue(json.contains("\"addr\":\"10.77.0.3:41820\""));
        assertTrue(json.contains("\"epoch\":1"));
        assertTrue(json.contains("\"prefixes\":[\"100.64.0.3/32\"]"));
        assertTrue(json.contains("\"name\":\"hub\""));
        assertTrue(json.contains("\"exit\":false"));
        assertTrue(json.startsWith("[") && json.endsWith("]"));
        assertEquals("[]", JawnVpnRoster.peersJson(null, ""));
    }

    @Test
    public void aGuestGetsNoDnsAndTheResolverRowAnswersForADevice() {
        String[][] rows = {
                { "hub", "sig-hub", pemFor(new byte[] { 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5,
                        5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5, 5 }), "", "100.64.0.1", "10.77.0.1", "active" },
                { "ks5", "sig-ks5", pemFor(keyBytes()), "", "100.64.0.3", "10.77.0.3", "active" },
        };
        List<JawnVpnRoster.Peer> peers = JawnVpnRoster.peers(rows, "sig-phone");

        JawnVpnRoster.Join guest = JawnVpnRoster.resolve(peers, "", "");
        assertTrue("no roster row of its own is a guest", guest.guest);
        assertEquals("a guest gets no DNS", "", guest.dns);
        assertEquals("100.64.0.1", guest.exit);

        JawnVpnRoster.Join device = JawnVpnRoster.resolve(peers, "100.64.0.2", "");
        assertFalse(device.guest);
        assertEquals("the resolver row's house VPN address is the DNS server", "100.64.0.1", device.dns);
        assertEquals("100.64.0.0", device.route);
        assertEquals("the resolver row carries the exit grant", "100.64.0.1", device.exit);

        JawnVpnRoster.Join chosen = JawnVpnRoster.resolve(peers, "100.64.0.2", "100.64.0.3");
        assertEquals("a chosen exit the roster has wins the grant", "100.64.0.3", chosen.exit);
    }
}

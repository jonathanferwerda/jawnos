package com.jawnos.app;

import android.content.Context;
import android.database.Cursor;
import android.database.sqlite.SQLiteDatabase;

import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.util.ArrayList;
import java.util.List;

/**
 * The Android side of the roster join (job 00001382, parent 00001361): reads
 * the house roster ({@code remote_machines}) from the database this device
 * carries ({@link JawnLauncher#getJawnDirPath}), parses it with the pure
 * {@link JawnVpnRoster} and stores the plan the service and the native client
 * use. Read-only: the join never writes the roster or the house's config.
 */
public final class JawnVpnJoin {
    private JawnVpnJoin() {
    }

    /** The roster rows in {@link JawnVpnRoster#COLUMNS} order, or none when
     *  the device has no database yet (a fresh phone is provisioned first). */
    public static String[][] rosterRows(Context context) {
        File db = new File(JawnLauncher.getJawnDirPath(context), "database/jawnos.db");
        if (!db.isFile()) return new String[0][];
        SQLiteDatabase handle = null;
        Cursor cursor = null;
        List<String[]> rows = new ArrayList<>();
        try {
            handle = SQLiteDatabase.openDatabase(db.getAbsolutePath(), null,
                    SQLiteDatabase.OPEN_READONLY);
            StringBuilder cols = new StringBuilder();
            for (String column : JawnVpnRoster.COLUMNS) {
                if (cols.length() > 0) cols.append(", ");
                cols.append(column);
            }
            cursor = handle.rawQuery("SELECT " + cols + " FROM remote_machines", null);
            while (cursor.moveToNext()) {
                String[] row = new String[JawnVpnRoster.COLUMNS.length];
                for (int i = 0; i < row.length; i++) {
                    row[i] = cursor.isNull(i) ? "" : cursor.getString(i);
                }
                rows.add(row);
            }
        } catch (Exception e) {
            JawnLog.append("vpn: the roster could not be read (" + e.getClass().getSimpleName() + ")");
        } finally {
            if (cursor != null) {
                try { cursor.close(); } catch (Exception ignored) { }
            }
            if (handle != null) {
                try { handle.close(); } catch (Exception ignored) { }
            }
        }
        return rows.toArray(new String[0][]);
    }

    /** This device's signatorial from the house config.json (the same value
     *  the roster row carries), or "" when the config is not there yet. */
    public static String signatorial(Context context) {
        File file = new File(JawnLauncher.getJawnDirPath(context), "config.json");
        if (!file.isFile()) return "";
        try (BufferedReader reader = new BufferedReader(new FileReader(file))) {
            StringBuilder text = new StringBuilder();
            String line;
            while ((line = reader.readLine()) != null) text.append(line);
            return new JSONObject(text.toString()).optString("signatorial", "").trim();
        } catch (Exception e) {
            return "";
        }
    }

    /**
     * Resolve the roster into the controller's plan: this device's house VPN
     * address, the peers (id from each row's pinned Ed25519 pubkey, address,
     * UDP endpoint, host prefix, online), the exit-node grant (the chosen
     * exit when the roster has it, else the resolver/hub row) and the house
     * resolver's VPN address as DNS - none for a device with no roster row of
     * its own (a guest is refused by the resolver, so it gets no DNS).
     *
     * <p>Returns a small JSON report: {@code {ok, peers, address, exit, dns, guest}}.
     */
    public static String join(Context context) {
        String self = signatorial(context);
        String[][] rows = rosterRows(context);
        List<JawnVpnRoster.Peer> peers = JawnVpnRoster.peers(rows, self);
        String address = JawnVpnRoster.selfAddress(rows, self);
        JawnVpnRoster.Join join = JawnVpnRoster.resolve(peers, address, JawnVpnController.getExit(context));
        String exit = join.exit;
        String plan = JawnVpnRoster.peersJson(peers, exit);
        boolean ok = JawnVpnController.setPlan(context, plan, join.dns, join.route, join.guest);
        if (ok && !join.address.isEmpty()) JawnVpnController.setAddress(context, join.address);
        if (ok && !exit.isEmpty() && JawnVpnController.getExit(context).isEmpty()) {
            JawnVpnController.setExitNode(context, exit);
        }
        JawnLog.append("vpn: roster join " + peers.size() + " peer(s), exit " + exit
                + (join.guest ? " (guest: no DNS)" : ", dns " + join.dns));
        try {
            JSONObject report = new JSONObject();
            report.put("ok", ok);
            report.put("peers", peers.size());
            report.put("address", join.address);
            report.put("exit", exit);
            report.put("dns", join.dns);
            report.put("guest", join.guest);
            return report.toString();
        } catch (Exception e) {
            return "{\"ok\":" + ok + "}";
        }
    }
}

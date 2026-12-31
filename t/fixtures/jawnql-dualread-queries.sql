-- jawnql slice 10 dual-read house read workload (job 00000890).
-- Read-only SELECT statements, one per semicolon, no bind placeholders: the same
-- statements run against the SQLite copy and the jawnql engine adapter.
-- Single-table shapes the engine bench lowers today plus one JSON1 query and
-- one LIKE scan; scripts/jawnql_dualread.pl reports per-query status/blockers.
SELECT count(*) FROM appointments;
SELECT app, status, timestamp FROM appointments ORDER BY timestamp DESC LIMIT 20;
SELECT count(*) FROM settings;
SELECT setting, value FROM settings WHERE app = '__president' ORDER BY setting LIMIT 20;
SELECT id, setting FROM settings WHERE setting LIKE 'payment%' LIMIT 20;
SELECT uuid, name, status FROM people ORDER BY name LIMIT 20;
SELECT count(*) FROM notes;
SELECT uuid, app, status FROM notes ORDER BY timestamp DESC LIMIT 20;
SELECT uuid, subject, status FROM mailbox ORDER BY server_time DESC LIMIT 20;
SELECT uuid, CASE WHEN json_valid(data) THEN json_extract(data, '$.status') END FROM appointments WHERE json_valid(data) LIMIT 20;

-- The JSON columns (data, formulas, measures, options, duties, taxes) are
-- declared DOCUMENT (jawnql decision 22): a fresh SQLite box stores JSON text
-- in them (NUMERIC affinity, no coercion of objects/arrays), while the jawnql
-- schema and typed import treat them as canonical JDoc values. JSON1 functions
-- and the steps_* views below work over both legacy JSON text and native JDoc.
CREATE TABLE "appointments" (
app VARCHAR(500),
timestamp VARCHAR(25),
data DOCUMENT,
type VARCHAR(500),
account VARCHAR(500),
amount VARCHAR(25),
unit VARCHAR(250),
duration VARCHAR(500),
status VARCHAR(100),
notes LONGTEXT,
start_notes LONGTEXT,
end_notes LONGTEXT,
vendor VARCHAR(500),
tax VARCHAR(500),
quantity VARCHAR(255),
total VARCHAR(500),
item LONGTEXT,
server_time VARCHAR(500),
file LONGTEXT,
device VARCHAR(255)
, project VARCHAR(500), pos VARCHAR(25), club VARCHAR(500), warranty varchar(500), source VARCHAR(25), formulas DOCUMENT, position VARCHAR(25), toggle bool, uuid VARCHAR(255) unique, ticket_uuid VARCHAR(255) unique, browser_tab_id VARCHAR(500), seen VARCHAR(5), model LONGTEXT, option LONGTEXT, movement VARCHAR(25), aux VARCHAR(25), aux_description VARCHAR(500), state VARCHAR(25), has_tax VARCHAR(5), has_totes VARCHAR(5), ost VARCHAR(25), balance VARCHAR(25), measures DOCUMENT, manufacturer LONGTEXT, encryption_standard VARCHAR(25), options DOCUMENT, source_uuid VARCHAR(255), currency VARCHAR(10), stop_seen VARCHAR(5), stop_timestamp VARCHAR(255), duties DOCUMENT, next_duty VARCHAR(255), subtype VARCHAR(255), app_uuid VARCHAR(255), autostop VARCHAR(10), taxes DOCUMENT, tax_exemption VARCHAR(255), refund_of VARCHAR(255), refund_direction VARCHAR(10));
CREATE TABLE "backups" (
timestamp LONGTEXT,
server_time LONGTEXT,
signatorial LONGTEXT,
destination LONGTEXT
, size VARCHAR(255), reason VARCHAR(25), warranty varchar(25), uuid VARCHAR(255) unique, columns recipient VARCHAR(500), recipient VARCHAR(500), ost VARCHAR(25), enc_file VARCHAR(255));
CREATE TABLE "cache" (
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			app LONGTEXT,
			context VARCHAR(255)
		, warranty VARCHAR(25), subcontext VARCHAR(25), device VARCHAR(10), uuid VARCHAR(255) unique, ost VARCHAR(25), data BLOB);
CREATE TABLE "crypto_address" (
			uuid VARCHAR(255) unique,
			server_time VARCHAR(255),
			ost VARCHAR(25),
			app VARCHAR(255),
			asset VARCHAR(25),
			network VARCHAR(255),
			address VARCHAR(255) unique,
			derivation VARCHAR(25),
			addr_index INTEGER,
			path VARCHAR(255),
			invoice_uuid VARCHAR(255),
			issued_at VARCHAR(25));
CREATE INDEX idx1_crypto_address on crypto_address (app, addr_index);
CREATE INDEX idx2_crypto_address on crypto_address (invoice_uuid);
CREATE TABLE "continent" (
latitude VARCHAR(25),
longitude VARCHAR(25),
accuracy VARCHAR(5),
timestamp VARCHAR(25),
operator VARCHAR(255),
operator_door LONGTEXT,
server_time VARCHAR(500), uuid VARCHAR(255) unique, type VARCHAR(25), scope VARCHAR(25), app VARCHAR(500), warranty VARCHAR(25), ost VARCHAR(25), signatorial VARCHAR(500), speed VARCHAR(25), altitude VARCHAR(25));
CREATE TABLE "devices" (
protocol VARCHAR(25),
timestamp VARCHAR(50),
hostname VARCHAR(255),
port VARCHAR(25)
, uname VARCHAR(1000), address VARCHAR(255), mac VARCHAR(500), name VARCHAR(255), ws LONGTEXT, server_time VARCHAR(25), president VARCHAR(500), manager_password VARCHAR(500), uuid VARCHAR(255) unique, domain VARCHAR(255), room VARCHAR(255), ost VARCHAR(25), chip_ids LONGTEXT);
CREATE TABLE "magazine" (
			uuid VARCHAR(255) unique,
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			category VARCHAR(25),
			content LONGTEXT,
			text_colour VARCHAR(10),
			background_colour VARCHAR(10),
			manager_file VARCHAR(500),
			status VARCHAR(25),
			title VARCHAR(255)
		, warranty VARCHAR(255), image LONGTEXT, teaser VARCHAR(100), ost VARCHAR(25));
CREATE TABLE "mailbox" (
			uuid VARCHAR(255) unique,
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			body LONGTEXT,
			app VARCHAR(2000),
			manager_file VARCHAR(500),
			status VARCHAR(25)
		, project VARCHAR(255), club VARCHAR(255), team VARCHAR(255), community VARCHAR(255), contact VARCHAR(255), account VARCHAR(255), person VARCHAR(255), institution VARCHAR(255), government VARCHAR(255), corporation VARCHAR(255), place VARCHAR(255), vendor VARCHAR(255), event VARCHAR(255), ost VARCHAR(25), phone VARCHAR(25), email VARCHAR(255), subject VARCHAR(1000), attachments LONGTEXT, from_email VARCHAR(255), file LONGTEXT, sender VARCHAR(25), email_server VARCHAR(255), conversation_uuid VARCHAR(255), cc VARCHAR(1000), bcc VARCHAR(1000), seen VARCHAR(10), starred VARCHAR(10), thread VARCHAR(255), message_id VARCHAR(255), in_reply_to VARCHAR(255), thread_refs LONGTEXT);
CREATE TABLE "pen_messages" (
			uuid VARCHAR(255) unique,
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			body LONGTEXT,
			app VARCHAR(2000),
			manager_file VARCHAR(500),
			status VARCHAR(25)
		, contact VARCHAR(255), person VARCHAR(255), ost VARCHAR(25), subject VARCHAR(1000), attachments LONGTEXT, conversation_uuid VARCHAR(255), cc VARCHAR(1000), seen VARCHAR(10), starred VARCHAR(10));
CREATE TABLE "model" (
			app VARCHAR(500),
			name VARCHAR(500),
			price VARCHAR(25),
			characteristics LONGTEXT,
			timestamp VARCHAR(25),
			server_time VARCHAR(25),
			uuid VARCHAR(255) unique,
			files LONGTEXT
		, cost VARCHAR(25), description VARCHAR(2000), discount VARCHAR(25), markup VARCHAR(25), ost VARCHAR(25), manufacturer VARCHAR(255), def VARCHAR(10), quantity VARCHAR(10), unit VARCHAR(10), save_app VARCHAR(10), file LONGTEXT, delay_start VARCHAR(255), delay_stop VARCHAR(255), def_month VARCHAR(500), def_day VARCHAR(500), def_hour VARCHAR(500), def_wday VARCHAR(500));
CREATE TABLE "neighbour_link" (
			uuid VARCHAR(255) unique,
			initiator VARCHAR(255),
			connections LONGTEXT,
			server_time VARCHAR(255),
			initiated VARCHAR(255),
			status VARCHAR(25)
		, ost VARCHAR(25), credential LONGTEXT, name VARCHAR(255));
CREATE TABLE "notes" (
			uuid VARCHAR(255) unique,
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			app VARCHAR(255),
			device VARCHAR(255),
			text LONGTEXT,
			ost VARCHAR(25), category VARCHAR(255), status VARCHAR(255) default 'open');
CREATE TABLE "notifications" (
			timestamp VARCHAR(255),
			message VARCHAR(500),
			title VARCHAR(255),
			tag VARCHAR(500),
			key VARCHAR(500),
			id INT,
			image VARCHAR(500)
		, uuid VARCHAR(255) unique, server_time VARCHAR(50), ost VARCHAR(25), role VARCHAR(100), app VARCHAR(255), conversation VARCHAR(255));
CREATE TABLE "option" (
			app VARCHAR(500),
			name VARCHAR(500),
			price VARCHAR(25),
			characteristics LONGTEXT,
			timestamp VARCHAR(25),
			server_time VARCHAR(25),
			uuid VARCHAR(255) unique,
			files LONGTEXT
		, cost VARCHAR(25), description VARCHAR(2000), discount VARCHAR(25), markup VARCHAR(25), ost VARCHAR(25), manufacturer VARCHAR(255), def VARCHAR(10), quantity VARCHAR(10), unit VARCHAR(10), save_app VARCHAR(10), file LONGTEXT, delay_start VARCHAR(255), delay_stop VARCHAR(255), def_month VARCHAR(500), def_day VARCHAR(500), def_hour VARCHAR(500), def_wday VARCHAR(500));
CREATE TABLE "option_category" (
			supplier VARCHAR(500),
			app VARCHAR(500),
			name VARCHAR(500),
			multi VARCHAR(5),
			timestamp VARCHAR(25),
			server_time VARCHAR(25),
			uuid VARCHAR(255) unique,
			characteristics VARCHAR(500)
		, price VARCHAR(25), category VARCHAR(255), cost VARCHAR(25), description VARCHAR(2000), discount VARCHAR(25), markup VARCHAR(25), ost VARCHAR(25), manufacturer VARCHAR(255), def VARCHAR(10), quantity VARCHAR(10), unit VARCHAR(10), save_app VARCHAR(10), file LONGTEXT, delay_start VARCHAR(255), delay_stop VARCHAR(255), def_month VARCHAR(500), def_day VARCHAR(500), def_hour VARCHAR(500), def_wday VARCHAR(500));
CREATE TABLE "remote_machines" (
			uuid VARCHAR(255) unique,
			ip VARCHAR(25),
			mac VARCHAR(25),
			timestamp VARCHAR(25),
			server_time VARCHAR(25),
			connected VARCHAR(25),
			status VARCHAR(25),
			log LONGTEXT
		, port VARCHAR(19), buttons VARCHAR(500), manager VARCHAR(255), data LONGTEXT, signatorial VARCHAR(500), cookie LONGTEXT(500), connection VARCHAR(10), nic VARCHAR(25), deletions LONGTEXT, ws_port VARCHAR(10), fqdn VARCHAR(255), ws_auth VARCHAR(500), manager_file VARCHAR(255), additions LONGTEXT, edits LONGTEXT, device VARCHAR(20), ost VARCHAR(25), hostname VARCHAR(255), tunnel VARCHAR(25), mirrors LONGTEXT, network LONGTEXT, tailnet_ip VARCHAR(25), pseudonyms LONGTEXT, dock_port VARCHAR(15), archive_dir LONGTEXT, archive LONGTEXT, backup_quota VARCHAR(10), version VARCHAR(25), sync_cursor VARCHAR(50), pubkey LONGTEXT, privilege VARCHAR(25), grant_scope VARCHAR(25), grant_expires VARCHAR(25), crest_uuid VARCHAR(255), crest_cosig LONGTEXT, pubkey_kind VARCHAR(40), pubkey_ml_dsa LONGTEXT, ollama_models LONGTEXT);
CREATE TABLE IF NOT EXISTS routers (
	uuid VARCHAR(255) unique,
	ip VARCHAR(64),
	mac VARCHAR(64),
	nic VARCHAR(64),
	name VARCHAR(255),
	model VARCHAR(255),
	manager VARCHAR(255),
	last_seen VARCHAR(25),
	timestamp VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE TABLE IF NOT EXISTS paired_devices (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	pubkey LONGTEXT,
	bio_pubkey LONGTEXT,
	privilege VARCHAR(25),
	status VARCHAR(25),
	timestamp VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25),
	last_seen VARCHAR(25),
	agent VARCHAR(500),
	kind VARCHAR(25),
	app_kind VARCHAR(16),
	app_pubkey LONGTEXT,
	person_uuid VARCHAR(255),
	share_pubkey VARCHAR(255),
	share_pubkey_kem TEXT
);
CREATE TABLE IF NOT EXISTS people (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	privilege VARCHAR(25),
	status VARCHAR(25),
	created VARCHAR(255),
	ost VARCHAR(25),
	server_time VARCHAR(255),
	app VARCHAR(255),
	roles LONGTEXT,
	pin_hash VARCHAR(255),
	pin_salt VARCHAR(255),
	pin_set_at VARCHAR(25),
	till_token_hash VARCHAR(255),
	till_token_at VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx3_people on people (till_token_hash);
CREATE UNIQUE INDEX IF NOT EXISTS idx4_people_app ON people (app) WHERE status = 'active' AND app IS NOT NULL AND app <> '';
CREATE TABLE IF NOT EXISTS voice_profile (
	uuid VARCHAR(255) unique,
	person_uuid VARCHAR(255),
	embedding LONGTEXT,
	dim INTEGER,
	model VARCHAR(255),
	mic VARCHAR(255),
	source VARCHAR(25),
	created VARCHAR(25),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_voice_profile on voice_profile (person_uuid);
CREATE TABLE IF NOT EXISTS face_profile (
	uuid VARCHAR(255) unique,
	person_uuid VARCHAR(255),
	embedding LONGTEXT,
	dim INTEGER,
	model VARCHAR(255),
	source VARCHAR(25),
	created VARCHAR(25),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_face_profile on face_profile (person_uuid);
CREATE TABLE IF NOT EXISTS roles (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	department VARCHAR(255),
	permissions LONGTEXT,
	builtin INTEGER,
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE TABLE IF NOT EXISTS device_requests (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	pubkey LONGTEXT,
	agent VARCHAR(500),
	code VARCHAR(25),
	status VARCHAR(25),
	device_uuid VARCHAR(255),
	remote_address VARCHAR(255),
	timestamp VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25),
	kind VARCHAR(16),
	app_pubkey LONGTEXT,
	app_kind VARCHAR(16)
);
CREATE TABLE IF NOT EXISTS house_key_shares (
	uuid VARCHAR(255) unique,
	set_id VARCHAR(255),
	share_index INTEGER,
	holder_person VARCHAR(255),
	holder_device VARCHAR(255),
	alg VARCHAR(25),
	wrapped LONGTEXT,
	status VARCHAR(25),
	created VARCHAR(255),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE TABLE IF NOT EXISTS house_key_share_requests (
	uuid VARCHAR(255) unique,
	code VARCHAR(25),
	asker_pubkey VARCHAR(255),
	asker_pubkey_kem TEXT,
	name VARCHAR(255),
	need INTEGER,
	available INTEGER,
	set_id VARCHAR(255),
	status VARCHAR(25),
	created VARCHAR(255),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE TABLE IF NOT EXISTS house_key_share_releases (
	uuid VARCHAR(255) unique,
	request_uuid VARCHAR(255),
	set_id VARCHAR(255),
	share_index INTEGER,
	holder_device VARCHAR(255),
	wrapped LONGTEXT,
	created VARCHAR(255),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE TABLE "security" (
level VARCHAR(255),
credential VARCHAR(255),
server_time VARCHAR(255), 
timestamp VARCHAR(255),
database VARCHAR(255)
, uuid VARCHAR(255) unique, ost VARCHAR(25));
CREATE TABLE "settings" (
setting VARCHAR(50),
value VARCHAR(50),
timestamp VARCHAR(25),
id INT AUTO_INCREMENT PRIMARY KEY,
app VARCHAR(50),
server_time VARCHAR(500),
device VARCHAR(255)
	, browser_tab_id VARCHAR(255), uuid VARCHAR(255) unique, ost VARCHAR(25), subsetting VARCHAR(255), seed VARCHAR(5));
CREATE TABLE "subcategory" (
			supplier VARCHAR(500),
			app VARCHAR(500),
			name VARCHAR(500),
			multi VARCHAR(5),
			price VARCHAR(25),
			timestamp VARCHAR(25),
			server_time VARCHAR(25),
			uuid VARCHAR(255) unique,
			characteristics VARCHAR(500)
		, category VARCHAR(255), cost VARCHAR(25), ost VARCHAR(25), description VARCHAR(2000), discount VARCHAR(25), markup VARCHAR(25), manufacturer VARCHAR(255), def VARCHAR(10), quantity VARCHAR(10), unit VARCHAR(10), save_app VARCHAR(10), file LONGTEXT, delay_start VARCHAR(255), delay_stop VARCHAR(255), def_month VARCHAR(500), def_day VARCHAR(500), def_hour VARCHAR(500), def_wday VARCHAR(500));
CREATE TABLE "tickets" (
			uuid VARCHAR(255) unique,
			warranty VARCHAR(25),
			name VARCHAR(255),
			projects LONGTEXT,
			accounts LONGTEXT			
		, timestamp VARCHAR(25), server_time VARCHAR(25), url VARCHAR(500), image LONGTEXT, privilege VARCHAR(10), status VARCHAR(25), verification VARCHAR(1000), duration VARCHAR(1000), app VARCHAR(1000), password VARCHAR(255), browser_tab_id VARCHAR(255), project VARCHAR(255), port VARCHAR(10), ip VARCHAR(255), secret VARCHAR(500), nic VARCHAR(255), suds VARCHAR(500), debriefer LONGTEXT, approval_rating VARCHAR(500), information VARCHAR(2500), ost VARCHAR(25), access_log LONG_TEXT, person_uuid VARCHAR(255), peer_signatorial VARCHAR(255), crest_uuid VARCHAR(255));
CREATE TABLE "websites" (
url VARCHAR(500),
content LONGTEXT,
illegal_content LONGTEXT,
timestamp,
app VARCHAR(500),
internal_url VARCHAR(50), server_time VARCHAR(25), warranty VARCHAR(25), uuid VARCHAR(255) unique, ost VARCHAR(25));
CREATE TABLE "usage_sessions" (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	kind VARCHAR(16),
	key_name VARCHAR(500),
	started_at VARCHAR(25),
	ended_at VARCHAR(25),
	idle_ms VARCHAR(25),
	source VARCHAR(25),
	hostname VARCHAR(500),
	title VARCHAR(1000),
	url VARCHAR(2000),
	server_time VARCHAR(25),
	ost VARCHAR(25));
CREATE TABLE "websocket_messages" (
timestamp VARCHAR(255),
server_time VARCHAR(255),
message LONGTEXT,
destination VARCHAR(255),
origin VARCHAR(255),
status VARCHAR(25)
, app VARCHAR(5000), environment VARCHAR(25), sent_count VARCHAR(25), uuid VARCHAR(255) unique, tally INT, ost VARCHAR(25), patience VARCHAR(5));
CREATE TABLE "websockets" (
timestamp VARCHAR(255),
server_time VARCHAR(255),
message LONGTEXT,
app LONGTEXT,
uuid VARCHAR(255) unique
, connection_id VARCHAR(255), browser_tab_id VARCHAR(255), browser_tab VARCHAR(255), hostname VARCHAR(500), connected VARCHAR(25), user_agent LONGTEXT, local_address VARCHAR(25), remote_address VARCHAR(25), type VARCHAR(25), windows LONGTEXT, room VARCHAR(255), db VARCHAR(255), music_data LONGTEXT, jp_data LONGTEXT, random_string VARCHAR(500), warranty VARCHAR(25), href VARCHAR(500), pathname VARCHAR(500), cookie LONGTEXT, ost VARCHAR(25), ticket_uuid VARCHAR(255), revision VARCHAR(255));
-- One row per desktop window transition (open, close, minimize, restore). A
-- websockets row keeps only the latest layout snapshot, so the day's window flow
-- is read from these events instead. The time columns are text; the indexes
-- below cast them the way the queries do. device_id is the browser's own
-- persisted identity: one id across that browser's reloads and tabs, unlike
-- hostname (the server's name, shared by every browser on this box) and
-- browser_tab_id (one per tab). It is empty on rows written before it existed.
CREATE TABLE "window_events" (
uuid VARCHAR(255) unique,
window_id VARCHAR(255),
browser_tab_id VARCHAR(255),
device_id VARCHAR(255),
app VARCHAR(500),
event VARCHAR(25),
timestamp VARCHAR(25),
server_time VARCHAR(255),
hostname VARCHAR(500),
user_agent LONGTEXT,
room VARCHAR(255),
warranty VARCHAR(25),
ost VARCHAR(25));
CREATE TABLE tunnels (
			server_time VARCHAR(255),
			ost VARCHAR(255),
			device VARCHAR(255),
			timestamp VARCHAR(255),
			ip VARCHAR(255),
			in_port VARCHAR(5),
			out_port VARCHAR(5),
			name VARCHAR(255),
			warranty VARCHAR(255),
			priority VARCHAR(5),
			status VARCHAR(25),
			process_id VARCHAR(10),
			signatorial VARCHAR(500),
			direction VARCHAR(7),
			uuid VARCHAR(50)
		, batch_uuid VARCHAR(255), domain VARCHAR(255), host VARCHAR(500), failures INT);
CREATE TABLE warehouse (
			timestamp VARCHAR(255),
			server_time VARCHAR(255),
			item VARCHAR(500),
			model LONGTEXT,
			options LONGTEXT,
			uuid VARCHAR(500),
			ost VARCHAR(255),
			device VARCHAR(100),
			quantity VARCHAR(25),
			unit VARCHAR(255),
			data LONGTEXT,
			serial_number VARCHAR(1000),
			batch_uuid VARCHAR(255),
			app_uuid VARCHAR(255)
		, place VARCHAR(500), type VARCHAR(25), project VARCHAR(255), account VARCHAR(255), warranty VARCHAR(25), kind VARCHAR(25), app VARCHAR(255), movement VARCHAR(25), vendor VARCHAR(255), manufacturer VARCHAR(255), currency VARCHAR(25), amount VARCHAR(25), tax VARCHAR(25), aux VARCHAR(25), total VARCHAR(25), duration VARCHAR(25), notes LONGTEXT, state VARCHAR(25), source_uuid VARCHAR(255));
-- Peer sync merges a row by its uuid; warehouse grows to tens of thousands
-- of rows, so without this index every merged row scans the whole table.
CREATE INDEX idx7_warehouse on warehouse (uuid);
CREATE INDEX idx1_tunnels on tunnels (signatorial);
CREATE INDEX idx3_settings on settings (setting,value);
CREATE INDEX idx4_settings on settings (setting,device,value);
CREATE INDEX idx2_appts on appointments (app,timestamp);
CREATE INDEX idx7_appts on appointments (timestamp,seen);
CREATE INDEX idx8_appts on appointments (timestamp, stop_timestamp, seen, stop_seen);
CREATE INDEX idx9_appts on appointments (stop_timestamp,stop_seen);
CREATE INDEX idx10_appts on appointments (duties,next_duty);
CREATE INDEX idx11_appts on appointments (app,server_time,status);
CREATE INDEX IF NOT EXISTS idx15_appts on appointments (account);
-- The alarm's five-second silence reconciliation asks for closed sessions whose
-- stop is at or after the oldest open start. stop_timestamp is text, so the query
-- casts it; without an expression index SQLite walks every stop row (114k on the
-- house box) and sorts, which was the alarm worker's whole resting CPU bill. The
-- partial index holds only rows that have both fields and serves the range and
-- the order in one seek. Silence.pm's lookup ranges on this expression.
CREATE INDEX IF NOT EXISTS idx16_appts on appointments (cast(stop_timestamp as integer))
	WHERE stop_seen is not null and stop_timestamp is not null;
-- The daily appointment rollup: one row per house-zone day, app and type, so
-- "how much time programming this week" or "what time do I usually start
-- dinner" is a small indexed read instead of a scan of the whole log. total_ms
-- is the sum of max(0, stop_timestamp - timestamp) for the rows that have both;
-- count counts every row on that day, stopped or not. Rollup.pm refreshes it (the
-- jawncode tick keeps the last two days current) and scripts/rollup_refresh.pl
-- can rebuild it. The unique index makes a refresh an INSERT OR REPLACE and is
-- also the query path for a day/app/type read.
CREATE TABLE IF NOT EXISTS appointments_daily (
	day VARCHAR(10),
	app VARCHAR(500),
	type VARCHAR(500),
	count INTEGER DEFAULT 0,
	total_ms INTEGER DEFAULT 0,
	first_ts VARCHAR(25),
	last_ts VARCHAR(25)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx1_appointments_daily on appointments_daily (day, app, type);
-- The steps views answer "how many steps did I take" from the health readings
-- an app logs in appointments.measures (a DOCUMENT column holding a JSON list,
-- JSON1 works over legacy JSON text and native JDoc (decision 22) and a reading carries steps and
-- its own timestamp or ts, falling back to the row's timestamp). appointments_daily
-- cannot sum a measure, and the typed engine cannot sum JSON, so these views are
-- the typed sources. They are views, not tables, so there is nothing to refresh
-- or sync.
--
-- The PERSON owns the readings, not an app: `steps_daily` is the whole person's
-- day, one row per house-zone day with the summed readings and how many
-- contributed, and it includes walking around the house. Its day is the same
-- local day the rollup's $ROW_DAY uses.
--
-- A walk or a drive is an ACTIVITY SESSION, a time window (a pos='action' row
-- with a start and a stop), not the owner of a reading. `steps_in_session` tags
-- each reading with the action session that encloses its instant, and
-- `steps_per_session` is the per-session rollup. A reading inside an overlap
-- belongs to the session with the LATEST start, so it appears once.
--
-- A reading that lands a little late (or early) still belongs to the session:
-- the window is widened by 120000 ms (2 minutes) before the start through 2
-- minutes after the stop. That buffer is named once as `session_buffer(ms)` in
-- `steps_in_session` and referenced from both sides of the window; the session's
-- own start and stop (and so its duration_ms) never include it.
--
-- `steps_per_session` has a row for EVERY action session, with or without a
-- reading. `steps` is the measured sum (0 when there was no reading) and
-- `readings` its count. A session with no reading is estimated from the mean
-- rate of the sessions of the SAME session_app that do have readings:
-- `rate_per_min = sum(measured steps) / sum(measured duration minutes)`, and
-- `estimated_steps = round(rate_per_min * duration_ms / 60000)`. `steps_best`
-- is the measured `steps` when readings > 0, else `estimated_steps`, and
-- `estimated` marks the latter. An activity with no measured session at all has
-- no rate, so its estimate is null: it is excluded from a mean, never counted
-- as zero.
--
-- Implausible instants (before 2000 or after 2100) are left out so one bad row
-- cannot skew a mean; a row whose measures is not JSON is skipped by json_valid,
-- never parsed. Only a reading carrying $.steps contributes to any of these.
CREATE VIEW IF NOT EXISTS steps_daily AS
SELECT date(cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer) / 1000, 'unixepoch', 'localtime') AS day,
	sum(cast(json_extract(j.value, '$.steps') as integer)) AS steps,
	count(*) AS readings,
	max(cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer)) AS last_ts
FROM appointments a, json_each(a.measures) j
WHERE a.measures is not null and length(a.measures) > 2 and json_valid(a.measures)
	and cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer) between 946684800000 and 4102444800000
	and json_extract(j.value, '$.steps') is not null
GROUP BY day;
-- One row per step reading, tagged with the action session whose window encloses
-- its instant (widened by the named session_buffer on each side). `owner_app` is
-- the app that logged the reading; `session_app`, `session_uuid` and
-- `session_rowid` identify the walk/drive session, and are null when no session
-- encloses the reading. The correlated pick of w.rowid takes the session with the
-- latest start (rowid breaks a tie), so overlapping sessions never duplicate a
-- reading. A pos='idea' row is not a session; only pos='action' wins.
CREATE VIEW IF NOT EXISTS steps_in_session AS
WITH session_buffer(ms) AS (VALUES (120000))
SELECT r.ts AS ts,
	r.steps AS steps,
	r.owner_app AS owner_app,
	w.app AS session_app,
	w.uuid AS session_uuid,
	w.rowid AS session_rowid,
	cast(w.timestamp as integer) AS session_start,
	cast(w.stop_timestamp as integer) AS session_stop,
	date(cast(w.timestamp as integer) / 1000, 'unixepoch', 'localtime') AS session_day
FROM (
	SELECT cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), s.timestamp) as integer) AS ts,
		cast(json_extract(j.value, '$.steps') as integer) AS steps,
		s.app AS owner_app,
		s.rowid AS reading_rowid
	FROM appointments s, json_each(s.measures) j
	WHERE s.measures is not null and length(s.measures) > 2 and json_valid(s.measures)
		and cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), s.timestamp) as integer) between 946684800000 and 4102444800000
		and json_extract(j.value, '$.steps') is not null
) r
LEFT JOIN appointments w ON w.rowid = (
	SELECT w2.rowid FROM appointments w2
	WHERE w2.pos = 'action'
		and w2.rowid != r.reading_rowid
		and cast(w2.timestamp as integer) > 0
		and cast(w2.stop_timestamp as integer) >= cast(w2.timestamp as integer)
		and r.ts between cast(w2.timestamp as integer) - (SELECT ms FROM session_buffer)
			and cast(w2.stop_timestamp as integer) + (SELECT ms FROM session_buffer)
	ORDER BY cast(w2.timestamp as integer) desc, w2.rowid desc
	LIMIT 1
);
-- The per-session rollup: one row per action session, with or without a reading.
-- `steps` is the measured sum (0 when there was no reading) and `readings` its
-- count; `duration_ms` is the session's own start..stop, without the buffer.
-- `rate_per_min` is the activity's measured steps per minute, `estimated_steps`
-- the round of it over an unmeasured session's duration, `steps_best` the
-- measured value when there are readings else the estimate, and `estimated` is 1
-- when `steps_best` came from that estimate. A session of an activity with no
-- measured session at all has null estimated_steps/steps_best: nothing is
-- invented and a mean skips it rather than counting zero.
CREATE VIEW IF NOT EXISTS steps_per_session AS
WITH session_rows AS (
	SELECT w.rowid AS session_rowid,
		w.app AS session_app,
		w.uuid AS session_uuid,
		cast(w.timestamp as integer) AS session_start,
		cast(w.stop_timestamp as integer) AS session_stop,
		date(cast(w.timestamp as integer) / 1000, 'unixepoch', 'localtime') AS session_day,
		coalesce(r.steps, 0) AS steps,
		coalesce(r.readings, 0) AS readings,
		cast(w.stop_timestamp as integer) - cast(w.timestamp as integer) AS duration_ms
	FROM appointments w
	LEFT JOIN (
		SELECT session_rowid, sum(steps) AS steps, count(*) AS readings
		FROM steps_in_session
		WHERE session_rowid is not null
		GROUP BY session_rowid
	) r ON r.session_rowid = w.rowid
	WHERE w.pos = 'action'
		and cast(w.timestamp as integer) > 0
		and cast(w.stop_timestamp as integer) >= cast(w.timestamp as integer)
),
activity_rates AS (
	SELECT session_app,
		sum(steps) AS measured_steps,
		sum(duration_ms) AS measured_duration_ms
	FROM session_rows
	WHERE readings > 0
	GROUP BY session_app
),
scored AS (
	SELECT s.session_app AS session_app,
		s.session_uuid AS session_uuid,
		s.session_start AS session_start,
		s.session_stop AS session_stop,
		s.session_day AS session_day,
		s.steps AS steps,
		s.readings AS readings,
		s.duration_ms AS duration_ms,
		CASE WHEN a.measured_duration_ms > 0
			THEN a.measured_steps * 60000.0 / a.measured_duration_ms
			ELSE NULL END AS rate_per_min,
		CASE WHEN s.readings = 0 AND a.measured_duration_ms > 0
			THEN cast(round((a.measured_steps * 60000.0 / a.measured_duration_ms)
				* (s.duration_ms / 60000.0)) as integer)
			ELSE NULL END AS estimated_steps
	FROM session_rows s
	LEFT JOIN activity_rates a ON a.session_app = s.session_app
)
SELECT session_app AS session_app,
	session_uuid AS session_uuid,
	session_start AS session_start,
	session_stop AS session_stop,
	session_day AS session_day,
	steps AS steps,
	readings AS readings,
	duration_ms AS duration_ms,
	rate_per_min AS rate_per_min,
	estimated_steps AS estimated_steps,
	CASE WHEN readings > 0 THEN steps
		WHEN estimated_steps is not null THEN estimated_steps
		ELSE NULL END AS steps_best,
	CASE WHEN readings = 0 AND estimated_steps is not null THEN 1 ELSE 0 END AS estimated
FROM scored;
-- The time-of-day rollup answers "what time do I usually start dinner/lunch":
-- one row per app and kind, where kind is all, weekday or weekend. avg_start_min
-- is the mean local house-zone start minute of day (0..1439, rounded) over the
-- plausible PAST starts that contributed; count is how many did; first_ts/last_ts
-- are the earliest/latest raw epoch-ms timestamps. Future appointments are left
-- out (a plan is not a habit). Rollup.pm rebuilds it alongside appointments_daily
-- and the unique index makes that an INSERT OR REPLACE.
CREATE TABLE IF NOT EXISTS appointments_timeofday (
	app VARCHAR(500),
	kind VARCHAR(10),
	avg_start_min INTEGER DEFAULT 0,
	count INTEGER DEFAULT 0,
	first_ts VARCHAR(25),
	last_ts VARCHAR(25)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx1_appointments_timeofday on appointments_timeofday (app, kind);
-- The Guide's find reads the appointments log by app, file and notes. A LIKE
-- '%word%' over the whole 100k-row table is a scan; this external-content FTS5
-- table indexes those three columns against appointments.rowid, so a search is
-- a MATCH ... bm25. No SQL triggers: the write path keeps the index in step
-- (legacy_fts_maintain from the DAL under legacy_fts_trigger_free, default
-- on). The migration builds it once for a database that predates it and drops
-- any old triggers; scripts/find_fts_backfill.pl can check or force the build.
CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5(app, file, notes, content='appointments', content_rowid='rowid');
-- The six external-content triggers above/below in older houses were removed by
-- the trigger-free switch: the DAL (Key.pm legacy_fts_maintain) owns this index.
CREATE INDEX idx1_ws on websockets (app,browser_tab_id);
CREATE INDEX idx3_ws on websockets (app,browser_tab_id,remote_address);
CREATE INDEX idx2_ws on websockets (browser_tab_id);
-- the retained session's own reads: an app's sessions over time, any session
-- over time, and the warranty cull. The time columns are text, so the index
-- matches the cast the queries make; a plain-column index would not be used.
CREATE INDEX idx4_ws on websockets (app, cast(connected as integer));
CREATE INDEX idx5_ws on websockets (cast(connected as integer));
CREATE INDEX idx6_ws on websockets (cast(warranty as integer));
CREATE INDEX idx1_window_events on window_events (app, cast(timestamp as integer));
CREATE INDEX idx2_window_events on window_events (browser_tab_id, cast(timestamp as integer));
CREATE INDEX idx3_window_events on window_events (window_id, cast(timestamp as integer));
CREATE INDEX idx4_window_events on window_events (cast(warranty as integer));
-- The span reader groups by device and can filter by it over a time range, so
-- the index carries the identity first and the cast timestamp second.
CREATE INDEX idx5_window_events on window_events (device_id, cast(timestamp as integer));

CREATE TABLE "clothesline_opens" (
uuid VARCHAR(255) unique,
app VARCHAR(500),
timestamp VARCHAR(25),
rank VARCHAR(25),
wave VARCHAR(25),
lead VARCHAR(25),
in_head VARCHAR(25),
browser_tab_id VARCHAR(255),
device_id VARCHAR(255),
hostname VARCHAR(500),
server_time VARCHAR(255),
ost VARCHAR(25),
warranty VARCHAR(25));
CREATE INDEX idx1_clothesline_opens on clothesline_opens (app, cast(timestamp as integer));
CREATE INDEX idx2_clothesline_opens on clothesline_opens (cast(timestamp as integer));
CREATE INDEX idx3_clothesline_opens on clothesline_opens (cast(warranty as integer));
CREATE TABLE "clothesline_hangs" (
uuid VARCHAR(255) unique,
timestamp VARCHAR(25),
day_start VARCHAR(25),
profile VARCHAR(25),
pause VARCHAR(25),
current_wave VARCHAR(25),
wave_count VARCHAR(25),
source VARCHAR(25),
head TEXT,
hash VARCHAR(100),
browser_tab_id VARCHAR(255),
device_id VARCHAR(255),
hostname VARCHAR(500),
server_time VARCHAR(255),
ost VARCHAR(25),
warranty VARCHAR(25));
CREATE INDEX idx1_clothesline_hangs on clothesline_hangs (cast(timestamp as integer));
CREATE INDEX idx2_clothesline_hangs on clothesline_hangs (cast(warranty as integer));
CREATE INDEX idx2_continent on continent (app,uuid);
CREATE INDEX idx7_continent on continent (cast(timestamp as integer));
CREATE INDEX idx8_continent on continent (cast(latitude as real), cast(longitude as real), cast(timestamp as integer));
CREATE INDEX idx1_security on security (level);
CREATE INDEX idx2_security on security (level,server_time);
CREATE INDEX idx1_cache on cache (app,device,context,subcontext);
CREATE INDEX idx1_notes on notes (timestamp);
CREATE INDEX idx2_notes on notes (uuid);
-- The Notes app's free-text search reads `notes` by text and app. A LIKE
-- '%word%' cannot use an index and walks the table; this external-content FTS5
-- table indexes text and app against notes.rowid, and the triggers keep it in
-- step with every write through the DAL (legacy_fts_maintain), not SQL
-- triggers. `notes` has a uuid but no INTEGER PRIMARY KEY, so the write path
-- keys on rowid exactly as appointments' does. The migration builds it
-- once for a database that predates it; an engine without FTS5 has no table and
-- the callers keep the LIKE scan.
CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(text, app, content='notes', content_rowid='rowid');
-- No SQL triggers: the DAL (Key.pm legacy_fts_maintain) keeps this index in step.
CREATE INDEX idx1_backups on backups (signatorial,recipient);
CREATE INDEX idx1_mailbox on mailbox (contact);
CREATE INDEX idx2_mailbox on mailbox (community,club,team,project,account,person);
CREATE INDEX idx1_pen_messages on pen_messages (conversation_uuid);
CREATE INDEX idx2_pen_messages on pen_messages (contact, timestamp);
CREATE INDEX idx2_backups on backups (recipient,signatorial);
CREATE INDEX idx3_backups on backups (recipient,signatorial,ost,reason);
CREATE INDEX idx4_backups on backups (recipient,signatorial,reason);

CREATE TABLE IF NOT EXISTS staged_appointments (
	uuid VARCHAR(255) unique,
	staged_time VARCHAR(255),
	source VARCHAR(255),
	app VARCHAR(500),
	type VARCHAR(500),
	timestamp VARCHAR(25),
	title VARCHAR(500),
	notes LONGTEXT,
	data LONGTEXT,
	device VARCHAR(255),
	status VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25),
	duration VARCHAR(25),
	kind VARCHAR(25),
	target_uuid VARCHAR(255),
	changes LONGTEXT
);
CREATE INDEX IF NOT EXISTS idx1_staged on staged_appointments (status, staged_time);

-- The appointment's own change log: one row per applied change, with the
-- appointment's fields before and after as JSON (a null side is a create or a
-- delete). An undo is written as its own row, so the undo can be restored later.
CREATE TABLE IF NOT EXISTS appointment_log (
	uuid VARCHAR(255) unique,
	appointment_uuid VARCHAR(255),
	app VARCHAR(500),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25),
	device VARCHAR(255),
	source VARCHAR(25),
	kind VARCHAR(25),
	summary VARCHAR(500),
	before LONGTEXT,
	after LONGTEXT,
	undo_of VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx1_appointment_log on appointment_log (appointment_uuid, timestamp);
CREATE INDEX IF NOT EXISTS idx2_appointment_log on appointment_log (timestamp);

-- The sync bookkeeping tables. Manager.pl also creates these as a migration,
-- but President.pl reads sync_jobs at boot, before Manager runs, so a fresh
-- database built from this schema (and the factory seed made from it) must
-- carry them or the first boot dies on "no such table: sync_jobs".
CREATE TABLE IF NOT EXISTS sync_log (
	id INTEGER PRIMARY KEY AUTOINCREMENT,
	server_time VARCHAR(255),
	signatorial VARCHAR(500),
	tbl VARCHAR(255),
	app VARCHAR(255),
	uuid VARCHAR(255),
	scope VARCHAR(255),
	ost VARCHAR(255),
	additional LONGTEXT
);
CREATE TABLE IF NOT EXISTS sync_cursors (
	signatorial VARCHAR(500) PRIMARY KEY,
	cursor VARCHAR(50)
);
CREATE TABLE IF NOT EXISTS sync_jobs (
	uuid VARCHAR(255) PRIMARY KEY,
	direction VARCHAR(25),
	peer VARCHAR(500),
	phase VARCHAR(255),
	current INTEGER,
	total INTEGER,
	state VARCHAR(25),
	note LONGTEXT,
	steps LONGTEXT,
	started VARCHAR(25),
	updated VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_sync_jobs on sync_jobs (state, updated);
CREATE TABLE IF NOT EXISTS sync_snapshots (
	uuid VARCHAR(255) PRIMARY KEY,
	job VARCHAR(255),
	caller VARCHAR(500),
	state VARCHAR(25),
	archive_path VARCHAR(1000),
	result LONGTEXT,
	size VARCHAR(25),
	sha256 VARCHAR(100),
	error LONGTEXT,
	timestamp VARCHAR(25),
	server_time VARCHAR(25),
	updated VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_sync_snapshots on sync_snapshots (state, updated);

-- The keyboard's vault: one row per saved login or field. `payload` is a
-- note_encrypter() container (the house key), so the secrets are unreadable
-- without the vault; `app`, `origin`, `kind`, `label` and `hints` are the
-- non-secret metadata used to offer the right entry. It carries `server_time`
-- so the ordinary sync rail (and remote_upgrade) carries it between the
-- machines of the house; the payload stays encrypted end to end.
CREATE TABLE IF NOT EXISTS "credentials" (
	uuid VARCHAR(255) unique,
	app VARCHAR(255),
	origin VARCHAR(500),
	kind VARCHAR(25),
	label VARCHAR(255),
	hints LONGTEXT,
	payload LONGTEXT,
	has_user VARCHAR(5),
	has_password VARCHAR(5),
	device VARCHAR(255),
	timestamp VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_credentials on credentials (app, origin);

-- The Store register's drawer. A shift is opened with a float and an associate,
-- cash sales carry its uuid in their data blob (data.register.shift_uuid), and
-- End of day records the counted drawer and the over or short before locking it.
-- `status` is open or closed; a closed row is history and is never reopened.
CREATE TABLE IF NOT EXISTS store_shift (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	associate VARCHAR(500),
	associate_uuid VARCHAR(255),
	opened_at VARCHAR(25),
	closed_at VARCHAR(25),
	float VARCHAR(25),
	expected VARCHAR(25),
	counted VARCHAR(25),
	over_short VARCHAR(25),
	cash_sales VARCHAR(25),
	refunds VARCHAR(25),
	status VARCHAR(25),
	notes LONGTEXT,
	closed_by VARCHAR(500),
	closed_by_uuid VARCHAR(255),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_store_shift on store_shift (device, status);
-- The Register's open orders. A row is an order the counter is working on, not
-- a sale: only a paid order becomes an appointment. It is a row rather than a
-- handler's memory because the manager runs a prefork pool - every tap may
-- reach a different worker, and a worker is recycled after its 500th
-- connection, so an in-memory order vanished between two taps. `seat` names the
-- floorplan seat the order is sitting at, when it has one. `status` is open
-- or archived: an order left untouched for the house's open_order_hours is
-- taken off the counter (and off its table) without deleting the record.
CREATE TABLE IF NOT EXISTS store_order (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	label VARCHAR(255),
	customer_uuid VARCHAR(255),
	customer_app VARCHAR(255),
	customer_name VARCHAR(255),
	tax_exemption LONGTEXT,
	items LONGTEXT,
	seat VARCHAR(255),
	status VARCHAR(25),
	archived_at VARCHAR(25),
	created VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_store_order on store_order (device);
CREATE INDEX IF NOT EXISTS idx2_store_order on store_order (seat);
CREATE INDEX IF NOT EXISTS idx3_store_order on store_order (status);
-- One seating plan for this house's Store: a picture of the room and the seats
-- placed on it, kept as JSON so the plan moves as one value. A seat is
-- {id, name, x, y, seats, kind}; x and y are percentages of the picture, so
-- the same plan reads the same at any size on any screen.
CREATE TABLE IF NOT EXISTS store_floorplan (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	image LONGTEXT,
	seats LONGTEXT,
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
-- The balance chart's one row, synced between the machines of the house. An
-- elected Crew reader (ai_balance_capture) writes it and every machine reads
-- the same `{ at, rows, history }` JSON, so a phone that slept through the
-- laptop's sample still opens the same year. `uuid` is a fixed string - one row
-- for the house - and `server_time` lets it ride the ordinary peer sync.
CREATE TABLE IF NOT EXISTS ai_balance_reading (
	uuid VARCHAR(255),
	data LONGTEXT,
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(255)
);
-- One row per Guide turn: the question, the answer (or the error), the model
-- that produced it, how long it took, and - for an acting turn - the verb it
-- chose and what came back. The thumbs attach to this row's uuid, so a verdict
-- names the turn it is about instead of a snapshot of words. Rows sync like
-- every other table, so the phone and the laptop learn from the same run. The
-- audit marks record what the Guide audit did about a bad turn: fix_state is
-- 'worked' when code has been worked on and 'corrected' when the call itself
-- is corrected (blank is open), with fix_at and a short fix_note beside it.
CREATE TABLE IF NOT EXISTS guide_turn (
	uuid VARCHAR(255) unique,
	timestamp VARCHAR(25),
	ost VARCHAR(25),
	server_time VARCHAR(25),
	device VARCHAR(255),
	person VARCHAR(255),
	conversation VARCHAR(255),
	surface VARCHAR(25),
	topic VARCHAR(255),
	window_app VARCHAR(255),
	question LONGTEXT,
	answer LONGTEXT,
	action VARCHAR(50),
	action_args LONGTEXT,
	action_ok VARCHAR(5),
	action_app VARCHAR(255),
	action_result_uuid VARCHAR(255),
	verdict VARCHAR(5),
	verdict_at VARCHAR(25),
	outcome VARCHAR(25),
	outcome_at VARCHAR(25),
	verify_miss VARCHAR(255),
	fix_state VARCHAR(25),
	fix_at VARCHAR(25),
	fix_note VARCHAR(255),
	model VARCHAR(255),
	fallback VARCHAR(255),
	latency_ms VARCHAR(25),
	path VARCHAR(25),
	cache_hit VARCHAR(5),
	rescue VARCHAR(25),
	error LONGTEXT
);
CREATE INDEX IF NOT EXISTS idx1_guide_turn ON guide_turn (timestamp);
CREATE INDEX IF NOT EXISTS idx2_guide_turn ON guide_turn (device, timestamp);
CREATE INDEX IF NOT EXISTS idx3_guide_turn ON guide_turn (topic, timestamp);
CREATE INDEX IF NOT EXISTS idx4_guide_turn ON guide_turn (verdict, timestamp);
CREATE INDEX IF NOT EXISTS idx5_guide_turn ON guide_turn (conversation, timestamp);
-- The Guide's request timer: one row per front door (text, companion, converse,
-- ask) and per whisper transcription, with every named stage in `stages` as
-- JSON. It is machine-local - a wall-clock breakdown belongs to the box that
-- ran it - so gb's forbidden list keeps it off the peer sync and a backup.
-- No question or answer is stored here; the turn ledger (guide_turn) is the
-- durable record of what was said.
CREATE TABLE IF NOT EXISTS guide_timing (
	uuid VARCHAR(255) unique,
	timestamp VARCHAR(25),
	ost VARCHAR(25),
	server_time VARCHAR(25),
	device VARCHAR(255),
	source VARCHAR(25),
	route VARCHAR(25),
	conversation VARCHAR(255),
	turn VARCHAR(255),
	model VARCHAR(255),
	total_ms VARCHAR(25),
	stages LONGTEXT,
	note LONGTEXT
);
CREATE INDEX IF NOT EXISTS idx1_guide_timing ON guide_timing (timestamp);
CREATE INDEX IF NOT EXISTS idx2_guide_timing ON guide_timing (source, timestamp);
CREATE TABLE IF NOT EXISTS evaluation_history (
	uuid VARCHAR(255) unique,
	app VARCHAR(255),
	kind VARCHAR(25),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25),
	device VARCHAR(255),
	model VARCHAR(255),
	depth VARCHAR(25),
	run VARCHAR(255),
	tokens_in VARCHAR(25),
	tokens_out VARCHAR(25),
	body LONGTEXT,
	body_hash VARCHAR(64),
	schema_version VARCHAR(10)
);
CREATE INDEX IF NOT EXISTS idx1_evaluation_history ON evaluation_history (app, timestamp);
CREATE INDEX IF NOT EXISTS idx2_evaluation_history ON evaluation_history (app, kind, timestamp);
CREATE INDEX IF NOT EXISTS idx3_evaluation_history ON evaluation_history (run);
CREATE UNIQUE INDEX IF NOT EXISTS idx4_evaluation_history_unique ON evaluation_history (app, kind, timestamp, body_hash);
-- The Guide may name an ability it does not have; the holding table records the
-- request. A `binding` is one closed JSON spec that maps words to an already
-- declared action and is activated by a person; a `definition` stores a jawncode
-- source and its canonical compiled bundle; a `patch` is whole files plus a test,
-- built by the Coding agent, reviewed, and merged on a repo machine. The table
-- syncs (it is not in $gb::forbidden); its rows are inert data and are never
-- eval'd or do'd. spec_hash and base_commit pin what a person reviewed.
CREATE TABLE IF NOT EXISTS agent_tools (
	uuid VARCHAR(255) unique,
	created_at VARCHAR(25), updated_at VARCHAR(25),
	server_time VARCHAR(255), ost VARCHAR(25),
	name VARCHAR(100) unique,
	words VARCHAR(500), desc LONGTEXT,
	kind VARCHAR(25), status VARCHAR(25),
	scope VARCHAR(25), device VARCHAR(255),
	app VARCHAR(100),
	spec LONGTEXT,
	files LONGTEXT,
	test_path VARCHAR(500),
	test_status VARCHAR(25), test_log LONGTEXT,
	base_version VARCHAR(25), base_commit VARCHAR(255), spec_hash VARCHAR(255),
	requested_by VARCHAR(25), requested_turn VARCHAR(255), model VARCHAR(255),
	reviewed_by VARCHAR(25), reviewed_at VARCHAR(25),
	merged_at VARCHAR(25), merged_device VARCHAR(255), merged_version VARCHAR(25),
	note LONGTEXT
);
CREATE INDEX IF NOT EXISTS idx1_agent_tools ON agent_tools (status, created_at);
CREATE INDEX IF NOT EXISTS idx2_agent_tools ON agent_tools (kind, status);
CREATE INDEX IF NOT EXISTS idx3_agent_tools ON agent_tools (name);

-- The agentic-mode durable store (phase 5). Before this a conversation lived in
-- one settings blob truncated to 20 turns and a run's steps lived only in
-- coding_run_<id>. These four tables keep up to 200 turns per conversation and
-- every step of every run; the live run snapshot stays in settings for the
-- panel, and the old settings remain the fallback until the one-way migration
-- has run. Every row carries ost and server_time, so the sync rail discovers it.
CREATE TABLE IF NOT EXISTS agent_conversation (
	uuid VARCHAR(255) unique,
	kind VARCHAR(25),
	name VARCHAR(255),
	title VARCHAR(500),
	preview LONGTEXT,
	host VARCHAR(255),
	turns INTEGER,
	created_at VARCHAR(25),
	updated_at VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx1_agent_conversation ON agent_conversation (kind, name);
CREATE TABLE IF NOT EXISTS agent_turn (
	uuid VARCHAR(255) unique,
	conversation_uuid VARCHAR(255),
	kind VARCHAR(25),
	name VARCHAR(255),
	role VARCHAR(25),
	content LONGTEXT,
	run_id VARCHAR(255),
	warranty VARCHAR(25),
	created_at VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_agent_turn ON agent_turn (kind, name, created_at);
CREATE TABLE IF NOT EXISTS agent_run (
	uuid VARCHAR(255) unique,
	id VARCHAR(25) unique,
	kind VARCHAR(25),
	name VARCHAR(255),
	host VARCHAR(255),
	state VARCHAR(25),
	task LONGTEXT,
	model VARCHAR(255),
	started VARCHAR(25),
	updated VARCHAR(25),
	finished VARCHAR(25),
	final LONGTEXT,
	error LONGTEXT,
	version VARCHAR(25),
	state_json LONGTEXT,
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE TABLE IF NOT EXISTS agent_step (
	uuid VARCHAR(255) unique,
	run_id VARCHAR(25),
	seq INTEGER,
	action_json LONGTEXT,
	observation LONGTEXT,
	reasoning LONGTEXT,
	subagent_json LONGTEXT,
	created_at VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_agent_step ON agent_step (run_id, seq);

-- The jawncode index (docs/jawncode-index.md): a machine-local, derived compact
-- copy of the merged definition rows. It is NOT synced or backed up - both
-- tables are named in $gb::forbidden - because a peer's agent_tools rows are the
-- durable source and each machine rebuilds its own index from them. `grp` is
-- `group` without the reserved word; surfaces and slots are JSON text. The meta
-- row records the schema version, the watermark (newest source updated_at), when
-- it was built and how long it took, so a read can tell whether it is stale.
CREATE TABLE IF NOT EXISTS jawncode_index (
	name VARCHAR(100) PRIMARY KEY,
	uuid VARCHAR(255),
	kind VARCHAR(25),
	surfaces LONGTEXT,
	app VARCHAR(100),
	grp VARCHAR(100),
	words VARCHAR(500),
	desc LONGTEXT,
	slots LONGTEXT,
	source_hash VARCHAR(255),
	spec_hash VARCHAR(255),
	updated VARCHAR(25),
	indexed_at VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_jawncode_index ON jawncode_index (kind);
CREATE TABLE IF NOT EXISTS jawncode_index_meta (
	uuid VARCHAR(255) unique,
	schema_version INTEGER,
	watermark VARCHAR(25),
	built_at VARCHAR(25),
	count INTEGER,
	build_ms INTEGER,
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
-- The optional FTS5 mirror of the compact index (docs/jawncode-index.md). It is
-- machine-local like jawncode_index: the table and its shadow tables are named
-- in $gb::forbidden, so the sync and backup rail never see them. The index code
-- keeps it in step explicitly, so no triggers are needed. An engine without
-- FTS5 simply has no table and search keeps the in-memory term map.
CREATE VIRTUAL TABLE IF NOT EXISTS jawncode_index_fts USING fts5(
	name, words, "desc", app, grp, surfaces,
	tokenize = 'unicode61'
);

-- Stage's scene, mode, run and device records (JawnOS::Stage::Store and
-- JawnOS::Stage::Devices, docs/stage-tables.md). Scene, mode and device
-- definitions are house-wide; a run belongs to the machine that ran it. Every
-- table carries uuid, server_time and ost, so sync_table_list finds it
-- automatically - there is no separate sync list to edit. The JSON columns
-- (payload/values/result) hold exactly the hash the Stage API returns, so the
-- storage swap did not change a caller; the scalar columns are the indexed keys
-- (name/room, mode name, machine/started) and the version/updated pair the
-- optimistic-concurrency rule reads. `position`/`priority` are stored order.
CREATE TABLE IF NOT EXISTS stage_scene (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	kind VARCHAR(25),
	room VARCHAR(255),
	mode VARCHAR(25),
	payload LONGTEXT,
	position INTEGER,
	version INTEGER,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_scene ON stage_scene (name, room);
CREATE TABLE IF NOT EXISTS stage_mode (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	layer VARCHAR(25),
	priority INTEGER,
	"values" LONGTEXT,
	constraints LONGTEXT,
	version INTEGER,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_mode ON stage_mode (name);
CREATE TABLE IF NOT EXISTS stage_run (
	uuid VARCHAR(255) unique,
	scene VARCHAR(255),
	room VARCHAR(255),
	mode VARCHAR(25),
	requested VARCHAR(255),
	started VARCHAR(25),
	finished VARCHAR(25),
	ok INTEGER,
	resolved LONGTEXT,
	steps LONGTEXT,
	result LONGTEXT,
	machine VARCHAR(255),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_run ON stage_run (machine, started);
CREATE TABLE IF NOT EXISTS stage_device (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	room VARCHAR(255),
	kind VARCHAR(25),
	driver VARCHAR(25),
	payload LONGTEXT,
	position INTEGER,
	version INTEGER,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_device ON stage_device (name, room);
CREATE INDEX IF NOT EXISTS idx2_stage_device ON stage_device (name);

-- Stage's rooms: a named place, its aliases and its default scene or audio zone.
-- Definitions are house-wide; the JSON payload carries the aliases and any later
-- field, while the name and the version pair are the query keys.
CREATE TABLE IF NOT EXISTS stage_room (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	payload LONGTEXT,
	position INTEGER,
	version INTEGER,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_room ON stage_room (name);

-- Stage's shows: a named cue list. Each cue names a scene and its runtime
-- options; the cue position is per-machine state, not stored on this row.
CREATE TABLE IF NOT EXISTS stage_show (
	uuid VARCHAR(255) unique,
	name VARCHAR(255),
	payload LONGTEXT,
	position INTEGER,
	version INTEGER,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_show ON stage_show (name);

-- The online remote-code catalogue and its parsed buttons. A source row names a
-- public code file (IRDB CSV or LIRC XML); the code rows are the parsed NEC
-- buttons, stored once so a brand/type can be searched and imported without a
-- second network call. Both carry server_time so the ordinary sync rail finds
-- them.
CREATE TABLE IF NOT EXISTS stage_code_source (
	uuid VARCHAR(255) unique,
	id VARCHAR(80),
	source VARCHAR(25),
	brand VARCHAR(120),
	kind VARCHAR(60),
	model VARCHAR(160),
	url LONGTEXT,
	note LONGTEXT,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_code_source ON stage_code_source (brand, kind, model);
CREATE INDEX IF NOT EXISTS idx2_stage_code_source ON stage_code_source (id);
CREATE TABLE IF NOT EXISTS stage_remote_code (
	uuid VARCHAR(255) unique,
	source_uuid VARCHAR(255),
	source VARCHAR(25),
	brand VARCHAR(120),
	kind VARCHAR(60),
	model VARCHAR(160),
	button VARCHAR(120),
	label VARCHAR(120),
	protocol VARCHAR(25),
	address INTEGER,
	subaddress INTEGER,
	command INTEGER,
	bits INTEGER,
	repeats INTEGER,
	seq LONGTEXT,
	updated VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_stage_remote_code ON stage_remote_code (brand, kind, model);
CREATE INDEX IF NOT EXISTS idx2_stage_remote_code ON stage_remote_code (source_uuid);

-- The House persona, one row per version (docs/personality-roadmap.md, "The
-- persona record"). Only the row with status 'active' reaches a prompt, so
-- promotion is one write and rollback is one write. The JSON columns carry the
-- six axes, the "in this voice / not this voice" pairs, the charter and the
-- persona's own agenda. created/created_by record who wrote a version and
-- promoted_by who activated it. The built-in default still answers when the
-- table is empty, so the feature works with no seed.
CREATE TABLE IF NOT EXISTS persona (
	uuid VARCHAR(255) unique,
	version INTEGER,
	status VARCHAR(25),
	name VARCHAR(255),
	self_description LONGTEXT,
	temperament LONGTEXT,
	axes LONGTEXT,
	examples LONGTEXT,
	charter LONGTEXT,
	agenda LONGTEXT,
	created VARCHAR(25),
	created_by VARCHAR(255),
	promoted_by VARCHAR(255),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_persona ON persona (status);
CREATE INDEX IF NOT EXISTS idx2_persona ON persona (version);

-- Office documents (docs/office-roadmap.md §5.1): one row per house
-- document (the editable unit, model as versioned JSON), an append-only
-- revision history, and the embedded-media asset rows. Every table carries
-- server_time and ost so the sync rail discovers it; asset bytes travel by
-- the file relay, not inside the row.
CREATE TABLE IF NOT EXISTS office_document (
	uuid VARCHAR(255) unique,
	kind VARCHAR(25),
	title VARCHAR(255),
	status VARCHAR(25),
	visibility VARCHAR(255),
	owner VARCHAR(255),
	person VARCHAR(255),
	source VARCHAR(25),
	source_uuid VARCHAR(255),
	appointment_uuid VARCHAR(255),
	version INTEGER,
	model LONGTEXT,
	created VARCHAR(25),
	modified VARCHAR(25),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	device VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_office_document ON office_document (kind, status);
CREATE INDEX IF NOT EXISTS idx2_office_document ON office_document (appointment_uuid);
CREATE TABLE IF NOT EXISTS office_revision (
	uuid VARCHAR(255) unique,
	document_uuid VARCHAR(255),
	version INTEGER,
	summary VARCHAR(255),
	model LONGTEXT,
	export_path VARCHAR(500),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_office_revision ON office_revision (document_uuid, version);
CREATE TABLE IF NOT EXISTS office_asset (
	uuid VARCHAR(255) unique,
	document_uuid VARCHAR(255),
	file VARCHAR(500),
	mime VARCHAR(100),
	size INTEGER,
	sha256 VARCHAR(64),
	timestamp VARCHAR(25),
	server_time VARCHAR(255),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_office_asset ON office_asset (document_uuid);
CREATE INDEX IF NOT EXISTS idx2_office_asset ON office_asset (sha256);

-- Battery and power log (docs/power-log.md). power_sample is this machine's
-- raw 60s recording and never leaves it (listed in $gb::forbidden);
-- power_bucket is the additive rollup that syncs so any machine can draw a
-- peer's week. Every row carries the JawnOS version that made it. webui_latency
-- is the browser-measured interaction latency (ms) log behind the general
-- WebUI latency figure; it is local like webui_presence and rolls up into
-- power_bucket.latency_*.
CREATE TABLE IF NOT EXISTS power_sample (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	device_name VARCHAR(500),
	kind VARCHAR(16),
	version VARCHAR(50),
	at VARCHAR(25),
	source VARCHAR(25),
	pct VARCHAR(25),
	status VARCHAR(25),
	temp_c VARCHAR(25),
	voltage VARCHAR(25),
	current_ma VARCHAR(25),
	power_w VARCHAR(25),
	cpu_pct VARCHAR(25),
	cpu_scope VARCHAR(25),
	mem_pct VARCHAR(25),
	cores VARCHAR(25),
	screen_on VARCHAR(25),
	webui_visible VARCHAR(25),
	battery_saver VARCHAR(25),
	thermal_status VARCHAR(25),
	power_source VARCHAR(25),
	power_plan VARCHAR(25),
	plan_limit VARCHAR(25),
	plan_boost VARCHAR(25),
	governor VARCHAR(50),
	epp VARCHAR(50),
	firmware_profile VARCHAR(50),
	cpu_temp_c VARCHAR(25),
	fan_rpm VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_power_sample_device ON power_sample (device, cast(at as integer));
CREATE INDEX IF NOT EXISTS idx2_power_sample_at ON power_sample (cast(at as integer));
CREATE TABLE IF NOT EXISTS power_bucket (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	device_name VARCHAR(500),
	kind VARCHAR(16),
	version VARCHAR(50),
	tier VARCHAR(16),
	bucket_start VARCHAR(25),
	bucket_end VARCHAR(25),
	samples VARCHAR(25),
	battery_start VARCHAR(25),
	battery_end VARCHAR(25),
	battery_min VARCHAR(25),
	battery_max VARCHAR(25),
	battery_avg VARCHAR(25),
	span_hours VARCHAR(25),
	drop_pct VARCHAR(25),
	discharge_hours VARCHAR(25),
	charge_hours VARCHAR(25),
	ac_hours VARCHAR(25),
	screen_on_hours VARCHAR(25),
	webui_on_hours VARCHAR(25),
	discharge_screen_on VARCHAR(25),
	discharge_screen_off VARCHAR(25),
	discharge_webui_on VARCHAR(25),
	discharge_webui_off VARCHAR(25),
	drop_screen_on VARCHAR(25),
	drop_screen_off VARCHAR(25),
	drop_webui_on VARCHAR(25),
	drop_webui_off VARCHAR(25),
	cpu_avg VARCHAR(25),
	cpu_max VARCHAR(25),
	mem_avg VARCHAR(25),
	plan_seconds LONGTEXT,
	source_seconds LONGTEXT,
	latency_ms VARCHAR(25),
	latency_max VARCHAR(25),
	latency_n VARCHAR(25),
	latency_kinds LONGTEXT,
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_power_bucket ON power_bucket (device, tier, cast(bucket_start as integer));
CREATE INDEX IF NOT EXISTS idx2_power_bucket_end ON power_bucket (cast(bucket_end as integer));
CREATE TABLE IF NOT EXISTS webui_latency (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	device_name VARCHAR(500),
	device_id VARCHAR(255),
	browser_tab_id VARCHAR(255),
	kind VARCHAR(50),
	app VARCHAR(255),
	ms VARCHAR(25),
	at VARCHAR(25),
	version VARCHAR(50),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_webui_latency_device ON webui_latency (device, cast(at as integer));
CREATE INDEX IF NOT EXISTS idx2_webui_latency_at ON webui_latency (cast(at as integer));
CREATE TABLE IF NOT EXISTS webui_presence (
	uuid VARCHAR(255) unique,
	device VARCHAR(255),
	device_id VARCHAR(255),
	browser_tab_id VARCHAR(255),
	hostname VARCHAR(500),
	app VARCHAR(255),
	started_at VARCHAR(25),
	ended_at VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_webui_presence_device ON webui_presence (device, cast(started_at as integer));
CREATE INDEX IF NOT EXISTS idx2_webui_presence_open ON webui_presence (device, browser_tab_id, ended_at);

-- Design part library (slice 6): a synced library of parts with per-field
-- provenance (JSON in provenance, source, parameters, interfaces, footprint,
-- cost and data). server_time makes it a sync table; uuid is its unique key.
CREATE TABLE IF NOT EXISTS "parts" (
uuid VARCHAR(255) unique,
category VARCHAR(500),
manufacturer VARCHAR(500),
mpn VARCHAR(500),
description LONGTEXT,
photo LONGTEXT,
parameters DOCUMENT,
interfaces DOCUMENT,
footprint DOCUMENT,
cost DOCUMENT,
provenance DOCUMENT,
source DOCUMENT,
revision VARCHAR(255),
source_date VARCHAR(25),
data DOCUMENT,
server_time VARCHAR(500),
device VARCHAR(255),
ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_parts_category ON parts (category);
CREATE INDEX IF NOT EXISTS idx2_parts_mpn ON parts (mpn);

-- The runtime-created house tables (Migrations.pm, Run.pm, Scan.pm) are
-- declared here too, so a fresh database built from schema.sql alone has them
-- and the house SQL corpus runs natively (job 00001298). The migrations stay
-- idempotent: every create here is IF NOT EXISTS and every column an existing
-- install gains through an alter is inline.
CREATE TABLE IF NOT EXISTS ledger_accounts (
	uuid VARCHAR(255) unique,
	code VARCHAR(20) unique,
	name VARCHAR(255),
	type VARCHAR(25),
	normal VARCHAR(10),
	app VARCHAR(500),
	parent VARCHAR(20),
	active VARCHAR(10),
	server_time VARCHAR(30),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_ledger_accounts on ledger_accounts (app);
CREATE TABLE IF NOT EXISTS journal (
	uuid VARCHAR(90) unique,
	entry_uuid VARCHAR(90),
	timestamp VARCHAR(25),
	account_code VARCHAR(20),
	debit VARCHAR(30),
	credit VARCHAR(30),
	currency VARCHAR(20),
	memo VARCHAR(500),
	source_uuid VARCHAR(60),
	source_kind VARCHAR(25),
	app VARCHAR(500),
	account VARCHAR(500),
	server_time VARCHAR(30),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_journal_source on journal (source_uuid);
CREATE INDEX IF NOT EXISTS idx2_journal_account on journal (account_code);
CREATE INDEX IF NOT EXISTS idx3_journal_entry on journal (entry_uuid);
CREATE TABLE IF NOT EXISTS staged_records (
	uuid VARCHAR(255) unique,
	server_time VARCHAR(255),
	ost VARCHAR(25),
	kind VARCHAR(25),
	app VARCHAR(500),
	signature VARCHAR(500),
	sample LONGTEXT,
	proposed LONGTEXT,
	status VARCHAR(25),
	model VARCHAR(255),
	note LONGTEXT,
	last_seen VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx1_staged_records on staged_records (signature);
CREATE INDEX IF NOT EXISTS idx2_staged_records on staged_records (status);
CREATE TABLE IF NOT EXISTS migrations (
	uuid VARCHAR(255) PRIMARY KEY,
	device_signatorial VARCHAR(500),
	device_name VARCHAR(255),
	donor_signatorial VARCHAR(500),
	state VARCHAR(25),
	note LONGTEXT,
	started VARCHAR(25),
	updated VARCHAR(25),
	server_time VARCHAR(25),
	ost VARCHAR(25)
);
CREATE INDEX IF NOT EXISTS idx1_migrations on migrations (state, updated);
CREATE TABLE IF NOT EXISTS staged_fixes (
	uuid VARCHAR(255) unique,
	server_time VARCHAR(255),
	ost VARCHAR(25),
	source VARCHAR(25),
	signature VARCHAR(500),
	sample LONGTEXT,
	tally INT,
	status VARCHAR(25),
	model VARCHAR(255),
	summary LONGTEXT,
	files LONGTEXT,
	steps LONGTEXT,
	note LONGTEXT,
	last_seen VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx1_staged_fixes on staged_fixes (signature);
CREATE INDEX IF NOT EXISTS idx2_staged_fixes on staged_fixes (status);
CREATE TABLE IF NOT EXISTS ai_house (
	uuid VARCHAR(255),
	machine VARCHAR(255) unique,
	has_model INT,
	eval_ready INT,
	seen VARCHAR(25),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE TABLE IF NOT EXISTS ai_jobs (
	uuid VARCHAR(255),
	job VARCHAR(255) unique,
	owner VARCHAR(255),
	at VARCHAR(25),
	state VARCHAR(25),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE TABLE IF NOT EXISTS ai_budget (
	uuid VARCHAR(255),
	machine VARCHAR(255),
	day VARCHAR(25),
	tokens INT,
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_ai_budget on ai_budget (machine, day);
CREATE TABLE IF NOT EXISTS ai_spend (
	uuid VARCHAR(255),
	machine VARCHAR(255),
	provider VARCHAR(100),
	model VARCHAR(100),
	role VARCHAR(100),
	app VARCHAR(100),
	run VARCHAR(100),
	minute VARCHAR(25),
	hour VARCHAR(25),
	tokens_in INT,
	tokens_out INT,
	tokens_cached INT,
	tokens_cache_write INT,
	calls INT,
	metered INT,
	ms INT,
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx_ai_spend_minute on ai_spend (minute);
CREATE INDEX IF NOT EXISTS idx_ai_spend_provider on ai_spend (provider, minute);
CREATE INDEX IF NOT EXISTS idx_ai_spend_app on ai_spend (app, minute);
CREATE INDEX IF NOT EXISTS idx_ai_spend_role on ai_spend (role, minute);
CREATE INDEX IF NOT EXISTS idx_ai_spend_run on ai_spend (run);
CREATE TABLE IF NOT EXISTS ai_spend_daily (
	uuid VARCHAR(255),
	machine VARCHAR(255),
	day VARCHAR(25),
	provider VARCHAR(100),
	model VARCHAR(100),
	role VARCHAR(100),
	app VARCHAR(100),
	tokens_in INT,
	tokens_out INT,
	tokens_cached INT,
	calls INT,
	unmetered INT,
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_ai_spend_daily on ai_spend_daily (machine, day, provider, model, role, app);
CREATE INDEX IF NOT EXISTS idx_ai_spend_daily_day on ai_spend_daily (day);
CREATE TABLE IF NOT EXISTS where_calls (
	uuid VARCHAR(255),
	machine VARCHAR(255),
	minute VARCHAR(25),
	name VARCHAR(200),
	hit INT,
	hits INT,
	context VARCHAR(2000),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx_where_calls_minute on where_calls (minute);
CREATE TABLE IF NOT EXISTS where_feedback (
	uuid VARCHAR(255),
	call_uuid VARCHAR(255),
	machine VARCHAR(255),
	minute VARCHAR(25),
	name VARCHAR(200),
	verdict VARCHAR(16),
	found VARCHAR(500),
	note VARCHAR(500),
	selected VARCHAR(500),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx_where_feedback_minute on where_feedback (minute);
CREATE INDEX IF NOT EXISTS idx_where_feedback_name on where_feedback (name, minute);
CREATE TABLE IF NOT EXISTS code_index_calls (
	uuid VARCHAR(255),
	machine VARCHAR(255),
	minute VARCHAR(25),
	query VARCHAR(400),
	matches INT,
	model VARCHAR(100),
	context VARCHAR(2000),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx_code_index_calls_minute on code_index_calls (minute);
CREATE TABLE IF NOT EXISTS mcp_calls (
	uuid VARCHAR(255),
	machine VARCHAR(255),
	minute VARCHAR(25),
	tool VARCHAR(64),
	ok INT,
	out_bytes INT,
	ms INT,
	context VARCHAR(2000),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE INDEX IF NOT EXISTS idx_mcp_calls_minute on mcp_calls (minute);
CREATE TABLE IF NOT EXISTS where_audit (
	uuid VARCHAR(255) unique,
	machine VARCHAR(255) unique,
	at VARCHAR(25),
	report LONGTEXT,
	ost VARCHAR(25),
	server_time VARCHAR(255)
);
CREATE TABLE IF NOT EXISTS numbering (
	uuid VARCHAR(255) unique,
	series VARCHAR(50) unique,
	next_number INTEGER,
	block_size INTEGER,
	timestamp VARCHAR(25),
	server_time VARCHAR(500),
	ost VARCHAR(25)
);
CREATE TABLE IF NOT EXISTS number_blocks (
	uuid VARCHAR(255) unique,
	series VARCHAR(50),
	device VARCHAR(255),
	from_number INTEGER,
	to_number INTEGER,
	used INTEGER,
	timestamp VARCHAR(25),
	server_time VARCHAR(500),
	ost VARCHAR(25)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx1_number_blocks on number_blocks (series, device, from_number);
CREATE INDEX IF NOT EXISTS idx2_number_blocks on number_blocks (series, device, used);
-- run_backfills records each one-time backfill by name; server_time only, no ost.
CREATE TABLE IF NOT EXISTS backfills (
	name VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE TABLE IF NOT EXISTS scan_house (
	uuid VARCHAR(255),
	machine VARCHAR(255) unique,
	device VARCHAR(25),
	hostname VARCHAR(255),
	printer VARCHAR(255),
	scan_ready INT,
	seen VARCHAR(25),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_scan_house_machine on scan_house (machine);
CREATE TABLE IF NOT EXISTS scan_jobs (
	uuid VARCHAR(255),
	job VARCHAR(255) unique,
	owner VARCHAR(255),
	printer VARCHAR(255),
	scan_id VARCHAR(64),
	at VARCHAR(25),
	state VARCHAR(25),
	target VARCHAR(25),
	ost VARCHAR(255),
	server_time VARCHAR(255)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_scan_jobs_job on scan_jobs (job);

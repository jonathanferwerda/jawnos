#!/usr/bin/perl
package subs;

# Migrations half of the domain layer: functions subroutines.pl calls that used
# to live in Manager.pl. Same package (subs) so every call site and the
# Manager:: aliases keep working; the Loader in lib/JawnOS/Domain/Loader.pm
# requires this file on the first call that needs it.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json encode_json);

# File-scope state owned by subroutines.pl, in this same package.
our $config;
our $device;
our $log;
our $logfile;

# A lot of the migration list below predates the schema, so on a database built from
# database/schema.sql the column or index it wants to add is already there and
# SQLite refuses the statement ("duplicate column name", "index ... already
# exists"). Those refusals are warnings, not errors, so they never reached the eval
# around the runner -- they just filled the log on every unlock, and a real failure
# would have been one line among dozens. Statements that are already satisfied are
# skipped now, and everything that still runs is worth looking at.
sub update_database($data) {
	&subs::cache_delete({ app => 'me', context => 'pseudonyms' });
	my $commands = [
		# The appointment's own change log: one row per applied change, with the
		# appointment's fields before and after as JSON. A null before is a create,
		# a null after a delete. An undo is itself a row, so it can be restored too.
		'create table if not exists appointment_log (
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
		)',
		'create index if not exists idx1_appointment_log on appointment_log (appointment_uuid, timestamp)',
		'create index if not exists idx2_appointment_log on appointment_log (timestamp)',
		# Watch-only receiving addresses: one row per invoice, public data only.
		# An address is never reused, and the unique index is what makes two
		# machines that allocated the same index while apart fall through to the
		# next one instead of sharing an address.
		'create table if not exists crypto_address (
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
			issued_at VARCHAR(25)
		)',
		'create index if not exists idx1_crypto_address on crypto_address (app, addr_index)',
		'create index if not exists idx2_crypto_address on crypto_address (invoice_uuid)',
		# Double-entry accounting: a chart of accounts and the journal that posts
		# to it. Both are derived from the money ledger, so each machine builds its
		# own (they stay out of the sync table list in gb.pl); the entries are
		# keyed by their source row so a rebuild is deterministic.
		'create table if not exists ledger_accounts (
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
		)',
		'create index if not exists idx1_ledger_accounts on ledger_accounts (app)',
		'create table if not exists journal (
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
		)',
		'create index if not exists idx1_journal_source on journal (source_uuid)',
		'create index if not exists idx2_journal_account on journal (account_code)',
		'create index if not exists idx3_journal_entry on journal (entry_uuid)',
		# People: a person is the identity, a device is how they carry it.
		'create table if not exists people (
			uuid VARCHAR(255) unique,
			name VARCHAR(255),
			privilege VARCHAR(25),
			status VARCHAR(25),
			created VARCHAR(255),
			ost VARCHAR(25),
			server_time VARCHAR(255)
		)',
		'create index if not exists idx1_people on people (uuid)',
		# a person construct (settings pos/mab = person) is the social person;
		# `app` links the people row to that settings app so the People window
		# and the Relational window cannot drift apart
		'alter table people add column app VARCHAR(255)',
		# The roles a person holds, as a JSON array of role uuids. The role
		# catalog itself is house data; a preset's uuid is its key so an
		# assignment made before the list is saved still resolves.
		'alter table people add column roles LONGTEXT',
		# The till's proof of a person: a salted PIN hash and the hash of a tag
		# token. Neither the PIN nor the token is ever stored.
		'alter table people add column pin_hash VARCHAR(255)',
		'alter table people add column pin_salt VARCHAR(255)',
		'alter table people add column pin_set_at VARCHAR(25)',
		'alter table people add column till_token_hash VARCHAR(255)',
		'alter table people add column till_token_at VARCHAR(25)',
		# The conversation a notification is about (a personal message from an
		# agent carries its msg-<kind>-<id> token), so the Notifications list and
		# a reload keep the tap target that opens that chat.
		'alter table notifications add column conversation VARCHAR(255)',
		'create index if not exists idx3_people on people (till_token_hash)',
		'create table if not exists roles (
			uuid VARCHAR(255) unique,
			name VARCHAR(255),
			department VARCHAR(255),
			permissions LONGTEXT,
			builtin INTEGER,
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		'create index if not exists idx1_roles on roles (uuid)',
		'create index if not exists idx2_people on people (app)',
		# One people row per app key. Three sync passes before this guard (2026-10)
		# left three rows for whole app groups; scripts/people_dedupe.pl merges
		# those, and this index is what keeps a later pass from making another.
		# Partial, because a login and a paired device have no app key.
		"create unique index if not exists idx4_people_app on people (app) where status = 'active' and app is not null and app <> ''",
		'alter table tickets add column person_uuid VARCHAR(255)',
		'alter table tickets add column peer_signatorial VARCHAR(255)',
		# a request may carry the crest of the house asking; the desk reads it
		# beside the known contacts, never as a grant
		'alter table tickets add column crest_uuid VARCHAR(255)',
		'alter table paired_devices add column person_uuid VARCHAR(255)',
		# A device can hold one wrapped Shamir share. The key is an X25519 key the
		# device generates for this alone (its login key may be signing-only); the
		# server wraps the share to it and never sees the share in the clear.
		'alter table paired_devices add column share_pubkey VARCHAR(255)',
		# The ML-KEM-768 half of a device's share key (base64 SPKI DER), so a new
		# stored share is wrapped as the alg 3 hybrid (X25519 + ML-KEM-768;
		# docs/crypto-profile.md). Optional: a device without it still takes an
		# alg 1 share through the fallback row.
		'alter table paired_devices add column share_pubkey_kem TEXT',
		# The ML-KEM-768 half of a recovering asker's ephemeral key (base64 SPKI
		# DER), so a holder seals the released share as the alg 3 hybrid when the
		# asker advertised one (crypto profile S2 follow-up, job 00001394).
		'alter table house_key_share_requests add column asker_pubkey_kem TEXT',
		# S3: the signature kind a peer is pinned at (ed25519, ed25519+ml-dsa-65,
		# ml-dsa-65, rsa-sha256) and the ML-DSA-65 half of a hybrid peer key
		# (docs/crypto-profile.md).
		'alter table remote_machines add column pubkey_kind VARCHAR(40)',
		'alter table remote_machines add column pubkey_ml_dsa LONGTEXT',
		'create table if not exists house_key_shares (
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
		)',
		'create index if not exists idx1_house_key_shares on house_key_shares (set_id)',
		'create index if not exists idx2_house_key_shares on house_key_shares (holder_device)',
		# A machine with no vault asks for shares: only its ephemeral public key
		# is stored, and the holders answer with blobs the server cannot open.
		'create table if not exists house_key_share_requests (
			uuid VARCHAR(255) unique,
			code VARCHAR(25),
			asker_pubkey VARCHAR(255),
			name VARCHAR(255),
			need INTEGER,
			available INTEGER,
			set_id VARCHAR(255),
			status VARCHAR(25),
			created VARCHAR(255),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		'create table if not exists house_key_share_releases (
			uuid VARCHAR(255) unique,
			request_uuid VARCHAR(255),
			set_id VARCHAR(255),
			share_index INTEGER,
			holder_device VARCHAR(255),
			wrapped LONGTEXT,
			created VARCHAR(255),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		# A gateway is not a JawnOS peer: it has no manager and no session.
		# Keeping it in its own table lets the Dev panel show it after the
		# machine has left that network, with the last time it answered.
		'create table if not exists routers (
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
		)',
		'create index if not exists idx1_routers on routers (ip)',
		# Notes are their own store now, not appointments: one plain row per note.
		# The server_time column is what puts it on the generic peer sync and backup,
		# so a note still reaches every machine.
		'CREATE TABLE IF NOT EXISTS notes (uuid VARCHAR(255) unique, timestamp VARCHAR(255), server_time VARCHAR(255), app VARCHAR(255), device VARCHAR(255), text LONGTEXT, ost VARCHAR(25))',
		'CREATE INDEX IF NOT EXISTS idx1_notes on notes (timestamp)',
		'CREATE INDEX IF NOT EXISTS idx2_notes on notes (uuid)',
		# A note is filed under one of six categories (journal, roadmap, social,
		# shopping, dreams, JawnOS). The code is stored, not the label, so the chips
		# translate without rewriting rows; anything that is not one of the six reads
		# as blank. An older note - or one typed before this column existed - is a
		# journal note, and the backfill below says so in the row itself. A draft
		# (app_draft's row, under an appointment's app name) is left alone: it is not
		# a note the person filed.
		'alter table notes add column category VARCHAR(255)',
		"update notes set category = 'journal' where (category is null or category = '') and (app is null or app = '' or app = 'notes')",
		# A note is open until the Coding agent has done the work behind it; then it
		# is marked completed and stays in the list, visibly done. An older row has
		# no status and reads as open.
		"alter table notes add column status VARCHAR(255) default 'open'",
		'alter table appointments add column subtype VARCHAR(255)',
		# A construct's identity is its stable uuid, not its name; the label beside
		# it can change and two houses can use the same label. Filled from the
		# canonical construct_uuid setting on every new row.
		'alter table appointments add column app_uuid VARCHAR(255)',
		# The details bar can turn off the plate's automatic stop for the session
		# that is running; an unset value means on, which is every older row.
		'alter table appointments add column autostop VARCHAR(10)',
		'alter table appointments add column taxes LONGTEXT',
		'alter table appointments add column tax_exemption VARCHAR(255)',
		'alter table appointments add column refund_of VARCHAR(255)',
		'alter table appointments add column refund_direction VARCHAR(10)',
		'alter table mailbox add column sender VARCHAR(25)',
		'alter table mailbox add column email_server VARCHAR(255)',
		# schema.sql has carried these two for a while, but the migration list
		# never added them to an older database. A peer sent the columns anyway and
		# every mailbox batch failed with "table mailbox has no column named file",
		# so the same 827 rows were pulled again on every tick.
		'alter table mailbox add column from_email VARCHAR(255)',
		'alter table mailbox add column file LONGTEXT',
		# a composed letter can carry carbon copies now: cc is shown and answered
		# (reply-all), bcc travels to the smtp transport only and is never sent to
		# anyone who can see the headers. seen is the read/unread flag the list uses.
		'alter table mailbox add column cc VARCHAR(1000)',
		'alter table mailbox add column bcc VARCHAR(1000)',
		'alter table mailbox add column seen VARCHAR(10)',
		# starred is the flag the list and a Starred view read; thread is a
		# conversation key (the subject without its Re:/Fwd: plus the other party),
		# so a thread shows as one row and opens as the whole exchange.
		'alter table mailbox add column starred VARCHAR(10)',
		'alter table mailbox add column thread VARCHAR(255)',
		# the message headers a proper thread is built from: a letter's own Message-ID,
		# what it answers (In-Reply-To) and the chain it belongs to (References). The
		# thread column then holds the chain's root id rather than a subject guess.
		'alter table mailbox add column message_id VARCHAR(255)',
		'alter table mailbox add column in_reply_to VARCHAR(255)',
		'alter table mailbox add column thread_refs LONGTEXT',
		'drop table firewall',
		# ssh credentials are gone: transports, deploy and backup are all
		# password-less http/websocket now.
		'alter table remote_machines drop column username',
		'alter table remote_machines drop column password',
		'create table if not exists tunnels (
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
		)',
		'alter table tunnels add column batch_uuid VARCHAR(255)',
		'alter table tunnels add column failures INT',
		'alter table tunnels add column domain VARCHAR(255)',
		'alter table remote_machines add column tunnel VARCHAR(25)',
		'alter table remote_machines drop column tunnels',
		'alter table tunnels add column host VARCHAR(500)',
		'alter table remote_machines drop column sync_log',
		'alter table remote_machines add column mirrors LONGTEXT',
		'alter table remote_machines add column network LONGTEXT',
		# The peer's tailnet (Tailscale 100.64/10) address, remembered across the
		# hand-offs between LAN and VPN. The live network map only carries it while
		# the VPN is up, so without this a peer that drops off the LAN has no
		# address left to try and every probe falls back to the LAN.
		'alter table remote_machines add column tailnet_ip VARCHAR(25)',
		'alter table remote_machines add column pseudonyms LONGTEXT',
		'alter table remote_machines add column dock_port VARCHAR(15)',
		'alter table remote_machines add column archive LONGTEXT',
		'alter table remote_machines add column archive_dir VARCHAR(255)',
		# The share of the archive card backups may use, as a percentage. The
		# controller storage card writes it and backup_archive_prune enforces it.
		'alter table remote_machines add column backup_quota VARCHAR(10)',
		'alter table remote_machines add column sync_cursor VARCHAR(50)',
		'alter table remote_machines add column version VARCHAR(25)',
		# the peer's cached Ollama model list, so Plat can offer models by the machine
		# they live on without waiting on the network (filled by ollama_models_sync)
		'alter table remote_machines add column ollama_models LONGTEXT',
		# the records watch's staging area: a finding the fixed appointment audit
		# produced (a sweep, a duplicate, an orphan, an impossible row) and the actions
		# proposed for it, waiting for a person to Apply. Machine-local - the rowids and
		# uuids name this machine's own rows - so the table sits in gb's forbidden
		# list and never rides the peer sync, exactly like staged_fixes.
		'create table if not exists staged_records (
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
		)',
		'create index if not exists idx1_staged_records on staged_records (signature)',
		'create index if not exists idx2_staged_records on staged_records (status)',
		# the Guide writes here, not into appointments: a staged row is a proposal a
		# person can look over and promote (or drop) before it becomes real
		'create table if not exists staged_appointments (
			uuid VARCHAR(255) unique,
			staged_time VARCHAR(255),
			server_time VARCHAR(255),
			ost VARCHAR(25),
			source VARCHAR(255),
			app VARCHAR(500),
			type VARCHAR(500),
			timestamp VARCHAR(25),
			title VARCHAR(500),
			notes LONGTEXT,
			data LONGTEXT,
			duration VARCHAR(25),
			device VARCHAR(255),
			status VARCHAR(25)
		)',
		'alter table staged_appointments add column server_time VARCHAR(255)',
		'alter table staged_appointments add column ost VARCHAR(25)',
		# the Guide's create now carries a length ("lasts 5 minutes") as the negative
		# accrual the tree stores; a staged row keeps it so promote writes it on
		'alter table staged_appointments add column duration VARCHAR(25)',
		# a staged row may instead be a change to an appointment that already exists:
		# "kind" tells the two apart, "target_uuid" names the appointment the change
		# edits, and "changes" is the JSON of the fields to set on promote
		'alter table staged_appointments add column kind VARCHAR(25)',
		'alter table staged_appointments add column target_uuid VARCHAR(255)',
		'alter table staged_appointments add column changes LONGTEXT',
		'create index if not exists idx1_staged on staged_appointments (status, staged_time)',
		'create table if not exists sync_log (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			server_time VARCHAR(255),
			signatorial VARCHAR(500),
			tbl VARCHAR(255),
			app VARCHAR(255),
			uuid VARCHAR(255),
			scope VARCHAR(255),
			ost VARCHAR(255),
			additional LONGTEXT
		)',
		# every insert runs through db_insert, which stamps ost; a sync_log created
		# before this column existed failed every tombstone write with "table
		# sync_log has no column named ost". This adds it to those databases.
		'alter table sync_log add column ost VARCHAR(255)',
		'create table if not exists sync_cursors (
			signatorial VARCHAR(500) PRIMARY KEY,
			cursor VARCHAR(50)
		)',
		# One row per running or recently finished sync, for the yellow dot. It is
		# machine-local (it describes this machine's socket work), so the table is
		# in gb's forbidden list and never rides the peer sync or a backup.
		'create table if not exists sync_jobs (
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
		)',
		'create index if not exists idx1_sync_jobs on sync_jobs (state, updated)',
		# One row per remote snapshot this machine is building for a peer, so the
		# puller can ask how the build is going instead of holding the request
		# open for every minute of it. The result is the same reply backup_now
		# used to return synchronously. Machine-local (it names a temp file on
		# this disk and belongs to one caller), so it is in gb's forbidden list.
		'create table if not exists sync_snapshots (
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
		)',
		# The first build of this table shipped without ost; db_insert always
		# stamps it, so the row never landed. Add it for machines that already
		# created the table (the guard skips the alter once the column is there).
		'alter table sync_snapshots add column ost VARCHAR(25)',
		'create index if not exists idx1_sync_snapshots on sync_snapshots (state, updated)',
		# One row per Dev migration: this machine (the donor) asked a linked new
		# device to pull the whole house from here. Machine-local - it names this
		# donor's roster and its own serve job - so it is in gb's forbidden list.
		'create table if not exists migrations (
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
		)',
		'create index if not exists idx1_migrations on migrations (state, updated)',
		# The error watch's catch: an error seen in the running logs, and the fix
		# the Coding agent proposed for it, staged until a person applies it.
		# Machine-local (the rows name this repo's files), so the table sits in
		# gb's forbidden list and never rides the peer sync or a backup.
		'create table if not exists staged_fixes (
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
		)',
		'create index if not exists idx1_staged_fixes on staged_fixes (signature)',
		'create index if not exists idx2_staged_fixes on staged_fixes (status)',
		# The house AI ledger: which machines can take AI work and were seen
		# recently (ai_house), which machine ran which job (ai_jobs), and each
		# machine's spend for the day (ai_budget). Unlike staged_fixes these carry
		# server_time and are not in gb's forbidden list, so they ride the ordinary
		# peer sync - the house cannot pay twice for one job and the day's budget is
		# one pot, not one per machine.
		'create table if not exists ai_house (
			uuid VARCHAR(255),
			machine VARCHAR(255) unique,
			has_model INT,
			seen VARCHAR(25),
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		'create table if not exists ai_jobs (
			uuid VARCHAR(255),
			job VARCHAR(255) unique,
			owner VARCHAR(255),
			at VARCHAR(25),
			state VARCHAR(25),
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		'create table if not exists ai_budget (
			uuid VARCHAR(255),
			machine VARCHAR(255),
			day VARCHAR(25),
			tokens INT,
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		'create unique index if not exists idx_ai_budget on ai_budget (machine, day)',
		# Every model call's usage, one row per call, so the balance chart can put
		# tokens against the minute they were spent in and name the model and the
		# role behind them. There is no natural key: two calls in the same minute
		# are two rows. server_time lets it ride the same peer sync as the rest of
		# the ledger.
		'create table if not exists ai_spend (
			uuid VARCHAR(255),
			machine VARCHAR(255),
			provider VARCHAR(100),
			model VARCHAR(100),
			role VARCHAR(100),
			-- the app and run that asked, so a spend can be attributed to a job
			-- rather than only to the broad role name
			app VARCHAR(100),
			run VARCHAR(100),
			minute VARCHAR(25),
			-- kept although nothing writes it now: the earlier hourly ledger put its
			-- timestamp here, and ai_spend_prune ages those rows out by it
			hour VARCHAR(25),
			tokens_in INT,
			tokens_out INT,
			-- the cached share of tokens_in (input the provider served from its
			-- prefix cache) and the input written into the cache, where the
			-- provider reports them; 0 is "unknown or none", never a promise
			tokens_cached INT,
			tokens_cache_write INT,
			calls INT,
			-- 1 when the provider reported usage, 0 for a call that could not
			-- report it, so a zero-token row is never mistaken for a free call
			metered INT,
			-- wall milliseconds the provider took for this call, so output tokens
			-- per second can be read per provider and model (0 when not timed)
			ms INT,
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		# db_insert always writes uuid and ost, so a ledger table built before they
		# were added refuses its own inserts; add them for existing installs.
		'alter table ai_house add column uuid VARCHAR(255)',
		'alter table ai_house add column ost VARCHAR(255)',
		'alter table ai_jobs add column uuid VARCHAR(255)',
		'alter table ai_jobs add column ost VARCHAR(255)',
		'alter table ai_budget add column uuid VARCHAR(255)',
		'alter table ai_budget add column ost VARCHAR(255)',
		# The per-call ledger replaced the hourly one. Existing installs keep the old
		# hour column (a duplicate ADD COLUMN is a warning the runner tolerates) and
		# the old unique (machine, provider, hour) index must go: on a per-call table
		# it would refuse the second call in the same hour. The indexes come after
		# the columns they name, or an older database would refuse them on the same
		# pass and never finish the migration.
		'alter table ai_spend add column minute VARCHAR(25)',
		'alter table ai_spend add column model VARCHAR(100)',
		'alter table ai_spend add column role VARCHAR(100)',
		'alter table ai_spend add column app VARCHAR(100)',
		'alter table ai_spend add column run VARCHAR(100)',
		'alter table ai_spend add column metered INT',
		'alter table ai_spend add column tokens_cached INT',
		'alter table ai_spend add column tokens_cache_write INT',
		'alter table ai_spend add column ms INT',
		'drop index if exists idx_ai_spend',
		'create index if not exists idx_ai_spend_minute on ai_spend (minute)',
		'create index if not exists idx_ai_spend_provider on ai_spend (provider, minute)',
		'create index if not exists idx_ai_spend_app on ai_spend (app, minute)',
		'create index if not exists idx_ai_spend_role on ai_spend (role, minute)',
		# A live Coding run reads its own token counts as it goes (the panel's
		# stats line), so the run index keeps that read off a full ledger scan.
		'create index if not exists idx_ai_spend_run on ai_spend (run)',
		# The ledger's day rollup: one row per natural key, so a panel can read a
		# day's spend without scanning every call. The uuid is derived from that
		# key (ai_spend_daily_uuid), so a peer's sync updates the row it already
		# holds instead of colliding with the unique natural key.
		'create table if not exists ai_spend_daily (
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
		)',
		# A rollup written before the cached share was carried has no column;
		# add it for existing installs (duplicate ADD COLUMN is tolerated).
		'alter table ai_spend_daily add column tokens_cached INT',
		'create unique index if not exists idx_ai_spend_daily on ai_spend_daily (machine, day, provider, model, role, app)',
		# A chart reads the rollup by day range, and the unique key starts with the
		# machine, so it cannot serve that read. The day index is what keeps a
		# year-long window off a table scan.
		'create index if not exists idx_ai_spend_daily_day on ai_spend_daily (day)',
		# The balance chart's one row. Unlike the old machine-local `cache` entry
		# (which gb's forbidden list keeps off the sync), this is a synced table: an
		# elected Crew reader writes it and every machine reads the same reading, so
		# a phone that slept through the laptop's sample still opens the same year.
		# The uuid is a fixed string - one row for the house.
		'create table if not exists ai_balance_reading (
			uuid VARCHAR(255),
			data LONGTEXT,
			timestamp VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(255)
		)',
		# The locator's own ledger: one row per name where.pl was asked about. A miss
		# is the row that matters - it is the lookup that sends an agent back to
		# grep - so Configure -> System can show the rate rather than guess it.
		# server_time lets it ride the same peer sync as the rest of the ledger.
		'create table if not exists where_calls (
			uuid VARCHAR(255),
			machine VARCHAR(255),
			minute VARCHAR(25),
			name VARCHAR(200),
			hit INT,
			hits INT,
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		'create index if not exists idx_where_calls_minute on where_calls (minute)',
		# The args, cwd and parent process of the call, as JSON. It is what tells a
		# busy agent from a person at a shell when a miss needs explaining.
		'alter table where_calls add column context VARCHAR(2000)',
		# An agent's own verdict on a lookup it acted on: right, or wrong with where
		# the real thing was. Kept apart from where_calls so the lookup ledger stays
		# immutable; the audit joins them by name and machine.
		'create table if not exists where_feedback (
			uuid VARCHAR(255),
			call_uuid VARCHAR(255),
			machine VARCHAR(255),
			minute VARCHAR(25),
			name VARCHAR(200),
			verdict VARCHAR(16),
			found VARCHAR(500),
			note VARCHAR(500),
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		'create index if not exists idx_where_feedback_minute on where_feedback (minute)',
		'create index if not exists idx_where_feedback_name on where_feedback (name, minute)',
		# The code index's own lookup ledger: one row per semantic query, with the
		# same caller context (origin and agent) as where_calls. The two tables read
		# together show whether agents reach the locators through the tools or fall
		# back to shelling out, and whether a person or an agent asked.
		'create table if not exists code_index_calls (
			uuid VARCHAR(255),
			machine VARCHAR(255),
			minute VARCHAR(25),
			query VARCHAR(400),
			matches INT,
			model VARCHAR(100),
			context VARCHAR(2000),
			ost VARCHAR(255),
			server_time VARCHAR(255)
		)',
		'create index if not exists idx_code_index_calls_minute on code_index_calls (minute)',
		# The MCP server's own call ledger: one row per jawnos_* tool call, with its
		# result size, duration and a sanitized argument summary, so the read and run
		# tools can be tuned from data instead of guesswork. Same caller context as
		# where_calls and rides the same sync. It never holds a command, query,
		# pattern or file body - only sizes, counts and paths.
		'create table if not exists mcp_calls (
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
		)',
		'create index if not exists idx_mcp_calls_minute on mcp_calls (minute)',
		# The hit the agent actually used, so a wrong report can be told apart:
		# a ranking complaint (the right answer was already among the hits, just
		# not first) is a different fix from a coverage gap.
		'alter table where_feedback add column selected VARCHAR(500)',
		# The audit's report, one row per machine. It lives here rather than in the
		# cache because the cache is machine-local: a run on the desktop has to be
		# the report the laptop shows. server_time lets it ride the ordinary peer
		# sync, and the natural-key uuid (where_audit_uuid) keeps one machine's
		# row the same row everywhere, so a peer updates it instead of adding a
		# second copy.
		'create table if not exists where_audit (
			uuid VARCHAR(255) unique,
			machine VARCHAR(255) unique,
			at VARCHAR(25),
			report LONGTEXT,
			ost VARCHAR(25),
			server_time VARCHAR(255)
		)',
		'alter table continent add column signatorial VARCHAR(500)',
		'alter table continent add column speed VARCHAR(25)',
		'alter table continent add column altitude VARCHAR(25)',
		'create table if not exists warehouse (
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
		)',
		'alter table mailbox add column conversation_uuid VARCHAR(255)',
		# The address tuple grew: institution, government, corporation, place,
		# vendor and event joined the social constructs, and an account stopped
		# being one. The account column stays so rows already filed under one keep
		# their record, but nothing addresses by it now. Backfill each new column
		# to its construct's default, or mail filed before this build would hide
		# behind NULL instead of joining the default dial.
		'alter table mailbox add column institution VARCHAR(255)',
		'alter table mailbox add column government VARCHAR(255)',
		'alter table mailbox add column corporation VARCHAR(255)',
		'alter table mailbox add column place VARCHAR(255)',
		'alter table mailbox add column vendor VARCHAR(255)',
		'alter table mailbox add column event VARCHAR(255)',
		"update mailbox set institution = 'house' where institution is null or institution = ''",
		"update mailbox set government = 'civic' where government is null or government = ''",
		"update mailbox set corporation = 'sole' where corporation is null or corporation = ''",
		"update mailbox set place = 'home' where place is null or place = ''",
		"update mailbox set vendor = 'market' where vendor is null or vendor = ''",
		"update mailbox set event = 'now' where event is null or event = ''",
		'alter table mailbox drop column artificial_intelligence',
		'alter table warehouse add column place VARCHAR(500)',
		'alter table warehouse add column type VARCHAR(25)',
		'alter table warehouse add column project VARCHAR(255)',
		'alter table warehouse add column account VARCHAR(255)',
		'alter table warehouse add column warranty VARCHAR(25)',
		# the warehouse is the ledger for money as well as stock now: a money move
		# carries the same fields the transaction did, so the budget can read it
		# without knowing it moved. kind names the three faces (stock/money/inventory)
		# so a row's purpose no longer rests on whether it happens to name an account.
		'alter table warehouse add column kind VARCHAR(25)',
		'alter table warehouse add column app VARCHAR(255)',
		'alter table warehouse add column movement VARCHAR(25)',
		'alter table warehouse add column vendor VARCHAR(255)',
		'alter table warehouse add column manufacturer VARCHAR(255)',
		'alter table warehouse add column currency VARCHAR(25)',
		'alter table warehouse add column amount VARCHAR(25)',
		'alter table warehouse add column tax VARCHAR(25)',
		'alter table warehouse add column aux VARCHAR(25)',
		'alter table warehouse add column total VARCHAR(25)',
		'alter table warehouse add column duration VARCHAR(25)',
		'alter table warehouse add column notes LONGTEXT',
		'alter table warehouse add column state VARCHAR(25)',
		'alter table warehouse add column source_uuid VARCHAR(255)',
		# The websocket connect writes the running code revision so a tab can reload
		# when it changes, but the column was never added to the table: every connect
		# failed with "table websockets has no column named revision", retried to the
		# driver's limit and left the tab unrecorded. Add it here for existing installs
		# (schema.sql carries it for a database built fresh).
		'alter table websockets add column revision VARCHAR(255)',
		# peers prove themselves with an Ed25519 signature now; the roster row
		# carries the public key (schema.sql has it for a fresh database).
		'alter table remote_machines add column pubkey LONGTEXT',
		# a grant is a lease, not a name: the scope a house may act at here, and
		# the epoch-ms instant it lapses. peer_allows reads them; an older row
		# with no scope keeps the trust it already had, so this is additive.
		# privilege is the relationship (citizen, peer, visitor, guest); scope is
		# what it may do here. The citizen's own machines are marked on the
		# remote_device_connect path, which only the shared house password opens.
		'alter table remote_machines add column privilege VARCHAR(25)',
		'alter table remote_machines add column grant_scope VARCHAR(25)',
		'alter table remote_machines add column grant_expires VARCHAR(25)',
		# An empty grant used to mean full trust. It means visitor now. A peer
		# that already holds a key was trusted under the old rule, so grandfather
		# it once; the marker is what makes this idempotent and keeps a grant
		# cleared later from silently regaining trust.
		"update remote_machines set grant_scope = 'trusted' where (grant_scope is null or grant_scope = '') and pubkey is not null and length(pubkey) > 0 and not exists (select 1 from cache where context = 'migration' and uuid = 'grant_scope_v2')",
		"insert or ignore into cache (uuid, context, app, server_time, timestamp) values ('grant_scope_v2', 'migration', '__president', " . &rightNow() . ", " . &rightNow() . ")",
		# A member machine cosigns the house crest with its peer key. crest_uuid is
		# the crest it backs and crest_cosig is its signed statement, so the roster
		# (and the card) can say which machines stand behind the crest.
		'alter table remote_machines add column crest_uuid VARCHAR(255)',
		'alter table remote_machines add column crest_cosig LONGTEXT',
		# paired devices: the browsers and phones a citizen has signed in once
		'create table if not exists paired_devices (uuid VARCHAR(255) unique, name VARCHAR(255), pubkey LONGTEXT, bio_pubkey LONGTEXT, privilege VARCHAR(25), status VARCHAR(25), timestamp VARCHAR(25), server_time VARCHAR(25), ost VARCHAR(25), last_seen VARCHAR(25), agent VARCHAR(500))',
		# a phone that has enrolled its biometric key: an EC P-256 key in the
		# Android Keystore that the OS releases only after the person authenticates
		'alter table paired_devices add column bio_pubkey LONGTEXT',
		# a readable origin for the Security page: phone, app, browser or the
		# desktop's WebKit windows
		'alter table paired_devices add column kind VARCHAR(25)',
		# device approvals: an ask that waits for a citizen, with the short code
		# shown on both screens (merges like the roster it becomes)
		'create table if not exists device_requests (uuid VARCHAR(255) unique, name VARCHAR(255), pubkey LONGTEXT, agent VARCHAR(500), code VARCHAR(25), status VARCHAR(25), device_uuid VARCHAR(255), remote_address VARCHAR(255), timestamp VARCHAR(25), server_time VARCHAR(25), ost VARCHAR(25))',
		'CREATE INDEX IF NOT EXISTS idx6_warehouse on warehouse (kind)',
		'CREATE INDEX idx1_tunnels on tunnels (signatorial)',
		'CREATE INDEX idx3_settings on settings (setting,value)',
		'CREATE INDEX idx4_settings on settings (setting,device,value)',
		# A row born with setting_initializer's default value is marked 'yes';
		# a row written because somebody chose it is marked 'no'. The sync merge
		# uses the mark, not the value, to decide whether a row may replace a
		# value another machine holds.
		'alter table settings add column seed VARCHAR(5)',
		'CREATE INDEX idx2_appts on appointments (app,timestamp)',
		'CREATE INDEX idx7_appts on appointments (timestamp,seen)',
		'CREATE INDEX idx8_appts on appointments (timestamp, stop_timestamp, seen, stop_seen)',
		'CREATE INDEX idx9_appts on appointments (stop_timestamp,stop_seen)',
		'CREATE INDEX idx10_appts on appointments (duties,next_duty)',
		'CREATE INDEX idx11_appts on appointments (app,server_time,status)',
		# The daily appointment rollup (lib/JawnOS/Domain/Rollup.pm): one row per
		# house-zone day, app and type. `if not exists` makes this a no-op on a
		# database built from database/schema.sql, so it never blocks the version.
		'create table if not exists appointments_daily (
			day VARCHAR(10),
			app VARCHAR(500),
			type VARCHAR(500),
			count INTEGER DEFAULT 0,
			total_ms INTEGER DEFAULT 0,
			first_ts VARCHAR(25),
			last_ts VARCHAR(25)
		)',
		'create unique index if not exists idx1_appointments_daily on appointments_daily (day, app, type)',
		# The steps views (database/schema.sql, DataCatalog/DataQuery): the daily
		# sum of the steps a health reading logs in appointments.measures (the
		# whole person, house walking included), the reading tagged with its
		# enclosing action session (widened by the named 2-minute session_buffer
		# so a late reading still lands), and the per-session rollup that keeps a
		# row for every action session and estimates the unmeasured ones from the
		# activity's measured rate. These are views, not tables, so nothing is
		# refreshed or synced. Drop and recreate them in dependency order so an
		# existing database gets the new shape; the same statements live in
		# database/schema.sql and t/1253 answers a walk's steps through them.
		'drop view if exists steps_per_session',
		'drop view if exists steps_in_session',
		'drop view if exists steps_daily',
		q{create view if not exists steps_daily AS
SELECT date(cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer) / 1000, 'unixepoch', 'localtime') AS day,
	sum(cast(json_extract(j.value, '$.steps') as integer)) AS steps,
	count(*) AS readings,
	max(cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer)) AS last_ts
FROM appointments a, json_each(a.measures) j
WHERE a.measures is not null and length(a.measures) > 2 and json_valid(a.measures)
	and cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer) between 946684800000 and 4102444800000
	and json_extract(j.value, '$.steps') is not null
GROUP BY day},
		q{create view if not exists steps_in_session AS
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
)},
		q{create view if not exists steps_per_session AS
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
FROM scored},
		# The time-of-day rollup (lib/JawnOS/Domain/Rollup.pm): one row per app and
		# kind (all/weekday/weekend), the rounded local start minute over the
		# plausible past starts. `if not exists` keeps it a no-op on a database
		# built from database/schema.sql.
		'create table if not exists appointments_timeofday (
			app VARCHAR(500),
			kind VARCHAR(10),
			avg_start_min INTEGER DEFAULT 0,
			count INTEGER DEFAULT 0,
			first_ts VARCHAR(25),
			last_ts VARCHAR(25)
		)',
		'create unique index if not exists idx1_appointments_timeofday on appointments_timeofday (app, kind)',
		'CREATE INDEX idx1_ws on websockets (app,browser_tab_id)',
		'CREATE INDEX idx3_ws on websockets (app,browser_tab_id,remote_address)',
		'CREATE INDEX idx2_ws on websockets (browser_tab_id)',
		# the retained session's own reads: an app's sessions over time, any
		# session over time, and the warranty cull. The time columns are text,
		# so the index matches the cast the queries make; a plain-column index
		# would not be used.
		'CREATE INDEX IF NOT EXISTS idx4_ws on websockets (app, cast(connected as integer))',
		'CREATE INDEX IF NOT EXISTS idx5_ws on websockets (cast(connected as integer))',
		'CREATE INDEX IF NOT EXISTS idx6_ws on websockets (cast(warranty as integer))',
		# One row per desktop window transition (open, close, minimize, restore), so
		# the clothesline can rebuild the day's window flow instead of reading the
		# one layout snapshot the websockets row overwrites. The time columns are
		# text; each index casts them exactly as the queries do.
		'create table if not exists window_events (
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
			ost VARCHAR(25)
		)',
		# A house that already had window_events predates the browser identity; the
		# create table above is a no-op there, so the column arrives here.
		'alter table window_events add column device_id VARCHAR(255)',
		'create index if not exists idx1_window_events on window_events (app, cast(timestamp as integer))',
		'create index if not exists idx2_window_events on window_events (browser_tab_id, cast(timestamp as integer))',
		'create index if not exists idx3_window_events on window_events (window_id, cast(timestamp as integer))',
		'create index if not exists idx4_window_events on window_events (cast(warranty as integer))',
		'create index if not exists idx5_window_events on window_events (device_id, cast(timestamp as integer))',
		# One row per pill opened from the rail: the app, the moment, and the head
		# position the person was looking at. The press that follows is an appoint-
		# ment with source press/nfc, so the audit can pair shown with taken.
		'create table if not exists clothesline_opens (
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
			warranty VARCHAR(25)
		)',
		'create index if not exists idx1_clothesline_opens on clothesline_opens (app, cast(timestamp as integer))',
		# The lead arrived after the first opens: how many waves past the head's
		# first pill the clicked one sat, so the audit can say whether a farther
		# routine is ever taken.
		'alter table clothesline_opens add column lead VARCHAR(25)',
		'create index if not exists idx2_clothesline_opens on clothesline_opens (cast(timestamp as integer))',
		'create index if not exists idx3_clothesline_opens on clothesline_opens (cast(warranty as integer))',
		# One row per head the rail actually hung, written when the head changes. It
		# is the exposure half of the opens table: the pills that were shown, not
		# only the ones a person clicked.
		'create table if not exists clothesline_hangs (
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
			warranty VARCHAR(25)
		)',
		'create index if not exists idx1_clothesline_hangs on clothesline_hangs (cast(timestamp as integer))',
		'create index if not exists idx2_clothesline_hangs on clothesline_hangs (cast(warranty as integer))',
		'CREATE INDEX idx2_continent on continent (app,uuid)',
		# navigation_information asks continent for the current (type='temporary')
		# positions on every centre-view poll; with only (app) indexed that was a
		# full scan of the whole position history - 116k rows and growing - on
		# every tick. (type, signatorial, warranty) turns it into a lookup.
		'CREATE INDEX IF NOT EXISTS idx6_continent on continent (type, signatorial, warranty)',
		# The clothesline names the ground from the last two days of fixes and
		# reads the stays around it from two months of them. Both queries cast
		# continent's text columns, so neither of the indexes above can serve
		# them and each was a full scan of the whole position history - 123k
		# rows here and growing. The expression indexes match the casts exactly.
		'CREATE INDEX IF NOT EXISTS idx7_continent on continent (cast(timestamp as integer))',
		'CREATE INDEX IF NOT EXISTS idx8_continent on continent (cast(latitude as real), cast(longitude as real), cast(timestamp as integer))',
		'CREATE INDEX idx1_security on security (level)',
		'CREATE INDEX idx2_security on security (level,server_time)',
		'CREATE INDEX idx1_cache on cache (app,device,context,subcontext)',
		'CREATE INDEX idx1_backups on backups (signatorial,recipient)',
		'CREATE INDEX idx1_mailbox on mailbox (contact)',
		'CREATE INDEX idx2_mailbox on mailbox (community,club,team,project,account,person)',
		'CREATE INDEX idx1_backups on backups (recipient,signatorial,ost)',
		'CREATE INDEX idx2_backups on backups (recipient,signatorial)',
		'CREATE INDEX idx3_backups on backups (recipient,signatorial,ost,reason)',
		'CREATE INDEX idx4_backups on backups (recipient,signatorial,reason)',
		# warehouse: stock/money lookups by item, place, source document and account
		'CREATE INDEX IF NOT EXISTS idx1_warehouse on warehouse (item)',
		'CREATE INDEX IF NOT EXISTS idx2_warehouse on warehouse (place)',
		'CREATE INDEX IF NOT EXISTS idx3_warehouse on warehouse (app_uuid)',
		'CREATE INDEX IF NOT EXISTS idx4_warehouse on warehouse (account)',
		'CREATE INDEX IF NOT EXISTS idx5_warehouse on warehouse (place,item)',
		# item catalog lookups are all "where app = ?"
		'CREATE INDEX IF NOT EXISTS idx1_model on model (app)',
		'CREATE INDEX IF NOT EXISTS idx1_option on option (app)',
		'CREATE INDEX IF NOT EXISTS idx1_option_category on option_category (app)',
		'CREATE INDEX IF NOT EXISTS idx1_subcategory on subcategory (app)',
		# settings_grabber reads by (app,device); setters read by (app,setting)
		'CREATE INDEX IF NOT EXISTS idx5_settings on settings (app,device)',
		'CREATE INDEX IF NOT EXISTS idx6_settings on settings (app,setting)',
		# transactions pull their documents by (type,app)
		'CREATE INDEX IF NOT EXISTS idx12_appts on appointments (type,app)',
		# inventory_details matches appointments by app or model; without an index
		# on model the model half of that or scans the whole table
		'CREATE INDEX IF NOT EXISTS idx13_appts on appointments (model)',
		# the peer sync check counts appointments above a watermark; server_time is
		# not a prefix of idx11 (app,server_time,status), so that count was a full
		# scan of the whole table on every two-minute tick
		'CREATE INDEX IF NOT EXISTS idx14_appts on appointments (server_time)',
		# the manager warms its app search on every page load and again on focus
		# with a count and a distinct over appointments by account. Neither is a
		# prefix of an existing index, so both were a full scan of the whole table
		# - 117k rows here, more on a phone whose database has run longer.
		'CREATE INDEX IF NOT EXISTS idx15_appts on appointments (account)',
		# The alarm's silence pass asks for closed sessions since the oldest open
		# start every five seconds. stop_timestamp is text, so the query casts it;
		# without this expression index SQLite walks every stop row (114k here) and
		# sorts. The partial index serves the range and the order in one seek, and
		# Silence.pm's lookup ranges on this expression.
		'CREATE INDEX IF NOT EXISTS idx16_appts on appointments (cast(stop_timestamp as integer)) WHERE stop_seen is not null and stop_timestamp is not null',
		# remote machines are looked up by connection state and ip
		'CREATE INDEX IF NOT EXISTS idx1_remote_machines on remote_machines (connection)',
		'CREATE INDEX IF NOT EXISTS idx2_remote_machines on remote_machines (ip)',
		# mailbox reads by uuid, by (email,status), and by pen conversations
		'CREATE INDEX IF NOT EXISTS idx3_mailbox on mailbox (uuid)',
		'CREATE INDEX IF NOT EXISTS idx4_mailbox on mailbox (email,status)',
		'CREATE INDEX IF NOT EXISTS idx5_mailbox on mailbox (contact,conversation_uuid)',
		# Redundant indexes retired after a plans-and-usage audit: byte-for-byte
		# duplicates, prefixes of an index that is kept, or shapes the planner never
		# chose. The creates are gone from this list on purpose - leave one behind and
		# it would be recreated on the next run because migration_already_applied
		# checks sqlite_master rather than a ledger.
		'DROP INDEX IF EXISTS idx1_settings',
		'DROP INDEX IF EXISTS idx1_appts',
		'DROP INDEX IF EXISTS idx3_appts',
		'DROP INDEX IF EXISTS idx4_appts',
		'DROP INDEX IF EXISTS idx5_appts',
		'DROP INDEX IF EXISTS idx6_appts',
		'DROP INDEX IF EXISTS idx3_continent',
		'DROP INDEX IF EXISTS idx4_continent',
		'DROP INDEX IF EXISTS idx5_continent',
		# idx2_continent (app,uuid) is a prefix match for idx1_continent (app), and
		# idx4_settings (setting,device,value) covers idx2_settings (setting,device);
		# the planner never chose either shorter index. The matching creates above
		# are gone so the next pass cannot bring them back.
		'DROP INDEX IF EXISTS idx1_continent',
		'DROP INDEX IF EXISTS idx2_settings',
		# Document numbering: one monotonic series per kind. The hub mints from
		# next_number; a device that is offline takes from a block the hub reserved
		# for it (number_blocks), so a phone in a cement building can still write an
		# invoice without sharing a number with anyone. The fixed uuid is deliberate:
		# one row has the same uuid on every machine, so the ordinary uuid merge has
		# one row to compare rather than two rows to reconcile.
		'create table if not exists numbering (
			uuid VARCHAR(255) unique,
			series VARCHAR(50) unique,
			next_number INTEGER,
			block_size INTEGER,
			timestamp VARCHAR(25),
			server_time VARCHAR(500),
			ost VARCHAR(25)
		)',
		'create table if not exists number_blocks (
			uuid VARCHAR(255) unique,
			series VARCHAR(50),
			device VARCHAR(255),
			from_number INTEGER,
			to_number INTEGER,
			used INTEGER,
			timestamp VARCHAR(25),
			server_time VARCHAR(500),
			ost VARCHAR(25)
		)',
		# A device can only own one block at a given first number; a retried reserve
		# therefore cannot create a second row for the same range.
		'create unique index if not exists idx1_number_blocks on number_blocks (series, device, from_number)',
		'create index if not exists idx2_number_blocks on number_blocks (series, device, used)',
		# The Store register's drawer. A shift is opened with a float and an
		# associate; cash sales carry its uuid in data.register.shift_uuid, and End
		# of day counts the drawer, records over or short and locks the row.
		'create table if not exists store_shift (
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
			server_time VARCHAR(25),
			ost VARCHAR(25)
		)',
		'create index if not exists idx1_store_shift on store_shift (device, status)',
		# Who counted and locked the drawer, when a person was unlocked to do it.
		'alter table store_shift add column closed_by VARCHAR(500)',
		'alter table store_shift add column closed_by_uuid VARCHAR(255)',
		# The Register's open orders. A row is an order being worked on, not a sale;
		# it has to survive the prefork pool handing the next tap to another worker
		# (or recycling this one), which a hash in memory did not. A seat names
		# where on the floorplan the order is sitting; status is open or archived.
		'create table if not exists store_order (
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
		)',
		'create index if not exists idx1_store_order on store_order (device)',
		'create index if not exists idx2_store_order on store_order (seat)',
		'create index if not exists idx3_store_order on store_order (status)',
		# A row written before status existed is still an open order.
		'alter table store_order add column status VARCHAR(25)',
		'alter table store_order add column archived_at VARCHAR(25)',
		"update store_order set status = 'open' where status is null or status = ''",
		# One seating plan: a picture of the room and the seats placed on it as one
		# JSON value. x and y are percentages, so the plan fits any screen.
		'create table if not exists store_floorplan (
			uuid VARCHAR(255) unique,
			name VARCHAR(255),
			image LONGTEXT,
			seats LONGTEXT,
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		# The first invoice and the first quote are 1001. next_number is the number
		# the next allocation returns, so minting subtracts one from the advanced
		# value (and a block subtracts its size).
		"insert or ignore into numbering (uuid, series, next_number, block_size, timestamp, server_time, ost) values ('numbering:invoice', 'invoice', 1001, 100, " . &rightNow() . ", " . &rightNow() . ", " . &rightNow() . ")",
		"insert or ignore into numbering (uuid, series, next_number, block_size, timestamp, server_time, ost) values ('numbering:quote', 'quote', 1001, 100, " . &rightNow() . ", " . &rightNow() . ", " . &rightNow() . ")",
		# The Guide's turn ledger: one row per answer, so a verdict names the exact
		# turn it is about and retrieval can learn from earlier turns. The old
		# write-only guide_feedback ring is migrated into it below.
		'CREATE TABLE IF NOT EXISTS guide_turn (
			uuid VARCHAR(255) unique,
			timestamp VARCHAR(25),
			ost VARCHAR(25),
			server_time VARCHAR(25),
			device VARCHAR(255),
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
			model VARCHAR(255),
			fallback VARCHAR(255),
			latency_ms VARCHAR(25),
			path VARCHAR(25),
			cache_hit VARCHAR(5),
			error LONGTEXT
		)',
		'CREATE INDEX IF NOT EXISTS idx1_guide_turn ON guide_turn (timestamp)',
		'CREATE INDEX IF NOT EXISTS idx2_guide_turn ON guide_turn (device, timestamp)',
		'CREATE INDEX IF NOT EXISTS idx3_guide_turn ON guide_turn (topic, timestamp)',
		'CREATE INDEX IF NOT EXISTS idx4_guide_turn ON guide_turn (verdict, timestamp)',
		'CREATE INDEX IF NOT EXISTS idx5_guide_turn ON guide_turn (conversation, timestamp)',
		# The Guide's request timer: one row per front door and per whisper
		# transcription, with the named stage breakdown as JSON. It is in gb's
		# forbidden list, so it is this machine's own diagnostic and never rides
		# the peer sync. No question or answer is stored here.
		'CREATE TABLE IF NOT EXISTS guide_timing (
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
		)',
		'CREATE INDEX IF NOT EXISTS idx1_guide_timing ON guide_timing (timestamp)',
		'CREATE INDEX IF NOT EXISTS idx2_guide_timing ON guide_timing (source, timestamp)',
		# Every successful Evaluation report, sealed in the body and kept so the
		# agent can see what it already said and require a relationship to persist
		# before the house files or prunes it. server_time puts it on the peer sync;
		# the report text stays sealed under the house key.
		'create table if not exists evaluation_history (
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
		)',
		'create index if not exists idx1_evaluation_history on evaluation_history (app, timestamp)',
		'create index if not exists idx2_evaluation_history on evaluation_history (app, kind, timestamp)',
		'create index if not exists idx3_evaluation_history on evaluation_history (run)',
		# Concurrent workers could run the legacy migration before any of them
		# recorded the backfill; the same report or headline then landed once per
		# worker. Keep one row per scope/kind/time/content and make that the
		# contract for every later write.
		'delete from evaluation_history where rowid not in (select min(rowid) from evaluation_history group by app, kind, timestamp, body_hash)',
		'create unique index if not exists idx4_evaluation_history_unique on evaluation_history (app, kind, timestamp, body_hash)',
		# Who was speaking on a turn: the person id the session or paired device
		# resolved to. Only the id is stored - never a name or a credential.
		'alter table guide_turn add column person VARCHAR(255)',
		# Why a prose turn was replayed as the pending choice: 'choice' today.
		# schema.sql carries it for a new database; an older one gets it here.
		'alter table guide_turn add column rescue VARCHAR(25)',
		# The sentence a read-back missed on, when a write ran but the app's own
		# state still disagreed. schema.sql carries it for a new database; an
		# older one gets it here. The audit names the state instead of only the
		# unverified outcome.
		'alter table guide_turn add column verify_miss VARCHAR(255)',
		# What the Guide audit did about a bad turn: 'worked' says code has been
		# worked on and 'corrected' says the call itself is corrected; blank is
		# open. fix_note is a short, redacted pointer (file:line or commit).
		# schema.sql carries them for a new database; an older one gets them here.
		'alter table guide_turn add column fix_state VARCHAR(25)',
		'alter table guide_turn add column fix_at VARCHAR(25)',
		'alter table guide_turn add column fix_note VARCHAR(255)',
		# The Guide's tool holding table: a requested binding (closed JSON that maps
		# words to a declared action) or a patch (whole files and a test, built by
		# the Coding agent and merged on a repo machine). It syncs like every other
		# non-forbidden table; the rows are inert data, never eval'd.
		'create table if not exists agent_tools (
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
		)',
		'create index if not exists idx1_agent_tools on agent_tools (status, created_at)',
		'create index if not exists idx2_agent_tools on agent_tools (kind, status)',
		'create index if not exists idx3_agent_tools on agent_tools (name)',
		# The agentic-mode durable store (phase 5): conversations, their turns, and
		# the run/step history the old settings blob could not keep. Every row
		# carries server_time and ost, so the sync rail discovers the tables. Same
		# column order as database/schema.sql (t/245 compares the data store).
		'create table if not exists agent_conversation (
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
		)',
		'create unique index if not exists idx1_agent_conversation on agent_conversation (kind, name)',
		'create table if not exists agent_turn (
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
		)',
		'create index if not exists idx1_agent_turn on agent_turn (kind, name, created_at)',
		'create table if not exists agent_run (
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
		)',
		'create table if not exists agent_step (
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
		)',
		'create index if not exists idx1_agent_step on agent_step (run_id, seq)',
		# The machine-local jawncode index and its meta (docs/jawncode-index.md): a
		# compact copy derived from the merged agent_tools rows. Both carry
		# server_time, so the sync rail would otherwise discover them; they are
		# named in $gb::forbidden and never leave the machine.
		'create table if not exists jawncode_index (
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
		)',
		'create index if not exists idx1_jawncode_index on jawncode_index (kind)',
		'create table if not exists jawncode_index_meta (
			uuid VARCHAR(255) unique,
			schema_version INTEGER,
			watermark VARCHAR(25),
			built_at VARCHAR(25),
			count INTEGER,
			build_ms INTEGER,
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		# Stage's scene, mode, run and device records (JawnOS::Stage::Store and
		# JawnOS::Stage::Devices). Definitions are house-wide and a run is per
		# machine; every table carries server_time so the sync rail discovers it
		# without a separate list. The JSON columns keep the API's hash shape,
		# the scalar columns are the query keys.
		'create table if not exists stage_scene (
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
		)',
		'create index if not exists idx1_stage_scene on stage_scene (name, room)',
		'create table if not exists stage_mode (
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
		)',
		'create index if not exists idx1_stage_mode on stage_mode (name)',
		'create table if not exists stage_run (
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
		)',
		'create index if not exists idx1_stage_run on stage_run (machine, started)',
		'create table if not exists stage_device (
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
		)',
		'create index if not exists idx1_stage_device on stage_device (name, room)',
		'create index if not exists idx2_stage_device on stage_device (name)',
		'create table if not exists stage_room (
			uuid VARCHAR(255) unique,
			name VARCHAR(255),
			payload LONGTEXT,
			position INTEGER,
			version INTEGER,
			updated VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		'create index if not exists idx1_stage_room on stage_room (name)',
		'create table if not exists stage_show (
			uuid VARCHAR(255) unique,
			name VARCHAR(255),
			payload LONGTEXT,
			position INTEGER,
			version INTEGER,
			updated VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		'create index if not exists idx1_stage_show on stage_show (name)',
		# The online remote-code catalogue (a source file per brand/kind/model)
		# and the parsed NEC buttons, kept so a brand or type can be searched
		# and imported without a second network call.
		'create table if not exists stage_code_source (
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
		)',
		'create index if not exists idx1_stage_code_source on stage_code_source (brand, kind, model)',
		'create index if not exists idx2_stage_code_source on stage_code_source (id)',
		'create table if not exists stage_remote_code (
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
		)',
		'create index if not exists idx1_stage_remote_code on stage_remote_code (brand, kind, model)',
		'create index if not exists idx2_stage_remote_code on stage_remote_code (source_uuid)',
		# The House persona, one row per version (docs/personality-roadmap.md,
		# "The persona record"). Only the active row reaches a prompt; the JSON
		# columns carry the axes, examples, charter and agenda, and created/
		# created_by/promoted_by record the people (or machines) who wrote it.
		'create table if not exists persona (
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
		)',
		'create index if not exists idx1_persona on persona (status)',
		'create index if not exists idx2_persona on persona (version)',
		'create table if not exists office_document (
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
		)',
		'create index if not exists idx1_office_document on office_document (kind, status)',
		'create index if not exists idx2_office_document on office_document (appointment_uuid)',
		'create table if not exists office_revision (
			uuid VARCHAR(255) unique,
			document_uuid VARCHAR(255),
			version INTEGER,
			summary VARCHAR(255),
			model LONGTEXT,
			export_path VARCHAR(500),
			timestamp VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		'create index if not exists idx1_office_revision on office_revision (document_uuid, version)',
		'create table if not exists office_asset (
			uuid VARCHAR(255) unique,
			document_uuid VARCHAR(255),
			file VARCHAR(500),
			mime VARCHAR(100),
			size INTEGER,
			sha256 VARCHAR(64),
			timestamp VARCHAR(25),
			server_time VARCHAR(255),
			ost VARCHAR(25)
		)',
		'create index if not exists idx1_office_asset on office_asset (document_uuid)',
		'create index if not exists idx2_office_asset on office_asset (sha256)',
		'create table if not exists voice_profile (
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
		)',
		'create index if not exists idx1_voice_profile on voice_profile (person_uuid)',
		# The Guide's eye-tracking gate: one sealed face descriptor per person,
		# measured in the browser and compared by distance; no picture is kept.
		'create table if not exists face_profile (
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
		)',
		'create index if not exists idx1_face_profile on face_profile (person_uuid)',
		# Peer sync merges each row by its uuid (Manager/Part17 merge_table_rows).
		# A synced table with no uuid index turns that lookup into a full scan per
		# row: merging 20k warehouse rows read ~150GB and burned a phone/laptop
		# core for minutes. Index the uuid on the synced tables that lacked one.
		'CREATE INDEX IF NOT EXISTS idx7_warehouse on warehouse (uuid)',
		'create index if not exists idx_where_calls_uuid on where_calls (uuid)',
		'create index if not exists idx_where_feedback_uuid on where_feedback (uuid)',
		'create index if not exists idx_ai_spend_uuid on ai_spend (uuid)',
		'create index if not exists idx_ai_jobs_uuid on ai_jobs (uuid)',
		'create index if not exists idx_ai_house_uuid on ai_house (uuid)',
		'create index if not exists idx_ai_budget_uuid on ai_budget (uuid)',
		'create index if not exists idx_ai_balance_reading_uuid on ai_balance_reading (uuid)',
		'create index if not exists idx_agent_run_uuid on agent_run (uuid)',
		'create index if not exists idx_scan_house_uuid on scan_house (uuid)',
		'create index if not exists idx_scan_jobs_uuid on scan_jobs (uuid)',
		'create index if not exists idx_jawncode_index_uuid on jawncode_index (uuid)',
		'create index if not exists idx_tunnels_uuid on tunnels (uuid)',
		# mcp_calls and code_index_calls were created without a unique uuid and
		# only a minute index, so the merge's per-row uuid lookup scanned the
		# whole table: merging ~5k mcp_calls rows into a 130k-row table burned a
		# laptop core for ~80s per pull. Index their uuid too.
		'create index if not exists idx_mcp_calls_uuid on mcp_calls (uuid)',
		'create index if not exists idx_code_index_calls_uuid on code_index_calls (uuid)',
		# Battery and power log (docs/power-log.md): raw samples stay local,
		# rollups sync, and every row carries the version that recorded it.
		'create table if not exists power_sample (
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
		)',
		'create index if not exists idx1_power_sample_device on power_sample (device, cast(at as integer))',
		'create index if not exists idx2_power_sample_at on power_sample (cast(at as integer))',
		'create table if not exists power_bucket (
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
		)',
		'create index if not exists idx1_power_bucket on power_bucket (device, tier, cast(bucket_start as integer))',
		'create index if not exists idx2_power_bucket_end on power_bucket (cast(bucket_end as integer))',
		'alter table power_bucket add column latency_ms VARCHAR(25)',
		'alter table power_bucket add column latency_max VARCHAR(25)',
		'alter table power_bucket add column latency_n VARCHAR(25)',
		'alter table power_bucket add column latency_kinds LONGTEXT',
		'create table if not exists webui_presence (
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
		)',
		'create index if not exists idx1_webui_presence_device on webui_presence (device, cast(started_at as integer))',
		'create index if not exists idx2_webui_presence_open on webui_presence (device, browser_tab_id, ended_at)',
		'create table if not exists webui_latency (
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
		)',
		'create index if not exists idx1_webui_latency_device on webui_latency (device, cast(at as integer))',
		'create index if not exists idx2_webui_latency_at on webui_latency (cast(at as integer))'
	];
	foreach my $t ( qw/model option option_category subcategory/) {
		foreach my $h ( qw/month day hour wday/ ) {
			push @{$commands}, 'alter table ' . $t . ' add column def_' . $h . ' VARCHAR(500)';
		}
	}
	if ($data->{'commands'}) {
		$commands = $data->{'commands'};
	}
	if (defined $data->{'duty'} && $data->{'duty'} eq 'list') {
		return $commands;
	}
	else {
		# The schema is migrated once per version, not on every call. The version
		# whose pass completed is kept in the database; while it still matches the
		# code's own version there is nothing new to apply. The commands are
		# idempotent and each carries its own guard, but that guard is a query per
		# command - and this runs at every login, every merge and every boot.
		my $current = &subs::jawn_version();
		my $local = $data->{'commands'} ? 0 : 1;
		if ($local) {
			my $applied = &subs::setting_grabber({ app => '__president', setting => 'schema_version' });
			return if $applied && $applied eq $current;
		}
		my ($db,$database,$sql) = &subs::database_grabber();
		my $failed = 0;
		foreach my $command (@{$commands}) {
			next if &migration_already_applied($command);
			my $ok = eval { &subs::db_query($command); 1 };
			$failed++ unless $ok;
		}
		# Deliberately no pragma tuning here. The handle is shared by the whole
		# process for its lifetime now, and the tuning that used to live here
		# (no busy timeout, no mmap, a 200MB page cache) ran after the commands
		# anyway - it could not have sped the migration up, it just left the
		# process failing every later contended write with "database is locked".
		# A one-off migration that wants its own settings should open its own
		# Mojo::SQLite, not borrow this one.
		# Statistics are the exception: after schema or index changes the planner's
		# numbers describe a database that no longer exists, and optimize only
		# re-runs ANALYZE where they are stale or missing. The alarm haircut carries
		# the same pair, for installs that have that utility switched on.
		eval { $db->query('PRAGMA analysis_limit=400;'); };
		eval { $db->query('PRAGMA optimize;'); };
		# The Guide's find over appointments (app, file, notes): an external-content
		# FTS5 table with triggers that keep it in step with every write. This is a
		# separate, ordered step rather than a row in the command list above: an
		# engine built without FTS5 must not create the triggers, or the first
		# appointment write would fail on a missing index table. When the virtual
		# table cannot be created, the find keeps its LIKE scan and the rest of the
		# schema pass (and the version record) is untouched. The index itself is
		# filled once, guarded by a marker in this machine's own settings, so a
		# later release never rebuilds 100k rows; a failed rebuild leaves the
		# marker unset for the next pass, and scripts/find_fts_backfill.pl can
		# force it.
		# The FTS trigger-free switch (jawnql slice 5, job 00000893): the DAL
		# owns appointments_fts/notes_fts maintenance (Key.pm
		# legacy_fts_maintain). An unset flag means trigger-free (the shipped
		# default); an explicit 0/false JAWNOS_FTS_TRIGGER_FREE or __president
		# setting is the legacy trigger rollback. Mirrors Key.pm's flag read.
		my $fts_trigger_free = sub {
			my $flag = $ENV{JAWNOS_FTS_TRIGGER_FREE};
			$flag = eval { &subs::setting_grabber({ app => '__president', setting => 'legacy_fts_trigger_free' }) }
				unless defined $flag && length $flag;
			return 1 unless defined $flag && length $flag;
			return $flag ? 1 : 0;
		};
		# The migration persists the trigger-free default as this machine's
		# setting before the triggers are dropped, so Key.pm's DAL (whose own
		# absent default is off in older builds) is on when the triggers go.
		my $ensure_fts_dal_flag = sub {
			return if defined $ENV{JAWNOS_FTS_TRIGGER_FREE} && length $ENV{JAWNOS_FTS_TRIGGER_FREE};
			my $stored = eval { &subs::setting_grabber({ app => '__president', setting => 'legacy_fts_trigger_free' }) };
			return if defined $stored && length $stored;
			eval { &subs::setting_setter({ app => '__president', setting => 'legacy_fts_trigger_free', value => '1' }) };
		};
		if ($local && !$failed) {
			my $fts_table = q{CREATE VIRTUAL TABLE IF NOT EXISTS appointments_fts USING fts5(app, file, notes, content='appointments', content_rowid='rowid')};
			my @fts_trigger = (
				q{CREATE TRIGGER IF NOT EXISTS appointments_fts_ai AFTER INSERT ON appointments BEGIN INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END},
				q{CREATE TRIGGER IF NOT EXISTS appointments_fts_ad AFTER DELETE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); END},
				q{CREATE TRIGGER IF NOT EXISTS appointments_fts_au AFTER UPDATE ON appointments BEGIN INSERT INTO appointments_fts(appointments_fts, rowid, app, file, notes) VALUES ('delete', old.rowid, old.app, old.file, old.notes); INSERT INTO appointments_fts(rowid, app, file, notes) VALUES (new.rowid, new.app, new.file, new.notes); END},
			);
			my $fts_ready = eval {
				&subs::db_query("select 1 from sqlite_master where type = 'table' and name = 'appointments_fts'")->hashes->[0];
			};
			unless ($fts_ready) {
				$fts_ready = eval { &subs::db_query($fts_table); 1 };
				&subs::say_it('find_fts unavailable, staying on the LIKE scan: ' . ($@ || 'unknown error')) unless $fts_ready;
			}
			if ($fts_ready) {
				if ($fts_trigger_free->()) {
					$ensure_fts_dal_flag->();
					# Trigger-free default: the DAL (Key.pm legacy_fts_maintain) owns
					# the index. Never create the triggers here; drop any left by
					# an older house, then rebuild once so the index is exact
					# before the first trigger-free write lands.
					for my $t (qw(appointments_fts_ai appointments_fts_ad appointments_fts_au)) {
						eval { &subs::db_query(qq{DROP TRIGGER IF EXISTS $t}); 1 }
							or &subs::say_it(qq{appointments_fts trigger drop failed: } . ($@ || 'unknown error'));
					}
					my $switched = eval { &subs::setting_grabber({ app => '__president', setting => 'find_fts_trigger_free_ready' }) };
					unless ($switched) {
						my $ok = eval { &subs::db_query(q{insert into appointments_fts(appointments_fts) values('rebuild')}); 1 };
						if ($ok) {
							&subs::setting_setter({ app => '__president', setting => 'find_fts_ready', value => '1' });
							&subs::setting_setter({ app => '__president', setting => 'find_fts_trigger_free_ready', value => '1' });
						}
						else {
							&subs::say_it('find_fts backfill failed: ' . ($@ || 'unknown error'));
						}
					}
				}
				else {
					foreach my $trigger (@fts_trigger) {
						eval { &subs::db_query($trigger); 1 }
							or &subs::say_it('find_fts trigger failed: ' . ($@ || 'unknown error'));
					}
					my $built = eval { &subs::setting_grabber({ app => '__president', setting => 'find_fts_ready' }) };
					unless ($built) {
						my $ok = eval { &subs::db_query(q{insert into appointments_fts(appointments_fts) values('rebuild')}); 1 };
						if ($ok) {
							&subs::setting_setter({ app => '__president', setting => 'find_fts_ready', value => '1' });
						}
						else {
							&subs::say_it('find_fts backfill failed: ' . ($@ || 'unknown error'));
						}
					}
				}
			}
		}
		# The notes app's free-text search (text, app). Same shape as the find index:
		# an external-content FTS5 table with the three triggers, guarded so an engine
		# without FTS5 keeps the LIKE scan and the schema pass still records its
		# version. `notes` has a uuid but no INTEGER PRIMARY KEY, so the triggers key on
		# rowid exactly as appointments' do. The first fill is guarded by its own marker.
		if ($local && !$failed) {
			my $notes_table = q{CREATE VIRTUAL TABLE IF NOT EXISTS notes_fts USING fts5(text, app, content='notes', content_rowid='rowid')};
			my @notes_trigger = (
				q{CREATE TRIGGER IF NOT EXISTS notes_fts_ai AFTER INSERT ON notes BEGIN INSERT INTO notes_fts(rowid, text, app) VALUES (new.rowid, new.text, new.app); END},
				q{CREATE TRIGGER IF NOT EXISTS notes_fts_ad AFTER DELETE ON notes BEGIN INSERT INTO notes_fts(notes_fts, rowid, text, app) VALUES ('delete', old.rowid, old.text, old.app); END},
				q{CREATE TRIGGER IF NOT EXISTS notes_fts_au AFTER UPDATE ON notes BEGIN INSERT INTO notes_fts(notes_fts, rowid, text, app) VALUES ('delete', old.rowid, old.text, old.app); INSERT INTO notes_fts(rowid, text, app) VALUES (new.rowid, new.text, new.app); END},
			);
			my $notes_ready = eval {
				&subs::db_query("select 1 from sqlite_master where type = 'table' and name = 'notes_fts'")->hashes->[0];
			};
			unless ($notes_ready) {
				$notes_ready = eval { &subs::db_query($notes_table); 1 };
				&subs::say_it('notes_fts unavailable, staying on the LIKE scan: ' . ($@ || 'unknown error')) unless $notes_ready;
			}
			if ($notes_ready) {
				if ($fts_trigger_free->()) {
					$ensure_fts_dal_flag->();
					# Trigger-free default, same switch as appointments above.
					for my $t (qw(notes_fts_ai notes_fts_ad notes_fts_au)) {
						eval { &subs::db_query(qq{DROP TRIGGER IF EXISTS $t}); 1 }
							or &subs::say_it(qq{notes_fts trigger drop failed: } . ($@ || 'unknown error'));
					}
					my $switched = eval { &subs::setting_grabber({ app => '__president', setting => 'notes_fts_trigger_free_ready' }) };
					unless ($switched) {
						my $ok = eval { &subs::db_query(q{insert into notes_fts(notes_fts) values('rebuild')}); 1 };
						if ($ok) {
							&subs::setting_setter({ app => '__president', setting => 'notes_fts_ready', value => '1' });
							&subs::setting_setter({ app => '__president', setting => 'notes_fts_trigger_free_ready', value => '1' });
						}
						else {
							&subs::say_it('notes_fts backfill failed: ' . ($@ || 'unknown error'));
						}
					}
				}
				else {
					foreach my $trigger (@notes_trigger) {
						eval { &subs::db_query($trigger); 1 }
						or &subs::say_it('notes_fts trigger failed: ' . ($@ || 'unknown error'));
					}
					my $built = eval { &subs::setting_grabber({ app => '__president', setting => 'notes_fts_ready' }) };
					unless ($built) {
						my $ok = eval { &subs::db_query(q{insert into notes_fts(notes_fts) values('rebuild')}); 1 };
						if ($ok) {
							&subs::setting_setter({ app => '__president', setting => 'notes_fts_ready', value => '1' });
						}
						else {
							&subs::say_it('notes_fts backfill failed: ' . ($@ || 'unknown error'));
						}
					}
				}
			}
		}
		# The jawncode index's optional FTS5 mirror (docs/jawncode-index.md). Like the
		# find index, an engine without FTS5 must not fail the schema pass: no table
		# means search keeps the in-memory term map, and the rest of the pass (and
		# the version record) is untouched. The index code keeps the mirror in step
		# after this first fill.
		if ($local && !$failed) {
			my $jfts = eval {
				&subs::db_query("select 1 from sqlite_master where type = 'table' and name = 'jawncode_index_fts'")->hashes->[0];
			};
			unless ($jfts) {
				my $made = eval {
					&subs::db_query(q{CREATE VIRTUAL TABLE IF NOT EXISTS jawncode_index_fts USING fts5(name, words, "desc", app, grp, surfaces, tokenize = 'unicode61')});
					1;
				};
				if ($made) {
					eval {
						&subs::db_query(q{insert into jawncode_index_fts(rowid, name, words, "desc", app, grp, surfaces) select rowid, name, words, "desc", app, grp, surfaces from jawncode_index});
						1;
					} or &subs::say_it('jawncode_index_fts backfill failed: ' . ($@ || 'unknown error'));
				}
				else {
					&subs::say_it('jawncode_index_fts unavailable, search stays on the term map: ' . ($@ || 'unknown error'));
				}
			}
		}
		# data backfills ride the schema migration: any machine that receives the
		# new code runs the ones it has not recorded, at its next login / merge.
		&subs::run_backfills();
		# The Guide's write-only feedback ring moves into guide_turn once. It has
		# its own guard, so a machine with no ring just records that it is done.
		# A failed command pass is retried before the ring is touched.
		&subs::guide_turn_migrate() unless $failed;
		# Only a clean pass records the version: a command that failed (a locked
		# database, say) has to be retried on the next call, never skipped because
		# the version moved on. A peer's command list is not ours to record from.
		if ($local && !$failed) {
			&subs::setting_setter({ app => '__president', setting => 'schema_version', value => $current });
		}
	}

	if (1 == 0) {
		my $settings = &subs::db_select('settings', undef, { setting => 'home_plate' })->hashes;
		foreach my $set ( grep { $_->{'app'} ne 'me' } @{$settings} ) {
			my $con = eval { return decode_json $set->{'value'} } || {};
			if ($con->{'latitude'}) {
				my $location = &subs::db_select('continent', undef, { app => $set->{'app'}, uuid => $con->{'uuid'} })->hashes->[0];
				if ($location->{'uuid'}) {
					&subs::db_update('continent', { type => 'home_plate' }, { uuid => $location->{'uuid'} });
				}
			}
		}
	}
	if ( 1 == 0 ) {
		my $settings = &subs::db_select('settings', undef, { setting => 'public' })->hashes;
		foreach my $set ( @{$settings} ) {
			&subs::db_update('settings', { value => 'on', server_time => &subs::rightNow() }, { app => $set->{'app'}, setting => $set->{'setting'}, uuid => $set->{'uuid'} });
		}
	}
	if (1 == 1) {
		my $q = &subs::db_query('select type from pragma_table_info(?) where name=?', 'cache', 'data')->hashes->[0]->{'type'};
		if (defined $q && $q eq 'LONGTEXT') {
			&subs::db_query('ALTER TABLE cache ADD COLUMN s_data BLOB');
			my $caches = &subs::db_select('cache', undef, { s_data => undef })->hashes;
			foreach my $cache ( @{$caches} ) {
				my $d = eval { decode_json $cache->{'data'} };
        if ($@ || !$d) {
            next; # Skip to the next row safely
        }
				my $sd = eval { encode_sereal $d };
				&subs::db_update('cache', { s_data => $sd }, { uuid => $cache->{'uuid'}, app => $cache->{'app'} });
			}
			&subs::db_query('ALTER TABLE cache DROP COLUMN data');
			&subs::db_query('ALTER TABLE cache RENAME COLUMN s_data TO data');
		}
	}
}

1;

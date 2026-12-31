package subs;

# DataCatalog: read-only metadata about the house database.
#
# This is the semantic layer a future "ask any data question" capability checks
# before it writes SQL: which tables and views exist, what their columns and
# indexes are, where a house word like "person" or "money" lives, and how
# sensitive a column is. It never selects rows, never counts them, and never
# interpolates a caller's table name into SQL. Every name is first looked up in
# the set read from sqlite_master; only that verified spelling reaches a PRAGMA.
# A view is catalogued beside the tables because the typed read engine may read
# one: `steps_daily` (database/schema.sql) is the whole person's daily sum of the
# steps logged inside appointments.measures, house walking included, which no
# column sum can express. `steps_in_session` tags each reading with the walk or
# drive session (an action window) that encloses it, and `steps_per_session` is
# the per-session rollup a "steps during my walk" question reads.
#
# PRAGMA metadata is cheap - no table scan - and is cached per table for the life
# of the process. The live schema is the source of truth: `database/schema.sql`
# only seeds a fresh box, while migrations add tables later, so the catalog asks
# the open database, not the file. The privacy/time/unit hints below are curated
# from `database/schema.sql` and `docs/AGENTS-facts.md`; the comments say what
# the domain actually stores.
#
# The public shape:
#   data_catalog_tables()          -> [ sorted table and view names ]
#   data_catalog_table($table)     -> { name, columns, indexes, foreign_keys }
#   data_catalog_search($text)     -> [ { table, column, match, score } ]
#   data_catalog_column($t, $c)    -> column spec + privacy/time/unit hints

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

# Process-wide caches. The table list comes from one sqlite_master read; a
# table's columns from one pragma_table_info call; the full spec adds its
# index_list/index_info and foreign_key_list calls. Search touches only the
# column cache, so browsing every table costs one PRAGMA each, once.
our $DATA_CATALOG_TABLES;
our %DATA_CATALOG_TABLE_SET;
our %DATA_CATALOG_COLUMNS;
our %DATA_CATALOG_TABLE;

# House vocabulary -> the tables that carry it, most canonical first. Kept
# small and deliberate: the words a person actually uses, not every synonym of
# every column. A search still matches real names first; this map is the second
# pass that finds `people` for "person" and `continent` for "location". The
# first entry is the best answer for the word, so it ranks above the rest.
my %DATA_CATALOG_SYNONYM = (
	person       => [qw(people paired_devices device_requests)],
	people       => [qw(people paired_devices device_requests)],
	place        => [qw(continent warehouse mailbox)],
	appointment  => [qw(appointments staged_appointments tickets)],
	calendar     => [qw(appointments staged_appointments clothesline_opens clothesline_hangs usage_sessions)],
	money        => [qw(appointments store_shift store_order ai_balance_reading warehouse model option subcategory crypto_address)],
	account      => [qw(appointments mailbox warehouse tickets)],
	ledger       => [qw(appointments store_shift store_order)],
	measure      => [qw(appointments warehouse model option subcategory)],
	weight       => [qw(appointments warehouse)],
	walk         => [qw(appointments continent)],
	steps        => [qw(steps_daily steps_per_session steps_in_session appointments usage_sessions)],
	sleep        => [qw(appointments)],
	note         => [qw(notes mailbox)],
	task         => [qw(appointments notes)],
	media        => [qw(magazine cache)],
	photo        => [qw(magazine cache)],
	music        => [qw(websockets cache)],
	device       => [qw(devices paired_devices remote_machines routers device_requests)],
	setting      => [qw(settings option option_category subcategory)],
	location     => [qw(continent)],
	fix          => [qw(staged_fixes appointments)],
);

# Privacy is the one hint that must never under-report. The default for a table
# the map does not name is `house`: ordinary household data, readable inside the
# house and not meant for a public surface. `private` covers secrets, identity,
# location fixes, mail and money; `public` is published catalogue content.
my %DATA_CATALOG_PRIVATE_TABLE = map { $_ => 1 } qw(
	ai_balance_reading cache continent credentials crypto_address
	device_requests devices face_profile guide_turn guide_timing house_key_share_releases voice_profile
	house_key_share_requests house_key_shares mailbox neighbour_link
	paired_devices people remote_machines routers security store_order
	store_shift tickets websocket_messages websockets
);
my %DATA_CATALOG_PUBLIC_TABLE = map { $_ => 1 } qw(
	magazine model option option_category subcategory
);

# Column names whose meaning is sensitive wherever they appear. `data` holds a
# whole record (appointments, cache, warehouse), so it is private by default;
# `notes`/`text` stay house-level because the house writes its own notes.
my %DATA_CATALOG_SECRET_COLUMN = map { $_ => 1 } qw(
	password secret pin pin_hash pin_salt till_token_hash payload wrapped
	pubkey bio_pubkey share_pubkey cookie ws_auth crest_cosig credential
	address path body message question answer
	latitude longitude accuracy operator operator_door
	ip mac remote_address local_address tailnet_ip
	url href
	data embedding
);

# Money as the domain stores it: decimal currency units, not cents. The
# accounting rollups add `total`/`amount` straight into a float and format it
# with `currency_money` (Ai3.pm:2103), so a hint of `dollars` is the honest one.
# `tax`/`taxes` and `discount`/`markup` are rates or ambiguous, so they are
# private but carry no unit.
my %DATA_CATALOG_MONEY_COLUMN = map { $_ => 1 } qw(
	amount total balance price cost float expected counted over_short
	cash_sales refunds account
);

$DATA_CATALOG_SECRET_COLUMN{$_} = 1 for keys %DATA_CATALOG_MONEY_COLUMN;
$DATA_CATALOG_SECRET_COLUMN{$_} = 1 for qw(tax taxes discount markup);

# Point-in-time columns are epoch milliseconds. `subs::rightNow` is
# `time() * 1000` (Render.pm:814), and appointment code compares a timestamp to
# `$now + 3600 * 1000` and divides by 86400000 for a day bucket
# (Appointment.pm:1557, 1637). `warranty` is the row's expiry stamp, cast to an
# integer by its index.
my %DATA_CATALOG_EPOCH_MS_COLUMN = map { $_ => 1 } qw(
	timestamp server_time stop_timestamp staged_time last_seen created
	created_at updated updated_at started started_at ended_at opened_at
	closed_at archived_at issued_at initiated warranty verdict_at outcome_at fix_at
	pin_set_at till_token_at reviewed_at merged_at
	at bucket_start bucket_end connected
);

# Durations are milliseconds too: the rollup drops anything at or above a week
# in ms (`abs($duration) < 604800000`, Appointment2.pm:76) and `idle_ms` and
# `latency_ms` say it in the name. `appointments_daily.total_ms` is the summed
# duration of a day's appointments, so a `sum(total_ms)` plan carries ms too.
my %DATA_CATALOG_DURATION_MS_COLUMN = map { $_ => 1 } qw(
	duration duration_ms idle_ms latency_ms total_ms
);

# Real-valued measurement columns stored as VARCHAR text: geo coordinates the
# continent cast index orders as REAL. Money names are handled above; these
# are the remaining plain-real names the typed migration retypes.
my %DATA_CATALOG_REAL_COLUMN = map { $_ => 1 } qw(
	latitude longitude
);

# JSON document columns (jawnql decision 22). The live house schema still
# declares them LONGTEXT (SQLite keeps JSON text there), while the schema seed
# and the jawnql typed import declare them DOCUMENT. This curated map classifies
# a live LONGTEXT column as the native document type, so the importer marks it
# and the query IR knows JSON1/path reads apply. `data` is the whole record in
# appointments/cache/warehouse; the others are the appointment's JSON fields.
my %DATA_CATALOG_DOCUMENT_COLUMN = map { $_ => 1 } qw(
	data measures options duties formulas taxes
);

# --- tables ------------------------------------------------------------------

# The sorted tables and views in the live schema. `sqlite_%` is SQLite's own
# bookkeeping, not house data, so it is left out of the catalogue. A view is
# included so a typed read can name it; it is read-only by construction.
sub data_catalog_tables() {
	return $DATA_CATALOG_TABLES if $DATA_CATALOG_TABLES;
	my $rows = &subs::db_query(
		q{select name from sqlite_master where type in ('table', 'view') and name not like 'sqlite\_%' escape '\' order by name}
	);
	my @names = sort grep { defined $_ && length $_ }
		map { $_->{'name'} } @{ ($rows ? $rows->hashes : []) || [] };
	$DATA_CATALOG_TABLE_SET{$_} = 1 for @names;
	$DATA_CATALOG_TABLES = \@names if @names;
	return \@names;
}

# The verified spelling of a table, or undef. A caller's raw string never reaches
# a PRAGMA; only a name sqlite_master already returned does.
sub _data_catalog_table_known($table) {
	return undef unless defined $table && length $table;
	&data_catalog_tables();
	return exists $DATA_CATALOG_TABLE_SET{$table} ? $table : undef;
}

# The column specs for one verified table, cached. `pragma_table_info` is the
# table-valued form so the name can be bound instead of pasted into the SQL.
sub _data_catalog_columns($table) {
	return $DATA_CATALOG_COLUMNS{$table} if $DATA_CATALOG_COLUMNS{$table};
	my $rows = &subs::db_query(
		q{select cid, name, type, "notnull" as is_notnull, dflt_value, pk}
		. q{ from pragma_table_info(?) order by cid}, $table
	);
	my @columns = map {
		{
			name    => $_->{'name'},
			type    => $_->{'type'},
			notnull => 0 + ($_->{'is_notnull'} || 0),
			pk      => 0 + ($_->{'pk'} || 0),
		}
	} @{ ($rows ? $rows->hashes : []) || [] };
	return $DATA_CATALOG_COLUMNS{$table} = \@columns;
}

# The full spec for one table. Undef for a name the schema does not have, which
# is the refusal a caller should treat as "ask a better question", not as an
# empty table.
sub data_catalog_table($table) {
	$table = &_data_catalog_table_known($table)
		or return undef;
	return $DATA_CATALOG_TABLE{$table} if $DATA_CATALOG_TABLE{$table};

	my $indexes = &subs::db_query(
		q{select name, "unique" as is_unique, origin, partial}
		. q{ from pragma_index_list(?) order by seq}, $table
	);
	my @indexes;
	for my $index ( @{ ($indexes ? $indexes->hashes : []) || [] } ) {
		my $name = $index->{'name'};
		next unless defined $name && length $name;
		my $cols = &subs::db_query(
			q{select name from pragma_index_info(?) order by seqno}, $name
		);
		my @columns = map { $_->{'name'} }
			@{ ($cols ? $cols->hashes : []) || [] };
		push @indexes, {
			name    => $name,
			unique  => 0 + ($index->{'is_unique'} || 0),
			columns => \@columns,
		};
	}

	my $fks = &subs::db_query(
		q{select id, seq, "table" as ref_table, "from" as from_col, "to" as to_col,}
		. q{ on_update, on_delete, match}
		. q{ from pragma_foreign_key_list(?) order by id, seq}, $table
	);
	my @foreign_keys = map {
		{
			id        => 0 + ($_->{'id'} || 0),
			seq       => 0 + ($_->{'seq'} || 0),
			table     => $_->{'ref_table'},
			from      => $_->{'from_col'},
			to        => $_->{'to_col'},
			on_update => $_->{'on_update'},
			on_delete => $_->{'on_delete'},
			match     => $_->{'match'},
		}
	} @{ ($fks ? $fks->hashes : []) || [] };

	return $DATA_CATALOG_TABLE{$table} = {
		name         => $table,
		columns      => &_data_catalog_columns($table),
		indexes      => \@indexes,
		foreign_keys => \@foreign_keys,
	};
}

# --- search ------------------------------------------------------------------

# How well a real table/column name matches one query word. Exact beats a whole
# underscore-separated token, which beats a prefix, which beats a substring.
# Columns are scaled down so a table of that name outranks a column merely
# containing it.
sub _data_catalog_name_score($name, $word, $is_column) {
	$name = lc($name // '');
	$word = lc($word // '');
	return 0 unless length $name && length $word;
	my $score = 0;
	if ($name eq $word) {
		$score = 100;
	}
	elsif (grep { $_ eq $word } split /_/, $name) {
		$score = 90;
	}
	elsif (index($name, $word) == 0) {
		$score = 80;
	}
	elsif (index($name, $word) >= 0) {
		$score = 60;
	}
	return 0 unless $score;
	# integer scaling keeps ranking stable and the scores printable
	$score = int($score * ($is_column ? 0.75 : 1)) if $is_column;
	return $score;
}

# One row per table (column undef) or table.column, keeping the strongest reason
# it matched. A name match beats a synonym at the same rank; the caller gets a
# short `match` label so a later tool can explain itself.
sub _data_catalog_hit($hits, $table, $column, $score, $match) {
	return unless defined $score && $score > 0;
	my $key = (defined $column && length $column) ? "$table\0$column" : $table;
	my $old = $hits->{$key};
	return if $old && $old->{'score'} >= $score;
	$hits->{$key} = {
		table  => $table,
		column => $column,
		match  => $match,
		score  => $score,
	};
	return;
}

# Tables and columns whose real names or house synonyms match $text, best first.
# This is metadata only: it reads PRAGMAs (cached) and never a row.
sub data_catalog_search($text) {
	$text = lc(defined $text ? $text : '');
	$text =~ s/[^a-z0-9_]+/ /g;
	my @words = grep { length } split ' ', $text;
	return [] unless @words;

	my %hits;
	for my $table ( @{ &data_catalog_tables() } ) {
		my $tname = lc $table;
		for my $word (@words) {
			my $name_score = &_data_catalog_name_score($tname, $word, 0);
			&_data_catalog_hit(\%hits, $table, undef, $name_score, 'table');
			my $synonyms = $DATA_CATALOG_SYNONYM{$word} || [];
			for my $rank ( 0 .. $#$synonyms ) {
				next unless lc($synonyms->[$rank]) eq $tname;
				# The explicit house synonym outranks a table whose name merely
				# carries the word as a token (appointment_log, device_requests):
				# the synonym map names the table the house means.
				&_data_catalog_hit(\%hits, $table, undef, 92 - 2 * $rank, 'synonym');
			}
		}
		for my $column ( @{ &_data_catalog_columns($table) } ) {
			my $cname = lc($column->{'name'} // '');
			next unless length $cname;
			for my $word (@words) {
				my $name_score = &_data_catalog_name_score($cname, $word, 1);
				&_data_catalog_hit(\%hits, $table, $column->{'name'}, $name_score, 'column');
				my $synonyms = $DATA_CATALOG_SYNONYM{$word} || [];
				for my $rank ( 0 .. $#$synonyms ) {
					next unless lc($synonyms->[$rank]) eq $cname;
					&_data_catalog_hit(\%hits, $table, $column->{'name'}, 55 - 2 * $rank, 'synonym');
				}
			}
		}
	}

	return [ sort {
		$b->{'score'} <=> $a->{'score'}
			|| $a->{'table'} cmp $b->{'table'}
			|| (defined $a->{'column'} ? $a->{'column'} : '')
				cmp (defined $b->{'column'} ? $b->{'column'} : '')
	} values %hits ];
}

# --- one column --------------------------------------------------------------

# A column's spec plus the hints a question builder needs: its privacy level,
# and whether it is an epoch-millisecond instant, a millisecond duration, or
# money in decimal currency units. Returns undef for an unknown table or column.
sub data_catalog_column($table, $column) {
	my $name = &_data_catalog_table_known($table)
		or return undef;
	return undef unless defined $column && length $column;

	my ($spec) = grep { defined $_->{'name'} && $_->{'name'} eq $column }
		@{ &_data_catalog_columns($name) };
	return undef unless $spec;

	my $privacy = 'house';
	$privacy = 'public'  if $DATA_CATALOG_PUBLIC_TABLE{$name};
	$privacy = 'private' if $DATA_CATALOG_PRIVATE_TABLE{$name};
	$privacy = 'private' if $DATA_CATALOG_SECRET_COLUMN{$column};

	my $time;
	my $unit;
	if ($DATA_CATALOG_EPOCH_MS_COLUMN{$column}) {
		$time = 'epoch_ms';
	}
	elsif ($DATA_CATALOG_DURATION_MS_COLUMN{$column}) {
		$time = 'duration';
		$unit = 'ms';
	}
	$unit = 'dollars' if $DATA_CATALOG_MONEY_COLUMN{$column};

	my $native_type = &data_catalog_normalized_type($spec->{'type'}, $column);
	return {
		%$spec,
		table   => $name,
		privacy => $privacy,
		time    => $time,
		unit    => $unit,
		native_type => $native_type,
		document    => $native_type eq 'document' ? 1 : undef,
	};
}

# The normalized native type for one column, for the typed import and query IR
# (jawnql decision 15): the live schema stores timestamps/numbers as VARCHAR, but
# the curated name maps say what the values really are. Semantic hints (epoch
# instant, elapsed ms, decimal money) win; a declared DOCUMENT type or a JSON
# document column name (decision 22) wins over affinity; declared-type affinity
# is the fallback. Pure metadata: reads no rows and changes no stored value.
# Public entry the SQLite importer calls per source column; no DB handle needed.
# Returns a semantic category or SQLite affinity: epoch_ms/duration_ms/money/document,
# or integer/real/numeric/text/blob. Storage mapping: epoch_ms/duration_ms/integer ->
# INTEGER, money/real/numeric -> REAL (numeric text), text -> TEXT, document ->
# DOCUMENT (canonical JDoc; JSON text at the SQLite edge), blob -> BLOB.
sub data_catalog_normalized_type($declared_type, $column_name) {
	my $name = lc( defined $column_name ? $column_name : '' );
	return 'document'    if &_data_catalog_is_document_type($declared_type);
	return 'epoch_ms'    if $name && $DATA_CATALOG_EPOCH_MS_COLUMN{$name};
	return 'duration_ms' if $name && $DATA_CATALOG_DURATION_MS_COLUMN{$name};
	return 'money'       if $name && $DATA_CATALOG_MONEY_COLUMN{$name};
	return 'real'        if $name && $DATA_CATALOG_REAL_COLUMN{$name};
	return 'document'    if $name && $DATA_CATALOG_DOCUMENT_COLUMN{$name};
	return &_data_catalog_type_affinity($declared_type);
}

# Whether a declared type is the jawnql DOCUMENT type (decision 22; SQLite would
# call its affinity NUMERIC, so this is checked before affinity).
sub _data_catalog_is_document_type($declared_type) {
	my $t = defined $declared_type ? uc($declared_type) : '';
	$t =~ s/\([^)]*\)//g;
	$t =~ s/\s+//g;
	return $t eq 'DOCUMENT' ? 1 : 0;
}

# SQLite type affinity from a declared type name, in SQLite's rule order:
# INT -> integer; CHAR/CLOB/TEXT -> text; empty or BLOB -> blob; REAL/FLOA/DOUB
# -> real; anything else (DECIMAL, NUMERIC, BOOLEAN, DATE, DATETIME, ...) numeric.
sub _data_catalog_type_affinity($declared_type) {
	my $t = defined $declared_type ? uc($declared_type) : '';
	$t =~ s/\([^)]*\)//g;
	$t =~ s/\s+//g;
	return 'integer' if $t =~ /INT/;
	return 'text'    if $t =~ /CHAR|CLOB|TEXT/;
	return 'blob'    if $t eq '' || $t =~ /BLOB/;
	return 'real'    if $t =~ /REAL|FLOA|DOUB/;
	return 'numeric';
}

# Apply a column's normalized native type to one SQLite cell for the migration
# importer (--normalizer subs::data_catalog_import_normalizer). The storage
# mapping (docs/jawnql.md decision 15): epoch_ms/duration_ms/integer -> INTEGER,
# money/real/numeric -> REAL, text -> TEXT, blob -> BLOB. NULL stays null; an
# empty string stays empty text (never coerced to zero); numeric text under an
# integer/real native type becomes canonical decimal text; a value that does
# not fit the target type falls back to its SQLite storage class. $table is
# accepted for the importer hook signature and does not affect the type.
sub data_catalog_import_normalizer($table, $column, $declared, $storage, $value) {
	my $s = defined $storage && length $storage ? lc($storage) : 'null';
	return { t => 'null' } if $s eq 'null' || !defined $value;

	my $native = &data_catalog_normalized_type($declared, $column);
	return { t => 'blob', v => unpack('H*', $value) } if $s eq 'blob';
	return &_data_catalog_import_storage_cell($s, $value) if $native eq 'blob';
	# A DOCUMENT cell keeps its storage class at the SQLite edge: JSON text stays
	# text and a native JDoc blob stays blob. The jawnql row importer canonicalizes
	# the text to JDoc for a document column; dropping or reshaping it here would
	# break row parity with the source.
	return &_data_catalog_import_storage_cell($s, $value) if $native eq 'document';
	if ($native eq 'text') {
		return { t => 'text', v => &_data_catalog_import_text_cell($s, $value) };
	}
	if ($native eq 'epoch_ms' || $native eq 'duration_ms' || $native eq 'integer') {
		my $text = &_data_catalog_import_integer_text($s, $value);
		return { t => 'integer', v => $text } if defined $text;
	}
	elsif ($native eq 'money' || $native eq 'real' || $native eq 'numeric') {
		my $text = &_data_catalog_import_real_text($s, $value);
		return { t => 'real', v => $text } if defined $text;
	}
	return &_data_catalog_import_storage_cell($s, $value);
}

# Keep the SQLite storage class when no native conversion applies.
sub _data_catalog_import_storage_cell($storage, $value) {
	return { t => 'null' } if $storage eq 'null' || !defined $value;
	if ($storage eq 'integer') {
		my $text = &_data_catalog_import_integer_text('integer', $value);
		return { t => 'integer', v => defined $text ? $text : "$value" };
	}
	if ($storage eq 'real') {
		my $text = &_data_catalog_import_real_text('real', $value);
		return { t => 'real', v => defined $text ? $text : "$value" };
	}
	if ($storage eq 'blob') {
		return { t => 'blob', v => unpack('H*', $value) };
	}
	return { t => 'text', v => "$value" };
}

# A numeric SQLite cell stringified for a TEXT native type.
sub _data_catalog_import_text_cell($storage, $value) {
	return "$value" unless $storage eq 'integer' || $storage eq 'real';
	my $text = $storage eq 'integer'
		? &_data_catalog_import_integer_text($storage, $value)
		: &_data_catalog_import_real_text($storage, $value);
	return defined $text ? $text : "$value";
}

# Canonical i64 decimal text from an integer cell or numeric text, or undef when
# the value is not an in-range integer (never truncates a real).
sub _data_catalog_import_integer_text($storage, $value) {
	return undef unless defined $value;
	my $text;
	if ($storage eq 'integer') {
		$text = "$value";
	}
	elsif ($storage eq 'text') {
		$text = "$value";
		$text =~ s/\A\s+//;
		$text =~ s/\s+\z//;
	}
	else {
		return undef;
	}
	my ($sign, $digits) = $text =~ /\A([+-]?)(\d+)\z/ or return undef;
	$digits =~ s/\A0+(?=\d)//;
	return '0' if $digits eq '0';
	if ($sign eq '-') {
		return undef if length($digits) > 19
			|| (length($digits) == 19 && $digits gt '9223372036854775808');
		return '-' . $digits;
	}
	return undef if length($digits) > 19
		|| (length($digits) == 19 && $digits gt '9223372036854775807');
	return $digits;
}

# Canonical f64 decimal text from a numeric cell or numeric text (the same
# %.17g spelling as the importer's default real cell), or undef when not numeric.
sub _data_catalog_import_real_text($storage, $value) {
	return undef unless defined $value;
	my $raw = "$value";
	if ($storage eq 'text') {
		$raw =~ s/\A\s+//;
		$raw =~ s/\s+\z//;
		return undef unless $raw =~ /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/;
	}
	elsif ($storage ne 'integer' && $storage ne 'real') {
		return undef;
	}
	my $text = sprintf('%.17g', $raw + 0);
	return undef if $text =~ /\A[+-]?(?:inf|nan)\z/i;
	$text = '0' if $text eq '-0';
	return $text;
}

1;

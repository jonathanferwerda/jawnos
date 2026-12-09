# tests-for: lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/Loader.pm database/schema.sql perl/gb/01_state_and_defaults.pl scripts/jawncode_index_status.pl docs/jawncode-index.md docs/jawncode-retrieval.md
# covers:    the optional FTS5 mirror of the machine-local jawncode index. The
#            schema and the boot migration declare it; the mirror and its shadow
#            tables are forbidden to sync; a refresh fills it; an incremental put
#            updates it and a disable removes the row; a full clear and rebuild
#            restore it; the FTS and term-map paths return the same set and the
#            same best row for a sample corpus; status reports presence and
#            sync (including same-count content drift); a cold read heals a
#            drifted mirror; a partially stale mirror narrows candidates without
#            subtracting a row the term map finds; diacritics fold the same on
#            both paths; and the term-map path still answers when the table is
#            dropped. Fixtures only - a throwaway database, no real data.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use DBI;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);

require JawnOS::Domain::Loader;

my $root = root();

# ---- the schema, the migration and the forbidden list agree ---------------
my $schema = read_file("$root/database/schema.sql");
like(
	$schema,
	qr/CREATE VIRTUAL TABLE IF NOT EXISTS jawncode_index_fts USING fts5\(\s*name, words, "desc", app, grp, surfaces,/s,
	'schema.sql declares the FTS5 mirror over name/words/desc/app/grp/surfaces'
);

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like(
	$migrations,
	qr/CREATE VIRTUAL TABLE IF NOT EXISTS jawncode_index_fts USING fts5\(name, words, "desc", app, grp, surfaces, tokenize = 'unicode61'\)/,
	'the boot migration creates the same table'
);
like(
	$migrations,
	qr/insert into jawncode_index_fts\(rowid, name, words, "desc", app, grp, surfaces\) select rowid, name, words, "desc", app, grp, surfaces from jawncode_index/,
	'and fills a fresh mirror from an index that already has rows'
);

my $gb = read_file("$root/perl/gb/01_state_and_defaults.pl");
for my $table (qw(
	jawncode_index_fts
	jawncode_index_fts_data
	jawncode_index_fts_idx
	jawncode_index_fts_content
	jawncode_index_fts_docsize
	jawncode_index_fts_config
)) {
	like($gb, qr/'\Q$table\E'/, "$table is forbidden to sync and backup");
}

# ---- a throwaway database shaped like the real one ------------------------
my @CORPUS = (
	{ name => 'alpha_volume',      words => 'lower the volume', desc => 'make it quiet',
	  app => 'sound', group => 'media', surfaces => [ 'guide', 'voice' ] },
	{ name => 'beta_mail',         words => 'count mail',       desc => 'inbox totals',
	  app => 'email', group => 'comms', surfaces => [ 'guide' ] },
	{ name => 'gamma_mail_voice',  words => 'read mail aloud',  desc => 'speak the inbox',
	  app => 'email', group => 'comms', surfaces => [ 'guide', 'voice' ] },
	{ name => 'delta_lights',      words => 'dim the lights',   desc => 'living room lighting',
	  app => 'home',  group => 'house', surfaces => [ 'guide' ] },
	{ name => 'epsilon_timer',     words => 'set a timer',      desc => 'countdown alarm',
	  app => 'clock', group => 'time',  surfaces => [ 'guide' ] },
	{ name => 'zeta_cafe',         words => 'brew café',       desc => 'café drinks',
	  app => 'kitchen', group => 'food', surfaces => [ 'guide' ] },
	{ name => 'eta_cafe',          words => 'brew cafe',       desc => 'coffee shop',
	  app => 'kitchen', group => 'food', surfaces => [ 'guide' ] },
);

sub compiled_for {
	my ($r) = @_;
	return {
		kind       => 'capability',
		capability => {
			name     => $r->{'name'},
			desc     => $r->{'desc'},
			words    => [ $r->{'words'} ],
			surfaces => $r->{'surfaces'},
			group    => $r->{'group'},
			slots    => {},
			body     => [ { prim => 'app', app => $r->{'app'}, do => 'count' } ],
		},
	};
}

sub spec_json_for {
	my ($r) = @_;
	return encode_json({ source => '(fixture)', compiled => compiled_for($r) });
}

my $dir = tempdir(CLEANUP => 1);
mkdir "$dir/database" or die "mkdir fixture database: $!";
my $db_file = "$dir/database/jawnos.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0, sqlite_unicode => 1 });

$dbh->do(q{
	create table agent_tools (
		uuid text, name text, kind text, status text, words text, "desc" text,
		spec text, spec_hash text, updated_at text, note text, created_at text,
		server_time text, ost text
	)
});
$dbh->do(q{
	create table jawncode_index (
		name text primary key, uuid text, kind text, surfaces text, app text,
		grp text, words text, "desc" text, slots text, source_hash text,
		spec_hash text, updated text, indexed_at text, server_time text, ost text
	)
});
$dbh->do(q{
	create table jawncode_index_meta (
		uuid text unique, schema_version integer, watermark text, built_at text,
		count integer, build_ms integer, server_time text, ost text
	)
});
$dbh->do(q{
	create virtual table jawncode_index_fts using fts5(
		name, words, "desc", app, grp, surfaces, tokenize = 'unicode61'
	)
});

my $now = 1_800_000_000_000;
my $seq = 0;
for my $r (@CORPUS) {
	$r->{'uuid'} = 'def-' . (++$seq);
	$r->{'updated_at'} = '' . ($now + $seq);
	$dbh->do(
		'insert into agent_tools (uuid, name, kind, status, words, "desc", spec, spec_hash, updated_at, note) '
		. 'values (?,?,?,?,?,?,?,?,?,?)',
		undef,
		$r->{'uuid'}, $r->{'name'}, 'definition', 'merged', $r->{'words'}, $r->{'desc'},
		spec_json_for($r), 'hash-' . $seq, $r->{'updated_at'}, '',
	);
}
$dbh->disconnect;
ok(-s $db_file > 5000, 'the fixture database is a real file the app will open');

# Point the app's reader at the fixture, and keep the manifest out of it.
$gb::database_holder = {};
$subs::install_dir = $dir;
my $clock = $now + 100;
local *subs::setting_grabber = sub { return undef };
local *subs::rightNow = sub { return ++$clock };
local *subs::jawn_version = sub { return '9.9.9' };

sub fts_count {
	my $q = subs::db_query('select count(*) as n from jawncode_index_fts');
	my $h = $q ? $q->hash : undef;
	return (ref $h eq 'HASH' && defined $h->{'n'}) ? $h->{'n'} + 0 : 0;
}

sub fts_row {
	my ($name) = @_;
	my $q = subs::db_query('select name, words from jawncode_index_fts where name = ?', $name);
	my $h = $q ? $q->hash : undef;
	return ref $h eq 'HASH' ? $h : undef;
}

sub names_of {
	my ($hits) = @_;
	return [ map { $_->{'name'} } grep { ref $_ eq 'HASH' } @{ $hits || [] } ];
}

sub reset_snapshot {
	subs::agent_tool_active_cache_clear();
	return 1;
}

my $ACTIVE = scalar @CORPUS;

# ---- a full refresh fills the mirror -------------------------------------
reset_snapshot();
my $first = subs::jawncode_index_refresh(full => 1);
is($first->{'changed'}, $ACTIVE, 'a full refresh indexes every active row');
is($first->{'count'}, $ACTIVE, 'the index holds every row');
is(fts_count(), $ACTIVE, 'and the FTS mirror is filled');
is(subs::jawncode_index_fts_available(), 1, 'the mirror is detected');

my $answer = subs::_jawncode_index_fts_candidates([ 'mail' ]);
ok(ref $answer eq 'ARRAY' && @{$answer} >= 2, 'the mirror answers a MATCH with its matches');

# ---- the FTS and term-map paths agree ------------------------------------
my @queries = (
	[ 'mail' ],
	[ 'count', 'mail' ],
	[ 'lower', 'the', 'volume' ],
	[ 'guide' ],
	[ 'voice', 'mail' ],
	[ 'timer' ],
	[ 'nothing_matches_this' ],
	[],
);
for my $q (@queries) {
	reset_snapshot();
	local $subs::JAWNCODE_INDEX_FTS = 0;
	my $map = subs::jawncode_index_search($q, { limit => 50 });
	reset_snapshot();
	local $subs::JAWNCODE_INDEX_FTS = 1;
	my $fts = subs::jawncode_index_search($q, { limit => 50 });
	my $label = @{$q} ? join(' ', @{$q}) : '(empty)';
	is_deeply(names_of($fts), names_of($map), "same set for $label");
	is_deeply($fts->[0] // {}, $map->[0] // {}, "same best row for $label");
}

# ---- status reports presence and sync ------------------------------------
reset_snapshot();
my $status = subs::jawncode_index_status();
is($status->{'fts_present'}, 1, 'status sees the mirror');
is($status->{'fts_rows'}, $ACTIVE, 'and its row count');
is($status->{'fts_in_sync'}, 1, 'and that it matches the index');

subs::db_query('delete from jawncode_index_fts where name = ?', 'epsilon_timer');
my $desynced = subs::jawncode_index_status();
is($desynced->{'fts_in_sync'}, 0, 'a missing mirror row is reported out of sync');

# a full rebuild clears and refills the mirror
reset_snapshot();
subs::jawncode_index_refresh(full => 1);
is(fts_count(), $ACTIVE, 'a full refresh restores the mirror');
is(subs::jawncode_index_status()->{'fts_in_sync'}, 1, 'and it is in sync again');

# ---- an incremental put updates the mirror ------------------------------
{
	my ($alpha) = grep { $_->{'name'} eq 'alpha_volume' } @CORPUS;
	my $new_words = 'lower the volume now';
	subs::db_update('agent_tools',
		{ words => $new_words, updated_at => '' . ($now + 900) },
		{ uuid => $alpha->{'uuid'} });
	$alpha->{'updated_at'} = '' . ($now + 900);
	$alpha->{'words'} = $new_words;
	reset_snapshot();
	my $inc = subs::jawncode_index_refresh();
	is($inc->{'changed'}, 1, 'only the changed row is re-indexed');
	my $mirror = fts_row('alpha_volume');
	is($mirror->{'words'}, $new_words, 'the mirror carries the new words');
	my $hits = subs::jawncode_index_search([ 'now' ]);
	is_deeply(names_of($hits), [ 'alpha_volume' ], 'and a new word finds the row through the mirror');
}

# ---- a disable removes the mirror row ------------------------------------
{
	my ($delta) = grep { $_->{'name'} eq 'delta_lights' } @CORPUS;
	subs::db_update('agent_tools',
		{ note => 'disabled 1800000009999', updated_at => '' . ($now + 950) },
		{ uuid => $delta->{'uuid'} });
	reset_snapshot();
	my $inc = subs::jawncode_index_refresh();
	is($inc->{'removed'}, 1, 'the refresh removes the disabled name');
	ok(!fts_row('delta_lights'), 'the mirror no longer holds it');
	is(fts_count(), $ACTIVE - 1, 'and the mirror count matches the index');
	$ACTIVE = $ACTIVE - 1;
}

# ---- a clear empties the mirror and a rebuild restores it ----------------
reset_snapshot();
subs::_jawncode_index_clear();
is(fts_count(), 0, 'clearing the index clears the mirror');
reset_snapshot();
my $rebuilt = subs::jawncode_index_refresh(full => 1);
is($rebuilt->{'count'}, $ACTIVE, 'the rebuilt index has the active rows');
is(fts_count(), $ACTIVE, 'and the rebuilt mirror matches it');

# ---- same-count content drift is not in sync ------------------------------
{
	reset_snapshot();
	subs::jawncode_index_refresh(full => 1);
	my $before = fts_count();
	subs::db_query('update jawncode_index_fts set words = ? where name = ?',
		'totally different words', 'beta_mail');
	is(fts_count(), $before, 'a tampered mirror row keeps the same row count');
	my $drift = subs::jawncode_index_status();
	is($drift->{'fts_rows'}, $drift->{'indexed_rows'}, 'the counts still agree');
	is($drift->{'fts_in_sync'}, 0, 'same-count content drift is reported out of sync');

	# ---- a cold read heals the drift --------------------------------------
	reset_snapshot();
	subs::jawncode_index_snapshot();
	my $healed = subs::jawncode_index_status();
	is($healed->{'fts_in_sync'}, 1, 'a cold read rebuilds and heals the mirror');
	is(fts_row('beta_mail')->{'words'}, 'count mail', 'the indexed words are restored');
}

# ---- a partial mirror narrows but never subtracts (union) ----------------
{
	reset_snapshot();
	subs::jawncode_index_snapshot();   # warm the cache so the next read does not heal
	subs::db_query('delete from jawncode_index_fts where name = ?', 'gamma_mail_voice');
	ok(!fts_row('gamma_mail_voice'), 'the mirror lost one row');
	my $hits = subs::jawncode_index_search([ 'mail', 'aloud' ]);
	is_deeply(names_of($hits), [ 'gamma_mail_voice', 'beta_mail' ],
		'a multi-term search still finds the row the mirror dropped');
	is(subs::jawncode_index_status()->{'fts_in_sync'}, 0,
		'a warm read did not quietly rebuild the mirror');
	reset_snapshot();
	subs::jawncode_index_snapshot();
	is(subs::jawncode_index_status()->{'fts_in_sync'}, 1,
		'the next cold read heals the deleted mirror row');
}

# ---- diacritics fold the same on both paths ------------------------------
for my $q ([ 'cafe' ], [ 'café' ]) {
	for my $hook (0, 1) {
		reset_snapshot();
		local $subs::JAWNCODE_INDEX_FTS = $hook;
		my @got = @{ names_of(subs::jawncode_index_search($q, { limit => 50 })) };
		my $label = join(' ', @{$q});
		ok((grep { $_ eq 'zeta_cafe' } @got), "query '$label' finds the café row on path $hook");
		ok((grep { $_ eq 'eta_cafe' } @got), "query '$label' finds the cafe row on path $hook");
	}
}

# ---- the term map still answers when the table is dropped ---------------
subs::db_query('drop table jawncode_index_fts');
is(subs::jawncode_index_fts_available(), 0, 'a dropped mirror is not detected');
reset_snapshot();
my $fallback = subs::jawncode_index_search([ 'mail' ]);
is_deeply(names_of($fallback), [ 'beta_mail', 'gamma_mail_voice' ],
	'the term map answers the same query without the mirror');
my $dropped_status = subs::jawncode_index_status();
is($dropped_status->{'fts_present'}, 0, 'status reports no mirror');
is($dropped_status->{'fts_rows'}, 0, 'with no mirror rows');

done_testing();

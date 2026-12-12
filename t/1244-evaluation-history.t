# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/EvaluationHistory.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Domain/Loader.pm
# covers:    Evaluation report history: a successful report is sealed (JS1:) in
#            evaluation_history, the latest snapshot is sealed separately, the
#            latest report and headline list read back through the new module,
#            a keyless machine writes nothing, the legacy report/headlines are
#            migrated and sealed in place, the cache copy is removed, standing
#            counts persistence across reports, and pruning keeps the newest
#            bounded rows.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use File::Slurp qw(read_file);
use Encode qw(encode_utf8 decode);
use Mojo::SQLite;
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;
use RepoSource;

require JawnOS::Domain::EvaluationHistory;
require JawnOS::Domain::Note;
require JawnOS::Domain::Crypt;
require JawnOS::Domain::Name;
require JawnOS::Domain::File;

my $root = repo_root();

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

sub as_bytes {
	my ($value) = @_;
	return $value unless defined $value;
	return utf8::is_utf8($value) ? encode_utf8($value) : $value;
}

sub json_chars {
	my ($value) = @_;
	my $json = encode_json($value);
	return utf8::is_utf8($json) ? $json : decode('UTF-8', $json);
}

my ($fh, $dbfile) = tempfile('jawnos-evaluation-history-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, '
	. 'subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table evaluation_history (uuid text unique, app text, kind text, timestamp text, '
	. 'server_time text, ost text, device text, model text, depth text, run text, tokens_in text, '
	. 'tokens_out text, body text, body_hash text, schema_version text)');
$db->query('create index idx1_evaluation_history on evaluation_history (app, timestamp)');
$db->query('create index idx2_evaluation_history on evaluation_history (app, kind, timestamp)');
$db->query('create index idx3_evaluation_history on evaluation_history (run)');

my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

our $TEST_KEY = 'evaluation-history-test-key';
{
	no warnings 'redefine';
	*subs::suds_grabber = sub { return $TEST_KEY };
}

sub history_count {
	my ($app, $kind) = @_;
	my $row = $db->query(
		'select count(*) as n from evaluation_history where app = ? and kind = ?',
		$app, $kind
	)->hash;
	return $row->{'n'} + 0;
}

sub make_report {
	my (%over) = @_;
	return {
		text => "Headline line\n\nTrends\nsteady.",
		mentions => [ 'coffee' ],
		machine => 'test',
		model => 'test-model',
		run => 'eval:' . int(rand(1_000_000_000)),
		timestamp => &subs::rightNow(),
		depth => 'full',
		snapshot => { day => { coffee => 1 } },
		tokens_in => 10,
		tokens_out => 20,
		%over,
	};
}

# --- store, seal, read back ------------------------------------------------
{
	my $report = make_report(run => 'eval:history-1');
	my $stored = &subs::evaluation_report_store('coffee', $report);
	ok($stored->{'ok'}, 'a successful report is stored');
	is(history_count('coffee', 'report'), 1, 'one history row');

	my $row = $db->query("select * from evaluation_history where app = 'coffee' and kind = 'report'")->hash;
	like($row->{'body'}, qr/^JS1:/, 'the report body is sealed');
	unlike($row->{'body'}, qr/Headline line/, 'the plaintext text is not in the body column');
	like($row->{'body_hash'}, qr/^[0-9a-f]{64}$/, 'the body hash is recorded');

	my $snap = $db->query("select value from settings where app = 'coffee' and setting = 'evaluation_snapshot'")->hash;
	like($snap->{'value'}, qr/^JS1:/, 'the latest snapshot is sealed too');
	unlike($snap->{'value'}, qr/coffee/, 'the snapshot is not plaintext');

	my $latest = &subs::evaluation_report_for('coffee');
	is($latest->{'text'}, $report->{'text'}, 'the latest report opens again');
	is_deeply($latest->{'snapshot'}, { day => { coffee => 1 } }, 'the snapshot rides with the latest report');
	is($latest->{'run'}, 'eval:history-1', 'the run id is the same');

	my $heads = &subs::evaluation_headline_list('coffee', 10);
	is(scalar @{$heads}, 1, 'the headline list reads the history');
	is($heads->[0]->{'headline'}, 'Headline line', 'the headline is the report\'s first line');
	my $history_row = $db->query("select app, kind, timestamp, body_hash from evaluation_history where app = 'coffee' limit 1")->hash;
	ok(&subs::evaluation_history_content_exists($history_row), 'the content duplicate is recognized');
	my %different = %{$history_row};
	$different{'body_hash'} = 'not-the-same';
	ok(!&subs::evaluation_history_content_exists(\%different), 'a different body hash is a new report');
	my $legacy_count = $db->query("select count(*) as n from settings where app = 'coffee' and setting = 'evaluation_report'")->hash;
	is($legacy_count->{'n'} + 0, 0, 'a new run writes no plaintext report setting');
	my $cache_count = $db->query("select count(*) as n from cache where app = 'coffee' and context = 'evaluation_report'")->hash;
	is($cache_count->{'n'} + 0, 0, 'and no plaintext cache copy');
}

# --- a non-ASCII report round-trips ---------------------------------------
{
	my $text = "Unicode \x{2011} headline\n\nbody";
	my $stored = &subs::evaluation_report_store('unicode', make_report(run => 'eval:unicode', text => $text));
	ok($stored->{'ok'}, 'a non-ASCII report is stored');
	my $latest = &subs::evaluation_report_for('unicode');
	is(as_bytes($latest->{'text'}), as_bytes($text), 'the non-ASCII text round-trips');
}

# --- a keyless machine writes nothing --------------------------------------
{
	local $TEST_KEY = '';
	my $before = history_count('coffee', 'report');
	my $stored = &subs::evaluation_report_store('coffee', make_report(run => 'eval:nokey'));
	ok(!$stored->{'ok'}, 'without a house key the report is refused');
	like($stored->{'error'}, qr/house key/, 'and the error names the missing key');
	is(history_count('coffee', 'report'), $before, 'no plaintext row was written');
}

# --- migration: report + headlines + cache ---------------------------------
{
	my $old = &subs::rightNow() - 10 * 86400000;
	my $legacy_report = {
		text => "Legacy headline\n\nLegacy body \x{2011}.",
		mentions => [ 'coffee' ],
		machine => 'old-machine',
		model => 'old-model',
		run => 'legacy-run',
		timestamp => $old,
		depth => 'full',
		snapshot => { day => { legacy => 2 } },
	};
	&subs::db_insert('settings', {
		app => 'legacy', setting => 'evaluation_report',
		value => json_chars($legacy_report), timestamp => $old, server_time => $old,
		device => 'computer', uuid => 'legacy-report-row',
	});
	&subs::db_insert('settings', {
		app => 'legacy', setting => 'evaluation_headlines',
		value => json_chars([ { timestamp => $old - 1000, headline => 'Older head' } ]),
		timestamp => $old, server_time => $old, device => 'computer', uuid => 'legacy-head-row',
	});
	&subs::db_insert('cache', {
		app => 'legacy', context => 'evaluation_report', timestamp => $old, server_time => $old,
		device => &subs::device_setter(), data => encode_json($legacy_report), uuid => 'legacy-cache-row',
	});

	my $migrated = &subs::evaluation_history_migrate('legacy');
	ok($migrated->{'ok'}, 'the legacy scope migrates');
	is($migrated->{'reports'}, 1, 'one legacy report moved');
	is($migrated->{'headlines'}, 1, 'one legacy headline moved');
	is(history_count('legacy', 'report'), 1, 'one migrated report row');
	is(history_count('legacy', 'headline'), 1, 'one migrated headline row');

	my $latest = &subs::evaluation_report_for('legacy');
	is(as_bytes($latest->{'text'}), as_bytes($legacy_report->{'text'}), 'the migrated report reads back');
	is_deeply($latest->{'snapshot'}, { day => { legacy => 2 } }, 'the migrated snapshot reads back');

	my $sealed_setting = $db->query("select value from settings where app = 'legacy' and setting = 'evaluation_report'")->hash;
	like($sealed_setting->{'value'}, qr/^JS1:/, 'the legacy report setting is sealed in place');
	unlike($sealed_setting->{'value'}, qr/Legacy body/, 'the setting body is not plaintext');
	my $opened = &subs::note_decrypter($TEST_KEY, $sealed_setting->{'value'});
	is(as_bytes((decode_json($opened))->{'text'}), as_bytes($legacy_report->{'text'}), 'the sealed setting still opens to the old report');

	my $cache = $db->query("select count(*) as n from cache where app = 'legacy' and context = 'evaluation_report'")->hash;
	is($cache->{'n'} + 0, 0, 'the plaintext cache copy is removed');

	my $again = &subs::evaluation_history_migrate('legacy');
	ok($again->{'ok'}, 'a second migration is harmless');
	is($again->{'reports'}, 0, 'no report is inserted twice');
	is($again->{'headlines'}, 0, 'no headline is inserted twice');
	is(history_count('legacy', 'report'), 1, 'still one report row');
	is(history_count('legacy', 'headline'), 1, 'still one headline row');
}

# --- standing counts persistence ------------------------------------------
{
	my $app = 'standing';
	my $now = &subs::rightNow();
	foreach my $age ( 20, 10, 1 ) {
		my $at = $now - $age * 86400000;
		my $evidence = {
			related => [ { app => 'tea', correlation => { r => 0.84, lag_days => 1 } } ],
			around => [ { app => 'coffee', hits => 8, of => 12, lift => 3.2 } ],
			conditions => [ { app => 'weather', measure => 'temperature', z => 2.4, ratio => 0.7, n => 14, confidence => 'both' } ],
			different => [],
		};
		my $stored = &subs::evaluation_report_store($app, make_report(
			run => 'eval:standing-' . $age,
			timestamp => $at,
			evidence => $evidence,
		));
		ok($stored->{'ok'}, "standing report at age $age stored");
	}
	my $standing = &subs::evaluation_history_standing($app, { runs => 10 });
	my %by = map { join("\t", $_->{'kind'}, $_->{'app'}, ($_->{'measure'} // '')) => $_ } @{$standing};
	my $related = $by{ "related\ttea\t" };
	ok($related, 'the related pair has standing');
	is($related->{'seen'}, 3, 'it was seen in all three reports');
	is($related->{'of'}, 3, 'of three reports read');
	my $temperature = $by{ "conditions\tweather\ttemperature" };
	ok($temperature, 'the condition has standing');
	is($temperature->{'seen'}, 3, 'the condition persisted');
	my $around = $by{ "around\tcoffee\t" };
	ok($around, 'the event neighbour has standing');
	is($around->{'seen'}, 3, 'the event neighbour persisted');
}

# --- pruning keeps the newest bounded rows ---------------------------------
{
	my $app = 'prune';
	my $now = &subs::rightNow();
	foreach my $age ( 3, 2, 1 ) {
		my $stored = &subs::evaluation_report_store($app, make_report(
			run => 'eval:prune-' . $age,
			timestamp => $now - $age * 86400000,
		));
		ok($stored->{'ok'}, "prune report at age $age stored");
	}
	is(history_count($app, 'report'), 3, 'three rows before the prune');
	my $removed = &subs::evaluation_history_prune($app, 10, 2);
	is($removed, 1, 'the count prune removes the oldest row');
	is(history_count($app, 'report'), 2, 'two rows remain');
	my $latest = &subs::evaluation_report_for($app);
	ok($latest->{'text'}, 'the newest report survived');
}

# The backfill is registered so existing installs migrate on the next boot.
{
	my $source = source('lib/JawnOS/Domain/Accounting.pm');
	like($source, qr/'evaluation_history_v1'\s*=>/, 'the history backfill is registered');
	my $schema = source('database/schema.sql');
	like($schema, qr/CREATE TABLE IF NOT EXISTS evaluation_history/, 'schema.sql carries the history table');
	like($schema, qr/idx1_evaluation_history ON evaluation_history \(app, timestamp\)/, 'schema.sql carries the app/time index');
	like($schema, qr/idx4_evaluation_history_unique ON evaluation_history \(app, kind, timestamp, body_hash\)/, 'schema.sql carries the content uniqueness index');
	my $migrations = source('lib/JawnOS/Domain/Migrations.pm');
	like($migrations, qr/create table if not exists evaluation_history/, 'the migration creates the history table');
	like($migrations, qr/delete from evaluation_history where rowid not in \(select min\(rowid\) from evaluation_history group by app, kind, timestamp, body_hash\)/, 'the migration dedupes legacy rows before the unique index');
	my $loader = source('lib/JawnOS/Domain/Loader.pm');
	like($loader, qr/JawnOS::Domain::EvaluationHistory' for qw\([^)]*evaluation_report_store/, 'the history module is in the domain loader');
}

done_testing();

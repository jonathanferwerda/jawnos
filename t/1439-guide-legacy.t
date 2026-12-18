# tests-for: lib/JawnOS/Domain/GuideLegacy.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm scripts/guide_legacy_audit.pl
# covers:    the first safe retirement layer for the Guide's overlapping legacy
#            verbs: the curated list (the six contract verbs' old names plus the
#            appointment and record verbs the contract now shapes, plus `stop`,
#            `generate`, `alias` and `unalias`), the legacy
#            action -> contract verb mapping, a contract object / unlisted verb /
#            learned verb never classified as legacy, the surface mode defaults and
#            the explicit override, a machine-local counter that increments through
#            a setting store and survives a broken one, and the controller observing
#            the raw action before guide_contract_normalize.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);
use Mojo::SQLite;

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideLegacy;

my @RETIRED = qw(
	say done ask find lookup app play_music open_app close_app program
	records recall data money agenda brief where_when measure task note
	person place travel media weather
	create update delete undo promote discard stop generate
	alias unalias remind
);

# The verbs the contract now shapes as first-class verbs: the appointment and
# record writes, plus `stop`, `generate`, `alias`, `unalias` and `remind`.
my @NEW = qw(create update delete undo promote discard stop generate alias unalias remind);

# ---------------------------------------------------------------- the list
{
	my $verbs = subs::guide_legacy_verbs();
	is_deeply($verbs, \@RETIRED, 'the retired list is the curated legacy verbs');
	is(scalar @{$verbs}, 36, 'and it is thirty-six verbs');
	my %seen;
	is(scalar(grep { $seen{$_}++ } @{$verbs}), 0, 'with no duplicates');
}

# ---------------------------------------------------------------- the shape
{
	my %want = (
		say => 'answer', done => 'answer',
		ask => 'ask',
		find => 'search', lookup => 'search',
		app => 'act', play_music => 'act', open_app => 'act', close_app => 'act',
		program => 'plan',
		records => 'read', recall => 'read', data => 'read', money => 'read',
		agenda => 'read', brief => 'read', where_when => 'read', measure => 'read',
		task => 'read', note => 'read', person => 'read', place => 'read',
		travel => 'read', media => 'read', weather => 'read',
		create => 'create', update => 'update', delete => 'delete',
		undo => 'undo', promote => 'promote', discard => 'discard',
		stop => 'stop', generate => 'generate',
		alias => 'alias', unalias => 'unalias',
		remind => 'act',
	);
	is_deeply([ sort keys %want ], [ sort @RETIRED ], 'every retired verb has a mapping');

	for my $name ( sort keys %want ) {
		my $shape = subs::guide_legacy_shape({ action => $name, text => 'x' });
		is(ref $shape, 'HASH', "$name is a legacy shape");
		is($shape->{'legacy'}, 1, "$name is marked legacy");
		is($shape->{'verb'}, $want{$name}, "$name maps to $want{$name}");
		is($shape->{'name'}, $name, "$name keeps its name");
		is($shape->{'original'}{'action'}, $name, "$name keeps the original action");
	}

	my $upper = subs::guide_legacy_shape({ action => 'SAY', text => 'x' });
	is($upper->{'name'}, 'say', 'the name is normalized to lowercase');

	# The typed shape and the untyped action share a word for ten of the eleven,
	# so each pair is checked both ways: the object with `verb` is never legacy.
	for my $name ( @NEW ) {
		is(subs::guide_legacy_shape({ verb => $name, text => 'x' }), undef,
			"a contract $name object is not a legacy shape");
		is(subs::guide_legacy_shape({ action => $name, text => 'x' })->{'verb'},
			$want{$name}, "but the untyped $name action is still watched");
	}
	is(subs::guide_legacy_shape({ verb => 'stop', text => 'x' }), undef,
		'a typed stop object is not a legacy shape');
	is(subs::guide_legacy_shape({ action => 'stop', text => 'x' })->{'verb'}, 'stop',
		'but the legacy stop action is watched');
	is(subs::guide_legacy_shape({ verb => 'generate', prompt => 'x' }), undef,
		'a typed generate object is not a legacy shape');
	is(subs::guide_legacy_shape({ action => 'generate', prompt => 'x' })->{'verb'}, 'generate',
		'and the legacy generate action is watched');
	is(subs::guide_legacy_shape({ verb => 'answer', text => 'x' }), undef,
		'a contract object is not a legacy shape');
	is(subs::guide_legacy_shape({ action => 'schedule', when => 'x' }), undef,
		'a verb not yet retired is not retired');
	is(subs::guide_legacy_shape({ action => 'my_learned_verb' }), undef,
		'a learned verb is not retired');
	is(subs::guide_legacy_shape({ action => 'opened_the_market' }), undef,
		'a binding or gesture name is not retired');
	is(subs::guide_legacy_shape({ text => 'x' }), undef, 'no action is not a legacy shape');
	is(subs::guide_legacy_shape('say'), undef, 'a bare string is not a legacy shape');
	is(subs::guide_legacy_shape(undef), undef, 'undef is not a legacy shape');
}

# ---------------------------------------------------------------- the mode
{
	no warnings 'redefine';
	my @mode_reads;
	local *subs::setting_grabber = sub {
		my ($query) = @_;
		push @mode_reads, $query;
		return undef;
	};
	is(subs::guide_legacy_mode('guide'), 'warn', 'the typed Guide warns by default');
	is(subs::guide_legacy_mode('associate'), 'warn', 'and so does the window associate');
	is(subs::guide_legacy_mode('voice'), 'allow', 'the wrist allows by default');
	is(subs::guide_legacy_mode('peer'), 'allow', 'the peer rail allows by default');
	is(subs::guide_legacy_mode(''), 'allow', 'no surface allows');
	is(subs::guide_legacy_mode(), 'allow', 'a missing surface allows');
	is($mode_reads[0]{'app'}, '__president', 'the mode lives on __president');
	is($mode_reads[0]{'setting'}, 'guide_legacy', 'under guide_legacy');

	local *subs::setting_grabber = sub { return 'allow' };
	is(subs::guide_legacy_mode('guide'), 'allow', 'an explicit allow overrides the default');
	local *subs::setting_grabber = sub { return 'warn' };
	is(subs::guide_legacy_mode('voice'), 'warn', 'an explicit warn overrides the default');
	local *subs::setting_grabber = sub { return 'refuse' };
	is(subs::guide_legacy_mode('voice'), 'refuse', 'an explicit refuse overrides the default');
	local *subs::setting_grabber = sub { return "  REFUSE\n" };
	is(subs::guide_legacy_mode('guide'), 'refuse', 'the value is trimmed and case-folded');
	local *subs::setting_grabber = sub { return 'something else' };
	is(subs::guide_legacy_mode('guide'), 'warn', 'an unknown value falls back to the default');
	local *subs::setting_grabber = sub { die 'no database' };
	is(subs::guide_legacy_mode('guide'), 'warn', 'a broken setting read falls back to the default');
}

# ---------------------------------------------------------------- the counter
{
	no warnings 'redefine';
	my $store;
	my @writes;
	local *subs::device_setter = sub { return 'server' };
	local *subs::setting_grabber = sub {
		my ($query) = @_;
		is($query->{'app'}, '__president', 'the counter lives on __president');
		is($query->{'setting'}, 'guide_legacy_counts', 'under guide_legacy_counts');
		is($query->{'device'}, 'server', "the read uses this machine's own row");
		return $store;
	};
	local *subs::setting_setter = sub {
		my ($write) = @_;
		push @writes, $write;
		$store = $write->{'value'};
		return { app => '__president', setting => 'guide_legacy_counts', device => $write->{'device'} };
	};
	local *subs::log_writer = sub { return 1 };

	is_deeply(subs::guide_legacy_counts(), {}, 'an empty store reads as an empty counter');

	my $counts = subs::guide_legacy_note('say', 'guide');
	is($counts->{'say'}, 1, 'the first legacy say is counted');
	$counts = subs::guide_legacy_note('say', 'guide');
	is($counts->{'say'}, 2, 'and the second increments it');
	$counts = subs::guide_legacy_note('find', 'associate');
	is($counts->{'find'}, 1, 'a second verb is counted');
	is($counts->{'say'}, 2, 'and the first is kept');
	$counts = subs::guide_legacy_note('alias', 'guide');
	is($counts->{'alias'}, 1, 'an alias write is counted by its legacy shape');

	is(scalar @writes, 4, 'each warning writes the counter once');
	is($writes[0]{'device'}, 'server', "the write lands on this machine's own row, not all");
	ok(!$writes[0]{'sync'}, 'and it is not an explicit sync write');
	is($writes[0]{'setting'}, 'guide_legacy_counts', 'the write names the counter setting');

	is_deeply(subs::guide_legacy_counts(), { say => 2, find => 1, alias => 1 }, 'the counter reads back');

	$counts = subs::guide_legacy_note('schedule', 'guide');
	ok(!exists $counts->{'schedule'}, 'a verb the contract does not replace is not counted');
	is(scalar @writes, 4, 'and writes nothing');

	# A stored value with an unknown key or a non-number is dropped, and the
	# counter stays bounded to the retired verbs.
	$store = '{"say":4,"create":9,"find":"nope","weather":-2,"schedule":7}';
	is_deeply(subs::guide_legacy_counts(), { say => 4, create => 9 },
		'a foreign, unlisted or non-number key does not enter the bounded counter');
}

# ---------------------------------------------------------------- a bad store
{
	no warnings 'redefine';
	local *subs::device_setter = sub { return 'server' };
	local *subs::setting_grabber = sub { return 'not json{' };
	is_deeply(subs::guide_legacy_counts(), {}, 'invalid JSON reads as an empty counter');

	local *subs::setting_grabber = sub { die 'no database' };
	local *subs::setting_setter = sub { die 'no database' };
	local *subs::log_writer = sub { die 'no log' };
	my $counts = eval { subs::guide_legacy_note('say', 'guide') };
	is($@, '', 'a broken counter store never fails the turn');
	is(ref $counts, 'HASH', 'and a counter hash still comes back');
	is($counts->{'say'}, 1, 'the in-memory increment survives the failed write');
	is(subs::guide_legacy_note('say', 'guide')->{'say'}, 1,
		'each failed read starts from zero without throwing');
}

# ---------------------------------------------------------------- the controller
{
	my $ctl = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_help.pm");
	my $i_json  = index($ctl, 'my $action = &subs::json_from_model($text);');
	my $i_shape = index($ctl, 'guide_legacy_shape($action)');
	my $i_note  = index($ctl, 'guide_legacy_note($legacy->{\'name\'}, $surface)');
	my $i_norm  = index($ctl, 'guide_contract_normalize($action)');

	ok($i_json >= 0, 'the controller parses the model reply');
	ok($i_shape > $i_json, 'the legacy guard observes the raw action after json_from_model');
	ok($i_note > $i_shape, 'warn mode counts the legacy shape');
	ok($i_norm > $i_note, 'and the count happens before the contract normalizes');
	like($ctl, qr/if \(\$contract && \$action && ref \$action eq 'HASH'\)/,
		'the guard runs only when the contract is on');
	like($ctl, qr/\$mode eq 'refuse'/, 'the QA-only refuse mode is handled');
	like($ctl, qr/action is refused in QA/, 'and answers in words instead of running the action');
}

# ---------------------------------------------------------------- the audit
{
	my $dir = tempdir(CLEANUP => 1);
	my $db_path = "$dir/legacy.db";
	my $sql = Mojo::SQLite->new('sqlite:' . $db_path);
	{
		my $db = $sql->db;
		$db->query('create table settings (setting text, value text, app text, device text)');
		$db->query(
			'insert into settings (app, setting, device, value) values (?,?,?,?)',
			'__president', 'guide_legacy_counts', 'server', '{"say":3,"find":1,"remind":2,"schedule":9}',
		);
	}
	undef $sql;

	my $root = "$FindBin::Bin/..";
	my $out = qx{$^X -I$root/lib $root/scripts/guide_legacy_audit.pl --db $db_path --device server --json 2>&1};
	is($? >> 8, 0, 'the read-only audit runs against a named database');
	my $report = eval { decode_json($out) };
	is(ref $report, 'HASH', 'and prints one JSON object');
	is($report->{'device'}, 'server', 'naming the device row it read');
	is(scalar @{ $report->{'retired'} // [] }, 36, 'with the retired verb list');
	is($report->{'map'}{'remind'}, 'act', 'and each retired name\'s contract verb');
	is($report->{'counts'}{'say'}, 3, 'and the stored count');
	is($report->{'counts'}{'find'}, 1, 'for each retired verb');
	is($report->{'counts'}{'remind'}, 2, 'including one the contract shapes as act');
	ok(!exists $report->{'counts'}{'schedule'}, 'while an unlisted verb stays out');
	is($report->{'total'}, 6, 'with a bounded total');
}

done_testing();

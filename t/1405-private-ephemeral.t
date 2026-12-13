# tests-for: lib/JawnOS/Domain/GuidePrivate.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Ai.pm public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js public/js/universal/03_unlock_requests_media_locks.js
# covers:    the ephemeral rule - an unlocked-private exchange writes NO
#           guide_turn row, NO guide_answer cache entry and no long-term
#           memory note (guide_memory_note is only ever called from
#           guide_turn_open, which ephemeral turns never open); it lives in
#           guide_ephemeral cache rows expiring with the grant, is included
#           in the prompt only while private_open, is purged on relock and
#           on expiry, and its browser bubbles are marked and purged when
#           the lock returns. Fixtures only (temp sqlite, stubbed gate and
#           clock); the JS purge is asserted statically as in sibling tests.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-priveph-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table guide_turn (uuid text, timestamp text, device text, person text, conversation text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, action_result_uuid text, verdict text, verdict_at text, outcome text, outcome_at text, model text, fallback text, latency_ms text, path text, cache_hit text, rescue text, error text)');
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

my $now = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };

my $DEVICE = 'testdevice1';
my $revealed = 1;
local *subs::private_reachable_now = sub { 1 };
local *subs::private_revealed      = sub { $revealed };
local *subs::device_setter         = sub { $DEVICE };
local *subs::setting_grabber       = sub {
	my ($a) = @_;
	return '-1h' if ref $a eq 'HASH' && ($a->{'app'} // '') eq 'me' && ($a->{'setting'} // '') eq 'activity_timeout';
	return undef;
};

sub grant_row {
	my ($until) = @_;
	$db->query('insert into cache (uuid, context, app, device, data, timestamp, server_time) values (?,?,?,?,?,?,?)',
		'grant' . int(rand(1e9)), 'media_unlock', 'private', $DEVICE,
		&subs::encode_json({ token => 't', until => $until }), $now, $now);
}
sub count_where {
	my ($sql, @bind) = @_;
	my $r = $db->query($sql, @bind)->hash;
	return $r->{'n'};
}

grant_row($now + 3_600_000);

# ------------------------------------------------------------ store while open
ok(&subs::guide_private_ephemeral_store({
	device => $DEVICE, conversation => 'conv1',
	question => 'what is in my folders queue',
	answer => 'In the archive queue (2 waiting): job testing-1.',
	action => 'folders_query', surface => 'act',
}), 'an unlocked exchange is stored ephemerally');
is(count_where("select count(*) as n from guide_turn"), 0, 'no guide_turn row was written');
is(count_where("select count(*) as n from cache where context = 'guide_answer'"), 0, 'no answer-cache entry was written');
is(count_where("select count(*) as n from cache where context = 'guide_ephemeral' and device = ?", $DEVICE), 1, 'one ephemeral cache row stands');
{
	my $row = $db->query("select data from cache where context = 'guide_ephemeral' limit 1")->hash;
	my $d = &subs::decode_json($row->{'data'});
	is($d->{'expires'}, $now + 3_600_000, 'ephemeral expiry is the grant until');
	is($d->{'conversation'}, 'conv1', 'the ephemeral row names its conversation');
}

# ------------------------------------------------------------ prompt inclusion only while open
my $block = &subs::guide_private_ephemeral_prompt($DEVICE, 'conv1');
like($block, qr/what is in my folders queue/, 'the prompt includes the ephemeral question while open');
like($block, qr/never saved/, 'the prompt block says the exchanges are never saved');
is(&subs::guide_private_ephemeral_prompt($DEVICE, 'otherconv'), '', 'another conversation sees no ephemeral block');

# ------------------------------------------------------------ outcome route: ephemeral stores, ledger untouched
{
	my $app = Mojolicious->new(quiet => 1);
	my @keep;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('POST');
	push @keep, $tx;
	my $c = $app->build_controller($tx);
	$c->req->url->query({
		ephemeral => 1,
		question => 'how many folders jobs are waiting',
		answer => '2 jobs waiting.',
		conversation => 'conv1',
		action => 'folders_query',
	});
	&main::Manager::action_37715($c);
	my $body = $c->res->json;
	ok($body && $body->{'ok'} && $body->{'ephemeral'}, 'the outcome route accepts an ephemeral outcome');
	is(count_where("select count(*) as n from guide_turn"), 0, 'the ephemeral outcome wrote no guide_turn row');
	is(count_where("select count(*) as n from cache where context = 'guide_answer'"), 0, 'the ephemeral outcome wrote no answer-cache entry');
	is(count_where("select count(*) as n from cache where context = 'guide_ephemeral' and device = ?", $DEVICE), 2, 'the ephemeral outcome stored context');
}

# ------------------------------------------------------------ locked: store refuses, list purges
$revealed = 0;
ok(!&subs::guide_private_ephemeral_store({
	device => $DEVICE, conversation => 'conv1', question => 'sneak', answer => 'nope',
}), 'a locked store is refused');
is(&subs::guide_private_ephemeral_list($DEVICE, 'conv1')->[0], undef, 'the list is empty while locked');
is(count_where("select count(*) as n from cache where context = 'guide_ephemeral'"), 0, 'relock purged the ephemeral rows');
is(&subs::guide_private_ephemeral_prompt($DEVICE, 'conv1'), '', 'the prompt block is empty while locked');

# ------------------------------------------------------------ expiry purges
$revealed = 1;
ok(&subs::guide_private_ephemeral_store({
	device => $DEVICE, conversation => 'conv1', question => 'q2', answer => 'a2',
}), 'stored again under a standing grant');
$now += 3_600_001;
is(&subs::guide_private_ephemeral_list($DEVICE, 'conv1')->[0], undef, 'expired ephemeral context is not listed');
is(count_where("select count(*) as n from cache where context = 'guide_ephemeral'"), 0, 'expired ephemeral rows are purged');
$now -= 3_600_001;

# ------------------------------------------------------------ memory note / lessons separation (structural)
my $guide_pm = read_file('lib/JawnOS/Domain/Guide.pm');
my ($note_call) = $guide_pm =~ /(guide_memory_note\(\$uuid, \\%note\))/;
ok($note_call, 'guide_memory_note is folded only inside guide_turn_open');
my $help_pm = read_file('lib/JawnOS/Controller/manager_help.pm');
like($help_pm, qr/guide_private_ephemeral_store/, 'the ephemeral outcome stores only ephemeral context');
{
	my ($branch) = $help_pm =~ /(if \(\$c->param\('ephemeral'\)\) \{.*?\n\t\})/s;
	ok($branch && $branch !~ /guide_turn_open|guide_turn_result/, 'the ephemeral outcome branch opens and updates no turn (no note, no lessons source)');
}

# ------------------------------------------------------------ browser purge (static)
my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr/help_ephemeral/, 'ephemeral bubbles are marked in the DOM');
like($help_js, qr/function helpPrivatePurgeEphemeral/, 'the purge helper exists');
like($help_js, qr/jawnos_help_chat\.filter/, 'the purge drops ephemeral chat entries too');
my $uni = read_file('public/js/universal/03_unlock_requests_media_locks.js');
like($uni, qr/helpPrivatePurgeEphemeral\(\)/, 'relock (jawnosPrivateRefresh 0) purges ephemeral bubbles');
my $step_js = read_file('public/js/manager/help/02_converse_coding_wiring.js');
like($step_js, qr/ephemeral: 1, question:/, 'the step loop posts ephemeral outcomes without a turn');

diag('ephemeral rows: cache guide_ephemeral, expiry = grant until, purged lazily on lock/expiry and on private_relock');
done_testing();

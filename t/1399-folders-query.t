# tests-for: lib/JawnOS/Domain/GuideFolders.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Folders answers as the Folders app shows them: one job by
#           id, the waiting archive queue, recent jobs, waiting counts,
#           free space here and on a named peer, one home folder's listing
#           (dotfiles out, a sealed name named sealed and never opened),
#           and a whole-folders status. Folders is fingerprint-gated: with
#           the private lock shut (unreachable, or not revealed) every data
#           mode returns only the locked speech and reads no job, folder
#           or space data; revealed, the same modes answer. No folder
#           write is staged or performed: the only folders app actions are
#           the reads job/queue/space, and command shapes decline.
#           Fixture jobs, peers and folders are stubs and temp dirs only;
#           no live filesystem, minion or peer is touched.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir tempfile);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-foldersq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, subtype text, timestamp text, duration text, stop_timestamp text, stop_seen text, status text, notes text, start_notes text, end_notes text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text, project text, club text, pos text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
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

# ------------------------------------------------------------ fixture home (temp dir only)
my $home_dir = tempdir('jawnos-folders-home-XXXXXX', TMPDIR => 1, CLEANUP => 1);
mkdir "$home_dir/Documents" or die $!;
mkdir "$home_dir/Documents/Projects" or die $!;
mkdir "$home_dir/Projects" or die $!;
sub put_file {
	my ($path, $words) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $words;
	close $fh;
}
put_file("$home_dir/Documents/testing.txt", "testing words\n");
put_file("$home_dir/Documents/roof-report.txt", "roof testing words\n");
put_file("$home_dir/Documents/sealed-thing.enc", "sealed words must not be spoken\n");
put_file("$home_dir/Documents/.hidden-testing", "hidden testing words\n");
put_file("$home_dir/Projects/roof-plan.txt", "the roof plan\n");
put_file("$home_dir/testing-root.txt", "at home\n");
local *subs::home = sub {
	my ($p) = @_;
	$p = '~' unless defined $p && length $p;
	$p =~ s/^~/$home_dir/;
	return $p;
};

# ------------------------------------------------------------ the private gate, toggled per block
my $reachable = 1;
my $revealed  = 1;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };

# ------------------------------------------------------------ fixture minion, peers and space
our @fake_jobs = (
	{ id => 'job-active-1', task => 'archive_transfer', state => 'active', attempts => 1, retries => 3,
		args => [{ path => "$home_dir/Documents/testing.txt" }],
		notes => { progress => 'copying testing.txt 40%', archive => { state => 'copying' } }, result => {} },
	{ id => 'job-queued-2', task => 'cloud_sync', state => 'inactive', attempts => 0, retries => 3,
		args => [{ path => "$home_dir/Projects/roof" }], notes => {}, result => {} },
	{ id => 'job-done-3', task => 'archive_transfer', state => 'finished', attempts => 1, retries => 3,
		args => [{ path => "$home_dir/Documents/roof-report.txt" }],
		notes => { progress => 'done', archive => { state => 'finished' } },
		result => { files => 4, bytes => 2048, errors => [] } },
	{ id => 'job-failed-4', task => 'archive_fetch_home', state => 'failed', attempts => 2, retries => 3,
		args => [{ path => "$home_dir/Documents/testing-copy.enc" }],
		notes => { archive => { state => 'failed' } },
		result => { errors => ['nope one', 'nope two'] } },
);
our %one_info = (
	'job-active-1' => { task => 'archive_transfer', state => 'active', args => [{ path => "$home_dir/Documents/testing.txt" }],
		notes => { progress => 'copying testing.txt 40%', archive => { state => 'copying' } }, result => {} },
	'job-queued-2' => { task => 'cloud_sync', state => 'inactive', args => [{ path => "$home_dir/Projects/roof" }], notes => {}, result => {} },
	'job-failed-4' => { task => 'archive_fetch_home', state => 'failed', args => [{ path => "$home_dir/Documents/testing-copy.enc" }],
		notes => { archive => { state => 'failed' } }, result => { errors => ['nope one', 'nope two'] } },
);
{
	package FakeFoldersBackend;
	sub list_jobs { my ($self, $off, $limit, $opts) = @_; return { jobs => \@main::fake_jobs }; }
	package FakeFoldersJob;
	sub new { my ($class, $info) = @_; return bless { info => $info }, $class; }
	sub info { return $_[0]->{info}; }
	package FakeFoldersMinion;
	sub backend { return bless {}, 'FakeFoldersBackend'; }
	sub job { my ($self, $id) = @_; my $info = $main::one_info{$id}; return $info ? FakeFoldersJob->new($info) : undef; }
}
# the fake packages above read the fixture arrays through main::
local *subs::minion_grabber = sub { return bless {}, 'FakeFoldersMinion'; };

my $free_self  = 1073741824;
my $total_self = 10737418240;
my $free_peer  = 536870912;
local *subs::machine_name     = sub { 'thisbox' };
local *subs::machine_hostname = sub { 'thisbox.local' };
local *subs::cloud_sync_base_for = sub { '' };
local *subs::cloud_sync_free_space = sub {
	return { status => 'ok', free_bytes => $free_self, total_bytes => $total_self };
};
local *subs::cloud_sync_space_rows = sub {
	return [
		{ hostname => 'testingpeer', free_bytes => $free_peer, free_human => '', needed => 1048576, enough => 1 },
		{ hostname => 'testingquiet', free_bytes => undef, free_human => '', needed => 0, enough => 0, error => 'timed out' },
		{ hostname => 'testinghost-a', free_bytes => $free_peer, free_human => '', needed => 0, enough => 1 },
		{ hostname => 'testinghost-b', free_bytes => $free_peer, free_human => '', needed => 0, enough => 1 },
	];
};

my $free_self_h  = &subs::data_size($free_self);
my $total_self_h = &subs::data_size($total_self);
my $free_peer_h  = &subs::data_size($free_peer);

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}

my @reads;
sub reads {
	my ($expect, $count, $make) = @_;
	for my $i (1 .. $count) {
		push @reads, [ 'read statement ' . (scalar @reads + 1) . '.', $make->($i), $expect ];
	}
}

# one job by id
reads(qr/^Job job-active-1; archive transfer; is copying; for testing\.txt; copying testing\.txt 40%\.$/, 3, sub { return qa({ mode => 'job', id => 'job-active-1' }); });
reads(qr/^Job job-failed-4; archive fetch home; is failed; for testing-copy\.enc \(sealed\); 2 errors\.$/, 2, sub { return qa({ mode => 'one', job => 'job-failed-4' }); });
reads(qr/^Job job-active-1/, 2, sub { return qa({ mode => 'job', uuid => 'job-active-1' }); });
reads(qr/Which job did you mean/, 2, sub { return qa({ mode => 'job' }); });
reads(qr/No job matches that id\./, 3, sub { return qa({ mode => 'job', id => 'job-zzz' }); });
# the waiting queue and the recent job list
reads(qr/^In the archive queue \(2 waiting\): job job-active-1; archive transfer; is copying/, 3, sub { return qa({ mode => 'queue' }); });
reads(qr/^In the archive queue \(2 waiting\): .*job job-queued-2; cloud sync; is queued; for roof/, 2, sub { return qa({ mode => 'pending' }); });
reads(qr/^Jobs \(4 listed\): job job-active-1/, 3, sub { return qa({ mode => 'jobs' }); });
reads(qr/^Jobs \(4 listed\): .*job job-done-3; .*4 files/, 2, sub { return qa({ mode => 'jobs', count => 20 }); });
reads(qr/^Jobs \(4 listed\): .*and 2 more\.$/, 1, sub { return qa({ mode => 'jobs', count => 2 }); });
reads(qr/^Jobs \(4 listed\)/, 2, sub { return qa({ mode => 'recent' }); });
# counts and status
reads(qr/^2 jobs waiting \(1 active, 1 queued\); 4 in the recent list\.$/, 3, sub { return qa({ mode => 'counts' }); });
reads(qr/^2 jobs waiting/, 2, sub { return qa({ mode => 'count' }); });
reads(qr/^Folders: 2 jobs waiting in the archive queue; newest: job job-active-1;/, 3, sub { return qa({}); });
reads(qr/^Folders: 2 jobs waiting/, 2, sub { return qa({ mode => 'summary' }); });
reads(qr/this machine has \Q$free_self_h\E free/, 2, sub { return qa({ mode => 'status' }); });
# free space: here, a peer, and the matched-nothing edges
reads(qr/^This machine \(thisbox\) has \Q$free_self_h\E free of \Q$total_self_h\E\.$/, 3, sub { return qa({ mode => 'space' }); });
reads(qr/^This machine \(thisbox\) has/, 2, sub { return qa({ mode => 'space', host => 'thisbox' }); });
reads(qr/^This machine \(thisbox\) has/, 2, sub { return qa({ mode => 'free_space', machine => 'thisbox.local' }); });
reads(qr/^testingpeer has \Q$free_peer_h\E free \(that is enough for the sync\)\.$/, 3, sub { return qa({ mode => 'space', host => 'testingpeer' }); });
reads(qr/^I do not know a machine called zzznope\.$/, 2, sub { return qa({ mode => 'space', host => 'zzznope' }); });
reads(qr/^That name matches more than one machine/, 2, sub { return qa({ mode => 'space', host => 'testinghost' }); });
reads(qr/^testingquiet did not answer, so its free space cannot be read\.$/, 2, sub { return qa({ mode => 'space', host => 'testingquiet' }); });
# one home folder's listing: folders first, dotfiles out, sealed named sealed
reads(qr/^In Documents \(1 folder, 3 files\): Projects folder; roof-report\.txt file,/, 3, sub { return qa({ mode => 'list', path => 'Documents' }); });
reads(qr/; sealed-thing\.enc sealed file; testing\.txt file/, 2, sub { return qa({ mode => 'list', folder => '~/Documents' }); });
reads(qr/^In Projects \(0 folders, 1 file\): roof-plan\.txt file/, 2, sub { return qa({ mode => 'directory', dir => 'Projects' }); });
reads(qr/^In your home folder \(/, 2, sub { return qa({ mode => 'files' }); });
reads(qr/^In Documents matching roof \(0 folders, 1 file\): roof-report\.txt file,/, 2, sub { return qa({ mode => 'list', path => 'Documents', q => 'roof' }); });
reads(qr/^In Documents matching zzznope there is nothing to list\.$/, 2, sub { return qa({ mode => 'list', path => 'Documents', search => 'zzznope' }); });
reads(qr/^In Documents \(1 folder, 3 files\): .*and 2 more\.$/, 1, sub { return qa({ mode => 'list', path => 'Documents', count => 2 }); });
reads(qr/^There is no folder called Zzznope in your home\.$/, 2, sub { return qa({ mode => 'list', path => 'zzznope' }); });
reads(qr/^That folder is not inside your home, so I cannot list it here\.$/, 2, sub { return qa({ mode => 'list', path => '/etc' }); });
reads(qr/^That folder is not inside your home/, 1, sub { return qa({ mode => 'list', path => '../etc' }); });
# more shapes: aliases and argument spellings settle the same way
reads(qr/^In the archive queue \(2 waiting\)/, 2, sub { return qa({ mode => 'waiting' }); });
reads(qr/^In the archive queue \(2 waiting\)/, 2, sub { return qa({ mode => ' QUEUE ' }); });
reads(qr/^In the archive queue \(2 waiting\): .*and 1 more\.$/, 1, sub { return qa({ mode => 'queue', count => 1 }); });
reads(qr/^Jobs \(4 listed\): .*job job-failed-4;/, 2, sub { return qa({ mode => 'jobs', count => 4 }); });
reads(qr/^Job job-active-1;/, 2, sub { return qa({ mode => 'job', id => ' job-active-1 ' }); });
reads(qr/^Folders: 2 jobs waiting/, 2, sub { return qa({ mode => 'overview' }); });
reads(qr/^2 jobs waiting \(1 active, 1 queued\)/, 2, sub { return qa({ mode => 'COUNTS' }); });
reads(qr/^This machine \(thisbox\) has/, 2, sub { return qa({ mode => 'disk' }); });
reads(qr/^testingpeer has/, 2, sub { return qa({ mode => 'peer_space', host => ' TestingPeer ' }); });
reads(qr/^In Documents \(1 folder, 3 files\)/, 2, sub { return qa({ mode => 'folder', path => '~/Documents/' }); });
reads(qr/^In Documents \(1 folder, 3 files\)/, 2, sub { return qa({ mode => 'contents', folder => 'Documents' }); });
reads(qr/^In Projects \(0 folders, 1 file\)/, 2, sub { return qa({ mode => 'ls', path => 'Projects' }); });
reads(qr/^In Documents matching testing \(0 folders, 1 file\): testing\.txt file,/, 1, sub { return qa({ mode => 'list', path => 'Documents', q => 'testing' }); });
reads(qr/^In Documents \(1 folder, 3 files\): Projects folder;/, 2, sub { return qa({ mode => 'list', path => 'Documents', count => 99 }); });
reads(qr/^There is no folder called Nope in your home\.$/, 1, sub { return qa({ mode => 'list', path => 'Documents/Nope' }); });
reads(qr/^In your home folder \(2 folders, 1 file\): Documents folder; Projects folder; testing-root\.txt file,/, 2, sub { return qa({ mode => 'list' }); });
reads(qr/^In the archive queue \(2 waiting\): job job-active-1;/, 2, sub { return qa({ mode => 'queued' }); });
reads(qr/^Jobs \(4 listed\)/, 2, sub { return qa({ mode => 'all_jobs' }); });
reads(qr/^This machine \(thisbox\) has .* free of /, 1, sub { return qa({ mode => 'space', host => '' }); });
reads(qr/^In Documents matching seal \(0 folders, 1 file\): sealed-thing\.enc sealed file\.$/, 1, sub { return qa({ mode => 'list', path => 'Documents', q => 'seal' }); });
reads(qr/^In Projects \(0 folders, 1 file\): roof-plan\.txt file,/, 1, sub { return qa({ mode => 'list', path => '~/Projects' }); });
reads(qr/^Job job-queued-2; cloud sync; is inactive; for roof\.$/, 2, sub { return qa({ mode => 'job', id => 'job-queued-2' }); });
# edges
reads(qr/could not read that folders question/, 2, sub { return qa({ mode => 'teleport' }); });

foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_folders_answer($args);
	my $expect_refused = ($expect =~ /could not read that folders/)
		? 1 : 0;
	ok($expect_refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# the listing never opens a sealed file and never names a dotfile
{
	my $r = &subs::guide_folders_answer(qa({ mode => 'list', path => 'Documents' }));
	ok($r && $r->{'ok'}, 'the Documents listing answers');
	unlike($r->{'speech'} // '', qr/must not be spoken|hidden-testing/, 'sealed content and dotfile names stay out of the listing');
}

# an empty minion answers empty, never with a guess
{
	my @saved = @fake_jobs;
	my %saved_one = %one_info;
	@fake_jobs = ();
	@main::fake_jobs = ();
	%one_info = ();
	%main::one_info = ();
	my $r = &subs::guide_folders_answer(qa({ mode => 'queue' }));
	like($r->{'speech'} // '', qr/^Nothing is waiting in the archive queue\.$/, 'an empty queue says so');
	$r = &subs::guide_folders_answer(qa({ mode => 'counts' }));
	like($r->{'speech'} // '', qr/^0 jobs waiting \(0 active, 0 queued\); 0 in the recent list\.$/, 'empty counts say zero');
	$r = &subs::guide_folders_answer(qa({ mode => 'job', id => 'job-active-1' }));
	like($r->{'speech'} // '', qr/^No job matches that id\.$/, 'an empty minion has no such job');
	@fake_jobs = @saved;
	@main::fake_jobs = @saved;
	%one_info = %saved_one;
	%main::one_info = %saved_one;
}

# ------------------------------------------------------------ locked: the same modes, no data
my @locked_modes = (
	qa({ mode => 'status' }),
	qa({ mode => 'queue' }),
	qa({ mode => 'jobs' }),
	qa({ mode => 'job', id => 'job-active-1' }),
	qa({ mode => 'counts' }),
	qa({ mode => 'space', host => 'testingpeer' }),
	qa({ mode => 'list', path => 'Documents' }),
	qa({ mode => 'teleport' }),
);
foreach my $combo (
	[0, 0, 'unreachable and not revealed'],
	[1, 0, 'reachable but not revealed'],
	[0, 1, 'revealed but not reachable'],
) {
	my ($reach, $rev, $label) = @{$combo};
	$reachable = $reach;
	$revealed  = $rev;
	foreach my $args (@locked_modes) {
		my $mode = $args->{'mode'} || '(status)';
		my $r = &subs::guide_folders_answer($args);
		ok($r && $r->{'ok'}, "locked ($label) still answers ok for mode $mode");
		like($r->{'speech'} // '', qr/^Folders are locked\. Unlock them with your fingerprint first/, "locked ($label) names the fingerprint unlock for mode $mode");
		unlike($r->{'speech'} // '', qr/job-active-1|testing\.txt|testingpeer|Documents|free of|waiting \(2|sealed-thing/, "locked ($label) leaks no job, folder or space data for mode $mode");
	}
}
$reachable = 1;
$revealed  = 1;
{
	my $r = &subs::guide_folders_answer(qa({ mode => 'queue' }));
	like($r->{'speech'} // '', qr/^In the archive queue \(2 waiting\)/, 'revealed again, the queue answers with its data');
}

# ------------------------------------------------------------ commands: no staged folders write exists, nothing is written
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}
{
	require './perl/gb/10_voice_actions_comms.pl';
	require './perl/gb/11_voice_actions_system.pl';
	my @folders_actions = grep { ($_->{'app'} // '') eq 'folders' } @gb::app_actions;
	is(scalar @folders_actions, 3, 'exactly three folders app actions are declared');
	my %by_do = map { ($_->{'do'} // '') => $_ } @folders_actions;
	foreach my $do (qw(job queue space)) {
		ok($by_do{$do}, "the staged folders $do action is declared");
		is($by_do{$do}->{'kind'} // '', 'read', "the $do action is a read");
		ok(!length($by_do{$do}->{'confirm'} // ''), "the $do action stages no write confirmation");
		command("staged read $do");
	}
	foreach my $do (qw(create delete move rename copy archive cancel seal unseal)) {
		ok(!$by_do{$do}, "no staged folders $do action exists to invent a write from");
		command("no write action $do");
	}
}
{
	# command-shaped modes are refused by the read tool, and the fixture
	# tree is byte-identical afterwards (temp dir only, read-only domain).
	for my $mode (qw(create delete move rename seal)) {
		my $r = &subs::guide_folders_answer(qa({ mode => $mode, path => 'Documents' }));
		ok($r && !$r->{'ok'}, "the read tool refuses the command mode $mode");
		command("decline mode $mode");
	}
	ok(-f "$home_dir/Documents/testing.txt", 'the fixture file still exists after the command shapes');
	is(read_file("$home_dir/Documents/testing.txt"), "testing words\n", 'the fixture file is unchanged');
	ok(-d "$home_dir/Documents/Projects", 'the fixture folder still exists');
	command('filesystem unchanged');
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'folders_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds folders_query');
like($tool->{'desc'} // '', qr/fingerprint-gated/, 'its words name the fingerprint gate');
like($tool->{'desc'} // '', qr/sealing or unsealing a file stays with the Folders window/, 'its words name the sealing boundary');
like($tool->{'desc'} // '', qr/no staged folders write action/, 'its words say no folders write is staged');
like($tool->{'desc'} // '', qr/Gallery and music media stay their own tools/, 'its words name the gallery and music boundary');
like($tool->{'desc'} // '', qr/office documents stay office_query/, 'its words name the office boundary');
like($tool->{'desc'} // '', qr/never guesses a job id or a machine/, 'its words say it never guesses');
ok($tool && ($tool->{'args'} // {})->{'host'}, 'it takes a host');
ok($tool && ($tool->{'args'} // {})->{'path'}, 'it takes a path');
my ($fallback) = grep { ($_->{'name'} // '') eq 'folders_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 101, 'the registry now holds 101 tools');
is(eval { &subs::voice_verb_group('folders_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/folders_query'}, 'action_37746', 'the folders route names its action');
ok(defined &main::Manager::action_37746, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/folders_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'folders_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/folders_query => \{ path => '\/manager\/help\/folders_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?folders_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/folders_query');
$c->req->url->query({ mode => 'queue', timestamp => $now });
&main::Manager::action_37746($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/^In the archive queue \(2 waiting\)/, 'with the waiting queue');

$reachable = 1;
$revealed  = 0;
$c = $controller->('/manager/help/folders_query');
$c->req->url->query({ mode => 'queue', timestamp => $now });
&main::Manager::action_37746($c);
$body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller still answers ok while locked');
like($body->{'speech'} // '', qr/^Folders are locked\. Unlock them with your fingerprint/, 'with only the locked speech');
unlike($body->{'speech'} // '', qr/job-active-1|waiting \(2/, 'and no queue data through the route while locked');
$revealed = 1;

$c = $controller->('/manager/help/folders_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37746($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

diag('reads: ' . scalar(@reads) . ', locked pairs: ' . (scalar(@locked_modes) * 3) . ', commands: ' . scalar(@commands) . ', statements: ' . (scalar(@reads) + scalar(@locked_modes) * 3 + scalar(@commands)));
done_testing();

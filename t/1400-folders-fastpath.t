# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideFolders.pm
# covers:    the fast path for folders questions: spoken and typed
#           questions about a job by id, the waiting archive queue,
#           recent jobs, free space here or on a named machine, one home
#           folder's listing and a folders status settle without the
#           model in the watch funnel, the Guide's deterministic rule
#           and its learned fast path. The parser declines gallery and
#           music media shapes, file-sealing business, office documents,
#           mail/chat shapes and every command (there is no staged
#           folders write action). Locked behaviour is pinned: while the
#           private lock is shut the parser declines even plainly
#           folders-shaped questions, leaving the locked speech to the
#           tool when the model calls it (t/1399); revealed, the same
#           questions settle here. Neither parser claims the other's
#           shapes (embedded seam below, t/1394 stays green). Fixtures
#           are stubs and a temp home.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir tempfile);
use Mojo::SQLite;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';

my ($fh, $dbfile) = tempfile('jawnos-foldersfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

# fixture home (temp dir only) and the same stubbed sources as t/1399
my $home_dir = tempdir('jawnos-foldersfp-home-XXXXXX', TMPDIR => 1, CLEANUP => 1);
mkdir "$home_dir/Documents" or die $!;
mkdir "$home_dir/Documents/Projects" or die $!;
sub put_file {
	my ($path, $words) = @_;
	open(my $fh, '>', $path) or die "$path: $!";
	print $fh $words;
	close $fh;
}
put_file("$home_dir/Documents/testing.txt", "testing words\n");
put_file("$home_dir/Documents/roof-report.txt", "roof testing words\n");
put_file("$home_dir/testing-root.txt", "at home\n");
local *subs::home = sub {
	my ($p) = @_;
	$p = '~' unless defined $p && length $p;
	$p =~ s/^~/$home_dir/;
	return $p;
};

my $reachable = 1;
my $revealed  = 1;
local *subs::private_reachable_now = sub { $reachable };
local *subs::private_revealed      = sub { $revealed };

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
);
our %one_info = (
	'job-active-1' => { task => 'archive_transfer', state => 'active', args => [{ path => "$home_dir/Documents/testing.txt" }],
		notes => { progress => 'copying testing.txt 40%', archive => { state => 'copying' } }, result => {} },
);
{
	package FakeFoldersFpBackend;
	sub list_jobs { return { jobs => \@main::fake_jobs }; }
	package FakeFoldersFpJob;
	sub new { my ($class, $info) = @_; return bless { info => $info }, $class; }
	sub info { return $_[0]->{info}; }
	package FakeFoldersFpMinion;
	sub backend { return bless {}, 'FakeFoldersFpBackend'; }
	sub job { my ($self, $id) = @_; my $info = $main::one_info{$id}; return $info ? FakeFoldersFpJob->new($info) : undef; }
}
local *subs::minion_grabber = sub { return bless {}, 'FakeFoldersFpMinion'; };
local *subs::machine_name     = sub { 'thisbox' };
local *subs::machine_hostname = sub { 'thisbox.local' };
local *subs::cloud_sync_base_for = sub { '' };
local *subs::cloud_sync_free_space = sub {
	return { status => 'ok', free_bytes => 1073741824, total_bytes => 10737418240 };
};
local *subs::cloud_sync_space_rows = sub {
	return [
		{ hostname => 'testingpeer', free_bytes => 536870912, free_human => '', needed => 1048576, enough => 1 },
	];
};

# ------------------------------------------------------------ handled, spoken
my @folders_questions = (
	[ 'What is waiting in the archive queue?', qr/^In the archive queue \(2 waiting\)/ ],
	[ 'Show me the folders queue.', qr/^In the archive queue \(2 waiting\)/ ],
	[ 'What jobs are waiting?', qr/^In the archive queue \(2 waiting\)/ ],
	[ 'How is job job-active-1 going?', qr/^Job job-active-1; archive transfer; is copying/ ],
	[ 'List my recent jobs.', qr/^Jobs \(3 listed\)/ ],
	[ 'How many jobs are waiting in folders?', qr/^In the archive queue \(2 waiting\)/ ],
	[ 'How much free space is there?', qr/^This machine \(thisbox\) has .* free of / ],
	[ 'How much free space does testingpeer have?', qr/^testingpeer has / ],
	[ 'Free space on testingpeer.', qr/^testingpeer has / ],
	[ "What's in the Documents folder?", qr/^In Documents \(1 folder, 2 files\)/ ],
	[ 'List the files in Documents.', qr/^In Documents \(1 folder, 2 files\)/ ],
	[ 'Show my folders status.', qr/^Folders: 2 jobs waiting in the archive queue;/ ],
	[ 'What is happening with my folders?', qr/^Folders: 2 jobs waiting in the archive queue;/ ],
);
foreach my $case (@folders_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_folders_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'folders', "folders fast path handles: $text");
	like($r->{'speech'} // '', $expect, "folders fast path answers: $text");
}

# ------------------------------------------------------------ params, parsed
{
	my $p = &subs::_voice_funnel_folders_params('What is waiting in the archive queue?', {});
	is($p->{'mode'} // '', 'queue', 'the waiting queue settles queue mode');
	$p = &subs::_voice_funnel_folders_params('How is job job-active-1 going?', {});
	is($p->{'mode'} // '', 'job', 'a job by id settles job mode');
	is($p->{'id'} // '', 'job-active-1', 'for the named job id');
	$p = &subs::_voice_funnel_folders_params('How much free space does testingpeer have?', {});
	is($p->{'mode'} // '', 'space', 'named-machine space settles space mode');
	is($p->{'host'} // '', 'testingpeer', 'for the named machine');
	$p = &subs::_voice_funnel_folders_params('How much free space is there?', {});
	is($p->{'mode'} // '', 'space', 'unnamed space settles space mode');
	ok(!exists $p->{'host'}, 'with no host named');
	$p = &subs::_voice_funnel_folders_params("What's in the Documents folder?", {});
	is($p->{'mode'} // '', 'list', 'a folder listing settles list mode');
	is($p->{'path'} // '', 'documents', 'for the spoken folder (case settled by the domain read)');
	$p = &subs::_voice_funnel_folders_params('List my recent jobs.', {});
	is($p->{'mode'} // '', 'jobs', 'recent jobs settle jobs mode');
	$p = &subs::_voice_funnel_folders_params('Show my folders status.', {});
	is($p->{'mode'} // '', 'status', 'a folders status settles status mode');
}

# ------------------------------------------------------------ declines
foreach my $text (
	# gallery and music media shapes stay their own private tools
	'Show my latest photos.',
	'What photos are in the gallery?',
	'Show the pictures in my gallery.',
	'What music is playing?',
	'Show songs in my music folder.',
	'Play some music in the folders.',
	# file-sealing business stays with the Folders window
	'Seal the testing.txt file.',
	'Unseal my sealed file.',
	'Encrypt the Documents folder.',
	'Decrypt testing.txt please.',
	# office documents stay office_query's
	'Show my office documents.',
	'List my spreadsheets.',
	'What documents do I have?',
	# mail and chat shapes stay theirs
	'Search my chats for roof.',
	'What is in my inbox?',
	'Show my latest email.',
	# other panels
	'What is the weather?',
	'Show my notes.',
	# every command declines: no staged folders write action exists
	'Create a folder called testing.',
	'Delete the testing.txt file.',
	'Move testing.txt to Documents.',
	'Rename the Documents folder.',
	'Copy testing.txt to Projects.',
	'Archive the Documents folder.',
	'Cancel job job-active-1.',
	'Stop the archive job.',
	'Open the folders app.',
	'Please delete the Documents folder.',
	# no folders shape at all
	'What is happening?',
	'How much space do I have in my notes?',
) {
	my $params = eval { &subs::_voice_funnel_folders_params($text, { chip_id => $device }) };
	ok(!$params, "the folders fast path declines: $text");
	my $r = eval { &subs::voice_funnel_folders_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "the folders answer declines: $text");
}

# ------------------------------------------------------------ seam with the chat parser
{
	my $p = eval { &subs::_voice_funnel_chat_params('What is waiting in the archive queue?', {}) };
	ok(!$p, 'the chat parser declines the folders queue shape');
	$p = eval { &subs::_voice_funnel_folders_params('What did Testings send me by text?', {}) };
	ok(!$p, 'the folders parser declines the chat shape');
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('What is waiting in the archive queue?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'folders', 'the chain hands the queue question to folders');
}
{
	my $r = eval { &subs::voice_funnel_fast('How is job job-active-1 going?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'folders', 'the chain hands the job question to folders');
}
foreach my $text (
	'Show my latest photos.',
	'Delete the testing.txt file.',
	'Seal the testing.txt file.',
) {
	my $r = eval { &subs::voice_funnel_fast($text, { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'folders', "the chain leaves it alone: $text");
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is waiting in the archive queue?' }) };
	is($rule->{'action'} // '', 'folders_query', 'the Guide rule routes the queue question');
	is($rule->{'params'}->{'mode'} // '', 'queue', 'as the queue');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How much free space does testingpeer have?' }) };
	is($rule->{'action'} // '', 'folders_query', 'the Guide rule routes the space question');
	is($rule->{'params'}->{'host'} // '', 'testingpeer', 'for the named machine');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => "What's in the Documents folder?" }) };
	is($rule->{'action'} // '', 'folders_query', 'the Guide rule routes the listing question');
}
foreach my $text (
	'Show my latest photos.',
	'Delete the testing.txt file.',
	'Seal the testing.txt file.',
	'Create a folder called testing.',
	'Cancel job job-active-1.',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'folders_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path (extractor)
{
	my $p = eval { &subs::_guide_fast_params('folders_query', 'What is waiting in the archive queue?', {}) };
	is($p->{'mode'} // '', 'queue', 'the learned extractor settles the queue question');
	$p = eval { &subs::_guide_fast_params('folders_query', 'Delete the testing.txt file.', {}) };
	ok(!$p, 'the learned extractor declines a command');
}
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-folders-1', ?, 'act', 'what is waiting in the archive queue', 'In the archive queue (2 waiting).', 'folders_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-folders-2', ?, 'act', 'how much free space is there', 'This machine has space free.', 'folders_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What is waiting in the archive queue?' }) };
	is($fast->{'action'} // '', 'folders_query', 'a labelled queue turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'queue', 'with the mode the extractor settled');
}

# ------------------------------------------------------------ seam with the embedded parser
foreach my $text (
	'What is waiting in the archive queue?',
	'How is job job-active-1 going?',
	'How much free space is there?',
	"What's in the Documents folder?",
) {
	my $params = eval { &subs::_voice_funnel_embedded_params($text, { chip_id => $device }) };
	ok(!$params, "the embedded fast path declines the folders shape: $text");
}
foreach my $text (
	'What is the watch battery?',
	'Is the testing watch online?',
	'How many rooms does the deck show?',
) {
	my $params = eval { &subs::_voice_funnel_folders_params($text, { chip_id => $device }) };
	ok(!$params, "the folders fast path declines the embedded shape: $text");
}

# ------------------------------------------------------------ locked: the fast path declines to the tool/model
foreach my $combo (
	[0, 0, 'unreachable and not revealed'],
	[1, 0, 'reachable but not revealed'],
	[0, 1, 'revealed but not reachable'],
) {
	my ($reach, $rev, $label) = @{$combo};
	$reachable = $reach;
	$revealed  = $rev;
	foreach my $text (
		'What is waiting in the archive queue?',
		'How is job job-active-1 going?',
		'How much free space is there?',
		"What's in the Documents folder?",
		'Show my folders status.',
	) {
		my $params = eval { &subs::_voice_funnel_folders_params($text, { chip_id => $device }) };
		ok(!$params, "locked ($label) the parser declines: $text");
		my $r = eval { &subs::voice_funnel_folders_answer($text, { chip_id => $device }) };
		ok(!$r || !$r->{'handled'}, "locked ($label) the answer declines: $text");
	}
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is waiting in the archive queue?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'folders_query', "locked ($label) the Guide rule leaves the queue question to the tool/model");
	my $p = eval { &subs::_guide_fast_params('folders_query', 'What is waiting in the archive queue?', {}) };
	ok(!$p, "locked ($label) the learned extractor declines too");
	my $direct = &subs::guide_folders_answer({ mode => 'queue' });
	like($direct->{'speech'} // '', qr/^Folders are locked\. Unlock them with your fingerprint/, "locked ($label) the tool itself answers only the locked speech");
}
$reachable = 1;
$revealed  = 1;
{
	my $r = eval { &subs::voice_funnel_folders_answer('What is waiting in the archive queue?', { chip_id => $device }) };
	ok($r && $r->{'handled'}, 'revealed again, the fast path handles the queue question');
}

done_testing();

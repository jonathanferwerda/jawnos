# tests-for: lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Notes.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Routes/manager_misc11.pm qa/coding_night/run.pl qa/coding_night/lib/CodingNight.pm perl/help/topics_people.pl lib/JawnOS/Domain/AgentHost.pm
# covers:    a JawnOS note becomes a stable note-<uuid> IDE coding thread on the
#           nightly; the manager route enqueues it, the rail row appears, a
#           second night skips an in-flight run, and the run completes the note
#           only when it finishes cleanly.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
sub source { my ($rel) = @_; return read_file("$root/$rel"); }

require JawnOS::Domain::Coding;
require JawnOS::Domain::Notes;
require JawnOS::Domain::AgentHost;

my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
my $notes  = source('lib/JawnOS/Domain/Notes.pm');
my $loader = source('lib/JawnOS/Domain/Loader.pm');
my $ctr    = source('lib/JawnOS/Controller/manager_misc11.pm');
my $rts    = source('lib/JawnOS/Routes/manager_misc11.pm');
my $night  = source('qa/coding_night/run.pl');
my $help   = source('perl/help/topics_people.pl');

# ---- the manager bridge ----------------------------------------------------
like($rts, qr{\[37575, 'post', '/manager/coding/note', 'action_37575'\]},
	'the coding-note route is registered');
like($ctr, qr/sub action_37575\b/, 'the coding-note action exists');
like($ctr, qr/coding_note_thread/, 'the action turns the note into a thread');
like($ctr, qr/notes_status_effective/, 'a completed note is not run again');
like($coding, qr/sub coding_note_thread\b/, 'the thread helper lives with the coding run');
like($coding, qr/'note-' \. \$uuid/, 'the conversation is named from the note');
like($coding, qr/agent_registry_note\('coding'/, 'the rail row is made while the run is queued');
like($notes, qr/sub notes_status_set\b/, 'notes can be completed by the run');
like($loader, qr/notes_status_set/, 'the notes setter is in the domain map');
like($loader, qr/coding_note_thread/, 'the thread helper is in the domain map');

# ---- the nightly hands the note over --------------------------------------
like($night, qr/sub post_coding_note\b/, 'the nightly has a coding-note post');
like($night, qr{/manager/coding/note}, 'and calls that route');
like($night, qr/IDE thread/, 'the run prints the thread it made');
like($night, qr/'note_lane'/, 'the notes lane can be the IDE or the external agent');
like($night, qr/!\s*CodingNight::is_app_note\(\$note\)/, 'the Android app lane keeps its own path');

# ---- the helper itself ----------------------------------------------------
{
	my ($task, $conversation, $note, $registered) = ('', '', '', 0);
	local *subs::coding_run_current = sub { { run => 0, state => 'none' } };
	local *subs::coding_run_enqueue = sub {
		($task, $conversation, $note) = @_;
		return 42;
	};
	local *Manager::agent_registry_note = sub { $registered = 1; return {} };
	my $r = &subs::coding_note_thread('abc-123', "  Fix the note\n");
	is($r->{'ok'}, 1, 'a note becomes a thread');
	is($r->{'run'}, 42, 'the queued run is returned');
	is($r->{'conversation'}, 'note-abc-123', 'the thread name is stable');
	is($task, 'Fix the note', 'the task is the note words, trimmed');
	is($conversation, 'note-abc-123', 'the queue is keyed by the note');
	is($note, 'abc-123', 'the run carries the note id');
	ok($registered, 'the rail row is written before the run finishes');
}
{
	my $enqueued = 0;
	local *subs::coding_run_current = sub { { run => 7, state => 'active' } };
	local *subs::coding_run_enqueue = sub { $enqueued++; return 99 };
	my $r = &subs::coding_note_thread('busy-1', 'A note already running');
	is($r->{'skipped'}, 'running', 'an in-flight thread is not queued twice');
	is($r->{'run'}, 7, 'the running run is reported');
	is($enqueued, 0, 'and the queue is not touched');
}
{
	my $r = &subs::coding_note_thread('empty-1', "  \n ");
	is($r->{'ok'}, 0, 'an empty note is refused');
}

# ---- completing the note --------------------------------------------------
{
	my %seen;
	local *subs::rightNow = sub { 123 };
	local *subs::db_update = sub {
		my ($table, $set, $where) = @_;
		%seen = ( table => $table, %$set, %$where );
		return 1;
	};
	ok(&subs::notes_status_set('note-1', 'completed'), 'a valid status writes the note');
	is($seen{'table'}, 'notes', 'the notes table is written');
	is($seen{'status'}, 'completed', 'the status is completed');
	is($seen{'uuid'}, 'note-1', 'the right note is written');
	%seen = ();
	ok(!&subs::notes_status_set('note-1', 'not-a-status'), 'an unknown status is refused');
	ok(!%seen, 'and nothing is written');
}

# ---- the conversation's choices are shared by the house --------------------
{
	my %store = (
		'coding_model_conv'          => { all => 'deepseek-v4.1-flash', computer => 'old-model' },
		'coding_thinking_conv'       => { all => 'on' },
		'coding_thinking_level_conv' => { all => 'low' },
		'coding_folder_conv'         => { all => '/tmp' },
		'agent_host_conv'            => { all => 'dev' },
	);
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		my $dev = $a->{'device'} // 'computer';
		return $store{ $a->{'setting'} }{ $dev };
	};
	local *subs::agent_host_sig = sub { 'laptop' };
	local *subs::home = sub { my $p = $_[0]; $p =~ s{^~}{/home/tester}; return $p };

	my $c = &subs::coding_conversation_config('conv');
	is($c->{'model'}, 'deepseek-v4.1-flash', 'the house model wins over the old per-device row');
	is($c->{'thinking'}, 'on', 'the house thinking switch is read');
	is($c->{'thinking_level'}, 'low', 'the house level is read');
	is($c->{'host'}, 'dev', 'a laptop sends the conversation to the house host');
	is($c->{'folder'}, '/tmp', 'the house working folder is read');

	local *subs::agent_host_sig = sub { 'dev' };
	my $on_dev = &subs::coding_conversation_config('conv');
	is($on_dev->{'host'}, 'local', 'the host machine reads its own identity as local');

	delete $store{'coding_model_conv'}{'all'};
	my $old = &subs::coding_conversation_config('conv');
	is($old->{'model'}, 'old-model', 'the per-device row is the fallback before the house value');
}

# ---- the words on screen --------------------------------------------------
like($help, qr/coding thread in the IDE/, 'the Notes help says a JawnOS note becomes an IDE thread');
like($help, qr/nightly opens each open JawnOS note as an IDE coding thread/,
	'and names the nightly handoff');

done_testing();

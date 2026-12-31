#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/ClaimMessages.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm
# covers:    the claim board's message rules shared by the MCP server and the
#            Coding agent: priority matching (all targeted, emergency broadcast
#            to every other agent), the complete message suffix, per-agent delivered state,
#            the git common dir lookup and the Coding agent's run identity/note.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(write_file read_file);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/ClaimMessages.pm";
require JawnOS::Domain::Coding;

my $JSON = JSON::PP->new->utf8;

sub put_msg {
	my ($mdir, $id, $h) = @_;
	my %m = (%$h, id => $id);
	$m{'time'} = time() - 5 unless exists $m{'time'};
	write_file("$mdir/$id.json", $JSON->encode(\%m));
	return \%m;
}

# ---- priorities and matching ----------------------------------------------
is(subs::claim_message_priority({}), 'normal', 'a message without a priority is normal');
is(subs::claim_message_priority({ priority => 'high' }), 'high', 'high priority parsed');
is(subs::claim_message_priority({ priority => 'emergency' }), 'emergency', 'emergency priority parsed');
is(subs::claim_message_priority({ priority => 'urgent' }), 'normal', 'an unknown priority reads as normal');
ok(subs::claim_message_is_piggyback({ priority => 'high' }), 'high piggybacks');
ok(subs::claim_message_is_piggyback({ priority => 'emergency' }), 'emergency piggybacks');
ok(subs::claim_message_is_piggyback({ priority => 'normal' }), 'normal piggybacks');
ok(subs::claim_message_is_piggyback({}), 'a plain note piggybacks');

my $high = { priority => 'high', to => 'mcp:zed/aaa', from => 'mcp:zed/sender' };
ok(subs::claim_message_matches_agent($high, 'mcp:zed/aaa'), 'a high note matches its to agent');
ok(!subs::claim_message_matches_agent($high, 'mcp:zed/bbb'), 'and not another agent');
ok(!subs::claim_message_matches_agent($high, 'mcp:zed/sender'), 'nor its sender unless targeted');
my $task_high = { priority => 'high', to => 'some-task', to_agents => [ 'coding-agent/abc' ], from => 'x' };
ok(subs::claim_message_matches_agent($task_high, 'coding-agent/abc'),
	'a high note matches the to_agents resolved at send time');
my $em = { priority => 'emergency', to => 'all', from => 'mcp:zed/sender' };
ok(subs::claim_message_matches_agent($em, 'mcp:zed/aaa'), 'an emergency reaches every MCP agent');
ok(subs::claim_message_matches_agent($em, 'coding-agent/abc'), 'and every Coding agent');
ok(subs::claim_message_matches_agent($em, 'someone-else'), 'regardless of to');
ok(!subs::claim_message_matches_agent($em, 'mcp:zed/sender'), 'but not its own sender');

is(subs::claim_message_age_text(12), '12s', 'age in seconds');
is(subs::claim_message_age_text(125), '2m', 'age in minutes');
is(subs::claim_message_age_text(3 * 3600), '3h', 'age in hours');
is(subs::claim_message_age_text(3 * 86400), '3d', 'age in days');

# ---- the suffix -------------------------------------------------------------
my $high_suffix = subs::claim_message_suffix([
	{ id => '00000001', priority => 'high', from => 'mcp:zed/a', text => "hello\nthere", time => time() - 30 },
]);
like($high_suffix, qr/^\[claim board\] unread high-priority message:$/m, 'high header');
like($high_suffix, qr/#00000001 from mcp:zed\/a \(\d+s ago\): hello\nthere/, 'one entry carries id, sender, age and the complete multiline text');
unlike($high_suffix, qr/\[emergency\]/, 'a high note carries no emergency marker');
my $em_suffix = subs::claim_message_suffix([
	{ id => '00000002', priority => 'emergency', from => 'coding-agent/abc', text => 'stop now', time => time() },
]);
like($em_suffix, qr/^\[claim board\] EMERGENCY broadcast:$/m, 'emergency header');
like($em_suffix, qr/#00000002 \[emergency\] from coding-agent\/abc/, 'emergency line is marked');
my $both_suffix = subs::claim_message_suffix([
	{ id => '00000003', priority => 'high', from => 'a', text => 'one', time => time() },
	{ id => '00000004', priority => 'emergency', from => 'b', text => 'two', time => time() },
]);
like($both_suffix, qr/2 unread high-priority\/emergency messages:/, 'mixed notes get a mixed header');
like($both_suffix, qr/#00000004 \[emergency\]/, 'and only the emergency line carries the marker');
my $long_suffix = subs::claim_message_suffix([
	{ id => '00000005', priority => 'high', from => 'a', text => ('x' x 400), time => time() },
]);
like($long_suffix, qr/x{400}/, 'a long note is sent in full');
unlike($long_suffix, qr/x{320}\.\.\./, 'the old 320-character clipping is gone');
my $normal_suffix = subs::claim_message_suffix([
	{ id => '00000006', priority => 'normal', from => 'a', text => 'normal delivery', time => time() },
]);
like($normal_suffix, qr/\[claim board\] unread claim message:/, 'a normal note gets a message header');
like($normal_suffix, qr/normal delivery/, 'a normal note is included in the suffix');

# Piggyback only current notes: an old note is left for inbox and the newest
# few are shown with the rest counted.
my $now_pb = time();
my $old_note = { id => '00000010', priority => 'high', from => 'a', text => 'old news', time => $now_pb - 2 * 86400 };
is(subs::claim_message_suffix([$old_note]), '', 'an old note is not piggybacked');
my @many_notes = map {
	{ id => sprintf('000001%02d', $_), priority => 'high', from => 'a', text => "note $_", time => $now_pb - $_ * 60 }
} (1 .. 7);
my $many_suffix = subs::claim_message_suffix(\@many_notes);
like($many_suffix, qr/5 unread high-priority messages:/, 'only the newest five notes are headed');
like($many_suffix, qr/note 1/, 'the newest note is shown');
unlike($many_suffix, qr/note 6/, 'notes past the cap are hidden');
like($many_suffix, qr/\+2 older unread notes/, 'hidden notes are counted for inbox');
my ($kept_old, $hidden_old) = subs::claim_message_select([$old_note], { now => $now_pb });
is(scalar(@$kept_old), 0, 'select drops notes outside the age window');
is($hidden_old, 1, 'and counts them as hidden');
my ($kept_many, $hidden_many) = subs::claim_message_select(\@many_notes, { now => $now_pb });
is_deeply([ map { $_->{'id'} } @$kept_many ], [ map { sprintf('000001%02d', $_) } (1 .. 5) ],
	'select keeps the newest five in order');
is($hidden_many, 2, 'and counts the two older notes');
{
	local $ENV{'JAWNOS_CLAIM_MESSAGE_MAX_AGE'} = '0';
	like(subs::claim_message_suffix([$old_note]), qr/old news/, 'a zero max age turns the window off');
}

# ---- take, delivered state and per-agent isolation -------------------------
my $dir = tempdir(CLEANUP => 1);
my $mdir = "$dir/agent-claims/messages";
my $ddir = "$dir/agent-claims/delivered";
make_path($mdir);
put_msg($mdir, '00000001', { priority => 'normal', to => 'agent-a', from => 'agent-b', text => 'normal for a' });
put_msg($mdir, '00000002', { priority => 'high', to => 'agent-a', from => 'agent-b', text => 'high for a' });
put_msg($mdir, '00000003', { priority => 'high', to => 'agent-b', from => 'agent-a', text => 'high for b' });
put_msg($mdir, '00000004', { priority => 'emergency', to => 'all', from => 'agent-a', text => 'broadcast from a' });
put_msg($mdir, '00000005', { priority => 'emergency', to => 'all', from => 'agent-b', text => 'broadcast from b' });

my $take_a = subs::claim_message_take({
	messages_dir => $mdir, delivered_dir => $ddir, agent => 'agent-a', cache => {},
});
is_deeply([ sort map { $_->{'id'} } @$take_a ], [ '00000001', '00000002', '00000005' ],
	'agent-a gets its normal and high notes and the other agent broadcast, but not its own broadcast');
my $again_a = subs::claim_message_take({
	messages_dir => $mdir, delivered_dir => $ddir, agent => 'agent-a', cache => {},
});
is_deeply($again_a, [], 'the delivered state file stops a second delivery');
my $dpath = subs::claim_message_delivered_path($ddir, 'agent-a');
ok(-f $dpath, 'delivered state file is written per agent');
my $have = subs::claim_message_delivered_read($dpath);
is_deeply([ sort keys %$have ], [ '00000001', '00000002', '00000005' ], 'the delivered file records the ids');
my $take_b = subs::claim_message_take({
	messages_dir => $mdir, delivered_dir => $ddir, agent => 'agent-b', cache => {},
});
is_deeply([ sort map { $_->{'id'} } @$take_b ], [ '00000003', '00000004' ],
	'agent-b gets its own high note and a\'s broadcast, and not its own broadcast');
my $take_c = subs::claim_message_take({
	messages_dir => $mdir, delivered_dir => $ddir, agent => 'agent-c', cache => {},
});
is_deeply([ sort map { $_->{'id'} } @$take_c ], [ '00000004', '00000005' ],
	'an agent with no claim still receives both broadcasts');
my $cache = {};
my $first = subs::claim_message_unread({ messages_dir => $mdir, agent => 'agent-d', cache => $cache });
is(scalar(@$first), 2, 'claim_message_unread selects the broadcasts for a fresh agent');
ok(ref($cache->{'00000001'}) eq 'HASH' && $cache->{'00000001'}{'priority'} eq 'normal', 'a normal message is cached decoded for delivery');
ok(ref($cache->{'00000002'}) eq 'HASH' && $cache->{'00000002'}{'priority'} eq 'high', 'a piggyback message is cached decoded');
my $cached = subs::claim_message_unread({ messages_dir => $mdir, agent => 'agent-d', cache => $cache });
is(scalar(@$cached), 2, 'the cache keeps the same answer on the next scan');
my $legacy_raw = do { open(my $lfh, '<', "$mdir/00000004.json") or die $!; local $/; <$lfh> };
my $legacy = { '00000004' => 'H:' . $legacy_raw };
my $upgraded = subs::claim_message_unread({ messages_dir => $mdir, agent => 'agent-d', cache => $legacy });
is(scalar(@$upgraded), 2, 'a legacy raw cache entry still selects its note');
ok(ref($legacy->{'00000004'}) eq 'HASH', 'and is upgraded in place to the decoded hash');

# ---- the git common dir -----------------------------------------------------
my $nonrepo = tempdir(CLEANUP => 1);
is(subs::claim_message_common_dir($nonrepo), '', 'a non-repository folder has no common dir');
my $git = '';
for my $d (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $d;
	if (-x "$d/git") { $git = "$d/git"; last; }
}
SKIP: {
	skip 'git is required', 2 unless length $git;
	my $repo = tempdir(CLEANUP => 1);
	system($git, '-C', $repo, 'init', '-q') == 0 or die 'git init failed';
	is(subs::claim_message_common_dir($repo), abs_path("$repo/.git"), 'typical git checkout returns its .git');
	is(subs::claim_message_messages_dir("$repo/.git"), "$repo/.git/agent-claims/messages", 'messages dir is under the common dir');
}

# ---- the Coding agent's identity and note ----------------------------------
{
	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	is(subs::coding_claim_agent('abc123'), 'coding-agent/abc123', 'a Coding thread carries its privacy scope');
	is(subs::coding_claim_agent(''), 'coding-agent', 'without a scope it is the plain coding-agent');
	$ENV{'JAWNOS_AGENT'} = 'mcp:zed/outer';
	is(subs::coding_claim_agent('abc123'), 'mcp:zed/outer', 'an inherited JAWNOS_AGENT wins, as in child tools');
}
my $cdir = tempdir(CLEANUP => 1);
my $cmdir = "$cdir/agent-claims/messages";
make_path($cmdir);
put_msg($cmdir, '00000001', { priority => 'high', to => 'coding-agent/scope1', from => 'mcp:zed/zed', text => 'coding high note' });
put_msg($cmdir, '00000002', { priority => 'emergency', to => 'all', from => 'mcp:zed/zed', text => 'coding broadcast' });
put_msg($cmdir, '00000003', { priority => 'high', to => 'mcp:zed/zed', from => 'x', text => 'mcp only' });
my $cache2 = {};
my $note = subs::coding_claim_messages_note($cdir, 'coding-agent/scope1', $cache2);
like($note, qr/\[claim board\] 2 unread high-priority\/emergency messages:/, 'the Coding agent note carries its high and emergency notes');
like($note, qr/coding high note/, 'the targeted high text is present');
like($note, qr/\[emergency\].*coding broadcast/, 'the broadcast is marked');
unlike($note, qr/mcp only/, 'a note targeted at another agent is not included');
is(subs::coding_claim_messages_note($cdir, 'coding-agent/scope1', $cache2), '',
	'a second turn returns no note: the ids are marked delivered');
my $other = subs::coding_claim_messages_note($cdir, 'coding-agent/scope2', {});
like($other, qr/coding broadcast/, 'another Coding thread gets the broadcast');
unlike($other, qr/coding high note/, 'but not the targeted note');
is(subs::coding_claim_messages_note('', 'coding-agent/scope1', {}), '', 'no common dir gives no note');

done_testing;

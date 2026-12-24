# tests-for: lib/JawnOS/Sco/Status.pm lib/JawnOS/Stage/Facts.pm
# covers:    The gateway status file as a cheap read: a fresh in_call or a
#            pipe-mode line_up is active, a fresh idle/armed/waiting-without-line/
#            done is not, a stale file or one with no usable
#            `updated` is unknown with a named reason, a missing or malformed file
#            is unknown too, and the path can be pointed at a temp file with
#            `status_path` or JAWNOS_SCO_STATUS_FILE. The reader never writes the
#            file and never reaches pactl or the Mixer. The live status reader
#            asks JawnOS::Sco::Client for the gateway's status over its socket or
#            TCP, maps in_call and line_up to active, and answers unknown when
#            the gateway refuses or answers badly; Stage's call fact falls back
#            to that live read when the local file is missing or stale, while an
#            explicit call_active or live_status => 0 keeps the old behaviour.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);

use JawnOSTest;
use JawnOS::Sco::Status ();
use JawnOS::Sco::Client ();
use JawnOS::Stage::Facts ();

my $dir  = tempdir(CLEANUP => 1);
my $path = "$dir/sco.json";

sub write_status {
	my ($body) = @_;
	open(my $fh, '>', $path) or die "open $path: $!";
	print {$fh} $body;
	close $fh;
	return $path;
}

sub write_json {
	my ($data) = @_;
	return write_status(encode_json($data));
}

# ------------------------------------------------------ a fresh call is active
{
	my $at = time;
	write_json({ ok => 1, state => 'in_call', updated => $at });
	my $before = do { open(my $fh, '<', $path) or die $!; local $/; scalar <$fh> };
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	ok($status->{'ok'}, 'a fresh status file is a trustworthy answer');
	is($status->{'state'}, 'in_call', 'the state is carried');
	is($status->{'active'}, 1, 'in_call means a call is active');
	is($status->{'stale'}, 0, 'and the answer is not stale');
	is($status->{'updated'}, $at, 'the file timestamp is carried');
	ok(!exists $status->{'error'}, 'with no error to give');
	my $after = do { open(my $fh, '<', $path) or die $!; local $/; scalar <$fh> };
	is($after, $before, 'reading the status is read-only');
}

# ------------------------------------------------------ every other state is quiet
foreach my $state (qw(idle armed waiting starting done)) {
	write_json({ ok => 1, state => $state, updated => time });
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	ok($status->{'ok'}, "a fresh $state file is trustworthy");
	is($status->{'active'}, 0, "$state is not an active call");
	is($status->{'stale'}, 0, "and $state is fresh");
}

# Pipe mode reaches `line` before the state becomes in_call. The gateway
# publishes line_up so the caller's live streams still count as a call.
{
	write_json({ ok => 1, state => 'waiting', line_up => 1, updated => time });
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	is($status->{'active'}, 1, 'a waiting pipe-mode line is an active call');
	is($status->{'line_up'}, 1, 'and line_up is carried');
}

# ------------------------------------------------------ just inside the window
{
	write_json({ ok => 1, state => 'in_call', updated => time - 9 });
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	is($status->{'active'}, 1, 'a file inside the ten-second window is still trusted');
	is($status->{'stale'}, 0, 'and not stale');
}

# ------------------------------------------------------ an old file is unknown
{
	my $at = time - 60;
	write_json({ ok => 1, state => 'in_call', updated => $at });
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	ok(!$status->{'ok'}, 'an old status file is not trustworthy');
	ok(!defined $status->{'active'}, 'so the call is unknown, not claimed');
	is($status->{'stale'}, 1, 'the answer is marked stale');
	is($status->{'error'}, 'stale', 'and names freshness as the reason');
	is($status->{'state'}, 'in_call', 'the last state is kept for diagnosis');
	is($status->{'updated'}, $at, 'and the old timestamp');
}

# ------------------------------------------------------ a missing timestamp is unknown
{
	write_json({ ok => 1, state => 'idle' });
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	ok(!defined $status->{'active'}, 'a status with no updated time cannot answer');
	is($status->{'stale'}, 1, 'it is stale');
	is($status->{'error'}, 'stale', 'with freshness named');
	ok(!defined $status->{'updated'}, 'and no timestamp is invented');
}

# ------------------------------------------------------ missing file is unknown
{
	my $gone = "$dir/never-written.json";
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $gone });
	ok(!$status->{'ok'}, 'a missing status file is not an answer');
	ok(!defined $status->{'active'}, 'so the call is unknown');
	is($status->{'stale'}, 1, 'and marked stale');
	is($status->{'error'}, 'missing', 'with missing as the reason');
	is($status->{'state'}, '', 'and no state word');
	ok(!-e $gone, 'the reader does not create the file');
}

# ------------------------------------------------------ malformed file is unknown
{
	write_status('{"state": "in_call", "updated": nope');
	my $status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	ok(!$status->{'ok'}, 'a malformed status file is not an answer');
	ok(!defined $status->{'active'}, 'so the call is unknown');
	is($status->{'error'}, 'malformed', 'with malformed as the reason');

	write_status('null');
	$status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	is($status->{'error'}, 'malformed', 'a JSON null is malformed too');

	write_json({ ok => 1, updated => time });
	$status = JawnOS::Sco::Status::sco_status_read({ status_path => $path });
	is($status->{'error'}, 'malformed', 'a status with no state word is malformed');
}

# ------------------------------------------------------ the environment override
{
	write_json({ ok => 1, state => 'in_call', updated => time });
	local $ENV{'JAWNOS_SCO_STATUS_FILE'} = $path;
	my $status = JawnOS::Sco::Status::sco_status_read();
	is($status->{'active'}, 1, 'JAWNOS_SCO_STATUS_FILE points the reader at a temp file');

	# An explicit status_path wins over the environment.
	my $other = "$dir/other.json";
	open(my $fh, '>', $other) or die $!;
	print {$fh} encode_json({ ok => 1, state => 'idle', updated => time });
	close $fh;
	$status = JawnOS::Sco::Status::sco_status_read({ status_path => $other });
	is($status->{'active'}, 0, 'an explicit status_path wins over the environment');

	$status = JawnOS::Sco::Status::sco_status_read({ status_path => "$dir/none.json" });
	is($status->{'error'}, 'missing', 'an explicit missing path still fails open');
}

# ------------------------------------------------------ the live gateway read
{
	local *JawnOS::Sco::Client::call = sub {
		my ($self, $request) = @_;
		is($request->{'cmd'}, 'status', 'the live read asks the gateway for status');
		return { ok => 1, state => 'in_call', line_up => 0, since => 1700000000 };
	};
	my $status = JawnOS::Sco::Status::sco_status_live();
	ok($status->{'ok'}, 'a live gateway answer is trustworthy');
	is($status->{'state'}, 'in_call', 'the state is carried');
	is($status->{'active'}, 1, 'in_call is an active call');
	is($status->{'stale'}, 0, 'and the live answer is fresh');
	is($status->{'source'}, 'live', 'marked as the live source');
	is($status->{'since'}, 1700000000, 'and the state change time is carried');
	ok($status->{'updated'} >= time - 2, 'the answer is stamped with now');
}

{
	local *JawnOS::Sco::Client::call = sub {
		return { ok => 1, state => 'waiting', line_up => 1 };
	};
	my $status = JawnOS::Sco::Status::sco_status_live();
	is($status->{'active'}, 1, 'a pipe-mode line_up from the live gateway is active');
	is($status->{'line_up'}, 1, 'and line_up is carried');
}

{
	local *JawnOS::Sco::Client::call = sub {
		return { ok => 1, state => 'idle', line_up => 0 };
	};
	my $status = JawnOS::Sco::Status::sco_status_live();
	ok($status->{'ok'}, 'a live idle answer is trustworthy');
	is($status->{'active'}, 0, 'and idle is not a call');
}

{
	local *JawnOS::Sco::Client::call = sub {
		return { ok => 0, error => 'no gateway socket' };
	};
	my $status = JawnOS::Sco::Status::sco_status_live();
	ok(!$status->{'ok'}, 'an absent gateway is not an answer');
	ok(!defined $status->{'active'}, 'so the call is unknown');
	is($status->{'error'}, 'unreachable', 'with unreachable as the reason');
	is($status->{'detail'}, 'no gateway socket', 'and the gateway reason carried');
}

{
	local *JawnOS::Sco::Client::call = sub {
		return { ok => 1 };
	};
	my $status = JawnOS::Sco::Status::sco_status_live();
	ok(!$status->{'ok'}, 'a live answer with no state word is refused');
	is($status->{'error'}, 'malformed', 'as malformed');
	ok(!defined $status->{'active'}, 'leaving the call unknown');
}

{
	local *JawnOS::Sco::Client::call = sub {
		die "socket exploded\n";
	};
	my $status = JawnOS::Sco::Status::sco_status_live();
	ok(!$status->{'ok'}, 'a live read that dies is not an exception');
	is($status->{'error'}, 'unreachable', 'and is unknown, never a quiet house');
}

# ------------------------------------------------- the Stage call fact fallback
{
	my $live_calls = 0;
	local *subs::silence_active = sub { return 0 };
	local *subs::sound_house_level = sub { return 'sound' };
	local *subs::clock_rings_read = sub { return {} };
	local *Manager::padlock_global_locked = sub { return 0 };
	local *JawnOS::Sco::Status::sco_status_read = sub {
		return { ok => 0, state => '', active => undef, updated => undef, stale => 1, error => 'missing' };
	};
	local *JawnOS::Sco::Status::sco_status_live = sub {
		$live_calls++;
		return { ok => 1, state => 'in_call', line_up => 0, active => 1, updated => time, stale => 0, source => 'live' };
	};
	my $facts = JawnOS::Stage::Facts::stage_facts({}, {});
	is($facts->{'call_active'}, 1, 'the call fact falls back to the live gateway status');
	ok((grep { $_ eq 'call_active' } @{ $facts->{'probes'} }), 'and proves the fact through the live read');
	is($live_calls, 1, 'the live read was asked once');
}

{
	local *subs::silence_active = sub { return 0 };
	local *subs::sound_house_level = sub { return 'sound' };
	local *subs::clock_rings_read = sub { return {} };
	local *Manager::padlock_global_locked = sub { return 0 };
	local *JawnOS::Sco::Status::sco_status_read = sub {
		return { ok => 1, state => 'in_call', active => 1, updated => time, stale => 0 };
	};
	local *JawnOS::Sco::Status::sco_status_live = sub { die 'live should not be asked when the file answers' };
	my $facts = JawnOS::Stage::Facts::stage_facts({}, {});
	is($facts->{'call_active'}, 1, 'a fresh local file answers without the live read');
}

{
	my $live_calls = 0;
	local *subs::silence_active = sub { return 0 };
	local *subs::sound_house_level = sub { return 'sound' };
	local *subs::clock_rings_read = sub { return {} };
	local *Manager::padlock_global_locked = sub { return 0 };
	local *JawnOS::Sco::Status::sco_status_live = sub { $live_calls++; return { ok => 1, state => 'idle', line_up => 0, active => 0, updated => time, stale => 0 } };
	local *JawnOS::Sco::Status::sco_status_read = sub { return { ok => 0, active => undef, stale => 1, error => 'missing' } };
	my $facts = JawnOS::Stage::Facts::stage_facts({}, { call_active => 0 });
	is($facts->{'call_active'}, 0, 'an explicit call_active wins over the live read');
	is($live_calls, 0, 'and the live read is not asked');
}

{
	local *subs::silence_active = sub { return 0 };
	local *subs::sound_house_level = sub { return 'sound' };
	local *subs::clock_rings_read = sub { return {} };
	local *Manager::padlock_global_locked = sub { return 0 };
	local *JawnOS::Sco::Status::sco_status_live = sub { die 'live_status 0 should not ask the gateway' };
	local *JawnOS::Sco::Status::sco_status_read = sub { return { ok => 0, active => undef, stale => 1, error => 'missing' } };
	my $facts = JawnOS::Stage::Facts::stage_facts({}, { live_status => 0 });
	ok(!defined $facts->{'call_active'}, 'live_status 0 keeps the file-only call fact');
	ok((grep { $_ eq 'call_active' } @{ $facts->{'unknown'} }), 'and names the call fact unknown');
}

done_testing();

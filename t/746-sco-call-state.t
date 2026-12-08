# tests-for: lib/JawnOS/Sco/Status.pm
# covers:    The gateway status file as a cheap read: a fresh in_call or a
#            pipe-mode line_up is active, a fresh idle/armed/waiting-without-line/
#            done is not, a stale file or one with no usable
#            `updated` is unknown with a named reason, a missing or malformed file
#            is unknown too, and the path can be pointed at a temp file with
#            `status_path` or JAWNOS_SCO_STATUS_FILE. The reader never writes the
#            file and never reaches pactl or the Mixer.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);

use JawnOSTest;
use JawnOS::Sco::Status ();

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

done_testing();

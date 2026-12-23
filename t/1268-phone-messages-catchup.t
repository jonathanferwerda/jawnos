# tests-for: lib/JawnOS/Domain/Sync.pm
# covers:    SMS and MMS reads walk from the store cursor: every row newer than
#           the last read is filed, oldest first, the cursor advances to the
#           newest row and its provider id, and a store with no cursor seeds
#           from the newest mailbox row of that store so a first read catches up.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

subs::preload('sms_list_check');
subs::preload('mms_list_check');
subs::preload('controller_builder');

{ package FakeRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class; }
  sub hashes { return $_[0]->{'rows'}; }
  sub hash { return $_[0]->{'rows'}->[0]; }
}

my $now = 1_700_000_000_000;
my (%cursors, %seen_mail, %seen_mms, @mail_inserts, @mms_inserts, @calls, $seed_row, $seed_mms, $tickets_seed);
my $sms_bridge = [];
my $mms_bridge = [];

sub world {
	no warnings 'redefine';
	local $subs::device = 'mobile';
	local *subs::device_call = sub {
		my ($method, $args) = @_;
		push @calls, [ $method, $args || {} ];
		return { messages => $sms_bridge } if ($method // '') eq 'sms.list';
		return { messages => $mms_bridge } if ($method // '') eq 'mms.list';
		return {};
	};
	local *subs::setting_grabber = sub { return $cursors{ $_[0]->{'setting'} // '' } };
	local *subs::setting_setter = sub { $cursors{ $_[0]->{'setting'} // '' } = $_[0]->{'value'}; return 1 };
	local *subs::rightNow = sub { return $now };
	local *subs::epoch_or_span = sub { return $_[0] };
	local *subs::phone_number_app = sub { return 'phone' };
	local *subs::note_encrypter = sub { return 'SEALED:' . ($_[1] // ''); };
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::controller_builder = sub { return undef };
	local *subs::format_name = sub { return ucfirst(lc($_[0] // '')) };
	local *subs::unformat_name = sub { return lc($_[0] // '') };
	local *subs::ui = sub { return $_[0] };
	local *subs::manager_file_maker = sub { return 'Me' };
	local *subs::random_string_creator = sub { return 'uuid-' . (++$main::uuid_seq) };
	local *subs::mail_arrival = sub { return $_[0] };
	local *subs::voice_sms_read_aloud = sub { return 1 };
	local *subs::own_phone_number = sub { return 0 };
	local *subs::db_query = sub {
		my ($sql) = @_;
		return FakeRows->new([]) if ($sql // '') =~ /from appointments/;
		return FakeRows->new($tickets_seed ? [ $tickets_seed ] : []) if ($sql // '') =~ /from tickets/;
		return FakeRows->new($seed_row ? [ $seed_row ] : []) if ($sql // '') =~ /from mailbox/ && ($sql // '') =~ /max\(timestamp\)/ && ($sql // '') !~ /mms:/;
		return FakeRows->new($seed_mms ? [ $seed_mms ] : []) if ($sql // '') =~ /from mailbox/ && ($sql // '') =~ /mms:/;
		return FakeRows->new([]);
	};
	local *subs::db_select = sub {
		my ($table, undef, $where) = @_;
		$where ||= {};
		if (exists $where->{'message_id'}) {
			return FakeRows->new($seen_mms{ $where->{'message_id'} } ? [ { uuid => 'seen' } ] : []);
		}
		my $key = join "\x1f", ($where->{'phone'} // ''), ($where->{'timestamp'} // '');
		return FakeRows->new($seen_mail{$key} ? [ { uuid => 'seen' } ] : []);
	};
	local *subs::db_insert = sub {
		my ($table, $row) = @_;
		if ($table eq 'mailbox') {
			if ($row->{'message_id'}) {
				push @mms_inserts, $row;
				$seen_mms{ $row->{'message_id'} } = 1;
			}
			else {
				push @mail_inserts, $row;
				$seen_mail{ join("\x1f", $row->{'phone'} // '', $row->{'timestamp'} // '') } = 1;
			}
		}
		return 1;
	};
	local *Manager::appointment_writer = sub { return { uuid => 'appt' }; };
	my $sub = shift;
	$sub->();
}

# ---- SMS: a cursor walks every missed row, oldest first --------------------
{
	reset_state();
	$cursors{'sms_read_cursor'} = '{"t":1000,"id":5}';
	$sms_bridge = [
		{ id => 7, number => '5555550101', body => 'later', received => 3000, type => 'inbox' },
		{ id => 6, number => '5555550101', body => 'earlier', received => 2000, type => 'inbox' },
		{ id => 8, number => '5555550101', body => 'sent one', received => 2500, type => 'sent' },
	];
	my $out;
	world(sub { $out = subs::sms_list_check(); });
	my ($call) = grep { $_->[0] eq 'sms.list' } @calls;
	ok($call, 'the SMS store is read');
	is($call->[1]{'since'}, 1000, 'from the stored timestamp');
	is($call->[1]{'after_id'}, 5, 'with the stored row id');
	is($call->[1]{'limit'}, 200, 'asking for a page bigger than the newest ten');
	is(scalar @mail_inserts, 3, 'every missed row is filed');
	is_deeply([ map { $_->{'body'} } @mail_inserts ], [ 'SEALED:earlier', 'SEALED:sent one', 'SEALED:later' ],
		'rows are filed oldest first, not in the provider\'s newest-first order');
	is($mail_inserts[0]{'seen'}, 'no', 'an inbox text is filed unread');
	ok(!exists $mail_inserts[1]{'seen'}, 'a sent copy is not unread');
	is($mail_inserts[2]{'seen'}, 'no', 'the later inbox text is unread too');
	like($cursors{'sms_read_cursor'}, qr/"t":\s*3000/, 'the cursor moves to the newest row');
	like($cursors{'sms_read_cursor'}, qr/"id":\s*7/, 'and remembers its row id');
}

# ---- SMS: no cursor seeds from the newest filed row, so nothing is missed ---
{
	reset_state();
	$seed_row = { t => 5000 };
	$sms_bridge = [ { id => 9, number => '5555550101', body => 'missed', received => 6000, type => 'inbox' } ];
	world(sub { subs::sms_list_check(); });
	my ($call) = grep { $_->[0] eq 'sms.list' } @calls;
	is($call->[1]{'since'}, 5000, 'the first read after the upgrade starts at the newest filed message');
	is($call->[1]{'after_id'}, 0, 'with no id tie-break yet');
	is(scalar @mail_inserts, 1, 'the missed row is filed');
	like($cursors{'sms_read_cursor'}, qr/"t":\s*6000/, 'and the cursor moves on');
}

# ---- SMS: a fresh store with nothing filed starts at now -------------------
{
	reset_state();
	$sms_bridge = [];
	world(sub { subs::sms_list_check(); });
	my ($call) = grep { $_->[0] eq 'sms.list' } @calls;
	ok(!exists $call->[1]{'since'}, 'an empty store is read the old way once');
	like($cursors{'sms_read_cursor'}, qr/"t":\s*\Q$now\E/, 'and the cursor starts at now so old history is not imported');
}

# ---- MMS: the same cursor, one already filed row skipped -------------------
{
	reset_state();
	$cursors{'mms_read_cursor'} = '{"t":4000,"id":1}';
	$seen_mms{'mms:2'} = 1;
	$mms_bridge = [
		{ id => 4, thread => 3, received => 6000, number => '5555550101', body => 'newer', parts => [], recipients => [] },
		{ id => 2, thread => 3, received => 4500, number => '5555550101', body => 'old', parts => [], recipients => [] },
		{ id => 3, thread => 3, received => 5000, number => '5555550101', body => 'new', parts => [], recipients => [] },
	];
	world(sub { subs::mms_list_check(); });
	my ($call) = grep { $_->[0] eq 'mms.list' } @calls;
	is($call->[1]{'since'}, 4000, 'the MMS read starts at its stored cursor');
	is($call->[1]{'after_id'}, 1, 'with its row id');
	is(scalar @mms_inserts, 2, 'the unseen rows are filed, the already-seen one is not');
	is_deeply([ map { $_->{'message_id'} } @mms_inserts ], [ 'mms:3', 'mms:4' ], 'in date order');
	like($cursors{'mms_read_cursor'}, qr/"t":\s*6000/, 'the MMS cursor reaches the newest row');
	like($cursors{'mms_read_cursor'}, qr/"id":\s*4/, 'and its id');
}

# ---- SMS: a person who holds a ticket files on that thread ------------------
{
	reset_state();
	$tickets_seed = { uuid => 'ticket-1', name => 'Phone', app => 'phone' };
	$sms_bridge = [ { id => 10, number => '5555550101', body => 'hello', received => 7000, type => 'inbox' } ];
	world(sub { subs::sms_list_check(); });
	is(scalar @mail_inserts, 1, 'the text is filed once');
	is($mail_inserts[0]{'contact'}, 'ticket-1', 'on the person\'s open ticket thread');
	is($mail_inserts[0]{'seen'}, 'no', 'and starts unread');
}

my $sync_src = do { open(my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Sync.pm") or die $!; local $/; <$fh> };
like($sync_src, qr/phone_store_read\.lock/, 'the read takes one cross-worker lock so racing triggers cannot duplicate a row');
like($sync_src, qr/flock\(\$fh, LOCK_EX\)/, 'the lock waits for the other read to finish');

sub reset_state {
	%cursors = (); %seen_mail = (); %seen_mms = ();
	@mail_inserts = (); @mms_inserts = (); @calls = ();
	$seed_row = undef; $seed_mms = undef; $tickets_seed = undef;
	$sms_bridge = []; $mms_bridge = [];
}

done_testing();

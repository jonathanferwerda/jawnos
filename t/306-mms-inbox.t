# tests-for: lib/JawnOS/Domain/Sync.pm lib/JawnOS/Manager/Part31.pm perl/gb/01_state_and_defaults.pl perl/utility_jobs.pl
# covers:    an inbound MMS is filed once, with its text sealed and its media on the message

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use Mojo::JSON qw(decode_json);
use JawnOSTest;

subs::preload('mms_list_check');
subs::preload('mms_attachment_store');
subs::preload($_) for qw(manager_file_maker epoch_or_span phone_number_app format_name unformat_name ui setting_grabber setting_setter own_phone_number);
# Load the controller builder before the test stubs it: a lazy load inside the
# test's local scope would replace the stub for the second pass.
subs::preload('controller_builder');
require "$FindBin::Bin/../lib/JawnOS/Manager/Part31.pm";

{ package FakeRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class; }
  sub hashes { return $_[0]->{'rows'}; }
}

my $now = 1_700_000_000_000;
my (@inserts, @arrivals, @appointments, %seen, @stored, @device_calls, %cursors);
my $bridge = [ {
	id => 7, thread => 3, received => $now, number => '+1 (555) 123-4567',
	body => 'Hi there',
	parts => [ { name => 'pic.jpg', mime => 'image/jpeg', data => 'aGVsbG8=' } ],
} ];
{
	no warnings 'redefine';
	local $subs::device = 'mobile';
	local *subs::device_call = sub {
		my ($method, $args) = @_;
		push @device_calls, [ $method, $args || {} ];
		return { messages => $bridge } if ($method // '') eq 'mms.list';
		return {};
	};
	local *subs::setting_grabber = sub { return $cursors{ $_[0]->{'setting'} // '' } };
	local *subs::setting_setter = sub { $cursors{ $_[0]->{'setting'} // '' } = $_[0]->{'value'}; return 1 };
	local *subs::rightNow = sub { return $now };
	local *subs::epoch_or_span = sub { return $_[0] };
	local *subs::phone_number_app = sub { return 'phone' };
	local *subs::note_encrypter = sub { return 'SEALED:' . $_[1] };
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::controller_builder = sub { return undef };
	local *subs::format_name = sub { return 'Phone' };
	local *subs::unformat_name = sub { return 'phone' };
	local *subs::ui = sub { return $_[0] };
	local *subs::db_select = sub {
		my ($table, undef, $where) = @_;
		my $id = ref $where eq 'HASH' ? ($where->{'message_id'} || '') : '';
		return FakeRows->new($seen{$id} ? [ { uuid => 'already' } ] : []);
	};
	local *subs::db_insert = sub {
		my ($table, $row) = @_;
		push @inserts, $row;
		$seen{ $row->{'message_id'} } = 1 if $table eq 'mailbox';
		return 1;
	};
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::mail_arrival = sub { push @arrivals, $_[0]; return $_[0] };
	local *Manager::appointment_writer = sub { push @appointments, $_[1]; return { uuid => 'appt' } };
	local *Manager::mms_attachment_store = sub {
		my ($args) = @_;
		push @stored, $args;
		return { uuid => 'u1', f => '/tmp/pic.enc', src => '/file_open?file=/tmp/pic.enc', name => 'pic.jpg', mime => 'image/jpeg' };
	};

	my $first = subs::mms_list_check();
	like $first, qr/MMS from 5551234567/, 'the first pass reports the new message';
	is(scalar @inserts, 1, 'one mailbox row is written');
	my $row = $inserts[0];
	is $row->{'message_id'}, 'mms:7', 'the system id is the dedupe key';
	is $row->{'phone'}, '5551234567', 'the caller number is cleaned';
	is $row->{'body'}, 'SEALED:Hi there', 'the body is sealed at rest';
	is $row->{'status'}, 'inbox', 'the message is an inbox row';
	is $row->{'seen'}, 'no', 'and starts unread';
	my $atts = decode_json($row->{'attachments'});
	is scalar @{$atts}, 1, 'the media part rides the message';
	is $atts->[0]->{'f'}, '/tmp/pic.enc', 'the attachment names the sealed file';
	is $stored[0]->{'mime'}, 'image/jpeg', 'the part is stored with its mime type';
	is $arrivals[0]->{'attachments'}, $row->{'attachments'}, 'the arrival carries the same attachments';

	my $second = subs::mms_list_check();
	is $second, '', 'the second pass files nothing';
	is scalar @inserts, 1, 'the message is filed once';
	my @list_calls = grep { $_->[0] eq 'mms.list' } @device_calls;
	is scalar @list_calls, 2, 'two MMS store reads ran';
	ok(!exists $list_calls[0]->[1]->{'since'}, 'the first read starts from the newest ten');
	like($cursors{'mms_read_cursor'}, qr/"t":\s*\Q$now\E/, 'the cursor keeps the newest provider date');
	like($cursors{'mms_read_cursor'}, qr/"id":\s*7/, 'and its row id');
	is $list_calls[1][1]{'since'}, $now, 'the next read asks for rows since the cursor';
	is $list_calls[1][1]{'after_id'}, 7, 'and breaks the tie by row id';

	# A picture message sent through another app while JawnOS is not the default
	# sits in the provider's sent box; the bridge marks it outgoing and the row
	# files as the house's own copy, not an arrival.
	$bridge = [ {
		id => 8, thread => 3, received => $now + 5000, number => '+1 (555) 123-4567',
		type => 'sent', body => '',
		parts => [ { name => 'sent.jpg', mime => 'image/jpeg', data => 'aGVsbG8=' } ],
		recipients => [
			{ number => '+1 (555) 999-0000', type => 137 },
			{ number => '+1 (555) 123-4567', type => 151 },
		],
	} ];
	local *subs::manager_file_maker = sub { return 'Me' };
	my $sent_pass = subs::mms_list_check();
	like $sent_pass, qr/MMS to 5551234567/, 'the sent picture message is reported as outgoing';
	is scalar @inserts, 2, 'the sent picture files one mailbox row';
	my $sent = $inserts[1];
	is $sent->{'status'}, 'sent', 'the row is an outgoing message';
	ok !exists $sent->{'seen'}, 'an outgoing copy is not unread';
	is $sent->{'manager_file'}, 'Me', 'the house author signs it';
	is $sent->{'phone'}, '5551234567', 'it stays in the person\'s thread';
	is $sent->{'message_id'}, 'mms:8', 'the system id dedupes it like an arrival';
	is $sent->{'body'}, 'SEALED:Picture message', 'an empty picture body gets the same words';
	my $satts = decode_json($sent->{'attachments'});
	is scalar @{$satts}, 1, 'the sent picture rides the message';
	is scalar @arrivals, 1, 'a message sent elsewhere is not announced as new mail';
	is scalar @appointments, 2, 'an appointment records the sent picture too';
	like $appointments[-1]->{'notes'}, qr/SEALED:.*: Picture message$/,
		'and its note says the message was sent';
}

{
	my $tmp = tempdir(CLEANUP => 1);
	my $inserted;
	local *subs::setting_grabber = sub { return $tmp };
	local *subs::home = sub { return $_[0] };
	local *subs::path_name = sub { return 'phone' };
	local *subs::rightNow = sub { return $now };
	local *subs::random_string_creator = sub { return 'abc123' };
	local *subs::db_insert = sub { my ($table, $row) = @_; $inserted = $row; return 1 };
	local *subs::db_select = sub { return FakeRows->new([ { file => $inserted->{'file'} } ]) };
	local *subs::file_encrypter = sub { return 1 };
	my $entry = Manager::mms_attachment_store({ app => 'phone', name => 'pic.jpg', mime => 'image/jpeg', data => encode_base64('hello') });
	is ref($entry), 'HASH', 'a media part is stored';
	ok -e $entry->{'f'}, 'the part is written to disk';
	like $entry->{'src'}, qr{^/file_open[?]file=}, 'the entry carries a file_open URL';
	is $entry->{'mime'}, 'image/jpeg', 'the mime is kept';
}

my $part31 = do { open(my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Manager/Part31.pm") or die $!; local $/; <$fh> };
like $part31, qr/sub mms_attachment_store/, 'the attachment helper exists';
like $part31, qr/file_encrypter\(\{ app => \$app \}\)/, 'the part is sealed with the house key';
like $part31, qr/encoding.*base64|decode_base64/, 'the bridge bytes are decoded';

my $defaults = do { open(my $fh, '<', "$FindBin::Bin/../perl/gb/01_state_and_defaults.pl") or die $!; local $/; <$fh> };
unlike $defaults, qr/'mms'\s*=>/, 'the scheduled MMS poll is gone: the app pushes the check on receipt';

my $jobs = do { open(my $fh, '<', "$FindBin::Bin/../perl/utility_jobs.pl") or die $!; local $/; <$fh> };
unlike $jobs, qr/mms_list_check/, 'no scheduled job keeps a second MMS copy';

my $sync = do { open(my $fh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Sync.pm") or die $!; local $/; <$fh> };
like $sync, qr/sub mms_list_check/, 'the push path still files MMS';

done_testing();

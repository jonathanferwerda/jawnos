# tests-for: perl/gb/03_engines_and_tools.pl perl/gb/10_voice_actions_comms.pl lib/JawnOS/Routes/voice_music_extra.pm lib/JawnOS/Controller/voice_music_extra.pm lib/JawnOS/Controller/manager_mail.pm lib/JawnOS/Routes/manager_mail.pm lib/JawnOS/Controller/manager_phone.pm lib/JawnOS/Routes/manager_phone.pm lib/JawnOS/Manager/Part12.pm
# covers:    The communications actions voice was missing: mail send, search and a
#           spoken read of a letter, chat/sms send_text, the phone dial, the
#           spoken "who called" / missed calls and voicemail reads, and the
#           Music transport. Every entry names a route the server dispatches (or
#           the new music route module), a kind and method that agree, an
#           app-scoped help topic and a speech sub; the key actions carry the
#           exact parameters their controllers read. The mail read speaks a
#           fixture letter and refuses a body sealed to another key; the phone
#           reads speak fixture calls and one filed voicemail, never a real log.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);

require './perl/gb/03_engines_and_tools.pl';
my $base = scalar @gb::app_actions;
require './perl/gb/10_voice_actions_comms.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_mail.pm';
require 'JawnOS/Controller/manager_phone.pm';
require 'JawnOS/Manager/Part12.pm';
require 'JawnOS/Routes/voice_music_extra.pm';

my %mine_key = map { $_ => 1 } qw(email/send email/search email/read chat/send_text phone/dial phone/recent phone/voicemail music/transport);
my @mine = grep { $mine_key{ ($_->{'app'} // '') . '/' . ($_->{'do'} // '') } } @gb::app_actions;
ok(scalar @mine, 'the communications actions file declares entries');

# ------------------------------------------------------------ every entry
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
foreach my $e ( 'JawnOS::Routes::voice_music_extra'->routes ) {
	$route{ lc($e->[1]) . ' ' . $e->[2] } = $e->[3];
}
my %topic_app = map { (help::get($_->{'id'})->{'app'} // '') => 1 } help::catalogue();
my %seen;
foreach my $a ( @mine ) {
	my $label = $a->{'app'} . ' ' . $a->{'do'};
	ok(!$seen{$label}++, $label . ' is declared once');
	ok(defined $a->{'desc'} && length $a->{'desc'}, $label . ' has a description');
	my $key = lc($a->{'method'} // '') . ' ' . ($a->{'route'} // '');
	ok($route{$key}, $label . ' names a real route');
	like($a->{'kind'} // '', qr/^(?:read|write)$/, $label . ' has a known kind');
	is(lc($a->{'method'} // ''), ($a->{'kind'} // '') eq 'read' ? 'get' : 'post',
		$label . ' uses the method its kind requires');
	ok($topic_app{ $a->{'app'} }, $label . ' names an app with a help topic');
	ok(ref $a->{'speech'} eq 'CODE', $label . ' can speak its result');
	like($a->{'confirm'} // '', qr/\S/, $label . ' carries a confirmation')
		if ($a->{'kind'} // '') eq 'write';
	is(ref $a->{'params'}, 'HASH', $label . ' declares a parameter map');
	foreach my $p ( sort keys %{ $a->{'params'} || {} } ) {
		like($p, qr/^[a-z][a-z0-9_]*$/, $label . ' parameter name is a plain key');
	}
	my $said = eval { $a->{'speech'}->({}, {}) };
	ok(defined $said && length $said, $label . ' speaks a sentence from an empty answer');
}

# ------------------------------------------------------------ the families
my %by;
$by{ $_->{'app'} . '/' . $_->{'do'} } = $_ for @mine;

sub entry_is {
	my ($key, $kind, $method, $path, $name) = @_;
	my $a = $by{$key};
	ok($a, $name . ' is declared') or return;
	is($a->{'kind'}, $kind, $name . ' is a ' . $kind);
	is(lc($a->{'method'}), $method, $name . ' uses ' . uc($method));
	is($a->{'route'}, $path, $name . ' names ' . $path);
	is(ref $a->{'params'}, 'HASH', $name . ' declares parameters');
	return $a;
}

# Email: send a letter, and search the letters by their words. The existing
# email/count entry keeps the list route, so the read here is the search route.
my $send = entry_is('email/send', 'write', 'post', '/manager/mail/email/send', 'email send');
for my $p ( qw(from to subject body cc bcc) ) {
	ok($send->{'params'}->{$p}, 'email send declares ' . $p);
}
# `from` defaults to the first active mailbox account, so a spoken letter
# need only name who it is to and what it says.
for my $r ( qw(to subject body) ) {
	ok($send->{'required'}->{$r}, 'email send requires ' . $r);
}
my $search = entry_is('email/search', 'read', 'get', '/manager/mail/email/search', 'email search');
is_deeply([ sort keys %{ $search->{'params'} } ], [ 'folder', 'q' ], 'email search declares q and folder');
ok($search->{'required'}->{'q'}, 'email search requires q');

# The spoken read returns a letter's body, not a count or a set of matches.
my $read = entry_is('email/read', 'read', 'get', '/manager/mail/email/read_text', 'email read');
is_deeply([ sort keys %{ $read->{'params'} } ], [ 'folder', 'search', 'uuid', 'which' ],
	'email read declares which, uuid, search and folder');

# A throwaway database holds only the fixture rows, so no real letter is read.
# suds_grabber is fixed to the key the readable fixture was sealed with; the
# sealed fixture is sealed to a key this session does not hold.
{
	my $dbfile = "$JawnOSTest::SANDBOX/mail-read-unit.sqlite";
	unlink $dbfile if -e $dbfile;
	my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
	my $db = $sql->db;
	$db->query('create table mailbox (uuid text, timestamp text, server_time text, ost text, body text, status text, email text, from_email text, subject text, cc text, bcc text, seen text, starred text, thread text)');
	$db->query('create table settings (setting text, value text, timestamp text, id integer primary key, app text, server_time text, device text, browser_tab_id text, uuid text unique, ost text, subsetting text, seed text)');
	$db->query('create table security (level text, credential text, server_time text, timestamp text, database text, uuid text unique, ost text)');
	my @st = stat($dbfile);
	$gb::database_holder = {
		server_time => &subs::rightNow(), database => $dbfile,
		db => $db, dbh => $db->dbh, sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
	};
	subs::preload('suds_grabber');
	local *subs::suds_grabber = sub { return 'mail-read-fixture-key' };
	# session_suds prefers the worker's cached key; start clean so it resolves
	# through the fixture grabber above.
	local $gb::suds = undef;

	my $read_uuid = 'test-mail-read-fixture';
	&subs::db_insert('mailbox', {
		uuid => $read_uuid,
		timestamp => &subs::rightNow() - 60000,
		status => 'inbox',
		email => 'email_test@example.test',
		subject => &subs::note_encrypter('mail-read-fixture-key', 'Roof quote for email_test'),
		body => &subs::note_encrypter('mail-read-fixture-key', 'The roof quote is ready for review. Please call before noon.'),
		seen => 'yes',
	});
	&subs::db_insert('mailbox', {
		uuid => 'test-mail-read-sealed',
		timestamp => &subs::rightNow() - 120000,
		status => 'inbox',
		email => 'email_test@example.test',
		subject => &subs::note_encrypter('mail-read-fixture-key', 'Sealed letter'),
		body => &subs::note_encrypter('another-house-key', 'this must not be spoken'),
		seen => 'yes',
	});

	{
		package MailReadTestController;
		sub new {
			my ($class, %arg) = @_;
			my $session = delete $arg{'session'};
			return bless { param => \%arg, session => ($session || {}) }, $class;
		}
		sub param { return $_[0]->{'param'}->{$_[1]} }
		sub stash {
			my ($self, $key, $value) = @_;
			return $self->{'stash'}{$key} unless @_ > 2;
			$self->{'stash'}{$key} = $value;
			return $value;
		}
		sub session {
			my ($self, $key, $value) = @_;
			return $self->{'session'}{$key} unless @_ > 2;
			$self->{'session'}{$key} = $value;
			return $value;
		}
		sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
		sub render_to_string {
			my ($self, %args) = @_;
			$self->{'rendered_count'}++;
			return 'RENDERED:' . ($args{'messages'} ? scalar @{ $args{'messages'} } : 0);
		}
	}

	my $c1 = MailReadTestController->new(uuid => $read_uuid);
	main::Manager::action_31763($c1);
	my $got = $c1->{'rendered'};
	is($got->{'result'}, 'ok', 'the read route answers a readable letter');
	is($got->{'subject'}, 'Roof quote for email_test', 'the read route returns the subject');
	is($got->{'from'}, 'email_test@example.test', 'the read route returns the sender');
	like($got->{'body'}, qr/roof quote is ready/i, 'the read route returns the plain body');
	ok($got->{'when'}, 'the read route returns when the letter arrived');

	my $read_speech = $read->{'speech'}->($got, { folder => 'inbox' });
	like($read_speech, qr/Roof quote for email_test/, 'the read speech names the subject');
	like($read_speech, qr/email_test\@example\.test/, 'the read speech names the sender');
	like($read_speech, qr/roof quote is ready/i, 'the read speech speaks the body');
	like($read_speech, qr/^Your latest email is from/, 'the read speech calls it the latest email');

	my $c2 = MailReadTestController->new(uuid => 'test-mail-read-sealed');
	main::Manager::action_31763($c2);
	my $sealed = $c2->{'rendered'};
	ok($sealed->{'sealed'}, 'a body sealed to another key is reported sealed');
	is($sealed->{'body'}, '', 'the sealed body is not handed over');
	my $sealed_speech = $read->{'speech'}->($sealed, { uuid => 'test-mail-read-sealed' });
	like($sealed_speech, qr/sealed and I cannot read/, 'the read speech refuses the sealed body');
	unlike($sealed_speech, qr/this must not be spoken/, 'the sealed body is never spoken');

	my $c3 = MailReadTestController->new(search => 'roof quote');
	main::Manager::action_31763($c3);
	is($c3->{'rendered'}->{'uuid'}, $read_uuid, 'a search reads the matching letter');

	{
		local *Manager::email_folder_rows = sub {
			my ($folder) = @_;
			return [ grep { ($_->{'status'} // '') eq ($folder // '') } @{ &subs::db_query('select * from mailbox')->hashes } ];
		};
		my $c4 = MailReadTestController->new(folder => 'inbox');
		main::Manager::action_31763($c4);
		is($c4->{'rendered'}->{'uuid'}, $read_uuid, 'the default reads the newest letter in the folder');
	}

	my $c5 = MailReadTestController->new(uuid => 'no-such-letter');
	main::Manager::action_31763($c5);
	is($c5->{'rendered'}->{'result'}, 'none', 'a missing letter answers none');
	like($read->{'speech'}->($c5->{'rendered'}, {}), qr/could not find/, 'the read speech says it could not find the letter');

	# A session that never resolved the data key (a password bootstrap) may not
	# read a letter the house key would open: the route reads under the caller's
	# key, not suds_grabber().
	my $c6 = MailReadTestController->new(uuid => $read_uuid, session => { bootstrap => '1' });
	main::Manager::action_31763($c6);
	my $keyless = $c6->{'rendered'};
	is($keyless->{'result'}, 'sealed', 'a session without the key reports the letter sealed');
	ok($keyless->{'sealed'}, 'a session without the key sets the sealed flag');
	is($keyless->{'body'}, '', 'a session without the key gets no body');
	unlike($keyless->{'body'}, qr/roof quote is ready/i, 'the readable fixture body is not handed to a keyless session');
	my $keyless_speech = $read->{'speech'}->($keyless, { uuid => $read_uuid });
	like($keyless_speech, qr/sealed and I cannot read/, 'the read speech refuses it for a keyless session');
	unlike($keyless_speech, qr/roof quote is ready/i, 'the keyless speech never leaks the fixture body');
	unlike($keyless_speech, qr/Roof quote for email_test/, 'the keyless speech does not name the sealed subject');

	my $c7 = MailReadTestController->new(search => 'roof quote', session => { bootstrap => '1' });
	main::Manager::action_31763($c7);
	is($c7->{'rendered'}->{'result'}, 'none', 'a keyless search does not match a sealed body');

	# The on-screen reader is gated the same way: the thread renders for a session
	# holding the key, and a keyless session is answered sealed before it renders.
	my $c8 = MailReadTestController->new(uuid => $read_uuid);
	main::Manager::action_31513($c8);
	is($c8->{'rendered'}->{'html'}, 'RENDERED:1', 'the reader renders the thread for a session with the key');
	is($c8->{'stash'}->{'suds'}, 'mail-read-fixture-key', 'the reader passes the resolved session key to the template');
	# The template decrypts under the key the reader resolved; it never reaches
	# for the house key itself.
	my $template = do {
		open my $fh, '<', 'templates/mail/email.html.ep' or die $!;
		local $/; <$fh>;
	};
	unlike($template, qr/suds_grabber/, 'the email template does not call suds_grabber itself');
	like($template, qr/note_decrypter\(\s*\$suds/, 'the email template decrypts under the stashed key');
	my $c9 = MailReadTestController->new(uuid => $read_uuid, session => { bootstrap => '1' });
	main::Manager::action_31513($c9);
	is($c9->{'rendered'}->{'result'}, 'sealed', 'the reader answers sealed without the key');
	is($c9->{'rendered'}->{'html'}, '', 'the reader hands over no thread without the key');
	ok(!$c9->{'rendered_count'}, 'the reader does not render a thread without the key');
}

# Chat owns the SMS road.
my $text = entry_is('chat/send_text', 'write', 'post', '/manager/sms/message', 'chat send_text');
is_deeply([ sort keys %{ $text->{'params'} } ], [ 'digits', 'message', 'person' ], 'sms declares digits, person and message');
ok($text->{'required'}->{'message'}, 'sms requires the message');
unlike(($text->{'required'}->{'digits'} // ''), qr/\S/, 'sms does not require digits when a person is named');

# Phone dials a number or a person whose number the house knows.
my $dial = entry_is('phone/dial', 'write', 'post', '/manager/phone/dial', 'phone dial');
is_deeply([ sort keys %{ $dial->{'params'} } ], [ 'number', 'person' ], 'phone dial declares number and person');
ok(!($dial->{'required'}->{'number'}), 'phone dial does not require a number when a person is named');
like(($dial->{'params'}->{'person'} // ''), qr/person/i, 'phone dial offers a person name');

# Who called, and the calls nobody answered. The same rows the Phone app's
# Recent pane reads, bare; missed keeps only the cancelled appointments.
my $recent = entry_is('phone/recent', 'read', 'get', '/manager/phone/recent', 'phone recent');
is_deeply([ sort keys %{ $recent->{'params'} } ], [ 'missed' ], 'phone recent declares missed');
ok(!$recent->{'required'}->{'missed'}, 'phone recent does not require missed');

# The latest message the reception kept, with the Chat note beside it.
my $voicemail = entry_is('phone/voicemail', 'read', 'get', '/manager/phone/voicemail', 'phone voicemail');
is_deeply([ sort keys %{ $voicemail->{'params'} } ], [], 'phone voicemail takes no parameters');

# Music transport reaches the new route module.
my $music = entry_is('music/transport', 'write', 'post', '/manager/music/transport', 'music transport');
is_deeply([ sort keys %{ $music->{'params'} } ], [ 'action', 'delta', 'machine', 'percent', 'target', 'time', 'value' ], 'music transport declares action, percent, delta, time, machine, target and value');
ok($music->{'required'}->{'action'}, 'music transport requires the action');
ok(!$music->{'required'}{'percent'}, 'percent is only required for a seek');
ok(!$music->{'required'}{'delta'}, 'delta is only required for a relative seek');
ok(!$music->{'required'}{'time'}, 'time is only required for an absolute seek');
ok(!$music->{'required'}{'machine'}, 'machine is optional, so a local action stays local');
ok(!$music->{'required'}{'target'}, 'target is optional, so a local action stays local');

require 'JawnOS/Controller/voice_music_extra.pm';
ok(defined &main::Manager::action_99710, 'the music transport route has a handler');

# ------------------------------------------------------------ speech shapes
is($send->{'speech'}->('success'), 'The letter was sent.', 'email send speaks success');
like($send->{'speech'}->('no server'), qr/could not send.*no server/,
	'email send speaks a refusal');

like($search->{'speech'}->({ count => 3 }, { q => 'invoice' }), qr/3 matching letters/,
	'email search counts the matches');
like($search->{'speech'}->({ count => 1 }, { q => 'invoice' }), qr/1 matching letter\b/,
	'email search counts one match');
like($search->{'speech'}->({ count => 0 }, { q => 'zzz' }), qr/No letters match "zzz"/,
	'email search says nothing matched');

like($text->{'speech'}->('relay', { digits => '5551234' }), qr/sent a text to 5551234/,
	'sms send names the number');
like($text->{'speech'}->('none', { digits => '5551234' }), qr/could not send/,
	'sms send reports a failure');

like($dial->{'speech'}->({ ok => 1, number => '5551234' }), qr/Calling 5551234/,
	'phone dial names the number');

# A throwaway database holds only the fixture calls and one filed voicemail, so
# no real call log is read. The fixture caller is the sanctioned test number.
{
	my $dbfile = "$JawnOSTest::SANDBOX/phone-comms-unit.sqlite";
	unlink $dbfile if -e $dbfile;
	my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
	my $db = $sql->db;
	$db->query('create table appointments (app text, uuid text unique, timestamp integer, type text, subtype text, duration integer, account text, file text, data text, stop_seen text, stop_timestamp text, server_time text, ost text, app_uuid text, source text)');
	$db->query('create table mailbox (uuid text, timestamp integer, server_time integer, ost text, body text, status text, email text, phone text, from_email text, subject text, cc text, bcc text, seen text, starred text, thread text)');
	$db->query('create table settings (setting text, value text, timestamp text, id integer primary key, app text, server_time text, device text, browser_tab_id text, uuid text unique, ost text, subsetting text, seed text)');
	$db->query('create table security (level text, credential text, server_time text, timestamp text, database text, uuid text unique, ost text)');
	my @st = stat($dbfile);
	$gb::database_holder = {
		server_time => &subs::rightNow(), database => $dbfile,
		db => $db, dbh => $db->dbh, sql => $sql, pid => $$, dev => $st[0], ino => $st[1],
	};
	subs::preload('suds_grabber');
	local *subs::suds_grabber = sub { return 'phone-comms-fixture-key' };
	local *Manager::phone_blocked = sub { return [] };

	my $now = &subs::rightNow();
	my $caller = '5199188319';
	&subs::db_insert('appointments', {
		app => 'email_test', uuid => 'test-call-answered',
		timestamp => $now - 3600000, type => 'stop', subtype => 'phone',
		duration => 60000, account => $caller,
	});
	&subs::db_insert('appointments', {
		app => 'email_test', uuid => 'test-call-missed',
		timestamp => $now - 60000, type => 'cancel', subtype => 'phone',
		duration => 0, account => $caller,
	});
	my $note_uuid = 'test-voicemail-note';
	&subs::db_insert('mailbox', {
		uuid => $note_uuid, timestamp => $now - 120000, server_time => $now,
		body => &subs::note_encrypter('phone-comms-fixture-key', 'The roof quote is ready. Please call before noon.'),
		status => 'inbox', phone => $caller,
	});
	&subs::db_insert('appointments', {
		app => 'email_test', uuid => 'test-voicemail-call',
		timestamp => $now - 120000, type => 'stop', subtype => 'phone',
		duration => 30000, account => $caller,
		file => encode_json([{
			f => '/tmp/test-voicemail.wav', uuid => 'test-vm-file', type => 'audio',
			note_uuid => $note_uuid, server_time => $now,
		}]),
	});

	{
		package PhoneCommsTestController;
		sub new { my ($class, %param) = @_; return bless { param => \%param }, $class }
		sub param { return $_[0]->{'param'}->{$_[1]} }
		sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
	}

	my $c1 = PhoneCommsTestController->new();
	main::Manager::action_23202($c1);
	my $all = $c1->{'rendered'};
	is($all->{'result'}, 'ok', 'the recent route answers calls');
	is($all->{'count'}, 3, 'the recent route lists every unblocked call');
	is($all->{'calls'}[0]{'uuid'}, 'test-call-missed', 'the recent route is newest first');
	is($all->{'calls'}[0]{'missed'}, 1, 'a cancelled call reads as missed');
	is($all->{'calls'}[0]{'name'}, 'Email Test', 'the recent route names the caller');
	is($all->{'calls'}[0]{'number'}, $caller, 'the recent route carries the number');

	my $c2 = PhoneCommsTestController->new(missed => 'yes');
	main::Manager::action_23202($c2);
	my $missed = $c2->{'rendered'};
	is($missed->{'count'}, 1, 'missed keeps only the calls nobody answered');
	is($missed->{'calls'}[0]{'uuid'}, 'test-call-missed', 'the missed call is the cancelled one');

	my $recent_speech = $recent->{'speech'}->($all, {});
	like($recent_speech, qr/Email Test/, 'the recent speech names the fixture caller');
	like($recent_speech, qr/at \d{4}-\d{2}-\d{2} at \d{1,2}:\d{2} (?:am|pm)/,
		'the recent speech says when the call came');
	like($recent->{'speech'}->($missed, { missed => 'yes' }), qr/one missed call/i,
		'the missed speech counts the missed call');
	like($recent->{'speech'}->({ result => 'ok', count => 0, calls => [] }, {}), qr/no recent calls/,
		'the recent speech says when there is nothing');

	my $c3 = PhoneCommsTestController->new();
	main::Manager::action_23203($c3);
	my $vm = $c3->{'rendered'};
	is($vm->{'result'}, 'ok', 'the voicemail route answers a filed message');
	is($vm->{'name'}, 'Email Test', 'the voicemail route names the caller');
	is($vm->{'number'}, $caller, 'the voicemail route carries the number');
	like($vm->{'transcript'}, qr/roof quote is ready/i, 'the voicemail route returns the transcript');
	my $vm_speech = $voicemail->{'speech'}->($vm, {});
	like($vm_speech, qr/Email Test/, 'the voicemail speech names the caller');
	like($vm_speech, qr/It says:.*roof quote is ready/i, 'the voicemail speech reads the transcript');

	# A transcript sealed to another key is reported, never spoken.
	&subs::db_query('delete from appointments where uuid = ?', 'test-voicemail-call');
	&subs::db_insert('mailbox', {
		uuid => 'test-voicemail-sealed', timestamp => $now - 300000, server_time => $now,
		body => &subs::note_encrypter('another-house-key', 'this must not be spoken'),
		status => 'inbox', phone => $caller,
	});
	&subs::db_insert('appointments', {
		app => 'email_test', uuid => 'test-voicemail-sealed-call',
		timestamp => $now - 300000, type => 'stop', subtype => 'phone',
		duration => 15000, account => $caller,
		file => encode_json([{
			f => '/tmp/test-voicemail-sealed.wav', uuid => 'test-vm-sealed-file', type => 'audio',
			note_uuid => 'test-voicemail-sealed', server_time => $now,
		}]),
	});
	my $c4 = PhoneCommsTestController->new();
	main::Manager::action_23203($c4);
	my $sealed = $c4->{'rendered'};
	is($sealed->{'sealed'}, 1, 'a body sealed to another key is reported sealed');
	is($sealed->{'transcript'}, '', 'the sealed body is not handed over');
	my $sealed_speech = $voicemail->{'speech'}->($sealed, {});
	like($sealed_speech, qr/sealed and I cannot read/, 'the voicemail speech refuses the sealed body');
	unlike($sealed_speech, qr/this must not be spoken/, 'the sealed body is never spoken');

	&subs::db_query('delete from appointments where uuid = ?', 'test-voicemail-sealed-call');
	my $c5 = PhoneCommsTestController->new();
	main::Manager::action_23203($c5);
	is($c5->{'rendered'}{'result'}, 'none', 'nothing filed answers none');
	like($voicemail->{'speech'}->($c5->{'rendered'}, {}), qr/no voicemail/,
		'the voicemail speech says there is none');
}

like($music->{'speech'}->({ action => 'pause' }), qr/Paused/, 'music transport speaks pause');
like($music->{'speech'}->({ action => 'prev' }), qr/back a track/, 'music transport speaks previous');

done_testing();

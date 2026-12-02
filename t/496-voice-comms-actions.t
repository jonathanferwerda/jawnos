# tests-for: perl/gb/03_engines_and_tools.pl perl/gb/10_voice_actions_comms.pl lib/JawnOS/Routes/voice_music_extra.pm lib/JawnOS/Controller/voice_music_extra.pm lib/JawnOS/Controller/manager_mail.pm lib/JawnOS/Routes/manager_mail.pm
# covers:    The communications actions voice was missing: mail send, search and a
#           spoken read of a letter, chat/sms send_text, the phone dial and the
#           Music transport. Every entry names a route the server dispatches (or
#           the new music route module), a kind and method that agree, an
#           app-scoped help topic and a speech sub; the key actions carry the
#           exact parameters their controllers read. The mail read speaks a
#           fixture letter and refuses a body sealed to another key.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojo::SQLite;

require './perl/gb/03_engines_and_tools.pl';
my $base = scalar @gb::app_actions;
require './perl/gb/10_voice_actions_comms.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_mail.pm';
require 'JawnOS/Routes/voice_music_extra.pm';

my %mine_key = map { $_ => 1 } qw(email/send email/search email/read chat/send_text phone/dial music/transport);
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
		sub new { my ($class, %param) = @_; return bless { param => \%param }, $class }
		sub param { return $_[0]->{'param'}->{$_[1]} }
		sub render { my ($self, %args) = @_; $self->{'rendered'} = $args{'json'}; return 1 }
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

# Music transport reaches the new route module.
my $music = entry_is('music/transport', 'write', 'post', '/manager/music/transport', 'music transport');
is_deeply([ sort keys %{ $music->{'params'} } ], [ 'action' ], 'music transport declares action');
ok($music->{'required'}->{'action'}, 'music transport requires the action');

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

like($music->{'speech'}->({ action => 'pause' }), qr/Paused/, 'music transport speaks pause');
like($music->{'speech'}->({ action => 'prev' }), qr/back a track/, 'music transport speaks previous');

done_testing();

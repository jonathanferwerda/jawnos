# tests-for: lib/JawnOS/Domain/Web.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part25.pm lib/JawnOS/Controller/manager_misc10.pm lib/JawnOS/Routes/manager_misc10.pm templates/apps/chat.html.ep templates/mail/chat_sections.html.ep public/js/manager/chat.js public/js/manager/chat/04_assign.js public/css/chat.css perl/help/topics_mail.pl docs/roadmap-handoff.md
# covers:    an sms/mms from a number the house has not named can be given to a
#            person: the bare-number app's messages, appointments and phone row
#            move to them, the chat reloads, private or already-owned targets are
#            refused, and the phone's address-book sync makes the same assignment
#            when a contact naming an existing conversation arrives. The chat's
#            header names the number once, carries the add button, and searches
#            only non-private people.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file);
use Mojo::SQLite;
use JawnOSTest;

my $root = root();
sub source { return read_file("$root/$_[0]"); }

subs::preload($_) for qw(phone_number_assign contact_phone_add);
subs::preload('telephone_contacts_check');

# A throwaway database keeps the assignment off the live house.
my $dir = tempdir(CLEANUP => 1);
my $dbfile = "$dir/test.db";
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table appointments (app text, type text, timestamp text, uuid text, '
	. 'server_time text, account text, project text, manufacturer text, app_uuid text, source text, ost text)');
$db->query('create table mailbox (uuid text, phone text, contact text, manager_file text, '
	. 'status text, server_time text, app text, ost text)');
$db->query('create table tickets (uuid text, name text, app text, server_time text, ost text)');
$db->query('create table cache (uuid text, app text, context text, device text, timestamp text, server_time text, data text, ost text)');
$db->query('create table sync_log (id integer primary key autoincrement, server_time text, signatorial text, tbl text, app text, uuid text, scope text, additional text, ost text)');
$db->query('create table remote_machines (uuid text, signatorial text, deletions text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(), database => $dbfile,
	db => $db, dbh => $db->dbh, sql => $sql,
	pid => $$, dev => $st[0], ino => $st[1],
};

my $now = &subs::rightNow();
my $dev = &subs::device_setter();
my $seq = 0;
sub setting_row {
	my ($app, $setting, $value) = @_;
	&subs::db_insert('settings', {
		uuid => 's' . (++$seq), app => $app, setting => $setting, value => $value,
		device => $dev, timestamp => $now, server_time => $now,
	});
}

setting_row('alice', 'uuid', 'u-alice');
setting_row('alice', 'pos', 'person');
setting_row('bob', 'uuid', 'u-bob');
setting_row('bob', 'pos', 'person');
setting_row('bob', 'phone', '777');
setting_row('private_person', 'uuid', 'u-private');
setting_row('private_person', 'pos', 'person');
setting_row('5551234', 'phone', '5551234');
setting_row('888', 'phone', '888');
setting_row('dana', 'uuid', 'u-dana');
setting_row('dana', 'pos', 'person');
setting_row('dana', 'phone', '3334445555');
setting_row('3334445555', 'phone', '3334445555');

&subs::db_insert('tickets', { uuid => 't-alice', name => 'Alice', app => 'alice', server_time => $now });

&subs::db_insert('mailbox', { uuid => 'm1', phone => '5551234', contact => undef, manager_file => '5551234', status => 'inbox', server_time => $now });
&subs::db_insert('mailbox', { uuid => 'm2', phone => '5551234', contact => undef, manager_file => 'Me', status => 'sent', server_time => $now });
&subs::db_insert('mailbox', { uuid => 'm3', phone => '15551234', contact => undef, manager_file => '5551234', status => 'inbox', server_time => $now });
&subs::db_insert('mailbox', { uuid => 'm4', phone => '0000000000', contact => undef, manager_file => '5551234', status => 'inbox', server_time => $now });
&subs::db_insert('mailbox', { uuid => 'm5', phone => '888', contact => undef, manager_file => '888', status => 'inbox', server_time => $now });

&subs::db_insert('appointments', { app => '5551234', type => 'sms', timestamp => '1', uuid => 'ap1', server_time => $now });
&subs::db_insert('appointments', { app => 'alice', type => 'sms', timestamp => '2', uuid => 'ap2', server_time => $now });
&subs::db_insert('appointments', { app => '888', type => 'sms', timestamp => '3', uuid => 'ap3', server_time => $now });
&subs::db_insert('appointments', { app => '3334445555', type => 'sms', timestamp => '4', uuid => 'ap4', server_time => $now });

my @sent;
no warnings 'redefine';
local *Websocket::console_command = sub { return { cmd => $_[0], args => [ @_[1 .. $#_] ] }; };
local *Websocket::send = sub { push @sent, [@_]; return 1; };
local *subs::app_private_now = sub { return ($_[0] // '') eq 'private_person' ? 1 : 0; };

# --- assigning a stranger's number to a person --------------------------------
my $res = subs::phone_number_assign('(555) 123-4', 'alice');
ok($res->{'ok'}, 'assigning the number to Alice answers ok');
is($res->{'app'}, 'alice', 'the target person is named');
is($res->{'ticket_uuid'}, 't-alice', 'their ticket is found');
is($res->{'phone'}, '5551234', 'the number is kept as bare digits');
ok($res->{'added'}, 'Alice gained the line');

my $alice_phone = &subs::db_query("select value from settings where app = ? and setting = ?", 'alice', 'phone')->hash;
is($alice_phone->{'value'}, '5551234', 'the line is stored on the person');
my $stranger_rows = &subs::db_query("select 1 from settings where app = ?", '5551234')->hashes;
is(scalar @{$stranger_rows}, 0, 'the bare-number app is gone');

my $m1 = &subs::db_query("select * from mailbox where uuid = ?", 'm1')->hash;
is($m1->{'manager_file'}, 'Alice', 'an incoming message wears the person\'s name');
is($m1->{'contact'}, 't-alice', 'and files on their ticket');
my $m2 = &subs::db_query("select * from mailbox where uuid = ?", 'm2')->hash;
is($m2->{'manager_file'}, 'Me', 'a sent message keeps the house\'s name');
is($m2->{'contact'}, 't-alice', 'and joins the same thread');
my $m3 = &subs::db_query("select * from mailbox where uuid = ?", 'm3')->hash;
is($m3->{'manager_file'}, 'Alice', 'a leading country code is reassigned too');
is($m3->{'contact'}, 't-alice', 'and its contact follows');
my $m4 = &subs::db_query("select * from mailbox where uuid = ?", 'm4')->hash;
is($m4->{'manager_file'}, '5551234', 'another number\'s message is untouched');
is($m4->{'contact'}, undef, 'and stays unassigned');

my $appt_digits = &subs::db_query("select count(*) as n from appointments where app = ?", '5551234')->hash;
my $appt_alice  = &subs::db_query("select count(*) as n from appointments where app = ?", 'alice')->hash;
is($appt_digits->{'n'}, 0, 'the sms appointments left the bare-number app');
is($appt_alice->{'n'}, 2, 'and joined the person\'s history');
my $ap1 = &subs::db_query("select app from appointments where uuid = ?", 'ap1')->hash;
is($ap1->{'app'}, 'alice', 'the moved appointment names the person');

is(scalar @sent, 1, 'the open chat is told to reload');
is($sent[0][1]{'console'}{'cmd'}, 'chatReload', 'through the chatReload command');

# Running it again is the same assignment, not a second move.
my $again = subs::phone_number_assign('5551234', 'alice');
ok($again->{'ok'}, 'repeating the assignment is safe');
is($again->{'added'}, 0, 'no second line is written');
is($again->{'mail'}, 0, 'no mailbox row is rewritten');
is($again->{'appointments'}, 0, 'and no appointment moves');

# --- refusals ----------------------------------------------------------------
my $private = subs::phone_number_assign('5551234', 'private_person');
is($private->{'error'}, 'private', 'a private person is not a public assignment target');
my $owned = subs::phone_number_assign('777', 'alice');
is($owned->{'error'}, 'already assigned', 'a number another named person holds is refused');
is($owned->{'app'}, 'bob', 'and the owner is named');
is(subs::phone_number_assign('', 'alice')->{'error'}, 'no number', 'a missing number is refused');
is(subs::phone_number_assign('5551234', 'nobody_here')->{'error'}, 'no such person', 'an unknown person is refused');

# --- the phone's own address book holds the person too -----------------------
{
	my @saved;
	local $subs::device = 'mobile';
	local *subs::device_call = sub {
		my ($method, $args) = @_;
		push @saved, [ $method, $args ];
		return { ok => 1, action => 'created' };
	};
	setting_row('6661234', 'phone', '6661234');
	&subs::db_insert('mailbox', { uuid => 'm6', phone => '6661234', contact => undef, manager_file => '6661234', status => 'inbox', server_time => $now });
	my $r = subs::phone_number_assign('6661234', 'alice');
	ok($r->{'ok'}, 'assigning while the manager runs on the phone answers ok');
	is($r->{'contact'}, 'created', 'the address-book write is reported');
	is(scalar @saved, 1, 'one contact.save call reaches the phone bridge');
	is($saved[0][0], 'contact.save', 'through the contact.save method');
	is($saved[0][1]{'name'}, 'Alice', 'with the person\'s name');
	is($saved[0][1]{'number'}, '6661234', 'and the assigned number');
}

# --- address-book sync makes the same assignment ------------------------------
my @contact_saves;
my %extra_contacts;
local *subs::device_call = sub {
	my ($method, $args) = @_;
	if (($method // '') eq 'contact.save') {
		push @contact_saves, { %{ $args || {} } };
		my $number = $args->{'number'} // '';
		$extra_contacts{$number} = $args->{'name'} // '' if length $number;
		return { ok => 1, action => 'created' };
	}
	my @rows = (
		{ name => 'Carol', number => '888' },
		{ name => 'Alice', number => '5559999' },
	);
	push @rows, map { { name => $extra_contacts{$_}, number => $_ } } sort keys %extra_contacts;
	return { contacts => \@rows };
};
local *subs::setting_initializer = sub {
	my ($name, $ts) = @_;
	&subs::setting_setter({ app => $name, setting => 'uuid', value => 'u-' . $name, timestamp => $ts, server_time => $ts });
	return { app => $name };
};
local *Manager::people_link_sync = sub { return 1; };
local $subs::device = 'mobile';
my $n = subs::telephone_contacts_check();
cmp_ok($n, '>=', 2, 'the address-book sync counts the contact and the reassignment');

my $carol_phone = &subs::db_query("select value from settings where app = ? and setting = ?", 'carol', 'phone')->hash;
is($carol_phone->{'value'}, '888', 'Carol is minted as a person with her number');
my $carol_pos = &subs::db_query("select value from settings where app = ? and setting = ?", 'carol', 'pos')->hash;
is($carol_pos->{'value'}, 'person', 'as a person construct');
my $carol_rows = &subs::db_query("select 1 from settings where app = ?", '888')->hashes;
is(scalar @{$carol_rows}, 0, 'the stranger\'s bare-number app is gone');
my $m5 = &subs::db_query("select * from mailbox where uuid = ?", 'm5')->hash;
is($m5->{'manager_file'}, 'Carol', 'the message sent from that number is reassigned');
ok(!length($m5->{'contact'} // ''), 'with no ticket of Carol\'s to bind it to');
my $ap3 = &subs::db_query("select app from appointments where uuid = ?", 'ap3')->hash;
is($ap3->{'app'}, 'carol', 'and its appointment names Carol');

my $alice_phones = &subs::settings_grabber({ app => 'alice', settings => [ 'phone', 'phones' ] });
is($alice_phones->{'phone'}, '5551234', 'another contact for Alice does not replace her line');
like($alice_phones->{'phones'} // '', qr/5559999/, 'it joins her typed number list');

# --- the phone's address book gets the house's person numbers -----------------
my ($alice_save) = grep { ($_->{'name'} // '') eq 'Alice' && ($_->{'number'} // '') eq '5551234' } @contact_saves;
ok($alice_save, 'a person line missing from the phone is written to its address book');
my ($dana_save) = grep { ($_->{'name'} // '') eq 'Dana' && ($_->{'number'} // '') eq '3334445555' } @contact_saves;
ok($dana_save, 'a number added on another machine reaches the phone contact');
ok(!(grep { ($_->{'number'} // '') eq '888' } @contact_saves), 'a number already in the phone contact list is left alone');
my $dana_appt = &subs::db_query("select app from appointments where uuid = ?", 'ap4')->hash;
is($dana_appt->{'app'}, 'dana', 'a bare-number ghost is folded into the person it now belongs to');
my $dana_ghost = &subs::db_query("select 1 from settings where app = ?", '3334445555')->hashes;
is(scalar @{$dana_ghost}, 0, 'and its settings are gone');
my $tombstones = &subs::db_query("select count(*) as n from sync_log where tbl = ? and app = ?", 'settings', '3334445555')->hash;
cmp_ok($tombstones->{'n'} || 0, '>', 0, 'with a deletion tombstone so peers drop the ghost too');

# --- the next tick is a cheap checkpoint compare -----------------------------
my $ck_row = &subs::db_query('select data from cache where app = ? and context = ? order by cast(server_time as integer) desc limit 1', 'phone', 'contact_sync_checkpoint')->hash;
ok($ck_row && length($ck_row->{'data'} // ''), 'the contact checkpoint digest is stored locally');
@contact_saves = ();
is(subs::telephone_contacts_check(), 0, 'a second check with unchanged state is a no-op');
is(scalar @contact_saves, 0, 'and writes no phone contacts');
setting_row('erin', 'uuid', 'u-erin');
setting_row('erin', 'pos', 'person');
setting_row('erin', 'phone', '3334445557');
@contact_saves = ();
my $changed_n = subs::telephone_contacts_check();
cmp_ok($changed_n, '>=', 1, 'a changed person line runs the sync again');
ok((grep { ($_->{'name'} // '') eq 'Erin' && ($_->{'number'} // '') eq '3334445557' } @contact_saves), 'and writes the new person into the phone');
@contact_saves = ();
is(subs::telephone_contacts_check(), 0, 'then the new checkpoint is quiet again');
is(scalar @contact_saves, 0, 'with no second write');

# --- the chat surface ---------------------------------------------------------
my $chat_tpl = source('templates/apps/chat.html.ep');
like($chat_tpl, qr/data-chat-unassigned=/, 'the chat shell tells the page a number is unassigned');
like($chat_tpl, qr/class="chat_assign_toggle"/, 'the header carries the add button');
like($chat_tpl, qr/class="chat_assign_panel"/, 'and the hidden people search panel');
like($chat_tpl, qr/class="chat_assign_input"/, 'with an input that searches people');
like($chat_tpl, qr/&subs::ui\('Assign this number to a person'\)/, 'the button is labelled through ui()');

my $sections = source('templates/mail/chat_sections.html.ep');
like($sections, qr/chat_phone_unknown_row/, 'an unknown number row is its own row');
like($sections, qr/<tr type="phone" phone="<%= \$phone->\{'value'\} %>".*?chat_assign_toggle/s, 'the unknown row lists the number once with the add button');
unlike($sections, qr/chat_phone_unknown_row.*?\$phone->\{'app'\}/s, 'the unknown row no longer draws the number twice');

my $assign_js = source('public/js/manager/chat/04_assign.js');
like($assign_js, qr{url: '/manager/chat/people'}, 'the assign box searches the people route');
like($assign_js, qr{/manager/chat/assign}, 'and posts the chosen person to the assign route');
like($assign_js, qr/function chatReloadWindows/, 'a console command reloads open chats');
like($assign_js, qr/window\.JawnContacts\.save/, 'the page also writes the person into the phone address book');

my $chat_js = source('public/js/manager/chat.js');
like($chat_js, qr/04_assign\.js/, 'the chat index names the assign part');
like($chat_js, qr/attr\('data-chat-unassigned'\) == '1'/, 'the subtitle leaves the unassigned number to the title');

my $router = source('public/js/chunks/console_router.js');
like($router, qr/chatReload: function/, 'the console router knows the chatReload command');

my $part25 = source('lib/JawnOS/Manager/Part25.pm');
like($part25, qr/\$chat_unassigned = \$phone;/, 'the chat render flags an unassigned number');
like($part25, qr/chat_unassigned => \$chat_unassigned/, 'and hands it to the template');
unlike($part25, qr/\$main_title = &subs::format_name\(\$pnamed \|\| \$papps\[0\] \|\| \$phone\) \. ' ' \. \$phone;/, 'the stranger title no longer repeats the number twice');

my $routes = source('lib/JawnOS/Routes/manager_misc10.pm');
like($routes, qr{\[31047, 'get', '/manager/chat/people', 'action_31047'\]}, 'the people route is registered');
like($routes, qr{\[31048, 'post', '/manager/chat/assign', 'action_31048'\]}, 'the assign route is registered');
my $controller = source('lib/JawnOS/Controller/manager_misc10.pm');
like($controller, qr/sub action_31047/, 'the people action exists');
like($controller, qr/sub action_31048/, 'the assign action exists');
like($controller, qr/app_private_now\(\$app\)/, 'the people search leaves private appointments out');
like($controller, qr/phone_number_assign\(\$phone, \$app\)/, 'the assign action calls the domain helper');

my $css = source('public/css/chat.css');
like($css, qr/\.chat_shell \.chat_assign_panel\s*\{/, 'the assign panel has its own layout');
like($css, qr/\.chat_shell \.chat_assign_panel\[hidden\]\s*\{\s*display:\s*none;\s*\}/, 'and stays hidden until opened');

my $help = source('perl/help/topics_mail.pl');
like($help, qr/Assign an unknown number/, 'the Chat help topic explains the assign flow');
like($help, qr/private appointments stay out of the list/, 'and names the private exclusion');
like($help, qr/Naming the contact in the phone\\'s address book/, 'and the address-book reassignment');
like($help, qr/written into the phone\\'s own address book/, 'and the phone address-book write');

done_testing();

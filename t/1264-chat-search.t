# tests-for: lib/JawnOS/Controller/manager_misc10.pm lib/JawnOS/Routes/manager_misc10.pm templates/apps/chat.html.ep public/js/manager/chat.js public/js/manager/chat/02_search.js public/css/chat.css perl/help/topics_mail.pl lib/JawnOS/Manager/Part25.pm lib/JawnOS/Domain/GuideChat.pm
# covers:    Chat's header search: the button expands an input that looks through
#           phones/people and the house's chat messages through /manager/chat/search,
#           and a result opens that conversation.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = "$FindBin::Bin/..";
sub source { return read_file("$root/$_[0]"); }

require(root() . '/lib/JawnOS/Controller/manager_misc10.pm');

{ package FakeSearchRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class; }
  sub hashes { return $_[0]->{'rows'}; }
}
{ package FakeSearchC;
  sub new { my ($class, %args) = @_; return bless { params => $args{params} || {}, session => $args{session} || {}, json => undef }, $class; }
  sub param { return $_[0]->{'params'}{$_[1]}; }
  sub session { return $_[0]->{'session'}{$_[1]}; }
  sub render { my ($s, %how) = @_; $s->{'json'} = $how{'json'}; return 1; }
}

my @tickets = ( { uuid => 't1', name => 'Alice', app => 'alice' } );
my @mailbox = (
	{ uuid => 'm1', timestamp => 1700000000000, server_time => 1700000000001, body => 'SEALED:hello there', ost => 'x',
	  phone => '5555550101', contact => 't1', status => 'inbox', manager_file => 'Alice' },
	{ uuid => 'm2', timestamp => 1700000002000, server_time => 1700000002001, body => 'SEALED:other words', ost => 'x',
	  phone => '5555550102', status => 'sent', manager_file => 'Me' },
	{ uuid => 'm3', timestamp => 1700000004000, server_time => 1700000004001, body => 'SEALED:imported note', ost => 'x',
	  contact => 'alex_doe', status => 'inbox', manager_file => 'Alex Doe' },
);

sub search_results {
	my ($q, $privilege) = @_;
	local *subs::db_query = sub {
		my ($sql) = @_;
		return FakeSearchRows->new(\@tickets) if ($sql // '') =~ /from tickets/;
		return FakeSearchRows->new(\@mailbox) if ($sql // '') =~ /from mailbox/;
		return FakeSearchRows->new([]);
	};
	local *subs::contact_lines = sub {
		return {
			alice => [ { value => '5555550101', type => '', label => '', primary => 1 } ],
			bob   => [ { value => '5555550102', type => '', label => '', primary => 1 } ],
		};
	};
	local *subs::contact_apps = sub {
		my ($kind, $digits) = @_;
		return ('alice') if ($digits // '') =~ /5555550101$/;
		return ('bob') if ($digits // '') =~ /5555550102$/;
		return ();
	};
	local *subs::contact_line_label = sub { return $_[0]->{'value'} // '' };
	local *subs::people_index = sub { return { person_apps => [ 'alex_doe' ] } };
	local *subs::app_private_now = sub { return 0 };
	local *subs::format_name = sub { my ($n) = @_; return ucfirst(lc($n // '')); };
	local *subs::lang = sub { return $_[0]; };
	local *subs::suds_grabber = sub { return 'suds'; };
	local *subs::note_decrypter = sub { my ($s, $c) = @_; $c //= ''; $c =~ s/^SEALED://; return $c; };
	local *subs::mail_message_incoming = sub { return ($_[0]->{'phone'} && ($_[0]->{'manager_file'} // '') ne 'Me') ? 1 : 0; };
	local *Manager::manager_file_maker = sub { return 'Me'; };
	local *Manager::mail_text_chars = sub { return $_[0]; };
	my $c = FakeSearchC->new(
		params => { q => $q },
		session => { privilege => $privilege // 'citizen', name => 'Me' },
	);
	Manager::action_31046($c);
	return $c->{'json'} || {};
}

my $r = search_results('hello');
ok($r->{'ok'}, 'the search answers ok');
is(scalar @{ $r->{'messages'} || [] }, 1, 'a body match returns one message');
is($r->{'messages'}[0]{'uuid'}, 'm1', 'the message keeps its uuid');
is($r->{'messages'}[0]{'section'}, 'tickets', 'a ticket message opens its ticket thread');
is($r->{'messages'}[0]{'contact'}, 't1', 'and carries the ticket uuid');
like($r->{'messages'}[0]{'body'}, qr/hello there/, 'the preview carries the matching words');

$r = search_results('5555550102');
my ($bob) = grep { ($_->{'name'} // '') =~ /Bob/i } @{ $r->{'people'} || [] };
ok($bob, 'a phone search finds the person in People');
is($bob->{'phone'}, '5555550102', 'with their matching number');
is($bob->{'section'}, 'sms', 'a person without a ticket opens the sms thread');
my ($msg) = grep { ($_->{'uuid'} // '') eq 'm2' } @{ $r->{'messages'} || [] };
ok($msg, 'the number also finds that conversation\'s messages');

$r = search_results('alice');
ok((grep { ($_->{'name'} // '') =~ /Alice/i } @{ $r->{'people'} || [] }), 'a name search finds a ticket person');
is((grep { ($_->{'section'} // '') eq 'tickets' } @{ $r->{'people'} || [] }) ? 1 : 0, 1, 'and opens by ticket');

$r = search_results('hello 0');
is(scalar @{ $r->{'messages'} || [] }, 0, 'a query is one phrase, not loose terms that match any phone digit');
is(scalar @{ $r->{'people'} || [] }, 0, 'and people matches the phrase too');

$r = search_results('Alex');
my ($alex) = grep { ($_->{'uuid'} // '') eq 'alex_doe' } @{ $r->{'people'} || [] };
ok($alex, 'a person app with no phone or ticket is found by name');
is($alex->{'name'}, 'Alex_doe', 'the person result carries the formatted name');
is($alex->{'section'}, 'tickets', 'and opens its person-keyed thread');
my ($imported) = grep { ($_->{'uuid'} // '') eq 'm3' } @{ $r->{'messages'} || [] };
ok($imported, 'messages filed under a person app are found by body');
is($imported->{'contact'}, 'alex_doe', 'and carry the person app as their contact');
is($imported->{'section'}, 'tickets', 'on the same person-keyed thread');

$r = search_results('zzzz-nothing');
is(scalar @{ $r->{'messages'} || [] }, 0, 'no message match returns none');
is(scalar @{ $r->{'people'} || [] }, 0, 'no person match returns none');

$r = search_results('hello', 'guest');
ok(!$r->{'ok'}, 'a guest cannot search the house\'s messages');
is($r->{'error'}, 'denied', 'the refusal names itself');

# ---- the UI and wiring ------------------------------------------------------
my $template = source('templates/apps/chat.html.ep');
like($template, qr/id="chat_search_toggle" class="chat_icon_button chat_search_toggle"/, 'the Chat header carries a search button');
like($template, qr/id="chat_search_input" class="chat_search_input"/, 'the search button expands to an input');
like($template, qr/placeholder="<%= &subs::ui\('Search phones, people and messages'\) %>"/, 'the input is translatable');
like($template, qr/id="chat_search_results"/, 'the rail carries a results panel');
like($template, qr/my \$privilege = \$c->session\('privilege'\);/, 'the header knows the session privilege');

my $js = source('public/js/manager/chat/02_search.js');
like($js, qr/function chatSearchOpen\(el\)/, 'the search opens');
like($js, qr/url: '\/manager\/chat\/search'/, 'and asks the search route');
like($js, qr/chatSearchRun\(\$\(this\)\.val\(\) \|\| '', this\)/, 'typing runs the search');
like($js, qr/q\.length < 2/, 'a single character does not search');
like(source('lib/JawnOS/Controller/manager_misc10.pm'), qr/app_for_digits\{\$phone_key\}/, 'the phone-to-person map is built once, not queried per row');
like(source('lib/JawnOS/Controller/manager_misc10.pm'), qr/my \$decrypt_budget = length\(\$q\) >= 3 \? 100 : 0/, 'body decryption is bounded; metadata still scans every row');
like($js, qr/\.on\('click', '\.chat_shell \.chat_search_result'/, 'a result opens its conversation');
like($js, qr/attr\('data-message', m\.uuid \|\| ''\)/, 'a message result carries the bubble to land on');
my $chat_js = source('public/js/manager/chat.js');
like($chat_js, qr/function chatOpenFriend\(src\)/, 'the friend opener is shared');
like($chat_js, qr/\.on\('click', '\.chat_shell \.chat_friend'/, 'the friend rows still open');
like($chat_js, qr/chat_message_hit/, 'a matched bubble is marked when its thread opens');
my $css = source('public/css/chat.css');
like($css, qr/\.chat_shell \.chat_search_results/, 'the results panel is styled');
like($css, qr/\.chat_shell\.chat_searching \.chat_rail_group/, 'the rail swaps to results while searching');
like($css, qr/\.chat_shell\.chat_search_open \.chat_identity/, 'the input takes the header room');

my $routes = source('lib/JawnOS/Routes/manager_misc10.pm');
like($routes, qr/\[\s*31046\s*,\s*'get'\s*,\s*'\/manager\/chat\/search'\s*,\s*'action_31046'\s*\]/, 'the search route is registered');
my $help = source('perl/help/topics_mail.pl');
like($help, qr/'Search phones, people and messages'/, 'the help topic names the search control');
like($help, qr/through the house\\'s recent chat messages/, 'and explains what it searches');
like($help, qr/reads its own message store whether or not JawnOS is its default/, 'the help topic describes non-default reading');

done_testing();

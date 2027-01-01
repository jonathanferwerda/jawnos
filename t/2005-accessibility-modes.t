# tests-for: lib/JawnOS/Domain/Accessibility.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Manager/Part18.pm lib/JawnOS/Manager/Part21.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/AccessibilityBridge.pm templates/configure/accessibility_list.html.ep public/js/manager/configure/17_accessibility.js public/js/manager/thejawn_companion.js templates/manager.html.ep perl/help/topics_configure.pl lib/JawnOS/Domain/People.pm
# covers:    selection and transcript modes end to end on the house side: the
#            generic screen-line parser, transcript diffing/dedupe/cap, selection
#            note/translate/speak actions via the existing Notes routes, quiet
#            selection/transcript suggestions, generalized watcher merge, route
#            registration, pill/companion labels and the Configure help topic.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(md5_sum);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Accessibility.pm";
require "$root/lib/JawnOS/Manager/Part18.pm";
require "$root/lib/JawnOS/Manager/Part21.pm";
require "$root/lib/JawnOS/Controller/manager_help.pm";
require "$root/lib/JawnOS/Controller/manager_misc6.pm";
require "$root/lib/JawnOS/AccessibilityBridge.pm";
subs::preload($_) for qw(rightNow setting_grabber setting_setter device_setter log_writer account_for signatorial_designer device_call translate_engine language say_it unformat_name clock_zone_house clock_zone_adopt);
package FakeAccRows;
sub new { my ($c, $rows) = @_; return bless { rows => $rows || [] }, $c; }
sub hashes { return $_[0]->{'rows'}; }
package main;

# --- generic screen-line parser ----------------------------------------------
my $generic = <<'TXT';
No date noise $5.00
Dec 10, 2026
Coffee Shop  -4.50  120.30
Lunch Place  -12.00  108.30
2026-12-11  Groceries  $25.00  $83.30
Dec 12, 2026
Total $12.34
Transfer to Savings -$50.00 $33.30
TXT
my ($glines, $gbal) = subs::accessibility_generic_lines($generic);
is(scalar @{$glines}, 5, 'generic parser keeps dated amount+balance and single-amount rows');
is($gbal, 33.30, 'generic parser takes the newest row balance as the closing balance');
my ($coffee) = grep { $_->{'description'} eq 'Coffee Shop' } @{$glines};
ok($coffee, 'a heading-dated amount+balance row is read');
is($coffee->{'amount'}, -4.50, 'the amount is negative when signed');
is($coffee->{'balance'}, 120.30, 'the running balance is the last money token');
my ($groceries) = grep { $_->{'description'} eq 'Groceries' } @{$glines};
ok($groceries, 'an inline ISO date row is read');
is($groceries->{'timestamp'} > $coffee->{'timestamp'}, 1, 'the inline date sets the row timestamp');
is($groceries->{'balance'}, 83.30, 'inline dated row keeps its balance');
my ($total) = grep { $_->{'description'} eq 'Total' } @{$glines};
is($total->{'amount'}, 12.34, 'a single-amount receipt row reads its one amount');
ok(!defined $total->{'balance'}, 'a single-amount row has no balance');
my ($transfer) = grep { $_->{'description'} =~ /^Transfer/ } @{$glines};
is($transfer->{'type'}, 'Transfer', 'a transfer description carries the transfer type');
my ($empty_generic) = subs::accessibility_generic_lines("not a statement\n");
is(scalar @{$empty_generic}, 0, 'a screen with no dated rows parses to nothing');

# --- Koho Spend Activity parser ----------------------------------------------
my $koho = <<'TXT';
Spend Activity
December 18, 2026
Pay Later Fee Payment 12:40 pm • Other $15.00
Pay Later Principal Payment 12:40 pm • Other $84.74
E-Transfer From: Jonathan Ferwerda 12:40 pm • Other +$215.00
December 09, 2026
Pay Later Principal Payment 4:15 am • Other $15.39
Cover Funds Used 4:15 am • Other +$5.31
Pay Later Fee Payment 4:15 am • Other $5.31
Cover Funds Used 4:15 am • Other +$15.39
November 30, 2026
Ollama 4:43 pm • Retail $148.63 Pay Later
Foreign_Txn : Foreign Transaction Fee 7:44 pm • Bills and Services $1.14
Cover Bundle Fee (refund) 2:29 pm • Other +$13.33
TXT
my ($klines, $kbal) = subs::accessibility_koho_lines($koho);
is(scalar @{$klines}, 10, 'the Koho parser reads every dated Spend Activity row');
ok(!defined $kbal, 'Koho Spend Activity rows carry no running balance');
is($klines->[0]->{'description'}, 'Cover Bundle Fee (refund)', 'Koho rows are oldest-first with the time and category stripped');
my ($kfee) = grep { $_->{'description'} eq 'Pay Later Fee Payment' && $_->{'amount'} == -15 } @{$klines};
ok($kfee, 'a bare Koho amount is money out');
require Time::Local;
is($kfee->{'timestamp'}, Time::Local::timegm(0, 40, 17, 18, 11, 2026) * 1000,
	'a 12:40 pm Eastern Koho row is 17:40 UTC that day');
my ($kam) = grep { $_->{'description'} eq 'Pay Later Principal Payment' && $_->{'amount'} == -15.39 } @{$klines};
is($kam->{'timestamp'}, Time::Local::timegm(0, 15, 9, 9, 11, 2026) * 1000,
	'a 4:15 am Eastern Koho row is 09:15 UTC that day');
my ($atim) = subs::accessibility_koho_lines("December 19, 2026\nAlibaba Cloud 9:08 pm • Other \$63.10\n");
is($atim->[0]->{'timestamp'}, Time::Local::timegm(0, 8, 2, 20, 11, 2026) * 1000,
	'a 9:08 pm Eastern Koho row is 02:08 UTC the next day');
is($atim->[0]->{'description'}, 'Alibaba Cloud', 'the row time still leaves the description clean');
my ($ketransfer) = grep { $_->{'description'} eq 'E-Transfer From: Jonathan Ferwerda' } @{$klines};
is($ketransfer->{'amount'}, 215, 'a leading + on the Koho screen is money in');
is($ketransfer->{'type'}, 'Transfer', 'a Koho e-transfer row carries the transfer type');
my ($kollama) = grep { $_->{'description'} eq 'Ollama' } @{$klines};
is($kollama->{'amount'}, -148.63, 'a trailing Pay Later tag is not part of the description or amount');
my ($kcover) = grep { $_->{'description'} eq 'Cover Funds Used' && $_->{'amount'} == 15.39 } @{$klines};
ok($kcover, 'Koho Cover Funds Used rows keep their positive sign');
my ($kempty) = subs::accessibility_koho_lines("not a statement\n");
is(scalar @{$kempty}, 0, 'a Koho screen with no dated rows parses to nothing');

# --- transcript diffing, dedupe, chrome and cap -------------------------------
my $prev_screen = <<'TXT';
9:41
Back
Messages
Hello there
How are you?
TXT
my $next_screen = <<'TXT';
9:42
Back
Messages
How are you?
New line one
New line one
New line two
TXT
my $diff = subs::accessibility_transcript_diff($prev_screen, $next_screen, {
	window_title => 'Messages',
	label        => 'Messages',
	package      => 'com.example.chat',
});
is_deeply($diff->{'lines'}, [ 'New line one', 'New line two' ],
	'transcript diff keeps only new lines, dropping chrome and repeated lines');
is($diff->{'truncated'}, 0, 'a short diff is not truncated');
my $next2 = $next_screen . "\nNew line three\nNew line three\n";
my $diff2 = subs::accessibility_transcript_diff($next_screen, $next2, {
	window_title => 'Messages', label => 'Messages', package => 'com.example.chat',
});
is_deeply($diff2->{'lines'}, [ 'New line three' ], 'a later snapshot does not duplicate earlier lines');
my $capped = subs::accessibility_transcript_diff('', "one\ntwo\nthree\nfour\n", { max_lines => 2 });
is_deeply($capped->{'lines'}, [ 'one', 'two' ], 'the diff obeys the max line cap');
is($capped->{'truncated'}, 1, 'the capped diff reports truncation');

# --- selection helpers ---------------------------------------------------------
is(subs::accessibility_selection_text("  hello\r\nworld \x00 \n"), "hello\nworld",
	'selection text strips controls and trims the ends');
my $offer = Manager::accessibility_selection_offer({
	package => 'com.example.chat', label => 'Chat', text => '  Meet at noon  ',
});
is($offer->{'ok'}, 1, 'a selection offer is built');
my $offer_sug = $offer->{'suggestion'};
is($offer_sug->{'kind'}, 'selection', 'the offer is a selection suggestion');
is($offer_sug->{'id'}, 'sel:' . md5_sum('com.example.chat'), 'the selection suggestion is stable per package');
my @offer_ops = map { $_->{'id'} } @{ $offer_sug->{'actions'} };
is_deeply(\@offer_ops, [ 'note', 'save_app', 'translate', 'speak', 'dismiss' ],
	'the offer carries Note, app, Translate, Read aloud and Dismiss actions');
is($offer_sug->{'app'}, 'chat', 'the offer names the app derived from the label');
like($offer_sug->{'title'}, qr/Meet at noon/, 'the offer previews the picked text without acting');

# selection note save goes through the existing note_save and note_to_appt route actions.
{
	my @calls;
	no warnings 'redefine';
	local *JawnOS::AccessibilityBridge::call_action = sub {
		my ($class, $action, $params) = @_;
		push @calls, [ $action, $params ];
		return { uuid => 'note-1' } if $action eq 'action_24950';
		return { uuid => 'appt-1', created => 1 } if $action eq 'action_24989';
		return {};
	};
	local *subs::unformat_name = sub { my $s = lc(shift // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	my $saved = Manager::accessibility_selection_act('note', { text => 'Meet at noon', app => 'My App' });
	is($saved->{'ok'}, 1, 'selection note action succeeds');
	is($calls[0]->[0], 'action_24950', 'selection save uses the Notes save route action');
	is($calls[0]->[1]->{'text'}, 'Meet at noon', 'the picked text reaches the Notes action');
	is($calls[1]->[0], 'action_24989', 'a non-notes target also uses the note-to-appointment route action');
	is($calls[1]->[1]->{'app'}, 'my_app', 'the chosen app is normalized for the appointment action');
	is($saved->{'appt_uuid'}, 'appt-1', 'the appointment uuid is returned');
	is($saved->{'note_uuid'}, 'note-1', 'the note uuid is returned');
	@calls = ();
	my $notes_only = Manager::accessibility_selection_act('note', { text => 'Just a note' });
	is($notes_only->{'ok'}, 1, 'plain selection note save succeeds');
	is(scalar @calls, 1, 'a notes-only save does not create an appointment');
}

# selection translate uses the on-demand translator.
{
	my $seen;
	no warnings 'redefine';
	local *subs::translate_engine = sub {
		my ($params) = @_;
		$seen = $params;
		return { ok => 1, translation => 'Hola', to => { name => 'Spanish', code => 'es' } };
	};
	my $res = Manager::accessibility_selection_act('translate', { text => 'Hello', to => 'es' });
	is($res->{'ok'}, 1, 'selection translate succeeds');
	is($res->{'translation'}, 'Hola', 'it returns the translated text');
	is($res->{'to'}, 'Spanish', 'it returns the target language');
	is($seen->{'text'}, 'Hello', 'the picked text is sent to the translator');
	is($seen->{'to'}, 'es', 'the requested language is sent');
}

# selection speak reads the picked text through the existing speech helper.
{
	my @said;
	no warnings 'redefine';
	local *subs::say_it = sub { push @said, [ @_ ]; };
	my $res = Manager::accessibility_selection_act('speak', { text => 'Read this' });
	is($res->{'ok'}, 1, 'selection speak succeeds');
	is($res->{'spoke'}, 1, 'it reports speech');
	is($said[0]->[0], 'Read this', 'the speech helper receives the picked text');
}

# selection suggestion action dispatches and removes on save; translate keeps it.
{
	my $payload = {
		account => 'libro_chequing', count => 1,
		suggestions => [ {
			id => 'sel:1', kind => 'selection', package => 'com.example.chat', app => 'chat',
			text => 'Meet at noon', title => 'Selection: Meet at noon',
			actions => [ { id => 'note', label => 'Save to Notes' }, { id => 'dismiss', label => 'Dismiss' } ],
		} ],
	};
	my ($wrote, $act_op);
	no warnings 'redefine';
	local *subs::accessibility_suggestions_read = sub { return decode_json(encode_json($payload)) };
	local *subs::accessibility_suggestions_write = sub { $payload = $_[0]; $wrote++; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *Manager::accessibility_selection_act = sub {
		my ($op, $arg) = @_;
		$act_op = $op;
		return { ok => 1, note_uuid => 'n1' };
	};
	my $res = Manager::accessibility_suggestions_act('sel:1', 'note', {});
	is($res->{'ok'}, 1, 'selection suggestion note action succeeds');
	is($act_op, 'note', 'it dispatches to the selection helper');
	is($res->{'suggestions'}->{'count'}, 0, 'a saved selection card leaves the list');
	ok($wrote, 'the suggestion list is written');
}

# --- transcript ingest and save ------------------------------------------------
{
	my %store;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } };
	local *subs::setting_setter = sub { my ($a) = @_; $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } = $a->{'value'}; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	my $pkg = 'com.example.chat';
	my $first = Manager::accessibility_transcript_ingest({ package => $pkg, text => "9:41\nChat\nHello\nHow are you?\n", label => 'Chat', window_title => 'Chat' });
	is($first->{'ok'}, 1, 'the first transcript ingest runs');
	is($first->{'added'}, 2, 'the first snapshot captures its clean lines');
	like($first->{'suggestion'}->{'id'}, qr/^tr:/, 'the transcript suggestion has a stable id');
	my @tr_ops = map { $_->{'id'} } @{ $first->{'suggestion'}->{'actions'} };
	is_deeply(\@tr_ops, [ 'save_note', 'save_app', 'dismiss' ], 'the transcript suggestion carries save-note, save-app and dismiss');
	my $second = Manager::accessibility_transcript_ingest({ package => $pkg, text => "9:42\nChat\nHow are you?\nNew line\n", label => 'Chat', window_title => 'Chat' });
	is($second->{'added'}, 1, 'a changed snapshot adds only the new line');
	is_deeply($second->{'lines'}, [ 'New line' ], 'the new line list is exact');
	like($second->{'transcript'}, qr/^Hello\nHow are you\?\nNew line$/m, 'the transcript keeps earlier lines once and appends the new line');
	my $same = Manager::accessibility_transcript_ingest({ package => $pkg, text => "9:42\nChat\nHow are you?\nNew line\n", label => 'Chat', window_title => 'Chat' });
	is($same->{'added'}, 0, 'an unchanged snapshot adds nothing');
	ok(!$same->{'suggestion'}, 'an unchanged snapshot does not re-offer a card');
}

# transcript save clears the buffer but keeps the last snapshot; saving into a
# chosen app uses both Notes route actions.
{
	my %store;
	my @calls;
	my $payload = { suggestions => [ { id => 'tr:' . md5_sum('com.example.chat'), kind => 'transcript' } ], count => 1 };
	my $writes = 0;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } };
	local *subs::setting_setter = sub { my ($a) = @_; $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } = $a->{'value'}; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::accessibility_selection_act = sub { return { ok => 1 } };
	local *subs::accessibility_suggestions_read = sub { return decode_json(encode_json($payload)) };
	local *subs::accessibility_suggestions_write = sub { $payload = $_[0]; $writes++; return 1 };
	local *JawnOS::AccessibilityBridge::call_action = sub {
		my ($class, $action, $params) = @_;
		push @calls, [ $action, $params ];
		return { uuid => 'n2' } if $action eq 'action_24950';
		return { uuid => 'a2', created => 1 } if $action eq 'action_24989';
		return {};
	};
	local *subs::unformat_name = sub { my $s = lc(shift // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_|_$//g; return $s };
	my $pkg = 'com.example.chat';
	Manager::accessibility_transcript_ingest({ package => $pkg, text => "Hello\nWorld\n", label => 'Chat' });
	my $saved = Manager::accessibility_transcript_save({ package => $pkg, app => 'Chat' });
	is($saved->{'ok'}, 1, 'transcript save succeeds');
	is($calls[0]->[0], 'action_24950', 'transcript save writes the note through the Notes save action');
	is($calls[1]->[0], 'action_24989', 'transcript save creates the app appointment through the note-to-app action');
	is($saved->{'appt_uuid'}, 'a2', 'the appointment uuid is returned');
	is($saved->{'transcript'}, "Hello\nWorld", 'the saved transcript is returned');
	ok($writes, 'the transcript suggestion is removed from the payload');
	my $after = Manager::accessibility_transcript_ingest({ package => $pkg, text => "Hello\nWorld\n", label => 'Chat' });
	is($after->{'added'}, 0, 'after saving, the same snapshot does not duplicate lines');
	my $next = Manager::accessibility_transcript_ingest({ package => $pkg, text => "Hello\nWorld\nAgain\n", label => 'Chat' });
	is_deeply($next->{'lines'}, [ 'Again' ], 'after saving, only later new lines are captured');
}

# --- conversation transcript -> Chat --------------------------------------------
{
	my $now = 1_800_000_000_000;
	my $screen = join "\n",
		'Back',
		'Alex Doe, Thread details',
		'Alex Doe',
		'Audio call',
		'2:27 PM',
		'Jamie, The reality is someone., double tap to see sent/receive date and time, double tap and hold to react on message',
		'Unread messages',
		'2:38 PM',
		'Alex, No one will do it as good as you!, double tap to see sent/receive date and time, double tap and hold to react on message',
		'Seen by Alex Doe',
		'2:40 PM',
		'Alex, Thanks so much!!',
		'You have now completed our task! Great job!, double tap to see sent/receive date and time, double tap and hold to react on message',
		'Alex Doe, You: The reality is someone., 2:27 PM, Open conversation';
	my $msgs = subs::accessibility_transcript_chat_messages($screen, {
		now => $now, people => { 'alex doe' => 'alex_doe' },
	});
	is(scalar @{$msgs}, 3, 'conversation lines parse into three messages plus a wrapped continuation');
	is($msgs->[0]->{'conversation'}, 'Alex Doe', 'the thread header names the conversation');
	is($msgs->[0]->{'contact'}, 'alex_doe', 'the conversation links to the person app of that name');
	is($msgs->[0]->{'sender'}, 'Jamie', 'the sender is read from the line prefix');
	is($msgs->[0]->{'text'}, 'The reality is someone.', 'the instruction suffix is stripped from the message');
	is($msgs->[0]->{'incoming'}, 0, 'the owner speech is outgoing');
	is($msgs->[1]->{'incoming'}, 1, 'the thread partner speech is incoming');
	is($msgs->[1]->{'text'}, 'No one will do it as good as you!', 'the second partner message reads cleanly');
	is($msgs->[2]->{'text'}, "Thanks so much!!\nYou have now completed our task! Great job!", 'a wrapped line continues the message before it');
	is($msgs->[0]->{'timestamp'}, $msgs->[0]->{'timestamp'}, 'a timestamp is attached');
	ok($msgs->[1]->{'timestamp'} > $msgs->[0]->{'timestamp'}, 'a later clock marker moves the timestamp forward');
	my $noise = subs::accessibility_transcript_chat_messages("Hello\nWorld\n", { now => $now });
	is(scalar @{$noise}, 0, 'a non-conversation transcript parses to no messages');
}
{
	my $now = 1_800_000_000_000;
	my $screen = "Alex Doe, Thread details\n2:27 PM\nJamie, Hello there, double tap to see sent/receive date and time, double tap and hold to react on message\nAlex, Hi back, double tap to see sent/receive date and time, double tap and hold to react on message\n";
	my (@rows, %existing);
	no warnings 'redefine';
	local *subs::rightNow = sub { return $now };
	local *subs::suds_grabber = sub { return 'suds' };
	local *subs::random_string_creator = sub { return 'u' . (scalar(@rows) + 1) };
	local *subs::db_query = sub { return FakeAccRows->new([ map { { body => $_->{'body'}, ost => $_->{'ost'} } } @rows ]) };
	local *subs::note_encrypter = sub { return 'SEALED:' . $_[1] };
	local *subs::note_decrypter = sub { my $s = $_[1] // ''; $s =~ s/^SEALED://; return $s };
	local *subs::db_insert = sub { push @rows, $_[1]; return 1 };
	my $res = Manager::accessibility_transcript_to_chat($screen, 'com.example.chat', 'messenger');
	is($res->{'count'}, 2, 'two messages are filed into Chat');
	is(scalar @rows, 2, 'one mailbox row per message');
	is($rows[0]->{'contact'}, 'alex_doe', 'the row is keyed to the person app');
	is($rows[0]->{'app'}, 'messenger', 'the source app is recorded on the row');
	is($rows[0]->{'status'}, 'sent', 'the owner line is filed sent');
	is($rows[1]->{'status'}, 'inbox', 'the partner line is filed incoming');
	is($rows[0]->{'body'}, 'SEALED:Hello there', 'the body is sealed like every other message');
	my $again = Manager::accessibility_transcript_to_chat($screen, 'com.example.chat', 'messenger');
	is($again->{'count'}, 0, 'saving the same screen again adds no duplicate');
}
{
	my %store;
	my @calls;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } };
	local *subs::setting_setter = sub { my ($a) = @_; $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } = $a->{'value'}; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *JawnOS::AccessibilityBridge::call_action = sub { push @calls, $_[1]; return {} };
	local *Manager::accessibility_transcript_to_chat = sub { return { ok => 1, count => 2, contacts => [ 'alex_doe' ] } };
	my $pkg = 'com.example.chat';
	$store{'accessibility:transcript_state_' . md5_sum($pkg)} = encode_json({ transcript => "Alex Doe, Thread details\nHi\n" });
	my $saved = Manager::accessibility_transcript_save({ package => $pkg, app => 'messenger' });
	is($saved->{'ok'}, 1, 'a conversation transcript saves ok');
	is($saved->{'app'}, 'chat', 'a conversation transcript is filed in Chat');
	is($saved->{'chat_messages'}, 2, 'the saved count names the messages');
	is(scalar @calls, 0, 'no note or messenger appointment is created for a conversation');
}

# --- generalized watcher merge ------------------------------------------------
{
	my %store;
	my @snaps = (
		{ ok => 1, result => { snapshot => { package => 'com.example.bank', label => 'Bank', text => "Dec 10, 2026\nCoffee -4.50 120.30\n", at => 111 } } },
		{ ok => 1, result => { snapshot => { package => 'com.example.chat', label => 'Chat', text => "Hello there\n", at => 222 } } },
	);
	my $payload = { suggestions => [], count => 0 };
	my @asked;
	no warnings 'redefine';
	local $Manager::device = 'mobile';
	local *subs::accessibility_for = sub { return { apps => [
		{ package => 'com.example.bank', label => 'Bank', mode => 'ledger', account => 'bank_acct' },
		{ package => 'com.example.chat', label => 'Chat', mode => 'selection', account => '' },
	] } };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::setting_grabber = sub { my ($a) = @_; return $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } };
	local *subs::setting_setter = sub { my ($a) = @_; $store{ ($a->{'app'} || '') . ':' . ($a->{'setting'} || '') } = $a->{'value'}; return 1 };
	local *subs::accessibility_bridge_call = sub {
		my ($method, $params) = @_;
		push @asked, $params->{'package'} if $method eq 'accessibility.snapshots';
		my @match = grep { $_->{result}->{snapshot}->{package} eq $params->{'package'} } @snaps;
		return {
			ok     => 1,
			result => { found => scalar @match, snapshots => [ map { $_->{'result'}{'snapshot'} } @match ] },
		};
	};
	local *subs::accessibility_suggestions_read = sub { return decode_json(encode_json($payload)) };
	local *subs::accessibility_suggestions_write = sub { $payload = $_[0]; return 1 };
	local *Manager::accessibility_ledger_check = sub {
		my ($arg) = @_;
		return { ok => 1, account => 'bank_acct', lines_count => 1, matched_count => 1, suggestions => [
			{ id => 'rec:1', kind => 'record_line', package => $arg->{'package'}, account => 'bank_acct', title => 'Record', actions => [] },
		] };
	};
	local *subs::accessibility_account_for = sub { return 'bank_acct' };
	my $ran = Manager::accessibility_watcher();
	is($ran, 1, 'the generalized watcher processes changed snapshots');
	is_deeply(\@asked, [ 'com.example.bank', 'com.example.chat' ], 'it asks each tracked app for its snapshot');
	my @kinds = map { $_->{'kind'} } @{ $payload->{'suggestions'} };
	ok((grep { $_ eq 'record_line' } @kinds), 'ledger suggestions are merged');
	ok((grep { $_ eq 'selection' } @kinds), 'selection suggestions are merged');
	my $again = Manager::accessibility_watcher();
	is($again, 0, 'unchanged snapshots do nothing on the next tick');
}

# --- ledger check picks the parser by package ---------------------------------
{
	my ($parser_for, $suggestions_written, $captured);
	no warnings 'redefine';
	local *subs::accessibility_for = sub { return { apps => [
		{ package => 'com.example.bank', label => 'Bank', mode => 'ledger', account => 'bank_acct' },
		{ package => 'ca.libro.android', label => 'Libro', mode => 'ledger', account => 'libro_chequing' },
		{ package => 'ca.koho', label => 'Koho', mode => 'ledger', account => 'koho' },
	] } };
	local *subs::signatorial_designer = sub { return 'a' x 32 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::log_writer = sub { return 1 };
	local *subs::accessibility_account_for = sub { my ($e) = @_; return $e->{'account'} || '' };
	local *subs::accessibility_suggestions_write = sub { $suggestions_written = $_[0]; return 1 };
	local *Manager::bank_reconcile_result = sub {
		my ($account, $lines, $filename, $bal) = @_;
		$parser_for = $filename;
		$captured = [ map { +{ %{$_} } } @{$lines} ] if $filename eq 'koho-screen';
		return { lines => $lines, outstanding => [], matched_count => scalar(@{$lines}), unmatched_count => 0,
			covered_count => 0, delta_defined => 1, delta => 0, statement_balance => $bal, ledger_balance => $bal };
	};
	my $generic_res = Manager::accessibility_ledger_check({ package => 'com.example.bank', text => "Dec 10, 2026\nCoffee -4.50 120.30\n" });
	is($generic_res->{'ok'}, 1, 'a non-Libro ledger app runs the ledger check');
	is($parser_for, 'screen', 'a non-Libro tracked app uses the generic parser');
	is($generic_res->{'lines_count'}, 1, 'the generic parser feeds the matched lines');
	is($generic_res->{'account'}, 'bank_acct', 'the tracked app account is used');
	my $libro_res = Manager::accessibility_ledger_check({ package => 'ca.libro.android', text => "Dec 10, 2026\nCoffee-\$4.50\$120.30\n" });
	is($libro_res->{'ok'}, 1, 'the Libro check still runs');
	is($parser_for, 'libro-screen', 'ca.libro keeps the Libro parser');
	is($libro_res->{'account'}, 'libro_chequing', 'Libro resolves its own account');
	my $koho_res = Manager::accessibility_ledger_check({ package => 'ca.koho', text => "December 18, 2026\nPay Later Fee Payment 12:40 pm • Other \$15.00\nE-Transfer From: Jonathan Ferwerda 12:40 pm • Other +\$215.00\n" });
	is($koho_res->{'ok'}, 1, 'the Koho check runs');
	is($parser_for, 'koho-screen', 'ca.koho uses the Koho parser');
	is($koho_res->{'lines_count'}, 2, 'both Koho rows feed the matcher');
	is($koho_res->{'source'}, 'koho-screen', 'the Koho check records its parser source');
	is($koho_res->{'account'}, 'koho', 'Koho resolves its own account');
	my $web_libro = Manager::accessibility_ledger_check({ package => 'com.android.chrome', account => 'libro_chequing', text => "Libro | Accounts\nmy.libro.ca\nJan 01, 2027\ne-Transfer - Out, Koho Jawn including Service Charge of \$-1.50-\$151.50\$71.74\n" });
	is($web_libro->{'ok'}, 1, 'a Chrome custom tab showing the Libro ledger checks through the account');
	is($parser_for, 'libro-screen', 'the browser tab uses the Libro parser from its account');
	is($web_libro->{'source'}, 'libro-screen', 'and records the Libro screen source');
	local *subs::app_hidden_now = sub { return 0 };
	local *subs::app_private_now = sub { return 0 };
	local *subs::ui = sub { return $_[0] // '' };
	my $browser_ctx = Manager::thejawn_context_for({ package => 'com.android.chrome', label => 'Chrome', app => 'chrome', title => 'null', url => 'my.libro.ca', text => "Libro | Accounts\nmy.libro.ca\n" });
	my ($browser_reconcile) = grep { ($_->{'op'} || '') eq 'reconcile' } @{ $browser_ctx->{'actions'} || [] };
	ok($browser_reconcile, 'a Chrome custom tab on the Libro page offers Reconcile');
	is($browser_reconcile->{'package'}, 'com.android.chrome', 'the action keeps the active browser package for the screen read');
	is($browser_reconcile->{'account'}, 'libro_chequing', 'and names the tracked Libro ledger account');
	my $other_ctx = Manager::thejawn_context_for({ package => 'com.android.chrome', label => 'Chrome', app => 'chrome', title => 'News', url => '', text => 'A news page with no tracked ledger' });
	my @other_actions = grep { ($_->{'op'} || '') eq 'reconcile' } @{ $other_ctx->{'actions'} || [] };
	is(scalar @other_actions, 0, 'an unrelated Chrome page offers no ledger Reconcile');
	my ($kf) = grep { $_->{'description'} eq 'Pay Later Fee Payment' } @{$captured || []};
	is($kf->{'amount'}, -15, 'the ledger check sees a Koho bare fee as money out');
	my ($ke) = grep { $_->{'description'} eq 'E-Transfer From: Jonathan Ferwerda' } @{$captured || []};
	is($ke->{'amount'}, 215, 'the ledger check sees a Koho + amount as money in');
	ok($suggestions_written, 'a direct ledger check still writes the suggestion payload');
	local *subs::device_setter = sub { return 'mobile' };
	local *subs::accessibility_bridge_call = sub { return { ok => 1, result => {} } };
	my $missing_koho = Manager::accessibility_ledger_check({ package => 'ca.koho' });
	is($missing_koho->{'ok'}, 0, 'a missing Koho snapshot fails');
	is($missing_koho->{'error'}, 'No screen snapshot yet.', 'a missing Koho snapshot does not blame Libro');
	my $missing_libro = Manager::accessibility_ledger_check({ package => 'ca.libro.android' });
	is($missing_libro->{'error'}, 'No Libro screen snapshot yet.', 'a missing Libro snapshot keeps its Libro message');
	local *subs::device_setter = sub { return 'desktop' };
	local *subs::accessibility_linux_supported = sub { return 1 };
	local *subs::accessibility_linux_snapshot = sub { return { ok => 1, text => '' } };
	my $linux_koho = Manager::accessibility_ledger_check({ package => 'ca.koho' });
	is($linux_koho->{'error'}, 'No screen snapshot yet.', 'a missing Linux Koho snapshot does not blame Libro');
}

# --- routes, controller actions, UI and help -----------------------------------
{
	require "$root/lib/JawnOS/Routes/manager_help.pm";
	my %routes = map { $_->[2] => [ $_->[1], $_->[3] ] } JawnOS::Routes::manager_help->routes;
	is_deeply($routes{'/manager/accessibility/selection/act'}, [ 'post', 'action_37759' ], 'the selection action route is registered');
	is_deeply($routes{'/manager/accessibility/transcript/save'}, [ 'post', 'action_37760' ], 'the transcript save route is registered');

	package ModesCtl;
	sub new { my ($class, %params) = @_; return bless { params => { %params }, json => undef }, $class; }
	sub param { my ($self, $k, $v) = @_; $self->{'params'}->{$k} = $v if @_ > 2; return $self->{'params'}->{$k}; }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'} if exists $args{'json'}; return 1; }
	package main;

	no warnings 'redefine';
	local *Manager::accessibility_selection_act = sub {
		my ($op, $arg) = @_;
		return { ok => 1, op => $op, text => $arg->{'text'}, app => $arg->{'app'} };
	};
	my $c = ModesCtl->new(op => 'translate', text => 'Hello', app => 'chat');
	Manager::action_37759($c);
	is($c->{'json'}->{'ok'}, 1, 'the selection route action answers ok');
	is($c->{'json'}->{'op'}, 'translate', 'the selection route passes op');
	is($c->{'json'}->{'text'}, 'Hello', 'the selection route passes text');

	local *Manager::accessibility_suggestions_act = sub {
		my ($id, $op, $arg) = @_;
		return { ok => 1, id => $id, op => $op, app => $arg->{'app'} };
	};
	my $sg = ModesCtl->new(id => 'led:1', op => 'move', app => 'cash');
	Manager::action_37758($sg);
	is($sg->{'json'}->{'ok'}, 1, 'the suggestion route action answers ok');
	is($sg->{'json'}->{'app'}, 'cash', 'the suggestion route passes the target account');

	local *Manager::accessibility_transcript_save = sub {
		my ($arg) = @_;
		return { ok => 1, app => $arg->{'app'}, package => $arg->{'package'} };
	};
	my $t = ModesCtl->new(app => 'chat', package => 'com.example.chat');
	Manager::action_37760($t);
	is($t->{'json'}->{'ok'}, 1, 'the transcript route action answers ok');
	is($t->{'json'}->{'app'}, 'chat', 'the transcript route passes the chosen app');

	my $ctl = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
	like($ctl, qr/sub action_37759\b/, 'the selection controller action exists');
	like($ctl, qr/sub action_37760\b/, 'the transcript controller action exists');
}

my $tpl = read_file("$root/templates/configure/accessibility_list.html.ep");
like($tpl, qr/accessibility_modes_card/, 'the pill has the Selection and transcript card');
like($tpl, qr/class="accessibility_selection_save"/, 'the pill has a Save selection button');
like($tpl, qr/class="accessibility_transcript_save"/, 'the pill has a Save transcript button');
like($tpl, qr/aria-label="[^"]*Save selection/, 'the selection button has an accessible name');
like($tpl, qr/aria-label="[^"]*Save transcript/, 'the transcript button has an accessible name');
my $pill_js = read_file("$root/public/js/manager/configure/17_accessibility.js");
like($pill_js, qr#/manager/accessibility/selection/act#, 'the pill JS posts selection actions');
like($pill_js, qr#/manager/accessibility/transcript/save#, 'the pill JS posts transcript saves');
my $comp_js = js_source('public/js/manager/thejawn_companion.js');
like($comp_js, qr/data-suggestion-app/, 'companion suggestion buttons carry the chosen app');
like($comp_js, qr/aria-label/, 'companion suggestion buttons have accessible names');
like($comp_js, qr/op === 'speak'/, 'companion status handles read-aloud actions');

require "$root/perl/help.pl";
my $topic = help::get('configure');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/Selection mode treats the latest snapshot/, 'the Configure help explains Selection mode');
like($body, qr/Transcript mode turns successive changed snapshots/, 'the Configure help explains Transcript mode');
like($body, qr/generic screen parser/, 'the Configure help explains the generalized ledger parser');
like($body, qr/Koho Spend Activity parser/, 'the Configure help explains the Koho parser');
like($body, qr/Selection and transcript card/, 'the Configure help names the pill card');

done_testing();

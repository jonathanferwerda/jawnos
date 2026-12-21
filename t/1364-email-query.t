# tests-for: lib/JawnOS/Domain/GuideEmail.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl lib/JawnOS/Domain/VoiceFunnel.pm public/js/manager/help.js
# covers:    one hundred email statements: unread and total counts by
#           folder, the latest letter, lists, unread and starred mail,
#           search over decrypted subject and body, mail from a sender,
#           one letter read whole (sealed letters named sealed), folder
#           counts, threads and attachments - and the mark-read commands
#           routed to their staged email action on screen and on the
#           watch. Plus declaration, route, controller, browser branch
#           and read-verb maps.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

subs::preload('suds_grabber');
local *subs::suds_grabber = sub { return 'mail-query-fixture-key' };

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-mailq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table mailbox (uuid text, timestamp text, server_time text, message_id text, in_reply_to text, thread text, thread_refs text, email text, from_email text, cc text, bcc text, subject text, body text, attachments text, status text, seen text, starred text, app text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);

my $set_n = 0;
sub setting {
	my ($app, $setting, $value, $subsetting) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, subsetting, uuid, server_time) values (?,?,?,?,?,?,?)',
		$setting, $value, $app, $device, $subsetting, 'set-' . $set_n, $now);
}
setting('mail', 'email_folders', encode_json(['work']));

my $mail_n = 0;
sub mail_row {
	my ($fields) = @_;
	$mail_n++;
	my %row = (
		uuid => 'mail-' . $mail_n, timestamp => $now, server_time => $now, message_id => 'msg-' . $mail_n,
		in_reply_to => '', thread => '', thread_refs => '', email => '', from_email => 'acct-1',
		cc => '', bcc => '', subject => '', body => '', attachments => '', status => 'inbox',
		seen => '', starred => '', app => 'mail',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$row{'subject'} = &subs::note_encrypter('mail-query-fixture-key', $fields->{'subject_plain'}) if defined $fields->{'subject_plain'};
	$row{'body'} = &subs::note_encrypter('mail-query-fixture-key', $fields->{'body_plain'}) if defined $fields->{'body_plain'};
	if ($fields->{'sealed'}) {
		$row{'subject'} = &subs::note_encrypter('another-house-key', 'Sealed letter');
		$row{'body'} = &subs::note_encrypter('another-house-key', 'this must not be spoken');
	}
	$db->query(
		'insert into mailbox (uuid, timestamp, server_time, message_id, in_reply_to, thread, thread_refs, email, from_email, cc, bcc, subject, body, attachments, status, seen, starred, app) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid timestamp server_time message_id in_reply_to thread thread_refs email from_email cc bcc subject body attachments status seen starred app),
	);
	return $row{'uuid'};
}
my $m1 = mail_row({ email => 'testing@example.com', subject_plain => 'Roof quote', body_plain => 'The roof quote is ready for review. Please call before noon.', status => 'inbox', seen => '', thread => 't1', timestamp => ts(2026, 11, 7, 9) });
my $m2 = mail_row({ email => 'testing@example.com', subject_plain => 'Roof quote follow-up', body_plain => 'Following up on the roof quote with revised numbers.', status => 'inbox', seen => 'yes', thread => 't1', timestamp => ts(2026, 11, 5, 9) });
my $m3 = mail_row({ email => 'email_tester@example.com', subject_plain => 'Lunch plans', body_plain => 'Lunch at noon tomorrow at the usual place.', status => 'inbox', seen => '', timestamp => ts(2026, 11, 6, 9) });
my $m4 = mail_row({ email => 'testingser@example.com', subject_plain => 'Invoice attached', body_plain => 'Invoice is attached.', status => 'inbox', seen => 'yes', starred => 'yes', attachments => encode_json([{ name => 'invoice.pdf' }]), timestamp => ts(2026, 11, 3, 9) });
my $m5 = mail_row({ email => 'testing@example.com', subject_plain => 'Re: Roof quote', body_plain => 'Thanks, the roof quote works for us.', status => 'sent', seen => 'yes', thread => 't1', timestamp => ts(2026, 11, 4, 9) });
my $m6 = mail_row({ email => 'testing@example.com', subject_plain => 'Draft reply', body_plain => 'Draft body text here.', status => 'draft', seen => 'yes', timestamp => ts(2026, 11, 7, 11) });
my $m7 = mail_row({ email => 'email_tester@example.com', subject_plain => 'Old newsletter', body_plain => 'Last month newsletter content.', status => 'archive', seen => 'yes', timestamp => ts(2026, 10, 10, 9) });
my $m8 = mail_row({ email => 'testing@example.com', subject_plain => 'Junk offer', body_plain => 'Buy things now.', status => 'trash', seen => '', timestamp => ts(2026, 11, 6, 10) });
my $m9 = mail_row({ email => 'testingser@example.com', sealed => 1, status => 'inbox', seen => '', timestamp => ts(2026, 11, 7, 8) });
my $m10 = mail_row({ email => 'testing@example.com', subject_plain => 'Queued letter', body_plain => 'Waiting to send.', status => 'outbox', seen => 'yes', timestamp => ts(2026, 11, 7, 7) });

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ 84 reads
sub qa {
	my ($extra) = @_;
	return { timestamp => $now, %{ $extra } };
}
sub at {
	my ($when, $extra) = @_;
	return { timestamp => $when, %{ $extra } };
}

my @reads = (
	# counts (1-12)
	[ 'How many unread emails do I have?', qa({ mode => 'count' }), qr/3 unread in your inbox \(5 letters in all\)/ ],
	[ 'How many sent letters are there?', qa({ mode => 'count', folder => 'sent' }), qr/0 unread in sent \(1 letter in all\)/ ],
	[ 'How many drafts are there?', qa({ mode => 'count', folder => 'drafts' }), qr/0 unread in drafts \(1 letter in all\)/ ],
	[ 'How many archived letters are there?', qa({ mode => 'count', folder => 'archive' }), qr/0 unread in archive \(1 letter in all\)/ ],
	[ 'How many trashed letters are there?', qa({ mode => 'count', folder => 'trash' }), qr/1 unread in trash \(1 letter in all\)/ ],
	[ 'How many starred letters are there?', qa({ mode => 'count', folder => 'starred' }), qr/0 unread in starred \(1 letter in all\)/ ],
	[ 'How many unread letters in all folders?', qa({ mode => 'count', folder => 'all' }), qr/3 unread in all \(9 letters in all\)/ ],
	[ 'How many letters in my work folder?', qa({ mode => 'count', folder => 'work' }), qr/0 unread in work \(0 letters in all\)/ ],
	[ 'How many unread emails today?', qa({ mode => 'count', period => 'today' }), qr/2 unread in your inbox \(2 letters in all\)/ ],
	[ 'How many unread emails last month?', qa({ mode => 'count', period => 'last month' }), qr/0 unread in your inbox \(0 letters in all\)/ ],
	[ 'How many draft letters, singular folder word?', qa({ mode => 'count', folder => 'draft' }), qr/0 unread in drafts \(1 letter in all\)/ ],
	[ 'How many INBOX letters, shouted folder?', qa({ mode => 'count', folder => 'INBOX' }), qr/3 unread in your inbox/ ],
	# latest, lists, unread, starred (13-30)
	[ 'What is my latest email?', qa({ mode => 'latest' }), qr/Latest in inbox: Nov 07, 2026 Roof quote from testing\@example\.com/ ],
	[ 'What is my latest sent letter?', qa({ mode => 'latest', folder => 'sent' }), qr/Latest in sent: .*Re: Roof quote/ ],
	[ 'What is my latest draft?', qa({ mode => 'latest', folder => 'drafts' }), qr/Latest in drafts: .*Draft reply/ ],
	[ 'List my inbox mail.', qa({ mode => 'list', count => 3 }), qr/Mail in inbox: Nov 07, 2026 Roof quote.*Nov 07, 2026 \(sealed\).*Nov 06, 2026 Lunch plans/s ],
	[ 'List all my mail.', qa({ mode => 'list', folder => 'all', count => 3 }), qr/Mail in all: Nov 07, 2026 Draft reply.*Nov 07, 2026 Roof quote/s ],
	[ 'List my unread mail.', qa({ mode => 'unread' }), qr/Unread in inbox: Nov 07, 2026 Roof quote.*Nov 07, 2026 \(sealed\).*Nov 06, 2026 Lunch plans/s ],
	[ 'Show two unread letters.', qa({ mode => 'unread', count => 2 }), qr/Unread in inbox: .*Roof quote.*\(sealed\).*; and 1 more/s ],
	[ 'List my starred mail.', qa({ mode => 'starred' }), qr/Starred in starred: Nov 03, 2026 Invoice attached/ ],
	[ 'List my archived mail.', qa({ mode => 'list', folder => 'archive' }), qr/Mail in archive: .*Old newsletter/ ],
	[ 'What is my latest trashed letter?', qa({ mode => 'latest', folder => 'trash' }), qr/Latest in trash: .*Junk offer/ ],
	[ 'List my mail from today.', qa({ mode => 'list', period => 'today' }), qr/Mail in inbox: Nov 07, 2026 Roof quote.*Nov 07, 2026 \(sealed\)/s ],
	[ 'List my inbox mail last month.', qa({ mode => 'list', period => 'last month' }), qr/No mail in inbox/ ],
	[ 'List my unread sent mail.', qa({ mode => 'unread', folder => 'sent' }), qr/No mail in sent/ ],
	[ 'What is my latest outbox letter?', qa({ mode => 'latest', folder => 'outbox' }), qr/Latest in outbox: .*Queued letter/ ],
	[ 'List my outbox mail.', qa({ mode => 'list', folder => 'outbox' }), qr/Mail in outbox: .*Queued letter/ ],
	[ 'List all my unread mail everywhere.', qa({ mode => 'unread', folder => 'all' }), qr/Unread in all: Nov 07, 2026 Roof quote/ ],
	# search (31-45)
	[ 'Search my mail for roof.', qa({ mode => 'search', q => 'roof' }), qr/2 matches for roof in inbox: Nov 07, 2026 Roof quote.*Nov 05, 2026 Roof quote follow-up/s ],
	[ 'Search all mail for roof quote.', qa({ mode => 'search', q => 'roof quote', folder => 'all' }), qr/3 matches for roof quote in all/ ],
	[ 'Search my mail for lunch.', qa({ mode => 'search', q => 'lunch' }), qr/1 match for lunch in inbox: .*Lunch plans/ ],
	[ 'Search my mail for invoice.', qa({ mode => 'search', q => 'invoice' }), qr/Invoice attached/ ],
	[ 'Search my mail for the noon call.', qa({ mode => 'search', q => 'call before noon' }), qr/Roof quote/ ],
	[ 'Search my inbox for the testing address.', qa({ mode => 'search', q => 'testing@example.com' }), qr/2 matches for testing\@example\.com in inbox/ ],
	[ 'Search my mail for zzznope.', qa({ mode => 'search', q => 'zzznope' }), qr/No mail matches zzznope in inbox/ ],
	[ 'Search my sent mail for roof.', qa({ mode => 'search', q => 'roof', folder => 'sent' }), qr/1 match for roof in sent: .*Re: Roof quote/ ],
	[ 'Search my mail for roof today.', qa({ mode => 'search', q => 'roof', period => 'today' }), qr/1 match for roof in inbox/ ],
	[ 'Search my mail for one hit, count one.', qa({ mode => 'search', q => 'roof quote', count => 1 }), qr/2 matches for roof quote in inbox: .*; and 1 more/s ],
	[ 'Search my mail for the sealed letter words.', qa({ mode => 'search', q => 'Sealed letter' }), qr/No mail matches Sealed letter in inbox/ ],
	[ 'Search my mail for testingser.', qa({ mode => 'search', q => 'testingser' }), qr/2 matches for testingser in inbox/ ],
	[ 'Search my archive for newsletter.', qa({ mode => 'search', q => 'newsletter', folder => 'archive' }), qr/1 match for newsletter in archive/ ],
	[ 'Search my drafts for draft.', qa({ mode => 'search', q => 'Draft body', folder => 'drafts' }), qr/Draft reply/ ],
	[ 'Search with no words named.', qa({ mode => 'search' }), qr/Name the words to search mail for/ ],
	# from a sender (46-55)
	[ 'What mail came from testing@example.com?', qa({ mode => 'from', from => 'testing@example.com' }), qr/2 letters from testing\@example\.com in inbox; latest is .*Roof quote/ ],
	[ 'What mail came from email_tester?', qa({ mode => 'from', from => 'email_tester@example.com' }), qr/1 letter from email_tester\@example\.com in inbox/ ],
	[ 'What mail came from testingser?', qa({ mode => 'from', from => 'testingser@example.com' }), qr/2 letters from testingser\@example\.com in inbox/ ],
	[ 'What mail came from testing, the word?', qa({ mode => 'from', from => 'testing' }), qr/4 letters from testing in inbox/ ],
	[ 'What mail came from zzznope?', qa({ mode => 'from', from => 'zzznope' }), qr/No mail from zzznope in inbox/ ],
	[ 'What sent mail went to testing?', qa({ mode => 'from', from => 'testing@example.com', folder => 'sent' }), qr/1 letter from testing\@example\.com in sent/ ],
	[ 'What mail came from testing today?', qa({ mode => 'from', from => 'testing@example.com', period => 'today' }), qr/1 letter from testing\@example\.com in inbox/ ],
	[ 'Mail from nobody named.', qa({ mode => 'from' }), qr/Name the sender to read mail from/ ],
	[ 'What mail came from the pharmacy?', qa({ mode => 'from', from => 'pharmacy' }), qr/No mail from pharmacy in inbox/ ],
	[ 'What mail is from testingser, starred?', qa({ mode => 'from', from => 'testingser@example.com', folder => 'starred' }), qr/1 letter from testingser/ ],
	# read one letter (56-67)
	[ 'Read my latest email.', qa({ mode => 'read' }), qr/^Roof quote from testing\@example\.com on Nov 07, 2026: The roof quote is ready for review/ ],
	[ 'Read the lunch letter.', qa({ mode => 'read', uuid => $m3 }), qr/^Lunch plans from email_tester\@example\.com on Nov 06, 2026: Lunch at noon/ ],
	[ 'Read the sealed letter.', qa({ mode => 'read', uuid => $m9 }), qr/\(sealed\) from testingser\@example\.com.*\(sealed\)/s ],
	[ 'Read the roof letter by search.', qa({ mode => 'read', q => 'roof' }), qr/^Roof quote from/ ],
	[ 'Read a letter that is not there.', qa({ mode => 'read', uuid => 'no-such-letter' }), qr/No letter matches that/ ],
	[ 'Read my latest sent letter.', qa({ mode => 'read', folder => 'sent' }), qr/^Re: Roof quote from/ ],
	[ 'Read my latest draft.', qa({ mode => 'read', folder => 'drafts' }), qr/^Draft reply from/ ],
	[ 'Read the archived letter.', qa({ mode => 'read', folder => 'archive' }), qr/^Old newsletter from/ ],
	[ 'Read the invoice letter body.', qa({ mode => 'read', uuid => $m4 }), qr/Invoice is attached\./ ],
	[ 'Read the follow-up by its words.', qa({ mode => 'read', q => 'follow-up' }), qr/^Roof quote follow-up from/ ],
	[ 'Read the newest in trash.', qa({ mode => 'read', folder => 'trash' }), qr/^Junk offer from/ ],
	[ 'Read the follow-up in sent.', qa({ mode => 'read', q => 'roof', folder => 'sent' }), qr/^Re: Roof quote from/ ],
	# folders, threads, attachments, edges (68-84)
	[ 'Which folders do I have, with counts?', qa({ mode => 'folders' }), qr/Folders: inbox 3 unread of 5, starred 0 unread of 1, drafts 0 unread of 1/ ],
	[ 'Read the roof thread.', qa({ mode => 'thread', uuid => $m1 }), qr/Thread \(3 letters\): Nov 04, 2026 Re: Roof quote.*Nov 05, 2026 Roof quote follow-up.*Nov 07, 2026 Roof quote/s ],
	[ 'Read thread t1 directly.', qa({ mode => 'thread', thread => 't1' }), qr/Thread \(3 letters\)/ ],
	[ 'Read a thread that is not there.', qa({ mode => 'thread', thread => 'no-such-thread' }), qr/No letter carries that thread/ ],
	[ 'Which letters have attachments?', qa({ mode => 'attachments' }), qr/1 letter with attachments in inbox: .*Invoice attached/ ],
	[ 'Which sent letters have attachments?', qa({ mode => 'attachments', folder => 'sent' }), qr/No letters with attachments in sent/ ],
	[ 'Which letters anywhere have attachments?', qa({ mode => 'attachments', folder => 'all' }), qr/1 letter with attachments in all/ ],
	[ 'An email mode nobody asked for.', qa({ mode => 'teleport' }), qr/could not read that mail question/ ],
	[ 'How many letters in my work folder, again?', qa({ mode => 'count', folder => 'work' }), qr/0 unread in work \(0 letters in all\)/ ],
	[ 'Read the lunch thread, a solo letter.', qa({ mode => 'thread', uuid => $m3 }), qr/Name the letter whose thread to read/ ],
	[ 'What mail came from testingser in archive?', qa({ mode => 'from', from => 'testingser@example.com', folder => 'archive' }), qr/No mail from testingser\@example\.com in archive/ ],
	[ 'List my work folder mail.', qa({ mode => 'list', folder => 'work' }), qr/No mail in work/ ],
	[ 'What is my latest work letter?', qa({ mode => 'latest', folder => 'work' }), qr/No mail in work/ ],
	[ 'Search my work folder for roof.', qa({ mode => 'search', q => 'roof', folder => 'work' }), qr/No mail matches roof in work/ ],
	[ 'Read the newest work letter.', qa({ mode => 'read', folder => 'work' }), qr/No letter matches that/ ],
	[ 'Which starred letters are unread?', qa({ mode => 'unread', folder => 'starred' }), qr/No mail in starred/ ],
	[ 'What is in my outbox, read whole?', qa({ mode => 'read', folder => 'outbox' }), qr/^Queued letter from/ ],
	[ 'List my sent mail.', qa({ mode => 'list', folder => 'sent' }), qr/Mail in sent: .*Re: Roof quote/ ],
	[ 'Search my mail for noon.', qa({ mode => 'search', q => 'noon' }), qr/2 matches for noon in inbox/ ],
);

is(scalar @reads, 84, 'the eighty-four read statements are all here');
foreach my $vector (@reads) {
	my ($question, $args, $expect) = @{$vector};
	my $r = &subs::guide_email_answer($args);
	my $refused = ($args->{'mode'} // '') =~ /^(?:teleport|search|from|thread)$/
		&& ((($args->{'mode'} // '') eq 'search' && !length(($args->{'q'} // '') . ($args->{'search'} // '')))
			|| (($args->{'mode'} // '') eq 'from' && !length($args->{'from'} // ''))
			|| (($args->{'mode'} // '') eq 'thread' && ($args->{'uuid'} // '') eq $m3)
			|| ($args->{'mode'} // '') eq 'teleport');
	ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
	like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
}

# ------------------------------------------------------------ 16 commands
my @commands;
sub command { push @commands, $_[0] }

{
	my $plan = help::mail_intent_plan('mark all my mail read');
	is($plan->{'do'} // '', 'mark_all_read', 'mark all my mail read plans mark_all_read');
	is($plan->{'params'}->{'folder'} // '', 'all', 'for every folder');
	command('mark all my mail read');
	$plan = help::mail_intent_plan('mark the inbox read');
	is($plan->{'params'}->{'folder'} // '', 'inbox', 'mark the inbox read names inbox');
	command('mark the inbox read');
	$plan = help::mail_intent_plan('mark mail in archive read');
	is($plan->{'params'}->{'folder'} // '', 'archive', 'mark mail in archive names archive');
	command('mark mail in archive read');
	$plan = help::mail_intent_plan('mark my email read');
	is($plan->{'params'}->{'folder'} // '', 'inbox', 'mark my email read defaults to inbox');
	command('mark my email read');
	$plan = help::mail_intent_plan('what is my mail');
	ok(!$plan, 'a mail read is not a mark plan');
	command('decline mail read question');
	$plan = help::mail_intent_plan('send an email to testing');
	ok(!$plan, 'a send request is not a mark plan');
	command('decline send request');
	$plan = help::mail_intent_plan('mark read');
	ok(!$plan, 'mark read with nothing named declines');
	command('decline bare mark read');
	$plan = help::mail_intent_plan('mark everything in archive read');
	is($plan->{'params'}->{'folder'} // '', 'archive', 'mark everything in archive names archive');
	command('mark everything in archive read');
}
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can mark that folder read. Confirm it and I will.' };
	};
	my $r = &subs::voice_funnel_email_answer('mark the inbox read', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'email_mark', 'watch mark inbox stages');
	is(($captured->{'params'} || {})->{'folder'} // '', 'inbox', 'watch mark names the inbox');
	like($r->{'speech'} // '', qr/Mark inbox read:.*Confirm it/s, 'watch mark echoes the folder before the confirm');
	command('watch mark the inbox read');
	$r = &subs::voice_funnel_email_answer('mark everything read', { chip_id => 'watch-test' });
	is(($captured->{'params'} || {})->{'folder'} // '', 'all', 'watch mark everything names all folders');
	command('watch mark everything read');
	local *Manager::app_action_execute = sub { return { ok => 0, error => 'nope' } };
	$r = &subs::voice_funnel_email_answer('mark the inbox read', { chip_id => 'watch-test' });
	ok(!$r, 'watch mark declines when the executor refuses without a confirm');
	command('watch mark decline on executor error');
	$r = &subs::voice_funnel_email_answer('mark mail in archive read', { chip_id => 'watch-test' });
	ok(!$r, 'watch mark archive declines on the same refusal');
	command('watch mark archive decline');
}
{
	my $plan = help::bill_intent_plan('pay the hydro bill');
	is($plan->{'do'} // '', 'pay_bill', 'pay the hydro bill still plans a payment');
	command('pay the hydro bill');
	$plan = help::ledger_intent_plan('record a $12 expense at the hardware store from cash', { accounts => ['cash', 'bank'] });
	is($plan->{'do'} // '', 'record_spend', 'record a spend still plans record_spend');
	command('record a $12 expense at the hardware store from cash');
}
{
	my $captured;
	local *subs::controller_builder = sub { return {} };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can pay that bill. Confirm it and I will.' };
	};
	my $r = &subs::voice_daily_answer('pay $100 to corner shop', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'}, 'watch pay $100 to corner shop stages');
	command('watch pay $100 to corner shop');
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		$captured = $action;
		return { confirm => 1, staged => 'staged-test', speech => 'I can record that bill. Confirm it and I will.' };
	};
	$r = &subs::voice_daily_answer('add a bill from hydro for $120', { chip_id => 'watch-test' });
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'add_bill', 'watch add a bill from hydro stages');
	command('watch add a bill from hydro for $120');
}

is(scalar @commands, 16, 'the sixteen commands are all here');
is(scalar(@reads) + scalar(@commands), 100, 'one hundred email statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'email_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds email_query');
like($tool->{'desc'} // '', qr/decrypted under the session key/, 'its words name the decrypted read');
ok($tool && ($tool->{'args'} // {})->{'folder'}, 'it takes a folder');
my ($fallback) = grep { ($_->{'name'} // '') eq 'email_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('email_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/email_query'}, 'action_37732', 'the email route names its action');
ok(defined &main::Manager::action_37732, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/email_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'email_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/email_query => \{ path => '\/manager\/help\/email_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?email_query/s, 'programs treat it as a read, no confirmation');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/email_query');
$c->req->url->query({ mode => 'unread', folder => 'inbox', timestamp => $now });
&main::Manager::action_37732($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Unread in inbox/, 'with the unread reading');

$c = $controller->('/manager/help/email_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37732($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();

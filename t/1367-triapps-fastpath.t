# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideEmail.pm lib/JawnOS/Domain/GuideGallery.pm lib/JawnOS/Domain/GuideNews.pm
# covers:    the fast paths for email, gallery and news questions: spoken
#           and typed questions settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned fast
#           path, while each parser declines the other panels' shapes
#           (balances, budgets, durations, music, drawings) so the turn
#           reaches its own tool.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json);
use Mojo::SQLite;
use JawnOSTest;

subs::preload('suds_grabber');
local *subs::suds_grabber = sub { return 'mail-query-fixture-key' };

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-trifp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table mailbox (uuid text, timestamp text, server_time text, message_id text, in_reply_to text, thread text, thread_refs text, email text, from_email text, cc text, bcc text, subject text, body text, attachments text, status text, seen text, starred text, app text)');
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, text_colour text, background_colour text, manager_file text, status text, title text, warranty text, image text, teaser text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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
setting('testing', 'budget', '5/week,2h/week,$40/week,3quantity/week,190weight');
setting('testing', 's_lock', 'on');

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
	$db->query(
		'insert into mailbox (uuid, timestamp, server_time, message_id, in_reply_to, thread, thread_refs, email, from_email, cc, bcc, subject, body, attachments, status, seen, starred, app) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid timestamp server_time message_id in_reply_to thread thread_refs email from_email cc bcc subject body attachments status seen starred app),
	);
}
mail_row({ email => 'testing@example.com', subject_plain => 'Roof quote', body_plain => 'The roof quote is ready for review. Please call before noon.', status => 'inbox', seen => '', thread => 't1', timestamp => ts(2026, 11, 7, 9) });
mail_row({ email => 'testing@example.com', subject_plain => 'Roof quote follow-up', body_plain => 'Following up on the roof quote with revised numbers.', status => 'inbox', seen => 'yes', thread => 't1', timestamp => ts(2026, 11, 5, 9) });
mail_row({ email => 'email_tester@example.com', subject_plain => 'Lunch plans', body_plain => 'Lunch at noon tomorrow at the usual place.', status => 'inbox', seen => '', timestamp => ts(2026, 11, 6, 9) });

my $appt_n = 0;
sub appt_row {
	my ($fields) = @_;
	$appt_n++;
	my %row = (
		uuid => 'trifp-appt-' . $appt_n, app => '', model => '', type => '', timestamp => $now,
		duration => '', total => '', quantity => '', amount => '', unit => '', measures => '',
		server_time => $now, source => '', account => '', movement => '', data => '', item => '',
		vendor => '', file => '', warranty => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into appointments (uuid, app, model, type, timestamp, duration, total, quantity, amount, unit, measures, server_time, source, account, movement, data, item, vendor, file, warranty) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid app model type timestamp duration total quantity amount unit measures server_time source account movement data item vendor file warranty),
	);
}
appt_row({ app => 'testing', type => 'image', timestamp => ts(2026, 11, 7, 9), file => encode_json([{ f => '/photos/testing/IMG_0001.jpg', uuid => 'f1', type => 'image', info => { width => 100, height => 80 }, ocr => 'sunset over the lake' }]) });
appt_row({ app => 'testing', type => 'video', timestamp => ts(2026, 11, 3, 10), file => encode_json([{ f => '/photos/testing/VID_0003.mp4', uuid => 'f3', type => 'video', info => { duration => 125 } }]) });
appt_row({ app => 'email_test', type => 'image', timestamp => ts(2026, 11, 6, 10), file => encode_json([{ f => '/photos/email_test/IMG_0004.png', uuid => 'f4', type => 'image', info => { width => 200, height => 100 }, ocr => 'receipt march totals' }]) });
appt_row({ app => 'testing', type => 'transaction', movement => 'expense', timestamp => ts(2026, 11, 5, 10), total => -7, amount => -7, item => 'testing', vendor => 'corner_shop', account => 'cash' });

my $news_n = 0;
sub article {
	my ($fields) = @_;
	$news_n++;
	my %row = (
		uuid => 'news-' . $news_n, timestamp => $now, server_time => $now, category => 'promo',
		content => '', text_colour => '', background_colour => '', manager_file => '',
		status => 'publish', title => '', warranty => '', image => '', teaser => '', ost => '',
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$db->query(
		'insert into magazine (uuid, timestamp, server_time, category, content, text_colour, background_colour, manager_file, status, title, warranty, image, teaser, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid timestamp server_time category content text_colour background_colour manager_file status title warranty image teaser ost),
	);
}
article({ category => 'promo', title => 'Morning bulletin', teaser => 'Alpha lead', content => '<p>Alpha story text about testing.</p>', warranty => ts(2026, 12, 7, 10), timestamp => ts(2026, 11, 7, 10) });
article({ category => 'food', title => 'Market report', teaser => 'Beta lead', content => '<p>Beta story about markets and recipes.</p>', warranty => ts(2026, 12, 5, 10), timestamp => ts(2026, 11, 5, 10) });
article({ category => 'food', title => 'Draft story', teaser => 'Gamma lead', content => '<p>Gamma draft text about testing.</p>', status => 'draft', warranty => ts(2026, 12, 1, 10), timestamp => ts(2026, 11, 6, 10) });

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ email, spoken
my @email_questions = (
	[ 'How many unread emails do I have?', qr/2 unread in your inbox \(3 letters in all\)/ ],
	[ 'What is my latest email?', qr/Latest in inbox: Nov 07, 2026 Roof quote/ ],
	[ 'List my unread mail.', qr/Unread in inbox: Nov 07, 2026 Roof quote/ ],
	[ 'Search my mail for roof quote.', qr/2 matches for roof quote in inbox/ ],
	[ 'What mail came from testing@example.com?', qr/2 letters from testing\@example\.com in inbox/ ],
	[ 'Read my latest email.', qr/^Roof quote from testing\@example\.com on Nov 07, 2026: The roof quote is ready/ ],
	[ 'Which folders do I have, with counts?', qr/Folders: inbox 2 unread of 3/ ],
	[ 'List my starred mail.', qr/No mail in starred|Starred in starred/ ],
);
foreach my $case (@email_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_email_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'email', "email fast path handles: $text");
	like($r->{'speech'} // '', $expect, "email fast path answers: $text");
}
foreach my $text (
	'How many hours of testing did I do three weeks ago?',
	'How much testing is on hand?',
	'How is testing doing against its budget?',
	'What is on my shopping list?',
	'What are the latest headlines?',
	'start email test',
	'Stop email test.',
	'HR. Start email test.',
	'here John stop email test',
) {
	my $r = eval { &subs::voice_funnel_email_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "email fast path declines: $text");
}

# ------------------------------------------------------------ gallery, spoken
my @gallery_questions = (
	[ 'Show my latest photo.', qr/Latest: Nov 07, 2026 Testing IMG_0001\.jpg/ ],
	[ 'Show my photos from the testing album.', qr/Testing IMG_0001\.jpg/ ],
	[ 'How many photos do I have?', qr/2 photos \(2 tiles in all\)/ ],
	[ 'Which albums do I have?', qr/Albums: Email Test \(1 image\), Testing \(1 image, 1 video\)/ ],
	[ 'Search my gallery for sunset.', qr/IMG_0001\.jpg/ ],
	[ 'Show my videos.', qr/VID_0003\.mp4/ ],
	[ 'What is my newest video?', qr/Latest: Nov 03, 2026 Testing VID_0003\.mp4/ ],
	[ 'What videos did I put in testing?', qr/VID_0003\.mp4/ ],
);
foreach my $case (@gallery_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_gallery_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'gallery', "gallery fast path handles: $text");
	like($r->{'speech'} // '', $expect, "gallery fast path answers: $text");
}
foreach my $text (
	'Play the next episode.',
	'Show my latest drawing.',
	'How many unread emails do I have?',
	'What are the latest headlines?',
	'How much testing is on hand?',
	'put video in fullscreen.',
	'HR. Put video in full screen.',
	'here John put video in full screen',
	'hey jawn play video',
	'pause the music.',
) {
	my $r = eval { &subs::voice_funnel_gallery_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "gallery fast path declines: $text");
}

# ------------------------------------------------------------ news, spoken
my @news_questions = (
	[ 'What are the latest headlines?', qr/Latest articles \(2\): Nov 07, 2026 Morning bulletin/ ],
	[ 'What is the top story?', qr/Morning bulletin/ ],
	[ 'Show the food news.', qr/Market report/ ],
	[ 'Search the news for alpha.', qr/1 match for alpha/ ],
	[ 'What categories are in the news?', qr/Categories: food \(1\), promo \(1\)/ ],
	[ 'Read the latest article.', qr/^Morning bulletin \(promo, Nov 07, 2026\): Alpha story/ ],
	[ 'What drafts are waiting?', qr/Drafts \(1\): Nov 06, 2026 Draft story/ ],
	[ 'How many articles are published?', qr/2 published articles, 1 draft/ ],
);
foreach my $case (@news_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_news_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'news', "news fast path handles: $text");
	like($r->{'speech'} // '', $expect, "news fast path answers: $text");
}
foreach my $text (
	'How many unread emails do I have?',
	'Show my latest photo.',
	'How is testing doing against its budget?',
	'What is on my shopping list?',
) {
	my $r = eval { &subs::voice_funnel_news_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "news fast path declines: $text");
}

# ------------------------------------------------------------ the chain hands a long list to the bound
{
	my $long = 'Gallery (100): ' . join('; ', map { 'Oct 15, 2026 Family Room clip' . $_ . '.mp4.enc (video), 7s' } 1 .. 30) . '.';
	my $short = &subs::guide_reply_trim($long);
	cmp_ok(length($short), '<=', 323, 'a long Guide reply is clipped');
	like($short, qr/\.\.\.$/, 'and ends with an ellipsis');
	is(&subs::guide_reply_trim('The picture fills the screen.'), 'The picture fills the screen.',
		'a short answer is left alone');
}
# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('How many unread emails do I have?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'email', 'the chain hands the mail question to email');
}
{
	my $r = eval { &subs::voice_funnel_fast('Show my latest photo.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'gallery', 'the chain hands the photo question to gallery');
}
{
	my $r = eval { &subs::voice_funnel_fast('What are the latest headlines?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'news', 'the chain hands the headlines question to news');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|email|gallery|news)$/, 'a money question is not claimed by any panel');
}
{
	for my $text (
		'Put video in full screen.',
		'HR. Put video in full screen.',
		'here John put video in full screen',
	) {
		local *subs::voice_media_answer = sub {
			return { handled => 1, kind => 'media', mode => 'fullscreen', speech => 'The picture fills the screen.' };
		};
		my $r = eval { &subs::voice_funnel_fast($text, { chip_id => $device }) };
		ok($r && ($r->{'kind'} // '') eq 'media', "a noisy fullscreen command reaches the media resolver: $text");
	}
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many unread emails do I have?' }) };
	is($rule->{'action'} // '', 'email_query', 'the Guide rule routes the unread question');
	is($rule->{'params'}->{'mode'} // '', 'count', 'as a count');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'Show my latest photo.' }) };
	is($rule->{'action'} // '', 'gallery_query', 'the Guide rule routes the photo question');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What are the latest headlines?' }) };
	is($rule->{'action'} // '', 'news_query', 'the Guide rule routes the headlines question');
	is($rule->{'params'}->{'mode'} // '', 'latest', 'as the latest list');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the balance of my koho account?' }) };
	ok(!$rule || ($rule->{'action'} // '') !~ /^(?:email_query|gallery_query|news_query)$/, 'the Guide rule leaves the balance question to money');
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-em-1', ?, 'act', 'how many unread emails do i have', '2 unread in your inbox (3 letters in all).', 'email_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-gal-1', ?, 'act', 'show my latest photo', 'Latest: Nov 07, 2026 Testing IMG_0001.jpg (image), 100x80.', 'gallery_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-news-1', ?, 'act', 'what are the latest headlines', 'Latest articles (2): Nov 07, 2026 Morning bulletin (promo).', 'news_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How many unread emails do I have?' }) };
	is($fast->{'action'} // '', 'email_query', 'a labelled email turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'count', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'Show my latest photo.' }) };
	is($fast->{'action'} // '', 'gallery_query', 'a labelled gallery turn makes the same question fast');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What are the latest headlines?' }) };
	is($fast->{'action'} // '', 'news_query', 'a labelled news turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'latest', 'with the mode the extractor settled');
}

done_testing();

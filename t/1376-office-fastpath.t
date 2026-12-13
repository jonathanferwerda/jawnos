# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideOffice.pm
# covers:    the fast path for office questions: spoken and typed
#           questions settle without the model in the watch funnel, the
#           Guide's deterministic rule and its learned fast path, while
#           the parser declines the other panels' shapes (notes, tasks,
#           mail, news, photos, money) so each turn reaches its own tool.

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

eval { require 'JawnOS/Manager/Part36.pm'; 1 } or diag "Part36 unavailable: $@";

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-officefp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table office_document (uuid text, kind text, title text, status text, visibility text, owner text, person text, source text, source_uuid text, appointment_uuid text, version integer, model text, created text, modified text, timestamp text, server_time text, device text, ost text)');
$db->query('create table office_revision (uuid text, document_uuid text, version integer, summary text, model text, export_path text, timestamp text, server_time text, ost text)');
$db->query('create table office_asset (uuid text, document_uuid text, file text, mime text, size integer, sha256 text, timestamp text, server_time text, ost text)');
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table mailbox (uuid text, timestamp text, server_time text, email text, subject text, body text, status text, seen text, starred text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, status text, title text, warranty text, teaser text)');
$db->query('create table cache (uuid text, timestamp text, server_time text, context text, app text, data text, device text, ost text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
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

my $doc_n = 0;
sub document {
	my ($fields) = @_;
	$doc_n++;
	my %row = (
		uuid => 'doc-' . $doc_n, kind => 'writer', title => 'Untitled', status => 'active',
		visibility => '', owner => 'testing', person => '', source => 'new', source_uuid => '',
		appointment_uuid => '', version => 1, model => '{}', created => $now, modified => $now,
		timestamp => $now, server_time => $now, device => $device, ost => $now,
	);
	$row{$_} = $fields->{$_} foreach keys %{$fields};
	$row{'model'} = encode_json($row{'model'}) if ref $row{'model'} eq 'HASH';
	$db->query(
		'insert into office_document (uuid, kind, title, status, visibility, owner, person, source, source_uuid, appointment_uuid, version, model, created, modified, timestamp, server_time, device, ost) values (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
		map { $row{$_} } qw(uuid kind title status visibility owner person source source_uuid appointment_uuid version model created modified timestamp server_time device ost),
	);
	return $row{'uuid'};
}

my $d1 = document({ kind => 'writer', title => 'House report', version => 3, modified => ts(2026, 11, 7, 10),
	model => { schema => 1, blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'Alpha report text about testing and budgets.' } ] } ] } });
my $d2 = document({ kind => 'sheet', title => 'Testing budget', version => 2, modified => ts(2026, 11, 5, 10),
	model => { schema => 1, sheets => [ { name => 'Sheet 1', rows => [ [ 'Item', 'Total' ], [ 'Roof repair', 1200 ] ] } ] } });
my $d3 = document({ kind => 'slides', title => 'House plans', version => 1, modified => ts(2026, 11, 6, 10),
	model => { schema => 1, slides => [ { id => 's1', layout => 'title-body', notes => '', shapes => [ { id => 'x1', type => 'title', text => 'Kitchen remodel plans' } ] } ] } });
my $d5 = document({ kind => 'writer', title => 'Sealed letter', visibility => 'private', version => 1, modified => ts(2026, 11, 4, 10),
	model => { schema => 1, blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'Secret sealed words.' } ] } ] } });

$db->query('insert into office_revision (uuid, document_uuid, version, summary, model, export_path, timestamp, server_time, ost) values (?,?,?,?,?,?,?,?,?)',
	'rev-1', $d1, 1, 'created', encode_json({ schema => 1, blocks => [] }), '', ts(2026, 11, 1, 10), ts(2026, 11, 1, 10), ts(2026, 11, 1, 10));
$db->query('insert into office_revision (uuid, document_uuid, version, summary, model, export_path, timestamp, server_time, ost) values (?,?,?,?,?,?,?,?,?)',
	'rev-2', $d1, 3, 'save', encode_json({ schema => 1, blocks => [] }), '', ts(2026, 11, 7, 10), ts(2026, 11, 7, 10), ts(2026, 11, 7, 10));
$db->query('insert into office_asset (uuid, document_uuid, file, mime, size, sha256, timestamp, server_time, ost) values (?,?,?,?,?,?,?,?,?)',
	'asset-1', $d1, '/house/Testing/report.png', 'image/png', 1234, 'abc', $now, $now, $now);

local *subs::rightNow = sub { $now };

# ------------------------------------------------------------ office, spoken
my @office_questions = (
	[ 'List my office documents.', qr/Documents \(4\): Nov 07, 2026 House report \(writer document\)/ ],
	[ 'What is my latest spreadsheet?', qr/Most recent spreadsheets: Testing budget/ ],
	[ 'How many office documents do I have?', qr/^4 documents: writer documents \(2\), spreadsheets \(1\), presentations \(1\); active \(4\) by status; 1 private\./ ],
	[ 'Search my documents for alpha.', qr/1 match for alpha/ ],
	[ 'Read the house report document.', qr/^House report \(writer document, active, version 3/ ],
	[ 'What variables can the house report document resolve?', qr/House report variables: \$self->name/ ],
	[ 'What is the history of the house report document?', qr/History of House report \(2 revisions\): v3 save/ ],
	[ 'What assets does the house report document have?', qr/House report has 1 asset:/ ],
	[ 'Show my recent spreadsheets.', qr/Recent documents \(1\): Nov 05, 2026 Testing budget/ ],
	[ 'Show my presentations.', qr/Presentations \(1\): Nov 06, 2026 House plans/ ],
);
foreach my $case (@office_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_office_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'office', "office fast path handles: $text");
	like($r->{'speech'} // '', $expect, "office fast path answers: $text");
}
foreach my $text (
	'List my notes.',
	'Read my latest note.',
	'What tasks do I have?',
	'How many unread emails do I have?',
	'What are the latest headlines?',
	'Show my latest photo.',
	'How much money do I have left?',
	'What is on my shopping list?',
	'How is testing doing against its budget?',
) {
	my $r = eval { &subs::voice_funnel_office_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "office fast path declines: $text");
	my $p = eval { &subs::_voice_funnel_office_params($text, {}) };
	ok(!$p, "office parser declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('List my office documents.', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'office', 'the chain hands the documents question to office');
}
{
	my $r = eval { &subs::voice_funnel_fast('How many office documents do I have?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'office', 'the chain hands the counts question to office');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'office', 'a money question is not claimed by office');
}
{
	my $r = eval { &subs::voice_funnel_fast('How many unread emails do I have?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'office', 'a mail question is not claimed by office');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many office documents do I have?' }) };
	is($rule->{'action'} // '', 'office_query', 'the Guide rule routes the counts question');
	is($rule->{'params'}->{'mode'} // '', 'counts', 'as counts');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List my office documents.' }) };
	is($rule->{'action'} // '', 'office_query', 'the Guide rule routes the list question');
	is($rule->{'params'}->{'mode'} // '', 'list', 'as a list');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'List my notes.' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'office_query', 'the Guide rule leaves the notes question to notes');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What are the latest headlines?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'office_query', 'the Guide rule leaves headlines to news');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What tasks do I have?' }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'office_query', 'the Guide rule leaves tasks to tasks');
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-off-1', ?, 'act', 'list my office documents', 'Documents (4): Nov 07, 2026 House report (writer document).', 'office_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-off-2', ?, 'act', 'how many office documents do i have', '4 documents: writer documents (2), spreadsheets (1), presentations (1); active (4) by status; 1 private.', 'office_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'List my office documents.' }) };
	is($fast->{'action'} // '', 'office_query', 'a labelled office turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'list', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How many office documents do I have?' }) };
	is($fast->{'action'} // '', 'office_query', 'a labelled counts turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'counts', 'with counts from the extractor');
}

done_testing();

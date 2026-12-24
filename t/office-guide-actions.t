# tests-for: perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl perl/gb/13_voice_actions_media.pl t/fixtures/jawncode-app-actions.json lib/JawnOS/Controller/manager_office.pm perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    The Guide's office_app actions live through the app-action bridge:
#            documents, document (read one back), variables, create, import and
#            export run against the real office routes and store; the writes
#            read back through the document action and verify; a voice/screen
#            write still waits for confirmation; and the generated registry and
#            hand-written fallback carry the same verify clauses and speech.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use File::Temp qw(tempfile);
use Mojo::JSON qw(encode_json decode_json);
use JSON::PP ();
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;
use RepoSource qw(repo_root);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Controller/manager_office.pm';
require 'JawnOS/Domain/Clock.pm';

my $sandbox = sandbox();
make_path($sandbox);

my ($fh, $dbfile) = tempfile('jawnos-officeguide-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table office_document (uuid text, kind text, title text, status text, visibility text, owner text, person text, source text, source_uuid text, appointment_uuid text, version integer, model text, created text, modified text, timestamp text, server_time text, device text, ost text)');
$db->query('create table office_revision (uuid text, document_uuid text, version integer, summary text, model text, export_path text, timestamp text, server_time text, ost text)');
$db->query('create table office_asset (uuid text, document_uuid text, file text, mime text, size integer, sha256 text, timestamp text, server_time text, ost text)');
$db->query('create table cache (uuid text, timestamp text, server_time text, context text, app text, data text, device text, ost text)');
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
local *subs::clock_zone_house = sub { 'UTC' };

subs::preload($_) for qw(
	ui setting_grabber setting_setter rightNow device_setter log_writer
	db_query db_insert db_update db_delete random_string_creator media_path_allowed
);
my $now = ts(2026, 12, 24, 12, 0, 0);
local *subs::rightNow = sub { $now };
local *subs::device_setter = sub { 'device-guide' };
local *subs::setting_setter = sub { 1 };
local *subs::media_path_allowed = sub { my ($path) = @_; return index($path // '', $sandbox) == 0 ? 1 : 0; };
local *subs::private_revealed = sub { 0 };
local *subs::private_reachable_now = sub { 0 };
local *subs::app_private_now = sub { 0 };
local *Manager::help_app_visible = sub { 1 };
local *Manager::media_unlock_device = sub { 'device-guide' };
my @filed;
local *Manager::appointment_writer = sub { my ($c, $appt) = @_; push @filed, { %{ $appt || {} } }; return 1; };
local *Manager::text_area_context = sub { my ($s) = @_; return { raw => $s }; };
local *Manager::text_editor_variables = sub {
	return [ { name => '$self->name', value => 'Ada' }, { name => '$self->total', value => undef } ];
};
local *Manager::text_area_magic = sub {
	my ($text) = @_;
	my $out = $text;
	my $found = ($out =~ s/\$self->name;/Ada/g) ? 1 : undef;
	return ($out, $found);
};

my $csv = "$sandbox/guide_budget.csv";
write_file($csv, "Item,Amount\nRoof,1200\nPaint,300\n");

my $guide_confirm = 'off';
local *subs::setting_grabber = sub {
	my ($h) = @_;
	return $guide_confirm if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
	return '';
};

my $fake_app;
sub fake_controller {
	$fake_app ||= Mojolicious->new(quiet => 1);
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path('/manager/help/app');
	return $fake_app->build_controller($tx);
}
my $c = fake_controller();
my $fast = { _verify_attempts => 1, _verify_delay => 0 };
sub guide_call {
	my ($do, $params, $extra) = @_;
	my %opts = (%$fast, scope_app => 'office_app', %{ $extra || {} });
	return Manager::app_action_execute($c,
		{ action => 'app', app => 'office_app', do => $do, params => $params || {} }, \%opts);
}

# ---- the registry carries the verify clauses and the document read ----------
my $doc_row = help::app_action_find('office_app', 'document');
is(ref $doc_row eq 'HASH' ? ($doc_row->{'kind'} // '') : '', 'read', 'office_app document is a read action');
is(ref $doc_row eq 'HASH' ? ($doc_row->{'route'} // '') : '', '/manager/office_app/document', 'reading one document names its route');
is(ref $doc_row eq 'HASH' ? ($doc_row->{'method'} // '') : '', 'get', 'and is a GET');
ok(ref $doc_row eq 'HASH' && ref $doc_row->{'speech'} eq 'CODE', 'and speaks its answer');

my $create_row = help::app_action_find('office_app', 'create');
my $create_verify = ref $create_row eq 'HASH' ? $create_row->{'verify'} : undef;
is(ref $create_verify eq 'HASH' ? ($create_verify->{'do'} // '') : '', 'document', 'create reads the document back');
is(ref $create_verify eq 'HASH' ? ($create_verify->{'field'} // '') : '', 'document.uuid', 'by the returned uuid');
is(ref $create_verify eq 'HASH' ? ($create_verify->{'equals'} // '') : '', '$result.uuid', 'matching the write result');
is_deeply(ref $create_verify eq 'HASH' ? $create_verify->{'read_params'} : undef,
	{ uuid => '$result.uuid' }, 'create passes the uuid to the read');

my $import_row = help::app_action_find('office_app', 'import');
my $import_verify = ref $import_row eq 'HASH' ? $import_row->{'verify'} : undef;
is(ref $import_verify eq 'HASH' ? ($import_verify->{'do'} // '') : '', 'document', 'import reads the document back');
is(ref $import_verify eq 'HASH' ? ($import_verify->{'miss'} // '') : '', 'the imported document was not stored', 'with its own miss');

my $export_row = help::app_action_find('office_app', 'export');
my $export_verify = ref $export_row eq 'HASH' ? $export_row->{'verify'} : undef;
is(ref $export_verify eq 'HASH' ? ($export_verify->{'do'} // '') : '', 'document', 'export reads the document back');
is(ref $export_verify eq 'HASH' ? ($export_verify->{'field'} // '') : '', 'document.kind', 'checking it is a spreadsheet');
is(ref $export_verify eq 'HASH' ? ($export_verify->{'equals'} // '') : '', 'sheet', 'as a literal kind');

my ($gen_doc) = grep { ($_->{'app'} // '') eq 'office_app' && ($_->{'do'} // '') eq 'document' } @gb::app_actions_generated;
ok($gen_doc, 'the generated registry carries the document row');
my ($gen_create) = grep { ($_->{'app'} // '') eq 'office_app' && ($_->{'do'} // '') eq 'create' } @gb::app_actions_generated;
is_deeply($gen_create && $gen_create->{'verify'}, $create_verify, 'the generated create row carries its verify clause');
my $fixture_raw = read_file(repo_root() . '/t/fixtures/jawncode-app-actions.json');
my $fixture = eval { JSON::PP->new->utf8->decode($fixture_raw) };
my @fixture_caps = ref $fixture eq 'HASH' && ref $fixture->{'app_actions'} eq 'ARRAY' ? @{ $fixture->{'app_actions'} } : ();
my $has_fixture_doc = grep { ($_->{'name'} // '') eq 'office_app_document' } @fixture_caps;
ok($has_fixture_doc, 'the golden fixture carries office_app_document');

# ---- reads ---------------------------------------------------------------
my $list = guide_call('documents', {});
ok($list->{'ok'}, 'documents runs through the bridge');
is($list->{'speech'}, 'There are no saved Office documents.', 'an empty list says so');

# ---- a write waits for confirmation when the requirement is on -----------
$guide_confirm = 'on';
my $held = guide_call('create', { kind => 'writer', title => 'Held page' });
ok($held->{'confirm'}, 'a create is proposed, not run');
ok($held->{'staged'}, 'and held for confirmation');
ok(!$held->{'ok'}, 'while it waits it is not done');
my $after_held = guide_call('documents', {});
is($after_held->{'speech'}, 'There are no saved Office documents.', 'nothing was created while it waited');
$guide_confirm = 'off';

# ---- create, read back, list ---------------------------------------------
my $created = guide_call('create', { kind => 'sheet', title => 'Guide budget' });
ok($created->{'ok'}, 'create runs');
my $uuid = $created->{'data'}{'uuid'} // '';
ok(length $uuid, 'and returns the document uuid');
is($created->{'data'}{'created'}, 1, 'as a new document');
is($created->{'verified'}, 1, 'the create is verified from the app state');
is($created->{'observed'}{'document'}{'uuid'}, $uuid, 'the read-back saw the new document');
like($created->{'speech'}, qr/^Created the spreadsheet\./, 'the create speech names the kind');
like($created->{'speech'}, qr/Verified: document\.uuid is \Q$uuid\E\./, 'and says what was verified');

my $read = guide_call('document', { uuid => $uuid });
ok($read->{'ok'}, 'document reads one back');
is($read->{'data'}{'document'}{'title'}, 'Guide budget', 'with its title');
is($read->{'data'}{'document'}{'kind'}, 'sheet', 'and its kind');
is($read->{'data'}{'document'}{'version'}, 1, 'and its version');
is($read->{'speech'}, 'That is the spreadsheet "Guide budget" at version 1.', 'the read speech names it');

my $listed = guide_call('documents', {});
is($listed->{'speech'}, '1 saved Office document: Guide budget.', 'the list now names the created document');

my $vars = guide_call('variables', { uuid => $uuid });
ok($vars->{'ok'}, 'variables runs through the bridge');
is($vars->{'speech'}, 'I can fill 2 variables in that document.', 'and counts the variables it can fill');

# ---- import a CSV into a house spreadsheet -------------------------------
my $imported = guide_call('import', { file => $csv, title => 'Imported budget' });
ok($imported->{'ok'}, 'import runs');
my $imported_uuid = $imported->{'data'}{'uuid'} // '';
ok(length $imported_uuid, 'and returns the imported document uuid');
is($imported->{'data'}{'rows'}, 3, 'with the CSV row count (header included)');
is($imported->{'verified'}, 1, 'the import is verified from the app state');
is($imported->{'observed'}{'document'}{'uuid'}, $imported_uuid, 'the read-back saw the imported document');
is($imported->{'observed'}{'document'}{'source'}, 'import', 'as an import');
like($imported->{'speech'}, qr/^Imported the spreadsheet with 3 rows\./, 'the import speech counts the rows');
like($imported->{'speech'}, qr/Verified: document\.uuid is \Q$imported_uuid\E\./, 'and the verification');

my $listed2 = guide_call('documents', {});
like($listed2->{'speech'}, qr/^2 saved Office documents: Imported budget, Guide budget\./, 'the list shows both documents, newest first');

# ---- export a copy as CSV -------------------------------------------------
my $exported = guide_call('export', { uuid => $imported_uuid, format => 'csv' });
ok($exported->{'ok'}, 'export runs');
is($exported->{'data'}{'format'}, 'csv', 'as CSV');
like($exported->{'data'}{'data'} // '', qr/Roof,1200/, 'carrying the imported rows');
is($exported->{'verified'}, 1, 'the export is verified from the app state');
is($exported->{'observed'}{'document'}{'kind'}, 'sheet', 'reading the spreadsheet back');
like($exported->{'speech'}, qr/^Exported /, 'the export speech names the file');
like($exported->{'speech'}, qr/Verified: document\.kind is sheet\./, 'and the verification');

my $bad_export = guide_call('export', { uuid => 'no-such-document', format => 'csv' }, { _verify_attempts => 1 });
ok(!$bad_export->{'ok'}, 'an export of an unknown document is refused');

done_testing();

# tests-for: lib/JawnOS/Office/Store.pm templates/apps/office_app.html.ep public/js/manager/office/05_events.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office document history and conflict review: revisions carry a
#            conflict flag, the ribbon History panel lists them, conflict copies
#            are marked and Restore posts the version-checked restore route.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use JawnOS::Office::Store ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter log_writer
	db_query db_insert db_update db_delete random_string_creator media_path_allowed home
);

my $model = { schema => 1, blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'v1' } ] } ] };
my $created = JawnOS::Office::Store::office_document_create({
	kind => 'writer', title => 'History fixture', model => $model,
});
my $uuid = $created->{'uuid'} or BAIL_OUT('fixture document was not created');
my $saved = JawnOS::Office::Store::office_document_save(
	{ uuid => $uuid, model => $model }, 1, { summary => 'save two' },
);
ok($saved->{'ok'}, 'a second revision lands');

my $conflict = JawnOS::Office::Store::office_document_save_conflict(
	$uuid, { schema => 1, blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'conflict copy' } ] } ] }, 1,
);
ok($conflict->{'ok'}, 'a conflict copy is recorded');

my $revs = JawnOS::Office::Store::office_revision_list($uuid);
is(scalar @{$revs}, 3, 'the history lists both revisions and the conflict copy');
my ($marked) = grep { ($_->{'uuid'} // '') eq $conflict->{'uuid'} } @{$revs};
ok($marked, 'the conflict copy is in the list');
is($marked ? $marked->{'conflict'} : undef, 1, 'and carries the conflict flag');
ok((grep { !$_->{'conflict'} } @{$revs}), 'an ordinary revision is not a conflict');

# --- a revision is read and restored by its uuid ---------------------------
my ($ordinary_v1) = grep { ($_->{'version'} // 0) == 1 && !$_->{'conflict'} } @{$revs};
ok($ordinary_v1, 'the ordinary version 1 revision is listed');
ok(length($ordinary_v1->{'uuid'} // ''), 'it has its own revision uuid');
ok($ordinary_v1->{'uuid'} ne $conflict->{'uuid'}, 'the ordinary and conflict revisions have different uuids');
my $ordinary_row = JawnOS::Office::Store::office_revision_get_by_uuid($ordinary_v1->{'uuid'});
is($ordinary_row->{'model'}->{'blocks'}->[0]->{'runs'}->[0]->{'t'}, 'v1',
	'a revision read by uuid returns the exact ordinary row');
my $conflict_row = JawnOS::Office::Store::office_revision_get_by_uuid($conflict->{'uuid'});
is($conflict_row->{'model'}->{'blocks'}->[0]->{'runs'}->[0]->{'t'}, 'conflict copy',
	'and the conflict row by uuid');
my $restored = JawnOS::Office::Store::office_document_restore_by_revision($uuid, $ordinary_v1->{'uuid'}, 2);
ok($restored->{'ok'}, 'the ordinary revision restores by its uuid');
my $head = JawnOS::Office::Store::office_document_get($uuid);
is($head->{'model'}->{'blocks'}->[0]->{'runs'}->[0]->{'t'}, 'v1',
	'so a conflict copy sharing version 1 does not shadow the chosen ordinary revision');
is($head->{'version'}, 3, 'the restore appends a new head version');

# --- the ribbon History panel and restore route ------------------------------
my $template = slurp('templates/apps/office_app.html.ep');
like($template, qr/id="office_document_history"/, 'the ribbon carries a History control');
like($template, qr/id="office_history_panel"/, 'and a history panel');
my $js = slurp('public/js/manager/office/05_events.js');
like($js, qr/function officeHistoryOpen/, 'History loads the document revisions');
like($js, qr/url: '\/manager\/office_app\/document'/, 'from the document route');
like($js, qr/url: '\/manager\/office_app\/restore'/, 'and Restore posts the restore route');
like($js, qr/'data-revision': String\(rev\.uuid/, 'each history row carries its revision uuid');
like($js, qr/if \(revision\) \{ payload\.revision = revision; \} else \{ payload\.version = version; \}/,
	'Restore posts the revision uuid when present');
like($js, qr/var payload = \{ uuid: uuid, expected_version: head \}/,
	'with the uuid and expected head version');
like($js, qr/officeHistoryCurrentDoc\(\)/, 'the panel names the open document');
like($js, qr/jawnosT\('Conflict copy'\)/, 'a conflict copy is labelled');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Document history'/, 'the help topic names Document history');
like($help, qr/'Conflict copy'/, 'and the conflict label');
like($help, qr/Restore brings an older or conflict revision back as a new head/,
	'and explains Restore');
like(slurp('docs/office-roadmap.md'), qr/Conflict review landed:/, 'the roadmap records conflict review');

done_testing();

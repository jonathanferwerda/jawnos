# tests-for: lib/JawnOS/Office/Store.pm lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm templates/apps/office_app.html.ep public/js/manager/office/05_events.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office revision retention is a bounded setting (5-500, default 50):
#            prune honours it, exports and conflict copies survive past the
#            count, and the window's Revisions kept field saves it through the
#            retention route.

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

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter log_writer
	db_query db_insert db_update db_delete random_string_creator media_path_allowed home
);

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

is(JawnOS::Office::Store::office_revision_retain(), 50,
	'the default retention is 50 revisions');

for my $bad (0, 4, 501, 'abc', '-1', undef) {
	my $refused = JawnOS::Office::Store::office_revision_retain_set($bad);
	ok(!$refused->{'ok'}, "retention $bad is refused");
}
is(JawnOS::Office::Store::office_revision_retain(), 50,
	'a refused value leaves the default in place');

my $set = JawnOS::Office::Store::office_revision_retain_set(5);
ok($set->{'ok'}, 'retention 5 is accepted');
is($set->{'value'}, 5, 'and the answer names the saved count');
is(JawnOS::Office::Store::office_revision_retain(), 5, 'the store reads the saved count');

# --- pruning follows the setting ---------------------------------------------
my $blank = { schema => 1, blocks => [] };
my $doc = JawnOS::Office::Store::office_document_create({
	kind => 'writer', title => 'Retention fixture', model => $blank,
});
my $uuid = $doc->{'uuid'} or BAIL_OUT('the fixture document was not created');
for my $version (2 .. 12) {
	my $saved = JawnOS::Office::Store::office_document_save(
		{ uuid => $uuid, model => $blank }, $version - 1, { summary => "save $version" },
	);
	ok($saved->{'ok'}, "save $version lands");
}
my $revisions = JawnOS::Office::Store::office_revision_list($uuid);
is(scalar @{$revisions}, 5, 'twelve revisions prune down to the kept five');
is($revisions->[0]->{'version'}, 12, 'the newest revision is kept first');
is($revisions->[-1]->{'version'}, 8, 'and the oldest beyond the count is gone');

# --- exports and conflict copies outlive the count ---------------------------
my $doc2 = JawnOS::Office::Store::office_document_create({
	kind => 'writer', title => 'Protected revisions', model => $blank,
});
my $uuid2 = $doc2->{'uuid'} or BAIL_OUT('the second fixture document was not created');
my $exported = JawnOS::Office::Store::office_document_save(
	{ uuid => $uuid2, model => $blank }, 1,
	{ summary => 'exported copy', export_path => '/tmp/office-export.txt' },
);
ok($exported->{'ok'}, 'a save can name an export path');
for my $version (3 .. 12) {
	my $saved = JawnOS::Office::Store::office_document_save(
		{ uuid => $uuid2, model => $blank }, $version - 1, { summary => "save $version" },
	);
	ok($saved->{'ok'}, "protected save $version lands");
}
my $conflict = JawnOS::Office::Store::office_document_save_conflict($uuid2, $blank, 2);
ok($conflict->{'ok'}, 'a conflict copy is recorded');
for my $version (13 .. 17) {
	my $saved = JawnOS::Office::Store::office_document_save(
		{ uuid => $uuid2, model => $blank }, $version - 1, { summary => "save $version" },
	);
	ok($saved->{'ok'}, "protected save $version lands");
}
my $kept = JawnOS::Office::Store::office_revision_list($uuid2);
is(scalar @{$kept}, 7, 'five ordinary revisions plus the export and the conflict copy remain');
ok((grep { ($_->{'export_path'} // '') eq '/tmp/office-export.txt' } @{$kept}),
	'the exported revision survives past the count');
ok((grep { ($_->{'summary'} // '') =~ /^conflict/ } @{$kept}),
	'the conflict copy survives past the count');
my $restored = JawnOS::Office::Store::office_revision_retain_set(50);
ok($restored->{'ok'}, 'retention can be set back to the default');

# --- the route, window field and help topic carry the setting ---------------
like(slurp('lib/JawnOS/Routes/manager_office.pm'),
	qr/\[99984, 'post', '\/manager\/office_app\/retention', 'action_99984'\]/,
	'the retention route is registered');
like(slurp('lib/JawnOS/Controller/manager_office.pm'),
	qr/sub action_99984\b/,
	'and the controller defines it');
like(slurp('templates/apps/office_app.html.ep'),
	qr/id="office_retention"[^>]*min="5" max="500"/,
	'the Office side panel has the bounded Revisions kept field');
like(slurp('public/js/manager/office/05_events.js'),
	qr/\$\(document\)\.on\('change', '#office_retention'/,
	'a change saves the field through the route');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Revisions kept'/, 'the help topic names the Revisions kept control');
like($help, qr/5 to 500, 50 by default/, 'and states the bounds and the default');
like(slurp('docs/office-roadmap.md'), qr/revision_retain/,
	'the roadmap records the setting');

done_testing();

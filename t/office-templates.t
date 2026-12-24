# tests-for: lib/JawnOS/Office/Store.pm lib/JawnOS/Controller/manager_office.pm lib/JawnOS/Routes/manager_office.pm templates/apps/office_app.html.ep public/js/manager/office/05_events.js perl/help/topics_apps.pl docs/office-roadmap.md
# covers:    Office templates: a document can be saved as a template, templates
#            stay out of the saved-documents list, a fresh active document is
#            created from a template with a copied model, and a private document
#            cannot become a template. The Files panel lists and saves them.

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

my $model = {
	schema => 1,
	blocks => [ { id => 'b1', type => 'p', runs => [ { t => 'Hello template' } ] } ],
};
my $created = JawnOS::Office::Store::office_document_create({
	kind => 'writer', title => 'Letter source', model => $model,
});
my $doc_uuid = $created->{'uuid'} or BAIL_OUT('source document was not created');

my $saved = JawnOS::Office::Store::office_document_save_template($doc_uuid, 'Welcome letter');
ok($saved->{'ok'}, 'a document can be saved as a template');
ok(length($saved->{'uuid'} // ''), 'and the template gets its own uuid');
is($saved->{'kind'}, 'writer', 'the template keeps the document kind');
is($saved->{'title'}, 'Welcome letter', 'and the asked title');

my $templates = JawnOS::Office::Store::office_template_list();
is(scalar @{$templates}, 1, 'one template is listed');
is($templates->[0]->{'uuid'}, $saved->{'uuid'}, 'the listed template is the saved one');
ok(!exists $templates->[0]->{'model'}, 'the template list carries metadata, not the model');

my $documents = JawnOS::Office::Store::office_document_list();
ok((grep { $_->{'uuid'} eq $doc_uuid } @{$documents}), 'the source document is still listed');
ok(!(grep { $_->{'uuid'} eq $saved->{'uuid'} } @{$documents}),
	'and the template stays out of the saved-documents list');

my $made = JawnOS::Office::Store::office_document_new_from_template($saved->{'uuid'}, 'For Ada');
ok($made->{'ok'}, 'a new document can be created from a template');
is($made->{'kind'}, 'writer', 'with the template kind');
is($made->{'title'}, 'For Ada', 'and the asked title');
my $new_doc = JawnOS::Office::Store::office_document_get($made->{'uuid'});
is($new_doc->{'status'}, 'active', 'the new document is active, not a template');
is($new_doc->{'source'}, 'template', 'and records its source');
is($new_doc->{'source_uuid'}, $saved->{'uuid'}, 'naming the template');
is($new_doc->{'model'}->{'blocks'}->[0]->{'runs'}->[0]->{'t'}, 'Hello template',
	'and carries the template model');
my $tpl_model = JawnOS::Office::Store::office_document_get($saved->{'uuid'})->{'model'};
$new_doc->{'model'}->{'blocks'}->[0]->{'runs'}->[0]->{'t'} = 'changed';
is($tpl_model->{'blocks'}->[0]->{'runs'}->[0]->{'t'}, 'Hello template',
	'the template model is a copy, not shared with the new document');

my $fallback = JawnOS::Office::Store::office_document_new_from_template($saved->{'uuid'}, '');
is($fallback->{'title'}, 'Welcome letter', 'a blank title falls back to the template title');
my $not_template = JawnOS::Office::Store::office_document_new_from_template($doc_uuid, 'x');
ok(!$not_template->{'ok'}, 'an ordinary document cannot be used as a template');
my $missing = JawnOS::Office::Store::office_document_new_from_template('no-such-template', 'x');
ok($missing->{'not_found'}, 'an unknown template is not found');

my $private = JawnOS::Office::Store::office_document_create({
	kind => 'writer', title => 'Secret', model => $model, visibility => 'private',
});
my $private_tpl = JawnOS::Office::Store::office_document_save_template($private->{'uuid'}, 'Leak');
ok(!$private_tpl->{'ok'}, 'a private document cannot be saved as a template');
like($private_tpl->{'error'} // '', qr/private/, 'with a reason that says private');

# --- the routes, panel and help carry templates -----------------------------
my $routes = slurp('lib/JawnOS/Routes/manager_office.pm');
like($routes, qr/\[99986, 'get', '\/manager\/office_app\/templates'/, 'the templates list route is registered');
like($routes, qr/\[99987, 'post', '\/manager\/office_app\/template', 'action_99987'\]/, 'the save-template route is registered');
like($routes, qr/\[99988, 'post', '\/manager\/office_app\/template_new'/, 'the create-from-template route is registered');
my $controller = slurp('lib/JawnOS/Controller/manager_office.pm');
like($controller, qr/sub action_99986\b[\s\S]*office_template_list/, 'the list action calls the store');
like($controller, qr/sub action_99987\b[\s\S]*office_document_save_template/, 'the save action calls the store');
like($controller, qr/sub action_99988\b[\s\S]*office_document_new_from_template/, 'the new action calls the store');
my $template = slurp('templates/apps/office_app.html.ep');
like($template, qr/id="office_template_list"/, 'the Files panel has a template list');
like($template, qr/id="office_template_save"/, 'and a Save as template control');
my $js = slurp('public/js/manager/office/05_events.js');
like($js, qr/function officeTemplatePopulate/, 'the panel loads templates');
like($js, qr/url: '\/manager\/office_app\/template_new'/, 'and creates from a template');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Save as template'/, 'the help topic names Save as template');
like($help, qr/a private document cannot become a template/i, 'and states the private rule');
like(slurp('docs/office-roadmap.md'), qr/Templates landed too:/, 'the roadmap records templates');

done_testing();

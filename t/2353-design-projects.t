#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design.pm lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm lib/JawnOS/Domain/Loader.pm public/js/manager/design/07_projects.js public/js/manager/design.js templates/design.html.ep docs/design-roadmap.md
# covers:    Design project library (Studio-style load/save/delete/list/last):
#            design_project_list/load/save/delete/last over appointments type='design',
#            the shared Marker session kept on each project, the controller actions
#            44908-44912, routes, Loader map, the 07_projects.js panel and template hooks.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();

my $root = "$FindBin::Bin/..";

package FakeResult;
sub new { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
sub hashes { return [ @{ $_[0]->{'rows'} } ] }
sub hash { my ($self) = @_; return $self->{'rows'}[0] }

package FakeController;
sub new {
	my ($class, %params) = @_;
	return bless { params => \%params, rendered => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}{$name};
}
sub render {
	my ($self, %args) = @_;
	$self->{'rendered'} = \%args;
	return;
}

package Manager;
use Mojo::JSON qw(decode_json encode_json);
sub appointment_writer {
	my ($c, $write) = @_;
	$main::APPOINTMENTS{ $write->{'uuid'} } = { %{$write} };
	return $write;
}

package main;

require "$root/lib/JawnOS/Domain/Design.pm";
require JawnOS::Domain::Loader;
require "$root/lib/JawnOS/Controller/manager_design.pm";

our %APPOINTMENTS;
our %SETTINGS;
my $UUID_SEQ = 0;

local *subs::rightNow = sub { return 1767225600000 };
local *subs::random_string_creator = sub { $UUID_SEQ++; return 'design-project-' . $UUID_SEQ };
local *subs::db_query = sub {
	my ($sql, @args) = @_;
	if ($sql =~ /from appointments where type = \? order by server_time desc/i) {
		my $type = $args[0];
		return FakeResult->new([ map { { %{$APPOINTMENTS{$_}} } }
			grep { ($APPOINTMENTS{$_}{'type'} // '') eq $type }
			sort keys %APPOINTMENTS ]);
	}
	if ($sql =~ /from appointments where uuid = \? and type = \?/i) {
		my ($uuid, $type) = @args;
		my $row = $APPOINTMENTS{$uuid};
		return FakeResult->new($row && ($row->{'type'} // '') eq $type ? [ { %{$row} } ] : []);
	}
	return FakeResult->new([]);
};
local *subs::db_update = sub {
	my ($table, $data, $where) = @_;
	if ($table eq 'appointments' && ref $where eq 'HASH' && $where->{'uuid'} && $APPOINTMENTS{ $where->{'uuid'} }) {
		$APPOINTMENTS{ $where->{'uuid'} } = { %{ $APPOINTMENTS{ $where->{'uuid'} } }, %$data };
		return 1;
	}
	return 0;
};
local *subs::db_delete = sub {
	my ($table, $where) = @_;
	if ($table eq 'appointments' && ref $where eq 'HASH' && $where->{'uuid'}) {
		delete $APPOINTMENTS{ $where->{'uuid'} };
		return 1;
	}
	return 0;
};
local *subs::setting_setter = sub {
	my ($p) = @_;
	$SETTINGS{ ($p->{'app'} // '') . '|' . ($p->{'setting'} // '') } = $p->{'value'};
	return 1;
};
local *subs::setting_grabber = sub {
	my ($p) = @_;
	return $SETTINGS{ ($p->{'app'} // '') . '|' . ($p->{'setting'} // '') };
};
local *subs::design_save = sub {
	my ($uuid, $doc) = @_;
	$uuid = 'sess-made' unless defined $uuid && length $uuid;
	return {
		session => { uuid => $uuid, app => 'marker', layers => [ { kind => 'raster', ref => 'layer:0', image => 'data:image/png;base64,AAAA' } ] },
		document => $doc
	};
};
local *subs::design_load = sub {
	my ($uuid) = @_;
	return {
		session => { uuid => $uuid, app => 'marker', name => 'Shared drawing', layers => [ { kind => 'raster', ref => 'layer:0', image => 'data:image/png;base64,AAAA' } ] },
		document => { version => 1 }
	};
};

# --- an empty library -------------------------------------------------------
is_deeply(subs::design_project_list(), [], 'an empty library lists no projects');
is(subs::design_project_last()->{'ok'}, 0, 'no last project at first');
is(subs::design_project_last()->{'error'}, 'no_project', 'the last-project refusal names no_project');
is(subs::design_project_load('nope')->{'error'}, 'no_project', 'loading an unknown project is refused');

# --- save a new project -----------------------------------------------------
my $doc = {
	version => 1, name => 'Porch', pack => 'house', units => { display => 'cm' },
	entities => [ { type => 'wall', id => 'w1', props => { thickness_mm => 100 } } ]
};
my $saved = subs::design_project_save('', 'Porch', $doc, session_uuid => 'sess-1', timestamp => 1767225600000);
ok($saved->{'ok'}, 'a new design project saves');
is($saved->{'uuid'}, 'design-project-1', 'a new project gets a minted uuid');
is($saved->{'name'}, 'Porch', 'the name is kept');
is($saved->{'document'}{'name'}, 'Porch', 'the document carries the project name');
is($saved->{'session_uuid'}, 'sess-1', 'the shared Marker session is kept');
is(scalar @{ $saved->{'projects'} }, 1, 'the save answer carries the project list');
is($APPOINTMENTS{'design-project-1'}{'type'}, 'design', 'the row is an appointments design row');
is($APPOINTMENTS{'design-project-1'}{'app'}, 'Porch', 'the row carries the name');
my $payload = JSON::PP::decode_json($APPOINTMENTS{'design-project-1'}{'data'});
is($payload->{'document'}{'pack'}, 'house', 'the row data carries the document');
is($payload->{'session'}, 'sess-1', 'the row data carries the shared session');
is($SETTINGS{'design|last_project'}, 'design-project-1', 'the design last_project setting is updated');

# --- list and load ----------------------------------------------------------
my $list = subs::design_project_list();
is(scalar @{$list}, 1, 'the list has the saved project');
is($list->[0]{'uuid'}, 'design-project-1', 'the list names the project uuid');
is($list->[0]{'name'}, 'Porch', 'the list names the project');
my $loaded = subs::design_project_load('design-project-1');
ok($loaded->{'ok'}, 'the saved project loads');
is($loaded->{'document'}{'entities'}[0]{'id'}, 'w1', 'the document round-trips');
is($loaded->{'session_uuid'}, 'sess-1', 'the load returns the shared session');
is(scalar @{ $loaded->{'layers'} }, 1, 'the shared session layers come back for the underlay');
is($loaded->{'layers'}[0]{'kind'}, 'raster', 'the underlay layer is a raster layer');
my $last = subs::design_project_last();
ok($last->{'ok'}, 'the last project answers');
is($last->{'uuid'}, 'design-project-1', 'the last project is the loaded one');
is($last->{'name'}, 'Porch', 'the last project names the design');

# --- update an existing project ---------------------------------------------
my $again = subs::design_project_save('design-project-1', 'Porch v2',
	{ version => 1, name => 'ignored', entities => [ { type => 'wall', id => 'w2' } ] },
	session_uuid => 'sess-1', timestamp => 1767225700000);
ok($again->{'ok'}, 'an existing project saves');
is($again->{'uuid'}, 'design-project-1', 'the update keeps the project uuid');
is($again->{'document'}{'name'}, 'Porch v2', 'the update renames the document');
is($APPOINTMENTS{'design-project-1'}{'app'}, 'Porch v2', 'the row is updated');
is(scalar @{ $again->{'projects'} }, 1, 'the update does not add a second project');

# --- a second project, then delete ------------------------------------------
my $second = subs::design_project_save('', 'Bench', { version => 1, entities => [] }, session_uuid => 'sess-2', timestamp => 1767225800000);
ok($second->{'ok'}, 'a second project saves');
is($second->{'uuid'}, 'design-project-2', 'the second project has its own uuid');
is(scalar @{ $second->{'projects'} }, 2, 'the library lists both projects');
my $loaded_first = subs::design_project_load('design-project-1');
is($SETTINGS{'design|last_project'}, 'design-project-1', 'loading sets the last project');
my $deleted = subs::design_project_delete('design-project-1');
ok($deleted->{'ok'}, 'the project deletes');
is(scalar @{ $deleted->{'projects'} }, 1, 'the list drops the deleted project');
is($deleted->{'projects'}[0]{'name'}, 'Bench', 'the remaining project is the Bench');
is($SETTINGS{'design|last_project'}, '', 'deleting the last project clears the setting');
is(subs::design_project_delete('design-project-1')->{'error'}, 'no_project', 'deleting an unknown project is refused');

# --- the Loader maps every project sub --------------------------------------
for my $sub (qw(design_project_list design_project_load design_project_save design_project_delete design_project_last design_project_row design_project_payload)) {
	ok(subs::provides($sub), "the Loader maps $sub");
}

# --- the controller actions 44908-44912 -------------------------------------
my $fc_save = FakeController->new(
	name => 'Deck',
	document => JSON::PP::encode_json({ version => 1, entities => [ { type => 'beam', id => 'b1' } ] }),
	session_uuid => 'sess-3',
	timestamp => 1767225900000
);
Manager::action_44908($fc_save);
my $save_out = $fc_save->{'rendered'} ? $fc_save->{'rendered'}{'json'} : undef;
ok(ref $save_out eq 'HASH' && $save_out->{'ok'}, 'POST /manager/design/project/save answers ok');
is($save_out->{'uuid'}, 'design-project-3', 'the controller save mints a project uuid');
is($save_out->{'name'}, 'Deck', 'the controller save keeps the name');
is($save_out->{'document'}{'entities'}[0]{'id'}, 'b1', 'the controller save returns the document');

my $fc_list = FakeController->new();
Manager::action_44909($fc_list);
my $list_out = $fc_list->{'rendered'} ? $fc_list->{'rendered'}{'json'} : undef;
ok(ref $list_out eq 'HASH' && $list_out->{'ok'}, 'GET /manager/design/projects answers ok');
is(scalar @{ $list_out->{'projects'} || [] }, 2, 'the controller list carries both projects');

my $fc_load = FakeController->new(uuid => 'design-project-3');
Manager::action_44910($fc_load);
my $load_out = $fc_load->{'rendered'} ? $fc_load->{'rendered'}{'json'} : undef;
ok(ref $load_out eq 'HASH' && $load_out->{'ok'}, 'GET /manager/design/project/load answers ok');
is($load_out->{'document'}{'entities'}[0]{'id'}, 'b1', 'the controller load returns the document');
is($load_out->{'session_uuid'}, 'sess-3', 'and its shared session');

my $fc_last = FakeController->new();
Manager::action_44912($fc_last);
my $last_out = $fc_last->{'rendered'} ? $fc_last->{'rendered'}{'json'} : undef;
ok(ref $last_out eq 'HASH' && $last_out->{'ok'}, 'GET /manager/design/last_project answers ok');
is($last_out->{'uuid'}, 'design-project-3', 'the last-project route names the loaded project');

my $fc_del = FakeController->new(uuid => 'design-project-3');
Manager::action_44911($fc_del);
my $del_out = $fc_del->{'rendered'} ? $fc_del->{'rendered'}{'json'} : undef;
ok(ref $del_out eq 'HASH' && $del_out->{'ok'}, 'POST /manager/design/project/delete answers ok');
is(scalar @{ $del_out->{'projects'} || [] }, 1, 'the controller delete returns the remaining list');

my $fc_bad = FakeController->new(name => 'No document');
Manager::action_44908($fc_bad);
my $bad_out = $fc_bad->{'rendered'} ? $fc_bad->{'rendered'}{'json'} : undef;
ok(ref $bad_out eq 'HASH' && !$bad_out->{'ok'}, 'the project save refuses a missing document');
is($bad_out->{'error'}, 'no_document', 'and names no_document');

# --- routes, template and JS pins -------------------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
like($routes, qr/\[44908, 'post', '\/manager\/design\/project\/save', 'action_44908'\]/, 'the project save route is registered');
like($routes, qr/\[44909, 'get', '\/manager\/design\/projects', 'action_44909'\]/, 'the projects list route is registered');
like($routes, qr/\[44910, 'get', '\/manager\/design\/project\/load', 'action_44910'\]/, 'the project load route is registered');
like($routes, qr/\[44911, 'post', '\/manager\/design\/project\/delete', 'action_44911'\]/, 'the project delete route is registered');
like($routes, qr/\[44912, 'get', '\/manager\/design\/last_project', 'action_44912'\]/, 'the last-project route is registered');

my $js = read_file("$root/public/js/manager/design/07_projects.js");
like($js, qr{/manager/design/project/save}, 'the projects part posts to the project save route');
like($js, qr{/manager/design/projects}, 'the projects part lists saved projects');
like($js, qr{/manager/design/project/load}, 'the projects part opens a saved project');
like($js, qr{/manager/design/project/delete}, 'the projects part deletes a project');
like($js, qr/function designProjectSave\(/, 'the projects part defines designProjectSave');
like($js, qr/function designProjectOpen\(/, 'the projects part defines designProjectOpen');
like($js, qr/function designProjectDelete\(/, 'the projects part defines designProjectDelete');
like($js, qr/function designProjectsRefresh\(/, 'the projects part defines designProjectsRefresh');
like($js, qr/design_projects_dialog/, 'the projects part wires the Open dialog');
like($js, qr/design_project_open_button/, 'the right-rail project rows open a project');
like($js, qr/aria-label="' \+ designProjectEscape\(del_label\)/, 'the project delete button has an accessible name');
my $shell = read_file("$root/public/js/manager/design/00_shell.js");
my $chat_restores = () = $shell =~ /designConsultantRestoreLog\(\)/g;
cmp_ok($chat_restores, '>=', 2, 'the shell restores the chat log when a design loads and on New');

my $manifest = read_file("$root/public/js/manager/design.js");
like($manifest, qr/07_projects\.js/, 'the manifest names 07_projects.js');
my $template = read_file("$root/templates/design.html.ep");
for my $hint ('Save this design as a project', 'Open a saved design project', 'Close this list') {
	like($template, qr/hint="\Q$hint\E"/, "the template carries the project control: $hint");
}
like($template, qr/id="design_project_save"/, 'the template carries Save project');
like($template, qr/id="design_project_open"/, 'the template carries Open project');
like($template, qr/id="design_projects"/, 'the template carries the right-rail Projects list');
like($template, qr/id="design_projects_dialog"/, 'the template carries the Studio-style Open dialog');
like($template, qr/id="design_projects_list"/, 'the dialog carries the project list');
like($template, qr/id="design_project"[^>]*value=""/, 'the template carries the current project uuid input');
like($js, qr/returnFocus/, 'the project dialog remembers where focus returns');
like($js, qr/aria-hidden', 'false'/, 'opening the project dialog clears aria-hidden');
like($js, qr/aria-hidden', 'true'/, 'closing the project dialog sets aria-hidden');
like($js, qr/e\.key === 'Tab'/, 'the project dialog traps Tab');
like($js, qr/e\.shiftKey \&\& document\.activeElement === first/, 'Shift+Tab wraps to the last control');
like($js, qr/e\.key === 'ArrowDown'/, 'the project dialog handles ArrowDown');
like($js, qr/e\.key === 'ArrowUp'/, 'the project dialog handles ArrowUp');
like($js, qr/e\.key === 'Home'/, 'the project dialog handles Home');
like($js, qr/e\.key === 'End'/, 'the project dialog handles End');
like($js, qr/back\.focus\(\)|trigger\.focus\(\)/, 'closing the project dialog restores focus to Open project');
like($js, qr/aria-expanded', left \? 'false' : 'true'/, 'the left rail toggle reflects aria-expanded');
like($js, qr/aria-expanded', right \? 'false' : 'true'/, 'the right rail toggle reflects aria-expanded');
like($template, qr/id="design_project_open"[^>]*aria-expanded="false"[^>]*aria-controls="design_projects_dialog"/, 'Open project names the dialog it opens');
like($template, qr/id="design_project_open"[^>]*aria-haspopup="dialog"/, 'Open project announces a dialog');
like($template, qr/id="design_projects_dialog"[^>]*aria-labelledby="design_projects_title"/, 'the dialog is labelled by its title');
like($template, qr/id="design_projects_dialog"[^>]*aria-hidden="true"/, 'the closed dialog starts aria-hidden');

my $roadmap = read_file("$root/docs/design-roadmap.md");
like($roadmap, qr/project\/save.*44908/s, 'the design roadmap names the project save route');
like($roadmap, qr/design_project_/, 'the design roadmap names the design_project helpers');

done_testing();

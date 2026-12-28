# tests-for: scripts/project_harness.pl scripts/where.pl lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Routes/manager_misc11.pm lib/JawnOS/Manager/Part29.pm templates/apps/ide_agent.html.ep templates/ide.html.ep templates/configure/plat_setting_list.html.ep perl/help/topics_apps.pl public/js/manager/ide.js public/js/manager/ide_agent.js
# covers:    the coding project registry (saved projects, the built-in jawnos
#            project, legacy *_location imports, longest-prefix lookup), the
#            plain-project instruction pack in the system prompt, the project
#            save route and picker plumbing, and project_harness.pl giving a
#            foreign folder its own where.pl/code_index.pl/AGENTS.md.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";

require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;
require './perl/help.pl';
require "$root/lib/JawnOS/Manager/Part29.pm";

{
	no warnings 'redefine';
	*Manager::coding_path = sub { &subs::coding_path(@_) };
	*Manager::coding_repo = sub { $root };
}

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

# --- the registry --------------------------------------------------------------
subtest 'projects save, list, resolve by prefix and remove' => sub {
	my %settings;
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($o) = @_; return $settings{ $o->{'setting'} }; };
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$settings{ $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$ENV{'HOME'} // '/tmp'};
		return $p;
	};
	local *subs::format_name = sub { my ($s) = @_; $s =~ s/_/ /g; return ucfirst $s; };
	local *subs::device_setter = sub { 'local' };
	local *subs::misc_setting_list = sub { {} };

	my $list = &subs::coding_project_list();
	is(scalar @{$list}, 1, 'with nothing saved the list is the built-in project');
	is($list->[0]->{'name'}, 'jawnos', 'the built-in project is jawnos');
	is($list->[0]->{'kind'}, 'jawnos', 'and it carries the house instruction pack');
	is($list->[0]->{'base_ref'}, 'origin/working', 'branching from origin/working as before');

	my $dir = tempdir(CLEANUP => 1);
	my $rec = &subs::coding_project_save({
		name => 'Widget App!', label => 'Widget', path => $dir,
		base_ref => 'main', kind => 'plain', test_command => 'make test',
	});
	ok($rec, 'a plain project on a real folder saves');
	is($rec->{'name'}, 'widget-app', 'its name is slugified');
	is($rec->{'kind'}, 'plain', 'with the plain pack');
	is($rec->{'test_command'}, 'make test', 'and its test command');

	is(&subs::coding_project_save({ name => 'nope', path => "$dir/missing" }), '',
		'a folder that does not exist will not save');

	$list = &subs::coding_project_list();
	ok((grep { $_->{'name'} eq 'widget-app' } @{$list}), 'the saved project lists');
	my $found = &subs::coding_project_for_path("$dir/src/deep");
	is(($found || {})->{'name'}, 'widget-app', 'a subfolder resolves to its project');
	ok(!defined &subs::coding_project_for_path('/definitely/not/here'), 'an unrelated folder is in no project');

	is(&subs::coding_project_remove('jawnos'), 0, 'the built-in project cannot be removed');
	is(&subs::coding_project_remove('widget-app'), 1, 'a saved project removes');
	ok(!(grep { $_->{'name'} eq 'widget-app' } @{&subs::coding_project_list()}), 'and stops listing');
};

subtest 'legacy location folders import as plain projects' => sub {
	my %settings;
	my $dir = tempdir(CLEANUP => 1);
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($o) = @_; return $settings{ $o->{'setting'} }; };
	local *subs::setting_setter = sub { $settings{ $_[0]->{'setting'} } = $_[0]->{'value'}; return 1; };
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$ENV{'HOME'} // '/tmp'};
		return $p;
	};
	local *subs::format_name = sub { my ($s) = @_; $s =~ s/_/ /g; return ucfirst $s; };
	local *subs::device_setter = sub { 'local' };
	local *subs::misc_setting_list = sub { { local => { photo_location => $dir, other => 'x' } } };

	my $list = &subs::coding_project_list();
	my ($imported) = grep { $_->{'name'} eq 'photo' } @{$list};
	ok($imported, 'a *_location row appears as a project');
	is($imported->{'kind'}, 'plain', 'as a plain project');
	is($imported->{'path'}, $dir, 'at its configured folder');
};

# --- cloudsync registration ------------------------------------------------------
subtest 'a project folder registers with CloudSync for the roomy devices' => sub {
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/jawnos");
	my @regs;
	my @peer_calls;
	eval 'package FakeMinion1398; sub enqueue { shift; $FakeMinion1398::args = [@_]; return 42; }';
	no warnings 'redefine';
	local *subs::cloud_sync_base_for = sub { 'projects/x' };
	local *subs::cloud_sync_totals = sub { { bytes => 0 } };
	local *subs::cloud_sync_space_rows = sub {
		[ { uuid => 'd1', hostname => 'laptop', signatorial => 's1', ok => 1 },
			{ uuid => 'd2', hostname => 'phone', signatorial => 's2', ok => 0, error => 'no room' } ];
	};
	local *subs::cloud_sync_self_row = sub { { uuid => 'self', signatorial => 'me', hostname => 'dev' } };
	local *subs::cloud_sync_register_peer = sub { push @peer_calls, [@_]; return { status => 'ok' }; };
	local *subs::cloud_sync_registrations_modify = sub { my $code = shift; $code->(\@regs); return 1; };
	local *subs::minion_grabber = sub { bless {}, 'FakeMinion1398' };

	my $res = &subs::coding_project_cloudsync_register($dir);
	is($res->{'ok'}, 1, 'the folder registers') or diag explain $res;
	is($res->{'base'}, 'projects/x', 'under its home-relative base');
	is_deeply($res->{'devices'}, ['laptop'], 'for the device with room');
	like($res->{'errors'}[0], qr/phone: no room/, 'refusing the full one by name');
	is(scalar @regs, 1, 'one registration is kept');
	is($regs[0]{'path'}, $dir, 'for the folder path');
	is($regs[0]{'devices'}[0]{'hostname'}, 'laptop', 'naming the chosen device');
	is(scalar @peer_calls, 1, 'the peer was told to hold it');
	is($peer_calls[0][1], 'projects/x', 'under the same base there');
	is($FakeMinion1398::args->[1][0]{'collect'}, 1, 'and the first collect pass is queued');

	{
		no warnings 'redefine';
		local *subs::cloud_sync_base_for = sub { '' };
		my $bad = &subs::coding_project_cloudsync_register($dir);
		is($bad->{'ok'}, 0, 'a folder with no base does not register');
		like($bad->{'error'}, qr/inside your home/, 'saying only a home folder can sync');
	}
};

# --- the instruction pack --------------------------------------------------------
subtest 'a plain project gets its own pack, jawnos keeps the house one' => sub {
	my %settings;
	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/AGENTS.md", "PROJECTRULES fixture words.\n");
	no warnings 'redefine';
	local *subs::setting_grabber = sub { my ($o) = @_; return $settings{ $o->{'setting'} }; };
	local *subs::setting_setter = sub { $settings{ $_[0]->{'setting'} } = $_[0]->{'value'}; return 1; };
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$ENV{'HOME'} // '/tmp'};
		return $p;
	};
	local *subs::format_name = sub { my ($s) = @_; $s =~ s/_/ /g; return ucfirst $s; };
	local *subs::device_setter = sub { 'local' };
	local *subs::misc_setting_list = sub { {} };

	&subs::coding_project_save({ name => 'widget-app', label => 'Widget', path => $dir,
		base_ref => 'main', kind => 'plain', test_command => 'make test' });

	my $folder = $dir;
	local *subs::coding_conversation_folder = sub { $folder };
	my $plain = Manager::coding_system_prompt('widget-thread', { phase => 'write' });
	like($plain, qr/PROJECTRULES/, 'the project\'s own protocols come first');
	unlike($plain, qr/never tests_for --staged/, 'with no house test-picker override');
	like($plain, qr/plain \(non-JawnOS\) project/, 'saying it is a plain project');
	like($plain, qr/make test/, 'and naming its test command');
	like($plain, qr/scripts\/where\.pl/, 'and pointing at the project locator');

	$folder = &subs::home('~/jawnos');
	my $house = Manager::coding_system_prompt('house-thread', { phase => 'write' });
	like($house, qr/never tests_for --staged/, 'the house project keeps the house pack');
};

subtest 'sibling checkouts are built-in projects and resolve as path roots' => sub {
	my $home = tempdir(CLEANUP => 1);
	my $app = "$home/jawnos-app/termux-app";
	my $site = "$home/jawnos-website";
	make_path("$app/.git", "$home/jawnos-app/worktrees/t1", "$site/.git");
	no warnings 'redefine';
	local *subs::setting_grabber = sub { undef };
	local *subs::setting_setter = sub { 1 };
	local *subs::home = sub {
		my ($p) = @_;
		$p = '' unless defined $p;
		$p =~ s{^~}{$home};
		return $p;
	};
	local *subs::format_name = sub { $_[0] };
	local *subs::device_setter = sub { 'local' };
	local *subs::misc_setting_list = sub { {} };
	local *subs::coding_repo = sub { "$home/jawnos" };

	my $list = &subs::coding_project_list();
	my ($a) = grep { $_->{'name'} eq 'jawnos-app' } @{$list};
	ok($a, 'the app checkout lists as a built-in project');
	is($a->{'path'}, $app, 'at ~/jawnos-app/termux-app');
	is($a->{'base_ref'}, 'jawnos', 'branching from its jawnos branch');
	my ($w) = grep { $_->{'name'} eq 'jawnos-website' } @{$list};
	ok($w, 'the website lists as a built-in project');
	is($w->{'base_ref'}, 'main', 'branching from main');

	my @roots = &subs::coding_sibling_roots();
	ok((grep { $_ eq $app } @roots), 'the app checkout is a sibling root');
	ok((grep { $_ eq $site } @roots), 'and the website');
	is(&subs::coding_root_for("$app/app/src/main/Java.java"), $app,
		'a path in the app checkout resolves to the app root');
	is(&subs::coding_root_for("$home/jawnos/lib/Thing.pm"), "$home/jawnos",
		'and a path in the run own repo resolves to that repo');
};

# --- the route and the pickers ---------------------------------------------------
subtest 'the project route and picker plumbing' => sub {
	my $misc_ctrl = source('lib/JawnOS/Controller/manager_misc11.pm');
	my $misc_rts  = source('lib/JawnOS/Routes/manager_misc11.pm');
	my $ide_tpl   = source('templates/ide.html.ep');
	my $plat_tpl  = source('templates/configure/plat_setting_list.html.ep');
	like($misc_ctrl, qr/sub action_37583\b/, 'the project action exists');
	like($misc_ctrl, qr{coding_project_save}, 'and saves through the registry');
	like($misc_rts, qr{\[37583, 'post', '/manager/coding/project', 'action_37583'\]}, 'the project route is registered');
	like($misc_ctrl, qr/coding_project_list\(\)/, 'the model catalogue folds projects into the folder picker');
	like($ide_tpl, qr/coding_project_list\(\)/, 'the files side lists projects too');
	my $ide_js = source('public/js/manager/ide.js');
	like($ide_tpl, qr/ide_project_add_toggle/, 'the files side can add a project folder');
	like($ide_js, qr{/manager/coding/project}, 'posting to the project route from the IDE');
	like($ide_js, qr/ide_project_add_toggle/, 'the add-project form folds away');
	like($ide_tpl, qr/ide_project_remove/, 'the files side carries a remove control for saved projects');
	like($ide_tpl, qr/coding_project_saved_list/, 'listing only the saved projects that can be removed');
	like($ide_js, qr/ide_project_remove/, 'and posts the removal from the IDE');
	unlike($plat_tpl, qr/coding_project_add/, 'and Plat no longer carries it');
	my $agent_tpl = source('templates/apps/ide_agent.html.ep');
	my $agent_js = source('public/js/manager/ide_agent.js');
	like($agent_tpl, qr/ide_agent_project_add_toggle/, 'the agent side can add a project beside Folder');
	like($agent_js, qr/function ideAgentProjectAdd\b/, 'with its own submit');
	like($agent_js, qr{/manager/coding/project}, 'posting to the same registry route');
	like($misc_ctrl, qr/needs_create/, 'a missing folder is answered needs_create, not refused outright');
	like($misc_ctrl, qr/make_path/, 'and create=1 makes it (plain, no git init)');
	like($misc_ctrl, qr/coding_project_cloudsync_register/, 'and cloudsync=1 registers the mesh');
	like($ide_tpl, qr/ide_project_create_prompt/, 'the files form asks before creating, with its Cloudsync checkbox');
	like($ide_js, qr/needs_create/, 'and handles the ask');
	like($agent_tpl, qr/ide_agent_project_create_prompt/, 'the agent form asks the same');
	like($agent_js, qr/needs_create/, 'and handles it there too');
};

# --- the harness bootstrapper ------------------------------------------------------
subtest 'project_harness gives a foreign folder its own harness' => sub {
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/lib", "$dir/src");
	write_file("$dir/lib/Foo.pm", "package Foo;\nsub frobnicate_xyz { return 1; }\n1;\n");
	write_file("$dir/src/main.js", "function widgetZap() { return 2; }\n");

	my $out = qx(perl $root/scripts/project_harness.pl --init $dir --label Fixture --base-ref main --no-index 2>&1);
	is($? >> 8, 0, 'the harness installs cleanly') or diag $out;
	ok(-x "$dir/scripts/where.pl", 'with an executable where.pl');
	ok(-x "$dir/scripts/code_index.pl", 'and code_index.pl');
	my $agents = read_file("$dir/AGENTS.md");
	like($agents, qr/scripts\/where\.pl/, 'its AGENTS.md names the locator');
	like($agents, qr/jawnos_where/, 'and prefers the MCP tools when available');
	like($agents, qr/JAWNOS_AGENT/, 'and tells an agent shell to tag its lookups');
	like($agents, qr/`main`/, 'and the base ref it was given');

	my $found = qx(perl $dir/scripts/where.pl --no-log frobnicate_xyz 2>&1);
	like($found, qr{lib/Foo\.pm:\d+}, 'its where.pl finds a Perl sub by name') or diag $found;
	my $found_js = qx(perl $dir/scripts/where.pl --no-log widgetZap 2>&1);
	like($found_js, qr{src/main\.js:\d+}, 'and a JS function in src/') or diag $found_js;

	# A second run keeps what is there: marked files survive untouched.
	write_file("$dir/scripts/where.pl", read_file("$dir/scripts/where.pl") . "\n# sentinel-keep\n");
	write_file("$dir/AGENTS.md", "my own words\n");
	$out = qx(perl $root/scripts/project_harness.pl --init $dir --no-index 2>&1);
	is($? >> 8, 0, 'a second run also succeeds');
	like(read_file("$dir/scripts/where.pl"), qr/sentinel-keep/, 'keeping the existing where.pl');
	is(read_file("$dir/AGENTS.md"), "my own words\n", 'and the existing AGENTS.md');

	$out = qx(perl $root/scripts/project_harness.pl --init $dir --no-index --force 2>&1);
	unlike(read_file("$dir/scripts/where.pl"), qr/sentinel-keep/, '--force replaces it');

	$out = qx(perl $root/scripts/project_harness.pl --init $dir/missing --no-index 2>&1);
	ok(($? >> 8) != 0, 'a folder that does not exist is refused');
};

subtest 'project_harness detects a make test command' => sub {
	my $dir = tempdir(CLEANUP => 1);
	write_file("$dir/Makefile", "test:\n\t\@echo marker\n");

	my $out = qx(perl $root/scripts/project_harness.pl --init $dir --label Fixture --no-index 2>&1);
	is($? >> 8, 0, 'the harness installs cleanly') or diag $out;
	like($out, qr/test command detected: make test/, 'and reports the detected test command');
	like(read_file("$dir/AGENTS.md"), qr/make test/, 'and names it in AGENTS.md');
};

done_testing();

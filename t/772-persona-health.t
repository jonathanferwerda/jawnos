# tests-for: database/schema.sql lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Domain/TheJawn.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm templates/apps/intelligence/guide.html.ep public/js/manager/persona_editor.js perl/help/topics_apps.pl lib/JawnOS/Manager/Core1_tables_hooks.pm
# covers:    Slice 3 of the personality roadmap: the versioned persona record
#            (default fallback, malformed-row fallback, draft/promote/revert with
#            exactly one active row, agenda sync) and the Intelligence app's Guide
#            pill that shows and tunes it (read routes, editor fields, help topic).

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use Mojo::SQLite;
use JawnOSTest;

my $root = JawnOSTest::root();

# ---------------------------------------------------------------- the source
my $schema = read_file("$root/database/schema.sql");
my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
my $thejawn = read_file("$root/lib/JawnOS/Domain/TheJawn.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
my $template = read_file("$root/templates/apps/intelligence/guide.html.ep");
my $script = read_file("$root/public/js/manager/persona_editor.js");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $health_ctl = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my $health_tpl = read_file("$root/templates/apps/health.html.ep");
my $core1 = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");

# The table ships in the tracked schema ...
like($schema, qr/create table if not exists persona \(/i, 'schema.sql carries the persona table');
for my $column (qw(uuid version status name self_description temperament axes examples charter agenda created created_by promoted_by server_time ost)) {
	like($schema, qr/\b\Q$column\E\b/i, "the persona table has $column");
}
like($schema, qr/create index if not exists idx\d+_persona on persona \(status\)/i, 'status is indexed');
like($schema, qr/create index if not exists idx\d+_persona on persona \(version\)/i, 'version is indexed');

# ... and the migration adds it to an existing database.
like($migrations, qr/create table if not exists persona \(/i, 'the migration creates the persona table');
like($migrations, qr/create index if not exists idx\d+_persona on persona \(status\)/i, 'the migration indexes status');
like($migrations, qr/create index if not exists idx\d+_persona on persona \(version\)/i, 'the migration indexes version');

# The new public helpers are reachable by name.
for my $sub (qw(the_jawn_persona_versions the_jawn_persona_save_draft the_jawn_persona_promote the_jawn_persona_revert the_jawn_persona_preview)) {
	like($loader, qr/\b\Q$sub\E\b/, "$sub is registered in the domain loader");
	like($thejawn, qr/^sub \Q$sub\E\b/m, "$sub is defined in TheJawn.pm");
}
for my $sub (qw(the_jawn_grants_read the_jawn_grants_write the_jawn_grant_for the_jawn_grant_add the_jawn_grant_revoke the_jawn_may)) {
	like($loader, qr/\b\Q$sub\E\b/, "$sub is registered in the domain loader");
	like($thejawn, qr/^sub \Q$sub\E\b/m, "$sub is defined in TheJawn.pm");
}

# The controller actions and the routes that reach them.
for my $pair ([92401, '/manager/intelligence/persona'], [92402, '/manager/intelligence/persona/save'],
	[92403, '/manager/intelligence/persona/preview'], [92404, '/manager/intelligence/persona/promote'],
	[92405, '/manager/intelligence/persona/revert']) {
	my ($id, $path) = @{$pair};
	like($controller, qr/^sub action_\Q$id\E\b/m, "action_$id is defined");
	like($routes, qr/\b\Q$id\E\b[^\n]*\Q$path\E/, "route $id reaches $path");
}

# The Guide pill and the editor live in the Intelligence app, and the editor is a
# lazy part of its chunk.
my $intel_tpl = read_file("$root/templates/apps/intelligence.html.ep");
like($intel_tpl, qr/data-section="guide"/, 'the Guide pill is drawn');
like($template, qr/id="intelligence_guide"/, 'the Guide panel is drawn');
like($template, qr/id="persona_name"/, 'the name field is drawn');
like($template, qr/id="persona_self_description"/, 'the self description field is drawn');
like($template, qr/id="persona_temperament"/, 'the temperament field is drawn');
like($template, qr/id="persona_axis_<%=\s*\$gaxis/, 'the axes are sliders');
like($template, qr/id="persona_examples"/, 'the example pairs are drawn');
like($template, qr/id="persona_charter"/, 'the charter is drawn');
like($template, qr/id="persona_agenda"/, 'the agenda is drawn');
like($template, qr/id="persona_charter" placeholder="[^"]+"/, 'the charter editor offers a starting-point example');
like($template, qr/id="persona_agenda" placeholder="[^"]+"/, 'the agenda editor offers a starting-point example');
like($template, qr/id="persona_save"/, 'Save draft is drawn');
like($template, qr/id="persona_preview"/, 'Preview is drawn');
like($template, qr/id="persona_promote"/, 'Promote is drawn');
like($template, qr/id="persona_revert"/, 'Revert is drawn');
like($template, qr#include 'persona/face'#, 'the portrait reuses the face partial');

is(-f "$root/public/js/manager/persona_editor.js", 1, 'the editor script exists');
like($script, qr/function personaEditorInit\b/, 'the editor initialises');
like($script, qr#/manager/intelligence/persona' \+ path#, 'the editor posts to the persona routes');
like($core1, qr{/js/manager/persona_editor\.js}, 'the editor is in the manager bundle');
like($core1, qr{intelligence\s*=>\s*\[qw\([^)]*persona_editor\.js}, 'the editor loads with the Intelligence chunk');

# The help topic names the pill, the monitor and the flow in on-screen words.
like($help, qr/\$topic\{'intelligence'\} = \{/, 'the Intelligence help topic is present');
like($help, qr/'Guide'/, 'the topic names the Guide pill');
like($help, qr/Save draft/, 'the topic explains saving a draft');
like($help, qr/\bPromote\b/, 'the topic explains promotion');
like($help, qr/\bRevert\b/, 'the topic explains reverting');
like($help, qr/persona_editor\.js/, 'the topic claims the editor script');

# The learned acceptance/dismissal budget is wired from the Mood panel to the
# speaking tick: a control pair, the ack op, and the number they update.
like($health_ctl, qr/\$op eq 'initiative_ack'/, 'the controller handles the budget ack');
like($health_ctl, qr/health_initiative_ack/, 'the ack reaches the domain helper');
like($health_tpl, qr/id="health_initiative_more"/, 'More like this is drawn');
like($health_tpl, qr/id="health_initiative_less"/, 'Less often is drawn');
like($health_tpl, qr/id="health_initiative_budget"/, 'the learned number is drawn');
my $health_js = read_file("$root/public/js/manager/health.js");
like($health_js, qr/#health_initiative_more.*?initiative_ack.*?'accept'/s,
	'More like this records an acceptance');
like($health_js, qr/#health_initiative_less.*?initiative_ack.*?'dismiss'/s,
	'Less often records a dismissal');
like($help, qr/Unprompted lines a day/, 'the topic explains the learned budget');
like($help, qr/More like this/, 'the topic names More like this');
like($help, qr/Less often/, 'the topic names Less often');

# The helper and guardian grants are wired from the panel to the domain check.
like($controller, qr/the_jawn_may/, 'the controller checks the grant');
like($controller, qr/persona_grant_add/, 'the controller handles grant add');
like($template, qr/id="health_persona_grants"/, 'the grants block is drawn');
like($template, qr/id="persona_grant_add"/, 'Grant is drawn');
like($template, qr/persona_grant_revoke/, 'Revoke is drawn');
like($script, qr/#persona_grant_add/, 'the editor adds a grant');
like($script, qr/#persona_grant_revoke|persona_grant_revoke/, 'the editor revokes a grant');
like($help, qr/Helpers and guardians/, 'the topic explains grants');

# ---------------------------------------------------------------- behaviour
# Load the real definitions before the local stubs below, or a later module
# load would replace the stub.
require "$root/lib/JawnOS/Domain/Loader.pm";
subs::preload($_) for qw(
	db_raw db_query db_insert db_update db_select random_string_creator
	setting_grabber setting_setter log_writer rightNow
);
require "$root/lib/JawnOS/Domain/TheJawn.pm";

# A real in-memory database, built from the schema's own persona statements, so
# the helpers run their real SQL rather than a hand-written stand-in.
my $sqlite = Mojo::SQLite->new('sqlite::memory:');
my $db = $sqlite->db;
my ($persona_table) = $schema =~ /(CREATE TABLE IF NOT EXISTS persona \(.*?\n\);)/s;
ok(defined $persona_table, 'the persona CREATE TABLE is parseable from the schema');
$db->query($persona_table);
my @indexes = $schema =~ /(CREATE INDEX IF NOT EXISTS idx\d+_persona[^\n]*;)/g;
$db->query($_) for @indexes;

my $columns = $db->query('pragma table_info(persona)')->hashes;
my %has_column = map { $_->{'name'} => 1 } @{$columns};
my @missing = grep { !$has_column{$_} } qw(
	uuid version status name self_description temperament axes examples
	charter agenda created created_by promoted_by server_time ost
);
is_deeply(\@missing, [], 'the persona table has every column the slice needs')
	or diag('missing: ' . join(', ', @missing));

{
	my %setting;
	my @logged;
	my $counter = 0;
	my $now = 1_700_000_000_000;
	local *subs::database_grabber = sub { return ($db, ':memory:', '') };
	local *subs::rightNow = sub { return $now += 1000 };
	local *subs::random_string_creator = sub { return 'uuid' . (++$counter) };
	local *subs::log_writer = sub { push @logged, $_[0]; return 1 };
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		my $key = ($args->{'app'} // '') . '|' . ($args->{'setting'} // '');
		return exists $setting{$key} ? $setting{$key} : undef;
	};
	local *subs::setting_setter = sub {
		my ($args) = @_;
		my $key = ($args->{'app'} // '') . '|' . ($args->{'setting'} // '');
		$setting{$key} = $args->{'value'};
		return 1;
	};

	# No row and no override: the built-in character answers.
	my $default = subs::the_jawn_persona({});
	is($default->{'name'}, 'Jawn', 'no row falls back to the built-in default');
	ok(ref $default->{'axes'} eq 'HASH' && ref $default->{'charter'} eq 'ARRAY',
		'the default keeps its axes and charter');

	# A row that exists but cannot be read must not blank the character.
	$db->query(
		'insert into persona (uuid, version, status, name, axes, examples, charter, agenda) values (?,?,?,?,?,?,?,?)',
		'bad-row', 1, 'active', '', 'not json', 'nope', 'nope', 'nope'
	);
	my $broken = subs::the_jawn_persona({});
	is($broken->{'name'}, 'Jawn', 'a malformed active row falls back to the default');
	ok(scalar(grep { /malformed/ } @logged), 'a malformed active row is logged');
	$db->query('delete from persona');

	# Save a draft, promote it, and read it as the active character.
	my $first = subs::the_jawn_persona_save_draft({
		name => 'Juno',
		self_description => 'I keep the house in order.',
		temperament => 'Quiet and exact.',
		axes => { warmth => 0.4, directness => 0.9 },
		examples => [ { yes => 'It is done.', no => 'Omg bestie!' } ],
		charter => [ 'Never lie.' ],
		agenda => [ 'Reading the week.' ],
	}, 'tester');
	ok($first->{'ok'}, 'a draft saves') or diag($first->{'error'} // '');
	is($first->{'status'}, 'draft', 'the saved version is a draft');
	is($first->{'version'}, 1, 'the first version is 1');
	my $active_before = $db->query("select count(*) as n from persona where status = 'active'")->hash->{'n'};
	is($active_before, 0, 'a saved draft is not active');

	my $promoted = subs::the_jawn_persona_promote($first->{'uuid'}, 'owner');
	ok($promoted->{'ok'}, 'the draft promotes') or diag($promoted->{'error'} // '');
	is(subs::the_jawn_persona({})->{'name'}, 'Juno', 'the active row answers as the persona');
	is_deeply(
		JSON::PP::decode_json($setting{'__president|the_jawn_agenda'} // 'null'),
		[ 'Reading the week.' ],
		'promote writes the agenda to the house setting'
	);

	# A second draft promoted retires the first: exactly one active row, and the
	# agenda setting follows the newly active version.
	my $second = subs::the_jawn_persona_save_draft({
		name => 'Juno II',
		agenda => [ 'Sorting the pantry.', 'Noticing the weather.' ],
	}, 'owner');
	is($second->{'version'}, 2, 'the next draft takes the next version');
	ok(subs::the_jawn_persona_promote($second->{'uuid'}, 'owner')->{'ok'}, 'the second draft promotes');
	my $active = $db->query("select uuid from persona where status = 'active'")->hashes;
	is(scalar(@{$active}), 1, 'only one row is active');
	is($active->[0]{'uuid'}, $second->{'uuid'}, 'the newest promotion is the active one');
	is_deeply(
		JSON::PP::decode_json($setting{'__president|the_jawn_agenda'} // 'null'),
		[ 'Sorting the pantry.', 'Noticing the weather.' ],
		'the agenda setting follows the active version'
	);

	# Revert brings the first version back, retires the second, and restores the
	# agenda that version carried.
	my $reverted = subs::the_jawn_persona_revert($first->{'uuid'}, 'owner');
	ok($reverted->{'ok'}, 'an earlier version reverts') or diag($reverted->{'error'} // '');
	is(subs::the_jawn_persona({})->{'name'}, 'Juno', 'the reverted version is the active character');
	my $again = $db->query("select uuid from persona where status = 'active'")->hashes;
	is(scalar(@{$again}), 1, 'revert leaves exactly one active row');
	is($again->[0]{'uuid'}, $first->{'uuid'}, 'revert activates the chosen version');
	is_deeply(
		JSON::PP::decode_json($setting{'__president|the_jawn_agenda'} // 'null'),
		[ 'Reading the week.' ],
		'revert restores that version\'s agenda'
	);

	# An empty agenda writes [] rather than leaving the old lines speaking.
	my $empty = subs::the_jawn_persona_save_draft({ name => 'Quiet', agenda => [] }, 'owner');
	ok(subs::the_jawn_persona_promote($empty->{'uuid'}, 'owner')->{'ok'}, 'a version with no agenda promotes');
	is($setting{'__president|the_jawn_agenda'}, '[]', 'an empty agenda writes []');

	# The versions list is newest first and carries the status.
	my $versions = subs::the_jawn_persona_versions();
	ok(ref $versions eq 'ARRAY' && @{$versions} >= 3, 'the version list is read');
	is($versions->[0]{'status'}, 'active', 'the newest listed version is the active one');

	# Saving while the active version is loaded creates a new draft; the active
	# row and the character it resolves stay untouched until a promote.
	my $active_row = $db->query("select uuid, name from persona where status = 'active'")->hash;
	my $active_save = subs::the_jawn_persona_save_draft(
		{ uuid => $active_row->{'uuid'}, name => 'Still a draft' }, 'owner');
	ok($active_save->{'ok'}, 'saving from the active row returns a draft');
	is($active_save->{'status'}, 'draft', 'the save is a draft, not an active edit');
	isnt($active_save->{'uuid'}, $active_row->{'uuid'}, 'the save gets its own uuid');
	my $unchanged = $db->query('select name from persona where uuid = ?', $active_row->{'uuid'})->hash;
	is($unchanged->{'name'}, $active_row->{'name'}, 'the active row is not edited in place');
	is(subs::the_jawn_persona({})->{'name'}, $active_row->{'name'},
		'the active character is unchanged until the draft is promoted');

	# Preview composes every surface from an unsaved draft, capped and named.
	my $blocks = subs::the_jawn_persona_preview({ name => 'Preview', agenda => [ 'x' ] });
	for my $surface (qw(guide associate voice peer wrist pen_solo)) {
		ok(defined $blocks->{$surface} && length $blocks->{$surface}, "the $surface preview is built");
		like($blocks->{$surface}, qr/CHARACTER - you are Preview/, "the $surface preview uses the draft name");
		cmp_ok(length($blocks->{$surface}), '<=', 1400, "the $surface preview stays under the cap");
	}
	is(subs::the_jawn_persona({ persona => { name => 'Direct' } })->{'name'}, 'Direct',
		'an explicit persona hashref overrides the table');

	# --- helper and guardian grants -----------------------------------------
	# No grant: a stranger may not act, and the principal always may.
	my $may_owner = subs::the_jawn_may('promote', { principal => 'jon', actor => 'jon' });
	is($may_owner->{'ok'}, 1, 'the principal may promote');
	is($may_owner->{'role'}, 'principal', 'and is named the principal');
	is(subs::the_jawn_may('draft', { principal => 'jon', actor => 'sam' })->{'ok'}, 0,
		'a stranger may not draft without a grant');

	# A helper grant allows a draft but not a promote or another grant.
	my $add = subs::the_jawn_grant_add({ principal => 'jon', grantee => 'sam', role => 'helper', by => 'jon' });
	is($add->{'ok'}, 1, 'a helper grant saves');
	ok($add->{'grant'}{'uuid'}, 'the grant has a uuid');
	my $for = subs::the_jawn_grant_for('jon', 'sam');
	ok(ref $for eq 'HASH' && $for->{'role'} eq 'helper', 'the grant reads back');
	is(subs::the_jawn_may('draft', { principal => 'jon', actor => 'sam' })->{'ok'}, 1, 'a helper may draft');
	is(subs::the_jawn_may('promote', { principal => 'jon', actor => 'sam' })->{'ok'}, 0, 'a helper may not promote');
	is(subs::the_jawn_may('grant', { principal => 'jon', actor => 'sam' })->{'ok'}, 0, 'a helper may not grant');

	# A guardian grant replaces the helper one and adds promote and grant.
	my $guard = subs::the_jawn_grant_add({ principal => 'jon', grantee => 'sam', role => 'guardian', by => 'jon' });
	is($guard->{'grant'}{'role'}, 'guardian', 'a guardian grant is saved');
	is(subs::the_jawn_may('promote', { principal => 'jon', actor => 'sam' })->{'ok'}, 1, 'a guardian may promote');
	is(subs::the_jawn_may('grant', { principal => 'jon', actor => 'sam' })->{'ok'}, 1, 'a guardian may grant');

	# Revoking removes the power at once, and the row stays for the audit trail.
	my $rev = subs::the_jawn_grant_revoke($guard->{'grant'}{'uuid'}, 'jon');
	is($rev->{'ok'}, 1, 'the grant revokes');
	is(subs::the_jawn_grant_for('jon', 'sam'), undef, 'a revoked grant no longer stands');
	is(subs::the_jawn_may('draft', { principal => 'jon', actor => 'sam' })->{'ok'}, 0,
		'the revoked helper may not draft');
	my $all = subs::the_jawn_grants_read();
	ok(scalar(grep { ($_->{'revoked_at'} // '') ne '' } @$all) >= 1, 'the revoked row is kept for history');

	# The list is house-wide and the role vocabulary is closed.
	is(subs::the_jawn_grant_add({ principal => 'jon', grantee => 'amy', role => 'owner', by => 'jon' })->{'ok'}, 0,
		'an unknown role is refused');
	is(subs::the_jawn_grant_add({ principal => 'jon', grantee => 'jon', role => 'helper', by => 'jon' })->{'ok'}, 0,
		'a person cannot grant themself a role');
	like($setting{'__president|persona_grants'} // '', qr/"grantee":"sam"/,
		'the grants live in the house settings row');
}

done_testing();

# tests-for: lib/JawnOS/Domain/Misc.pm lib/JawnOS/Domain/Loader.pm perl/help.pl lib/JawnOS/Controller/manager_help.pm templates/configure/misc_setting_list.html.ep perl/gb/11_voice_actions_system.pl perl/gb/app_actions.jawncode t/fixtures/jawncode-app-actions.json
# covers:    misc_setting_roster (subs::misc_setting_roster in Domain/Misc.pm,
#           mapped in Domain/Loader.pm) declares the Misc panel's select and
#           range settings with their options from the template's own sources;
#           t/779 pins the roster against templates/configure/misc_setting_list.html.ep
#           so a panel setting added, renamed or re-typed there fails until it
#           is rostered or explicitly exempted below. misc_setting_intent_plan
#           (help::misc_setting_intent_plan in perl/help.pl) reads a rostered
#           setting ("what is the cursor size?", "cursor size setting?") and
#           validates a set/change/switch to a held option or an in-range,
#           on-step number, answering with the valid choices instead of a
#           guessed write. The act controller (action_34818) writes a valid
#           plan through setting_setter on the signatorial/'all' row per scope
#           and answers as a final intent say. The Guide model path is the
#           configure/set_misc_setting app action (perl/gb/11_voice_actions_system.pl,
#           emitted to perl/gb/app_actions.jawncode): its setting slot prose
#           enumerates the roster, pinned below in the source, the fallback
#           row and the fixture, so a roster setting added without the
#           capability (or vice versa) fails here. There is no read
#           capability: no JSON route exposes the misc_setting cascade, so
#           reads stay with the intent (TODO below).

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use JSON::PP ();
use JawnOSTest;

require './perl/help.pl';

subs::preload($_) for qw(
	misc_setting_roster guide_turn_open update_database guide_resolve_action
	guide_birthday_intent guide_own_birthday_text
	birthday_directory saved_birthday_ms resolve_when clock_zone_adopt
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'misc-roster-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');

# ---- the roster --------------------------------------------------------------
my $roster = eval { subs::misc_setting_roster() };
ok(ref $roster eq 'ARRAY' && @{$roster}, 'misc_setting_roster returns a non-empty roster')
	or diag("roster error: $@");

my (%by_setting, %label_seen, @label_dupes, @bad_entry);
foreach my $entry (@{$roster}) {
	push @bad_entry, 'unreadable entry' unless ref $entry eq 'HASH';
	next unless ref $entry eq 'HASH';
	my $setting = $entry->{'setting'} // '';
	push @bad_entry, 'entry without a setting' unless length $setting;
	push @bad_entry, "duplicate setting $setting" if $by_setting{$setting};
	$by_setting{$setting} = $entry;
	my $label = $entry->{'label'} // '';
	push @bad_entry, "$setting without a label" unless length $label;
	push @label_dupes, $label if $label_seen{ lc $label }++;
	$label_seen{ lc $label } = 1;
	push @bad_entry, "$setting with a bad scope" unless ($entry->{'scope'} // '') =~ /^(?:signatorial|all)$/;
	if (($entry->{'kind'} // '') eq 'select') {
		my $options = $entry->{'options'};
		push @bad_entry, "$setting with no options"
			unless ref $options eq 'ARRAY' && @{$options};
		foreach my $opt (@{ ref $options eq 'ARRAY' ? $options : [] }) {
			push @bad_entry, "$setting with an option missing value/label"
				unless ref $opt eq 'HASH' && defined $opt->{'value'} && length($opt->{'label'} // '');
		}
	}
	elsif (($entry->{'kind'} // '') eq 'range') {
		push @bad_entry, "$setting with a bad range"
			unless defined $entry->{'min'} && defined $entry->{'max'} && defined $entry->{'step'}
				&& $entry->{'min'} < $entry->{'max'} && $entry->{'step'} > 0;
	}
	else {
		push @bad_entry, "$setting with a bad kind";
	}
}
is_deeply(\@bad_entry, [], 'every roster entry is a well-formed select or range');
is_deeply(\@label_dupes, [], 'roster labels are unique');

ok($by_setting{'language'} && ($by_setting{'language'}{'scope'} // '') eq 'all',
	'the language entry is the house-wide one');
my $has_french = grep { ($_->{'value'} // '') eq 'fr' && ($_->{'label'} // '') eq 'French' }
	@{ $by_setting{'language'}{'options'} || [] };
ok($has_french, 'the language options carry code and name from language_list');
ok(!$by_setting{'say_voice'} && !$by_setting{'say_voice_fallback'},
	'say_voice and say_voice_fallback stay with speech_voice_plan');

my $values_of = sub {
	my ($setting) = @_;
	my $entry = $by_setting{$setting} || {};
	return [ map { $_->{'value'} } grep { ref $_ eq 'HASH' } @{ $entry->{'options'} || [] } ];
};
is_deeply($values_of->('window_effects'), [qw(off light medium maximum)],
	'window_effects options match the template');
is_deeply($values_of->('say_prosody'), [qw(off persona natural warm calm excited sad)],
	'say_prosody options match the template mood list');
is_deeply(
	[ ($by_setting{'cursor_size'}{'min'}, $by_setting{'cursor_size'}{'max'}, $by_setting{'cursor_size'}{'step'}) ],
	[16, 48, 8], 'cursor_size is the template range');
is_deeply(
	[ ($by_setting{'corner_radius'}{'min'}, $by_setting{'corner_radius'}{'max'}, $by_setting{'corner_radius'}{'step'}) ],
	[0, 28, 1], 'corner_radius is the template range');
is(($by_setting{'icon_set'}{'options'}[0]{'value'} // 'x'), '',
	'the icon_set options open with the blank Default choice');
is(($by_setting{'cursor_set'}{'options'}[0]{'value'} // 'x'), '',
	'the cursor_set options open with the blank System choice');

# ---- the template audit --------------------------------------------------------
# Every setting="..." the Misc template offers must be rostered above or
# exempted here with a reason: a new panel setting fails this test until a
# person has decided which side it belongs on. Dynamic names are expanded from
# the template's own shape ($key rows, the $corner_setting/$active_theme
# ternaries, and the $l/$k generated families).
my $template = read_file(root() . '/templates/configure/misc_setting_list.html.ep');
my %in_template;
while ($template =~ /setting="([a-z][a-z0-9_]*)"/g) {
	$in_template{$1} = 1;
}
while ($template =~ /setting="<%=[^%]*?'([a-z_]+)'[^%]*?'([a-z_]+)'[^%]*?%>"/g) {
	$in_template{$1} = 1;
	$in_template{$2} = 1;
}
if ($template =~ /\$corner_setting\s*=\s*[^;]*?'([a-z_]+)'[^;]*?'([a-z_]+)'/) {
	$in_template{$1} = 1;
	$in_template{$2} = 1;
}
foreach my $block_name (qw(general bars)) {
	if ($template =~ /my \@$block_name\s*=\s*\((.*?)\);\s/s) {
		my $block = $1;
		# Rows lead their line; an inner options list (`[ 'bottom', ... ]`)
		# rides mid-line behind its row's label and is not a setting.
		foreach my $line (split /\n/, $block) {
			$in_template{$1} = 1 if $line =~ /^\s*\[\s*'([a-z_]+)'\s*,/;
		}
	}
}
my @locations = eval { subs::location_types() };
ok(@locations, 'location_types expands the template location families');
like($template, qr/setting="<%=\s*\$l\s*%>_location"/, 'the template shape stipulated for *_location');
like($template, qr/setting="<%=\s*\$l\s*%>_archive"/, 'the template shape stipulated for *_archive');
like($template, qr/setting="<%=\s*\$k\s*%>_background_colour"/, 'the template shape stipulated for *_background_colour');
foreach my $l (@locations) {
	$in_template{$l . '_location'} = 1;
	$in_template{$l . '_archive'} = 1;
}
my @colour_keys = @gb::misc_settings;
ok(@colour_keys, 'gb misc_settings expands the template colour family');
$in_template{$_ . '_background_colour'} = 1 foreach @colour_keys;

diag('template misc settings: ' . join(', ', sort keys %in_template));

my @roster_not_in_template = grep { !$in_template{$_} } sort keys %by_setting;
is_deeply(\@roster_not_in_template, [],
	'every roster setting appears in the Misc template')
	or diag('rostered but not in the template: ' . join(', ', @roster_not_in_template));

my %exempt = (
	agenda_types                 => 'free-text list; app __president, not a misc select/range',
	corner_override              => 'theme-active variant of corner_radius; the roster carries the desk setting',
	texture_override             => 'theme-active variant of texture; the roster carries the desk setting',
	icon_set_override            => 'theme-active variant of icon_set; the roster carries the desk setting',
	cursor_set_override          => 'theme-active variant of cursor_set; the roster carries the desk setting',
	encryption_standard          => 'machine-dependent supported list and security-sensitive; deferred',
	say_voice                    => 'owned by speech_voice_plan',
	window_border_colour         => 'colour picker, not a select/range',
	button_border_colour         => 'colour picker, not a select/range',
	archive_dir                  => 'folder picker, not a select/range',
	files_on_demand              => 'checkbox, not a select/range',
	files_cache_full_percent     => 'number-input percent with a sentence-fragment label; deferred',
	'*_location'                 => 'generated folder pickers, one per location type',
	'*_archive'                  => 'generated archive-machine pickers, one per location type',
	'*_background_colour'        => 'generated colour-pickers on the appearance chips',
);
my $exempt_reason = sub {
	my ($name) = @_;
	return $exempt{$name} if exists $exempt{$name};
	foreach my $pattern (grep { /^\*/ } keys %exempt) {
		my $suffix = substr($pattern, 1);
		return $exempt{$pattern} if length $suffix && substr($name, -length $suffix) eq $suffix;
	}
	return undef;
};
my @unaccounted = grep { !$by_setting{$_} && !defined $exempt_reason->($_) } sort keys %in_template;
is_deeply(\@unaccounted, [],
	'every template setting is rostered or explicitly exempted')
	or diag('unaccounted template settings: ' . join(', ', @unaccounted));

my @stale_exempt = grep { my $e = $_; !grep { $_ eq $e || substr($_, -length(substr($e, 1))) eq substr($e, 1) } keys %in_template }
	grep { /^\*/ } keys %exempt;
my @stale_named = grep { !$in_template{$_} } grep { !/^\*/ } keys %exempt;
is_deeply([@stale_named], [], 'no named exemption is stale (its setting left the template)');
is_deeply([@stale_exempt], [], 'no generated-family exemption is stale');

# The font list is copied into the roster (the template keeps it local), so
# pin the copy to the template's own @fonts.
my @template_fonts;
if ($template =~ /my \@fonts\s*=\s*\((.*?)\);\s/s) {
	@template_fonts = $1 =~ /'([^']+)'/g;
}
ok(@template_fonts, 'the template @fonts block was parsed');
is_deeply($values_of->('title_font'), \@template_fonts,
	'title_font roster options match the template @fonts list');

# ---- the intent plan: reads ----------------------------------------------------
{
	my %stored = (
		window_effects => 'light',
		cursor_size    => '32',
		language       => 'fr',
		icon_set       => 'gnome',
		title_font     => 'Georgia, serif',
	);
	local *subs::misc_setting = sub { my ($s) = @_; return $stored{$s} };

	my $got = help::misc_setting_intent_plan('what is the window effects?');
	is($got && $got->{'action'}, 'say', 'what-is reads as a say');
	is($got && $got->{'text'}, 'Window Effects is Light.',
		'and names the stored option by its label');
	$got = help::misc_setting_intent_plan('what is the language?');
	is($got && $got->{'text'}, 'Language is French.', 'the language read names the language');
	$got = help::misc_setting_intent_plan('cursor size setting?');
	is($got && $got->{'text'}, 'Cursor Size is 32.', 'the bare "<setting> setting?" read works');
	$got = help::misc_setting_intent_plan('what is the title font?');
	is($got && $got->{'text'}, 'Font is Georgia, serif.',
		'the setting-name words read too (title font)');
	$got = help::misc_setting_intent_plan('what is the texture?');
	is($got && $got->{'text'}, 'Texture is not set.', 'an unset setting is said as unset');
	$got = help::misc_setting_intent_plan('what is the font?');
	is($got && $got->{'text'}, 'Font is Georgia, serif.', 'the short label reads too');
}

# ---- the intent plan: writes ---------------------------------------------------
{
	local *subs::misc_setting = sub { undef };

	my $got = help::misc_setting_intent_plan('set the window effects to maximum');
	is_deeply($got, {
		action => 'set_misc_setting', setting => 'window_effects', value => 'maximum',
		scope => 'signatorial', label => 'Window Effects', final => 1,
	}, 'set <label> to <held option> is a validated write plan');
	$got = help::misc_setting_intent_plan('change the language to German');
	is($got && $got->{'value'}, 'de', 'a language name validates to its code');
	is($got && $got->{'scope'}, 'all', 'and carries the house-wide scope');
	$got = help::misc_setting_intent_plan('set language to fr');
	is($got && $got->{'value'}, 'fr', 'the code itself validates too');
	$got = help::misc_setting_intent_plan('switch cursor size to 40');
	is($got && $got->{'value'}, '40', 'an on-step range value validates');
	$got = help::misc_setting_intent_plan('set the cursor size to 32px');
	is($got && $got->{'value'}, '32', 'a px suffix reads as the number');
	$got = help::misc_setting_intent_plan('set corner radius to 0');
	is($got && $got->{'value'}, '0', 'the range minimum validates');
	$got = help::misc_setting_intent_plan('set the font to Georgia');
	is($got && $got->{'value'}, 'Georgia, serif',
		'a font short form names its full stack when one option carries it');
	$got = help::misc_setting_intent_plan('set icon set to default');
	is($got && $got->{'value'}, '', 'the blank Default icon choice validates to empty');
	$got = help::misc_setting_intent_plan('set cursor set to system');
	is($got && $got->{'value'}, '', 'the blank System cursor choice validates to empty');
	$got = help::misc_setting_intent_plan('set voice mood to warm');
	is($got && $got->{'setting'}, 'say_prosody', 'the voice mood label names say_prosody');
	is($got && $got->{'value'}, 'warm', 'and a held mood validates');
	$got = help::misc_setting_intent_plan('set dock position to left');
	is($got && $got->{'value'}, 'left', 'a bars select validates');
	$got = help::misc_setting_intent_plan('set start button to logo1.png');
	is($got && $got->{'value'}, '/images/jbuttons/logo1.png',
		'a start button file name validates to its template path');

	# Invalid values are said back with the choices, never written or clamped.
	$got = help::misc_setting_intent_plan('set window effects to turbo');
	is($got && $got->{'action'}, 'say', 'an unheld option is answered, not guessed');
	like($got && $got->{'text'}, qr/valid options for Window Effects are: Off; Light; Medium; Maximum/,
		'and the valid options are listed');
	$got = help::misc_setting_intent_plan('set cursor size to 30');
	is($got && $got->{'action'}, 'say', 'an off-step range value is answered, not rounded');
	like($got && $got->{'text'}, qr/Cursor Size must be between 16 and 48 \(step 8\)/,
		'and the range is stated');
	$got = help::misc_setting_intent_plan('set cursor size to 100');
	like($got && $got->{'text'}, qr/must be between 16 and 48/, 'an out-of-range value states the range');
	$got = help::misc_setting_intent_plan('set corner radius to 99');
	like($got && $got->{'text'}, qr/Corner Radius must be between 0 and 28 \(step 1\)/,
		'corner radius states its range too');
	$got = help::misc_setting_intent_plan('set language to Klingon');
	is($got && $got->{'action'}, 'say', 'an unknown language is answered, not guessed');
	like($got && $got->{'text'}, qr/French/, 'and the real languages are listed');

	# Shapes that are not this intent stay with the model.
	is(help::misc_setting_intent_plan('what is the weather'), undef,
		'an unrelated question stays with the model');
	is(help::misc_setting_intent_plan('turn the volume up'), undef,
		'a volume turn is not a misc turn');
	is(help::misc_setting_intent_plan('set the volume to 40'), undef,
		'a setting word the roster does not hold stays with the model');
	is(help::misc_setting_intent_plan('what is the cursor?'), undef,
		'a bare partial label (cursor) matches no roster setting');
	is(help::misc_setting_intent_plan('what is the cursor size and icon set?'), undef,
		'two roster settings at once are ambiguous and stay with the model');
	is(help::misc_setting_intent_plan('set the speech voice to alba'), undef,
		'the speech voice shape stays with speech_voice_plan, not the roster');
	is(help::misc_setting_intent_plan('open music and play jazz'), undef,
		'a media turn is not caught');
}

# ---- the act controller writes and answers -------------------------------------
{
	package MiscRosterTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub act_misc {
	my ($question, $stored) = @_;
	my $model_calls = 0;
	my $saved;
	my $c = MiscRosterTestController->new(param => {
		model => 'test-model',
		topic => '',
		context => '{}',
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local *subs::rightNow = sub { 1800000000000 };
		local *subs::device_setter = sub { 'misc-test' };
		local *subs::signatorial_designer = sub { 'test-signer' };
		local *subs::setting_grabber = sub { undef };
		local *subs::setting_setter = sub {
			my ($a) = @_;
			$saved = $a if ref $a eq 'HASH' && ($a->{'app'} // '') eq 'misc';
			return 1;
		};
		local *subs::misc_setting = sub { my ($s) = @_; return $stored->{$s} };
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *subs::clock_zone_adopt = sub { return undef };
		local *help::actions_prompt = sub { '' };
		local *help::prompt_tool_set = sub { undef };
		local *help::live_verb_names = sub { { say => 1, play_music => 1, app => 1, create => 1 } };
		local *help::binding_verb_names = sub { [] };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$model_calls++;
			$cb->($cc, { text => 'the model', thinking => '' });
		};
		local *subs::appointment_names = sub { { dinner => 1, music => 1 } };
		local *subs::unformat_name = sub { lc $_[0] };
		local *subs::guide_name_normalize = sub { lc $_[0] };
		local *subs::guide_aka_read = sub { {} };
		local *subs::guide_aliases_read = sub { {} };
		local *subs::data_catalog_table = sub { undef };
		local *subs::data_catalog_search = sub { [] };
		local *subs::usual_times_for = sub { return () };
		Manager::action_34818($c);
	}
	return ($c->{'rendered'}, $model_calls, $saved);
}

{
	my ($out, $calls, $saved) = act_misc('set cursor size to 40', {});
	is($out->{'action'}{'action'}, 'say', 'a misc write answers with a say');
	is($out->{'action'}{'text'}, 'Cursor Size set to 40.', 'and says what it set');
	is($out->{'final'}, 1, 'the reply is marked final');
	is($calls, 0, 'the model is not called');
	is_deeply($saved, {
		app => 'misc', setting => 'cursor_size', value => '40', device => 'test-signer',
	}, 'the write lands on misc with the signatorial device');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'path'}, 'intent', 'the turn records path intent');
	is($row->{'action'}, 'say', 'and the say action');
	is($row->{'answer'}, 'Cursor Size set to 40.', 'with the said answer');
}

{
	my ($out, $calls, $saved) = act_misc('set language to German', {});
	is($out->{'action'}{'text'}, 'Language set to German.', 'the language write answers by name');
	is($saved && $saved->{'device'}, 'all', 'the language writes the house-wide row');
	is($saved && $saved->{'value'}, 'de', 'with the validated code');
	is($calls, 0, 'the model is not called');
}

{
	my ($out, $calls, $saved) = act_misc('what is the cursor size?', { cursor_size => '24' });
	is($out->{'action'}{'text'}, 'Cursor Size is 24.', 'the read answers in words');
	is($out->{'final'}, 1, 'the read reply is final');
	is($calls, 0, 'the model is not called');
	ok(!$saved, 'a read writes nothing');
}

{
	my ($out, $calls, $saved) = act_misc('set cursor size to 30', {});
	is($out->{'action'}{'text'}, 'Cursor Size cannot be set to "30". Cursor Size must be between 16 and 48 (step 8).',
		'an invalid value is refused in words');
	ok(!$saved, 'an invalid value writes nothing');
	is($calls, 0, 'the model is not called for the refusal');
}

# ---- the jawncode capability: roster <-> declaration drift -------------------
{
	my $source_text = read_file(root() . '/perl/gb/app_actions.jawncode');
	my ($form) = $source_text =~ /(\(define-capability \(configure_set_misc_setting\)\n.*?\n\))\n/s;
	ok($form, 'app_actions.jawncode declares configure_set_misc_setting');
	my ($setting_desc) = defined $form ? ($form =~ /\(setting string "([^"]*)" required/) : ();
	ok(defined $setting_desc && length $setting_desc, 'its setting slot carries prose');
	$setting_desc //= '';
	my %enum;
	while ($setting_desc =~ /([a-z][a-z0-9_]*) \(([^)]+)\)/g) {
		$enum{$1} = $2;
	}
	is_deeply([sort keys %enum], [sort keys %by_setting],
		'the setting slot enumerates exactly the roster settings')
		or diag('enumerated but not rostered: '
			. join(', ', grep { !$by_setting{$_} } sort keys %enum));
	my @label_mismatch = grep { ($enum{$_} // '') ne ($by_setting{$_}{'label'} // '') }
		sort keys %by_setting;
	is_deeply(\@label_mismatch, [], 'the setting slot labels match the roster labels')
		or diag('label mismatch: ' . join(', ', @label_mismatch));
	like($form // '', qr/\(route "\/manager\/configure\/misc_setting"\)/,
		'the capability posts to the Misc panel route');
	like($form // '', qr/\(method "post"\)/, 'and it posts');
	like($form // '', qr/\(confirm "I can set that Misc setting\. Confirm it and I will\."\)/,
		'the write carries its confirm line');
	like($form // '', qr/\(does \(app "configure" "set_misc_setting" \(device \$device\) \(setting \$setting\) \(value \$value\)\)\)/,
		'the capability calls configure/set_misc_setting with device, setting and value');

	# The pinned fixture carries the same declaration.
	my $fixture_bytes = read_file(root() . '/t/fixtures/jawncode-app-actions.json');
	my $fixture = eval { JSON::PP->new->decode($fixture_bytes) };
	ok(ref $fixture eq 'HASH', 'the app-action fixture decodes') or diag("fixture error: $@");
	my ($record) = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') eq 'configure_set_misc_setting' }
		@{ ref $fixture eq 'HASH' ? ($fixture->{'app_actions'} || []) : [] };
	ok($record, 'the app-action fixture holds configure_set_misc_setting');
	is($record && $record->{'app'}, 'configure', 'and it is the configure app');
	is($record && $record->{'do'}, 'set_misc_setting', 'and the set_misc_setting action');
	my @missing_from_fixture = grep { index($record->{'source'} // '', $_) < 0 }
		sort keys %by_setting;
	is_deeply(\@missing_from_fixture, [],
		'the fixture source enumerates every roster setting')
		or diag('missing from the fixture: ' . join(', ', @missing_from_fixture));

	# The hand-written fallback row is the emitter's other side of the pin.
	my ($fb) = grep { ref $_ eq 'HASH'
			&& ($_->{'app'} // '') eq 'configure'
			&& ($_->{'do'} // '') eq 'set_misc_setting' }
		@gb::app_actions_fallback;
	ok($fb, 'the hand-written fallback holds configure/set_misc_setting');
	is($fb && $fb->{'kind'}, 'write', 'the fallback row is a write');
	is($fb && $fb->{'method'}, 'post', 'the fallback row posts');
	is($fb && $fb->{'route'}, '/manager/configure/misc_setting', 'to the Misc panel route');
	is_deeply([sort keys %{ $fb ? ($fb->{'required'} || {}) : {} }],
		[qw(device setting value)], 'the fallback requires setting, value and device');
	ok($fb && ref $fb->{'speech'} eq 'CODE', 'the fallback carries the speech coderef');
	my %fb_enum;
	while (($fb->{'params'}{'setting'} // '') =~ /([a-z][a-z0-9_]*) \(([^)]+)\)/g) {
		$fb_enum{$1} = $2;
	}
	is_deeply([sort keys %fb_enum], [sort keys %by_setting],
		'the fallback setting prose enumerates exactly the roster settings');

	# The speech coderef speaks the routed answer by its roster label.
	my $speech = $fb && ref $fb->{'speech'} eq 'CODE' ? $fb->{'speech'} : undef;
	is($speech && $speech->([ { setting => 'language', value => 'de' } ],
			{ setting => 'language', value => 'de' }),
		'Language set to German.', 'the speech names a language by its name');
	is($speech && $speech->([ { setting => 'cursor_size', value => '40' } ],
			{ setting => 'cursor_size', value => '40' }),
		'Cursor Size set to 40.', 'the speech names a range value');
	like($speech && $speech->([], {}) || '', qr/could not be set/,
		'an empty answer is spoken as a refusal, not a set');

	# Reads stay with the deterministic intent: no JSON route exposes the
	# subs::misc_setting cascade the intent reads through (signatorial, then
	# class, then 'all'). GET /manager/setting_grabber
	# (manager_misc13.pm action_45278) never passes a device, so it reads the
	# class row only and misses both the signatorial writes above and the
	# house-wide language; GET /manager/configure/misc_setting_list
	# (manager_configure.pm action_9391) renders HTML the app-action
	# executor refuses (Part29 app_action_execute wants JSON), and POST
	# /manager/configure/misc_setting is a write. A JSON read route over
	# subs::misc_setting would unblock a configure/misc_setting read row.
	{
		local $TODO = 'read capability blocked: no JSON route over subs::misc_setting (see manager_misc13.pm action_45278, manager_configure.pm action_9391 in this file)';
		ok(scalar grep { ref $_ eq 'HASH'
				&& ($_->{'app'} // '') eq 'configure'
				&& ($_->{'do'} // '') eq 'misc_setting' }
			@gb::app_actions_fallback,
			'a configure/misc_setting read capability exists');
	}
}

done_testing();

# tests-for: lib/JawnOS/Domain/HealthProjection.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep perl/help/topics_apps.pl
# covers:    The Health projection agrees across every surface it serves, refuses
#            a surface it does not know, and the Mood readout and help topic name
#            what it returns. The derivation is fed through its own injection
#            seam, so the test reads no database.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json decode_json);
use Mojo::Template;
use JawnOSTest;

require JawnOS::Domain::HealthProjection;

my $root = JawnOSTest::root();

# A demanding day with no rest logged, and three chest pains inside 72 hours.
# Both injected inputs are the same seam health_logic_derive/1 documents.
my $now   = ts(2026, 12, 8, 12, 0, 0);
my $since = $now - 7 * 24 * 3600 * 1000;
my $opts = {
	person    => 'jon',
	now       => $now,
	since     => $since,
	summary   => { low => 1 },
	feel_rows => [
		{ person => 'jon', kind => 'low_mood', zone => 'none', intensity => 0.7, polarity => -1, ts => $now - 3600_000 },
	],
	experiences => [
		{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.6, ts => $now - 2 * 3600_000 },
		{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.7, ts => $now - 1 * 3600_000 },
		{ person => 'jon', zone => 'chest', kind => 'pain', severity => 0.8, ts => $now },
	],
	calendar => [
		{ app => 'work', day => '2026-12-08' },
	],
};

# --- the golden agreement ----------------------------------------------------

my @surfaces = qw(health voice guide associate peer wrist);
my (%facts, %projection);
for my $surface (@surfaces) {
	my $p = subs::health_logic_projection($surface, $opts);
	$projection{$surface} = $p;
	ok($p->{ok}, "$surface answers ok");
	is($p->{surface}, $surface, "$surface names itself");
	$facts{$surface} = encode_json($p->{facts});
}

for my $surface (@surfaces) {
	is($facts{$surface}, $facts{health}, "$surface sees the same canonical facts");
}

my $canonical = decode_json($facts{health});
my @suggest   = grep { $_->[0] eq 'suggest_rest' } @$canonical;
my @recur     = grep { $_->[0] eq 'recur' } @$canonical;
is(scalar @suggest, 1, 'the derivation found the rest suggestion');
is_deeply($suggest[0], [ 'suggest_rest', 'jon', '2026-12-08' ], 'the rest suggestion is the demanding day');
is(scalar @recur, 1, 'the derivation found the recurrence');
is_deeply($recur[0], [ 'recur', 'jon', 'chest', 'pain', '2026-12-08' ], 'the recurrence is the chest pain through today');
is_deeply($canonical->[0], $suggest[0], 'suggest_rest terms lead the fact list');
is_deeply($canonical->[1], $recur[0], 'recur terms follow');

# --- words per surface -------------------------------------------------------

is_deeply($projection{associate}{text}, $projection{guide}{text},
	'the associate reads exactly like the Guide');
is(scalar @{ $projection{peer}{text} }, 1, 'the peer surface is one compact count');
like($projection{peer}{text}[0], qr/Rest suggestions: 1\. Recurrences: 1/,
	'the compact count names both findings');
ok(scalar @{ $projection{voice}{text} } >= 1, 'the voice surface has something to say');
like($projection{voice}{text}[0], qr/Rest on 2026-12-08/,
	'the voice sentence names the rest day');

# --- refusal and failure -----------------------------------------------------

my $bad = subs::health_logic_projection('elbow', $opts);
is($bad->{ok}, 0, 'an unknown surface is refused');
is($bad->{error}, 'unknown_surface', 'the refusal names the surface error');

my $failed = subs::health_logic_projection('health', { derived => { ok => 0, error => 'datalog_error' } });
is($failed->{ok}, 1, 'a failed derivation still answers ok');
is_deeply($failed->{facts}, [], 'a failed derivation has no facts');
is_deeply($failed->{text}, [], 'a failed derivation has no words');
is($failed->{error}, 'datalog_error', 'the derivation error is carried through');

my $empty = subs::health_logic_projection('voice', { derived => { ok => 1, suggest_rest => [], recur => [] } });
is_deeply($empty->{text}, [], 'an empty derivation has no words');

ok(subs::provides('health_logic_projection'), 'the projection is mapped in the domain loader');

# --- the route hands the derivation to the page ------------------------------

my $route = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
like($route, qr/health_logic\s*=>/, 'the Health route passes health_logic to the template');

# --- the Health window readout ----------------------------------------------

my $src = read_file("$root/templates/apps/health.html.ep");
my $logic = {
	ok           => 1,
	flat         => [ [ 'flat', 'jon', '2026-12-08' ] ],
	suggest_rest => [ [ 'suggest_rest', 'jon', '2026-12-08' ] ],
	recur        => [ [ 'recur', 'jon', 'chest', 'pain', '2026-12-08' ] ],
	facts        => [
		[ 'suggest_rest', 'jon', '2026-12-08' ],
		[ 'recur', 'jon', 'chest', 'pain', '2026-12-08' ],
	],
	steps => 3,
};

my %body = (
	locked => 0,
	unlock => '',
	now => 1764000000000,
	private_open => 0,
	health_vocabulary => [],
	feeling_actions => {},
	appointments => [],
	appointment_zones => {},
	clothing => [],
	wardrobe => { articles => [], worn => [] },
	profile => {
		sex => 'neutral', age => 40, height_cm => 175, weight_kg => 75,
		shoulders_cm => 43, hips_cm => 100, pant_length_cm => 80,
		display => {
			height => '5 ft 9 in', weight => '165.3 lb',
			shoulders => '16.9 in', hips => '39.4 in', pant_length => '31.5 in',
		},
		sources => { weight_kg => 'measurement' },
		measurement_name => 'Jonathan Ferwerda',
	},
	experiences => [ { zone => 'head', kind => 'headache', severity => 0.6, ts => 1764000000000 } ],
	subjects => [
		{ app => 'jon_ferwerda', name => 'Jonathan Ferwerda', me => 1 },
	],
	subject => 'jon_ferwerda',
	prosody => [ { ts => 1764000000000, rms => 0.18 } ],
	prosody_summary => { n => 1, mean_rms => 0.18, low => 0 },
	prosody_sources => [qw(keyboard guide recording call other)],
	initiative_voice => 1,
	thejawn_companion => 0,
	thejawn_companion_size => 'medium',
	guide_character => 'jawn',
	guide_weather_clothes => 0,
	guide_env_pad => 0,
	guide_shuffle_minutes => [ { id => 720, name => '12 hours' } ],
	guide_shuffle_minutes_value => 720,
	guide_characters => [ { id => 'jawn', name => 'Jawn' }, { id => 'froggoli', name => 'Froggoli' } ],
	guide_face_html => '',
	guide_speaking_name => 'Jawn',
	guide_character_role => '',
	initiative_budget => { daily => 1 },
	initiative_machines => [ 'Laptop', 'Kitchen' ],
	initiative_machine => 'Kitchen',
	dictate_mic => 'auto',
	persona => {},
	persona_versions => [],
	persona_active_uuid => '',
	persona_mood => 'calm',
	persona_doing => '',
	persona_grants => [],
	persona_principal => 'jon_ferwerda',
	coding_feel => 0,
	guide_feel => 0,
	voice_feel => 1,
	voice_feel_confirm => 0,
	coding_confidence => 50,
	feel_coding => [],
	guide_monitor => { turns => 0, surfaces => [] },
	voice_ready => 1,
	voice_why => '',
	voice_look => 1,
	voice_profiles => [],
	health_logic => $logic,
	health_zone_symptoms => { zones => {}, parts => {} },
	health_checkin => [],
);

my $render = sub {
	my ($vars) = @_;
	return eval {
		Mojo::Template->new(
			vars => 1,
			auto_escape => 1,
			prepend => "sub include;\n*include = sub { return '' } unless defined &include;\n",
		)->render($src, $vars);
	};
};

my $html = $render->(\%body);
is($@, '', 'the Health template renders with a logic readout') or diag($@);
like($html // '', qr/id="health_logic_readout"/, 'the Mood panel carries the readout');
like($html // '', qr/Rest on 2026-12-08/, 'the readout names the rest day');
like($html // '', qr/came back three times within 72 hours/, 'the readout names the recurrence');
like($html // '', qr/<script type="application\/json" id="health_logic">/,
	'the projection JSON is embedded for any JavaScript');
like($html // '', qr/"suggest_rest"/, 'the JSON carries the canonical fact');

my %no_logic = %body;
delete $no_logic{health_logic};
my $none = $render->(\%no_logic);
is($@, '', 'the page renders when health_logic is missing');
unlike($none // '', qr/id="health_logic_readout"/, 'no readout when health_logic is missing');
unlike($none // '', qr/<script type="application\/json" id="health_logic">/,
	'no projection JSON when health_logic is missing');

my %locked = %body;
$locked{health_logic} = { ok => 0, error => 'locked' };
my $off = $render->(\%locked);
is($@, '', 'the page renders when the derivation failed');
unlike($off // '', qr/id="health_logic_readout"/, 'no readout when the derivation failed');
unlike($off // '', qr/<script type="application\/json" id="health_logic">/,
	'no projection JSON when the derivation failed');

my %blank = %body;
$blank{health_logic} = { ok => 1, flat => [], suggest_rest => [], recur => [], facts => [], steps => 0 };
my $empty_html = $render->(\%blank);
is($@, '', 'the page renders when nothing is derived');
unlike($empty_html // '', qr/id="health_logic_readout"/, 'no readout when nothing is derived');
unlike($empty_html // '', qr/<script type="application\/json" id="health_logic">/,
	'no projection JSON when nothing is derived');

# --- the help topic ----------------------------------------------------------

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/readout/i, 'the Health help topic names the readout');
like($help, qr/rest is suggested/, 'the help topic names the rest suggestion');
like($help, qr/three times within seventy-two hours/, 'the help topic names the recurrence');

done_testing();

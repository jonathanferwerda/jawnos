# tests-for: lib/JawnOS/Domain/Say.pm templates/configure/misc_setting_list.html.ep perl/language.pl perl/help/topics_configure.pl
# covers:    The Voice mood precedence: unset/off/none mean no prosody, a named
#            mood is a manual override, and the new `persona` value follows the
#            Guide's own mood (via the_jawn_mood_voice) with a natural fallback.
#            Also the picker option, its core label in all sixteen languages,
#            and the help that names Persona in the mood sentence.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Encode qw(decode);
use JawnOSTest;

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

require(root() . '/lib/JawnOS/Domain/Say.pm') unless defined &subs::say_prosody_flags;

my $root = root();

# ------------------------------------------------------------------ precedence
#
# The mood the machine speaks with is read through say_prosody_profile. Stub
# the two reads it makes so every branch is pinned without a database and
# without a persona module.
my $setting;      # the stored say_prosody value
my $persona_mood; # what the_jawn_mood_voice returns

sub _profile {
	local *subs::misc_setting = sub {
		my ($key) = @_;
		return $key eq 'say_prosody' ? $setting : undef;
	};
	local *subs::the_jawn_mood_voice = sub { return $persona_mood };
	return subs::say_prosody_profile();
}

is( _profile_with(undef), '', 'unset means no prosody' );
is( _profile_with(''),    '', 'empty means no prosody' );
is( _profile_with('off'),   '', 'off is an explicit disable' );
is( _profile_with('none'),  '', 'none is an explicit disable' );
is( _profile_with('OFF'),   '', 'off is read without regard to case' );

is( _profile_with('natural'), 'natural', 'a named mood is a manual override' );
is( _profile_with('warm'),    'warm',    'warm wins as given' );
is( _profile_with('calm'),    'calm',    'calm wins as given' );
is( _profile_with('excited'), 'excited', 'excited wins as given' );
is( _profile_with('sad'),     'sad',     'sad wins as given' );

# persona follows the Guide's own mood.
is( _profile_with('persona', 'calm'),  'calm',    'persona with a calm mood speaks calm' );
is( _profile_with('persona', 'warm'),  'warm',    'persona with a warm mood speaks warm' );
is( _profile_with('persona', ''),      'natural', 'persona with no mood falls back to natural' );
is( _profile_with('persona', undef),   'natural', 'persona with no answer falls back to natural' );
is( _profile_with('persona', 'bogus'), 'natural', 'persona with an unknown mood falls back to natural' );
is( _profile_with('Persona', 'sad'),   'sad',     'persona is read without regard to case' );

is( _profile_with('bogus'), '', 'an unknown setting means no prosody' );
is( _profile_with('loud'),  '', 'another unknown setting means no prosody' );

# The whole rule, one call each, so a broken branch names itself.
sub _profile_with {
	my ($value, $mood) = @_;
	$setting = $value;
	$persona_mood = $mood;
	return _profile();
}

# ------------------------------------------------------------------ the picker
my $template = read_file("$root/templates/configure/misc_setting_list.html.ep");
like( $template, qr/id="say_prosody"/, 'the Voice mood select is still there' );
like( $template,
	qr/qw\(off persona natural warm calm excited sad\)/,
	'the select offers Off, Persona, then the named moods' );
like( $template,
	qr/persona[^\n]*?configure\.voice_mood_persona/,
	'the Persona option is labelled from the core catalog' );
like( $template, qr/ucfirst \$mood/, 'the named moods keep their existing literals' );
like( $template,
	qr/\$prosody_chosen = &subs::misc_setting\('say_prosody', \$dt\) \|\| 'off'/,
	'the unset default still displays as Off' );

# ------------------------------------------------------------------ the labels
my $lang_src = decode('UTF-8', read_file("$root/perl/language.pl"));
like( $lang_src, qr/my \@voice_mood_keys = qw\( configure\.voice_mood_persona \);/,
	'language.pl registers the Persona key as a core label' );
my ($block) = $lang_src =~ /my %voice_mood_labels = \((.*?)\n\);/s;
ok( defined $block, 'the Persona label block is present' );
my @block_codes = $block =~ /^\s*(\w+) => \[/mg;
is( scalar @block_codes, 16, 'the block writes all sixteen languages' );

my %want = (
	en => 'Persona',
	zh => '人格',
	fr => 'Persona',
	es => 'Persona',
	de => 'Persona',
	pt => 'Persona',
	hi => 'व्यक्तित्व',
	ar => 'الشخصية',
	bn => 'ব্যক্তিত্ব',
	ru => 'Персона',
	ja => 'ペルソナ',
	pa => 'ਪਾਤਰ',
	id => 'Persona',
	ko => '페르소나',
	it => 'Persona',
	tr => 'Kişilik',
);
my @codes = map { $_->{code} } @language::languages;
is( scalar @codes, 16, 'the app still offers sixteen interface languages' );
for my $code (@codes) {
	my $value = $language::catalog{$code}{'configure.voice_mood_persona'};
	is( $value, $want{$code}, "$code carries the Persona label" );
}

# ------------------------------------------------------------------ the help
my $help = decode('UTF-8', read_file("$root/perl/help/topics_configure.pl"));
like( $help,
	qr/Voice mood beside it colours the delivery — Off, Persona, Natural, Warm, Calm, Excited or Sad/,
	'the help lists Off, Persona, then the named moods' );
like( $help, qr/Persona follows the Guide’s own mood/,
	'the help says Persona follows the Guide' );
like( $help, qr/a named mood is a manual override/,
	'the help calls a named mood a manual override' );
like( $help, qr/Off leaves the voice at Piper’s defaults/,
	'the help says Off leaves Piper defaults' );

done_testing;

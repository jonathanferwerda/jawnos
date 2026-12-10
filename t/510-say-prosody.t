# tests-for: lib/JawnOS/Domain/Say.pm
# covers:    the Piper prosody helpers: a mood's CLI flags, the text shaping a
#            voice reads, the sentence split a phrased render uses, and the
#            offline post chain. All pure - no DB, no piper, no ffmpeg - so they
#            pin the numbers and the spelling a render uses.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Domain/Say.pm') unless defined &subs::say_prosody_flags;

is_deeply( [ subs::say_prosody_flags('') ], [], 'off means no flags' );
is_deeply( [ subs::say_prosody_flags('off') ], [], 'an unknown word means no flags' );

my @warm = subs::say_prosody_flags('warm');
is( scalar(@warm), 8, 'a mood sets four knobs, two argv words each' );
is_deeply( [ @warm[0, 2, 4, 6] ],
	[ '--length_scale', '--noise_scale', '--noise_w', '--sentence_silence' ],
	'in the C++ piper spelling (underscores, not dashes)' );

is( subs::say_shape_text("hello \x{2014} world..."), 'hello, world.', 'dash and ellipsis become pauses' );
is( subs::say_shape_text('**bold** and `code`'), 'bold and code.', 'markdown markers are not read aloud' );
is( subs::say_shape_text("one\ntwo"), 'one two.', 'line breaks become spaces' );
is( subs::say_shape_text('Already done!'), 'Already done!', 'a finished sentence is left alone' );

is_deeply( [ subs::say_split_sentences('One. Two! Three?') ],
	[ 'One.', 'Two!', 'Three?' ], 'a multi-sentence reply splits at its enders' );
is_deeply( [ subs::say_split_sentences('  One.   Two.  ') ],
	[ 'One.', 'Two.' ], 'padding and runs of whitespace are trimmed away' );
is_deeply( [ subs::say_split_sentences('Wait... what now?') ],
	[ 'Wait...', 'what now?' ], 'an ellipsis ends a sentence at its space' );
is_deeply( [ subs::say_split_sentences("Hmm\x{2026} yes.") ], [],
	'a unicode ellipsis alone is not an ender here' );
is_deeply( [ subs::say_split_sentences('Just one sentence.') ], [], 'one sentence is not a split' );
is_deeply( [ subs::say_split_sentences('...') ], [], 'punctuation alone is not a split' );
is_deeply( [ subs::say_split_sentences('') ], [], 'empty text is not a split' );

is( subs::say_post_filter_chain(''), '', 'no mood, no post chain' );
like( subs::say_post_filter_chain('warm'), qr/acompressor=/, 'a mood gets the level-and-tone chain' );
is( subs::say_post_filter_chain('warm'),
	'highpass=f=85,lowpass=f=11000,acompressor=threshold=-20dB:ratio=2.5:attack=8:release=180:makeup=1.5,equalizer=f=220:t=q:w=1.0:g=0.8',
	'the chain is the gentle one, under the 22.05 kHz source band' );

# The tuning budget: a mood may differ from neutral, but not by so much that
# Piper trades naturalness for artifacts.
foreach my $name (sort keys %subs::say_prosody_profiles) {
	my $p = $subs::say_prosody_profiles{$name};
	ok( $p->{'noise_scale'} <= 0.78, "$name: noise_scale stays modest" );
	ok( $p->{'length_scale'} >= 0.94 && $p->{'length_scale'} <= 1.12,
		"$name: length_scale stays in the 0.94..1.12 band" );
}

SKIP: {
	eval { require(root() . '/lib/JawnOS/Domain/Resolve.pm') };
	skip 'Resolve not loadable in this test', 2 unless defined &subs::say_voices;
	my $cs = subs::say_voice_spec('cloud:openai:tts-1');
	ok( $cs && (($cs->{'engine'} || '') eq 'cloud'), 'a cloud voice resolves to a cloud spec' );
	is( $cs->{'model'}, 'openai:tts-1', 'and keeps the provider:model form' );
}

# ---- the fallback voice -------------------------------------------------------
SKIP: {
	eval { require(root() . '/lib/JawnOS/Domain/Resolve.pm') };
	skip 'Resolve not loadable in this test', 3 unless defined &subs::say_voices && defined &subs::say_fallback_voice;
	# Stage one model file in the sandbox voices dir the helper reads.
	open(my $fh, '>', sandbox() . '/en_US-jonathan-medium.onnx') or die $!;
	close $fh;
	local *subs::voices_dir = sub { sandbox() };
	{
		local *subs::misc_setting = sub { my ($s) = @_; return $s eq 'say_voice_fallback' ? 'piper-jonathan' : undef };
		is(subs::say_fallback_voice(), 'piper-jonathan', 'a staged fallback voice is honoured');
	}
	{
		local *subs::misc_setting = sub { return 'piper-nope' };
		is(subs::say_fallback_voice(), subs::say_default_voice(), 'an unknown fallback is the house default');
	}
	{
		local *subs::misc_setting = sub { return undef };
		is(subs::say_fallback_voice(), subs::say_default_voice(), 'no fallback set means the house default');
	}
}

done_testing;

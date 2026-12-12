# tests-for: lib/JawnOS/Domain/TheJawnMood.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm
# covers:    The persona's bounded mood: a valence/arousal state with a 45-minute
#            half-life, deterministic name and voice maps, the event deltas that
#            feed it, and the one settings row the wrappers read and write. The
#            Guide's verdict and result hooks feed it only after a good ledger
#            update, and every mood helper is registered in the domain loader.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/TheJawnMood.pm";

my $tolerance = 1e-9;

sub near {
	my ($got, $want, $label) = @_;
	ok(defined $got && abs($got - $want) < $tolerance,
		$label . ' (' . (defined $got ? $got : 'undef') . ')');
}

sub state {
	my ($valence, $arousal, $updated) = @_;
	return { valence => $valence, arousal => $arousal, updated => $updated };
}

# ---------------------------------------------------------- neutral + normalize

my $neutral = subs::the_jawn_mood_neutral(1000);
is($neutral->{'valence'}, 0, 'neutral valence is 0');
is($neutral->{'arousal'}, 0.30, 'neutral arousal is 0.30');
is($neutral->{'updated'}, 1000, 'neutral keeps the supplied stamp');
is(subs::the_jawn_mood_neutral()->{'updated'}, 0, 'neutral with no stamp is 0');

my $high = subs::the_jawn_mood_normalize(state(5, -2, 100), 200);
is($high->{'valence'}, 1, 'normalize clamps a high valence');
is($high->{'arousal'}, 0, 'normalize clamps a low arousal');
is($high->{'updated'}, 100, 'normalize keeps a valid stamp');

my $low = subs::the_jawn_mood_normalize(state(-5, 9, 100), 200);
is($low->{'valence'}, -1, 'normalize clamps a low valence');
is($low->{'arousal'}, 1, 'normalize clamps a high arousal');

my $missing = subs::the_jawn_mood_normalize(undef, 55);
is($missing->{'valence'}, 0, 'a missing state falls back to neutral valence');
is($missing->{'arousal'}, 0.30, 'a missing state falls back to neutral arousal');
is($missing->{'updated'}, 55, 'a missing state stamps now');

my $bad = subs::the_jawn_mood_normalize({ valence => 'x', arousal => [], updated => 'not-a-time' }, 77);
is($bad->{'valence'}, 0, 'a bad valence falls back to neutral');
is($bad->{'arousal'}, 0.30, 'a bad arousal falls back to neutral');
is($bad->{'updated'}, 77, 'a bad stamp defaults to now');

# A fresh state does not decay: normalize stamps it, so decay to the same
# moment leaves it alone.
my $fresh = subs::the_jawn_mood_normalize(state(0.4, 0.7), 300);
is($fresh->{'updated'}, 300, 'a fresh state is stamped with now');
my $fresh_decay = subs::the_jawn_mood_decay($fresh, 300);
near($fresh_decay->{'valence'}, 0.4, 'a fresh state does not decay its valence');
near($fresh_decay->{'arousal'}, 0.7, 'a fresh state does not decay its arousal');

# ------------------------------------------------------------------ decay curve

my $half = subs::the_jawn_mood_decay(state(0.8, 0.7, 1000), 1000 + 2700);
near($half->{'valence'}, 0.4, 'valence halves after one 45-minute half-life');
near($half->{'arousal'}, 0.5, 'arousal distance from neutral halves too');
is($half->{'updated'}, 3700, 'decay stamps the moment asked for');

my $quarter = subs::the_jawn_mood_decay(state(0.8, 0.7, 0), 5400);
near($quarter->{'valence'}, 0.2, 'valence quarters after two half-lives');
near($quarter->{'arousal'}, 0.40, 'arousal reaches a quarter of its offset');

my $still = subs::the_jawn_mood_decay(state(0.5, 0.6, 1000), 1000);
near($still->{'valence'}, 0.5, 'dt 0 does not decay');
is($still->{'updated'}, 1000, 'dt 0 keeps the stamp');

my $backwards = subs::the_jawn_mood_decay(state(0.5, 0.6, 2000), 1000);
near($backwards->{'valence'}, 0.5, 'a negative dt does not decay');
is($backwards->{'updated'}, 1000, 'a negative dt takes the moment asked for');

# ------------------------------------------------------------- event transition

my %delta = (
	praise   => [ 0.18,  0.04 ],
	success  => [ 0.10,  0.03 ],
	greeting => [ 0.07,  0.03 ],
	dislike  => [ -0.20, 0.05 ],
	failure  => [ -0.14, 0.08 ],
	refusal  => [ -0.12, 0.06 ],
	rest     => [ 0.02, -0.12 ],
);

for my $event (sort keys %delta) {
	my ($dv, $da) = @{ $delta{$event} };
	my $next = subs::the_jawn_mood_step(state(0, 0.30, 100), $event, 100);
	near($next->{'valence'}, $dv, "$event changes valence by its delta");
	near($next->{'arousal'}, 0.30 + $da, "$event changes arousal by its delta");
	is($next->{'updated'}, 100, "$event stamps the moment asked for");
}

my $clamped_high = subs::the_jawn_mood_step(state(0.99, 0.99, 0), 'praise', 0);
is($clamped_high->{'valence'}, 1, 'an event clamps valence at 1');
is($clamped_high->{'arousal'}, 1, 'an event clamps arousal at 1');

my $clamped_low = subs::the_jawn_mood_step(state(-0.99, 0.01, 0), 'dislike', 0);
is($clamped_low->{'valence'}, -1, 'an event clamps valence at -1');
near($clamped_low->{'arousal'}, 0.06, 'an event clamps arousal above 0');

my $rest_zero = subs::the_jawn_mood_step(state(0, 0.05, 0), 'rest', 0);
is($rest_zero->{'arousal'}, 0, 'rest clamps arousal at 0');

# The step decays first, then adds its delta.
my $stepped = subs::the_jawn_mood_step(state(0.8, 0.7, 1000), 'praise', 1000 + 2700);
near($stepped->{'valence'}, 0.58, 'step decays before adding the praise delta');
near($stepped->{'arousal'}, 0.54, 'step decays before adding the praise delta (arousal)');

# An unknown event only decays.
my $unknown = subs::the_jawn_mood_step(state(0.8, 0.7, 1000), 'mystery', 1000 + 2700);
near($unknown->{'valence'}, 0.4, 'an unknown event decays only (valence)');
near($unknown->{'arousal'}, 0.5, 'an unknown event decays only (arousal)');
my $unknown_same = subs::the_jawn_mood_step(state(0.8, 0.7, 1000), '', 1000);
near($unknown_same->{'valence'}, 0.8, 'an empty event changes nothing at dt 0');

# --------------------------------------------------------------- name thresholds

is(subs::the_jawn_mood_name(state(-0.30, 0.55, 0)), 'concerned',
	'concerned at the low-valence, high-arousal threshold');
is(subs::the_jawn_mood_name(state(-0.50, 0.90, 0)), 'concerned',
	'a strongly negative, aroused mood is concerned');
is(subs::the_jawn_mood_name(state(-0.30, 0.549, 0)), 'tired',
	'below the concerned arousal is tired');
is(subs::the_jawn_mood_name(state(-0.30, 0.0, 0)), 'tired',
	'a low mood with no arousal is tired');
is(subs::the_jawn_mood_name(state(0.35, 0.60, 0)), 'playful',
	'playful at the positive, aroused threshold');
is(subs::the_jawn_mood_name(state(0.35, 0.599, 0)), 'pleased',
	'positive but not aroused enough is pleased');
is(subs::the_jawn_mood_name(state(0.0, 0.65, 0)), 'curious',
	'curious at the high-arousal threshold');
is(subs::the_jawn_mood_name(state(0.0, 0.18, 0)), 'focused',
	'focused at the low-arousal threshold');
is(subs::the_jawn_mood_name(state(0.0, 0.181, 0)), 'calm',
	'just above the focused threshold is calm');
is(subs::the_jawn_mood_name(state(0.0, 0.30, 0)), 'calm',
	'a neutral state is calm');
is(subs::the_jawn_mood_name(state(-0.29, 0.30, 0)), 'calm',
	'valence just above the tired threshold is not tired');

# -------------------------------------------------------------- voice thresholds

is(subs::the_jawn_mood_voice_for(state(0.45, 0.60, 0)), 'excited',
	'excited at the positive, aroused threshold');
is(subs::the_jawn_mood_voice_for(state(0.90, 0.59, 0)), 'warm',
	'positive without enough arousal is warm, not excited');
is(subs::the_jawn_mood_voice_for(state(0.44, 0.90, 0)), 'warm',
	'just below the excited valence is warm');
is(subs::the_jawn_mood_voice_for(state(0.18, 0.30, 0)), 'warm',
	'warm at the positive-valence threshold');
is(subs::the_jawn_mood_voice_for(state(-0.30, 0.30, 0)), 'sad',
	'sad at the negative-valence threshold');
is(subs::the_jawn_mood_voice_for(state(-0.29, 0.10, 0)), 'calm',
	'just above the sad threshold with low arousal is calm');
is(subs::the_jawn_mood_voice_for(state(0.0, 0.22, 0)), 'calm',
	'calm at the low-arousal threshold');
is(subs::the_jawn_mood_voice_for(state(0.0, 0.23, 0)), 'natural',
	'just above the calm threshold is natural');
is(subs::the_jawn_mood_voice_for(state(0.0, 0.30, 0)), 'natural',
	'a neutral state speaks naturally');

# ----------------------------------------------------------------- determinism

my $input = state(0.42, 0.58, 1234);
is_deeply(subs::the_jawn_mood_step($input, 'success', 2000),
	subs::the_jawn_mood_step($input, 'success', 2000),
	'the transition is deterministic');
is(subs::the_jawn_mood_name($input), subs::the_jawn_mood_name($input),
	'the name is deterministic');
is(subs::the_jawn_mood_voice_for($input), subs::the_jawn_mood_voice_for($input),
	'the voice is deterministic');
is(subs::the_jawn_mood_words_for($input), subs::the_jawn_mood_words_for($input),
	'the words are deterministic');

# -------------------------------------------------------------- wording per mood

# One state per named mood, and the delivery hint each must carry.
my %wording_state = (
	concerned => state(-0.50, 0.90, 0),
	tired     => state(-0.50, 0.10, 0),
	playful   => state(0.50, 0.70, 0),
	pleased   => state(0.50, 0.30, 0),
	curious   => state(0.0, 0.70, 0),
	focused   => state(0.0, 0.10, 0),
	calm      => state(0.0, 0.30, 0),
);
my %wording_hint = (
	concerned => qr/gentle and careful/,
	tired     => qr/soft and brief/,
	playful   => qr/light, dry touch/,
	pleased   => qr/warmth and ease/,
	curious   => qr/one real question/,
	focused   => qr/spare and precise/,
	calm      => qr/even and unhurried/,
);
for my $name (sort keys %wording_state) {
	my $words = subs::the_jawn_mood_words_for($wording_state{$name});
	is(subs::the_jawn_mood_name($wording_state{$name}), $name, "the state maps to $name");
	like($words, qr/your mood is \Q$name\E/, "$name words name the mood");
	like($words, $wording_hint{$name}, "$name words carry their delivery hint");
	like($words, qr/never announce the mood/, "$name words keep the honesty floor");
}

# A missing state is the neutral calm line, and no words claim a feeling.
my $neutral_words = subs::the_jawn_mood_words_for(undef);
like($neutral_words, qr/your mood is calm/, 'a missing state reads as calm');
unlike($neutral_words, qr/\bI feel\b/i, 'the words never claim a feeling');

# ------------------------------------------------------------- wording wrapper

{
	no warnings 'redefine';
	local *subs::rightNow = sub { 0 };
	local *subs::the_jawn_mood_read = sub { state(0.50, 0.70, 0) };
	like(subs::the_jawn_mood_words(), qr/your mood is playful/,
		'the wrapper reads the mood and names it');
}

{
	no warnings 'redefine';
	local *subs::rightNow = sub { 0 };
	local *subs::the_jawn_mood_read = sub { die "no mood\n" };
	is(subs::the_jawn_mood_words(), '', 'a dying read adds no words');
}

# ------------------------------------------------------------- database wrappers

{
	no warnings 'redefine';
	my $captured;
	local *subs::setting_setter = sub { $captured = $_[0]; return { ok => 1 }; };
	my $ok = subs::the_jawn_mood_write(state(0.5, 0.6, 123));
	is($ok, 1, 'the write reports success');
	is($captured->{'app'}, '__president', 'the write uses the persona app');
	is($captured->{'setting'}, 'the_jawn_mood', 'the write uses the mood setting');
	is($captured->{'device'}, 'all', 'the write targets the house row');
	my $decoded = JSON::PP::decode_json($captured->{'value'});
	near($decoded->{'valence'}, 0.5, 'the write serialises the valence');
	near($decoded->{'arousal'}, 0.6, 'the write serialises the arousal');
	is($decoded->{'updated'}, 123, 'the write serialises the stamp');
}

{
	no warnings 'redefine';
	local *subs::setting_setter = sub { die "no database\n" };
	is(subs::the_jawn_mood_write(state(0, 0.30, 0)), 0,
		'a dying setter makes the write report failure');
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return undef };
	my $missing = subs::the_jawn_mood_read(500);
	is($missing->{'valence'}, 0, 'a missing setting reads neutral valence');
	is($missing->{'arousal'}, 0.30, 'a missing setting reads neutral arousal');
	is($missing->{'updated'}, 500, 'a missing setting reads the moment asked for');
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return '{not json' };
	my $bad = subs::the_jawn_mood_read(600);
	is($bad->{'valence'}, 0, 'a bad setting reads neutral valence');
	is($bad->{'updated'}, 600, 'a bad setting reads the moment asked for');
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { die "no database\n" };
	my $gone = subs::the_jawn_mood_read(700);
	is($gone->{'valence'}, 0, 'a dying getter reads neutral valence');
	is($gone->{'updated'}, 700, 'a dying getter reads the moment asked for');
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json(state(0.8, 0.7, 1000));
	};
	my $decayed = subs::the_jawn_mood_read(1000 + 2700);
	near($decayed->{'valence'}, 0.4, 'the read decays the stored valence');
	near($decayed->{'arousal'}, 0.5, 'the read decays the stored arousal');
	is($decayed->{'updated'}, 3700, 'the read stamps the moment asked for');
}

{
	no warnings 'redefine';
	my $written;
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json(state(0, 0.30, 100));
	};
	local *subs::setting_setter = sub { $written = $_[0]; return { ok => 1 }; };
	my $next = subs::the_jawn_mood_event('praise', 100);
	near($next->{'valence'}, 0.18, 'the event reads, steps and returns the new valence');
	near($next->{'arousal'}, 0.34, 'the event reads, steps and returns the new arousal');
	is($next->{'updated'}, 100, 'the event stamps the moment asked for');
	ok($written, 'the event writes the new state');
	my $decoded = JSON::PP::decode_json($written->{'value'});
	near($decoded->{'valence'}, 0.18, 'the written row carries the new valence');
}

{
	no warnings 'redefine';
	# A mood stamped at the clock reading, so the read does not decay it first.
	local *subs::rightNow = sub { 0 };
	local *subs::setting_grabber = sub {
		return JSON::PP::encode_json(state(0.5, 0.7, 0));
	};
	is(subs::the_jawn_mood_voice(), 'excited', 'the voice reads the stored mood and maps it');
}

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { die "no database\n" };
	is(subs::the_jawn_mood_voice(), 'natural',
		'the voice falls back to natural when the read dies');
}

{
	no warnings 'redefine';
	# rightNow() is epoch milliseconds; the mood half-life is in seconds.
	local *subs::rightNow = sub { 1_700_000_000_000 };
	local *subs::setting_grabber = sub { return undef };
	my $now = subs::the_jawn_mood_read();
	is($now->{'updated'}, 1_700_000_000,
		'the house clock is read as seconds, not milliseconds');
}

# ---------------------------------------------------------------- loader + guide

my @mood_subs = qw(
	the_jawn_mood_neutral the_jawn_mood_normalize the_jawn_mood_decay
	the_jawn_mood_step the_jawn_mood_name the_jawn_mood_voice_for
	the_jawn_mood_words_for the_jawn_mood_read the_jawn_mood_write
	the_jawn_mood_event the_jawn_mood_voice the_jawn_mood_words
);

unless (subs->can('provides')) {
	require JawnOS::Domain::Loader;
}
my @unprovided = grep { !subs::provides($_) } @mood_subs;
is_deeply(\@unprovided, [], 'the domain loader provides every mood sub')
	or diag('unprovided: ' . join(', ', @unprovided));

my $loader_src = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my ($row) = $loader_src =~ /JawnOS::Domain::TheJawnMood'\s+for\s+qw\(([^)]*)\)/;
ok(defined $row, 'the loader names the mood module');
my %mapped = map { $_ => 1 } split ' ', ($row // '');
my @unmapped = grep { !$mapped{$_} } @mood_subs;
is_deeply(\@unmapped, [], 'every mood sub is in the TheJawnMood row')
	or diag('unmapped: ' . join(', ', @unmapped));

my $guide_src = read_file("$root/lib/JawnOS/Domain/Guide.pm");
my ($verdict_body) = $guide_src =~ /sub guide_turn_verdict\s*\{(.*?)^\}/ms;
ok(defined $verdict_body, 'guide_turn_verdict was found');
like($verdict_body,
	qr/eval\s*\{\s*&subs::the_jawn_mood_event\(\$verdict \? 'praise' : 'dislike'\)\s*\}/,
	'the verdict feeds praise or dislike to the mood');
like($verdict_body, qr/if \$res && \$res->rows;/,
	'the verdict event runs only after a rows update');

my ($result_body) = $guide_src =~ /sub guide_turn_result\s*\{(.*?)^\}/ms;
ok(defined $result_body, 'guide_turn_result was found');
like($result_body,
	qr/eval\s*\{\s*&subs::the_jawn_mood_event\(\$effective_ok \? 'success' : 'failure'\)\s*\}/,
	'the result feeds success or failure to the mood');
like($result_body, qr/if \$res && \$res->rows && !\$kept;/,
	'the result event runs only after a rows update and not on a kept outcome');

done_testing();

# tests-for: lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Loader.pm
# covers:    the OpenCode provider — its key setting, its model prefix, its free
#           ids and the live catalogue parser — and the Go allowance windows the
#           balance read shows as the time available.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai2;
require JawnOS::Domain::Ai3;

my %provider = map { $_->{'id'} => $_ } @{ subs::ai_providers() };
ok( $provider{'opencode'}, 'OpenCode is offered as a provider' );
is_deeply( [ map { $_->[0] } @{ $provider{'opencode'}{'keys'} } ], ['opencode_key'],
	'it takes one API key' );
ok( ( grep { $_ eq 'opencode_key' } subs::ai_key_settings() ),
	'the key is saved as a secret' );
is( subs::ai_model_provider('opencode:deepseek-v4.1-flash'), 'opencode',
	'an opencode model routes to opencode' );
is( subs::ai_model_provider('opencode:claude-sonnet-5-5'), 'opencode',
	'and so does a model of another family' );

# The free ids ride in the same list; ai_model_paid reads free_models, so an
# account out of Go credit hides only the paid models.
my %offered = map { $_ => 1 } @{ $provider{'opencode'}{'models'} || [] };
my @free = @{ $provider{'opencode'}{'free_models'} || [] };
ok( scalar @free, 'the free ids are named' );
ok( ( grep { $_ eq 'big-pickle' } @free ), 'a free OpenCode model is named' );
is_deeply( [ grep { !$offered{$_} } @free ], [], 'every free id is offered in the model list' );
is( subs::ai_model_paid('opencode:big-pickle'), 0, 'a free OpenCode model is not billed' );
is( subs::ai_model_paid('opencode:deepseek-v4.1-flash-free'), 0,
	'nor is a free id of another family' );
is( subs::ai_model_paid('opencode:deepseek-v4.1-flash'), 1,
	'a paid OpenCode model still is' );
is( subs::ai_model_bucket('opencode:big-pickle'), 'opencode',
	'a free model still draws on the OpenCode bucket' );

# The static fallback carries the Muse family the gateway serves, so a fresh
# install (or an offline machine) still offers it.
ok( ( grep { $_ eq 'muse-ember-1.0' } @{ $provider{'opencode'}{'models'} } ),
	'Muse Ember is offered' );
ok( ( grep { $_ eq 'muse-ember-1.1-free' } @free ),
	'and the free Muse Ember is named free' );

# The live catalogue parser: chat models only, free only when both text prices
# are 0. A decision, image or embedding model never reaches the chat picker, a
# repeat is kept once, and an unpriced chat model stays paid rather than free.
my $live_doc = { data => [
	{ id => 'muse-ember-1.0', type => 'chat',
		cost => { text => { input => { price => 0.1 }, output => { price => 0.5 } } } },
	{ id => 'muse-ember-1.1-free', type => 'chat',
		cost => { text => { input => { price => 0 }, output => { price => 0 } } } },
	{ id => 'jev-1.13', type => 'decision',
		cost => { text => { input => { price => 0.042 }, output => { price => 0 } } } },
	{ id => 'gpt-image-2.5-sunburst', type => 'image' },
	{ id => 'text-embedding-3-small', type => 'embedding' },
	{ id => 'unpriced-model', type => 'chat' },
	{ id => 'muse-ember-1.0', type => 'chat' },
] };
my $live = subs::ai_opencode_catalogue_from_doc($live_doc);
is_deeply( $live->{'models'}, [ 'muse-ember-1.0', 'muse-ember-1.1-free', 'unpriced-model' ],
	'the live list keeps chat models once and drops the other kinds' );
is_deeply( $live->{'free_models'}, [ 'muse-ember-1.1-free' ],
	'both-zero text prices are the free rule' );

# The hosted usage document: three meters, each with a percent used and the clock
# it resets. 2023-11-14T22:13:20Z, so the reset clocks below are ordinary ones.
my $now = 1_700_000_000_000;
my $doc = {
	usage => {
		rolling => { status => 'ok', percent => 12, resetsAt => '2023-11-15T00:26:38Z' },
		weekly  => { status => 'ok', percent => 34, resetsAt => '2023-11-18T02:13:20Z' },
		monthly => { status => 'ok', percent => 56, resetsAt => '2023-11-26T22:13:20Z' },
	},
};
my $note = subs::ai_balance_opencode_note($doc, $now);
like( $note, qr/5h 88% left/,    'the five-hour window shows what is left' );
like( $note, qr/week 66% left/,  'the weekly window shows what is left' );
like( $note, qr/month 44% left/, 'the monthly window shows what is left' );
like( $note, qr/5h 88% left \(resets in 2h 13m\)/, 'and when the five-hour window resets' );
like( $note, qr/week 66% left \(resets in 3d 4h\)/, 'and when the week resets' );

# A limited window is empty even when its percent is over 100.
my $limited = subs::ai_balance_opencode_note(
	{ usage => { rolling => { status => 'limited', percent => 132 } } }, $now );
is( $limited, '5h 0% left', 'a limited window reads empty' );

# used/limit is the other shape, and a numeric resetsAt is milliseconds.
my $ms = subs::ai_balance_opencode_note(
	{ usage => { weekly => { used => 25, limit => 100, resetsAt => $now + 3 * 86400000 } } },
	$now );
is( $ms, 'week 75% left (resets in 3d 0h)', 'used/limit and a millisecond reset read too' );

# The local server nests the meters under go; the hosted one may nest them under
# data. Both are accepted.
my $nested = subs::ai_balance_opencode_note(
	{ data => { go => { monthly => { percent => 90 } } } }, $now );
is( $nested, 'month 10% left', 'a nested report reads too' );

is( subs::ai_balance_opencode_note({}, $now), '', 'a report with no meter has no note' );

done_testing();

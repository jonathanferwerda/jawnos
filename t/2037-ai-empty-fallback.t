# tests-for: lib/JawnOS/Domain/Ai2.pm
# covers:    ai_chat_parts_with_fallback tries the fallback model when the
#           primary answers with no readable content (an empty body or reasoning
#           only), as it already does for a transport error; a primary that
#           returns an image/media part with no text stays the answer, not a
#           reason to call another model.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

subs::preload($_) for qw(ai_chat_parts ai_chat_parts_with_fallback ai_chat_with_fallback);

{ package crew;
  sub resolve_model { return $_[0] }
}

my @calls;
local *subs::say_it = sub { return 1 };
local *subs::ai_chat_parts = sub {
	my ($model) = @_;
	push @calls, $model;
	if ($model eq 'primary-empty') {
		return ([ { type => 'text', text => '' } ], undef);
	}
	if ($model eq 'primary-thinking') {
		return ([ { type => 'reasoning', text => 'thinking only' } ], undef);
	}
	if ($model eq 'primary-image') {
		return ([ { type => 'image', url => 'https://example.invalid/x.png' } ], undef);
	}
	if ($model eq 'primary-text') {
		return ([ { type => 'text', text => 'direct' } ], undef);
	}
	if ($model eq 'primary-down') {
		return (undef, 'connection refused');
	}
	if ($model eq 'fallback') {
		return ([ { type => 'text', text => 'fallback answer' } ], undef);
	}
	return ([ { type => 'text', text => $model } ], undef);
};

sub run_call {
	my ($primary, $fallback) = @_;
	@calls = ();
	my ($parts, $err) = subs::ai_chat_parts_with_fallback($primary, $fallback,
		[ { role => 'user', content => 'hi' } ], undef, 'help_assistant', {});
	return ($parts, $err, \@calls);
}

{
	my ($parts, $err, $calls) = run_call('primary-empty', 'fallback');
	ok(!$err, 'an empty primary answer is recovered by the fallback');
	is(subs::ai_parts_text($parts, 'text'), 'fallback answer', 'the fallback answer is returned');
	is_deeply($calls, [ 'primary-empty', 'fallback' ], 'both models were tried in order');

	($parts, $err, $calls) = run_call('primary-thinking', 'fallback');
	ok(!$err, 'a reasoning-only primary answer falls back');
	is(subs::ai_parts_text($parts, 'text'), 'fallback answer', 'to the readable fallback');
	is_deeply($calls, [ 'primary-thinking', 'fallback' ], 'and the fallback was called');

	($parts, $err, $calls) = run_call('primary-text', 'fallback');
	ok(!$err, 'a normal text answer needs no fallback');
	is(subs::ai_parts_text($parts, 'text'), 'direct', 'and stays the answer');
	is_deeply($calls, [ 'primary-text' ], 'the fallback is not called');

	($parts, $err, $calls) = run_call('primary-image', 'fallback');
	ok(!$err, 'a media-only answer is a real answer');
	is_deeply($calls, [ 'primary-image' ], 'so no fallback is spent on it');

	($parts, $err, $calls) = run_call('primary-down', 'fallback');
	ok(!$err, 'a transport error still falls back');
	is(subs::ai_parts_text($parts, 'text'), 'fallback answer', 'to the fallback model');
	is_deeply($calls, [ 'primary-down', 'fallback' ], 'trying both');
}

done_testing();

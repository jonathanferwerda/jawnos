package subs;

# Travel AI: the house's own answer about the ground a Travel window is looking
# at. The panel asks a question about the map on screen; the controller
# collects the facts (measured maps in view, places in view, the saved look's
# counts, a reverse-geocoded place name) and this builds the bounded context
# the model is given, then calls the Travel role. The prompt carries names and
# counts only: raw latitude and longitude stay out of the text, so a coordinate
# never leaves as free text.
#
# The role is `travel_assistant` (a mapping model can be picked for it without
# changing the Guide); when it is not set the Guide's role answers, so a house
# with only Guide configured still gets a Travel panel.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';

use constant TRAVEL_AI_ROLE => 'travel_assistant';
use constant TRAVEL_AI_FALLBACK_ROLE => 'help_assistant';
use constant TRAVEL_AI_NAME_LIMIT => 60;
use constant TRAVEL_AI_ASK_LIMIT => 1000;

sub _travel_ai_num {
	my ($value) = @_;
	return undef unless defined $value && !ref $value && "$value" =~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

# The bounded question the panel sent: no empty ask, no unbounded text.
sub travel_ai_question {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	my $q = "$text";
	$q =~ s/^\s+|\s+$//g;
	$q =~ s/\s+/ /g;
	return '' unless length $q;
	return substr($q, 0, TRAVEL_AI_ASK_LIMIT);
}

# The view the client named, from the bounds the engine hands viewBounds. A box
# that is not a real box is no view at all, as in travel_look_view_from.
sub travel_ai_view {
	my ($c) = @_;
	my $nw_lat = $c->param('nw_lat');
	my $nw_lon = $c->param('nw_lon');
	my $se_lat = $c->param('se_lat');
	my $se_lon = $c->param('se_lon');
	if (!(defined $nw_lat && length $nw_lat && defined $se_lat && length $se_lat)) {
		$nw_lat = $c->param('maxLat');
		$nw_lon = $c->param('minLon');
		$se_lat = $c->param('minLat');
		$se_lon = $c->param('maxLon');
	}
	my %view = (
		nw => { lat => 0 + ($nw_lat // 0), lon => 0 + ($nw_lon // 0) },
		se => { lat => 0 + ($se_lat // 0), lon => 0 + ($se_lon // 0) },
		z  => 0 + ($c->param('z') // 15),
		provider => $c->param('provider') // '',
	);
	my $key = &subs::travel_look_key(
		$view{'nw'}{'lat'}, $view{'nw'}{'lon'},
		$view{'se'}{'lat'}, $view{'se'}{'lon'},
		$view{'z'}
	);
	return undef unless defined $key;
	$view{'key'} = $key;
	return \%view;
}

# Whether a point lies in a view's box.
sub travel_ai_view_has {
	my ($view, $lat, $lon) = @_;
	return 0 unless ref $view eq 'HASH' && ref $view->{'nw'} eq 'HASH' && ref $view->{'se'} eq 'HASH';
	my $a = _travel_ai_num($lat);
	my $b = _travel_ai_num($lon);
	return 0 unless defined $a && defined $b;
	return ($a <= $view->{'nw'}{'lat'} && $a >= $view->{'se'}{'lat'}
		&& $b >= $view->{'nw'}{'lon'} && $b <= $view->{'se'}{'lon'}) ? 1 : 0;
}

# A short safe name: trimmed, no path, no markup, bounded.
sub _travel_ai_name {
	my ($value) = @_;
	return '' unless defined $value && !ref $value;
	my $n = "$value";
	$n =~ s/^.*[\\\/]//;
	$n =~ s/\s+/ /g;
	$n =~ s/^\s+|\s+$//g;
	$n =~ s/[<>"&]/ /g;
	$n =~ s/\s+/ /g;
	return substr($n, 0, TRAVEL_AI_NAME_LIMIT);
}

# The context block handed to the model: the view in words (a place name when
# one of the measured places is inside it, the zoom, the provider), what maps
# cover the ground, the saved look (counts, whether a measured map covered it),
# and the places in the box. Coordinates are never put in the block as text.
# $facts: { zoom, provider, maps => [{name,guessed}], places => [{name}],
#           look => {...}, click => 'place name', usual => {..}, once => [] }
sub travel_ai_context {
	my ($facts) = @_;
	$facts = {} unless ref $facts eq 'HASH';
	my $maps = (ref $facts->{'maps'} eq 'ARRAY') ? $facts->{'maps'} : [];
	my $places = (ref $facts->{'places'} eq 'ARRAY') ? $facts->{'places'} : [];
	my $look = (ref $facts->{'look'} eq 'HASH') ? $facts->{'look'} : undef;
	my $click = _travel_ai_name($facts->{'click'} // '');
	my @lines;
	my $where = 'the map on screen';
	my @pn = grep { length } map { _travel_ai_name($_->{'name'} // '') } @{$places};
	if (@pn == 1) { $where = 'the ground around ' . $pn[0]; }
	elsif (@pn > 1) {
		my $show = @pn > 3 ? 3 : scalar @pn;
		$where = 'the ground around ' . join(', ', @pn[0 .. $show - 1])
			. (@pn > $show ? ' and ' . (scalar @pn - $show) . ' more' : '');
	}
	my $zoom = _travel_ai_num($facts->{'zoom'});
	$zoom = defined $zoom ? int($zoom + 0.5) : undef;
	my $provider = _travel_ai_name($facts->{'provider'} // '');
	push @lines, 'VIEW: ' . $where
		. ' (zoom ' . (defined $zoom ? $zoom : 'not given') . ', provider ' . (length $provider ? $provider : 'none') . ').';
	if (length $click) { $lines[-1] .= ' A place name the map service gives for it: ' . $click . '.'; }
	if (@{$maps}) {
		my $show = @{$maps} > 6 ? 6 : scalar @{$maps};
		my @m = map {
			($_->{'guessed'} ? 'a guessed map ' : '') . (_travel_ai_name($_->{'name'} // '') || 'an unnamed map')
		} @{$maps}[0 .. $show - 1];
		push @lines, 'MEASURED MAPS IN VIEW: ' . join('; ', @m) . (@{$maps} > $show ? '; and more' : '') . '.';
	}
	else { push @lines, 'MEASURED MAPS IN VIEW: none.'; }
	if (@pn) {
		my $show = @pn > 10 ? 10 : scalar @pn;
		push @lines, 'PLACES IN VIEW (measured home plates): ' . join(', ', @pn[0 .. $show - 1])
			. (@pn > $show ? ' and more' : '') . '.';
	}
	else { push @lines, 'PLACES IN VIEW (measured home plates): none.'; }
	if ($look) {
		my $fixes = _travel_ai_num($look->{'fixes'}) // 0;
		my $visits = _travel_ai_num($look->{'visits'}) // 0;
		push @lines, 'SAVED LOOK: saved '
			. ($look->{'placed'} ? 'over measured ground' : 'over ground with no measured map')
			. ', fixes in the ground ' . int($fixes)
			. ', visits the fixes belong to ' . int($visits) . '.';
		my $lname = _travel_ai_name($look->{'name'} // '');
		push @lines, 'SAVED LOOK NAME: ' . $lname . '.' if length $lname;
	}
	else { push @lines, 'SAVED LOOK: none saved for this exact cell yet.'; }
	if (ref $facts->{'usual'} eq 'HASH' && @{ $facts->{'usual'}{'names'} || [] }) {
		push @lines, 'USUAL PATHS (from recorded fixes): '
			. join(', ', map { _travel_ai_name($_) } @{ $facts->{'usual'}{'names'} }[ 0 .. 7 ]) . '.';
	}
	else { push @lines, 'USUAL PATHS: not derived yet - the house has not built a usual-paths summary for this view.'; }
	if (ref $facts->{'once'} eq 'ARRAY' && @{ $facts->{'once'} }) {
		push @lines, 'ONE-TIME SPOTS: '
			. join(', ', map { _travel_ai_name($_) } @{ $facts->{'once'} }[ 0 .. 7 ]) . '.';
	}
	else { push @lines, 'ONE-TIME SPOTS: not derived yet.'; }
	push @lines, 'ROADS AND WATER: no vector road or water data for this view is given here unless a map above is measured ground; do not invent street or water names.';
	push @lines, 'The house never puts raw coordinates in this block; name the ground by its place name or zoom.';
	return join("\n", @lines);
}

# The system prompt the model is given: the house's facts, a clear rule about
# what it does not know, and the shape of the answer the panel shows.
sub travel_ai_system_prompt {
	my ($context) = @_;
	$context = '' unless defined $context;
	return "You are the Travel assistant inside JawnOS, a self-hosted personal map app. "
		. "You answer questions about the ground the person is looking at in the Travel window: "
		. "the roads and water that may run through it, the measured maps and places the house already knows there, "
		. "the saved looks and how often the person has been there, and what the house can and cannot say. "
		. "Use ONLY the facts in the CONTEXT below, plus general geographic knowledge that does not invent a specific street, water body, or property name. "
		. "If the context does not name a road, a water body, or a place, say plainly that the house has not named it rather than guessing. "
		. "Do not repeat or guess the person's private data beyond the counts and names given here. "
		. "Keep the answer to two or three short sentences unless they ask for more.\n\n"
		. "CONTEXT:\n" . $context . "\n";
}

# The answer shape: trim a model reply to what the panel can show and keep it
# bounded. An empty reply is an error, never an invented answer.
sub travel_ai_trim {
	my ($text) = @_;
	return '' unless defined $text && !ref $text;
	my $t = "$text";
	$t =~ s/^\s+|\s+$//g;
	$t =~ s/\r\n/\n/g;
	$t =~ s/\n{3,}/\n\n/g;
	$t = substr($t, 0, 4000);
	return $t;
}

# One Travel panel question: build the context, call the role, return the
# answer and the facts used. The role falls back to the Guide's when the Travel
# role is unset, and an unreachable role answers the plain error (no invented
# answer).
sub travel_ai_ask {
	my ($facts, $question) = @_;
	my $q = &travel_ai_question($question);
	return { error => 'ask a question about the map first', answer => '', context_used => {} } unless length $q;
	my $context = &travel_ai_context($facts);
	my $system = &travel_ai_system_prompt($context);
	my $role = TRAVEL_AI_ROLE;
	my ($primary) = eval { &subs::ai_role_models(TRAVEL_AI_ROLE) };
	if (!defined $primary || !length $primary) {
		$role = TRAVEL_AI_FALLBACK_ROLE;
		($primary) = eval { &subs::ai_role_models(TRAVEL_AI_FALLBACK_ROLE) };
	}
	my $used = {
		role => $role,
		view_key => ($facts->{'view_key'} // ''),
		maps => scalar @{ (ref $facts->{'maps'} eq 'ARRAY' ? $facts->{'maps'} : []) },
		places => scalar @{ (ref $facts->{'places'} eq 'ARRAY' ? $facts->{'places'} : []) },
		look => ($facts->{'look'} ? 1 : 0),
	};
	if (!defined $primary || !length $primary) {
		return { error => 'no Travel model is set', answer => '', context_used => $used };
	}
	my $thinking = eval { &subs::ai_role_thinking_effective($role) };
	my ($text, $err) = &subs::ai_chat_role($role, [
		{ role => 'system', content => $system },
		{ role => 'user', content => $q },
	], $thinking);
	my $answer = &travel_ai_trim($text);
	if ($err || !length $answer) {
		return {
			error => $err || 'the Travel assistant returned nothing readable',
			answer => '',
			role => $role,
			context_used => $used,
		};
	}
	return { answer => $answer, role => $role, context_used => $used };
}

1;

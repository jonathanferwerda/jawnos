package subs;

# Memory: the shared context model for the Guide and Pen.
#
# The archive (guide_turn rows, or the mailbox's pen rows) is the source of
# truth; a prompt is a view of it. This module holds only the pure logic: the
# small JSON object one conversation keeps, how a turn moves its focus and
# referent stack, how the recent window is selected, how older turns are
# queried and ranked, and the prompt block both agents read. It touches no
# database and no model: the thin load/save adapters live beside the archive
# they own (Guide.pm for the Guide, Sent.pm for Pen).
#
# The shape is documented in docs/AGENTS-facts.md and .shots/context-framing.md.
# Every function returns plain data and never mutates its caller's hashrefs.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
use Mojo::JSON qw(decode_json encode_json);

my $REFERENT_CAP = 3;
my $SEGMENT_CAP = 12;
my $RECENT_CAP = 6;
my $SUMMARY_CAP = 1200;
my $PROMPT_LINE_CAP = 400;
my $PROMPT_CHAR_CAP = 8000;
my $RECALL_CAP = 5;
my $FOCUS_MAX_TURNS = 3;
my $FOCUS_MAX_MS = 30 * 60 * 1000;
my $FOCUS_MIN_CONFIDENCE = 0.35;

my %MEMORY_STOP = map { $_ => 1 } qw(
	a an the it its that this them they those these i you me my mine we our us
	is are was were be been being do does did doing done to of in on at for
	and or but if then than so as by with from about into over under again
	what when where who whom whose why how which can could would should will
	shall may might must have has had here there now just only also very too
	one ones thing things say said says saying tell told talk talked about
	earlier before previously remember recall
);

# ---------------------------------------------------------------- primitives

sub _memory_now {
	my $now = eval { &subs::rightNow() };
	return (defined $now && $now =~ /^-?\d+(?:\.\d+)?$/) ? 0 + $now : int(time() * 1000);
}

sub _memory_int {
	my ($v) = @_;
	return 0 unless defined $v && $v =~ /^-?\d+(?:\.\d+)?$/;
	return int($v);
}

sub _memory_conf {
	my ($v) = @_;
	return 0.8 unless defined $v && $v =~ /^-?\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	return 0 if $n < 0;
	return 1 if $n > 1;
	return $n;
}

sub _memory_text {
	my ($v, $cap) = @_;
	return '' unless defined $v;
	my $s = "$v";
	$s =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s = substr($s, 0, $cap) if defined $cap && $cap > 0 && length($s) > $cap;
	return $s;
}

# The bounded plan a data turn ran. The turn ledger redacts every structured
# action argument, so the conversation memory is the only place a bare period
# follow-up ("just this week's") can recover the previous plan. Only the typed
# plan keys survive, only scalars and scalar lists, and the whole object is
# capped so it can never grow a prompt or a setting.
my $MEMORY_PLAN_CAP = 1800;
my $MEMORY_PLAN_KEEP = 4;

sub _memory_plan_value {
	my ($value) = @_;
	return undef if ref $value;
	return _memory_text($value, 200);
}

sub _memory_plan {
	my ($plan) = @_;
	return undef unless ref $plan eq 'HASH';
	my %out;
	for my $key (qw(table metric column limit)) {
		next unless exists $plan->{$key};
		my $text = _memory_plan_value($plan->{$key});
		$out{$key} = $text if defined $text && length $text;
	}
	if (ref $plan->{'filters'} eq 'ARRAY') {
		my @filters;
		for my $f (@{ $plan->{'filters'} }) {
			last if @filters >= 8;
			next unless ref $f eq 'HASH';
			my %filter;
			for my $key (qw(column op)) {
				my $text = _memory_plan_value($f->{$key});
				$filter{$key} = $text if defined $text && length $text;
			}
			my $value = $f->{'value'};
			if (ref $value eq 'ARRAY') {
				my @list;
				for my $item (@$value) {
					last if @list >= 20;
					my $text = _memory_plan_value($item);
					push @list, $text if defined $text && length $text;
				}
				$filter{'value'} = \@list if @list;
			}
			elsif (defined $value && !ref $value) {
				my $text = _memory_plan_value($value);
				$filter{'value'} = $text if defined $text && length $text;
			}
			push @filters, \%filter if %filter;
		}
		$out{'filters'} = \@filters if @filters;
	}
	if (ref $plan->{'range'} eq 'HASH') {
		my %range;
		for my $key (qw(column from to)) {
			next unless exists $plan->{'range'}{$key};
			my $text = _memory_plan_value($plan->{'range'}{$key});
			$range{$key} = $text if defined $text && length $text;
		}
		$out{'range'} = \%range if %range;
	}
	if (ref $plan->{'group'} eq 'ARRAY') {
		my @group;
		for my $item (@{ $plan->{'group'} }) {
			last if @group >= 4;
			my $text = _memory_plan_value($item);
			push @group, $text if defined $text && length $text;
		}
		$out{'group'} = \@group if @group;
	}
	if (ref $plan->{'order'} eq 'HASH') {
		my %order;
		for my $key (qw(column dir)) {
			next unless exists $plan->{'order'}{$key};
			my $text = _memory_plan_value($plan->{'order'}{$key});
			$order{$key} = $text if defined $text && length $text;
		}
		$out{'order'} = \%order if %order;
	}
	return undef unless length $out{'table'} // '';
	my $json = eval { encode_json \%out };
	return undef unless defined $json && length $json && length($json) <= $MEMORY_PLAN_CAP;
	return \%out;
}

sub _memory_subject_valid {
	my ($h) = @_;
	return 0 unless ref $h eq 'HASH';
	my $id = defined $h->{'id'} ? "$h->{'id'}" : '';
	my $label = defined $h->{'label'} ? "$h->{'label'}" : '';
	return (length($id) || length($label)) ? 1 : 0;
}

sub _memory_subject {
	my ($h) = @_;
	my $kind = _memory_text($h->{'kind'}, 40) || 'topic';
	my $id = _memory_text($h->{'id'}, 255);
	my $label = _memory_text($h->{'label'}, 160);
	$label = $id if !length $label && length $id;
	my $s = {
		kind => $kind,
		id => $id,
		label => $label,
		app => _memory_text($h->{'app'}, 120),
		topic => _memory_text($h->{'topic'}, 160),
		turn => _memory_int($h->{'turn'}),
		seen => _memory_int($h->{'seen'}),
		confidence => _memory_conf($h->{'confidence'}),
	};
	if (ref $h->{'last_action'} eq 'HASH' && %{ $h->{'last_action'} }) {
		my $la = $h->{'last_action'};
		my %last;
		$last{'do'} = _memory_text($la->{'do'}, 80) if length($la->{'do'} // '');
		$last{'action'} = _memory_text($la->{'action'}, 60) if length($la->{'action'} // '');
		$last{'app'} = _memory_text($la->{'app'}, 120) if length($la->{'app'} // '');
		$last{'uuid'} = _memory_text($la->{'uuid'}, 255) if length($la->{'uuid'} // '');
		$last{'outcome'} = _memory_text($la->{'outcome'}, 25) if length($la->{'outcome'} // '');
		$last{'ok'} = ($la->{'ok'} ? 1 : 0) if exists $la->{'ok'};
		$s->{'last_action'} = \%last if keys %last;
	}
	# The durable switch marker: a transient `_switch` cannot survive storage,
	# so the focus itself remembers the turn it replaced an earlier subject and
	# what that subject was called.
	if (defined $h->{'switch_turn'} && $h->{'switch_turn'} =~ /^-?\d+$/) {
		$s->{'switch_turn'} = _memory_int($h->{'switch_turn'});
	}
	$s->{'prev_label'} = _memory_text($h->{'prev_label'}, 160)
		if length($h->{'prev_label'} // '');
	return $s;
}

sub _memory_subject_key {
	my ($h) = @_;
	return '' unless ref $h eq 'HASH';
	my $kind = lc(_memory_text($h->{'kind'}, 40) || 'topic');
	my $id = lc(_memory_text($h->{'id'}, 255));
	$id = lc(_memory_text($h->{'label'}, 160)) unless length $id;
	return $kind . '|' . $id;
}

sub _memory_words {
	my ($text) = @_;
	my $flat = lc(defined $text ? "$text" : '');
	$flat =~ s/[\x{2018}\x{2019}]s\b//g;
	$flat =~ s/[^\p{L}\p{N}'\s]+/ /g;
	my (@w, %seen);
	foreach my $w (split /\s+/, $flat) {
		$w =~ s/^'+|'+$//g;
		next if length($w) < 2;
		next if $MEMORY_STOP{$w};
		next if $seen{$w}++;
		push @w, $w;
		last if @w >= 16;
	}
	return @w;
}

sub _memory_count_word {
	my ($hay, $needle) = @_;
	return 0 unless defined $hay && defined $needle && length $needle;
	my $n = () = lc($hay) =~ /\b\Q$needle\E\b/g;
	return $n;
}

# A subject the newest line names outright: a quoted phrase, a known app name
# (case-insensitive), or a capitalised proper-noun run. A passing mention
# ("I was watching Voyager and need money") is not the subject of the line, so a
# candidate is accepted only in a subject position: the line start, right after
# a control verb, or after a determiner/preposition. This keeps an object or a
# subordinate-clause mention out of the focus, while a named subject still beats
# a stale window app.
my %MEMORY_NAME_SKIP = map { $_ => 1 } qw(
	open play show tell give make add set start stop pause resume close go find
	put take turn bring run check look search please
);
my %MEMORY_CONTROL_VERB = map { $_ => 1 } qw(
	open use switch go play pause stop show start
);
my %MEMORY_DETERMINER = map { $_ => 1 } qw(
	the a an this that these those my your our its their
);
my %MEMORY_PREPOSITION = map { $_ => 1 } qw(
	in on about for with to at from of
);
my $MEMORY_SHORT_LINE = 6;

# A mention is in a subject position when the word before it is absent (the
# line start), a control verb, or a determiner/preposition.
my $_memory_subject_position = sub {
	my ($raw, $offset) = @_;
	my $prefix = substr($raw, 0, $offset);
	$prefix =~ s/[\s,;:.!?]+$//;
	return 1 unless length $prefix;
	my @w = split /\s+/, lc $prefix;
	my $last = $w[-1] // '';
	$last =~ s/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$//g;
	return 0 unless length $last;
	return 1 if $MEMORY_CONTROL_VERB{$last};
	return 1 if $MEMORY_DETERMINER{$last};
	return 1 if $MEMORY_PREPOSITION{$last};
	return 0;
};

# A subordinator in the clause before the mention marks a passing mention. A
# short line whose one named subject is the app still lets that subject win.
my $_memory_subordinate = sub {
	my ($raw, $offset) = @_;
	my $prefix = substr($raw, 0, $offset);
	my @clause = split /[,;:]/, $prefix;
	my $near = $clause[-1] // '';
	return $near =~ /\b(?:while|when|because|but)\b|\band\s+then\b/ ? 1 : 0;
};

my $_memory_named_subject = sub {
	my ($text, $app_names) = @_;
	return undef unless defined $text && length $text;
	my $raw = _memory_text($text, 400);
	return undef unless length $raw;
	my $words = scalar(grep { length } split /\s+/, $raw);
	my @cand;
	# A quoted phrase is a candidate, but it still needs a subject position.
	if ($raw =~ /[\x{201c}\x{201d}"']([^\x{201c}\x{201d}"']{2,80})[\x{201c}\x{201d}"']/) {
		my $q = _memory_text($1, 80);
		push @cand, { kind => 'entity', id => $q, label => $q, offset => $-[0], order => 0 }
			if length $q;
	}
	my @names;
	if (ref $app_names eq 'ARRAY') { @names = @$app_names; }
	elsif (ref $app_names eq 'HASH') { @names = keys %$app_names; }
	if (@names) {
		foreach my $name (sort { length($b) <=> length($a) }
			grep { defined $_ && !ref $_ && length $_ } @names) {
			my $n = lc $name;
			next unless length $n;
			my $quoted = quotemeta($n);
			next unless $raw =~ /(?<![\p{L}\p{N}])${quoted}(?![\p{L}\p{N}])/i;
			push @cand, { kind => 'app', id => $name, label => $name, app => $name,
				offset => $-[0], order => 1 };
		}
	}
	# A capitalised proper-noun run, the way the recall extractor reads one.
	my (@run, $run_at);
	while ($raw =~ /(\S+)/g) {
		my $t = $1;
		my $at = $-[1];
		my $clean = $t;
		$clean =~ s/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$//g;
		next unless length $clean;
		(my $lc = lc $clean) =~ s/[\x{2018}\x{2019}']s\b//g;
		if ($clean =~ /^\p{Upper}/ && !$MEMORY_STOP{$lc} && !$MEMORY_NAME_SKIP{$lc}) {
			$run_at = $at unless defined $run_at;
			push @run, $clean;
		}
		elsif (@run) {
			last;
		}
	}
	if (@run) {
		my $e = _memory_text(join(' ', @run), 80);
		push @cand, { kind => 'entity', id => $e, label => $e, offset => $run_at, order => 2 }
			if length $e;
	}
	my %label = map { lc($_->{'label'} // $_->{'id'} // '') => 1 } @cand;
	my $distinct = scalar keys %label;
	foreach my $c (sort { $a->{'order'} <=> $b->{'order'} || $a->{'offset'} <=> $b->{'offset'} } @cand) {
		next unless $_memory_subject_position->($raw, $c->{'offset'});
		next if $_memory_subordinate->($raw, $c->{'offset'})
			&& !($words <= $MEMORY_SHORT_LINE && $distinct == 1);
		delete @{$c}{qw(offset order)};
		return $c;
	}
	return undef;
};

sub _memory_ago {
	my ($ms, $now) = @_;
	$ms = _memory_int($ms);
	$now = _memory_int($now) || _memory_now();
	return '' unless $ms > 0;
	my $d = $now - $ms;
	return 'just now' if $d < 60_000;
	my $m = int($d / 60_000);
	return $m . ($m == 1 ? ' minute ago' : ' minutes ago') if $m < 60;
	my $h = int($m / 60);
	return $h . ($h == 1 ? ' hour ago' : ' hours ago') if $h < 24;
	my $days = int($h / 24);
	return $days . ($days == 1 ? ' day ago' : ' days ago');
}

# ---------------------------------------------------------------- the shape

sub memory_new {
	my ($kind, $conversation, $now) = @_;
	$kind = (defined $kind && length $kind) ? _memory_text($kind, 20) : 'guide';
	$conversation = defined $conversation ? _memory_text($conversation, 255) : '';
	$now = _memory_int($now) || _memory_now();
	return {
		kind => $kind,
		conversation => $conversation,
		updated => $now,
		focus => undef,
		referents => [],
		segments => [],
		summary => '',
		recent => [],
		pending_choice => undef,
		data_plans => [],
		archive => {
			first_turn => undef,
			last_turn => 0,
			last_uuid => '',
			last_timestamp => 0,
			source => $kind eq 'pen' ? 'mailbox' : 'guide_turn',
		},
	};
}

# Fill in every field the rest of the module and the prompt assume, cap the
# lists, and clone what it keeps. A string is decoded first, so a caller may
# hand back a stored JSON value unchanged.
sub memory_normalize {
	my ($memory) = @_;
	if (!ref $memory && defined $memory && length $memory) {
		$memory = eval { decode_json $memory };
	}
	$memory = {} unless ref $memory eq 'HASH';
	my $kind = _memory_text($memory->{'kind'}, 20) || 'guide';
	my $out = {
		kind => $kind,
		conversation => defined $memory->{'conversation'} ? _memory_text($memory->{'conversation'}, 255) : '',
		updated => _memory_int($memory->{'updated'}),
		focus => undef,
		referents => [],
		segments => [],
		summary => _memory_text($memory->{'summary'}, $SUMMARY_CAP),
		recent => [],
		data_plans => [],
		archive => {
			first_turn => undef,
			last_turn => 0,
			last_uuid => '',
			last_timestamp => 0,
			source => $kind eq 'pen' ? 'mailbox' : 'guide_turn',
		},
	};
	if (ref $memory->{'focus'} eq 'HASH' && _memory_subject_valid($memory->{'focus'})) {
		$out->{'focus'} = _memory_subject($memory->{'focus'});
	}
	my %seen;
	foreach my $r (@{ ref $memory->{'referents'} eq 'ARRAY' ? $memory->{'referents'} : [] }) {
		next unless ref $r eq 'HASH' && _memory_subject_valid($r);
		my $s = _memory_subject($r);
		my $key = _memory_subject_key($s);
		next if $seen{$key}++;
		push @{ $out->{'referents'} }, $s;
		last if @{ $out->{'referents'} } >= $REFERENT_CAP;
	}
	foreach my $seg (@{ ref $memory->{'segments'} eq 'ARRAY' ? $memory->{'segments'} : [] }) {
		next unless ref $seg eq 'HASH';
		my $n = {
			id => _memory_text($seg->{'id'}, 20),
			start_turn => _memory_int($seg->{'start_turn'}),
			end_turn => _memory_int($seg->{'end_turn'}),
			subject => _memory_text($seg->{'subject'}, 120),
			key => _memory_text($seg->{'key'}, 160),
			summary => _memory_text($seg->{'summary'}, 400),
			entities => [],
			lines => [],
			last => _memory_int($seg->{'last'}),
			closed => $seg->{'closed'} ? 1 : 0,
		};
		foreach my $e (@{ ref $seg->{'entities'} eq 'ARRAY' ? $seg->{'entities'} : [] }) {
			my $t = _memory_text($e, 60);
			next unless length $t;
			next if grep { $_ eq $t } @{ $n->{'entities'} };
			push @{ $n->{'entities'} }, $t;
			last if @{ $n->{'entities'} } >= 8;
		}
		foreach my $l (@{ ref $seg->{'lines'} eq 'ARRAY' ? $seg->{'lines'} : [] }) {
			my $t = _memory_text($l, 200);
			next unless length $t;
			push @{ $n->{'lines'} }, $t;
			last if @{ $n->{'lines'} } >= 8;
		}
		push @{ $out->{'segments'} }, $n;
	}
	if (@{ $out->{'segments'} } > $SEGMENT_CAP) {
		splice @{ $out->{'segments'} }, 0, @{ $out->{'segments'} } - $SEGMENT_CAP;
	}
	foreach my $r (@{ ref $memory->{'recent'} eq 'ARRAY' ? $memory->{'recent'} : [] }) {
		my $t = _memory_text($r, 240);
		push @{ $out->{'recent'} }, $t if length $t;
	}
	splice @{ $out->{'recent'} }, 0, @{ $out->{'recent'} } - $RECENT_CAP if @{ $out->{'recent'} } > $RECENT_CAP;
	if (ref $memory->{'archive'} eq 'HASH') {
		my $a = $memory->{'archive'};
		$out->{'archive'}{'first_turn'} = _memory_int($a->{'first_turn'}) if defined $a->{'first_turn'};
		$out->{'archive'}{'last_turn'} = _memory_int($a->{'last_turn'});
		$out->{'archive'}{'last_uuid'} = _memory_text($a->{'last_uuid'}, 255);
		$out->{'archive'}{'last_timestamp'} = _memory_int($a->{'last_timestamp'});
		if (defined $a->{'source'} && length $a->{'source'}) {
			$out->{'archive'}{'source'} = _memory_text($a->{'source'}, 40);
		}
	}
	# The shortlist the previous turn asked about. Additive and optional: the
	# Guide writes it, Pen never does. A shortlist with no usable option is not
	# a choice, so the whole field is dropped rather than stored empty.
	if (ref $memory->{'pending_choice'} eq 'HASH') {
		my $pc = $memory->{'pending_choice'};
		my @cands;
		foreach my $c (@{ ref $pc->{'candidates'} eq 'ARRAY' ? $pc->{'candidates'} : [] }) {
			next unless ref $c eq 'HASH';
			my $n = {
				kind => _memory_text($c->{'kind'}, 40),
				app => _memory_text($c->{'app'}, 120),
				uuid => _memory_text($c->{'uuid'}, 255),
				name => _memory_text($c->{'name'}, 160),
				construct => _memory_text($c->{'construct'}, 60),
				label => _memory_text($c->{'label'}, 220),
				score => _memory_int($c->{'score'}),
			};
			next unless length($n->{'app'}) || length($n->{'name'})
				|| length($n->{'label'}) || length($n->{'uuid'});
			push @cands, $n;
			last if @cands >= 4;
		}
		if (@cands) {
			my $action = {};
			if (ref $pc->{'action'} eq 'HASH') {
				my $k = 0;
				foreach my $key (sort keys %{ $pc->{'action'} }) {
					my $v = $pc->{'action'}{$key};
					next unless defined $v && !ref $v;
					last if $k >= 12;
					my $name = _memory_text($key, 40);
					next unless length $name;
					my $text = _memory_text($v, 200);
					next unless length $text;
					$action->{$name} = $text;
					$k++;
				}
			}
			$out->{'pending_choice'} = {
				question => _memory_text($pc->{'question'}, 400),
				action => $action,
				candidates => \@cands,
				single => $pc->{'single'} ? 1 : 0,
				asked_at => _memory_int($pc->{'asked_at'}),
				turn_uuid => _memory_text($pc->{'turn_uuid'}, 255),
			};
		}
	}
	# The Health parser's one short follow-up, waiting for the words that answer
	# it. Additive and optional like a pending choice: the description that
	# raised the question, the question, and the turn that asked it.
	if (ref $memory->{'pending_feel'} eq 'HASH') {
		my $pf = $memory->{'pending_feel'};
		my $context = _memory_text($pf->{'context'}, 500);
		my $ask = _memory_text($pf->{'ask'}, 160);
		if (length $context && length $ask) {
			my %pending = (
				context => $context,
				ask => $ask,
				asked_at => _memory_int($pf->{'asked_at'}),
				conversation => _memory_text($pf->{'conversation'}, 120),
				turn_uuid => _memory_text($pf->{'turn_uuid'}, 255),
			);
			# A spoken feeling held for a yes keeps the parsed fields and the
			# clip's prosody beside the question, so the confirming turn writes
			# the same row without re-parsing.
			if ($pf->{'confirm'}) {
				$pending{'confirm'} = 1;
				my @feelings;
				foreach my $f ( @{ ref $pf->{'feelings'} eq 'ARRAY' ? $pf->{'feelings'} : [] } ) {
					next unless ref $f eq 'HASH';
					my %one;
					foreach my $key (qw(feeling subtype state kind zone symptom custom part surface extent quote
						pattern onset trend evidence certainty care treatment treatment_response
						severity_word zone_raw onset_text duration_text)) {
						$one{$key} = _memory_text($f->{$key}, 80)
							if defined $f->{$key} && !ref $f->{$key} && length "$f->{$key}";
					}
					foreach my $key (qw(intensity polarity started_at duration_ms)) {
						$one{$key} = _memory_int($f->{$key})
							if defined $f->{$key} && !ref $f->{$key} && "$f->{$key}" =~ /^\d+$/;
					}
					next unless length($one{'feeling'} // '');
					push @feelings, \%one;
					last if @feelings >= 4;
				}
				$pending{'feelings'} = \@feelings if @feelings;
				if (ref $pf->{'prosody'} eq 'HASH') {
					my %pros;
					foreach my $key (qw(rms peak zcr seconds format pitch_hz speaking_rate voiced)) {
						next unless defined $pf->{'prosody'}{$key} && !ref $pf->{'prosody'}{$key};
						$pros{$key} = 0 + $pf->{'prosody'}{$key}
							if "$pf->{'prosody'}{$key}" =~ /^-?\d+(?:\.\d+)?$/;
					}
					$pending{'prosody'} = \%pros if %pros;
				}
				my $source = _memory_text($pf->{'prosody_source'}, 20);
				$pending{'prosody_source'} = $source if length $source;
			}
			$out->{'pending_feel'} = \%pending;
		}
	}
	$out->{'_switch'} = $memory->{'_switch'} ? 1 : 0 if exists $memory->{'_switch'};
	$out->{'_switch_prev'} = _memory_text($memory->{'_switch_prev'}, 120) if exists $memory->{'_switch_prev'};
	# The bounded plans of the newest data turns, oldest first. Each carries the
	# turn before it, so only an adjacent data turn may be refined.
	foreach my $entry (@{ ref $memory->{'data_plans'} eq 'ARRAY' ? $memory->{'data_plans'} : [] }) {
		next unless ref $entry eq 'HASH';
		my $plan = _memory_plan($entry->{'plan'});
		next unless $plan;
		my $turn = {
			uuid => _memory_text($entry->{'uuid'}, 255),
			after => _memory_text($entry->{'after'}, 255),
			plan => $plan,
		};
		$turn->{'ok'} = $entry->{'ok'} ? 1 : 0 if exists $entry->{'ok'};
		$turn->{'outcome'} = _memory_text($entry->{'outcome'}, 25)
			if length($entry->{'outcome'} // '');
		push @{ $out->{'data_plans'} }, $turn;
	}
	splice @{ $out->{'data_plans'} }, 0, @{ $out->{'data_plans'} } - $MEMORY_PLAN_KEEP
		if @{ $out->{'data_plans'} } > $MEMORY_PLAN_KEEP;
	return $out;
}

# The form that is safe to store: normalized, without the per-turn transient
# flags. Adapters call this before encoding a setting.
sub memory_storage_form {
	my ($memory) = @_;
	my $m = memory_normalize($memory);
	delete @{$m}{qw(_switch _switch_prev)};
	return $m;
}

sub memory_referents {
	my ($memory) = @_;
	my $m = memory_normalize($memory);
	return $m->{'referents'};
}

# ---------------------------------------------------------------- focus and switches

sub memory_focus_update {
	my ($memory, $turn) = @_;
	$memory = memory_normalize($memory);
	$turn = {} unless ref $turn eq 'HASH';
	my $ts = _memory_int($turn->{'timestamp'}) || _memory_now();
	my $n = _memory_int($turn->{'turn'}) || (($memory->{'archive'}{'last_turn'} || 0) + 1);
	$n = 1 if $n < 1;
	$memory->{'updated'} = $ts;
	# The turn before this one, read before the archive moves on. A data plan
	# remembers it so a follow-up can prove the two turns are adjacent.
	my $previous_turn = _memory_text($memory->{'archive'}{'last_uuid'}, 255);

	my %last;
	my $verb = $turn->{'action'} // '';
	my $args = ref $turn->{'action_args'} eq 'HASH' ? $turn->{'action_args'} : {};
	my $do = $turn->{'do'} // $args->{'do'};
	# The resolved action app beats a stale window: a turn scoped to Music that
	# reads "check my balance" runs a money action, and money is the subject.
	my $action_app = (defined $turn->{'action_app'} && length $turn->{'action_app'})
		? $turn->{'action_app'}
		: (defined $args->{'app'} && !ref $args->{'app'} && length $args->{'app'} ? $args->{'app'} : '');
	$last{'do'} = _memory_text($do, 80) if defined $do && length $do;
	$last{'action'} = _memory_text($verb, 60) if length $verb;
	$last{'ok'} = ($turn->{'action_ok'} ? 1 : 0) if defined $turn->{'action_ok'};
	$last{'uuid'} = _memory_text($turn->{'action_result_uuid'}, 255)
		if defined $turn->{'action_result_uuid'} && length $turn->{'action_result_uuid'};
	$last{'outcome'} = _memory_text($turn->{'action_outcome'}, 25)
		if defined $turn->{'action_outcome'} && length $turn->{'action_outcome'};
	$last{'app'} = _memory_text($action_app, 120) if length $action_app;

	my %cand;
	if (ref $turn->{'entity'} eq 'HASH') {
		%cand = %{ $turn->{'entity'} };
	}
	elsif (ref $turn->{'result_entity'} eq 'HASH') {
		# The action made (or read) a specific thing; that object, not its app,
		# is what the next "it" means.
		%cand = %{ $turn->{'result_entity'} };
	}
	elsif (length $action_app) {
		$cand{'kind'} = 'app'; $cand{'id'} = $action_app;
		$cand{'label'} = $action_app; $cand{'app'} = $action_app;
	}
	elsif (defined $turn->{'action_result_uuid'} && length $turn->{'action_result_uuid'}
		&& defined $turn->{'result_label'} && length $turn->{'result_label'}) {
		$cand{'kind'} = $turn->{'result_kind'} || 'entity';
		$cand{'id'} = $turn->{'action_result_uuid'};
		$cand{'label'} = $turn->{'result_label'};
		$cand{'app'} = $action_app if length $action_app;
	}
	elsif (my $named = $_memory_named_subject->($turn->{'question'}, $turn->{'app_names'})) {
		# No resolved action named a subject; the newest line did, in a subject
		# position. That beats a stale window app below.
		%cand = %$named;
	}
	elsif (defined $turn->{'app'} && length $turn->{'app'}) {
		$cand{'kind'} = 'app'; $cand{'id'} = $turn->{'app'};
		$cand{'label'} = $turn->{'label'} || $turn->{'app'}; $cand{'app'} = $turn->{'app'};
	}
	elsif (defined $turn->{'window_app'} && length $turn->{'window_app'}) {
		$cand{'kind'} = 'app'; $cand{'id'} = $turn->{'window_app'};
		$cand{'label'} = $turn->{'window_app'}; $cand{'app'} = $turn->{'window_app'};
	}
	elsif (defined $turn->{'topic'} && length $turn->{'topic'}) {
		$cand{'kind'} = 'topic'; $cand{'id'} = $turn->{'topic'}; $cand{'label'} = $turn->{'topic'};
	}

	my $question = _memory_text($turn->{'question'}, 240);
	my @recent = @{ $memory->{'recent'} || [] };
	if (length $question && (!@recent || $recent[-1] ne $question)) {
		push @recent, $question;
		splice @recent, 0, @recent - $RECENT_CAP if @recent > $RECENT_CAP;
	}
	$memory->{'recent'} = \@recent;

	my $key = _memory_subject_key(\%cand);
	if (length $key) {
		$cand{'label'} = $cand{'label'} || $cand{'id'} || $cand{'kind'};
		$cand{'turn'} = $n;
		$cand{'seen'} = $ts;
		$cand{'confidence'} = 0.8;
		$cand{'topic'} = $turn->{'topic'}
			if defined $turn->{'topic'} && length $turn->{'topic'} && !length($cand{'topic'} // '');
		my $app_fill = $action_app || $turn->{'app'} || $turn->{'window_app'};
		$cand{'app'} = $app_fill if !length($cand{'app'} // '') && defined $app_fill && length $app_fill;
		my $same = $memory->{'focus'} && _memory_subject_key($memory->{'focus'}) eq $key;
		if ($same) {
			my $prev = $memory->{'focus'};
			$cand{'confidence'} = _memory_conf((($prev->{'confidence'} // 0.6) + 0.05));
			$cand{'last_action'} = \%last if keys %last;
			my %merged = %$prev;
			delete @merged{qw(switch_turn prev_label)};
			$memory->{'focus'} = { %merged, %cand };
			$memory->{'_switch'} = 0;
		}
		else {
			my $old = $memory->{'focus'};
			if ($old && _memory_subject_valid($old)) {
				my %ref = %$old;
				delete $ref{'last_action'};
				my $rk = _memory_subject_key(\%ref);
				my @refs = grep { _memory_subject_key($_) ne $rk } @{ $memory->{'referents'} };
				unshift @refs, { %ref, turn => ($old->{'turn'} || 0) };
				splice @refs, $REFERENT_CAP if @refs > $REFERENT_CAP;
				$memory->{'referents'} = \@refs;
				$memory->{'_switch'} = 1;
				$memory->{'_switch_prev'} = $old->{'label'} || $old->{'id'} || '';
				# Persist the switch too, because the transient flags above are
				# dropped by memory_storage_form before the next prompt reads it.
				$cand{'switch_turn'} = $n;
				$cand{'prev_label'} = _memory_text($old->{'label'} || $old->{'id'}, 160)
					if length($old->{'label'} || $old->{'id'} || '');
			}
			else {
				$memory->{'_switch'} = 0;
			}
			$cand{'last_action'} = \%last if keys %last;
			$memory->{'focus'} = { %cand };
		}
		_memory_segment_touch($memory, $n, $ts, $key, $cand{'label'}, $question || _memory_text($turn->{'answer'}, 200));
	}
	else {
		$memory->{'_switch'} = 0 unless exists $memory->{'_switch'};
		if ($memory->{'focus'} && keys %last) {
			$memory->{'focus'}{'last_action'} = \%last;
			$memory->{'focus'}{'confidence'} = _memory_conf((($memory->{'focus'}{'confidence'} // 0.8) - 0.05));
		}
	}

	my $a = $memory->{'archive'};
	$a->{'first_turn'} = $n if !defined $a->{'first_turn'} || $n < $a->{'first_turn'};
	$a->{'last_turn'} = $n if $n > ($a->{'last_turn'} || 0);
	$a->{'last_uuid'} = _memory_text($turn->{'uuid'}, 255)
		if defined $turn->{'uuid'} && length $turn->{'uuid'};
	$a->{'last_timestamp'} = $ts if $ts > ($a->{'last_timestamp'} || 0);

	# A data turn's plan, bounded, so a bare period follow-up can refine it. The
	# ledger redacts structured action args, so this is the only copy. The entry
	# remembers the turn before it (`after`), so a follow-up only ever reuses an
	# adjacent data plan - a period answer after a say/ask turn stays a new plan.
	if ($verb eq 'data' && ref $turn->{'action_args'} eq 'HASH') {
		my $plan = _memory_plan($turn->{'action_args'});
		if ($plan) {
			my $uuid = _memory_text($turn->{'uuid'}, 255);
			my @kept = grep {
				ref $_ eq 'HASH'
					&& (!length($uuid) || ($_->{'uuid'} // '') ne $uuid)
			} @{ ref $memory->{'data_plans'} eq 'ARRAY' ? $memory->{'data_plans'} : [] };
			push @kept, {
				uuid => $uuid,
				after => $previous_turn,
				plan => $plan,
			};
			splice @kept, 0, @kept - $MEMORY_PLAN_KEEP if @kept > $MEMORY_PLAN_KEEP;
			$memory->{'data_plans'} = \@kept;
		}
	}
	return $memory;
}

sub _memory_segment_touch {
	my ($memory, $n, $ts, $key, $label, $line) = @_;
	my $segs = ref $memory->{'segments'} eq 'ARRAY' ? $memory->{'segments'} : [];
	my $last = @$segs ? $segs->[-1] : undef;
	if ($last && !$last->{'closed'} && ($last->{'key'} // '') eq $key) {
		$last->{'end_turn'} = $n if $n > ($last->{'end_turn'} || 0);
		$last->{'last'} = $ts;
		$last->{'subject'} = $label if length $label && !length($last->{'subject'} // '');
		if (length $line) {
			my $t = _memory_text($line, 200);
			push @{ $last->{'lines'} }, $t if length $t && (!@{ $last->{'lines'} } || $last->{'lines'}[-1] ne $t);
			splice @{ $last->{'lines'} }, 0, @{ $last->{'lines'} } - 8 if @{ $last->{'lines'} } > 8;
		}
		push @{ $last->{'entities'} }, $label
			if length $label && !grep { $_ eq $label } @{ $last->{'entities'} };
	}
	else {
		if ($last) {
			$last->{'closed'} = 1;
			$last->{'summary'} = memory_segment_summary($last) if !length($last->{'summary'} // '');
		}
		push @$segs, {
			id => 's' . (scalar(@$segs) + 1),
			start_turn => $n,
			end_turn => $n,
			subject => $label,
			key => $key,
			summary => '',
			entities => (length $label ? [ $label ] : []),
			lines => (length $line ? [ _memory_text($line, 200) ] : []),
			last => $ts,
			closed => 0,
		};
		if (@$segs > $SEGMENT_CAP) {
			my @drop = splice @$segs, 0, @$segs - $SEGMENT_CAP;
			foreach my $d (@drop) {
				my $s = _memory_text($d->{'subject'}, 120);
				next unless length $s;
				$memory->{'summary'} = length($memory->{'summary'} // '')
					? ($memory->{'summary'} . ', then ' . $s) : $s;
			}
			$memory->{'summary'} = substr($memory->{'summary'}, -$SUMMARY_CAP)
				if length($memory->{'summary'} // '') > $SUMMARY_CAP;
		}
	}
	$memory->{'segments'} = $segs;
}

sub memory_segment_summary {
	my ($segment) = @_;
	return '' unless ref $segment eq 'HASH';
	my $s = _memory_text($segment->{'summary'}, 400);
	return $s if length $s;
	my @lines = grep { length } map { _memory_text($_, 200) }
		@{ ref $segment->{'lines'} eq 'ARRAY' ? $segment->{'lines'} : [] };
	my $subject = _memory_text($segment->{'subject'}, 120);
	my @pick;
	push @pick, $lines[0] if @lines;
	push @pick, $lines[-1] if @lines > 1 && $lines[-1] ne $lines[0];
	my $text = $subject;
	$text .= ': ' . join(' ... ', @pick) if @pick;
	return _memory_text($text, 400);
}

# The rolling one-liner. `stored` prefers what a caller wrote, which the prompt
# does; otherwise the current segments are the summary and the stored text is
# the older part that already rolled off the segment list.
sub memory_summary_text {
	my ($memory, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $stored = _memory_text($memory->{'summary'}, $SUMMARY_CAP);
	return $stored if $opts->{'stored'} && length $stored;
	my @sub = map { _memory_text($_->{'subject'}, 120) }
		grep { ref $_ eq 'HASH' } @{ ref $memory->{'segments'} eq 'ARRAY' ? $memory->{'segments'} : [] };
	@sub = grep { length } @sub;
	@sub = @sub[-4 .. -1] if @sub > 4;
	my @all = grep { length } ($stored, @sub);
	return join(', then ', @all);
}

sub memory_focus_fresh {
	my ($memory, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $f = ref $memory eq 'HASH' ? $memory->{'focus'} : undef;
	return 0 unless ref $f eq 'HASH' && _memory_subject_valid($f);
	my $now = _memory_int($opts->{'now'}) || _memory_now();
	my $current = _memory_int($opts->{'current_turn'});
	$current = (($memory->{'archive'}{'last_turn'} || 0) + 1) if !$current;
	my $age = $current - _memory_int($f->{'turn'});
	$age = 0 if $age < 0;
	my $max_turns = _memory_int($opts->{'max_turns'}) || $FOCUS_MAX_TURNS;
	my $max_ms = _memory_int($opts->{'max_ms'}) || $FOCUS_MAX_MS;
	return 0 if $age > $max_turns;
	return 0 if _memory_int($f->{'seen'}) > 0 && ($now - _memory_int($f->{'seen'})) > $max_ms;
	return 0 if _memory_conf($f->{'confidence'}) < $FOCUS_MIN_CONFIDENCE;
	return 1;
}

sub memory_switch_detected {
	my ($memory, $text, $opts) = @_;
	$memory = memory_normalize($memory);
	$opts = {} unless ref $opts eq 'HASH';
	my $f = $memory->{'focus'};
	return 0 unless $f && _memory_subject_valid($f);
	my $flat = lc(defined $text ? "$text" : '');
	return 0 unless length $flat;
	my $focus_label = lc($f->{'label'} // $f->{'id'} // '');
	my $focus_hit = length($focus_label) && index($flat, $focus_label) >= 0;
	# A named referent other than the focus wins, even when the focus is fresh.
	foreach my $r (@{ $memory->{'referents'} || [] }) {
		next unless ref $r eq 'HASH';
		my $l = lc($r->{'label'} // $r->{'id'} // '');
		next unless length $l;
		next if $l eq $focus_label;
		return 1 if index($flat, $l) >= 0;
	}
	my @words = _memory_words($text);
	my $pronoun = $flat =~ /\b(?:it|that|this|them|they|those|the\s+one)\b/ ? 1 : 0;
	# An ellipsis stays with the focus unless it names another subject.
	return 0 if $pronoun && !$focus_hit;
	return 0 unless @words >= 2;
	my $recent = lc(join ' ', @{ $memory->{'recent'} || [] });
	my $overlap = 0;
	foreach my $w (@words) {
		if ($focus_hit || index($recent, $w) >= 0) { $overlap = 1; last; }
	}
	return 1 unless $overlap;
	return 1 if !memory_focus_fresh($memory, $opts);
	return 0;
}

# ---------------------------------------------------------------- windows

# A list of chat messages or of turn rows, reduced to the last $k exchanges.
# A message exchange starts at a USER line; a turn row is one exchange.
sub memory_window {
	my ($items, $k) = @_;
	$k = _memory_int($k) || 10;
	$k = 1 if $k < 1;
	return [] unless ref $items eq 'ARRAY' && @$items;
	my $rows = 0;
	foreach my $it (@$items) {
		next unless ref $it eq 'HASH';
		if (exists $it->{'question'} || exists $it->{'action'} || exists $it->{'conversation'}) { $rows = 1; last; }
	}
	if ($rows) {
		my @rows = grep { ref $_ eq 'HASH' } @$items;
		return [] unless @rows;
		my $start = @rows > $k ? @rows - $k : 0;
		return [ @rows[$start .. $#rows] ];
	}
	my (@groups, $current);
	foreach my $m (@$items) {
		next unless ref $m eq 'HASH';
		my $role = $m->{'role'} || 'user';
		if ($role eq 'user') {
			push @groups, $current if $current && @$current;
			$current = [ $m ];
		}
		else {
			$current ||= [];
			push @$current, $m;
		}
	}
	push @groups, $current if $current && @$current;
	return [] unless @groups;
	my $start = @groups > $k ? @groups - $k : 0;
	my @out;
	push @out, @{ $groups[$_] } for $start .. $#groups;
	return \@out;
}

# ---------------------------------------------------------------- recall

# The calendar period a line names, in period_bounds' vocabulary, or '' when it
# names none. The more specific phrase is read first ("last week" before a bare
# "week"), and the match is case-insensitive.
sub memory_recall_period {
	my ($text) = @_;
	my $low = lc(defined $text ? "$text" : '');
	return '' unless length $low;
	return 'the other day' if $low =~ /\bthe\s+other\s+day\b/;
	return 'last week' if $low =~ /\blast\s+week\b/;
	return 'this week' if $low =~ /\bthis\s+week\b/;
	return 'last month' if $low =~ /\blast\s+month\b/;
	return 'this month' if $low =~ /\bthis\s+month\b/;
	return 'last year' if $low =~ /\blast\s+year\b/;
	return 'this year' if $low =~ /\bthis\s+year\b/;
	return 'yesterday' if $low =~ /\byesterday\b/;
	return 'today' if $low =~ /\btoday\b/;
	return '';
}

sub memory_recall_query {
	my ($text) = @_;
	my $raw = defined $text ? "$text" : '';
	my $flat = lc($raw);
	my @terms = _memory_words($raw);
	my $explicit = ($flat =~ /\b(?:earlier|previously|the\s+other\s+day|remember|we\s+(?:talked|spoke)\s+about|i\s+(?:said|mentioned|asked)|what\s+did\s+i\s+say|that\s+thing|the\s+one\s+where|the\s+one\s+from|the\s+thing\s+from|the\s+one\s+about|the\s+one\s+i\s+(?:said|mentioned|asked))\b/
		|| $flat =~ /\bbefore\s+(?:that|this|then|now)\b/) ? 1 : 0;
	my (@entities, @run, %seen);
	my $scan = $raw;
	$scan =~ s/[.!?;:\n]+/ /g;
	foreach my $t (split /\s+/, $scan) {
		$t =~ s/^[^\p{L}\p{N}]+|[^\p{L}\p{N}]+$//g;
		next unless length $t;
		if ($t =~ /^\p{Upper}/ && !$MEMORY_STOP{lc $t}) {
			push @run, $t;
		}
		elsif (@run) {
			my $e = join ' ', @run;
			push @entities, $e unless $seen{lc $e}++;
			@run = ();
		}
	}
	if (@run) {
		my $e = join ' ', @run;
		push @entities, $e unless $seen{lc $e}++;
	}
	@entities = grep { !$MEMORY_STOP{lc $_} } @entities;
	splice @entities, 8 if @entities > 8;
	my %DATE = map { $_ => 1 } qw(
		today yesterday tomorrow monday tuesday wednesday thursday friday saturday sunday
		week month year earlier before previously
	);
	my @dates;
	foreach my $w (split /\s+/, $flat) {
		$w =~ s/[^a-z0-9]+//g;
		next unless length $w;
		push @dates, $w if $DATE{$w} && !grep { $_ eq $w } @dates;
	}
	return {
		raw => $raw,
		terms => \@terms,
		entities => \@entities,
		dates => \@dates,
		explicit => $explicit,
		period => memory_recall_period($raw),
	};
}

# The start and end of the period a query names, on the same calendar
# period_bounds reads; () when the line names no period. Yesterday and last
# week are the period before today's own start, not "now minus a day": on the
# clock-change day that subtraction lands on the wrong date. "The other day"
# is the last seven days.
sub memory_recall_bounds {
	my ($query, $now) = @_;
	my $period;
	if (ref $query eq 'HASH') {
		$period = $query->{'period'};
		$period = memory_recall_period($query->{'raw'})
			unless defined $period && length $period;
	}
	else {
		$period = memory_recall_period($query);
	}
	$period = '' unless defined $period;
	return () unless length $period;
	$now = _memory_now() unless defined $now && $now =~ /^-?\d+(?:\.\d+)?$/;
	$now = 0 + $now;
	if ($period eq 'the other day') {
		return ($now - 7 * 86_400_000, $now + 1);
	}
	my ($begin, $end);
	if ($period eq 'today') {
		($begin, $end) = &subs::period_bounds('day', $now);
	}
	elsif ($period eq 'yesterday') {
		my ($today) = &subs::period_bounds('day', $now);
		($begin, $end) = &subs::period_bounds('day', $today - 1);
	}
	elsif ($period eq 'this week') {
		($begin, $end) = &subs::period_bounds('week', $now);
	}
	elsif ($period eq 'last week') {
		my ($this) = &subs::period_bounds('week', $now);
		($begin, $end) = &subs::period_bounds('week', $this - 1);
	}
	elsif ($period eq 'this month') {
		($begin, $end) = &subs::period_bounds('month', $now);
	}
	elsif ($period eq 'last month') {
		my ($this) = &subs::period_bounds('month', $now);
		($begin, $end) = &subs::period_bounds('month', $this - 1);
	}
	elsif ($period eq 'this year') {
		($begin, $end) = &subs::period_bounds('year', $now);
	}
	elsif ($period eq 'last year') {
		my ($this) = &subs::period_bounds('year', $now);
		($begin, $end) = &subs::period_bounds('year', $this - 1);
	}
	return () unless defined $begin && defined $end;
	return ($begin, $end);
}

sub memory_rank {
	my ($rows, $query, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$rows = [] unless ref $rows eq 'ARRAY';
	$query = memory_recall_query($query) if !ref $query;
	$query = memory_recall_query('') unless ref $query eq 'HASH';
	my @rows = grep { ref $_ eq 'HASH' } @$rows;
	return [] unless @rows;
	my $now = _memory_int($opts->{'now'}) || _memory_now();
	my $limit = _memory_int($opts->{'limit'}) || $RECALL_CAP;
	my $cap = _memory_int($opts->{'cap'}) || $RECALL_CAP;
	$limit = 1 if $limit < 1;
	$limit = $cap if $limit > $cap;
	my $exclude = $opts->{'exclude_uuid'};
	my $conv = $opts->{'conversation'};
	my $include_unscored = $opts->{'include_unscored'} ? 1 : 0;
	my @terms = @{ $query->{'terms'} || [] };
	my @entities = @{ $query->{'entities'} || [] };
	my @dates = @{ $query->{'dates'} || [] };
	my %df;
	foreach my $r (@rows) {
		my $text = join ' ', map { defined $r->{$_} ? "$r->{$_}" : '' } qw(question answer topic window_app);
		my %seen;
		foreach my $t (@terms) {
			next if $seen{$t}++;
			$df{$t}++ if _memory_count_word($text, $t);
		}
	}
	my $N = scalar @rows;
	my @ranked;
	foreach my $r (@rows) {
		next if defined $exclude && length $exclude && ($r->{'uuid'} // '') eq $exclude;
		next if defined $conv && length $conv && defined $r->{'conversation'} && ($r->{'conversation'} // '') ne $conv;
		my $q = lc($r->{'question'} // '');
		my $a = lc($r->{'answer'} // '');
		my $t = lc(join ' ', ($r->{'topic'} // ''), ($r->{'window_app'} // ''));
		my $score = 0;
		foreach my $term (@terms) {
			my $tf = 2 * _memory_count_word($q, $term) + _memory_count_word($a, $term) + _memory_count_word($t, $term);
			next unless $tf;
			my $idf = 1 + log(($N + 1) / (($df{$term} || 0) + 1));
			$score += (1 + log($tf)) * $idf;
		}
		foreach my $e (@entities) {
			my $all = lc(join ' ', ($r->{'question'} // ''), ($r->{'answer'} // ''), ($r->{'topic'} // ''), ($r->{'window_app'} // ''));
			$score += 3 if index($all, lc $e) >= 0;
		}
		foreach my $d (@dates) {
			$score += 1 if _memory_count_word(join(' ', $q, $a, $t), $d);
		}
		my $ts = _memory_int($r->{'timestamp'});
		if ($score > 0 && $ts > 0 && $now > $ts) {
			my $days = ($now - $ts) / 86_400_000;
			if ($days <= 1) { $score += 1.5; }
			elsif ($days <= 7) { $score += 1.0; }
			elsif ($days <= 30) { $score += 0.5; }
		}
		next if $score <= 0 && !$include_unscored && !($query->{'explicit'} && @entities);
		push @ranked, { %$r, score => $score };
	}
	@ranked = sort {
		($b->{'score'} <=> $a->{'score'})
			|| ((_memory_int($b->{'timestamp'}) || 0) <=> (_memory_int($a->{'timestamp'}) || 0))
	} @ranked;
	splice @ranked, $limit if @ranked > $limit;
	return \@ranked;
}

sub memory_summary_should_refresh {
	my ($segment, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return 0 unless ref $segment eq 'HASH';
	return 1 if $opts->{'closed'} || $segment->{'closed'};
	return 1 unless length($segment->{'summary'} // '');
	my $span = _memory_int($segment->{'end_turn'}) - _memory_int($segment->{'start_turn'});
	my $at = _memory_int($opts->{'span'}) || 8;
	return $span >= $at ? 1 : 0;
}

# ---------------------------------------------------------------- the prompt block

sub _memory_recent_lines {
	my ($items) = @_;
	my @lines;
	foreach my $item (@{ ref $items eq 'ARRAY' ? $items : [] }) {
		next unless ref $item eq 'HASH';
		if (exists $item->{'question'} || exists $item->{'answer'} || exists $item->{'action'}) {
			my $q = _memory_text($item->{'question'}, $PROMPT_LINE_CAP);
			my $a = _memory_text($item->{'answer'}, $PROMPT_LINE_CAP);
			push @lines, 'USER: ' . $q if length $q;
			push @lines, 'ANSWERED: ' . $a if length $a;
			next;
		}
		my $role = $item->{'role'} || 'user';
		my $content = _memory_text($item->{'content'}, $PROMPT_LINE_CAP);
		next unless length $content;
		if ($role eq 'assistant') {
			next if $content =~ /^\s*\{/;
			push @lines, 'ANSWERED: ' . $content;
		}
		elsif ($role eq 'tool') {
			push @lines, 'OBSERVATION: ' . $content;
		}
		else {
			push @lines, 'USER: ' . $content;
		}
	}
	return @lines;
}

# The bounded question and answer one recalled turn contributes, clipped exactly
# as the RECALLED block clips them. Both the block's lines and the opt-in
# semantic re-rank read this, so a re-rank embeds the words the block shows and
# the two can never drift apart.
sub _memory_recall_parts {
	my ($r) = @_;
	return ('', '') unless ref $r eq 'HASH';
	return (
		_memory_text($r->{'question'}, 240),
		_memory_text($r->{'answer'}, 320),
	);
}

# The text a recalled turn would show in the RECALLED block, as one string for
# the semantic re-rank: the same bounded USER and ANSWERED lines, without the
# turn/time prefix (that is metadata, not meaning). A row with neither part is
# empty, and the caller keeps its lexical order rather than embedding nothing.
sub memory_recall_candidate_text {
	my ($row) = @_;
	my ($q, $a) = _memory_recall_parts($row);
	my @parts;
	push @parts, 'USER: ' . $q if length $q;
	push @parts, 'ANSWERED: ' . $a if length $a;
	return join "\n", @parts;
}

sub memory_recall_lines {
	my ($recalled, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = _memory_int($opts->{'now'}) || _memory_now();
	my @out;
	foreach my $r (@{ ref $recalled eq 'ARRAY' ? $recalled : [] }) {
		next unless ref $r eq 'HASH';
		my $turn = _memory_int($r->{'turn'});
		my $ago = (defined $r->{'ago'} && length $r->{'ago'})
			? $r->{'ago'} : _memory_ago($r->{'timestamp'}, $now);
		my $where = join ', ', grep { length } ($turn ? "turn $turn" : (), $ago ? $ago : ());
		my ($q, $a) = _memory_recall_parts($r);
		push @out, ($where ? "[$where] " : '') . 'USER: ' . $q if length $q;
		push @out, ($where ? "[$where] " : '') . 'ANSWERED: ' . $a if length $a;
	}
	return @out;
}

sub memory_prompt_block {
	my ($memory, $recent, $recalled, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$memory = memory_normalize($memory);
	my $now = _memory_int($opts->{'now'}) || _memory_now();
	my $current = _memory_int($opts->{'current_turn'});
	$current = ($memory->{'archive'}{'last_turn'} || 0) + 1 if !$current;
	my @core;
	if (my $f = $memory->{'focus'}) {
		my $label = _memory_text($f->{'label'} || $f->{'id'}, 160);
		my $app = _memory_text($f->{'app'}, 60);
		my $ago = $current - _memory_int($f->{'turn'});
		$ago = 0 if $ago < 0;
		my $age = $ago <= 0 ? 'this turn' : $ago == 1 ? '1 turn ago' : "$ago turns ago";
		my $who = (length $app && length $label && lc($app) ne lc($label)) ? ucfirst($app) . ' - ' : '';
		push @core, 'CURRENT FOCUS: ' . $who . '"' . ($label || $app || 'the last subject') . '" (' . $age . ').';
		my (@refs, %seen);
		foreach my $r ($f, @{ $memory->{'referents'} || [] }) {
			my $l = _memory_text($r->{'label'} || $r->{'id'}, 120);
			next unless length $l;
			next if $seen{lc $l}++;
			push @refs, $l;
			last if @refs >= 4;
		}
		push @core, 'REFERENTS (newest first): ' . join('; ', @refs) . '.' if @refs;
		if (ref $f->{'last_action'} eq 'HASH' && %{ $f->{'last_action'} }) {
			my $la = $f->{'last_action'};
			my @bits;
			push @bits, 'app=' . _memory_text($la->{'app'}, 60) if length($la->{'app'} // '');
			push @bits, 'do=' . _memory_text($la->{'do'}, 60) if length($la->{'do'} // '');
			push @bits, 'action=' . _memory_text($la->{'action'}, 60) if length($la->{'action'} // '');
			my $outcome = _memory_text($la->{'outcome'}, 25);
			push @bits, 'outcome=' . $outcome if length $outcome;
			# A staged proposal has not run yet: its ok=1 means "the question was
			# asked", not "the write landed", so the outcome is the honest line.
			push @bits, 'ok=' . ($la->{'ok'} ? 1 : 0)
				if exists $la->{'ok'} && $outcome ne 'staged';
			push @bits, 'uuid=' . _memory_text($la->{'uuid'}, 60) if length($la->{'uuid'} // '');
			push @core, 'LAST ACTION: ' . join(' ', @bits) . '.' if @bits;
		}
	}
	my $switch_turn = _memory_int(($memory->{'focus'} || {})->{'switch_turn'});
	my $show_switch = $opts->{'switch'} ? 1 : 0;
	if (!$show_switch && $switch_turn) {
		my $last_turn = _memory_int($memory->{'archive'}{'last_turn'});
		$show_switch = 1 if $switch_turn == $last_turn || $switch_turn == $current;
	}
	if ($show_switch || $memory->{'_switch'}) {
		my $f = $memory->{'focus'} || {};
		my $prev = _memory_text($f->{'prev_label'}, 120);
		$prev = _memory_text($memory->{'_switch_prev'}, 120) unless length $prev;
		my $nowl = _memory_text($f->{'label'}, 120);
		push @core, 'TOPIC SWITCH: ' . (length $prev ? "earlier \"$prev\"" : 'earlier subject')
			. ' -> now ' . (length $nowl ? "\"$nowl\"" : 'a new subject') . '.';
	}
	# The disambiguation shortlist is a promise only while it is still this
	# conversation's newest ask: within ten minutes, and either not tied to a
	# turn or tied to the turn the archive last answered. A stale shortlist is
	# dropped here so the model can never resolve an old choice by mistake.
	my $pending_text = '';
	my $pc = $memory->{'pending_choice'};
	if (ref $pc eq 'HASH') {
		my $asked = _memory_int($pc->{'asked_at'});
		my $uuid = _memory_text($pc->{'turn_uuid'}, 255);
		my $last_uuid = _memory_text($memory->{'archive'}{'last_uuid'}, 255);
		my $fresh = $asked && abs($now - $asked) <= 600_000
			&& (!length $uuid || $uuid eq $last_uuid);
		if ($fresh) {
			my $a = ref $pc->{'action'} eq 'HASH' ? $pc->{'action'} : {};
			my $verb = '';
			foreach my $k (qw(verb do action)) {
				my $v = _memory_text($a->{$k}, 80);
				if (length $v) { $verb = $v; last; }
			}
			my $app = _memory_text($a->{'app'}, 120);
			my @opts;
			foreach my $c (@{ ref $pc->{'candidates'} eq 'ARRAY' ? $pc->{'candidates'} : [] }) {
				next unless ref $c eq 'HASH';
				my $label = _memory_text($c->{'label'} || $c->{'name'} || $c->{'app'}, 220);
				next unless length $label;
				push @opts, { label => $label, key => _memory_text($c->{'app'}, 120) };
				last if @opts >= 4;
			}
			if (@opts) {
				my @lines;
				if ($pc->{'single'}) {
					my $o = $opts[0];
					my $q = 'The previous turn asked: "Did you mean ' . $o->{'label'} . '?"';
					$q .= ' Its app key is "' . $o->{'key'} . '".' if length $o->{'key'};
					push @lines, 'PENDING CHOICE: ' . $q;
				}
				else {
					push @lines, 'PENDING CHOICE: The previous turn asked which one you meant.';
					my $i = 0;
					foreach my $o (@opts) {
						$i++;
						my $line = "  $i. " . $o->{'label'};
						$line .= ' (app key: ' . $o->{'key'} . ')' if length $o->{'key'};
						push @lines, $line;
					}
				}
				my @act;
				push @act, $verb if length $verb;
				push @act, 'app=' . $app if length $app;
				push @lines, 'Pending action: ' . join(' ', @act) . '.' if @act;
				push @lines, 'If the newest line selects one, run the pending action itself (not a say or ask) with its app key; otherwise ignore this block.';
				$pending_text = join "\n", @lines;
				# The options carry the choice; shorten an overlong section rather
				# than let it crowd the prompt block.
				$pending_text = substr($pending_text, 0, 600) if length($pending_text) > 600;
			}
		}
	}
	my @rec = _memory_recent_lines($recent);
	my @recall = memory_recall_lines($recalled, { now => $now });
	my $summary = _memory_text($memory->{'summary'}, 400);
	$summary = memory_summary_text($memory, { stored => 1 }) unless length $summary;
	my @rules = (
		'RULES:',
		'- Use CURRENT FOCUS for "it/that/them" unless the newest line names another subject.',
		'- If the newest line refers to earlier content, use RECALLED and cite the turn/time.',
		'- A time word ("yesterday", "last week") narrows RECALLED to that period; use those turns for "the one from ...".',
		"- Do not carry over an earlier topic's subject unless the newest line refers to it.",
		'- If the focus is stale or two subjects tie, ask one short question.',
		'- Answer only the newest USER line; earlier lines are history you already answered.',
	);
	# A voice turn carries its current request in the user message after this
	# block, not inside it, so it skips the final "newest USER line" guard.
	pop @rules if $opts->{'omit_final_guard'};
	my $build = sub {
		my @out = @core;
		push @out, '', $pending_text if length $pending_text;
		push @out, '', 'RECENT (verbatim, oldest to newest):', @rec if @rec;
		push @out, '', 'EARLIER (summary): ' . $summary if length $summary;
		push @out, '', 'RECALLED (from earlier in this conversation):', @recall if @recall;
		push @out, '', @rules;
		return join "\n", @out;
	};
	my $text = $build->();
	# Drop the oldest RECENT lines first, then the least relevant RECALLED
	# lines; the summary and the rules are not optional.
	while (length($text) > $PROMPT_CHAR_CAP && @rec) {
		shift @rec;
		$text = $build->();
	}
	while (length($text) > $PROMPT_CHAR_CAP && @recall) {
		pop @recall;
		$text = $build->();
	}
	# The core, summary and rules that remain are fixed; hard-cap the whole
	# block so a large summary can never push it past the limit.
	$text = substr($text, 0, $PROMPT_CHAR_CAP) if length($text) > $PROMPT_CHAR_CAP;
	return $text;
}

1;

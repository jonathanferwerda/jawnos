package subs;

# Voice funnel: turn one spoken request into a small, scoped prompt instead of
# handing the Guide every app and every tool on every turn.
#
# The funnel has four jobs:
#   1. a fast path for data questions that need no model at all (weather first);
#   2. a deterministic match from the words to one help topic, using the same
#      tier-1 registry the Help window reads (perl/help/topics_*.pl);
#   3. a scoped prompt: one topic's briefing and inventory, plus only the verbs
#      the voice executor can actually run;
#   4. a router agent, called only when the deterministic match is weak or tied,
#      which picks a topic from a compact catalogue.
#
# The help registry is the source of truth for what an app does. A change that
# updates the help topic therefore updates what voice can find, without adding a
# second hand-written catalogue.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(md5_sum);
use Time::Piece;

our $CATALOG;
our %STOP = map { $_ => 1 } qw(
	a an the and or but if then than that this these those there here
	i me my mine we us our you your he she it they them their
	is are was were be been being am do does did done doing
	have has had having can could would should will shall may might must
	to of in on at for from by with about into over after before under
	what whats when where who whom why how which whose
	please tell show give get got make made let
	not no yes ok okay just only also very really
	time times thing things stuff something anything
);

# ---- catalogue -------------------------------------------------------------

sub _voice_funnel_help {
	return 1 if defined &help::catalogue;
	eval { require './perl/help.pl'; 1 } ? 1 : 0;
}

sub voice_funnel_words($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/[^\p{L}\p{N}]+/ /g;
	my %w;
	foreach my $word (split /\s+/, $s) {
		next unless length($word) >= 3;
		next if $STOP{$word};
		$w{$word} = 1;
	}
	return \%w;
}

# One entry per help topic. The body is only the first few paragraphs: enough to
# catch a phrase like "shopping list", not so much that every generic word in a
# long page starts matching.
sub voice_funnel_catalog {
	return $CATALOG if $CATALOG;
	return [] unless &_voice_funnel_help();
	my @out;
	foreach my $row ( help::catalogue() ) {
		my $id = $row->{'id'} // '';
		next unless length $id;
		my $t = help::get($id) or next;
		my @body = @{ $t->{'body'} || [] };
		@body = @body[0 .. 2] if @body > 3;
		my $body = join ' ', @body, @{ $t->{'steps'} || [] }, ($t->{'prompt'} // '');
		my $entry = {
			id => $id,
			app => ($t->{'app'} // ''),
			title => ($t->{'title'} // $id),
			summary => ($t->{'summary'} // ''),
			category => ($t->{'category'} // ''),
			title_words => &voice_funnel_words($t->{'title'} // ''),
			summary_words => &voice_funnel_words($t->{'summary'} // ''),
			body_words => &voice_funnel_words($body),
			# A help topic may declare its own aliases: the words a person uses
			# for it that its title and summary do not carry ("calendar" for
			# appointments, "volume" for sound). They are head tokens at the
			# same weight as a taught alias, so the semantic index and the
			# lexical matcher both hear them.
			aliases => (ref $t->{'aliases'} eq 'ARRAY' ? [ @{ $t->{'aliases'} } ] : []),
		};
		push @out, $entry;
	}
	# A taught alias ("zzz means sleep") belongs to the app, so it also makes
	# that app easier to find by voice. guide_aka_read is the same map the name
	# resolver uses.
	my $aka = eval { &subs::guide_aka_read() } || {};
	foreach my $e (@out) {
		next unless length($e->{'app'} // '');
		my @names = @{ $aka->{ $e->{'app'} } || [] };
		$e->{'aliases'} = [ @{ $e->{'aliases'} || [] }, @names ];
		$e->{'title_words'}->{ &guide_name_normalize($_) } = 1 for grep { length } @names;
	}
	# The words the typo fallback may correct a token toward: the app and title
	# are head words, a declared alias is a stronger signal. Never the summary or
	# body prose. Sorted so a capped scan is deterministic. Short words are left
	# out - a four-letter floor keeps "pen" out of "spend" while still reaching
	# "tsks" -> tasks.
	foreach my $e (@out) {
		my %fw;
		for my $phrase ( ($e->{'app'} // ''), ($e->{'title'} // '') ) {
			foreach my $w (split /[^\p{L}\p{N}]+/, lc($phrase // '')) {
				next if length($w) < 4;
				$fw{$w} = 0 unless exists $fw{$w};
			}
		}
		for my $alias ( @{ $e->{'aliases'} || [] } ) {
			foreach my $w (split /[^\p{L}\p{N}]+/, lc($alias // '')) {
				next if length($w) < 4;
				$fw{$w} = 1;
			}
		}
		$e->{'fuzzy_words'} = [ map { [ $_, $fw{$_} ] } sort keys %fw ];
	}
	$CATALOG = \@out;
	return $CATALOG;
}

# ---- deterministic match ---------------------------------------------------

sub _voice_funnel_score_word($word, $set) {
	return 0 unless ref $set eq 'HASH' && %$set;
	return 12 if $set->{$word};
	# A small amount of stemming: "weigh" should find "weight", "shop" should
	# find "shopping". Only at four letters or more, so "car" cannot match
	# "career" by accident.
	return 0 unless length($word) >= 4;
	foreach my $w (keys %$set) {
		next unless length($w) >= 4;
		return 8 if index($w, $word) == 0 || index($word, $w) == 0;
	}
	return 0;
}

# Optimal-string-alignment distance, bounded: true when $a is within $max
# edits of $b (transposition counts once, as it should for "notse"/"notes").
# Used only by the typo fallback below, so it stays out of the exact scoring.
sub _voice_funnel_edit_close($a, $b, $max) {
	return 0 if $max < 0;
	my $la = length $a;
	my $lb = length $b;
	return 1 if $a eq $b;
	return 0 if $la - $lb > $max || $lb - $la > $max;
	my @prev = (0 .. $lb);
	my @prev2;
	for my $i (1 .. $la) {
		my @row = ($i);
		my $row_min = $i;
		my $ca = substr($a, $i - 1, 1);
		for my $j (1 .. $lb) {
			my $cb = substr($b, $j - 1, 1);
			my $cost = $ca eq $cb ? 0 : 1;
			my $v = $prev[$j] + 1;
			my $ins = $row[$j - 1] + 1;
			$v = $ins if $ins < $v;
			my $sub = $prev[$j - 1] + $cost;
			$v = $sub if $sub < $v;
			if ($i > 1 && $j > 1
				&& $ca eq substr($b, $j - 2, 1)
				&& substr($a, $i - 2, 1) eq $cb) {
				my $tr = $prev2[$j - 2] + 1;
				$v = $tr if $tr < $v;
			}
			$row[$j] = $v;
			$row_min = $v if $v < $row_min;
		}
		return 0 if $row_min > $max;
		@prev2 = @prev;
		@prev = @row;
	}
	return $prev[$lb] <= $max ? 1 : 0;
}

# A typo fallback for one token against an entry's app/title/alias words. Both
# words must be at least four letters, so a short name cannot match inside a
# longer word; the budget grows to two edits only when the longer of the two is
# at least eight. The scan stops after 64 targets so a turn stays cheap. A
# corrected alias scores 13, a corrected title/app word 12, and a one-edit
# correction one more, so the owning topic beats a neighbour that merely carries
# the same word in its title. It never reaches an exact app name or alias.
sub _voice_funnel_fuzzy_word($word, $entry) {
	return 0 unless length($word) >= 4;
	my $words = $entry->{'fuzzy_words'} || [];
	my $lw = length $word;
	my $scanned = 0;
	my $best = 0;
	foreach my $pair (@$words) {
		last if $scanned++ >= 64;
		my ($target, $is_alias) = @$pair;
		my $lt = length $target;
		next if $lt < 4;
		my $long = $lw > $lt ? $lw : $lt;
		my $limit = $long >= 8 ? 2 : 1;
		next if $lw - $lt > $limit || $lt - $lw > $limit;
		next unless &_voice_funnel_edit_close($word, $target, $limit);
		my $score = $is_alias ? 13 : 12;
		$score++ if &_voice_funnel_edit_close($word, $target, 1);
		$best = $score if $score > $best;
	}
	return $best;
}

# The person's everyday word often differs from the word the help page uses.
# Add the doc's word alongside it; the alias is only a matcher hint, never a
# rewrite of the request sent to the Guide. Exposed so the semantic help index
# expands the same vocabulary.
our %VOICE_FUNNEL_SYNONYM = (
	weigh => 'weight', weight => 'weight', weighing => 'weight',
	steps => 'walk', step => 'walk', walked => 'walk', walking => 'walk',
	spend => 'budget', spent => 'budget', spending => 'budget',
	mail => 'email', emails => 'email', calendar => 'appointments',
	visit => 'travel', visited => 'travel', trip => 'travel',
	bike => 'bicycle', shop => 'market', shopping => 'market',
	# "turn up the volume" names Sound's own subject without saying "sound";
	# the topic's title is what the match scores highest.
	volume => 'sound', louder => 'sound', quieter => 'sound',
);

sub voice_funnel_synonyms {
	return { %VOICE_FUNNEL_SYNONYM };
}

sub voice_funnel_match($text) {
	my $words = &voice_funnel_words($text);
	my %synonym = %VOICE_FUNNEL_SYNONYM;
	foreach my $w (keys %$words) { $words->{ $synonym{$w} } = 1 if $synonym{$w}; }
	my $flat = lc(defined $text ? $text : '');
	$flat =~ s/[^\p{L}\p{N}]+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	my @tword = split /\s+/, $flat;
	my %tset = map { $_ => 1 } @tword;
	# A phrase counts only as whole words. Matching the compact form let "pen"
	# fire inside "spend" and "chat" inside "chatter"; a voice router that acts
	# on a substring is worse than one that asks.
	my $phrase = sub {
		my ($p) = @_;
		my @p = split /\s+/, $p // '';
		return 0 unless @p && @p <= @tword;
		for my $i (0 .. $#tword - $#p) {
			my $ok = 1;
			for my $j (0 .. $#p) { $ok = 0 if $tword[$i + $j] ne $p[$j]; }
			return 1 if $ok;
		}
		return 0;
	};
	my @cand;
	foreach my $e ( @{ &voice_funnel_catalog() } ) {
		my $score = 0;
		my %matched;
		my $app_phrase = join ' ', grep { length } split /[_\s]+/, lc($e->{'app'} // '');
		my $id_phrase = join ' ', grep { length } split /[_\s]+/, lc($e->{'id'} // '');
		my $title_phrase = join ' ', grep { length } split /[_\s]+/, lc($e->{'title'} // '');
		$score += 45 if length($app_phrase) && $phrase->($app_phrase);
		$score += 40 if length($id_phrase) && $id_phrase ne $app_phrase && $phrase->($id_phrase);
		$score += 30 if length($title_phrase) && $title_phrase ne $app_phrase && $phrase->($title_phrase);
		foreach my $alias ( @{ $e->{'aliases'} || [] } ) {
			my $a = join ' ', grep { length } split /[^\p{L}\p{N}]+/, lc($alias);
			$score += 28 if length($a) && $phrase->($a);
		}
		# All the words of a short app/title still count when they are present in
		# any order; this catches "the email window" without a substring match.
		my @app_words = grep { length } split /\s+/, $app_phrase;
		$score += 20 if @app_words && !grep { !$tset{$_} } @app_words;
		my @title_words = grep { length } split /\s+/, $title_phrase;
		$score += 12 if @title_words && !grep { !$tset{$_} } @title_words;
		foreach my $w ( keys %$words ) {
			my $hit = 0;
			$hit = &_voice_funnel_score_word($w, $e->{'title_words'});
			$score += $hit;
			$matched{$w} = 1 if $hit;
			$hit = &_voice_funnel_score_word($w, $e->{'summary_words'});
			$score += $hit / 2;
			$matched{$w} = 1 if $hit;
			$hit = &_voice_funnel_score_word($w, $e->{'body_words'});
			$score += $hit / 6;
			$matched{$w} = 1 if $hit;
			# Only when no exact or prefix match reached this topic does a
			# near-miss spelling count, and only against the head words. A
			# corrected alias can edge past an exact title word (12) so a typo
			# still scopes, but it stays under a real app name (45) or alias (28)
			# so a word the person actually said always wins.
			if (!$matched{$w}) {
				my $fuzzy = &_voice_funnel_fuzzy_word($w, $e);
				if ($fuzzy) {
					$score += $fuzzy;
					$matched{$w} = 1;
				}
			}
		}
		next unless $score > 0;
		push @cand, {
			id => $e->{'id'}, app => $e->{'app'}, title => $e->{'title'},
			summary => $e->{'summary'}, category => $e->{'category'},
			score => $score, matched => [ sort keys %matched ],
		};
	}
	@cand = sort {
		$b->{'score'} <=> $a->{'score'}
			|| lc($a->{'title'}) cmp lc($b->{'title'})
	} @cand;
	return @cand;
}

# ---- scoped prompt ---------------------------------------------------------

sub _voice_funnel_clip($text, $max) {
	$text = defined $text ? "$text" : '';
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text if length($text) <= $max;
	my $cut = substr($text, 0, $max);
	$cut =~ s/\s+\S*$//;
	return $cut . '...';
}

sub voice_funnel_scope_for($id, $opts = {}) {
	$opts ||= {};
	return { ok => 0 } unless &_voice_funnel_help();
	my $t = help::get($id) or return { ok => 0 };
	my $brief = eval { help::briefing($id) } || '';
	my $inv = eval { help::inventory($id) } || '';
	my $verbs = &voice_funnel_verbs($t, $id);
	return {
		ok => 1,
		id => $id,
		app => ($t->{'app'} // $id),
		title => ($t->{'title'} // $id),
		summary => ($t->{'summary'} // ''),
		briefing => &_voice_funnel_clip(join("\n", grep { length } ($brief, $inv)), 3200),
		verbs => $verbs,
		score => ($opts->{'score'} // 0),
		why => ($opts->{'why'} // 'match'),
		confidence => ($opts->{'confidence'} // ''),
	};
}

sub voice_funnel_scope($text) {
	my @c = &voice_funnel_match($text);
	# The lexical matcher is precise when the words overlap a topic. When they do
	# not, the local vector index is the fallback the audit asked for; it is
	# deterministic and a no-op until scripts/semantic_index.pl --build has run.
	if (!@c) {
		my $sem = eval { &subs::semantic_scope($text) };
		return $sem if ref $sem eq 'HASH' && $sem->{'ok'};
		return { ok => 0, candidates => [] };
	}
	my $top = $c[0];
	if ($top->{'score'} < 12) {
		my $sem = eval { &subs::semantic_scope($text) };
		return $sem if ref $sem eq 'HASH' && $sem->{'ok'};
		return { ok => 0, candidates => \@c };
	}
	my $second = @c > 1 ? $c[1]->{'score'} : 0;
	# A near tie is exactly what the router agent is for: the deterministic
	# matcher knows two pages are plausible, so it must not guess. A tie between
	# pages that name the same app is not a tie between apps ("transactions" and
	# "budget" both mean Accounting), so the action set is still unambiguous.
	if ($second && ($top->{'score'} - $second) < 4) {
		my @near = grep { $_->{'score'} >= $top->{'score'} - 4 } @c;
		my %app;
		foreach my $cand (@near) {
			my $t = eval { help::get($cand->{'id'}) };
			my $app = ref $t eq 'HASH' ? ($t->{'app'} // '') : '';
			$app{$app} = 1 if length $app;
		}
		if (keys %app == 1) {
			my ($app) = keys %app;
			my $pick = $top;
			foreach my $cand (@near) {
				my $t = eval { help::get($cand->{'id'}) };
				next unless ref $t eq 'HASH' && ($t->{'app'} // '') eq $app;
				$pick = $cand;
				last;
			}
			return &voice_funnel_scope_for($pick->{'id'}, {
				score => $top->{'score'}, why => 'match',
			});
		}
		# A tie between different apps is where the semantic view can break it:
		# the help words alone cannot, but the vector index may place one page
		# clearly first. If it does not, the router still gets the old answer.
		my $sem = eval { &subs::semantic_scope($text) };
		return $sem if ref $sem eq 'HASH' && $sem->{'ok'};
		return { ok => 0, candidates => \@c, ambiguous => 1 };
	}
	return &voice_funnel_scope_for($top->{'id'}, {
		score => $top->{'score'}, why => 'match',
	});
}

# One scope for every surface that talks to the Guide. A clear word match is
# deterministic; a weak or tied match asks the same small router the wrist uses.
# Typing to the Guide or the assistant panel therefore lands on the same topic,
# the same app actions and the same tier-3 contract as a spoken turn.
sub voice_funnel_resolve($text, $primary = '', $fallback = '', $opts = {}) {
	$opts ||= {};
	return undef unless &_voice_funnel_help();
	return undef unless &voice_funnel_enabled();
	my $scope = eval { &voice_funnel_scope($text) };
	return $scope if $scope && $scope->{'ok'};
	return $scope if $opts->{'no_router'};
	return $scope unless defined $primary && length $primary;
	# A weak match is exactly what the router is for. If it cannot choose,
	# the deterministic result (possibly empty) is returned rather than a guess.
	my $routed = eval { &voice_funnel_router($text, $primary, $fallback) };
	return $routed if $routed && $routed->{'ok'};
	return $scope;
}

# A spoken follow-up that leans on the conversation's current subject ("pause
# it", "turn it up", "open it", "what about that") is scoped from the memory
# focus before the router is asked. The focus is the authority, not a guess from
# the flat transcript: a line that names another subject is left to the normal
# matcher, and a stale focus is never used.
sub voice_memory_scope($text, $conversation, $opts = {}) {
	$opts ||= {};
	return undef unless defined $conversation && length $conversation;
	return undef unless &_voice_funnel_help();
	my $flat = lc(defined $text ? "$text" : '');
	my $ellipsis = $flat =~ /\b(?:it|that|this|them|they|those|the\s+one)\b/ ? 1 : 0;
	# Only a true transport is safe to scope from the focus with no object: it
	# acts on "what is playing". An object-taking verb ("play jazz", "open
	# music") must reach the matcher, so it needs an explicit pronoun/ellipsis
	# ("play it") before the focus may choose its app.
	my $transport = $flat =~ /^\s*(?:pause|resume|unpause|stop|next|previous|volume|mute)\b/ ? 1 : 0;
	return undef unless $ellipsis || $transport;
	my $memory = eval { &subs::guide_memory_load($conversation) };
	return undef unless ref $memory eq 'HASH' && ref $memory->{'focus'} eq 'HASH';
	my $now = $opts->{'now'} || &subs::rightNow();
	return undef unless &subs::memory_focus_fresh($memory, { now => $now });
	# A named new subject wins even with a fresh focus.
	return undef if &subs::memory_switch_detected($memory, $text, { now => $now });
	my $app = $memory->{'focus'}{'app'} || $memory->{'focus'}{'id'} || '';
	return undef unless length $app;
	my $topic = eval { help::get($app) } ? $app : '';
	return undef unless length $topic;
	my $scope = eval {
		&voice_funnel_scope_for($topic, { why => 'memory', confidence => 'focus' })
	};
	return ($scope && $scope->{'ok'}) ? $scope : undef;
}

# The verbs a voice turn can actually run. Keep this list honest: a verb named
# here must have a branch in voice_brain, or the model can pick something that
# has nowhere to go.
sub voice_funnel_verbs($t, $id = undef) {
	# Keep this list honest: a verb named here must have a branch in voice_brain.
	# The common core is seven; each app family adds only what it can act on.
	my %v = map { $_ => 1 } qw/say ask done find open_app close_app remote alias unalias/;
	# The catalogue's topic hash does not always carry its own id, so the scope
	# passes it in: without it a topic with no app (the Assistant) reads as empty.
	my $app = lc(($t->{'app'} // '') . ' ' . ($id // $t->{'id'} // ''));
	$v{'measure'} = 1 if $app =~ /measure|budget|health|weight/;
	$v{'where_when'} = 1 if $app =~ /travel|place|weather|navigation/;
	# The map tools the Travel page already owns. show_place is deliberately not
	# offered to the weather topic: its scoped set stays small (t/483) and a
	# forecast turn has no map to centre.
	$v{'show_place'} = 1 if $app =~ /travel|place|navigation|map/;
	# Opening the photo browser is the Gallery/Video/Camera family's job; the
	# server sets the album or search and opens the window.
	$v{'open_gallery'} = 1 if $app =~ /gallery|media|image|photo|video|camera/;
	# On-demand translation belongs to the Translation topic and the Assistant
	# surface (where a bare "translate this" is routed).
	$v{'translate'} = 1 if $app =~ /translation|assistant|language/;
	$v{'translate_languages'} = 1 if $app =~ /translation|assistant|language/;
	# "What can I say" is answered from the registry, not the model; the verb is
	# offered so the help and assistant topics can claim that turn.
	$v{'help'} = 1 if $app =~ /help|assistant|voice/;
	# A saved value such as the home address is a read of the person's own
	# settings. The Settings topic (Configure) is where that request routes.
	$v{'lookup'} = 1 if $app =~ /configure|setting|home|address|assistant|help/;
	$v{'agenda'} = 1 if $app =~ /appointment|calendar|clock/;
	# The analytics read the appointments and people the People, Appointments and
	# communication topics describe, so those scoped turns offer the verb too.
	$v{'recall'} = 1 if $app =~ /people|relational|relationship|appointment|calendar|clock|phone|chat|email|message|assistant/;
	$v{'create'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'remind'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'stop'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'update'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'delete'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'promote'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'undo'} = 1 if $app =~ /appointment|clock|calendar|reminder|task/;
	$v{'play_music'} = 1 if $app =~ /music|video|gallery|studio/;
	# The Guide's own Assistant topic is where "make an image of ..." is routed
	# when no app names it, so it has to offer the verb too.
	$v{'generate'} = 1 if $app =~ /camera|gallery|media|pen|image|audio|video|assistant|help/;
	# An app with declared actions gets the bridge verb. The scoped prompt names
	# those actions, and the executor refuses a "do" that is not among them.
	$v{'app'} = 1 if eval { @{ &help::app_actions($t->{'app'} // '') } } ? 1 : 0;
	return \%v;
}

sub voice_funnel_prompt_block($scope, $controls = undef, $text = '', $contract = 0) {
	$contract = $contract ? 1 : 0;
	my $identity = &voice_funnel_identity_prompt();
	my $scope_ok = ref $scope eq 'HASH' && $scope->{'ok'};
	my @lines;
	if ($scope_ok) {
		push @lines, 'MATCHED HELP TOPIC: ' . ($scope->{'title'} // '') . ' (app: ' . ($scope->{'app'} // '') . ').';
		push @lines, $scope->{'briefing'} if length($scope->{'briefing'} // '');
		if (($scope->{'app'} // '') eq 'health' && defined $text && length $text) {
			my $vocab = eval { &subs::health_vocabulary_prompt($text) } || '';
			push @lines, $vocab if length $vocab;
		}
	}
	# The app-action bridge: the same intent selection the Guide act path uses,
	# so the voice offers the action the question asked for even when the matched
	# topic (or the focused app) is another one. The device's controls are the only
	# ceiling; a disallowed action is never named. A voice turn has no attached
	# page agent, so the web-measure rows stay out, but `page` is offered when the
	# device's apps selection allows it (the brain sends it to the open tab).
	my $action_apps = &help::action_apps_for({
		text => $text,
		app => ($scope_ok ? ($scope->{'app'} // '') : ''),
		($contract ? (semantic => 1) : ()),
	});
	my $allow_action = ref $controls eq 'HASH'
		? sub { &voice_action_allowed($controls, $_[0]) }
		: undef;
	my $allow_cap;
	if (ref $controls eq 'HASH') {
		$allow_cap = sub {
			my ($cap, $app) = @_;
			my $src = $cap->{'source'} // '';
			return 0 if $src eq 'web_measure';
			if ($src eq 'page') {
				return &voice_type_allowed($controls, 'apps');
			}
			if ($src eq 'remote_control') {
				return (($controls->{'level'} // 'full') eq 'full' && &voice_type_allowed($controls, 'remote')) ? 1 : 0;
			}
			if ($src eq 'app') {
				return &voice_action_allowed($controls, {
					app => ($app // ''), do => ($cap->{'do'} // ''), kind => ($cap->{'kind'} // 'read'),
				});
			}
			return 1;
		};
	}
	my $action_block = '';
	&help::append_action_lines(\$action_block, $action_apps, {
		action_allow => $allow_action,
		cap_allow => $allow_cap,
		contract => $contract,
	});
	push @lines, $action_block if length $action_block;
	# A ledger write needs the account names the house actually has; the
	# model cannot invent the two required values (account and category).
	if (grep { $_ eq 'budget' } @{$action_apps}) {
		my $ledger_hint = &help::ledger_prompt_block($text);
		push @lines, $ledger_hint if length $ledger_hint;
	}
	return $identity unless @lines;
	push @lines, 'Use this help as the source of truth for this app. If the request belongs to a different app, say so instead of guessing.';
	return join("\n", @lines) . "\n" . $identity;
}

# The one canonical self is resolved in People.pm (self_identity); this wrapper
# keeps the voice surfaces' names. A voice caller gets the same uuid, app, display
# name and aliases the Guide, Pen and the People window use.
sub voice_funnel_identity {
	my $id = eval { &subs::self_identity() };
	return ref $id eq 'HASH' ? $id : {};
}

sub voice_funnel_identity_prompt {
	my $id = &voice_funnel_identity();
	return '' unless $id->{'app'};
	return &subs::self_identity_prompt();
}

sub voice_funnel_self_app {
	my $id = &voice_funnel_identity();
	return $id->{'app'} || '';
}

# ---- router agent ----------------------------------------------------------

sub voice_funnel_router($text, $primary, $fallback = '') {
	return { ok => 0 } unless defined $text && length $text;
	return { ok => 0 } unless &_voice_funnel_help();
	return { ok => 0 } unless defined $primary && length $primary;
	my @rows = grep { ($_->{'app'} || '') ne '' || ($_->{'title'} || '') ne '' } @{ &voice_funnel_catalog() };
	return { ok => 0 } unless @rows;
	my %seen;
	my @lines;
	foreach my $e (@rows) {
		next if $seen{ $e->{'id'} }++;
		my $summary = &_voice_funnel_clip($e->{'summary'}, 140);
		push @lines, $e->{'id'} . ' | ' . $e->{'title'} . ' | ' . $summary;
		last if @lines >= 90;
	}
	my $system = "You are the JawnOS voice router. Pick the single help topic that best matches the spoken request. "
		. "Choose only from the list. If nothing matches, use an empty id. Reply with exactly one JSON object and nothing else: "
		. "{\"id\":\"topic-id\",\"confidence\":0.0}.\n\nTOPICS:\n" . join("\n", @lines);
	my $user = 'SPOKEN: ' . $text . "\n\nReply with the JSON object.";
	my $thinking = &subs::ai_role_thinking_effective('help_assistant');
	# The router picks one id from a short list; a stalled provider must not hold
	# the spoken turn before the real model even starts.
	my $router_opt = { json => 1, connect_timeout => 5, inactivity_timeout => 8, request_timeout => 12 };
	my ($out) = $fallback && $fallback ne $primary
		? &subs::evaluation_model_call_with_fallback($primary, $fallback, $system, $user, $thinking, 'help_assistant', $router_opt)
		: &subs::evaluation_model_call_role('help_assistant', $system, $user, $thinking, $router_opt);
	my $r = eval { &subs::json_from_model($out) } || {};
	my $id = $r->{'id'} // '';
	$id = &help::key($id) if length $id;
	return { ok => 0, router => $r } unless length $id && help::get($id);
	return &voice_funnel_scope_for($id, {
		why => 'router', confidence => ($r->{'confidence'} // ''),
	});
}

# ---- switch ---------------------------------------------------------------

# The funnel is on unless the house turns it off. One synced setting is enough:
# a machine can go back to the old unscoped prompt without a code change.
sub voice_funnel_enabled {
	my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'voice_funnel', device => 'all' }) };
	return 0 if defined $v && $v =~ /^(?:off|0|no|false)$/i;
	return 1;
}

# ---- history / visit resolver ---------------------------------------------

# The words that frame a question about the person's own records. They are
# stripped before the rest of the sentence is looked up, so "when did I last
# see Alex Morgan" names the person, not the tense.
my %voice_funnel_history_strip = map { $_ => 1 } qw(
	hey jawn please tell me when whens what whats which how long many
	time times did was were is are am be been being do does done have has had
	i we you me my our us your last first next previous latest
	see saw seen visit visited visiting visits stay stayed staying
	go went going at to with from the a an that this
	it there about of in on for
);

# A question with no named thing ("when is the next appointment") is left to the
# model: it is a real question, but it is not answerable from one app's rows.
my %voice_funnel_history_generic = map { $_ => 1 } qw(
	appointment appointments event events meeting meetings
	record records entry entries thing things stuff something
);

# "When did I last message Casey" names a person, but it is a mail question, not
# an appointment-history one. Leave it to the Guide rather than answer from the
# wrong table.
my %voice_funnel_history_not = map { $_ => 1 } qw(
	message messaged messaging call called calling email emailed emailing
	text texted texting mail mailed mailing send sent sending
);

sub _voice_funnel_when($ts) {
	my $when = localtime($ts / 1000)->strftime('%A %B %d, %Y at %I:%M%p');
	$when =~ s/\b0(\d):/$1:/;
	$when =~ s/(\d)([AP]M)\b/$1 $2/;
	return $when;
}

sub _voice_funnel_duration($ms) {
	my $seconds = int(abs($ms) / 1000);
	my $minutes = int($seconds / 60);
	my $rest = $seconds % 60;
	my @part;
	push @part, $minutes . ($minutes == 1 ? ' minute' : ' minutes') if $minutes;
	push @part, $rest . ($rest == 1 ? ' second' : ' seconds') if $rest || !$minutes;
	return join ' ', @part;
}

# Answer a "when did I last see <name>", "how long was my last visit to
# <place>", "how many times have I been to <place>" question from the same
# appointments the Guide's find reads - without a model. It is deliberately
# conservative: the entity is resolved by name (the same resolver the Guide
# uses), never by searching record text for it. An ambiguous name asks which
# one was meant; an entity that does not resolve returns undef so an unsure
# question still reaches the Guide.
sub voice_funnel_history_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	# A history question carries a tense or a visit/see verb, and a question word.
	# "how many times did I message Casey" is a mail question, not a history one.
	return undef if grep { $voice_funnel_history_not{$_} } split /\s+/, $low;
	my $has_tense = $low =~ /\b(?:last|first|next|previous|latest)\b/ ? 1 : 0;
	my $has_verb = $low =~ /\b(?:see|saw|seen|visit(?:ed|ing|s)?|stay(?:ed|ing|s)?|been|go|went|going|at)\b/ ? 1 : 0;
	return undef unless $has_tense || $has_verb;
	return undef unless $low =~ /\bwhen(?:'s|s)?\b|\bwhat\s+time\b|how\s+(?:long|many)/;
	# Weather has its own fast resolver; never steal its turn.
	return undef if $low =~ /\bweather\b|\bforecast\b|\brain\b|\bsnow\b|\btemperature\b|\bwind\b/;
	my $which = $low =~ /how\s+long|\blasted\b|\bstay(?:ed|ing|s)?\b/ ? 'duration'
		: $low =~ /how\s+many/ ? 'count'
		: $low =~ /\bfirst\b/ ? 'first'
		: $low =~ /\bnext\b/ ? 'next'
		: 'last';
	# A visit asks where the person was; a person question asks when they were
	# seen. The verbs decide which record type carries the moment.
	my $is_visit = $low =~ /\bvisit(?:ed|ing|s)?\b|\bstay(?:ed|ing|s)?\b|\bbeen\s+to\b|\b(?:go|went|going)\b|\bat\b/ ? 1 : 0;
	$is_visit = 1 if $which eq 'duration';
	# The entity: drop the question frame and the verbs, then require something.
	my $flat = $low;
	$flat =~ s/['\x{2019}]//g;
	$flat =~ s/[^\p{L}\p{N}]+/ /g;
	my @token = grep {
		length($_) > 1
			&& !$voice_funnel_history_strip{$_}
			&& !$voice_funnel_history_generic{$_}
	} split /\s+/, $flat;
	my $entity = join ' ', @token;
	$entity =~ s/^\s+|\s+$//g;
	return undef unless length $entity;
	my $device = $meta->{'chip_id'};
	# Resolve the named thing itself: a "see" question names a person, while a
	# visit may name a place construct or a person, so it asks with no kind
	# filter. A name is not found by searching appointment notes for its words.
	my $kind = $is_visit ? '' : 'person';
	my $r = eval { &subs::guide_resolve_target($entity, kind => $kind) } || {};
	$r = {} unless ref $r eq 'HASH';
	if (!$r->{'ok'} && ($r->{'reason'} || '') eq 'ambiguous') {
		my $cands = ref $r->{'candidates'} eq 'ARRAY' ? $r->{'candidates'} : [];
		my $ask = eval { &subs::guide_ask_candidates($entity, $cands) };
		my $speech = ref $ask eq 'HASH' && defined $ask->{'text'} && !ref $ask->{'text'} && length $ask->{'text'}
			? $ask->{'text'}
			: 'Which one did you mean?';
		return {
			handled => 1, kind => 'history', speech => $speech,
			which => $which,
			candidates => (ref $ask eq 'HASH' && ref $ask->{'candidates'} eq 'ARRAY')
				? $ask->{'candidates'} : $cands,
		};
	}
	return undef unless $r->{'ok'} && ref $r->{'target'} eq 'HASH';
	my $app = $r->{'target'}->{'app'} // '';
	return undef unless defined $app && length $app;
	my $visible = eval { &Manager::help_app_visible($app, $device) };
	return undef unless $visible;
	my $raw = eval { &subs::db_raw(
		'select uuid, app, type, timestamp, duration, notes from appointments where app = ? order by cast(timestamp as integer) asc',
		$app) };
	return undef unless ref $raw eq 'ARRAY';
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	my @rows = grep {
		defined $_->{'timestamp'} && $_->{'timestamp'} =~ /^\d+$/
			&& !( (eval { &subs::appointment_private_now($_) } || 0) && !$private_open )
	} @{ $raw };
	return undef unless @rows;
	$_->{'ts'} = 0 + $_->{'timestamp'} for @rows;
	@rows = sort { $a->{'ts'} <=> $b->{'ts'} } @rows;
	my $now = &subs::rightNow();
	my $label = eval { &subs::format_name($app) };
	$label = $entity unless defined $label && length $label;
	# A visit prefers the stop rows (the completed visits); a person question
	# reads both moments. If the preferred kind never appears, all rows answer.
	my %prefer = map { $_ => 1 } ($is_visit ? ('stop') : ('start', 'stop'));
	my @set = grep { $prefer{ lc($_->{'type'} // '') } } @rows;
	@set = @rows unless @set;
	my $result = sub {
		my ($speech) = @_;
		return {
			handled => 1, kind => 'history', speech => $speech,
			app => $app, which => $which,
		};
	};
	if ($which eq 'count') {
		# A visit is counted by its stop rows; an app with only pictures or
		# starts cannot say how many times the person was there.
		my @counted = $is_visit
			? grep { lc($_->{'type'} // '') eq 'stop' } @rows
			: @set;
		my $n = scalar @counted;
		return undef unless $n;
		return $result->('You have ' . ($is_visit ? 'been to ' . $label : 'seen ' . $label)
			. ' ' . $n . ($n == 1 ? ' time.' : ' times.'));
	}
	if ($which eq 'next') {
		# A future start at a place is a next visit just as a future stop is.
		my @nextset = grep { lc($_->{'type'} // '') =~ /^(?:start|stop)$/ } @rows;
		@nextset = @set unless @nextset;
		my ($next) = grep { $_->{'ts'} > $now } @nextset;
		return undef unless $next;
		my $when = &_voice_funnel_when($next->{'ts'});
		return $result->($is_visit
			? 'Your next visit to ' . $label . ' is on ' . $when . '.'
			: 'You next see ' . $label . ' on ' . $when . '.');
	}
	if ($which eq 'first') {
		my $first = $set[0];
		return undef unless $first;
		my $when = &_voice_funnel_when($first->{'ts'});
		return $result->($is_visit
			? 'You first visited ' . $label . ' on ' . $when . '.'
			: 'You first saw ' . $label . ' on ' . $when . '.');
	}
	# "duration" reads every row: an open start is the latest visit, and its
	# length must not be invented.
	if ($which eq 'duration') {
		my @past = grep {
			my $row = $_;
			$row->{'ts'} <= $now
				&& (($row->{'type'} // '') eq 'start' || ($row->{'type'} // '') eq 'stop')
		} @rows;
		my $last = $past[-1];
		return undef unless $last;
		my $type = lc($last->{'type'} // '');
		my $when = &_voice_funnel_when($last->{'ts'});
		if ($type eq 'start') {
			return $result->('Your last visit to ' . $label . ' is still open, since ' . $when . '.');
		}
		my $duration = $last->{'duration'};
		return undef unless defined $duration && $duration =~ /^-?\d+$/ && $duration != 0;
		return $result->('Your last visit to ' . $label . ' lasted '
			. &_voice_funnel_duration($duration) . ', on ' . $when . '.');
	}
	# An open start is where the person is now; an older stop is not their last
	# visit. Check the presence rows before the preferred set reports a past stop.
	my @presence = grep { $_->{'ts'} <= $now && lc($_->{'type'} // '') =~ /^(?:start|stop)$/ } @rows;
	my $latest = $presence[-1];
	# A start alone can be a meeting logged only at its start, or a forgotten
	# session. Only a start from the last twelve hours is "now"; an older one is
	# read as the last time, which is the safer answer.
	if ($latest && lc($latest->{'type'} // '') eq 'start'
		&& ($now - $latest->{'ts'}) <= 12 * 60 * 60 * 1000) {
		my $since = &_voice_funnel_when($latest->{'ts'});
		return $result->($is_visit
			? 'You are at ' . $label . ' now, since ' . $since . '.'
			: 'You are with ' . $label . ' now, since ' . $since . '.');
	}
	my @past = grep { $_->{'ts'} <= $now } @set;
	my $last = $past[-1];
	return undef unless $last;
	my $when = &_voice_funnel_when($last->{'ts'});
	if ($is_visit) {
		my $duration = '';
		if (lc($last->{'type'} // '') eq 'stop'
			&& defined $last->{'duration'} && $last->{'duration'} =~ /^-?\d+$/
			&& $last->{'duration'} != 0) {
			$duration = &_voice_funnel_duration($last->{'duration'});
		}
		return $result->('You were last at ' . $label . ' on ' . $when
			. ($duration ? ', for ' . $duration : '') . '.');
	}
	return $result->('You last saw ' . $label . ' on ' . $when . '.');
}

# The raw birthday a person's own panel or the house's birthday list keeps, so
# "how old" can tell a date with a year from one without. saved_birthday_ms
# resolves either shape to a moment, filling in the current year when none was
# recorded; the raw text is what says whether an age may be calculated.
sub _voice_funnel_birthday_text($app, $label) {
	my $own = eval { &subs::setting_grabber({ app => &subs::unformat_name($app), setting => 'birthday' }) };
	return $own if defined $own && $own =~ /\S/;
	my $all = eval { &subs::saved_birthdays() } || {};
	return '' unless ref $all eq 'HASH' && scalar keys %{$all};
	my @want;
	foreach my $name ( $app, $label ) {
		next unless defined $name && length $name;
		my $k = lc $name;
		$k =~ s/['\x{2019}]//g;
		$k =~ s/_/ /g;
		$k =~ s/\s+/ /g;
		$k =~ s/^\s+|\s+$//g;
		push @want, $k if length $k;
	}
	foreach my $k ( @want ) {
		return $all->{$k} if defined $all->{$k};
	}
	# A name whose words all sit inside the other's, as saved_birthday_ms does:
	# "Lincoln" finds "Abraham Lincoln".
	foreach my $k ( @want ) {
		my %q = map { $_ => 1 } split ' ', $k;
		foreach my $key ( sort keys %{$all} ) {
			my %kw = map { $_ => 1 } split ' ', $key;
			my ($all_in, $all_out) = (1, 1);
			$all_in = 0 foreach grep { !$kw{$_} } keys %q;
			$all_out = 0 foreach grep { !$q{$_} } keys %kw;
			return $all->{$key} if $all_in || $all_out;
		}
	}
	return '';
}

# The year a written birthday names, or undef when it names only a month and
# day. A lone four-figure number is a year; so is a slash date's trailing year.
sub _voice_funnel_birthday_year($text) {
	return undef unless defined $text && length $text;
	if ($text =~ /(?:^|[^\d-])(-?\d{1,4})-(\d{1,2})-(\d{1,2})(?![\d-])/) { return $1 + 0; }
	if ($text =~ /\b\d{1,2}\/\d{1,2}\/(\d{2,4})\b/) {
		my $y = $1 + 0;
		return $y < 100 ? ($y < 69 ? 2000 + $y : 1900 + $y) : $y;
	}
	if ($text =~ /\b(\d{4})\b/) { return $1 + 0; }
	return undef;
}

# Answer a "who is <name>", "what's <name>'s phone/email", "how do I know
# <name>", "how old is <name>" or "when is <name>'s birthday" question from
# the person's own records, without a model. It claims only those shapes:
# "when did I last see <name>" belongs to voice_funnel_history_answer, and an
# ambiguous or tied name returns undef so the Guide can ask which person was
# meant.
sub voice_funnel_person_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	my ($name, $field);
	if ($low =~ /\bhow\s+old\s+(?:is|was|are)\s+(.+?)\s*[?.!]*$/) {
		($name, $field) = ($1, 'age');
	}
	elsif ($low =~ /\bwhat\s+age\s+(?:is|was)\s+(.+?)\s*[?.!]*$/) {
		($name, $field) = ($1, 'age');
	}
	elsif ($low =~ /\bwhat(?:['\x{2019}]s|s|\s+is)\s+(.+?)[\x27\x{2019}]s\s+age\b/) {
		($name, $field) = ($1, 'age');
	}
	elsif ($low =~ /\bwhen\s+(?:was|were)\s+(.+?)\s+born\b/) {
		($name, $field) = ($1, 'born');
	}
	elsif ($low =~ /\bwhen(?:['\x{2019}]s|s|\s+is|\s+was)\s+(.+?)[\x27\x{2019}]s\s+birthday\b/) {
		($name, $field) = ($1, 'birthday');
	}
	elsif ($low =~ /\bhow\s+do\s+(?:i|we|you)\s+know\s+(.+?)\s*[?.!]*$/) {
		($name, $field) = ($1, 'relationship');
	}
	elsif ($low =~ /\bwhat(?:['\x{2019}]s|s|\s+is)\s+(?:my|our)\s+relationship\s+(?:to|with)\s+(.+?)\s*[?.!]*$/) {
		($name, $field) = ($1, 'relationship');
	}
	elsif ($low =~ /\bwhat(?:['\x{2019}]s|s|\s+is|\s+are)\s+(.+?)[\x27\x{2019}]s\s+(phone(?:\s+number)?|mobile|cell(?:ular)?|number|e-?mail(?:\s+address)?|mail)\b/) {
		$name = $1;
		$field = $2 =~ /mail/ ? 'email' : 'phone';
	}
	elsif ($low =~ /\bwho(?:['\x{2019}]s|\s+(?:is|was|are))\s+(.+?)\s*[?.!]*$/) {
		($name, $field) = ($1, 'who');
	}
	else {
		return undef;
	}
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/\s+(?:now|today)\s*$//;
	return undef unless length $name;
	my $resolved = eval { &subs::guide_resolve_target($name, kind => 'person') } || {};
	return undef unless ref $resolved eq 'HASH' && $resolved->{'ok'}
		&& ref $resolved->{'target'} eq 'HASH';
	my $target = $resolved->{'target'};
	my $app = $target->{'app'} // '';
	return undef unless length $app;
	# A hidden or private person is not readable here; the Guide keeps its turn.
	my $device = $meta->{'chip_id'};
	my $visible = eval { &Manager::help_app_visible($app, $device) };
	return undef unless $visible;
	my $label = ($target->{'name'} // '') ne '' ? $target->{'name'} : eval { &subs::format_name($app) };
	$label = $app unless defined $label && length $label;
	my $result = sub {
		my ($speech) = @_;
		return { handled => 1, kind => 'person', app => $app, speech => $speech };
	};
	# The primary line the house keeps for the person; a line with no primary
	# marker falls back to the first it holds.
	my $primary_line = sub {
		my ($kind) = @_;
		my $lines = eval { &subs::contact_lines($kind, $app) } || {};
		my $list = $lines->{$app} || [];
		my ($line) = grep { ($_->{'primary'} // 0) } @{$list};
		$line ||= $list->[0];
		return $line ? ($line->{'value'} // '') : '';
	};
	if ($field eq 'phone' || $field eq 'email') {
		my $value = $primary_line->($field);
		return undef unless length $value;
		return $result->($label . "'s " . $field . ' is ' . $value . '.');
	}
	if ($field eq 'relationship') {
		my $rel = eval { &subs::person_relationship_value($app) } || '';
		return undef unless length $rel;
		return $result->('That is you.') if $rel eq 'self';
		my $word = lc(eval { &subs::relationship_label($rel) } || $rel);
		my $article = $word =~ /^[aeiou]/ ? 'an' : 'a';
		return $result->('You know ' . $label . ' as ' . $article . ' ' . $word . '.');
	}
	if ($field eq 'birthday') {
		my $birth = eval { &subs::saved_birthday_ms($app) };
		return undef unless defined $birth && $birth =~ /^-?\d+$/;
		my $when = localtime($birth / 1000)->strftime('%B %d');
		$when =~ s/\b0(\d)/$1/;
		return $result->($label . "'s birthday is " . $when . '.');
	}
	if ($field eq 'age' || $field eq 'born') {
		my $birth = eval { &subs::saved_birthday_ms($app) };
		return undef unless defined $birth && $birth =~ /^-?\d+$/;
		my $raw = &_voice_funnel_birthday_text($app, $label);
		my $year = &_voice_funnel_birthday_year($raw);
		# Whole years are counted on the person's calendar, the same house zone
		# the day bounds use, then the worker's zone is put back.
		my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
		my $t = localtime(int($birth / 1000));
		my $date = $t->strftime('%B %d');
		$date =~ s/\b0(\d)/$1/;
		my $full = $t->strftime('%B %d, %Y');
		my $age;
		if (defined $year) {
			my $now = localtime(int(&subs::rightNow() / 1000));
			$age = $now->year - $t->year;
			$age-- if $now->mon < $t->mon || ($now->mon == $t->mon && $now->mday < $t->mday);
		}
		$restore_zone->() if ref $restore_zone eq 'CODE';
		if (!defined $year) {
			return $result->($label . ($field eq 'born'
				? ' was born on ' . $date . ', but the year is not recorded.'
				: "'s birthday is " . $date . ', but the year is not recorded.'));
		}
		return undef unless $age >= 0 && $age <= 150;
		my $years = $age . ($age == 1 ? ' year' : ' years');
		return $result->($label . ($field eq 'born'
			? ' was born on ' . $full . ' and is ' . $years . ' old.'
			: ' is ' . $years . ' old.'));
	}
	# "who is <name>" gives what the house holds at a glance: the relationship,
	# then the saved contact lines and birthday. Nothing known is left to the Guide.
	my @sentence;
	my $rel = eval { &subs::person_relationship_value($app) } || '';
	if ($rel eq 'self') {
		push @sentence, $label . ' is you.';
	}
	elsif (length $rel) {
		my $word = lc(eval { &subs::relationship_label($rel) } || $rel);
		my $article = $word =~ /^[aeiou]/ ? 'an' : 'a';
		push @sentence, $label . ' is ' . $article . ' ' . $word . '.';
	}
	my $phone = $primary_line->('phone');
	push @sentence, 'Phone ' . $phone . '.' if length $phone;
	my $email = $primary_line->('email');
	push @sentence, 'Email ' . $email . '.' if length $email;
	my $birth = eval { &subs::saved_birthday_ms($app) };
	if (defined $birth && $birth =~ /^-?\d+$/) {
		my $when = localtime($birth / 1000)->strftime('%B %d');
		$when =~ s/\b0(\d)/$1/;
		push @sentence, 'Birthday ' . $when . '.';
	}
	return undef unless @sentence;
	return $result->(join ' ', @sentence);
}

# ---- place resolver --------------------------------------------------------

# The places the house has measured: an app with a home plate is a place a
# person can be at. A fix on the continent track names the app that was running,
# so restricting to these apps keeps a walk or the current-position track out
# of "where did I go".
sub _voice_funnel_place_apps {
	my $rows = eval {
		&subs::db_query("select app from settings where setting = 'home_plate' and app is not null and app != ''")->hashes;
	} || [];
	return { map { $_->{'app'} => 1 } grep { defined $_->{'app'} && length $_->{'app'} } @{$rows} };
}

# A spoken distance, in the words a person uses: metres up close, kilometres
# farther out. help_where hands back kilometres with three decimals.
sub _voice_funnel_km($km) {
	$km = 0 + (defined $km ? $km : 0);
	my $metres = $km * 1000;
	return int($metres / 10 + 0.5) * 10 . ' metres' if $metres < 1000;
	return sprintf('%.1f km', $km);
}

# "A", "A and B", "A, B and C".
sub _voice_funnel_list {
	my @items = grep { defined $_ && length $_ } @_;
	return '' unless @items;
	return $items[0] if @items == 1;
	my $last = pop @items;
	return join(', ', @items) . ' and ' . $last;
}

# "Where am I" is the newest fix, named by the nearest measured place. A
# hidden place is not named here, exactly as help_app_visible keeps a hidden app
# out of the history answer; the Guide keeps the turn instead.
sub _voice_funnel_place_here($device) {
	my $r = eval { &Manager::help_where(&subs::rightNow()) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'found'}
		&& defined $r->{'place'} && length $r->{'place'};
	my $app = &subs::unformat_name($r->{'place'});
	my $visible = eval { &Manager::help_app_visible($app, $device) } || 0;
	return undef unless $visible;
	my $speech = 'You are at ' . $r->{'place'};
	$speech .= ', about ' . &_voice_funnel_km($r->{'place_km'}) . ' away'
		if defined $r->{'place_km'} && $r->{'place_km'} =~ /^-?\d+(?:\.\d+)?$/;
	return { handled => 1, kind => 'place', speech => $speech . '.' };
}

# "Where did I go today" reads the fixes in one period, collapses an app's
# near-coincident fixes into one place, and lists the distinct measured places.
sub _voice_funnel_place_day($period, $device) {
	my $now = &subs::rightNow();
	my $unit = ($period eq 'this week' || $period eq 'last week') ? 'week' : 'day';
	my $anchor = $period eq 'yesterday' ? $now - 86400000
		: $period eq 'last week' ? $now - 7 * 86400000
		: $now;
	my ($begin, $end) = &subs::period_bounds($unit, $anchor);
	return undef unless defined $begin && defined $end;
	my $rows = eval {
		&subs::db_query(
			"select app, latitude, longitude, timestamp from continent where cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? and latitude is not null and latitude != '' order by cast(timestamp as integer) desc limit 400",
			$begin, $end)->hashes;
	} || [];
	return undef unless @{$rows};
	my $place = &_voice_funnel_place_apps();
	my @fix = grep {
		$place->{ $_->{'app'} // '' }
			&& (eval { &Manager::help_app_visible($_->{'app'}, $device) } || 0)
	} @{$rows};
	return undef unless @fix;
	my $collapsed = eval { &subs::travel_collapse_places(\@fix, 50) } || [];
	my (%seen, @names);
	foreach my $row ( @{$collapsed} ) {
		my $name = &subs::format_name($row->{'app'});
		next unless length $name;
		next if $seen{$name}++;
		push @names, $name;
	}
	return undef unless @names;
	my $label = $period eq 'this week' ? 'This week'
		: $period eq 'last week' ? 'Last week'
		: ucfirst($period);
	my @shown = @names > 6 ? @names[0 .. 5] : @names;
	my $more = @names > 6 ? ' and ' . (scalar(@names) - 6) . ' more' : '';
	return {
		handled => 1, kind => 'place',
		speech => $label . ' you went to ' . &_voice_funnel_list(@shown) . $more . '.',
	};
}

# "Which place do I visit most" counts the past stop appointments per measured
# place, with the same visibility and private-row gates the history resolver
# reads. A tie has no single answer, so it is left to the Guide.
sub _voice_funnel_place_most($device) {
	my $place = &_voice_funnel_place_apps();
	return undef unless %{$place};
	my $now = &subs::rightNow();
	my $rows = eval {
		&subs::db_query(
			'select uuid, app, type, timestamp, duration, notes from appointments where type = ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer) desc',
			'stop', $now)->hashes;
	} || [];
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	my %count;
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless length $app && $place->{$app};
		my $visible = eval { &Manager::help_app_visible($app, $device) } || 0;
		next unless $visible;
		next if (eval { &subs::appointment_private_now($row) } || 0) && !$private_open;
		$count{$app}++;
	}
	my @ranked = sort { $count{$b} <=> $count{$a} || $a cmp $b } keys %count;
	return undef unless @ranked;
	my $top = $ranked[0];
	return undef if @ranked > 1 && $count{$top} == $count{ $ranked[1] };
	my $name = &subs::format_name($top);
	return undef unless length $name;
	my $n = $count{$top};
	return {
		handled => 1, kind => 'place',
		speech => 'You visit ' . $name . ' most, with ' . $n . ($n == 1 ? ' visit.' : ' visits.'),
	};
}

# Answer a place question from the recorded fixes and the measured places. It
# claims only its own shapes: a named place, a time ("where was I at 3pm") and a
# tied count are left to the Guide.
sub voice_funnel_place_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	my $device = $meta->{'chip_id'};
	if ($low =~ /\b(?:which|what)\s+place\b/ && $low =~ /\bmost\b/) {
		return &_voice_funnel_place_most($device);
	}
	if ($low =~ /\bwhere\s+(?:am|are)\s+(?:i|we)\b/) {
		return &_voice_funnel_place_here($device);
	}
	return undef unless $low =~ /\bwhere\b/
		&& $low =~ /\b(?:go|went|gone|going|been|visited?|visiting|travel(?:led|ed|ing)?|stayed?|staying)\b/;
	my $period = $low =~ /\bthis\s+week\b/ ? 'this week'
		: $low =~ /\blast\s+week\b/ ? 'last week'
		: $low =~ /\byesterday\b/ ? 'yesterday'
		: $low =~ /\btoday\b/ ? 'today'
		: '';
	return undef unless length $period;
	return &_voice_funnel_place_day($period, $device);
}

# ---- notes and tasks -------------------------------------------------------

# A note is a row in its own table, not an appointment. A tombstoned row is still
# the row (a peer must see it), but the app never shows it again, so a spoken
# read must not read it either.
sub _voice_funnel_note_marker {
	my $marker = eval { &subs::notes_delete_marker() };
	return (defined $marker && length $marker) ? $marker : 'deleting';
}

# A note as a person hears it: the words, not the markup, on one line, cut at a
# word boundary. A note longer than this keeps its opening; the whole text is on
# the note's own screen when they open it.
sub _voice_funnel_note_text($text) {
	$text = '' unless defined $text;
	$text =~ s/<[^>]*>/ /g;
	$text =~ s/&nbsp;/ /g;
	$text =~ s/&amp;/&/g;
	$text =~ s/&lt;/</g;
	$text =~ s/&gt;/>/g;
	$text =~ s/&quot;/"/g;
	$text =~ s/&#39;/'/g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return '' unless length $text;
	return $text if length($text) <= 280;
	my @kept;
	my $chars = 0;
	foreach my $word ( split / /, $text ) {
		my $add = @kept ? 1 + length($word) : length($word);
		last if $chars + $add > 280;
		push @kept, $word;
		$chars += $add;
	}
	return join ' ', @kept;
}

# The local day or week a period names, in the same bounds the place resolver
# reads. An unknown period has no bounds, so its caller keeps the turn.
sub _voice_funnel_period_bounds($period, $now) {
	return () unless defined $period && length $period;
	my $unit = $period eq 'this week' ? 'week' : 'day';
	my $anchor = $period eq 'yesterday' ? $now - 86400000 : $now;
	my ($begin, $end) = &subs::period_bounds($unit, $anchor);
	return (defined $begin && defined $end) ? ($begin, $end) : ();
}

# A topic's matching words. "the" and the possessive articles are not the note's
# subject, and a one-letter token is noise; the rest must each appear whole.
my %VF_NOTE_TOPIC_STOP = map { $_ => 1 } qw(the a an my our that this these those of);
sub _voice_funnel_note_tokens($words) {
	$words = '' unless defined $words;
	my $flat = lc $words;
	$flat =~ s/['\x{2019}]//g;
	$flat =~ s/[^\p{L}\p{N}]+/ /g;
	return grep { length($_) > 1 && !$VF_NOTE_TOPIC_STOP{$_} } split /\s+/, $flat;
}

sub _voice_funnel_note_matches($text, @token) {
	$text = lc(defined $text ? $text : '');
	foreach my $word (@token) {
		my $re = quotemeta($word);
		return 0 unless $text =~ /(?<![\p{L}\p{N}])$re(?![\p{L}\p{N}])/;
	}
	return 1;
}

# Answer a note question from the rows the Notes app lists - newest first, the
# tombstoned rows excluded, the app's own visibility honoured - without a model.
# It claims only the note shapes; a request that does not resolve returns undef
# so the Guide keeps its turn.
sub voice_funnel_note_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	my ($topic, $period, $last);
	if ($low =~ /\bwhat\s+do\s+(?:my|our)\s+notes\s+say\s+about\s+(.+?)\s*[?.!]*$/) {
		$topic = $1;
	}
	elsif ($low =~ /\b(?:what|which)\s+did\s+(?:i|we)\s+(?:note|write|wrote)\s+(?:down\s+)?about\s+(.+?)\s*[?.!]*$/) {
		$topic = $1;
	}
	elsif ($low =~ /\b(?:read|show|tell)\s+(?:me\s+)?(?:my|our)\s+(?:last|latest|newest)\s+note\b/) {
		$last = 1;
	}
	elsif ($low =~ /\bread\s+(?:me\s+)?(?:my|our)\s+notes?\b/) {
		$last = 1;
	}
	elsif ($low =~ /\bwhat\s+was\s+(?:my|our)\s+(?:last|latest|newest)\s+note\b/) {
		$last = 1;
	}
	elsif ($low =~ /\b(?:what|which)\s+did\s+(?:i|we)\s+(?:note|write|wrote)\s+(?:down\s+)?(today|yesterday|this\s+week)\b/) {
		$period = $1;
		$last = 1;
	}
	else {
		return undef;
	}
	# "what did i note about the roof yesterday" - the period belongs to the
	# question, not to the topic.
	if (defined $topic && $topic =~ s/\s+(today|yesterday|this\s+week)\s*$//) {
		$period = $1;
	}
	if (defined $period) {
		$period =~ s/\s+/ /g;
		$period =~ s/^\s+|\s+$//g;
	}
	if (defined $topic) {
		$topic =~ s/^\s+|\s+$//g;
	}
	return undef unless $last || (defined $topic && length $topic);
	my $device = $meta->{'chip_id'};
	my $marker = &_voice_funnel_note_marker();
	my $rows = eval { &subs::db_query(
		"select uuid, text, timestamp, app from notes where coalesce(text, '') != '' and coalesce(ost, '') != ? order by cast(timestamp as integer) desc limit 300",
		$marker)->hashes } || [];
	my $now = &subs::rightNow();
	my ($begin, $end);
	if (defined $period && length $period) {
		($begin, $end) = &_voice_funnel_period_bounds($period, $now);
		return undef unless defined $begin;
	}
	my @token = defined $topic ? &_voice_funnel_note_tokens($topic) : ();
	return undef if defined $topic && !@token;
	my @match;
	foreach my $row ( @{$rows} ) {
		# A row belongs to the app it was written under; a real note names
		# Notes. A hidden app's note is not read, exactly as the lookup is.
		my $row_app = ($row->{'app'} // '') ne '' ? $row->{'app'} : 'notes';
		next unless eval { &Manager::help_app_visible($row_app, $device) };
		my $ts = ($row->{'timestamp'} // 0) + 0;
		next if defined $begin && ($ts < $begin || $ts >= $end);
		next if @token && !&_voice_funnel_note_matches($row->{'text'}, @token);
		my $say = &_voice_funnel_note_text($row->{'text'});
		next unless length $say;
		push @match, { text => $say, ts => $ts };
		last unless defined $topic;
	}
	return undef unless @match;
	my $newest = $match[0];
	my $from = defined $period && length $period ? (' from ' . $period) : '';
	my $speech;
	if (defined $topic) {
		my $n = scalar @match;
		$speech = $n == 1
			? 'Your note about ' . $topic . $from . ' says: ' . $newest->{'text'}
			: 'You have ' . $n . ' notes about ' . $topic . $from . '. The newest says: ' . $newest->{'text'};
	}
	else {
		$speech = 'Your last note' . $from . ' says: ' . $newest->{'text'};
	}
	$speech .= '.' unless $speech =~ /[.!?]\s*$/;
	return { handled => 1, kind => 'note', speech => $speech };
}

# A task is an item in an app's `tasks` setting. The setting is the only place
# the app keeps them, and task_grabber reads it the same way; the expiry scan is
# what makes "expired" mean the same here as in the app's Open filter.
sub _voice_funnel_task_list($app) {
	return [] unless defined $app && length $app;
	my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'tasks' }) };
	return [] unless defined $raw && length $raw;
	my $tasks = eval { decode_json($raw) };
	return [] unless ref $tasks eq 'ARRAY';
	my @keep = grep {
		ref $_ eq 'HASH' && (($_->{'uuid'} // '') ne '') && (($_->{'task'} // '') ne '')
	} @{$tasks};
	return [] unless @keep;
	eval { &subs::task_expiry_scan($app, \@keep) };
	return \@keep;
}

# The app names whose task lists exist. It is the same scan task_checker makes:
# one `tasks` row per app, not a hardcoded list. Visibility is the caller's job,
# because an unreadable list is not an empty one.
sub _voice_funnel_task_apps {
	my $rows = eval {
		&subs::db_query("select app from settings where setting = 'tasks' and value is not null and app is not null and app != ''")->hashes;
	} || [];
	my (%seen, @apps);
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless length $app;
		next if $seen{$app}++;
		push @apps, $app;
	}
	return @apps;
}

# A named task list. The app's own key is tried first, then the Guide's name
# lookup; a list that cannot be settled on one app is left to the Guide rather
# than guessed.
sub _voice_funnel_task_app_from_words($words, $device) {
	$words = '' unless defined $words;
	$words =~ s/^\s+|\s+$//g;
	return undef unless length $words;
	my $key = eval { &subs::unformat_name($words) } // '';
	if (length $key) {
		my $list = &_voice_funnel_task_list($key);
		if (@{$list}) {
			my $visible = eval { &Manager::help_app_visible($key, $device) };
			return $visible ? $key : undef;
		}
	}
	my $found = eval { &Manager::help_search($words, $device) } || {};
	my @cand;
	foreach my $entry ( @{ $found->{'apps'} || [] } ) {
		my $app = $entry->{'app'} // '';
		next unless length $app;
		next unless eval { &Manager::help_app_visible($app, $device) };
		my $list = &_voice_funnel_task_list($app);
		push @cand, $app if @{$list};
	}
	return @cand == 1 ? $cand[0] : undef;
}

# The app's own Open rule: a task is open when it is not ticked done, or when its
# renewal has elapsed again; an expired task is not open. This is the same
# derivation task_grabber makes before its Open filter runs.
sub _voice_funnel_task_open($t, $now) {
	return 0 if $t->{'expired'};
	my $completed = lc($t->{'completed'} // '');
	return 0 if $completed eq 'expired';
	return 1 unless $completed eq 'on';
	my $renew = ($t->{'renew_freq'} // 0) + 0;
	my $last = ($t->{'last_completed'} // 0) + 0;
	return 1 if $renew > 0 && &subs::task_renewal_anchor($last, $now) + $renew < $now;
	return 0;
}

# A task's own renewal moment, on the local day the person is living in.
sub _voice_funnel_task_due_today($t, $now, $begin, $end) {
	my $renew = ($t->{'renew_freq'} // 0) + 0;
	return 0 unless $renew > 0;
	my $last = ($t->{'last_completed'} // 0) + 0;
	my $due = &subs::task_renewal_anchor($last, $now) + $renew;
	return ($due >= $begin && $due < $end) ? 1 : 0;
}

# Answer "what are my open tasks" and "what's due today" from the task lists
# themselves. The rule is the app's: open is what its Open filter shows, and due
# is the task's own renewal falling on today's local day. A named app scopes the
# answer; no name reads every list the person can see.
sub voice_funnel_task_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	my ($mode, $app_words);
	if ($low =~ /\bexpired\s+tasks?\b/
		|| $low =~ /\btasks?\b.*\b(?:expired|let\s+slide|stopped\s+doing)\b/
		|| $low =~ /\blet\s+slide\b|\b(?:what|which)\s+have\s+(?:i|we)\s+stopped\s+doing\b/) {
		$mode = 'expired';
	}
	elsif ($low =~ /\bnext\s+task\b|\bnext\s+thing\s+on\s+my\s+list\b|\btask\b.*\bdue\s+next\b/) {
		$mode = 'next';
	}
	elsif ($low =~ /\bwhat(?:'s|s|\s+is)\s+due\b/
		|| $low =~ /\b(?:what|which)\s+tasks?\s+are\s+due\b/) {
		return undef if $low =~ /\b(?:tomorrow|next\s+week|next\s+month|this\s+month|monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b/;
		$mode = 'due';
	}
	elsif ($low =~ /\b(?:what|which|list|show|read|tell\s+me)\b.*\bopen\s+tasks?\b/
		|| $low =~ /\b(?:what|which)\s+tasks?\s+(?:do\s+i\s+have|are)\b.*\bopen\b/) {
		$mode = 'open';
	}
	else {
		return undef;
	}
	# "the next thing on my list" names no app; a list named after one still
	# scopes the open, due and expired reads.
	$app_words = $1 if $mode ne 'next' && $low =~ /\b(?:for|in|on)\s+(.+?)\s*[?.!]*$/;
	my $device = $meta->{'chip_id'};
	my $app;
	if (defined $app_words && length $app_words) {
		$app = &_voice_funnel_task_app_from_words($app_words, $device);
		return undef unless defined $app;
	}
	my @apps = defined $app ? ($app) : &_voice_funnel_task_apps();
	my @visible = grep { eval { &Manager::help_app_visible($_, $device) } } @apps;
	# Every list is hidden: the house has an answer, but this turn may not read
	# it, so the Guide keeps the turn rather than saying "no tasks" wrongly.
	return undef if @apps && !@visible;
	# With no task list at all the house has nothing to read; leave the turn
	# rather than claim its routine is empty.
	return undef if $mode eq 'expired' && !@apps;
	my $now = &subs::rightNow();
	my ($begin, $end) = &subs::period_bounds('day', $now);
	return undef unless defined $begin && defined $end;
	my (@name, @due);
	foreach my $list_app (@visible) {
		my $list = &_voice_funnel_task_list($list_app);
		foreach my $t ( @{$list} ) {
			if ($mode eq 'open') {
				next unless &_voice_funnel_task_open($t, $now);
			}
			elsif ($mode eq 'expired') {
				my $completed = lc($t->{'completed'} // '');
				next unless $t->{'expired'} || $completed eq 'expired';
			}
			elsif ($mode eq 'next') {
				# The next renewal is a date whether or not the task's own Open rule
				# has fired yet; an expired or switched-off task has none.
				next if $t->{'expired'};
				my $state = lc($t->{'completed'} // '');
				next if $state eq 'expired' || $state eq 'off';
				my $renew = ($t->{'renew_freq'} // 0) + 0;
				my $last = ($t->{'last_completed'} // 0) + 0;
				next unless $renew > 0 && $last > 0;
				# A renewal already behind us is not the next one: step by whole
				# intervals to the first renewal still ahead, so an overdue task
				# keeps its next date instead of vanishing from the answer.
				my $due = &subs::task_renewal_anchor($last, $now) + $renew;
				$due += (int(($now - $due) / $renew) + 1) * $renew if $due < $now;
				next unless $due >= $now;
				my $name = eval { &subs::format_name($t->{'task'}) } // '';
				$name = $t->{'task'} unless length $name;
				push @due, { name => $name, due => $due } if length $name;
				next;
			}
			else {
				next unless &_voice_funnel_task_due_today($t, $now, $begin, $end);
			}
			my $name = eval { &subs::format_name($t->{'task'}) } // '';
			$name = $t->{'task'} unless length $name;
			push @name, $name if length $name;
		}
	}
	# "what's my next task due" is the earliest renewal still ahead, and
	# nothing ahead is a decline rather than an invented date.
	if ($mode eq 'next') {
		return undef unless @due;
		my ($pick) = sort { $a->{'due'} <=> $b->{'due'} } @due;
		my $day = localtime(int($pick->{'due'} / 1000))->strftime('%A, %B %d');
		return {
			handled => 1, kind => 'task',
			speech => 'Your next task is ' . $pick->{'name'} . ', due ' . $day . '.',
		};
	}
	my $label = defined $app ? (eval { &subs::format_name($app) } // '') : '';
	my $n = scalar @name;
	my @shown = $n > 6 ? @name[0 .. 5] : @name;
	my $more = $n > 6 ? ' and ' . ($n - 6) . ' more' : '';
	my $speech;
	if ($mode eq 'expired') {
		unless ($n) {
			$speech = length $label ? $label . ' has no expired tasks.' : 'You have no expired tasks.';
		}
		else {
			$speech = 'You have ' . ($n == 1 ? 'one expired task' : $n . ' expired tasks')
				. (length $label ? ' for ' . $label : '') . ': '
				. &_voice_funnel_list(@shown) . $more . '.';
		}
	}
	elsif ($mode eq 'due') {
		unless ($n) {
			$speech = length $label ? $label . ' has nothing due today.' : 'Nothing is due today.';
		}
		elsif (length $label) {
			$speech = $label . ($n == 1 ? ' has one task due today: ' : ' has ' . $n . ' tasks due today: ')
				. &_voice_funnel_list(@shown) . $more . '.';
		}
		else {
			$speech = ($n == 1 ? 'One task is due today: ' : $n . ' tasks are due today: ')
				. &_voice_funnel_list(@shown) . $more . '.';
		}
	}
	else {
		unless ($n) {
			$speech = length $label ? 'You have no open tasks for ' . $label . '.' : 'You have no open tasks.';
		}
		else {
			$speech = 'You have ' . ($n == 1 ? 'one open task' : $n . ' open tasks')
				. (length $label ? ' for ' . $label : '') . ': '
				. &_voice_funnel_list(@shown) . $more . '.';
		}
	}
	return { handled => 1, kind => 'task', speech => $speech };
}

# ---- inventory and warehouse fast answers -----------------------------------
# Spoken questions about the two record panels the Guide tools read
# (guide_inventory_answer over appointments, guide_warehouse_answer over the
# shelf): "how many hours of programming did I do three weeks ago", "compare
# this week to last week, how many more hours", "how much testing is on
# hand", "what is running low". The parsers below turn such a question into
# the same argument hash those tools take, and decline (undef) the moment
# anything - the app or item, the period, the shape itself - does not settle
# on one reading, so the Guide keeps the turn. The Guide window's own fast
# rule and learned extractors (Guide.pm) reuse these same parsers, so the
# watch and the screen settle the same questions the same way.

sub _voice_funnel_fast_visible {
	my ($app, $device) = @_;
	my $visible = eval { &Manager::help_app_visible($app, $device) };
	return 1 if $@;
	return defined $visible ? ($visible ? 1 : 0) : 1;
}

# A spoken app name to the one visible app it names: the recall resolver
# first (aliases, stems, exactly-one rule), then the plain unformatted key
# when the appointments log holds such an app. Anything else is left to the
# Guide rather than guessed.
sub _voice_funnel_fast_resolve_app {
	my ($words, $device) = @_;
	$words = '' unless defined $words;
	$words =~ s/^\s+|\s+$//g;
	for (1 .. 6) {
		last unless $words =~ s/^(?:how|many|much|long|what|when|where|is|are|was|were|did|do|does|compare|against|its|the|my|our|me|am|i|doing|over|under|left|spent|spend|used|in|on|at|for|of|kinds?|kind)\s+//;
	}
	$words =~ s/\s+(?:did|do|have|has|was|were|is|are|this|last|next|today|yesterday|tomorrow|in|on|at|for|doing|over|under|three|two|four|five|six|seven|eight|nine|ten)\b.*$//s;
	$words =~ s/\s+(?:records?|sessions?|readings?|history|stats|time|hours?|minutes?|steps|weight|quantity|total|events?|movements?|arrivals?|spend|spent|against)\b.*$//s;
	$words =~ s/'s$//;
	$words =~ s/^\s+|\s+$//g;
	$words =~ s/\s+/ /g;
	return undef unless length $words;
	my $resolved = eval { &subs::_recall_resolve_app($words, $device) } // '';
	return $resolved if length $resolved;
	my $key = eval { &subs::unformat_name($words) } // '';
	if (length $key) {
		my $rows = eval {
			&subs::db_query('select 1 as one from appointments where app = ? or model = ? limit 1', $key, $key)->hashes;
		} || [];
		return $key if @{$rows} && _voice_funnel_fast_visible($key, $device);
		# An app known only by its settings (a budget-only app with no
		# appointments yet) still settles on its key.
		my $srows = eval {
			&subs::db_query('select 1 as one from settings where app = ? limit 1', $key)->hashes;
		} || [];
		return $key if @{$srows} && _voice_funnel_fast_visible($key, $device);
	}
	return undef;
}

# A spoken stock item to the one stocked item it names: an exact shelf key
# (unformatted, or as the shelf spells it when spoken), else the recall
# resolver restricted to items actually held.
sub _voice_funnel_fast_resolve_item {
	my ($words, $device) = @_;
	$words = '' unless defined $words;
	$words =~ s/^\s+|\s+$//g;
	for (1 .. 6) {
		last unless $words =~ s/^(?:how|many|much|long|what|when|is|are|was|were|did|do|does|compare|against|its|the|my|our|me|am|i|doing|over|under|left|some|more|kinds?|kind)\s+//;
	}
	$words =~ s/\s+(?:did|do|have|has|was|were|is|are|this|last|next|today|yesterday|tomorrow|in|on|at|for|to|three|two|four|five|six|seven|eight|nine|ten)\b.*$//s;
	$words =~ s/\s+(?:records?|sessions?|readings?|history|stats|time|hours?|minutes?|steps|weight|quantity|total|events?|movements?|arrivals?|still|good|expired)\b.*$//s;
	$words =~ s/'s$//;
	$words =~ s/^\s+|\s+$//g;
	$words =~ s/\s+/ /g;
	return undef unless length $words;
	my $rows = eval {
		&subs::db_query("select distinct item from warehouse where item is not null and item != '' and coalesce(nullif(kind,''),'stock') = 'stock'")->hashes;
	} || [];
	my %held = map { $_->{'item'} => 1 } @{$rows};
	my $key = eval { &subs::unformat_name($words) } // '';
	return $key if length $key && $held{$key};
	foreach my $item (keys %held) {
		my $spoken = eval { &subs::format_name($item) } // '';
		return $item if length $spoken && lc($spoken) eq lc($words);
	}
	my $resolved = eval { &subs::_recall_resolve_app($words, $device) } // '';
	return $resolved if length $resolved && $held{$resolved};
	return $key if length $key && $held{$key} && _voice_funnel_fast_visible($key, $device);
	return undef;
}

# The period words of a question, in the shapes the two structured answers
# already read: a count of periods back ("three weeks ago", "in 2 months",
# "a fortnight ago"), the last-N span ("in the last seven days"), this/last/
# next periods, today/yesterday/tomorrow, and all time. Returns a hashref
# with length/scope/period/count/last_n/all_time as found, or undef.
sub _voice_funnel_fast_period {
	my ($low) = @_;
	my %wordnum = (a => 1, an => 1, one => 1, two => 2, three => 3, four => 4, five => 5,
		six => 6, seven => 7, eight => 8, nine => 9, ten => 10, eleven => 11, twelve => 12);
	my $num = qr/(?:[0-9]+|a|an|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)/;
	my $unit = qr/(minute|hour|day|week|month|year)/;
	my $to_n = sub {
		my ($word) = @_;
		return $word =~ /^[0-9]+$/ ? $word + 0 : $wordnum{$word};
	};
	if ($low =~ /\b(?:in\s+)?(?:the\s+)?last\s+($num)\s+${unit}s?\b/) {
		my ($n_word, $u) = ($1, $2);
		return { length => $u, count => $to_n->($n_word), last_n => 1 };
	}
	if ($low =~ /\b($num)\s+${unit}s?\s+ago\b/) {
		my ($n_word, $u) = ($1, $2);
		my $n = $to_n->($n_word);
		return { length => $u, scope => $n . 'last' };
	}
	if ($low =~ /\b(?:a|an|the)?\s*fortnight\s+ago\b/) {
		return { length => 'week', scope => '2last' };
	}
	if ($low =~ /\bin\s+($num)\s+${unit}s?\b/) {
		my ($n_word, $u) = ($1, $2);
		my $n = $to_n->($n_word);
		return { length => $u, scope => $n . 'next' };
	}
	if ($low =~ /\b(this|last|next)\s+${unit}\b/) {
		my ($which, $u) = ($1, $2);
		return { length => $u, scope => $which, period => $which . ' ' . $u };
	}
	if ($low =~ /\b(today|yesterday|tomorrow)\b/) {
		my $word = $1;
		my $scope = $word eq 'today' ? 'this' : $word eq 'yesterday' ? 'last' : 'next';
		return { length => 'day', scope => $scope, period => $word };
	}
	if ($low =~ /\b(all time|ever)\b/) {
		return { period => 'all time', all_time => 1 };
	}
	return undef;
}

# The named measures an app holds (its app_measures keys), when the question
# speaks one of them by its spoken name.
sub _voice_funnel_inventory_measure {
	my ($app, $low) = @_;
	my $defs = eval { &subs::setting_grabber({ app => $app, setting => 'app_measures' }) };
	my $measures = eval { decode_json($defs // '') } || {};
	my @names = sort { length($b) <=> length($a) } keys %{$measures};
	foreach my $name (@names) {
		my $spoken = lc $name;
		$spoken =~ s/_/ /g;
		return $name if $low =~ /\b\Q$spoken\E\b/;
		return $name if $spoken =~ s/s$// && $low =~ /\b\Q$spoken\E\b/;
	}
	return undef;
}

# Turn an inventory-shaped question into guide_inventory_answer arguments,
# or undef when the shape, the app or the period does not settle. The
# structured answer then does the arithmetic; this parser only reads.
sub _voice_funnel_inventory_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $device = $meta->{'chip_id'} // '';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	# Warehouse shapes belong to the warehouse parser below.
	return undef if $low =~ /\b(?:on hand|in stock|on the shelf|running low|shelf life|restock)\b/;
	return undef if $low =~ /\b(?:should i buy|need to buy|buy more)\b/;
	# Money questions (spend, balances, bills) are the money tool's, unless
	# the question also speaks in hours, records or a measure.
	if ($low =~ /\b(?:spend|spent|spending|paid|pay|money|cash|balance|bills?|owe|owed)\b/
		&& $low !~ /\b(?:hours?|minutes?|time|records?|steps|weight|quantity)\b/) {
		return undef;
	}
	return undef if $low =~ /\b(?:appointments?|calendar)\b/;
	my $trigger = $low =~ /\bhow\s+(?:many|much|long)\b/
		|| $low =~ /\b(?:compare|versus|vs)\b/
		|| $low =~ /\bhow\s+many\s+more\b|\bhow\s+much\s+more\b|\bhow\s+many\s+fewer\b|\bhow\s+much\s+less\b/
		|| $low =~ /\b(?:running|streak|gap|budget|most often|usually|split|trend|rising|falling|events?|readings?|average|longest|shortest)\b/
		|| $low =~ /\bshow (?:me|my)\b/
		|| $low =~ /\bwhat did\b/
		|| $low =~ /\bfirst to last\b/
		|| $low =~ /\bwhat was my\b|\bwhat is my\b/
		|| $low =~ /\bwhen did i (?:first|last)\b|\bwhen is my next\b/;
	return undef unless $trigger;

	# "since <moment>" is a custom lower bound, read by the time machine's own
	# resolver (the interface behind /manager/ago) rather than folded into a
	# calendar bucket. "9pm last night" is put in the day-word-first order the
	# resolver reads, so the whole span is counted instead of just today.
	my $since_from;
	if ($low =~ /\bsince\s+(.+?)\s*[?.!]*$/) {
		my $spoken = $1;
		$spoken =~ s/\s+$//g;
		my $when = lc $spoken;
		$when =~ s/\blast\s+night\b/yesterday/g;
		$when =~ s/^(\d{1,2}(?::\d{2})?\s*(?:am|pm)?|noon|midnight)\s+(yesterday|today|tonight|tomorrow)$/$2 at $1/;
		$when =~ s/\s+/ /g;
		$when =~ s/^\s+|\s+$//g;
		my $now = eval { &subs::rightNow() } || (time * 1000);
		my $ms = eval { &Manager::time_machine_read($when, $now, 1, 1) };
		return undef unless defined $ms && $ms > 0 && $ms < $now;
		$since_from = $ms;
		$low =~ s/\s*\bsince\s+\Q$spoken\E\s*[?.!]*$//i;
		$low =~ s/\s+$//g;
	}
	my $per = _voice_funnel_fast_period($low);

	# The app: worked names first (of programming, spend time on X), then the
	# looser preposition captures; the first that resolves to one visible
	# app with records wins, and none resolving declines the question.
	my @candidates;
	my @patterns = (
		qr/how many (?:more |fewer )?(?:hours|minutes) of (.+?) did i/,
		qr/how much (?:more |less )?time (?:did i spend|have i spent|have i been spending) (?:on |doing |with |working on )?(.+?)(?=\s+(?:this|last|next|today|yesterday|tomorrow)\b|\s*[?.!]*$)/,
		qr/compare (?:my |the )?(.+?) (?:this|last|next|three|two|four|five|six|[0-9]+)\s+(?:week|day|month|year|hour|minute)s?\b/,
		qr/(?:hours|minutes|time|records?|sessions?) (?:of|for|on|doing) (.+?)(?=\s+(?:this|last|next|today|yesterday|tomorrow|three|two|four|five|six|[0-9]+)\b|\s*[?.!]*$)/,
		qr/(?:spent|spending|doing|used) (.+?)(?=\s+(?:this|last|next|today|yesterday|tomorrow|in|three|two|four|five|six|[0-9]+)\b|\s*[?.!]*$)/,
		qr/\b(?:for|on|of|doing|using) (.+?)(?=\s+(?:this|last|next|today|yesterday|tomorrow|three|two|four|five|six|[0-9]+)\s+(?:week|day|month|year|hour|minute)s?\b|\s+(?:today|yesterday|tomorrow)\b|\s*[?.!]*$)/,
		qr/my (.+?) (?:records|history|stats|numbers|trend|streak|session)\b/,
		qr/my (.+?) (?:time|hours|minutes|steps|weight|quantity)\b/,
		qr/my (?:longest|shortest|biggest|smallest|heaviest|lightest|average|last|first|next|recent) (.+?) (?:session|record|reading|one)\b/,
		qr/how much (.+?) time\b/,
		qr/did (.+?) (?:record|do|use|log|spend|have|total)\b/,
		qr/what kinds? of (.+?) events?\b/,
		qr/what readings does (.+?) hold\b/,
		qr/does (.+?) hold\b/,
		qr/is (?:my |the )?(.+?) (?:running|still)\b/,
		qr/(?:record|do|use|log|spend|total) (.+?)(?=\s+(?:this|last|next|today|yesterday|tomorrow|three|two|four|five|six|[0-9]+)\b|\s*[?.!]*$)/,
		qr/^(.+?) (?:records?|sessions?|history|stats|time|events?|readings?)\b/,
	);
	foreach my $pattern (@patterns) {
		push @candidates, $1 if $low =~ $pattern;
	}
	my $app;
	foreach my $candidate (@candidates) {
		$app = _voice_funnel_fast_resolve_app($candidate, $device);
		last if defined $app;
	}
	return undef unless defined $app;

	my $args = { app => $app };

	# The reading: spoken duration first, then a measure the app holds by
	# name, then records, quantity and money totals.
	my $display;
	if ($low =~ /\bhow\s+(?:many|much)\s+(?:more\s+|fewer\s+)?(?:hours|minutes)\b/
		|| $low =~ /\bhow long\b/ || $low =~ /\bhow much time\b/
		|| $low =~ /\bhow (?:much|many)\b.*\btime\b/
		|| $low =~ /\bmy\s+\S+(?:\s+\S+)?\s+time\b/
		|| ($low =~ /\btypical\b/ && $low =~ /\btime\b/)
		|| ($low =~ /\b(?:longest|shortest)\b/ && $low =~ /\bsessions?\b/)
		|| $low =~ /\btime (?:did|have)\b/) {
		$display = 'duration';
	}
	elsif (my $measure = _voice_funnel_inventory_measure($app, $low)) {
		$display = $measure;
	}
	elsif ($low =~ /\b(?:records?|sessions?|workouts?)\b/ || $low =~ /\bhow many\b/) {
		$display = 'occurences';
	}
	elsif ($low =~ /\bquantity\b|\bgrams?\b|\bkilos?\b|\bpounds?\b|\bml\b|\blitres?\b|\bliters?\b/) {
		$display = 'quantity';
	}
	elsif ($low =~ /\btotal\b|\bamount\b|\bcost\b|\bspent\b|\bspend\b/) {
		$display = 'total';
	}
	$args->{'display'} = $display if defined $display;

	# The aggregation word, when one is spoken.
	my $calc;
	if ($low =~ /\baverage\b|\bmean\b|\bon average\b|\bper (?:record|session)\b/) {
		$calc = 'average';
	}
	elsif ($low =~ /\b(?:highest|biggest|largest|heaviest|most)\b/) {
		$calc = 'high';
	}
	elsif ($low =~ /\b(?:lowest|smallest|least|lightest)\b/) {
		$calc = 'low';
	}
	elsif ($low =~ /\bin total\b|\baltogether\b|\ball together\b/) {
		$calc = 'sum';
	}

	# The shape of the answer.
	my $mode;
	if ($low =~ /\bcompare\b|\bversus\b|\bvs\b/
		|| $low =~ /\bhow\s+(?:many|much)\s+(?:more|less|fewer)\b/) {
		$mode = 'compare';
	}
	elsif ($low =~ /\brunning\b|\bstill doing\b|\bcurrently\b/) {
		$mode = 'running';
	}
	elsif ($low =~ /\bfirst to last\b/) {
		$mode = 'span';
	}
	elsif ($low =~ /\bgap\b|\bhow far apart\b|\bapart are\b|\bbetween (?:my )?records\b/) {
		$mode = 'gap';
	}
	elsif ($low =~ /\bstreak\b/) {
		$mode = 'streak';
	}
	elsif ($low =~ /\bhow many (?:days|weeks|months) .*recorded\b|\bon how many (?:days|weeks|months)\b/) {
		$mode = 'active';
	}
	elsif ($low =~ /\bwhich\b.*\bnothing recorded\b|\bnothing recorded\b.*\bwhich\b/) {
		$mode = 'empty';
	}
	elsif ($low =~ /\bwhen did i first\b|\bfirst (?:record|session|entry|one)\b/) {
		$mode = 'first';
	}
	elsif ($low =~ /\bwhen did i last\b|\bmost recent\b/) {
		$mode = 'last';
	}
	elsif ($low =~ /\bwhen is my next\b|\bnext (?:record|session|entry|one)\b/) {
		$mode = 'next';
	}
	elsif ($low =~ /\bwhat kinds of\b.*\bevents?\b|\bevent types?\b/) {
		$mode = 'movements';
	}
	elsif ($low =~ /\bwhat readings\b|\bwhich measures?\b|\bwhat does\b.*\b(?:track|measure|hold)\b/) {
		$mode = 'measures';
	}
	elsif ($low =~ /\bagainst (?:its|the) budget\b|\bbudget for\b/) {
		$mode = 'budget';
	}
	elsif ($low =~ /\b(?:longest|shortest)\b/
		|| (($calc || '') =~ /^(?:high|low)$/ && $low =~ /\b(?:ever|reading|session)\b/)) {
		$mode = 'extreme';
		$calc = 'high' if $low =~ /\blongest\b|\bhighest\b|\bbiggest\b|\bheaviest\b/;
		$calc = 'low' if $low =~ /\bshortest\b|\blowest\b|\bsmallest\b|\blightest\b/;
	}
	elsif ($low =~ /\bmost often\b|\busually\b/) {
		$mode = $low =~ /\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|weekday|day of the week)\b/ ? 'profile_weekday' : 'profile_hour';
	}
	elsif ($low =~ /\bsplit\b|\bshare\b|\bbreakdown\b/) {
		$mode = 'share';
	}
	elsif ($low =~ /\btrend\b|\brising\b|\bfalling\b|\bgoing (?:up|down)\b|\bincreasing\b|\bdecreasing\b/) {
		$mode = 'trend';
	}
	elsif ($low =~ /\bday by day\b|\bweek by week\b|\bmonth by month\b|\bshow me\b.*\bover the last\b/) {
		$mode = 'series';
	}
	elsif ($low =~ /\bin all\b|\ball together\b|\boverall\b/) {
		$mode = 'summary';
	}
	else {
		$mode = 'statistic';
	}
	$args->{'mode'} = $mode;
	$args->{'calc'} = $calc if defined $calc;
	$args->{'calc'} = 'average' if $mode eq 'gap' && !defined $calc;

	# The window: a last-N span is a total (or a per-period average when the
	# question asks per-period), a series/trend counts its periods, and
	# every other period phrase rides through as the structured words.
	if ($per) {
		if ($per->{'last_n'}) {
			$args->{'length'} = $per->{'length'};
			$args->{'count'} = $per->{'count'};
			if ($mode eq 'statistic') {
				$args->{'scope'} = ($low =~ /\bper\s+(?:week|day|month|year|hour|minute)\b.*\baverage\b|\baverage\b.*\bper\s+(?:week|day|month|year|hour|minute)\b|\bon average\b/)
					? 'average' : 'total';
			}
		}
		elsif ($per->{'all_time'}) {
			$args->{'period'} = 'all time';
		}
		else {
			$args->{'length'} = $per->{'length'} if $per->{'length'};
			$args->{'scope'} = $per->{'scope'} if $per->{'scope'};
			$args->{'period'} = $per->{'period'} if $mode eq 'statistic' && $per->{'period'};
		}
	}

	# "day by day" (and its siblings) name the series length themselves,
	# whatever the trailing period phrase says.
	if (($mode eq 'series' || $mode eq 'trend') && $low =~ /\b(minute|hour|day|week|month|year) by (?:minute|hour|day|week|month|year)\b/) {
		$args->{'length'} = $1;
		delete $args->{'scope'};
		delete $args->{'period'};
	}

	# One event type, when the question narrows to it.
	if ($low =~ /\bonly (?:the )?(starts?|stops?|records?)\b/ || $low =~ /\b(starts|stops) only\b/) {
		my $movement = $1;
		$movement =~ s/s$//;
		$args->{'movement'} = $movement;
	}

	$args->{'from'} = $since_from if defined $since_from;
	return $args;
}

sub voice_funnel_inventory_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_inventory_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_inventory_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'inventory', app => $params->{'app'}, mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a warehouse-shaped question into guide_warehouse_answer arguments, or
# undef when the shape, item, vendor or target does not settle.
sub _voice_funnel_warehouse_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $device = $meta->{'chip_id'} // '';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	# A money question ("how much money do I have left") stays the money
	# tool's unless it speaks shelf words of its own.
	if ($low =~ /\b(?:money|cash|available|runway)\b/
		&& $low !~ /\b(?:on hand|in stock|on the shelf|running low|restock|arrived|anchored|shelf life)\b/) {
		return undef;
	}
	# Duration questions are the inventory panel's, however they end.
	return undef if $low =~ /\bhow\s+(?:many|much)\b.*\b(?:hours|minutes|time)\b/ && $low !~ /\b(?:on hand|in stock|shelf|stock|arrived|purchases?)\b/;
	# The IDE panel's open tabs and file counts are the ide lane's, not a
	# shelf search ("how many files are open in the IDE?" was being read
	# as a level lookup).
	return undef if $low =~ /\bide\b|\beditor\b|\btree\b|\bunfolded\b|\bopen\s+tabs?\b|\btabs?\s+(?:are\s+)?open\b/;
	# A live balance ("the balance of my koho account") is the money tool's;
	# the warehouse accounts are only the anchored snapshots, so only an
	# anchored balance question is the shelf's.
	return undef if $low =~ /\bbalance\b/ && $low !~ /\banchored\b/;
	my $trigger = $low =~ /\bon hand\b|\bin stock\b|\bon the shelf\b|\bshelf\b|\brunning low\b|\blow on\b|\bstock\b|\brestock\b/
		|| $low =~ /\bwhat arrived\b|\barrivals?\b|\bcame in\b/
		|| $low =~ /\bpurchases?\b|\bbought\b|\bspent at\b|\bbuying at\b|\bbuy at\b/
		|| $low =~ /\baccount balances?\b|\banchored\b/
		|| $low =~ /\bwhere\b.*\b(?:kept|stored)\b|\bwhich places\b|\bwhat places\b/
		|| $low =~ /\bshelf life\b|\bexpired\b|\bpast (?:its|their) (?:shelf )?date\b|\bstill (?:good|fresh|in date)\b/
		|| $low =~ /\bmovements?\b|\bwhat moved\b|\brecent movements\b|\bwhen did\b.*\bmove\b/
		|| $low =~ /\bhistory\b|\bhow long will\b.*\blast\b|\bdays left\b/
		|| $low =~ /\bshould i buy\b|\bhow much\b.*\bbuy\b|\bneed to buy\b|\bhow much\b.*\bleft\b/
		|| $low =~ /\bhow\s+(?:much|many)\b.*\bin the\b/
		|| $low =~ /\bwhat is running low\b|\bis anything\b.*\blow\b/;
	return undef unless $trigger;

	# The item, when the question names one: spoken shapes first, then the
	# looser preposition captures; the first that resolves to a held item
	# wins. Levels/accounts/places/low need no item.
	my @candidates;
	my @patterns = (
		qr/how (?:much|many) (.+?) (?:is )?(?:on hand|in stock|left|do i have|have i got|should i buy)/,
		qr/how long will (?:the |my )?(.+?) (?:last|take)/,
		qr/(?:running low on|low on|out of) (.+?)(?:\s*[?.!]*$)/,
		qr/history of (.+?)(?:\s*[?.!]*$)/,
		qr/when did (.+?) (?:last|first)\b/,
		qr/shelf life of (.+?)(?:\s*[?.!]*$)/,
		qr/(?:is|does|has) (?:the |my )?(.+?) (?:still|expired|past|have)\b/,
		qr/(?:should i buy|buy more|restock|need more) (?:of |some )?(?:more )?(.+?)(?:\s+to\b|\s*[?.!]*$)/,
		qr/(?:for|of) (?:the |my )?(.+?)(?=\s+(?:in stock|on hand|left|last|first|today|this|to reach)\b|\s*[?.!]*$)/,
		qr/how (?:much|many) (.+?)(?:\s+(?:is|in|at|on)\b|\s*[?.!]*$)/,
		qr/^(.+?) (?:on hand|in stock|left|history)\b/,
		qr/what is (.+?) history\b/,
	);
	foreach my $pattern (@patterns) {
		push @candidates, $1 if $low =~ $pattern;
	}
	my $item;
	foreach my $candidate (@candidates) {
		$item = _voice_funnel_fast_resolve_item($candidate, $device);
		last if defined $item;
	}

	# The mode, from the shape of the question.
	my $mode;
	if ($low =~ /\brunning low\b|\blow on\b|\brunning out\b|\balmost out\b|\bis anything\b.*\blow\b|\bwhat.*running low\b/) {
		$mode = 'low';
	}
	elsif ($low =~ /\b(?:bought|spent|buying|buy|purchases?)\b.*\bat\b/ || $low =~ /\bpurchases?\b/) {
		$mode = 'purchases';
	}
	elsif ($low =~ /\baccount balances?\b|\banchored\b/) {
		$mode = 'accounts';
	}
	elsif ($low =~ /\bwhere\b.*\b(?:kept|stored)\b|\bwhich places\b|\bwhat places\b|\bplaces\b.*\bstock\b/) {
		$mode = 'places';
	}
	elsif ($low =~ /\bshelf life\b|\bexpired\b|\bpast (?:its|their) (?:shelf )?date\b|\bstill (?:good|fresh|in date)\b/) {
		$mode = 'expiry';
	}
	elsif ($low =~ /\bwhat arrived\b|\barrivals?\b|\bcame in\b/) {
		$mode = 'arrivals';
	}
	elsif ($low =~ /\bmovements?\b|\bwhat moved\b|\brecent\b.*\bmove/) {
		$mode = 'moves';
	}
	elsif ($low =~ /\bhistory\b|\bwhen did\b.*\b(?:move|arrive|stock)\b|\btook in\b|\bgiven out\b/) {
		$mode = 'history';
	}
	elsif ($low =~ /\bshould i buy\b|\bhow much\b.*\bbuy\b|\bneed to buy\b|\brestock\b|\bto reach\b|\bget to\b/) {
		$mode = 'restock';
	}
	elsif ($low =~ /\bhow long will\b.*\blast\b|\bdays left\b|\bhow many days\b.*\bleft\b/) {
		$mode = 'days';
	}
	elsif (!defined $item) {
		# An on-hand-shaped question whose item does not settle declines
		# here rather than silently becoming a shelf listing.
		return undef if $low =~ /\bhow\s+(?:much|many)\b.*\b(?:on hand|in stock|left)\b/;
		$mode = 'levels';
	}
	else {
		$mode = 'on_hand';
	}

	my $args = { mode => $mode };
	$args->{'item'} = $item if defined $item;

	# Modes that read one named item decline without one, so a guess is
	# never spoken as the shelf's figure.
	if ($mode =~ /^(?:on_hand|days|restock|history)$/ && !defined $item) {
		return undef;
	}
	if ($mode eq 'expiry' && !defined $item && $low =~ /\b(?:the|my)\s+\S+\s+(?:still|expired|past)\b/) {
		return undef;
	}

	# The place, when the shelf holds one by that spoken name.
	if ($low !~ /\b(?:on the shelf|in stock|on hand)\b/ || defined $item) {
		my $places = eval {
			&subs::db_query("select distinct place from warehouse where place is not null and place != ''")->hashes;
		} || [];
		my @spoken_places = sort { length($b) <=> length($a) } map { $_->{'place'} } @{$places};
		foreach my $place (@spoken_places) {
			my $spoken = eval { &subs::format_name($place) } // $place;
			if ($low =~ /\b\Q\L$spoken\E\b/) {
				$args->{'place'} = $place;
				last;
			}
		}
		if (!$args->{'place'} && $mode eq 'on_hand' && $low =~ /\bin the ([a-z][a-z ]*?)(?:\s*[?.!]*$)/) {
			my $place_words = $1;
			$args->{'place'} = eval { &subs::unformat_name($place_words) } || $place_words;
		}
	}

	# The vendor and period of a purchase, the restock target, the levels
	# threshold and the movement count, each when spoken.
	if ($mode eq 'purchases') {
		my $vendor;
		$vendor = $1 if $low =~ /\b(?:spent|bought|buying|buy|purchases?)(?:\s+\w+){0,4}?\s+at\s+(.+?)(?=\s+(?:this|last|today|yesterday|in)\b|\s*[?.!]*$)/;
		$vendor = $1 if !defined $vendor && $low =~ /\bat\s+(.+?)(?=\s+(?:this month|last month|this week|last week|today|yesterday|this year|last year)\b|\s*[?.!]*$)/;
		return undef unless defined $vendor;
		$vendor =~ s/^(?:the|a|an)\s+//;
		$vendor =~ s/^\s+|\s+$//g;
		return undef unless length $vendor;
		$args->{'vendor'} = $vendor;
	}
	if ($mode eq 'restock') {
		my $target;
		$target = $1 if $low =~ /\b(?:to reach|get(?:ting)? to|have at least|reach|up to)\s+([0-9]+(?:\.[0-9]+)?)/;
		return undef unless defined $target;
		$args->{'target'} = $target;
	}
	if ($mode eq 'levels') {
		if ($low =~ /\b(?:below|under|less than|fewer than)\s+([0-9]+(?:\.[0-9]+)?)/) {
			$args->{'under'} = $1;
		}
		elsif (!defined $item && @candidates) {
			$args->{'search'} = $candidates[0];
		}
	}
	if ($mode eq 'moves' && $low =~ /\b(?:last|recent)\s+([0-9]+)\b|\b([0-9]+)\s+movements?\b/) {
		$args->{'count'} = $1 // $2;
	}
	my $per = _voice_funnel_fast_period($low);
	if ($per && ($mode eq 'purchases' || $mode eq 'arrivals')) {
		if ($per->{'period'}) {
			$args->{'period'} = $per->{'period'};
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
			$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^(?:this|last|next)$/) {
			$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
		}
	}

	return $args;
}

sub voice_funnel_warehouse_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_warehouse_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_warehouse_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'warehouse', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a budget-shaped question into guide_budget_answer arguments, or undef
# when the shape, the app or the period does not settle. A live balance is
# the money tool's question and declines here (only anchored balances are
# the warehouse's, and only a budget word - or an on-track question about an
# app that has budgets set - opens this parser).
sub _voice_funnel_budget_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $device = $meta->{'chip_id'} // '';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	return undef if $low =~ /\bbalance\b/ && $low !~ /\banchored\b/;
	my $has_budget_word = $low =~ /\bbudget\b/ ? 1 : 0;
	my $on_track = $low =~ /\bon track\b|\bon pace\b/ ? 1 : 0;
	my $soft_trigger = $low =~ /\bgoal\b|\btypical\b|\bautocalc\b/ || $low =~ /\bhow far\b.*\b(?:level|limit|target)\b/;
	return undef unless $has_budget_word || $on_track || $soft_trigger;

	# The app: the words before "budget" first (cleaned of the question's
	# own scaffolding by the resolver), then the looser captures.
	my @candidates;
	my @patterns = (
		qr/(.+?) budget\b/,
		qr/how much time has (.+?) used\b/,
		qr/did (.+?) (?:spend|record|do|use|total)\b/,
		qr/(.+?) against (?:its|the) goal\b/,
		qr/(.+?) goal\b/,
		qr/typical (.+?) (?:time|records?|steps|weight|quantity|total)\b/,
		qr/(?:far is|far was) (.+?) from\b/,
		qr/(.+?) from (?:its|the) (?:level|limit|target)\b/,
		qr/budget for (.+?)(?=\s+(?:this|last|next|today|yesterday|tomorrow)\b|\s*[?.!]*$)/,
		qr/(?:on track|on pace) for (.+?)(?:\s+budget\b|\s*[?.!]*$)/,
		qr/am i (?:on track|on pace) (?:for )?(.+?)(?:\s*[?.!]*$)/,
		qr/(?:against|under|over) (?:its|the) budget.*\bfor (.+?)(?:\s*[?.!]*$)/,
	);
	foreach my $pattern (@patterns) {
		push @candidates, $1 if $low =~ $pattern;
	}
	my $app;
	foreach my $candidate (@candidates) {
		$app = _voice_funnel_fast_resolve_app($candidate, $device);
		last if defined $app;
	}
	return undef unless defined $app;

	my $entries_raw = eval { &subs::setting_grabber({ app => $app, setting => 'budget' }) } // '';
	my $has_budgets = ($entries_raw // '') =~ /\S/ ? 1 : 0;
	# An on-track question with no budget word only settles on an app that
	# actually has budgets (or goals) set.
	if (!$has_budget_word) {
		my $goals_raw = eval { &subs::setting_grabber({ app => $app, setting => 'goals' }) } // '';
		return undef unless $has_budgets || (($goals_raw // '') =~ /\S/);
	}

	my $args = { app => $app };

	# The shape of the answer.
	my $mode;
	if (($low =~ /\bwhat budgets?\b|\bwhich budgets?\b|\bbudget entries\b|\bset budgets?\b/
		|| $low =~ /\bwhat\b.*\bbudget\b/)
		&& $low !~ /\bleft\b|\bover\b|\bunder\b|\bpace\b|\bon track\b|\bdoing\b|\bagainst\b|\bspend\b|\bspent\b|\bused\b/) {
		$mode = 'budgets';
	}
	elsif ($low =~ /\bgoal\b/) {
		$mode = 'goal';
	}
	elsif ($low =~ /\btypical\b|\bautocalc\b/) {
		$mode = 'autocalc';
	}
	elsif ($low =~ /\bcompare\b|\bversus\b|\bvs\b/ || $low =~ /\bhow many more\b|\bhow much more\b/) {
		$mode = 'compare';
	}
	elsif ($low =~ /\bby scope\b|\beach scope\b|\bscope by scope\b/) {
		$mode = 'scopes';
	}
	elsif ($low =~ /\bpace\b|\bon track\b|\bdue by now\b|\bbehind pace\b|\bahead of pace\b/) {
		$mode = 'pace';
	}
	elsif ($low =~ /\bleft\b|\bremaining\b|\bover\b.*\bbudget\b|\bunder\b.*\bbudget\b|\bhow far over\b|\bhow far under\b/) {
		$mode = 'remaining';
	}
	elsif ($low =~ /\bhow far\b.*\b(?:level|limit|target)\b|\bfrom its (?:level|limit)\b|\bagainst (?:its|the) (?:level|limit)\b/) {
		$mode = 'target';
	}
	else {
		$mode = 'status';
	}
	$args->{'mode'} = $mode;

	# The reading: spoken duration first, then a measure the app holds by
	# name, then records, quantity and money totals.
	my $display;
	if ($low =~ /\bhow (?:many|much)\s+(?:more\s+)?(?:hours|minutes)\b/
		|| $low =~ /\bhow long\b/ || $low =~ /\bhow much time\b/
		|| $low =~ /\bhow (?:much|many)\b.*\btime\b/
		|| ($low =~ /\btypical\b/ && $low =~ /\btime\b/)
		|| $low =~ /\btime\b.*\bbudget\b/) {
		$display = 'duration';
	}
	elsif (my $measure = _voice_funnel_inventory_measure($app, $low)) {
		$display = $measure;
	}
	elsif ($low =~ /\brecords?\b|\bhow many\b/) {
		$display = 'occurences';
	}
	elsif ($low =~ /\bquantity\b|\bgrams?\b|\bkilos?\b|\bpounds?\b|\bml\b/) {
		$display = 'quantity';
	}
	elsif ($low =~ /\btotal\b|\bmoney\b|\bspent\b|\bspend\b|\bcost\b|\$/) {
		$display = 'total';
	}
	$args->{'display'} = $display if defined $display;

	# The window, in the structured words the budget answer reads.
	my $per = _voice_funnel_fast_period($low);
	if ($per) {
		if ($per->{'last_n'}) {
			$args->{'length'} = $per->{'length'};
			$args->{'count'} = $per->{'count'};
			$args->{'scope'} = $low =~ /\bper\s+(?:week|day|month|year|hour|minute)\b.*\baverage\b|\bon average\b/ ? 'average' : 'total';
		}
		elsif ($per->{'all_time'}) {
			$args->{'period'} = 'all time';
		}
		else {
			$args->{'length'} = $per->{'length'} if $per->{'length'};
			$args->{'scope'} = $per->{'scope'} if $per->{'scope'};
			$args->{'period'} = $per->{'period'} if $mode eq 'status' && $per->{'period'};
		}
	}

	return $args;
}

sub voice_funnel_budget_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_budget_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_budget_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'budget', app => $params->{'app'}, mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an accounting-shaped question into guide_accounting_answer
# arguments, or undef when the shape does not settle. The gaps the money
# tool leaves are this parser's territory - statement lines, breakdowns,
# income, refunds, transfers, averages, compares, open bills and their
# schedule, payments made, receivables - while a plain balance, available
# or spend total stays the money tool's (its Guide rule runs ahead of this
# parser there, and the watch keeps the model turn for it), and a budget
# question stays the budget parser's above.
sub _voice_funnel_accounting_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	# A ledger write ("i had a transaction about 24h ago, income for a
	# tablet...") is the ledger plan's, never this read parser's.
	return undef if eval { &help::ledger_write_intent($text) };
	return undef if $low =~ /\bbalance\b/ && $low !~ /\banchored\b/ && $low !~ /\btrial balance\b/;
	return undef if $low =~ /\bbudget\b/ && $low !~ /\b(?:statement|breakdown|payable|bills?|schedule|invoices?|receivables?)\b/;
	if ($low =~ /\b(?:available|runway|net worth)\b/
		&& $low !~ /\b(?:statement|breakdown|income|refund|transfer|payable|bills?|schedule|invoices?|receivables?|payments?)\b/) {
		return undef;
	}
	my $last_shape = $low =~ /\b(?:last|latest|recent|most\s+recent)\s+(?:transactions?|purchases?|expenses?|payments?)\b/
		&& $low =~ /\b(?:last|latest|recent|most\s+recent)\s+(?:transaction|purchase|expense|payment)\s+(?:at|from|to)\b/;
	my $trigger = $low =~ /\bstatement\b|\bbreakdown\b|\bincome\b|\brefund|\btransfer/
		|| $low =~ /\bbills?\b.*\b(?:due|owed|owe|unpaid|open)\b|\bwhat do i owe\b|\bpayables?\b/
		|| $low =~ /\bschedule\b|\bnext bill\b|\bwhen\b.*\bdue\b|\bupcoming bills?\b/
		|| $low =~ /\bpayments?\b.*\b(?:made|to|did i make)\b|\bpaid\b.*\bthis\s+(?:month|week)\b/
		|| $low =~ /\breceivables?\b|\bwho owes me\b|\b owed to me\b|\bopen invoices?\b|\bunpaid invoices?\b/
		|| $low =~ /\btrial balance\b/
		|| $low =~ /\baverage\b.*\b(?:spend|spent|spending|income|paid)\b|\b(?:spend|spent|spending)\b.*\baverage\b|\bper day\b.*\baverage\b/
		|| $low =~ /\bcompare\b.*\b(?:spend|spent|spending|income|money)\b/
		|| $low =~ /\bby (?:vendor|account|category|project|item)\b/
		|| $low =~ /\btransactions?\b.*\b(?:transactions|statement|lines)\b/
		|| $low =~ /\bshow\b.*\btransactions?\b/ || $low =~ /\btransactions?\b.*\bfor\b/
		|| $last_shape
		|| $low =~ /\bbiggest\b.*\bexpenses?\b|\blargest\b.*\bexpenses?\b/
		|| $low =~ /\bearned\b|\bget paid\b|\bmoney in\b/;
	return undef unless $trigger;

	my $args = {};

	# The shape of the answer.
	my $mode;
	if ($last_shape) {
		$mode = 'statement';
	}
	elsif ($low =~ /\btrial balance\b/) {
		$mode = 'trial';
	}
	elsif ($low =~ /\breceivables?\b|\bwho owes me\b|\b owed to me\b|\binvoices?\b/) {
		$mode = 'receivables';
	}
	elsif ($low =~ /\bschedule\b|\bnext bill\b|\bwhen\b.*\bdue\b|\bupcoming bills?\b|\bcoming due\b/) {
		$mode = 'schedule';
	}
	elsif ($low =~ /\bbills?\b.*\b(?:due|owed|owe|unpaid|open)\b|\bwhat do i owe\b|\bpayables?\b|\bopen bills?\b/) {
		$mode = 'bills';
	}
	elsif ($low =~ /\bbiggest\b.*\bexpenses?\b|\blargest\b.*\bexpenses?\b/) {
		$mode = 'biggest';
	}
	elsif ($low =~ /\bcompare\b/) {
		$mode = 'compare';
	}
	elsif ($low =~ /\baverage\b|\bper day\b|\bper week\b|\beach day\b/) {
		$mode = 'average';
	}
	elsif ($low =~ /\bbreakdown\b|\bby (?:vendor|account|category|project|item|movement)\b|\btop vendors?\b/) {
		$mode = 'breakdown';
	}
	elsif ($low =~ /\brefund/) {
		$mode = 'refunds';
	}
	elsif ($low =~ /\btransfer|moved between/) {
		$mode = 'transfers';
	}
	elsif ($low =~ /\bincome\b|\bearned\b|\bget paid\b|\bmoney in\b|\bpaid me\b/) {
		$mode = 'income';
	}
	elsif ($low =~ /\bpayments?\b|\bpaid\b/) {
		$mode = 'payments';
	}
	else {
		$mode = 'statement';
	}
	$args->{'mode'} = $mode;

	# The grouping for a breakdown, in the tool's own words.
	if ($mode eq 'breakdown') {
		my $group = 'vendor';
		$group = 'account' if $low =~ /\bby account\b/;
		$group = 'app' if $low =~ /\bby (?:category|app)\b/;
		$group = 'project' if $low =~ /\bby project\b/;
		$group = 'item' if $low =~ /\bby item\b/;
		$group = 'movement' if $low =~ /\bby movement\b/;
		$args->{'group'} = $group;
	}

	# The movement, when the question names one; the mode implies the rest.
	my $movement;
	$movement = 'income' if $mode eq 'income';
	$movement = 'refund' if $mode eq 'refunds';
	$movement = 'transfer' if $mode eq 'transfers';
	$movement = 'payment' if $mode eq 'payments';
	$movement = 'expense' if $mode eq 'breakdown';
	$movement = 'expense' if $mode eq 'average' && $low =~ /\bspend|\bspent|\bspending|\bexpenses?\b/;
	$movement = 'income' if $mode eq 'average' && $low =~ /\bincome\b/;
	$movement = 'expense' if $mode eq 'compare' && $low =~ /\bspend|\bspent|\bspending|\bexpenses?\b/;
	$movement = 'income' if $mode eq 'compare' && $low =~ /\bincome\b/;
	$movement = 'expense' if $mode eq 'statement' && $low =~ /\bexpenses?\b/;
	$movement = 'income' if $mode eq 'statement' && $low =~ /\bincome\b/;
	$args->{'movement'} = $movement if defined $movement;

	# The account, when the shelf of accounts holds one by that spoken
	# name; a named-but-unknown account declines rather than reading all.
	my $accounts = eval { &subs::_guide_accounting_accounts() } || [];
	foreach my $acct (@{$accounts}) {
		my $spoken = eval { &subs::format_name($acct) } // $acct;
		if ($low =~ /\b\Q\L$spoken\E\b/ || $low =~ /\b\Q\L$acct\E\b/) {
			$args->{'account'} = $acct;
			last;
		}
	}
	if (!$args->{'account'} && $mode =~ /^(?:statement|breakdown|payments|compare|average)$/
		&& $low =~ /\b(?:in|on|from|to) (?:my |the )?([a-z][a-z ]*?)(?: account)?(?:\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/) {
		my $words = $1;
		$words =~ s/^\s+|\s+$//g;
		my $key = eval { &subs::unformat_name($words) } // $words;
		return undef if grep { $_ eq $key } @{$accounts};
	}

	# The vendor, the category app and the project, as spoken.
	my $vendor;
	if ($mode =~ /^(?:statement|payments|income|refunds|schedule|bills|breakdown|compare|average|biggest)$/) {
		my ($v) = $low =~ /\b(?:at|to|from) (?:the )?(.+?)(?=\s+(?:this|last|today|yesterday|in)\b|\s*[?.!]*$)/;
		$vendor = $v if defined $v;
	}
	if (defined $vendor) {
		$vendor =~ s/^(?:the|my|our)\s+//;
		$vendor =~ s/\s*[?.!,;:]+\s*$//;
		$vendor =~ s/^\s+|\s+$//g;
		$args->{'vendor'} = $vendor if length $vendor;
	}
	if ($mode eq 'schedule' && !defined $vendor) {
		$vendor = $1 if $low =~ /\b(?:for|of) (?:the )?(.+?)(?=\s+(?:bill|schedule)\b|\s*[?.!]*$)/;
		if (defined $vendor) {
			$vendor =~ s/^(?:the|my|our)\s+//;
			$vendor =~ s/^\s+|\s+$//g;
			$args->{'vendor'} = $vendor if length $vendor;
		}
	}
	if ($low =~ /\bfor (?:the )?([a-z][a-z ]*?) project\b/) {
		$args->{'project'} = $1;
	}
	elsif ($low =~ /\bproject\s+(?!(?:this|last|next|today|yesterday|tomorrow)\b)([a-z][a-z ]*?)(?:\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/) {
		$args->{'project'} = $1;
	}

	# The window, in the period words the structured answer reads.
	my $per = _voice_funnel_fast_period($low);
	my $explicit_period = $per ? 1 : 0;
	if ($per) {
		if ($per->{'last_n'}) {
			$args->{'period'} = 'the last ' . $per->{'count'} . ' ' . $per->{'length'} . 's';
		}
		elsif ($per->{'all_time'}) {
			$args->{'period'} = 'all time';
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
			$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)next$/) {
			$args->{'period'} = 'in ' . $1 . ' ' . $per->{'length'} . 's';
		}
		elsif ($per->{'period'}) {
			$args->{'period'} = $per->{'period'};
		}
		elsif ($per->{'scope'}) {
			$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
		}
	}

	# A "last transaction at <vendor>" is the newest single row across all
	# time unless a period was spoken; a trailing "?" never joins the vendor.
	if ($last_shape && !$explicit_period && !defined $args->{'period'}) {
		$args->{'period'} = 'all time';
	}

	# How many statement lines were asked for.
	if ($mode eq 'statement' && $low =~ /\b(?:last|latest|recent)\s+([0-9]+)\b|\b([0-9]+)\s+(?:transactions?|lines?)\b/) {
		$args->{'count'} = $1 // $2;
	}
	if ($mode eq 'statement' && $last_shape && !defined $args->{'count'}
		&& $low =~ /\b(?:last|latest|recent|most\s+recent)\s+(?:transaction|purchase|expense|payment)\b/) {
		$args->{'count'} = 1;
	}

	return $args;
}

sub voice_funnel_accounting_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_accounting_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_accounting_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'accounting', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a market-shaped question into guide_market_answer arguments, or
# undef when the shape or the named item does not settle. Budget shapes
# stay the budget parser's, accounting shapes the accounting parser's
# above, and duration questions the inventory panel's.
sub _voice_funnel_market_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	return undef if $low =~ /\bbudget\b/;
	return undef if $low =~ /\b(?:statement|breakdown|trial balance|receivables?)\b/;
	return undef if $low =~ /\bbalance\b/ && $low !~ /\banchored\b/;
	if ($low =~ /\bhow\s+(?:many|much)\b.*\b(?:hours|minutes|time)\b/
		&& $low !~ /\blist\b/) {
		return undef;
	}
	my $trigger = $low =~ /\bshopping list\b|\bwish\s*list\b|\bwishlist\b/
		|| $low =~ /\bwhat\b.*\bwant\b.*\b(?:buy|store|shop)\b/
		|| $low =~ /\bneed\b.*\b(?:store|shop|shopping|buy|grocer|list)\b/
		|| $low =~ /\bwhat\s+(?:should|shall|do|does)\s+(?:i|we)\s+(?:buy|get)\b/
		|| $low =~ /\bon my list\b|\bin my cart\b|\bpicked off\b|\bin the cart\b/
		|| $low =~ /\bdue to buy\b|\brunning low\b.*\blist\b|\bbelow keep level\b/
		|| $low =~ /\breceipts?\b|\bbarcode\b|\bcode\s*[0-9]{8,}\b/
		|| $low =~ /\bvendors?\b.*\b(?:shop|store|buy)\b|\bwhich shops\b|\bwhat shops\b/
		|| $low =~ /\bwhich lists\b|\bwhat lists\b|\bnamed lists\b/
		|| $low =~ /\bwhen did i (?:last )?buy\b|\blast bought\b|\bhow many\b.*\blist items\b/
		|| $low =~ /\b(?:my|the)\s+(?:[a-z][a-z ]*?\s+)?list\b/ && $low !~ /\b(?:task|to-?do)\b/
		|| $low =~ /\bneeds\b.*\blist\b/ || $low =~ /\blist\b.*\bneeds\b/;
	return undef unless $trigger;

	my $args = {};
	my $rows = eval { &subs::_guide_market_rows() } || [];

	# The shape of the answer.
	my $mode;
	if ($low =~ /\bbarcode\b|\bcode\s*[0-9]{8,}\b|\bcode is\b/) {
		$mode = 'barcode';
		my $code = $1 if $low =~ /\bcode\s*([0-9]{8,14})\b/;
		$code = $1 if !defined $code && $low =~ /\bbarcode\s*([0-9]{8,14})\b/;
		return undef unless defined $code;
		$args->{'code'} = $code;
	}
	elsif ($low =~ /\breceipts?\b/) {
		$mode = 'receipts';
		if ($low =~ /\bfrom (?:the )?(.+?)(?=\s*[?.!]*$)/) {
			my $vendor = $1;
			$vendor =~ s/\s+(?:receipts?|this|last).*$//;
			$vendor =~ s/^\s+|\s+$//g;
			$args->{'vendor'} = $vendor if length $vendor;
		}
	}
	elsif ($low =~ /\bwhen did i (?:last )?buy\b|\blast bought\b/) {
		$mode = 'purchases';
		my $words;
		$words = $1 if $low =~ /\bwhen did i (?:last )?buy\s+(.+?)(?:\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\blast bought\s+(.+?)(?:\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/;
		return undef unless defined $words && length $words;
		$args->{'item'} = $words;
	}
	elsif ($low =~ /\bin my cart\b|\bpicked off\b|\bin the cart\b/) {
		$mode = 'cart';
	}
	elsif ($low =~ /\bhow many\b.*\b(?:things|items)\b.*\blist\b|\bhow many (?:needs|wants)\b/) {
		$mode = 'counts';
	}
	elsif ($low =~ /\bdue to buy\b|\bbelow keep level\b|\brunning low\b/) {
		$mode = 'due';
	}
	elsif ($low =~ /\bvendors?\b.*\b(?:shop|store|buy)\b|\bwhich shops\b|\bwhat shops\b/) {
		$mode = 'vendors';
	}
	elsif ($low =~ /\bwhich lists\b|\bwhat lists\b|\bnamed lists\b/) {
		$mode = 'lists';
	}
	elsif ($low =~ /\bwish\s*list\b|\bwishlist\b|\bwant\b.*\bbuy\b/) {
		$mode = 'wants';
	}
	elsif ($low =~ /\bneeds?\b/) {
		$mode = 'needs';
	}
	else {
		$mode = 'list';
	}

	# One named item: its words must settle on list rows (exactly, or a
	# unique substring), or the question declines rather than guessing
	# which row was meant.
	if ($mode eq 'list' || $mode eq 'due' || $mode eq 'cart') {
		my $words;
		$words = $1 if $low =~ /\bis (?:the |my\s+|our\s+)?(.+?) (?:on my list|in my cart|due)\b/;
		$words = $1 if !defined $words && $low =~ /\bis (.+?) (?:running low|due to buy)\b/;
		if (defined $words) {
			$words =~ s/^\s+|\s+$//g;
			my @exact = &subs::_guide_market_match($rows, $words);
			my @sub = @exact ? @exact : &subs::_guide_market_match($rows, $words, 1);
			if (@sub == 1) {
				$args->{'item'} = $sub[0]->{'text'};
				$mode = 'item' if $low =~ /\bon my list\b|\bin my cart\b|\bdue\b/;
			}
			elsif ($mode eq 'due') {
				$args->{'search'} = $words;
			}
			else {
				return undef;
			}
		}
	}
	if ($mode eq 'item' && !$args->{'item'}) {
		return undef;
	}
	$args->{'mode'} = $mode;

	# The vendor, when spoken; the named list, when it is not the shopping
	# list itself.
	if ($mode ne 'barcode') {
		my $vendor;
		$vendor = $1 if $low =~ /\bfrom (?:the )?(.+?)(?=\s+(?:list|this|last|today|yesterday)\b|\s*[?.!]*$)/;
		if (defined $vendor) {
			$vendor =~ s/^\s+|\s+$//g;
			$args->{'vendor'} = $vendor if length $vendor && $vendor !~ /^(?:list|store|shop)$/;
		}
		my $list_words;
		if ($low =~ /\bwhat ([a-z][a-z ]*?) list\b/) {
			my $candidate = $1;
			$list_words = $candidate
				if $candidate ne 'shopping' && $candidate ne 'wish'
				&& $candidate !~ /\b(?:is|are|was|were|on|my|the|shopping|wish)\b/
				&& (split /\s+/, $candidate) <= 2;
		}
		if (!defined $list_words && $low =~ /\b(?:my|the) ([a-z][a-z ]*?) list\b/) {
			my $candidate = $1;
			$list_words = $candidate if $candidate ne 'shopping' && $candidate ne 'wish';
		}
		$args->{'list'} = $list_words if defined $list_words && $list_words ne '';
	}

	# The purchase window, when spoken.
	if ($mode eq 'purchases') {
		my $per = _voice_funnel_fast_period($low);
		if ($per) {
			if ($per->{'period'}) {
				$args->{'period'} = $per->{'period'};
			}
			elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
				$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
			}
			elsif ($per->{'scope'}) {
				$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
			}
		}
	}

	return $args;
}

sub voice_funnel_market_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_market_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_market_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'market', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a store-shaped question into guide_store_answer arguments, or undef
# when the shape does not settle. Money, budget and inventory shapes stay
# theirs (balance/budget words decline, and on-hand questions stay the
# warehouse's), shopping-list shapes stay market's above, and till commands
# (ring up, complete the sale) decline here for the daily voice mirror,
# which stages them through the store app actions.
sub _voice_funnel_store_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	return undef if $low =~ /\b(?:budget|balance|statement|trial balance|receivables?)\b/;
	return undef if $low =~ /\bhow\s+(?:many|much)\b.*\b(?:hours|minutes|time)\b/;
	return undef if $low =~ /\bon hand\b|\brunning low\b.*\bshelf\b|\bshopping list\b|\bwish\s*list\b/;
	return undef if $low =~ /^(?:please\s+)?(?:ring|sell|complete|finish|close out|checkout|check out|settle)\b/;
	return undef if $low =~ /\badd\b.+?\b(?:order|till|register)\b/;

	my $args = {};
	my $mode;

	# The period, when spoken, in the shared period words.
	my $per = _voice_funnel_fast_period($low);
	if ($per) {
		if ($per->{'period'}) {
			$args->{'period'} = $per->{'period'};
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
			$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
		}
		elsif ($per->{'scope'}) {
			$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
		}
	}

	if ($low =~ /\bopen orders?\b|\borders?\b.*\b(?:open|till|register|counter)\b|\bon (?:the|my) (?:order|till|register|counter)\b|\bwhat(?:'s| is) on (?:the|my) (?:till|register|order|counter)\b|\bwhere.*\border\b.*\b(?:till|register|counter)\b/) {
		$mode = 'open';
		if ($low =~ /\bfor\s+(.+?)(?:\s*[?.!]*$)/ && $low !~ /\bopen orders?\b/) {
			$args->{'order'} = $1;
		}
	}
	elsif ($low =~ /\bwhich (?:printers?|receipt printers?)\b|\bwhat printers?\b.*\b(?:store|receipt|print|till)\b|\bprinters?\b.*\bdefault\b|\bdefault printer\b/) {
		$mode = 'printers';
	}
	elsif ($low =~ /\bfloor\s*plan\b|\bseats?\b.*\bfloor\b|\bwhich tables?\b.*\bfree\b|\bfree tables?\b|\bwhich seats?\b.*\bfree\b|\bhow many (?:seats|tables)\b/) {
		$mode = 'floor';
	}
	elsif ($low =~ /\bwho(?:'s| is)\b.*\b(?:till|shift|register|working)\b|\bon shift\b|\bwho.*\bworking\b.*\btill\b|\bshift\b.*\b(?:today|open|now)\b|\bwho opened (?:a |the )?till\b/
		|| $low =~ /\b(?:till|drawer)\b.*\bexpected\b|\bdrawer\b.*\bhold\b|\bshift report\b|\bopened_at\b/) {
		$mode = $low =~ /\b(?:expected|drawer|report|float|cash sales)\b/ ? 'shift' : 'shifts';
	}
	elsif ($low =~ /\bquotes?\b/ && $low =~ /\b(?:store|till|register|customer|load|read|show|what|which|latest|newest)\b/) {
		$mode = $low =~ /\bload\b|\bread\b.*\bquote\b|\bquote\s+[a-z0-9-]{4,}\b/ ? 'quote' : 'quotes';
		if ($low =~ /\bfor\s+(.+?)(?:\s*[?.!]*$)/) {
			$args->{'customer'} = $1;
		}
	}
	elsif ($low =~ /\b(?:find|search for|look up|lookup)\b.*\bcustomer\b|\bcustomers?\b.*\b(?:search|find|match|called|named)\b/) {
		$mode = 'customers';
		my $words;
		$words = $1 if $low =~ /\bcustomer\s+(?:called|named)?\s*(.+?)(?:\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\b(?:find|search for|look up)\s+(.+?)(?:\s+customer\b|\s*[?.!]*$)/;
		return undef unless defined $words && length $words;
		$words =~ s/^(?:called|named)\s+//;
		$words =~ s/^\s+|\s+$//g;
		return undef unless length $words;
		$args->{'customer'} = $words;
	}
	elsif ($low =~ /\bcustomer\b/ && $low =~ /\b(?:how much|balance|total|documents|journal|register|ou?es)\b|\bshow me\b.*\bcustomer\b|\bread\b.*\bcustomer\b/) {
		$mode = 'customer';
		my $words;
		$words = $1 if $low =~ /\bcustomer\s+(.+?)(?:\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\b(?:for|of)\s+(.+?)(?:\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\bshow me\s+(.+?)(?:\s*[?.!]*$)/;
		return undef unless defined $words && length $words;
		$words =~ s/^\s+|\s+$//g;
		$words =~ s/\s+(?:customer|register|journal)$//;
		return undef unless length $words;
		$args->{'customer'} = $words;
	}
	elsif ($low =~ /\bwhat did (?:we|the till|the store) sell\b|\bhow much (?:did|has) (?:we|the till|the store) (?:sell|sold)\b|\bhow much (?:has|did) the till (?:made|taken|sold)\b|\bsales today\b|\btill (?:sales|total|takings)\b|\bwhat.*\bsold\b.*\b(?:today|this week|this month|this year|yesterday)\b|\bhow many sales\b|\bstore sales\b|\btodays sales\b|\btoday'?s sales\b/) {
		$mode = 'sales';
	}
	elsif ($low =~ /\b(?:sell|sells|sold|stock)\b.*\b(?:in the store|at the store|store|till)\b|\bprice of\b|\bhow much\b.*\b(?:in the store|at the store|at the till)\b|\bfind\b.*\b(?:in the store|at the store)\b|\bis\b.+\b(?:in the store|in the catalogue|on the register)\b|\bdo (?:we|you) sell\b|\bdo we stock\b|\bwhat (?:do we|does the store) (?:sell|stock)\b|\bcategories\b.*\bstore\b|\bstore categories\b/) {
		$mode = 'find';
		my $words;
		$words = $1 if $low =~ /\bprice of\s+(?:the\s+)?(.+?)(?:\s+(?:in|at)\s+(?:the\s+)?(?:store|till|register)\b|\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\bhow much (?:is|does)\s+(?:the\s+)?(.+?)(?:\s+(?:in|at)\s+(?:the\s+)?(?:store|till|register)\b|\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\b(?:find|look for|search for)\s+(?:the\s+)?(.+?)(?:\s+(?:in|at)\s+(?:the\s+)?(?:store|till|register)\b|\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\bdo (?:we|you) (?:sell|stock)\s+(?:the\s+)?(.+?)(?:\s*[?.!]*$)/;
		$words = $1 if !defined $words && $low =~ /\bis\s+(?:the\s+)?(.+?)\s+(?:in the store|in the catalogue|on the register)\b/;
		$words = $1 if !defined $words && $low =~ /\bwhat (?:do we|does the store) (?:sell|stock)\s+(.+?)(?:\s*[?.!]*$)/;
		if (!defined $words && $low =~ /\bcategor/) {
			$mode = 'categories';
		}
		else {
			return undef unless defined $words && length $words;
			$words =~ s/^\s+|\s+$//g;
			$words =~ s/\s+(?:in|at)\s+(?:the\s+)?(?:store|till|register)$//;
			return undef unless length $words;
			$args->{'search'} = $words;
			$mode = 'item' if $low =~ /\bprice of\b|\bhow much\b|\bis\b.+\b(?:store|catalogue|register)\b|\bdo (?:we|you) sell\b|\bdo we stock\b/;
		}
	}
	elsif ($low =~ /\bhow many\b.*\b(?:open orders?|sales)\b/) {
		$mode = $low =~ /\bsales\b/ ? 'sales' : 'open';
	}
	elsif ($low =~ /\bopen orders?\b|\bregister\b.*\btotal\b|\border total\b/) {
		$mode = 'open';
	}
	else {
		return undef;
	}

	# A named item must settle on one catalogue row for a find/item read;
	# an unsettled name declines rather than guessing the price.
	if (($mode eq 'find' || $mode eq 'item') && length($args->{'search'} // '')) {
		my $hit = eval { &subs::_guide_store_match_one($args->{'search'}) };
		return undef unless $hit;
		$args->{'item'} = $hit->{'app'};
		$args->{'search'} = $hit->{'name'} // $args->{'search'};
	}
	if ($mode eq 'customer' || $mode eq 'customers') {
		my $words = $args->{'customer'} // '';
		my $hits = eval { &subs::_guide_store_customers_search($words, 5) } || [];
		return undef unless @{$hits};
	}

	$args->{'mode'} = $mode;
	return $args;
}

sub voice_funnel_store_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_store_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_store_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'store', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Whether an utterance opens (or carries a short wake/vocative prefix before)
# a command verb. Whisper often puts noise or a name before the command
# ("HR. Put video in full screen", "here John put video in full screen"); an
# anchored guard misses those and lets a read parser claim the command.
my %VF_COMMAND_VERB = map { $_ => 1 }
	qw(play pause resume stop start begin end halt launch run open close put set
	   make turn switch toggle go enter exit leave take bring create delete
	   remove rename move edit save share send upload download change choose
	   fill add cancel reply forward archive trash mark);
my %VF_QUERY_LEAD = map { $_ => 1 }
	qw(what which how where when who whose why list show search find any all the
	   my your our his her their its this that these those did do does is are
	   was were have has can could would will photos photo pictures picture
	   images image videos video recordings recording gallery galleries albums
	   album camera unclaimed emails email mail inbox letters letter messages
	   message news article articles headlines headline documents document notes
	   note tasks task appointments appointment chats chat people person);
my %VF_NOISE_LEAD = map { $_ => 1 }
	qw(please can could would will you hey hi hello ok okay alright now so um uh
	   er like yeah here there just);

sub _voice_funnel_command_like($text) {
	my $s = lc(defined $text ? $text : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return 0 unless length $s;
	my @w = split ' ', $s;
	my $i = 0;
	$i++ while $i < @w && $VF_NOISE_LEAD{$w[$i]};
	return 1 if $i < @w && $VF_COMMAND_VERB{$w[$i]};
	# One or two leading noise/vocative words (a misheard name, "HR", "John")
	# may precede the verb, but never a record noun or a question opener: a real
	# list question ("photos I put in the album") must stay a read.
	for my $skip (1, 2) {
		my $j = $i + $skip;
		last if $j >= @w;
		my $clean = 1;
		for my $k ($i .. $j - 1) {
			$clean = 0 if $VF_QUERY_LEAD{$w[$k]} || $VF_COMMAND_VERB{$w[$k]};
		}
		last unless $clean;
		return 1 if $VF_COMMAND_VERB{$w[$j]};
	}
	return 0;
}

# Turn an email-shaped question into guide_email_answer arguments, or
# undef when the shape does not settle. Mark-read commands are staged
# through the email app action here (the executor holds the write for the
# next utterance, as on the other panels); every other shape is a read.
sub _voice_funnel_email_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	return undef if $low =~ /\bbudget\b/;
	return undef if $low =~ /\b(?:shopping|wish)\s+list\b/;
	# A command is never a mail read: "start email test" names the email test
	# appointment, not the mailbox list. A transcript may carry a short noise
	# prefix before the verb, so the guard looks past it.
	return undef if &_voice_funnel_command_like($low)
		&& $low !~ /\bopen\s+(?:the\s+)?(?:latest|last|newest)\b/;
	# The IDE panel's root, unfolded folders, open tabs and file counts are
	# the ide lane's, not a mail folder list ("what folders are unfolded in
	# the IDE?" was being read as the mailbox's folders).
	return undef if $low =~ /\bide\b|\beditor\b|\btree\b|\bunfolded\b|\bopen\s+tabs?\b|\btabs?\s+(?:are\s+)?open\b/;
	# Folders-app shapes with no mail word are the folders tool's: its queue,
	# free space, and a named home folder's listing ("what's in the
	# Documents folder?"), never a mail folder list. A plain "which folders
	# do I have, with counts" (no mail word, no named folder) stays email's.
	return undef if $low !~ /\b(?:e?mails?|inbox|letters?|mailbox)\b/
		&& ( $low =~ /\barchive\s+queue\b|\bfolders?\s+queue\b|\bfree\s+space\b/
			|| $low =~ /\bwhat(?:'s|\s+is)\s+in\s+(?:the\s+)?(?!inbox\b|archive\b|trash\b|drafts?\b|sent\b|mail\b)[a-z0-9 _-]+?\bfolder\b/
			|| $low =~ /\bfiles?\s+in\s+(?:the\s+)?[a-z0-9 _-]+?\bfolder\b/ );
	my $trigger = $low =~ /\be?mails?\b|\binbox\b|\bletters?\b|\bfolders?\b/
		|| $low =~ /\bunread\b/ && $low =~ /\b(?:mail|inbox|messages?)\b/;
	return undef unless $trigger;

	my $args = {};
	my $mode;
	if ($low =~ /\bfolders?\b/ && $low =~ /\b(?:which|what|list|counts?)\b/) {
		$mode = 'folders';
	}
	elsif ($low =~ /\bthread\b/) {
		$mode = 'thread';
		if ($low =~ /\bthread\s+(?:id\s+)?([a-z0-9_-]{6,})/) {
			$args->{'thread'} = $1;
		}
		elsif ($low =~ /\b([0-9a-f]{16,})\b/) {
			$args->{'uuid'} = $1;
		}
		else {
			return undef;
		}
	}
	elsif ($low =~ /\battachments?\b/) {
		$mode = 'attachments';
	}
	elsif ($low =~ /\bstarred\b/) {
		$mode = 'starred';
	}
	elsif ($low =~ /\bfrom\s+(.+?)(?=\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/) {
		$mode = 'from';
		my $sender = $1;
		return undef unless $low =~ /\b(?:mail|email|letter|latest|newest|last)\b/;
		$sender =~ s/^\s+|\s+$//g;
		return undef unless length $sender;
		$args->{'from'} = $sender;
	}
	elsif ($low =~ /\bread\s+(?:me\s+)?(?:aloud\s+)?(?:the\s+|my\s+)?(?:latest|newest|last|that|this)\b/
		|| $low =~ /\bopen\s+(?:the\s+)?(?:latest|last|newest)\b/
		|| $low =~ /\b([0-9a-f]{16,})\b/) {
		$mode = 'read';
		$args->{'uuid'} = $1 if $low =~ /\b([0-9a-f]{16,})\b/;
	}
	elsif ($low =~ /\bsearch\b|\bfind\b.*\b(?:mail|email)\b|\blook for\b.*\b(?:mail|email)\b/) {
		$mode = 'search';
		my $q;
		$q = $1 if $low =~ /\bsearch\s+(?:my\s+)?(?:mail|email)\s+for\s+(.+?)(?:\s*[?.!]*$)/;
		$q = $1 if !defined $q && $low =~ /\b(?:find|look for)\s+(.+?)\s+in\s+(?:my\s+)?(?:mail|email)\b/;
		$q = $1 if !defined $q && $low =~ /\babout\s+(.+?)(?:\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/;
		return undef unless defined $q && length $q;
		$args->{'q'} = $q;
	}
	elsif ($low =~ /\bhow many\b/) {
		$mode = 'count';
	}
	elsif ($low =~ /\bunread\b/) {
		$mode = 'unread';
	}
	elsif ($low =~ /\blatest\b|\bnewest\b|\bmost recent\b/) {
		$mode = 'latest';
	}
	else {
		$mode = 'list';
	}
	$args->{'mode'} = $mode;

	if ($low =~ /\bin\s+(?:my\s+|the\s+)?(inbox|archive|trash|drafts?|sent|outbox|starred)\b/) {
		$args->{'folder'} = $1;
	}
	elsif ($mode eq 'starred') {
		$args->{'folder'} = 'starred';
	}

	my $per = _voice_funnel_fast_period($low);
	if ($per) {
		if ($per->{'period'}) {
			$args->{'period'} = $per->{'period'};
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
			$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
		}
		elsif ($per->{'scope'}) {
			$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
		}
	}

	return $args;
}

sub voice_funnel_email_answer {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	# Mark-read is a staged write through the declared email action: the
	# executor holds it for the next utterance, and only an ok or a held
	# confirm is spoken - an executor refusal declines to the Guide.
	if ($low =~ /^mark\s+(?:all\s+)?(?:my\s+|the\s+)?(?:mail|email|inbox|letters?|everything)\b.*\bread\b/
		|| $low =~ /^mark\s+everything\s+read\b/) {
		my $folder = 'inbox';
		$folder = 'all' if $low =~ /\beverything\b/;
		$folder = $1 if $low =~ /\bin\s+(?:my\s+|the\s+)?([a-z][a-z ]*?)\s+read\b/ && $1 ne 'inbox';
		my $c = eval { &subs::controller_builder() };
		return undef unless $c;
		my $r = eval {
			&Manager::app_action_execute($c, {
				action => 'app', app => 'email', do => 'mark_all_read',
				params => { folder => $folder },
			}, { voice => 1, chip_id => ($meta->{'chip_id'} // '') });
		};
		return undef unless ref $r eq 'HASH' && ($r->{'ok'} || $r->{'confirm'});
		my $speech = $r->{'speech'} // '';
		return undef unless length $speech;
		return {
			handled => 1, kind => 'email_mark',
			speech => 'Mark ' . $folder . ' read: ' . $speech,
			($r->{'staged'} ? (staged => $r->{'staged'}) : ()),
		};
	}
	my $params = _voice_funnel_email_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_email_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'email', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a gallery-shaped question into guide_gallery_answer arguments, or
# undef when the shape does not settle. Music and drawing shapes stay the
# media answer's (it runs later in the chain and owns them).
sub _voice_funnel_gallery_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	return undef if $low =~ /\b(?:episode|song|track|queue|subtitles?)\b/;
	return undef if $low =~ /\b(?:drawing|sketch|drew)\b/;
	# A command is never a gallery list: "put video in fullscreen" is the Music
	# window's fullscreen control, not a photo query. Whisper can prefix the
	# command with noise or a name, so the guard looks past a short lead-in.
	return undef if &_voice_funnel_command_like($low);
	my $trigger = $low =~ /\bphotos?\b|\bpictures?\b|\bimages?\b|\bvideos?\b|\brecordings?\b|\bgallery\b|\balbums?\b|\bcamera pool\b|\bunclaimed\b/;
	return undef unless $trigger;

	my $args = {};
	my $mode;
	if ($low =~ /\balbums?\b/ && $low =~ /\b(?:which|what|list|have)\b/) {
		$mode = 'albums';
	}
	elsif ($low =~ /\bunclaimed\b|\bcamera pool\b/) {
		$mode = 'unclaimed';
	}
	elsif ($low =~ /\brecordings?\b|\baudio\b/) {
		$mode = 'recordings';
	}
	elsif ($low =~ /\bhow many\b/) {
		$mode = 'count';
	}
	elsif ($low =~ /\blatest\b|\bnewest\b|\bmost recent\b/) {
		$mode = 'latest';
	}
	else {
		$mode = 'list';
	}
	$args->{'mode'} = $mode;

	my $kind;
	$kind = 'image' if $low =~ /\bphotos?\b|\bpictures?\b|\bimages?\b/;
	$kind = 'video' if $low =~ /\bvideos?\b/;
	$kind = 'audio' if $mode eq 'recordings';
	$args->{'kind'} = $kind if defined $kind;

	my $album;
	$album = $1 if $low =~ /\bfrom (?:the |my |our )?([a-z][a-z ]*?)(?=\s+(?:album|photos?|pictures?|images?|videos?)\b|\s*[?.!]*$)/;
	$album = $1 if !defined $album && $low =~ /\bin (?:the |my |our )?([a-z][a-z ]*?) album\b/;
	$album = $1 if !defined $album && $low =~ /\balbum\s+([a-z][a-z ]*?)(?:\s*[?.!]*$)/;
	if (defined $album) {
		$album =~ s/\s+(?:photos?|pictures?|images?|videos?)$//;
		$album =~ s/^\s+|\s+$//g;
		$args->{'album'} = $album if length $album && $album !~ /^(?:the|my|all|gallery)$/;
	}

	my $per = _voice_funnel_fast_period($low);
	if ($per) {
		if ($per->{'period'}) {
			$args->{'period'} = $per->{'period'};
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
			$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
		}
		elsif ($per->{'scope'}) {
			$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
		}
	}

	return $args;
}

sub voice_funnel_gallery_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_gallery_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_gallery_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'gallery', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a news-shaped question into guide_news_answer arguments, or undef
# when the shape does not settle.
sub _voice_funnel_news_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	my $trigger = $low =~ /\bnews\b|\bheadlines?\b|\barticles?\b|\bmagazine\b|\bpublished\b|\bdrafts?\b|\btop story\b|\bexpiring\b.*\barticle\b/;
	return undef unless $trigger;

	my $args = {};
	my $mode;
	if ($low =~ /\bcategor/) {
		$mode = 'categories';
	}
	elsif ($low =~ /\bhow many articles\b|\barticle counts?\b|\bhow many drafts\b/) {
		$mode = 'counts';
	}
	elsif ($low =~ /\bexpiring\b|\babout to expire\b|\bexpires soon\b/) {
		$mode = 'expiring';
	}
	elsif ($low =~ /\bdrafts?\b/) {
		$mode = 'drafts';
	}
	elsif ($low =~ /\bin review\b|\bunder review\b/) {
		$mode = 'review';
	}
	elsif ($low =~ /\bread\s+(?:me\s+)?(?:the\s+)?(?:latest|newest|top|that|this)\b|\bopen\s+(?:the\s+)?(?:latest|newest|top)\b|\btop story\b|\bheadlines?\s+today\b|\b([0-9a-f]{16,})\b/) {
		$mode = 'article';
		$args->{'uuid'} = $1 if $low =~ /\b([0-9a-f]{16,})\b/;
	}
	elsif ($low =~ /\bsearch\b|\bfind\b.*\barticle\b|\babout\b.*\bnews\b/) {
		$mode = 'search';
		my $q;
		$q = $1 if $low =~ /\bsearch\s+(?:the\s+)?news\s+for\s+(.+?)(?:\s*[?.!]*$)/;
		$q = $1 if !defined $q && $low =~ /\babout\s+(.+?)(?:\s+(?:this|last|today|yesterday)\b|\s*[?.!]*$)/;
		$q = $1 if !defined $q && $low =~ /\bfind\s+(?:articles?|news)\s+(?:about\s+)?(.+?)(?:\s*[?.!]*$)/;
		return undef unless defined $q && length $q;
		$args->{'q'} = $q;
	}
	elsif ($low =~ /\blatest\b|\bnewest\b|\bheadlines?\b/) {
		$mode = 'latest';
	}
	else {
		$mode = 'list';
	}
	$args->{'mode'} = $mode;

	if ($low =~ /\bin\s+(?:the\s+)?([a-z][a-z ]*?) categor/) {
		$args->{'category'} = $1;
	}
	elsif ($low =~ /\bcategory\s+([a-z][a-z ]*?)(?:\s*[?.!]*$)/) {
		$args->{'category'} = $1;
	}

	my $per = _voice_funnel_fast_period($low);
	if ($per) {
		if ($per->{'period'}) {
			$args->{'period'} = $per->{'period'};
		}
		elsif ($per->{'scope'} && $per->{'scope'} =~ /^([0-9]+)last$/) {
			$args->{'period'} = $1 . ' ' . $per->{'length'} . 's ago';
		}
		elsif ($per->{'scope'}) {
			$args->{'period'} = $per->{'scope'} . ' ' . $per->{'length'};
		}
	}

	return $args;
}

sub voice_funnel_news_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_news_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_news_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'news', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an office-shaped question into guide_office_answer arguments, or
# undef when the shape does not settle. Notes, tasks, mail and magazine
# shapes are not office documents however they are worded, and a bare
# document word with no office shape around it stays the Guide's own.
sub _voice_funnel_office_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	return undef if $low =~ /\b(?:notes?|tasks?|to-dos?|reminders?)\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|letters?|mailbox)\b/;
	return undef if $low =~ /\b(?:news|headlines?|magazine|articles?)\b/;
	return undef if $low =~ /\b(?:photos?|pictures?|gallery|albums?)\b/;
	return undef if $low =~ /\b(?:balance|budget|spend|shopping)\b/;
	# a named folder's listing ("what's in the Documents folder?") is the
	# Folders app's listing, however the folder is named; office documents
	# are not a folder listing.
	return undef if $low =~ /\bdocuments?\s+folder\b/
		|| ($low =~ /\bfolder\b/ && $low =~ /\bwhat(?:'s|\s+is)\s+in\b|\bfiles?\s+in\b/);
	my $trigger = $low =~ /\boffice\b/
		|| $low =~ /\bspreadsheets?\b/
		|| $low =~ /\b(?:decks?|presentations?)\b/
		|| $low =~ /\bwriter\s+(?:documents?|pages?)\b/
		|| $low =~ /\bdocuments?\b/ && $low =~ /\b(?:my|the|our|latest|newest|recent|office|writer|spreadsheet|sheet|deck|presentation|slides?)\b/;
	return undef unless $trigger;

	my $args = {};
	my $mode;
	if ($low =~ /\bvariables?\b/) {
		$mode = 'variables';
		$args->{'variable'} = $1 if $low =~ /(\$[a-z_][a-z0-9_]*(?:->[a-z0-9_]+)?)/;
	}
	elsif ($low =~ /\brevisions?\b|\bhistory\b/) {
		$mode = 'revisions';
	}
	elsif ($low =~ /\bassets?\b|\bembedded\b|\bimages?\s+in\b|\bpictures?\s+in\b/) {
		$mode = 'assets';
	}
	elsif ($low =~ /\bhow many (?:office )?(?:documents?|spreadsheets?|decks?|presentations?)\b|\bdocument counts?\b|\boffice counts?\b/) {
		$mode = 'counts';
	}
	elsif ($low =~ /\bsearch\b|\bfind\b.*\b(?:documents?|spreadsheets?|office)\b/) {
		$mode = 'search';
		my $q;
		$q = $1 if $low =~ /\bsearch\s+(?:my\s+|the\s+|our\s+)?(?:office\s+)?(?:documents?|spreadsheets?|decks?|presentations?)?\s*(?:for|containing|with)\s+(.+?)(?:\s*[?.!]*$)/;
		$q = $1 if !defined $q && $low =~ /\bfind\s+(?:documents?|spreadsheets?|office documents?)\s+(?:about\s+|containing\s+|with\s+)?(.+?)(?:\s*[?.!]*$)/;
		return undef unless defined $q && length $q;
		$args->{'q'} = $q;
	}
	elsif ($low =~ /\bread\b|\bopen\b|\bwhat(?:'s| is) in\b|\bsummar/) {
		$mode = 'document';
		my $q;
		$q = $1 if $low =~ /\b(?:read|open)\s+(?:me\s+)?(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:documents?|spreadsheets?|decks?|presentations?|writer pages?)(?:\s*[?.!]*$)/;
		$q = $1 if !defined $q && $low =~ /\bwhat(?:'s| is) in\s+(?:the\s+|my\s+|our\s+)?(.+?)(?:\s+(?:documents?|spreadsheet|deck|presentation))?(?:\s*[?.!]*$)/;
		if (defined $q && length $q) {
			$q =~ s/^(?:latest|newest|most recent)\s+//;
			$args->{'q'} = $q if length $q && $q !~ /^(?:the|my|our|a|an)$/;
		}
	}
	elsif ($low =~ /\blatest\b|\bnewest\b|\bmost recent\b/) {
		$mode = 'latest';
	}
	elsif ($low =~ /\brecent\b/) {
		$mode = 'recent';
	}
	else {
		$mode = 'list';
	}
	$args->{'mode'} = $mode;

	$args->{'kind'} = 'writer' if $low =~ /\bwriter\b/;
	$args->{'kind'} = 'sheet' if $low =~ /\bspreadsheets?\b|\bsheet documents?\b/;
	$args->{'kind'} = 'slides' if $low =~ /\bdecks?\b|\bpresentations?\b|\bslides?\b/;

	if ($mode eq 'revisions' || $mode eq 'variables' || $mode eq 'assets' || $mode eq 'document') {
		my $q = $args->{'q'};
		if (!defined $q) {
			$q = $1 if $low =~ /\b(?:of|for|in|on)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:documents?|spreadsheets?|decks?|presentations?)(?:\s*[?.!]*$)/;
			$args->{'q'} = $q if defined $q && length $q;
		}
	}
	$args->{'version'} = $1 if $mode eq 'revisions' && $low =~ /\bversion\s+([0-9]+)\b/;

	return $args;
}

sub voice_funnel_office_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_office_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_office_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'office', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a player-shaped question into guide_music_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the player state the media lane does not speak: playback position and
# state, the queue as a list, the output, the effects rack and the
# settings' current state. It declines, so their own lanes keep them:
# bare and named-track play/pause/stop/skip (the transport and
# play_music lanes), volume (the sound app), gallery and media-library
# shapes including episodes (gallery_query and the media answer), the
# exact now-playing and next-in-queue shapes the media answer already
# speaks, and every command (the staged music app actions, planned on
# the Guide screen by music_intent_plan, spoken on the watch by the
# media answer's own command rows).
sub _voice_funnel_music_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	return undef unless length $low;
	# Volume is the sound app's; a normalization question may say the word.
	return undef if $low =~ /\bvolume\b/ && $low !~ /\bnormali[sz]/;
	# Folders-app shapes are the folders tool's: an archive/folders queue,
	# copy/archive/cloud jobs waiting, and free space never settle here.
	# A plain player queue question ("what is in the queue?") stays music's.
	return undef if $low =~ /\barchive\s+queue\b|\bfolders?\s+queue\b|\bqueue\b[^.]*\b(?:archive|folders?)\b|\b(?:copy|archive|cloud)\s+(?:sync\s+)?jobs?\b|\bfree\s+space\b/;
	return undef if $low =~ /\bphotos?\b|\bimages?\b|\bgallery\b|\brecordings?\b|\bdrawings?\b|\bepisodes?\b|\blibrary\b/;
	return undef if $low =~ /\bpictures?\b/ && $low !~ /\bpicture\s+(?:preset|quality)\b/ && $low !~ /\bfull\s*-?\s*screen\b/;
	# Bare or named transport is an imperative the transport lane owns.
	return undef if $low =~ /^(?:please\s+)?(?:play|pause|resume|stop|toggle|skip|next|previous|prev)\b/;
	return undef if $low =~ /\bplay\b/ && $low !~ /\bplaying\b/;
	# The media answer's own now-playing and queue-next shapes, verbatim.
	return undef if $low =~ /\bwhat(?:'s| is)\s+playing\b/
		|| $low =~ /\bwhat\s+song\s+is\s+(?:this|that|playing)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:this|that)\s+(?:song|track)\b/
		|| $low =~ /\bwhat\s+are\s+we\s+listening\s+to\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+next\s+in\s+(?:the\s+)?queue\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:coming\s+up|after\s+this|next)\b/
		|| $low =~ /\bnext\s+(?:song|track)\s+in\s+(?:the\s+)?queue\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:turn|put|set|switch|enable|disable|hide|send|route|pipe|stream|bypass|add|remove|seek|go|make|change|choose|boost|cut|fill)\b/;

	my $args = {};
	# Settings state, asked as a question. A command form declined above
	# (or the media answer's own subtitles/normalize/fullscreen rows).
	if ($low =~ /\b(?:subtitles?|captions?)\b/
		&& $low =~ /\b(?:are|is|do|does|were|was|what|whether)\b/) {
		return { mode => 'setting', setting => 'subtitles' };
	}
	if ($low =~ /\bnormali[sz]\w*\b/
		&& $low =~ /\b(?:are|is|do|does|was|what|whether|on|off)\b/) {
		return { mode => 'setting', setting => 'normalize' };
	}
	if ($low =~ /\bequali[sz]er\b/
		&& $low =~ /\b(?:preset|what|which|is|are|on|set to)\b/) {
		return { mode => 'setting', setting => 'equalizer' };
	}
	if (($low =~ /\bvideo\s+(?:enhancement|preset|quality)\b/ || $low =~ /\bpicture\s+(?:preset|quality)\b/)
		&& $low =~ /\b(?:what|which|is|are|on|quality|preset)\b/) {
		return { mode => 'setting', setting => 'video' };
	}
	if ($low =~ /\btheatr[ea]\b/
		&& $low =~ /\b(?:is|are|was|what|whether|on|off)\b/) {
		return { mode => 'setting', setting => 'theatre' };
	}
	if ($low =~ /\bfull\s*-?\s*screen\b/
		&& $low =~ /^(?:is|are|was|were|what|whether)\b/) {
		return { mode => 'setting', setting => 'fullscreen' };
	}
	# The effects rack and one effect in it.
	if ($low =~ /\beffects?\s+rack\b|\baudio\s+effects?\b|\bwhich\s+effects?\b|\beffects?\s+(?:are|is)\s+(?:in|on)\b|\bpalette\b.*\beffects?\b|\beffect\s+(?:number\s+)?\d+\b|\b(?:first|second|third|fourth|fifth)\s+effect\b/) {
		if ($low =~ /\beffect\s+(?:number\s+)?(\d+)\b/) {
			$args->{'index'} = $1;
			return { mode => 'effect', %{ $args } };
		}
		if ($low =~ /\b(first|second|third|fourth|fifth)\s+effect\b/) {
			my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
			$args->{'index'} = $ordinal{$1};
			return { mode => 'effect', %{ $args } };
		}
		return { mode => 'effects' };
	}
	# The output: the current one, or the list of them.
	if ($low =~ /\bthrough\s+what\b/
		|| $low =~ /\bwhich\s+(?:speaker|output|room)\b.*\b(?:through|playing|using|sound|music)\b/
		|| $low =~ /\bwhere\s+(?:is|does)\b.*\b(?:music|sound)\b.*\bthrough\b/
		|| $low =~ /\bcurrent\s+(?:speaker|output)\b/) {
		return { mode => 'output' };
	}
	if ($low =~ /\bwhich\s+(?:speakers|outputs|rooms)\b/
		|| $low =~ /\bwhat\s+(?:speakers|outputs)\b/
		|| $low =~ /\bavailable\s+(?:speakers|outputs)\b/
		|| $low =~ /\blist\s+(?:the\s+)?(?:speakers|outputs)\b/) {
		return { mode => 'outputs' };
	}
	# Playback state and position.
	if ($low =~ /\bhow\s+far\b.*\binto\b/
		|| $low =~ /\bhow\s+much\s+(?:is\s+)?left\b.*\b(?:song|track|music|playing)\b/
		|| $low =~ /\bremaining\b.*\b(?:song|track|time)\b/
		|| $low =~ /\bleft\s+in\s+(?:the\s+)?(?:song|track)\b/
		|| $low =~ /\bis\s+(?:it|the\s+music|the\s+song|the\s+track|the\s+player)\s+(?:playing|paused|stopped)\b/
		|| $low =~ /\bplayback\s+(?:state|status)\b/) {
		return { mode => 'playback' };
	}
	# The queue as a list (what comes next is the media answer's, above).
	if ($low =~ /\bqueue\b/
		&& $low =~ /\b(?:what|show|list|how\s+many|read|in\s+the\s+queue)\b/) {
		return { mode => 'queue' };
	}
	# Now playing, in the album/artist words the media answer declines.
	if ($low =~ /\bwhat\s+album\b/
		|| $low =~ /\bwho\s+(?:sings|is\s+singing|sang|performed|plays)\b.*\b(?:this|that|playing)\b/
		|| $low =~ /\bartist\b.*\b(?:playing|this\s+song|current)\b/
		|| $low =~ /\bname\s+of\s+(?:this|that|the\s+current)\s+(?:song|track)\b/) {
		return { mode => 'now_playing' };
	}
	# The player's state as a whole.
	if ($low =~ /\b(?:music\s+)?player\s+(?:state|status)\b/
		|| $low =~ /\bmusic\s+(?:status|state)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_music_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_music_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_music_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'music', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a people-shaped question into guide_people_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the People panel itself: the roster and its search, who is in a named
# group, which groups a person is in, the coming birthdays, counts,
# the groups and the staff roles. It declines, so their own lanes keep
# them: the person answer's spoken shapes ("who is X", "what's X's
# phone/birthday/age", "how do I know X", "how old is X"), the history
# answer's last/first/next-saw and visit shapes, the agenda's
# appointment shapes, health feelings and the relational board (not
# people-panel reads), mail/photo/news/money/note/task shapes, and
# every command (the staged people/friend action is planned on the
# Guide screen by people_intent_plan). The people_query tool still
# answers one-person and seen reads when the model calls it.
sub _voice_funnel_people_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[.!?]+\s*$//;
	return undef unless length $low;

	# Health feelings and the relational board are not this panel.
	return undef if $low =~ /\bhealth\b|\bfeelings?\b|\bmood\b|\brelational\b|\bboard\b|\bhow am i feeling\b|\bhow do i feel\b/;
	# Other panels' shapes keep their own parsers.
	return undef if $low =~ /\b(?:unread|inbox|mailbox|headlines?|magazine|photos?|gallery|pictures?|agenda|calendar|checklist|weather|forecast|balance|budget|money)\b/;
	# Travel shapes are travel_query's, which runs after this parser.
	return undef if $low =~ /\bmeasured\s+places\b|\bfixes\b|\broute\b|\btrips?\b|\bhome[-\s]?plate\b|\bbranches\b|\btravelled?\b|\btraveling\b/;
	return undef if $low =~ /\b[\w']+\s+(?:note|notes|task|tasks)\b/ && $low !~ /\bwith notes\b/;
	return undef if $low =~ /\bnext\s+appointment\b|\bappointments?\b.*\bwith\b|\bon\s+my\s+(?:calendar|agenda)\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:add|create|delete|remove|update|change|set|make|assign|rename|forget|edit|send|call|message|book|schedule|save)\b/;
	return undef if $low =~ /\bmake\b.*\b(?:friend|stranger|enemy)\b/;

	# The person answer's own contact, birthday, age and relationship
	# shapes, verbatim in kind.
	return undef if $low =~ /\bhow\s+old\s+(?:is|was|are)\s+.+$/
		|| $low =~ /\bwhat\s+age\s+(?:is|was)\s+.+$/
		|| $low =~ /\bwhen\s+(?:was|were)\s+.+\s+born\b/
		|| $low =~ /\bhow\s+do\s+(?:i|we|you)\s+know\s+.+$/
		|| $low =~ /\bwhat(?:'s|s|\s+is)\s+(?:my|our)\s+relationship\s+(?:to|with)\s+.+$/
		|| $low =~ /\bwhat(?:'s|s|\s+is|\s+are)\s+.+?'s\s+(?:phone(?:\s+number)?|mobile|cell(?:ular)?|number|e-?mail(?:\s+address)?|mail|birthday|age)\b/
		|| $low =~ /\bwhen(?:'s|s|\s+is|\s+was)\s+.+?'s\s+birthdays?\b/;
	# The history answer's own last/first/next and visit shapes.
	return undef if $low =~ /\bwhen\s+did\s+i\b/
		|| $low =~ /\bwhen\b[^?]*\b(?:saw|see|seen|visit(?:ed|s)?|met)\b/
		|| $low =~ /\b(?:last|first|next|previous|latest)\b[^?]*\b(?:saw|see|seen|visit(?:ed|s)?|met|been)\b/
		|| $low =~ /\bhow\s+many\s+times\b[^?]*\b(?:see|saw|seen|visit|met)\b/
		|| $low =~ /\bhave\s+(?:i|we)\s+(?:seen|visited|met)\b|\bdid\s+(?:i|we)\s+(?:see|visit|meet)\b|\bhow\s+long\s+(?:ago|since)\b[^?]*\b(?:see|saw|seen|visit|met)\b/;

	my $clean_name = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/\s+(?:please|now|today)$//;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^(?:the\s+)//;
		return $v;
	};
	my %category = (
		communities => 'communities', community => 'communities',
		clubs => 'clubs', club => 'clubs',
		teams => 'teams', team => 'teams',
		projects => 'projects', project => 'projects',
		institutions => 'institutions', institution => 'institutions',
		governments => 'governments', government => 'governments',
		corporations => 'corporations', corporation => 'corporations',
		places => 'places', place => 'places',
		vendors => 'vendors', vendor => 'vendors',
		events => 'events', event => 'events',
	);

	# Who holds a named role.
	if ($low =~ /\bwho\s+(?:holds|has)\s+(?:the\s+)?(.+?)\s+role\b/) {
		my $name = $clean_name->($1);
		return { mode => 'role', name => $name } if length $name;
	}
	# One person's roles, asked by name.
	if ($low =~ /\bwhat\s+roles?\b.*\b(?:does|do)\s+(.+?)\s+have\b/) {
		my $name = $clean_name->($1);
		return { mode => 'person', name => $name } if length $name;
	}
	if ($low =~ /\bwhich\s+roles?\b.*\b(?:does|do)\s+(.+?)\s+(?:hold|have)\b/) {
		my $name = $clean_name->($1);
		return { mode => 'person', name => $name } if length $name;
	}
	if ($low =~ /\bwhat\s+are\s+(.+?)'s\s+roles?\b/) {
		my $name = $clean_name->($1);
		return { mode => 'person', name => $name } if length $name;
	}

	# The coming birthdays, as a list (one person's own birthday
	# question declined above).
	if ($low =~ /\bbirthdays?\b/
		&& ($low =~ /\b(?:whose|who|what|any|upcoming|coming|how\s+many)\b/
			|| $low =~ /\bnext\s+birthday\b/
			|| $low =~ /\bbirthdays?\s+(?:this|next)\s+(?:week|month|year)\b/
			|| $low =~ /\bwhen\s+(?:are|is)\s+(?:the\s+)?next\b/)) {
		my $days = 30;
		if ($low =~ /\bnext\s+(\d+)\s+days?\b/ || $low =~ /\bin\s+(\d+)\s+days?\b/) { $days = $1 + 0; }
		elsif ($low =~ /\btoday\b/) { $days = 1; }
		elsif ($low =~ /\btomorrow\b/) { $days = 2; }
		elsif ($low =~ /\b(?:this|next)\s+week\b/) { $days = 7; }
		elsif ($low =~ /\b(?:this|next)\s+month\b/) { $days = 31; }
		elsif ($low =~ /\b(?:this|next)\s+year\b/) { $days = 366; }
		$days = 366 if $days > 366;
		$days = 1 if $days < 1;
		return { mode => 'birthdays', days => $days };
	}

	# Membership: who is in a named group, and the members of one.
	if ($low =~ /\bwho\s+(?:is|are)\s+in\s+(?:the\s+)?(.+)$/) {
		my $where = $clean_name->($1);
		return { mode => 'list' } if $where =~ /^(?:my|the|our)\s+(?:people\s+)?list$/ || $where eq 'my people list';
		return { mode => 'group', name => $where } if length $where;
	}
	if ($low =~ /\bwho\s+(?:are|is)\s+(?:the\s+)?members?\s+of\s+(.+)$/) {
		my $where = $clean_name->($1);
		return { mode => 'group', name => $where } if length $where;
	}
	if ($low =~ /\b(?:show|list|what|who)\b[^?]*\bmembers?\s+of\s+(.+)$/) {
		my $where = $clean_name->($1);
		return { mode => 'group', name => $where } if length $where;
	}
	if ($low =~ /\bwhich\s+(communities|community|clubs?|teams?|projects?|institutions?|governments?|corporations?|places?|vendors?|events?)\b[^?]*\b(?:is|are|was|were)\s+(.+)$/
		|| $low =~ /\bwhat\s+(communities|community|clubs?|teams?|projects?|institutions?|governments?|corporations?|places?|vendors?|events?)\b[^?]*\b(?:is|are)\s+(.+?)\s+in$/) {
		my $group = $category{$1};
		my $name = $clean_name->($2);
		$name =~ s/\s+in$//;
		return { mode => 'group', group => $group, name => $name } if $group && length $name && $name ne 'there';
	}
	if ($low =~ /\bwhat\s+groups?\s+is\s+(.+?)\s+in$/) {
		my $name = $clean_name->($1);
		return { mode => 'group', name => $name } if length $name;
	}
	if ($low =~ /\bpeople\s+in\s+(.+)$/) {
		my $where = $clean_name->($1);
		my $group = $category{ $where };
		return { mode => 'list', group => $group } if $group;
		return { mode => 'group', name => $where } if length $where;
	}

	# The roster, its search and its relationship slices.
	if ($low =~ /\bpeople\b/ && $low =~ /\b(?:find|search|looking\s+for)\b.*\bfor\s+(.+)$/) {
		my $q = $clean_name->($1);
		return { mode => 'list', search => $q } if length $q;
	}
	if ($low =~ /\bpeople\s+(?:called|named)\s+(.+)$/) {
		my $q = $clean_name->($1);
		return { mode => 'list', search => $q } if length $q;
	}
	if ($low =~ /\bwho\s+are\s+(?:my|our)\s+(friends?|strangers?|enemies?)\b/) {
		my $rel = $1;
		$rel =~ s/s$//;
		return { mode => 'list', relationship => $rel };
	}
	if ($low =~ /\bwho\s+is\s+on\s+(?:my|the|our)\s+people\s+list\b/) {
		return { mode => 'list' };
	}
	if ($low =~ /\b(?:list|show|read|who|what)\b.*\b(?:my|our|the)\s+(people|friends|strangers|enemies)\b/) {
		if ($low =~ /\b(friends?|strangers?|enemies?)\b/) {
			my $rel = $1;
			$rel =~ s/s$//;
			return { mode => 'list', relationship => $rel };
		}
		return { mode => 'list' };
	}
	if ($low =~ /\bpeople\s+list\b/) {
		return { mode => 'list' } if $low =~ /\b(?:show|list|read|who|what)\b/;
	}

	# Counts over the roster, its groups and its roles.
	if ($low =~ /\bhow\s+many\s+(?:people|friends?|strangers?|enemies?|roles?)\b/
		|| $low =~ /\bhow\s+many\s+(?:communities|clubs|teams|projects|institutions|governments|corporations|places|vendors|events)\b/
		|| $low =~ /\bpeople\s+(?:counts?|summary|numbers?)\b/) {
		return { mode => 'counts' };
	}

	# The groups: one named category, or the whole shelf of them.
	my @cats;
	foreach my $word (keys %category) {
		push @cats, $category{$word} if $low =~ /\b$word\b/;
	}
	my %seen_cat;
	@cats = grep { !$seen_cat{$_}++ } @cats;
	if ($low =~ /\b(?:show|list|which|what)\b/ && @cats >= 2) {
		return { mode => 'groups' };
	}
	if ($low =~ /\b(?:show|list|which|what|my|are\s+there)\b/ && @cats == 1
		&& $low !~ /\bpeople\b/) {
		return { mode => 'group', group => $cats[0] };
	}
	if ($low =~ /\bwhat\s+groups?\b|\b(?:show|list)\s+(?:me\s+)?(?:my\s+|the\s+)?groups?\b|\bgroups?\s+are\s+there\b/) {
		return { mode => 'groups' };
	}

	# The staff roles as a list.
	if ($low =~ /\bstaff\s+roles?\b/
		|| $low =~ /\b(?:list|show)\s+(?:me\s+)?(?:the\s+)?roles?\b/
		|| $low =~ /^what\s+roles?\s+(?:are|is)\s+there\b/) {
		return { mode => 'roles' };
	}

	# "Who is X" is the person answer's own shape; the roster shapes
	# above have already had their chance to settle.
	return undef if $low =~ /\bwho(?:'s|\s+(?:is|was|are))\s+.+$/;

	# One person in full, asked as a reading rather than a who-is.
	if ($low =~ /^tell\s+me\s+about\s+(.+)$/) {
		my $name = $clean_name->($1);
		return { mode => 'person', name => $name } if length $name;
	}
	if ($low =~ /\b(?:show|read|tell\s+me\s+about)\b.*\bthe\s+person\s+(.+)$/) {
		my $name = $clean_name->($1);
		return { mode => 'person', name => $name } if length $name;
	}
	return undef;
}

sub voice_funnel_people_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_people_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_people_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'people', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a travel-shaped question into guide_travel_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the travel ground the place and TravelVoice lanes do not speak: the
# measured places as a list, a period's visited places, the day's route
# in order, the trips and their fixes, the cached branch searches, the
# home-plate duties, the counts, the distance travelled and the most
# visited list. It declines, so their own lanes keep them: the place
# funnel's "where am I", "where did I go <period>" and "which place do I
# visit most", TravelVoice's named-moment where, drive distance, nearest
# place, named place-to-place distance and last-leave-home shapes,
# where_when's bare moment, show_place's open-the-map commands,
# weather at a place (weather), a person's last-seen or visits
# (history), and every command (the staged leave_duty action, planned
# on the Guide screen by travel_intent_plan).
sub _voice_funnel_travel_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;
	# Weather at a place is weather's, a person's visits are history's.
	return undef if $low =~ /\bweather\b|\bforecast\b|\btemperature\b|\brain\b|\bsnow\b|\bovercast\b|\bsunny\b|\bwindy\b/;
	return undef if $low =~ /\bwhen did i last (?:see|seen|visit)\b|\blast seen\b|\bvisited? (?:by|with)\s+\w+\b|\bwhere (?:is|was) (?:he|she|they)\b/;
	# The place funnel's own shapes, verbatim.
	return undef if $low =~ /\bwhere\s+(?:am|are)\s+(?:i|we)\b/;
	return undef if $low =~ /\b(?:which|what)\s+place\b/ && $low =~ /\bmost\b/;
	return undef if $low =~ /\bwhere\b/
		&& $low =~ /\b(?:go|went|gone|going|been|visited?|visiting|travel(?:led|ed|ing)?|stayed?|staying)\b/
		&& $low =~ /\b(?:today|yesterday|this\s+week|last\s+week)\b/;
	# TravelVoice's own shapes, verbatim: a named moment, a drive, the
	# nearest place, a named place-to-place distance, leaving home.
	return undef if $low =~ /\bwhere\b/ && $low =~ /\b(?:i|we)\b/
		&& ($low =~ /\b(?:was|were)\b/ || $low =~ /\b(?:did|do)\s+(?:i|we)\s+(?:end|wind)\s+up\b/);
	return undef if $low =~ /\bhow\s+far\b/ && $low =~ /\b(?:drive|drove|drives|driving|driven|walk|walked|walking)\b/;
	return undef if $low =~ /\bhow\s+far\s+is\s+it\s+(?:from\s+.+?\s+)?to\s+.+$/
		|| $low =~ /\bhow\s+far\s+is\s+.+?\s+from\s+.+$/;
	return undef if $low =~ /\b(?:nearest|closest)\b/ && $low =~ /\bplace\b/;
	return undef if $low =~ /\bwhen\b/
		&& ($low =~ /\bleav(?:e|es|ing|t)\b/ || $low =~ /\bleft\b/)
		&& $low =~ /\b(?:home|house)\b/;
	# Commands never become reads here: open the map is show_place's, a
	# leave duty is the staged travel action's.
	return undef if $low =~ /^(?:please\s+)?(?:show|open|bring up|display)\b.*\b(?:map|place|travel)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:set|stop|start|record|turn|switch|make|add)\b/;
	return undef if $low =~ /\bwhen i (?:leave|arrive)\b/;

	my $period = $low =~ /\bthis\s+week\b/ ? 'this_week'
		: $low =~ /\blast\s+week\b/ ? 'last_week'
		: $low =~ /\bthis\s+month\b/ ? 'this_month'
		: $low =~ /\blast\s+month\b/ ? 'last_month'
		: $low =~ /\byesterday\b/ ? 'yesterday'
		: $low =~ /\btoday\b/ ? 'today'
		: '';

	# The day's route, in the order the places were reached.
	if ($low =~ /\broute\b/
		&& $low =~ /\b(?:my|the|today|yesterday|this\s+week|what|show|read)\b/) {
		my $args = { mode => 'route' };
		$args->{'period'} = length $period ? $period : 'today';
		return $args;
	}
	# Home-plate duties and cached branch searches: the lists the map reads.
	if ($low =~ /\bhome[-\s]?plate\s+duties\b|\bduties\b.*\b(?:leave|arrive|home)\b/) {
		return { mode => 'duties' };
	}
	if ($low =~ /\bbranch(?:es)?\b/
		&& $low =~ /\b(?:cached|looked up|searched|found|list|what|which|show|read)\b/
		&& $low !~ /\bfind\b/) {
		return { mode => 'branches' };
	}
	# Trips: the appointments a track was filed under.
	if ($low =~ /\btrips?\b/
		&& $low =~ /\b(?:how many|list|show|what|read|did i take|have i taken)\b/) {
		my $args = { mode => 'trips' };
		$args->{'period'} = $period if length $period;
		if ($low =~ /\bhow\s+many\s+trips?\b/) { $args->{'mode'} = 'trips'; }
		return $args;
	}
	# The most-visited list (the singular "which place most" is the place
	# funnel's, declined above).
	if ($low =~ /\blist\b.*\bmost\s+visited\b|\bmost\s+visited\s+places\b|\bplaces\b.*\bvisit\s+most\b/) {
		return { mode => 'most_visited' };
	}
	# Distance travelled in a period, without the drive/walk words
	# TravelVoice owns.
	if ($low =~ /\bhow\s+(?:far|many\s+(?:km|kilomet(?:er|re)s?|miles?))\b/
		&& $low =~ /\b(?:travel(?:led|ed|ing)|gone|covered|journey)\b/
		&& length $period) {
		return { mode => 'travelled', period => $period };
	}
	# The measured places as a list, and a period's visited places.
	if ($low =~ /\bmeasured\s+places\b|\bplaces\b.*\bmeasured\b/) {
		my $args = { mode => 'places' };
		$args->{'period'} = $period if length $period;
		return $args;
	}
	if ($low =~ /\bwhat\s+places\b.*\b(?:visit(?:ed)?|been to|gone to)\b/ && length $period) {
		return { mode => 'places', period => $period };
	}
	if ($low =~ /\blist\b.*\bplaces\b/) {
		my $args = { mode => 'places' };
		$args->{'period'} = $period if length $period;
		return $args;
	}
	# Counts: fixes, measured places and trips in a period.
	if ($low =~ /\bhow\s+many\b/
		&& $low =~ /\b(?:fixes|places|trips|duties)\b/) {
		my $args = { mode => 'counts' };
		$args->{'period'} = $period if length $period;
		return $args;
	}
	return undef;
}

sub voice_funnel_travel_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_travel_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_travel_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'travel_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an appointments-shaped question into guide_appointments_answer
# arguments, or undef when the shape does not settle. This parser is the
# most collision-prone of the panel parsers, so its decline list is tight
# and deliberate. It declines, so their own lanes keep them:
# - agenda's spoken shapes: what's on today/tomorrow/this week, what's on
#   my calendar, what do I have (got) today, my next appointment, what's
#   next / after that;
# - recall's spoken analytics: what was I doing, the longest, how (much/
#   long) did I spend, who did I see/spend time with, who haven't I seen,
#   pace - any "spent/spend/doing at/longest" wording;
# - history's last-saw shapes: when did I last..., last saw/visited/talk,
#   how many times, first saw/visited;
# - money: balance, spend/spent (above), paid/pay/owe/bills/budget, how
#   much money - those stay money/accounting_query's;
# - free/busy spoken ("am I free at..."): LifeVoice's freebusy owns it;
# - measures, weather, notes/tasks/mail/news/photos/music/store/office
#   shapes, and every command (create/add/set/schedule/book/...): writes
#   stay with the staged appointment tools and the start/delayed plans.
# Claimed: appointment/meeting/event/calendar/schedule questions naming a
# period list, a count, a word search, an app/person/place/project/club
# filter, upcoming/recent lists, booked-time totals (never "spent"), or
# one appointment read in full.
sub _voice_funnel_appointments_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# Agenda: today's/next spoken calendar.
	return undef if $low =~ /\bwhat(?:'s| is)?\s+(?:on|happening)\b/
		&& $low =~ /\b(?:today|tomorrow|tonight|this\s+week)\b/;
	return undef if $low =~ /\bwhat(?:'s| is)?\s+(?:my|our)\s+(?:calendar|agenda|schedule)\b/;
	return undef if $low =~ /\bwhat\s+(?:do|have)\s+(?:i|we)\s+(?:have|got)\b/;
	return undef if $low =~ /\bnext\s+(?:appointment|event|meeting)\b/
		&& $low =~ /\b(?:my|our|calendar|agenda|schedule)\b/;
	return undef if $low =~ /\bwhat(?:'s| is)?\s+next\b|\bafter\s+that\b|\bnext\s+one\b/;
	# Recall: doing/longest/spent/who-seen analytics.
	return undef if $low =~ /\bwhat\s+(?:was|were)\s+(?:i|we)\s+doing\b/
		|| $low =~ /\bdoing\s+at\b/
		|| $low =~ /\blongest\b/
		|| $low =~ /\bpace\b/;
	return undef if $low =~ /\bhow\s+(?:much\s+)?(?:time|long)\b.*\b(?:spend|spent|spending)\b/
		|| $low =~ /\b(?:spend|spent|spending)\b.*\b(?:time|hours?|minutes?)\b/
		|| $low =~ /\btime\s+(?:did|have)\s+(?:i|we)\s+spent\b/
		|| $low =~ /\bspent\b/;
	return undef if $low =~ /\bwho\s+(?:did|have)\s+(?:i|we)\s+(?:see|saw|seen)\b/
		|| $low =~ /\bwho\s+(?:did|have)\s+(?:i|we)\s+spend\b/
		|| $low =~ /\bwho\s+haven'?t\s+(?:i|we)\s+seen\b/
		|| $low =~ /\bwho\s+are\s+my\s+friends\b/;
	# History: last-saw / first / count visits.
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+last\b/
		|| $low =~ /\blast\s+(?:saw|seen|visit(?:ed)?|talk(?:ed)?(?:\s+to)?)\b/
		|| $low =~ /\bhow\s+many\s+times\b/
		|| $low =~ /\bfirst\s+(?:saw|seen|visited|visit)\b/
		|| $low =~ /\bhow\s+long\s+did\b.*\b(?:last|stay|visit)\b/;
	# Money: balances, bills and spend stay money/accounting_query's.
	return undef if $low =~ /\b(?:balance|bills?|budget|owe|owed|pay|paid|paying)\b/
		|| $low =~ /\bhow\s+much\s+money\b/
		|| $low =~ /\bnet\s+worth\b/;
	# Free/busy spoken is LifeVoice's own shape.
	return undef if $low =~ /\bam\s+(?:i|we)\s+free\b/
		|| $low =~ /\b(?:free|busy|available|open)\s+(?:at|on|around)\b/
		|| $low =~ /\bconflict\b/;
	# Other panels and measures.
	return undef if $low =~ /\b(?:weather|forecast|temperature|rain|steps|weight|workout|heart)\b/;
	return undef if $low =~ /\b(?:my|our)\s+(?:notes?|tasks?|to-dos?)\b/
		|| $low =~ /\b(?:e-?mails?|inbox|mailbox|headlines?|magazine)\b/;
	return undef if $low =~ /\b(?:photos?|pictures?|gallery|albums?)\b/
		&& $low !~ /\bappointments?\b/;
	return undef if $low =~ /\b(?:shopping|groceries|on hand|in stock)\b/;
	# People and travel shapes are their own parsers' (people_query and
	# travel_query run before this one in the funnel chain).
	return undef if $low =~ /\bbirthdays?\b|\broster\b|\bcontacts?\b|\brelationships?\b|\bmy\s+people\b/;
	return undef if $low =~ /\bfixes\b|\broutes?\b|\btrips?\b|\bmeasured\s+places\b|\btravel(?:led|ling)\b|\btraveled\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:create|add|set|schedule|book|make|start|begin|stop|delete|remove|cancel|update|move|delay|promote|remind|change)\b/;

	# The trigger: an appointments word, or a calendar/schedule word with a
	# question shape around it.
	my $noun = $low =~ /\bappointments?\b/ ? 1
		: $low =~ /\bbooked\s+time\b/ ? 1
		: $low =~ /\b(?:meetings?|events?)\b/ ? 1
		: $low =~ /\b(?:calendar|schedule|agenda)\b/
			&& $low =~ /\b(?:list|show|read|search|find|how\s+many|count|upcoming|recent|total|booked)\b/ ? 1
		: 0;
	return undef unless $noun;

	my $period = $low =~ /\bthis\s+week\b/ ? 'this week'
		: $low =~ /\bnext\s+week\b/ ? 'next week'
		: $low =~ /\blast\s+week\b/ ? 'last week'
		: $low =~ /\bthis\s+month\b/ ? 'this month'
		: $low =~ /\blast\s+month\b/ ? 'last month'
		: $low =~ /\bnext\s+month\b/ ? 'next month'
		: $low =~ /\btomorrow\b/ ? 'tomorrow'
		: $low =~ /\byesterday\b/ ? 'yesterday'
		: $low =~ /\btoday\b/ ? 'today'
		: '';

	my $args = {};
	$args->{'period'} = $period if length $period;

	# Counts.
	if ($low =~ /\bhow\s+many\s+(?:appointments?|meetings?|events?)\b/
		|| $low =~ /\bappointments?\s+counts?\b/) {
		my $group = 'app';
		$group = 'status' if $low =~ /\bby\s+status\b/;
		$group = 'type' if $low =~ /\bby\s+type\b/;
		$args->{'group'} = $group;
		return { mode => 'counts', %{ $args } };
	}
	# Booked time (never "spent": declined above).
	if ($low =~ /\bbooked\s+time\b|\bscheduled\s+time\b|\btotal\s+(?:time|duration)\b.*\b(?:appointments?|meetings?|events?)\b/
		|| $low =~ /\b(?:appointments?|meetings?|events?)\b.*\btotal\s+(?:time|duration)\b/) {
		return { mode => 'duration', %{ $args } };
	}
	# One appointment in full.
	if ($low =~ /\b(?:details?|read|tell\s+me\s+about)\b.*\bappointments?\b/
		|| $low =~ /\bappointment\s+details?\b/) {
		my $q;
		$q = $1 if $low =~ /\bappointment\b.*\b(?:mentioning|about|containing)\s+(.+?)$/;
		$q = $1 if !defined $q && $low =~ /\b(?:details?\s+of|read)\s+(?:the\s+|my\s+|our\s+)?(.+?)\s+appointment\b/;
		$args->{'q'} = $q if defined $q && length $q && $q !~ /^(?:the|my|our|a|an)$/;
		return { mode => 'one', %{ $args } };
	}
	# Word search.
	if ($low =~ /\bsearch\b.*\bappointments?\b/
		|| $low =~ /\bfind\s+(?:appointments?|meetings?|events?)\b.*\b(?:about|mentioning|containing|for)\b/
		|| $low =~ /\bappointments?\b.*\b(?:mentioning|containing)\b/) {
		my $q;
		$q = $1 if $low =~ /\b(?:search|find)\b.*?\b(?:for|about|mentioning|containing)\s+(.+?)$/;
		$q = $1 if !defined $q && $low =~ /\bappointments?\b.*\b(?:mentioning|containing|about)\s+(.+?)$/;
		return undef unless defined $q && length $q;
		$q =~ s/\s+(?:today|tomorrow|yesterday|this\s+week|last\s+week|next\s+week|this\s+month|last\s+month)$//;
		return undef unless length $q;
		$args->{'q'} = $q;
		return { mode => 'search', %{ $args } };
	}
	# Upcoming and recent lists (the single "next appointment" is agenda's).
	if ($low =~ /\bupcoming\b|\bcoming\s+up\b/) {
		return { mode => 'upcoming' };
	}
	if ($low =~ /\brecent\s+(?:appointments?|meetings?|events?)\b|\bpast\s+(?:appointments?|meetings?|events?)\b/) {
		return { mode => 'recent' };
	}
	# Explicit project/club filters, then a named app/person/place filter.
	my $filtered = 0;
	if ($low =~ /\bproject\s+(.+?)(?:\s+(?:today|tomorrow|yesterday|this\s+week|last\s+week|next\s+week|this\s+month|last\s+month))?$/) {
		$args->{'project'} = $1;
		$filtered = 1;
	}
	elsif ($low =~ /\bclub\s+(.+?)(?:\s+(?:today|tomorrow|yesterday|this\s+week|last\s+week|next\s+week|this\s+month|last\s+month))?$/) {
		$args->{'club'} = $1;
		$filtered = 1;
	}
	elsif ($low =~ /\bappointments?\s+(?:for|with|at|under)\s+(.+?)(?:\s+(?:today|tomorrow|yesterday|this\s+week|last\s+week|next\s+week|this\s+month|last\s+month))?$/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		# "appointments for today" names a period, not an app.
		if (length $who && $who !~ /^(?:today|tomorrow|yesterday|this\s+week|last\s+week|next\s+week|this\s+month|last\s+month|the\s+week)$/) {
			$args->{'app'} = $who;
			$filtered = 1;
		}
	}
	# A status or type named in the question.
	$args->{'status'} = $1 if $low =~ /\bstatus\s+([a-z][a-z _-]*?)(?:\s+(?:today|tomorrow|yesterday|this\s+week))?$/;
	$args->{'type'} = $1 if $low =~ /\btype\s+([a-z][a-z _-]*?)(?:\s+(?:today|tomorrow|yesterday|this\s+week))?$/;
	# The period list itself, and a bare filtered list.
	if ($filtered || length $period
		|| $low =~ /\b(?:list|show|read)\b.*\b(?:appointments?|meetings?|events?|calendar|schedule)\b/) {
		$args->{'period'} = 'today' unless length $period;
		return { mode => 'list', %{ $args } };
	}
	return undef;
}

sub voice_funnel_appointments_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_appointments_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_appointments_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'appointments', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a studio-shaped question into guide_studio_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the Studio engine and its saved libraries: the last song and the song
# list, the transport's state/position/tempo/loop, the engine's state,
# the (unmeasured) latency line, the effect palette and one effect's
# controls, the saved pedalboards and master racks, and three settings
# with a real read. It declines, so their own lanes keep them: music
# playback, queue, outputs and the player equalizer (music_query and
# the media answer), volume (the sound app), synth presets and patches
# (the Synth panel), bare and named transport (the transport and
# play_music lanes), "load my last song" and measuring the latency
# (the media answer's studio lanes), people, travel and appointment
# shapes, and every command (the staged studio transport and latency
# actions are planned on the Guide screen by studio_intent_plan; an
# effect-control command has no staged action and declines there too).
sub _voice_funnel_studio_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# Volume is the sound app's.
	return undef if $low =~ /\bvolume\b/;
	# The Music player's own shapes: queue, outputs, now playing, and
	# its equalizer preset.
	return undef if $low =~ /\bqueue\b|\boutputs?\b|\bspeakers?\b|\brooms?\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+playing\b/
		|| $low =~ /\bwhat\s+song\s+is\s+(?:this|that|playing)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:this|that)\s+(?:song|track)\b/;
	return undef if $low =~ /\bequali[sz]er\b/ && $low !~ /\bstudio\s+(?:effect|palette|effects?)\b/;
	# The Synth panel owns its presets and patches.
	return undef if $low =~ /\bsynth\b|\bpresets?\b.*\bsynth\b|\bpatches?\b/;
	# Bare or named transport is the transport lane's imperative.
	return undef if $low =~ /^(?:please\s+)?(?:play|pause|resume|stop|toggle|skip|next|previous|prev)\b/;
	return undef if $low =~ /\bplay\b/ && $low !~ /\bplaying\b/;
	# "Load my last song" and measuring the latency are the media
	# answer's own studio lanes.
	return undef if $low =~ /\bload\b.*\blast\s+song\b/;
	return undef if $low =~ /^(?:please\s+)?(?:measure|check|run|test)\b.*\blatency\b/;
	# People, travel and appointment shapes are their own parsers'.
	return undef if $low =~ /\bbirthdays?\b|\broster\b|\bcontacts?\b|\brelationships?\b|\bmy\s+people\b/;
	return undef if $low =~ /\bfixes\b|\bmeasured\s+places\b|\btravel(?:led|ling)\b|\btraveled\b/;
	return undef if $low =~ /\bappointments?\b|\bcalendar\b|\bagenda\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:set|turn|switch|bypass|un-?bypass|add|remove|enable|disable|boost|cut|seek|go|send|route|start|make|change|choose)\b/;
	return undef if $low =~ /\b(?:bypass|un-?bypass|stomp)\b/;
	# Recording, exporting and takes are engine-heavy panel work.
	return undef if $low =~ /\b(?:record|export|bounce|render|takes?|clips?|drums?)\b/
		&& $low !~ /\b(?:saved|pedalboards?|master\s+racks?|transport|engine|latency)\b/;

	# The trigger: an explicit studio word, or one of the saved
	# libraries' own distinctive nouns.
	my $studio = $low =~ /\bstudio\b/ ? 1 : 0;
	my $library = $low =~ /\bpedalboards?\b|\bmaster\s+racks?\b/ ? 1 : 0;
	my $engine_word = $low =~ /\baudio\s+engine\b/ ? 1 : 0;
	return undef unless $studio || $library || $engine_word;

	# Settings state, asked as a question.
	if ($studio && $low =~ /\bchannel\s+count\b/) {
		return { mode => 'setting', setting => 'channel_count' };
	}
	if ($library && $low =~ /\bpedal(?:board)?\s+zoom\b/) {
		return { mode => 'setting', setting => 'pedal_zoom' };
	}
	if ($studio && $low =~ /\blatency\s+hint\b/) {
		return { mode => 'setting', setting => 'latency_hint' };
	}

	# The last song, and the saved song list.
	if ($studio && $low =~ /\blast\s+(?:studio\s+)?song\b/
		|| $low =~ /\bwhat\s+song\s+was\s+(?:open|loaded)\s+last\b.*\bstudio\b/
		|| $low =~ /\bstudio\s+song\s+that\s+was\s+open\s+last\b/) {
		return { mode => 'last_song' };
	}
	if ($studio && ($low =~ /\bstudio\s+songs?\b/ || $low =~ /\bsongs?\b.*\bstudio\b/)
		&& $low !~ /\bhow\s+far\b|\btempo\b|\bbpm\b/) {
		my $q;
		$q = $1 if $low =~ /\b(?:matching|search(?:ing)?\s+for|containing|named)\s+(.+?)$/;
		my $args = { mode => 'songs' };
		$args->{'q'} = $q if defined $q && length $q;
		return $args;
	}

	# The transport: state, position, tempo, signature and loop.
	if ($studio && ($low =~ /\bstudio\s+transport\b/
		|| $low =~ /\btransport\b.*\bstudio\b/
		|| $low =~ /\bhow\s+far\b.*\binto\b.*\bstudio\b/
		|| $low =~ /\b(?:what\s+)?(?:bpm|tempo)\b.*\bstudio\b/
		|| $low =~ /\bstudio\b.*\b(?:bpm|tempo|loop)\b/
		|| $low =~ /\bis\s+(?:the\s+)?studio\s+(?:transport|song)\s+(?:playing|paused|stopped|running)\b/)) {
		return { mode => 'transport' };
	}

	# The latency line (never a measurement: that command declined above).
	if ($studio && $low =~ /\blatency\b/
		&& $low =~ /\b(?:what|how|is|are|stored|delay|round[- ]trip)\b/) {
		return { mode => 'latency' };
	}

	# The engine itself.
	if ($low =~ /\baudio\s+engine\b/
		|| ($studio && $low =~ /\bengine\b/ && $low =~ /\b(?:state|status|running|backend|device|what|which|is)\b/)) {
		return { mode => 'engine' };
	}

	# One effect's controls, by name or place in the palette.
	if ($low =~ /\beffect\s+(?:number\s+)?(\d+)\b/) {
		return { mode => 'effect', index => $1 } if $studio || $library;
	}
	if ($low =~ /\b(first|second|third|fourth|fifth)\s+effect\b/) {
		my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
		return { mode => 'effect', index => $ordinal{$1} } if $studio || $library;
	}
	if ($studio && $low =~ /\bcontrols?\b.*\b(?:effect|pedal)\b/
		|| $low =~ /\b(?:effect|pedal)\s+(?:controls?|knobs?)\b.*\bstudio\b/) {
		my $name;
		$name = $1 if $low =~ /\b(?:the|a|an)\s+([a-z][a-z ]*?)\s+(?:effect\s+)?controls?\b/;
		$name = $1 if !defined $name && $low =~ /\bcontrols?\s+(?:of|for)\s+(?:the\s+)?([a-z][a-z ]*?)(?:\s+effect)?(?:\s+in\s+studio)?$/;
		$name =~ s/^\s+|\s+$//g if defined $name;
		$name = undef if defined $name && $name =~ /^(?:the|a|an|studio|effect)$/;
		my $args = { mode => 'effect' };
		$args->{'name'} = $name if defined $name && length $name;
		return $args;
	}

	# The palette as a list.
	if (($studio && $low =~ /\b(?:effects?|palette|pedals?)\b/)
		&& $low =~ /\b(?:which|what|list|show|available|offer|palette)\b/) {
		return { mode => 'effects' };
	}

	# The saved libraries: one board or rack, or the list.
	if ($low =~ /\bmaster\s+racks?\b/) {
		if ($low =~ /\bmaster\s+rack\s+(?:number\s+)?(\d+)\b/) {
			return { mode => 'rack', index => $1 };
		}
		if ($low =~ /\b(first|second|third|fourth|fifth)\s+(?:master\s+)?rack\b/) {
			my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
			return { mode => 'rack', index => $ordinal{$1} };
		}
		if ($low =~ /\bmaster\s+rack\s+(?:called|named)\s+(.+?)$/
			|| $low =~ /\bwhat(?:'s| is)\s+in\s+(?:the\s+)?(.+?)\s+master\s+rack\b/
			|| $low =~ /\b(?:read|show|list)\b.*\b(.+?)\s+master\s+rack\b/) {
			my $name = $1;
			$name =~ s/^\s+|\s+$//g;
			$name =~ s/^(?:the|a|an|saved)\s+//;
			$name =~ s/\s+(?:chain|effects?)$//;
			return { mode => 'rack', name => $name } if length $name;
		}
		return { mode => 'master_racks' };
	}
	if ($low =~ /\bpedalboards?\b/) {
		if ($low =~ /\bpedalboard\s+(?:number\s+)?(\d+)\b/) {
			return { mode => 'pedalboard', index => $1 };
		}
		if ($low =~ /\b(first|second|third|fourth|fifth)\s+pedalboard\b/) {
			my %ordinal = (first => 1, second => 2, third => 3, fourth => 4, fifth => 5);
			return { mode => 'pedalboard', index => $ordinal{$1} };
		}
		if ($low =~ /\bpedalboard\s+(?:called|named)\s+(.+?)$/
			|| $low =~ /\bwhat(?:'s| is)\s+in\s+(?:the\s+)?(.+?)\s+pedalboard\b/
			|| $low =~ /\b(?:read|show|list)\b.*\b(.+?)\s+pedalboard\b/) {
			my $name = $1;
			$name =~ s/^\s+|\s+$//g;
			$name =~ s/^(?:the|a|an|saved)\s+//;
			$name =~ s/\s+(?:chain|inserts?)$//;
			return { mode => 'pedalboard', name => $name } if length $name;
		}
		return { mode => 'pedalboards' };
	}

	# The studio as a whole.
	if ($studio && $low =~ /\bstudio\s+(?:status|state|summary)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_studio_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_studio_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_studio_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'studio', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a synth-shaped question into guide_synth_answer arguments, or
# undef when the shape does not settle. This parser is reads only, over
# the Synth preset library: the instruments and their sounds, sounds
# matching words, one named sound, and one named sound's named control
# or all its knobs. It declines, so their own lanes keep them: music
# playback (play, pause, stop, skip, next track, what's playing),
# Studio transport, pedals, routing and recording, volume (the sound
# app), the sound chosen in the open Synth window (window-local state
# with no server source), and every command - choosing a sound or
# turning a knob has no staged synth action, so synth_intent_plan
# declines it on the Guide screen. The synth_query tool still answers
# the shaped forms when the model calls it.
sub _voice_funnel_synth_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[.!?]+\s*$//;
	return undef unless length $low;

	# Volume is the sound app's, never a synth control read here.
	# Stage scenes are the stage lane's, not synth presets.
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bvolume\b/;
	# The Sound panel's own device reading - its outputs, inputs, speakers,
	# microphones, house channels, named sound targets, the house level and
	# the panel's own status - is the sound lane's, not a preset read. A
	# synth question about a named sound or its knobs never carries these
	# device words, so the decline is narrow.
	return undef if $low =~ /\b(?:outputs?|inputs?|speakers?|microphones?|mics?|channels?|house\s+level)\b/;
	return undef if $low =~ /\bsound\s+targets?\b/;
	return undef if $low =~ /\bsound\s+(?:status|setup|overview)\b/;
	# Studio transport, pedals, routing and recording are Studio lanes.
	return undef if $low =~ /\b(?:studio|transport|pedalboards?|pedals?|bounce|mixer|routing|recording|recorded)\b/;
	# Music playback and its library shapes are the music lanes'.
	return undef if $low =~ /\bepisodes?\b|\bqueue\b|\bplaylist\b|\bartist\b|\balbum\b/;
	return undef if $low =~ /^(?:please\s+)?(?:play|pause|resume|stop|toggle|skip|next|previous|prev)\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+playing\b/
		|| $low =~ /\bwhat\s+(?:song|track)\s+is\b/
		|| $low =~ /\bnext\s+(?:song|track)\b/;
	# The open window's chosen sound, octave, arpeggiator, sequencer,
	# mono, glide and MIDI-learn state live in that window; no server
	# source backs a spoken read of them.
	return undef if $low =~ /\bcurrently\s+(?:loaded|selected|chosen|set)\b|\bcurrent\s+(?:preset|sound|patch)\b|\bwhat\s+preset\s+(?:is|am i)\b|\bwhat\s+sound\s+(?:is|am i)\b|\bwhich\s+(?:preset|sound)\s+(?:is|am i)\b/;
	return undef if $low =~ /\b(?:arpeggiator|sequencer|midi\s+learn)\b.*\b(?:on|off|set|speed|rate|pattern|octaves?|playing)\b/
		&& $low !~ /\b(?:how many|list|show|which|what sounds|what presets)\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:set|turn|switch|change|load|select|choose|use|make|put|raise|lower|boost|cut|enable|disable)\b/;

	my $clean_name = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/\s+(?:please|now|today)$//;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^(?:the\s+)//;
		$v =~ s/\s+(?:synth\s+)?(?:preset|sound|patch)$//;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $control_word = '(?:filter\s+(?:cutoff|envelope|env|attack|decay|sustain|release|type|q)|oscillator\s+[12]\s+detune|osc[12]\s+detune|lfo\s+(?:rate|pitch|cutoff|speed)|cutoff|resonance|attack|decay|sustain|release|detune|drive|transpose|damping|brightness|waveform|voices?)';

	# One named sound's named control, asked as a reading.
	if ($low =~ /\b($control_word)\b.*\b(?:of|for|in|on)\s+(.+?)$/) {
		my $control = $1;
		my $name = $clean_name->($2);
		return { mode => 'control', control => $control, name => $name } if length $name;
	}
	if ($low =~ /\b(?:what(?:'s| is)|the)\s+($control_word)\b.*\b(?:of|for|in|on)\s+(.+?)$/) {
		my $control = $1;
		my $name = $clean_name->($2);
		return { mode => 'control', control => $control, name => $name } if length $name;
	}
	# All of one sound's knob values.
	if ($low =~ /\b(?:knobs?|all values|control values)\b.*\b(?:of|for)\s+(.+?)$/) {
		my $name = $clean_name->($1);
		return { mode => 'controls', name => $name } if length $name;
	}
	# One sound's counts over the library.
	if ($low =~ /\bhow\s+many\s+(?:synth\s+)?(?:sounds?|presets?|instruments?|families)\b/) {
		return { mode => 'counts' };
	}
	# The instruments themselves.
	if ($low =~ /\bsynth\b.*\b(?:instruments?|families)\b/
		|| ($low =~ /\b(?:which|what|list|show)\b.*\binstruments?\b/ && $low =~ /\bsynth\b/)) {
		return { mode => 'families' };
	}
	# One instrument's sounds.
	if ($low =~ /\b(?:sounds?|presets?)\s+(?:are\s+there\s+|are\s+|is\s+)?(?:in|under|of)\s+(?:the\s+)?(.+?)(?:\s+(?:family|instrument))?$/
		|| $low =~ /\bwhat\s+(?:sounds?|presets?)\s+does\s+(.+?)\s+have\b/
		|| $low =~ /\b(.+?)\s+(?:family|instrument)\b.*\b(?:sounds?|presets?)\b/) {
		my $name = $clean_name->($1);
		return { mode => 'family', family => $name } if length $name && $name !~ /^(?:synth|the synth)$/;
	}
	# Sounds matching words.
	if ($low =~ /\b(?:find|search(?:\s+for)?|looking\s+for)\b.*?\b(?:presets?|sounds?)\s+(?:called\s+|named\s+|matching\s+|for\s+|like\s+)?(.+?)$/
		|| $low =~ /\b(?:presets?|sounds?)\s+(?:called|named|matching)\s+(.+?)$/) {
		my $q = $clean_name->($1);
		$q =~ s/^(?:a\s+|an\s+|the\s+)//;
		return { mode => 'presets', q => $q } if length $q;
	}
	# One named sound read whole.
	if ($low =~ /\bwhat\s+does\s+(.+?)\s+sound\s+like\b/) {
		my $name = $clean_name->($1);
		return { mode => 'preset', name => $name } if length $name;
	}
	if ($low =~ /\b(?:tell\s+me\s+about|describe|read|what\s+is|what(?:'s))\s+(?:the\s+)?(.+?)(?:\s+(?:synth\s+)?(?:preset|sound|patch))?$/) {
		my $name = $clean_name->($1);
		$name =~ s/\s+sounds?$//;
		return { mode => 'preset', name => $name }
			if length $name && $low =~ /\b(?:synth|preset|sound|patch)\b/
			&& $name !~ /^(?:the\s+)?synth$/ && $name !~ /^in\b/ && $name !~ /\blibrary\b/
			&& $name !~ /\b(?:sounds|presets) (?:are|in|does)\b/;
	}
	# The sounds as a list, and the library as a whole.
	if ($low =~ /\b(?:list|show)\b.*\b(?:synth\s+)?(?:presets?|sounds?)\b/
		|| $low =~ /\bwhat\s+(?:presets?|sounds?)\s+(?:are\s+)?(?:there|in the synth)\b/) {
		return { mode => 'presets' };
	}
	if ($low =~ /\bsynth\s+(?:library|status|summary)\b/
		|| $low =~ /\b(?:library|status|summary)\b.*\bsynth\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_synth_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_synth_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_synth_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'synth', mode => $params->{'mode'}, speech => $r->{'speech'} };
}


# Turn a phone-shaped question into guide_phone_answer arguments, or undef
# when the shape does not settle. The decline list is deliberate:
# - chat/text shapes stay with the chat lane (its sibling subagent owns
#   texting): send/text/message/chat/sms words decline here;
# - who-a-person-is shapes stay with People/person: "who is X", the roster,
#   contacts and my people decline - a person named in a calls-from/by
#   shape is used only to find their number through the phone's own
#   contact helper inside guide_phone_answer;
# - last-saw shapes stay history's: "when did I last talk/call X";
# - commands never become reads: dial/call/ring/turn on screening/arm/
#   block/hang up stay with the staged phone actions and
#   help::phone_intent_plan. This parser only reads, and never places a
#   call.
# Claimed: recent calls, who called, the call log, missed calls, callers
# still waiting for a call back, voicemail, screened calls and the words a
# caller left, the screening switch's state, whether a call is up now, and
# calls from a named person or number.
sub _voice_funnel_phone_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# Chat texting is the chat lane's, not a phone read.
	return undef if $low =~ /\b(?:send|sent)\b.*\b(?:text|message|sms|chat)\b/
		|| $low =~ /\b(?:text|message|chat)\s+(?:to\s+)?[a-z0-9+]/ && $low !~ /\bvoicemail\b/
		|| $low =~ /\bsms\b/;
	# People owns who a person is; a phone lookup by name is only the
	# calls-from shape below, which names no who-is question.
	return undef if $low =~ /\bwho\s+(?:is|are)\b(?!\s+waiting\b)/
		|| $low =~ /\broster\b|\bcontacts?\b|\bmy\s+people\b|\brelationships?\b/;
	# Devices waiting to join the house are the Security lane's, not
	# callers waiting for a call back.
	return undef if $low =~ /\bwaiting\s+to\s+join\b/;
	# History keeps last-saw / talked shapes.
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+last\b/
		|| $low =~ /\blast\s+(?:saw|seen|talk(?:ed)?(?:\s+to)?|spoke|call(?:ed)?)\b.*\b(?:when|how long)\b/
		|| $low =~ /\bhow\s+many\s+times\b.*\bcall/;
	# Other panels' shapes.
	return undef if $low =~ /\b(?:weather|forecast|temperature|rain)\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|notes?|tasks?|headlines?)\b/;
	return undef if $low =~ /\bphotos?\b|\bappointments?\b|\bmeetings?\b|\bbirthdays?\b/;
	# Commands never become reads here. The screening-state question is a
	# read and is claimed below before this decline can see it.
	my $screening_read = $low =~ /\bcall\s+screening\b/
		&& $low =~ /^\s*(?:is|are|was|were|what|how)\b/;
	return undef if !$screening_read
		&& $low =~ /^(?:please\s+)?(?:call|dial|ring|phone|send|turn|switch|start|stop|enable|disable|arm|block|unblock|hang\s+up|answer|reject|connect|route)\b/;

	# The trigger shapes, each settling on one read mode.
	# Callers still waiting for a call back.
	if ($low =~ /\bwaiting\b.*\bcall\s*back\b|\bwaiting\b.*\bcallback\b/
		|| $low =~ /\bwho\s+is\s+waiting\b/) {
		return { mode => 'waiting' };
	}
	# The screening switch's state.
	if ($low =~ /\bcall\s+screening\b/ || $low =~ /\bis\s+screening\s+(?:on|off)\b/) {
		return { mode => 'screening' };
	}
	# Whether a call is up now.
	if ($low =~ /\bam\s+(?:i|we)\s+on\s+a\s+call\b/
		|| $low =~ /\bwho\s+am\s+(?:i|we)\s+talking\s+to\s+now\b/
		|| $low =~ /\btalking\s+now\b/
		|| $low =~ /\bcall\s+(?:up|ongoing|in\s+progress)\b/
		|| $low =~ /\bis\s+anyone\s+on\s+a\s+call\b/) {
		return { mode => 'current' };
	}
	# Screened calls and the words their callers left.
	if ($low =~ /\bscreened\s+calls?\b/
		|| $low =~ /\bwhat\s+did\s+the\s+caller\s+(?:say|said)\b/
		|| $low =~ /\bcaller'?s?\s+(?:words|saying)\b/) {
		return { mode => 'screened' };
	}
	# Voicemail.
	if ($low =~ /\bvoicemails?\b/) {
		return { mode => 'voicemail' };
	}
	# Missed calls, listed or counted.
	if ($low =~ /\bmissed\s+calls?\b/ || $low =~ /\bunanswered\s+calls?\b/) {
		return { mode => 'counts' } if $low =~ /\bhow\s+many\b/;
		return { mode => 'missed' };
	}
	if ($low =~ /\bhow\s+many\s+calls?\b/) {
		return { mode => 'counts' };
	}
	# Calls by a person or a number.
	my $args = {};
	my $digits;
	$digits = $1 if $low =~ /(\+?1?[\s().-]*\d[\d\s().-]{6,}\d)\s*$/;
	$digits = undef unless defined $digits && $digits =~ /\d/;
	if (defined $digits) {
		my $clean = $digits;
		$clean =~ s/\D+//g;
		$args->{'number'} = $clean if length $clean >= 7;
	}
	if (!length($args->{'number'} // '') && $low =~ /\bcalls?\s+(?:from|by|with)\s+(.+?)\s*$/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		$who =~ s/\s+(?:today|yesterday|tonight|this\s+week|last\s+week)$//;
		if (length $who && $who !~ /^(?:today|yesterday|missed|voicemail)$/
			&& $low !~ /\bhow\s+many\s+times\b/) {
			$args->{'person'} = $who;
		}
	}
	if (length($args->{'person'} // '') || length($args->{'number'} // '')) {
		return { mode => 'search', %{ $args } };
	}
	# Recent calls, who called, and the call log itself.
	if ($low =~ /\brecent\s+calls?\b/
		|| $low =~ /\bwho\s+called\b/
		|| $low =~ /\bcall\s+log\b/
		|| $low =~ /\blast\s+calls?\b/
		|| $low =~ /^\s*(?:list|show|read|check)\b.*\bcalls?\b/) {
		return { mode => 'recent' };
	}
	return undef;
}

sub voice_funnel_phone_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_phone_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_phone_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'phone_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a chat-shaped question into guide_chat_answer arguments, or undef
# when the shape does not settle. Its decline list is the boundaries:
# - email: any e-mail/inbox/mailbox/letter shape stays email_query's;
# - pen: pen, persona, character and room shapes stay pen's (the Chat
#   panel's Rooms/dial sections are not this tool's conversations);
# - phone calls: call/called/calling/dial/voicemail/ring shapes stay
#   phone's - a "text" is chat, a "call" never is;
# - who-is-person: who is X, what's X's phone/birthday, how old - the
#   person and history tools keep those, even with a name in them;
# - history last-saw and people roster/birthday shapes;
# - every command: send/text X saying..., read X's texts aloud (on/off),
#   mark... - writes stay with chat_intent_plan's staged actions;
# - a bare "what did X send me" with no chat/text/message word anywhere:
#   the channel is ambiguous, so it declines rather than guessing chat.
# Claimed: chats/conversations/messages/texts questions naming a list,
# the latest, unread counts, a word search, one conversation with a named
# person read whole, "what did X send/say ... by chat/text", and whether
# a named person's texts are read aloud.
sub _voice_funnel_chat_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' exact shapes, first ---
	# (The word "email" in the person name Email Test is not the email lane.)
	return undef if $low =~ /\be-?mails?\b(?!\s+test\b)|\binbox\b|\bmailbox\b|\bletters?\b/;
	return undef if $low =~ /\bpen\b|\bpersona\b|\bpersonas\b|\bcharacters?\b|\brooms?\b/;
	return undef if $low =~ /\bvoicemail\b|\bphone\s+call\b|\bcall(?:ed|ing|s)?\b.*\b(?:him|her|them|phone)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:call|dial|ring)\b/;
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+(?:last|call)\b|\blast\s+(?:saw|seen|spoke|talk(?:ed)?)\b/;
	return undef if $low =~ /\bwho\s+is\b|\bwho\s+was\b/;
	return undef if $low =~ /\bwhat(?:'s| is)\s+.+?'s\s+(?:phone|number|birthday|email|age)\b/;
	return undef if $low =~ /\bhow\s+old\s+is\b|\bbirthdays?\b|\broster\b|\brelationship\b/;
	return undef if $low =~ /\bwhat\s+(?:do|have)\s+(?:i|we)\s+(?:have|got)\b.*\b(?:today|tomorrow)\b/;
	return undef if $low =~ /\b(?:weather|forecast|temperature|rain|steps|weight)\b/;
	return undef if $low =~ /\b(?:my|our)\s+(?:notes?|tasks?)\b|\bappointments?\s+(?:today|tomorrow)\b/;
	return undef if $low =~ /\b(?:photos?|pictures?|gallery|albums?|songs?|music|singers?)\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:send|text|message)\b.*\b(?:saying|say|that\s+says)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:send|text|message)\s+(?:a\s+|an\s+|the\s+)?(?:chat|text|message|sms)\b/;
	return undef if $low =~ /\bread\b.*\btexts?\s+aloud\b|\btexts?\s+aloud\b.*\b(?:on|off|when)\b|\bturn\s+(?:on|off)\b.*\baloud\b/;
	return undef if $low =~ /^(?:please\s+)?(?:stop|start|turn|don'?t|do\s+not)\b.*\baloud\b/;
	return undef if $low =~ /\breading\b.*\btexts?\s+aloud\b/ && $low !~ /^(?:are|is|whose|what)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:mark|delete|remove|clear)\b.*\b(?:chat|chats|messages?|texts?)\b/;

	# The read-aloud state question is a read, with or without a person.
	if ($low =~ /\btexts?\b[^.]*\baloud\b|\baloud\b.*\btexts?\b|\bread\s+aloud\b/) {
		my $person;
		$person = $1 if $low =~ /\b(?:are|is)\s+(.+?)'s\s+(?:incoming\s+)?texts?\s+(?:read\s+)?aloud\b/;
		$person = $1 if !defined $person && $low =~ /\b(?:does|do)\s+(?:i|we)\s+read\s+(.+?)'s\s+texts?\s+aloud\b/;
		my $args = { mode => 'read_aloud' };
		if (defined $person && length $person) {
			$person =~ s/^(?:the\s+)//;
			$args->{'person'} = $person;
		}
		return $args;
	}

	my $has_chat_word = $low =~ /\b(?:chats?|conversations?|texts?|messages?|sms)\b/ ? 1 : 0;

	# "what did X send/say me by chat" - chat context must settle it.
	my $person;
	if ($low =~ /\bwhat\s+(?:did|has|have)\s+(.+?)\s+(?:send|say|text|message|write)\b/) {
		return undef unless $has_chat_word;
		$person = $1;
		$person =~ s/^(?:the\s+)//;
		$person =~ s/\s+(?:to\s+)?(?:me|us)$//;
		return { mode => 'person', person => $person };
	}
	if ($low =~ /\b(?:anything|what)\s+(?:did|has)\s+(.+?)\s+(?:send|say)\s+(?:me|us)\b/) {
		return undef unless $has_chat_word;
		$person = $1;
		$person =~ s/^(?:the\s+)//;
		return { mode => 'person', person => $person };
	}

	# Word search over chats.
	if ($low =~ /\bsearch\b.*\b(?:chats?|conversations?|texts?|messages?)\b/
		|| $low =~ /\bfind\b.*\b(?:chats?|messages?|texts?)\b.*\b(?:about|mentioning|saying|for)\b/
		|| $low =~ /\bwhich\s+(?:chat|message|text)\b.*\b(?:mentions?|says?|about)\b/) {
		my $q;
		$q = $1 if $low =~ /\b(?:search|find)\b.*?\b(?:for|about|mentioning|saying)\s+(.+?)$/;
		$q = $1 if !defined $q && $low =~ /\b(?:mentions?|says?|about)\s+(.+?)$/;
		return undef unless defined $q && length $q;
		$q =~ s/^(?:the\s+words?\s+)//;
		$q =~ s/\s+in\s+(?:my\s+|the\s+)?(?:chats?|texts?|messages?|conversations?)\s*$//;
		$q =~ s/\s+(?:by|in|on)\s+(?:chat|text|sms)\s*$//;
		return undef unless length $q;
		return { mode => 'search', q => $q };
	}

	# Unread.
	if ($low =~ /\bunread\s+(?:chats?|conversations?|messages?|texts?)\b/
		|| $low =~ /\bhow\s+many\s+unread\b.*\b(?:chats?|messages?|texts?)\b/) {
		my $args = { mode => 'unread' };
		if ($low =~ /\bwith\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
			my $who = $1;
			$who =~ s/^(?:the\s+)//;
			$args->{'person'} = $who if length $who && $who !~ /^(?:unread|any|a|the)$/;
		}
		return $args;
	}

	# Counts.
	if ($low =~ /\bhow\s+many\s+(?:chats?|conversations?|messages?|texts?)\b/
		|| $low =~ /\bchats?\s+counts?\b/) {
		return { mode => 'counts' };
	}

	# One conversation with a named person, read whole.
	if ($low =~ /\bread\b.*\b(?:chat|conversation)\b.*\bwith\b\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		return { mode => 'read', person => $who } if length $who;
	}
	if ($low =~ /\b(?:chat|conversation|thread)\s+with\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		return { mode => 'person', person => $who } if length $who;
	}
	if ($low =~ /\bchats?\s+with\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/) {
		my $who = $1;
		$who =~ s/^(?:the\s+)//;
		return { mode => 'person', person => $who } if length $who;
	}

	# The latest chat/message/text, overall or with/from a person.
	if ($low =~ /\blatest\s+(?:chat|message|text|conversation)\b/) {
		my $args = { mode => 'latest' };
		my $who;
		$who = $1 if $low =~ /\bwith\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/;
		$who = $1 if !defined $who && $low =~ /\bfrom\s+(.+?)(?:\s+(?:by|in|on)\s+(?:chat|text|sms).*|$)/;
		if (defined $who && length $who) {
			$who =~ s/^(?:the\s+)//;
			$args->{'person'} = $who;
		}
		return $args;
	}

	# The conversation list.
	if ($low =~ /\b(?:list|show|read)\b.*\b(?:chats?|conversations?)\b/
		|| $low =~ /\bmy\s+(?:chats?|conversations?|recent\s+chats?|recent\s+conversations?)\b/
		|| $low =~ /\brecent\s+(?:chats?|conversations?)\b/
		|| $low =~ /\bwhat\s+chats?\b.*\b(?:have\s+i|do\s+i)\b/) {
		return { mode => 'list' };
	}
	return undef;
}

sub voice_funnel_chat_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_chat_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_chat_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'chat', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an embedded-shaped question into guide_embedded_answer arguments, or
# undef when the shape does not settle. Its decline list is the boundaries:
# - host battery: laptop/computer/phone/this-machine battery shapes (and a
#   bare battery question with no board word) stay the power app's - this
#   tool reads watches, decks and boards;
# - house rooms: temperature/climate/humidity/lights shapes stay the house
#   app's - the rooms guessed here are only the grids a watch or deck shows;
# - people presence: who/where-is-X, is-X-home and last-saw shapes stay
#   people's and travel's, with or without an online word;
# - every command: turn the flashlight on, start an NFC scan, set a room
#   count, pair a device - writes stay with embedded_intent_plan's staged
#   actions, and firmware sends decline there outright (status only here);
# - a bare "is it online / how is its battery" with no board word: the
#   device does not settle, so it declines rather than guessing.
# Claimed: board/watch/deck/pico battery (one named, all, or the lowest),
# online presence of a named board, room counts, firmware status, the
# honest no-state answers for the torch and NFC, and board lists/counts.
sub _voice_funnel_embedded_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	my $has_board_word = $low =~ /\b(?:watch|watches|deck|decks|teletype|boards?|pico|microcontroller|firmware|ota)\b/ ? 1 : 0;

	# --- declines: the neighbours' exact shapes, first ---
	# Paired devices are the Security panel's roster, not boards.
	# The Stage panel's scenes and its device registry are the stage lane's,
	# not embedded boards ("list my stage devices" must not read as boards).
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bpaired\s+devices?\b|\bdevices?\s+(?:is|are)\s+paired\b|\bis\s+.+?\s+paired\b/;
	return undef if $low =~ /\b(?:laptop|computer|desktop)\b.*\bbattery\b|\bbattery\b.*\b(?:laptop|computer|desktop)\b/;
	return undef if $low =~ /\bphone'?s?\s+battery\b|\b(?:my|the)\s+(?:laptop'?s?|computer'?s?|phone'?s?)\s+battery\b/;
	return undef if $low =~ /\bthis\s+(?:machine|computer|pc|laptop)\b.*\bbattery\b/;
	return undef if $low =~ /\b(?:temperature|degrees?|climate|humidity|thermostat)\b/;
	return undef if $low =~ /\blights?\b.*\b(?:room|kitchen|bedroom|hall|house)\b|\broom\s+lights?\b/;
	return undef if $low =~ /\bwho\s+is\b|\bwhere\s+is\b|\bwho'?s\s+(?:home|online|there|awake)\b/;
	return undef if $low =~ /\bis\s+(?!the\s+(?:watch|deck|board|pico|teletype)\b).+\bhome\b/;
	return undef if $low =~ /\bwhen\s+did\s+(?:i|we)\s+(?:last|see|last\s+see)\b|\blast\s+(?:saw|seen)\b/;
	return undef if $low =~ /\bhow\s+old\s+is\b|\bbirthdays?\b|\broster\b/;
	return undef if $low =~ /\bweather|forecast|my\s+(?:notes?|tasks?)\b|\bappointments?\s+(?:today|tomorrow)\b/;
	# Commands never become reads here, and a firmware send never becomes
	# anything here: status questions claim ota below, sends decline.
	return undef if $low =~ /\b(?:update|upgrade|flash|install|push|send)\b[^.]*\b(?:firmware|ota)\b/;
	return undef if $low =~ /\b(?:firmware|ota)\b[^.]*\b(?:update|upgrade|flash|install|push|send)\b/;
	return undef if $low =~ /^(?:please\s+)?(?:can\s+you\s+|could\s+you\s+|would\s+you\s+)?(?:turn|switch|set|send|update|upgrade|install|flash|push|pair|start|stop|put|enable|disable|restart|reboot)\b/;
	return undef if $low =~ /\b(?:turn|switch|set)\b[^.]*\b(?:flashlight|torch|nfc|rooms?)\b.*\b(?:on|off)\b|\bset\b[^.]*\bshow\s+\d+\s+rooms?\b/;

	my $clean_name = sub {
		my ($n) = @_;
		return undef unless defined $n;
		$n =~ s/^\s+|\s+$//g;
		$n =~ s/^(?:the|my)\s+//;
		$n =~ s/^(?:is|are|was|were|does|do|what|how|which)\s+//;
		$n =~ s/\s+(?:battery|online|firmware|ota|show|shows|have|has|running|on|off|awake|up|there)\s*$//;
		$n =~ s/\s+(?:please|now)\s*$//;
		$n =~ s/^\s+|\s+$//g;
		return length $n ? $n : undef;
	};

	# The torch and NFC hold no state to read; a state question settles on
	# the honest answer, a command declined above.
	if ($low =~ /\b(?:flashlight|flash\s+light|torch)\b/) {
		return { mode => 'flashlight' };
	}
	if ($low =~ /\bnfc\b/) {
		return { mode => 'nfc' };
	}

	# Firmware status, never a send (sends declined above).
	if ($low =~ /\b(?:firmware|ota)\b/) {
		my $name;
		$name = $1 if $low =~ /\b(?:is|does)\s+(.+?)'s\s+(?:firmware|ota)\b/;
		$name = $1 if !defined $name && $low =~ /\b(?:firmware|ota)\s+(?:on|for|of)\s+(.+?)$/;
		$name = $1 if !defined $name && $low =~ /\b(.+?)(?:'s)?\s+(?:firmware|ota)\b/;
		$name = $clean_name->($name);
		my $args = { mode => 'ota' };
		$args->{'name'} = $name if defined $name && $name !~ /^(?:the|my|what|which|is|does)$/;
		return $args;
	}
	if ($low =~ /\bwhat\s+version\b|\bwhich\s+version\b|\bup\s+to\s+date\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\b(?:is|does)\s+(.+?)\s+(?:running|on)\b/;
		$name = $1 if !defined $name && $low =~ /\bversion\s+(?:is|of|on)\s+(?:the\s+|my\s+)?(.+?)(?:\s+running)?$/;
		$name = $clean_name->($name);
		my $args = { mode => 'ota' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# How many rooms a watch or deck shows (the room grids, not house rooms).
	if ($low =~ /\bhow\s+many\s+rooms?\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\b(?:does|do|is|are)\s+(.+?)\s+show\b/;
		$name = $1 if !defined $name && $low =~ /\bon\s+(.+?)(?:\s+show.*|$)/;
		$name = $1 if !defined $name && $low =~ /\brooms?\s+(?:on|for)\s+(.+?)$/;
		$name = $clean_name->($name);
		my $args = { mode => 'rooms' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# Battery: the lowest, one named board, or every battery reading.
	if ($low =~ /\blowest\s+battery\b|\bwhich\b.*\blowest\b.*\bbattery\b|\bmost\s+flat\b/) {
		return { mode => 'lowest' };
	}
	if ($low =~ /\bbatter(?:y|ies)\b|\bcharge\s+left\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\b(.+?)'s\s+battery\b/;
		$name = $1 if !defined $name && $low =~ /\bbattery\s+(?:of|in|on|for)\s+(.+?)$/;
		$name = $1 if !defined $name && $low =~ /\b(?:does|do|is|has|have)\s+(?:the\s+|my\s+)?(.+?)\s+(?:have|has)\b/;
		$name = $1 if !defined $name && $low =~ /\bbattery\s+(?:is\s+)?(?:on\s+)?(?:the\s+|my\s+)?(.+?)$/;
		$name = $clean_name->($name);
		$name = undef if defined $name && ($name =~ /^(?:the\s+)?(?:watch|deck|board|pico|teletype)$/ || $name =~ /^(?:what|which|how|is|does)$/);
		my $args = { mode => 'battery' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# Presence: a named board online, or which boards are online.
	if ($low =~ /\bonline\b|\bawake\b|\breachable\b/) {
		return undef unless $has_board_word;
		my $name;
		$name = $1 if $low =~ /\bis\s+(.+?)\s+(?:online|awake|reachable|there|up)\b/;
		$name = $clean_name->($name);
		$name = undef if defined $name && $name =~ /^(?:any|anyone|anybody|everyone|everybody|all)$/;
		my $args = { mode => 'presence' };
		$args->{'name'} = $name if defined $name;
		return $args;
	}

	# Board lists and counts.
	if ($low =~ /\bhow\s+many\s+(?:boards?|watches|decks?|devices?)\b/) {
		return { mode => 'counts' };
	}
	if (($low =~ /\b(?:list|show|display)\b.*\b(?:boards?|watches|decks?|devices?)\b/)
		|| $low =~ /\bmy\s+(?:boards?|watches|decks?)\b/
		|| $low =~ /\bwhat\s+(?:boards?|watches|decks?)\b.*\b(?:have\s+i|do\s+i)\b/) {
		return { mode => 'list' };
	}
	if ($low =~ /\b(?:board|watch|deck|pico|device)\s+status\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_embedded_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_embedded_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_embedded_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'embedded', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a folders-shaped question into guide_folders_answer arguments, or
# undef when the shape does not settle. Declines, first:
# - gallery and music media shapes (photos, pictures, albums, songs,
#   tracks, playing music): those private apps have their own tools and
#   this sibling phase, and a "music folder" question stays theirs;
# - file-sealing business: seal/unseal/encrypt/decrypt/reseal/shred as a
#   verb stays with the Folders window's own commands (a "sealed file"
#   named in a listing question is still a listing);
# - office documents: spreadsheet/slides/writer shapes, and a document
#   question that is not plainly a folder listing, stay office_query's;
# - every command: create/delete/remove/move/rename/copy/archive/cancel/
#   stop/open shapes. There is no staged folders write action (job, queue
#   and space are reads), so no command is invented here;
# - the locked state: when subs::private_reachable_now() together with
#   subs::private_revealed($device) is not open, this parser declines even
#   a plainly folders-shaped question, leaving the spoken locked answer to
#   the tool when the model calls it. It never answers data while locked.
# Claimed: a job by id, the waiting queue, recent jobs, free space here or
# on a named machine, one home folder's listing, and a folders status.
sub _voice_funnel_folders_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' and every command shape, first ---
	# The IDE panel's root, unfolded folders, open tabs and file counts are
	# the ide lane's, not a home folder listing (the IDE seam).
	return undef if $low =~ /\bide\b|\beditor\b|\btree\b|\bunfolded\b|\bopen\s+tabs?\b|\btabs?\s+(?:are\s+)?open\b/;
	return undef if $low =~ /\b(?:gallery|photos?|pictures?|albums?)\b/;
	return undef if $low =~ /\b(?:music|songs?|tracks?|singers?|now\s+playing)\b|\bplay\s+(?:music|a\s+song|some\s+music)\b/;
	return undef if $low =~ /\b(?:seal|unseal|encrypt|decrypt|reseal|shred)\b/;
	return undef if $low =~ /\b(?:office|spreadsheets?|slides?)\b/;
	return undef if $low =~ /\bdocuments?\b/ && $low !~ /\bdocuments?\s+folder\b|\bfolder\b.*\bdocuments?\b|\bfiles?\s+in\s+(?:the\s+)?documents?\b|\bcontents?\s+of\s+(?:the\s+)?documents?\b|\bin\s+(?:the\s+)?documents?\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|chats?|conversations?)\b/;
	return undef if $low =~ /\b(?:weather|forecast|appointments?|my\s+(?:notes?|tasks?))\b/;
	# Saved networks/profiles are the Network app's stored record, not a
	# folder listing: "list my saved Wi-Fi networks" must not be read as
	# listing a home folder of that name (the network seam).
	return undef if $low =~ /\bsaved\b.*\b(?:networks?|profiles?)\b/;
	# Paired devices are the Security panel's roster, not a folder
	# listing: "list my paired devices" must not be read as listing a
	# home folder of that name (the security seam).
	# The Stage panel's scenes and device registry are the stage lane's,
	# not a folder listing of that name (the stage seam).
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bpaired\s+devices?\b|\bdevices?\s+(?:is|are)\s+paired\b|\bis\s+.+?\s+paired\b/;
	# The Sound panel's device reading - its outputs, inputs, speakers,
	# microphones, targets, channels and the house level - is the sound
	# lane's, not a folder listing of that name (the sound seam).
	return undef if $low =~ /\b(?:outputs?|inputs?|speakers?|microphones?|mics?|channels?|sound\s+targets?|house\s+level)\b/;
	return undef if $low =~ /\bsound\s+(?:status|setup|overview)\b/;
	# Commands never become reads here; a noun "copy/archive/cloud job"
	# question is a read and does not start with the verb forms below.
	return undef if $low =~ /^(?:please\s+)?(?:create|delete|remove|move|rename|copy|archive|cancel|stop|seal|unseal|encrypt|decrypt|shred|trash|sync|start|open|edit|play)\b/;
	return undef if $low =~ /\b(?:delete|remove|move|rename|cancel|archive)\b[^.]*\b(?:folder|file|job)s?\b/;
	return undef if $low =~ /\bcancel\b[^.]*\bjob\b|\bstop\b[^.]*\b(?:job|sync|copy|archive)\b/;
	return undef if $low =~ /\bopen\b[^.]*\b(?:folders?|files?)\s+(?:app|window)\b/;

	# Locked: decline the data shape to the tool/model (see the header).
	my $device = $meta->{'chip_id'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	return undef unless $private_open;

	# Free space, here or on a named machine.
	if ($low =~ /\bhow\s+much\s+(?:free\s+)?(?:space|room)\b.*\b(?:on|does|has|for)\s+(.+?)(?:\s+have|\s+got)?$/
		|| $low =~ /\b(?:free\s+space|disk\s+space|space|room)\s+(?:left\s+)?(?:on|for)\s+(.+?)$/
		|| $low =~ /\bspace\s+left\s+on\s+(.+?)$/) {
		my $host = $1;
		$host =~ s/^(?:the\s+machine\s+(?:called\s+)?|the\s+computer\s+(?:called\s+)?|machine\s+|computer\s+)//;
		$host =~ s/^(?:the\s+)//;
		$host =~ s/\s+(?:machine|computer|host)$//;
		return { mode => 'space', host => $host } if length $host;
		return { mode => 'space' };
	}
	if ($low =~ /\bhow\s+much\s+(?:free\s+)?(?:space|room)\b|\bfree\s+space\b|\bdisk\s+space\b/) {
		return { mode => 'space' };
	}

	# One job by id: "job <id>", "status of job <id>", "how is job <id>".
	if ($low =~ /\bjob\s+([A-Za-z0-9][A-Za-z0-9_-]{1,})$/
		|| $low =~ /\bjob\s+([A-Za-z0-9][A-Za-z0-9_-]{1,})(?:\s+(?:going|doing|status|progress)\b|\s*$)/) {
		my $id = $1;
		my %generic = map { $_ => 1 } qw(queue status list recent waiting going doing progress state jobs);
		return { mode => 'job', id => $id } if !$generic{ lc $id };
	}
	if ($low =~ /\b(?:copy|archive|cloud)(?:\s+sync)?\s+job\s+([A-Za-z0-9][A-Za-z0-9_-]{1,})$/) {
		my $id = $1;
		my %generic = map { $_ => 1 } qw(queue status list recent waiting going doing progress state jobs);
		return { mode => 'job', id => $id } if !$generic{ lc $id };
	}

	# The waiting queue, then the recent job list.
	if ($low =~ /\bqueue\b|\bpending\s+jobs?\b|\bqueued\s+jobs?\b|\bwhat\s+(?:is|jobs?\s+are)\s+(?:waiting|queued|pending)\b|\bjobs?\s+(?:are\s+)?waiting\b/) {
		return { mode => 'queue' };
	}
	if ($low =~ /\b(?:recent|latest|all|my)\s+(?:copy|archive|cloud\s+sync|sync)?\s*jobs?\b|\bjobs?\s+list\b/) {
		return { mode => 'jobs' };
	}
	if ($low =~ /\b(?:copy|archive|cloud)\s+(?:sync\s+)?jobs?\b/) {
		return { mode => 'jobs' };
	}

	# One folder's listing, named or the home folder.
	my $path;
	if ($low =~ /\bwhat(?:'s|\s+is)\s+in\s+(?:the\s+)?(.+?)$/
		|| $low =~ /\bshow\s+(?:me\s+)?(?:the\s+)?(?:contents\s+of\s+|files\s+in\s+|folders?\s+in\s+)?(.+?)$/
		|| $low =~ /\blist\s+(?:the\s+)?(?:contents\s+of\s+|files\s+in\s+|folders?\s+in\s+)?(.+?)$/
		|| $low =~ /\b(?:files?|folders?|contents)\s+in\s+(?:the\s+)?(.+?)$/) {
		$path = $1;
	}
	if (defined $path) {
		$path =~ s/^(?:my\s+|the\s+)//;
		$path =~ s/\s+folder$//;
		$path =~ s/\s+on\s+this\s+machine$//;
		$path =~ s/\s+please$//;
		if ($path =~ /^(?:folders?|files?|home|home\s+folder|contents)$/) {
			return { mode => 'list' };
		}
		return { mode => 'list', path => $path } if length $path && $path !~ /^(?:queue|jobs?|space)$/ && $path !~ /\b(?:queue|jobs?|space|status)\b/;
	}

	# A folders status question with no narrower shape above.
	if ($low =~ /\bfolders?\b/ && $low =~ /\b(?:status|happening|going|jobs?|queue|space|waiting|sync)\b/) {
		return { mode => 'status' };
	}
	if ($low =~ /^(?:what|show|list|how)\b.*\bmy\s+folders?\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_folders_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_folders_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_folders_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	# GuidePrivate contract: a revealed folders answer is ephemeral history.
	return { handled => 1, kind => 'folders', mode => $params->{'mode'}, speech => $r->{'speech'}, ($r->{'ephemeral'} ? (ephemeral => 1) : ()) };
}

# Turn a network-shaped question into guide_network_answer arguments, or
# undef when the shape does not settle. Only reads of the stored record are
# claimed. The decline list is deliberate:
# - embedded board radios (the Embedded app owns a board's own Wi-Fi),
#   weather-station shapes, and phone signal/call shapes decline here;
# - power/battery shapes decline (Power owns them);
# - live readings with no stored source decline: internet reachability
#   (a live probe), the full interface list, VPN/tailscale state, Wi-Fi
#   radio and signal, and Bluetooth power/paired/scanning state - the
#   panel shows those live, and this parser never probes;
# - every command declines: join/connect/scan/turn/toggle shapes stay with
#   help::network_intent_plan's staged actions. This parser only reads.
# Claimed: the stored status, the last applied connection (address,
# gateway, interface), the Wi-Fi name in the stored record, saved networks
# and profiles (listed, counted, or one named), the default profile, the
# management switch, the stored public-IP lookup, the public relay, and
# the JawnOS Bluetooth devices lately seen.
sub _voice_funnel_network_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' and live shapes, first ---
	# Embedded boards have their own radios in the Embedded app.
	return undef if $low =~ /\bembedded\b/
		|| $low =~ /\bboard'?s?\b.*\b(?:wi-?fi|wireless|radio|bluetooth)\b/
		|| $low =~ /\b(?:wi-?fi|wireless|radio|bluetooth)\b.*\bboard\b/;
	# Phone signal/call shapes stay with Phone.
	return undef if $low =~ /\b(?:phone|mobile|cell(?:ular)?)\s+signal\b/
		|| $low =~ /\bwho\s+called\b|\bmissed\s+calls?\b|\bvoicemails?\b|\bcall\s+log\b/;
	# Power owns power and battery.
	return undef if $low =~ /\bbattery\b|\bcharge\b|\bpower\s+(?:level|percent|percentage)\b/
		|| $low =~ /\bhow\s+much\s+power\b/;
	# Weather and weather stations stay weather's.
	return undef if $low =~ /\bweather\b|\bforecast\b|\btemperature\b|\brain\b|\bweather\s+station\b|\bstation'?s?\s+(?:radio|wi-?fi)\b/;
	# Other panels.
	return undef if $low =~ /\be-?mails?\b(?!\s+test\b)|\binbox\b|\bmailbox\b|\bchats?\b|\btexts?\b|\bmessages?\b|\bphotos?\b|\bappointments?\b|\bmeetings?\b|\bmusic\b|\bsongs?\b|\bnotes?\b|\btasks?\b/;
	# VPN and tailscale state is live only - never a stored read.
	return undef if $low =~ /\b(?:vpn|tailscale|wireguard|openvpn)\b/;
	# Internet reachability is a live probe - declined, never run here.
	return undef if $low =~ /\binternet\b/
		&& $low =~ /\b(?:up|down|reachable|working|connected|have|outage|available)\b/
		|| $low =~ /\bdo\s+(?:i|we)\s+have\s+(?:wi-?fi|internet|a\s+connection)\b/
		|| $low =~ /\bnetwork\s+(?:working|down|up)\b/;
	# Radio, signal, scanning and Bluetooth power state are live only.
	return undef if $low =~ /\bradio\b|\bsignal\b|\bscan\b/;
	return undef if $low =~ /\bbluetooth\b/
		&& $low !~ /\bbluetooth\s+devices\b|\bjawnos\s+bluetooth\b|\bble\s+devices\b/;
	# Every command declines in the fast path: joining, scanning, toggling.
	return undef if $low =~ /^(?:please\s+)?(?:connect|join|turn|switch|start|stop|enable|disable|toggle|scan|disconnect|forget|look\s+up)\b/
		|| $low =~ /\b(?:turn|switch|toggle)\b[^.]*\b(?:off|on)\b/
		|| $low =~ /\bpassword\b|\bpassphrase\b/;

	# The stored public-IP lookup (never a fresh lookup).
	if ($low =~ /\bpublic\s+ip\b|\boutward\s+(?:address|ip)\b|\bexternal\s+ip\b/) {
		return { mode => 'public_ip' };
	}
	# The public (Tailnet) relay settings.
	if ($low =~ /\bpublic\s+relay\b|\btailnet\s+relay\b|\bderp\b/) {
		return { mode => 'derp' };
	}
	# The JawnOS Bluetooth devices the bridge has lately seen.
	if ($low =~ /\bbluetooth\s+devices\b|\bjawnos\s+bluetooth\b|\bble\s+devices\b/) {
		return { mode => 'bluetooth_devices' };
	}
	# The management switch.
	if ($low =~ /\bjawnos\s+manage[sd]?\s+networking\b|\bnetwork\s+management\b|\bmanage[sd]?\s+networking\b/) {
		return { mode => 'manage' };
	}
	# The default profile.
	if ($low =~ /\bdefault\s+(?:profile|addressing|network\s+profile)\b/) {
		return { mode => 'default' };
	}
	# Saved counts before the saved list.
	if ($low =~ /\bhow\s+many\s+saved\b|\bsaved\s+(?:networks?|profiles?)\s+counts?\b/) {
		return { mode => 'counts' };
	}
	# One named saved profile.
	my $named;
	$named = $1 if $low =~ /\bprofile\s+for\s+(.+?)\s*$/;
	$named = $1 if !defined $named && $low =~ /\b(?:saved\s+network|network)(?:\s+profile)?\s+(?:named|called|for)\s+(.+?)\s*$/;
	if (defined $named) {
		$named =~ s/^(?:the\s+)//;
		$named =~ s/\s+(?:wifi|wi-fi|wireless|network|profile)\s*$//;
		return { mode => 'one', name => $named } if length $named;
	}
	# The saved networks/profiles list.
	if ($low =~ /\bsaved\s+(?:wi-?fi\s+)?networks?\b|\bsaved\s+profiles?\b/
		|| $low =~ /\blist\b.*\b(?:saved\s+)?(?:wi-?fi\s+)?networks?\b/
		|| $low =~ /\bwhich\s+networks?\b.*\bsaved\b/) {
		return { mode => 'saved' };
	}
	# The Wi-Fi name in the stored record.
	if ($low =~ /\bssid\b/
		|| $low =~ /\bwhich\s+(?:wi-?fi|wireless(?:\s+network)?)\b/
		|| $low =~ /\bwhat\s+(?:wi-?fi|wireless\s+network)\b.*\b(?:on|connected|using|am\s+i)\b/
		|| $low =~ /\bwhat\s+wifi\b.*\bam\s+i\b/
		|| $low =~ /\bcurrent\s+(?:wi-?fi|wireless)\b/) {
		return { mode => 'wifi' };
	}
	# The last applied connection: address, gateway, interface.
	if ($low =~ /\bwhich\s+interface\b|\bwhat\s+interface\b/
		|| $low =~ /\bmy\s+(?:ip\s+address|local\s+ip|gateway|connection|address)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:my|the)\s+(?:ip(?:\s+address)?|gateway)\b/
		|| $low =~ /\bip\s+address\b|\bgateway\b/) {
		return { mode => 'connection' };
	}
	# The interfaces list itself is live - decline (the applied interface
	# was claimed just above as "which interface am I on").
	return undef if $low =~ /\binterfaces?\b/;
	# The whole stored status.
	if ($low =~ /\bnetwork\s+status\b|\bconnection\s+status\b/
		|| $low =~ /\bwhat(?:'s| is)\s+my\s+network\b/
		|| $low =~ /^\s*(?:network|connection)\s+status\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_network_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_network_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_network_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	return { handled => 1, kind => 'network_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a health-shaped question into guide_health_answer arguments, or undef
# when the shape does not settle. Only reads of the Health record are claimed.
# The decline list is deliberate:
# - feeling logging ("I feel ...", "log my feeling") and check-in answers
#   ("still there", "a little better", "gone") stay with the Health window's
#   own feel follow-up and its staged feel action - this parser never writes;
# - doctor/check-up shapes stay with the doctor_check cast, sleep/rest/nap
#   shapes with the pillow_rest cast and the measure tool's sleep reading;
# - measure shapes (weight, height, steps, body profile) stay with the
#   measure tool and its spoken shapes;
# - people roster / who-is shapes, travel shapes and the appointment agenda
#   (what's on, next appointment) stay with their own panels;
# - every command declines: log/record/add/edit/delete/remove/update shapes.
# The locked state: when subs::private_reachable_now() together with
# subs::private_revealed($device) is not open, this parser declines even a
# plainly health-shaped question, leaving the spoken locked answer (and the
# fingerprint ask) to the tool and the private core when the model calls it.
# It never answers data while locked.
# Claimed: a health status, today's feelings/symptoms, recent feelings listed
# or searched by words, one named symptom's record, and a period's history.
sub _voice_funnel_health_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: logging, the neighbours' shapes and every command, first ---
	# Spoken feeling logging and check-in answers are the Health follow-up's.
	# A question that merely contains "I feel" ("what did I feel today") is a
	# read, not a log, and settles below.
	my $is_question = $low =~ /^(?:what|how|when|show|list|tell|search|find)\b/ ? 1 : 0;
	return undef if !$is_question && $low =~ /\bi feel\b|\bi'?m feeling\b|\bi am feeling\b|\bi have been feeling\b/;
	return undef if $low =~ /^(?:still there|a little better|better|gone|it'?s back|not right now)\b/;
	return undef if $low =~ /\bcheck-?in\b/;
	return undef if $low =~ /\bmy\s+[\w\s]{1,30}?\b(?:hurts|aching|aches)\b/;
	# Doctor and pillow casts keep their own spoken shapes.
	return undef if $low =~ /\bdoctor\b|\bcheck-?up\b/;
	return undef if $low =~ /\bsleep\w*\b|\bslept\b|\brest\b|\bnap\b/;
	# Measures keep their own spoken shapes (the measure tool claimed them
	# earlier in this chain besides).
	return undef if $low =~ /\bweigh\w*\b|\bweight\b|\bheight\b|\bhow tall\b|\bsteps?\b|\bbmi\b|\bbody\s+(?:profile|measures?)\b|\bmeasurements?\b/;
	# People, travel and the agenda stay with their panels.
	return undef if $low =~ /\bwho is\b|\bpeople\b|\broster\b|\bbirthdays?\b/;
	return undef if $low =~ /\bwhere did i go\b|\btrips?\b|\btravel\b/;
	return undef if $low =~ /\bwhat'?s on\b|\bnext appointment\b|\bcalendar\b|\bagenda\b|\bappointments?\s+(?:today|tomorrow)\b/;
	# Other panels.
	return undef if $low =~ /\bweather\b|\bforecast\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bmusic\b|\bsongs?\b/;
	return undef if $low =~ /\bnotes?\b|\btasks?\b/;
	return undef if $low =~ /\be-?mails?\b|\binbox\b|\bchats?\b|\btexts?\b/;
	# Commands never become reads here.
	return undef if $low =~ /^(?:please\s+)?(?:log|record|add|save|delete|remove|edit|update|change|create|set)\b/;
	return undef if $low =~ /\b(?:log|record|add|save|delete|remove|edit|update|change)\b[^.]*\b(?:feelings?|symptoms?|experiences?|check-?in)s?\b/;

	# Locked: decline the data shape to the tool/model (see the header).
	my $device = $meta->{'chip_id'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	return undef unless $private_open;

	# A word search over the feelings record.
	if ($low =~ /\b(?:search|find|look for)\b.*\b(?:feelings?|symptoms?)\b(?:.*\bfor\b\s+(.+?))?\s*$/
		|| $low =~ /\bfeelings?\s+(?:about|matching|with)\s+(.+?)\s*$/) {
		my $q = $1 // '';
		$q =~ s/^(?:the\s+)//;
		$q =~ s/\s+(?:today|this week|please)$//;
		return { mode => 'feelings', q => $q } if length $q;
		return { mode => 'feelings' };
	}

	# One named symptom or body kind: "how has my headache been", "tell me
	# about my back pain".
	if ($low =~ /\bhow (?:has|have)\b.*\bmy\s+(.+?)\s+been\b/
		|| $low =~ /\b(?:tell me about|what about)\s+my\s+(.+?)(?:\s+(?:today|this week))?\s*$/) {
		my $want = $1 // '';
		$want =~ s/\s+(?:today|this week|please)$//;
		if (length $want && $want =~ /\b(?:pain|ache|itch|rash|fever|cold|flu|swelling|stiffness|numbness|weakness|sore|headache|backache|tiredness|anxiety|knee|back|head|neck|shoulder|arm|leg|hand|foot|stomach|throat|eye|ear|skin)\b/) {
			$want =~ s/_/ /g;
			return { mode => 'symptom', q => $want };
		}
	}

	# A period's history: feelings/symptoms this week, health history.
	if ($low =~ /\b(?:feelings?|symptoms?|health)\b.*\b(?:this week|last week|past week)\b/
		|| $low =~ /\b(?:this week|last week|past week)\b.*\b(?:feelings?|symptoms?)\b/
		|| $low =~ /\bhealth (?:history|trend)\b|\bfeelings? (?:history|trend)\b/) {
		return { mode => 'history' };
	}

	# Today's feelings and symptoms.
	if ($low =~ /\btoday\b/ && $low =~ /\b(?:feel\w*|symptoms?|health)\b/) {
		return { mode => 'today' };
	}
	if ($low =~ /\bwhat symptoms\b|\bcurrent symptoms\b|\bsymptoms? (?:do i have|now|currently)\b/) {
		return { mode => 'today' };
	}

	# Recent feelings listed.
	if ($low =~ /\b(?:recent|latest|my)\s+feelings?\b|\blist\b.*\bfeelings?\b|\bshow\b.*\bfeelings?\b|\bfeelings?\s+(?:list|record)\b/) {
		return { mode => 'feelings' };
	}

	# The health status, with no narrower shape above.
	if ($low =~ /\bhealth (?:status|summary)\b|\bhow is my health\b|\bhow'?s my health\b|\bhow am i feeling\b|\bhow do i feel\b|\bmy health status\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_health_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_health_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_health_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	my $out = { handled => 1, kind => 'health', mode => $params->{'mode'}, speech => $r->{'speech'} };
	$out->{'ephemeral'} = 1 if $r->{'ephemeral'};
	$out->{'needs_fingerprint'} = 1 if $r->{'needs_fingerprint'};
	return $out;
}

# Turn a security-shaped question into guide_security_answer arguments,
# or undef when the shape does not settle. This parser only reads, and
# Security is the highest-sensitivity surface, so it declines more than
# its neighbours:
# - box_office approvals (a different surface, its own window), the
#   Configure app's settings, and embedded presence (boards, watches
#   and decks are the Embedded app's);
# - every command: lock/unlock of the house or a screen, approve,
#   revoke, rotate, replace, restart, enrol, pair, release, create -
#   the Security window's own actions, behind their fresh-fingerprint
#   rule, stay the only way. A lock/unlock command never becomes a
#   read here, and the core's fingerprint flow owns unlocking;
# - asking for secret material itself: a recovery code, house key,
#   share codes, PIN, password or wrapped share named as something to
#   read out. Presence questions ("is a recovery code set") settle;
#   value questions never do;
# - the locked state: when subs::private_reachable_now() together with
#   subs::private_revealed($device) is not open, this parser declines
#   even a plainly security-shaped question, leaving the spoken locked
#   answer to the tool when the model calls it (the private-core
#   contract). It never answers data while locked.
# Claimed: the house lock status, paired devices (listed, counted or
# one named), device requests waiting or lately decided, the padlock
# contexts and gate, recovery/share/rotation key status, share counts,
# and a lockdown.
sub _voice_funnel_security_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# Embedded presence is the Embedded app's.
	# The Stage panel's scenes and device registry are the stage lane's.
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bembedded\b|\bboards?\b|\bwatch(?:es)?\b|\bdecks?\b/;
	# Box-office approvals are a different surface entirely.
	return undef if $low =~ /\bbox[_\s-]office\b/;
	# The Configure app owns settings.
	return undef if $low =~ /\bconfigure\b|\bsettings?\b/;
	# The neighbouring panels keep their shapes.
	return undef if $low =~ /\be-?mails?\b|\binbox\b|\bmailbox\b|\bchats?\b|\btexts?\b|\bmessages?\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bgallery\b|\bmusic\b|\bsongs?\b|\bmedia\b/;
	return undef if $low =~ /\bweather\b|\bforecast\b|\bappointments?\b|\bmeetings?\b|\bnotes?\b|\btasks?\b/;
	return undef if $low =~ /\bwifi\b|\bwi-fi\b|\binternet\b|\bbluetooth\b|\bsaved\s+(?:networks?|profiles?)\b/;
	return undef if $low =~ /\bwho\s+called\b|\bmissed\s+calls?\b|\bphone\s+signal\b|\bbattery\b/;
	return undef if $low =~ /\bfolders?\s+(?:jobs?|queue)\b|\barchive\s+queue\b|\bfree\s+space\b/;

	# --- declines: commands and secret-value asks, next ---
	# Locking or unlocking the house or a screen is never a read here:
	# the core fingerprint flow owns unlocking, and remaining lock
	# commands decline to the Security window.
	return undef if $low =~ /^(?:please\s+)?(?:lock|unlock)\b/
		|| $low =~ /\b(?:lock|unlock)\s+(?:the\s+|my\s+|this\s+)?(?:house|screen|device|phone|padlock)\b/;
	# Every other Security command stays with the Security window's
	# own staged actions and their fresh-fingerprint rule.
	return undef if $low =~ /^(?:please\s+)?(?:approve|revoke|deny|rotate|replace|restart|enrol|enroll|pair|release|create|delete|remove|disable|enable|turn|switch|toggle|add)\b/
		|| $low =~ /\b(?:approve|revoke|rotate|replace|restart)\b[^.]*\b(?:device|request|house|key|shares?|recovery|rotation)\b/
		|| $low =~ /\bturn\b[^.]*\b(?:off|on)\b|\bswitch\b[^.]*\b(?:off|on)\b|\btoggle\b/;
	# Asking for the secret value itself never settles: presence is
	# answerable, the material is not.
	return undef if $low =~ /\bwhat(?:'s| is)\s+(?:the|my|our)\s+(?:recovery code|house key|pin|password|passphrase|share codes?)\b/
		|| $low =~ /\b(?:read|show|tell|say|give|print|recite)\b[^.]*\b(?:recovery code|house key|share codes?|paper shares?|pins?|password|passphrase|wrapped shares?|tokens?|sealed values?)\b/
		|| $low =~ /\b(?:find|fetch|get)\b[^.]*\b(?:recovery code|house key)\b/;

	# Locked: decline the data shape to the tool/model (see the header).
	my $device = $meta->{'chip_id'};
	$device = undef if defined $device && (!length $device || ref $device);
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	return undef unless $private_open;

	# A lockdown question.
	if ($low =~ /\blockdown\b/) {
		return { mode => 'lockdown' };
	}
	# Share counts and the split, before the broader key status.
	if ($low =~ /\bshares?\b/ && $low =~ /\b(?:how|what|many|configured|held|split|status|count|are|is)\b/
		|| $low =~ /\bhow is the (?:house )?key split\b|\bkey split\b/) {
		return { mode => 'shares' };
	}
	# Recovery, rotation and stale markers: the key's public perimeter.
	if ($low =~ /\brecovery\b|\bhouse\s+key\b|\bkey\s+rotation\b|\brotation\b|\bshamir\b/) {
		return { mode => 'key_status' };
	}
	# Recently decided device requests, before the waiting list.
	if ($low =~ /\brecent\b[^.]*\brequests?\b|\b(?:approv|deni)ed\b[^.]*\brecent|\bapproved or denied\b/) {
		return { mode => 'recent' };
	}
	# Device requests waiting for a decision.
	if ($low =~ /\bdevice\s+requests?\b|\brequests?\s+(?:waiting|pending)\b|\bwaiting\s+to\s+join\b|\bpending\s+devices?\b|\bwho\s+is\s+waiting\b/) {
		return { mode => 'requests' };
	}
	# One named paired device.
	if ($low =~ /\bis\s+(.+?)\s+(?:a\s+)?paired\b/) {
		my $name = $1;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/\s+please$//;
		return { mode => 'devices', name => $name }
			if length $name && length $name <= 40 && $name !~ /\bhouse\b|\bdevice\b|\bdevices\b/;
	}
	# The paired devices, listed or counted.
	if ($low =~ /\bpaired\s+devices?\b|\bwhich\s+devices?\b|\bdevices?\s+(?:paired|registered)\b|\blist\b[^.]*\bdevices?\b|\bhow\s+many\s+devices?\b/) {
		return { mode => 'devices' };
	}
	# The padlock contexts and its gate mode.
	if ($low =~ /\bpadlock\b/
		|| ($low =~ /\bgate\b/ && $low =~ /\b(?:is|what|enforc\w*|shadow|mode|on)\b/)) {
		return { mode => 'padlock' };
	}
	# The whole security status: house lock state first.
	if ($low =~ /\bsecurity\s+(?:status|overview)\b/
		|| $low =~ /\bis\s+the\s+house\s+(?:locked|open)\b/
		|| $low =~ /\bhouse\s+(?:locked|open)\b/
		|| $low =~ /\bsecurity\b[^.]*\b(?:status|locked|open|secure)\b/
		|| $low =~ /\bhow\s+(?:secure|locked)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_security_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_security_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_security_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	my $out = { handled => 1, kind => 'security_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
	$out->{'ephemeral'} = 1 if $r->{'ephemeral'};
	$out->{'needs_fingerprint'} = 1 if $r->{'needs_fingerprint'};
	return $out;
}

# Turn a sound-shaped question into guide_sound_answer arguments, or
# undef when the shape does not settle. This parser only reads the Sound
# panel's own reading: the volume of this machine or of one named sound
# target, the default output (the current sound target) and the other
# outputs, the targets list, the house channels, the house level and app
# profiles, the inputs, and counts. It declines, so their own lanes keep
# them:
# - every command: turn/set/make/put/raise/lower volume, louder/quieter
#   steps and bare "volume up/down" - the clear-intent volume shapes keep
#   routing to the staged set_volume/set_target plans (media_intent_plan
#   and help::sound_intent_plan) and the sound_nudge spoken lane, never
#   to a read here;
# - Music playback shapes: what is playing, the queue, Music's stream
#   outputs and effects, and volume when it means Music normalization
#   (music_query and the music answers own those; an explicit "music
#   channel" volume question is the Sound panel's house channel);
# - Stage scenes and house devices, patchbay/engine meter shapes, and
#   the Clock's alarm chimes and sounds (per-alarm Clock settings; an
#   explicit "alarm channel" question is the house channel above);
# - neighbouring panels: calls, weather, appointments, gallery/media
#   library, network and embedded boards.
sub _voice_funnel_sound_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	return undef if $low =~ /\bstage\b|\bscenes?\b/;
	return undef if $low =~ /\bpatchbay\b|\bengine\b[^.]*\b(?:meter|level|owns?)\b|\bmeters?\b/;
	return undef if $low =~ /\bcall(?:s|ed|ing)?\b|\bvoicemail\b|\bwho\s+called\b/;
	return undef if $low =~ /\bweather\b|\bforecast\b|\bappointments?\b|\bmeetings?\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bgallery\b|\bepisodes?\b|\blibrary\b/;
	return undef if $low =~ /\bwifi\b|\bwi-fi\b|\binternet\b|\bembedded\b|\bboards?\b/;
	# The Clock's alarm chime/sound choices are per-alarm settings there.
	return undef if $low =~ /\bchimes?\b/
		|| $low =~ /\balarm\s+(?:sound|tune|ringtone)\b/
		|| $low =~ /\bwhat\s+sound\s+(?:will|does)\b[^.]*\balarm\b/;
	# Music playback, queue, stream outputs and effects are Music's -
	# except an explicit house-channel question, handled below.
	if ($low =~ /\bmusic\b/ && $low !~ /\bmusic\s+channel\b/) {
		return undef;
	}
	return undef if $low =~ /\bqueue\b|\bequali[sz]er\b|\bnormali[sz]\w*\b|\bsubtitles?\b|\bcaptions?\b|\bfull\s*-?\s*screen\b|\btheatre\b|\btheater\b|\beffects?\b|\bwhat(?:'s| is)\s+playing\b|\bplaying\b/;

	# --- declines: commands, next. The staged plans own every change;
	# the nudge-volume spoken lane keeps its imperatives.
	return undef if $low =~ /^(?:please\s+)?(?:turn|set|make|put|raise|lower|increase|decrease|adjust|change|switch|move|bring|take|boost|cut|drop)\b/;
	return undef if $low =~ /\b(?:turn|set|make|put|raise|lower|increase|decrease|adjust|change)\b[^.]*\bvolume\b/;
	return undef if $low =~ /\b(?:louder|quieter)\b[^.]*\bby\s*\d/
		|| $low =~ /\bvolume\s+(?:up|down)\b[^.]*\bby\s*\d/
		|| $low =~ /\b(?:up|down)\s+by\s*\d+\b[^.]*\bvolume\b/;
	return undef if $low =~ /^(?:please\s+)?(?:volume|loudness)\s+(?:up|down)$/
		|| $low =~ /^(?:please\s+)?(?:louder|quieter)(?:\s+(?:please|now))?$/;
	return undef if $low =~ /\b(?:mute|unmute|silence)\b[^.]*\b(?:it|the\s+volume|the\s+sound)\b/
		&& $low =~ /^(?:please\s+)?(?:mute|unmute|silence)\b/;
	return undef if $low =~ /\bmake\b[^.]*\b(?:default|louder|quieter)\b/;

	# --- the sound-shaped questions this lane settles ---
	my $has_sound_word = $low =~ /\b(?:sound|volume|loud\w*|speakers?|outputs?|inputs?|mic\w*|microphones?|channels?|targets?|muted?|levels?)\b/;
	return undef unless $has_sound_word;
	my $is_question = $low =~ /^(?:what|how|which|who|when|where|why|is|are|was|were|do|does|can|tell|show|list|read|give)\b/
		|| $low =~ /\b(?:status|setup|overview|level|at|on)\b/;
	return undef unless $is_question;

	my $args = {};
	# Counts of the panel's own lists.
	if ($low =~ /\bhow\s+many\b[^.]*\b(?:outputs?|inputs?|targets?|speakers?|microphones?|channels?)\b/
		|| $low =~ /\bcount\b[^.]*\b(?:outputs?|inputs?|targets?|channels?)\b/) {
		return { mode => 'counts' };
	}
	# The house channels, before a bare "music volume" could settle.
	if ($low =~ /\bchannels?\b/) {
		if ($low =~ /\b(music|phone|alarm)\s+channel\b/) {
			return { mode => 'channels', name => $1 };
		}
		return { mode => 'channels' };
	}
	# The default microphone and the other inputs.
	if ($low =~ /\b(?:microphones?|mics?|inputs?)\b/) {
		if ($low =~ /\bhow\s+loud\s+is\s+(?:the\s+)?(?:microphone|mic|input)\b/) {
			return { mode => 'inputs' };
		}
		return { mode => 'inputs' };
	}
	# The current sound target: the default output, before the list.
	if ($low =~ /\bdefault\s+(?:output|speaker|device)\b/
		|| $low =~ /\bcurrent\s+(?:sound\s+)?(?:target|output)\b/
		|| $low =~ /\bplaying\s+through\b/
		|| $low =~ /\bwhich\s+(?:output|speaker|device)\b[^.]*\b(?:sound|playing|output|speaker)\b/
		|| $low =~ /\bsound\s+target\b[^.]*\b(?:is|now|current)\b/) {
		return { mode => 'output' };
	}
	# Output lists.
	if ($low =~ /\b(?:list|show)\b[^.]*\b(?:outputs?|speakers?)\b/
		|| $low =~ /\bwhat\s+(?:outputs?|speakers?)\b[^.]*\b(?:are|is|do|have)\b/
		|| $low =~ /\boutputs?\s+(?:are|is)\s+there\b/) {
		return { mode => 'outputs' };
	}
	# The named-targets list.
	if ($low =~ /\btargets?\b[^.]*\b(?:list|show|can|are|there)\b/
		|| $low =~ /\bwhat\s+(?:sound\s+)?targets?\b/
		|| $low =~ /\blist\b[^.]*\btargets?\b/) {
		return { mode => 'targets' };
	}
	# The house level and the app profiles - after "volume level" below
	# would have claimed the plain level question, so profiles words only.
	if ($low =~ /\bhouse\s+level\b|\bapp\s+(?:levels?|profiles?)\b|\bprofiles?\b[^.]*\b(?:sound|level|app)\b/
		|| $low =~ /\bwhat\s+level\s+is\s+the\s+house\b/
		|| $low =~ /\bwhich\s+app\b[^.]*\b(?:holding|level|profile)\b/) {
		return { mode => 'profiles' };
	}
	# A named target's level, or this machine's volume.
	if ($low =~ /\bhow\s+loud\s+is\s+(?:it|this(?:\s+machine)?|the\s+(?:volume|sound|house))\b/
		|| $low =~ /\bwhat\s+(?:is\s+)?(?:the\s+)?(?:currently\s+|current\s+)?volume\b/
		|| $low =~ /\bwhat\s+volume\s+(?:am\s+i|is\s+(?:it|this))\b/
		|| $low =~ /\bvolume\s+(?:level|at|is)\b/
		|| $low =~ /\bhow\s+loud\s+(?:is\s+it|am\s+i)\b/) {
		return { mode => 'volume' };
	}
	if ($low =~ /\bhow\s+loud\s+is\s+(?:the\s+)?(.+)$/) {
		my $name = $1;
		$name =~ s/\s+please$//;
		$name =~ s/\s+volume$//;
		return { mode => 'volume', name => $name }
			if length $name && length $name <= 60 && $name !~ /^(?:it|this|the\s+volume|the\s+sound)$/;
	}
	if ($low =~ /\bwhat\s+is\s+(?:the\s+)?(.+?)\s+volume\b/) {
		my $name = $1;
		$name =~ s/^\s+|\s+$//g;
		return { mode => 'volume', name => $name }
			if length $name && length $name <= 60 && $name !~ /^(?:the|current|currently|my)$/;
	}
	if ($low =~ /\b(?:is|are)\b[^.]*\bmuted?\b[^.]*\b(?:volume|sound|output|speaker)\b/
		|| $low =~ /\bmuted?\b[^.]*\b(?:now|currently)\b[^.]*\b(?:volume|sound)\b/) {
		return { mode => 'volume' };
	}
	if ($low =~ /\bvolume\b/) {
		return { mode => 'volume' };
	}
	# The whole status, asked as a question about sound itself.
	if ($low =~ /\bsound\b[^.]*\b(?:status|setup|overview)\b/
		|| $low =~ /\bhow\s+is\s+(?:the\s+)?sound\b/
		|| $low =~ /\btell\s+me\s+about\s+(?:the\s+)?sound\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_sound_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_sound_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_sound_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	my $out = { handled => 1, kind => 'sound_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
	return $out;
}

# Turn a notifications-shaped question into guide_notifications_answer
# arguments, or undef when the shape does not settle. The notifications
# word itself must settle the channel: a bare "what did I miss" could be
# mail, chat or calls, so it declines here to the tool/model even though
# "what did I miss in my notifications" is claimed. Only reads settle:
# - reminders are the Clock lane's future timers, never this table's
#   notices, however they are worded;
# - a named source (email, chat, text, phone/call) keeps its own lane:
#   "email notifications" is not claimed here;
# - the agenda and every command decline: clearing notices and marking
#   them seen stay with help::notifications_intent_plan's staged actions,
#   and turning announcement notifications on or off for an appointment
#   stays with that appointment's own setting.
# Claimed: the notice list, the latest notice, unread (including missed,
# when the notifications word settles it) and seen notices, a search by
# words, a tag or the announcing app, counts, and the whole status.
sub _voice_funnel_notifications_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# Reminders are the clock/remind lane's, not notices already landed.
	return undef if $low =~ /\bremind(?:er|ers|ed|s)?\b|\btimers?\b/;
	# A named source keeps its own lane.
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|chats?|texts?|sms|phone|voicemail)\b/
		|| $low =~ /\bcalls?\b[^.]*\bnotificat/;
	# The agenda is the calendar's.
	return undef if $low =~ /\bagenda\b|\bcalendar\b|\bappointments?\b|\bmeetings?\b/;
	# Commands never become reads here: clearing, deleting, dismissing,
	# marking seen/read, and turning announcements on or off all stage
	# elsewhere (or stay with the appointment's own setting).
	return undef if $low =~ /^(?:please\s+)?(?:clear|delete|remove|dismiss|mark|turn|switch|toggle|stop|start|enable|disable)\b/
		|| $low =~ /\b(?:clear|delete|remove|dismiss)\b[^.]*\bnotificat/
		|| $low =~ /\bmark\b[^.]*\b(?:seen|read)\b/
		|| $low =~ /\bturn\b[^.]*\b(?:off|on)\b[^.]*\bnotificat/;

	# The notifications word settles the channel; without it a shape like
	# "what did I miss" stays ambiguous and declines.
	return undef unless $low =~ /\bnotificat\w*\b|\bnotices?\b/;

	my $clean_capture = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^the\s+//;
		$v =~ s/\s+(?:please|now)$//;
		$v =~ s/[?.!]+\s*$//;
		return (length $v && length $v <= 60) ? $v : '';
	};

	# Counts, before the broader unread list: "how many unread" is a count.
	if ($low =~ /\bhow\s+many\b[^.]*\bnotificat/ || $low =~ /\bnotificat\w*\b[^.]*\bcount/) {
		return { mode => 'counts' };
	}
	# Tagged notices.
	if ($low =~ /\btagged\s+(\S+)/ || $low =~ /\btag\s+(\S+)/) {
		my $tag = $clean_capture->($1);
		return { mode => 'list', tag => $tag } if length $tag;
	}
	# Notices from one announcing app.
	if ($low =~ /\bnotificat\w*\b[^.]*\bfrom\s+(.+)$/) {
		my $app = $clean_capture->($1);
		return { mode => 'list', app => $app }
			if length $app && $app !~ /\b(?:me|us|them|him|her|now|today|yesterday)\b/;
	}
	# A word search over title and message.
	if ($low =~ /\bnotificat\w*\b[^.]*\b(?:about|matching|containing)\s+(.+)$/) {
		my $q = $clean_capture->($1);
		return { mode => 'search', q => $q } if length $q;
	}
	# The seen notices, before the plain list ("read my notifications"
	# alone is a list request, not the seen pool).
	if ($low =~ /\bseen\b/
		|| ($low =~ /\bnotificat\w*\b[^.]*\b(?:read|opened)\b/
			&& $low !~ /^(?:please\s+)?(?:read|show|list)\b/)) {
		return { mode => 'seen' };
	}
	# Unread notices - including "missed", now the word has settled it.
	if ($low =~ /\bunread\b|\bunseen\b|\bnew\s+notificat/
		|| ($low =~ /\bnotificat/ && $low =~ /\bmiss(?:ed|ing)?\b/)) {
		return { mode => 'unread' };
	}
	# The newest notice.
	if ($low =~ /\b(?:latest|newest|most\s+recent|last)\b[^.]*\bnotificat/
		|| $low =~ /\bnotificat\w*\b[^.]*\b(?:latest|newest)\b/) {
		return { mode => 'latest' };
	}
	# The whole status.
	if ($low =~ /\bnotificat\w*\b[^.]*\b(?:status|looking)\b/
		|| $low =~ /\bhow\s+are\s+(?:my|the)\s+notificat/) {
		return { mode => 'status' };
	}
	# Any other settled notifications question reads the list.
	return { mode => 'list' };
}

sub voice_funnel_notifications_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_notifications_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_notifications_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'notifications_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a Stage-shaped question into guide_stage_answer arguments, or
# undef when the shape does not settle. Only reads of the stored record
# are claimed. The decline list is deliberate:
# - house lights and climate decline (the House app owns them);
# - music playback declines (Music owns playing; a scene's music step
#   is only described when the scene itself is asked about);
# - travel places decline (Travel owns places);
# - embedded board shapes decline (the Embedded app owns boards);
# - every command declines: "run scene X" is a command the staged
#   stage run_scene action owns through help::stage_intent_plan, and
#   device commands, scene/device edits, learns and sends stay with
#   the Stage panel. This parser only reads.
# Claimed: the stored status, the scene list and one named scene (what
# it drives and its steps), the device registry and one named device,
# the mode catalogue, counts, and the newest runs kept on this machine.
sub _voice_funnel_stage_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# Embedded boards are the Embedded app's own shapes.
	return undef if $low =~ /\bembedded\b/
		|| $low =~ /\bboards?\b.*\b(?:batter\w*|presence|firmware|stage|device)\b/
		|| $low =~ /\b(?:batter\w*|presence|firmware)\b.*\bboards?\b/;
	# House lights and climate are the House app's, never Stage reads.
	return undef if $low =~ /\b(?:lights?|climate|thermostat|heat\s*pump|hvac|air\s+conditioning|heating|cooling)\b/;
	# Travel places are Travel's own shapes.
	return undef if $low =~ /\btravel\b|\bplaces?\b|\bdirections?\b|\bgoing\s+to\b|\bvisit(?:ed|ing)?\b/;
	# Music playback is Music's: a play verb never settles here.
	return undef if $low =~ /\bplay(?:ing|s)?\b/ || $low =~ /\bnow\s+playing\b|\bqueue\b|\bnext\s+song\b/;
	# The neighbouring panels keep their shapes.
	return undef if $low =~ /\be-?mails?\b|\binbox\b|\bmailbox\b|\bchats?\b|\btexts?\b|\bmessages?\b/;
	return undef if $low =~ /\bphotos?\b|\bpictures?\b|\bgallery\b|\bweather\b|\bforecast\b|\bappointments?\b|\bmeetings?\b/;
	return undef if $low =~ /\bstudio\b|\bsynth\b|\bpedalboard\b|\beffects?\s+rack\b/;
	return undef if $low =~ /\bwho\s+called\b|\bmissed\s+calls?\b|\bphone\s+signal\b|\bbattery\b/;
	return undef if $low =~ /\bsaved\s+(?:networks?|profiles?)\b|\bwi-?fi\b|\binternet\b|\bbluetooth\b/;

	# --- declines: every command, next ---
	# Running a scene is a command for the staged plan lane, never a read.
	return undef if $low =~ /^(?:please\s+)?(?:run|start|begin)\b/
		|| $low =~ /\b(?:run|start|begin)\s+(?:the\s+)?scene\b/;
	return undef if $low =~ /^(?:please\s+)?(?:turn|switch|set|toggle|create|delete|remove|save|edit|add|learn|send|probe|verify|import|paste|command|press)\b/
		|| $low =~ /\b(?:turn|switch|toggle)\b[^.]*\b(?:off|on)\b/
		|| $low =~ /\bsend\s+(?:the\s+|a\s+|one\s+)?(?:ir|code|command|button)\b/;

	# Clean a captured name: trim articles, trailing question words and
	# a trailing room phrase is kept whole (the answer's finder tries
	# the whole name before any room split).
	my $clean_name = sub {
		my ($name) = @_;
		$name = '' unless defined $name;
		$name =~ s/^\s+|\s+$//g;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/\s+please$//;
		$name =~ s/\s+(?:do|steps?|contain|contains|drive|drives|use|uses)$//;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/^\s+|\s+$//g;
		return $name;
	};

	# One named scene: what it does, its steps, what it drives.
	my $scene_name;
	$scene_name = $1 if $low =~ /\bwhat\s+does\s+(?:the\s+)?scene\s+(.+?)\s+do\b/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bwhat\s+does\s+(?:the\s+)?(.+?)\s+scene\s+do\b/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bsteps?\b[^.]*\b(?:in|of|for)\s+(?:the\s+)?scene\s+(.+)$/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bscene\s+(.+?)\s+steps?\b/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\b(?:describe|tell\s+me\s+about|read|show\s+me)\s+(?:the\s+)?(?:stage\s+)?scene\s+(.+)$/;
	$scene_name = $1 if !defined $scene_name && $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?scene\s+(.+)$/;
	if (defined $scene_name) {
		$scene_name = $clean_name->($scene_name);
		return { mode => 'scene', name => $scene_name } if length $scene_name;
	}

	# One named device: what it is, what it can do.
	my $device_name;
	$device_name = $1 if $low =~ /\bwhat\s+(?:can|does)\s+(?:the\s+)?(.+?)\s+(?:stage\s+)?device\s+(?:do|is)\b/;
	$device_name = $1 if !defined $device_name && $low =~ /\bwhat\s+does\s+(?:the\s+)?(?:stage\s+)?device\s+(.+?)\s+do\b/;
	$device_name = $1 if !defined $device_name && $low =~ /\b(?:describe|tell\s+me\s+about|read|show\s+me)\s+(?:the\s+)?(?:stage\s+)?device\s+(.+)$/;
	$device_name = $1 if !defined $device_name && $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?device\s+(.+)$/;
	$device_name = $1 if !defined $device_name && $low =~ /\bcapabilities?\b[^.]*\b(?:of|for)\s+(?:the\s+)?(.+?)\s+(?:stage\s+)?device\b/;
	if (defined $device_name) {
		$device_name = $clean_name->($device_name);
		return { mode => 'device', name => $device_name } if length $device_name;
	}

	# One named show: its cue list.
	my $show_name;
	$show_name = $1 if $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?show\s+(.+)$/;
	$show_name = $1 if !defined $show_name && $low =~ /\bwhat\s+(?:is|'s)\s+(?:the\s+)?(?:stage\s+)?(.+?)\s+show\b/;
	$show_name = $1 if !defined $show_name && $low =~ /\b(?:describe|tell\s+me\s+about|read)\s+(?:the\s+)?(?:stage\s+)?show\s+(.+)$/;
	$show_name = $1 if !defined $show_name && $low =~ /\bcues?\b[^.]*\b(?:in|of|for)\s+(?:the\s+)?(?:stage\s+)?show\s+(.+)$/;
	$show_name = $1 if !defined $show_name && $low =~ /\bcues?\b[^.]*\b(?:in|of|for)\s+(?:the\s+)?(.+?)\s+show\b/;
	$show_name = $1 if !defined $show_name && $low =~ /\bshow\s+(.+?)\s+cues?\b/;
	if (defined $show_name) {
		$show_name = $clean_name->($show_name);
		return { mode => 'show', name => $show_name } if length $show_name;
	}

	# The show cue lists.
	if ($low =~ /\bstage\s+shows\b/
		|| $low =~ /\bshows?\b[^.]*\bstage\b/
		|| $low =~ /\bwhat\s+shows\b/
		|| $low =~ /\bwhich\s+shows\b/
		|| $low =~ /\bcue\s+lists?\b/
		|| $low =~ /\blist\b.*\bshows?\b/) {
		return { mode => 'shows' };
	}

	# The newest runs, before the bare status shapes.
	if ($low =~ /\bwhat\s+(?:ran|last\s+ran)\b[^.]*\b(?:last|stage|scene)?\b/
		|| $low =~ /\blast\s+(?:stage\s+)?run\b/
		|| $low =~ /\blast\s+(?:stage\s+)?scene\s+run\b/
		|| $low =~ /\bwhen\s+did\s+(?:a\s+)?scene\s+last\s+run\b/
		|| $low =~ /\bmost\s+recent\s+(?:stage\s+)?run\b/
		|| $low =~ /\brecent\s+(?:stage\s+)?runs?\b/) {
		return { mode => $low =~ /\bruns\b|\brecent\b[^.]*\bruns\b/ ? 'runs' : 'last_run' };
	}
	# Counts, before the lists they count.
	if ($low =~ /\bhow\s+many\s+(?:stage\s+)?(?:scenes?|devices?|modes?|shows?|runs?)\b/
		|| $low =~ /\b(?:scenes?|devices?|modes?|shows?)\s+counts?\b/) {
		return { mode => 'counts' };
	}
	# The mode catalogue, with Stage context only.
	if ($low =~ /\bstage\s+modes\b|\bmodes?\b[^.]*\bstage\b|\bmode\s+catalogue\b|\bmode\s+catalog\b/) {
		return { mode => 'modes' };
	}
	# The device registry.
	if ($low =~ /\bstage\s+devices\b/
		|| $low =~ /\bdevices?\b[^.]*\b(?:stage|registry)\b/
		|| $low =~ /\bwhich\s+devices?\b[^.]*\bstage\b/
		|| $low =~ /\blist\b.*\bdevices?\b[^.]*\bstage\b/) {
		return { mode => 'devices' };
	}
	# The scene list.
	if ($low =~ /\bstage\s+scenes\b/
		|| $low =~ /\bscenes?\b[^.]*\bstage\b/
		|| $low =~ /\bwhat\s+scenes?\b/
		|| $low =~ /\bwhich\s+scenes?\b/
		|| $low =~ /\blist\b.*\bscenes?\b/) {
		return { mode => 'scenes' };
	}
	# The whole stored status.
	if ($low =~ /\bstage\s+(?:status|overview|record)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:on\s+)?stage\b/
		|| $low =~ /^\s*stage\s*$/
		|| $low =~ /\bstage\b[^.]*\b(?:status|stored|record)\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_stage_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_stage_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_stage_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'stage_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn an IDE-shaped question into guide_ide_answer arguments, or undef
# when the shape does not settle. Only reads of the panel's remembered
# record are claimed: the surface mode (Files/Agent), the tree's root,
# the open tabs and the active one, the unfolded folders, the remembered
# files and counts. The decline list is deliberate:
# - coding conversations, threads, turns and runs decline (Coding's);
# - the terminal and its commands decline (Terminal's);
# - Office documents decline (Office's);
# - Notes declines (Notes' own app);
# - the Folders app's jobs/listings decline;
# - the tree's children decline (the panel lists them live from disk);
# - file content, the buffer and excerpts decline (the text lives in the
#   browser, not in the panel's stored record);
# - saved-versus-unsaved declines (the draft is the browser's);
# - editor theme/wrap/font decline (the house theme owns them);
# - every command declines: opening, closing, creating or deleting a file
#   stays with the IDE window, and saving stages through
#   help::ide_intent_plan's ide save action. This parser only reads.
sub _voice_funnel_ide_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# The IDE's own mode question is a status read, not a coding ask.
	my $mode_ask = $low =~ /\bwhat\s+mode\s+is\s+(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\b(?:is|are)\s+(?:the\s+)?(?:ide|editor)\s+(?:in\s+)?(?:the\s+)?(?:files|agent)\s+mode\b/;

	# --- declines: the neighbours' shapes, first ---
	# Coding agent conversations, threads, turns and runs are Coding's.
	return undef if !$mode_ask && $low =~ /\bcoding\b|\bagents?\b|\bthreads?\b|\bconversations?\b|\bturns?\b|\bsubagents?\b|\bsteer\b|\bmodels?\b|\btokens?\b|\btranscript\b/;
	# The terminal and every command shape are the Terminal's.
	return undef if $low =~ /\bterminals?\b|\bshells?\b|\bbash\b|\bcommand\s+line\b|\bcommands?\b/;
	# Office documents are Office's own shapes.
	return undef if $low =~ /\boffice\b|\bdocuments?\b|\bpdfs?\b|\bspreadsheets?\b|\bslides?\b|\bdeck\b|\bword\s+file\b/;
	# Notes is its own app (a file called notes.txt still reads).
	return undef if $low =~ /\bnotes\b(?!\s*\.)/;
	# The Folders app's listing/job shapes are not the IDE tree.
	return undef if $low =~ /\bfolders?\b/
		&& $low !~ /\bide\b|\beditor\b|\btree\b|\bunfolded\b/
		&& $low =~ /\blist\b|\bjobs?\b|\bqueue\b|\bspace\b|\bseal\w*\b|\bbackground\b|\bwhat\b|\bwhich\b|\bshow\b/;
	# The tree's children are listed live by the panel, not stored.
	return undef if $low =~ /\bwhat(?:'s| is)\s+in\s+(?:the\s+)?(?:folder|tree|directory)\b/
		|| $low =~ /\blist\s+(?:the\s+)?files?\s+in\b/
		|| $low =~ /\bchildren\b|\bshow\s+me\s+the\s+tree\b/;
	# The editor's text, buffer and excerpts are never read.
	return undef if $low =~ /\bcontents?\b|\btext\s+of\b|\bbuffer\b|\bexcerpt\b|\bwhat\s+does\b.*\bsay\b/
		|| $low =~ /\bread\s+(?:the\s+|that\s+|this\s+)?file\b|\bcode\s+in\b|\blines?\s+of\b/;
	# Saved-versus-unsaved is the browser's draft, not the panel's record.
	return undef if $low =~ /\bunsaved\b|\bdirty\b|\bmodified\b|\buncommitted\b|\b(?:is|are)\s+(?:it|the file|the tab)\s+saved\b/;
	# The editor's theme, wrapping and font are the house theme's.
	return undef if $low =~ /\bthemes?\b|\bwrap(?:ping|s)?\b|\bfonts?\b|\bcolou?rs?\b/;
	# Every command; the staged ide save plan owns the save shapes.
	return undef if $low =~ /^(?:please\s+)?(?:open|close|save|write|create|delete|remove|edit|new|switch|press|commit)\b/
		|| $low =~ /\b(?:open|close|save|create|delete|remove|edit|switch)\s+(?:the\s+|this\s+|that\s+|my\s+)?(?:file|tab|editor|ide|buffer)\b/;

	# Only the IDE's own words are claimed; a bare file talk stays the model's.
	my $ctx = $low =~ /\bide\b|\beditor\b|\btree\b|\btabs?\b|\bopen\s+(?:files?|tabs?)\b|\bfiles?\s+(?:are\s+)?open\b|\btabs?\s+(?:are\s+)?open\b|\bunfolded\b|\bactive\s+(?:file|tab)\b/;
	return undef unless $ctx;

	# The active tab, before the one-file shapes it resembles.
	if ($low =~ /\bwhich\s+(?:file|tab)\s+is\s+active\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:the\s+)?active\s+(?:file|tab)\b/
		|| $low =~ /\bactive\s+(?:file|tab)\b/) {
		return { mode => 'active' };
	}

	# One named file: is X open?
	my $name;
	$name = $1 if $low =~ /\bis\s+(.+?)\s+open\s+in\s+(?:the\s+)?(?:ide|editor)\b/;
	$name = $1 if !defined $name && $low =~ /\bis\s+(?:the\s+)?file\s+(.+?)\s+open\b/;
	$name = $1 if !defined $name && $low =~ /\bwhat\s+about\s+(.+?)\s+(?:in\s+(?:the\s+)?(?:ide|editor)|as\s+a\s+tab)\b/;
	$name = $1 if !defined $name && $low =~ /\b(?:is|check)\s+(?:the\s+)?(?:file\s+)?(.+?)\s+open\b/;
	if (defined $name) {
		$name =~ s/^\s+|\s+$//g;
		$name =~ s/^(?:the\s+)//;
		$name =~ s/\s+(?:please|open)$//;
		return { mode => 'tabs' } if $name =~ /^(?:a\s+|any\s+|the\s+)?(?:files?|tabs?|buffer)$/;
		return { mode => 'tab', name => $name } if length $name;
	}
	# Counts, before the lists they count.
	if ($low =~ /\bhow\s+many\s+(?:files?|tabs?)\s+(?:are\s+)?open\b/
		|| $low =~ /\bhow\s+many\s+(?:open\s+)?(?:files?|tabs?)\b/
		|| $low =~ /\bhow\s+many\s+folders?\s+(?:are\s+)?unfolded\b/) {
		return { mode => 'counts' };
	}
	# Folders unfolded and the tree's root.
	if ($low =~ /\bunfolded\s+folders?\b/
		|| $low =~ /\bfolders?\s+(?:are\s+)?unfolded\b/
		|| $low =~ /\bwhich\s+folders?\s+(?:are\s+)?(?:open|unfolded)\b/
		|| $low =~ /\bwhat\s+(?:folder|root)\s+(?:is\s+)?(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\bwhich\s+folder\s+(?:is\s+)?(?:the\s+)?(?:ide|editor)\s+(?:working\s+)?in\b/
		|| $low =~ /\bwhere\s+is\s+(?:the\s+)?ide\s+(?:working|rooted)\b/) {
		return { mode => 'folders' };
	}
	# The files the panel remembers.
	if ($low =~ /\brecent\s+(?:ide\s+)?files?\b/
		|| $low =~ /\bfiles?\s+the\s+ide\s+(?:remembers|has\s+opened)\b/
		|| $low =~ /\bwhat\s+files?\s+has\s+(?:the\s+)?ide\s+opened\b/) {
		return { mode => 'recent' };
	}
	# The open tabs.
	if ($low =~ /\bwhat\s+(?:files?|tabs?)\s+(?:are\s+)?open\b/
		|| $low =~ /\bwhich\s+(?:files?|tabs?)\s+(?:are\s+)?open\b/
		|| $low =~ /\b(?:which|what)\s+(?:file|tab)\s+(?:is\s+)?open\b/
		|| $low =~ /\bwhich\s+files?\s+(?:does|do)\s+(?:the\s+)?ide\s+(?:have\s+)?open\b/
		|| $low =~ /\b(?:is|are)\s+there\s+(?:any\s+)?(?:files?|tabs?)\s+open\b/
		|| $low =~ /\bis\s+(?:a\s+|the\s+|any\s+)?(?:file|tab|buffer)\s+open\b/
		|| $low =~ /\b(?:files?|tabs?)\s+open\s+in\s+(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+open\s+in\s+(?:the\s+)?(?:ide|editor)\b/
		|| $low =~ /\blist\s+(?:the\s+)?open\s+(?:files?|tabs?)\b/
		|| $low =~ /\bshow\s+(?:me\s+)?(?:the\s+)?open\s+(?:files?|tabs?)\b/
		|| $low =~ /\blist\s+(?:my\s+|the\s+)?(?:ide\s+)?(?:tabs?|open\s+files?)\b/
		|| $low =~ /^\s*open\s+(?:files?|tabs?)\s*$/) {
		return { mode => 'tabs' };
	}
	# The whole remembered status.
	if ($low =~ /\bide\s+(?:status|overview|record)\b/
		|| $low =~ /\bwhat(?:'s| is)\s+(?:the\s+)?ide\b/
		|| $low =~ /^\s*ide\s*$/
		|| $low =~ /\bide\b[^.]*\b(?:status|state|stored|record)\b/
		|| $low =~ /\bhow\s+is\s+(?:the\s+)?ide\b/
		|| $mode_ask) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_ide_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_ide_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_ide_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'ide_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a power-shaped question into guide_power_answer arguments, or undef
# when the shape does not settle. This parser only reads the Power panel's
# stored record: the battery sample the panel caches (percent, charging, AC),
# the saved plan and CPU limit for mains and battery, the saved charge
# ceiling, the sleep and display blocks, the last plan applied, and counts.
# It declines, so their own lanes keep them:
# - embedded board, watch and deck batteries (Embedded's);
# - a phone's own battery (Phone's) and screen brightness (Display's);
# - sleep and rest shapes (last night, a diary, a schedule, a timer), alarms
#   and appointments (the Clock's and the agenda's); only the stored Power
#   sleep settings settle here;
# - the live CPU/thermal/fan readings, the sleep-state list and the daemon
#   probe (the Power window reads those live, so a spoken read declines);
# - uptime (no cached source), and every command: setting a plan, the charge
#   ceiling or a sleep block, sleeping, suspending, shutting down and
#   restarting all stay with the staged power actions or the panel itself.
sub _voice_funnel_power_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, then live probes and commands ---
	# Commands never become reads here; the staged power plans own the writes,
	# and sleep/suspend/shutdown are the Power window's own buttons.
	return undef if $low =~ /^(?:please\s+)?(?:turn|set|change|switch|put|enable|disable|stop|start|charge|recharge|make|boost|cap|raise|lower|increase|decrease|dim|brighten|shut|reboot|restart|suspend|hibernate|sleep)\b/;
	# Embedded boards, watches and decks: their battery is Embedded's.
	return undef if $low =~ /\b(?:watch|watches|deck|decks|teletype|boards?|pico|microcontroller|sensor|sensors|spare)\b/
		&& $low =~ /\bbatter|charge\b/;
	return undef if $low =~ /\b(?:watch|deck|board|pico|teletype)'?s?\s+battery\b/;
	# A phone's own battery is Phone's; this machine's battery is ours only
	# when the question is about this machine.
	return undef if $low =~ /\bphone'?s?\s+battery\b|\b(?:mobile|handset)\b[^.]*\bbattery\b|\bbattery\b[^.]*\b(?:phone|mobile|handset)\b/;
	# Screen brightness is Display's, not a Power setting.
	return undef if $low =~ /\bbrightness\b|\bdim\b|\bbrighten\b/
		|| $low =~ /\bdisplay\b[^.]*\b(?:bright|dim)\b/
		|| $low =~ /\bscreen\b[^.]*\b(?:brightness|bright|dim)\b/;
	# Sleep and rest shapes, alarms and appointments belong to their lanes.
	return undef if $low =~ /\bappointments?\b|\bmeetings?\b|\bnaps?\b|\bbed\s*time\b|\bbedtime\b/;
	return undef if $low =~ /\bsleep\b/
		&& $low =~ /\b(?:last\s+night|slept|diary|schedule|hours?|how\s+(?:long|much)|when|timer|alarm|wake|bed|rest)\b/;
	return undef if $low =~ /\b(?:alarm|timer|wake\s+me|remind\s+me)\b/;
	# The live CPU, thermal and fan readings have no cached source here. A CPU
	# limit is a saved plan setting, not a live CPU reading, so only the
	# reading words decline.
	return undef if $low =~ /\b(?:governor|frequency|mhz|ghz|temperature|temp|thermal|fan|sensor)\b/;
	return undef if $low =~ /\b(?:cpu|processor)\b[^.]*\b(?:speed|frequency|governor|temperature|temp|fan|usage|load)\b/;
	# Who writes the power knobs is a live helper probe.
	return undef if $low =~ /\b(?:who|what)\b[^.]*\b(?:manages?|managing|writes?)\b[^.]*\bpower\b/
		|| $low =~ /\bpower\s+(?:daemons?|manager)\b/
		|| $low =~ /\b(?:tlp|auto-?cpufreq|power-profiles-daemon)\b/;
	# Uptime is a live clock with no cached Power source.
	return undef if $low =~ /\buptime\b/;

	# The question must carry a power word and ask rather than command.
	my $has_power_word = $low =~ /\b(?:battery|batteries|charge|charging|charged|power|mains|ac|plugged|unplugged|cable|plan|profile|sleep|screen|lid|suspend|hibernate|hibernation)\b/;
	return undef unless $has_power_word;
	my $is_question = $low =~ /^(?:what|how|which|who|when|where|why|is|are|am|was|were|do|does|can|could|tell|show|list|read|give)\b/
		|| $low =~ /\b(?:status|level|percentage|percent|settings?|timeout|limit|ceiling|threshold|saved|configured|applied|active|in\s+use)\b/;
	return undef unless $is_question;

	# Counts of the stored plans and profiles.
	if ($low =~ /\bhow\s+many\b[^.]*\b(?:power\s+)?(?:plans?|profiles?|sources?|slots?)\b/
		|| $low =~ /\bcount\b[^.]*\b(?:plans?|profiles?|sources?)\b/) {
		return { mode => 'counts' };
	}
	# The saved charge ceiling before the current charge/charging shapes.
	if ($low =~ /\bcharge\b[^.]*\b(?:limit|ceiling|threshold|cap)\b/
		|| $low =~ /\b(?:limit|ceiling|threshold)\b[^.]*\bcharge\b/
		|| $low =~ /\bhow\s+(?:full|high)\b[^.]*\bcharge\b/) {
		return { mode => 'charge' };
	}
	# The applied/current profile before the saved plans.
	if ($low =~ /\b(?:applied|active|in\s+use|current|effective|running)\b[^.]*\b(?:plan|profile)\b/
		|| $low =~ /\b(?:plan|profile)\b[^.]*\b(?:applied|active|in\s+use|current|effective|running)\b/
		|| $low =~ /\bwhat\s+(?:power\s+)?profile\b/) {
		return { mode => 'profile' };
	}
	# The stored sleep and display settings, never a rest question above.
	if ($low =~ /\bsleep\s+(?:settings?|timeout|state|block|profile)\b/
		|| $low =~ /\b(?:screen|display)\s+(?:timeout|off|sleep)\b/
		|| $low =~ /\bscreen\s+off\s+after\b/
		|| $low =~ /\blid\b/
		|| $low =~ /\bsuspend\s+(?:depth|type)\b/
		|| $low =~ /\bwhen\s+(?:does|will)\s+the\s+screen\b/) {
		return { mode => 'sleep' };
	}
	# The saved plan and CPU limit, optionally for one source.
	if ($low =~ /\b(?:power\s+)?plan\b/ || $low =~ /\bpower\s+profile\b/ || $low =~ /\bcpu\s+limit\b/)
	{
		my $args = { mode => 'plan' };
		if ($low =~ /\b(?:on\s+)?(?:mains|ac|wall|plugged)\b/) { $args->{'name'} = 'ac'; }
		elsif ($low =~ /\b(?:on\s+)?battery\b/) { $args->{'name'} = 'battery'; }
		return $args;
	}
	# Charging and the power source.
	if ($low =~ /\b(?:charging|plugged(?:\s+in)?|unplugged|cable|mains|ac|power\s+source)\b/) {
		return { mode => 'charging' };
	}
	# The battery's own charge.
	if ($low =~ /\b(?:battery|batteries)\b/
		|| $low =~ /\bcharge\s+(?:level|left|remaining)\b/
		|| $low =~ /\bhow\s+much\s+(?:battery|power|charge)\b/
		|| $low =~ /\b(?:power|battery)\s+(?:level|percentage|percent)\b/) {
		return { mode => 'battery' };
	}
	# The whole stored status.
	if ($low =~ /\bpower\s+status\b|\bstatus\s+of\s+(?:the\s+)?power\b|\bhow\s+is\s+(?:the\s+)?power\b|\bpower\s+(?:summary|overview|setup)\b/) {
		return { mode => 'status' };
	}
	if ($low =~ /\bmy\s+power\b|\bthe\s+power\b/) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_power_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_power_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_power_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'power_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}

# Turn a Clock-shaped question into guide_clock_answer arguments, or undef when
# the shape does not settle. The Clock panel's own stored state is the only
# source: the running timers and the shared Reminders, the house alarms and the
# next ring, a snoozed alarm, the stored format and house time zone, the chime
# choice and the finished timers. Only reads settle:
# - creating a reminder or an alarm declines: remind/schedule and the Clock
#   window own those writes, and the staged clock plan never makes one;
# - every command declines (start/stop/cancel a timer, snooze/dismiss an alarm,
#   set/wake me/remind me): help::clock_intent_plan stages the safe clock
#   writes and this parser only reads;
# - the agenda and a free/busy window decline (the appointment log owns them);
# - the world-clock list and the stopwatch decline: this browser keeps them in
#   localStorage, not in a server row;
# - the notifications app's notices, mail/chat/phone sources, music and the
#   weather keep their own lanes.
# Claimed: the whole status and counts, the running timers and reminders, the
# time left, the alarm list and one named alarm, the next alarm, the snooze
# state, the clock's format and time zone, and the stored chimes.
sub _voice_funnel_clock_params {
	my ($text, $meta) = @_;
	$meta = {} unless ref $meta eq 'HASH';
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	$low =~ s/^\s+|\s+$//g;
	$low =~ s/[?.!]+\s*$//;
	return undef unless length $low;

	# --- declines: the neighbours' shapes, first ---
	# The notifications app's own notices (a Clock notification is a reminder,
	# claimed below), the named mail/chat/phone sources and the agenda.
	return undef if $low =~ /\bnotificat\w*\b|\bnotices?\b/;
	return undef if $low =~ /\b(?:e-?mails?|inbox|mailbox|chats?|texts?|sms|voicemail)\b/;
	return undef if $low =~ /\b(?:agenda|calendar|appointments?|meetings?)\b/;
	return undef if $low =~ /\b(?:free|busy)\b/ && $low =~ /\b(?:am|is|are|was|were|when|what|which)\b/;
	# Music, weather and the other rooms keep their shapes.
	return undef if $low =~ /\b(?:music|song|track|playlist|weather|forecast)\b/;
	# The world-clock list and the stopwatch belong to this browser, and a time
	# in another city is the world clock's shape, not a stored row here.
	return undef if $low =~ /\bworld\s*-?\s*clocks?\b|\bstop\s*-?\s*watch\b/;
	return undef if $low =~ /\bwhat\s+time\s+is\s+it\b/;
	return undef if $low =~ /\btime\s*zone\b[^.]*\b(?:in|at)\s+(?!my\b|the\b|this\b|our\b)\w+/;
	return undef if $low =~ /\btime\s+in\s+[a-z]/;

	# --- declines: every command, next ---
	return undef if $low =~ /^(?:please\s+|can\s+you\s+|could\s+you\s+|would\s+you\s+)?(?:set|start|create|add|make|schedule|book|stop|cancel|end|kill|snooze|unsnooze|dismiss|turn|switch|toggle|delete|remove|clear|reset|restart|pause|resume|ring|test|wake|remind|change|move|adjust|enable|disable)\b/;
	return undef if $low =~ /\b(?:remind|wake)\s+me\b/;
	return undef if $low =~ /\b(?:start|stop|cancel|delete|remove|clear|reset|restart|pause|resume)\b[^.]*\b(?:timers?|countdowns?|alarms?|reminders?)\b/;
	return undef if $low =~ /\b(?:snooze|dismiss|toggle|enable|disable|ring|test)\b[^.]*\b(?:alarms?|timers?)\b/;

	# The clock itself must be named by a timer, alarm, reminder, clock or zone
	# word; without one, "what did I miss" and the like stay ambiguous.
	my $has_timer = $low =~ /\btimers?\b|\bcountdowns?\b/;
	my $has_alarm = $low =~ /\balarms?\b/;
	my $has_reminder = $low =~ /\breminders?\b/;
	my $has_clock = $low =~ /\bclocks?\b/;
	my $has_zone = $low =~ /\btime\s*zone\b|\btimezone\b|\btz\b/;
	return undef unless $has_timer || $has_alarm || $has_reminder || $has_clock || $has_zone;

	# A settled question or a list request; "my timer" alone is a command's
	# leftover, not a read.
	my $is_question = $low =~ /^(?:what|how|when|where|which|who|why|is|are|was|were|do|does|did|can|could|tell|show|list|read|give)\b/
		|| $low =~ /\b(?:status|overview|summary|history|left|remaining)\b/;
	return undef unless $is_question;

	my $clean_capture = sub {
		my ($v) = @_;
		$v = '' unless defined $v;
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^(?:the|my|an?)\s+//;
		$v =~ s/\s+(?:please|now)$//;
		$v =~ s/[?.!]+\s*$//;
		return (length $v && length $v <= 60) ? $v : '';
	};

	# Counts, before the lists they count.
	if ($low =~ /\bhow\s+many\b[^.]*\b(?:alarms?|timers?|reminders?)\b/
		|| $low =~ /\b(?:alarms?|timers?|reminders?)\b[^.]*\bcount\b/) {
		return { mode => 'counts' };
	}
	# The clock's own display settings: format and house time zone.
	if ($low =~ /\b(?:clock\s+)?format\b/
		|| $low =~ /\b(?:12|24)[\s-]*(?:hour|hr)\b/
		|| $has_zone
		|| $low =~ /\bclock\s+(?:settings?|set\s+to)\b/) {
		return { mode => 'settings' };
	}
	# The stored chime choice: an alarm's sound, or a timer's chime flags.
	if ($low =~ /\bchimes?\b|\bringtone\b|\balarm\s+(?:sound|tune)\b/
		|| $low =~ /\bwhat\s+sound\b[^.]*\b(?:alarm|timer|reminder)\b/) {
		return { mode => 'chimes' };
	}
	# The finished and cancelled rows the list keeps.
	if ($low =~ /\b(?:finish(?:ed|es)?|completed|past|cancelled|canceled|history)\b[^.]*\b(?:timers?|reminders?)\b/
		|| $low =~ /\b(?:timers?|reminders?)\b[^.]*\b(?:finish(?:ed|es)?|completed|cancelled|canceled|history)\b/) {
		return { mode => 'history' };
	}
	# How long is left on a timer or reminder (not an alarm: its answer is next).
	if (($has_timer || $has_reminder) && $low !~ /\balarms?\b/) {
		if ($low =~ /\bhow\s+(?:much\s+)?(?:time|long)\b/
			|| $low =~ /\btime\s+left\b|\bleft\s+on\b|\bremaining\b|\bcountdown\b/) {
			my $name = '';
			$name = $clean_capture->($1)
				if $low =~ /\b(?:timer|reminder)\s+(?:for|named|called)\s+(.+)$/;
			return { mode => 'remaining', ($name ? (q => $name) : ()) };
		}
	}
	# The snooze state, before the alarm list: "which alarm is snoozed".
	if ($low =~ /\bsnooz(?:e|ed|es|ing)\b/) {
		return { mode => 'snooze' };
	}
	# The next alarm to ring.
	if ($low =~ /\bnext\b[^.]*\balarm\b/
		|| $low =~ /\balarm\b[^.]*\bnext\b/
		|| $low =~ /\bwhen\b[^.]*\balarm\b[^.]*\b(?:go(?:es)?\s+off|ring|fire)\b/
		|| $low =~ /\bwhat\s+time\b[^.]*\balarm\b[^.]*\b(?:go(?:es)?\s+off|ring|fire)\b/
		|| $low =~ /\bhow\s+long\b[^.]*\balarm\b/
		|| $low =~ /\bwhat\s+alarm\b[^.]*\b(?:is\s+)?next\b/) {
		return { mode => 'next' };
	}
	# One named alarm: "what is the wake alarm", "tell me about the nap alarm".
	if ($low =~ /\b(?:what\s+is|what's|tell\s+me\s+about|read|show|describe)\s+(?:me\s+)?(?:the\s+|my\s+)?(.+?)\s+alarm\b/) {
		my $name = $clean_capture->($1);
		return { mode => 'alarm', name => $name }
			if length $name
			&& $name !~ /^(?:next|first|last|any|all|this|that|it|time|clock|sound|chime|snoozed|ringing|set|off|on|status|list)$/;
	}
	# The reminders, then the timers, then the alarm list.
	if ($has_reminder && !$has_alarm) {
		return { mode => 'reminders' };
	}
	if ($has_timer && !$has_alarm) {
		return { mode => 'timers' };
	}
	if ($has_alarm) {
		return { mode => 'alarms' };
	}
	# The whole stored status, asked of the clock itself.
	if ($has_clock) {
		return { mode => 'status' };
	}
	return undef;
}

sub voice_funnel_clock_answer {
	my ($text, $meta) = @_;
	my $params = _voice_funnel_clock_params($text, $meta);
	return undef unless $params;
	my $r = eval { &subs::guide_clock_answer($params) } || {};
	return undef unless ref $r eq 'HASH' && $r->{'ok'} && defined $r->{'speech'};
	return { handled => 1, kind => 'clock_query', mode => $params->{'mode'}, speech => $r->{'speech'} };
}


# ---- measures --------------------------------------------------------------
# A measure is recorded on the person's own app: each measure appointment
# carries an array in `measures`, and one element of that array is one reading
# ("weight":172.4, "steps":812, ...). The reading's own timestamp is the moment
# it was taken; the appointment's is the fallback. The keys a reading carries
# for the machinery are not measures.
my %VF_MEASURE_META = map { $_ => 1 } qw(ts timestamp uuid location place app server_time);

sub _voice_funnel_measure_key_ok($key) {
	return 0 unless defined $key && $key =~ /^[a-z][a-z0-9_]*$/;
	return $VF_MEASURE_META{$key} ? 0 : 1;
}

# A reading said the way a person reads it: a whole number keeps its thousands
# commas, a fraction keeps the digits it needs and no trailing zeroes.
sub _voice_funnel_measure_number($value) {
	return '' unless defined $value;
	my $s = "$value";
	return $s unless $s =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	if ($s =~ /\./) {
		$s = sprintf('%.2f', $value);
		$s =~ s/0+$//;
		$s =~ s/\.$//;
	}
	my ($sign, $int, $frac) = $s =~ /^(-?)(\d+)(?:\.(\d+))?$/;
	return "$value" unless defined $int;
	$int =~ s/(\d)(?=(\d{3})+$)/$1,/g;
	return $sign . $int . (defined $frac ? '.' . $frac : '');
}

# Every reading the person recorded in a window, one entry per measure key.
# The apps a self reading may have been filed under. "me" is the legacy self
# app and the alternate spelling is the same person, so a reading written before
# the one canonical app still counts; another person's app is never widened.
my $voice_funnel_self_measure_apps = sub {
	my ($app) = @_;
	my @apps = ($app);
	my $self = eval { &self_app() } || '';
	if (length $app && length $self && $app eq $self) {
		foreach my $legacy (qw(me jonathan_ferwerda)) {
			push @apps, $legacy unless grep { $_ eq $legacy } @apps;
		}
	}
	return @apps;
};

sub _voice_funnel_measure_entries($app, $from = undef, $to = undef) {
	return [] unless defined $app && length $app;
	my @apps = $voice_funnel_self_measure_apps->($app);
	my @rows;
	foreach my $one (@apps) {
		my $sql = 'select uuid, timestamp, measures from appointments where app = ? and measures like ?';
		my @params = ($one, '%{%');
		if (defined $from) { $sql .= ' and cast(timestamp as integer) >= ?'; push @params, $from; }
		if (defined $to) { $sql .= ' and cast(timestamp as integer) < ?'; push @params, $to; }
		$sql .= ' order by cast(timestamp as integer) asc';
		my $got = eval { &subs::db_query($sql, @params)->hashes } || [];
		push @rows, @{$got};
	}
	@rows = sort { (0 + ($a->{'timestamp'} // 0)) <=> (0 + ($b->{'timestamp'} // 0)) } @rows;
	my @out;
	foreach my $row ( @rows ) {
		my $arr = eval { decode_json($row->{'measures'}) } || [];
		next unless ref $arr eq 'ARRAY';
		foreach my $m ( @{$arr} ) {
			next unless ref $m eq 'HASH';
			foreach my $key ( keys %{$m} ) {
				next unless &_voice_funnel_measure_key_ok($key);
				my $v = $m->{$key};
				next if !defined $v || ref $v || !length "$v";
				my $ts = $m->{'ts'} // $m->{'timestamp'} // $row->{'timestamp'};
				next unless defined $ts && $ts =~ /^\d+$/;
				push @out, { key => $key, value => "$v", ts => 0 + $ts, uuid => ($m->{'uuid'} // $row->{'uuid'}) };
			}
		}
	}
	return \@out;
}

# The numeric readings of one measure in a window, oldest first.
sub _voice_funnel_measure_readings($app, $measure, $from = undef, $to = undef) {
	return [] unless defined $measure && length $measure;
	my @out;
	foreach my $e ( @{ &_voice_funnel_measure_entries($app, $from, $to) } ) {
		next unless $e->{'key'} eq $measure;
		next unless $e->{'value'} =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
		push @out, { ts => $e->{'ts'}, value => 0 + $e->{'value'}, uuid => $e->{'uuid'} };
	}
	return \@out;
}

# The measure names the house has recorded lately, so a spoken name can be
# resolved to the key the readings are filed under.
sub _voice_funnel_measure_keys($app) {
	return [] unless defined $app && length $app;
	my @apps = $voice_funnel_self_measure_apps->($app);
	my @rows;
	foreach my $one (@apps) {
		my $got = eval {
			&subs::db_query(
				'select measures from appointments where app = ? and measures like ? order by cast(timestamp as integer) desc limit 200',
				$one, '%{%'
			)->hashes;
		} || [];
		push @rows, @{$got};
	}
	my (%seen, @keys);
	foreach my $row ( @rows ) {
		my $arr = eval { decode_json($row->{'measures'}) } || [];
		next unless ref $arr eq 'ARRAY';
		foreach my $m ( @{$arr} ) {
			next unless ref $m eq 'HASH';
			foreach my $key ( keys %{$m} ) {
				next unless &_voice_funnel_measure_key_ok($key);
				next if $seen{$key}++;
				push @keys, $key;
			}
		}
	}
	return \@keys;
}

# A spoken measure name to its recorded key: the exact slug first, then the
# singular, then the one key that carries every word. Nothing guessed when more
# than one key fits.
sub _voice_funnel_measure_key($app, $words) {
	my $want = lc(defined $words ? $words : '');
	$want =~ s/[^a-z0-9]+/ /g;
	$want =~ s/^\s+|\s+$//g;
	$want =~ s/\s+/ /g;
	return '' unless length $want;
	my $slug = $want;
	$slug =~ s/ /_/g;
	my $keys = &_voice_funnel_measure_keys($app);
	my %has = map { $_ => 1 } @{$keys};
	return $slug if $has{$slug};
	my $sing = $slug;
	$sing =~ s/s$//;
	return $sing if $has{$sing};
	my @want = split / /, $want;
	my @hit = grep {
		my $key = $_;
		$key =~ s/_/ /g;
		my $ok = 1;
		foreach my $w ( @want ) { $ok = 0 if index($key, $w) < 0; }
		$ok;
	} @{$keys};
	return scalar(@hit) == 1 ? $hit[0] : '';
}

# The unit a measure is kept in, from the app's own measure definitions.
sub _voice_funnel_measure_unit($app, $measure) {
	my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'app_measures' }) } || '';
	my $defs = eval { decode_json($raw) } || {};
	my $def = ref $defs eq 'HASH' ? $defs->{$measure} : undef;
	return (ref $def eq 'HASH' && defined $def->{'unit'}) ? $def->{'unit'} : '';
}

# The measure questions a wrist can ask: the last weigh-in and its date, the
# weight trend, the steps taken in a day or week, the step goal, what was
# measured today, a named measure's latest reading, and last night's sleep.
# Each becomes the same arguments the Guide's measure route takes, so the screen
# and the wrist read one answer. A shape another resolver owns, or one the house
# has no reading for, returns undef so the Guide keeps the turn.
sub voice_funnel_measure_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	my ($measure, $period, $when, $reading, $average);
	# A span named in the question ("the last 6 months", "past 3 weeks") is the
	# period a change or an average reads over.
	my $span;
	if ($low =~ /\b(?:last|past|previous|trailing)\s+(?:the\s+)?(\d+)\s+(minute|hour|day|week|month|year)s?\b/
		|| $low =~ /\b(?:in|over|during)\s+(?:the\s+)?(\d+)\s+(minute|hour|day|week|month|year)s?\b/) {
		$span = $1 . ' ' . $2 . ($1 == 1 ? '' : 's');
	}

	if (($low =~ /\b(?:average|mean|averaged|averaging)\b/)
		&& $low =~ /\bweigh(?:t|ts|ed|ing|s)?\b/) {
		($measure, $average) = ('weight', 1);
	}
	elsif ($low =~ /\bweigh(?:t|ts|ed|ing)?\b/ && $low =~ /\b(?:least|lowest|lightest|minimum|min)\b/
		&& $low =~ /\b(?:ever|all\s+time|recorded|weighed|weigh\s+in)\b/) {
		($measure, $when) = ('weight', 'low');
	}
	elsif ($low =~ /\bweigh(?:t|ts|ed|ing)?\b/
		&& ($low =~ /\b(?:highest|heaviest|maximum|max)\b/ || $low =~ /\bmost\b(?!\s+recent)/)
		&& $low =~ /\b(?:ever|all\s+time|recorded|weighed|weigh\s+in)\b/) {
		($measure, $when) = ('weight', 'high');
	}
	elsif ($low =~ /\bweigh(?:ed|ing|s)?\b/ && $low =~ /\b(?:when|what\s+day|how\s+long\s+ago)\b/
		&& $low =~ /\b(?:last|latest|most\s+recent)\b/) {
		($measure, $when) = ('weight', 'last');
	}
	elsif (defined $span && $low =~ /\bweigh(?:t|ts|ed|ing)?\b/
		&& $low =~ /\b(?:gain(?:ed|ing)?|lost|losing|loss|lose|trend|trending|direction|progress|going)\b/) {
		($measure, $period, $when) = ('weight', $span, 'change');
	}
	elsif ($low =~ /\bweigh(?:t|ts)?\b/ && $low =~ /\b(?:trend|trending|gaining|losing|lost|gained|direction|progress|going)\b/) {
		($measure, $when) = ('weight', 'trend');
	}
	elsif ($low =~ /\bwhat\s+(?:did|have|was)\s+(?:i|we)\s+(?:measure|measured|record|recorded|log|logged)\b/
		&& $low =~ /\btoday\b/) {
		($measure, $when) = ('today', '');
	}
	elsif ($low =~ /\bstep(?:s)?\b/ && $low =~ /\b(?:goal|target|budget)\b/
		&& $low =~ /\b(?:on\s+track|on\s+target|am\s+i|how\s+am\s+i|doing|reach|reached|meet|hit)\b/) {
		($measure, $when) = ('steps', 'goal');
	}
	elsif ($low =~ /\bstep(?:s)?\b/ && $low =~ /\b(?:avg|average|mean|per\s+day|a\s+day|daily)\b/) {
		my $p = defined $span ? $span
			: $low =~ /\bthis\s+week\b|\bweek\b/ ? 'week'
			: $low =~ /\bthis\s+year\b|\byear\b/ ? 'year'
			: 'month';
		($measure, $period, $when) = ('steps', $p, 'average');
	}
	elsif ($low =~ /\b(?:step(?:s)?|walk(?:ed|ing)?)\b/
		&& $low =~ /\b(?:what\s+time|when\s+did|part\s+of\s+the\s+day|morning|afternoon|evening|night|breakdown|hourly|by\s+hour)\b/) {
		($measure, $period, $when) = ('steps', 'day', 'parts');
	}
	elsif ($low =~ /\bstep(?:s)?\b/
		&& ($low =~ /\b(?:how\s+many|take|took|walked|count|number)\b/ || $low =~ /\b(?:today|this\s+week)\b/)) {
		($measure, $period) = ('steps', $low =~ /\bthis\s+week\b|\bweek\b/ ? 'week' : 'day');
	}
	elsif ($low =~ /\b(?:how\s+much|how\s+long)\b.*\bsleep\b|\bsleep\b.*\blast\s+night\b|\bhow\s+did\s+i\s+sleep\b/) {
		($measure, $when) = ('sleep', 'last night');
	}
	elsif ($low =~ /\b(?:latest|last|most\s+recent)\b.*\bread(?:ing)?\b/ || $low =~ /\bread(?:ing)?\s+(?:for|of)\b/) {
		my $name;
		if ($low =~ /\bread(?:ing)?\s+(?:for|of)\s+(.+?)\s*[?.!]*$/) { $name = $1; }
		elsif ($low =~ /\bwhat(?:'s|s| is)\s+my\s+(?:latest\s+|last\s+|most\s+recent\s+)?(.+?)\s+read(?:ing)?\b/) { $name = $1; }
		elsif ($low =~ /\b(?:latest|last|most\s+recent)\s+(.+?)\s+read(?:ing)?\b/) { $name = $1; }
		return undef unless defined $name;
		$name =~ s/^\s*(?:the|my|our)\s+//;
		$name =~ s/\s+$//;
		return undef unless length $name;
		($measure, $reading) = ('reading', $name);
	}
	else {
		return undef;
	}

	# "what's my average weight this month" is a mean over the readings in the
	# period, not the latest value or the trend. The house zone bounds it, and a
	# period with no readings leaves the turn.
	if ($average) {
		my $app = eval { &subs::voice_funnel_self_app() } || '';
		return undef unless length $app;
		my $now = &subs::rightNow();
		my ($from, $to, $label);
		if ($low =~ /\b(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\b/) {
			my $anchor = eval { &subs::resolve_when($1, $now) };
			return undef unless defined $anchor;
			($from, $to) = &subs::period_bounds('month', $anchor);
			$label = 'in ' . ucfirst(lc($1));
		}
		elsif ($low =~ /\blast\s+week\b/) {
			my ($this) = &subs::period_bounds('week', $now);
			($from, $to) = &subs::period_bounds('week', $this - 1000);
			$label = 'last week';
		}
		elsif ($low =~ /\bthis\s+week\b|\bweek\b/) {
			($from, $to) = &subs::period_bounds('week', $now);
			$label = 'this week';
		}
		elsif ($low =~ /\blast\s+month\b/) {
			my ($this) = &subs::period_bounds('month', $now);
			($from, $to) = &subs::period_bounds('month', $this - 1000);
			$label = 'last month';
		}
		elsif ($low =~ /\blast\s+year\b/) {
			my ($this) = &subs::period_bounds('year', $now);
			($from, $to) = &subs::period_bounds('year', $this - 1000);
			$label = 'last year';
		}
		elsif ($low =~ /\bthis\s+year\b|\byear\b/) {
			($from, $to) = &subs::period_bounds('year', $now);
			$label = 'this year';
		}
		else {
			($from, $to) = &subs::period_bounds('month', $now);
			$label = 'this month';
		}
		return undef unless defined $from && defined $to;
		my $readings = &_voice_funnel_measure_readings($app, 'weight', $from, $to);
		return undef unless ref $readings eq 'ARRAY' && @{$readings};
		my $sum = 0;
		$sum += $_->{'value'} for @{$readings};
		my $n = scalar @{$readings};
		my $mean = $sum / $n;
		my $unit = &_voice_funnel_measure_unit($app, 'weight');
		$unit = '' if lc($unit) eq 'weight';
		my $speech = 'Your average weight ' . $label . ' was '
			. &_voice_funnel_measure_number($mean) . (length $unit ? ' ' . $unit : '')
			. ', across ' . $n . ($n == 1 ? ' reading.' : ' readings.');
		return { handled => 1, kind => 'measure', measure => 'weight', count => $n, speech => $speech };
	}

	my $answer = eval { &Manager::help_measure($measure, $period // 'month', undef, $when, $reading) };
	return undef unless ref $answer eq 'HASH' && defined $answer->{'text'} && !$answer->{'error'};
	# A resolver that says "no readings" is not an answer: the Guide keeps the
	# turn rather than the wrist claiming the house has measured nothing.
	return undef if defined $answer->{'count'} && !$answer->{'count'};
	return undef if defined $answer->{'readings'} && !$answer->{'readings'};
	return {
		%$answer,
		handled => 1, kind => 'measure', speech => $answer->{'text'},
	};
}

# An appointment entry as a person hears it: the note is the title, and an entry
# with no note is named by its app. A clipped title is cut at a word boundary so
# the spoken line stays short.
sub _voice_funnel_agenda_label($row) {
	my $title = &_voice_funnel_note_text($row->{'notes'});
	$title =~ s/\s+/ /g;
	if (length $title) {
		if (length($title) > 80) {
			my (@kept, $chars);
			foreach my $word ( split / /, $title ) {
				my $add = @kept ? 1 + length($word) : length($word);
				last if ($chars // 0) + $add > 80;
				push @kept, $word;
				$chars += $add;
			}
			$title = join ' ', @kept;
			$title =~ s/\s+$//g;
		}
		return $title;
	}
	my $app = $row->{'app'} // '';
	my $label = eval { &subs::format_name($app) } || $app;
	return length $label ? $label : 'appointment';
}

# The clock time a spoken entry carries: "9am", "3:30pm".
sub _voice_funnel_agenda_clock($ts) {
	my $clock = localtime(int($ts / 1000))->strftime('%I:%M%p');
	$clock =~ s/^0//;
	$clock = lc $clock;
	$clock =~ s/:00(?=[ap]m\z)//;
	return $clock;
}

# The appointment types that are events on the calendar by default: a session's
# start and stop, a record and a command run. Every other type an appointment
# can carry - a measurement, a note, a picture, an invoice, a quote or a
# transaction - is a record of the day, not an event on it. A house may name its
# own set with the synced agenda_types setting; an unset, empty or unusable
# value keeps this default, so a typo never hides the whole day.
my @VF_AGENDA_EVENT_TYPES = qw(start stop record command);

# Answer "what's on today/tomorrow/this week" and "what's my next appointment"
# from the same appointments the Guide's history reads, without a model. Only
# the calendar's event types are read, a daily measurement and a photo or bill
# are left out, each row is gated by the app's visibility and the private lock,
# and the period's rows are grouped by local day. It claims only those shapes;
# an unresolved period or a next appointment with no future row returns undef so
# the Guide keeps its turn.
sub voice_funnel_agenda_answer($text, $meta = {}) {
	$meta ||= {};
	my $low = lc(defined $text ? $text : '');
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/\s+/ /g;
	my ($period, $which);
	# A follow-up ("what's after that?") carries the previous appointment's own
	# instant as `after`; read past it instead of returning the same next row
	# again. `skip` may step further still. A ten-digit figure is Unix seconds;
	# the ledger keeps milliseconds.
	my $after_raw = $meta->{'after'};
	my $after_ts;
	if (defined $after_raw && !ref $after_raw && "$after_raw" =~ /^\d+$/) {
		$after_ts = 0 + $after_raw;
		$after_ts *= 1000 if $after_ts > 0 && $after_ts < 100000000000;
	}
	my $skip = (defined $meta->{'skip'} && !ref $meta->{'skip'} && "$meta->{'skip'}" =~ /^\d+$/)
		? 0 + $meta->{'skip'} : 0;
	if (defined $after_ts
		|| $low =~ /\b(?:what(?:'s|s| is)?\s+)?after\s+that\b/
		|| $low =~ /\bnext\s+one\b/
		|| $low =~ /\bwhat(?:'s|s| is)?\s+next\b/) {
		$which = 'next';
	}
	elsif ($low =~ /\bnext\s+(?:appointment|event|meeting)\b/
		&& $low =~ /\b(?:my|our|calendar|agenda|schedule)\b/) {
		$which = 'next';
	}
	else {
		my $ask = $low =~ /\bwhat(?:'s|s| is)?\s+(?:on|happening)\b/
			|| $low =~ /\bwhat(?:'s|s| is)?\s+(?:my|our)\s+(?:calendar|agenda|schedule)\b/
			|| $low =~ /\bwhat\s+(?:do|have)\s+(?:i|we)\s+(?:have|got)\b/;
		return undef unless $ask;
		$period = $low =~ /\bthis\s+week\b/ ? 'this week'
			: $low =~ /\btomorrow\b/ ? 'tomorrow'
			: $low =~ /\btoday\b/ ? 'today'
			: '';
		return undef unless length $period;
	}
	my $device = $meta->{'chip_id'};
	my $private_open = eval { (&subs::private_reachable_now() && &subs::private_revealed($device)) ? 1 : 0 } || 0;
	my $gate = sub {
		my ($row) = @_;
		my $app = $row->{'app'} // '';
		return 0 unless length $app;
		return 0 unless eval { &Manager::help_app_visible($app, $device) } || 0;
		return 0 if (eval { &subs::appointment_private_now($row) } || 0) && !$private_open;
		return 1;
	};
	my $now = &subs::rightNow();
	# The event-type set is a house choice: one synced setting names the types
	# the agenda reads. Unset, empty or unusable keeps the calendar's own four.
	my $configured = eval { &subs::setting_grabber({ app => '__president', setting => 'agenda_types', device => 'all' }) };
	my @event_types;
	if (defined $configured && length $configured) {
		my %seen;
		@event_types = grep { /^[a-z][a-z0-9_]*$/ && !$seen{$_}++ }
			map { lc } split /[\s,]+/, $configured;
	}
	@event_types = @VF_AGENDA_EVENT_TYPES unless @event_types;
	# The same resolved event-type set narrows both shapes: a day or week list and
	# the next appointment read only the rows the calendar draws as events.
	my $event_sql = join ',', map { '?' } @event_types;
	if (defined $which && $which eq 'next') {
		# The anchor is the later of now and the row just spoken, so a follow-up
		# starts strictly after it. Without `after` the old "next from now" read
		# is unchanged.
		my $next_after = (defined $after_ts && $after_ts > $now) ? $after_ts : $now;
		my $bound = defined $after_ts ? '>' : '>=';
		my $rows = eval {
			&subs::db_query(
				"select uuid, app, type, timestamp, duration, notes from appointments where cast(timestamp as integer) $bound ? and type in ($event_sql) order by cast(timestamp as integer) asc limit 100",
				$next_after, @event_types)->hashes;
		} || [];
		my $left = $skip;
		foreach my $row ( @{$rows} ) {
			my $ts = $row->{'timestamp'};
			next unless defined $ts && $ts =~ /^\d+$/;
			next unless $ts > $next_after;
			next unless $gate->($row);
			if ($left > 0) { $left--; next; }
			my $label = &_voice_funnel_agenda_label($row);
			my $clock = &_voice_funnel_agenda_clock($ts);
			my $day = localtime(int($ts / 1000))->strftime('%A, %B %d');
			my $dur_ms = (defined $row->{'duration'} && $row->{'duration'} =~ /^-?\d+$/)
				? abs($row->{'duration'} + 0) : 0;
			my $duration = $dur_ms ? &_voice_funnel_duration($dur_ms) : '';
			my $base = 'Your next appointment is ' . $label . ' at ' . $clock . ' on ' . $day;
			my $speech;
			# The same next row answers three shapes: how long it lasts, when it
			# ends, and how long until it starts. Each reads the duration it has.
			if ($low =~ /\bhow\s+(?:much\s+)?time\b.*\bbefore\b|\bhow\s+long\s+(?:until|before)\b|\bhow\s+soon\b/) {
				my $gap = eval { &subs::duration_sayer(($ts - $now) / 1000) } // '';
				$speech = length $gap
					? 'Your next appointment is in ' . $gap . ': ' . $label . '.'
					: $base . '.';
			}
			elsif ($low =~ /\b(?:when|what\s+time)\b.*\bends?\b/ && $dur_ms) {
				my $end_ts = $ts + $dur_ms;
				my $end_clock = &_voice_funnel_agenda_clock($end_ts);
				my $end_day = localtime(int($end_ts / 1000))->strftime('%A, %B %d');
				$speech = 'Your next appointment, ' . $label . ', ends at ' . $end_clock . ' on ' . $end_day . '.';
			}
			else {
				$speech = $base . (length $duration ? ', for ' . $duration : '') . '.';
			}
			return {
				handled => 1, kind => 'agenda', which => 'next',
				app => $row->{'app'}, title => $label, timestamp => 0 + $ts,
				duration => $dur_ms,
				speech => $speech,
			};
		}
		return undef;
	}
	my $unit = $period eq 'this week' ? 'week' : 'day';
	my $anchor = $period eq 'tomorrow' ? $now + 86400000 : $now;
	my ($begin, $end) = &subs::period_bounds($unit, $anchor);
	return undef unless defined $begin && defined $end;
	my $rows = eval {
		&subs::db_query(
			"select uuid, app, type, timestamp, notes from appointments where cast(timestamp as integer) >= ? and cast(timestamp as integer) < ? and type in ($event_sql) order by cast(timestamp as integer) asc",
			$begin, $end, @event_types)->hashes;
	} || [];
	my @entry;
	foreach my $row ( @{$rows} ) {
		my $ts = $row->{'timestamp'};
		next unless defined $ts && $ts =~ /^\d+$/;
		next unless $gate->($row);
		push @entry, {
			ts => 0 + $ts,
			label => &_voice_funnel_agenda_label($row),
			clock => &_voice_funnel_agenda_clock($ts),
			day => localtime(int($ts / 1000))->strftime('%Y-%m-%d'),
			day_name => localtime(int($ts / 1000))->strftime('%A'),
		};
	}
	my $count = scalar @entry;
	return {
		handled => 1, kind => 'agenda', period => $period, count => 0,
		speech => 'Nothing on ' . $period . '.',
	} unless $count;
	my @shown = $count > 8 ? @entry[0 .. 7] : @entry;
	my $more = $count > 8 ? ' and ' . ($count - 8) . ' more' : '';
	my $speech;
	if ($period eq 'this week') {
		my (@group, $cur);
		foreach my $e ( @shown ) {
			if (!$cur || $cur->{'key'} ne $e->{'day'}) {
				$cur = { key => $e->{'day'}, name => $e->{'day_name'}, items => [] };
				push @group, $cur;
			}
			push @{$cur->{'items'}}, $e->{'label'} . ' at ' . $e->{'clock'};
		}
		my @span = map { $_->{'name'} . ', ' . &_voice_funnel_list(@{$_->{'items'}}) } @group;
		$speech = 'This week you have ' . ($count == 1 ? 'one appointment' : $count . ' appointments')
			. ': ' . join('; ', @span) . $more . '.';
	}
	else {
		$speech = ucfirst($period) . ' you have ' . ($count == 1 ? 'one appointment' : $count . ' appointments')
			. ': ' . &_voice_funnel_list(map { $_->{'label'} . ' at ' . $_->{'clock'} } @shown) . $more . '.';
	}
	return { handled => 1, kind => 'agenda', period => $period, count => $count, speech => $speech };
}

sub voice_funnel_fast($text, $meta = {}) {
	my $low = lc(defined $text ? $text : '');
	# A stacked request ("play music, and go full screen") is one program for the
	# Guide's intent chain, not a single fast answer: letting one resolver claim
	# the whole line would drop the other commands.
	if (&_voice_funnel_help()) {
		my $clauses = eval { &help::guide_command_split($text) } || 0;
		return undef if $clauses >= 2;
	}
	# Notes and tasks claim their own shapes before any other resolver: a note
	# about the weather is a note, and a task list named after an app is a task
	# list. Neither can be mistaken for a forecast, a visit or a place.
	my $note = &voice_funnel_note_answer($text, $meta);
	return $note if $note;
	my $task = &voice_funnel_task_answer($text, $meta);
	return $task if $task;
	# The measure answers read the person's own readings before history can read
	# "when did I last weigh myself" as a visit.
	my $measure = &voice_funnel_measure_answer($text, $meta);
	return $measure if $measure;
	# The recall analytics (doing at a moment, longest, time spent, friends,
	# seen/unseen, last talk, most time) read the same appointments before the
	# weather/person/place/agenda/history resolvers can read the words as one of
	# their own shapes. An ambiguous person or period stays undef here.
	my $recall = &voice_recall_answer($text, $meta);
	return $recall if $recall;
	# The inventory panel and the warehouse shelf read the same appointments
	# and stock rows recall declines: relative periods it has no words for
	# ("three weeks ago"), anchored comparisons, and the shelf's own shapes
	# (on hand, running low, purchases). Each declines whatever does not
	# settle on one app or item, so the Guide keeps the turn.
	# How an app is doing against the budgets it has set, before the
	# inventory panel's own budget mode (which speaks only value, target
	# and status) and before the life answers' remaining line (which
	# speaks every reading as money and cannot read a duration entry):
	# settled budget questions go to the budget answer, everything else
	# falls through to them.
	my $budget = &voice_funnel_budget_answer($text, $meta);
	return $budget if $budget;
	my $inventory = &voice_funnel_inventory_answer($text, $meta);
	return $inventory if $inventory;
	my $warehouse = &voice_funnel_warehouse_answer($text, $meta);
	return $warehouse if $warehouse;
	# The accounting gaps the money tool leaves: statement lines,
	# breakdowns, income, refunds, transfers, averages, compares, open
	# bills and schedules, payments made and receivables. A plain balance
	# or spend total stays the money tool's and declines here.
	my $accounting = &voice_funnel_accounting_answer($text, $meta);
	return $accounting if $accounting;
	# The shopping list itself: what is on it, what is needed or wanted,
	# what is due to buy and why, one item's place, receipts and barcodes.
	# The errand market reads below still own the plain needs/wants shapes
	# they already speak; this parser settles the rest.
	my $market = &voice_funnel_market_answer($text, $meta);
	return $market if $market;
	# The till itself: open orders and their totals, catalogue prices,
	# what sold in a period, who is on shift, customers, quotes, the
	# floor and the printers. Money, budget and on-hand shapes decline
	# above (their own parsers ran first), and till commands decline to
	# the daily voice mirror below.
	my $store = &voice_funnel_store_answer($text, $meta);
	return $store if $store;
	# Mail, the gallery and the magazine in that order: each declines the
	# others' shapes (budget words, duration shapes, music shapes) before
	# claiming its own.
	my $email = &voice_funnel_email_answer($text, $meta);
	return $email if $email;
	my $gallery = &voice_funnel_gallery_answer($text, $meta);
	return $gallery if $gallery;
	my $news = &voice_funnel_news_answer($text, $meta);
	return $news if $news;
	# The house Office documents, after the magazine: each declines the
	# other panels' shapes (notes and tasks ran first above; mail, news,
	# photos and money shapes decline in the parser itself).
	my $office = &voice_funnel_office_answer($text, $meta);
	return $office if $office;
	# The player itself: where it is in the track, the queue as a list,
	# the speaker it plays through, the effects rack and the settings'
	# current state. Bare transport, named play, volume and the media
	# answer's own now-playing/next shapes decline here (see the parser).
	my $music = &voice_funnel_music_answer($text, $meta);
	return $music if $music;
	# The People panel itself: the roster, who is in a named group,
	# the coming birthdays, counts, groups and staff roles. The
	# person and history answers' own spoken shapes decline here and
	# settle later in this chain (see the parser).
	my $people = &voice_funnel_people_answer($text, $meta);
	return $people if $people;
	# The travel lists TravelVoice and the place funnel do not speak: the
	# measured places, the day's route in order, the trips, the cached
	# branch searches, the home-plate duties and the counts. Their own
	# where/distance/nearest shapes decline in the parser (see above).
	my $travel_query = &voice_funnel_travel_answer($text, $meta);
	return $travel_query if $travel_query;
	# The appointment log itself: period lists, counts, word search, a
	# named app/person/place/project/club filter, upcoming/recent and
	# booked time. Agenda's today/next, recall's analytics, history's
	# last-saw, money and spoken free/busy decline in the parser (see it).
	my $appointments = &voice_funnel_appointments_answer($text, $meta);
	return $appointments if $appointments;
	# The Studio's own engine and saved libraries: the last song and
	# song list, the transport, the engine, the palette and one pedal,
	# and the saved boards and racks. Music playback, volume, synth
	# presets, measuring and every command decline in the parser.
	my $studio = &voice_funnel_studio_answer($text, $meta);
	return $studio if $studio;
	# The Synth preset library: instruments, sounds matching words, one
	# sound and its named controls. Music playback, Studio transport
	# and pedals, volume, the open window's chosen sound and every
	# command decline in the parser (see it).
	my $synth = &voice_funnel_synth_answer($text, $meta);
	return $synth if $synth;
	# The call log itself: recent and missed calls, callers waiting for a
	# call back, voicemail, screened-call words, the screening switch and
	# live call state. Chat texting, who-a-person-is, last-saw and every
	# command decline in the parser (see it) - it only reads.
	my $phone = &voice_funnel_phone_answer($text, $meta);
	return $phone if $phone;
	# The Chat panel's conversations: lists, the latest, unread, a word
	# search and one conversation named by person. Email, pen-room, phone
	# call, who-is-person and command shapes decline in the parser.
	my $chat = &voice_funnel_chat_answer($text, $meta);
	return $chat if $chat;
	# The Embedded boards: batteries, presence, shown rooms and firmware
	# status. Host-computer battery, house climate/lights, people
	# presence and every command (firmware sends outright) decline in
	# the parser (see it) - it only reads.
	my $embedded = &voice_funnel_embedded_answer($text, $meta);
	return $embedded if $embedded;
	# The Folders jobs, queue, space and one folder's listing. Gallery and
	# music media, sealing business, office documents and every command
	# decline in the parser, and a locked folders shape declines there too,
	# leaving the locked speech to the tool when the model calls it.
	my $folders = &voice_funnel_folders_answer($text, $meta);
	return $folders if $folders;
	# The Network panel's stored record: status, the last applied
	# connection, saved networks/profiles, the management switch, the
	# stored public-IP lookup, the relay settings and lately seen JawnOS
	# Bluetooth devices. Live readings (internet, interfaces, VPN,
	# radio/signal, Bluetooth power), board radios, phone signal, power
	# and every command decline in the parser - it only reads.
	my $network = &voice_funnel_network_answer($text, $meta);
	return $network if $network;
	# The Health record: status, today's feelings and symptoms, recent
	# feelings listed or searched, one named symptom and a period's history.
	# Feeling logging and check-in answers, doctor/rest/sleep shapes, measure
	# shapes, people, travel and agenda shapes decline in the parser, and a
	# locked health shape declines there too, leaving the locked speech (and
	# the fingerprint ask) to the tool and the private core.
	my $health = &voice_funnel_health_answer($text, $meta);
	return $health if $health;
	# The Security panel's readable state: house lock status, paired
	# devices, waiting device requests, padlock contexts and gate,
	# recovery/share/rotation booleans, share counts and a lockdown.
	# Box-office approvals, Configure settings, embedded presence,
	# secret-value asks and every command (lock/unlock the house,
	# approve, revoke, rotate, restart) decline in the parser - it
	# only reads, and a locked shape declines there too, leaving the
	# locked speech (and the fingerprint ask) to the tool and the
	# private core.
	my $security = &voice_funnel_security_answer($text, $meta);
	return $security if $security;
	# The Sound panel's own reading: this machine's or a named target's
	# volume, the default output (current sound target), the other
	# outputs, the targets list, house channels, house level/profiles,
	# inputs and counts. Music playback/queue/outputs/effects, Stage
	# scenes and house devices, patchbay/engine meters, alarm chimes
	# and every volume command decline in the parser - commands keep
	# routing to the staged set_volume/set_target plans and the
	# nudge-volume spoken lane.
	my $sound = &voice_funnel_sound_answer($text, $meta);
	return $sound if $sound;
	my $stage = &voice_funnel_stage_answer($text, $meta);
	return $stage if $stage;
	# The IDE panel's remembered record: the Files or Agent mode, the tree's
	# root, the open tabs and the active one, the unfolded folders, the
	# remembered files and counts. Coding conversations, the terminal,
	# Office documents, Notes, the Folders app's jobs, the tree's children,
	# file text and buffers, saved state, editor theme/wrap/font and every
	# command decline in the parser - it only reads.
	my $ide = &voice_funnel_ide_answer($text, $meta);
	return $ide if $ide;
	# The Power panel's own stored record: the cached battery sample, the
	# saved plan and CPU limit for each source, the charge ceiling, the
	# sleep and display blocks, the last plan applied, and counts. Embedded
	# board, watch and deck batteries, a phone's battery, screen brightness,
	# sleep/rest and appointment shapes, the live CPU/thermal/fan readings,
	# the daemon probe, uptime and every command decline in the parser.
	my $power = &voice_funnel_power_answer($text, $meta);
	return $power if $power;
	# The Clock panel's own stored state: the running timers and shared
	# Reminders, the time left, the house alarms and the next ring, a snoozed
	# alarm, the clock's format and house time zone, the stored chimes and the
	# finished timers. Creating a reminder or an alarm declines to the
	# remind/schedule lanes and the Clock window, the agenda/free-busy window,
	# the browser's own world clock/stopwatch and every command decline in the
	# parser - starting/stopping a timer and snoozing stage through
	# help::clock_intent_plan.
	my $clock = &voice_funnel_clock_answer($text, $meta);
	return $clock if $clock;
	# The Notifications panel's own notices: the list, the latest, unread
	# and seen, a word/tag/app search, counts and status. Reminders (the
	# clock lane), email/chat/phone notification sources named by name,
	# the agenda and every command decline in the parser - clearing and
	# marking seen stage through notifications_intent_plan, and a bare
	# "what did I miss" with no notifications word stays ambiguous.
	my $notifications = &voice_funnel_notifications_answer($text, $meta);
	return $notifications if $notifications;
	# Wave 2's family resolvers: travel distance/nearest/named moment, media
	# counts/next episode, and the daily shapes. Each returns undef when it is not
	# sure, so the natural-language Guide keeps the turn.
	my $travel = &voice_travel_answer($text, $meta);
	return $travel if $travel;
	my $media = &voice_media_answer($text, $meta);
	return $media if $media;
	my $daily = &voice_daily_answer($text, $meta);
	return $daily if $daily;
	# Wave 3 family resolvers. Each returns undef when it is not sure, so the
	# natural-language Guide keeps the turn.
	my $life = &voice_life_answer($text, $meta);
	return $life if $life;
	my $errand = &voice_errand_answer($text, $meta);
	return $errand if $errand;
	my $machine = &voice_machine_answer($text, $meta);
	return $machine if $machine;
	my $world = &voice_world_answer($text, $meta);
	return $world if $world;
	# "weather station" is an app, not the forecast; leave that to the app grammar.
	return undef if $low =~ /\bstation\b/;
	# A weather question is answered from the forecast or the archive before the
	# history resolver can mistake the words for a visit. The time words are the
	# same set the target reader understands. Sunrise, sunset and "gets dark"
	# are the sun's own shapes and need no other weather word.
	my $sun_words = ($low =~ /\bsunrise\b|\bsunset\b/ ? 1
		: $low =~ /\b(?:get(?:s|ting)?|go(?:es|ing)?)\s+dark\b/ ? 1
		: $low =~ /\bsun\s+(?:comes?\s+up|go(?:es)?\s+down)\b/ ? 1 : 0);
	if (($low =~ /\bweather\b|\bforecast\b|\brain\b|\bsnow\b|\btemperature\b/ || $sun_words)
		&& ($sun_words || $low =~ /\b(?:what|how|when|will|was|were|did|does|is|forecast|tomorrow|today|yesterday|rain|snow|temperature|outside|high|low|wind|warmer|colder|compare)\b/)) {
		my $what = $low =~ /\brain\b|\bsnow\b|shower|precip/ ? 'precip'
			: $low =~ /\bhigh\b|\blow\b/ ? 'highlow'
			: $low =~ /\bwind\b/ ? 'wind'
			: $sun_words ? 'sun'
			: 'now';
		return &voice_funnel_weather_answer('', $what, $low);
	}
	# A person question claims its own shapes before history; an ambiguous name
	# or a shape history owns ("when did I last see ...") returns undef here.
	my $person = &voice_funnel_person_answer($text, $meta);
	return $person if $person;
	# A place question (where am I / where did I go / which place most) reads the
	# fixes and plates before history can read the same words as a visit.
	my $place = &voice_funnel_place_answer($text, $meta);
	return $place if $place;
	# The agenda reads the appointments in a day or week, or the next one, before
	# history can mistake an unnamed "next appointment" for a named visit.
	my $agenda = &voice_funnel_agenda_answer($text, $meta);
	return $agenda if $agenda;
	# History/visit questions read the person's own appointments. The resolver
	# returns undef when the entity or the question does not resolve, so the
	# router and the model keep their turns.
	my $history = &voice_funnel_history_answer($text, $meta);
	return $history if $history;
	return undef;
}

sub _voice_funnel_weather_location($text) {
	my $where = '';
	$where = $1 if $text =~ /(?:in|at|near)\s+([a-z][a-z\s'\-]{2,40})\s*$/;
	$where =~ s/^\s+|\s+$//g;
	# The weather tool's schema shows "Demo City" as its example place. A model
	# that echoes the example has not named a place, so do not move the forecast
	# onto it; the house's own ground is read instead.
	$where = '' if lc($where) eq 'demo city';
	if (length $where) {
		my $locs = eval { &subs::weather_locations() } || [];
		my @locs = ref $locs eq 'ARRAY' ? @$locs : ();
		my ($loc) = grep {
			my $name = lc($_->{'name'} // '');
			length($name) && (index($name, $where) >= 0 || index($where, $name) >= 0);
		} @locs;
		if ($loc && defined $loc->{'lat'} && defined $loc->{'lon'}) {
			return ($loc->{'lat'}, $loc->{'lon'}, ($loc->{'name'} // $where));
		}
	}
	# No real place was named: the home plate is the ground the forecast is
	# read on. A house that has not set one yet falls back to this device's fix.
	my $home = eval { &subs::weather_home_place() };
	return ($home->{'lat'}, $home->{'lon'}, ($home->{'name'} // 'home'))
		if $home && defined $home->{'lat'} && defined $home->{'lon'};
	my $fix = eval { &subs::weather_device_fix(&subs::signatorial_designer()) };
	return ($fix->{'lat'}, $fix->{'lon'}, 'here') if $fix;
	return;
}

my @VF_WEEKDAY_NAME = qw(sunday monday tuesday wednesday thursday friday saturday);
my %VF_WEEKDAY = map { $VF_WEEKDAY_NAME[$_] => $_ } 0 .. 6;
my %VF_MONTH = (
	january => 1, jan => 1, february => 2, feb => 2, march => 3, mar => 3,
	april => 4, apr => 4, may => 5, june => 6, jun => 6, july => 7, jul => 7,
	august => 8, aug => 8, september => 9, sep => 9, sept => 9,
	october => 10, oct => 10, november => 11, nov => 11, december => 12, dec => 12,
);
my @VF_MONTH_NAME = qw(_ January February March April May June July August September October November December);
my %VF_SEASON = (
	spring => [3, 1, 5, 31], summer => [6, 1, 8, 31],
	fall => [9, 1, 11, 30], autumn => [9, 1, 11, 30], winter => [12, 1, 2, 28],
);

sub _vf_leap($y) {
	return (($y % 4 == 0 && $y % 100 != 0) || $y % 400 == 0) ? 1 : 0;
}

sub _vf_day($date, $delta) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return $date;
	return Time::Piece->localtime($t->epoch + $delta * 86400)->strftime('%Y-%m-%d');
}

sub _vf_month_end($year, $month) {
	my $next = $month == 12 ? sprintf('%04d-01-01', $year + 1) : sprintf('%04d-%02d-01', $year, $month + 1);
	my $t = eval { Time::Piece->strptime($next, '%Y-%m-%d') } or return '';
	return &_vf_day($t->strftime('%Y-%m-%d'), -1);
}

sub _vf_month_shift($date, $n) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return ($date, $date);
	my ($y, $m) = ($t->year, $t->mon + $n);
	while ($m <= 0) { $m += 12; $y--; }
	while ($m > 12) { $m -= 12; $y++; }
	return (sprintf('%04d-%02d-01', $y, $m), &_vf_month_end($y, $m));
}

sub _vf_shift_years($date, $n) {
	my ($y, $m, $d) = $date =~ /^(\d{4})-(\d{2})-(\d{2})$/ or return '';
	my $t = eval { Time::Piece->strptime(sprintf('%04d-%02d-%02d', $y + $n, $m, $d), '%Y-%m-%d') };
	unless ($t) {
		# 29 February has no counterpart in a common year
		$t = eval { Time::Piece->strptime(sprintf('%04d-%02d-28', $y + $n, $m), '%Y-%m-%d') };
	}
	return $t ? $t->strftime('%Y-%m-%d') : '';
}

sub _vf_date_label($date) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return $date;
	return $t->strftime('%B') . ' ' . $t->mday . ', ' . $t->year;
}

sub _vf_day_name($date) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return '';
	return $t->strftime('%A');
}

sub _vf_week_start($date) {
	my $t = eval { Time::Piece->strptime($date, '%Y-%m-%d') } or return $date;
	my $back = $t->wday == 0 ? 6 : $t->wday - 1;   # Monday starts the week
	return &_vf_day($date, -$back);
}

sub _vf_last_week($today) {
	my $from = &_vf_day(&_vf_week_start($today), -7);
	return ($from, &_vf_day($from, 6));
}

sub _vf_this_week($today) {
	my $from = &_vf_week_start($today);
	return ($from, &_vf_day($from, 6));
}

sub _vf_next_week($today) {
	my $from = &_vf_day(&_vf_week_start($today), 7);
	return ($from, &_vf_day($from, 6));
}

sub _vf_last_season($today, $season) {
	my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') } or return ($today, $today);
	my ($sm, $sd, $em, $ed) = @{ $VF_SEASON{$season} || [3, 1, 5, 31] };
	my $y = $t->year;
	if ($season eq 'winter') {
		my $end_year = $y;
		my $end = sprintf('%04d-02-%02d', $end_year, &_vf_leap($end_year) ? 29 : 28);
		if ($end gt $today) {
			$end_year--;
			$end = sprintf('%04d-02-%02d', $end_year, &_vf_leap($end_year) ? 29 : 28);
		}
		return (sprintf('%04d-12-01', $end_year - 1), $end);
	}
	my $end = sprintf('%04d-%02d-%02d', $y, $em, $ed);
	if ($end gt $today) {
		$y--;
		$end = sprintf('%04d-%02d-%02d', $y, $em, $ed);
	}
	return (sprintf('%04d-%02d-%02d', $y, $sm, $sd), $end);
}

sub _vf_calendar_day($today, $year, $mon, $mday, $last_year = 0) {
	my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') } or return $today;
	my $explicit = (defined $year && $year =~ /^\d{4}$/) ? 1 : 0;
	my $y = $explicit ? $year : $t->year;
	$y = $t->year - 1 if !$explicit && $last_year;
	my $candidate = sprintf('%04d-%02d-%02d', $y, $mon, $mday);
	my $valid = eval { Time::Piece->strptime($candidate, '%Y-%m-%d') };
	return '' unless $valid;
	# No year named: the coming occurrence while it is in the forecast, else the
	# most recent one. "March 5" in November is this year; "December 20" is last
	# year, because that is the last time it happened.
	if (!$explicit && !$last_year) {
		my $ahead = &subs::weather_days_between($today, $candidate);
		if (defined $ahead && $ahead > 14) {
			$candidate = sprintf('%04d-%02d-%02d', $y - 1, $mon, $mday);
		}
	}
	return $candidate;
}

sub _vf_round($v) {
	return undef unless defined $v && "$v" =~ /^-?\d+(?:\.\d+)?$/;
	my $n = 0 + $v;
	return int($n * 10 + ($n < 0 ? -0.5 : 0.5)) / 10;
}

sub _vf_avg {
	my @v = grep { defined } @_;
	return undef unless @v;
	my $sum = 0;
	$sum += $_ for @v;
	return $sum / @v;
}

# The part of the day a weather question names, as a local-hour half-open window
# [start, end). The words are the person's own: morning, afternoon, evening and
# tonight. Returns undef when no part is named, so a plain "will it rain" reads
# the whole next twelve hours.
sub _vf_daypart($s) {
	$s = lc(defined $s ? "$s" : '');
	$s =~ s/[^a-z0-9\s]+/ /g;
	return { start => 5,  end => 12, label => 'this morning' }   if $s =~ /\bmorning\b/;
	return { start => 12, end => 18, label => 'this afternoon' } if $s =~ /\bafternoon\b/;
	return { start => 18, end => 22, label => 'this evening' }   if $s =~ /\bevening\b/;
	return { start => 18, end => 24, label => 'tonight' }        if $s =~ /\btonight\b/;
	return undef;
}

# The day or stretch a weather question names. Returns
#   { from, to, label, compare }
# or undef when the words name no time at all. "compare" is last_year,
# last_month or last_week, and the same period is read again for the answer.
sub _voice_funnel_weather_target($when, $text) {
	my $now = &subs::rightNow();
	my $today = &subs::weather_day_key($now);
	my $s = lc(join(' ', (defined $when ? $when : ''), (defined $text ? $text : '')));
	$s =~ s/\x{2019}/'/g;
	$s =~ s/[^a-z0-9\s\/:.-]+/ /g;
	$s =~ s/\bplease\b//g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return undef unless length $s;

	my $compare = '';
	if ($s =~ /\b(?:compare|compared|versus|vs|difference|warmer|colder|hotter|cooler|wetter|drier)\b/) {
		$compare = 'last_year' if $s =~ /\blast year\b|\byear ago\b/;
		$compare = 'last_month' if $s =~ /\blast month\b/;
		$compare = 'last_week' if $s =~ /\blast week\b/;
		if (length $compare) {
			# the comparison phrase is not the time being asked about
			$s =~ s/\b(?:than|versus|vs|compared to|compare with|to)\s+last (?:year|month|week)\b//g;
			$s =~ s/\b(?:warmer|colder|hotter|cooler|wetter|drier)\s+last (?:year|month|week)\b//g;
			$s =~ s/\blast (?:year|month|week)\b//g if $s =~ /\b(?:warmer|colder|hotter|cooler|wetter|drier)\b/;
		}
	}
	my $last_year = (!$compare && $s =~ /\blast year\b/) ? 1 : 0;

	my ($from, $to, $label);
	if ($s =~ /\b(\d{4})-(\d{2})-(\d{2})\b/) {
		my ($y, $m, $d) = ($1, $2, $3);
		$from = $to = sprintf('%04d-%02d-%02d', $y, $m, $d);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:,?\s+(\d{4}))?\b/) {
		my ($mon, $mday, $year) = ($VF_MONTH{$1}, $2, $3);
		$from = $to = &_vf_calendar_day($today, $year, $mon, $mday, $last_year);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(\d{1,2})(?:st|nd|rd|th)?\s+(?:of\s+)?(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\.?(?:,?\s+(\d{4}))?\b/) {
		my ($mday, $mon, $year) = ($1, $VF_MONTH{$2}, $3);
		$from = $to = &_vf_calendar_day($today, $year, $mon, $mday, $last_year);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(\d{1,3}|a|one)\s+(day|days|week|weeks|month|months|year|years)\s+ago\b/) {
		my $n = ($1 eq 'a' || $1 eq 'one') ? 1 : 0 + $1;
		my $unit = $2;
		if ($unit =~ /^day/) {
			$from = $to = &_vf_day($today, -$n);
			$label = 'on ' . &_vf_date_label($from);
		}
		elsif ($unit =~ /^week/) {
			$from = &_vf_day($today, -7 * $n);
			$to = &_vf_day($from, 6);
			$label = 'the week of ' . &_vf_date_label($from);
		}
		elsif ($unit =~ /^month/) {
			my ($fy) = &_vf_month_shift($today, -$n);
			my ($y, $m) = split /-/, $fy;
			$from = sprintf('%04d-%02d-01', $y, $m);
			$to = &_vf_month_end($y, $m);
			$label = 'in ' . $VF_MONTH_NAME[$m] . ' ' . $y;
		}
		else {
			$from = $to = &_vf_shift_years($today, -$n);
			$label = 'on ' . &_vf_date_label($from);
		}
	}
	elsif ($s =~ /\b(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\.?\s+(\d{4})\b/) {
		my ($mon, $y) = ($VF_MONTH{$1}, $2);
		$from = sprintf('%04d-%02d-01', $y, $mon);
		$to = &_vf_month_end($y, $mon);
		$label = 'in ' . $VF_MONTH_NAME[$mon] . ' ' . $y;
	}
	elsif ($s =~ /\b(?:in|during|for)\s+(january|jan|february|feb|march|mar|april|apr|may|june|jun|july|jul|august|aug|september|sep|sept|october|oct|november|nov|december|dec)\b/) {
		my $mon = $VF_MONTH{$1};
		my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') };
		my $y = $t ? $t->year : (localtime)[5] + 1900;
		$y-- if &_vf_month_end($y, $mon) gt $today;
		$from = sprintf('%04d-%02d-01', $y, $mon);
		$to = &_vf_month_end($y, $mon);
		$label = 'in ' . $VF_MONTH_NAME[$mon] . ' ' . $y;
	}
	elsif ($s =~ /\bday after tomorrow\b/) {
		$from = $to = &_vf_day($today, 2);
		$label = 'the day after tomorrow';
	}
	elsif ($s =~ /\btomorrow\b/) {
		$from = $to = &_vf_day($today, 1);
		$label = 'tomorrow';
	}
	elsif ($s =~ /\byesterday\b/) {
		$from = $to = &_vf_day($today, -1);
		$label = 'yesterday';
	}
	elsif ($s =~ /\btoday\b|\btonight\b|\bnow\b|\bcurrently\b/) {
		$from = $to = $today;
		$label = 'today';
	}
	elsif ($s =~ /\blast\s+(week|month|year|spring|summer|fall|autumn|winter)\b/) {
		my $p = $1;
		if ($p eq 'week') {
			($from, $to) = &_vf_last_week($today);
			$label = 'last week (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
		elsif ($p eq 'month') {
			($from, $to) = &_vf_month_shift($today, -1);
			my ($y, $m) = split /-/, $from;
			$label = 'last month (' . $VF_MONTH_NAME[$m] . ' ' . $y . ')';
		}
		elsif ($p eq 'year') {
			$from = $to = &_vf_shift_years($today, -1);
			$label = 'a year ago today';
		}
		else {
			($from, $to) = &_vf_last_season($today, $p);
			$label = 'last ' . $p . ' (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
	}
	elsif ($s =~ /\bthis\s+(week|month)\b/) {
		my $p = $1;
		if ($p eq 'week') {
			($from, $to) = &_vf_this_week($today);
			$label = 'this week (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
		else {
			($from, $to) = &_vf_month_shift($today, 0);
			my ($y, $m) = split /-/, $from;
			$label = 'this month (' . $VF_MONTH_NAME[$m] . ' ' . $y . ')';
		}
	}
	elsif ($s =~ /\bnext\s+(week|month)\b/) {
		my $p = $1;
		if ($p eq 'week') {
			($from, $to) = &_vf_next_week($today);
			$label = 'next week (' . &_vf_date_label($from) . ' to ' . &_vf_date_label($to) . ')';
		}
		else {
			($from, $to) = &_vf_month_shift($today, 1);
			my ($y, $m) = split /-/, $from;
			$label = 'next month (' . $VF_MONTH_NAME[$m] . ' ' . $y . ')';
		}
	}
	elsif ($s =~ /\b(last|next)\s+(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my ($which, $name) = ($1, $2);
		my $target = $VF_WEEKDAY{$name};
		my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') };
		my $today_w = $t ? $t->wday : 0;
		my $ahead = ($target - $today_w + 7) % 7;
		if ($which eq 'last') {
			my $back = ($today_w - $target + 7) % 7;
			$back = 7 if $back == 0;
			$from = $to = &_vf_day($today, -$back);
		}
		else {
			$ahead = 7 if $ahead == 0;
			$ahead += 7 if $ahead > 0 && $ahead < 7;
			$from = $to = &_vf_day($today, $ahead);
		}
		$label = 'on ' . &_vf_day_name($from) . ', ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday)\b/) {
		my $target = $VF_WEEKDAY{$1};
		my $t = eval { Time::Piece->strptime($today, '%Y-%m-%d') };
		my $today_w = $t ? $t->wday : 0;
		my $ahead = ($target - $today_w + 7) % 7;
		$from = $to = &_vf_day($today, $ahead);
		$label = $ahead == 0 ? 'today' : ($ahead == 1 ? 'tomorrow' : 'on ' . &_vf_day_name($from) . ', ' . &_vf_date_label($from));
	}
	elsif ($s =~ /\bin\s+(\d{1,2})\s+(day|days|week|weeks)\b/) {
		my $n = 0 + $1;
		my $days = $2 =~ /^week/ ? $n * 7 : $n;
		$from = $to = &_vf_day($today, $days);
		$label = 'on ' . &_vf_date_label($from);
	}
	elsif ($s =~ /\b(\d{1,2})\s+days?\s+from\s+now\b/) {
		$from = $to = &_vf_day($today, 0 + $1);
		$label = 'on ' . &_vf_date_label($from);
	}
	if (!defined $from && length $compare) {
		$from = $to = $today;
		$label = 'today';
	}
	return undef unless defined $from && length $from;
	$label = 'on ' . &_vf_date_label($from) unless defined $label && length $label;
	return { from => $from, to => $to, label => $label, compare => $compare };
}

# The days of a range, from the forecast while it reaches and from Open-Meteo's
# archive for the past. Each row carries its own source so the answer can say
# which record it read.
sub _voice_funnel_weather_range_days($lat, $lon, $from, $to) {
	return [] unless defined $from && defined $to && length $from && length $to && $from le $to;
	my %rows;
	my $today = &subs::weather_day_key(&subs::rightNow());
	if ($to ge $today) {
		my $w = eval { &subs::weather_fetch($lat, $lon, {}) };
		if ($w && ref $w eq 'HASH' && !$w->{'error'}) {
			foreach my $d (@{ $w->{'daily'} || [] }) {
				my $date = $d->{'date'} // '';
				next unless $date ge $from && $date le $to;
				$rows{$date} = { %$d, source => 'forecast' };
			}
		}
	}
	my @missing;
	my $d = $from;
	my $guard = 0;
	while ($d le $to && $guard++ < 400) {
		push @missing, $d if $d lt $today && !$rows{$d};
		$d = &_vf_day($d, 1);
	}
	if (@missing) {
		my $archive = eval { &subs::weather_history_archive_days($lat, $lon, $missing[0], $missing[-1]) } || {};
		foreach my $row (@{ $archive->{'days'} || [] }) {
			my $date = $row->{'date'} // '';
			next unless length $date;
			$rows{$date} = { %$row, source => 'archive' };
		}
	}
	return [ map { $rows{$_} } sort keys %rows ];
}

sub _voice_funnel_weather_range_speech($target, $days, $what, $place) {
	my @d = @{ $days || [] };
	return '' unless @d;
	my $archive = 1;
	$archive = 0 if grep { ($_->{'source'} // '') ne 'archive' } @d;
	my $label = $target->{'label'} // ('on ' . &_vf_date_label($target->{'from'}));
	my $head = $label;
	if ($archive) {
		my $tail = $label;
		$tail =~ s/^(?:on|in|from)\s+//;
		$head = "Open-Meteo's record for " . $tail;
	}
	if (@d == 1) {
		my $d = $d[0];
		my @bits;
		if (($what // '') eq 'precip') {
			if (defined $d->{'precip_mm'}) { push @bits, &_vf_round($d->{'precip_mm'}) . ' mm of rain'; }
			elsif (defined $d->{'precip_prob'}) { push @bits, &_vf_round($d->{'precip_prob'}) . '% chance of precipitation'; }
			else { push @bits, 'no precipitation figure'; }
		}
		elsif (($what // '') eq 'highlow') {
			push @bits, 'high ' . &_vf_round($d->{'high'}) if defined $d->{'high'};
			push @bits, 'low ' . &_vf_round($d->{'low'}) if defined $d->{'low'};
		}
		else {
			push @bits, lc($d->{'condition'}) if length($d->{'condition'} // '');
			push @bits, 'high ' . &_vf_round($d->{'high'}) if defined $d->{'high'};
			push @bits, 'low ' . &_vf_round($d->{'low'}) if defined $d->{'low'};
			if (defined $d->{'precip_mm'} && $d->{'precip_mm'} > 0) { push @bits, &_vf_round($d->{'precip_mm'}) . ' mm of rain'; }
			elsif (defined $d->{'precip_prob'}) { push @bits, &_vf_round($d->{'precip_prob'}) . '% chance of precipitation'; }
			if (($what // '') eq 'wind' && defined $d->{'wind_speed'}) {
				push @bits, 'wind ' . &_vf_round($d->{'wind_speed'}) . ' kilometres an hour' . (length($d->{'wind_direction'} // '') ? ' from the ' . $d->{'wind_direction'} : '');
			}
		}
		@bits = ('no reading') unless @bits;
		return ucfirst($head) . $place . ': ' . join(', ', @bits) . '.';
	}
	my @highs = grep { defined } map { $_->{'high'} } @d;
	my @lows = grep { defined } map { $_->{'low'} } @d;
	my @precips = grep { defined } map { $_->{'precip_mm'} } @d;
	my %conditions;
	$conditions{$_->{'condition'}}++ for grep { length($_->{'condition'} // '') } @d;
	my @bits;
	if (($what // '') eq 'precip') {
		my $total = 0;
		$total += $_ for @precips;
		@bits = @precips ? ('about ' . &_vf_round($total) . ' mm of rain') : ('no rainfall figure');
	}
	elsif (($what // '') eq 'highlow') {
		my $mh = &_vf_avg(@highs);
		my $ml = &_vf_avg(@lows);
		push @bits, 'highs averaging ' . &_vf_round($mh) if defined $mh;
		push @bits, 'lows averaging ' . &_vf_round($ml) if defined $ml;
	}
	else {
		my $mh = &_vf_avg(@highs);
		my $ml = &_vf_avg(@lows);
		push @bits, 'highs averaging ' . &_vf_round($mh) if defined $mh;
		push @bits, 'lows averaging ' . &_vf_round($ml) if defined $ml;
		my ($top) = sort { $conditions{$b} <=> $conditions{$a} || $a cmp $b } keys %conditions;
		push @bits, 'mostly ' . lc($top) if defined $top && length $top;
		my $total = 0;
		$total += $_ for @precips;
		push @bits, &_vf_round($total) . ' mm of rain' if @precips && $total > 0;
	}
	@bits = ('no reading') unless @bits;
	return ucfirst($head) . $place . ': ' . join(', ', @bits) . '.';
}

sub _voice_funnel_weather_compare_range($target) {
	my $kind = $target->{'compare'} // '';
	return () unless length $kind;
	my ($from, $to) = ($target->{'from'}, $target->{'to'});
	return () unless defined $from && defined $to && length $from && length $to;
	if ($kind eq 'last_year') {
		return (&_vf_shift_years($from, -1), &_vf_shift_years($to, -1), 'the same time last year');
	}
	if ($kind eq 'last_month') {
		my ($f, $t) = &_vf_month_shift($from, -1);
		return ($f, $t, 'the month before');
	}
	if ($kind eq 'last_week') {
		return (&_vf_day($from, -7), &_vf_day($to, -7), 'the week before');
	}
	return ();
}

sub _voice_funnel_weather_compare_speech($days, $cdays, $clabel, $what) {
	my @t = @{ $days || [] };
	my @c = @{ $cdays || [] };
	return '' unless @t && @c;
	if (($what // '') eq 'precip') {
		my ($tt, $tn, $ct, $cn) = (0, 0, 0, 0);
		foreach my $d (@t) { if (defined $d->{'precip_mm'}) { $tt += $d->{'precip_mm'}; $tn++; } }
		foreach my $d (@c) { if (defined $d->{'precip_mm'}) { $ct += $d->{'precip_mm'}; $cn++; } }
		return '' unless $tn && $cn;
		my $word = $tt > $ct + 0.5 ? 'wetter' : ($tt < $ct - 0.5 ? 'drier' : 'about as wet');
		return ' That was ' . $word . ' than ' . $clabel . ' (' . &_vf_round($tt) . ' mm against ' . &_vf_round($ct) . ').';
	}
	my $th = &_vf_avg(map { $_->{'high'} } @t);
	my $ch = &_vf_avg(map { $_->{'high'} } @c);
	my $tl = &_vf_avg(map { $_->{'low'} } @t);
	my $cl = &_vf_avg(map { $_->{'low'} } @c);
	return '' unless defined $th && defined $ch;
	my $diff = $th - $ch;
	my $word = $diff > 0.5 ? 'warmer' : ($diff < -0.5 ? 'cooler' : 'about the same');
	my $amount = ($diff > 0.5 || $diff < -0.5) ? ' by ' . &_vf_round(abs($diff)) . ' degrees' : '';
	my $speech = ' That is ' . $word . $amount . ' than ' . $clabel . ' (a high of ' . &_vf_round($th) . ' against ' . &_vf_round($ch);
	$speech .= '; a low of ' . &_vf_round($tl) . ' against ' . &_vf_round($cl) if defined $tl && defined $cl;
	return $speech . ').';
}

# A sun time as a person reads it: "5:45 PM". The forecast carries an ISO
# timestamp whose clock part is the local time at the place.
sub _voice_funnel_sun_clock($iso) {
	my ($h, $m);
	if (($iso // '') =~ /T(\d{1,2}):(\d{2})/) { ($h, $m) = ($1 + 0, $2); }
	elsif (($iso // '') =~ /^(\d{1,2}):(\d{2})/) { ($h, $m) = ($1 + 0, $2); }
	else { return ''; }
	my $ap = $h >= 12 ? 'PM' : 'AM';
	$h %= 12;
	$h = 12 if $h == 0;
	return $h . ':' . sprintf('%02d', $m) . ' ' . $ap;
}

sub voice_funnel_weather_answer($when, $what, $text = '') {
	my ($lat, $lon, $location_label) = &_voice_funnel_weather_location($text);
	unless (defined $lat && defined $lon) {
		return { handled => 1, kind => 'weather', speech => 'I do not have a recent location for the weather.' };
	}
	my $target = &_voice_funnel_weather_target($when, $text);
	# Sunrise and sunset are one day of the forecast, not a weather range. A day
	# outside it, or a day whose record has no sun time, leaves the turn.
	if (($what // '') eq 'sun') {
		my $today = &subs::weather_day_key(&subs::rightNow());
		my ($from, $label) = ($today, 'today');
		if ($target && defined $target->{'from'} && length $target->{'from'}) {
			return undef if defined $target->{'to'} && length $target->{'to'} && $target->{'to'} ne $target->{'from'};
			$from = $target->{'from'};
			$label = $target->{'label'} // ('on ' . $from);
		}
		my $ask = lc(join(' ', defined($when) ? $when : '', defined($text) ? $text : ''));
		my $want_rise = $ask =~ /\bsunrise\b|\bdawn\b|\bsun\s+(?:comes?\s+up|rises?)\b/ ? 1 : 0;
		my $want_set = $ask =~ /\bsunset\b|\bdusk\b|\b(?:get(?:s|ting)?|go(?:es|ing)?)\s+dark\b|\bsun\s+go(?:es)?\s+down\b/ ? 1 : 0;
		my $w = eval { &subs::weather_fetch($lat, $lon, { provider => 'openmeteo' }) };
		return undef unless $w && ref $w eq 'HASH' && !$w->{'error'};
		my ($day) = grep { ($_->{'date'} // '') eq $from } @{ $w->{'daily'} || [] };
		return undef unless $day;
		my $rise = &_voice_funnel_sun_clock($day->{'sunrise'});
		my $set = &_voice_funnel_sun_clock($day->{'sunset'});
		my $place = (length($location_label // '') && $location_label ne 'here') ? ' in ' . $location_label : '';
		my $speech;
		if ($want_rise && !$want_set) {
			return undef unless length $rise;
			$speech = 'The sun rises ' . $label . ' at ' . $rise . $place . '.';
		}
		elsif ($want_set && !$want_rise) {
			return undef unless length $set;
			$speech = 'The sun sets ' . $label . ' at ' . $set . $place . '.';
		}
		else {
			return undef unless length $rise && length $set;
			$speech = ucfirst($label) . ' the sun rises at ' . $rise . ' and sets at ' . $set . $place . '.';
		}
		return { handled => 1, kind => 'weather', what => 'sun', speech => $speech };
	}
	# Rain today is a time, not a daily percentage: read the hourly forecast and
	# say the first slot above the threshold, or say plainly that none is coming
	# in the next twelve hours. A day further out keeps the daily range, whose
	# own speech carries that day's chance.
	if (($what // '') eq 'precip') {
		my $today = &subs::weather_day_key(&subs::rightNow());
		my $from = ($target && length($target->{'from'} // '')) ? $target->{'from'} : $today;
		if ($from eq $today) {
			my $daypart = &_vf_daypart(join(' ',
				defined $when ? $when : '', defined $text ? $text : ''));
			my $w = eval { &subs::weather_fetch($lat, $lon, {}) };
			unless ($w && ref $w eq 'HASH' && !$w->{'error'}) {
				return { handled => 1, kind => 'weather', speech => 'Weather is unavailable right now.' };
			}
			my $now = &subs::rightNow();
			my $threshold = 40;
			my @slots = grep {
				my $t = $_->{'time'} || 0;
				$t >= $now && $t <= $now + 12 * 3600000;
			} @{ $w->{'hourly'} || [] };
			my $hit;
			foreach my $h ( @slots ) {
				my $p = $h->{'precip_prob'};
				next unless defined $p && $p >= $threshold;
				if ($daypart) {
					my @lt = localtime(int(($h->{'time'} || 0) / 1000));
					# localtime wraps midnight to 0; a "tonight" window ends at 24.
					my $hour = $lt[2] == 0 ? 24 : $lt[2];
					next unless $hour >= $daypart->{'start'} && $hour < $daypart->{'end'};
				}
				$hit = $h;
				last;
			}
			my $place = (length($location_label // '') && $location_label !~ /^(?:here|home)$/i)
				? ' in ' . $location_label : '';
			if ($hit) {
				my @lt = localtime(int(($hit->{'time'} || 0) / 1000));
				my $hour = $lt[2];
				my $h12 = $hour % 12;
				$h12 = 12 if $h12 == 0;
				return { handled => 1, kind => 'weather',
					speech => 'Rain from about ' . $h12 . ($hour >= 12 ? 'pm' : 'am') . $place . '.' };
			}
			return { handled => 1, kind => 'weather',
				speech => 'No rain ' . ($daypart ? $daypart->{'label'} : 'in the next 12 hours') . $place . '.' };
		}
	}
	if ($target && length($target->{'from'} // '')) {
		my $place = (length($location_label // '') && $location_label ne 'here') ? ' in ' . $location_label : '';
		my $days = &_voice_funnel_weather_range_days($lat, $lon, $target->{'from'}, $target->{'to'});
		unless (@{$days}) {
			my $missing = $target->{'label'} // 'that time';
			$missing =~ s/^(?:on|in|from)\s+//;
			return { handled => 1, kind => 'weather', speech => 'I have no weather record for ' . lc($missing) . $place . '.' };
		}
		my $speech = &_voice_funnel_weather_range_speech($target, $days, $what, $place);
		my ($cf, $ct, $clabel) = &_voice_funnel_weather_compare_range($target);
		if (length($cf // '')) {
			my $cdays = &_voice_funnel_weather_range_days($lat, $lon, $cf, $ct);
			if (@{$cdays}) {
				$speech .= &_voice_funnel_weather_compare_speech($days, $cdays, $clabel, $what);
			}
			else {
				$speech .= ' I have no record for ' . $clabel . ' to compare.';
			}
		}
		return { handled => 1, kind => 'weather', speech => $speech };
	}
	my $w = eval { &subs::weather_fetch($lat, $lon, {}) };
	unless ($w && ref $w eq 'HASH' && !$w->{'error'}) {
		return { handled => 1, kind => 'weather', speech => 'Weather is unavailable right now.' };
	}
	my $cur = $w->{'current'} || {};
	my $place = length($location_label) ? ' in ' . $location_label : '';
	my $temp = $cur->{'temperature'};
	my $cond = $cur->{'condition'} || '';
	if (($when // '') eq 'tomorrow') {
		my $key = &subs::weather_day_key(&subs::rightNow() + 86400000);
		my ($day) = grep { ($_->{'date'} // '') eq $key } @{ $w->{'daily'} || [] };
		unless ($day) {
			return { handled => 1, kind => 'weather', speech => 'I do not have a forecast for tomorrow yet.' };
		}
		my @bits;
		push @bits, 'Tomorrow' . $place . ':';
		push @bits, lc($day->{'condition'}) if length($day->{'condition'} // '');
		push @bits, 'high ' . $day->{'high'} if defined $day->{'high'} && $day->{'high'} ne '';
		push @bits, 'low ' . $day->{'low'} if defined $day->{'low'} && $day->{'low'} ne '';
		push @bits, ($day->{'precip_prob'} // 0) . '% chance of precipitation' if defined $day->{'precip_prob'};
		return { handled => 1, kind => 'weather', speech => join(', ', @bits) . '.' };
	}
	if (($what // '') eq 'highlow') {
		my ($day) = @{ $w->{'daily'} || [] };
		return { handled => 1, kind => 'weather', speech => 'I do not have today’s high and low.' } unless $day;
		return { handled => 1, kind => 'weather', speech => 'Today' . $place . ': high ' . ($day->{'high'} // '?') . ', low ' . ($day->{'low'} // '?') . (length($day->{'condition'} // '') ? ', ' . lc($day->{'condition'}) : '') . '.' };
	}
	if (($what // '') eq 'wind') {
		return { handled => 1, kind => 'weather', speech => 'The wind is ' . ($cur->{'wind_speed'} // '?') . ' kilometres an hour' . (length($cur->{'wind_direction'} // '') ? ' from the ' . $cur->{'wind_direction'} : '') . $place . '.' };
	}
	unless (defined $temp && $temp ne '') {
		return { handled => 1, kind => 'weather', speech => 'I have no current temperature' . $place . '.' };
	}
	my $speech = 'It is ' . $temp . ' degrees' . (length $cond ? ' and ' . lc($cond) : '') . $place;
	$speech .= ', feels like ' . $cur->{'feels_like'} if defined $cur->{'feels_like'} && $cur->{'feels_like'} ne '';
	return { handled => 1, kind => 'weather', speech => $speech . '.' };
}

1;

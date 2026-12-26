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
our $voice_funnel_self_measure_apps;
our %VF_MEASURE_META;
our %VF_MONTH;
our %VF_SEASON;
our %VF_WEEKDAY;
our @VF_AGENDA_EVENT_TYPES;
our @VF_MONTH_NAME;
our @VF_WEEKDAY_NAME;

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
our %voice_funnel_history_strip = map { $_ => 1 } qw(
	hey jawn please tell me when whens what whats which how long many
	time times did was were is are am be been being do does done have has had
	i we you me my our us your last first next previous latest
	see saw seen visit visited visiting visits stay stayed staying
	go went going at to with from the a an that this
	it there about of in on for
);

# A question with no named thing ("when is the next appointment") is left to the
# model: it is a real question, but it is not answerable from one app's rows.
our %voice_funnel_history_generic = map { $_ => 1 } qw(
	appointment appointments event events meeting meetings
	record records entry entries thing things stuff something
);

# "When did I last message Casey" names a person, but it is a mail question, not
# an appointment-history one. Leave it to the Guide rather than answer from the
# wrong table.
our %voice_funnel_history_not = map { $_ => 1 } qw(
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
our %VF_NOTE_TOPIC_STOP = map { $_ => 1 } qw(the a an my our that this these those of);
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
our %VF_COMMAND_VERB = map { $_ => 1 }
	qw(play pause resume stop start begin end halt launch run open close put set
	   make turn switch toggle go enter exit leave take bring create delete
	   remove rename move edit save share send upload download change choose
	   fill add cancel reply forward archive trash mark);
our %VF_QUERY_LEAD = map { $_ => 1 }
	qw(what which how where when who whose why list show search find any all the
	   my your our his her their its this that these those did do does is are
	   was were have has can could would will photos photo pictures picture
	   images image videos video recordings recording gallery galleries albums
	   album camera unclaimed emails email mail inbox letters letter messages
	   message news article articles headlines headline documents document notes
	   note tasks task appointments appointment chats chat people person);
our %VF_NOISE_LEAD = map { $_ => 1 }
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


$INC{"JawnOS/Domain/VoiceFunnel.pm"} = __FILE__;
require "JawnOS/Domain/VoiceFunnel2.pm";

1;

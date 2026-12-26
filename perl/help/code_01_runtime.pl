package help;
use strict;
no warnings;
use Mojo::Util qw(xml_escape);
use Mojo::JSON ();
use Time::Local ();

our $ABILITY_PROMPT_CAP;
our $APP_ACTION_INDEX_N;
our $DATA_PLAN_CONFIDENCE_MIN;
our $DEFINITION_COMPACT_KEY;
our $DEFINITION_COMPACT_ROWS;
our $DEFINITION_COMPACT_SOURCE;
our $DEFINITION_PROMPT_K;
our $DEFINITION_PROMPT_TOP_K;
our $DEFINITION_RETRIEVAL_NOTICE;
our $DELAYED_SPAN;
our $GUIDE_RULES_CAP_CHARS;
our $GUIDE_RULES_CAP_COUNT;
our $MACRO_PROMPT_MAX;
our $PROMPT_TOOL_SET_CACHE_MAX;
our $RETRIEVAL_RECENT_MAX;
our $capability_policy_source;
our $help_parts_dir;
our $live_ollama_memo;
our $prompt_write_intent;
our $verified_default;
our %APP_ACTIONS_BY_APP;
our %APP_ACTION_INDEX;
our %CAPABILITIES_FILLER;
our %CAPABILITIES_VERB;
our %CAPABILITY_MODEL;
our %CAPABILITY_POLICY;
our %CONTRACT_FALLBACK_STATIC;
our %DATA_PLAN_ANALYTICAL;
our %DATA_PLAN_PERIOD_PREVIOUS;
our %DATA_PLAN_PERIOD_UNIT;
our %DATA_PLAN_REFINEMENT_FILLER;
our %DATA_PLAN_SESSION_WORD;
our %DATA_PLAN_STEPS_TIME;
our %DATA_PLAN_STOP;
our %DATA_PLAN_WRITE;
our %DELAYED_NOT_APPOINTMENT;
our %GUIDE_SPLIT_VERB;
our %PROMPT_TOOL_BASE;
our %PROMPT_TOOL_SET_CACHE;
our %PROMPT_TOOL_STOP;
our %PROMPT_TOOL_WRITE;
our %START_NOT_APPOINTMENT;
our %STOP_NOT_APPOINTMENT;
our %VOICE_LEGACY_EXTRA_STATIC;
our %example_configure_tab;
our %live_token;
our %shortcuts;
our %topic;
our @CAPABILITY_POLICY_GENERATED;
our @CAPABILITY_POLICY_ORDER;
our @CONTRACT_FALLBACK_ORDER;
our @DATA_PLAN_PERIOD;
our @PROMPT_ANALYTICAL_PHRASES;
our @PROMPT_ANALYTICAL_WORDS;
our @PROMPT_TOOL_SET_CACHE_ORDER;
our @QUICK_REPLY;
our @RETRIEVAL_RECENT;
our @VOICE_LEGACY_EXTRA;
our @shortcut_order;

sub _data_plan_duration_since_say {
	my ($app, $since, $event) = @_;
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $plan = {
		table   => 'appointments',
		metric  => 'duration',
		filters => [ { column => 'app', op => '=', value => $app } ],
		range   => { column => 'timestamp', from => $since, to => $now },
	};
	return _data_plan_duration_say($plan, "since $event");
}

# The app on the left of a "… since <event>" duration question. The whole
# "since …" tail comes off, including the wake phrases and an explicit
# start/stop verb, so only the app's own word is left.
sub _data_plan_duration_app_before_since {
	my ($norm) = @_;
	my $t = $norm;
	$t =~ s/(?<![a-z0-9])since\s+(?:i\s+)?(?:woke\s+up|waking\s+up|got\s+up|getting\s+up)\s*\z/ /;
	$t =~ s/(?<![a-z0-9])since\s+(?:the\s+)?(?:start\s+of\s+)?(?:last\s+)?[a-z][a-z0-9_-]*(?:\s+(?:ended|stopped|finished|started|began|begun))?\s*\z/ /;
	my ($word, $ambiguous) = _data_plan_duration_app($t);
	return undef if $ambiguous || !defined $word;
	return _data_plan_app_resolve_word($word);
}

# A "since <event>" duration. Only a word the appointment layer knows is an
# event; "christmas" is deliberately excluded because it is the calendar
# period the caller already reads, even though the house also has an app by
# that name.
sub _data_plan_duration_since {
	my ($norm, $window_app) = @_;
	return undef unless _data_plan_time_question($norm);
	my $wake = 0;
	my $event_word;
	my $ended = 0;
	my $explicit_start = 0;
	if ($norm =~ /(?<![a-z0-9])since\s+(?:i\s+)?(?:woke\s+up|waking\s+up|got\s+up|getting\s+up)\s*\z/) {
		$wake = 1;
	}
	elsif ($norm =~ /(?<![a-z0-9])since\s+(?:last\s+)?([a-z][a-z0-9_-]*)\s+(?:ended|stopped|finished)\s*\z/) {
		$event_word = $1;
		$ended = 1;
	}
	elsif ($norm =~ /(?<![a-z0-9])since\s+(?:the\s+)?(?:start\s+of\s+)?(?:last\s+)?([a-z][a-z0-9_-]*)\s+(?:started|began|begun)\s*\z/) {
		$event_word = $1;
		$explicit_start = 1;
	}
	elsif ($norm =~ /(?<![a-z0-9])since\s+(?:the\s+)?(?:start\s+of\s+)?(?:last\s+)?([a-z][a-z0-9_-]*)\s*\z/) {
		$event_word = $1;
	}
	else {
		return undef;
	}
	my $app = _data_plan_duration_app_before_since($norm);
	$app = $window_app if !defined $app && defined $window_app && _data_plan_this_app($norm);
	return undef unless defined $app && length $app;
	if ($wake) {
		my $since = _data_plan_wake_anchor();
		return undef unless defined $since;
		return _data_plan_duration_since_say($app, $since, 'since waking up');
	}
	return undef if $event_word eq 'christmas' || $event_word eq 'xmas';
	my $event_app = _data_plan_app_resolve_word($event_word);
	return undef unless defined $event_app && length $event_app;
	my $since;
	if ($ended) {
		$since = _data_plan_latest_app_stop($event_app);
	}
	elsif ($explicit_start) {
		$since = _data_plan_latest_app_ts($event_app);
	}
	else {
		# A closed event anchors at its stop; an event still running, or one the
		# house never closed, falls back to its latest start.
		$since = _data_plan_latest_app_stop($event_app);
		$since = _data_plan_latest_app_ts($event_app) unless defined $since;
	}
	return undef unless defined $since;
	return _data_plan_duration_since_say($app, $since, $ended ? "$event_word ended" : $event_word);
}

# A bare follow-up ("since dinner?", "and since dinner?") reuses the app of the
# line before it and measures from that event to now. A calendar word reuses
# the previous app with that period instead.
sub _data_plan_followup {
	my ($norm, %opts) = @_;
	my $prev = $opts{'previous_question'};
	return undef unless defined $prev && length "$prev";
	# "and since I woke up?" reuses the previous app with the wake anchor.
	my $wake = $norm =~ /\A(?:and\s+)?(?:just\s+)?since\s+(?:i\s+)?(?:woke\s+up|waking\s+up|got\s+up|getting\s+up)(?:\s+please)?\s*\z/;
	my $event_word = '';
	my $verb = '';
	unless ($wake) {
		return undef unless $norm =~ /\A(?:and\s+)?(?:just\s+)?since\s+(?:the\s+)?(?:start\s+of\s+)?(?:last\s+)?([a-z][a-z0-9_-]*)(?:\s+(ended|stopped|finished|started|began|begun))?(?:\s+please)?\s*\z/;
		$event_word = $1;
		$verb = defined $2 ? lc $2 : '';
	}
	my $ended = $verb =~ /^(?:ended|stopped|finished)$/ ? 1 : 0;
	my $explicit_start = $verb =~ /^(?:started|began|begun)$/ ? 1 : 0;
	my $prev_norm = _data_plan_normal($prev);
	return undef unless length $prev_norm;
	my $app = _data_plan_app_from_text($prev_norm);
	return undef unless defined $app && length $app;
	if ($wake) {
		my $since = _data_plan_wake_anchor();
		return undef unless defined $since;
		return _data_plan_duration_since_say($app, $since, 'since waking up');
	}
	if ($event_word eq 'christmas') {
		my $from = _data_plan_christmas_from();
		my $to = _data_plan_today_end();
		return undef unless defined $from && defined $to;
		my $plan = {
			table   => 'appointments_daily',
			metric  => 'sum',
			column  => 'total_ms',
			filters => [ { column => 'app', op => '=', value => $app } ],
			range   => { column => 'day', from => $from, to => $to },
		};
		my $cols = _data_plan_columns('appointments_daily');
		return undef unless $cols->{'day'} && $cols->{'total_ms'} && $cols->{'app'};
		return _data_plan_duration_say($plan, 'since christmas');
	}
	my $event_app = _data_plan_app_resolve_word($event_word);
	return undef unless defined $event_app && length $event_app;
	my $since;
	if ($ended) {
		$since = _data_plan_latest_app_stop($event_app);
	}
	elsif ($explicit_start) {
		$since = _data_plan_latest_app_ts($event_app);
	}
	else {
		$since = _data_plan_latest_app_stop($event_app);
		$since = _data_plan_latest_app_ts($event_app) unless defined $since;
	}
	return undef unless defined $since;
	return _data_plan_duration_since_say($app, $since, $ended ? "$event_word ended" : $event_word);
}

# "how much time was that?" after a whole-period or since-event span repeats
# the previous question's answer. The previous line names the app and the
# period (or the since anchor); this line has no content of its own.
sub _data_plan_duration_followup {
	my ($norm, %opts) = @_;
	my $prev = $opts{'previous_question'};
	return undef unless defined $prev && length "$prev";
	my $is_followup = $norm =~ /\A(?:and\s+)?(?:how\s+much\s+time|how\s+long)(?:\s+(?:was|is))?\s+(?:that|it|this)\s*\z/
		|| $norm =~ /\A(?:and\s+)?what\s+(?:was|is)\s+the\s+duration\s*\z/
		|| $norm =~ /\A(?:and\s+)?the\s+duration\s*\z/;
	return undef unless $is_followup;
	my $prev_norm = _data_plan_normal($prev);
	return undef unless length $prev_norm;
	# A previous since-span is the same answer.
	my $since = _data_plan_duration_since($prev_norm, $opts{'app'});
	return $since if ref $since eq 'HASH';
	# A previous whole-period span: reuse its app and period.
	my $period = _data_plan_period($prev_norm, $prev);
	return undef unless $period;
	my ($from, $to) = _data_plan_period_dates($period);
	return undef unless defined $from && defined $to && $from le $to;
	my $text = $prev_norm;
	$text =~ s/(?<![a-z0-9])\Q$period->{'phrase'}\E(?![a-z0-9])/ /;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	my $plan = _data_plan_duration($text, $from, $to, undef);
	return undef unless $plan;
	my $display = defined $period->{'display'} && length $period->{'display'}
		? $period->{'display'} : $period->{'phrase'};
	return _data_plan_duration_say($plan, $display);
}

# Whether a last/next-time tail carries nothing beyond the verb, the
# app or person it names, and filler words. A tail naming someone else
# ("dorinda hoornweg emailed me", "seeing brian and carol") must not be
# answered by a read that silently drops the extra name.
sub _data_plan_tail_clean {
	my ($tail, $allowed) = @_;
	return 0 unless defined $tail && length $tail && ref $allowed eq 'ARRAY';
	my %filler = (%DATA_PLAN_STOP, %DATA_PLAN_ANALYTICAL, %DATA_PLAN_WRITE);
	$filler{$_} = 1 for qw(
		i me my we us our you your he she him her they them his hers their
		to with from at on in for of last next recent lately today yesterday
		tonight morning afternoon evening night am is are was were be been
		being did do does have has had having start starts started starting
		begin begins began begun beginning eat eats ate eaten eating
		go goes went gone going get gets got gotten getting wake wakes
		woke woken waking drink drinks drank drunk drinking take takes
		took taken taking play plays played playing read reads reading
		watch watches watched watching use uses used using work works
		worked working sleep sleeps slept sleeping see sees saw seen
		seeing meet meets met meeting call calls called calling talk talks
		talked talking speak speaks spoke spoken speaking visit visits
		visited visiting smoke smokes smoked smoking
		see seeing meet meeting next upcoming coming
	);
	my %word = map { $_ => 1 } grep { length $_ } @{$allowed};
	foreach my $token ( split /\s+/, $tail ) {
		next unless length($token) > 1 && $token !~ /^\d+$/;
		next if $word{$token} || $filler{$token};
		return 0;
	}
	return 1;
}

# "when is/was the last time I <verb> <app>" and "when did I last <verb> <app>".
# The latest past row is the answer; the timestamp is read in the house zone. An
# app the house does not know is left to the model.
sub _data_plan_last_time {
	my ($norm) = @_;
	my $tail;
	if ($norm =~ /(?<![a-z0-9])when\s+(?:is|was)\s+(?:the\s+)?last\s+(?:time\s+(?:that\s+)?(?:i\s+)?)?(.+)\z/) {
		$tail = $1;
	}
	elsif ($norm =~ /(?<![a-z0-9])when\s+did\s+i\s+last\s+(.+)\z/) {
		$tail = $1;
	}
	else {
		return undef;
	}
	$tail =~ s/\s+\z//g;
	return undef unless length $tail;
	my $app = _data_plan_app_from_text($tail);
	return undef unless defined $app && length $app;
	# A tail carrying more than the verb and the app ("dorinda hoornweg
	# emailed me") names a person the app-only read would silently drop: the
	# latest email overall is not the latest email from her. Leave those to
	# the model, which can resolve the person.
	return undef unless _data_plan_tail_clean($tail,
		[ grep { length $_ } split /_/, lc $app ]);
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'app'} && $cols->{'timestamp'};
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $plan = {
		table   => 'appointments',
		metric  => 'rows',
		filters => [ { column => 'app', op => '=', value => $app } ],
		range   => { column => 'timestamp', to => $now },
		order   => { column => 'timestamp', dir => 'desc' },
		limit   => 1,
	};
	my $r = eval { &subs::data_query_run($plan) };
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	return { action => 'say', text => "I don't have a record of $app.", final => 1 }
		unless @{$rows} && ref $rows->[0] eq 'HASH';
	my $ts = $rows->[0]{'timestamp'};
	return undef unless defined $ts && $ts =~ /^\d+$/;
	my $zone = eval { &subs::clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $date = eval { &subs::clock_zone_text($ts, $zone, '%B %d, %Y') };
	return undef unless defined $date && length $date;
	return { action => 'say', text => "You last had $app on $date.", final => 1 };
}

# "how long until I see <person>", "when is my next <app>": the next future
# row for that person or app, with the wait computed here in the house zone.
# The model answered one of these by mental arithmetic and was ten hours out
# ("3:00pm - just over five hours" for a 15-hour wait); a countdown is not
# narration. A tail naming more than the resolved person/app stays with
# the model (the _data_plan_tail_clean guard, as for last-time).
sub _data_plan_next_time {
	my ($norm) = @_;
	my $tail;
	if ($norm =~ /(?<![a-z0-9])how\s+long\s+(?:do\s+i\s+have\s+)?(?:until|til|till)\s+(.+)\z/
		|| $norm =~ /(?<![a-z0-9])when\s+is\s+my\s+next\s+(.+)\z/
		|| $norm =~ /(?<![a-z0-9])when\s+do\s+i\s+(?:next\s+)?(?:see|meet)\s+(.+)\z/) {
		$tail = $1;
	}
	else {
		return undef;
	}
	$tail =~ s/\s+\z//g;
	$tail =~ s/\s+(?:please|now)$//;
	$tail =~ s/^(?:i\s+)?(?:seeing|see|meeting|meet|with|visit|visiting)\s+//;
	return undef unless length $tail;
	my ($app, $label, @allowed);
	my $resolved = eval { &subs::guide_resolve_target($tail, kind => 'person') };
	if (ref $resolved eq 'HASH' && $resolved->{'ok'} && ref $resolved->{'target'} eq 'HASH'
		&& length($resolved->{'target'}->{'app'} // '')) {
		$app = $resolved->{'target'}->{'app'};
		$label = 'with ' . ($resolved->{'target'}->{'name'} || $tail);
		@allowed = split /\s+/, lc $tail;
	}
	else {
		$app = _data_plan_app_from_text($tail);
		return undef unless defined $app && length $app;
		my $spaced = lc $app;
		$spaced =~ s/_/ /g;
		$label = 'for ' . $spaced;
		@allowed = grep { length $_ } split /_/, lc $app;
	}
	return undef unless _data_plan_tail_clean($tail, \@allowed);
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'app'} && $cols->{'timestamp'};
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $plan = {
		table   => 'appointments',
		metric  => 'rows',
		filters => [ { column => 'app', op => '=', value => $app } ],
		range   => { column => 'timestamp', from => $now },
		order   => { column => 'timestamp', dir => 'asc' },
		limit   => 1,
	};
	my $r = eval { &subs::data_query_run($plan) };
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	if (!@{$rows} || ref $rows->[0] ne 'HASH') {
		return { action => 'say', text => "You have nothing coming up $label.", final => 1 };
	}
	my $ts = $rows->[0]{'timestamp'};
	return undef unless defined $ts && $ts =~ /^-?\d+$/ && $ts >= $now;
	my $zone = eval { &subs::clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $when = eval { &subs::clock_zone_text($ts, $zone, '%A, %B %d at %I:%M%P') };
	return undef unless defined $when && length $when;
	my $diff = $ts - $now;
	my $wait;
	if ($diff >= 48 * 3600 * 1000) {
		$wait = 'in ' . int($diff / 86400000) . ' days';
	}
	elsif ($diff >= 3600 * 1000) {
		$wait = 'in ' . _data_plan_duration_text($diff);
	}
	else {
		$wait = 'in ' . int(($diff + 59999) / 60000) . ' minutes';
	}
	return { action => 'say', text => "Your next appointment $label is $when, $wait.", final => 1 };
}

# A period summary ("summarize this week"): the day rollup summed per app,
# said as the top activities. The model hand-built data plans for this and
# every one was refused; the planner builds the grouped plan itself.
sub _data_plan_summary_say {
	my ($period, $from, $to) = @_;
	my $phrase = (defined $period->{'display'} && length $period->{'display'})
		? $period->{'display'} : ($period->{'phrase'} // 'that period');
	my @parts;
	my $collect = sub {
		my ($rows, $key) = @_;
		foreach my $row (@{$rows}) {
			next unless ref $row eq 'HASH';
			my $ms = $row->{$key};
			next unless defined $ms && $ms =~ /^\d+(?:\.\d+)?$/ && $ms > 0;
			my $app = $row->{'app'} // '';
			$app =~ s/_/ /g;
			next unless length $app;
			push @parts, $app . ' (' . _data_plan_duration_text($ms) . ')';
			last if @parts >= 5;
		}
	};
	my $cols = _data_plan_columns('appointments_daily');
	if ($cols->{'day'} && $cols->{'app'} && $cols->{'total_ms'}) {
		my $day_from = ($from =~ /^\d{10,}$/) ? _data_plan_date($from) : $from;
		my $day_to   = ($to   =~ /^\d{10,}$/) ? _data_plan_date($to)   : $to;
		$day_from = $from unless defined $day_from;
		$day_to = $to unless defined $day_to;
		my $plan = {
			table   => 'appointments_daily',
			metric  => 'sum',
			column  => 'total_ms',
			group   => ['app'],
			range   => { column => 'day', from => $day_from, to => $day_to },
			order   => { column => 'sum_total_ms', dir => 'desc' },
			limit   => 5,
		};
		my $r = eval { &subs::data_query_run($plan) };
		if (ref $r eq 'HASH' && $r->{'ok'} && ref $r->{'rows'} eq 'ARRAY') {
			$collect->($r->{'rows'}, 'sum_total_ms');
		}
	}
	unless (@parts) {
		# The rollup is built per machine and has no server_time column, so
		# it never syncs: a machine whose rollup was never built (the
		# laptop's is empty while its log holds thousands of rows) reads
		# the raw log grouped instead of reporting an empty period.
		my ($from_ms, $to_ms);
		if ($from =~ /^\d{10,}$/ && $to =~ /^\d{10,}$/) {
			($from_ms, $to_ms) = ($from, $to);
		}
		elsif ($from =~ /^(\d{4})-(\d{2})-(\d{2})$/ && $to =~ /^(\d{4})-(\d{2})-(\d{2})$/) {
			my ($fY, $fM, $fD) = ($from =~ /^(\d{4})-(\d{2})-(\d{2})$/);
			my ($tY, $tM, $tD) = ($to   =~ /^(\d{4})-(\d{2})-(\d{2})$/);
			my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
			$from_ms = eval { Time::Local::timelocal(0, 0, 0, $fD, $fM - 1, $fY) * 1000 };
			$to_ms   = eval { (Time::Local::timelocal(0, 0, 0, $tD, $tM - 1, $tY) + 86399) * 1000 + 999 };
			$restore->() if ref $restore eq 'CODE';
		}
		if (defined $from_ms && defined $to_ms) {
			my $raw = {
				table   => 'appointments',
				metric  => 'duration',
				group   => ['app'],
				range   => { column => 'timestamp', from => $from_ms, to => $to_ms },
				order   => { column => 'duration_ms', dir => 'desc' },
				limit   => 5,
			};
			my $rr = eval { &subs::data_query_run($raw) };
			if (ref $rr eq 'HASH' && $rr->{'ok'} && ref $rr->{'rows'} eq 'ARRAY') {
				$collect->($rr->{'rows'}, 'duration_ms');
			}
		}
	}
	unless (@parts) {
		return { action => 'say', text => 'Nothing is logged for ' . $phrase . '.', final => 1 };
	}
	my $lead = ucfirst $phrase;
	return {
		action => 'say', final => 1,
		text => $lead . ' you spent most time on ' . $parts[0]
			. (@parts > 1 ? ', then ' . join(', ', @parts[1 .. $#parts]) : '') . '.',
	};
}

# "how many <noun> <period>" where the noun is an appointment app (singular,
# plural, gerund or past tense). It only runs after the entity lookup found no
# table, so a word that also names a table ("notes") keeps the table path.
sub _data_plan_app_noun_count {
	my ($text, $from, $to) = @_;
	return undef unless defined $text && length $text;
	my $t = $text;
	$t =~ s/^.*?\bhow\s+many\b/ /;
	$t =~ s/\b(?:did|do|does|have|has|had)\b/ /g;
	$t =~ s/\b(?:i|we|you|they|he|she)\b/ /g;
	my %skip = (%DATA_PLAN_STOP, %DATA_PLAN_ANALYTICAL, %DATA_PLAN_WRITE);
	my @tokens = grep { length($_) > 1 && !$skip{$_} && $_ !~ /^\d+$/ } split ' ', $t;
	return undef unless @tokens == 1;
	return undef if $tokens[0] =~ /\Aappointments?\z/;
	my $app = _data_plan_app_resolve_word($tokens[0]);
	return undef unless defined $app && length $app;
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'app'} && $cols->{'timestamp'};
	return {
		table   => 'appointments',
		metric  => 'count',
		filters => [ { column => 'app', op => '=', value => $app } ],
		range   => { column => 'timestamp', from => $from, to => $to },
	};
}

sub _data_plan_table_count {
	my ($table, $from, $to) = @_;
	my $cols = _data_plan_columns($table);
	return undef unless %{$cols};
	my ($range_col) = grep { $cols->{$_} } qw(timestamp created created_at server_time);
	return undef unless defined $range_col && length $range_col;
	return {
		table  => $table,
		metric => 'count',
		range  => { column => $range_col, from => $from, to => $to },
	};
}

# ---- explicit media intents ------------------------------------------------
# Two narrow shapes the model kept confounding in the live history: "open the
# music and play X" (it opened the app and never played) and "next chapter" (it
# pressed page keys instead of the transport). Both are explicit words with a
# single right action, so read them deterministically; anything less specific
# stays with the model.
our %MEDIA_FILLER = map { $_ => 1 } (
	'music', 'the music', 'some music', 'a thing', 'something',
	'anything', 'stuff', 'it', 'that', 'this', 'more',
);

sub _media_intent_query {
	my ($rest) = @_;
	my $q = defined $rest ? "$rest" : '';
	$q =~ s/^\s+|\s+$//g;
	return 'music' unless length $q;
	return 'music' if $MEDIA_FILLER{$q};
	return $q;
}

# A media intent, or undef. "open <app> and play <query>" with music names one
# play_music action (which opens and plays; never open_app alone). "next /
# previous chapter, episode or track" is the Music transport step, which the
# music rule waives. Only explicit media words qualify.
sub media_intent_plan {
	my ($question, %opts) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;

	# Volume is a house read/write, not media, but the deterministic intent
	# hook is the same one and the model kept confusing it with an app named
	# "volume". Answer the clear shapes here instead.
	my $volume = _volume_intent_plan($norm);
	return $volume if $volume;
	# "where am I (now)?": the travel read at the current moment - answered
	# as a continuation of the previous question once ("Which app tracked
	# your Twirl score?") because no intent claimed it.
	if ($norm =~ /\Awhere am i(?: now)?\z/) {
		return { action => 'travel', mode => 'where', when => 'now', final => 1 };
	}
	# NOTE: no last-watched intent here, deliberately. The media route's
	# mode=last means PLAY the last episode of a scoped show
	# (MediaVoice::_media_last_answer), not "tell me what I last watched" -
	# wiring a question to it would start playback unprompted. A true
	# last-played read needs play-history state shaped as a read first.
	my $transport = _media_transport_intent($norm, $question);
	return $transport if $transport;
	my $seek = _media_seek_intent($norm, $question);
	return $seek if $seek;

	# A chapter step is its own transport action; an episode stays with the
	# media tool ("next episode"), which reads the queue.
	if ($norm =~ /(?<![a-z0-9])(?:go\s+to\s+|skip\s+to\s+|play\s+(?:the\s+)?)?(?:the\s+)?(next|previous|prev)\s+chapter(?![a-z0-9])/) {
		my $dir = $1 eq 'next' ? 'chapter_next' : 'chapter_prev';
		return {
			action => 'app',
			app    => 'music',
			do     => 'transport',
			params => { action => $dir },
			final  => 1,
		};
	}

	if ($norm =~ /(?<![a-z0-9])(?:open(?:\s+up)?\s+)?(?:the\s+)?(music|video)(?:\s+app)?\s+and\s+(?:then\s+)?play(?![a-z0-9])(?:\s+(.*))?$/) {
		my ($app, $rest) = ($1, $2);
		return undef unless $app eq 'music';
		return { action => 'play_music', query => _media_intent_query($rest), final => 1 };
	}

	return undef;
}

# A named imperative play ("play Star Trek Season 2", "put on ...", "listen
# to ...") is play_music with the person's own words. It runs late in the
# intent chain so the app lanes own their own play shapes first (Music output,
# Studio, Travel, a targeted play on another machine). A bare play was already
# claimed by the transport step, and a word naming nothing ("play something")
# falls through to the player.
sub play_media_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;
	my $ask = $norm;
	$ask =~ s/^(?:please\s+|can\s+you\s+|could\s+you\s+|would\s+you\s+|hey\s+\w+[\s,]+)//;
	return undef unless $ask =~ /\A(?:play|put\s+on|listen\s+to|watch)\s+(.+)\z/;
	my $query = $1;
	$query =~ s/\s+$//g;
	1 while $query =~ s/(?:^|\s)(?:right\s+now|for\s+me|please|now)$//;
	$query =~ s/^\s+|\s+$//g;
	return undef unless length $query;
	# A play aimed at a place or another machine belongs to the targeted play
	# path, which resolves the machine and runs the search on that peer.
	return undef if $query =~ /(?:^|\s)(?:on|in|at)\s+(?:the\s+)?[a-z0-9'-]+/;
	my @words = split /\s+/, $query;
	my %meaningless = map { $_ => 1 }
		qw(music something anything stuff it that this more some);
	my %control = map { $_ => 1 }
		qw(pause paused stop next previous rewind seek volume mute unmute shuffle);
	return undef unless grep { !$meaningless{$_} } @words;
	return undef if grep { $control{$_} } @words;
	my $write = eval { &subs::_guide_write_intent($query) } || 0;
	return undef if $write;
	return { action => 'play_music', query => $query, final => 1 };
}

# ---- volume ---------------------------------------------------------------
# "turn the volume up", "turn up the volume by 5", "set the volume to 20%" and
# "volume down" are a closed shape over the sound app's declared set_volume
# action. A number outside 5..100 is left to the model/action so it can say the
# range rather than silently clamp. The target is this machine unless the person
# says "house" or "whole house": a bare "turn it up" must not move every room.
sub _volume_intent_plan {
	my ($norm) = @_;
	return undef unless defined $norm && length $norm;
	my $target = ($norm =~ /(?<![a-z0-9])(?:house|whole\s+house)(?![a-z0-9])/) ? 'all' : 'self';
	my $sound = { action => 'app', app => 'sound', do => 'set_volume', final => 1 };
	# "what is the currently volume?", "what volume am I at": the read
	# capability, answered here so the model cannot invent an app for it
	# (it tried {app:settings, do:setting_read} and failed closed).
	if ($norm =~ /(?<![a-z0-9])what\s+(?:is\s+)?(?:the\s+)?(?:currently\s+|current\s+)?volume\b/
		|| $norm =~ /(?<![a-z0-9])how\s+loud\s+(?:is\s+it|am\s+i)\b/
		|| $norm =~ /(?<![a-z0-9])volume\s+(?:level|at)\b/) {
		return { action => 'app', app => 'sound', do => 'volume', final => 1 };
	}
	# Absolute levels come first so "up to 43%" is not read as "up by 10". Each
	# regex is checked in order; the first that names a level wins.
	foreach my $re (
		qr/(?<![a-z0-9])(?:turn|put|set|make)\s+(?:the\s+)?(?:(?:whole\s+)?house\s+)?volume\s+(?:(?:up|down)\s+)?to\s+(\d{1,3})(?![a-z0-9])/,
		qr/(?<![a-z0-9])(?:turn|put|set|make)\s+(?:up|down)\s+(?:the\s+)?(?:(?:whole\s+)?house\s+)?volume\s+to\s+(\d{1,3})(?![a-z0-9])/,
		qr/(?<![a-z0-9])(?:turn|put|set|make)\s+(?:the\s+)?(?:(?:whole\s+)?house\s+)?volume\s+(\d{1,3})(?![a-z0-9])/,
		qr/(?<![a-z0-9])volume\s+(\d{1,3})(?![a-z0-9])/,
	) {
		next unless $norm =~ $re;
		my $level = 0 + $1;
		return undef unless $level >= 5 && $level <= 100;
		return { %{$sound}, params => { volume => "$level", target => $target } };
	}
	# A relative step. The (?!\s+to\b) guard keeps "up to 43" from falling here
	# when an absolute form did not match.
	if ($norm =~ /(?<![a-z0-9])(?:turn|put|set|make)\s+(?:the\s+)?(?:(?:whole\s+)?house\s+)?volume\s+(up|down)(?!\s+to\b)(?:\s+(?:by\s+)?(\d{1,3}))?(?![a-z0-9])/) {
		my ($dir, $step) = ($1, $2);
		$step = 10 unless defined $step && length $step;
		$step = 0 + $step;
		return undef unless $step > 0 && $step <= 100;
		return { %{$sound}, params => { delta => ($dir eq 'down' ? '-' : '') . $step, target => $target } };
	}
	if ($norm =~ /(?<![a-z0-9])(?:turn|put|set|make)\s+(up|down)\s+(?:the\s+)?(?:(?:whole\s+)?house\s+)?volume(?!\s+to\b)(?:\s+(?:by\s+)?(\d{1,3}))?(?![a-z0-9])/) {
		my ($dir, $step) = ($1, $2);
		$step = 10 unless defined $step && length $step;
		$step = 0 + $step;
		return undef unless $step > 0 && $step <= 100;
		return { %{$sound}, params => { delta => ($dir eq 'down' ? '-' : '') . $step, target => $target } };
	}
	if ($norm =~ /(?<![a-z0-9])volume\s+(up|down)(?!\s+to\b)(?:\s+(?:by\s+)?(\d{1,3}))?(?![a-z0-9])/) {
		my ($dir, $step) = ($1, $2);
		$step = 10 unless defined $step && length $step;
		$step = 0 + $step;
		return undef unless $step > 0 && $step <= 100;
		return { %{$sound}, params => { delta => ($dir eq 'down' ? '-' : '') . $step, target => $target } };
	}
	return undef;
}

# ---- the speech voice --------------------------------------------------------
# "change the speech back to libritts", "switch the voice to alba" are a
# closed shape over the house's own voice list (subs::say_voices, picked by
# the misc say_voice setting Configure writes). The model answered one such
# turn by saying no switch exists, although LibriTTS is in the list. A
# candidate the house does not hold ("aura2") still gets a said answer -
# naming the voices there are - rather than silence or a guessed set. The
# write itself is the controller's, like the birthday save; this plan only
# names the voice.
# "Please don't say anything", "Mute yourself ongoing", "Speak your replies
# again": the global Guide speech mute, distinct from the one-utterance Mute
# button. The setting is synced and the speech gate reads it before every reply,
# so the silence holds until the person asks for replies again.
sub speech_mute_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;
	my $tail = qr/(?:\s+(?:please|now|ongoing|from\s+now\s+on|for\s+now|anymore|any\s+more|again))*\z/;
	if ($norm =~ /\A\s*(?:please\s+)?(?:do\s+not|don\s*t)\s+(?:say|speak|talk)\s+anything(?:\s+else)?$tail/
		|| $norm =~ /\A\s*(?:please\s+)?(?:do\s+not|don\s*t)\s+(?:say|speak|talk)\s+(?:anything\s+)?anymore$tail/
		|| $norm =~ /\A\s*(?:please\s+)?mute\s+(?:yourself|your\s+(?:voice|replies|speech))(?:\s+ongoing)?$tail/
		|| $norm =~ /\A\s*(?:please\s+)?(?:stop|quit)\s+(?:speaking|talking)\s+(?:ongoing|from\s+now\s+on|for\s+now|anymore)$tail/) {
		return { action => 'speech_mute', mute => 1, final => 1 };
	}
	if ($norm =~ /\A\s*(?:please\s+)?speak\s+(?:your\s+)?(?:replies\s+)?again$tail/
		|| $norm =~ /\A\s*(?:please\s+)?speak\s+your\s+replies$tail/
		|| $norm =~ /\A\s*(?:please\s+)?(?:you\s+can\s+)?(?:speak|talk)\s+again$tail/
		|| $norm =~ /\A\s*(?:please\s+)?(?:unmute|un\s+mute)\s+yourself$tail/
		|| $norm =~ /\A\s*(?:please\s+)?(?:turn\s+)?your\s+(?:voice|replies|speech)\s+back\s+on$tail/
		|| $norm =~ /\A\s*(?:please\s+)?(?:start|resume)\s+(?:speaking|talking|your\s+replies)$tail/) {
		return { action => 'speech_mute', mute => 0, final => 1 };
	}
	return undef;
}

# ---- the wake word on and off ---------------------------------------------
# "Stop the wake word" keeps the listener on but stops requiring "Hey Jawn",
# switching to the any-speech mode; "start/resume the wake word" requires the
# phrase again. "Stop listening" is the separate listener-off command. The
# planner only names the mode; the controller and voice brain call the house
# voice_control, which already drives both the desktop daemon and the phone.
sub wake_word_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;
	# A wake-word clip can still carry a misheard door in front of the command
	# ("Hey, Jon. Stop the wake word."); drop it here too so every listener gets
	# the same phrase without depending on its own transcriber.
	$norm =~ s/^(?:hey\s+|ok\s+|okay\s+|hi\s+)?(?:jawn|john|jon|jahn|jaunt)\s+//;
	my $tail = qr/(?:\s+(?:please|now|again|for\s+now|for\s+me|ongoing))*\z/;
	my $wake = qr/(?:hey\s+jawn|wake\s+(?:word|phrase))/;
	if ($norm =~ /\A(?:please\s+)?(?:stop|turn\s+off|disable|shut\s+off)\s+(?:the\s+)?wake\s+listener$tail/
		|| $norm =~ /\A(?:please\s+)?(?:stop|turn\s+off|disable)\s+listening$tail/
		|| $norm =~ /\A(?:please\s+)?(?:turn\s+)?listening\s+off$tail/) {
		return { action => 'wake_word', mode => 'off', final => 1 };
	}
	if ($norm =~ /\A(?:please\s+)?(?:start|turn\s+on|enable)\s+(?:the\s+)?wake\s+listener$tail/
		|| $norm =~ /\A(?:please\s+)?(?:start|turn\s+on|enable)\s+listening$tail/
		|| $norm =~ /\A(?:please\s+)?(?:turn\s+)?listening\s+on$tail/) {
		return { action => 'wake_word', mode => 'hey_jawn', final => 1 };
	}
	if ($norm =~ /\A(?:please\s+)?(?:stop|turn\s+off|disable|shut\s+off|drop)\s+(?:the\s+|saying\s+)?$wake$tail/
		|| $norm =~ /\A(?:please\s+)?(?:turn\s+)?(?:the\s+)?$wake\s+off$tail/
		|| $norm =~ /\A(?:please\s+)?(?:no|without)\s+(?:the\s+)?wake\s+(?:word|phrase)$tail/
		|| $norm =~ /\A(?:please\s+)?(?:do\s+not|don\s*t)\s+(?:require|need|use|say)\s+(?:the\s+)?$wake$tail/
		|| $norm =~ /\A(?:please\s+)?stop\s+requiring\s+(?:the\s+)?$wake$tail/
		|| $norm =~ /\A(?:please\s+)?stop\s+listening\s+for\s+(?:the\s+)?$wake$tail/) {
		return { action => 'wake_word', mode => 'vad', final => 1 };
	}
	if ($norm =~ /\A(?:please\s+)?(?:start|resume|restart|enable|require|bring\s+back|turn\s+on)\s+(?:requiring\s+)?(?:the\s+)?$wake(?:\s+(?:back|again|on))?$tail/
		|| $norm =~ /\A(?:please\s+)?(?:turn\s+)?(?:the\s+)?$wake\s+(?:back\s+)?on$tail/
		|| $norm =~ /\A(?:please\s+)?use\s+(?:the\s+)?$wake\s+again$tail/
		|| $norm =~ /\A(?:please\s+)?start\s+listening\s+for\s+(?:the\s+)?$wake$tail/) {
		return { action => 'wake_word', mode => 'hey_jawn', final => 1 };
	}
	return undef;
}

sub speech_voice_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;
	my @voices = sort { ($a->{'value'} // '') cmp ($b->{'value'} // '') }
		grep { ref $_ eq 'HASH' && length($_->{'value'} // '') }
		eval { &subs::say_voices() };
	return undef unless @voices;
	my @labels = map { $_->{'label'} } @voices;
	my $match_voice = sub {
		my ($cand) = @_;
		foreach my $v (@voices) {
			my $value = lc($v->{'value'});
			my $label = lc($v->{'label'} // '');
			return $v if index($cand, $value) >= 0;
			# A bare engine word names its voice only when one voice carries
			# it ("libritts" for piper-libritts; "us" alone is too thin).
			my ($base) = $value =~ /-([^-\s]+)$/;
			return $v if defined $base && length($base) >= 4 && index($cand, $base) >= 0;
			return $v if length $label && index("$cand", substr($label, 0, 8)) == 0;
		}
		return undef;
	};
	my $candidates_of = sub {
		my ($rest) = @_;
		$rest =~ s/^\s+|\s+$//g;
		$rest =~ s/\s+please$//;
		return grep { length $_ }
			map { my $c = lc $_; $c =~ s/^\s+|\s+$//g; $c =~ s/^(?:the|a|an)\s+//; $c }
			split /\s+(?:or|,)\s+|\s*\/\s*/, $rest;
	};
	my $say_list = sub {
		my ($intro) = @_;
		my $text = $intro . ' The speech voices are: ' . join('; ', @labels) . '.';
		my $current = eval { &subs::misc_setting('say_voice') };
		if (defined $current && length $current) {
			my ($mine) = grep { ($_->{'value'} // '') eq $current } @voices;
			$text .= ' Yours is set to ' . $mine->{'label'} . '.' if ref $mine eq 'HASH';
		}
		my $fallback = eval { &subs::misc_setting('say_voice_fallback') };
		if (defined $fallback && length $fallback) {
			my ($backup) = grep { ($_->{'value'} // '') eq $fallback } @voices;
			$text .= ' Fallback is ' . $backup->{'label'} . '.' if ref $backup eq 'HASH';
		}
		return { action => 'say', final => 1, text => $text };
	};
	# "what tts voice am I using?", "which voice are you using?": the current
	# pick, said straight. Without this shape the model filed a tool request
	# for a binding instead of reading the setting it already could.
	if ($norm =~ /(?<![a-z0-9])what\s+(?:tts\s+)?voice\s+(?:am\s+i\s+using|are\s+you\s+using|is\s+(?:the\s+)?house\s+using)\b/
		|| $norm =~ /(?<![a-z0-9])which\s+(?:tts\s+)?voice\s+(?:am\s+i\s+using|are\s+you\s+using)\b/) {
		my $current = eval { &subs::misc_setting('say_voice') };
		my $label;
		if (defined $current && length $current) {
			my ($mine) = grep { ($_->{'value'} // '') eq $current } @voices;
			$label = $mine->{'label'} if ref $mine eq 'HASH';
			if (!defined $label) {
				my $spec = eval { &subs::say_voice_spec($current) };
				$label = $spec->{'label'} if ref $spec eq 'HASH' && length($spec->{'label'} // '');
			}
			$label = $current unless defined $label;
		}
		my $text;
		if (defined $label) {
			$text = 'You are using ' . $label . '.';
		}
		else {
			my $default = eval { &subs::say_default_voice() } || '';
			my ($mine) = grep { ($_->{'value'} // '') eq $default } @voices;
			$text = 'No speech voice is set; the default is '
				. (ref $mine eq 'HASH' ? $mine->{'label'} : 'the house default') . '.';
		}
		my $fallback = eval { &subs::misc_setting('say_voice_fallback') };
		if (defined $fallback && length $fallback) {
			my ($backup) = grep { ($_->{'value'} // '') eq $fallback } @voices;
			$text .= ' Fallback is ' . $backup->{'label'} . '.' if ref $backup eq 'HASH';
		}
		return { action => 'say', final => 1, text => $text };
	}
	# "what other voices can I choose?", "which voices are there?" read the
	# list. The model answered these with "I don't have a way to list the
	# models" although the list is one call away.
	if ($norm =~ /(?<![a-z0-9])what\s+(?:are\s+the\s+|is\s+the\s+|other\s+|are\s+|is\s+)?voices?\b/
		|| $norm =~ /(?<![a-z0-9])which\s+voices?\b/
		|| $norm =~ /(?<![a-z0-9])(?:list|show|read|name)\s+(?:me\s+)?(?:the\s+)?(?:speech\s+)?voices?\b/
		|| $norm =~ /(?<![a-z0-9])voices?\s+(?:list|readout|options|can\s+i\s+choose|are\s+there|do\s+i\s+have|available)\b/
		|| $norm =~ /(?<![a-z0-9])how\s+many\s+voices?\b/) {
		return $say_list->('Here they are.');
	}
	# "is there a jonathan model?" is answered from the same list, yes or no,
	# never guessed: the model denied the house's own Jonathan voice.
	if ($norm =~ /(?<![a-z0-9])is\s+there\s+a\s+(.+?)\s+(?:model|voice)(?![a-z0-9])/
		|| $norm =~ /(?<![a-z0-9])do\s+(?:i|we|you)\s+have\s+a\s+(.+?)\s+(?:model|voice)(?![a-z0-9])/ ) {
		my ($v) = grep { ref $_ eq 'HASH' } map { $match_voice->($_) } $candidates_of->($1);
		return { action => 'say', final => 1,
			text => 'Yes - ' . $v->{'label'} . ' is one of the speech voices.' } if ref $v eq 'HASH';
		return $say_list->('No, there is not one called that.');
	}
	# "set the fallback voice to jonathan", "use alba when aura fails": the
	# local voice for a cloud failure. Only a held piper voice can be the
	# fallback; an unknown name gets the list, never a guessed set.
	if ($norm =~ /(?<![a-z0-9])(?:fallback|backup)(?:\s+voice|\s+speech)?\s+(?:voice\s+)?(?:to|is)\s+(.+)$/
		|| $norm =~ /(?<![a-z0-9])(?:use|set)\s+(.+?)\s+(?:as|for)\s+(?:the\s+)?(?:fallback|backup)(?:\s+voice)?(?![a-z0-9])/
		|| $norm =~ /(?<![a-z0-9])use\s+(.+?)\s+when\s+(?:the\s+)?(?:cloud|aura\w*|speech\s+voice)\s+(?:fails|is\s+down|429\w*)(?![a-z0-9])/
		|| $norm =~ /(?<![a-z0-9])when\s+(?:the\s+)?(?:cloud|aura\w*|speech\s+voice)\s+(?:fails|is\s+down|429\w*)\s+use\s+(.+)$/) {
		my $rest = $1;
		my @cands = $candidates_of->($rest);
		my ($v) = grep { ref $_ eq 'HASH' && (($_->{'engine'} || '') eq 'piper') }
			map { $match_voice->($_) } @cands;
		if (ref $v eq 'HASH') {
			return { action => 'set_speech_fallback', value => $v->{'value'}, label => ($v->{'label'} // $v->{'value'}), final => 1 };
		}
		return $say_list->('There is no local speech voice called "' . ($cands[0] // '') . '" here.');
	}
	# "try setting it to jonathan": the pronoun shape carries no speech word,
	# so it only fires when the name-first candidate is a voice the house
	# holds; anything else stays with the model.
	if ($norm =~ /(?<![a-z0-9])(?:try\s+)?(?:set|setting|switch|change)\s+it\s+to\s+(.+)$/) {
		my ($v) = grep { ref $_ eq 'HASH' } map { $match_voice->($_) } $candidates_of->($1);
		if (ref $v eq 'HASH') {
			return { action => 'set_speech_voice', value => $v->{'value'}, label => ($v->{'label'} // $v->{'value'}), final => 1 };
		}
		return undef;
	}
	# "use jonathan", "let's use the alba voice": the bare pick. It only fires
	# when the words name a held voice, so "use the health window" - and the
	# model's narrated "Jonathan it is" with nothing written - cannot happen.
	if ($norm =~ /\A(?:lets\s+|let\s+us\s+)?use\s+(.+?)(?:\s+voice)?\s*\z/) {
		my ($v) = grep { ref $_ eq 'HASH' } map { $match_voice->($_) } $candidates_of->($1);
		if (ref $v eq 'HASH') {
			return { action => 'set_speech_voice', value => $v->{'value'}, label => ($v->{'label'} // $v->{'value'}), final => 1 };
		}
	}
	return undef unless $norm =~ /(?<![a-z0-9])(?:change|switch|set|put)\s+(?:the\s+|my\s+)?(?:speech(?:\s+voice)?|voice)\s+(?:back\s+)?to\s+(.+)$/;
	my @candidates = $candidates_of->($1);
	return undef unless @candidates;
	# The person's own separators first, then the voice list's own words, so
	# "aura2 or libritts" tries each name in the order spoken.
	foreach my $cand (@candidates) {
		my $v = $match_voice->($cand);
		next unless ref $v eq 'HASH';
		return { action => 'set_speech_voice', value => $v->{'value'}, label => ($v->{'label'} // $v->{'value'}), final => 1 };
	}
	return $say_list->('There is no speech voice called "' . $candidates[0] . '" here.');
}

# ---- misc settings ---------------------------------------------------------
# "what is the cursor size?", "cursor size setting?", "set the window effects
# to light" are closed shapes over subs::misc_setting_roster (the select and
# range settings Configure's Misc panel offers). A named setting with a value
# the roster does not hold gets the valid choices said back, never a guessed
# or clamped write; a turn naming no roster setting, or two at once, stays
# with the model. The write itself is the controller's, like the speech voice
# save; this plan only names the setting and the validated value.
sub misc_setting_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;
	my $roster = eval { &subs::misc_setting_roster() };
	return undef unless ref $roster eq 'ARRAY' && @{$roster};

	my $norm_of = sub { _data_plan_normal($_[0] // '') };
	my $padded = " $norm ";
	my (@matched, %phrases_of);
	foreach my $entry (@{$roster}) {
		next unless ref $entry eq 'HASH' && length($entry->{'setting'} // '');
		my $words = $entry->{'setting'};
		$words =~ s/_/ /g;
		my %seen;
		my @phrases = grep { length $_ && !$seen{$_}++ }
			map { $norm_of->($_) } (($entry->{'label'} // ''), $words);
		next unless @phrases;
		$phrases_of{ $entry->{'setting'} } = \@phrases;
		push @matched, $entry
			if grep { index($padded, " $_ ") >= 0 } @phrases;
	}
	# No roster setting named, or more than one at once: not this intent.
	return undef unless @matched == 1;
	my $entry = $matched[0];
	my $label = $entry->{'label'} // $entry->{'setting'};
	my @phrases = sort { length($b) <=> length($a) || $a cmp $b }
		@{ $phrases_of{ $entry->{'setting'} } };
	my $phrase_re = join('|', map { quotemeta($_) } @phrases);
	my $scope = (($entry->{'scope'} // '') eq 'all') ? 'all' : 'signatorial';
	my $is_range = (($entry->{'kind'} // '') eq 'range');

	my $say_invalid = sub {
		my ($intro) = @_;
		if ($is_range) {
			return { action => 'say', final => 1,
				text => $intro . ' ' . $label . ' must be between '
					. ($entry->{'min'} // '') . ' and ' . ($entry->{'max'} // '')
					. ' (step ' . ($entry->{'step'} // 1) . ').' };
		}
		my @options = grep { ref $_ eq 'HASH' } @{ $entry->{'options'} || [] };
		my $text = $intro . ' The valid options for ' . $label . ' are: '
			. join('; ', map { $_->{'label'} // $_->{'value'} // '' } @options) . '.';
		return { action => 'say', final => 1, text => $text };
	};

	# "set/change/switch <setting> to <value>": the value is validated against
	# the roster here, so the controller only ever writes a held choice.
	if ($norm =~ /^(?:please\s+)?(?:set|change|switch|put)\s+(?:the\s+|my\s+|your\s+)?(?:$phrase_re)(?:\s+setting)?\s+to\s+(.+)$/) {
		my $cand = $1;
		$cand =~ s/^\s+|\s+$//g;
		$cand =~ s/\s+please$//;
		if ($is_range) {
			my ($num) = $cand =~ /^(\d+(?:\.\d+)?)(?:\s*(?:px|pixels?))?$/;
			if (defined $num) {
				$num = 0 + $num;
				my $min = $entry->{'min'} // 0;
				my $max = $entry->{'max'} // $num;
				my $step = $entry->{'step'} // 1;
				my $steps = $step ? (($num - $min) / $step) : 0;
				if ($num >= $min && $num <= $max && abs($steps - int($steps + 0.5)) < 0.000001) {
					$num = int($num) if $num == int($num);
					return {
						action => 'set_misc_setting',
						setting => $entry->{'setting'},
						value => "$num",
						scope => $scope,
						label => $label,
						final => 1,
					};
				}
			}
			return $say_invalid->($label . ' cannot be set to "' . $cand . '".');
		}
		my @options = grep { ref $_ eq 'HASH' } @{ $entry->{'options'} || [] };
		my @exact = grep {
			$norm_of->($_->{'value'}) eq $cand || $norm_of->($_->{'label'}) eq $cand
		} @options;
		my @pool = @exact;
		unless (@pool) {
			# A spoken short form ("georgia", "hand drawn") names an option
			# only when its words are a prefix of exactly one option's.
			my @ct = split / /, $cand;
			my $prefix_of = sub {
				my ($text) = @_;
				my @ot = split / /, $norm_of->($text);
				return 0 unless @ct && @ct <= @ot;
				foreach my $i (0 .. $#ct) {
					return 0 unless $ct[$i] eq $ot[$i];
				}
				return 1;
			};
			@pool = grep { $prefix_of->($_->{'value'}) || $prefix_of->($_->{'label'}) } @options;
		}
		if (@pool == 1 && defined $pool[0]{'value'}) {
			return {
				action => 'set_misc_setting',
				setting => $entry->{'setting'},
				value => $pool[0]{'value'},
				scope => $scope,
				label => $label,
				final => 1,
			};
		}
		return $say_invalid->($label . ' cannot be set to "' . $cand . '".');
	}

	# "what is the <setting>?" and the bare "<setting> setting?" read the
	# stored value; unset is said as unset, never as a guessed default.
	if ($norm =~ /^what(?:\s+s)?\s+(?:is|are)\s+(?:the\s+|my\s+|your\s+)?(?:$phrase_re)(?:\s+(?:setting|value))?$/
		|| $norm =~ /^(?:$phrase_re)(?:\s+(?:setting|value))?$/) {
		my $current = eval { &subs::misc_setting($entry->{'setting'}) };
		unless (defined $current && length "$current") {
			return { action => 'say', final => 1, text => $label . ' is not set.' };
		}
		my $shown = $current;
		if (!$is_range) {
			my ($mine) = grep { ref $_ eq 'HASH' && defined $_->{'value'} && $_->{'value'} eq $current }
				grep { ref $_ eq 'HASH' } @{ $entry->{'options'} || [] };
			$shown = $mine->{'label'} if ref $mine eq 'HASH' && length($mine->{'label'} // '');
		}
		return { action => 'say', final => 1, text => $label . ' is ' . $shown . '.' };
	}
	return undef;
}

# ---- transport -------------------------------------------------------------
# A bare control ("play", "pause", "resume"/"unpause", "stop", "next",
# "previous") is the player's transport step, not a search. "next/previous
# track" (with or without "skip to"/"go to") is the same step; a named track
# stays with play_music and "next episode" stays with the media tool.
sub _media_transport_intent {
	my ($norm, $question) = @_;
	return undef unless defined $norm && length $norm;
	my $nail = sub {
		my ($s) = @_;
		return undef unless defined $s && length $s;
		$s =~ s/^\s*(?:please\s+|can\s+you\s+|could\s+you\s+)//;
		$s =~ s/\s+(?:please|now)$//;
		my $noun = qr/(?:the\s+)?(?:music|track|song|video|player)/;
		if ($s =~ /\A(?:play)(?:\s+$noun)?\z/) { return 'play'; }
		if ($s =~ /\A(?:pause|hold)(?:\s+$noun)?\z/) { return 'pause'; }
		# Resume stays its own transport step; the browser and the transport
		# route both handle it, and its own read-back proves the player started.
		if ($s =~ /\A(?:resume|unpause)(?:\s+$noun)?\z/) { return 'resume'; }
		if ($s =~ /\A(?:stop|halt)(?:\s+$noun)?\z/) { return 'stop'; }
		if ($s =~ /\Anext(?:\s+(?:track|song))?\z/) { return 'next'; }
		if ($s =~ /\A(?:previous|prev)(?:\s+(?:track|song))?\z/) { return 'prev'; }
		if ($s =~ /\A(?:go\s+to|skip\s+to|play)\s+(?:the\s+)?(next|previous|prev)\s+(?:track|song)\z/) {
			return ($1 eq 'next') ? 'next' : 'prev';
		}
		return undef;
	};
	my $step = $nail->($norm);
	if (!defined $step && defined $question && length "$question") {
		# A wake-word capture can arrive with a misheard greeting in front of
		# the command ("Keep drawing. Stop music."). Take the last sentence or
		# clause when the whole line is not the command, the same way the stop
		# plan does for an appointment name.
		my $raw = lc "$question";
		$raw =~ s/[\x{2018}\x{2019}]/'/g;
		$raw =~ s/\s+/ /g;
		$raw =~ s/^\s+|\s+$//g;
		my $opens = sub {
			my ($s) = @_;
			return defined $s && $s =~ /\A(?:please\s+|can\s+you\s+|could\s+you\s+)?(?:play|pause|hold|resume|unpause|stop|halt|next|previous|prev)\b/;
		};
		unless ($opens->($raw)) {
			foreach my $split (qr/[.!?]+\s*/, qr/\s*,\s*/) {
				my @parts = grep { length } split $split, $raw;
				next unless @parts > 1 && $opens->($parts[-1]);
				my $head = join(' ', @parts[0 .. $#parts - 1]);
				next if length($head) > 40;
				$step = $nail->(&_data_plan_normal($parts[-1]));
				last if defined $step;
			}
		}
	}
	return undef unless defined $step;
	return {
		action => 'app',
		app    => 'music',
		do     => 'transport',
		params => { action => $step },
		final  => 1,
	};
}

# ---- seek ----------------------------------------------------------------
# "fast forward 2 minutes", "seek back 30s", "rewind" (30s). The music
# transport's seek_delta reads the player's current time and turns the signed
# seconds into an absolute move. "seek to 2:30" and "jump to 90 seconds" are
# absolute positions instead (seek_time, in seconds). An optional app noun may
# sit before the number ("fast forward the song by 30 seconds").
sub _media_seek_intent {
	my ($norm, $question) = @_;
	return undef unless defined $norm && length $norm;
	# An absolute m:ss position reads from the raw line, because the normal form
	# has already split the colon into a space.
	if (defined $question && length "$question") {
		my $raw = lc "$question";
		if ($raw =~ /(?<![a-z0-9])(?:seek|jump|go|skip)\s+(?:to\s+)?(?:(?:the\s+)?(?:music|track|song|video|player)\s+)?(?:to\s+)?(\d{1,3}):([0-5]\d)(?![0-9])/) {
			my $secs = $1 * 60 + $2;
			return {
				action => 'app', app => 'music', do => 'transport',
				params => { action => 'seek_time', time => $secs }, final => 1,
			} if $secs >= 1 && $secs <= 3600;
		}
	}
	# An absolute count of seconds after "seek to ...".
	if ($norm =~ /(?<![a-z0-9])(?:seek|jump|go|skip)\s+(?:(?:the\s+)?(?:music|track|song|video|player)\s+)?to\s+(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m)(?![a-z0-9])/) {
		my ($n, $unit) = (0 + $1, $2);
		$n *= 60 if $unit =~ /^m/;
		return {
			action => 'app', app => 'music', do => 'transport',
			params => { action => 'seek_time', time => $n }, final => 1,
		} if $n >= 1 && $n <= 3600;
	}
	my $noun = qr/(?:(?:the\s+)?(?:music|track|song|video|player)\s+)?/;
	my ($dir, $n, $unit);
	if ($norm =~ /(?<![a-z0-9])(?:fast[- ]?forward|skip\s+ahead|jump\s+forward|go\s+forward|seek\s+forward|forward)\s+$noun(?:by\s+)?(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m)(?![a-z0-9])/) {
		($dir, $n, $unit) = ('f', $1, $2);
	}
	elsif ($norm =~ /(?<![a-z0-9])(?:rewind|seek\s+back|skip\s+back|jump\s+back|go\s+back|back)\s+$noun(?:by\s+)?(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m)(?![a-z0-9])/) {
		($dir, $n, $unit) = ('b', $1, $2);
	}
	elsif ($norm =~ /(?<![a-z0-9])(fast[- ]?forward|rewind|seek\s+ahead|seek\s+forward|seek\s+back|skip\s+ahead|skip\s+back)(?![a-z0-9])/) {
		my $word = $1;
		($dir, $n, $unit) = ('f', 30, 'seconds');
		$dir = 'b' if $word =~ /(?:rewind|back)$/;
	}
	else {
		return undef;
	}
	$n = 0 + $n;
	$n *= 60 if $unit =~ /^m/;
	return undef unless $n >= 1 && $n <= 3600;
	my $delta = $dir eq 'b' ? -$n : $n;
	return {
		action => 'app',
		app    => 'music',
		do     => 'transport',
		params => { action => 'seek_delta', delta => $delta },
		final  => 1,
	};
}

# ---- a ledger write --------------------------------------------------------
# A money write the person asked for in words: "I sold a tablet for $275",
# "record a $12 expense", "make a transaction ... income". The amount and a
# money verb together are the signal. A read ("how much did I spend") stays
# with the read tools, and a bare "sale" with no amount is not enough. The
# controller uses this to add the Accounting actions when the window in front
# names another app, so the action follows the question's intent rather than
# the window it happened to be asked over.
sub ledger_write_intent {
	my ($text) = @_;
	return 0 unless defined $text && length "$text";
	my $flat = lc "$text";
	return 0 if $flat =~ /\b(?:how\s+much|how\s+many|what\s+did|what\s+was|what(?:'s|s)|show|list|read|tell\s+me|balance|total\s+spent|spent\s+(?:this|today|yesterday))\b/;
	my $amount = $flat =~ /\$\s*\d/ || $flat =~ /\b\d+(?:\.\d{1,2})?\s*(?:dollars?|bucks?|usd|cad|euros?)\b/;
	my $verb = $flat =~ /\b(?:sold|sale|sell|sells|bought|buy|buys|purchase[ds]?|paid|pay|spent|spend|income|expense|earned|earn|receive[ds]?|deposit(?:ed)?|withdrew|withdraw|charged|refund(?:ed)?|transaction|ledger)\b/;
	return 0 unless $verb;
	return 1 if $amount;
	return 1 if $flat =~ /\b(?:transaction|ledger|income|expense|sold|sale|bought|purchase|earned|deposit|withdraw|refund)\b/;
	return 0;
}

# The accounts a ledger write may name, from the same pos settings the
# transaction form's account picker is built from. Empty when the database
# cannot be read, so a caller can fall back or decline rather than guess.
sub ledger_accounts {
	return [] unless eval { defined &subs::db_raw };
	my $rows = eval { &subs::db_raw("select app from settings where setting in ('pos','mab') and value='account' order by app") };
	return [] unless ref $rows eq 'ARRAY';
	my %seen;
	my @apps = grep { length } map { ref $_ eq 'HASH' ? ($_->{'app'} // '') : '' } @{$rows};
	@apps = grep { !$seen{$_}++ } @apps;
	return \@apps;
}

# The prompt hint a ledger write needs. The model is offered record_spend but
# cannot invent its two required values: the account and the category. The
# accounts are the house's own; the category is the vendor or the item when the
# words name no other app, and the movement (income or expense) is never the
# category. Kept out of app_action_lines so it rides only on a money-write turn.
sub ledger_prompt_block {
	my ($text) = @_;
	return '' unless defined $text && length $text && &ledger_write_intent($text);
	my $accounts = &ledger_accounts();
	return '' unless ref $accounts eq 'ARRAY' && @{$accounts};
	my @named = map { &subs::format_name($_) } @{$accounts};
	my ($default) = grep { $_ eq 'cash' } @{$accounts};
	$default = $accounts->[0] unless defined $default && length $default;
	return 'LEDGER ACCOUNTS - the person\'s accounts are: ' . join(', ', @named) . '. '
		. 'The transaction\'s "account" is where the money moved; use ' . &subs::format_name($default)
		. ' when the words name no account. The "app" is the category; use the vendor or the item as the app when no known category fits. '
		. '"income" or "expense" is the movement, never the app. '
		. 'A record_spend "total" is positive for income and negative for an expense.' . "\n";
}

# The amount a money write names, from a dollar sign or a currency word. A
# comma is a decimal separator only in the 12,34 form; otherwise it groups
# thousands. Returns (amount, currency code) or an empty list.
sub _ledger_amount {
	my ($flat) = @_;
	my ($raw, $currency);
	if ($flat =~ /\$\s*(\d{1,9}(?:[.,]\d{1,3})?)/) {
		$raw = $1;
	}
	elsif ($flat =~ /\b(\d{1,9}(?:[.,]\d{1,3})?)\s*(dollars?|bucks?|usd|cad|euros?|pounds?)\b/) {
		($raw, $currency) = ($1, $2);
	}
	else {
		return ();
	}
	if ($raw =~ /,/) {
		if ($raw =~ /^\d+,\d{1,2}$/) { $raw =~ s/,/./; }
		else { $raw =~ s/,//g; }
	}
	$currency = lc($currency // '');
	my %code = (
		'dollar' => '', 'dollars' => '', 'buck' => '', 'bucks' => '',
		'usd' => 'usd', 'cad' => 'cad', 'euro' => 'eur', 'euros' => 'eur',
		'pound' => 'gbp', 'pounds' => 'gbp',
	);
	$currency = $code{$currency} // '';
	my $amount = 0 + $raw;
	return () unless $amount > 0;
	return ($amount, $currency);
}

# What the money write was for. The common shapes are "sold a tablet to",
# "bought coffee at", "a transaction for a tablet" and "income for a tablet
# that was $270". The words after the item ("cash", "no tax", "paid") are
# stripped so the item is the noun, not the rest of the sentence.
sub _ledger_item {
	my ($flat) = @_;
	my @patterns = (
		qr/\b(?:sold|sell|sells|sold|bought|buy|buys|purchased?|purchasing)\s+(?:a|an|the|my|our|your|his|her|their)?\s*([a-z0-9][a-z0-9 &'._-]{1,50}?)\s+(?:to|from|at|for|on)\b/,
		qr/\b(?:transaction|ledger|expense|expenses|income|sale|purchase)\s+(?:for|of)\s+(?:a|an|the|my|our|your)?\s*([a-z0-9][a-z0-9 &'._-]{1,50}?)\s+(?:for|at|from|to|that|which|,|$)/,
		qr/\bfor\s+(?:a|an|the|my|our|your)?\s*([a-z0-9][a-z0-9 &'._-]{1,50}?)\s+(?:that\s+was|which\s+was|for\s+\$|for\s+\d|,|$)/,
	);
	foreach my $re (@patterns) {
		next unless $flat =~ $re;
		my $item = $1;
		$item =~ s/\s+(?:that\s+was|which\s+was).*$//;
		$item =~ s/\s+(?:cash|no\s+tax|tax\s+free|paid|income|expense)\b.*$//;
		# a date or clock the words carry belongs to the timestamp, not the item
		$item =~ s/\s+(?:yesterday|today|tonight|tomorrow|tom)\s*$//;
		$item =~ s/\s+(?:last|next|this)?\s*(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\s*$//;
		$item =~ s/\s+(?:at|on|around|about)\s*$//;
		$item =~ s/^\s+|\s+$//g;
		return $item
			if length $item && $item !~ /^(?:transaction|ledger|income|expense|sale|purchase|tax|amount|cash)$/;
	}
	return undef;
}

# Who was paid, or who paid. "to/from a marketplace user", "at the hardware
# store", and a comma-separated "marketplace vendor" all name one. The role
# word after the name is dropped; "store" and "shop" stay because they are
# part of the name.
sub _ledger_vendor {
	my ($flat) = @_;
	my $vendor;
	# an "at <place>" phrase is a vendor even when a "from <account>"
	# rides along later; a clock phrase ("at 6:45pm on dec 10 to ...")
	# is not a place and falls through to the to/from reading below
	if ($flat =~ /\bat\s+(?:the|a|an)?\s*([a-z][a-z0-9 &'._-]{1,60}?)(?=\s+for\b|,|$)/) {
		my $place = $1;
		if ($place !~ /^\d{1,2}(?::\d{2})?\s*(?:am|pm)$/
			&& $place !~ /\b(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2}\b/
			&& $place !~ /\b(?:yesterday|today|tomorrow|tonight|noon|midnight)\b/) {
			$vendor = $place;
		}
	}
	if (!defined $vendor
		&& $flat =~ /\b(?:to|from)\s+(?:a|an|the|my|our|your)?\s*([a-z0-9][a-z0-9 &'._-]{1,60}?)(?=\s+(?:for|at|on|with|and)\b|,|$)/) {
		$vendor = $1;
	}
	if (!defined $vendor) {
		foreach my $chunk ( split /\s*,\s*/, $flat ) {
			next unless $chunk =~ /^\s*(?:the\s+)?([a-z0-9][a-z0-9 &'._-]{1,60}?)\s+(?:vendor|seller|buyer)\s*$/;
			$vendor = $1;
			last;
		}
	}
	return undef unless defined $vendor;
	$vendor =~ s/^\s+(?:the|a|an)\s+//;
	$vendor =~ s/\s+(?:user|buyer|customer|person|seller|vendor)\s*$//;
	$vendor =~ s/\s+(?:for|at|on|with|and)\b.*$//;
	$vendor =~ s/^\s+|\s+$//g;
	# "at 3pm" names a moment, not a who: a clock-only or date-only
	# capture is the timestamp phrase, so there is no vendor here
	return undef if $vendor =~ /^\d{1,2}(?::\d{2})?\s*(?:am|pm)?$/
		|| $vendor =~ /^(?:noon|midnight)$/
		|| $vendor =~ /^(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2}(?:st|nd|rd|th)?(?:\s+\d{4})?$/;
	return length $vendor ? $vendor : undef;
}

# The account the words actually name, matched on its words (libro_chequing ->
# "libro chequing"), or undef. The longest name wins so "libro chequing" is not
# read as "chequing". No default is applied: an ask needs to know whether the
# person named an account at all.
sub _ledger_named_account {
	my ($flat, $accounts) = @_;
	$accounts = &ledger_accounts() unless ref $accounts eq 'ARRAY';
	return undef unless ref $accounts eq 'ARRAY' && @{$accounts};
	# chequing/checking/cheque are one account word however it is said
	my $word_re = sub {
		my ($w) = @_;
		return '(?:chequing|checking|cheque)' if $w eq 'chequing';
		return quotemeta($w);
	};
	foreach my $acct ( sort { length($b) <=> length($a) || $a cmp $b } @{$accounts} ) {
		next unless defined $acct && length $acct;
		my $words = $acct;
		$words =~ s/_/ /g;
		my $re = join('\\s+', map { $word_re->($_) } split /\s+/, $words);
		return $acct if $flat =~ /(?<![a-z0-9])$re(?![a-z0-9])/;
	}
	# a search match, only inside an account phrase ("from libro",
	# "my chequing account"): the phrase's words name part of exactly
	# one account's name, so "libro" alone finds libro_chequing. A
	# phrase matching several accounts, or none, names nothing here
	# and the caller asks or defaults as before.
	my @phrases;
	while ($flat =~ /\b(?:from|into|to|in|with|using|via)\s+(?:my\s+|the\s+)?([a-z0-9][a-z0-9 &_'-]*?)(?=,|$|\s+(?:for|no\s+tax|before\s+tax|after\s+tax|plus\s+tax|at)\b)/g) {
		push @phrases, $1;
	}
	while ($flat =~ /([a-z0-9][a-z0-9 &_'-]*?)\s+(?:account|acct)\b/g) {
		push @phrases, $1;
	}
	return undef unless scalar @phrases;
	my %candidate;
	foreach my $acct (@{$accounts}) {
		next unless defined $acct && length $acct;
		my %awords = map { $_ => 1 } split /[\s_]+/, lc $acct;
		foreach my $phrase (@phrases) {
			my @tokens = grep { length $_ >= 3 && $_ ne 'account' && $_ ne 'acct' }
				map { $_ eq 'checking' || $_ eq 'cheque' ? 'chequing' : $_ }
				split /[^a-z0-9]+/, lc $phrase;
			next unless scalar @tokens;
			my $fits = 1;
			foreach my $tok (@tokens) {
				my ($hit) = grep { $_ eq $tok || index($_, $tok) == 0 } keys %awords;
				$fits = 0 unless defined $hit;
				last unless $fits;
			}
			$candidate{$acct} = 1 if $fits;
		}
	}
	my @found = keys %candidate;
	return scalar @found == 1 ? $found[0] : undef;
}

# The account the money moved through: the longest named account wins, else the
# caller's default, else cash, else the first account the house has.
sub _ledger_account {
	my ($flat, $opts) = @_;
	my $accounts = ref $opts->{'accounts'} eq 'ARRAY' ? $opts->{'accounts'} : &ledger_accounts();
	return undef unless ref $accounts eq 'ARRAY' && @{$accounts};
	my $named = _ledger_named_account($flat, $accounts);
	return $named if defined $named && length $named;
	my $default = $opts->{'default_account'};
	if (defined $default && length $default) {
		return $default if grep { $_ eq $default } @{$accounts};
		return $default;
	}
	my ($cash) = grep { $_ eq 'cash' } @{$accounts};
	return $cash if defined $cash && length $cash;
	return $accounts->[0];
}

# A search match over known app keys: the spoken word picks out
# exactly one key by prefix ("grocer" for groceries, "corner" for
# corner_shop) or by containing all its words. Ambiguous or short
# words match nothing, so a guess never files under the wrong app.
sub _ledger_app_search {
	my ($word, $keys) = @_;
	return undef unless defined $word && length $word && ref $keys eq 'ARRAY';
	my $norm = lc $word;
	$norm =~ s/[^a-z0-9]+//g;
	return undef if length $norm < 3;
	my @tokens = grep { length } split /[^a-z0-9]+/, lc $word;
	my @hits;
	foreach my $key (@{$keys}) {
		next unless defined $key && length $key;
		my $knorm = lc $key;
		$knorm =~ s/[^a-z0-9]+//g;
		my %ktok = map { $_ => 1 } split /[\s_]+/, lc $key;
		if (index($knorm, $norm) == 0 || index($norm, $knorm) == 0
			|| (!grep { !$ktok{$_} } @tokens)) {
			push @hits, $key;
		}
	}
	return scalar @hits == 1 ? $hits[0] : undef;
}

# The category the transaction belongs to. A known app named by the item or
# the vendor wins; otherwise the item or vendor slug is the category; the last
# resort is the movement. Accounts are never categories.
sub _ledger_category {
	my ($flat, $item, $vendor, $movement, $opts) = @_;
	my $known = $opts->{'known_apps'};
	my $resolve = sub {
		my ($word) = @_;
		return undef unless defined $word && length $word;
		my @tries = ($word);
		my ($first) = grep { length } split /\s+/, $word;
		push @tries, $first if defined $first && length $first && $first ne $word;
		foreach my $try (@tries) {
			if (ref $known eq 'HASH') {
				my $norm = lc $try;
				$norm =~ s/[^a-z0-9]+/_/g;
				$norm =~ s/^_+|_+$//g;
				return $norm if $known->{$norm};
				my $hit = _ledger_app_search($try, [ keys %{$known} ]);
				return $hit if defined $hit && length $hit;
				next;
			}
			my $app = eval { _data_plan_app_resolve($try) };
			return $app if defined $app && length $app;
			my $names = eval { &subs::appointment_names() };
			if (ref $names eq 'HASH' && %{$names}) {
				my $hit = _ledger_app_search($try, [ keys %{$names} ]);
				return $hit if defined $hit && length $hit;
			}
		}
		return undef;
	};
	my $app = $resolve->($item);
	return $app if defined $app && length $app;
	$app = $resolve->($vendor);
	return $app if defined $app && length $app;
	if (defined $item && length $item) {
		my $slug = &subs::unformat_name($item);
		return $slug if length $slug;
	}
	if (defined $vendor && length $vendor) {
		my $slug = &subs::unformat_name($vendor);
		return $slug if length $slug;
	}
	return length($movement // '') ? $movement : undef;
}

# The date/time phrase a money sentence names, as a spec for the time
# machine ("dec 10 6:45pm", "6:45pm on dec 10", "yesterday at 3pm",
# "last friday at noon"), or undef when it names no calendar moment.
# Relative lengths ("24h ago") are not matched here; _ledger_when reads
# those itself.
sub _ledger_when_spec {
	my ($flat) = @_;
	return undef unless defined $flat && length $flat;
	my $clock = qr/\d{1,2}(?::\d{2})?\s*(?:am|pm)|\d{1,2}:\d{2}|noon|midnight/;
	my $month = qr/(?:jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?/;
	my $date  = qr/$month\s+\d{1,2}(?:st|nd|rd|th)?(?:,?\s*\d{4})?/;
	if ($flat =~ /\b($date)\b(?:[\s,]+(?:at|around|about)?\s*)?($clock)\b/) {
		return "$1 $2";
	}
	if ($flat =~ /\b($clock)\b(?:[\s,]+(?:on|at)?\s*)?($date)\b/) {
		return "$2 $1";
	}
	if ($flat =~ /\b($date)\b/) {
		return $1;
	}
	if ($flat =~ /\b(\d{4}-\d{2}-\d{2}(?:[t ]\d{1,2}:\d{2}(?::\d{2})?)?)\b/) {
		return $1;
	}
	if ($flat =~ /\b(\d{1,2}\s*[\/-]\s*\d{1,2}(?:\s*[\/-]\s*\d{2,4})?)\b(?:[\s,]+(?:at|around|about)?\s*)?($clock)?/) {
		my $spec = $1;
		$spec .= " $2" if defined $2 && length $2;
		return $spec;
	}
	if ($flat =~ /\b(yesterday|today|tonight|tomorrow|tom)\b(?:[\s,]+(?:at|around|about)?\s*)($clock)\b/) {
		return "$1 $2";
	}
	if ($flat =~ /\b((?:last|next|this)\s+(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun)(?:\b(?:[\s,]+(?:at|around|about)?\s*)?($clock))?)/) {
		my $spec = $1;
		$spec =~ s/\s+(?:at|around|about)\s*$//;
		$spec =~ s/^\s+|\s+$//g;
		return $spec;
	}
	if ($flat =~ /\b(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b(?:[\s,]+(?:at|around|about)?\s*)($clock)\b/) {
		# keep the "at": guide_resolve_when's weekday reader wants it
		return "$1 at $2";
	}
	return undef;
}

# A date spec read the way the #time_machine reads one: the Manager's
# time_machine_read when it is loaded (its fast reader is
# subs::resolve_when, with the Guide behind it), else that same fast
# reader directly. A weekday spec goes to guide_resolve_when, which is
# the reader that understands named weekdays. An injected
# when_resolver (tests) wins over all of them. Unreadable stays undef:
# the route then keeps the current moment rather than a guess.
# The tense a money sentence is spoken in, from its verb: future
# ("will sell", "going to buy"), past ("sold", "bought", "had") or
# present ("sell", "buy", "record a"). It decides which occurrence a
# bare weekday or a yearless date names: a sale reported in the past
# happened at the last such day, a planned one at the next.
sub _ledger_tense {
	my ($flat) = @_;
	return undef unless defined $flat && length $flat;
	return 'future' if $flat =~ /\b(?:will|shall|going\s+to|gonna|plan(?:s|ned)?\s+to)\s+(?:\w+\s+){0,2}?(?:sell|buy|purchase|record|make|earn|spend|pay)\b/;
	return 'past' if $flat =~ /\b(?:sold|sells\s+.*\bago\b|bought|purchased|earned|spent|paid|had|was|recorded|made|received|deposited)\b/;
	return 'present' if $flat =~ /\b(?:sell|sells|buy|buys|purchase|purchases|record|make|earn|spend)\b/;
	return undef;
}

# One calendar year before/after a moment, same month/day/clock.
sub _ledger_year_shift {
	my ($ms, $years) = @_;
	return undef unless defined $ms && $ms =~ /^\d+$/;
	my @t = localtime(int($ms / 1000));
	my $epoch = eval { POSIX::mktime($t[0], $t[1], $t[2], $t[3], $t[4], $t[5] + $years) };
	return defined $epoch ? $epoch * 1000 : undef;
}

sub _ledger_resolve_when_spec {
	my ($spec, $now, $opts, $tense) = @_;
	return undef unless defined $spec && length $spec;
	$opts = {} unless ref $opts eq 'HASH';
	if (ref $opts->{'when_resolver'} eq 'CODE') {
		my $ms = eval { $opts->{'when_resolver'}->($spec, $now) };
		return $ms if defined $ms && $ms =~ /^\d+$/ && $ms > 0;
		return undef;
	}
	if ($spec =~ /\b(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|mon|tue|tues|wed|thu|thur|thurs|fri|sat|sun)\b/) {
		# guide_resolve_when reads a weekday as its next occurrence,
		# with a digit hour; a ledger sentence reports the past, so
		# "last friday at noon" is that weekday at noon one week back
		# from the coming one
		my $gspec = $spec;
		$gspec =~ s/\bnoon\b/12pm/g;
		$gspec =~ s/\bmidnight\b/12am/g;
		my $last_weekday = ($gspec =~ s/^\s*last\s+//) ? 1 : 0;
		my $ms = eval { &subs::guide_resolve_when($gspec) };
		# a past-tense report names the most recent such weekday:
		# the coming one the guide reads, one week back; present
		# and future reports keep the coming occurrence
		if (defined $ms && $ms =~ /^\d+$/ && $ms > $now
			&& ($last_weekday || ($tense // '') eq 'past')) {
			$ms -= 7 * 24 * 3600 * 1000;
		}
		return $ms if defined $ms && $ms =~ /^\d+$/ && $ms > 0 && $ms != $now;
	}
	my $ms = eval { &Manager::time_machine_read($spec, $now, 1) };
	$ms = eval { &subs::resolve_when($spec, $now) }
		unless defined $ms && $ms =~ /^\d+$/ && $ms > 0;
	# a yearless date names its occurrence on the tense's side of
	# now: a past-tense sale this year or last, a present/future
	# one this year or next; an explicit year is never moved
	if (defined $ms && $ms =~ /^\d+$/ && $ms > 0 && $spec !~ /\d{4}/) {
		if (($tense // '') eq 'past' && $ms > $now) {
			my $shifted = _ledger_year_shift($ms, -1);
			$ms = $shifted if defined $shifted;
		}
		elsif ((($tense // '') eq 'future' || ($tense // '') eq 'present') && $ms < $now) {
			my $shifted = _ledger_year_shift($ms, 1);
			$ms = $shifted if defined $shifted;
		}
	}
	return $ms if defined $ms && $ms =~ /^\d+$/ && $ms > 0;
	return undef;
}

# A moment the words name ("about 24h ago", "yesterday", "dec 10 at
# 6:45pm") as epoch ms. Calendar specs go through the time machine's
# readers (above); relative lengths keep their arithmetic here. The
# route takes an absolute timestamp; anything unreadable keeps the
# current moment rather than a guess.
sub _ledger_when {
	my ($flat, $opts) = @_;
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $spec = _ledger_when_spec($flat);
	if (defined $spec && length $spec) {
		my $ms = _ledger_resolve_when_spec($spec, $now, $opts, _ledger_tense($flat));
		return $ms if defined $ms && $ms =~ /^\d+$/ && $ms > 0;
	}
	return $now - $1 * 3600 * 1000 if $flat =~ /\b(\d{1,3})\s*(?:h|hr|hrs|hours?)\s+ago\b/;
	return $now - $1 * 60 * 1000 if $flat =~ /\b(\d{1,3})\s*(?:m|min|mins|minutes?)\s+ago\b/;
	return $now - $1 * 24 * 3600 * 1000 if $flat =~ /\b(\d{1,2})\s*(?:d|days?)\s+ago\b/;
	return $now - 24 * 3600 * 1000 if $flat =~ /\byesterday\b/;
	return undef;
}

# Several priced things in one breath ("600g of ground beef for $6.97,
# 500g of granola for $4.33, and 1l of milk for $4.69"): each comma
# segment carrying a price is one item, with its measurement kept in
# the label because record_spend has one quantity slot, not one per
# line. A priceless preamble ("i bought groceries") seeds the
# category. Returns undef unless at least two segments price out and
# every priced segment parsed - a partial sum would book a wrong total.
sub _ledger_items {
	my ($flat) = @_;
	return undef unless defined $flat && length $flat;
	my @items;
	my $seed;
	my $total = 0;
	foreach my $raw (split /,/, $flat) {
		my $s = $raw;
		$s =~ s/^\s+|\s+$//g;
		$s =~ s/^and\s+//;
		next unless length $s;
		if ($s =~ /\$\s*\d/) {
			if ($s =~ /^(?:(\d+(?:\.\d+)?|two|three|four|five|six|seven|eight|nine|ten)\s+(?:x\s+)?)?(?:(\d+(?:\.\d+)?)\s*(mg|g|kg|oz|lbs?|ml|l)\b\s*)?(?:of\s+)?(.+?)\s+(?:for\s+)?\$\s*(\d+(?:[.,]\d{1,2})?)\s*(?:dollars?|bucks?|usd|cad)?(?:\s+(?:before\s+tax(?:es)?|plus\s+tax(?:es)?|pre[-\s]?tax|exclud(?:e|ing)\s+tax(?:es)?|plus\s+\d+(?:\.\d+)?\s*%\s*tax(?:es)?|tax\s+on\s+top|after\s+tax(?:es)?|tax\s+(?:included|inclusive)|includ(?:e|ing)\s+tax(?:es)?))?\s*$/) {
				my ($count, $qty, $unit, $name, $price) = ($1, $2, $3, $4, $5);
				$name =~ s/^\s+|\s+$//g;
				$name =~ s/\s+(?:cash|paid|no\s+tax|tax\s+free)\b.*$//;
				$name =~ s/\s+(?:a|an|the)\s*$//;
				next unless length $name && $price > 0;
				$price =~ s/,/./;
				my $label = $name;
				$label = "$qty$unit $label" if defined $qty && length $qty;
				$label = "$count x $label" if defined $count && length $count;
				push @items, { label => $label, name => $name, price => 0 + $price,
					qty => $qty, unit => $unit, count => $count };
				$total += $price;
				next;
			}
			return undef;
		}
		if (!defined $seed
			&& $s =~ /\b(?:bought|buy|buys|sold|sell|sells|purchased?|purchasing|transaction|expense|income)\s+(?:a|an|the|my|our|your)?\s*([a-z][a-z0-9 &'._-]*)$/) {
			$seed = $1;
			$seed =~ s/\s+(?:on|at)\s+(?:\d|jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec|yesterday|today|tomorrow|tonight|last|next).*$//;
			$seed =~ s/\s+(?:at|from)\s+(?:the\s+)?.*$//;
			$seed =~ s/^\s+|\s+$//g;
		}
	}
	return undef unless scalar @items >= 2;
	return { items => \@items, seed => $seed, total => 0 + sprintf('%.2f', $total) };
}

# The tax codes an item has remembered from its own saved lines (the
# receipt scanner's tax choice, kept per item), as (known, codes).
# Known is false when nothing was ever remembered for the item, which
# is not the same as remembered tax-off: an explicit empty choice is.
sub _ledger_item_tax {
	my ($name, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $slug = eval { &subs::unformat_name($name) };
	return (0, undef) unless defined $slug && length $slug;
	if (ref $opts->{'item_tax_codes'} eq 'HASH') {
		return (0, undef) unless exists $opts->{'item_tax_codes'}{$slug};
		my $codes = $opts->{'item_tax_codes'}{$slug};
		return (1, ref $codes eq 'ARRAY' ? $codes : []);
	}
	my $settings = eval { &subs::settings_grabber({ app => $slug, benign => 1 }) };
	return (0, undef) unless ref $settings eq 'HASH' && exists $settings->{'tax_codes'};
	my $codes = eval { &subs::tax_codes_value($settings->{'tax_codes'}) };
	return (1, ref $codes eq 'ARRAY' ? $codes : []);
}

# The tax in a spoken figure, at the given catalogue entries, as
# { tax, total } magnitudes. A figure spoken plainly is what was
# paid, so it is tax-inclusive and the tax is worked out from it,
# the same subtraction the transaction form makes; a figure spoken
# "before tax" / "plus tax" is the pre-tax amount, and the total is
# the amount with its tax added on top. Undef when the entries
# cannot be priced (a code the catalogue does not know), so the
# caller can decline.
sub _ledger_tax_calc {
	my ($figure, $entries, $inclusive) = @_;
	return { tax => 0, total => abs(0 + ($figure // 0)) }
		unless ref $entries eq 'ARRAY' && scalar @{$entries};
	my $calc = eval { &subs::tax_compute(abs(0 + ($figure // 0)), $entries, $inclusive ? 1 : 0) };
	return undef unless ref $calc eq 'HASH' && defined $calc->{'tax'} && defined $calc->{'total'};
	return { tax => abs(0 + $calc->{'tax'}), total => abs(0 + $calc->{'total'}) };
}

sub _ledger_tax_inside {
	my ($gross, $entries) = @_;
	my $calc = _ledger_tax_calc($gross, $entries, 1);
	return defined $calc ? $calc->{'tax'} : undef;
}

# The entries for one item's remembered codes, from the caller's
# catalogue in tests or the house tax catalogue in life.
sub _ledger_tax_entries {
	my ($codes, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $catalog = ref $opts->{'tax_catalog'} eq 'ARRAY' ? $opts->{'tax_catalog'}
		: eval { &subs::tax_catalog() };
	return undef unless ref $catalog eq 'ARRAY';
	my $entries = eval { &subs::tax_entries_for_codes($catalog, $codes) };
	return undef unless ref $entries eq 'ARRAY' && scalar @{$entries} == scalar @{$codes || []};
	return $entries;
}

# A count at the front of an item ("two books", "2 x milk") as
# (quantity, noun); the noun alone is the item. Counts in a
# multi-item list stay in each item's label instead, because
# record_spend has one quantity slot for the whole transaction.
sub _ledger_quantity {
	my ($item) = @_;
	return (undef, $item) unless defined $item && length $item;
	my %word = (one => 1, two => 2, three => 3, four => 4, five => 5, six => 6,
		seven => 7, eight => 8, nine => 9, ten => 10, eleven => 11, twelve => 12,
		thirteen => 13, fourteen => 14, fifteen => 15, sixteen => 16,
		seventeen => 17, eighteen => 18, nineteen => 19, twenty => 20, a => 1, an => 1);
	if ($item =~ /^(\d+(?:\.\d+)?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty)\s+(?:x\s+)?([a-z][a-z0-9 &'._-]*)$/
		&& $2 !~ /^(?:g|kg|mg|ml|l|oz)\b/) {
		my $qty = $word{$1} // $1;
		my $noun = $2;
		$noun =~ s/^\s+|\s+$//g;
		return ($qty, $noun) if length $noun;
	}
	return (undef, $item);
}

# The transaction form's own per-item lines as JSON, the shape its
# saver writes: one line per item with record_item on, so the record
# route gives each item its own purchase (or, for income, sale)
# appointment beside the main transaction, and totals that add up.
sub _ledger_transactions_json {
	my ($movement, $lines, $vendor) = @_;
	return undef unless ref $lines eq 'ARRAY' && scalar @{$lines};
	my $sign = ($movement // '') eq 'expense' ? -1 : 1;
	my %totals = ( vendor => $vendor // '' );
	my (%movement_lines, $n_amount, $n_tax, $n_total);
	$n_amount = $n_tax = $n_total = 0;
	foreach my $i (0 .. $#{$lines}) {
		my $l = $lines->[$i];
		my $tax = abs(0 + ($l->{'tax'} // 0));
		my $gross = abs(0 + ($l->{'gross'} // 0));
		my $net = $gross - $tax;
		my %line = (
			item        => $l->{'item'} // '',
			amount      => sprintf('%.2f', $sign * $net),
			tax         => sprintf('%.2f', $tax),
			total       => sprintf('%.2f', $sign * $gross),
			has_tax     => $tax > 0 ? 'on' : 'off',
			record_item => 'on',
		);
		$line{'quantity'} = $l->{'quantity'} if defined $l->{'quantity'} && length $l->{'quantity'};
		$line{'unit'} = $l->{'unit'} if defined $l->{'unit'} && length $l->{'unit'};
		if (ref $l->{'codes'} eq 'ARRAY' && scalar @{$l->{'codes'}}) {
			$line{'taxes'} = Mojo::JSON::encode_json([ map { "$_" } @{$l->{'codes'}} ]);
		}
		$movement_lines{"line$i"} = \%line;
		$n_amount += $sign * $net;
		$n_tax += $tax;
		$n_total += $sign * $gross;
	}
	$totals{'amount'} = sprintf('%.2f', $n_amount);
	$totals{'tax'} = sprintf('%.2f', $n_tax);
	$totals{'total'} = sprintf('%.2f', $n_total);
	my $json = eval { Mojo::JSON::encode_json({ ($movement // '') => { totals => \%totals, %movement_lines } }) };
	return defined $json && length $json ? $json : undef;
}

# The action a set of read parts becomes. Shared by the complete plan and the
# draft answer so the sign and the tax switch are decided in one place.
sub _ledger_action {
	my ($parts) = @_;
	$parts = {} unless ref $parts eq 'HASH';
	my $movement = $parts->{'movement'} // '';
	my $amount = 0 + ($parts->{'amount'} // 0);
	# the gross figure when the spoken prices were pre-tax and the
	# computed tax was added on top; otherwise the amount itself
	my $figure = (defined $parts->{'gross'} && $parts->{'gross'} =~ /^-?\d+(?:\.\d+)?$/)
		? abs(0 + $parts->{'gross'}) : abs($amount);
	my $signed = $movement eq 'expense' ? -$figure : $figure;
	# Only the slots record_spend declares may ride here: the executor refuses
	# any other param, so the signed figure travels as `total` alone. A
	# computed tax (parts has_tax on) rides as its magnitude inside that
	# total; the route takes the tax absolute and the pre-tax amount is
	# worked out from total and tax there.
	my $has_tax = ($parts->{'has_tax'} // '') eq 'on' ? 'on' : 'off';
	my $tax_mag = $has_tax eq 'on' ? abs(0 + ($parts->{'tax'} // 0)) : 0;
	# the pre-tax amount beside the gross total: the form's own figure,
	# so the stored row carries amount and total, not total alone
	my $net = $figure - $tax_mag;
	my $signed_net = $movement eq 'expense' ? -$net : $net;
	my %params = (
		account  => $parts->{'account'} // '',
		amount   => sprintf('%.2f', $signed_net),
		app      => $parts->{'app'} // '',
		movement => $movement,
		total    => sprintf('%.2f', $signed),
		has_tax  => $has_tax,
		tax      => $has_tax eq 'on' ? sprintf('%.2f', $tax_mag) : '0',
	);
	$params{'transactions'} = $parts->{'transactions'}
		if defined $parts->{'transactions'} && length $parts->{'transactions'};
	$params{'record_vendor'} = 'on' if ($parts->{'record_vendor'} // '') eq 'on';
	$params{'quantity'} = $parts->{'quantity'}
		if defined $parts->{'quantity'} && $parts->{'quantity'} =~ /^-?\d+(?:\.\d+)?$/;
	$params{'item'} = $parts->{'item'} if defined $parts->{'item'} && length $parts->{'item'};
	$params{'vendor'} = $parts->{'vendor'} if defined $parts->{'vendor'} && length $parts->{'vendor'};
	$params{'currency'} = $parts->{'currency'} if defined $parts->{'currency'} && length $parts->{'currency'};
	$params{'timestamp'} = $parts->{'when'} if defined $parts->{'when'};
	return {
		action => 'app',
		app    => 'budget',
		do     => 'record_spend',
		params => \%params,
		final  => 1,
	};
}

# The params a draft holds: the action's own values except the account it is
# still asking for. Amount and movement must be readable for a draft to exist.
sub _ledger_draft_params {
	my ($parts) = @_;
	return {} unless ref $parts eq 'HASH';
	return {} unless defined $parts->{'amount'} && length($parts->{'movement'} // '');
	my %params = %{ &_ledger_action($parts)->{'params'} };
	delete $params{'account'} unless defined $parts->{'account'} && length $parts->{'account'};
	return \%params;
}

# The question a draft asks. The accounts are the person's own display names.
sub _ledger_ask_text {
	my ($accounts) = @_;
	$accounts = &ledger_accounts() unless ref $accounts eq 'ARRAY';
	my @named = grep { length } map { &subs::format_name($_) } @{ ref $accounts eq 'ARRAY' ? $accounts : [] };
	return 'Which account should I record that in?' unless @named;
	return 'Which account should I record that in: ' . join(', ', @named) . '?';
}

# Fill a draft's missing slot from the next line. Returns the updated draft when
# a slot was filled but another remains, the finished app action when none does,
# and undef when the line names nothing the draft is still asking for (so the
# caller drops it and reads the line as a fresh request).
sub ledger_draft_answer {
	my ($draft, $text, $opts) = @_;
	return undef unless ref $draft eq 'HASH';
	return undef unless (($draft->{'kind'} // '') eq 'ledger_draft');
	return undef unless defined $text && length "$text";
	$opts = {} unless ref $opts eq 'HASH';
	my $flat = lc "$text";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef unless length $flat;

	my %parts = ref $draft->{'parts'} eq 'HASH' ? %{ $draft->{'parts'} } : ();
	my $params = ref $draft->{'params'} eq 'HASH' ? $draft->{'params'} : {};
	$parts{'movement'} = $params->{'movement'} if !defined $parts{'movement'} && defined $params->{'movement'};
	$parts{'app'} = $params->{'app'} if !defined $parts{'app'} && defined $params->{'app'};
	my $movement = $parts{'movement'} // '';

	my @missing = ref $draft->{'missing'} eq 'ARRAY' ? @{ $draft->{'missing'} }
		: (defined $draft->{'missing'} && length $draft->{'missing'} ? $draft->{'missing'} : ());
	my %missing = map { $_ => 1 } grep { length } @missing;
	my $answered = 0;

	if ($missing{'account'} && !defined $parts{'account'}) {
		my $accounts = ref $opts->{'accounts'} eq 'ARRAY' ? $opts->{'accounts'} : &ledger_accounts();
		my $acct = _ledger_named_account($flat, $accounts);
		if (defined $acct && length $acct) {
			$parts{'account'} = $acct;
			delete $missing{'account'};
			$answered = 1;
		}
	}
	if ($missing{'amount'} && !defined $parts{'amount'}) {
		my ($amount, $currency) = _ledger_amount($flat);
		if (defined $amount && $amount > 0) {
			$parts{'amount'} = $amount;
			$parts{'currency'} = $currency if defined $currency && length $currency;
			delete $missing{'amount'};
			$answered = 1;
		}
	}
	if (($missing{'item'} || $missing{'vendor'}) && !defined $parts{'item'} && !defined $parts{'vendor'}) {
		my $item = _ledger_item($flat);
		my $vendor = _ledger_vendor($flat);
		$parts{'item'} = $item if defined $item && length $item;
		$parts{'vendor'} = $vendor if defined $vendor && length $vendor;
		if (defined $parts{'item'} || defined $parts{'vendor'}) {
			delete $missing{'item'};
			delete $missing{'vendor'};
			my $app = _ledger_category($flat, $parts{'item'}, $parts{'vendor'}, $movement, $opts);
			$parts{'app'} = $app if defined $app && length $app;
			$answered = 1;
		}
	}

	return undef unless $answered;

	# a held vendor that is really the answered account ("from the
	# card", answered "gift card") was the account phrase, not a who
	if (defined $parts{'account'} && defined $parts{'vendor'} && length $parts{'vendor'}) {
		my %awords = map { $_ => 1 } split /[\s_]+/, lc $parts{'account'};
		my @vwords = grep { length }
			map { $_ eq 'checking' || $_ eq 'cheque' ? 'chequing' : $_ }
			split /[^a-z0-9]+/, lc $parts{'vendor'};
		delete $parts{'vendor'} if scalar @vwords
			&& !grep { !$awords{$_} && $_ ne 'account' } @vwords;
	}

	if (keys %missing) {
		my %draft = %{ $draft };
		$draft{'parts'} = \%parts;
		$draft{'params'} = _ledger_draft_params(\%parts);
		$draft{'missing'} = (sort keys %missing)[0];
		$draft{'text'} = _ledger_ask_text(
			ref $opts->{'accounts'} eq 'ARRAY' ? $opts->{'accounts'} : &ledger_accounts());
		return \%draft;
	}

	return _ledger_action(\%parts);
}

# Turn a clear money write in words into the Accounting record_spend action with
# every required value filled. The model used to be offered the action and still
# answer that it had no ledger write: the two required values (account and
# category) were not in its prompt, so it could not fill them. This is the
# deterministic path for the shapes people actually speak:
#   "i sold a tablet to a marketplace user for $275, there was no tax on it"
#   "make a transaction for tablet for $275, income, marketplace vendor, no tax"
#   "record a $12 expense at the hardware store"
#   "i bought groceries, 600g of ground beef for $6.97, 1l of milk for $4.69"
# A date or clock time in the words ("at 6:45pm on dec 10") is read by
# the time machine's own readers into the transaction's timestamp.
# A read, a transfer (which needs a second account), a tax word with no
# rate or remembered codes to price it, or an unclear amount returns undef
# so the model (now carrying the account hint) keeps the turn. The verb's
# tense ("sold" vs "will sell" vs "sell") decides which side of now a
# bare weekday or yearless date names. With `ask_missing`, a write that names no
# account in a house with more than one returns an ask with the draft beside it,
# so the next line can finish it instead of defaulting to cash.
# Deterministic multi-entry ledger narrative planner. A person often describes
# several moves in one breath (cash fronted and repaid by e-transfer, a transfer
# between accounts, its service charge, and a Pay Later fee). The single-entry
# planner below deliberately declines transfers; this one recognises the clear
# multi-entry shapes and returns one program of record_spend steps so the Guide
# validates and previews the whole batch instead of letting a model pick one
# line and stopping. It returns undef when fewer than two entries are recognised,
# so ordinary single writes keep their existing path.
sub _ledger_batch_account_key {
	my ($phrase, $accounts) = @_;
	return undef unless defined $phrase && length $phrase;
	$phrase =~ s/^\s+|\s+$//g;
	my $acct = &_ledger_named_account($phrase, $accounts);
	return $acct if defined $acct && length $acct;
	$acct = &_ledger_named_account("from $phrase", $accounts);
	return $acct if defined $acct && length $acct;
	my $stripped = $phrase;
	$stripped =~ s/\s+(?:account|acct)s?\s*$//i;
	return &_ledger_named_account("from $stripped", $accounts);
}

sub _ledger_batch_account_mentions {
	my ($flat, $accounts) = @_;
	my @hits;
	foreach my $acct ( @{ ref $accounts eq 'ARRAY' ? $accounts : [] } ) {
		next unless defined $acct && length $acct;
		my $words = $acct =~ s/_/ /gr;
		my $re = join('\\s+', map {
			$_ eq 'chequing' ? '(?:chequing|checking|cheque)' : quotemeta($_)
		} split /\s+/, lc $words);
		while ($flat =~ /(?<![a-z0-9])$re(?![a-z0-9])/g) {
			push @hits, { account => $acct, pos => $-[0] };
		}
	}
	return \@hits;
}

sub _ledger_batch_account_near {
	my ($hits, $pos) = @_;
	return undef unless ref $hits eq 'ARRAY' && @{$hits};
	my ($best, $dist);
	foreach my $hit ( @{$hits} ) {
		my $d = abs(($hit->{'pos'} || 0) - $pos);
		next if defined $dist && $d >= $dist;
		$best = $hit->{'account'};
		$dist = $d;
	}
	return $best;
}

sub ledger_batch_intent_plan {
	my ($question, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef if $flat =~ /\b(?:how\s+much|how\s+many|what\s+did|what\s+was|show|list|read|balance|total\s+spent|spent\s+(?:this|today|yesterday))\b/;
	my $accounts = ref $opts->{'accounts'} eq 'ARRAY' ? $opts->{'accounts'} : &ledger_accounts();
	return undef unless ref $accounts eq 'ARRAY' && @{$accounts};
	my $mentions = &_ledger_batch_account_mentions($flat, $accounts);
	my (@events, %seen_sig);
	my $add = sub {
		my ($pos, $params, $sig) = @_;
		return if defined $sig && $seen_sig{$sig}++;
		push @events, { pos => $pos, params => $params };
	};
	my $money = sub {
		my ($raw) = @_;
		$raw =~ s/[^0-9.\-]//g;
		return $raw =~ /^\d+(?:\.\d+)?$/ ? sprintf('%.2f', 0 + $raw) : undef;
	};

	# "gave mom 200 in cash, so she would e-transfer me 200 to my libro
	# chequing account": one transfer from cash to the named account, not a
	# gift expense plus income.
	while ($flat =~ /(?:gave|give|handed|loaned|lent)\s+(?:my\s+|the\s+)?([a-z][a-z0-9'\-]*)\s+\$?\s*(\d{1,9}(?:\.\d{1,2})?)\s+in\s+cash[^.]{0,180}?(?:e-?transfer(?:red)?|transfer(?:red)?|send|sent)\s+(?:me\s+)?\$?\s*(\d{1,9}(?:\.\d{1,2})?)\s+to\s+(?:my\s+|the\s+|a\s+)?([a-z][a-z0-9 '\-_]*?)(?=\s*(?:[,.;]|$|\s+(?:and|which|so)\b))/g) {
		my ($pos, $person, $amt1, $amt2, $acct_phrase) = ($-[0], $1, $2, $3, $4);
		next unless defined $amt1 && defined $amt2 && abs($amt1 - $amt2) < 0.005;
		my $acct = &_ledger_batch_account_key($acct_phrase, $accounts);
		next unless defined $acct && length $acct;
		my $cash = (grep { $_ eq 'cash' } @{$accounts})[0] // 'cash';
		my $fig = $money->($amt1);
		next unless defined $fig;
		$add->($pos, {
			movement => 'transfer', account => $cash, to_account => $acct,
			transfer_amount => $fig, total => $fig, app => 'e-transfer',
			notes => "cash to $person repaid by e-transfer",
		}, "transfer|cash|$acct|$fig");
	}

	# "sent $215 from libro chequing to koho" (and transfer/moved/e-transferred).
	while ($flat =~ /(?:sent|send|sends|transferred|transfer(?:red|s)?|moved|moves)\s+\$?\s*(\d{1,9}(?:\.\d{1,2})?)\s+from\s+(?:my\s+|the\s+)?([a-z][a-z0-9 '\-_]*?)\s+to\s+(?:my\s+|the\s+)?([a-z][a-z0-9 '\-_]*?)(?=\s*(?:[,.;]|$|\s+(?:which|and|so)\b|\s+account\b))/g) {
		my ($pos, $amt, $from_phrase, $to_phrase) = ($-[0], $1, $2, $3);
		my $from = &_ledger_batch_account_key($from_phrase, $accounts);
		my $to = &_ledger_batch_account_key($to_phrase, $accounts);
		next unless defined $from && defined $to && $from ne $to;
		my $fig = $money->($amt);
		next unless defined $fig;
		$add->($pos, {
			movement => 'transfer', account => $from, to_account => $to,
			transfer_amount => $fig, total => $fig, app => 'e-transfer',
			notes => "e-transfer from $from to $to",
		}, "transfer|$from|$to|$fig");
	}

	# "$1.50 e-transfer fee from libro" and "cost me a $1.50 e-transfer fee from libro".
	while ($flat =~ /(?:cost(?:\s+me)?\s+(?:a\s+)?|charged(?:\s+me)?\s+(?:a\s+)?|paid\s+(?:a\s+)?|fee\s+of\s+|(?:a|an)\s+)?\$?\s*(\d{1,9}(?:\.\d{1,2})?)\s+(?:e-?transfer|etransfer)\s+(?:fee|charge)(?:\s+(?:from|by)\s+(?:my\s+|the\s+)?([a-z][a-z0-9 '\-_]*?))?(?=\s*(?:[,.;]|$|\s+(?:and|which|from|on)\b))/g) {
		my ($pos, $amt, $from_phrase) = ($-[0], $1, $2);
		my $acct;
		if (defined $from_phrase && length $from_phrase) {
			$acct = &_ledger_batch_account_key($from_phrase, $accounts);
		}
		$acct = &_ledger_batch_account_near($mentions, $pos) unless defined $acct && length $acct;
		next unless defined $acct && length $acct;
		my $fig = $money->($amt);
		next unless defined $fig;
		my $neg = sprintf('%.2f', -(0 + $fig));
		my $vendor = $acct =~ /^libro/ ? 'libro' : $acct;
		$add->($pos, {
			movement => 'expense', account => $acct, app => 'e-transfer',
			vendor => $vendor, total => $neg, amount => $neg,
		}, "expense|e-transfer|$acct|$neg");
	}

	# A Koho Pay Later fee ("with Koho's pay later and a fee of $15").
	if ($flat =~ /\b(?:pay\s+later|pay_later|paylater)\b/) {
		my $scan_fee = sub {
			my ($pos, $amt) = @_;
			my $start = $pos > 100 ? $pos - 100 : 0;
			my $window = substr($flat, $start, 200);
			return if $window =~ /e-?transfer\s+(?:fee|charge)/i;
			return unless $window =~ /\b(?:pay\s+later|pay_later|paylater)\b/;
			my $acct = &_ledger_batch_account_near($mentions, $pos);
			return unless defined $acct && length $acct;
			my $fig = $money->($amt);
			return unless defined $fig;
			my $neg = sprintf('%.2f', -(0 + $fig));
			$add->($pos, {
				movement => 'expense', account => $acct, app => 'pay_later',
				vendor => $acct, item => 'pay_later_fee', total => $neg, amount => $neg,
			}, "expense|pay_later_fee|$acct|$neg");
		};
		while ($flat =~ /\bfee\s+(?:of\s+)?\$?\s*(\d{1,9}(?:\.\d{1,2})?)\b/g) {
			$scan_fee->($-[0], $1);
		}
		while ($flat =~ /(?:a|an)\s+\$?\s*(\d{1,9}(?:\.\d{1,2})?)\s+fee\b/g) {
			$scan_fee->($-[0], $1);
		}
		while ($flat =~ /\$?\s*(\d{1,9}(?:\.\d{1,2})?)\s+(?:dollars?\s+)?(?:pay\s+later|pay_later|paylater)\s+fee\b/g) {
			$scan_fee->($-[0], $1);
		}
	}

	return undef if scalar @events < 2;
	@events = sort { ($a->{'pos'} || 0) <=> ($b->{'pos'} || 0) } @events;
	my @steps;
	foreach my $ev ( @events ) {
		my %params = %{ $ev->{'params'} };
		# record_spend's transfer branch writes only notes; vendor/item are
		# not part of a move between accounts.
		delete @params{qw(vendor item)} if ($params{'movement'} // '') eq 'transfer';
		push @steps, { action => 'app', app => 'budget', do => 'record_spend', params => \%params };
	}
	return { action => 'program', steps => \@steps };
}

sub ledger_intent_plan {
	my ($question, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless defined $question && length "$question";
	return undef unless &ledger_write_intent($question);

	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;

	# A transfer needs both ends and one figure; this plan books one account.
	return undef if $flat =~ /\btransfer(?:red|s|ring)?\b/;

	# The tax inside the spoken figure, worked out here rather than left
	# to the model: an explicit rate ("with 13% tax") or an item's
	# remembered codes (below). A tax word with neither stays with the
	# model, which carries the account hint and can ask.
	my $no_tax = ($flat =~ /\b(?:no|without|zero|not?)\s+tax(?:es)?\b/
		|| $flat =~ /\btax[-\s]?free\b/
		|| $flat =~ /\b(?:tax\s+exempt|exempt\s+from\s+tax)\b/) ? 1 : 0;
	my $explicit_rate;
	if (!$no_tax && $flat =~ /(\d+(?:\.\d+)?)\s*%\s*tax(?:es)?\b/) {
		$explicit_rate = 0 + $1;
	}
	# "before tax" / "plus tax" / "tax on top" says the spoken figure
	# excludes tax: the tax is added on top instead of taken out of it.
	# "after tax" / "tax included" says the opposite, the inclusive
	# default, spelled out.
	my $pre_tax = (!$no_tax
		&& $flat =~ /\b(?:before\s+tax(?:es)?|pre[-\s]?tax|exclud(?:e|ing)\s+tax(?:es)?|plus\s+tax(?:es)?|plus\s+\d+(?:\.\d+)?\s*%\s*tax(?:es)?|tax\s+(?:extra|added|on\s+top)|on\s+top\s+of\s+tax(?:es)?)\b/) ? 1 : 0;
	my $after_tax = (!$no_tax && !$pre_tax
		&& $flat =~ /\b(?:after\s+tax(?:es)?|tax\s+(?:included|inclusive)|includ(?:e|ing)\s+tax(?:es)?)\b/) ? 1 : 0;
	# a bare tax word prices nothing by itself; tax phrasing with
	# remembered codes (below) may still price, or it declines there
	return undef if !$no_tax && !$pre_tax && !$after_tax && !defined $explicit_rate && $flat =~ /\btax(?:es)?\b/;

	my $movement;
	if ($flat =~ /\brefund(?:ed)?\b/) {
		return undef;
	}
	elsif ($flat =~ /\b(?:sold|sale|sell|earned|earn|income|receive[ds]?|deposit(?:ed)?|buyer)\b/) {
		$movement = 'income';
	}
	elsif ($flat =~ /\b(?:bought|buy|purchase[ds]?|spent|spend|expense|expenses|charged)\b/) {
		$movement = 'expense';
	}
	elsif ($flat =~ /\bpaid\b/) {
		$movement = ($flat =~ /\b(?:paid\s+me|was\s+paid|got\s+paid|i\s+was\s+paid)\b/) ? 'income' : 'expense';
	}
	return undef unless defined $movement && length $movement;

	my ($amount, $currency) = _ledger_amount($flat);

	# Several priced items in one breath book as one transaction whose
	# total is their sum ("600g of ground beef for $6.97, ... milk for
	# $4.69"). Tax inside each spoken price is worked out from the
	# item's remembered codes (the receipt scanner's choice, kept per
	# item) or the explicit rate; items remembered tax-off (food)
	# carry none. A remembered code the catalogue cannot price keeps
	# the turn with the model.
	my $multi = _ledger_items($flat);
	my ($item, $vendor, $app);
	my $quantity;
	my $tax_total = 0;
	my $gross_total;
	my $tax_priced = 0;
	my $single_codes;
	if (ref $multi eq 'HASH') {
		unless ($no_tax) {
			if (defined $explicit_rate) {
				my $gross = 0;
				foreach my $one (@{ $multi->{'items'} }) {
					my $calc = _ledger_tax_calc($one->{'price'},
						[{ code => 'spoken', rate => $explicit_rate }], $pre_tax ? 0 : 1);
					return undef unless defined $calc;
					$one->{'tax'} = $calc->{'tax'};
					$one->{'gross_item'} = $calc->{'total'};
					$tax_total += $calc->{'tax'};
					$gross += $calc->{'total'};
				}
				$gross_total = 0 + sprintf('%.2f', $gross);
				$tax_priced = 1;
			}
			else {
				my $gross = 0;
				foreach my $one (@{ $multi->{'items'} }) {
					my ($known, $codes) = _ledger_item_tax($one->{'name'}, $opts);
					if ($known && ref $codes eq 'ARRAY' && scalar @{$codes}) {
						my $entries = _ledger_tax_entries($codes, $opts);
						return undef unless defined $entries;
						my $calc = _ledger_tax_calc($one->{'price'}, $entries, $pre_tax ? 0 : 1);
						return undef unless defined $calc;
						$one->{'tax'} = $calc->{'tax'};
						$one->{'gross_item'} = $calc->{'total'};
						$one->{'codes'} = $codes;
						$tax_total += $calc->{'tax'};
						$gross += $calc->{'total'};
						$tax_priced = 1;
					}
					else {
						$tax_priced = 1 if $known;
						$one->{'tax'} = 0;
						$one->{'gross_item'} = $one->{'price'};
						$gross += $one->{'price'};
					}
				}
				$gross_total = 0 + sprintf('%.2f', $gross) if $pre_tax;
			}
		}
		$amount = $multi->{'total'};
		$item = join(', ', map { $_->{'label'} } @{ $multi->{'items'} });
		$vendor = _ledger_vendor($flat);
		my $seed = $multi->{'seed'};
		$seed = $multi->{'items'}[0]{'name'} unless defined $seed && length $seed;
		$app = _ledger_category($flat, $seed, $vendor, $movement, $opts);
		return undef unless defined $app && length $app;
	}
	else {
		return undef unless defined $amount && $amount > 0;
		$item = _ledger_item($flat);
		my ($qty, $noun) = _ledger_quantity($item);
		if (defined $qty) {
			$quantity = $qty;
			$item = $noun;
		}
		$vendor = _ledger_vendor($flat);
		# A shape with no item and no vendor has no category to file it under; the
		# model (with the account hint) keeps that turn and can ask.
		return undef if (!defined $item || !length $item) && (!defined $vendor || !length $vendor);
		$app = _ledger_category($flat, $item, $vendor, $movement, $opts);
		return undef unless defined $app && length $app;
		unless ($no_tax) {
			if (defined $explicit_rate) {
				my $calc = _ledger_tax_calc($amount,
					[{ code => 'spoken', rate => $explicit_rate }], $pre_tax ? 0 : 1);
				return undef unless defined $calc;
				$tax_total = $calc->{'tax'};
				$gross_total = $calc->{'total'};
				$tax_priced = 1;
			}
			else {
				my ($known, $codes) = _ledger_item_tax($item, $opts);
				if ($known && ref $codes eq 'ARRAY' && scalar @{$codes}) {
					my $entries = _ledger_tax_entries($codes, $opts);
					return undef unless defined $entries;
					my $calc = _ledger_tax_calc($amount, $entries, $pre_tax ? 0 : 1);
					return undef unless defined $calc;
					$tax_total = $calc->{'tax'};
					$gross_total = $calc->{'total'};
					$single_codes = $codes;
					$tax_priced = 1;
				}
				elsif ($known) {
					$tax_priced = 1;
				}
			}
		}
	}

	# tax phrasing ("before tax", "after tax") promises a tax figure;
	# with no rate and no remembered codes to price it, that stays
	# with the model rather than booking a wrong tax of zero
	return undef if ($pre_tax || $after_tax) && !$tax_priced;

	# per-item lines for the record route: each item then gets its own
	# purchase (expense) or sale (income) appointment, the vendor his
	# own the same way, beside the one main transaction
	my $tx_json;
	if (ref $multi eq 'HASH') {
		my @lines;
		foreach my $one (@{ $multi->{'items'} }) {
			push @lines, {
				item     => $one->{'name'},
				gross    => $one->{'gross_item'} // $one->{'price'},
				tax      => $one->{'tax'} // 0,
				codes    => $one->{'codes'},
				quantity => (defined $one->{'qty'} && length $one->{'qty'}) ? $one->{'qty'} : $one->{'count'},
				unit     => $one->{'unit'},
			};
		}
		$tx_json = _ledger_transactions_json($movement, \@lines, $vendor);
	}
	else {
		$tx_json = _ledger_transactions_json($movement, [{
			item     => $item,
			gross    => defined $gross_total ? $gross_total : $amount,
			tax      => $tax_total,
			codes    => $single_codes,
			quantity => $quantity,
		}], $vendor);
	}
	my $record_vendor = (defined $vendor && length $vendor) ? 'on' : undef;

	my $accounts = ref $opts->{'accounts'} eq 'ARRAY' ? $opts->{'accounts'} : &ledger_accounts();
	# "from libro" named the account, not a vendor: when the vendor
	# words are the named account's own words, there is no vendor here.
	# A vendor the words place with "at" stays a vendor even then:
	# "at libro ... from libro chequing" is a store and an account.
	my $named_account = _ledger_named_account($flat, $accounts);
	my $vendor_at_place = (defined $vendor && length $vendor
		&& $flat =~ /\bat\s+(?:the\s+)?\Q$vendor\E\b/) ? 1 : 0;
	if (!$vendor_at_place && defined $named_account && defined $vendor && length $vendor) {
		my %awords = map { $_ => 1 } split /[\s_]+/, lc $named_account;
		my @vwords = grep { length }
			map { $_ eq 'checking' || $_ eq 'cheque' ? 'chequing' : $_ }
			split /[^a-z0-9]+/, lc $vendor;
		$vendor = undef if scalar @vwords
			&& !grep { !$awords{$_} && $_ ne 'account' } @vwords;
	}
	my $account;
	if ($opts->{'ask_missing'}) {
		$account = $named_account;
		if (!defined $account && ref $accounts eq 'ARRAY' && @{$accounts} > 1) {
			my %parts = (
				movement => $movement, amount => $amount, item => $item, vendor => $vendor,
				app => $app, currency => $currency, when => _ledger_when($flat, $opts),
				items => (ref $multi eq 'HASH' ? $multi->{'items'} : undef),
				quantity => $quantity,
				has_tax => ($tax_total > 0 ? 'on' : 'off'), tax => $tax_total, gross => $gross_total,
				transactions => $tx_json, record_vendor => $record_vendor,
			);
			my $text = _ledger_ask_text($accounts);
			return {
				action => 'ask',
				text   => $text,
				draft  => {
					kind    => 'ledger_draft',
					app     => 'budget',
					do      => 'record_spend',
					params  => _ledger_draft_params(\%parts),
					missing => 'account',
					parts   => \%parts,
					text    => $text,
				},
				final  => 1,
			};
		}
	}
	$account = _ledger_account($flat, $opts) unless defined $account && length $account;
	return undef unless defined $account && length $account;

	my %parts = (
		account  => $account, movement => $movement, amount => $amount,
		item     => $item, vendor => $vendor, app => $app,
		currency => $currency, when => _ledger_when($flat, $opts),
		items    => (ref $multi eq 'HASH' ? $multi->{'items'} : undef),
		quantity => $quantity,
		has_tax  => ($tax_total > 0 ? 'on' : 'off'), tax => $tax_total, gross => $gross_total,
		transactions => $tx_json, record_vendor => $record_vendor,
	);
	return _ledger_action(\%parts);
}

# Turn a clear bill command into its staged budget action: pay a bill that
# is open, or record a new bill (optionally repeating). The shapes are the
# ones people speak:
#   "pay the hydro bill"
#   "pay $100 to the corner shop from cash"
#   "add a bill from hydro for $120"
#   "i owe the city $40"
# The returned plan is the executor's to stage - this plan never writes,
# and a shape without a settled vendor (or, for a new bill, an amount) is
# left to the model rather than guessed.
sub bill_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|did|do|does|can|show|tell)\b/;

	my $clean_vendor = sub {
		my ($text) = @_;
		$text = '' unless defined $text;
		$text =~ s/\$?[0-9]+(?:\.[0-9]+)?\s*(?:dollars?|bucks?)?//g;
		$text =~ s/\b(?:the|my|our|a|an|please|now|today|bill|bills|invoice|invoices|from|to|for|due|on)\b//g;
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		return $text;
	};

	# Pay an open bill: "pay the hydro bill", "pay $100 to corner shop".
	if ($flat =~ /^(?:please\s+)?pay\s+(.+)$/) {
		my $rest = $1;
		my $account_words = '';
		if ($rest =~ /\s+(?:from|with|using)\s+(.+)$/) {
			$account_words = $1;
			$rest = $`;
		}
		my ($amount, $currency) = _ledger_amount($rest);
		my $vendor = $clean_vendor->($rest);
		return undef unless length $vendor;
		my %params = (vendor => $vendor);
		if (length $account_words) {
			my $accounts = &ledger_accounts();
			my $account = _ledger_named_account($account_words, $accounts);
			return undef unless defined $account && length $account;
			$params{'account'} = $account;
		}
		$params{'amount'} = sprintf('%.2f', $amount) if defined $amount && $amount > 0;
		return {
			action => 'app', app => 'budget', do => 'pay_bill',
			params => \%params, final => 1,
		};
	}

	# Record a new bill: "add a bill from hydro for $120", "i owe city $40".
	my $rest;
	if ($flat =~ /^(?:please\s+)?(?:add|record|put down)\s+(?:a\s+|the\s+)?bill\s*(.*)$/) {
		$rest = $1;
	}
	elsif ($flat =~ /^(?:a\s+)?bill from\s+(.+)$/) {
		$rest = $1;
	}
	elsif ($flat =~ /^i owe\s+(.+)$/) {
		$rest = $1;
	}
	return undef unless defined $rest && length $rest;
	my ($amount, $currency) = _ledger_amount($rest);
	return undef unless defined $amount && $amount > 0;
	my $vendor = $clean_vendor->($rest);
	return undef unless length $vendor;
	my %params = (vendor => $vendor, total => sprintf('%.2f', $amount));
	my $app = eval { &subs::unformat_name($vendor) };
	$params{'app'} = $app if defined $app && length $app;
	if ($rest =~ /\b(every\s+(?:day|week|month|year)|daily|weekly|monthly|annually|yearly)\b/) {
		$params{'repeat'} = $1;
	}
	return {
		action => 'app', app => 'budget', do => 'record_payable',
		params => \%params, final => 1,
	};
}

# Turn a clear shopping-list command into its staged market action:
#   "add milk to my shopping list"
#   "add bread to my grocery list"
#   "remove soap from my list"
#   "move testing to my wish list"
# The returned plan is the executor's to stage - this plan never writes,
# and a shape without a settled item (or a wish-list add, whose kind the
# add route decides by due test rather than by asking) is left to the
# model rather than guessed.
sub market_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|show|read|list)\b/;

	my $clean_item = sub {
		my ($text) = @_;
		$text = '' unless defined $text;
		$text =~ s/^\s+|\s+$//g;
		$text =~ s/^(?:the|my|our|a|an|some)\s+//;
		$text =~ s/\s+(?:please|now|today)$//;
		$text =~ s/^\s+|\s+$//g;
		return $text;
	};

	# Move between the needs and the wish list.
	if ($flat =~ /\b(?:move|put|switch|change)\s+(.+?)\s+(?:to|onto|on)\s+(?:my\s+|the\s+|our\s+)?(wish\s*list|wishlist|need\s*list|needs|wants)\b/
		|| $flat =~ /\b(?:make|mark)\s+(.+?)\s+(?:a|as\s+a|as)\s+(want|need)\b/) {
		my $text = $clean_item->($1);
		my $kind = $2;
		return undef unless length $text;
		$kind = 'want' if $kind =~ /wish|want/;
		$kind = 'need' if $kind =~ /need/;
		return undef unless $kind =~ /^(?:need|want)$/;
		return {
			action => 'app', app => 'market', do => 'set_kind',
			params => { text => $text, kind => $kind }, final => 1,
		};
	}

	# An explicit wish-list add is left to the model: the add route decides
	# the kind by the due test, so a plan here could not honour the wish.
	return undef if $flat =~ /\bwish\s*list\b|\bwishlist\b/;

	# Add to the list (auto-classified need or want by the due test).
	if ($flat =~ /^(?:please\s+)?(?:add|put)\s+(.+?)\s+(?:to|on|onto)\s+(?:my\s+|the\s+|our\s+)?(?:(.+?)\s+)?(?:shopping\s+)?list\s*[.!]*$/) {
		my $text = $clean_item->($1);
		return undef unless length $text;
		my %params = (text => $text);
		my $list = $2;
		if (defined $list && $list =~ /\S/ && $list ne 'shopping') {
			my $key = eval { &subs::unformat_name($list) };
			$params{'list'} = $key if defined $key && length $key;
		}
		return {
			action => 'app', app => 'market', do => 'add_item',
			params => \%params, final => 1,
		};
	}

	# Remove from the list.
	if ($flat =~ /^(?:please\s+)?(?:remove|delete|take)\s+(.+?)\s+(?:from|off)\s+(?:my\s+|the\s+|our\s+)?(?:shopping\s+)?(?:\w+\s+)?list\s*[.!]*$/) {
		my $text = $clean_item->($1);
		return undef unless length $text;
		return {
			action => 'app', app => 'market', do => 'remove_item',
			params => { text => $text }, final => 1,
		};
	}

	return undef;
}

# Turn a clear till command into its staged store action:
#   "ring up testing"
#   "ring up 2 testing for $5"
#   "complete the sale cash $20"
# The returned plan is the executor's to stage - this plan never writes.
# The item must settle on one catalogue row (or carry a spoken price) and
# a read question never becomes a plan, so an ambiguous ring is left to
# the model rather than rung at a guessed price.
sub store_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $parsed = eval { &subs::_guide_store_command_parse("$question") };
	return undef unless ref $parsed eq 'HASH' && length($parsed->{'do'} // '');
	return {
		action => 'app', app => 'store', do => $parsed->{'do'},
		params => (ref $parsed->{'params'} eq 'HASH' ? $parsed->{'params'} : {}),
		final => 1,
	};
}

# Turn a clear office create or export command into its staged office_app
# action:
#   "create a spreadsheet called testing budget"
#   "make a presentation titled house plans"
#   "export the testing budget spreadsheet as csv"
# The returned plan is the executor's to stage - this plan never writes.
# Editing a document's body, typing into the editor, and importing a file
# by path stay the model's and the editor's: they need a live editor or a
# filesystem path the spoken words do not settle, so they decline here
# rather than staging a guess. An export stages only when the named
# spreadsheet resolves to exactly one stored document.
sub office_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef unless length $flat;
	# Reads never become writes, and notes and tasks are not documents.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|show|read|list|search|find)\b/;
	return undef if $flat =~ /\b(?:notes?|tasks?|to-dos?)\b/;
	return undef if $flat =~ /\b(?:e-?mails?|inbox|news|headlines?)\b/;
	# Body editing and file imports stay with the model and the editor.
	return undef if $flat =~ /\b(?:import|edit|type|write|add|put|insert|change|fix|rename|move a row|delete a row)\b.*\b(?:in|into|to|it|the document|the spreadsheet|the deck|the presentation)\b/;
	return undef if $flat =~ /\bimport\b/;

	my $kind_of = sub {
		my ($words) = @_;
		return 'sheet' if $words =~ /\b(?:spreadsheet|sheet)s?\b/;
		return 'slides' if $words =~ /\b(?:decks?|presentations?|slides?)\b/;
		return 'writer' if $words =~ /\bwriter\b/;
		return undef;
	};
	my $clean_title = sub {
		my ($text) = @_;
		$text = '' unless defined $text;
		$text =~ s/^\s+|\s+$//g;
		$text =~ s/^(?:the|my|our|a|an)\s+//;
		$text =~ s/\s+(?:please|now|today)$//;
		$text =~ s/[.!]+$//;
		$text =~ s/^\s+|\s+$//g;
		return $text;
	};

	# Create a blank document of a named kind, with a named title.
	if ($flat =~ /^(?:please\s+)?(?:create|make|new|start)(?:\s+a\s+|\s+an\s+|\s+the\s+|\s+)(.+?)\s*[.!]*$/) {
		my $rest = $1;
		my $kind = $kind_of->($rest);
		if (defined $kind) {
			my $title;
			$title = $1 if $rest =~ /\b(?:called|titled|named)\s+(.+)$/;
			if (!defined $title) {
				my $scratch = $rest;
				$scratch =~ s/^(?:blank\s+|new\s+)?(?:office\s+)?(?:writer(?:\s+documents?|\s+pages?)?|spreadsheet|sheet|deck|presentation|slides?|document)\s*//;
				$title = $scratch if $scratch =~ /\S/;
			}
			return undef unless defined $title;
			$title = $clean_title->($title);
			return undef unless length $title;
			return {
				action => 'app', app => 'office_app', do => 'create',
				params => { kind => $kind, title => $title }, final => 1,
			};
		}
	}
	# "new spreadsheet" and friends with no title stay the model's: a
	# blank ribbon document is the editor's own New, not a guess here.

	# Export one named spreadsheet as CSV or TSV text. The export route
	# takes a uuid, so the title must resolve to exactly one stored
	# spreadsheet; anything else declines rather than staging a guess.
	if ($flat =~ /^(?:please\s+)?export\s+(.+?)\s*[.!]*$/) {
		my $rest = $1;
		my $format = 'csv';
		$format = $1 if $rest =~ /\bas\s+(csv|tsv)\b/;
		my $title = $rest;
		$title =~ s/\s+as\s+(?:csv|tsv)$//;
		$title =~ s/\s+(?:spreadsheet|sheet|document)$//;
		$title = $clean_title->($title);
		return undef unless length $title;
		my $rows = eval {
			&subs::db_query(
				"select uuid, kind from office_document where lower(title) = lower(?) limit 2",
				$title,
			)->hashes;
		} || [];
		$rows = [@{ $rows }] if ref $rows;
		return undef unless ref $rows eq 'ARRAY' && @{$rows} == 1;
		return undef unless (($rows->[0]->{'kind'} // '') eq 'sheet');
		my $uuid = $rows->[0]->{'uuid'} // '';
		return undef unless length $uuid;
		return {
			action => 'app', app => 'office_app', do => 'export',
			params => { uuid => $uuid, format => $format }, final => 1,
		};
	}

	return undef;
}

# Turn a clear player command into its staged music action:
#   "set the output to the kitchen speaker"
#   "set the equalizer preset to rock"
#   "bypass effect 2"
#   "seek to 50 percent"
# The returned plan is the executor's to stage - this plan never writes,
# and every shape the older lanes already own is left to them: bare and
# named transport, time and delta seeks (media_intent_plan), volume
# (the sound app), gallery and episode shapes (the media tool), and any
# read question (music_query and the voice funnel parsers). An output or
# effect that does not settle on the house's own list declines rather
# than guessing.
sub music_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|read|list)\b/;
	# "Show the captions" is the one show shape that is a command.
	return undef if $flat =~ /^show\b/ && $flat !~ /\b(?:subtitles?|captions?)\b/;
	# Volume is the sound app's; a normalization command may say the word.
	return undef if $flat =~ /\bvolume\b/ && $flat !~ /\bnormali[sz]/;
	return undef if $flat =~ /\bphotos?\b|\bgallery\b|\bepisodes?\b|\bdrawings?\b/;
	return undef if $flat =~ /\bpictures?\b/ && $flat !~ /\bpicture\s+(?:preset|quality)\b/;
	# Bare and named transport belong to the transport and play_music
	# lanes; the time and delta seeks belong to media_intent_plan above.
	return undef if $flat =~ /^(?:play|pause|resume|stop|toggle|next|previous|prev)\b/
		&& $flat !~ /\b(?:through|to)\b.*\bspeakers?\b/;
	return undef if $flat =~ /\bseek\b/ && $flat !~ /\bpercent\b/;

	my $plan = sub {
		my ($do, $params) = @_;
		return { action => 'app', app => 'music', do => $do, params => $params, final => 1 };
	};

	# Seek to a percent of the track: the one absolute form the transport
	# intent above does not speak.
	if ($flat =~ /^(?:seek|jump|go)\s+(?:to\s+)?(\d+(?:\.\d+)?)\s*(?:percent|%)\s*(?:through|of|into)?\s*(?:the\s+)?(?:music|track|song|video|player)?$/) {
		my $percent = $1;
		return undef unless $percent >= 0 && $percent <= 100;
		return $plan->('transport', { action => 'seek_percent', percent => 0 + $percent });
	}

	# The output: the place must settle on exactly one listed output.
	if ($flat =~ /^(?:set|switch|change)\s+(?:the\s+)?(?:output|speaker)\s+to\s+(.+)$/
		|| $flat =~ /^(?:play|send|route|pipe|put)\s+(?:the\s+)?(?:music|sound|audio|song|track)?\s*(?:through|to|on|into)\s+(?:the\s+)?(.+?)(?:\s+speakers?|\s+sound|\s+stereo|\s+audio)?$/
		|| $flat =~ /^use\s+(?:the\s+)?(.+?)(?:\s+speakers?)?$/) {
		my $place = $1;
		$place =~ s/\s+(?:speakers?|sound|stereo|audio|system|room)$//;
		$place =~ s/^the\s+//;
		$place =~ s/^\s+|\s+$//g;
		return undef unless length $place;
		# The Music window's own output catalogue, from its sources: this
		# machine, the server, and every peer row (t/49 keeps this file
		# from calling the Manager helpers that read the same list).
		my $catalogue = eval {
			my @rows;
			my $me = eval { &subs::machine_name() } || 'This machine';
			push @rows, { key => 'me', label => $me . ' (internal speaker)' };
			push @rows, { key => 'srv', label => 'Server' };
			my $self = eval { &subs::signatorial_designer() } || '';
			my $peers = eval { &subs::remote_machine_lister() } || [];
			$peers = [] unless ref $peers eq 'ARRAY';
			foreach my $rm (@{$peers}) {
				next unless ref $rm eq 'HASH';
				next if (($rm->{'hostname'} || '') eq 'me' && ($rm->{'ip'} || '') eq '127.0.0.1');
				next if $self && (($rm->{'signatorial'} || '') eq $self);
				my $key = $rm->{'fqdn'} || $rm->{'ip'} || '';
				next unless length $key;
				next if $key =~ /^(?:127\.|localhost$|\[?::1\]?$)/i;
				my $label = eval { &subs::device_hostname_better($rm->{'hostname'}, '', $rm->{'fqdn'}) } || $rm->{'hostname'} || $key;
				push @rows, { key => $key, label => $label };
			}
			return \@rows;
		};
		my $want = lc $place;
		$want =~ s/[^a-z0-9]+/ /g;
		$want =~ s/^\s+|\s+$//g;
		my @hits;
		foreach my $out (@{$catalogue}) {
			next unless ref $out eq 'HASH' && length($out->{'key'} // '');
			foreach my $word (($out->{'key'} // ''), ($out->{'label'} // '')) {
				my $key = lc $word;
				$key =~ s/[^a-z0-9]+/ /g;
				$key =~ s/^\s+|\s+$//g;
				if (length $key && ($key eq $want || index($key, $want) >= 0)) {
					push @hits, $out->{'key'};
					last;
				}
			}
		}
		my %seen;
		@hits = grep { !$seen{$_}++ } @hits;
		return undef unless @hits == 1;
		return $plan->('output', { output => $hits[0] });
	}

	# Subtitles and normalization.
	if ($flat =~ /\bsubtitles?\b|\bcaptions?\b/) {
		return undef unless $flat =~ /^(?:turn|put|show|switch|enable|disable|hide|get)\b/;
		my $on = $flat =~ /\b(?:off|disable|hide|without|no)\b/ ? 0 : 1;
		return $plan->('subtitles', { setting => 'subtitles', value => ($on ? 'showing' : 'hidden') });
	}
	if ($flat =~ /\bnormali[sz]\w*\b/) {
		return undef unless $flat =~ /^(?:turn|switch|enable|disable|make|set)\b/;
		my $on = $flat =~ /\b(?:off|disable|without)\b/ ? 0 : 1;
		return $plan->('normalize', { setting => 'normalize', value => ($on ? 'mild' : 'off') });
	}

	# Full screen and theatre.
	if ($flat =~ /\bfull\s*-?\s*screen\b|\bfill\s+the\s+screen\b/) {
		return undef unless $flat =~ /^(?:go|enter|make|put|switch|exit|leave|take|bring)\b/ || $flat =~ /^full\s*-?\s*screen\b/;
		# A named app or window is the window manager's ("put the
		# intelligence app in full screen"). "video full screen" without
		# "fill the screen" is the visible video's own full screen; the
		# player keeps "fill the screen" and its own music words.
		return undef if $flat =~ /\b(?:app|application|window)\b/;
		return undef if $flat =~ /\bvideo\b/ && $flat !~ /\bfill\s+the\s+screen\b/ && $flat !~ /\bmusic\b/
			&& ($flat =~ /\b(?:the|this|that)\s+video\b/ || $flat =~ /^(?:make|fullscreen|full\s*-?\s*screen|exit|leave|close|take|bring)\b/);
		my $on = $flat =~ /\b(?:exit|leave|off|out\s+of)\b/ ? 0 : 1;
		return $plan->('fullscreen', { value => ($on ? '1' : '0') });
	}
	if ($flat =~ /\btheatr[ea]\b/) {
		# "Theatre mode" is the Music window's list-view control wording,
		# a page press when controls are attached, not this command.
		return undef if $flat =~ /\btheatr[ea]\s+mode\b/;
		return undef unless $flat =~ /^(?:switch|put|turn|enter|go|leave|exit|bring|take)\b/;
		my $on = $flat =~ /\b(?:off|leave|exit|out)\b/ ? 0 : 1;
		return $plan->('theatre', { value => ($on ? 'on' : 'off') });
	}

	# The video enhancement preset and picture quality.
	if ($flat =~ /^(?:set|switch|change)\s+(?:the\s+)?(?:video|picture)(?:\s+(?:enhancement|preset))?\s+to\s+(off|clean|hd|cinema)\b/) {
		return $plan->('video_enhance', { preset => $1 });
	}
	if ($flat =~ /^(?:set|switch|change)\s+(?:the\s+)?(?:picture\s+)?quality\s+to\s+(720p|1080p|2160p|4320p)\b/) {
		return $plan->('video_enhance', { quality => $1 });
	}

	# The equalizer: a preset, or one band boosted or cut.
	if ($flat =~ /^(?:set|switch|change)\s+(?:the\s+)?equali[sz]er(?:\s+preset)?\s+to\s+(flat|rock|pop|jazz|classical|vocal|bass)\b/) {
		return $plan->('equalizer', { preset => $1 });
	}
	if ($flat =~ /^(?:boost|raise|increase)\s+(?:the\s+)?(\d+)\s*(?:hz|khz)?(?:\s+band)?\s+(?:by\s+)?([+-]?\d+(?:\.\d+)?)\s*(?:db)?$/
		|| $flat =~ /^(?:cut|lower|decrease)\s+(?:the\s+)?(\d+)\s*(?:hz|khz)?(?:\s+band)?\s+(?:by\s+)?(\d+(?:\.\d+)?)\s*(?:db)?$/) {
		my ($band, $gain) = ($1, $2);
		$gain = '-' . $gain if $flat =~ /^cut\b/ && $gain !~ /^-/;
		$band = 0 + $band;
		$band *= 1000 if $flat =~ /\d\s*khz\b/;
		return $plan->('equalizer', { band => $band, gain => 0 + $gain });
	}

	# The effects rack: bypass, un-bypass, remove, add, or set a control.
	if ($flat =~ /^(?:bypass|disable)\s+(?:effect\s+)?(\d+)$/) {
		return $plan->('effect', { mode => 'bypass', index => 0 + $1, bypass => '1' });
	}
	if ($flat =~ /^(?:un-?bypass|enable)\s+(?:effect\s+)?(\d+)$/) {
		return $plan->('effect', { mode => 'bypass', index => 0 + $1, bypass => '0' });
	}
	if ($flat =~ /^remove\s+(?:effect\s+)?(\d+)$/) {
		return $plan->('effect', { mode => 'remove', index => 0 + $1 });
	}
	if ($flat =~ /^add\s+(?:a\s+|an\s+|the\s+)?([a-z][a-z ]*?)\s+effect$/) {
		my $name = $1;
		$name =~ s/^\s+|\s+$//g;
		return undef unless length $name;
		return $plan->('effect', { mode => 'add', name => $name });
	}
	if ($flat =~ /^set\s+(?:effect\s+)?(\d+)\s+([a-z][a-z ]*?)\s+to\s+(\d+(?:\.\d+)?)$/) {
		return $plan->('effect', { mode => 'set', index => 0 + $1, control => $2, value => 0 + $3 });
	}

	return undef;
}

# Turn a clear relationship command into its staged people action:
#   "make testing a friend"
#   "set testing's relationship to stranger"
#   "mark testing as an enemy"
# The returned plan is the executor's to stage - this plan never
# writes. The people app action (people/friend) is the one staged
# write the People panel already offers the Guide, and it stages only
# when the named person settles on exactly one roster entry, so a
# guessed person is never reclassified. Creating a person has no
# staged app action - the panel and Relational make people - and
# editing contact lines, birthdays, roles or till access likewise
# stay with the panel, so those shapes decline here rather than
# inventing a write. Read questions stay with people_query.
sub people_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|show|read|list|tell)\b/;
	# The relational board is not this panel, and a role or PIN change
	# is the panel's own editor, never this staged action.
	return undef if $flat =~ /\brelational\b|\bboard\b|\brole\b/;
	return undef if $flat =~ /\b(?:edit|update|change)\b.*\b(?:phone|email|birthday|contact|address|pin|tag)\b/;
	return undef if $flat =~ /'s\s+(?:phone|email|birthday|address|(?:till\s+)?pin|tag)\b/ && $flat !~ /relationship/;

	my ($name, $value);
	if ($flat =~ /^(?:make|mark)\s+(.+?)\s+(?:a\s+|an\s+|as\s+an?\s+|as\s+a\s+)?(friend|stranger|enemy)$/
		|| $flat =~ /^set\s+(?:the\s+)?(.+?)'s\s+relationship\s+to\s+(friend|stranger|enemy)$/
		|| $flat =~ /^(?:change|update)\s+(?:the\s+)?(.+?)'s\s+relationship\s+to\s+(friend|stranger|enemy)$/) {
		($name, $value) = ($1, $2);
	}
	return undef unless defined $name && defined $value && $value =~ /^(?:friend|stranger|enemy)$/;
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/^the\s+//;
	$name =~ s/\s+(?:please|now)$//;
	return undef unless length $name;
	my $entry = eval { &subs::_guide_people_find_one($name) };
	return undef unless ref $entry eq 'HASH' && length($entry->{'app'} // '');
	return {
		action => 'app', app => 'people', do => 'friend',
		params => { app => $entry->{'app'}, source => 'people', value => $value },
		final => 1,
	};
}

# Synth commands decline here, deliberately: there is no staged synth
# app action to route a preset choice or a knob turn to. The Synth
# window's chosen sound and patch live in that window (in-memory state
# and localStorage), and the server-side patch route is the Studio
# engine's, sounding only while its transport plays - staging either
# from here would be inventing a write. So every shape declines and is
# left to the model and the Synth panel itself: preset selects, named
# control sets in or out of range, octave, arpeggiator, sequencer, mono
# and MIDI shapes alike, as do the neighbours' own lanes (playback,
# Studio transport and pedals, volume). Reads settle in synth_query.
sub synth_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	return undef unless length $flat;
	# No staged synth action exists for any of these, in range or out.
	return undef if $flat =~ /\b(?:synth|synthesi[sz]er|preset|patch)\b/
		&& $flat =~ /^(?:set|turn|switch|change|load|select|choose|use|make|put|raise|lower|boost|cut)\b/;
	return undef if $flat =~ /^(?:set|turn|switch|change|load|select|choose|use|make|put|raise|lower)\b.*\b(?:cutoff|resonance|attack|decay|sustain|release|detune|lfo|drive|octave|arpeggiator|sequencer|mono|glide)\b/;
	return undef if $flat =~ /\bvolume\b|\bstudio\b|\btransport\b|\bpedals?\b/;
	return undef;
}

# Turn a clear leave/arrive duty command into its staged travel action:
#   "stop the music when I leave home"
#   "when I leave the house, turn the music off"
#   "start the testing app when I arrive at testing"
# The returned plan is the executor's to stage - this plan never writes,
# and every shape the older lanes already own is left to them: reads
# (travel_query and the voice funnel parsers), open-the-map commands
# (show_place), weather at a place, a person's visits, and any duty whose
# app, verb or ground does not settle on the house's own rows. The ground
# is a measured place's own plate, read from its settings row - never an
# invented fix - with the route's own 200 m reach when none is named.
sub travel_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	$flat =~ s/,\s*$//;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|where|who|why|is|are|was|were|read|list|show|open)\b/;
	return undef if $flat =~ /^when did\b/;
	return undef if $flat =~ /\bweather\b|\bforecast\b|\btemperature\b|\brain\b|\bsnow\b/;
	return undef if $flat =~ /\bwhen did i last (?:see|seen|visit)\b|\blast seen\b/;
	# A departure or arrival must be named: without one there is no ground
	# for a duty, and an ordinary app command keeps its own lane.
	return undef unless $flat =~ /\b(?:leave|leaving|arrive|arriving|get home|head out|go out)\b/;

	# The trigger clause and the place it names, if any.
	my $placement;
	my $ground;
	if ($flat =~ /\b(?:when|if|after|as soon as)\s+i\s+(leave|leaving|arrive|arriving)(?:\s+(?:the|my)\s+(house|home))?(?:\s+(?:at\s+)?(.+?))?(?:\s*,?\s+(?:please\s+)?(?:stop|start|record|turn|play|switch)\b.*|$)/) {
		my ($trigger_kind, undef, $named_ground) = ($1, $2, $3);
		$placement = ($trigger_kind =~ /^leav/ ? 'outside' : 'within');
		$ground = $named_ground;
	}
	elsif ($flat =~ /\b(?:stop|start|record|turn|play|switch)\b.*\bwhen\s+i\s+(leave|leaving|arrive|arriving)(?:\s+(?:the|my)\s+(house|home))?(?:\s+(?:at\s+)?(.+?))?\s*$/) {
		my ($trigger_kind, undef, $named_ground) = ($1, $2, $3);
		$placement = ($trigger_kind =~ /^leav/ ? 'outside' : 'within');
		$ground = $named_ground;
	}
	elsif ($flat =~ /\bhead(?:ing|s)?\s+out\b|\bgo(?:es|ing)?\s+out\b|\bget\s+home\b/) {
		$placement = $flat =~ /\bget\s+home\b/ ? 'within' : 'outside';
	}
	return undef unless defined $placement && length $placement;
	$ground = '' unless defined $ground;
	$ground =~ s/\s+(?:stop|start|record|turn|play|switch)\b.*$//;
	$ground =~ s/^(?:the|a|an)\s+//;
	$ground =~ s/^\s+|\s+$//g;
	$ground = '' if $ground =~ /^(?:home|house)$/;

	# The app and its verb, read the way the spoken duty lane reads them.
	my ($action, $noun) = ('', '');
	if ($flat =~ /\b(?:turn|switch)\s+(?:the\s+|my\s+)?(.+?)\s+(off|on)\b/) {
		$noun = $1;
		$action = ($2 eq 'on') ? 'start' : 'stop';
	}
	elsif ($flat =~ /\bstop\s+(?:the\s+|my\s+)?(.+?)(?:\s+when|\s+if|\s+after|\s+as\s+soon|,|$)/) {
		($action, $noun) = ('stop', $1);
	}
	elsif ($flat =~ /\b(?:start|play)\s+(?:the\s+|my\s+)?(.+?)(?:\s+when|\s+if|\s+after|\s+as\s+soon|,|$)/) {
		($action, $noun) = ('start', $1);
	}
	elsif ($flat =~ /\brecord\s+(?:the\s+|my\s+)?(.+?)(?:\s+when|\s+if|\s+after|\s+as\s+soon|,|$)/) {
		($action, $noun) = ('record', $1);
	}
	return undef unless length $action && defined $noun;
	$noun = '' unless defined $noun;
	$noun =~ s/\bwhen i\b.*$//;
	$noun =~ s/\s+$//;
	$noun = '' if $noun =~ /^(?:home|house|it)$/;
	return undef unless length $noun;
	my $app = eval { &subs::unformat_name($noun) } || '';
	$app =~ s/\s+/_/g;
	return undef unless length $app && $app =~ /^[a-z][a-z0-9_]*$/;
	return undef if $app eq 'volume';

	# The ground: the named measured place's own plate, else the house's.
	# A name that settles on no plate, or on two, declines rather than
	# guessing a fix.
	my $plate;
	if (length $ground) {
		my $rows = eval {
			&subs::db_query("select app, value from settings where setting = 'home_plate' and value like '%latitude%' limit 400")->hashes;
		} || [];
		my @candidates;
		foreach my $row (@{$rows}) {
			next unless ref $row eq 'HASH' && defined $row->{'app'} && length $row->{'app'};
			my $candidate = eval { Mojo::JSON::decode_json($row->{'value'} // '') } || {};
			next unless ref $candidate eq 'HASH';
			my $anchor = eval { &subs::plate_anchor($candidate) };
			next unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
			push @candidates, { app => $row->{'app'}, plate => $candidate, lat => $anchor->{'lat'}, lon => $anchor->{'lon'} };
		}
		my $key = lc $ground;
		$key =~ s/[^a-z0-9]+/ /g;
		$key =~ s/^\s+|\s+$//g;
		my @hits;
		foreach my $candidate (@candidates) {
			my $name = lc((eval { &subs::format_name($candidate->{'app'}) }) || $candidate->{'app'});
			$name =~ s/[^a-z0-9]+/ /g;
			$name =~ s/^\s+|\s+$//g;
			my $appkey = lc $candidate->{'app'};
			$appkey =~ s/[^a-z0-9]+/ /g;
			$appkey =~ s/^\s+|\s+$//g;
			push @hits, $candidate if $name eq $key || $appkey eq $key;
		}
		if (!@hits) {
			foreach my $candidate (@candidates) {
				my $name = lc((eval { &subs::format_name($candidate->{'app'}) }) || $candidate->{'app'});
				$name =~ s/[^a-z0-9]+/ /g;
				$name =~ s/^\s+|\s+$//g;
				push @hits, $candidate if length $name && length $key && (index($name, $key) >= 0 || index($key, $name) >= 0);
			}
		}
		return undef unless @hits == 1;
		$plate = { latitude => 0 + $hits[0]->{'lat'}, longitude => 0 + $hits[0]->{'lon'} };
	}
	else {
		my $row = eval {
			&subs::db_query(
				"select value from settings where setting = 'home_plate' and app in ('home','me','house') and value is not null and value != '' order by case app when 'home' then 0 when 'me' then 1 else 2 end, cast(server_time as integer) desc limit 1"
			)->hashes->[0];
		};
		return undef unless $row && defined $row->{'value'} && length $row->{'value'};
		my $candidate = eval { Mojo::JSON::decode_json($row->{'value'}) };
		return undef unless ref $candidate eq 'HASH' && %{$candidate};
		my $anchor = eval { &subs::plate_anchor($candidate) };
		return undef unless $anchor && defined $anchor->{'lat'} && defined $anchor->{'lon'};
		$plate = { latitude => 0 + $anchor->{'lat'}, longitude => 0 + $anchor->{'lon'} };
	}

	return {
		action => 'app', app => 'travel', do => 'leave_duty',
		params => {
			app => $app, action => $action, placement => $placement,
			latitude => $plate->{'latitude'}, longitude => $plate->{'longitude'},
			radius => 200,
		},
		final => 1,
	};
}

# Turn a clear studio transport command into its staged studio action:
#   "start the studio transport"
#   "stop studio"
#   "seek the studio transport to 12 seconds"
#   "measure the studio latency on pipewire"
# The returned plan is the executor's to stage - this plan never writes,
# and every shape names the studio outright, so bare play/stop and the
# music player's own transport stay with their lanes. Only the actions
# the Studio already declares in app_actions.jawncode stage here
# (transport and latency; last_song is a read): an effect or pedal
# control command has no staged action - the panel owns the board - and
# a tempo, gain or time-signature change declines too, because the
# transport route's update gate requires a clips or master change
# beside it, so a values-only tempo update would be refused. Measuring
# the latency names its backend, as the staged action requires.
sub studio_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	$flat =~ s/,\s*$//;
	return undef unless length $flat;
	# The studio must be named: bare transport belongs to the media and
	# transport lanes, and the music player is music_intent_plan's.
	return undef unless $flat =~ /\bstudio\b/;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|read|list|show|tell|load)\b/;
	# The neighbours' shapes: volume (the sound app), the music
	# player's queue and outputs, synth presets (the Synth panel),
	# gallery and episode shapes, and engine-heavy panel work.
	return undef if $flat =~ /\bvolume\b/;
	return undef if $flat =~ /\bqueue\b|\boutputs?\b|\bspeakers?\b/;
	return undef if $flat =~ /\bsynth\b|\bpresets?\b.*\bsynth\b|\bpatches?\b/;
	return undef if $flat =~ /\bphotos?\b|\bgallery\b|\bepisodes?\b/;
	return undef if $flat =~ /\b(?:record|export|bounce|render|take|drums?|save|delete)\b/;
	# No staged effect action is declared: the pedalboard is the panel's.
	return undef if $flat =~ /\b(?:pedalboards?|pedals?|effects?|bypass|un-?bypass|stomp)\b/;
	# A values-only tempo, gain or signature update is refused by the
	# transport route's own gate; the panel makes those changes.
	return undef if $flat =~ /\b(?:bpm|tempo|gain|time\s+signature|beats?\s+(?:per|to)\s+(?:the\s+)?bar)\b/;

	my $plan = sub {
		my ($do, $params) = @_;
		return { action => 'app', app => 'studio', do => $do, params => $params, final => 1 };
	};

	# Start and stop the studio transport.
	if ($flat =~ /^(?:start|play|restart|resume)\s+(?:the\s+)?studio(?:\s+transport)?$/
		|| $flat =~ /^studio\s+(?:transport\s+)?(?:start|play|restart|resume)$/) {
		return $plan->('transport', { action => 'start' });
	}
	if ($flat =~ /^(?:stop|halt)\s+(?:the\s+)?studio(?:\s+transport)?$/
		|| $flat =~ /^studio\s+(?:transport\s+)?(?:stop|halt)$/) {
		return $plan->('transport', { action => 'stop' });
	}

	# Seek to a second on the studio timeline.
	my $position;
	$position = $1 if $flat =~ /^seek\s+(?:the\s+)?studio(?:\s+transport)?\s+to\s+(\d+(?:\.\d+)?)\s*(?:seconds?|secs?)?$/;
	$position = $1 if !defined $position && $flat =~ /^studio\s+(?:transport\s+)?seek\s+to\s+(\d+(?:\.\d+)?)\s*(?:seconds?|secs?)?$/;
	$position = $1 if !defined $position && $flat =~ /^(?:go|jump)\s+to\s+(\d+(?:\.\d+)?)\s*(?:seconds?|secs?)?\s+in\s+(?:the\s+)?studio(?:\s+transport)?$/;
	if (defined $position) {
		return undef unless $position >= 0;
		return $plan->('transport', { action => 'seek', position => 0 + $position });
	}

	# Measure the round-trip latency, on a named backend only.
	my $backend;
	$backend = $1 if $flat =~ /^(?:measure|check|run|test)\s+(?:the\s+)?studio\s+latency(?:\s+on\s+(alsa|pipewire|jack))?$/;
	$backend = $1 if !defined $backend && $flat =~ /^studio\s+latency\s+(?:measure|check|run|test)(?:\s+on\s+(alsa|pipewire|jack))?$/;
	return $plan->('latency', { backend => $backend }) if defined $backend && length $backend;

	return undef;
}

# Turn a clear phone command into its staged phone action:
#   "call testing"
#   "dial 5199188319"
#   "turn call screening on"
#   "call back the last missed call"
# The returned plan is the executor's to stage (confirm-gated by the phone
# app action itself) - this plan never writes and never places a call.
# A named person resolves only through the phone's own contact helper
# (subs::contact_for_name); a name or number that does not settle declines
# rather than guessing one. Texting stays with the chat lane, who a person
# is stays with People, reads stay with phone_query and the fast path, and
# arming the gateway for one screened call stays with its own action.
sub phone_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|read|list|show|check|tell)\b/;
	# Texting is the chat lane's, never a dial.
	return undef if $flat =~ /\b(?:text|message|chat|sms)\b/;
	# People owns who a person is; a dial target is not that question.
	return undef if $flat =~ /\bwho\s+is\b|\broster\b|\bcontacts?\b/;
	# Arming the gateway for the next call is its own staged action.
	return undef if $flat =~ /^arm\b|\breceptionist\b|\bgateway\b/;

	# The screening switch: the declared start_screening toggle, on or off.
	if ($flat =~ /\bscreening\b/ && $flat =~ /\b(?:turn|switch|start|stop|enable|disable)\b/) {
		my $enabled;
		if ($flat =~ /\b(?:on|start|enable)\b/) {
			$enabled = '1';
		}
		elsif ($flat =~ /\b(?:off|stop|disable)\b/) {
			$enabled = '0';
		}
		return undef unless defined $enabled;
		return {
			action => 'app', app => 'phone', do => 'start_screening',
			params => { enabled => $enabled },
			final => 1,
		};
	}
	return undef if $flat =~ /\bscreening\b/;

	# Calling a missed caller back is a staged dial of the newest missed
	# number the Recent rows settle on - never a guess, and no missed call
	# means no plan.
	if ($flat =~ /^call\s+back\b/ || $flat =~ /^return\s+(?:the\s+)?missed\s+call\b/) {
		return undef unless $flat =~ /\bmissed\b/ || $flat =~ /^call\s+back\s+(?:him|her|them|whoever|the missed caller)?\s*$/;
		my $rows = eval { &subs::_guide_phone_rows('') } || [];
		my ($missed) = grep { ($_->{'type'} // '') eq 'cancel' } @{$rows};
		return undef unless $missed && length($missed->{'account'} // '');
		my $number = $missed->{'account'};
		$number =~ s/[^\d+#*]//g;
		return undef unless length $number;
		return {
			action => 'app', app => 'phone', do => 'dial',
			params => { number => $number },
			final => 1,
		};
	}

	# Dial a named number, or a named person the house has a number for.
	my $target;
	if ($flat =~ /^(?:call|dial|ring|phone)\s+(.+)$/) {
		$target = $1;
	}
	return undef unless defined $target && length $target;
	$target =~ s/^(?:the\s+)//;
	$target =~ s/\s+$//;
	return undef if $target =~ /^(?:me|back|him|her|them|it|the phone)$/;
	# An explicit number: digits the person actually said. Fewer than seven
	# digits is not a number we may dial.
	if ($target =~ /^\+?[\d\s().#*-]+$/) {
		my $number = $target;
		$number =~ s/[^\d+#*]//g;
		my $digits = $number;
		$digits =~ s/\D+//g;
		return undef unless length $digits >= 7;
		return {
			action => 'app', app => 'phone', do => 'dial',
			params => { number => $number },
			final => 1,
		};
	}
	# A person's name: only the house's own contact line settles it.
	my $number = eval { &subs::contact_for_name($target, 'phone') } || '';
	$number =~ s/[^\d+#*]//g;
	return undef unless length $number;
	return {
		action => 'app', app => 'phone', do => 'dial',
		params => { number => $number, person => $target },
		final => 1,
	};
}

# Turn a clear chat command into its staged chat action:
#   "send Testing a text saying hello there"
#   "text Testing saying see you at noon"
#   "send a chat to Testingser saying on my way"
#   "read Testings's texts aloud"
#   "stop reading Testings's texts aloud"
# The returned plan is the executor's to stage - this plan never writes
# and never sends: it only returns the staged app action for the executor
# to confirm and run through its route. A send stages only when the named
# person settles on exactly one roster entry with a phone line and the
# words are carried in the command; an ambiguous or unknown recipient, or
# missing words, declines. Email, pen-room and phone-call shapes are not
# this lane (email_query/mail, pen, and the phone app own them), and read
# questions stay with chat_query.
sub chat_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $raw = "$question";
	$raw =~ s/\s+/ /g;
	$raw =~ s/^\s+|\s+$//g;
	$raw =~ s/^(?:please\s+|can\s+you\s+|could\s+you\s+|would\s+you\s+|will\s+you\s+)//i;
	$raw =~ s/\s*(?:please|now)\s*[.!]*\s*$//i;
	my $flat = lc $raw;
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/[.!]+\s*$//;
	return undef unless length $flat;
	# Reads never become writes. ("read X's texts aloud" is a rule command
	# below, not a read, so "read" itself is not declined here.)
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|show|list|tell\s+me)\b/;
	# The neighbours' lanes: email, pen rooms/personas, and phone calls.
	# The word "email" naming the person Email Test is not the email lane.
	return undef if $flat =~ /\be-?mails?\b(?!\s+test\b)|\binbox\b|\bmailbox\b|\bletters?\b/;
	return undef if $flat =~ /\bpen\b|\bpersona\b|\bcharacters?\b|\brooms?\b/;
	return undef if $flat =~ /\bvoicemail\b|\bphone\s+call\b/;
	return undef if $flat =~ /^(?:please\s+)?(?:call|dial|ring)\b/;

	# The read-aloud rule toggle: the staged chat read_aloud_rule action.
	# "read Testing's texts aloud", "turn off reading Testing's texts aloud",
	# "stop reading Testing's texts aloud".
	my ($who, $onoff);
	if ($raw =~ /^(?:turn\s+)?(on|off)\s+reading\s+(.+?)'s\s+(?:incoming\s+)?texts?\s+aloud$/i
		|| $raw =~ /^(start|stop)\s+reading\s+(.+?)'s\s+(?:incoming\s+)?texts?\s+aloud$/i) {
		my $verb = lc $1;
		$who = $2;
		$onoff = ($verb eq 'on' || $verb eq 'start') ? 'on' : 'off';
	}
	elsif ($raw =~ /^read\s+(.+?)'s\s+(?:incoming\s+)?texts?\s+aloud$/i) {
		($who, $onoff) = ($1, 'on');
	}
	elsif ($raw =~ /^(?:don'?t|do\s+not)\s+read\s+(.+?)'s\s+(?:incoming\s+)?texts?\s+aloud$/i) {
		($who, $onoff) = ($1, 'off');
	}
	if (defined $who && defined $onoff) {
		$who =~ s/^\s+|\s+$//g;
		$who =~ s/^the\s+//i;
		return undef unless length $who;
		return undef if $who =~ /^(?:me|us|them|him|her|everyone|everybody)$/i;
		my $entry = eval { &subs::_guide_people_find_one($who) };
		return undef unless ref $entry eq 'HASH' && length($entry->{'app'} // '');
		return {
			action => 'app', app => 'chat', do => 'read_aloud_rule',
			params => { person => ($entry->{'name'} || $entry->{'app'}), on => $onoff },
			final => 1,
		};
	}

	# A staged text: the words must be carried by a saying/say/that-says
	# clause, in the speaker's own case, and the person must settle.
	my ($name, $words);
	if ($raw =~ /^(?:send|text|message)(?:\s+a)?(?:\s+(?:chat|text|message|sms))?\s+to\s+(.+?)\s+(?:saying|say|that\s+says?)\s+(.+)$/i
		|| $raw =~ /^(?:send|text|message)\s+(.+?)\s+(?:a\s+)?(?:chat|text|message|sms)?\s*(?:saying|say|that\s+says?)\s+(.+)$/i
		|| $raw =~ /^(?:send|text|message)\s+(?:a\s+)?(?:chat|text|message|sms)\s+(.+?)\s+(?:saying|say|that\s+says?)\s+(.+)$/i) {
		($name, $words) = ($1, $2);
	}
	return undef unless defined $name && defined $words;
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/^the\s+//i;
	$name =~ s/\s+(?:a|an)$//i;
	$words =~ s/^\s+|\s+$//g;
	$words =~ s/^["']|["']$//g;
	$words =~ s/\s*(?:please|now)\s*$//i;
	$words =~ s/[.!]\s*$//;
	$words =~ s/^\s+|\s+$//g;
	return undef unless length $name && length $words;
	return undef if $name =~ /^(?:me|us|them|him|her|everyone|everybody|all)$/i;
	return undef if $name =~ /\b(?:group|everyone|everybody)\b/i;
	my $entry = eval { &subs::_guide_people_find_one($name) };
	return undef unless ref $entry eq 'HASH' && length($entry->{'app'} // '');
	my $lines = eval { &subs::contact_lines('phone', $entry->{'app'}) } || {};
	my $mine = (ref $lines eq 'HASH' && ref $lines->{ $entry->{'app'} } eq 'ARRAY') ? $lines->{ $entry->{'app'} } : [];
	my ($primary) = grep { ref $_ eq 'HASH' && $_->{'primary'} } @{$mine};
	$primary = $mine->[0] unless $primary;
	return undef unless ref $primary eq 'HASH' && length($primary->{'value'} // '');
	my $digits = "$primary->{'value'}";
	$digits =~ s/\D+//g;
	$digits =~ s/^1(?=\d{10}$)//;
	return undef unless length $digits;
	return {
		action => 'app', app => 'chat', do => 'send_text',
		params => { person => ($entry->{'name'} || $entry->{'app'}), digits => $digits, message => $words },
		final => 1,
	};
}

# Turn a clear embedded command into its staged embedded action:
#   "turn the flashlight on"            (this phone's torch)
#   "set Testing Watch to show 3 rooms" (a watch/deck room count)
#   "start an NFC scan"
# The returned plan is the executor's to stage - this plan never writes,
# flashes or scans: it only returns the staged app action for the
# executor to confirm and run through its route, and the tests assert
# the plan hashes only (no route is ever executed). A flashlight stages
# only bare: the declared flashlight action carries a state and nothing
# else, and its route turns this machine's phone torch - it cannot
# target a named board, so "turn on Testing Watch's flashlight"
# declines rather than guessing which torch was meant. Rooms stage only
# when the named device settles on exactly one watch or deck (a board
# has no rooms to show) and the count is 0-100. Firmware sends decline
# outright, however they are worded: staging an OTA update from words
# is out of scope - embedded_query reports firmware status only, and
# sending an image stays with the Embedded panel's OTA button. Pairing
# (Now Me) likewise stays in the panel. Reads decline here.
sub embedded_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $raw = "$question";
	$raw =~ s/\s+/ /g;
	$raw =~ s/^\s+|\s+$//g;
	$raw =~ s/^(?:please\s+|can\s+you\s+|could\s+you\s+|would\s+you\s+|will\s+you\s+)//i;
	$raw =~ s/\s*(?:please|now)\s*[.!]*\s*$//i;
	my $flat = lc $raw;
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/[.!]+\s*$//;
	return undef unless length $flat;
	# House climate/lights and people shapes are not this lane.
	return undef if $flat =~ /\b(?:temperature|degrees?|climate|humidity|thermostat)\b/;
	return undef if $flat =~ /\blights?\b.*\b(?:room|kitchen|bedroom|hall|house)\b|\broom\s+lights?\b/;
	# A firmware send is never staged from words, however it is worded.
	return undef if $flat =~ /\b(?:firmware|ota)\b[^.]*\b(?:update|upgrade|flash|install|push|send)\b/;
	return undef if $flat =~ /\b(?:update|upgrade|flash|install|push|send)\b[^.]*\b(?:firmware|ota)\b/;
	# Pairing a device (Now Me) stays in the Embedded panel.
	return undef if $flat =~ /^(?:pair|now\s+me)\b|\bsend\b[^.]*\bsettings\b[^.]*\b(?:to|pair)\b/;

	# A staged room count: the named watch or deck must settle on exactly
	# one device row, and a board has no rooms to show.
	my ($room_name, $room_count);
	if ($raw =~ /^show\s+(\d{1,3})\s+rooms?\s+(?:on|for)\s+(.+)$/i) {
		($room_count, $room_name) = ($1, $2);
	}
	elsif ($raw =~ /^(?:set|make|put|change|show)?\s*(.+?)\s+(?:to\s+)?show\s+(\d{1,3})\s+rooms?$/i) {
		($room_name, $room_count) = ($1, $2);
	}
	elsif ($raw =~ /^(?:set|change)\s+(?:the\s+)?rooms?\s+(?:on|for)\s+(.+?)\s+to\s+(\d{1,3})$/i) {
		($room_name, $room_count) = ($1, $2);
	}
	if (defined $room_name && defined $room_count) {
		return undef if $room_count !~ /^\d+$/ || $room_count < 0 || $room_count > 100;
		$room_name =~ s/^\s+|\s+$//g;
		$room_name =~ s/^the\s+//i;
		return undef unless length $room_name;
		return undef if $room_name =~ /^(?:all|everyone|everybody|them|all\s+devices?)$/i;
		my $devices = eval { &subs::_guide_embedded_devices() };
		return undef unless ref $devices eq 'ARRAY' && @{$devices};
		my ($device) = eval { &subs::_guide_embedded_resolve($room_name, $devices) };
		return undef unless ref $device eq 'HASH';
		return undef if ($device->{'purpose'} // '') eq 'microcontroller';
		return undef unless length($device->{'chip_id'} // '') && length($device->{'purpose'} // '');
		return {
			action => 'app', app => 'embedded', do => 'rooms',
			params => { chip_id => $device->{'chip_id'}, edt => $device->{'purpose'}, room_count => "$room_count" },
			final => 1,
		};
	}
	# Reads never become writes ("show me Testing Watch's rooms" is a
	# question for embedded_query, not a set).
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|show\s+me|list|tell\s+me)\b/;

	# The phone torch, bare only. The declared action takes a state and
	# nothing else and acts on this machine's torch, so a board named in
	# the command cannot settle and the plan declines.
	if ($flat =~ /\b(?:flashlight|flash\s+light|torch)\b/) {
		my $state;
		if ($flat =~ /\bturn\s+(?:the\s+|my\s+)?(?:phone'?s\s+)?(?:flashlight|flash\s+light|torch)\s+(on|off)\b/
			|| $flat =~ /\bturn\s+(on|off)\s+(?:the\s+|my\s+)?(?:phone'?s\s+)?(?:flashlight|flash\s+light|torch)\b/
			|| $flat =~ /\b(?:switch|put)\s+(?:the\s+|my\s+)?(?:phone'?s\s+)?(?:flashlight|flash\s+light|torch)\s+(on|off)\b/
			|| $flat =~ /\b(?:switch|put)\s+(on|off)\s+(?:the\s+|my\s+)?(?:phone'?s\s+)?(?:flashlight|flash\s+light|torch)\b/) {
			$state = $1;
		}
		return undef unless defined $state;
		return undef if $flat =~ /\b(?:watch|deck|teletype|board|pico|microcontroller)\b/;
		return undef if $flat =~ /\b\w+'s\s+(?:flashlight|flash\s+light|torch)\b/
			&& $flat !~ /\bphone'?s\s+(?:flashlight|flash\s+light|torch)\b/;
		return {
			action => 'app', app => 'embedded', do => 'flashlight',
			params => { state => $state },
			final => 1,
		};
	}

	# Starting the phone's Web NFC reader for one tag: the declared nfc
	# action takes no params, so a bare start/scan settles.
	if ($flat =~ /^(?:start|begin)\s+(?:an?\s+|the\s+)?nfc\s*(?:scan|reader|read)?$/
		|| $flat =~ /^scan\s+(?:an?\s+|the\s+)?nfc\s+tag$/) {
		return {
			action => 'app', app => 'embedded', do => 'nfc',
			params => {},
			final => 1,
		};
	}
	return undef;
}

# Turn a clear network command into its staged network action:
#   "join my saved testing-wifi network"
#   "connect to testing-office wifi"
#   "turn tailscale on"
#   "turn bluetooth off"
# The returned plan is the executor's to stage (confirm-gated by the
# network app action itself) - this plan never writes, scans, connects,
# probes or toggles anything.
# A saved-network join settles only on an exact or single loose match in
# the saved profiles (subs::network_config, read offline here); a name
# that settles on none - or several - declines rather than guessing. A
# new Wi-Fi password is never asked for, carried or stored through chat:
# any password/passphrase word declines the whole plan. Only tailscale
# on/off stages as a VPN toggle: a bare "turn the VPN on" does not say
# which VPN, and a named WireGuard/OpenVPN unit cannot be settled from
# any stored list, so both decline. Bluetooth stages off only - there is
# no staged bluetooth-on action declared. Radio, scan, disconnect,
# forget, interface, manage, relay and lookup commands decline here too.
# Reads stay with network_query and the fast path.
sub network_intent_plan {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	$flat =~ s/^(?:please\s+)//;
	$flat =~ s/\s*(?:please|now)\s*[.!]*\s*$//;
	$flat =~ s/[.!]\s*$//;
	return undef unless length $flat;
	# Reads never become writes.
	return undef if $flat =~ /^(?:what|how|when|where|who|why|is|are|was|were|read|list|show|check|tell)\b/;
	# A Wi-Fi password is never asked, carried or stored through chat.
	return undef if $flat =~ /\b(?:password|passphrase)\b/;
	# Neighbours' shapes: weather station, embedded boards, phone calls.
	return undef if $flat =~ /\bweather\s+station\b|\bembedded\b|\bboard\b/;
	return undef if $flat =~ /\b(?:call|dial|ring)\b|\bvoicemail\b|\bphone\s+signal\b/;

	# Bluetooth off: the declared bluetooth_off (power off) action only.
	if ($flat =~ /\bbluetooth\b/) {
		return undef unless $flat =~ /\b(?:turn|switch|toggle)\b/ && $flat =~ /\boff\b/;
		return {
			action => 'app', app => 'network', do => 'bluetooth_off',
			params => { action => 'power', state => 'off' },
			final => 1,
		};
	}

	# Tailscale on/off: the declared vpn toggle with no unit to settle.
	if ($flat =~ /\btailscale\b/) {
		my $action;
		if ($flat =~ /\b(?:turn|switch|toggle|start|enable)\b/ && $flat =~ /\b(?:on|up|start)\b/) {
			$action = 'tailscale_up';
		}
		elsif ($flat =~ /\b(?:turn|switch|toggle|stop|disable|down)\b/ && $flat =~ /\b(?:off|down|stop)\b/) {
			$action = 'tailscale_down';
		}
		return undef unless defined $action;
		return {
			action => 'app', app => 'network', do => 'vpn',
			params => { action => $action },
			final => 1,
		};
	}
	# A bare VPN toggle, or a named unit, does not settle unambiguously.
	return undef if $flat =~ /\b(?:vpn|wireguard|openvpn)\b/;

	# Everything else network-shaped that is not a saved-network join
	# declines: radio, scan, disconnect, forget, interface up/down, the
	# manage switch, the relay, a public-IP lookup, a live internet check.
	return undef if $flat =~ /\b(?:radio|scan|disconnect|forget|interface|relay|derp|public\s+ip|internet)\b/;

	# Join/connect to a named saved network. The name settles through the
	# saved profiles only; an unsettled or ambiguous name declines.
	my $target;
	if ($flat =~ /^(?:connect|join)(?:\s+me)?(?:\s+to)?\s+(?:the\s+)?(?:my\s+)?(?:saved\s+)?(.+)$/) {
		$target = $1;
	}
	return undef unless defined $target && length $target;
	$target =~ s/^(?:the\s+)//;
	$target =~ s/\s+(?:wifi|wi-fi|wireless|network|saved\s+network)\s*$//;
	$target =~ s/\s+$//;
	return undef unless length $target;
	return undef if $target =~ /^(?:me|it|the\s+internet|internet)$/;
	my $config = eval { &subs::_guide_network_config() };
	return undef unless ref $config eq 'HASH';
	my $profiles = eval { &subs::_guide_network_profiles($config) } || [];
	my ($pick, $how) = eval { &subs::_guide_network_find_profile($profiles, $target) };
	return undef unless ref $pick eq 'HASH' && ($how // '') ne 'ambiguous';
	# A saved Wi-Fi network joins by its SSID; a wired profile by its name.
	my $name = ($pick->{'kind'} // '') eq 'ethernet'
		? ($pick->{'interface'} || $pick->{'name'} || '')
		: ($pick->{'ssid'} || $pick->{'name'} || '');
	return undef unless length $name;
	return {
		action => 'app', app => 'network', do => 'join_saved_wifi',
		params => { name => $name },
		final => 1,
	};
}

# Turn a clear sound command into its staged sound action: a named house
# channel or named sound target set to a level or stepped up/down, staged
# through the declared set_target action; a bare whole-machine volume
# command keeps the _volume_intent_plan shapes above (the set_volume
# action, 5..100 as that lane has always declined lower) by delegation.
# The target name settles only through the Sound panel's own target list
# (subs::sound_targets, cleaned by GuideSound): exactly one exact or loose
# match stages, an ambiguous or missing name declines. This plan never
# writes: it returns {action => 'app', app => 'sound', do => ...} for the
# executor to stage behind confirmation, and nothing here invokes a sound
# route or a mixer. Declines: every read question, Music playback, queue,
# stream-output, normalization and effects shapes (music lanes own them),
# Stage scenes and house devices, patchbay/engine faders, alarm chimes,
# choosing a new default output (no staged action settles that; the
# panel's Set default stays the panel's), and mute/unmute commands.

1;

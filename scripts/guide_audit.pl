#!/usr/bin/perl
# guide_audit.pl - the Guide's turn ledger, measured over the last N days.
#
#   perl scripts/guide_audit.pl [--days N] [--limit N] [--db PATH] [--json] [--help]
#   perl scripts/guide_audit.pl --mark UUID=worked|corrected|open [--note TEXT] [--db PATH] [--json]
#
# Prints what the Guide has actually done: how many turns, on which surface and
# path, how fast - including where each request's milliseconds went, by front
# door and route - how the person rated them, the completion/loop audit (folded
# from guide_completion_audit.pl on the same run), what they asked, and where the
# answer missed - including the named error a failed turn kept, so the cause is
# read from the ledger instead of reconstructed from action_args. The last block
# is the learned signal - the repeated shapes guide_rule_candidates is ready to
# teach. The report exists so the person can decide whether the lexical/fast
# path is enough or semantic retrieval (an embedding index, PDL) is warranted at
# the volume they actually have.
#
# The report reads guide_turn, the machine-local guide_timing table and Pen's
# small answer-cache counter, and writes only the house audit marker setting
# (guide_audit_marker) so a later audit starts after this one unless a window is
# named. --mark records what the audit did about one bad turn ('worked' says
# code has been worked on, 'corrected' says the call itself is corrected,
# 'open' clears the mark) on that turn's own row. The maths lives in
# guide_audit_report() so a test can drive it with fixture rows and no database;
# main() is the CLI.
use strict;
use warnings;
use FindBin;
use File::Spec ();
use POSIX qw(strftime tzset);
use Time::Local qw(timegm timelocal);
require Mojo::JSON;
use Encode qw(decode);

# Audit text is arbitrary Unicode (em dashes, CJK, emoji). Give both output
# streams a UTF-8 layer; Mojo::JSON returns UTF-8 bytes, so decode its JSON
# to characters before printing through the layer.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

# Short words that carry no topic. Mirrors the stop list in
# lib/JawnOS/Domain/Guide.pm (guide_rule_candidates) so a "repeat" here means
# the same thing the ledger's rule finder means. Kept local because this is a
# report over the ledger, not another writer to the domain.
my %STOP = map { $_ => 1 } qw(
	the a an and or but if then than that this these those is are was were be been
	being am do does did doing have has had having i me my we our you your he she
	it its they them their to of in on at for with from by about into over after
	before under above as so such not no yes can could would should will shall may
	might must how what when where why who whom which please tell show give get
	want need like help
);

# A question signature: lowercase, punctuation gone, short stopwords dropped,
# first eight words kept. Two turns with the same signature are the same question
# asked twice, which is what the report calls a repeat.
sub _guide_audit_signature {
	my ($question) = @_;
	return '' unless defined $question && length $question;
	my $q = lc "$question";
	$q =~ s/[^a-z0-9\s]//g;
	my @words = grep { length($_) > 1 && !$STOP{$_} } split /\s+/, $q;
	return '' unless @words;
	@words = @words[0 .. 7] if @words > 8;
	return join(' ', @words);
}

# A one-line excerpt. The report never shows an answer, and a question is clipped
# so a long spoken sentence cannot push the blocks apart.
sub _guide_audit_excerpt {
	my ($text, $cap) = @_;
	$cap = 120 unless defined $cap && $cap > 0;
	return '' unless defined $text && length $text;
	my $s = "$text";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s = substr($s, 0, $cap) . '...' if length($s) > $cap;
	return $s;
}

sub _guide_audit_pct {
	my ($part, $whole) = @_;
	return 0 unless $whole;
	return int($part / $whole * 100 + 0.5);
}

# The audit's fix states, in their lifecycle order. 'worked' says code has been
# worked on for the bad turn; 'corrected' says the call itself is corrected;
# open (blank) is still to do. The aliases keep a person's wording forgiving
# while the stored value stays one of the three.
sub _guide_audit_fix_state {
	my ($raw) = @_;
	my $s = lc(defined $raw ? "$raw" : '');
	$s =~ s/^\s+|\s+$//g;
	return 'open' if $s eq '' || $s eq 'open' || $s eq 'clear';
	return 'worked' if $s eq 'worked' || $s eq 'code' || $s eq 'code_worked';
	return 'corrected' if $s eq 'corrected' || $s eq 'fixed' || $s eq 'verified';
	return undef;
}

# A fix note is a short pointer (file:line, commit): bounded and redacted like
# guide_turn.error, so a credential-shaped assignment is never stored beside it.
sub _guide_audit_fix_note {
	my ($note) = @_;
	return '' unless defined $note && !ref $note && length "$note";
	my $s = "$note";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\b((?:pass(?:word|wd)?|token|secret|pin|credential|api[ _-]?key|authorization))\b\s*[:=]\s*\S+/$1=[redacted]/gi;
	$s = substr($s, 0, 252) . '...' if length($s) > 255;
	return $s;
}

# A --since value: epoch milliseconds, or a local calendar date/time written
# YYYY-MM-DD or YYYY-MM-DDT HH:MM[:SS]. Undef when it cannot be read.
sub _guide_audit_since_ms {
	my ($raw) = @_;
	return undef unless defined $raw && !ref $raw;
	my $s = "$raw";
	$s =~ s/^\s+|\s+$//g;
	return 0 + $s if $s =~ /^\d+$/;
	if ($s =~ /^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2}))?)?$/) {
		my ($y, $m, $d, $h, $mi, $sec) = ($1, $2, $3, $4 // 0, $5 // 0, $6 // 0);
		my $epoch = eval { timelocal($sec, $mi, $h, $d, $m - 1, $y) };
		return defined $epoch ? $epoch * 1000 : undef;
	}
	return undef;
}

# Make the house zone current for a block of calculations, and return the
# coderef that puts the worker's zone back. The zone is the person's calendar,
# not the box's; the caller adopts it once so every boundary and label uses the
# same clock.
sub _guide_audit_zone_adopt {
	my ($zone) = @_;
	$zone = 'UTC' unless defined $zone && length $zone;
	my $had = exists $ENV{'TZ'};
	my $old = $ENV{'TZ'};
	$ENV{'TZ'} = $zone;
	tzset();
	return sub {
		if ($had) { $ENV{'TZ'} = $old } else { delete $ENV{'TZ'} }
		tzset();
	};
}

# A stable count of local calendar days. The local Y/M/D is read off the house
# clock, then timegm treats that calendar date as UTC so the number steps by one
# per day regardless of a 23- or 25-hour daylight-saving day.
sub _guide_audit_local_daynum {
	my ($ms) = @_;
	my @lt = localtime(int($ms / 1000));
	return int(timegm(0, 0, 0, $lt[3], $lt[4], $lt[5]) / 86_400);
}

# The local midnight that starts a calendar-day number, in epoch milliseconds.
sub _guide_audit_daynum_start {
	my ($daynum) = @_;
	my @u = gmtime($daynum * 86_400);
	return timelocal(0, 0, 0, $u[3], $u[4], $u[5]) * 1000;
}

# The choice-rescue rate over the report window, one bucket per house calendar
# day (or house week for a monthly or yearly window), oldest first. A bucket is
# one bar in the Sys card; the newest 31 are kept so a yearly report stays a
# readable sparkline. The first and last day can be partial, because the report
# window starts and ends at the moment it runs, not at midnight.
sub _guide_audit_rescue_trend {
	my ($points, $window_start, $now, $days, $zone) = @_;
	$points = [] unless ref $points eq 'ARRAY';
	$days = 7 unless defined $days && $days =~ /^\d+$/ && $days > 0;
	my $step = $days <= 31 ? 1 : 7;
	my $restore = _guide_audit_zone_adopt($zone);
	my $out = eval {
		my $first = _guide_audit_local_daynum($window_start);
		my $last  = _guide_audit_local_daynum($now);
		if ($step == 7) {
			my @lt = localtime(int($window_start / 1000));
			$first -= $lt[6];   # Sunday starts the house week
		}
		my $count = int(($last - $first) / $step) + 1;
		$count = 1 if $count < 1;
		if ($count > 31) {
			$first += ($count - 31) * $step;
			$count = 31;
		}
		my @buckets;
		for my $i (0 .. $count - 1) {
			my $start = _guide_audit_daynum_start($first + $i * $step);
			my @lt = localtime(int($start / 1000));
			push @buckets, {
				key     => strftime('%Y-%m-%d', @lt),
				label   => strftime('%b %d', @lt),
				turns   => 0,
				rescues => 0,
			};
		}
		foreach my $p (@$points) {
			next unless ref $p eq 'HASH';
			my $ts = $p->{'ts'};
			next unless defined $ts && "$ts" =~ /^\d+$/;
			my $daynum = _guide_audit_local_daynum($ts);
			my $i = int(($daynum - $first) / $step);
			next if $i < 0 || $i >= $count;
			$buckets[$i]{'turns'}++;
			$buckets[$i]{'rescues'}++ if $p->{'rescue'};
		}
		foreach my $b (@buckets) {
			$b->{'rate'} = _guide_audit_pct($b->{'rescues'}, $b->{'turns'});
		}
		\@buckets;
	};
	my $error = $@;
	$restore->() if ref $restore eq 'CODE';
	die $error if $error;
	return $out;
}

# Nearest-rank percentile: ceil(p/100 * n), clamped to the list. A small,
# deliberate sample is what makes p50/p95 reproducible in a fixture.
sub _guide_audit_percentile {
	my ($sorted, $p) = @_;
	my $n = scalar @{$sorted};
	return undef unless $n;
	my $rank = int(($p / 100) * $n);
	$rank++ if (($p / 100) * $n) > $rank;
	$rank = 1 if $rank < 1;
	$rank = $n if $rank > $n;
	return $sorted->[$rank - 1];
}

sub _guide_audit_avg {
	my ($values) = @_;
	return undef unless ref $values eq 'ARRAY' && @{$values};
	my $sum = 0;
	$sum += $_ for @{$values};
	return int($sum / scalar(@{$values}) + 0.5);
}

# A bare pronoun or ellipsis names no subject of its own: "it", "that", "do it",
# "turn it up", "the one". A control verb or filler may surround the pronoun; any
# other word is a real subject, so the question is not bare. The audit uses this
# to find the turns where a person leaned on the memory to know what "it" meant.
my %BARE_PRONOUN = map { $_ => 1 } qw(it that this them those these one);
my %BARE_CONTROL = map { $_ => 1 } qw(
	do turn play pause stop start open close show read delete remove mute unmute
	set make put give get take bring send add change fix run launch call check
	tell find move skip next previous resume replay
);
my %BARE_FILLER = map { $_ => 1 } qw(
	please now again just up down on off for me to a an and the
	can could would will you i we
);
sub _guide_audit_bare_pronoun {
	my ($question) = @_;
	return 0 unless defined $question && length $question;
	my $q = lc "$question";
	$q =~ s/[^a-z0-9\s]//g;
	my @words = grep { length } split /\s+/, $q;
	return 0 unless @words;
	my $pronoun = 0;
	foreach my $word ( @words ) {
		if ($BARE_PRONOUN{$word}) { $pronoun = 1; next }
		next if $BARE_CONTROL{$word} || $BARE_FILLER{$word};
		return 0;
	}
	return $pronoun ? 1 : 0;
}

# The explicit recall phrases memory_recall_query() uses, so the audit counts a
# recall turn the same way the memory does. The ledger has no recall column, so
# the question is the only signal it can read.
sub _guide_audit_recall_phrase {
	my ($question) = @_;
	return 0 unless defined $question && length $question;
	my $flat = lc "$question";
	return ($flat =~ /\b(?:earlier|before|previously|the\s+other\s+day|remember|we\s+(?:talked|spoke)\s+about|i\s+(?:said|mentioned|asked)|what\s+did\s+i\s+say|that\s+thing|the\s+one\s+where|the\s+one\s+from|the\s+thing\s+from|the\s+one\s+about)\b/) ? 1 : 0;
}

# The outcome labels the memory category treats as a miss. A bare pronoun that
# failed means the focus the person leaned on was wrong or gone.
my %MEMORY_MISS_OUTCOME = map { $_ => 1 } qw(failed ignored unverified undone);
sub _guide_audit_memory_miss {
	my ($outcome) = @_;
	$outcome = defined $outcome ? lc "$outcome" : '';
	return 1 unless length $outcome;
	return $MEMORY_MISS_OUTCOME{$outcome} ? 1 : 0;
}

# The whole report, from rows already in memory. No database, no settings, no
# writes - which is what lets t/591 pass fixture turns straight in. opts:
#   days       window length (default 7)
#   limit      cap on each top list and the miss list (default 10)
#   candidates guide_rule_candidates() output passed through (optional)
#   database   the path the CLI read, echoed into the report (optional)
#   local_device  this machine's guide_turn device, put first in the per-device
#              cache cut so the report and the card lead with it (optional)
#   completion the folded guide_completion_audit.pl JSON (optional; omitted when
#              no caller supplied one)
sub guide_audit_report {
	my ($rows, $now, %opts) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	$now = time() * 1000 unless defined $now && $now =~ /^\d+$/;
	my $days = (defined $opts{'days'} && $opts{'days'} =~ /^\d+$/ && $opts{'days'} > 0)
		? int($opts{'days'}) : 7;
	my $limit = (defined $opts{'limit'} && $opts{'limit'} =~ /^\d+$/ && $opts{'limit'} > 0)
		? int($opts{'limit'}) : 10;
	my $window_start = $now - $days * 86400 * 1000;
	my $since_source = 'days';
	if (defined $opts{'since'} && "$opts{'since'}" =~ /^\d+$/) {
		$window_start = int($opts{'since'});
		$since_source = (defined $opts{'since_source'} && "$opts{'since_source'}" =~ /^(?:days|since|marker|default)$/)
			? "$opts{'since_source'}" : 'since';
	}
	my $zone = (defined $opts{'zone'} && !ref $opts{'zone'} && length $opts{'zone'})
		? "$opts{'zone'}" : ($ENV{'TZ'} || 'UTC');

	my %by_surface = map { $_ => 0 } qw(ask act voice legacy remote embedded other);
	my %by_path = map { $_ => 0 } qw(fast funnel model confirm remote legacy voice_brain intent draft cache data feel other);
	my %known_surface = map { $_ => 1 } qw(ask act voice legacy remote embedded other);
	my %known_path = map { $_ => 1 } qw(fast funnel model confirm remote legacy voice_brain intent draft cache data feel other);
	my (%outcome, %topics, %verbs, %apps);
	$outcome{$_} = 0 for qw(confirmed verified unverified undone failed repeated ignored staged ran worked asked discarded handoff missing);
	my ($total, $cache_hits, $cache_known) = (0, 0, 0);
	# The same window, cut by the device that checked the cache. A row with no
	# device still counts in the house total; it just cannot name a machine.
	my %cache_by_device;
	my (@latency, %latency_by_path);
	my ($verdict_good, $verdict_bad, $verdict_unrated) = (0, 0, 0);
	my ($action_yes, $action_no, $action_unknown) = (0, 0, 0);
	my (%sig_count, %sig_question, %sig_ts);
	my (%memory_pronoun, $memory_recall_total, $memory_recall_success);
	$memory_recall_total = $memory_recall_success = 0;
	$memory_pronoun{$_} = 0 for qw(failed ignored unverified missing);
	my (@memory_pronoun_items, @memory_recall_items);
	my (%rescue, $rescue_total);
	$rescue_total = 0;
	my @rescue_points;
	my @items;
	my $verify_miss_turns = 0;
	# A failed turn keeps the sentence that named the failure (guide_turn.error).
	# Counted here so the report can say why verbs failed; earlier audits had to
	# reconstruct a cause from action_args.
	my ($error_turns, %errors) = (0);

	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		# The evidence-only semantic shadow is never a turn the person saw, so it
		# is outside the volume, success, failure, latency and memory metrics.
		next if (($row->{'path'} // '') eq 'semantic_shadow');
		my $ts = $row->{'timestamp'};
		next unless defined $ts && "$ts" =~ /^\d+$/;
		next if $ts < $window_start || $ts > $now;
		$total++;

		my $reason = lc($row->{'rescue'} // '');
		if (length $reason) { $rescue_total++; $rescue{$reason}++; }
		push @rescue_points, { ts => 0 + $ts, rescue => (length $reason ? 1 : 0) };

		my $surface = lc($row->{'surface'} // '');
		$surface = 'other' unless length $surface && $known_surface{$surface};
		$by_surface{$surface}++;

		my $path = lc($row->{'path'} // '');
		$path = 'other' unless length $path && $known_path{$path};
		$by_path{$path}++;

		my $cache = $row->{'cache_hit'};
		if (defined $cache && length "$cache") {
			my $hit = ("$cache" eq '1') ? 1 : 0;
			$cache_known++;
			$cache_hits++ if $hit;
			my $device = (defined $row->{'device'} && !ref $row->{'device'}) ? "$row->{'device'}" : '';
			$device =~ s/^\s+|\s+$//g;
			if (length $device) {
				my $entry = ($cache_by_device{$device} ||= { device => $device, hits => 0, known => 0 });
				$entry->{'known'}++;
				$entry->{'hits'}++ if $hit;
			}
		}

		my $lat = $row->{'latency_ms'};
		if (defined $lat && "$lat" =~ /^\d+(?:\.\d+)?$/) {
			my $ms = 0 + $lat;
			push @latency, $ms;
			push @{ $latency_by_path{$path} }, $ms;
		}

		my $verdict = defined $row->{'verdict'} ? "$row->{'verdict'}" : '';
		if ($verdict eq '1') { $verdict_good++ }
		elsif ($verdict eq '0') { $verdict_bad++ }
		else { $verdict_unrated++ }

		my $outcome = defined $row->{'outcome'} ? lc "$row->{'outcome'}" : '';
		$outcome =~ s/^\s+|\s+$//g;
		$outcome{ length $outcome ? $outcome : 'missing' }++;

		my $action_ok = defined $row->{'action_ok'} ? "$row->{'action_ok'}" : '';
		if ($action_ok eq '1') { $action_yes++ }
		elsif ($action_ok eq '0') { $action_no++ }
		else { $action_unknown++ }

		my $topic = defined $row->{'topic'} ? "$row->{'topic'}" : '';
		$topics{$topic}++ if length $topic;

		# Memory: a bare pronoun that failed, and every explicit recall turn.
		my $bare_pronoun = _guide_audit_bare_pronoun($row->{'question'});
		my $recall_phrase = _guide_audit_recall_phrase($row->{'question'});
		my $memory_miss = _guide_audit_memory_miss($outcome);
		if ($bare_pronoun && $memory_miss) {
			my $label = length $outcome ? $outcome : 'missing';
			$label = 'failed' if $label eq 'undone';
			$memory_pronoun{$label}++ if exists $memory_pronoun{$label};
			push @memory_pronoun_items, {
				outcome => length $outcome ? $outcome : 'missing',
				topic => $topic,
				path => $path,
				question => defined $row->{'question'} ? "$row->{'question'}" : '',
				ts => $ts,
			};
		}
		if ($recall_phrase) {
			$memory_recall_total++;
			$memory_recall_success++ unless $memory_miss;
			push @memory_recall_items, {
				outcome => length $outcome ? $outcome : 'missing',
				succeeded => $memory_miss ? 0 : 1,
				topic => $topic,
				path => $path,
				question => defined $row->{'question'} ? "$row->{'question'}" : '',
				ts => $ts,
			};
		}

		my $verb = defined $row->{'action'} ? "$row->{'action'}" : '';
		if (length $verb) {
			my $entry = ($verbs{$verb} ||= { n => 0, failed => 0 });
			$entry->{'n'}++;
			$entry->{'failed'}++ if $outcome eq 'failed' || $outcome eq 'undone' || $action_ok eq '0';
		}

		# The app an action targeted, for the per-app breakdown. A blank or
		# whitespace-only action_app is omitted rather than counted as a fake app.
		my $action_app = defined $row->{'action_app'} ? "$row->{'action_app'}" : '';
		$action_app =~ s/^\s+|\s+$//g;
		if (length $action_app) {
			my $entry = ($apps{$action_app} ||= { n => 0, failed => 0 });
			$entry->{'n'}++;
			$entry->{'failed'}++ if $outcome eq 'failed' || $outcome eq 'undone' || $action_ok eq '0';
		}

		my $sig = _guide_audit_signature($row->{'question'});
		if (length $sig) {
			$sig_count{$sig}++;
			if (!exists $sig_ts{$sig} || $ts > $sig_ts{$sig}) {
				$sig_ts{$sig} = $ts;
				$sig_question{$sig} = defined $row->{'question'} ? "$row->{'question'}" : '';
			}
		}

		my $error = _guide_audit_excerpt($row->{'error'}, 200);
		if (length $error) {
			$error_turns++;
			$errors{$error}++;
		}

		my $verify_miss = _guide_audit_excerpt($row->{'verify_miss'}, 200);
		$verify_miss_turns++ if length $verify_miss;
		my $fix_state = _guide_audit_fix_state($row->{'fix_state'});
		$fix_state = '' unless defined $fix_state && ($fix_state eq 'worked' || $fix_state eq 'corrected');
		my $fix_note = _guide_audit_excerpt($row->{'fix_note'}, 200);
		my $fix_at = (defined $row->{'fix_at'} && "$row->{'fix_at'}" =~ /^\d+$/) ? 0 + $row->{'fix_at'} : undef;
		my $uuid = (defined $row->{'uuid'} && !ref $row->{'uuid'}) ? "$row->{'uuid'}" : '';
		push @items, {
			ts => $ts,
			uuid => $uuid,
			surface => $surface,
			path => $path,
			verdict => $verdict,
			outcome => $outcome,
			action_ok => $action_ok,
			topic => $topic,
			sig => $sig,
			error => $error,
			verify_miss => $verify_miss,
			fix_state => $fix_state,
			fix_at => $fix_at,
			fix_note => $fix_note,
			question => defined $row->{'question'} ? "$row->{'question'}" : '',
		};
	}

	# Memory: the bare-pronoun misses and the explicit recall turns. The ledger
	# has no recall flag, so the question is what the audit reads.
	my $pronoun_total = 0;
	$pronoun_total += $memory_pronoun{$_} for qw(failed ignored unverified missing);
	my @pronoun_shown = sort { $b->{'ts'} <=> $a->{'ts'} } @memory_pronoun_items;
	@pronoun_shown = @pronoun_shown[0 .. $limit - 1] if @pronoun_shown > $limit;
	my @recall_shown = sort { $b->{'ts'} <=> $a->{'ts'} } @memory_recall_items;
	@recall_shown = @recall_shown[0 .. $limit - 1] if @recall_shown > $limit;

	# Speed. The average and the percentiles share one numeric sample; a turn
	# with no latency is counted nowhere here rather than as zero.
	my @sorted = sort { $a <=> $b } @latency;
	my $avg = _guide_audit_avg(\@latency);
	my $p50 = _guide_audit_percentile(\@sorted, 50);
	my $p95 = _guide_audit_percentile(\@sorted, 95);
	my %by_path_speed;
	foreach my $path ( keys %latency_by_path ) {
		$by_path_speed{$path} = {
			count => scalar @{ $latency_by_path{$path} },
			avg => _guide_audit_avg($latency_by_path{$path}),
		};
	}
	my $fast_count = ($by_path{'fast'} || 0) + ($by_path{'funnel'} || 0);
	my $model_count = ($by_path{'model'} || 0) + ($by_path{'remote'} || 0);
	my $fast_share = _guide_audit_pct($fast_count, $total);
	my $model_share = _guide_audit_pct($model_count, $total);

	# What people ask. Topics and verbs are counted over the window; a repeat is a
	# signature seen at least twice, with the newest turn's own wording shown.
	my @top_topics = map { { topic => $_, n => $topics{$_} } }
		sort { $topics{$b} <=> $topics{$a} || $a cmp $b } keys %topics;
	@top_topics = @top_topics[0 .. $limit - 1] if @top_topics > $limit;

	my @top_verbs = map { { verb => $_, n => $verbs{$_}{'n'}, failed => $verbs{$_}{'failed'} } }
		sort {
			$verbs{$b}{'n'} <=> $verbs{$a}{'n'}
				|| $verbs{$b}{'failed'} <=> $verbs{$a}{'failed'}
				|| $a cmp $b
		} keys %verbs;
	@top_verbs = @top_verbs[0 .. $limit - 1] if @top_verbs > $limit;

	my @top_apps = map { { app => $_, n => $apps{$_}{'n'}, failed => $apps{$_}{'failed'} } }
		sort {
			$apps{$b}{'n'} <=> $apps{$a}{'n'}
				|| $apps{$b}{'failed'} <=> $apps{$a}{'failed'}
				|| $a cmp $b
		} keys %apps;
	@top_apps = @top_apps[0 .. $limit - 1] if @top_apps > $limit;

	my @repeats = map { { signature => $_, count => $sig_count{$_}, question => _guide_audit_excerpt($sig_question{$_}) } }
		sort { $sig_count{$b} <=> $sig_count{$a} || $a cmp $b }
		grep { $sig_count{$_} >= 2 } keys %sig_count;
	@repeats = @repeats[0 .. $limit - 1] if @repeats > $limit;

	# Misses: a bad verdict, a failed/undone outcome, or a repeated question. A row
	# is one miss even when it carries more than one kind; the counts on the left
	# say how many rows each kind touched, so the overlap is explicit.
	my ($miss_verdict, $miss_outcome, $miss_repeated) = (0, 0, 0);
	my %miss_fix = (open => 0, worked => 0, corrected => 0);
	my $unverified = 0;
	my @miss;
	foreach my $it ( @items ) {
		my @kinds;
		push @kinds, 'verdict' if $it->{'verdict'} eq '0';
		push @kinds, 'outcome' if $it->{'outcome'} eq 'failed' || $it->{'outcome'} eq 'undone';
		$unverified++ if $it->{'outcome'} eq 'unverified';
		push @kinds, 'repeat' if length $it->{'sig'} && $sig_count{ $it->{'sig'} } >= 2;
		$miss_verdict++ if $it->{'verdict'} eq '0';
		$miss_outcome++ if $it->{'outcome'} eq 'failed' || $it->{'outcome'} eq 'undone';
		$miss_repeated++ if length $it->{'sig'} && $sig_count{ $it->{'sig'} } >= 2;
		next unless @kinds;
		my $fix_state = $it->{'fix_state'} || '';
		$miss_fix{ length $fix_state ? $fix_state : 'open' }++;
		my $fix_rank = $fix_state eq 'corrected' ? 2 : $fix_state eq 'worked' ? 1 : 0;
		my $priority = (grep { $_ eq 'verdict' } @kinds) ? 0
			: (grep { $_ eq 'outcome' } @kinds) ? 1 : 2;
		push @miss, {
			kinds => \@kinds,
			topic => $it->{'topic'},
			path => $it->{'path'},
			error => $it->{'error'},
			verify_miss => $it->{'verify_miss'},
			question => _guide_audit_excerpt($it->{'question'}),
			uuid => $it->{'uuid'},
			fix_state => $fix_state,
			fix_at => $it->{'fix_at'},
			fix_note => $it->{'fix_note'},
			fix_rank => $fix_rank,
			priority => $priority,
			ts => $it->{'ts'},
		};
	}
	@miss = sort { $a->{'fix_rank'} <=> $b->{'fix_rank'}
		|| $a->{'priority'} <=> $b->{'priority'} || $b->{'ts'} <=> $a->{'ts'} } @miss;
	my $miss_total = scalar @miss;
	my $miss_corrected = $miss_fix{'corrected'};
	my $miss_worked = $miss_fix{'worked'};
	my $miss_unresolved = $miss_total - $miss_corrected;
	my @miss_shown = @miss;
	@miss_shown = @miss_shown[0 .. $limit - 1] if @miss_shown > $limit;
	my @miss_out = map {
		{ kinds => $_->{'kinds'}, topic => $_->{'topic'}, path => $_->{'path'},
		  error => $_->{'error'}, verify_miss => $_->{'verify_miss'}, question => $_->{'question'},
		  uuid => $_->{'uuid'}, fix_state => $_->{'fix_state'},
		  fix_at => $_->{'fix_at'}, fix_note => $_->{'fix_note'} }
	} @miss_shown;
	my $miss_with_error = scalar grep { defined $_->{'error'} && length $_->{'error'} } @miss;

	# The distinct recorded errors, most common first, capped like every list.
	my @error_top = map { { error => $_, n => $errors{$_} } }
		sort { $errors{$b} <=> $errors{$a} || $a cmp $b } keys %errors;
	@error_top = @error_top[0 .. $limit - 1] if @error_top > $limit;

	my $sufficient = (!$miss_unresolved && $fast_share >= 50) ? 1 : 0;
	my $pressure_text;
	if (!$total) {
		$pressure_text = 'no turns in this window; not enough to judge the lexical/fast path';
	}
	elsif ($sufficient && !$miss_total) {
		$pressure_text = sprintf(
			'%d turn(s), no misses; the lexical/fast path looks sufficient at this volume (%d%% on fast/funnel)',
			$total, $fast_share);
	}
	elsif ($sufficient) {
		$pressure_text = sprintf(
			'%d turn(s), no open misses (%d corrected); the lexical/fast path looks sufficient at this volume (%d%% on fast/funnel)',
			$total, $miss_corrected, $fast_share);
	}
	elsif (!$miss_total) {
		$pressure_text = sprintf(
			'%d turn(s), no misses, but only %d%% on fast/funnel; consider semantic retrieval (embeddings/PDL) to carry more of the load',
			$total, $fast_share);
	}
	elsif (!$miss_unresolved) {
		$pressure_text = sprintf(
			'%d turn(s), no open misses (%d corrected), but only %d%% on fast/funnel; consider semantic retrieval (embeddings/PDL) to carry more of the load',
			$total, $miss_corrected, $fast_share);
	}
	else {
		$pressure_text = sprintf(
			'%d miss(es) over %d turn(s); consider semantic retrieval (embeddings/PDL) for the questions the lexical and fast paths drop',
			$miss_unresolved, $total);
	}

	my @candidates = ref $opts{'candidates'} eq 'ARRAY' ? @{ $opts{'candidates'} } : ();
	@candidates = @candidates[0 .. $limit - 1] if @candidates > $limit;

	# Pen's counter is handed in as an option, which keeps this function pure and
	# testable; a caller that passes nothing gets a zero block rather than a guess.
	# It is per machine: the local figures ride on top, and the whole map is
	# normalized into one block per machine so the report can name each one.
	my $pen_cache = ref $opts{'pen_answer_cache'} eq 'HASH' ? $opts{'pen_answer_cache'} : {};
	my $pen_hits = (defined $pen_cache->{'hits'} && "$pen_cache->{'hits'}" =~ /^\d+$/)
		? 0 + $pen_cache->{'hits'} : 0;
	my $pen_misses = (defined $pen_cache->{'misses'} && "$pen_cache->{'misses'}" =~ /^\d+$/)
		? 0 + $pen_cache->{'misses'} : 0;
	my $pen_known = $pen_hits + $pen_misses;
	my $pen_device = (defined $pen_cache->{'device'} && !ref $pen_cache->{'device'}
		&& length $pen_cache->{'device'}) ? "$pen_cache->{'device'}" : '';
	my @pen_devices;
	if (ref $pen_cache->{'devices'} eq 'HASH') {
		foreach my $device ( sort keys %{ $pen_cache->{'devices'} } ) {
			next unless length $device;
			my $entry = $pen_cache->{'devices'}{$device};
			next unless ref $entry eq 'HASH';
			my $hits = (defined $entry->{'hits'} && "$entry->{'hits'}" =~ /^\d+$/) ? 0 + $entry->{'hits'} : 0;
			my $misses = (defined $entry->{'misses'} && "$entry->{'misses'}" =~ /^\d+$/) ? 0 + $entry->{'misses'} : 0;
			push @pen_devices, {
				device => "$device",
				hits => $hits,
				misses => $misses,
				known => $hits + $misses,
				rate => _guide_audit_pct($hits, $hits + $misses),
				(defined $entry->{'updated'} && "$entry->{'updated'}" =~ /^\d+$/
					? (updated => 0 + $entry->{'updated'}) : ()),
			};
		}
	}

	# The per-device cut of the Guide's cache. Only a device that actually
	# checked the cache is listed (a zero would be noise), the local machine
	# first when the caller names it, then by name so two runs agree on order.
	# The order stays on the raw key: a label is a reading aid, not a sort key.
	# The caller passes the house's own map (guide_audit_device_labels); a key it
	# cannot place keeps the raw device as its label, so an older or bare caller
	# renders exactly what it did before.
	my $device_labels = ref $opts{'device_labels'} eq 'HASH' ? $opts{'device_labels'} : {};
	my $local_device = (defined $opts{'local_device'} && !ref $opts{'local_device'})
		? "$opts{'local_device'}" : '';
	my @cache_devices = map {
		my $key = $cache_by_device{$_}{'device'};
		my $label = $device_labels->{$key};
		$label = $key unless defined $label && !ref $label && length $label;
		{
			device => $key,
			label  => $label,
			hits   => $cache_by_device{$_}{'hits'},
			known  => $cache_by_device{$_}{'known'},
			rate   => _guide_audit_pct($cache_by_device{$_}{'hits'}, $cache_by_device{$_}{'known'}),
		}
	} grep { $cache_by_device{$_}{'known'} > 0 } keys %cache_by_device;
	@cache_devices = sort {
		(length $local_device ? (($b->{'device'} eq $local_device) ? 1 : 0) <=> (($a->{'device'} eq $local_device) ? 1 : 0) : 0)
			|| $a->{'device'} cmp $b->{'device'}
	} @cache_devices;

	my $report = {
		generated_at => $now,
		days => $days,
		window_start => $window_start,
		since => $window_start,
		since_source => $since_source,
		total => $total,
		volume => {
			surfaces => \%by_surface,
			paths => \%by_path,
			cache_hit => {
				hits => $cache_hits,
				known => $cache_known,
				rate => _guide_audit_pct($cache_hits, $cache_known),
				(length $local_device ? (local_device => $local_device) : ()),
				(@cache_devices ? (by_device => \@cache_devices) : ()),
			},
		},
		# Pen has no turn ledger, so its solo answer cache keeps its own small
		# running counter (hits, misses, when it was last written). It sits beside
		# the Guide's windowed cache_hit figures rather than inside them: one can
		# be windowed, the other cannot, so the report names the scopes apart.
		pen_answer_cache => {
			hits => $pen_hits,
			misses => $pen_misses,
			known => $pen_known,
			rate => _guide_audit_pct($pen_hits, $pen_known),
			(defined $pen_cache->{'updated'} && "$pen_cache->{'updated'}" =~ /^\d+$/
				? (updated => 0 + $pen_cache->{'updated'}) : ()),
			(length $pen_device ? (device => $pen_device) : ()),
			(@pen_devices ? (devices => \@pen_devices) : ()),
		},
		speed => {
			count => scalar @latency,
			avg => $avg,
			p50 => $p50,
			p95 => $p95,
			by_path => \%by_path_speed,
			fast_share => $fast_share,
			model_share => $model_share,
		},
		quality => {
			verdict => {
				good => $verdict_good,
				bad => $verdict_bad,
				unrated => $verdict_unrated,
			},
			outcome => \%outcome,
			action_ok => {
				ok => $action_yes,
				failed => $action_no,
				unknown => $action_unknown,
			},
			errors => {
				turns => $error_turns,
				distinct => scalar keys %errors,
				top => \@error_top,
			},
		},
		asks => {
			topics => \@top_topics,
			verbs => \@top_verbs,
			apps => \@top_apps,
			repeats => \@repeats,
		},
		misses => {
			total => $miss_total,
			unresolved => $miss_unresolved,
			corrected => $miss_corrected,
			worked => $miss_worked,
			fix => { open => $miss_fix{'open'}, worked => $miss_worked, corrected => $miss_corrected },
			verdict_bad => $miss_verdict,
			outcome_bad => $miss_outcome,
			unverified => $unverified,
			verify_miss => $verify_miss_turns,
			repeated => $miss_repeated,
			repeated_signatures => scalar(grep { $sig_count{$_} >= 2 } keys %sig_count),
			with_error => $miss_with_error,
			items => \@miss_out,
			semantic_pressure => {
				sufficient => $sufficient,
				misses => $miss_unresolved,
				fast_share => $fast_share,
				text => $pressure_text,
			},
		},
		memory => {
			pronoun_ellipsis => {
				total => $pronoun_total,
				failed => $memory_pronoun{'failed'},
				ignored => $memory_pronoun{'ignored'},
				unverified => $memory_pronoun{'unverified'},
				missing => $memory_pronoun{'missing'},
				items => [ map {
					{ outcome => $_->{'outcome'}, topic => $_->{'topic'}, path => $_->{'path'},
					  question => _guide_audit_excerpt($_->{'question'}) }
				} @pronoun_shown ],
			},
			recall => {
				total => $memory_recall_total,
				success => $memory_recall_success,
				failed => $memory_recall_total - $memory_recall_success,
				items => [ map {
					{ outcome => $_->{'outcome'}, succeeded => $_->{'succeeded'}, topic => $_->{'topic'},
					  path => $_->{'path'}, question => _guide_audit_excerpt($_->{'question'}) }
				} @recall_shown ],
			},
			choice_rescue => {
				total => $rescue_total,
				rate => _guide_audit_pct($rescue_total, $total),
				by_reason => \%rescue,
				trend => _guide_audit_rescue_trend(\@rescue_points, $window_start, $now, $days, $zone),
			},
		},
		candidates => \@candidates,
		# The request timer's own report, computed from guide_timing. It is
		# a separate block because its rows are per request and front door, not
		# per turn; a tree with no timer rows gets an empty block, never a guess.
		timing => (ref $opts{'timing'} eq 'HASH'
			? $opts{'timing'}
			: { requests => 0, sources => [], slowest => [] }),
	};
	$report->{'database'} = "$opts{'database'}" if defined $opts{'database'} && length $opts{'database'};
	$report->{'limit'} = $limit;
	$report->{'marker_before'} = 0 + $opts{'marker'}
		if defined $opts{'marker'} && "$opts{'marker'}" =~ /^\d+$/ && $opts{'marker'} > 0;
	$report->{'completion'} = $opts{'completion'} if ref $opts{'completion'} eq 'HASH';
	$report->{'persona'} = $opts{'persona'} if ref $opts{'persona'} eq 'HASH';
	$report->{'legacy'} = $opts{'legacy'} if ref $opts{'legacy'} eq 'HASH';
	return $report;
}

sub guide_audit_print {
	my ($r) = @_;
	printf "guide audit - last %d day(s)\n", $r->{'days'};
	if (defined $r->{'since'} && $r->{'since'} =~ /^\d+$/) {
		my $src = $r->{'since_source'} // 'days';
		my $label = $src eq 'marker' ? 'since the last audit marker'
			: $src eq 'since' ? 'since the requested time'
			: "last $r->{'days'} day(s)";
		printf "window from: %s (%s)\n",
			strftime('%Y-%m-%d %H:%M:%S', localtime(int($r->{'since'} / 1000))), $label;
	}
	if (defined $r->{'marker'} && $r->{'marker'} =~ /^\d+$/ && $r->{'marker'} > 0) {
		printf "audit marker: %s\n",
			strftime('%Y-%m-%d %H:%M:%S', localtime(int($r->{'marker'} / 1000)));
	}
	printf "database: %s\n",
		(defined $r->{'database'} && length $r->{'database'}) ? $r->{'database'} : '(unknown path)';
	printf "turns in window: %d\n", $r->{'total'};

	my $v = $r->{'volume'};
	my @surfaces = map { "$_ $v->{'surfaces'}{$_}" }
		grep { $v->{'surfaces'}{$_} } qw(ask act voice legacy remote embedded other);
	my @paths = map { "$_ $v->{'paths'}{$_}" }
		grep { $v->{'paths'}{$_} } qw(fast funnel model confirm remote legacy voice_brain intent draft cache data feel other);
	print "\n== VOLUME\n";
	print 'surfaces: ', (@surfaces ? join(', ', @surfaces) : '(none)'), "\n";
	print 'paths:    ', (@paths ? join(', ', @paths) : '(none)'), "\n";
	# Name the scope: the Guide's figure counts the turns that actually checked
	# the cache, hit and miss alike - the screen's act path and, since the voice
	# turn checks the same cache, the spoken turns too - so the rate has a real
	# denominator instead of the hits alone. Pen's own counter sits on the next
	# line because it has no turn ledger to window, and it is this machine's share
	# of a per-machine map, not a house total.
	printf "guide answer cache: %d hit(s) of %d turn(s) that checked it (%d%%)\n",
		$v->{'cache_hit'}{'hits'}, $v->{'cache_hit'}{'known'}, $v->{'cache_hit'}{'rate'};
	# The same figures cut by the device that checked the cache, under the Guide's
	# own line. One device's share is already the line above, so the breakdown
	# appears only when more than one has counted; the report lists the local
	# machine first and leaves out a device with no lookups. Each entry carries
	# the house's machine label where one was found (the caller passes the map),
	# so "computer" reads as "Dev (computer)" and an unknown key stays raw.
	my @guide_machines = ref $v->{'cache_hit'}{'by_device'} eq 'ARRAY'
		? @{ $v->{'cache_hit'}{'by_device'} } : ();
	if (scalar @guide_machines > 1) {
		print '  by machine: ', join(', ', map {
			my $name = (defined $_->{'label'} && !ref $_->{'label'} && length $_->{'label'})
				? $_->{'label'} : ($_->{'device'} // '?');
			sprintf('%s %d/%d (%d%%)', $name, $_->{'hits'} || 0,
				$_->{'known'} || 0, $_->{'rate'} || 0)
		} @guide_machines), "\n";
	}
	my $pen_cache = $r->{'pen_answer_cache'} || {};
	my $pen_device = $pen_cache->{'device'} || '';
	if (($pen_cache->{'known'} || 0) > 0) {
		printf "pen answer cache:   %d hit(s) of %d solo turn(s) (%d%%) on %s\n",
			$pen_cache->{'hits'} || 0, $pen_cache->{'known'} || 0, $pen_cache->{'rate'} || 0,
			(length $pen_device ? $pen_device : 'this machine');
	}
	else {
		print "pen answer cache:   no solo turn has checked it yet\n";
	}
	my @pen_machines = ref $pen_cache->{'devices'} eq 'ARRAY' ? @{ $pen_cache->{'devices'} } : ();
	if (scalar @pen_machines > 1) {
		print '  by machine: ', join(', ', map {
			sprintf('%s %d/%d (%d%%)', $_->{'device'} // '?', $_->{'hits'} || 0,
				$_->{'known'} || 0, $_->{'rate'} || 0)
		} @pen_machines), "\n";
	}

	my $sp = $r->{'speed'};
	print "\n== SPEED\n";
	if ($sp->{'count'}) {
		printf "latency: %d timed turn(s), avg %d ms, p50 %d ms, p95 %d ms\n",
			$sp->{'count'}, $sp->{'avg'}, $sp->{'p50'}, $sp->{'p95'};
		my @by_path = map {
			"$_ $sp->{'by_path'}{$_}{'avg'} ms ($sp->{'by_path'}{$_}{'count'})"
		} grep { exists $sp->{'by_path'}{$_} } qw(fast funnel model confirm remote legacy voice_brain intent draft cache data feel other);
		print 'by path: ', (@by_path ? join(', ', @by_path) : '(none)'), "\n";
	}
	else {
		print "latency: no timed turns\n";
	}
	printf "fast/funnel %d%% of turns; model/remote %d%%\n",
		$sp->{'fast_share'}, $sp->{'model_share'};

	# Where the milliseconds went, per front door and route. guide_timing is
	# machine-local and may be empty on a fresh tree; the compact form is one
	# speed line, the dearest stages and the two slowest requests.
	my $timing = $r->{'timing'} || {};
	print "\n== GUIDE TIMING\n";
	if (!($timing->{'requests'} || 0)) {
		print "no timed requests in this window\n";
	}
	else {
		subs::guide_timing_print($timing, compact => 1);
	}

	my $q = $r->{'quality'};
	print "\n== QUALITY\n";
	printf "verdict: good %d, bad %d, unrated %d\n",
		$q->{'verdict'}{'good'}, $q->{'verdict'}{'bad'}, $q->{'verdict'}{'unrated'};
	my %known_outcome = map { $_ => 1 } qw(confirmed verified unverified undone failed repeated ignored staged ran worked asked discarded handoff missing);
	my @outcomes = map { "$_ $q->{'outcome'}{$_}" }
		grep { $q->{'outcome'}{$_} } qw(confirmed verified unverified undone failed repeated ignored staged ran worked asked discarded handoff missing);
	my @extra = map { "$_ $q->{'outcome'}{$_}" }
		grep { !$known_outcome{$_} && $q->{'outcome'}{$_} } sort keys %{ $q->{'outcome'} };
	print 'outcome: ', (@outcomes || @extra ? join(', ', @outcomes, @extra) : '(none)'), "\n";
	printf "action_ok: ok %d, failed %d, unknown %d\n",
		$q->{'action_ok'}{'ok'}, $q->{'action_ok'}{'failed'}, $q->{'action_ok'}{'unknown'};
	# The named failure each failed turn kept. A count alone leaves the reader
	# with the old work of reconstructing the cause from args.
	printf "turns with a recorded error: %d\n", $q->{'errors'}{'turns'} // 0;
	foreach my $er ( @{ $q->{'errors'}{'top'} || [] } ) {
		printf "  %dx %s\n", $er->{'n'}, $er->{'error'};
	}

	# The completion/loop audit folded from guide_completion_audit.pl on the same
	# run. It is additive: a report without it (or a failed sibling run) says so
	# on one line and never hides the rest of the audit.
	print "\n== COMPLETION\n";
	my $comp = $r->{'completion'};
	if (ref $comp eq 'HASH' && $comp->{'ok'}) {
		my $csum = ref $comp->{'summary'} eq 'HASH' ? $comp->{'summary'} : {};
		my $cfind = ref $comp->{'findings'} eq 'ARRAY' ? $comp->{'findings'} : [];
		my $count = defined $comp->{'finding_count'} ? $comp->{'finding_count'} : scalar @{$cfind};
		printf "findings: %d (cap %d, repeat_failed %d, retry_after_success %d, claimed_unverified %d, staged_loop %d, no_terminal %d, waived_but_staged %d, pronoun_failed %d, recall_failed %d)\n",
			$count,
			map { $csum->{$_} || 0 }
			qw(cap repeat_failed retry_after_success claimed_unverified staged_loop no_terminal waived_but_staged pronoun_failed recall_failed);
		my $climit = (defined $r->{'limit'} && $r->{'limit'} =~ /^\d+$/ && $r->{'limit'} > 0) ? $r->{'limit'} : 10;
		my @shown = @{$cfind};
		@shown = @shown[0 .. $climit - 1] if @shown > $climit;
		foreach my $f ( @shown ) {
			my $flags = join(',', @{ (ref $f->{'flags'} eq 'ARRAY' ? $f->{'flags'} : []) });
			my $qtext = (defined $f->{'question'} && length $f->{'question'}) ? $f->{'question'} : '(none)';
			my $terminal = (defined $f->{'terminal'} && length $f->{'terminal'}) ? $f->{'terminal'} : 'none';
			printf "  [%s] %s - terminal: %s\n", $flags, $qtext, $terminal;
		}
	}
	else {
		my $err = (ref $comp eq 'HASH' && defined $comp->{'error'} && length $comp->{'error'})
			? $comp->{'error'} : 'not run';
		print "completion audit unavailable: $err\n";
	}

	# The persona audit folded from persona_audit.pl on the same run. It is
	# additive and answer-free: only counts, persona name/version, drift and
	# dependency phrases, never the answer text itself.
	print "\n== PERSONA\n";
	my $persona = $r->{'persona'};
	if (ref $persona eq 'HASH' && $persona->{'ok'}) {
		printf "turns: %d  rated: %d  liked: %d  rate: %d%%  handoffs: %d\n",
			$persona->{'turns'} // 0, $persona->{'rated'} // 0,
			$persona->{'liked'} // 0, $persona->{'rate'} // 0,
			$persona->{'handoffs'} // 0;
		my $perp = ref $persona->{'persona'} eq 'HASH' ? $persona->{'persona'} : {};
		my $pname = (defined $perp->{'name'} && length $perp->{'name'}) ? $perp->{'name'} : '(none)';
		printf "persona: %s  active v%d\n", $pname, $perp->{'active_version'} // 0;
		my @psurfaces = ref $persona->{'surfaces'} eq 'ARRAY' ? @{ $persona->{'surfaces'} } : ();
		my $pshown = 0;
		foreach my $s ( @psurfaces ) {
			last if $pshown >= 2;
			printf "surface %s: turns %d, landed %d, rated %d, liked %d, %d%%\n",
				$s->{'surface'} // '?', $s->{'turns'} // 0, $s->{'landed'} // 0,
				$s->{'rated'} // 0, $s->{'liked'} // 0, $s->{'rate'} // 0;
			$pshown++;
		}
		my @pdrift = ref $persona->{'drift'} eq 'ARRAY' ? @{ $persona->{'drift'} } : ();
		foreach my $d ( @pdrift ) {
			printf "drift: %s %d%% of %d rated\n",
				$d->{'surface'} // '?', $d->{'rate'} // 0, $d->{'rated'} // 0;
		}
		my $needy = ref $persona->{'neediness'} eq 'HASH' ? $persona->{'neediness'} : {};
		if (($needy->{'hits'} || 0) > 0) {
			my $by_phrase = ref $needy->{'by_phrase'} eq 'HASH' ? $needy->{'by_phrase'} : {};
			my @phrases = map { "$_ x$by_phrase->{$_}" } sort keys %{$by_phrase};
			print 'neediness: ' . ($needy->{'hits'} || 0) . ' turn(s) carry a dependency phrase';
			print ' (' . join(', ', @phrases) . ')' if @phrases;
			print "\n";
		}
	}
	else {
		my $err = (ref $persona eq 'HASH' && defined $persona->{'error'} && length $persona->{'error'})
			? $persona->{'error'} : 'not run';
		print "persona audit unavailable: $err\n";
	}

	# The retired-verb audit folded from guide_legacy_audit.pl on the same run.
	print "\n== LEGACY\n";
	my $legacy = $r->{'legacy'};
	if (ref $legacy eq 'HASH' && $legacy->{'ok'}) {
		my $retired = ref $legacy->{'retired'} eq 'ARRAY' ? $legacy->{'retired'} : [];
		my $counts = ref $legacy->{'counts'} eq 'HASH' ? $legacy->{'counts'} : {};
		my $total = defined $legacy->{'total'} ? $legacy->{'total'} : 0;
		printf "retired verbs: %d  total counted: %d\n", scalar @{$retired}, $total;
		if ($total == 0) {
			print "none counted\n";
		}
		else {
			my (%seen, @nonzero);
			foreach my $name ( @{$retired}, sort keys %{$counts} ) {
				next if $seen{$name}++;
				push @nonzero, $name if ($counts->{$name} || 0) != 0;
			}
			if (@nonzero) {
				my $map = ref $legacy->{'map'} eq 'HASH' ? $legacy->{'map'} : {};
				foreach my $name ( @nonzero ) {
					my $to = (defined $map->{$name} && length $map->{$name}) ? $map->{$name} : '';
					printf "  %s%s: %d\n", $name, (length $to ? " -> $to" : ''), $counts->{$name};
				}
			}
			else {
				print "none counted\n";
			}
		}
	}
	else {
		my $err = (ref $legacy eq 'HASH' && defined $legacy->{'error'} && length $legacy->{'error'})
			? $legacy->{'error'} : 'not run';
		print "legacy audit unavailable: $err\n";
	}

	my $a = $r->{'asks'};
	print "\n== WHAT PEOPLE ASK\n";
	my @topics = map { "$_->{'topic'} $_->{'n'}" } @{ $a->{'topics'} };
	print 'topics: ', (@topics ? join(', ', @topics) : '(none)'), "\n";
	my @verbs = map { "$_->{'verb'} $_->{'n'} ($_->{'failed'} failed)" } @{ $a->{'verbs'} };
	print 'verbs: ', (@verbs ? join(', ', @verbs) : '(none)'), "\n";
	my @apps = map { "$_->{'app'} $_->{'n'} ($_->{'failed'} failed)" } @{ $a->{'apps'} || [] };
	print 'apps: ', (@apps ? join(', ', @apps) : '(none)'), "\n";
	if (@{ $a->{'repeats'} }) {
		print "repeated questions:\n";
		foreach my $rr ( @{ $a->{'repeats'} } ) {
			printf "  %dx %s - \"%s\"\n", $rr->{'count'}, $rr->{'signature'}, $rr->{'question'};
		}
	}
	else {
		print "repeated questions: none\n";
	}

	my $m = $r->{'misses'};
	print "\n== MISSES\n";
	if (!$m->{'total'}) {
		print "no misses in this window\n";
	}
	else {
		printf "verdict 0: %d, outcome failed/undone: %d, repeated questions: %d (%d signature(s))\n",
			$m->{'verdict_bad'}, $m->{'outcome_bad'}, $m->{'repeated'}, $m->{'repeated_signatures'};
		if (($m->{'worked'} || 0) || ($m->{'corrected'} || 0)) {
			printf "fix marks: %d worked, %d corrected, %d open\n",
				$m->{'worked'} || 0, $m->{'corrected'} || 0,
				(($m->{'fix'} || {})->{'open'} || 0);
		}
		foreach my $it ( @{ $m->{'items'} } ) {
			printf "  [%s] %s%s - %s\n",
				join('+', @{ $it->{'kinds'} }),
				(defined $it->{'topic'} && length $it->{'topic'}) ? $it->{'topic'} : '-',
				(defined $it->{'path'} && length $it->{'path'}) ? "/$it->{'path'}" : '',
				$it->{'question'};
			printf "    turn: %s\n", $it->{'uuid'}
				if defined $it->{'uuid'} && length $it->{'uuid'};
			if (defined $it->{'fix_state'} && length $it->{'fix_state'}) {
				printf "    fix: %s%s\n", $it->{'fix_state'},
					(defined $it->{'fix_note'} && length $it->{'fix_note'}) ? ' - ' . $it->{'fix_note'} : '';
			}
			printf "    error: %s\n", $it->{'error'}
				if defined $it->{'error'} && length $it->{'error'};
			printf "    read-back: %s\n", $it->{'verify_miss'}
				if defined $it->{'verify_miss'} && length $it->{'verify_miss'};
		}
	}
	# An unverified write is inconclusive, not a definite miss: show it on its own
	# line rather than folding it into the failed/undone count above.
	printf "outcome unverified (inconclusive): %d\n", $m->{'unverified'}
		if $m->{'unverified'};
	printf "verify_miss: %d turn(s)\n", $m->{'verify_miss'}
		if $m->{'verify_miss'};
	print 'semantic pressure: ', $m->{'semantic_pressure'}{'text'}, "\n";

	my $mem = $r->{'memory'} || {};
	my $pronoun = $mem->{'pronoun_ellipsis'} || {};
	my $recall = $mem->{'recall'} || {};
	print "\n== MEMORY / RECALL\n";
	printf "bare pronoun misses: %d (failed %d, ignored %d, unverified %d, missing %d)\n",
		$pronoun->{'total'} // 0, $pronoun->{'failed'} // 0, $pronoun->{'ignored'} // 0,
		$pronoun->{'unverified'} // 0, $pronoun->{'missing'} // 0;
	foreach my $it ( @{ $pronoun->{'items'} || [] } ) {
		printf "  [pronoun] %s%s - %s\n",
			(defined $it->{'topic'} && length $it->{'topic'}) ? $it->{'topic'} : '-',
			(defined $it->{'path'} && length $it->{'path'}) ? "/$it->{'path'}" : '',
			$it->{'question'};
	}
	printf "explicit recall: %d turn(s), succeeded %d, missed %d\n",
		$recall->{'total'} // 0, $recall->{'success'} // 0, $recall->{'failed'} // 0;
	foreach my $it ( @{ $recall->{'items'} || [] } ) {
		printf "  [recall] %s%s - %s\n",
			(defined $it->{'topic'} && length $it->{'topic'}) ? $it->{'topic'} : '-',
			(defined $it->{'path'} && length $it->{'path'}) ? "/$it->{'path'}" : '',
			$it->{'question'};
	}
	my $cr = $mem->{'choice_rescue'} || {};
	my $cr_by = $cr->{'by_reason'} || {};
	my @cr_reasons = map { "$_ $cr_by->{$_}" } sort keys %{ $cr_by };
	printf "choice rescue: %d turn(s), %d%% (%s)\n",
		$cr->{'total'} // 0, $cr->{'rate'} // 0, (@cr_reasons ? join(', ', @cr_reasons) : 'none');
	my $cr_trend = $cr->{'trend'} || [];
	if (@$cr_trend) {
		my @shown = @$cr_trend;
		splice(@shown, 0, @shown - 12) if @shown > 12;
		print 'choice rescue trend: ', join(', ', map { ($_->{'label'} || '') . ' ' . ($_->{'rate'} || 0) . '%' } @shown), "\n";
	}

	print "\n== LEARNED SIGNAL\n";
	if (@{ $r->{'candidates'} }) {
		foreach my $c ( @{ $r->{'candidates'} } ) {
			printf "  %s (%s, good %d, bad %d)\n",
				$c->{'rule'},
				(defined $c->{'app'} && length $c->{'app'}) ? $c->{'app'} : '-',
				$c->{'good'} // 0, $c->{'bad'} // 0;
		}
	}
	else {
		print "  no repeated shape ready to teach yet\n";
	}

	print "\n== RELATED AUDITS\n";
	print "  perl scripts/guide_test.pl --strict\n";
	printf "  perl scripts/data_plan_audit.pl --days %d\n", $r->{'days'} // 7;
	print "  qa/guide-replay/bench.pl --ledger\n";
	print "\ndone - audit marker saved.\n";
}

# The house audit marker for a named --db store: read the `all` row when there
# is one, and upsert it after a run so the next default audit starts here.
sub _guide_audit_db_marker {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	my $rows = eval {
		_guide_audit_db_rows($path,
			q{select value from settings where app = '__president' and setting = 'guide_audit_marker' and (device = 'all' or device is null or device = '') order by cast(server_time as integer) desc limit 1});
	};
	return 0 unless ref $rows eq 'ARRAY' && @{$rows};
	my $v = $rows->[0]{'value'};
	return (defined $v && !ref $v && "$v" =~ /^\d+$/ && $v > 0) ? 0 + $v : 0;
}

sub _guide_audit_db_marker_set {
	my ($path, $when) = @_;
	return 0 unless defined $path && length $path
		&& defined $when && !ref $when && "$when" =~ /^\d+$/ && $when > 0;
	require DBI;
	my $dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	return 0 unless $dbh;
	my $ok = eval {
		my $has = $dbh->selectall_arrayref("select name from pragma_table_info('settings')", { Slice => {} });
		my %col = map { ($_->{'name'} // '') => 1 } grep { ref $_ eq 'HASH' } @{ ref $has eq 'ARRAY' ? $has : [] };
		return 0 unless $col{'app'} && $col{'setting'} && $col{'value'};
		my %set = ( value => "$when" );
		$set{'timestamp'} = "$when" if $col{'timestamp'};
		$set{'server_time'} = "$when" if $col{'server_time'};
		my @keys = sort keys %set;
		$dbh->do('update settings set ' . join(', ', map { "$_ = ?" } @keys)
			. " where app = '__president' and setting = 'guide_audit_marker' and device = 'all'",
			undef, @set{@keys});
		my $changed = $dbh->selectrow_array('select changes()') || 0;
		unless ($changed) {
			my %ins = ( app => '__president', setting => 'guide_audit_marker', device => 'all', value => "$when" );
			$ins{'timestamp'} = "$when" if $col{'timestamp'};
			$ins{'server_time'} = "$when" if $col{'server_time'};
			my @ikeys = sort keys %ins;
			$dbh->do('insert into settings (' . join(', ', @ikeys) . ') values (' . join(', ', ('?') x @ikeys) . ')',
				undef, @ins{@ikeys});
		}
		1;
	};
	eval { $dbh->disconnect };
	return $ok ? 1 : 0;
}

# --mark against a named --db store uses a direct read-write handle so it never
# touches the house database or needs the app's config. The columns must exist;
# the app's own migration adds them on first start.
sub _guide_audit_db_mark {
	my ($path, $uuid, $state, $note) = @_;
	return 0 unless defined $path && length $path && defined $uuid && length $uuid;
	require DBI;
	my $dbh = eval {
		DBI->connect("dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	return 0 unless $dbh;
	my $cols = eval { $dbh->selectall_arrayref('pragma table_info(guide_turn)', { Slice => {} }) } || [];
	my %has = map { $_->{'name'} => 1 } grep { ref $_ eq 'HASH' } @{$cols};
	unless ($has{'fix_state'} && $has{'fix_at'} && $has{'fix_note'}) {
		eval { $dbh->disconnect };
		return 0;
	}
	my ($ok, $changed) = (0, 0);
	if ($state eq 'open') {
		$ok = eval {
			$dbh->do('update guide_turn set fix_state = ?, fix_at = ?, fix_note = ? where uuid = ?',
				undef, '', '', '', $uuid);
			$changed = $dbh->selectrow_array('select changes()') || 0;
			1;
		};
	}
	elsif (defined $note) {
		my $text = _guide_audit_fix_note($note);
		my $now = int(time() * 1000);
		$ok = eval {
			$dbh->do('update guide_turn set fix_state = ?, fix_at = ?, fix_note = ? where uuid = ?',
				undef, $state, "$now", $text, $uuid);
			$changed = $dbh->selectrow_array('select changes()') || 0;
			1;
		};
	}
	else {
		my $now = int(time() * 1000);
		$ok = eval {
			$dbh->do('update guide_turn set fix_state = ?, fix_at = ? where uuid = ?',
				undef, $state, "$now", $uuid);
			$changed = $dbh->selectrow_array('select changes()') || 0;
			1;
		};
	}
	eval { $dbh->disconnect };
	return ($ok && $changed) ? 1 : 0;
}

sub _guide_audit_db_rows {
	my ($path, $sql, @bind) = @_;
	require DBI;
	my $dbh = eval {
		DBI->connect("dbi:SQLite:uri=file:$path?mode=ro", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	$dbh ||= eval {
		DBI->connect("dbi:SQLite:dbname=$path", '', '',
			{ RaiseError => 1, PrintError => 0 });
	};
	return undef unless $dbh;
	eval { $dbh->do('PRAGMA query_only=ON') };
	my $rows = eval { $dbh->selectall_arrayref($sql, { Slice => {} }, @bind) };
	my $err = $@;
	eval { $dbh->disconnect };
	die $err if $err;
	return $rows;
}

sub main {
	my (@argv) = @_;
	my ($days, $limit, $json, $help, $db_opt) = (7, 10, 0, 0, '');
	my ($days_given, $since_opt);
	my ($mark, $mark_state, $note);
	for (my $i = 0; $i < @argv; $i++) {
		my $arg = $argv[$i];
		if ($arg eq '--days') {
			unless (defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/ && $argv[$i + 1] > 0) {
				print STDERR "guide audit: --days needs a positive number\n";
				return 2;
			}
			$days = $argv[++$i];
			$days_given = 1;
		}
		elsif ($arg eq '--since' || $arg =~ /^--since=(.+)$/) {
			my $raw = $arg =~ /^--since=(.+)$/ ? $1 : $argv[++$i];
			my $ms = _guide_audit_since_ms($raw);
			unless (defined $ms && $ms >= 0) {
				print STDERR "guide audit: --since needs epoch milliseconds or YYYY-MM-DD\n";
				return 2;
			}
			$since_opt = $ms;
		}
		elsif ($arg eq '--limit' && defined $argv[$i + 1] && $argv[$i + 1] =~ /^\d+$/) {
			$limit = $argv[$i + 1];
		}
		elsif ($arg eq '--db') {
			unless (defined $argv[$i + 1] && length $argv[$i + 1]) {
				print STDERR "guide audit: --db needs a path\n";
				return 2;
			}
			$db_opt = $argv[++$i];
		}
		elsif ($arg eq '--mark' || $arg =~ /^--mark=(.+)$/) {
			my $spec = $arg =~ /^--mark=(.+)$/ ? $1 : $argv[++$i];
			unless (defined $spec && length $spec) {
				print STDERR "guide audit: --mark needs UUID=worked|corrected|open\n";
				return 2;
			}
			if ($spec =~ /=/) {
				($mark, $mark_state) = split /=/, $spec, 2;
			}
			elsif ($arg eq '--mark' && defined $argv[$i + 1] && $argv[$i + 1] !~ /^--/) {
				$mark = $spec;
				$mark_state = $argv[++$i];
			}
			else {
				print STDERR "guide audit: --mark needs UUID=worked|corrected|open\n";
				return 2;
			}
		}
		elsif ($arg eq '--note') {
			unless (defined $argv[$i + 1]) {
				print STDERR "guide audit: --note needs text\n";
				return 2;
			}
			$note = $argv[++$i];
		}
		elsif ($arg eq '--json') { $json = 1 }
		elsif ($arg eq '--help' || $arg eq '-h') { $help = 1 }
	}
	$days = 7 unless $days > 0;
	$limit = 10 unless $limit > 0;
	if (defined $note && !defined $mark) {
		print STDERR "guide audit: --note needs --mark\n";
		return 2;
	}
	my $fix_state;
	if (defined $mark) {
		unless (defined $mark && length $mark) {
			print STDERR "guide audit: --mark needs a turn uuid\n";
			return 2;
		}
		$fix_state = _guide_audit_fix_state($mark_state);
		unless (defined $fix_state) {
			print STDERR "guide audit: state must be worked, corrected or open\n";
			return 2;
		}
	}

	# Help answers before the script looks at a tree, a database or a module
	# beyond Mojo::JSON - so `--help` is safe on a machine with no house.
	if ($help) {
		print <<'USAGE';
guide_audit.pl - the Guide's turn ledger, measured over the last N days

  perl scripts/guide_audit.pl [--days N | --since TIME] [--limit N] [--db PATH] [--json]
  perl scripts/guide_audit.pl --mark UUID=worked|corrected|open [--note TEXT] [--db PATH] [--json]

  --days N    how many calendar days back to report (default: since the last
              audit marker, or 7 days when no audit has run yet). Do not pass
              --days 7 by default: an explicit window ignores the marker and
              re-reviews turns already audited and fixed.
  --since TIME look from TIME (epoch milliseconds or YYYY-MM-DD) instead of the
              audit marker; explicit windows do not use the marker
  --limit N   how many rows each top list shows (default 10)
  --db PATH   database to read (default the house's own database); also passed
              to the completion, persona and legacy audits
  --json      print the same report as one JSON object
  --mark UUID=STATE
              mark what the audit did about one bad turn: worked (code worked
              on), corrected (the call is corrected), or open (clear the mark).
              This is the script's only write; the report itself is read-only.
  --note TEXT optional pointer stored with --mark (bounded and redacted)
  --help      this text

Reads guide_turn and guide_timing, and prints volume (surface, path, the Guide's
answer-cache hit
rate with its misses - screen and voice turns alike - cut by device when more
than one has counted, naming a device after its machine where the house knows
one - Pen's own answer-cache
counter for this machine, with each machine listed when more than one has
counted), speed (avg/p50/p95,
by path, fast share), the request timer's stage breakdown by front door and
route (GUIDE TIMING: whisper, prompt, model, ledger), quality (verdict, outcome,
action_ok), the completion/loop audit folded from guide_completion_audit.pl
(COMPLETION), the persona audit folded from persona_audit.pl (PERSONA), the
retired-verb audit folded from guide_legacy_audit.pl (LEGACY), what people ask
(topics, verbs, apps, repeated questions), the
misses, a memory/recall check (MEMORY / RECALL: bare pronoun misses, explicit
recall success, choice rescues and their trend), a semantic-pressure verdict, the
rule candidates the ledger is ready to teach, and a RELATED AUDITS list naming
the companion read-only commands:
  perl scripts/guide_test.pl --strict
  perl scripts/data_plan_audit.pl --days N
  qa/guide-replay/bench.pl --ledger
The report saves the house audit marker (guide_audit_marker) to now; --mark
also updates one turn's fix mark. Nothing else is written.
USAGE
		return 0;
	}

	# Resolve the sibling paths and a --db path before the chdir to the repo root:
	# the sibling scripts are beside this one, and a relative --db is relative to
	# the caller.
	my $bin_dir = File::Spec->rel2abs($FindBin::Bin);
	my $db_override = length $db_opt ? File::Spec->rel2abs($db_opt) : '';

	chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";

	my $using_override = length $db_override ? 1 : 0;
	my ($now, $db_path);
	if ($using_override) {
		$now = int(time() * 1000);
		$db_path = $db_override;
	}
	else {
		require './perl/subroutines.pl';
		$now = &subs::rightNow();
		$db_path = (defined &subs::database_path) ? eval { &subs::database_path() } : '';
	}
	$db_path = '' unless defined $db_path;
	unless (length $db_path && -e $db_path) {
		print STDERR 'guide audit: no database at ' . ($db_path || '(unknown path)')
			. " - run this from the house's own tree\n";
		return 2;
	}

	if (defined $mark) {
		my $ok = $using_override
			? _guide_audit_db_mark($db_path, $mark, $fix_state, $note)
			: (eval { &subs::guide_turn_audit_mark($mark, $fix_state, $note) } ? 1 : 0);
		if ($json) {
			print decode('UTF-8', Mojo::JSON::encode_json({
				ok => $ok ? 1 : 0, uuid => $mark, state => $fix_state,
				(defined $note && $fix_state ne 'open' ? (note => _guide_audit_fix_note($note)) : ()),
			})), "\n";
		}
		elsif ($ok) {
			print 'marked ' . $mark . ' as ' . $fix_state;
			print ' - ' . _guide_audit_fix_note($note)
				if defined $note && length $note && $fix_state ne 'open';
			print "\n";
		}
		else {
			print STDERR 'guide audit: could not mark ' . $mark . " (turn not found, or the ledger has no fix columns yet)\n";
		}
		return $ok ? 0 : 1;
	}

	my $marker = $using_override
		? _guide_audit_db_marker($db_path)
		: (eval { &subs::guide_audit_marker() } || 0);
	$marker = 0 unless defined $marker && "$marker" =~ /^\d+$/ && $marker > 0;
	my ($window_start, $since_source);
	if (defined $since_opt) {
		$window_start = $since_opt;
		$since_source = 'since';
	}
	elsif ($days_given) {
		$window_start = $now - $days * 86400 * 1000;
		$since_source = 'days';
	}
	elsif ($marker > 0) {
		$window_start = $marker;
		$since_source = 'marker';
	}
	else {
		$window_start = $now - $days * 86400 * 1000;
		$since_source = 'default';
	}
	my $span_ms = $now - $window_start;
	my $window_days = $since_source eq 'days' ? $days
		: ($span_ms > 0 ? int($span_ms / 86400000 + 0.999) : 1);
	$window_days = 1 if $window_days < 1;
	$days = $window_days;
	my $since = $window_start;
	my $ledger_sql = q{select * from guide_turn where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? and coalesce(path, '') <> 'semantic_shadow' order by cast(timestamp as integer) desc};
	my $timing_sql = q{select * from guide_timing where cast(timestamp as integer) >= ? and cast(timestamp as integer) <= ? order by cast(timestamp as integer) desc};
	my ($rows, $timing_rows, $candidates, $pen_answer_cache, $local_device, $device_labels, $zone);
	if ($using_override) {
		# A named --db is a throwaway or another tree's file: read it directly
		# and read-only, and skip the domain helpers that open the house's own
		# database (and the config they need). The report still computes every
		# figure from these rows.
		$rows = eval { _guide_audit_db_rows($db_path, $ledger_sql, $since, $now) };
		$timing_rows = eval { _guide_audit_db_rows($db_path, $timing_sql, $since, $now) };
		eval { require "$bin_dir/../lib/JawnOS/Domain/GuideTiming.pm"; 1 };
		$candidates = [];
		$pen_answer_cache = {};
		$local_device = '';
		$device_labels = {};
		$zone = $ENV{'TZ'} || 'UTC';
	}
	else {
		$rows = eval {
			&subs::db_query($ledger_sql, $since, $now)->hashes->to_array;
		};
		# guide_rule_candidates is a read. A failure to compute it is an empty
		# block, never a reason to fail the report over the turns themselves.
		$candidates = eval { &subs::guide_rule_candidates() };
		$candidates = [] unless ref $candidates eq 'ARRAY';

		# Pen's own answer-cache counter, read beside the ledger. A failure to
		# read it is an empty block, never a failed report over the Guide's
		# turns.
		$pen_answer_cache = eval { &subs::pen_answer_cache_stats() };
		$pen_answer_cache = {} unless ref $pen_answer_cache eq 'HASH';

		# The Guide's request timer, read beside the ledger. The table is
		# machine-local and may not exist on a tree whose migration has not
		# run; either way the audit still reports the turns, and the timing
		# block says there are none rather than failing the whole report.
		$timing_rows = eval {
			&subs::db_query($timing_sql, $since, $now)->hashes->to_array;
		};
		$local_device = eval { &subs::device_setter() } || '';
		$device_labels = eval { &subs::guide_audit_device_labels() } || {};
		$zone = eval { &subs::clock_zone_house() } || 'UTC';
	}
	unless (defined $rows) {
		print STDERR "guide audit: the turn ledger could not be read\n";
		return 2;
	}

	$timing_rows = [] unless defined $timing_rows;
	my $timing = eval {
		&subs::guide_timing_report($timing_rows, $now, days => $days, limit => $limit)
	};
	$timing = { requests => 0, sources => [], slowest => [] }
		unless ref $timing eq 'HASH';

	# The completion/loop audit runs as a sibling process - it defines its own
	# main(), so it is never required into this one. A failure here is recorded
	# as ok=0 with the reason and never fails the main audit or its exit code.
	my $completion = { ok => 0, error => 'the checkout has no scripts/guide_completion_audit.pl' };
	my $completion_script = "$bin_dir/guide_completion_audit.pl";
	if (-f $completion_script) {
		my ($cout, $ccode) = ('', 1);
		my $started = eval {
			open(my $cfh, '-|', $^X, $completion_script, '--json', '--days', $days, '--db', $db_path)
				or die "open: $!\n";
			local $/;
			$cout = <$cfh> // '';
			close $cfh;
			$ccode = $? >> 8;
			1;
		};
		if (!$started) {
			$completion = { ok => 0, error => 'the completion audit could not start' };
		}
		elsif ($ccode != 0) {
			$completion = { ok => 0, error => 'the completion audit did not return a report' };
		}
		else {
			my $cdata = eval { Mojo::JSON::decode_json($cout) };
			if (ref $cdata eq 'HASH') {
				$cdata->{'ok'} = 1;
				$completion = $cdata;
			}
			else {
				$completion = { ok => 0, error => 'the completion audit returned invalid JSON' };
			}
		}
	}

	# The persona audit runs as a sibling too: its own main() would exit this
	# process if required. It receives the same --db and window. A failure is
	# recorded as ok=0 and never fails the main audit or its exit code.
	my $persona = { ok => 0, error => 'the checkout has no scripts/persona_audit.pl' };
	my $persona_script = "$bin_dir/persona_audit.pl";
	if (-f $persona_script) {
		my ($pout, $pcode) = ('', 1);
		my $started = eval {
			open(my $pfh, '-|', $^X, $persona_script, '--json', '--days', $days, '--db', $db_path)
				or die "open: $!\n";
			local $/;
			$pout = <$pfh> // '';
			close $pfh;
			$pcode = $? >> 8;
			1;
		};
		if (!$started) {
			$persona = { ok => 0, error => 'the persona audit could not start' };
		}
		elsif ($pcode != 0) {
			$persona = { ok => 0, error => 'the persona audit did not return a report' };
		}
		else {
			my $pdata = eval { Mojo::JSON::decode_json($pout) };
			if (ref $pdata eq 'HASH') {
				$pdata->{'ok'} = 1;
				$persona = $pdata;
			}
			else {
				$persona = { ok => 0, error => 'the persona audit returned invalid JSON' };
			}
		}
	}

	# The legacy-verb audit runs the same way against the same database.
	my $legacy = { ok => 0, error => 'the checkout has no scripts/guide_legacy_audit.pl' };
	my $legacy_script = "$bin_dir/guide_legacy_audit.pl";
	if (-f $legacy_script) {
		my ($lout, $lcode) = ('', 1);
		my $started = eval {
			open(my $lfh, '-|', $^X, $legacy_script, '--json', '--db', $db_path)
				or die "open: $!\n";
			local $/;
			$lout = <$lfh> // '';
			close $lfh;
			$lcode = $? >> 8;
			1;
		};
		if (!$started) {
			$legacy = { ok => 0, error => 'the legacy audit could not start' };
		}
		elsif ($lcode != 0) {
			$legacy = { ok => 0, error => 'the legacy audit did not return a report' };
		}
		else {
			my $ldata = eval { Mojo::JSON::decode_json($lout) };
			if (ref $ldata eq 'HASH') {
				$ldata->{'ok'} = 1;
				$legacy = $ldata;
			}
			else {
				$legacy = { ok => 0, error => 'the legacy audit returned invalid JSON' };
			}
		}
	}

	my $report = guide_audit_report($rows, $now,
		days => $days,
		since => $window_start,
		since_source => $since_source,
		marker => $marker,
		limit => $limit,
		candidates => $candidates,
		pen_answer_cache => $pen_answer_cache,
		timing => $timing,
		database => $db_path,
		local_device => $local_device,
		device_labels => $device_labels,
		zone => $zone,
		completion => $completion,
		persona => $persona,
		legacy => $legacy,
	);
	$report->{'marker'} = $now;
	my $marker_saved = $using_override
		? _guide_audit_db_marker_set($db_path, $now)
		: (eval { &subs::guide_audit_marker_set($now) } ? 1 : 0);
	print STDERR "guide audit: the audit marker could not be saved\n" unless $marker_saved;

	if ($json) {
		print decode('UTF-8', Mojo::JSON::encode_json($report)), "\n";
		return 0;
	}

	guide_audit_print($report);
	return 0;
}

exit(main(@ARGV)) unless caller;

1;

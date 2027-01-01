package subs;

# Typed, dated facts for the Guide's learned material, evaluated by the bounded
# Datalog engine. The sealed handbook/journal_guide_profile is the only store:
# each fact names a predicate, typed arguments, the adapter that observed it, a
# scope, a date and an evidence pointer (an entry uuid or a house setting and
# section) - never a raw journal, Notes or message body. Display text stays in
# the profile and is resolved only when a prompt line is rendered.
#
# The rules are declared in perl/gb/guide_facts.jawncode. This module is the
# pure seam: it turns the sealed profile into ground terms, evaluates the
# program and renders bounded lines. It never writes to the profile or the
# database. Deriving the facts from the cached profile (rather than a second
# copy) keeps every adapter and gate exactly as it is; each section's cache
# stamp is the fact's source tick and the setting/section is its pointer.
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Slurp qw(read_file);

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD, so
# it is false in a fresh worker until the module happens to load. Ask the
# Loader's map instead (subs::provides) when the Loader is loaded.
my $_subs_provides = sub {
	my ($name) = @_;
	return (defined &subs::provides && subs::provides($name)) ? 1 : 0;
};
use Digest::SHA qw(sha256_hex);
use File::Spec ();

my $PROGRAM_SOURCE;
my $PROGRAM_PATH;

# The order the line builder emits house sections in; the renderer keeps it so
# the rule path and the fallback produce the same prompt.
my @HOUSE_SECTIONS = (
	[ appointments  => 'schedule' ],
	[ money         => 'money' ],
	[ communication => 'contact' ],
	[ agents        => 'agent' ],
	[ place         => 'place' ],
);
my $DAY_MS = 86_400_000;

sub _guide_facts_load {
	require JawnOS::Domain::Datalog;
	require JawnOS::Domain::CapabilityLang;
	return;
}

sub _guide_facts_text {
	my ($value, $max) = @_;
	return '' if !defined $value || ref $value;
	my $s = "$value";
	$s =~ s/[\r\n\t]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return defined $max ? substr($s, 0, $max) : $s;
}

sub _guide_facts_number {
	my ($value, $default) = @_;
	return $default if !defined $value || ref $value || "$value" !~ /^-?\d+(?:\.\d+)?$/;
	return 0 + $value;
}

sub _guide_facts_day {
	my ($ts) = @_;
	return '' unless defined $ts && "$ts" =~ /^\d+$/;
	my @t = localtime(int($ts / 1000));
	return sprintf('%04d-%02d-%02d', $t[5] + 1900, $t[4] + 1, $t[3]);
}

sub _guide_facts_digest {
	my ($text) = @_;
	return substr(sha256_hex(_guide_facts_text($text, 500)), 0, 16);
}

# The program lives beside the other jawncode, resolved from the install tree so
# a test sandbox (whose perl/ is a symlink to the checkout) and the packaged app
# both find the one checked-in source. A module-relative path is the fallback
# when the file was required by absolute path.
sub _guide_facts_program_path {
	return $PROGRAM_PATH if defined $PROGRAM_PATH;
	my @candidates;
	my $self = __FILE__;
	if (defined $self && File::Spec->file_name_is_absolute($self)) {
		push @candidates, File::Spec->catfile(dirname($self), '..', '..', '..', 'perl', 'gb', 'guide_facts.jawncode');
	}
	push @candidates, $subs::install_dir if defined $subs::install_dir && length $subs::install_dir;
	push @candidates, eval { &subs::install_dir() } if $_subs_provides->('install_dir');
	push @candidates, '.';
	for my $root (@candidates) {
		next unless defined $root && length $root;
		my $path = File::Spec->catfile($root, 'perl', 'gb', 'guide_facts.jawncode');
		next unless -f $path;
		$PROGRAM_PATH = abs_path($path) // $path;
		return $PROGRAM_PATH;
	}
	$PROGRAM_PATH = abs_path(File::Spec->catfile(dirname($self), '..', '..', '..', 'perl', 'gb', 'guide_facts.jawncode'));
	return $PROGRAM_PATH;
}

# The declared program. A caller may inject a source for tests; otherwise the
# checked-in jawncode is the one source of truth. A missing file is an error,
# never a silently re-implemented second rule set.
sub guide_facts_program {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return $opts->{'program'} if defined $opts->{'program'} && !ref $opts->{'program'};
	if (!defined $PROGRAM_SOURCE) {
		my $path = _guide_facts_program_path();
		return undef unless defined $path && length $path;
		$PROGRAM_SOURCE = eval { read_file($path) };
		return undef unless defined $PROGRAM_SOURCE;
	}
	return $PROGRAM_SOURCE;
}

# Turn a list of typed facts into ground terms. Shared by the profile path and
# the pure test seam so the rules always see the same shape:
#   (observed PRED ARG SCOPE SOURCE TS REF)
#   (entry REF UUID)            - a journal fact's evidence pointer
#   (vented_ref REF)            - a heat-of-the-moment feeling's pointer
#   (vented_entry UUID)         - the entry a venting feeling came from
#   (cutoff SCOPE MS)           - feeling 7 days, house 30 days, identity 0
#   (asked TOPIC)               - the question's enabled, relevant topics
# Only typed values, digests, pointers, dates and source names enter a term.
sub _guide_facts_terms {
	my ($facts, $opts) = @_;
	my @terms;
	my $arg_key = sub {
		join(':', map { ref $_ eq 'HASH' ? ($_->{'value'} // '') : $_ } @{ $_[0] || [] });
	};
	for my $fact (@{ $facts || [] }) {
		next unless ref $fact eq 'HASH' && defined $fact->{'pred'};
		push @terms, [
			'observed', $fact->{'pred'}, $arg_key->($fact->{'args'}),
			$fact->{'scope'} || 'house', $fact->{'source'} || 'unknown',
			_guide_facts_number($fact->{'ts'}, 0), $fact->{'ref'} || '',
		];
		my $uuid = ref $fact->{'evidence'} eq 'HASH'
			? _guide_facts_text($fact->{'evidence'}->{'uuid'}, 80)
			: '';
		push @terms, [ 'entry', $fact->{'ref'} || '', $uuid ] if length $uuid;
		my $venting = ($fact->{'pred'} // '') eq 'feeling_venting'
			|| grep { ref $_ eq 'HASH' && ($_->{'value'} // '') eq 'venting' }
				@{ ref $fact->{'args'} eq 'ARRAY' ? $fact->{'args'} : [] };
		if ($venting) {
			push @terms, [ 'vented_ref', $fact->{'ref'} || '' ];
			push @terms, [ 'vented_entry', $uuid ] if length $uuid;
		}
	}
	my $now = _guide_facts_number($opts->{'now'}, undef);
	$now = 1_800_000_000_000 unless defined $now;
	push @terms, [ 'cutoff', 'feeling',  $now - 7 * $DAY_MS ];
	push @terms, [ 'cutoff', 'house',    $now - 30 * $DAY_MS ];
	push @terms, [ 'cutoff', 'identity', 0 ];
	my $topics = ref $opts->{'topics'} eq 'HASH' ? $opts->{'topics'} : {};
	push @terms, [ 'asked', $_ ] for sort keys %{$topics};

	# The source gate. A fact may answer only from a source the person has
	# opted in to *now*: the ticked house sections and journal question, and
	# only the named mail/chat/phone message sources. A pure seam that supplies
	# no allowed set keeps the old behaviour by allowing every source present.
	my $allowed = $opts->{'allowed_sources'};
	my %allowed_seen;
	if (ref $allowed eq 'HASH' || ref $allowed eq 'ARRAY') {
		for my $source (ref $allowed eq 'HASH' ? sort keys %{$allowed} : @{$allowed}) {
			next unless defined $source && !ref $source && length $source;
			push @terms, [ 'source_allowed', $source ] unless $allowed_seen{$source}++;
		}
	}
	else {
		for my $fact (@{ $facts || [] }) {
			next unless ref $fact eq 'HASH';
			my $source = $fact->{'source'} || 'unknown';
			push @terms, [ 'source_allowed', $source ] unless $allowed_seen{$source}++;
		}
	}
	return \@terms;
}

# Turn the sealed profile into typed facts plus the display lines the facts
# resolve to. Pure: no database reads, no writes, no model calls. The `display`
# map is keyed by the same pointer a fact carries and holds only profile/house
# summary lines; it is the only place the person's own words appear.
sub guide_facts_from_profile {
	my ($profile, $opts) = @_;
	$profile = {} unless ref $profile eq 'HASH';
	$opts = {} unless ref $opts eq 'HASH';
	my $now = _guide_facts_number($opts->{'now'}, undef);

	my (@facts, %display);
	my $push = sub {
		my ($fact, $lines) = @_;
		push @facts, $fact;
		my @clean = grep { length } map { _guide_facts_text($_, undef) } @{ $lines || [] };
		$display{ $fact->{'ref'} } = \@clean if @clean;
	};

	# Journal / Notes summary: a feeling (mood in the moment when venting) and
	# one identity fact per stated summary. Only pointers and typed arguments
	# enter the fact; the person's own summary stays in `display`.
	if (ref $profile->{'feeling'} eq 'HASH') {
		my $f = $profile->{'feeling'};
		my $label = _guide_facts_text($f->{'label'}, 80);
		my $ts = _guide_facts_number($f->{'ts'}, 0);
		my $uuid = _guide_facts_text($f->{'uuid'}, 80);
		if (length $label && $ts && (!defined $now || $ts <= $now + $DAY_MS)) {
			my $venting = $f->{'venting'} ? 1 : 0;
			my $intensity = _guide_facts_number($f->{'intensity'}, 60);
			my $ref = 'journal:' . $uuid . ':feeling';
			my $line = 'They wrote on ' . _guide_facts_day($ts)
				. ($venting ? ', venting,' : '') . ' that they felt ' . $label;
			$line .= ' (intensity ' . $intensity . '/100)';
			my $evidence = _guide_facts_text($f->{'evidence'}, 200);
			$line .= ' - "' . $evidence . '"' if length $evidence;
			$push->({
				pred => $venting ? 'feeling_venting' : 'feeling',
				args => [
					{ type => 'digest', value => _guide_facts_digest($label) },
					{ type => 'number', value => $intensity },
					{ type => 'enum',   value => $venting ? 'venting' : 'grounded' },
				],
				source => 'journal', scope => 'feeling',
				date => _guide_facts_day($ts), ts => $ts,
				evidence => { uuid => $uuid }, ref => $ref,
			}, [ $line . '.' ]);
		}
	}
	if (ref $profile->{'facts'} eq 'ARRAY') {
		for my $item (@{ $profile->{'facts'} }) {
			next unless ref $item eq 'HASH';
			my $text = _guide_facts_text($item->{'text'}, 200);
			my $ts = _guide_facts_number($item->{'ts'}, 0);
			next unless length $text && $ts;
			my $kind = _guide_facts_text($item->{'kind'}, 20) || 'value';
			my $uuid = _guide_facts_text($item->{'uuid'}, 80);
			my $digest = _guide_facts_digest($text);
			my $ref = 'journal:' . $uuid . ':identity:' . $digest;
			my $line = '- (' . $kind . ') ' . $text . ' (stated ' . _guide_facts_day($ts) . ')';
			$push->({
				pred => 'identity',
				args => [ { type => 'enum', value => $kind }, { type => 'digest', value => $digest } ],
				source => 'journal', scope => 'identity',
				date => _guide_facts_day($ts), ts => $ts,
				evidence => { uuid => $uuid }, ref => $ref,
			}, [ $line ]);
		}
	}

	# Message bodies the person opted in to per source: mail, chat and phone.
	# The sealed profile keeps only the derived fact (kind, text, date, source
	# and the message pointer); the body itself is never stored. The source
	# names the gate, and the declared rule refuses a fact whose source is not
	# ticked now even while it stays in the profile.
	if (ref $profile->{'messages'} eq 'HASH') {
		for my $source (qw(mail chat phone)) {
			my $box = $profile->{'messages'}->{$source};
			next unless ref $box eq 'HASH' && ref $box->{'facts'} eq 'ARRAY';
			for my $item (@{ $box->{'facts'} }) {
				next unless ref $item eq 'HASH';
				my $text = _guide_facts_text($item->{'text'}, 200);
				my $ts = _guide_facts_number($item->{'ts'}, 0);
				next unless length $text && $ts;
				next if defined $now && $ts > $now + $DAY_MS;
				my $kind = _guide_facts_text($item->{'kind'}, 20) || 'value';
				my $uuid = _guide_facts_text($item->{'uuid'}, 80);
				my $thread = _guide_facts_text($item->{'thread'}, 120);
				my $digest = _guide_facts_digest($text);
				my $ref = 'message:' . $source . ':' . ($uuid || $digest) . ':' . $digest;
				my $line = '- (' . $kind . ', from ' . $source . ') ' . $text
					. ' (dated ' . _guide_facts_day($ts) . ')';
				$push->({
					pred => 'message_fact',
					args => [ { type => 'enum', value => $kind }, { type => 'digest', value => $digest } ],
					source => $source, scope => 'identity',
					date => _guide_facts_day($ts), ts => $ts,
					evidence => { uuid => $uuid, source => $source, ($thread ? (thread => $thread) : ()) },
					ref => $ref,
				}, [ $line ]);
			}
		}
	}

	# Deterministic house adapters: one fact per cached section, with the
	# section's setting as evidence and a digest of its generated lines as the
	# value. The cached lines themselves are resolved back into prompt lines.
	if (ref $profile->{'house'} eq 'HASH') {
		for my $section (@HOUSE_SECTIONS) {
			my ($key, $pred) = @{$section};
			my $cached = $profile->{'house'}->{$key};
			next unless ref $cached eq 'HASH' && ref $cached->{'lines'} eq 'ARRAY';
			my $ts = _guide_facts_number($cached->{'ts'}, 0);
			next unless $ts;
			my $digest = _guide_facts_digest(join("\n", @{ $cached->{'lines'} }));
			my $ref = 'house:' . $key . ':' . $ts;
			$push->({
				pred => $pred,
				args => [ { type => 'enum', value => $pred }, { type => 'digest', value => $digest } ],
				source => $key, scope => 'house',
				date => _guide_facts_day($ts), ts => $ts,
				evidence => { app => 'handbook', setting => 'journal_guide_profile', section => $key },
				ref => $ref,
			}, [ map { _guide_facts_text($_, 300) } @{ $cached->{'lines'} } ]);
		}
	}

	my $terms = _guide_facts_terms(\@facts, $opts);
	return { ok => 1, facts => \@facts, terms => $terms, display => \%display };
}

sub guide_facts_derive {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	_guide_facts_load();
	return { ok => 0, error => 'datalog_missing' }
		unless $_subs_provides->('datalog_eval') && $_subs_provides->('datalog_read');
	my $program = guide_facts_program($opts);
	return { ok => 0, error => 'no_program' } unless defined $program && length $program;
	my $built;
	if (ref $opts->{'facts'} eq 'ARRAY') {
		# A pure test seam: typed facts are supplied directly. The same ground
		# terms are built from them, so the rules stay the ones in jawncode.
		my @facts = grep { ref $_ eq 'HASH' && defined $_->{'pred'} } @{ $opts->{'facts'} };
		$built = {
			ok => 1, facts => \@facts,
			terms => _guide_facts_terms(\@facts, $opts),
			display => ref $opts->{'display'} eq 'HASH' ? $opts->{'display'} : {},
		};
	}
	else {
		$built = guide_facts_from_profile($opts->{'profile'} || {}, $opts);
	}
	my $edb = ref $opts->{'edb'} eq 'ARRAY' ? $opts->{'edb'} : $built->{'terms'};
	my $eval = &subs::datalog_eval($program, $edb, $opts);
	return { ok => 0, error => $eval->{'error'} || 'datalog_error', detail => $eval->{'detail'} }
		unless $eval->{'ok'};
	my $by = $eval->{'by_pred'} || {};
	return {
		ok           => 1,
		program      => $program,
		edb          => $edb,
		built        => $built,
		selected     => $by->{'selected'} || [],
		answers      => $by->{'answers'} || [],
		corroborated => $by->{'corroborated'} || [],
		expired      => $by->{'expired'} || [],
		mood_only    => $by->{'mood_only'} || [],
		identity_denied => $by->{'identity_denied'} || [],
		facts        => $eval->{'facts'} || [],
		provenance   => $eval->{'provenance'} || {},
		steps        => $eval->{'steps'} || 0,
	};
}

# Why a fact was used: a first-derivation chain from the observed pointer
# through freshness, relevance and dedupe. Empty when the goal is not proved.
sub guide_facts_explain {
	my ($goal, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	_guide_facts_load();
	return { ok => 0, error => 'datalog_missing' } unless $_subs_provides->('datalog_explain');
	my $derive = guide_facts_derive($opts);
	return $derive unless $derive->{'ok'};
	return { ok => 0, error => 'bad_goal' } unless ref $goal eq 'ARRAY' && @$goal;
	return &subs::datalog_explain($derive->{'program'}, $derive->{'edb'}, $goal, $opts);
}

# Bounded prompt lines from the selected facts, with the exact wording the line
# builders use: dated self-report and house records, not diagnosis or a
# judgement. Empty when no fact was selected or the rule path errored, so the
# caller's line builders can take over.
sub guide_facts_render {
	my ($profile, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $derive = guide_facts_derive({ %$opts, profile => $profile });
	return '' unless $derive->{'ok'};
	my $display = $derive->{'built'}->{'display'} || {};
	# Keep the line builders' order: feeling, then stated facts in profile order,
	# then the house sections in their fixed order. Ordinal is the fact's index in
	# the built list, so sorting selected by it reproduces the fallback exactly.
	my %order;
	my $ordinal = 0;
	for my $fact (@{ $derive->{'built'}->{'facts'} || [] }) {
		next unless ref $fact eq 'HASH' && defined $fact->{'ref'};
		$order{ $fact->{'ref'} } = $ordinal++ unless exists $order{ $fact->{'ref'} };
	}
	my @selected = sort {
		($order{ $a->[5] } // 1_000_000) <=> ($order{ $b->[5] } // 1_000_000)
			|| ($a->[5] // '') cmp ($b->[5] // '')
	} @{ $derive->{'selected'} };
	my (@journal, @messages, @house);
	my $identity_shown = 0;
	my $messages_shown = 0;
	for my $fact (@selected) {
		my (undef, $pred, $arg, $scope, $date, $ref) = @$fact;
		my $lines = $display->{$ref};
		next unless ref $lines eq 'ARRAY' && @$lines;
		if (($scope || '') eq 'house') {
			push @house, @$lines;
		}
		elsif (($pred || '') eq 'message_fact') {
			next if $messages_shown >= 12;
			push @messages, @$lines;
			$messages_shown += @$lines;
		}
		elsif (($pred || '') eq 'identity') {
			next if $identity_shown >= 8;
			push @journal, @$lines;
			$identity_shown += @$lines;
		}
		else {
			push @journal, @$lines;
		}
	}
	return '' unless @journal || @messages || @house;
	my @sections;
	if (@journal) {
		push @sections, "FROM THEIR JOURNAL (they opted in to this summary; dated, in their own words - a self-report, not a diagnosis. A line marked venting is mood in the moment, not their settled view: acknowledge it briefly, do not adopt it as fact. Use only for this question, and do not quote it back at length):\n"
			. join("\n", @journal) . "\n";
	}
	if (@messages) {
		push @sections, "FROM THEIR MESSAGES (they opted in per source to this read; dated, derived facts only - not the message text. Use only for this question):\n"
			. join("\n", @messages) . "\n";
	}
	if (@house) {
		push @sections, "HOUSE RECORDS (last 30 days; they opted in to this read - deterministic totals, not a judgement. Use only for this question):\n"
			. join("\n", @house) . "\n";
	}
	return join('', @sections);
}

1;

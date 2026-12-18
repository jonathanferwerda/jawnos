package subs;

# Jawncode: the capability language. One homoiconic source form declares a
# capability; the compiler expands its macros and emits the same normalized
# record the Guide's
# registry already uses (help::capability_contract), so a single declaration can
# feed the prompt, the per-surface allow-list and the executor.
#
# Macros are expansion-time only. A compiled body is a tree of closed primitives,
# never eval'd code: this keeps the property AgentTools.pm states for bindings.
# A body that needs arbitrary computation (`compute` or `run-command`) is marked
# fingerprint => 1 - the same unlock the hidden apps, folders, music and gallery
# require (subs::private_reachable_now + subs::private_revealed, see
# lib/JawnOS/Domain/Appointment.pm) - and is never offered until that unlock is
# granted.
#
# Two sources, one compiler: a file (the base surface, reviewed like code) and a
# synced setting (the Guide's extension, approved like a binding).
use strict;
use warnings;
use utf8;

use B ();
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Time::Local qw(timegm);

# Effect lattice, smallest to largest. A capability's effect is the least upper
# bound of the effects of its expanded terms, never lower than an author's
# declaration.
my @CAP_EFFECT_ORDER = qw(read effect write compute);
my %CAP_EFFECT_RANK = map { $CAP_EFFECT_ORDER[$_] => $_ } 0 .. $#CAP_EFFECT_ORDER;

# A write read-back spec, in source order. A plain verify has these clauses;
# a per-parameter verify adds `by` and one `variant` per parameter value.
my @CAP_VERIFY_KEYS = qw(do app field target equals not_equals contains exists needs skip_if miss);
my %CAP_VERIFY_STR = map { $_ => 1 } qw(do app field target needs skip_if miss);
my %CAP_VERIFY_SCALAR = map { $_ => 1 } qw(equals not_equals contains exists);

# Each primitive's default effect. `app` is resolved per action below; an
# unknown action is treated as a write, never a read.
my %CAP_PRIM_EFFECT = (
	say         => 'read',
	find        => 'read',
	page        => 'read',
	open_app    => 'effect',
	play_music  => 'effect',
	app         => 'write',
	set_setting => 'write',
	toggle      => 'write',
	stage       => 'write',
	tool        => 'write',
	run_command => 'compute',
	compute     => 'compute',
);

# Which surfaces may carry each primitive. A write is never on the wrist, and a
# peer only carries the small read/window set it already has. `compute` and
# `run-command` reach the Guide, its associate and a script - only with the
# fingerprint unlock.
my %CAP_PRIM_SURFACE = (
	say         => { map { $_ => 1 } qw(voice guide associate peer script) },
	find        => { map { $_ => 1 } qw(voice guide associate script) },
	page        => { map { $_ => 1 } qw(guide associate script) },
	open_app    => { map { $_ => 1 } qw(voice guide associate peer script) },
	play_music  => { map { $_ => 1 } qw(voice guide associate peer script) },
	app         => { map { $_ => 1 } qw(voice guide associate script) },
	tool        => { map { $_ => 1 } qw(voice guide associate script coding watch) },
	set_setting => { map { $_ => 1 } qw(guide associate script) },
	toggle      => { map { $_ => 1 } qw(guide associate script) },
	stage       => { map { $_ => 1 } qw(guide associate script) },
	run_command => { map { $_ => 1 } qw(guide associate script) },
	compute     => { map { $_ => 1 } qw(guide associate script) },
);

my %CAP_GROUPS = map { $_ => 1 } qw(records apps media comms house system generate remote coding);
# `coding` is the Coding agent's prompt vocabulary; `watch` is the error watch's
# narrower share of it. Both are declared here so the one language can carry the
# verbs, but no capability executor runs them: the Coding agent reads the name.
my %CAP_SURFACES = map { $_ => 1 } qw(voice guide associate peer script coding watch);

# The machine kinds a capability may declare it applies to, matching the house's
# device types (@all_device_types in perl/gb/06_movements_and_inputs.pl). An
# absent `applies` clause means no declared restriction, never "nothing".
my %CAP_DEVICE_TYPES = map { $_ => 1 } qw(
	hmmm printer watch teletype computer router mobile server client controller microcontroller
);

# The slot vocabulary. A type is a promise the executor can check: `number` is
# numeric, `enum` is narrowed by `values`, and the named types are non-empty
# names. An unknown type is refused, so a typo cannot silently mean `string`.
my %CAP_SLOT_TYPES = map { $_ => 1 } qw(
	app person place period instant duration money measure string number enum boolean
);

# A value against a compiled slot spec. Returns (ok, why) so the caller can name
# the failing rule: type, min, max or value. An empty/undefined value is a type
# failure here; a caller decides separately whether an absent slot is allowed.
sub _cap_slot_value_ok {
	my ($spec, $value) = @_;
	$spec = {} unless ref $spec eq 'HASH';
	return (0, 'type') if ref $value;
	return (0, 'type') unless defined $value && length "$value";
	my $type = $spec->{type} // 'string';
	if ($type eq 'number') {
		return (0, 'type') unless "$value" =~ /^-?\d+(?:\.\d+)?$/;
		my $n = 0 + $value;
		return (0, 'min') if defined $spec->{min} && !ref $spec->{min} && $n < $spec->{min};
		return (0, 'max') if defined $spec->{max} && !ref $spec->{max} && $n > $spec->{max};
	}
	if (ref $spec->{values} eq 'ARRAY' && @{ $spec->{values} }) {
		my %allowed = map { defined $_ ? ("$_" => 1) : () } @{ $spec->{values} };
		return (0, 'value') unless $allowed{"$value"};
	}
	return (1, '');
}

# ---- reader ---------------------------------------------------------------

sub _cap_lang_slurp {
	my ($file) = @_;
	return { ok => 0, error => 'no_file' } unless defined $file && length $file;
	open my $fh, '<:encoding(UTF-8)', $file
		or return { ok => 0, error => 'unreadable', detail => "$!" };
	local $/;
	my $text = <$fh>;
	close $fh;
	return { ok => 1, text => defined $text ? $text : '' };
}

# Split the source into tokens. Only a line comment (`;`), a string and the
# usual list/quote punctuation are special; every other run of non-space is an
# atom and is classified afterwards.
sub _cap_lang_tokens {
	my ($text) = @_;
	my @tok;
	my $n = length $text;
	my $i = 0;
	while ($i < $n) {
		my $start = $i;
		my $c = substr($text, $i, 1);
		if ($c =~ /\s/) { $i++; next; }
		if ($c eq ';') {
			$i++ while $i < $n && substr($text, $i, 1) ne "\n";
			next;
		}
		if ($c eq '(') { push @tok, { t => 'open', pos => $start };  $i++; next; }
		if ($c eq ')') { push @tok, { t => 'close', pos => $start }; $i++; next; }
		if ($c eq "'") { push @tok, { t => 'quote', pos => $start }; $i++; next; }
		if ($c eq '`') { push @tok, { t => 'quasi', pos => $start }; $i++; next; }
		if ($c eq ',') {
			if (substr($text, $i + 1, 1) eq '@') {
				push @tok, { t => 'splice', pos => $start }; $i += 2;
			}
			else {
				push @tok, { t => 'unquote', pos => $start }; $i++;
			}
			next;
		}
		if ($c eq '"') {
			$i++;
			my $s = '';
			my $closed = 0;
			while ($i < $n) {
				my $d = substr($text, $i, 1);
				if ($d eq '\\') {
					my $e = substr($text, $i + 1, 1);
					$s .= $e eq 'n' ? "\n"
						: $e eq 't' ? "\t"
						: $e eq 'r' ? "\r"
						: $e;
					$i += 2;
					next;
				}
				if ($d eq '"') { $closed = 1; $i++; last; }
				$s .= $d;
				$i++;
			}
			return { ok => 0, error => 'unterminated_string', pos => $start } unless $closed;
			push @tok, { t => 'str', v => $s, pos => $start };
			next;
		}
		while ($i < $n) {
			my $d = substr($text, $i, 1);
			last if $d =~ /[\s()\[\]{}'`,;"]/;
			$i++;
		}
		my $atom = substr($text, $start, $i - $start);
		next unless length $atom;
		if ($atom =~ /^-?\d+(?:\.\d+)?$/) {
			push @tok, { t => 'num', v => 0 + $atom, pos => $start };
		}
		elsif ($atom =~ /^:([A-Za-z0-9_.-]+)$/) {
			push @tok, { t => 'kw', v => $1, pos => $start };
		}
		elsif ($atom eq '#t' || $atom eq 'true') {
			push @tok, { t => 'bool', v => 1, pos => $start };
		}
		elsif ($atom eq '#f' || $atom eq 'false') {
			push @tok, { t => 'bool', v => 0, pos => $start };
		}
		else {
			push @tok, { t => 'sym', v => $atom, pos => $start };
		}
	}
	return { ok => 1, tokens => \@tok };
}

# Parse tokens into typed nodes. A prefix quote becomes the list form, so the
# compiler only ever sees lists, symbols, strings, numbers, keywords and bools.
# Every node keeps the offset of the token that opened it, which is how an
# error later names a line and column.
sub _cap_lang_parse {
	my ($tokens) = @_;
	my $pos = 0;
	my $last_pos = @$tokens ? $tokens->[-1]{pos} : 0;
	my $parse_one;
	$parse_one = sub {
		return { ok => 0, error => 'unexpected_end', pos => $last_pos } if $pos >= @$tokens;
		my $t = $tokens->[$pos++];
		if ($t->{t} eq 'open') {
			my @items;
			while (1) {
				return { ok => 0, error => 'unclosed_list', pos => $t->{pos} } if $pos >= @$tokens;
				my $nt = $tokens->[$pos];
				if ($nt->{t} eq 'close') { $pos++; last; }
				my $r = $parse_one->();
				return $r unless $r->{ok};
				push @items, $r->{node};
			}
			return { ok => 1, node => { k => 'list', v => \@items, pos => $t->{pos} } };
		}
		return { ok => 0, error => 'unexpected_close', pos => $t->{pos} } if $t->{t} eq 'close';
		if ($t->{t} eq 'quote' || $t->{t} eq 'quasi' || $t->{t} eq 'unquote' || $t->{t} eq 'splice') {
			my $r = $parse_one->();
			return $r unless $r->{ok};
			my $sym = $t->{t} eq 'quote'   ? 'quote'
				: $t->{t} eq 'quasi'   ? 'quasiquote'
				: $t->{t} eq 'unquote' ? 'unquote'
				: 'unquote-splicing';
			return { ok => 1, node => { k => 'list', pos => $t->{pos}, v => [
				{ k => 'sym', v => $sym, pos => $t->{pos} }, $r->{node},
			] } };
		}
		return { ok => 1, node => { k => 'str',  v => $t->{v}, pos => $t->{pos} } } if $t->{t} eq 'str';
		return { ok => 1, node => { k => 'num',  v => $t->{v}, pos => $t->{pos} } } if $t->{t} eq 'num';
		return { ok => 1, node => { k => 'kw',   v => $t->{v}, pos => $t->{pos} } } if $t->{t} eq 'kw';
		return { ok => 1, node => { k => 'bool', v => $t->{v}, pos => $t->{pos} } } if $t->{t} eq 'bool';
		return { ok => 1, node => { k => 'sym',  v => $t->{v}, pos => $t->{pos} } } if $t->{t} eq 'sym';
		return { ok => 0, error => 'bad_token', pos => $t->{pos} };
	};
	my @forms;
	while ($pos < @$tokens) {
		my $r = $parse_one->();
		return $r unless $r->{ok};
		push @forms, $r->{node};
	}
	return { ok => 1, forms => \@forms };
}

# Read a source string into typed forms.
sub capability_lang_read {
	my ($text) = @_;
	$text = '' unless defined $text;
	my $t = &_cap_lang_tokens($text);
	return $t unless $t->{ok};
	return &_cap_lang_parse($t->{tokens});
}

# ---- node helpers ---------------------------------------------------------

sub _cap_lang_is_str {
	my ($n) = @_;
	return ref $n eq 'HASH' && ($n->{k} // '') eq 'str';
}

sub _cap_lang_is_list {
	my ($n) = @_;
	return ref $n eq 'HASH' && ($n->{k} // '') eq 'list';
}

sub _cap_lang_is_err {
	my ($n) = @_;
	return ref $n eq 'HASH' && ($n->{k} // '') eq 'err';
}

# The head symbol of a list, or ''. `(name arg)` -> 'name'.
sub _cap_lang_head {
	my ($n) = @_;
	return '' unless &_cap_lang_is_list($n);
	my $f = $n->{v}[0];
	return (ref $f eq 'HASH' && ($f->{k} // '') eq 'sym') ? ($f->{v} // '') : '';
}

# A node's scalar value, for parameters and constants.
sub _cap_lang_value {
	my ($n) = @_;
	return undef unless ref $n eq 'HASH';
	my $k = $n->{k} // '';
	if ($k eq 'sym') {
		my $v = $n->{v} // '';
		return { slot => substr($v, 1) } if $v =~ /^\$/;
		return $v;
	}
	return $n->{v} if $k eq 'str' || $k eq 'num' || $k eq 'kw' || $k eq 'bool';
	return undef;
}

# ---- diagnostics ----------------------------------------------------------

# A node remembers its character offset from the reader. With the source text,
# an offset becomes a line and a 1-based column, so an error can point at the
# form. `errors` stays the bare-code list callers already compare; the compiler
# also returns `diagnostics` with { code, line, column, suggest }.
sub _cap_lang_line_col {
	my ($text, $pos) = @_;
	return (0, 0) unless defined $text && defined $pos && $pos >= 0;
	my $head = substr($text, 0, $pos);
	my $line = ($head =~ tr/\n//) + 1;
	my $last = rindex($head, "\n");
	return ($line, $pos - $last);
}

sub _cap_lang_levenshtein {
	my ($a, $b) = @_;
	$a = '' unless defined $a;
	$b = '' unless defined $b;
	my @prev = (0 .. length $b);
	my @cur;
	for my $i (1 .. length $a) {
		@cur = ($i);
		my $ca = substr($a, $i - 1, 1);
		for my $j (1 .. length $b) {
			my $cost = $ca eq substr($b, $j - 1, 1) ? 0 : 1;
			my $del = $prev[$j] + 1;
			my $ins = $cur[$j - 1] + 1;
			my $sub = $prev[$j - 1] + $cost;
			my $min = $del < $ins ? $del : $ins;
			$min = $sub if $sub < $min;
			$cur[$j] = $min;
		}
		@prev = @cur;
	}
	return @prev ? $prev[-1] : 0;
}

# The closest candidate within a small edit distance, or ''. Short names get a
# tighter limit so a one-letter answer is a correction, not a guess.
sub _cap_lang_suggest {
	my ($word, @candidates) = @_;
	return '' unless defined $word && length $word;
	my $limit = length($word) >= 7 ? 3 : 2;
	my ($best, $bestd) = ('', $limit + 1);
	foreach my $c (@candidates) {
		next unless defined $c && length $c && $c ne $word;
		my $d = &_cap_lang_levenshtein($word, $c);
		if ($d < $bestd) { $bestd = $d; $best = $c; }
	}
	return $bestd <= $limit ? $best : '';
}

sub _cap_lang_diag {
	my ($text, $where, $code, $suggest) = @_;
	my $pos = ref $where eq 'HASH' ? ($where->{pos} // -1)
		: (defined $where ? $where : -1);
	my ($line, $column) = &_cap_lang_line_col($text, $pos);
	return {
		code => defined $code ? "$code" : '',
		line => $line,
		column => $column,
		(defined $suggest && length $suggest ? (suggest => $suggest) : ()),
	};
}

# ---- conditions and schedules ---------------------------------------------

# A condition or a schedule is a closed literal: a plain atom, never a slot
# reference and never another list. Keyword, symbol, string, number and boolean
# all read as their scalar value.
sub _cap_lang_atom {
	my ($n) = @_;
	return undef unless ref $n eq 'HASH';
	my $k = $n->{k} // '';
	return undef if $k eq 'list' || $k eq 'err';
	my $v = $n->{v};
	return undef if !defined $v || ref $v;
	return $v;
}

# A clock time as minutes since midnight.
sub _cap_lang_minutes {
	my ($n) = @_;
	my $v = &_cap_lang_atom($n);
	return undef unless defined $v && !ref $v;
	return undef unless $v =~ /^(\d{1,2}):([0-5]\d)$/;
	return undef if $1 > 23;
	return $1 * 60 + $2;
}

# A calendar date as epoch milliseconds at UTC midnight, or undef. The round
# trip refuses a date the calendar does not have (2026-02-30).
sub _cap_lang_date_ms {
	my ($v) = @_;
	return undef unless defined $v && !ref $v;
	return undef unless $v =~ /^(\d{4})-(\d{2})-(\d{2})$/;
	my ($y, $mo, $d) = ($1, $2, $3);
	my $t = eval { timegm(0, 0, 0, $d, $mo - 1, $y - 1900) };
	return undef unless defined $t;
	my @b = gmtime($t);
	return undef unless $b[5] + 1900 == $y && $b[4] + 1 == $mo && $b[3] == $d;
	return $t * 1000;
}

# A one-off instant as epoch milliseconds: an ISO-8601 UTC string or a number.
sub _cap_lang_instant_ms {
	my ($n) = @_;
	my $v = &_cap_lang_atom($n);
	return undef unless defined $v && !ref $v;
	return 0 + $v if $v =~ /^\d{10,}$/;
	return undef unless $v =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?Z?$/;
	my ($y, $mo, $d, $h, $mi, $s) = ($1, $2, $3, $4, $5, $6 // 0);
	return undef if $h > 23 || $mi > 59 || $s > 59;
	my $t = eval { timegm($s, $mi, $h, $d, $mo - 1, $y - 1900) };
	return undef unless defined $t;
	my @b = gmtime($t);
	return undef unless $b[5] + 1900 == $y && $b[4] + 1 == $mo && $b[3] == $d
		&& $b[2] == $h && $b[1] == $mi && $b[0] == $s;
	return $t * 1000;
}

my %CAP_WEEKDAYS = (sun => 0, mon => 1, tue => 2, wed => 3, thu => 4, fri => 5, sat => 6);

# One condition term -> a small declarative hash. The vocabulary is closed; an
# unknown head is refused here, before a record can hold it.
sub _cap_lang_condition {
	my ($node) = @_;
	return { ok => 0, error => 'bad_condition' } unless &_cap_lang_is_list($node);
	my $h = &_cap_lang_head($node);
	my @a = @{ $node->{v} }[ 1 .. $#{$node->{v}} ];
	if ($h eq 'time') {
		return { ok => 0, error => 'time_needs_two' } unless @a == 2;
		my $from = &_cap_lang_minutes($a[0]);
		my $to = &_cap_lang_minutes($a[1]);
		return { ok => 0, error => 'bad_time' } unless defined $from && defined $to;
		return { ok => 0, error => 'empty_time_window' } if $from == $to;
		return { ok => 1, condition => { kind => 'time', from => $from, to => $to } };
	}
	if ($h eq 'days') {
		return { ok => 0, error => 'days_needs_one' } unless @a;
		my @days;
		foreach my $n (@a) {
			my $name = &_cap_lang_atom($n);
			my $d = defined $name && !ref $name ? $CAP_WEEKDAYS{ lc $name } : undef;
			return { ok => 0, error => 'bad_weekday' } unless defined $d;
			push @days, $d;
		}
		my %seen;
		@days = sort { $a <=> $b } grep { !$seen{$_}++ } @days;
		return { ok => 1, condition => { kind => 'days', days => \@days } };
	}
	if ($h eq 'date') {
		return { ok => 0, error => 'date_needs_one' } unless @a == 1;
		my $v = &_cap_lang_atom($a[0]);
		my $ms = &_cap_lang_date_ms($v);
		return { ok => 0, error => 'bad_date' } unless defined $ms;
		return { ok => 1, condition => { kind => 'date', date => $v } };
	}
	if ($h eq 'place') {
		return { ok => 0, error => 'place_needs_one' } unless @a == 1;
		my $v = &_cap_lang_atom($a[0]);
		$v = defined $v && !ref $v ? lc $v : '';
		return { ok => 0, error => 'bad_place' } unless $v eq 'home' || $v eq 'away';
		return { ok => 1, condition => { kind => 'place', place => $v } };
	}
	if ($h eq 'setting') {
		return { ok => 0, error => 'setting_needs_three' } unless @a == 3;
		my ($app, $name, $state) = map { &_cap_lang_atom($_) } @a;
		return { ok => 0, error => 'bad_setting' }
			unless defined $app && !ref $app && length $app
			&& defined $name && !ref $name && length $name;
		$state = defined $state && !ref $state ? lc $state : '';
		return { ok => 0, error => 'bad_setting_state' }
			unless $state =~ /^(?:on|off|true|false|1|0)$/;
		my $on = $state eq 'on' || $state eq 'true' || $state eq '1' ? 1 : 0;
		return { ok => 1, condition => { kind => 'setting', app => $app, setting => $name, on => $on } };
	}
	return { ok => 0, error => 'unknown_condition:' . $h };
}

# One schedule term -> a small declarative hash. Intervals carry milliseconds,
# anchored at the Unix epoch; a one-off carries its instant.
sub _cap_lang_schedule {
	my ($node) = @_;
	return { ok => 0, error => 'bad_schedule' } unless &_cap_lang_is_list($node);
	my $h = &_cap_lang_head($node);
	my @a = @{ $node->{v} }[ 1 .. $#{$node->{v}} ];
	if ($h eq 'day' || $h eq 'weekday') {
		return { ok => 0, error => 'schedule_needs_time' } unless @a == 1;
		my $at = &_cap_lang_minutes($a[0]);
		return { ok => 0, error => 'bad_time' } unless defined $at;
		return { ok => 1, schedule => { kind => ($h eq 'day' ? 'daily' : 'weekday'), at => $at } };
	}
	if ($h eq 'minutes' || $h eq 'hours') {
		return { ok => 0, error => 'interval_needs_count' } unless @a == 1;
		my $n = &_cap_lang_atom($a[0]);
		return { ok => 0, error => 'bad_interval' }
			unless defined $n && !ref $n && $n =~ /^\d+$/ && $n > 0;
		my $ms = $h eq 'minutes' ? $n * 60000 : $n * 3600000;
		return { ok => 1, schedule => { kind => 'interval', ms => $ms } };
	}
	if ($h eq 'at') {
		return { ok => 0, error => 'at_needs_instant' } unless @a == 1;
		my $ms = &_cap_lang_instant_ms($a[0]);
		return { ok => 0, error => 'bad_instant' } unless defined $ms;
		return { ok => 1, schedule => { kind => 'once', at => $ms } };
	}
	return { ok => 0, error => 'unknown_schedule:' . $h };
}

# A compiled `when` hash, re-checked by capability_lang_validate.
sub _cap_lang_when_ok {
	my ($when) = @_;
	return 0 unless ref $when eq 'HASH' && ref $when->{all} eq 'ARRAY';
	foreach my $c (@{ $when->{all} }) {
		return 0 unless ref $c eq 'HASH';
		my $k = $c->{kind} // '';
		if ($k eq 'time') {
			return 0 unless defined $c->{from} && defined $c->{to}
				&& $c->{from} =~ /^\d+$/ && $c->{to} =~ /^\d+$/
				&& $c->{from} < 1440 && $c->{to} < 1440 && $c->{from} != $c->{to};
		}
		elsif ($k eq 'days') {
			return 0 unless ref $c->{days} eq 'ARRAY' && @{ $c->{days} };
			foreach my $d (@{ $c->{days} }) {
				return 0 unless defined $d && $d =~ /^\d+$/ && $d < 7;
			}
		}
		elsif ($k eq 'date') {
			my $d = $c->{date};
			my $ms = &_cap_lang_date_ms($d);
			return 0 unless defined $ms;
		}
		elsif ($k eq 'place') {
			return 0 unless ($c->{place} // '') =~ /^(?:home|away)$/;
		}
		elsif ($k eq 'setting') {
			return 0 unless defined $c->{app} && !ref $c->{app} && length $c->{app}
				&& defined $c->{setting} && !ref $c->{setting} && length $c->{setting}
				&& defined $c->{on} && ($c->{on} eq '0' || $c->{on} eq '1');
		}
		else { return 0; }
	}
	return 1;
}

# A compiled schedule hash, re-checked by capability_lang_validate.
sub _cap_lang_schedule_ok {
	my ($s) = @_;
	return 0 unless ref $s eq 'HASH';
	my $k = $s->{kind} // '';
	if ($k eq 'daily' || $k eq 'weekday') {
		return 0 unless defined $s->{at} && $s->{at} =~ /^\d+$/ && $s->{at} < 1440;
		return 1;
	}
	if ($k eq 'interval') {
		return 0 unless defined $s->{ms} && $s->{ms} =~ /^\d+$/ && $s->{ms} > 0;
		return 1;
	}
	if ($k eq 'once') {
		return 0 unless defined $s->{at} && $s->{at} =~ /^\d+$/ && $s->{at} > 0;
		return 1;
	}
	return 0;
}

# ---- macros ---------------------------------------------------------------

# Quasiquote substitution. Depth starts at 1 for the contents of a quasiquote;
# `unquote` substitutes only at depth 1, and a symbol the macro did not bind is
# a literal.
sub _cap_lang_qq {
	my ($node, $env, $depth) = @_;
	$depth = 1 unless defined $depth;
	return $node unless &_cap_lang_is_list($node);
	my $head = &_cap_lang_head($node);
	my @v = @{ $node->{v} };
	if ($head eq 'unquote') {
		if ($depth <= 1) { return &_cap_lang_qq_arg($v[1], $env); }
		return { k => 'list', v => [ $v[0], &_cap_lang_qq($v[1], $env, $depth - 1) ] };
	}
	if ($head eq 'quasiquote') {
		return { k => 'list', v => [ $v[0], &_cap_lang_qq($v[1], $env, $depth + 1) ] };
	}
	my @out;
	foreach my $el (@v) {
		if ($depth == 1 && &_cap_lang_head($el) eq 'unquote-splicing') {
			my $arg = &_cap_lang_qq_arg($el->{v}[1], $env);
			if (&_cap_lang_is_list($arg)) { push @out, @{ $arg->{v} }; }
			else { push @out, $arg; }
			next;
		}
		push @out, &_cap_lang_qq($el, $env, $depth);
	}
	return { k => 'list', v => \@out };
}

sub _cap_lang_qq_arg {
	my ($node, $env) = @_;
	if (ref $node eq 'HASH' && ($node->{k} // '') eq 'sym' && exists $env->{ $node->{v} }) {
		return $env->{ $node->{v} };
	}
	return $node;
}

# Expand macros throughout a form. A macro body is a template (quasiquote) over
# the caller's raw argument nodes; the expansion is then walked again so macros
# can compose. `quote` is inert.
sub _cap_lang_expand {
	my ($node, $macros, $depth) = @_;
	$depth ||= 0;
	return { k => 'err', v => 'macro_depth' } if $depth > 64;
	return $node unless &_cap_lang_is_list($node);
	my $head = &_cap_lang_head($node);
	return $node if $head eq 'quote';
	if ($head ne '' && exists $macros->{$head}) {
		my $m = $macros->{$head};
		my @args = @{ $node->{v} }[ 1 .. $#{$node->{v}} ];
		return { k => 'err', v => 'macro_arity:' . $head }
			unless @args == @{ $m->{params} };
		my %env;
		@env{ @{ $m->{params} } } = @args;
		my $expanded = &_cap_lang_head($m->{body}) eq 'quasiquote'
			? &_cap_lang_qq($m->{body}{v}[1], \%env, 1)
			: $m->{body};
		return &_cap_lang_expand($expanded, $macros, $depth + 1);
	}
	my @out;
	foreach my $el (@{ $node->{v} }) {
		my $x = &_cap_lang_expand($el, $macros, $depth + 1);
		return $x if &_cap_lang_is_err($x);
		push @out, $x;
	}
	return { k => 'list', v => \@out };
}

# Collect every defmacro in the source before compiling, so a capability may use
# a macro declared later in the file. A second argument seeds the map, so a
# caller can merge a house library ahead of the source's own macros; a source
# that redefines a library macro is refused rather than shadowing it.
sub _cap_lang_collect_macros {
	my ($forms, $into) = @_;
	my %macros = ref $into eq 'HASH' ? %$into : ();
	foreach my $f (@$forms) {
		next unless &_cap_lang_head($f) eq 'defmacro';
		my $sig = $f->{v}[1];
		return { ok => 0, error => 'bad_defmacro', pos => $f->{pos} }
			unless &_cap_lang_is_list($sig) && @{ $sig->{v} };
		my $name = &_cap_lang_head($sig);
		return { ok => 0, error => 'bad_macro_name', pos => $sig->{pos} }
			unless $name =~ /^[a-z][a-z0-9_-]*$/;
		return { ok => 0, error => 'duplicate_macro:' . $name, pos => $sig->{pos} }
			if exists $macros{$name};
		my @params;
		foreach my $p (@{ $sig->{v} }[ 1 .. $#{$sig->{v}} ]) {
			return { ok => 0, error => 'bad_macro_param', pos => $p->{pos} }
				unless ref $p eq 'HASH' && ($p->{k} // '') eq 'sym';
			push @params, $p->{v};
		}
		my @body = @{ $f->{v} }[ 2 .. $#{$f->{v}} ];
		my $desc = '';
		# An optional leading string is the macro's one-line description, so the
		# Guide's prompt can say what a call does. It is not part of the template.
		if (@body >= 2 && &_cap_lang_is_str($body[0])) {
			$desc = $body[0]{v} // '';
			shift @body;
		}
		return { ok => 0, error => 'macro_needs_one_body', pos => $f->{pos} } unless @body == 1;
		$macros{$name} = { params => \@params, body => $body[0], desc => $desc };
	}
	return { ok => 1, macros => \%macros };
}

# The checked-in house macro library: macros a definition may call without
# declaring them. Read from the base surface and cached per process. An absent
# file is an empty library, so a definition with no macro still validates.
our $MACRO_FILE = 'perl/gb/macros.jawncode';
our $MACRO_SOURCE_CACHE;

sub capability_lang_macro_source {
	my ($file) = @_;
	my $default = !defined $file || !length $file;
	$file = $MACRO_FILE if $default;
	return $MACRO_SOURCE_CACHE if $default && defined $MACRO_SOURCE_CACHE;
	return '' unless -f $file;
	my $r = &_cap_lang_slurp($file);
	return '' unless $r->{ok};
	$MACRO_SOURCE_CACHE = $r->{text} if $default;
	return $r->{text};
}

# The macros a source declares, as plain records for the prompt. A malformed
# source yields nothing; the compiler is where a bad form is reported.
sub capability_lang_macros {
	my ($text) = @_;
	return [] unless defined $text && !ref $text && length $text;
	my $read = &capability_lang_read($text);
	return [] unless $read->{ok};
	my $mc = &_cap_lang_collect_macros($read->{forms});
	return [] unless $mc->{ok};
	my $macros = $mc->{macros} || {};
	return [ map {
		{ name => $_, params => [ @{ $macros->{$_}{params} || [] } ],
		  desc => ($macros->{$_}{desc} // '') }
	} sort keys %$macros ];
}

# The macros a source may call without declaring them. A caller supplies either
# a prepared `macros` map or a `macro_source` text (the house library). An empty
# map is the default, so the compiler remains standalone; the house library is
# merged at the definition-validator boundary. `macros` wins when both are given.
sub _cap_lang_library_macros {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	if (ref $opts->{'macros'} eq 'HASH') {
		return { ok => 1, macros => { %{ $opts->{'macros'} } } };
	}
	my $text = $opts->{'macro_source'};
	return { ok => 1, macros => {} } unless defined $text && !ref $text && length $text;
	my $read = &capability_lang_read($text);
	return { ok => 0, error => 'bad_macro_source:' . ($read->{error} // 'read_failed') }
		unless $read->{ok};
	my $mc = &_cap_lang_collect_macros($read->{forms});
	return { ok => 0, error => $mc->{error} } unless $mc->{ok};
	return { ok => 1, macros => $mc->{macros} };
}

# ---- capability compilation ----------------------------------------------

# Slots are declared as
#   (name type ["description"] [required ["required text"]] [(values a b)]
#    [(range min max)] [(default value)])
# A plain string after the type is the parameter's prose description; a plain
# string right after the `required` marker is the prose for that required field.
# `one-of` is an alias of `values`; `range` is only for a number; `default` is a
# literal the executor uses when the argument is absent. The type is checked
# against the slot vocabulary, so a typo cannot silently become `string`.
sub _cap_lang_slots {
	my ($nodes, $errors, $opts, $diag) = @_;
	my %slots;
	$diag ||= sub {};
	foreach my $n (@$nodes) {
		next unless &_cap_lang_is_list($n) && @{ $n->{v} };
		my $name = &_cap_lang_head($n);
		next unless $name =~ /^[a-z][a-z0-9_]{0,40}$/;
		my @rest = @{ $n->{v} }[ 1 .. $#{$n->{v}} ];
		my $type = @rest && ref $rest[0] eq 'HASH' && ($rest[0]{k} // '') eq 'sym'
			? $rest[0]{v}
			: 'string';
		my $slot = { type => $type, required => 0 };
		if (!$CAP_SLOT_TYPES{$type}) {
			push @$errors, 'bad_slot_type:' . $name . ':' . $type;
			$diag->($n, 'bad_slot_type:' . $name . ':' . $type,
				&_cap_lang_suggest($type, sort keys %CAP_SLOT_TYPES));
		}
		my @tail = @rest[ 1 .. $#rest ];
		for (my $i = 0; $i < @tail; $i++) {
			my $r = $tail[$i];
			my $h = &_cap_lang_head($r);
			$h = ($r->{v} // '')
				if !length($h) && ref $r eq 'HASH' && ($r->{k} // '') eq 'sym';
			if ($h eq 'required') {
				$slot->{required} = 1;
				# The string right after `required` is its prose, but only when
				# it is a plain string (not the next clause).
				if ($i + 1 <= $#tail && &_cap_lang_is_str($tail[$i + 1])) {
					$slot->{required_desc} = $tail[$i + 1]{v};
					$i++;
				}
			}
			elsif (($h eq 'values' || $h eq 'one-of') && &_cap_lang_is_list($r)) {
				my @vals = grep { defined $_ && !ref $_ }
					map { &_cap_lang_value($_) } @{ $r->{v} }[ 1 .. $#{$r->{v}} ];
				if (@vals) { $slot->{values} = \@vals; }
				else {
					push @$errors, 'empty_values:' . $name;
					$diag->($r, 'empty_values:' . $name);
				}
			}
			elsif ($h eq 'range' && &_cap_lang_is_list($r)) {
				my @rn = @{ $r->{v} }[ 1 .. $#{$r->{v}} ];
				my ($lo, $hi) = map { &_cap_lang_atom($_) } @rn;
				my $numeric = @rn == 2
					&& defined $lo && defined $hi && !ref $lo && !ref $hi
					&& $lo =~ /^-?\d+(?:\.\d+)?$/ && $hi =~ /^-?\d+(?:\.\d+)?$/;
				if (!$numeric) {
					push @$errors, 'bad_range:' . $name;
					$diag->($r, 'bad_range:' . $name);
				}
				elsif ($type ne 'number') {
					push @$errors, 'range_needs_number:' . $name;
					$diag->($r, 'range_needs_number:' . $name);
				}
				elsif (0 + $lo > 0 + $hi) {
					push @$errors, 'bad_range:' . $name;
					$diag->($r, 'bad_range:' . $name);
				}
				else {
					$slot->{min} = 0 + $lo;
					$slot->{max} = 0 + $hi;
				}
			}
			elsif ($h eq 'default' && &_cap_lang_is_list($r) && @{ $r->{v} } >= 2) {
				my $v = &_cap_lang_value($r->{v}[1]);
				if (ref $v) {
					push @$errors, 'bad_default:' . $name;
					$diag->($r, 'bad_default:' . $name);
				}
				else { $slot->{default} = $v; }
			}
			elsif (&_cap_lang_is_str($r) && !defined $slot->{desc}) {
				$slot->{desc} = $r->{v};
			}
			elsif (length $h) {
				push @$errors, 'unknown_slot_clause:' . $name . ':' . $h;
				$diag->($r, 'unknown_slot_clause:' . $name . ':' . $h,
					&_cap_lang_suggest($h, qw(required values one-of range default)));
			}
		}
		if (defined $slot->{default}) {
			my ($ok, $why) = &_cap_slot_value_ok($slot, $slot->{default});
			if (!$ok) {
				push @$errors, 'bad_default:' . $name . ':' . $why;
				$diag->($n, 'bad_default:' . $name . ':' . $why);
			}
		}
		$slots{$name} = $slot;
	}
	return \%slots;
}

# A verify spec as
#   (verify (do "now_playing") (field "playing") (equals 1) (miss "..."))
# or, for a write whose read-back depends on one parameter,
#   (verify (by "action") (variant "play" (do ...) ...) (variant "resume" ...))
# The runtime compares the fields equals/not_equals/contains/exists; `needs`
# skips the read-back when the named write parameter is absent and `skip_if`
# skips it when the parameter is present. `target` is an alias for `field`;
# a dotted field (`transaction.uuid`) reads a nested key in the read's answer.
# `(read_param name "value")` passes an argument to the read action, and a
# `$result.<key>` placeholder resolves from the write route's own JSON answer.
sub _cap_lang_verify_clause {
	my ($node, $spec, $errors, $diag) = @_;
	my $h = &_cap_lang_head($node);
	if (!length $h) {
		push @$errors, 'bad_verify_clause';
		$diag->($node, 'bad_verify_clause');
		return;
	}
	if (!$CAP_VERIFY_STR{$h} && !$CAP_VERIFY_SCALAR{$h} && $h ne 'read_param') {
		push @$errors, 'unknown_verify_clause:' . $h;
		$diag->($node, 'unknown_verify_clause:' . $h,
			&_cap_lang_suggest($h, @CAP_VERIFY_KEYS, 'read_param'));
		return;
	}
	my @a = @{ $node->{v} }[ 1 .. $#{$node->{v}} ];
	if ($h eq 'read_param') {
		my $name = @a == 2 ? &_cap_lang_value($a[0]) : undef;
		my $val  = @a == 2 ? &_cap_lang_value($a[1]) : undef;
		if (!defined $name || ref $name || $name !~ /^[a-z][a-z0-9_]*$/
			|| !defined $val || ref $val || !length "$val") {
			push @$errors, 'bad_verify_read_param';
			$diag->($node, 'bad_verify_read_param');
			return;
		}
		$name = "$name";
		$spec->{'read_params'} = {} unless ref $spec->{'read_params'} eq 'HASH';
		if (exists $spec->{'read_params'}{$name}) {
			push @$errors, 'duplicate_verify_read_param:' . $name;
			$diag->($node, 'duplicate_verify_read_param:' . $name);
			return;
		}
		$spec->{'read_params'}{$name} = "$val";
		return;
	}
	if (exists $spec->{$h}) {
		push @$errors, 'duplicate_verify_clause:' . $h;
		$diag->($node, 'duplicate_verify_clause:' . $h);
		return;
	}
	if (@a != 1) {
		push @$errors, 'bad_verify_value:' . $h;
		$diag->($node, 'bad_verify_value:' . $h);
		return;
	}
	my $value = $CAP_VERIFY_STR{$h}
		? &_cap_lang_value($a[0])
		: &_cap_lang_atom($a[0]);
	if (!defined $value || ref $value
		|| ($CAP_VERIFY_STR{$h} && !length "$value")) {
		push @$errors, 'bad_verify_value:' . $h;
		$diag->($node, 'bad_verify_value:' . $h);
		return;
	}
	$spec->{$h} = $h eq 'exists' ? ($value ? 1 : 0) : $value;
	return;
}

sub _cap_lang_verify {
	my ($nodes, $errors, $diag) = @_;
	$diag ||= sub {};
	my ($by, %variants, %plain);
	my ($saw_variant, $saw_plain) = (0, 0);
	foreach my $node (@$nodes) {
		my $h = &_cap_lang_head($node);
		my @a = ref $node eq 'HASH' && ref $node->{v} eq 'ARRAY'
			? @{ $node->{v} }[ 1 .. $#{$node->{v}} ] : ();
		if ($h eq 'by') {
			my $v = @a == 1 ? &_cap_lang_value($a[0]) : undef;
			if (!defined $v || ref $v || !length "$v") {
				push @$errors, 'bad_verify_by';
				$diag->($node, 'bad_verify_by');
				next;
			}
			if (defined $by) {
				push @$errors, 'duplicate_verify_by';
				$diag->($node, 'duplicate_verify_by');
				next;
			}
			$by = "$v";
			next;
		}
		if ($h eq 'variant') {
			$saw_variant = 1;
			my $key = @a ? &_cap_lang_value($a[0]) : undef;
			if (!defined $key || ref $key || !length "$key") {
				push @$errors, 'bad_verify_variant';
				$diag->($node, 'bad_verify_variant');
				next;
			}
			$key = lc "$key";
			if (exists $variants{$key}) {
				push @$errors, 'duplicate_verify_variant:' . $key;
				$diag->($node, 'duplicate_verify_variant:' . $key);
				next;
			}
			my %sub;
			foreach my $clause (@a[ 1 .. $#a ]) {
				&_cap_lang_verify_clause($clause, \%sub, $errors, $diag);
			}
			push @$errors, 'verify_needs_do' unless length($sub{'do'} // '');
			$variants{$key} = \%sub;
			next;
		}
		$saw_plain = 1;
		&_cap_lang_verify_clause($node, \%plain, $errors, $diag);
	}
	if ($saw_variant || defined $by) {
		push @$errors, 'mixed_verify' if $saw_plain;
		push @$errors, 'verify_variant_needs_by' unless defined $by;
		push @$errors, 'verify_needs_variant' unless %variants;
		return defined $by ? { by => $by, variants => \%variants } : undef;
	}
	if (!%plain) {
		push @$errors, 'empty_verify';
		$diag->($nodes && @$nodes ? $nodes->[0] : undef, 'empty_verify');
		return undef;
	}
	if (!length($plain{'do'} // '')) {
		push @$errors, 'verify_needs_do';
		$diag->($nodes && @$nodes ? $nodes->[0] : undef, 'verify_needs_do');
	}
	return \%plain;
}

# Compile one expanded term to a closed primitive. Anything the executor does not
# declare is refused here, before it can reach a prompt or a route.
sub _cap_lang_term {
	my ($node) = @_;
	return { k => 'err', v => 'bad_term' } unless &_cap_lang_is_list($node);
	my $head = &_cap_lang_head($node);
	my @a = @{ $node->{v} }[ 1 .. $#{$node->{v}} ];
	my $str = sub {
		return $_[0] && &_cap_lang_is_str($_[0]) ? $_[0]{v} : '';
	};
	if ($head eq 'say') {
		my $text = &$str($a[0]);
		return { k => 'err', v => 'say_needs_text' } unless length $text;
		return { prim => 'say', text => $text };
	}
	if ($head eq 'find') {
		my $query = &$str($a[0]);
		return { k => 'err', v => 'find_needs_query' } unless length $query;
		return { prim => 'find', query => $query };
	}
	# A read of one marked element on the screen (data-reading) or one control by
	# id. This is the primitive a learned reading compiles to: it is a read, it is
	# not offered to the wrist, and it can only read or describe - a press is the
	# page tool, a write.
	if ($head eq 'page') {
		my $do = &$str($a[0]);
		$do = 'read' unless length $do;
		return { k => 'err', v => 'bad_page_do' }
			unless $do eq 'read' || $do eq 'describe';
		my %params;
		foreach my $p (@a[ 1 .. $#a ]) {
			next unless &_cap_lang_is_list($p) && @{ $p->{v} };
			my $key = &_cap_lang_head($p);
			$params{$key} = &_cap_lang_value($p->{v}[1]) if length $key;
		}
		delete $params{'do'};
		my $target = defined $params{'target'} && !ref $params{'target'} ? $params{'target'} : '';
		return { k => 'err', v => 'page_needs_target' } unless length $target;
		return { prim => 'page', do => $do, %params };
	}
	if ($head eq 'open-app') {
		my $app = &$str($a[0]);
		return { k => 'err', v => 'open_app_needs_app' } unless length $app;
		return { prim => 'open_app', app => $app };
	}
	if ($head eq 'play-music') {
		my $query = &$str($a[0]);
		return { k => 'err', v => 'play_music_needs_query' } unless length $query;
		my %args = (query => $query);
		for (my $i = 1; $i + 1 < @a; $i += 2) {
			my $k = ref $a[$i] eq 'HASH' && ($a[$i]{k} // '') eq 'kw' ? $a[$i]{v} : '';
			$args{$k} = &_cap_lang_value($a[$i + 1]) if length $k;
		}
		return { prim => 'play_music', %args };
	}
	if ($head eq 'app') {
		my $app = &$str($a[0]);
		my $do = &$str($a[1]);
		return { k => 'err', v => 'app_needs_app' } unless length $app;
		return { k => 'err', v => 'app_needs_do' } unless length $do;
		my %params;
		foreach my $p (@a[ 2 .. $#a ]) {
			next unless &_cap_lang_is_list($p) && @{ $p->{v} };
			my $key = &_cap_lang_head($p);
			$params{$key} = &_cap_lang_value($p->{v}[1]) if length $key;
		}
		return { prim => 'app', app => $app, do => $do, params => \%params };
	}
	if ($head eq 'set-setting') {
		my ($app, $setting, $value) = (&$str($a[0]), &$str($a[1]), &$str($a[2]));
		return { k => 'err', v => 'set_setting_needs_fields' }
			unless length $app && length $setting;
		return { prim => 'set_setting', app => $app, setting => $setting, value => $value };
	}
	if ($head eq 'toggle') {
		my $app = &$str($a[0]);
		my $value = &$str($a[1]);
		return { k => 'err', v => 'toggle_needs_app' } unless length $app;
		return { prim => 'toggle', app => $app, value => $value };
	}
	if ($head eq 'stage') {
		my ($app, $when, $text) = (&$str($a[0]), &$str($a[1]), &$str($a[2]));
		return { k => 'err', v => 'stage_needs_app' } unless length $app;
		return { prim => 'stage', app => $app, when => $when, text => $text };
	}
	if ($head eq 'tool') {
		my $tool = &$str($a[0]);
		return { k => 'err', v => 'tool_needs_name' } unless length $tool;
		my %params;
		foreach my $p (@a[ 1 .. $#a ]) {
			next unless &_cap_lang_is_list($p) && @{ $p->{v} };
			my $key = &_cap_lang_head($p);
			$params{$key} = &_cap_lang_value($p->{v}[1]) if length $key;
		}
		return { prim => 'tool', tool => $tool, params => \%params };
	}
	if ($head eq 'run-command') {
		my $command = &$str($a[0]);
		return { k => 'err', v => 'run_command_needs_command' } unless length $command;
		return { prim => 'run_command', command => $command };
	}
	if ($head eq 'compute') {
		my $expr = &$str($a[0]);
		return { k => 'err', v => 'compute_needs_expr' } unless length $expr;
		return { prim => 'compute', expr => $expr };
	}
	return { k => 'err', v => 'unknown_primitive:' . $head };
}

sub _cap_lang_effect_of {
	my ($prim, $opts) = @_;
	my $name = ref $prim eq 'HASH' ? ($prim->{prim} // '') : '';
	if ($name eq 'app') {
		if (ref $opts->{action_kind} eq 'CODE') {
			my $kind = eval { $opts->{action_kind}->($prim->{app}, $prim->{do}) };
			return 'read' if defined $kind && $kind eq 'read';
		}
		return 'write';
	}
	if ($name eq 'tool') {
		if (ref $opts->{tool_kind} eq 'CODE') {
			my $kind = eval { $opts->{tool_kind}->($prim->{tool}) };
			return 'read' if defined $kind && $kind eq 'read';
			return 'write' if defined $kind && $kind eq 'write';
		}
		return 'write';
	}
	return $CAP_PRIM_EFFECT{$name} // 'write';
}

# The least upper bound of the body's effects.
sub _cap_lang_effect {
	my ($body, $opts) = @_;
	my $rank = 0;
	foreach my $p (@$body) {
		my $e = &_cap_lang_effect_of($p, $opts);
		my $r = $CAP_EFFECT_RANK{$e} // $CAP_EFFECT_RANK{write};
		$rank = $r if $r > $rank;
	}
	return $CAP_EFFECT_ORDER[$rank];
}

sub _cap_lang_max_effect {
	my ($declared, $inferred) = @_;
	my $d = defined $declared ? $CAP_EFFECT_RANK{$declared} : undef;
	my $i = defined $inferred ? $CAP_EFFECT_RANK{$inferred} : undef;
	$d = 0 unless defined $d;
	$i = 0 unless defined $i;
	return $CAP_EFFECT_ORDER[ $d > $i ? $d : $i ];
}

sub _cap_lang_fingerprint_required {
	my ($body) = @_;
	foreach my $p (@$body) {
		return 1 if (($p->{prim} // '') =~ /^(?:compute|run_command)$/);
	}
	return 0;
}

sub _cap_lang_compile_one {
	my ($form, $macros, $opts) = @_;
	my $sig = $form->{v}[1];
	return { ok => 0, errors => ['bad_define_capability'] }
		unless &_cap_lang_is_list($sig) && @{ $sig->{v} };
	my $raw = &_cap_lang_head($sig);
	return { ok => 0, errors => ['bad_capability_name'] }
		unless $raw =~ /^[a-z][a-z0-9_-]{1,40}$/;
	# A Lisp name may use hyphens; the registry vocabulary is underscores.
	(my $name = $raw) =~ tr/-/_/;
	my %ir = (
		lang        => 1,
		name        => $name,
		words       => [],
		effect      => undef,
		group       => 'records',
		confirm     => '',
		desc        => '',
		route       => '',
		method      => '',
		function    => '',
		returns     => '',
		answers     => [],
		cost        => '',
		scope       => '',
		permission  => '',
		speech      => '',
		verify      => undef,
		surfaces    => [qw(guide associate script)],
		applies     => [],
		slots       => {},
		params      => {},
		required    => {},
		body        => [],
		fingerprint => 0,
		source      => 'jawncode',
	);
	my @errors;
	my @diags;
	my @examples;
	my $diag = sub {
		my ($node, $code, $suggest) = @_;
		push @diags, &_cap_lang_diag($opts->{source_text}, $node, $code, $suggest);
	};
	foreach my $c (@{ $form->{v} }[ 2 .. $#{$form->{v}} ]) {
		my $h = &_cap_lang_head($c);
		my @a = @{ $c->{v} }[ 1 .. $#{$c->{v}} ];
		if ($h eq 'words') {
			$ir{words} = [ grep { defined } map { &_cap_lang_is_str($_) ? $_->{v} : undef } @a ];
		}
		elsif ($h eq 'effect') {
			my $e = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'kw' ? $a[0]{v} : '';
			unless (exists $CAP_EFFECT_RANK{$e}) {
				push @errors, 'bad_effect';
				$diag->($c, 'bad_effect', &_cap_lang_suggest($e, @CAP_EFFECT_ORDER));
			}
			$ir{effect} = $e;
		}
		elsif ($h eq 'group') {
			my $g = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'kw' ? $a[0]{v} : '';
			unless ($CAP_GROUPS{$g}) {
				push @errors, 'bad_group';
				$diag->($c, 'bad_group', &_cap_lang_suggest($g, sort keys %CAP_GROUPS));
			}
			$ir{group} = $g;
		}
		elsif ($h eq 'desc') {
			$ir{desc} = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
		}
		elsif ($h eq 'route') {
			$ir{route} = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
		}
		elsif ($h eq 'method') {
			$ir{method} = lc(@a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '');
		}
		elsif ($h eq 'function') {
			$ir{function} = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
		}
		elsif ($h eq 'source') {
			# The contract's own source (page, remote_control, web_measure) for
			# an atomic policy capability. Without the clause the record keeps its
			# jawncode provenance.
			$ir{source} = $a[0]{v} if @a && &_cap_lang_is_str($a[0]);
		}
		elsif ($h eq 'speech') {
			# The live registry's speech is a coderef, so the IR carries only the
			# marker that one exists; the golden compare checks presence, never
			# the code.
			my $s = @a ? &_cap_lang_value($a[0]) : undef;
			$ir{speech} = defined $s && !ref $s ? "$s" : '';
		}
		elsif ($h eq 'returns') {
			$ir{returns} = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
		}
		elsif ($h eq 'answers') {
			$ir{answers} = [ map { &_cap_lang_is_str($_) ? $_->{v} : () } @a ];
		}
		elsif ($h eq 'cost') {
			my $v = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'kw' ? $a[0]{v} : '';
			unless ($v =~ /^(?:fast|model|batch)$/) {
				push @errors, 'bad_cost';
				$diag->($c, 'bad_cost', &_cap_lang_suggest($v, qw(fast model batch)));
			}
			$ir{cost} = $v;
		}
		elsif ($h eq 'scope') {
			my $v = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'kw' ? $a[0]{v} : '';
			unless ($v =~ /^(?:local|peer)$/) {
				push @errors, 'bad_scope';
				$diag->($c, 'bad_scope', &_cap_lang_suggest($v, qw(local peer)));
			}
			$ir{scope} = $v;
		}
		elsif ($h eq 'permission') {
			my $v = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'kw' ? $a[0]{v} : '';
			unless ($v =~ /^[a-z][a-z0-9_]{1,20}$/) {
				push @errors, 'bad_permission';
				$diag->($c, 'bad_permission');
			}
			$ir{permission} = $v;
		}
		elsif ($h eq 'confirm') {
			$ir{confirm} = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
		}
		elsif ($h eq 'surfaces') {
			my @s = map {
				ref $_ eq 'HASH' && ($_->{k} // '') eq 'kw' ? $_->{v} : ()
			} @a;
			foreach my $s (@s) {
				next if $CAP_SURFACES{$s};
				push @errors, 'bad_surface';
				$diag->($c, 'bad_surface:' . $s, &_cap_lang_suggest($s, sort keys %CAP_SURFACES));
			}
			$ir{surfaces} = \@s if @s;
		}
		elsif ($h eq 'applies') {
			# The machine kinds this capability can run on. Each is a keyword from
			# the house's device vocabulary; an unknown one is refused with the
			# nearest known kind as a suggestion.
			my @d = map {
				ref $_ eq 'HASH' && ($_->{k} // '') eq 'kw' ? $_->{v} : ()
			} @a;
			my @valid;
			foreach my $d (@d) {
				if ($CAP_DEVICE_TYPES{$d}) { push @valid, $d; next; }
				push @errors, 'bad_device_type:' . $d;
				$diag->($c, 'bad_device_type:' . $d, &_cap_lang_suggest($d, sort keys %CAP_DEVICE_TYPES));
			}
			$ir{applies} = \@valid;
		}
		elsif ($h eq 'slots') {
			$ir{slots} = &_cap_lang_slots(\@a, \@errors, $opts, $diag);
		}
		elsif ($h eq 'verify') {
			if (defined $ir{verify}) {
				push @errors, 'duplicate_verify';
				$diag->($c, 'duplicate_verify');
				next;
			}
			my $v = &_cap_lang_verify(\@a, \@errors, $diag);
			$ir{verify} = $v if defined $v;
		}
		elsif ($h eq 'does') {
			foreach my $term (@a) {
				my $x = &_cap_lang_expand($term, $macros, 0);
				if (&_cap_lang_is_err($x)) {
					push @errors, $x->{v};
					$diag->($term, $x->{v});
					next;
				}
				my $prim = &_cap_lang_term($x);
				if (&_cap_lang_is_err($prim)) {
					push @errors, $prim->{v};
					my ($bad) = $prim->{v} =~ /^unknown_primitive:(.*)$/;
					$diag->($term, $prim->{v}, defined $bad ? &_cap_lang_suggest($bad,
						qw(say find open-app play-music app set-setting toggle stage tool run-command compute)) : '');
					next;
				}
				push @{ $ir{body} }, $prim;
			}
		}
		elsif ($h eq 'when') {
			if (exists $ir{when}) { push @errors, 'duplicate_when'; $diag->($c, 'duplicate_when'); }
			if (!@a) { push @errors, 'empty_when'; $diag->($c, 'empty_when'); }
			my @conds;
			foreach my $cond (@a) {
				my $r = &_cap_lang_condition($cond);
				if ($r->{ok}) { push @conds, $r->{condition}; }
				else { push @errors, $r->{error}; $diag->($cond, $r->{error}); }
			}
			$ir{when} = { all => \@conds } if @conds;
		}
		elsif ($h eq 'every') {
			if (exists $ir{schedule}) { push @errors, 'duplicate_schedule'; $diag->($c, 'duplicate_schedule'); }
			if (@a != 1) {
				push @errors, 'every_needs_schedule';
				$diag->($c, 'every_needs_schedule');
			}
			else {
				my $r = &_cap_lang_schedule($a[0]);
				if ($r->{ok}) { $ir{schedule} = $r->{schedule}; }
				else { push @errors, $r->{error}; $diag->($a[0], $r->{error}); }
			}
		}
		elsif ($h eq 'example') {
			my $text = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
			if (!length $text) {
				push @errors, 'example_needs_text';
				$diag->($c, 'example_needs_text');
			}
			else {
				my %args;
				foreach my $arg (@a[ 1 .. $#a ]) {
					next unless &_cap_lang_is_list($arg) && @{ $arg->{v} };
					my $slot = &_cap_lang_head($arg);
					my $v = @{ $arg->{v} } >= 2 ? &_cap_lang_value($arg->{v}[1]) : undef;
					if (!length $slot || ref $v) {
						push @errors, 'example_arg_not_literal:' . $slot;
						$diag->($arg, 'example_arg_not_literal:' . $slot);
						next;
					}
					$args{$slot} = $v;
				}
				push @examples, { text => $text, args => \%args };
			}
		}
		else {
			push @errors, 'unknown_clause:' . $h;
			$diag->($c, 'unknown_clause:' . $h, &_cap_lang_suggest($h,
				qw(words effect group confirm desc route method function returns answers cost scope permission speech verify surfaces applies slots does when every source example)));
		}
	}
	# The slot's prose is the contract's `params`/`required` data. Only slots
	# that carry it are recorded, so a guide tool's bare args leave both empty.
	my (%param_prose, %required_prose);
	foreach my $sname (keys %{ $ir{slots} }) {
		my $slot = $ir{slots}{$sname};
		$param_prose{$sname} = $slot->{desc}
			if defined $slot->{desc} && length $slot->{desc};
		$required_prose{$sname} = $slot->{required_desc}
			if $slot->{required} && defined $slot->{required_desc}
			&& length $slot->{required_desc};
	}
	$ir{params} = \%param_prose;
	$ir{required} = \%required_prose;
	# An example is a grounded utterance and the args it should produce. It is
	# checked against the slots once every clause has been read, so the clause
	# order in the source does not matter.
	foreach my $ex (@examples) {
		foreach my $s (sort keys %{ $ex->{args} }) {
			if (!exists $ir{slots}{$s}) {
				$diag->($form, 'example_unknown_slot:' . $s);
				next;
			}
			my ($ok, $why) = &_cap_slot_value_ok($ir{slots}{$s}, $ex->{args}{$s});
			$diag->($form, 'example_bad_arg:' . $s . ':' . $why) if !$ok;
		}
	}
	$ir{examples} = \@examples if @examples;
	# An atomic capability names a route or a function instead of a composed
	# `does` body; that is how the hand-written policy rows compile.
	push @errors, 'no_body'
		unless @{ $ir{body} } || length($ir{route} // '') || length($ir{function} // '');
	my $inferred = &_cap_lang_effect($ir{body}, $opts);
	$ir{effect} = &_cap_lang_max_effect($ir{effect}, $inferred);
	$ir{fingerprint} = &_cap_lang_fingerprint_required($ir{body}) ? 1 : 0;
	$ir{fingerprint} = 1 if $ir{effect} eq 'compute';
	my $v = &capability_lang_validate(\%ir);
	push @errors, @{ $v->{errors} || [] } unless $v->{ok};
	return { ok => @errors ? 0 : 1, ir => \%ir, errors => \@errors, diagnostics => \@diags };
}

# Compile a `(program name ...)` form. A step is one of:
#   (call "cap" (slot value) ...)        a plain call
#   (let name (call ...))                a call whose result binds `name`
#   (fallback (call ...) (call ...))     try the first, else the second
#   (optional (call ...))                run it, but a failure does not stop the list
#   (retry n (call ...))                 run it up to n times (n in 1..5)
# A `$name` in a step arg refers to an earlier top-level let's result and compiles
# to { result => "name" }. Scope is flat: a let inside a wrapper is refused, and a
# wrapper holds plain calls only. The program's effect is the least upper bound of
# its steps (recursively through a wrapper); it needs the fingerprint if any inner
# step does.
sub _cap_lang_compile_program {
	my ($form, $caps, $macros, $opts) = @_;
	my $raw = $form->{v}[1];
	my $raw_name = ref $raw eq 'HASH' && ($raw->{k} // '') eq 'sym' ? ($raw->{v} // '') : '';
	return { ok => 0, errors => ['bad_program_name'],
		diagnostics => [ &_cap_lang_diag($opts->{source_text}, $form, 'bad_program_name') ] }
		unless $raw_name =~ /^[a-z][a-z0-9_-]{1,40}$/;
	(my $name = $raw_name) =~ tr/-/_/;
	my (@steps, @errors, @diags);
	my $diag = sub {
		my ($node, $code, $suggest) = @_;
		push @diags, &_cap_lang_diag($opts->{source_text}, $node, $code, $suggest);
	};
	my %bound;   # top-level let names already in scope

	# One `(call "cap" (slot value) ...)` -> a compiled step. A `$name` value is a
	# result reference; a literal keeps the type/range check. A step never carries
	# a `kind`; `bind` marks a let.
	my $compile_call = sub {
		my ($node) = @_;
		my @errs;
		my @a = @{ $node->{v} }[ 1 .. $#{$node->{v}} ];
		my $raw_cap = @a && &_cap_lang_is_str($a[0]) ? $a[0]{v} : '';
		(my $cap_name = $raw_cap) =~ tr/-/_/;
		my $cap = $caps->{$cap_name};
		if (!$cap) {
			push @errs, 'unknown_capability:' . $cap_name;
			$diag->($node, 'unknown_capability:' . $cap_name,
				&_cap_lang_suggest($cap_name, sort keys %$caps));
			return { errors => \@errs };
		}
		my %args;
		foreach my $arg (@a[ 1 .. $#a ]) {
			next unless &_cap_lang_is_list($arg) && @{ $arg->{v} };
			my $slot = &_cap_lang_head($arg);
			my $vnode = $arg->{v}[1];
			# A `$name` refers to an earlier top-level let's result.
			if (ref $vnode eq 'HASH' && ($vnode->{k} // '') eq 'sym'
				&& ($vnode->{v} // '') =~ /^\$(.+)$/) {
				my $rname = $1;
				if (!$bound{$rname}) {
					push @errs, 'unknown_result:' . $rname;
					$diag->($arg, 'unknown_result:' . $rname,
						&_cap_lang_suggest($rname, sort keys %bound));
					next;
				}
				$args{$slot} = { result => $rname } if length $slot;
				next;
			}
			my $value = &_cap_lang_value($vnode);
			if (ref $value eq 'HASH') {
				push @errs, 'program_arg_not_literal:' . $slot;
				$diag->($arg, 'program_arg_not_literal:' . $slot);
				next;
			}
			$args{$slot} = $value if length $slot;
		}
		foreach my $slot (keys %{ $cap->{slots} || {} }) {
			next unless $cap->{slots}{$slot}{required};
			next if exists $args{$slot};
			push @errs, 'missing_arg:' . $cap_name . '/' . $slot;
			$diag->($node, 'missing_arg:' . $cap_name . '/' . $slot);
		}
		foreach my $slot (sort keys %args) {
			if (!exists $cap->{slots}{$slot}) {
				push @errs, 'unknown_arg:' . $cap_name . '/' . $slot;
				$diag->($node, 'unknown_arg:' . $cap_name . '/' . $slot);
				next;
			}
			# A result reference is a runtime value: the slot must exist, but its
			# literal type/range check cannot run at compile time.
			next if ref $args{$slot} eq 'HASH';
			my ($ok, $why) = &_cap_slot_value_ok($cap->{slots}{$slot}, $args{$slot});
			if (!$ok) {
				push @errs, 'bad_arg:' . $cap_name . '/' . $slot . ':' . $why;
				$diag->($node, 'bad_arg:' . $cap_name . '/' . $slot . ':' . $why);
			}
		}
		return {
			step => {
				capability  => $cap_name,
				args        => \%args,
				effect      => $cap->{effect} // 'read',
				group       => $cap->{group} // 'records',
				fingerprint => $cap->{fingerprint} ? 1 : 0,
			},
			errors => \@errs,
		};
	};

	# A wrapper branch holds a plain call only: no let, no nested wrapper.
	my $compile_branch = sub {
		my ($node) = @_;
		my $head = &_cap_lang_head($node);
		if ($head eq 'call') {
			my $r = $compile_call->($node);
			push @errors, @{ $r->{errors} || [] };
			return $r;
		}
		if ($head eq 'let') {
			push @errors, 'let_inside_wrapper';
			$diag->($node, 'let_inside_wrapper');
		}
		elsif ($head eq 'fallback' || $head eq 'optional' || $head eq 'retry') {
			push @errors, 'nested_wrapper';
			$diag->($node, 'nested_wrapper');
		}
		else {
			push @errors, 'unknown_program_step:' . $head;
			$diag->($node, 'unknown_program_step:' . $head, &_cap_lang_suggest($head, qw(call)));
		}
		return { errors => [] };
	};

	# A step's effect rank and fingerprint, recursing through a wrapper.
	my $step_effect;
	$step_effect = sub {
		my ($st) = @_;
		return (0, 0) unless ref $st eq 'HASH';
		my $kind = $st->{kind} // '';
		if ($kind eq 'fallback') {
			my ($rank, $fp) = (0, 0);
			foreach my $b (@{ ref $st->{steps} eq 'ARRAY' ? $st->{steps} : [] }) {
				my ($br, $bfp) = $step_effect->($b);
				$rank = $br if $br > $rank;
				$fp = 1 if $bfp;
			}
			return ($rank, $fp);
		}
		if ($kind eq 'optional' || $kind eq 'retry') {
			return $step_effect->($st->{step});
		}
		my $rank = $CAP_EFFECT_RANK{ $st->{effect} // 'read' } // 0;
		return ($rank, $st->{fingerprint} ? 1 : 0);
	};

	my ($when, $schedule);
	foreach my $s (@{ $form->{v} }[ 2 .. $#{$form->{v}} ]) {
		my $head = &_cap_lang_head($s);
		if ($head eq 'when') {
			my @a = @{ $s->{v} }[ 1 .. $#{$s->{v}} ];
			if (defined $when) { push @errors, 'duplicate_when'; $diag->($s, 'duplicate_when'); }
			if (!@a) { push @errors, 'empty_when'; $diag->($s, 'empty_when'); }
			my @conds;
			foreach my $cond (@a) {
				my $r = &_cap_lang_condition($cond);
				if ($r->{ok}) { push @conds, $r->{condition}; }
				else { push @errors, $r->{error}; $diag->($cond, $r->{error}); }
			}
			$when = { all => \@conds } if @conds;
			next;
		}
		if ($head eq 'every') {
			my @a = @{ $s->{v} }[ 1 .. $#{$s->{v}} ];
			if (defined $schedule) { push @errors, 'duplicate_schedule'; $diag->($s, 'duplicate_schedule'); }
			if (@a != 1) {
				push @errors, 'every_needs_schedule';
				$diag->($s, 'every_needs_schedule');
			}
			else {
				my $r = &_cap_lang_schedule($a[0]);
				if ($r->{ok}) { $schedule = $r->{schedule}; }
				else { push @errors, $r->{error}; $diag->($a[0], $r->{error}); }
			}
			next;
		}
		if ($head eq 'let') {
			my @a = @{ $s->{v} }[ 1 .. $#{$s->{v}} ];
			my $rname = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'sym'
				? ($a[0]{v} // '') : '';
			my $body = $a[1];
			my $bn = &_cap_lang_head($body);
			if ($rname !~ /^[a-z][a-z0-9_]{0,40}$/) {
				push @errors, 'bad_result_name:' . $rname;
				$diag->($s, 'bad_result_name:' . $rname);
			}
			if ($bn eq 'call') {
				my $r = $compile_call->($body);
				push @errors, @{ $r->{errors} || [] };
				if ($r->{step}) {
					$r->{step}{bind} = $rname;
					push @steps, $r->{step};
				}
			}
			elsif ($bn eq 'fallback' || $bn eq 'optional' || $bn eq 'retry') {
				push @errors, 'nested_wrapper';
				$diag->($body, 'nested_wrapper');
			}
			else {
				push @errors, 'unknown_program_step:' . $bn;
				$diag->($body, 'unknown_program_step:' . $bn);
			}
			$bound{$rname} = 1 if $rname =~ /^[a-z][a-z0-9_]{0,40}$/;
			next;
		}
		if ($head eq 'fallback') {
			my @branches = @{ $s->{v} }[ 1 .. $#{$s->{v}} ];
			if (@branches != 2) {
				push @errors, 'fallback_needs_two';
				$diag->($s, 'fallback_needs_two');
				next;
			}
			my (@inner, $ok);
			$ok = 1;
			foreach my $b (@branches) {
				my $r = $compile_branch->($b);
				$ok = 0 unless $r->{step};
				push @inner, $r->{step} if $r->{step};
			}
			push @steps, { kind => 'fallback', steps => \@inner } if $ok;
			next;
		}
		if ($head eq 'optional' || $head eq 'retry') {
			my @a = @{ $s->{v} }[ 1 .. $#{$s->{v}} ];
			my ($attempts, $body);
			if ($head eq 'retry') {
				my $n = @a && ref $a[0] eq 'HASH' && ($a[0]{k} // '') eq 'num'
					? $a[0]{v} : undef;
				if (!defined $n || $n != int($n) || $n < 1 || $n > 5) {
					push @errors, 'bad_retry_count';
					$diag->($s, 'bad_retry_count');
					next;
				}
				$attempts = int($n);
				$body = $a[1];
			}
			else {
				$body = $a[0];
			}
			my $r = $compile_branch->($body);
			next unless $r->{step};
			if ($head eq 'retry') {
				push @steps, { kind => 'retry', attempts => $attempts, step => $r->{step} };
			}
			else {
				push @steps, { kind => 'optional', step => $r->{step} };
			}
			next;
		}
		if ($head ne 'call') {
			push @errors, 'unknown_program_step:' . $head;
			$diag->($s, 'unknown_program_step:' . $head,
				&_cap_lang_suggest($head, qw(call let fallback optional retry when every)));
			next;
		}
		my $r = $compile_call->($s);
		push @errors, @{ $r->{errors} || [] };
		push @steps, $r->{step} if $r->{step};
	}
	push @errors, 'no_steps' unless @steps;
	$diag->($form, 'no_steps') unless @steps;
	my ($rank, $fingerprint) = (0, 0);
	foreach my $st (@steps) {
		my ($r, $fp) = $step_effect->($st);
		$rank = $r if $r > $rank;
		$fingerprint = 1 if $fp;
	}
	my $program = {
		lang        => 1,
		kind        => 'program',
		name        => $name,
		steps       => \@steps,
		effect      => $CAP_EFFECT_ORDER[$rank],
		fingerprint => $fingerprint,
		source      => 'jawncode',
	};
	$program->{when} = $when if defined $when;
	$program->{schedule} = $schedule if defined $schedule;
	return { ok => @errors ? 0 : 1, program => $program, errors => \@errors, diagnostics => \@diags };
}

# Compile a whole source: collect macros, then compile every capability form.
sub capability_lang_compile {
	my ($text, %opts) = @_;
	my $read = &capability_lang_read($text);
	unless ($read->{ok}) {
		my $code = $read->{error} // 'read_failed';
		return { ok => 0, capabilities => [], programs => [], errors => [ $code ],
			diagnostics => [ &_cap_lang_diag($text, $read->{pos}, $code) ] };
	}
	my $library = &_cap_lang_library_macros(\%opts);
	unless ($library->{ok}) {
		return { ok => 0, capabilities => [], programs => [], errors => [ $library->{error} ],
			diagnostics => [] };
	}
	my $mc = &_cap_lang_collect_macros($read->{forms}, $library->{macros});
	unless ($mc->{ok}) {
		return { ok => 0, capabilities => [], programs => [], errors => [ $mc->{error} ],
			diagnostics => [ &_cap_lang_diag($text, $mc->{pos}, $mc->{error}) ] };
	}
	my (@caps, @program_forms, @errors, @diagnostics);
	my %copts = (%opts, source_text => $text);
	my %seen;
	foreach my $f (@{ $read->{forms} }) {
		my $h = &_cap_lang_head($f);
		next if $h eq '' || $h eq 'defmacro';
		if ($h eq 'program') { push @program_forms, $f; next; }
		if ($h ne 'define-capability') {
			push @errors, 'unknown_form:' . $h;
			next;
		}
		my $one = &_cap_lang_compile_one($f, $mc->{macros}, \%copts);
		if ($one->{ir} && $one->{ir}{name}) {
			my $n = $one->{ir}{name};
			if ($seen{$n}++) { push @errors, 'duplicate_capability:' . $n; next; }
		}
		push @caps, $one->{ir} if $one->{ir};
		push @errors, @{ $one->{errors} || [] } unless $one->{ok};
		push @diagnostics, @{ $one->{diagnostics} || [] };
	}
	my %caps_by = map { $_->{name} => $_ } @caps;
	my (@programs, %seen_program);
	foreach my $f (@program_forms) {
		my $one = &_cap_lang_compile_program($f, \%caps_by, $mc->{macros}, \%copts);
		if ($one->{program} && length($one->{program}{name} // '')) {
			my $n = $one->{program}{name};
			if ($seen_program{$n}++) { push @errors, 'duplicate_program:' . $n; next; }
		}
		push @programs, $one->{program} if $one->{program};
		push @errors, @{ $one->{errors} || [] } unless $one->{ok};
		push @diagnostics, @{ $one->{diagnostics} || [] };
	}
	push @errors, 'no_capabilities' unless @caps || @programs || @errors;
	return {
		ok           => @errors ? 0 : 1,
		capabilities => \@caps,
		programs     => \@programs,
		errors       => \@errors,
		diagnostics  => \@diagnostics,
	};
}

# Validate a compiled record. Effects are inferred, but the surface/primitive
# partition and the fingerprint rule are hard checks.
sub capability_lang_validate {
	my ($ir) = @_;
	return { ok => 0, errors => ['not_object'] } unless ref $ir eq 'HASH';
	my @errors;
	my $name = $ir->{name} // '';
	push @errors, 'bad_name' unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	my $words = ref $ir->{words} eq 'ARRAY' ? $ir->{words} : [];
	push @errors, 'no_words' unless @$words;
	foreach my $w (@$words) {
		push @errors, 'bad_word'
			unless defined $w && !ref $w && length $w && $w !~ /[\x00-\x1f\x7f]/;
	}
	my $answers = ref $ir->{answers} eq 'ARRAY' ? $ir->{answers} : [];
	foreach my $a (@$answers) {
		push @errors, 'bad_answer' unless defined $a && !ref $a && length $a;
	}
	push @errors, 'bad_cost'
		if length($ir->{cost} // '') && ($ir->{cost} // '') !~ /^(?:fast|model|batch)$/;
	push @errors, 'bad_scope'
		if length($ir->{scope} // '') && ($ir->{scope} // '') !~ /^(?:local|peer)$/;
	my $surfaces = ref $ir->{surfaces} eq 'ARRAY' ? $ir->{surfaces} : [];
	push @errors, 'no_surfaces' unless @$surfaces;
	my %surface;
	foreach my $s (@$surfaces) {
		push @errors, 'bad_surface' unless $CAP_SURFACES{$s};
		$surface{$s} = 1;
	}
	my $applies = ref $ir->{applies} eq 'ARRAY' ? $ir->{applies} : [];
	foreach my $d (@$applies) {
		push @errors, 'bad_device_type:' . $d unless $CAP_DEVICE_TYPES{$d};
	}
	my $group = $ir->{group} // 'records';
	push @errors, 'bad_group' unless $CAP_GROUPS{$group};
	push @errors, 'bad_when' if exists $ir->{when} && !&_cap_lang_when_ok($ir->{when});
	push @errors, 'bad_schedule' if exists $ir->{schedule} && !&_cap_lang_schedule_ok($ir->{schedule});
	my $body = ref $ir->{body} eq 'ARRAY' ? $ir->{body} : [];
	push @errors, 'no_body'
		unless @$body || length($ir->{route} // '') || length($ir->{function} // '');
	foreach my $p (@$body) {
		my $prim = ref $p eq 'HASH' ? ($p->{prim} // '') : '';
		push @errors, 'bad_primitive:' . $prim unless $CAP_PRIM_EFFECT{$prim};
		my $allow = $CAP_PRIM_SURFACE{$prim} || {};
		foreach my $s (keys %surface) {
			push @errors, 'primitive_not_on_surface:' . $s unless $allow->{$s};
		}
		if ($prim =~ /^(?:compute|run_command)$/ && !$ir->{fingerprint}) {
			push @errors, 'compute_needs_fingerprint';
		}
		my $params = ref $p->{params} eq 'HASH' ? $p->{params} : {};
		foreach my $key (keys %$params) {
			my $value = $params->{$key};
			if (ref $value eq 'HASH' && defined $value->{slot}) {
				push @errors, 'unknown_slot:' . $value->{slot}
					unless exists $ir->{slots}{ $value->{slot} };
			}
		}
	}
	my $slots = ref $ir->{slots} eq 'HASH' ? $ir->{slots} : {};
	foreach my $ex (@{ ref $ir->{examples} eq 'ARRAY' ? $ir->{examples} : [] }) {
		next unless ref $ex eq 'HASH';
		push @errors, 'bad_example'
			unless defined $ex->{text} && !ref $ex->{text} && length $ex->{text};
		my $args = ref $ex->{args} eq 'HASH' ? $ex->{args} : {};
		foreach my $s (sort keys %$args) {
			if (!exists $slots->{$s}) { push @errors, 'example_unknown_slot:' . $s; next; }
			my ($ok, $why) = &_cap_slot_value_ok($slots->{$s}, $args->{$s});
			push @errors, 'example_bad_arg:' . $s . ':' . $why unless $ok;
		}
	}
	return { ok => @errors ? 0 : 1, errors => \@errors };
}

# The effect a compiled record carries (the inferred least upper bound).
sub capability_lang_effect {
	my ($ir) = @_;
	return '' unless ref $ir eq 'HASH';
	return $ir->{effect} // '';
}

# Canonical JSON (sorted keys, no whitespace) -> lowercase hex SHA-256, the same
# pin AgentTools uses, so a reviewed record and the live one compare as strings.
sub capability_lang_hash {
	my ($ir) = @_;
	$ir = {} unless defined $ir;
	return sha256_hex(JSON::PP->new->canonical->encode($ir));
}

# A per-surface projection: which capabilities this surface may offer, given the
# device controls and whether the fingerprint unlock is granted. This mirrors
# voice_action_allowed's level/type gate for the voice surface.
sub capability_lang_offer {
	my ($irs, $surface, $controls) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	$controls = {} unless ref $controls eq 'HASH';
	my $level = $controls->{level} // 'full';
	my $revealed = $controls->{revealed} ? 1 : 0;
	my $types = ref $controls->{types} eq 'HASH' ? $controls->{types} : {};
	# When the caller knows which machine will RUN the offered action, an action
	# declared for another device class is not offered. A plural is accepted.
	my $device = lc($controls->{device} // '');
	$device =~ s/^\s+|\s+$//g;
	$device = substr($device, 0, -1)
		if length($device) > 3 && !$CAP_DEVICE_TYPES{$device} && $CAP_DEVICE_TYPES{substr($device, 0, -1)};
	my @out;
	foreach my $ir (@{ $irs || [] }) {
		next unless ref $ir eq 'HASH';
		if (length $device && ref $ir->{applies} eq 'ARRAY' && @{$ir->{applies}}) {
			next unless grep { $_ eq 'all' || $_ eq '*' || $_ eq $device } @{$ir->{applies}};
		}
		my $surfaces = ref $ir->{surfaces} eq 'ARRAY' ? $ir->{surfaces} : [];
		next unless grep { $_ eq $surface } @$surfaces;
		next if $ir->{fingerprint} && !$revealed;
		my $group = $ir->{group} // 'records';
		next if exists $types->{$group} && !$types->{$group};
		my $effect = $ir->{effect} // 'read';
		if ($surface eq 'voice') {
			next if $level eq 'answers' && $effect ne 'read';
			next if $level eq 'act' && $effect eq 'write'
				&& ($group eq 'system' || $group eq 'remote' || $group eq 'generate');
		}
		push @out, $ir->{name};
	}
	return \@out;
}

# ---- sources --------------------------------------------------------------

# Exactly one source: `data` (a string), `file` (a path) or `setting` (a synced
# __president setting). A file is the base surface; a setting is an extension.
sub capability_lang_source {
	my (%opts) = @_;
	my @given = grep { defined $opts{$_} && length $opts{$_} } qw(data file setting);
	return { ok => 0, error => 'source_required' } unless @given;
	return { ok => 0, error => 'source_ambiguous' } if @given > 1;
	my $via = $given[0];
	return { ok => 1, text => $opts{data}, via => 'data' } if $via eq 'data';
	if ($via eq 'file') {
		my $r = &_cap_lang_slurp($opts{file});
		return $r unless $r->{ok};
		return { ok => 1, text => $r->{text}, via => 'file', path => $opts{file} };
	}
	my $raw = eval {
		&subs::setting_grabber({
			app => '__president', setting => $opts{setting}, device => 'all',
		});
	};
	return { ok => 0, error => 'setting_unreadable' } unless defined $raw;
	return { ok => 1, text => $raw, via => 'setting', setting => $opts{setting} };
}

# Source -> compile, with the source route reported back.
sub capability_lang_run {
	my (%opts) = @_;
	my $src = &capability_lang_source(%opts);
	return { ok => 0, capabilities => [], errors => [ $src->{error} ] }
		unless $src->{ok};
	my $res = &capability_lang_compile($src->{text}, %opts);
	$res->{via} = $src->{via};
	return $res;
}

# ---- emitters and the golden compile --------------------------------------

# A registry name as a jawncode identifier/slot. Hyphens and anything else that
# is not [a-z0-9_] become '_', and a leading digit gets a 'p_' prefix.
sub _cap_lang_sym {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s = lc $s;
	$s =~ s/[^a-z0-9_]+/_/g;
	$s =~ s/^_+|_+$//g;
	$s = 'p_' . $s if $s =~ /^[0-9]/;
	$s = 'p' if $s eq '';
	return $s;
}

# A string as a jawncode string literal body: backslash, quote, and the
# whitespace control characters escaped; other control bytes dropped.
sub _cap_lang_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/\\/\\\\/g;
	$s =~ s/"/\\"/g;
	$s =~ s/\n/\\n/g;
	$s =~ s/\r/\\r/g;
	$s =~ s/\t/\\t/g;
	$s =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
	return $s;
}

sub _cap_lang_emit_verify_value {
	my ($value) = @_;
	return '0' unless defined $value;
	if (!ref $value) {
		my $flags = B::svref_2object(\$value)->FLAGS;
		return "$value" if $flags & (B::SVf_IOK() | B::SVf_NOK());
	}
	return '"' . &_cap_lang_quote($value) . '"';
}

# Emit the verify clause from a row's data, in the canonical key order.
sub _cap_lang_emit_verify_spec {
	my ($spec, $indent) = @_;
	$indent = '' unless defined $indent;
	my $src = '';
	foreach my $key (@CAP_VERIFY_KEYS) {
		next unless exists $spec->{$key};
		$src .= $indent . '(' . $key . ' '
			. &_cap_lang_emit_verify_value($spec->{$key}) . ")\n";
	}
	if (ref $spec->{'read_params'} eq 'HASH') {
		foreach my $name (sort keys %{ $spec->{'read_params'} }) {
			next unless $name =~ /^[a-z][a-z0-9_]*$/;
			my $value = $spec->{'read_params'}{$name};
			next unless defined $value && !ref $value;
			$src .= $indent . '(read_param ' . $name . ' "'
				. &_cap_lang_quote("$value") . "\")\n";
		}
	}
	return $src;
}

sub _cap_lang_emit_verify {
	my ($verify, $indent) = @_;
	$indent = '' unless defined $indent;
	return '' unless ref $verify eq 'HASH';
	my $src = $indent . "(verify\n";
	if (defined $verify->{'by'} && length "$verify->{'by'}") {
		$src .= $indent . '  (by "' . &_cap_lang_quote($verify->{'by'}) . "\")\n";
		my $variants = ref $verify->{'variants'} eq 'HASH' ? $verify->{'variants'} : {};
		foreach my $key (sort keys %$variants) {
			my $spec = ref $variants->{$key} eq 'HASH' ? $variants->{$key} : {};
			$src .= $indent . '  (variant "' . &_cap_lang_quote($key) . "\"\n";
			$src .= &_cap_lang_emit_verify_spec($spec, $indent . '    ');
			$src .= $indent . "  )\n";
		}
	}
	else {
		$src .= &_cap_lang_emit_verify_spec($verify, $indent . '  ');
	}
	$src .= $indent . ")\n";
	return $src;
}

# One @gb::app_actions row as a define-capability form. The action's declared
# params become slots, and the body calls the same app/do with those slots.
sub capability_lang_emit_app_action {
	my ($row, %opts) = @_;
	return '' unless ref $row eq 'HASH';
	my $app = $row->{app} // '';
	my $do = $row->{do} // '';
	return '' unless length $app && length $do;
	my $kind = (($row->{kind} // 'read') eq 'write') ? 'write' : 'read';
	my $name = &_cap_lang_sym($app . '_' . $do);
	my $params = ref $row->{params} eq 'HASH' ? $row->{params} : {};
	my $required = ref $row->{required} eq 'HASH' ? $row->{required} : {};
	my @params = sort keys %$params;
	my $desc = $row->{desc} // ($app . ' ' . $do);
	my $group = $opts{group} // 'records';
	my $contract = ref $opts{contract} eq 'HASH' ? $opts{contract} : {};
	my $src = "(define-capability ($name)\n";
	$src .= '  (words "' . &_cap_lang_quote($desc) . "\")\n";
	$src .= '  (desc "' . &_cap_lang_quote($desc) . "\")\n";
	$src .= '  (effect :' . $kind . ")\n";
	$src .= '  (group :' . $group . ")\n" if $CAP_GROUPS{$group};
	$src .= '  (route "' . &_cap_lang_quote($row->{route}) . "\")\n" if length($row->{route} // '');
	$src .= '  (method "' . lc($row->{method} // '') . "\")\n" if length($row->{method} // '');
	$src .= "  (surfaces :voice :guide :associate :script)\n";
	if (ref $row->{applies} eq 'ARRAY' && @{ $row->{applies} }) {
		$src .= '  (applies' . join('', map { ' :' . $_ } @{ $row->{applies} }) . ")\n";
	}
	$src .= '  (returns "' . &_cap_lang_quote($contract->{returns}) . "\")\n" if length($contract->{returns} // '');
	if (ref $contract->{answers} eq 'ARRAY' && @{ $contract->{answers} }) {
		$src .= '  (answers' . join('', map { ' "' . &_cap_lang_quote($_) . '"' } @{ $contract->{answers} }) . ")\n";
	}
	$src .= '  (cost :' . $contract->{cost} . ")\n" if length($contract->{cost} // '');
	$src .= '  (scope :' . $contract->{scope} . ")\n" if length($contract->{scope} // '');
	$src .= '  (permission :' . lc($contract->{permission}) . ")\n" if length($contract->{permission} // '');
	if ($kind eq 'write' && defined $row->{confirm} && length $row->{confirm}) {
		$src .= '  (confirm "' . &_cap_lang_quote($row->{confirm}) . "\")\n";
	}
	# The registry's speech is a coderef; the declaration marks its presence only.
	$src .= "  (speech builtin)\n" if ref $row->{speech} eq 'CODE';
	if (@params) {
		$src .= "  (slots\n";
		foreach my $p (@params) {
			my $sym = &_cap_lang_sym($p);
			my $desc = $params->{$p} // '';
			$src .= '    (' . $sym . ' string';
			$src .= ' "' . &_cap_lang_quote($desc) . '"' if length $desc;
			if (exists $required->{$p}) {
				$src .= ' required';
				my $req = $required->{$p} // '';
				$src .= ' "' . &_cap_lang_quote($req) . '"' if length $req;
			}
			$src .= ")\n";
		}
		$src .= "  )\n";
	}
	$src .= &_cap_lang_emit_verify($row->{verify}, '  ') if ref $row->{verify} eq 'HASH';
	$src .= '  (does (app "' . &_cap_lang_quote($app) . '" "' . &_cap_lang_quote($do) . '"';
	foreach my $p (@params) {
		my $sym = &_cap_lang_sym($p);
		$src .= ' (' . $sym . ' $' . $sym . ')';
	}
	$src .= "))\n)\n";
	return $src;
}

# One @gb::guide_tools entry as a define-capability form. The tool's args become
# slots and the body calls the closed `tool` primitive by name.
sub capability_lang_emit_guide_tool {
	my ($tool, %opts) = @_;
	return '' unless ref $tool eq 'HASH';
	my $name = &_cap_lang_sym($tool->{name} // '');
	return '' unless length $name;
	my $args = ref $tool->{args} eq 'HASH' ? $tool->{args} : {};
	my @args = sort keys %$args;
	my $group = $opts{group} // 'records';
	my $desc = $tool->{desc} // $name;
	my $src = "(define-capability ($name)\n";
	$src .= '  (words "' . &_cap_lang_quote($desc) . "\")\n";
	$src .= '  (desc "' . &_cap_lang_quote($desc) . "\")\n";
	$src .= '  (group :' . $group . ")\n" if $CAP_GROUPS{$group};
	$src .= "  (surfaces :voice :guide :associate :script)\n";
	if (ref $tool->{applies} eq 'ARRAY' && @{ $tool->{applies} }) {
		$src .= '  (applies' . join('', map { ' :' . $_ } @{ $tool->{applies} }) . ")\n";
	}
	if (@args) {
		$src .= "  (slots\n";
		foreach my $a (@args) {
			my $prose = $args->{$a};
			$src .= '    (' . &_cap_lang_sym($a) . ' string';
			$src .= ' "' . &_cap_lang_quote($prose) . '"'
				if defined $prose && !ref $prose && length $prose;
			$src .= ")\n";
		}
		$src .= "  )\n";
	}
	$src .= '  (does (tool "' . &_cap_lang_quote($name) . '"';
	foreach my $a (@args) {
		my $sym = &_cap_lang_sym($a);
		$src .= ' (' . $sym . ' $' . $sym . ')';
	}
	$src .= "))\n)\n";
	return $src;
}

# One coding tool (the Coding agent's prompt vocabulary) as a define-capability
# form. The body is the generic `tool` marker; the Coding agent's own executor
# reads the name, so the form carries the description, the surfaces the verb is
# offered on, and nothing the capability executor would run. The JSON example
# stays in the fallback row, as it does for a guide tool.
sub capability_lang_emit_coding_tool {
	my ($row) = @_;
	return '' unless ref $row eq 'HASH';
	my $name = &_cap_lang_sym($row->{name} // '');
	return '' unless length $name;
	my $desc = $row->{desc} // $name;
	my $words = $row->{words} // $desc;
	my @surfaces = @{ ref $row->{surfaces} eq 'ARRAY' && @{ $row->{surfaces} }
		? $row->{surfaces} : ['coding'] };
	my $src = "(define-capability ($name)\n";
	$src .= '  (words "' . &_cap_lang_quote($words) . "\")\n";
	$src .= '  (desc "' . &_cap_lang_quote($desc) . "\")\n";
	$src .= "  (group :coding)\n";
	$src .= '  (surfaces' . join('', map { ' :' . &_cap_lang_sym($_) } @surfaces) . ")\n";
	$src .= '  (does (tool "' . &_cap_lang_quote($name) . "\"))\n)\n";
	return $src;
}

# One hand-written policy row (page, remote_control, web_measure_*) as an
# atomic define-capability form. A policy row names a route or a function, not a
# composed `does` body, so the compiler accepts it without one. The contract's
# boolean `confirm` has no sentence here; the marker "1" carries its presence
# only, and the golden compare checks presence.
sub capability_lang_emit_policy {
	my ($row, %opts) = @_;
	return '' unless ref $row eq 'HASH';
	my $name = &_cap_lang_sym($row->{name} // $row->{function} // '');
	return '' unless length $name;
	my $kind = (($row->{kind} // 'read') eq 'write') ? 'write' : 'read';
	my $source = $row->{source} // '';
	my $desc = $row->{desc} // $name;
	my $group = $opts{group} // 'records';
	my $src = "(define-capability ($name)\n";
	$src .= '  (source "' . &_cap_lang_quote($source) . "\")\n" if length $source;
	$src .= '  (words "' . &_cap_lang_quote($desc) . "\")\n";
	$src .= '  (desc "' . &_cap_lang_quote($row->{desc}) . "\")\n";
	$src .= '  (effect :' . $kind . ")\n";
	$src .= '  (group :' . $group . ")\n" if $CAP_GROUPS{$group};
	$src .= '  (route "' . &_cap_lang_quote($row->{route}) . "\")\n" if length($row->{route} // '');
	$src .= '  (method "' . lc($row->{method} // '') . "\")\n" if length($row->{method} // '');
	$src .= '  (function "' . &_cap_lang_quote($row->{function}) . "\")\n" if length($row->{function} // '');
	$src .= "  (surfaces :guide :associate :script)\n";
	if (ref $row->{applies} eq 'ARRAY' && @{ $row->{applies} }) {
		$src .= '  (applies' . join('', map { ' :' . $_ } @{ $row->{applies} }) . ")\n";
	}
	$src .= '  (returns "' . &_cap_lang_quote($row->{returns}) . "\")\n" if length($row->{returns} // '');
	if (ref $row->{answers} eq 'ARRAY' && @{ $row->{answers} }) {
		$src .= '  (answers' . join('', map { ' "' . &_cap_lang_quote($_) . '"' } @{ $row->{answers} }) . ")\n";
	}
	$src .= '  (cost :' . $row->{cost} . ")\n" if length($row->{cost} // '');
	$src .= '  (scope :' . $row->{scope} . ")\n" if length($row->{scope} // '');
	$src .= '  (permission :' . lc($row->{permission}) . ")\n" if length($row->{permission} // '');
	# The policy's boolean confirm is not a sentence; carry its presence.
	$src .= "  (confirm \"1\")\n" if $row->{confirm};
	my $params = ref $row->{params} eq 'HASH' ? $row->{params} : {};
	if (keys %$params) {
		$src .= "  (slots\n";
		foreach my $p (sort keys %$params) {
			$src .= '    (' . &_cap_lang_sym($p) . " string)\n";
		}
		$src .= "  )\n";
	}
	$src .= ")\n";
	return $src;
}

# Emit, compile and diff every registry entry. `tool_kind` is a callback naming
# a guide tool's read/write kind (the controller's two lexical maps); without it
# a tool is a write, the conservative default. The comparison covers the fields
# both records carry: name, effect, slot/param names, and the write's confirm.
sub capability_lang_golden_compile {
	my ($app_rows, $guide_tools, %opts) = @_;
	$app_rows = [] unless ref $app_rows eq 'ARRAY';
	$guide_tools = [] unless ref $guide_tools eq 'ARRAY';
	my (%app_by, %tool_by);
	my $source = '';
	my $contract_cb = $opts{contract};
	my $app_group_cb = $opts{app_group};
	my $tool_group_cb = $opts{tool_group};
	foreach my $r (@$app_rows) {
		next unless ref $r eq 'HASH' && length($r->{app} // '') && length($r->{do} // '');
		$app_by{ $r->{app} . '/' . $r->{do} } = $r;
		my $contract_row = ref $contract_cb eq 'CODE' ? $contract_cb->($r->{app}, $r->{do}) : undef;
		my $group = ref $app_group_cb eq 'CODE' ? $app_group_cb->($r->{app}, $r->{do}) : 'records';
		$source .= &capability_lang_emit_app_action($r, contract => $contract_row, group => $group);
	}
	foreach my $t (@$guide_tools) {
		next unless ref $t eq 'HASH' && length($t->{name} // '');
		$tool_by{ $t->{name} } = $t;
		my $group = ref $tool_group_cb eq 'CODE' ? $tool_group_cb->($t->{name}) : 'records';
		$source .= &capability_lang_emit_guide_tool($t, group => $group);
	}
	my $action_kind = sub {
		my ($app, $do) = @_;
		my $r = $app_by{ $app . '/' . $do } or return 'write';
		return (($r->{kind} // 'read') eq 'write') ? 'write' : 'read';
	};
	my %compile_opts = (action_kind => $action_kind);
	$compile_opts{tool_kind} = $opts{tool_kind} if ref $opts{tool_kind} eq 'CODE';
	my $compiled = &capability_lang_compile($source, %compile_opts);
	my @mismatch = @{ $compiled->{errors} || [] };
	my %ir = map { $_->{name} => $_ } @{ $compiled->{capabilities} || [] };
	foreach my $r (@$app_rows) {
		next unless ref $r eq 'HASH' && length($r->{app} // '') && length($r->{do} // '');
		my $name = &_cap_lang_sym($r->{app} . '_' . $r->{do});
		my $cap = $ir{$name};
		if (!$cap) { push @mismatch, "$name: missing"; next; }
		my $kind = (($r->{kind} // 'read') eq 'write') ? 'write' : 'read';
		push @mismatch, "$name: effect $cap->{effect} != $kind"
			unless ($cap->{effect} // '') eq $kind;
		my @want = sort map { &_cap_lang_sym($_) } keys %{ ref $r->{params} eq 'HASH' ? $r->{params} : {} };
		my @got = sort keys %{ $cap->{slots} || {} };
		push @mismatch, "$name: slots [@got] != [@want]" unless "@got" eq "@want";
		my %want_required = map { &_cap_lang_sym($_) => 1 }
			keys %{ ref $r->{required} eq 'HASH' ? $r->{required} : {} };
		my %got_required = map { $_ => 1 }
			grep { $cap->{slots}{$_}{required} } keys %{ $cap->{slots} || {} };
		push @mismatch, "$name: required [" . join(',', sort keys %got_required) . "] != ["
			. join(',', sort keys %want_required) . ']'
			if join(',', sort keys %want_required) ne join(',', sort keys %got_required);
		# The parameter prose and the required-field prose are carried by the
		# slot form now, so a changed description is a golden mismatch.
		my $want_params = ref $r->{params} eq 'HASH' ? $r->{params} : {};
		my $got_params = ref $cap->{params} eq 'HASH' ? $cap->{params} : {};
		foreach my $k (sort keys %$want_params) {
			my $sym = &_cap_lang_sym($k);
			push @mismatch, "$name: param $sym prose"
				if !defined $got_params->{$sym} || $got_params->{$sym} ne $want_params->{$k};
		}
		my $want_req_prose = ref $r->{required} eq 'HASH' ? $r->{required} : {};
		my $got_req_prose = ref $cap->{required} eq 'HASH' ? $cap->{required} : {};
		foreach my $k (sort keys %$want_req_prose) {
			my $sym = &_cap_lang_sym($k);
			push @mismatch, "$name: required $sym prose"
				if !defined $got_req_prose->{$sym} || $got_req_prose->{$sym} ne $want_req_prose->{$k};
		}
		push @mismatch, "$name: write without confirm"
			if $kind eq 'write' && !length($cap->{confirm} // '');
		my $want_speech = ref $r->{speech} eq 'CODE' ? 1 : 0;
		my $got_speech = length($cap->{speech} // '') ? 1 : 0;
		push @mismatch, "$name: speech presence $got_speech != $want_speech"
			unless $got_speech == $want_speech;
		push @mismatch, "$name: desc" if ($cap->{desc} // '') ne ($r->{desc} // '');
		push @mismatch, "$name: route" if ($cap->{route} // '') ne ($r->{route} // '');
		push @mismatch, "$name: method" if ($cap->{method} // '') ne lc($r->{method} // '');
		if (ref $app_group_cb eq 'CODE') {
			my $g = $app_group_cb->($r->{app}, $r->{do});
			push @mismatch, "$name: group $cap->{group} != $g"
				if defined $g && $CAP_GROUPS{$g} && ($cap->{group} // '') ne $g;
		}
		if (ref $contract_cb eq 'CODE') {
			my $c = $contract_cb->($r->{app}, $r->{do});
			if ($c) {
				push @mismatch, "$name: returns" if ($cap->{returns} // '') ne ($c->{returns} // '');
				my @want_answers = @{ ref $c->{answers} eq 'ARRAY' ? $c->{answers} : [] };
				my @got_answers = @{ ref $cap->{answers} eq 'ARRAY' ? $cap->{answers} : [] };
				push @mismatch, "$name: answers [@got_answers] != [@want_answers]"
					if "@got_answers" ne "@want_answers";
				push @mismatch, "$name: cost" if ($cap->{cost} // '') ne ($c->{cost} // '');
				push @mismatch, "$name: scope" if ($cap->{scope} // '') ne ($c->{scope} // '');
				push @mismatch, "$name: permission"
					if ($cap->{permission} // '') ne lc($c->{permission} // '');
			}
		}
	}
	foreach my $t (@$guide_tools) {
		next unless ref $t eq 'HASH' && length($t->{name} // '');
		my $name = &_cap_lang_sym($t->{name});
		my $cap = $ir{$name};
		if (!$cap) { push @mismatch, "$name: missing"; next; }
		my @want = sort map { &_cap_lang_sym($_) } keys %{ ref $t->{args} eq 'HASH' ? $t->{args} : {} };
		my @got = sort keys %{ $cap->{slots} || {} };
		push @mismatch, "$name: slots [@got] != [@want]" unless "@got" eq "@want";
		push @mismatch, "$name: desc" if ($cap->{desc} // '') ne ($t->{desc} // '');
		if (ref $tool_group_cb eq 'CODE') {
			my $g = $tool_group_cb->($name);
			push @mismatch, "$name: group $cap->{group} != $g"
				if defined $g && $CAP_GROUPS{$g} && ($cap->{group} // '') ne $g;
		}
		if (ref $opts{tool_kind} eq 'CODE') {
			my $kind = $opts{tool_kind}->($name);
			push @mismatch, "$name: effect $cap->{effect} != $kind"
				if defined $kind && ($cap->{effect} // '') ne $kind;
		}
	}
	return {
		ok           => @mismatch ? 0 : 1,
		source       => $source,
		capabilities => $compiled->{capabilities} || [],
		errors       => $compiled->{errors} || [],
		mismatches   => \@mismatch,
	};
}

# Emit, compile and diff every hand-written policy row. The comparison covers
# the fields the contract carries as data: source, name, kind, route/method or
# function, parameter names, returns, answers, scope, cost, confirm presence,
# permission and desc. The policy's parameter descriptions are not carried by
# the IR (a slot holds its name, not its prose), and its boolean confirm is
# carried as presence only; the compare checks the names and the presence.
sub capability_lang_golden_policy {
	my ($policy_rows, %opts) = @_;
	$policy_rows = [] unless ref $policy_rows eq 'ARRAY';
	my $source = '';
	foreach my $r (@$policy_rows) {
		next unless ref $r eq 'HASH';
		$source .= &capability_lang_emit_policy($r, %opts);
	}
	my $compiled = &capability_lang_compile($source);
	my @mismatch = @{ $compiled->{errors} || [] };
	my %ir = map { $_->{name} => $_ } @{ $compiled->{capabilities} || [] };
	foreach my $r (@$policy_rows) {
		next unless ref $r eq 'HASH';
		my $name = &_cap_lang_sym($r->{name} // $r->{function} // '');
		next unless length $name;
		my $cap = $ir{$name};
		if (!$cap) { push @mismatch, "$name: missing"; next; }
		push @mismatch, "$name: source " . ($cap->{source} // '') . ' != ' . ($r->{source} // '')
			if ($cap->{source} // '') ne ($r->{source} // '');
		my $kind = (($r->{kind} // 'read') eq 'write') ? 'write' : 'read';
		push @mismatch, "$name: kind " . ($cap->{effect} // '') . " != $kind"
			if ($cap->{effect} // '') ne $kind;
		push @mismatch, "$name: route" if ($cap->{route} // '') ne ($r->{route} // '');
		push @mismatch, "$name: method" if ($cap->{method} // '') ne lc($r->{method} // '');
		push @mismatch, "$name: function" if ($cap->{function} // '') ne ($r->{function} // '');
		my @want = sort map { &_cap_lang_sym($_) }
			keys %{ ref $r->{params} eq 'HASH' ? $r->{params} : {} };
		my @got = sort keys %{ $cap->{slots} || {} };
		push @mismatch, "$name: params [@got] != [@want]" unless "@got" eq "@want";
		push @mismatch, "$name: returns" if ($cap->{returns} // '') ne ($r->{returns} // '');
		my @want_answers = @{ ref $r->{answers} eq 'ARRAY' ? $r->{answers} : [] };
		my @got_answers = @{ ref $cap->{answers} eq 'ARRAY' ? $cap->{answers} : [] };
		push @mismatch, "$name: answers [@got_answers] != [@want_answers]"
			if "@got_answers" ne "@want_answers";
		push @mismatch, "$name: scope" if ($cap->{scope} // '') ne ($r->{scope} // '');
		push @mismatch, "$name: cost" if ($cap->{cost} // '') ne ($r->{cost} // '');
		my $got_confirm = length($cap->{confirm} // '') ? 1 : 0;
		my $want_confirm = $r->{confirm} ? 1 : 0;
		push @mismatch, "$name: confirm presence $got_confirm != $want_confirm"
			unless $got_confirm == $want_confirm;
		push @mismatch, "$name: permission"
			if ($cap->{permission} // '') ne lc($r->{permission} // '');
		push @mismatch, "$name: desc" if ($cap->{desc} // '') ne ($r->{desc} // '');
	}
	return {
		ok           => @mismatch ? 0 : 1,
		source       => $source,
		capabilities => $compiled->{capabilities} || [],
		errors       => $compiled->{errors} || [],
		mismatches   => \@mismatch,
	};
}

1;

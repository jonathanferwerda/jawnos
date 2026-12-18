package subs;

# GuideLegacy - the first, safe retirement layer for the Guide's legacy verbs.
#
# The typed contract (GuideContract.pm) is the new front door: twelve verbs,
# from `answer` to the appointment writes. The executor still accepts every
# legacy action, and stored actions, programs, bindings and learned verbs must
# keep working. This module only observes the old top-level shapes the contract
# replaces, never a contract object: that carries `verb` and is never counted.
#
#   guide_legacy_shape($action)  -> a retired top-level action classified into
#                                  one contract verb, or undef
#   guide_legacy_mode($surface)  -> allow | warn | refuse
#   guide_legacy_note($verb, $surface) -> count and log one compatibility hit
#   guide_legacy_counts()        -> this machine's counter hash
#
# A contract object carries `verb` and is never counted. A legacy top-level
# action is a hash with an `action` key and no `verb`. An approved binding, a
# definition, a gesture or a learned verb is also a top-level `action`, but its
# name is not in the retired list, so it passes through untouched.
#
# `warn` accepts the action and counts it; `refuse` is a QA-only mode and never
# the default. `__president/guide_legacy = allow|warn|refuse` overrides the
# surface default. The counter is machine-local: it rides this machine's own
# device row, never `all`, and is not an explicit sync write.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;

use JSON::PP ();

our @GUIDE_LEGACY_VERBS = qw(
	say done ask find lookup app play_music open_app close_app program
	records recall data money agenda brief where_when measure task note
	person place travel media weather
	create update delete undo promote discard stop generate
	alias unalias remind
);

# The legacy action -> contract verb. The mapping is descriptive, not
# executable: the raw action still runs unchanged in warn/allow mode.
#
# The trailing group is the appointment and record verbs the contract now
# shapes too, plus `stop`, `generate`, `alias` and `unalias`. A self-mapping
# entry (`create => 'create'`) is not a translation: the typed shape and the
# legacy action share a word, and the layer's job is to observe whether the
# model still reaches for the untyped one. `stop` acts at once rather than
# staging, and `alias`/`unalias` write before the executor sees them, but the
# counter is about the shape, not the timing or the effect. `remind` is the
# exception — since v0.1.6429 its contract shape is `act` with
# `do: "remind"`.
our %GUIDE_LEGACY_MAP = (
	say => 'answer',
	done => 'answer',
	ask => 'ask',
	find => 'search',
	lookup => 'search',
	app => 'act',
	play_music => 'act',
	open_app => 'act',
	close_app => 'act',
	program => 'plan',
	records => 'read',
	recall => 'read',
	data => 'read',
	money => 'read',
	agenda => 'read',
	brief => 'read',
	where_when => 'read',
	measure => 'read',
	task => 'read',
	note => 'read',
	person => 'read',
	place => 'read',
	travel => 'read',
	media => 'read',
	weather => 'read',
	create => 'create',
	update => 'update',
	delete => 'delete',
	undo => 'undo',
	promote => 'promote',
	discard => 'discard',
	stop => 'stop',
	generate => 'generate',
	alias => 'alias',
	unalias => 'unalias',
	remind => 'act',
);

# A bounded counter: only the retired verbs, and never past this ceiling. The
# value is a diagnostic, not an accounting figure; a saturated count still says
# "this verb is still in use".
our $GUIDE_LEGACY_COUNT_MAX = 1_000_000;
our $GUIDE_LEGACY_COUNTS_SETTING = 'guide_legacy_counts';
our $GUIDE_LEGACY_MODE_SETTING = 'guide_legacy';

sub guide_legacy_verbs {
	return [ @GUIDE_LEGACY_VERBS ];
}

# Classify a raw model action. A contract object (one with a `verb`) is not a
# legacy shape, and neither is any action name the contract does not replace.
sub guide_legacy_shape {
	my ($action) = @_;
	return undef unless ref $action eq 'HASH';
	return undef if exists $action->{'verb'} && defined $action->{'verb'} && length $action->{'verb'};
	my $name = $action->{'action'};
	return undef unless defined $name && !ref $name && length $name;
	$name = lc $name;
	$name =~ s/[^a-z0-9_]+//g;
	my $verb = $GUIDE_LEGACY_MAP{$name};
	return undef unless defined $verb;
	return {
		legacy => 1,
		verb => $verb,
		name => $name,
		original => $action,
	};
}

# The surface default: the typed Guide and its window associate warn and count;
# the wrist, the peer rail and anything else keep the old list silently. An
# explicit value may force any mode for a replay or a QA run.
sub guide_legacy_mode {
	my ($surface) = @_;
	$surface = '' unless defined $surface && !ref $surface;
	my $v = eval { &setting_grabber({ app => '__president', setting => $GUIDE_LEGACY_MODE_SETTING }) };
	if (defined $v && !ref $v && length $v) {
		$v =~ s/^\s+|\s+$//g;
		$v = lc $v;
		return 'allow' if $v eq 'allow';
		return 'warn' if $v eq 'warn' || $v eq 'count';
		return 'refuse' if $v eq 'refuse' || $v eq 'deny';
	}
	return 'warn' if $surface eq 'guide' || $surface eq 'associate';
	return 'allow';
}

# This machine's counter, keyed by the retired action name. A missing, invalid
# or unreadable row is an empty counter, never an exception.
sub guide_legacy_counts {
	my %counts;
	my $raw = eval {
		&setting_grabber({
			app => '__president',
			setting => $GUIDE_LEGACY_COUNTS_SETTING,
			device => &device_setter(),
		})
	};
	return \%counts unless defined $raw && !ref $raw && length $raw;
	my $decoded = eval { JSON::PP::decode_json($raw) };
	return \%counts unless ref $decoded eq 'HASH';
	foreach my $name ( sort keys %{$decoded} ) {
		next unless $GUIDE_LEGACY_MAP{$name};
		my $value = $decoded->{$name};
		next if ref $value || !defined $value || $value !~ /^\d+$/;
		$value = $GUIDE_LEGACY_COUNT_MAX if $value > $GUIDE_LEGACY_COUNT_MAX;
		$counts{$name} = int($value);
	}
	return \%counts;
}

# Count one compatibility hit and log a short line. Every effect is best effort:
# a broken counter store, a blocked log or a failed write must never fail the
# turn that is still trying to help the person.
sub guide_legacy_note {
	my ($name, $surface) = @_;
	$name = '' unless defined $name && !ref $name;
	$name = lc $name;
	$name =~ s/[^a-z0-9_]+//g;
	$surface = '' unless defined $surface && !ref $surface;

	my $counts = eval { &guide_legacy_counts() };
	$counts = {} unless ref $counts eq 'HASH';
	if ($GUIDE_LEGACY_MAP{$name}) {
		my $count = int($counts->{$name} // 0) + 1;
		$count = $GUIDE_LEGACY_COUNT_MAX if $count > $GUIDE_LEGACY_COUNT_MAX;
		$counts->{$name} = $count;
		eval {
			&setting_setter({
				app => '__president',
				setting => $GUIDE_LEGACY_COUNTS_SETTING,
				device => &device_setter(),
				value => JSON::PP::encode_json({ %{$counts} }),
			});
		};
	}
	eval {
		&log_writer('guide legacy: ' . (length($name) ? $name : 'unknown')
			. ' on ' . (length($surface) ? $surface : 'unknown'));
	};
	return $counts;
}

1;

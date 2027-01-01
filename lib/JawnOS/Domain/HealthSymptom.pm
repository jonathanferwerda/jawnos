package subs;

# HealthSymptom: the write side of a custom symptom. The shelf in
# HealthVocabulary is closed; a descriptor the person types under "Something
# else" is kept as custom words. When the same words are used three times they
# are promoted into the shelf with a stable id, their own label, the broad kind
# they were filed under, and the places they were used, so they appear in the
# shelf and the Datalog recurrence like any other descriptor.
#
# This module owns the promotion record (`health/custom_symptoms` in settings)
# and the count. It does not rewrite an experience list: the caller has that
# list in hand and applies the returned id to its own rows, which keeps the
# window's whole-list write authoritative.
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;
use Mojo::JSON qw(decode_json encode_json);

my $PROMOTE_AT = 3;
my $MAX_CUSTOM = 120;
my $MAX_LABEL = 80;

# Lowercase, control characters out, every run of whitespace to one space,
# trimmed. This is the identity of a custom phrase: "Electric zaps" and
# "electric  zaps" count together.
sub health_symptom_custom_key {
	my ($text) = @_;
	return '' if !defined $text || ref $text;
	my $s = "$text";
	$s =~ s/[\x00-\x1f\x7f]+/ /g;
	$s = lc $s;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return substr($s, 0, $MAX_LABEL);
}

sub health_symptom_custom_slug {
	my ($text) = @_;
	my $s = health_symptom_custom_key($text);
	$s =~ s/[^a-z0-9]+/_/g;
	$s =~ s/^_+|_+$//g;
	$s = substr($s, 0, 32);
	$s =~ s/_+$//;
	return length $s ? $s : 'word';
}

sub _health_symptom_custom_read {
	my $raw = eval { &subs::setting_grabber({ app => 'health', setting => 'custom_symptoms' }) };
	my $list = (defined $raw && !ref $raw && length $raw) ? eval { decode_json($raw) } : [];
	$list = [] unless ref $list eq 'ARRAY';
	my @out = grep { ref $_ eq 'HASH' && length($_->{'key'} // '') } @{$list};
	return \@out;
}

sub _health_symptom_custom_write {
	my ($list) = @_;
	my @keep = @{ $list || [] };
	@keep = @keep[-$MAX_CUSTOM .. -1] if @keep > $MAX_CUSTOM;
	my $json = eval { encode_json(\@keep) };
	return 0 unless defined $json;
	return eval { &subs::setting_setter({ app => 'health', setting => 'custom_symptoms', value => $json }) } ? 1 : 0;
}

sub _health_symptom_custom_best_kind {
	my ($entry, $fallback) = @_;
	my $counts = (ref $entry eq 'HASH' && ref $entry->{'kinds'} eq 'HASH') ? $entry->{'kinds'} : {};
	my @kinds = sort { ($counts->{$b} // 0) <=> ($counts->{$a} // 0) || $a cmp $b } keys %{$counts};
	return $kinds[0] if @kinds;
	return defined $fallback && !ref $fallback && length $fallback ? $fallback : 'pain';
}

sub _health_symptom_custom_new_id {
	my ($entry, $list) = @_;
	my %taken = map { ($_->{'id'} // '') => 1 } @{ $list || [] };
	my $base = 'custom_' . health_symptom_custom_slug($entry->{'key'} // $entry->{'label'});
	my $id = $base;
	my $n = 1;
	while ($taken{$id} || (eval { &subs::health_symptom_meta($id) } ? 1 : 0)) {
		$n++;
		$id = $base . '_' . $n;
		last if $n > 50;
	}
	return $id;
}

# Note one use of a custom phrase. Returns the count and, once the third use
# arrives, the promoted descriptor. The caller applies the id to its own rows.
sub health_symptom_custom_note {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $key = health_symptom_custom_key($opts->{'custom'} // '');
	return { ok => 0, error => 'no words' } unless length $key;
	my $now = $opts->{'now'};
	$now = &subs::rightNow() unless defined $now && "$now" =~ /^\d+$/;
	my $kind = $opts->{'kind'} // '';
	$kind = '' unless ($_subs_provides->('health_kind_names')) && &subs::health_kind_names()->{$kind};
	$kind = 'pain' unless length $kind;
	my $zone = $opts->{'zone'} // '';
	$zone = '' if ref $zone;
	my $part = $opts->{'part'} // '';
	$part = '' if ref $part;

	my $list = _health_symptom_custom_read();
	my ($entry) = grep { ($_->{'key'} // '') eq $key } @{$list};
	if (!$entry) {
		$entry = {
			key => $key, label => substr($opts->{'custom'} // $key, 0, $MAX_LABEL),
			count => 0, first => 0 + $now,
			kinds => {}, zones => {}, parts => {}, aliases => [ $key ],
		};
		push @{$list}, $entry;
	}
	$entry->{'label'} = substr($opts->{'custom'}, 0, $MAX_LABEL)
		if !length($entry->{'label'} // '') && defined $opts->{'custom'};
	$entry->{'kinds'} = {} unless ref $entry->{'kinds'} eq 'HASH';
	$entry->{'zones'} = {} unless ref $entry->{'zones'} eq 'HASH';
	$entry->{'parts'} = {} unless ref $entry->{'parts'} eq 'HASH';
	$entry->{'kinds'}{$kind} = ($entry->{'kinds'}{$kind} // 0) + 1;
	my $changed = 0;
	if (length $zone && !$entry->{'zones'}{$zone}) { $entry->{'zones'}{$zone} = 1; $changed = 1; }
	if (length $part && !$entry->{'parts'}{$part}) { $entry->{'parts'}{$part} = 1; $changed = 1; }
	if (!length $zone && !length $part && !$entry->{'any'}) { $entry->{'any'} = 1; $changed = 1; }
	$entry->{'count'} = ($entry->{'count'} // 0) + 1;
	$entry->{'last'} = 0 + $now;

	my $promoted = 0;
	if (($entry->{'count'} // 0) >= $PROMOTE_AT && !length($entry->{'id'} // '')) {
		$entry->{'id'} = _health_symptom_custom_new_id($entry, $list);
		$entry->{'kind'} = _health_symptom_custom_best_kind($entry, $kind);
		$entry->{'label'} = $entry->{'label'} || $entry->{'key'};
		$entry->{'aliases'} = [ $entry->{'key'} ];
		$entry->{'promoted_at'} = 0 + $now;
		$promoted = 1;
	}
	_health_symptom_custom_write($list);
	eval { &subs::health_symptom_catalog_refresh() };
	return {
		ok => 1,
		key => $key,
		count => 0 + $entry->{'count'},
		promoted => $promoted ? 1 : 0,
		changed => $changed ? 1 : 0,
		($entry->{'id'} ? (id => $entry->{'id'}) : ()),
		($entry->{'kind'} ? (kind => $entry->{'kind'}) : ()),
		($entry->{'label'} ? (label => $entry->{'label'}) : ()),
	};
}

1;

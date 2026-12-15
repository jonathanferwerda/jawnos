package subs;

# The Guide's people answers: what the People panel shows - the People
# roster (name, relationship and the group chips a person wears), one
# person read whole (saved phone and email lines, birthday, groups,
# roles, till flags as booleans only, and appointment counts), the
# coming birthdays with a turning age when the year is saved, group
# counts and membership, the staff roles and who holds one, and when
# the person was last, first or next seen on their own appointment
# rows. Read-only and bounded.
#
# This does not duplicate the neighbours that own their spoken shapes:
# "who is X", "what's X's phone/birthday/age" and "how do I know X"
# stay with the person tool and voice_funnel_person_answer, and
# "when did I last see X" stays with the history tool and
# voice_funnel_history_answer. The people fast path declines those
# shapes; this answer still serves them when the model calls the tool.
# Health feelings and the relational board are not people-panel reads
# and never answer here. Till PINs and tags are reported only as set
# or not set: a hash is never read back. A person or group kept by
# another house is named without their kept members or contact lines.
#
# Reads use the same helpers the panel's routes use: people_index and
# people_chips for the roster and its groups, person_relationship_value
# and relationship_label for the relationship, contact_lines for the
# saved lines, saved_birthday_ms / birthday_directory and
# life_birthdays (the birthdays route's read) for birthdays,
# role_catalog and person_role_keys for roles, and the person's own
# appointment rows (the history answer's source) for seen counts.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use POSIX ();

sub _guide_people_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_people_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_people_norm {
	my ($v) = @_;
	my $s = lc(_guide_people_clean($v));
	$s =~ s/['\x{2019}]//g;
	$s =~ s/_/ /g;
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	return $s;
}

sub _guide_people_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/;
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my $text = eval { localtime(int($ms / 1000))->strftime('%b %d, %Y') };
	$restore->() if ref $restore eq 'CODE';
	return defined $text && length $text ? $text : 'an unknown time';
}

sub _guide_people_index {
	my $index = eval { &subs::people_index() };
	return ref $index eq 'HASH' ? $index : {};
}

# The roster the People panel's People tab shows: the construct
# persons the index knows (pos/mab = person), each enriched with their
# people-table row when the house keeps one, sorted by display name.
# A construct another house keeps (a house_uuid provenance) is not
# listed: its names are its own house's.
sub _guide_people_rows {
	my ($index) = @_;
	$index = _guide_people_index() unless ref $index eq 'HASH';
	my %person_app = map { $_ => 1 } @{ (ref $index->{'person_apps'} eq 'ARRAY') ? $index->{'person_apps'} : [] };
	my $apps = ref $index->{'apps'} eq 'HASH' ? $index->{'apps'} : {};
	my $people_rows = eval { &subs::db_raw("select * from people where status = 'active'") } || [];
	$people_rows = [] unless ref $people_rows eq 'ARRAY';
	# Pick one deterministic active people row per app: newest server_time,
	# then a row with a uuid and lexical identity. Duplicate people rows for
	# an app collapse here; distinct apps keep their own rows even when they
	# share a display name, so two "Testing" people stay two people.
	my @people_sorted = sort {
		my $act_a = (($a->{'status'} // 'active') eq 'active') ? 0 : 1;
		my $act_b = (($b->{'status'} // 'active') eq 'active') ? 0 : 1;
		$act_a <=> $act_b
			|| do {
				my ($ta, $tb) = ($a->{'server_time'} // '', $b->{'server_time'} // '');
				($ta =~ /^\d+(?:\.\d+)?$/ && $tb =~ /^\d+(?:\.\d+)?$/) ? ($tb <=> $ta) : ($tb cmp $ta);
			}
			|| (length($b->{'uuid'} // '') <=> length($a->{'uuid'} // ''))
			|| (($a->{'uuid'} // '') cmp ($b->{'uuid'} // ''))
			|| (($a->{'name'} // '') cmp ($b->{'name'} // ''))
			|| (($a->{'app'} // '') cmp ($b->{'app'} // ''))
			|| (($a->{'status'} // '') cmp ($b->{'status'} // ''))
			|| (($a->{'created'} // '') cmp ($b->{'created'} // ''))
	} grep { ref $_ eq 'HASH' } @{$people_rows};
	my %by_app;
	foreach my $row (@people_sorted) {
		my $app = $row->{'app'};
		next unless defined $app && length $app;
		next if exists $by_app{$app};
		$by_app{$app} = $row;
	}
	my @out;
	my %seen_uuid;
	foreach my $app (sort keys %person_app) {
		my $entry = $apps->{$app} || {};
		next if length($entry->{'house_uuid'} // '');
		my $row = $by_app{$app} || {};
		my $name = _guide_people_clean($row->{'name'});
		if (!length $name) {
			my $formatted = eval { &subs::format_name($app) };
			$name = (defined $formatted && length $formatted) ? $formatted : $app;
		}
		my $rel = eval { &subs::person_relationship_value($app) } || '';
		$rel = '' unless defined $rel && !ref $rel;
		my $uuid = _guide_people_clean($row->{'uuid'});
		next if length $uuid && $seen_uuid{$uuid}++;
		my $role_keys = length $uuid ? (eval { &subs::person_role_keys($uuid) } || []) : [];
		$role_keys = [] unless ref $role_keys eq 'ARRAY';
		push @out, {
			app => $app,
			name => $name,
			uuid => $uuid,
			relationship => $rel,
			chips => (eval { &subs::people_chips($index, $app) } || []),
			role_keys => [@{$role_keys}],
			pin_set => length($row->{'pin_hash'} // '') ? 1 : 0,
			tag_set => length($row->{'till_token_hash'} // '') ? 1 : 0,
		};
	}
	@out = sort { lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'app'} cmp $b->{'app'} } @out;
	return \@out;
}

sub _guide_people_find_rows {
	my ($rows, $want) = @_;
	my $want_norm = _guide_people_norm($want);
	return () unless length $want_norm;
	# Nickname/diminutive variants are compared in addition to the literal
	# normalized form, so "Jimmy Eastman" reaches "Jim Eastman". The Guide
	# helper may be absent in an isolated unit test, so the call is guarded.
	my @want_variants;
	{
		my $v = eval { &subs::guide_name_variants($want) };
		$v = [ $v ] if defined $v && !ref $v;
		$v = [] unless ref $v eq 'ARRAY';
		my %seen;
		foreach my $item (@{$v}) {
			next unless defined $item && !ref $item && length $item;
			push @want_variants, $item unless $seen{$item}++;
		}
	}
	my (@literal, @variant);
	foreach my $entry (@{$rows || []}) {
		next unless ref $entry eq 'HASH';
		my @keys;
		push @keys, $entry->{'name'} if defined $entry->{'name'};
		push @keys, $entry->{'app'} if defined $entry->{'app'};
		my $formatted = eval { &subs::format_name($entry->{'app'} // '') };
		push @keys, $formatted if defined $formatted && !ref $formatted;
		my ($is_literal, $is_variant) = (0, 0);
		foreach my $key (@keys) {
			next unless defined $key && !ref $key && length $key;
			if (_guide_people_norm($key) eq $want_norm) {
				$is_literal = 1;
				last;
			}
			next unless @want_variants;
			my $kv = eval { &subs::guide_name_variants($key) };
			$kv = [ $kv ] if defined $kv && !ref $kv;
			$kv = [] unless ref $kv eq 'ARRAY';
			foreach my $item (@{$kv}) {
				next unless defined $item && !ref $item && length $item;
				if (grep { $_ eq $item } @want_variants) {
					$is_variant = 1;
					last;
				}
			}
			last if $is_variant;
		}
		if ($is_literal) {
			push @literal, $entry;
		}
		elsif ($is_variant) {
			push @variant, $entry;
		}
	}
	return @literal ? @literal : @variant;
}

# The one roster entry a name settles on, or undef when it settles on
# none or several. The people intent plan stages a relationship only
# through this, so a guessed person is never written.
sub _guide_people_find_one {
	my ($name) = @_;
	my $rows = _guide_people_rows();
	my @hits = _guide_people_find_rows($rows, $name);
	return undef unless @hits == 1;
	return $hits[0];
}

sub _guide_people_entry_text {
	my ($entry) = @_;
	my @parts;
	my $rel = lc(_guide_people_clean($entry->{'relationship'}));
	push @parts, $rel if length $rel;
	foreach my $chip (@{ (ref $entry->{'chips'} eq 'ARRAY') ? $entry->{'chips'} : [] }) {
		next unless ref $chip eq 'HASH';
		my $label = _guide_people_clean($chip->{'sing'} || $chip->{'construct'});
		$label = ucfirst $label if length $label;
		my $cname = _guide_people_clean($chip->{'name'});
		next unless length $cname;
		push @parts, length $label ? ($label . ': ' . $cname) : $cname;
	}
	my $text = _guide_people_clean($entry->{'name'});
	$text .= ' (' . join('; ', @parts) . ')' if @parts;
	return $text;
}

sub _guide_people_join {
	my (@items) = @_;
	@items = grep { defined $_ && length $_ } @items;
	return '' unless @items;
	return $items[0] if @items == 1;
	return join('; ', @items[0 .. $#items - 1]) . ' and ' . $items[-1] if @items == 2;
	return join('; ', @items);
}

sub _guide_people_contact_lines {
	my ($entry) = @_;
	my @sentences;
	foreach my $kind (qw(phone email)) {
		my $lines = eval { &subs::contact_lines($kind, $entry->{'app'}) } || {};
		my $list = (ref $lines eq 'HASH' && ref $lines->{ $entry->{'app'} } eq 'ARRAY') ? $lines->{ $entry->{'app'} } : [];
		my @spoken;
		foreach my $line (@{$list}) {
			next unless ref $line eq 'HASH' && length(_guide_people_clean($line->{'value'}));
			my $label = eval { &subs::contact_line_label($line) };
			$label = _guide_people_clean($line->{'value'}) unless defined $label && length $label;
			push @spoken, $label;
		}
		next unless @spoken;
		if (@spoken == 1) {
			push @sentences, ucfirst($kind) . ' ' . $spoken[0] . '.';
		}
		else {
			my $plural = $kind eq 'phone' ? 'Phones' : 'Emails';
			push @sentences, $plural . ': ' . join('; ', @spoken) . '.';
		}
	}
	return @sentences;
}

sub _guide_people_birthday_raw {
	my ($entry) = @_;
	my $own = eval { &subs::setting_grabber({ app => $entry->{'app'}, setting => 'birthday' }) };
	return _guide_people_clean($own) if defined $own && "$own" =~ /\S/;
	my $dir = eval { &subs::birthday_directory() } || {};
	return '' unless ref $dir eq 'HASH';
	foreach my $key (_guide_people_norm($entry->{'app'}), _guide_people_norm($entry->{'name'})) {
		return _guide_people_clean($dir->{$key}) if length $key && defined $dir->{$key} && length "$dir->{$key}";
	}
	foreach my $key (keys %{$dir}) {
		if (_guide_people_norm($key) eq _guide_people_norm($entry->{'app'}) || _guide_people_norm($key) eq _guide_people_norm($entry->{'name'})) {
			return _guide_people_clean($dir->{$key});
		}
	}
	return '';
}

# The year a written birthday names, or undef when it names none.
sub _guide_people_birthday_year {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	if ($text =~ /(?:^|[^\d-])(-?\d{1,4})-(\d{1,2})-(\d{1,2})(?![\d-])/) { return $1 + 0; }
	if ($text =~ /\b\d{1,2}\/\d{1,2}\/(\d{2,4})\b/) {
		my $y = $1 + 0;
		return $y < 100 ? ($y < 69 ? 2000 + $y : 1900 + $y) : $y;
	}
	if ($text =~ /\b(\d{4})\b/) { return $1 + 0; }
	return undef;
}

# The next anniversary of one person's saved birthday, read the way
# the birthdays route reads them (life_birthdays over a full window),
# with the turning age when the saved text carries a year.
sub _guide_people_next_birthday {
	my ($entry, $now) = @_;
	$now = _guide_people_num($now);
	$now = (eval { &subs::rightNow() }) unless defined $now;
	my $raw = _guide_people_birthday_raw($entry);
	my $year = _guide_people_birthday_year($raw);
	my $turning;
	my $result = eval { &subs::life_birthdays(366, $now) };
	if (ref $result eq 'HASH' && $result->{'ok'} && ref $result->{'rows'} eq 'ARRAY') {
		my @want = grep { length $_ } (
			_guide_people_norm($entry->{'name'}),
			_guide_people_norm($entry->{'app'}),
			_guide_people_norm(eval { &subs::format_name($entry->{'app'} // '') }),
		);
		foreach my $row (@{ $result->{'rows'} }) {
			next unless ref $row eq 'HASH' && grep { $_ eq _guide_people_norm($row->{'name'}) } @want;
			if (defined $year && defined $row->{'when'}) {
				my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
				my @lt = localtime(int($row->{'when'} / 1000));
				my $age = (($lt[5] + 1900) - $year);
				$restore->() if ref $restore eq 'CODE';
				$turning = $age if $age >= 0 && $age <= 150;
			}
			return {
				when => $row->{'when'},
				days => $row->{'days'},
				date => _guide_people_clean($row->{'date'}),
				turning => $turning,
			};
		}
	}
	my $ms = eval { &subs::saved_birthday_ms($entry->{'app'}) };
	$ms = eval { &subs::saved_birthday_ms($entry->{'name'}) } unless defined $ms && "$ms" =~ /^-?\d+$/;
	return undef unless defined $ms && "$ms" =~ /^-?\d+$/;
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my @b = localtime(int($ms / 1000));
	my @n = localtime(int($now / 1000));
	my $candidate = eval { POSIX::mktime(0, 0, 0, $b[3], $b[4], $n[5]) };
	if (defined $candidate) {
		my $today = eval { POSIX::mktime(0, 0, 0, $n[3], $n[4], $n[5]) };
		if (defined $today && $candidate * 1000 < $today * 1000) {
			$candidate = eval { POSIX::mktime(0, 0, 0, $b[3], $b[4], $n[5] + 1) };
		}
	}
	my ($date, $days);
	if (defined $candidate) {
		$candidate *= 1000;
		$date = localtime(int($candidate / 1000))->strftime('%A, %B %d');
		my $today_ms = eval { POSIX::mktime(0, 0, 0, $n[3], $n[4], $n[5]) };
		$days = defined $today_ms ? int(($candidate - $today_ms * 1000) / 86400000) : undef;
		if (defined $year) {
			my $age = (localtime(int($candidate / 1000))->[5] + 1900) - $year;
			$turning = $age if $age >= 0 && $age <= 150;
		}
	}
	$restore->() if ref $restore eq 'CODE';
	$date = localtime(int($ms / 1000))->strftime('%B %d') unless defined $date && length $date;
	return { when => $candidate, days => $days, date => _guide_people_clean($date), turning => $turning };
}

sub _guide_people_birthday_sentence {
	my ($entry, $now, $with_name) = @_;
	my $next = _guide_people_next_birthday($entry, $now);
	return undef unless $next && length($next->{'date'} // '');
	my $who = _guide_people_clean($entry->{'name'});
	my $head = $with_name ? ($who . "'s birthday is on " . $next->{'date'}) : ('Birthday on ' . $next->{'date'});
	my $tail = '';
	if (defined $next->{'days'}) {
		$tail = $next->{'days'} == 0 ? ', today'
			: $next->{'days'} == 1 ? ', tomorrow'
			: ', in ' . $next->{'days'} . ' days';
	}
	$tail .= ', turning ' . $next->{'turning'} if defined $next->{'turning'};
	return $head . $tail . '.';
}

sub _guide_people_appointments {
	my ($entry) = @_;
	my $rows = eval {
		&subs::db_raw('select uuid, type, timestamp, duration, notes from appointments where app = ? order by cast(timestamp as integer) asc', $entry->{'app'});
	} || [];
	return [] unless ref $rows eq 'ARRAY';
	my @out;
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH' && defined $row->{'timestamp'} && "$row->{'timestamp'}" =~ /^-?\d+$/;
		push @out, { %{$row}, ts => 0 + $row->{'timestamp'} };
	}
	return \@out;
}

sub _guide_people_appointment_counts {
	my ($apps) = @_;
	my %counts;
	return \%counts unless ref $apps eq 'ARRAY' && @{$apps};
	my $marks = join(', ', ('?') x scalar @{$apps});
	my $rows = eval {
		&subs::db_raw("select app, count(*) as n from appointments where app in ($marks) group by app", @{$apps});
	} || [];
	return \%counts unless ref $rows eq 'ARRAY';
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH' && length($row->{'app'} // '');
		my $n = _guide_people_num($row->{'n'});
		$counts{ $row->{'app'} } = int($n) if defined $n;
	}
	return \%counts;
}

sub _guide_people_groups {
	my ($index) = @_;
	$index = _guide_people_index() unless ref $index eq 'HASH';
	my $constructs = ref $index->{'constructs'} eq 'ARRAY' ? $index->{'constructs'} : [];
	my @out;
	foreach my $construct (@{$constructs}) {
		next unless ref $construct eq 'HASH' && length($construct->{'name'} // '');
		push @out, {
			name => $construct->{'name'},
			sing => _guide_people_clean($construct->{'sing'}),
			rows => (ref $construct->{'rows'} eq 'ARRAY' ? $construct->{'rows'} : []),
		};
	}
	return \@out;
}

sub _guide_people_chips_for {
	my ($entry, $group) = @_;
	my @chips = @{ (ref $entry->{'chips'} eq 'ARRAY') ? $entry->{'chips'} : [] };
	return \@chips unless defined $group && length _guide_people_norm($group);
	my $want = _guide_people_norm($group);
	my @out = grep {
		ref $_ eq 'HASH'
			&& (_guide_people_norm($_->{'construct'}) eq $want
				|| _guide_people_norm($_->{'sing'}) eq $want
				|| _guide_people_norm($_->{'name'}) eq $want)
	} @chips;
	return \@out;
}

sub _guide_people_role_catalog {
	my $catalog = eval { &subs::role_catalog() } || [];
	return [] unless ref $catalog eq 'ARRAY';
	my @out = grep { ref $_ eq 'HASH' && length(_guide_people_clean($_->{'name'})) } @{$catalog};
	@out = sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @out;
	return \@out;
}

sub _guide_people_role_find {
	my ($catalog, $want) = @_;
	$want = _guide_people_norm($want);
	return undef unless length $want;
	foreach my $role (@{$catalog || []}) {
		return $role if _guide_people_norm($role->{'name'}) eq $want;
	}
	my @hits = grep { index(_guide_people_norm($_->{'name'}), $want) >= 0 } @{$catalog || []};
	return @hits == 1 ? $hits[0] : undef;
}

sub _guide_people_days_from_period {
	my ($period, $days) = @_;
	my $n = _guide_people_num($days);
	$n = int($n) if defined $n;
	my $p = _guide_people_norm($period);
	$p =~ s/\s+/ /g;
	if ($p eq 'today') { $n = 1; }
	elsif ($p eq 'tomorrow') { $n = 2; }
	elsif ($p =~ /^(?:this week|week|next week)$/) { $n = 7; }
	elsif ($p =~ /^(?:this month|month|next month)$/) { $n = 31; }
	elsif ($p =~ /^(?:this year|year)$/) { $n = 366; }
	elsif ($p =~ /^next (\d+) days$/) { $n = $1 + 0; }
	elsif ($p =~ /^(\d+) days$/) { $n = $1 + 0; }
	$n = 30 unless defined $n && $n >= 1;
	$n = 366 if $n > 366;
	return $n;
}

# Answer one people question. $args: mode (list, person, birthdays,
# counts, groups, group, roles, role, seen), name/q/search/person
# (who), group (a construct category or one construct), relationship,
# days/period, which (last, first, next, count), app/uuid, count,
# timestamp. Returns {ok, speech} or {ok => 0, error}.
sub guide_people_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_people_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'list' if $mode =~ /^(?:roster|people|all|everyone)$/;
	$mode = 'list' if $mode eq 'search';
	$mode = 'person' if $mode =~ /^(?:one|detail|full|card)$/;
	$mode = 'birthdays' if $mode eq 'birthday' || $mode eq 'upcoming_birthdays';
	$mode = 'counts' if $mode =~ /^(?:count|summary|status)$/;
	$mode = 'groups' if $mode =~ /^(?:constructs|categories)$/;
	$mode = 'group' if $mode eq 'members';
	$mode = 'seen' if $mode =~ /^(?:visits|appointments)$/;
	$mode = 'list' unless length $mode;
	# A construct category named as the mode ("clubs") is a group read.
	my $index = _guide_people_index();
	my $groups = _guide_people_groups($index);
	if ($mode !~ /^(?:list|person|birthdays|counts|groups|group|roles|role|seen)$/) {
		my ($hit) = grep { _guide_people_norm($_->{'name'}) eq _guide_people_norm($mode) || _guide_people_norm($_->{'sing'}) eq _guide_people_norm($mode) } @{$groups};
		if ($hit) {
			$args = { %{$args}, group => $hit->{'name'} };
			$mode = 'group';
		}
	}
	my %known = map { $_ => 1 } qw(list person birthdays counts groups group roles role seen);
	return { ok => 0, error => 'I could not read that people question.' } unless $known{$mode};

	my $count = _guide_people_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $now = _guide_people_num($args->{'timestamp'});
	$now = (eval { &subs::rightNow() }) unless defined $now;

	my $who = _guide_people_clean($args->{'name'});
	$who = _guide_people_clean($args->{'q'}) unless length $who;
	$who = _guide_people_clean($args->{'search'}) unless length $who;
	$who = _guide_people_clean($args->{'person'}) unless length $who;
	$who = _guide_people_clean($args->{'query'}) unless length $who;

	my $rows = _guide_people_rows($index);

	my $resolve_person = sub {
		my ($want) = @_;
		$want = _guide_people_clean($want);
		my $uuid = _guide_people_clean($args->{'uuid'});
		if (length $uuid) {
			my ($hit) = grep { ($_->{'uuid'} // '') eq $uuid } @{$rows};
			return ($hit, ()) if $hit;
			return (undef, 'none');
		}
		my $app = _guide_people_clean($args->{'app'});
		if (!length $want && length $app) {
			my ($hit) = grep { ($_->{'app'} // '') eq $app } @{$rows};
			return ($hit, ()) if $hit;
			return (undef, 'none');
		}
		return (undef, 'unnamed') unless length $want;
		my @hits = _guide_people_find_rows($rows, $want);
		return ($hits[0], ()) if @hits == 1;
		return (undef, @hits ? 'ambiguous' : 'none');
	};

	if ($mode eq 'list') {
		my $search = _guide_people_clean($args->{'search'});
		$search = _guide_people_clean($args->{'q'}) unless length $search;
		$search = $who if !length $search && ($args->{'mode'} // '') =~ /search/i;
		my $group = _guide_people_clean($args->{'group'});
		$group = _guide_people_clean($args->{'category'}) unless length $group;
		my $rel = _guide_people_clean($args->{'relationship'});
		my @hits = @{$rows};
		if (length $search) {
			my $want = _guide_people_norm($search);
			@hits = grep {
				my $e = $_;
				index(_guide_people_norm($e->{'name'}), $want) >= 0
					|| index(_guide_people_norm($e->{'app'}), $want) >= 0
					|| _guide_people_norm($e->{'relationship'}) eq $want
					|| grep { index(_guide_people_norm($_->{'name'}), $want) >= 0 } @{ $e->{'chips'} || [] }
			} @hits;
		}
		if (length $group) {
			@hits = grep { scalar @{ _guide_people_chips_for($_, $group) } } @hits;
		}
		if (length $rel) {
			my $want = _guide_people_norm($rel);
			@hits = grep {
				my $label = eval { &subs::relationship_label($_->{'relationship'}) };
				_guide_people_norm($_->{'relationship'}) eq $want
					|| _guide_people_norm($label) eq $want
			} @hits;
		}
		unless (@hits) {
			return { ok => 1, speech => 'No people are in the People list yet.' } unless @{$rows};
			if (length $search) {
				return { ok => 1, speech => 'No people match ' . $search . ' in the People list.' };
			}
			my @what;
			push @what, $group if length $group;
			push @what, $rel if length $rel;
			return { ok => 1, speech => 'No people match ' . join(' and ', @what) . ' in the People list.' };
		}
		my $label = 'People';
		if (length $search) {
			$label = scalar(@hits) . ' match' . (@hits == 1 ? '' : 'es') . ' for ' . $search;
			my @spoken = map { _guide_people_entry_text($_) } @hits[0 .. (@hits < $count ? $#hits : $count - 1)];
			my $speech = $label . ': ' . join('; ', @spoken);
			$speech .= '; and ' . (@hits - $count) . ' more' if @hits > $count;
			return { ok => 1, speech => $speech . '.' };
		}
		$label .= ' in ' . $group if length $group;
		$label .= ' who are ' . lc($rel) if length $rel;
		my @spoken = map { _guide_people_entry_text($_) } @hits[0 .. (@hits < $count ? $#hits : $count - 1)];
		my $speech = $label . ' (' . scalar(@hits) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@hits - $count) . ' more' if @hits > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'person') {
		my ($entry, $how) = $resolve_person->($who);
		return { ok => 1, speech => 'Which person did you mean?' } if ($how // '') eq 'unnamed';
		if (($how // '') eq 'ambiguous') {
			my @hits = _guide_people_find_rows($rows, $who);
			my @names = map { _guide_people_clean($_->{'name'}) } @hits;
			return { ok => 1, speech => '"' . $who . '" could be ' . _guide_people_join(@names) . '. Which one did you mean?' };
		}
		unless ($entry) {
			my $named = length $who ? $who : 'that person';
			return { ok => 1, speech => 'No person called ' . $named . ' is in the People list.' };
		}
		my @sentences;
		my $rel = _guide_people_clean($entry->{'relationship'});
		if ($rel eq 'self') {
			push @sentences, $entry->{'name'} . ' is you.';
		}
		elsif (length $rel) {
			my $word = lc(_guide_people_clean(eval { &subs::relationship_label($rel) } || $rel));
			my $article = $word =~ /^[aeiou]/ ? 'an' : 'a';
			push @sentences, $entry->{'name'} . ' is ' . $article . ' ' . $word . '.';
		}
		else {
			push @sentences, $entry->{'name'} . ' is in the People list.';
		}
		push @sentences, _guide_people_contact_lines($entry);
		my $birthday = _guide_people_birthday_sentence($entry, $now, 1);
		push @sentences, $birthday if defined $birthday;
		my @chip_text;
		foreach my $chip (@{ (ref $entry->{'chips'} eq 'ARRAY') ? $entry->{'chips'} : [] }) {
			next unless ref $chip eq 'HASH' && length _guide_people_clean($chip->{'name'});
			my $sing = _guide_people_clean($chip->{'sing'});
			push @chip_text, _guide_people_clean($chip->{'name'}) . (length $sing ? ' (' . $sing . ')' : '');
		}
		push @sentences, 'Groups: ' . join('; ', @chip_text) . '.' if @chip_text;
		my $catalog = _guide_people_role_catalog();
		my %role_by_uuid = map { ($_->{'uuid'} // '') => $_ } @{$catalog};
		my @role_text;
		foreach my $key (@{ (ref $entry->{'role_keys'} eq 'ARRAY') ? $entry->{'role_keys'} : [] }) {
			my $role = $role_by_uuid{$key};
			next unless $role;
			my $text = _guide_people_clean($role->{'name'});
			$text .= ' (' . _guide_people_clean($role->{'department'}) . ')' if length _guide_people_clean($role->{'department'});
			push @role_text, $text;
		}
		push @sentences, 'Roles: ' . join('; ', @role_text) . '.' if @role_text;
		push @sentences, 'A till PIN is set.' if $entry->{'pin_set'};
		push @sentences, 'A till tag is set.' if $entry->{'tag_set'};
		my $appts = _guide_people_appointments($entry);
		if (@{$appts}) {
			my $with_notes = scalar grep { length _guide_people_clean($_->{'notes'}) } @{$appts};
			my $text = 'Appointments with ' . $entry->{'name'} . ': ' . scalar(@{$appts})
				. ', ' . $with_notes . ' with notes.';
			push @sentences, $text;
		}
		else {
			push @sentences, 'No appointments are recorded with ' . $entry->{'name'} . '.';
		}
		return { ok => 1, speech => join(' ', @sentences) };
	}

	if ($mode eq 'seen') {
		my ($entry, $how) = $resolve_person->($who);
		return { ok => 1, speech => 'Which person did you mean?' } if ($how // '') eq 'unnamed';
		unless ($entry) {
			my $named = length $who ? $who : 'that person';
			return { ok => 1, speech => 'No person called ' . $named . ' is in the People list.' };
		}
		my $which = lc _guide_people_clean($args->{'which'});
		$which = 'last' if $which =~ /^(?:last_seen|latest|recent)$/;
		$which = 'count' if $which =~ /^(?:times|how_many)$/;
		$which = 'last' unless $which =~ /^(?:last|first|next|count)$/;
		my $appts = _guide_people_appointments($entry);
		my @set = grep { lc($_->{'type'} // '') =~ /^(?:start|stop)$/ } @{$appts};
		@set = @{$appts} unless @set;
		if ($which eq 'count') {
			my $n = scalar @set;
			return { ok => 1, speech => 'You have seen ' . $entry->{'name'} . ' ' . $n . ($n == 1 ? ' time.' : ' times.') };
		}
		if ($which eq 'next') {
			my ($next) = grep { $_->{'ts'} > $now } @set;
			return { ok => 1, speech => 'You have no next appointment with ' . $entry->{'name'} . '.' } unless $next;
			return { ok => 1, speech => 'You next see ' . $entry->{'name'} . ' on ' . _guide_people_when($next->{'ts'}) . '.' };
		}
		if ($which eq 'first') {
			my $first = $set[0];
			return { ok => 1, speech => 'No appointment with ' . $entry->{'name'} . ' is recorded.' } unless $first;
			return { ok => 1, speech => 'You first saw ' . $entry->{'name'} . ' on ' . _guide_people_when($first->{'ts'}) . '.' };
		}
		my @past = grep { $_->{'ts'} <= $now } @set;
		my $last = $past[-1];
		return { ok => 1, speech => 'No past appointment with ' . $entry->{'name'} . ' is recorded.' } unless $last;
		return { ok => 1, speech => 'You last saw ' . $entry->{'name'} . ' on ' . _guide_people_when($last->{'ts'}) . '.' };
	}

	if ($mode eq 'birthdays') {
		if (length $who || length _guide_people_clean($args->{'uuid'}) || length _guide_people_clean($args->{'app'})) {
			my ($entry, $how) = $resolve_person->($who);
			return { ok => 1, speech => 'Which person did you mean?' } if ($how // '') eq 'unnamed';
			unless ($entry) {
				my $named = length $who ? $who : 'that person';
				return { ok => 1, speech => 'No person called ' . $named . ' is in the People list.' };
			}
			my $sentence = _guide_people_birthday_sentence($entry, $now, 1);
			return { ok => 1, speech => $sentence } if defined $sentence;
			return { ok => 1, speech => 'No birthday is recorded for ' . $entry->{'name'} . '.' };
		}
		my $days = _guide_people_days_from_period($args->{'period'}, $args->{'days'});
		my $result = eval { &subs::life_birthdays($days, $now) };
		return { ok => 1, speech => 'I do not have any birthdays saved.' }
			unless ref $result eq 'HASH' && defined $result->{'ok'} && $result->{'ok'};
		my $brows = ref $result->{'rows'} eq 'ARRAY' ? $result->{'rows'} : [];
		unless (@{$brows}) {
			return { ok => 1, speech => 'No birthdays are coming up.' };
		}
		my $directory = eval { &subs::birthday_directory() } || {};
		$directory = {} unless ref $directory eq 'HASH';
		my @spoken;
		foreach my $row (@{$brows}[0 .. (@{$brows} < $count ? $#{$brows} : $count - 1)]) {
			next unless ref $row eq 'HASH';
			my $text = _guide_people_clean($row->{'name'}) . ' on ' . _guide_people_clean($row->{'date'});
			if (defined $row->{'days'}) {
				$text .= $row->{'days'} == 0 ? ' (today)' : $row->{'days'} == 1 ? ' (tomorrow)' : ' (in ' . $row->{'days'} . ' days)';
			}
			my $raw = $directory->{ _guide_people_norm($row->{'name'}) };
			if (!defined $raw) {
				foreach my $key (keys %{$directory}) {
					if (_guide_people_norm($key) eq _guide_people_norm($row->{'name'})) { $raw = $directory->{$key}; last; }
				}
			}
			my $year = _guide_people_birthday_year($raw);
			if (defined $year && defined $row->{'when'}) {
				my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
				my @lt = localtime(int($row->{'when'} / 1000));
				my $age = ($lt[5] + 1900) - $year;
				$restore->() if ref $restore eq 'CODE';
				$text .= ', turning ' . $age if $age >= 0 && $age <= 150;
			}
			push @spoken, $text;
		}
		my $window = $days == 1 ? 'today' : 'in the next ' . $days . ' days';
		my $speech = 'Upcoming birthdays ' . $window . ' (' . scalar(@{$brows}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$brows} - $count) . ' more' if @{$brows} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'groups') {
		my @with_rows = grep { scalar @{ $_->{'rows'} } } @{$groups};
		return { ok => 1, speech => 'No groups are listed yet.' } unless @with_rows;
		my @spoken = map {
			my $n = scalar @{ $_->{'rows'} };
			ucfirst(_guide_people_clean($_->{'name'})) . ' (' . $n . '): ' . join(', ', map { _guide_people_clean($_->{'name'}) } @{ $_->{'rows'} })
		} @with_rows;
		return { ok => 1, speech => 'Groups: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'group') {
		my $group = _guide_people_clean($args->{'group'});
		$group = _guide_people_clean($args->{'category'}) unless length $group;
		$group = _guide_people_clean($args->{'kind'}) unless length $group;
		my $name = _guide_people_clean($args->{'name'});
		$name = _guide_people_clean($args->{'q'}) unless length $name;
		$name = _guide_people_clean($args->{'search'}) unless length $name;
		$name = _guide_people_clean($args->{'app'}) unless length $name;
		my $row_text = sub {
			my ($construct, $row) = @_;
			my $sing = length _guide_people_clean($construct->{'sing'}) ? _guide_people_clean($construct->{'sing'}) : 'group';
			my $rname = _guide_people_clean($row->{'name'});
			if ($row->{'foreign'}) {
				return $rname . ' (' . $sing . '): their members are kept by their house.';
			}
			my $members = ref $row->{'members'} eq 'ARRAY' ? $row->{'members'} : [];
			my $n = _guide_people_num($row->{'member_count'});
			$n = scalar @{$members} unless defined $n;
			my @names = map { _guide_people_clean($_->{'name'}) } @{$members};
			my $text = $rname . ' (' . $sing . '; ' . int($n) . ($n == 1 ? ' member' : ' members') . ')';
			$text .= ': ' . join(', ', @names) if @names;
			return $text . '.';
		};
		# One named construct, in any category.
		if (length $name && !length $group) {
			my $want = _guide_people_norm($name);
			my @hits;
			foreach my $construct (@{$groups}) {
				foreach my $row (@{ $construct->{'rows'} }) {
					next unless ref $row eq 'HASH';
					push @hits, [$construct, $row] if _guide_people_norm($row->{'name'}) eq $want;
				}
			}
			if (@hits == 1) {
				return { ok => 1, speech => $row_text->($hits[0]->[0], $hits[0]->[1]) };
			}
			if (!@hits) {
				foreach my $construct (@{$groups}) {
					foreach my $row (@{ $construct->{'rows'} }) {
						next unless ref $row eq 'HASH';
						push @hits, [$construct, $row] if index(_guide_people_norm($row->{'name'}), $want) >= 0;
					}
				}
				return { ok => 1, speech => $row_text->($hits[0]->[0], $hits[0]->[1]) } if @hits == 1;
			}
			# Not a construct: a person whose groups were asked for.
			my @people_hits = _guide_people_find_rows($rows, $name);
			if (@people_hits == 1) {
				my $entry = $people_hits[0];
				my @chips = @{ (ref $entry->{'chips'} eq 'ARRAY') ? $entry->{'chips'} : [] };
				return { ok => 1, speech => $entry->{'name'} . ' is not in any group.' } unless @chips;
				my @spoken = map { _guide_people_clean($_->{'name'}) . ' (' . _guide_people_clean($_->{'sing'}) . ')' } @chips;
				return { ok => 1, speech => $entry->{'name'} . "'s groups: " . join('; ', @spoken) . '.' };
			}
			return { ok => 1, speech => 'No group called ' . $name . ' is listed.' };
		}
		if (!length $group) {
			return { ok => 1, speech => 'Which group did you mean - clubs, teams, projects, communities, institutions, governments, corporations, places, vendors or events?' };
		}
		my ($construct) = grep {
			_guide_people_norm($_->{'name'}) eq _guide_people_norm($group)
				|| _guide_people_norm($_->{'sing'}) eq _guide_people_norm($group)
		} @{$groups};
		unless ($construct) {
			return { ok => 1, speech => 'No group called ' . $group . ' is listed.' };
		}
		my $plural = _guide_people_clean($construct->{'name'});
		my $sing = _guide_people_clean($construct->{'sing'});
		if (length $name) {
			# A person in this category, or one construct in it by name.
			my @people_hits = _guide_people_find_rows($rows, $name);
			if (length _guide_people_clean($args->{'app'})) {
				my ($by_app) = grep { ($_->{'app'} // '') eq _guide_people_clean($args->{'app'}) } @{$rows};
				@people_hits = ($by_app) if $by_app;
			}
			if (@people_hits == 1) {
				my $entry = $people_hits[0];
				my $chips = _guide_people_chips_for($entry, $plural);
				unless (@{$chips}) {
					$chips = _guide_people_chips_for($entry, $sing);
				}
				if (@{$chips}) {
					my @spoken = map { _guide_people_clean($_->{'name'}) } @{$chips};
					return { ok => 1, speech => $entry->{'name'} . ' is in ' . _guide_people_join(@spoken) . ' (' . $sing . ').' };
				}
				return { ok => 1, speech => $entry->{'name'} . ' is not in any ' . $sing . '.' };
			}
			my $want = _guide_people_norm($name);
			my @c_hits = grep { ref $_ eq 'HASH' && _guide_people_norm($_->{'name'}) eq $want } @{ $construct->{'rows'} };
			if (@c_hits == 1) {
				return { ok => 1, speech => $row_text->($construct, $c_hits[0]) };
			}
			return { ok => 1, speech => 'No ' . $sing . ' called ' . $name . ' is listed.' };
		}
		my $cat_rows = $construct->{'rows'};
		unless (@{$cat_rows}) {
			return { ok => 1, speech => 'No ' . $plural . ' are listed yet.' };
		}
		my @spoken = map { my $t = $row_text->($construct, $_); $t =~ s/\.\z//; $t } @{$cat_rows}[0 .. (@{$cat_rows} < $count ? $#{$cat_rows} : $count - 1)];
		my $speech = ucfirst($plural) . ' (' . scalar(@{$cat_rows}) . '): ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$cat_rows} - $count) . ' more' if @{$cat_rows} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'roles' || $mode eq 'role') {
		my $catalog = _guide_people_role_catalog();
		if ($mode eq 'roles') {
			return { ok => 1, speech => 'No staff roles are listed yet.' } unless @{$catalog};
			my @spoken;
			foreach my $role (@{$catalog}[0 .. (@{$catalog} < $count ? $#{$catalog} : $count - 1)]) {
				my $text = _guide_people_clean($role->{'name'});
				my @bits;
				push @bits, _guide_people_clean($role->{'department'}) if length _guide_people_clean($role->{'department'});
				my $perms = ref $role->{'permissions'} eq 'ARRAY' ? $role->{'permissions'} : [];
				push @bits, 'surfaces: ' . join(', ', @{$perms}) if @{$perms};
				$text .= ' (' . join('; ', @bits) . ')' if @bits;
				push @spoken, $text;
			}
			my $speech = 'Staff roles (' . scalar(@{$catalog}) . '): ' . join('; ', @spoken);
			$speech .= '; and ' . (@{$catalog} - $count) . ' more' if @{$catalog} > $count;
			return { ok => 1, speech => $speech . '.' };
		}
		my $want = _guide_people_clean($args->{'name'});
		$want = _guide_people_clean($args->{'q'}) unless length $want;
		$want = $who unless length $want;
		return { ok => 1, speech => 'Which role did you mean?' } unless length $want;
		my $role = _guide_people_role_find($catalog, $want);
		unless ($role) {
			return { ok => 1, speech => 'No role called ' . $want . ' is listed.' };
		}
		my @sentences;
		my $head = _guide_people_clean($role->{'name'});
		$head .= ' (' . _guide_people_clean($role->{'department'}) . ')' if length _guide_people_clean($role->{'department'});
		my $perms = ref $role->{'permissions'} eq 'ARRAY' ? $role->{'permissions'} : [];
		$head .= ': surfaces ' . join(', ', @{$perms}) if @{$perms};
		push @sentences, $head . '.';
		my @holders = map { _guide_people_clean($_->{'name'}) }
			grep { grep { $_ eq ($role->{'uuid'} // '') } @{ (ref $_->{'role_keys'} eq 'ARRAY') ? $_->{'role_keys'} : [] } } @{$rows};
		if (@holders) {
			push @sentences, 'Held by ' . _guide_people_join(@holders) . '.';
		}
		else {
			push @sentences, 'Held by nobody in the People list.';
		}
		return { ok => 1, speech => join(' ', @sentences) };
	}

	# counts: one bounded line over the roster as a whole.
	my %rel_counts;
	my $unrecorded = 0;
	foreach my $entry (@{$rows}) {
		my $rel = lc _guide_people_clean($entry->{'relationship'});
		if (length $rel) { $rel_counts{$rel}++; } else { $unrecorded++; }
	}
	my @rel_spoken;
	foreach my $rel (qw(friend stranger enemy self)) {
		next unless $rel_counts{$rel};
		my $word = $rel eq 'friend' ? 'friend' . ($rel_counts{$rel} == 1 ? '' : 's')
			: $rel eq 'stranger' ? 'stranger' . ($rel_counts{$rel} == 1 ? '' : 's')
			: $rel eq 'enemy' ? ($rel_counts{$rel} == 1 ? 'enemy' : 'enemies')
			: 'yourself';
		push @rel_spoken, $rel_counts{$rel} . ' ' . $word;
	}
	push @rel_spoken, $unrecorded . ' with no relationship recorded' if $unrecorded;
	my @parts;
	my $people_part = scalar(@{$rows}) . (@{$rows} == 1 ? ' person' : ' people');
	$people_part .= ' (' . join(', ', @rel_spoken) . ')' if @rel_spoken;
	push @parts, 'People: ' . $people_part;
	my @group_spoken;
	foreach my $construct (@{$groups}) {
		my $n = scalar @{ $construct->{'rows'} };
		next unless $n;
		my $word = $n == 1 ? _guide_people_clean($construct->{'sing'}) : _guide_people_clean($construct->{'name'});
		push @group_spoken, $n . ' ' . $word;
	}
	push @parts, join(', ', @group_spoken) if @group_spoken;
	my $catalog = _guide_people_role_catalog();
	push @parts, scalar(@{$catalog}) . (@{$catalog} == 1 ? ' role' : ' roles');
	my $days = _guide_people_days_from_period($args->{'period'}, $args->{'days'});
	my $bresult = eval { &subs::life_birthdays($days, $now) };
	my $bcount = (ref $bresult eq 'HASH' && $bresult->{'ok'} && defined $bresult->{'count'}) ? 0 + $bresult->{'count'} : 0;
	push @parts, $bcount . ($bcount == 1 ? ' birthday' : ' birthdays') . ' in the next ' . $days . ($days == 1 ? ' day' : ' days');
	my $appt_counts = _guide_people_appointment_counts([map { $_->{'app'} } @{$rows}]);
	my $total_appts = 0;
	$total_appts += $_ for values %{$appt_counts};
	push @parts, $total_appts . ($total_appts == 1 ? ' appointment' : ' appointments') . ' with people';
	return { ok => 1, speech => join('; ', @parts) . '.' };
}

1;

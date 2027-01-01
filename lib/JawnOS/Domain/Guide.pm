package subs;

# Guide half of the domain layer: functions subroutines.pl calls that used
# to live in Manager.pl. Same package (subs) so every call site and the
# Manager:: aliases keep working; the Loader in lib/JawnOS/Domain/Loader.pm
# requires this file on the first call that needs it.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Date::Parse qw(str2time);
use Time::Local ();
use Fcntl qw(:flock);
use File::Path ();
use JawnOS::Platform::Paths ();
use Mojo::JSON qw(decode_json encode_json);

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD, so
# it is false in a fresh worker until the module happens to load. Ask the
# Loader's map instead (subs::provides) when the Loader is loaded.
my $_subs_provides = sub {
	my ($name) = @_;
	return (defined &subs::provides && subs::provides($name)) ? 1 : 0;
};

# File-scope state owned by subroutines.pl, in this same package.
our $config;
our $device;
our $log;
our $logfile;

# Resolve a spoken or typed name. opts: kind => app|person|construct|machine|house.
sub guide_resolve_target {
	my ($text, %opts) = @_;
	$text = '' unless defined $text;
	# A qualifier narrows the kind before matching: app:music, person:john,
	# club:garden (a construct singular), machine:table, house:maple.
	my $want = $opts{'kind'} || '';
	my $filter_sing = '';
	if ($text =~ /^\s*([A-Za-z_]+)\s*:\s*(.+)$/s) {
		my $prefix = lc $1;
		my $rest = $2;
		my %kinds = (app => 'app', person => 'person', construct => 'construct', machine => 'machine', house => 'house');
		if ($kinds{$prefix}) {
			$want = $kinds{$prefix};
			$text = $rest;
		}
		else {
			foreach my $sc ( values %{$gb::social_constructs} ) {
				next unless lc($sc->{'sing'}) eq $prefix || lc($sc->{'name'}) eq $prefix;
				$want = 'construct';
				$filter_sing = $sc->{'sing'};
				$text = $rest;
				last;
			}
		}
	}
	# A house narrows the name to that house's constructs: maple/john. It is the
	# spoken form of a qualifier, so it is read before the name is normalized.
	my $house_filter = '';
	if ($text =~ m{^\s*([^/]+?)\s*/\s*(.+)$}s) {
		$house_filter = &guide_name_normalize($1);
		$text = $2;
	}
	# A short id pins the exact thing: john#7f3a.
	my $id_prefix = '';
	if ($text =~ s/#([A-Za-z0-9]{3,})\s*$//) { $id_prefix = $1; }
	my $query = &guide_name_normalize($text);
	return { ok => 0, reason => 'nothing named', candidates => [] } unless length $query;
	my $alias_map = &guide_aliases_read();
	my %alias_for_app;
	# aka rows live on the target app; the aliases map covers machines and houses
	# (and anything taught before this rule).
	my $aka_map = &guide_aka_read();
	foreach my $app ( keys %{$aka_map} ) {
		$alias_for_app{$app} = [ @{ $aka_map->{$app} || [] } ];
	}
	my %alias_for_key;
	foreach my $key ( keys %{$alias_map} ) {
		my $entry = $alias_map->{$key};
		next unless ref $entry eq 'HASH';
		my $kind = $entry->{'kind'} || '';
		if (($kind eq 'machine' || $kind eq 'house') && length($entry->{'uuid'} || '')) {
			push @{ $alias_for_key{ $kind . "\x1f" . $entry->{'uuid'} } }, $key;
		}
		elsif (length($entry->{'app'} || '')) {
			push @{ $alias_for_app{ $entry->{'app'} } }, $key;
		}
	}
	my $query_variants = &guide_name_variants($text);
	my $score_aliases = sub {
		my ($aliases) = @_;
		my ($score, $how) = (0, '');
		foreach my $raw ( @{$aliases} ) {
			next unless defined $raw && length $raw;
			my $alias = &guide_name_normalize($raw);
			next unless length $alias;
			my $alias_variants = &guide_name_variants($raw);
			foreach my $qv ( @{$query_variants} ) {
				next unless defined $qv && length $qv;
				foreach my $av ( @{$alias_variants} ) {
					return (100, 'exact') if defined $av && length $av && $qv eq $av;
				}
			}
			foreach my $qv ( @{$query_variants} ) {
				next unless defined $qv && length $qv;
				foreach my $av ( @{$alias_variants} ) {
					next unless defined $av && length $av;
					if (index($av, $qv) == 0) {
						($score, $how) = (70, 'prefix') if $score < 70;
					}
					elsif (length($av) >= 3 && length($qv) >= 4 && index($qv, $av) == 0) {
						($score, $how) = (65, 'prefix') if $score < 65;
					}
					elsif (length($qv) >= 4 && index($av, $qv) >= 0) {
						($score, $how) = (45, 'part') if $score < 45;
					}
					elsif (length($qv) >= 4 && abs(length($av) - length($qv)) <= 2) {
						my $d = &guide_name_distance($av, $qv);
						if ($d <= 1) { ($score, $how) = (30, 'near') if $score < 30; }
						elsif ($d <= 2) { ($score, $how) = (20, 'near') if $score < 20; }
					}
					if (length($qv) >= 4 && length($av) >= 4) {
						my $sd = &guide_name_sounds($av, $qv);
						if (defined $sd) {
							my $pts = $sd == 0 ? 18 : $sd == 1 ? 16 : 14;
							($score, $how) = ($pts, 'sounds') if $score < $pts;
						}
					}
				}
			}
		}
		return ($score, $how);
	};
	my $accept = sub {
		my ($kind, $construct) = @_;
		return 0 if length $filter_sing && $construct ne $filter_sing;
		return 1 unless length $want;
		return 1 if $want eq $kind;
		return 1 if $want eq 'app' && ($kind eq 'app' || $kind eq 'person');
		return 1 if $want eq 'construct' && ($construct || '') ne '';
		return 0;
	};
	my $index = &people_index();
	my %kind_of;
	my %display_name;
	my %house_of;
	my %house_name_of;
	foreach my $construct ( @{ $index->{'constructs'} || [] } ) {
		foreach my $row ( @{ $construct->{'rows'} || [] } ) {
			next unless defined $row->{'app'};
			$kind_of{ $row->{'app'} } = $construct->{'sing'};
			$display_name{ $row->{'app'} } = $row->{'name'} if $row->{'foreign'} && ($row->{'name'} || '') ne '';
			if (($row->{'house_uuid'} || '') ne '') {
				$house_of{ $row->{'app'} } = $row->{'house_uuid'};
				$house_name_of{ $row->{'app'} } = $row->{'house_name'} || '';
			}
		}
	}
	# this house is the provenance of its own constructs
	my $own_crest = &subs::crest_record_read();
	my $own_house_uuid = $own_crest->{'uuid'} || '';
	my $own_house_name = $own_crest->{'name'} || &subs::crest_house_name_read();
	my %person;
	my $people_rows = eval { &subs::db_select('people', undef, { status => 'active' })->hashes } || [];
	# One person row per app, picked deterministically: an active row, newest
	# server_time first, then a row with a uuid and lexical identity. Duplicate
	# people rows for an app (or the same uuid/app again) never make a second
	# candidate, and distinct apps keep their own rows and display names.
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
	foreach my $p ( @people_sorted ) {
		my $app = $p->{'app'};
		next unless defined $app && length $app;
		next if exists $person{$app};
		$person{$app} = $p;
	}
	my %used;
	my $used_rows = eval { &subs::db_query('select app, max(server_time) as used from appointments group by app')->hashes } || [];
	foreach my $row ( @{$used_rows} ) {
		$used{ $row->{'app'} } = $row->{'used'} if defined $row->{'app'};
	}
	my %apps;
	$apps{$_} = 1 for keys %{$gb::known_appts};
	my $construct_rows = eval { &subs::db_query("select distinct app from settings where setting in ('pos','mab')")->hashes } || [];
	$apps{ $_->{'app'} } = 1 for @{$construct_rows};
	my $appt_rows = eval { &subs::db_query('select distinct app from appointments')->hashes } || [];
	$apps{ $_->{'app'} } = 1 for @{$appt_rows};
	$apps{$_} = 1 for keys %person;
	my @candidates;
	my %seen_candidate;
	my %seen_candidate_uuid;
	foreach my $app ( sort keys %apps ) {
		next unless defined $app && length $app;
		my $is_person = $person{$app} ? 1 : 0;
		my $kind = $is_person ? 'person' : 'app';
		my $construct = $kind_of{$app} || '';
		next unless $accept->($kind, $construct);
		my $candidate_key = $kind . "\x1f" . $app;
		next if $seen_candidate{$candidate_key}++;
		my @aliases = ($app, &subs::format_name($app));
		push @aliases, $display_name{$app} if ($display_name{$app} || '') ne '';
		push @aliases, @{ $alias_for_app{$app} || [] };
		push @aliases, $person{$app}->{'name'} if $is_person;
		my ($score, $how) = $score_aliases->(\@aliases);
		next unless $score;
		my $uuid = $is_person ? ($person{$app}->{'uuid'} || '') : '';
		$uuid = &subs::construct_uuid($app) unless length $uuid;
		if ($is_person && length $uuid) {
			my $ukey = lc $uuid;
			next if $seen_candidate_uuid{$ukey}++;
		}
		my @memberships;
		if ($is_person) {
			foreach my $chip ( @{ &people_chips($index, $app) || [] } ) {
				push @memberships, $chip->{'label'} . ': ' . $chip->{'name'};
				last if scalar @memberships >= 3;
			}
		}
		push @candidates, {
			kind => $kind,
			app => $app,
			name => $display_name{$app} || ($is_person ? ($person{$app}->{'name'} || &subs::format_name($app)) : &subs::format_name($app)),
			uuid => $uuid,
			construct => $construct,
			foreign => (($house_of{$app} || '') ne '' ? 1 : 0),
			house_uuid => $house_of{$app} || $own_house_uuid,
			house_name => $house_name_of{$app} || $own_house_name,
			memberships => \@memberships,
			score => $score,
			how => $how,
			used => $used{$app} || 0,
		};
	}
	if (!$want || $want eq 'machine') {
		my $machine_rows = eval { &subs::db_select('remote_machines')->hashes } || [];
		foreach my $rm ( @{$machine_rows} ) {
			next unless $rm->{'signatorial'};
			my @aliases = grep { defined && length } ($rm->{'hostname'}, $rm->{'fqdn'}, $rm->{'ip'});
			push @aliases, @{ $alias_for_key{ 'machine' . "\x1f" . ($rm->{'uuid'} || '') } || [] };
			my @short = map { my $x = $_; $x =~ s/\..*$//; $x } grep { defined && length } ($rm->{'fqdn'});
			my ($score, $how) = $score_aliases->([ @aliases, @short ]);
			next unless $score;
			push @candidates, {
				kind => 'machine',
				app => $rm->{'hostname'} || $rm->{'fqdn'} || '',
				name => $rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'ip'} || '',
				uuid => $rm->{'uuid'} || '',
				construct => '',
				memberships => [],
				score => $score,
				how => $how,
				used => $rm->{'server_time'} || 0,
			};
		}
	}
	if (!$want || $want eq 'house') {
		my $own = &subs::crest_record_read();
		if ($own->{'uuid'}) {
			my @aliases = ($own->{'name'}, &subs::crest_house_name_read());
			push @aliases, @{ $alias_for_key{ 'house' . "\x1f" . ($own->{'uuid'} || '') } || [] };
			my ($score, $how) = $score_aliases->(\@aliases);
			if ($score) {
				push @candidates, {
					kind => 'house', app => $own->{'name'} || '', name => $own->{'name'} || &subs::crest_house_name_read(),
					uuid => $own->{'uuid'}, construct => '', memberships => [], score => $score, how => $how, used => 0,
				};
			}
		}
		foreach my $entry ( @{ &subs::crest_peer_list_read() || [] } ) {
			next unless ref $entry eq 'HASH' && ref $entry->{'crest'} eq 'HASH';
			my $crest = $entry->{'crest'};
			next unless ($crest->{'uuid'} || '') ne '';
			my ($score, $how) = $score_aliases->([ $crest->{'name'}, @{ $alias_for_key{ 'house' . "\x1f" . ($crest->{'uuid'} || '') } || [] } ]);
			next unless $score;
			push @candidates, {
				kind => 'house', app => $crest->{'name'} || '', name => $crest->{'name'} || '',
				uuid => $crest->{'uuid'}, construct => '', memberships => [], score => $score, how => $how, used => 0,
			};
		}
	}
	@candidates = grep {
		my $hn = &guide_name_normalize($_->{'house_name'} || '');
		my $hu = lc($_->{'house_uuid'} || '');
		(length $hn && $hn eq $house_filter)
			|| (length $hu && index($hu, lc $house_filter) == 0)
	} @candidates if length $house_filter;
	@candidates = grep { index(lc($_->{'uuid'} || ''), lc($id_prefix)) == 0 } @candidates if length $id_prefix;
	@candidates = sort {
		$b->{'score'} <=> $a->{'score'}
			|| ($b->{'used'} || 0) <=> ($a->{'used'} || 0)
			|| lc($a->{'name'} || '') cmp lc($b->{'name'} || '')
			|| ($a->{'app'} || '') cmp ($b->{'app'} || '')
			|| ($a->{'uuid'} || '') cmp ($b->{'uuid'} || '')
	} @candidates;
	return { ok => 0, reason => 'none', candidates => [] } unless @candidates;
	splice @candidates, 12 if scalar @candidates > 12;
	my @top = grep { $_->{'score'} == $candidates[0]->{'score'} } @candidates;
	# An exact tie is ambiguous even at 100. A single prefix (70) is clear; a
	# fuzzy guess never acts on its own. A caller whose lookup only reads a
	# name back (a contact line, not an action) may pass allow_near: one clear
	# near spelling (30 or 20, leading the next candidate by 10) then resolves.
	my $best = $candidates[0]->{'score'};
	my $second = scalar(@candidates) > 1 ? $candidates[1]->{'score'} : 0;
	my $near_ok = $opts{'allow_near'} ? ($best >= 20 && $best - $second >= 10) : 0;
	if (scalar @top == 1 && ($best >= 60 || $near_ok)) {
		return { ok => 1, target => $candidates[0], candidates => \@candidates };
	}
	return { ok => 0, reason => 'ambiguous', candidates => \@candidates };
}

# Resolve a spoken or typed vendor name against the vendors the house actually
# keeps (distinct non-empty vendor values in warehouse and appointments). Spoken
# or ASR names can be near-misses ("ham hardware" for home_hardware), so the
# comparison is token-wise with a consonant skeleton and edit-distance score,
# similar to the people resolver. Only one clear winner is accepted; a tie or a
# near-tie is ambiguous and never guessed.
sub guide_resolve_vendor {
	my ($text) = @_;
	$text = '' unless defined $text && !ref $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, reason => 'none', candidates => [] } unless length $text;
	my $norm = sub {
		my ($s) = @_;
		$s = lc(defined $s ? "$s" : '');
		$s =~ s/&/ and /g;
		$s =~ s/[^a-z0-9]+/ /g;
		$s =~ s/\s+/ /g;
		$s =~ s/^\s+|\s+$//g;
		$s =~ s/^the //;
		return $s;
	};
	my $compact = sub {
		my ($s) = @_;
		$s = defined $s ? "$s" : '';
		$s =~ s/\s+//g;
		return $s;
	};
	my $skeleton = sub {
		my ($s) = @_;
		$s = $compact->($s);
		$s =~ s/[aeiouy]//g;
		$s =~ s/(.)\1+/$1/g;
		return $s;
	};
	my $token_score = sub {
		my ($a, $b) = @_;
		return 0 unless defined $a && defined $b && length $a && length $b;
		return 1.0 if $a eq $b;
		if (length($a) >= 3 && length($b) >= 3) {
			return 0.8 if index($a, $b) == 0 || index($b, $a) == 0;
		}
		my $sa = $skeleton->($a);
		my $sb = $skeleton->($b);
		if (length($sa) && $sa eq $sb && substr($a, 0, 1) eq substr($b, 0, 1)) {
			return 0.9;
		}
		my $min = length($a) < length($b) ? length($a) : length($b);
		my $d = &guide_name_distance($a, $b);
		return 0.8 if $min >= 3 && $d <= 1;
		return 0.6 if $min >= 5 && $d <= 2;
		return 0;
	};
	my %seen_vendor;
	my @vendor_rows;
	foreach my $table (qw(warehouse appointments)) {
		my $rows = eval {
			&subs::db_query("select distinct vendor from $table where vendor is not null and trim(vendor) != ''")->hashes;
		} || [];
		if (ref $rows ne 'ARRAY') {
			my $array = eval { $rows->to_array };
			$rows = ref $array eq 'ARRAY' ? $array : [];
		}
		push @vendor_rows, @{$rows};
	}
	my $aka = eval { &guide_aka_read() } || {};
	my $alias_map = eval { &guide_aliases_read() } || {};
	my $qn = $norm->($text);
	return { ok => 0, reason => 'none', candidates => [] } unless length $qn;
	my $qc = $compact->($qn);
	my $qsk = $skeleton->($qn);
	my @candidates;
	foreach my $row (@vendor_rows) {
		next unless ref $row eq 'HASH';
		my $vendor = $row->{'vendor'} // '';
		$vendor =~ s/^\s+|\s+$//g;
		next unless length $vendor && !$seen_vendor{$vendor}++;
		my $name = eval { &subs::format_name($vendor) } || $vendor;
		my @aliases = ($vendor, $name, @{ $aka->{$vendor} || [] });
		foreach my $key (keys %{$alias_map}) {
			my $entry = $alias_map->{$key};
			next unless ref $entry eq 'HASH';
			next unless (($entry->{'vendor'} // '') eq $vendor)
				|| (($entry->{'app'} // '') eq $vendor);
			push @aliases, $key;
		}
		my ($best, $how) = (0, '');
		foreach my $raw (@aliases) {
			next unless defined $raw && length $raw;
			my $an = $norm->($raw);
			next unless length $an;
			my ($score, $label) = (0, '');
			if ($an eq $qn || $compact->($an) eq $qc) {
				($score, $label) = (100, 'exact');
			}
			else {
				my @qa = split /\s+/, $qn;
				my @aa = split /\s+/, $an;
				if (@qa == @aa) {
					my ($sum, $ok) = (0, 1);
					foreach my $i (0 .. $#qa) {
						my $ts = $token_score->($qa[$i], $aa[$i]);
						if ($ts <= 0) { $ok = 0; last; }
						$sum += $ts;
					}
					if ($ok) {
						my $s = int(0.5 + 90 * ($sum / scalar @qa));
						($score, $label) = ($s, 'fuzzy') if $s > $score;
					}
				}
				if (length($qsk) >= 3 && $qsk eq $skeleton->($an)) {
					($score, $label) = (75, 'near') if 75 > $score;
				}
			}
			if ($score > $best) { ($best, $how) = ($score, $label); }
		}
		next unless $best > 0;
		push @candidates, {
			kind => 'vendor', vendor => $vendor, name => $name,
			score => $best, how => $how,
		};
	}
	@candidates = sort {
		$b->{'score'} <=> $a->{'score'}
			|| lc($a->{'name'} || '') cmp lc($b->{'name'} || '')
			|| $a->{'vendor'} cmp $b->{'vendor'}
	} @candidates;
	my @kept = grep { ($_->{'score'} || 0) >= 60 } @candidates;
	return { ok => 0, reason => 'none', candidates => [] } unless @kept;
	my $top = $kept[0];
	my $ties = grep { ($_->{'score'} || 0) == ($top->{'score'} || 0) } @kept;
	if ($ties > 1 || (@kept > 1 && $top->{'score'} - $kept[1]->{'score'} < 10)) {
		my @amb = grep { ($top->{'score'} - ($_->{'score'} || 0)) < 10 } @kept;
		splice @amb, 12 if @amb > 12;
		return { ok => 0, reason => 'ambiguous', candidates => \@amb };
	}
	return { ok => 1, target => $top, candidates => \@kept };
}

# The social people are settings rows (`pos` or `mab` = person), not the
# `people` table's device accounts. One read builds the whole picture: every
# app's effective construct, the settings uuid each device copy carries, and
# the membership arrays (`sc_<singular>`) those rows already keep. The
# Relational cache is deliberately not reused here: it caches rendered
# buckets, and this index is one small query over rows the window needs fresh.
sub people_index {
	my $rows = eval {
		&subs::db_query("select app, device, setting, value, server_time from settings where setting in ('pos','mab','uuid','construct_uuid','house_uuid','house_name','house_pubkey','peer_name','peer_construct','peer_profile','web','crest_uuid') or substr(setting,1,3) = 'sc_'")->hashes;
	} || [];
	my $current = &subs::device_setter();
	my %apps;
	my %uuid_app;
	my %effective;
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} // '';
		next unless length $app;
		my $setting = $row->{'setting'} // '';
		$apps{$app} ||= { app => $app, uuids => {}, sc => {}, pos => '', mab => '', construct_uuid => '', house_uuid => '', house_name => '', peer_name => '', web => '', crest_uuid => '' };
		if ($setting eq 'uuid') {
			my $uuid = $row->{'value'} // '';
			next unless length $uuid;
			$apps{$app}->{'uuids'}->{$uuid} = 1;
			$apps{$app}->{'uuid_rows'}->{$uuid} = {
				device => $row->{'device'} // '',
				server_time => $row->{'server_time'} // '',
			};
			$uuid_app{$uuid} = $app;
		}
		elsif ($setting eq 'pos' || $setting eq 'mab') {
			# a device keeps its own copy of a construct; the newest row on a
			# device is that device's answer, and the current device answers
			# for the whole app when it has one
			my $device = $row->{'device'} // '';
			my $stamp = $row->{'server_time'} // '';
			my $slot = $effective{$app}->{$setting}->{$device};
			unless ($slot && $slot->{'server_time'} gt $stamp) {
				$effective{$app}->{$setting}->{$device} = { value => $row->{'value'} // '', server_time => $stamp };
			}
		}
		elsif ($setting eq 'construct_uuid') {
			# The stable id a rename keeps: two app keys left behind by one
			# rename share it, so the people table can keep one row for both.
			$apps{$app}->{'construct_uuid'} = $row->{'value'} // '';
		}
		elsif ($setting eq 'house_uuid' || $setting eq 'house_name' || $setting eq 'peer_name' || $setting eq 'web' || $setting eq 'crest_uuid') {
			# provenance of an imported construct; a local construct has none
			$apps{$app}->{$setting} = $row->{'value'} // '';
		}
		elsif ($setting =~ /^sc_(.+)$/) {
			my $sing = $1;
			my $list = eval { decode_json($row->{'value'} // '') } || [];
			next unless ref $list eq 'ARRAY';
			foreach my $uuid ( @{$list} ) {
				next unless defined $uuid && length $uuid;
				$apps{$app}->{'sc'}->{$sing}->{$uuid} = 1;
			}
		}
	}
	foreach my $app ( keys %apps ) {
		foreach my $setting ( qw/pos mab/ ) {
			my $devices = $effective{$app}->{$setting} || {};
			my $pick = $devices->{$current};
			unless ($pick) {
				foreach my $device ( keys %{$devices} ) {
					my $candidate = $devices->{$device};
					$pick = $candidate if !$pick || $candidate->{'server_time'} gt $pick->{'server_time'};
				}
			}
			$apps{$app}->{$setting} = $pick ? $pick->{'value'} : '';
		}
		# the row this machine writes to: its own device's copy when there is
		# one, otherwise the newest copy another machine made
		my $preferred = '';
		my $newest = '';
		my $newest_stamp = '';
		foreach my $uuid ( keys %{ $apps{$app}->{'uuid_rows'} || {} } ) {
			my $entry = $apps{$app}->{'uuid_rows'}->{$uuid};
			if (($entry->{'device'} || '') eq $current) { $preferred = $uuid; last; }
			if (!$newest || ($entry->{'server_time'} || '') gt $newest_stamp) {
				$newest = $uuid;
				$newest_stamp = $entry->{'server_time'} || '';
			}
		}
		$apps{$app}->{'preferred_uuid'} = $preferred || $newest || '';
	}
	# a membership array names the uuid of the construct's settings row, so
	# the reverse map is what turns "these uuids" into "these construct apps"
	my %member;
	foreach my $app ( keys %apps ) {
		my $sc = $apps{$app}->{'sc'} || {};
		foreach my $sing ( keys %{$sc} ) {
			foreach my $uuid ( keys %{$sc->{$sing}} ) {
				my $construct_app = $uuid_app{$uuid};
				next unless defined $construct_app;
				$member{$sing}->{$construct_app}->{$app} = 1;
			}
		}
	}
	my @person_apps = sort grep {
		my $entry = $apps{$_};
		(($entry->{'pos'} || '') eq 'person' || ($entry->{'mab'} || '') eq 'person') ? 1 : 0;
	} keys %apps;
	my @constructs;
	foreach my $scons ( sort { $a->{'order'} <=> $b->{'order'} } values %{$gb::social_constructs} ) {
		next if $scons->{'name'} eq 'people';
		my $sing = $scons->{'sing'};
		my @rows;
		foreach my $app ( keys %apps ) {
			my $entry = $apps{$app};
			next unless (($entry->{'pos'} || '') eq $sing || ($entry->{'mab'} || '') eq $sing);
			my @members;
			foreach my $member_app ( keys %{ $member{$sing}->{$app} || {} } ) {
				push @members, { app => $member_app, name => &subs::format_name($member_app) };
			}
			@members = sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @members;
			push @rows, {
				app => $app,
				name => $entry->{'peer_name'} || &subs::format_name($app),
				foreign => ($entry->{'house_uuid'} || '') ne '' ? 1 : 0,
				house_uuid => $entry->{'house_uuid'} || '',
				house_name => $entry->{'house_name'} || '',
				web => $entry->{'web'} || '',
				crest_uuid => $entry->{'crest_uuid'} || '',
				member_count => scalar @members,
				members => \@members,
			};
		}
		@rows = sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @rows;
		push @constructs, { name => $scons->{'name'}, sing => $sing, rows => \@rows };
	}
	return {
		apps => \%apps,
		uuid_app => \%uuid_app,
		member => \%member,
		person_apps => \@person_apps,
		constructs => \@constructs,
	};
}

sub guide_alias_add {
	my ($alias, $target, $app_key) = @_;
	my $key = &guide_name_normalize($alias);
	return { ok => 0, text => 'That alias is too short.' } unless length $key && length($key) >= 2;
	my $t;
	if (defined $app_key && length $app_key) {
		# the People window names a construct by its key, so nothing is resolved: a
		# name that is ambiguous today cannot make the alias land on the wrong one
		$app_key = &subs::unformat_name($app_key);
		my $index = &people_index();
		my $entry = $index->{'apps'}->{$app_key};
		return { ok => 0, text => 'No such construct.' } unless $entry;
		return { ok => 0, text => 'Another house keeps that construct; its names are theirs.' }
			if ($entry->{'house_uuid'} || '') ne '';
		$t = {
			kind => ($entry->{'pos'} || $entry->{'mab'} || 'app'),
			app => $app_key,
			uuid => &subs::construct_uuid($app_key),
			name => &subs::format_name($app_key),
		};
	}
	else {
		my $r = &guide_resolve_target($target, kind => '');
		unless ($r->{'ok'}) {
			return { ok => 0, text => &guide_ask_candidates($target, $r->{'candidates'} || [])->{'text'} };
		}
		$t = $r->{'target'};
	}
	my $app = $t->{'app'} || '';
	# A word another thing already answers to exactly is not an alias, it is a
	# collision: exact wins over everything, so teaching it would silently take
	# the word away. A prefix or fuzzy near-miss is not a collision - an alias is
	# an exact answer, and the person is deliberately choosing it over the guess.
	my $clash = &guide_resolve_target($alias, kind => '');
	my @clash;
	if ($clash->{'ok'} && ($clash->{'target'}->{'score'} || 0) >= 100) {
		@clash = ($clash->{'target'}) if ($clash->{'target'}->{'app'} || '') ne $app;
	}
	elsif (($clash->{'reason'} || '') eq 'ambiguous') {
		@clash = grep { ($_->{'score'} || 0) >= 100 && ($_->{'app'} || '') ne $app } @{ $clash->{'candidates'} || [] };
	}
	if (@clash) {
		my @labels = map { &guide_target_label($_) } @clash;
		@labels = @labels[0 .. 3] if scalar @labels > 4;
		return { ok => 0, text => '"' . $alias . '" already means ' . join('; ', @labels) . '.' };
	}
	if (length $app && ($t->{'kind'} || '') ne 'machine' && ($t->{'kind'} || '') ne 'house') {
		# An app or person: the aka row lives on the target itself, where the
		# existing aka convention and setting_initializer already look for it.
		my $aka = &guide_aka_read();
		my @tokens = @{ $aka->{$app} || [] };
		push @tokens, $alias unless grep { &guide_name_normalize($_) eq $key } @tokens;
		# one row per app, not one per device: old copies would otherwise keep
		# winning a removal from another machine
		&subs::db_query('delete from settings where app=? and setting=?', $app, 'aka');
		&subs::setting_setter({ app => $app, setting => 'aka', device => 'all', value => join(',', @tokens) });
		# do not leave a second copy in the map
		my $map = &guide_aliases_read();
		if (exists $map->{$key}) { delete $map->{$key}; &guide_aliases_write($map); }
	}
	else {
		my $map = &guide_aliases_read();
		$map->{$key} = {
			kind => $t->{'kind'} || 'app',
			app => $app,
			uuid => $t->{'uuid'} || '',
			name => $t->{'name'} || $app,
			construct => $t->{'construct'} || '',
			at => &subs::rightNow(),
		};
		&guide_aliases_write($map);
	}
	return { ok => 1, text => 'Remembered "' . $alias . '" for ' . ($t->{'name'} || $app) . '.', target => $t };
}

# The construct chips a person wears: each membership array names a construct
# app's settings uuid, and the index's reverse map names the app itself.
sub people_chips {
	my ($index, $app) = @_;
	my $entry = $index->{'apps'}->{$app} || {};
	my $sc = $entry->{'sc'} || {};
	my @chips;
	foreach my $scons ( sort { $a->{'order'} <=> $b->{'order'} } values %{$gb::social_constructs} ) {
		my $sing = $scons->{'sing'};
		next unless $sc->{$sing};
		my %seen;
		my @names;
		foreach my $uuid ( keys %{ $sc->{$sing} } ) {
			my $construct_app = $index->{'uuid_app'}->{$uuid} || '';
			next unless length $construct_app;
			next if $seen{$construct_app}++;
			push @names, { app => $construct_app, name => &subs::format_name($construct_app) };
		}
		foreach my $name ( sort { lc($a->{'name'}) cmp lc($b->{'name'}) } @names ) {
			push @chips, {
				construct => $scons->{'name'},
				sing => $sing,
				label => &subs::lang('construct.' . $scons->{'name'}),
				app => $name->{'app'},
				name => $name->{'name'},
			};
		}
	}
	return \@chips;
}

# Whether a question asks for an appointment, meeting or event: a write verb
# next to one of those nouns. The model sometimes reaches for the window app's
# own create ({app:"office_app", do:"create", params:{kind:"writer"}}) for a
# request that has nothing to do with that app, which fails on a required slot
# the request never wanted.
sub guide_appointment_intent {
	my ($question) = @_;
	return 0 unless defined $question && !ref $question && length $question;
	return 0 unless $question =~ /\b(?:appointments?|meetings?|events?)\b/i;
	return 0 unless $question =~ /\b(?:create|add|set|schedule|book|make|start)\b/i;
	return 1;
}

# Nouns that belong to another app's create. A question naming one is asking
# for that create even when an appointment shares the sentence ("make a
# document for my appointment", "make a playlist for the event"), so it is left
# as the model wrote it.
my $GUIDE_CREATE_OTHER = qr/\b(?:documents?|docs?|pdfs?|reports?|papers?|essays?|articles?|sheets?|slides?|spreadsheets?|presentations?|writer|office|files?|csv|tsv|playlists?|songs?|albums?|tracks?|stations?|genres?|music|audio|videos?|movies?|films?|images?|photos?|notes?|memos?|letters?|emails?|drafts?|folders?|tasks?|lists?|alarms?|timers?|reminders?)\b/i;

# Does this app's declared create already make an appointment? Its own registry
# words are the test: a create whose description names an appointment, meeting,
# event, calendar or schedule is the target the sentence asked for, and a
# registry with no rows at all cannot be judged, so it is treated as a match
# and the action is left alone.
sub _guide_app_create_appointment {
	my ($app) = @_;
	$app = '' unless defined $app && !ref $app;
	my $known = 0;
	foreach my $row (@gb::app_actions_fallback, @gb::app_actions) {
		next unless ref $row eq 'HASH';
		$known = 1;
		next unless ($row->{'app'} // '') eq $app && ($row->{'do'} // '') eq 'create';
		my $text = '';
		foreach my $key (qw(desc words answers confirm)) {
			my $v = $row->{$key};
			next unless defined $v;
			$text .= ' ' . (ref $v eq 'ARRAY' ? join(' ', @{$v}) : (!ref $v ? $v : ''));
		}
		return 1 if $text =~ /\b(?:appointments?|meetings?|events?|calendar|schedule)\b/i;
	}
	return $known ? 0 : 1;
}

# Words that belong to no app's create: a request saying one of them is not
# naming what the create makes. "blank", "house", "office" and "page" would
# otherwise match every Office request (its desc uses them), and "title" is a
# slot name rather than a noun the person asked for.
my %GUIDE_CREATE_STOPWORD = map { $_ => 1 } qw(
	a an the and or as of to in on with for from please can you it this that my
	create make new blank house office page optional kind title
);

# Does the request name what this app's own declared create makes? The
# registry row's param and required values are the vocabulary ("writer, sheet
# or slides" for Office), so a request that never says one of them cannot be
# that create. An app with no create row has no vocabulary, and an unreadable
# question matches nothing: the caller leaves the action as written.
sub _guide_app_create_asked {
	my ($app, $question) = @_;
	$app = '' unless defined $app && !ref $app;
	return 0 unless defined $question && !ref $question && length $question;
	my %vocab;
	foreach my $row (@gb::app_actions_fallback, @gb::app_actions) {
		next unless ref $row eq 'HASH';
		next unless ($row->{'app'} // '') eq $app && ($row->{'do'} // '') eq 'create';
		foreach my $bag ($row->{'params'}, $row->{'required'}) {
			next unless ref $bag eq 'HASH';
			foreach my $v (values %{$bag}) {
				next if !defined $v || ref $v;
				foreach my $w (map { lc } ($v =~ /([A-Za-z]+)/g)) {
					next if length($w) < 3 || $GUIDE_CREATE_STOPWORD{$w};
					$vocab{$w} = 1;
					(my $sing = $w) =~ s/s$//;
					$vocab{$sing} = 1 if length($sing) >= 3 && !$GUIDE_CREATE_STOPWORD{$sing};
				}
			}
		}
	}
	return 0 unless %vocab;
	my %asked;
	foreach my $w (map { lc } ($question =~ /([A-Za-z]+)/g)) {
		next if length($w) < 3 || $GUIDE_CREATE_STOPWORD{$w};
		$asked{$w} = 1;
		(my $sing = $w) =~ s/s$//;
		$asked{$sing} = 1 if length($sing) >= 3 && !$GUIDE_CREATE_STOPWORD{$sing};
	}
	foreach my $w (keys %vocab) {
		return 1 if $asked{$w};
	}
	return 0;
}

# The fields an appointment create reads, in the model's own many spellings.
my @GUIDE_APPOINTMENT_FIELDS = qw(
	title name person subject summary text when start datetime starts_at schedule
	scheduled_at begins_at at time date notes duration type
);
my @GUIDE_APPOINTMENT_TITLES = qw(title name person subject summary text);

# A chosen app's own create is not the Guide's appointment create when the
# question asks for an appointment and that create does not. Carry the fields
# the model actually wrote into the create the Guide owns; invent no title,
# moment, location or note. A create that names another noun, one that already
# makes an appointment, and one carrying no appointment field are left alone,
# so the action still fails closed rather than becoming a guess. A title with
# no moment is a question, not an appointment at now.
sub _guide_app_create_appointment_reshape {
	my ($action, $question) = @_;
	return undef unless ref $action eq 'HASH';
	return undef unless (($action->{'action'} // '') eq 'app') && lc($action->{'do'} // '') eq 'create';
	return undef unless &guide_appointment_intent($question);
	# The sentence asks for another app's create as well, so its own noun wins.
	return undef if $question =~ $GUIDE_CREATE_OTHER;
	my $chosen = $action->{'app'} // '';
	return undef if &_guide_app_create_appointment($chosen);
	my %carry;
	foreach my $bag (undef, qw(params body fields)) {
		my $src = defined $bag ? $action->{$bag} : $action;
		next unless ref $src eq 'HASH';
		foreach my $key (@GUIDE_APPOINTMENT_FIELDS) {
			next if exists $carry{$key};
			my $v = $src->{$key};
			next unless defined $v && !ref $v && length "$v";
			$carry{$key} = $v;
		}
	}
	# "Appointment ... has been scheduled" is a claim, not a title.
	if (exists $carry{'text'} && $carry{'text'} =~ /\b(?:created|saved|scheduled|booked|added|made|confirmed)\b/i) {
		delete $carry{'text'};
	}
	my $has_title = 0;
	foreach my $key (@GUIDE_APPOINTMENT_TITLES) {
		$has_title = 1 if defined $carry{$key} && length $carry{$key};
	}
	my $has_when = 0;
	foreach my $key (qw(when start datetime starts_at schedule scheduled_at begins_at at time date)) {
		$has_when = 1 if defined $carry{$key} && length $carry{$key};
	}
	# With no title there is nothing to file; with a title but no moment the
	# appointment would land at now, so ask instead of inventing the time.
	return undef unless $has_title;
	return { action => 'ask', text => &subs::ui('When should that appointment be?') } unless $has_when;
	return { action => 'create', %carry };
}

# Resolve the app a Guide action names before it runs. A clear answer is written
# back as the canonical key; a tie becomes an "ask" action, so the model does not
# get to pick one John Smith for the person.
sub guide_resolve_action {
	my ($action, %opts) = @_;
	return $action unless ref $action eq 'HASH';
	my $a = $action->{'action'} || '';
	# The model also names an appointment verb as an app action
	# ({action:"app", app:"brian_coulbeck", do:"update", params:{when:...}}),
	# because a person's app carries no such action. When no app action in the
	# registry carries that "do", it is the Guide's own verb, not an app action;
	# rewrite it here so the params flattening below and the browser executor
	# both see the fields update reads. A do a real app action carries
	# (transport, setting_read, ...) is left alone.
	if ($a eq 'app' && lc($action->{'do'} // '') eq 'update') {
		my $owned = 0;
		foreach my $row (@gb::app_actions_fallback, @gb::app_actions) {
			next unless ref $row eq 'HASH' && (($row->{'do'} // '') eq 'update');
			$owned = 1;
			last;
		}
		unless ($owned) {
			$action->{'action'} = 'update';
			delete $action->{'do'};
			$a = 'update';
		}
	}
	# An appointment asked for in words, answered with the in-front app's own
	# create ({action:"app", app:"office_app", do:"create"}), is the Guide's
	# appointment create, not that app's document. Re-shape it here, before the
	# flattening below, so the fields the model wrote keep the spelling it used.
	if ($a eq 'app' && lc($action->{'do'} // '') eq 'create') {
		if (defined(my $shaped = &_guide_app_create_appointment_reshape($action, $opts{'question'}))) {
			$action = $shaped;
			$a = $action->{'action'} || '';
		}
	}
	# The model often nests a write's arguments under "params" (the shape an app
	# action uses) and names the moment and title several ways. Flatten and read
	# them into the canonical fields here, before the browser executor sees the
	# action: the create and remind routes post only "when"/"title", so an unread
	# field silently landed the appointment at now with no name.
	if ($a =~ /^(?:create|remind|update)$/) {
		foreach my $bag (qw(params body fields)) {
			next unless ref $action->{$bag} eq 'HASH';
			my $vals = delete $action->{$bag};
			foreach my $key (keys %{$vals}) {
				next if !defined $vals->{$key} || ref $vals->{$key};
				next if defined $action->{$key} && !ref $action->{$key} && length "$action->{$key}";
				$action->{$key} = $vals->{$key};
			}
		}
		my $when = $action->{'when'};
		$when = undef if ref $when;
		if (!defined $when || !length "$when") {
			foreach my $alias (qw(starts_at datetime start schedule scheduled_at starts begins_at at time)) {
				my $v = $action->{$alias};
				next if !defined $v || ref $v || !length "$v";
				$when = $v;
				last;
			}
		}
		my $date = $action->{'date'};
		$date = undef if ref $date;
		if (defined $date && length "$date"
			&& (!defined $when || !length "$when" || $when =~ /^\s*\d{1,2}:\d{2}(?::\d{2})?\s*$/)) {
			$when = (defined $when && length "$when") ? "$date $when" : $date;
		}
		# The model guesses the offset (it wrote -03:00 for a house 3pm). The
		# person reads the house clock, so keep the wall time and drop the offset.
		if (defined $when && $when =~ /^\s*\d{4}-\d{2}-\d{2}[t ]\d{1,2}:\d{2}(?::\d{2})?(?:\.\d+)?(?:z|[+-]\d{2}:?\d{2})\s*$/i) {
			$when =~ s/(?:z|[+-]\d{2}:?\d{2})\s*$//i;
		}
		$action->{'when'} = $when if defined $when && length "$when";
		foreach my $alias (qw(name person body subject summary)) {
			next if defined $action->{'title'} && !ref $action->{'title'} && length "$action->{'title'}";
			my $v = $action->{$alias};
			next if !defined $v || ref $v || !length "$v";
			$action->{'title'} = $v;
		}
		# "text" is the title only when it is not a claim that the write already
		# happened ("Appointment ... has been scheduled").
		if ((!defined $action->{'title'} || ref $action->{'title'} || !length "$action->{'title'}")
			&& defined $action->{'text'} && !ref $action->{'text'} && length "$action->{'text'}"
			&& $action->{'text'} !~ /\b(?:created|saved|scheduled|booked|added|made|confirmed)\b/i) {
			$action->{'title'} = $action->{'text'};
		}
		# A multi-word "type" is not an appointment type: the model sometimes
		# puts the person or title there ("type":"brian coulbeck").
		if (defined $action->{'type'} && !ref $action->{'type'} && $action->{'type'} =~ /\s/) {
			if (!defined $action->{'title'} || ref $action->{'title'} || !length "$action->{'title'}") {
				$action->{'title'} = $action->{'type'};
			}
			$action->{'type'} = '';
		}
	}
	# The model sometimes reaches a records read through the app verb
	# ({action:app, app:X, do:recall, params:{mode,period}}). No app action
	# is named recall, so that shape only fails and the loop retries it;
	# shaped like the recall verb's own params, it is that verb.
	if ($a eq 'app' && lc($action->{'do'} // '') eq 'recall') {
		my $params = ref $action->{'params'} eq 'HASH' ? $action->{'params'} : {};
		my %out = (action => 'recall');
		foreach my $key (qw(mode when period person)) {
			my $v = $params->{$key};
			$out{$key} = $v if defined $v && !ref $v && length "$v";
		}
		my $app = $params->{'app'};
		$app = $action->{'app'}
			unless defined $app && !ref $app && length "$app";
		$out{'app'} = $app if defined $app && !ref $app && length "$app";
		return \%out;
	}
	# The model sometimes names a capability's verb under an app that does
	# not carry it ({app:"settings", do:"setting_read"} for the configure
	# capability): that shape only fails closed. When the do it named
	# belongs to exactly one app in the registry, that app is what it
	# meant; a do several apps carry stays as written and fails closed.
	# A create is narrower. The request must name that app's own create
	# vocabulary (a document, sheet, slides or writer for Office). An
	# appointment-only request never reaches here: the reshape above owns
	# it, and an appointment word beside the owner's own noun ("make a
	# document for my appointment") is that noun's request, so the
	# vocabulary is the test. A music/playlist/song create is never an
	# Office document, and a create the request cannot be matched to stays
	# as written and fails closed rather than guessing.
	if ($a eq 'app' && length($action->{'app'} // '') && length($action->{'do'} // '')) {
		my %owner;
		my $fallback_rows = \@gb::app_actions_fallback;
		my $runtime_rows = \@gb::app_actions;
		foreach my $row (@{$fallback_rows}, @{$runtime_rows}) {
			next unless ref $row eq 'HASH' && ($row->{'do'} // '') eq $action->{'do'};
			$owner{ $row->{'app'} } = 1 if length($row->{'app'} // '');
		}
		my @owners = keys %owner;
		if (@owners == 1) {
			my $question = $opts{'question'} // '';
			$question = '' if ref $question;
			if (lc($action->{'do'} // '') ne 'create') {
				$action->{'app'} = $owners[0];
			}
			elsif ($question !~ /\b(?:music|playlists?|songs?|albums?|tracks?|stations?|genres?|audio)\b/i
				&& &_guide_app_create_asked($owners[0], $question)) {
				$action->{'app'} = $owners[0];
			}
		}
	}
	# A create or remind whose title is a person's name (or "their appointment")
	# belongs in that person's own app. Both models guess the app wildly
	# ("programming", "appointments", sometimes none), so the cleaned title is
	# the stronger signal. This runs before the no-app return below so a title
	# alone can supply the app.
	if ($a eq 'create' || $a eq 'remind') {
		my $title = $action->{'title'} // '';
		if (!ref $title && length $title) {
			my $person_text = $title;
			$person_text =~ s/\b(?:appointment|appointments|meeting|event|visit|session)\b//gi;
			$person_text =~ s/^\s*(?:with|for|to|about|a|an|the)\s+//i;
			$person_text =~ s/\s+/ /g;
			$person_text =~ s/^\s+|\s+$//g;
			if (length $person_text) {
				my $tr = &guide_resolve_target($person_text, kind => 'app');
				my $target = $tr->{'target'};
				if ($tr->{'ok'} && ref $target eq 'HASH'
					&& ($target->{'kind'} // '') eq 'person'
					&& defined $target->{'app'} && !ref $target->{'app'} && length $target->{'app'}
					&& &guide_name_normalize($target->{'name'} // '') eq &guide_name_normalize($person_text)) {
					$action->{'app'} = $target->{'app'};
					$action->{'app_uuid'} = $target->{'uuid'} if length($target->{'uuid'} // '');
					$action->{'app_label'} = &guide_target_label($target);
				}
			}
		}
	}
	my %needs = map { $_ => 1 } qw/open_app update stop delete/;
	# "open the music app" is a direct instruction: the app the person named in
	# the question outranks a wrong app the model chose (it once opened
	# Configure for "open the music app"). Only a plain open shape names it.
	if ($a eq 'open_app' && defined $opts{'question'} && !ref $opts{'question'}) {
		my $q = lc "$opts{'question'}";
		$q =~ s/[\x{2018}\x{2019}]/'/g;
		$q =~ s/\s+/ /g;
		$q =~ s/^\s+|\s+$//g;
		$q =~ s/[.!?]+\s*$//;
		$q =~ s/^(?:please\s+|can\s+you\s+|could\s+you\s+|would\s+you\s+|hey\s+\w+[\s,]*\s*)//;
		if ($q =~ /\A(?:open|launch|start)\s+(?:up\s+)?(?:the\s+)?(.+?)(?:\s+(?:app|window))?\z/) {
			my $named = $1;
			$named =~ s/^\s+|\s+$//g;
			if (length $named && lc($named) ne lc($action->{'app'} // '')) {
				my $pick = &guide_resolve_target($named, kind => 'app');
				if (ref $pick eq 'HASH' && $pick->{'ok'} && ref $pick->{'target'} eq 'HASH'
					&& length($pick->{'target'}->{'app'} // '')) {
					$action->{'app'} = $pick->{'target'}->{'app'};
					$action->{'app_uuid'} = $pick->{'target'}->{'uuid'}
						if length($pick->{'target'}->{'uuid'} // '');
					$action->{'app_label'} = &guide_target_label($pick->{'target'});
					return $action;
				}
			}
		}
	}
	my $text = $action->{'app'} || '';
	return $action unless length $text;
	return $action unless $needs{$a} || $a eq 'create' || $a eq 'generate';
	# A short reply to the Guide's own question ("the club one", "1", "no")
	# names a candidate the previous turn already listed. Read that pending
	# choice before resolving this turn's words, which may be only the reply.
	my $conversation = $opts{'conversation'} // '';
	if (length $conversation) {
		my $pending = guide_memory_pending_get($conversation);
		if (ref $pending eq 'HASH') {
			my ($pick, $why) = &_guide_choice_pick($pending, $text);
			$pick = &_guide_choice_pick_from_recall($pending, $conversation, $text)
				if !defined $pick && (($why || '') eq 'unclear');
			if (defined $pick) {
				my $cands = ref $pending->{'candidates'} eq 'ARRAY' ? $pending->{'candidates'} : [];
				my $chosen = $cands->[$pick];
				if (ref $chosen eq 'HASH') {
					my $app = $chosen->{'app'};
					$app = $chosen->{'name'} if !defined $app || ref $app || !length "$app";
					# The stored action is the request the person is answering. When
					# the model repeats the same verb, keep its newly stated arguments
					# (a new time, a changed note) over the stored ones, and keep the
					# stored arguments it did not repeat. A different verb is the
					# model's own action, so only its fields are used.
					my $base = ref $pending->{'action'} eq 'HASH' ? $pending->{'action'} : {};
					my %merged = (($base->{'action'} // '') eq ($action->{'action'} // ''))
						? (%{$base}, %{$action}) : %{$action};
					delete @merged{qw(pending candidates single text turn model thinking app_uuid app_label)};
					$merged{'app'} = "$app" if defined $app && !ref $app && length "$app";
					$merged{'app_uuid'} = "$chosen->{'uuid'}"
						if defined $chosen->{'uuid'} && !ref $chosen->{'uuid'} && length "$chosen->{'uuid'}";
					my $label = (defined $chosen->{'label'} && !ref $chosen->{'label'} && length "$chosen->{'label'}")
						? "$chosen->{'label'}" : &guide_target_label($chosen);
					$merged{'app_label'} = $label if length $label;
					eval { guide_memory_pending_clear($conversation) };
					return \%merged;
				}
			}
			elsif (($why || '') eq 'negative') {
				eval { guide_memory_pending_clear($conversation) };
				return { action => 'say', text => 'Okay.' };
			}
		}
	}
	my $r = &guide_resolve_target($text, kind => 'app');
	if ($r->{'ok'}) {
		$action->{'app'} = $r->{'target'}->{'app'};
		$action->{'app_uuid'} = $r->{'target'}->{'uuid'} if length($r->{'target'}->{'uuid'} || '');
		$action->{'app_label'} = &guide_target_label($r->{'target'});
		return $action;
	}
	if ($a eq 'create' || $a eq 'generate') {
		# create may legitimately name a new app; an ambiguous existing name is
		# still a question, and generate's app is optional.
		my $cands = $r->{'candidates'} || [];
		if ($r->{'reason'} eq 'ambiguous' && @{$cands}) {
			my $ask = &guide_ask_candidates($text, $cands);
			if (length $conversation && @{ $ask->{'candidates'} || [] }) {
				eval {
					guide_memory_pending_set($conversation, {
						question => $opts{'question'} // '',
						action => &_guide_pending_action_copy($action),
						candidates => $ask->{'candidates'},
						single => $ask->{'single'},
						asked_at => &subs::rightNow(),
					});
				};
			}
			return { action => 'ask', text => $ask->{'text'} };
		}
		delete $action->{'app'} if $a eq 'generate';
		return $action;
	}
	# Opening an app we have never seen is allowed to fall through: the client
	# simply does nothing, and an app may exist that the index does not list yet.
	return $action if $a eq 'open_app' && $r->{'reason'} eq 'none';
	my $ask = &guide_ask_candidates($text, $r->{'candidates'} || []);
	if (length $conversation && @{ $ask->{'candidates'} || [] }) {
		eval {
			guide_memory_pending_set($conversation, {
				question => $opts{'question'} // '',
				action => &_guide_pending_action_copy($action),
				candidates => $ask->{'candidates'},
				single => $ask->{'single'},
				asked_at => &subs::rightNow(),
			});
		};
	}
	return { action => 'ask', text => $ask->{'text'} };
}

# The model can answer a short selection with prose ("The second one is the
# club.") or an ask instead of the pending action. When the newest line really
# selects a fresh pending choice, replay the stored action instead of losing the
# turn to words. A model action of any other kind is never overridden.
sub guide_choice_rescue {
	my ($action, %opts) = @_;
	my $conversation = $opts{'conversation'} // '';
	my $text = $opts{'question'} // '';
	return undef unless length $conversation && length $text;
	my $verb = (ref $action eq 'HASH' && defined $action->{'action'}) ? "$action->{'action'}" : '';
	return undef if length $verb && $verb !~ /^(?:say|ask|done)$/;
	my $pending = guide_memory_pending_get($conversation);
	return undef unless ref $pending eq 'HASH';
	my ($pick, $why) = &_guide_choice_pick($pending, $text);
	$pick = &_guide_choice_pick_from_recall($pending, $conversation, $text)
		if !defined $pick && (($why || '') eq 'unclear');
	if (defined $pick) {
		my $cands = ref $pending->{'candidates'} eq 'ARRAY' ? $pending->{'candidates'} : [];
		my $chosen = $cands->[$pick];
		return undef unless ref $chosen eq 'HASH';
		my $base = ref $pending->{'action'} eq 'HASH' ? $pending->{'action'} : {};
		return undef unless length($base->{'action'} // '');
		my %out = %{$base};
		delete @out{qw(pending candidates single text turn model thinking app_uuid app_label)};
		my $app = $chosen->{'app'};
		$app = $chosen->{'name'} if !defined $app || ref $app || !length "$app";
		$out{'app'} = "$app" if defined $app && !ref $app && length "$app";
		$out{'app_uuid'} = "$chosen->{'uuid'}"
			if defined $chosen->{'uuid'} && !ref $chosen->{'uuid'} && length "$chosen->{'uuid'}";
		my $label = (defined $chosen->{'label'} && !ref $chosen->{'label'} && length "$chosen->{'label'}")
			? "$chosen->{'label'}" : &guide_target_label($chosen);
		$out{'app_label'} = $label if length $label;
		eval { guide_memory_pending_clear($conversation) };
		return \%out;
	}
	if (($why || '') eq 'negative') {
		eval { guide_memory_pending_clear($conversation) };
		return { action => 'say', text => 'Okay.' };
	}
	return undef;
}

# The person's own birthday as saved text, or '' when the house holds none.
# The saved list's "Me" line wins; the config value is used only when it is
# not the shipped seed ("Jan. 1 2000 12pm" in config.json, "Oct. 1 2022 5pm"
# in the example). A seed birthday answered "January 1st" to a person born
# in December, and the prompt carried it as fact.
sub guide_own_birthday_text {
	my $dir = eval { &birthday_directory() };
	if (ref $dir eq 'HASH') {
		my $me = $dir->{'me'};
		return $me if defined $me && !ref $me && $me =~ /\S/;
	}
	my $cfg = (ref $config eq 'HASH') ? ($config->{'birthday'} // '') : '';
	return '' unless defined $cfg && !ref $cfg && $cfg =~ /\S/;
	my $norm = lc "$cfg";
	$norm =~ s/\s+/ /g;
	$norm =~ s/^\s+|\s+$//g;
	return '' if $norm eq 'jan. 1 2000 12pm' || $norm eq 'oct. 1 2022 5pm';
	return $cfg;
}

# Days from today (the house zone) to the next month/day, 0 when it is today.
sub _guide_birthday_days_until {
	my ($month, $day) = @_;
	return undef unless defined $month && defined $day
		&& $month =~ /^\d+$/ && $month >= 1 && $month <= 12
		&& $day =~ /^\d+$/ && $day >= 1 && $day <= 31;
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my @lt = localtime(int($now / 1000));
	my $today = eval { Time::Local::timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) };
	my $cand = eval { Time::Local::timelocal(0, 0, 0, $day, $month - 1, $lt[5]) };
	if (defined $today && defined $cand && $cand < $today) {
		$cand = eval { Time::Local::timelocal(0, 0, 0, $day, $month - 1, $lt[5] + 1) };
	}
	$restore->() if ref $restore eq 'CODE';
	return undef unless defined $today && defined $cand;
	return int(($cand - $today) / 86400);
}

# "December 23" and the day count for a saved birthday text, or undef when
# the text does not resolve to a month and day.
sub _guide_birthday_when {
	my ($text) = @_;
	return undef unless defined $text && !ref $text && $text =~ /\S/;
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $ms = eval { &resolve_when($text, $now) };
	if (!defined $ms || $ms !~ /^-?\d+$/) {
		my $t = eval { str2time($text) };
		$ms = (defined $t) ? $t * 1000 : undef;
	}
	return undef unless defined $ms && $ms =~ /^-?\d+$/;
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my @lt = localtime(int($ms / 1000));
	$restore->() if ref $restore eq 'CODE';
	my $days = &_guide_birthday_days_until($lt[4] + 1, $lt[3]);
	return undef unless defined $days;
	my @month = qw(January February March April May June July August September October November December);
	return { days => $days, month => $month[$lt[4]], day => $lt[3] };
}

sub _guide_birthday_line {
	my ($label, $when) = @_;
	my $on = $when->{'month'} . ' ' . $when->{'day'};
	return "$label is today, on $on." if $when->{'days'} == 0;
	return "$label is tomorrow, on $on." if $when->{'days'} == 1;
	return "$label is in $when->{'days'} days, on $on.";
}

# The birthday shapes the model kept answering from the seed config or by
# miscounting ("how many days til christmas" was out by two; "my birthday is
# december 23rd" was noted in words and saved nowhere):
#   "my birthday is <date>"                 - save it, then say the count
#   "how many days until my birthday"       - the saved date, counted here
#   "how many days until <name>'s birthday" - the saved directory, counted
#   "how many days til christmas"           - December 25, counted here
# Anything else, and any birthday the house does not hold, returns undef so
# the model keeps the turn.
sub guide_birthday_intent {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $raw = "$question";
	my $low = lc $raw;
	$low =~ s/[\x{2018}\x{2019}]/'/g;
	$low =~ s/[?!]+\s*$//;
	$low =~ s/^\s+|\s+$//g;
	if ($low =~ /\bmy\s+birthday\s+is\s+(.+)$/) {
		my $date_text = $1;
		$date_text =~ s/^\s+|\s+$//g;
		$date_text =~ s/[.!]+\s*$//;
		return undef unless length $date_text;
		my $when = &_guide_birthday_when($date_text);
		return undef unless ref $when eq 'HASH';
		my $existing = eval { &subs::setting_grabber({ app => 'me', setting => 'birthdays' }) };
		$existing = '' unless defined $existing && !ref $existing;
		my @lines = grep { /\S/ && !/^\s*me\s*=/i } split /\n/, $existing;
		push @lines, 'Me = ' . $date_text;
		# A failed save must not be reported as noted.
		my $saved = eval { &subs::setting_setter({ app => 'me', setting => 'birthdays', value => join("\n", @lines) }) };
		return undef unless $saved;
		return {
			action => 'say', final => 1, saved => 1,
			text => 'Noted - your birthday is ' . $when->{'month'} . ' ' . $when->{'day'}
				. '. That is ' . ($when->{'days'} == 0 ? 'today.' : $when->{'days'} == 1 ? 'tomorrow.' : 'in ' . $when->{'days'} . ' days.'),
		};
	}
	my $what;
	if ($low =~ /\bhow\s+many\s+days?\s+(?:until|til|till|to)\s+(.+)$/) {
		$what = $1;
	}
	elsif ($low =~ /\bdays?\s+(?:until|til|till)\s+(christmas|my\s+birthday)\s*$/) {
		$what = $1;
	}
	return undef unless defined $what && length $what;
	$what =~ s/^\s+|\s+$//g;
	if ($what =~ /\bchristmas\b/) {
		my $days = &_guide_birthday_days_until(12, 25);
		return undef unless defined $days;
		return { action => 'say', final => 1,
			text => &_guide_birthday_line('Christmas', { days => $days, month => 'December', day => 25 }) };
	}
	if ($what =~ /\bmy\s+birthday\b/) {
		my $when = &_guide_birthday_when(&guide_own_birthday_text());
		return undef unless ref $when eq 'HASH';
		return { action => 'say', final => 1,
			text => &_guide_birthday_line('Your birthday', $when) };
	}
	if ($raw =~ /(.+?)['\x{2019}]s\s+birthday\s*[?!]*\s*$/i) {
		my $name = $1;
		$name =~ s/^\s+|\s+$//g;
		$name =~ s/^(?:how\s+many\s+days?\s+(?:until|til|till|to)\s+)//i;
		$name =~ s/^\s+|\s+$//g;
		# The saved directory is the only source here: a name the house does
		# not hold stays with the model rather than a guessed date.
		my $ms = eval { &saved_birthday_ms($name) };
		return undef unless defined $ms && $ms =~ /^-?\d+$/;
		my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
		my @lt = localtime(int($ms / 1000));
		$restore->() if ref $restore eq 'CODE';
		my $when = &_guide_birthday_when(sprintf('%04d-%02d-%02d', $lt[5] + 1900, $lt[4] + 1, $lt[3]));
		return undef unless ref $when eq 'HASH';
		my $label = join(' ', map { ucfirst lc $_ } split /\s+/, $name);
		return { action => 'say', final => 1,
			text => &_guide_birthday_line($label . "'s birthday", $when) };
	}
	return undef;
}

sub guide_alias_remove {
	my ($alias, $app_key) = @_;
	my $key = &guide_name_normalize($alias);
	return { ok => 0, text => 'No alias named.' } unless length $key;
	my $found = 0;
	# the People window removes a chip from one construct's row: only that row is
	# touched, so the same word on another construct survives
	my $only = (defined $app_key && length $app_key) ? &subs::unformat_name($app_key) : '';
	my $aka = &guide_aka_read();
	foreach my $app ( keys %{$aka} ) {
		next if length $only && $app ne $only;
		my @tokens = @{ $aka->{$app} || [] };
		my @keep = grep { &guide_name_normalize($_) ne $key } @tokens;
		next if scalar @keep == scalar @tokens;
		$found = 1;
		&subs::db_query('delete from settings where app=? and setting=?', $app, 'aka');
		&subs::setting_setter({ app => $app, setting => 'aka', device => 'all', value => join(',', @keep) }) if @keep;
	}
	my $map = &guide_aliases_read();
	if (exists $map->{$key} && (!length $only || ($map->{$key}->{'app'} || '') eq $only)) {
		delete $map->{$key};
		&guide_aliases_write($map);
		$found = 1;
	}
	return { ok => 0, text => 'I did not know "' . $alias . '".' } unless $found;
	return { ok => 1, text => 'Forgot "' . $alias . '".' };
}

sub guide_name_distance {
	my ($a, $b) = @_;
	return 0 if $a eq $b;
	return length($a) if !length($b);
	return length($b) if !length($a);
	my @prev = (0 .. length($b));
	for my $i ( 1 .. length($a) ) {
		my @cur = ($i);
		my $ca = substr($a, $i - 1, 1);
		for my $j ( 1 .. length($b) ) {
			my $cost = $ca eq substr($b, $j - 1, 1) ? 0 : 1;
			my $v = $prev[$j] + 1;
			$v = $cur[$j - 1] + 1 if $cur[$j - 1] + 1 < $v;
			$v = $prev[$j - 1] + $cost if $prev[$j - 1] + $cost < $v;
			push @cur, $v;
		}
		@prev = @cur;
	}
	return $prev[-1];
}

# A spoken or typed name a word or two from the house's own name: "Sufjahn
# Stevens" for "Sufjan Stevens", "podcst" for "Podcast". The words are compared
# with Damerau-Levenshtein (an adjacent swap is one slip of the tongue), each
# query word must land on its own target word, and the answer is a 0..1 score
# so the caller can demand a clear winner. Short words only match spelled the
# same, and a different word count is never "near" - two names are being
# compared, not two phrases searched.
sub guide_name_near_score {
	my ($query, $candidate) = @_;
	$query = '' unless defined $query && !ref $query;
	$candidate = '' unless defined $candidate && !ref $candidate;
	my $norm = sub {
		my $s = lc($_[0] // '');
		$s =~ s/&/ and /g;
		$s =~ s/[^a-z0-9]+/ /g;
		$s =~ s/^\s+|\s+$//g;
		$s =~ s/\s+/ /g;
		return $s;
	};
	my $qn = $norm->($query);
	my $cn = $norm->($candidate);
	return 0 unless length $qn && length $cn;
	return 1 if $qn eq $cn;
	my @qt = grep { length } split / /, $qn;
	my @ct = grep { length } split / /, $cn;
	return 0 unless @qt && scalar @qt == scalar @ct;
	my $edits_of = sub {
		my ($a, $b) = @_;
		return 0 if $a eq $b;
		my ($la, $lb) = (length $a, length $b);
		return 99 if $la < 3 || $lb < 3;
		return 99 if abs($la - $lb) > 2;
		my @d;
		for my $i ( 0 .. $la ) { $d[$i][0] = $i; }
		for my $j ( 0 .. $lb ) { $d[0][$j] = $j; }
		for my $i ( 1 .. $la ) {
			for my $j ( 1 .. $lb ) {
				my $cost = substr($a, $i - 1, 1) eq substr($b, $j - 1, 1) ? 0 : 1;
				my $v = $d[$i - 1][$j] + 1;
				my $ins = $d[$i][$j - 1] + 1;
				my $sub = $d[$i - 1][$j - 1] + $cost;
				$v = $ins if $ins < $v;
				$v = $sub if $sub < $v;
				if ($i > 1 && $j > 1
					&& substr($a, $i - 1, 1) eq substr($b, $j - 2, 1)
					&& substr($a, $i - 2, 1) eq substr($b, $j - 1, 1)) {
					my $tr = $d[$i - 2][$j - 2] + 1;
					$v = $tr if $tr < $v;
				}
				$d[$i][$j] = $v;
			}
		}
		return $d[$la][$lb];
	};
	# pair the words by their closest spelling first
	my @pair;
	for my $i ( 0 .. $#qt ) {
		for my $j ( 0 .. $#ct ) {
			push @pair, [ $i, $j, $edits_of->($qt[$i], $ct[$j]) ];
		}
	}
	@pair = sort { $a->[2] <=> $b->[2] || $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @pair;
	my (%used_q, %used_c);
	my ($edits, $chars) = (0, 0);
	foreach my $p ( @pair ) {
		next if $used_q{$p->[0]} || $used_c{$p->[1]};
		$used_q{$p->[0]} = 1;
		$used_c{$p->[1]} = 1;
		my $d = $p->[2];
		return 0 if $d > 2;
		my $lq = length $qt[$p->[0]];
		my $lc = length $ct[$p->[1]];
		my $longest = $lq > $lc ? $lq : $lc;
		return 0 if $longest >= 3 && (1 - $d / $longest) < 0.75;
		$edits += $d;
		$chars += $longest;
	}
	return 0 unless scalar(keys %used_q) == scalar(@qt);
	return $chars ? (1 - $edits / $chars) : 0;
}

sub guide_target_label {
	my ($cand) = @_;
	return '' unless ref $cand eq 'HASH';
	my $name = $cand->{'name'} || $cand->{'app'} || '';
	my $kind = $cand->{'kind'} || 'app';
	my $label = $kind eq 'app' ? 'app' : $kind;
	$label = $cand->{'construct'} if ($kind ne 'person' && ($cand->{'construct'} || '') ne '');
	# an imported construct says whose it is, so two Gardens in different houses
	# are told apart in the question rather than by an opaque local key
	$label .= ' from ' . $cand->{'house_name'} if $cand->{'foreign'} && ($cand->{'house_name'} || '') ne '';
	if ($cand->{'memberships'} && @{ $cand->{'memberships'} }) {
		return $name . ' (' . $label . ': ' . join(', ', @{ $cand->{'memberships'} }) . ')';
	}
	return $name . ' (' . $label . ')';
}

# The long-standing aka convention: a settings row on the app itself, with a
# comma-separated list of other words for it ("21" for policy 21, "zzz" for
# sleep). It predates the Guide and is already used by setting_initializer, so
# the resolver reads it too; a taught alias for an app is written here.
sub guide_aka_read {
	my $rows = eval { &subs::db_query("select app, value from settings where setting='aka'")->hashes } || [];
	my %map;
	foreach my $row ( @{$rows} ) {
		my $app = $row->{'app'} || '';
		next unless length $app;
		foreach my $token ( split /,/, ($row->{'value'} || '') ) {
			$token =~ s/^\s+|\s+$//g;
			next unless length $token;
			push @{ $map{$app} }, $token;
		}
	}
	return \%map;
}

sub guide_ask_candidates {
	my ($text, $candidates) = @_;
	my @all = @{ $candidates || [] };
	my $top = @all ? $all[0]->{'score'} : 0;
	# Only the real contenders: an exact tie, or the same prefix tier. A fuzzy
	# "misc" beside "music" is not something to ask the person about.
	my @contenders = grep { ref $_ eq 'HASH' && $_->{'score'} >= $top - 10 } @all;
	my $more = scalar(@contenders) > 4;
	my @shown;
	foreach my $cand (@contenders) {
		last if @shown >= 4;
		my %copy = %{$cand};
		$copy{'label'} = &guide_target_label($cand);
		push @shown, \%copy;
	}
	my $ask_text = defined $text ? "$text" : '';
	return { action => 'ask', text => 'I do not know "' . $ask_text . '" yet.', candidates => [], single => 0 }
		unless @shown;
	# One contender is a yes/no question: the person can answer "yes" or "no"
	# instead of repeating the name.
	return { action => 'ask', text => 'Did you mean ' . $shown[0]->{'label'} . '?', candidates => \@shown, single => 1 }
		if @shown == 1;
	my @numbered;
	foreach my $i (0 .. $#shown) {
		push @numbered, ($i + 1) . ') ' . $shown[$i]->{'label'};
	}
	my $question = 'Which one did you mean: ' . join('; ', @numbered) . '?';
	$question .= ' (or name the one you mean)' if $more;
	return { action => 'ask', text => $question, candidates => \@shown, single => 0 };
}

# A shallow copy of the action the Guide is holding open while it asks which
# name the person meant. Only scalars survive: the model's own bookkeeping and
# the question's own fields must not ride along into the next turn.
sub _guide_pending_action_copy {
	my ($action) = @_;
	return {} unless ref $action eq 'HASH';
	my %copy;
	foreach my $key (keys %{$action}) {
		my $val = $action->{$key};
		next if ref $val;
		$copy{$key} = $val;
	}
	delete @copy{qw(model thinking turn pending candidates single text raw)};
	return \%copy;
}

# Read a reply to the Guide's own list of names. Returns the zero-based index
# of the candidate the person chose and an empty reason, (0, '') for a yes to a
# one-candidate question, (undef, 'negative') for a no, or (undef, 'unclear')
# when nothing or more than one thing matches. It never guesses.
sub _guide_choice_pick {
	my ($pending, $text) = @_;
	return (undef, 'unclear') unless ref $pending eq 'HASH';
	my $candidates = ref $pending->{'candidates'} eq 'ARRAY' ? $pending->{'candidates'} : [];
	my $count = scalar @{$candidates};
	return (undef, 'unclear') unless $count;
	my $single = $pending->{'single'} ? 1 : 0;
	my $raw = defined $text ? "$text" : '';
	$raw = lc $raw;
	$raw =~ s/^\s+|\s+$//g;
	$raw =~ s/[.!?,;:]+$//;
	$raw =~ s/^\s+|\s+$//g;
	return (undef, 'unclear') unless length $raw;
	# The person often opens with "yes, ..." or "I mean ..."; drop those before
	# reading the rest, so "yes, the club one" still names the club.
	my $rest = $raw;
	my @lead = ('i mean', 'yes', 'yeah', 'ok', 'okay', 'sure', 'please');
	my $stripped = 1;
	while ($stripped) {
		$stripped = 0;
		$rest =~ s/^\s*[,.!;:]+//;
		$rest =~ s/^\s+//;
		foreach my $word (@lead) {
			if ($rest =~ /^\Q$word\E\b[\s,;:]*/i) {
				$rest =~ s/^\Q$word\E\b[\s,;:]*//i;
				$stripped = 1;
				last;
			}
		}
	}
	$rest =~ s/^\s+|\s+$//g;
	# A one-candidate question is a yes/no: "yes" takes it, "no" cancels.
	if ($single) {
		my $neg = length $rest ? $rest : $raw;
		if ($neg =~ /^(?:no|nope|nah|neither|not\s+that|not\s+it|wrong|cancel|forget\s+it|never\s+mind)\b/i) {
			return (undef, 'negative');
		}
		my $yes = length $rest ? $rest : $raw;
		if (!length $yes
			|| $yes =~ /^(?:yes|yeah|yep|sure|correct|right|that\s+one|do\s+it|go\s+ahead|please|ok|okay)\b/i) {
			return (0, '');
		}
	}
	# Numbered and ordinal answers: "1", "#2", "the second", "option 3 one".
	my %ORD = (
		'1' => 1, 'one' => 1, 'first' => 1, '1st' => 1,
		'2' => 2, 'two' => 2, 'second' => 2, '2nd' => 2,
		'3' => 3, 'three' => 3, 'third' => 3, '3rd' => 3,
		'4' => 4, 'four' => 4, 'fourth' => 4, '4th' => 4,
	);
	my $ord = $rest;
	$ord =~ s/^\s+//;
	foreach (1 .. 3) {
		$ord =~ s/^#\s*//;
		last unless $ord =~ s/^(?:the|number|no\.?|option|choice)\s+//i;
	}
	$ord =~ s/^\s+//;
	if ($ord =~ /^(1st|2nd|3rd|4th|first|second|third|fourth|one|two|three|four|1|2|3|4)(?:\s+(?:one|choice|option))?\.?$/i) {
		my $n = $ORD{ lc $1 };
		return ($n - 1, '') if defined $n && $n >= 1 && $n <= $count;
	}
	# "the club one" / "the app one"/ "the garden one": drop the article and
	# the trailing "one", then read the word as a kind, a construct, or a name.
	my $phrase = $rest;
	$phrase =~ s/^\s+//;
	$phrase =~ s/^the\s+//i;
	$phrase =~ s/\s+(?:one|choice|option)\s*$//i;
	$phrase =~ s/\s+$//;
	my @kind_hit;
	if ($phrase =~ /^([A-Za-z_]+)$/) {
		my $word = lc $1;
		foreach my $i (0 .. $#{$candidates}) {
			my $cand = $candidates->[$i];
			next unless ref $cand eq 'HASH';
			my $kind = lc($cand->{'kind'} // '');
			my $construct = lc($cand->{'construct'} // '');
			push @kind_hit, $i if $kind eq $word || $construct eq $word;
		}
	}
	return ($kind_hit[0], '') if @kind_hit == 1;
	return (undef, 'unclear') if @kind_hit > 1;
	# An exact or unambiguous prefix name, read on the whole reply and on the
	# cleaned phrase so "the garden one" still finds Garden.
	my @queries = ($rest);
	push @queries, $phrase if length $phrase && $phrase ne $rest;
	foreach my $q (@queries) {
		my $query = &guide_name_normalize($q);
		next unless length $query;
		my (@exact, @prefix);
		foreach my $i (0 .. $#{$candidates}) {
			my $cand = $candidates->[$i];
			next unless ref $cand eq 'HASH';
			my %stems;
			foreach my $key (qw(app name construct label)) {
				my $val = $cand->{$key};
				next if !defined $val || ref $val || !length "$val";
				my $stem = &guide_name_normalize($val);
				$stems{$stem} = 1 if length $stem;
			}
			my $exact = grep { $_ eq $query } keys %stems;
			my $prefix = 0;
			if (length($query) >= 3) {
				foreach my $stem (keys %stems) {
					if (index($stem, $query) == 0) { $prefix = 1; last; }
				}
			}
			push @exact, $i if $exact;
			push @prefix, $i if $prefix && !$exact;
		}
		return ($exact[0], '') if @exact == 1;
		return (undef, 'unclear') if @exact > 1;
		return ($prefix[0], '') if @prefix == 1;
		return (undef, 'unclear') if @prefix > 1;
	}
	return (undef, 'unclear');
}

# A reply the short-choice reader could not place ("the one from yesterday")
# is matched against the turns a named period recalls. A candidate is taken only
# when exactly one of its app/name needles occurs in that recall; zero or more
# than one stays unclear, so the house never guesses.
sub _guide_choice_pick_from_recall {
	my ($pending, $conversation, $text) = @_;
	return undef unless ref $pending eq 'HASH';
	return undef unless defined $conversation && length $conversation;
	my $query = &subs::memory_recall_query(defined $text ? $text : '');
	return undef unless $query->{'explicit'} || @{ $query->{'entities'} || [] };
	my $recalled = &guide_memory_recall($conversation, $text, {
		now => &subs::rightNow(),
		limit => 12,
		cap => 12,
		exclude_recent => 0,
		exclude_uuids => [ grep { defined && length } ($pending->{'turn_uuid'} // '') ],
	});
	return undef unless ref $recalled eq 'ARRAY' && @$recalled;
	my $hay = join ' ', map {
		my $row = $_;
		join ' ', map {
			(defined $row->{$_} && !ref $row->{$_}) ? &guide_name_normalize("$row->{$_}") : ''
		} qw(question answer topic window_app)
	} grep { ref $_ eq 'HASH' } @$recalled;
	return undef unless length $hay;
	my $candidates = ref $pending->{'candidates'} eq 'ARRAY' ? $pending->{'candidates'} : [];
	my @hit;
	foreach my $i (0 .. $#$candidates) {
		my $cand = $candidates->[$i];
		next unless ref $cand eq 'HASH';
		my $found = 0;
		foreach my $key (qw(app name)) {
			my $val = $cand->{$key};
			next if !defined $val || ref $val;
			my $needle = &guide_name_normalize("$val");
			next unless length $needle;
			if (index($hay, $needle) >= 0) { $found = 1; last; }
		}
		push @hit, $i if $found;
	}
	return $hit[0] if @hit == 1;
	return undef;
}

sub guide_name_normalize {
	my ($text) = @_;
	my $s = lc(defined $text ? $text : '');
	$s =~ s/[^\p{L}\p{N}]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/^(?:the|my|a|an)\s+//;
	$s =~ s/\s+//g;
	return $s;
}

# Common English given-name families: every spelling/diminutive in a row
# canonicalizes to the same token, so "jimmy eastman", "jim eastman" and
# "james eastman" all name the same person. Keep one canonical per row and do
# not reuse a token in two rows (last row would silently win).
my %GUIDE_NICKNAME_CANON;
{
	foreach my $family (
		[ james => qw(james jim jimmy jimmie jamie jem) ],
		[ robert => qw(robert bob bobby rob robbie robby bert) ],
		[ william => qw(william bill billy will willy willie liam) ],
		[ michael => qw(michael mike mikey mick mickey) ],
		[ david => qw(david dave davey davy) ],
		[ stephen => qw(stephen steven steve stevie) ],
		[ daniel => qw(daniel dan danny) ],
		[ thomas => qw(thomas tom tommy tomie) ],
		[ joseph => qw(joseph joe joey jo) ],
		[ christopher => qw(christopher chris topher) ],
		[ patrick => qw(patrick pat patty paddy) ],
		[ katherine => qw(katherine catherine kathryn katharine kate katie kathy kath kat cathy cate katy) ],
		[ elizabeth => qw(elizabeth liz lizzie lizzy beth betty eliza bess bessie betsy) ],
		[ susan => qw(susan suzanne sue susie suzy suzie) ],
		[ alexander => qw(alexander alexandra alex xander lex) ],
		[ andrew => qw(andrew andy drew) ],
		[ anthony => qw(anthony tony) ],
		[ benjamin => qw(benjamin ben benny bennie) ],
		[ charles => qw(charles charlie chuck chas chaz) ],
		[ edward => qw(edward ed eddie eddy ted teddy ned) ],
		[ frederick => qw(frederick fred freddie freddy) ],
		[ henry => qw(henry hank hal) ],
		[ john => qw(john johnny jack) ],
		[ jonathan => qw(jonathan jon jonny) ],
		[ matthew => qw(matthew matt matty) ],
		[ nicholas => qw(nicholas nicolas nick nicky) ],
		[ peter => qw(peter pete) ],
		[ richard => qw(richard rich rick ricky dick richie) ],
		[ ronald => qw(ronald ron ronnie) ],
		[ samuel => qw(samuel sam sammy) ],
		[ timothy => qw(timothy tim timmy) ],
		[ raymond => qw(raymond ray) ],
		[ gregory => qw(gregory greg gregg) ],
		[ kenneth => qw(kenneth ken kenny) ],
		[ lawrence => qw(lawrence larry laurie) ],
		[ margaret => qw(margaret maggie meg peggy marge margie madge) ],
		[ patricia => qw(patricia trish trisha patsy tricia) ],
		[ deborah => qw(deborah deb debbie debby) ],
		[ barbara => qw(barbara barb barbie) ],
		[ jennifer => qw(jennifer jen jenny jenn) ],
		[ jessica => qw(jessica jess jessie) ],
		[ rebecca => qw(rebecca becky becca reba) ],
		[ victoria => qw(victoria vicky vicki tori torie) ],
		[ christine => qw(christine christina) ],
		[ stephanie => qw(stephanie steph steffi) ],
		[ zachary => qw(zachary zach zack zac) ],
		[ abigail => qw(abigail abby abbey abbie) ],
		[ allison => qw(allison alison allie ally) ],
		[ caroline => qw(caroline carolyn carol carrie) ],
		[ dorothy => qw(dorothy dot dottie) ],
		[ gerald => qw(gerald jerry gerry) ],
		[ jacob => qw(jacob jake) ],
		[ joshua => qw(joshua josh) ],
		[ nathan => qw(nathan nate) ],
		[ nathaniel => qw(nathaniel) ],
		[ oliver => qw(oliver ollie) ],
		[ philip => qw(philip phillip phil) ],
		[ russell => qw(russell russ) ],
		[ theresa => qw(theresa teresa terry tess tessa) ],
		[ maxwell => qw(maxwell max) ],
		[ vincent => qw(vincent vince vinny) ],
		[ walter => qw(walter walt wally) ],
		[ eugene => qw(eugene gene) ],
		[ francis => qw(francis frank frankie) ],
		[ louis => qw(louis lou louie) ],
		[ martin => qw(martin marty) ],
		[ leonard => qw(leonard leo len lenny) ],
		[ arthur => qw(arthur art artie) ],
		[ douglas => qw(douglas doug) ],
		[ donald => qw(donald don donnie) ],
		[ pamela => qw(pamela pam) ],
		[ cynthia => qw(cynthia cindy) ],
		[ sandra => qw(sandra sandy) ],
		[ virginia => qw(virginia ginny) ],
		[ judith => qw(judith judy) ],
	) {
		my ($canon, @names) = @{$family};
		$GUIDE_NICKNAME_CANON{$_} = $canon for @names;
	}
}

# The normalized forms of a spoken or typed name: the literal normalized form
# first (existing behavior), then the token-canonicalized form where known
# nicknames/diminutives are replaced by their family name ("jimmy eastman" ->
# "jameseastman"). Returns a list in list context and an arrayref in scalar
# context; duplicates and empty strings are dropped.
sub guide_name_variants {
	my ($text) = @_;
	my @out;
	my %seen;
	my $add = sub {
		my ($value) = @_;
		return unless defined $value && length $value;
		return if $seen{$value}++;
		push @out, $value;
	};
	$add->(&guide_name_normalize($text));
	my $flat = lc(defined $text ? $text : '');
	$flat =~ s/[^\p{L}\p{N}]+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	my @tokens = grep { length } split /\s+/, $flat;
	shift @tokens if @tokens > 1 && $tokens[0] =~ /^(?:the|my|a|an)$/;
	if (@tokens) {
		my @canon = map { $GUIDE_NICKNAME_CANON{$_} // $_ } @tokens;
		$add->(join('', @canon));
	}
	return wantarray ? @out : \@out;
}

# A rough English phonetic key for a spoken or typed name: what a name sounds
# like rather than how it is spelled. Speech-to-text hears a name the same way
# across spellings ("anzupgo" arrives as "Anzuko", "ends up go" or "and zup
# go"), so the key collapses the common spelling pairs and every vowel run.
# The key is never an identity by itself: callers compare keys with
# guide_name_distance and accept only a clear, unique match.
sub guide_name_phonetic {
	my ($text) = @_;
	my $s = &guide_name_normalize($text);
	return '' unless length $s;
	$s =~ s/^kn/n/;
	$s =~ s/^wr/r/;
	$s =~ s/^gn/n/;
	$s =~ s/^ps/s/;
	$s =~ s/ph/f/g;
	$s =~ s/ght/t/g;
	$s =~ s/ck/k/g;
	$s =~ s/qu/kw/g;
	$s =~ s/x/ks/g;
	$s =~ s/wh/w/g;
	$s =~ s/gh//g;
	$s =~ s/q/k/g;
	$s =~ s/z/s/g;
	$s =~ s/c(?=[eiy])/s/g;
	$s =~ s/c/k/g;
	$s =~ s/g(?=[eiy])/j/g;
	$s =~ s/(.)\1+/$1/g;
	$s =~ s/[aeiouy]/a/g;
	$s =~ s/a+/a/g;
	return $s;
}

# How many sounds apart two names are: the edit distance of their phonetic
# keys, or undef when either key is too short to say anything. Two keys from
# different opening sounds never match, and the budget is two sounds only for
# longer names, so a short name cannot drift into an unrelated word.
sub guide_name_sounds {
	my ($a, $b) = @_;
	my $pa = &guide_name_phonetic($a);
	my $pb = &guide_name_phonetic($b);
	return undef unless length($pa) >= 5 && length($pb) >= 5;
	# Names are short; a long transcript is not a sound comparison to pay for.
	return undef if length($pa) > 64 || length($pb) > 64;
	return undef unless substr($pa, 0, 1) eq substr($pb, 0, 1);
	my $la = length $pa;
	my $lb = length $pb;
	return undef if abs($la - $lb) > 3;
	my $long = $la > $lb ? $la : $lb;
	my $limit = $long >= 7 ? 2 : 1;
	my $d = &guide_name_distance($pa, $pb);
	return $d <= $limit ? $d : undef;
}

sub guide_aliases_write {
	my ($map) = @_;
	return 0 unless ref $map eq 'HASH';
	&subs::setting_setter({ app => '__president', setting => 'aliases', device => 'all', value => encode_json($map) });
	return 1;
}

# ---- names and identity -----------------------------------------------------
# A name is not an identity. "music" can mean the Music app or a club called
# Music, and two people can both be called John Smith. Resolution returns a
# ranked set of candidates and only acts when one is clearly ahead; anything
# else is handed back as a question, never guessed.
# A person's own words for a thing: "zzz" for sleep, "js" for John Smith.
# One synced map of normalized word -> target, so every machine understands the
# same aliases. The target is stored by identity (kind + uuid + app) as well as
# by name, so a rename does not break the alias.
sub guide_aliases_read {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'aliases', device => 'all' }) } || '';
	my $map = eval { decode_json($raw) } || {};
	return ref $map eq 'HASH' ? $map : {};
}

# The person's behavioural rules for the Guide: a short "follow this" sentence
# with the words that should call it up. Stored as one synced list under
# __president/guide_rules, the same way the runtime verbs are, so every machine
# follows the same rules. The prompt (help.pl) only ever carries the rules whose
# words occur in the current turn, so the list can grow without costing tokens on
# an unrelated question.
#
# An entry is {"match":["coordinates","latitude"],"rule":"...", "app":"", "when":""}.
# `app` names a window the rule belongs to; `when` is a note the person said.
sub guide_rules_read {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_rules', device => 'all' }) } || '';
	my $rows = eval { decode_json($raw) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my @out;
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		next unless ref $r->{'match'} eq 'ARRAY';
		my @match;
		foreach my $w ( @{ $r->{'match'} } ) {
			next unless defined $w;
			$w = "$w";
			$w =~ s/^\s+|\s+$//g;
			push @match, substr($w, 0, 60) if length $w;
		}
		next unless @match;
		my $rule = defined $r->{'rule'} ? "$r->{'rule'}" : '';
		$rule =~ s/\s+/ /g;
		$rule =~ s/^\s+|\s+$//g;
		next unless length $rule;
		my $when = defined $r->{'when'} ? "$r->{'when'}" : '';
		$when =~ s/\s+/ /g;
		$when =~ s/^\s+|\s+$//g;
		push @out, {
			match => \@match,
			rule => substr($rule, 0, 300),
			app => (defined $r->{'app'} ? "$r->{'app'}" : ''),
			when => substr($when, 0, 120),
		};
	}
	return \@out;
}

sub guide_rules_write {
	my ($rows) = @_;
	return 0 unless ref $rows eq 'ARRAY';
	&subs::setting_setter({ app => '__president', setting => 'guide_rules', device => 'all', value => encode_json($rows) });
	return 1;
}

# The stable name of a rule's trigger words: trimmed, lowercased, deduplicated
# and sorted, so "Music, play" and "play music" are the same rule. It is the
# key the ledger uses to decide that a suggestion has already been accepted or
# dismissed.
sub guide_rule_signature {
	my ($match) = @_;
	my @match;
	if (ref $match eq 'ARRAY') {
		@match = @{$match};
	}
	elsif (defined $match && length "$match") {
		(my $s = "$match") =~ s/^\s+|\s+$//g;
		@match = split /[,\s]+/, $s;
	}
	my (%seen, @words);
	foreach my $w ( @match ) {
		next unless defined $w;
		$w = "$w";
		$w =~ s/^\s+|\s+$//g;
		next unless length $w;
		$w = lc substr($w, 0, 60);
		next if $seen{$w}++;
		push @words, $w;
	}
	return join('|', sort @words);
}

# The suggestions a person has turned down. An array of normalized match
# signatures under __president/guide_rule_dismissed, read whole and capped, so a
# candidate that was dismissed stops appearing on the next fetch.
sub guide_rule_dismissed_read {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_rule_dismissed', device => 'all' }) } || '';
	my $rows = eval { decode_json($raw) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my (%seen, @out);
	foreach my $s ( @{$rows} ) {
		next unless defined $s && length "$s";
		$s = "$s";
		$s =~ s/^\s+|\s+$//g;
		next unless length $s;
		$s = substr($s, 0, 400);
		next if $seen{$s}++;
		push @out, $s;
	}
	@out = sort @out;
	@out = @out[ @out - 200 .. $#out ] if @out > 200;
	return \@out;
}

sub guide_rule_dismissed_write {
	my ($rows) = @_;
	return 0 unless ref $rows eq 'ARRAY';
	my (%seen, @out);
	foreach my $s ( @{$rows} ) {
		next unless defined $s && length "$s";
		$s = "$s";
		$s =~ s/^\s+|\s+$//g;
		next unless length $s;
		$s = substr($s, 0, 400);
		next if $seen{$s}++;
		push @out, $s;
	}
	@out = sort @out;
	@out = @out[ @out - 200 .. $#out ] if @out > 200;
	&subs::setting_setter({ app => '__president', setting => 'guide_rule_dismissed', device => 'all', value => encode_json(\@out) });
	return 1;
}

# Turn down one suggestion. `what` is the candidate's signature (`a|b|c`), its
# match array, or a comma/space list of words. The signature is what is kept.
sub guide_rule_dismiss {
	my ($what) = @_;
	my $sig;
	if (ref $what eq 'ARRAY') {
		$sig = &guide_rule_signature($what);
	}
	elsif (defined $what && length "$what") {
		(my $s = "$what") =~ s/^\s+|\s+$//g;
		my @parts = split /\|/, $s;
		$sig = @parts > 1 ? &guide_rule_signature(\@parts) : &guide_rule_signature($s);
	}
	return { ok => 0, text => 'Tell me which suggestion to dismiss.' } unless defined $sig && length $sig;
	my $rows = &guide_rule_dismissed_read();
	my %seen = map { $_ => 1 } @{$rows};
	push @{$rows}, $sig unless $seen{$sig}++;
	&guide_rule_dismissed_write($rows);
	return { ok => 1, text => 'Dismissed.' };
}

# Remember one rule. `match` is the words that call it up (an array or a
# comma-separated string); `rule` is one short sentence. A rule with the same
# set of trigger words replaces the old one, so saying it twice does not stack.
sub guide_rule_remember {
	my ($match, $rule, $app, $when) = @_;
	my @match;
	if (ref $match eq 'ARRAY') {
		@match = @{$match};
	}
	elsif (defined $match && length "$match") {
		@match = split /\s*,\s*/, "$match";
	}
	foreach my $w ( @match ) {
		$w = defined $w ? "$w" : '';
		$w =~ s/^\s+|\s+$//g;
	}
	@match = grep { length } map { substr($_, 0, 60) } @match;
	@match = @match[0 .. 7] if scalar @match > 8;
	my $r = defined $rule ? "$rule" : '';
	$r =~ s/\s+/ /g;
	$r =~ s/^\s+|\s+$//g;
	return { ok => 0, text => 'Tell me the words that should call up the rule.' } unless @match;
	return { ok => 0, text => 'Tell me the rule in one short sentence.' } unless length $r;
	$r = substr($r, 0, 300);
	my $scope_app = defined $app ? "$app" : '';
	$scope_app =~ s/^\s+|\s+$//g;
	my $note = defined $when ? "$when" : '';
	$note =~ s/\s+/ /g;
	$note =~ s/^\s+|\s+$//g;
	my $rows = &guide_rules_read();
	my $sig = &guide_rule_signature(\@match);
	my @keep = grep { &guide_rule_signature($_->{'match'}) ne $sig } @{ $rows };
	my $entry = { match => \@match, rule => $r };
	$entry->{'app'} = substr($scope_app, 0, 120) if length $scope_app;
	$entry->{'when'} = substr($note, 0, 120) if length $note;
	push @keep, $entry;
	&guide_rules_write(\@keep);
	return { ok => 1, text => 'Remembered: ' . $r };
}

# Forget one rule, by a trigger word or by its position (1 is the first).
sub guide_rule_forget {
	my ($which) = @_;
	$which = $which->[0] if ref $which eq 'ARRAY' && @{ $which };
	my $rows = &guide_rules_read();
	return { ok => 0, text => 'There are no rules to forget.' } unless @{ $rows };
	my $removed;
	if (defined $which && "$which" =~ /^\s*\d+\s*$/) {
		my $i = "$which" + 0;
		$i = 0 if $i < 1;
		$i -= 1 if $i >= 1;
		if ($i >= 0 && $i < scalar @{ $rows }) {
			$removed = splice(@{ $rows }, $i, 1);
		}
	}
	else {
		my $want = defined $which ? lc "$which" : '';
		$want =~ s/^\s+|\s+$//g;
		if (length $want) {
			my @keep;
			foreach my $r ( @{ $rows } ) {
				my $hit = 0;
				foreach my $w ( @{ $r->{'match'} } ) {
					my $lw = lc $w;
					$hit = 1 if $lw eq $want || index($lw, $want) >= 0 || index($want, $lw) >= 0;
				}
				if ($hit && !$removed) { $removed = $r; next; }
				push @keep, $r;
			}
			@{ $rows } = @keep;
		}
	}
	return { ok => 0, text => 'I could not find that rule.' } unless $removed;
	&guide_rules_write($rows);
	return { ok => 1, text => 'Forgot the rule: ' . $removed->{'rule'} };
}

# Whether a remembered rule waives the Confirmation Requirement for one app.
# The executor asks this by app slug. A rule scopes to an app through its own
# `app` field (matched case-insensitively); an empty field is inferred from the
# rule's words, so the app slug must appear in its sentence or trigger words as a
# whole word ("Music" waives music, never market). The rule must also say, in
# words, to go without asking - a rule that merely names the app or its volume
# does not turn the tick off. Bounded and never evals the rule text.
sub guide_rule_confirmation_waived($app) {
	my $want = defined $app ? lc "$app" : '';
	$want =~ s/^\s+|\s+$//g;
	return 0 unless length $want;
	my $quoted = quotemeta $want;
	my $word = qr/(?<![a-z0-9_])$quoted(?![a-z0-9_])/i;
	my $waives = qr/(?:\b(?:without|no|don'?t|do\s+not|never)\b[^.]{0,80}\bconfirm|\bconfirm\b[^.]{0,40}\b(?:off|no|never)\b)/i;
	foreach my $r ( @{ &guide_rules_read() } ) {
		my $name = defined $r->{'app'} ? lc "$r->{'app'}" : '';
		$name =~ s/^\s+|\s+$//g;
		next if length $name && $name ne $want;
		my $text = defined $r->{'rule'} ? $r->{'rule'} : '';
		my @match = ref $r->{'match'} eq 'ARRAY' ? @{ $r->{'match'} } : ();
		next unless join(' ', $text, @match) =~ $word;
		return 1 if $text =~ $waives;
	}
	return 0;
}

# Spoken numbers in a time: the model often hands back "tomorrow at nine",
# which Date::Parse cannot read. The words are folded to digits before the
# day-word reader and the fallback parse see them.
my %GUIDE_WORD_NUMBER = (
	one => 1, two => 2, three => 3, four => 4, five => 5, six => 6,
	seven => 7, eight => 8, nine => 9, ten => 10, eleven => 11, twelve => 12,
	thirteen => 13, fourteen => 14, fifteen => 15, sixteen => 16,
	seventeen => 17, eighteen => 18, nineteen => 19, twenty => 20,
	thirty => 30, forty => 40, fifty => 50,
);

# Date::Parse reads some weekday names but not "next", and a named weekday with
# no hour should keep the present time of day rather than a time it was not given.
my %GUIDE_WEEKDAY = (
	sunday => 0, monday => 1, tuesday => 2, wednesday => 3,
	thursday => 4, friday => 5, saturday => 6,
);

sub guide_resolve_when($when) {
	my $now = &subs::rightNow();
	return $now unless defined $when && length $when;
	return $when + 0 if $when =~ /^\d{10,}$/;
	my $spoken = $when;
	$spoken =~ s{\b(one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty)\b}{$GUIDE_WORD_NUMBER{lc $1}}ge;
	my $s = lc $spoken;
	$s =~ s/^\s+|\s+$//g;
	# the browser's helpResolveWhen takes "in 3 hours"; a spoken reminder uses
	# the same shape, and str2time would not read it
	if ($s =~ /^in\s+(\d+)\s*(minute|min|hour|hr|day|week)s?$/) {
		my ($n, $u) = ($1, $2);
		my $mult = ($u =~ /^min/) ? 60000 : ($u =~ /^h/) ? 3600000 : ($u =~ /^d/) ? 86400000 : 604800000;
		return $now + $n * $mult;
	}
	return $now if $s eq 'now';
	# "today 3pm", "tomorrow" and a written date are the person's calendar, not
	# the box's UTC: parse them in the configured house zone, as the clock and the
	# day-bounds helper do.
	my $restore_zone = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	# "next tuesday at 3pm", "monday", "this friday around 9": the next
	# occurrence of the weekday, at the written hour, or at the present time of
	# day when no hour is given. Read here, in the house zone, because str2time
	# does not read "next" and would keep a time it was not given.
	if ($s =~ /^(next|this)?\s*(monday|tuesday|wednesday|thursday|friday|saturday|sunday)(?:\s+(?:at|around|about|by)\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?)?$/) {
		my ($modifier, $word, $hour, $min, $ap) = ($1, $2, $3, $4, $5);
		my @d = localtime($now / 1000);
		my ($h, $mi, $sec) = ($d[2], $d[1], $d[0]);
		my $has_time = 0;
		if (defined $hour) {
			($h, $mi, $sec) = ($hour + 0, ($min // 0) + 0, 0);
			$h += 12 if defined $ap && lc($ap) eq 'pm' && $h < 12;
			$h = 0   if defined $ap && lc($ap) eq 'am' && $h == 12;
			$has_time = 1;
		}
		my $ahead = ($GUIDE_WEEKDAY{$word} - $d[6] + 7) % 7;
		# A weekday named without an hour means the next one, not "now" when
		# today already is that weekday.
		$ahead = 7 if $ahead == 0 && !$has_time;
		my $epoch = eval { int(POSIX::mktime($sec, $mi, $h, $d[3] + $ahead, $d[4], $d[5])) };
		# a named hour already behind us today means the same weekday next week
		if (defined $epoch && $has_time && $epoch * 1000 <= $now) {
			$epoch = eval { int(POSIX::mktime($sec, $mi, $h, $d[3] + $ahead + 7, $d[4], $d[5])) };
		}
		if (defined $epoch) {
			$restore_zone->() if ref $restore_zone eq 'CODE';
			return $epoch * 1000;
		}
	}
	# Date::Parse reads a written date but not "tomorrow at 9am"; the shared
	# resolver reads the day-words, so let it answer those in the same house zone.
	my $dayword = ($s =~ /^(?:yesterday|today|tonight|tomorrow|tom)\b/)
		? eval { &subs::resolve_when($spoken, $now) } : undef;
	my $t = eval { str2time($spoken) };
	$restore_zone->() if ref $restore_zone eq 'CODE';
	return $dayword if defined $dayword;
	return $t * 1000 if $t;
	# neither the day-words, the weekday reader nor Date::Parse could read it:
	# ask the time machine's own resolver (the interface behind /manager/ago), in
	# time-only mode so resolving a phrase can never write an appointment.
	my $machine = eval { &Manager::time_machine_read($spoken, $now, 1, 1) };
	return $machine if defined $machine && $machine > 0;
	return $now;
}

# The Guide's `remind` tool speaks to the associate through a Clock
# notification: the browser cannot read the house zone, so the when is resolved
# here and the client is handed the Clock timer's own action. An explicit
# kind=appointment, or a moment the timer cannot hold, keeps the appointment +
# Clock-alarm path.
sub guide_remind_action($action) {
	return $action unless ref $action eq 'HASH' && (($action->{'action'}) // '') eq 'remind';
	return $action if lc($action->{'kind'} // '') eq 'appointment';
	my $when = $action->{'when'} // '';
	my $ts = length $when ? eval { &guide_resolve_when($when) } : 0;
	my $ahead = ($ts || 0) - &subs::rightNow();
	return $action unless $ahead >= 1000 && $ahead <= 359_999_000;
	my $text = $action->{'text'} // $action->{'title'} // '';
	my %params = (action => 'start', at => int($ts), label => $text, kind => 'notification');
	my $silent = (($action->{'silent'} // '') =~ /^(?:1|true|yes)$/i) ? 1 : 0;
	$params{'silent'} = 1 if $silent;
	# A turn may ask for a chime with no voice, or words with no chime; carry
	# both flags to the timer, which owns the delivery decision.
	for my $flag (qw(chime speak)) {
		next unless exists $action->{$flag} && !ref $action->{$flag};
		my $v = $action->{$flag};
		if ($v =~ /^(?:1|true|yes|on)$/i) { $params{$flag} = 1; }
		elsif ($v =~ /^(?:0|false|no|off)$/i) { $params{$flag} = 0; }
	}
	my $app = $action->{'app'};
	$params{'app'} = $app if defined $app && !ref $app && length $app;
	my $machines = $action->{'machines'};
	$machines = join(',', @{$machines}) if ref $machines eq 'ARRAY';
	$params{'machines'} = $machines if defined $machines && !ref $machines && length $machines;
	return { action => 'app', app => 'clock', do => 'timer', params => \%params };
}

# The time expression in a sentence. A model may hand back a Clock notification
# action with an epoch it computed; that arithmetic is not reliable, so the
# server finds the words it was asked about and resolves them instead. The
# longest phrase wins, and the patterns are the shapes a spoken reminder uses.
sub guide_time_phrase($text) {
	my $t = lc(defined $text ? $text : '');
	$t =~ s/\s+/ /g;
	my $num = qr/(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty)/;
	my $hour = qr/(?:\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)/;
	return $1 if $t =~ /\b(in\s+$num\s*(?:seconds?|secs?|minutes?|mins?|hours?|hrs?|days?|weeks?))\b/;
	if ($t =~ /\bfor\s+($num)\s*(seconds?|secs?|minutes?|mins?|hours?|hrs?)\b/) {
		my ($n, $u) = ($1, $2);
		$u = $u =~ /^sec/ ? 'seconds' : $u =~ /^h/ ? 'hours' : 'minutes';
		return "in $n $u";
	}
	return $1 if $t =~ /\b(in\s+an?\s+hour)\b/;
	return 'in 1 hour' if $t =~ /\bfor\s+an?\s+hour\b/;
	return 'in 30 minutes' if $t =~ /\bhalf\s+an\s+hour\b/;
	return $1 if $t =~ /\b((?:today|tonight|tomorrow|tom)\b(?:\s+(?:at|around|about|by)\s+$hour(?::\d{2})?\s*(?:am|pm)?)?)/;
	return $1 if $t =~ /\b((?:next\s+)?(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b(?:\s+(?:at|around|about|by)\s+$hour(?::\d{2})?\s*(?:am|pm)?)?)/;
	return $1 if $t =~ /\b(?:at\s+)?($hour(?::\d{2})?\s*(?:am|pm))\b/;
	return '';
}

# A Clock notification's time comes from the server, never from the model's
# epoch arithmetic. A `remind` becomes the timer action (guide_remind_action); an
# app clock/timer notification keeps its when or relative length, and an epoch is
# replaced by the words in the person's sentence. No readable time is a question,
# not a guess.
sub guide_notification_action($action, $text) {
	return $action unless ref $action eq 'HASH';
	my $verb = $action->{'action'} // '';
	return &guide_remind_action($action) if $verb eq 'remind';
	return $action unless $verb eq 'app'
		&& (($action->{'app'} // '') eq 'clock')
		&& (($action->{'do'} // '') eq 'timer');
	my $params = ref $action->{'params'} eq 'HASH' ? { %{ $action->{'params'} } } : {};
	my $notification = (($params->{'kind'} // '') eq 'notification')
		|| length($params->{'silent'} // '') || length($params->{'machines'} // '')
		|| exists $params->{'chime'} || exists $params->{'speak'};
	# A chime/speak choice the model carried survives the server-owned time
	# correction; only the time is replaced below.
	for my $flag (qw(chime speak)) {
		next unless exists $params->{$flag} && !ref $params->{$flag};
		my $v = $params->{$flag};
		if ($v =~ /^(?:1|true|yes|on)$/i) { $params->{$flag} = 1; }
		elsif ($v =~ /^(?:0|false|no|off)$/i) { $params->{$flag} = 0; }
	}
	my $ask = $notification ? 'When should I set that notification?' : 'When should I set that timer?';
	my $relative = grep { defined $params->{$_} && "$params->{$_}" =~ /^[1-9]\d*$/ } qw(seconds minutes hours);
	my $phrase;
	my $resolves_ahead = sub {
		$phrase = &guide_time_phrase($text);
		my $ts = length $phrase ? eval { &guide_resolve_when($phrase) } : 0;
		my $ahead = ($ts || 0) - &subs::rightNow();
		return ($ahead >= 1000 && $ahead <= 359_999_000) ? 1 : 0;
	};
	if (defined $params->{'when'} && length "$params->{'when'}") {
		my $ts = eval { &guide_resolve_when($params->{'when'}) } || 0;
		my $ahead = $ts - &subs::rightNow();
		return { action => 'ask', text => $ask } unless $ahead >= 1000 && $ahead <= 359_999_000;
		delete $params->{'at'};
	}
	elsif ($relative) {
		delete $params->{'at'};
	}
	elsif (exists $params->{'at'} || $notification) {
		return { action => 'ask', text => $ask } unless $resolves_ahead->();
		delete $params->{'at'};
		$params->{'when'} = $phrase;
	}
	$params->{'kind'} = 'notification' if $notification && (($params->{'kind'} // '') ne 'notification');
	$action->{'params'} = $params;
	return $action;
}

# Record a handoff to a human: the Guide says what it cannot answer and names
# the person, and the turn's outcome becomes `handoff`. It never impersonates,
# never guesses and writes no appointment; the ledger row is the record.
sub guide_handoff {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $to = (defined $opts->{'to'} && !ref $opts->{'to'}) ? "$opts->{'to'}" : '';
	$to =~ s/^\s+|\s+$//g;
	my $reason = (defined $opts->{'reason'} && !ref $opts->{'reason'}) ? "$opts->{'reason'}" : '';
	$reason =~ s/[\x00-\x1f\x7f]+/ /g;
	$reason =~ s/\s+/ /g;
	$reason =~ s/^\s+|\s+$//g;
	$reason = substr($reason, 0, 200);
	my $label = '';
	if (!length $to || $to =~ /^(?:the\s+)?principal$/i || $to =~ /^(?:me|myself)$/i) {
		my $me = eval { &subs::voice_funnel_self_app() } || '';
		$label = length $me ? &subs::format_name($me) : &subs::ui('the principal');
	}
	else {
		my $app = eval { &subs::health_person_app(&subs::unformat_name($to)) } || '';
		$label = length $app ? &subs::format_name($app) : substr($to, 0, 80);
	}
	my $speech = length $reason
		? "This one needs $label, not me: $reason. Please take it to them."
		: "This one needs $label, not me. Please take it to them.";
	return { ok => 1, outcome => 'handoff', to => $label, speech => $speech };
}

# ---- the Guide's turn ledger -------------------------------------------------
# One row per answer: the question, the answer (or the error), the model and how
# long it took, and - for an acting turn - the verb it chose and what came back.
# The thumbs attach to this row's uuid, so a verdict names the exact turn it is
# about instead of a snapshot of words. The rows sync like every other table, so
# the phone and the laptop learn from the same run. Everything here is bounded:
# a read caps its limit and a prune removes at most one batch.

my $GUIDE_TURN_RECENT_MAX = 200;
my $GUIDE_TURN_PRUNE_BATCH = 5000;
my $GUIDE_LESSONS_MAX = 5;
my $GUIDE_LESSONS_CHARS = 1200;
my $GUIDE_LESSONS_Q = 200;
my $GUIDE_LESSONS_A = 400;

# Ask every active peer to pull now, because a guide turn just landed here
# and peers otherwise learn of it at the next scheduled sync pass (a laptop
# turn was still invisible on the dev box minutes later). Throttled to once
# per ten seconds per machine and always forked: dialling peers must never
# stall the turn that wrote the row. A peer that needs the rows sets its own
# remote_nudge on receipt and pulls on its next utility tick.
sub guide_rows_announce_now {
	my $now = eval { &subs::rightNow() };
	return 0 unless defined $now && $now =~ /^\d+$/;
	my $last = eval { &subs::cache_get({ app => '__president', context => 'guide_rows_announce', subcontext => 'pending' }) } || 0;
	return 0 if $last && $now - $last < 10000;
	eval { &subs::cache_set({ app => '__president', context => 'guide_rows_announce', subcontext => 'pending', warranty => '-1d' }, $now) };
	my $forked = eval { &subs::subprocessor(sub {
		eval {
			Mojo::IOLoop->reset;
			&subs::remote_available_announce();
		};
	}, { name => 'guide rows availability' }) };
	return $forked ? 1 : 0;
}

# The verbs whose observation *is* the answer: once one of these succeeds the
# client stops its step loop and speaks the observation instead of asking the
# model for another action. `find`, `lookup`, `open_app`, `play_music`,
# `show_place`, `media`, `page` and `capabilities` may need a following step, and
# every write does, so none of them is terminal. `capabilities` is a lookup: the
# model reads its catalogue and then answers in its own words or runs the action
# it found; marking it terminal spoke the raw tool list and cut off that second
# step. The screen's verb route and the voice turn both need the same judgement -
# the voice turn caches a terminal read answer the way the screen does - so the
# list has one home here rather than a copy in each caller.
my %GUIDE_TERMINAL_READ = map { $_ => 1 } qw(
	money records recall travel weather history person place measure agenda task note brief where_when data
	screen_context
	inventory_query warehouse_query budget_query accounting_query market_query email_query gallery_query
	news_query store_query office_query music_query people_query travel_query appointments_query
	studio_query synth_query phone_query chat_query embedded_query folders_query network_query health_query
	security_query sound_query notifications_query stage_query ide_query power_query clock_query workspace_query
);

# The Guide/voice one-call capability lookup (slice 13): prefer the
# jawnql-service JawncodeIndex bridge through AgentTools' loaded
# jawncode_index_lookup_best (best capability plus compiled plan in one
# call). With a jawnqld socket configured (misc/minion_jawnql_socket or
# JAWNQL_SOCKET) the bridge is the Opcode::Jawncode socket client; without
# one, or when the service declines or errors, the local snapshot answers.
# An unloaded index is absent, never an error (the same rule as
# help.pl's _jawncode_index_call).
sub guide_capability_lookup {
	my ($query, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless $_subs_provides->('jawncode_index_lookup_best');
	my $hit = eval { &subs::jawncode_index_lookup_best($query, $opts) };
	return ref $hit eq 'HASH' ? $hit : undef;
}

# Leaf/hub split for the capability index (docs/jawnql.md decision 24): callers
# pass role => 'leaf' (or device_class => 'mobile'/'leaf') with recent_ms and a
# hub coderef to jawncode_index_lookup_best through guide_capability_lookup's
# opts; a leaf answers only recent rows (withheld reported on the hit) and asks
# the hub for deep lookups, while role => 'hub' serves the full index.

# The Guide/voice read-plan call site (slice 13): Opcode::Jawncode op 2 over
# the configured socket, falling back to the local snapshot's read rows.
sub guide_capability_read {
	my ($query, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless $_subs_provides->('jawncode_index_read');
	my $out = eval { &subs::jawncode_index_read($query, $opts) };
	return ref $out eq 'HASH' ? $out : undef;
}

# The Guide/voice program call site (slice 13): Opcode::Jawncode op 3 over
# the configured socket, falling back to the local compiled-program VM. The
# Perl policy layer decides the write allow/confirm lists from the existing
# sources (%CAPABILITY_POLICY, Guide/Coding confirmation decisions, the
# __president guide_confirm setting and waived per-app rules) and dispatches
# any confirmed write capability through the existing Perl app-route layer
# (Manager::app_action_execute); the crate stays a closed allow-list.
sub guide_capability_program {
	my ($source, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return undef unless $_subs_provides->('jawncode_index_program');
	my $out = eval { &subs::jawncode_index_program($source, $opts) };
	return ref $out eq 'HASH' ? $out : undef;
}

sub guide_terminal_read {
	my ($verb) = @_;
	return 0 unless defined $verb && !ref $verb && length $verb;
	return $GUIDE_TERMINAL_READ{$verb} ? 1 : 0;
}

# The verbs that change the house. A successful one drops every cached read
# answer, since the house the answer spoke about just moved. A read is never
# here; `app` covers a write through an app action (a read through one is rare and
# dropping the cache for it only costs a model turn).
my %GUIDE_WRITE_ACTION = map { $_ => 1 } qw(
	app create update delete promote discard stop page browser remote remind schedule
	generate undo request_tool program accessibility_action
);

sub guide_write_action {
	my ($verb) = @_;
	return 0 unless defined $verb && !ref $verb && length $verb;
	return $GUIDE_WRITE_ACTION{$verb} ? 1 : 0;
}

# The associate's "Speak the replies" response types. A Guide turn's reply is
# one of four kinds: an answer to a question the person asked (a read, prose or
# summary), an action confirmation (music, a window or screen change, an app
# write), a question back to the person (a choice or confirmation), or an error.
# Only answers, questions and errors are spoken by default; action
# confirmations stay silent unless the person ticks Actions in the associate's
# configuration. The switches live beside assistant_speech as
# assistant_speech_<kind>, so the typed associate and the desktop wake listener
# read the same setting.
our %GUIDE_SPEECH_DEFAULT_KIND = (
	answer   => 1,
	action   => 0,
	question => 1,
	error    => 1,
);

my %GUIDE_RESPONSE_ANSWER = map { $_ => 1 } qw(
	say help find lookup weather history person place note task measure agenda recall
	travel records media brief capabilities translate_languages data
	inventory_query warehouse_query budget_query accounting_query market_query
	email_query gallery_query news_query store_query office_query music_query
	people_query travel_query appointments_query studio_query synth_query
	phone_query chat_query embedded_query folders_query network_query
	health_query security_query sound_query notifications_query stage_query
	ide_query power_query clock_query workspace_query screen_context
	house_environment where_when funnel new_conversation last_question
);

my %GUIDE_RESPONSE_ACTION = map { $_ => 1 } qw(
	play_music open_app close_app open_url close_windows open_gallery show_place
	window video
	translate translate_page page remote volume generate create remind update
	delete promote discard undo stop schedule program accessibility_action
	request_tool app_host alias unalias remember_rule forget_rule feel
);

# Which kind of reply a Guide turn produced. $action may be the voice brain's
# result hash (action => verb, said, staged, error, app_action, ...) or a verb
# name; $result may carry the executor outcome when the verb was passed alone.
sub guide_response_kind {
	my ($action, $result) = @_;
	$result = {} unless ref $result eq 'HASH';
	my $verb = '';
	if (ref $action eq 'HASH') {
		$verb = lc(defined $action->{'action'} ? "$action->{'action'}" : '');
		$result = $action unless %$result;
	}
	elsif (defined $action && !ref $action) {
		$verb = lc "$action";
	}
	# A held write or a question is asking the person for an answer.
	return 'question' if $result->{'confirm'}
		|| (defined $result->{'staged'} && $result->{'staged'} ne '')
		|| ($result->{'outcome'} // '') eq 'staged';
	my $app_result = ref $result->{'app_action'} eq 'HASH' ? $result->{'app_action'} : {};
	return 'question' if $app_result->{'confirm'}
		|| (defined $app_result->{'staged'} && $app_result->{'staged'} ne '');
	# An error is the sentence the person needs to hear even with Actions off.
	return 'error' if $result->{'error'}
		|| ($result->{'outcome'} // '') eq 'failed'
		|| (ref $result->{'app_action'} eq 'HASH'
			&& defined $result->{'app_action'}{'ok'} && !$result->{'app_action'}{'ok'});
	return 'question' if $verb eq 'ask' || $verb eq 'refused';
	if ($verb eq 'app') {
		my $kind = $app_result->{'kind'} // $result->{'kind'} // '';
		return ($kind eq 'read') ? 'answer' : 'action';
	}
	return 'answer' if $verb eq 'say' || $GUIDE_RESPONSE_ANSWER{$verb};
	return 'action' if $verb eq 'done' || $GUIDE_RESPONSE_ACTION{$verb};
	return 'answer';
}

# The global Guide speech mute ("Please don't say anything", "Mute yourself
# ongoing", "Speak your replies again"). It lives in the synced __president
# settings beside the response types, so a spoken mute holds on every surface
# and every machine until the person asks for replies again.
sub guide_speech_muted {
	my $value = eval {
		&subs::setting_grabber({ app => '__president', setting => 'assistant_speech_muted', device => 'all' })
	};
	return (defined $value && !ref $value && $value =~ /^(?:on|1|yes|true)$/i) ? 1 : 0;
}

sub guide_speech_mute_set {
	my ($on) = @_;
	$on = $on ? 1 : 0;
	my $saved = eval {
		&subs::setting_setter({
			app => '__president', setting => 'assistant_speech_muted',
			device => 'all', value => $on ? 'on' : 'off',
		})
	};
	# Turning the global mute on stops the reply that is speaking now too.
	eval { &subs::say_mute() } if $on;
	return $saved ? 1 : 0;
}

# Whether the associate's response-type switch speaks this kind. An unset
# switch uses the defaults above, so an upgrade leaves action confirmations
# silent without touching the house's saved settings.
sub guide_speech_allowed {
	my ($kind) = @_;
	return 0 if &guide_speech_muted();
	$kind = lc(defined $kind ? "$kind" : '');
	$kind = 'answer' unless exists $GUIDE_SPEECH_DEFAULT_KIND{$kind};
	my $value = eval {
		&subs::setting_grabber({ app => '__president', setting => 'assistant_speech_' . $kind, device => 'all' })
	};
	return $GUIDE_SPEECH_DEFAULT_KIND{$kind} ? 1 : 0
		unless defined $value && !ref $value && length $value;
	return ($value =~ /^(?:off|0|no|false)$/i) ? 0 : 1;
}

# The whole answer-type table, for the desktop listener's ask response.
sub guide_speech_kinds {
	my %kinds;
	foreach my $kind ( qw(answer action question error) ) {
		$kinds{$kind} = &guide_speech_allowed($kind) ? 1 : 0;
	}
	return \%kinds;
}

# A Guide or voice reply never reads the database back at length. The model is
# asked to stay brief, but a deterministic list or an over-long answer can still
# arrive here; keep it to roughly two short sentences at a sentence or clause
# boundary so no word is cut in half.
my $GUIDE_REPLY_MAX = 320;
sub guide_reply_trim {
	my ($text, $max) = @_;
	$max = $GUIDE_REPLY_MAX unless defined $max && $max >= 40;
	return '' unless defined $text && !ref $text;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text if length($text) <= $max;
	my $cut = substr($text, 0, $max);
	my $min = int($max * 0.55);
	my $out;
	if ($cut =~ /^(.*[.!?])(?=\s|$)/s && length($1) >= $min) {
		$out = $1;
	}
	elsif ($cut =~ /^(.*[;:])(?=\s|$)/s && length($1) >= $min) {
		$out = $1;
	}
	else {
		$cut =~ s/\s+\S*$//;
		$out = $cut;
	}
	$out =~ s/\s+$//g;
	$out =~ s/[.;:,!?]+$//;
	return length($out) ? $out . '...' : substr($text, 0, $max - 3) . '...';
}

# Insert one completed turn and return its uuid. `action_args` is stored with
# every value that could be a private payload removed: a page fill or a lookup
# query keeps only its keys, and a value under a key that names a credential is
# replaced. The row is stamped with a timestamp so prune and recent can order it
# without relying on the insert's own clock.
sub guide_turn_open {
	my ($turn) = @_;
	$turn = {} unless ref $turn eq 'HASH';
	my $uuid = (defined $turn->{'uuid'} && length $turn->{'uuid'})
		? $turn->{'uuid'} : &subs::random_string_creator(15);
	my $now = &subs::rightNow();
	my $verb = lc($turn->{'action'} // '');
	my $args_json;
	my $args = $turn->{'action_args'};
	if (defined $args && length $args) {
		my $decoded = ref $args ? $args : eval { decode_json $args };
		if (ref $decoded eq 'HASH') {
			my %clean;
			foreach my $key ( sort keys %{$decoded} ) {
				my $value = $decoded->{$key};
				if ($verb eq 'page' || $verb eq 'lookup' || $key =~ /password|credential|token|secret/i) {
					$clean{$key} = '[redacted]';
				}
				elsif (ref $value) {
					# a nested argument is still a payload; keep its key, not its shape
					$clean{$key} = '[structured]';
				}
				else {
					$clean{$key} = defined $value ? "$value" : '';
				}
			}
			$args_json = encode_json \%clean;
		}
		else {
			# an argument list we cannot read is a payload we cannot redact
			$args_json = encode_json { value => '[redacted]' };
		}
	}
	my %row = (
		uuid => $uuid,
		timestamp => (defined $turn->{'timestamp'} && length $turn->{'timestamp'}) ? $turn->{'timestamp'} : $now,
		device => defined $turn->{'device'} ? $turn->{'device'} : &subs::device_setter(),
		person => (defined $turn->{'person'} && !ref $turn->{'person'} && length $turn->{'person'})
			? substr("$turn->{'person'}", 0, 255) : undef,
		conversation => defined $turn->{'conversation'} ? substr("$turn->{'conversation'}", 0, 255) : undef,
		surface => defined $turn->{'surface'} ? substr("$turn->{'surface'}", 0, 25) : undef,
		topic => defined $turn->{'topic'} ? substr("$turn->{'topic'}", 0, 255) : undef,
		window_app => defined $turn->{'window_app'} ? substr("$turn->{'window_app'}", 0, 255) : undef,
		question => $turn->{'question'},
		answer => $turn->{'answer'},
		action => defined $turn->{'action'} ? substr("$turn->{'action'}", 0, 50) : undef,
		action_args => $args_json,
		action_ok => defined $turn->{'action_ok'} ? ($turn->{'action_ok'} ? '1' : '0') : undef,
		action_app => defined $turn->{'action_app'} ? substr("$turn->{'action_app'}", 0, 255) : undef,
		action_result_uuid => defined $turn->{'action_result_uuid'} ? substr("$turn->{'action_result_uuid'}", 0, 255) : undef,
		verdict => defined $turn->{'verdict'} ? ($turn->{'verdict'} ? '1' : '0') : undef,
		verdict_at => $turn->{'verdict_at'},
		outcome => defined $turn->{'outcome'} ? substr("$turn->{'outcome'}", 0, 25) : undef,
		outcome_at => $turn->{'outcome_at'},
		model => defined $turn->{'model'} ? substr("$turn->{'model'}", 0, 255) : undef,
		fallback => defined $turn->{'fallback'} ? substr("$turn->{'fallback'}", 0, 255) : undef,
		latency_ms => defined $turn->{'latency_ms'} ? "$turn->{'latency_ms'}" : undef,
		path => defined $turn->{'path'} ? substr("$turn->{'path'}", 0, 25) : undef,
		cache_hit => defined $turn->{'cache_hit'} ? ($turn->{'cache_hit'} ? '1' : '0') : undef,
		rescue => defined $turn->{'rescue'} ? substr("$turn->{'rescue'}", 0, 25) : undef,
		error => $turn->{'error'},
	);
	my $inserted = &subs::db_insert('guide_turn', \%row);
	return undef unless $inserted;
	# A feeling the person states to the Guide is a self-report, noted in Health
	# the way the window and the voice path write one. Only the Guide window's
	# own turns: the voice path already records its spoken feelings, and an
	# embedded panel is a different surface with its own person.
	if (($row{'surface'} // '') eq 'act') {
		eval { &subs::health_guide_feel({
			question => $row{'question'},
			conversation => $row{'conversation'},
			surface => $row{'surface'},
			timestamp => $row{'timestamp'},
		}) };
	}
	# The ledger row is the archive; this little object is the prompt's view of
	# it. Update it after the row lands, so a failed insert leaves no focus.
	my %note = %{$turn};
	$note{'timestamp'} = $row{'timestamp'}
		if !defined $note{'timestamp'} || !length $note{'timestamp'};
	eval { &guide_memory_note($uuid, \%note) };
	eval { guide_rows_announce_now() };
	return $uuid;
}

# ---- conversation memory -------------------------------------------------
# The Guide's working memory for one conversation. The full archive stays in
# guide_turn; this object holds only the prompt's view of it (focus, referents,
# a bounded recent window). It is a per-device __president setting beside the
# named conversation, so a phone and a laptop keep their own view of a thread.

my $GUIDE_MEMORY_PREFIX = 'guide_memory_';
my $GUIDE_MEMORY_MAX_KEY = 80;

# The conversations that are the ambient Guide chat rather than a thread the
# person named and opened. Only these are keyed by who the person is talking to.
my $GUIDE_AMBIENT_CONVERSATIONS = { '' => 1, thejawn_bubble => 1, help => 1, assistant => 1 };

# The character the Guide is wearing right now. The stored choice is a
# house-wide setting; Shuffle resolves to this slot's avatar so a thread follows
# the character the person is actually talking to. When an app is in front and
# app hosts are on, that app's character wins over the house choice.
sub guide_active_character {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $app = (defined $opts->{'app'} && !ref $opts->{'app'}) ? "$opts->{'app'}" : '';
	if (length $app) {
		my $enabled = eval { &subs::guide_app_hosts_enabled() };
		if ($enabled) {
			my $host = eval { &subs::guide_app_host_for($app) };
			return $host if defined $host && !ref $host && length $host;
		}
	}
	my $raw = &subs::guide_character_setting('guide_character');
	my $id = eval { &subs::guide_character_normalize($raw) } // 'jawn';
	$id = eval { &subs::guide_character_shuffle_id() } || 'jawn' if $id eq 'shuffle';
	return $id;
}

# The canonical key for a Guide conversation. An ambient chat (the desktop
# bubble, an acting turn with no named conversation) belongs to the character
# and to the person, so Jawn and Strawbeery keep separate threads and two people
# on one device do not share one. A named conversation is a thread the person
# opened by name, so it keeps its name.
sub guide_conversation_key {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $base = defined $opts->{'base'} ? "$opts->{'base'}" : '';
	$base =~ s/^\s+|\s+$//g;
	return substr($base, 0, $GUIDE_MEMORY_MAX_KEY)
		if length $base && !$GUIDE_AMBIENT_CONVERSATIONS->{$base};
	my $character = (defined $opts->{'character'} && !ref $opts->{'character'}
		&& length $opts->{'character'}) ? "$opts->{'character'}"
		: &guide_active_character({ app => $opts->{'app'} });
	$character = lc $character;
	if ($character eq 'shuffle') {
		my $resolved = &guide_active_character({ app => $opts->{'app'} });
		$character = lc(defined $resolved && !ref $resolved ? "$resolved" : 'jawn');
	}
	$character =~ s/[^a-z0-9_]//g;
	$character = 'jawn' unless length $character;
	my $who = '';
	my $person = $opts->{'person'} // '';
	if (defined $person && !ref $person && length $person) {
		$person =~ s/[^A-Za-z0-9_-]//g;
		$who = 'person:' . $person if length $person;
	}
	unless (length $who) {
		my $device = (defined $opts->{'device'} && !ref $opts->{'device'} && length $opts->{'device'})
			? "$opts->{'device'}" : &subs::device_setter();
		if (defined $device && !ref $device) {
			$device =~ s/[^A-Za-z0-9_-]//g;
			$who = 'device:' . $device if length $device;
		}
	}
	$who = 'device:unknown' unless length $who;
	return substr('character:' . $character . ':' . $who, 0, $GUIDE_MEMORY_MAX_KEY);
}

# Before the per-character key the ambient bubble was one literal conversation,
# thejawn_bubble: its archive rows and its working memory live under that name.
# An ambient key minted by the upgrade therefore has an older thread behind it,
# and the readers below carry that thread across rather than starting blank. A
# named conversation has no legacy thread, so it is its own legacy key and they
# never look anywhere else. The fallback is the same for every character and
# every device, because the old thread was one conversation.
#
# The carry-over is a one-time upgrade courtesy, not a permanent inheritance: a
# legacy thread that went quiet longer ago than $GUIDE_LEGACY_MAX_DAYS is not
# the conversation this person is having, so it is not replayed into every new
# character or device key forever. The old rows and the old memory row stay
# where they are (house data is never silently destroyed); the readers simply
# stop looking at them, and the new key starts clean. The limit is read from
# __president/guide_legacy_max_days when set so a house can narrow it and a test
# can move the clock; a malformed or non-positive value falls back to the
# constant.
my $GUIDE_LEGACY_AMBIENT  = 'thejawn_bubble';
my $GUIDE_LEGACY_ASSISTANT = 'assistant';
my $GUIDE_LEGACY_MAX_DAYS = 365;
my $GUIDE_DAY_MS          = 86_400_000;

sub guide_legacy_conversation_key {
	my ($conversation) = @_;
	my $key = defined $conversation ? "$conversation" : '';
	$key =~ s/^\s+|\s+$//g;
	return $GUIDE_LEGACY_AMBIENT if $key =~ /^character:/;
	return $key;
}

# Both old ambient names are behind a character key: the bubble used
# thejawn_bubble and the base Guide panel used assistant before they shared one
# thread. Readers merge the panel's old turns into the ambient history so a
# person who talked to the panel keeps that conversation.
sub guide_legacy_conversation_keys {
	my ($conversation) = @_;
	my $key = defined $conversation ? "$conversation" : '';
	$key =~ s/^\s+|\s+$//g;
	return ($GUIDE_LEGACY_AMBIENT, $GUIDE_LEGACY_ASSISTANT) if $key =~ /^character:/;
	return ($key);
}

sub guide_legacy_max_days {
	my $raw = eval {
		&subs::setting_grabber({ app => '__president', setting => 'guide_legacy_max_days' })
	};
	my $days = (defined $raw && !ref $raw && $raw =~ /^\s*(\d+)\s*$/) ? int($1) : 0;
	return $days > 0 ? $days : $GUIDE_LEGACY_MAX_DAYS;
}

# One clock for every expiry: the cutoff is the oldest stamp still inside the
# limit. A clock that cannot be read falls back to the wall clock.
my $_guide_day_cutoff = sub {
	my ($days) = @_;
	my $now = eval { &subs::rightNow() };
	$now = int(time() * 1000) unless defined $now && $now =~ /^\d+$/;
	return $now - $days * $GUIDE_DAY_MS;
};

# One clock for both sources: a stamp is fresh when it is no older than the
# limit. A missing or unreadable stamp cannot prove freshness, so it is stale.
my $_guide_legacy_fresh = sub {
	my ($stamp) = @_;
	return 0 unless defined $stamp && !ref $stamp && $stamp =~ /^\d+$/;
	return $stamp >= $_guide_day_cutoff->(guide_legacy_max_days()) ? 1 : 0;
};

# The newest turn a legacy archive holds. Rows are oldest first, so the last
# numeric stamp is the newest; the whole thread is judged by it, never by an
# old row at the front.
my $_guide_legacy_rows_fresh = sub {
	my ($rows) = @_;
	return 0 unless ref $rows eq 'ARRAY' && @{$rows};
	my $newest = 0;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $ts = $row->{'timestamp'};
		next unless defined $ts && !ref $ts && $ts =~ /^\d+$/;
		$newest = $ts if $ts > $newest;
	}
	return $newest && $_guide_legacy_fresh->($newest) ? 1 : 0;
};

# The working memory tells its own age through `updated`, the newest turn it
# folded. A row that never recorded one is not carried.
my $_guide_legacy_memory_fresh = sub {
	my ($memory) = @_;
	return 0 unless ref $memory eq 'HASH';
	return $_guide_legacy_fresh->($memory->{'updated'});
};

# The Help window has no conversation name of its own, so before the
# per-character key its archive was the acting Guide's rows on this device with
# a null conversation. That thread is not the conversation this person is having
# now once it has gone quiet longer than $GUIDE_HELP_ARCHIVE_MAX_DAYS, so the
# read stops at the limit instead of replaying a year-old Help turn into every
# recall and prompt. The rows stay where they are (house data is never silently
# destroyed); only the read is bounded. The limit is read from
# __president/guide_help_archive_max_days when set so a house can narrow it and a
# test can move the clock; a malformed or non-positive value falls back to the
# constant. A named or ambient conversation reads its own rows by key, so this
# never touches it.
my $GUIDE_HELP_ARCHIVE_MAX_DAYS = 365;

sub guide_help_archive_max_days {
	my $raw = eval {
		&subs::setting_grabber({ app => '__president', setting => 'guide_help_archive_max_days' })
	};
	my $days = (defined $raw && !ref $raw && $raw =~ /^\s*(\d+)\s*$/) ? int($1) : 0;
	return $days > 0 ? $days : $GUIDE_HELP_ARCHIVE_MAX_DAYS;
}

# The Help window's working memory follows its archive's clock. Its null
# conversation defaults to the literal key 'help', so the row stored there is the
# window's own focus, not a named thread. It is read only while its `updated` is
# inside the same guide_help_archive_max_days limit as the archive; an older row
# is left exactly where it is (never written over, never deleted) and the caller
# gets a fresh empty memory instead. A missing or unreadable stamp cannot prove
# freshness, so it is treated as stale, matching the legacy carry-over.
my $_guide_help_memory_fresh = sub {
	my ($memory) = @_;
	return 0 unless ref $memory eq 'HASH';
	my $stamp = $memory->{'updated'};
	return 0 unless defined $stamp && !ref $stamp && $stamp =~ /^\d+$/;
	return $stamp >= $_guide_day_cutoff->(guide_help_archive_max_days()) ? 1 : 0;
};

sub _guide_memory_conversation {
	my ($conversation) = @_;
	$conversation = defined $conversation ? "$conversation" : '';
	$conversation =~ s/^\s+|\s+$//g;
	$conversation = 'help' unless length $conversation;
	return substr($conversation, 0, $GUIDE_MEMORY_MAX_KEY);
}

sub guide_memory_load {
	my ($conversation) = @_;
	my $key = _guide_memory_conversation($conversation);
	my $raw = eval {
		&subs::setting_grabber({ app => '__president', setting => $GUIDE_MEMORY_PREFIX . $key })
	};
	my $memory = (defined $raw && length $raw) ? eval { decode_json $raw } : undef;
	# The Help window's working memory is the archive's companion: its 'help' key
	# is the null-conversation default, not a named thread. An old row would
	# otherwise keep surfacing a year-old focus under every fresh Help turn, so it
	# is not read past guide_help_archive_max_days. The stored row is left intact -
	# house data is never silently destroyed - and a caller (or the next turn's
	# save) starts clean. Named and ambient keys are not judged by age.
	if ($key eq 'help' && ref $memory eq 'HASH' && !$_guide_help_memory_fresh->($memory)) {
		return &subs::memory_normalize(&subs::memory_new('guide', $key, &subs::rightNow()));
	}
	# A key minted by the per-character upgrade has no working memory of its
	# own at first; the ambient bubble before it kept one under the old literal
	# name. Copy that row under the new key once, so the focus the person left
	# behind survives the upgrade, and leave the old row where an older build
	# still looks for it. A named conversation's legacy key is itself, so this
	# never copies another thread's memory into it, and once the new row exists
	# every later load reads it instead of copying again. A legacy memory whose
	# `updated` is older than the limit is stale: it is left alone, not copied,
	# and the new key starts clean.
	if (ref $memory ne 'HASH') {
		my $legacy = guide_legacy_conversation_key($key);
		if ($legacy ne $key) {
			my ($best, $best_at);
			foreach my $name ( guide_legacy_conversation_keys($key) ) {
				next if $name eq $key;
				my $old_raw = eval {
					&subs::setting_grabber({ app => '__president', setting => $GUIDE_MEMORY_PREFIX . $name })
				};
				my $old = (defined $old_raw && length $old_raw) ? eval { decode_json $old_raw } : undef;
				next unless ref $old eq 'HASH' && $_guide_legacy_memory_fresh->($old);
				my $stamp = 0 + ($old->{'updated'} || 0);
				if (!$best || $stamp > $best_at) { $best = $old; $best_at = $stamp; }
			}
			if ($best) {
				$best = &subs::memory_normalize($best);
				$best->{'conversation'} = $key;
				&guide_memory_save($key, $best);
				$memory = $best;
			}
		}
	}
	$memory = &subs::memory_new('guide', $key, &subs::rightNow())
		unless ref $memory eq 'HASH';
	$memory = &subs::memory_normalize($memory);
	$memory->{'conversation'} = $key unless length($memory->{'conversation'} // '');
	return $memory;
}

sub guide_memory_save {
	my ($conversation, $memory) = @_;
	return 0 unless ref $memory eq 'HASH';
	my $key = _guide_memory_conversation($conversation);
	my $stored = &subs::memory_storage_form($memory);
	return eval {
		&subs::setting_setter({
			app => '__president',
			setting => $GUIDE_MEMORY_PREFIX . $key,
			value => encode_json($stored),
		});
		1;
	} ? 1 : 0;
}

# One writer at a time per conversation. The memory is a load-modify-save over a
# setting with last-writer-wins semantics, so two turns (a note and a late
# result, or two steps of one run) could otherwise read the same object and the
# later save would undo the other's focus. The lock is a rendezvous file under
# ~/.president, never house data, and a failed open simply means no guard rather
# than a stalled turn.
my $_guide_memory_lock_path = sub {
	my ($key) = @_;
	my $dir = eval { JawnOS::Platform::Paths::data_dir() };
	$dir = './.president' unless defined $dir && length $dir;
	eval { File::Path::make_path($dir) };
	my $name = eval { &subs::path_name('guide_memory_' . $key) };
	$name = 'guide_memory_' . $key unless defined $name && length $name;
	return $dir . '/' . $name . '.lock';
};

my $_guide_memory_lock = sub {
	my ($key) = @_;
	my $path = $_guide_memory_lock_path->($key);
	return undef unless defined $path && length $path;
	my $fh;
	return undef unless open($fh, '>>', $path);
	return undef unless flock($fh, LOCK_EX);
	return $fh;
};

my $_guide_memory_unlock = sub {
	my ($fh) = @_;
	return unless defined $fh;
	flock($fh, LOCK_UN);
	close($fh);
};

# Whether a stored question still belongs to this thread's newest folded turn.
# Fresh for ten minutes, and only while it still belongs to the newest folded
# turn: a question the next turn did not consume expires rather than surprising
# a later one.
sub _guide_memory_pending_fresh {
	my ($memory, $pending) = @_;
	$memory = {} unless ref $memory eq 'HASH';
	return 0 unless ref $pending eq 'HASH';
	my $asked = $pending->{'asked_at'};
	return 0 unless defined $asked && !ref $asked && $asked =~ /^\d+$/;
	my $now = &subs::rightNow();
	$now = time * 1000 unless defined $now && !ref $now && $now =~ /^\d+$/;
	return 0 if abs($now - $asked) > 600_000;
	my $turn_uuid = defined $pending->{'turn_uuid'} ? "$pending->{'turn_uuid'}" : '';
	if (length $turn_uuid) {
		my $archive = ref $memory->{'archive'} eq 'HASH' ? $memory->{'archive'} : {};
		my $last = defined $archive->{'last_uuid'} ? "$archive->{'last_uuid'}" : '';
		return 0 unless length $last && $turn_uuid eq $last;
	}
	return 1;
}

# The question the Guide asked last turn, if the person has not answered it yet.
sub guide_memory_pending_get {
	my ($conversation) = @_;
	return undef unless defined $conversation && length "$conversation";
	my $memory = guide_memory_load($conversation);
	my $pending = $memory->{'pending_choice'};
	return undef unless &_guide_memory_pending_fresh($memory, $pending);
	return $pending;
}

sub guide_memory_pending_set {
	my ($conversation, $pending) = @_;
	return 0 unless defined $conversation && length "$conversation";
	return 0 unless ref $pending eq 'HASH';
	my $key = _guide_memory_conversation($conversation);
	my $lock = $_guide_memory_lock->($key);
	my $saved = eval {
		my $memory = guide_memory_load($key);
		$memory->{'pending_choice'} = $pending;
		guide_memory_save($key, $memory);
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $saved ? 1 : 0;
}

sub guide_memory_pending_clear {
	my ($conversation) = @_;
	return 0 unless defined $conversation && length "$conversation";
	my $key = _guide_memory_conversation($conversation);
	my $lock = $_guide_memory_lock->($key);
	my $saved = eval {
		my $memory = guide_memory_load($key);
		delete $memory->{'pending_choice'};
		guide_memory_save($key, $memory);
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $saved ? 1 : 0;
}

# The Health parser's one short follow-up, waiting for its answer. The shape is
# { context, ask, asked_at, conversation, turn_uuid }: the words that raised the
# question, the question itself, when it was asked, the thread, and the turn it
# belongs to. The next acting turn consumes it; a turn that is never answered
# lets it expire on the same ten-minute clock as a pending choice. It is a
# per-machine __president setting beside the thread, never carried between
# machines: the follow-up belongs to words just said in this window.
sub guide_memory_pending_feel_get {
	my ($conversation) = @_;
	return undef unless defined $conversation && length "$conversation";
	my $memory = guide_memory_load($conversation);
	my $pending = $memory->{'pending_feel'};
	return undef unless &_guide_memory_pending_fresh($memory, $pending);
	return $pending;
}

sub guide_memory_pending_feel_set {
	my ($conversation, $pending) = @_;
	return 0 unless defined $conversation && length "$conversation";
	return 0 unless ref $pending eq 'HASH';
	my $key = _guide_memory_conversation($conversation);
	my $lock = $_guide_memory_lock->($key);
	my $saved = eval {
		my $memory = guide_memory_load($key);
		$memory->{'pending_feel'} = $pending;
		guide_memory_save($key, $memory);
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $saved ? 1 : 0;
}

sub guide_memory_pending_feel_clear {
	my ($conversation) = @_;
	return 0 unless defined $conversation && length "$conversation";
	my $key = _guide_memory_conversation($conversation);
	my $lock = $_guide_memory_lock->($key);
	my $saved = eval {
		my $memory = guide_memory_load($key);
		delete $memory->{'pending_feel'};
		guide_memory_save($key, $memory);
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $saved ? 1 : 0;
}

# Read and consume in one locked pass: the next turn either answers the
# question or is a fresh remark, and in both cases the follow-up is spent. A
# stale question is dropped here too, so it cannot answer a much later turn.
sub guide_memory_pending_feel_take {
	my ($conversation) = @_;
	return undef unless defined $conversation && length "$conversation";
	my $key = _guide_memory_conversation($conversation);
	my $lock = $_guide_memory_lock->($key);
	my $taken;
	eval {
		my $memory = guide_memory_load($key);
		my $pending = $memory->{'pending_feel'};
		if (ref $pending eq 'HASH') {
			$taken = $pending if &_guide_memory_pending_fresh($memory, $pending);
			delete $memory->{'pending_feel'};
			guide_memory_save($key, $memory);
		}
		1;
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $taken;
}

# Fold any synced turns this machine has not seen into its working memory, so a
# thread picked up on another machine carries its focus and subject instead of
# starting blank. The archive is guide_turn (synced); the working memory is a
# per-machine setting. CPU only: it replays rows through the same focus update a
# live turn uses, never a model call. Bounded to the newest rows.
sub guide_memory_hydrate {
	my ($conversation, $opts) = @_;
	$opts ||= {};
	my $key = _guide_memory_conversation($conversation);
	# Carry the pre-character working memory first, so folding the archive below
	# continues the focus the old bubble thread had instead of building a fresh
	# one from a bounded window. It is a no-op once the new key has its own row.
	guide_memory_load($key);
	my $rows = _guide_archive_rows_merged($key, { %{$opts}, rows_limit => 40 });
	return 0 unless ref $rows eq 'ARRAY' && @{$rows};
	my $lock = $_guide_memory_lock->($key);
	my $saved = eval {
		my $memory = guide_memory_load($key);
		my $last_uuid = defined $memory->{'archive'}{'last_uuid'}
			? "$memory->{'archive'}{'last_uuid'}" : '';
		my $last_ts = 0 + ($memory->{'archive'}{'last_timestamp'} || 0);
		my $found = -1;
		if (length $last_uuid) {
			for my $i (0 .. $#$rows) {
				if (($rows->[$i]{'uuid'} // '') eq $last_uuid) { $found = $i; last; }
			}
		}
		# Rows are oldest first. A known last turn means everything after it is
		# new; an unknown last turn is an older memory, so keep the rows newer
		# than its stamp. A fresh memory replays the fetched window.
		my @pending;
		if (!length $last_uuid) {
			@pending = @$rows;
		}
		elsif ($found >= 0) {
			@pending = ($found < $#$rows) ? @$rows[$found + 1 .. $#$rows] : ();
		}
		else {
			@pending = grep {
				my $ts = $_->{'timestamp'};
				defined $ts && "$ts" =~ /^\d+$/ && (0 + $ts) > $last_ts;
			} @$rows;
		}
		if (@pending) {
			foreach my $row (@pending) {
				next unless ref $row eq 'HASH';
				my $ts = $row->{'timestamp'};
				$ts = 0 + $ts if defined $ts && "$ts" =~ /^\d+$/;
				$memory = &subs::memory_focus_update($memory, {
					uuid => $row->{'uuid'},
					timestamp => $ts,
					turn => $row->{'turn'},
					question => $row->{'question'},
					answer => $row->{'answer'},
					topic => $row->{'topic'},
					window_app => $row->{'window_app'},
					action => $row->{'action'},
				});
			}
			&_guide_memory_refresh_summaries($memory);
			guide_memory_save($key, $memory);
			1;
		}
		else {
			0;
		}
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $saved ? 1 : 0;
}

# Fold one completed turn into its conversation's memory. The verb and app are
# known when the ledger row is written, so the next prompt can say what the
# Guide just did even though the assistant JSON is dropped from the transcript.
sub guide_memory_note {
	my ($uuid, $turn) = @_;
	$turn = {} unless ref $turn eq 'HASH';
	# A turn with no conversation is a one-off help answer or a legacy row, not a
	# thread: it must not overwrite the Help window's shared 'help' memory. The
	# acting Guide (surface 'act') is the exception, because that window has no
	# conversation name of its own.
	return 0 unless (defined $turn->{'conversation'} && length $turn->{'conversation'})
		|| ($turn->{'surface'} // '') eq 'act';
	my $key = _guide_memory_conversation($turn->{'conversation'});
	my $lock = $_guide_memory_lock->($key);
	my $saved = eval {
		my $memory = guide_memory_load($key);
		my $args = $turn->{'action_args'};
		my $action_app = $turn->{'action_app'};
		if (!length($action_app // '') && ref $args eq 'HASH'
			&& defined $args->{'app'} && !ref $args->{'app'}) {
			$action_app = $args->{'app'};
		}
		# The newest line may name an app in lower case ("check the market");
		# hand the pure layer the help registry's app names so it can read one.
		my @app_names;
		eval { require './perl/help.pl' } unless defined &help::get;
		if (%help::topic) {
			my %seen;
			foreach my $topic (values %help::topic) {
				next unless ref $topic eq 'HASH';
				my $a = $topic->{'app'};
				next unless defined $a && !ref $a && length $a;
				push @app_names, $a unless $seen{$a}++;
			}
		}
		$memory = &subs::memory_focus_update($memory, {
			timestamp => $turn->{'timestamp'},
			question => $turn->{'question'},
			app => $turn->{'window_app'},
			window_app => $turn->{'window_app'},
			topic => $turn->{'topic'},
			action => $turn->{'action'},
			action_args => $args,
			action_app => $action_app,
			action_ok => $turn->{'action_ok'},
			action_result_uuid => $turn->{'action_result_uuid'},
			action_outcome => $turn->{'outcome'},
			result_entity => $turn->{'result_entity'},
			result_label => $turn->{'result_label'},
			app_names => (@app_names ? \@app_names : undef),
			uuid => $uuid,
		});
		# A pending question lives exactly one turn. The asking turn stamps it
		# with its own uuid; the next turn either consumes it (clear) or is a
		# different turn, in which case it is stale and is dropped.
		my $pending = $memory->{'pending_choice'};
		if (ref $pending eq 'HASH') {
			my $stamp = defined $pending->{'turn_uuid'} ? "$pending->{'turn_uuid'}" : '';
			my $current = defined $uuid ? "$uuid" : '';
			if (!length $stamp) {
				$pending->{'turn_uuid'} = $current if length $current;
			}
			elsif ($stamp ne $current) {
				delete $memory->{'pending_choice'};
			}
		}
		# The Health parser's follow-up follows the same rule, stamped by the
		# turn that asked it and spent by the next.
		my $pending_feel = $memory->{'pending_feel'};
		if (ref $pending_feel eq 'HASH') {
			my $stamp = defined $pending_feel->{'turn_uuid'} ? "$pending_feel->{'turn_uuid'}" : '';
			my $current = defined $uuid ? "$uuid" : '';
			if (!length $stamp) {
				$pending_feel->{'turn_uuid'} = $current if length $current;
			}
			elsif ($stamp ne $current) {
				delete $memory->{'pending_feel'};
			}
		}
		&_guide_memory_refresh_summaries($memory);
		guide_memory_save($key, $memory);
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $saved ? 1 : 0;
}

# A segment that has grown about eight turns, or just closed, gets its cheap
# first/last-line summary refreshed. This is deterministic and never calls a
# model, so a turn path cannot stall on a summary; the prompt only reads it.
sub _guide_memory_refresh_summaries {
	my ($memory) = @_;
	return unless ref $memory eq 'HASH';
	foreach my $seg ( @{ ref $memory->{'segments'} eq 'ARRAY' ? $memory->{'segments'} : [] } ) {
		next unless ref $seg eq 'HASH';
		next unless &subs::memory_summary_should_refresh($seg);
		# Regenerate from the segment's own lines: memory_segment_summary keeps a
		# summary that is already present, and a grown segment must move on.
		my $previous = $seg->{'summary'};
		$seg->{'summary'} = '';
		my $summary = &subs::memory_segment_summary($seg);
		$seg->{'summary'} = length $summary ? $summary : $previous;
	}
}

# The archive behind the memory: guide_turn rows for one conversation, oldest
# first. The Help window has no conversation name, so its archive is the acting
# Guide's rows on this device with a null conversation. Bounded, and only a
# recall trigger reads it. That null thread is the window's own history, not a
# named conversation, so it is read only while it is inside
# guide_help_archive_max_days: an old Help turn is left in place but is not
# recalled or replayed into a prompt. A named or ambient conversation is read by
# its key with no age bound.
# Whether this database's guide_turn has the evidence-only shadow's path
# column. The live schema does; a small test fixture may not, and a table that
# cannot hold a shadow row needs no filter for one. The answer is cached per
# process: a worker's schema does not change under it.
my $GUIDE_TURN_HAS_PATH = 0;
sub _guide_turn_has_path {
	return 1 if $GUIDE_TURN_HAS_PATH;
	my $cols = eval { &subs::db_query('pragma table_info(guide_turn)')->hashes };
	if (ref $cols) {
		foreach my $col ( @{$cols} ) {
			next unless ref $col eq 'HASH';
			next unless ($col->{'name'} // '') eq 'path';
			$GUIDE_TURN_HAS_PATH = 1;
			last;
		}
	}
	return $GUIDE_TURN_HAS_PATH;
}

sub _guide_memory_archive_query {
	my ($conversation, $device) = @_;
	# The evidence-only semantic shadow shares the conversation key but is never
	# part of the thread: its row would otherwise be replayed into the prompt as
	# if the person had heard the shadow's would-be answer. A fixture whose
	# guide_turn has no path column cannot hold a shadow row at all.
	my $not_shadow = &_guide_turn_has_path()
		? " and coalesce(path, '') <> 'semantic_shadow'" : '';
	if (defined $conversation && length $conversation) {
		return ('conversation = ?' . $not_shadow, [ $conversation ]);
	}
	return (
		'conversation is null and surface = ? and device = ? and cast(timestamp as integer) >= ?' . $not_shadow,
		[ 'act', $device, $_guide_day_cutoff->(guide_help_archive_max_days()) ],
	);
}

sub _guide_memory_archive_rows {
	my ($conversation, $opts) = @_;
	$opts ||= {};
	my $device = (defined $opts->{'device'} && length $opts->{'device'})
		? $opts->{'device'} : &subs::device_setter();
	my $limit = int($opts->{'rows_limit'} || 500);
	$limit = 1 if $limit < 1;
	$limit = 500 if $limit > 500;
	my ($where, $bind) = _guide_memory_archive_query($conversation, $device);
	my $count = eval {
		&subs::db_query("select count(*) as n from guide_turn where $where", @$bind)
			->hashes->[0]->{'n'};
	} || 0;
	my @rows;
	my $collection = eval {
		&subs::db_query(
			"select uuid, timestamp, question, answer, topic, window_app, action from guide_turn where $where order by cast(timestamp as integer) desc, rowid desc limit $limit",
			@$bind,
		)->hashes;
	};
	@rows = @$collection if $collection;
	return [] unless @rows;
	my $newest_turn = $count || scalar @rows;
	my $i = 0;
	foreach my $row (@rows) {
		$row->{'turn'} = $newest_turn - $i;
		$i++;
	}
	return [ reverse @rows ];
}

sub _guide_archive_rows_merged {
	my ($conversation, $archive) = @_;
	$archive ||= {};
	my $key = defined $conversation ? "$conversation" : '';
	$key =~ s/^\s+|\s+$//g;
	my $limit = int($archive->{'rows_limit'} || 500);
	$limit = 1 if $limit < 1;
	$limit = 500 if $limit > 500;
	my $rows = _guide_memory_archive_rows($conversation, $archive);
	$rows = [] unless ref $rows eq 'ARRAY';
	# The base Guide panel used the literal assistant name before it shared the
	# bubble thread. Merge those older turns into the ambient key so the panel's
	# history is not lost when both surfaces become one conversation.
	if ($key =~ /^character:/) {
		my $old = _guide_memory_archive_rows($GUIDE_LEGACY_ASSISTANT, $archive);
		if (ref $old eq 'ARRAY' && @{$old} && $_guide_legacy_rows_fresh->($old)) {
			my %seen;
			foreach my $row ( @{$rows} ) {
				next unless ref $row eq 'HASH';
				my $uuid = defined $row->{'uuid'} ? "$row->{'uuid'}" : '';
				$seen{$uuid} = 1 if length $uuid;
			}
			my @extra;
			foreach my $row ( @{$old} ) {
				next unless ref $row eq 'HASH';
				my $uuid = defined $row->{'uuid'} ? "$row->{'uuid'}" : '';
				next if length $uuid && $seen{$uuid}++;
				push @extra, $row;
			}
			if (@extra) {
				my @all = sort {
					(0 + ($a->{'timestamp'} || 0)) <=> (0 + ($b->{'timestamp'} || 0))
						|| (($a->{'uuid'} // '') cmp ($b->{'uuid'} // ''))
				} (@extra, @{$rows});
				@all = @all[-$limit .. -1] if @all > $limit;
				$rows = \@all;
			}
		}
	}
	unless (@{$rows}) {
		# After the per-character upgrade an ambient key starts with no turns
		# of its own; the thread behind it is the old bubble's. Read that one
		# with the same budget, and only when the new key is empty and that
		# thread is still inside the carry-over limit, so a thread that has
		# begun never gains another's turns and a year-old one is not replayed
		# as if it were today's. A named conversation is its own legacy key, so
		# it reads once and never merges the old thread.
		my $legacy = guide_legacy_conversation_key($conversation);
		if ($legacy ne $key) {
			my $old_rows = _guide_memory_archive_rows($legacy, $archive);
			$rows = $old_rows if $_guide_legacy_rows_fresh->($old_rows);
		}
	}
	return $rows;
}

# The conversation so far, as the role/content messages a prompt window reads.
# The rows come from the synced guide_turn archive, so a phone and a laptop share
# one thread and the browser never has to re-send it. Bounded by limit.
sub guide_transcript_from_archive {
	my ($conversation, $opts) = @_;
	$opts ||= {};
	# `limit` is the number of turns this transcript wants; the archive's own
	# `rows_limit` is a different budget, so translate rather than overload it.
	my %archive = %{$opts};
	$archive{'rows_limit'} = delete $archive{'limit'} if exists $archive{'limit'};
	my $rows = _guide_archive_rows_merged($conversation, \%archive);
	my @out;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $question = defined $row->{'question'} ? "$row->{'question'}" : '';
		my $answer = defined $row->{'answer'} ? "$row->{'answer'}" : '';
		push @out, { role => 'user', content => $question } if length $question;
		push @out, { role => 'assistant', content => $answer } if length $answer;
	}
	return \@out;
}

# Turns from the archive that the newest line asks for. This fires only on an
# explicit recall phrase or a named entity, and it skips the working window's
# newest rows so a recalled snippet is never a duplicate of RECENT.
sub guide_memory_recall {
	my ($conversation, $text, $opts) = @_;
	$opts ||= {};
	my $query = &subs::memory_recall_query(defined $text ? $text : '');
	return [] unless $query->{'explicit'} || @{ $query->{'entities'} || [] };
	# A named period ("yesterday", "last week") narrows the archive to its turns,
	# so "the one from yesterday" cannot recall this morning's turn instead.
	my ($from, $to) = &subs::memory_recall_bounds($query, $opts->{'now'} || &subs::rightNow());
	my $rows = _guide_memory_archive_rows($conversation, $opts);
	return [] unless @$rows;
	my $skip = defined $opts->{'exclude_recent'} ? $opts->{'exclude_recent'} : 10;
	$skip = 0 if $skip < 0;
	# Exclude exactly the turns the RECENT block carries, by uuid. A row count
	# is wrong on a short thread: when fewer rows exist than the window size the
	# old code excluded none, so a snippet duplicated a line already in RECENT.
	my %exclude;
	my $given = $opts->{'exclude_uuids'};
	if (ref $given eq 'ARRAY' || ref $given eq 'HASH') {
		my @u = ref $given eq 'ARRAY' ? @$given : keys %$given;
		$exclude{$_} = 1 for grep { defined $_ && length $_ } @u;
	}
	else {
		my $n = $skip > @$rows ? scalar @$rows : $skip;
		for my $i (1 .. $n) {
			my $u = $rows->[-$i]{'uuid'} // '';
			$exclude{$u} = 1 if length $u;
		}
	}
	my @cand = grep { !$exclude{$_->{'uuid'} // ''} } @$rows;
	if (defined $from && defined $to) {
		@cand = grep {
			my $ts = $_->{'timestamp'};
			(defined $ts && $ts =~ /^-?\d+(?:\.\d+)?$/ && $ts >= $from && $ts < $to) ? 1 : 0;
		} @cand;
	}
	return [] unless @cand;
	my $ranked = &subs::memory_rank(\@cand, $query, {
		now => $opts->{'now'} || &subs::rightNow(),
		limit => $opts->{'limit'} || 5,
		cap => $opts->{'cap'},
		include_unscored => (defined $from ? 1 : 0),
	});
	return $ranked unless ref $ranked eq 'ARRAY' && @$ranked > 1;
	# Opt-in semantic re-rank, the same switch and helper the lessons block uses.
	# The lexical order above is already bounded; a configured embedder only
	# reorders those few rows by meaning, so a paraphrase can reach the earlier
	# answer it means. Off by default, and every failure - no embedder, a slow
	# provider, a bad vector - keeps the lexical order exactly.
	my $semantic_setting = eval {
		&subs::setting_grabber({ app => '__president', setting => 'guide_semantic_recall' })
	};
	return $ranked unless defined $semantic_setting
		&& $semantic_setting =~ /^(?:1|on|yes|true|enabled)$/i;
	my $question = defined $text ? "$text" : '';
	return $ranked unless length $question;
	# Embed exactly what the RECALLED block would show, never the archive: the
	# candidate text is the same bounded USER/ANSWERED line the block prints.
	my @candidates;
	foreach my $row (@$ranked) {
		my $candidate = &subs::memory_recall_candidate_text($row);
		# A turn with neither question nor answer prints no line at all, so a
		# re-rank has nothing to rank it by; keep the lexical order instead of
		# embedding an empty text.
		return $ranked unless length $candidate;
		push @candidates, { row => $row, text => $candidate };
	}
	return $ranked if @candidates < 2;
	my $rerank = eval {
		&subs::semantic_rerank_rows($question, \@candidates, {
			embedder => $opts->{'embedder'},
			model => $opts->{'semantic_model'},
			# A turn may not wait on a cold model: the lexical recall is already
			# in hand, so the call gets the same short leash as the lessons
			# re-rank.
			connect_timeout => 2,
			request_timeout => 4,
			limit => scalar @candidates,
		});
	};
	if (ref $rerank eq 'HASH' && $rerank->{'ok'}
		&& ref $rerank->{'rows'} eq 'ARRAY'
		&& @{ $rerank->{'rows'} } == @candidates) {
		$ranked = [ map { $_->{'row'} } @{ $rerank->{'rows'} } ];
	}
	return $ranked;
}

# The browser executor reports what the write it ran made. Refine the focus's
# LAST ACTION, and when the turn opened on no subject at all, let the result's
# app become the focus. The turn uuid names the ledger row that carries the
# conversation, so this needs no conversation parameter.
sub guide_memory_result {
	my ($uuid, $ok, $app, $result_uuid, $outcome) = @_;
	return 0 unless defined $uuid && length $uuid;
	my $row = eval {
		&subs::db_query(
			'select conversation, surface, action, action_app, window_app, outcome from guide_turn where uuid = ?',
			$uuid,
		)->hashes->[0];
	};
	return 0 unless ref $row eq 'HASH';
	return 0 unless (defined $row->{'conversation'} && length $row->{'conversation'})
		|| ($row->{'surface'} // '') eq 'act';
	$outcome = $row->{'outcome'}
		if (!defined $outcome || !length $outcome) && defined $row->{'outcome'};
	my $key = _guide_memory_conversation($row->{'conversation'});
	my $lock = $_guide_memory_lock->($key);
	my $result = eval {
		my $memory = guide_memory_load($key);
		my $focus = $memory->{'focus'};
		my $last = (ref $focus eq 'HASH' && ref $focus->{'last_action'} eq 'HASH')
			? $focus->{'last_action'} : {};
		# Epoch guard. A multi-step run reports step N after step N+1's note has
		# already moved the focus; that older result must update only its ledger
		# row, never overwrite the newer turn's LAST ACTION. The newest folded
		# turn is archive.last_uuid; focus.last_action.uuid is the same result
		# arriving twice.
		my $archive = ref $memory->{'archive'} eq 'HASH' ? $memory->{'archive'} : {};
		my $last_turn_uuid = defined $archive->{'last_uuid'} ? "$archive->{'last_uuid'}" : '';
		my $same_turn = length($last_turn_uuid) && $last_turn_uuid eq $uuid;
		my $same_result = (defined $result_uuid && length $result_uuid
			&& length($last->{'uuid'} // '') && $last->{'uuid'} eq $result_uuid) ? 1 : 0;
		my $epoch_ok = !length($last_turn_uuid) || $same_turn || $same_result;
		if (!$epoch_ok) {
			0;
		}
		else {
			my $wanted_app = (defined $app && length $app) ? $app : ($row->{'action_app'} // '');
			if (ref $focus eq 'HASH') {
				my $same_action = !length($last->{'action'} // '')
					|| !length($row->{'action'} // '')
					|| $last->{'action'} eq $row->{'action'};
				# An empty app is not a match. Without this a failed step that names
				# no app would relabel the previous turn's action.
				my $same_app = length($wanted_app)
					&& (!length($focus->{'app'} // '') || lc($focus->{'app'}) eq lc($wanted_app));
				if ($same_action || $same_app) {
					$last->{'ok'} = $ok ? 1 : 0;
					$last->{'uuid'} = $result_uuid if defined $result_uuid && length $result_uuid;
					$last->{'outcome'} = substr("$outcome", 0, 25)
						if defined $outcome && length $outcome;
					$last->{'app'} = $wanted_app if length $wanted_app;
					$focus->{'last_action'} = $last;
					$focus->{'app'} = $wanted_app if length $wanted_app;
					$focus->{'confidence'} = 0.9 if $ok;
					$focus->{'seen'} = &subs::rightNow();
					$memory->{'focus'} = $focus;
					$memory->{'updated'} = &subs::rightNow();
				}
			}
			elsif (length $wanted_app) {
				# The turn opened on no app or topic; the result names the subject.
				# Keep its ledger turn number rather than starting a second turn.
				$memory = &subs::memory_focus_update($memory, {
					turn => ($memory->{'archive'}{'last_turn'} || 1),
					timestamp => &subs::rightNow(),
					action_app => $wanted_app,
					action => $row->{'action'},
					action_ok => $ok,
					action_result_uuid => $result_uuid,
					action_outcome => $outcome,
					uuid => $uuid,
				});
			}
			# A data turn's plan carries its own result, so a bare period follow-up
			# never refines a plan that already failed.
			if (ref $memory->{'data_plans'} eq 'ARRAY') {
				foreach my $plan_turn (@{ $memory->{'data_plans'} }) {
					next unless ref $plan_turn eq 'HASH'
						&& ($plan_turn->{'uuid'} // '') eq $uuid;
					$plan_turn->{'ok'} = $ok ? 1 : 0;
					$plan_turn->{'outcome'} = substr("$outcome", 0, 25)
						if defined $outcome && length $outcome;
				}
			}
			guide_memory_save($key, $memory) ? 1 : 0;
		}
	};
	my $error = $@;
	$_guide_memory_unlock->($lock);
	die $error if $error;
	return $result ? 1 : 0;
}

# The person's thumbs on one turn: 1 is good, anything false is bad. The row's
# uuid is the key, so a late click still finds the turn it was about.
sub guide_turn_verdict {
	my ($uuid, $verdict) = @_;
	return 0 unless defined $uuid && length $uuid;
	my $res = &subs::db_update('guide_turn', {
		verdict => $verdict ? 1 : 0,
		verdict_at => &subs::rightNow(),
	}, { uuid => $uuid });
	eval { &subs::the_jawn_mood_event($verdict ? 'praise' : 'dislike') } if $res && $res->rows;
	return ($res && $res->rows) ? 1 : 0;
}

# What the Guide audit did about a bad turn: 'worked' marks that code has been
# worked on, 'corrected' marks that the call itself has been corrected, and
# 'open' (or an empty state) clears the mark. The optional note is bounded and
# redacted like the error and read-back sentences, so a commit or file:line
# pointer fits but a credential does not. Returns 1 when the row was updated.
sub guide_turn_audit_mark {
	my ($uuid, $state, $note) = @_;
	return 0 unless defined $uuid && length $uuid;
	my $s = lc(defined $state ? "$state" : '');
	$s =~ s/^\s+|\s+$//g;
	$s = 'open' if $s eq '' || $s eq 'clear';
	$s = 'worked' if $s eq 'code' || $s eq 'code_worked';
	$s = 'corrected' if $s eq 'fixed' || $s eq 'verified';
	return 0 unless $s =~ /^(?:open|worked|corrected)$/;
	my %set;
	if ($s eq 'open') {
		$set{'fix_state'} = '';
		$set{'fix_at'} = '';
		$set{'fix_note'} = '';
	}
	else {
		$set{'fix_state'} = $s;
		$set{'fix_at'} = &subs::rightNow();
		if (defined $note && !ref $note) {
			my $text = length $note ? _guide_turn_verify_text($note) : '';
			$set{'fix_note'} = defined $text ? $text : '';
		}
	}
	my $res = &subs::db_update('guide_turn', \%set, { uuid => $uuid });
	return ($res && $res->rows) ? 1 : 0;
}

# What happened after the answer - a follow-up question, a changed setting, a
# closed window. Kept separate from the verdict: the thumbs say whether the
# answer was good, the outcome says whether it worked.
sub guide_turn_outcome {
	my ($uuid, $outcome) = @_;
	return 0 unless defined $uuid && length $uuid;
	return 0 unless defined $outcome && length $outcome;
	# The same monotonic rule guide_turn_result keeps: a proven turn is not
	# downgraded by a later weak report.
	my $found = &subs::db_select_simple('guide_turn', ['outcome'], { uuid => $uuid });
	my $old = $found ? ($found->hashes->[0] || {})->{'outcome'} : undef;
	return 1 if _guide_outcome_keep($old);
	my $res = &subs::db_update('guide_turn', {
		outcome => substr("$outcome", 0, 25),
		outcome_at => &subs::rightNow(),
	}, { uuid => $uuid });
	return ($res && $res->rows) ? 1 : 0;
}

# The browser executor's report on the write it ran: whether it worked, which app
# it touched and the uuid of the thing it made. The outcome rides on the same row
# as the thumbs, so a turn knows both how good the answer was and whether the
# change landed. An omitted outcome defaults to worked/failed; a supplied empty
# one is refused, as guide_turn_outcome refuses one. The optional `error` is the
# named refusal the caller already spoke (a data plan's catalogue error, an app
# verb's "no such command"); it lands in guide_turn.error so the next audit reads
# the cause instead of reconstructing it from action_args.
#
# Outcomes only strengthen within one turn. A strong success (verified or
# confirmed) and a terminal failure (failed or undone) are never overwritten by
# a weaker report from a later client callback: the browser posts 'ran' when it
# shows a read answer, and an old client posts 'ran' again after the server
# already proved the write, which used to replace the stronger outcome and left
# the turn uncounted. Each step of a run has its own turn uuid, so this cannot
# hide a genuine retry.
sub _guide_outcome_keep {
	my ($current) = @_;
	return 0 unless defined $current && length $current;
	return 1 if $current eq 'verified' || $current eq 'confirmed';
	return 1 if $current eq 'failed' || $current eq 'undone';
	return 0;
}

my $GUIDE_TURN_ERROR_MAX = 500;

# The error a failed turn keeps is the sentence that was already said: schema
# names and the caller's own words, never a value the engine read. It is still
# free text from a database driver, so it is bounded like every ledger field and
# a credential-shaped assignment is replaced, the same discipline
# guide_turn_open applies to action_args.
sub _guide_turn_error_text {
	my ($text) = @_;
	return undef unless defined $text && !ref $text && length $text;
	$text = "$text";
	$text =~ s/[\x00-\x1f\x7f]+/ /g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text =~ s/\b((?:pass(?:word|wd)?|token|secret|pin|credential|api[ _-]?key|authorization))\b\s*[:=]\s*\S+/$1=[redacted]/gi;
	$text = substr($text, 0, $GUIDE_TURN_ERROR_MAX - 3) . '...'
		if length($text) > $GUIDE_TURN_ERROR_MAX;
	return length $text ? $text : undef;
}

# The verify miss shares the error's discipline but its own ceiling: it rides
# beside the outcome on an otherwise successful write, and the column is
# VARCHAR(255). Reusing the error reader keeps one redaction rule for both.
sub _guide_turn_verify_text {
	my ($text) = @_;
	my $bounded = _guide_turn_error_text($text);
	return undef unless defined $bounded;
	$bounded = substr($bounded, 0, 252) . '...' if length($bounded) > 255;
	return $bounded;
}

sub guide_turn_result {
	my ($uuid, $ok, $app, $result_uuid, $outcome, $answer, $error, $verify_miss) = @_;
	return 0 unless defined $uuid && length $uuid;
	if (defined $outcome && length $outcome) {
		$outcome = substr("$outcome", 0, 25);
	}
	elsif (defined $outcome) {
		return 0;
	}
	else {
		$outcome = $ok ? 'worked' : 'failed';
	}
	# Keep the stronger outcome a row already carries; the answer and the rest of
	# the result still land.
	my $kept = 0;
	if (length $outcome) {
		my $found = &subs::db_select_simple('guide_turn', ['outcome'], { uuid => $uuid });
		my $old = $found ? ($found->hashes->[0] || {})->{'outcome'} : undef;
		if (_guide_outcome_keep($old)) {
			$outcome = $old;
			$kept = 1;
		}
	}
	my $effective_ok = $kept
		? (($outcome eq 'verified' || $outcome eq 'confirmed') ? 1 : 0)
		: ($ok ? 1 : 0);
	my %set = (
		action_ok => $effective_ok,
		outcome => $outcome,
	);
	$set{'outcome_at'} = &subs::rightNow() unless $kept;
	$set{'action_app'} = substr("$app", 0, 255) if defined $app && length $app;
	$set{'action_result_uuid'} = substr("$result_uuid", 0, 255) if defined $result_uuid && length $result_uuid;
	# A terminal read answers in its observation; the browser reports it here so
	# the turn (and the lessons built from it) carries what the person was told.
	$set{'answer'} = substr("$answer", 0, 8000) if defined $answer && length $answer;
	my $error_text = _guide_turn_error_text($error);
	$set{'error'} = $error_text if defined $error_text;
	# A read-back that missed keeps the sentence it missed on, so a later audit
	# names the state instead of only the fact that the claim was unproven. It
	# is bounded and redacted like the failure sentence: a verify miss is free
	# text from an app's state reader, never a value the house trusts.
	my $verify_text = _guide_turn_verify_text($verify_miss);
	$set{'verify_miss'} = $verify_text if defined $verify_text;
	my $res = &subs::db_update('guide_turn', \%set, { uuid => $uuid });
	# The executor knows what the action touched; refine the conversation's LAST
	# ACTION so the next prompt can say what just happened.
	eval { &guide_memory_result($uuid, $effective_ok, $app, $result_uuid, $outcome) }
		if $res && $res->rows;
	eval { &subs::the_jawn_mood_event($effective_ok ? 'success' : 'failure') }
		if $res && $res->rows && !$kept;
	return ($res && $res->rows) ? 1 : 0;
}

# Recent turns for retrieval, newest first. opts: topic, window_app, person,
# conversation, keywords, verdict, outcome, successful, limit. A topic, window
# app or person or conversation is an exact filter; verdict/outcome are exact; keywords are
# a bounded LIKE over the question, answer and topic. `successful` keeps only a
# turn that worked: verdict 1, outcome confirmed, or outcome verified, never
# verdict 0 and never a failed/undone outcome. The limit is capped, so a caller
# can never ask the ledger for the whole house.
sub guide_turn_recent {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $limit = defined $opts->{'limit'} ? int($opts->{'limit'}) : 20;
	$limit = 1 if $limit < 1;
	$limit = $GUIDE_TURN_RECENT_MAX if $limit > $GUIDE_TURN_RECENT_MAX;
	my (@where, @bind);
	if (defined $opts->{'topic'} && length $opts->{'topic'}) {
		push @where, 'topic = ?';
		push @bind, "$opts->{'topic'}";
	}
	if (defined $opts->{'window_app'} && length $opts->{'window_app'}) {
		push @where, 'window_app = ?';
		push @bind, "$opts->{'window_app'}";
	}
	if (defined $opts->{'person'} && length $opts->{'person'}) {
		push @where, 'person = ?';
		push @bind, "$opts->{'person'}";
	}
	if (defined $opts->{'conversation'} && length $opts->{'conversation'}) {
		push @where, 'conversation = ?';
		push @bind, "$opts->{'conversation'}";
	}
	if ($opts->{'successful'}) {
		# A good verdict, a confirmed write or a verified action is a success. A
		# thumbs-down or a failed/undone outcome always wins over a good one, so a
		# turn cannot be taught from when its own result says it did not land.
		push @where, "(verdict = ? or outcome in (?, ?))";
		push @bind, ('1', 'confirmed', 'verified');
		push @where, "(verdict is null or verdict <> ?)";
		push @bind, '0';
		push @where, "(outcome is null or outcome not in (?, ?))";
		push @bind, ('failed', 'undone');
	}
	if (defined $opts->{'verdict'} && "$opts->{'verdict'}" ne '') {
		push @where, 'verdict = ?';
		push @bind, ($opts->{'verdict'} ? '1' : '0');
	}
	if (defined $opts->{'outcome'} && length $opts->{'outcome'}) {
		push @where, 'outcome = ?';
		push @bind, "$opts->{'outcome'}";
	}
	# The semantic shadow is evidence, not a turn the person had: its row must
	# never become a lesson, a learned-router example or a rule candidate. A
	# fixture table with no path column cannot hold one.
	unless ($opts->{'include_shadow'} || !&_guide_turn_has_path()) {
		push @where, "coalesce(path, '') <> ?";
		push @bind, 'semantic_shadow';
	}
	if (defined $opts->{'keywords'} && length $opts->{'keywords'}) {
		my @words = grep { length } split /\s+/, "$opts->{'keywords'}";
		@words = @words[0 .. 3] if @words > 4;
		my @like;
		foreach my $word (@words) {
			$word =~ s/[%_]//g;
			next unless length $word;
			push @like, '(question like ? or answer like ? or topic like ?)';
			push @bind, ('%' . $word . '%') x 3;
		}
		push @where, '(' . join(' or ', @like) . ')' if @like;
	}
	my $sql = 'select * from guide_turn'
		. (@where ? ' where ' . join(' and ', @where) : '')
		. ' order by timestamp desc limit ' . $limit;
	my $rows = eval { &subs::db_query($sql, @bind) };
	return $rows ? $rows->hashes : [];
}

# The prompt block the Guide reads before answering: the earlier answers that
# actually worked, so it can match the person's style and facts instead of
# starting cold. Only question and answer are ever read - never action_args, an
# error or a failed turn - and both sides are clipped, collapsed and bounded so
# the block can never crowd out the material it sits after.
sub guide_turn_lessons {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	# A one-word turn ("yes", "ok") is not a topic: without a topic to scope it,
	# require at least two words before looking for a related answer.
	if (!(defined $opts->{'topic'} && length $opts->{'topic'})
		&& !(defined $opts->{'window_app'} && length $opts->{'window_app'})
		&& !(defined $opts->{'conversation'} && length $opts->{'conversation'})) {
		my @kw = grep { length } split /\s+/, (defined $opts->{'keywords'} ? "$opts->{'keywords'}" : '');
		return '' if @kw < 2;
	}
	my $limit = defined $opts->{'limit'} ? int($opts->{'limit'}) : 3;
	$limit = 1 if $limit < 1;
	$limit = $GUIDE_LESSONS_MAX if $limit > $GUIDE_LESSONS_MAX;
	# Ask for a little more than we show: a success may carry an empty answer and
	# be skipped below, and the read is still bounded to a few dozen rows.
	my $fetch = $limit * 4 + 4;
	$fetch = 40 if $fetch > 40;
	my $rows = &guide_turn_recent({
		topic => $opts->{'topic'},
		keywords => $opts->{'keywords'},
		window_app => $opts->{'window_app'},
		conversation => $opts->{'conversation'},
		successful => 1,
		limit => $fetch,
	});
	my $clean = sub {
		my ($text, $cap) = @_;
		return '' unless defined $text && length $text;
		my $s = "$text";
		$s =~ s/[\x00-\x1f\x7f]+/ /g;
		$s =~ s/\s+/ /g;
		$s =~ s/^\s+|\s+$//g;
		$s = substr($s, 0, $cap) if length($s) > $cap;
		return $s;
	};
	# Opt-in semantic re-rank. The lexical rows above are the whole candidate set
	# (already bounded by guide_turn_recent); a configured embedder only reorders
	# them by meaning, so a paraphrase can reach the earlier answer it means. The
	# switch is off by default, and every failure - no embedder, a slow provider,
	# a bad vector - leaves $rows exactly as the lexical path returned it.
	my $semantic_setting = eval {
		&subs::setting_grabber({ app => '__president', setting => 'guide_semantic_recall' })
	};
	if (defined $semantic_setting && $semantic_setting =~ /^(?:1|on|yes|true|enabled)$/i) {
		my $question = defined $opts->{'question'} ? "$opts->{'question'}" : '';
		$question = "$opts->{'keywords'}"
			if !length($question) && defined $opts->{'keywords'};
		if (length $question) {
			my @candidates;
			foreach my $row ( @{ $rows || [] } ) {
				my $a = $clean->($row->{'answer'}, $GUIDE_LESSONS_A);
				next unless length $a;
				my $q = $clean->($row->{'question'}, $GUIDE_LESSONS_Q);
				push @candidates, { row => $row, text => "Q: $q A: $a" };
			}
			if (@candidates > 1) {
				my $rerank = eval {
					&subs::semantic_rerank_rows($question, \@candidates, {
						embedder => $opts->{'embedder'},
						model => $opts->{'semantic_model'},
						# A turn may not wait on a cold model: the lexical fallback
						# is already in hand, so the call gets a short leash.
						connect_timeout => 2,
						request_timeout => 4,
						limit => scalar @candidates,
					});
				};
				if (ref $rerank eq 'HASH' && $rerank->{'ok'}
					&& ref $rerank->{'rows'} eq 'ARRAY'
					&& @{ $rerank->{'rows'} } == @candidates) {
					$rows = [ map { $_->{'row'} } @{ $rerank->{'rows'} } ];
				}
			}
		}
	}
	my $header = 'Earlier answers that worked for this person (use them for style and facts; never repeat private data):';
	my @lines;
	my $chars = length($header) + 1;
	foreach my $row ( @{ $rows || [] } ) {
		last if scalar(@lines) >= $limit;
		my $a = $clean->($row->{'answer'}, $GUIDE_LESSONS_A);
		next unless length $a;
		my $q = $clean->($row->{'question'}, $GUIDE_LESSONS_Q);
		my $line = '- Q: ' . $q . ' A: ' . $a . "\n";
		last if $chars + length($line) > $GUIDE_LESSONS_CHARS;
		push @lines, $line;
		$chars += length $line;
	}
	return '' unless @lines;
	return $header . "\n" . join('', @lines);
}

# Repeated shapes in the ledger the person could turn into a rule. A group is a
# topic plus a normalized question signature; a group with at least two good or
# two bad turns is a candidate. Nothing is written here: the person or the Guide
# accepts one later with guide_rule_remember, so this stays a read.
my %GUIDE_RULE_STOP = map { $_ => 1 } qw(
	the a an and or but if then than that this these those is are was were be been
	being am do does did doing have has had having i me my we our you your he she
	it its they them their to of in on at for with from by about into over after
	before under above as so such not no yes can could would should will shall may
	might must how what when where why who whom which please tell show give get
	want need like help
);

# The learned connection, scored: from the turns the person rated good (or that
# worked), compare the words of the new question with the words of each
# successful acting turn and add a bonus for a matching topic or window app.
# The action with the strongest summed overlap wins. This is a bounded weighted
# memory (200 turns), not a prompt of every past answer, and it reads only a
# successful turn's question, topic and window app - never its answer, an error
# or action_args. Returns { action, score, margin } or undef when no successful
# action turn is close enough.
sub _guide_turn_action_score {
	my ($opts, $rows) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $question = defined $opts->{'question'} ? "$opts->{'question'}" : '';
	my $flat = lc $question;
	$flat =~ s/[^a-z0-9\s]//g;
	my @new = grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $flat;
	return undef unless @new;
	$rows = &guide_turn_recent({ successful => 1, limit => 200 }) unless defined $rows;
	my %score;
	my $topic = lc(defined $opts->{'topic'} ? "$opts->{'topic'}" : '');
	my $app = lc(defined $opts->{'window_app'} ? "$opts->{'window_app'}" : '');
	foreach my $row ( @{ $rows || [] } ) {
		next unless ref $row eq 'HASH';
		my $action = $row->{'action'} // '';
		next unless length $action;
		my $old = lc($row->{'question'} // '');
		$old =~ s/[^a-z0-9\s]//g;
		my @old = grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $old;
		next unless @old;
		my %old = map { $_ => 1 } @old;
		my $overlap = grep { $old{$_} } @new;
		next unless $overlap;
		my $sim = $overlap / sqrt(scalar(@new) * scalar(@old));
		$sim += 0.35 if length($topic) && lc($row->{'topic'} // '') eq $topic;
		$sim += 0.20 if length($app) && lc($row->{'window_app'} // '') eq $app;
		$score{$action} += $sim;
	}
	return undef unless %score;
	my @rank = sort { $score{$b} <=> $score{$a} || $a cmp $b } keys %score;
	my $top = $rank[0];
	my $margin = $score{$top} - (defined $rank[1] ? $score{$rank[1]} : 0);
	return { action => $top, score => $score{$top}, margin => $margin };
}

# ---------------------------------------------------------------- perceptron
# The benchmark's hashed multi-class perceptron, moved in so the prompt hint can
# use it once the ledger has enough labelled turns. Pure Perl: a stable FNV-1a
# hash, 4096 buckets, eight epochs and a fixed-seed LCG, so the same rows always
# train the same model. Training reads only a successful turn's question, topic
# and window app - never its answer, an error or action_args.

# One stable integer per feature, independent of Perl's per-process hash seed.
sub _guide_learn_hash {
	my ($s) = @_;
	my $h = 2166136261;
	for my $c (unpack('C*', "$s")) {
		$h ^= $c;
		$h = ($h * 16777619) & 0xFFFFFFFF;
	}
	return $h;
}

sub _guide_learn_tokens {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^a-z0-9\s]//g;
	return [ grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $s ];
}

# The features a row contributes: its word bag plus the topic and the window
# app as single categorical features. An empty topic/app contributes nothing.
sub _guide_learn_features {
	my ($row) = @_;
	$row = {} unless ref $row eq 'HASH';
	my @f = map { 'w:' . $_ } @{ &_guide_learn_tokens($row->{'question'}) };
	my $topic = lc(defined $row->{'topic'} ? "$row->{'topic'}" : '');
	$topic =~ s/[^a-z0-9]+//g;
	push @f, 'topic:' . $topic if length $topic;
	my $app = lc(defined $row->{'window_app'} ? "$row->{'window_app'}" : '');
	$app =~ s/[^a-z0-9]+//g;
	push @f, 'app:' . $app if length $app;
	return \@f;
}

sub _guide_learn_feature_indices {
	my ($row, $dim) = @_;
	return [ map { &_guide_learn_hash($_) % $dim } @{ &_guide_learn_features($row) } ];
}

# Deterministic Fisher-Yates; no reliance on Perl's process-random hash order.
sub _guide_learn_shuffle {
	my ($arr, $seed) = @_;
	my $state = $seed & 0x7FFFFFFF;
	$state = 1 unless $state;
	for (my $i = $#{$arr}; $i > 0; $i--) {
		$state = (1103515245 * $state + 12345) & 0x7FFFFFFF;
		my $j = $state % ($i + 1);
		@{$arr}[$i, $j] = @{$arr}[$j, $i];
	}
	return $arr;
}

sub _guide_learn_classes {
	my ($rows) = @_;
	my %seen;
	$seen{$_->{'action'}} = 1 foreach @{ $rows || [] };
	return [ sort keys %seen ];
}

# Train a multi-class linear perceptron over hashed features. Each row is a
# labelled example; every mistake moves +1 on the true class and -1 on the
# predicted class for each active feature.
sub _guide_learn_train_perceptron {
	my ($rows, %opt) = @_;
	my $dim = (defined $opt{'dim'} && $opt{'dim'} > 0) ? int($opt{'dim'}) : 4096;
	my $epochs = (defined $opt{'epochs'} && $opt{'epochs'} > 0) ? int($opt{'epochs'}) : 8;
	my $seed = defined $opt{'seed'} ? int($opt{'seed'}) : 12345;
	my $classes = &_guide_learn_classes($rows);
	my %class_ix;
	@class_ix{ @{$classes} } = 0 .. $#{$classes};
	my @weights = map { {} } @{$classes};
	my @feat = map { &_guide_learn_feature_indices($_, $dim) } @{$rows};
	my $order = [ 0 .. $#{$rows} ];
	for my $epoch (1 .. $epochs) {
		&_guide_learn_shuffle($order, $seed + $epoch);
		foreach my $i ( @{$order} ) {
			my $row = $rows->[$i];
			next unless defined $row && defined $row->{'action'};
			my ( $best, $best_c ) = (-1e300, 0);
			for my $c (0 .. $#{$classes}) {
				my $s = 0;
				$s += $weights[$c]{$_} // 0 foreach @{ $feat[$i] };
				if ($s > $best) { $best = $s; $best_c = $c }
			}
			my $true = $class_ix{ $row->{'action'} };
			next if $true == $best_c;
			foreach my $f ( @{ $feat[$i] } ) {
				$weights[$true]{$f} = ($weights[$true]{$f} // 0) + 1;
				$weights[$best_c]{$f} = ($weights[$best_c]{$f} // 0) - 1;
			}
		}
	}
	return {
		kind => 'perceptron',
		classes => $classes,
		class_ix => \%class_ix,
		dim => $dim,
		weights => \@weights,
	};
}

sub _guide_learn_predict_perceptron {
	my ($model, $row) = @_;
	my $feat = &_guide_learn_feature_indices($row, $model->{'dim'});
	my ($best, $best_c) = (-1e300, 0);
	for my $c (0 .. $#{$model->{'classes'}}) {
		my $s = 0;
		$s += $model->{'weights'}[$c]{$_} // 0 foreach @{$feat};
		if ($s > $best) { $best = $s; $best_c = $c }
	}
	return $model->{'classes'}[$best_c];
}

# The prompt form of that memory: one short sentence the prompt can carry, or
# '' when no successful action turn is close enough. It never carries the
# earlier answer or any action_args, so a hint cannot leak a private value.
# With eight or more labelled acting turns over at least two actions the
# perceptron predicts; below that the bounded weighted memory is the fallback.
# Training over the bounded ledger window is pure Perl and not cheap, and a
# voice turn asks for the hint twice (the shared prompt and the voice lessons
# block). Reuse the model while the rows it was trained on are unchanged.
my ($GUIDE_LEARN_MODEL_SIG, $GUIDE_LEARN_MODEL);
sub _guide_learn_model_cached {
	my ($rows) = @_;
	my $sig = join("\x1e", scalar(@{$rows || []}), map {
		join("\x1f",
			$_->{'uuid'} // '', $_->{'action'} // '', $_->{'timestamp'} // '',
			$_->{'topic'} // '', $_->{'window_app'} // '', $_->{'question'} // '')
	} @{$rows || []});
	return $GUIDE_LEARN_MODEL
		if defined $GUIDE_LEARN_MODEL_SIG && $GUIDE_LEARN_MODEL_SIG eq $sig;
	my $model = &_guide_learn_train_perceptron($rows, dim => 4096, epochs => 8);
	$GUIDE_LEARN_MODEL_SIG = $sig;
	$GUIDE_LEARN_MODEL = $model;
	return $model;
}

sub _guide_turn_action_hint_lexical {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	return '' unless @{ &_guide_learn_tokens($opts->{'question'}) };
	my $rows = &guide_turn_recent({ successful => 1, limit => 200 });
	my @acting = grep { ref $_ eq 'HASH' && length($_->{'action'} // '') } @{ $rows || [] };
	my %class = map { $_->{'action'} => 1 } @acting;
	if (@acting >= 8 && scalar(keys %class) >= 2) {
		my $model = &_guide_learn_model_cached(\@acting);
		my $action = &_guide_learn_predict_perceptron($model, {
			question => $opts->{'question'},
			topic => $opts->{'topic'},
			window_app => $opts->{'window_app'},
		});
		return '' unless defined $action && length $action;
		return 'A similar request that worked used the action "' . $action
			. '"; prefer it when it fits.';
	}
	my $ranked = &_guide_turn_action_score($opts, $rows);
	return '' unless $ranked;
	return '' if $ranked->{'score'} < 0.40 || $ranked->{'margin'} < 0.05;
	return 'A similar request that worked used the action "' . $ranked->{'action'}
		. '"; prefer it when it fits.';
}

# The shared learned hint: the ledger's own words first, then the semantic
# index's learned layer. A question that paraphrases a successful turn has no
# lexical overlap, but its vector can still name the action that worked. Both
# surfaces (the typed Guide and the voice) call this, so they learn together.
sub guide_turn_action_hint {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $hint = &_guide_turn_action_hint_lexical($opts);
	return $hint if defined $hint && length $hint;
	my $question = defined $opts->{'question'} ? "$opts->{'question'}" : '';
	return '' unless length $question;
	my $sem = eval { &subs::semantic_scope($question) };
	return '' unless ref $sem eq 'HASH';
	# An action document (or a learned action turn) names the exact `do`; show it
	# as app/do so the prompt points at the action the executor will accept.
	my $do = $sem->{'action'} // '';
	if (length $do) {
		my $app = $sem->{'app'} // '';
		my $label = length($app) && $do !~ m{/} ? $app . '/' . $do : $do;
		return 'A similar request that worked used the action "' . $label
			. '"; prefer it when it fits.';
	}
	my $learned = $sem->{'learned'} || {};
	my $action = $learned->{'action'} // '';
	return '' unless length $action;
	return 'A similar request that worked used the action "' . $action
		. '"; prefer it when it fits.';
}

# The confident fast path: an action with a safe default that the ledger has
# already proved for a similar question. Only a read runs this way, and only
# when the score and the margin over the runner-up are both high. A question
# with a write-intent word never takes it, so "add milk" is left to the model.
# The labelled play_music action is the one exception and has its own predicate
# below: "play" is a write-intent word, so its request is read for the media
# query instead.
my %GUIDE_FAST_PARAMS = (
	money   => { mode => 'available' },
	weather => { when => 'now' },
	agenda  => { period => 'today' },
	brief   => {},
	# The other safe reads. Their real params come from the extractors below;
	# a row here is what makes the action eligible for the fast path at all.
	records => { kind => 'appointment', sort => 'newest', limit => '20' },
	recall  => { mode => 'friends' },
	measure => { measure => 'weight' },
	history => { which => 'last', kind => 'person' },
	person  => { field => 'who' },
	place   => { mode => 'where' },
	media   => { mode => 'count' },
	find    => {},
	lookup  => {},
	task    => { mode => 'open' },
	note    => { last => 1 },
	inventory_query => { mode => 'statistic', display => 'occurences' },
	warehouse_query => { mode => 'on_hand' },
	budget_query => { mode => 'status' },
	accounting_query => { mode => 'statement' },
	market_query => { mode => 'list' },
	store_query => { mode => 'open' },
	email_query => { mode => 'count', folder => 'inbox' },
	gallery_query => { mode => 'list' },
	news_query => { mode => 'latest' },
	office_query => { mode => 'list' },
	music_query => { mode => 'status' },
	people_query => { mode => 'list' },
	travel_query => { mode => 'counts' },
	appointments_query => { mode => 'list' },
	studio_query => { mode => 'status' },
	synth_query => { mode => 'status' },
	phone_query => { mode => 'recent' },
	chat_query => { mode => 'list' },
	embedded_query => { mode => 'status' },
	folders_query => { mode => 'status' },
	network_query => { mode => 'status' },
	health_query => { mode => 'status' },
	security_query => { mode => 'status' },
	sound_query => { mode => 'status' },
	notifications_query => { mode => 'list' },
	stage_query => { mode => 'status' },
	ide_query => { mode => 'status' },
	power_query => { mode => 'status' },
	clock_query => { mode => 'status' },
	workspace_query => { mode => 'status' },
);
my $GUIDE_FAST_SCORE = 0.75;
my $GUIDE_FAST_MARGIN = 0.25;

sub _guide_write_intent {
	my ($text) = @_;
	# A write verb keeps the write tools in the question-scoped prompt. "start
	# an appointment" is create's own word: without it the prompt dropped
	# create/remind/update and the model answered the request with help prose.
	my %write = map { $_ => 1 } qw(
		add create set delete remove pay send remind open play stop update undo buy sell confirm
		start begin book schedule make save move delay reschedule postpone
		transaction transactions income expense expenses sold bought earn earned
		receive received deposit deposited withdraw withdrew refund refunded transfer record ledger charged
	);
	my $flat = lc(defined $text ? "$text" : '');
	$flat =~ s/[^a-z0-9\s]//g;
	foreach my $word ( split /\s+/, $flat ) {
		return 1 if $write{$word};
		# a simple inflection: -s, -es, -ed, -d or -ing, with a dropped e
		# ("removing") or a doubled consonant ("stopping")
		foreach my $suffix (qw(ing ed es s)) {
			next unless $word =~ /\Q$suffix\E$/;
			my $base = substr($word, 0, length($word) - length($suffix));
			return 1 if $write{$base} || $write{$base . 'e'};
			return 1 if $base =~ s/(.)\1$/$1/ && $write{$base};
			last;
		}
	}
	return 0;
}

# The account named by a balance question, in the person's words, with a
# trailing "account" and leading question filler removed. Shapes: "balance of
# <name>", "how much ... in the <name> account", "what's in <name>", and
# "<name> balance". A question with no such phrase names no account.
sub _guide_money_account {
	my ($flat) = @_;
	my $name;
	if ($flat =~ /\bbalance\s+(?:of|in|for|on)\s+(?:my\s+|the\s+|our\s+)?([a-z0-9][a-z0-9 ]*)$/) {
		$name = $1;
	}
	elsif ($flat =~ /\bhow\s+much\b.*?\bin\s+(?:my\s+|the\s+|our\s+)?([a-z0-9][a-z0-9 ]*?)(?:\s+account)?$/) {
		$name = $1;
	}
	elsif ($flat =~ /\bwhat(?:s| is)?\s+in\s+(?:my\s+|the\s+|our\s+)?([a-z0-9][a-z0-9 ]*?)(?:\s+account)?$/) {
		$name = $1;
	}
	elsif ($flat =~ /^(.+?)\s+balance$/) {
		$name = $1;
	}
	return undef unless defined $name;
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/\s+account$//;
	while ($name =~ s/^(?:what\s+is|whats|what|how\s+much|how|much|is|are|the|my|our|please|do|does|i|have)\b\s*//) { }
	$name =~ s/\s+$//;
	return undef unless length $name;
	return undef if $name =~ /^(?:money|balance|account|total)$/;
	return $name;
}

# The provider accounts the money tool can read a balance from even when the
# ledger has no such account. The knowledge-data side adds the provider mode;
# naming the provider here is enough for the rule to choose it.
my %GUIDE_MONEY_PROVIDER = map { $_ => 1 } qw(ollama deepseek openrouter opencode cloudflare groq alibaba alibaba_subscription);

# Whether a name is a real ledger account, compared as the slug the ledger keys
# it by ("libro chequing" -> "libro_chequing"). The account rows are the
# authority; an unknown name is not passed as an account, so the read falls back
# to its all-accounts shape instead of answering 0.00 for a name nobody keeps.
sub _guide_money_account_valid {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name && length "$name";
	my $slug = lc "$name";
	$slug =~ s/[^a-z0-9]+/_/g;
	$slug =~ s/^_+|_+$//g;
	return 0 unless length $slug;
	my $rows = eval { &subs::db_query('select distinct app from ledger_accounts')->hashes } || [];
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		return 1 if lc($row->{'app'} // '') eq $slug;
	}
	return 0;
}

# The money parameters a clear balance/available question selects, or undef.
# "available" wins over a word that only looked like an account ("the available
# balance"), a provider name selects the provider mode, and an account that
# names no ledger row is dropped rather than read as zero. A general "how much
# money" reads every account and the answer sums them; one named account reads
# just that account, and several named accounts are summed. The remaining words
# pick the default figure.
sub _guide_money_params {
	my ($flat, $has) = @_;
	$has = {} unless ref $has eq 'HASH';
	my $available = $has->{'available'} ? 1 : 0;
	my $account = &_guide_money_account($flat);
	if (defined $account && length $account) {
		my $name = lc $account;
		$name =~ s/^\s+|\s+$//g;
		my $slug = $name;
		$slug =~ s/[^a-z0-9]+/_/g;
		$slug =~ s/^_+|_+$//g;
		return { mode => 'provider', account => $slug } if $GUIDE_MONEY_PROVIDER{$slug};
		return { mode => 'available' } if $name =~ /^(?:available|available balance|the available balance)$/;
		if ($name =~ /^(?:(?:all|my|our|the)\s+)?accounts?$|^every\s+account$|^all$/) {
			return $available ? { mode => 'available' } : { mode => 'balance' };
		}
		# One question can name several accounts to total ("cash and libro
		# chequing"). Every name must be a real ledger account; a mix with an
		# unknown name declines instead of reading a partial total as all of it.
		my @parts = grep { length } map {
			my $p = lc $_;
			$p =~ s/^\s+|\s+$//g;
			$p;
		} split /\s+and\s+|\s*&\s*|\s*,\s*/, $name;
		if (@parts > 1) {
			my @valid;
			foreach my $part (@parts) {
				return undef unless &_guide_money_account_valid($part);
				push @valid, $part;
			}
			return $available
				? { mode => 'available', accounts => \@valid }
				: { mode => 'balance', accounts => \@valid };
		}
		my $valid = &_guide_money_account_valid($account);
		# "the available balance of koho" asks for the available figure of a
		# named account: keep both the mode and the account instead of letting
		# the account phrase turn it back into the closing balance.
		if ($available) {
			return $valid
				? { mode => 'available', account => $account }
				: { mode => 'available' };
		}
		return { mode => 'balance', account => $account } if $valid;
	}
	return { mode => 'available' } if $available;
	return { mode => 'balance', account => 'cash' } if $has->{'cash'};
	return { mode => 'balance' } if $has->{'balance'};
	# A general "how much money do I have" reads the sum of the accounts. A
	# bare "how much cash" above still names the cash account on its own.
	return { mode => 'balance' } if $flat =~ /\bhow\s+much\s+(?:money|cash)\b/;
	return undef;
}

# The workspace fast path is defined below with the other extractors; the rule
# needs its name early so a common desk/window question is selected before the
# learned score. It stays undef until that assignment runs.
my $guide_fast_workspace;

# The clear-intent money rule: no ledger, no labels. A question that plainly
# asks for available cash or a balance is a safe read, so the Guide answers it
# in one turn even when the ledger has no labelled successes. A named account
# ("the balance of libro chequing", "how much is in the koho account") rides as
# "account" and the money executor reads just that account. "Cash" is the cash
# account's balance, not the runway's available figure. A write-intent or a
# different money figure never qualifies.
sub guide_turn_action_rule {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $question = defined $opts->{'question'} ? "$opts->{'question'}" : '';
	return undef unless length $question;
	# A clear time-with-person question is a recall read: "how much time have I
	# spent with Jim Eastman this year" goes straight to the recall tool without
	# a model. Only a person that resolves to one target qualifies; an ambiguous
	# or near-miss name stays with the model instead of guessing.
	if ($question =~ /\bhow\s+(?:much\s+time|many\s+(?:hours?|minutes?|seconds?))\b.*\b(?:spen[dt]|spending)\b.*\bwith\s+(.+)$/i) {
		my $tail = lc $1;
		$tail =~ s/[?.!,;:]+\s*$//;
		$tail =~ s/^\s+|\s+$//g;
		my $period = eval { &subs::_recall_period_word($tail) } || '';
		if (length $period) {
			my $person = $tail;
			if ($period eq 'all') {
				$person =~ s/\s+(?:all[\s-]*time|in\s+total|ever|all)\s*$//;
			}
			else {
				$person =~ s/\s+\Q$period\E\s*$//;
			}
			$person =~ s/^\s+|\s+$//g;
			if (length $person) {
				my $res = eval { &guide_resolve_target($person, kind => 'person') } || {};
				if (ref $res eq 'HASH' && $res->{'ok'}
					&& ref $res->{'target'} eq 'HASH'
					&& length($res->{'target'}->{'app'} // '')) {
					return { action => 'recall', params => {
						mode => 'time', person => $person,
						period => ($period eq 'all' ? 'all time' : $period),
					} };
				}
			}
		}
	}
	# The inventory panel and the warehouse shelf, read by the voice
	# funnel's own parsers: a question that settles on one app or item, one
	# period and one shape ("how many hours of programming three weeks
	# ago", "how much testing is on hand") goes straight to its tool, no
	# labels needed. Each parser declines whatever does not settle, and
	# both tools are reads, so no write-intent gate applies to them here -
	# a restock question ("how much should I buy to reach 2000") is advice
	# about a figure, not a purchase.
	# Budget before inventory: the inventory panel's own budget mode speaks
	# only value, full target and status, so a settled budget question
	# belongs to budget_query wherever both parsers could read it.
	my $budget_fast = eval { &subs::_voice_funnel_budget_params($question, {}) };
	return { action => 'budget_query', params => $budget_fast }
		if $budget_fast && ref $budget_fast eq 'HASH';
	my $inventory_fast = eval { &subs::_voice_funnel_inventory_params($question, {}) };
	return { action => 'inventory_query', params => $inventory_fast }
		if $inventory_fast && ref $inventory_fast eq 'HASH';
	my $warehouse_fast = eval { &subs::_voice_funnel_warehouse_params($question, {}) };
	return { action => 'warehouse_query', params => $warehouse_fast }
		if $warehouse_fast && ref $warehouse_fast eq 'HASH';
	my $market_fast = eval { &subs::_voice_funnel_market_params($question, {}) };
	return { action => 'market_query', params => $market_fast }
		if $market_fast && ref $market_fast eq 'HASH';
	my $store_fast = eval { &subs::_voice_funnel_store_params($question, {}) };
	return { action => 'store_query', params => $store_fast }
		if $store_fast && ref $store_fast eq 'HASH';
	my $email_fast = eval { &subs::_voice_funnel_email_params($question, {}) };
	return { action => 'email_query', params => $email_fast }
		if $email_fast && ref $email_fast eq 'HASH';
	my $gallery_fast = eval { &subs::_voice_funnel_gallery_params($question, {}) };
	return { action => 'gallery_query', params => $gallery_fast }
		if $gallery_fast && ref $gallery_fast eq 'HASH';
	my $news_fast = eval { &subs::_voice_funnel_news_params($question, {}) };
	return { action => 'news_query', params => $news_fast }
		if $news_fast && ref $news_fast eq 'HASH';
	my $office_fast = eval { &subs::_voice_funnel_office_params($question, {}) };
	return { action => 'office_query', params => $office_fast }
		if $office_fast && ref $office_fast eq 'HASH';
	my $music_fast = eval { &subs::_voice_funnel_music_params($question, {}) };
	return { action => 'music_query', params => $music_fast }
		if $music_fast && ref $music_fast eq 'HASH';
	my $people_fast = eval { &subs::_voice_funnel_people_params($question, {}) };
	return { action => 'people_query', params => $people_fast }
		if $people_fast && ref $people_fast eq 'HASH';
	my $travel_fast = eval { &subs::_voice_funnel_travel_params($question, {}) };
	return { action => 'travel_query', params => $travel_fast }
		if $travel_fast && ref $travel_fast eq 'HASH';
	my $appointments_fast = eval { &subs::_voice_funnel_appointments_params($question, {}) };
	return { action => 'appointments_query', params => $appointments_fast }
		if $appointments_fast && ref $appointments_fast eq 'HASH';
	my $studio_fast = eval { &subs::_voice_funnel_studio_params($question, {}) };
	return { action => 'studio_query', params => $studio_fast }
		if $studio_fast && ref $studio_fast eq 'HASH';
	my $synth_fast = eval { &subs::_voice_funnel_synth_params($question, {}) };
	return { action => 'synth_query', params => $synth_fast }
		if $synth_fast && ref $synth_fast eq 'HASH';
	my $phone_fast = eval { &subs::_voice_funnel_phone_params($question, {}) };
	return { action => 'phone_query', params => $phone_fast }
		if $phone_fast && ref $phone_fast eq 'HASH';
	my $chat_fast = eval { &subs::_voice_funnel_chat_params($question, {}) };
	return { action => 'chat_query', params => $chat_fast }
		if $chat_fast && ref $chat_fast eq 'HASH';
	my $embedded_fast = eval { &subs::_voice_funnel_embedded_params($question, {}) };
	return { action => 'embedded_query', params => $embedded_fast }
		if $embedded_fast && ref $embedded_fast eq 'HASH';
	my $folders_fast = eval { &subs::_voice_funnel_folders_params($question, {}) };
	return { action => 'folders_query', params => $folders_fast }
		if $folders_fast && ref $folders_fast eq 'HASH';
	my $network_fast = eval { &subs::_voice_funnel_network_params($question, {}) };
	return { action => 'network_query', params => $network_fast }
		if $network_fast && ref $network_fast eq 'HASH';
	my $health_fast = eval { &subs::_voice_funnel_health_params($question, {}) };
	return { action => 'health_query', params => $health_fast }
		if $health_fast && ref $health_fast eq 'HASH';
	my $security_fast = eval { &subs::_voice_funnel_security_params($question, {}) };
	return { action => 'security_query', params => $security_fast }
		if $security_fast && ref $security_fast eq 'HASH';
	my $sound_fast = eval { &subs::_voice_funnel_sound_params($question, {}) };
	return { action => 'sound_query', params => $sound_fast }
		if $sound_fast && ref $sound_fast eq 'HASH';
	my $notifications_fast = eval { &subs::_voice_funnel_notifications_params($question, {}) };
	return { action => 'notifications_query', params => $notifications_fast }
		if $notifications_fast && ref $notifications_fast eq 'HASH';
	my $stage_fast = eval { &subs::_voice_funnel_stage_params($question, {}) };
	return { action => 'stage_query', params => $stage_fast }
		if $stage_fast && ref $stage_fast eq 'HASH';
	my $ide_fast = eval { &subs::_voice_funnel_ide_params($question, {}) };
	return { action => 'ide_query', params => $ide_fast }
		if $ide_fast && ref $ide_fast eq 'HASH';
	my $power_fast = eval { &subs::_voice_funnel_power_params($question, {}) };
	return { action => 'power_query', params => $power_fast }
		if $power_fast && ref $power_fast eq 'HASH';
	my $clock_fast = eval { &subs::_voice_funnel_clock_params($question, {}) };
	return { action => 'clock_query', params => $clock_fast }
		if $clock_fast && ref $clock_fast eq 'HASH';
	my $workspace_fast = $guide_fast_workspace ? $guide_fast_workspace->($question) : undef;
	return { action => 'workspace_query', params => $workspace_fast }
		if $workspace_fast && ref $workspace_fast eq 'HASH';
	# No accounting branch here: bills, biggest expense and payment-due
	# questions are money figures the money rule below deliberately leaves
	# to the model (t/600 pins that decline), and the accounting reads
	# reach the screen through the learned fast path below once a labelled
	# turn has taught them, exactly as the money figures do.
	# A "last transaction at <vendor>" question is one statement row over all
	# time, not a money figure: settle it here so a model cannot default the
	# period to this month or the count to five. Its own nouns ("transaction",
	# "expense") are also write-intent words, so the write guard runs on the
	# sentence with those read nouns masked out.
	my $last_txn = eval { &subs::_voice_funnel_accounting_params($question, {}) };
	if (ref $last_txn eq 'HASH'
		&& ($last_txn->{'mode'} // '') eq 'statement'
		&& ($last_txn->{'count'} // 0) == 1
		&& ($last_txn->{'period'} // '') eq 'all time'
		&& length($last_txn->{'vendor'} // '')) {
		my $guard = lc $question;
		$guard =~ s/\b(?:transactions?|expenses?|purchases?|payments?)\b//g;
		return { action => 'accounting_query', params => $last_txn }
			unless &_guide_write_intent($guard);
	}
	return undef if &_guide_write_intent($question);
	my $flat = lc $question;
	$flat =~ s/[^a-z0-9\s]//g;
	$flat =~ s/^\s+|\s+$//g;
	my %has = map { $_ => 1 } split /\s+/, $flat;
	foreach my $word (qw(spend spending spent paid pay paying payment payments bill bills owe owed owes worth net runway biggest crypto coin coins holdings)) {
		return undef if $has{$word};
	}
	my $money = &_guide_money_params($flat, \%has);
	return { action => 'money', params => $money } if $money;
	return { action => 'money', params => { mode => 'balance' } }
		if $flat =~ /\bhow\s+much\s+money\b/;
	return undef;
}

# Each defaulted read answers only the intent it was built for. A question
# that names a different money figure, weather time or agenda period is left
# to the model, so a coarse default can never answer the wrong question.
my %GUIDE_FAST_INTENT = (
	money => {
		any  => [ qw(available cash balance) ],
		none => [ qw(spend spending spent paid pay paying payment payments bill bills owe owed owes worth net runway biggest crypto coin coins holdings) ],
	},
	weather => {
		any  => [ qw(now current currently) ],
		none => [ qw(tomorrow yesterday tonight past forecast week weekend month year last next highlow) ],
	},
	agenda => {
		any  => [ qw(today) ],
		none => [ qw(tomorrow yesterday week weekend month year last next later) ],
	},
	brief => {},
	workspace_query => {
		any  => [ qw(workspace workspaces desk desks window windows machine machines laptop phone host room rooms roster rosters active closed stale) ],
		none => [ qw(calendar appointment appointments email mail compose send spreadsheet document documents file files folder folders coding code terminal program music track album photo photos video videos budget money ledger inventory stock warehouse recipe meal workout weight temperature thermostat light lights lock alarm timer reminder) ],
	},
);

# Helpers for the extra safe reads. They are lexical coderefs, not named subs,
# so the domain loader's name map is unchanged. Every extractor answers only the
# shape it was built for; an ambiguous or differently-shaped question returns
# undef and the model keeps the turn.
my $guide_fast_text = sub {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9']+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
};
my $guide_fast_flat = sub {
	my $s = $guide_fast_text->($_[0]);
	$s =~ s/'//g;
	return $s;
};
my $guide_fast_period = sub {
	my ($flat) = @_;
	return 'today' if $flat =~ /\btoday\b/;
	return 'yesterday' if $flat =~ /\byesterday\b/;
	return 'last week' if $flat =~ /\blast week\b/;
	return 'this week' if $flat =~ /\bthis week\b/;
	return 'last month' if $flat =~ /\blast month\b/;
	return 'this month' if $flat =~ /\bthis month\b/;
	return 'last year' if $flat =~ /\blast year\b/;
	return 'this year' if $flat =~ /\bthis year\b/;
	return undef;
};
my $guide_fast_query_value = sub {
	my ($q) = @_;
	return undef unless defined $q;
	$q =~ s/^\s+|\s+$//g;
	1 while $q =~ s/\s+(?:please|for me|right now|now)$//;
	return undef unless length $q;
	my @w = grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $q;
	return undef unless @w;
	return $q;
};
my $guide_fast_query = sub {
	my ($text, $re) = @_;
	return undef unless defined $text && $text =~ $re;
	return $guide_fast_query_value->($1);
};

my $guide_fast_records = sub {
	my ($text, $flat) = @_;
	my $kind;
	if    ($flat =~ /\bappointment\s+(?:log|records?)\b/ || $flat =~ /\brecords?\s+(?:of|for)\s+appointments?\b/) { $kind = 'appointment' }
	elsif ($flat =~ /\bnotes?\s+records?\b/ || $flat =~ /\brecords?\s+(?:of|for)\s+notes?\b/) { $kind = 'note' }
	elsif ($flat =~ /\bplace\s+(?:fixes|records?)\b/ || $flat =~ /\brecords?\s+(?:of|for)\s+places?\b/) { $kind = 'place' }
	elsif ($flat =~ /\bmeasure(?:ment)?\s+(?:records?|readings?)\b/) { $kind = 'measure' }
	elsif ($flat =~ /\bevaluation\s+records?\b/) { $kind = 'evaluation' }
	return undef unless defined $kind;
	# A count, a sum or a named period needs the model's own bounding.
	return undef if $flat =~ /\b(?:how many|count|total|sum|this|last|today|yesterday|week|month|year)\b/;
	return { kind => $kind, sort => 'newest', limit => '20' };
};

my $guide_fast_recall = sub {
	my ($text, $flat) = @_;
	return { mode => 'friends' } if $flat =~ /\b(?:who\s+are\s+my\s+friends|my\s+friends)\b/;
	my $period = $guide_fast_period->($flat);
	if ($flat =~ /\bwho\s+(?:have\s+i|did\s+i)\s+seen\b/ || $flat =~ /\bpeople\s+i\s+(?:have\s+seen|saw)\b/) {
		return undef unless defined $period;
		return { mode => 'people', period => $period };
	}
	if ($flat =~ /\b(?:who\s+have\s+i\s+not\s+seen|who\s+haven'?t\s+i\s+seen|unseen)\b/) {
		return undef unless defined $period;
		return { mode => 'unseen', period => $period };
	}
	if ($flat =~ /\bwho\s+(?:did\s+i|do\s+i)\s+spend\s+the\s+most\s+time\s+with\b/) {
		return undef unless defined $period;
		return { mode => 'most_time', period => $period };
	}
	return undef;
};

my $guide_fast_measure = sub {
	my ($text, $flat) = @_;
	if ($flat =~ /\b(?:last|latest|most recent)\b.*\bweigh(?:t|ed|ing)?\b/ || $flat =~ /\bwhen\s+did\s+i\s+last\s+weigh\b/) {
		return { measure => 'weight', when => 'last' };
	}
	if ($flat =~ /\bweigh(?:t|ed|ing)?\b/ && $flat =~ /\b(?:trend|trending|gaining|losing|lost|gained|progress|going)\b/) {
		return { measure => 'weight', when => 'trend' };
	}
	if ($flat =~ /\bsteps?\b/ && $flat =~ /\b(?:goal|target|budget|on track|on target)\b/) {
		return { measure => 'steps', when => 'goal' };
	}
	if ($flat =~ /\bsteps?\b/ && $flat =~ /\b(?:how many|take|took|walked|count|number)\b/) {
		return { measure => 'steps', period => ($flat =~ /\bweek\b/ ? 'week' : 'day') };
	}
	if ($flat =~ /\bhow\s+(?:much|long|did)\b.*\bsleep\b/ || $flat =~ /\bsleep\b.*\blast night\b/) {
		return { measure => 'sleep', when => 'last night' };
	}
	if ($flat =~ /\bwhat\s+(?:did|have|was)\s+(?:i|we)\s+(?:measure|measured|record|recorded|log|logged)\b/ && $flat =~ /\btoday\b/) {
		return { measure => 'today' };
	}
	if ($flat =~ /\bhow\s+far\b.*\bwalk(?:ed|ing)?\b/ || $flat =~ /\bwalk(?:ed|ing)?\b.*\bhow\s+far\b/) {
		return { measure => 'walk', period => ($guide_fast_period->($flat) // 'month') };
	}
	return { measure => 'weight' } if $flat =~ /\bweight\b/;
	return undef;
};

my $guide_fast_history = sub {
	my ($text, $flat) = @_;
	my ($which, $kind, $q);
	if ($flat =~ /\bwhen\s+did\s+i\s+last\s+(see|seen|saw|visit|visited)\b\s*(.+)$/) {
		($which, $kind, $q) = ('last', ($1 =~ /visit/ ? 'visit' : 'person'), $2);
	}
	elsif ($flat =~ /\bwhen\s+was\s+i\s+last\s+(?:at|in)\s+(.+)$/) {
		($which, $kind, $q) = ('last', 'visit', $1);
	}
	elsif ($flat =~ /\bwhen\s+did\s+i\s+first\s+(see|seen|saw|visit|visited)\b\s*(.+)$/) {
		($which, $kind, $q) = ('first', ($1 =~ /visit/ ? 'visit' : 'person'), $2);
	}
	elsif ($flat =~ /\bhow\s+many\s+times\s+(?:have\s+i|did\s+i)\s+(see|seen|saw|visit|visited|been\s+to|went\s+to|go\s+to)\b\s*(.+)$/) {
		($which, $kind, $q) = ('count', ($1 =~ /visit|been|went|go/ ? 'visit' : 'person'), $2);
	}
	elsif ($flat =~ /\bhow\s+long\s+was\s+my\s+last\s+visit\s+to\s+(.+)$/) {
		($which, $kind, $q) = ('duration', 'visit', $1);
	}
	elsif ($flat =~ /\bwhen\s+is\s+the\s+next\s+time\s+i\s+(see|seen|visit|visited)\b\s*(.+)$/) {
		($which, $kind, $q) = ('next', ($1 =~ /visit/ ? 'visit' : 'person'), $2);
	}
	else { return undef }
	$q =~ s/^\s+|\s+$//g;
	$q =~ s/^(?:the|my|our|a|an)\s+// if $kind eq 'person';
	return undef unless length $q;
	my @w = grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $q;
	return undef unless @w;
	return { query => $q, which => $which, kind => $kind };
};

my $guide_fast_person = sub {
	my ($text, $flat) = @_;
	$text = $guide_fast_text->($text);
	my ($q, $field);
	if ($text =~ /\bwhat(?:'s|s| is)\s+(.+?)'s\s+(phone(?:\s+number)?|email|birthday)\b/) {
		($q, $field) = ($1, $2);
		$field = 'phone' if $field =~ /^phone/;
	}
	elsif ($text =~ /\b(.+?)'s\s+(phone(?:\s+number)?|email|birthday)\b/) {
		($q, $field) = ($1, $2);
		$field = 'phone' if $field =~ /^phone/;
	}
	elsif ($text =~ /\bhow\s+do\s+i\s+know\s+(.+)$/) { ($q, $field) = ($1, 'relationship') }
	elsif ($text =~ /\bwho\s+is\s+(.+)$/) { ($q, $field) = ($1, 'who') }
	else { return undef }
	$q =~ s/^\s+|\s+$//g;
	$q =~ s/^(?:my|our|the)\s+//;
	return undef unless length $q;
	my @w = grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $q;
	return undef unless @w;
	return { query => $q, field => $field };
};

my $guide_fast_place = sub {
	my ($text, $flat) = @_;
	return { mode => 'where' } if $flat =~ /\bwhere\s+am\s+i\b/;
	return { mode => 'most' } if $flat =~ /\b(?:which\s+place\b.*\b(?:most|often)|where\s+do\s+i\s+(?:go|visit)\s+most)\b/;
	if ($flat =~ /\bwhere\s+(?:did\s+i\s+go|was\s+i)\b/) {
		my $period = $guide_fast_period->($flat);
		return undef unless defined $period && $period =~ /^(?:today|yesterday|this week|last week)$/;
		return { mode => 'day', period => $period };
	}
	return undef;
};

my $guide_fast_media = sub {
	my ($text, $flat) = @_;
	my $t = $guide_fast_text->($text);
	if ($flat =~ /\bhow\s+many\s+(?:photos?|videos?|pictures?)\b/) {
		my $q = $guide_fast_query->($t, qr/\bhow\s+many\s+(?:photos?|videos?|pictures?)\s+(?:from|in|of)\s+(.+)$/);
		my %p = (mode => 'count');
		$p{'query'} = $q if defined $q;
		return \%p;
	}
	if ($flat =~ /\bnext\s+episode\b/) {
		my $q = $guide_fast_query->($t, qr/\bnext\s+episode\s+(?:of|from)\s+(.+)$/);
		my %p = (mode => 'next');
		$p{'query'} = $q if defined $q;
		return \%p;
	}
	if ($flat =~ /\b(?:last|latest|newest)\s+drawing\b/ || $flat =~ /\bmarker\s+session\b/) {
		return { mode => 'drawing' };
	}
	return undef;
};

my $guide_fast_find = sub {
	my ($text, $flat) = @_;
	my $s = $guide_fast_text->($text);
	1 while $s =~ s/^(?:can you|could you|would you|will you|please|hey|okay|ok|let's|lets)\s+//;
	my $q;
	if    ($s =~ /^(?:find|search(?:\s+for)?|look\s+up|lookup|show\s+me)\s+(.+)$/) { $q = $1 }
	elsif ($s =~ /^where\s+is\s+(?:my|the|our)\s+(.+)$/) { $q = $1 }
	return undef unless defined $q;
	$q = $guide_fast_query_value->($q);
	return undef unless defined $q;
	return { query => $q };
};

my $guide_fast_lookup = sub {
	my ($text, $flat) = @_;
	my $s = $guide_fast_text->($text);
	1 while $s =~ s/^(?:can you|could you|would you|will you|please|hey|okay|ok|let's|lets)\s+//;
	my $q;
	if    ($s =~ /^(?:look\s*up|lookup|find\s+the\s+value\s+of)\s+(.+)$/) { $q = $1 }
	elsif ($s =~ /^what(?:'s|s| is)\s+my\s+(.+)$/) { $q = $1 }
	elsif ($s =~ /^what(?:'s|s| is)\s+the\s+(.+)$/) { $q = $1 }
	return undef unless defined $q;
	$q = $guide_fast_query_value->($q);
	return undef unless defined $q;
	return { query => $q };
};

my $guide_fast_task = sub {
	my ($text, $flat) = @_;
	return { mode => 'due' } if $flat =~ /\b(?:tasks?\s+due|due\s+tasks?|what(?:'s| is)\s+due\s+today)\b/;
	return undef;
};

# The inventory panel and the warehouse shelf share the voice funnel's
# parsers: once a labelled turn has taught the scorer, the same settled
# question reaches the same tool with the same params, on the watch and on
# the screen alike.
my $guide_fast_inventory = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_inventory_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_email = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_email_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_gallery = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_gallery_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_news = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_news_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_office = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_office_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_music = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_music_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_people = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_people_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_travel = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_travel_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_appointments = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_appointments_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_studio = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_studio_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_synth = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_synth_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_phone = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_phone_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_chat = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_chat_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_embedded = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_embedded_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_folders = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_folders_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_network = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_network_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_health = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_health_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_security = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_security_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_sound = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_sound_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_notifications = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_notifications_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_stage = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_stage_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_ide = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_ide_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_power = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_power_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_clock = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_clock_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

# Workspace phrases the desk itself can answer. It declines a command and any
# question another app owns (the calendar, mail, files, music, money, the
# shelf), so a generic "workspace" sentence is left to the model rather than
# turned into a made-up desk read. The desk in front is local: active/host
# answers still decline in the domain when the browser sends no local payload.
$guide_fast_workspace = sub {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9'\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/(?:'s|s')/s/g;
	return undef unless length $s;
	# A command is the desk's action, not this read.
	return undef if $s =~ /^(?:please\s+)?(?:open|close|switch|move|create|delete|remove|rename|rehost|share|stop|start|minimi[sz]e|maximi[sz]e|restore|pin|unpin)\b/;
	# The neighbouring apps keep their own reads.
	return undef if $s =~ /\b(?:calendar|appointments?|email|mail|compose|send|spreadsheet|documents?|files?|folders?|coding|code|terminal|program|music|track|album|photos?|videos?|budget|money|ledger|inventory|stock|warehouse|recipes?|meals?|workouts?|weight|temperature|thermostat|lights?|lock|alarm|timer|reminder)\b/;

	return { mode => 'active' }
		if $s =~ /\b(?:which|what)\s+(?:workspace|desk)\s+(?:am\s+i|are\s+we|is\s+(?:this|the\s+front))\b/
			|| $s =~ /\b(?:my|this|the)\s+(?:active|current|front)\s+(?:workspace|desk)\b/;
	return { mode => 'host' }
		if $s =~ /\b(?:which|what)\s+machine\s+hosts\s+(?:this|my|the)\s+desk\b/
			|| $s =~ /\bwho\s+hosts\s+(?:this|my|the)\s+desk\b/;
	if ($s =~ /\b(?:which|what)\s+machine\s+hosts\s+(?:the\s+|my\s+)?(.+)$/) {
		my $desk = $guide_fast_query_value->($1);
		return defined $desk ? { mode => 'host', desk => $desk } : { mode => 'host' };
	}
	# "what's open on the laptop" and "what is open on my phone" read that
	# machine's roster; "what's open" with no machine is the screen's own desk.
	if ($s =~ /\bwhat(?:s| is)?\s+open\s+on\s+(?:the\s+|my\s+|our\s+)?(.+)$/
		|| $s =~ /\b(?:which|what)\s+windows?\s+(?:are\s+)?on\s+(?:the\s+|my\s+|our\s+)?(.+)$/) {
		my $machine = $guide_fast_query_value->($1);
		$machine =~ s/\s+(?:right\s+now|now)$// if defined $machine;
		return defined $machine ? { mode => 'windows', machine => $machine } : { mode => 'windows' };
	}
	return { mode => 'windows' } if $s =~ /^(?:whats|what\s+is)\s+open\b/;
	if ($s =~ /\bis\s+(?:the\s+|my\s+|our\s+)?(.+?)\s+(?:online|up|awake|connected|offline)\b/) {
		my $machine = $guide_fast_query_value->($1);
		return defined $machine ? { mode => 'machine', machine => $machine } : undef;
	}
	return { mode => 'activity' }
		if $s =~ /\b(?:whats|what\s+is|what\s+are|which)\b.*\b(?:using|use|usage)\b.*\b(?:cpu|ram|memory|processor)\b/
			|| $s =~ /\b(?:cpu|ram|memory|load|battery)\b.*\b(?:usage|using|busy|hot|overloaded|activity)\b/
			|| $s =~ /^(?:machine|computer)\s+(?:health|activity)\b/;
	return { mode => 'rooms' }
		if $s =~ /\b(?:saved\s+rooms|rooms\s+(?:are\s+)?saved|what\s+rooms|which\s+rooms|list\s+(?:the\s+)?rooms)\b/;
	return { mode => 'closed' }
		if $s =~ /\b(?:what|which)\b.*\b(?:closed|close)\b.*\b(?:today|window|windows)\b/
			|| $s =~ /\bclosed\s+(?:today|windows?)\b/;
	return { mode => 'stale' }
		if $s =~ /\bstale\b/ && $s =~ /\b(?:roster|rosters|window|windows|desk|desks)\b/;
	return { mode => 'counts' }
		if $s =~ /\bhow\s+many\b.*\b(?:desks|workspaces|windows|machines|rooms)\b/;
	return { mode => 'desks' }
		if $s =~ /\b(?:what|which|list|show)\b.*\b(?:desks|workspaces)\b/;
	return { mode => 'machines' }
		if $s =~ /\b(?:what|which|list|show)\b.*\b(?:machines|computers)\b/;
	return { mode => 'status' }
		if $s =~ /\b(?:workspace|workspaces|desk|desks)\s+(?:status|overview|summary)\b/;
	return undef;
};

my $guide_fast_market = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_market_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_store = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_store_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_accounting = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_accounting_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_budget = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_budget_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_warehouse = sub {
	my ($text, $flat) = @_;
	my $params = eval { &subs::_voice_funnel_warehouse_params($text, {}) };
	return (defined $params && ref $params eq 'HASH') ? $params : undef;
};

my $guide_fast_note = sub {
	my ($text, $flat) = @_;
	if ($flat =~ /\b(?:read|show)\s+my\s+last\s+note\b/ || $flat =~ /\bmy\s+last\s+note\b/ || $flat =~ /^what(?:'s|s| is)\s+my\s+last\s+note\b/) {
		return { last => 1 };
	}
	if ($flat =~ /\b(?:what\s+did\s+i\s+note|notes?)\s+about\s+(.+)$/) {
		my $q = $guide_fast_query_value->($1);
		return defined $q ? { query => $q } : undef;
	}
	if ($flat =~ /\bwhat\s+did\s+i\s+(?:write|note)\s+(today|yesterday|this\s+week)\b/) {
		my $p = $1;
		$p =~ s/\s+/ /g;
		return { period => $p };
	}
	return undef;
};

# The params the default is safe for, or undef when the question does not ask
# for it. money separates a balance question (mode=balance, the account closing
# balances) from available cash (mode=available, the runway's available
# figure); the other reads have one default each.
sub _guide_fast_params {
	my ($action, $text, $opts) = @_;
	return undef unless exists $GUIDE_FAST_PARAMS{$action};
	my $flat = $guide_fast_flat->($text);
	if    ($action eq 'records') { return $guide_fast_records->($text, $flat) }
	elsif ($action eq 'recall')  { return $guide_fast_recall->($text, $flat) }
	elsif ($action eq 'measure') { return $guide_fast_measure->($text, $flat) }
	elsif ($action eq 'history') { return $guide_fast_history->($text, $flat) }
	elsif ($action eq 'person')  { return $guide_fast_person->($text, $flat) }
	elsif ($action eq 'place')   { return $guide_fast_place->($text, $flat) }
	elsif ($action eq 'media')   { return $guide_fast_media->($text, $flat) }
	elsif ($action eq 'find')    { return $guide_fast_find->($text, $flat) }
	elsif ($action eq 'lookup')  { return $guide_fast_lookup->($text, $flat) }
	elsif ($action eq 'task')    { return $guide_fast_task->($text, $flat) }
	elsif ($action eq 'note')    { return $guide_fast_note->($text, $flat) }
	elsif ($action eq 'inventory_query') { return $guide_fast_inventory->($text, $flat) }
	elsif ($action eq 'warehouse_query') { return $guide_fast_warehouse->($text, $flat) }
	elsif ($action eq 'budget_query') { return $guide_fast_budget->($text, $flat) }
	elsif ($action eq 'accounting_query') { return $guide_fast_accounting->($text, $flat) }
	elsif ($action eq 'market_query') { return $guide_fast_market->($text, $flat) }
	elsif ($action eq 'email_query') { return $guide_fast_email->($text, $flat) }
	elsif ($action eq 'gallery_query') { return $guide_fast_gallery->($text, $flat) }
	elsif ($action eq 'news_query') { return $guide_fast_news->($text, $flat) }
	elsif ($action eq 'store_query') { return $guide_fast_store->($text, $flat) }
	elsif ($action eq 'office_query') { return $guide_fast_office->($text, $flat) }
	elsif ($action eq 'music_query') { return $guide_fast_music->($text, $flat) }
	elsif ($action eq 'people_query') { return $guide_fast_people->($text, $flat) }
	elsif ($action eq 'travel_query') { return $guide_fast_travel->($text, $flat) }
	elsif ($action eq 'appointments_query') { return $guide_fast_appointments->($text, $flat) }
	elsif ($action eq 'studio_query') { return $guide_fast_studio->($text, $flat) }
	elsif ($action eq 'synth_query') { return $guide_fast_synth->($text, $flat) }
	elsif ($action eq 'phone_query') { return $guide_fast_phone->($text, $flat) }
	elsif ($action eq 'chat_query') { return $guide_fast_chat->($text, $flat) }
	elsif ($action eq 'embedded_query') { return $guide_fast_embedded->($text, $flat) }
	elsif ($action eq 'folders_query') { return $guide_fast_folders->($text, $flat) }
	elsif ($action eq 'network_query') { return $guide_fast_network->($text, $flat) }
	elsif ($action eq 'health_query') { return $guide_fast_health->($text, $flat) }
	elsif ($action eq 'security_query') { return $guide_fast_security->($text, $flat) }
	elsif ($action eq 'sound_query') { return $guide_fast_sound->($text, $flat) }
	elsif ($action eq 'notifications_query') { return $guide_fast_notifications->($text, $flat) }
	elsif ($action eq 'stage_query') { return $guide_fast_stage->($text, $flat) }
	elsif ($action eq 'ide_query') { return $guide_fast_ide->($text, $flat) }
	elsif ($action eq 'power_query') { return $guide_fast_power->($text, $flat) }
	elsif ($action eq 'clock_query') { return $guide_fast_clock->($text, $flat) }
	elsif ($action eq 'workspace_query') { return $guide_fast_workspace->($text, $flat) }
	# The legacy reads keep their own flattening so the money-account extractor
	# still sees "what's" as one word.
	my $legacy = lc(defined $text ? "$text" : '');
	$legacy =~ s/[^a-z0-9\s]//g;
	my $rule = $GUIDE_FAST_INTENT{$action};
	return undef unless $rule;
	return {} unless %{$rule};   # brief takes no arguments and asks for a digest
	my %has = map { $_ => 1 } split /\s+/, $legacy;
	foreach my $word ( @{ $rule->{'none'} || [] } ) {
		return undef if $has{$word};
	}
	if ($action eq 'money') {
		return &_guide_money_params($legacy, \%has);
	}
	foreach my $word ( @{ $rule->{'any'} || [] } ) {
		return { %{ $GUIDE_FAST_PARAMS{$action} } } if $has{$word};
	}
	return undef;
}

# A clear imperative play request, as the query play_music should run. One
# optional polite prefix, then a play verb, then the person's own remaining
# words; trailing politeness is dropped. The query is never an earlier answer,
# and it must name something to play rather than a transport control or a
# second write intent. "play music", "play something" and "play it" name
# nothing, so they fall through; "play the test band and remind me" is two
# intents, not a play. Returns { query => ... } or undef.
my $guide_play_fast_params = sub {
	my ($text) = @_;
	my $flat = lc(defined $text ? "$text" : '');
	$flat =~ s/['\x{2019}]//g;   # keep a contraction together: i'd -> id, let's -> lets
	$flat =~ s/[^a-z0-9]+/ /g;   # punctuation and runs of whitespace -> one space
	$flat =~ s/^\s+|\s+$//g;
	return undef unless length $flat;
	# An optional polite prefix; the first word after it must be a play verb.
	foreach my $prefix (
		'i would like to', 'id like to', 'i want to',
		'can you', 'could you', 'would you', 'will you',
		'please', 'hey', 'okay', 'ok', 'lets',
	) {
		if ($flat =~ /^\Q$prefix\E(?:\s+|$)/) {
			$flat =~ s/^\Q$prefix\E\s*//;
			last;
		}
	}
	return undef unless length $flat;
	my $query;
	if    ($flat =~ /^put\s+on(?:\s+(.*))?$/)    { $query = $1 }
	elsif ($flat =~ /^listen\s+to(?:\s+(.*))?$/) { $query = $1 }
	elsif ($flat =~ /^play(?:\s+(.*))?$/)        { $query = $1 }
	elsif ($flat =~ /^watch(?:\s+(.*))?$/)       { $query = $1 }
	elsif ($flat =~ /^start(?:\s+(.*))?$/)       { $query = $1 }
	else                                         { return undef }
	$query = defined $query ? $query : '';
	$query =~ s/^\s+|\s+$//g;
	# Trailing politeness is not part of what to play. The leading (?:^|\s)
	# keeps "snow" from losing its last three letters.
	1 while $query =~ s/(?:^|\s)(?:right\s+now|for\s+me|please|now)$//;
	$query =~ s/^\s+|\s+$//g;
	return undef unless length $query;
	# A trailing place phrase that names a real machine is where to play, not
	# part of what to play: "play elliott smith on the laptop" searches for
	# "elliott smith" on that machine. A title that merely contains "on the" is
	# kept, because the name after it does not resolve to a machine. A phrase
	# with no title before it strips to nothing and falls through rather than
	# playing locally.
	my $machine = '';
	{
		my ($what, $where) = ('', '');
		if ($query =~ /^(.*)\s+(?:on|in|at)\s+(.+)$/s) {
			($what, $where) = ($1, $2);
		}
		elsif ($query =~ /^(?:on|in|at)\s+(.+)$/s) {
			($what, $where) = ('', $1);
		}
		if (length $where) {
			$where =~ s/^\s+|\s+$//g;
			my $resolved = eval { &Manager::remote_machine_by_words($where) } || '';
			if (length $resolved) {
				$query = $what;
				$query =~ s/^\s+|\s+$//g;
				$machine = $resolved;
			}
		}
	}
	return undef unless length $query;
	my @words = split /\s+/, $query;
	my %meaningless = map { $_ => 1 }
		qw(music something anything stuff it that this more some);
	my %control = map { $_ => 1 }
		qw(pause paused stop next previous rewind seek volume mute unmute shuffle);
	return undef unless grep { !$meaningless{$_} } @words;
	return undef if grep { $control{$_} } @words;
	return undef if &_guide_write_intent($query);
	return length $machine ? { query => $query, machine => $machine } : { query => $query };
};

# { action, params, score, margin } when one defaultable read is confidently
# the action that worked for this question and the question asks for that
# read's default; undef otherwise. It never carries an earlier answer, an error
# or action_args - only the action and the safe defaults the executor needs.
# play_music is not a defaulted read: it carries the person's own query and is
# read by its own predicate, so "play" stays a write-intent word everywhere
# else.
sub guide_turn_action_fast {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $question = defined $opts->{'question'} ? "$opts->{'question'}" : '';
	return undef unless length $question;
	my $ranked = &_guide_turn_action_score($opts);
	return undef unless $ranked;
	my $action = $ranked->{'action'};
	return undef if $ranked->{'score'} < $GUIDE_FAST_SCORE;
	return undef if $ranked->{'margin'} < $GUIDE_FAST_MARGIN;
	my $params;
	if ($action eq 'play_music') {
		$params = $guide_play_fast_params->($question);
	}
	else {
		return undef unless exists $GUIDE_FAST_PARAMS{$action};
		return undef if &_guide_write_intent($question);
		$params = &_guide_fast_params($action, $question, $opts);
	}
	return undef unless $params;
	return {
		action => $action,
		params => $params,
		score  => 0 + sprintf('%.3f', $ranked->{'score'}),
		margin => 0 + sprintf('%.3f', $ranked->{'margin'}),
	};
}

sub guide_rule_candidates {
	my $rows = &guide_turn_recent({ limit => 500 });
	my %groups;
	my @order;
	foreach my $row ( @{ $rows || [] } ) {
		my $q = defined $row->{'question'} ? lc "$row->{'question'}" : '';
		$q =~ s/[^a-z0-9\s]//g;
		my @words = grep { length($_) > 1 && !$GUIDE_RULE_STOP{$_} } split /\s+/, $q;
		next unless @words;
		@words = @words[0 .. 7] if @words > 8;
		my $topic = defined $row->{'topic'} ? "$row->{'topic'}" : '';
		my $key = $topic . "\x1f" . join(' ', @words);
		if (!exists $groups{$key}) {
			$groups{$key} = { topic => $topic, words => \@words, good => 0, bad => 0 };
			push @order, $key;
		}
		my $g = $groups{$key};
		my $verdict = defined $row->{'verdict'} ? "$row->{'verdict'}" : '';
		my $outcome = defined $row->{'outcome'} ? "$row->{'outcome'}" : '';
		my $good = ($verdict eq '1' || $outcome eq 'confirmed' || $outcome eq 'verified')
			&& $verdict ne '0'
			&& $outcome ne 'failed' && $outcome ne 'undone';
		my $bad = ($verdict eq '0' || $outcome eq 'failed' || $outcome eq 'undone');
		if ($good) { $g->{'good'}++ }
		elsif ($bad) { $g->{'bad'}++ }
	}
	my @cand;
	my %settled = map { $_ => 1 } @{ &guide_rule_dismissed_read() };
	foreach my $r ( @{ &guide_rules_read() } ) {
		my $sig = &guide_rule_signature($r->{'match'});
		$settled{$sig} = 1 if length $sig;
	}
	foreach my $key ( @order ) {
		my $g = $groups{$key};
		my ($good, $bad) = ($g->{'good'}, $g->{'bad'});
		next unless $good >= 2 || $bad >= 2;
		my $sig = &guide_rule_signature($g->{'words'});
		next if $settled{$sig};
		my $what = join(' ', @{ $g->{'words'} });
		my $rule = ($good >= 2 && ($good >= $bad))
			? "when they ask about $what, answer with the steps that worked"
			: "when they ask about $what, avoid the answer that failed";
		push @cand, {
			match => [ @{ $g->{'words'} } ],
			signature => $sig,
			rule => $rule,
			app => $g->{'topic'},
			good => $good,
			bad => $bad,
			evidence => $good + $bad,
		};
	}
	@cand = sort {
		$b->{'evidence'} <=> $a->{'evidence'}
			|| $b->{'good'} <=> $a->{'good'}
			|| $a->{'rule'} cmp $b->{'rule'}
	} @cand;
	@cand = @cand[0 .. 9] if @cand > 10;
	return \@cand;
}

# Drop turns older than guide_ledger_days (default 90), at most one batch per
# call. The caller runs this opportunistically on a write; it is never a timer.
sub guide_turn_prune {
	my ($days) = @_;
	if (!defined $days || "$days" !~ /^\d+$/ || $days < 1) {
		my $setting = &subs::setting_grabber({ app => '__president', setting => 'guide_ledger_days' });
		$days = (defined $setting && $setting =~ /^\d+$/) ? $setting : 90;
	}
	$days = 1 if $days < 1;
	my $cutoff = '' . (&subs::rightNow() - $days * 86400000);
	my $res = eval {
		&subs::db_query('delete from guide_turn where rowid in (select rowid from guide_turn where timestamp < ? order by timestamp limit ?)', $cutoff, $GUIDE_TURN_PRUNE_BATCH);
	};
	return ($res && $res->rows) ? $res->rows : 0;
}

# One-time move of the old write-only `guide_feedback` ring into the ledger.
# Each ring row becomes a surface='legacy' turn with verdict = good ? 1 : 0. A
# machine with no ring just records that it is done, and a second call is a
# no-op. If any insert fails the ring is left in place so the next pass retries.
sub guide_turn_migrate {
	return 0 if &subs::setting_grabber({ app => '__president', setting => 'guide_ledger_migrated' });
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_feedback' }) };
	my $ring = (defined $raw && length $raw) ? eval { decode_json $raw } : [];
	$ring = [] unless ref $ring eq 'ARRAY';
	my ($attempted, $inserted) = (0, 0);
	foreach my $row ( @{$ring} ) {
		next unless ref $row eq 'HASH';
		$attempted++;
		my $uuid = &guide_turn_open({
			timestamp => $row->{'ts'},
			surface => 'legacy',
			path => 'legacy',
			device => $row->{'device'},
			topic => $row->{'topic'},
			question => $row->{'question'},
			answer => $row->{'answer'},
			verdict => $row->{'good'} ? 1 : 0,
			verdict_at => $row->{'ts'},
		});
		$inserted++ if $uuid;
	}
	# A partial move is not a move: keep the ring and the not-yet-done flag so the
	# next schema pass tries again rather than silently dropping the remainder.
	return $inserted if $attempted && $inserted < $attempted;
	&subs::setting_deleter({ app => '__president', setting => 'guide_feedback' });
	&subs::setting_setter({ app => '__president', setting => 'guide_ledger_migrated', value => &subs::rightNow() });
	return $inserted;
}

1;

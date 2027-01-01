package subs;
# AgentNames.pm - human-readable names for agents on the shared claim board.
#
# An agent is an MCP thread (mcp:<client>/<scope>) or a Coding thread
# (coding-agent/<scope>). It may give itself a short human-readable name (e.g.
# "Ada"); the name is unique among active agents, is shown in the peasantry
# and team rosters, and other agents can address team and claim messages to it.
# The registry lives at <git-common-dir>/agent-claims/names.json behind its own
# names.lock (a separate lock, so a team or peasant write holding the board lock
# can read or set a name without nesting the same lock).
#
# Active means the record was updated inside agent_name_active_secs() (one
# hour) or the agent still has a live board presence (a peasant with an
# unexpired lease, a non-stale team membership, or a claim whose pulse is
# inside its lease). An inactive name may be claimed again.
# The active names are listed when an agent gets its privacy scope, so it can
# pick a fresh one instead of duplicating another agent.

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

use Fcntl qw(:flock);
use File::Path qw(make_path);
use JSON::PP ();

my $DIR_NAME       = 'agent-claims';
my $NAMES_FILE     = 'names.json';
my $LOCK_NAME      = 'names.lock';
my $ACTIVE_SECS    = 3600;
my $MIN_NAME_LEN   = 3;
my $MAX_NAME_LEN   = 40;
my $MAX_RECORDS    = 512;
my $CLAIM_ACTIVE   = 3600;

my %RESERVED = map { $_ => 1 } qw(all leader team teams peasantry pool idle);

# A fixed pool of 300 readable human names (200 English/international and
# 150 European non-English, with Spanish, French, German, Dutch, Italian,
# Portuguese, Scandinavian, Polish, Czech, Hungarian, Greek and Irish names)
# suggested to a new agent; the first free name in a per-agent shuffle is
# recommended so two threads rarely chase the same name and nobody sits
# brainstorming one.
my @NAME_POOL = qw(
	Ada Adair Alba Alton Amara Ansel Archer Aria Arlo Ashby
	Aster Atlas Aubrey August Aurora Avery Baird Bastian Bea Beryl
	Blair Bramble Briar Brin Cael Calla Carver Caspian Cedar Celeste
	Clover Cora Cove Cyra Daisy Dara Delphi Dovetail Echo Eden
	Elara Ellis Ember Emory Esme Fable Fae Farah Fen Finch
	Flora Flynn Gale Garnet Gemma Gideon Glen Greer Hale Harlow
	Hazel Heath Hero Hollis Idris Indie Iris Isla Ives Jade
	Jora Juniper Kael Kestrel Kira Kit Lana Lark Laurel Lena
	Linden Lior Lotus Lyra Mabel Maeve Maple Mara Marlow Mica
	Milo Mira Moss Nara Nell Nova Ola Orin Paloma Pearl
	Abigail Addison Ainsley Beatrice Bennett Bridget Callum Cameron Charlotte Clara
	Conrad Daphne Declan Dominic Eleanor Elaine Everett Felicity Fiona Franklin
	Georgia Graham Harriet Imogen Josephine Kendall Lillian Margaret Nathaniel Olive
	Owen Penelope Phineas Quentin Rosalind Rowena Sebastian Silas Spencer Tabitha
	Theodore Thomas Tilly Valerie Vivian Walter Winnie Xavier Zachary Harrison
	Alejandro Alfonso Alma Andres Beatriz Camila Carmen Catalina Diego Dolores
	Emilia Enrique Esteban Felipe Guadalupe Ignacio Ines Javier Joaquin Jorge
	Jose Juan Lucia Luis Manuel Amelie Antoine Camille Celine Claude
	Colette Delphine Didier Elodie Etienne Fabien Fleur Francois Gaston Genevieve
	Giselle Henri Jacques Jean Juliette Laurent Lucie Anja Anneliese Bernd
	Birgit Dieter Dietrich Elke Ernst Franz Frieda Greta Gunter Hans
	Heidi Helmut Hilde Ingrid Jens Jorg Jurgen Karl Klaus Anouk
	Bram Daan Eva Femke Gijs Hendrik Jeroen Joost Kees Klaas
	Lotte Maarten Marieke Niels Pieter Sanne Sven Alessandra Alessandro Bianca
	Carlo Chiara Davide Domenico Federica Filippo Francesca Gianni Giovanni Giulia
	Giuseppe Leonardo Claudia Duarte Joana Joao Luisa Mariana Nuno Pedro
	Astrid Bjorn Freja Gunnar Karin Lars Leif Liv Magnus Maja
	Nils Tor Agnieszka Andrzej Bartosz Katarzyna Krzysztof Malgorzata Piotr Tomasz
	Zofia Jakub Jiri Vaclav Gabor Istvan Laszlo Zsofia Eleni Giorgos
	Kostas Nikos Stavros Yannis Aoife Ciaran Eoin Niamh Padraig Siobhan
);

# Every pool name belongs to one gender so a new agent is recommended two
# names, one female and one male, instead of a long idea list. The male names
# are marked here; the rest of the pool is the female list, keeping the
# public 300-name pool unchanged.
my %NAME_MALE = map { $_ => 1 } qw(
	Alejandro Alessandro Alfonso Alton Andres Andrzej Ansel Antoine
	Archer Arlo Atlas August Baird Bartosz Bastian Bennett Bernd
	Bjorn Bram Brin Cael Callum Cameron Carlo Carver Caspian Cedar
	Ciaran Claude Conrad Cove Daan Davide Declan Diego Dieter
	Dietrich Didier Dominic Duarte Eoin Ellis Emory Enrique Ernst
	Esteban Etienne Everett Fabien Felipe Fen Finch Filippo Flynn
	Francois Franklin Franz Gabor Gaston Gianni Gideon Gijs Giorgos
	Giovanni Giuseppe Graham Gunnar Gunter Hale Hans Harrison Heath
	Helmut Hendrik Henri Hero Hollis Idris Ignacio Istvan Ives Jacques
	Jakub Javier Jean Jens Jeroen Jiri Joao Joaquin Joost Jorg Jorge
	Jose Juan Jurgen Kael Karl Kees Kit Klaas Klaus Kostas Krzysztof
	Lars Laszlo Laurent Leif Leonardo Linden Lior Luis Maarten Magnus
	Manuel Marlow Milo Moss Nathaniel Niels Nils Nikos Nuno Ola Orin
	Owen Padraig Pedro Phineas Pieter Piotr Quentin Sebastian Silas
	Spencer Stavros Sven Theodore Thomas Tomasz Tor Vaclav Walter
	Xavier Yannis Zachary
);
my @NAME_POOL_MALE   = grep { $NAME_MALE{$_} } @NAME_POOL;
my @NAME_POOL_FEMALE = grep { !$NAME_MALE{$_} } @NAME_POOL;

sub agent_name_active_secs { return $ACTIVE_SECS; }
sub agent_name_max_len     { return $MAX_NAME_LEN; }

sub agent_name_reserved {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name && length "$name";
	return $RESERVED{ lc "$name" } ? 1 : 0;
}

# Trim and collapse whitespace, then accept a human-readable name: it starts
# with a letter and is 3-40 letters, digits, spaces, . _ ' - ( ) only. A slash,
# colon, comma or hash is refused so a name never looks like a team address,
# member address or id list.
sub agent_name_valid {
	my ($name) = @_;
	my $clean = agent_name_clean($name);
	return defined $clean ? 1 : 0;
}

sub agent_name_clean {
	my ($name) = @_;
	return undef unless defined $name && !ref $name;
	my $s = "$name";
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/\s+/ /g;
	return undef if length($s) < $MIN_NAME_LEN || length($s) > $MAX_NAME_LEN;
	return undef if $s =~ /[\x00-\x1f\x7f]/;
	return undef unless $s =~ /^[A-Za-z](?:[A-Za-z0-9 ._'()-]|[\x80-\xFF])*$/;
	return undef if $RESERVED{ lc $s };
	return $s;
}

sub agent_name_key {
	my ($name) = @_;
	my $clean = agent_name_clean($name);
	return defined $clean ? lc $clean : '';
}

sub agent_name_valid_agent {
	my ($agent) = @_;
	return 0 if !defined $agent || ref $agent;
	my $s = "$agent";
	return 0 unless length($s) && length($s) <= 200;
	return 0 if $s =~ /[\x00-\x1f]/;
	return 1;
}

sub agent_name_dir {
	my ($common) = @_;
	my $dir = "$common/$DIR_NAME";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_name_path {
	my ($common) = @_;
	return agent_name_dir($common) . "/$NAMES_FILE";
}

sub agent_name_with_lock {
	my ($common, $code) = @_;
	my $dir = agent_name_dir($common);
	open(my $fh, '>>', "$dir/$LOCK_NAME")
		or die "agent_names: cannot open $dir/$LOCK_NAME: $!";
	flock($fh, LOCK_EX) or die "agent_names: cannot lock $dir/$LOCK_NAME: $!";
	my @result = eval { $code->() };
	my $err = $@;
	close $fh;
	die $err if $err;
	return wantarray ? @result : $result[0];
}

sub agent_name_load {
	my ($common) = @_;
	my $path = agent_name_path($common);
	return {} unless -f $path;
	open(my $fh, '<:raw', $path) or return {};
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $data = eval { JSON::PP->new->utf8->decode($raw) };
	return ref $data eq 'HASH' ? $data : {};
}

sub agent_name_save {
	my ($common, $all) = @_;
	my $path = agent_name_path($common);
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh JSON::PP->new->utf8->canonical->encode($all);
	close $fh or do { unlink $tmp; return 0 };
	unless (rename($tmp, $path)) { unlink $tmp; return 0; }
	return 1;
}

sub _read_json_file {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $d = eval { JSON::PP->new->utf8->decode($raw) };
	return ref $d eq 'HASH' ? $d : undef;
}

# Parse a board epoch (seconds, tolerating milliseconds) as integer seconds.
sub _name_epoch_secs {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^\d+(?:[.]\d+)?$/;
	my $n = int($v);
	$n = int($n / 1000) if $n > 1_000_000_000_000;
	return $n;
}

# Agents that still hold a live board record: a peasant whose lease has not
# expired, a team member not done/lost and seen inside the stale window, or a
# claim updated inside the active window whose pulse is inside its lease.
# Names the board itself confirms are active even when the name registry has
# not been touched for a while.
sub agent_name_board_presence {
	my ($common, $now) = @_;
	$now = time() unless defined $now && !ref $now && "$now" =~ /^\d+$/;
	my %present;
	my $board = "$common/$DIR_NAME";
	my $pdir = "$board/peasants";
	if (opendir(my $dh, $pdir)) {
		for my $name (grep { /\.json$/ } readdir($dh)) {
			my $p = _read_json_file("$pdir/$name");
			next unless ref $p eq 'HASH';
			my $a = $p->{'agent'};
			next unless agent_name_valid_agent($a);
			my $st = lc($p->{'status'} // 'idle');
			next if $st eq 'off_lease';
			my $lease = _name_epoch_secs($p->{'lease_until'});
			my $live;
			if (defined $lease) {
				$live = $lease > $now ? 1 : 0;
			} else {
				my $seen = _name_epoch_secs($p->{'last_seen'} // $p->{'updated_at'} // $p->{'parked_at'});
				$live = (!defined $seen || ($now - $seen) <= $ACTIVE_SECS) ? 1 : 0;
			}
			$present{"$a"} = 1 if $live;
		}
		closedir $dh;
	}
	my $tdir = "$board/teams";
	if (opendir(my $dh, $tdir)) {
		for my $name (grep { /\.json$/ } readdir($dh)) {
			my $t = _read_json_file("$tdir/$name");
			next unless ref $t eq 'HASH' && ref $t->{'members'} eq 'HASH';
			for my $a (keys %{ $t->{'members'} }) {
				my $m = $t->{'members'}{$a};
				next unless ref $m eq 'HASH' && agent_name_valid_agent($a);
				my $st = lc($m->{'status'} // 'joined');
				next if $st eq 'done' || $st eq 'lost';
				my $seen = _name_epoch_secs($m->{'last_seen'});
				if (!defined $seen || ($now - $seen) <= $ACTIVE_SECS) {
					$present{"$a"} = 1;
				}
			}
		}
		closedir $dh;
	}
	if (opendir(my $dh, $board)) {
		for my $name (grep { /^\d+\.json$/ } readdir($dh)) {
			my $c = _read_json_file("$board/$name");
			next unless ref $c eq 'HASH';
			my $a = $c->{'agent'};
			next unless agent_name_valid_agent($a);
			my $u = _name_epoch_secs($c->{'updated'} // $c->{'started'});
			if (!defined $u || ($now - $u) <= $CLAIM_ACTIVE) {
				my $live = 1;
				my $pulse = _name_epoch_secs($c->{'pulse'});
				if (defined $u && defined $pulse) {
					my $lease = _name_epoch_secs($c->{'lease_ttl'});
					$lease = $ACTIVE_SECS unless defined $lease && $lease > 0;
					$live = 0 if ($now - $pulse) >= $lease;
				}
				$present{"$a"} = 1 if $live;
			}
		}
		closedir $dh;
	}
	return \%present;
}

sub _agent_name_is_active {
	my ($rec, $common, $now, $active_secs, $present) = @_;
	return 0 unless ref $rec eq 'HASH';
	my $u = $rec->{'updated_at'};
	if (defined $u && !ref $u && "$u" =~ /^\d+(?:[.]\d+)?$/) {
		return 1 if ($now - int($u)) <= $active_secs;
	}
	my $a = $rec->{'agent'};
	return 1 if defined $present && ref $present eq 'HASH'
		&& agent_name_valid_agent($a) && $present->{"$a"};
	return 0;
}

# All name records newest name first, each with an active flag. The default
# returns active names only; all => 1 includes inactive records.
sub agent_name_list {
	my ($common, %o) = @_;
	my $all = $o{'all'} ? 1 : 0;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $active_secs = (defined $o{'active_secs'} && !ref $o{'active_secs'} && "$o{'active_secs'}" =~ /^\d+$/)
		? int($o{'active_secs'}) : $ACTIVE_SECS;
	my $all_recs = agent_name_load($common);
	my $present = $all ? undef : agent_name_board_presence($common, $now);
	my @rows;
	for my $key (keys %$all_recs) {
		my $rec = $all_recs->{$key};
		next unless ref $rec eq 'HASH' && defined $rec->{'name'} && length "$rec->{'name'}";
		my $active = _agent_name_is_active($rec, $common, $now, $active_secs, $present);
		next unless $all || $active;
		push @rows, {
			name => "$rec->{'name'}",
			agent => (defined $rec->{'agent'} ? "$rec->{'agent'}" : ''),
			updated_at => int($rec->{'updated_at'} || 0),
			active => ($active ? 1 : 0),
		};
	}
	@rows = sort {
		lc($a->{'name'}) cmp lc($b->{'name'}) || $a->{'agent'} cmp $b->{'agent'}
	} @rows;
	return \@rows;
}

sub agent_name_record {
	my ($common, $agent) = @_;
	return undef unless agent_name_valid_agent($agent);
	my $all = agent_name_load($common);
	for my $key (keys %$all) {
		my $rec = $all->{$key};
		next unless ref $rec eq 'HASH' && agent_name_valid_agent($rec->{'agent'});
		return { %$rec } if $rec->{'agent'} eq "$agent";
	}
	return undef;
}

sub agent_name_for {
	my ($common, $agent) = @_;
	my $rec = agent_name_record($common, $agent);
	return (ref $rec eq 'HASH' && defined $rec->{'name'}) ? "$rec->{'name'}" : '';
}

# Deterministic per-seed shuffle (xorshift32): different agent ids get
# different recommendation orders so two new threads rarely chase one name;
# the same seed always gives the same order for tests and repeat calls.
sub _name_shuffle_seed {
	my ($seed) = @_;
	my $h = 2166136261;
	for my $ch (split //, defined $seed ? "$seed" : '') {
		$h ^= ord($ch);
		$h = ($h * 16777619) & 0xFFFFFFFF;
	}
	return $h ? $h : 0x9E3779B9;
}

sub _name_shuffled {
	my ($seed, $items) = @_;
	my @a = @{ ref $items eq 'ARRAY' ? $items : [] };
	my $state = _name_shuffle_seed($seed) & 0xFFFFFFFF;
	$state = 0x9E3779B9 if !$state;
	for (my $i = $#a; $i > 0; $i--) {
		$state ^= ($state << 13) & 0xFFFFFFFF;
		$state ^= ($state >> 17);
		$state ^= ($state << 5) & 0xFFFFFFFF;
		$state &= 0xFFFFFFFF;
		my $j = $state % ($i + 1);
		@a[$i, $j] = @a[$j, $i];
	}
	return \@a;
}

# The 300-name pool (shuffled for callers that want variety) plus two
# recommended free names, one female and one male, each in a shuffle seeded by
# the caller's agent id when given so two threads rarely chase one name. When
# a gender's list is exhausted, a fresh numbered variant of its first name is
# recommended. Both come from the live registry, so the recommendations are
# always free to take.
sub agent_name_suggestions {
	my ($common, %o) = @_;
	my $rows = agent_name_list($common, %o);
	my %active = map { lc($_->{'name'}) => 1 }
		grep { ref $_ eq 'HASH' && defined $_->{'name'} && length "$_->{'name'}" } @$rows;
	my $seed = (defined $o{'seed'} && !ref $o{'seed'} && length "$o{'seed'}") ? "$o{'seed'}" : 'agent-names';
	my @names = @{ _name_shuffled($seed, \@NAME_POOL) };
	my @female = @{ _name_shuffled("$seed:female", \@NAME_POOL_FEMALE) };
	my @male   = @{ _name_shuffled("$seed:male", \@NAME_POOL_MALE) };
	my $pick = sub {
		my ($list, $fallback) = @_;
		for my $n (@$list) {
			return $n unless $active{ lc $n };
		}
		my $base = @$list ? $list->[0] : $fallback;
		for my $i (2 .. 999) {
			my $cand = "$base-$i";
			return $cand unless $active{ lc $cand };
		}
		return '';
	};
	my $rec_f = $pick->(\@female, 'Ada');
	my $rec_m = $pick->(\@male, 'Ansel');
	return {
		names => [ @names ],
		recommended => { female => $rec_f, male => $rec_m },
	};
}

# Resolve a human name (case-insensitive) to the agent id that holds it.
sub agent_name_resolve {
	my ($common, $name) = @_;
	my $key = agent_name_key($name);
	return '' unless length $key;
	my $all = agent_name_load($common);
	my $rec = $all->{$key};
	return '' unless ref $rec eq 'HASH' && agent_name_valid_agent($rec->{'agent'});
	return "$rec->{'agent'}";
}

sub agent_name_touch {
	my ($common, $agent, %o) = @_;
	return undef unless agent_name_valid_agent($agent);
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	return agent_name_with_lock($common, sub {
		my $all = agent_name_load($common);
		for my $key (keys %$all) {
			my $rec = $all->{$key};
			next unless ref $rec eq 'HASH' && ($rec->{'agent'} // '') eq "$agent";
			$rec->{'updated_at'} = $now;
			agent_name_save($common, $all);
			return { %$rec };
		}
		return undef;
	});
}

# Give an agent a name. The name must be valid and not held by another active
# agent; the same agent may rename itself, which frees the old name; a name
# held by an inactive agent is taken over. Returns (record, '') or (undef, error).
sub agent_name_set {
	my ($common, $agent, $name, %o) = @_;
	return (undef, 'agent required') unless agent_name_valid_agent($agent);
	my $clean = agent_name_clean($name);
	if (!defined $clean) {
		my $raw = defined $name && !ref $name ? "$name" : '';
		$raw =~ s/^\s+|\s+$//g;
		return (undef, 'name is reserved') if length $raw && $RESERVED{ lc $raw };
		return (undef, "name must be $MIN_NAME_LEN-$MAX_NAME_LEN characters starting with a letter, using letters, digits, spaces, . _ ' - ( )");
	}
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $active_secs = (defined $o{'active_secs'} && !ref $o{'active_secs'} && "$o{'active_secs'}" =~ /^\d+$/)
		? int($o{'active_secs'}) : $ACTIVE_SECS;
	my $key = lc $clean;
	my ($out, $err) = agent_name_with_lock($common, sub {
		my $all = agent_name_load($common);
		my $existing = $all->{$key};
		my $taken_from = '';
		if (ref $existing eq 'HASH' && defined $existing->{'agent'} && $existing->{'agent'} ne "$agent") {
			my $present = agent_name_board_presence($common, $now);
			my $held_active = _agent_name_is_active($existing, $common, $now, $active_secs, $present);
			if ($held_active) {
				return (undef, "name \"$clean\" is already used by $existing->{'agent'}; pick another from the active names");
			}
			$taken_from = "$existing->{'agent'}";
		}
		# Renaming: drop the agent's previous key so the old name is free.
		for my $k (keys %$all) {
			my $rec = $all->{$k};
			next unless ref $rec eq 'HASH';
			delete $all->{$k} if ($rec->{'agent'} // '') eq "$agent" && $k ne $key;
		}
		my $rec = {
			name => $clean,
			agent => "$agent",
			updated_at => $now,
		};
		$all->{$key} = $rec;
		if (keys %$all > $MAX_RECORDS) {
			my $present = agent_name_board_presence($common, $now);
			for my $k (sort {
				int(($all->{$a}{'updated_at'} // 0)) <=> int(($all->{$b}{'updated_at'} // 0))
			} keys %$all) {
				last if keys %$all <= $MAX_RECORDS;
				my $r = $all->{$k};
				next unless ref $r eq 'HASH';
				next if $k eq $key;
				next if _agent_name_is_active($r, $common, $now, $active_secs, $present);
				delete $all->{$k};
			}
		}
		agent_name_save($common, $all);
		my $saved = { %$rec };
		$saved->{'taken_from'} = $taken_from if length $taken_from;
		return ($saved, '');
	});
	if (!$err && ref $out eq 'HASH' && !$o{'no_park'}) {
		# An agent that takes a name joins the peasantry immediately unless it
		# is already on a team or already has a pool record. A failure here
		# never fails the naming itself; the claim sweep still parks stragglers.
		eval {
			&subs::agent_peasant_park_named($common, "$agent")
				if $_subs_provides->('agent_peasant_park_named');
		};
	}
	return wantarray ? ($out, $err) : $out;
}

# Remove name records that are no longer active. By default a record survives
# while its agent is inside the active window or holds live board presence;
# force => 1 ignores the updated_at grace and keeps only names with live board
# presence, so a tidy sweep can clear agents that are gone. Returns
# (removed_names, '').
sub agent_name_prune {
	my ($common, %o) = @_;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $force = $o{'force'} ? 1 : 0;
	my $active_secs = (defined $o{'active_secs'} && !ref $o{'active_secs'} && "$o{'active_secs'}" =~ /^\d+$/)
		? int($o{'active_secs'}) : $ACTIVE_SECS;
	my $removed = agent_name_with_lock($common, sub {
		my $all = agent_name_load($common);
		my $present = agent_name_board_presence($common, $now);
		my @gone;
		for my $key (sort keys %$all) {
			my $rec = $all->{$key};
			next unless ref $rec eq 'HASH';
			my $probe = $force ? { %$rec, updated_at => 0 } : $rec;
			next if _agent_name_is_active($probe, $common, $now, $active_secs, $present);
			push @gone, (defined $rec->{'name'} && length "$rec->{'name'}" ? "$rec->{'name'}" : $key);
			delete $all->{$key};
		}
		agent_name_save($common, $all) if @gone;
		return \@gone;
	});
	return (ref $removed eq 'ARRAY' ? $removed : [], '');
}

# The compact identity block an agent sees when it gets its privacy scope (or
# starts a Coding run): its own name or how to pick one, and the active names.
sub agent_name_line {
	my ($common, $agent, %o) = @_;
	my $own = agent_name_record($common, $agent);
	my $my_name = ref $own eq 'HASH' ? ($own->{'name'} // '') : '';
	my $rows = agent_name_list($common, %o);
	my @bits = map { "$_->{'name'} ($_->{'agent'})" } @$rows;
	my $shown = scalar(@bits);
	my $cap = (defined $o{'cap'} && !ref $o{'cap'} && "$o{'cap'}" =~ /^\d+$/ && $o{'cap'} > 0) ? int($o{'cap'}) : 30;
	if (@bits > $cap) {
		my $more = @bits - $cap;
		@bits = @bits[0 .. $cap - 1];
		push @bits, "+$more more";
	}
	my $active = @bits ? join(', ', @bits) : '(none)';
	my @lines;
	if (defined $agent && length $agent) {
		push @lines, "agent id: $agent";
	}
	if (length $my_name) {
		push @lines, "agent name: $my_name";
	}
	else {
		push @lines, "agent name: none yet - choose a unique human-readable name ($MIN_NAME_LEN-$MAX_NAME_LEN letters, digits, spaces, . _ ' -) not in the active names below";
		my %so = %o;
		$so{'seed'} = (defined $o{'seed'} && !ref $o{'seed'} && length "$o{'seed'}") ? "$o{'seed'}"
			: ((defined $agent && !ref $agent && length "$agent") ? "$agent" : 'agent-names');
		my $sugg = agent_name_suggestions($common, %so);
		my $rec = (ref $sugg eq 'HASH' && ref $sugg->{'recommended'} eq 'HASH') ? $sugg->{'recommended'} : {};
		my @recommended;
		push @recommended, "$rec->{'female'} (female)" if defined $rec->{'female'} && length $rec->{'female'};
		push @recommended, "$rec->{'male'} (male)" if defined $rec->{'male'} && length $rec->{'male'};
		push @lines, 'recommended names: ' . join(', ', @recommended) if @recommended;
	}
	push @lines, "active names: $active";
	return join("\n", @lines);
}

1;

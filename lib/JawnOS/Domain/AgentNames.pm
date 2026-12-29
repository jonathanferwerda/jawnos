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
# Active means the record was updated inside agent_name_active_secs() or the
# agent still has a live board presence (a peasant record, a non-stale team
# membership, or a recent claim). An inactive name may be claimed again.
# The active names are listed when an agent gets its privacy scope, so it can
# pick a fresh one instead of duplicating another agent.

use strict;
use warnings;
use utf8;

use Fcntl qw(:flock);
use File::Path qw(make_path);
use JSON::PP ();

my $DIR_NAME       = 'agent-claims';
my $NAMES_FILE     = 'names.json';
my $LOCK_NAME      = 'names.lock';
my $ACTIVE_SECS    = 12 * 3600;
my $MIN_NAME_LEN   = 3;
my $MAX_NAME_LEN   = 40;
my $MAX_RECORDS    = 512;
my $CLAIM_ACTIVE   = 12 * 3600;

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

# Agents that still hold a live board record: a peasant in the pool, a team
# member not done/lost and seen inside the stale window, or a claim updated
# inside the active window. Names the board itself confirms are active even
# when the name registry has not been touched for a while.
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
			$present{"$a"} = 1 if agent_name_valid_agent($a);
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
				my $seen = $m->{'last_seen'};
				if (!defined $seen || !ref $seen || "$seen" !~ /^\d+(?:[.]\d+)?$/
					|| ($now - int($seen)) <= 3600) {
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
			my $u = $c->{'updated'} // $c->{'started'};
			if (!defined $u || !ref $u || "$u" !~ /^\d+(?:[.]\d+)?$/
				|| ($now - int($u)) <= $CLAIM_ACTIVE) {
				$present{"$a"} = 1;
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

# The 300-name pool plus the first name not held by an active agent (the
# recommended one), in a shuffle seeded by the caller's agent id when given.
# When every pool name is active, a fresh numbered variant is recommended.
# Both come from the live registry, so the recommendation is always free to
# take.
sub agent_name_suggestions {
	my ($common, %o) = @_;
	my $rows = agent_name_list($common, %o);
	my %active = map { lc($_->{'name'}) => 1 }
		grep { ref $_ eq 'HASH' && defined $_->{'name'} && length "$_->{'name'}" } @$rows;
	my $seed = (defined $o{'seed'} && !ref $o{'seed'} && length "$o{'seed'}") ? "$o{'seed'}" : 'agent-names';
	my @names = @{ _name_shuffled($seed, \@NAME_POOL) };
	my $recommended = '';
	for my $n (@names) {
		next if $active{ lc $n };
		$recommended = $n;
		last;
	}
	if (!length $recommended) {
		my $base = @names ? $names[0] : 'Ada';
		for my $i (2 .. 999) {
			my $cand = "$base-$i";
			next if $active{ lc $cand };
			$recommended = $cand;
			last;
		}
	}
	return { names => [ @names ], recommended => $recommended };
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
	return agent_name_with_lock($common, sub {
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
		my $out = { %$rec };
		$out->{'taken_from'} = $taken_from if length $taken_from;
		return ($out, '');
	});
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
		if (ref $sugg eq 'HASH' && defined $sugg->{'recommended'} && length $sugg->{'recommended'}) {
			push @lines, "recommended name: $sugg->{'recommended'}";
			my @ideas = @{ (ref $sugg->{'names'} eq 'ARRAY') ? $sugg->{'names'} : [] };
			push @lines, 'name ideas: ' . join(', ', @ideas) if @ideas;
		}
	}
	push @lines, "active names: $active";
	return join("\n", @lines);
}

1;

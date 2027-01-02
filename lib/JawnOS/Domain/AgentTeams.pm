#!/usr/bin/perl
package subs;
# AgentTeams.pm - durable leader/worker teams on the shared claim/job board.
#
# Slice 1 (board job 00000032, epic 00000031, docs/agent-teams.md): named team
# roster, team addressing, correlated team mailboxes and assignment state.
# This module holds storage + rules and takes the git common dir ($common) so
# tests can run against a temp board with no git repo or subprocess; the thin
# scripts/agent_teams.pl wrapper resolves the real common dir and ARGV. Team
# roster and team messages share the claims board lock (agent-claims/.lock) so
# message ids and roster state stay consistent with agent_claim.pl.
#
# No wake/blocking-receive here (Slice 2) and no leader/worker verb or thread
# integration (Slice 3). Messages reuse the agent_claim.pl JSON shape and the
# messages/ directory; team fields are additive and old readers ignore them.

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
use Digest::SHA qw(sha1_hex);
use JSON::PP ();
use Fcntl qw(:flock);
use File::Path qw(make_path);

my $DIR_NAME      = 'agent-claims';
my $TEAMS_DIR     = 'teams';
my $MESSAGES_DIR  = 'messages';
my $LOCK_NAME     = '.lock';

my $JSON      = JSON::PP->new->utf8->canonical;
my $JSON_ONE  = JSON::PP->new->utf8->canonical;

my %TYPES = map { $_ => 1 } qw(join assign ack result ready error heartbeat shutdown note reply board);
my %STATUSES = map { $_ => 1 } qw(joined ready busy acked replied affirmed dismissed done lost standby);
my %ROLES = map { $_ => 1 } qw(leader worker);
my %REPLY_STATUS = map { $_ => 1 } qw(ack affirm dismiss);

# ---- paths / io -------------------------------------------------------------

sub agent_team_board_dir {
	my ($common) = @_;
	my $dir = "$common/$DIR_NAME";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_team_teams_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . "/$TEAMS_DIR";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_team_messages_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . "/$MESSAGES_DIR";
	make_path($dir) unless -d $dir;
	return $dir;
}

# The warranty stamped on a new team message, in seconds from its write time.
# ClaimMessages.pm owns the default; this local copy keeps AgentTeams.pm usable
# on its own (scripts/agent_teams.pl requires it without the house boot).
sub agent_team_message_warranty {
	my ($time, $given) = @_;
	my $sec;
	if (defined $given && !ref $given && "$given" =~ /^-?\d+$/) { $sec = int($given); }
	else {
		my $env = $ENV{'JAWNOS_CLAIM_MESSAGE_WARRANTY'};
		$sec = (defined $env && $env =~ /^-?\d+$/) ? int($env) : 14 * 86400;
	}
	return 0 if $sec <= 0;
	return int($time) + $sec;
}

sub agent_team_with_lock {
	my ($common, $code) = @_;
	my $board = agent_team_board_dir($common);
	open(my $fh, '>>', "$board/$LOCK_NAME")
		or die "agent_teams: cannot open $board/$LOCK_NAME: $!";
	flock($fh, LOCK_EX) or die "agent_teams: cannot lock $board/$LOCK_NAME: $!";
	my @result = eval { $code->() };
	my $err = $@;
	close $fh;
	die $err if $err;
	return wantarray ? @result : $result[0];
}

sub agent_team_read_json {
	my ($path) = @_;
	return undef unless defined $path && -f $path;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	my $d = eval { $JSON_ONE->decode($text // '') };
	return ref $d eq 'HASH' ? $d : undef;
}

# Stat-keyed decode cache for repeated scans (the 1s team-wait mailbox
# poll): a file is opened/decoded once per (mtime,size) signature per
# process. Local copy of ClaimMessages' claim_message_read_cached — this
# module stays standalone for the agent_teams.pl CLI, which loads no
# ClaimMessages. Returns the cached hash; callers must not mutate it
# (copy first if they need to annotate).
my %AGENT_TEAM_READ_CACHE;
sub agent_team_read_cached {
	my ($path) = @_;
	return undef unless defined $path && !ref $path && length $path;
	my @st = stat($path);
	return undef unless @st;
	my $sig = "$st[9]:$st[7]";
	my $ent = $AGENT_TEAM_READ_CACHE{$path};
	return $ent->[1] if $ent && $ent->[0] eq $sig;
	my $d = agent_team_read_json($path);
	%AGENT_TEAM_READ_CACHE = () if keys %AGENT_TEAM_READ_CACHE >= 4096;
	$AGENT_TEAM_READ_CACHE{$path} = [$sig, $d];
	return $d;
}

sub agent_team_write_json_atomic {
	my ($path, $data) = @_;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or die "agent_teams: cannot write $tmp: $!";
	print $fh $JSON->encode($data);
	close($fh) or do { unlink $tmp; die "agent_teams: cannot close $tmp: $!" };
	unless (rename($tmp, $path)) {
		unlink $tmp;
		die "agent_teams: cannot rename $tmp: $!";
	}
	return $path;
}

sub agent_team_next_numeric_id {
	my ($dir) = @_;
	my $max = 0;
	if (opendir(my $dh, $dir)) {
		for my $name (readdir($dh)) {
			next unless $name =~ /^(\d+)\.json$/;
			my $n = $1 + 0;
			$max = $n if $n > $max;
		}
		closedir $dh;
	}
	return sprintf('%08d', $max + 1);
}

sub agent_team_correlation_id {
	return sprintf('corr-%d-%06d', time(), int(rand(1_000_000)));
}

sub agent_team_pad_id {
	my ($id) = @_;
	$id = '' unless defined $id;
	return sprintf('%08d', $id) if $id =~ /^\d+$/;
	return $id;
}

sub agent_team_valid_id {
	my ($id) = @_;
	return defined $id && $id =~ /^[A-Za-z0-9_.-]{1,64}$/ ? 1 : 0;
}

# ---- team names -------------------------------------------------------------
# A fixed pool of 200 awesome-sounding team names (slug-safe: lowercase letters
# and hyphens, so a name can be the team id and address team:<name>/<agent>).
# Names are grouped by the work theme they suit and a new team is recommended
# the first free name from the themes its task/title/labels/paths mention (then
# the general names, then the rest). Auto-created teams use the name as their id
# instead of a number.
my %TEAM_NAME_THEMES = (
	data => {
		keywords => [qw(database db sql sqlite jawnql storage store schema query index record migration cache vault ledger persistence persist tuple column row shard)],
		names => [qw(iron-vault ledger-lancer query-quill schema-scout shard-sprinter tuple-tiger index-imp vault-vanguard record-raptor column-comet)],
	},
	engine => {
		keywords => [qw(engine runtime core compiler compile interpreter rust cargo wasm vm parser parse byte binary syntax kernel stack)],
		names => [qw(rust-rocket core-comet parser-panther byte-bastion kernel-kraken stack-sentinel binary-blaze compiler-cobra runtime-rhino syntax-sable)],
	},
	web => {
		keywords => [qw(web browser html css dom page template ui frontend javascript js script canvas layout render style)],
		names => [qw(pixel-prowler dom-dynamo style-storm browser-banshee canvas-crusader layout-lancer render-ranger page-phantom script-scout web-wraith)],
	},
	compositor => {
		keywords => [qw(compositor window surface wayland sway desktop shell session frame damage layer wm)],
		names => [qw(glass-griffin frame-falcon surface-sphinx window-wisp wayland-walrus shadow-shrike scene-sabre layer-lark desktop-drake damage-dingo)],
	},
	audio => {
		keywords => [qw(audio sound music studio voice speech whisper mic synth dsp patchbay reverb melody chord tempo pitch)],
		names => [qw(sonic-siren brass-beacon echo-eagle wave-wyrm reverb-raven melody-mantis chord-chimera tempo-titan synth-swift pitch-phoenix)],
	},
	media => {
		keywords => [qw(video camera image photo film stream scan ocr media lens shutter cinema focus)],
		names => [qw(pixel-phoenix lens-lynx frame-fury focus-falcon shutter-shark stream-strider image-imp canvas-coyote cinema-comet scan-saber)],
	},
	network => {
		keywords => [qw(network net tailnet hub ssh socket websocket relay sync mqtt mesh link host server api packet beacon)],
		names => [qw(packet-panther node-nighthawk relay-raptor mesh-mammoth signal-stag socket-sprite beacon-brigade link-lantern hub-hydra pulse-pilot)],
	},
	security => {
		keywords => [qw(security auth login ticket key crypto vault permission role access encrypt privacy guard cipher token lock)],
		names => [qw(cipher-condor sentinel-saber key-keeper shield-shrike guardian-griffin phantom-phalanx lock-lynx ward-wyvern rune-ranger gate-golem)],
	},
	mobile => {
		keywords => [qw(phone android app apk mobile sms call reception handset bluetooth ble dial ring)],
		names => [qw(pocket-panther android-albatross handset-hawk signal-sprite dial-dragon ring-rhino mobile-mamba ble-banshee call-corsair text-templar)],
	},
	hardware => {
		keywords => [qw(firmware esp32 lora ota hardware sensor device serial print printer gpio usb midi circuit silicon)],
		names => [qw(iron-otter spark-sparrow circuit-coyote solder-sable silicon-stag lora-lantern ota-oracle sensor-siren device-drake serial-shrike)],
	},
	docs => {
		keywords => [qw(docs doc readme spec guide help manual write story note roadmap plan atlas chapter)],
		names => [qw(quill-quasar ink-ibex parchment-prowler scroll-sage tome-tiger pen-phoenix atlas-author margin-mantis chapter-chimera note-navigator)],
	},
	quality => {
		keywords => [qw(test tests qa verify audit lint fix bug check coverage benchmark calibration trial proof gauge)],
		names => [qw(proof-panther verify-viper audit-archer test-titan bug-bane check-cheetah proof-phoenix lint-lancer trial-tiger gauge-griffin)],
	},
	ai => {
		keywords => [qw(ai agent guide model coding prompt llm assistant persona character affect logic prolog inference neural cognition)],
		names => [qw(neural-nomad prompt-panther oracle-owl logic-lancer persona-phoenix mind-mantis agent-arc cognition-cobra muse-mammoth sage-sparrow)],
	},
	teams => {
		keywords => [qw(job jobs queue claim peasant team land release build ci deploy script cron schedule monitor crew squad legion)],
		names => [qw(crew-comet squad-sable legion-lark cohort-condor unit-unicorn rally-raptor vanguard-vixen squad-stallion team-tempest guild-golem)],
	},
	office => {
		keywords => [qw(office writer spreadsheet presentation docx xlsx pdf market shopping chat mail email calendar contacts sheet receipt)],
		names => [qw(ledger-lark market-mantis mail-marlin calendar-comet writer-wren sheet-shrike deck-drake receipt-raider chat-chameleon contact-coyote)],
	},
	home => {
		keywords => [qw(house home room light lighting scene show stage playlist album appliance thermostat cue set fader lumen)],
		names => [qw(lumen-lark stage-storm house-hydra room-raven light-lynx show-shrike cue-comet set-sage scene-sparrow fader-falcon)],
	},
	infra => {
		keywords => [qw(install installer windows linux platform packaging upgrade migration update stable channel package rollout deploy)],
		names => [qw(platform-phoenix install-ibis upgrade-urchin stable-stallion channel-chimera package-panther rollout-raptor deploy-dragon shell-shrike migrate-mammoth)],
	},
	design => {
		keywords => [qw(design style theme icon layout color colour font typography asset label glyph palette hue prism)],
		names => [qw(prism-panther palette-phoenix icon-impala glyph-griffin layout-lion hue-hydra font-falcon form-fox style-stag label-lynx)],
	},
	explore => {
		keywords => [qw(research explore discover audit inspect probe survey measure baseline profile compass scout vista trace map)],
		names => [qw(compass-cobra probe-pelican scout-sable survey-sphinx compass-condor vista-viper map-mantis glean-griffin trace-tiger measure-moth)],
	},
);
my @TEAM_NAME_GENERAL = qw(
	nova-nemesis zenith-zephyr apex-avenger crown-crusader titan-tempest
	stellar-striker aurora-arbiter onyx-oracle vortex-viper nexus-nighthawk
);

my %TEAM_NAME_TOKEN_ALIAS = (
	db => 'database', sql => 'database', sqlite => 'database', sqlite3 => 'database',
	docs => 'documentation', doc => 'documentation', docx => 'documentation',
	ui => 'interface', ux => 'interface',
	js => 'javascript', web => 'web',
);
my %TEAM_NAME_STOPWORDS = map { $_ => 1 } qw(
	the and for with from that this into onto your our all any not but are was were has have been will can may just only also than then them they its of in on at to by an as is or be do does
	roadmap slice team teams job jobs task tasks open done status child parent work works item items
	build line read write fix fixes add adds new old next
);

sub agent_team_name_pool {
	my @names = @TEAM_NAME_GENERAL;
	for my $theme (sort keys %TEAM_NAME_THEMES) {
		push @names, @{ $TEAM_NAME_THEMES{$theme}{'names'} };
	}
	return @names;
}

my $TEAM_NAME_ALT_COUNT = 3;
my $TEAM_NAME_SEQ = 0;

sub _team_name_random_seed {
	$TEAM_NAME_SEQ++;
	return sprintf('%d-%d-%d-%06d', time(), $$, $TEAM_NAME_SEQ, int(rand(1_000_000)));
}

sub _team_name_shuffle {
	my ($seed, $items) = @_;
	my @a = @{ ref $items eq 'ARRAY' ? $items : [] };
	my $h = 2166136261;
	for my $ch (split //, defined $seed ? "$seed" : '') {
		$h ^= ord($ch);
		$h = ($h * 16777619) & 0xFFFFFFFF;
	}
	$h ||= 0x9E3779B9;
	for (my $i = $#a; $i > 0; $i--) {
		$h ^= ($h << 13) & 0xFFFFFFFF;
		$h ^= ($h >> 17);
		$h ^= ($h << 5) & 0xFFFFFFFF;
		$h &= 0xFFFFFFFF;
		my $j = $h % ($i + 1);
		@a[$i, $j] = @a[$j, $i];
	}
	return \@a;
}

sub _team_name_context_text {
	my ($o) = @_;
	$o = {} unless ref $o eq 'HASH';
	my @bits;
	for my $k (qw(context name_context task title goal labels paths theme note body)) {
		my $v = $o->{$k};
		next unless defined $v;
		if (ref $v eq 'ARRAY') { push @bits, map { defined $_ && !ref $_ ? "$_" : () } @$v; }
		elsif (!ref $v && length "$v") { push @bits, "$v"; }
	}
	return lc join(' ', @bits);
}

sub _team_name_tokens {
	my ($text) = @_;
	my %tok;
	return \%tok unless defined $text && !ref $text && length "$text";
	for my $w (split /[^A-Za-z0-9]+/, lc "$text") {
		next unless length $w;
		my $v = $TEAM_NAME_TOKEN_ALIAS{$w};
		$w = $v if defined $v;
		$w =~ s/s$// if length($w) > 4 && !$TEAM_NAME_TOKEN_ALIAS{$w};
		next if length($w) < 3;
		next if $TEAM_NAME_STOPWORDS{$w};
		$tok{$w} = 1;
	}
	return \%tok;
}

sub _team_name_theme_hits {
	my ($text) = @_;
	my %score;
	return \%score unless defined $text && length $text;
	my %tok = map { $_ => 1 } split /[^A-Za-z0-9]+/, $text;
	for my $theme (keys %TEAM_NAME_THEMES) {
		my $n = 0;
		for my $kw (@{ $TEAM_NAME_THEMES{$theme}{'keywords'} }) {
			my $hit = length($kw) <= 3 ? ($tok{$kw} ? 1 : 0) : (index($text, $kw) >= 0 ? 1 : 0);
			$n += $hit if $hit;
		}
		$score{$theme} = $n if $n > 0;
	}
	return \%score;
}

sub _team_name_taken_ids {
	my ($common) = @_;
	my %taken;
	my $dir = agent_team_teams_dir($common);
	return \%taken unless opendir(my $dh, $dir);
	for my $name (readdir($dh)) {
		next unless $name =~ /^([A-Za-z0-9_.-]+)[.]json$/;
		my $id = $1;
		my $roster = agent_team_read_json("$dir/$name");
		$id = $roster->{'id'} if ref $roster eq 'HASH'
			&& defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}";
		$taken{lc $id} = 1 if length $id;
	}
	closedir $dh;
	return \%taken;
}

# 200 candidate names ordered for the work at hand: matching themes first (in
# hit order, shuffled per call inside each theme unless a seed is passed), the
# general names next, then every remaining theme. recommended lists the free
# names (not already a team id) a new team may take.
sub agent_team_name_suggestions {
	my ($common, %o) = @_;
	my $text = _team_name_context_text(\%o);
	my $scores = _team_name_theme_hits($text);
	my $seed = (defined $o{'seed'} && !ref $o{'seed'} && length "$o{'seed'}") ? "$o{'seed'}"
		: _team_name_random_seed();
	my @themes = sort {
		($scores->{$b} // 0) <=> ($scores->{$a} // 0) || $a cmp $b
	} grep { ($scores->{$_} // 0) > 0 } keys %TEAM_NAME_THEMES;
	my %seen;
	my @ordered;
	my $add = sub {
		for my $n (@{ $_[0] }) {
			next if $seen{lc $n}++;
			push @ordered, $n;
		}
	};
	for my $theme (@themes) {
		$add->(_team_name_shuffle("$seed:$theme", $TEAM_NAME_THEMES{$theme}{'names'}));
	}
	$add->(_team_name_shuffle("$seed:general", \@TEAM_NAME_GENERAL));
	for my $theme (sort keys %TEAM_NAME_THEMES) {
		next if ($scores->{$theme} // 0) > 0;
		$add->(_team_name_shuffle("$seed:$theme", $TEAM_NAME_THEMES{$theme}{'names'}));
	}
	my $taken = _team_name_taken_ids($common);
	my @free = grep { !$taken->{lc $_} && agent_team_valid_id($_) } @ordered;
	return {
		names => \@ordered,
		recommended => \@free,
		themes => \@themes,
		seed => $seed,
	};
}

# Pick the first free recommended name for the work; '' when the pool is
# exhausted (the caller then falls back to the next numeric id).
sub agent_team_pick_name {
	my ($common, %o) = @_;
	my $sugg = agent_team_name_suggestions($common, %o);
	my $rec = $sugg->{'recommended'} || [];
	return @$rec ? $rec->[0] : '';
}

# Find an existing team that fits the work so create/auto-team reuses it by
# default: the team works the same roadmap root or slice chain (as root_job, a
# queued job or an assignment job), its task matches, or its id/name/task
# shares a meaningful word with the requested task, title, labels or paths.
sub agent_team_find_fit {
	my ($common, %a) = @_;
	my $root = agent_team_pad_id($a{'root_job'} // $a{'job'} // '');
	my @chain = ($root);
	if (ref $a{'chain_jobs'} eq 'ARRAY') {
		push @chain, map { agent_team_pad_id($_) } @{ $a{'chain_jobs'} };
	}
	my %chain = map { $_ => 1 } grep { length $_ } @chain;
	my $task = (defined $a{'task'} && !ref $a{'task'}) ? lc "$a{'task'}" : '';
	$task =~ s/^\s+|\s+$//g;
	my @ctx = ($a{'task'}, $a{'title'}, $a{'goal'}, $a{'labels'}, $a{'paths'}, $a{'name_context'}, $a{'context'});
	my $text = _team_name_context_text({ context => [ map { ref $_ eq 'ARRAY' ? @$_ : $_ } grep { defined $_ } @ctx ] });
	my $tokens = _team_name_tokens($text);
	return undef unless %chain || length $task || keys %$tokens;
	my $belongs = sub {
		my ($jid) = @_;
		my $p = agent_team_pad_id($jid);
		return 0 unless length $p;
		return 1 if %chain && $chain{$p};
		return 0;
	};
	my $tdir = agent_team_teams_dir($common);
	return undef unless opendir(my $dh, $tdir);
	my @names = sort grep { /^[A-Za-z0-9_.-]+[.]json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = agent_team_read_json("$tdir/$name");
		next unless ref $roster eq 'HASH';
		my $tid = (defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}")
			? "$roster->{'id'}" : ($name =~ s/[.]json$//r);
		if (%chain) {
			my $rj = defined $roster->{'root_job'} && !ref $roster->{'root_job'} ? "$roster->{'root_job'}" : '';
			return $roster if length $rj && $belongs->($rj);
			if (ref $roster->{'assignments'} eq 'HASH') {
				for my $as (values %{ $roster->{'assignments'} }) {
					next unless ref $as eq 'HASH';
					my $aj = defined $as->{'job'} && !ref $as->{'job'} ? "$as->{'job'}" : '';
					return $roster if length $aj && $belongs->($aj);
				}
			}
			if (ref $roster->{'queue'} eq 'ARRAY') {
				for my $q (@{ $roster->{'queue'} }) {
					my $qj = ref $q eq 'HASH' ? ($q->{'job'} // '') : $q;
					return $roster if defined $qj && !ref $qj && length "$qj" && $belongs->($qj);
				}
			}
		}
		my $rtask = defined $roster->{'task'} && !ref $roster->{'task'} ? lc "$roster->{'task'}" : '';
		$rtask =~ s/^\s+|\s+$//g;
		return $roster if length $task && length $rtask && $task eq $rtask;
		if (keys %$tokens) {
			my $name_bits = defined $roster->{'name'} && !ref $roster->{'name'} ? "$roster->{'name'}" : '';
			my $rt = _team_name_tokens(join(' ', $tid, $name_bits, $rtask));
			for my $tk (keys %$rt) {
				return $roster if $tokens->{$tk};
			}
		}
	}
	return undef;
}

# ---- roster -----------------------------------------------------------------

sub agent_team_load {
	my ($common, $id) = @_;
	return (undef, 'team id required') unless agent_team_valid_id($id);
	my $path = agent_team_teams_dir($common) . "/$id.json";
	my $roster = agent_team_read_json($path);
	return (undef, "no team $id") unless $roster;
	$roster->{'members'} = {} unless ref $roster->{'members'} eq 'HASH';
	for my $a (sort keys %{ $roster->{'members'} }) {
		my $m = $roster->{'members'}{$a};
		next unless ref $m eq 'HASH';
		next if defined $m->{'name'} && !ref $m->{'name'} && length "$m->{'name'}";
		my $n = eval { &subs::agent_name_for($common, $a) } // '';
		$m->{'name'} = $n if defined $n && length $n;
	}
	return ($roster, '');
}

# The worker's human-readable name (AgentNames.pm): an explicit name is
# registered for the agent, otherwise its existing name is used.
sub _team_name_for {
	my ($common, $agent, $want) = @_;
	if (defined $want && !ref $want && length "$want") {
		my ($rec, $err) = &subs::agent_name_set($common, $agent, "$want", no_park => 1);
		return ('', $err) if $err;
		return ($rec->{'name'}, '');
	}
	my $name = eval { &subs::agent_name_for($common, $agent) } // '';
	return (defined $name ? $name : '', '');
}

# Resolve one address token to an agent id: an exact roster member, then a
# roster member's human name (case-insensitive), then the name registry. Returns
# '' when the token matches nobody on the roster or registry.
sub _team_resolve_token {
	my ($common, $roster, $token) = @_;
	return '' unless defined $token && !ref $token && length "$token";
	my $members = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	return "$token" if $members->{"$token"};
	my $key = eval { &subs::agent_name_key("$token") } // '';
	return '' unless length $key;
	for my $a (sort keys %$members) {
		my $m = $members->{$a};
		next unless ref $m eq 'HASH';
		my $mn = $m->{'name'} // '';
		my $mk = length $mn ? (eval { &subs::agent_name_key($mn) } // lc $mn) : '';
		return $a if length $mk && $mk eq $key;
	}
	my $resolved = eval { &subs::agent_name_resolve($common, "$token") } // '';
	return $resolved if defined $resolved && length $resolved;
	return '';
}

sub agent_team_save {
	my ($common, $roster) = @_;
	$roster->{'updated_at'} = time();
	my $path = agent_team_teams_dir($common) . "/$roster->{'id'}.json";
	return agent_team_write_json_atomic($path, $roster);
}

# Keep a team member's pool record off the idle pool when a roster write puts
# the agent on a team (leader seat, add, join). Peasantry.pm owns the pool
# rules; load it on demand so AgentTeams.pm stays standalone for the CLI and
# tests. A pool failure never fails the roster write.
sub _team_hold_pool_record {
	my ($common, $agent, $team) = @_;
	return unless defined $agent && !ref $agent && length $agent;
	return unless defined $team && !ref $team && length $team;
	my $plib = __FILE__;
	$plib =~ s{[^/]+$}{Peasantry.pm};
	require $plib if !defined &agent_peasant_hold_in_team && -f $plib;
	return unless defined &agent_peasant_hold_in_team;
	eval { &agent_peasant_hold_in_team($common, "$agent", "$team") };
	return;
}

sub agent_team_create {
	my ($common, %a) = @_;
	my $leader = (defined $a{'leader'} && !ref $a{'leader'}) ? "$a{'leader'}" : '';
	$leader = (defined $a{'agent'} && !ref $a{'agent'}) ? "$a{'agent'}" : '' unless length $leader;
	$leader =~ s/^\s+|\s+$//g;
	# A team may be created with no leader (a leaderless board lane); an agent
	# takes the lead later with agent_team_set_leader / the team leader verb.
	my ($roster, $err) = agent_team_with_lock($common, sub {
		my $tdir = agent_team_teams_dir($common);
		my $id = $a{'id'};
		my ($sugg, $named_from_pool);
		if (!defined $id || !length $id) {
			# Use an existing team that fits the work by default; otherwise
			# take the first free task-relevant name from the 200-name pool.
			my ($fit) = agent_team_find_fit($common, %a);
			if (ref $fit eq 'HASH') {
				my $fid = defined $fit->{'id'} && !ref $fit->{'id'} ? "$fit->{'id'}" : '';
				if (length $fid) {
					my ($fresh) = agent_team_load($common, $fid);
					$fresh = $fit unless ref $fresh eq 'HASH';
					$fresh->{'reused'} = JSON::PP::true;
					return ($fresh, '');
				}
			}
			$sugg = agent_team_name_suggestions($common, %a);
			my $rec = $sugg->{'recommended'} || [];
			$id = @$rec ? $rec->[0] : '';
			$named_from_pool = 1 if defined $id && length $id;
			$id = agent_team_next_numeric_id($tdir) unless defined $id && length $id;
		}
		return (undef, "invalid team id $id") unless agent_team_valid_id($id);
		my $path = "$tdir/$id.json";
		if (-f $path) {
			if ($a{'if_missing'}) {
				my $existing = agent_team_read_json($path);
				if (ref $existing eq 'HASH') {
					$existing->{'reused'} = JSON::PP::true;
					return ($existing, '');
				}
			}
			return (undef, "team $id already exists");
		}
		my $now = time();
		my $lead_name = '';
		if (length $leader) {
			my ($n, $nerr) = _team_name_for($common, $leader, $a{'name'});
			return (undef, $nerr) if defined $nerr && length $nerr;
			$lead_name = defined $n ? $n : '';
		}
		my $members = {};
		if (length $leader) {
			$members->{$leader} = {
				agent => $leader, role => 'leader', status => 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $lead_name && length $lead_name ? (name => $lead_name) : ()),
				last_seen => $now,
			};
		}
		my $roster = {
			id         => $id,
			leader     => $leader,
			root_job   => $a{'root_job'} // $a{'job'} // undef,
			task       => $a{'task'} // undef,
			created_by => $a{'agent'} // $leader,
			created_at => $now,
			updated_at => $now,
			epoch      => 1,
			members    => $members,
			assignments => {},
		};
		agent_team_write_json_atomic($path, $roster);
		if ($named_from_pool && ref $sugg eq 'HASH') {
			my @alts = grep { lc($_) ne lc($id) } @{ $sugg->{'recommended'} || [] };
			splice(@alts, $TEAM_NAME_ALT_COUNT) if @alts > $TEAM_NAME_ALT_COUNT;
			$roster->{'alternatives'} = _team_name_shuffle(_team_name_random_seed(), \@alts);
		}
		return ($roster, '');
	});
	return (undef, $err) if $err;
	if (ref $roster eq 'HASH' && !$roster->{'reused'}) {
		my $lead = (defined $roster->{'leader'} && !ref $roster->{'leader'}) ? "$roster->{'leader'}" : '';
		my $tid  = (defined $roster->{'id'} && !ref $roster->{'id'}) ? "$roster->{'id'}" : '';
		_team_hold_pool_record($common, $lead, $tid) if length $lead && length $tid;
	}
	return ($roster, '');
}

# Remove an empty team from the Teams board. A team with members is refused so a
# person cannot drop working agents by deleting their lane; return them first.
sub agent_team_delete {
	my ($common, $id) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return (undef, 'team id required') unless length $id;
	return (undef, "invalid team id $id") unless agent_team_valid_id($id);
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $members = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
		my @names = grep { defined $_ && length $_ } keys %{$members};
		return (undef, "team $id has members; return them first") if @names;
		my $path = agent_team_teams_dir($common) . "/$id.json";
		unlink $path or return (undef, "could not delete team $id");
		return ($roster, '');
	});
}

# Teams whose roster lists the agent (as a member or its leader seat), other
# than $except. A worker belongs to one team: taking, adding or joining another
# team as a worker refuses a second membership so a worker is never
# double-booked or a leader taken as another team's worker. A LEADER may lead
# many teams (one leader, many teams): agent_team_set_leader checks
# agent_team_worker_memberships instead, so leader seats are not exclusive.
sub agent_team_memberships {
	my ($common, $agent, $except) = @_;
	return () unless defined $agent && length $agent;
	my $dir = agent_team_teams_dir($common);
	opendir(my $dh, $dir) or return ();
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	my @out;
	for my $name (@names) {
		my $roster = agent_team_read_json("$dir/$name");
		next unless ref $roster eq 'HASH';
		my $tid = (defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}")
			? "$roster->{'id'}" : ($name =~ s/\.json$//r);
		next if defined $except && length $except && $tid eq "$except";
		my $lead = (defined $roster->{'leader'} && !ref $roster->{'leader'}) ? "$roster->{'leader'}" : '';
		my $is_member = ref $roster->{'members'} eq 'HASH' && $roster->{'members'}{$agent};
		push @out, $tid if (length $lead && $lead eq "$agent") || $is_member;
	}
	return @out;
}

# Teams (other than $except) where the agent is a WORKER: a member that is not
# that roster's leader seat and whose role is not 'leader'. One leader may
# lead many teams, so agent_team_set_leader refuses only a second membership
# that is a worker seat; an agent whose other memberships are all leader seats
# may take another team's lead. add/join still use agent_team_memberships, so
# a leader of any team is not taken as another team's worker.
sub agent_team_worker_memberships {
	my ($common, $agent, $except) = @_;
	return () unless defined $agent && length $agent;
	my $dir = agent_team_teams_dir($common);
	opendir(my $dh, $dir) or return ();
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	my @out;
	for my $name (@names) {
		my $roster = agent_team_read_json("$dir/$name");
		next unless ref $roster eq 'HASH';
		my $tid = (defined $roster->{'id'} && !ref $roster->{'id'} && length "$roster->{'id'}")
			? "$roster->{'id'}" : ($name =~ s/\.json$//r);
		next if defined $except && length $except && $tid eq "$except";
		my $lead = (defined $roster->{'leader'} && !ref $roster->{'leader'}) ? "$roster->{'leader'}" : '';
		next if length $lead && $lead eq "$agent";
		my $m = ref $roster->{'members'} eq 'HASH' ? $roster->{'members'}{$agent} : undef;
		next unless ref $m eq 'HASH';
		next if (($m->{'role'} // '') eq 'leader');
		push @out, $tid;
	}
	return @out;
}

sub agent_team_add_member {
	my ($common, $id, $agent, %a) = @_;
	return (undef, 'agent required') unless defined $agent && length $agent;
	my ($roster, $err) = agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my @other = agent_team_memberships($common, $agent, $id);
		return (undef, "agent $agent is already on team $other[0]; remove it there first") if @other;
		my $now = time();
		my $role = $a{'role'} // 'worker';
		$role = 'worker' unless $ROLES{$role};
		my ($mname, $nerr) = _team_name_for($common, $agent, $a{'name'});
		return (undef, $nerr) if $nerr;
		if (my $m = $roster->{'members'}{$agent}) {
			$m->{'role'}   = $role if $a{'set_role'};
			$m->{'status'} = $a{'status'} if defined $a{'status'} && $STATUSES{$a{'status'}};
			$m->{'thread'} = $a{'thread'} if exists $a{'thread'};
			$m->{'host'}   = $a{'host'} if exists $a{'host'};
			$m->{'name'}   = $mname if defined $mname && length $mname;
			for my $k (qw(character model model_reason model_source work_profile)) {
				$m->{$k} = $a{$k} if exists $a{$k};
			}
			$m->{'last_seen'} = $now;
		} else {
			$roster->{'members'}{$agent} = {
				agent => $agent, role => $role,
				status => (defined $a{'status'} && $STATUSES{$a{'status'}}) ? $a{'status'} : 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $mname && length $mname ? (name => $mname) : ()),
				last_seen => $now,
			};
			for my $k (qw(character model model_reason model_source work_profile)) {
				$roster->{'members'}{$agent}{$k} = $a{$k} if exists $a{$k}; 
			}
		}
		agent_team_save($common, $roster);
		return ($roster, '');
	});
	return (undef, $err) if $err;
	_team_hold_pool_record($common, $agent, $id) if ref $roster eq 'HASH';
	return ($roster, '');
}

# Text of the high-priority "worker joined; you are the leader" note. Shared
# by `add --notify` (the owner adds a helper around a running job) and `join`
# (an agent from any runtime adds itself), so the leader sees the same assign
# address and wait command either way.
sub agent_team_join_note_text {
	my ($id, $roster, $worker, %o) = @_;
	my $lead = $roster->{'leader'} // '';
	my $job = $roster->{'root_job'} ? " for job $roster->{root_job}" : '';
	my $wm = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH' && ref $roster->{'members'}{$worker} eq 'HASH')
		? ($roster->{'members'}{$worker}{'name'} // '') : '';
	my $wdisp = (defined $wm && !ref $wm && length "$wm") ? "$wm ($worker)" : $worker;
	my @where;
	push @where, 'thread ' . $o{'thread'} if defined $o{'thread'} && length $o{'thread'};
	push @where, 'host ' . $o{'host'} if defined $o{'host'} && length $o{'host'};
	my $where = @where ? ' (' . join(', ', @where) . ')' : '';
	return "team $id: worker $wdisp joined$where. You are the leader ($lead) of team $id$job. "
		. "Delegate a disjoint slice: agent_teams.pl send --id $id --from $lead --to team:$id/$worker --type assign --corr <corr> --text \"...\"; "
		. "collect ack/result with: agent_teams.pl wait --id $id --agent $lead; "
		. "heartbeat and lease/reap recover a lost worker. Addresses: leader, all, team:$id, team:$id/<agent>. "
		. "When the team finishes, leave recommendations for the team system: agent_teams.pl feedback add --id $id --from <agent> --text \"...\".";
}

# Self-join: any runtime (Zed MCP, opencode, a Coding thread, a third-party
# IDE) adds its acting agent to an existing team and notifies the leader once.
# An existing member is refreshed without a second note; host defaults to the
# caller's host and the caller supplies a unique agent id via --agent or
# JAWNOS_AGENT. Returns the roster, added/already and the join note.
sub agent_team_join {
	my ($common, $id, $agent, %a) = @_;
	return (undef, 'agent required') unless defined $agent && length $agent;
	return (undef, 'team id required') unless agent_team_valid_id($id);
	my ($roster, $err, $added);
	($roster, $err, $added) = agent_team_with_lock($common, sub {
		my ($r, $e) = agent_team_load($common, $id);
		return (undef, $e) if $e;
		my @other = agent_team_memberships($common, $agent, $id);
		return (undef, "agent $agent is already on team $other[0]; leave it first", 0) if @other;
		my $now = time();
		my $is_new = $r->{'members'}{$agent} ? 0 : 1;
		my $role = $a{'role'} // 'worker';
		$role = 'worker' unless $ROLES{$role};
		my ($mname, $nerr) = _team_name_for($common, $agent, $a{'name'});
		return (undef, $nerr, 0) if $nerr;
		if (my $m = $r->{'members'}{$agent}) {
			$m->{'thread'} = $a{'thread'} if exists $a{'thread'};
			$m->{'host'}   = $a{'host'}   if exists $a{'host'};
			$m->{'status'} = $a{'status'} if defined $a{'status'} && $STATUSES{$a{'status'}};
			$m->{'name'}   = $mname if defined $mname && length $mname;
			$m->{'last_seen'} = $now;
		} else {
			$r->{'members'}{$agent} = {
				agent => $agent, role => $role,
				status => (defined $a{'status'} && $STATUSES{$a{'status'}}) ? $a{'status'} : 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $mname && length $mname ? (name => $mname) : ()),
				last_seen => $now,
			};
		}
		agent_team_save($common, $r);
		return ($r, '', $is_new);
	});
	return (undef, $err) if $err;
	_team_hold_pool_record($common, $agent, $id) if ref $roster eq 'HASH';
	my $notify = exists $a{'notify'} ? ($a{'notify'} ? 1 : 0) : 1;
	my $lead = $roster->{'leader'} // '';
	my ($note, $notice) = (undef, '');
	if ($notify && $added) {
		if (!length $lead) {
			$notice = 'no leader to notify';
		} elsif ($lead eq $agent) {
			$notice = 'leader joined the team';
		} else {
			my $text = agent_team_join_note_text($id, $roster, $agent,
				thread => $a{'thread'}, host => $a{'host'});
			my ($m, $se) = agent_team_send($common, $id, $agent, 'leader', $text,
				type => 'join', priority => 'high',
				worktree => $a{'worktree'}, branch => $a{'branch'});
			if ($se) { $notice = $se; } else { $note = $m; }
		}
	}
	# An explicit join ("join team db") picks up the first queued job waiting on
	# the team as an assignment to this agent. Automatic peasantry roadmap joins
	# go through agent_peasant_take, not here, and only join the roster because
	# the worker is already on its own job.
	my ($pickup, $pickup_err) = ({ ok => 1, picked => 0 }, '');
	my $assign_lib = __FILE__;
	$assign_lib =~ s{[^/]+$}{AgentTeamsAssign.pm};
	require $assign_lib if !defined &agent_team_pickup_job && -f $assign_lib;
	if (defined &agent_team_pickup_job) {
		($pickup, $pickup_err) = eval { agent_team_pickup_job($common, $id, $agent,
			(defined $a{'from'} && !ref $a{'from'} && length "$a{'from'}" ? (from => "$a{'from'}") : ())) };
		$pickup_err = "$@" if $@ && !length($pickup_err // '');
		$pickup = { ok => 1, picked => 0 } unless ref $pickup eq 'HASH';
	}
	my ($fresh) = eval { agent_team_load($common, $id) };
	$roster = $fresh if ref $fresh eq 'HASH';
	my %ans = (
		team     => $roster,
		member   => $agent,
		added    => ($added ? 1 : 0),
		already  => ($added ? 0 : 1),
		notified => $note,
		notice   => $notice,
		picked   => ($pickup->{'picked'} ? 1 : 0),
	);
	if ($pickup->{'picked'}) {
		$ans{'job'} = $pickup->{'job'} // '';
		$ans{'corr'} = $pickup->{'corr'} // '';
		$ans{'correlation_id'} = $pickup->{'correlation_id'} // ($pickup->{'corr'} // '');
		$ans{'assignment'} = $pickup->{'assignment'} if ref $pickup->{'assignment'} eq 'HASH';
	}
	elsif (length($pickup_err // '') || length($pickup->{'error'} // '')) {
		$ans{'pickup_error'} = length($pickup_err // '') ? $pickup_err : $pickup->{'error'};
	}
	return (\%ans, '');
}

sub agent_team_remove_member {
	my ($common, $id, $agent) = @_;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		return (undef, "$agent is not in team $id") unless $roster->{'members'}{$agent};
		delete $roster->{'members'}{$agent};
		my $notice = '';
		if (($roster->{'leader'} // '') eq $agent) {
			$roster->{'leader'} = '';
			my @rest = sort keys %{ $roster->{'members'} };
			$notice = @rest ? 'leader seat dropped' : 'team has no members or leader';
		}
		agent_team_save($common, $roster);
		return ($roster, $notice);
	});
}

# A roster member seen longer ago than this is retired from its team. IDE
# (MCP) threads get a faster seven-minute window: no call for seven minutes
# and no command in flight means the editor thread is gone, so team leaders
# stop assigning work to it. House Coding threads keep the one-hour window.
# A retired IDE agent keeps its name record and agent id (uuid); only its team
# membership and worker pool record are retired, so walking away and coming
# back keeps the same name and uuid.
sub agent_team_stale_secs { return 3600; }
sub agent_team_ide_stale_secs { return 420; }

sub agent_team_ide_agent {
	my ($agent) = @_;
	return (defined $agent && !ref $agent && "$agent" =~ m{^mcp(?:[:/]|$)}) ? 1 : 0;
}

sub agent_team_running_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . '/running';
	make_path($dir) unless -d $dir;
	return $dir;
}

sub agent_team_running_path {
	my ($common, $agent) = @_;
	return undef unless defined $agent && !ref $agent && length "$agent";
	return agent_team_running_dir($common) . '/' . sha1_hex("$agent") . '.json';
}

# Mark an in-flight MCP tool call/command for one agent. The marker carries the
# process id and a heartbeat time so the stale sweep can tell a long-running
# command from a dead thread.
sub agent_team_running_mark {
	my ($common, $agent, %o) = @_;
	my $path = agent_team_running_path($common, $agent);
	return 0 unless defined $path;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $old = agent_team_read_json($path);
	my $started = (ref $old eq 'HASH' && ($old->{'agent'} // '') eq "$agent" && defined $old->{'started'})
		? int($old->{'started'}) : $now;
	my $rec = {
		agent => "$agent",
		tool => (defined $o{'tool'} && !ref $o{'tool'} ? "$o{'tool'}" : ''),
		pid => $$,
		started => $started,
		updated => $now,
		count => (defined $o{'count'} && !ref $o{'count'} && "$o{'count'}" =~ /^\d+$/ ? int($o{'count'}) : 1),
	};
	eval { agent_team_write_json_atomic($path, $rec); 1 } or return 0;
	return 1;
}

sub agent_team_running_clear {
	my ($common, $agent) = @_;
	my $path = agent_team_running_path($common, $agent);
	return 0 unless defined $path;
	return -f $path ? (unlink($path) ? 1 : 0) : 1;
}

# True when the agent has a live running-command marker: its process is alive
# or its marker is inside the grace window (a board written on another host).
sub agent_team_agent_running_command {
	my ($common, $agent, %o) = @_;
	my $path = agent_team_running_path($common, $agent);
	return 0 unless defined $path && -f $path;
	my $m = agent_team_read_json($path);
	return 0 unless ref $m eq 'HASH' && (($m->{'agent'} // '') eq "$agent");
	my $pid = int($m->{'pid'} || 0);
	if ($pid > 0) {
		my $alive = eval { kill 0, $pid };
		return 1 if $alive;
	}
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $updated = int($m->{'updated'} || $m->{'started'} || 0);
	my $grace = (defined $o{'grace'} && !ref $o{'grace'} && "$o{'grace'}" =~ /^\d+$/)
		? int($o{'grace'}) : agent_team_ide_stale_secs();
	return ($updated > 0 && ($now - $updated) <= $grace) ? 1 : 0;
}

# Whether one roster member is stale under the IDE or house window, unless a
# command is in flight for it.
sub agent_team_member_is_stale {
	my ($common, $agent, $m, %o) = @_;
	return 0 unless ref $m eq 'HASH';
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $seen = $m->{'last_seen'};
	return 0 unless defined $seen && !ref $seen && "$seen" =~ /^\d+(?:[.]\d+)?$/;
	my $base = (defined $o{'max_age'} && !ref $o{'max_age'} && "$o{'max_age'}" =~ /^\d+$/)
		? int($o{'max_age'}) : agent_team_stale_secs();
	my $ide_age = (defined $o{'ide_max_age'} && !ref $o{'ide_max_age'} && "$o{'ide_max_age'}" =~ /^\d+$/)
		? int($o{'ide_max_age'}) : agent_team_ide_stale_secs();
	my $limit = (agent_team_ide_agent($agent) && $ide_age < $base) ? $ide_age : $base;
	return 0 unless ($now - int($seen)) > $limit;
	return 0 if agent_team_agent_running_command($common, $agent, now => $now);
	return 1;
}

# Retire roster members whose last_seen is older than max_age (default one
# hour) from the team (and from one team when id is given). A retired member
# is removed from the roster; when the leader itself goes stale the leader seat
# drops (leader clears) like any other membership rather than being handed to
# another member. Returns (\@retired, '') where each row is
# { team, agent, role, last_seen }.
sub agent_team_retire_stale {
	my ($common, %o) = @_;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/)
		? int($o{'now'}) : time();
	my $max_age = (defined $o{'max_age'} && !ref $o{'max_age'} && "$o{'max_age'}" =~ /^\d+$/)
		? int($o{'max_age'})
		: (defined $o{'stale_secs'} && !ref $o{'stale_secs'} && "$o{'stale_secs'}" =~ /^\d+$/)
			? int($o{'stale_secs'}) : agent_team_stale_secs();
	return agent_team_with_lock($common, sub {
		my $tdir = agent_team_teams_dir($common);
		my @ids;
		if (defined $o{'id'} && !ref $o{'id'} && length "$o{'id'}") {
			my $one = "$o{'id'}";
			return ([], "invalid team id $one") unless agent_team_valid_id($one);
			@ids = ($one);
		}
		else {
			opendir(my $dh, $tdir) or return ([], '');
			@ids = sort map { /^([A-Za-z0-9_.-]+)[.]json$/ ? $1 : () } readdir($dh);
			closedir $dh;
		}
		my $ide_max_age = (defined $o{'ide_max_age'} && !ref $o{'ide_max_age'} && "$o{'ide_max_age'}" =~ /^\d+$/)
			? int($o{'ide_max_age'}) : agent_team_ide_stale_secs();
		my @retired;
		for my $tid (@ids) {
			my $roster = agent_team_read_json("$tdir/$tid.json");
			next unless ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH';
			my @gone;
			for my $who (sort keys %{ $roster->{'members'} }) {
				my $m = $roster->{'members'}{$who};
				next unless ref $m eq 'HASH';
				next unless agent_team_member_is_stale($common, $who, $m,
					now => $now, max_age => $max_age, ide_max_age => $ide_max_age);
				push @gone, $who;
			}
			next unless @gone;
			for my $who (@gone) {
				my $m = $roster->{'members'}{$who};
				my $name = (ref $m eq 'HASH' && defined $m->{'name'} && length "$m->{'name'}") ? "$m->{'name'}"
					: (($_subs_provides->('agent_name_for')) ? (eval { &subs::agent_name_for($common, $who) } // '') : '');
				push @retired, {
					team => $tid,
					agent => $who,
					role => (ref $m eq 'HASH' ? ($m->{'role'} // 'worker') : 'worker'),
					last_seen => (ref $m eq 'HASH' ? int($m->{'last_seen'} || 0) : 0),
					(name => $name),
					ageless => (agent_team_ide_agent($who) ? 1 : 0),
				};
				delete $roster->{'members'}{$who};
				# Remove the retired worker's pool record so it is no longer an
				# active worker; the name record and agent id (uuid) stay for its return.
				my $ppath = agent_team_board_dir($common) . '/peasants/' . sha1_hex("$who") . '.json';
				unlink $ppath if -f $ppath;
				if (($_subs_provides->('agent_name_touch'))) {
					eval { &subs::agent_name_touch($common, $who, now => $now) };
				}
			}
			my $lead = $roster->{'leader'} // '';
			if (length $lead && !$roster->{'members'}{$lead}) {
				$roster->{'leader'} = '';
			}
			agent_team_save($common, $roster);
		}
		return (\@retired, '');
	});
}

sub agent_team_set_leader {
	my ($common, $id, $agent, %a) = @_;
	$agent = (defined $agent && !ref $agent) ? "$agent" : '';
	$agent =~ s/^\s+|\s+$//g;
	return (undef, 'agent required') unless length $agent;
	my $old_leader = '';
	my ($roster, $err) = agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my @other = agent_team_worker_memberships($common, $agent, $id);
		return (undef, "agent $agent is already on team $other[0]; remove it there first") if @other;
		my $now = time();
		my ($lname, $lnerr) = _team_name_for($common, $agent, $a{'name'});
		return (undef, $lnerr) if defined $lnerr && length $lnerr;
		my $m = $roster->{'members'}{$agent};
		unless (ref $m eq 'HASH') {
			$m = {
				agent => $agent, role => 'leader', status => 'joined',
				thread => $a{'thread'} // undef, host => $a{'host'} // undef,
				(defined $lname && length $lname ? (name => $lname) : ()),
				last_seen => $now,
			};
			$roster->{'members'}{$agent} = $m;
		}
		$m->{'name'} = $lname if defined $lname && length $lname;
		my $old = $roster->{'leader'};
		if (defined $old && length $old && $old ne $agent && ref $roster->{'members'}{$old} eq 'HASH') {
			$roster->{'members'}{$old}{'role'} = 'worker';
		}
		$old_leader = "$old" if defined $old && !ref $old && length $old && $old ne $agent;
		$roster->{'leader'} = $agent;
		$m->{'role'} = 'leader';
		$m->{'last_seen'} = $now;
		agent_team_save($common, $roster);
		return ($roster, '');
	});
	return (undef, $err) if $err;
	if (ref $roster eq 'HASH') {
		_team_hold_pool_record($common, $agent, $id);
		_team_hold_pool_record($common, $old_leader, $id) if length $old_leader;
	}
	return ($roster, '');
}

sub agent_team_set_member_status {
	my ($common, $id, $agent, $status) = @_;
	return (undef, "unknown status $status") unless $STATUSES{$status};
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $m = $roster->{'members'}{$agent};
		return (undef, "$agent is not in team $id") unless $m;
		$m->{'status'} = $status;
		$m->{'last_seen'} = time();
		agent_team_save($common, $roster);
		return ($roster, '');
	});
}

# Agents on a roster that are in standby: a member whose status is 'standby'
# (team status --id T --member A --status standby, set when a leader finishes
# its turn waiting for team mail). Returns { agent => [ { team, role }, ... ] };
# an unreadable roster is skipped, never thrown.
sub agent_team_standby_agents {
	my ($common) = @_;
	my %out;
	my $teams = eval { agent_team_list($common) };
	$teams = [] unless ref $teams eq 'ARRAY';
	for my $t (@$teams) {
		next unless ref $t eq 'HASH';
		my $id = $t->{'id'} // '';
		next unless length $id;
		my ($r) = eval { agent_team_load($common, $id) };
		next unless ref $r eq 'HASH' && ref $r->{'members'} eq 'HASH';
		for my $a (sort keys %{ $r->{'members'} }) {
			my $m = $r->{'members'}{$a};
			next unless ref $m eq 'HASH';
			next unless lc($m->{'status'} // '') eq 'standby';
			push @{ $out{$a} }, { team => $id, role => ($m->{'role'} // 'worker') };
		}
	}
	return \%out;
}

# End an agent's standby: every roster member for the agent that is in standby
# goes back to 'joined' (the wake tick started its run). Returns how many
# rosters changed.
sub agent_team_standby_clear {
	my ($common, $agent) = @_;
	return 0 unless defined $agent && length $agent;
	my $on = agent_team_standby_agents($common);
	my $rows = ref $on eq 'HASH' ? ($on->{$agent} || []) : [];
	my $n = 0;
	for my $row (@$rows) {
		next unless ref $row eq 'HASH' && length($row->{'team'} // '');
		my ($r) = eval { agent_team_set_member_status($common, $row->{'team'}, $agent, 'joined') };
		$n++ if $r;
	}
	return $n;
}

sub agent_team_list {
	my ($common) = @_;
	return agent_team_with_lock($common, sub {
		my $tdir = agent_team_teams_dir($common);
		my @out;
		opendir(my $dh, $tdir) or return \@out;
		for my $name (sort readdir($dh)) {
			next unless $name =~ /^([A-Za-z0-9_.-]+)\.json$/;
			my $r = agent_team_read_json("$tdir/$name");
			next unless $r;
			push @out, {
				id       => $r->{'id'},
				leader   => $r->{'leader'},
				root_job => $r->{'root_job'},
				task     => $r->{'task'},
				members  => scalar(keys %{ $r->{'members'} || {} }),
				updated_at => $r->{'updated_at'},
			};
		}
		closedir $dh;
		return \@out;
	});
}

# ---- addressing -------------------------------------------------------------

sub agent_team_address_parse {
	my ($addr) = @_;
	$addr = '' unless defined $addr;
	$addr =~ s/^\s+|\s+$//g;
	return { kind => 'all', raw => $addr } if $addr eq 'all';
	return { kind => 'leader', raw => $addr } if $addr eq 'leader';
	if ($addr =~ m{^team:([^/]+?)(?:/(.+))?$}) {
		my ($id, $member) = ($1, $2);
		# team:<id>/all is that team's whole roster, never every agent in the house
		if (defined $member && length $member && lc($member) eq 'all') {
			return { kind => 'team', team => $id, raw => $addr };
		}
		if (defined $member && length $member) {
			return { kind => 'member', team => $id, agent => $member, raw => $addr };
		}
		return { kind => 'team', team => $id, raw => $addr };
	}
	return { kind => 'direct', agent => $addr, raw => $addr };
}

# A reply status (ack/affirm/dismiss) with the word forms a person or agent
# may type normalised to the three canonical values; '' when not a status.
sub agent_team_reply_status {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = lc "$v";
	$s =~ s/^\s+|\s+$//g;
	return 'ack' if $s eq 'ack' || $s eq 'acknowledge' || $s eq 'acknowledged';
	return 'affirm' if $s eq 'affirm' || $s eq 'affirmed' || $s eq 'accept' || $s eq 'accepted' || $s eq 'approve' || $s eq 'approved' || $s eq 'yes';
	return 'dismiss' if $s eq 'dismiss' || $s eq 'dismissed' || $s eq 'decline' || $s eq 'declined' || $s eq 'reject' || $s eq 'rejected' || $s eq 'no';
	return '';
}

# Every recipient of a team message except the replying agent, resolved from
# the stored to_agents and the sender, for a reply-all.
sub agent_team_reply_recipients {
	my ($parent, $self) = @_;
	return [] unless ref $parent eq 'HASH';
	my @out;
	my %seen;
	my $push = sub {
		my ($a) = @_;
		return unless defined $a && !ref $a && length "$a";
		my $v = "$a";
		$v =~ s/^\s+|\s+$//g;
		return unless length $v;
		return if $v eq 'all' || $v eq 'leader' || $v =~ m{^team:};
		return if defined $self && length $self && $v eq $self;
		return if $seen{$v}++;
		push @out, $v;
	};
	$push->($parent->{'from'});
	for my $a (@{ ref $parent->{'to_agents'} eq 'ARRAY' ? $parent->{'to_agents'} : [] }) { $push->($a); }
	return \@out;
}

sub agent_team_recipients {
	my ($parsed, $roster, $sender, $common) = @_;
	my @agents;
	my $kind = $parsed->{'kind'} // 'direct';
	if ($kind eq 'all') {
		@agents = keys %{ ($roster && $roster->{'members'}) || {} };
	} elsif ($kind eq 'team') {
		my $id = $parsed->{'team'};
		if ($roster && (!$roster->{'id'} || $roster->{'id'} eq $id)) {
			@agents = keys %{ $roster->{'members'} || {} };
		}
	} elsif ($kind eq 'member') {
		my $id = $parsed->{'team'};
		if ($roster && (!$roster->{'id'} || $roster->{'id'} eq $id)) {
			my $a = $parsed->{'agent'};
			if (defined $a && $a eq 'leader') {
				# Resolve the leader through the roster like every other address:
				# a roster may record the leader by human name ('Eva') while the
				# leader's thread id is scoped ('mcp:zed/<scope>'), and the mail
				# consumers exact-match to_agents, so the bare name strands mail.
				my $lead = $roster->{'leader'};
				if (defined $lead && length $lead) {
					my $resolved = _team_resolve_token($common, $roster, $lead);
					@agents = (defined $resolved && length $resolved ? $resolved : $lead);
				}
			}
			elsif (defined $a && lc($a) eq 'all') {
				# team:<id>/all is the whole roster of that team, never everyone
				@agents = keys %{ $roster->{'members'} || {} };
			}
			else {
				my $resolved = _team_resolve_token($common, $roster, $a);
				$resolved = $a if (!defined $resolved || !length $resolved) && defined $a;
				@agents = ($resolved) if defined $resolved && length $resolved && $roster->{'members'}{$resolved};
			}
		}
	} elsif ($kind eq 'leader') {
		if ($roster && defined $roster->{'leader'} && length $roster->{'leader'}) {
			# As above: resolve a name-recorded leader to its scoped member id.
			my $resolved = _team_resolve_token($common, $roster, $roster->{'leader'});
			@agents = (defined $resolved && length $resolved ? $resolved : $roster->{'leader'});
		}
	} else {
		my $a = $parsed->{'agent'};
		if (defined $a && length $a) {
			my $resolved = _team_resolve_token($common, $roster, $a);
			$resolved = $a unless defined $resolved && length $resolved;
			@agents = ($resolved) if length $resolved;
		}
	}
	my %seen;
	# The leader address names the leader even when the leader is the sender:
	# the dynamic-join note an active leader sends when it adds a helper has to
	# reach that same leader, and reap's lost-worker note names the leader too.
	my $keep_sender = ($kind eq 'leader') ? 1 : 0;
	return grep { defined $_ && length $_ && !$seen{$_}++ && ($keep_sender || !defined $sender || $_ ne $sender) } @agents;
}

# ---- messages / correlation / assignment state -----------------------------

sub agent_team_message_types { return sort keys %TYPES; }

sub agent_team_message_validate {
	my ($m) = @_;
	return (0, 'message must be a hash') unless ref $m eq 'HASH';
	my $from = $m->{'from'};
	my $to   = $m->{'to'};
	my $type = $m->{'type'};
	return (0, 'from required') unless defined $from && length $from;
	return (0, 'to required')   unless defined $to && length $to;
	return (0, 'type required') unless defined $type && length $type;
	return (0, "unknown team message type $type") unless $TYPES{$type};
	return (0, 'team_id required for team messages') unless defined $m->{'team_id'} && length $m->{'team_id'};
	if ($type eq 'assign') {
		# correlation is auto-assigned by send(); a caller may supply one.
	} elsif ($type eq 'result' || $type eq 'ack' || $type eq 'error') {
		my $corr = $m->{'correlation_id'} // $m->{'reply_to'};
		return (0, "$type requires correlation_id or reply_to") unless defined $corr && length $corr;
	} elsif ($type eq 'reply') {
		return (0, 'reply requires reply_to') unless defined $m->{'reply_to'} && length $m->{'reply_to'};
	}
	return (1, '');
}

# assignment state machine: queued -> acked -> replied; error from any active.
# affrm/dismiss come from a reply status and are terminal (never reaped).
sub agent_team_assignment_transition {
	my ($state, $event) = @_;
	$state = 'queued' unless defined $state && length $state;
	my %next = (
		queued   => { ack => 'acked', result => 'replied', error => 'error', assign => 'queued', affirm => 'affirmed', dismiss => 'dismissed' },
		acked    => { result => 'replied', error => 'error', ack => 'acked', affirm => 'affirmed', dismiss => 'dismissed' },
		replied  => { result => 'replied', ack => 'replied', affirm => 'affirmed', dismiss => 'dismissed' },
		affirmed => { result => 'affirmed', ack => 'affirmed', affirm => 'affirmed', dismiss => 'affirmed' },
		dismissed => { result => 'dismissed', ack => 'dismissed', affirm => 'dismissed', dismiss => 'dismissed' },
		error   => { result => 'error', ack => 'error', error => 'error', affirm => 'error', dismiss => 'error' },
	);
	my $row = $next{$state} or return undef;
	return $row->{$event};
}

# Best-effort real time push for a team message: the same agent_message frame
# the claim board sends, so an open Claims pane and any listener see the note
# without waiting for the 3 s poll. Silent when no websocket worker is present.
sub agent_team_push_message {
	my ($common, $m) = @_; 
	return 0 unless ref $m eq 'HASH';
	my $mod = __FILE__;
	$mod =~ s{[^/]+$}{ClaimMessages.pm};
	return 0 unless -f $mod;
	unless (($_subs_provides->('claim_message_push'))) {
		my $ok = eval { require $mod; 1 };
		return 0 unless $ok;
	}
	my $frame = {
		agent_message => {
			id => ($m->{'id'} // ''),
			team_id => ($m->{'team_id'} // ''),
			from => ($m->{'from'} // ''),
			to => ($m->{'to'} // ''),
			type => ($m->{'type'} // ''),
			priority => ($m->{'priority'} // 'normal'),
			status => ($m->{'status'} // ''),
			reply_to => ($m->{'reply_to'} // ''),
			text => substr(($m->{'text'} // ''), 0, 160),
			time => ($m->{'time'} // time()),
		},
		agent_claims => 'changed',
	};
	my $ok = eval { &subs::claim_message_push($common, '', $frame) ? 1 : 0 };
	return $ok ? 1 : 0;
}

sub agent_team_send {
	my ($common, $id, $from, $to, $text, %o) = @_;
	return (undef, 'from required') unless defined $from && length $from;
	return (undef, 'text required') unless defined $text && length $text;	my $type = $o{'type'} // 'note';
	if (defined $o{'type'} && length $o{'type'} && !$TYPES{$type}) {
		return (undef, "unknown team message type $type (want " . join(', ', sort keys %TYPES) . ')');
	}
	$type = 'note' unless $TYPES{$type};
	my $status = agent_team_reply_status($o{'status'});
	if (defined $o{'status'} && !ref $o{'status'} && length "$o{'status'}" && !length $status) {
		return (undef, 'status must be ack, affirm or dismiss');
	}
	# Cross-team: `team:<other>[/<member>]` names the other team's mailbox, so
	# the message lands in that roster's inbox (team_id = other) and records the
	# sending team as from_team.
	my $owner_id = $id;
	my $from_team = '';
	if (defined $to && $to =~ m{^team:([^/]+)}) {
		my $target = $1;
		if (defined $target && length $target && $target ne $id) {
			$owner_id = $target;
			$from_team = $id;
		}
	}
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $owner_id);
		return (undef, $err) if $err;
		my $parsed = agent_team_address_parse($to);
		my @recipients = agent_team_recipients($parsed, $roster, $from, $common);
		# A direct address that is not a team/leader/all target still sends even
		# if the recipient is not a roster member (cross-agent heads-up); team
		# and leader addresses resolve to roster members only. A human name is
		# resolved through the roster and the name registry first.
		if (!@recipients && ($parsed->{'kind'} eq 'direct')) {
			my $who = $parsed->{'agent'};
			my $res = _team_resolve_token($common, $roster, $who);
			$who = $res if defined $res && length $res;
			@recipients = ($who) if defined $who && length $who;
		}
		# An explicit team:<id>/<agent> address names a roster member. A worker
		# returned to the peasantry after a landed slice is no longer on the
		# roster, so silently sending would queue a message with no recipient or
		# an assignment with worker null: fail fast so the sender re-adds the
		# agent or addresses another member.
		if (!@recipients && ($parsed->{'kind'} // '') eq 'member') {
			my $who = $parsed->{'agent'} // '';
			return (undef, "team $owner_id: $who is not a member (it may have returned to the peasantry); re-add it or address another member")
				if $type eq 'assign';
			return (undef, "team $owner_id: $who is not a member; address a member of the roster or team:$owner_id/all");
		}
		if (!@recipients && ($parsed->{'kind'} // '') eq 'team' && !keys %{ ($roster && $roster->{'members'}) || {} }) {
			return (undef, "team $owner_id has no members to address");
		}
		my $mdir = agent_team_messages_dir($common);
		my $mid = agent_team_next_numeric_id($mdir);
		my $now = time();
		my $corr = $o{'correlation_id'} // $o{'reply_to'};
		if (!defined $corr || !length $corr) {
			$corr = agent_team_correlation_id() if $type eq 'assign';
		}
		my $reply_to = $o{'reply_to'};
		my $parent;
		if ($type eq 'reply' || $o{'reply_all'}) {
			my $pid = defined $reply_to && length $reply_to ? "$reply_to" : '';
			$pid =~ s/^\#//;
			$pid =~ s/^\s+|\s+$//g;
			$pid = agent_team_pad_id($pid) if $pid =~ /^\d+$/;
			return (undef, 'reply wants --reply-to <message id>') unless length $pid;
			$parent = agent_team_read_json("$mdir/$pid.json");
			return (undef, "no message $pid to reply to") unless ref $parent eq 'HASH';
			$reply_to = $pid;
			$type = 'reply' if !defined $o{'type'} || !length $o{'type'};
			$corr = $parent->{'correlation_id'} if (!defined $corr || !length $corr) && defined $parent->{'correlation_id'};
			if (!$o{'reply_all'} && (!defined $to || !length $to)) {
				$to = $parent->{'from'} // '';
				@recipients = ($to) if length $to;
			}
		}
		if ($o{'reply_all'}) {
			my $list = agent_team_reply_recipients($parent, $from);
			@recipients = @$list if @$list;
			my @agents = ( $parent->{'from'} // '' );
			push @agents, @recipients;
			my %seen;
			@agents = grep { defined $_ && length $_ && !$seen{$_}++ && $_ ne $from } @agents;
			@recipients = @agents;
			$to = @agents ? join(',', @agents) : ($parent->{'from'} // '');
			$type = 'reply' if $type eq 'note';
		}
		return (undef, 'to required') unless defined $to && length $to;
		if ($type eq 'reply' && (!defined $reply_to || !length $reply_to)) {
			return (undef, 'reply requires reply_to');
		}
		my $warranty = $o{'no_warranty'} ? 0 : agent_team_message_warranty($now, $o{'warranty'});
		my $m = {
			id        => $mid,
			from      => $from,
			to        => $to,
			text      => $text,
			priority  => $o{'priority'} // 'normal',
			time      => $now,
			warranty  => $warranty,
			team_id   => $owner_id,
			type      => $type,
			to_agents => \@recipients,
		};
		$m->{'from_team'} = $from_team if length $from_team;
		$m->{'correlation_id'} = $corr if defined $corr && length $corr;
		$m->{'reply_to'} = $reply_to if defined $reply_to && length $reply_to;
		$m->{'status'} = $status if length $status;
		$m->{'worktree'} = $o{'worktree'} if defined $o{'worktree'} && length $o{'worktree'};
		$m->{'branch'}   = $o{'branch'}   if defined $o{'branch'}   && length $o{'branch'};
		$m->{'job'} = $o{'job'} if defined $o{'job'} && !ref $o{'job'} && length $o{'job'};
		# The person (Me → My name) is a message target too: `to` naming me,
		# owner, you or their name marks the note person => 1 so the Teams board
		# shows it in the personal chat log and the house notifies them.
		if (!($_subs_provides->('claim_message_person_target'))) {
			my $cm = __FILE__;
			$cm =~ s{[^/]+$}{ClaimMessages.pm};
			eval { require $cm; 1 } if -f $cm;
		}
		my $to_person = 0;
		if (($_subs_provides->('claim_message_person_target'))) {
			my $pname = &subs::claim_message_person_name($common);
			$to_person = 1 if &subs::claim_message_person_target($to, $pname);
		}
		else {
			$to_person = 1 if $to =~ /^\s*(?:me|owner|you)\s*$/i;
		}
		$m->{'person'} = 1 if $to_person;
		my ($ok, $verr) = agent_team_message_validate($m);
		return (undef, $verr) unless $ok;
		agent_team_write_json_atomic("$mdir/$mid.json", $m);

		# roster bookkeeping: sender seen; assignment correlation/state.
		my $sender_member = $roster->{'members'}{$from};
		if ($sender_member) {
			$sender_member->{'last_seen'} = $now;
			if ($type eq 'ready') { $sender_member->{'status'} = 'ready'; }
			elsif ($type eq 'heartbeat') { $sender_member->{'last_seen'} = $now; }
			elsif ($type eq 'shutdown') { $sender_member->{'status'} = 'done'; }
		}
		$roster->{'assignments'} = {} unless ref $roster->{'assignments'} eq 'HASH';
		if (length $status && defined $corr && length $corr) {
			if (my $a = $roster->{'assignments'}{$corr}) {
				my $next = agent_team_assignment_transition($a->{'state'}, $status);
				if (defined $next) {
					$a->{'state'} = $next;
					$a->{'updated_at'} = $now;
					$a->{'status_message_id'} = $mid;
					$a->{'status'} = $status;
				}
			}
		}
		if ($type eq 'assign' && defined $corr) {
			my $worker = @recipients ? $recipients[0] : undef;
			$roster->{'assignments'}{$corr} = {
				corr => $corr, state => 'queued', worker => $worker,
				message_id => $mid, created_at => $now, updated_at => $now,
				attempts => 1, lease_ttl => agent_team_lease_ttl(), lease_until => $now + agent_team_lease_ttl(),
				(defined $o{'job'} && !ref $o{'job'} && length $o{'job'} ? (job => $o{'job'}) : ()),
			};
			if ($worker && $roster->{'members'}{$worker}) {
				$roster->{'members'}{$worker}{'status'} = 'busy';
			}
		} elsif ($type eq 'ack' && defined $corr) {
			if (my $a = $roster->{'assignments'}{$corr}) {
				my $next = agent_team_assignment_transition($a->{'state'}, 'ack');
				if (defined $next) { $a->{'state'} = $next; $a->{'updated_at'} = $now; $a->{'ack_message_id'} = $mid; }
			}
		} elsif (($type eq 'result' || $type eq 'error') && defined $corr) {
			my $ev = $type eq 'result' ? 'result' : 'error';
			if (my $a = $roster->{'assignments'}{$corr}) {
				my $next = agent_team_assignment_transition($a->{'state'}, $ev);
				if (defined $next) {
					$a->{'state'} = $next; $a->{'updated_at'} = $now;
					$a->{'result_message_id'} = $mid;
					$a->{'result'} = $text if $type eq 'result';
				}
			}
			if ($from && $roster->{'members'}{$from}) {
				$roster->{'members'}{$from}{'status'} = $type eq 'result' ? 'done' : 'lost';
			}
		}
		agent_team_save($common, $roster);
		agent_team_push_message($common, $m);
		return ($m, '');
	});
}

sub agent_team_receive {
	my ($common, $id, $agent, %o) = @_;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return ([], $err) if $err;
		my $mdir = agent_team_messages_dir($common);
		my @out;
		my $since = $o{'since_id'};
		$since = 0 unless defined $since && $since =~ /^\d+$/;
		opendir(my $dh, $mdir) or return (\@out, '');
		my @files = sort grep { /^\d+\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@files) {
			my ($mid) = $name =~ /^(\d+)\.json$/;
			next if $mid + 0 <= $since + 0;
			my $m = agent_team_read_json("$mdir/$name");
			next unless $m && ($m->{'team_id'} // '') eq $id;
			next if defined $agent && length $agent && ($m->{'from'} // '') eq $agent && !$o{'include_sent'};
			if (defined $agent && length $agent) {
				my $to_agents = $m->{'to_agents'};
				my $hit = 0;
				if (ref $to_agents eq 'ARRAY' && @$to_agents) {
					$hit = 1 if grep { $_ eq $agent } @$to_agents;
				} else {
					my $parsed = agent_team_address_parse($m->{'to'});
					my @r = agent_team_recipients($parsed, $roster, $m->{'from'}, $common);
					$hit = 1 if grep { $_ eq $agent } @r;
				}
				next unless $hit;
			}
			push @out, $m;
		}
		@out = sort { ($a->{'time'}//0) <=> ($b->{'time'}//0) || ($a->{'id'}//'') cmp ($b->{'id'}//'') } @out;
		return (\@out, '');
	});
}

sub agent_team_lease_ttl { return 300; }

sub agent_team_scan_mail {
	my ($common, $id, $agent, %o) = @_;
	my $mdir = agent_team_messages_dir($common);
	my $since = $o{'since_id'};
	$since = 0 unless defined $since && $since =~ /^\d+$/;
	my @out;
	opendir(my $dh, $mdir) or return @out;
	my @files = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my $roster;
	for my $name (@files) {
		my ($mid) = $name =~ /^(\d+)\.json$/;
		next if $mid + 0 <= $since + 0;
		# Stat-keyed decode cache above: the wait loop rescans this directory
		# every second, so an unchanged message file is decoded once per
		# process, not once per scan. The hash is read-only here; results
		# below are copies.
		my $m = agent_team_read_cached("$mdir/$name");
		next unless $m && ($m->{'team_id'} // '') eq $id;
		next if defined $agent && length $agent && ($m->{'from'} // '') eq $agent && !$o{'include_sent'};
		if (defined $agent && length $agent) {
			my $to_agents = $m->{'to_agents'};
			my $hit = 0;
			if (ref $to_agents eq 'ARRAY' && @$to_agents) {
				$hit = 1 if grep { $_ eq $agent } @$to_agents;
			} else {
				$roster //= (agent_team_load($common, $id))[0];
				my $parsed = agent_team_address_parse($m->{'to'});
				my @r = agent_team_recipients($parsed, $roster, $m->{'from'}, $common);
				$hit = 1 if grep { $_ eq $agent } @r;
			}
			next unless $hit;
		}
		push @out, { %$m };   # copy: $m is the shared decode-cache entry
	}
	@out = sort { ($a->{'time'}//0) <=> ($b->{'time'}//0) || ($a->{'id'}//'') cmp ($b->{'id'}//'') } @out;
	return @out;
}

sub agent_team_wait_mail {
	my ($common, $id, $agent, $timeout, %o) = @_;
	$timeout = 0 unless defined $timeout && $timeout =~ /^\d+/;
	$timeout = int($timeout);
	my $deadline = time() + $timeout;
	my @found;
	while (1) {
		@found = agent_team_scan_mail($common, $id, $agent, %o);
		last if @found;
		last if time() >= $deadline;
		sleep 1;
	}
	return (\@found, '');
}

# Other rostered agents that joined the team: every member except the waiting
# agent, with a live status (joined/ready/busy/acked/replied); a done or lost
# member no longer counts.
sub agent_team_joined_others {
	my ($roster, $self) = @_;
	my $members = (ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	my @out;
	for my $a (sort keys %$members) {
		next if defined $self && length $self && $a eq $self;
		my $m = $members->{$a};
		next unless ref $m eq 'HASH';
		my $st = lc($m->{'status'} // 'joined');
		next if $st eq 'done' || $st eq 'lost';
		push @out, {
			agent     => $a,
			role      => ($m->{'role'} // 'worker'),
			status    => $st,
			thread    => ($m->{'thread'} // ''),
			host      => ($m->{'host'} // ''),
			last_seen => ($m->{'last_seen'} // 0),
		};
	}
	return \@out;
}

# Poll the roster until at least $want other agents have joined, sleeping
# between reads without the board lock (like agent_team_wait_mail). Returns as
# soon as the count is met or the timeout elapses: ready is true only when the
# count is met, pending is how many more are needed.
sub agent_team_wait_members {
	my ($common, $id, $agent, $want, $timeout) = @_;
	$want = (defined $want && "$want" =~ /^\d+$/) ? int($want) : 0;
	$timeout = (defined $timeout && "$timeout" =~ /^\d+/) ? int($timeout) : 0;
	my $started = time();
	my $deadline = $started + $timeout;
	my ($roster, $err, $others);
	while (1) {
		($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		$others = agent_team_joined_others($roster, $agent);
		last if scalar(@$others) >= $want;
		last if time() >= $deadline;
		sleep 1;
	}
	my $n = scalar(@$others);
	return ({
		team    => $id,
		agent   => $agent,
		leader  => ($roster->{'leader'} // ''),
		want    => $want,
		joined  => $n,
		pending => ($n >= $want ? 0 : $want - $n),
		ready   => ($n >= $want ? JSON::PP::true : JSON::PP::false),
		members => $others,
		waited  => time() - $started,
	}, '');
}

# Extend the active assignment leases an agent holds across every team roster:
# the agent's tool pulse is the same sign of life as an assignment heartbeat, so
# a worker editing or running checks is not reaped as lost while its 300 s lease
# counts down mid-job. Only non-terminal assignments whose worker is this agent
# (or its unscoped runtime base, e.g. mcp:zed vs mcp:zed/<scope>) are renewed; a
# member's last_seen is refreshed too. The roster's own updated_at is left alone
# so the board signature is not churned on every pulse. Takes the board lock;
# callers must not already hold it. Returns { ok, extended, teams }.
sub agent_team_extend_agent_leases {
	my ($common, $agent, %o) = @_;
	$agent = (defined $agent && !ref $agent) ? "$agent" : '';
	$agent =~ s/^\s+|\s+$//g;
	return { ok => 0, reason => 'agent required', extended => 0, teams => [] } unless length $agent;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $tdir = agent_team_teams_dir($common);
	return { ok => 0, reason => 'no board', extended => 0, teams => [] } unless length $tdir && -d $tdir;
	my $af = $agent =~ m{^([^/]+)/} ? $1 : $agent;
	my $amatch = sub {
		my ($w) = @_;
		return 0 unless defined $w && !ref $w && length $w;
		return 1 if $w eq $agent;
		my $wf = $w =~ m{^([^/]+)/} ? $1 : $w;
		return 0 unless $wf eq $af && ($wf =~ m{^mcp:} || $wf eq 'coding-agent');
		return ($w !~ m{/} || $agent !~ m{/}) ? 1 : 0;
	};
	my ($extended, @teams) = (0);
	my $ok = eval {
		agent_team_with_lock($common, sub {
			opendir(my $dh, $tdir) or return;
			my @ids = sort map { /^([A-Za-z0-9_.-]+)\.json$/ ? $1 : () } readdir($dh);
			closedir $dh;
			my $ttl = agent_team_lease_ttl();
			for my $tid (@ids) {
				my ($roster, $err) = agent_team_load($common, $tid);
				next if $err || !ref $roster;
				my $dirty = 0;
				my $hit = 0;
				my $m = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'}{$agent} : undef;
				if (ref $m eq 'HASH') {
					$m->{'last_seen'} = $now;
					$dirty = 1;
				}
				my $as = $roster->{'assignments'};
				if (ref $as eq 'HASH') {
					for my $corr (sort keys %$as) {
						my $a = $as->{$corr};
						next unless ref $a eq 'HASH';
						next unless $amatch->($a->{'worker'});
						my $st = $a->{'state'} // '';
						next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
						# An assignment paused by a loiter keeps its frozen remaining time;
						# the pulse must not reset it to a full lease while the wait runs.
						next if defined $a->{'lease_paused_at'} && defined $a->{'lease_pause_until'}
							&& "$a->{'lease_pause_until'}" =~ /^\d+$/ && $a->{'lease_pause_until'} > $now;
						$a->{'lease_until'} = $now + $ttl;
						$a->{'lease_ttl'} = $ttl unless defined $a->{'lease_ttl'} && "$a->{'lease_ttl'}" =~ /^\d+$/ && $a->{'lease_ttl'} > 0;
						$dirty = 1;
						$hit++;
						$extended++;
					}
				}
				next unless $dirty;
				agent_team_save($common, $roster);
				push @teams, { id => $tid, assignments => $hit, member => (ref $m eq 'HASH' ? 1 : 0) } if $hit || ref $m eq 'HASH';
			}
			1;
		});
	};
	return { ok => 0, reason => "could not extend leases: $@", extended => 0, teams => [] } unless $ok;
	return { ok => 1, extended => $extended, teams => \@teams };
}

# Pause an agent's active assignment leases for a loiter (or any long wait):
# marks each non-terminal assignment the agent holds with lease_paused_at and a
# lease_pause_until ceiling, leaving lease_until frozen at its current value.
# While the pause is live the reaper leaves the assignment alone and the tool
# pulse does not renew it, so the 300 s lease pauses instead of counting down
# and reaping the worker mid-loiter. The ceiling bounds a crashed loiter: once
# lease_pause_until passes, a stale lease is reapable again. Returns
# { ok, paused }.
sub agent_team_lease_pause {
	my ($common, $agent, %o) = @_;
	$agent = (defined $agent && !ref $agent) ? "$agent" : '';
	$agent =~ s/^\s+|\s+$//g;
	return { ok => 0, reason => 'agent required', paused => 0 } unless length $agent;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $secs = (defined $o{'seconds'} && !ref $o{'seconds'} && "$o{'seconds'}" =~ /^\d+$/ && $o{'seconds'} > 0) ? int($o{'seconds'}) : 7200;
	my $tdir = agent_team_teams_dir($common);
	return { ok => 0, reason => 'no board', paused => 0 } unless length $tdir && -d $tdir;
	my $af = $agent =~ m{^([^/]+)/} ? $1 : $agent;
	my $amatch = sub {
		my ($w) = @_;
		return 0 unless defined $w && !ref $w && length $w;
		return 1 if $w eq $agent;
		my $wf = $w =~ m{^([^/]+)/} ? $1 : $w;
		return 0 unless $wf eq $af && ($wf =~ m{^mcp:} || $wf eq 'coding-agent');
		return ($w !~ m{/} || $agent !~ m{/}) ? 1 : 0;
	};
	my $paused = 0;
	my $until = $now + $secs;
	my $ok = eval {
		agent_team_with_lock($common, sub {
			opendir(my $dh, $tdir) or return;
			my @ids = sort map { /^([A-Za-z0-9_.-]+)\.json$/ ? $1 : () } readdir($dh);
			closedir $dh;
			for my $tid (@ids) {
				my ($roster, $err) = agent_team_load($common, $tid);
				next if $err || !ref $roster;
				my $as = $roster->{'assignments'};
				next unless ref $as eq 'HASH';
				my $dirty = 0;
				for my $corr (sort keys %$as) {
					my $a = $as->{$corr};
					next unless ref $a eq 'HASH';
					next unless $amatch->($a->{'worker'});
					my $st = $a->{'state'} // '';
					next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
					if (defined $a->{'lease_paused_at'} && "$a->{'lease_paused_at'}" =~ /^\d+$/
						&& defined $a->{'lease_pause_until'} && "$a->{'lease_pause_until'}" =~ /^\d+$/
						&& $a->{'lease_pause_until'} > $now) {
						if ($a->{'lease_pause_until'} < $until) {
							$a->{'lease_pause_until'} = $until;
							$dirty = 1;
						}
						$paused++;
						next;
					}
					my $lu = (defined $a->{'lease_until'} && !ref $a->{'lease_until'} && "$a->{'lease_until'}" =~ /^\d+(?:\.\d+)?$/) ? 0 + $a->{'lease_until'} : 0;
					next unless $lu > $now;
					$a->{'lease_paused_at'} = $now;
					$a->{'lease_pause_until'} = $until;
					$dirty = 1;
					$paused++;
				}
				agent_team_save($common, $roster) if $dirty;
			}
			1;
		});
	};
	return { ok => 0, reason => "could not pause leases: $@", paused => 0 } unless $ok;
	return { ok => 1, paused => $paused };
}

# Resume the paused assignment leases an agent holds when its loiter ends: each
# paused assignment gets its remaining lease back (lease_until = now + how long
# was left when it was paused) and the pause fields are cleared.
sub agent_team_lease_resume {
	my ($common, $agent, %o) = @_;
	$agent = (defined $agent && !ref $agent) ? "$agent" : '';
	$agent =~ s/^\s+|\s+$//g;
	return { ok => 0, reason => 'agent required', resumed => 0 } unless length $agent;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $tdir = agent_team_teams_dir($common);
	return { ok => 0, reason => 'no board', resumed => 0 } unless length $tdir && -d $tdir;
	my $af = $agent =~ m{^([^/]+)/} ? $1 : $agent;
	my $amatch = sub {
		my ($w) = @_;
		return 0 unless defined $w && !ref $w && length $w;
		return 1 if $w eq $agent;
		my $wf = $w =~ m{^([^/]+)/} ? $1 : $w;
		return 0 unless $wf eq $af && ($wf =~ m{^mcp:} || $wf eq 'coding-agent');
		return ($w !~ m{/} || $agent !~ m{/}) ? 1 : 0;
	};
	my $resumed = 0;
	my $ok = eval {
		agent_team_with_lock($common, sub {
			opendir(my $dh, $tdir) or return;
			my @ids = sort map { /^([A-Za-z0-9_.-]+)\.json$/ ? $1 : () } readdir($dh);
			closedir $dh;
			for my $tid (@ids) {
				my ($roster, $err) = agent_team_load($common, $tid);
				next if $err || !ref $roster;
				my $as = $roster->{'assignments'};
				next unless ref $as eq 'HASH';
				my $dirty = 0;
				for my $corr (sort keys %$as) {
					my $a = $as->{$corr};
					next unless ref $a eq 'HASH';
					next unless $amatch->($a->{'worker'});
					next unless defined $a->{'lease_paused_at'} && "$a->{'lease_paused_at'}" =~ /^\d+$/;
					my $st = $a->{'state'} // '';
					next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
					my $paused_at = int($a->{'lease_paused_at'});
					my $lu = (defined $a->{'lease_until'} && !ref $a->{'lease_until'} && "$a->{'lease_until'}" =~ /^\d+(?:\.\d+)?$/) ? 0 + $a->{'lease_until'} : 0;
					my $rem = $lu > $paused_at ? $lu - $paused_at : 0;
					if ($rem > 0) {
						$a->{'lease_until'} = $now + $rem;
						$a->{'lease_ttl'} = int($rem) unless defined $a->{'lease_ttl'} && "$a->{'lease_ttl'}" =~ /^\d+$/ && $a->{'lease_ttl'} > 0;
					}
					delete @{$a}{qw(lease_paused_at lease_pause_until)};
					$dirty = 1;
					$resumed++;
				}
				agent_team_save($common, $roster) if $dirty;
			}
			1;
		});
	};
	return { ok => 0, reason => "could not resume leases: $@", resumed => 0 } unless $ok;
	return { ok => 1, resumed => $resumed };
}

sub agent_team_heartbeat {
	my ($common, $id, $agent, %o) = @_;
	return (undef, 'agent required') unless defined $agent && length $agent;
	return agent_team_with_lock($common, sub {
		my ($roster, $err) = agent_team_load($common, $id);
		return (undef, $err) if $err;
		my $now = time();
		my $m = $roster->{'members'}{$agent};
		return (undef, "$agent is not in team $id") unless $m;
		$m->{'last_seen'} = $now;
		$m->{'status'} = $o{'status'} if defined $o{'status'} && length $o{'status'};
		my $n = eval { &subs::agent_name_for($common, $agent) } // '';
		$m->{'name'} = $n if defined $n && length $n;
		my $corr = $o{'correlation_id'};
		if ($corr && ref $roster->{'assignments'} eq 'HASH' && (my $a = $roster->{'assignments'}{$corr})) {
			$a->{'lease_until'} = $now + agent_team_lease_ttl();
			$a->{'updated_at'} = $now;
			$a->{'worker'} = $agent unless defined $a->{'worker'} && length $a->{'worker'};
		}
		agent_team_save($common, $roster);
		return ($roster, '');
	});
}

sub agent_team_reap_expired {
	my ($common, %o) = @_;
	my $from = $o{'agent'} // 'reaper';
	return agent_team_with_lock($common, sub {
		my $now = time();
		my $ttl = agent_team_lease_ttl();
		my $tdir = agent_team_teams_dir($common);
		my @ids = $o{'id'} ? ($o{'id'}) : do {
			my @d;
			if (opendir(my $dh, $tdir)) { @d = map { /^([A-Za-z0-9_.-]+)\.json$/ ? $1 : () } readdir($dh); closedir $dh; }
			sort @d;
		};
		my @reaped;
		for my $tid (@ids) {
			my ($roster, $err) = agent_team_load($common, $tid);
			next if $err || !$roster;
			my $as = $roster->{'assignments'};
			next unless ref $as eq 'HASH';
			my $dirty = 0;
			for my $corr (keys %$as) {
				my $a = $as->{$corr};
				next unless ref $a eq 'HASH';
				my $state = $a->{'state'} // '';
				next if $state eq 'replied' || $state eq 'error' || $state eq 'affirmed' || $state eq 'dismissed';
				my $worker = $a->{'worker'};
				next unless defined $worker && length $worker;
				next if defined $a->{'lease_paused_at'} && defined $a->{'lease_pause_until'}
					&& "$a->{'lease_pause_until'}" =~ /^\d+$/ && $a->{'lease_pause_until'} > $now;
				my $expired = 0;
				if ($a->{'lease_until'} && $a->{'lease_until'} =~ /^\d+(?:\.\d+)?$/) {
					next if $a->{'lease_until'} == 0;
					$expired = 1 if $a->{'lease_until'} < $now;
				} else {
					my $base = $a->{'updated_at'} || $a->{'created_at'} || 0;
					$expired = 1 if $base && ($now - $base) > $ttl;
				}
				next unless $expired;

				my $leader = $roster->{'leader'};
				my @to = $leader ? agent_team_recipients({ kind => 'leader' }, $roster, $from) : ();
				@to = ($leader) if !@to && $leader;
				my $mdir = agent_team_messages_dir($common);
				my $mid = agent_team_next_numeric_id($mdir);
				my $text = "worker $worker lost after lease expiry; slice $corr requeued";
				my $note = {
					id => $mid, from => $from, to => 'leader', text => $text,
					priority => 'high', time => $now, team_id => $tid, type => 'error',
					correlation_id => $corr, to_agents => \@to,
					warranty => agent_team_message_warranty($now),
				};
				agent_team_write_json_atomic("$mdir/$mid.json", $note);

				if ($roster->{'members'}{$worker}) {
					$roster->{'members'}{$worker}{'status'} = 'lost';
					$roster->{'members'}{$worker}{'last_seen'} = $now;
				}
				$a->{'last_worker'} = $worker;
				$a->{'worker'} = undef;
				$a->{'state'} = 'queued';
				$a->{'attempts'} = ($a->{'attempts'} || 1) + 1;
				$a->{'lease_until'} = 0;
				delete @{$a}{qw(lease_paused_at lease_pause_until)};
				$a->{'updated_at'} = $now;
				$a->{'reap_count'} = ($a->{'reap_count'} || 0) + 1;
				$a->{'last_notify_id'} = $mid;
				$a->{'last_reaped_at'} = $now;
				$dirty = 1;
				push @reaped, { team => $tid, corr => $corr, worker => $worker, notify_id => $mid };
			}
			agent_team_save($common, $roster) if $dirty;
		}
		return (\@reaped, '');
	});
}

# ---- team-leader survey bank grants ---------------------------------------
#
# A team leader may extend a member's survey budget. The grant is a small
# shared record under <git-common-dir>/agent-claims/survey-grants/ named by the
# target member's agent id; the member's runtime (MCP server or Coding run)
# consumes pending grants on its next call. Only the team's leader may create
# one, and only for a non-leader member of that team.

sub agent_team_survey_grants_dir {
	my ($common) = @_;
	my $dir = agent_team_board_dir($common) . '/survey-grants';
	make_path($dir) unless -d $dir;
	return $dir;
}

# Grants addressed to one agent id, oldest first (consumed and pending).
sub agent_team_survey_grants_for {
	my ($common, $agent) = @_;
	$agent = "$agent" if defined $agent && !ref $agent;
	return [] unless defined $agent && length $agent;
	my $dir = agent_team_survey_grants_dir($common);
	opendir(my $dh, $dir) or return [];
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @out;
	for my $name (@names) {
		my $g = agent_team_read_json("$dir/$name");
		next unless ref $g eq 'HASH';
		next unless defined $g->{'agent'} && !ref $g->{'agent'} && "$g->{'agent'}" eq $agent;
		push @out, $g;
	}
	return \@out;
}

# Create one grant for member. Returns ({ ok => 1, grant => ..., member => ... }, '')
# or (undef, error). The caller (MCP/Coding/CLI) supplies the bounded turns and
# minutes; the same agent id may receive at most max_grants (default 4).
sub agent_team_survey_grant {
	my ($common, %a) = @_;
	my $team = defined $a{'team'} && !ref $a{'team'} ? "$a{'team'}" : '';
	$team =~ s/^\s+|\s+$//g;
	my $from = defined $a{'from'} && !ref $a{'from'} ? "$a{'from'}" : '';
	$from =~ s/^\s+|\s+$//g;
	my $member = defined $a{'member'} && !ref $a{'member'} ? "$a{'member'}" : '';
	$member =~ s/^\s+|\s+$//g;
	return (undef, 'team id required') unless length $team;
	return (undef, 'from required (the team leader)') unless length $from;
	return (undef, 'member required') unless length $member;
	my $turns = defined $a{'turns'} && !ref $a{'turns'} && "$a{'turns'}" =~ /^\d+$/ ? int($a{'turns'}) : 0;
	my $minutes = defined $a{'minutes'} && !ref $a{'minutes'} && "$a{'minutes'}" =~ /^\d+$/ ? int($a{'minutes'}) : 0;
	return (undef, 'turns or minutes must be a positive number') unless $turns > 0 || $minutes > 0;
	$turns = 500 if $turns > 500;
	$minutes = 300 if $minutes > 300;
	my $reason = defined $a{'reason'} && !ref $a{'reason'} ? "$a{'reason'}" : '';
	$reason =~ s/[\r\n\t]+/ /g;
	$reason =~ s/\s+/ /g;
	$reason =~ s/^\s+|\s+$//g;
	$reason = substr($reason, 0, 300);
	my $max = defined $a{'max_grants'} && !ref $a{'max_grants'} && "$a{'max_grants'}" =~ /^\d+$/ ? int($a{'max_grants'}) : 4;
	my ($res, $err) = agent_team_with_lock($common, sub {
		my ($roster, $lerr) = agent_team_load($common, $team);
		return (undef, $lerr) if $lerr;
		my $lead = defined $roster->{'leader'} && !ref $roster->{'leader'} ? "$roster->{'leader'}" : '';
		my $lead_id = $lead;
		if (length $lead && $lead ne $from) {
			my $r = _team_resolve_token($common, $roster, $lead);
			$lead_id = $r if defined $r && length $r;
		}
		return (undef, "team $team: only the team leader can grant a survey extension (leader is "
			. (length $lead ? $lead : 'none') . ')') unless length $lead_id && $lead_id eq $from;
		my $target = _team_resolve_token($common, $roster, $member);
		return (undef, "team $team: no member $member") unless defined $target && length $target;
		return (undef, "team $team: $target is the leader, not a member to extend") if $target eq $lead_id;
		return (undef, "team $team: $target is not a roster member")
			unless ref $roster->{'members'} eq 'HASH' && $roster->{'members'}{$target};
		my $existing = agent_team_survey_grants_for($common, $target);
		my $count = scalar @$existing;
		if ($count >= $max) {
			return (undef, "team member $target already has $count team-leader survey grant(s) (max $max)");
		}
		my $gdir = agent_team_survey_grants_dir($common);
		my $gid = agent_team_next_numeric_id($gdir);
		my $now = time();
		my $rec = {
			id => $gid, team_id => $team, from => $from, agent => $target,
			turns => $turns, minutes => $minutes, reason => $reason,
			time => $now, consumed_at => 0,
		};
		agent_team_write_json_atomic("$gdir/$gid.json", $rec);
		return ({ grant => $rec, member => $target }, '');
	});
	return (undef, $err) if $err;
	my $rec = $res->{'grant'};
	my $target = $res->{'member'};
	my $notice = '';
	my $mid;
	if (!defined $a{'notify'} || $a{'notify'}) {
		my $text = "team $team: your leader granted you an extended survey budget: +$rec->{'turns'} turns and +$rec->{'minutes'} min (grant $rec->{'id'})"
			. (length $rec->{'reason'} ? " - $rec->{'reason'}" : '')
			. '. It applies on your next tool call with your scope and extends your overall thread cap by the same amount.';
		my ($m, $merr) = agent_team_send($common, $team, $from, "team:$team/$target", $text, type => 'note', priority => 'high');
		if ($merr) { $notice = "message not sent: $merr"; }
		elsif (ref $m eq 'HASH') { $mid = $m->{'id'}; $notice = "message $mid"; }
	}
	return ({
		ok => JSON::PP::true, grant => $rec, member => $target,
		(defined $mid ? (message_id => $mid) : ()), notice => $notice,
	}, '');
}

# Atomically mark and return every pending grant addressed to the agent id.
sub agent_team_survey_grant_take {
	my ($common, $agent) = @_;
	$agent = "$agent" if defined $agent && !ref $agent;
	return ([], undef) unless defined $agent && length $agent;
	return agent_team_with_lock($common, sub {
		my $dir = agent_team_survey_grants_dir($common);
		opendir(my $dh, $dir) or return ([], '');
		my @names = sort grep { /^\d+\.json$/ } readdir($dh);
		closedir $dh;
		my @out;
		my $now = time();
		for my $name (@names) {
			my $g = agent_team_read_json("$dir/$name");
			next unless ref $g eq 'HASH';
			next unless defined $g->{'agent'} && !ref $g->{'agent'} && "$g->{'agent'}" eq $agent;
			next if $g->{'consumed_at'} && "$g->{'consumed_at'}" > 0;
			$g->{'consumed_at'} = $now;
			$g->{'consumed_by'} = $agent;
			agent_team_write_json_atomic("$dir/$name", $g);
			push @out, $g;
		}
		return (\@out, '');
	});
}

1;

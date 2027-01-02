#!/usr/bin/perl
package subs;

# Intelligence: the token and spend view. It reads the per-call ledger
# (ai_spend), the long-lived daily rollup (ai_spend_daily), the house's daily
# purse (ai_budget) and the cached provider balances, and shapes them for the
# five panels of the start-menu app. It writes no ledger row; the cadence POST
# in the controller is the only write, and it goes through the existing
# evaluation schedule arranger.
#
# The ledger is newer than some databases: a column or a table may not exist
# yet, so every read is guarded and a missing thing answers zero or an empty
# list rather than taking the window down. The daily rollup is the long-lived
# source for History; older days fall back to the house's daily ai_budget total.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm. Only the eight entry points
# (six panels, the Spread action and the claim board) are named subs; the shared
# helpers are anonymous so the loader map and t/91 stay a one-to-one list of
# things another module can call by name.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::MD5 qw(md5_hex);
use File::Path qw(make_path);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Mojo::JSON qw(decode_json);
use Symbol qw(gensym);
use Time::HiRes ();
use Time::Piece;

# The agent groups the Agents panel draws, and the roles each one owns. A role
# the map does not name lands in Other, so a new assistant is never lost.
my $ROLE_GROUP = {
	chatbot_model           => 'Pen',
	coding_assistant        => 'Coding agent',
	help_assistant          => 'Guide & associates',
	visual_assistant        => 'Guide & associates',
	transcription_assistant => 'Guide & associates',
	text_to_image_assistant => 'Guide & associates',
	image_edit_assistant   => 'Guide & associates',
	text_to_audio_assistant => 'Guide & associates',
	text_to_video_assistant => 'Guide & associates',
	text_to_image           => 'Guide & associates',
	text_to_audio           => 'Guide & associates',
	text_to_video           => 'Guide & associates',
	eval_assistant          => 'Evaluations',
};
my @GROUP_ORDER = ('Pen', 'Coding agent', 'Guide & associates', 'Evaluations', 'Other');

# The provider rows the Providers panel always names, and the label each wears.
my @KNOWN_PROVIDERS = (
	[ 'cloudflare',    'Cloudflare' ],
	[ 'deepseek',      'DeepSeek' ],
	[ 'opencode',      'OpenCode' ],
	[ 'alibaba_subscription', 'Alibaba (subscription)' ],
	[ 'ollama',        'Ollama (local)' ],
	[ 'ollama_remote', 'Ollama (peer)' ],
);
my %KNOWN_PROVIDER_LABEL = map { $_->[0] => $_->[1] } @KNOWN_PROVIDERS;

# How far back each History range reaches, in days. "all" has no fixed span.
my $RANGE_DAYS = { '24h' => 2, '7d' => 7, '30d' => 30, '90d' => 90, '1y' => 365, 'all' => 0 };

# The quiet window the Spread button schedules inside, in UTC hours: 6..10 is
# 2am-6am EDT (1am-5am EST), the small hours the nightly used, now wide enough
# to give every scope a slot of its own.
my $SPREAD_FIRST_HOUR = 6;
my $SPREAD_HOURS = 5;

# A number from a database row, or zero.
my $_num = sub {
	my ($v) = @_;
	return (defined $v && $v =~ /^-?\d+(?:\.\d+)?$/) ? ($v + 0) : 0;
};

# A local day key, 'YYYY-MM-DD', the same clock the ledger keys minutes on.
my $_day_key = sub {
	my ($ms) = @_;
	$ms = &subs::rightNow() unless defined $ms && $ms =~ /^-?\d+$/;
	my $t = localtime($ms / 1000);
	return ref $t ? $t->strftime('%Y-%m-%d') : '';
};

# A local minute key, 'YYYY-MM-DD HH:MM', comparable to ai_spend.minute.
my $_minute_key = sub {
	my ($ms) = @_;
	$ms = &subs::rightNow() unless defined $ms && $ms =~ /^-?\d+$/;
	my $t = localtime($ms / 1000);
	return ref $t ? $t->strftime('%Y-%m-%d %H:%M') : '';
};

# A local clock text for an epoch-millisecond stamp the ledger logged.
my $_time_text = sub {
	my ($ms) = @_;
	return '' unless defined $ms && $ms =~ /^-?\d+$/;
	my $t = localtime($ms / 1000);
	return ref $t ? $t->strftime('%Y-%m-%d %H:%M') : '';
};

# Rows from one query, or an empty list when the table or column is not there.
# Mojo::SQLite answers ->hashes with a Mojo::Collection, which is a blessed
# arrayref rather than a plain ARRAY: a ref test alone would discard every row
# the ledger has. Accept either and hand back a plain list.
my $_rows = sub {
	my ($sql, @bind) = @_;
	my $results = eval { &subs::db_query($sql, @bind) };
	return [] unless $results;
	my $rows = eval { $results->hashes };
	return [] unless defined $rows;
	return [ @{$rows} ] if ref $rows eq 'ARRAY' || (ref $rows && eval { $rows->isa('Mojo::Collection') });
	return [];
};

# One provider row, with its share of the whole and the models it served.
my $_provider_row = sub {
	my ($provider, $label, $entry, $total) = @_;
	$entry = {} unless ref $entry eq 'HASH';
	my $tokens = $_num->($entry->{'tokens'});
	my $share = ($total->{'tokens'} > 0) ? ($tokens / $total->{'tokens'}) * 100 : 0;
	my @models = sort { ($entry->{'models'}->{$b} || 0) <=> ($entry->{'models'}->{$a} || 0) }
		grep { length } keys %{ $entry->{'models'} || {} };
	return {
		provider   => $provider,
		label      => $label,
		tokens_in  => $_num->($entry->{'tokens_in'}),
		tokens_out => $_num->($entry->{'tokens_out'}),
		tokens     => $tokens,
		calls      => $_num->($entry->{'calls'}),
		share      => $share,
		models     => \@models,
	};
};

# A provider id as something a person reads, for one the known list omits.
my $_pretty_provider = sub {
	my ($provider) = @_;
	return 'Unknown' unless defined $provider && length $provider;
	my $text = $provider;
	$text =~ s/_/ /g;
	return join ' ', map { ucfirst } split / /, $text;
};

# The Overview panel: the three token windows, the day's purse, the provider
# split, the loudest agents and evaluations, and the newest calls.
sub intelligence_summary {
	# The window's controller already reads the Agents and Evaluations panels
	# for their own pills; taking them in avoids asking the ledger and Minion a
	# second time for the Overview's short versions. A caller with no panels in
	# hand (a test, another surface) still gets the same answer.
	my ($agents, $evaluations, $recent) = @_;
	my $now = &subs::rightNow();
	my $today_key = $_day_key->($now) . ' 00:00';
	my $key7 = $_minute_key->($now - 7 * 86400000);
	my $key30 = $_minute_key->($now - 30 * 86400000);

	my $row = $_rows->(
		'select '
		. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t_today, '
		. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t_7, '
		. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t_30, '
		. 'sum(case when minute >= ? then calls else 0 end) as c_today, '
		. 'sum(case when minute >= ? then calls else 0 end) as c_7, '
		. 'sum(case when minute >= ? then calls else 0 end) as c_30 '
		. 'from ai_spend',
		$today_key, $key7, $key30, $today_key, $key7, $key30,
	)->[0] || {};

	my %summary = (
		today => { tokens => $_num->($row->{'t_today'}), calls => $_num->($row->{'c_today'}) },
		week  => { tokens => $_num->($row->{'t_7'}),      calls => $_num->($row->{'c_7'}) },
		month => { tokens => $_num->($row->{'t_30'}),     calls => $_num->($row->{'c_30'}) },
	);

	# A database whose ledger is empty (or predates it) still has the house's
	# daily purse. The ledger wins where it has rows; budget fills the silence.
	if (!$summary{'today'}->{'tokens'} && !$summary{'week'}->{'tokens'} && !$summary{'month'}->{'tokens'}) {
		my $day = $_day_key->($now);
		my $weekday = $_day_key->($now - 6 * 86400000);
		my $monthday = $_day_key->($now - 29 * 86400000);
		my $budget_today = $_rows->('select sum(tokens) as tokens from ai_budget where day = ?', $day)->[0] || {};
		my $budget_week  = $_rows->('select sum(tokens) as tokens from ai_budget where day >= ?', $weekday)->[0] || {};
		my $budget_month = $_rows->('select sum(tokens) as tokens from ai_budget where day >= ?', $monthday)->[0] || {};
		$summary{'today'}->{'tokens'} = $_num->($budget_today->{'tokens'});
		$summary{'week'}->{'tokens'}  = $_num->($budget_week->{'tokens'});
		$summary{'month'}->{'tokens'} = $_num->($budget_month->{'tokens'});
	}

	my $spent = eval { &subs::ai_house_budget_spent() } || 0;
	my $cap = eval { &subs::setting_grabber({ app => 'mail', setting => 'error_watch_budget' }) };
	$cap = (defined $cap && $cap =~ /^\d+$/) ? ($cap + 0) : 1000000;
	my $percent = $cap > 0 ? ($spent / $cap) * 100 : 0;

	my $provider_rows = $_rows->(
		'select provider, sum(tokens_in + tokens_out) as tokens, sum(calls) as calls '
		. 'from ai_spend where minute >= ? group by provider order by tokens desc',
		$key30,
	);

	my $groups = (ref $agents eq 'ARRAY') ? $agents : &intelligence_agents();
	my @top_agents = grep { $_->{'tokens'} > 0 } @{$groups};
	@top_agents = @top_agents[0 .. 4] if @top_agents > 5;

	my $evals = (ref $evaluations eq 'ARRAY') ? $evaluations : &intelligence_evaluations();
	my @top_evaluations = sort { ($b->{'tokens_30d'} || 0) <=> ($a->{'tokens_30d'} || 0) }
		grep { ($_->{'tokens_30d'} || 0) > 0 } @{$evals};
	@top_evaluations = @top_evaluations[0 .. 4] if @top_evaluations > 5;

	return {
		%summary,
		calls_today => $summary{'today'}->{'calls'},
		budget      => { spent => $spent, cap => $cap, percent => $percent },
		providers   => [ map { { provider => ($_->{'provider'} // ''), label => ($KNOWN_PROVIDER_LABEL{ $_->{'provider'} // '' } || $_pretty_provider->($_->{'provider'})), tokens => $_num->($_->{'tokens'}), calls => $_num->($_->{'calls'}) } } @{$provider_rows} ],
		top_agents  => [ map { { name => $_->{'name'}, tokens => $_->{'tokens'}, calls => $_->{'calls'} } } @top_agents ],
		top_evaluations => [ map { { scope => $_->{'scope'}, label => $_->{'label'}, tokens => $_->{'tokens_30d'} } } @top_evaluations ],
		recent      => (ref $recent eq 'ARRAY') ? $recent : &intelligence_recent(20),
	};
}

# The Agents panel: one card per agent group, over the last thirty days, from
# the ledger's own role rows. Sessions are active clock-hours and active time
# is active clock-minutes, both summed over the providers that served the role.
sub intelligence_agents {
	my $now = &subs::rightNow();
	my $since = $_minute_key->($now - 30 * 86400000);
	my $rows = $_rows->(
		'select role, provider, '
		. 'sum(tokens_in) as ti, sum(tokens_out) as t_o, sum(calls) as calls, '
		. 'count(distinct minute) as active_minutes, '
		. 'max(minute) as last_used '
		. 'from ai_spend where minute >= ? group by role, provider',
		$since,
	);
	# The ledger's own session arithmetic counts a run of calls with no gap wider
	# than fifteen minutes, not an hour of the clock: a day of two chats an hour
	# apart is two sessions, not eight. Use it for the card's session figure and
	# keep the SQL's distinct minutes as the active-time reading.
	my $sessions = eval { &subs::ai_spend_sessions($since) } || {};
	my $sessions_for = $sessions->{'providers'} || {};

	my %group;
	foreach my $r ( @{$rows} ) {
		my $role = $r->{'role'} // '';
		my $name = $ROLE_GROUP->{$role} || 'Other';
		my $entry = $group{$name} ||= {
			name => $name, tokens_in => 0, tokens_out => 0, calls => 0,
			sessions => 0, active_minutes => 0, active_ms => 0, last_used => '',
			providers => {}, roles => {}, provider_labels => {},
		};
		my $in  = $_num->($r->{'ti'});
		my $out = $_num->($r->{'t_o'});
		$entry->{'tokens_in'}  += $in;
		$entry->{'tokens_out'} += $out;
		$entry->{'calls'}      += $_num->($r->{'calls'});
		$entry->{'active_minutes'} += $_num->($r->{'active_minutes'});
		my $provider = $r->{'provider'} // '';
		my $role_sessions = $sessions_for->{$provider}->{'roles'}->{$role} || {};
		$entry->{'sessions'} += $_num->($role_sessions->{'sessions'});
		$entry->{'active_ms'} += $_num->($role_sessions->{'active_ms'});
		$entry->{'providers'}->{$provider} = ($entry->{'providers'}->{$provider} || 0) + $in + $out;
		$entry->{'provider_labels'}->{$provider} = $KNOWN_PROVIDER_LABEL{$provider} || $_pretty_provider->($provider);
		$entry->{'roles'}->{$role} = ($entry->{'roles'}->{$role} || 0) + $in + $out;
		my $last = $r->{'last_used'} // '';
		$entry->{'last_used'} = $last if $last gt $entry->{'last_used'};
	}

	my @out;
	foreach my $name (@GROUP_ORDER) {
		my $entry = $group{$name} || {
			name => $name, tokens_in => 0, tokens_out => 0, calls => 0,
			sessions => 0, active_minutes => 0, active_ms => 0, last_used => '',
			providers => {}, roles => {}, provider_labels => {},
		};
		$entry->{'tokens'} = $entry->{'tokens_in'} + $entry->{'tokens_out'};
		$entry->{'roles'} = [ map { { role => $_, tokens => $entry->{'roles'}->{$_} } } sort keys %{ $entry->{'roles'} } ];
		push @out, $entry;
	}
	return \@out;
}

# --- the claim board ---------------------------------------------------------
# The Agents pill also shows the shared claim board scripts/agent_claim.pl keeps
# in <git-common-dir>/agent-claims: who is working on what, in which worktree,
# and where two live claims overlap. The script owns the rules (TTL, stale
# worktree, hot paths), so this reads its `list --json` answer rather than
# re-implementing them. The claim files' own digests are the cheap change
# signal: an unchanged board reuses the last answer and only the ages are
# recomputed, so the live poll stays cheap.
my $_CLAIM_DEFAULT_TTL = 12 * 3600;
my $_claim_repo_memo;
my %_claim_cache;

my $_claim_ttl = sub {
	my ($given) = @_;
	return int($given) if defined $given && $given =~ /^\d+$/;
	my $env = $ENV{'JAWNOS_CLAIM_TTL'};
	return int($env) if defined $env && $env =~ /^\d+$/;
	return $_CLAIM_DEFAULT_TTL;
};

# One claim field as a plain, bounded, single-line string: the JSON is written
# by agents and can carry anything, and the board never hands markup to a page.
# Undo mojibake (UTF-8 bytes read as Latin-1/cp1252 and re-encoded, so an
# em dash shows as three Latin-1 characters) for any board text that still
# carries it: a relayed snapshot from an older host, or a file written
# before agent_jobs.pl/agent_claim.pl decoded their argv. The board
# scripts repair on read/write; this keeps the pane correct regardless.
my $_claim_unmojibake = sub {
	my ($t) = @_;
	return $t unless defined $t && $t =~ /[^\x00-\x7F]/;
	my $f = eval { &subs::claim_message_fix_mojibake($t) };
	return defined $f ? $f : $t;
};

my $_claim_text = sub {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $t = "$v";
	$t =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]//g;
	$t =~ s/\s+/ /g;
	$t =~ s/^\s+|\s+$//g;
	$t = substr($t, 0, 4000) if length($t) > 4000;
	return $_claim_unmojibake->($t);
};

# A multi-line field for the job detail drawer: keep paragraph breaks, drop
# control bytes and bound the text so one giant prompt cannot bloat a response.
my $_claim_block = sub {
	my ($v, $max) = @_;
	return '' unless defined $v && !ref $v;
	my $t = "$v";
	$t =~ s/\r\n?/\n/g;
	$t =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]//g;
	$t =~ s/[ \t]+\n/\n/g;
	$t =~ s/^\s+|\s+$//g;
	$t = $_claim_unmojibake->($t);
	$max = 12000 unless defined $max && $max =~ /^\d+$/ && $max > 0;
	$t = substr($t, 0, $max) . "\n..." if length($t) > $max;
	return $t;
};

# A duration in seconds as 1w2d4h30m (the board's ETA chips). Empty for
# zero/absent so templates can test the result.
sub claim_eta_text {
	my ($s) = @_;
	$s = int($s || 0);
	return '' if $s <= 0;
	my $out = '';
	for my $pair ([604800, 'w'], [86400, 'd'], [3600, 'h'], [60, 'm'], [1, 's']) {
		my ($v, $u) = @$pair;
		if ($s >= $v) { $out .= int($s / $v) . $u; $s %= $v; }
	}
	return $out;
}

# The checkout this manager runs from and its shared agent-claims directory.
my $_claim_repo = sub {
	return $_claim_repo_memo if defined $_claim_repo_memo;
	my ($rc, $root) = &subs::land_queue_git('rev-parse', '--show-toplevel');
	$root =~ s/\s+$// if defined $root;
	return undef unless $rc == 0 && defined $root && length $root;
	my ($crc, $common) = &subs::land_queue_git('rev-parse', '--path-format=absolute', '--git-common-dir');
	$common =~ s/\s+$// if defined $common;
	if ($crc != 0 || !defined $common || $common !~ m{^/}) {
		($crc, $common) = &subs::land_queue_git('rev-parse', '--git-common-dir');
		$common =~ s/\s+$// if defined $common;
		$common = abs_path($common) if $crc == 0 && defined $common && length $common && $common !~ m{^/};
	}
	return undef if $crc != 0 || !defined $common || !length $common;
	my $root_abs = abs_path($root) || $root;
	my $common_abs = abs_path($common) || $common;
	return $_claim_repo_memo = {
		root => $root_abs,
		common => $common_abs,
		dir => "$common_abs/agent-claims",
	};
};

# A digest of the claim files, not the directory mtime: refreshing an existing
# claim rewrites its file without moving the directory's mtime.
my $_claim_token = sub {
	my ($dir) = @_;
	opendir(my $dh, $dir) or return 'none';
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @parts;
	for my $name (@names) {
		my @st = stat("$dir/$name");
		next unless @st;
		# size, mtime and inode: a claim rewrite is written to a temp file and
		# renamed, so the inode changes even when the same second and size occur.
		push @parts, $name . ':' . $st[7] . ':' . $st[9] . ':' . $st[1];
	}
	return @parts ? join('|', @parts) : 'none';
};

# A digest of the job files by name, size and mtime: a post, vote, delete or
# edit rewrites a job file, so a cached board must not outlive the change.
my $_jobs_token = sub {
	my ($dir) = @_;
	my $jdir = "$dir/jobs";
	opendir(my $dh, $jdir) or return 'none';
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @parts;
	for my $name (@names) {
		my @st = stat("$jdir/$name");
		next unless @st;
		push @parts, $name . ':' . $st[7] . ':' . $st[9] . ':' . $st[1];
	}
	return join('|', @parts);
};

# Run the board script in the checkout it belongs to. The script is the single
# owner of the TTL, stale and overlap rules; GIT_DIR/GIT_WORK_TREE keep it
# pointed at the right checkout even if this process started elsewhere.
my $_claim_run = sub {
	my ($repo, $ttl) = @_;
	my $script = "$repo->{'root'}/scripts/agent_claim.pl";
	return undef unless -f $script;
	my $err = gensym;
	my ($in, $out);
	my $pid;
	{
		local %ENV = %ENV;
		delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
		$ENV{'GIT_DIR'} = $repo->{'common'};
		$ENV{'GIT_WORK_TREE'} = $repo->{'root'};
		$pid = eval { open3($in, $out, $err, $^X, $script, 'list', '--json', '--verbose', '--ttl', $ttl) };
	}
	return undef unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	my $raw = eval { decode_json($stdout) };
	return (ref $raw eq 'HASH') ? $raw : undef;
};

my $_job_exec = sub {
	my ($repo, @argv) = @_;
	my $script = "$repo->{'root'}/scripts/agent_jobs.pl";
	return (1, '', 'no job script') unless -f $script;
	my $err = gensym;
	my ($in, $out);
	my $pid;
	{
		local %ENV = %ENV;
		delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
		$ENV{'GIT_DIR'} = $repo->{'common'};
		$ENV{'GIT_WORK_TREE'} = $repo->{'root'};
		$pid = eval { open3($in, $out, $err, $^X, $script, @argv) };
	}
	return (1, '', 'could not start agent_jobs.pl') unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
};

my %_job_run_cache;
my $_job_run = sub {
	my ($repo, $dir) = @_;
	$dir = (defined $dir && length $dir) ? $dir
		: ((ref $repo eq 'HASH' && length($repo->{'dir'} // '')) ? $repo->{'dir'} : '');
	# The 950 job files take about a second to parse, and a claim, team or
	# message edit changes the board without touching them: memo the parsed
	# listing against the job files' own token so only a job write pays again.
	my $token = length $dir ? $_jobs_token->($dir) : '';
	if (length $dir) {
		my $hit = $_job_run_cache{$dir};
		if (ref $hit eq 'HASH' && ($hit->{'token'} // '') eq $token
			&& (time - ($hit->{'at'} // 0)) < 300 && ref $hit->{'data'} eq 'HASH') {
			return $hit->{'data'};
		}
	}
	my ($rc, $stdout) = $_job_exec->($repo, 'list', '--all', '--json');
	return undef if $rc != 0 && !length $stdout;
	my $raw = eval { decode_json($stdout) };
	return undef unless ref $raw eq 'HASH';
	$_job_run_cache{$dir} = { token => $token, at => time, data => $raw } if length $dir;
	return $raw;
};

# A digest of the team rosters and the message files: a roster edit (member
# status, assignment state or lease) or a new team message rewrites one of
# them, so a cached board must not outlive the change.
my $_teams_token = sub {
	my ($dir) = @_;
	my @parts;
	my @nst = stat($dir . '/names.json');
	push @parts, 'n:' . (@nst ? $nst[7] . ':' . $nst[9] : 'none');
	my $tdir = $dir . '/teams';
	if (opendir(my $dh, $tdir)) {
		my @names = sort grep { /^[A-Za-z0-9_.-]+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			open(my $fh, '<:raw', $tdir . '/' . $name) or next;
			local $/;
			my $raw = <$fh> // '';
			close $fh;
			push @parts, 't/' . $name . ':' . md5_hex($raw);
		}
	}
	my $mdir = $dir . '/messages';
	if (opendir(my $dh, $mdir)) {
		my @names = sort grep { /^[0-9]+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my @st = stat($mdir . '/' . $name);
			next unless @st;
			push @parts, 'm/' . $name . ':' . $st[7] . ':' . $st[9];
		}
	}
	my $fdir = $dir . '/team-feedback';
	if (opendir(my $dh, $fdir)) {
		my @names = sort grep { /^[0-9]+[.]json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my @st = stat($fdir . '/' . $name);
			next unless @st;
			push @parts, 'f/' . $name . ':' . $st[7] . ':' . $st[9];
		}
	}
	return @parts ? join('|', @parts) : 'none';
};

# The team rosters plus the messages each team owns, grouped for the board's
# Teams view. The roster files are the owner of the team state (agent_teams.pl
# and AgentTeams.pm); the board only reads them.
# Agent names (names.json) by agent id for the board's team and peasantry
# shapes: a name set after a worker joined is shown without rewriting the
# roster or pool file.
my $_agent_names_run = sub {
	my ($dir) = @_;
	return {} unless defined $dir && length $dir;
	open(my $fh, '<:raw', $dir . '/names.json') or return {};
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $d = eval { decode_json($raw) };
	return {} unless ref $d eq 'HASH';
	my %by_agent;
	for my $k (keys %$d) {
		my $r = $d->{$k};
		next unless ref $r eq 'HASH';
		my $a = $r->{'agent'};
		my $n = $r->{'name'};
		next unless defined $a && !ref $a && length "$a" && defined $n && !ref $n && length "$n";
		$by_agent{"$a"} = "$n";
	}
	return \%by_agent;
};

# A digest of the peasantry pool files: a parked, reserved or returned worker
# rewrites its pool record, so the cached board must refresh too.
my $_peasants_token = sub {
	my ($dir) = @_;
	my @parts;
	my @nst = stat($dir . '/names.json');
	push @parts, 'n:' . (@nst ? $nst[7] . ':' . $nst[9] : 'none');
	my $pdir = $dir . '/peasants';
	if (opendir(my $dh, $pdir)) {
		my @names = sort grep { /\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my @st = stat($pdir . '/' . $name);
			next unless @st;
			push @parts, 'p/' . $name . ':' . $st[7] . ':' . $st[9];
		}
	}
	return @parts ? join('|', @parts) : 'none';
};

# The peasantry pool records for the merged Teams view (Peasantry.pm owns the
# store and the lease rules; the board only reads them).
my $_peasants_run = sub {
	my ($dir) = @_;
	return [] unless defined $dir && length $dir;
	my $pdir = $dir . '/peasants';
	opendir(my $dh, $pdir) or return [];
	my @names = sort grep { /\.json$/ } readdir($dh);
	closedir $dh;
	my $nmap = $_agent_names_run->($dir);
	my @rows;
	for my $name (@names) {
		open(my $fh, '<:raw', $pdir . '/' . $name) or next;
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $p = eval { decode_json($raw) };
		next unless ref $p eq 'HASH' && defined $p->{'agent'} && !ref $p->{'agent'} && length $p->{'agent'};
		if ((!defined $p->{'name'} || !length "$p->{'name'}") && defined $nmap->{ "$p->{'agent'}" }) {
			$p->{'name'} = $nmap->{ "$p->{'agent'}" };
		}
		push @rows, $p;
	}
	return \@rows;
};

# A message file decoded, kept by its stat signature (subsecond mtime, size,
# inode): the board rebuild and the personal-message poll read one note per
# new or changed file instead of decoding the whole ~1.3k-note store (~2 s of
# JSON::PP) on every change. Bounded so a long-lived worker cannot grow it
# without limit.
my %_msg_file_cache;
my $_file_sig = sub {
	my ($path) = @_;
	my @st = Time::HiRes::stat($path);
	return @st ? sprintf('%.6f:%d:%d', $st[9], $st[7], $st[1]) : 'none';
};
my $_msg_file_read = sub {
	my ($path) = @_;
	my @st = Time::HiRes::stat($path);
	return undef unless @st;
	my $sig = sprintf('%.6f:%d:%d', $st[9], $st[7], $st[1]);
	my $hit = $_msg_file_cache{$path};
	return $hit->{'m'} if ref $hit eq 'HASH' && ($hit->{'sig'} // '') eq $sig;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $m = eval { decode_json($raw) };
	if (ref $m ne 'HASH') { delete $_msg_file_cache{$path}; return undef; }
	%_msg_file_cache = () if keys %_msg_file_cache > 3000;
	$_msg_file_cache{$path} = { sig => $sig, m => $m };
	return $m;
};

sub intelligence_team_rows {
	my ($dir) = @_;
	return [] unless defined $dir && length $dir;
	my $tdir = $dir . '/teams';
	opendir(my $dh, $tdir) or return [];
	my @names = sort grep { /^[A-Za-z0-9_.-]+[.]json$/ } readdir($dh);
	closedir $dh;
	my $nmap = $_agent_names_run->($dir);
	my %teams;
	my @ids;
	for my $name (@names) {
		open(my $fh, '<:raw', $tdir . '/' . $name) or next;
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $t = eval { decode_json($raw) };
		next unless ref $t eq 'HASH';
		my $id = (defined $t->{'id'} && !ref $t->{'id'}) ? $t->{'id'} : '';
		if (!length $id) { $id = $name; $id =~ s{[.]json$}{}; }
		next unless length $id;
		$t->{'id'} = $id;
		$t->{'messages'} = [];
		if (ref $t->{'members'} eq 'HASH') {
			for my $a (keys %{ $t->{'members'} }) {
				my $m = $t->{'members'}{$a};
				next unless ref $m eq 'HASH';
				if ((!defined $m->{'name'} || !length "$m->{'name'}") && defined $nmap->{"$a"}) {
					$m->{'name'} = $nmap->{"$a"};
				}
			}
		}
		$teams{$id} = $t;
		push @ids, $id;
	}
	my $mdir = $dir . '/messages';
	if (@ids && opendir(my $mdh, $mdir)) {
		my @mnames = sort grep { /^[0-9]+[.]json$/ } readdir($mdh);
		closedir $mdh;
		# Each team keeps only its newest 60 messages (trimmed below), so walk
		# the notes newest-first and stop once every team is full: a board
		# rebuild no longer decodes the whole message store per change, and a
		# note already seen is served from $_msg_file_read by its stat sig.
		my %have = map { $_ => 0 } @ids;
		my $left = scalar @ids;
		my $want = 60;
		for my $name (reverse @mnames) {
			last unless $left;
			my $m = $_msg_file_read->("$mdir/$name") or next;
			my $tid = (defined $m->{'team_id'} && !ref $m->{'team_id'}) ? $m->{'team_id'} : '';
			next unless length $tid && $teams{$tid};
			next if $have{$tid} >= $want;
			push @{ $teams{$tid}->{'messages'} }, $m;
			$have{$tid}++;
			$left-- if $have{$tid} >= $want;
		}
		for my $id (@ids) {
			my $msgs = $teams{$id}->{'messages'};
			@{ $msgs } = reverse @$msgs;
		}
	}
	for my $id (@ids) {
		my $msgs = $teams{$id}->{'messages'};
		@{ $msgs } = @{$msgs}[ -60 .. -1 ] if @$msgs > 60;
	}
	return [ map { $teams{$_} } @ids ];
};

# Team-system feedback records for the Teams panel (AgentTeamsFeedback.pm owns
# the store; the board only reads them, newest first, capped for the payload).
my $_team_feedback_run = sub {
	my ($dir) = @_;
	return [] unless defined $dir && length $dir;
	my $fdir = $dir . '/team-feedback';
	opendir(my $dh, $fdir) or return [];
	my @names = sort grep { /^[0-9]+[.]json$/ } readdir($dh);
	closedir $dh;
	my @rows;
	for my $name (@names) {
		open(my $fh, '<:raw', $fdir . '/' . $name) or next;
		local $/;
		my $raw = <$fh> // '';
		close $fh;
		my $r = eval { decode_json($raw) };
		next unless ref $r eq 'HASH';
		push @rows, $r;
	}
	@rows = sort {
		int($b->{'created_at'} || 0) <=> int($a->{'created_at'} || 0)
			|| (($b->{'id'} // '') cmp ($a->{'id'} // ''))
	} @rows;
	@rows = @rows[0 .. 79] if @rows > 80;
	return \@rows;
};

# --- the claim board's remote copy ------------------------------------------
# A machine without the checkout (a laptop or phone) shows the board the machine
# with the claim files relayed to it. The snapshot lives in this machine's own
# ~/.president, never a synced row, so one machine's board cannot overwrite
# another machine's checkout.
my $_claim_remote_path = sub {
	my ($path) = @_;
	return $path if defined $path && length $path;
	return &subs::home('~/.president/intelligence_claim_board.json');
};

my %_claim_remote_read_cache;
my $_claim_remote_read = sub {
	my ($path) = @_;
	$path = $_claim_remote_path->($path);
	my @st = stat($path);
	unless (@st) { delete $_claim_remote_read_cache{$path}; return undef; }
	my $token = join(':', @st[1, 7, 9]);
	my $hit = $_claim_remote_read_cache{$path};
	return $hit->{'data'} if ref $hit eq 'HASH' && ($hit->{'token'} // '') eq $token;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $data = eval { decode_json($raw) };
	$data = (ref $data eq 'HASH' && ref $data->{'board'} eq 'HASH') ? $data : undef;
	$_claim_remote_read_cache{$path} = { token => $token, data => $data };
	return $data;
};

my $_claim_remote_write = sub {
	my ($board, $source, $path) = @_;
	return 0 unless ref $board eq 'HASH';
	$path = $_claim_remote_path->($path);
	my ($dir) = $path =~ m{^(.*)/[^/]+$};
	eval { make_path($dir) } if defined $dir && length $dir && !-d $dir;
	my $data = {
		board => $board,
		source => (defined $source ? $_claim_text->($source) : ''),
		at => int(time),
	};
	my $json = eval { JSON::PP->new->utf8->canonical->encode($data) };
	return 0 unless defined $json;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh $json;
	close($fh) or do { unlink $tmp; return 0 };
	return rename($tmp, $path) ? 1 : 0;
};

# Shape one board answer for the chart. Ages and percentages are recomputed
# from the claim's own timestamps against the current clock, so the cached
# board still reads correctly between changes.
my $_claim_view = sub {
	my ($raw, $now, $ttl, $nmap) = @_;
	$nmap = {} unless ref $nmap eq 'HASH';
	$raw = {} unless ref $raw eq 'HASH';
	$ttl = (defined $raw->{'ttl'} && $raw->{'ttl'} =~ /^\d+$/) ? int($raw->{'ttl'}) : $ttl;
	my @all;
	my %seen;
	for my $list ( $raw->{'claims'}, $raw->{'stale'} ) {
		next unless ref $list eq 'ARRAY';
		for my $c ( @{$list} ) {
			next unless ref $c eq 'HASH';
			my $id = $_claim_text->($c->{'id'});
			next if length $id && $seen{$id}++;
			push @all, $c;
		}
	}
	my (@active, @stale);
	for my $c ( @all ) {
		my $updated = int($c->{'updated'} // $c->{'started'} // 0);
		my $started = int($c->{'started'} // $updated);
		my $age = $now - $updated;
		$age = 0 if $age < 0;
		my $worktree = $_claim_text->($c->{'worktree'});
		my $gone = (length $worktree && !-d $worktree) ? 1 : 0;
		my $old = ($ttl > 0 && $age >= $ttl) ? 1 : 0;
		my $given = length($_claim_text->($c->{'stale_reason'})) ? 1 : 0;
		# A legacy claim (no pulse, no lease_ttl) has no lease: do not invent a
		# working lease or show 0 left for one that never leased. Only a claim that
		# carries a pulse or an explicit lease_tll is judged (or displayed) as a lease.
		my $has_lease = (exists $c->{'pulse'} || exists $c->{'lease_ttl'}) ? 1 : 0;
		my $phase = $_claim_text->($c->{'phase'});
		$phase = 'working' unless length $phase && $phase =~ /^(?:working|landing|blocked|review)$/;
		my $lease = $has_lease
			? ((defined $c->{'lease_ttl'} && $c->{'lease_ttl'} =~ /^\d+$/ && $c->{'lease_ttl'} > 0)
				? int($c->{'lease_ttl'}) : 3600)
			: undef;
		my $pulse = (defined $c->{'pulse'} && $c->{'pulse'} =~ /^\d+$/) ? int($c->{'pulse'}) : $updated;
		my $pulse_age = $now - $pulse;
		$pulse_age = 0 if $pulse_age < 0;
		my $lease_old = $has_lease && $lease > 0 && $pulse_age >= $lease;
		my $is_stale = ($old || $gone || $given || $lease_old) ? 1 : 0;
		my $pct = $ttl > 0 ? ($age / $ttl) * 100 : 100;
		$pct = 100 if $pct > 100;
		$pct = 0 if $pct < 0;
		my $lease_pct = ($has_lease && $lease > 0) ? ($pulse_age / $lease) * 100 : undef;
		$lease_pct = 100 if defined $lease_pct && $lease_pct > 100;
		$lease_pct = 0 if defined $lease_pct && $lease_pct < 0;
		my $row = {
			id => $_claim_text->($c->{'id'}),
			agent => $_claim_text->($c->{'agent'}),
			name => do {
				# Show the agent's chosen human name (names.json) rather than
				# its mcp:zed/<uuid> or coding-agent/<uuid> id when the claim
				# itself carries no name.
				my $given = $_claim_text->($c->{'name'});
				my $agent_id = $_claim_text->($c->{'agent'});
				(!length $given && length $agent_id && defined $nmap->{$agent_id})
					? $_claim_text->($nmap->{$agent_id}) : $given;
			},
			job_id => $_claim_text->($c->{'job_id'}),
			task => $_claim_text->($c->{'task'}),
			goal => $_claim_text->($c->{'goal'}),
			next => $_claim_text->($c->{'next'}),
			note => $_claim_text->($c->{'note'}),
			paths => ref $c->{'paths'} eq 'ARRAY'
				? [ map { $_claim_text->($_) } grep { defined && !ref } @{$c->{'paths'}} ] : [],
			areas => ref $c->{'areas'} eq 'ARRAY'
				? [ map { $_claim_text->($_) } grep { defined && !ref } @{$c->{'areas'}} ] : [],
			branch => $_claim_text->($c->{'branch'}),
			worktree => $worktree,
			started => $started,
			updated => $updated,
			age => int($age),
			ttl => $ttl,
			percent => sprintf('%.1f', $pct),
			remaining => ($age >= $ttl ? 0 : int($ttl - $age)),
			phase => $has_lease ? $phase : '',
			pulse => $has_lease ? $pulse : '',
			pulse_age => $has_lease ? int($pulse_age) : '',
			lease_ttl => $has_lease ? $lease : '',
			lease_percent => defined $lease_pct ? sprintf('%.1f', $lease_pct) : '',
			lease_remaining => ($has_lease ? ($pulse_age >= $lease ? 0 : int($lease - $pulse_age)) : ''),
			ticket => $_claim_text->($c->{'ticket'}),
			stale => $is_stale,
			stale_kind => ($gone ? 'worktree_gone' : ($lease_old ? 'pulse' : (($old || $given) ? 'ttl' : ''))),
		};
		if ($is_stale) { push @stale, $row } else { push @active, $row }
	}
	@active = sort { ($b->{'updated'} <=> $a->{'updated'}) || ($a->{'id'} cmp $b->{'id'}) } @active;
	@stale = sort { ($b->{'updated'} <=> $a->{'updated'}) || ($a->{'id'} cmp $b->{'id'}) } @stale;
	my %by_id = map { ($_->{'id'} => $_) } (@active, @stale);
	my @overlaps;
	for my $o ( @{ (ref $raw->{'overlaps'} eq 'ARRAY') ? $raw->{'overlaps'} : [] } ) {
		next unless ref $o eq 'HASH';
		my $kind = ($o->{'kind'} // '');
		$kind = 'hot' unless $kind =~ /^(?:hard|hot|shared|doc|area)$/;
		my $a = $_claim_text->($o->{'a'});
		my $b = $_claim_text->($o->{'b'});
		my $ra = $by_id{$a} || {};
		my $rb = $by_id{$b} || {};
		push @overlaps, {
			kind => $kind,
			a => $a, b => $b,
			a_agent => $ra->{'agent'} // '', a_agent_name => $ra->{'name'} // '', a_task => $ra->{'task'} // '',
			b_agent => $rb->{'agent'} // '', b_agent_name => $rb->{'name'} // '', b_task => $rb->{'task'} // '',
			paths => ref $o->{'paths'} eq 'ARRAY'
				? [ map { $_claim_text->($_) } grep { defined && !ref } @{$o->{'paths'}} ] : [],
			tasks => ref $o->{'tasks'} eq 'ARRAY'
				? [ map { $_claim_text->($_) } grep { defined && !ref } @{$o->{'tasks'}} ] : [],
		};
	}
	my @worktrees;
	for my $w ( @{ (ref $raw->{'worktrees'} eq 'ARRAY') ? $raw->{'worktrees'} : [] } ) {
		next unless ref $w eq 'HASH';
		push @worktrees, {
			path => $_claim_text->($w->{'path'}),
			branch => $_claim_text->($w->{'branch'}),
			primary => ($w->{'primary'} ? 1 : 0),
			claim => $_claim_text->($w->{'claim'}),
			agent => $_claim_text->($w->{'agent'}),
			name => $_claim_text->($w->{'name'}),
			task => $_claim_text->($w->{'task'}),
		};
	}
	my @jobs;
	for my $j ( @{ (ref $raw->{'jobs'} eq 'ARRAY') ? $raw->{'jobs'} : [] } ) {
		next unless ref $j eq 'HASH';
		my @labels = grep { defined && !ref } @{ (ref $j->{'labels'} eq 'ARRAY') ? $j->{'labels'} : [] };
		my @verify = grep { defined && !ref } @{ (ref $j->{'verify'} eq 'ARRAY') ? $j->{'verify'} : [] };
		my @depends = grep { defined && !ref } @{ (ref $j->{'depends_on'} eq 'ARRAY') ? $j->{'depends_on'} : [] };
		my $status = $_claim_text->($j->{'status'});
		$status = 'open' unless length $status;
		my $order = (defined $j->{'order'} && $j->{'order'} =~ /^-?\d+$/) ? int($j->{'order'}) : undef;
		push @jobs, {
			id => $_claim_text->($j->{'id'}),
			title => $_claim_text->($j->{'title'}),
			status => $status,
			labels => [ map { $_claim_text->($_) } @labels ],
			parent_id => $_claim_text->($j->{'parent_id'}),
			claim_id => $_claim_text->($j->{'claim_id'}),
			claimed_by => $_claim_text->($j->{'claimed_by'}),
			completed_by => $_claim_text->($j->{'completed_by'}),
				created_by => $_claim_text->($j->{'created_by'}),
				task => $_claim_text->($j->{'task'}),
			vote => $_claim_text->($j->{'vote'}),
			body => substr($_claim_text->($j->{'body'}), 0, 800),
			paths => [ map { $_claim_text->($_) } grep { defined && !ref } @{ (ref $j->{'paths'} eq 'ARRAY') ? $j->{'paths'} : [] } ],
			acceptance => substr($_claim_text->($j->{'acceptance'}), 0, 400),
			verify => [ map { $_claim_text->($_) } @verify ],
			source_ref => $_claim_text->($j->{'source_ref'}),
			(defined $order ? (order => $order) : ()),
			depends_on => [ map { $_claim_text->($_) } @depends ],
			generated_by => $_claim_text->($j->{'generated_by'}),
			source_hash => $_claim_text->($j->{'source_hash'}),
			thread => $_claim_text->($j->{'thread'}),
			host => $_claim_text->($j->{'host'}),
			has_prompt => (length($j->{'prompt'} // '') ? 1 : 0),
			created_at => int($j->{'created_at'} || 0),
			claimed_at => int($j->{'claimed_at'} || 0),
			completed_at => int($j->{'completed_at'} || 0),
			updated_at => int($j->{'updated_at'} || 0),
			thread_started_at => int($j->{'thread_started_at'} || 0),

			estimate_s => (defined $j->{'estimate_s'} && $j->{'estimate_s'} =~ /^\d+$/ ? int($j->{'estimate_s'}) : 0),
			actual_s => (defined $j->{'actual_s'} && $j->{'actual_s'} =~ /^\d+$/ ? int($j->{'actual_s'}) : 0),
			eta_suggested_s => (defined $j->{'eta_suggested_s'} && $j->{'eta_suggested_s'} =~ /^\d+$/ ? int($j->{'eta_suggested_s'}) : 0),
			eta_remaining_s => (defined $j->{'eta_remaining_s'} && $j->{'eta_remaining_s'} =~ /^\d+$/ ? int($j->{'eta_remaining_s'}) : 0),
			eta_factor => (defined $j->{'eta_factor'} && $j->{'eta_factor'} =~ /^\d+(?:\.\d+)?$/ ? 0 + $j->{'eta_factor'} : 0),
			eta_factor_samples => (defined $j->{'eta_factor_samples'} && $j->{'eta_factor_samples'} =~ /^\d+$/ ? int($j->{'eta_factor_samples'}) : 0),
		};
	}
	# Roll the full job tree up before the done tail is trimmed for display, so a
	# project's progress (and the board total) counts every slice, not only the
	# newest 40 done jobs. Each job carries its own subtree rollup.
	my %job_by_id = map { ($_->{'id'} => $_) } grep { length($_->{'id'} // '') } @jobs;
	my %job_kids;
	for my $j (@jobs) {
		my $p = $j->{'parent_id'} // '';
		push @{ $job_kids{$p} }, $j if length $p && $job_by_id{$p};
	}
	my (%job_roll, %job_visiting);
	my $job_rollup;
	$job_rollup = sub {
		my ($j) = @_;
		my $id = $j->{'id'} // '';
		return @{ $job_roll{$id} } if length($id) && $job_roll{$id};
		return (0, 0, 0, 0) if length($id) && $job_visiting{$id};
		$job_visiting{$id} = 1 if length $id;
		my ($d, $a, $o, $t) = (0, 0, 0, 0);
		for my $k ( @{ $job_kids{$id} || [] } ) {
			my ($kd, $ka, $ko, $kt) = $job_rollup->($k);
			$d += $kd; $a += $ka; $o += $ko; $t += $kt;
		}
		my $st = lc($j->{'status'} // 'open');
		$d++ if $st eq 'done';
		$a++ if $st ne 'done' && $st ne 'open';
		$o++ if $st eq 'open';
		$t++;
		delete $job_visiting{$id} if length $id;
		$job_roll{$id} = [ $d, $a, $o, $t ] if length $id;
		return ($d, $a, $o, $t);
	};
	my ($job_all_done, $job_all_active, $job_all_open, $job_all_total) = (0, 0, 0, 0);
	for my $j (@jobs) {
		my ($d, $a, $o, $t) = $job_rollup->($j);
		$j->{'progress'} = {
			done => $d, active => $a, open => $o, total => $t,
			pct => ($t > 0 ? int($d * 100 / $t + 0.5) : 0),
		};
		my $st = lc($j->{'status'} // 'open');
		$job_all_done++ if $st eq 'done';
		$job_all_active++ if $st ne 'done' && $st ne 'open';
		$job_all_open++ if $st eq 'open';
		$job_all_total++;
	}
	my $job_progress = {
		done => $job_all_done, active => $job_all_active, open => $job_all_open, total => $job_all_total,
		pct => ($job_all_total > 0 ? int($job_all_done * 100 / $job_all_total + 0.5) : 0),
	};
	# The whiteboard shows every active job and the newest completed ones; an
	# unbounded done history would bloat the live board's payload and signature.
	my @active_jobs = grep { ($_->{'status'} // 'open') ne 'done' } @jobs;
	my @done_jobs   = reverse
		grep { ($_->{'status'} // '') eq 'done' } @jobs;
	@done_jobs = @done_jobs[0 .. 39] if @done_jobs > 40;
	@jobs = (@active_jobs, @done_jobs);
	my @teams;
	my %team_leaders;
	for my $t ( @{ (ref $raw->{'teams'} eq 'ARRAY') ? $raw->{'teams'} : [] } ) {
		next unless ref $t eq 'HASH';
		my $tid = $_claim_text->($t->{'id'});
		next unless length $tid;
		my $tlead = $_claim_text->($t->{'leader'});
		$team_leaders{$tlead} = 1 if length $tlead;
		my @members;
		my $mem = (ref $t->{'members'} eq 'HASH') ? $t->{'members'} : {};
		for my $agent ( sort keys %$mem ) {
			my $m = $mem->{$agent};
			next unless ref $m eq 'HASH';
			my $magent = $_claim_text->($m->{'agent'} // $agent);
			$team_leaders{$magent} = 1 if length $magent && (($_claim_text->($m->{'role'}) // '') eq 'leader');
			push @members, {
				agent => $magent,
				name => $_claim_text->($m->{'name'}),
				role => $_claim_text->($m->{'role'}),
				status => $_claim_text->($m->{'status'}),
				thread => $_claim_text->($m->{'thread'}),
				host => $_claim_text->($m->{'host'}),
				character => $_claim_text->($m->{'character'}),
				model => $_claim_text->($m->{'model'}),
				model_reason => $_claim_text->($m->{'model_reason'}),
				model_source => $_claim_text->($m->{'model_source'}),
				last_seen => int($m->{'last_seen'} || 0),
			};
		}
		my @assigns;
		my $as = (ref $t->{'assignments'} eq 'HASH') ? $t->{'assignments'} : {};
		for my $corr ( sort keys %$as ) {
			my $a = $as->{$corr};
			next unless ref $a eq 'HASH';
			push @assigns, {
				corr => $_claim_text->($corr),
				state => $_claim_text->($a->{'state'}),
				job => $_claim_text->($a->{'job'}),
				worker => $_claim_text->($a->{'worker'} // $a->{'last_worker'}),
				attempts => int($a->{'attempts'} || 0),
				lease_until => int($a->{'lease_until'} || 0),
				result_message_id => $_claim_text->($a->{'result_message_id'}),
			};
		}
		my @mailbox;
		for my $m ( @{ (ref $t->{'messages'} eq 'ARRAY') ? $t->{'messages'} : [] } ) {
			next unless ref $m eq 'HASH';
			push @mailbox, {
				id => $_claim_text->($m->{'id'}),
				from => $_claim_text->($m->{'from'}),
				to => $_claim_text->($m->{'to'}),
				type => $_claim_text->($m->{'type'}),
				priority => $_claim_text->($m->{'priority'}),
				correlation_id => $_claim_text->($m->{'correlation_id'}),
				to_agents => [ map { $_claim_text->($_) } grep { defined && !ref } @{ (ref $m->{'to_agents'} eq 'ARRAY') ? $m->{'to_agents'} : [] } ],
				text => substr($_claim_text->($m->{'text'}), 0, 400),
				created_at => int($m->{'time'} || $m->{'created_at'} || 0),
			};
		}
		my @queue;
		for my $qe ( @{ (ref $t->{'queue'} eq 'ARRAY') ? $t->{'queue'} : [] } ) {
			next unless ref $qe eq 'HASH' && length($qe->{'job'} // '');
			push @queue, {
				job => $_claim_text->($qe->{'job'}),
				state => $_claim_text->($qe->{'state'} // 'queued'),
				thread => $_claim_text->($qe->{'thread'}),
				added_at => int($qe->{'added_at'} || 0),
			};
		}
		push @teams, {
			id => $tid,
			leader => $_claim_text->($t->{'leader'}),
			root_job => $_claim_text->($t->{'root_job'}),
			task => $_claim_text->($t->{'task'}),
			system_prompt => $_claim_block->($t->{'system_prompt'}, 4000),
			epoch => int($t->{'epoch'} || 0),
			created_at => int($t->{'created_at'} || 0),
			updated_at => int($t->{'updated_at'} || 0),
			members => \@members,
			assignments => \@assigns,
			queue => \@queue,
			play => (ref $t->{'play'} eq 'HASH' ? {
				active => ($t->{'play'}{'active'} ? 1 : 0),
				concurrency => int($t->{'play'}{'concurrency'} || 0),
				until => int($t->{'play'}{'until'} || 0),
				started_at => int($t->{'play'}{'started_at'} || 0),
			} : {}),
			mailbox => \@mailbox,
		};
	}
	@teams = sort { ($b->{'updated_at'} <=> $a->{'updated_at'}) || ($a->{'id'} cmp $b->{'id'}) } @teams;
	my @peasants;
	for my $p ( @{ (ref $raw->{'peasants'} eq 'ARRAY') ? $raw->{'peasants'} : [] } ) {
		next unless ref $p eq 'HASH';
		my $agent = $_claim_text->($p->{'agent'});
		next unless length $agent;
		next if $team_leaders{$agent};
		push @peasants, {
			agent => $agent,
			name => $_claim_text->($p->{'name'}),
			thread => $_claim_text->($p->{'thread'}),
			host => $_claim_text->($p->{'host'}),
			character => $_claim_text->($p->{'character'}),
			model => $_claim_text->($p->{'model'}),
			model_reason => $_claim_text->($p->{'model_reason'}),
			status => $_claim_text->($p->{'status'} // 'idle'),
			team_id => $_claim_text->($p->{'team_id'}),
			parked_at => int($p->{'parked_at'} || 0),
			lease_ttl => int($p->{'lease_ttl'} || 0),
			lease_until => int($p->{'lease_until'} || 0),
			last_seen => int($p->{'last_seen'} || 0),
			updated_at => int($p->{'updated_at'} || 0),
			note => $_claim_text->($p->{'note'}),
			caps => [ map { $_claim_text->($_) } grep { defined && !ref } @{ (ref $p->{'caps'} eq 'ARRAY') ? $p->{'caps'} : [] } ],
		};
	}
	@peasants = sort { ($a->{'status'} cmp $b->{'status'}) || ($a->{'agent'} cmp $b->{'agent'}) } @peasants;
	my @team_feedback;
	for my $f ( @{ (ref $raw->{'team_feedback'} eq 'ARRAY') ? $raw->{'team_feedback'} : [] } ) {
		next unless ref $f eq 'HASH';
		push @team_feedback, {
			id => $_claim_text->($f->{'id'}),
			team => $_claim_text->($f->{'team'}),
			from => $_claim_text->($f->{'from'}),
			role => $_claim_text->($f->{'role'}),
			kind => $_claim_text->($f->{'kind'} // 'suggestion'),
			status => $_claim_text->($f->{'status'} // 'open'),
			job => $_claim_text->($f->{'job'}),
			status_at => int($f->{'status_at'} || 0),
			status_by => $_claim_text->($f->{'status_by'}),
			root_job => $_claim_text->($f->{'root_job'}),
			text => substr($_claim_text->($f->{'text'}), 0, 400),
			created_at => int($f->{'created_at'} || 0),
		};
	}
	my %fb_rank = ( open => 0, addressed => 1, dismissed => 2 );
	@team_feedback = sort {
		($fb_rank{ lc($a->{'status'} // 'open') } // 0) <=> ($fb_rank{ lc($b->{'status'} // 'open') } // 0)
			|| ($b->{'created_at'} || 0) <=> ($a->{'created_at'} || 0)
			|| (($b->{'id'} // '') cmp ($a->{'id'} // ''))
	} @team_feedback;
	my $unclaimed = scalar grep { !length ($_->{'claim'} // '') } @worktrees;
	my $hard = scalar grep { $_->{'kind'} eq 'hard' } @overlaps;
	my $strip = sub {
		my ($row) = @_;
		my %f = %{$row};
		delete @f{qw(age percent remaining lease_percent lease_remaining pulse_age)};
		return \%f;
	};
	my $eta_calibration = { samples => 0, factor => 0, by_label => {} };
	if (ref $raw->{'eta_calibration'} eq 'HASH') {
		my $c = $raw->{'eta_calibration'};
		my %by_label;
		my $src = ref $c->{'by_label'} eq 'HASH' ? $c->{'by_label'} : {};
		for my $k (keys %{$src}) {
			next unless ref $src->{$k} eq 'HASH';
			$by_label{$k} = {
				samples => (defined $src->{$k}{'samples'} && $src->{$k}{'samples'} =~ /^\d+$/ ? int($src->{$k}{'samples'}) : 0),
				factor => (defined $src->{$k}{'factor'} && $src->{$k}{'factor'} =~ /^\d+(?:\.\d+)?$/ ? 0 + $src->{$k}{'factor'} : 0),
			};
		}
		$eta_calibration = {
			samples => (defined $c->{'samples'} && $c->{'samples'} =~ /^\d+$/ ? int($c->{'samples'}) : 0),
			factor => (defined $c->{'factor'} && $c->{'factor'} =~ /^\d+(?:\.\d+)?$/ ? 0 + $c->{'factor'} : 0),
			by_label => \%by_label,
		};
	}
	my @person_messages;
	for my $pm ( @{ (ref $raw->{'person_messages'} eq 'ARRAY') ? $raw->{'person_messages'} : [] } ) {
		next unless ref $pm eq 'HASH';
		push @person_messages, {
			id => $_claim_text->($pm->{'id'}),
			from => $_claim_text->($pm->{'from'}),
			from_name => $_claim_text->($pm->{'from_name'}),
			to => $_claim_text->($pm->{'to'}),
			text => substr($_claim_text->($pm->{'text'}), 0, 4000),
			priority => $_claim_text->($pm->{'priority'}),
			type => $_claim_text->($pm->{'type'}),
			time => int($pm->{'time'} || 0),
			team_id => $_claim_text->($pm->{'team_id'}),
			outgoing => ($pm->{'outgoing'} ? 1 : 0),
		};
	}
	my $person_unread = (defined $raw->{'person_unread'} && $raw->{'person_unread'} =~ /^\d+$/) ? int($raw->{'person_unread'}) : 0;
	my $person_name = $_claim_text->($raw->{'person_name'});
	# utf8(1): the board text is Unicode; md5_hex dies on a character
	# string carrying wide characters, which made the whole board
	# unreadable the moment a claim or job carried an em dash.
	my $signature = md5_hex(JSON::PP->new->utf8->canonical->encode({
		ttl => $ttl,
		active => [ map { $strip->($_) } @active ],
		stale => [ map { $strip->($_) } @stale ],
		overlaps => \@overlaps,
		worktrees => \@worktrees,
		jobs => \@jobs,
		job_progress => $job_progress,
		eta_calibration => $eta_calibration,
		teams => \@teams,
		peasants => \@peasants,
		team_feedback => \@team_feedback,
		person_messages => \@person_messages,
		person_unread => $person_unread,
		person_name => $person_name,
	}));
	my $ok = (exists $raw->{'ok'} && !$raw->{'ok'}) ? 0 : 1;
	return {
		ok => $ok,
		($raw->{'error'} ? (error => $_claim_text->($raw->{'error'})) : ()),
		now => $now,
		ttl => $ttl,
		active => \@active,
		stale => \@stale,
		overlaps => \@overlaps,
		worktrees => \@worktrees,
		jobs => \@jobs,
		job_progress => $job_progress,
		eta_calibration => $eta_calibration,
		teams => \@teams,
		peasants => \@peasants,
		team_feedback => \@team_feedback,
		person_messages => \@person_messages,
		person_unread => $person_unread,
		person_name => $person_name,
		counts => {
			active => scalar @active, stale => scalar @stale,
			overlaps => scalar @overlaps, hard => $hard,
			hot => scalar(@overlaps) - $hard,
			worktrees => scalar @worktrees, unclaimed => $unclaimed,
			teams => scalar @teams, peasants => scalar @peasants,
			team_feedback => scalar @team_feedback,
		},
		signature => $signature,
	};
};

# The machine the coding agent is pointed at, when it is a peer rather than
# this machine. The laptop's coding picker defaults to the nightly coding box
# (agent_host_default), or a saved conversation host; either way the claim
# board lives where the coding work runs.
my $_claim_coding_host = sub {
	my $me = eval { &subs::signatorial_designer() } || '';
	my @cands;
	my $default = eval { &subs::agent_host_default() };
	push @cands, $default if defined $default && !ref $default && length $default;
	for my $conv (qw(coding ide_agent)) {
		my $h = eval { &subs::agent_host_for($conv) };
		push @cands, $h if defined $h && !ref $h && length $h;
	}
	my %seen;
	for my $host ( @cands ) {
		$host = $_claim_text->($host);
		next unless length $host;
		next if lc($host) eq 'local';
		next if length $me && $host eq $me;
		next if $seen{$host}++;
		return $host;
	}
	return '';
};

# A machine without the claim checkout (a laptop) shows the board relayed from
# the coding host, but the job files live on that host. Find whether this
# checkout owns the claim files, and when it does not name the host that does so
# job-scoped claim actions can be relayed there instead of failing on an empty
# local jobs directory.
my $_claim_local_board = sub {
	my ($repo) = @_;
	return 0 unless ref $repo eq 'HASH' && length($repo->{'dir'} // '');
	my $dir = $repo->{'dir'};
	for my $d ( $dir, "$dir/jobs" ) {
		opendir(my $dh, $d) or next;
		my $found = 0;
		while (my $e = readdir $dh) {
			next if $e eq '.' || $e eq '..';
			next if $d eq $dir && $e !~ /\.json$/;
			$found = 1;
			last;
		}
		closedir $dh;
		return 1 if $found;
	}
	return 0;
};

# The host that holds the claim job files when this machine's checkout has none.
# claim_host is a test seam; production reads the coding host the board is drawn
# from, so an action always lands on the machine that owns the job board.
sub intelligence_claim_remote_host {
	my (%opts) = @_;
	my $forced = (defined $opts{'claim_host'} && !ref $opts{'claim_host'}) ? "$opts{'claim_host'}" : '';
	$forced =~ s/^\s+|\s+$//g;
	return $forced if length $forced;
	my $repo = (ref $opts{'repo'} eq 'HASH') ? $opts{'repo'} : $_claim_repo->();
	return '' unless $repo;
	my $me = eval { &subs::agent_host_sig() } || '';
	my $opts_host = (defined $opts{'host'} && !ref $opts{'host'} && length $opts{'host'}) ? $opts{'host'} : '';
	# A remote coding host owns the job files even when this checkout has
	# local claim files of its own: the board the panes draw (and therefore
	# every job action from them) follows the machine the coding work runs
	# on, e.g. dev for a laptop. Only with no remote coding host does a
	# local board keep its actions local.
	for my $h (($_claim_coding_host->()), $opts_host) {
		$h = $_claim_text->($h);
		next unless length $h;
		next if lc($h) eq 'local';
		next if length $me && $h eq $me;
		return $h;
	}
	return '';
}

# Relay one job-scoped claim operation to the host that owns the claim files.
# claim_forward is a test seam. A transport error becomes the normal { ok => 0,
# error => ... } answer so the pane names the reason.
my $_claim_relay = sub {
	my ($host, $op, $params, $opts) = @_;
	$params = {} unless ref $params eq 'HASH';
	$opts = {} unless ref $opts eq 'HASH';
	my %form = %{$params};
	$form{'op'} = $op;
	my $reply = ref $opts->{'claim_forward'} eq 'CODE'
		? $opts->{'claim_forward'}->($host, 'post', '/manager/agent/host/claims', \%form)
		: eval { &subs::agent_host_forward($host, 'post', '/manager/agent/host/claims', \%form) };
	return $reply if ref $reply eq 'HASH' && !($reply->{'error'} // '');
	my $err = (ref $reply eq 'HASH' && $reply->{'error'}) ? $reply->{'error'} : 'the claim board host did not answer';
	return { ok => 0, error => $err };
};

# Fetch the board from the coding host over the signed host rail. A short memo
# keeps a 2s page poll from dialling the peer every two seconds while still
# following a change promptly; a failed call is remembered a little longer so
# a sleeping host cannot stall the page.
my $_claim_source_cache;
my $_claim_source_fetch = sub {
	my ($host, $path) = @_;
	return undef unless defined $host && length $host;
	my $now = time;
	my $cache = $_claim_source_cache;
	if ($cache && ($cache->{'host'} // '') eq $host) {
		my $ttl = ref $cache->{'board'} eq 'HASH' ? 2 : 5;
		return $cache->{'board'} if $now - ($cache->{'at'} // 0) < $ttl;
	}
	my $reply = eval {
		# The source board build (700+ job files) routinely takes several
		# seconds; a 4s request cap made a laptop/phone gateway time out
		# and fall back to its empty local board. Allow the build time.
		&subs::agent_host_forward($host, 'get', '/manager/intelligence/claims_source', {}, {
			connect_timeout => 5, inactivity_timeout => 15, request_timeout => 30,
		})
	};
	my $board = (ref $reply eq 'HASH' && !($reply->{'error'} // '') && ref $reply->{'board'} eq 'HASH')
		? $reply->{'board'} : undef;
	$_claim_source_cache = { host => $host, at => $now, board => $board };
	if (ref $board eq 'HASH') {
		my $exist = $_claim_remote_read->($path);
		my $old_sig = ($exist && ref $exist->{'board'} eq 'HASH') ? ($exist->{'board'}->{'signature'} // '') : '';
		$_claim_remote_write->($board, $host, $path) if ($board->{'signature'} // '') ne $old_sig;
	}
	return $board;
};

# A relayed board is fresh while the watcher keeps pushing it; a long-silent
# snapshot falls back to dialling the host so a missed push cannot pin the page
# to an old board.
my $_claim_cache_fresh = sub {
	my ($cached) = @_;
	return 0 unless ref $cached eq 'HASH';
	my $b = $cached->{'board'};
	return 0 unless ref $b eq 'HASH' && ($b->{'ok'} // 1);
	my $at = $cached->{'at'};
	return 0 unless defined $at && !ref $at && $at =~ /^\d+(?:\.\d+)?$/ && $at > 0;
	return (time - int($at + 0)) <= 120 ? 1 : 0;
};

# Prefer the board of the coding host the panes are pointed at: when the
# coding agent runs on another machine (a laptop whose coding box is dev),
# that machine owns the claim files, so its board wins even when this
# checkout happens to hold local claims of its own. (The old rule returned
# the local board whenever it had any active/stale claim, which pinned a
# laptop with a stale local claim file to a board that never changed.)
# With no remote coding host, prefer the local checkout, then the last
# relayed board. prefer_cache asks for the last relayed board first so a
# pane's first paint does not wait on the coding host; its own 3s poll
# still brings the live board.
my $_claim_live = sub {
	my ($local, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $path = $opts->{'remote_path'};
	return $local unless ref $local eq 'HASH';
	my $local_has = ($local->{'ok'}
		&& ((ref $local->{'active'} eq 'ARRAY' && @{ $local->{'active'} })
			|| (ref $local->{'stale'} eq 'ARRAY' && @{ $local->{'stale'} }))) ? 1 : 0;
	my $host = defined $opts->{'host'} ? $_claim_text->($opts->{'host'}) : $_claim_coding_host->();
	if (length $host) {
		if ($opts->{'prefer_cache'}) {
			my $cached = $_claim_remote_read->($path);
			if ($_claim_cache_fresh->($cached)) {
				my $cboard = $cached->{'board'};
				return { %{$cboard}, remote => 1, source => ($cached->{'source'} // '') };
			}
		}
		my $fetched = ref $opts->{'fetch'} eq 'CODE'
			? $opts->{'fetch'}->($host)
			: $_claim_source_fetch->($host, $path);
		return { %{$fetched}, remote => 1, source => $host } if ref $fetched eq 'HASH';
	}
	else {
		return $local if $local_has;
		if ($opts->{'prefer_cache'}) {
			my $cached = $_claim_remote_read->($path);
			if ($_claim_cache_fresh->($cached)) {
				my $cboard = $cached->{'board'};
				return { %{$cboard}, remote => 1, source => ($cached->{'source'} // '') };
			}
		}
	}
	my $remote = $_claim_remote_read->($path);
	my $board = $remote ? $remote->{'board'} : undef;
	return $local unless ref $board eq 'HASH';
	my $remote_has = ((ref $board->{'active'} eq 'ARRAY' && @{ $board->{'active'} })
		|| (ref $board->{'stale'} eq 'ARRAY' && @{ $board->{'stale'} })) ? 1 : 0;
	return { %{$board}, remote => 1, source => ($remote->{'source'} // '') }
		if $remote_has || !$local->{'ok'};
	return $local;
};

# Read one job and its slice tree for the IDE Roadmap detail drawer. The job
# script owns the tree walk; this shapes the answer and keeps every field a
# plain value. Jobs stay in the shared common dir, so this is read-only.
sub intelligence_claim_job {
	my ($id, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		return $_claim_relay->($host, 'job', { id => $id }, \%opts) if length $host;
	}
	my $repo = $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my ($rc, $out, $err) = $_job_exec->($repo, 'tree', '--id', $id, '--depth', '6', '--json');
	my $ans = eval { decode_json($out) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'}) {
		$err =~ s/\s+$// if defined $err;
		return { ok => 0, error => (length($err // '') ? $err : (length($out // '') ? $out : 'could not read the job')) };
	}
	my $shape;
	$shape = sub {
		my ($n) = @_;
		return undef unless ref $n eq 'HASH';
		my @labels = grep { defined && !ref } @{ (ref $n->{'labels'} eq 'ARRAY') ? $n->{'labels'} : [] };
		my @paths = grep { defined && !ref } @{ (ref $n->{'paths'} eq 'ARRAY') ? $n->{'paths'} : [] };
		my @verify = grep { defined && !ref } @{ (ref $n->{'verify'} eq 'ARRAY') ? $n->{'verify'} : [] };
		my @depends = grep { defined && !ref } @{ (ref $n->{'depends_on'} eq 'ARRAY') ? $n->{'depends_on'} : [] };
		my $status = $_claim_text->($n->{'status'});
		$status = 'open' unless length $status;
		my $order = (defined $n->{'order'} && $n->{'order'} =~ /^-?\d+$/) ? int($n->{'order'}) : undef;
		my $started = (defined $n->{'thread_started_at'} && $n->{'thread_started_at'} =~ /^\d+$/) ? int($n->{'thread_started_at'}) : undef;
		my @children = map { $shape->($_) } grep { ref $_ eq 'HASH' } @{ (ref $n->{'children'} eq 'ARRAY') ? $n->{'children'} : [] };
		return {
			id => $_claim_text->($n->{'id'}),
			title => $_claim_text->($n->{'title'}),
			status => $status,
			labels => [ map { $_claim_text->($_) } @labels ],
			body => $_claim_block->($n->{'body'}, 4000),
			paths => [ map { $_claim_text->($_) } @paths ],
			parent_id => $_claim_text->($n->{'parent_id'}),
			claim_id => $_claim_text->($n->{'claim_id'}),
			claimed_by => $_claim_text->($n->{'claimed_by'}),
			created_by => $_claim_text->($n->{'created_by'}),
			completed_by => $_claim_text->($n->{'completed_by'}),
			vote => $_claim_text->($n->{'vote'}),
			task => $_claim_text->($n->{'task'}),
			acceptance => $_claim_block->($n->{'acceptance'}, 2000),
			verify => [ map { $_claim_text->($_) } @verify ],
			source_ref => $_claim_text->($n->{'source_ref'}),
			(defined $order ? (order => $order) : ()),
			depends_on => [ map { $_claim_text->($_) } @depends ],
			generated_by => $_claim_text->($n->{'generated_by'}),
			source_hash => $_claim_text->($n->{'source_hash'}),
			prompt => $_claim_block->($n->{'prompt'}, 16000),
			thread => $_claim_text->($n->{'thread'}),
			host => $_claim_text->($n->{'host'}),
			(defined $started ? (thread_started_at => $started) : ()),
			estimate_s => (defined $n->{'estimate_s'} && $n->{'estimate_s'} =~ /^\d+$/ ? int($n->{'estimate_s'}) : 0),
			actual_s => (defined $n->{'actual_s'} && $n->{'actual_s'} =~ /^\d+$/ ? int($n->{'actual_s'}) : 0),
			eta_suggested_s => (defined $n->{'eta_suggested_s'} && $n->{'eta_suggested_s'} =~ /^\d+$/ ? int($n->{'eta_suggested_s'}) : 0),
			eta_remaining_s => (defined $n->{'eta_remaining_s'} && $n->{'eta_remaining_s'} =~ /^\d+$/ ? int($n->{'eta_remaining_s'}) : 0),
			eta_factor => (defined $n->{'eta_factor'} && $n->{'eta_factor'} =~ /^\d+(?:\.\d+)?$/ ? 0 + $n->{'eta_factor'} : 0),
			eta_factor_samples => (defined $n->{'eta_factor_samples'} && $n->{'eta_factor_samples'} =~ /^\d+$/ ? int($n->{'eta_factor_samples'}) : 0),
			children => \@children,
		};
	};
	my @ancestors;
	for my $a ( @{ (ref $ans->{'ancestors'} eq 'ARRAY') ? $ans->{'ancestors'} : [] } ) {
		next unless ref $a eq 'HASH';
		push @ancestors, {
			id => $_claim_text->($a->{'id'}),
			title => $_claim_text->($a->{'title'}),
			status => $_claim_text->($a->{'status'}),
			parent_id => $_claim_text->($a->{'parent_id'}),
		};
	}
	my $job = $shape->($ans->{'job'});
	return { ok => 0, error => 'The job could not be read.' } unless $job;
	return { ok => 1, id => $id, job => $job, ancestors => \@ancestors, depth => ($ans->{'depth'} // 0) };
}

# A slug for a model-proposed slice key or a document heading anchor.
my $_claim_slug = sub {
	my ($s) = @_;
	$s = '' unless defined $s && !ref $s;
	$s = lc "$s";
	$s =~ s/[^a-z0-9]+/-/g;
	$s =~ s/^-+|-+$//g;
	return $s;
};

# One heading section from a roadmap document, by its anchor or heading slug.
# Pure: the caller reads the file. An empty or unmatched anchor returns a
# bounded copy of the whole document so a job with no section still has context.
sub intelligence_claim_doc_section {
	my ($raw, $anchor) = @_;
	$raw = '' unless defined $raw && !ref $raw;
	$anchor = '' unless defined $anchor && !ref $anchor;
	my $max = 8000;
	my $bounded = sub {
		my ($t) = @_;
		$t = substr($t, 0, $max) . "\n..." if length($t) > $max;
		return $t;
	};
	$anchor =~ s/^#+//;
	my $want = $_claim_slug->($anchor);
	return $bounded->($raw) unless length $want;
	my @lines = split /\r?\n/, $raw;
	my @heads;
	for my $i (0 .. $#lines) {
		if ($lines[$i] =~ /^(#{1,6})\s+(.+?)\s*$/) {
			push @heads, [ $i, length($1), $2 ];
		}
	}
	for my $h (@heads) {
		my $slug = $_claim_slug->($h->[2]);
		next unless $slug eq $want || index($slug, "$want-") == 0;
		my $end = scalar @lines;
		for my $h2 (@heads) {
			next if $h2->[0] <= $h->[0];
			if ($h2->[1] <= $h->[1]) { $end = $h2->[0]; last; }
		}
		return $bounded->(join("\n", @lines[ $h->[0] .. $end - 1 ]));
	}
	return $bounded->($raw);
}

# Validate a model's proposed slice list into the small shape the board stores.
# Never executes model output; unknown fields are dropped and paths must stay
# repo-relative and free of parent-directory parts.
sub intelligence_claim_slices_validate {
	my ($raw, %opts) = @_;
	my $max = (defined $opts{'max'} && $opts{'max'} =~ /^\d+$/ && $opts{'max'} > 0) ? int($opts{'max'}) : 6;
	$max = 12 if $max > 12;
	my $list;
	if (ref $raw eq 'ARRAY') { $list = $raw; }
	elsif (ref $raw eq 'HASH' && ref $raw->{'slices'} eq 'ARRAY') { $list = $raw->{'slices'}; }
	else { return { ok => 0, error => 'the model answer was not a JSON slice list' }; }
	return { ok => 0, error => 'the model proposed no slices' } unless @$list;
	$list = [ @$list[0 .. ($max - 1)] ] if @$list > $max;
	my (@out, %used_key, %by_key);
	for my $i (0 .. $#$list) {
		my $s = $list->[$i];
		return { ok => 0, error => 'a proposed slice was not an object' } unless ref $s eq 'HASH';
		my $title = $_claim_text->($s->{'title'});
		$title = substr($title, 0, 160);
		return { ok => 0, error => 'a proposed slice has no title' } unless length $title;
		my $key = $_claim_slug->($s->{'key'});
		$key = $_claim_slug->($title) unless length $key;
		my $base = $key;
		my $n = 2;
		while ($used_key{$key}++) { $key = "$base-" . $n++; }
		my $goal = $_claim_block->($s->{'goal'} // $s->{'body'}, 2000);
		my (@paths, %seen_path);
		for my $p (@{ (ref $s->{'paths'} eq 'ARRAY') ? $s->{'paths'} : [] }) {
			next unless defined $p && !ref $p;
			my $x = "$p";
			$x =~ s/^\s+|\s+$//g;
			$x =~ s{^\./}{};
			$x =~ s{/+$}{};
			next unless length $x;
			return { ok => 0, error => "unsafe path in proposed slice: $x" }
				if $x =~ m{^/} || $x =~ m{(?:^|/)\.\.(?:/|$)};
			$x = substr($x, 0, 200);
			next if $seen_path{$x}++;
			push @paths, $x;
			last if @paths >= 20;
		}
		my $acc = $_claim_block->($s->{'acceptance'}, 1000);
		my (@verify, %seen_verify);
		for my $v (@{ (ref $s->{'verify'} eq 'ARRAY') ? $s->{'verify'} : [] }) {
			next unless defined $v && !ref $v;
			my $x = $_claim_text->($v);
			$x = substr($x, 0, 300);
			next unless length $x && !$seen_verify{$x}++;
			push @verify, $x;
			last if @verify >= 10;
		}
		my (@deps, %seen_dep);
		for my $d (@{ (ref $s->{'depends_on'} eq 'ARRAY') ? $s->{'depends_on'} : [] }) {
			next unless defined $d && !ref $d;
			my $dk = $_claim_slug->($d);
			next unless length $dk && !$seen_dep{$dk}++;
			push @deps, $dk;
			last if @deps >= 10;
		}
		my $order = (defined $s->{'order'} && $s->{'order'} =~ /^-?\d+$/) ? int($s->{'order'}) : $i;
		my $slice = {
			key => $key, title => $title, goal => $goal,
			paths => \@paths, acceptance => $acc,
			verify => \@verify, depends_on => \@deps, order => $order,
		};
		push @out, $slice;
		$by_key{$key} = $slice;
	}
	for my $s (@out) {
		my @keep = grep { $_ ne $s->{'key'} && exists $by_key{$_} } @{ $s->{'depends_on'} || [] };
		$s->{'depends_on'} = \@keep;
	}
	return { ok => 1, slices => \@out, max => $max };
}

# Parse a model reply into the validated slice list. Accepts a fenced JSON block
# or a bare object/array and returns an error instead of guessing.
sub intelligence_claim_slices_parse {
	my ($text, %opts) = @_;
	$text = '' unless defined $text && !ref $text;
	my $try = sub {
		my ($str) = @_;
		my $d = eval { decode_json($str) };
		return $@ ? undef : $d;
	};
	my $data;
	if ($text =~ /```(?:json)?\s*(.*?)```/s) { $data = $try->($1); }
	if (!defined $data) { my $d = $try->($text); $data = $d if defined $d; }
	if (!defined $data) {
		my $bi = index($text, '{');
		my $ai = index($text, '[');
		if ($bi >= 0 && ($ai < 0 || $bi < $ai)) {
			my $end = rindex($text, '}');
			$data = $try->(substr($text, $bi, $end - $bi + 1)) if $end > $bi;
		}
		elsif ($ai >= 0) {
			my $end = rindex($text, ']');
			$data = $try->(substr($text, $ai, $end - $ai + 1)) if $end > $ai;
		}
	}
	return { ok => 0, error => 'the model answer was not valid JSON' } unless defined $data;
	return &intelligence_claim_slices_validate($data, %opts);
}

# Build the bounded decomposition prompt: job facts, roadmap path, existing
# children (so the model does not repeat them) and the source document section.
sub intelligence_claim_decompose_prompt {
	my ($job, $ancestors, $children, $section, %opts) = @_;
	$job = {} unless ref $job eq 'HASH';
	$ancestors = [] unless ref $ancestors eq 'ARRAY';
	$children = [] unless ref $children eq 'ARRAY';
	my $max = (defined $opts{'max'} && $opts{'max'} =~ /^\d+$/ && $opts{'max'} > 0) ? int($opts{'max'}) : 6;
	$max = 10 if $max > 10;
	my $system = 'You decompose roadmap work into small coding-agent slices for the JawnOS repository. Reply with strict JSON only, no prose or code fences. Do not include commands to execute; paths, checks and dependencies are data.';
	my @out;
	push @out, 'Roadmap job: ' . ($job->{'id'} // '') . ' - ' . ($job->{'title'} // '');
	my $job_body = $_claim_block->($job->{'body'}, 2000);
	push @out, "Body:\n$job_body" if length $job_body;
	my $acc = $_claim_block->($job->{'acceptance'}, 800);
	push @out, "Done when: $acc" if length $acc;
	my @paths = grep { defined && !ref } @{ (ref $job->{'paths'} eq 'ARRAY') ? $job->{'paths'} : [] };
	push @out, 'Paths: ' . join(', ', @paths) if @paths;
	push @out, 'Source: ' . ($job->{'source_ref'} // '') if length($job->{'source_ref'} // '');
	my @anc = grep { ref $_ eq 'HASH' } @{$ancestors};
	push @out, 'Roadmap path: ' . join(' > ', map { $_->{'title'} // '' } @anc) if @anc;
	my @kids = grep { ref $_ eq 'HASH' } @{$children};
	if (@kids) {
		my @lines = map { '- [' . ($_->{'status'} // 'open') . '] ' . ($_->{'id'} // '') . ' ' . ($_->{'title'} // '') } @kids[0 .. ($#kids > 19 ? 19 : $#kids)];
		push @out, "Existing children (do not duplicate):\n" . join("\n", @lines);
	}
	my $sec = $_claim_block->($section, 6000);
	push @out, "Source section:\n$sec" if length $sec;
	push @out, <<"INSTR";
Propose at most $max child slices. Return only JSON of this shape:
{"slices":[{"key":"short-slug","title":"...","goal":"what and why","paths":["repo/relative/path"],"acceptance":"done when...","verify":["command"],"depends_on":["other-key"]}]}
Rules: propose only open work not already landed and not one of the existing children; keep each slice independently landable and small; paths must be repo-relative; depends_on may only name keys in this list; omit a field if it does not apply.
INSTR
	return { system => $system, user => join("\n\n", @out), max => $max };
}

# Ask the coding-assistant role for child slices and return a preview only. The
# person accepts the preview through intelligence_claim_slices_post; this never
# writes the job board. model_call and detail are test seams.
sub intelligence_claim_job_decompose {
	my ($id, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	my $detail = ref $opts{'detail'} eq 'HASH' ? $opts{'detail'} : &intelligence_claim_job($id);
	return { ok => 0, error => ($detail->{'error'} // 'could not read the job') }
		unless ref $detail eq 'HASH' && $detail->{'ok'};
	my $job = (ref $detail->{'job'} eq 'HASH') ? $detail->{'job'} : {};
	my $children = (ref $job->{'children'} eq 'ARRAY') ? $job->{'children'} : [];
	my $section = '';
	if (defined $opts{'section'} && !ref $opts{'section'}) {
		$section = "$opts{'section'}";
	}
	else {
		my $ref = $job->{'source_ref'} // '';
		my ($doc, $anchor) = $ref =~ /^([^#]+)(?:#(.*))?$/;
		$doc = '' unless defined $doc;
		my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
		if (length($doc) && $repo && $doc =~ /\.md$/ && $doc !~ m{^/} && $doc !~ m{(?:^|/)\.\.(?:/|$)}) {
			my $path = "$repo->{'root'}/$doc";
			if (-f $path && open(my $fh, '<:encoding(UTF-8)', $path)) {
				local $/;
				my $txt = <$fh> // '';
				close $fh;
				$section = &intelligence_claim_doc_section($txt, ($anchor // ''));
			}
		}
	}
	my $prompt = &intelligence_claim_decompose_prompt($job, ($detail->{'ancestors'} || []), $children, $section, max => $opts{'max'});
	my $thinking = eval { &subs::ai_role_thinking_effective('coding_assistant') } || 'low';
	my $messages = [
		{ role => 'system', content => $prompt->{'system'} },
		{ role => 'user', content => $prompt->{'user'} },
	];
	my ($text, $err) = ('', '');
	if (ref $opts{'model_call'} eq 'CODE') {
		my $r = eval { $opts{'model_call'}->($messages, 'coding_assistant', $thinking, $prompt) };
		if ($@) { $err = "$@"; }
		elsif (ref $r eq 'HASH') { $text = $r->{'text'} // ''; $err = $r->{'error'} // ''; }
		else { $text = defined $r ? "$r" : ''; }
	}
	else {
		eval {
			($text, $err) = &subs::ai_chat_role('coding_assistant', $messages, $thinking);
			1;
		} or do { $err = "$@" unless length $err; };
	}
	$err =~ s/\s+$//g if defined $err;
	if (!length($text // '')) {
		$err = 'the decomposition model returned nothing' unless length($err // '');
		return { ok => 0, id => $id, error => $err };
	}
	my $parsed = &intelligence_claim_slices_parse($text, max => $prompt->{'max'});
	return { ok => 0, id => $id, error => ($parsed->{'error'} // 'the model answer could not be read') }
		unless $parsed->{'ok'};
	return {
		ok => 1, id => $id,
		job => { id => ($job->{'id'} // $id), title => ($job->{'title'} // '') },
		slices => $parsed->{'slices'}, max => $parsed->{'max'},
	};
}

# Post approved slices as children of a job. Idempotent by task slug or title,
# resolves depends_on keys to posted ids and keeps one script writer.
sub intelligence_claim_slices_post {
	my ($id, $raw, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	my $valid = &intelligence_claim_slices_validate($raw, max => $opts{'max'});
	return { ok => 0, error => ($valid->{'error'} // 'the slices could not be read') } unless $valid->{'ok'};
	my $slices = $valid->{'slices'};
	my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my ($trc, $tout, $terr) = $_job_exec->($repo, 'tree', '--id', $id, '--depth', '1', '--json');
	my $tans = eval { decode_json($tout) };
	if ($trc != 0 || ref $tans ne 'HASH' || !$tans->{'ok'} || ref $tans->{'job'} ne 'HASH') {
		$terr =~ s/\s+$// if defined $terr;
		return { ok => 0, error => (length($terr // '') ? $terr : (length($tout // '') ? $tout : 'could not read the parent job')) };
	}
	my $parent = $tans->{'job'};
	my $ptask = $parent->{'task'} // ('roadmap-' . $id);
	$ptask =~ s/[^A-Za-z0-9_.-]+/-/g;
	$ptask =~ s/^-+|-+$//g;
	$ptask = 'roadmap-' . $id unless length $ptask;
	my $pref = $parent->{'source_ref'} // ('job:' . $id);
	my $agent = defined $opts{'agent'} && length $opts{'agent'} ? $opts{'agent'} : 'model-decompose';
	my $generated = defined $opts{'generated_by'} && length $opts{'generated_by'} ? $opts{'generated_by'} : 'model-decompose';
	my (%existing_task, %existing_title);
	for my $k (@{ (ref $parent->{'children'} eq 'ARRAY') ? $parent->{'children'} : [] }) {
		next unless ref $k eq 'HASH';
		$existing_task{ $k->{'task'} // '' } = $k if length($k->{'task'} // '');
		$existing_title{ lc($k->{'title'} // '') } = $k if length($k->{'title'} // '');
	}
	my (@order, %done_order);
	my @pending = @$slices;
	while (@pending) {
		my $picked = 0;
		for my $i (0 .. $#pending) {
			my $s = $pending[$i];
			my $ready = 1;
			for my $d (@{ $s->{'depends_on'} || [] }) { $ready = 0 unless $done_order{$d}; }
			if ($ready) {
				push @order, $s;
				$done_order{ $s->{'key'} } = 1;
				splice(@pending, $i, 1);
				$picked = 1;
				last;
			}
		}
		if (!$picked) { push @order, @pending; last; }
	}
	my (%id_by_key, @posted, @skipped, @failed);
	for my $s (@order) {
		my $task = "$ptask-" . $s->{'key'};
		my $title = $s->{'title'};
		my $ex = $existing_task{$task} || $existing_title{lc $title};
		if ($ex) {
			$id_by_key{ $s->{'key'} } = $ex->{'id'} if length($ex->{'id'} // '');
			push @skipped, { id => ($ex->{'id'} // ''), key => $s->{'key'}, title => $title, task => $task, reason => 'present' };
			next;
		}
		my @argv = ( 'post', '--json', '--agent', $agent,
			'--title', $title, '--body', ($s->{'goal'} // ''),
			'--label', 'slice', '--parent', $id, '--task', $task,
			'--source-ref', $pref, '--generated-by', $generated,
			'--order', ($s->{'order'} // 0) );
		push @argv, ( '--acceptance', $s->{'acceptance'} ) if length($s->{'acceptance'} // '');
		push @argv, ( '--paths', join(',', @{ $s->{'paths'} }) ) if ref $s->{'paths'} eq 'ARRAY' && @{ $s->{'paths'} };
		push @argv, ( '--verify', $_ ) for @{ $s->{'verify'} || [] };
		my @dep_ids = map { $id_by_key{$_} } grep { defined $id_by_key{$_} } @{ $s->{'depends_on'} || [] };
		push @argv, ( '--depends-on', join(',', @dep_ids) ) if @dep_ids;
		my ($prc, $pout, $perr) = $_job_exec->($repo, @argv);
		my $pans = eval { decode_json($pout) };
		if ($prc == 0 && ref $pans eq 'HASH' && ref $pans->{'job'} eq 'HASH') {
			my $pjob = $pans->{'job'};
			$id_by_key{ $s->{'key'} } = $pjob->{'id'};
			push @posted, { id => $pjob->{'id'}, key => $s->{'key'}, title => $pjob->{'title'}, task => $pjob->{'task'} };
		}
		else {
			push @failed, { key => $s->{'key'}, title => $title, task => $task,
				error => (length($perr) ? $perr : (length($pout) ? $pout : "exit $prc")) };
		}
	}
	return {
		ok => (@failed ? 0 : 1),
		(@failed ? (error => 'one or more slices could not be posted') : ()),
		id => $id, posted => \@posted, skipped => \@skipped, failed => \@failed,
	};
}

# Build the deterministic slice prompt: the job facts, its roadmap path and the
# repo rules a coding thread needs. Model output never builds this text.
my $_claim_prompt_build = sub {
	my ($detail) = @_;
	$detail = {} unless ref $detail eq 'HASH';
	my $job = ref $detail->{'job'} eq 'HASH' ? $detail->{'job'} : {};
	my $jid = $job->{'id'} // $detail->{'id'} // '';
	my $title = $job->{'title'} // '';
	my @anc = grep { ref $_ eq 'HASH' } @{ (ref $detail->{'ancestors'} eq 'ARRAY') ? $detail->{'ancestors'} : [] };
	my @lines;
	push @lines, 'You are implementing one slice of the JawnOS roadmap.';
	push @lines, "Job: $jid - $title";
	push @lines, 'Roadmap path: ' . join(' > ', map { $_->{'title'} // '' } @anc) if @anc;
	my $body = $_claim_block->($job->{'body'}, 2000);
	push @lines, "Goal:\n$body" if length $body;
	my $acc = $_claim_block->($job->{'acceptance'}, 1000);
	push @lines, "Done when:\n$acc" if length $acc;
	my @paths = grep { defined && !ref } @{ (ref $job->{'paths'} eq 'ARRAY') ? $job->{'paths'} : [] };
	push @lines, "Scope paths:\n" . join("\n", map { "- $_" } @paths) if @paths;
	my @verify = grep { defined && !ref } @{ (ref $job->{'verify'} eq 'ARRAY') ? $job->{'verify'} : [] };
	push @lines, "Verify:\n" . join("\n", map { "- $_" } @verify) if @verify;
	push @lines, 'Source: ' . ($job->{'source_ref'} // '') if length($job->{'source_ref'} // '');
	push @lines, <<'RULES';
Repo rules:
- Work in a worktree on a branch from origin/working; never edit the primary checkout.
- Use the repo locators (where.pl, agent_help.pl, tests_for) and keep the change focused.
- Add or update the tests that claim the changed paths and run them with perl scripts/tests_for.pl --staged --run.
- Update every doc, help topic or generated map the change touches in the same commit; run perl scripts/docs_gate.pl --staged.
- Commit in the worktree, then queue the landing with perl scripts/land_enqueue.pl --trunk working --wait; never push main or testing by hand.
- Keep replies compact and return only the changed hunk.
RULES
	push @lines, "Job board:\n- Take this job before editing: the Coding agent's job verb take with id $jid (or perl scripts/agent_jobs.pl take --id $jid).\n- Complete it after the work lands: the job verb complete with id $jid (or perl scripts/agent_jobs.pl complete --id $jid).";
	my $text = join("\n\n", @lines);
	$text = substr($text, 0, 12000) . "\n..." if length($text) > 12000;
	return $text;
};

# Keep the coding rail's conversation row when a slice thread starts. The
# Manager owns the registry; a missing Manager (a bare domain test) never fails.
my $_claim_registry_note = sub {
	my ($conversation, $prompt, $opts) = @_;
	if (ref $opts->{'registry_note'} eq 'CODE') {
		$opts->{'registry_note'}->($conversation, $prompt);
		return;
	}
	eval { &Manager::agent_registry_note('coding', $conversation, [ { role => 'user', content => $prompt } ]); };
};

# A short human sentence for a slice's blockers.
my $_claim_blockers_text = sub {
	my ($blockers) = @_;
	my @parts;
	for my $b (@{ ref $blockers eq 'ARRAY' ? $blockers : [] }) {
		next unless ref $b eq 'HASH';
		my $kind = $b->{'kind'} // '';
		if ($kind eq 'path') {
			my $paths = (ref $b->{'paths'} eq 'ARRAY' && @{ $b->{'paths'} }) ? ' (' . join(', ', @{ $b->{'paths'} }) . ')' : '';
			push @parts, 'path overlap with ' . ($b->{'id'} // '') . ' ' . ($b->{'title'} // '') . $paths;
		}
		elsif ($kind eq 'status') {
			push @parts, 'status ' . ($b->{'status'} // '') . ' for ' . ($b->{'id'} // '');
		}
		else {
			push @parts, 'waiting on ' . ($b->{'id'} // '') . ' ' . ($b->{'title'} // '') . ' [' . ($b->{'status'} // '') . ']';
		}
	}
	return join('; ', @parts);
};

# Whether one slice may start now, from the job script's gate command (done
# dependencies and no active path overlap).
sub intelligence_claim_slice_gate {
	my ($id, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my ($rc, $out, $err) = $_job_exec->($repo, 'gate', '--id', $id, '--json');
	my $ans = eval { decode_json($out) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'}) {
		$err =~ s/\s+$// if defined $err;
		return { ok => 0, error => (length($err // '') ? $err : (length($out // '') ? $out : 'could not check the slice gate')) };
	}
	my @blockers;
	for my $b (@{ (ref $ans->{'blockers'} eq 'ARRAY') ? $ans->{'blockers'} : [] }) {
		next unless ref $b eq 'HASH';
		my @paths = grep { defined && !ref } @{ (ref $b->{'paths'} eq 'ARRAY') ? $b->{'paths'} : [] };
		push @blockers, {
			kind => $_claim_text->($b->{'kind'}),
			id => $_claim_text->($b->{'id'}),
			title => $_claim_text->($b->{'title'}),
			status => $_claim_text->($b->{'status'}),
			(@paths ? (paths => [ map { $_claim_text->($_) } @paths ]) : ()),
		};
	}
	return { ok => 1, id => $id, ready => ($ans->{'ready'} ? 1 : 0), blockers => \@blockers };
}

# Build the reviewable prompt for a Roadmap slice. The person may edit it
# before intelligence_claim_thread_start runs; this never starts a run.
sub intelligence_claim_prompt {
	my ($id, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH' && ref $opts{'detail'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		return $_claim_relay->($host, 'prompt', { id => $id }, \%opts) if length $host;
	}
	my $detail = ref $opts{'detail'} eq 'HASH' ? $opts{'detail'} : &intelligence_claim_job($id, no_relay => $opts{'no_relay'} ? 1 : 0);
	return { ok => 0, error => ($detail->{'error'} // 'could not read the job') }
		unless ref $detail eq 'HASH' && $detail->{'ok'};
	return { ok => 1, id => ($detail->{'id'} // $id), prompt => $_claim_prompt_build->($detail) };
}

# Start one coding thread for a slice through the existing heal path: resolve
# the host, copy the source conversation's config, enqueue locally or forward
# to a peer, then link the job, store the prompt and move it to planning. One
# live thread per slice: an existing job thread is returned without queueing.
# Put a started slice thread on its team roster as a worker and piggyback one
# high join note on the leader's next tool result. The worker is the same Coding
# identity coding_run_job gives the thread's tool shells
# (coding_claim_agent(coding_privacy_scope(conversation))), so the leader can
# address team:<id>/<agent> and the thread's own team verb receives it. An
# existing member updates its roster entry without a second note.
my $_claim_team_join = sub {
	my ($repo, $team_id, $job_id, $conversation, $host, %opts) = @_;
	$team_id = '' unless defined $team_id && !ref $team_id;
	$team_id =~ s/^\s+|\s+$//g;
	return undef unless length $team_id;
	my $common = (ref $repo eq 'HASH' && defined $repo->{'common'} && !ref $repo->{'common'})
		? "$repo->{'common'}" : '';
	return { ok => 0, error => 'the team board is not in a git checkout' } unless length $common;
	my ($roster, $lerr) = &subs::agent_team_load($common, $team_id);
	return { ok => 0, error => (length($lerr // '') ? $lerr : "no team $team_id") }
		unless ref $roster eq 'HASH';
	my $agent = (defined $opts{'worker_agent'} && !ref $opts{'worker_agent'} && length $opts{'worker_agent'})
		? "$opts{'worker_agent'}" : '';
	if (!length $agent) {
		my $scope = eval { &subs::coding_privacy_scope($conversation) };
		$scope = '' unless defined $scope && !ref $scope;
		if (length $scope) {
			$agent = eval { &subs::coding_claim_agent($scope) } // '';
			$agent = "coding-agent/$scope" unless defined $agent && length $agent;
		}
		else {
			$agent = 'coding-agent/' . $conversation;
		}
	}
	$agent =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'could not resolve the slice worker agent' } unless length $agent;
	my $members = (ref $roster->{'members'} eq 'HASH') ? $roster->{'members'} : {};
	my $was_member = (defined $members->{$agent} && ref $members->{$agent} eq 'HASH') ? 1 : 0;
	my ($added, $aerr) = &subs::agent_team_add_member($common, $team_id, $agent,
		role => 'worker', thread => $conversation, host => $host);
	return { ok => 0, error => (length($aerr // '') ? $aerr : 'could not add the slice worker to the team') }
		unless ref $added eq 'HASH';
	my $leader = $added->{'leader'} // '';
	my %ans = (ok => 1, agent => $agent, added => ($was_member ? 0 : 1), already => ($was_member ? 1 : 0));
	return \%ans if $was_member;
	if (!length $leader) {
		$ans{'notice'} = 'no leader to notify';
		return \%ans;
	}
	my $actor = (defined $opts{'actor'} && !ref $opts{'actor'} && length $opts{'actor'})
		? "$opts{'actor'}" : 'slice-start';
	my $text = "team $team_id: worker $agent joined (thread $conversation, host $host) for slice job $job_id. "
		. "You are the leader ($leader) of team $team_id. "
		. "Delegate a disjoint slice: agent_teams.pl send --id $team_id --from $leader --to team:$team_id/$agent --type assign --corr <corr> --text \"...\"; "
		. "collect ack/result with: agent_teams.pl wait --id $team_id --agent $leader; "
		. "heartbeat and lease/reap recover a lost worker. Addresses: leader, all, team:$team_id, team:$team_id/<agent>.";
	my ($note, $serr) = &subs::agent_team_send($common, $team_id, $actor, 'leader', $text,
		type => 'join', priority => 'high');
	if (!ref $note || length($serr // '')) {
		$ans{'notice'} = length($serr // '') ? $serr : 'the leader note could not be sent';
		return \%ans;
	}
	$ans{'notified'} = $note;
	return \%ans;
};

sub intelligence_claim_thread_start {
	my ($id, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH' && ref $opts{'host_resolve'} ne 'CODE'
		&& ref $opts{'enqueue'} ne 'CODE' && ref $opts{'config_get'} ne 'CODE' && ref $opts{'config_set'} ne 'CODE'
		&& ref $opts{'detail'} ne 'HASH' && ref $opts{'host_forward'} ne 'CODE') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		if (length $host) {
			my %p = ( id => $id );
			for my $k (qw(prompt source host team team_prompt agent)) {
				$p{$k} = $opts{$k} if defined $opts{$k} && !ref $opts{$k} && length $opts{$k};
			}
			my %copy;
			if (defined $opts{'source'} && !ref $opts{'source'} && length $opts{'source'} && $opts{'source'} ne ('slice-' . $id)) {
				my $src = eval { &subs::coding_conversation_config($opts{'source'}) };
				if (ref $src eq 'HASH') {
					for my $k (qw(model thinking thinking_level folder access)) {
						$copy{$k} = $src->{$k} if defined $src->{$k};
					}
				}
			}
			if (ref $opts{'config'} eq 'HASH') {
				for my $k (qw(model thinking thinking_level folder access auto_approve)) {
					$copy{$k} = $opts{'config'}->{$k} if defined $opts{'config'}->{$k};
				}
			}
			for my $k ( keys %copy ) {
				$p{$k} = $copy{$k};
			}
			my $reply = $_claim_relay->($host, 'thread', \%p, \%opts);
			if (ref $opts{'claim_forward'} ne 'CODE' && ref $reply eq 'HASH' && $reply->{'ok'} && length($reply->{'conversation'} // '')) {
				my $ch = length($reply->{'host'} // '') ? $reply->{'host'} : $host;
				eval { &subs::agent_host_set($reply->{'conversation'}, $ch) };
				eval { &subs::agent_host_run_set($reply->{'run'}, $ch) } if ($reply->{'run'} // '') =~ /^[0-9]+$/ && $ch ne 'local';
			}
			return $reply;
		}
	}
	my $store_host = (defined $opts{'store_host'} && !ref $opts{'store_host'} && length $opts{'store_host'}) ? "$opts{'store_host'}" : '';
	my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my $detail = ref $opts{'detail'} eq 'HASH' ? $opts{'detail'} : &intelligence_claim_job($id);
	return { ok => 0, error => ($detail->{'error'} // 'could not read the job') }
		unless ref $detail eq 'HASH' && $detail->{'ok'};
	my $job = (ref $detail->{'job'} eq 'HASH') ? $detail->{'job'} : {};
	my $existing = $job->{'thread'} // '';
	if (length $existing) {
		my $eh = $job->{'host'} // 'local';
		my $show_host = ($eh eq 'local' && length $store_host) ? $store_host : $eh;
		my %ans = (
			ok => 1, id => $id, conversation => $existing,
			host => $show_host, existing => 1, queued => 0,
		);
		if (defined $opts{'team'} && !ref $opts{'team'} && length $opts{'team'}) {
			my $join = $_claim_team_join->($repo, $opts{'team'}, $id, $existing, $show_host, %opts);
			$ans{'team'} = $join if ref $join eq 'HASH';
			$ans{'warning'} = 'team: ' . $join->{'error'}
				if ref $join eq 'HASH' && !$join->{'ok'} && length($join->{'error'} // '');
		}
		return \%ans;
	}
	my $gate = &intelligence_claim_slice_gate($id, repo => $repo);
	if (!$gate->{'ok'}) {
		return { ok => 0, id => $id, error => ($gate->{'error'} // 'could not check the slice gate') };
	}
	if (!$gate->{'ready'}) {
		my $why = $_claim_blockers_text->($gate->{'blockers'});
		return { ok => 0, id => $id, error => 'Not ready: ' . (length $why ? $why : 'blocked'), blockers => $gate->{'blockers'} };
	}
	my $conversation = 'slice-' . $id;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	my $prompt = defined $opts{'prompt'} && length $opts{'prompt'} ? "$opts{'prompt'}" : '';
	$prompt = $_claim_prompt_build->($detail) unless length $prompt;
	$prompt =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'the prompt is empty' } unless length $prompt;
	$prompt = substr($prompt, 0, 16000);

	if (defined $opts{'team_prompt'} && !ref $opts{'team_prompt'} && length $opts{'team_prompt'}) {
		my $brief = "$opts{'team_prompt'}";
		$brief =~ s/^\s+|\s+$//g;
		if (length $brief) {
			my $prefix = "Team system prompt:\n" . $brief . "\n\n";
			my $room = 16000 - length($prefix);
			$room = 1000 if $room < 1000;
			$prompt = $prefix . substr($prompt, 0, $room);
		}
	}
	my ($host, $rm, $host_err) = ('local', undef, undef);
	if (ref $opts{'host_resolve'} eq 'CODE') {
		($host, $rm, $host_err) = $opts{'host_resolve'}->($conversation, $opts{'host'});
	}
	else {
		($host, $rm, $host_err) = &subs::agent_host_resolve($conversation, undef, $opts{'host'});
	}
	return { ok => 0, id => $id, error => $host_err } if defined $host_err && length $host_err;
	$host = 'local' unless defined $host && length $host;

	if (defined $opts{'source'} && length $opts{'source'} && $opts{'source'} ne $conversation) {
		my $src = ref $opts{'config_get'} eq 'CODE'
			? $opts{'config_get'}->($opts{'source'})
			: &subs::coding_conversation_config($opts{'source'});
		if (ref $src eq 'HASH') {
			my %copy = map { $_ => $src->{$_} } grep { defined $src->{$_} } qw(model thinking thinking_level folder host access);
			if (ref $opts{'config_set'} eq 'CODE') { $opts{'config_set'}->($conversation, \%copy); }
			else { &subs::coding_conversation_config_set($conversation, \%copy); }
		}
	}
	if (ref $opts{'config'} eq 'HASH' && scalar keys %{ $opts{'config'} }) {
		if (ref $opts{'config_set'} eq 'CODE') { $opts{'config_set'}->($conversation, $opts{'config'}); }
		else { &subs::coding_conversation_config_set($conversation, $opts{'config'}); }
	}
	my $agent = defined $opts{'agent'} && length $opts{'agent'} ? $opts{'agent'} : &_claim_thread_agent($conversation);
	my ($run, $queued) = ('', 0);

	if ($host ne 'local' && ref $rm eq 'HASH') {
		my $config = ref $opts{'config_get'} eq 'CODE'
			? $opts{'config_get'}->($conversation)
			: &subs::coding_conversation_config($conversation);
		my %params = (
			task => $prompt, conversation => $conversation,
			model => ($config->{'model'} // ''), thinking => ($config->{'thinking'} // ''),
			thinking_level => ($config->{'thinking_level'} // ''), folder => ($config->{'folder'} // ''),
		);
		my $reply = ref $opts{'host_forward'} eq 'CODE'
			? $opts{'host_forward'}->($host, 'post', '/manager/agent/host/heal', \%params)
			: &subs::agent_host_forward($host, 'post', '/manager/agent/host/heal', \%params);
		if (ref $reply eq 'HASH' && !length($reply->{'error'} // '')) {
			if (ref $opts{'host_set'} eq 'CODE') { $opts{'host_set'}->($conversation, $host); }
			else { &subs::agent_host_set($conversation, $host); }
			if (($reply->{'run'} // '') =~ /^[0-9]+$/) {
				if (ref $opts{'run_set'} eq 'CODE') { $opts{'run_set'}->($reply->{'run'}, $host); }
				else { &subs::agent_host_run_set($reply->{'run'}, $host); }
			}
			$run = $reply->{'run'} // '';
			$queued = 1;
			$_claim_registry_note->($conversation, $prompt, \%opts);
		}
		else {
			my $err = ref $reply eq 'HASH' ? ($reply->{'error'} // '') : '';
			return { ok => 0, id => $id, error => (length $err ? $err : 'the host did not answer') };
		}
	}
	else {
		my $mine = defined $opts{'signatorial'} ? $opts{'signatorial'} : eval { &subs::agent_host_sig() };
		$mine = '' unless defined $mine;
		if (length $mine) {
			if (ref $opts{'host_set'} eq 'CODE') { $opts{'host_set'}->($conversation, $mine); }
			else { &subs::agent_host_set($conversation, $mine); }
		}
		my $config = ref $opts{'config_get'} eq 'CODE'
			? $opts{'config_get'}->($conversation)
			: &subs::coding_conversation_config($conversation);
		my $model = ref $config eq 'HASH' ? ($config->{'model'} // '') : '';
		return { ok => 0, id => $id, error => 'No Coding model is set (Configure -> Platform).' }
			unless length $model;
		if (ref $opts{'enqueue'} eq 'CODE') {
			$run = $opts{'enqueue'}->($prompt, $conversation);
			$queued = 1;
		}
		else {
			$run = eval { &subs::coding_run_enqueue($prompt, $conversation, undef, '') };
			if (!$run) {
				my $why = $@ || 'the coding queue could not be written';
				$why =~ s/\s+/ /g;
				return { ok => 0, id => $id, error => 'Could not queue the run: ' . $why };
			}
			$queued = 1;
		}
		$_claim_registry_note->($conversation, $prompt, \%opts);
	}

	my $link_host = ($host ne 'local') ? $host : (length $store_host ? $store_host : $host);
	my @warnings;
	my ($lrc, $lout, $lerr) = $_job_exec->($repo, 'link', '--id', $id, '--thread', $conversation, '--host', $link_host, '--json');
	my $lans = eval { decode_json($lout) };
	if ($lrc != 0 || ref $lans ne 'HASH' || !$lans->{'ok'}) {
		$lerr =~ s/\s+$// if defined $lerr;
		push @warnings, 'could not link the job: ' . (length($lerr // '') ? $lerr : (length($lout // '') ? $lout : "exit $lrc"));
	}
	my (undef, $uout, $uerr) = $_job_exec->($repo, 'update', '--id', $id, '--prompt', $prompt, '--json');
	my $uans = eval { decode_json($uout) };
	push @warnings, 'could not store the prompt' if ref $uans ne 'HASH' || !$uans->{'ok'};
	my $status = lc($job->{'status'} // 'open');
	if ($status ne 'done') {
		my ($src, $sout, $serr) = $_job_exec->($repo, 'status', '--id', $id, '--status', 'planning', '--agent', $agent, '--json');
		my $sans = eval { decode_json($sout) };
		push @warnings, 'could not move the job to planning' if $src != 0 || ref $sans ne 'HASH' || !$sans->{'ok'};
	}
	my $team_join;
	if (defined $opts{'team'} && !ref $opts{'team'} && length $opts{'team'}) {
		my $join = $_claim_team_join->($repo, $opts{'team'}, $id, $conversation, $link_host, %opts);
		if (ref $join eq 'HASH') {
			$team_join = $join;
			push @warnings, 'team: ' . $join->{'error'}
				if !$join->{'ok'} && length($join->{'error'} // '');
		}
	}
	return {
		ok => 1, id => $id, conversation => $conversation, host => $link_host,
		run => $run, queued => $queued,
		($team_join ? (team => $team_join) : ()),
		(@warnings ? (warning => join('; ', @warnings)) : ()),
	};
}

# ---- Teams: list, queue an assigned job, and Play ---------------------------
# The Claims context menu's Assign to team submenu lists the teams and adds a
# job to a team's job queue; the Teams board Play button runs through the queue
# (and any open worker assignments) sending each pending job to the coding agent
# through the same slice thread path as Send to Agent, with team => <id> so the
# coding worker joins the roster.
sub intelligence_claim_team_list {
	my (%opts) = @_;
	my $common = '';
	if (ref $opts{'repo'} eq 'HASH' && defined $opts{'repo'}->{'common'}) {
		$common = "$opts{'repo'}->{'common'}";
	}
	elsif (defined $opts{'common'} && !ref $opts{'common'}) {
		$common = "$opts{'common'}";
	}
	else {
		$common = _claims_intel_common();
	}
	return { ok => 0, teams => [], error => 'The claims board is not in a git checkout.' } unless length $common;
	my $list = eval { &subs::agent_team_list($common) } || [];
	my @teams = map {
		{
			id => ($_->{'id'} // ''), leader => ($_->{'leader'} // ''),
			root_job => ($_->{'root_job'} // ''), task => ($_->{'task'} // ''),
			members => int($_->{'members'} || 0),
		}
	} grep { ref $_ eq 'HASH' && length($_->{'id'} // '') } @{ ref $list eq 'ARRAY' ? $list : [] };
	return { ok => 1, teams => \@teams };
}

sub _claims_intel_common {
	my ($rc, $root) = eval { &subs::land_queue_git('rev-parse', '--show-toplevel') };
	$root =~ s/\s+$// if defined $root;
	return '' unless $rc == 0 && defined $root && length $root;
	my $common = eval { &subs::claim_message_common_dir($root) } // '';
	return defined $common ? $common : '';
}

# ---- Personal messages from agents to the person ---------------------------
# A note addressed to the person (to `me`, owner, you, or the Me → My name
# spelling; writers stamp person => 1) lives in the shared messages dir like
# every other note. The person's chat log is those notes (incoming, and the
# outgoing notes the Message modal sends from their name); the state file
# beside the messages remembers the newest id they saw (unread badge) and the
# newest one already turned into a house notification.
sub intelligence_person_name {
	my (%opts) = @_;
	if (exists $opts{'name'} && defined $opts{'name'} && !ref $opts{'name'}) {
		my $n = "$opts{'name'}";
		$n =~ s/^\s+|\s+$//g;
		return $n;
	}
	my $name = eval { &subs::setting_grabber({ app => 'me', setting => 'my_name' }) } || '';
	$name = "$name" if defined $name && !ref $name;
	$name = '' unless defined $name;
	$name =~ s/^\s+|\s+$//g;
	return $name;
}

my $_person_target = sub {
	my ($to, $name) = @_;
	return 0 unless defined $to && !ref $to;
	my %tok = map { $_ => 1 } qw(me owner you);
	if (defined $name && !ref $name) {
		my $n = lc "$name";
		$n =~ s/^\s+|\s+$//g;
		$tok{$n} = 1 if length $n;
	}
	my $whole = lc "$to";
	$whole =~ s/^\s+|\s+$//g;
	return 1 if length $whole && $tok{$whole};
	for my $t (split /,/, lc "$to") {
		$t =~ s/^\s+|\s+$//g;
		return 1 if length $t && $tok{$t};
	}
	return 0;
};

my $_person_state_path = sub {
	my ($dir) = @_;
	return (defined $dir && !ref $dir && length $dir) ? "$dir/person-state.json" : '';
};
my $_person_state_read = sub {
	my ($dir) = @_;
	my %state = (seen => '', notified => '');
	my $path = $_person_state_path->($dir);
	return \%state unless length $path && -f $path;
	open(my $fh, '<:raw', $path) or return \%state;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $got = eval { decode_json($raw // '') };
	if (ref $got eq 'HASH') {
		for my $k (qw(seen notified)) {
			$state{$k} = (defined $got->{$k} && !ref $got->{$k}) ? "$got->{$k}" : '';
		}
	}
	return \%state;
};
my $_person_state_write = sub {
	my ($dir, $state) = @_;
	my $path = $_person_state_path->($dir);
	return 0 unless length $path;
	my $json = JSON::PP->new->utf8->canonical->encode({
		seen => (defined $state->{'seen'} ? "$state->{'seen'}" : ''),
		notified => (defined $state->{'notified'} ? "$state->{'notified'}" : ''),
	});
	my $tmp = "$path.tmp.$$";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh $json;
	close($fh) or do { unlink $tmp; return 0 };
	return rename($tmp, $path) ? 1 : 0;
};

# Read the person's personal messages (incoming from agents and outgoing notes
# from the person) newest first for the chat log, with the unread count against
# the state file's seen mark. The 1,300 message files take about 0.7 s to decode
# with JSON::PP; the board poll reads them every few seconds, so memo the answer
# against a digest of the message, names and state files (reading and hashing
# them costs about 20 ms).
# The chat conversation a personal message belongs to: the broadcast to all
# agents, one individual agent, one team, or that team's leader. The token is
# URL-safe (msg-<kind>-<id>) so a notice's tap target can name it and the
# Message modal's rail can highlight the same conversation after a reload.
# Leaders and team membership come from the board's team files
# (teams/<id>.json), so a team leader's note lands in that team's Team leader
# conversation, not an individual one.
my $_person_conv_token = sub {
	my ($kind, $id) = @_;
	$kind = defined $kind ? lc "$kind" : '';
	$kind = 'agent' unless $kind =~ /^(all|agent|team|leader)$/;
	$id = defined $id ? "$id" : '';
	my $raw = lc(join(':', $kind, $id));
	$raw =~ s/[^a-z0-9]+/-/g;
	$raw =~ s/^-+|-+$//g;
	return length $raw ? "msg-$raw" : '';
};
my $_person_conv_leaders = sub {
	my ($dir) = @_;
	my (%leader_of, %team_of);
	my $tdir = (defined $dir && !ref $dir) ? "$dir/teams" : '';
	return (\%leader_of, \%team_of) unless length $tdir;
	opendir(my $dh, $tdir) or return (\%leader_of, \%team_of);
	my @files = grep { /^[A-Za-z0-9_.-]+[.]json$/ } readdir($dh);
	closedir $dh;
	for my $fn (@files) {
		open(my $fh, '<:raw', "$tdir/$fn") or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $r = eval { decode_json($raw // '') };
		next unless ref $r eq 'HASH';
		my $tid = (defined $r->{'id'} && !ref $r->{'id'} && length "$r->{'id'}") ? "$r->{'id'}" : ($fn =~ /^(.+)[.]json$/ ? $1 : '');
		next unless length $tid;
		my $leader = (defined $r->{'leader'} && !ref $r->{'leader'}) ? "$r->{'leader'}" : '';
		$leader_of{$leader} = $tid if length $leader && !exists $leader_of{$leader};
		for my $m (keys %{ ref $r->{'members'} eq 'HASH' ? $r->{'members'} : {} }) {
			$team_of{$m} = $tid if !exists $team_of{$m};
		}
	}
	return (\%leader_of, \%team_of);
};
sub intelligence_person_message_conversation {
	my ($m, $leader_of, $nmap) = @_;
	$leader_of = {} unless ref $leader_of eq 'HASH';
	$nmap = {} unless ref $nmap eq 'HASH';
	return { token => '', kind => '', name => '', team => '', agent => '' } unless ref $m eq 'HASH';
	my $outgoing = $m->{'outgoing'} ? 1 : 0;
	my $to = (defined $m->{'to'} && !ref $m->{'to'}) ? "$m->{'to'}" : '';
	$to =~ s/^\s+|\s+$//g;
	my $from = (defined $m->{'from'} && !ref $m->{'from'}) ? "$m->{'from'}" : '';
	my $team_id = (defined $m->{'team_id'} && !ref $m->{'team_id'}) ? "$m->{'team_id'}" : '';
	my $name_of = sub { my $id = shift; return (defined $nmap->{$id} && length "$nmap->{$id}") ? "$nmap->{$id}" : "$id"; };
	if ($outgoing) {
		if ($to eq 'leader') {
			my $tid = $team_id;
			return { token => $_person_conv_token->('leader', $tid), kind => 'leader', name => (length($tid) ? $tid : 'Team leader'), team => $tid, agent => '' };
		}
		if ($to =~ m{^team:([^/]+)/(.+)$}) {
			my ($tid, $agent) = ($1, $2);
			if (($leader_of->{$agent} // '') eq $tid) {
				return { token => $_person_conv_token->('leader', $tid), kind => 'leader', name => $tid, team => $tid, agent => $agent };
			}
			return { token => $_person_conv_token->('agent', $agent), kind => 'agent', name => $name_of->($agent), team => $tid, agent => $agent };
		}
		if ($to =~ m{^team:(.+)$}) {
			my $tid = $1;
			return { token => $_person_conv_token->('team', $tid), kind => 'team', name => $tid, team => $tid, agent => '' };
		}
		if ($to eq '' || lc($to) eq 'all' || $to =~ /,/) {
			return { token => $_person_conv_token->('all', 'all'), kind => 'all', name => 'All agents', team => '', agent => '' };
		}
		return { token => $_person_conv_token->('agent', $to), kind => 'agent', name => $name_of->($to), team => '', agent => $to };
	}
	my $lead_team = $leader_of->{$from} // '';
	if (length $lead_team) {
		return { token => $_person_conv_token->('leader', $lead_team), kind => 'leader', name => $lead_team, team => $lead_team, agent => $from };
	}
	if (length $team_id) {
		return { token => $_person_conv_token->('team', $team_id), kind => 'team', name => $team_id, team => $team_id, agent => $from };
	}
	return { token => $_person_conv_token->('agent', $from), kind => 'agent', name => $name_of->($from), team => '', agent => $from };
}

my %_person_messages_cache;
sub intelligence_person_messages {
	my ($dir, %opts) = @_;
	$dir = (defined $dir && !ref $dir) ? "$dir" : '';
	my $name = &intelligence_person_name(%opts);
	return { ok => 0, error => 'no claim board', name => $name, unread => 0, messages => [] }
		unless length $dir;
	my $mdir = "$dir/messages";
	my @names;
	if (opendir(my $dh, $mdir)) {
		@names = sort grep { /^[0-9]+[.]json$/ } readdir($dh);
		closedir $dh;
	}
	# The token is each note's stat signature (subsecond mtime, size, inode)
	# plus the small side files': a poll stats the store (about 20 ms) instead
	# of reading and hashing 5 MB, and a changed token rebuilds the rows from
	# $_msg_file_read, which decodes only the new or changed note.
	my @tok_parts;
	for my $fn (@names) {
		push @tok_parts, $fn . ':' . $_file_sig->("$mdir/$fn");
	}
	for my $extra ('names.json', 'person-state.json') {
		push @tok_parts, $extra . ':' . $_file_sig->("$dir/$extra");
	}
	if (opendir(my $tdh, "$dir/teams")) {
		for my $fn (sort grep { /^[A-Za-z0-9_.-]+[.]json$/ } readdir($tdh)) {
			push @tok_parts, "teams/$fn:" . $_file_sig->("$dir/teams/$fn");
		}
		closedir $tdh;
	}
	my $token = md5_hex(join("\0", $name, @tok_parts));
	my $key = $dir . "\0" . $name;
	my $hit = $_person_messages_cache{$key};
	if (ref $hit eq 'HASH' && ($hit->{'token'} // '') eq $token && ref $hit->{'result'} eq 'HASH') {
		return { %{ $hit->{'result'} } };
	}
	my $nmap = {};
	eval { $nmap = $_agent_names_run->($dir) || {} };
	my ($leader_of, $team_of) = $_person_conv_leaders->($dir);
	my @rows;
	my $max_incoming = 0;
	for my $fn (@names) {
		my $m = $_msg_file_read->("$mdir/$fn") or next;
		my $id = (defined $m->{'id'} && !ref $m->{'id'} && length "$m->{'id'}")
			? "$m->{'id'}" : ($fn =~ /^([0-9]+)\.json$/ ? $1 : '');
		next unless length $id;
		$m->{'id'} = $id;
		my $from = (defined $m->{'from'} && !ref $m->{'from'}) ? "$m->{'from'}" : '';
		my $outgoing = $_person_target->($from, $name) ? 1 : 0;
		my $mark = $m->{'person'} ? 1 : 0;
		if (!$mark) {
			$mark = 1 if $_person_target->($m->{'to'}, $name);
			if (!$mark && ref $m->{'to_agents'} eq 'ARRAY') {
				for my $a (@{ $m->{'to_agents'} }) {
					$mark = 1 if $_person_target->($a, $name);
				}
			}
		}
		my $incoming = ($mark && !$outgoing) ? 1 : 0;
		next unless $incoming || $outgoing;
		my $from_name = $outgoing ? ($name || $from)
			: (($nmap->{$from} && length "$nmap->{$from}") ? "$nmap->{$from}" : $from);
		my $idn = $id + 0;
		$max_incoming = $idn if $incoming && $idn > $max_incoming;
		push @rows, {
			id => $id,
			from => $from,
			from_name => $from_name,
			to => (defined $m->{'to'} && !ref $m->{'to'}) ? "$m->{'to'}" : '',
			text => (defined $m->{'text'} && !ref $m->{'text'}) ? "$m->{'text'}" : '',
			priority => (defined $m->{'priority'} && !ref $m->{'priority'}) ? "$m->{'priority'}" : 'normal',
			type => (defined $m->{'type'} && !ref $m->{'type'}) ? "$m->{'type'}" : 'note',
			time => int($m->{'time'} || 0),
			team_id => (defined $m->{'team_id'} && !ref $m->{'team_id'}) ? "$m->{'team_id'}" : '',
			reply_to => (defined $m->{'reply_to'} && !ref $m->{'reply_to'}) ? "$m->{'reply_to'}" : '',
			outgoing => $outgoing,
		};
	}
	@rows = sort { ($b->{'id'} + 0) <=> ($a->{'id'} + 0) } @rows;
	my $state = $_person_state_read->($dir);
	my $seen = (defined $state->{'seen'} && $state->{'seen'} =~ /^\d+$/) ? int($state->{'seen'}) : 0;
	my $unread = 0;
	for my $r (@rows) {
		my $conv = &intelligence_person_message_conversation($r, $leader_of, $nmap);
		$r->{'conversation'} = $conv->{'token'};
		$r->{'conversation_kind'} = $conv->{'kind'};
		$r->{'conversation_name'} = $conv->{'name'};
		$r->{'conversation_team'} = $conv->{'team'} if length($conv->{'team'} // '');
		$r->{'conversation_agent'} = $conv->{'agent'} if length($conv->{'agent'} // '');
		my $un = (!$r->{'outgoing'} && ($r->{'id'} + 0) > $seen) ? 1 : 0;
		$r->{'unread'} = $un;
		next if $r->{'outgoing'};
		$unread++ if $un;
	}
	my $result = {
		ok => 1, name => $name, unread => $unread, messages => \@rows,
		last_id => ($rows[0] ? $rows[0]->{'id'} : ''),
		last_incoming_id => ($max_incoming ? sprintf('%08d', $max_incoming) : ''),
	};
	$_person_messages_cache{$key} = { token => $token, result => $result, at => time };
	if (keys %_person_messages_cache > 32) {
		my @old = sort { ($_person_messages_cache{$a}->{'at'} // 0) <=> ($_person_messages_cache{$b}->{'at'} // 0) }
			keys %_person_messages_cache;
		delete $_person_messages_cache{$_} for @old[ 0 .. $#old - 31 ];
	}
	return { %$result };
}

# Mark the person's messages as seen up to $id (or the newest incoming message
# when $id is empty or 'all'); the unread badge clears on the next board read.
sub intelligence_person_message_seen {
	my ($dir, $id, %opts) = @_;
	$dir = (defined $dir && !ref $dir) ? "$dir" : '';
	return { ok => 0, error => 'no claim board', seen => '', unread => 0 } unless length $dir;
	my $view = &intelligence_person_messages($dir, %opts);
	my $target = (defined $id && !ref $id) ? "$id" : '';
	$target =~ s/^\s+|\s+$//g;
	my $state = $_person_state_read->($dir);
	my $seen = (defined $state->{'seen'} && $state->{'seen'} =~ /^\d+$/) ? int($state->{'seen'}) : 0;
	my $last_in = (defined $view->{'last_incoming_id'} && $view->{'last_incoming_id'} =~ /^\d+$/) ? int($view->{'last_incoming_id'}) : 0;
	my $new = (length($target) && lc($target) ne 'all') ? ($target =~ /^\d+$/ ? int($target) : 0) : $last_in;
	if ($new > $seen) {
		$state->{'seen'} = sprintf('%08d', $new);
		$_person_state_write->($dir, $state);
	}
	my $after = &intelligence_person_messages($dir, %opts);
	return { ok => 1, seen => ($state->{'seen'} // ''), unread => ($after->{'unread'} // 0) };
}

# The board-host tick: turn each new incoming personal message into one house
# notification (the taskbar bell and Notifications list), remembering the last
# id notified in the state file. The first run seeds the mark so old messages
# are not blasted as notifications; opts notify is the test seam.
sub intelligence_person_message_tick {
	my (%opts) = @_;
	my $dir = (defined $opts{'dir'} && !ref $opts{'dir'} && length "$opts{'dir'}") ? "$opts{'dir'}" : '';
	my $common = (defined $opts{'common'} && !ref $opts{'common'} && length "$opts{'common'}") ? "$opts{'common'}" : '';
	unless (length $dir) {
		$common = _claims_intel_common() unless length $common;
		$dir = "$common/agent-claims" if length $common;
	}
	return { ok => 0, error => 'no claim board', sent => 0 } unless length $dir;
	my $view = &intelligence_person_messages($dir, %opts);
	my $state = $_person_state_read->($dir);
	my $notified = (defined $state->{'notified'} ? "$state->{'notified'}" : '');
	my $max = 0;
	for my $m (@{ $view->{'messages'} || [] }) {
		next if $m->{'outgoing'};
		$max = $m->{'id'} + 0 if ($m->{'id'} + 0) > $max;
	}
	if (!length $notified) {
		if ($max && !(defined $opts{'seed'} && !$opts{'seed'})) {
			$state->{'notified'} = sprintf('%08d', $max);
			$_person_state_write->($dir, $state);
			return { ok => 1, seeded => 1, sent => 0 };
		}
		$notified = '00000000';
		# Persist the empty mark so the first personal message that arrives
		# later is notified instead of being seeded as history.
		if (!$max) {
			$state->{'notified'} = $notified;
			$_person_state_write->($dir, $state);
		}
	}
	my $cut = ($notified =~ /^\d+$/) ? int($notified) : 0;
	my @new = sort { ($a->{'id'} + 0) <=> ($b->{'id'} + 0) }
		grep { !$_->{'outgoing'} && ($_->{'id'} + 0) > $cut } @{ $view->{'messages'} || [] };
	my $sender = ref $opts{'notify'} eq 'CODE' ? $opts{'notify'} : undef;
	my @sent;
	for my $m (@new) {
		my $who = (defined $m->{'from_name'} && length $m->{'from_name'}) ? $m->{'from_name'} : $m->{'from'};
		my $text = defined $m->{'text'} ? "$m->{'text'}" : '';
		$text =~ s/\s+/ /g;
		$text =~ s/^\s+|\s+$//g;
		$text = substr($text, 0, 240) . '...' if length($text) > 243;
		my $prio = $m->{'priority'} // 'normal';
		my %note = (
			app => 'ide', role => 'citizen',
			title => 'Message from ' . $who,
			message => ($prio eq 'normal' ? '' : "[$prio] ") . $text,
			dedupe => 'person-message-' . $m->{'id'},
			conversation => ($m->{'conversation'} // ''),
		);
		my $ok = 0;
		if ($sender) { $ok = eval { $sender->(\%note, $m) ? 1 : 0 }; }
		else { $ok = eval { &subs::notification_sender(\%note, undef); 1 } ? 1 : 0; }
		next unless $ok;
		push @sent, $m->{'id'};
		$state->{'notified'} = $m->{'id'};
	}
	$_person_state_write->($dir, $state) if @sent;
	return { ok => 1, sent => scalar @sent, ids => \@sent };
}

# ---- Teams: a message from the person to running agents ---------------------
# The Teams board's Message overlay sends one note from the person to every
# running agent (target 'all'), one agent, one team or a team's leader, with a
# priority (normal waits in the inbox; high and emergency piggyback on the
# recipient's next tool result). Team, leader and member targets go through
# the team mailbox so the board shows the note and the roster stays in step;
# an agent with no team (a parked worker) gets a direct claim-board note.
# 'all' sends to every team's members and to the parked workers not on a team.
sub intelligence_claim_message_send {
	my (%p) = @_;
	my $common = '';
	if (ref $p{'repo'} eq 'HASH' && defined $p{'repo'}->{'common'}) {
		$common = "$p{'repo'}->{'common'}";
	}
	elsif (defined $p{'common'} && !ref $p{'common'}) {
		$common = "$p{'common'}";
	}
	else {
		$common = _claims_intel_common();
	}
	return { ok => 0, error => 'The claims board is not in a git checkout.' } unless length $common;
	my $target = defined $p{'target'} && !ref $p{'target'} ? lc "$p{'target'}" : '';
	$target =~ s/^\s+|\s+$//g;
	$target = 'all' if $target eq '';
	return { ok => 0, error => 'target must be all, agent, team or leader' }
		unless $target eq 'all' || $target eq 'agent' || $target eq 'team' || $target eq 'leader';
	my $text = defined $p{'text'} && !ref $p{'text'} ? "$p{'text'}" : '';
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'the message text is required' } unless length $text;
	my $priority = defined $p{'priority'} && !ref $p{'priority'} ? lc "$p{'priority'}" : 'normal';
	$priority =~ s/^\s+|\s+$//g;
	$priority = 'normal' unless $priority eq 'normal' || $priority eq 'high' || $priority eq 'emergency';
	my $from = (defined $p{'from'} && !ref $p{'from'} && length "$p{'from'}")
		? "$p{'from'}" : (&intelligence_person_name() || 'owner');
	my $agent = defined $p{'agent'} && !ref $p{'agent'} ? "$p{'agent'}" : '';
	$agent =~ s/^\s+|\s+$//g;
	my $team = defined $p{'team'} && !ref $p{'team'} ? "$p{'team'}" : '';
	$team =~ s/^\s+|\s+$//g;
	my $reply_to = defined $p{'reply_to'} && !ref $p{'reply_to'} ? "$p{'reply_to'}" : '';
	$reply_to =~ s/^\#//;
	$reply_to =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'reply_to must be a numeric message id' }
		if length($reply_to) && $reply_to !~ /^\d+$/;
	$reply_to = sprintf('%08d', $reply_to) if length $reply_to;
	my $list = eval { &subs::agent_team_list($common) } || [];
	my %roster;
	my %team_of;
	for my $row (@{ ref $list eq 'ARRAY' ? $list : [] }) {
		my $tid = (ref $row eq 'HASH' && defined $row->{'id'}) ? "$row->{'id'}" : '';
		next unless length $tid;
		my ($r) = eval { &subs::agent_team_load($common, $tid) };
		next unless ref $r eq 'HASH';
		$roster{$tid} = $r;
		if (defined $r->{'leader'} && length "$r->{'leader'}") { $team_of{"$r->{'leader'}"} ||= $tid; }
		for my $m (keys %{ ref $r->{'members'} eq 'HASH' ? $r->{'members'} : {} }) { $team_of{$m} ||= $tid; }
	}
	my $send_mail = sub {
		my ($tid, $to) = @_;
		my %opts = (type => length($reply_to) ? 'reply' : 'note', priority => $priority);
		$opts{'reply_to'} = $reply_to if length $reply_to;
		my ($m, $err) = eval {
			&subs::agent_team_send($common, $tid, $from, $to, $text, %opts)
		};
		$err = $@ unless defined $err && length $err;
		return { ok => 0, error => (length($err // '') ? $err : 'the message could not be sent') }
			if !ref $m || (defined $err && length $err);
		return { ok => 1, id => ($m->{'id'} // ''), team => $tid, to => $to, to_agents => ($m->{'to_agents'} || []) };
	};
	my $send_direct = sub {
		my (@agents) = grep { defined $_ && length $_ } @_;
		my $to = @agents ? join(',', @agents) : 'all';
		my $stored;
		my $ok = eval {
			&subs::agent_team_with_lock($common, sub {
				my $mdir = &subs::agent_team_messages_dir($common);
				my $mid = &subs::agent_team_next_numeric_id($mdir);
				my $now = time();
				my %m = (
					id => $mid, from => $from, to => $to, text => $text,
					priority => $priority, time => $now,
					warranty => &subs::agent_team_message_warranty($now),
					type => length($reply_to) ? 'reply' : 'note',
				);
				$m{'to_agents'} = \@agents if @agents;
				$m{'reply_to'} = $reply_to if length $reply_to;
				&subs::agent_team_write_json_atomic("$mdir/$mid.json", \%m);
				$stored = \%m;
			});
			1;
		};
		return { ok => 0, error => ($@ || 'the message could not be sent') } unless $ok && ref $stored eq 'HASH';
		eval { &subs::agent_team_push_message($common, $stored) };
		return { ok => 1, id => $stored->{'id'}, team => '', to => $to, to_agents => ($stored->{'to_agents'} || []) };
	};
	my @sent;
	if ($target eq 'team') {
		return { ok => 0, error => 'choose a team to message' } unless length $team;
		return { ok => 0, error => "no team $team" } unless $roster{$team};
		my $r = $send_mail->($team, "team:$team");
		return { ok => 0, error => $r->{'error'} } unless $r->{'ok'};
		push @sent, $r;
	}
	elsif ($target eq 'leader') {
		return { ok => 0, error => 'choose a team whose leader to message' } unless length $team;
		return { ok => 0, error => "no team $team" } unless $roster{$team};
		my $r = $send_mail->($team, 'leader');
		return { ok => 0, error => $r->{'error'} } unless $r->{'ok'};
		push @sent, $r;
	}
	elsif ($target eq 'agent') {
		return { ok => 0, error => 'choose an agent to message' } unless length $agent;
		my $tid = $team_of{$agent} // '';
		my $r = length $tid ? $send_mail->($tid, "team:$tid/$agent") : $send_direct->($agent);
		return { ok => 0, error => $r->{'error'} } unless $r->{'ok'};
		push @sent, $r;
	}
	else {
		for my $tid (sort keys %roster) {
			my $r = $send_mail->($tid, 'all');
			return { ok => 0, error => $r->{'error'} } unless $r->{'ok'};
			push @sent, $r;
		}
		my $plist = eval { &subs::agent_peasant_list($common) } || [];
		my @parked = grep { defined $_ && length $_ && !$team_of{$_} } map {
			(ref $_ eq 'HASH' && defined $_->{'agent'}) ? "$_->{'agent'}" : ''
		} @{ ref $plist eq 'ARRAY' ? $plist : [] };
		my %seen_p;
		@parked = grep { !$seen_p{$_}++ } @parked;
		if (@parked) {
			my $r = $send_direct->(@parked);
			return { ok => 0, error => $r->{'error'} } unless $r->{'ok'};
			push @sent, $r;
		}
		if (!@sent && $priority eq 'emergency') {
			my $r = $send_direct->();
			return { ok => 0, error => $r->{'error'} } unless $r->{'ok'};
			push @sent, $r;
		}
		return { ok => 0, error => 'there are no running agents to message' } unless @sent;
	}
	return {
		ok => 1, target => $target, priority => $priority,
		count => scalar @sent, sent => \@sent,
		message => ($sent[0] ? $sent[0]->{'id'} : ''),
	};
}

# Queue an existing open job on a team (the context menu's Assign to team).
sub intelligence_claim_team_queue {
	my ($team, $job, %opts) = @_;
	$team = '' unless defined $team && !ref $team;
	$team =~ s/^\s+|\s+$//g;
	$job = '' unless defined $job && !ref $job;
	$job =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'team required' } unless length $team;
	return { ok => 0, error => 'job required' } unless length $job;
	my $common = (ref $opts{'repo'} eq 'HASH' && defined $opts{'repo'}->{'common'})
		? "$opts{'repo'}->{'common'}" : (defined $opts{'common'} && !ref $opts{'common'} ? "$opts{'common'}" : _claims_intel_common());
	return { ok => 0, error => 'The claims board is not in a git checkout.' } unless length $common;
	my ($res, $err) = eval { &subs::agent_team_queue_job($common, $team, $job, (defined $opts{'from'} ? (from => $opts{'from'}) : ())) };
	$err ||= $@ unless defined $err && length $err;
	return { ok => 0, error => (length($err // '') ? $err : 'could not assign the job to the team') }
		if !ref $res || (defined $err && length $err);
	return { ok => 1, team => $team, job => ($res->{'job'} // $job), queue => ($res->{'queue'} || []) };
}

# Play: run through a team's assigned jobs (its queue plus open worker
# assignments) and start a coding slice thread for each pending one. A job
# already done, already threaded or with a live run is skipped; an already
# queued job with an in-flight thread is reported as existing. Each started job
# is marked on the queue so a second Play does not restart it. concurrency
# (default 1, clamped to 1..50) caps how many threads this Play starts at once;
# the remaining pending jobs stay queued for the next press.
sub intelligence_claim_team_play {
	my ($team, %opts) = @_;
	$team = '' unless defined $team && !ref $team;
	$team =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'team required', started => [], skipped => [], failed => [] } unless length $team;
	my $conc = (defined $opts{'concurrency'} && !ref $opts{'concurrency'} && "$opts{'concurrency'}" =~ /^\d+$/) ? int($opts{'concurrency'}) : 1;
	$conc = 1 if $conc < 1;
	$conc = 50 if $conc > 50;
	my $common = (ref $opts{'repo'} eq 'HASH' && defined $opts{'repo'}->{'common'})
		? "$opts{'repo'}->{'common'}" : (defined $opts{'common'} && !ref $opts{'common'} ? "$opts{'common'}" : _claims_intel_common());
	return { ok => 0, error => 'The claims board is not in a git checkout.', started => [], skipped => [], failed => [] } unless length $common;
	my ($roster, $lerr) = eval { &subs::agent_team_load($common, $team) };
	return { ok => 0, error => (length($lerr // '') ? $lerr : "no team $team"), started => [], skipped => [], failed => [] }
		unless ref $roster eq 'HASH';
	my $minutes = (defined $opts{'minutes'} && !ref $opts{'minutes'} && "$opts{'minutes'}" =~ /^\d+$/) ? int($opts{'minutes'}) : 0;
	my $play_until = 0;
	if ($minutes > 0) {
		$play_until = time() + $minutes * 60;
		eval { &subs::agent_team_play_set($common, $team, active => 1, concurrency => $conc,
			until => $play_until, started_at => time()) };
	}
	elsif (!$opts{'keep_window'}) {
		eval { &subs::agent_team_play_set($common, $team, clear => 1) };
	}
	# Ordered job ids: queue first, then open worker assignments not already queued.
	my @jobs;
	my %seen;
	my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
	for my $e (@$q) {
		next unless ref $e eq 'HASH';
		my $jid = $e->{'job'} // '';
		next unless length $jid && !$seen{$jid}++;
		push @jobs, { job => $jid, state => lc($e->{'state'} // 'queued'), thread => ($e->{'thread'} // ''), from_queue => 1 };
	}
	my $as = (ref $roster->{'assignments'} eq 'HASH') ? $roster->{'assignments'} : {};
	for my $corr (sort keys %$as) {
		my $a = $as->{$corr};
		next unless ref $a eq 'HASH';
		my $st = lc($a->{'state'} // 'queued');
		next if $st eq 'replied' || $st eq 'error' || $st eq 'affirmed' || $st eq 'dismissed';
		my $jid = $a->{'job'} // '';
		next unless length $jid && !$seen{$jid}++;
		push @jobs, { job => $jid, state => $st, corr => $corr, from_queue => 0 };
	}
	my (@started, @skipped, @failed);
	my %call_opts;
	for my $k (qw(source host team config claim_host no_relay repo actor worker_agent enqueue config_get config_set host_resolve host_forward host_set run_set)) {
		$call_opts{$k} = $opts{$k} if exists $opts{$k};
	}
	$call_opts{'team'} = $team;
	my $team_prompt = (defined $roster->{'system_prompt'} && !ref $roster->{'system_prompt'}) ? "$roster->{'system_prompt'}" : '';
	$team_prompt =~ s/^\s+|\s+$//g;
	$call_opts{'team_prompt'} = $team_prompt if length $team_prompt;
	for my $it (@jobs) {
		my $jid = $it->{'job'};
		if ($it->{'from_queue'} && $it->{'state'} eq 'assigned') {
			push @skipped, { id => $jid, reason => 'assigned to a worker' };
			next;
		}
		if (scalar(@started) >= $conc) {
			push @skipped, { id => $jid, reason => "concurrency $conc reached" };
			next;
		}
		if ($it->{'from_queue'} && ($it->{'state'} eq 'started' || $it->{'state'} eq 'existing') && length($it->{'thread'} // '')) {
			push @skipped, { id => $jid, reason => 'already started', conversation => $it->{'thread'} };
			next;
		}
		my $jdir = $common . '/agent-claims/jobs';
		if (-d $jdir) {
			my $jfile = "$jdir/$jid.json";
			my $jrow = -f $jfile ? eval { &subs::agent_team_read_json($jfile) } : undef;
			if (ref $jrow eq 'HASH' && lc($jrow->{'status'} // 'open') eq 'done') {
				push @skipped, { id => $jid, reason => 'job is done' };
				next;
			}
		}
		my $res = eval { &intelligence_claim_thread_start($jid, %call_opts) };
		$res = { ok => 0, error => 'could not start' } unless ref $res eq 'HASH';
		if ($res->{'ok'}) {
			push @started, {
				id => $jid, conversation => ($res->{'conversation'} // ''), host => ($res->{'host'} // 'local'),
				run => ($res->{'run'} // ''), queued => ($res->{'queued'} ? 1 : 0),
				existing => ($res->{'existing'} ? 1 : 0),
			};
			if ($it->{'from_queue'}) {
				eval { &subs::agent_team_queue_mark($common, $team, $jid,
					state => ($res->{'existing'} ? 'existing' : 'started'),
					thread => ($res->{'conversation'} // ''),
					run => ($res->{'run'} // ''),
					started_at => time()) };
			}
		}
		else {
			my $err = $res->{'error'} // 'could not start';
			if ($err =~ /^Not ready:/i) {
				push @skipped, { id => $jid, reason => $err, blockers => ($res->{'blockers'} || []) };
			}
			else {
				push @failed, { id => $jid, error => $err };
			}
			if ($it->{'from_queue'}) {
				eval { &subs::agent_team_queue_mark($common, $team, $jid, state => 'queued', error => $err) };
			}
		}
	}
	return {
		ok => 1, team => $team,
		started => \@started, skipped => \@skipped, failed => \@failed,
		count => scalar(@jobs), concurrency => $conc,
		($minutes > 0 ? (minutes => $minutes, until => $play_until) : ()),
	};
}

# ---- continuous Play window ------------------------------------------------
# Continuous Play keeps filling free slots on a team until the window's
# deadline: the roster's play => { active, concurrency, until, started_at } is
# set by intelligence_claim_team_play with minutes > 0 and cleared by stop or a
# plain Play. intelligence_team_play_tick runs from the utility tick (like the
# team idle wake) and starts the next queued jobs whenever a started job's run
# has finished, up to the concurrency, while now < until.
sub intelligence_claim_team_stop {
	my ($team, %opts) = @_;
	$team = '' unless defined $team && !ref $team;
	$team =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'team required' } unless length $team;
	my $common = (ref $opts{'repo'} eq 'HASH' && defined $opts{'repo'}->{'common'})
		? "$opts{'repo'}->{'common'}" : (defined $opts{'common'} && !ref $opts{'common'} ? "$opts{'common'}" : _claims_intel_common());
	return { ok => 0, error => 'The claims board is not in a git checkout.' } unless length $common;
	my ($res, $err) = eval { &subs::agent_team_play_set($common, $team, clear => 1) };
	$err ||= $@ unless defined $err && length $err;
	return { ok => 0, error => (length($err // '') ? $err : 'could not stop the team') }
		if !ref $res || (defined $err && length $err);
	return { ok => 1, team => $team, play => {} };
}

# How many of a team's started queue jobs still have a live coding run. A job
# whose run finished (or was never started) no longer holds a slot.
sub _team_play_live {
	my ($roster) = @_;
	my $live = 0;
	my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
	for my $e (@$q) {
		next unless ref $e eq 'HASH';
		my $st = lc($e->{'state'} // '');
		next unless $st eq 'started' || $st eq 'existing';
		my $th = $e->{'thread'} // '';
		next unless length $th;
		my $cur = eval { &subs::coding_run_current($th) } || {};
		my $cst = ref $cur eq 'HASH' ? ($cur->{'state'} // '') : '';
		$live++ if $cst eq 'queued' || $cst eq 'active' || $cst eq 'thinking' || $cst eq 'subagents' || $cst eq 'awaiting_approval';
	}
	return $live;
}

# True when a team job is paused on a question to the person (the person must
# answer before the team may start another agent: a job that still has to ask
# is not done, so continuous play must not add more work on top).
sub _team_play_question_wait {
	my ($roster) = @_;
	my $q = (ref $roster->{'queue'} eq 'ARRAY') ? $roster->{'queue'} : [];
	for my $e (@$q) {
		next unless ref $e eq 'HASH';
		my $th = $e->{'thread'} // '';
		next unless length $th;
		my $cur = eval { &subs::coding_run_current($th) } || {};
		next unless ref $cur eq 'HASH';
		next unless (($cur->{'state'} // '') eq 'awaiting_approval');
		my $pq = ref $cur->{'pending_question'} eq 'HASH' ? $cur->{'pending_question'} : {};
		return $th if scalar keys %$pq;
		my $st = eval { &subs::coding_run_state_load($cur->{'run'} // '') } || {};
		return $th if ref $st eq 'HASH' && ref $st->{'pending_question'} eq 'HASH' && scalar keys %{ $st->{'pending_question'} };
	}
	return '';
}

sub intelligence_team_play_tick {
	my (%opts) = @_;
	my $common = (ref $opts{'repo'} eq 'HASH' && defined $opts{'repo'}->{'common'})
		? "$opts{'repo'}->{'common'}" : (defined $opts{'common'} && !ref $opts{'common'} ? "$opts{'common'}" : _claims_intel_common());
	return 'team play: not a checkout' unless length $common;
	my $now = (defined $opts{'now'} && "$opts{'now'}" =~ /^\d+$/) ? int($opts{'now'}) : time();
	my $tdir = eval { &subs::agent_team_teams_dir($common) } // '';
	return 'team play: no board' unless length $tdir && -d $tdir;
	opendir(my $dh, $tdir) or return 'team play: no board';
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	my (@filled, @stopped, @paused);
	for my $name (@names) {
		my $roster = eval { &subs::agent_team_read_json("$tdir/$name") };
		next unless ref $roster eq 'HASH';
		my $p = (ref $roster->{'play'} eq 'HASH') ? $roster->{'play'} : {};
		next unless $p->{'active'};
		my $tid = $roster->{'id'} // '';
		next unless length $tid;
		my $until = int($p->{'until'} || 0);
		if ($until > 0 && $now >= $until) {
			eval { &subs::agent_team_play_set($common, $tid, clear => 1) };
			push @stopped, $tid;
			next;
		}
		# A job paused on a question to the person holds the team: continuous
		# play starts no new agent until the answer is in.
		my $waiting = _team_play_question_wait($roster);
		if (length $waiting) {
			push @paused, { team => $tid, conversation => $waiting, reason => 'waiting for the person\'s answer' };
			next;
		}
		my $conc = int($p->{'concurrency'} || 1);
		$conc = 1 if $conc < 1;
		my $live = _team_play_live($roster);
		my $slots = $conc - $live;
		next if $slots <= 0;
		my $ans = eval {
			&intelligence_claim_team_play($tid,
				concurrency => $slots, keep_window => 1, common => $common,
				(defined $opts{'source'} ? (source => $opts{'source'}) : ()),
				(defined $opts{'host'} ? (host => $opts{'host'}) : ()))
		};
		if (ref $ans eq 'HASH' && @{ $ans->{'started'} || [] }) {
			push @filled, { team => $tid, started => scalar @{ $ans->{'started'} },
				started_ids => [ map { $_->{'id'} } @{ $ans->{'started'} } ], slots => $slots };
			eval { &Websocket::send('server', { agent_claims => 'changed' }) } if defined &Websocket::send;
		}
	}
	return { ok => 1, filled => \@filled, stopped => \@stopped, paused => \@paused,
		(@filled ? (summary => 'team play: ' . scalar(@filled) . ' team(s) refilled') : ()) };
}

# Link a coding conversation started from Prompt to Agent to its slice once the
# person sends it. Unlike intelligence_claim_thread_start this queues no run -
# the coding chat already did - so it only records the thread and host, stores
# the prompt and moves an unfinished slice to planning. An existing different
# thread is left alone and returned, so a concurrent Send wins.
# The claim-board agent id a Coding thread for this conversation uses: the
# same value its tool shells carry (coding-agent/<thread privacy scope>,
# Domain/Coding.pm). A slice linked to a Prompt to Agent or slice conversation
# records this owner, so the thread's own claim and job take are not refused as
# someone else's job.
sub _claim_thread_agent {
	my ($conversation) = @_;
	my $conv = defined $conversation && !ref $conversation ? "$conversation" : '';
	$conv =~ s/[^A-Za-z0-9_-]//g;
	my $name = length $conv ? $conv : 'coding';
	my $scope = eval { &subs::coding_privacy_scope($conv) };
	if (!defined $scope || ref $scope || !length $scope) {
		$scope = eval { &subs::privacy_scope_for_thread('coding', $name) };
	}
	if (!defined $scope || ref $scope || !length $scope) {
		require Digest::SHA;
		$scope = substr(Digest::SHA::sha256_hex("jawnos-coding-scope\0" . $name), 0, 32);
	}
	return length $scope ? "coding-agent/$scope" : 'prompt-to-agent';
}

sub intelligence_claim_thread_link {
	my ($id, %opts) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $id =~ /^\d{1,12}$/;
	my $conversation = defined $opts{'conversation'} && !ref $opts{'conversation'} ? "$opts{'conversation'}" : '';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	return { ok => 0, id => $id, error => 'a conversation name is required' } unless length $conversation;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH' && ref $opts{'detail'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		if (length $host) {
			my %p = ( id => $id, conversation => $conversation );
			for my $k (qw(host prompt agent)) {
				$p{$k} = $opts{$k} if defined $opts{$k} && !ref $opts{$k} && length $opts{$k};
			}
			return $_claim_relay->($host, 'link', \%p, \%opts);
		}
	}
	my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
	return { ok => 0, id => $id, error => 'The job board is not in a git checkout.' } unless $repo;
	my $detail = ref $opts{'detail'} eq 'HASH' ? $opts{'detail'} : &intelligence_claim_job($id);
	return { ok => 0, id => $id, error => ($detail->{'error'} // 'could not read the job') }
		unless ref $detail eq 'HASH' && $detail->{'ok'};
	my $job = (ref $detail->{'job'} eq 'HASH') ? $detail->{'job'} : {};
	my $existing = $job->{'thread'} // '';
	if (length $existing && $existing ne $conversation) {
		return { ok => 1, id => $id, conversation => $existing,
			host => ($job->{'host'} // 'local'), existing => 1, linked => 0 };
	}
	my $host = defined $opts{'host'} && !ref $opts{'host'} ? "$opts{'host'}" : '';
	$host =~ s/^\s+|\s+$//g;
	$host = 'local' unless length $host;
	my $prompt = defined $opts{'prompt'} && !ref $opts{'prompt'} ? "$opts{'prompt'}" : '';
	$prompt =~ s/^\s+|\s+$//g;
	$prompt = substr($prompt, 0, 16000);
	my $agent = (defined $opts{'agent'} && !ref $opts{'agent'} && length $opts{'agent'}) ? "$opts{'agent'}" : &_claim_thread_agent($conversation);
	my @warnings;
	my ($lrc, $lout, $lerr) = $_job_exec->($repo, 'link', '--id', $id, '--thread', $conversation, '--host', $host, '--json');
	my $lans = eval { decode_json($lout) };
	if ($lrc != 0 || ref $lans ne 'HASH' || !$lans->{'ok'}) {
		$lerr =~ s/\s+$// if defined $lerr;
		return { ok => 0, id => $id, error => 'could not link the job: ' . (length($lerr // '') ? $lerr : (length($lout // '') ? $lout : "exit $lrc")) };
	}
	if (length $prompt) {
		my (undef, $uout, $uerr) = $_job_exec->($repo, 'update', '--id', $id, '--prompt', $prompt, '--json');
		my $uans = eval { decode_json($uout) };
		push @warnings, 'could not store the prompt' if ref $uans ne 'HASH' || !$uans->{'ok'};
	}
	my $status = lc($job->{'status'} // 'open');
	if ($status ne 'done') {
		my ($src, $sout, $serr) = $_job_exec->($repo, 'status', '--id', $id, '--status', 'planning', '--agent', $agent, '--json');
		my $sans = eval { decode_json($sout) };
		push @warnings, 'could not move the job to planning' if $src != 0 || ref $sans ne 'HASH' || !$sans->{'ok'};
	}
	return {
		ok => 1, id => $id, conversation => $conversation, host => $host, linked => 1,
		(@warnings ? (warning => join('; ', @warnings)) : ()),
	};
}

# List the ready and blocked direct children of a roadmap job, with the
# reviewable prompt for every ready slice.
sub intelligence_claim_ready_slices {
	my ($parent_id, %opts) = @_;
	$parent_id = '' unless defined $parent_id && !ref $parent_id;
	$parent_id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $parent_id =~ /^\d{1,12}$/;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH' && ref $opts{'detail'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		return $_claim_relay->($host, 'ready', { id => $parent_id }, \%opts) if length $host;
	}
	my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my ($rc, $out, $err) = $_job_exec->($repo, 'ready', '--parent', $parent_id, '--json');
	my $ans = eval { decode_json($out) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'}) {
		$err =~ s/\s+$// if defined $err;
		return { ok => 0, error => (length($err // '') ? $err : (length($out // '') ? $out : 'could not read ready slices')) };
	}
	my $pdetail = ref $opts{'detail'} eq 'HASH' ? $opts{'detail'} : &intelligence_claim_job($parent_id);
	my $pjob = (ref $pdetail eq 'HASH' && ref $pdetail->{'job'} eq 'HASH') ? $pdetail->{'job'} : {};
	my @anc = grep { ref $_ eq 'HASH' } @{ (ref $pdetail eq 'HASH' && ref $pdetail->{'ancestors'} eq 'ARRAY') ? $pdetail->{'ancestors'} : [] };
	push @anc, { id => ($pjob->{'id'} // $parent_id), title => ($pjob->{'title'} // ''), status => ($pjob->{'status'} // 'open') };
	my (@ready, @blocked);
	for my $j (@{ (ref $ans->{'jobs'} eq 'ARRAY') ? $ans->{'jobs'} : [] }) {
		next unless ref $j eq 'HASH';
		my @blockers = grep { ref $_ eq 'HASH' } @{ (ref $j->{'blockers'} eq 'ARRAY') ? $j->{'blockers'} : [] };
		if (!$j->{'ready'}) {
			push @blocked, {
				id => $_claim_text->($j->{'id'}), title => $_claim_text->($j->{'title'}),
				status => $_claim_text->($j->{'status'}), blockers => \@blockers,
			};
			next;
		}
		my %child = (
			id => $_claim_text->($j->{'id'}), title => $_claim_text->($j->{'title'}),
			status => 'open', body => $_claim_block->($j->{'body'}, 2000),
			acceptance => $_claim_block->($j->{'acceptance'}, 1000),
			verify => [ map { $_claim_text->($_) } grep { defined && !ref } @{ (ref $j->{'verify'} eq 'ARRAY') ? $j->{'verify'} : [] } ],
			paths => [ map { $_claim_text->($_) } grep { defined && !ref } @{ (ref $j->{'paths'} eq 'ARRAY') ? $j->{'paths'} : [] } ],
			source_ref => $_claim_text->($j->{'source_ref'}),
			depends_on => [ map { $_claim_text->($_) } grep { defined && !ref } @{ (ref $j->{'depends_on'} eq 'ARRAY') ? $j->{'depends_on'} : [] } ],
			children => [],
		);
		my $cdetail = { ok => 1, id => $child{'id'}, job => \%child, ancestors => \@anc };
		push @ready, {
			id => $child{'id'}, title => $child{'title'},
			prompt => $_claim_prompt_build->($cdetail),
			paths => $child{'paths'},
		};
	}
	return { ok => 1, id => $parent_id, ready => \@ready, blocked => \@blocked };
}

# Start the selected ready slices after the person reviews their prompts. Each
# start re-enters intelligence_claim_thread_start, so dependencies and path
# overlaps are checked again against the slices started moments before.
sub intelligence_claim_ready_start {
	my ($parent_id, $raw, %opts) = @_;
	$parent_id = '' unless defined $parent_id && !ref $parent_id;
	$parent_id =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'job id is required' } unless $parent_id =~ /^\d{1,12}$/;
	my $list = ref $raw eq 'ARRAY' ? $raw : (ref $raw eq 'HASH' && ref $raw->{'slices'} eq 'ARRAY' ? $raw->{'slices'} : undef);
	return { ok => 0, error => 'slices must be a JSON list' } unless ref $list eq 'ARRAY';
	return { ok => 0, error => 'no slices selected' } unless @$list;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH' && ref $opts{'detail'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		if (length $host) {
			my %p = ( id => $parent_id, slices => encode_json($list) );
			for my $k (qw(source host team agent)) {
				$p{$k} = $opts{$k} if defined $opts{$k} && !ref $opts{$k} && length $opts{$k};
			}
			if (ref $opts{'config'} eq 'HASH') {
				for my $k (qw(model thinking thinking_level folder access auto_approve)) {
					$p{$k} = $opts{'config'}->{$k} if defined $opts{'config'}->{$k};
				}
			}
			return $_claim_relay->($host, 'ready_start', \%p, \%opts);
		}
	}
	my $repo = ref $opts{'repo'} eq 'HASH' ? $opts{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my $pdetail = ref $opts{'detail'} eq 'HASH' ? $opts{'detail'} : &intelligence_claim_job($parent_id);
	return { ok => 0, error => ($pdetail->{'error'} // 'could not read the parent job') }
		unless ref $pdetail eq 'HASH' && $pdetail->{'ok'};
	my $pjob = (ref $pdetail->{'job'} eq 'HASH') ? $pdetail->{'job'} : {};
	my %child = map { ($_->{'id'} // '') => $_ } grep { ref $_ eq 'HASH' } @{ (ref $pjob->{'children'} eq 'ARRAY') ? $pjob->{'children'} : [] };
	my @anc = grep { ref $_ eq 'HASH' } @{ (ref $pdetail->{'ancestors'} eq 'ARRAY') ? $pdetail->{'ancestors'} : [] };
	push @anc, { id => ($pjob->{'id'} // $parent_id), title => ($pjob->{'title'} // ''), status => ($pjob->{'status'} // 'open') };
	my (@started, @failed);
	for my $item (@$list) {
		next unless ref $item eq 'HASH';
		my $sid = defined $item->{'id'} && !ref $item->{'id'} ? "$item->{'id'}" : '';
		$sid =~ s/^\s+|\s+$//g;
		my $kid = $sid =~ /^\d+$/ ? sprintf('%08d', $sid) : $sid;
		if (!length $kid || !exists $child{$kid}) {
			push @failed, { id => $kid, title => '', error => 'not a child of this job' };
			next;
		}
		my $c = $child{$kid};
		my $cdetail = { ok => 1, id => $kid, job => $c, ancestors => \@anc };
		my %call = %opts;
		delete $call{'detail'};
		$call{'detail'} = $cdetail;
		my $p = defined $item->{'prompt'} && !ref $item->{'prompt'} ? "$item->{'prompt'}" : '';
		$p =~ s/^\s+|\s+$//g;
		if (length $p) { $call{'prompt'} = $p; } else { delete $call{'prompt'}; }
		my $res = &intelligence_claim_thread_start($kid, %call);
		if (ref $res eq 'HASH' && $res->{'ok'}) {
			push @started, {
				id => $kid, title => ($c->{'title'} // ''),
				conversation => ($res->{'conversation'} // ''), host => ($res->{'host'} // 'local'),
				run => ($res->{'run'} // ''), existing => ($res->{'existing'} ? 1 : 0),
				queued => ($res->{'queued'} ? 1 : 0),
				($res->{'team'} ? (team => $res->{'team'}) : ()),
			};
		}
		else {
			push @failed, { id => $kid, title => ($c->{'title'} // ''), error => ((ref $res eq 'HASH' && $res->{'error'}) || 'could not start') };
		}
	}
	return {
		ok => (@failed ? 0 : 1), id => $parent_id,
		started => \@started, failed => \@failed,
		(@failed ? (error => 'one or more slices could not start') : ()),
	};
}

# Report a bug or request a feature from the IDE Claims pane. The job board
# script remains the only writer: the report becomes an ordinary job labelled
# bug or feature plus priority-<key>, so the Progress priority filter and the
# Priority sort can order it. A chosen team is queued through the same
# Assign to team path; the job is posted either way and a failed queue is
# returned as team_error. Similar jobs are returned as a hint, not a block.
sub intelligence_claim_job_report {
	my (%p) = @_;
	my $trim = sub {
		my ($v) = @_;
		return '' unless defined $v && !ref $v;
		$v = "$v";
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $type = lc $trim->($p{'type'} // $p{'kind'});
	$type = 'feature' if $type eq 'request' || $type eq 'feature_request';
	return { ok => 0, error => 'type must be bug or feature' }
		unless $type eq 'bug' || $type eq 'feature';
	my $title = $trim->($p{'title'});
	$title =~ s/\s+/ /g;
	return { ok => 0, error => 'a title is required' } unless length $title;
	return { ok => 0, error => 'the title is too long (200 characters max)' } if length($title) > 200;
	my $body = $_claim_text->(defined $p{'body'} ? $p{'body'} : ($p{'details'} // ''), 12000);
	my $priority = lc $trim->($p{'priority'});
	$priority = 'normal' if !length $priority || $priority eq 'medium';
	return { ok => 0, error => 'priority must be low, normal, high or critical' }
		unless $priority =~ /^(?:low|normal|high|critical)$/;
	my $team = $trim->($p{'team'});
	my $repo = ref $p{'repo'} eq 'HASH' ? $p{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	if (length $team) {
		my $tl = intelligence_claim_team_list(repo => $repo);
		my %have = map { ($_->{'id'} // '') => 1 } @{ (ref $tl eq 'HASH' ? ($tl->{'teams'} || []) : []) };
		return { ok => 0, error => "no team $team" } unless $have{$team};
	}
	my $agent = defined $p{'agent'} && length $p{'agent'} ? $trim->($p{'agent'}) : 'owner';
	my ($rc, $out, $err) = $_job_exec->($repo, 'post', '--json',
		'--agent', $agent, '--title', $title, '--body', $body,
		'--label', $type, '--label', "priority-$priority");
	$err =~ s/\s+$// if defined $err;
	my $ans = eval { decode_json($out) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'} || ref $ans->{'job'} ne 'HASH') {
		return { ok => 0, error => (length($err // '') ? $err : (length($out // '') ? $out : 'could not post the report')) };
	}
	my $job = $ans->{'job'};
	my $id = $job->{'id'} // '';
	my @labels = @{ (ref $job->{'labels'} eq 'ARRAY') ? $job->{'labels'} : [] };
	my ($queued, $team_error);
	if (length $team && length $id) {
		my $q = eval { &intelligence_claim_team_queue($team, $id, repo => $repo, from => $agent) };
		if (ref $q eq 'HASH' && $q->{'ok'}) { $queued = 1; }
		else { $team_error = (ref $q eq 'HASH' && $q->{'error'}) ? $q->{'error'} : 'could not assign the job to the team'; }
	}
	return {
		ok => 1,
		id => $id,
		title => ($job->{'title'} // $title),
		type => $type,
		priority => $priority,
		labels => \@labels,
		job => $job,
		similar => (ref $ans->{'similar'} eq 'ARRAY' ? $ans->{'similar'} : []),
		(length $team ? (team => $team) : ()),
		(length $team && $queued ? (queued => 1) : ()),
		(defined $team_error ? (team_error => $team_error) : ()),
	};
}

# Triage one team feedback record from the Teams pill: open, addressed or
# dismissed, with an optional linked job id. The feedback store owns the file.
sub intelligence_claim_feedback_status {
	my ($fid, %p) = @_;
	my $repo = ref $p{'repo'} eq 'HASH' ? $p{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The claim board is not in a git checkout.' } unless $repo;
	my $from = (defined $p{'from'} && !ref $p{'from'} && length "$p{'from'}") ? "$p{'from'}" : 'owner';
	my ($rec, $err) = subs::agent_team_feedback_status($repo->{'common'}, $fid,
		status => (defined $p{'status'} ? $p{'status'} : ''), from => $from,
		(defined $p{'job'} && !ref $p{'job'} && length "$p{'job'}" ? (job => $p{'job'}) : ()));
	return { ok => 0, error => $err } if $err;
	return {
		ok => 1, id => ($rec->{'id'} // ''), status => ($rec->{'status'} // ''),
		job => ($rec->{'job'} // ''), feedback => $rec,
	};
}

# Promote one team feedback record to an ordinary board job (agent_jobs.pl is
# the only job writer) and mark it addressed with the job id linked.
sub intelligence_claim_feedback_promote {
	my ($fid, %p) = @_;
	my $repo = ref $p{'repo'} eq 'HASH' ? $p{'repo'} : $_claim_repo->();
	return { ok => 0, error => 'The claim board is not in a git checkout.' } unless $repo;
	my $from = (defined $p{'from'} && !ref $p{'from'} && length "$p{'from'}") ? "$p{'from'}" : 'owner';
	my ($res, $err) = subs::agent_team_feedback_promote($repo->{'common'}, $fid,
		common => $repo->{'common'}, root => $repo->{'root'}, from => $from,
		queue => ($p{'queue'} ? 1 : 0));
	return { ok => 0, error => $err } if $err;
	return {
		ok => 1, id => ($res->{'feedback'}{'id'} // ''), job => ($res->{'job'} // ''),
		created => ($res->{'created'} || 0), existing => ($res->{'existing'} ? 1 : 0),
		feedback => $res->{'feedback'}, similar => ($res->{'similar'} || []),
		queued => ($res->{'queued'} ? 1 : 0),
		queue_team => ($res->{'queue_team'} // ''),
		queue_error => ($res->{'queue_error'} // ''),
	};
}

# A job id is the board's 8-digit number. A caller can hand a zero-padded one
# (0000000001) or an unpadded one (1); both name the same job, so normalize
# before the script's own pad_id sees it and before any relay carries it.
my $_claim_job_id = sub {
	my ($id) = @_;
	$id = '' unless defined $id && !ref $id;
	$id =~ s/^\s+|\s+$//g;
	return '' unless $id =~ /^\d{1,12}$/;
	return sprintf('%08d', $id);
};

# A house-side thumb on a job: up or down (none clears it). The job board stays
# the owner of the file and lock; this only runs its vote command.
sub intelligence_claim_job_vote {
	my ($id, $vote, %opts) = @_;
	$id = $_claim_job_id->($id);
	return { ok => 0, error => 'job id is required' } unless length $id;
	$vote = lc(defined $vote && !ref $vote ? "$vote" : '');
	$vote = 'none' if $vote eq '' || $vote eq 'clear';
	return { ok => 0, error => 'vote must be up, down or none' }
		unless $vote eq 'up' || $vote eq 'down' || $vote eq 'none';
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		return $_claim_relay->($host, 'vote', { id => $id, vote => $vote }, \%opts) if length $host;
	}
	my $repo = $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my ($rc, $out, $err) = $_job_exec->($repo, 'vote', '--id', $id, '--vote', $vote, '--json');
	my $ans = eval { decode_json($out) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'}) {
		$err =~ s/\s+$// if defined $err;
		return { ok => 0, error => (length($err // '') ? $err : (length($out // '') ? $out : 'could not save the vote')) };
	}
	my $job = ref $ans->{'job'} eq 'HASH' ? $ans->{'job'} : {};
	return { ok => 1, id => ($job->{'id'} // $id), vote => ($job->{'vote'} // 'none') };
}

# Remove a job from the shared board (the person's trash can). The board script
# keeps the id from being reused for the next posted job.
sub intelligence_claim_job_delete {
	my ($id, %opts) = @_;
	$id = $_claim_job_id->($id);
	return { ok => 0, error => 'job id is required' } unless length $id;
	if (!$opts{'no_relay'} && ref $opts{'repo'} ne 'HASH') {
		my $host = &intelligence_claim_remote_host(claim_host => $opts{'claim_host'});
		return $_claim_relay->($host, 'delete', { id => $id }, \%opts) if length $host;
	}
	my $repo = $_claim_repo->();
	return { ok => 0, error => 'The job board is not in a git checkout.' } unless $repo;
	my ($rc, $out, $err) = $_job_exec->($repo, 'delete', '--id', $id, '--json');
	my $ans = eval { decode_json($out) };
	if ($rc != 0 || ref $ans ne 'HASH' || !$ans->{'ok'}) {
		$err =~ s/\s+$// if defined $err;
		return { ok => 0, error => (length($err // '') ? $err : (length($out // '') ? $out : 'could not remove the job')) };
	}
	my $removed = ref $ans->{'deleted_ids'} eq 'ARRAY' ? $ans->{'deleted_ids'} : [ ($ans->{'deleted'} // $id) ];
	return { ok => 1, id => ($ans->{'deleted'} // $id), removed => $removed };
}

# The Agents pill's claim board, read live. raw is a test seam; a normal call
# reuses the last script answer while the claim files are unchanged and no
# claim has crossed its TTL or lost its worktree. live => 1 also considers the
# relayed snapshot when this machine has no checkout of its own.
sub intelligence_claim_board {
	my (%opts) = @_;
	my $now = (defined $opts{'now'} && $opts{'now'} =~ /^\d+$/) ? int($opts{'now'}) : time;
	my $ttl = $_claim_ttl->($opts{'ttl'});
	my $board;
	if (ref $opts{'raw'} eq 'HASH') {
		my $rdir = (defined $opts{'dir'} && length $opts{'dir'}) ? $opts{'dir'} : '';
		if (!length $rdir) {
			my $rrepo = $_claim_repo->();
			$rdir = (ref $rrepo eq 'HASH' && defined $rrepo->{'dir'}) ? $rrepo->{'dir'} : '';
		}
			my $person = &intelligence_person_messages($rdir, (exists $opts{'person_name'} ? (name => $opts{'person_name'}) : ()));
		my $raw = { %{ $opts{'raw'} }, person_messages => $person->{'messages'}, person_unread => $person->{'unread'}, person_name => $person->{'name'} };
		$board = $_claim_view->($raw, $now, $ttl, $_agent_names_run->($rdir));
	}
	else {
		my $repo = $_claim_repo->();
		if (!$repo) {
			$board = $_claim_view->({ ok => 0, error => 'The claim board is not in a git checkout.' }, $now, $ttl);
		}
		else {
			my $dir = (defined $opts{'dir'} && length $opts{'dir'}) ? $opts{'dir'} : $repo->{'dir'};
			my $token = 'no-dir';
			if (defined $dir && -d $dir) {
				$token = $_claim_token->($dir) . '|' . $_jobs_token->($dir) . '|' . $_teams_token->($dir) . '|' . $_peasants_token->($dir);
			}
			my $entry = $_claim_cache{$dir};
			my $use_cache = 0;
			if (ref $entry eq 'HASH' && ($entry->{'token'} // '') eq $token && ($entry->{'ttl'} // -1) == $ttl) {
				my $expires = $entry->{'expires'} // 0;
				my $wt_ok = 1;
				for my $w ( @{ $entry->{'worktrees'} || [] } ) {
					if (!length $w || !-d $w) { $wt_ok = 0; last; }
				}
				$use_cache = 1 if $now < $expires && $wt_ok;
			}
			my $raw;
			if ($use_cache) {
				$raw = $entry->{'raw'};
			}
			else {
				$raw = $_claim_run->($repo, $ttl);
				$raw = { ok => 0, error => 'The claim board could not be read.' } unless ref $raw eq 'HASH';
				if (ref $raw eq 'HASH') {
					my $jobs_raw = $_job_run->($repo, $dir);
					$raw->{'jobs'} = (ref $jobs_raw eq 'HASH' && ref $jobs_raw->{'jobs'} eq 'ARRAY') ? $jobs_raw->{'jobs'} : [];
						$raw->{'eta_calibration'} = (ref $jobs_raw eq 'HASH' && ref $jobs_raw->{'calibration'} eq 'HASH') ? $jobs_raw->{'calibration'} : {};
						$raw->{'teams'} = &intelligence_team_rows($dir);
						$raw->{'peasants'} = $_peasants_run->($dir);
						$raw->{'team_feedback'} = $_team_feedback_run->($dir);
				}
				my $expires = $now + 60;
				my @wts;
				for my $c ( @{ (ref $raw->{'claims'} eq 'ARRAY') ? $raw->{'claims'} : [] } ) {
					next unless ref $c eq 'HASH';
					my $u = int($c->{'updated'} // $c->{'started'} // 0);
					my $e = $u + $ttl;
					$expires = $e if $e < $expires;
					my $w = $_claim_text->($c->{'worktree'});
					push @wts, $w if length $w;
				}
				$_claim_cache{$dir} = {
					token => $token, ttl => $ttl, raw => $raw,
					expires => $expires, worktrees => \@wts,
				};
			}
			my $person = &intelligence_person_messages($dir, (exists $opts{'person_name'} ? (name => $opts{'person_name'}) : ()));
			my $view_raw = { %$raw, person_messages => $person->{'messages'}, person_unread => $person->{'unread'}, person_name => $person->{'name'} };
			$board = $_claim_view->($view_raw, $now, $ttl, $_agent_names_run->($dir));
		}
	}
	return $_claim_live->($board, \%opts) if $opts{'live'};
	return $board;
}

# Is the claim view actually on screen? A window is in view when its roster
# entry is not hidden and its current section is the claim board: Intelligence
# -> Agents, or the IDE Claims pill (its data-workspace-section).
my $_claim_board_in_view = sub {
	my ($windows) = @_;
	return 0 unless ref $windows eq 'ARRAY';
	for my $w ( @{$windows} ) {
		next unless ref $w eq 'HASH';
		my $visible = lc($w->{'visible'} // '');
		next if $visible eq 'no' || $visible eq '0' || $visible eq 'false';
		my $app = $w->{'app'} // '';
		my $section = lc($w->{'section'} // '');
		return 1 if $app eq 'intelligence' && $section eq 'agents';
		return 1 if $app eq 'ide' && $section eq 'claims';
	}
	return 0;
};

# Which machines have the claim board on screen? Each machine's workspace
# roster carries its current sub-screen, so this reads the house rosters and
# returns the signatorials with an intelligence window on agents or an IDE
# window on its Claims pill.
sub intelligence_claim_board_targets {
	my (%opts) = @_;
	my $house = ref $opts{'house'} eq 'HASH' ? $opts{'house'} : (eval { &subs::workspace_house_read() } || {});
	my $self = lc($_claim_text->(defined $opts{'self'} ? $opts{'self'} : (eval { &subs::signatorial_designer() } || '')));
	my $now = (defined $opts{'now'} && $opts{'now'} =~ /^\d+$/) ? int($opts{'now'}) : (eval { &subs::rightNow() } || time * 1000);
	my $stale_cut = $now - 15 * 60 * 1000;
	my %seen;
	for my $desk ( @{ (ref $house->{'workspaces'} eq 'ARRAY') ? $house->{'workspaces'} : [] } ) {
		next unless ref $desk eq 'HASH';
		my $rosters = ref $desk->{'rosters'} eq 'ARRAY' ? $desk->{'rosters'} : [];
		if (@{$rosters}) {
			for my $r ( @{$rosters} ) {
				next unless ref $r eq 'HASH';
				my $sig = $_claim_text->($r->{'signatorial'});
				next unless length $sig && $sig ne $self;
				my $updated = $r->{'updated'} // 0;
				next if $updated && $updated =~ /^\d+$/ && $updated < $stale_cut;
				$seen{$sig} = 1 if $_claim_board_in_view->($r->{'windows'});
			}
		}
		else {
			my $host = $_claim_text->($desk->{'host'});
			next unless length $host && $host ne $self;
			$seen{$host} = 1 if $_claim_board_in_view->($desk->{'windows'});
		}
	}
	return [ sort keys %seen ];
}

# Does this machine's own roster have the claim view in view? The watcher uses
# it to skip the board read and its local nudge when no screen shows it.
my $_claim_board_self_view = sub {
	my (%opts) = @_;
	my $house = ref $opts{'house'} eq 'HASH' ? $opts{'house'} : (eval { &subs::workspace_house_read() } || {});
	my $self = lc($_claim_text->(defined $opts{'self'} ? $opts{'self'} : (eval { &subs::signatorial_designer() } || '')));
	return 0 unless length $self;
	for my $desk ( @{ (ref $house->{'workspaces'} eq 'ARRAY') ? $house->{'workspaces'} : [] } ) {
		next unless ref $desk eq 'HASH';
		my $rosters = ref $desk->{'rosters'} eq 'ARRAY' ? $desk->{'rosters'} : [];
		if (@{$rosters}) {
			for my $r ( @{$rosters} ) {
				next unless ref $r eq 'HASH';
				my $sig = lc($_claim_text->($r->{'signatorial'}));
				return 1 if length $sig && $sig eq $self && $_claim_board_in_view->($r->{'windows'});
			}
		}
		else {
			my $host = lc($_claim_text->($desk->{'host'}));
			return 1 if length $host && $host eq $self && $_claim_board_in_view->($desk->{'windows'});
		}
	}
	return 0;
};

# Store a board another machine relayed here for this machine's open Agents
# pills. The payload is the shaped board, so a screen without the checkout can
# draw it without fetching anything from the source machine.
sub intelligence_claim_board_accept {
	my ($board, $source, $path) = @_;
	return { ok => 0, error => 'no claim board' } unless ref $board eq 'HASH';
	return { ok => 0, error => 'not a claim board' }
		unless ref $board->{'active'} eq 'ARRAY' && ref $board->{'stale'} eq 'ARRAY';
	my $src = defined $source ? $_claim_text->($source) : '';
	my $saved = $_claim_remote_write->($board, $src, $path);
	return { ok => 0, error => 'could not store the claim board' } unless $saved;
	return { ok => 1, signature => ($board->{'signature'} // ''), source => $src };
}

my %_claim_watch_sent;

# Signed POST to one machine's claims_peer route, the same rail remote_relay
# uses for its manual deliveries.
my $_claim_peer_post = sub {
	my ($sig, $params) = @_;
	return 0 unless defined $sig && length $sig;
	my $rows = eval { &subs::remote_machine_lister({ signatorial => $sig }) } || [];
	$rows = [ $rows ] if ref $rows eq 'HASH';
	my ($rm) = grep { ref $_ eq 'HASH' && (($_->{'signatorial'} // '') eq $sig) } @{$rows};
	return 0 unless $rm;
	my $peer = eval { &subs::remote_useragent_maker({ rm => $rm, signatorial => $sig }) };
	return 0 unless ref $peer eq 'HASH' && $peer->{'ua'} && $peer->{'manager'};
	my $res = eval {
		$peer->{'ua'}->inactivity_timeout(5)->post(
			$peer->{'manager'} . '/manager/intelligence/claims_peer' => form => $params
		)->result
	};
	my $answer = ($res && eval { $res->is_success }) ? eval { decode_json($res->body || '') } : undef;
	return 1 if ref $answer eq 'HASH' && $answer->{'ok'};
	# No direct route answered; let another house machine carry the board over
	# the hop rail, which is the same fallback remote_relay uses.
	my ($hres) = eval {
		&subs::peer_hop_call($rm, {
			method => 'POST',
			path => '/manager/intelligence/claims_peer',
			params => $params,
			timeout => 8,
		})
	};
	$answer = ($hres && eval { $hres->is_success }) ? eval { decode_json($hres->body || '') } : undef;
	return (ref $answer eq 'HASH' && $answer->{'ok'}) ? 1 : 0;
};

# The watcher state says whether this machine has ever been the board's source,
# so a laptop with an empty checkout never pushes an empty board over the real one.
my $_claim_watch_state_read = sub {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return {};
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	my $data = eval { decode_json($raw) };
	return ref $data eq 'HASH' ? $data : {};
};

my $_claim_watch_state_write = sub {
	my ($path, $state) = @_;
	my ($dir) = $path =~ m{^(.*)/[^/]+$};
	eval { make_path($dir) } if defined $dir && length $dir && !-d $dir;
	my $json = eval { JSON::PP->new->utf8->canonical->encode($state || {}) };
	return 0 unless defined $json;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh $json;
	close($fh) or do { unlink $tmp; return 0 };
	return rename($tmp, $path) ? 1 : 0;
};

# The five-second utility tick: watch the board on the machine with the checkout
# and relay a change only to machines whose workspace roster shows the Agents
# pill or the IDE Claims pill open. A target that opens the pill later receives
# the current board on the next tick. A local websocket nudge refreshes this
# machine's own screens.
sub intelligence_claim_watch_tick {
	my (%opts) = @_;
	# Only the designated coding box (the landing authority) reads the board and
	# relays it; a phone, tablet or other peer takes the signed relay push, so it
	# skips the watcher before the two-scan house roster read on every tick. A
	# caller handing in a board (the test seam) skips this gate too.
	unless (ref $opts{'board'} eq 'HASH') {
		my $kind = eval { &subs::device_setter() } // '';
		return 'claim board: not a computer or server' unless &subs::qa_device_kind_eligible($kind);
		my $authority = eval { &subs::land_queue_authority() };
		return 'claim board: not the coding box'
			unless ref $authority eq 'HASH' && $authority->{'ok'} && $authority->{'local'};
	}
	my $self = defined $opts{'self'} ? $opts{'self'} : (eval { &subs::signatorial_designer() } || '');
	my $house = ref $opts{'house'} eq 'HASH' ? $opts{'house'} : (eval { &subs::workspace_house_read() } || {});
	my %gate = (self => $self, house => $house);
	my $targets = ref $opts{'targets'} eq 'ARRAY' ? $opts{'targets'} : intelligence_claim_board_targets(%gate);
	my $local_view = exists $opts{'local_view'} ? ($opts{'local_view'} ? 1 : 0)
		: $_claim_board_self_view->(%gate);
	# The board is only needed while someone is looking at the claim view: no
	# view open means no board read, no relay and no local nudge.
	return 'claim board: not in view' unless $local_view || (ref $targets eq 'ARRAY' && @{$targets});
	my $board = ref $opts{'board'} eq 'HASH' ? $opts{'board'} : (eval { intelligence_claim_board() } || { ok => 0 });
	return 'claim board: not a checkout' unless $board->{'ok'};
	my $state_path = (defined $opts{'state_path'} && length $opts{'state_path'})
		? $opts{'state_path'} : &subs::home('~/.president/intelligence_claim_watch.json');
	my $state = $_claim_watch_state_read->($state_path);
	my $has = ((ref $board->{'active'} eq 'ARRAY' && @{ $board->{'active'} })
		|| (ref $board->{'stale'} eq 'ARRAY' && @{ $board->{'stale'} })) ? 1 : 0;
	my $source = ($has || $state->{'source'}) ? 1 : 0;
	return 'claim board: idle' unless $source;
	my $sig = $board->{'signature'} // '';
	my $changed = (($state->{'signature'} // '') ne $sig) ? 1 : 0;
	my %is_target = map { ($_ => 1) } grep { defined && length } @{$targets};
	delete $_claim_watch_sent{$_} for grep { !$is_target{$_} } keys %_claim_watch_sent;
	my $send = ref $opts{'send'} eq 'CODE' ? $opts{'send'} : $_claim_peer_post;
	# The claim board's pulse/lease summary rides the same live frame: each
	# active claim's phase and remaining lease, so a listening agent or team
	# surface can see a claim whose pulse stopped without a second board fetch.
	my @leases;
	for my $c ( @{ (ref $board->{'active'} eq 'ARRAY') ? $board->{'active'} : [] } ) {
		next unless ref $c eq 'HASH';
		# A legacy claim (no lease fields) is not reported as a lease: the frame
		# carries only claims that pulsed or had a landing/working lease.
		next unless length($_claim_text->($c->{'phase'}));
		push @leases, {
			id => ($c->{'id'} // ''),
			agent => ($c->{'agent'} // ''),
			task => ($c->{'task'} // ''),
			phase => ($c->{'phase'} // 'working'),
			pulse_age => ($c->{'pulse_age'} // 0) + 0,
			lease_ttl => ($c->{'lease_ttl'} // 0) + 0,
			lease_remaining => ($c->{'lease_remaining'} // 0) + 0,
		};
	}
	my $notify = ref $opts{'notify'} eq 'CODE' ? $opts{'notify'} : sub {
		my $frame = { agent_claims => 'changed', signature => $_[0] };
		$frame->{'claim_leases'} = \@leases if @leases;
		eval { &Websocket::send('server', $frame) };
		return 1;
	};
	my $board_json = JSON::PP->new->utf8->canonical->encode($board);
	my @sent;
	for my $target ( sort keys %is_target ) {
		next if exists $_claim_watch_sent{$target} && $_claim_watch_sent{$target} eq $sig;
		my $ok = $send->($target, {
			signatorial => $self,
			source_signatorial => $self,
			board => $board_json,
			signature => $sig,
		});
		if ($ok) { $_claim_watch_sent{$target} = $sig; push @sent, $target; }
	}
	if ($changed || @sent) { $notify->($sig); }
	$_claim_watch_state_write->($state_path, { source => 1, signature => $sig, updated => time });
	return 'claim board: ' . scalar(@{ $board->{'active'} || [] }) . ' active, '
		. ($changed ? 'changed' : 'unchanged')
		. (@sent ? ', sent to ' . scalar(@sent) : '');
}

# The Evaluations panel: one row per app that carries any evaluation setting
# (a cadence, a run, headlines, a report or a depth), plus the whole house first.
# It reads the schedules once for every scope rather than asking Minion once per
# app, and takes the last-run record from the scope's evaluation_runs. The table
# is alphabetical after the house row, which is where a person looks for an app.
sub intelligence_evaluations {
	my $now = &subs::rightNow();
	my $key7 = $_minute_key->($now - 7 * 86400000);
	my $key30 = $_minute_key->($now - 30 * 86400000);

	my $setting_rows = $_rows->(
		"select distinct app from settings where "
		. "(setting like 'evaluation%' or setting like 'nightly_evaluation%')"
		. " and app is not null and app != '' and app != 'global'"
	);
	my %scope = ( '__president' => 1, '__clothesline' => 1 );
	foreach my $r ( @{$setting_rows} ) {
		my $app = $r->{'app'};
		$scope{$app} = 1 if defined $app && length $app;
	}

	# One Minion read for every schedule, keyed by name.
	my %next;
	my $listed = eval { &subs::minion_grabber()->list_schedules(0, 1000) } || {};
	my $schedules = (ref $listed eq 'HASH' && ref $listed->{'schedules'} eq 'ARRAY') ? $listed->{'schedules'} : [];
	foreach my $s ( @{$schedules} ) {
		next unless ref $s eq 'HASH';
		my $name = $s->{'name'} // '';
		$next{$name} = $s->{'next_run'} if defined $s->{'next_run'};
	}

	# Evaluation tokens by scope, where the ledger carries the app column.
	my %tokens;
	my $token_rows = $_rows->(
		'select app, '
		. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t7, '
		. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t30 '
		. 'from ai_spend where role = ? and app is not null and app != ? group by app',
		$key7, $key30, 'eval_assistant', '',
	);
	foreach my $r ( @{$token_rows} ) {
		my $app = $r->{'app'} // '';
		next unless length $app;
		# An app whose evaluation-assistant calls are in the ledger is a scope
		# even when the settings rows that name a cadence were lost or never
		# written: the spend itself says the scope exists.
		$scope{$app} = 1;
		$tokens{$app} = { t7 => $_num->($r->{'t7'}), t30 => $_num->($r->{'t30'}) };
	}
	# A ledger without the app column answers no per-scope split; the whole
	# house's evaluation traffic still has a home under the house row.
	if (!keys %tokens) {
		my $whole = $_rows->(
			'select '
			. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t7, '
			. 'sum(case when minute >= ? then tokens_in + tokens_out else 0 end) as t30 '
			. 'from ai_spend where role = ?',
			$key7, $key30, 'eval_assistant',
		)->[0] || {};
		if ($_num->($whole->{'t7'}) || $_num->($whole->{'t30'})) {
			$tokens{'__president'} = { t7 => $_num->($whole->{'t7'}), t30 => $_num->($whole->{'t30'}) };
		}
	}

	my @out;
	foreach my $app ( sort keys %scope ) {
		my $cadence = eval { &subs::evaluation_cadence($app) } || 'off';
		my $days = eval { &subs::nightly_evaluation_days($app) } || [];
		# A blank legacy value means every day, and a literal none means no day.
		# The picker must show those truths too, or a blank setting would look like
		# an empty week while the cron still ran nightly.
		my $raw_days = eval { &subs::setting_grabber({ app => $app, setting => 'nightly_evaluation_days' }) };
		my $days_none = (defined $raw_days && $raw_days =~ /^\s*none\s*$/i) ? 1 : 0;
		my @day_list = grep { /^[0-6]$/ } @{ ref $days eq 'ARRAY' ? $days : [] };
		my $days_all = (!$days_none && (!@day_list || @day_list == 7)) ? 1 : 0;
		@day_list = ( 0 .. 6 ) if $days_all;

		my $runs = [];
		my $raw = eval { &subs::setting_grabber({ app => $app, setting => 'evaluation_runs' }) };
		if (defined $raw && length $raw) {
			my $decoded = eval { decode_json($raw) };
			$runs = (ref $decoded eq 'ARRAY') ? $decoded : [];
		}
		my $last = (ref $runs->[0] eq 'HASH') ? $runs->[0] : {};
		my $last_at = $last->{'timestamp'} // $last->{'at'};

		my $runs_30d = 0;
		foreach my $run ( @{$runs} ) {
			next unless ref $run eq 'HASH';
			my $at = $run->{'timestamp'} // $run->{'at'};
			next unless defined $at && $at =~ /^\d+$/ && $at >= $now - 30 * 86400000;
			$runs_30d++;
		}

		my $token = $tokens{$app} || { t7 => 0, t30 => 0 };
		my $last_tokens = defined $last->{'tokens'} ? $_num->($last->{'tokens'}) : 0;
		my $avg = $runs_30d > 0 ? $token->{'t30'} / $runs_30d : 0;

		# The primary state a row wears; at most one filter pill matches it.
		my %interval = ( hourly => 3600 * 1000, daily => 86400 * 1000, weekly => 7 * 86400000, monthly => 30 * 86400000, yearly => 365 * 86400000 );
		my $state = 'idle';
		if ($cadence eq 'each_run') {
			$state = 'on_demand';
		}
		elsif ($cadence ne 'off') {
			my $span = $interval{$cadence} || 0;
			if ($span > 0 && defined $last_at && $last_at =~ /^\d+$/ && $now - $last_at <= 2 * $span) {
				$state = 'active';
			}
			else {
				$state = 'scheduled';
			}
		}

		my $next_run = $next{ 'nightly_evaluation_' . $app };

		push @out, {
			scope          => $app,
			label          => ($app eq '__president') ? 'Whole house' : ($app eq '__clothesline' ? 'The clothesline' : $app),
			sort_name      => ($app eq '__president' || $app eq '__clothesline') ? '' : lc(&subs::format_name($app)),
			cadence        => $cadence,
			days           => \@day_list,
			days_all       => $days_all,
			days_none      => $days_none,
			next_run       => (defined $next_run && $next_run =~ /^\d+$/) ? $next_run + 0 : undef,
			next_run_text  => (defined $next_run && $next_run =~ /^\d+$/) ? $_time_text->($next_run * 1000) : '',
			last_run       => {
				at       => (defined $last_at && $last_at =~ /^\d+$/) ? $last_at + 0 : undef,
				at_text  => $_time_text->($last_at),
				outcome  => $last->{'outcome'} // '',
				machine  => $last->{'machine'} // '',
				model    => $last->{'model'} // '',
				note     => $last->{'note'} // '',
				tokens   => $last_tokens,
			},
			tokens_7d      => $token->{'t7'},
			tokens_30d     => $token->{'t30'},
			last_run_tokens => $last_tokens,
			avg_per_run    => $avg,
			runs_30d       => $runs_30d,
			state          => $state,
		};
	}

	# Whole house first, then the apps alphabetically by the name a person reads -
	# not by spend, so the row does not move when one evaluation runs.
	@out = sort {
		($a->{'scope'} eq '__president' ? 0 : 1) <=> ($b->{'scope'} eq '__president' ? 0 : 1)
			|| $a->{'sort_name'} cmp $b->{'sort_name'}
			|| $a->{'scope'} cmp $b->{'scope'}
	} @out;
	return \@out;
}

# The Evaluations panel's Spread button: give every timed scope a slot so the
# batch is not asked for on one day and one minute. Weekly scopes take one
# weekday each, monthly one day of the month, yearly one month and day, and
# every scope an hour and minute in the quiet window. Scopes are ordered by the
# tokens their evaluation spent over thirty days, heaviest first, so the costly
# runs are the ones separated; an unmeasured house falls back to the name. The
# assignment is written to the scope's settings and its schedule is rebuilt, so
# the spread survives a restart and a peer.
sub intelligence_spread {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $since = $_minute_key->($now - 30 * 86400000);

	# Every scope with a timed cadence. A legacy nightly checkbox reads as daily.
	my $scope_rows = $_rows->(
		"select distinct app from settings where setting in ('evaluation_cadence', 'nightly_evaluation')"
	);
	my %cadence;
	foreach my $r ( @{$scope_rows} ) {
		my $app = $r->{'app'} // '';
		next unless length $app;
		my $c = eval { &subs::evaluation_cadence($app) } || 'off';
		next unless grep { $_ eq $c } qw/hourly daily weekly monthly yearly/;
		$cadence{$app} = $c;
	}

	# The weight is the evaluation traffic the ledger attributed to the scope in
	# the last thirty days. It is zero until those per-app rows exist, and a zero
	# only means the order is the name.
	my %weight;
	my $weight_rows = $_rows->(
		'select app, sum(tokens_in + tokens_out) as tokens from ai_spend'
		. ' where role = ? and app is not null and app != ? and minute >= ? group by app',
		'eval_assistant', '', $since,
	);
	foreach my $r ( @{$weight_rows} ) {
		my $app = $r->{'app'} // '';
		$weight{$app} = $_num->($r->{'tokens'}) if length $app;
	}

	# A run recorded before the per-app ledger row existed still carries its token
	# total in evaluation_runs. Use that when the ledger has no weight yet, so the
	# spread starts weighing what the house has already measured.
	my $run_rows = $_rows->("select app, value from settings where setting = 'evaluation_runs'");
	foreach my $r ( @{$run_rows} ) {
		my $app = $r->{'app'} // '';
		next unless length $app;
		next if ($weight{$app} || 0) > 0;
		my $runs = eval { decode_json($r->{'value'} || '') };
		next unless ref $runs eq 'ARRAY' && ref $runs->[0] eq 'HASH';
		my $tokens = $_num->($runs->[0]->{'tokens'});
		$weight{$app} = $tokens if $tokens > 0;
	}

	my %group;
	push @{ $group{ $cadence{$_} } }, $_ for keys %cadence;
	my $spread = 0;
	my $slot = 0;
	foreach my $c ( sort keys %group ) {
		my @apps = sort { ($weight{$b} || 0) <=> ($weight{$a} || 0) || $a cmp $b } @{ $group{$c} };
		my $i = 0;
		foreach my $app ( @apps ) {
			my $hour = $SPREAD_FIRST_HOUR + ($slot % $SPREAD_HOURS);
			my $minute = (13 * $slot) % 60;
			if ($c eq 'weekly') {
				&subs::setting_setter({ app => $app, setting => 'nightly_evaluation_days', value => ($i % 7) });
			}
			elsif ($c eq 'monthly') {
				&subs::setting_setter({ app => $app, setting => 'evaluation_month_day', value => (($i % 28) + 1) });
			}
			elsif ($c eq 'yearly') {
				&subs::setting_setter({ app => $app, setting => 'evaluation_year_month', value => (($i % 12) + 1) });
				&subs::setting_setter({ app => $app, setting => 'evaluation_month_day', value => (1 + int($i / 12) % 28) });
			}
			&subs::setting_setter({ app => $app, setting => 'evaluation_run_hour', value => $hour });
			&subs::setting_setter({ app => $app, setting => 'evaluation_run_minute', value => $minute });
			eval { &subs::evaluation_schedule_arrange($app) };
			$spread++;
			$slot++;
			$i++;
		}
	}
	return { spread => $spread };
}

# The Providers panel: every provider the ledger names, the five known ones
# always shown (a quiet provider reads zero), the balance where the provider
# reports one, and the inferred outside-JawnOS line from the balance chart.
sub intelligence_providers {
	my $now = &subs::rightNow();
	my $since = $_minute_key->($now - 30 * 86400000);
	my $rows = $_rows->(
		'select provider, model, sum(tokens_in) as ti, sum(tokens_out) as t_o, sum(calls) as calls '
		. 'from ai_spend where minute >= ? group by provider, model',
		$since,
	);

	my %provider;
	my $total = { tokens_in => 0, tokens_out => 0, tokens => 0, calls => 0 };
	foreach my $r ( @{$rows} ) {
		my $id = $r->{'provider'} // '';
		my $entry = $provider{$id} ||= { tokens_in => 0, tokens_out => 0, tokens => 0, calls => 0, models => {} };
		my $in  = $_num->($r->{'ti'});
		my $out = $_num->($r->{'t_o'});
		$entry->{'tokens_in'}  += $in;
		$entry->{'tokens_out'} += $out;
		$entry->{'tokens'}     += $in + $out;
		$entry->{'calls'}      += $_num->($r->{'calls'});
		my $model = $r->{'model'} // '';
		$entry->{'models'}->{$model} = ($entry->{'models'}->{$model} || 0) + $in + $out if length $model;
		$total->{'tokens_in'}  += $in;
		$total->{'tokens_out'} += $out;
		$total->{'tokens'}     += $in + $out;
		$total->{'calls'}      += $_num->($r->{'calls'});
	}

	my %known = map { $_->[0] => 1 } @KNOWN_PROVIDERS;
	my @out;
	foreach my $known ( @KNOWN_PROVIDERS ) {
		my ( $id, $label ) = @{$known};
		push @out, $_provider_row->($id, $label, $provider{$id}, $total);
	}
	foreach my $id ( sort keys %provider ) {
		next if $known{$id};
		push @out, $_provider_row->($id, $_pretty_provider->($id), $provider{$id}, $total);
	}

	# Balances, where the provider reports one. The cached report is refreshed
	# off the page, so reading it never waits on a provider.
	my $report = eval { &subs::ai_balance_report() } || { rows => [] };
	my %balance;
	foreach my $b ( @{ (ref $report->{'rows'} eq 'ARRAY') ? $report->{'rows'} : [] } ) {
		next unless ref $b eq 'HASH';
		$balance{ lc($b->{'provider'} // '') } = $b;
		$balance{ lc($b->{'label'} // '') } = $b if defined $b->{'label'} && length $b->{'label'};
	}
	foreach my $row ( @out ) {
		my $b = $balance{ lc($row->{'provider'}) } || $balance{ lc($row->{'label'}) };
		next unless $b;
		$row->{'balance'} = {
			available => $b->{'available'},
			currency  => $b->{'currency'},
			note      => $b->{'note'},
			stale     => $b->{'stale'},
			known_at  => $b->{'known_at'},
		};
	}

	# The chart's inferred outside-JawnOS line: a balance that fell with no
	# ledger tokens beside it. The chart folds it into each provider's window as
	# an `external` total and a `__external` role; the panel shows one house
	# line, so the windows are summed. It is optional, so the panel says nothing
	# when the chart has no inference.
	my $external;
	my $chart = eval { &subs::ai_balance_chart($report) };
	if (ref $chart eq 'HASH' && ref $chart->{'series'} eq 'ARRAY') {
		my %by_window;
		my $currency = '';
		foreach my $series ( @{ $chart->{'series'} } ) {
			next unless ref $series eq 'HASH';
			# The total already repeats every account's inferred spend.
			next if ($series->{'provider'} || '') eq '__all';
			$currency = $series->{'currency'} if !length $currency && length($series->{'currency'} // '');
			my $windows = (ref $series->{'windows'} eq 'HASH') ? $series->{'windows'} : {};
			foreach my $window ( keys %{$windows} ) {
				my $w = $windows->{$window};
				next unless ref $w eq 'HASH';
				my $amount = $w->{'external'};
				if (!(defined $amount && $amount =~ /^-?\d+(?:\.\d+)?$/)) {
					$amount = 0;
					foreach my $role ( @{ (ref $w->{'roles'} eq 'ARRAY') ? $w->{'roles'} : [] } ) {
						next unless ref $role eq 'HASH' && (($role->{'role'} // '') eq '__external');
						my $cost = $role->{'cost'};
						$amount += $cost if defined $cost && $cost =~ /^-?\d+(?:\.\d+)?$/;
					}
				}
				next unless $amount > 0;
				$by_window{$window} = ($by_window{$window} || 0) + $amount;
				$currency = $series->{'currency'} if !length $currency && length($series->{'currency'} // '');
			}
		}
		if (%by_window) {
			my $day = $by_window{'1d'} || 0;
			my $per_day = $by_window{'1w'} ? $by_window{'1w'} / 7 : $day;
			$external = {
				provider    => '__external',
				label       => 'Outside JawnOS (inferred)',
				currency    => $currency,
				consumption => $day,
				per_day     => $per_day,
				tokens      => 0,
			};
		}
	}

	push @out, {
		provider   => '__all',
		label      => 'All providers',
		tokens_in  => $total->{'tokens_in'},
		tokens_out => $total->{'tokens_out'},
		tokens     => $total->{'tokens'},
		calls      => $total->{'calls'},
		share      => ($total->{'tokens'} > 0 ? 100 : 0),
		models     => [],
		all        => 1,
	};

	return { rows => \@out, total => $total, external => $external };
}

# The History panel: one row per day. The daily rollup is the long-lived
# source; a day it does not cover falls back to the house's ai_budget total,
# which has the tokens but no calls or model.
sub intelligence_history {
	my ($range) = @_;
	$range = '7d' unless defined $range && exists $RANGE_DAYS->{$range};
	my $span = $RANGE_DAYS->{$range};
	my $now = &subs::rightNow();
	my $since_day = $span ? $_day_key->($now - ($span - 1) * 86400000) : '0000-00-00';

	my (%bucket, @order);
	my $_add_day = sub {
		my ($day) = @_;
		return $bucket{$day} if $bucket{$day};
		$bucket{$day} = { day => $day, tokens => 0, calls => 0, apps => {}, roles => {}, providers => {}, source => '' };
		push @order, $day;
		return $bucket{$day};
	};

	if ($span) {
		for (my $i = $span - 1; $i >= 0; $i--) {
			$_add_day->($_day_key->($now - $i * 86400000));
		}
	}

	# The rollup first.
	my $daily = $_rows->(
		'select day, app, role, provider, sum(tokens_in + tokens_out) as tokens, sum(calls) as calls '
		. 'from ai_spend_daily where day >= ? group by day, app, role, provider',
		$since_day,
	);
	foreach my $r ( @{$daily} ) {
		my $day = $r->{'day'} // '';
		next unless length $day;
		my $b = $_add_day->($day);
		my $tokens = $_num->($r->{'tokens'});
		$b->{'tokens'} += $tokens;
		$b->{'calls'}  += $_num->($r->{'calls'});
		my $app = $r->{'app'} // '';
		my $role = $r->{'role'} // '';
		my $provider = $r->{'provider'} // '';
		$b->{'apps'}->{$app} = ($b->{'apps'}->{$app} || 0) + $tokens if length $app;
		$b->{'roles'}->{$role} = ($b->{'roles'}->{$role} || 0) + $tokens if length $role;
		$b->{'providers'}->{$provider} = ($b->{'providers'}->{$provider} || 0) + $tokens if length $provider;
		$b->{'source'} = 'daily';
	}

	# No rollup yet: the ledger holds the same days, as far back as it is kept.
	if (!@{$daily}) {
		my $ledger = $_rows->(
			'select substr(minute, 1, 10) as day, app, role, provider, '
			. 'sum(tokens_in + tokens_out) as tokens, sum(calls) as calls '
			. 'from ai_spend where minute >= ? group by day, app, role, provider',
			$since_day,
		);
		if (!@{$ledger}) {
			$ledger = $_rows->(
				'select substr(minute, 1, 10) as day, provider, '
				. 'sum(tokens_in + tokens_out) as tokens, sum(calls) as calls '
				. 'from ai_spend where minute >= ? group by day, provider',
				$since_day,
			);
		}
		foreach my $r ( @{$ledger} ) {
			my $day = $r->{'day'} // '';
			next unless length $day;
			my $b = $_add_day->($day);
			my $tokens = $_num->($r->{'tokens'});
			$b->{'tokens'} += $tokens;
			$b->{'calls'}  += $_num->($r->{'calls'});
			my $app = $r->{'app'} // '';
			my $role = $r->{'role'} // '';
			my $provider = $r->{'provider'} // '';
			$b->{'apps'}->{$app} = ($b->{'apps'}->{$app} || 0) + $tokens if length $app;
			$b->{'roles'}->{$role} = ($b->{'roles'}->{$role} || 0) + $tokens if length $role;
			$b->{'providers'}->{$provider} = ($b->{'providers'}->{$provider} || 0) + $tokens if length $provider;
			$b->{'source'} = 'ledger';
		}
	}

	# The house's own daily total fills any day the rollup and ledger do not.
	my $budget = $_rows->(
		'select day, sum(tokens) as tokens from ai_budget where day >= ? group by day',
		$since_day,
	);
	foreach my $r ( @{$budget} ) {
		my $day = $r->{'day'} // '';
		next unless length $day;
		my $b = $_add_day->($day);
		next if $b->{'source'};
		$b->{'tokens'} = $_num->($r->{'tokens'});
		$b->{'source'} = 'budget';
	}

	# "All" has no pre-filled days, so only the days that actually happened.
	if (!$span) {
		@order = grep { $bucket{$_}->{'source'} } @order;
	}

	my @rows;
	my %totals = (tokens => 0, calls => 0);
	foreach my $day ( reverse @order ) {
		my $entry = $bucket{$day};
		my ($top_app) = sort { $entry->{'apps'}->{$b} <=> $entry->{'apps'}->{$a} } grep { length } keys %{ $entry->{'apps'} };
		my ($top_role) = sort { $entry->{'roles'}->{$b} <=> $entry->{'roles'}->{$a} } grep { length } keys %{ $entry->{'roles'} };
		my ($top_provider) = sort { $entry->{'providers'}->{$b} <=> $entry->{'providers'}->{$a} } grep { length } keys %{ $entry->{'providers'} };
		$totals{'tokens'} += $entry->{'tokens'};
		$totals{'calls'}  += $entry->{'calls'};
		push @rows, {
			day          => $day,
			tokens       => $entry->{'tokens'},
			calls        => $entry->{'calls'},
			top_agent    => (defined $top_role && length $top_role) ? ($ROLE_GROUP->{$top_role} || $top_role) : ($top_app // ''),
			top_provider => $top_provider // '',
			source       => $entry->{'source'},
		};
	}

	return { range => $range, days => \@rows, totals => \%totals };
}

# The newest calls, newest first, for the Overview's tail.
sub intelligence_recent {
	my ($limit) = @_;
	$limit = 20 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0 && $limit <= 200;
	my $rows = $_rows->(
		'select provider, model, role, minute, tokens_in, tokens_out, calls '
		. 'from ai_spend order by minute desc limit ' . int($limit),
	);
	my @out;
	my %provider_label = map { $_->[0] => $_->[1] } @KNOWN_PROVIDERS;
	foreach my $r ( @{$rows} ) {
		my $provider = $r->{'provider'} // '';
		my $role = $r->{'role'} // '';
		push @out, {
			provider       => $provider,
			provider_label => ($provider_label{$provider} || $_pretty_provider->($provider)),
			model          => $r->{'model'} // '',
			role           => $role,
			role_label     => ($ROLE_GROUP->{$role} || $role),
			minute         => $r->{'minute'} // '',
			tokens_in      => $_num->($r->{'tokens_in'}),
			tokens_out     => $_num->($r->{'tokens_out'}),
			calls          => $_num->($r->{'calls'}),
		};
	}
	return \@out;
}

1;

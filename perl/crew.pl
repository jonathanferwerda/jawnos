#!/usr/bin/env perl
package crew;

# The Crew: what each machine in the house can do, and where a job should run.
#
# Two things live here and nothing else does:
#
#   abilities - the facts a machine can advertise: cores, load, RAM, disk, the
#     AI models it holds and the tools it has. Cheap to compute and cached for a
#     minute, because a request must never wait on `ollama list`.
#   jobs - a fixed registry of kinds. A crew route may only run a kind from this
#     table: never a shell string, a path, or a caller-supplied sub name.
#
# The Evaluate AI (and every other role call) asks choose_model() before it
# tries to answer, so a device stops calling a model it does not hold or cannot
# pay for, and places the call on a peer that does.
#
# Loaded by President.pl and Manager.pl beside gb.pl/hooks.pl. It requires
# nothing itself and calls &subs::... only at run time, so `perl -I. -Mcrew`
# can exercise the pure helpers (job_kind, can, model_family) with no database
# and no network.

use strict;
use warnings;

use Mojo::JSON qw(decode_json encode_json);
use Sereal::Decoder qw(decode_sereal);
use POSIX ();
use File::Temp qw(tempfile);
use IO::Select;
use IPC::Open3;
use MIME::Base64 qw(decode_base64 encode_base64);

# How long this machine's own facts are reused (seconds). One minute keeps the
# Configure panel and the role placer cheap without hiding a model just pulled.
our $ABILITIES_TTL = 60;
# A peer advert older than this (milliseconds) is not offered to a caller. The
# advert sync runs every five minutes, so fifteen minutes rides three misses.
our $ADVERT_TTL = 15 * 60 * 1000;
# A role's placement is reused this long (seconds) so a burst of role calls
# reads the roster once, not once per call.
our $ROLE_TTL = 30;
# A finished job's result is kept this long (milliseconds) so a retried job_id
# is answered from the cache rather than run a second time.
our $JOB_TTL = 30 * 60 * 1000;

# This machine's last computed facts: { at => epoch_seconds, abilities => {} }.
our $ab_memo;
# role => { at => epoch_seconds, model => ... , why => '...' }
our %role_memo;
# job_id => { kind, origin, started } for jobs this worker is running now. The
# map is per process by design (see queue()).
our %running;

# ---------------------------------------------------------------------------
# The job registry. This table is the only thing a crew route may invoke.
#
#   handler => sub { my ($payload, $ctx) = @_; return { ... } }
#   timeout => seconds before the handler is killed
#   needs   => [ 'ollama:<model>', '<tool name from abilities()->{tools}>' ]
#   cost    => 'light' | 'heavy' - a heavy kind is not placed on a machine
#              whose one-minute load already exceeds its cores, and a light one
#              not on a machine past twice its cores
#   ignore_load => 1 - never load-gate this kind. Only for a job that is a few
#              short network reads: an always-on server must keep doing it even
#              while it is busy, or a sleeping phone would be the only reader.
#
# The seeds are deliberately small: noop and echo prove the rail, ai.evaluate
# is the Evaluate AI, and whisper.transcribe delegates to subs::whisper_transcribe
# (which already chooses the warm server, the CLI or a cloud model).
# ---------------------------------------------------------------------------
our %KINDS = (
	noop => {
		handler => sub {
			return { pong => 1, at => &subs::rightNow() };
		},
		timeout => 20,
		needs   => [],
		cost    => 'light',
	},
	echo => {
		handler => sub {
			my ($payload) = @_;
			return { echo => $payload };
		},
		timeout => 30,
		needs   => [],
		cost    => 'light',
	},
	'ai.evaluate' => {
		handler => \&_job_ai_evaluate,
		timeout => 300,
		needs   => [],
		cost    => 'heavy',
	},
	# One house-wide read of the provider balances, by the one machine the
	# Crew elects (see elect()). Gated on a provider key, because a machine
	# with none cannot ask any provider what it owes. The result is the whole
	# house's reading, so it is never cached per caller.
	'ai.balance' => {
		handler => \&_job_ai_balance_read,
		# several providers are read in sequence, each with its own short
		# request timeout, so the alarm must outlast all of them
		timeout => 120,
		needs   => ['ai_keys'],
		cost    => 'light',
		cache   => 0,
		# A few short HTTPS GETs, not real work: the always-on server must be
		# able to keep sampling while it is busy. Load-gating this let a hub at
		# load 50 drop out of the election, leaving the reading to whichever
		# phone or laptop happened to be awake - and blank when it slept.
		ignore_load => 1,
	},
	'whisper.transcribe' => {
		handler => \&_job_whisper_transcribe,
		timeout => 600,
		needs   => ['whisper'],
		cost    => 'heavy',
	},
	# A cloud model's local alias, pulled on every machine that advertises
	# Ollama. The manifest is tiny because the inference is in Ollama's cloud,
	# but this is the only kind that may run `ollama pull`, so a caller cannot
	# name a shell command.
	'ollama.pull' => {
		handler => \&_job_ollama_pull,
		timeout => 600,
		needs   => ['ollama'],
		cost    => 'light',
		cache   => 0,
	},
	# The other half of an install: remove the local alias from every machine
	# that holds one. A model that is already gone is the desired state, so the
	# handler reports it as not removed instead of failing the fan-out.
	'ollama.rm' => {
		handler => \&_job_ollama_rm,
		timeout => 120,
		needs   => ['ollama'],
		cost    => 'light',
		cache   => 0,
	},
	# A machine with piper renders a spoken reply for one that has none (the
	# watch's phone homebase is the app runtime: no glibc piper, no python).
	# 8 kHz mono PCM comes back, the rate every reply path already uses.
	'say.render' => {
		handler => \&_job_say_render,
		timeout => 60,
		needs   => ['piper'],
		cost    => 'light',
		# The result is audio, not a small answer: a cached copy would sit in
		# the job cache for thirty minutes after each spoken reply. The caller
		# has it as soon as the job returns, so do not store it.
		cache   => 0,
	},
	# A voice clip is about to become a spoken reply. Warm the piper model on
	# a machine that can speak, now, so the later say.render does not pay the
	# model load inside the reply's critical path. It answers as soon as the
	# daemon is spawned; the daemon loads in the background while whisper and
	# the Guide are thinking.
	'say.warm' => {
		handler => \&_job_say_warm,
		timeout => 30,
		needs   => ['piper'],
		cost    => 'light',
		cache   => 0,
	},
	# The public (Tailscale-hosted) DERP relay. Any machine may dispatch it; the
	# `headscale` ability decides which one runs it, because only a machine that
	# holds the Headscale control target can reach the relay's config.
	'derp.public' => {
		handler => \&_job_derp_public,
		timeout => 60,
		needs   => ['headscale'],
		cost    => 'light',
	},
);

# The kind's registry row, or undef. The name is validated before lookup so a
# caller cannot reach a Perl hash key through a path or a sub name.
sub job_kind {
	my ($kind) = @_;
	return undef unless defined $kind && $kind =~ /^[a-z][a-z0-9_.]{1,40}$/;
	return $KINDS{$kind};
}

# Does this kind's successful result belong in the job cache? Pure. Audio and
# other bulk results say no: the caller has the answer, and thirty minutes of it
# in the cache is waste.
sub job_caches {
	my ($kind) = @_;
	my $spec = job_kind($kind);
	return 1 unless $spec;
	return defined $spec->{'cache'} ? $spec->{'cache'} : 1;
}

# The kinds this machine can run right now.
sub kinds_for {
	my ($abilities) = @_;
	$abilities ||= abilities();
	return [ grep { can($_, $abilities) } sort keys %KINDS ];
}

# Can this machine run this kind, given the kind's needs and its load? Pure:
# the abilities hash is the only input, so it answers the same for a peer's
# cached advert as it does for this machine.
sub can {
	my ($kind, $abilities) = @_;
	my $spec = job_kind($kind);
	return 0 unless $spec;
	$abilities ||= abilities();
	return 0 unless $abilities && ref $abilities eq 'HASH';
	foreach my $need ( @{ $spec->{'needs'} || [] } ) {
		next unless defined $need && length $need;
		if ($need =~ /^ollama:(.+)$/) {
			return 0 unless _lists_model($abilities, $1);
		}
		elsif ($need eq 'ollama') {
			# the daemon itself, not one model: the install fan-out's target
			return 0 unless $abilities->{'ollama'};
		}
		elsif ($need eq 'ai_keys') {
			# holds at least one provider key, so it can read a balance
			return 0 unless $abilities->{'ai_keys'};
		}
		else {
			return 0 unless $abilities->{'tools'} && $abilities->{'tools'}->{$need};
		}
	}
	return 0 if !$spec->{'ignore_load'} && _overloaded($abilities, $spec->{'cost'} || 'light');
	return 1;
}

# ---------------------------------------------------------------------------
# Abilities: this machine's advertise-able facts.
# ---------------------------------------------------------------------------

sub abilities {
	my $opt = shift || {};
	my $now = time;
	if (!$opt->{'refresh'} && $ab_memo && $now - $ab_memo->{'at'} < $ABILITIES_TTL) {
		return $ab_memo->{'abilities'};
	}
	my $abilities = _compute_abilities();
	$ab_memo = { at => $now, abilities => $abilities };
	return $abilities;
}

sub _compute_abilities {
	my @uname = POSIX::uname();
	my $hostname = $uname[1] || _read_first_line('/proc/sys/kernel/hostname') || '';
	my $arch = $uname[4] || '';
	my $cores = _cores();

	my $load1 = 0;
	if (open(my $fh, '<', '/proc/loadavg')) {
		my $line = <$fh>;
		close $fh;
		$load1 = $1 + 0 if defined $line && $line =~ /^([\d.]+)/;
	}

	my ($ram_mb, $ram_free_mb) = _memory_mb();
	my $disk_free_mb = _disk_free_mb($ENV{'HOME'} || '.');
	my ($on_ac, $battery_percent) = _power();
	my $os = _os_name();

	my $ollama_bin = _ollama_binary();
	my $has_ollama = length $ollama_bin ? 1 : 0;
	my @ollama_models;
	if ($has_ollama) {
		@ollama_models = _ollama_models();
	}

	my %tools = (
		browser   => (_which('chromium') || _which('chromium-browser') || _which('playwright')) ? 1 : 0,
		ffmpeg    => _which('ffmpeg') ? 1 : 0,
		tesseract => _which('tesseract') ? 1 : 0,
		whisper   => _whisper_binary() ? 1 : 0,
		piper     => _piper_binary() ? 1 : 0,
		perl      => _which('perl') ? 1 : 0,
		node      => _which('node') ? 1 : 0,
		git       => _which('git') ? 1 : 0,
		# Only a machine that can reach Headscale holds its control target, so
		# this is what makes it the one that runs the public-relay toggle.
		headscale => _headscale_control() ? 1 : 0,
	);

	my %abilities = (
		signatorial  => (eval { &subs::signatorial_designer() } || ''),
		hostname     => $hostname,
		device_type  => (eval { &subs::device_setter() } || 'computer'),
		arch         => $arch,
		cores        => $cores,
		load1        => $load1,
		ram_mb       => $ram_mb,
		ram_free_mb  => $ram_free_mb,
		disk_free_mb => $disk_free_mb,
		os           => $os,
		ollama       => $has_ollama,
		ollama_models => \@ollama_models,
		tools        => \%tools,
		at           => int(time() * 1000),
	);
	# Only advertised when the hardware really reports it. Android denies the
	# power_supply sysfs to apps, so a phone simply says nothing here.
	$abilities{'on_ac'} = $on_ac if defined $on_ac;
	$abilities{'battery_percent'} = $battery_percent if defined $battery_percent;

	# Whether this machine holds a provider key at all. Only the boolean is
	# advertised: the key values never leave this process. Read in an eval so
	# a machine with no settings store still advertises a clean zero.
	my $has_ai_keys = 0;
	eval {
		my @names = &subs::ai_key_settings();
		if (@names) {
			my $values = &subs::settings_grabber({ app => 'mail', settings => [ @names ] }) || {};
			if (ref $values eq 'HASH') {
				foreach my $key ( @names ) {
					my $v = $values->{$key};
					if (defined $v && length $v) { $has_ai_keys = 1; last; }
				}
			}
		}
		1;
	};
	$abilities{'ai_keys'} = $has_ai_keys ? 1 : 0;

	# The reception gateway's own facts. `able` is the pre-filter the Phone pane
	# and the app read; the live socket/plan state is a hint, because a
	# five-minute advert cannot promise what a call needs this second. The audio
	# backend prefers the engine when it can carry the gateway (its socket answers
	# `capable` and the helper was built with `--engine`), and otherwise stays on
	# the pactl/PipeWire path the house ships on. `audio` says which one.
	my $helper = -x './perl/sco/sco_helper' ? 1 : 0;
	my @hci = glob('/sys/class/bluetooth/hci*');
	my $adapter = @hci ? 1 : 0;
	my $pactl = _which('pactl') ? 1 : 0;
	# `ready` is the audio backend's own answer, not the load: the helper, an
	# adapter and pactl (plus, for the engine, its own ports). `able` adds the
	# light-load gate on top, so the hierarchy can never call a machine able when
	# its audio cannot carry the call.
	my ($audio_ready, $ready_note) = (0, 'the audio backend is not available');
	my $audio_word = $pactl ? 'pipewire' : '';
	if (eval { require JawnOS::Sco::Backend; 1 }) {
		my %common = (
			helper  => $helper,
			adapter => $adapter,
			pactl   => $pactl,
		);
		my $pactl_backend = JawnOS::Sco::Backend->new(backend => 'pactl', %common);
		my $engine_backend = JawnOS::Sco::Backend->new(backend => 'engine', %common);
		my ($engine_ready) = eval { $engine_backend->ready() };
		my $backend = $engine_ready ? $engine_backend : $pactl_backend;
		($audio_ready, $ready_note) = $backend->ready();
		$audio_word = $backend->audio();
	}
	my $sco_socket = 0;
	if (my $sock = eval { &subs::home('~/.president/sco.sock') }) {
		$sco_socket = -S $sock ? 1 : 0;
	}
	my $armed = 0;
	if (my $state_file = eval { &subs::home('~/.president/sco.json') }) {
		if (-e $state_file && open(my $fh, '<', $state_file)) {
			local $/;
			my $raw = <$fh>;
			close $fh;
			my $state = eval { decode_json($raw) };
			$armed = 1 if ref $state eq 'HASH'
				&& (($state->{'state'} || '') eq 'armed' || ($state->{'state'} || '') eq 'waiting');
		}
	}
	my $bluetooth = eval { &subs::phone_ivr_grab('ivr_bluetooth') } || '';
	my $port = eval { &subs::setting_grabber({
		app => 'misc', setting => 'sco_port', device => 'all', benign => 1,
	}) } || '';
	$port = 45700 unless defined $port && $port =~ /^\d{1,5}$/ && $port > 0 && $port < 65536;
	my %ivr = (
		helper     => $helper,
		adapter    => $adapter,
		audio      => $audio_word,
		ready      => $audio_ready ? 1 : 0,
		ready_note => $audio_ready ? '' : $ready_note,
		listening  => $sco_socket,
		armed      => $armed,
		port       => $port + 0,
		bluetooth  => $bluetooth,
		checked_at => int(time() * 1000),
	);
	$ivr{'able'} = ($audio_ready && !_overloaded(\%abilities, 'light')) ? 1 : 0;
	$abilities{'ivr'} = \%ivr;

	return \%abilities;
}

# ---------------------------------------------------------------------------
# Peer adverts. A peer's last answer is kept in the cache table (app 'crew',
# context = its signatorial) because that table is this machine's own view and
# never syncs. No new table, and nothing written into the peer's settings.
# ---------------------------------------------------------------------------

sub advert_sync {
	my $me = &subs::signatorial_designer();
	my $rms = &subs::db_select('remote_machines')->hashes || [];
	my $seen = 0;
	foreach my $rm ( @{$rms} ) {
		my $rsig = $rm->{'signatorial'};
		next unless $rsig && $rsig ne $me;
		# Following ollama_models_sync: a peer that cannot be reached, or
		# answers something that is not an ability advert, keeps its last one.
		my ($ua, $p) = &subs::peer_useragent($rm);
		next unless $ua;
		my $res = eval {
			$ua->inactivity_timeout(12)->get($p->{'manager'} . '/manager/crew/state?signatorial=' . $me)->result;
		};
		next unless $res && $res->is_success;
		my $body = eval { decode_json $res->body };
		next unless $body && ref $body eq 'HASH' && ref $body->{'abilities'} eq 'HASH';
		my $abilities = $body->{'abilities'};
		$abilities->{'signatorial'} = $rsig;
		$abilities->{'hostname'} = ($rm->{'hostname'} || '') unless length($abilities->{'hostname'} || '');
		my $read_at = &subs::rightNow();
		&subs::cache_set({ app => 'crew', context => $rsig }, {
			json      => encode_json($abilities),
			abilities => $abilities,
			read_at   => $read_at,
		});
		$seen++;
	}
	&_log('crew: advert sync answered for ' . $seen . ' peer(s)');
	return $seen;
}

# Every fresh advert this machine holds: [ { signatorial, abilities, read_at } ].
sub advert_list {
	my $now = &subs::rightNow();
	my $rows = eval {
		&subs::db_select_simple('cache', ['context', 'data', 'server_time'], { app => 'crew' })->hashes;
	} || [];
	my @out;
	foreach my $row ( @{$rows} ) {
		# cache_set() stores encode_sereal, so read it back with the same codec.
		# (There is no subs::decode_sereal: it is the module's imported function.)
		my $data = eval { decode_sereal($row->{'data'}) };
		next unless $data && ref $data eq 'HASH';
		my $abilities = $data->{'abilities'};
		next unless $abilities && ref $abilities eq 'HASH';
		my $read_at = $data->{'read_at'} || $row->{'server_time'} || 0;
		next if $read_at && $now - $read_at > $ADVERT_TTL;
		my $sig = $row->{'context'} || $abilities->{'signatorial'} || '';
		next unless length $sig;
		$abilities->{'signatorial'} = $sig;
		push @out, { signatorial => $sig, abilities => $abilities, read_at => $read_at };
	}
	return \@out;
}

sub advert_get {
	my ($signatorial) = @_;
	return undef unless defined $signatorial && length $signatorial;
	foreach my $advert ( @{ advert_list() } ) {
		return $advert if $advert->{'signatorial'} eq $signatorial;
	}
	return undef;
}

# One small tick for President.pl: re-read this machine's facts (so a model
# pulled a minute ago is offered without a restart) and drop adverts and job
# results nobody will ask for again.
sub tick {
	my $now = &subs::rightNow();
	my $abilities = abilities({ refresh => 1 });
	eval { &subs::db_query('delete from cache where app = ? and server_time < ?', 'crew', $now - $ADVERT_TTL) };
	eval { &subs::db_query('delete from cache where app = ? and server_time < ?', 'crew_job', $now - $JOB_TTL) };
	return $abilities;
}

# The answer to GET /manager/crew/state.
sub state {
	my $me = &subs::signatorial_designer();
	return {
		signatorial => $me,
		abilities   => abilities(),
		queue       => queue(),
		at          => &subs::rightNow(),
	};
}

# Jobs this worker is running now. A worker owns its own map, so the state
# route reports the queue it can actually see; every machine's advert carries
# the facts a placer needs, not this list.
sub queue {
	my @out;
	foreach my $job_id ( sort keys %running ) {
		push @out, { job_id => $job_id, %{ $running{$job_id} } };
	}
	return \@out;
}

sub queue_note {
	my ($job_id, $kind, $origin) = @_;
	return 0 unless defined $job_id && length $job_id;
	$running{$job_id} = {
		kind    => ($kind // ''),
		origin  => ($origin // ''),
		started => &subs::rightNow(),
	};
	return 1;
}

sub queue_done {
	my ($job_id) = @_;
	delete $running{$job_id} if defined $job_id;
	return 1;
}

# ---------------------------------------------------------------------------
# Running and placing jobs.
# ---------------------------------------------------------------------------

# Run a registry kind. Returns { ok => 1, result => ... } or { ok => 0, error }.
# The timeout is an alarm in this process; the crew route runs this in a forked
# child (subs::render_in_subprocess), so a job that ignores it dies alone.
# No database write happens here: job_store() is the caller's job, in the
# process that owns the request.
sub job_run {
	my ($kind, $payload, %opt) = @_;
	my $spec = job_kind($kind);
	return { ok => 0, error => 'unknown job kind' } unless $spec;
	$payload = {} unless ref $payload eq 'HASH';
	my $timeout = ($opt{'timeout'} || 0) > 0 ? $opt{'timeout'} : ($spec->{'timeout'} || 60);
	my $outcome;
	eval {
		local $SIG{ALRM} = sub { die "the job ran past its " . $timeout . "s limit\n" };
		alarm $timeout;
		my $result = $spec->{'handler'}->($payload, {
			kind    => $kind,
			job_id  => ($opt{'job_id'} // ''),
			origin  => ($opt{'origin'} // ''),
		});
		alarm 0;
		$outcome = { ok => 1, result => $result };
		1;
	};
	unless ($outcome) {
		alarm 0;
		my $err = $@ || 'the job failed';
		$err =~ s/\s+$//;
		$outcome = { ok => 0, error => $err };
	}
	return $outcome;
}

# Keep a finished job's answer so a retried job_id is not run twice.
sub job_store {
	my ($job_id, $outcome) = @_;
	return 0 unless defined $job_id && length $job_id;
	return 0 unless $outcome && ref $outcome eq 'HASH';
	&subs::cache_set({ app => 'crew_job', context => substr($job_id, 0, 100) }, {
		at      => &subs::rightNow(),
		outcome => $outcome,
	});
	return 1;
}

# The stored answer for this job_id, or undef. Only a successful run is cached,
# so a caller never mistakes a failure for an answer.
sub job_cached {
	my ($job_id) = @_;
	return undef unless defined $job_id && length $job_id;
	my $row = eval { &subs::cache_get({ app => 'crew_job', context => substr($job_id, 0, 100) }) };
	return undef unless $row && ref $row eq 'HASH';
	my $outcome = $row->{'outcome'};
	return undef unless $outcome && ref $outcome eq 'HASH' && $outcome->{'ok'};
	return undef if &subs::rightNow() - ($row->{'at'} || 0) > $JOB_TTL;
	return $outcome;
}

sub new_job_id {
	my ($kind) = @_;
	my $id = eval { &subs::random_string_creator(20) } || '';
	$id = sprintf('%d-%d', time, int(rand(1_000_000))) unless length $id;
	return substr(($kind || 'job'), 0, 24) . '-' . $id;
}

# Where should this kind run? Self first when self can and is not overloaded,
# otherwise the able peer with the lowest load (a newer advert breaks a tie).
# %opt: from => the signatorial that dispatched this, which is never a target.
sub place {
	my ($kind, $payload, %opt) = @_;
	my $spec = job_kind($kind);
	return { ok => 0, error => 'unknown job kind' } unless $spec;
	my $me = &subs::signatorial_designer();
	my $from = $opt{'from'} // '';

	my $local = abilities();
	if ($me && (!$from || $from ne $me) && can($kind, $local)) {
		return {
			ok          => 1,
			signatorial => $me,
			hostname    => $local->{'hostname'},
			local       => 1,
			why         => 'this machine can run it',
		};
	}

	my @candidates;
	foreach my $advert ( @{ advert_list() } ) {
		my $sig = $advert->{'signatorial'};
		next unless $sig && $sig ne $me;
		# A job never goes back to the machine that dispatched it.
		next if $from && $sig eq $from;
		next unless can($kind, $advert->{'abilities'});
		push @candidates, $advert;
	}
	@candidates = sort {
		($a->{'abilities'}->{'load1'} // 0) <=> ($b->{'abilities'}->{'load1'} // 0)
			|| ($b->{'read_at'} || 0) <=> ($a->{'read_at'} || 0)
	} @candidates;
	if (my $best = $candidates[0]) {
		return {
			ok          => 1,
			signatorial => $best->{'signatorial'},
			hostname    => ($best->{'abilities'}->{'hostname'} || $best->{'signatorial'}),
			local       => 0,
			why         => 'the least loaded able peer',
		};
	}
	return { ok => 0, error => 'no machine here can run ' . $kind };
}

# A device type's rank for elect(): a wired house box is the steadiest reader,
# then a laptop, then a tablet, then a phone; an unknown type ranks last.
sub _device_rank {
	my ($type) = @_;
	$type = '' unless defined $type;
	return 0 if $type eq 'server';
	return 1 if $type eq 'computer';
	return 2 if $type eq 'tablet';
	return 3 if $type eq 'mobile';
	return 4;
}

# Elect ONE machine to do this kind, house-wide. Unlike place(), every able
# machine sees the same live candidates and the same total order, so they all
# name the same reader without a vote. A peer whose advert is older than
# live_ms is treated as gone even though the global advert TTL is longer: the
# reader's liveness is what the caller cares about, so it passes a tighter
# live_ms (8 * 60 * 1000) than $ADVERT_TTL (15 min). Returns the winner's
# signatorial, or undef when no machine is able.
sub elect {
	my ($kind, %opt) = @_;
	return undef unless job_kind($kind);
	my $live_ms = $opt{'live_ms'} || $ADVERT_TTL;

	my @candidates;
	my $local = abilities();
	if (can($kind, $local)) {
		my $sig = $local->{'signatorial'} || eval { &subs::signatorial_designer() } || '';
		push @candidates, { signatorial => $sig, abilities => $local } if length $sig;
	}

	my $now = &subs::rightNow();
	foreach my $advert ( @{ advert_list() } ) {
		my $abilities = $advert->{'abilities'};
		next unless $abilities && ref $abilities eq 'HASH';
		next unless can($kind, $abilities);
		# A peer with no read_at has no known age; treat it as gone, never as
		# the reader. The 15-minute advert TTL is the floor here, not the rule.
		my $read_at = $advert->{'read_at'} || 0;
		next unless $read_at && $now - $read_at <= $live_ms;
		my $sig = $advert->{'signatorial'} || $abilities->{'signatorial'} || '';
		next unless length $sig;
		push @candidates, { signatorial => $sig, abilities => $abilities };
	}

	return undef unless @candidates;
	my @ranked = sort {
		_device_rank($a->{'abilities'}->{'device_type'}) <=> _device_rank($b->{'abilities'}->{'device_type'})
			|| ($a->{'abilities'}->{'on_ac'} ? 0 : 1) <=> ($b->{'abilities'}->{'on_ac'} ? 0 : 1)
			|| ($a->{'abilities'}->{'load1'} // 0) <=> ($b->{'abilities'}->{'load1'} // 0)
			|| $a->{'signatorial'} cmp $b->{'signatorial'}
	} @candidates;
	return $ranked[0]->{'signatorial'};
}

# Place a job and carry it out: locally when this machine is the choice, over
# the peer rail otherwise. %opt: job_id => ... (minted when absent),
# from => the machine that asked us, so it is never sent the job back.
sub dispatch {
	my ($kind, $payload, %opt) = @_;
	my $spec = job_kind($kind);
	return { ok => 0, error => 'unknown job kind' } unless $spec;
	$payload = {} unless ref $payload eq 'HASH';
	my $me = &subs::signatorial_designer();

	my $job_id = $opt{'job_id'} // '';
	$job_id =~ s/[^A-Za-z0-9_.-]//g;
	$job_id = new_job_id($kind) unless length $job_id;

	my $cached = job_cached($job_id);
	return $cached if $cached;

	my $where = place($kind, $payload, from => ($opt{'from'} // ''));
	return $where unless $where->{'ok'};

	if ($where->{'local'}) {
		my $outcome = job_run($kind, $payload,
			timeout => $spec->{'timeout'},
			job_id  => $job_id,
			origin  => $me,
		);
		job_store($job_id, $outcome) if $outcome->{'ok'} && job_caches($kind);
		return $outcome;
	}

	my ($rm) = grep { ($_->{'signatorial'} || '') eq $where->{'signatorial'} }
		@{ &subs::db_select('remote_machines')->hashes || [] };
	return { ok => 0, error => 'no connection to ' . $where->{'signatorial'} } unless $rm;
	my ($ua, $p) = &subs::peer_useragent($rm);
	return { ok => 0, error => 'could not reach ' . ($where->{'hostname'} || $where->{'signatorial'}) } unless $ua;

	my $timeout = $spec->{'timeout'} || 60;
	my $res = eval {
		$ua->inactivity_timeout($timeout + 30)->post(
			$p->{'manager'} . '/manager/crew/job?signatorial=' . $me => json => {
				kind     => $kind,
				job_id   => $job_id,
				payload  => $payload,
				origin   => ($opt{'from'} || $me),
				deadline => time + $timeout + 30,
			}
		)->result;
	};
	unless ($res && $res->is_success) {
		my $why = $@ || ($res ? 'HTTP ' . $res->code : 'no answer');
		return { ok => 0, error => 'the crew job on ' . ($where->{'hostname'} || $where->{'signatorial'}) . ' failed: ' . $why };
	}
	my $body = eval { decode_json $res->body };
	return { ok => 0, error => 'the crew job returned nothing readable' }
		unless $body && ref $body eq 'HASH' && ($body->{'ok'} || $body->{'error'});
	job_store($job_id, $body) if $body->{'ok'};
	return $body;
}

# One peer's turn in a fan-out. Blocking on purpose: it may run in a forked
# child whose ioloop is frozen, where a promise would never progress.
sub _dispatch_peer {
	my ($rm, $kind, $payload, $me, $timeout) = @_;
	my $sig = $rm->{'signatorial'} || '';
	my $host = $rm->{'hostname'} || $sig;
	my ($ua, $p) = &subs::peer_useragent($rm);
	return { signatorial => $sig, hostname => $host, local => 0, ok => 0, error => 'could not reach ' . $host }
		unless $ua;
	my $job_id = new_job_id($kind);
	my $res = eval {
		$ua->inactivity_timeout($timeout)->post(
			$p->{'manager'} . '/manager/crew/job?signatorial=' . $me => json => {
				kind     => $kind,
				job_id   => $job_id,
				payload  => $payload,
				origin   => $me,
				deadline => time + $timeout,
			}
		)->result;
	};
	my $body = ($res && $res->is_success) ? eval { decode_json $res->body } : undef;
	return { signatorial => $sig, hostname => $host, local => 0, ok => 1, result => $body->{'result'} }
		if ref $body eq 'HASH' && $body->{'ok'};
	return { signatorial => $sig, hostname => $host, local => 0, ok => 0,
		error => (ref $body eq 'HASH' && defined $body->{'error'})
			? $body->{'error'}
			: ($@ || ($res ? 'HTTP ' . $res->code : 'no answer')) };
}

# Place a job on every machine that can run it, once each: the fan-out the
# Ollama cloud install needs. Unlike place(), this is not a choice of one
# machine - each able machine is a target, and one failure never stops the
# others. The answer carries one row per machine, local first.
sub dispatch_each {
	my ($kind, $payload, %opt) = @_;
	my $spec = job_kind($kind);
	return { ok => 0, error => 'unknown job kind' } unless $spec;
	$payload = {} unless ref $payload eq 'HASH';
	my $me = &subs::signatorial_designer();
	my @results;

	my $local = abilities();
	if (can($kind, $local)) {
		my $job_id = new_job_id($kind);
		my $outcome = job_run($kind, $payload,
			timeout => $spec->{'timeout'},
			job_id  => $job_id,
			origin  => $me,
		);
		job_store($job_id, $outcome) if $outcome->{'ok'} && job_caches($kind);
		push @results, {
			signatorial => $me,
			hostname    => ($local->{'hostname'} || $me),
			local       => 1,
			ok          => ($outcome->{'ok'} ? 1 : 0),
			($outcome->{'ok'}
				? (result => $outcome->{'result'})
				: (error  => $outcome->{'error'})),
		};
	}

	my $rows = &subs::db_select('remote_machines')->hashes || [];
	my %row = map { ($_->{'signatorial'} || '') => $_ } @{$rows};
	my @targets;
	foreach my $advert ( @{ advert_list() } ) {
		my $sig = $advert->{'signatorial'};
		next unless $sig && $sig ne $me;
		next unless can($kind, $advert->{'abilities'});
		my $host = $advert->{'abilities'}->{'hostname'} || $sig;
		my $rm = $row{$sig};
		unless ($rm) {
			push @results, { signatorial => $sig, hostname => $host, local => 0, ok => 0, error => 'no connection to ' . $host };
			next;
		}
		push @targets, { sig => $sig, host => $host, rm => $rm };
	}

	# One worker per peer, so a slow machine does not hold the others up. The
	# forked child's ioloop is frozen, so each worker uses a blocking request; a
	# house without fork keeps the old one-at-a-time path.
	my $timeout = ($spec->{'timeout'} || 60) + 30;
	my $parallel = eval {
		require JawnOS::Platform;
		JawnOS::Platform::use_fork() ? 1 : 0;
	} || 0;
	if ($parallel && @targets) {
		my @children;
		foreach my $target ( @targets ) {
			my ($fh) = tempfile('jawnos-fanout-XXXXXX', TMPDIR => 1, UNLINK => 1);
			my $pid = fork();
			if (!defined $pid) {
				close $fh;
				push @results, _dispatch_peer($target->{'rm'}, $kind, $payload, $me, $timeout);
				next;
			}
			if (!$pid) {
				# One JSON row, then leave without END blocks or destructors: the
				# parent's database and log must be touched once, not twice.
				my $result = eval { _dispatch_peer($target->{'rm'}, $kind, $payload, $me, $timeout) };
				$result = { signatorial => $target->{'sig'}, hostname => $target->{'host'}, local => 0, ok => 0, error => ($@ || 'the fan-out child failed') }
					unless ref $result eq 'HASH';
				eval {
					seek($fh, 0, 0);
					truncate($fh, 0);
					print $fh encode_json($result);
					close $fh;
				};
				POSIX::_exit(0);
			}
			push @children, [ $pid, $fh, $target ];
		}
		foreach my $child ( @children ) {
			my ($pid, $fh, $target) = @{$child};
			waitpid($pid, 0);
			my $json = do { local $/; seek($fh, 0, 0); <$fh> };
			close $fh;
			my $result = eval { decode_json($json // '') };
			$result = { signatorial => $target->{'sig'}, hostname => $target->{'host'}, local => 0, ok => 0, error => 'the fan-out child did not answer' }
				unless ref $result eq 'HASH';
			push @results, $result;
		}
	}
	else {
		foreach my $target ( @targets ) {
			push @results, _dispatch_peer($target->{'rm'}, $kind, $payload, $me, $timeout);
		}
	}
	return { ok => 1, results => \@results };
}

# ---------------------------------------------------------------------------
# The Evaluate AI's placement. A model is viable only if this house can really
# reach it, not merely because a setting names it.
# ---------------------------------------------------------------------------

# The role's model, chosen from what this house can actually run. Returns
# ($model, $why), or (undef, $why) when nothing is viable. The order is the
# role's primary, its fallback, the free model, then a peer that advertises a
# local model of the same family.
sub choose_model {
	my ($role) = @_;
	$role = '' unless defined $role;
	my $now = time;
	my $memo = $role_memo{$role};
	if ($memo && $now - $memo->{'at'} < $ROLE_TTL) {
		return ($memo->{'model'}, $memo->{'why'});
	}

	my ($primary, $fallback) = &subs::ai_role_models($role);
	my $ctx = _choice_context();
	my @tried;
	my $pick;

	foreach my $model ( grep { defined $_ && length $_ } ($primary, $fallback) ) {
		my ($viable, $why) = _candidate_viable($model, $ctx);
		if ($viable) { $pick = { model => $model, why => $why }; last; }
		push @tried, $model . ': ' . $why;
	}

	if (!$pick) {
		my $free = eval { &subs::ai_free_model() } || '';
		if (length $free && !grep { defined $_ && $_ eq $free } ($primary, $fallback)) {
			my ($viable, $why) = _candidate_viable($free, $ctx);
			if ($viable) {
				$pick = { model => $free, why => 'the configured model is unusable; this free model is ' . $why };
			}
			else {
				push @tried, $free . ': ' . $why;
			}
		}
	}

	if (!$pick) {
		my $family = _model_family($primary || $fallback);
		if (length $family) {
			my $me = &subs::signatorial_designer();
			my @adverts = sort {
				($a->{'abilities'}->{'load1'} // 0) <=> ($b->{'abilities'}->{'load1'} // 0)
			} @{ advert_list() };
			foreach my $advert ( @adverts ) {
				my $sig = $advert->{'signatorial'};
				next unless $sig && $sig ne $me;
				next unless $advert->{'abilities'}->{'ollama'};
				my ($seat) = grep { _model_family($_) eq $family }
					@{ $advert->{'abilities'}->{'ollama_models'} || [] };
				next unless defined $seat && length $seat;
				$pick = {
					model => '@' . $sig . '/' . $seat,
					why   => 'the same family on ' . ($advert->{'abilities'}->{'hostname'} || $sig),
				};
				last;
			}
		}
	}

	unless ($pick) {
		my $why = 'nothing viable' . (@tried ? ' (' . join('; ', @tried) . ')' : '');
		$role_memo{$role} = { at => $now, model => undef, why => $why };
		return (undef, $why);
	}
	$role_memo{$role} = { at => $now, model => $pick->{'model'}, why => $pick->{'why'} };
	return ($pick->{'model'}, $pick->{'why'});
}

# The model a requested id becomes on this machine. A conversation or role
# stores a preference - often a peer model (@host/<model>) or a cloud/API id -
# and the machine that runs the work resolves it against what it can reach. A
# peer model says where the model lives, not who must call it: when this machine
# holds the same model or its cloud form, it runs it here rather than forwarding.
# A cloud or API model is the same call anywhere, so it is kept when this machine
# has the key. Only when nothing here can answer is the call sent to a peer.
# Returns ($model, $why); $model is '' when nothing reachable can answer.
sub resolve_model {
	my ($model, $opt) = @_;
	$model = '' unless defined $model;
	$model =~ s/^\s+|\s+$//g;
	return ('', 'no model is set') unless length $model;
	my $ctx = _choice_context();
	my $provider = &subs::ai_model_provider($model);

	# A peer model: this machine first, then the peer, then any peer.
	if ($provider eq 'ollama_remote') {
		my ($device, $bare) = $model =~ /^\@([^\/]+)\/(.+)$/;
		return ('', 'not a peer model') unless defined $device && length $device && defined $bare && length $bare;
		my ($local, $why) = _local_model_form($bare, $ctx);
		return ($local, 'this machine runs ' . $bare . ' itself (' . $why . ')') if length $local;
		my ($peer, $peer_why) = _peer_model_form($device, $bare, $ctx);
		return ($peer, $peer_why) if length $peer;
		return ('', 'no machine here can run ' . $bare);
	}

	# Ollama's cloud: the id is the same everywhere, so the key decides.
	if ($provider eq 'ollama_cloud') {
		my ($bare) = $model =~ /^ollama_cloud:(.+)$/;
		my $seat = _cloud_seat($bare, $ctx);
		return ('ollama_cloud:' . $seat, 'called on Ollama Cloud from here') if length $seat;
		my ($peer, $peer_why) = _peer_model_form('', $bare, $ctx);
		return ($peer, $peer_why) if length $peer;
		return ('', 'no Ollama Cloud key or model here, and no peer lists ' . $bare);
	}

	# A local Ollama model: keep it here, a :cloud alias may use the cloud
	# transport, and only an absent model is asked of a peer.
	if ($provider eq 'ollama') {
		return ($model, 'installed here')
			if _lists_model($ctx->{'abilities'}, $model) && !_overloaded($ctx->{'abilities'}, 'heavy');
		if ($model =~ /:cloud\b/i) {
			my $seat = _cloud_seat($model, $ctx);
			return ('ollama_cloud:' . $seat, 'the cloud form of ' . $model . ' here') if length $seat;
		}
		my ($peer, $peer_why) = _peer_model_form('', $model, $ctx);
		return ($peer, $peer_why) if length $peer;
		return ('', 'this machine does not have ' . $model);
	}

	# Cloudflare and the API providers: the id is host-independent, so it is
	# kept when this machine has the credential.
	if ($provider eq 'cloudflare') {
		return ($model, 'Cloudflare is configured here')
			if $ctx->{'keys'}->{'cloudflare_account'} && $ctx->{'keys'}->{'cloudflare_token'};
		return ('', 'Cloudflare is not configured here');
	}
	my $key_setting = $ctx->{'provider_keys'}->{$provider};
	return ($model, $provider . ' is called from here')
		if $key_setting && $ctx->{'keys'}->{$key_setting};
	return ('', $provider . ' has no key here');
}

# The form of a peer's bare model this machine can run itself, or ''. An exact
# local install wins, then an exact Ollama Cloud entry; a :cloud alias may also
# use the same family in the cloud list (the alias and the upstream id name one
# model). A plain local tag is never swapped by family: llama3.3:8b must not
# stand in for llama3.3:70b.
sub _local_model_form {
	my ($bare, $ctx) = @_;
	return ('', '') unless defined $bare && length $bare;
	return ($bare, 'installed here')
		if _lists_model($ctx->{'abilities'}, $bare) && !_overloaded($ctx->{'abilities'}, 'heavy');
	my $seat = _cloud_seat($bare, $ctx);
	return ('ollama_cloud:' . $seat, 'on Ollama Cloud') if length $seat;
	return ('', '');
}

# An Ollama Cloud upstream id this machine can call for a bare model id. An
# exact list entry wins; for a :cloud alias the same family is the same model.
# The curated house list comes first (a pinned upstream id wins), then whatever
# the house already holds anywhere - a model on a peer's advert is callable here
# with this machine's key, so it is available without a per-device choice.
# '' when the key is absent, the bucket is stood down, or nothing answers.
sub _cloud_seat {
	my ($bare, $ctx) = @_;
	return '' unless defined $bare && length $bare;
	return '' unless $ctx->{'keys'}->{'ollama_key'};
	return '' unless $ctx->{'bucket_ok'}->('ollama_cloud');
	my %seen;
	my @cloud = grep { defined $_ && length $_ && !$seen{$_}++ } (
		@{ $ctx->{'cloud_models'} || [] },
		@{ $ctx->{'cloud_installed'} || [] },
	);
	return $bare if grep { $_ eq $bare } @cloud;
	return '' unless $bare =~ /:cloud\b/i;
	my $family = model_family($bare);
	return '' unless length $family;
	my ($seat) = grep { model_family($_) eq $family } @cloud;
	return defined $seat ? $seat : '';
}

# A peer that advertises the bare model (or, when it no longer carries the exact
# tag, the same family), as @signatorial/model. The named peer is tried first;
# then any live peer, least loaded first, so a conversation pinned to a machine
# that went quiet still runs on the house. '' when no peer can.
sub _peer_model_form {
	my ($device, $bare, $ctx) = @_;
	return ('', '') unless defined $bare && length $bare;
	my $family = model_family($bare);
	my %seen;
	my @order;
	if (defined $device && length $device) {
		my $named = $ctx->{'adverts'}->{$device} || $ctx->{'adverts'}->{ lc $device };
		if ($named) {
			push @order, [ $named, $device ];
			$seen{ $named->{'signatorial'} || '' } = 1;
		}
	}
	my @rest = sort { ($a->{'abilities'}->{'load1'} // 0) <=> ($b->{'abilities'}->{'load1'} // 0) }
		@{ $ctx->{'adverts_all'} || [] };
	foreach my $advert ( @rest ) {
		next if $seen{ $advert->{'signatorial'} || '' }++;
		push @order, [ $advert, ($advert->{'abilities'}->{'hostname'} || $advert->{'signatorial'} || '') ];
	}
	foreach my $entry ( @order ) {
		my ($advert, $label) = @{$entry};
		next unless $advert && ref $advert->{'abilities'} eq 'HASH';
		next unless $advert->{'abilities'}->{'ollama'};
		next if _overloaded($advert->{'abilities'}, 'heavy');
		my @seats = @{ $advert->{'abilities'}->{'ollama_models'} || [] };
		my ($seat) = grep { defined $_ && $_ eq $bare } @seats;
		my $exact = defined $seat && length $seat ? 1 : 0;
		if (!$exact && length $family) {
			($seat) = grep { defined $_ && model_family($_) eq $family } @seats;
		}
		next unless defined $seat && length $seat;
		my $sig = $advert->{'signatorial'} || '';
		next unless length $sig;
		return ('@' . $sig . '/' . $seat, ($exact ? 'advertised by ' : 'the same family on ') . $label);
	}
	return ('', '');
}

# Is one model reachable from this house? The context is read once per choice
# so a primary and a fallback do not each read the roster.
# Public seam for a caller that scores many models with one roster read: the
# Peasantry character-model resolver asks whether a catalogue entry is viable
# before it places the shortlist through resolve_model/choose_model.
sub model_viable {
	my ($model, $ctx) = @_;
	return _candidate_viable($model, $ctx);
}

sub choice_context {
	return _choice_context();
}

sub _candidate_viable {
	my ($model, $ctx) = @_;
	$ctx ||= _choice_context();
	return (0, 'no model is set') unless defined $model && length $model;
	# whisper.cpp is chosen as a local engine, not as a chat model
	return (0, 'not a chat model') if $model =~ /^local:/;

	my $provider = &subs::ai_model_provider($model);

	# A peer's own Ollama: the advert is the truth. A model the peer no longer
	# lists is not called, however recently the role named it.
	if ($provider eq 'ollama_remote') {
		my ($device, $bare) = $model =~ /^\@([^\/]+)\/(.+)$/;
		# A device may be named with any casing (the picker uses the remote_machines
		# hostname as stored), so fall back to its lowercase form.
		my $advert = $device ? ($ctx->{'adverts'}->{$device} || $ctx->{'adverts'}->{ lc $device }) : undef;
		return (0, $device . ' has not advertised') unless $advert;
		return (0, $device . ' does not list ' . $bare)
			unless _lists_model($advert->{'abilities'}, $bare);
		return (0, $device . ' is overloaded')
			if _overloaded($advert->{'abilities'}, 'heavy');
		return (1, 'advertised by ' . $device);
	}

	# A local Ollama comes first, because a :cloud model is billed through the same
	# daemon and has no key setting of its own to look up. Read as a paid
	# provider instead, every :cloud model would be called unreachable. But the
	# daemon must still know the model: a phone that never pulled a :cloud model
	# sent the call to its own localhost and answered with a connection error.
	if ($provider eq 'ollama') {
		if ($model =~ /:cloud\b/i) {
			return (0, 'the ollama_cloud budget is stood down')
				unless $ctx->{'bucket_ok'}->('ollama_cloud');
			return (0, 'this machine does not have ' . $model)
				unless _lists_model($ctx->{'abilities'}, $model);
			return (0, 'this machine is overloaded')
				if _overloaded($ctx->{'abilities'}, 'heavy');
			return (1, 'an Ollama cloud model installed here');
		}
		return (0, 'this machine does not have ' . $model)
			unless _lists_model($ctx->{'abilities'}, $model);
		return (0, 'this machine is overloaded')
			if _overloaded($ctx->{'abilities'}, 'heavy');
		return (1, 'installed here');
	}

	if (&subs::ai_model_paid($model)) {
		my $bucket = &subs::ai_model_bucket($model);
		return (0, 'the ' . $bucket . ' budget is stood down')
			unless $ctx->{'bucket_ok'}->($bucket);
		my $key_setting = $ctx->{'provider_keys'}->{$bucket};
		if (defined $key_setting) {
			return (0, $bucket . ' has no key here')
				unless $ctx->{'keys'}->{$key_setting};
		}
		return (1, 'billable (' . $bucket . ') and available');
	}

	if ($provider eq 'cloudflare') {
		return (0, 'Cloudflare is not configured')
			unless $ctx->{'keys'}->{'cloudflare_account'} && $ctx->{'keys'}->{'cloudflare_token'};
		return (1, 'included with Cloudflare');
	}

	my $key_setting = $ctx->{'provider_keys'}->{$provider};
	return (0, 'no provider for ' . $model) unless $key_setting;
	return (0, $provider . ' has no key here') unless $ctx->{'keys'}->{$key_setting};
	return (1, $provider . ' key is set');
}

sub _choice_context {
	my $abilities = abilities();
	my (%adverts, %seen_sig, @adverts_all);
	foreach my $advert ( @{ advert_list() } ) {
		my $sig = $advert->{'signatorial'} || '';
		if (length $sig && !$seen_sig{$sig}++) { push @adverts_all, $advert; }
		$adverts{$sig} = $advert if length $sig;
		# The advert carries the peer's own uname too, so @<uname>/... reaches it.
		my $host = $advert->{'abilities'}->{'hostname'};
		next unless defined $host && length $host;
		$adverts{$host} = $advert unless exists $adverts{$host};
		$adverts{ lc $host } = $advert unless exists $adverts{ lc $host };
	}
	# The picker names a peer by remote_machines.hostname (or name), while the
	# advert is keyed by signatorial. Read the rows once and index each advert
	# under the names the picker stores, so a chosen @<host>/<model> is a pin.
	my $rows = eval { &subs::db_select('remote_machines')->hashes } || [];
	foreach my $rm ( @{$rows} ) {
		my $sig = $rm->{'signatorial'} || '';
		my $advert = $sig ? $adverts{$sig} : undef;
		next unless $advert;
		foreach my $key ( $rm->{'hostname'}, $rm->{'name'} ) {
			next unless defined $key && length $key;
			$adverts{$key} = $advert unless exists $adverts{$key};
			$adverts{ lc $key } = $advert unless exists $adverts{ lc $key };
		}
	}
	my %keys;
	my @names = eval { &subs::ai_key_settings() };
	if (@names) {
		my $values = eval { &subs::settings_grabber({ app => 'mail', settings => [ @names ] }) } || {};
		%keys = %{$values} if ref $values eq 'HASH';
	}
	my %bucket_ok;
	my $cloud = eval { &subs::ai_ollama_cloud_models() };
	my @cloud = ref $cloud eq 'ARRAY' ? @{$cloud} : ();
	my $cloud_installed = _cloud_installed_seats();
	my %provider_keys = (
		openai     => 'openai_key',
		anthropic  => 'anthropic_key',
		google     => 'google_key',
		xai        => 'xai_key',
		mistral    => 'mistral_key',
		cohere     => 'cohere_key',
		groq       => 'groq_key',
		openrouter => 'openrouter_key',
		deepseek   => 'deepseek_key',
		opencode   => 'opencode_key',
		alibaba    => 'alibaba_key',
		alibaba_subscription => 'alibaba_subscription_key',
		ollama_cloud => 'ollama_key',
	);
	foreach my $p ( @{ ( eval { &subs::ai_providers() } || [] ) } ) {
		next unless ref $p eq 'HASH' && defined $p->{'id'} && !ref $p->{'id'} && length $p->{'id'};
		my $k = ref $p->{'keys'} eq 'ARRAY' && ref $p->{'keys'}[0] eq 'ARRAY' ? $p->{'keys'}[0][0] : undef;
		$provider_keys{ $p->{'id'} } = $k if defined $k && length $k;
	}
	return {
		abilities => $abilities,
		adverts   => \%adverts,
		adverts_all => \@adverts_all,
		cloud_models => \@cloud,
		cloud_installed => $cloud_installed,
		keys      => \%keys,
		provider_keys => \%provider_keys,
		bucket_ok => sub {
			my ($bucket) = @_;
			return 1 unless defined $bucket && length $bucket;
			unless (exists $bucket_ok{$bucket}) {
				$bucket_ok{$bucket} = eval { &subs::ai_bucket_available($bucket) } ? 1 : 0;
			}
			return $bucket_ok{$bucket};
		},
	};
}

# Every cloud model the house already holds, as the upstream ids the direct
# transport calls. A model on a peer's advert is callable from this machine with
# this machine's key, so it counts as available here even when the curated list
# does not name it. Memoised: the read asks the local daemon and walks the roster.
our %cloud_installed_memo;
our $CLOUD_INSTALLED_TTL = 60;

sub _cloud_installed_seats {
	my $now = time;
	my $at = $cloud_installed_memo{'at'};
	return $cloud_installed_memo{'seats'}
		if defined $at && $now - $at < $CLOUD_INSTALLED_TTL;
	my $list = eval { &subs::ai_ollama_cloud_installed() };
	my @seats = ref $list eq 'ARRAY' ? @{$list} : ();
	$cloud_installed_memo{'at'} = $now;
	$cloud_installed_memo{'seats'} = \@seats;
	return \@seats;
}

# The remote_machines row for a model's device name. A long-lived worker can read
# the roster while a sync rewrites a row, so the name it was dialled by is
# momentarily absent. Fall back to the advert cache, which names the signatorial
# the row is keyed by, and then to one short retry, so a roster blink does not
# fail a run the peer can still answer.
our $PEER_ROW_RETRY = 0.2;

sub peer_machine_row {
	my ($device) = @_;
	return undef unless defined $device && length $device;
	my $find = sub {
		my $rows = eval { &subs::db_select('remote_machines')->hashes } || [];
		my ($rm) = grep {
			($_->{'hostname'} || '') eq $device
				|| ($_->{'name'} || '') eq $device
				|| ($_->{'signatorial'} || '') eq $device
		} @{$rows};
		return ($rm, $rows);
	};
	my ($rm, $rows) = $find->();
	return $rm if $rm;
	# The advert carries the peer's own uname and its signatorial, so a row that
	# was renamed mid-sync is still reachable by the name the caller holds.
	my $sig = '';
	foreach my $advert ( @{ advert_list() } ) {
		my $a = $advert->{'abilities'} || {};
		next unless ($advert->{'signatorial'} || '') eq $device
			|| (($a->{'hostname'} || '') eq $device)
			|| (($a->{'name'} || '') eq $device);
		$sig = $advert->{'signatorial'} || '';
		last if length $sig;
	}
	if (length $sig) {
		($rm) = grep { ($_->{'signatorial'} || '') eq $sig } @{$rows};
		return $rm if $rm;
	}
	select(undef, undef, undef, $PEER_ROW_RETRY);
	($rm) = $find->();
	return $rm;
}

# The family a model belongs to, so a peer's copy can stand in for one that
# went away: llama3.3:70b and llama3.3 are one family, as are @peer/llama3.3
# and llama3.3. Pure, so a one-liner can check it.
sub model_family {
	my ($model) = @_;
	return '' unless defined $model && length $model;
	my $name = $model;
	$name =~ s/^\@cf\///;
	$name =~ s/^\@[^\/]+\///;
	if ($name =~ /^([a-z][a-z0-9_]*):/ && ((grep { $_ eq $1 } qw/openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription/) || &subs::ai_provider_is_custom($1))) {
		$name =~ s/^[a-z][a-z0-9_]*://;
	}
	$name =~ s/:.*$//;
	return $name;
}

# ---------------------------------------------------------------------------
# Shared helpers. None of these touch the database or the network beyond a
# bounded subprocess.
# ---------------------------------------------------------------------------

sub _lists_model {
	my ($abilities, $model) = @_;
	return 0 unless defined $model && length $model;
	foreach my $name ( @{ $abilities->{'ollama_models'} || [] } ) {
		return 1 if defined $name && $name eq $model;
	}
	return 0;
}

# Would this machine be placed on? A light kind tolerates a fully busy box (two
# runnable tasks per core); a heavy one (a model call, a transcription) is kept
# off a machine already at its core count.
sub _overloaded {
	my ($abilities, $cost) = @_;
	return 0 unless $abilities && ref $abilities eq 'HASH';
	my $load = $abilities->{'load1'};
	return 0 unless defined $load;
	my $cores = ($abilities->{'cores'} || 1) + 0;
	my $cap = ($cost || 'light') eq 'heavy' ? $cores : $cores * 2;
	return $load > $cap ? 1 : 0;
}

sub _cores {
	my $count = 0;
	if (open(my $fh, '<', '/proc/cpuinfo')) {
		while (my $line = <$fh>) {
			$count++ if $line =~ /^processor\s*:/;
		}
		close $fh;
	}
	return $count > 0 ? $count : 1;
}

sub _memory_mb {
	my ($total, $available) = (0, 0);
	if (open(my $fh, '<', '/proc/meminfo')) {
		while (my $line = <$fh>) {
			$total = $1 + 0 if $line =~ /^MemTotal:\s+(\d+)/;
			$available = $1 + 0 if $line =~ /^MemAvailable:\s+(\d+)/;
		}
		close $fh;
	}
	return (int($total / 1024), int($available / 1024));
}

sub _disk_free_mb {
	my ($path) = @_;
	$path = '.' unless defined $path && length $path;
	my $out = _run_capped(3, 'df', '-P', '-k', $path);
	return 0 unless defined $out && length $out;
	my @lines = grep { /\S/ } split /\n/, $out;
	my $line = $lines[-1] || '';
	my @field = split ' ', $line;
	return (defined $field[3] && $field[3] =~ /^\d+$/) ? int($field[3] / 1024) : 0;
}

# (on_ac, battery_percent) from sysfs, or () when the hardware does not expose
# it (Android denies it to apps). Never invents a value.
sub _power {
	my ($on_ac, $percent);
	foreach my $base ( glob('/sys/class/power_supply/*') ) {
		my $type = _read_first_line($base . '/type') // '';
		if ($type eq 'Battery') {
			my $capacity = _read_first_line($base . '/capacity');
			$percent = int($capacity) if defined $capacity && $capacity =~ /^\d+/;
		}
		elsif ($type eq 'Mains' || $type eq 'USB' || $type eq 'AC') {
			my $online = _read_first_line($base . '/online');
			$on_ac = ($online && $online + 0) ? 1 : 0 if defined $online;
		}
	}
	return ($on_ac, $percent);
}

sub _os_name {
	my $line = _read_first_line('/etc/os-release');
	if (defined $line && $line =~ /^PRETTY_NAME="?([^"]*)"?\s*$/) {
		my $name = $1;
		$name =~ s/\s+$//;
		return $name if length $name;
	}
	return (POSIX::uname())[0] || '';
}

sub _read_first_line {
	my ($path) = @_;
	return undef unless defined $path && length $path;
	open(my $fh, '<', $path) or return undef;
	my $line = <$fh>;
	close $fh;
	return undef unless defined $line;
	$line =~ s/\s+$//;
	return $line;
}

sub _which {
	my ($name) = @_;
	return '' unless defined $name && length $name;
	foreach my $dir ( split /:/, ($ENV{'PATH'} || '') ) {
		next unless length $dir;
		my $path = $dir . '/' . $name;
		return $path if -f $path && -x $path;
	}
	return '';
}

# Piper AND a voice model: a binary with no model renders nothing, so the
# ability has to mean "this machine can actually speak".
sub _piper_binary {
	# List context, deliberately: say_piper_argv and say_piper_parts return a
	# LIST, and `eval {...} || ()` would put the call in scalar context (the
	# last element - a rate number - instead of the array). That made the
	# ability always say no, so the phone homebase never asked a peer to speak.
	my @argv = eval { &subs::say_piper_argv() };
	my (undef, undef, $model) = eval { &subs::say_piper_parts() };
	return '' unless @argv && $model;
	return $argv[-1] || 'piper';
}

sub _whisper_binary {
	my $installed = eval { &subs::whisper_cli_bin() } || '';
	return $installed if length $installed;
	foreach my $name ( qw/whisper-cli whisper-cpp whisper/ ) {
		my $path = _which($name);
		return $path if length $path;
	}
	return '';
}

# The Ollama client, wherever it was installed. A machine that cannot reach
# /usr/local/bin (an LXC whose tree runs under a root-installed service, with no
# sudo for the person who owns it) installs Ollama under the home directory, so
# the service's PATH never names it. Look where that install lands as well.
sub _ollama_binary {
	my $path = _which('ollama');
	return $path if length $path;
	my $home = $ENV{'HOME'} || '';
	return '' unless length $home;
	foreach my $candidate ( "$home/.local/bin/ollama", "$home/ollama/bin/ollama" ) {
		return $candidate if -f $candidate && -x $candidate;
	}
	return '';
}

# `ollama list` is a daemon round trip. Run it with a hard cap so a hung daemon
# costs two seconds, never a request.
sub _ollama_models {
	my $bin = _ollama_binary();
	return () unless length $bin;
	my $out = _run_capped(2, $bin, 'list');
	return () unless defined $out && length $out;
	my @models;
	foreach my $line ( split /\n/, $out ) {
		next if $line !~ /\S/;
		next if $line =~ /^\s*NAME\s/;
		my ($name) = $line =~ /^(\S+)/;
		next unless defined $name && length $name;
		push @models, $name unless grep { $_ eq $name } @models;
	}
	return @models;
}

# Run a command with a wall-clock cap, returning stdout and stderr together.
# IPC::Open3 + IO::Select so no shell is involved and no alarm is spent.
sub _run_capped {
	my ($seconds, @cmd) = @_;
	$seconds = 5 unless $seconds && $seconds > 0;
	return '' unless @cmd;
	local $SIG{PIPE} = 'IGNORE';
	my ($wtr, $out, $err);
	my $pid = eval { IPC::Open3::open3($wtr, $out, $err, @cmd) };
	return '' unless $pid;
	close $wtr if $wtr;
	my $select = IO::Select->new;
	$select->add($out) if $out;
	$select->add($err) if $err;
	my (%buffer, $timed_out);
	my $deadline = time + $seconds;
	while ($select->count) {
		if (time >= $deadline) {
			$timed_out = 1;
			last;
		}
		my @ready = $select->can_read(0.1);
		next unless @ready;
		foreach my $fh ( @ready ) {
			my $read = sysread($fh, my $chunk, 8192);
			if (!defined $read || $read == 0) {
				$select->remove($fh);
				next;
			}
			$buffer{ fileno($fh) } .= $chunk;
		}
	}
	kill 'KILL', $pid if $timed_out;
	my $wait = waitpid($pid, 0);
	my $status = $?;
	close $out if $out;
	close $err if $err;
	my $output = join '', map { $buffer{$_} } sort { $a <=> $b } keys %buffer;
	return wantarray ? ($output, $status) : $output;
}

# ---------------------------------------------------------------------------
# The public (Tailscale-hosted) DERP relay.
#
# Headscale's config names the external DERP maps it serves. Turning the public
# relay on adds Tailscale's own fleet as a fallback; turning it off leaves only
# this house's embedded relay. The change is a config edit plus a restart, so it
# runs on the machine that can reach Headscale (the one holding the control
# target below) and is placed there through the Crew.
# ---------------------------------------------------------------------------

# Where this machine controls Headscale, or undef. The first line is
# "<ssh host> <lxc id>" (the id may be omitted when Headscale is local), read
# from $ENV{JAWNOS_HEADSCALE_CTL} or .secrets/headscale-ctl. A machine without
# it does not advertise the `headscale` ability.
sub _headscale_control {
	my $spec = $ENV{'JAWNOS_HEADSCALE_CTL'};
	unless (defined $spec && length $spec) {
		foreach my $path (
			(($ENV{'JAWNOS_ROOT'} // '') ne '' ? $ENV{'JAWNOS_ROOT'} . '/.secrets/headscale-ctl' : ()),
			(($ENV{'HOME'} // '') ne '' ? $ENV{'HOME'} . '/jawnos/.secrets/headscale-ctl' : ()),
			'.secrets/headscale-ctl'
		) {
			next unless -f $path;
			$spec = _read_first_line($path);
			last;
		}
	}
	return undef unless defined $spec && length $spec;
	$spec =~ s/^\s+//;
	my ($host, $lxc) = split /\s+/, $spec;
	return undef unless defined $host && $host =~ /^[A-Za-z0-9._:\-\[\]]{1,255}$/;
	$lxc = '' unless defined $lxc && $lxc =~ /^\d{1,6}$/;
	return { host => $host, lxc => $lxc };
}

# The public map Headscale serves to its clients and the map a pinned region
# set is filtered from. One URL, so the status list and the applied map never
# disagree about which regions exist.
sub _derp_map_url {
	return 'https://controlplane.tailscale.com/derpmap/default';
}

# The chosen regions as "all" or a sorted, comma-separated list of ids, or
# undef when the value is not that. An empty value means "all", so an older
# caller that sends only a state keeps the closest-region behaviour.
sub derp_regions_clean {
	my ($value) = @_;
	return 'all' unless defined $value && length $value;
	return undef if ref $value;
	return 'all' if $value =~ /^\s*all\s*$/i;
	my @ids;
	foreach my $part ( split /,/, $value ) {
		$part =~ s/^\s+|\s+$//g;
		next unless length $part;
		return undef unless $part =~ /^\d{1,6}$/ && $part > 0;
		push @ids, 0 + $part;
	}
	return undef unless @ids;
	my %seen;
	@ids = sort { $a <=> $b } grep { !$seen{$_}++ } @ids;
	return join(',', @ids);
}

# A field of a DERP region or node. The public map is Go's PascalCase JSON and
# a local map is lower-case YAML, so both spellings are read here.
sub _derp_field {
	my ($row, @names) = @_;
	foreach my $name ( @names ) {
		next unless exists $row->{$name};
		my $value = $row->{$name};
		next if ref $value;
		return $value;
	}
	return undef;
}

# The regions in a public DERP map, or undef when the document is not a map.
sub _derp_map_regions {
	my ($json) = @_;
	my $doc = eval { decode_json($json) };
	return undef unless ref $doc eq 'HASH';
	my $regions = $doc->{'Regions'} // $doc->{'regions'};
	return undef unless ref $regions eq 'HASH';
	return $regions;
}

# [ { id, code, name } ] in id order. The Network app's select is built from
# this, so the list a person chooses from is the map Headscale will serve.
sub derp_region_list {
	my ($json) = @_;
	my $regions = _derp_map_regions($json);
	return undef unless $regions;
	my @out;
	foreach my $key ( sort { $a <=> $b } grep { /^\d+$/ } keys %{$regions} ) {
		my $row = $regions->{$key};
		next unless ref $row eq 'HASH';
		my $id = _derp_field($row, 'RegionID', 'regionid');
		$id = $key unless defined $id && $id =~ /^\d+$/;
		my $code = _derp_field($row, 'RegionCode', 'regioncode');
		my $name = _derp_field($row, 'RegionName', 'regionname');
		push @out, {
			id   => 0 + $id,
			code => defined $code ? "$code" : '',
			name => defined $name ? "$name" : '',
		};
	}
	return \@out;
}

# A scalar as YAML. encode_json() already quotes a string, leaves a number bare
# and spells a boolean true/false, which is also what YAML reads; its quoted
# string is a valid YAML double-quoted scalar.
sub _derp_yaml_scalar {
	my ($value) = @_;
	return 'null' unless defined $value;
	my $json = eval { encode_json($value) };
	return 'null' unless defined $json;
	return $json;
}

sub _derp_yaml_key {
	my ($key) = @_;
	return $key if defined $key && $key =~ /^(?:[A-Za-z_][A-Za-z0-9_]*|\d+)$/;
	return _derp_yaml_scalar($key);
}

sub _derp_yaml_value {
	my ($value, $indent) = @_;
	if ( ref $value eq 'HASH' ) {
		return " {}\n" unless %{$value};
		return "\n" . _derp_yaml_dump($value, $indent);
	}
	if ( ref $value eq 'ARRAY' ) {
		return " []\n" unless @{$value};
		return "\n" . _derp_yaml_dump($value, $indent);
	}
	# A JSON boolean is a blessed scalar; encode_json() spells it true/false.
	return ' ' . _derp_yaml_scalar($value) . "\n";
}

sub _derp_yaml_dump {
	my ($data, $indent) = @_;
	$indent ||= 0;
	my $pad = ' ' x $indent;
	if ( ref $data eq 'HASH' ) {
		my @keys = keys %{$data};
		return "{}\n" unless @keys;
		@keys = ( @keys == grep { /^\d+$/ } @keys )
			? sort { $a <=> $b } @keys
			: sort @keys;
		my $out = '';
		foreach my $key ( @keys ) {
			$out .= $pad . _derp_yaml_key($key) . ':' . _derp_yaml_value($data->{$key}, $indent + 2);
		}
		return $out;
	}
	if ( ref $data eq 'ARRAY' ) {
		return "[]\n" unless @{$data};
		my $out = '';
		foreach my $item ( @{$data} ) {
			if ( ref $item eq 'HASH' && %{$item} ) {
				my @keys = keys %{$item};
				@keys = ( @keys == grep { /^\d+$/ } @keys )
					? sort { $a <=> $b } @keys
					: sort @keys;
				my $first = shift @keys;
				$out .= $pad . '- ' . _derp_yaml_key($first) . ':' . _derp_yaml_value($item->{$first}, $indent + 2);
				foreach my $key ( @keys ) {
					$out .= (' ' x ($indent + 2)) . _derp_yaml_key($key) . ':' . _derp_yaml_value($item->{$key}, $indent + 4);
				}
			}
			elsif ( ref $item eq 'ARRAY' ) {
				$out .= $pad . "-\n" . _derp_yaml_dump($item, $indent + 2);
			}
			else {
				$out .= $pad . '- ' . _derp_yaml_scalar($item) . "\n";
			}
		}
		return $out;
	}
	return $pad . _derp_yaml_scalar($data) . "\n";
}

# Lower-case every struct field. yaml.Unmarshal reads the Go field name with
# its first letter moved down (there are no yaml tags on tailcfg), and the
# public map spells those fields the Go way.
sub _derp_lower_keys {
	my ($value) = @_;
	if ( ref $value eq 'HASH' ) {
		my %out;
		foreach my $key ( keys %{$value} ) {
			my $name = ($key =~ /^\d+$/) ? $key : lc $key;
			$out{$name} = _derp_lower_keys($value->{$key});
		}
		return \%out;
	}
	if ( ref $value eq 'ARRAY' ) {
		return [ map { _derp_lower_keys($_) } @{$value} ];
	}
	return $value;
}

# The map filtered to the chosen ids: { yaml => ..., regions => '8,21' }.
# regions is the set actually present, so a region that left the public map
# is not written into the house's setting as if it were still served.
sub _derp_map_filter {
	my ($json, $regions) = @_;
	my $all = _derp_map_regions($json);
	return undef unless $all;
	my %want;
	foreach my $id ( split /,/, ($regions // '') ) {
		next unless $id =~ /^\d{1,6}$/;
		$want{0 + $id} = 1;
	}
	return undef unless %want;
	my %picked;
	foreach my $key ( keys %{$all} ) {
		next unless $key =~ /^\d+$/ && $want{0 + $key};
		my $row = $all->{$key};
		next unless ref $row eq 'HASH';
		$picked{$key} = _derp_lower_keys($row);
	}
	return undef unless %picked;
	my @present = sort { $a <=> $b } map { 0 + $_ } keys %picked;
	return {
		yaml    => _derp_yaml_dump({ regions => \%picked }, 0),
		regions => join(',', @present),
	};
}

# The public map, or undef. The capable machine fetches it; the LXC is handed
# the filtered result so the remote shell stays a small, testable writer.
sub _derp_map_fetch {
	my $ua = eval { require Mojo::UserAgent; Mojo::UserAgent->new };
	return undef unless $ua;
	my $res = eval {
		$ua->inactivity_timeout(6)->request_timeout(8)->get(_derp_map_url())->result;
	};
	return undef unless $res && $res->is_success;
	my $body = $res->body;
	return (defined $body && length $body) ? $body : undef;
}

# The regions the Network app offers, cached on this machine for six hours.
# With fetch => 0 it reads only the cache, so drawing the page never waits on
# the public map; the status route asks for the fetch.
sub derp_region_catalog {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = eval { &subs::rightNow() } || time * 1000;
	my $cached = eval { &subs::cache_get({ app => 'network', context => 'derp_region_catalog' }) };
	my $stale = (ref $cached eq 'HASH' && ref $cached->{'regions'} eq 'ARRAY') ? $cached->{'regions'} : [];
	return $stale if ref $cached eq 'HASH'
		&& ref $cached->{'regions'} eq 'ARRAY'
		&& ($cached->{'at'} || 0) > $now - 6 * 3600 * 1000;
	return $stale unless $opt->{'fetch'};
	my $body = _derp_map_fetch();
	return $stale unless defined $body;
	my $regions = derp_region_list($body);
	return $stale unless ref $regions eq 'ARRAY' && @{$regions};
	eval { &subs::cache_set({ app => 'network', context => 'derp_region_catalog', warranty => '-6h' }, { at => $now, regions => $regions }) };
	return $regions;
}

# The shell the Headscale host runs. It writes a candidate beside the real
# config, validates it with `headscale configtest -c`, and only then moves it
# into place and restarts. A bad candidate is discarded, so the live relay is
# never left broken. Only the `urls:` and `paths:` blocks are edited. A chosen
# region set arrives as a filtered YAML map, written beside the live one and
# validated through a candidate `paths:` entry before it is installed.
sub _derp_script {
	return <<'SH';
set -e
state="${1:-status}"
regions="${2:-all}"
mapb64="${3:-}"
f=/etc/headscale/config.yaml
path=/etc/headscale/derp-public.yaml
regionsfile="$path.regions"
if [ ! -f "$f" ]; then
	echo '{"ok":0,"error":"the Headscale config was not found"}'
	exit 0
fi
case "$regions" in
	all|"") regions=all ;;
	*[!0-9,]*) regions=all ;;
esac
# The candidate must keep a .yaml suffix: `headscale configtest -c` infers the
# format from the extension, so a name ending in the pid was refused with
# "Unsupported Config Type".
tmp="$f.new.$$.yaml"
cand=""
case "$state" in
	on)
		cp -a "$f" "$tmp"
		if [ "$regions" = all ]; then
			perl -0777 -pi -e 's{^  urls:[^\n]*\n(?:    - [^\n]*\n)*}{  urls:\n    - https://controlplane.tailscale.com/derpmap/default\n}m' "$tmp"
			perl -0777 -pi -e 's{^  paths:[^\n]*\n(?:    - [^\n]*\n)*}{  paths: []\n}m' "$tmp"
		else
			if [ -z "$mapb64" ]; then
				rm -f "$tmp"
				echo '{"ok":0,"error":"the chosen regions need a DERP map, and none was sent"}'
				exit 0
			fi
			cand="$path.new.$$.yaml"
			if ! printf '%s' "$mapb64" | base64 -d > "$cand" 2>/dev/null || [ ! -s "$cand" ]; then
				rm -f "$tmp" "$cand"
				echo '{"ok":0,"error":"the DERP map could not be written"}'
				exit 0
			fi
			perl -0777 -pi -e 's{^  urls:[^\n]*\n(?:    - [^\n]*\n)*}{  urls: []\n}m' "$tmp"
			perl -0777 -pi -e "s{^  paths:[^\n]*\n(?:    - [^\n]*\n)*}{  paths:\n    - $cand\n}m" "$tmp"
			if ! grep -q '^  paths:' "$tmp"; then
				rm -f "$tmp" "$cand"
				echo '{"ok":0,"error":"the Headscale config has no derp paths list"}'
				exit 0
			fi
		fi
		;;
	off)
		cp -a "$f" "$tmp"
		perl -0777 -pi -e 's{^  urls:[^\n]*\n(?:    - [^\n]*\n)*}{  urls: []\n}m' "$tmp"
		perl -0777 -pi -e 's{^  paths:[^\n]*\n(?:    - [^\n]*\n)*}{  paths: []\n}m' "$tmp"
		;;
	status)
		;;
	*)
		echo '{"ok":0,"error":"state must be on, off or status"}'
		exit 0
		;;
esac
if [ "$state" != status ]; then
	if ! headscale configtest -c "$tmp" >/dev/null 2>&1; then
		rm -f "$tmp" "$cand"
		echo '{"ok":0,"error":"the new config failed headscale configtest; nothing changed"}'
		exit 0
	fi
	changed=0
	if [ -n "$cand" ]; then
		if [ ! -f "$path" ] || ! cmp -s "$cand" "$path"; then changed=1; fi
		# The tested config named the candidate; the live one names the final file.
		sed -i "s|$cand|$path|" "$tmp"
	fi
	if ! cmp -s "$tmp" "$f"; then changed=1; fi
	if [ "$changed" -eq 0 ]; then
		rm -f "$tmp" "$cand"
	else
		cp -a "$f" "$f.bak-derp-toggle"
		if [ -n "$cand" ]; then
			mv "$cand" "$path"
			printf '%s\n' "$regions" > "$regionsfile"
		else
			rm -f "$regionsfile"
		fi
		mv "$tmp" "$f"
		if ! systemctl restart headscale >/dev/null 2>&1; then
			echo '{"ok":0,"error":"the config is installed, but Headscale did not restart"}'
			exit 0
		fi
	fi
fi
pub=0
regs=""
if grep -q 'controlplane.tailscale.com' "$f" 2>/dev/null; then
	pub=1
	regs=all
elif grep -q 'derp-public\.yaml' "$f" 2>/dev/null; then
	pub=1
	regs=$(cat "$regionsfile" 2>/dev/null | tr -cd '0-9,' || true)
	[ -n "$regs" ] || regs=all
fi
if [ "$pub" = 1 ]; then st=on; else st=off; fi
echo "{\"ok\":1,\"public\":$pub,\"regions\":\"$regs\",\"state\":\"$st\"}"
SH
}

# The argv for one apply. Split out so a test can name it without an ssh. The
# regions and the filtered map are validated here, so neither can become a
# shell word the remote host would interpret.
sub _derp_command {
	my ($control, $state, $regions, $map_b64) = @_;
	return () unless ref $control eq 'HASH' && ($control->{'host'} // '') ne '';
	return () unless defined $state && $state =~ /^(?:on|off|status)$/;
	$regions = derp_regions_clean($regions);
	$regions = 'all' unless defined $regions;
	$map_b64 = '' unless defined $map_b64 && !ref $map_b64 && $map_b64 =~ /^[A-Za-z0-9+\/=]+$/;
	my $b64 = encode_base64(_derp_script(), '');
	$b64 =~ s/\s+//g;
	return () unless length $b64;
	my $args = "$state $regions";
	$args .= " $map_b64" if length $map_b64;
	my $inner = "echo $b64 | base64 -d | sh -s -- $args";
	my $lxc = $control->{'lxc'} // '';
	$lxc = '' unless $lxc =~ /^\d{1,6}$/;
	if ($lxc ne '') {
		return (
			'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8',
			'-o', 'StrictHostKeyChecking=accept-new',
			$control->{'host'},
			"sudo -n pct exec $lxc -- sh -c '$inner'"
		);
	}
	return ('sh', '-c', $inner);
}

# Ask the Headscale host to set the state and return its JSON answer. A pinned
# region set is filtered on this machine first, so the remote shell only writes
# the file it is handed.
sub _headscale_apply {
	my ($state, $regions) = @_;
	return { ok => 0, error => 'the relay can only be turned on or off' }
		unless defined $state && $state =~ /^(?:on|off|status)$/;
	$regions = derp_regions_clean($regions);
	return { ok => 0, error => 'the relay regions must be all or a list of region ids' }
		unless defined $regions;
	my $map_b64 = '';
	if ($state eq 'on' && $regions ne 'all') {
		my $body = _derp_map_fetch();
		return { ok => 0, error => 'the public DERP map could not be read' } unless defined $body;
		my $filter = _derp_map_filter($body, $regions);
		return { ok => 0, error => 'none of the chosen DERP regions is in the public map' } unless $filter;
		$regions = $filter->{'regions'};
		$map_b64 = encode_base64($filter->{'yaml'}, '');
		$map_b64 =~ s/\s+//g;
	}
	my $control = _headscale_control();
	return { ok => 0, error => 'this machine cannot control Headscale' } unless $control;
	my @cmd = _derp_command($control, $state, $regions, $map_b64);
	return { ok => 0, error => 'the Headscale command could not be built' } unless @cmd;
	# The job's own alarm bounds this too; the cap keeps a hung ssh from holding
	# the worker for the whole of it.
	my $out = _run_capped(45, @cmd);
	my @lines = split /\n/, ($out // '');
	my ($json) = grep { /^\s*\{/ } reverse @lines;
	my $answer = defined $json ? eval { decode_json($json) } : undef;
	if (ref $answer eq 'HASH') {
		# The script reads the live config for status; an apply knows which set
		# it just installed, so the requested one is the answer even when the
		# script's reading is the older config it replaced.
		$answer->{'regions'} = $regions if $state ne 'status';
		return $answer;
	}
	my $why = (($out // '') =~ /\S/) ? substr($out, 0, 200) : 'no answer';
	return { ok => 0, error => 'the Headscale host did not answer: ' . $why };
}

sub _job_derp_public {
	my ($payload) = @_;
	$payload = {} unless ref $payload eq 'HASH';
	my $state = $payload->{'state'} // 'status';
	my $regions = derp_regions_clean($payload->{'regions'});
	return { ok => 0, error => 'the relay regions must be all or a list of region ids' }
		unless defined $regions;
	my $answer = _headscale_apply($state, $regions);
	return $answer unless $answer->{'ok'};
	# The house keeps the last real state so every device shows it without a
	# round trip; the capable machine is the one that writes it. The region
	# choice is kept even while the relay is off, so turning it on later uses
	# the choice the person already made.
	if ($state ne 'status' && defined $answer->{'public'}) {
		eval {
			&subs::setting_setter({
				app     => 'network',
				setting => 'derp_public_relay',
				value   => ($answer->{'public'} ? 'on' : 'off'),
				device  => 'all',
			});
		};
		my $stored = $answer->{'regions'} // $regions;
		if ($stored =~ /^(?:all|\d+(?:,\d+)*)$/) {
			eval {
				&subs::setting_setter({
					app     => 'network',
					setting => 'derp_public_regions',
					value   => $stored,
					device  => 'all',
				});
			};
		}
	}
	return $answer;
}

# Pull a model's local alias into this machine's Ollama. The model name is an
# argv, never a shell string; the job's alarm and the inner cap both bound a
# hung daemon.
sub _job_ollama_pull {
	my ($payload) = @_;
	my $model = (ref $payload eq 'HASH') ? ($payload->{'model'} // '') : '';
	return { ok => 0, error => 'no model was named' }
		unless $model =~ /^[A-Za-z0-9][A-Za-z0-9._:+\/-]{0,119}$/;
	my $bin = _ollama_binary();
	return { ok => 0, error => 'Ollama is not installed on this machine' }
		unless length $bin;
	my ($out, $status) = _run_capped(540, $bin, 'pull', $model);
	$out = '' unless defined $out;
	my $tail = length $out > 400 ? substr($out, -400) : $out;
	$tail =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'ollama pull failed: ' . ($tail || 'no output') }
		if $status;
	return { ok => 1, model => $model, detail => $tail };
}

# Remove a model's local alias from this machine's Ollama. `ollama rm` of a
# model that is already gone is success for this caller: the desired state is
# the same. The name is an argv, never a shell string.
sub _job_ollama_rm {
	my ($payload) = @_;
	my $model = (ref $payload eq 'HASH') ? ($payload->{'model'} // '') : '';
	return { ok => 0, error => 'no model was named' }
		unless $model =~ /^[A-Za-z0-9][A-Za-z0-9._:+\/-]{0,119}$/;
	my $bin = _ollama_binary();
	return { ok => 0, error => 'Ollama is not installed on this machine' }
		unless length $bin;
	my ($out, $status) = _run_capped(90, $bin, 'rm', $model);
	$out = '' unless defined $out;
	my $tail = length $out > 400 ? substr($out, -400) : $out;
	$tail =~ s/^\s+|\s+$//g;
	return { ok => 1, model => $model, removed => 0, detail => $tail }
		if $tail =~ /not found|no such model/i;
	return { ok => 0, error => 'ollama rm failed: ' . ($tail || 'no output') }
		if $status;
	return { ok => 1, model => $model, removed => 1, detail => $tail };
}

sub _log {
	my ($line) = @_;
	return 0 unless defined $line && length $line;
	eval { $subs::log->info($line) } if $subs::log;
	return 1;
}

# ---------------------------------------------------------------------------
# Seed handlers.
# ---------------------------------------------------------------------------

sub _job_ai_balance_read {
	my $reading = &subs::ai_balance_capture();
	die "ai.balance produced no reading\n" unless $reading && ref $reading eq 'HASH';
	return $reading;
}

sub _job_ai_evaluate {
	no warnings 'once';   # the one read of the AI wire's last-model record
	my ($payload) = @_;
	my $role = (($payload->{'role'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/) ? $payload->{'role'} : 'eval_assistant';
	my $user = $payload->{'user'} // $payload->{'prompt'} // '';
	die "ai.evaluate needs a prompt\n" unless defined $user && length $user;
	my $system = $payload->{'system'} // '';
	my $thinking = $payload->{'thinking'} // &subs::ai_role_thinking_effective($role);
	my ($text, $err) = &subs::evaluation_model_call_role($role, $system, $user, $thinking);
	die(($err || 'no answer') . "\n") if $err;
	return { text => $text, role => $role, model => ($subs::ai_last_model // '') };
}

sub _payload_audio {
	# A job's audio is either base64 (the wire's safe form) or raw bytes.
	my ($payload) = @_;
	my $raw;
	if (defined $payload->{'audio_b64'} && length $payload->{'audio_b64'}) {
		$raw = decode_base64($payload->{'audio_b64'});
	}
	elsif (defined $payload->{'audio'} && length $payload->{'audio'} && !ref $payload->{'audio'}) {
		$raw = $payload->{'audio'};
	}
	return $raw;
}

sub _job_whisper_transcribe {
	my ($payload) = @_;
	my $raw = _payload_audio($payload);
	die "whisper.transcribe needs audio\n" unless defined $raw && length $raw;
	my $lang = $payload->{'lang'} // 'auto';
	# This job is already running on a machine chosen for its whisper tool: it must
	# use that engine, never dispatch the same clip onward to another peer.
	local $subs::whisper_no_peer = 1;
	my $text = &subs::whisper_transcribe($raw, $lang);
	die "no transcript\n" unless defined $text && length $text;
	return { text => $text, lang => $lang };
}

# Render a spoken reply here, for a caller that has no piper. The engine itself
# decides the voice (say_piper_parts), and only the 8 kHz PCM rides the wire:
# the caller writes or streams it exactly as its own render would.
sub _job_say_render {
	my ($payload) = @_;
	my $text = defined $payload->{'text'} ? $payload->{'text'} : '';
	$text =~ s/^\s+|\s+$//g;
	die "say.render needs text\n" unless length $text;
	# A reply is a sentence or two; a cap keeps a runaway caller from turning
	# the job reply into megabytes of base64 on the wire and in the job cache.
	die "say.render text is too long\n" if length($text) > 2000;
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
	unless ($argv && $model) {
		($argv, $espeak, $model, $rate) = &subs::say_piper_parts(&subs::say_default_voice());
	}
	die "piper is not ready here\n" unless $argv && $model;
	# The resident voice this machine warmed for the clip, then the one-shot.
	# A peer asked to render usually has the model up (say.warm ran while the
	# clip's whisper and Guide were still thinking), which is the difference
	# between ~3 s and under a second on a small homebase.
	my $profile = eval { &subs::say_prosody_profile() } // q{};
	my $pcm = length $profile ? undef : &subs::piper_server_render($text, $model);
	$pcm = &subs::piper_pcm_8k($text, $argv, $espeak, $model, $rate)
		unless defined $pcm && length $pcm;
	die "piper rendered nothing\n" unless defined $pcm && length $pcm;
	return { pcm_b64 => encode_base64($pcm, ''), rate => 8000 };
}

# A voice clip's warm-up: make sure a Piper model is resident on this machine
# before the reply is rendered. The caller waits only for the daemon to be
# spawned, not for the model to load - the daemon loads in the background while
# whisper and the Guide are thinking. A machine without piper (or a model)
# refuses, exactly as say.render does.
sub _job_say_warm {
	my ($payload) = @_;
	my ($argv, $espeak, $model, $rate) = &subs::say_piper_parts();
	die "piper is not ready here\n" unless $argv && $model;
	my $warm = &subs::piper_server_warm();
	return { warm => ($warm ? 1 : 0), model => $model };
}

1;

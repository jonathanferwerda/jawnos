#!/usr/bin/perl
package subs;

# PowerLog: the battery and power log (docs/power-log.md).
#
# Raw samples stay on the machine that measured them (power_sample, listed in
# $gb::forbidden); additive rollups (power_bucket) sync so any machine can draw
# a peer's week even while that peer is asleep. Every recording carries the
# JawnOS version that made it.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json encode_json);
use Digest::SHA qw(sha256_hex);

our $POWER_LOG_SAMPLE_MS = 60_000;
our $POWER_LOG_BOARD_GAP_MS = 240_000;
our $POWER_LOG_GAP_MS = 1_800_000;          # 30 minutes: a longer gap is not one interval
our $POWER_LOG_RATE_MIN_HOURS = 0.1666667;  # 10 minutes: below this a state PPH is null
our @POWER_LOG_LATENCY_KINDS = qw(appointment_open appointment_record window_open page_load);
our $POWER_LOG_LATENCY_MAX_MS = 600_000;

# Retention ends at one year: raw 7 days, 15m 30 days, 1h 90 days, 6h 1 year.
our $POWER_LOG_RAW_RETENTION_MS = 7 * 86_400_000;
our @POWER_LOG_TIERS = (
	{ tier => '15m', ms => 900_000,     retention_ms => 30 * 86_400_000 },
	{ tier => '1h',  ms => 3_600_000,   retention_ms => 90 * 86_400_000 },
	{ tier => '6h',  ms => 21_600_000,  retention_ms => 365 * 86_400_000 },
);

our @POWER_LOG_BUCKET_COLS = qw(
	uuid device device_name kind version tier bucket_start bucket_end samples
	battery_start battery_end battery_min battery_max battery_avg span_hours
	drop_pct discharge_hours charge_hours ac_hours screen_on_hours webui_on_hours
	discharge_screen_on discharge_screen_off discharge_webui_on discharge_webui_off
	drop_screen_on drop_screen_off drop_webui_on drop_webui_off
	cpu_avg cpu_max mem_avg plan_seconds source_seconds
	latency_ms latency_max latency_n latency_kinds
	server_time ost
);

sub power_log_tier_valid {
	my ($tier) = @_;
	return 0 unless defined $tier && length $tier;
	return 1 if grep { $_->{'tier'} eq $tier } @POWER_LOG_TIERS;
	return 0;
}

sub power_log_tier_ms {
	my ($tier) = @_;
	foreach my $t ( @POWER_LOG_TIERS ) {
		return $t->{'ms'} if $t->{'tier'} eq ($tier // '');
	}
	return undef;
}

sub power_log_tier_retention_ms {
	my ($tier) = @_;
	foreach my $t ( @POWER_LOG_TIERS ) {
		return $t->{'retention_ms'} if $t->{'tier'} eq ($tier // '');
	}
	return undef;
}

sub power_log_bucket_start {
	my ($at, $ms) = @_;
	my $n = &_power_log_num($at);
	return undef unless defined $n && defined $ms && $ms > 0;
	return int($n / $ms) * $ms;
}

sub power_log_bucket_uuid {
	my ($device, $tier, $start) = @_;
	return 'pl_' . substr(sha256_hex('power-log-bucket' . "\x1f" . ($device // '') . "\x1f" . ($tier // '') . "\x1f" . ($start // '')), 0, 30);
}

sub _power_log_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v;
	return $v + 0 if $v =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:e[-+]?\d+)?$/i;
	return undef;
}

sub _power_log_flag {
	my ($v) = @_;
	return undef unless defined $v;
	if (ref $v) { return $v ? 1 : 0; }
	return 1 if $v =~ /^(?:1|true|yes|on)$/i;
	return 0 if $v =~ /^(?:0|false|no|off)$/i;
	return undef;
}

sub _power_log_round {
	my ($v, $digits) = @_;
	return undef unless defined $v && !ref $v;
	$digits = 6 unless defined $digits;
	return 0 + sprintf("%.${digits}f", $v + 0);
}

sub _power_log_str {
	my ($v) = @_;
	return undef unless defined $v && !ref $v;
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return length $v ? $v : undef;
}

# Accept a plain arrayref or a blessed one (Mojo::SQLite's ->hashes is a
# Mojo::Collection); anything else is an empty list.
# Adapter-facing native types for a power_bucket row. The SQLite seed stays
# VARCHAR for cast compatibility; JawnOS::DB/jawnqld owns the eventual write.
my %POWER_LOG_BUCKET_NATIVE_TYPE = (
	bucket_start => 'epoch_ms', bucket_end => 'epoch_ms',
	server_time => 'epoch_ms', ost => 'epoch_ms',
	latency_ms => 'duration_ms', samples => 'integer', latency_n => 'integer',
);
for my $col (qw(
	battery_start battery_end battery_min battery_max battery_avg span_hours
	drop_pct discharge_hours charge_hours ac_hours screen_on_hours webui_on_hours
	discharge_screen_on discharge_screen_off discharge_webui_on discharge_webui_off
	drop_screen_on drop_screen_off drop_webui_on drop_webui_off
	cpu_avg cpu_max mem_avg latency_max
)) {
	$POWER_LOG_BUCKET_NATIVE_TYPE{$col} = 'real';
}

sub power_log_typed_bucket {
	my ($b) = @_;
	return {} unless ref $b eq 'HASH';
	my %out;
	foreach my $col ( @POWER_LOG_BUCKET_COLS ) {
		my $value = $b->{$col};
		next unless defined $value;
		my $native = $POWER_LOG_BUCKET_NATIVE_TYPE{$col} || 'text';
		if ($native eq 'epoch_ms' || $native eq 'duration_ms' || $native eq 'integer') {
			my $n = &_power_log_num($value);
			$out{$col} = defined $n ? int($n) : $value;
		}
		elsif ($native eq 'real') {
			my $n = &_power_log_num($value);
			$out{$col} = defined $n ? $n + 0.0 : $value;
		}
		else {
			$out{$col} = "$value";
		}
	}
	return \%out;
}

sub _power_log_array {
	my ($v) = @_;
	return [] unless defined $v && ref $v;
	my $ok = eval { my @copy = @{$v}; 1 };
	return $ok ? $v : [];
}

sub _power_log_json_seconds {
	my ($h) = @_;
	$h = {} unless ref $h eq 'HASH';
	my %out;
	foreach my $k ( sort keys %{$h} ) {
		my $v = &_power_log_num($h->{$k});
		next unless defined $v && $v > 0;
		$out{$k} = &_power_log_round($v, 3);
	}
	return encode_json(\%out);
}

sub _power_log_seconds_hash {
	my ($raw) = @_;
	return %{$raw} if ref $raw eq 'HASH';
	return () unless defined $raw && !ref $raw && length $raw;
	my $h = eval { decode_json($raw) };
	return ref $h eq 'HASH' ? %{$h} : ();
}

sub _power_log_latency_kind {
	my ($kind) = @_;
	my $s = lc(&_power_log_str($kind) // '');
	$s =~ s/[^a-z0-9_]+/_/g;
	$s = substr($s, 0, 50);
	return length $s ? $s : 'window_open';
}

sub _power_log_latency_kinds_parse {
	my ($raw) = @_;
	my $h = $raw;
	if (defined $raw && !ref $raw && length $raw) {
		$h = eval { decode_json($raw) };
	}
	return {} unless ref $h eq 'HASH';
	my %out;
	foreach my $kind ( keys %{$h} ) {
		my $v = $h->{$kind};
		next unless ref $v eq 'HASH';
		my $n = int(&_power_log_num($v->{'n'}) // 0);
		next unless $n > 0;
		$out{$kind} = {
			n => $n,
			total_ms => &_power_log_num($v->{'total_ms'}) // 0,
			max_ms => &_power_log_num($v->{'max_ms'}),
		};
	}
	return \%out;
}

sub _power_log_latency_kinds_json {
	my ($h) = @_;
	$h = {} unless ref $h eq 'HASH';
	my %out;
	foreach my $kind ( sort keys %{$h} ) {
		my $v = $h->{$kind};
		next unless ref $v eq 'HASH';
		my $n = int(&_power_log_num($v->{'n'}) // 0);
		next unless $n > 0;
		my $max = &_power_log_num($v->{'max_ms'} // $v->{'max'});
		$out{$kind} = {
			n => $n,
			total_ms => &_power_log_round(&_power_log_num($v->{'total_ms'} // $v->{'total'}) // 0, 2),
			(defined $max ? (max_ms => &_power_log_round($max, 2)) : ()),
		};
	}
	return encode_json(\%out);
}

# Merge one latency aggregate into a finished bucket row (used when an event is
# recorded and when raw events are attached to freshly built buckets).
sub _power_log_latency_apply {
	my ($b, $stat) = @_;
	return unless ref $b eq 'HASH' && ref $stat eq 'HASH';
	my $n0 = int(&_power_log_num($b->{'latency_n'}) // 0);
	my $kinds = &_power_log_latency_kinds_parse($b->{'latency_kinds'});
	my $sum0 = 0;
	my $known = 0;
	foreach my $k ( keys %{$kinds} ) {
		$sum0 += &_power_log_num($kinds->{$k}{'total_ms'}) // 0;
		$known += int(&_power_log_num($kinds->{$k}{'n'}) // 0);
	}
	$sum0 = $n0 * (&_power_log_num($b->{'latency_ms'}) // 0) if $known != $n0;
	my $n = $n0 + (int(&_power_log_num($stat->{'n'}) // 0));
	my $sum = $sum0 + (&_power_log_num($stat->{'sum'}) // 0);
	my $max = &_power_log_num($b->{'latency_max'});
	my $smax = &_power_log_num($stat->{'max'});
	$max = $smax if defined $smax && (!defined $max || $smax > $max);
	my %merged = %{$kinds};
	foreach my $k ( keys %{ $stat->{'kinds'} || {} } ) {
		my $s = $stat->{'kinds'}{$k};
		my $m = $merged{$k} ||= { n => 0, total_ms => 0, max_ms => undef };
		my $sn = int(&_power_log_num($s->{'n'}) // 0);
		my $st = &_power_log_num($s->{'total_ms'} // $s->{'total'}) // 0;
		my $sm = &_power_log_num($s->{'max_ms'} // $s->{'max'});
		$m->{'n'} += $sn;
		$m->{'total_ms'} += $st;
		$m->{'max_ms'} = $sm if defined $sm && (!defined $m->{'max_ms'} || $sm > $m->{'max_ms'});
	}
	$b->{'latency_n'} = $n;
	$b->{'latency_ms'} = $n > 0 ? &_power_log_round($sum / $n, 2) : undef;
	$b->{'latency_max'} = defined $max ? &_power_log_round($max, 2) : undef;
	$b->{'latency_kinds'} = &_power_log_latency_kinds_json(\%merged);
	return $b;
}

sub _power_log_new_bucket {
	my ($device, $device_name, $kind, $tier, $start, $ms) = @_;
	return {
		uuid => &power_log_bucket_uuid($device, $tier, $start),
		device => $device,
		device_name => $device_name,
		kind => $kind || 'machine',
		version => undef,
		tier => $tier,
		bucket_start => $start,
		bucket_end => $start + $ms,
		samples => 0,
		battery_start => undef,
		battery_end => undef,
		battery_min => undef,
		battery_max => undef,
		battery_avg => undef,
		span_hours => 0,
		drop_pct => 0,
		discharge_hours => 0,
		charge_hours => 0,
		ac_hours => 0,
		screen_on_hours => 0,
		webui_on_hours => 0,
		discharge_screen_on => 0,
		discharge_screen_off => 0,
		discharge_webui_on => 0,
		discharge_webui_off => 0,
		drop_screen_on => 0,
		drop_screen_off => 0,
		drop_webui_on => 0,
		drop_webui_off => 0,
		cpu_avg => undef,
		cpu_max => undef,
		mem_avg => undef,
		plan_seconds => '{}',
		source_seconds => '{}',
		latency_ms => undef,
		latency_max => undef,
		latency_n => 0,
		latency_kinds => '{}',
		server_time => undef,
		ost => undef,
		# scratch, removed by _power_log_finish_bucket
		_pct_sum => 0, _pct_n => 0,
		_cpu_sum => 0, _cpu_w => 0,
		_mem_sum => 0, _mem_w => 0,
		_plan => {}, _source => {},
		_latency_n => 0, _latency_sum => 0, _latency_max => undef, _latency_kinds => {},
	};
}

sub _power_log_finish_bucket {
	my ($b) = @_;
	$b->{'samples'} = int($b->{'samples'} || 0);
	$b->{'battery_avg'} = ($b->{'_pct_n'} ? &_power_log_round($b->{'_pct_sum'} / $b->{'_pct_n'}, 4) : undef)
		unless defined $b->{'battery_avg'};
	$b->{'cpu_avg'} = ($b->{'_cpu_w'} > 0 ? &_power_log_round($b->{'_cpu_sum'} / $b->{'_cpu_w'}, 3) : undef);
	$b->{'mem_avg'} = ($b->{'_mem_w'} > 0 ? &_power_log_round($b->{'_mem_sum'} / $b->{'_mem_w'}, 3) : undef);
	foreach my $k ( qw(
		span_hours drop_pct discharge_hours charge_hours ac_hours
		screen_on_hours webui_on_hours
		discharge_screen_on discharge_screen_off discharge_webui_on discharge_webui_off
		drop_screen_on drop_screen_off drop_webui_on drop_webui_off
	) ) {
		$b->{$k} = &_power_log_round($b->{$k}, 6);
	}
	$b->{'battery_start'} = &_power_log_round($b->{'battery_start'}, 4) if defined $b->{'battery_start'};
	$b->{'battery_end'} = &_power_log_round($b->{'battery_end'}, 4) if defined $b->{'battery_end'};
	$b->{'battery_min'} = &_power_log_round($b->{'battery_min'}, 4) if defined $b->{'battery_min'};
	$b->{'battery_max'} = &_power_log_round($b->{'battery_max'}, 4) if defined $b->{'battery_max'};
	$b->{'cpu_max'} = &_power_log_round($b->{'cpu_max'}, 3) if defined $b->{'cpu_max'};
	$b->{'plan_seconds'} = &_power_log_json_seconds($b->{'_plan'});
	$b->{'source_seconds'} = &_power_log_json_seconds($b->{'_source'});
	$b->{'latency_n'} = int($b->{'_latency_n'} || 0);
	if ($b->{'_latency_n'}) {
		$b->{'latency_ms'} = &_power_log_round($b->{'_latency_sum'} / $b->{'_latency_n'}, 2);
		$b->{'latency_max'} = defined $b->{'_latency_max'} ? &_power_log_round($b->{'_latency_max'}, 2) : undef;
		$b->{'latency_kinds'} = &_power_log_latency_kinds_json($b->{'_latency_kinds'});
	}
	else {
		$b->{'latency_ms'} = undef;
		$b->{'latency_max'} = undef;
		$b->{'latency_kinds'} = '{}';
	}
	delete @{$b}{qw(_pct_sum _pct_n _cpu_sum _cpu_w _mem_sum _mem_w _plan _source _latency_n _latency_sum _latency_max _latency_kinds)};
	return $b;
}

# Build buckets at one tier from ordered raw samples. Additive fields and state
# splits let any coarser tier sum them and recompute the same PPH.
sub power_log_build_buckets {
	my ($samples, $tier, %opt) = @_;
	$samples = &_power_log_array($samples);
	my $tier_ms = $opt{'tier_ms'} || &power_log_tier_ms($tier);
	return [] unless defined $tier_ms && $tier_ms > 0;
	my $gap_ms = defined $opt{'gap_ms'} ? $opt{'gap_ms'} : $POWER_LOG_GAP_MS;
	my @sorted = sort {
		(&_power_log_num($a->{'at'}) // 0) <=> (&_power_log_num($b->{'at'}) // 0)
	} grep { ref $_ eq 'HASH' && defined &_power_log_num($_->{'at'}) } @{$samples};
	my %buckets;
	my $prev;
	foreach my $s ( @sorted ) {
		my $at = &_power_log_num($s->{'at'});
		next unless defined $at;
		my $start = &power_log_bucket_start($at, $tier_ms);
		my $device = $s->{'device'} // '';
		my $b = $buckets{$start};
		if (!$b) {
			$b = $buckets{$start} = &_power_log_new_bucket(
				$device,
				$s->{'device_name'},
				$s->{'kind'},
				$tier,
				$start,
				$tier_ms,
			);
		}
		$b->{'device_name'} ||= $s->{'device_name'};
		$b->{'kind'} ||= $s->{'kind'};
		$b->{'version'} = &_power_log_str($s->{'version'}) if defined $s->{'version'};
		$b->{'samples'}++;
		my $pct = &_power_log_num($s->{'pct'});
		if (defined $pct) {
			$b->{'battery_start'} = $pct unless defined $b->{'battery_start'};
			$b->{'battery_end'} = $pct;
			$b->{'battery_min'} = $pct if !defined $b->{'battery_min'} || $pct < $b->{'battery_min'};
			$b->{'battery_max'} = $pct if !defined $b->{'battery_max'} || $pct > $b->{'battery_max'};
			$b->{'_pct_sum'} += $pct;
			$b->{'_pct_n'}++;
		}
		if ($prev) {
			my $prev_at = &_power_log_num($prev->{'at'});
			my $dt = $at - $prev_at;
			if (defined $dt && $dt > 0 && $dt <= $gap_ms) {
				my $hours = $dt / 3_600_000;
				$b->{'span_hours'} += $hours;
				my $cpu = &_power_log_num($s->{'cpu_pct'});
				$cpu = &_power_log_num($prev->{'cpu_pct'}) unless defined $cpu;
				if (defined $cpu) {
					$b->{'_cpu_sum'} += $cpu * $hours;
					$b->{'_cpu_w'} += $hours;
					$b->{'cpu_max'} = $cpu if !defined $b->{'cpu_max'} || $cpu > $b->{'cpu_max'};
				}
				my $mem = &_power_log_num($s->{'mem_pct'});
				$mem = &_power_log_num($prev->{'mem_pct'}) unless defined $mem;
				if (defined $mem) {
					$b->{'_mem_sum'} += $mem * $hours;
					$b->{'_mem_w'} += $hours;
				}
				my $plan = &_power_log_str($prev->{'power_plan'}) // &_power_log_str($s->{'power_plan'});
				$b->{'_plan'}{$plan} += $hours * 3600 if defined $plan;
				my $source = &_power_log_str($prev->{'power_source'}) // &_power_log_str($s->{'power_source'});
				$b->{'_source'}{$source} += $hours * 3600 if defined $source;

				my $prev_status = lc(&_power_log_str($prev->{'status'}) // '');
				my $cur_status = lc(&_power_log_str($s->{'status'}) // '');
				if ($prev_status eq 'charging' || $cur_status eq 'charging') {
					$b->{'charge_hours'} += $hours;
				}
				if (($source // '') eq 'ac') {
					$b->{'ac_hours'} += $hours;
				}
				my $screen = &_power_log_flag($prev->{'screen_on'});
				$b->{'screen_on_hours'} += $hours if defined $screen && $screen == 1;
				my $webui = &_power_log_flag($prev->{'webui_visible'});
				$b->{'webui_on_hours'} += $hours if defined $webui && $webui == 1;

				my $prev_pct = &_power_log_num($prev->{'pct'});
				my $cur_pct = &_power_log_num($s->{'pct'});
				if ($prev_status eq 'discharging' && $cur_status eq 'discharging'
					&& defined $prev_pct && defined $cur_pct && $cur_pct <= $prev_pct) {
					my $drop = $prev_pct - $cur_pct;
					if ($drop <= 10) {
						$b->{'drop_pct'} += $drop;
						$b->{'discharge_hours'} += $hours;
						if (defined $screen) {
							my $key = $screen ? 'on' : 'off';
							$b->{'discharge_screen_' . $key} += $hours;
							$b->{'drop_screen_' . $key} += $drop;
						}
						if (defined $webui) {
							my $key = $webui ? 'on' : 'off';
							$b->{'discharge_webui_' . $key} += $hours;
							$b->{'drop_webui_' . $key} += $drop;
						}
					}
				}
			}
		}
		$prev = $s;
	}
	my @out;
	foreach my $start ( sort { $a <=> $b } keys %buckets ) {
		my $b = &_power_log_finish_bucket($buckets{$start});
		$b->{'server_time'} = $opt{'now'} if defined $opt{'now'};
		$b->{'ost'} = $opt{'now'} if defined $opt{'now'};
		push @out, $b;
	}
	return \@out;
}

# Coarsen a sorted list of finer buckets into the named coarser tier. A target
# bucket is rebuilt only when the finer bucket at its own start is present; an
# older target whose early finer rows were already pruned keeps its existing
# row instead of being rewritten with a partial sum.
sub power_log_coarsen_buckets {
	my ($finer, $tier, %opt) = @_;
	$finer = &_power_log_array($finer);
	my $ms = $opt{'tier_ms'} || &power_log_tier_ms($tier);
	return [] unless defined $ms && $ms > 0;
	my @sorted = sort {
		(&_power_log_num($a->{'bucket_start'}) // 0) <=> (&_power_log_num($b->{'bucket_start'}) // 0)
	} grep { ref $_ eq 'HASH' } @{$finer};
	my (%groups, %first_start);
	foreach my $f ( @sorted ) {
		my $start = &_power_log_num($f->{'bucket_start'});
		next unless defined $start;
		my $target = int($start / $ms) * $ms;
		$first_start{$target} = $start unless exists $first_start{$target};
		push @{ $groups{$target} }, $f;
	}
	my @out;
	foreach my $target ( sort { $a <=> $b } keys %groups ) {
		next unless $first_start{$target} == $target;
		my $rows = $groups{$target};
		my $first = $rows->[0];
		my $b = &_power_log_new_bucket(
			$first->{'device'} // '',
			$first->{'device_name'},
			$first->{'kind'},
			$tier,
			$target,
			$ms,
		);
		my ($battery_w, $battery_sum, $cpu_w, $cpu_sum, $mem_w, $mem_sum) = (0, 0, 0, 0, 0, 0);
		foreach my $f ( @{$rows} ) {
			$b->{'device_name'} ||= $f->{'device_name'};
			$b->{'kind'} ||= $f->{'kind'};
			$b->{'version'} = &_power_log_str($f->{'version'}) if defined $f->{'version'} && length($f->{'version'} // '');
			$b->{'samples'} += ( &_power_log_num($f->{'samples'}) // 0 );
			foreach my $k ( qw(
				span_hours drop_pct discharge_hours charge_hours ac_hours
				screen_on_hours webui_on_hours
				discharge_screen_on discharge_screen_off discharge_webui_on discharge_webui_off
				drop_screen_on drop_screen_off drop_webui_on drop_webui_off
			) ) {
				$b->{$k} += ( &_power_log_num($f->{$k}) // 0 );
			}
			my $ln = int(&_power_log_num($f->{'latency_n'}) // 0);
			if ($ln > 0) {
				my $lsum = 0;
				my $lknown = 0;
				my $fk = &_power_log_latency_kinds_parse($f->{'latency_kinds'});
				foreach my $kind ( keys %{$fk} ) {
					$lsum += &_power_log_num($fk->{$kind}{'total_ms'}) // 0;
					$lknown += int(&_power_log_num($fk->{$kind}{'n'}) // 0);
				}
				$lsum = $ln * (&_power_log_num($f->{'latency_ms'}) // 0) if $lknown != $ln;
				$b->{'_latency_n'} += $ln;
				$b->{'_latency_sum'} += $lsum;
				my $lmax = &_power_log_num($f->{'latency_max'});
				$b->{'_latency_max'} = $lmax if defined $lmax && (!defined $b->{'_latency_max'} || $lmax > $b->{'_latency_max'});
				foreach my $kind ( keys %{$fk} ) {
					my $src = $fk->{$kind};
					my $dst = $b->{'_latency_kinds'}{$kind} ||= { n => 0, total => 0, max => undef };
					my $sn = int(&_power_log_num($src->{'n'}) // 0);
					my $st = &_power_log_num($src->{'total_ms'}) // 0;
					my $sm = &_power_log_num($src->{'max_ms'});
					$dst->{'n'} += $sn;
					$dst->{'total'} += $st;
					$dst->{'max'} = $sm if defined $sm && (!defined $dst->{'max'} || $sm > $dst->{'max'});
				}
			}
			my $bs = &_power_log_num($f->{'battery_start'});
			$b->{'battery_start'} = $bs if !defined $b->{'battery_start'} && defined $bs;
			my $be = &_power_log_num($f->{'battery_end'});
			$b->{'battery_end'} = $be if defined $be;
			my $bmin = &_power_log_num($f->{'battery_min'});
			$b->{'battery_min'} = $bmin if defined $bmin && (!defined $b->{'battery_min'} || $bmin < $b->{'battery_min'});
			my $bmax = &_power_log_num($f->{'battery_max'});
			$b->{'battery_max'} = $bmax if defined $bmax && (!defined $b->{'battery_max'} || $bmax > $b->{'battery_max'});
			my $w = &_power_log_num($f->{'span_hours'}) // 0;
			$w = &_power_log_num($f->{'samples'}) // 0 if $w <= 0;
			my $bavg = &_power_log_num($f->{'battery_avg'});
			if (defined $bavg && $w > 0) { $battery_sum += $bavg * $w; $battery_w += $w; }
			my $cavg = &_power_log_num($f->{'cpu_avg'});
			if (defined $cavg && $w > 0) { $cpu_sum += $cavg * $w; $cpu_w += $w; }
			my $cmax = &_power_log_num($f->{'cpu_max'});
			$b->{'cpu_max'} = $cmax if defined $cmax && (!defined $b->{'cpu_max'} || $cmax > $b->{'cpu_max'});
			my $mavg = &_power_log_num($f->{'mem_avg'});
			if (defined $mavg && $w > 0) { $mem_sum += $mavg * $w; $mem_w += $w; }
			my %plan = &_power_log_seconds_hash($f->{'plan_seconds'});
			foreach my $k ( keys %plan ) {
				my $v = &_power_log_num($plan{$k});
				$b->{'_plan'}{$k} += $v if defined $v;
			}
			my %source = &_power_log_seconds_hash($f->{'source_seconds'});
			foreach my $k ( keys %source ) {
				my $v = &_power_log_num($source{$k});
				$b->{'_source'}{$k} += $v if defined $v;
			}
		}
		$b->{'battery_avg'} = ($battery_w > 0 ? $battery_sum / $battery_w : undef);
		$b->{'_pct_sum'} = $b->{'battery_avg'} // 0;
		$b->{'_pct_n'} = defined $b->{'battery_avg'} ? 1 : 0;
		$b->{'_cpu_sum'} = $cpu_sum;
		$b->{'_cpu_w'} = $cpu_w;
		$b->{'_mem_sum'} = $mem_sum;
		$b->{'_mem_w'} = $mem_w;
		$b->{'bucket_end'} = $target + $ms;
		my $done = &_power_log_finish_bucket($b);
		$done->{'server_time'} = $opt{'now'} if defined $opt{'now'};
		$done->{'ost'} = $opt{'now'} if defined $opt{'now'};
		push @out, $done;
	}
	return \@out;
}

# Attach raw WebUI latency events to a tier's buckets. Existing buckets get
# the event totals merged in; a bucket with latency but no power sample is
# created so a quiet machine still records its interaction latency.
sub power_log_attach_latency {
	my ($buckets, $events, $tier, %opt) = @_;
	$buckets = &_power_log_array($buckets);
	$events = &_power_log_array($events);
	my $tier_ms = $opt{'tier_ms'} || &power_log_tier_ms($tier);
	return $buckets unless defined $tier_ms && $tier_ms > 0 && scalar @{$events};
	my @out = @{$buckets};
	my %by_start;
	for my $i ( 0 .. $#out ) {
		my $s = &_power_log_num($out[$i]{'bucket_start'});
		$by_start{$s} = $i if defined $s;
	}
	my %stats;
	foreach my $e ( @{$events} ) {
		next unless ref $e eq 'HASH';
		my $at = &_power_log_num($e->{'at'});
		next unless defined $at;
		my $ms = &_power_log_num($e->{'ms'});
		next unless defined $ms && $ms >= 0;
		$ms = $POWER_LOG_LATENCY_MAX_MS if $ms > $POWER_LOG_LATENCY_MAX_MS;
		my $start = &power_log_bucket_start($at, $tier_ms);
		next unless defined $start;
		my $st = $stats{$start} ||= {
			n => 0, sum => 0, max => undef, kinds => {},
			device => $e->{'device'}, device_name => $e->{'device_name'},
			kind => $e->{'kind'}, version => $e->{'version'},
		};
		$st->{'n'}++;
		$st->{'sum'} += $ms;
		$st->{'max'} = $ms if !defined $st->{'max'} || $ms > $st->{'max'};
		my $kind = &_power_log_latency_kind($e->{'kind'});
		my $ke = $st->{'kinds'}{$kind} ||= { n => 0, total_ms => 0, max_ms => undef };
		$ke->{'n'}++;
		$ke->{'total_ms'} += $ms;
		$ke->{'max_ms'} = $ms if !defined $ke->{'max_ms'} || $ms > $ke->{'max_ms'};
		$st->{'device_name'} ||= $e->{'device_name'};
		$st->{'version'} ||= $e->{'version'};
	}
	foreach my $start ( sort { $a <=> $b } keys %stats ) {
		my $st = $stats{$start};
		if (exists $by_start{$start}) {
			&_power_log_latency_apply($out[$by_start{$start}], $st);
			next;
		}
		my $b = &_power_log_finish_bucket(&_power_log_new_bucket(
			$st->{'device'} // ($opt{'device'} // ''),
			$st->{'device_name'},
			$st->{'kind'} // 'machine',
			$tier,
			$start,
			$tier_ms,
		));
		$b->{'version'} = &_power_log_str($st->{'version'}) if defined $st->{'version'} && length($st->{'version'} // '');
		$b->{'server_time'} = $opt{'now'} if defined $opt{'now'};
		$b->{'ost'} = $opt{'now'} if defined $opt{'now'};
		$b->{'device_name'} ||= $st->{'device_name'};
		&_power_log_latency_apply($b, $st);
		$by_start{$start} = scalar @out;
		push @out, $b;
	}
	return \@out;
}

sub _power_log_house_db {
	my $db = eval {
		my ($conn) = &database_grabber();
		return $conn if ref $conn && $conn->can('engine');
		return undef;
	};
	return $db;
}

sub power_log_upsert_bucket {
	my ($b) = @_;
	return 0 unless ref $b eq 'HASH' && defined $b->{'device'} && defined $b->{'tier'} && defined $b->{'bucket_start'};
	my $now = &rightNow();
	$b->{'server_time'} = $now unless defined $b->{'server_time'} && length($b->{'server_time'} // '');
	$b->{'ost'} = $now unless defined $b->{'ost'} && length($b->{'ost'} // '');
	$b->{'uuid'} = &power_log_bucket_uuid($b->{'device'}, $b->{'tier'}, $b->{'bucket_start'})
		unless defined $b->{'uuid'} && length($b->{'uuid'} // '');
	my $db = &_power_log_house_db();
	if ($db && $db->can('engine') && $db->engine ne 'sqlite') {
		# Default jawnql engine: write the typed row (native integers/reals, not
		# VARCHAR text) through JawnOS::DB/jawnqld, updating an existing bucket
		# for the same uuid instead of replacing the row. The SQLite rollback
		# handle takes over when the jawnql write is refused.
		my $typed = &power_log_typed_bucket($b);
		my $ok = eval {
			my $res = $db->query('select uuid from power_bucket where uuid = ? limit 1', $b->{'uuid'});
			my $rows = $res ? $res->hashes : [];
			if ($rows && eval { @{$rows} }) {
				$db->update('power_bucket', $typed, { uuid => $b->{'uuid'} });
			}
			else {
				$db->insert('power_bucket', $typed);
			}
			1;
		};
		return 1 if $ok;
		my $sqlite = eval { $db->db };
		if ($sqlite) {
			my @vals = map { $b->{$_} } @POWER_LOG_BUCKET_COLS;
			my $sql = 'insert or replace into power_bucket (' . join(', ', @POWER_LOG_BUCKET_COLS) . ') values ('
				. join(', ', ('?') x scalar(@POWER_LOG_BUCKET_COLS)) . ')';
			my $res = eval { $sqlite->query($sql, @vals) };
			return $res ? 1 : 0;
		}
		return 0;
	}
	my @vals = map { $b->{$_} } @POWER_LOG_BUCKET_COLS;
	my $sql = 'insert or replace into power_bucket (' . join(', ', @POWER_LOG_BUCKET_COLS) . ') values ('
		. join(', ', ('?') x scalar(@POWER_LOG_BUCKET_COLS)) . ')';
	my $res = eval { &subs::db_query($sql, @vals) };
	return $res ? 1 : 0;
}

sub power_log_upsert_buckets {
	my ($buckets, $now) = @_;
	$buckets = [] unless ref $buckets eq 'ARRAY';
	my $n = 0;
	foreach my $b ( @{$buckets} ) {
		$b->{'server_time'} = $now if defined $now;
		$b->{'ost'} = $now if defined $now;
		$n++ if &power_log_upsert_bucket($b);
	}
	return $n;
}

sub power_log_sample {
	my ($row) = @_;
	return 0 unless ref $row eq 'HASH';
	$row = { %{$row} };
	$row->{'version'} = &subs::jawn_version() unless defined $row->{'version'} && length($row->{'version'} // '');
	$row->{'server_time'} = &rightNow() unless defined $row->{'server_time'} && length($row->{'server_time'} // '');
	$row->{'ost'} = $row->{'server_time'} unless defined $row->{'ost'} && length($row->{'ost'} // '');
	my $res = eval { &subs::db_insert('power_sample', $row) };
	return $res ? 1 : 0;
}

sub power_log_last_sample {
	my ($device) = @_;
	return undef unless defined $device && length $device;
	my $row = eval {
		&subs::db_query(
			'select device, screen_on, status, power_source, power_plan, webui_visible, cast(at as integer) as at '
			. 'from power_sample where device = ? order by cast(at as integer) desc limit 1',
			$device
		)->hashes->[0];
	};
	return ref $row eq 'HASH' ? $row : undef;
}

sub _power_log_state_changed {
	my ($prev, $row) = @_;
	return 1 unless ref $prev eq 'HASH';
	foreach my $k ( qw(screen_on status power_source power_plan webui_visible) ) {
		my $a = defined $prev->{$k} ? "$prev->{$k}" : '';
		my $b = defined $row->{$k} ? "$row->{$k}" : '';
		return 1 if $a ne $b;
	}
	return 0;
}

sub _power_log_should_insert {
	my ($prev, $row, $now, $gap_ms) = @_;
	$gap_ms = $POWER_LOG_SAMPLE_MS unless defined $gap_ms;
	return 1 unless ref $prev eq 'HASH';
	return 1 if &_power_log_state_changed($prev, $row);
	my $last_at = &_power_log_num($prev->{'at'});
	return 1 unless defined $last_at;
	return 1 if $now - $last_at >= $gap_ms;
	return 0;
}

# One 60-second sample of this machine. Inputs can be passed in for a test or
# are read from the same helpers the System panel uses.
sub power_log_tick {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	$now = &rightNow() unless defined $now;
	my $device = $opts->{'device'} // (eval { &signatorial_designer() } || eval { &machine_hostname() } || 'this-machine');
	my $device_name = $opts->{'device_name'} // (eval { &machine_hostname() } || '');
	my $version = $opts->{'version'} // (eval { &subs::jawn_version() } || '');

	my $battery = exists $opts->{'battery'} ? $opts->{'battery'} : eval { &subs::battery_sample() };
	$battery = {} unless ref $battery eq 'HASH';
	my $usage = exists $opts->{'usage'} ? $opts->{'usage'} : eval { &subs::system_usage_sample() };
	$usage = {} unless ref $usage eq 'HASH';
	my $applied = exists $opts->{'applied'} ? $opts->{'applied'} : eval { &subs::power_last_applied() };
	$applied = {} unless ref $applied eq 'HASH';
	my $cpu = exists $opts->{'cpu'} ? $opts->{'cpu'} : eval { &subs::power_cpu_read() };
	$cpu = {} unless ref $cpu eq 'HASH';

	my $mobile = (eval { &subs::device_setter() } || '') eq 'mobile' || (($battery->{'source'} // '') eq 'bridge');
	my $state = exists $opts->{'phone_state'} ? $opts->{'phone_state'} : undef;
	if (!defined $state && $mobile) {
		$state = eval { &subs::device_call('device.state', {}, 2) };
	}
	$state = {} unless ref $state eq 'HASH';

	my $webui_visible = $opts->{'webui_visible'};
	if (!defined $webui_visible) {
		my $pres = eval { &subs::cache_get({ app => 'power_log', context => 'presence', subcontext => $device }) };
		$webui_visible = $pres if defined $pres && !ref $pres;
	}

	# A phone WebView never fires visibilitychange when the handset screen
	# goes off, so its presence cache can stay "visible". A mobile/bridge
	# device with the screen off cannot be showing the WebUI, so reconcile
	# the sample to hidden: the rollup and the WebUI on/off drain split then
	# do not count screen-off time as foreground WebUI use (job 00000450).
	# The live WebView render/idle pause is the app's WebView.onPause/onStop.
	my $screen_on = &_power_log_flag($state->{'screen_on'});
	if ($mobile && defined $screen_on && $screen_on == 0) {
		$webui_visible = 0;
	}

	my $status = lc(&_power_log_str($battery->{'status'}) // '');
	my $source = &_power_log_str($opts->{'power_source'});
	# A phone's saved/applied plan is the laptop's record, not its own: the
	# handset status is the authority there. A cable word of "UNPLUGGED" is not
	# a plugged cable either.
	$source = &_power_log_str($applied->{'source'}) if !defined $source && !$mobile;
	if (!defined $source) {
		my $plugged = lc(&_power_log_str($battery->{'plugged'}) // '');
		my $plugged_ok = length $plugged && $plugged !~ /^(?:unplugged|none|unknown)$/;
		if ($status eq 'charging' || $status eq 'full' || $plugged_ok) {
			$source = 'ac';
		}
		elsif ($status eq 'discharging') {
			$source = 'battery';
		}
	}
	my $plan = $mobile ? undef : &_power_log_str($applied->{'plan'});
	$plan = 'saver' if defined $plan && lc($plan) eq 'powersaver';
	$plan = undef if defined $plan && !&subs::power_plan_valid($plan);

	my $row = {
		device => $device,
		device_name => $device_name,
		kind => $opts->{'kind'} || 'machine',
		version => $version,
		at => $now,
		source => $battery->{'source'} || $opts->{'source'} || 'none',
		pct => &_power_log_num($battery->{'percentage'}),
		status => $status,
		temp_c => &_power_log_num($battery->{'temperature'}),
		voltage => &_power_log_num($battery->{'voltage'}),
		current_ma => &_power_log_num($battery->{'current'}),
		power_w => &_power_log_num($battery->{'power'}),
		cpu_pct => &_power_log_num($usage->{'cpu'}),
		cpu_scope => &_power_log_str($usage->{'cpu_scope'}),
		mem_pct => &_power_log_num($usage->{'mem'}),
		cores => &_power_log_num($usage->{'cores'}),
		screen_on => $screen_on,
		webui_visible => &_power_log_flag($webui_visible),
		battery_saver => &_power_log_flag($state->{'battery_saver'}),
		thermal_status => &_power_log_num($state->{'thermal_status'}),
		power_source => $source,
		power_plan => $plan,
		plan_limit => &_power_log_num($applied->{'limit'}),
		plan_boost => defined $applied->{'boost'} ? (&_power_log_flag($applied->{'boost'}) // undef) : undef,
		governor => &_power_log_str($cpu->{'governor'}),
		epp => &_power_log_str($cpu->{'epp'}),
		firmware_profile => &_power_log_str($cpu->{'firmware_profile'}),
		cpu_temp_c => &_power_log_num($cpu->{'temp_c'}),
		fan_rpm => &_power_log_num($cpu->{'fan_rpm'}),
	};
	my $prev = exists $opts->{'prev'} ? $opts->{'prev'} : &power_log_last_sample($device);
	unless ($opts->{'force'} || &_power_log_should_insert($prev, $row, $now, $POWER_LOG_SAMPLE_MS)) {
		return { ok => 1, inserted => 0, skipped => 'recent', device => $device };
	}
	$row->{'uuid'} = $opts->{'uuid'} if defined $opts->{'uuid'};
	if (ref $opts->{'insert_row'} eq 'CODE') {
		$opts->{'insert_row'}->($row);
		return { ok => 1, inserted => 1, device => $device, row => $row };
	}
	my $ok = &power_log_sample($row);
	return { ok => $ok ? 1 : 0, inserted => $ok ? 1 : 0, device => $device, error => ($ok ? undef : 'insert failed') };
}

# Embedded boards are logged at their own pass cadence (no screen, WebUI or
# plan of their own). A board row is kept at most one per four minutes unless
# its battery or status moved.
sub power_log_board_tick {
	my ($devices, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	$devices = &_power_log_array($devices);
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	my $version = $opts->{'version'} // (eval { &subs::jawn_version() } || '');
	my $inserted = 0;
	foreach my $d ( @{$devices} ) {
		next unless ref $d eq 'HASH';
		my $chip = &_power_log_str($d->{'chip_id'});
		next unless defined $chip;
		next unless $d->{'online'};
		next unless defined &_power_log_num($d->{'battery'});
		my $usage = ref $d->{'usage'} eq 'HASH' ? $d->{'usage'} : {};
		my $mv = &_power_log_num($d->{'battery_mv'});
		my $row = {
			device => $chip,
			device_name => &_power_log_str($d->{'name'}) // &_power_log_str($d->{'model'}) // &_power_log_str($d->{'purpose'}),
			kind => 'board',
			version => $version,
			at => $now,
			source => 'board',
			pct => &_power_log_num($d->{'battery'}),
			status => lc(&_power_log_str($d->{'status'}) // ''),
			voltage => defined $mv ? &_power_log_round($mv / 1000, 4) : undef,
			cpu_pct => &_power_log_num($usage->{'cpu'}),
			cpu_scope => &_power_log_str($usage->{'cpu_scope'}),
			mem_pct => &_power_log_num($usage->{'mem'}),
			cores => &_power_log_num($usage->{'cores'}),
		};
		my $prev = (exists $opts->{'prev'} && ref($opts->{'prev'}) eq 'HASH' && ref($opts->{'prev'}{$chip}) eq 'HASH')
			? $opts->{'prev'}{$chip} : &power_log_last_sample($chip);
		unless ($opts->{'force'} || &_power_log_should_insert($prev, $row, $now, $POWER_LOG_BOARD_GAP_MS)) {
			next;
		}
		if (ref $opts->{'insert_row'} eq 'CODE') {
			$opts->{'insert_row'}->($row);
			$inserted++;
			next;
		}
		$inserted++ if &power_log_sample($row);
	}
	return { ok => 1, inserted => $inserted };
}

# Roll the raw samples up into the 15m, 1h and 6h tiers. Every tier is built
# before any prune, and coarser tiers are built from the finer rows.
sub power_log_rollup {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	my %devices;
	foreach my $q ( 'select distinct device from power_sample', 'select distinct device from power_bucket', 'select distinct device from webui_latency' ) {
		my $rows = eval { &subs::db_query($q)->hashes } || [];
		foreach my $r ( @{$rows} ) {
			my $d = &_power_log_str($r->{'device'});
			$devices{$d} = 1 if defined $d;
		}
	}
	my ($raw_rows, $built) = (0, 0);
	foreach my $device ( sort keys %devices ) {
		my $samples = eval {
			&subs::db_query(
				'select * from power_sample where device = ? order by cast(at as integer) asc',
				$device
			)->hashes;
		} || [];
		$raw_rows += scalar @{$samples};
		my $latency = eval {
			&subs::db_query(
				'select * from webui_latency where device = ? order by cast(at as integer) asc',
				$device
			)->hashes;
		} || [];
		my $buckets = scalar @{$samples} ? &power_log_build_buckets($samples, '15m', now => $now) : [];
		$buckets = &power_log_attach_latency($buckets, $latency, '15m', now => $now) if scalar @{$latency};
		$built += &power_log_upsert_buckets($buckets, $now) if scalar @{$buckets};
		foreach my $step ( [ '15m', '1h' ], [ '1h', '6h' ] ) {
			my ($from_tier, $to_tier) = @{$step};
			my $finer = eval {
				&subs::db_query(
					'select * from power_bucket where device = ? and tier = ? order by cast(bucket_start as integer) asc',
					$device, $from_tier
				)->hashes;
			} || [];
			next unless scalar @{$finer};
			my $coarser = &power_log_coarsen_buckets($finer, $to_tier, now => $now);
			$built += &power_log_upsert_buckets($coarser, $now);
		}
	}
	return { ok => 1, devices => scalar(keys %devices), raw_rows => $raw_rows, buckets => $built };
}

sub power_log_prune {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	my %deleted;
	my $raw_cut = $now - $POWER_LOG_RAW_RETENTION_MS;
	my $r;
	$r = eval { &subs::db_query('delete from power_sample where cast(at as integer) < ?', $raw_cut) };
	$deleted{'power_sample'} = $r ? ($r->rows || 0) : 0;
	$r = eval { &subs::db_query(q{delete from webui_presence where cast(coalesce(nullif(ended_at, ''), started_at) as integer) < ?}, $raw_cut) };
	$deleted{'webui_presence'} = $r ? ($r->rows || 0) : 0;
	$r = eval { &subs::db_query('delete from webui_latency where cast(at as integer) < ?', $raw_cut) };
	$deleted{'webui_latency'} = $r ? ($r->rows || 0) : 0;
	foreach my $t ( @POWER_LOG_TIERS ) {
		my $cut = $now - $t->{'retention_ms'};
		my $key = 'power_bucket_' . $t->{'tier'};
		my $res = eval {
			&subs::db_query(
				'delete from power_bucket where tier = ? and cast(bucket_start as integer) < ?',
				$t->{'tier'}, $cut
			);
		};
		$deleted{$key} = $res ? ($res->rows || 0) : 0;
	}
	return { ok => 1, deleted => \%deleted, now => $now };
}

sub power_log_maintenance {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	my $rolled = eval { &power_log_rollup({ now => $now }) };
	if (ref $rolled ne 'HASH' || !$rolled->{'ok'}) {
		return { ok => 0, error => ($@ || 'rollup failed'), now => $now };
	}
	my $pruned = eval { &power_log_prune({ now => $now }) };
	$pruned = { ok => 0, error => ($@ || 'prune failed') } unless ref $pruned eq 'HASH' && $pruned->{'ok'};
	return { ok => $pruned->{'ok'} ? 1 : 0, rollup => $rolled, prune => $pruned, now => $now };
}

# ---- the history read and the calculation ----------------------------------

sub _power_log_rate {
	my ($drop, $hours) = @_;
	$drop = &_power_log_num($drop);
	$hours = &_power_log_num($hours);
	return undef unless defined $drop && defined $hours && $hours >= $POWER_LOG_RATE_MIN_HOURS;
	return &_power_log_round($drop / $hours, 2);
}

sub _power_log_median {
	my (@v) = sort { $a <=> $b } grep { defined $_ } @_;
	return undef unless @v;
	my $n = scalar @v;
	return $n % 2 ? $v[int($n / 2)] : ($v[$n / 2 - 1] + $v[$n / 2]) / 2;
}

sub power_log_history_summary {
	my ($buckets, $from, $to) = @_;
	$buckets = &_power_log_array($buckets);
	my @out;
	my (%plan_total, %source_total, %sum);
	my ($lat_n, $lat_sum, $lat_max, %lat_kinds) = (0, 0, undef);
	foreach my $k ( qw(
		drop_pct discharge_hours
		drop_screen_on discharge_screen_on drop_screen_off discharge_screen_off
		drop_webui_on discharge_webui_on drop_webui_off discharge_webui_off
		screen_on_hours webui_on_hours charge_hours ac_hours span_hours samples
	) ) {
		$sum{$k} = 0;
	}
	my ($version, $bmin, $bmax, $first_start);
	foreach my $b ( @{$buckets} ) {
		next unless ref $b eq 'HASH';
		my $start = &_power_log_num($b->{'bucket_start'});
		next unless defined $start;
		$first_start = $start if !defined $first_start || $start < $first_start;
		my $end = &_power_log_num($b->{'bucket_end'}) // $start;
		my %plan = &_power_log_seconds_hash($b->{'plan_seconds'});
		my %source = &_power_log_seconds_hash($b->{'source_seconds'});
		my $row = {
			start => $start,
			end => $end,
			samples => int(&_power_log_num($b->{'samples'}) // 0),
			version => &_power_log_str($b->{'version'}),
			battery_start => &_power_log_num($b->{'battery_start'}),
			battery_end => &_power_log_num($b->{'battery_end'}),
			battery_min => &_power_log_num($b->{'battery_min'}),
			battery_max => &_power_log_num($b->{'battery_max'}),
			battery_avg => &_power_log_num($b->{'battery_avg'}),
			pph => &_power_log_rate($b->{'drop_pct'}, $b->{'discharge_hours'}),
			pph_screen_on => &_power_log_rate($b->{'drop_screen_on'}, $b->{'discharge_screen_on'}),
			pph_screen_off => &_power_log_rate($b->{'drop_screen_off'}, $b->{'discharge_screen_off'}),
			pph_webui_on => &_power_log_rate($b->{'drop_webui_on'}, $b->{'discharge_webui_on'}),
			pph_webui_off => &_power_log_rate($b->{'drop_webui_off'}, $b->{'discharge_webui_off'}),
			screen_on_hours => &_power_log_round(&_power_log_num($b->{'screen_on_hours'}) // 0, 4),
			webui_on_hours => &_power_log_round(&_power_log_num($b->{'webui_on_hours'}) // 0, 4),
			cpu_avg => &_power_log_num($b->{'cpu_avg'}),
			cpu_max => &_power_log_num($b->{'cpu_max'}),
			mem_avg => &_power_log_num($b->{'mem_avg'}),
			plan_seconds => \%plan,
			source_seconds => \%source,
			latency_ms => &_power_log_num($b->{'latency_ms'}),
			latency_max => &_power_log_num($b->{'latency_max'}),
			latency_n => int(&_power_log_num($b->{'latency_n'}) // 0),
			latency_kinds => &_power_log_latency_kinds_parse($b->{'latency_kinds'}),
		};
		push @out, $row;
		$version = $row->{'version'} if defined $row->{'version'} && length $row->{'version'};
		$bmin = $row->{'battery_min'} if defined $row->{'battery_min'} && (!defined $bmin || $row->{'battery_min'} < $bmin);
		$bmax = $row->{'battery_max'} if defined $row->{'battery_max'} && (!defined $bmax || $row->{'battery_max'} > $bmax);
		foreach my $k ( keys %sum ) {
			$sum{$k} += ( &_power_log_num($b->{$k}) // 0 );
		}
		$plan_total{$_} += ( &_power_log_num($plan{$_}) // 0 ) for keys %plan;
		$source_total{$_} += ( &_power_log_num($source{$_}) // 0 ) for keys %source;
		my $ln = int(&_power_log_num($b->{'latency_n'}) // 0);
		if ($ln > 0) {
			my $lk = $row->{'latency_kinds'};
			my $lsum = 0;
			my $lknown = 0;
			foreach my $kind ( keys %{$lk} ) {
				my $kn = int(&_power_log_num($lk->{$kind}{'n'}) // 0);
				my $kt = &_power_log_num($lk->{$kind}{'total_ms'}) // 0;
				my $km = &_power_log_num($lk->{$kind}{'max_ms'});
				$lsum += $kt;
				$lknown += $kn;
				my $dst = $lat_kinds{$kind} ||= { n => 0, total_ms => 0, max_ms => undef };
				$dst->{'n'} += $kn;
				$dst->{'total_ms'} += $kt;
				$dst->{'max_ms'} = $km if defined $km && (!defined $dst->{'max_ms'} || $km > $dst->{'max_ms'});
			}
			$lsum = $ln * ($row->{'latency_ms'} // 0) if $lknown != $ln;
			$lat_n += $ln;
			$lat_sum += $lsum;
			$lat_max = $row->{'latency_max'} if defined $row->{'latency_max'} && (!defined $lat_max || $row->{'latency_max'} > $lat_max);
		}
	}
	my $summary = {
		pph => &_power_log_rate($sum{'drop_pct'}, $sum{'discharge_hours'}),
		pph_screen_on => &_power_log_rate($sum{'drop_screen_on'}, $sum{'discharge_screen_on'}),
		pph_screen_off => &_power_log_rate($sum{'drop_screen_off'}, $sum{'discharge_screen_off'}),
		pph_webui_on => &_power_log_rate($sum{'drop_webui_on'}, $sum{'discharge_webui_on'}),
		pph_webui_off => &_power_log_rate($sum{'drop_webui_off'}, $sum{'discharge_webui_off'}),
		screen_on_hours => &_power_log_round($sum{'screen_on_hours'}, 4),
		webui_on_hours => &_power_log_round($sum{'webui_on_hours'}, 4),
		discharge_hours => &_power_log_round($sum{'discharge_hours'}, 4),
		charge_hours => &_power_log_round($sum{'charge_hours'}, 4),
		ac_hours => &_power_log_round($sum{'ac_hours'}, 4),
		span_hours => &_power_log_round($sum{'span_hours'}, 4),
		samples => int($sum{'samples'}),
		battery_min => $bmin,
		battery_max => $bmax,
		version => $version,
		plan_seconds => { map { $_ => &_power_log_round($plan_total{$_}, 1) } keys %plan_total },
		source_seconds => { map { $_ => &_power_log_round($source_total{$_}, 1) } keys %source_total },
		latency_n => int($lat_n),
		latency_ms => $lat_n > 0 ? &_power_log_round($lat_sum / $lat_n, 2) : undef,
		latency_max => defined $lat_max ? &_power_log_round($lat_max, 2) : undef,
		latency_kinds => {
			map {
				$_ => {
					n => int($lat_kinds{$_}{'n'} // 0),
					ms => ($lat_kinds{$_}{'n'} ? &_power_log_round(($lat_kinds{$_}{'total_ms'} // 0) / $lat_kinds{$_}{'n'}, 2) : undef),
					max_ms => (defined $lat_kinds{$_}{'max_ms'} ? &_power_log_round($lat_kinds{$_}{'max_ms'}, 2) : undef),
				}
			} grep { ($lat_kinds{$_}{'n'} // 0) > 0 } keys %lat_kinds
		},
	};
	# Last 24 hours: the live figure the card leads with.
	my $last_day = defined $to ? $to - 86_400_000 : undef;
	if (defined $last_day) {
		my ($d, $h) = (0, 0);
		foreach my $src ( @{$buckets} ) {
			next unless ref $src eq 'HASH';
			my $start = &_power_log_num($src->{'bucket_start'});
			next unless defined $start && $start >= $last_day;
			$d += ( &_power_log_num($src->{'drop_pct'}) // 0 );
			$h += ( &_power_log_num($src->{'discharge_hours'}) // 0 );
		}
		$summary->{'pph_24h'} = &_power_log_rate($d, $h);
	}
	# Takeoff: the first run of two buckets at least 1.5x the first day's median.
	my @series = grep { defined $_->{'pph'} && $_->{'pph'} > 0 } @out;
	my ($takeoff, @notable);
	if (@series) {
		my $base_end = $first_start + 86_400_000;
		my @base = grep { $_->{'start'} < $base_end } @series;
		@base = @series if scalar(@base) < 2 && scalar(@series) >= 2;
		my $baseline = &_power_log_median(map { $_->{'pph'} } @base);
		if (defined $baseline && $baseline > 0) {
			my $threshold = $baseline * 1.5;
			my @run;
			my $flush = sub {
				return unless scalar(@run) >= 2;
				my $peak = (sort { $b <=> $a } map { $_->{'pph'} } @run)[0];
				my $item = {
					at => $run[0]{'start'},
					pph => &_power_log_round($peak, 2),
					baseline => &_power_log_round($baseline, 2),
					ratio => &_power_log_round($peak / $baseline, 2),
				};
				push @notable, $item;
				$takeoff ||= { %{$item} };
				@run = ();
			};
			foreach my $b ( @series ) {
				if ($b->{'pph'} >= $threshold) {
					push @run, $b;
				}
				else {
					$flush->();
				}
			}
			$flush->();
		}
	}
	$summary->{'takeoff'} = $takeoff;
	return { buckets => \@out, summary => $summary, notable => \@notable };
}

sub power_log_history {
	my ($device, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $to = defined $opts->{'to'} ? &_power_log_num($opts->{'to'}) : &rightNow();
	$to = &rightNow() unless defined $to;
	my $from = defined $opts->{'from'} ? &_power_log_num($opts->{'from'}) : $to - 7 * 86_400_000;
	$from = $to - 7 * 86_400_000 unless defined $from;
	if ($from > $to) { my $t = $from; $from = $to; $to = $t; }
	my $requested = defined $opts->{'tier'} && &power_log_tier_valid($opts->{'tier'}) ? $opts->{'tier'} : undef;
	my $tier = $requested;
	if (!defined $tier) {
		my $span = $to - $from;
		$tier = $span <= 2 * 86_400_000 ? '15m' : ($span <= 14 * 86_400_000 ? '1h' : '6h');
	}
	my $read = sub {
		my ($t) = @_;
		return eval {
			&subs::db_query(
				'select * from power_bucket where device = ? and tier = ? '
				. 'and cast(bucket_start as integer) >= ? and cast(bucket_start as integer) <= ? '
				. 'order by cast(bucket_start as integer) asc',
				$device, $t, $from, $to
			)->hashes;
		} || [];
	};
	my $rows = $read->($tier);
	if (!scalar @{$rows}) {
		foreach my $fallback ( '15m', '1h', '6h' ) {
			next if $fallback eq $tier;
			my $try = $read->($fallback);
			if (scalar @{$try}) { $rows = $try; $tier = $fallback; last; }
		}
	}
	if (!scalar @{$rows}) {
		# No bucket yet: build the window straight from raw samples.
		my $raw = eval {
			&subs::db_query(
				'select * from power_sample where device = ? and cast(at as integer) >= ? and cast(at as integer) <= ? '
				. 'order by cast(at as integer) asc',
				$device, $from, $to
			)->hashes;
		} || [];
		if (scalar @{$raw}) {
			$rows = &power_log_build_buckets($raw, $tier);
		}
		my $lat = eval {
			&subs::db_query(
				'select * from webui_latency where device = ? and cast(at as integer) >= ? and cast(at as integer) <= ? '
				. 'order by cast(at as integer) asc',
				$device, $from, $to
			)->hashes;
		} || [];
		if (scalar @{$lat}) {
			$rows = &power_log_attach_latency($rows, $lat, $tier);
		}
	}
	my $sum = &power_log_history_summary($rows, $from, $to);
	my $device_name;
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		$device_name = &_power_log_str($r->{'device_name'}) if defined $r->{'device_name'} && length($r->{'device_name'} // '');
		last if defined $device_name;
	}
	return {
		ok => 1,
		device => $device,
		device_name => $device_name,
		kind => (ref($rows->[0]) eq 'HASH' ? ($rows->[0]{'kind'} || 'machine') : 'machine'),
		version => $sum->{'summary'}{'version'},
		from => $from,
		to => $to,
		tier => $tier,
		buckets => $sum->{'buckets'},
		summary => $sum->{'summary'},
		notable => $sum->{'notable'},
	};
}

# ---- WebUI interaction latency (browser-measured, machine-local) ----------

# Keep the current bucket's latency fields current at every tier so any History
# range sees a fresh reading without waiting for the hourly rollup. The next
# rollup rebuilds the tiers from the raw events and lands the same totals.
sub _power_log_latency_bucket_add {
	my ($device, $device_name, $kind, $at, $ms, $version, $now) = @_;
	my $added = 0;
	foreach my $tier_info ( @POWER_LOG_TIERS ) {
		my $tier = $tier_info->{'tier'};
		my $tier_ms = $tier_info->{'ms'};
		my $start = &power_log_bucket_start($at, $tier_ms);
		next unless defined $start;
		my $found = eval {
			&subs::db_query(
				'select * from power_bucket where device = ? and tier = ? and cast(bucket_start as integer) = ? limit 1',
				$device, $tier, $start
			)->hashes->[0];
		};
		my $b = ref $found eq 'HASH' ? $found : undef;
		if (!$b) {
			$b = &_power_log_finish_bucket(&_power_log_new_bucket($device, $device_name, 'machine', $tier, $start, $tier_ms));
			$b->{'version'} = $version if defined $version && length($version // '');
			$b->{'server_time'} = $now;
			$b->{'ost'} = $now;
		}
		&_power_log_latency_apply($b, {
			n => 1, sum => $ms, max => $ms,
			kinds => { $kind => { n => 1, total_ms => $ms, max_ms => $ms } },
		});
		$b->{'server_time'} = $now;
		$b->{'ost'} = $now;
		$added += &power_log_upsert_bucket($b);
	}
	return $added;
}

# One browser-measured interaction latency in milliseconds. kind is one of
# appointment_open, appointment_record, window_open or page_load; the raw row stays on
# this machine and feeds the general latency in power_bucket.
sub webui_latency_record {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	$now = &rightNow() unless defined $now;
	my $device = defined $opts->{'device'} && length $opts->{'device'}
		? $opts->{'device'}
		: (eval { &signatorial_designer() } || eval { &machine_hostname() } || 'this-machine');
	my $device_name = $opts->{'device_name'} // (eval { &machine_hostname() } || '');
	my $kind = &_power_log_latency_kind($opts->{'kind'});
	return { ok => 0, error => 'unknown latency kind' } unless grep { $_ eq $kind } @POWER_LOG_LATENCY_KINDS;
	my $ms = &_power_log_num($opts->{'ms'});
	return { ok => 0, error => 'latency is not a number' } unless defined $ms && $ms >= 0;
	$ms = $POWER_LOG_LATENCY_MAX_MS if $ms > $POWER_LOG_LATENCY_MAX_MS;
	my $at = &_power_log_num($opts->{'at'});
	$at = $now unless defined $at && $at <= $now + 300_000 && $at >= $now - 86_400_000;
	my $device_id = ($opts->{'device_id'} // '') . '';
	$device_id =~ s/[^A-Za-z0-9._:-]//g;
	$device_id = substr($device_id, 0, 255);
	my $tab = ($opts->{'browser_tab_id'} // '') . '';
	$tab =~ s/[<>]//g;
	$tab = substr($tab, 0, 255);
	my $row = {
		uuid => 'wl_' . &subs::random_string_creator(15),
		device => $device,
		device_name => $device_name,
		device_id => $device_id,
		browser_tab_id => $tab,
		kind => $kind,
		app => substr(&_power_log_str($opts->{'app'}) // '', 0, 255),
		ms => &_power_log_round($ms, 1),
		at => $at,
		version => (eval { &subs::jawn_version() } || ''),
		server_time => $now,
		ost => $now,
	};
	my $ok = eval { &subs::db_insert('webui_latency', $row) } ? 1 : 0;
	if ($ok) {
		eval { &_power_log_latency_bucket_add($device, $device_name, $kind, $at, $ms, $row->{'version'}, $now) };
	}
	return { ok => $ok, device => $device, kind => $kind, ms => $row->{'ms'}, at => $at, error => ($ok ? undef : 'insert failed') };
}

# The general WebUI latency for a window of raw events (default the last hour),
# condensed across every kind and broken down per kind for the health strip.
sub webui_latency_summary {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	$now = &rightNow() unless defined $now;
	my $to = defined $opts->{'to'} ? &_power_log_num($opts->{'to'}) : $now;
	$to = $now unless defined $to;
	my $since = defined $opts->{'since'} ? &_power_log_num($opts->{'since'}) : $to - 3_600_000;
	$since = $to - 3_600_000 unless defined $since;
	$since = $to - $POWER_LOG_RAW_RETENTION_MS if $since < $to - $POWER_LOG_RAW_RETENTION_MS;
	my $device = defined $opts->{'device'} && length $opts->{'device'}
		? $opts->{'device'}
		: (eval { &signatorial_designer() } || eval { &machine_hostname() } || '');
	my $rows = eval {
		&subs::db_query(
			'select kind, count(*) as n, sum(cast(ms as real)) as total_ms, max(cast(ms as real)) as max_ms '
			. 'from webui_latency where device = ? and cast(at as integer) >= ? and cast(at as integer) <= ? group by kind',
			$device, $since, $to
		)->hashes;
	} || [];
	my ($n, $sum, $max) = (0, 0, undef);
	my %kinds;
	foreach my $r ( @{$rows} ) {
		next unless ref $r eq 'HASH';
		my $kind = &_power_log_latency_kind($r->{'kind'});
		my $rn = int(&_power_log_num($r->{'n'}) // 0);
		next unless $rn > 0;
		my $rt = &_power_log_num($r->{'total_ms'}) // 0;
		my $rm = &_power_log_num($r->{'max_ms'});
		$n += $rn;
		$sum += $rt;
		$max = $rm if defined $rm && (!defined $max || $rm > $max);
		$kinds{$kind} = {
			n => $rn,
			ms => &_power_log_round($rt / $rn, 2),
			max_ms => (defined $rm ? &_power_log_round($rm, 2) : undef),
		};
	}
	return {
		ok => 1,
		device => $device,
		since => $since,
		to => $to,
		latency_n => int($n),
		latency_ms => ($n > 0 ? &_power_log_round($sum / $n, 2) : undef),
		latency_max => (defined $max ? &_power_log_round($max, 2) : undef),
		latency_kinds => \%kinds,
	};
}

# ---- WebUI presence (written by the socket handler) -------------------------

sub power_log_presence_open {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	my $device = &_power_log_str($opts->{'device'}) // eval { &signatorial_designer() } // 'this-machine';
	my $device_id = &_power_log_str($opts->{'device_id'}) // '';
	my $tab = &_power_log_str($opts->{'browser_tab_id'}) // '';
	my $existing = eval {
		&subs::db_query(
			'select uuid from webui_presence where ended_at is null and device = ? and browser_tab_id = ? limit 1',
			$device, $tab
		)->hashes->[0];
	};
	if (ref $existing eq 'HASH' && defined $existing->{'uuid'}) {
		eval { &subs::cache_set({ app => 'power_log', context => 'presence', subcontext => $device, warranty => '-1d' }, 1) };
		return { ok => 1, uuid => $existing->{'uuid'}, device => $device, started_at => $now, reused => 1 };
	}
	my $uuid = 'wp_' . &subs::random_string_creator(15);
	my $ok = eval {
		&subs::db_insert('webui_presence', {
			uuid => $uuid,
			device => $device,
			device_id => $device_id,
			browser_tab_id => $tab,
			hostname => &_power_log_str($opts->{'hostname'}) // '',
			app => &_power_log_str($opts->{'app'}) // '',
			started_at => $now,
			ended_at => undef,
			server_time => $now,
			ost => $now,
		});
	};
	eval { &subs::cache_set({ app => 'power_log', context => 'presence', subcontext => $device, warranty => '-1d' }, 1) };
	return { ok => $ok ? 1 : 0, uuid => $uuid, device => $device, started_at => $now };
}

sub power_log_presence_close {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $now = defined $opts->{'now'} ? &_power_log_num($opts->{'now'}) : &rightNow();
	my $device = &_power_log_str($opts->{'device'});
	my $tab = &_power_log_str($opts->{'browser_tab_id'}) // '';
	my $device_id = &_power_log_str($opts->{'device_id'}) // '';
	my @bind = ($now, $tab);
	my $where = 'ended_at is null and browser_tab_id = ?';
	if (defined $device && length $device) { $where .= ' and device = ?'; push @bind, $device; }
	if (length $device_id) { $where .= ' and device_id = ?'; push @bind, $device_id; }
	my $rows = eval { &subs::db_query('update webui_presence set ended_at = ? where ' . $where, @bind) };
	my @still_bind;
	my $still_where = 'ended_at is null';
	if (defined $device && length $device) { $still_where .= ' and device = ?'; push @still_bind, $device; }
	else { $still_where .= ' and browser_tab_id = ?'; push @still_bind, $tab; }
	my $still = eval {
		&subs::db_query('select count(*) as c from webui_presence where ' . $still_where, @still_bind)->hashes->[0]->{'c'};
	} || 0;
	if (defined $device && length $device) {
		eval { &subs::cache_set({ app => 'power_log', context => 'presence', subcontext => $device, warranty => '-1d' }, $still ? 1 : 0) };
	}
	return { ok => $rows ? 1 : 0, closed => ($rows ? ($rows->rows || 0) : 0), still_visible => $still ? 1 : 0 };
}

1;

#!/usr/bin/perl
# coding_transcript_migrate.pl - move coding run steps out of the database
# into per-run JSONL transcript files, and slim what the database keeps.
#
#   perl scripts/coding_transcript_migrate.pl [--db=PATH]
#       [--transcript-dir=DIR] [--apply] [--vacuum] [--run=ID]
#
# Coding run steps used to live in three database copies at once: the
# settings snapshot `coding_run_<id>` (full state, steps included), the
# agent_step rows (observation capped at the 1200-char panel view, reasoning
# at 4000), and a legacy `steps` array inside agent_run.state_json. They now
# live once, in database/coding-runs/<run_id>.jsonl (one JSON object per
# line: seq, action, observation, reasoning, and subagent/at/ms/
# refused_tool/terminal when the step carries them). The database keeps the
# completed agent_turn IO, a slim agent_run, and slim agent_step index rows:
# observation/reasoning whitespace-collapsed and capped at 240 characters,
# action/subagent strings deep-slimmed to 240 characters (arrays cut to
# their first 20 items, numbers untouched - the same digest
# _agent_store_slim_value builds for new rows). This script performs that
# move for runs already stored the old way. It is plain DBI, no subs
# bootstrap, like coding_tools_audit.pl.
#
# Dry-run is the default: it prints a per-run plan and totals and writes
# nothing (the database is opened read-only). --apply performs the writes:
# the transcript file is written first (atomically, via a temp file), then
# the slimming, the state_json strip and any settings delete happen in one
# transaction per run. Re-running --apply is a no-op: a transcript whose
# non-blank line count already matches its step count is left alone, slim
# rows stay slim, a stripped state_json has no steps left to strip, and a
# deleted settings snapshot is already gone. --vacuum (only valid with
# --apply) VACUUMs once at the end and prints the database size before
# and after.
#
# Per run, in order:
#   1. Transcript. Steps come from the agent_step rows ordered by seq -
#      unless there are none, in which case the settings snapshot's own
#      steps array is the source. The JSONL file is (re)written only when
#      it is missing or its line count differs from the step count. When
#      neither source has steps the transcript is skipped (and counted).
#   2. Slim the agent_step rows (apply only). observation/reasoning are
#      whitespace-collapsed and capped at 240 characters including the
#      ellipsis; action_json/subagent_json are decoded, deep-slimmed and
#      re-encoded. A column that does not decode is left untouched and
#      counted as a decode failure.
#   3. Strip the legacy duplicate: when agent_run.state_json decodes to a
#      hash holding a `steps` array, that key is deleted (steps_len is
#      added from the array count when absent) and the row updated.
#   4. Delete the settings snapshot row (app '__president', setting
#      'coding_run_<id>') once the run is terminal - finished or failed,
#      the same pair coding_run_state_save uses. The state comes from
#      agent_run.state, or, when there is no agent_run row, from the
#      snapshot's own state field, and then only when the run's steps
#      (if any) reached a transcript in step 1. A non-terminal run's
#      snapshot is never deleted. `coding_run_for_<conversation>`
#      pointer rows are not snapshots and are never touched.
#
# Defaults: --db is $root/database/jawnos.db; --transcript-dir is
# $ENV{JAWNOS_CODING_TRANSCRIPT_DIR} or $root/database/coding-runs.
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use DBI;
use Encode qw(encode_utf8);
use File::Path qw(make_path);
use JSON::PP ();

# Paths and plan text are arbitrary Unicode: encode character strings on the
# way out instead of warning "Wide character in print". The transcript file
# itself stays '>:raw' and is fed encode_utf8 bytes.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $usage = <<'USAGE';
usage: perl scripts/coding_transcript_migrate.pl [--db=PATH] [--transcript-dir=DIR] [--apply] [--vacuum] [--run=ID]

Move coding run steps from the database copies (settings snapshot, legacy
state_json steps, panel-capped agent_step rows) into per-run JSONL
transcripts, slim the agent_step index rows in place, strip the legacy
steps array out of agent_run.state_json, and delete the settings snapshot
of finished/failed runs. Plain DBI, SQLite; busy_timeout is set and
foreign_keys are off (the SQLite default).

  --db=PATH            database file (default: $root/database/jawnos.db)
  --transcript-dir=DIR transcript directory (default:
                       $JAWNOS_CODING_TRANSCRIPT_DIR or
                       $root/database/coding-runs). One file per run:
                       <run_id>.jsonl, one JSON object per line.
  --apply              perform the writes. Without it the script is a
                       dry-run: it prints a per-run plan plus totals and
                       writes nothing, not even the transcript directory.
  --vacuum             with --apply only: VACUUM once at the end and print
                       the database size before and after.
  --run=ID             process only this numeric run id (default: every
                       agent_run row, plus coding_run_<id> settings rows
                       and agent_step run_ids that have no agent_run row).
  -h, --help           this text.

Slimming (idempotent): agent_step observation/reasoning are
whitespace-collapsed and capped at 240 characters including the trailing
ellipsis; action_json/subagent_json string values over 240 characters are
cut the same way (arrays keep their first 20 items, numbers pass through)
and the JSON is re-encoded. A JSON column that fails to decode is left
untouched and counted. agent_run.state_json loses its legacy steps array
(steps_len is kept/added). settings rows app='__president' setting
'coding_run_<id>' are deleted only for finished/failed runs, never for a
run still going. Example, against a copy, never the live database:
  perl scripts/coding_transcript_migrate.pl --db=/tmp/copy.db \
      --transcript-dir=/tmp/coding-runs --apply --vacuum
USAGE

my ($db_path, $transcript_dir, $apply, $vacuum, $only_run);
while (@ARGV) {
	my $arg = shift @ARGV;
	if ($arg =~ /^--db=(.+)$/) { $db_path = $1; }
	elsif ($arg eq '--db') {
		$db_path = shift @ARGV;
		die "$usage" unless defined $db_path && length $db_path;
	}
	elsif ($arg =~ /^--transcript-dir=(.+)$/) { $transcript_dir = $1; }
	elsif ($arg eq '--transcript-dir') {
		$transcript_dir = shift @ARGV;
		die "$usage" unless defined $transcript_dir && length $transcript_dir;
	}
	elsif ($arg =~ /^--run=(.+)$/) { $only_run = $1; }
	elsif ($arg eq '--run') {
		$only_run = shift @ARGV;
		die "$usage" unless defined $only_run && length $only_run;
	}
	elsif ($arg eq '--apply') { $apply = 1; }
	elsif ($arg eq '--vacuum') { $vacuum = 1; }
	elsif ($arg eq '--help' || $arg eq '-h') { print $usage; exit 0; }
	else { die "unknown argument: $arg (try --help)\n"; }
}
die "--run takes a numeric run id, not '$only_run'\n"
	if defined $only_run && $only_run !~ /^[0-9]+$/;
die "--vacuum only works together with --apply (a dry-run writes nothing to vacuum)\n"
	if $vacuum && !$apply;

my $root = "$FindBin::Bin/..";
$db_path = "$root/database/jawnos.db" unless defined $db_path && length $db_path;
if (!(defined $transcript_dir && length $transcript_dir)) {
	$transcript_dir = (defined $ENV{'JAWNOS_CODING_TRANSCRIPT_DIR'}
		&& length $ENV{'JAWNOS_CODING_TRANSCRIPT_DIR'})
		? $ENV{'JAWNOS_CODING_TRANSCRIPT_DIR'}
		: "$root/database/coding-runs";
}
$transcript_dir =~ s{/+$}{} if length $transcript_dir > 1;
die "database not found: $db_path\n" unless -f $db_path;

# sqlite_unicode so TEXT comes back as Perl characters: the 240 caps are
# character counts, and a cut can never split a multi-byte character.
my $dbh = DBI->connect(
	"dbi:SQLite:dbname=$db_path", '', '',
	{ RaiseError => 1, PrintError => 0, AutoCommit => 1,
		ReadOnly => $apply ? 0 : 1, sqlite_unicode => 1 })
	or die "cannot open the database $db_path: $DBI::errstr\n";
$dbh->do('pragma busy_timeout = 30000');
$dbh->do('pragma foreign_keys = off');
$dbh->do('pragma query_only = on') unless $apply;

my $json = JSON::PP->new->canonical(1)->allow_nonref(1);

sub byte_len {
	my ($text) = @_;
	return 0 unless defined $text;
	return length(encode_utf8("$text"));
}

# The DB digest of one observation/reasoning: collapse whitespace, trim,
# then cap at 240 characters with the ellipsis counted in the cap. This is
# the same cut _agent_store_slim_text applies to new rows, so a migrated
# row is indistinguishable from a fresh one - and a second run changes
# nothing, because 240 characters already fits.
sub slim_text {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text = "$text";
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+//;
	$text =~ s/\s+$//;
	return $text if length($text) <= 240;
	return substr($text, 0, 237) . '...';
}

# Deep-slim a decoded action/subagent structure, mirroring
# _agent_store_slim_value: strings over 240 characters are cut (ellipsis
# counted), arrays keep their first 20 items, numbers, booleans and undef
# pass through so a re-encode keeps their type. Returns (value, changed).
sub deep_slim {
	my ($value) = @_;
	if (ref $value eq 'HASH') {
		my $changed = 0;
		my %slim;
		foreach my $key (keys %{$value}) {
			my ($slimmed, $did) = deep_slim($value->{$key});
			$changed = 1 if $did;
			$slim{$key} = $slimmed;
		}
		return (\%slim, $changed);
	}
	if (ref $value eq 'ARRAY') {
		my $changed = scalar @{$value} > 20 ? 1 : 0;
		my @items = @{$value};
		@items = @items[0 .. 19] if @items > 20;
		my @slim = map { my ($v, $did) = deep_slim($_); $changed = 1 if $did; $v } @items;
		return (\@slim, $changed);
	}
	return ($value, 0) if !defined $value || ref $value;
	return ($value, 0)
		if "$value" =~ /^-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$/;
	return ($value, 0) if length("$value") <= 240;
	return (substr("$value", 0, 237) . '...', 1);
}

# Slim one JSON text column. Returns (new_text, changed, decode_failed);
# new_text is the re-encoded slim JSON when changed, else the raw column.
sub slim_json_column {
	my ($raw) = @_;
	return ($raw, 0, 0) unless defined $raw && length $raw;
	my $decoded = eval { $json->decode($raw) };
	return ($raw, 0, 1) if $@;
	my ($slimmed, $did) = deep_slim($decoded);
	return ($raw, 0, 0) unless $did;
	my $encoded = eval { $json->encode($slimmed) };
	return ($raw, 0, 1) if $@ || !defined $encoded;
	return ($encoded, 1, 0);
}

# One transcript record from a decoded agent_step row, in the shape
# agent_store_transcript_append writes for a new step: action/coerced hash,
# both texts whole, subagent when the row carries one, at from created_at.
sub transcript_step_from_row {
	my ($row, $index) = @_;
	my $action = {};
	if (defined $row->{'action_json'} && length $row->{'action_json'}) {
		my $decoded = eval { $json->decode($row->{'action_json'}) };
		$action = $decoded if !$@ && ref $decoded eq 'HASH';
	}
	my %record = (
		seq         => (defined $row->{'seq'} && $row->{'seq'} =~ /^-?[0-9]+$/)
			? $row->{'seq'} + 0 : $index + 0,
		action      => $action,
		observation => ($row->{'observation'} // ''),
		reasoning   => ($row->{'reasoning'} // ''),
	);
	if (defined $row->{'subagent_json'} && length $row->{'subagent_json'}) {
		my $decoded = eval { $json->decode($row->{'subagent_json'}) };
		$record{'subagent'} = $decoded if !$@ && defined $decoded;
	}
	$record{'at'} = $row->{'created_at'}
		if defined $row->{'created_at'} && length $row->{'created_at'};
	return \%record;
}

# One transcript record from a snapshot step (already decoded):
# agent_store_transcript_append's own field list.
sub transcript_step_from_snapshot {
	my ($step, $index) = @_;
	my %record = (
		seq         => $index + 0,
		action      => (ref $step->{'action'} eq 'HASH' ? $step->{'action'} : {}),
		observation => (defined $step->{'observation'} && !ref $step->{'observation'}
			? $step->{'observation'} : ''),
		reasoning   => (defined $step->{'reasoning'} && !ref $step->{'reasoning'}
			? $step->{'reasoning'} : ''),
	);
	foreach my $key (qw(subagent at ms refused_tool terminal)) {
		$record{$key} = $step->{$key}
			if exists $step->{$key} && defined $step->{$key};
	}
	return \%record;
}

# Non-blank line count (blank lines are skipped by the transcript reader,
# so they do not force a rewrite). undef when the file is missing.
sub transcript_lines {
	my ($path) = @_;
	return undef unless defined $path && -f $path;
	open my $fh, '<:raw', $path or die "cannot read transcript $path: $!\n";
	my $n = 0;
	while (my $line = <$fh>) { $n++ if $line =~ /\S/; }
	close $fh;
	return $n;
}

# Write the whole transcript via a temp file + rename, so a reader (or a
# crash) never sees half a file and a failed transaction leaves a valid
# file behind that the next run finds already complete.
sub write_transcript {
	my ($path, $steps) = @_;
	my $dir = $path;
	$dir =~ s{/[^/]+$}{};
	make_path($dir) unless -d $dir;
	die "cannot create transcript directory $dir\n" unless -d $dir;
	my $tmp = "$path.tmp.$$";
	open my $fh, '>:raw', $tmp or die "cannot write transcript $tmp: $!\n";
	foreach my $step (@{$steps}) {
		my $line = $json->encode($step);
		print $fh encode_utf8($line) . "\n"
			or die "cannot write transcript $tmp: $!\n";
	}
	close $fh or die "cannot close transcript $tmp: $!\n";
	rename($tmp, $path) or die "cannot install transcript $path: $!\n";
	return 1;
}

sub db_size {
	my ($path) = @_;
	my @stat = stat($path);
	return @stat ? ($stat[7] // 0) : 0;
}

# Pages the named tables occupy, when this SQLite has dbstat (it does on
# the house build). undef when it does not.
sub dbstat_bytes {
	my $sum = eval {
		$dbh->selectrow_array(
			"select coalesce(sum(pgsize),0) from dbstat"
			. " where name in ('agent_step','agent_run','settings')");
	};
	return undef if $@ || !defined $sum;
	return $sum + 0;
}

# ---- which runs ------------------------------------------------------------

my (%agent_run, @ids);
{
	my $rows = eval {
		my $sql = 'select id, state, state_json from agent_run';
		$sql .= ' where id = ?' if defined $only_run;
		$dbh->selectall_arrayref($sql, { Slice => {} },
			defined $only_run ? ("$only_run") : ());
	};
	die "cannot read agent_run from $db_path (agent_run/agent_step/settings tables expected): $@"
		if $@ || !defined $rows;
	foreach my $row (@{$rows}) {
		next unless defined $row->{'id'} && length $row->{'id'};
		$agent_run{"$row->{'id'}"} = $row;
		push @ids, "$row->{'id'}";
	}
	# Settings-only runs: a coding_run_<id> snapshot with no agent_run row
	# (an old run that predates the table). coding_run_for_<conversation>
	# pointers also match LIKE 'coding_run_%' but are not snapshots.
	my $names = eval {
		$dbh->selectall_arrayref(
			"select distinct setting from settings"
			. " where app = '__president' and setting like 'coding_run_%'",
			{ Slice => {} });
	};
	die "cannot read settings from $db_path: $@" if $@ || !defined $names;
	foreach my $row (@{$names}) {
		my ($id) = ($row->{'setting'} // '') =~ /^coding_run_([0-9]+)$/;
		next unless defined $id;
		next if defined $only_run && $id ne $only_run;
		next if exists $agent_run{$id};
		push @ids, $id;
	}
}
@ids = sort {
	($a =~ /^[0-9]+$/ && $b =~ /^[0-9]+$/) ? $a <=> $b : $a cmp $b
} @ids;

my $dbstat_before = $apply ? dbstat_bytes() : undef;

my %total = (
	runs        => 0,
	transcript  => 0,
	skipped     => 0,
	slimmed     => 0,
	stripped    => 0,
	settings    => 0,
	decode_fail => 0,
	bytes       => 0,
	errors      => 0,
);

print $apply
	? "coding transcript migration - APPLY ($db_path -> $transcript_dir)\n"
	: "coding transcript migration - dry-run, nothing will be written ($db_path -> $transcript_dir)\n";

my $upd_step = $apply ? $dbh->prepare(
	'update agent_step set observation = ?, reasoning = ?,'
	. ' action_json = ?, subagent_json = ? where uuid = ?') : undef;
my $upd_run = $apply ? $dbh->prepare(
	'update agent_run set state_json = ? where id = ?') : undef;
my $del_setting = $apply ? $dbh->prepare(
	"delete from settings where app = '__president' and setting = ?") : undef;

foreach my $id (@ids) {
	my $run_row = $agent_run{$id};
	my %local = (
		transcript => 0, skipped => 0, slimmed => 0, stripped => 0,
		settings => 0, decode_fail => 0, bytes => 0,
	);
	my $plan = '';
	my $ok = eval {
		# The snapshot row count/length first: cheap, and it decides
		# existence without loading a megabyte blob we may not need.
		my ($setting_rows, $setting_bytes) = $dbh->selectrow_array(
			'select count(*), coalesce(sum(length(value)),0) from settings'
			. " where app = '__president' and setting = ?",
			undef, "coding_run_$id");
		$setting_rows = ($setting_rows // 0) + 0;
		$setting_bytes = ($setting_bytes // 0) + 0;

		my $fetch_snapshot = sub {
			return undef unless $setting_rows > 0;
			my ($raw) = $dbh->selectrow_array(
				'select value from settings'
				. " where app = '__president' and setting = ?"
				. ' order by length(value) desc limit 1',
				undef, "coding_run_$id");
			return undef unless defined $raw && length $raw;
			my $decoded = eval { $json->decode($raw) };
			return ($@ || ref $decoded ne 'HASH') ? undef : $decoded;
		};

		my $step_rows = $dbh->selectall_arrayref(
			'select uuid, seq, action_json, observation, reasoning,'
			. ' subagent_json, created_at from agent_step'
			. ' where run_id = ? order by seq',
			{ Slice => {} }, "$id");

		# 1. Transcript source and plan.
		my $source = 'none';
		my @source_steps;
		my $snapshot;
		if (@{$step_rows}) {
			$source = 'agent_step';
			@source_steps = map {
				transcript_step_from_row($step_rows->[$_], $_)
			} 0 .. $#{$step_rows};
		}
		else {
			$snapshot = $fetch_snapshot->();
			if ($snapshot && ref $snapshot->{'steps'} eq 'ARRAY') {
				$source = 'settings snapshot';
				@source_steps = map {
					transcript_step_from_snapshot($snapshot->{'steps'}[$_], $_)
				} grep { ref $snapshot->{'steps'}[$_] eq 'HASH' }
					0 .. $#{ $snapshot->{'steps'} };
			}
		}
		my $steps_n = scalar @source_steps;
		# agent_store_transcript_path answers undef for a non-numeric id,
		# so a non-numeric agent_run id has nowhere to write a file.
		my $path = ($id =~ /^[0-9]+$/) ? "$transcript_dir/$id.jsonl" : undef;
		my $transcript_desc;
		my $need_write = 0;
		if (!defined $path) {
			$transcript_desc = 'transcript skip (non-numeric run id)';
			$local{'skipped'}++;
		}
		elsif ($steps_n == 0) {
			$transcript_desc = 'transcript skip (no steps)';
			$local{'skipped'}++;
		}
		else {
			my $lines = transcript_lines($path);
			if (defined $lines && $lines == $steps_n) {
				$transcript_desc = "transcript ok ($steps_n lines, $source)";
			}
			else {
				$need_write = 1;
				$transcript_desc = 'transcript '
					. (defined $lines ? "rewrite" : "write")
					. " ($steps_n steps from $source)";
			}
		}

		# When there is no agent_run row the snapshot's steps may be the
		# source above only if agent_step was empty; either way step 4
		# needs its state field, so fetch it now if not already held.
		$snapshot = $fetch_snapshot->()
			if !$run_row && !$snapshot && $setting_rows > 0;

		# 2. agent_step slimming plan (from the pre-slim rows, always;
		#    the transcript above was built from the same rows).
		my @slim_rows;
		foreach my $row (@{$step_rows}) {
			my $new_obs = slim_text($row->{'observation'});
			my $new_rea = slim_text($row->{'reasoning'});
			my ($new_act, $act_changed, $act_failed) =
				slim_json_column($row->{'action_json'});
			my ($new_sub, $sub_changed, $sub_failed) =
				slim_json_column($row->{'subagent_json'});
			$local{'decode_fail'} += ($act_failed ? 1 : 0) + ($sub_failed ? 1 : 0);
			my $changed = ($new_obs ne ($row->{'observation'} // ''))
				|| ($new_rea ne ($row->{'reasoning'} // ''))
				|| $act_changed || $sub_changed;
			next unless $changed;
			$local{'bytes'} += byte_len($row->{'observation'}) - byte_len($new_obs);
			$local{'bytes'} += byte_len($row->{'reasoning'}) - byte_len($new_rea);
			$local{'bytes'} += byte_len($row->{'action_json'}) - byte_len($new_act)
				if $act_changed;
			$local{'bytes'} += byte_len($row->{'subagent_json'}) - byte_len($new_sub)
				if $sub_changed;
			push @slim_rows, {
				uuid => ($row->{'uuid'} // ''), seq => ($row->{'seq'} // ''),
				observation => $new_obs, reasoning => $new_rea,
				action_json => $new_act, subagent_json => $new_sub,
			};
		}
		$local{'slimmed'} = scalar @slim_rows;

		# 3. Legacy steps inside state_json.
		my $new_state_json;
		if ($run_row && defined $run_row->{'state_json'}
			&& length $run_row->{'state_json'}) {
			my $state = eval { $json->decode($run_row->{'state_json'}) };
			if ($@ || ref $state ne 'HASH') {
				$local{'decode_fail'}++ if $@;
			}
			elsif (exists $state->{'steps'} && ref $state->{'steps'} eq 'ARRAY') {
				my $count = scalar @{ $state->{'steps'} };
				delete $state->{'steps'};
				$state->{'steps_len'} = $count + 0
					unless exists $state->{'steps_len'};
				$new_state_json = $json->encode($state);
				$local{'stripped'} = 1;
				$local{'bytes'} += byte_len($run_row->{'state_json'})
					- byte_len($new_state_json);
			}
		}

		# 4. Settings snapshot deletion. Terminal means finished/failed.
		#    With an agent_run row its state column decides; without one
		#    only the snapshot's own state counts, and only once any
		#    steps it held are safely in a transcript (a write planned or
		#    done in step 1, or an already-complete file).
		my $delete_setting = 0;
		my $setting_desc = 'settings keep (none)';
		if ($setting_rows > 0) {
			my ($state_value, $why);
			if ($run_row) {
				$state_value = $run_row->{'state'} // '';
				$why = 'agent_run state';
			}
			else {
				$state_value = $snapshot ? ($snapshot->{'state'} // '') : '';
				$why = 'snapshot state';
			}
			my $terminal = ($state_value eq 'finished' || $state_value eq 'failed');
			my $steps_safe = ($steps_n == 0
				|| (defined $path && (!$need_write || $source ne 'none')));
			if ($terminal && ($run_row || $steps_safe)) {
				$delete_setting = 1;
				$local{'settings'} = $setting_rows;
				$local{'bytes'} += $setting_bytes;
				$setting_desc = "settings delete ($setting_rows row(s), $why '$state_value')";
			}
			elsif ($terminal) {
				$setting_desc = "settings keep (steps not yet in a transcript, $why '$state_value')";
			}
			else {
				$setting_desc = "settings keep ($why '$state_value')";
			}
		}

		# Apply: file first, then one transaction for the row writes.
		if ($apply) {
			$dbh->begin_work;
			eval {
				if ($need_write) {
					write_transcript($path, \@source_steps);
				}
				if (defined $new_state_json) {
					$upd_run->execute($new_state_json, "$id");
				}
				foreach my $row (@slim_rows) {
					if (length $row->{'uuid'}) {
						$upd_step->execute($row->{'observation'},
							$row->{'reasoning'}, $row->{'action_json'},
							$row->{'subagent_json'}, $row->{'uuid'});
					}
					else {
						$dbh->do('update agent_step set observation = ?,'
							. ' reasoning = ?, action_json = ?,'
							. ' subagent_json = ?'
							. ' where run_id = ? and seq = ?',
							undef, $row->{'observation'}, $row->{'reasoning'},
							$row->{'action_json'}, $row->{'subagent_json'},
							"$id", $row->{'seq'});
					}
				}
				$del_setting->execute("coding_run_$id") if $delete_setting;
				$dbh->commit;
				1;
			} or do {
				my $err = $@ || 'unknown error';
				eval { $dbh->rollback };
				die $err;
			};
		}
		# Counted here, after a successful apply-commit, so a dry-run
		# reports the same number as the writes it is planning.
		$local{'transcript'} = 1 if $need_write;

		$plan = join(' ', $transcript_desc,
			sprintf('slim %d row(s)', $local{'slimmed'}),
			$local{'stripped'} ? 'state_json strip steps' : 'state_json ok',
			$setting_desc,
			$local{'decode_fail'} ? "decode_failures=$local{'decode_fail'}" : ());
		1;
	};
	if (!$ok) {
		my $err = $@ || 'unknown error';
		$err =~ s/\s+/ /g;
		$err =~ s/^\s+|\s+$//g;
		print "run $id: ERROR $err\n";
		$total{'errors'}++;
		next;
	}
	$total{'runs'}++;
	$total{'transcript'}  += $local{'transcript'};
	$total{'skipped'}     += $local{'skipped'};
	$total{'slimmed'}     += $local{'slimmed'};
	$total{'stripped'}    += $local{'stripped'};
	$total{'settings'}    += $local{'settings'};
	$total{'decode_fail'} += $local{'decode_fail'};
	$total{'bytes'}       += $local{'bytes'};
	print "run $id: $plan\n";
}

if (defined $only_run && !$total{'runs'} && !$total{'errors'}) {
	print "run $only_run: no agent_run row and no coding_run_$only_run settings snapshot (nothing to process)\n";
}

my $size_before;
if ($apply) {
	eval { $dbh->do('pragma wal_checkpoint(truncate)') };
	$size_before = db_size($db_path) if $vacuum;
}

my $transcript_word = $apply ? 'written' : 'to write';
my $slim_word       = $apply ? 'slimmed' : 'to slim';
my $strip_word      = $apply ? 'stripped' : 'to strip';
my $settings_word   = $apply ? 'deleted' : 'to delete';
print "\nsummary:\n";
printf "  runs processed: %d\n", $total{'runs'};
printf "  transcripts %s: %d (skipped, no steps or no file target: %d)\n",
	$transcript_word, $total{'transcript'}, $total{'skipped'};
printf "  agent_step rows %s: %d\n", $slim_word, $total{'slimmed'};
printf "  agent_run.state_json %s of legacy steps: %d\n", $strip_word, $total{'stripped'};
printf "  settings coding_run_<id> rows %s: %d\n", $settings_word, $total{'settings'};
printf "  decode failures (JSON column left untouched): %d\n", $total{'decode_fail'};
printf "  bytes reclaimed estimate (length deltas): %d\n", $total{'bytes'};

if ($apply) {
	my $dbstat_after = dbstat_bytes();
	if (defined $dbstat_before && defined $dbstat_after) {
		printf "  bytes reclaimed estimate (dbstat agent_step/agent_run/settings): %d (before %d, after %d)\n",
			$dbstat_before - $dbstat_after, $dbstat_before, $dbstat_after;
	}
	else {
		print "  dbstat unavailable in this SQLite; length-delta estimate above stands\n";
	}
	if ($vacuum) {
		$dbh->do('vacuum');
		my $size_after = db_size($db_path);
		printf "  vacuum: database size before %d bytes, after %d bytes (saved %d)\n",
			$size_before // 0, $size_after, ($size_before // 0) - $size_after;
		my $dbstat_vac = dbstat_bytes();
		printf "  bytes reclaimed estimate (dbstat agent_step/agent_run/settings): %d (before %d, after %d)\n",
			$dbstat_before - $dbstat_vac, $dbstat_before, $dbstat_vac
			if defined $dbstat_before && defined $dbstat_vac;
	}
}

print "  errors: $total{'errors'}\n";
$dbh->disconnect;
exit($total{'errors'} ? 1 : 0);

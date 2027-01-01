# tests-for: scripts/jawnql_sites.pl docs/jawnql-sites.md
# covers:    the jawnql SQLite call-site inventory - direct Perl/Python SQLite
#            files, sqlite3 CLI invocations and Minion/queue files, excluding
#            tests and docs; the tool's totals stay consistent with its files,
#            the doc/fixture carry the required shape, and --update-doc /
#            --check-doc round-trip on a scratch doc.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root    = abs_path("$FindBin::Bin/..");
my $script  = "$root/scripts/jawnql_sites.pl";
my $doc     = "$root/docs/jawnql-sites.md";
my $fixture = "$root/t/fixtures/jawnql-sites.json";

sub run_script {
	my @args = @_;
	my $out = `'$^X' '$script' @args 2>&1`;
	return ($? >> 8, $out);
}

sub write_file {
	my ($path, $text) = @_;
	my ($dir) = $path =~ m{^(.*)/[^/]+$};
	make_path($dir) if defined $dir && length $dir;
	open my $fh, '>', $path or die "cannot write $path: $!";
	print $fh $text;
	close $fh or die "cannot close $path: $!";
}

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "cannot read $path: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

subtest 'classifies direct SQLite, CLI and Minion sites' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	write_file("$tmp/perl/direct.pl", <<'PERL');
#!/usr/bin/perl
use DBI;
use Mojo::SQLite;
my $db = DBI->connect("dbi:SQLite:dbname=x", "", "");
my $sql = Mojo::SQLite->new("sqlite:x");
my $m = Minion->new(SQLite => "$dir/minion.db");
PERL
	write_file("$tmp/lib/type_only.pm", <<'PERL');
package X;
use Mojo::SQLite;
1;
PERL
	write_file("$tmp/lib/JawnOS/Domain/Key.pm", <<'PERL');
package subs;
use Mojo::SQLite;
sub database_grabber { return Mojo::SQLite->new("sqlite:x")->db }
1;
PERL
	write_file("$tmp/scripts/helper.py", <<'PY');
import sqlite3
con = sqlite3.connect("x.db")
PY
	write_file("$tmp/scripts/cli.sh", <<'SH');
#!/bin/sh
sqlite3 "$DB" ".tables"
# sqlite3 is mentioned here only
SH
	write_file("$tmp/desktop/run.py", "import sqlite3\n");
	write_file("$tmp/desktop/tests/test_skip.py", "import sqlite3\n");
	write_file("$tmp/docs/notes.md", "use DBI; sqlite3 \"\$db\"\n");

	my ($code, $out) = run_script('--json',
		'--root', "$tmp/perl", '--root', "$tmp/lib", '--root', "$tmp/scripts",
		'--root', "$tmp/desktop", '--root', "$tmp/docs");
	is($code, 0, 'exits 0');
	my $inv = eval { JSON::PP->new->decode($out) };
	ok($inv, 'prints valid JSON') or diag($@);
	return unless $inv;

	my $s = $inv->{summary};
	is($s->{direct_total}, 5, 'five direct source files (docs and tests excluded)');
	is($s->{direct_by_area}{perl}, 1, 'perl area');
	is($s->{direct_by_area}{lib}, 2, 'lib area (type import + helper)');
	is($s->{direct_by_area}{scripts}, 1, 'scripts area');
	is($s->{direct_by_area}{desktop}, 1, 'desktop area, tests skipped');
	is($s->{direct_by_area}{docs}, 0, 'docs are not counted as direct');

	my %file = map { $_->{path} => $_ } @{ $inv->{files} };
	ok($file{'perl/direct.pl'}, 'direct.pl recorded');
	my %kinds = map { $_ => 1 } @{ $file{'perl/direct.pl'}{kinds} };
	ok($kinds{dbi} && $kinds{mojo_sqlite} && $kinds{mojo_sqlite_connect} && $kinds{minion},
		'direct.pl holds dbi, mojo, connect and minion kinds');
	ok($file{'lib/JawnOS/Domain/Key.pm'}{helper}, 'the database_grabber file is flagged helper');
	ok(!$file{'desktop/tests/test_skip.py'}, 'tests are skipped');
	ok($file{'docs/notes.md'}{doc}, 'docs are recorded as doc');

	my @cli = grep { $_->{path} eq 'scripts/cli.sh' } @{ $inv->{cli} };
	is(scalar(@cli), 1, 'one CLI invocation in cli.sh');
	is($cli[0]{line}, 2, 'the sqlite3 command line is the site');
	is($file{'scripts/cli.sh'}{line_counts}{sqlite3_cli}, 1, 'comment line not counted as CLI');
	ok($file{'scripts/cli.sh'}{line_counts}{sqlite3_mention}, 'comment line kept as mention');

	my @minion = grep { $_->{path} eq 'perl/direct.pl' } @{ $inv->{minion} };
	is(scalar(@minion), 1, 'Minion->new line recorded');
};

subtest 'live inventory is internally consistent and the doc/fixture carry its shape' => sub {
	my ($fcode, $fout) = run_script('--json');
	is($fcode, 0, 'live scan exits 0');
	my $live = eval { JSON::PP->new->decode($fout) };
	ok($live, 'live scan JSON decodes') or diag($@);
	return unless $live;

	is($live->{schema}, 1, 'schema id');
	for my $root_name (qw(perl lib scripts desktop)) {
		ok(grep { $_ eq $root_name } @{ $live->{roots} }, "root $root_name scanned");
	}

	# Summary totals must match the per-file records. The doc and fixture are
	# snapshots of one run; a new SQLite file anywhere changes them, so this
	# test checks internal consistency and the generator round-trip instead of
	# pinning the whole tree.
	my $s = $live->{summary};
	my ($direct, $helper) = (0, 0);
	my %area_direct;
	for my $f (@{ $live->{files} }) {
		$helper = 1 if $f->{path} eq 'lib/JawnOS/Domain/Key.pm' && $f->{helper};
		next if $f->{doc} || !$f->{source};
		next unless grep { /^(dbi|mojo_sqlite|python_sqlite)$/ } @{ $f->{kinds} };
		$direct++;
		$area_direct{ $f->{area} }++;
	}
	is($direct, $s->{direct_total}, 'direct_total equals the recorded source files');
	for my $area (keys %{ $s->{direct_by_area} }) {
		is($s->{direct_by_area}{$area}, $area_direct{$area} // 0, "direct_by_area{$area} matches files");
	}
	# Slice 9 (job 00000955) moved seven Python sqlite3 readers (desktop 2, scripts 5)
	# into the one desktop/jawnos_desktop/jawnql_client.py fallback file, so the
	# baseline drops from 185 to 184 direct files while the client stays counted.
	# Slice 9 call-site integration (job 00000954) moved sesh_check.pm onto
	# JawnOS::DB, dropping the direct-file baseline to 182. Job 00001036 moved
	# manager_configure5, Backup, Doctor, Records2 and Manager/Part17 onto the same
	# adapter, leaving 180 direct files. Job 00001040 moved seven audit/repair
	# scripts (data_plan_audit, guide_legacy_audit, persona_audit,
	# data_questions_eval, settings_audit, settings_time_repair,
	# appointments_time_repair) onto the adapter, leaving 173 direct files.
	# Job 00001044 moved six house-database cleanup scripts (cache_clean,
	# cards_spread_files, model_duplicates, notifications_dedupe,
	# relational_sc_clean, settings_orphans) onto the adapter dbh, leaving 168
	# direct files. Job 00000954 batch 2 moved ten more scripts onto the same
	# adapter dbh, leaving 158 direct files. Job 00001088 moved sixteen more
	# scripts onto the adapter, leaving 144 direct files. Job 00001094 moved
	# agent_write_mcp.pl onto the adapter helper, leaving 143 direct files.
	# Job 00001104 (Elara) moved the Coding sql tool's Part29 DBI open onto the
	# adapter and dropped the 106 unused `use Mojo::SQLite;` imports in lib
	# (70 Controller, 35 Manager parts including Part29, Manager.pm; Part05
	# keeps its import until the pre-existing t/440-completed-stop-row.t
	# failure is fixed), leaving 37 direct files (lib 24, scripts 8, perl 4,
	# desktop 1).
	ok($s->{direct_total} >= 37, 'at least the job-00001104 baseline of 37 direct files remains covered');
	ok($helper, 'database_grabber file flagged helper');
	is(scalar(@{ $live->{cli} }), $s->{cli_sites}, 'cli_sites equals cli records');
	ok(scalar(@{ $live->{cli} }) > 0, 'sqlite3 CLI sites found');
	is(scalar(keys %{ { map { $_->{path} => 1 } @{ $live->{cli} } } }), $s->{cli_files}, 'cli_files matches cli paths');
	ok($s->{minion_files} >= 2, 'minion/queue files found');

	my $doc_text = slurp($doc);
	like($doc_text, qr/<!-- jawnql-sites:summary:start -->.*<!-- jawnql-sites:summary:end -->/s,
		'doc has the generated summary markers');
	like($doc_text, qr/<!-- jawnql-sites:details:start -->.*<!-- jawnql-sites:details:end -->/s,
		'doc has the generated details markers');
	like($doc_text, qr/scripts\/jawnql_sites\.pl/, 'doc names the generator');

	my $want = eval { JSON::PP->new->decode(slurp($fixture)) };
	ok($want, 'fixture JSON decodes') or diag($@);
	if ($want) {
		is($want->{schema}, 1, 'fixture schema id');
		ok(@{ $want->{files} || [] } > 0, 'fixture has per-file records');
		ok(exists $want->{summary}{direct_by_area}{perl}, 'fixture summary carries the areas');
	}
};

subtest 'update-doc and check-doc round-trip and detect drift' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $copy = "$tmp/jawnql-sites.md";
	write_file($copy, "<!-- jawnql-sites:summary:start -->\nstale\n<!-- jawnql-sites:summary:end -->\n"
		. "<!-- jawnql-sites:details:start -->\nstale\n<!-- jawnql-sites:details:end -->\n");

	my ($code, $out) = run_script('--check-doc', $copy);
	isnt($code, 0, 'stale blocks exit non-zero');
	like($out, qr/stale/, 'says the blocks are stale');

	my ($ucode, $uout) = run_script('--update-doc', $copy);
	is($ucode, 0, 'update-doc exits 0') or diag($uout);
	my ($ccode, $cout) = run_script('--check-doc', $copy);
	is($ccode, 0, 'check-doc passes after update') or diag($cout);
};

done_testing;

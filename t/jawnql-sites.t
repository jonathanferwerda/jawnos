# tests-for: scripts/jawnql_sites.pl docs/jawnql-sites.md
# covers:    the jawnql SQLite call-site inventory - direct Perl/Python SQLite
#            files, sqlite3 CLI invocations and Minion/queue files, excluding
#            tests and docs; the doc summary/detail blocks and the JSON fixture
#            stay pinned to the live scan.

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

# Line numbers shift whenever a file is edited upstream; the pinned fixture
# compares the stable inventory (files, kinds, line counts and site counts).
sub inventory_projection {
	my ($inv) = @_;
	my $s = $inv->{summary};
	my %by_area;
	for my $area (keys %{ $s->{by_area} }) {
		my $a = $s->{by_area}{$area};
		$by_area{$area} = {
			direct_files        => $a->{direct_files},
			actual_direct_files => $a->{actual_direct_files},
			cli_sites           => $a->{cli_sites},
			cli_files           => $a->{cli_files},
			minion_files        => $a->{minion_files},
			kinds               => $a->{kinds},
		};
	}
	my %cli;
	for my $c (@{ $inv->{cli} }) {
		$cli{ $c->{path} }{area} = $c->{area};
		$cli{ $c->{path} }{sites}++;
		$cli{ $c->{path} }{kinds}{ $c->{kind} }++;
	}
	my %minion;
	for my $m (@{ $inv->{minion} }) {
		$minion{ $m->{path} }{area} = $m->{area};
		$minion{ $m->{path} }{lines}++;
	}
	return {
		roots          => $inv->{roots},
		direct_total   => $s->{direct_total},
		direct_by_area => $s->{direct_by_area},
		cli_sites      => $s->{cli_sites},
		cli_files      => $s->{cli_files},
		minion_files   => $s->{minion_files},
		kinds          => $s->{kinds},
		by_area        => \%by_area,
		files          => [ map { {
			path               => $_->{path},
			area               => $_->{area},
			doc                => $_->{doc},
			helper             => $_->{helper},
			source             => $_->{source},
			kinds              => $_->{kinds},
			actual_kinds       => $_->{actual_kinds},
			line_counts        => $_->{line_counts},
			actual_line_counts => $_->{actual_line_counts},
		} } @{ $inv->{files} } ],
		cli    => \%cli,
		minion => \%minion,
	};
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

subtest 'live inventory is pinned to the doc and the fixture' => sub {
	my ($fcode, $fout) = run_script('--json');
	is($fcode, 0, 'live scan exits 0');
	my $live = eval { JSON::PP->new->decode($fout) };
	ok($live, 'live scan JSON decodes') or diag($@);

	my $want = eval { JSON::PP->new->decode(slurp($fixture)) };
	ok($want, 'fixture JSON decodes') or diag($@);
	is_deeply(inventory_projection($live), inventory_projection($want),
		't/fixtures/jawnql-sites.json matches the live scan (run perl scripts/jawnql_sites.pl --write-fixture t/fixtures/jawnql-sites.json)');

	my ($dcode, $dout) = run_script('--check-doc', $doc);
	is($dcode, 0, 'docs/jawnql-sites.md blocks match the live scan') or diag($dout);

	if ($live) {
		is($live->{summary}{direct_total}, 185, 'roadmap baseline: 185 direct SQLite files');
		is_deeply($live->{summary}{direct_by_area},
			{ perl => 4, lib => 129, scripts => 49, desktop => 3 },
			'roadmap baseline: 4 perl / 129 lib / 49 scripts / 3 desktop');
		ok($live->{summary}{cli_sites} > 0, 'sqlite3 CLI sites found');
		ok($live->{summary}{minion_files} >= 2, 'minion/queue files found');
		my ($helper) = grep { $_->{path} eq 'lib/JawnOS/Domain/Key.pm' } @{ $live->{files} };
		ok($helper && $helper->{helper}, 'database_grabber file flagged helper');
	}
};

subtest 'check-doc detects drift' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $copy = "$tmp/jawnql-sites.md";
	write_file($copy, "<!-- jawnql-sites:summary:start -->\nstale\n<!-- jawnql-sites:summary:end -->\n"
		. "<!-- jawnql-sites:details:start -->\nstale\n<!-- jawnql-sites:details:end -->\n");
	my ($code, $out) = run_script('--check-doc', $copy);
	isnt($code, 0, 'stale blocks exit non-zero');
	like($out, qr/stale/, 'says the blocks are stale');
};

done_testing;

#!/usr/bin/env perl

# oracle_parity.pl - render the same fixture page in every available UI engine
# and require one jawn-oracle verdict from all of them.
#
#   perl qa/ui/oracle_parity.pl [--fixture clean|dirty|FILE] [--engine LIST]
#                              [--width N] [--height N] [--bin PATH]
#                              [--out DIR] [--expect RULES|none] [--json]
#
# Engines:
#   jawnweb       engine/crates/jawn-web/examples/oracle_probe.rs (no browser)
#   chromium      qa/ui/probe.js through qa/lib/Ui.pm's probe
#   qtwebengine   qa/ui/webkit_probe.py through qa/lib/Ui.pm's qtwebengine
#
# The built-in `clean` fixture has no finding; `dirty` carries one of each
# invariant (overflow, an unlabelled button, an unlabelled input, an image
# without alt text and a sub-24px link); `charm` carries the two charm-fact
# findings (duplicated verbose help and an all-neutral palette) with no
# invariant finding. A missing engine is reported as unavailable and skipped;
# every engine that runs must yield the same finding rules from
# qa/lib/Oracle.pm. Exit 0 when the available engines agree (and --expect
# matches), 1 on a disagreement or an engine error, 2 on usage or when no
# engine could run.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use JSON::PP ();

my $root = abs_path("$Bin/../..");
require "$root/qa/lib/Ui.pm";
require "$root/qa/lib/Oracle.pm";

my $IMAGE = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';
my @ENGINES = qw(jawnweb chromium qtwebengine);

sub fixture_html {
	my ($name) = @_;
	return <<"HTML" if $name eq 'clean';
<!doctype html>
<html><head><title>Oracle clean</title>
<style>
body { margin: 0; font-size: 12px; color: #111111; background: #ffffff; }
button, a { display: inline-block; box-sizing: border-box; }
button { background: #2563eb; color: #ffffff; border: 1px solid #1e40af; }
a { color: #0f766e; }
input { border: 1px solid #1e40af; }
:focus-visible { outline: 2px solid #2563eb; }
#save { width: 64px; height: 32px; }
#ok { width: 32px; height: 32px; }
</style></head><body>
<button id="save">Save</button>
<label for="name">Name</label>
<input id="name" placeholder="Name">
<img src="$IMAGE" alt="dot">
<a id="ok" href="#">OK</a>
</body></html>
HTML
	return <<"HTML" if $name eq 'dirty';
<!doctype html>
<html><head><title>Oracle dirty</title>
<style>
body { margin: 0; font-size: 12px; color: #111111; background: #ffffff; }
button { background: #2563eb; color: #ffffff; border: 1px solid #1e40af; }
a { color: #0f766e; }
input { border: 1px solid #1e40af; }
:focus-visible { outline: 2px solid #2563eb; }
#wide { width: 2000px; height: 20px; }
#tiny { display: inline-block; width: 12px; height: 12px; }
</style></head><body>
<button id="named">Save</button>
<button id="bare"></button>
<input id="labelled" placeholder="Name">
<input id="bareinput">
<img src="$IMAGE">
<a id="tiny" href="#">x</a>
<div id="wide">wide</div>
</body></html>
HTML
	return <<"HTML" if $name eq 'charm';
<!doctype html>
<html><head><title>Oracle charm</title>
<style>
body { margin: 0; font-size: 12px; color: #333333; background: #e5e5e5; }
button, a { display: inline-block; box-sizing: border-box; min-width: 64px; min-height: 32px; background: #cccccc; color: #333333; border: 1px solid #bbbbbb; }
input { box-sizing: border-box; min-height: 32px; background: #dddddd; color: #333333; border: 1px solid #bbbbbb; }
.help { color: #555555; background: #eeeeee; }
:focus-visible { outline: 2px solid #444444; }
</style></head><body>
<div class="field"><button id="save">Save</button><div class="help">Save the current document to your notes folder before closing the window so nothing is lost when you come back.</div></div>
<div class="field"><button id="export">Export</button><div class="help">Save the current document to your notes folder before closing the window so nothing is lost when you come back.</div></div>
<div class="field"><label for="title">Title</label><input id="title" placeholder="Title"><div class="help">Save the current document to your notes folder before closing the window so nothing is lost when you come back.</div></div>
<div class="field"><a id="more" href="#">More</a><div class="help">Save the current document to your notes folder before closing the window so nothing is lost when you come back.</div></div>
</body></html>
HTML
	return undef;
}

sub usage {
	return <<'USAGE';
oracle_parity.pl - one jawn-oracle verdict from every available UI engine

  perl qa/ui/oracle_parity.pl [--fixture clean|dirty|FILE] [--engine LIST]
                             [--width N] [--height N] [--bin PATH]
                             [--out DIR] [--expect RULES|none] [--json]

  --fixture  built-in clean, dirty or charm page, or a path to an HTML file (default dirty)
  --engine   comma list from jawnweb,chromium,qtwebengine (default all three)
  --width    jawn-web viewport width (default 480)
  --height   jawn-web viewport height (default 320)
  --bin      oracle_probe binary (default <root>/engine/target/debug/examples/oracle_probe)
  --out      keep reports and logs under DIR (default a temp dir that is removed)
  --expect   comma list of rule names the verdict must equal, or `none` for clean
  --notify-url URL  push findings to the live charm review dialog (opt-in; never on by default)
  --notify-cookie C  Cookie header for that POST (or JAWNOS_ORACLE_NOTIFY_COOKIE)
  --json     print one JSON object
  --help     this text
USAGE
}

sub parse_args {
	my %opt = (
		fixture => 'dirty',
		engine => join(',', @ENGINES),
		width => 480,
		height => 320,
		bin => "$root/engine/target/debug/examples/oracle_probe",
		out => '',
		expect => undef,
		notify_url => '',
		notify_cookie => '',
		json => 0,
		help => 0,
	);
	my @argv = @ARGV;
	while (@argv) {
		my $arg = shift @argv;
		if ($arg eq '--fixture') { $opt{'fixture'} = shift @argv // ''; }
		elsif ($arg eq '--engine') { $opt{'engine'} = shift @argv // ''; }
		elsif ($arg eq '--width') { $opt{'width'} = int(shift @argv); }
		elsif ($arg eq '--height') { $opt{'height'} = int(shift @argv); }
		elsif ($arg eq '--bin') { $opt{'bin'} = shift @argv // ''; }
		elsif ($arg eq '--out') { $opt{'out'} = shift @argv // ''; }
		elsif ($arg eq '--expect') { $opt{'expect'} = shift @argv // ''; }
		elsif ($arg eq '--notify-url') { $opt{'notify_url'} = shift @argv // ''; }
		elsif ($arg eq '--notify-cookie') { $opt{'notify_cookie'} = shift @argv // ''; }
		elsif ($arg eq '--json') { $opt{'json'} = 1; }
		elsif ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1; }
		else { die "oracle_parity: unknown option $arg\n"; }
	}
	$opt{'width'} = 240 if $opt{'width'} < 240;
	$opt{'height'} = 240 if $opt{'height'} < 240;
	return \%opt;
}

# Run one engine with its own stdout/stderr redirected to the work dir so a
# chatty browser/portal process cannot pollute the report.
sub capture {
	my ($dir, $code) = @_;
	my ($saved_out, $saved_err);
	open($saved_out, '>&', \*STDOUT) or die "oracle_parity: dup stdout: $!\n";
	open($saved_err, '>&', \*STDERR) or die "oracle_parity: dup stderr: $!\n";
	open(STDOUT, '>', "$dir/engine.out") or die "oracle_parity: $dir/engine.out: $!\n";
	open(STDERR, '>', "$dir/engine.err") or die "oracle_parity: $dir/engine.err: $!\n";
	my $result = eval { $code->() };
	my $error = $@;
	open(STDOUT, '>&', $saved_out);
	open(STDERR, '>&', $saved_err);
	close $saved_out;
	close $saved_err;
	die $error if $error;
	return $result;
}

sub judge_report {
	my ($report) = @_;
	my $norm = Oracle::normalize($report);
	my $probe = $norm->{'probe'};
	my $findings = Oracle::judge($report);
	my @rules = sort { $a cmp $b } map { $_->{'rule'} } @{$findings};
	my %counts;
	for my $key (qw(buttons unlabeled inputs unlabeledInputs imgsNoAlt smallTargets nodes)) {
		$counts{$key} = int($probe->{$key} || 0);
	}
	$counts{'overflow'} = $probe->{'overflow'} ? 1 : 0;
	return {
		available => 1,
		rules => \@rules,
		findings => [ map {
			{ rule => $_->{'rule'}, count => $_->{'count'}, detail => $_->{'detail'} }
		} @{$findings} ],
		counts => \%counts,
	};
}

sub run_jawnweb {
	my ($opt, $file, $dir) = @_;
	my $bin = $opt->{'bin'};
	return { available => 0, reason => "oracle_probe is not built ($bin)" } unless -x $bin;
	my $out = "$dir/jawnweb.json";
	my $rc = system($bin, $file, '--width', $opt->{'width'}, '--height', $opt->{'height'}, '--out', $out);
	return { available => 1, error => 'oracle_probe exited ' . ($rc >> 8) } if $rc != 0;
	return { available => 1, error => 'oracle_probe wrote no report' } unless -f $out;
	my $report = eval { JSON::PP->new->utf8->decode(read_file($out)) };
	return { available => 1, error => 'oracle_probe report is not JSON' } unless ref $report eq 'HASH';
	return judge_report($report);
}

sub run_chromium {
	my ($opt, $file, $dir) = @_;
	return { available => 0, reason => 'chromium is not installed' } unless Ui::chromium();
	my $node = grep { -x "$_/node" } split /:/, ($ENV{'PATH'} || '');
	return { available => 0, reason => 'no node on PATH' } unless $node;
	my $out = "$dir/chromium";
	my $res = capture($dir, sub {
		return Ui->probe(urls => [ "file://$file" ], out => $out);
	});
	return { available => 0, reason => $res->{'error'} }
		if ref $res eq 'HASH' && defined $res->{'error'}
			&& $res->{'error'} =~ /not installed|no node with a global/;
	return { available => 1, error => $res->{'error'} }
		if ref $res ne 'HASH' || $res->{'error'};
	my $page = ref $res->{'pages'} eq 'ARRAY' ? $res->{'pages'}[0] : undef;
	return { available => 1, error => 'chromium probe returned no page' } unless ref $page eq 'HASH';
	return { available => 1, error => "chromium page: $page->{'error'}" } if $page->{'error'};
	return judge_report($page);
}

sub run_qtwebengine {
	my ($opt, $file, $dir) = @_;
	return { available => 0, reason => 'xvfb-run is not installed' } unless Ui::xvfb();
	return { available => 0, reason => 'Python PySide6 Qt WebEngine is not available' } unless Ui::qt_available();
	my $out = "$dir/qtwebengine.json";
	my $res = capture($dir, sub {
		return Ui->qtwebengine(url => "file://$file", out => $out);
	});
	return { available => 1, error => $res->{'error'} }
		if ref $res ne 'HASH' || $res->{'error'};
	return judge_report($res);
}

sub main {
	my $opt = parse_args();
	if ($opt->{'help'}) { print usage(); return 0; }

	my @engines = grep { length } split /,/, $opt->{'engine'};
	for my $name (@engines) {
		die "oracle_parity: unknown engine $name\n" unless grep { $_ eq $name } @ENGINES;
	}
	die "oracle_parity: no engine selected\n" unless @engines;

	my $dir;
	if (length $opt->{'out'}) {
		make_path($opt->{'out'});
		$dir = $opt->{'out'};
	}
	else {
		$dir = tempdir(CLEANUP => 1);
	}

	my $fixture = $opt->{'fixture'};
	my $file;
	my $label = $fixture;
	if ($fixture eq 'clean' || $fixture eq 'dirty' || $fixture eq 'charm') {
		$file = "$dir/$fixture.html";
		write_file($file, fixture_html($fixture));
	}
	elsif (-f $fixture) {
		$file = abs_path($fixture);
		$label = $file;
	}
	else {
		die "oracle_parity: unknown fixture $fixture\n";
	}

	my %runners = (
		jawnweb => \&run_jawnweb,
		chromium => \&run_chromium,
		qtwebengine => \&run_qtwebengine,
	);
	my %results;
	my @available;
	my $error = '';
	for my $name (@engines) {
		my $res = $runners{$name}->($opt, $file, $dir);
		$results{$name} = $res;
		if ($res->{'available'} && !$res->{'error'}) {
			push @available, $name;
		}
		elsif ($res->{'available'} && $res->{'error'}) {
			$error .= "$name: $res->{'error'}; ";
		}
	}

	my $verdict = '';
	my $agree = 1;
	if (@available) {
		my %verdicts;
		for my $name (@available) {
			$verdicts{ join(',', @{ $results{$name}{'rules'} }) }++;
		}
		my @distinct = keys %verdicts;
		$agree = @distinct == 1 ? 1 : 0;
		$verdict = $distinct[0];
	}

	my @expected;
	my $expect_ok;
	if (defined $opt->{'expect'}) {
		@expected = $opt->{'expect'} eq 'none' || !length($opt->{'expect'})
			? ()
			: sort { $a cmp $b } grep { length } split /,/, $opt->{'expect'};
		$expect_ok = (@available && $agree && $verdict eq join(',', @expected)) ? 1 : 0;
	}

	my $notified;
	if (length $opt->{'notify_url'} || length($ENV{'JAWNOS_ORACLE_NOTIFY_URL'} // '')) {
		my (@flat, %seen);
		for my $name (@engines) {
			my $res = $results{$name};
			next unless $res->{'available'} && !$res->{'error'};
			for my $f (@{ $res->{'findings'} || [] }) {
				my $key = ($f->{'rule'} // '') . '|' . ($f->{'detail'} // '') . '|' . $label;
				next if $seen{$key}++;
				push @flat, { %$f, route => $label };
			}
		}
		$notified = Oracle::notify_findings(\@flat,
			url => $opt->{'notify_url'}, cookie => $opt->{'notify_cookie'},
			engine => join(',', @engines), report => $label);
	}

	my $exit = 0;
	$exit = 1 if length $error || !$agree || (defined $expect_ok && !$expect_ok);
	$exit = 2 unless @available || length $error;

	if ($opt->{'json'}) {
		my $doc = {
			fixture => $label,
			engines => \%results,
			engines_available => scalar @available,
			verdict => $verdict,
			agreement => $agree ? JSON::PP::true : JSON::PP::false,
			expected => (defined $opt->{'expect'} ? \@expected : undef),
			expect_ok => (defined $expect_ok ? ($expect_ok ? JSON::PP::true : JSON::PP::false) : undef),
			error => (length $error ? $error : undef),
			(defined $notified ? (notified => $notified) : ()),
			exit => $exit,
		};
		print JSON::PP->new->canonical->encode($doc), "\n";
		return $exit;
	}

	print "fixture: $label\n";
	for my $name (@engines) {
		my $res = $results{$name};
		if (!$res->{'available'}) {
			print "  $name: unavailable (" . ($res->{'reason'} // 'not available') . ")\n";
			next;
		}
		if ($res->{'error'}) {
			print "  $name: ERROR " . $res->{'error'} . "\n";
			next;
		}
		my @rules = @{ $res->{'rules'} };
		print "  $name: ", (@rules ? join(', ', @rules) : 'clean'),
			' [' . join(' ', map { "$_=$res->{'counts'}{$_}" }
				qw(buttons unlabeled inputs unlabeledInputs imgsNoAlt smallTargets overflow nodes)) . "]\n";
	}
	print 'parity: ', ($agree ? 'agree' : 'DISAGREE'),
		' (' . scalar(@available) . " engine(s))", (length $verdict ? ": $verdict" : ''), "\n";
	print "expect: FAILED (want $opt->{'expect'})\n" if defined $expect_ok && !$expect_ok;
	print "error: $error\n" if length $error;
	if ($notified && !$notified->{'skipped'}) {
		print "notify: sent $notified->{'sent'} finding(s) to $notified->{'url'}\n";
		print "notify error: $_\n" for @{ $notified->{'errors'} || [] };
	}
	return $exit;
}

exit(main()) unless caller;
1;

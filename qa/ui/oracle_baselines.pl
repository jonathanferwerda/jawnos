#!/usr/bin/env perl

# oracle_baselines.pl - record and check per-page jawn-oracle baselines.
#
# Runs the selected UI engine (default jawn-web's oracle_probe.rs) on the
# built-in clean/dirty/charm HTML fixtures, the built-in protocol UiState
# screen (`ui-clock`, jawn-web only) and any `--state FILE` screens or
# `--url URL` pages, then records or checks each page's verdict (finding rules
# + counts) against a tracked baseline JSON (one file per engine).
#
#   perl qa/ui/oracle_baselines.pl --record [--baseline FILE] [--fixture LIST]
#                                  [--engine jawnweb|chromium|qtwebengine]
#                                  [--url URL ...] [--sweep] [--state FILE ...]
#                                  [--bin PATH]
#   perl qa/ui/oracle_baselines.pl --check  [--baseline FILE] [--fixture LIST]
#                                  [--engine ...] [--url URL ...] [--sweep]
#                                  [--state FILE ...] [--bin PATH] [--json]
#
# Exit: 0 all pages match (or were recorded), 1 a mismatch or probe error,
# 2 usage or no probe engine.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Basename qw(basename);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin qw($Bin);
use JSON::PP ();

my $root = abs_path("$Bin/../..");
require "$root/qa/lib/Oracle.pm";

my $IMAGE = 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==';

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
body { margin: 0; font-size: 12px; color: #333333; background: #e8e8e8; }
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

my $DEFAULT_BASELINE = "$root/qa/ui/baselines/jawn-web.json";
my @ENGINES = qw(jawnweb chromium qtwebengine);
my @COUNT_KEYS = qw(buttons unlabeled inputs unlabeledInputs imgsNoAlt smallTargets nodes);

my $PROTOCOL_STATE =
    '{"type":"state","app":"clock","title":"Clock","revision":1,'
    . '"items":['
    . '{"id":"time","role":"text","rect":[8,8,100,20],"text":"12:00"},'
    . '{"id":"next","role":"text","rect":[8,24,160,14],"text":"No alarms"},'
    . '{"id":"refresh","role":"button","rect":[8,56,92,28],"text":"Refresh","action":"clock.refresh"},'
    . '{"id":"bare","role":"button","rect":[8,92,24,24],"text":""}'
    . ']}';

sub usage {
	return <<'USAGE';
oracle_baselines.pl - record and check per-page jawn-oracle baselines

  perl qa/ui/oracle_baselines.pl --check|--record [--baseline FILE]
                                 [--fixture LIST] [--engine ENGINE]
                                 [--url URL ...] [--sweep] [--state FILE ...]
                                 [--bin PATH] [--width N] [--height N] [--json]

  --check      compare each page's verdict to the tracked baseline (default)
  --record     write/update the baseline for each page
  --baseline   baseline JSON (default qa/ui/baselines/<engine>.json)
  --fixture    comma list of built-in HTML fixtures (default clean,dirty,charm)
  --engine     jawnweb (default), chromium or qtwebengine
  --url        also judge a live page URL (chromium/qtwebengine; repeatable)
  --notify-url URL  push findings to the live charm review dialog (opt-in)
  --notify-cookie C  Cookie header for that POST (or JAWNOS_ORACLE_NOTIFY_COOKIE)
  --sweep      also run the built-in protocol UiState screen (ui-clock, jawnweb)
  --state      also run a protocol UiState JSON file (key state:<basename>)
  --bin        oracle_probe binary (default <root>/engine/target/debug/examples/oracle_probe)
  --json       print one JSON object
  --help       this text
USAGE
}

sub parse_args {
	my %opt = (
		baseline => undef,
		record => 0,
		check => 1,
		fixture => 'clean,dirty,charm',
		engine => 'jawnweb',
		sweep => 0,
		state => [],
		url => [],
		notify_url => '',
		notify_cookie => '',
		bin => "$root/engine/target/debug/examples/oracle_probe",
		width => 480,
		height => 320,
		json => 0,
		help => 0,
	);
	my @argv = @ARGV;
	while (@argv) {
		my $arg = shift @argv;
		if ($arg eq '--record') { $opt{'record'} = 1; $opt{'check'} = 0; }
		elsif ($arg eq '--check') { $opt{'check'} = 1; $opt{'record'} = 0; }
		elsif ($arg eq '--baseline') { $opt{'baseline'} = shift(@argv) // ''; }
		elsif ($arg eq '--fixture') { $opt{'fixture'} = shift(@argv) // ''; }
		elsif ($arg eq '--engine') { $opt{'engine'} = shift(@argv) // ''; }
		elsif ($arg eq '--sweep') { $opt{'sweep'} = 1; }
		elsif ($arg eq '--state') { push @{ $opt{'state'} }, shift(@argv) // ''; }
		elsif ($arg eq '--url') { push @{ $opt{'url'} }, shift(@argv) // ''; }
		elsif ($arg eq '--notify-url') { $opt{'notify_url'} = shift(@argv) // ''; }
		elsif ($arg eq '--notify-cookie') { $opt{'notify_cookie'} = shift(@argv) // ''; }
		elsif ($arg eq '--bin') { $opt{'bin'} = shift(@argv) // ''; }
		elsif ($arg eq '--width') { $opt{'width'} = int(shift @argv); }
		elsif ($arg eq '--height') { $opt{'height'} = int(shift @argv); }
		elsif ($arg eq '--json') { $opt{'json'} = 1; }
		elsif ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1; }
		else { print STDERR "oracle_baselines: unknown option $arg\n"; exit 2; }
	}
	$opt{'width'} = 240 if $opt{'width'} < 240;
	$opt{'height'} = 240 if $opt{'height'} < 240;
	$opt{'engine'} = 'jawnweb' unless defined $opt{'engine'} && length $opt{'engine'};
	exit 2 unless grep { $_ eq $opt{'engine'} } @ENGINES;
	$opt{'baseline'} = $opt{'engine'} eq 'jawnweb'
		? $DEFAULT_BASELINE
		: "$root/qa/ui/baselines/$opt{'engine'}.json"
		unless defined $opt{'baseline'} && length $opt{'baseline'};
	return \%opt;
}

sub verdict_from_report {
	my ($report) = @_;
	my $norm = Oracle::normalize($report);
	my $p = $norm->{'probe'};
	my $findings = Oracle::judge($report);
	my @rules = sort { $a cmp $b } map { $_->{'rule'} } @{ $findings };
	my %counts;
	for my $key (@COUNT_KEYS) {
		$counts{$key} = int($p->{$key} || 0);
	}
	$counts{'overflow'} = $p->{'overflow'} ? 1 : 0;
	return {
		mode => ($p->{'mode'} || 'html'),
		rules => \@rules,
		counts => \%counts,
		findings => [ map {
			{ rule => $_->{'rule'}, count => $_->{'count'}, detail => $_->{'detail'} }
		} @{ $findings } ],
	};
}

sub capture {
	my ($dir, $code) = @_;
	my ($saved_out, $saved_err);
	open($saved_out, '>&', \*STDOUT) or die "oracle_baselines: dup stdout: $!\n";
	open($saved_err, '>&', \*STDERR) or die "oracle_baselines: dup stderr: $!\n";
	open(STDOUT, '>', "$dir/engine.out") or die "oracle_baselines: $dir/engine.out: $!\n";
	open(STDERR, '>', "$dir/engine.err") or die "oracle_baselines: $dir/engine.err: $!\n";
	my $result = eval { $code->() };
	my $error = $@;
	open(STDOUT, '>&', $saved_out);
	open(STDERR, '>&', $saved_err);
	close $saved_out;
	close $saved_err;
	die $error if $error;
	return $result;
}

sub run_browser_page {
	my ($opt, $page, $dir, $name) = @_;
	my $engine = $opt->{'engine'};
	require "$root/qa/lib/Ui.pm";
	my $url = $page->{'url'};
	if ($engine eq 'chromium') {
		return { ok => 0, error => 'chromium is not installed' } unless Ui::chromium();
		my $node = grep { -x "$_/node" } split /:/, ($ENV{'PATH'} || '');
		return { ok => 0, error => 'no node on PATH' } unless $node;
		my $out = "$dir/$name";
		my $res = capture($dir, sub {
			return Ui->probe(urls => [$url], out => $out);
		});
		return { ok => 0, error => $res->{'error'} }
			if ref $res eq 'HASH' && defined $res->{'error'} && $res->{'error'} =~ /not installed|no node/;
		return { ok => 0, error => $res->{'error'} } if ref $res ne 'HASH' || $res->{'error'};
		my $report = ref $res->{'pages'} eq 'ARRAY' ? $res->{'pages'}[0] : undef;
		return { ok => 0, error => 'chromium probe returned no page' } unless ref $report eq 'HASH';
		return { ok => 0, error => "chromium page: $report->{'error'}" } if $report->{'error'};
		return { ok => 1, verdict => verdict_from_report($report) };
	}
	if ($engine eq 'qtwebengine') {
		return { ok => 0, error => 'xvfb-run is not installed' } unless Ui::xvfb();
		return { ok => 0, error => 'Python PySide6 Qt WebEngine is not available' } unless Ui::qt_available();
		my $out = "$dir/$name.json";
		my $res = capture($dir, sub { return Ui->qtwebengine(url => $url, out => $out); });
		return { ok => 0, error => $res->{'error'} } if ref $res ne 'HASH' || $res->{'error'};
		return { ok => 1, verdict => verdict_from_report($res) };
	}
	return { ok => 0, error => "engine $engine cannot fetch a URL" };
}

sub run_probe_file {
	my ($opt, $args, $dir, $name) = @_;
	my $out = "$dir/$name.json";
	my @cmd = ($opt->{'bin'}, @{$args}, '--width', $opt->{'width'}, '--height', $opt->{'height'}, '--out', $out);
	my $rc = system(@cmd);
	return { ok => 0, error => "oracle_probe exited " . ($rc >> 8) } if $rc != 0;
	return { ok => 0, error => "oracle_probe wrote no report for $name" } unless -f $out;
	my $report = eval { JSON::PP->new->utf8->decode(read_file($out)) };
	return { ok => 0, error => "$name report is not JSON" } unless ref $report eq 'HASH';
	return { ok => 1, verdict => verdict_from_report($report) };
}

sub main {
	my $opt = parse_args();
	if ($opt->{'help'}) { print usage(); return 0; }

	my $bin = $opt->{'bin'};
	if ($opt->{'engine'} eq 'jawnweb') {
		unless (-x $bin) {
			print STDERR "oracle_baselines: oracle_probe is not built ($bin)\n";
			return 2;
		}
	}
	my $engine = $opt->{'engine'};
	if ($engine ne 'jawnweb' && ($opt->{'sweep'} || @{ $opt->{'state'} })) {
		print STDERR "oracle_baselines: --sweep/--state protocol screens are jawn-web only\n";
		return 2;
	}
	my $dir = tempdir(CLEANUP => 1);
	make_path("$dir/pages");

	my @pages;
	for my $name (grep { length } split /,/, $opt->{'fixture'}) {
		my $html = fixture_html($name);
		next unless defined $html;
		my $file = "$dir/pages/$name.html";
		write_file($file, $html);
		push @pages, { key => $name, args => [$file] };
	}
	if ($opt->{'sweep'}) {
		my $state = "$dir/pages/ui-clock.json";
		write_file($state, $PROTOCOL_STATE);
		push @pages, { key => 'ui-clock', args => ['--state', $state] };
	}
	for my $path (@{ $opt->{'state'} }) {
		next unless length $path;
		my $abs = abs_path($path);
		unless (defined $abs && -f $abs) {
			print STDERR "oracle_baselines: state file not found: $path\n";
			return 2;
		}
		(my $key = basename($abs)) =~ s/\.[^.]*$//;
		push @pages, { key => "state:$key", args => ['--state', $abs] };
	}
	for my $url (@{ $opt->{'url'} }) {
		next unless length $url;
		if ($engine eq 'jawnweb') {
			print STDERR "oracle_baselines: --url needs chromium or qtwebengine (jawn-web reads local files/state)\n";
			return 2;
		}
		(my $slug = $url) =~ s{^[a-z]+://[^/]+/}{}i;
		$slug =~ s{^/+}{};
		$slug =~ s{[^A-Za-z0-9._-]+}{-}g;
		$slug = 'root' unless length $slug;
		push @pages, { key => "url:$slug", url => $url };
	}
	unless (@pages) {
		print STDERR "oracle_baselines: no pages selected\n";
		return 2;
	}

	my @results;
	my @errors;
	my $page_index = 0;
	for my $page (@pages) {
		my $name = $page->{'key'};
		$name =~ s{[^A-Za-z0-9._-]+}{-}g;
		$name = 'page' . (++$page_index) unless length $name;
		my $res = defined $page->{'url'}
			? run_browser_page($opt, $page, $dir, $name)
			: run_probe_file($opt, $page->{'args'}, $dir, $name);
		if (!$res->{'ok'}) {
			push @errors, "$page->{'key'}: $res->{'error'}";
			next;
		}
		push @results, { key => $page->{'key'}, %{ $res->{'verdict'} } };
	}

	my $baseline_path = $opt->{'baseline'};
	my $doc;
	if (-f $baseline_path) {
		my $raw = read_file($baseline_path);
		$doc = eval { JSON::PP->new->utf8->decode($raw) };
	}
	$doc = { harness => 'jawn-oracle-baselines', engine => $engine, baselines => {} }
		unless ref $doc eq 'HASH' && ref $doc->{'baselines'} eq 'HASH';
	$doc->{'engine'} = $engine;

	my @mismatches;
	my @recorded;
	my %by_key = map { ($_->{'key'} => $_) } @results;
	for my $page (@pages) {
		my $key = $page->{'key'};
		my $got = $by_key{$key};
		next unless $got;
		if ($opt->{'record'}) {
			$doc->{'baselines'}{$key} = {
				mode => $got->{'mode'},
				rules => $got->{'rules'},
				counts => $got->{'counts'},
			};
			push @recorded, $key;
			next;
		}
		my $want = $doc->{'baselines'}{$key};
		unless (ref $want eq 'HASH') {
			push @mismatches, "$key: no recorded baseline";
			next;
		}
		my $want_rules = join(',', @{ $want->{'rules'} || [] });
		my $got_rules = join(',', @{ $got->{'rules'} || [] });
		if ($want_rules ne $got_rules) {
			push @mismatches, "$key: rules want [$want_rules] got [$got_rules]";
		}
		for my $k (@COUNT_KEYS, 'overflow') {
			my $w = int($want->{'counts'}{$k} || 0);
			my $g = int($got->{'counts'}{$k} || 0);
			push @mismatches, "$key: count $k want $w got $g" if $w != $g;
		}
	}

	if ($opt->{'record'} && @recorded) {
		(my $parent = $baseline_path) =~ s{/[^/]+$}{};
		make_path($parent) unless -d $parent;
		write_file($baseline_path, JSON::PP->new->canonical->pretty->encode($doc));
	}

	my $notified;
	if (length $opt->{'notify_url'} || length($ENV{'JAWNOS_ORACLE_NOTIFY_URL'} // '')) {
		my @flat;
		for my $r (@results) {
			for my $f (@{ $r->{'findings'} || [] }) {
				push @flat, { %$f, route => $r->{'key'} };
			}
		}
		$notified = Oracle::notify_findings(\@flat,
			url => $opt->{'notify_url'}, cookie => $opt->{'notify_cookie'},
			engine => $engine, report => $baseline_path);
	}

	my $exit = 0;
	$exit = 1 if @errors || @mismatches;

	if ($opt->{'json'}) {
		my $out = {
			harness => 'jawn-oracle-baselines',
			engine => $engine,
			baseline => $baseline_path,
			mode => ($opt->{'record'} ? 'record' : 'check'),
			pages => [ map { { key => $_->{'key'}, rules => $_->{'rules'}, counts => $_->{'counts'} } } @results ],
			recorded => \@recorded,
			mismatches => \@mismatches,
			errors => \@errors,
			(defined $notified ? (notified => $notified) : ()),
			exit => $exit,
		};
		print JSON::PP->new->canonical->encode($out), "\n";
		return $exit;
	}

	print "baseline: $baseline_path (engine $engine)\n";
	for my $r (@results) {
		my $rules = @{ $r->{'rules'} } ? join(', ', @{ $r->{'rules'} }) : 'clean';
		print "  $r->{'key'}: $rules [", join(' ', map { "$_=$r->{'counts'}{$_}" } @COUNT_KEYS, 'overflow'), "]\n";
	}
	print "recorded: @recorded\n" if @recorded;
	for my $m (@mismatches) { print "MISMATCH: $m\n"; }
	for my $e (@errors) { print "ERROR: $e\n"; }
	if ($notified && !$notified->{'skipped'}) {
		print "notify: sent $notified->{'sent'} finding(s) to $notified->{'url'}\n";
		print "notify error: $_\n" for @{ $notified->{'errors'} || [] };
	}
	print "result: ", ($exit ? 'FAIL' : ($opt->{'record'} ? 'RECORDED' : 'OK')), "\n";
	return $exit;
}

exit(main()) unless caller;
1;

#!/usr/bin/perl
#
# One update surface for every way JawnOS is installed.
#
#   perl scripts/install_update.pl --check [--no-network] [--json]
#   perl scripts/install_update.pl --plan  [--target android,windows]
#   perl scripts/install_update.pl --build  --target linux --yes
#   perl scripts/install_update.pl --publish --target android --yes
#
# The registry is installer/targets.json: windows, linux, mkosi, gou, android
# and docker. --check compares each target's pin/feed with VERSION or upstream;
# --plan prints the runbook; --build/--publish execute the same steps (with
# --yes) using the scripts that already own each artifact. This script never
# reimplements a build: it is the map, the freshness check and the runner.
#
# Android's runtime steps need a built Termux prefix (docs/runtime-parts.md):
# pass --runtime-prefix and --core-prefix, and --x86-prefix for the x86_64
# core (arm64 and x86_64 ELF files cannot share one prefix). The app repo is
# left dirty for you to commit and push; --publish records sourceDirty when you
# have not. Windows
# dispatches .github/workflows/windows-release.yml, which builds and publishes
# on windows-latest; --watch follows the run.
#
# Read-only by default: --build and --publish print the plan unless --yes is
# given. A step whose platform does not match, whose required command is
# missing, or whose {{placeholder}} has no value is skipped and named.

use strict;
use warnings;
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use Cwd qw(abs_path getcwd);
use File::Basename qw(basename dirname);
use File::Glob qw(bsd_glob);
use File::Spec;
use FindBin;
use Digest::SHA ();
use POSIX qw(strftime);

my $root = abs_path("$FindBin::Bin/..");
my $default_app = ($ENV{'JAWNOS_APP_DIR'} || '') || (($ENV{'HOME'} || '') . '/jawnos-app/termux-app');

my %opt = (
	'root'        => $root,
	'app-repo'    => $default_app,
	'branch'      => 'working',
	'draft'       => 1,
	'mode'        => 'check',
);
GetOptions(
	\%opt,
	'check', 'plan', 'build', 'publish',
	'target|only=s@',
	'yes|y', 'dry-run!', 'json', 'no-network', 'no-fail',
	'root=s', 'app-repo=s',
	'runtime-prefix=s', 'core-prefix=s', 'x86-prefix=s',
	'gou-input=s', 'wix=s', 'windows-runtime=s',
	'branch=s', 'windows-draft!', 'watch',
	'report-file=s',
	'help|h',
) or usage(2);
usage(0) if $opt{help};
$opt{mode} = 'plan'    if $opt{plan};
$opt{mode} = 'build'   if $opt{build};
$opt{mode} = 'publish' if $opt{publish};
$opt{mode} = 'check'   if $opt{check};

my $root_abs = abs_path($opt{root}) || $opt{root};
my $app_abs  = -d $opt{'app-repo'} ? abs_path($opt{'app-repo'}) : $opt{'app-repo'};
my $version  = slurp("$root_abs/VERSION");
$version =~ s/\s+//g if defined $version;
usage(2) unless defined $version && length $version;

my $registry = read_json("$root_abs/installer/targets.json")
	or die "install_update: no registry at $root_abs/installer/targets.json\n";
my @targets = @{ $registry->{targets} || [] };
die "install_update: the registry has no targets\n" unless @targets;

my @want = @{ $opt{target} || [] };
my %want;
for my $name (@want) { $want{$_} = 1 for split /,/, $name; }
my @selected = @want ? grep { $want{$_->{name}} } @targets : @targets;
die "install_update: no such target: " . join(' ', sort keys %want) . "\n" unless @selected;

my $platform = host_platform();
my $runtime_version = read_pin_runtime_version($app_abs);
my %vars = (
	root            => $root_abs,
	app_repo        => $app_abs,
	version         => $version,
	runtime_version => $runtime_version,
	branch          => $opt{branch},
	dist            => "$root_abs/dist",
	releases        => "$root_abs/releases",
	runtime_prefix  => $opt{'runtime-prefix'},
	core_prefix     => $opt{'core-prefix'},
	x86_prefix      => $opt{'x86-prefix'},
	gou_input       => $opt{'gou-input'},
	wix             => $opt{wix},
	windows_runtime => $opt{'windows-runtime'} || 'C:\\Strawberry',
	windows_draft   => defined $opt{'windows-draft'} ? ($opt{'windows-draft'} ? 'true' : 'false') : 'true',
);

my @report;
if ($opt{mode} eq 'check') {
	@report = run_checks();
	finish_report('check');
}
elsif ($opt{mode} eq 'plan') {
	@report = plan_steps();
	finish_report('plan');
}
else {
	@report = run_steps($opt{mode});
	finish_report($opt{mode});
}

# ---------------------------------------------------------------------------
# small helpers

sub usage {
	my ($code) = @_;
	print STDERR <<'USAGE';
usage: install_update.pl --check [--no-network] [--json] [--target NAME[,NAME]]
       install_update.pl --plan [--target NAME[,NAME]] [--json]
       install_update.pl --build|--publish --yes [--target NAME[,NAME]] [--watch]
                         [--runtime-prefix DIR] [--core-prefix DIR] [--x86-prefix DIR]
                         [--gou-input FILE] [--windows-root PATH] [--root DIR]
                         [--app-repo DIR] [--branch NAME] [--windows-draft]
                         [--report-file FILE]

Targets: android windows linux mkosi gou docker (see installer/targets.json).
--build/--publish print the plan without --yes. --check exits 1 if a check is
outdated or missing, unless --no-fail.
USAGE
	exit $code;
}

sub slurp {
	my ($path) = @_;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

sub read_json {
	my ($path) = @_;
	my $text = slurp($path);
	return undef unless defined $text && length $text;
	my $data = eval { JSON::PP->new->decode($text) };
	return $data;
}

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>', $path) or die "install_update: write $path: $!\n";
	print {$fh} JSON::PP->new->canonical->pretty->encode($data);
	close $fh or die "install_update: close $path: $!\n";
}

sub json_pointer {
	my ($data, $pointer) = @_;
	my $value = $data;
	for my $key (split /\./, $pointer) {
		return undef unless ref $value eq 'HASH' && exists $value->{$key};
		$value = $value->{$key};
	}
	return $value;
}

sub field_regex {
	my ($path, $regex) = @_;
	my $text = slurp($path);
	return undef unless defined $text;
	return ($text =~ /$regex/) ? $1 : undef;
}

sub path_for {
	my ($repo, $path) = @_;
	return File::Spec->catfile($vars{app_repo}, $path) if $repo && $repo eq 'app';
	return File::Spec->catfile($root_abs, $path);
}

sub sha256_file {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return undef;
	my $sha = Digest::SHA->new(256);
	$sha->addfile($fh);
	close $fh;
	return $sha->hexdigest;
}

sub host_platform {
	return 'windows' if $^O =~ /MSWin32/i;
	return 'darwin'  if $^O eq 'darwin';
	if ($^O eq 'linux') {
		return 'arch' if -e '/etc/arch-release' || command_exists('pacman');
		return 'linux';
	}
	return $^O;
}

sub command_exists {
	my ($cmd) = @_;
	return -x $cmd if $cmd =~ m{/};
	for my $dir (split /:/, ($ENV{'PATH'} || '')) {
		next unless length $dir;
		return "$dir/$cmd" if -x "$dir/$cmd";
	}
	return undef;
}

sub capture {
	my (@cmd) = @_;
	my $pid = open(my $fh, '-|');
	unless (defined $pid) { return ('', 255); }
	if (!$pid) {
		open(STDERR, '>&', \*STDOUT);
		exec @cmd;
		exit 127;
	}
	my $out = do { local $/; <$fh> };
	close $fh;
	return (defined $out ? $out : '', $? >> 8);
}

sub http_get {
	my ($url) = @_;
	return undef if $opt{'no-network'};
	my $curl = command_exists('curl') or return undef;
	my ($out, $code) = capture($curl, '-sSL', '-m', '20', '-H',
		'User-Agent: jawnos-install-update', $url);
	return $code == 0 ? $out : undef;
}

sub github_latest_tag {
	my ($repo) = @_;
	my $body = http_get("https://api.github.com/repos/$repo/releases/latest");
	return undef unless defined $body;
	my $data = eval { JSON::PP->new->decode($body) };
	return undef unless ref $data eq 'HASH';
	my $tag = $data->{tag_name};
	return undef unless defined $tag;
	$tag =~ s/^v//;
	return $tag;
}

sub against_value {
	my ($against) = @_;
	return $version if defined $against && !ref $against && $against eq 'VERSION';
	if (ref $against eq 'HASH') {
		my $path = path_for($against->{repo}, $against->{path});
		return json_pointer(read_json($path), $against->{pointer}) if defined $against->{pointer};
		return field_regex($path, $against->{regex}) if defined $against->{regex};
	}
	return $against;
}

sub read_pin_runtime_version {
	my ($app) = @_;
	my $pin = read_json(File::Spec->catfile($app || '', 'app/src/main/assets/jawnrt.json'));
	return undef unless ref $pin eq 'HASH';
	my $v = json_pointer($pin, 'abi.aarch64.version');
	return defined $v && length $v ? $v : undef;
}

sub resolve {
	my ($text) = @_;
	my @missing;
	$text =~ s{\{\{([A-Za-z0-9_]+)\}\}}{
		my $name = $1;
		my $value = $vars{$name};
		if (!defined $value || !length $value) { push @missing, $name; '' }
		else { $value }
	}ge;
	return ($text, @missing);
}

sub resolve_step {
	my ($step) = @_;
	my @missing;
	my @cmd;
	if ($step->{run}) {
		for my $arg (@{ $step->{run} }) {
			my ($resolved, @need) = resolve($arg);
			push @missing, @need;
			push @cmd, $resolved;
		}
	}
	if ($step->{workflow}) {
		my ($ref, @need) = resolve($step->{ref} || '');
		push @missing, @need;
		my @fields;
		for my $key (sort keys %{ $step->{fields} || {} }) {
			my ($value, @need2) = resolve($step->{fields}{$key});
			push @missing, @need2;
			push @fields, "$key=$value";
		}
		push @cmd, 'gh', 'workflow', 'run', $step->{workflow}, '--ref', $ref;
		push @cmd, map { ('-f', $_) } @fields if @fields;
	}
	for my $need (@{ $step->{needs} || [] }) {
		push @missing, $need unless defined $vars{$need} && length $vars{$need};
	}
	if ($step->{kind} && $step->{kind} eq 'runtime-pin') {
		for my $field (qw(version core x86)) {
			my ($value, @need2) = resolve($step->{$field} || '');
			push @missing, @need2;
			$step->{"_$field"} = $value;
		}
		my @parts;
		for my $part (@{ $step->{parts} || [] }) {
			my ($value, @need2) = resolve($part);
			push @missing, @need2;
			push @parts, $value;
		}
		$step->{_parts} = \@parts;
	}
	@missing = do { my %seen; grep { !$seen{$_}++ } @missing };
	return (\@cmd, \@missing);
}

sub step_platform_ok {
	my ($step) = @_;
	my $want = $step->{platform};
	return 1 unless defined $want && length $want;
	return $platform eq $want;
}

sub missing_requires {
	my ($step) = @_;
	my @missing;
	for my $cmd (@{ $step->{requires} || [] }) {
		push @missing, $cmd unless command_exists($cmd);
	}
	return @missing;
}

sub quote_arg {
	my ($arg) = @_;
	return $arg if $arg =~ /\A[A-Za-z0-9_.,:=\/@%+\\-]+\z/;
	$arg =~ s/'/'\\''/g;
	return "'$arg'";
}

sub command_line {
	my ($cmd) = @_;
	return join ' ', map { quote_arg($_) } @$cmd;
}

# ---------------------------------------------------------------------------
# checks

sub run_checks {
	my @rows;
	for my $target (@selected) {
		for my $check (@{ $target->{checks} || [] }) {
			my %row = (target => $target->{name}, label => $check->{label} || $check->{kind});
			my ($have, $want, $status, $note);
			my $kind = $check->{kind} || '';
			if ($kind eq 'json-version' || $kind eq 'file-version') {
				my $path = path_for($check->{repo}, $check->{path});
				if ($kind eq 'json-version') {
					my $data = read_json($path);
					$have = json_pointer($data, $check->{pointer});
				}
				else {
					$have = field_regex($path, $check->{regex});
				}
				$want = against_value($check->{against});
				$status = !defined $have ? 'missing'
					: !defined $want ? 'unknown'
					: $have eq $want ? 'current' : 'outdated';
			}
			elsif ($kind eq 'staged-glob') {
				my @files = sort { (-s $b) <=> (-s $a) } bsd_glob(File::Spec->catfile($root_abs, $check->{glob}));
				$have = @files ? field_regex($files[0], $check->{regex}) : undef;
				$have = basename($files[0]) if @files && !defined $have;
				$want = against_value($check->{against});
				$status = !@files ? 'missing'
					: !defined $have ? 'unknown'
					: $have eq $want ? 'current' : 'outdated';
			}
			elsif ($kind eq 'glob-exists') {
				my @files = bsd_glob(File::Spec->catfile($root_abs, $check->{glob}));
				$have = @files ? scalar(@files) . ' file(s)' : '';
				$want = 'present';
				$status = @files ? 'built' : 'missing';
			}
			elsif ($kind eq 'github-release') {
				my $pin = against_value($check->{pin});
				my $latest = github_latest_tag($check->{repo});
				$have = defined $pin ? $pin : undef;
				$want = $latest;
				$status = !defined $latest ? 'unknown'
					: !defined $pin ? 'missing'
					: $pin eq $latest ? 'current' : 'outdated';
				$note = 'git tag' if $status ne 'unknown';
			}
			elsif ($kind eq 'feed-json') {
				my $body = http_get($check->{url});
				my $source = 'remote';
				if (!defined $body && $check->{local}) {
					$body = slurp(path_for('jawnos', $check->{local}));
					$source = 'local';
				}
				my $data = defined $body ? eval { JSON::PP->new->decode($body) } : undef;
				if (ref $data ne 'HASH' && $check->{local}) {
					$body = slurp(path_for('jawnos', $check->{local}));
					$source = 'local';
					$data = defined $body ? eval { JSON::PP->new->decode($body) } : undef;
				}
				$have = json_pointer($data, $check->{pointer});
				$want = against_value($check->{against});
				$status = !defined $have ? 'missing'
					: !defined $want ? 'unknown'
					: $have eq $want ? 'current' : 'outdated';
				$note = $source eq 'local' ? 'offline: staged copy' : $source;
			}
			elsif ($kind eq 'termux-runtime') {
				my $manifest = read_json(path_for($check->{repo}, $check->{manifest}));
				my $file = json_pointer($manifest, $check->{pointer});
				my $side = defined $file ? read_json(File::Spec->catfile($root_abs, $check->{built_dir}, "$file.json")) : undef;
				my $built = ref $side eq 'HASH' ? $side->{built} : undef;
				my $tag = github_latest_tag('termux/termux-packages');
				my $tag_date = (defined $tag && $tag =~ /bootstrap-(\d{4})\.(\d{2})\.(\d{2})/) ? "$1-$2-$3" : undef;
				$have = defined $built ? strftime('%Y-%m-%d', gmtime($built)) : undef;
				$want = $tag_date;
				$status = !defined $have ? 'missing'
					: !defined $want ? 'unknown'
					: $have ge $want ? 'current' : 'outdated';
			}
			elsif ($kind eq 'command') {
				my $cwd = ($check->{cwd} || 'root') eq 'app' ? $vars{app_repo} : $root_abs;
				my $first = $check->{run}[1] // '';
				my $local = $first =~ m{^/} ? -f $first : -f File::Spec->catfile($cwd, $first);
				if ($check->{network} && $opt{'no-network'}) {
					$status = 'unknown'; $note = 'network check skipped';
				}
				elsif (!$local) {
					$status = 'missing'; $note = 'command target not in this tree';
				}
				else {
					my $old = getcwd();
					chdir $cwd;
					my ($out, $code) = capture(@{ $check->{run} });
					chdir $old;
					$status = $code == 0 ? 'ok' : 'failed';
					$have = $status eq 'ok' ? 'ok' : 'exit ' . $code;
					$want = 'exit 0';
					$note = $status eq 'ok' ? undef : 'see the command output';
				}
			}
			else {
				$status = 'unknown';
				$note = $check->{text};
			}
			%row = (%row, have => $have, want => $want, status => $status);
			$row{note} = $note if defined $note;
			push @rows, \%row;
		}
	}
	return @rows;
}

# ---------------------------------------------------------------------------
# plan and run

sub step_line {
	my ($step) = @_;
	return command_line($step->{_cmd}) if $step->{_cmd} && @{ $step->{_cmd} };
	return 'update assets/jawnrt.json' if $step->{kind} && $step->{kind} eq 'runtime-pin';
	return '';
}

sub prepare_step {
	my ($step) = @_;
	return () if $step->{kind} && $step->{kind} eq 'note';
	my ($cmd, $missing) = resolve_step($step);
	$step->{_cmd} = $cmd;
	$step->{_missing} = $missing;
	return ($cmd, $missing);
}

sub plan_steps {
	my @rows;
	for my $target (@selected) {
		push @rows, { target => $target->{name}, label => $target->{label},
			have => '[' . join(',', @{ $target->{platforms} || [] }) . ']',
			want => join(',', @{ $target->{requires} || [] }), status => 'target',
			note => $target->{notes} };
		for my $phase (qw(build publish)) {
			for my $step (@{ $target->{$phase} || [] }) {
				next if $step->{kind} && $step->{kind} eq 'note';
				my ($cmd, $missing) = prepare_step($step);
				my @why;
				push @why, 'platform ' . $platform if !step_platform_ok($step);
				my @req = missing_requires($step);
				push @why, 'missing ' . join(',', @req) if @req;
				push @why, 'needs ' . join(',', @$missing) if @$missing;
				push @rows, {
					target => $target->{name}, phase => $phase,
					label => "$phase: " . $step->{label},
					command => step_line($step),
					status => @why ? 'skipped: ' . join('; ', @why) : 'ready',
					note => $step->{note},
				};
			}
		}
	}
	return @rows;
}

sub run_steps {
	my ($phase) = @_;
	my @rows;
	for my $target (@selected) {
		for my $step (@{ $target->{$phase} || [] }) {
			next if $step->{kind} && $step->{kind} eq 'note';
			my ($cmd, $missing) = prepare_step($step);
			my %row = (target => $target->{name}, label => $step->{label});
			if (!step_platform_ok($step)) {
				$row{status} = 'skipped: platform ' . $platform; push @rows, \%row; next;
			}
			my @req = missing_requires($step);
			if (@req) { $row{status} = 'skipped: missing ' . join(',', @req); push @rows, \%row; next; }
			if (@$missing) { $row{status} = 'skipped: needs ' . join(',', @$missing); push @rows, \%row; next; }

			if ($step->{kind} && $step->{kind} eq 'runtime-pin') {
				$row{command} = 'update assets/jawnrt.json';
				if (!$opt{yes}) { $row{status} = 'dry-run'; push @rows, \%row; next; }
				my $ok = update_runtime_pin($step);
				$row{status} = $ok ? 'done' : 'failed: could not write the pin';
				push @rows, \%row; next;
			}
			if ($step->{workflow}) {
				$row{command} = command_line($cmd);
				if (!$opt{yes}) { $row{status} = 'dry-run'; push @rows, \%row; next; }
				my ($out, $code) = capture(@$cmd);
				print $out if defined $out && length $out;
				if ($code != 0) { $row{status} = 'failed: exit ' . $code; push @rows, \%row; next; }
				my ($run) = (defined $out && $out =~ m{/runs/(\d+)}) ? $1 : undef;
				$row{status} = defined $run ? "dispatched run $run" : 'dispatched';
				$row{run} = $run if defined $run;
				push @rows, \%row;
				if ($opt{watch} && defined $run) {
					my ($watch_out, $watch_code) = capture('gh', 'run', 'watch', $run, '--exit-status');
					print $watch_out if defined $watch_out && length $watch_out;
					$row{status} .= $watch_code == 0 ? '; watched: success' : "; watched: exit $watch_code";
				}
				next;
			}
			$row{command} = command_line($cmd);
			if (!$opt{yes}) { $row{status} = 'dry-run'; push @rows, \%row; next; }
			print "==> [$target->{name}] $step->{label}: " . command_line($cmd) . "\n";
			my $cwd = ($step->{cwd} || 'root') eq 'app' ? $vars{app_repo} : $root_abs;
			my $old = getcwd();
			chdir $cwd;
			my $code = system(@$cmd);
			chdir $old;
			$row{status} = $code == 0 ? 'done' : 'failed: exit ' . ($code >> 8);
			push @rows, \%row;
			last if $code != 0;
		}
	}
	return @rows;
}

sub update_runtime_pin {
	my ($step) = @_;
	my $core = $step->{_core} || $step->{core};
	my $x86  = $step->{_x86} || $step->{x86};
	my $ver  = $step->{_version} || $step->{version} || $version;
	my $pin_path = File::Spec->catfile($vars{app_repo}, 'app/src/main/assets/jawnrt.json');
	my $old = read_json($pin_path) || {};
	my $old_parts = ($old->{parts} && ref $old->{parts} eq 'HASH' && ref $old->{parts}{aarch64} eq 'HASH')
		? { %{ $old->{parts}{aarch64} } } : {};
	my $pin = { abi => { aarch64 => {}, x86_64 => $old->{abi}{x86_64} },
	            parts => { aarch64 => $old_parts, x86_64 => $old->{parts}{x86_64} || {} } };
	if (defined $core && -f $core) {
		$pin->{abi}{aarch64} = {
			file => basename($core), sha256 => sha256_file($core),
			size => -s $core, version => $ver,
		};
	}
	else { return 0; }
	if (defined $x86 && -f $x86) {
		$pin->{abi}{x86_64} = { file => basename($x86), sha256 => sha256_file($x86), size => -s $x86, version => $ver };
	}
	for my $part (@{ $step->{_parts} || $step->{parts} || [] }) {
		next unless defined $part && -f $part;
		my $side = read_json("$part.json") || {};
		my $name = $side->{part} || ($part =~ /-([a-z]+)-[0-9.]+\.zip$/ ? $1 : undef);
		next unless defined $name;
		$pin->{parts}{aarch64}{$name} = {
			bins => $side->{bins} || [], file => basename($part),
			min_core => (exists $side->{min_core} ? $side->{min_core} : $ver),
			optional => JSON::PP::true, provides => $side->{provides} || [],
			sha256 => sha256_file($part), size => -s $part,
			version => (defined $side->{version} && length $side->{version} ? $side->{version} : $ver),
		};
	}
	write_json($pin_path, $pin);
	return 1;
}

# ---------------------------------------------------------------------------
# output

sub finish_report {
	my ($mode) = @_;
	my $failed = grep { ($_->{status} || '') =~ /^(?:outdated|missing|failed)/ } @report;
	if ($opt{json}) {
		my $doc = { version => $version, mode => $mode, platform => $platform,
			targets => [ map { $_->{name} } @selected ], rows => \@report,
			summary => { rows => scalar(@report), problems => scalar($failed) } };
		my $json = JSON::PP->new->canonical->pretty->encode($doc);
		print $json;
		write_report($json);
	}
	else {
		printf "%-9s %-40s %-14s %-14s %s\n", 'TARGET', 'CHECK / STEP', 'HAVE', 'WANT', 'STATUS';
		for my $row (@report) {
			my $label = $row->{label} || $row->{target};
			my $have = defined $row->{have} ? $row->{have} : '';
			my $want = defined $row->{want} ? $row->{want} : '';
			my $status = $row->{status} || '';
			$status .= " ($row->{note})" if defined $row->{note} && length $row->{note};
			printf "%-9s %-40s %-14s %-14s %s\n", $row->{target} || '', substr($label, 0, 40),
				substr($have, 0, 14), substr($want, 0, 14), $status;
			print "  $row->{command}\n" if defined $row->{command} && length $row->{command};
		}
		if ($mode eq 'plan' || $mode eq 'build' || $mode eq 'publish') {
			print "\nRun with --yes to execute. Android runtime steps need --runtime-prefix, --core-prefix and --x86-prefix.\n";
		}
		my $json = JSON::PP->new->canonical->pretty->encode({ version => $version, mode => $mode, rows => \@report });
		write_report($json);
	}
	exit(1) if $mode eq 'check' && $failed && !$opt{'no-fail'};
	exit 0;
}

sub write_report {
	my ($json) = @_;
	return unless $opt{'report-file'};
	open(my $fh, '>', $opt{'report-file'}) or die "install_update: write $opt{'report-file'}: $!\n";
	print {$fh} $json;
	close $fh;
}

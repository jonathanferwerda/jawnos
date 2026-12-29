#!/usr/bin/perl

# Staged / affected-only selection for the Rust engine's cargo tests - the
# engine counterpart of scripts/tests_for.pl and scripts/run_tests.pl.
#
#   perl scripts/engine_tests.pl                    working tree vs HEAD
#   perl scripts/engine_tests.pl --staged           what is staged
#   perl scripts/engine_tests.pl --range A..B       a commit range
#   perl scripts/engine_tests.pl --files a b        explicit paths
#   perl scripts/engine_tests.pl --run              run the selection
#   perl scripts/engine_tests.pl --all              every package, whole crate
#   perl scripts/engine_tests.pl --dry-run          print the commands, run nothing
#   perl scripts/engine_tests.pl --json             one machine-readable line
#   perl scripts/engine_tests.pl --cargo-jobs 4     CARGO_BUILD_JOBS cap (default 4)
#   perl scripts/engine_tests.pl --nice 10          lower the cargo child (0 off)
#   perl scripts/engine_tests.pl --strict           exit 2 instead of skipping
#
# A change outside engine/ selects nothing, so a Perl, JS or firmware wave
# runs no cargo test at all: "no engine test needs to run for this change".
# An engine change maps to the package that owns the file and to the narrowest
# test unit inside it:
#
#   crates/jawn-web/tests/a5_five_slices.rs      -> -p jawn-web --test a5_five_slices
#   crates/jawn-web-leaf/src/audio.rs            -> -p jawn-web-leaf --lib audio
#   crates/jawn-web/src/net/content_encoding.rs  -> -p jawn-web --lib net::content_encoding
#   engine/crates/jawn-audio-dsp/src/mixer.rs (the audio engine)       -> -p jawn-audio --lib mixer
#   Cargo.toml, Cargo.lock, build.rs, src/lib.rs, src/main.rs, src/bin/*,
#   examples/*, a tests/ helper, a deleted file  -> the whole crate
#
# The filter is a libtest substring match on the module path, the idiom the
# t/ tests already use (`-p jawn-web --lib backend`). A crate that collects
# six or more units, or already has a whole-crate unit, collapses into one
# whole-crate run: one unfiltered build is cheaper than many filtered ones.
#
# Reverse path dependencies are followed, and narrowed the same way: a
# manifest change runs the dependent whole, while a src module change runs
# only the dependent's files whose public symbols name that module. A
# jawn-ui text-metrics change runs jawn-web's canvas, layout and text
# modules, and skips jawn-web-android when it names none of them - not two
# whole crates. The audio engine is the workspace root package jawn-audio
# (engine/src, engine/tests) plus the jawn-synth and jawn-drums crates; the
# video engine is jawn-video.
#
# --run reuses one shared cargo target directory
# ($JAWNOS_CARGO_TARGET_CACHE, else $XDG_CACHE_HOME/jawnos-cargo, under
# engine/) so the dependency build is incremental across waves, caps
# CARGO_BUILD_JOBS (default 4), and runs at nice 10 like the test children.
# A machine with no Rust toolchain skips the engine, exactly like
# scripts/build_engine.pl and scripts/build_video.pl: the engine is optional.
#
# Exit: 0 ok (including a skip or an empty selection) - 1 a unit failed,
#       2 usage or an unmapped path under --strict.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use Getopt::Long qw(GetOptions);

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";

my ($staged, $range, $all, $run, $json, $strict, $dry, $files_flag, $cargo_jobs, $nice);
GetOptions(
	'staged'      => \$staged,
	'range=s'     => \$range,
	'files'       => \$files_flag,
	'all'         => \$all,
	'run'         => \$run,
	'json'        => \$json,
	'strict'      => \$strict,
	'dry-run'     => \$dry,
	'cargo-jobs=s' => \$cargo_jobs,
	'nice=s'      => \$nice,
	'help|h'      => sub { usage(); exit 0 },
) or do { usage(); exit 2 };

if (defined $cargo_jobs && ($cargo_jobs !~ /^\d+$/ || $cargo_jobs < 1)) {
	die "engine_tests: --cargo-jobs needs a positive number\n";
}
if (defined $nice && ($nice !~ /^\d+$/ || $nice > 20)) {
	die "engine_tests: --nice needs a number from 0 to 20\n";
}

$cargo_jobs = $ENV{'JAWNOS_CARGO_JOBS'} // 4 unless defined $cargo_jobs;
$cargo_jobs = 4 unless defined $cargo_jobs && $cargo_jobs =~ /^\d+$/ && $cargo_jobs > 0;
$nice = 10 unless defined $nice;

my @given = @ARGV;

sub read_text {
	my $path = shift;
	open(my $fh, '<', $path) or return '';
	my $text = do { local $/; <$fh> };
	close $fh;
	return defined $text ? $text : '';
}

sub git_lines {
	my @cmd = @_;
	open(my $fh, '-|', 'git', '-C', $root, @cmd) or return ();
	my @out = map { chomp; $_ } grep { /\S/ } <$fh>;
	close $fh;
	return @out;
}

sub rel {
	my $path = shift;
	$path =~ s{^\Q$root\E/+}{};
	return $path;
}

# --- the packages ------------------------------------------------------------
# engine/Cargo.toml is both the audio engine's package and the workspace root:
# its [package] name is jawn-audio, its members are the crates/<name> folders.
# Each package's path dependencies are recorded so dependents can be followed.

my %pkgs;    # name => { name, dir, depends => [...], tests => {...} }
my %by_dir;  # repo-relative dir => name
my %rev;     # dependency name => [ dependent names ]

sub package_name_of {
	my $toml = shift;
	return $1 if $toml =~ /^\[package\]\s*(.*?)(?:^\[|\z)/ms && $1 =~ /^\s*name\s*=\s*"([^"]+)"/m;
	return '';
}

sub add_package {
	my ($name, $dir) = @_;
	return unless length $name;
	$pkgs{$name} ||= { name => $name, dir => $dir, depends => [], tests => {} };
	$by_dir{$dir} = $name;
}

my $engine_toml = read_text($manifest);
my $root_name = package_name_of($engine_toml);
add_package($root_name, 'engine') if length $root_name;

my @members;
if ($engine_toml =~ /^\[workspace\]\s*(.*?)(?:^\[|\z)/ms) {
	my $ws = $1;
	if ($ws =~ /members\s*=\s*\[(.*?)\]/ms) {
		@members = ($1 =~ /"([^"]+)"/g);
	}
}
for my $member (@members) {
	my $dir = "engine/$member";
	$dir =~ s{/+$}{};
	my $name = package_name_of(read_text("$root/$dir/Cargo.toml"));
	add_package($name, $dir) if length $name;
}

# Path dependencies: any `foo = { ... path = "..." ... }` line in a manifest,
# resolved relative to that package's directory.
for my $pkg (values %pkgs) {
	my $toml = read_text("$root/$pkg->{dir}/Cargo.toml");
	for my $line (split /\n/, $toml) {
		next unless $line =~ /^\s*([A-Za-z0-9_-]+)\s*=\s*\{([^}]*)\}/;
		my ($dep, $rest) = ($1, $2);
		next unless $rest =~ /\bpath\s*=\s*"([^"]+)"/;
		my $rel_dir = abs_path(File::Spec->catdir($root, $pkg->{dir}, $1));
		$rel_dir = '' unless defined $rel_dir;
		$rel_dir =~ s{^\Q$root\E/+}{};
		my $target = $by_dir{$rel_dir};
		next unless defined $target;
		push @{ $pkg->{depends} }, $target unless grep { $_ eq $target } @{ $pkg->{depends} };
		push @{ $rev{$target} }, $pkg->{name} unless grep { $_ eq $pkg->{name} } @{ $rev{$target} || [] };
	}
}

# Integration test targets: the .rs files directly under the package's tests/.
for my $pkg (values %pkgs) {
	opendir(my $dh, "$root/$pkg->{dir}/tests") or next;
	for my $entry (sort readdir $dh) {
		next unless $entry =~ /^([A-Za-z0-9_-]+)\.rs$/;
		$pkg->{tests}{$1} = 1;
	}
	closedir $dh;
}

sub dependents {
	my $name = shift;
	my (%seen, @out);
	my @queue = @{ $rev{$name} || [] };
	while (@queue) {
		my $dep = shift @queue;
		next if $seen{$dep}++;
		push @out, $dep;
		push @queue, @{ $rev{$dep} || [] };
	}
	return @out;
}

# --- the change --------------------------------------------------------------

my @changed;
if (@given) {
	@changed = map { rel($_) } @given;
}
elsif ($range) {
	@changed = git_lines('diff', '--name-only', '--no-renames', $range);
}
elsif ($staged) {
	@changed = git_lines('diff', '--name-only', '--cached', '--no-renames');
}
elsif (!$all) {
	@changed = (
		git_lines('diff', '--name-only', '--no-renames', 'HEAD'),
		git_lines('ls-files', '--others', '--exclude-standard'),
	);
}
else {
	@changed = ('engine/Cargo.toml');
}

my %seen_path;
@changed = grep { length && !$seen_path{$_}++ } @changed;

# Files no cargo test observes: the engine's C sources, lockfiles and docs
# under engine/ still trigger the crate that carries them, everything else is
# ignored.
sub engine_ignored {
	my $path = shift;
	return 1 unless $path =~ m{^engine/};
	return 1 if $path =~ m{^engine/target/};
	return 1 if $path =~ /\.(?:md|txt)$/;
	return 0;
}

# A package's narrowest unit for one changed file inside it.
# Returns (kind, value): ('whole') | ('test', target) | ('filter', module).
# Public names a changed source file exports. A dependent crate is narrowed by
# what it actually names: a change in jawn-ui/src/text.rs runs jawn-web's
# canvas and layout modules, not the whole crate, and skips jawn-web-android
# entirely when it names none of them.
my %GENERIC = map { $_ => 1 } qw(
	new get set len is_empty default parse from run render into iter next
	reset clear open close read write error kind color width height name value
	x y w h id index count size add remove push pop insert delete update list
	create build start stop send recv take put has contains to_string clone
);

sub module_symbols {
	my $file = shift;
	my $text = read_text("$root/$file");
	return () unless length $text;
	my %sym;
	while ($text =~ /^\s*pub\s+(?:async\s+)?(?:fn|struct|enum|trait|type|const|static|union|mod)\s+([A-Za-z_][A-Za-z0-9_]*)/mg) {
		$sym{$1} = 1;
	}
	while ($text =~ /^\s*pub\s+use\s+([^;]+);/mg) {
		my $clause = $1;
		while ($clause =~ /\b([A-Za-z_][A-Za-z0-9_]*)\b/g) {
			$sym{$1} = 1;
		}
	}
	return grep {
		length $_ >= 5 && !$GENERIC{$_} && !/^(?:self|super|crate)$/
	} keys %sym;
}

# Every .rs file in a package's src/ and tests/, repo-relative.
sub package_files {
	my $pkg = shift;
	my @out;
	my @dirs = ("$root/$pkg->{dir}/src", "$root/$pkg->{dir}/tests");
	while (my $dir = shift @dirs) {
		opendir(my $dh, $dir) or next;
		for my $entry (sort readdir $dh) {
			next if $entry eq '.' || $entry eq '..' || $entry eq 'target';
			my $path = "$dir/$entry";
			if (-d $path) { push @dirs, $path; next }
			next unless $entry =~ /\.rs$/;
			push @out, rel($path);
		}
		closedir $dh;
	}
	return @out;
}

# A file in the dependent names one of the changed module's public symbols
# through the dependency's own path: a qualified `jawn_ui::text_size`
# (or `jawn_ui::host::Host`) or an entry in a `use jawn_ui::{...}` list.
# The qualified form is what keeps a local `buffer` or `present` in another
# crate from counting as a use of jawn-web's audio module.
sub mentions_any {
	my ($file, $dep_ident, @symbols) = @_;
	my $text = read_text("$root/$file");
	return 0 unless length $text;
	return 0 unless $text =~ /\b\Q$dep_ident\E\s*::/;
	for my $symbol (@symbols) {
		next unless $text =~ /\b\Q$symbol\E\b/;
		return 1 if $text =~ /\b\Q$dep_ident\E\s*::\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*::\s*)*\Q$symbol\E\b/;
		# `use jawn_ui::{InputEvent, Key, Host}` - the names live in one
		# brace list after the crate path.
		while ($text =~ /\buse\s+\Q$dep_ident\E\s*::\s*\{([^}]*)\}/gs) {
			return 1 if $1 =~ /\b\Q$symbol\E\b/;
		}
	}
	return 0;
}

sub classify_file {
	my ($pkg, $rel_file, $exists) = @_;
	return ('whole') unless $exists;
	my $sub = $rel_file;
	$sub =~ s{^\Q$pkg->{dir}\E/+}{};
	if ($sub =~ m{^tests/([A-Za-z0-9_-]+)\.rs$} && $pkg->{tests}{$1}) {
		return ('test', $1);
	}
	if ($sub =~ m{^src/(.+)\.rs$}) {
		my $mod = $1;
		return ('whole') if $mod =~ m{^(?:lib|main)$};
		return ('whole') if $mod =~ m{^bin/} || $mod =~ m{/main$};
		$mod =~ s{/mod$}{};
		my $path = join('::', split m{/}, $mod);
		return ('filter', $path);
	}
	return ('whole');
}

my %whole;    # pkg => 1
my %filters;  # pkg => [ modules ]
my %targets;  # pkg => [ test targets ]
my %why;      # pkg => [ paths ]
my @ignored;
my @unmapped;

my $note = sub {
	my ($pkg, $path) = @_;
	push @{ $why{$pkg} }, $path unless grep { $_ eq $path } @{ $why{$pkg} || [] };
};

if ($all) {
	for my $name (sort keys %pkgs) {
		$whole{$name} = 1;
		$note->($name, '(all)');
	}
}
else {
	for my $path (@changed) {
		if (engine_ignored($path)) {
			push @ignored, $path;
			next;
		}
		if ($path =~ m{^engine/Cargo\.(?:toml|lock)$} || $path eq 'engine/build.rs') {
			for my $name (sort keys %pkgs) {
				$whole{$name} = 1;
				$note->($name, $path);
			}
			next;
		}
		my ($pkg_name, $pkg_dir);
		if ($path =~ m{^engine/crates/([^/]+)/}) {
			$pkg_dir = "engine/crates/$1";
			$pkg_name = $by_dir{$pkg_dir};
		}
		elsif ($path =~ m{^engine/(?:src|tests|examples|benches)/} || $path eq 'engine/Cargo.toml') {
			$pkg_dir = 'engine';
			$pkg_name = $by_dir{'engine'};
		}
		unless (defined $pkg_name) {
			push @unmapped, $path;
			next;
		}
		my $pkg = $pkgs{$pkg_name};
		my $exists = -e "$root/$path" ? 1 : 0;
		my ($kind, $value) = classify_file($pkg, $path, $exists);
		$note->($pkg_name, $path);
		if ($kind eq 'whole') { $whole{$pkg_name} = 1 }
		elsif ($kind eq 'test') {
			push @{ $targets{$pkg_name} }, $value
				unless grep { $_ eq $value } @{ $targets{$pkg_name} || [] };
		}
		elsif ($kind eq 'filter') {
			push @{ $filters{$pkg_name} }, $value
				unless grep { $_ eq $value } @{ $filters{$pkg_name} || [] };
		}
		# A dependent crate links the changed package: follow it, but narrow. A
		# manifest or library-root change runs the dependent whole; a src module
		# change runs only the dependent's files that name one of that module's
		# public symbols (a text-metrics helper change runs jawn-web's
		# canvas/layout/style/text, not every jawn-web test, and drops
		# jawn-web-android entirely). A test-only edit links nothing new, so it
		# drags nothing in.
		if ($path =~ m{^\Q$pkg->{dir}\E/Cargo\.toml$}
			|| ($kind eq 'whole' && $path =~ m{^\Q$pkg->{dir}\E/src/})) {
			for my $dep (dependents($pkg_name)) {
				$whole{$dep} = 1;
				$note->($dep, "$path (depends on $pkg_name)");
			}
		}
		elsif ($kind eq 'filter' && $path =~ /^\Q$pkg->{dir}\E\/src\//) {
			my @symbols = module_symbols($path);
			# The dependency's Rust path: jawn-ui is `jawn_ui` in the
			# dependent's source.
			(my $dep_ident = $pkg_name) =~ s/-/_/g;
			for my $dep (dependents($pkg_name)) {
				# A module that exports no public type, constant or function (only
				# `pub(crate)` or private items, like layout_api) cannot be named
				# from another crate, so no dependent needs to run for it.
				unless (@symbols) {
					$note->($dep, "$path (depends on $pkg_name; no public exports)");
					next;
				}
				my @hit = grep { mentions_any($_, $dep_ident, @symbols) } package_files($pkgs{$dep});
				# jawn-ui's `Host` is the shared host surface; a change to it
				# reaches almost every jawn-web file through `use jawn_ui::{...}`
				# without the `jawn_ui::` path, so the narrowed selection is
				# the whole crate there. Same for anything matching this much.
				my $dep_total = scalar package_files($pkgs{$dep});
				if ($dep_total && @hit > 0 && @hit >= $dep_total / 2) {
					$whole{$dep} = 1;
					$note->($dep, "$path (depends on $pkg_name; $dep_total files name it)");
					next;
				}
				unless (@hit) {
					$note->($dep, "$path (depends on $pkg_name; nothing names its symbols)");
					next;
				}
				$note->($dep, "$path (depends on $pkg_name)");
				my $dep_pkg = $pkgs{$dep};
				for my $file (@hit) {
					my ($dk, $dv) = classify_file($dep_pkg, $file, 1);
					if ($dk eq 'whole') { $whole{$dep} = 1 }
					elsif ($dk eq 'test') {
						push @{ $targets{$dep} }, $dv
							unless grep { $_ eq $dv } @{ $targets{$dep} || [] };
					}
					else {
						push @{ $filters{$dep} }, $dv
							unless grep { $_ eq $dv } @{ $filters{$dep} || [] };
					}
				}
			}
		}
	}
}

# --- build the units ---------------------------------------------------------

my @units;
for my $name (sort keys %pkgs) {
	my @f = @{ $filters{$name} || [] };
	my @t = @{ $targets{$name} || [] };
	my $all_whole = $whole{$name} || 0;
	# One unfiltered run is cheaper than many filtered ones, but each filtered
	# run is only a test-binary start once the crate is warm, and a whole-crate
	# run also pulls in every integration test. Six or more units in one crate
	# collapse into one whole-crate run.
	$all_whole = 1 if $all_whole || @f + @t >= 6;
	next unless $all_whole || @f || @t;
	if ($all_whole) {
		push @units, { package => $name, args => [], why => $why{$name} || [], unit => 'whole crate' };
		next;
	}
	for my $target (@t) {
		push @units, { package => $name, args => ['--test', $target], why => $why{$name} || [], unit => "--test $target" };
	}
	for my $module (@f) {
		push @units, { package => $name, args => ['--lib', $module], why => $why{$name} || [], unit => "--lib $module" };
	}
}

# --- the toolchain -----------------------------------------------------------

sub find_cargo {
	my $given = $ENV{'CARGO'} || '';
	return $given if length $given;
	my $on_path = grep { -x File::Spec->catfile($_, 'cargo') } File::Spec->path;
	return 'cargo' if $on_path;
	my $home = $ENV{'HOME'} || '';
	my $local = length $home ? "$home/.cargo/bin/cargo" : '';
	return $local if length $local && -x $local;
	return '';
}

my $cargo = find_cargo();

sub shared_target_dir {
	my $base = $ENV{'JAWNOS_CARGO_TARGET_CACHE'};
	if (!defined $base || !length $base) {
		my $cache = $ENV{'XDG_CACHE_HOME'};
		$cache = (($ENV{'HOME'} || '/tmp') . '/.cache') unless defined $cache && length $cache;
		$base = "$cache/jawnos-cargo";
	}
	my $dir = "$base/engine";
	my $ok = eval { make_path($dir); -d $dir && -w $dir };
	return $ok ? $dir : tempdir(CLEANUP => 1);
}

sub cargo_cmd {
	my $unit = shift;
	return ($cargo, 'test', '--offline', '--manifest-path', $manifest, '-p', $unit->{package}, @{ $unit->{args} });
}

my $nice_prefix = sub {
	return () if !$nice;    # 0 disables
	for my $bin ('/usr/bin/nice', '/bin/nice') {
		return ($bin, '-n', $nice) if -x $bin;
	}
	return ();
};

# --- say it ------------------------------------------------------------------

if ($json) {
	my $q = sub { join(',', map { my $s = $_; $s =~ s/(["\\])/\\$1/g; qq{"$s"} } @_) };
	my @u;
	for my $unit (@units) {
		my @cmd = cargo_cmd($unit);
		push @u, '{"package":"' . $unit->{package} . '","args":[' . $q->(@{ $unit->{args} }) . '],'
			. '"unit":"' . $unit->{unit} . '","command":[' . $q->(@cmd) . ']}';
	}
	print '{"changed":[' . $q->(@changed) . '],"units":[' . join(',', @u) . '],'
		. '"ignored":[' . $q->(@ignored) . '],"unmapped":[' . $q->(@unmapped) . '],'
		. '"cargo":"' . $cargo . '","selected":' . scalar(@units) . ','
		. '"packages":' . scalar(keys %pkgs) . "}\n";
	exit($strict && @unmapped ? 2 : 0);
}

if (@changed) {
	print "changed: ", scalar(@changed), "\n";
	for my $path (@changed) {
		my @owners = grep { grep { $_ eq $path } @{ $units[$_]{why} || [] } } 0 .. $#units;
		my $line = @owners
			? join(' ', map { $units[$_]{package} . ': ' . $units[$_]{unit} } @owners)
			: (grep({ $_ eq $path } @ignored) ? '(not engine work)' : (grep({ $_ eq $path } @unmapped) ? 'unmapped' : '(covered by a crate unit)'));
		printf "  %-52s %s\n", $path, $line;
	}
}

if (@unmapped) {
	print "UNMAPPED: $_ (not under engine/ and not a package)\n" for @unmapped;
}
if (!@units) {
	print "no engine test needs to run for this change\n";
	if ($strict && @unmapped) { exit 2 }
	exit 0;
}

printf "selected %d engine test unit(s) across %d package(s)\n", scalar(@units), scalar(keys %pkgs);
for my $unit (@units) {
	printf "  %-16s %s\n", $unit->{package}, $unit->{unit};
}

my @commands = map { [ cargo_cmd($_) ] } @units;
if ($dry) {
	print join(' ', @$_), "\n" for @commands;
	exit 0;
}

unless (length $cargo) {
	print "skip: no Rust toolchain (the engine is optional; the browser path still works)\n";
	exit 0;
}

if (!$run) {
	print "run: perl scripts/engine_tests.pl --run" . ($staged ? ' --staged' : '') . "\n";
	exit 0;
}

# --- run ---------------------------------------------------------------------

local $ENV{'CARGO_TARGET_DIR'} = $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'}
	? $ENV{'CARGO_TARGET_DIR'} : shared_target_dir();
local $ENV{'CARGO_BUILD_JOBS'} = $cargo_jobs;
local $ENV{'RUST_TEST_THREADS'} = $cargo_jobs if !defined $ENV{'RUST_TEST_THREADS'};

my $failed = 0;
for my $i (0 .. $#units) {
	my $unit = $units[$i];
	my @cmd = ($nice_prefix->(), @{ $commands[$i] });
	my $start = time;
	print "engine: $unit->{package} $unit->{unit} ...\n";
	my $rc = system(@cmd);
	my $secs = time - $start;
	if ($rc == 0) {
		print "ok   $unit->{package} $unit->{unit} (${secs}s)\n";
	}
	else {
		$failed++;
		my $code = $rc >> 8;
		print "FAIL $unit->{package} $unit->{unit} (exit $code, ${secs}s)\n";
	}
}
exit($failed ? 1 : 0);

sub usage {
	print <<'USAGE';
Usage: perl scripts/engine_tests.pl [options] [path...]

  --staged         map what is staged (default: working tree vs HEAD)
  --range A..B     map a commit range
  --files a b      map explicit paths
  --all            every package, whole crate
  --run            run the selected cargo test units
  --dry-run        print the cargo commands and exit
  --json           one machine-readable line (units, commands, selection)
  --cargo-jobs N   CARGO_BUILD_JOBS cap for the run (default 4)
  --nice N         lower the cargo child by N (default 10, 0 disables)
  --strict         exit 2 when a path is not mapped to a package

A change outside engine/ selects nothing. Inside engine/, a changed test file
runs that integration test (--test NAME), a changed src module runs that
module's unit tests (--lib module::path), and a manifest, library root, binary,
example, helper or deleted file runs the whole crate; reverse path dependencies
run whole too. Three or more units in one crate collapse into one whole-crate
run. The audio engine is jawn-audio (engine/src, engine/tests) with jawn-synth
and jawn-drums; the video engine is jawn-video.
USAGE
}

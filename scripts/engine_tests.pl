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
# A change outside engine/ and kernel/ selects nothing, so a Perl, JS or
# firmware wave runs no cargo test at all: "no engine test needs to run for
# this change". An engine change (engine/ or the J kernel workspace
# kernel/, whose members are kernel/crates/*) maps to the package that owns
# the file and to the narrowest test unit inside it:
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

# The J kernel workspace (kernel/Cargo.toml): its members are a glob
# (crates/*), each crate its own package with its own manifest under
# kernel/crates/<name>. The VPN engine crates (j-vpn, j-dns, j-vpn-l3) and
# the kernel mechanisms are addressed the same way as the engine crates.
my $kernel_manifest = "$root/kernel/Cargo.toml";
my $kernel_toml = read_text($kernel_manifest);
my $kernel_root = 0;
if ($kernel_toml =~ /^\[workspace\]/m) {
	$kernel_root = 1;
	my @patterns;
	if ($kernel_toml =~ /members\s*=\s*\[(.*?)\]/ms) {
		@patterns = ($1 =~ /"([^"]+)"/g);
	}
	for my $pattern (@patterns) {
		for my $member_manifest (sort glob("$root/kernel/$pattern/Cargo.toml")) {
			my ($dir) = $member_manifest =~ m{^\Q$root\E/(.*)/Cargo\.toml$};
			next unless defined $dir;
			my $name = package_name_of(read_text($member_manifest));
			add_package($name, $dir) if length $name;
		}
	}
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

# Files no cargo test observes: the engine's and kernel workspace's C and
# asm sources, lockfiles and docs under engine/ or kernel/ still trigger the
# crate that carries them, everything else is ignored.
sub engine_ignored {
	my $path = shift;
	return 1 unless $path =~ m{^(?:engine|kernel)/};
	return 1 if $path =~ m{^(?:engine|kernel)/target/};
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

# --- re-export tables and dependent narrowing --------------------------------
# A sibling crate's module can be named by a dependent in two ways: directly
# through the dependency's Rust path, or through a crate-root re-export.
# `jawn-web-host/src/exports.rs` turns `pub use jawn_web_dom::{dom, canvas}`
# into local `crate::dom` / `crate::canvas` aliases and re-exports individual
# items (`pub use dom::{Dom, NodeId}`), and `jawn-web` forwards the host's root
# with `pub use jawn_web_host::*;`. Read those `pub use` tables so a sibling
# module edit narrows to the dependent files that actually name the module or
# one of its symbols, instead of treating the table file itself (often lib.rs)
# as a whole-crate use.

my %pkg_ident;
for my $p (values %pkgs) {
	(my $id = $p->{name}) =~ s/-/_/g;
	$pkg_ident{$id} = $p->{name};
}

my %exports_cache;
my %exports_building;

sub source_modules {
	my $pkg = shift;
	my $lib = read_text("$root/$pkg->{dir}/src/lib.rs");
	my %mod;
	while ($lib =~ /^\s*(?:pub\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*;/mg) {
		$mod{$1} = 1;
	}
	return \%mod;
}

sub strip_pub_uses {
	my $text = shift;
	$text =~ s/^\s*pub\s+use\s+[^;]+;//msg;
	return $text;
}

sub strip_comments {
	my $text = shift;
	$text =~ s{//[^\n]*}{}g;
	return $text;
}

sub split_use_entries {
	my $inner = shift;
	my @entries;
	for my $part (split /,/, $inner) {
		$part =~ s/^\s+|\s+$//g;
		next unless length $part;
		my ($name, $alias) = $part =~ /^([A-Za-z_][A-Za-z0-9_]*)(?:\s+as\s+([A-Za-z_][A-Za-z0-9_]*))?$/;
		next unless defined $name;
		push @entries, [ $name, defined $alias ? $alias : $name ];
	}
	return @entries;
}

sub parse_use_clause {
	my $clause = shift;
	$clause =~ s/\s+/ /g;
	$clause =~ s/^\s+|\s+$//g;
	return { star => 1, base => $1 } if $clause =~ m!^(.*?)\s*::\s*\*\s*$!;
	if ($clause =~ m!^(.*?)\s*::\s*\{([^}]*)\}\s*$!s) {
		return { base => $1, entries => [ split_use_entries($2) ] };
	}
	my ($path, $alias);
	if ($clause =~ m!^(.*?)\s+as\s+([A-Za-z_][A-Za-z0-9_]*)\s*$!) {
		($path, $alias) = ($1, $2);
	}
	else { $path = $clause }
	my @seg = split /\s*::\s*/, $path;
	my $name = pop @seg;
	return undef unless defined $name && length $name;
	return { base => join('::', @seg), name => $name, alias => defined $alias ? $alias : $name };
}

sub module_file {
	my ($pkg, $module) = @_;
	my $base = "$pkg->{dir}/src/" . join('/', split /::/, $module);
	for my $candidate ("$base.rs", "$base/mod.rs") {
		return $candidate if -f "$root/$candidate";
	}
	return '';
}

sub resolve_base {
	my ($pkg, $base, $env) = @_;
	return undef unless defined $base;
	my @seg = split /\s*::\s*/, $base;
	return undef unless @seg;
	if ($seg[0] eq 'crate' || $seg[0] eq 'self' || $seg[0] eq 'super') { shift @seg; }
	return { kind => 'crate', pkg => $pkg->{name} } unless @seg;
	my $first = shift @seg;
	my $target;
	if (exists $env->{$first}) {
		$target = { %{ $env->{$first} } };
	}
	elsif (exists $pkg_ident{$first}) {
		my $dpkg = $pkg_ident{$first};
		unless (@seg) {
			return { kind => 'crate', pkg => $dpkg };
		}
		my $sub = shift @seg;
		my $dex = package_exports($dpkg);
		$target = exists $dex->{$sub}
			? { %{ $dex->{$sub} } }
			: { kind => 'item', pkg => $dpkg, module => '', item => $sub };
	}
	elsif (-f "$root/$pkg->{dir}/src/$first.rs" || -d "$root/$pkg->{dir}/src/$first") {
		$target = { kind => 'module', pkg => $pkg->{name}, module => $first };
	}
	else { return undef; }
	if (@seg) {
		if (($target->{kind} || '') eq 'module' || ($target->{kind} || '') eq 'crate') {
			my $m = join('::', grep { length } ($target->{module} // '', @seg));
			$target = { kind => 'module', pkg => $target->{pkg}, module => $m };
		}
		else {
			$target = { kind => 'item', pkg => $target->{pkg}, module => $target->{module} // '', item => $seg[-1] };
		}
	}
	return $target;
}

sub export_name {
	my ($out, $env, $name, $entry) = @_;
	$out->{$name} = $entry unless exists $out->{$name};
	$env->{$name} = $entry;
}

sub process_export_file {
	my ($file, $pkg, $out, $env, $seen) = @_;
	return if $seen->{$file}++;
	my $text = read_text("$root/$file");
	return unless length $text;
	# `use crate::{a, b};` aliases local modules for later `pub use a::{...}`.
	while ($text =~ /^\s*use\s+crate\s*::\s*\{([^}]*)\}\s*;/mg) {
		for my $part (split /,/, $1) {
			$part =~ s/^\s+|\s+$//g;
			next unless $part =~ /^([A-Za-z_][A-Za-z0-9_]*)$/;
			$env->{$1} ||= { kind => 'module', pkg => $pkg->{name}, module => $1 };
		}
	}
	my @clauses;
	while ($text =~ /^\s*pub\s+use\s+([^;]+);/mg) {
		push @clauses, $1;
	}
	for my $clause (@clauses) {
		my $u = parse_use_clause($clause);
		next unless $u;
		my $base = resolve_base($pkg, $u->{base}, $env);
		if ($u->{star}) {
			next unless $base;
			if (($base->{kind} || '') eq 'crate' && $base->{pkg} ne $pkg->{name}) {
				my $dex = package_exports($base->{pkg});
				for my $name (keys %$dex) {
					export_name($out, $env, $name, { %{ $dex->{$name} } });
				}
			}
			elsif (($base->{kind} || '') eq 'module' && $base->{pkg} eq $pkg->{name}) {
				my $mfile = module_file($pkg, $base->{module});
				process_export_file($mfile, $pkg, $out, $env, $seen) if length $mfile;
			}
			next;
		}
		next unless $base;
		if ($u->{entries}) {
			for my $pair (@{ $u->{entries} }) {
				my ($name, $alias) = @$pair;
				if ($name eq 'self') {
					$alias = (split /\s*::\s*/, $u->{base})[-1] if $alias eq 'self';
					export_name($out, $env, $alias, { %$base });
					next;
				}
				if (($base->{kind} || '') eq 'crate') {
					my $dex = package_exports($base->{pkg});
					if (exists $dex->{$name}) {
						export_name($out, $env, $alias, { %{ $dex->{$name} } });
					}
					else {
						export_name($out, $env, $alias, { kind => 'item', pkg => $base->{pkg}, module => '', item => $name });
					}
				}
				elsif (($base->{kind} || '') eq 'module') {
					export_name($out, $env, $alias, { kind => 'item', pkg => $base->{pkg}, module => $base->{module}, item => $name });
				}
			}
		}
		else {
			my $name = $u->{alias};
			if (($base->{kind} || '') eq 'crate') {
				my $dex = package_exports($base->{pkg});
				my $entry = exists $dex->{$u->{name}}
					? { %{ $dex->{$u->{name}} } }
					: { kind => 'item', pkg => $base->{pkg}, module => '', item => $u->{name} };
				export_name($out, $env, $name, $entry);
			}
			elsif (($base->{kind} || '') eq 'module') {
				export_name($out, $env, $name, { kind => 'item', pkg => $base->{pkg}, module => $base->{module}, item => $u->{name} });
			}
		}
	}
}

sub package_exports {
	my $name = shift;
	return $exports_cache{$name} if exists $exports_cache{$name};
	return {} if $exports_building{$name}++;
	my $pkg = $pkgs{$name};
	my %out;
	my %env;
	my $mods = source_modules($pkg);
	for my $m (keys %$mods) {
		$env{$m} = { kind => 'module', pkg => $name, module => $m };
	}
	my $lib = "$pkg->{dir}/src/lib.rs";
	process_export_file($lib, $pkg, \%out, \%env, {}) if -f "$root/$lib";
	my $lib_text = read_text("$root/$lib");
	while ($lib_text =~ /^\s*pub\s+mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*;/mg) {
		$out{$1} ||= { kind => 'module', pkg => $name, module => $1 };
	}
	delete $exports_building{$name};
	return $exports_cache{$name} = \%out;
}

sub path_re {
	my $path = shift // '';
	return join('\s*::\s*', map { quotemeta } grep { length } split /::/, $path);
}

sub direct_mentions {
	my ($text, $changed_ident, $changed_module, $sym) = @_;
	return 0 unless $text =~ /\b\Q$changed_ident\E\s*::/;
	my @seg = grep { length } split /::/, $changed_module;
	if (@seg) {
		my $mod_re = join('\s*::\s*', map { quotemeta } @seg);
		return 1 if $text =~ /\b\Q$changed_ident\E\s*::\s*$mod_re\b/;
	}
	for my $symbol (keys %$sym) {
		next unless $text =~ /\b\Q$symbol\E\b/;
		return 1 if $text =~ /\b\Q$changed_ident\E\s*::\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*::\s*)*\Q$symbol\E\b/;
		while ($text =~ /\buse\s+\Q$changed_ident\E\s*::\s*\{([^}]*)\}/gs) {
			return 1 if $1 =~ /\b\Q$symbol\E\b/;
		}
	}
	return 0;
}

sub entry_match {
	my ($entry, $changed_pkg, $changed_module, $sym) = @_;
	return unless ($entry->{pkg} // '') eq $changed_pkg;
	my $module = $entry->{module} // '';
	return unless length $module;
	if (($entry->{kind} || '') eq 'module') {
		return ('module', '') if $module eq $changed_module;
		if (index($changed_module, $module . '::') == 0) {
			return ('ancestor', substr($changed_module, length($module) + 2));
		}
		return;
	}
	if (($entry->{kind} || '') eq 'item' && $module eq $changed_module) {
		return ('item', '') if !%$sym || $sym->{$entry->{item} // ''};
	}
	return;
}

sub entry_used_internal {
	my ($text, $name, $type, $rest, $sym) = @_;
	if ($type eq 'module') {
		return 1 if $text =~ /\bcrate\s*::\s*\Q$name\E\b/;
		return 1 if $text =~ /\bself\s*::\s*\Q$name\E\b/;
	}
	elsif ($type eq 'ancestor') {
		my $rest_re = path_re($rest);
		return 1 if length $rest_re && $text =~ /\bcrate\s*::\s*\Q$name\E\s*::\s*$rest_re\b/;
		for my $symbol (keys %$sym) {
			next unless $text =~ /\b\Q$symbol\E\b/;
			return 1 if $text =~ /\bcrate\s*::\s*\Q$name\E\s*::\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*::\s*)*\Q$symbol\E\b/;
			while ($text =~ /\buse\s+crate\s*::\s*\Q$name\E\s*::\s*\{([^}]*)\}/gs) {
				return 1 if $1 =~ /\b\Q$symbol\E\b/;
			}
		}
	}
	elsif ($type eq 'item') {
		return 1 if $text =~ /\bcrate\s*::\s*\Q$name\E\b/;
		if ($text =~ /\buse\s+crate\s*::\s*\*\s*;/ && $text =~ /\b\Q$name\E\b/) {
			return 1;
		}
	}
	return 0;
}

sub entry_used_external {
	my ($text, $ident, $name, $type, $rest, $sym) = @_;
	if ($type eq 'module') {
		return 1 if $text =~ /\b\Q$ident\E\s*::\s*\Q$name\E\b/;
		return 1 if $text =~ /\buse\s+\Q$ident\E\s*::\s*\Q$name\E\b/;
		while ($text =~ /\buse\s+\Q$ident\E\s*::\s*\{([^}]*)\}/gs) {
			return 1 if $1 =~ /\b\Q$name\E\b/;
		}
	}
	elsif ($type eq 'ancestor') {
		my $rest_re = path_re($rest);
		return 1 if length $rest_re && $text =~ /\b\Q$ident\E\s*::\s*\Q$name\E\s*::\s*$rest_re\b/;
		for my $symbol (keys %$sym) {
			next unless $text =~ /\b\Q$symbol\E\b/;
			return 1 if $text =~ /\b\Q$ident\E\s*::\s*\Q$name\E\s*::\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*::\s*)*\Q$symbol\E\b/;
			while ($text =~ /\buse\s+\Q$ident\E\s*::\s*\Q$name\E\s*::\s*\{([^}]*)\}/gs) {
				return 1 if $1 =~ /\b\Q$symbol\E\b/;
			}
		}
	}
	elsif ($type eq 'item') {
		return 1 if $text =~ /\b\Q$ident\E\s*::\s*\Q$name\E\b/;
		while ($text =~ /\buse\s+\Q$ident\E\s*::\s*\{([^}]*)\}/gs) {
			return 1 if $1 =~ /\b\Q$name\E\b/;
		}
		if ($text =~ /\buse\s+\Q$ident\E\s*::\s*\*\s*;/ && $text =~ /\b\Q$name\E\b/) {
			return 1;
		}
	}
	return 0;
}

sub dependent_hits {
	my ($dep_name, $changed_pkg, $changed_ident, $changed_module, $symbols) = @_;
	my $dep_pkg = $pkgs{$dep_name};
	my %sym = map { $_ => 1 } @$symbols;
	(my $own_ident = $dep_name) =~ s/-/_/g;
	# Matching root exports of this package and its direct dependencies, grouped
	# by the crate ident a source file would use to reach them.
	my @groups;
	my $own = package_exports($dep_name);
	my @own_matches;
	for my $name (keys %$own) {
		my @m = entry_match($own->{$name}, $changed_pkg, $changed_module, \%sym);
		push @own_matches, [ $name, @m ] if @m;
	}
	push @groups, { ident => $own_ident, matches => \@own_matches, internal => 1 } if @own_matches;
	for my $dep_name (@{ $dep_pkg->{depends} || [] }) {
		my $dex = package_exports($dep_name);
		my @matches;
		for my $name (keys %$dex) {
			my @m = entry_match($dex->{$name}, $changed_pkg, $changed_module, \%sym);
			push @matches, [ $name, @m ] if @m;
		}
		next unless @matches;
		(my $did = $dep_name) =~ s/-/_/g;
		push @groups, { ident => $did, matches => \@matches, internal => 0 };
	}
	my @hits;
	for my $file (package_files($dep_pkg)) {
		# A binary/main file has no narrow unit and would collapse the whole
		# dependent; a library module or integration test is the test surface.
		next if $file =~ m{/src/(?:bin/|main\.rs$)};
		my $text = strip_pub_uses(strip_comments(read_text("$root/$file")));
		next unless length $text;
		my $hit = direct_mentions($text, $changed_ident, $changed_module, \%sym);
		unless ($hit) {
			my $external_own = $file =~ m{/(?:tests|src/bin)/};
			for my $group (@groups) {
				my $self_crate = $group->{ident} eq $own_ident && $group->{internal};
				for my $m (@{ $group->{matches} }) {
					my ($name, $type, $rest) = @$m;
					if ($self_crate && !$external_own) {
						$hit = 1 if entry_used_internal($text, $name, $type, $rest, \%sym);
					}
					else {
						$hit = 1 if entry_used_external($text, $group->{ident}, $name, $type, $rest, \%sym);
					}
					last if $hit;
				}
				last if $hit;
			}
		}
		push @hits, $file if $hit;
	}
	return @hits;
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
		# services/ (the net-service asm j-core embeds via include_str!) is
		# observed by j-core and everything that links it.
		if ($path =~ m{^services/}) {
			my $core = $by_dir{'kernel/crates/j-core'};
			if (defined $core) {
				$whole{$core} = 1;
				$note->($core, $path);
				for my $dep (dependents($core)) {
					$whole{$dep} = 1;
					$note->($dep, "$path (depends on $core)");
				}
			}
			else {
				push @ignored, $path;
			}
			next;
		}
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
		if ($kernel_root && $path =~ m{^kernel/Cargo\.(?:toml|lock)$}) {
			for my $name (sort keys %pkgs) {
				next unless $pkgs{$name}{dir} =~ m{^kernel/};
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
		elsif ($path =~ m{^kernel/crates/([^/]+)/}) {
			$pkg_dir = "kernel/crates/$1";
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
				my @hit = dependent_hits($dep, $pkg_name, $dep_ident, $value, \@symbols);
				# jawn-ui's `Host` is the shared host surface; a change to it
				# reaches almost every jawn-web file through `use jawn_ui::{...}`
				# without the `jawn_ui::` path, so the narrowed selection is
				# the whole crate there. Same for anything matching this much,
				# but a two-file crate narrows to its one naming module first.
				my $dep_total = scalar package_files($pkgs{$dep});
				if ($dep_total > 2 && @hit > 0 && @hit >= $dep_total / 2) {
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
	my $whole = $whole{$name} || 0;
	# Each package builds from its own workspace manifest: engine/Cargo.toml
	# for the engine crates, kernel/Cargo.toml for the J kernel and VPN crates.
	my $pkg_manifest = $pkgs{$name}{dir} =~ m{^kernel/} ? $kernel_manifest : $manifest;
	# One unfiltered run is cheaper than many filtered ones, but each filtered
	# run is only a test-binary start once the crate is warm, and a whole-crate
	# run also pulls in every integration test. Six or more units in one crate
	# collapse into one whole-crate run.
	$whole = 1 if $whole || @f + @t >= 6;
	next unless $whole || @f || @t;
	if ($whole) {
		push @units, { package => $name, manifest => $pkg_manifest, args => [], why => $why{$name} || [], unit => 'whole crate' };
		next;
	}
	for my $target (@t) {
		push @units, { package => $name, manifest => $pkg_manifest, args => ['--test', $target], why => $why{$name} || [], unit => "--test $target" };
	}
	for my $module (@f) {
		push @units, { package => $name, manifest => $pkg_manifest, args => ['--lib', $module], why => $why{$name} || [], unit => "--lib $module" };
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

sub shared_target_dir_for {
	my ($workspace) = @_;
	my $base = $ENV{'JAWNOS_CARGO_TARGET_CACHE'};
	if (!defined $base || !length $base) {
		my $cache = $ENV{'XDG_CACHE_HOME'};
		$cache = (($ENV{'HOME'} || '/tmp') . '/.cache') unless defined $cache && length $cache;
		$base = "$cache/jawnos-cargo";
	}
	my $dir = "$base/$workspace";
	my $ok = eval { make_path($dir); -d $dir && -w $dir };
	return $ok ? $dir : tempdir(CLEANUP => 1);
}

sub shared_target_dir {
	return shared_target_dir_for('engine');
}

sub shared_kernel_target_dir {
	return shared_target_dir_for('kernel');
}

sub cargo_cmd {
	my $unit = shift;
	return ($cargo, 'test', '--offline', '--manifest-path', $unit->{manifest} || $manifest, '-p', $unit->{package}, @{ $unit->{args} });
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

local $ENV{'CARGO_BUILD_JOBS'} = $cargo_jobs;
local $ENV{'RUST_TEST_THREADS'} = $cargo_jobs if !defined $ENV{'RUST_TEST_THREADS'};
my $caller_target = $ENV{'CARGO_TARGET_DIR'};

my $failed = 0;
for my $i (0 .. $#units) {
	my $unit = $units[$i];
	# The engine and the J kernel workspace each keep their own shared cargo
	# target cache so the two workspaces do not serialize on one lock.
	local $ENV{'CARGO_TARGET_DIR'} = ( defined $caller_target && length $caller_target )
		? $caller_target
		: ( ( $unit->{manifest} // $manifest ) eq $kernel_manifest
			? shared_kernel_target_dir() : shared_target_dir() );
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

A change outside engine/ and kernel/ selects nothing. Inside engine/ or the
J kernel workspace (kernel/, members kernel/crates/*: j-vpn, j-dns, j-vpn-l3,
j-core and the kernel crates), a changed test file runs that integration test
(--test NAME), a changed src module runs that module's unit tests
(--lib module::path), and a manifest, library root, binary, example, helper or
deleted file runs the whole crate; reverse path dependencies run whole too.
Three or more units in one crate collapse into one whole-crate run. The audio
engine is jawn-audio (engine/src, engine/tests) with jawn-synth and jawn-drums;
the video engine is jawn-video; a kernel workspace manifest change runs every
kernel crate, and a services/ change (the net-service asm j-core embeds) runs
j-core and its dependents.
USAGE
}

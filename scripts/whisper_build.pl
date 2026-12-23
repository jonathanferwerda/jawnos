#!/usr/bin/perl
# whisper_build.pl - build whisper.cpp with ggml's Vulkan backend for an
# Intel/AMD iGPU on Linux, beside (never over) the CPU build.
#
#   perl scripts/whisper_build.pl [--jobs N] [--source DIR] [--build-dir DIR]
#   perl scripts/whisper_build.pl --if-stale
#   perl scripts/whisper_build.pl --bench /path/to/episode.mkv [--threads N] [--model PATH]
#
# The source is $ENV{JAWNOS_WHISPER_SRC} when set, else ~/whisper.cpp. The build
# goes to <source>/build-vulkan by default; the CPU tree under <source>/build is
# never configured, cleaned, or written. A marker at
# ~/.local/share/jawnos/whisper/whisper-vulkan.json records the binary, the
# Vulkan device and the source commit, so the runtime can prefer it. The
# explicit override remains $ENV{JAWNOS_WHISPER_CLI}.
#
# The build is nice'd and capped at four jobs because a subtitle job may be
# running on the same box. It stops instead of guessing when the source has no
# GGML_VULKAN CMake option, when a dependency is missing, or when the compile
# fails (the error tail is printed and the CPU build is left untouched).
#
# The marker shape is { path, device, gpu, built_at, commit }:
#   path      absolute path to the built whisper-cli
#   device    deviceName from `vulkaninfo --summary`
#   gpu       lowercase vendorID:deviceID, e.g. 8086:46a8
#   built_at  UTC ISO-8601 timestamp
#   commit    source short commit, or the CMake version when it is not a git tree
#
# --if-stale answers `fresh: BIN` (exit 0) when the marker's commit still
# matches the source, the built binary exists and the build script and source
# files are not newer than it. A pull and the git watcher call it so a moved
# whisper.cpp checkout or a changed build script rebuilds the Vulkan binary.
#
# After a successful --bench the marker records the result twice: `bench` is the
# latest run, and `benches` maps the model's file name to its own run
# { model, threads, cpu_seconds, vulkan_seconds, ratio, faster }. A later build
# of the same commit keeps the map, so measuring base and small leaves both
# answers. The runtime prefers the Vulkan binary only where `faster` is vulkan
# for the model it is about to load; $ENV{JAWNOS_WHISPER_CLI} still wins.
#
# See docs/whisper-vulkan.md for the laptop run, selection, fallback, iGPU and
# measurement notes.
use strict;
use warnings;

use Cwd qw(abs_path);
use File::Basename qw(basename dirname);
use File::Find ();
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir tempfile);
use Getopt::Long qw(GetOptionsFromArray);
use IO::Handle ();
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Time::HiRes qw(time);

STDOUT->autoflush(1);
STDERR->autoflush(1);

my $PROG         = 'whisper-vulkan';
my $MAX_JOBS        = 4;
my $DEFAULT_JOBS    = 4;
my $MAX_THREADS     = 4;
my $DEFAULT_THREADS = 4;
my $MARKER          = 'whisper-vulkan.json';
my @ARCH_PACKAGES = qw(
	vulkan-headers spirv-headers shaderc glslc vulkan-icd-loader vulkan-intel vulkan-tools
);

sub usage_text {
	return <<"USAGE";
usage: perl scripts/whisper_build.pl [--jobs N] [--source DIR] [--build-dir DIR]
       perl scripts/whisper_build.pl --if-stale
       perl scripts/whisper_build.pl --bench FILE [--threads N] [--model PATH]

Build whisper.cpp with the Vulkan (iGPU) backend into a separate directory.

  --jobs N        compile parallelism; default $DEFAULT_JOBS, capped at $MAX_JOBS
  --source DIR    whisper.cpp checkout; default \$JAWNOS_WHISPER_SRC or ~/whisper.cpp
  --build-dir DIR build directory; default <source>/build-vulkan, never build/
  --if-stale      build only when the source, marker or build script moved
  --bench FILE    build, then time the CPU and Vulkan binaries on 60 s of audio
  --threads N     benchmark threads; default $DEFAULT_THREADS, capped at $MAX_THREADS
  --model PATH    benchmark model; default a discovered ggml-base.bin
  --help          this text

The CPU build under <source>/build is never touched. A missing dependency
(including spirv-headers), a source without GGML_VULKAN, or a failed compile is
reported and exits non-zero.
USAGE
}

# --- options -----------------------------------------------------------------

sub parse_args {
	my (@argv) = @_;
	my %opt = (
		jobs           => $DEFAULT_JOBS,
		jobs_requested => $DEFAULT_JOBS,
		threads        => $DEFAULT_THREADS,
		source         => undef,
		build_dir      => undef,
		bench          => undef,
		model          => undef,
		if_stale       => 0,
		help           => 0,
	);

	my @args = @argv;
	my $ok = eval {
		GetOptionsFromArray(
			\@args, \%opt,
			'jobs|j=i'     => \$opt{jobs},
			'threads|t=i'  => \$opt{threads},
			'source|s=s'   => \$opt{source},
			'build-dir|b=s' => \$opt{build_dir},
			'bench=s'      => \$opt{bench},
			'model|m=s'    => \$opt{model},
			'if-stale'     => \$opt{if_stale},
			'help|h'       => \$opt{help},
		);
	};
	return (undef, 'bad options') unless $ok;
	return (undef, 'unexpected arguments: ' . join(' ', @args)) if @args;
	return (\%opt, '') if $opt{help};

	$opt{jobs_requested} = $opt{jobs};
	unless (defined $opt{jobs} && $opt{jobs} =~ /\A\d+\z/ && $opt{jobs} >= 1) {
		return (undef, '--jobs wants a positive integer');
	}
	if ($opt{jobs} > $MAX_JOBS) {
		$opt{jobs}        = $MAX_JOBS;
		$opt{jobs_capped} = 1;
	}

	unless (defined $opt{threads} && $opt{threads} =~ /\A\d+\z/ && $opt{threads} >= 1) {
		return (undef, '--threads wants a positive integer');
	}
	if ($opt{threads} > $MAX_THREADS) {
		$opt{threads}        = $MAX_THREADS;
		$opt{threads_capped} = 1;
	}
	return (\%opt, '');
}

# --- paths -------------------------------------------------------------------

sub home_dir {
	return $ENV{HOME} if defined $ENV{HOME} && length $ENV{HOME};
	my $home = (getpwuid($<))[7];
	return defined $home && length $home ? $home : '.';
}

sub expand_tilde {
	my ($path) = @_;
	return $path unless defined $path;
	return home_dir() if $path eq '~';
	return File::Spec->catdir(home_dir(), $1) if $path =~ m{\A~/(.*)\z}s;
	return $path;
}

sub normalize_path {
	my ($path) = @_;
	$path = File::Spec->rel2abs($path);
	my $resolved = eval { abs_path($path) };
	return $resolved if defined $resolved && length $resolved;
	return File::Spec->canonpath($path);
}

sub path_within {
	my ($child, $parent) = @_;
	my $c = normalize_path($child);
	my $p = normalize_path($parent);
	return 1 if $c eq $p;
	return index($c, "$p/") == 0 ? 1 : 0;
}

sub default_source_root {
	my $env = $ENV{'JAWNOS_WHISPER_SRC'};
	return $env if defined $env && length $env;
	return File::Spec->catdir(home_dir(), 'whisper.cpp');
}

sub resolve_source_root {
	my (%args) = @_;
	my $src = $args{source};
	$src = default_source_root() unless defined $src && length $src;
	$src = expand_tilde($src);
	return (undef, "source root $src does not exist") unless -d $src;
	unless (-f File::Spec->catfile($src, 'CMakeLists.txt')) {
		return (undef, "source root $src has no CMakeLists.txt; it is not a whisper.cpp checkout");
	}
	return (abs_path($src), '');
}

sub resolve_build_dir {
	my (%args) = @_;
	my $src = $args{source};
	return (undef, 'no source root') unless defined $src && length $src;
	my $build = $args{build_dir};
	$build = File::Spec->catdir($src, 'build-vulkan')
		unless defined $build && length $build;
	$build = expand_tilde($build);
	$build = normalize_path($build);

	my $src_abs   = normalize_path($src);
	my $cpu_build = normalize_path(File::Spec->catdir($src_abs, 'build'));

	if (path_within($build, $cpu_build)) {
		return (undef, "refusing to build into $build: it is inside the CPU build directory; "
			. "use " . File::Spec->catdir($src_abs, 'build-vulkan'));
	}
	if (basename($build) eq 'build') {
		return (undef, "refusing to build into $build: that is the CPU build directory; "
			. "use " . File::Spec->catdir($src_abs, 'build-vulkan'));
	}
	if (normalize_path($build) eq $src_abs) {
		return (undef, "refusing to build into the source root $build");
	}
	return ($build, '');
}

sub marker_path {
	my (%args) = @_;
	my $home = defined $args{home} && length $args{home} ? $args{home} : home_dir();
	return File::Spec->catfile($home, '.local', 'share', 'jawnos', 'whisper', $MARKER);
}

# --- source facts ------------------------------------------------------------

sub cmake_file_defines_vulkan {
	my ($file) = @_;
	return 0 unless -f $file;
	open(my $fh, '<', $file) or return 0;
	my $text = do { local $/; <$fh> };
	close $fh;
	return 0 unless defined $text;
	# An option, not a comment: "option(GGML_VULKAN ...)" or the set() form.
	return $text =~ /^\s*(?:option|set|ggml_option)\s*\(\s*GGML_VULKAN\b/mi ? 1 : 0;
}

sub source_has_vulkan {
	my ($src) = @_;
	for my $file (
		File::Spec->catfile($src, 'CMakeLists.txt'),
		File::Spec->catfile($src, 'ggml', 'CMakeLists.txt'),
		File::Spec->catfile($src, 'ggml', 'src', 'CMakeLists.txt'),
	) {
		return 1 if cmake_file_defines_vulkan($file);
	}

	# A future whisper.cpp may move the option. Search the CMakeLists files,
	# pruning the CPU/build trees and the model directory, and stop at the first.
	my $found = 0;
	File::Find::find(
		{
			no_chdir => 1,
			preprocess => sub {
				return grep {
					$_ eq '.' || $_ eq '..'
						|| ($_ ne '.git' && $_ !~ /\Abuild/ && $_ ne 'models')
				} @_;
			},
			wanted => sub {
				return if $found;
				return unless -f $_ && $_ =~ /CMakeLists\.txt\z/;
				$found = 1 if cmake_file_defines_vulkan($_);
			},
		},
		$src
	);
	return $found;
}

sub source_commit {
	my ($src) = @_;
	my $git = File::Spec->catdir($src, '.git');
	return '' unless -e $git;
	my ($status, $out) = run_quiet('git', '-C', $src, 'rev-parse', '--short', 'HEAD');
	return '' unless $status == 0 && defined $out;
	$out =~ s/\s+\z//;
	return $out;
}

sub source_version {
	my ($src) = @_;
	for my $file (
		File::Spec->catfile($src, 'CMakeLists.txt'),
		File::Spec->catfile($src, 'ggml', 'CMakeLists.txt'),
	) {
		next unless -f $file;
		open(my $fh, '<', $file) or next;
		my $text = do { local $/; <$fh> };
		close $fh;
		next unless defined $text;
		if ($text =~ /project\s*\(\s*["']?whisper(?:\.cpp)?["']?\s+VERSION\s+([0-9]+(?:\.[0-9]+)*)/i) {
			return $1;
		}
	}
	return '';
}

sub source_revision {
	my ($src) = @_;
	my $commit = source_commit($src);
	return $commit if length $commit;
	my $version = source_version($src);
	return $version if length $version;
	return 'unknown';
}

sub source_label {
	my ($src) = @_;
	my @parts = grep { length } (source_commit($src), source_version($src));
	return @parts ? join(' ', @parts) : 'unknown version';
}

# The newest file that can change the Vulkan binary. The CPU build, the Vulkan
# build directory, models and git metadata are not sources.
sub source_newest_mtime {
	my ($src, $build) = @_;
	my $newest = 0;
	my $build_norm = defined $build && length $build ? normalize_path($build) : '';
	File::Find::find(
		{
			no_chdir => 1,
			preprocess => sub {
				my @keep;
				for my $name (@_) {
					next if $name eq '.' || $name eq '..';
					next if $name eq '.git' || $name eq 'models' || $name =~ /\Abuild(?:-|\z)/;
					my $path = normalize_path(
						File::Spec->catfile($File::Find::dir, $name));
					next if $build_norm ne '' && path_within($path, $build_norm);
					push @keep, $name;
				}
				return @keep;
			},
			wanted => sub {
				return unless -f $_;
				my $mtime = (stat($_))[9];
				$newest = $mtime if defined $mtime && $mtime > $newest;
			},
		},
		$src
	);
	return $newest;
}

# --- dependencies and the device --------------------------------------------

sub find_in_path {
	my ($names, $path) = @_;
	$path = $ENV{PATH} unless defined $path;
	for my $name (@$names) {
		if ($name =~ m{/}) {
			return $name if -x $name;
			next;
		}
		next unless defined $path && length $path;
		for my $dir (split /:/, $path) {
			next unless defined $dir && length $dir;
			my $candidate = File::Spec->catfile($dir, $name);
			return $candidate if -x $candidate;
		}
	}
	return undef;
}

sub find_vulkan_header {
	my (%opt) = @_;
	my $path = defined $opt{path} ? $opt{path} : $ENV{PATH};
	my $sdk  = defined $opt{vulkan_sdk} ? $opt{vulkan_sdk} : $ENV{VULKAN_SDK};
	if (defined $sdk && length $sdk) {
		my $header = File::Spec->catfile($sdk, 'include', 'vulkan', 'vulkan.h');
		return -f $header ? $header : undef;
	}
	for my $dir ('/usr/include', '/usr/local/include', '/opt/vulkan/include') {
		my $header = File::Spec->catfile($dir, 'vulkan', 'vulkan.h');
		return $header if -f $header;
	}
	my $pkg = find_in_path(['pkg-config'], $path);
	if ($pkg) {
		my ($status, $out) = run_quiet($pkg, '--variable=includedir', 'vulkan');
		if ($status == 0 && defined $out && $out =~ /\S/) {
			$out =~ s/\s+\z//;
			my $header = File::Spec->catfile($out, 'vulkan', 'vulkan.h');
			return $header if -f $header;
		}
	}
	return undef;
}

# SPIRV-Headers ships /usr/include/spirv/unified1/spirv.h and the
# SPIRV-HeadersConfig.cmake that ggml's Vulkan build asks for. Like the Vulkan
# header check, an explicit VULKAN_SDK narrows the search to that tree.
sub find_spirv_header {
	my (%opt) = @_;
	my $sdk = defined $opt{vulkan_sdk} ? $opt{vulkan_sdk} : $ENV{VULKAN_SDK};
	if (defined $sdk && length $sdk) {
		my $header = File::Spec->catfile($sdk, 'include', 'spirv', 'unified1', 'spirv.h');
		return $header if -f $header;
		for my $cfg (
			File::Spec->catfile($sdk, 'lib', 'cmake', 'SPIRV-Headers', 'SPIRV-HeadersConfig.cmake'),
			File::Spec->catfile($sdk, 'share', 'cmake', 'SPIRV-Headers', 'SPIRV-HeadersConfig.cmake'),
		) {
			return $cfg if -f $cfg;
		}
		return undef;
	}
	for my $dir ('/usr/include', '/usr/local/include', '/opt/vulkan/include') {
		my $header = File::Spec->catfile($dir, 'spirv', 'unified1', 'spirv.h');
		return $header if -f $header;
	}
	for my $root ('/usr', '/usr/local', '/opt/vulkan') {
		for my $cfg (
			File::Spec->catfile($root, 'lib', 'cmake', 'SPIRV-Headers', 'SPIRV-HeadersConfig.cmake'),
			File::Spec->catfile($root, 'share', 'cmake', 'SPIRV-Headers', 'SPIRV-HeadersConfig.cmake'),
		) {
			return $cfg if -f $cfg;
		}
	}
	return undef;
}

sub parse_vulkaninfo_summary {
	my ($text) = @_;
	my @devices;
	my $current;
	for my $line (split /\r?\n/, defined $text ? $text : '') {
		if ($line =~ /^\s*GPU(\d+)\s*:\s*$/) {
			push @devices, $current if $current;
			$current = { index => 0 + $1 };
			next;
		}
		if (!$current && $line =~ /^\s*deviceName\s*=\s*(.+?)\s*$/) {
			$current = { index => 0 };
		}
		next unless $current;
		if ($line =~ /^\s*(apiVersion|driverVersion|vendorID|deviceID|deviceType|deviceName|driverID|driverName|driverInfo|conformanceVersion)\s*=\s*(.*?)\s*$/) {
			$current->{$1} = $2;
		}
	}
	push @devices, $current if $current;
	return \@devices;
}

sub pick_vulkan_device {
	my ($devices) = @_;
	return undef unless $devices && @$devices;
	for my $want (qw(INTEGRATED_GPU DISCRETE_GPU)) {
		for my $device (@$devices) {
			my $type = $device->{deviceType} // '';
			return $device if $type =~ /\Q$want\E/;
		}
	}
	for my $device (@$devices) {
		my $type = $device->{deviceType} // '';
		next if $type =~ /CPU|OTHER/;
		return $device;
	}
	return undef;
}

sub vulkan_gpu_id {
	my ($device) = @_;
	return '' unless $device;
	my $vendor = $device->{vendorID} // '';
	my $id     = $device->{deviceID} // '';
	$vendor =~ s/\A0x//i;
	$id     =~ s/\A0x//i;
	return '' unless length $vendor || length $id;
	return lc($vendor) . ':' . lc($id);
}

sub describe_device {
	my ($device) = @_;
	return 'unknown device' unless $device;
	my $name = $device->{deviceName};
	$name = 'unknown device' unless defined $name && length $name;
	my @bits;
	my $type = $device->{deviceType} // '';
	push @bits, 'integrated' if $type =~ /INTEGRATED/;
	push @bits, 'discrete'   if $type =~ /DISCRETE/;
	my $id = vulkan_gpu_id($device);
	push @bits, $id if length $id;
	push @bits, $device->{driverInfo}
		if defined $device->{driverInfo} && length $device->{driverInfo};
	return @bits ? "$name [" . join(', ', @bits) . ']' : $name;
}

sub detect_vulkan_device {
	my ($vulkaninfo) = @_;
	return (undef, 'vulkaninfo is not installed') unless defined $vulkaninfo && length $vulkaninfo;
	my ($status, $out, $err) = run_quiet($vulkaninfo, '--summary');
	return (undef, "vulkaninfo --summary exited $status: " . tail_text($err, 3))
		if $status != 0;
	my $devices = parse_vulkaninfo_summary($out);
	return (undef, 'vulkaninfo --summary reported no GPU') unless @$devices;
	my $device = pick_vulkan_device($devices);
	return (undef, 'vulkaninfo --summary reported no usable GPU (only CPU/software devices)')
		unless $device;
	return ($device, '');
}

sub missing_dependency_report {
	my ($missing) = @_;
	return '' unless $missing && @$missing;
	return 'missing dependencies: ' . join(', ', @$missing)
		. '; install: sudo pacman -S --needed ' . join(' ', @ARCH_PACKAGES);
}

sub inspect_dependencies {
	my (%opt) = @_;
	my $path = defined $opt{path} ? $opt{path} : $ENV{PATH};
	my $find = sub { return find_in_path([@_], $path) };

	my $cmake      = $find->('cmake');
	my $cc         = $find->(qw(cc gcc clang));
	my $cxx        = $find->(qw(c++ g++ clang++));
	my $glslc      = $find->('glslc');
	my $pkg_config = $find->('pkg-config');
	my $shaderc    = 0;
	if (!$glslc && $pkg_config) {
		my ($status) = run_quiet($pkg_config, '--exists', 'shaderc');
		$shaderc = 1 if $status == 0;
	}
	my $header     = find_vulkan_header(%opt);
	my $spirv      = find_spirv_header(%opt);
	my $vulkaninfo = $find->('vulkaninfo');

	my @missing;
	push @missing, 'cmake' unless $cmake;
	push @missing, 'a C compiler (cc/gcc/clang)' unless $cc;
	push @missing, 'a C++ compiler (c++/g++/clang++)' unless $cxx;
	push @missing, 'glslc or shaderc (glslc/shaderc)' unless $glslc || $shaderc;
	push @missing, 'Vulkan headers (vulkan-headers)' unless $header;
	push @missing, 'SPIR-V headers (spirv-headers)' unless $spirv;
	push @missing, 'vulkaninfo (vulkan-tools)' unless $vulkaninfo;

	my $device;
	if ($vulkaninfo) {
		my ($found, $why) = detect_vulkan_device($vulkaninfo);
		if ($found) {
			$device = $found;
		}
		else {
			push @missing, 'a Vulkan device (' . ($why || 'none') . ')';
		}
	}

	return {
		cmake       => $cmake,
		cc          => $cc,
		cxx         => $cxx,
		glslc       => $glslc,
		pkg_config  => $pkg_config,
		shaderc     => $shaderc,
		header      => $header,
		spirv       => $spirv,
		vulkaninfo  => $vulkaninfo,
		device      => $device,
		missing     => \@missing,
	};
}

# --- child processes ---------------------------------------------------------

sub child_status {
	my ($status) = @_;
	return 128 + ($status & 127) if $status & 127;
	return $status >> 8;
}

sub run_quiet {
	my (@cmd) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, @cmd) };
	unless ($pid) {
		my $why = $@ || $!;
		return (127, '', "could not run @cmd: $why");
	}
	close $in;
	my $select = IO::Select->new($out, $err);
	my ($stdout, $stderr) = ('', '');
	while ($select->count) {
		my @ready = $select->can_read();
		for my $handle (@ready) {
			my $read = sysread($handle, my $chunk, 65536);
			if (!defined $read || $read == 0) {
				$select->remove($handle);
				next;
			}
			if (fileno($handle) == fileno($out)) {
				$stdout .= $chunk;
			}
			else {
				$stderr .= $chunk;
			}
		}
	}
	close $out;
	close $err;
	waitpid($pid, 0);
	return (child_status($?), $stdout, $stderr);
}

sub run_streaming {
	my (%opt) = @_;
	my $cmd  = $opt{cmd};
	my $keep = $opt{tail} || 40;
	my $err  = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, @$cmd) };
	unless ($pid) {
		my $why = $@ || $!;
		return (127, ["could not run @$cmd: $why"]);
	}
	close $in;
	my $select = IO::Select->new($out, $err);
	my @tail;
	my %buffer = (out => '', err => '');
	while ($select->count) {
		my @ready = $select->can_read();
		for my $handle (@ready) {
			my $read = sysread($handle, my $chunk, 65536);
			if (!defined $read || $read == 0) {
				$select->remove($handle);
				next;
			}
			my $which = fileno($handle) == fileno($out) ? 'out' : 'err';
			if ($which eq 'out') {
				print STDOUT $chunk;
			}
			else {
				print STDERR $chunk;
			}
			$buffer{$which} .= $chunk;
			while ($buffer{$which} =~ s/\A(.*?)\r?\n//) {
				push @tail, $1;
				shift @tail while @tail > $keep;
			}
		}
	}
	for my $which (qw(out err)) {
		if (length $buffer{$which}) {
			push @tail, $buffer{$which};
			shift @tail while @tail > $keep;
		}
	}
	close $out;
	close $err;
	waitpid($pid, 0);
	return (child_status($?), \@tail);
}

sub tail_text {
	my ($text, $lines) = @_;
	$lines = 4 unless defined $lines && $lines > 0;
	return '' unless defined $text && length $text;
	my @lines = split /\r?\n/, $text;
	@lines = @lines[-$lines .. -1] if @lines > $lines;
	return join("\n", @lines);
}

sub print_tail {
	my ($tail) = @_;
	return unless $tail && @$tail;
	print STDERR "$PROG: last build output:\n";
	print STDERR "  $_\n" for @$tail;
}

# --- marker ------------------------------------------------------------------

sub iso8601_utc {
	my ($epoch) = @_;
	my @t = gmtime($epoch);
	return sprintf(
		'%04d-%02d-%02dT%02d:%02d:%02dZ',
		$t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]
	);
}

sub marker_payload {
	my (%args) = @_;
	return {
		path     => defined $args{path}     ? $args{path}     : '',
		device   => defined $args{device}   ? $args{device}   : '',
		gpu      => defined $args{gpu}      ? $args{gpu}      : '',
		built_at => defined $args{built_at} ? $args{built_at} : iso8601_utc(time),
		commit   => defined $args{commit}   ? $args{commit}   : '',
	};
}

sub write_marker {
	my ($payload, $path) = @_;
	my $dir = dirname($path);
	unless (-d $dir) {
		eval { make_path($dir); 1 } or return (0, "could not create $dir: $@");
	}
	my ( $fh, $tmp ) = eval {
		tempfile('.whisper-vulkan-XXXXXX', DIR => $dir, UNLINK => 0);
	};
	unless ($fh) {
		my $why = $@ || $!;
		return (0, "could not create a temporary file in $dir: $why");
	}
	my $json = eval { JSON::PP->new->canonical->pretty->encode($payload) };
	unless (defined $json) {
		my $why = $@;
		close $fh;
		unlink $tmp;
		return (0, "could not encode the marker: $why");
	}
	print {$fh} $json, "\n";
	unless (close $fh) {
		my $why = $!;
		unlink $tmp;
		return (0, "could not write $tmp: $why");
	}
	chmod 0644, $tmp;
	unless (rename($tmp, $path)) {
		my $why = $!;
		unlink $tmp;
		return (0, "could not replace $path: $why");
	}
	return (1, '');
}

# The map key is the model's file name: one installed file can be reached by
# different absolute paths.
sub bench_key {
	my ($model) = @_;
	return '' unless defined $model && !ref $model && length $model;
	my $key = $model;
	$key =~ s{.*/}{};
	return $key;
}

sub read_marker {
	my ($path) = @_;
	return undef unless defined $path && length $path && -e $path;
	open(my $fh, '<', $path) or return undef;
	local $/;
	my $body = <$fh> // '';
	close $fh;
	my $info = eval { JSON::PP->new->decode($body) };
	return ref $info eq 'HASH' ? $info : undef;
}

sub record_bench {
	my ($payload, $bench) = @_;
	return unless ref $payload eq 'HASH' && ref $bench eq 'HASH';
	my $key = bench_key($bench->{model});
	return unless length $key;
	$payload->{bench} = $bench;
	$payload->{benches}{$key} = $bench;
	return 1;
}

# Why a --if-stale run must rebuild, or '' when the built binary is current.
sub stale_reason {
	my (%args) = @_;
	my $src    = $args{src};
	my $build  = $args{build};
	my $marker = $args{marker};
	my $bin    = whisper_binary($build);
	return 'no built Vulkan binary at '
		. File::Spec->catfile($build, 'bin', 'whisper-cli')
		unless defined $bin;
	my $info = read_marker($marker);
	return "no marker at $marker" unless ref $info eq 'HASH';
	my $recorded_path = normalize_path($info->{path} // '');
	return "marker points at $recorded_path, not $bin"
		if $recorded_path ne normalize_path($bin);
	my $revision = source_revision($src);
	my $recorded = defined $info->{commit} ? $info->{commit} : '';
	return "source changed ($recorded -> $revision)" if $recorded ne $revision;
	my $bin_mtime = (stat($bin))[9] || 0;
	my $newest = source_newest_mtime($src, $build);
	return "source is newer than $bin" if $newest > $bin_mtime;
	my $script = abs_path(__FILE__) || __FILE__;
	my $script_mtime = (stat($script))[9] || 0;
	return "build script is newer than $bin" if $script_mtime > $bin_mtime;
	return '';
}

# A rebuild of the same source keeps what was measured; a different commit
# starts clean, because the binary changed. A marker from before the map
# existed carries one `bench`, which is folded into the map.
sub carry_benches {
	my ($payload, $old) = @_;
	return unless ref $payload eq 'HASH' && ref $old eq 'HASH';
	return unless ($old->{commit} // '') eq ($payload->{commit} // '');
	if (ref $old->{benches} eq 'HASH') {
		foreach my $key (keys %{ $old->{benches} }) {
			next unless defined $key && length $key && ref $old->{benches}{$key} eq 'HASH';
			$payload->{benches}{$key} = $old->{benches}{$key};
		}
	}
	elsif (ref $old->{bench} eq 'HASH') {
		record_bench($payload, $old->{bench});
	}
	return 1;
}

# --- build and verify --------------------------------------------------------

sub run_build {
	my ($src, $build, $jobs, $cmake) = @_;
	my @nice = find_in_path(['nice']) ? ('nice', '-n', '10') : ();

	my @configure = (
		@nice, $cmake, '-S', $src, '-B', $build,
		'-DGGML_VULKAN=ON',
		'-DWHISPER_BUILD_EXAMPLES=ON',
		'-DWHISPER_BUILD_SERVER=ON',
		'-DWHISPER_BUILD_TESTS=OFF',
		'-DCMAKE_BUILD_TYPE=Release',
	);
	print "$PROG: configure: @configure\n";
	my ($status, $tail) = run_streaming(cmd => \@configure, tail => 40);
	if ($status != 0) {
		print_tail($tail);
		return (0, "cmake configure failed (exit $status); the CPU build at "
			. File::Spec->catdir($src, 'build') . ' is untouched');
	}

	my @build = (@nice, $cmake, '--build', $build, '--config', 'Release', '--parallel', $jobs);
	print "$PROG: compile: @build\n";
	($status, $tail) = run_streaming(cmd => \@build, tail => 60);
	if ($status != 0) {
		print_tail($tail);
		return (0, "cmake build failed (exit $status); the CPU build at "
			. File::Spec->catdir($src, 'build') . ' is untouched');
	}
	return (1, '');
}

sub whisper_binary {
	my ($build) = @_;
	for my $candidate (
		File::Spec->catfile($build, 'bin', 'whisper-cli'),
		File::Spec->catfile($build, 'whisper-cli'),
	) {
		return $candidate if -x $candidate;
	}
	return undef;
}

sub binary_starts {
	my ($bin) = @_;
	my ($status, $out, $err) = run_quiet($bin, '--help');
	return (1, '') if $status == 0;
	my $text = tail_text(($out // '') . ($err // ''), 6);
	return (0, $text || "exit $status");
}

# --- benchmark ---------------------------------------------------------------

sub find_model {
	my (%args) = @_;
	my $explicit = $ENV{'JAWNOS_WHISPER_MODEL'};
	return $explicit if defined $explicit && length $explicit && -f $explicit;
	for my $dir (
		File::Spec->catdir($args{source}, 'models'),
		File::Spec->catdir(home_dir(), '.local', 'share', 'jawnos', 'whisper', 'models'),
		File::Spec->catdir(home_dir(), 'whisper.cpp', 'models'),
	) {
		for my $name (qw(ggml-base.bin base.bin)) {
			my $path = File::Spec->catfile($dir, $name);
			return $path if -f $path;
		}
	}
	return undef;
}

sub extract_wav {
	my ($ffmpeg, $input, $output) = @_;
	my @cmd = (
		$ffmpeg, '-nostdin', '-y', '-i', $input,
		'-t', '60', '-ac', '1', '-ar', '16000', '-c:a', 'pcm_s16le', $output,
	);
	my ($status, $out, $err) = run_quiet(@cmd);
	return (0, tail_text($err, 6) || "ffmpeg exit $status") if $status != 0;
	return (0, 'ffmpeg produced no sample') unless -s $output;
	return (1, '');
}

sub resolve_bench_model {
	my (%args) = @_;
	my $explicit = $args{model};
	if (defined $explicit && length $explicit) {
		my $path = normalize_path(expand_tilde($explicit));
		return ($path, '') if -f $path;
		return (undef, "--model $explicit does not exist; pass a ggml-*.bin file");
	}
	my $model = find_model(source => $args{source});
	return ($model, '') if $model;
	return (undef, 'no benchmark model found; pass --model /path/ggml-*.bin, put ggml-base.bin in '
		. File::Spec->catdir($args{source}, 'models') . ', or set JAWNOS_WHISPER_MODEL');
}

# The bench object records only what the run measured. `faster` names the
# backend with the lower measured wall time (a tie reads as cpu).
sub bench_payload {
	my (%args) = @_;
	my $cpu = $args{cpu_seconds};
	my $gpu = $args{vulkan_seconds};
	my $ratio = (defined $cpu && defined $gpu && $gpu > 0) ? $cpu / $gpu : undef;
	return {
		model          => defined $args{model} ? $args{model} : '',
		threads        => 0 + ($args{threads} // 0),
		cpu_seconds    => defined $cpu ? 0 + sprintf('%.2f', $cpu) : undef,
		vulkan_seconds => defined $gpu ? 0 + sprintf('%.2f', $gpu) : undef,
		ratio          => defined $ratio ? 0 + sprintf('%.2f', $ratio) : undef,
		faster         => (defined $cpu && defined $gpu)
			? ($gpu < $cpu ? 'vulkan' : 'cpu')
			: undef,
	};
}

sub bench_one {
	my ($bin, $model, $wav, $threads) = @_;
	my @cmd = ($bin, '-m', $model, '-f', $wav, '-t', $threads);
	my $start = time;
	my ($status, $out, $err) = run_quiet(@cmd);
	my $seconds = time - $start;
	return (undef, tail_text($err, 6) || "exit $status") if $status != 0;
	return ($seconds, '');
}

sub run_bench {
	my (%args) = @_;
	my ($src, $build, $media) = @args{qw(source build bench)};
	my $threads = $args{threads};
	$threads = $DEFAULT_THREADS
		unless defined $threads && $threads =~ /\A\d+\z/ && $threads >= 1;
	$threads = $MAX_THREADS if $threads > $MAX_THREADS;

	my $ffmpeg = find_in_path(['ffmpeg']);
	unless ($ffmpeg) {
		print STDERR "$PROG: --bench needs ffmpeg; install: sudo pacman -S --needed ffmpeg\n";
		return (3, undef);
	}
	my $cpu = File::Spec->catfile($src, 'build', 'bin', 'whisper-cli');
	unless (-x $cpu) {
		print STDERR "$PROG: --bench needs the CPU build at $cpu; build it first or omit --bench\n";
		return (3, undef);
	}
	my $vulkan = whisper_binary($build);
	unless ($vulkan) {
		print STDERR "$PROG: --bench needs " . File::Spec->catfile($build, 'bin', 'whisper-cli') . "\n";
		return (4, undef);
	}
	my ($model, $model_error) = resolve_bench_model(
		source => $src,
		model  => $args{model},
	);
	unless ($model) {
		print STDERR "$PROG: $model_error\n";
		return (3, undef);
	}

	my $tmp = tempdir('whisper-bench-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $wav = File::Spec->catfile($tmp, 'sample.wav');
	print "$PROG: bench: extracting 60 s of 16 kHz mono from $media\n";
	my ($ok, $why) = extract_wav($ffmpeg, $media, $wav);
	unless ($ok) {
		print STDERR "$PROG: ffmpeg could not make the sample: $why\n";
		return (3, undef);
	}

	print "$PROG: bench: model $model (threads $threads)\n";
	my ($cpu_seconds, $cpu_error) = bench_one($cpu, $model, $wav, $threads);
	unless (defined $cpu_seconds) {
		print STDERR "$PROG: CPU run failed: $cpu_error\n";
		return (4, undef);
	}
	my ($gpu_seconds, $gpu_error) = bench_one($vulkan, $model, $wav, $threads);
	unless (defined $gpu_seconds) {
		print STDERR "$PROG: Vulkan run failed: $gpu_error\n";
		return (4, undef);
	}

	printf "$PROG: measured wall time: CPU %.2f s, Vulkan %.2f s\n",
		$cpu_seconds, $gpu_seconds;
	if ($gpu_seconds > 0) {
		printf "$PROG: measured ratio (CPU / Vulkan): %.2fx\n",
			$cpu_seconds / $gpu_seconds;
	}
	return (0, bench_payload(
		model          => $model,
		threads        => $threads,
		cpu_seconds    => $cpu_seconds,
		vulkan_seconds => $gpu_seconds,
	));
}

# --- main --------------------------------------------------------------------

sub main {
	my (@argv) = @_;
	my ($opt, $error) = parse_args(@argv);
	unless ($opt) {
		print STDERR "$PROG: $error\n" . usage_text();
		return 2;
	}
	if ($opt->{help}) {
		print usage_text();
		return 0;
	}
	print "$PROG: --jobs capped at $MAX_JOBS (house rule)\n" if $opt->{jobs_capped};
	print "$PROG: --threads capped at $MAX_THREADS (house rule)\n" if $opt->{threads_capped};

	my ($src, $src_error) = resolve_source_root(source => $opt->{source});
	unless ($src) {
		print STDERR "$PROG: $src_error\n";
		return 3;
	}

	unless (source_has_vulkan($src)) {
		print STDERR "$PROG: source " . source_label($src)
			. " has no GGML_VULKAN CMake option; update whisper.cpp instead of guessing\n";
		return 3;
	}

	my ($build, $build_error) = resolve_build_dir(
		source    => $src,
		build_dir => $opt->{build_dir},
	);
	unless ($build) {
		print STDERR "$PROG: $build_error\n";
		return 2;
	}

	my $marker = marker_path();
	if ($opt->{if_stale} && !defined $opt->{bench}) {
		my $why = stale_reason(src => $src, build => $build, marker => $marker);
		unless (length $why) {
			my $current = whisper_binary($build);
			print "$PROG: fresh: $current\n";
			return 0;
		}
		print "$PROG: rebuilding: $why\n";
	}

	my $deps = inspect_dependencies();
	if (@{ $deps->{missing} }) {
		print STDERR "$PROG: " . missing_dependency_report($deps->{missing}) . "\n";
		return 3;
	}
	my $device = $deps->{device};
	print "$PROG: device: " . describe_device($device) . "\n";

	print "$PROG: building $src -> $build (jobs $opt->{jobs})\n";
	my ($built, $why) = run_build($src, $build, $opt->{jobs}, $deps->{cmake});
	unless ($built) {
		print STDERR "$PROG: $why\n";
		return 4;
	}

	my $bin = whisper_binary($build);
	unless ($bin) {
		print STDERR "$PROG: the build finished but " . File::Spec->catfile($build, 'bin', 'whisper-cli') . " is missing\n";
		return 4;
	}
	my ($started, $start_error) = binary_starts($bin);
	unless ($started) {
		print STDERR "$PROG: $bin exists but did not start: $start_error\n";
		return 4;
	}

	my $old     = read_marker($marker);
	my $payload = marker_payload(
		path     => $bin,
		device   => $device->{deviceName} // '',
		gpu      => vulkan_gpu_id($device),
		built_at => iso8601_utc(time),
		commit   => source_revision($src),
	);
	carry_benches($payload, $old);
	my ($wrote, $write_error) = write_marker($payload, $marker);
	unless ($wrote) {
		print STDERR "$PROG: $write_error\n";
		return 4;
	}

	print "$PROG: built: $bin\n";
	print "$PROG: marker: $marker\n";
	print "$PROG: select it with JAWNOS_WHISPER_CLI=$bin (or let the marker be read)\n";

	if (defined $opt->{bench}) {
		my ($status, $bench) = run_bench(
			source  => $src,
			build   => $build,
			bench   => $opt->{bench},
			threads => $opt->{threads},
			model   => $opt->{model},
		);
		if ($status == 0 && $bench) {
			record_bench($payload, $bench);
			my ($updated, $update_error) = write_marker($payload, $marker);
			unless ($updated) {
				print STDERR "$PROG: the bench ran, but the marker could not be updated: $update_error\n";
				return 4;
			}
			print "$PROG: marker: bench recorded in $marker\n";
		}
		return $status;
	}
	return 0;
}

# The test suite loads this file with JAWNOS_WHISPER_BUILD_LIB=1 to exercise the
# pure helpers without a GPU, a toolchain, or a build. It is not a user option.
return 1 if $ENV{'JAWNOS_WHISPER_BUILD_LIB'};

exit main(@ARGV);

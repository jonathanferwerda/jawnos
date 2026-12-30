#!/usr/bin/perl
package JawnOS::Platform::Toolchain;

# The dev toolchain agents need beyond the minimal PATH a service manager or
# an SSH-launched editor hands a child: cargo, java and the Android SDK/NDK,
# node, go, cmake and ninja, ~/.local/bin, and the user's local::lib
# (~/perl5). Pure core Perl (Exporter only) so scripts/agent_write_mcp.pl can
# require this file directly without booting the house, just like
# Domain/PrivacyFilter.pm.
#
# augment_env($env, home => $dir) edits an environment hash in place and
# returns it:
#   PATH      the existing dev toolchain directories are moved to the front
#             (deduplicated); no directory is added unless it exists.
#   PERL5LIB  ~/perl5/lib/perl5 and its arch/version subdirs come first.
#   JAVA_HOME, ANDROID_HOME, ANDROID_SDK_ROOT, ANDROID_NDK_HOME,
#             ANDROID_NDK_ROOT are filled in when absent (or stale) and a real
#             directory is found; an existing valid value is kept.
#
# A caller's own PATH tail is never dropped, and a command that was already on
# PATH stays on PATH - only the dev directories move ahead of it.
#
# dev_toolchain_dirs($env, home => $dir) returns the existing directories in
# the order augment_env prepends them.

use strict;
use warnings;

use Exporter 'import';
our @EXPORT_OK = qw(augment_env dev_toolchain_dirs);

sub _path_sep { return $^O eq 'MSWin32' ? ';' : ':' }

sub _dir { my ($d) = @_; return defined $d && length $d && -d $d }

sub _exe { my ($f) = @_; return defined $f && length $f && -f $f && -x $f }

sub _home {
	my ($env, $override) = @_;
	return $override if defined $override && !ref $override && length $override;
	my $home = $env->{'HOME'};
	$home = $env->{'USERPROFILE'} if !defined $home || !length $home;
	if (!defined $home || !length $home) {
		my $drive = $env->{'HOMEDRIVE'} || '';
		my $path  = $env->{'HOMEPATH'} || '';
		$home = $drive . $path if length $drive || length $path;
	}
	if (!defined $home || !length $home) {
		$home = eval { (getpwuid($<))[7] } || '';
	}
	return defined $home ? $home : '';
}

# Version directories sort numerically (36.0.0 > 35.0.0; 30.0.16248370 > 29.x),
# with the name itself as the tie-break so the order is stable.
sub _version_key {
	my ($name) = @_;
	my @n = ($name =~ /(\d+)/g);
	return join '.', map { sprintf '%09d', $_ } @n;
}

sub _newest_version_dir {
	my ($parent) = @_;
	return '' unless _dir($parent);
	opendir(my $dh, $parent) or return '';
	my @names = grep { $_ ne '.' && $_ ne '..' && -d "$parent/$_" } readdir $dh;
	closedir $dh;
	return '' unless @names;
	@names = sort { _version_key($b) cmp _version_key($a) || $b cmp $a } @names;
	return "$parent/$names[0]";
}

sub _jdk_home {
	my ($env, $home) = @_;
	my @candidates;
	my $given = $env->{'JAVA_HOME'};
	push @candidates, $given if defined $given && length $given;
	for my $parent (length $home ? ("$home/.local/opt", "$home/jdk") : ()) {
		next unless _dir($parent);
		opendir(my $dh, $parent) or next;
		my @names = grep { /^jdk/i && -d "$parent/$_" } readdir $dh;
		closedir $dh;
		@names = sort { _version_key($b) cmp _version_key($a) || $b cmp $a } @names;
		push @candidates, map { "$parent/$_" } @names;
	}
	push @candidates, '/usr/lib/jvm/java-21-openjdk-amd64', '/usr/lib/jvm/default-java';
	my %seen;
	for my $cand (@candidates) {
		next if $seen{$cand}++;
		return $cand if _dir($cand) && _exe("$cand/bin/java");
	}
	return '';
}

sub _sdk_root {
	my ($env, $home) = @_;
	my @candidates;
	for my $key (qw(ANDROID_SDK_ROOT ANDROID_HOME)) {
		my $v = $env->{$key};
		push @candidates, $v if defined $v && length $v;
	}
	push @candidates, "$home/android-sdk" if length $home;
	my %seen;
	for my $cand (@candidates) {
		next if $seen{$cand}++;
		return $cand if _dir($cand);
	}
	return '';
}

sub _ndk_root {
	my ($env, $sdk) = @_;
	for my $key (qw(ANDROID_NDK_HOME ANDROID_NDK_ROOT)) {
		my $v = $env->{$key};
		return $v if _dir($v);
	}
	return length $sdk ? _newest_version_dir("$sdk/ndk") : '';
}

sub _android_dirs {
	my ($sdk, $ndk) = @_;
	my @dirs;
	return @dirs unless length $sdk;
	my $cmdline = "$sdk/cmdline-tools/latest/bin";
	if (!_dir($cmdline)) {
		my $newest = _newest_version_dir("$sdk/cmdline-tools");
		$cmdline = length $newest ? "$newest/bin" : '';
	}
	push @dirs, $cmdline;
	push @dirs, "$sdk/platform-tools";
	my $bt = _newest_version_dir("$sdk/build-tools");
	push @dirs, $bt if length $bt;
	if (length $ndk) {
		my $prebuilt = "$ndk/toolchains/llvm/prebuilt";
		if (opendir(my $dh, $prebuilt)) {
			my @hosts = sort grep {
				$_ ne '.' && $_ ne '..' && -d "$prebuilt/$_/bin"
			} readdir $dh;
			closedir $dh;
			push @dirs, "$prebuilt/$hosts[0]/bin" if @hosts;
		}
	}
	return @dirs;
}

sub _resolve {
	my ($env, $override) = @_;
	my $home = _home($env, $override);
	my $jdk  = _jdk_home($env, $home);
	my $sdk  = _sdk_root($env, $home);
	my $ndk  = _ndk_root($env, $sdk);
	my @dirs;
	push @dirs, "$home/.local/bin", "$home/.local/opt/node/bin" if length $home;
	push @dirs, "$jdk/bin" if length $jdk;
	if (length $home) {
		push @dirs, "$home/.cargo/bin", "$home/.local/opt/go/bin",
			"$home/.local/opt/cmake/bin", "$home/.local/opt/ninja/bin";
	}
	push @dirs, _android_dirs($sdk, $ndk);
	if (length $home) {
		push @dirs, "$home/.platformio/penv/bin", "$home/perl5/bin";
	}
	push @dirs, '/usr/bin/vendor_perl';
	my %seen;
	return {
		home => $home,
		jdk  => $jdk,
		sdk  => $sdk,
		ndk  => $ndk,
		dirs => [ grep { _dir($_) && !$seen{$_}++ } @dirs ],
	};
}

sub dev_toolchain_dirs {
	my ($env, %opt) = @_;
	$env = \%ENV unless ref $env eq 'HASH';
	my $r = _resolve($env, $opt{'home'});
	return @{ $r->{'dirs'} };
}

sub augment_env {
	my ($env, %opt) = @_;
	$env = \%ENV unless ref $env eq 'HASH';
	my $r = _resolve($env, $opt{'home'});

	# JAVA_HOME / ANDROID_*: fill a missing or unusable value with the tree we
	# found; a valid caller value is left alone.
	if (length $r->{'jdk'} && !_dir($env->{'JAVA_HOME'})) {
		$env->{'JAVA_HOME'} = $r->{'jdk'};
	}
	if (length $r->{'sdk'}) {
		for my $key (qw(ANDROID_SDK_ROOT ANDROID_HOME)) {
			$env->{$key} = $r->{'sdk'} unless _dir($env->{$key});
		}
	}
	if (length $r->{'ndk'}) {
		for my $key (qw(ANDROID_NDK_HOME ANDROID_NDK_ROOT)) {
			$env->{$key} = $r->{'ndk'} unless _dir($env->{$key});
		}
	}

	# PATH: the dev toolchain dirs first, then the caller's PATH minus any
	# duplicate. A trailing slash on a caller entry is stripped before the
	# dedupe so ~/.local/bin/ and ~/.local/bin are one directory.
	my $sep = _path_sep();
	my @current = split /\Q$sep\E/,
		(defined $env->{'PATH'} ? $env->{'PATH'} : '/usr/local/bin:/usr/bin:/bin');
	my %seen;
	my @merged;
	for my $dir (@{ $r->{'dirs'} }, @current) {
		next unless defined $dir && length $dir;
		(my $norm = $dir) =~ s{[\\/]+$}{} unless $dir eq '/';
		next if $seen{$norm}++;
		push @merged, $norm;
	}
	$env->{'PATH'} = join $sep, @merged;

	# PERL5LIB: the local::lib ./jawn itself seeds. A GUI, a service unit or an
	# SSH-launched editor never sources the shell, so a child `perl scripts/...`
	# otherwise only sees the system @INC.
	if (length $r->{'home'}) {
		my $base = "$r->{'home'}/perl5/lib/perl5";
		if (_dir($base)) {
			my @libs = ($base);
			if (opendir(my $dh, $base)) {
				my @sub;
				for my $name (sort readdir $dh) {
					next if $name eq '.' || $name eq '..';
					my $dir = "$base/$name";
					push @sub, $dir if -d $dir
						&& ($name =~ /-(?:linux|darwin|MSWin32|cygwin)-/i
							|| $name =~ /^(?:MSWin32|darwin|x86_64|i[3-9]86|aarch64)\b/i
							|| $name =~ /^[0-9]+\.[0-9]+/);
				}
				closedir $dh;
				push @libs, @sub;
			}
			my %seen_lib;
			my @merged_lib;
			for my $dir (@libs,
				split /\Q$sep\E/,
				(defined $env->{'PERL5LIB'} ? $env->{'PERL5LIB'} : '')) {
				next unless defined $dir && length $dir;
				next if $seen_lib{$dir}++;
				push @merged_lib, $dir;
			}
			$env->{'PERL5LIB'} = join $sep, @merged_lib;
		}
	}
	return $env;
}

1;

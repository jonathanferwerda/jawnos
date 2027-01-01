package subs;

# Packages: the software a machine runs, seen and changed through one app.
#
# The app asks the machine what it is instead of assuming: a Debian or Ubuntu
# box answers apt + dpkg, an Arch box answers pacman (and yay or paru for the
# AUR), and other machines may answer flatpak, snap, pip3 or npm. A phone's
# prebuilt runtime answers none - it ships binaries but no package manager, and
# the app lists them read-only rather than pretending to install.
#
# Every command is an argv list. Nothing here is interpolated into a shell, a
# package name is checked against a closed pattern first, and every mutating
# run that needs root is one `sudo -n` command with a bounded timeout. A refused
# password prompt is reported, never waited on. One operation at a time is the
# lock file under the runtime directory, taken with O_EXCL. AUR helpers (yay,
# paru) and the per-user managers (flatpak, pip, npm) are never wrapped in sudo:
# they do their own privilege handling, and running them as root would be worse.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;
use utf8;

use File::Basename ();
use File::Spec ();
use Fcntl qw(O_CREAT O_EXCL O_WRONLY);

# A package operation may take 300 seconds (a kernel upgrade on a small machine
# can), and the panel only ever shows the tail of what it said.
our $packages_timeout_seconds = 300;
our $packages_output_lines    = 200;
our $packages_list_cap        = 2000;
our $packages_search_cap      = 100;
our $packages_lock_stale      = 1800;
our $packages_memory_cap      = 4_000_000;

# One package name, one search term. The pattern is deliberately narrow: a
# leading letter or digit, then letters, digits and the separators real package
# names use. A colon is an Arch repo/package split; a hyphen and a dot are
# ordinary; anything else (a space, a slash, a semicolon) is refused.
our $packages_name_pattern = qr/^[A-Za-z0-9][A-Za-z0-9+._:-]{0,80}$/;

# The usual homes, tried when PATH does not answer. The manager's PATH is not
# a login shell's, and a worker started by the master has the same problem the
# print seam fixed for CUPS.
my @PACKAGE_DIRS = qw(/usr/bin /usr/sbin /usr/local/bin /bin /sbin);

# ---- detection -------------------------------------------------------------

# A fixed tool name, looked up. The name is never caller text, and a shell is
# never built from it.
sub packages_tool {
	my ($name) = @_;
	return undef unless defined $name && $name =~ /^[A-Za-z0-9][A-Za-z0-9_.+-]*$/;
	my $path = eval {
		require JawnOS::Platform;
		JawnOS::Platform::tool_path($name);
	};
	return $path if defined $path && length $path;
	foreach my $dir (@PACKAGE_DIRS) {
		my $candidate = "$dir/$name";
		return $candidate if -f $candidate && -x $candidate;
	}
	return undef;
}

# What kind of machine this is. device_setter() has the same mobile test, but a
# domain module may be loaded before Say.pm, and a test must be able to say.
sub packages_runtime_kind {
	my ($opts) = @_;
	$opts ||= {};
	return $opts->{'runtime'} if defined $opts->{'runtime'} && length $opts->{'runtime'};
	return 'mobile' if -e '/system/bin/init' || $ENV{'ANDROID_ROOT'} || $ENV{'TERMUX_VERSION'};
	return 'mobile' if -d '/data/data/com.termux/files/usr';
	return 'computer';
}

# The fixed tool names the app looks for. The name is never caller text.
my @PACKAGE_TOOL_NAMES = qw(
	apt apt-get dpkg dpkg-query apt-cache pacman yay paru
	flatpak snap pip3 npm
);

# The label a backend carries on screen. The controller and the template use
# this instead of matching backend names themselves.
my %PACKAGE_BACKEND_LABEL = (
	apt     => 'Debian or Ubuntu packages',
	pacman  => 'Arch packages',
	aur     => 'AUR packages',
	flatpak => 'Flatpak apps',
	snap    => 'Snap packages',
	pip     => 'Python packages (pip)',
	npm     => 'Node packages (npm)',
);

sub packages_backend_label {
	my ($name) = @_;
	return defined $name && length $name ? ($PACKAGE_BACKEND_LABEL{$name} // $name) : '';
}

# Which managers exist and which one the app will use. apt wins when both answer
# because a Debian box whose user installed pacman for a chroot still has apt as
# its own manager; the other one is reported, never guessed at. Every backend is
# returned in preference order: the machine's own manager, the AUR helper, then
# the system and language managers that coexist with it.
sub packages_detect {
	my ($opts) = @_;
	$opts ||= {};
	my $tool = $opts->{'tool'} || \&packages_tool;
	my $runtime = &packages_runtime_kind($opts);

	my %path;
	foreach my $name (@PACKAGE_TOOL_NAMES) {
		my $found = $tool->($name);
		$path{$name} = $found if defined $found && length $found;
	}

	my @backends;
	my $aur = '';
	if ($runtime ne 'mobile') {
		if ($path{'apt-get'} && $path{'dpkg'}) {
			push @backends, { name => 'apt', kind => 'apt', tool => $path{'apt-get'}, tools => \%path, elevated => 1 };
		}
		if ($path{'pacman'}) {
			push @backends, { name => 'pacman', kind => 'pacman', tool => $path{'pacman'}, tools => \%path, elevated => 1 };
			# An AUR helper must run as the person, not under sudo: yay and paru
			# escalate for the package step themselves.
			$aur = $path{'yay'} ? 'yay' : ($path{'paru'} ? 'paru' : '');
			push @backends, { name => 'aur', kind => 'aur', tool => $path{$aur}, helper => $aur, tools => \%path, elevated => 0 }
				if length $aur;
		}
		push @backends, { name => 'flatpak', kind => 'flatpak', tool => $path{'flatpak'}, tools => \%path, elevated => 0 }
			if $path{'flatpak'};
		push @backends, { name => 'snap', kind => 'snap', tool => $path{'snap'}, tools => \%path, elevated => 1 }
			if $path{'snap'};
		push @backends, { name => 'pip', kind => 'pip', tool => $path{'pip3'}, tools => \%path, elevated => 0 }
			if $path{'pip3'};
		push @backends, { name => 'npm', kind => 'npm', tool => $path{'npm'}, tools => \%path, elevated => 0 }
			if $path{'npm'};
	}

	# A phone's runtime ships a bin/ prefix and no manager; saying 'runtime' is
	# the honest answer even when a busybox-looking binary happens to match.
	my $kind = $runtime eq 'mobile' ? 'runtime' : (@backends ? $backends[0]->{'kind'} : 'none');
	my $manager = @backends ? $backends[0]->{'name'} : '';

	return {
		ok       => 1,
		runtime  => $runtime,
		kind     => $kind,
		manager  => $manager,
		aur      => $aur,
		tools    => \%path,
		backends => \@backends,
	};
}

# The backend a request names, or the machine's first choice. A name that is
# not in the detected list is refused rather than silently mapped to the first.
sub packages_backend {
	my ($name, $opts) = @_;
	$opts ||= {};
	my $det = $opts->{'detect'} || &packages_detect($opts);
	my $list = $det->{'backends'} || [];
	return $list->[0] unless defined $name && length $name;
	foreach my $backend (@$list) {
		return $backend if $backend->{'name'} eq $name || $backend->{'kind'} eq $name;
	}
	return undef;
}

# The argv one backend runs for one action, before the timeout and sudo wrapper.
# Every list is literal: the package name or search term is the only caller text
# and it has already passed packages_validate_name. undef means the backend has
# no such action (snap, pip and npm keep no separate index to refresh).
sub packages_backend_argv {
	my ($backend, $action, $arg) = @_;
	return undef unless ref $backend eq 'HASH' && defined $action && length $action;
	my $name = $backend->{'name'} || '';
	my $tool = $backend->{'tool'} || '';
	my $tools = $backend->{'tools'} || {};
	return undef unless length $tool;

	if ($name eq 'apt') {
		my $query = $tools->{'dpkg-query'} || $tools->{'dpkg'} || '';
		return [ $query, '-W', '-f=${binary:Package}\t${Version}\t${Installed-Size}\n' ] if $action eq 'list';
		# One named package, in the same three fields the list uses, so the
		# caller can parse either answer with packages_parse_installed. The
		# caller has already validated $arg; it is still never a shell word.
		return [ $query, '-W', '-f=${binary:Package}\t${Version}\t${Installed-Size}\n', $arg ]
			if $action eq 'installed_version' && defined $arg && length $arg;
		if ($action eq 'outdated') {
			my $apt = $tools->{'apt'};
			return [ $apt, 'list', '--upgradable' ] if $apt;
			return [ $tool, '--just-print', 'upgrade' ];
		}
		return undef unless $tools->{'apt-cache'};
		return [ $tools->{'apt-cache'}, 'search', $arg ] if $action eq 'search';
		return [ $tool, 'install', '-y', $arg ] if $action eq 'install';
		return [ $tool, 'remove', '-y', $arg ] if $action eq 'remove';
		return [ $tool, 'purge', '-y', $arg ] if $action eq 'purge';
		return [ $tool, 'update' ] if $action eq 'update';
		return [ $tool, '-y', 'upgrade' ] if $action eq 'upgrade';
		return undef;
	}
	if ($name eq 'pacman' || $name eq 'aur') {
		return [ $tool, '-Qm' ] if $name eq 'aur' && $action eq 'list';
		return [ $tool, '-Q' ] if $action eq 'list';
		return [ $tool, '-Q', $arg ]
			if $name eq 'pacman' && $action eq 'installed_version' && defined $arg && length $arg;
		return [ $tool, $name eq 'aur' ? '-Qua' : '-Qu' ] if $action eq 'outdated';
		return [ $tool, '-Ss', $arg ] if $action eq 'search';
		return [ $tool, '-S', '--noconfirm', $arg ] if $action eq 'install';
		return [ $tool, '-R', '--noconfirm', $arg ] if $action eq 'remove';
		return [ $tool, '-Rns', '--noconfirm', $arg ] if $action eq 'purge';
		return [ $tool, '-Sy' ] if $action eq 'update';
		return [ $tool, '-Syu', '--noconfirm' ] if $action eq 'upgrade';
		return undef;
	}
	if ($name eq 'flatpak') {
		return [ $tool, 'list', '--app', '--columns=application,version' ] if $action eq 'list';
		return [ $tool, 'remote-ls', '--updates', '--columns=application,version' ] if $action eq 'outdated';
		return [ $tool, 'search', '--columns=name,application,version,description', $arg ] if $action eq 'search';
		return [ $tool, 'install', '-y', '--noninteractive', $arg ] if $action eq 'install';
		return [ $tool, 'uninstall', '-y', $arg ] if $action eq 'remove';
		return [ $tool, 'uninstall', '-y', '--delete-data', $arg ] if $action eq 'purge';
		return [ $tool, 'update', '--appstream' ] if $action eq 'update';
		return [ $tool, 'update', '-y' ] if $action eq 'upgrade';
		return undef;
	}
	if ($name eq 'snap') {
		return [ $tool, 'list' ] if $action eq 'list';
		return [ $tool, 'refresh', '--list' ] if $action eq 'outdated';
		return [ $tool, 'find', $arg ] if $action eq 'search';
		return [ $tool, 'install', $arg ] if $action eq 'install';
		return [ $tool, 'remove', $arg ] if $action eq 'remove';
		return [ $tool, 'remove', '--purge', $arg ] if $action eq 'purge';
		return [ $tool, 'refresh' ] if $action eq 'upgrade';
		return undef;
	}
	if ($name eq 'pip') {
		return [ $tool, 'list', '--format=freeze', '--disable-pip-version-check' ] if $action eq 'list';
		return [ $tool, 'list', '--outdated', '--format=json', '--disable-pip-version-check' ] if $action eq 'outdated';
		return [ $tool, 'index', 'versions', $arg ] if $action eq 'search';
		return [ $tool, 'install', '--user', $arg ] if $action eq 'install';
		return [ $tool, 'uninstall', '-y', $arg ] if $action eq 'remove' || $action eq 'purge';
		return [ $tool, 'install', '--user', '--upgrade', $arg ] if $action eq 'upgrade_one';
		return undef;
	}
	if ($name eq 'npm') {
		return [ $tool, 'ls', '-g', '--depth=0', '--json' ] if $action eq 'list';
		return [ $tool, 'outdated', '-g', '--json' ] if $action eq 'outdated';
		return [ $tool, 'search', '--json', $arg ] if $action eq 'search';
		return [ $tool, 'install', '-g', $arg ] if $action eq 'install';
		return [ $tool, 'uninstall', '-g', $arg ] if $action eq 'remove' || $action eq 'purge';
		return [ $tool, 'update', '-g' ] if $action eq 'upgrade';
		return undef;
	}
	return undef;
}

# The manager's own version, from its fixed --version switch. A machine where
# the read fails says so with an empty version rather than a made-up one.
sub packages_version {
	my ($kind, $opts) = @_;
	$opts ||= {};
	my $det = $opts->{'detect'} || &packages_detect($opts);
	my $name = $kind eq 'pacman' ? 'pacman' : 'apt-get';
	my $path = $det->{'tools'}->{$name};
	return '' unless defined $path && length $path;
	my $res = &packages_run({
		%$opts,
		quiet => 1,
		argv  => &packages_command({ %$opts, elevated => 0 }, $path, '--version'),
		max_lines => 2,
	});
	my ($version) = ($res->{'output'} // '') =~ /(\d+(?:\.\d+)+)/;
	return defined $version ? $version : '';
}

sub packages_status {
	my ($opts) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	my $backends = $det->{'backends'} || [];
	my $primary = $backends->[0];
	my $out = {
		ok       => 1,
		runtime  => $det->{'runtime'},
		kind     => $det->{'kind'},
		manager  => $det->{'manager'},
		aur      => $det->{'aur'},
		managers => [],
		backends => [],
	};

	if ($det->{'kind'} eq 'runtime') {
		my $listing = &packages_runtime_listing($opts);
		$out->{'read_only'} = 1;
		$out->{'runtime_prefix'} = $listing->{'prefix'} || '';
		$out->{'runtime_binaries'} = scalar @{ $listing->{'packages'} || [] };
		$out->{'runtime_note'} = 'This device runs a prebuilt runtime, not a package manager: the software it ships is updated with the app, not from this window.';
		$out->{'runtime_can'} = [
			'read the list of binaries this runtime ships',
			"add developer tools in a terminal on this device, with the package tool that terminal provides",
		];
	}
	elsif (!@$backends) {
		$out->{'read_only'} = 1;
		$out->{'runtime_note'} = 'No package manager was found on this machine, so this window can only show what it can read.';
	}
	else {
		my $version = '';
		if ($det->{'kind'} eq 'apt' || $det->{'kind'} eq 'pacman') {
			$version = &packages_version($det->{'kind'}, { %$opts, detect => $det });
			$out->{'manager_version'} = $version;
			$out->{'manager_path'} = $primary->{'tool'};
		}
		foreach my $backend (@$backends) {
			my $is_primary = $primary && $backend->{'name'} eq $primary->{'name'};
			push @{ $out->{'managers'} }, {
				name    => $backend->{'name'},
				path    => $backend->{'tool'},
				version => $is_primary ? $version : '',
			};
			push @{ $out->{'backends'} }, {
				name    => $backend->{'name'},
				kind    => $backend->{'kind'},
				label   => &packages_backend_label($backend->{'name'}),
				tool    => $backend->{'tool'},
				version => $is_primary ? $version : '',
			};
		}
		$out->{'aur_helper'} = $det->{'aur'} if length $det->{'aur'};
	}

	$out->{'restart_needed'} = &packages_restart_needed($opts) ? 1 : 0;
	$out->{'openssl_compat'} = &packages_openssl_compat($opts);
	return $out;
}

# ---- the local OpenSSL layer ------------------------------------------------
#
# Some handsets run an emulator built against an OpenSSL newer than the one the
# distribution packages. On the ODROID Go Ultra (Arch ARM) RetroArch 1.22 needs
# libssl/libcrypto soname 4 while openssl is 3.6: the game installer stages
# those two libraries privately under /opt/openssl4 and points the loader at
# them, so the system package is never replaced. A full `pacman -Syu` installs
# OpenSSL 4 system-wide and makes that private layer redundant, but the app had
# no way to see it - an upgrade would leave stale files and a stale ld.so.conf.
#
# The convention, shared with the installer script: a directory /opt/openssl<N>
# with usr/lib/libssl.so.<N>, usr/lib/libcrypto.so.<N>, a manifest
# jawnos-compat.json and /etc/ld.so.conf.d/openssl<N>.conf. The manifest is the
# ownership proof: a directory without one was not created by this system and
# is never reported or removed.

my $packages_openssl_soname_pattern = qr/^lib(?:ssl|crypto)\.so\.\d+(?:\.\d+)*$/;

# The roots to look in. A test names one directory outright; a machine is
# scanned under /opt only, so an unrelated openssl4 tree elsewhere is ignored.
sub packages_openssl_compat_dirs {
	my ($opts) = @_;
	$opts ||= {};
	foreach my $explicit (
		$ENV{'JAWNOS_OPENSSL_COMPAT_DIR'},
		$opts->{'compat_dir'},
	) {
		next unless defined $explicit && length $explicit && -d $explicit;
		return ($explicit);
	}
	my $base = $ENV{'JAWNOS_OPENSSL_COMPAT_ROOT'};
	$base = $opts->{'compat_root'} unless defined $base && length $base;
	$base = '/opt' unless defined $base && length $base;
	opendir(my $dh, $base) or return ();
	my @dirs = map { File::Spec->catdir($base, $_) }
		sort grep { /^openssl\d+$/ && -d File::Spec->catdir($base, $_) } readdir($dh);
	closedir($dh);
	return @dirs;
}

# One manifest, as a layer. A document that is not a hash, or that names no
# soname this convention can own, is not a layer: it is somebody else's file.
sub packages_openssl_compat_layer {
	my ($dir) = @_;
	my $manifest = File::Spec->catfile($dir, 'jawnos-compat.json');
	return undef unless -f $manifest;
	open(my $fh, '<', $manifest) or return undef;
	local $/;
	my $text = <$fh>;
	close($fh);
	my $data = &packages_json($text);
	return undef unless ref $data eq 'HASH';
	my @sonames = grep { defined $_ && $_ =~ $packages_openssl_soname_pattern }
		@{ ref $data->{'sonames'} eq 'ARRAY' ? $data->{'sonames'} : [] };
	return undef unless @sonames;
	my ($major) = $sonames[0] =~ /\.so\.(\d+)/;
	return {
		dir     => $dir,
		sonames => \@sonames,
		major   => $major,
		source  => defined $data->{'source'} ? $data->{'source'} : '',
		binary  => defined $data->{'binary'} ? $data->{'binary'} : '',
	};
}

# Read-only: what private OpenSSL layers this system created, and which openssl
# the package manager has. Nothing is written here, so the status route and the
# page may call it on every read.
sub packages_openssl_compat {
	my ($opts) = @_;
	$opts ||= {};
	my @layers = grep { defined $_ } map { &packages_openssl_compat_layer($_) }
		&packages_openssl_compat_dirs($opts);

	my $out = { present => 0, layers => [], system_version => '' };
	return $out unless @layers;

	# The version is only asked for when there is a layer to explain: a machine
	# with none pays no extra subprocess for a status read.
	my $version = '';
	my $det = $opts->{'detect'} || &packages_detect($opts);
	my $backend = &packages_backend(undef, { %$opts, detect => $det });
	if ($backend && ($backend->{'name'} eq 'pacman' || $backend->{'name'} eq 'apt')) {
		my ($good) = &packages_validate_name('openssl', $backend->{'name'});
		my $raw = $good ? &packages_backend_argv($backend, 'installed_version', 'openssl') : undef;
		if (defined $raw) {
			my $res = &packages_run({
				%$opts,
				quiet     => 1,
				max_lines => 0,
				argv      => &packages_command({ %$opts, elevated => 0 }, @$raw),
			});
			if ($res->{'ok'}) {
				my ($rows) = &packages_parse_installed($backend, $res->{'lines'});
				foreach my $row (@{ $rows || [] }) {
					next unless $row->{'name'} eq 'openssl';
					$version = $row->{'version'};
					last;
				}
			}
		}
	}
	$version = '' unless defined $version;
	$version =~ s/^\d+://;                 # an Arch epoch is not part of the version
	my ($dotted) = $version =~ /(\d+(?:\.\d+)*)/;
	$version = defined $dotted ? $dotted : '';

	foreach my $layer (@layers) {
		my $major = $layer->{'major'};
		my $note = "A private OpenSSL $major library layer for RetroArch is installed at $layer->{'dir'}";
		$note .= "; this machine's openssl package is $version" if length $version;
		$note .= '. Upgrading openssl installs its libraries system-wide and replaces this layer.';
		$layer->{'note'} = $note;
	}

	$out->{'present'} = 1;
	$out->{'layers'} = \@layers;
	$out->{'system_version'} = $version;
	$out->{'note'} = $layers[0]->{'note'};
	return $out;
}

# The ld.so.conf the convention names for a layer, unless a test names one.
sub packages_openssl_compat_ldconf {
	my ($dir) = @_;
	return $ENV{'JAWNOS_OPENSSL_LDCONF'}
		if defined $ENV{'JAWNOS_OPENSSL_LDCONF'} && length $ENV{'JAWNOS_OPENSSL_LDCONF'};
	my $base = File::Basename::basename($dir);
	my ($number) = $base =~ /^openssl(\d+)$/;
	return undef unless defined $number;
	return File::Spec->catfile('/etc/ld.so.conf.d', "openssl$number.conf");
}

# What the layer may own, and nothing else: a soname in its own usr/lib, its
# manifest, the ld.so.conf the convention names, and its own three directories.
# The manifest is editable, so every path it can name is checked before an argv
# is built; a corrupted manifest cannot point the removal at /usr/lib.
sub packages_openssl_compat_owned_path {
	my ($path, $dir, $kind) = @_;
	return 0 unless defined $path && length $path;
	return 0 unless defined $dir && length $dir;
	return 0 unless File::Basename::basename($dir) =~ /^openssl\d+$/;
	my $canon = File::Spec->canonpath($path);
	$kind = '' unless defined $kind;

	if ($kind eq 'manifest') {
		return $canon eq File::Spec->canonpath(File::Spec->catfile($dir, 'jawnos-compat.json')) ? 1 : 0;
	}
	if ($kind eq 'conf') {
		my $name = File::Basename::basename($canon);
		return 0 unless $name =~ /^openssl\d+\.conf$/;
		my $explicit = $ENV{'JAWNOS_OPENSSL_LDCONF'};
		if (defined $explicit && length $explicit) {
			return $canon eq File::Spec->canonpath($explicit) ? 1 : 0;
		}
		return File::Spec->canonpath(File::Basename::dirname($canon)) eq '/etc/ld.so.conf.d' ? 1 : 0;
	}
	if ($kind eq 'dir') {
		my $libdir = File::Spec->catdir($dir, 'usr', 'lib');
		foreach my $allowed ($dir, File::Spec->catdir($dir, 'usr'), $libdir) {
			return 1 if $canon eq File::Spec->canonpath($allowed);
		}
		return 0;
	}

	my $name = File::Basename::basename($canon);
	return 0 unless $name =~ $packages_openssl_soname_pattern;
	return 0 unless File::Spec->canonpath(File::Basename::dirname($canon))
		eq File::Spec->canonpath(File::Spec->catdir($dir, 'usr', 'lib'));
	return 1;
}

# Remove only what a manifest says this system created. Every path is validated
# against the layer first, every soname is checked with `pacman -Qo`, and one
# `sudo -n` probe runs before the first removal so a refused password leaves the
# layer untouched. The removals and ldconfig are argv lists through
# packages_command, the same escalation the upgrade uses; the injected runner is
# never asked here, because this decides what may go, not what the manager says.
sub packages_openssl_compat_clear {
	my ($opts) = @_;
	$opts ||= {};
	my $compat = &packages_openssl_compat($opts);
	return {
		ok      => 1,
		removed => [],
		present => 0,
		note    => 'no private OpenSSL layer is installed on this machine',
	} unless $compat->{'present'};

	my $pacman = $ENV{'JAWNOS_OPENSSL_PACMAN'};
	unless (defined $pacman && length $pacman && -x $pacman) {
		my $det = $opts->{'detect'} || &packages_detect($opts);
		$pacman = $det->{'tools'}->{'pacman'}
			if ref $det->{'tools'} eq 'HASH' && defined $det->{'tools'}->{'pacman'};
	}

	my (@remove, @layers);
	foreach my $layer (@{ $compat->{'layers'} }) {
		my $dir = $layer->{'dir'};
		my $libdir = File::Spec->catdir($dir, 'usr', 'lib');

		foreach my $soname (@{ $layer->{'sonames'} }) {
			my $path = File::Spec->catfile($libdir, $soname);
			unless (&packages_openssl_compat_owned_path($path, $dir)) {
				return {
					ok => 0, removed => [], present => 1,
					error => "the manifest names a path the layer does not own ($path)",
				};
			}
			next unless -e $path;
			if (defined $pacman && length $pacman && -x $pacman) {
				my $owned = &packages_capture([ $pacman, '-Qo', $path ], 30);
				if (($owned->{'status'} // 1) == 0) {
					return {
						ok      => 0,
						removed => [],
						present => 1,
						error   => "$path is owned by a package, so the private layer was left in place",
					};
				}
			}
			push @remove, $path;
		}

		my $manifest = File::Spec->catfile($dir, 'jawnos-compat.json');
		unless (&packages_openssl_compat_owned_path($manifest, $dir, 'manifest')) {
			return {
				ok => 0, removed => [], present => 1,
				error => "the manifest path is not inside the layer ($manifest)",
			};
		}
		push @remove, $manifest if -f $manifest;

		my $conf = &packages_openssl_compat_ldconf($dir);
		if (defined $conf && -f $conf) {
			unless (&packages_openssl_compat_owned_path($conf, $dir, 'conf')) {
				return {
					ok => 0, removed => [], present => 1,
					error => "the loader configuration is not one this layer may own ($conf)",
				};
			}
			open(my $fh, '<', $conf);
			local $/;
			my $body = $fh ? <$fh> : '';
			close($fh) if $fh;
			# On a machine the convention derives the file, so it is removed
			# only when it really points at this layer. A test names the file
			# itself and it is taken as the layer's.
			my $names_layer = defined $ENV{'JAWNOS_OPENSSL_LDCONF'}
				|| (defined $body && index($body, $libdir) >= 0);
			push @remove, $conf if $names_layer;
		}

		foreach my $d ($libdir, File::Spec->catdir($dir, 'usr'), $dir) {
			unless (&packages_openssl_compat_owned_path($d, $dir, 'dir')) {
				return {
					ok => 0, removed => [], present => 1,
					error => "the layer directory is not one this layer may own ($d)",
				};
			}
		}
		push @layers, [ $dir, $libdir ];
	}

	# `sudo -n` never prompts, so a refused password is known before the first
	# argv runs. The probe is the same escalation every other write uses.
	my $true = &packages_tool('true');
	$true = '/bin/true' unless defined $true && length $true;
	my $probe = &packages_capture(&packages_command({ %$opts, elevated => 1 }, $true), 30);
	unless (($probe->{'status'} // 1) == 0) {
		return {
			ok         => 0,
			needs_root => 1,
			removed    => [],
			present    => 1,
			error      => 'this needs root, and sudo -n was refused (no password prompt is shown)',
		};
	}

	my $rm = &packages_tool('rm');
	$rm = '/bin/rm' unless defined $rm && length $rm;
	my @removed;
	foreach my $path (@remove) {
		my $res = &packages_capture(
			&packages_command({ %$opts, elevated => 1 }, $rm, '-f', '--', $path), 60);
		unless (($res->{'status'} // 1) == 0) {
			return {
				ok => 0, removed => \@removed, present => 1,
				error => "$path could not be removed: "
					. (($res->{'output'} // '') || 'the command failed'),
			};
		}
		push @removed, $path;
	}

	my $rmdir = &packages_tool('rmdir');
	$rmdir = '/bin/rmdir' unless defined $rmdir && length $rmdir;
	foreach my $pair (@layers) {
		my ($dir, $libdir) = @$pair;
		foreach my $d ($libdir, File::Spec->catdir($dir, 'usr'), $dir) {
			# A directory is only empty when every file the manifest names is
			# gone; a file it does not name keeps the tree, on purpose.
			&packages_capture(&packages_command({ %$opts, elevated => 1 }, $rmdir, '--', $d), 30);
		}
	}

	my $ldconfig = $ENV{'JAWNOS_OPENSSL_LDCONFIG'};
	unless (defined $ldconfig && length $ldconfig) {
		my $found = &packages_tool('ldconfig');
		$ldconfig = defined $found ? $found : '';
	}
	my $ldconfig_state = 'not run';
	if (length $ldconfig && -x $ldconfig) {
		my $res = &packages_capture(
			&packages_command({ %$opts, elevated => 1 }, $ldconfig), 30);
		$ldconfig_state = ($res->{'status'} // 1) == 0 ? 'ran' : 'failed';
	}

	return {
		ok       => 1,
		removed  => \@removed,
		present  => 0,
		ldconfig => $ldconfig_state,
		note     => 'the private OpenSSL layer was removed; openssl now comes from the package manager',
	};
}

# Called after a write that may have installed a system openssl. A layer is only
# removed when the upgrade stayed successful and the installed openssl now has
# the same major the layer supplied (or the manager's own output says it
# installed openssl). A failed upgrade leaves the layer exactly as it was.
sub packages_openssl_compat_after_upgrade {
	my ($opts, $answer) = @_;
	return $answer unless ref $answer eq 'HASH' && $answer->{'ok'};
	my $compat = &packages_openssl_compat($opts);
	return $answer unless $compat->{'present'};
	my $layer = $compat->{'layers'}->[0];
	my $major = $layer->{'major'};
	my ($current) = ($compat->{'system_version'} // '') =~ /^(\d+)/;
	my $mentions = ($answer->{'output'} // '') =~ /\b(?:upgrading|installing|reinstalling)\s+openssl\b|\bopenssl-\d/i;
	unless ((defined $current && defined $major && $current >= $major) || $mentions) {
		$answer->{'openssl_compat'} = {
			ok      => 1,
			kept    => 1,
			removed => [],
			present => 1,
			note    => "the private OpenSSL $major layer was left in place: the installed openssl does not provide it yet",
		};
		return $answer;
	}
	$answer->{'openssl_compat'} = &packages_openssl_compat_clear($opts);
	return $answer;
}

# ---- argv ------------------------------------------------------------------

# Build the command a package action runs. A read is trusted with its own
# timeout only; a write adds `sudo -n`, and the timeout goes inside sudo so the
# whole privileged tree is bounded.
sub packages_command {
	my ($opts, @argv) = @_;
	$opts ||= {};
	return [] unless @argv;
	my $tool = $opts->{'tool'} || \&packages_tool;
	my @cmd = @argv;

	my $timeout = $opts->{'timeout_bin'};
	$timeout = $tool->('timeout') unless defined $timeout;
	my $seconds = $opts->{'timeout'} || $packages_timeout_seconds;
	if (defined $timeout && length $timeout) {
		@cmd = ($timeout, $seconds, @cmd);
	}

	if ($opts->{'elevated'}) {
		my $root = defined $opts->{'root'} ? $opts->{'root'} : ($> == 0 ? 1 : 0);
		unless ($root) {
			my $sudo = $opts->{'sudo_bin'};
			$sudo = $tool->('sudo') unless defined $sudo;
			$sudo = 'sudo' unless defined $sudo && length $sudo;
			@cmd = ($sudo, '-n', @cmd);
		}
	}
	return \@cmd;
}

# Run one argv list without a shell. The fake runner is how a test reads the
# argv each action builds without touching apt or pacman on the machine.
sub packages_run {
	my ($opts) = @_;
	$opts ||= {};
	my $argv = $opts->{'argv'} || [];
	my $seconds = $opts->{'timeout'} || $packages_timeout_seconds;

	my $res;
	if (my $fake = $opts->{'runner'}) {
		$res = $fake->(@$argv);
		$res = { output => $res } unless ref $res eq 'HASH';
		$res->{'status'} = 0 unless defined $res->{'status'};
	}
	else {
		$res = &packages_capture($argv, $seconds);
	}
	$res->{'ok'} = ($res->{'status'} // 1) == 0 ? 1 : 0;

	my $output = defined $res->{'output'} ? $res->{'output'} : '';
	$output =~ s/\r\n/\n/g;
	my @lines = split /\n/, $output;
	$res->{'lines'} = \@lines;
	my $limit = defined $opts->{'max_lines'} ? $opts->{'max_lines'} : $packages_output_lines;
	if ($limit && @lines > $limit) {
		$res->{'output'} = join("\n", @lines[-$limit .. -1]);
	}
	else {
		$res->{'output'} = join("\n", @lines);
	}
	$res->{'argv'} = $argv;
	&packages_log($opts, 'packages: ' . join(' ', @$argv) . ' -> ' . $res->{'status'})
		unless $opts->{'quiet'};
	return $res;
}

# One child, both pipes read at once so neither fills and deadlocks, and a
# deadline that kills a manager which ignores the timeout wrapper.
sub packages_capture {
	my ($argv, $seconds) = @_;
	require IPC::Open3;
	require IO::Select;
	require Symbol;
	my $err = Symbol::gensym();
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @$argv) };
	return { status => 127, output => 'could not start ' . ($argv->[0] // 'the package manager') }
		unless $pid;
	close $in;

	my $select = IO::Select->new($out, $err);
	my $text = '';
	my $deadline = time + ($seconds || $packages_timeout_seconds) + 5;
	while ($select->count) {
		my $left = $deadline - time;
		last if $left <= 0;
		my @ready = $select->can_read($left > 1 ? 1 : $left);
		foreach my $fh (@ready) {
			my $buffer;
			my $read = sysread($fh, $buffer, 65536);
			if (!defined $read || !$read) { $select->remove($fh); next; }
			$text .= $buffer;
			$text = substr($text, -$packages_memory_cap) if length $text > $packages_memory_cap * 2;
		}
	}
	if ($select->count) {
		kill 'TERM', $pid;
		kill 'KILL', $pid;
	}
	close $out;
	close $err;
	waitpid($pid, 0);
	my $status = $? == -1 ? 127 : ($? & 127 ? 128 + ($? & 127) : ($? >> 8));
	return { status => $status, output => $text };
}

# Every action is written down, including the ones that fail. A test passes a
# logger so nothing reaches the terminal's log or the house's websocket.
sub packages_log {
	my ($opts, $text) = @_;
	return 0 unless defined $text && length $text;
	if (my $logger = $opts->{'logger'}) {
		$logger->($text);
		return 1;
	}
	return 0 unless $_subs_provides->('log_writer');
	eval { &subs::log_writer($text) };
	return 1;
}

# ---- the lock ---------------------------------------------------------------

sub packages_lock_dir {
	my ($opts) = @_;
	$opts ||= {};
	my $dir = $opts->{'dir'};
	unless (defined $dir && length $dir) {
		$dir = eval { &subs::runtime_dir() };
	}
	unless (defined $dir && length $dir && -d $dir && -w $dir) {
		$dir = File::Spec->tmpdir();
	}
	return $dir;
}

sub packages_lock_path {
	my ($opts) = @_;
	$opts ||= {};
	return $opts->{'path'} if defined $opts->{'path'} && length $opts->{'path'};
	return File::Spec->catfile(&packages_lock_dir($opts), 'packages.lock');
}

# O_EXCL is the whole guarantee: two workers racing to change the same machine
# cannot both win. A lock left by a crashed run is cleared only after it is old
# enough that no real operation could still be running.
sub packages_lock_take {
	my ($opts) = @_;
	$opts ||= {};
	my $path = &packages_lock_path($opts);
	my $now = time;
	foreach my $attempt (1, 2) {
		my $fh;
		if (sysopen($fh, $path, O_CREAT | O_EXCL | O_WRONLY, 0600)) {
			print {$fh} "pid=$$ at=$now\n";
			close $fh;
			return { ok => 1, path => $path };
		}
		my $failed = $!;
		last unless $attempt == 1;
		my $mtime = (stat $path)[9];
		last unless defined $mtime && ($now - $mtime) > $packages_lock_stale;
		unlink $path;
	}
	return { ok => 0, path => $path, busy => 1, error => 'another package operation is already running' };
}

sub packages_lock_drop {
	my ($opts) = @_;
	my $path = ref $opts eq 'HASH' ? $opts->{'path'} : $opts;
	return 0 unless defined $path && length $path;
	return unlink($path) ? 1 : 0;
}

# Every mutating action goes through here, so the lock cannot be forgotten.
sub packages_operation {
	my ($opts) = @_;
	$opts ||= {};
	my $lock = &packages_lock_take($opts);
	return { ok => 0, busy => 1, error => $lock->{'error'} } unless $lock->{'ok'};
	my $result = eval { $opts->{'work'}->($opts) };
	my $error = $@;
	&packages_lock_drop($lock);
	return { ok => 0, error => "the package operation failed: $error" } if $error;
	return $result if ref $result eq 'HASH';
	return { ok => 0, error => 'the package operation gave no answer' };
}

# ---- reads ------------------------------------------------------------------

sub packages_list {
	my ($opts) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	return &packages_runtime_listing($opts) if $det->{'kind'} eq 'runtime';
	my $backend = &packages_backend($opts->{'backend'}, { %$opts, detect => $det });
	return { ok => 0, error => 'no package manager was found on this machine', kind => 'none' }
		unless $backend;

	my $raw = &packages_backend_argv($backend, 'list');
	return { ok => 0, error => 'this package manager cannot list installed packages' }
		unless defined $raw;
	my $argv = &packages_command({ %$opts, elevated => 0 }, @$raw);
	my $res = &packages_run({ %$opts, quiet => 1, argv => $argv, max_lines => 0 });
	return { ok => 0, error => $res->{'output'} || 'the package list could not be read', output => $res->{'output'} }
		unless $res->{'ok'};

	my ($rows, $capped) = &packages_parse_installed($backend, $res->{'lines'});
	return {
		ok       => 1,
		kind     => $backend->{'kind'},
		backend  => $backend->{'name'},
		manager  => $backend->{'name'},
		packages => $rows,
		capped   => $capped,
	};
}

sub packages_outdated {
	my ($opts) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	return { ok => 1, kind => 'runtime', read_only => 1, packages => [], note => 'the runtime has no package manager' }
		if $det->{'kind'} eq 'runtime';
	my $backend = &packages_backend($opts->{'backend'}, { %$opts, detect => $det });
	return { ok => 0, error => 'no package manager was found on this machine' }
		unless $backend;

	my $raw = &packages_backend_argv($backend, 'outdated');
	return { ok => 0, error => 'this package manager cannot list outdated packages' }
		unless defined $raw;
	my $argv = &packages_command({ %$opts, elevated => 0 }, @$raw);
	my $res = &packages_run({ %$opts, quiet => 1, argv => $argv, max_lines => 0 });
	my $output = $res->{'output'} // '';
	# pacman exits 1 when nothing is outdated; npm exits 1 when something is.
	# Both are answers, not faults.
	my $expected = (($backend->{'name'} eq 'pacman' || $backend->{'name'} eq 'aur')
			&& !@{ $res->{'lines'} || [] })
		|| ($backend->{'name'} eq 'npm' && $output =~ /^\s*[\{\[]/);
	return { ok => 0, error => $output || 'the outdated list could not be read' }
		if !$res->{'ok'} && !$expected;

	my $rows = &packages_parse_outdated($backend, $res->{'lines'}, $output);
	return {
		ok      => 1,
		kind    => $backend->{'kind'},
		backend => $backend->{'name'},
		packages => $rows,
		count   => scalar @$rows,
	};
}

sub packages_search {
	my ($term, $opts) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	return { ok => 1, kind => 'runtime', read_only => 1, packages => [], note => 'the runtime has no package manager' }
		if $det->{'kind'} eq 'runtime';
	my $backend = &packages_backend($opts->{'backend'}, { %$opts, detect => $det });
	return { ok => 0, error => 'no package manager was found on this machine', kind => 'none' }
		unless $backend;
	my ($good, $why) = &packages_validate_name($term, $backend->{'name'});
	return { ok => 0, error => $why } unless $good;

	my $raw = &packages_backend_argv($backend, 'search', $term);
	return { ok => 0, error => 'this package manager cannot search' } unless defined $raw;
	my $argv = &packages_command({ %$opts, elevated => 0 }, @$raw);
	my $res = &packages_run({ %$opts, quiet => 1, argv => $argv, max_lines => 0 });
	return { ok => 0, error => $res->{'output'} || 'the search failed' } unless $res->{'ok'};

	my $rows = &packages_parse_search($backend, $res->{'lines'}, $res->{'output'}, $term);
	return {
		ok      => 1,
		kind    => $backend->{'kind'},
		backend => $backend->{'name'},
		term    => $term,
		packages => $rows,
		capped  => @$rows >= $packages_search_cap ? 1 : 0,
	};
}

# ---- reading a backend's answer --------------------------------------------

# Decode a backend's JSON answer without trusting anything about it. A tool
# may print a warning before the document; decode from the first bracket as a
# fallback so one stderr line does not turn a list into an error.
sub packages_json {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	require JSON::PP;
	my $json = JSON::PP->new->utf8;
	my $data = eval { $json->decode($text) };
	return $data if ref $data;
	my $from = index($text, '{');
	my $array = index($text, '[');
	$from = $array if $from < 0 || ($array >= 0 && $array < $from);
	return undef if $from < 0;
	$data = eval { $json->decode(substr($text, $from)) };
	return ref $data ? $data : undef;
}

sub packages_parse_installed {
	my ($backend, $lines) = @_;
	$lines ||= [];
	my $name = $backend->{'name'} || '';
	my @rows;

	if ($name eq 'npm') {
		my $data = &packages_json(join("\n", @$lines));
		my $deps = ref $data eq 'HASH' ? ($data->{'dependencies'} || {}) : {};
		foreach my $pkg (sort keys %$deps) {
			my $row = $deps->{$pkg};
			push @rows, {
				name    => $pkg,
				version => ref $row eq 'HASH' ? ($row->{'version'} // '') : '',
				size_kb => undef,
			};
			last if @rows >= $packages_list_cap;
		}
		return (\@rows, @rows >= $packages_list_cap ? 1 : 0);
	}

	foreach my $line (@$lines) {
		next unless defined $line && length $line;
		my ($pkg, $version, $kb);
		if ($name eq 'apt') {
			($pkg, $version, $kb) = split /\t/, $line;
		}
		elsif ($name eq 'flatpak') {
			($pkg, $version) = split /\t/, $line, 2;
		}
		elsif ($name eq 'snap') {
			next if $line =~ /^Name\s+Version\s+/i;
			($pkg, $version) = split /\s+/, $line, 3;
		}
		elsif ($name eq 'pip') {
			($pkg, $version) = $line =~ /^([^=<>!\s]+)==(\S+)/;
		}
		else {
			($pkg, $version) = split /\s+/, $line, 2;
		}
		next unless defined $pkg && length $pkg;
		push @rows, {
			name    => $pkg,
			version => defined $version ? $version : '',
			size_kb => (defined $kb && $kb =~ /^\d+$/) ? $kb + 0 : undef,
		};
		last if @rows >= $packages_list_cap;
	}
	return (\@rows, @rows >= $packages_list_cap ? 1 : 0);
}

sub packages_parse_outdated {
	my ($backend, $lines, $text) = @_;
	$lines ||= [];
	my $name = $backend->{'name'} || '';
	my @rows;

	if ($name eq 'apt') {
		foreach my $line (@$lines) {
			my ($pkg, $version, $old) = $line =~ /^(\S+?)\/\S+\s+(\S+)\s+\S+(?:.*?\[upgradable from:\s*([^\]]+)\])?/;
			next unless defined $pkg && length $pkg;
			push @rows, { name => $pkg, version => ($version // ''), from => ($old // '') };
		}
		return \@rows;
	}
	if ($name eq 'pacman' || $name eq 'aur') {
		foreach my $line (@$lines) {
			my ($pkg, $old, $new) = $line =~ /^(\S+)\s+(\S+)\s+->\s+(\S+)/;
			next unless defined $pkg && length $pkg;
			push @rows, { name => $pkg, from => $old, version => $new };
		}
		return \@rows;
	}
	if ($name eq 'flatpak') {
		foreach my $line (@$lines) {
			my ($pkg, $version) = split /\t/, $line, 2;
			next unless defined $pkg && length $pkg;
			push @rows, { name => $pkg, version => ($version // ''), from => '' };
		}
		return \@rows;
	}
	if ($name eq 'snap') {
		my $seen_header = 0;
		foreach my $line (@$lines) {
			next unless defined $line && length $line;
			if (!$seen_header) {
				$seen_header = 1 if $line =~ /^Name\s+Version/i;
				next;
			}
			my ($pkg, $version) = split /\s+/, $line, 3;
			next unless defined $pkg && length $pkg;
			push @rows, { name => $pkg, version => ($version // ''), from => '' };
		}
		return \@rows;
	}
	if ($name eq 'pip' || $name eq 'npm') {
		my $data = &packages_json($text);
		if (ref $data eq 'ARRAY') {
			foreach my $row (@$data) {
				next unless ref $row eq 'HASH' && defined $row->{'name'} && length $row->{'name'};
				push @rows, {
					name    => $row->{'name'},
					version => ($row->{'latest_version'} // $row->{'latest'} // ''),
					from    => ($row->{'version'} // $row->{'current'} // ''),
				};
			}
		}
		elsif (ref $data eq 'HASH') {
			foreach my $pkg (sort keys %$data) {
				my $row = $data->{$pkg};
				next unless ref $row eq 'HASH';
				push @rows, {
					name    => $pkg,
					version => ($row->{'latest'} // ''),
					from    => ($row->{'current'} // ''),
				};
			}
		}
		return \@rows;
	}
	return \@rows;
}

sub packages_parse_search {
	my ($backend, $lines, $text, $term) = @_;
	$lines ||= [];
	my $name = $backend->{'name'} || '';
	my @rows;

	if ($name eq 'apt') {
		foreach my $line (@$lines) {
			my ($pkg, $description) = $line =~ /^(\S+)\s+-\s+(.*)$/;
			next unless defined $pkg && length $pkg;
			push @rows, { name => $pkg, version => '', description => ($description // '') };
			last if @rows >= $packages_search_cap;
		}
		return \@rows;
	}
	if ($name eq 'pacman' || $name eq 'aur') {
		my $is_row = 0;
		foreach my $line (@$lines) {
			if ($line =~ /^\S+\/(\S+)\s+(\S+)/) {
				$is_row = 1;
				push @rows, { name => $1, version => $2, description => '' };
				last if @rows >= $packages_search_cap;
			}
			elsif ($is_row && $line =~ /^\s+(\S.*)$/) {
				$rows[-1]->{'description'} = $1 unless length $rows[-1]->{'description'};
				$is_row = 0;
			}
		}
		return \@rows;
	}
	if ($name eq 'flatpak') {
		foreach my $line (@$lines) {
			my ($label, $pkg, $version, $description) = split /\t/, $line, 4;
			next unless defined $pkg && length $pkg;
			push @rows, {
				name => $pkg,
				version => ($version // ''),
				description => ($label // $description // ''),
			};
			last if @rows >= $packages_search_cap;
		}
		return \@rows;
	}
	if ($name eq 'snap') {
		foreach my $line (@$lines) {
			next if $line =~ /^(?:Name|Command)\s/i;
			next if $line =~ /^-+\s*$/;
			my ($pkg, $version, $publisher, $notes, $summary) = split /\s{2,}/, $line;
			next unless defined $pkg && length $pkg;
			push @rows, { name => $pkg, version => ($version // ''), description => ($summary // '') };
			last if @rows >= $packages_search_cap;
		}
		return \@rows;
	}
	if ($name eq 'pip') {
		foreach my $line (@$lines) {
			my ($pkg, $versions) = $line =~ /^(\S+)\s+\(([^)]+)\)/;
			next unless defined $pkg && length $pkg;
			my @v = split /,/, $versions;
			my ($latest) = $v[0] =~ /(\S+)/;
			push @rows, { name => $pkg, version => ($latest // ''), description => '' };
			last;
		}
		return \@rows;
	}
	if ($name eq 'npm') {
		my $data = &packages_json($text);
		if (ref $data eq 'ARRAY') {
			foreach my $row (@$data) {
				next unless ref $row eq 'HASH' && defined $row->{'name'} && length $row->{'name'};
				push @rows, {
					name => $row->{'name'},
					version => ($row->{'version'} // ''),
					description => ($row->{'description'} // ''),
				};
				last if @rows >= $packages_search_cap;
			}
		}
		return \@rows;
	}
	return \@rows;
}

# The runtime a phone ships is a prebuilt prefix: list what is there, read-only.
sub packages_runtime_bin_dir {
	my ($opts) = @_;
	$opts ||= {};
	my @candidates;
	push @candidates, $opts->{'bin_dir'} if defined $opts->{'bin_dir'} && length $opts->{'bin_dir'};
	push @candidates, "$ENV{'PREFIX'}/bin" if defined $ENV{'PREFIX'} && length $ENV{'PREFIX'};
	push @candidates, '/data/data/com.termux/files/usr/bin';
	foreach my $dir (@candidates) {
		return $dir if defined $dir && length $dir && -d $dir && -r $dir;
	}
	return undef;
}

sub packages_runtime_listing {
	my ($opts) = @_;
	$opts ||= {};
	my $dir = &packages_runtime_bin_dir($opts);
	my $out = {
		ok        => 1,
		kind      => 'runtime',
		read_only => 1,
		manager   => '',
		packages  => [],
	};
	unless (defined $dir) {
		$out->{'note'} = 'this device ships no package manager and names no bin directory; the software it runs is part of the app';
		return $out;
	};
	opendir(my $dh, $dir) or do {
		$out->{'note'} = "could not read the runtime's bin directory ($dir)";
		return $out;
	};
	my @names;
	while (defined(my $entry = readdir($dh))) {
		next if $entry eq '.' || $entry eq '..';
		my $path = "$dir/$entry";
		next unless -f $path && -x $path;
		push @names, $entry;
	}
	closedir($dh);
	@names = sort @names;
	my $capped = @names > $packages_list_cap ? 1 : 0;
	@names = @names[0 .. $packages_list_cap - 1] if $capped;
	$out->{'prefix'} = $dir;
	$out->{'packages'} = [ map { { name => $_, version => '', size_kb => undef } } @names ];
	$out->{'capped'} = $capped;
	$out->{'note'} = 'this device runs a prebuilt runtime with no package manager: these are the binaries it ships, and this window cannot install, upgrade or remove any of them';
	return $out;
}

# ---- validation and errors --------------------------------------------------

# npm's scoped names are the one grammar the bare rule cannot express. The
# pattern still refuses a path, a flag or a shell metacharacter: it is a name,
# an @, a scope, and one slash.
our $packages_npm_scope_pattern = qr/^@[A-Za-z0-9][A-Za-z0-9._-]{0,63}\/[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

sub packages_validate_name {
	my ($name, $backend) = @_;
	return (0, 'no package name was given') unless defined $name && length $name;
	return (1, $name) if defined $backend && $backend eq 'npm' && $name =~ $packages_npm_scope_pattern;
	return (0, 'a package name must be one word: letters, digits and + . _ : - only')
		unless $name =~ $packages_name_pattern;
	return (1, $name);
}

# sudo -n never asks for a password; when that is what stopped us, say so in
# words a person can act on instead of showing the manager's wall of text.
sub packages_sudo_refused {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	return $text =~ /a (?:terminal|password) is required|sudo:.*(?:password|no tty)|no tty present|not in the sudoers|incorrect password|Permission denied/i
		? 1 : 0;
}

# PEP 668: a distribution-managed Python refuses pip installs with an
# externally-managed-environment error. Say what it means and the two ways
# forward instead of showing the pip traceback.
sub packages_pep668_refused {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	return $text =~ /externally-managed-environment|externally managed environment|PEP\s*668/i ? 1 : 0;
}

# A phone's runtime is a whole answer, not a missing manager: say what it is,
# why nothing can change, and where the person can go instead.
sub packages_runtime_refusal {
	return {
		ok        => 0,
		read_only => 1,
		kind      => 'runtime',
		error     => 'this device runs a prebuilt runtime with no package manager, so software is not installed, removed or upgraded from here',
		note      => 'the runtime and the app are updated together; for developer tools, open a terminal on this device and use the package tool that terminal provides',
	};
}

# ---- writes -----------------------------------------------------------------

sub packages_update {
	my ($opts) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	return &packages_runtime_refusal() if $det->{'kind'} eq 'runtime';
	my $backend = &packages_backend($opts->{'backend'}, { %$opts, detect => $det });
	return { ok => 0, error => 'no package manager was found on this machine' } unless $backend;

	my $raw = &packages_backend_argv($backend, 'update');
	unless (defined $raw) {
		return {
			ok      => 1,
			changed => 0,
			noop    => 1,
			backend => $backend->{'name'},
			note    => 'this package manager keeps its own index, so there is nothing to refresh',
		};
	}
	return &packages_operation({
		%$opts,
		work => sub {
			my $argv = &packages_command({ %$opts, elevated => $backend->{'elevated'} }, @$raw);
			return &packages_finish($opts, &packages_run({ %$opts, argv => $argv }), 0);
		},
	});
}

sub packages_upgrade {
	my ($opts) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	return &packages_runtime_refusal() if $det->{'kind'} eq 'runtime';
	my $backend = &packages_backend($opts->{'backend'}, { %$opts, detect => $det });
	return { ok => 0, error => 'no package manager was found on this machine' } unless $backend;

	# pip upgrades one package at a time; the outdated list is the work queue.
	if ($backend->{'name'} eq 'pip') {
		return &packages_operation({
			%$opts,
			work => sub {
				my $outdated = &packages_outdated({ %$opts, backend => 'pip', detect => $det });
				my @names = map { $_->{'name'} } @{ $outdated->{'packages'} || [] };
				return { ok => 1, changed => 0, noop => 1, note => 'every pip package is already up to date' }
					unless @names;
				my (@text, $failed);
				foreach my $pkg (@names) {
					my $raw = &packages_backend_argv($backend, 'upgrade_one', $pkg);
					next unless defined $raw;
					my $res = &packages_run({
						%$opts,
						argv => &packages_command({ %$opts, elevated => 0 }, @$raw),
					});
					$failed = 1 unless $res->{'ok'};
					push @text, $res->{'output'} if defined $res->{'output'} && length $res->{'output'};
				}
				return &packages_finish($opts, { status => $failed ? 1 : 0, output => join("\n", @text) }, 1);
			},
		});
	}

	my $raw = &packages_backend_argv($backend, 'upgrade');
	return { ok => 0, error => 'this package manager cannot upgrade' } unless defined $raw;
	return &packages_operation({
		%$opts,
		work => sub {
			my $argv = &packages_command({ %$opts, elevated => $backend->{'elevated'} }, @$raw);
			my $answer = &packages_finish($opts, &packages_run({ %$opts, argv => $argv }), 1);
			# A full upgrade of an Arch box installs the distribution's openssl,
			# which makes the private layer redundant. A failed upgrade keeps it.
			return &packages_openssl_compat_after_upgrade($opts, $answer)
				if $backend->{'name'} eq 'pacman' || $backend->{'name'} eq 'apt';
			return $answer;
		},
	});
}

# One name, one backend, one action. The name is checked against the backend's
# own grammar before any argv is built.
sub packages_single_action {
	my ($action, $name, $opts, $note) = @_;
	$opts ||= {};
	my $det = &packages_detect($opts);
	return &packages_runtime_refusal() if $det->{'kind'} eq 'runtime';
	my $backend = &packages_backend($opts->{'backend'}, { %$opts, detect => $det });
	return { ok => 0, error => 'no package manager was found on this machine' } unless $backend;
	# pip and npm own no separate configuration to delete; say so rather than
	# pretending their purge differs from a remove.
	$note = 'this package manager keeps no separate configuration to delete'
		if $action eq 'purge' && ($backend->{'name'} eq 'pip' || $backend->{'name'} eq 'npm');
	my ($good, $why) = &packages_validate_name($name, $backend->{'name'});
	return { ok => 0, error => $why } unless $good;
	my $raw = &packages_backend_argv($backend, $action, $name);
	return { ok => 0, error => 'this package manager cannot ' . $action . ' by name' } unless defined $raw;
	return &packages_operation({
		%$opts,
		work => sub {
			my $argv = &packages_command({ %$opts, elevated => $backend->{'elevated'} }, @$raw);
			my $answer = &packages_finish($opts, &packages_run({ %$opts, argv => $argv }), 1, $name, $note);
			# Installing or upgrading openssl by name is the other way the system
			# gets an openssl that makes the private layer redundant.
			return &packages_openssl_compat_after_upgrade($opts, $answer)
				if $action eq 'install' && $name eq 'openssl'
					&& ($backend->{'name'} eq 'pacman' || $backend->{'name'} eq 'apt');
			return $answer;
		},
	});
}

sub packages_install {
	my ($name, $opts) = @_;
	return &packages_single_action('install', $name, $opts);
}

sub packages_remove {
	my ($name, $opts) = @_;
	return &packages_single_action('remove', $name, $opts);
}

sub packages_purge {
	my ($name, $opts) = @_;
	return &packages_single_action('purge', $name, $opts);
}

# Install a package file the person uploaded. The path must be inside the
# upload directory this app made; a path from anywhere else is refused before
# any argv is built.
sub packages_install_file {
	my ($path, $opts) = @_;
	$opts ||= {};
	my $dir = $opts->{'upload_dir'} || &packages_upload_dir($opts);
	my $checked = &packages_upload_path($path, $dir);
	unless ($checked->{'ok'}) {
		return { ok => 0, error => $checked->{'error'} };
	}
	my $file = $checked->{'path'};
	return &packages_operation({
		%$opts,
		work => sub {
			my $det = &packages_detect($opts);
			my $kind = $det->{'kind'};
			return &packages_runtime_refusal() if $kind eq 'runtime';
			return { ok => 0, error => 'this package manager cannot install a package file' }
				unless $kind eq 'apt' || $kind eq 'pacman';

			my $lower = $file;
			$lower =~ s/.*\///;
			my $is_deb = $lower =~ /\.deb$/i;
			my $is_arch = $lower =~ /\.pkg\.tar\.(?:zst|xz|gz|bz2)$/i;
			if ($kind eq 'apt' && !$is_deb) {
				return { ok => 0, error => 'apt installs a .deb file; this upload is not one' };
			}
			if ($kind eq 'pacman' && !$is_arch) {
				return { ok => 0, error => 'pacman installs an Arch package (.pkg.tar.zst or .xz); this upload is not one' };
			}

			my $first;
			if ($kind eq 'apt') {
				my $dpkg = $det->{'tools'}->{'dpkg'} || 'dpkg';
				$first = &packages_run({
					%$opts,
					argv => &packages_command({ %$opts, elevated => 1 }, $dpkg, '-i', $file),
				});
				if (!$first->{'ok'} && ($first->{'output'} // '') =~ /dependency problems|unmet dependencies|depends; however/i) {
					my $fix = &packages_run({
						%$opts,
						argv => &packages_command({ %$opts, elevated => 1 }, $det->{'tools'}->{'apt-get'}, '-y', '-f', 'install'),
					});
					return &packages_finish($opts, $fix, 1, $file);
				}
				return &packages_finish($opts, $first, 1, $file);
			}
			my $pacman = $det->{'tools'}->{'pacman'};
			$first = &packages_run({
				%$opts,
				argv => &packages_command({ %$opts, elevated => 1 }, $pacman, '-U', '--noconfirm', $file),
			});
			return &packages_finish($opts, $first, 1, $file);
		},
	});
}

# The one place a mutating result becomes the app's answer: a sudo refusal is
# named as such, a success records that the running system changed, and the
# manager's own tail is carried back for the log.
sub packages_finish {
	my ($opts, $res, $changed, $what, $note) = @_;
	my $output = $res->{'output'} // '';
	if (!$res->{'ok'} && &packages_sudo_refused($output)) {
		return {
			ok        => 0,
			needs_root => 1,
			error     => 'this needs root, and sudo -n was refused (no password prompt is shown)',
			output    => $output,
		};
	}
	if (!$res->{'ok'} && &packages_pep668_refused($output)) {
		return {
			ok                  => 0,
			externally_managed  => 1,
			status              => $res->{'status'},
			output              => $output,
			error               => 'this Python is managed by the system package manager (PEP 668), so pip will not change it; install the distribution package instead, or use a virtual environment or pipx for a user tool',
		};
	}
	if ($res->{'ok'} && $changed) {
		eval { &packages_restart_mark($opts) };
	}
	my $answer = {
		ok        => $res->{'ok'} ? 1 : 0,
		changed   => $res->{'ok'} && $changed ? 1 : 0,
		what      => $what // '',
		status    => $res->{'status'},
		output    => $output,
		error     => $res->{'ok'} ? undef : ($output || 'the package manager failed'),
		restart_needed => &packages_restart_needed($opts) ? 1 : 0,
	};
	$answer->{'note'} = $note if defined $note && length $note;
	return $answer;
}

# ---- the upload path --------------------------------------------------------

# Uploads land in a directory this app owns under the runtime's temp dir. The
# controller saves the file there; the domain checks that the path it is handed
# still resolves inside it.
sub packages_upload_dir {
	my ($opts) = @_;
	$opts ||= {};
	my $dir = File::Spec->catdir(&packages_lock_dir($opts), 'packages-upload');
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
	}
	return $dir;
}

sub packages_upload_path {
	my ($path, $dir) = @_;
	return { ok => 0, error => 'no file was uploaded' } unless defined $path && length $path;
	return { ok => 0, error => 'no upload directory is available' } unless defined $dir && length $dir;
	my $base = eval { require Cwd; Cwd::abs_path($dir) };
	return { ok => 0, error => 'the upload directory is not readable' } unless defined $base && length $base;
	my $full = eval { require Cwd; Cwd::abs_path($path) };
	return { ok => 0, error => 'the uploaded file could not be resolved' } unless defined $full && length $full;
	my $prefix = $base;
	$prefix .= '/' unless $prefix =~ m{/$};
	return { ok => 0, error => 'that file is outside the upload' }
		unless $full eq $base || index($full, $prefix) == 0;
	return { ok => 0, error => 'the uploaded file is gone' } unless -f $full;
	return { ok => 1, path => $full };
}

# ---- restart ----------------------------------------------------------------

sub packages_restart_marker {
	my ($opts) = @_;
	$opts ||= {};
	return $opts->{'marker'} if defined $opts->{'marker'} && length $opts->{'marker'};
	return File::Spec->catfile(&packages_lock_dir($opts), 'packages.restart');
}

sub packages_restart_needed {
	my ($opts) = @_;
	$opts ||= {};
	return 1 if -e '/var/run/reboot-required';
	my $marker = &packages_restart_marker($opts);
	return -e $marker ? 1 : 0;
}

sub packages_restart_mark {
	my ($opts) = @_;
	$opts ||= {};
	my $marker = &packages_restart_marker($opts);
	open(my $fh, '>', $marker) or return 0;
	print {$fh} time, "\n";
	close $fh;
	return 1;
}

sub packages_restart_clear {
	my ($opts) = @_;
	$opts ||= {};
	my $marker = &packages_restart_marker($opts);
	return -e $marker ? (unlink($marker) ? 1 : 0) : 0;
}

1;

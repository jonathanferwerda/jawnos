package JawnOS::Manager::Deferred;

# PURPOSE-gated deferred loading for the pure-package files Manager.pm used
# to require eagerly (help, crew, AddressDirectory, tls, webauthn, Tunnel and
# the Manager-package junderground client). Those files define subs in their
# own package and have no load-time side effects beyond `use` and data
# declarations, so a pool that never calls them need not pay their compile
# or their data: the websocket, locker, alarm, watch and teletype servers
# each load the whole app in their own parent process, and every worker
# forked from it inherited the full heap.
#
# The gate is an optimisation, not a correctness boundary. A pool whose
# PURPOSE is not in a file's eager set gets an AUTOLOAD in the file's package
# instead: the first actual call loads the file in that worker and then
# dispatches, so behaviour is preserved and only the memory is paid by
# whoever calls. Remember that a bare probe (`defined &crew::dispatch`,
# `help->can(...)`) and a direct variable read (`%help::topic`) do NOT trigger
# AUTOLOAD: call sites that need the feature must load the file first, the
# way the Domain code already does for crew/help (`eval { require ... } unless
# defined &...`). t/1623 pins the registry and the probe fallbacks.
# The main pool (and any loader with no PURPOSE set: tests, scripts, morbo)
# keeps the old eager behaviour for every file, so the pools that serve the
# panel and every forked subprocessor of theirs are unchanged.
#
# Files with load-time side effects stay eager in Manager.pm and are not
# listed here: Music.pl registers a plugin, hooks.pl registers hooks, and
# subroutines.pl/Websocket.pl/remote_input.pl are boot-time infrastructure
# (remote_input::set_log runs during Manager boot itself).

use strict;
use warnings;

# file => packages whose AUTOLOAD this file installs when deferred.
our %FILE_PACKAGE = (
	'./perl/help.pl'              => ['help'],
	'./perl/crew.pl'              => ['crew'],
	'./perl/AddressDirectory.pl'  => ['AddressDirectory'],
	'./perl/tls.pl'               => ['tls'],
	'./perl/webauthn.pl'          => ['webauthn'],
	'./perl/tunnel.pl'            => ['Tunnel'],
);

# file => PURPOSES that load it eagerly at boot. AddressDirectory is eager
# on the peer and websocket pools because Domain/House probes it with
# `defined &AddressDirectory::relay_presence` on the peer-relay path those
# pools serve; a probe cannot trigger AUTOLOAD, so gating it there would
# silently drop relay presence. webauthn is eager on the locker pool
# because that is the ticket/auth desk.
our %EAGER_PURPOSE = (
	'./perl/help.pl'             => { 'main' => 1 },
	'./perl/crew.pl'             => { 'main' => 1 },
	'./perl/AddressDirectory.pl' => { 'main' => 1, 'websocket' => 1, 'peer' => 1 },
	'./perl/tls.pl'              => { 'main' => 1 },
	'./perl/webauthn.pl'         => { 'main' => 1, 'locker' => 1 },
	'./perl/tunnel.pl'           => { 'main' => 1 },
	'./perl/junderground.pl'     => { 'main' => 1 },
);

# junderground.pl declares package Manager and defines Manager-package subs.
# Those resolve through Manager::AUTOLOAD, which consults this map when a name
# is in neither the Part index nor the eager load. t/1623 pins this list
# against the subs the file actually defines and checks the package line.
our %MANAGER_SUB_FILE = map { $_ => './perl/junderground.pl' } qw(
	jg_setting jg_url jg_slug jg_handle jg_b64url jg_nonce jg_ua jg_key
	jg_log_failure jg_call jg_register jg_dial_query jg_dial jg_house
	jg_room jg_room_slug jg_room_register jg_room_pass jg_room_revoke
	jg_applications jg_application_decide jg_join jg_leave
	jg_remote_register jg_remote_pending jg_remote_confirm jg_help_redeem
	jg_people_key jg_grade
);

sub eager_for {
	my ($file, $purpose) = @_;
	# No PURPOSE: tests, scripts and morbo load the app whole, as before.
	return 1 if !defined $purpose || $purpose eq '';
	my $set = $EAGER_PURPOSE{$file};
	# A file with no eager set is not deferred at all; load it (safe default).
	return 1 unless $set;
	return $set->{$purpose} ? 1 : 0;
}

sub loaded {
	my ($file) = @_;
	return 1 if $INC{$file};
	# Another loader may have required the same file under a different
	# spelling ('perl/help.pl' from a script, an absolute path from a test).
	my ($base) = $file =~ m{([^/]+)$};
	return 0 unless defined $base;
	for my $key (keys %INC) {
		return 1 if $key eq $base || substr($key, -length($base) - 1) eq "/$base";
	}
	return 0;
}

sub require_file {
	my ($file) = @_;
	require $file unless loaded($file);
	return 1;
}

# Called from the AUTOLOAD compiled into the target package (see
# install_autoload): load $file, then dispatch to the real sub. Kept out of
# the eval'd body so the name list and the defined-check live in one place.
sub dispatch {
	my ($name, $file) = splice(@_, 0, 2);
	require_file($file);
	no strict 'refs';
	unless (defined &{$name}) {
		die "Undefined subroutine &$name called ($file does not define it)\n";
	}
	goto &{$name};
}

sub install_autoload {
	my ($package, $file) = @_;
	return 0 if loaded($file);
	# Only the fixed registry paths and fixture paths reach here; keep the
	# eval quotable by construction rather than by escaping.
	die "refusing to install AUTOLOAD for unsafe path $file"
		unless $file =~ m{^[A-Za-z0-9_./-]+$};
	no strict 'refs';
	return 0 if defined &{$package . '::AUTOLOAD'};
	# The AUTOLOAD must be compiled in the target package: Perl sets
	# $AUTOLOAD in the package the sub was defined in, so a coderef defined
	# here and glob-installed elsewhere reads its own package's $AUTOLOAD
	# (undef for the target). The eval'd body is fixed text; only the
	# validated $package and $file are interpolated.
	eval "package $package; our \$AUTOLOAD; sub AUTOLOAD { my \$name = \$AUTOLOAD; return if \$name =~ /::DESTROY\$/; JawnOS::Manager::Deferred::dispatch(\$name, '$file', \@_); }";
	die "could not install AUTOLOAD in $package: $@" if $@;
	return 1;
}

sub load_for_purpose {
	my ($file) = @_;
	if (eager_for($file, $ENV{PURPOSE})) {
		require_file($file);
	}
	else {
		my $packages = $FILE_PACKAGE{$file} || [];
		install_autoload($_, $file) for @{$packages};
	}
	return 1;
}

sub manager_sub_file {
	my ($short) = @_;
	return $MANAGER_SUB_FILE{$short};
}

1;

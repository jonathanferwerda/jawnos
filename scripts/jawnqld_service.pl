#!/usr/bin/perl
# jawnqld_service.pl - launcher/wrapper for the local jawnqld database daemon.
#
#   perl scripts/jawnqld_service.pl --db PATH --key-file PATH [--socket PATH] ...
#   perl scripts/jawnqld_service.pl --print-launch --db PATH --key-file PATH
#
# docs/jawnql.md "Shun snapshot startup hook" (job 00000891): before exec the
# launcher eagerly regenerates the active lost/stolen device shun snapshot from
# the house database (Device.pm device_shun_export_file into
# device_shun_state_path, default ~/.local/state/jawnos/device_shun.list) and
# passes --shun-file PATH to jawnqld so the service's Peer=13 shun enforcement
# (SVC_SHUNNED) starts with the current snapshot. A caller-supplied --shun-file
# PATH is kept and used as the export target, never duplicated. The export is
# best-effort: a failure is logged to stderr and the daemon still launches
# (jawnqld treats a missing snapshot as no shuns). All other arguments are
# forwarded to jawnqld unchanged; --print-launch prints the resolved argv as a
# JSON array and does not exec (used by t/jawnql-device-shun.t).
use strict;
use warnings;
use Cwd ();
use File::Basename ();
use File::Spec;
use JSON::PP ();

my $ROOT = File::Spec->rel2abs(
	File::Spec->catdir(File::Basename::dirname(File::Spec->rel2abs(__FILE__)), '..')
);

# The Device.pm snapshot path, mirrored here only so a failed house-database
# load can still name the path jawnqld should watch.
sub jawnqld_service_default_state_path {
	my $base = $ENV{'XDG_STATE_HOME'};
	if (!defined $base || !length $base) {
		$base = ($ENV{'HOME'} // '') . '/.local/state';
	}
	$base =~ s{/+$}{};
	return $base . '/jawnos/device_shun.list';
}

# Load the house environment (cwd-relative requires, so run from the root) only
# when the caller has not already loaded Device.pm (tests drive the subs in
# process and skip this).
sub jawnqld_service_load_house {
	return 1 if defined &subs::device_shun_export_file;
	my $cwd = Cwd::getcwd();
	chdir $ROOT or do {
		warn "jawnqld_service: cannot chdir $ROOT: $!\n";
		return 0;
	};
	my $ok = eval { require './perl/subroutines.pl'; 1 };
	my $err = $@;
	chdir $cwd if defined $cwd && length $cwd;
	if (!$ok) {
		warn "jawnqld_service: house database load failed: $err";
		return 0;
	}
	return 1;
}

sub jawnqld_service_bin {
	for my $name (qw(JAWNQLD_BIN JAWNQLD)) {
		my $v = $ENV{$name};
		return $v if defined $v && length $v;
	}
	my @cand;
	if (defined $ENV{'CARGO_TARGET_DIR'} && length $ENV{'CARGO_TARGET_DIR'}) {
		push @cand, "$ENV{'CARGO_TARGET_DIR'}/release/jawnqld", "$ENV{'CARGO_TARGET_DIR'}/debug/jawnqld";
	}
	push @cand,
		"$ROOT/perl/jawnql/jawnqld",
		"$ROOT/engine/target/release/jawnqld",
		"$ROOT/engine/target/debug/jawnqld";
	for my $c (@cand) {
		return $c if -f $c && -x $c;
	}
	return 'jawnqld';
}

# Eagerly regenerate the snapshot, best-effort, and return the path jawnqld
# should watch. A failure is logged and the daemon still launches.
sub jawnqld_service_export {
	my ($path) = @_;
	my $loaded = jawnqld_service_load_house();
	if (!defined $path || !length $path) {
		$path = $loaded ? eval { subs::device_shun_state_path() } : undef;
		$path = jawnqld_service_default_state_path() unless defined $path && length $path;
	}
	if ($loaded && defined &subs::device_shun_export_file) {
		my $res = eval { subs::device_shun_export_file($path) };
		my $err = $@;
		if (!$res || !$res->{'ok'}) {
			my $why = $err ? "$err"
				: (ref $res eq 'HASH' ? ($res->{'error'} // 'unknown error') : 'no result');
			$why =~ s/\s+$//;
			warn "jawnqld_service: shun snapshot export failed: $why\n";
		}
	}
	else {
		warn "jawnqld_service: shun snapshot export skipped: house database not loaded\n";
	}
	return $path;
}

sub jawnqld_service_main {
	my (@args) = @_;
	my (@forward, $print_launch, $shun);
	for (my $i = 0; $i < @args; $i++) {
		my $a = $args[$i];
		if ($a eq '--print-launch') { $print_launch = 1; next; }
		if ($a eq '--shun-file' && defined $args[$i + 1]) {
			$shun = $args[$i + 1];
			push @forward, $a, $args[++$i];
			next;
		}
		if ($a =~ /^--shun-file=(.+)$/) {
			$shun = $1;
			push @forward, $a;
			next;
		}
		push @forward, $a;
	}
	my $path = jawnqld_service_export($shun);
	my @cmd = (jawnqld_service_bin(), @forward);
	push @cmd, '--shun-file', $path unless defined $shun;
	if ($print_launch) {
		print JSON::PP->new->canonical->encode(\@cmd), "\n";
		return 0;
	}
	exec { $cmd[0] } @cmd;
	warn "jawnqld_service: exec $cmd[0] failed: $!\n";
	return 127;
}

jawnqld_service_main(@ARGV) unless caller;
1;

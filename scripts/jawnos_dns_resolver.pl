#!/usr/bin/perl

# jawnos_dns_resolver.pl — publish the house DNS zone snapshot and status
# (docs/house-dns.md, job 00001362).
#
# The daemon (kernel/crates/j-dns, `--features std`) reads a plain-text zone
# snapshot; this script builds it from the roster the house already keeps
# (`remote_machines`) and writes the status the Network page reads. One roster
# change changes the digest, so the daemon reloads and every cached answer is
# invalidated at once.
#
#   perl scripts/jawnos_dns_resolver.pl --publish [--rows-json FILE]
#                                       [--zone-file PATH] [--status-file PATH]
#                                       [--upstream HOST:PORT] [--port N]
#   perl scripts/jawnos_dns_resolver.pl --check [--zone-file PATH] [--status-file PATH]
#
# Exit: 0 on success, 1 when a file could not be read or written or the zone
# snapshot would be empty, 2 on a bad argument.

use strict;
use warnings;

BEGIN {
	require File::Basename;
	require Cwd;
	my $dir = Cwd::abs_path(File::Basename::dirname(__FILE__));
	unshift @INC, "$dir/../lib" if $dir && -d "$dir/../lib";
	$dir = $dir;
}

use JSON::PP ();
use File::Path qw(make_path);

# Prints house names and a decoded status row: the UTF-8 output layer keeps
# Perl from warning "Wide character in print" and from double-encoding.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my $JSON = JSON::PP->new->canonical->pretty;

sub default_state_dir {
	my $home = $ENV{'HOME'} // '';
	return length $home ? "$home/.local/state/jawnos" : '/tmp';
}

sub zone_file_path {
	my $path = $ENV{'JAWNOS_DNSD_ZONE'} // '';
	return length $path ? $path : default_state_dir() . '/dnsd.zone';
}

sub status_file_path {
	my $path = $ENV{'JAWNOS_DNSD_STATUS'} // '';
	return length $path ? $path : default_state_dir() . '/dnsd.json';
}

sub db_path {
	my $path = $ENV{'JAWNOS_DB'} // '';
	return length $path ? $path : 'database/jawnos.db';
}

# The roster rows the zone is built from. A missing or unreadable database is
# an empty roster, not a fatal error: the caller decides (and --publish refuses
# an empty zone).
sub roster_rows {
	my ($db) = @_;
	return [] unless defined $db && -f $db && -r _;
	my $rows = eval {
		require DBI;
		my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 0, PrintError => 0 });
		return [] unless $dbh;
		my $sth = $dbh->prepare('SELECT hostname, fqdn, ip, tailnet_ip, ws_port, signatorial FROM remote_machines');
		return [] unless $sth && $sth->execute;
		my @list;
		while (my $row = $sth->fetchrow_hashref) {
			push @list, $row;
		}
		$dbh->disconnect;
		\@list;
	};
	return ref $rows eq 'ARRAY' ? $rows : [];
}

sub load_rows_json {
	my ($path) = @_;
	return [] unless defined $path && -f $path && -r _;
	open(my $fh, '<:raw', $path) or return [];
	my $raw = '';
	read($fh, $raw, 1_048_576);
	close $fh;
	my $data = eval { $JSON->decode($raw) };
	return ref $data eq 'ARRAY' ? $data : [];
}

# Write a file atomically: a temporary beside it, then rename. The daemon reloads
# on the zone file's mtime, so a half-written snapshot must never be visible.
sub write_atomic {
	my ($path, $content) = @_;
	my $tmp = $path . '.tmp.' . $$;
	open(my $fh, '>:raw', $tmp) or return 0;
	my $ok = print $fh $content;
	close $fh or return 0;
	return 0 unless $ok;
	chmod 0644, $tmp;
	rename $tmp, $path or do { unlink $tmp; return 0 };
	return 1;
}

sub publish {
	my ($opts) = @_;
	require lib;
	lib->import(Cwd::abs_path(File::Basename::dirname(__FILE__)) . '/../lib');
	require 'JawnOS/Domain/Dns.pm';
	my $rows = defined $opts->{'rows_json'} ? load_rows_json($opts->{'rows_json'}) : roster_rows(db_path());
	my $zone = subs::house_dns_zone_build($rows, { ttl => 60 });
	my $snapshot = subs::house_dns_zone_snapshot($zone);
	return (1, 'the zone snapshot would be empty') unless length $snapshot && $snapshot =~ /^name /m;
	my $zone_file = $opts->{'zone_file'} || zone_file_path();
	my $zone_dir = File::Basename::dirname($zone_file);
	make_path($zone_dir, { mode => 0700 }) if length $zone_dir && !-d $zone_dir;
	write_atomic($zone_file, $snapshot) or return (1, 'cannot write the zone file: ' . ($! || 'rename failed'));
	my $status = subs::house_dns_status_row($zone, {
		port     => $opts->{'port'} || 53,
		upstream => $opts->{'upstream'} || 'none',
		daemon   => 'published',
		dropped  => 0,
	});
	my $status_file = $opts->{'status_file'} || status_file_path();
	write_atomic($status_file, $JSON->encode($status)) or return (1, 'cannot write the status file: ' . ($! || 'rename failed'));
	return (0, sprintf('published zone %s names=%d clients=%d digest=%s', $status->{'zone'}, $status->{'names'}, $status->{'clients'}, substr($status->{'digest'}, 0, 12)));
}

sub check {
	my ($opts) = @_;
	my $zone_file = $opts->{'zone_file'} || zone_file_path();
	my $status_file = $opts->{'status_file'} || status_file_path();
	my $zone_ok = -f $zone_file && -r _;
	my $zone_names = 0;
	if ($zone_ok) {
		open(my $fh, '<:raw', $zone_file);
		if ($fh) {
			while (my $line = <$fh>) {
				$zone_names++ if $line =~ /^name /;
			}
			close $fh;
		}
	}
	my $status_ok = 0;
	if (-f $status_file && -r _) {
		open(my $sh, '<:raw', $status_file);
		if ($sh) {
			my $raw = '';
			read($sh, $raw, 65536);
			close $sh;
			my $data = eval { $JSON->decode($raw) };
			$status_ok = ref $data eq 'HASH' ? 1 : 0;
		}
	}
	print "zone_file=$zone_file", ($zone_ok ? " present names=$zone_names" : ' absent'), "\n";
	print "status_file=$status_file", ($status_ok ? ' present' : ' absent'), "\n";
	print 'policy: zone=house.internal guest=refused blackout=clean_fail_resolve_by_address', "\n";
	return $zone_ok && $status_ok ? 0 : 1;
}

my %opt = (mode => '');
my @args = @ARGV;
while (@args) {
	my $arg = shift @args;
	if ($arg eq '--publish') {
		$opt{'mode'} = 'publish';
	} elsif ($arg eq '--check') {
		$opt{'mode'} = 'check';
	} elsif ($arg eq '--rows-json') {
		$opt{'rows_json'} = shift @args;
	} elsif ($arg eq '--zone-file') {
		$opt{'zone_file'} = shift @args;
	} elsif ($arg eq '--status-file') {
		$opt{'status_file'} = shift @args;
	} elsif ($arg eq '--upstream') {
		$opt{'upstream'} = shift @args;
	} elsif ($arg eq '--port') {
		$opt{'port'} = shift @args;
	} elsif ($arg eq '--help' || $arg eq '-h') {
		print "usage: jawnos_dns_resolver.pl --publish|--check [--rows-json FILE] [--zone-file PATH] [--status-file PATH] [--upstream ADDR:PORT] [--port N]\n";
		exit 0;
	} else {
		print STDERR "jawnos_dns_resolver: unknown argument `$arg`\n";
		exit 2;
	}
}
if ($opt{'mode'} eq 'publish') {
	my ($code, $message) = publish(\%opt);
	print "$message\n";
	exit $code;
}
if ($opt{'mode'} eq 'check') {
	exit check(\%opt);
}
print STDERR "jawnos_dns_resolver: --publish or --check is required\n";
exit 2;

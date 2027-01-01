#!/usr/bin/perl

# Resolve the pooled-VFS migration import roots for the read-only content-hash
# scanner (job 00001151, docs/jawnql.md decision 25 "Migration design",
# 00001142).
#
#   perl scripts/jawnql_vfs_import.pl --plan [--json] [--archive-dir NAME=PATH ...]
#        [--location LOC=PATH ...] [--shunned MACHINE ...] [--db PATH]
#   perl scripts/jawnql_vfs_import.pl [--bin PATH] ... (runs the scanner)
#
# Roots come from --archive-dir (an archive_dir machine root; expanded into its
# existing location subfolders music/download/photo/document/video/scan/rec),
# --location (a device file-location folder) and, with --db PATH (a read-only
# copy), the opted-in remote_machines rows (blank archive_dir = never scanned).
# A shunned machine (decision 21) is refused: its roots never reach the
# scanner. The scanner binary is engine/target/release/examples/vfs_import_scan
# (or $JAWNOS_VFS_IMPORT_BIN / --bin); build it with
# `cargo build -p jawnql-chunk --example vfs_import_scan --release`.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my @LOCATION_TYPES = qw(music download photo document video scan rec);
my @archive_dirs;
my @locations;
my @shunned;
my ($plan, $json, $db, $bin, $checkpoint, $resume, $checkpoint_every, $compression, $help);

GetOptions(
	'plan'             => \$plan,
	'json'             => \$json,
	'db=s'             => \$db,
	'bin=s'            => \$bin,
	'archive-dir=s'    => sub { push @archive_dirs, $_[1] },
	'location=s'       => sub { push @locations, $_[1] },
	'shunned=s'        => sub { push @shunned, $_[1] },
	'checkpoint=s'     => \$checkpoint,
	'resume'           => \$resume,
	'checkpoint-every=s' => \$checkpoint_every,
	'compression=s'    => \$compression,
	'help'             => \$help,
) or usage(2);
usage(0) if $help;

my $ROOT = abs_path("$FindBin::Bin/..");
chdir $ROOT or die "cannot chdir to $ROOT: $!\n";

sub usage {
	my ($code) = @_;
	print STDERR "usage: perl scripts/jawnql_vfs_import.pl --plan [--json] [--archive-dir NAME=PATH] [--location LOC=PATH] [--shunned MACHINE] [--db PATH]\n";
	exit $code;
}

my %shunned = map { $_ => 1 } @shunned;

# --db PATH: archived machines that opted in (archive_dir set). Read-only: the
# connection runs under PRAGMA query_only = ON.
if (defined $db && length $db) {
	require JawnOS::DB;
	my $adapter = eval { JawnOS::DB->new(dbfile => $db) };
	if ($adapter) {
		my $dbh = eval { $adapter->dbh };
		if ($dbh) {
			eval { $dbh->do('PRAGMA query_only = ON') };
			my $rows = eval { $adapter->query("SELECT name, archive_dir FROM remote_machines WHERE archive_dir IS NOT NULL AND archive_dir <> ''")->hashes->to_array };
			if ($rows && ref $rows eq 'ARRAY') {
				for my $row (@$rows) {
					next unless ref $row eq 'HASH';
					my $name = $row->{'name'} // '';
					my $dir  = $row->{'archive_dir'} // '';
					next unless length $name && length $dir;
					push @archive_dirs, "$name=$dir";
				}
			}
			eval { $dbh->disconnect };
		}
	}
	else {
		print STDERR "jawnql_vfs_import: cannot open --db $db: $@\n";
	}
}

my @roots;
my @refused;
my @args;

for my $spec (@archive_dirs) {
	my ($machine, $base) = split /=/, $spec, 2;
	next unless defined $base && length $base;
	if ($shunned{$machine}) {
		push @refused, { machine => $machine, location => '*', path => $base,
			error => "shunned machine $machine: import refused (decision 21)" };
		next;
	}
	my @found;
	for my $loc (@LOCATION_TYPES) {
		my $sub = "$base/$loc";
		if (-d $sub) {
			push @found, { machine => $machine, location => $loc, path => $sub };
		}
	}
	if (!@found) {
		# No location subfolder: the archive root itself is the opt-in; the
		# scanner expands it the same way, so pass it through only when it exists.
		if (-d $base) {
			push @found, { machine => $machine, location => '*', path => $base };
		}
		else {
			print STDERR "jawnql_vfs_import: skipping $machine archive_dir $base (not present)\n";
		}
	}
	push @roots, @found;
	push @args, ('--archive-dir', "$machine=$base");
}

for my $spec (@locations) {
	my ($loc, $path) = split /=/, $spec, 2;
	next unless defined $loc && length $loc;
	next unless defined $path && length $path;
	next unless -d $path;
	push @roots, { machine => 'local', location => $loc, path => $path };
	push @args, ('--location', "$loc=$path");
}

push @args, ('--shunned', $_) for @shunned;
push @args, ('--checkpoint', $checkpoint) if defined $checkpoint && length $checkpoint;
push @args, '--resume' if $resume;
push @args, ('--checkpoint-every', $checkpoint_every) if defined $checkpoint_every && length $checkpoint_every;
push @args, ('--compression', $compression) if defined $compression && length $compression;

my $doc = {
	schema    => 'jawnql-vfs-import-plan/1',
	roots     => \@roots,
	shunned   => [ sort keys %shunned ],
	refused   => \@refused,
	scanner   => [ '--measure' ],  # replaced below for a real run
	scanner_args => \@args,
};
$doc->{scanner} = [ @args ];

if ($plan || $json) {
	my $enc = JSON::PP->new->canonical(1)->pretty(1);
	print $enc->encode($doc);
	exit 0;
}

my $exe = $bin || $ENV{'JAWNOS_VFS_IMPORT_BIN'} || "$ROOT/engine/target/release/examples/vfs_import_scan";
if (!-x $exe) {
	print STDERR "jawnql_vfs_import: scanner binary $exe is missing; build it with: cargo build -p jawnql-chunk --example vfs_import_scan --release\n";
	exit 3;
}
exec $exe, @args;
die "jawnql_vfs_import: cannot exec $exe: $!\n";

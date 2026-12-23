#!/usr/bin/perl
#
# Resolve a JawnOS peer by signatorial (or hostname/fqdn) and dial its current
# address. The roster is database/jawnos.db's remote_machines table; a row's
# `ip` may change, while its `signatorial`, `fqdn` and `tailnet_ip` stay with
# the machine. The address picked is the row's fqdn when it resolves, then its
# tailnet_ip, its ip, and the literal addresses it advertises in `network`.
#
#   perl scripts/remote_machine.pl list
#   perl scripts/remote_machine.pl resolve laptop
#   perl scripts/remote_machine.pl resolve laptop --json
#   perl scripts/remote_machine.pl ssh laptop 'hostname'
#   perl scripts/remote_machine.pl ssh table -- 'systemctl --user status jawn'
#
# `resolve --print target` prints user@address for scp/rsync; `--print address`
# prints only the resolved host. The roster lives beside the checkout; when the
# script runs from a worktree or ~/.local/bin it finds ~/jawnos/database.
# Read-only: it never writes the database or starts a connection while
# resolving. `ssh` execs ssh in place (use --dry-run to print the command).
# User, port and key come from a matching ~/.ssh/config Host block when there
# is one, else from the row's data.ssh_port and the usual jawnos keys.

use strict;
use warnings;
use utf8;

# A GUI or non-login shell does not source ~/.zshrc, so find the user's
# local::lib the way ./jawn does before DBI/JSON modules are loaded.
BEGIN {
	my $home = $ENV{'HOME'};
	$home = eval { (getpwuid $<)[7] } if !defined $home || !length $home;
	$home = '' unless defined $home;
	my $base = "$home/perl5/lib/perl5";
	if ($base =~ m{/} && -d $base) {
		my @dirs = ($base);
		if (opendir(my $dh, $base)) {
			for my $entry (sort readdir $dh) {
				next if $entry eq '.' || $entry eq '..';
				my $dir = "$base/$entry";
				push @dirs, $dir if -d $dir && $entry =~ /^(?:\d+\.\d+|.*-linux-.*)$/;
			}
			closedir $dh;
		}
		my %in_inc = map { $_ => 1 } @INC;
		unshift @INC, grep { !$in_inc{$_} } @dirs;
		my $sep = $^O eq 'MSWin32' ? ';' : ':';
		my $lib = join $sep, @dirs;
		$ENV{'PERL5LIB'} = $ENV{'PERL5LIB'} ? "$lib$sep$ENV{'PERL5LIB'}" : $lib;
	}
}

use Cwd qw(abs_path);
use File::Basename qw(dirname);
use FindBin ();
use Getopt::Long qw(GetOptionsFromArray);
use JSON::PP ();
use DBI ();

my $JSON = JSON::PP->new->canonical(1);

sub usage {
	print <<'USAGE';
usage: perl scripts/remote_machine.pl <command> [options] <machine>

  list                         list remote_machines rows and current addresses
  resolve <machine>            print the resolved address and ssh details
  ssh <machine> [-- cmd...]    resolve, then exec ssh to the current address

Options:
  --db PATH          live database (default: ~/jawnos/database/jawnos.db)
  --json             machine-readable output for list/resolve
  --print FIELD      resolve: target, address, host, source, user, port,
                     identity, signatorial, hostname, fqdn
  --user USER        override the SSH user
  --port PORT        override the SSH port
  --identity PATH    override the SSH private key
  --address HOST     override the resolved address
  --ssh-config FILE  read Host blocks from FILE (default: ~/.ssh/config)
  --ssh-command PROG use PROG instead of ssh
  --dry-run          ssh: print the command instead of running it
  --interactive      ssh: do not force BatchMode=yes
  --help             this text

<machine> is a signatorial, hostname, fqdn, uuid or advertised address. An
exact signatorial/uuid/name wins; an ambiguous term is refused with candidates.
USAGE
}

sub fail {
	my ($why, $code) = @_;
	$why = 'could not resolve the machine' unless defined $why && length $why;
	print STDERR "remote_machine.pl: $why\n";
	exit(defined $code ? $code : 1);
}

sub trim {
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/^\s+|\s+$//g;
	return $value;
}

sub usable_host {
	my ($host) = @_;
	$host = trim($host);
	return '' unless length $host;
	return $host if $host =~ /^[A-Za-z0-9._-]{1,255}$/;
	return $host if $host =~ /^[0-9A-Fa-f:.]+$/ && $host =~ /:/;
	return '';
}

sub host_resolves {
	my ($host) = @_;
	$host = trim($host);
	return 0 unless length $host;
	return 1 if $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
	my @lookup = gethostbyname($host);
	return (defined $lookup[0] && length $lookup[0]) ? 1 : 0;
}

sub root_dir {
	return abs_path("$FindBin::Bin/..") || '';
}

sub in_worktree {
	my $root = root_dir();
	return ($root =~ m{/\.worktrees/[^/]+$}) ? 1 : 0;
}

sub candidate_db_paths {
	my @out;
	my $home = $ENV{'HOME'} // '';
	my $root = root_dir();
	if ($home ne '' && in_worktree()) {
		push @out, "$home/jawnos/database/jawnos.db";
	}
	push @out, "$root/database/jawnos.db" if $root ne '';
	if ($home ne '' && !in_worktree()) {
		push @out, "$home/jawnos/database/jawnos.db";
	}
	push @out, 'database/jawnos.db';
	my %seen;
	return grep { length $_ && !$seen{$_}++ } @out;
}

sub find_db {
	my ($given) = @_;
	if (defined $given && length $given) {
		fail("database not found: $given") unless -f $given;
		return $given;
	}
	if (defined $ENV{'JAWNOS_DB'} && length $ENV{'JAWNOS_DB'}) {
		fail("database not found: $ENV{'JAWNOS_DB'}") unless -f $ENV{'JAWNOS_DB'};
		return $ENV{'JAWNOS_DB'};
	}
	foreach my $path ( candidate_db_paths() ) {
		return $path if -f $path;
	}
	fail('no database/jawnos.db found; pass --db PATH');
}

sub decode_hash {
	my ($raw) = @_;
	return {} unless defined $raw && length $raw;
	my $value = eval { $JSON->decode($raw) };
	return ref $value eq 'HASH' ? $value : {};
}

sub normalize_row {
	my ($raw) = @_;
	my %row = %{$raw || {}};
	$row{'_data'} = decode_hash($row{'data'});
	$row{'_network'} = decode_hash($row{'network'});
	my @named = grep { defined $_ && length $_ } map { $row{$_} } qw/uuid signatorial hostname fqdn/;
	my @addresses = grep { defined $_ && length $_ } map { $row{$_} } qw/ip tailnet_ip/;
	my $network = $row{'_network'};
	foreach my $nic ( sort keys %{$network} ) {
		my $entry = $network->{$nic};
		push @addresses, $entry->{'ip'} if ref $entry eq 'HASH' && defined $entry->{'ip'} && length $entry->{'ip'};
	}
	$row{'_names'} = [ @named ];
	$row{'_addresses'} = [ @addresses ];
	$row{'_match_all'} = [ @named, @addresses ];
	return \%row;
}

sub load_rows {
	my ($db) = @_;
	my $handle = eval {
		DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 })
	};
	fail('cannot open database: ' . ($@ // 'unknown error')) unless $handle;
	my $rows = eval {
		my $sth = $handle->prepare('SELECT * FROM remote_machines');
		$sth->execute;
		my @out;
		while (my $raw = $sth->fetchrow_hashref) {
			push @out, normalize_row($raw);
		}
		$sth->finish;
		\@out;
	};
	my $error = $@;
	$handle->disconnect if $handle;
	fail('cannot read remote_machines: ' . ($error // 'unknown error')) unless $rows;
	return $rows;
}

sub candidate_label {
	my ($row) = @_;
	my $hostname = trim($row->{'hostname'});
	my $where = trim($row->{'fqdn'}) || trim($row->{'ip'}) || trim($row->{'tailnet_ip'}) || '?';
	my $sig = trim($row->{'signatorial'}) || '?';
	return ($hostname ne '' ? "$hostname " : '') . "$where [$sig]";
}

sub match_rows {
	my ($term, $rows) = @_;
	my $want = lc trim($term);
	return ([], 'no machine named') unless length $want;
	my @exact = grep {
		my $row = $_;
		grep { defined $_ && lc($_) eq $want } @{$row->{'_match_all'}};
	} @{$rows || []};
	my @match = @exact;
	unless (@match) {
		@match = grep {
			my $row = $_;
			grep { defined $_ && lc($_) =~ /\Q$want\E/ } @{$row->{'_names'}};
		} @{$rows || []};
	}
	return ([], 'no machine matches "' . trim($term) . '"') unless @match;
	if (@match > 1) {
		my @labels = map { candidate_label($_) } @match;
		return ([], 'that matches more than one machine: ' . join(', ', @labels));
	}
	return (\@match, '');
}

sub expand_tilde {
	my ($path) = @_;
	$path = trim($path);
	return '' unless length $path;
	my $home = $ENV{'HOME'} // '';
	$path =~ s{^~/}{$home/} if $home ne '' && $path =~ m{^~/};
	return $path;
}

sub config_ssh_port {
	my @paths;
	my $home = $ENV{'HOME'} // '';
	my $root = root_dir();
	push @paths, "$home/jawnos/config.json" if $home ne '';
	push @paths, "$root/config.json" if $root ne '';
	push @paths, 'config.json';
	my %seen;
	foreach my $path ( grep { !$seen{$_}++ } @paths ) {
		next unless -f $path;
		open(my $fh, '<', $path) or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $config = eval { $JSON->decode($raw // '{}') };
		next unless ref $config eq 'HASH';
		my $port = $config->{'ssh_port'};
		return $port if defined $port && $port =~ /^\d{1,5}$/ && $port > 0 && $port < 65536;
	}
	return 8022;
}

sub ssh_config_block {
	my ($row, $opts) = @_;
	my $path = $opts->{'ssh_config'} || (($ENV{'HOME'} // '') . '/.ssh/config');
	return {} unless length $path && -f $path;
	open(my $fh, '<', $path) or return {};
	my (@blocks, $current);
	while (my $line = <$fh>) {
		$line =~ s/#.*//;
		$line =~ s/^\s+|\s+$//g;
		next unless length $line;
		my ($key, $value) = split /\s+/, $line, 2;
		next unless defined $value;
		if (lc($key) eq 'host') {
			push @blocks, $current if $current;
			$current = { patterns => [ split /\s+/, $value ] };
		}
		elsif ($current) {
			my $k = lc($key);
			$current->{$k} = $value if $k =~ /^(?:hostname|user|port|identityfile)$/;
		}
	}
	push @blocks, $current if $current;
	close $fh;

	my $hostname = lc trim($row->{'hostname'});
	my $fqdn = lc trim($row->{'fqdn'});
	my @literals = grep { length $_ } map { lc trim($_) } ($row->{'ip'}, $row->{'tailnet_ip'}, $row->{'fqdn'});
	my @matches;
	my $index = 0;
	foreach my $block (@blocks) {
		my $score = 0;
		foreach my $pattern (@{ $block->{'patterns'} || [] }) {
			next if $pattern =~ /[*?]/;
			my $p = lc $pattern;
			if ($hostname ne '' && $p eq $hostname) { $score = 3; last; }
			if ($fqdn ne '' && $p eq $fqdn) { $score = 3; last; }
			if ($hostname ne '' && $p =~ /(?:^|-)\Q$hostname\E$/) { $score = 2; last; }
		}
		if (!$score && defined $block->{'hostname'} && length $block->{'hostname'}) {
			my $block_host = lc trim($block->{'hostname'});
			$score = 1 if grep { $_ eq $block_host } @literals;
		}
		push @matches, [ $score, $index++, $block ] if $score;
	}
	@matches = sort { $b->[0] <=> $a->[0] || $a->[1] <=> $b->[1] } @matches;
	return @matches ? $matches[0][2] : {};
}

sub pick_address {
	my ($row, $opts) = @_;
	my $override = usable_host($opts->{'address'});
	return ($override, 'override') if length $override;

	my $fqdn = usable_host($row->{'fqdn'});
	if (length $fqdn && host_resolves($fqdn)) {
		return ($fqdn, 'fqdn');
	}
	my $tailnet = usable_host($row->{'tailnet_ip'});
	return ($tailnet, 'tailnet_ip') if length $tailnet;
	my $ip = usable_host($row->{'ip'});
	return ($ip, 'ip') if length $ip;

	my @lan;
	my $network = ref $row->{'_network'} eq 'HASH' ? $row->{'_network'} : {};
	foreach my $nic ( sort keys %{$network} ) {
		my $entry = $network->{$nic};
		next unless ref $entry eq 'HASH';
		my $host = usable_host($entry->{'ip'});
		next unless length $host;
		next if $host =~ /^127\./ || $host eq '0.0.0.0' || $host eq '::1';
		push @lan, [ $host, 'lan:' . $nic ];
	}
	return @{$lan[0]} if @lan;
	return ($fqdn, 'fqdn-unresolved') if length $fqdn;
	return ('', '');
}

sub default_identity {
	my $home = $ENV{'HOME'} // '';
	return '' unless $home ne '';
	foreach my $name (qw/id_ed25519 id_ed25519_github id_ed25519_junderground/) {
		my $path = "$home/.ssh/$name";
		return $path if -f $path;
	}
	return '';
}

sub resolve_machine {
	my ($row, $opts) = @_;
	my ($address, $source) = pick_address($row, $opts);
	fail('the row for ' . candidate_label($row) . ' has no address and no fqdn')
		unless length $address;
	my $data = $row->{'_data'} || {};
	my $block = ssh_config_block($row, $opts);
	my $user = trim($opts->{'user'});
	$user = trim($block->{'user'}) if !length $user;
	$user = trim($data->{'ssh_user'}) if !length $user;
	$user = 'jawn' if !length $user;
	my $port = trim($opts->{'port'});
	if (!length $port) {
		my $row_port = $data->{'ssh_port'};
		$port = $row_port if defined $row_port && "$row_port" =~ /^\d{1,5}$/ && $row_port > 0 && $row_port < 65536;
	}
	$port = trim($block->{'port'}) if !length $port;
	$port = config_ssh_port() if !length $port;
	my $identity = expand_tilde(trim($opts->{'identity'}));
	if (!length $identity && defined $block->{'identityfile'}) {
		my $candidate = expand_tilde($block->{'identityfile'});
		$identity = $candidate if length $candidate && -f $candidate;
	}
	$identity = default_identity() if !length $identity;
	my $target = "$user\@$address";
	return {
		ok => JSON::PP::true,
		signatorial => trim($row->{'signatorial'}),
		hostname => trim($row->{'hostname'}),
		uuid => trim($row->{'uuid'}),
		fqdn => trim($row->{'fqdn'}),
		tailnet_ip => trim($row->{'tailnet_ip'}),
		ip => trim($row->{'ip'}),
		device => trim($row->{'device'}),
		status => trim($row->{'status'}),
		address => $address,
		source => $source,
		user => $user,
		port => $port,
		identity => $identity,
		target => $target,
	};
}

sub quote_arg {
	my ($arg) = @_;
	$arg = '' unless defined $arg;
	return $arg if length $arg && $arg =~ m{^[A-Za-z0-9_@%+=:,./-]+$};
	$arg =~ s/'/'"'"'/g;
	return "'$arg'";
}

sub shell_line {
	return join ' ', map { quote_arg($_) } @_;
}

my @args = @ARGV;
if (!@args || $args[0] eq '--help' || $args[0] eq '-h') {
	usage();
	exit(@args ? 0 : 2);
}
my $mode = 'resolve';
if ($args[0] =~ /^(?:list|resolve|ssh)$/) {
	$mode = shift @args;
}

my %opts = ( ssh_command => 'ssh' );
if ($mode eq 'ssh') {
	# For ssh, consume this script's options until the machine name; everything
	# after the machine (or after --) belongs to ssh itself.
	my @rest;
	while (@args) {
		my $arg = shift @args;
		if ($arg eq '--') { push @rest, @args; last; }
		if ($arg =~ /^--(db|user|port|identity|address|ssh-config|ssh-command)=(.*)$/) {
			my %map = map { $_ => 1 } qw/db user port identity address ssh-config ssh-command/;
			my $key = $1;
			$opts{$key} = $2 if $map{$key};
			next;
		}
		if ($arg =~ /^--(json|dry-run|interactive)$/) { $opts{ $1 eq 'dry-run' ? 'dry_run' : $1 } = 1; next; }
		if ($arg =~ /^--(db|user|port|identity|address|ssh-config|ssh-command)$/) {
			my $key = $1;
			my $value = @args ? shift @args : '';
			$opts{$key} = $value;
			next;
		}
		if ($arg =~ /^-/ && !defined $opts{'machine'}) {
			# An ssh flag before the machine: pass it through and stop parsing ours.
			push @rest, $arg, @args;
			last;
		}
		$opts{'machine'} = $arg;
		push @rest, @args;
		last;
	}
	# Allow this script's long options after the machine name too, up to the
	# first ssh argument or the `--` separator.
	while (@rest) {
		my $arg = $rest[0];
		if ($arg eq '--') { shift @rest; last; }
		if ($arg =~ /^--(json|dry-run|interactive)$/) {
			shift @rest;
			$opts{ $1 eq 'dry-run' ? 'dry_run' : $1 } = 1;
			next;
		}
		if ($arg =~ /^--(db|user|port|identity|address|ssh-config|ssh-command)=(.*)$/) {
			shift @rest;
			$opts{$1} = $2;
			next;
		}
		if ($arg =~ /^--(db|user|port|identity|address|ssh-config|ssh-command)$/ && @rest > 1) {
			shift @rest;
			$opts{$1} = shift @rest;
			next;
		}
		last;
	}
	$opts{'ssh_args'} = \@rest;
}
else {
	my $print;
	GetOptionsFromArray(\@args,
		'db=s' => \$opts{'db'},
		'json' => \$opts{'json'},
		'print=s' => \$print,
		'user=s' => \$opts{'user'},
		'port=s' => \$opts{'port'},
		'identity=s' => \$opts{'identity'},
		'address=s' => \$opts{'address'},
		'ssh-config=s' => \$opts{'ssh_config'},
		'ssh-command=s' => \$opts{'ssh_command'},
		'help|h' => sub { usage(); exit 0 },
	) or fail('bad options; try --help', 2);
	$opts{'print'} = $print if defined $print;
	if ($mode eq 'resolve') {
		$opts{'machine'} = $args[0] if @args;
		fail('resolve needs a machine name or signatorial; try --help', 2) unless defined $opts{'machine'} && length $opts{'machine'};
	}
	elsif ($mode eq 'list') {
		fail('list takes no extra arguments', 2) if @args;
	}
}

my $db = find_db($opts{'db'});
my $rows = load_rows($db);

if ($mode eq 'list') {
	my @out;
	foreach my $row ( @{$rows} ) {
		my ($address, $source) = pick_address($row, {});
		my $data = $row->{'_data'} || {};
		push @out, {
			signatorial => trim($row->{'signatorial'}),
			hostname => trim($row->{'hostname'}),
			uuid => trim($row->{'uuid'}),
			fqdn => trim($row->{'fqdn'}),
			tailnet_ip => trim($row->{'tailnet_ip'}),
			ip => trim($row->{'ip'}),
			address => $address,
			source => $source,
			ssh_port => $data->{'ssh_port'} // '',
			device => trim($row->{'device'}),
			status => trim($row->{'status'}),
			connection => trim($row->{'connection'}),
		};
	}
	if ($opts{'json'}) {
		print $JSON->encode(\@out), "\n";
	}
	else {
		foreach my $row (@out) {
			print join("\t", map { defined $_ ? $_ : '' } @{$row}{qw/signatorial hostname fqdn address source ssh_port status/}), "\n";
		}
	}
	exit 0;
}

my ($matches, $why) = match_rows($opts{'machine'}, $rows);
if ($why ne '') {
	print STDERR "remote_machine.pl: $why\n";
	exit 3;
}
my $row = $matches->[0];
my $resolved = resolve_machine($row, \%opts);

if ($mode eq 'resolve') {
	if ($opts{'print'}) {
		my %fields = (
			target => 'target', address => 'address', host => 'address',
			user => 'user', port => 'port', identity => 'identity',
			source => 'source', signatorial => 'signatorial',
			hostname => 'hostname', fqdn => 'fqdn', uuid => 'uuid',
		);
		my $key = $fields{$opts{'print'}} // '';
		fail('unknown --print field: ' . $opts{'print'}, 2) unless length $key;
		print $resolved->{$key}, "\n";
		exit 0;
	}
	if ($opts{'json'}) {
		print $JSON->encode($resolved), "\n";
		exit 0;
	}
	print "signatorial: $resolved->{'signatorial'}\n";
	print "hostname: $resolved->{'hostname'}\n";
	print "address: $resolved->{'address'}\n";
	print "source: $resolved->{'source'}\n";
	print "user: $resolved->{'user'}\n";
	print "port: $resolved->{'port'}\n";
	print "identity: $resolved->{'identity'}\n" if length $resolved->{'identity'};
	print "target: $resolved->{'target'}\n";
	print "ssh: " . shell_line('ssh', '-p', $resolved->{'port'},
		(length $resolved->{'identity'} ? ('-i', $resolved->{'identity'}) : ()),
		'-o', 'IdentitiesOnly=yes', '-o', 'StrictHostKeyChecking=accept-new',
		$resolved->{'target'}) . "\n";
	exit 0;
}

# ssh mode
my @cmd = ( $opts{'ssh_command'} || 'ssh' );
push @cmd, ('-p', $resolved->{'port'});
push @cmd, ('-i', $resolved->{'identity'}) if length $resolved->{'identity'};
push @cmd, ('-o', 'IdentitiesOnly=yes');
push @cmd, ('-o', 'StrictHostKeyChecking=accept-new');
push @cmd, ('-o', 'BatchMode=yes') unless $opts{'interactive'};
push @cmd, $resolved->{'target'};
push @cmd, @{ $opts{'ssh_args'} || [] };
if ($opts{'dry_run'}) {
	print shell_line(@cmd), "\n";
	exit 0;
}
{
	no warnings 'exec';
	exec { $cmd[0] } @cmd;
}
fail("could not run $cmd[0]: $!");

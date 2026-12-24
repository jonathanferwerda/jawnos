#!/usr/bin/perl
# The apps' forever ticket. Minted once per client (desktop, phone, ...)
# on a machine that holds the house: the printed URL logs that client in, and
# with the "forever" warranty the ticket never expires. The desktop installer
# stores it for the embedded view; the phone opens it once, which is
# what puts the session on the fqdn origin their installed PWA (service worker,
# full screen) lives on. The URL's host is config.json's domain, which the
# house's DNS points at this machine itself - 127.0.0.1 in the laptop's hosts
# file, its own LAN address from the router, its own tailnet address from
# Headscale - so the link carries the wildcard certificate while reaching this
# machine without a VPN. 127.0.0.1 is the fallback when there is no domain.
#
# Idempotent: an active forever ticket for the same client is reused, never
# re-minted (the URL is rebuilt from the row, so a host change is picked up).
# --rotate mints a fresh one, retires the old, and refreshes .shots/ticket.txt
# (0600) when that file names the same client: leaving a retired URL there is
# what makes the desktop's embedded view meet the denial page on its next
# launch, while a phone's rotation must not edit the desktop's fallback.
# --save writes the file regardless, and covers a reused ticket. It is the file
# the desktop's view already reads as its fallback, and an app on this device
# (the Android fork's dashboard) can open the ticket from there without running
# anything.
# --apply stores the URL for the desktop app through `jawnosctl ticket import`
# (piped on stdin; only a masked copy is printed). With a machine
# (`--apply laptop`) it runs the same pipe on that peer over
# scripts/remote_machine.pl, because each machine mints from its own house;
# --rotate, --save and --host travel with it there.
#
#   perl scripts/app_ticket.pl desktop          # print the URL (mint if needed)
#   perl scripts/app_ticket.pl phone --rotate   # mint a fresh one anyway
#   perl scripts/app_ticket.pl phone --save     # and leave it in .shots/ticket.txt
#   perl scripts/app_ticket.pl desktop --host 127.0.0.1 --save   # a loopback origin
#   perl scripts/app_ticket.pl desktop --apply            # store it for this machine's app
#   perl scripts/app_ticket.pl desktop --apply laptop     # mint on the laptop, store it there
use strict;
use warnings;

use FindBin qw($RealBin);
chdir "$RealBin/.." or die "no jawnos dir at $RealBin/..\n";

my $usage = "usage: app_ticket.pl <client> [--host <host>] [--rotate] [--save] [--apply [<machine>]]\n";
my ($client, $host_override, $rotate, $save, $apply, $apply_to) = ('', '', 0, 0, 0, '');
my @positional;
for (my $i = 0; $i < @ARGV; $i++) {
	my $arg = $ARGV[$i];
	if ($arg eq '--host') {
		$host_override = $ARGV[$i + 1] // '';
		$i++;
		die $usage unless length $host_override;
		next;
	}
	if ($arg =~ /^--host=(.*)$/) {
		$host_override = $1;
		die $usage unless length $host_override;
		next;
	}
	if ($arg eq '--rotate') { $rotate = 1; next; }
	if ($arg eq '--save') { $save = 1; next; }
	if ($arg eq '--apply' || $arg =~ /^--apply=(.*)$/) {
		$apply = 1;
		my $machine = $arg =~ /^--apply=(.*)$/ ? $1 : '';
		if (!length $machine && defined $ARGV[$i + 1] && $ARGV[$i + 1] !~ /^-/) {
			$machine = $ARGV[$i + 1];
			$i++;
		}
		if (length $machine && lc($machine) ne 'local') {
			die "app_ticket.pl: --apply machine name is invalid\n"
				unless $machine =~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
			$apply_to = $machine;
		}
		next;
	}
	push @positional, $arg;
}
$client = shift @positional // '';
$client =~ s/[^A-Za-z0-9_-]//g;
die $usage unless $client;
# The URL names a host the ticket's cookie is scoped to. --host pins it for
# one ticket (the desktop's loopback view) without changing config.domain,
# which still names this machine to its peers.
if (length $host_override && $host_override !~ /^[A-Za-z0-9](?:[A-Za-z0-9.\-]*[A-Za-z0-9])?$/) {
	die "app_ticket.pl: --host must be a hostname or IPv4 address\n";
}

sub mask_url {
	my ($url) = @_;
	$url =~ s/([?&]s=).*/$1.../;
	return $url;
}

sub local_jawnosctl {
	my $home = $ENV{'HOME'} // '';
	my $installed = "$home/.local/bin/jawnosctl";
	return $installed if length $home && -x $installed;
	foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
		my $candidate = "$dir/jawnosctl";
		return $candidate if length $dir && -x $candidate;
	}
	return '';
}

# Applying on another machine mints there: each machine holds its own house,
# so a ticket from this box would name the wrong host and row. Run the peer's
# own script and store it there, piping the URL on stdin.
if ($apply && length $apply_to) {
	my $flags = ($rotate ? ' --rotate' : '') . ($save ? ' --save' : '')
		. (length $host_override ? ' --host ' . $host_override : '');
	my $remote = 'cd "$HOME/jawnos" || exit 1; CTL="$HOME/.local/bin/jawnosctl"; '
		. '[ -x "$CTL" ] || CTL=jawnosctl; '
		. 'URL=$(perl scripts/app_ticket.pl ' . $client . $flags . ') || exit 1; '
		. 'printf "%s\n" "$URL" | "$CTL" ticket import';
	my $status = system($^X, "$RealBin/remote_machine.pl", 'ssh', $apply_to, $remote);
	my $code = $status == -1 ? 1 : ($status & 127 ? 128 + ($status & 127) : $status >> 8);
	print "applied on $apply_to\n" if $code == 0;
	exit $code;
}

$ENV{PURPOSE} = '';
eval { require './perl/Manager.pl'; 1 } or die "app_ticket: no house here (config.json?)\n";

my $config = eval { &subs::config_reader() } || {};
my $domain = $config->{'domain'} || '';
my $host = length $host_override ? $host_override : ($domain || '127.0.0.1');
# the live workers get these from the master; a bare script must name them
$ENV{PORT_DOCK} = $ENV{PORT_DOCK} || $config->{'port'} || 3000;
$ENV{PORT_AHOY} = $ENV{PORT_AHOY} || $config->{'working_port'} || 45545;

# The fallback file the desktop reads. A rotation only refreshes it when it
# holds a ticket of the same client; rotating the phone must not put the
# phone's ticket where the desktop looks.
sub fallback_uuid {
	my $path = '.shots/ticket.txt';
	return '' unless -f $path;
	my $body = '';
	if (open(my $fh, '<', $path)) { local $/; $body = <$fh> // ''; close $fh; }
	return $1 if $body =~ m{/box_office/([A-Za-z0-9]+)};
	return '';
}

my $fallback_uuid = &fallback_uuid();
my $fallback_client = '';
if ($fallback_uuid ne '') {
	my $fallback_row = &subs::db_select('tickets', ['name'], { uuid => $fallback_uuid })->hashes->[0];
	$fallback_client = $fallback_row ? ($fallback_row->{'name'} // '') : '';
}

my $row = &subs::db_select('tickets', undef, { project => 'app-ticket', name => $client, status => 'active' })->hashes->[0];
my $url;
my $minted = 0;
if ($row && !$rotate && ($row->{'warranty'} || 0) == &subs::forever_warranty() && $row->{'secret'}) {
	# the URL is rebuilt, not read back: the host is whatever this machine is
	# called today, and only uuid and secret tie the link to the row
	$url = 'https://' . $host . ':' . $ENV{PORT_DOCK} . '/box_office/' . $row->{'uuid'} . '?s=' . $row->{'secret'};
}
else {
	my $data = &Manager::qrcode_generator({
		timestamp => &subs::rightNow(),
		app => 'box_office',
		name => $client,
		privilege => 'citizen',
		project => 'app-ticket',
		# nic names the host when it is the configured domain; without a domain
		# the mint falls back to 127.0.0.1 for this house's own view. --host
		# wins over both, so a loopback desktop ticket keeps its origin.
		host => (length $host_override ? $host_override : undef),
		nic => ($domain || undef),
		db => ($domain ? 0 : 1),
		warranty => 'forever',
		keep_warranty => 1,
	});
	&subs::db_insert('tickets', $data);
	$url = $data->{'url'};
	$minted = 1;
	if ($row) {
		&subs::db_update('tickets', { status => 'rotated' }, { uuid => $row->{'uuid'} });
	}
}
if ($apply) {
	my $ctl = local_jawnosctl();
	die "app_ticket.pl: --apply needs jawnosctl (install the desktop app, or pipe the URL into 'jawnosctl ticket import')\n"
		unless length $ctl;
	open(my $pipe, '|-', $ctl, 'ticket', 'import')
		or die "app_ticket.pl: could not run $ctl: $!\n";
	print $pipe $url, "\n";
	close $pipe;
	die "app_ticket.pl: $ctl ticket import failed\n" unless $? == 0;
	print 'applied ', mask_url($url), "\n";
}
else {
	print $url, "\n";
}

# A rotation refreshes the fallback only when that file names the same client;
# --save still covers a reused ticket and writes it unconditionally.
my $write = $save || ($rotate && $minted && $fallback_client ne '' && lc($fallback_client) eq lc($client));
if ($write) {
	mkdir '.shots' unless -d '.shots';
	my $path = '.shots/ticket.txt';
	if (open(my $fh, '>', $path)) {
		chmod 0600, $path;
		print $fh $url, "\n";
		close $fh;
		print STDERR "saved $path\n";
	}
	else {
		print STDERR "could not write $path: $!\n";
	}
}

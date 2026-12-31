#!/usr/bin/env perl
# tls_issue.pl - obtain or renew the house certificate through DNS-01.
#
#   perl scripts/tls_issue.pl            # issue, or renew if due
#   perl scripts/tls_issue.pl --renew    # the timer's run (same thing, quieter)
#   perl scripts/tls_issue.pl --domain example.com --email me@example.com
#   perl scripts/tls_issue.pl --host --domain dev.example.com
#                                                # this machine's own certificate,
#                                                # no wildcard and no shared key
#   perl scripts/tls_issue.pl --client <uuid>    # pick a DNS entry explicitly
#   perl scripts/tls_issue.pl --check            # read-only expiry report, no ACME
#   perl scripts/tls_issue.pl hook auth|cleanup # certbot's manual hook (internal)
#
# Why DNS-01: a wildcard certificate can only be validated that way, and the
# challenge is a TXT record rather than an inbound connection, so a machine
# behind NAT can renew. certbot owns the ACME exchange; this script only writes
# and removes the record, through the provider configured under
# Configure -> Plat -> DNS, and installs the result where jawn can read it.
#
# No root is needed: certbot keeps its account, certs and logs under
# ~/.jawnos_tls, and the copy into the store's server/ dir is owned by the same
# user.
#
# The certificate goes to the store's server/fullchain.pem and privkey.pem, the
# two paths President.pl already passes to every listener. A changed certificate
# asks for a restart, which is what makes the new one live.

use strict;
use warnings;
use FindBin;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use Fcntl qw(:flock);
use POSIX qw(strftime);

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot find the jawnos root: $!\n";
require './perl/subroutines.pl';
require './perl/tls.pl';

$| = 1;

my $self = abs_path($0);
my $base = ($ENV{'HOME'} || '.') . '/.jawnos_tls';
my $certbot = 'certbot';

sub say_status {
	my ($ok, $message) = @_;
	&tls::tls_status_write({
		at      => strftime('%Y-%m-%d %H:%M', localtime),
		ok      => ($ok ? 1 : 0),
		message => $message,
	});
	print(($ok ? 'ok: ' : 'failed: ') . $message . "\n");
}

# ---- certbot's manual hook -------------------------------------------------
# CERTBOT_DOMAIN is the base name even for a wildcard, so the record is the same
# _acme-challenge.<domain> for the apex and for *.
if (($ARGV[0] || '') eq 'hook') {
	my $action = $ARGV[1] || 'auth';
	my $domain = $ENV{'CERTBOT_DOMAIN'} || '';
	my $value = $ENV{'CERTBOT_VALIDATION'} || '';
	if (!length $domain || !length $value) {
		print STDERR "tls hook: CERTBOT_DOMAIN/CERTBOT_VALIDATION missing\n";
		exit 1;
	}
	my $client = &tls::dns_client_for($domain);
	if (!$client) {
		print STDERR "tls hook: no DNS credential covers $domain\n";
		exit 1;
	}
	my ($ok, $message) = &tls::dns_write($client, $domain, $value, ($action eq 'cleanup' ? 1 : 0));
	if (!$ok) {
		print STDERR "tls hook: $message\n";
		exit 1;
	}
	print "tls hook: $action " . &tls::dns_record_name($domain) . ($message ? " ($message)" : '') . "\n";
	if ($action ne 'cleanup') {
		# The record has to be visible before the CA looks. A per-client hint is
		# allowed because a slow provider (GoDaddy especially) is the usual cause
		# of a validation failure.
		my $wait = $client->{'wait'} || 15;
		$wait = 15 unless $wait =~ /^[0-9]{1,3}$/;
		sleep $wait;
	}
	exit 0;
}

# ---- the issuer ------------------------------------------------------------
my $domain = '';
my $email = '';
my $client_uuid = '';
my $manual_ok = 0;
my $host_mode = 0;
my $check_mode = 0;
my $default_out = &subs::server_dir();
my $out_dir = $default_out;
for (my $i = 0; $i < @ARGV; $i++) {
	$domain = $ARGV[$i + 1] if $ARGV[$i] eq '--domain' && defined $ARGV[$i + 1];
	$email = $ARGV[$i + 1] if $ARGV[$i] eq '--email' && defined $ARGV[$i + 1];
	$client_uuid = $ARGV[$i + 1] if $ARGV[$i] eq '--client' && defined $ARGV[$i + 1];
	$out_dir = $ARGV[$i + 1] if $ARGV[$i] eq '--out' && defined $ARGV[$i + 1];
	$manual_ok = 1 if $ARGV[$i] eq '--manual';
	$host_mode = 1 if $ARGV[$i] eq '--host';
	$check_mode = 1 if $ARGV[$i] eq '--check';
}

# Read-only expiry report for the three dated certificates
# (docs/infrastructure-roadmap.md §9): the house wildcard, the VPS apex pair and
# the tailnet control certificate. It never asks ACME, takes the issue lock or
# writes the status file; it exits 1 when a certificate cannot be read or is
# within 14 days, so a missed renewal surfaces before the date.
if ($check_mode) {
	my @checks = (
		{ name => '*.jonathanferwerda.com', role => 'house wildcard', renews => 'jawnos-tls.timer on the house container', path => "$out_dir/fullchain.pem" },
		{ name => 'thejunderground.com', role => 'VPS apex (switch)', renews => 'Caddy on the VPS', host => 'thejunderground.com' },
		{ name => 'headscale.jonferwerda.com', role => 'tailnet control plane', renews => 'headscale-tls-renew.timer on ks5', host => 'headscale.jonferwerda.com' },
	);
	my $bad = 0;
	foreach my $c (@checks) {
		my $raw = '';
		if ($c->{'path'}) {
			if (-f $c->{'path'}) {
				$raw = `openssl x509 -in "$c->{'path'}" -noout -enddate 2>/dev/null`;
			}
		}
		else {
			my $host = $c->{'host'};
			$raw = `timeout 8 openssl s_client -connect '$host:443' -servername '$host' </dev/null 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null`;
		}
		$raw = '' unless defined $raw;
		$raw =~ s/\s+$//;
		my $days = &tls::cert_days_remaining($raw);
		my $label = $c->{'name'} . ' (' . $c->{'role'} . ')';
		if (!defined $days) {
			print "$label: no certificate could be read; renews via $c->{'renews'}\n";
			$bad = 1;
			next;
		}
		(my $when = $raw) =~ s/^\s*notAfter\s*=\s*//i;
		print "$label: expires $when, $days day(s) remaining; renews via $c->{'renews'}\n";
		$bad = 1 if $days < 14;
	}
	exit($bad ? 1 : 0);
}

my $config = eval { &subs::config_reader() } || {};
$config = {} unless ref $config eq 'HASH';
$domain = &subs::house_domain() unless length $domain;
$domain = $config->{'domain'} || '' unless length $domain;
$email = $config->{'email'} || '' unless length $email;

if ($host_mode && !length $domain) {
	&say_status(0, '--host needs a --domain naming this machine (for example dev.example.com)');
	exit 1;
}
if (!length $domain || $domain =~ /^(?:127\.|localhost$|\[|::)/i) {
	&say_status(0, 'config.json has no real domain (it reads "' . ($domain || '') . '")');
	exit 1;
}
if (!length $email || $email !~ /\@/) {
	&say_status(0, 'config.json has no email for the Let\'s Encrypt account');
	exit 1;
}

my $client = &tls::dns_client_for($domain, $client_uuid);
if (!$client) {
	&say_status(0, 'no DNS credential covers ' . $domain . ' - add one under Configure -> Plat -> DNS');
	exit 1;
}
if (($client->{'provider'} || '') eq 'manual' && !$manual_ok) {
	&say_status(0, 'the ' . $domain . ' credential is manual: run with --manual in a terminal to add the record by hand');
	exit 1;
}

# One run at a time: two certbots writing the same record would fight.
make_path($base);
open my $lock, '>', "$base/lock" or die "cannot open the lock: $!\n";
flock($lock, LOCK_EX | LOCK_NB) or do {
	&say_status(0, 'another issue run is already in progress');
	exit 1;
};

make_path("$base/certbot", "$base/work", "$base/log");
# One certificate per machine is the point of --host: a wildcard key copied to
# every machine means any one of them can impersonate the whole domain. The
# lineage name is its own too, so a host run can never rotate the house's
# wildcard by accident.
my $cert_name = 'jawnos';
if ($host_mode) {
	(my $slug = lc $domain) =~ s/[^a-z0-9.-]+/-/g;
	$cert_name = 'host-' . $slug;
}

&say_status(0, 'issuing '
	. ($host_mode ? "a host certificate for $domain" : "the wildcard for $domain")
	. ' via ' . ($client->{'provider'} || '?'));

my @cmd = (
	$certbot, 'certonly',
	'--config-dir', "$base/certbot",
	'--work-dir',   "$base/work",
	'--logs-dir',   "$base/log",
	'--cert-name',  $cert_name,
	'-d', $domain,
	($host_mode ? () : ('-d', '*.' . $domain)),
	'--email', $email,
	'--agree-tos',
	'--non-interactive',
	'--keep-until-expiring',
);

if (($client->{'provider'} || '') eq 'manual') {
	# certbot prompts for the record itself; this path is for a person at a
	# terminal, never for the timer.
	push @cmd, '--manual', '--preferred-challenges', 'dns';
}
else {
	my $manual = &tls::certbot_hook($^X, $self);
	push @cmd,
		'--manual',
		'--preferred-challenges', 'dns',
		'--manual-auth-hook',    $manual->{'hook'} . ' auth',
		'--manual-cleanup-hook', $manual->{'hook'} . ' cleanup';
	push @cmd, '--disable-hook-validation' if $manual->{'disable_validation'};
}

my $rc = system(@cmd);
if ($rc != 0) {
	&say_status(0, 'certbot failed (exit ' . ($rc >> 8) . '); see ' . $base . '/log/letsencrypt.log');
	exit 1;
}

# Install the pair where jawn reads it. Copy rather than link: the live/
# symlinks point into an archive that a future renewal will rotate.
my $live = "$base/certbot/live/$cert_name";
my $full = "$live/fullchain.pem";
my $priv = "$live/privkey.pem";
if (!-e $full || !-e $priv) {
	&say_status(0, 'certbot finished but ' . $full . ' is missing');
	exit 1;
}

make_path($out_dir);
my $before = '';
if (-e "$out_dir/fullchain.pem") {
	open my $bf, '<', "$out_dir/fullchain.pem";
	local $/;
	$before = <$bf> // '';
	close $bf;
}
copy($full, "$out_dir/fullchain.pem") or do { &say_status(0, "cannot copy fullchain: $!"); exit 1; };
copy($priv, "$out_dir/privkey.pem")  or do { &say_status(0, "cannot copy privkey: $!"); exit 1; };
chmod 0600, "$out_dir/fullchain.pem", "$out_dir/privkey.pem";

# A mismatched pair would take every listener down on the next start, so check
# before asking for the restart.
my $pub_cert = `openssl x509 -in "$out_dir/fullchain.pem" -noout -pubkey 2>/dev/null`;
my $pub_key  = `openssl pkey -in "$out_dir/privkey.pem" -pubout 2>/dev/null`;
if (!length $pub_cert || $pub_cert ne $pub_key) {
	&say_status(0, 'the installed certificate and key do not match; the old pair is still on disk');
	exit 1;
}

open my $af, '<', "$out_dir/fullchain.pem";
local $/;
my $after = <$af> // '';
close $af;

if ($after ne $before) {
	my $status = "$ENV{'HOME'}/.president/status";
	my $reason = 'installed a new TLS certificate for ' . $domain;
	if ($out_dir ne $default_out) {
		&say_status(1, 'installed a new certificate for ' . $domain . ' in ' . $out_dir);
	}
	elsif (open my $sf, '>', $status) {
		print $sf 'restart: ' . $reason;
		close $sf;
		&say_status(1, 'installed a new certificate for ' . $domain . '; restart requested');
	}
	else {
		&say_status(1, 'installed a new certificate for ' . $domain . '; restart the house to load it');
	}
}
else {
	&say_status(1, 'certificate for ' . $domain . ' is current (nothing to install)');
}
exit 0;

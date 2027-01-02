#!/usr/bin/env perl
# house_ca.pl - the house's own certificate authority for the peer rail.
#
#   perl scripts/house_ca.pl init
#   perl scripts/house_ca.pl issue --name house --ip 192.0.2.20 --ip 198.51.100.20 \
#        --dns house.jonathanferwerda.com
#   perl scripts/house_ca.pl verify --cert server/peer-fullchain.pem
#   perl scripts/house_ca.pl show
#
# Why a second certificate: the manager's main listener keeps the public
# wildcard, because a browser or the app reaches it by name and must not be told
# to trust a private CA. Peers, however, dial a literal IP on purpose - the
# peer's name is only usable while the tailnet's DNS answers - and a public
# wildcard covers no IP address. So the peer listener (President.pl, main port +
# 6) carries a leaf issued here, with every address the peer may be dialled by
# in its SAN, and every enrolled machine trusts `server/house-ca.pem`.
#
# The CA key never leaves the house and is written 0600. A leaf is issued for a
# named machine and installed as server/peer-fullchain.pem and
# server/peer-privkey.pem on that machine; a machine with no leaf simply keeps
# the old insecure rail, and the probe in subs::peer_tls_port() leaves it alone.
#
# No new dependency: openssl is the same tool the peer signing already uses.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP qw(decode_json);

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "house_ca: cannot find the jawnos root: $!\n";

my $SERVER    = 'server';
my $STORE_DB  = "$root/database/jawnos.db";
# The store decides where the house keeps its TLS material and its database. A
# copied tree that carries only scripts/ (a test fixture) has no lib/, so fall
# back to the old in-tree paths rather than refusing to run.
if (eval { require JawnOS::Platform::Paths; 1 }) {
	$SERVER   = JawnOS::Platform::Paths::server_dir(root => $root);
	$STORE_DB = JawnOS::Platform::Paths::database_dir(root => $root) . '/jawnos.db';
}
my $CA_KEY    = "$SERVER/house-ca.key";
my $CA_CERT   = "$SERVER/house-ca.pem";
my $CA_PREV   = "$SERVER/house-ca-previous.pem";
my $CA_PQ_KEY  = "$SERVER/house-ca-mldsa.key";
my $CA_PQ_CERT = "$SERVER/house-ca-mldsa.pem";
my $CA_PQ_PREV = "$SERVER/house-ca-mldsa-previous.pem";
my $CA_ROOT_KEY  = "$SERVER/house-ca-root.key";
my $CA_ROOT_CERT = "$SERVER/house-ca-root.pem";
my $CA_ROOT_PREV = "$SERVER/house-ca-root-previous.pem";
my $CA_BUNDLE = "$SERVER/house-ca-bundle.pem";
my $LEAF_CERT = "$SERVER/peer-fullchain.pem";
my $LEAF_KEY  = "$SERVER/peer-privkey.pem";
my $CA_DAYS   = 3650;
my $LEAF_DAYS = 825;
# Crypto profile S4 + S7: the house CA holds the classical ECDSA P-384 key
# (secp384r1, SHA-384) that older clients already trust, the ML-DSA-65
# (FIPS 204) CA that signs the ML-DSA-65 leaves, and - slice 7 - the
# higher-margin ML-DSA-87 root CA that signs that ML-DSA-65 CA (CNSA 2.0
# margin at the long-lived root; leaves and per-request signatures stay
# ML-DSA-65 for latency). A CA rotation keeps the outgoing certificate of
# every kind at its *-previous.pem path so verify dual-trusts leaves issued
# before the changeover.
my $CURVE     = 'secp384r1';
my $DIGEST    = 'sha384';
my $PQ_ALG    = 'mldsa65';
my $ROOT_ALG  = 'mldsa87';

$| = 1;

sub usage {
	print STDERR <<'TEXT';
usage: perl scripts/house_ca.pl <command>

  init                      create the house CA (server/house-ca.{key,pem} ECDSA P-384,
                            server/house-ca-root.{key,pem} ML-DSA-87 root and
                            server/house-ca-mldsa.{key,pem} ML-DSA-65 intermediate)
                            --force rotates them, keeping the old cert at house-ca-previous.pem
  issue --name NAME         issue a peer leaf (server/peer-{fullchain,privkey}.pem)
        --pq                  issue an ML-DSA-65 leaf signed by the ML-DSA-65 CA under
                              the ML-DSA-87 root instead (server/peer-pq-{fullchain,privkey}.pem)
        --ip ADDR             an address the peer may be dialled by (repeatable)
        --dns NAME            a name the peer may be dialled by (repeatable)
        --out DIR             where to write the leaf (default: the store's server dir)
        --force               replace an existing leaf
  peer --host NAME          issue the leaf for one remote_machines row
       --all                 issue every row (the local machine is skipped)
       --pq                  issue ML-DSA-65 leaves instead of P-384
       --db PATH             the house database (default: the store's database/jawnos.db)
       --out DIR             staging directory (default server/peers)
  verify --cert FILE        check a leaf against the house CA (ML-DSA-87 root, P-384 or ML-DSA-65 CA) and show its SANs
  show                      print the CA and the installed leaf
  retire-previous           drop the kept previous CAs and end the dual-trust window

The CA keys are never copied anywhere. A peer only needs server/house-ca.pem (or
on the dual-trust bundle, server/house-ca-bundle.pem) to trust the others, and
its own leaf to be trusted.
TEXT
	exit 2;
}

sub fail {
	my ($message) = @_;
	print STDERR "house_ca: $message\n";
	exit 1;
}

sub sh {
	my (@cmd) = @_;
	my $rc = system(@cmd);
	return $rc == 0 ? 1 : 0;
}

sub capture {
	my (@cmd) = @_;
	open(my $fh, '-|', @cmd) or return '';
	local $/;
	my $out = <$fh> // '';
	close $fh;
	return $out;
}

sub valid_ip {
	my ($ip) = @_;
	return 0 unless defined $ip && length $ip;
	if ($ip =~ /^\d{1,3}(?:\.\d{1,3}){3}$/) {
		return 0 if grep { $_ > 255 } split /\./, $ip;
		return 1;
	}
	return 1 if $ip =~ /^[0-9a-fA-F:]+$/ && $ip =~ /:/;
	return 0;
}

sub valid_dns {
	my ($name) = @_;
	return 0 unless defined $name && length $name && length($name) <= 253;
	return $name =~ /^(?:\*\.)?[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$/ ? 1 : 0;
}

# The key is what lets a machine sign; every other machine only needs the
# certificate to verify the leaves. Keep the two apart: a client must be able to
# run verify and show without holding the house's signing key.
sub ca_ready {
	return -s $CA_KEY && -s $CA_CERT;
}

sub ca_cert_ready {
	return -s $CA_CERT;
}

sub ca_fingerprint {
	my ($file) = @_;
	$file = $CA_CERT unless defined $file && length $file;
	return '' unless -s $file;
	my $out = capture('openssl', 'x509', '-in', $file, '-noout', '-fingerprint', "-$DIGEST");
	$out =~ s/^.*=//;
	$out =~ s/\s+$//;
	return $out;
}

# Write the client trust bundle subs::peer_ca_file reads: the ML-DSA-87 root,
# the current P-384 CA and the ML-DSA-65 CA, then the kept previous CA of
# every kind while the dual-trust window lasts.
sub ca_bundle_write {
	my ($with_prev) = @_;
	open(my $bf, '>', $CA_BUNDLE) or fail("cannot write $CA_BUNDLE: $!");
	for my $file ($CA_ROOT_CERT, $CA_CERT, $CA_PQ_CERT, ($with_prev ? ($CA_ROOT_PREV, $CA_PREV, $CA_PQ_PREV) : ())) {
		next unless -s $file;
		open(my $in, '<', $file) or fail("cannot read $file: $!");
		print {$bf} $_ while <$in>;
		close $in;
	}
	close $bf;
	chmod 0644, $CA_BUNDLE;
	return 1;
}

sub cmd_retire_previous {
	my @had = grep { -s } ($CA_PREV, $CA_PQ_PREV, $CA_ROOT_PREV);
	unlink $CA_PREV if -e $CA_PREV;
	unlink $CA_PQ_PREV if -e $CA_PQ_PREV;
	unlink $CA_ROOT_PREV if -e $CA_ROOT_PREV;
	ca_bundle_write(0) if -s $CA_CERT;
	if (@had) {
		print 'removed ', join(' and ', @had), "; the dual-trust window is closed\n";
	} else {
		print "house_ca: no previous CA at $CA_PREV, $CA_PQ_PREV or $CA_ROOT_PREV\n";
	}
	print "$CA_BUNDLE holds the current CAs only\n" if -s $CA_CERT;
	return 0;
}

sub cmd_init {
	my $force = grep { $_ eq '--force' } @ARGV;
	make_path($SERVER);
	# A client holds only the certificate; init there must not quietly mint a
	# second CA and overwrite the one the house signs with.
	if ((-s $CA_CERT || -s $CA_KEY) && !$force) {
		print "house_ca: a CA already exists at $CA_CERT (use --force to replace it)\n";
		return 0;
	}
	# A rotation keeps the outgoing certificate of every CA kind; verify
	# trusts them as second CAs during the dual-trust window (S4/S7) so leaves
	# issued before the changeover still verify.
	my $previous = (-s $CA_CERT) ? 1 : 0;
	if ($previous) {
		copy($CA_CERT, $CA_PREV) or fail("cannot keep the previous CA at $CA_PREV: $!");
		chmod 0644, $CA_PREV;
		if (-s $CA_PQ_CERT) {
			copy($CA_PQ_CERT, $CA_PQ_PREV) or fail("cannot keep the previous ML-DSA-65 CA at $CA_PQ_PREV: $!");
			chmod 0644, $CA_PQ_PREV;
		}
		if (-s $CA_ROOT_CERT) {
			copy($CA_ROOT_CERT, $CA_ROOT_PREV) or fail("cannot keep the previous ML-DSA-87 root CA at $CA_ROOT_PREV: $!");
			chmod 0644, $CA_ROOT_PREV;
		}
	} else {
		# A fresh CA has no window: drop stale previous certificates.
		unlink $CA_PREV if -e $CA_PREV;
		unlink $CA_PQ_PREV if -e $CA_PQ_PREV;
		unlink $CA_ROOT_PREV if -e $CA_ROOT_PREV;
	}
	my $tmp = tempdir(CLEANUP => 1);
	my $key = "$tmp/ca.key";
	my $crt = "$tmp/ca.pem";
	sh('openssl', 'req', '-x509', '-newkey', 'ec',
		'-pkeyopt', "ec_paramgen_curve:$CURVE", '-nodes',
		'-keyout', $key, '-out', $crt,
		'-days', $CA_DAYS,
		'-subj', '/CN=JawnOS House CA/O=JawnOS',
		'-addext', 'basicConstraints=critical,CA:TRUE,pathlen:0',
		'-addext', 'keyUsage=critical,keyCertSign,cRLSign',
		'-addext', 'subjectKeyIdentifier=hash')
		or fail('openssl could not create the CA');
	copy($key, $CA_KEY) or fail("cannot write $CA_KEY: $!");
	copy($crt, $CA_CERT) or fail("cannot write $CA_CERT: $!");
	chmod 0600, $CA_KEY;
	chmod 0644, $CA_CERT;
	# The root key (crypto profile S7): ML-DSA-87 (FIPS 204, CNSA 2.0 margin)
	# signs the ML-DSA-65 CA, so the long-lived root carries the top margin while
	# leaves stay fast ML-DSA-65. ML-DSA signs the message itself: no digest.
	my $rootkey = "$tmp/root.key";
	my $rootcrt = "$tmp/root.pem";
	sh('openssl', 'req', '-x509', '-newkey', $ROOT_ALG, '-nodes',
		'-keyout', $rootkey, '-out', $rootcrt,
		'-days', $CA_DAYS,
		'-subj', '/CN=JawnOS House Root CA ML-DSA-87/O=JawnOS',
		'-addext', 'basicConstraints=critical,CA:TRUE,pathlen:1',
		'-addext', 'keyUsage=critical,keyCertSign,cRLSign',
		'-addext', 'subjectKeyIdentifier=hash')
		or fail('openssl could not create the ML-DSA-87 root CA');
	copy($rootkey, $CA_ROOT_KEY) or fail("cannot write $CA_ROOT_KEY: $!");
	copy($rootcrt, $CA_ROOT_CERT) or fail("cannot write $CA_ROOT_CERT: $!");
	chmod 0600, $CA_ROOT_KEY;
	chmod 0644, $CA_ROOT_CERT;
	# The intermediate CA key: ML-DSA-65 (FIPS 204, OpenSSL 3.5) signed by the
	# ML-DSA-87 root so the same house CA issues ML-DSA-65 leaves while older
	# clients still verify P-384 and pre-S7 ML-DSA-65 leaves.
	my $pqkey = "$tmp/pq.key";
	my $pqcsr = "$tmp/pq.csr";
	my $pqext = "$tmp/pq.ext";
	my $pqcrt = "$tmp/pq.pem";
	open(my $pef, '>', $pqext) or fail("cannot write $pqext: $!");
	print {$pef} "basicConstraints=critical,CA:TRUE,pathlen:0\n";
	print {$pef} "keyUsage=critical,keyCertSign,cRLSign\n";
	print {$pef} "subjectKeyIdentifier=hash\n";
	print {$pef} "authorityKeyIdentifier=keyid,issuer\n";
	close $pef;
	sh('openssl', 'req', '-new', '-newkey', $PQ_ALG, '-nodes',
		'-keyout', $pqkey, '-out', $pqcsr,
		'-subj', '/CN=JawnOS House CA ML-DSA-65/O=JawnOS')
		or fail('openssl could not create the ML-DSA-65 CA request');
	sh('openssl', 'x509', '-req', '-in', $pqcsr,
		'-CA', $rootcrt, '-CAkey', $rootkey, '-CAcreateserial',
		'-days', $CA_DAYS, '-extfile', $pqext, '-out', $pqcrt)
		or fail('openssl could not sign the ML-DSA-65 CA under the ML-DSA-87 root');
	copy($pqkey, $CA_PQ_KEY) or fail("cannot write $CA_PQ_KEY: $!");
	copy($pqcrt, $CA_PQ_CERT) or fail("cannot write $CA_PQ_CERT: $!");
	chmod 0600, $CA_PQ_KEY;
	chmod 0644, $CA_PQ_CERT;
	# The client trust bundle: the current CAs plus the previous ones while the
	# dual-trust window lasts, so every verifier that reads one CA file
	# (subs::peer_ca_file) trusts them all.
	ca_bundle_write($previous ? 1 : 0);
	print "created $CA_ROOT_CERT ($ROOT_ALG root)\n";
	print '  ', $DIGEST, ' ', ca_fingerprint($CA_ROOT_CERT), "\n";
	print "created $CA_CERT ($CURVE)\n";
	print '  ', $DIGEST, ' ', ca_fingerprint($CA_CERT), "\n";
	print "created $CA_PQ_CERT ($PQ_ALG)\n";
	print '  ', $DIGEST, ' ', ca_fingerprint($CA_PQ_CERT), "\n";
	print "  signed by the ML-DSA-87 root CA ($ROOT_ALG)\n";
	print "  previous CA kept at $CA_PREV, $CA_PQ_PREV and $CA_ROOT_PREV for the dual-trust window\n" if $previous;
	print "Keep $CA_KEY, $CA_PQ_KEY and $CA_ROOT_KEY on the house; hand only the certificates to the other machines.\n";
	return 0;
}

# The SANs of a peer come from the row the house already talks to it by.
# `ip` is only where it was last reached, so every advertised address is
# included: the tailnet, the LAN the peer reports in its network map, its
# manager host, a pseudonym and loopback (so a tunnel route still verifies).
# A leaf that omits an address the peer is dialled by makes that listener
# unverifiable, and remote_device_connect then refuses the peer login.
sub peer_row_ips {
	my ($row) = @_;
	my %seen;
	my @ips;
	my @values = ($row->{'ip'}, $row->{'tailnet_ip'}, $row->{'lan_ip'},
		$row->{'vip'}, '127.0.0.1');
	my $manager = $row->{'manager'} // '';
	if ($manager =~ m{^https?://(\[[^\]]+\]|[^/:]+)}) {
		(my $host = $1) =~ s/^\[|\]$//g;
		push @values, $host;
	}
	my $network = eval { decode_json($row->{'network'} || '{}') } || {};
	if (ref $network eq 'HASH') {
		foreach my $nic ( sort keys %{$network} ) {
			my $entry = $network->{$nic};
			next unless ref $entry eq 'HASH';
			push @values, $entry->{'ip'};
			my $m = $entry->{'manager'} // '';
			if ($m =~ m{^https?://(\[[^\]]+\]|[^/:]+)}) {
				(my $host = $1) =~ s/^\[|\]$//g;
				push @values, $host;
			}
		}
	}
	my $pseu = eval { decode_json($row->{'pseudonyms'} || '{}') } || {};
	push @values, $pseu->{'ip'} if ref $pseu eq 'HASH';
	for my $value ( @values ) {
		next unless valid_ip($value) && !$seen{$value}++;
		push @ips, $value;
	}
	return @ips;
}

sub peer_row_dns {
	my ($row) = @_;
	my %seen;
	my @dns;
	my @values = ($row->{'fqdn'}, $row->{'hostname'}, $row->{'domain'});
	my $manager = $row->{'manager'} // '';
	if ($manager =~ m{^https?://(\[[^\]]+\]|[^/:]+)}) { push @values, $1 }
	my $network = eval { decode_json($row->{'network'} || '{}') } || {};
	if (ref $network eq 'HASH') {
		foreach my $nic ( sort keys %{$network} ) {
			my $entry = $network->{$nic};
			next unless ref $entry eq 'HASH';
			my $m = $entry->{'manager'} // '';
			push @values, $1 if $m =~ m{^https?://(\[[^\]]+\]|[^/:]+)};
		}
	}
	for my $value ( @values ) {
		next unless valid_dns($value) && !$seen{lc $value}++;
		push @dns, $value;
	}
	return @dns;
}

sub issue_one {
	my (%a) = @_;
	my $name = $a{'name'} // '';
	my @ip  = @{ ref $a{'ip'}  eq 'ARRAY' ? $a{'ip'}  : [] };
	my @dns = @{ ref $a{'dns'} eq 'ARRAY' ? $a{'dns'} : [] };
	my $out = $a{'out'} // $SERVER;
	my $force = $a{'force'} ? 1 : 0;
	my $pq = $a{'pq'} ? 1 : 0;
	fail('--name is required') unless length $name;
	fail("'$name' is not a usable name") unless $name =~ /^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$/;
	fail('the CA is not initialised; run init first') unless ca_ready();
	for my $raw ( @ip ) { fail("'$raw' is not an IP address") unless valid_ip($raw) }
	for my $raw ( @dns ) { fail("'$raw' is not a DNS name") unless valid_dns($raw) }
	my %ip_seen;
	@ip = grep { !$ip_seen{$_}++ } @ip;
	my %dns_seen;
	@dns = grep { !$dns_seen{lc $_}++ } grep { lc($_) ne lc($name) } @dns;
	fail('give at least one --ip or --dns') unless @ip || @dns;

	my $cert_out = $pq ? "$out/peer-pq-fullchain.pem" : "$out/peer-fullchain.pem";
	my $key_out  = $pq ? "$out/peer-pq-privkey.pem"  : "$out/peer-privkey.pem";
	if ((-e $cert_out || -e $key_out) && !$force) {
		print "house_ca: a peer leaf already exists in $out; kept (use --force to replace it)\n";
		return 0;
	}
	make_path($out);

	my @sans = ('DNS:' . $name);
	push @sans, map { 'IP:' . $_ } @ip;
	push @sans, map { 'DNS:' . $_ } @dns;
	my $tmp = tempdir(CLEANUP => 1);
	my $key = "$tmp/leaf.key";
	my $csr = "$tmp/leaf.csr";
	my $ext = "$tmp/leaf.ext";
	my $leaf = "$tmp/leaf.pem";
	open(my $ef, '>', $ext) or fail("cannot write $ext: $!");
	print {$ef} "basicConstraints=critical,CA:FALSE\n";
	print {$ef} "keyUsage=critical,digitalSignature,keyEncipherment\n";
	print {$ef} "extendedKeyUsage=serverAuth,clientAuth\n";
	print {$ef} 'subjectAltName=' . join(',', @sans) . "\n";
	print {$ef} "subjectKeyIdentifier=hash\n";
	print {$ef} "authorityKeyIdentifier=keyid,issuer\n";
	close $ef;

	my $ca_cert = $pq ? $CA_PQ_CERT : $CA_CERT;
	my $ca_key  = $pq ? $CA_PQ_KEY  : $CA_KEY;
	fail("the ML-DSA-65 CA is not initialised; run init first") if $pq && !(-s $CA_PQ_CERT && -s $CA_PQ_KEY);
	if ($pq) {
		sh('openssl', 'req', '-new', '-newkey', $PQ_ALG, '-nodes',
			'-keyout', $key, '-out', $csr, '-subj', "/CN=$name")
			or fail('openssl could not create the ML-DSA-65 leaf request');
		# ML-DSA signs the message itself (FIPS 204): no digest option.
		sh('openssl', 'x509', '-req', '-in', $csr,
			'-CA', $ca_cert, '-CAkey', $ca_key, '-CAcreateserial',
			'-days', $LEAF_DAYS, '-extfile', $ext, '-out', $leaf)
			or fail('openssl could not sign the ML-DSA-65 leaf');
	} else {
		sh('openssl', 'req', '-new', '-newkey', 'ec',
			'-pkeyopt', "ec_paramgen_curve:$CURVE", '-nodes',
			'-keyout', $key, '-out', $csr, '-subj', "/CN=$name")
			or fail('openssl could not create the leaf request');
		sh('openssl', 'x509', '-req', '-in', $csr,
			'-CA', $ca_cert, '-CAkey', $ca_key, '-CAcreateserial',
			'-days', $LEAF_DAYS, "-$DIGEST", '-extfile', $ext, '-out', $leaf)
			or fail('openssl could not sign the leaf');
	}

	open(my $of, '>', "$tmp/fullchain.pem") or fail("cannot write the chain: $!");
	for my $file ( $leaf, $ca_cert, ($pq && -s $CA_ROOT_CERT ? ($CA_ROOT_CERT) : ()) ) {
		open(my $in, '<', $file) or fail("cannot read $file: $!");
		print {$of} $_ while <$in>;
		close $in;
	}
	close $of;
	copy("$tmp/fullchain.pem", $cert_out) or fail("cannot write $cert_out: $!");
	copy($key, $key_out) or fail("cannot write $key_out: $!");
	chmod 0644, $cert_out;
	chmod 0600, $key_out;

	my $serial = capture('openssl', 'x509', '-in', $leaf, '-noout', '-serial');
	$serial =~ s/^serial=//;
	$serial =~ s/\s+$//;
	print "issued $cert_out for $name", ($pq ? " ($PQ_ALG)" : " ($CURVE)"), "\n";
	print '  sans   ', join(' ', @sans), "\n";
	print "  serial $serial\n";
	print "  install $key_out beside it, mode 0600, then restart the tree\n";
	return 1;
}

sub cmd_issue {
	my @ip = ();
	my @dns = ();
	my $name = '';
	my $out = $SERVER;
	my $force = 0;
	my $pq = 0;
	my @argv = @ARGV;
	while (my $arg = shift @argv) {
		if ($arg eq '--name') { $name = shift @argv // ''; next }
		if ($arg =~ /^--name=(.*)$/) { $name = $1; next }
		if ($arg eq '--ip') { push @ip, shift @argv // ''; next }
		if ($arg =~ /^--ip=(.*)$/) { push @ip, $1; next }
		if ($arg eq '--dns') { push @dns, shift @argv // ''; next }
		if ($arg =~ /^--dns=(.*)$/) { push @dns, $1; next }
		if ($arg eq '--out') { $out = shift @argv // $SERVER; next }
		if ($arg =~ /^--out=(.*)$/) { $out = $1; next }
		if ($arg eq '--force') { $force = 1; next }
		if ($arg eq '--pq') { $pq = 1; next }
	}
	my $issued = issue_one(name => $name, ip => \@ip, dns => \@dns, out => $out, force => $force, pq => $pq);
	fail("a peer leaf already exists in $out (use --force to replace it)") unless $issued;
	return 0;
}

# Issue a leaf for one machine the house already knows, or for the whole roster.
# This is the repeatable form of the rollout: the addresses come from the
# remote_machines row, so a peer moves house and the next run covers the new
# address. The local machine is skipped by --all; its own leaf is server/peer-*.
sub cmd_peer {
	my $host = '';
	my $all = 0;
	my $out = "$SERVER/peers";
	my $db = $STORE_DB;
	my $force = 0;
	my $pq = 0;
	my @argv = @ARGV;
	while (my $arg = shift @argv) {
		if ($arg eq '--host') { $host = shift @argv // ''; next }
		if ($arg =~ /^--host=(.*)$/) { $host = $1; next }
		if ($arg eq '--all') { $all = 1; next }
		if ($arg eq '--out') { $out = shift @argv // $out; next }
		if ($arg =~ /^--out=(.*)$/) { $out = $1; next }
		if ($arg eq '--db') { $db = shift @argv // $db; next }
		if ($arg =~ /^--db=(.*)$/) { $db = $1; next }
		if ($arg eq '--force') { $force = 1; next }
		if ($arg eq '--pq') { $pq = 1; next }
	}
	usage() unless $all || length $host;
	fail('the CA is not initialised; run init first') unless ca_ready();
	fail("no database at $db") unless -f $db;
	require JawnOS::DB;
	my $dbh = eval { JawnOS::DB->new(dbfile => $db)->dbh };
	fail("cannot open $db") unless $dbh;
	my $rows = $all
		? $dbh->selectall_arrayref('select * from remote_machines', { Slice => {} })
		: $dbh->selectall_arrayref('select * from remote_machines where lower(hostname) = lower(?)', { Slice => {} }, $host);
	$dbh->disconnect;
	my @rows = @{ $rows || [] };
	fail('no remote_machines row matches') unless @rows;
	my $local = `hostname`;
	chomp $local;
	my $n = 0;
	for my $row ( @rows ) {
		my $name = $row->{'hostname'} // '';
		next unless length $name;
		next if $all && lc($name) eq lc($local);
		my @ip = peer_row_ips($row);
		my @dns = peer_row_dns($row);
		print "peer $name: ", join(' ', (map { "IP:$_" } @ip), (map { "DNS:$_" } @dns)), "\n";
		issue_one(name => $name, ip => \@ip, dns => \@dns, out => "$out/$name", force => $force, pq => $pq);
		$n++;
	}
	print "house_ca: $n peer leaf(s) under $out\n";
	return 0;
}

sub cmd_verify {
	my $file = $LEAF_CERT;
	my @argv = @ARGV;
	while (my $arg = shift @argv) {
		if ($arg eq '--cert') { $file = shift @argv // ''; next }
		if ($arg =~ /^--cert=(.*)$/) { $file = $1; next }
	}
	return 1 unless -s $file;
	fail("the CA certificate is missing at $CA_CERT") unless ca_cert_ready();
	my $text = do { local $/; open(my $fh, '<', $file) or fail("cannot read $file: $!"); <$fh> };
	my @certs = $text =~ /(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)/sg;
	fail("$file holds no certificate") unless @certs;
	my $first = $certs[0];
	my $tmp = tempdir(CLEANUP => 1);
	open(my $lf, '>', "$tmp/leaf.pem") or fail("cannot write the leaf: $!");
	print {$lf} $first, "\n";
	close $lf;
	# Every other certificate in the file is the untrusted intermediate chain;
	# the ML-DSA-65 CA is an intermediate under the ML-DSA-87 root now, so it may
	# have to come from the house's own store when the file holds only the leaf.
	my @untrusted = @certs[1 .. $#certs];
	for my $extra ( $CA_PQ_CERT, $CA_PQ_PREV ) {
		next unless -s $extra;
		my $t = do { local $/; open(my $fh, '<', $extra) or next; <$fh> };
		for my $c ( $t =~ /(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)/sg ) {
			push @untrusted, $c unless grep { $_ eq $c } @untrusted;
		}
	}
	my @cas = grep { -s } ($CA_ROOT_CERT, $CA_CERT, $CA_PQ_CERT, $CA_PQ_PREV, $CA_ROOT_PREV, $CA_PREV);
	my $ok = 0;
	my $via = '';
	# Dual-trust: the leaf may chain to the ML-DSA-87 root (leaf -> ML-DSA-65 CA
	# -> root), the P-384 CA, or during the rotation window to the previous CA of
	# any kind. -partial_chain lets a trust anchor that is itself an intermediate
	# (an old self-signed ML-DSA-65 CA kept as previous) verify a leaf directly.
	for my $candidate ( @cas ) {
		my $cand_text = do { local $/; open(my $fh, '<', $candidate) or next; <$fh> };
		my $chain_file = "$tmp/untrusted.pem";
		my @extra_chain = grep { my $c = $_; !grep { $_ eq $c } ( $cand_text =~ /(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)/sg ) } @untrusted;
		if (@extra_chain) {
			open(my $uf, '>', $chain_file) or fail("cannot write the untrusted chain: $!");
			print {$uf} "$_\n" for @extra_chain;
			close $uf;
		} elsif (-e $chain_file) {
			unlink $chain_file;
		}
		my @cmd = ('openssl', 'verify', '-partial_chain', '-CAfile', $candidate,
			(@extra_chain ? ('-untrusted', $chain_file) : ()), "$tmp/leaf.pem");
		if (sh(@cmd)) {
			$ok = 1;
			$via = $candidate;
			last;
		}
	}
	my $subject = capture('openssl', 'x509', '-in', "$tmp/leaf.pem", '-noout', '-subject');
	my $issuer  = capture('openssl', 'x509', '-in', "$tmp/leaf.pem", '-noout', '-issuer');
	my $sans    = capture('openssl', 'x509', '-in', "$tmp/leaf.pem", '-noout', '-ext', 'subjectAltName');
	my $notafter = capture('openssl', 'x509', '-in', "$tmp/leaf.pem", '-noout', '-enddate');
	my $xtext   = capture('openssl', 'x509', '-in', "$tmp/leaf.pem", '-noout', '-text');
	my ($keyalg) = $xtext =~ /Public Key Algorithm:\s*([^\n]+)/;
	for ($subject, $issuer, $notafter) { s/\s+$// }
	$sans =~ s/^\s+|\s+$//g;
	$sans =~ s/\n+/, /g;
	if ($ok) {
		if ($via eq $CA_ROOT_CERT) {
			print "ok: the chain verifies against the ML-DSA-87 root CA $CA_ROOT_CERT ($ROOT_ALG) via the ML-DSA-65 CA\n";
		} elsif ($via eq $CA_ROOT_PREV) {
			print "ok: the chain verifies against the previous house CA $via (ML-DSA-87 root, dual-trust window)\n";
		} elsif ($via eq $CA_CERT) {
			print "ok: the chain verifies against $CA_CERT ($CURVE)\n";
		} elsif ($via eq $CA_PQ_CERT) {
			print "ok: the chain verifies against the ML-DSA-65 CA $CA_PQ_CERT ($PQ_ALG)\n";
		} else {
			print "ok: the chain verifies against the previous house CA $via (dual-trust window)\n";
		}
	} else {
		print 'FAILED: the chain does not verify against the house CAs ('
			. join(', ', @cas ? @cas : ($CA_CERT)) . ")\n";
	}
	print '  leaf   ', (defined $keyalg ? $keyalg : 'unknown algorithm'), "\n";
	print "  $subject\n  $issuer\n  $notafter\n  $sans\n";
	return $ok ? 0 : 1;
}

sub cmd_show {
	unless (ca_cert_ready()) {
		print "house_ca: no CA certificate yet ($CA_CERT)\n";
		return 1;
	}
	print "CA   $CA_ROOT_CERT ($ROOT_ALG root)\n";
	print '     ', $DIGEST, ' ', ca_fingerprint($CA_ROOT_CERT), "\n" if -s $CA_ROOT_CERT;
	print "CA   $CA_CERT ($CURVE)\n";
	print '     ', $DIGEST, ' ', ca_fingerprint($CA_CERT), "\n";
	if (-s $CA_PQ_CERT) {
		print "CA   $CA_PQ_CERT ($PQ_ALG)\n";
		print '     ', $DIGEST, ' ', ca_fingerprint($CA_PQ_CERT), "\n";
		print "     signed by the ML-DSA-87 root CA ($ROOT_ALG)\n";
	} else {
		print "CA   $CA_PQ_CERT ($PQ_ALG) missing\n";
	}
	print 'prev ', $CA_ROOT_PREV, (-s $CA_ROOT_PREV ? ' (present, trusted on verify)' : ' (absent)'), "\n";
	print 'prev ', $CA_PREV, (-s $CA_PREV ? ' (present, trusted on verify)' : ' (absent)'), "\n";
	print 'prev ', $CA_PQ_PREV, (-s $CA_PQ_PREV ? ' (present, trusted on verify)' : ' (absent)'), "\n";
	print 'bundle ', $CA_BUNDLE, (-s $CA_BUNDLE ? ' (present, peer trust bundle)' : ' (absent)'), "\n";
	print 'key  ', (-s $CA_KEY && -s $CA_PQ_KEY && -s $CA_ROOT_KEY ? 'present (this machine can issue)' : 'absent (this machine is a client)'), "\n";
	for my $file ( $LEAF_CERT, $LEAF_KEY ) {
		my $state = -e $file ? 'present' : 'missing';
		printf "leaf %-30s %s%s\n", $file, $state,
			(-e $file && $file =~ /privkey/) ? sprintf(' (mode %04o)', (stat($file))[2] & 07777) : '';
	}
	return 0;
}

my $command = shift @ARGV // '';
if ($command eq 'init')   { exit cmd_init() }
if ($command eq 'issue')  { exit cmd_issue() }
if ($command eq 'peer')   { exit cmd_peer() }
if ($command eq 'verify') { exit cmd_verify() }
if ($command eq 'show')   { exit cmd_show() }
if ($command eq 'retire-previous') { exit cmd_retire_previous() }
usage();

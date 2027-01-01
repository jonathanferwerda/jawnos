package JawnOS::Platform::TLS;

# A fresh install has no certificate, and every serving listener is https. The
# house CA issues the real one later (scripts/house_ca.pl, scripts/tls_issue.pl);
# until then a self-signed pair is what lets the TLS listeners bind at all. Issue
# it beside the schema so the existing $certs lookup finds it unchanged.

use strict;
use warnings;

use JawnOS::Platform ();
use JawnOS::Platform::Paths ();

# OpenSSL is a Strawberry tool in C:\Strawberry\c\bin, which is not always on
# PATH; fall back to the copy beside the interpreter.
sub openssl {
	my $path = JawnOS::Platform::tool_path('openssl');
	return $path if $path;
	my $perl = $^X;
	if ($perl =~ m{^(.*?)[/\\]perl[/\\]bin[/\\]perl(?:\.exe)?$}i) {
		my $candidate = "$1/c/bin/openssl.exe";
		return $candidate if -f $candidate;
	}
	return undef;
}

sub ensure_local_cert {
	my (%opt) = @_;
	my $dir  = $opt{'dir'}  || JawnOS::Platform::Paths::server_dir();
	my $cert = $opt{'cert'} || "$dir/fullchain.pem";
	my $key  = $opt{'key'}  || "$dir/privkey.pem";
	return { cert => $cert, key => $key, created => 0 }
		if -e $cert && -s $cert > 100 && -e $key && -s $key > 100;

	my $openssl = $opt{'openssl'} || &openssl();
	return { cert => $cert, key => $key, created => 0, error => 'openssl is not available' }
		unless $openssl;

	require File::Path;
	File::Path::make_path($dir) unless -d $dir;

	my $days = $opt{'days'} || 3650;
	my $cn   = $opt{'common_name'} || 'jawnos-local';
	$cn =~ s/[^A-Za-z0-9._-]+/-/g;
	# Strawberry's openssl is a relocated build: its compiled-in config path
	# (Z:/extlib/.../openssl.cnf) does not exist, so `req` has to be given one.
	my $conf = $opt{'config'} || "$dir/.local-openssl.cnf";
	open(my $cfh, '>', $conf) or
		return { cert => $cert, key => $key, created => 0, error => "cannot write $conf: $!" };
	print {$cfh} <<"CNF";
[req]
distinguished_name = dn
x509_extensions = v3
prompt = no
[dn]
CN = $cn
[v3]
subjectAltName = DNS:localhost,IP:127.0.0.1
basicConstraints = CA:TRUE
CNF
	close $cfh;

	# Crypto profile S4: the fresh-install placeholder is ECDSA P-384
	# (secp384r1) under SHA-384, not RSA-2048. It is only ever a self-signed
	# bootstrap pair; the house CA's leaf replaces it.
	my @cmd = (
		$openssl, 'req', '-x509', '-newkey', 'ec',
		'-pkeyopt', 'ec_paramgen_curve:secp384r1', '-nodes', '-sha384',
		'-keyout', $key, '-out', $cert, '-days', $days, '-config', $conf,
	);
	my $rc = system(@cmd);
	unlink $conf;

	return { cert => $cert, key => $key, created => 0, error => "openssl failed ($rc)" }
		if $rc != 0 || !-e $cert || !-s $cert || !-e $key || !-s $key;

	# Windows openssl writes PEM in text mode (CRLF). The TLS stack reads the
	# key as a string and refuses a CRLF one, so the pair is kept LF-only.
	for my $file ($cert, $key) {
		open(my $in, '<:raw', $file) or next;
		my $data = do { local $/; <$in> };
		close $in;
		next unless defined $data && $data =~ /\r/;
		$data =~ s/\r\n/\n/g;
		open(my $out, '>:raw', $file) or next;
		print {$out} $data;
		close $out;
	}
	eval { chmod 0600, $key };
	return { cert => $cert, key => $key, created => 1 };
}

# Whether a certificate is the fresh-install placeholder this module writes. A
# machine that joined a house before its leaf was installed as both pairs can
# still serve the placeholder from fullchain.pem while its house-CA leaf sits in
# the peer pair; the app refuses the placeholder (ERR_CERT_AUTHORITY_INVALID), so
# President.pl asks this and presents the leaf on the main listener too. Only a
# self-signed CN=jawnos-local is the placeholder: a real certificate names the
# machine and is signed by someone else.
sub is_bootstrap_cert {
	my ($cert, %opt) = @_;
	return 0 unless defined $cert && length $cert && -s $cert;
	my $openssl = $opt{'openssl'} || &openssl();
	return 0 unless $openssl;
	open(my $fh, '-|', $openssl, 'x509', '-in', $cert, '-noout', '-subject', '-issuer') or return 0;
	my $text = do { local $/; <$fh> };
	close $fh;
	return 0 unless defined $text && length $text;
	my ($subject) = $text =~ /^(subject=.*)$/m;
	my ($issuer)  = $text =~ /^(issuer=.*)$/m;
	return 0 unless defined $subject && defined $issuer;
	return 0 unless $subject =~ /\bCN\s*=\s*jawnos-local\b/i;
	return 0 unless $issuer =~ /\bCN\s*=\s*jawnos-local\b/i;
	return 1;
}

# The explicit TLS listener group list (crypto profile S5, docs/crypto-profile.md).
# X25519MLKEM768 first so a TLS 1.3 handshake is hybrid by default, P-384 next as
# the interim prime curve, and the classical X25519 and P-256 kept behind them
# for older clients. P-521 and the deprecated DH groups are deliberately not
# offered.
sub listener_group_list {
	return 'X25519MLKEM768:P-384:X25519:P-256';
}

# Apply that list to every server-side TLS context this process opens. The
# listener URLs carry only cert/key, so the list is set through IO::Socket::SSL's
# server defaults: its SSL_ecdh_curve argument maps to OpenSSL's
# SSL_CTX_set1_groups_list, which orders TLS 1.3 groups as well as the classical
# curves. Call before the server processes fork so the main, ws, peer, alarm and
# teletype listeners inherit it; outbound TLS clients are unaffected. Returns 1
# when the list was applied.
sub apply_listener_groups {
	return 0 unless eval { require IO::Socket::SSL; 1 };
	my $list = &listener_group_list();
	my $ok = eval {
		IO::Socket::SSL::set_server_defaults(SSL_ecdh_curve => $list);
		1;
	};
	return $ok ? 1 : 0;
}

1;

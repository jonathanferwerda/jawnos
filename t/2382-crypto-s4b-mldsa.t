# tests-for: scripts/house_ca.pl docs/crypto-profile.md
# covers:    Crypto profile S4 step 2 - the house CA holds an ML-DSA-65 key
#            alongside the ECDSA P-384 key and issues ML-DSA-65 leaves while
#            P-384 leaves still verify during the dual-trust window.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file slurp);
use File::Temp qw(tempdir);

my $root = abs_path("$FindBin::Bin/..");
my $openssl = `command -v openssl 2>/dev/null`;
chomp $openssl;
my $perl = $^X;

sub cert_count {
	my ($text) = @_;
	return scalar(() = ($text // '') =~ /-----BEGIN CERTIFICATE-----/g);
}
sub first_cert {
	my ($text) = @_;
	my ($first) = ($text // '') =~ /(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)/s;
	return $first // '';
}

SKIP: {
	skip 'openssl is not installed', 43 unless $openssl && length $openssl && -x $openssl;
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/scripts");
	copy("$root/scripts/house_ca.pl", "$tmp/scripts/house_ca.pl") or die $!;

	my $init = `cd '$tmp' && $perl scripts/house_ca.pl init 2>&1`;
	is($? >> 8, 0, 'init creates both house CA keys') or diag($init);
	ok(-s "$tmp/server/house-ca-mldsa.pem", 'the ML-DSA-65 CA certificate is written');
	ok(-s "$tmp/server/house-ca-mldsa.key", 'the ML-DSA-65 CA key is written');
	is((stat("$tmp/server/house-ca-mldsa.key"))[2] & 07777, 0600, 'and the ML-DSA-65 CA key is 0600');
	my $pqca = `$openssl x509 -in '$tmp/server/house-ca-mldsa.pem' -noout -text 2>&1`;
	like($pqca, qr/Public Key Algorithm:\s*ML-DSA-65/, 'the second CA certificate is ML-DSA-65');
	like($pqca, qr/CA:TRUE/, 'the ML-DSA-65 CA is a CA');
	like($init, qr/\(mldsa65\)/, 'init names the ML-DSA-65 CA');
	is(cert_count(scalar slurp("$tmp/server/house-ca-bundle.pem")), 3, 'the trust bundle holds the ML-DSA-87 root, the P-384 CA and the ML-DSA-65 CA');

	my $issue_cl = `cd '$tmp' && $perl scripts/house_ca.pl issue --name dev --ip 10.20.0.10 2>&1`;
	is($? >> 8, 0, 'a classical P-384 leaf issues') or diag($issue_cl);
	my $issue_pq = `cd '$tmp' && $perl scripts/house_ca.pl issue --name dev --ip 10.20.0.10 --pq 2>&1`;
	is($? >> 8, 0, 'an ML-DSA-65 leaf issues') or diag($issue_pq);
	ok(-s "$tmp/server/peer-pq-fullchain.pem", 'the ML-DSA-65 leaf chain is written');
	ok(-s "$tmp/server/peer-pq-privkey.pem", 'the ML-DSA-65 leaf key is written');
	my $pqleaf = `$openssl x509 -in '$tmp/server/peer-pq-fullchain.pem' -noout -text 2>&1`;
	like($pqleaf, qr/Public Key Algorithm:\s*ML-DSA-65/, 'the ML-DSA-65 leaf public key is ML-DSA-65');
	like($pqleaf, qr/Signature Algorithm:\s*ML-DSA-65/, 'and it is signed with ML-DSA-65');
	my $pqkey = `$openssl pkey -in '$tmp/server/peer-pq-privkey.pem' -noout -text 2>&1`;
	like($pqkey, qr/ML-DSA-65 Private-Key/, 'the ML-DSA-65 leaf key is an ML-DSA-65 private key');
	my $clleaf = `$openssl x509 -in '$tmp/server/peer-fullchain.pem' -noout -text 2>&1`;
	like($clleaf, qr/(?:NIST CURVE:\s*P-384|ASN1 OID:\s*secp384r1)/, 'the classical leaf is still ECDSA P-384');

	my $v_cl = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'verify accepts the P-384 leaf') or diag($v_cl);
	like($v_cl, qr/\(secp384r1\)/, 'and says it chained to the P-384 CA');
	my $v_pq = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-pq-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'verify accepts the ML-DSA-65 leaf in the dual-trust window') or diag($v_pq);
	like($v_pq, qr/ML-DSA-65 CA/, 'and says it chained to the ML-DSA-65 CA');

	write_file("$tmp/cl.pem", first_cert(scalar slurp("$tmp/server/peer-fullchain.pem")));
	write_file("$tmp/pq.pem", first_cert(scalar slurp("$tmp/server/peer-pq-fullchain.pem")));
	is(system($openssl, 'verify', '-CAfile', "$tmp/server/house-ca-bundle.pem", "$tmp/cl.pem") >> 8, 0,
		'the trust bundle verifies the P-384 leaf');
	is(system($openssl, 'verify', '-CAfile', "$tmp/server/house-ca-bundle.pem", "$tmp/pq.pem") >> 8, 0,
		'the trust bundle verifies the ML-DSA-65 leaf');

	my $rotate = `cd '$tmp' && $perl scripts/house_ca.pl init --force 2>&1`;
	is($? >> 8, 0, 'init --force rotates both CA keys') or diag($rotate);
	ok(-s "$tmp/server/house-ca-previous.pem", 'the previous P-384 CA is kept');
	ok(-s "$tmp/server/house-ca-mldsa-previous.pem", 'the previous ML-DSA-65 CA is kept');
	is(cert_count(scalar slurp("$tmp/server/house-ca-bundle.pem")), 6, 'the trust bundle holds the current CAs and the three previous CAs');
	my $old_cl = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/cl.pem' 2>&1`;
	is($? >> 8, 0, 'the pre-rotation P-384 leaf still verifies') or diag($old_cl);
	like($old_cl, qr/previous house CA/, 'via the previous P-384 CA');
	my $old_pq = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/pq.pem' 2>&1`;
	is($? >> 8, 0, 'the pre-rotation ML-DSA-65 leaf still verifies') or diag($old_pq);
	like($old_pq, qr/house-ca-mldsa-previous\.pem/, 'via the previous ML-DSA-65 CA');

	my $retire = `cd '$tmp' && $perl scripts/house_ca.pl retire-previous 2>&1`;
	is($? >> 8, 0, 'retire-previous ends the dual-trust window') or diag($retire);
	ok(!-s "$tmp/server/house-ca-previous.pem", 'the previous P-384 CA is removed');
	ok(!-s "$tmp/server/house-ca-mldsa-previous.pem", 'the previous ML-DSA-65 CA is removed');
	is(cert_count(scalar slurp("$tmp/server/house-ca-bundle.pem")), 3, 'the bundle keeps only the current CAs (root, P-384, ML-DSA-65)');
	isnt(do { `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/cl.pem' 2>&1`; $? >> 8 }, 0,
		'after the window the old P-384 leaf is refused');
	isnt(do { `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/pq.pem' 2>&1`; $? >> 8 }, 0,
		'after the window the old ML-DSA-65 leaf is refused');

	my $re_cl = `cd '$tmp' && $perl scripts/house_ca.pl issue --name dev --ip 10.20.0.10 --force 2>&1`;
	is($? >> 8, 0, 'a new P-384 leaf issues under the rotated CA') or diag($re_cl);
	my $re_pq = `cd '$tmp' && $perl scripts/house_ca.pl issue --name dev --ip 10.20.0.10 --pq --force 2>&1`;
	is($? >> 8, 0, 'a new ML-DSA-65 leaf issues under the rotated ML-DSA-65 CA') or diag($re_pq);
	my $new_cl = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'verify accepts the new P-384 leaf') or diag($new_cl);
	my $new_pq = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-pq-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'verify accepts the new ML-DSA-65 leaf') or diag($new_pq);
	like($new_pq, qr/ML-DSA-65 CA/, 'and says it chained to the current ML-DSA-65 CA');
	my $show = `cd '$tmp' && $perl scripts/house_ca.pl show 2>&1`;
	is($? >> 8, 0, 'show prints both CAs') or diag($show);
	like($show, qr/house-ca-mldsa\.pem \(mldsa65\)/, 'show names the ML-DSA-65 CA');
}

done_testing();

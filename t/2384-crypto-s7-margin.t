# tests-for: lib/JawnOS/Domain/Crypt.pm scripts/house_ca.pl perl/subroutines.pl docs/crypto-profile.md
# covers:    Crypto profile S7 - higher-margin root and long-lived record signing:
#            the registry carries crest_signature rows for ml-dsa-87 (sig_len
#            4627, SPKI 2614) and the ed25519+ml-dsa-87 hybrid; a new Crest key
#            is the CK3 blob (Ed25519 + ML-DSA-87), signs a record as alg
#            ed25519+ml-dsa-87 and verifies; a changed body, wrong signature,
#            oversize key or signature and a forged SPKI prefix are refused; an
#            old CK2 (ML-DSA-65) key and record still verify as
#            ed25519+ml-dsa-65, an old Ed25519 record verifies, and a pure
#            ml-dsa-87 record verifies; house_ca.pl keeps an ML-DSA-87 root CA
#            that signs the ML-DSA-65 CA, prints the root fingerprint, issues
#            ML-DSA-65 leaves under the root, keeps previous CAs (including the
#            root) during the rotation window and retires them cleanly.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use MIME::Base64 qw(encode_base64 decode_base64);
use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

sub ed_keypair {
	require Crypt::PK::Ed25519;
	my $k = Crypt::PK::Ed25519->new->generate_key;
	return ($k->export_key_raw('public'), $k->export_key_raw('private'));
}

sub mldsa_keypair {
	my ($alg) = @_;
	$alg //= 'ML-DSA-87';
	require File::Slurp;
	require File::Temp;
	my $dir = File::Temp::tempdir('jawnos-s7-t-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $key = "$dir/k.key";
	my $der = "$dir/k.der";
	return () unless system('openssl', 'genpkey', '-algorithm', $alg, '-out', $key) == 0;
	return () unless system('openssl', 'pkey', '-in', $key, '-pubout', '-outform', 'DER', '-out', $der) == 0;
	my $pem = File::Slurp::read_file($key);
	my $pub = File::Slurp::read_file($der);
	return ($pem, $pub);
}

sub cert_count {
	my ($text) = @_;
	return scalar(() = ($text // '') =~ /-----BEGIN CERTIFICATE-----/g);
}

# --- the registry rows --------------------------------------------------------
is(&subs::crypto_profile_row('crest_signature', 'ml-dsa-87')->{'sig_len'}, 4627,
	'the crest_signature ml-dsa-87 row carries the 4627-byte signature length');
is(&subs::crypto_profile_row('crest_signature', 'ml-dsa-87')->{'spki_len'}, 2614,
	'and the 2614-byte SPKI length');
is(&subs::crypto_profile_row('crest_signature', 'ml-dsa-87')->{'spki_prefix'},
	'30820a32300b060960864801650304031303820a2100', 'with the ML-DSA-87 SPKI prefix');
is(&subs::crypto_profile_row('crest_signature', 'ml-dsa-87')->{'status'}, 'current',
	'ML-DSA-87 is a current crest_signature row');
my $hy87 = &subs::crypto_profile_row('crest_signature', 'ed25519+ml-dsa-87');
ok($hy87 && $hy87->{'hybrid'}, 'the ed25519+ml-dsa-87 row is a hybrid row');
is(join(',', @{ $hy87->{'components'} || [] }), 'ed25519,ml-dsa-87',
	'with the Ed25519 and ML-DSA-87 halves');
is(&subs::crypto_profile_row('crest_signature', 'ed25519+ml-dsa-65')->{'status'}, 'current',
	'the ML-DSA-65 hybrid row stays readable in the window');

# --- a new Crest key is CK3 (Ed25519 + ML-DSA-87) -----------------------------
my ($pub, $priv) = &subs::crest_key_generate();
ok(defined $pub && length($pub) == 32, 'crest_key_generate keeps the 32-byte Ed25519 public half');
ok(&subs::crest_key_ok($priv), 'and returns a private key blob crest_key_ok accepts');
is($priv =~ /^CK3:/, 1, 'the new key blob is CK3');
is(length(&subs::crest_mldsa_public_der($priv)), 2614, 'carrying the 2614-byte ML-DSA-87 SPKI public half');
{
	require File::Slurp;
	require File::Temp;
	my $dir = File::Temp::tempdir('jawnos-s7-pem-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	File::Slurp::write_file("$dir/k.pem", &subs::crest_private_mldsa($priv));
	my $txt = `openssl pkey -in '$dir/k.pem' -noout -text 2>&1`;
	like($txt, qr/ML-DSA-87/, 'the private half is an ML-DSA-87 key');
}

# --- a fresh record signs as ed25519+ml-dsa-87 and verifies ------------------
my $record = {
	uuid => 's7-uuid', name => 'House', pubkey => encode_base64($pub, ''),
	fingerprint => &subs::crest_fingerprint($pub), version => 1, issued => 1700000000000,
};
my $signed = &subs::crest_sign_record($record, $priv);
ok(ref $signed eq 'HASH' && $signed->{'sig'}, 'crest_sign_record signs the record');
is($signed->{'alg'}, 'ed25519+ml-dsa-87', 'and tags it with the higher-margin hybrid alg');
is(length(decode_base64($signed->{'pubkey_mldsa'} || '')), 2614, 'pubkey_mldsa is the ML-DSA-87 SPKI');
is(length(decode_base64($signed->{'sig_mldsa'} || '')), 4627, 'sig_mldsa is the 4627-byte ML-DSA-87 signature');
is(&subs::crest_verify_record($signed), 1, 'a hybrid ML-DSA-87 record verifies with both halves');

my $resign_ed = sub {
	my ($rec) = @_;
	my $json = &subs::crest_canonical_json($rec);
	require Crypt::PK::Ed25519;
	my $k = Crypt::PK::Ed25519->new;
	$k->import_key_raw(&subs::crest_private_ed($priv), 'private');
	$rec->{'sig'} = encode_base64($k->sign_message($json), '');
	return $rec;
};

# --- refusals ----------------------------------------------------------------
{
	my $bad = { %$signed, name => 'Another' };
	is(&subs::crest_verify_record($bad), 0, 'a changed hybrid ML-DSA-87 record is refused');
}
{
	my $bad = { %$signed };
	my $raw = decode_base64($bad->{'sig_mldsa'});
	substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
	$bad->{'sig_mldsa'} = encode_base64($raw, '');
	is(&subs::crest_verify_record($bad), 0, 'a wrong ML-DSA-87 signature refuses the record');
}
{
	my $bad = $resign_ed->({ %$signed, pubkey_mldsa => encode_base64(decode_base64($signed->{'pubkey_mldsa'}) . 'x', '') });
	is(&subs::crest_verify_record($bad), 0, 'an oversize ML-DSA-87 public key is refused');
}
{
	my $raw = decode_base64($signed->{'pubkey_mldsa'});
	substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
	my $bad = $resign_ed->({ %$signed, pubkey_mldsa => encode_base64($raw, '') });
	is(&subs::crest_verify_record($bad), 0, 'a forged ML-DSA-87 SPKI prefix is refused');
}
{
	my $raw = decode_base64($signed->{'sig_mldsa'});
	chop $raw;
	my $bad = $resign_ed->({ %$signed, sig_mldsa => encode_base64($raw, '') });
	is(&subs::crest_verify_record($bad), 0, 'an undersize ML-DSA-87 signature is refused');
}
{
	my $bad = { %$signed, alg => 'ml-1999' };
	is(&subs::crest_verify_record($bad), 0, 'an unknown alg is refused');
}

# --- old keys and records still verify in the window -------------------------
{
	my ($ed_pub, $ed_priv) = ed_keypair();
	my ($pem, $der) = mldsa_keypair('ML-DSA-65');
	my $ck2 = 'CK2:' . encode_base64($ed_priv, '') . ':' . encode_base64($pem, '') . ':' . encode_base64($der, '');
	ok(&subs::crest_key_ok($ck2), 'an old CK2 blob (ML-DSA-65) is still a valid Crest key');
	my $rec = {
		uuid => 's7-old', name => 'Old House', pubkey => encode_base64($ed_pub, ''),
		fingerprint => &subs::crest_fingerprint($ed_pub), version => 1, issued => 1700000000000,
	};
	my $old = &subs::crest_sign_record($rec, $ck2);
	ok(ref $old eq 'HASH' && $old->{'sig'}, 'an old CK2 key still signs a record');
	is($old->{'alg'}, 'ed25519+ml-dsa-65', 'as the ML-DSA-65 hybrid alg');
	is(length(decode_base64($old->{'sig_mldsa'} || '')), 3309, 'with a 3309-byte ML-DSA-65 signature');
	is(&subs::crest_verify_record($old), 1, 'and the old-format record still verifies');
}
{
	my ($ed_pub, $ed_priv) = ed_keypair();
	my $rec = {
		uuid => 's7-ed', name => 'Ed House', pubkey => encode_base64($ed_pub, ''),
		fingerprint => &subs::crest_fingerprint($ed_pub), issued => 1600000000000,
	};
	my $legacy = &subs::crest_sign_record($rec, $ed_priv);
	is($legacy->{'alg'}, 'ed25519', 'a bare Ed25519 key still signs as alg ed25519');
	is(&subs::crest_verify_record($legacy), 1, 'and an old Ed25519 record verifies');
}

# --- a pure ML-DSA-87 record -------------------------------------------------
{
	my ($pem, $der) = mldsa_keypair('ML-DSA-87');
	my $pure = {
		uuid => 's7-pure', name => 'MD87 House', alg => 'ml-dsa-87',
		pubkey_mldsa => encode_base64($der, ''),
	};
	my $json = &subs::crest_canonical_json($pure);
	my $sig = &subs::crest_mldsa_sign($pem, $json);
	ok(defined $sig && length($sig) == 4627, 'an ML-DSA-87 record signature is 4627 bytes');
	$pure->{'sig_mldsa'} = encode_base64($sig, '');
	is(&subs::crest_verify_record($pure), 1, 'a pure ML-DSA-87 record verifies');
	my $bad = { %$pure, name => 'Changed' };
	is(&subs::crest_verify_record($bad), 0, 'and a changed pure ML-DSA-87 record is refused');
	my $forged = { %$pure };
	my $raw = decode_base64($forged->{'pubkey_mldsa'});
	substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
	$forged->{'pubkey_mldsa'} = encode_base64($raw, '');
	is(&subs::crest_verify_record($forged), 0, 'a forged ML-DSA-87 SPKI prefix refuses the pure record');
}

# --- the house CA root: ML-DSA-87 root signs the ML-DSA-65 CA ----------------
{
	my $root = abs_path("$FindBin::Bin/..");
	my $openssl = `command -v openssl 2>/dev/null`;
	chomp $openssl;
	my $perl = $^X;
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/scripts");
	copy("$root/scripts/house_ca.pl", "$tmp/scripts/house_ca.pl") or die $!;

	my $init = `cd '$tmp' && $perl scripts/house_ca.pl init 2>&1`;
	is($? >> 8, 0, 'init creates the house CA tree with the ML-DSA-87 root') or diag($init);
	ok(-s "$tmp/server/house-ca-root.pem", 'the ML-DSA-87 root CA certificate is written');
	ok(-s "$tmp/server/house-ca-root.key", 'and its key is written');
	is((stat("$tmp/server/house-ca-root.key"))[2] & 07777, 0600, 'the root CA key is 0600');
	my $root_text = `$openssl x509 -in '$tmp/server/house-ca-root.pem' -noout -text 2>&1`;
	like($root_text, qr/Public Key Algorithm:\s*ML-DSA-87/, 'the root certificate key is ML-DSA-87');
	like($root_text, qr/CA:TRUE/, 'the root is a CA');
	like($init, qr/\(mldsa87 root\)/, 'init names the ML-DSA-87 root CA');
	like($init, qr/sha384 [0-9A-F:]{40,}/, 'init prints the announced root fingerprint');
	my $pq_ca = `$openssl x509 -in '$tmp/server/house-ca-mldsa.pem' -noout -issuer -subject 2>&1`;
	like($pq_ca, qr/issuer=.*ML-DSA-87/, 'the ML-DSA-65 CA certificate is issued by the ML-DSA-87 root');
	like($pq_ca, qr/subject=.*ML-DSA-65/, 'and is itself the ML-DSA-65 CA');
	is(cert_count(scalar do { local $/; open(my $f, '<', "$tmp/server/house-ca-bundle.pem"); <$f> }), 3,
		'the trust bundle holds the root, the P-384 CA and the ML-DSA-65 CA');

	my $issue = `cd '$tmp' && $perl scripts/house_ca.pl issue --name dev --ip 10.20.0.10 --pq 2>&1`;
	is($? >> 8, 0, 'an ML-DSA-65 leaf issues under the root') or diag($issue);
	my $leaf_text = `$openssl x509 -in '$tmp/server/peer-pq-fullchain.pem' -noout -text 2>&1`;
	like($leaf_text, qr/Public Key Algorithm:\s*ML-DSA-65/, 'the leaf key stays ML-DSA-65');
	like($leaf_text, qr/Signature Algorithm:\s*ML-DSA-65/, 'and it is still signed with ML-DSA-65');
	is(cert_count(scalar do { local $/; open(my $f, '<', "$tmp/server/peer-pq-fullchain.pem"); <$f> }), 3,
		'the ML-DSA-65 fullchain carries the leaf, its CA and the root');
	my $verify = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-pq-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'verify accepts the ML-DSA-65 leaf through the ML-DSA-87 root') or diag($verify);
	like($verify, qr/ML-DSA-87 root CA/, 'and says it chained to the ML-DSA-87 root CA');
	like($verify, qr/ML-DSA-65 CA/, 'via the ML-DSA-65 CA');

	my $show = `cd '$tmp' && $perl scripts/house_ca.pl show 2>&1`;
	is($? >> 8, 0, 'show prints the CA tree') or diag($show);
	like($show, qr/house-ca-root\.pem \(mldsa87 root\)/, 'show names the ML-DSA-87 root CA');
	like($show, qr/signed by the ML-DSA-87 root CA/, 'and says the ML-DSA-65 CA is signed by it');

	# Rotate: the outgoing root is kept beside the previous CAs during the window.
	my $rotate = `cd '$tmp' && $perl scripts/house_ca.pl init --force 2>&1`;
	is($? >> 8, 0, 'init --force rotates the CA tree') or diag($rotate);
	ok(-s "$tmp/server/house-ca-root-previous.pem", 'the previous ML-DSA-87 root CA is kept');
	ok(-s "$tmp/server/house-ca-mldsa-previous.pem", 'the previous ML-DSA-65 CA is kept');
	is(cert_count(scalar do { local $/; open(my $f, '<', "$tmp/server/house-ca-bundle.pem"); <$f> }), 6,
		'the trust bundle holds the current CAs and the three previous CAs');
	my $old_verify = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-pq-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'the pre-rotation ML-DSA-65 leaf still verifies during the window') or diag($old_verify);
	like($old_verify, qr/previous house CA/, 'via the previous CA');

	my $retire = `cd '$tmp' && $perl scripts/house_ca.pl retire-previous 2>&1`;
	is($? >> 8, 0, 'retire-previous ends the dual-trust window') or diag($retire);
	ok(!-s "$tmp/server/house-ca-root-previous.pem", 'the previous root CA is removed');
	is(cert_count(scalar do { local $/; open(my $f, '<', "$tmp/server/house-ca-bundle.pem"); <$f> }), 3,
		'the bundle keeps only the current CAs (root, P-384, ML-DSA-65)');
	isnt(do { `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-pq-fullchain.pem' 2>&1`; $? >> 8 }, 0,
		'after the window the pre-rotation leaf is refused');
	my $reissue = `cd '$tmp' && $perl scripts/house_ca.pl issue --name dev --ip 10.20.0.10 --pq --force 2>&1`;
	is($? >> 8, 0, 'a fresh ML-DSA-65 leaf issues under the rotated tree') or diag($reissue);
	my $new_verify = `cd '$tmp' && $perl scripts/house_ca.pl verify --cert '$tmp/server/peer-pq-fullchain.pem' 2>&1`;
	is($? >> 8, 0, 'and verifies against the rotated ML-DSA-87 root') or diag($new_verify);
	like($new_verify, qr/ML-DSA-87 root CA/, 'through the ML-DSA-87 root CA');
}

done_testing();

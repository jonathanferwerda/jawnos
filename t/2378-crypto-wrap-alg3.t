# tests-for: lib/JawnOS/Domain/Tunnel.pm perl/subroutines.pl lib/JawnOS/Domain/Loader.pm
# covers:    house-key wrap alg 3, the X25519 + ML-KEM-768 hybrid, end to end in
#            Perl through the openssl 3.5 CLI: a recipient holding both halves
#            is written under alg 3 (JHKY1 alg byte 3, the ML-KEM-768 ciphertext
#            in the blob body, the key derived from both shared secrets under
#            its own context), a recipient holding only an X25519 key falls back
#            to alg 1, reading still accepts 1, 2 and 3, an alg 3 envelope
#            unwraps only when both halves are present and right (a wrong or
#            missing half, or a tampered ciphertext, refuses it), raw/DER halves
#            are accepted, and retiring 1 and 2 is a registry edit.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64 decode_base64);
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

my $dir = tempdir('jawnos-wrap-alg3-XXXXXX', TMPDIR => 1, CLEANUP => 1);

my $pem_to_der = sub {
	my ($pem) = @_;
	my ($b64) = $pem =~ /-----BEGIN [^-]+-----(.+?)-----END [^-]+-----/s;
	return undef unless defined $b64;
	$b64 =~ s/\s+//g;
	return decode_base64($b64);
};

sub kem_keypair {
	my ($name) = @_;
	my $priv = "$dir/$name.key";
	my $pub = "$dir/$name.pub";
	return undef unless system('openssl', 'genpkey', '-algorithm', 'ML-KEM-768', '-out', $priv) == 0;
	return undef unless system('openssl', 'pkey', '-in', $priv, '-pubout', '-out', $pub) == 0;
	my $priv_pem = read_file($priv);
	my $pub_pem = read_file($pub);
	return ($priv_pem, $pub_pem);
}

my ($probe_priv) = kem_keypair('probe');
plan skip_all => 'openssl has no ML-KEM-768' unless defined $probe_priv && length $probe_priv;

my ($kem_priv, $kem_pub) = kem_keypair('kem');
my ($kem2_priv, $kem2_pub) = kem_keypair('kem2');
ok(length($kem_pub) && length($kem_priv), 'openssl minted an ML-KEM-768 key pair');

require Crypt::PK::X25519;
require Crypt::PK::ECC;
my $house_key = 'K' x 32;

my $x = Crypt::PK::X25519->new;
$x->generate_key;
my $x_pub_raw = $x->export_key_raw('public');
my $x_priv_raw = $x->export_key_raw('private');
my $x_pub_obj = Crypt::PK::X25519->new;
$x_pub_obj->import_key_raw($x_pub_raw, 'public');
my $x2 = Crypt::PK::X25519->new;
$x2->generate_key;

my $p = Crypt::PK::ECC->new;
$p->generate_key('secp256r1');

# --- the registry now writes alg 3 and keeps 1 and 2 as fallbacks ------------
my $r1 = &subs::crypto_profile_row('house_key_wrap', 1);
my $r2 = &subs::crypto_profile_row('house_key_wrap', 2);
my $r3 = &subs::crypto_profile_row('house_key_wrap', 3);
is($r3->{'status'}, 'current', 'alg 3 is the current house-key wrap row');
is($r1->{'status'}, 'fallback', 'alg 1 is a classical fallback row');
is($r2->{'status'}, 'fallback', 'alg 2 is a classical fallback row');
is(&subs::crypto_profile_row('house_key_wrap', 4)->{'status'}, 'planned', 'alg 4 (ML-KEM-768) is still planned');
isnt($r3->{'context'}, $r1->{'context'}, 'alg 3 derives under its own context label');
is($r1->{'context'}, 'jawnos/house-key/v1', 'alg 1 keeps the v1 context so stored blobs open');

# --- a recipient holding both halves gets alg 3 -------------------------------
my $recipient = { x25519 => $x_pub_obj, mlkem768 => $kem_pub };
is(&subs::house_key_wrap_alg($recipient), 3,
	'a recipient with X25519 and ML-KEM-768 keys resolves to alg 3');
my $blob3 = &subs::house_key_wrap($house_key, $recipient);
my $raw3 = defined $blob3 ? decode_base64($blob3) : '';
is(substr($raw3, 0, 5), 'JHKY1', 'alg 3 wraps in a JHKY1 blob');
is(unpack('C', substr($raw3, 5, 1)), 3, 'whose alg byte is 3');
my $eph_len = unpack('n', substr($raw3, 6, 2));
is($eph_len, 44, 'the blob carries the 44-byte ephemeral X25519 SPKI');
my $kct_len = unpack('n', substr($raw3, 8 + $eph_len, 2));
is($kct_len, 1088, 'and the 1088-byte ML-KEM-768 ciphertext');
is(length($raw3), 8 + $eph_len + 2 + $kct_len + 12 + 16 + length($house_key),
	'with the IV, tag and AES-256-GCM ciphertext after them');

my $device = { x25519 => $x, mlkem768 => $kem_priv };
is(&subs::house_key_unwrap($blob3, $device), $house_key,
	'the hybrid device (both private halves) unwraps alg 3');
my $kem_pub_der = $pem_to_der->($kem_pub);
is(&subs::house_key_wrap_alg({ x25519 => $x_pub_raw, mlkem768 => $kem_pub_der }), 3,
	'raw X25519 and DER ML-KEM public halves are accepted too');
my $blob3b = &subs::house_key_wrap($house_key,
	{ x25519 => $x_pub_raw, mlkem768 => $pem_to_der->($kem_pub) });
is(&subs::house_key_unwrap($blob3b,
	{ x25519 => $x_priv_raw, mlkem768 => $pem_to_der->($kem_priv) }), $house_key,
	'and the raw/DER private halves unwrap it');

# --- a classical-only recipient falls back to alg 1; 1 and 2 still round-trip -
is(&subs::house_key_wrap_alg({ x25519 => $x_pub_obj }), 1,
	'an X25519-only recipient falls back to alg 1');
my $blob1 = &subs::house_key_wrap($house_key, { x25519 => $x_pub_obj });
is(unpack('C', substr(decode_base64($blob1), 5, 1)), 1, 'and its blob carries the fallback alg id');
is(&subs::house_key_unwrap($blob1, $x), $house_key, 'a stored alg 1 blob still unwraps');
my $blob2 = &subs::house_key_wrap($house_key, $p);
is(unpack('C', substr(decode_base64($blob2), 5, 1)), 2, 'a P-256 device still writes alg 2');
is(&subs::house_key_unwrap($blob2, $p), $house_key, 'and its alg 2 blob unwraps');

# An ML-KEM key alone fits no writable wrap row (alg 4 is planned), so nothing
# is written for it rather than a wrong envelope.
is(&subs::house_key_wrap_alg({ mlkem768 => $kem_pub }), undef, 'an ML-KEM-only recipient fits no writable row');
is(&subs::house_key_wrap($house_key, { mlkem768 => $kem_pub }), undef, 'so no wrap is written for it');

# --- both halves must be present and right ------------------------------------
is(&subs::house_key_unwrap($blob3, { x25519 => $x2, mlkem768 => $kem_priv }), undef,
	'a wrong X25519 half refuses the alg 3 envelope');
is(&subs::house_key_unwrap($blob3, { x25519 => $x, mlkem768 => $kem2_priv }), undef,
	'a wrong ML-KEM-768 half refuses the alg 3 envelope');
is(&subs::house_key_unwrap($blob3, { x25519 => $x }), undef,
	'the classical half alone unwraps nothing');
is(&subs::house_key_unwrap($blob3, $x), undef,
	'a classical-only device unwraps nothing');
is(&subs::house_key_unwrap($blob3, { mlkem768 => $kem_priv }), undef,
	'the ML-KEM half alone unwraps nothing');
{
	my $raw = $raw3;
	substr($raw, 8 + $eph_len + 2 + 16, 1) = chr(ord(substr($raw, 8 + $eph_len + 2 + 16, 1)) ^ 1);
	is(&subs::house_key_unwrap(encode_base64($raw, ''), $device), undef,
		'a tampered ML-KEM ciphertext refuses the envelope');
	my $raw = $raw3;
	substr($raw, -1) = chr(ord(substr($raw, -1)) ^ 1);
	is(&subs::house_key_unwrap(encode_base64($raw, ''), $device), undef,
		'a tampered AES-GCM ciphertext refuses the envelope');
}

# --- retiring 1 and 2 is a registry edit --------------------------------------
{
	my ($was1, $was3) = ($r1->{'status'}, $r3->{'status'});
	$r1->{'status'} = 'retired';
	$r2->{'status'} = 'retired';
	is(&subs::house_key_unwrap($blob1, $x), undef, 'retiring alg 1 refuses its stored blob');
	is(&subs::house_key_unwrap($blob2, $p), undef, 'retiring alg 2 refuses its stored blob');
	is(&subs::house_key_unwrap($blob3, $device), $house_key, 'while the hybrid alg 3 still unwraps');
	$r1->{'status'} = $was1;
	$r2->{'status'} = 'fallback';
	is(&subs::house_key_unwrap($blob1, $x), $house_key, 'restored, alg 1 opens again');

	$r3->{'status'} = 'retired';
	is(&subs::house_key_wrap_alg($recipient), 1,
		'a retired hybrid row falls back to the classical row the recipient can run');
	is(&subs::house_key_unwrap($blob3, $device), undef, 'and its alg 3 blobs no longer unwrap');
	$r3->{'status'} = $was3;
	is(&subs::house_key_unwrap($blob3, $device), $house_key, 'restored, the alg 3 blob opens again');
}

done_testing();

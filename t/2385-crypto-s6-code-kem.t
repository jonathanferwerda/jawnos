# tests-for: perl/subroutines.pl lib/JawnOS/Domain/Tunnel.pm lib/JawnOS/Domain/Loader.pm docs/crypto-profile.md docs/house-key-phase2.md
# covers:    Crypto profile S6 - the second KEM family for the house-key wrap:
#            the registry has house_key_wrap alg 5 (x25519+mceliece6960119,
#            family code-based, hybrid X25519 + Classic McEliece 6960119 with
#            pub_len 1047319 / ct_len 194 / secret_len 13948); libmceliece's
#            CLI round-trips a Classic McEliece 6960119 keypair, encapsulation
#            and decapsulation; a recipient holding X25519 and a McEliece public
#            key is written under alg 5 (JHKY1 alg byte 5, 194-byte KEM
#            ciphertext, its own context) and unwraps only with both private
#            halves; a recipient that also holds ML-KEM-768 still gets alg 3;
#            an X25519-only recipient falls back to alg 1; a bad-length
#            McEliece key is ignored; a wrong half, a tampered ciphertext or a
#            forged KEM ciphertext length refuses the envelope; and retiring
#            alg 5 is a registry edit.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use MIME::Base64 qw(encode_base64 decode_base64);
use JawnOSTest;

plan skip_all => 'the libmceliece CLI (mceliece6960119-*) is not installed'
	unless &subs::house_key_mceliece_available();

require Crypt::PK::X25519;

# --- the registry row --------------------------------------------------------
my $row = &subs::crypto_profile_row('house_key_wrap', 5);
ok($row, 'the registry has house_key_wrap alg 5');
is($row->{'algo'}, 'x25519+mceliece6960119', 'alg 5 names the X25519 + Classic McEliece implementation');
is($row->{'family'}, 'code-based', 'and rests on the code-based assumption family');
ok($row->{'hybrid'}, 'alg 5 is a hybrid row');
is(join(',', @{ $row->{'components'} || [] }), 'x25519,mceliece6960119', 'with the X25519 and McEliece halves');
is($row->{'status'}, 'current', 'alg 5 is current');
is($row->{'replacement'}, 4, 'and names alg 4 (ML-KEM-768) as its replacement');
is($row->{'pub_len'}, 1047319, 'the row carries the 1047319-byte Classic McEliece 6960119 public key length');
is($row->{'ct_len'}, 194, 'the 194-byte ciphertext length');
is($row->{'secret_len'}, 13948, 'and the 13948-byte secret key length');
is($row->{'context'}, 'jawnos/house-key/v1/x25519+mceliece6960119', 'alg 5 derives under its own context');
is(&subs::crypto_profile_row('house_key_wrap', 4)->{'status'}, 'planned', 'alg 4 (ML-KEM-768) is still planned');
is(&subs::crypto_profile_row('house_key_wrap', 3)->{'status'}, 'current', 'alg 3 stays current');

# --- libmceliece round-trip: keypair, encap, decap ---------------------------
my ($mc_pub, $mc_sec) = &subs::house_key_mceliece_keypair();
ok(defined $mc_pub && length($mc_pub) == 1047319, 'a Classic McEliece 6960119 public key is 1047319 bytes');
ok(defined $mc_sec && length($mc_sec) == 13948, 'and its secret key is 13948 bytes');
my ($ct, $ss) = &subs::house_key_mceliece_encap($mc_pub);
ok(defined $ct && length($ct) == 194, 'encapsulation produces a 194-byte ciphertext');
ok(defined $ss && length($ss) == 32, 'and a 32-byte session key');
is(&subs::house_key_mceliece_decap($mc_sec, $ct), $ss, 'decapsulation returns the same session key');
{
	my $bad = $ct;
	substr($bad, 0, 1) = chr(ord(substr($bad, 0, 1)) ^ 1);
	my $other = &subs::house_key_mceliece_decap($mc_sec, $bad);
	ok(!defined($other) || $other ne $ss, 'a tampered ciphertext does not decapsulate to the session key');
}
is(&subs::house_key_mceliece_public($mc_pub . 'x'), undef, 'an oversize public key is refused');
is(&subs::house_key_mceliece_private(substr($mc_sec, 0, 16)), undef, 'an undersize secret key is refused');
is(&subs::house_key_mceliece_decap($mc_sec, substr($ct, 0, 100)), undef, 'a short ciphertext is refused before decapsulation');

# --- wrap / unwrap round-trip under alg 5 ------------------------------------
my $house_key = 'K' x 32;
my $x = Crypt::PK::X25519->new;
$x->generate_key;
my $x_pub_raw = $x->export_key_raw('public');
my $x_priv_raw = $x->export_key_raw('private');
my $x_pub_obj = Crypt::PK::X25519->new;
$x_pub_obj->import_key_raw($x_pub_raw, 'public');
my $x2 = Crypt::PK::X25519->new;
$x2->generate_key;

my $recipient = { x25519 => $x_pub_obj, mceliece6960119 => $mc_pub };
is(&subs::house_key_wrap_alg($recipient), 5,
	'a recipient with an X25519 key and a McEliece public key resolves to alg 5');
my $blob5 = &subs::house_key_wrap($house_key, $recipient);
my $raw5 = defined $blob5 ? decode_base64($blob5) : '';
is(substr($raw5, 0, 5), 'JHKY1', 'alg 5 wraps in a JHKY1 blob');
is(unpack('C', substr($raw5, 5, 1)), 5, 'whose alg byte is 5');
my $eph_len = unpack('n', substr($raw5, 6, 2));
is($eph_len, 44, 'the blob carries the 44-byte ephemeral X25519 SPKI');
my $kct_len = unpack('n', substr($raw5, 8 + $eph_len, 2));
is($kct_len, 194, 'and the 194-byte Classic McEliece ciphertext');
is(length($raw5), 8 + $eph_len + 2 + $kct_len + 12 + 16 + length($house_key),
	'with the IV, tag and AES-256-GCM ciphertext after them');

my $device = { x25519 => $x, mceliece6960119 => $mc_sec };
is(&subs::house_key_unwrap($blob5, $device), $house_key,
	'the device holding both private halves unwraps alg 5');
is(&subs::house_key_wrap_alg({ x25519 => $x_pub_raw, mceliece6960119 => $mc_pub }), 5,
	'raw X25519 public bytes and a raw McEliece public key are accepted too');
my $blob5b = &subs::house_key_wrap($house_key, { x25519 => $x_pub_raw, mceliece6960119 => $mc_pub });
is(&subs::house_key_unwrap($blob5b, { x25519 => $x_priv_raw, mceliece6960119 => $mc_sec }), $house_key,
	'and the raw private halves unwrap it');

# --- preference and fallback -------------------------------------------------
is(&subs::house_key_wrap_alg({ x25519 => $x_pub_obj }), 1,
	'an X25519-only recipient still falls back to alg 1');
{
	# Freja II finding #1: without the libmceliece CLI the McEliece half must be
	# ignored so the device still receives a wrap (alg 1 here, alg 3 with ML-KEM).
	local *subs::house_key_mceliece_available = sub { 0 };
	is(&subs::house_key_wrap_alg($recipient), 1,
		'on a box without the libmceliece CLI the McEliece half is ignored and alg 1 is written');
	my $fallback = &subs::house_key_wrap($house_key, $recipient);
	is(unpack('C', substr(decode_base64($fallback), 5, 1)), 1, 'and the fallback blob really is alg 1');
}
{
	require File::Slurp;
	require File::Temp;
	my $dir = File::Temp::tempdir('jawnos-s6-mlkem-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $ok = system('openssl', 'genpkey', '-algorithm', 'ML-KEM-768', '-out', "$dir/k.key") == 0
		&& system('openssl', 'pkey', '-in', "$dir/k.key", '-pubout', '-out', "$dir/k.pub") == 0;
	if ($ok) {
		my $kem_priv = File::Slurp::read_file("$dir/k.key");
		my $kem_pub = File::Slurp::read_file("$dir/k.pub");
		is(&subs::house_key_wrap_alg({ x25519 => $x_pub_obj, mlkem768 => $kem_pub, mceliece6960119 => $mc_pub }), 3,
			'a recipient holding ML-KEM-768 and McEliece beside X25519 still gets alg 3 (row 3 comes first)');
		my $blob3 = &subs::house_key_wrap($house_key,
			{ x25519 => $x_pub_obj, mlkem768 => $kem_pub, mceliece6960119 => $mc_pub });
		is(unpack('C', substr(decode_base64($blob3), 5, 1)), 3, 'and its blob is alg 3');
		is(&subs::house_key_unwrap($blob3, { x25519 => $x, mlkem768 => $kem_priv }), $house_key,
			'which unwraps with the ML-KEM-768 half alone');
	}
	else {
		skip('openssl has no ML-KEM-768', 3);
	}
	unlink "$dir/k.key", "$dir/k.pub";
}
is(&subs::house_key_wrap_alg({ x25519 => $x_pub_obj, mceliece6960119 => 'not a key' }), 1,
	'a bad-length McEliece key is ignored and the X25519 fallback is used');
is(&subs::house_key_wrap_alg({ mceliece6960119 => $mc_pub }), undef,
	'a McEliece-only recipient fits no writable row');
is(&subs::house_key_wrap($house_key, { mceliece6960119 => $mc_pub }), undef,
	'so no wrap is written for it');

# --- both halves must be present and right ------------------------------------
is(&subs::house_key_unwrap($blob5, { x25519 => $x2, mceliece6960119 => $mc_sec }), undef,
	'a wrong X25519 half refuses the alg 5 envelope');
{
	my ($mc2_pub, $mc2_sec) = &subs::house_key_mceliece_keypair();
	is(&subs::house_key_unwrap($blob5, { x25519 => $x, mceliece6960119 => $mc2_sec }), undef,
		'a wrong McEliece half refuses the alg 5 envelope');
}
is(&subs::house_key_unwrap($blob5, { x25519 => $x }), undef,
	'the X25519 half alone unwraps nothing');
is(&subs::house_key_unwrap($blob5, $x), undef,
	'a classical-only device unwraps nothing');
is(&subs::house_key_unwrap($blob5, { mceliece6960119 => $mc_sec }), undef,
	'the McEliece half alone unwraps nothing');
{
	my $raw = $raw5;
	substr($raw, 8 + $eph_len + 2 + 16, 1) = chr(ord(substr($raw, 8 + $eph_len + 2 + 16, 1)) ^ 1);
	is(&subs::house_key_unwrap(encode_base64($raw, ''), $device), undef,
		'a tampered Classic McEliece ciphertext refuses the envelope');
	my $raw2 = $raw5;
	substr($raw2, 8 + $eph_len, 2) = pack('n', 195);
	is(&subs::house_key_unwrap(encode_base64($raw2, ''), $device), undef,
		'a forged KEM ciphertext length refuses the envelope before decapsulation');
	my $raw3 = $raw5;
	substr($raw3, -1) = chr(ord(substr($raw3, -1)) ^ 1);
	is(&subs::house_key_unwrap(encode_base64($raw3, ''), $device), undef,
		'a tampered AES-GCM ciphertext refuses the envelope');
}

# --- retiring alg 5 is a registry edit ---------------------------------------
{
	my $was = $row->{'status'};
	$row->{'status'} = 'retired';
	is(&subs::house_key_unwrap($blob5, $device), undef, 'retiring alg 5 refuses its stored blob');
	my $fallback_blob = &subs::house_key_wrap($house_key, $recipient);
	is(unpack('C', substr(decode_base64($fallback_blob), 5, 1)), 1,
		'and a new wrap falls back to alg 1 rather than the retired alg 5');
	$row->{'status'} = $was;
	is(&subs::house_key_unwrap($blob5, $device), $house_key, 'with the row restored the blob opens again');
}

done_testing();

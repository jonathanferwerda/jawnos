# tests-for: lib/JawnOS/Domain/Crypt.pm perl/subroutines.pl lib/JawnOS/Domain/Loader.pm
# covers:    hybrid Crest record signing (job 00001356): the registry carries
#            crest_signature rows (ed25519 fallback, ed25519+ml-dsa-65 and
#            ml-dsa-65 current), a CK2 Crest key blob (Ed25519 seed + ML-DSA-65
#            half) is accepted by crest_key_ok, crest_sign_record
#            tags the record with alg and signs both halves (alg and pubkey_mldsa
#            covered by both signatures), crest_verify_record requires BOTH halves
#            for a hybrid record (a single Ed25519-only signature, a wrong
#            ML-DSA-65 half, a missing half or a changed body is refused), an
#            old Ed25519 record (no alg) still verifies, a bare Ed25519 key
#            signs as alg ed25519, a pure ML-DSA-65 record verifies, and an
#            unknown alg is refused. The hybrid branch bounds pubkey_mldsa
#            (exactly 1974 bytes with the ML-DSA-65 SPKI prefix) and sig_mldsa
#            (exactly 3309 bytes) before any openssl call: oversize, undersize
#            and forged-prefix halves are refused without running openssl.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use MIME::Base64 qw(encode_base64 decode_base64);
use JawnOSTest;

plan skip_all => 'openssl is not available' if system('openssl', 'version') != 0;

sub ed_keypair {
	require Crypt::PK::Ed25519;
	my $k = Crypt::PK::Ed25519->new->generate_key;
	return ($k->export_key_raw('public'), $k->export_key_raw('private'));
}

sub mldsa_keypair {
	require File::Slurp;
	require File::Temp;
	my $dir = File::Temp::tempdir('jawnos-crest-t-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $key = "$dir/k.key";
	my $der = "$dir/k.der";
	return () unless system('openssl', 'genpkey', '-algorithm', 'ML-DSA-65', '-out', $key) == 0;
	return () unless system('openssl', 'pkey', '-in', $key, '-pubout', '-outform', 'DER', '-out', $der) == 0;
	my $pem = File::Slurp::read_file($key);
	my $pub = File::Slurp::read_file($der);
	return ($pem, $pub);
}

# --- the registry rows --------------------------------------------------------
is(&subs::crypto_profile_row('crest_signature', 'ed25519')->{'status'}, 'fallback',
	'Ed25519 is the crest_signature fallback row');
is(&subs::crypto_profile_row('crest_signature', 'ed25519+ml-dsa-65')->{'status'}, 'current',
	'the hybrid is the current crest_signature row');
is(&subs::crypto_profile_row('crest_signature', 'ml-dsa-65')->{'status'}, 'current',
	'pure ML-DSA-65 is a readable crest_signature row');

# --- an S3 hybrid Crest key (Ed25519 + ML-DSA-65) is the CK2 blob ------------
# (slice 7 moves a newly minted key to CK3 / ML-DSA-87; see
# t/2384-crypto-s7-margin.t - this pins the ML-DSA-65 record path.)
my ($pub, $priv);
{
	my ($ed_pub, $ed_priv) = ed_keypair();
	my ($pem, $der) = mldsa_keypair();
	$pub = $ed_pub;
	$priv = 'CK2:' . encode_base64($ed_priv, '') . ':' . encode_base64($pem, '') . ':' . encode_base64($der, '');
}
ok(defined $pub && length($pub) == 32, 'the Ed25519 public half stays 32 bytes');
ok(&subs::crest_key_ok($priv), 'and a private key blob crest_key_ok accepts');
is($priv =~ /^CK2:/, 1, 'the hybrid private key is the CK2 blob');
is(&subs::crest_public_from_private($priv), $pub, 'crest_public_from_private reads the Ed25519 half back');
is(length(&subs::crest_private_ed($priv)), 32, 'the Ed25519 seed is inside the blob');
ok(index(&subs::crest_private_mldsa($priv), 'BEGIN') >= 0, 'and the ML-DSA-65 private key too');
is(length(&subs::crest_mldsa_public_der($priv)), 1974, 'with its 1974-byte ML-DSA-65 SPKI public half');
ok(!&subs::crest_key_ok('not a key'), 'garbage is not a Crest key');
ok(!&subs::crest_key_ok('CK2:' . encode_base64('x' x 32, '') . ':' . encode_base64('y', '') . ':' . encode_base64('z', '')),
	'a malformed CK2 blob is not a Crest key');

# --- a hybrid record round-trips ---------------------------------------------
my $record = {
	uuid => 'crest-uuid', name => 'House', pubkey => encode_base64($pub, ''),
	fingerprint => &subs::crest_fingerprint($pub), version => 1, issued => 1700000000000,
};
my $signed = &subs::crest_sign_record($record, $priv);
ok(ref $signed eq 'HASH' && $signed->{'sig'}, 'crest_sign_record signs the record');
is($signed->{'alg'}, 'ed25519+ml-dsa-65', 'and tags it with the hybrid alg');
ok(length($signed->{'pubkey_mldsa'} || ''), 'carrying the ML-DSA-65 public key');
is(length(decode_base64($signed->{'sig'})), 64, 'sig is the 64-byte Ed25519 signature');
is(length(decode_base64($signed->{'sig_mldsa'} || '')), 3309, 'sig_mldsa is the 3309-byte ML-DSA-65 signature');
is(&subs::crest_verify_record($signed), 1, 'a hybrid record verifies with both halves');

# --- both halves are required, and a changed record is refused ----------------
{
	my $only_ed = { %$signed };
	delete $only_ed->{'sig_mldsa'};
	my $json = &subs::crest_canonical_json($only_ed);
	require Crypt::PK::Ed25519;
	my $k = Crypt::PK::Ed25519->new;
	$k->import_key_raw(&subs::crest_private_ed($priv), 'private');
	$only_ed->{'sig'} = encode_base64($k->sign_message($json), '');
	is(&subs::crest_verify_record($only_ed), 0, 'a hybrid record without the ML-DSA-65 signature is refused');
}
{
	my $bad = { %$signed };
	my $raw = decode_base64($bad->{'sig_mldsa'});
	substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
	$bad->{'sig_mldsa'} = encode_base64($raw, '');
	is(&subs::crest_verify_record($bad), 0, 'a wrong ML-DSA-65 signature refuses the hybrid record');
}
{
	my $bad = { %$signed };
	my $raw = decode_base64($bad->{'sig'});
	substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
	$bad->{'sig'} = encode_base64($raw, '');
	is(&subs::crest_verify_record($bad), 0, 'a wrong Ed25519 signature refuses the hybrid record');
}
{
	my $changed = { %$signed, name => 'Another House' };
	is(&subs::crest_verify_record($changed), 0, 'a changed record body is refused');
}
{
	my $bad = { %$signed, alg => 'mt-1999' };
	is(&subs::crest_verify_record($bad), 0, 'an unknown alg is refused');
}

# --- the hybrid branch bounds both ML-DSA-65 halves before openssl -----------
{
	# A PATH shim around the real openssl logs each call, so a refused bound
	# proves no openssl run (and so no temp-file write) happened.
	require File::Slurp;
	require File::Temp;
	require Crypt::PK::Ed25519;
	my ($real_dir) = grep { -x "$_/openssl" } split /:/, $ENV{PATH};
	my $real = "$real_dir/openssl";
	my $shim_dir = File::Temp::tempdir('jawnos-crest-shim-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $log = "$shim_dir/calls.log";
	my $shim = "$shim_dir/openssl";
	File::Slurp::write_file($shim, "#!/bin/sh\necho \"\$*\" >> '$log'\nexec '$real' \"\$@\"\n");
	chmod 0755, $shim;
	local $ENV{PATH} = "$shim_dir:$ENV{PATH}";

	my $sign_ed = sub {
		my ($rec) = @_;
		my $json = &subs::crest_canonical_json($rec);
		my $k = Crypt::PK::Ed25519->new;
		$k->import_key_raw(&subs::crest_private_ed($priv), 'private');
		$rec->{'sig'} = encode_base64($k->sign_message($json), '');
		return $rec;
	};
	my $openssl_calls = sub {
		my $text = -e $log ? File::Slurp::read_file($log) : '';
		unlink $log if -e $log;
		return scalar(() = $text =~ /\n/g);
	};

	{
		my $rec = { %$signed, pubkey_mldsa => encode_base64(decode_base64($signed->{'pubkey_mldsa'}) . 'x', '') };
		$sign_ed->($rec);
		is(&subs::crest_verify_record($rec), 0, 'an oversize ML-DSA-65 public key is refused');
		is($openssl_calls->(), 0, 'and openssl is never called for it');
	}
	{
		my $raw = decode_base64($signed->{'pubkey_mldsa'});
		chop $raw;
		my $rec = { %$signed, pubkey_mldsa => encode_base64($raw, '') };
		$sign_ed->($rec);
		is(&subs::crest_verify_record($rec), 0, 'an undersize ML-DSA-65 public key is refused');
		is($openssl_calls->(), 0, 'and openssl is never called for it');
	}
	{
		my $raw = decode_base64($signed->{'pubkey_mldsa'});
		substr($raw, 0, 1) = chr(ord(substr($raw, 0, 1)) ^ 1);
		my $rec = { %$signed, pubkey_mldsa => encode_base64($raw, '') };
		$sign_ed->($rec);
		is(&subs::crest_verify_record($rec), 0, 'a forged ML-DSA-65 SPKI prefix is refused');
		is($openssl_calls->(), 0, 'and openssl is never called for it');
	}
	{
		my $rec = { %$signed, sig_mldsa => encode_base64(decode_base64($signed->{'sig_mldsa'}) . 'x', '') };
		$sign_ed->($rec);
		is(&subs::crest_verify_record($rec), 0, 'an oversize ML-DSA-65 signature is refused');
		is($openssl_calls->(), 0, 'and openssl is never called for it');
	}
	{
		my $raw = decode_base64($signed->{'sig_mldsa'});
		chop $raw;
		my $rec = { %$signed, sig_mldsa => encode_base64($raw, '') };
		$sign_ed->($rec);
		is(&subs::crest_verify_record($rec), 0, 'an undersize ML-DSA-65 signature is refused');
		is($openssl_calls->(), 0, 'and openssl is never called for it');
	}
}

# --- an old pure Ed25519 record (no alg) still verifies ----------------------
{
	my ($ed_pub, $ed_priv) = ed_keypair();
	my $old = {
		uuid => 'old-crest', name => 'Old House', pubkey => encode_base64($ed_pub, ''),
		fingerprint => &subs::crest_fingerprint($ed_pub), issued => 1600000000000,
	};
	my $legacy = &subs::crest_sign_record($old, $ed_priv);
	is($legacy->{'alg'}, 'ed25519', 'a bare Ed25519 key signs as alg ed25519');
	ok(!$legacy->{'sig_mldsa'}, 'with no ML-DSA-65 signature');
	is(&subs::crest_verify_record($legacy), 1, 'and verifies');
	my $pre_alg = { %$legacy };
	delete $pre_alg->{'alg'};
	is(&subs::crest_verify_record($pre_alg), 0, 'dropping the signed alg field is refused');
	# a record written before the alg field existed: signed without alg
	require Crypt::PK::Ed25519;
	my $k = Crypt::PK::Ed25519->new;
	$k->import_key_raw($ed_priv, 'private');
	my $json = &subs::crest_canonical_json($old);
	my $record_old = { %$old, sig => encode_base64($k->sign_message($json), '') };
	is(&subs::crest_verify_record($record_old), 1, 'an old record with no alg field verifies as ed25519');
}

# --- a pure ML-DSA-65 record --------------------------------------------------
{
	my ($md_priv_pem, $md_pub_der) = mldsa_keypair();
	if (defined $md_priv_pem && length $md_priv_pem) {
		my $pure = {
			uuid => 'md-crest', name => 'MD House', alg => 'ml-dsa-65',
			pubkey_mldsa => encode_base64($md_pub_der, ''),
		};
		my $json = &subs::crest_canonical_json($pure);
		my $sig = &subs::crest_mldsa_sign($md_priv_pem, $json);
		ok(defined $sig && length($sig) == 3309, 'an ML-DSA-65 record signature is 3309 bytes');
		$pure->{'sig_mldsa'} = encode_base64($sig, '');
		is(&subs::crest_verify_record($pure), 1, 'a pure ML-DSA-65 record verifies');
		my $bad = { %$pure, name => 'Changed' };
		is(&subs::crest_verify_record($bad), 0, 'and a changed pure ML-DSA-65 record is refused');
	}
	else {
		skip('openssl has no ML-DSA-65', 3);
	}
}

done_testing();

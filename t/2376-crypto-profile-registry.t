# tests-for: perl/subroutines.pl lib/JawnOS/Domain/Tunnel.pm lib/JawnOS/Domain/Crypt.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Loader.pm
# covers:    the cryptographic profile has one algorithm registry (id -> use,
#            primitive, status, replacement) that drives the JHKY1 house-key
#            wrap alg map and the peer key-kind map. The tests pin id <->
#            implementation (wrap alg 1 X25519, alg 2 P-256; peer signatures
#            Ed25519), version negotiation from the blob's alg byte and the
#            key's own SPKI, downgrade refusal (no write under a legacy or
#            retired alg, and unwrap/verify refuse a retired one) and that a
#            hybrid row only counts when every half is present and verified.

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

my $root = root();
my $dir  = tempdir('jawnos-crypto-profile-XXXXXX', TMPDIR => 1, CLEANUP => 1);

# --- the registry itself ------------------------------------------------------
my @rows = @subs::crypto_profile;
cmp_ok(scalar @rows, '>', 0, 'the registry has rows');

my @statuses = qw(current fallback legacy retired planned);
my (%by_use, %seen_id, @shape_bad, @family_bad, @hybrid_bad, @replacement_bad);
foreach my $row (@rows) {
	my $use = $row->{'use'} // '';
	my $id  = $row->{'id'};
	$by_use{$use}++;
	my $label = "$use#" . (defined $id ? $id : 'undef');
	push @shape_bad, "$label (use/id)" unless length $use && defined $id;
	push @shape_bad, "$label (primitive)" unless length($row->{'primitive'} // '');
	push @shape_bad, "$label (status)" unless grep { ($row->{'status'} // '') eq $_ } @statuses;
	push @shape_bad, "$label (retire_after)" unless ($row->{'retire_after'} // '') =~ /^\d{4}-\d{2}-\d{2}$/;
	push @shape_bad, "$label (replacement)" unless exists $row->{'replacement'};
	push @family_bad, $label unless ($row->{'family'} // '') =~ /^(?:ec|rsa|lattice|code-based|hash-based|symmetric|hash)$/;
	$seen_id{"$use\0" . (defined $id ? $id : '')}++;
	if ($row->{'hybrid'}) {
		my $c = $row->{'components'};
		my %uniq = ref $c eq 'ARRAY' ? map { $_ => 1 } @{$c} : ();
		push @hybrid_bad, $label unless ref $c eq 'ARRAY' && scalar(@{$c}) >= 2
			&& scalar(keys %uniq) == scalar(@{$c});
	}
	elsif ($row->{'components'}) {
		push @hybrid_bad, $label;
	}
	if (($row->{'status'} // '') =~ /^(?:current|fallback|legacy)$/ && length($row->{'replacement'} // '')) {
		push @replacement_bad, $label
			unless &subs::crypto_profile_row($use, $row->{'replacement'});
	}
}
is_deeply(\@shape_bad, [], 'every row names its use, id, primitive, status, replacement and a dated retirement')
	or diag(join(', ', @shape_bad));
is_deeply(\@family_bad, [], 'and the assumption family it rests on') or diag(join(', ', @family_bad));
is_deeply([ grep { $_ > 1 } values %seen_id ], [], 'ids are unique within a use');
is_deeply(\@hybrid_bad, [], 'a hybrid row lists at least two distinct components and nothing else does')
	or diag(join(', ', @hybrid_bad));
is_deeply(\@replacement_bad, [], 'every current, fallback or legacy row names a replacement that is itself in the registry')
	or diag(join(', ', @replacement_bad));
ok($by_use{'house_key_wrap'} && $by_use{'peer_signature'}, 'the wrap and peer signature maps share the one registry');

# id <-> implementation: the row names the key class and the algorithm the
# wrap paths run, and that class really exists.
my $wrap1 = &subs::crypto_profile_row('house_key_wrap', 1);
is($wrap1->{'key_class'}, 'Crypt::PK::X25519', 'alg 1 names the X25519 key class');
is($wrap1->{'algo'}, 'x25519', 'and the x25519 implementation');
my $wrap2 = &subs::crypto_profile_row('house_key_wrap', 2);
is($wrap2->{'key_class'}, 'Crypt::PK::ECC', 'alg 2 names the ECC key class');
is($wrap2->{'algo'}, 'ecdh-p256', 'and the P-256 ECDH implementation');
ok(eval { require Crypt::PK::X25519; 1 }, 'the alg 1 implementation loads');
ok(eval { require Crypt::PK::ECC; 1 }, 'the alg 2 implementation loads');

# --- the house-key wrap map ---------------------------------------------------
my $house_key = 'K' x 32;

require Crypt::PK::X25519;
my $x = Crypt::PK::X25519->new;
$x->generate_key;
is(&subs::house_key_wrap_alg($x), 1, 'an X25519 device key resolves to alg 1 from the registry');
my $blob1 = &subs::house_key_wrap($house_key, $x);
my $raw1 = defined $blob1 ? decode_base64($blob1) : '';
is(substr($raw1, 0, 5), 'JHKY1', 'alg 1 wraps the house key in a JHKY1 blob');
is(unpack('C', substr($raw1, 5, 1)), 1, 'whose alg byte is the registry id');
is(&subs::house_key_unwrap($blob1, $x), $house_key, 'and the X25519 device key unwraps it');

require Crypt::PK::ECC;
my $p = Crypt::PK::ECC->new;
$p->generate_key('secp256r1');
is(&subs::house_key_wrap_alg($p), 2, 'a P-256 device key resolves to alg 2 from the registry');
my $blob2 = &subs::house_key_wrap($house_key, $p);
my $raw2 = defined $blob2 ? decode_base64($blob2) : '';
is(unpack('C', substr($raw2, 5, 1)), 2, 'the P-256 blob carries alg byte 2');
is(&subs::house_key_unwrap($blob2, $p), $house_key, 'and the P-256 device key unwraps it');

# A bare Ed25519 key is not silently converted (the house-key rule): the
# registry has no current wrap row for its class.
require Crypt::PK::Ed25519;
my $ed = Crypt::PK::Ed25519->new->generate_key;
is(&subs::house_key_wrap_alg($ed), undef, 'a bare Ed25519 key resolves to no wrap alg');
is(&subs::house_key_wrap($house_key, $ed), undef, 'and house_key_wrap refuses it rather than guessing');

# --- version negotiation from the blob's alg byte -----------------------------
my $re_alg = sub {
	my ($blob64, $id) = @_;
	my $raw = decode_base64($blob64);
	substr($raw, 5, 1) = pack('C', $id);
	return encode_base64($raw, '');
};
is(&subs::house_key_unwrap($re_alg->($blob1, 2), $x), undef,
	'an X25519 device refuses a blob whose alg byte says P-256');
is(&subs::house_key_unwrap($re_alg->($blob2, 1), $p), undef,
	'a P-256 device refuses a blob whose alg byte says X25519');
is(&subs::house_key_unwrap($re_alg->($blob1, 3), $x), undef,
	'an alg 3 blob refuses a classical-only device');
is(&subs::house_key_unwrap($re_alg->($blob1, 99), $x), undef,
	'an id the registry does not know unwraps nothing');

# --- downgrade refusal --------------------------------------------------------
# Retiring an algorithm is an edit to one row: legacy stops new writes while a
# stored blob still opens; retired refuses both.
{
	my $was = $wrap1->{'status'};
	$wrap1->{'status'} = 'legacy';
	is(&subs::house_key_wrap_alg($x), undef, 'a legacy alg is never the writer\'s choice');
	is(&subs::house_key_wrap($house_key, $x), undef, 'so no new wrap is minted under it');
	is(&subs::house_key_unwrap($blob1, $x), $house_key, 'while the stored blob still unwraps');
	$wrap1->{'status'} = 'retired';
	is(&subs::house_key_wrap($house_key, $x), undef, 'a retired alg mints no wrap either');
	is(&subs::house_key_unwrap($blob1, $x), undef, 'and unwrap refuses the retired alg');
	is(&subs::house_key_unwrap($blob2, $p), $house_key, 'leaving another current alg untouched');
	$wrap1->{'status'} = $was;
	is(&subs::house_key_unwrap($blob1, $x), $house_key, 'with the row restored the blob opens again');
}

# --- hybrid rows need every half ------------------------------------------------
my $hybrid = &subs::crypto_profile_row('house_key_wrap', 3);
ok($hybrid && $hybrid->{'hybrid'}, 'alg 3 is declared a hybrid row');
is($wrap1->{'status'}, 'fallback', 'alg 1 is the classical fallback row');
is($wrap2->{'status'}, 'fallback', 'alg 2 is the classical fallback row');
is($hybrid->{'status'}, 'current', 'and the hybrid alg 3 is the current writer');
is_deeply($hybrid->{'components'}, [ 'x25519', 'mlkem768' ], 'listing both halves');
is(&subs::crypto_profile_hybrid_ok($hybrid, { x25519 => 1, mlkem768 => 1 }), 1,
	'a hybrid envelope counts when both halves verify');
is(&subs::crypto_profile_hybrid_ok($hybrid, { x25519 => 1 }), 0,
	'and not with the classical half alone');
is(&subs::crypto_profile_hybrid_ok($hybrid, { x25519 => 1, mlkem768 => 0 }), 0,
	'nor when a half fails to verify');
is(&subs::crypto_profile_hybrid_ok($wrap1, { x25519 => 1 }), 0,
	'a classical row is not a hybrid envelope');
my $sig_hybrid = &subs::crypto_profile_row('peer_signature', 'ed25519+ml-dsa-65');
ok($sig_hybrid && $sig_hybrid->{'hybrid'}, 'the peer hybrid kind is declared too');
is(&subs::crypto_profile_hybrid_ok($sig_hybrid, { 'ed25519' => 1 }), 0,
	'one signature half never carries it');
is(&subs::crypto_profile_hybrid_ok($sig_hybrid, { 'ed25519' => 1, 'ml-dsa-65' => 1 }), 1,
	'both signature halves do');

# --- the peer key-kind map ----------------------------------------------------
my $peer_key = "$dir/peer.key";
my $peer_pub_file = "$dir/peer.pub";
is(system('openssl', 'genpkey', '-algorithm', 'ED25519', '-out', $peer_key), 0,
	'openssl mints an Ed25519 peer key');
is(system('openssl', 'pkey', '-in', $peer_key, '-pubout', '-out', $peer_pub_file), 0,
	'and exports its public half');
my $peer_pem = read_file($peer_pub_file);
is(&subs::peer_key_kind($peer_pem), 'ed25519',
	'an Ed25519 PEM key names the registry\'s current peer kind');
my $peer_row = &subs::crypto_profile_row('peer_signature', 'ed25519');
is($peer_row->{'openssl_alg'}, 'ED25519', 'the kind names the openssl algorithm a new peer key uses');

# The peer row's SPKI shape is the one a real Ed25519 key exports: the key
# bytes a key-kind map reads are the DER prefix and length the row declares.
my $der = decode_base64(do {
	my ($b64) = $peer_pem =~ /-----BEGIN PUBLIC KEY-----(.+?)-----END PUBLIC KEY-----/s;
	$b64 =~ s/\s+//g;
	$b64;
});
is(length($der), $peer_row->{'spki_len'}, 'the Ed25519 SPKI length matches the registry');
is(substr($der, 0, length(pack('H*', $peer_row->{'spki_prefix'}))),
	pack('H*', $peer_row->{'spki_prefix'}), 'and so does its DER prefix');

my $msg = "POST\n/manager/peer?x=1\n1700000000\nabcdef123456\n" . ('a' x 64) . "\nexample";
my $msg_file = "$dir/msg";
my $sig_file = "$dir/sig";
write_file($msg_file, $msg);
is(system('openssl', 'pkeyutl', '-sign', '-inkey', $peer_key, '-rawin',
	'-in', $msg_file, '-out', $sig_file), 0, 'openssl signs the peer message');
my $peer_sig = read_file($sig_file);

{
	require File::Temp;
	my @tmp;
	no warnings 'redefine', 'once';
	local *subs::peer_temp_file = sub {
		my ($tag) = @_;
		my ($fh, $path) = File::Temp::tempfile('peer_' . ($tag || 'tmp') . '_XXXXXXXX',
			DIR => $dir, UNLINK => 0);
		close $fh;
		push @tmp, $path;
		return $path;
	};

	is(&subs::peer_verify_signature($peer_pem, $peer_sig, $msg), 1,
		'an Ed25519 peer signature verifies through the key-kind map');
	is(&subs::peer_verify_signature($peer_pem, $peer_sig, $msg . 'x'), 0,
		'and a changed message is refused');
	is(&subs::signature_verify($peer_pem, $msg, encode_base64($peer_sig, '')), 1,
		'the shared device/peer verify accepts the current kind');
	is(&subs::signature_verify($peer_pem, $msg . 'x', encode_base64($peer_sig, '')), 0,
		'and refuses a changed message');

	# A retired peer kind verifies nothing, before any openssl or CryptX runs.
	my $was = $peer_row->{'status'};
	$peer_row->{'status'} = 'retired';
	is(&subs::peer_key_kind($peer_pem), undef, 'a retired peer kind names no key kind');
	is(&subs::peer_verify_signature($peer_pem, $peer_sig, $msg), 0,
		'and its signatures never verify');
	is(&subs::signature_verify($peer_pem, $msg, encode_base64($peer_sig, '')), 0,
		'through the shared verify too');
	$peer_row->{'status'} = $was;
	is(&subs::peer_verify_signature($peer_pem, $peer_sig, $msg), 1,
		'restored, the signature verifies again');

	# A legacy kind is still readable: an RSA key pinned by an older peer.
	my $rsa_key = "$dir/rsa.key";
	my $rsa_pub = "$dir/rsa.pub";
	if (system('openssl', 'genrsa', '-out', $rsa_key, '2048') == 0) {
		system('openssl', 'pkey', '-in', $rsa_key, '-pubout', '-out', $rsa_pub) == 0;
		my $rsa_pem = read_file($rsa_pub);
		my $rsa_row = &subs::crypto_profile_row('peer_signature', 'rsa-sha256');
		is($rsa_row->{'status'}, 'legacy', 'an RSA peer key is the legacy kind');
		is(&subs::peer_key_kind($rsa_pem), 'rsa-sha256', 'and its PEM names that kind');
	}
	else {
		skip('openssl genrsa unavailable', 2);
	}

	# A key kind that is not a peer signature at all names nothing.
	my $curve_key = "$dir/curve.key";
	my $curve_pub = "$dir/curve.pub";
	system('openssl', 'genpkey', '-algorithm', 'EC', '-pkeyopt', 'ec_paramgen_curve:P-256',
		'-out', $curve_key) == 0;
	system('openssl', 'pkey', '-in', $curve_key, '-pubout', '-out', $curve_pub) == 0;
	my $curve_pem = read_file($curve_pub);
	is(&subs::peer_key_kind($curve_pem), undef, 'a P-256 browser key is not a peer signature kind');
	is(&subs::signature_verify($curve_pem, $msg, encode_base64($peer_sig, '')), 0,
		'and never verifies as one');
	unlink @tmp;
}

# new peer keys follow the registry's current row, and a retired row mints none
{
	my $home = tempdir('jawnos-peer-home-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	local $subs::home_dir = $home;
	my ($key, $pub) = &subs::peer_key_paths();
	ok(-s $key, 'peer_key_paths mints a peer key');
	ok(-s $pub, 'and writes its public half');
	my $minted_pem = -e $pub ? read_file($pub) : '';
	is(&subs::peer_key_kind($minted_pem), 'ed25519',
		'whose kind is the registry\'s current peer kind')
		or diag('pem=[' . $minted_pem . '] status=' . $peer_row->{'status'});

	my $was = $peer_row->{'status'};
	$peer_row->{'status'} = 'retired';
	{ my $home2 = tempdir('jawnos-peer-home2-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	  local $subs::home_dir = $home2;
	  my ($key2, $pub2) = &subs::peer_key_paths();
	  ok(!-s $key2, 'a retired peer kind mints no new peer key');
	}
	$peer_row->{'status'} = $was;
}

done_testing();

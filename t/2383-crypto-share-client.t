# tests-for: public/js/universal/08_device_shares_shadow_mode.js public/js/manager/security/01_house_key.js t/lib/share_crypto_wrap.pl t/lib/share_crypto_harness.js docs/house-key-phase2.md docs/crypto-profile.md
# covers:    the browser/desktop device half of crypto profile S2: the share
#            key pair gains an ML-KEM-768 half where WebCrypto has it, the
#            house is told its SPKI DER as share_pubkey_kem, jawnosShareCrypto
#            unwraps the alg 3 hybrid blob (X25519 + ML-KEM-768 under the
#            x25519+mlkem768 context) while legacy alg 1 shares still open, and
#            the malformed / downgraded / wrong-key cases are refused.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use JawnOSTest;

my $root = root();
my $share_js = read_file("$root/public/js/universal/08_device_shares_shadow_mode.js");
my $house_js = read_file("$root/public/js/manager/security/01_house_key.js");

# --- the client module carries the hybrid construction -------------------------
like($share_js, qr/jawnos\/house-key\/v1\/x25519\+mlkem768/, 'the hybrid context label is the server own');
like($share_js, qr/function mlkemSupported\b/, 'the module probes WebCrypto ML-KEM support');
like($share_js, qr/encapsulateBits/, 'the probe reads encapsulateBits');
like($share_js, qr/decapsulateBits/, 'the probe reads decapsulateBits');
like($share_js, qr/function generateMlkem\b/, 'the module can mint an ML-KEM-768 key pair');
like($share_js, qr/generateKey\(\{ name: 'ML-KEM-768' \}/, 'with the FIPS 203 algorithm name');
like($share_js, qr/function generate\(\) \{\s*return crypto\.subtle\.generateKey\(\{ name: 'X25519' \}/, 'the X25519 key stays the primary share key');
like($share_js, qr/var MLKEM_CT_BYTES = 1088;/, 'the ML-KEM-768 ciphertext length is pinned');
like($share_js, qr/if \(alg === 1\) \{/, 'unwrap keeps the alg 1 legacy branch');
like($share_js, qr/if \(alg !== 3\) \{ return Promise\.reject\(new Error\('unsupported key blob'\)\); \}/, 'only alg 1 and alg 3 are accepted');
like($share_js, qr/if \(!mlkemPrivateKey\) \{ return Promise\.reject\(new Error\('ML-KEM-768 key is missing'\)\); \}/, 'alg 3 refuses without the ML-KEM-768 private key (no downgrade)');
like($share_js, qr/kctLen !== MLKEM_CT_BYTES/, 'a ciphertext length that is not 1088 is refused');
like($share_js, qr/if \(ephLen !== 44\) \{ return Promise\.reject\(new Error\('bad X25519 key length'\)\); \}/, 'the ephemeral X25519 SPKI must be the fixed 44-byte structure');
like($share_js, qr/kemSs\.length !== 32/, 'a bad ML-KEM shared secret length is refused');
like($share_js, qr/function aesKeyHybrid\(xShared, kemSs, ephSpki, ownSpki, kemCt\)/, 'the hybrid KDF takes both secrets and both publics');
like($share_js, qr/cat\(\[ctxH, \[0\], xShared, \[0\], kemSs, \[0\], ephSpki, \[0\], ownSpki, \[0\], kemCt\]\)/, 'the KDF concatenation matches Tunnel.pm NUL-separated order');
like($share_js, qr/additionalData: ctxH, tagLength: 128/, 'AES-GCM uses the hybrid context as AAD and a 128-bit tag');
like($share_js, qr/mlkemSupported: mlkemSupported, generate: generate, generateMlkem: generateMlkem/, 'the new helpers are exported');

# --- the Security page registers the hybrid half and passes the key to unwrap --
like($house_js, qr/function freshKemKey\b/, 'the share key loader mints an ML-KEM-768 key beside the X25519 one');
like($house_js, qr/S\.generateMlkem\(\)/, 'using the module generator');
like($house_js, qr/idbPut\('share_kem_key', pair\.privateKey\)/, 'the ML-KEM-768 private key is kept in IndexedDB');
like($house_js, qr/idbPut\('share_kem_spki', S\.b64\(spki\)\)/, 'and its public SPKI DER beside it');
like($house_js, qr/function withKemKey\(got\)/, 'an existing device gains the hybrid half when the platform has it');
like($house_js, qr/if \(got\.kemSpki\) \{ data\.share_pubkey_kem = S\.b64\(got\.kemSpki\); \}/, 'share_pubkey_kem is posted only when the device has the KEM half');
like($house_js, qr/\{ share_pubkey: got\.pub \}/, 'share_pubkey is still posted as before');
like($house_js, qr/unwrap\(mine\.wrapped, got\.key, got\.spki, got\.kemKey\)/, 'the release path hands the ML-KEM-768 key to unwrap');

# --- the real crypto in Node WebCrypto against the real Perl wrap --------------
my $node = `command -v node 2>/dev/null`;
chomp $node;
SKIP: {
	skip 'node is not installed', 20 unless $node && -x $node;
	for my $f ( "$root/public/js/universal/08_device_shares_shadow_mode.js", "$root/public/js/manager/security/01_house_key.js" ) {
		my $check = `$node --check '$f' 2>&1`;
		is($? >> 8, 0, "node --check parses $f") or diag($check);
	}
	my $dir = tempdir('jawnos-share-client-XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $out = "$dir/harness.json";
	my $harness = `$node '$root/t/lib/share_crypto_harness.js' '$root' '$out' 2>&1`;
	is($? >> 8, 0, 'the share crypto harness runs') or diag($harness);
	my $data = eval { JSON::PP::decode_json(read_file($out)) } || { results => [] };
	my @results = @{ $data->{'results'} || [] };
	is(scalar @results, 17, 'the harness reported every check');
	my $mlkem_ok = 1;
	for my $r ( @results ) {
		if (($r->[0] // '') =~ /WebCrypto ML-KEM-768 is available/ && !$r->[1]) { $mlkem_ok = 0; }
		ok($r->[1], $r->[0] . ((defined $r->[2] && length $r->[2]) ? " [$r->[2]]" : ''));
	}
	if (!$mlkem_ok) {
		diag('WebCrypto ML-KEM-768 is missing in this Node: the device would keep the alg 1 fallback');
	}
}

# --- the server helper the client depends on still validates the SPKI shape ----
like(read_file("$root/lib/JawnOS/Domain/House2.pm"), qr/sub house_key_share_kem_public\b/,
	'the server still validates the base64 SPKI DER ML-KEM-768 half the client posts');

done_testing();

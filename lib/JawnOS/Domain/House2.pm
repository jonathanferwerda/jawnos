package subs;

# House2: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $crockford_alphabet;
our $database;
our $device;
our $gb;
our $house_key_password_context;
# --- the recovery share -------------------------------------------------------
# The house key sealed to a password rather than to a machine: what survives
# ~/.house.key. It is a way back in, not a login.
#
# Argon2id everywhere: if the OpenSSL under this Perl predates 3.2, the
# reference `argon2` tool performs the same derivation with the same
# parameters and produces the same bytes (the probe asserts it). Only when
# neither exists does a new share fall back to scrypt, then PBKDF2 at 600k.
# The blob records the descriptor and the salt, so any machine can reopen it
# with either provider.
#
# The salt is a printable base64 string, not raw bytes: the command line takes
# its salt as an argument, and both providers must hash identical bytes.
our $house_key_password_magic;
# --- paper shares -------------------------------------------------------------
# A share meant for paper is Crockford base32, uppercase and grouped, because it
# may be written by hand: no case, no +/=, and I/L/O read as 1/1/0. The PS1
# prefix names the format; the gate still accepts the old base64 codes.
our $shamir_paper_prefix;

sub house_key_password_open {
	my ($blob64, $password) = @_;
	return undef unless defined $blob64 && length $blob64;
	return undef unless defined $password && length $password;
	my $blob = eval { decode_base64($blob64) };
	return undef unless defined $blob && length $blob;
	return undef unless length($blob) > 5 + 1 + 1 + 12 + 16;
	return undef unless substr($blob, 0, 5) eq $house_key_password_magic;
	my $dlen = unpack('C', substr($blob, 5, 1));
	return undef unless $dlen > 0 && length($blob) > 6 + $dlen + 1 + 12 + 16;
	my $desc = substr($blob, 6, $dlen);
	my $off = 6 + $dlen;
	my $slen = unpack('C', substr($blob, $off, 1)); $off += 1;
	return undef unless $slen > 0 && length($blob) > $off + $slen + 12 + 16;
	my $salt = substr($blob, $off, $slen); $off += $slen;
	my $iv = substr($blob, $off, 12); $off += 12;
	my $tag = substr($blob, $off, 16); $off += 16;
	my $ct = substr($blob, $off);
	return undef unless length $ct;
	my ($aes) = &house_key_password_kdf($password, $salt, 32, $desc);
	return undef unless $aes;
	my $K = eval { Crypt::AuthEnc::GCM::gcm_decrypt_verify('AES', $aes, $iv, $house_key_password_context, $ct, $tag) };
	return (defined $K && length $K) ? $K : undef;
}

# Legacy (v0.1.959): the password is no longer a recovery share, so no login or
# route calls this. The seal/open primitives remain for the old sealed blobs and
# for their probe; nothing mints a new share.
sub password_share_store {
	my ($password, $suds, $force) = @_;
	return 0 unless defined $password && length $password;
	return 0 unless defined $suds && length $suds;
	my $q = &db_query('select uuid, value from settings where app = ? and setting = ? order by server_time desc limit 1', '__president', 'password_share');
	my $row = $q ? $q->hashes->[0] : undef;
	return 1 if $row && $row->{'value'} && !$force;
	my $sealed = &house_key_password_seal($suds, $password);
	return 0 unless $sealed;
	my $now = &rightNow();
	if ($row) {
		&db_update('settings', { value => $sealed, server_time => $now }, { uuid => $row->{'uuid'} });
	}
	else {
		&db_insert('settings', { app => '__president', setting => 'password_share', device => 'all', value => $sealed, timestamp => $now, server_time => $now });
	}
	return 1;
}

# --- Shamir over GF(256) ------------------------------------------------------
# Splitting the house key so no one holder can unwrap it. The field is the one
# AES uses (x^8 + x^4 + x^3 + x + 1); subtraction is XOR, and each byte of the
# secret is split independently with a random polynomial of degree k-1.
#
# A share is { x => 1..255, y => the same length as the secret }. The field
# arithmetic is checked against known AES vectors and an exhaustive inverse
# sweep in the probe; three shares rebuild, two reveal nothing.
sub shamir_gf_mul {
	my ($a, $b) = @_;
	my $p = 0;
	for (1 .. 8) {
		$p ^= $a if $b & 1;
		my $carry = $a & 0x80;
		$a = ($a << 1) & 0xff;
		$a ^= 0x1b if $carry;
		$b >>= 1;
	}
	return $p;
}

sub shamir_gf_pow {
	my ($a, $n) = @_;
	my $r = 1;
	while ($n > 0) {
		$r = &shamir_gf_mul($r, $a) if $n & 1;
		$a = &shamir_gf_mul($a, $a);
		$n >>= 1;
	}
	return $r;
}

sub shamir_gf_inv {
	my ($a) = @_;
	return 0 if $a == 0;
	return &shamir_gf_pow($a, 254);
}

# shamir_split($secret, $k, $n) -> [ { x, y }, ... ]
sub shamir_split {
	my ($secret, $k, $n) = @_;
	return undef unless defined $secret && length $secret;
	$k ||= 3;
	$n ||= 5;
	return undef unless $k >= 2 && $k <= $n && $n <= 255;
	require Crypt::PRNG;
	my $len = length $secret;
	my @coeff = ($secret);
	push @coeff, Crypt::PRNG::random_bytes($len) for 2 .. $k;
	my @shares;
	foreach my $x (1 .. $n) {
		my $y = "\0" x $len;
		foreach my $b (0 .. $len - 1) {
			my $v = 0;
			foreach my $d (0 .. $k - 1) {
				my $c = ord(substr($coeff[$d], $b, 1));
				$v ^= &shamir_gf_mul($c, &shamir_gf_pow($x, $d)) if $c;
			}
			substr($y, $b, 1) = chr($v);
		}
		push @shares, { x => $x, y => $y };
	}
	return \@shares;
}

# shamir_combine([ { x, y }, ... ]) -> the secret, or undef
sub shamir_combine {
	my ($shares) = @_;
	return undef unless $shares && ref $shares eq 'ARRAY' && @{$shares} >= 2;
	my %seen;
	foreach my $s (@{$shares}) {
		return undef unless $s && ref $s eq 'HASH';
		my $x = $s->{'x'};
		my $y = $s->{'y'};
		return undef unless defined $x && $x =~ /^\d+$/ && $x >= 1 && $x <= 255;
		return undef if $seen{$x}++;
		return undef unless defined $y && length $y;
	}
	my $len = length $shares->[0]{'y'};
	foreach my $s (@{$shares}) { return undef unless length $s->{'y'} == $len; }
	my $out = "\0" x $len;
	foreach my $i (0 .. $#{$shares}) {
		my $xi = $shares->[$i]{'x'};
		my $li = 1;
		foreach my $j (0 .. $#{$shares}) {
			next if $i == $j;
			my $xj = $shares->[$j]{'x'};
			$li = &shamir_gf_mul($li, &shamir_gf_mul($xj, &shamir_gf_inv($xi ^ $xj)));
		}
		next if $li == 0;
		my $y = $shares->[$i]{'y'};
		foreach my $b (0 .. $len - 1) {
			my $v = &shamir_gf_mul($li, ord(substr($y, $b, 1)));
			substr($out, $b, 1) = chr(ord(substr($out, $b, 1)) ^ $v) if $v;
		}
	}
	return $out;
}

sub shamir_share_encode {
	my ($s) = @_;
	return undef unless $s && defined $s->{'x'} && defined $s->{'y'};
	return encode_base64(pack('C', $s->{'x'}) . $s->{'y'}, '');
}

sub crockford_encode {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my ($out, $acc, $bits) = ('', 0, 0);
	foreach my $b ( unpack('C*', $bytes) ) {
		$acc = (($acc << 8) | $b) & 0xffffffff;
		$bits += 8;
		while ($bits >= 5) {
			$bits -= 5;
			$out .= substr($crockford_alphabet, ($acc >> $bits) & 31, 1);
			$acc &= (1 << $bits) - 1;
		}
	}
	$out .= substr($crockford_alphabet, ($acc << (5 - $bits)) & 31, 1) if $bits;
	return $out;
}

sub crockford_decode {
	my ($str) = @_;
	return undef unless defined $str && length $str;
	$str = uc $str;
	$str =~ tr/ILO/110/;
	$str =~ s/[^0-9A-Z]//g;
	return undef unless length $str;
	my ($out, $acc, $bits) = ('', 0, 0);
	foreach my $ch ( split '', $str ) {
		my $v = index($crockford_alphabet, $ch);
		return undef if $v < 0;
		$acc = (($acc << 5) | $v) & 0xffffffff;
		$bits += 5;
		while ($bits >= 8) {
			$bits -= 8;
			$out .= chr(($acc >> $bits) & 255);
			$acc &= (1 << $bits) - 1;
		}
	}
	# a valid code leaves only zero padding bits
	return undef if $bits && $acc;
	return $out;
}

sub shamir_share_encode_paper {
	my ($s) = @_;
	return undef unless $s && defined $s->{'x'} && defined $s->{'y'};
	my $code = &crockford_encode(pack('C', $s->{'x'}) . $s->{'y'});
	return undef unless defined $code && length $code;
	$code =~ s/(.{5})/$1-/g;
	$code =~ s/-$//;
	return $shamir_paper_prefix . '-' . $code;
}

sub shamir_share_decode {
	my ($str) = @_;
	return undef unless defined $str && length $str;
	my $s = $str;
	$s =~ s/^\s+|\s+$//g;
	if ($s =~ /^\Q$shamir_paper_prefix\E[- ]?/i) {
		my $body = $s;
		$body =~ s/^\Q$shamir_paper_prefix\E[- ]?//i;
		my $raw = &crockford_decode($body);
		return undef unless defined $raw && length $raw >= 2;
		return { x => unpack('C', substr($raw, 0, 1)), y => substr($raw, 1) };
	}
	my $raw = eval { decode_base64($str) };
	return undef unless defined $raw && length $raw >= 2;
	return { x => unpack('C', substr($raw, 0, 1)), y => substr($raw, 1) };
}

# Save each paper code as a QR PNG under a private per-machine folder. The code
# goes through a 0600 temp file, never the command line, and the PNG is 0600.
# The data URI is for the one-time display; the file is what the person keeps.
sub shamir_qr_save {
	my ($codes, $label) = @_;
	return undef unless $codes && ref $codes eq 'ARRAY' && @{$codes};
	my $base = &home('~/.jawnos_paper_shares');
	require File::Path;
	eval { File::Path::make_path($base) };
	return undef unless -d $base;
	chmod 0700, $base;
	my $dir = $base . '/' . &rightNow() . '-' . &random_string_creator(6);
	eval { File::Path::make_path($dir) };
	return undef unless -d $dir;
	chmod 0700, $dir;
	my @images;
	my $n = 0;
	foreach my $code ( @{$codes} ) {
		next unless defined $code && length $code;
		$n++;
		my $tmp = "$dir/.text-$n";
		my $png = "$dir/share-$n.png";
		my $fh;
		unless (open $fh, '>', $tmp) { next; }
		print $fh $code;
		close $fh;
		chmod 0600, $tmp;
		my $ok = system('qrencode', '-o', $png, '-s', '6', '-l', 'Q', '-r', $tmp) == 0;
		unlink $tmp;
		next unless $ok && -s $png;
		chmod 0600, $png;
		my $bytes = &read_file($png);
		next unless defined $bytes && length $bytes;
		push @images, {
			index => $n,
			file => $png,
			data => 'data:image/png;base64,' . encode_base64($bytes, ''),
		};
	}
	my $readme = "$dir/README.txt";
	if (open my $rf, '>', $readme) {
		print $rf "These are paper shares of the house key. Any three rebuild it.\n";
		print $rf "Keep them apart, do not sync this folder, and print or copy them\n";
		print $rf "to separate places. The QR codes carry the share text.\n";
		close $rf;
		chmod 0600, $readme;
	}
	return {
		dir => $dir,
		label => $label || 'paper shares',
		images => \@images,
		missing => scalar(@{$codes}) - scalar(@images),
	};
}

# The threshold this house uses. The policy is not secret (3:5), so it sits in
# settings and syncs with everything else; the shares themselves never do.
sub shamir_policy {
	my $raw = eval { &setting_grabber({ app => '__president', setting => 'shamir' }) };
	if (defined $raw && $raw =~ /^(\d+):(\d+)$/) {
		my ($k, $n) = ($1, $2);
		return ($k, $n) if $k >= 2 && $k <= $n && $n <= 255;
	}
	return (3, 5);
}

# The recovery door's share path: decode whatever codes were pasted, require at
# least k, and hand back the combined secret. The caller still checks the
# canary; a wrong or partial set yields a string it refuses.
sub shamir_open_shares {
	my ($codes) = @_;
	return undef unless $codes && ref $codes eq 'ARRAY';
	my ($k) = &shamir_policy();
	my @decoded = grep { defined $_ } map { &shamir_share_decode($_) } @$codes;
	return undef if @decoded < $k;
	# shares of one split share a length; a stray code that decodes to another
	# length is a typo or the wrong paper, not a share
	my %by_len;
	$by_len{ length $_->{'y'} }++ for @decoded;
	my ($len) = sort { $by_len{$b} <=> $by_len{$a} } keys %by_len;
	my (@shares, %seen);
	foreach my $s (@decoded) {
		next unless length $s->{'y'} == $len;
		next unless $s->{'x'} >= 1 && $s->{'x'} <= 255;
		next if $seen{$s->{'x'}}++;
		push @shares, $s;
	}
	return undef if @shares < $k;
	@shares = @shares[0 .. $k - 1];
	my $secret = &shamir_combine(\@shares);
	return undef unless defined $secret && length $secret;
	return $secret;
}

# --- device-held shares -------------------------------------------------------
# A share can be stored sealed to a device instead of printed. The device makes
# an X25519 key just for this (not its login key: the browser's Ed25519 key is
# non-extractable and cannot agree), sends the public half here, and the server
# wraps one share to it. The server never sees a share in the clear.
#
# Recovery is the other direction: a machine with no key mints an ephemeral
# X25519 key, each holder unwraps its share and re-wraps it to that key, and the
# recovering machine combines the answers itself. The server only relays opaque
# blobs. At most one wrapped share is assigned per person, so one person with
# five devices is not a threshold.
# The ML-KEM-768 public half a device registered for its share key: base64 of
# the SPKI DER (the share key route stores that), or the PEM itself. Pinned to
# the exact FIPS 203 ML-KEM-768 SubjectPublicKeyInfo OpenSSL 3.5 exports -
# SEQUENCE(1206) { SEQUENCE(11) { OID 2.16.840.1.101.3.4.4.2 } BIT STRING },
# a 22-byte prefix and a 1206-byte length - so a malformed or oversized value,
# or a DER with the OID buried elsewhere, is refused instead of handed to
# openssl. Returns the PEM the wrap reads, or undef.
sub house_key_share_kem_public {
	my ($value) = @_;
	return undef unless defined $value && length $value;
	my $der;
	if (index($value, '-----BEGIN ') >= 0) {
		return undef unless $value =~ /-----BEGIN PUBLIC KEY-----(.+?)-----END PUBLIC KEY-----/s;
		my $b64 = $1;
		$b64 =~ s/\s+//g;
		return undef unless length($b64) <= 2400;
		$der = eval { decode_base64($b64) };
	}
	else {
		$value =~ s/\s+//g;
		return undef unless length($value) <= 2400;
		$der = eval { decode_base64($value) };
	}
	return undef unless defined $der && length($der) == 1206;
	return undef unless substr($der, 0, 22) eq pack('H*', '308204b2300b0609608648016503040402038204a100');
	return "-----BEGIN PUBLIC KEY-----\n" . encode_base64($der, "\n") . "-----END PUBLIC KEY-----\n";
}

# The alg name recorded beside a wrapped share: the registry row the blob's alg
# byte names (alg 3 -> x25519+mlkem768, alg 1 -> x25519).
sub house_key_share_alg_name {
	my ($wrapped) = @_;
	my $raw = eval { decode_base64($wrapped // '') };
	return 'x25519' unless defined $raw && length($raw) > 6 && substr($raw, 0, 5) eq 'JHKY1';
	my $row = &subs::crypto_profile_row('house_key_wrap', unpack('C', substr($raw, 5, 1)));
	return $row ? ($row->{'algo'} // '') : '';
}

# The device's share key as a wrap recipient: the X25519 half every device
# registers, plus the ML-KEM-768 half when it registered one. A device with
# both halves gets an alg 3 hybrid share; one with only X25519 gets the alg 1
# fallback. A stored value that is not a valid ML-KEM-768 key returns undef,
# so a corrupt row refuses the wrap instead of silently downgrading.
sub house_key_share_recipient {
	my ($device) = @_;
	return undef unless ref $device eq 'HASH';
	my $pubkey = $device->{'share_pubkey'} || '';
	return undef unless length $pubkey;
	my $raw = eval { decode_base64($pubkey) };
	return undef unless defined $raw && length($raw) == 32;
	require Crypt::PK::X25519;
	my $pk = Crypt::PK::X25519->new();
	return undef unless eval { $pk->import_key_raw($raw, 'public') };
	my $kem = $device->{'share_pubkey_kem'};
	return $pk unless defined $kem && length $kem;
	my $kem_pem = &house_key_share_kem_public($kem);
	return undef unless defined $kem_pem;
	return { x25519 => $pk, mlkem768 => $kem_pem };
}

# house_key_share_wrap($share, $pubkey_b64, $kem_pubkey_b64?) -> the blob or undef
# With the ML-KEM-768 half supplied the share is sealed as the alg 3 hybrid
# (both halves required, docs/crypto-profile.md); without it, the classical
# X25519 alg 1 fallback.
sub house_key_share_wrap {
	my ($share, $pubkey_b64, $kem_pubkey_b64) = @_;
	return undef unless defined $share && length $share;
	return undef unless defined $pubkey_b64 && length $pubkey_b64;
	my $raw = eval { decode_base64($pubkey_b64) };
	return undef unless defined $raw && length($raw) == 32;
	require Crypt::PK::X25519;
	my $pk = Crypt::PK::X25519->new();
	return undef unless eval { $pk->import_key_raw($raw, 'public') };
	if (defined $kem_pubkey_b64 && length $kem_pubkey_b64) {
		my $kem_pem = &house_key_share_kem_public($kem_pubkey_b64);
		return undef unless defined $kem_pem;
		return &house_key_wrap($share, { x25519 => $pk, mlkem768 => $kem_pem });
	}
	return &house_key_wrap($share, $pk);
}

# The current set is the newest set with any active shares. A recovery request
# names it, so a holder never releases a share from an older split (shares from
# two different splits never combine).
sub house_key_share_set_current {
	my $row = eval { &db_query('select set_id from house_key_shares where status = ? order by server_time desc, rowid desc limit 1', 'active')->hashes->[0] };
	return $row ? $row->{'set_id'} : '';
}

sub house_key_share_set_active {
	my ($set_id) = @_;
	return [] unless defined $set_id && length $set_id;
	my $rows = eval { &db_query('select * from house_key_shares where set_id = ? and status = ? order by share_index', $set_id, 'active')->hashes };
	return $rows || [];
}

sub house_key_share_set_count {
	my ($set_id) = @_;
	my $rows = &house_key_share_set_active($set_id);
	return scalar @{$rows};
}

sub house_key_share_for_device {
	my ($device_uuid, $set_id) = @_;
	return [] unless defined $device_uuid && length $device_uuid;
	my @args = ($device_uuid, 'active');
	my $sql = 'select * from house_key_shares where holder_device = ? and status = ?';
	if (defined $set_id && length $set_id) { $sql .= ' and set_id = ?'; push @args, $set_id; }
	$sql .= ' order by server_time desc';
	my $rows = eval { &db_query($sql, @args)->hashes };
	return $rows || [];
}

# Split $suds and wrap as many shares as there are eligible holders. The rest
# are returned as paper codes. Holders are device uuids; one per person (an
# unassigned device counts as its own holder key).
sub house_key_share_create_set {
	my ($suds, $holders) = @_;
	return undef unless defined $suds && length $suds;
	$holders = [] unless $holders && ref $holders eq 'ARRAY';
	# the owner migration attaches devices that predate the people table; doing it
	# here keeps the one-share-per-person rule honest on an older house
	&people_owner_ensure();
	my ($k, $n) = &shamir_policy();
	my $shares = &shamir_split($suds, $k, $n);
	return undef unless $shares;
	my $set_id = &random_string_creator(25);
	my $now = &rightNow();
	my (@assigned, @paper, @skipped, %holder_used, %device_seen);
	my $next = 0;
	foreach my $device_uuid ( @{$holders} ) {
		next unless defined $device_uuid && length $device_uuid;
		next if $device_seen{$device_uuid}++;
		my $device = eval { &db_select('paired_devices', undef, { uuid => $device_uuid, status => 'active' })->hashes->[0] };
		unless ($device) { push @skipped, { device => $device_uuid, why => 'no device' }; next; }
		my $pubkey = $device->{'share_pubkey'} || '';
		unless (length $pubkey) { push @skipped, { device => $device_uuid, why => 'no share key' }; next; }
		my $person = $device->{'person_uuid'} || '';
		my $holder_key = length $person ? 'p:' . $person : 'd:' . $device_uuid;
		if ($holder_used{$holder_key}) { push @skipped, { device => $device_uuid, why => 'person already holds one' }; next; }
		last if $next >= scalar @{$shares};
		my $share = $shares->[$next];
		my $raw = pack('C', $share->{'x'}) . $share->{'y'};
		my $wrapped = &house_key_share_wrap($raw, $pubkey, $device->{'share_pubkey_kem'});
		unless ($wrapped) { push @skipped, { device => $device_uuid, why => 'wrap failed' }; next; }
		my $made = eval {
			&db_insert('house_key_shares', {
				uuid => &random_string_creator(25),
				set_id => $set_id,
				share_index => $share->{'x'},
				holder_person => $person,
				holder_device => $device_uuid,
				alg => &house_key_share_alg_name($wrapped),
				wrapped => $wrapped,
				status => 'active',
				created => $now,
				server_time => $now,
			});
		};
		unless ($made) { push @skipped, { device => $device_uuid, why => 'not stored' }; next; }
		$holder_used{$holder_key} = 1;
		$next++;
		push @assigned, { device => $device_uuid, device_name => $device->{'name'}, person => $person, share_index => $share->{'x'} };
	}
	while ($next < scalar @{$shares}) {
		push @paper, &shamir_share_encode_paper($shares->[$next]);
		$next++;
	}
	# the policy is public and syncs; the shares themselves never leave wrapped
	&db_query('delete from settings where app = ? and setting = ?', '__president', 'shamir');
	&db_insert('settings', { app => '__president', setting => 'shamir', device => 'all', value => "$k:$n", timestamp => $now, server_time => $now });
	&db_query('delete from settings where app = ? and setting = ?', '__president', 'shamir_stale');
	return { set_id => $set_id, k => $k, n => $n, assigned => \@assigned, paper => \@paper, skipped => \@skipped };
}

# A revocation is a deletion: a wrapped share the device can no longer open is
# still a row a copy of the database carries.
sub house_key_share_revoke_device {
	my ($device_uuid) = @_;
	return unless defined $device_uuid && length $device_uuid;
	eval { &db_delete('house_key_shares', { holder_device => $device_uuid }) };
}

# Rotation makes every wrapped share useless (they open the old key) and leaves
# a note so the Recovery view can ask for a new set.
sub house_key_share_clear {
	my $had = eval { &db_query('select count(*) as n from house_key_shares')->hashes->[0]{'n'} } || 0;
	eval { &db_query('delete from house_key_shares') };
	eval { &db_query('delete from house_key_share_releases') };
	eval { &db_query('delete from house_key_share_requests') };
	if ($had) {
		my $now = &rightNow();
		&db_query('delete from settings where app = ? and setting = ?', '__president', 'shamir_stale');
		&db_insert('settings', { app => '__president', setting => 'shamir_stale', device => 'all', value => 'key_rotation', timestamp => $now, server_time => $now });
	}
	return $had;
}

# --- the recovery request -----------------------------------------------------
# A machine with no vault asks for shares. Its ephemeral public key is the only
# thing stored; holders re-wrap to it, and the server relays blobs it cannot
# open. The request lives for half an hour.
sub house_key_share_request_create {
	my ($pubkey_b64, $name, $kem_pubkey_b64) = @_;
	my $raw = eval { decode_base64($pubkey_b64 // '') };
	return undef unless defined $raw && length($raw) == 32;
	# An asker may advertise an ML-KEM-768 public key (base64 SPKI DER) beside
	# its ephemeral X25519 key so holders seal the share as the alg 3 hybrid; a
	# malformed key refuses the request, an absent one keeps the alg 1 path.
	my $kem_b64 = '';
	if (defined $kem_pubkey_b64 && length $kem_pubkey_b64) {
		my $kem_pem = &house_key_share_kem_public($kem_pubkey_b64);
		return undef unless defined $kem_pem;
		my $body = $kem_pem;
		$body =~ s/-----[^-]+-----//g;
		$body =~ s/\s+//g;
		$kem_b64 = $body;
	}
	my ($k, $n) = &shamir_policy();
	my $set_id = &house_key_share_set_current();
	my $have = length $set_id ? &house_key_share_set_count($set_id) : 0;
	my $uuid = &random_string_creator(25);
	my $code = &code_chars_make(6);
	my $now = &rightNow();
	my $made = eval {
		&db_insert('house_key_share_requests', {
			uuid => $uuid,
			code => $code,
			asker_pubkey => encode_base64($raw, ''),
			asker_pubkey_kem => $kem_b64,
			name => substr(($name // 'Recovering device'), 0, 60),
			need => $k,
			available => $have,
			set_id => $set_id,
			status => 'open',
			created => $now,
			server_time => $now,
		});
	};
	return undef unless $made;
	return { uuid => $uuid, code => $code, need => $k, have => $have, set_id => $set_id };
}

sub house_key_share_request_open {
	my ($uuid) = @_;
	return undef unless defined $uuid && length $uuid;
	my $row = eval { &db_select('house_key_share_requests', undef, { uuid => $uuid })->hashes->[0] };
	return undef unless $row;
	return undef unless ($row->{'status'} || '') eq 'open';
	return undef if (($row->{'server_time'} || 0) < &rightNow() - 1800000);
	return $row;
}

sub house_key_share_requests_open {
	my $rows = eval { &db_query('select * from house_key_share_requests where status = ? and server_time >= ? order by server_time desc', 'open', &rightNow() - 1800000)->hashes };
	return $rows || [];
}

sub house_key_share_release_add {
	my ($request_uuid, $device_uuid, $share_index, $wrapped) = @_;
	# A shunned device cannot release a house-key share.
	if (defined $device_uuid && length $device_uuid && &subs::device_identity_shunned(
		uuid => $device_uuid, paired_uuid => $device_uuid, peer_uuid => $device_uuid, machine_uuid => $device_uuid)) {
		return (0, 'shunned');
	}
	my $req = &house_key_share_request_open($request_uuid);
	return (0, 'no request') unless $req;
	return (0, 'no device') unless defined $device_uuid && length $device_uuid;
	return (0, 'no share') unless defined $share_index && $share_index =~ /^\d+$/;
	# Accept the alg 3 hybrid blob (X25519 + ML-KEM-768) when the asker
	# advertised an ML-KEM-768 key, and the alg 1 fallback; a malformed or
	# unknown blob is refused before it is stored (bounds from house_key_wrap).
	my ($blob_ok, $blob_why) = &house_key_share_blob_check($wrapped, (($req->{'asker_pubkey_kem'} || '') ne '') ? 1 : 0);
	return (0, $blob_why) unless $blob_ok;
	# the signed-in device must actually hold that share in the request's set
	my $row = eval { &db_select('house_key_shares', undef, { set_id => $req->{'set_id'}, holder_device => $device_uuid, share_index => $share_index, status => 'active' })->hashes->[0] };
	return (0, 'not yours') unless $row;
	my $exists = eval { &db_query('select uuid from house_key_share_releases where request_uuid = ? and share_index = ? limit 1', $request_uuid, $share_index)->hashes->[0] };
	return (1, 'already') if $exists;
	my $now = &rightNow();
	my $made = eval {
		&db_insert('house_key_share_releases', {
			uuid => &random_string_creator(25),
			request_uuid => $request_uuid,
			set_id => $req->{'set_id'},
			share_index => $share_index,
			holder_device => $device_uuid,
			wrapped => $wrapped,
			created => $now,
			server_time => $now,
		});
	};
	return $made ? (1, '') : (0, 'not stored');
}

sub house_key_share_blob_check {
	my ($wrapped, $asker_has_kem) = @_;
	return (0, 'no blob') unless defined $wrapped && length $wrapped;
	return (0, 'blob too large') if length($wrapped) > 64000;
	my $raw = eval { decode_base64($wrapped) };
	return (0, 'no blob') unless defined $raw && length $raw;
	return (0, 'not a key blob') unless length($raw) >= 5 + 1 + 2 + 12 + 16 && substr($raw, 0, 5) eq 'JHKY1';
	my $alg = unpack('C', substr($raw, 5, 1));
	my $head = 5 + 1 + 2;
	if ($alg == 1) {
		my $len = unpack('n', substr($raw, 6, 2));
		return (0, 'bad blob') unless $len == 44 && length($raw) >= $head + $len + 12 + 16;
		return (1, '');
	}
	if ($alg == 3) {
		return (0, 'asker has no ML-KEM-768 key') unless $asker_has_kem;
		my $eph_len = unpack('n', substr($raw, 6, 2));
		return (0, 'bad blob') unless $eph_len == 44 && length($raw) >= $head + $eph_len + 2 + 12 + 16;
		my $off = $head + $eph_len;
		my $kct_len = unpack('n', substr($raw, $off, 2)); $off += 2;
		return (0, 'bad blob') unless $kct_len == 1088 && length($raw) >= $off + $kct_len + 12 + 16;
		return (1, '');
	}
	return (0, 'unsupported key blob');
}

sub house_key_share_releases {
	my ($request_uuid) = @_;
	my $rows = eval { &db_query('select * from house_key_share_releases where request_uuid = ? order by share_index', $request_uuid)->hashes };
	return $rows || [];
}

sub house_key_share_cleanup {
	my $cutoff = &rightNow() - 3600000;
	eval { &db_query('delete from house_key_share_releases where server_time < ?', $cutoff) };
	eval { &db_query('delete from house_key_share_requests where server_time < ?', $cutoff) };
}

sub vault_read {
	my $device = &signatorial_designer();
	my $q = &db_query('select value, server_time from settings where app = ? and setting = ? and device = ? order by server_time desc limit 1', '__president', 'vault', $device);
	my $row = $q ? $q->hashes->[0] : undef;
	return unless $row && $row->{'value'};
	my $suds = &note_decrypter(&house_key(), $row->{'value'});
	return unless $suds;
	$suds =~ s/\s+$//;
	return ($suds, $row->{'server_time'});
}

sub vault_seed {
	my ($suds, $force) = @_;
	return unless $suds;
	$suds =~ s/\s+$//;
	return unless length $suds;
	my $device = &signatorial_designer();
	my $q = &db_query('select uuid from settings where app = ? and setting = ? and device = ? limit 1', '__president', 'vault', $device);
	my $row = $q ? $q->hashes->[0] : undef;
	return if $row && !$force;
	my $sealed = &note_encrypter(&house_key(), $suds);
	return unless $sealed;
	my $now = &rightNow();
	if ($row) {
		&db_update('settings', { value => $sealed, server_time => $now }, { uuid => $row->{'uuid'} });
	}
	else {
		&db_insert('settings', { app => '__president', setting => 'vault', device => $device, value => $sealed, timestamp => $now, server_time => $now });
	}
	return 1;
}

# A fingerprint of the suds, for the session: a session proves it was minted
# under the current key without ever carrying the key.
sub suds_id {
	my ($suds) = @_;
	return '' unless $suds;
	$suds =~ s/\s+$//;
	return &shorthand_name(md5_sum('suds:' . $suds), 12);
}

# Does this candidate unwrap the level-1 canary (the current password encrypted
# with itself)? That is the check authentication_passer always made, now usable
# on any candidate key.
sub suds_current {
	my ($suds) = @_;
	return 0 unless $suds;
	my $q = &db_select('security', ['credential'], { level => 1 });
	my $row = $q ? $q->hash : undef;
	my $credential = $row && $row->{'credential'};
	return 0 unless $credential;
	my $check = &subs::decrypter($suds, $credential);
	return 0 unless $check;
	return $check eq $suds ? 1 : 0;
}

# --- the door and the key -----------------------------------------------------
# The login password gets its own row (sealed with itself), apart from the level-1
# key canary, so a password change never re-keys the house: the key lives in the
# vault, the password only opens the door. On a machine that predates the door
# the two are still one thing; login_gate migrates it the first time it is used.
sub door_row {
	my $q = &db_select('security', ['uuid','credential'], { level => 'door' });
	return $q ? $q->hash : undef;
}

sub door_check {
	my ($typed) = @_;
	return 0 unless defined $typed && length $typed;
	my $row = &door_row();
	return 0 unless $row && $row->{'credential'};
	my $stored = &decrypter($typed, $row->{'credential'});
	return ($stored && !ref $stored && $stored eq $typed) ? 1 : 0;
}

sub door_set {
	my ($password) = @_;
	return 0 unless defined $password && length $password;
	my $sealed = &encrypter($password, $password);
	return 0 unless $sealed;
	my ($db,$database) = &database_grabber();
	my $now = &rightNow();
	&db_query('delete from security where level = ?', 'door');
	&db_insert('security', {
		level => 'door',
		credential => $sealed,
		database => $database,
		timestamp => $now,
		server_time => $now,
		uuid => &random_string_creator(30)
	});
	return 1;
}

# The login gate: (authorized, key). The key comes from this machine's vault;
# the password only has to open the door row. The house key itself is the root
# credential and opens the house in every state: with a door present it
# authorizes without touching the door, with no door it becomes the password,
# and a machine whose vault was lost heals its vault here. Neither password nor
# key ever travel in a session.
sub login_gate {
	my ($typed) = @_;
	return (0, undef) unless defined $typed && length $typed;
	my @vault = &vault_read();
	my $vault = $vault[0];
	if ($vault && &suds_current($vault)) {
		my $door = &door_row();
		if ($door) {
			return (1, $vault) if &door_check($typed);
			# the typed house key is stronger than any password: let it in and
			# leave the door exactly as it was
			return (&secure_compare($typed, $vault) ? (1, $vault) : (0, $vault));
		}
		if (&secure_compare($typed, $vault)) {
			&door_set($typed);
			return (1, $vault);
		}
		return (0, $vault);
	}
	if (&suds_current($typed)) {
		&vault_seed($typed, 1);
		&door_set($typed) unless &door_row();
		return (1, $typed);
	}
	return (0, undef);
}

# The pre-vault derivation: the newest active ticket carries a copy of the suds,
# wrapped with the ticket's own one-time key. Kept as the migration path.
sub legacy_suds {
	my $q = &db_query('select secret,password,suds,server_time from tickets where status = ? order by server_time desc limit 1', 'active');
	my $ticket = $q ? $q->hashes->[0] : undef;
	return unless $ticket && $ticket->{'suds'};
	my $secret = $ticket->{'secret'};
	# Decode in Perl: the ticket row is data, and a shell would expand $(...)
	# inside the quotes.
	my $ver = url_unescape decode_base64($secret // '');
	my $verification = &note_decrypter($ticket->{'password'}, $ver);
	my $vrai = eval { return decode_json $verification } || {};
	return unless $vrai->{'p'};
	my $suds = &note_decrypter($vrai->{'p'}, $ticket->{'suds'});
	return unless $suds;
	$suds =~ s/\s+$//;
	return ($suds, $ticket->{'server_time'});
}

# The live image's own key. firstboot writes the unlock code beside the house
# (~/UNLOCK-CODE.txt, mode 0600) so the machine opens without a gate; the code
# is the level-1 canary's own secret. The live-local session never passes
# through login_gate, so unless this is read the vault is never seeded there and
# every sealed write - the Exit backup above all - has no secret. suds_current
# judges the candidate, so a stale or wrong file is never a key.
sub local_code_suds {
	# The file sits beside the house (~/UNLOCK-CODE.txt). The Windows installer
	# writes it into the tree it launched the house from instead, because install
	# and launch can happen under two different homes: Setup runs elevated, then
	# the house starts as the person who owns the machine. Read both, and let the
	# canary judge the candidate - never the file's shape.
	my @paths = (&home('~/UNLOCK-CODE.txt'));
	my $tree = &install_dir();
	unless (defined $tree && length $tree) {
		$tree = eval {
			require JawnOS::Platform::Paths;
			JawnOS::Platform::Paths::tree_dir();
		};
	}
	if (defined $tree && length $tree) {
		push @paths, "$tree/unlock-code.txt", "$tree/UNLOCK-CODE.txt";
		# the Windows installer keeps it in the install root, one level up
		push @paths, "$tree/../unlock-code.txt", "$tree/../UNLOCK-CODE.txt";
	}
	foreach my $path (@paths) {
		next unless -e $path;
		my $text = eval { read_file($path) };
		next unless defined $text && length $text;
		# the file may be the bare code or a line of prose around it
		my ($code) = $text =~ /([0-9]{4,12})/;
		next unless defined $code;
		return $code if &suds_current($code);
	}
	return undef;
}

# The suds, resolved server-side. Sessions carry only suds_id now; nothing a
# client holds can produce the key.
sub session_suds {
	my ($c) = @_;
	# A bootstrap session is a password login that has not proved a device. It
	# may pair, restore or recover, but it never resolves the data key: the
	# password is a recovery share, not a way to read the house. Internal work
	# (no session) and every proved session still get the key.
	if ($c && ($c->session('bootstrap') || '') eq '1') { return undef; }
	return $gb::suds if $gb::suds;
	return eval { &suds_grabber() };
}

# A machine whose vault is gone can ask a linked machine for the house key
# over the signed peer rail. The asker supplies a one-time secret; the donor
# seals the key to it (see /manager/vault_share), so the key never travels
# naked and a replayed answer is useless. Only a key the local canary accepts
# is handed back: machines holding different keys are a different problem.
sub vault_pull_one {
	my ($rm, $seal) = @_;
	my $manager = $rm->{'manager'};
	$manager = 'https://' . $rm->{'ip'} . ':' . ($rm->{'port'} || '45545') unless $manager;
	return unless $manager;
	$gb::vault_pull_error = '';
	# A shunned peer is refused before any TLS dial or seal exchange (peer-TLS gate).
	if (&subs::device_identity_shunned(
		signatorial => $rm->{'signatorial'}, uuid => $rm->{'uuid'},
		peer_uuid => $rm->{'uuid'}, machine_uuid => $rm->{'uuid'}, mac => $rm->{'mac'})) {
		my $who = ($rm->{'signatorial'} || '') ? substr($rm->{'signatorial'}, 0, 8) : ($rm->{'ip'} || '?');
		$gb::vault_pull_error = 'house key refused: peer is shunned';
		eval { &subs::log_writer('vault pull refused from ' . $who . ': peer is shunned') };
		return;
	}
	my ($secure_manager, $verified) = &subs::peer_secure_url($rm, $manager);
	# The answer is the house key itself, so the connection that carries it must
	# be verified. A machine without the house CA, or a peer with no leaf on the
	# peer listener, has no verified route: refuse the pull rather than send the
	# one-time seal - and receive the key - over an unverified TLS rail.
	my ($ua, $why);
	if (!$verified) {
		$why = length &subs::peer_ca_file()
			? 'the peer listener is not verified'
			: 'the house CA is not enrolled (server/house-ca.pem is missing)';
	}
	else {
		$ua = Mojo::UserAgent->new();
		$ua->max_response_size(0);
		$why = 'the house CA could not be applied' unless &subs::peer_tls_verify($ua);
	}
	if ($why) {
		my $who = ($rm->{'signatorial'} || '') ? substr($rm->{'signatorial'}, 0, 8) : ($rm->{'ip'} || '?');
		$gb::vault_pull_error = 'house key refused over unverified TLS: ' . $why;
		eval { &subs::log_writer('vault pull refused from ' . $who . ': ' . $why) };
		return;
	}
	$manager = $secure_manager;
	# every request on the peer rail names this machine and carries a signature
	$ua->on(start => sub { my ($ua, $tx) = @_; &peer_sign_request($tx->req); });
	my $url = $manager . '/manager/vault_share?signatorial=' . &signatorial_designer() . '&seal=' . url_escape($seal);
	my $res = eval { $ua->inactivity_timeout(15)->get($url)->result };
	return unless $res && $res->is_success;
	my $json = eval { decode_json $res->body } || {};
	return unless $json->{'ok'} && $json->{'sealed'};
	my $suds = &note_decrypter($seal, $json->{'sealed'});
	$suds =~ s/\s+$// if $suds;
	return $suds;
}

# Whether a key pulled from a peer needs the re-seal walk. Adopting the key the
# house's own canary already names is not a rotation: an unreadable vault is
# locked, not stale, and re-sealing every sealed file to discover that is the
# wear this guard exists to stop. A key this machine can read and that differs
# is a real catch-up. A machine with no vault row at all may still hold content
# under a key it has lost, so that case is treated as one.
sub vault_pull_rekey_needed {
	my ($old, $pulled, $canary_ok, $vault_present) = @_;
	return 0 unless defined $pulled && length $pulled;
	return 1 if defined $old && length $old && $old ne $pulled;
	return 1 unless $canary_ok;
	return $vault_present ? 0 : 1;
}

sub vault_pull_from_peer {
	# once per five minutes per process; a keyless machine calls this on every
	# resolution, so it must not hammer the mesh
	my $opts = shift || {};
	my $now = &rightNow();
	return if $gb::vault_pull_last && $now - $gb::vault_pull_last < 300000;
	$gb::vault_pull_last = $now;
	my $controller = (defined $device && $device eq 'controller') ? 1 : 0;
	my ($db, $database) = &database_grabber();
	return unless $db;
	# a driver may name the peers it wants, so a probe never pulls a key from a
	# real machine (or counts a real machine's answer as the fixture's)
	my %only = map { $_ => 1 } @{ (ref $opts->{'only'} eq 'ARRAY') ? $opts->{'only'} : [] };
	my @peers = grep { ($_->{'signatorial'} || '') && ($_->{'manager'} || $_->{'ip'}) }
		grep { !(scalar keys %only) || $only{ $_->{'signatorial'} } }
		@{ &db_select('remote_machines')->hashes || [] };
	my @active = grep { ($_->{'connection'} || '') eq 'active' } @peers;
	my @rest = grep { ($_->{'connection'} || '') ne 'active' } @peers;
	@peers = (@active, @rest);
	splice @peers, 3;
	return unless scalar @peers;
	my $seal = &code_chars_make(40);
	foreach my $rm ( @peers ) {
		my $suds = eval { &vault_pull_one($rm, $seal) };
		next unless $suds;
		# A driver that named its peers is a probe: hand the key back for its own
		# check, but leave the live house untouched - no oldkey row, no marker, no
		# re-seal work. Only a real pull adopts the new key and keeps the old one.
		return $suds if scalar keys %only;
		# A pull is not a rotation. This runs whenever the local vault cannot be
		# validated - most often because the house is locked and a fresh process
		# cannot open it - and a peer can only hand over the key the house already
		# uses. Queueing a re-seal walk for that decrypted every sealed file to
		# find nothing to re-seal, on every such boot.
		my ($Kold) = &vault_read();
		my $vault_present = 0;
		my $vq = &db_select('settings', ['uuid'], { app => '__president', setting => 'vault', device => &signatorial_designer() });
		$vault_present = 1 if $vq && ($vq->hash || {})->{'uuid'};
		unless (&vault_pull_rekey_needed($Kold, $suds, &suds_current($suds), $vault_present)) {
			return $suds;
		}
		# The machine was offline during the rotation: its vault still holds the
		# key that was replaced. Keep that key as an oldkey row (wrapped under the
		# new key) so content sealed before the rotation still opens; dedupe so a
		# repeated pull never stacks rows.
		if (defined $Kold && length $Kold && $Kold ne $suds) {
			my $q = &db_select('security', ['credential'], { level => 'oldkey' });
			my $seen = 0;
			foreach my $row ( @{ ($q ? $q->hashes : []) } ) {
				next unless $row && $row->{'credential'};
				my $wrapped = &crypt_simple_unwrap($suds, $row->{'credential'});
				if (defined $wrapped && $wrapped eq $Kold) { $seen = 1; last; }
			}
			unless ($seen) {
				&db_insert('security', { level => 'oldkey', credential => &encrypter($suds, $Kold), database => $database, timestamp => $now, server_time => $now });
			}
		}
		# Mark the rotation pending and finish the re-seal; the marker lets the
		# resident loop on a controller (or rotation_resume_check on a worker)
		# finish what a crash interrupted. A pull never pushes: the machine that
		# rotated fans the key out, and a machine catching up only has its own
		# house to re-seal. A refresh replaces an existing marker rather than
		# adding a second. The oldkey row above is written first, so a crash
		# leaves the prior key reachable.
		my $mark = &encode_json({ before => $now, push => 0, phase => 'sweeping' });
		my $mq = &db_select('settings', ['uuid'], { app => '__president', setting => 'rotation_pending', device => 'all' });
		my $mrow = $mq ? $mq->hash : undef;
		if ($mrow && $mrow->{'uuid'}) {
			&db_update('settings', { value => $mark, server_time => $now }, { uuid => $mrow->{'uuid'} });
		}
		else {
			&db_insert('settings', { app => '__president', setting => 'rotation_pending', device => 'all', value => $mark, timestamp => $now, server_time => $now });
		}
		if ($controller) {
			# No Minion worker runs here: sweep the database in place, after the
			# marker and the oldkey row. Name the files phase and its totals, and
			# leave the marker for the resident rotation reseal loop, which walks
			# the sealed files and clears it when the walk and the push finish.
			my $counts = eval { &rotation_sweep($suds, $now, {}) } || {};
			my $counts_hash = {
				settings => $counts->{'settings'} || 0,
				security => $counts->{'security'} || 0,
				links => $counts->{'links'} || 0,
			};
			&rotation_marker_update({ phase => 'files', counts => $counts_hash });
			&rotation_progress_write({ phase => 'files', resealed => 0, files => 0, %{$counts_hash} });
		}
		else {
			# The key job's id lands in the marker before the file job is queued: a
			# fast file walk must see that the database sweep is still coming and
			# leave the marker to it rather than finalize a half-merged record.
			my $key_job = eval { &minion_grabber()->enqueue('key_reseal' => [ { before => $now, rotation => 1 } ] => { retries => 2 }) };
			&rotation_marker_update({ key_job => $key_job }) if $key_job;
			my $files_job = eval { &minion_grabber()->enqueue('folders_reseal' => [ { before => $now, budget => 600, rotation => 1 } ] => { attempts => 2 }) };
			&rotation_marker_update({ files_job => $files_job }) if $files_job;
		}
		return $suds;
	}
	return;
}

1;

# --- JawnQL hybrid node roles (decision 11) ---------------------------------
# The Rust jawnql-chunk policy has the same pure mapping for the engine; this
# is the Perl domain side used by the house roster. Callers supply measured
# facts (device class, power, always-on); this module only maps those facts to
# the stable role names so the rule is testable without a live machine.

my $house_role_truth = sub {
    my ($value) = @_;
    return 0 unless defined $value;
    return 1 if $value =~ /\A(?:1|true|yes|on|y|mains|ac|charging|charged|plugged)\z/i;
    return 0;
};

sub house_role_normalize {
    my ($role) = @_;
    $role = lc(defined $role ? "$role" : '');
    return 'server' if $role =~ /\A(?:server|primary|hub-server)\z/;
    return 'hub'    if $role =~ /\A(?:hub|always[-_]on[-_]mains)\z/;
    return 'leaf'   if $role =~ /\A(?:leaf|phone|mobile|tablet|handset)\z/;
    return 'member' if $role =~ /\A(?:member|computer|desktop|laptop|client)\z/;
    return '';
}

sub house_role_facts {
    my ($source) = @_;
    my $f = ref $source eq 'HASH' ? { %{$source} } : {};

    if ($house_role_truth->($f->{'local_facts'})) {
        $f->{'device'} = &device_setter() if !defined $f->{'device'} || !length $f->{'device'};
        if (ref $f->{'power'} ne 'HASH') {
            my $battery = eval { &battery_sample() };
            $f->{'power'} = $battery if ref $battery eq 'HASH';
        }
    }

    my $device = lc(join ' ', grep { defined && length }
        $f->{'device'}, $f->{'device_class'}, $f->{'kind'});
    my $explicit_role = house_role_normalize($f->{'role'});

    my $power = ref $f->{'power'} eq 'HASH' ? $f->{'power'}
              : ref $f->{'battery'} eq 'HASH' ? $f->{'battery'}
              : {};
    my $power_source = lc(join ' ', grep { defined && length }
        $f->{'power_source'}, $power->{'power_source'});
    my $power_status = lc(join ' ', grep { defined && length }
        $f->{'power_status'}, $power->{'status'});

    my $is_server = $house_role_truth->($f->{'is_server'})
        || $device eq 'server'
        || $device =~ /(?:^|[_\s-])server(?:$|[_\s-])/
        || $explicit_role eq 'server';
    my $battery_only = $house_role_truth->($f->{'battery_only'})
        || $device =~ /(?:mobile|phone|tablet|android|ios|handset)/
        || $explicit_role eq 'leaf';
    my $always_on = $house_role_truth->($f->{'always_on'})
        || $explicit_role eq 'hub';
    my $mains = $house_role_truth->($f->{'mains_powered'})
        || $house_role_truth->($f->{'on_mains'})
        || $house_role_truth->($f->{'mains'})
        || $house_role_truth->($power->{'mains_powered'})
        || $house_role_truth->($power->{'on_mains'})
        || $house_role_truth->($power->{'ac'})
        || $house_role_truth->($power->{'plugged'})
        || $power_source =~ /(?:^|[_\s-])(?:ac|mains|line|charger|charging)(?:$|[_\s-])/
        || $power_status =~ /\A(?:charging|charged|full|plugged)\z/;

    # An explicit non-server role is a measured classification, not a hint to
    # reclassify from the device string. Server remains first by decision 11.
    if ($explicit_role eq 'hub') {
        $always_on = 1;
        $mains = 1;
    }
    elsif ($explicit_role eq 'leaf') {
        $battery_only = 1;
        $always_on = 0;
    }
    elsif ($explicit_role eq 'member' && !$is_server) {
        $battery_only = 0;
    }

    return {
        is_server      => $is_server ? 1 : 0,
        always_on      => $always_on ? 1 : 0,
        mains_powered  => $mains ? 1 : 0,
        battery_only   => $battery_only ? 1 : 0,
        device         => $device,
        explicit_role  => $explicit_role,
    };
}

sub house_role_assign {
    my ($source) = @_;
    my $facts = house_role_facts($source);
    return 'server' if $facts->{'is_server'};
    return 'hub'    if $facts->{'always_on'} && $facts->{'mains_powered'};
    return 'leaf'   if $facts->{'battery_only'};
    return 'member';
}

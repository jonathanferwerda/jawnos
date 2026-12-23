package subs;

# Note: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Crypt::Simple;
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use File::Type;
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

our $NOTE_MEMO_MAX;
# ---- fast sealed-file opens --------------------------------------------------
#
# Rock and roll used to read the whole file, derive a key and decrypt every byte
# once per credential in the rotation history. Two facts make that unnecessary:
# a key can be tested on a short prefix (File::Type never looks past byte 5122),
# and a file that opened once will open with the same secret and standard next
# time. The helpers below read the container once, test keys on 16 KB, and remember
# the winner for as long as the file is unchanged. Nothing here changes the
# container: the bytes on disk stay exactly what openssl writes.
our $SEALED_PROBE_BYTES;
our $device;
our $gb;
our %m;
our %note_key_material;
our %note_memo;
our $note_memo_bytes;
our @note_memo_order;
our $note_security_memo;
# The verdict for a decrypted prefix. File::Type knows the formats it ships,
# but WebM/Matroska is EBML: it often comes back application/octet-stream. The
# old probes treated a webm path as good enough for *any* credential, so the
# first (wrong) secret won and the file was served as garbage. Sniff the
# plaintext's own magic first; it is the only thing that says the key is right.
# This is the house's primary sniffer: the table covers the media, documents,
# archives, executables and fonts a person actually stores, and text is
# recognised from its bytes rather than its extension. File::Type is only the
# last resort for a format the table does not name.
our $plaintext_ft;
# Open a sealed file, remembering the secret/standard that opened it. $range is
# an optional [ start, length ] (length undef means to the end). Returns a hash:
# data, secret, standard, verdict, total, start, length; or { unsatisfiable }.
# With $stream set (and no range, nopad, an in-process cipher and a non-PDF
# verdict) it returns { stream => 1, ct, spec, key, iv, total, ... } instead of
# the body, so the caller can pump the plaintext out a chunk at a time.
our %sealed_file_memo;

# Seal $content with the inner cipher, returning the openssl container (or undef).
sub note_seal_container {
	my ($content, $secret, $standard) = @_;
	my $spec = &note_cipher_spec($standard);
	if ($spec) {
		my $salt = &note_random_salt();
		return undef unless defined $salt && length $salt == 8;
		my $klen = $spec->{'keylen'} + $spec->{'ivlen'};
		my $kiv = eval { &note_kdf($secret, $salt, $klen) };
		return undef unless defined $kiv && length $kiv == $klen;
		my $key = substr($kiv, 0, $spec->{'keylen'});
		my $iv = substr($kiv, $spec->{'keylen'}, $spec->{'ivlen'});
		my $ct = eval {
			$spec->{'family'} eq 'ctr' ? &note_ctr_mode($spec)->encrypt($content, $key, $iv)
			                           : &note_cbc_mode($spec)->encrypt($content, $key, $iv)
		};
		return undef unless defined $ct;
		return 'Salted__' . $salt . $ct;
	}
	# not a cipher we can run in-process: let openssl do it. The bytes are raw -
	# base64 here only bought a 33% copy on each side.
	my $container = &note_openssl_run(['openssl', 'enc', '-e', '-' . $standard, '-pbkdf2'], $content, $secret);
	return undef unless defined $container && length $container;
	return $container;
}

sub note_encrypter {
	my ($secret, $content, $keep_newline) = @_;
	return undef unless defined $content && length $content;
	# The websocket hands text back as characters (an emoji is one code point,
	# not its four UTF-8 bytes). MD5 and the cipher both refuse a wide string,
	# so a message carrying an emoji, an accent or CJK text used to return undef
	# and never reach the thread. Seal the same UTF-8 bytes the rest of the
	# house stores, and note_decrypter hands the characters back.
	$content = encode_utf8($content) if utf8::is_utf8($content);
	# A new note loses one trailing newline. A re-seal must keep the plaintext
	# exactly: the note already lost that newline when it was first written, and
	# stripping again would quietly shorten it.
	$content =~ s/\r?\n$// unless $keep_newline;
	my $md5 = &shorthand_name(md5_sum($content), 5);
	my $standard = &note_encryption_standard();
	my $container = &note_seal_container($content, $secret, $standard);
	# never hand back a letter that cannot be read again
	return undef unless defined $container && length $container;
	my $almost_ready = encode_base64($container, '') . ':::---:::' . $standard . ':::---:::' . $md5;
	my $returner = &subs::encrypter($secret, $almost_ready);
	return $returner;
}

# Open an openssl container with the inner cipher; undef when it will not open.
# $nopad leaves the PKCS#7 padding on (the file path sniffs the plaintext by its
# own nose, so it asks for the bytes untouched). $limit decrypts only that many
# leading ciphertext bytes - enough to sniff a key without paying for the whole
# file. A limit is only meaningful with $nopad: a note needs its last block to
# strip PKCS#7, so a limited open returns the raw prefix instead.
sub note_open_container {
	my ($container, $secret, $standard, $nopad, $limit) = @_;
	my $spec = &note_cipher_spec($standard);
	if ($spec) {
		# The in-process families run with no openssl fallback: a wrong key then
		# costs nothing but a failed padding check, instead of two forked openssl
		# processes per attempt while the credential history is walked.
		return undef unless substr($container, 0, 8) eq 'Salted__' && length($container) > 16;
		my $salt = substr($container, 8, 8);
		my $ct = substr($container, 16);
		my $take = length $ct;
		if (defined $limit) {
			return undef unless $nopad;
			$take = $limit if $limit < $take;
			if ($spec->{'family'} eq 'cbc') {
				$take = int($take / $spec->{'ivlen'}) * $spec->{'ivlen'};
				$take = $spec->{'ivlen'} if $take == 0 && length($ct) >= $spec->{'ivlen'};
			}
		}
		my $chunk = $take == length($ct) ? $ct : substr($ct, 0, $take);
		my $material = &note_key_material($secret, $salt, $spec);
		return undef unless $material;
		return eval {
			$spec->{'family'} eq 'ctr' ? &note_ctr_mode($spec)->decrypt($chunk, $material->{'key'}, $material->{'iv'})
			                           : &note_cbc_mode($spec, $nopad)->decrypt($chunk, $material->{'key'}, $material->{'iv'})
		};
	}
	# a cipher we cannot run in-process: openssl, and a second try through the
	# legacy provider for the older ciphers
	my $plain = &note_openssl_open($container, $secret, $standard, 0, $nopad);
	return $plain if defined $plain && length $plain;
	return &note_openssl_open($container, $secret, $standard, 1, $nopad);
}

sub note_openssl_open {
	my ($container, $secret, $standard, $legacy, $nopad) = @_;
	my @args = ('openssl', 'enc', '-d', '-' . $standard, '-pbkdf2');
	push @args, '-provider', 'default', '-provider', 'legacy' if $legacy;
	push @args, '-nopad' if $nopad;
	return &note_openssl_run(\@args, $container, $secret);
}

# The file sealing is the very same container, read from and written to a path.
sub note_seal_bytes { my ($plain, $secret, $standard) = @_; return &note_seal_container($plain, $secret, $standard); }

sub note_open_bytes { my ($container, $secret, $standard, $nopad) = @_; return &note_open_container($container, $secret, $standard, $nopad); }

sub seal_file {
	my ($in_path, $out_path, $secret, $standard) = @_;
	my $plain = eval { &read_file($in_path) };
	return 0 unless defined $plain && length $plain;
	my $container = &note_seal_bytes($plain, $secret, $standard);
	return 0 unless defined $container && length $container;
	# Write beside the destination, then rename. The caller shreds the plaintext
	# on a true answer, so `-e` alone (or a short write) used to keep a broken
	# container and destroy the only good copy; it also must not damage an
	# existing file when this is an in-place re-seal.
	my $temp = $out_path . '.part.' . &random_string_creator(10);
	eval { &write_file($temp, $container) };
	my $ok = (-e $temp && (-s $temp || 0) == length($container)) ? 1 : 0;
	if (!$ok || !rename $temp, $out_path) {
		unlink $temp;
		return 0;
	}
	return 1;
}

# ZIP containers name themselves inside the archive: ODF and EPUB put an
# uncompressed `mimetype` first, OOXML leaves `[Content_Types].xml` and then
# `word/`, `xl/` or `ppt/`, and iWork leaves `Index/*.iwa`. The prefix is
# enough to read the local headers, so a .docx is not just "a zip".
sub zip_container_verdict {
	my ($head) = @_;
	my @names;
	my $mimetype = '';
	my $pos = 0;
	my $len = length $head;
	my $seen = 0;
	while ($pos + 30 <= $len && $seen++ < 512) {
		last unless substr($head, $pos, 4) eq "PK\x03\x04";
		my $flags = unpack('v', substr($head, $pos + 6, 2));
		my $method = unpack('v', substr($head, $pos + 8, 2));
		my $csize = unpack('V', substr($head, $pos + 18, 4));
		my $usize = unpack('V', substr($head, $pos + 22, 4));
		my $nlen = unpack('v', substr($head, $pos + 26, 2));
		my $elen = unpack('v', substr($head, $pos + 28, 2));
		last if $pos + 30 + $nlen > $len;
		my $name = substr($head, $pos + 30, $nlen);
		push @names, $name;
		my $data = $pos + 30 + $nlen + $elen;
		if ($name eq 'mimetype' && $method == 0 && $usize > 0 && $data + $usize <= $len) {
			$mimetype = substr($head, $data, $usize);
		}
		last if $flags & 0x08;    # data descriptor: the sizes here are not trustworthy
		my $next = $data + $csize;
		last if $next <= $pos;
		$pos = $next;
	}
	my %has = map { $_ => 1 } @names;
	$mimetype =~ s/^\s+|\s+$//g;
	return $mimetype if $mimetype =~ m{^application/(?:vnd\.oasis\.opendocument\.[a-z.+-]+|epub\+zip)$};
	# Apple iWork packages
	return 'application/vnd.apple.keynote' if $has{'Index/Presentation.iwa'};
	return 'application/vnd.apple.numbers' if $has{'Index/CalculationEngine.iwa'};
	return 'application/vnd.apple.pages' if $has{'Index/Document.iwa'};
	# Microsoft Office: macro-enabled flavours carry vbaProject.bin
	return 'application/vnd.ms-word.document.macroEnabled.12' if $has{'word/vbaProject.bin'};
	return 'application/vnd.ms-excel.sheet.macroEnabled.12' if $has{'xl/vbaProject.bin'};
	return 'application/vnd.ms-powerpoint.presentation.macroEnabled.12' if $has{'ppt/vbaProject.bin'};
	return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' if grep { m{^word/} } @names;
	return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' if grep { m{^xl/} } @names;
	return 'application/vnd.openxmlformats-officedocument.presentationml.presentation' if grep { m{^ppt/} } @names;
	return 'application/vnd.android.package-archive' if $has{'AndroidManifest.xml'} && $has{'classes.dex'};
	return 'application/java-archive' if $has{'META-INF/MANIFEST.MF'} && grep { m{\.class$} } @names;
	return 'application/vnd.ms-xpsdocument' if $has{'FixedDocSeq.fdseq'};
	return 'application/vnd.ms-package.3dmanufacturing-3dmodel+zip' if $has{'3D/3dmodel.model'};
	return 'application/vnd.openxmlformats-officedocument' if $has{'[Content_Types].xml'};
	return 'application/epub+zip' if $has{'META-INF/container.xml'};
	return 'application/zip';
}

# Legacy Office files are OLE2 compound documents. The directory's stream names
# say which program wrote it; the first directory sector is inside the prefix.
sub ole_container_verdict {
	my ($head) = @_;
	return undef if length($head) < 512;
	my $sector = unpack('v', substr($head, 30, 2));
	$sector = 512 if $sector < 128 || $sector > 65536;
	my $dir = unpack('V', substr($head, 48, 4));
	return undef if $dir == 0xFFFFFFFE || $dir > 1_000_000;
	my $off = ($dir + 1) * $sector;
	my $len = length $head;
	my $count = 0;
	while ($off + 128 <= $len && $count++ < 64) {
		my $nlen = unpack('v', substr($head, $off + 64, 2));
		last unless $nlen >= 2 && $nlen <= 64;
		my $name = substr($head, $off, $nlen - 2);
		$name =~ s/\x00//g;
		return 'application/msword' if $name eq 'WordDocument';
		return 'application/vnd.ms-excel' if $name eq 'Workbook' || $name eq 'Book';
		return 'application/vnd.ms-powerpoint' if $name eq 'PowerPoint Document';
		return 'application/vnd.openxmlformats-officedocument' if $name eq 'EncryptedPackage';
		$off += 128;
	}
	return undef;
}

sub plaintext_verdict {
	my ($head, $strict) = @_;
	return undef unless defined $head && length $head;
	# a zip is only the wrapper; decide what it holds before the generic table
	if (substr($head, 0, 4) eq "PK\x03\x04" || substr($head, 0, 4) eq "PK\x05\x06") {
		return &zip_container_verdict($head);
	}
	# OLE2 compound file: legacy .doc/.xls/.ppt (and encrypted OOXML)
	if (substr($head, 0, 8) eq "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1") {
		my $ole = &ole_container_verdict($head);
		return defined $ole ? $ole : 'application/x-ole-storage';
	}
	my @exact = (
		[ "\x1a\x45\xdf\xa3", 'video/webm' ],                  # EBML: webm / matroska
		[ "\x89PNG\r\n\x1a\n", 'image/png' ],
		[ "\xff\xd8\xff", 'image/jpeg' ],
		[ 'GIF87a', 'image/gif' ],
		[ 'GIF89a', 'image/gif' ],
		[ "\x00\x00\x01\x00", 'image/x-icon' ],
		[ "\x00\x00\x02\x00", 'image/x-icon' ],
		[ 'II*' . "\0", 'image/tiff' ],
		[ 'MM' . "\0*", 'image/tiff' ],
		[ '8BPS', 'image/vnd.adobe.photoshop' ],
		[ 'gimp xcf ', 'image/x-xcf' ],
		[ 'DDS ', 'image/vnd-ms.dds' ],
		[ 'KTX 11', 'image/ktx' ],
		[ "\x00\x00\x00\x0cjP  \r\n\x87\n", 'image/jp2' ],
		[ "\xff\x4f\xff\x51", 'image/jp2' ],
		[ "\x00\x00\x00\x0cJXL \r\n\x87\n", 'image/jxl' ],
		[ 'qoif', 'image/qoi' ],
		[ 'farbfeld', 'image/farbfeld' ],
		[ "v/1\x01", 'image/openexr' ],
		[ 'FLIF', 'image/flif' ],
		[ 'glTF', 'model/gltf-binary' ],
		[ '%PDF', 'application/pdf' ],
		[ '%!PS', 'application/postscript' ],
		[ '{\\rtf', 'application/rtf' ],
		[ 'OggS', 'application/ogg' ],
		[ 'fLaC', 'audio/flac' ],
		[ 'FLAC', 'audio/flac' ],
		[ 'ID3', 'audio/mpeg' ],
		[ 'MThd', 'audio/midi' ],
		[ '#!AMR', 'audio/amr' ],
		[ 'caff', 'audio/x-caf' ],
		[ 'wvpk', 'audio/wavpack' ],
		[ 'MAC ', 'audio/ape' ],
		[ 'MPCK', 'audio/musepack' ],
		[ 'TTA1', 'audio/tta' ],
		[ 'wOFF', 'font/woff' ],
		[ 'wOF2', 'font/woff2' ],
		[ 'OTTO', 'font/otf' ],
		[ 'ttcf', 'font/collection' ],
		[ "\x00\x01\x00\x00\x00", 'font/ttf' ],
		[ "\x1f\x8b", 'application/gzip' ],
		[ 'BZh', 'application/x-bzip2' ],
		[ "\xfd7zXZ\x00", 'application/x-xz' ],
		[ "7z\xbc\xaf\x27\x1c", 'application/x-7z-compressed' ],
		[ "Rar!\x1a\x07", 'application/vnd.rar' ],
		[ "PK\x07\x08", 'application/zip' ],
		[ "!<arch>\n", 'application/x-ar' ],
		[ "\xed\xab\xee\xdb", 'application/x-rpm' ],
		[ "QFI\xfb", 'application/x-qemu-disk' ],
		[ "\x7fELF", 'application/x-elf' ],
		[ "\xca\xfe\xba\xbe", 'application/x-mach-binary' ],
		[ "\xfe\xed\xfa\xce", 'application/x-mach-binary' ],
		[ "\xce\xfa\xed\xfe", 'application/x-mach-binary' ],
		[ "\xfe\xed\xfa\xcf", 'application/x-mach-binary' ],
		[ "\xcf\xfa\xed\xfe", 'application/x-mach-binary' ],
		[ "\x00asm", 'application/wasm' ],
		[ "dex\n", 'application/x-dex' ],
		[ "SQLite format 3\0", 'application/vnd.sqlite3' ],
		[ "FLV\x01", 'video/x-flv' ],
		[ "\x30\x26\xb2\x75\x8e\x66\xcf\x11", 'video/x-ms-asf' ],
		[ "\x00\x00\x01\xba", 'video/mpeg' ],
		[ "\x00\x00\x01\xb3", 'video/mpeg' ],
	);
	foreach my $pair ( @exact ) {
		# A strict pass is picking a credential, not naming a file: a two- or
		# three-byte coincidence is how a wrong key was read as a file in the
		# sealed-file self-test, so only four bytes or a structural check counts.
		next if $strict && length($pair->[0]) < 4;
		return $pair->[1] if substr($head, 0, length $pair->[0]) eq $pair->[0];
	}
	# RIFF / FORM containers name their flavour in the first 12 bytes
	if (length($head) >= 12 && substr($head, 0, 4) eq 'RIFF') {
		my $kind = substr($head, 8, 4);
		return 'image/webp' if $kind eq 'WEBP';
		return 'audio/wav'  if $kind eq 'WAVE';
		return 'video/x-msvideo' if $kind eq 'AVI ';
	}
	if (length($head) >= 12 && substr($head, 0, 4) eq 'FORM') {
		my $kind = substr($head, 8, 4);
		return 'audio/aiff' if $kind eq 'AIFF';
		return 'audio/aiff' if $kind eq 'AIFC';
	}
	# ISO base media: the brand after ftyp says what it holds
	if (length($head) >= 12 && substr($head, 4, 4) eq 'ftyp') {
		my $brand = substr($head, 8, 4);
		return 'image/heic' if $brand =~ /^(?:heic|heix|hevc|hevx|mif1|msf1)$/;
		return 'image/avif' if $brand eq 'avif';
		return 'video/quicktime' if $brand eq 'qt  ';
		return 'audio/mp4' if $brand =~ /^(?:M4A |M4B )$/;
		return 'video/mp4';
	}
	# a BMP is 'BM' plus a zeroed reserved field; 'BM' alone is too weak
	if (substr($head, 0, 2) eq 'BM' && length($head) >= 26 && substr($head, 6, 4) eq "\0\0\0\0") {
		return 'image/bmp';
	}
	# a DOS/PE executable: 'MZ' alone is two bytes, and two bytes is what a
	# wrong key can match by accident. The PE header is the proof.
	if (substr($head, 0, 2) eq 'MZ' && length($head) >= 64 && index($head, "PE\0\0") >= 0) {
		return 'application/x-dosexec';
	}
	# MPEG transport stream: sync bytes 188 apart
	if (substr($head, 0, 1) eq "\x47" && length($head) > 188 && substr($head, 188, 1) eq "\x47") {
		return 'video/mp2t';
	}
	# MPEG audio / ADTS frame sync
	if (!$strict && length($head) >= 4 && substr($head, 0, 1) eq "\xff") {
		my $b2 = ord(substr($head, 1, 1));
		return 'audio/aac' if ($b2 & 0xF6) == 0xF0;
		return 'audio/mpeg' if ($b2 & 0xE0) == 0xE0;
	}
	# tar names itself 257 bytes in
	if (length($head) >= 262 && substr($head, 257, 5) eq 'ustar') {
		return 'application/x-tar';
	}
	# markup, before the generic text test
	my $probe = substr($head, 0, 4096);
	if ($probe =~ /^\s*<\?xml/i) {
		return 'image/svg+xml' if $probe =~ /<svg[\s>]/i;
		# flat OpenDocument (.fodt/.fods/.fodp) names its MIME on the root
		if ($probe =~ /office:mimetype\s*=\s*["']([^"']+)["']/i) {
			my $flat = $1;
			return $flat if $flat =~ m{^application/vnd\.oasis\.opendocument\.};
		}
		# flat OOXML (Word 2003 XML / Flat OPC)
		return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' if $probe =~ /<pkg:package[\s>]/i && $probe =~ /spreadsheetml/i;
		return 'application/vnd.openxmlformats-officedocument.presentationml.presentation' if $probe =~ /<pkg:package[\s>]/i && $probe =~ /presentationml/i;
		return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' if $probe =~ /<w:document[\s>]/i || ($probe =~ /<pkg:package[\s>]/i && $probe =~ /wordprocessingml/i);
		return 'application/msword' if $probe =~ /<w:wordDocument[\s>]/i;
		return 'application/xml';
	}
	if ($probe =~ /^\s*(?:<!doctype\s+html|<html[\s>])/i) {
		return 'text/html';
	}
	# the EBML doctype names the flavour a little further in
	my $doc = substr($head, 0, 64);
	return 'video/x-matroska' if index($doc, 'matroska') >= 0;
	return 'video/webm' if index($doc, 'webm') >= 0;
	return 'text/plain' if &plaintext_looks_text($head);
	# A guessed type is enough to name a file, never to choose a credential.
	return undef if $strict;
	$plaintext_ft ||= File::Type->new();
	my $fd = eval { $plaintext_ft->checktype_contents($head) };
	return (defined $fd && $fd ne 'application/octet-stream') ? $fd : undef;
}

# Text is bytes with no NUL and no control characters; valid UTF-8 is text even
# when most of it is outside ASCII. This is strict enough that a wrong key's
# random bytes do not pass, which is what makes it usable as a key verdict.
sub plaintext_looks_text {
	my ($head) = @_;
	return 0 unless defined $head && length $head;
	# a 16-byte block of padding from an empty seal is not text, and random
	# bytes that short can pass by accident
	return 0 if length($head) < 32;
	return 0 if index($head, "\0") >= 0;
	# The decode itself is the test. high bytes that are not valid UTF-8 are a
	# wrong key's output far more often than they are text, so they have to
	# clear the printable check below; reading the decode's answer is what
	# stopped a 32-byte window of random bytes being taken as text about once
	# in twenty runs.
	my $copy = $head;
	if (eval { utf8::decode($copy) }) {
		my $control = ($copy =~ tr/\x00-\x08\x0b\x0c\x0e-\x1f\x7f//);
		return 1 if $control == 0;
	}
	return &folders_reads_as_text($head);
}

sub open_file {
	my ($in_path, $secret, $standard, $nopad) = @_;
	my $container = eval { &read_file($in_path) };
	return undef unless defined $container && length $container;
	return &note_open_bytes($container, $secret, $standard, $nopad);
}

# The identity of a sealed file: any change to it (a reseal) makes a different
# key. inode covers a replace, size and mtime cover an in-place rewrite.
sub sealed_file_identity {
	my ($path) = @_;
	my @st = stat($path);
	return undef unless @st;
	return join "\x1f", $path, $st[1], $st[7], $st[9];
}

# Try candidate secrets and standards in order, decrypting only the prefix for
# each. $inspect receives the prefix and returns a true value (the verdict) when
# it looks like the file wanted. Returns the winner without the body bytes.
sub sealed_file_probe {
	my ($container, $secrets, $standards, $inspect) = @_;
	# Two passes. The first takes only a credential whose plaintext carries a
	# signature strong enough to be proof; the second is the old one, for a file
	# whose type the house cannot name. Without the first, a wrong key whose
	# random bytes happened to look like a file was accepted - the sealed-file
	# self-test's wrong-credential walk caught it about once in fifteen runs.
	foreach my $strict (1, 0) {
		foreach my $secret (@{$secrets || []}) {
			next unless defined $secret && length $secret;
			foreach my $standard (@{$standards || []}) {
				next unless defined $standard && length $standard;
				my $probe = &note_open_container($container, $secret, $standard, 1, $SEALED_PROBE_BYTES);
				next unless defined $probe && length $probe;
				my $verdict = $inspect ? eval { $inspect->($probe) } : 1;
				next unless $verdict;
				next if $strict && !&plaintext_strong($probe);
				# An openssl-only standard has no prefix mode, so the "probe" above
				# already decrypted the whole stream. Hand it back rather than making
				# the caller decrypt it a second time.
				my $full = &note_cipher_spec($standard) ? undef : $probe;
				return { secret => $secret, standard => $standard, verdict => $verdict, full => $full };
			}
		}
	}
	return undef;
}

# The verdict a credential has to earn: a real signature, not a guess.
sub plaintext_strong {
	return &plaintext_verdict($_[0], 1);
}

# Advance a CTR IV by whole blocks (big-endian, which is what openssl's EVP
# counter is), so a range can start anywhere without decrypting what precedes it.
sub note_iv_advance {
	my ($iv, $blocks) = @_;
	return $iv unless $blocks;
	my $out = $iv;
	my $carry = $blocks;
	for (my $i = length($out) - 1; $i >= 0 && $carry; $i--) {
		my $v = ord(substr($out, $i, 1)) + $carry;
		substr($out, $i, 1) = chr($v & 0xff);
		$carry = int($v / 256);
	}
	return $out;
}

# Decrypt one byte range of a container. CTR is seekable by advancing the IV;
# CBC starts at the requested block using the previous ciphertext block as its IV.
# The caller passes nopad-style files (no padding block to strip from the tail),
# which is exactly the stream rock_and_roll serves today.
sub note_open_slice {
	my ($container, $secret, $standard, $start, $len) = @_;
	my $spec = &note_cipher_spec($standard) or return undef;
	return undef unless substr($container, 0, 8) eq 'Salted__' && length($container) > 16;
	my $salt = substr($container, 8, 8);
	my $ct = substr($container, 16);
	my $total = length $ct;
	$start = 0 if !defined $start || $start < 0;
	return undef if $start > $total;
	$len = $total - $start if !defined $len || $start + $len > $total;
	$len = 0 if $len < 0;
	return '' if $len == 0;
	my $block = $spec->{'ivlen'};
	my $first = int($start / $block);
	my $skip = $start - $first * $block;
	my $take = $skip + $len;
	if ($spec->{'family'} eq 'cbc') {
		$take = int(($take + $block - 1) / $block) * $block;
	}
	my $avail = $total - $first * $block;
	$take = $avail if $take > $avail;
	return undef if $take <= 0;
	my $ct_slice = substr($ct, $first * $block, $take);
	my $material = &note_key_material($secret, $salt, $spec);
	return undef unless $material;
	my $iv = $material->{'iv'};
	if ($spec->{'family'} eq 'ctr') {
		$iv = &note_iv_advance($iv, $first);
	} elsif ($first > 0) {
		$iv = substr($ct, ($first - 1) * $block, $block);
	}
	my $plain = eval {
		$spec->{'family'} eq 'ctr' ? &note_ctr_mode($spec)->decrypt($ct_slice, $material->{'key'}, $iv)
		                           : &note_cbc_mode($spec, 1)->decrypt($ct_slice, $material->{'key'}, $iv)
	};
	return undef unless defined $plain;
	return substr($plain, $skip, $len);
}

sub sealed_file_open {
	my ($in_path, $secrets, $standards, $nopad, $inspect, $range, $stream) = @_;
	my $id = &sealed_file_identity($in_path);
	my $container = eval { &read_file($in_path) };
	return undef unless defined $container && length $container;
	my $cand;
	if ($id && (my $memo = $sealed_file_memo{$id})) {
		$cand = &sealed_file_probe($container, [ $memo->{'secret'} ], [ $memo->{'standard'} ], $inspect);
		delete $sealed_file_memo{$id} unless $cand;
	}
	$cand ||= &sealed_file_probe($container, $secrets, $standards, $inspect);
	return undef unless $cand;
	if ($id) {
		%sealed_file_memo = () if scalar(keys %sealed_file_memo) >= 256;
		$sealed_file_memo{$id} = { secret => $cand->{'secret'}, standard => $cand->{'standard'} };
	}
	my $spec = &note_cipher_spec($cand->{'standard'});
	if ($stream && !$range && $nopad && $spec && ($cand->{'verdict'} // '') !~ /pdf/) {
		return undef unless substr($container, 0, 8) eq 'Salted__' && length($container) > 16;
		my $salt = substr($container, 8, 8);
		my $material = &note_key_material($cand->{'secret'}, $salt, $spec);
		return undef unless $material;
		return {
			stream => 1,
			container => $container,
			secret => $cand->{'secret'},
			standard => $cand->{'standard'},
			verdict => $cand->{'verdict'},
			spec => $spec,
			key => $material->{'key'},
			iv => $material->{'iv'},
			total => length($container) - 16,
		};
	}
	my $result = { secret => $cand->{'secret'}, standard => $cand->{'standard'}, verdict => $cand->{'verdict'} };
	if ($range && $spec && $nopad) {
		my $total = length($container) - 16;
		my ($start, $len) = @{$range};
		$start = 0 if !defined $start || $start < 0;
		return { unsatisfiable => 1, total => $total } if $start >= $total && $total > 0;
		$len = $total - $start if !defined $len || $start + $len > $total;
		my $slice = &note_open_slice($container, $cand->{'secret'}, $cand->{'standard'}, $start, $len);
		return undef unless defined $slice;
		$result->{'data'} = $slice;
		$result->{'total'} = $total;
		$result->{'start'} = $start;
		$result->{'length'} = $len;
		return $result;
	}
	my $data;
	if ($nopad && defined $cand->{'full'}) {
		$data = $cand->{'full'};
	}
	else {
		$data = &note_open_container($container, $cand->{'secret'}, $cand->{'standard'}, $nopad);
	}
	return undef unless defined $data && length $data;
	my $total = length $data;
	if ($range) {
		my ($start, $len) = @{$range};
		$start = 0 if !defined $start || $start < 0;
		return { unsatisfiable => 1, total => $total } if $start >= $total && $total > 0;
		$len = $total - $start if !defined $len || $start + $len > $total;
		$data = substr($data, $start, $len);
		$result->{'start'} = $start;
		$result->{'length'} = $len;
	}
	$result->{'data'} = $data;
	$result->{'total'} = $total;
	return $result;
}

sub note_security_rows {
	my ($timestamp) = @_;
	my $now = time;
	if (!$note_security_memo || $now - $note_security_memo->{'at'} > 3) {
		my $q = &db_query('select * from security where level != ? and level != ? order by ost desc', 'padlock', 'door');
		$note_security_memo = { at => $now, rows => ($q ? $q->hashes : []) };
	}
	my @rows = @{ $note_security_memo->{'rows'} };
	if ($timestamp) {
		# The retired key (level 'oldkey') is the key a note written before the
		# rotation was sealed under. Its row is stamped when the rotation
		# happened, which is later than that note's timestamp, so a plain ost
		# filter drops it and the note can never recover the key it was sealed
		# with. Always keep the retired key; every other credential still answers
		# only for the time it was current.
		@rows = grep { ($_->{'level'} // '') eq 'oldkey' || ($_->{'ost'} || 0) <= $timestamp } @rows;
	}
	return \@rows;
}

# Every credential the security table holds, unwrapped into a note key. The key
# in use now peels the kept history (rotations re-seal each older key one layer
# from the live one); the empty passphrase peels the canaries written before the
# reseal. The door row is included because older builds kept the login password
# there and the pre-0.1.283 reader tried it. A machine that still has the rows
# can --export-keys this list for one that does not.
sub note_legacy_candidates {
	my ($K) = @_;
	$K = &suds_grabber() || $gb::suds unless defined $K && length $K;
	return [] unless $K;
	my @rows = @{ &note_security_rows(undef) };
	my $door = &db_query('select credential from security where level = ? limit 1', 'door')->hashes->[0];
	push @rows, $door if $door && defined $door->{'credential'} && length $door->{'credential'};
	my @keys;
	foreach my $row ( @rows ) {
		next unless defined $row->{'credential'} && length $row->{'credential'};
		foreach my $via ( $K, undef ) {
			my $secret = &decrypter($via, $row->{'credential'});
			push @keys, $secret if defined $secret && length $secret;
		}
	}
	my %seen;
	return [ grep { defined $_ && length $_ && !$seen{$_}++ } @keys ];
}

sub note_unseal {
	my ($key, $contented, $strict) = @_;
	# The ordinary reader, not the strict one, by default: a note written by an
	# older build had its outer Crypt::Simple layer sealed under the empty
	# passphrase while its inner cipher stayed keyed to the real secret (an upload
	# with no resolved session wrote those). decrypter() still reads that
	# empty-key layer and refuses a JS1 blob that does not open, so the
	# authenticated format stays closed. A caller judging a token passes $strict,
	# which refuses the empty-key layer instead of accepting it.
	my $payload = $strict ? &subs::decrypter_strict($key, $contented)
	                      : &subs::decrypter($key, $contented);
	return undef unless defined $payload && length $payload;
	my ($b64, $standard, $md5) = split ':::---:::', $payload, 3;
	return undef unless defined $b64 && length $b64;
	$standard = 'aes-256-ctr' unless defined $standard && length $standard;
	my $container = decode_base64($b64);
	return undef unless defined $container && length $container;
	my $plain = &note_open_container($container, $key, $standard);
	return undef unless defined $plain && length $plain;
	if (defined $md5 && length $md5) {
		# the md5 names the plaintext: when it matches, the key was the right one.
		# (The old check compared a full digest against the short marker and so
		# never actually verified anything.)
		my $mark = lc substr($md5, 0, 5);
		return $plain if &shorthand_name(md5_sum($plain), 5) eq $mark;
		my $chopped = $plain; chomp $chopped;
		return $chopped if &shorthand_name(md5_sum($chopped), 5) eq $mark;
		# the marker does not name it and the bytes are not text: the wrong key
		return undef if $plain =~ /[^\x00-\x7F]/;
	}
	return $plain;
}

# Open a legacy note with one candidate secret, for a note sealed before a key
# rotation whose old credential is no longer in the security history (a restore
# that dropped it, or a rotation older than the history this build keeps). Unlike
# the ordinary reader, nothing here vouches for the candidate: a CTR stream
# decrypts to *something* under every key, and a CBC block has a one-in-256
# chance of unpadding by accident. A payload that names its md5 must match it;
# anything else has to read as text, or (the old backfill's rule) be ASCII with a
# letter or digit. A note shorter than 8 bytes with no marker is left alone.
sub note_recover_with {
	my ($contented, $secret) = @_;
	return undef unless defined $contented && length $contented;
	return undef unless defined $secret && length $secret;
	my $payload = &subs::decrypter($secret, $contented);
	return undef unless defined $payload && length $payload;
	my ($b64, $standard, $md5) = split ':::---:::', $payload, 3;
	return undef unless defined $b64 && length $b64;
	$standard = 'aes-256-ctr' unless defined $standard && length $standard;
	my $container = decode_base64($b64);
	return undef unless defined $container && length $container;
	my $plain = &note_open_container($container, $secret, $standard);
	return undef unless defined $plain && length $plain;
	if (defined $md5 && length $md5) {
		# a note that carries a marker names its own plaintext: a mismatch is a
		# wrong key, even when the padding happened to come out.
		my $mark = lc substr($md5, 0, 5);
		return $plain if &shorthand_name(md5_sum($plain), 5) eq $mark;
		my $chopped = $plain; chomp $chopped;
		return $chopped if &shorthand_name(md5_sum($chopped), 5) eq $mark;
		return undef;
	}
	return $plain if &plaintext_looks_text($plain);
	# The old backfill's verdict, kept for a short note the text sniff refuses:
	# ASCII with a letter or digit. Random bytes from a wrong key rarely clear it,
	# and the 8-byte floor keeps a stray block from passing by accident.
	return $plain if length($plain) >= 8 && $plain !~ /[^\x00-\x7F]/ && $plain =~ /[A-Za-z0-9]/;
	return undef;
}

sub note_memo_put {
	my ($key, $value) = @_;
	return if exists $note_memo{$key};
	$note_memo{$key} = $value;
	$note_memo_bytes += length($value) + 40;
	push @note_memo_order, $key;
	while ($note_memo_bytes > $NOTE_MEMO_MAX && @note_memo_order) {
		my $old = shift @note_memo_order;
		next unless exists $note_memo{$old};
		$note_memo_bytes -= length($note_memo{$old}) + 40;
		delete $note_memo{$old};
	}
}

sub note_decrypter {
	my ($secret, $contented, $timestamp, $tries, $extra) = @_;
	$tries ||= 0;
	return '' unless defined $contented && length $contented;

	# a plain note is memoised on (key, ciphertext, timestamp); '' there means a
	# known miss. The timestamp is part of the key because a note written before a
	# key rotation is opened with the credentials current then - and it is always
	# present for mail, so leaving it out kept every message out of the memo and
	# made a re-read pay the key derivation again. A timed miss is not kept: a
	# historical credential that arrives later can still open it. The recovery
	# candidates name their own memo slot: the same ciphertext opens differently
	# once the caller supplies the key it was written under.
	my $extra_key = ($extra && @{$extra}) ? md5_sum(join "\x1e", @{$extra}) : '';
	my $memo_key = md5_sum($secret // '') . ':' . md5_sum($contented) . ':' . md5_sum($timestamp // '') . ':' . $extra_key;
	return $note_memo{$memo_key} if defined $note_memo{$memo_key};

	# the key in use now opens almost every note, and one in-process try costs
	# nothing, so it is tried alone first
	my $plain = &note_unseal($secret, $contented);

	# it did not: the note was written before the key rotated, under one of the
	# credentials that were current at $timestamp (or, given none, the whole
	# history), newest first. Working those keys out is not free, so it only
	# happens for the notes that need them.
	unless (defined $plain) {
		foreach my $row ( @{ &note_security_rows($timestamp) } ) {
			my $old = &decrypter($secret, $row->{'credential'});
			next unless defined $old && length $old;
			$plain = &note_unseal($old, $contented);
			last if defined $plain;
		}
	}

	# nothing opened it: the note may predate the oldest credential we hold, so ask
	# again from a moment further back, twice at most
	if (!defined $plain && !$timestamp && $tries < 2) {
		my $deep = &note_decrypter($secret, $contented, &subs::rightNow() * 10000, $tries + 1, $extra);
		$plain = $deep if defined $deep && length $deep;
	}

	# A backfill can be handed the passphrase the house used before the retained
	# rotation history. Each candidate has to prove itself on the plaintext; see
	# note_recover_with.
	if (!defined $plain && $extra) {
		foreach my $cand ( @{$extra} ) {
			next unless defined $cand && length $cand;
			next if defined $secret && $cand eq $secret;
			my $opened = &note_recover_with($contented, $cand);
			if (defined $opened && length $opened) { $plain = $opened; last; }
		}
	}

	$plain = '' unless defined $plain;
	&note_memo_put($memo_key, $plain) if length $plain || !$timestamp;
	return $plain;
}

sub note_decrypter_strict {
	my ($secret, $contented) = @_;
	return '' unless defined $contented && length $contented;
	# A token or a peer's bytes must open under the real secret, never the legacy
	# empty-passphrase layer. Kept beside the ordinary note reader so at-rest
	# notes can stay compatible while a token read cannot.
	my $memo_key = 'strict:' . md5_sum($secret // '') . ':' . md5_sum($contented);
	return $note_memo{$memo_key} if defined $note_memo{$memo_key};
	my $plain = &note_unseal($secret, $contented, 1);
	$plain = '' unless defined $plain;
	&note_memo_put($memo_key, $plain);
	return $plain;
}

# --- bringing saved notes to the authenticated seal --------------------------
# Older uploads sealed the outer Crypt::Simple layer under the empty passphrase
# while the inner cipher stayed keyed to the real secret. The ordinary reader
# still opens those, but the value at rest is not in the authenticated JS1
# format. This sweep rewrites each legacy note as JS1 under the key in use now;
# it is idempotent and only writes a value that proves it reads back strictly.
sub note_reseal_value {
	my ($v, $K, $timestamp, $old_secrets) = @_;
	return undef unless defined $v && length $v && defined $K && length $K;
	return $v if index($v, 'JS1:') == 0 && defined &subs::decrypter_strict($K, $v);
	my $plain = &note_decrypter($K, $v, $timestamp, 0, $old_secrets);
	return undef unless defined $plain && length $plain;
	# Re-seal the plaintext exactly: this note is already missing the newline
	# note_encrypter drops on a first write, so asking it to drop another would
	# shorten the note and fail the read-back below.
	my $re = &note_encrypter($K, $plain, 1);
	return undef unless defined $re && length $re && index($re, 'JS1:') == 0;
	return undef unless defined &subs::decrypter_strict($K, $re);
	return undef unless &note_decrypter_strict($K, $re) eq $plain;
	return $re;
}

# A value sealed by encrypter (not the note container) can be legacy too: the
# outer Crypt::Simple layer under the real key, or under the empty passphrase.
# Re-wrap the plaintext as JS1 under the key in use now. A note payload is
# refused here so a caller can try this after note_reseal_value without ever
# wrapping a note's inner payload as plain text.
sub sealed_reseal_value {
	my ($v, $K) = @_;
	return undef unless defined $v && length $v && defined $K && length $K;
	return $v if index($v, 'JS1:') == 0 && defined &subs::decrypter_strict($K, $v);
	my $plain = &subs::decrypter_strict($K, $v);
	$plain = &subs::decrypter($K, $v) unless defined $plain;
	return undef unless defined $plain && length $plain;
	return undef if index($plain, ':::---:::') >= 0;
	my $re = &subs::encrypter($K, $plain);
	return undef unless defined $re && index($re, 'JS1:') == 0;
	return undef unless defined &subs::decrypter_strict($K, $re);
	return undef unless &subs::decrypter_strict($K, $re) eq $plain;
	return $re;
}

sub note_reseal {
	my ($apply, $opts) = @_;
	$opts ||= {};
	my $limit = $opts->{'limit'};
	my $limit_sql = (defined $limit && $limit =~ /^\d+$/ && $limit > 0) ? ' limit ' . int($limit) : '';
	my $want = $opts->{'table'} || 'both';
	my $K = &suds_grabber() || $gb::suds;
	return { ok => 0, error => 'no key on this machine' } unless $K;
	# Passphrases from before the retained rotation history, tried only on the
	# values the current key cannot open. They are never written anywhere.
	my $old = $opts->{'old_secrets'};
	$old = undef unless ref $old eq 'ARRAY' && scalar @{$old};
	# --try-all: the old reader's habit of trying every credential the security
	# table holds, whatever its ost. A restore or import rewrites ost, so the key
	# that wrote a note can sit "after" it; the timestamp walk then never sees it.
	if ($opts->{'try_all'}) {
		my $history = &note_legacy_candidates($K);
		if (scalar @{$history}) {
			my %seen;
			$old = [ grep { defined $_ && length $_ && !$seen{$_}++ } ( @{ $old || [] }, @{$history} ) ];
		}
	}
	my $counts = { appointments => 0, notes => 0, ocr => 0, mailbox => 0, warehouse => 0, credentials => 0, settings => 0, keyboard => 0, tickets => 0, appointments_data => 0, vault => 0, mail_tokens => 0, device_tokens => 0, failed => 0, already => 0, seen => 0 };
	# Every write this sweep makes is a new value, so it carries a new server_time:
	# the peers' cut for a table is that column, and a reseal that left it alone
	# would sit inside their watermark and never travel. The value we read stays in
	# the guard, so a live writer's newer row still wins.
	my $now = &subs::rightNow();
	my $next_appt = $opts->{'after_appt'} || 0;
	my $next_mail = $opts->{'after_mail'} || 0;
	my ($more_appt, $more_mail) = (0, 0);

	if ($want eq 'both' || $want eq 'appointments') {
		my $rows = &db_query('select rowid, notes, start_notes, end_notes, file, ost, server_time from appointments where rowid > ? and (length(notes)>0 or length(start_notes)>0 or length(end_notes)>0 or length(file)>0) order by rowid' . $limit_sql, $next_appt)->hashes;
		foreach my $row ( @{ $rows || [] } ) {
			$counts->{'seen'}++;
			$next_appt = $row->{'rowid'};
			my %up;
			foreach my $field ( qw/notes start_notes end_notes/ ) {
				my $v = $row->{$field};
				next unless defined $v && length $v;
				my $re = &note_reseal_value($v, $K, $row->{'ost'}, $old);
				$re = &sealed_reseal_value($v, $K) unless defined $re;
				if (!defined $re) { $counts->{'failed'}++; next; }
				if ($re eq $v) { $counts->{'already'}++; next; }
				$up{$field} = $re;
				$counts->{'notes'}++;
			}
			if (defined $row->{'file'} && length $row->{'file'}) {
				my $decoded = eval { decode_json($row->{'file'}) };
				my $shape = ref $decoded;
				my @files = $shape eq 'ARRAY' ? @{$decoded} : $shape eq 'HASH' ? ($decoded) : ();
				my $changed = 0;
				foreach my $f ( @files ) {
					next unless ref $f eq 'HASH' && defined $f->{'ocr'} && length $f->{'ocr'};
					my $re = &note_reseal_value($f->{'ocr'}, $K, $row->{'ost'}, $old);
					if (!defined $re) { $counts->{'failed'}++; next; }
					if ($re eq $f->{'ocr'}) { $counts->{'already'}++; next; }
					$f->{'ocr'} = $re;
					$changed = 1;
					$counts->{'ocr'}++;
				}
				$up{'file'} = encode_json($decoded) if $changed && $shape;
			}
			next unless scalar keys %up;
			$counts->{'appointments'}++;
			next unless $apply;
			$up{'server_time'} = $now;
			# Only write the row we read: a live writer's newer value must not be
			# clobbered by this sweep.
			my %where = ( rowid => $row->{'rowid'} );
			$where{$_} = $row->{$_} for keys %up;
			&db_update('appointments', \%up, \%where);
		}
		$more_appt = (defined $limit && $limit > 0 && scalar(@{ $rows || [] }) >= $limit) ? 1 : 0;
	}

	if ($want eq 'mailbox' || ($want eq 'both' && !$more_appt)) {
		my $mail = &db_query('select rowid, subject, body, ost, server_time from mailbox where rowid > ? and (length(subject)>0 or length(body)>0) order by rowid' . $limit_sql, $next_mail)->hashes;
		foreach my $row ( @{ $mail || [] } ) {
			$counts->{'seen'}++;
			$next_mail = $row->{'rowid'};
			my %up;
			foreach my $field ( qw/subject body/ ) {
				my $v = $row->{$field};
				next unless defined $v && length $v;
				my $re = &note_reseal_value($v, $K, $row->{'ost'}, $old);
				$re = &sealed_reseal_value($v, $K) unless defined $re;
				if (!defined $re) { $counts->{'failed'}++; next; }
				if ($re eq $v) { $counts->{'already'}++; next; }
				$up{$field} = $re;
			}
			next unless scalar keys %up;
			$counts->{'mailbox'}++;
			next unless $apply;
			$up{'server_time'} = $now;
			my %where = ( rowid => $row->{'rowid'} );
			$where{$_} = $row->{$_} for keys %up;
			&db_update('mailbox', \%up, \%where);
		}
		$more_mail = (defined $limit && $limit > 0 && scalar(@{ $mail || [] }) >= $limit) ? 1 : 0;
	}

	if ($want eq 'rest') {
		# Warehouse notes and saved credential payloads are the same note shape.
		my $wh = &db_query('select rowid, notes, ost, server_time from warehouse where length(notes)>0')->hashes;
		foreach my $row ( @{ $wh || [] } ) {
			my $re = &note_reseal_value($row->{'notes'}, $K, $row->{'ost'}, $old);
			if (!defined $re) { $counts->{'failed'}++; next; }
			if ($re eq $row->{'notes'}) { $counts->{'already'}++; next; }
			$counts->{'warehouse'}++;
			next unless $apply;
			&db_update('warehouse', { notes => $re, server_time => $now }, { rowid => $row->{'rowid'}, notes => $row->{'notes'}, server_time => $row->{'server_time'} });
		}
		my $cr = &db_query('select rowid, payload, ost, server_time from credentials where length(payload)>0')->hashes;
		foreach my $row ( @{ $cr || [] } ) {
			my $re = &note_reseal_value($row->{'payload'}, $K, $row->{'ost'}, $old);
			if (!defined $re) { $counts->{'failed'}++; next; }
			if ($re eq $row->{'payload'}) { $counts->{'already'}++; next; }
			$counts->{'credentials'}++;
			next unless $apply;
			&db_update('credentials', { payload => $re, server_time => $now }, { rowid => $row->{'rowid'}, payload => $row->{'payload'}, server_time => $row->{'server_time'} });
		}
		# Note-shaped settings. Most settings are plain text and are not this
		# sweep's business; a sealed one that will not open is counted a failure.
		my $set = &db_query("select rowid, app, setting, value, ost, server_time from settings where length(value)>0 and not (app='__president' and setting='vault') and setting != 'operator_door' and not (app='mailbox' and setting='email_config') and not (app='keyboard' and setting in ('keyboard','calculator'))")->hashes;
		foreach my $row ( @{ $set || [] } ) {
			my $re = &note_reseal_value($row->{'value'}, $K, $row->{'ost'}, $old);
			if (!defined $re) {
				$counts->{'failed'}++
					if defined &subs::decrypter($K, $row->{'value'})
					   || defined &subs::decrypter_strict($K, $row->{'value'});
				next;
			}
			if ($re eq $row->{'value'}) { $counts->{'already'}++; next; }
			$counts->{'settings'}++;
			next unless $apply;
			&db_update('settings', { value => $re, server_time => $now }, { rowid => $row->{'rowid'}, value => $row->{'value'}, server_time => $row->{'server_time'} });
		}
		# The keyboard layouts are encrypter-sealed rather than note-shaped.
		my $kb = &db_query("select rowid, value, server_time from settings where app='keyboard' and setting in ('keyboard','calculator') and length(value)>0")->hashes;
		foreach my $row ( @{ $kb || [] } ) {
			my $re = &sealed_reseal_value($row->{'value'}, $K);
			next unless defined $re;
			if ($re eq $row->{'value'}) { $counts->{'already'}++; next; }
			$counts->{'keyboard'}++;
			next unless $apply;
			&db_update('settings', { value => $re, server_time => $now }, { rowid => $row->{'rowid'}, value => $row->{'value'}, server_time => $row->{'server_time'} });
		}
		# A ticket's secret is url-escaped base64 of a note sealed under the
		# ticket's own one-time password; the password stays a random plaintext key.
		my $tk = &db_query("select rowid, password, secret, server_time from tickets where length(password)>0 and length(secret)>0")->hashes;
		foreach my $row ( @{ $tk || [] } ) {
			my $ver = url_unescape(decode_base64($row->{'secret'}));
			next unless defined $ver && length $ver;
			my $re = &note_reseal_value($ver, $row->{'password'}, undef);
			next unless defined $re;
			if ($re eq $ver) { $counts->{'already'}++; next; }
			my $new = url_escape(encode_base64($re, ''));
			$counts->{'tickets'}++;
			next unless $apply;
			&db_update('tickets', { secret => $new, server_time => $now }, { rowid => $row->{'rowid'}, secret => $row->{'secret'}, server_time => $row->{'server_time'} });
		}
		# Appointment data is plain JSON for most rows; a row sealed by an older
		# path is upgraded and the plain rows are left exactly as they are.
		my $ad = &db_query('select rowid, data, ost, server_time from appointments where length(data)>0')->hashes;
		foreach my $row ( @{ $ad || [] } ) {
			my $re = &note_reseal_value($row->{'data'}, $K, $row->{'ost'}, $old);
			$re = &sealed_reseal_value($row->{'data'}, $K) unless defined $re;
			next unless defined $re;
			if ($re eq $row->{'data'}) { $counts->{'already'}++; next; }
			$counts->{'appointments_data'}++;
			next unless $apply;
			&db_update('appointments', { data => $re, server_time => $now }, { rowid => $row->{'rowid'}, data => $row->{'data'}, server_time => $row->{'server_time'} });
		}
		# The vault is sealed with the house key, not the suds.
		my $hk = eval { &house_key() } || '';
		if (length $hk) {
			my $vr = &db_query("select rowid, value from settings where app='__president' and setting='vault' and length(value)>0")->hashes;
			foreach my $row ( @{ $vr || [] } ) {
				# Already JS1 under the house key: re-sealing would only churn the
				# salt (and the value) on every run.
				next if index($row->{'value'}, 'JS1:') == 0 && defined &subs::decrypter_strict($hk, $row->{'value'});
				my $suds = &note_decrypter($hk, $row->{'value'});
				next unless defined $suds && length $suds;
				my $re = &note_encrypter($hk, $suds, 1);
				next unless defined $re && index($re, 'JS1:') == 0;
				next unless defined &subs::decrypter_strict($hk, $re);
				next unless &note_decrypter_strict($hk, $re) eq $suds;
				if ($re eq $row->{'value'}) { $counts->{'already'}++; next; }
				$counts->{'vault'}++;
				next unless $apply;
				&db_update('settings', { value => $re }, { rowid => $row->{'rowid'}, value => $row->{'value'} });
			}
		}
		# Mail account secrets live inside the email_config JSON.
		my $ec = &db_query("select rowid, value, server_time from settings where app='mailbox' and setting='email_config' and length(value)>0")->hashes;
		foreach my $row ( @{ $ec || [] } ) {
			my $servers = eval { decode_json($row->{'value'}) };
			next unless ref $servers eq 'ARRAY';
			my $changed = 0;
			foreach my $es ( @{$servers} ) {
				next unless ref $es eq 'HASH';
				foreach my $field ( qw/password oauth_access_token oauth_refresh_token oauth_client_secret/ ) {
					my $v = $es->{$field};
					next unless defined $v && length $v;
					my $re = &note_reseal_value($v, $K, undef, $old);
					if (!defined $re) { $counts->{'failed'}++; next; }
					if ($re eq $v) { $counts->{'already'}++; next; }
					$es->{$field} = $re;
					$changed = 1;
					$counts->{'mail_tokens'}++;
				}
			}
			next unless $changed;
			my $new = encode_json($servers);
			next unless $apply;
			&db_update('settings', { value => $new, server_time => $now }, { rowid => $row->{'rowid'}, value => $row->{'value'}, server_time => $row->{'server_time'} });
		}
		# Watch/deck authorizations live inside the operator_door JSON, sealed
		# under the per-device patience rather than the house suds.
		my $od = &db_query("select rowid, value, server_time from settings where setting='operator_door' and length(value)>0")->hashes;
		foreach my $row ( @{ $od || [] } ) {
			my $door = eval { decode_json($row->{'value'}) };
			next unless ref $door eq 'HASH';
			my @pairs = ( [ $door->{'__shutup'}->{'patience'}, $door->{'__specs'}, 'authorization' ] );
			if (ref $door->{'__shutup'}->{'previous'} eq 'HASH') {
				push @pairs, [ $door->{'__shutup'}->{'previous'}->{'patience'}, $door->{'__shutup'}->{'previous'}, 'authorization' ];
			}
			my $changed = 0;
			foreach my $pair ( @pairs ) {
				my ($patience, $holder, $field) = @{$pair};
				next unless $patience && ref $holder eq 'HASH' && defined $holder->{$field} && length $holder->{$field};
				my $raw = decode_base64($holder->{$field});
				next unless length $raw;
				my $re = &note_reseal_value($raw, $patience, undef);
				if (!defined $re) { $counts->{'failed'}++; next; }
				if ($re eq $raw) { $counts->{'already'}++; next; }
				$holder->{$field} = encode_base64($re, '');
				$changed = 1;
				$counts->{'device_tokens'}++;
			}
			next unless $changed;
			my $new = encode_json($door);
			next unless $apply;
			&db_update('settings', { value => $new, server_time => $now }, { rowid => $row->{'rowid'}, value => $row->{'value'}, server_time => $row->{'server_time'} });
		}
	}

	return { ok => 1, apply => $apply ? 1 : 0, %{$counts},
		next_appt => $next_appt, next_mail => $next_mail,
		more_appt => $more_appt, more_mail => $more_mail,
		done => ($more_appt || $more_mail) ? 0 : 1 };
}

sub manufacturer_grabber {
	my $manufacturers = &subs::db_query('select * from settings where (setting = ? or setting = ?) and value = ? and device = ?', 'pos', 'mab','manufacturer',$device)->hashes;
	my $mans = [];
	foreach my $m ( @{$manufacturers} ) {
		push @{$mans}, $m->{'app'};
	}
	$gb::abilities->{'manufacturer'}->{'options'} = $mans;
}

# ---- steps: one hourly appointment, watch and phone merged by timestamp ----
#
# A pedometer is a cumulative counter. Each sample says what the counter read and
# when; the steps are the difference from the sample before it, covering the
# interval between the two timestamps. The watch hands its counter over by BLE
# (one sample with the counter just before it) or by its access point (the whole
# stepped array); the phone's TYPE_STEP_COUNTER is polled by phone_steps_tick.
# Both sources keep the raw spans they reported in the hourly appointment's data
# JSON, so a machine that later sees the other source's spans - directly or
# through sync - can recompute one merged set of measures.
#
# Overlapping spans from different devices are the same walking seen twice: every
# connected group of overlapping spans counts the larger of the two devices'
# totals for that stretch once, while a stretch only one device covered counts on
# its own. That is what makes "watch only", "phone only" and "both worn" all add
# up, and it uses the timestamps the devices reported.
#
# One appointment covers one hour, named by a uuid derived from the app and the
# hour. Every sample in that hour updates the same row, so the timeline gets one
# row an hour instead of one a minute, while the measures inside it are still
# saved as they arrive (a crash loses at most the last sample).
our $STEP_BUCKET_MS = 3600 * 1000;
our $STEP_DEFAULT_SPAN_MS = 60 * 1000;
our $STEP_MAX_SPAN_MS = 6 * 3600 * 1000;

sub step_bucket_ms {
	my ($ts) = @_;
	$ts = (defined $ts && !ref $ts && "$ts" =~ /^-?\d+(?:\.\d+)?$/) ? $ts + 0 : 0;
	if ($ts <= 0) {
		$ts = eval { &subs::rightNow() } || time() * 1000;
	}
	return int($ts / $STEP_BUCKET_MS) * $STEP_BUCKET_MS;
}

sub step_appointment_uuid {
	my ($app, $bucket) = @_;
	$app = (defined $app && !ref $app) ? "$app" : '';
	return 'steps-' . md5_sum($app . '|' . &step_bucket_ms($bucket));
}

sub step_spans_decode {
	my ($raw) = @_;
	my $doc = $raw;
	if (!ref $doc && defined $doc && length $doc) {
		$doc = eval { decode_json($doc) };
	}
	my $list;
	if (ref $doc eq 'HASH' && ref $doc->{'step_spans'} eq 'ARRAY') {
		$list = $doc->{'step_spans'};
	}
	elsif (ref $doc eq 'ARRAY') {
		$list = $doc;
	}
	else {
		return [];
	}
	my @spans;
	foreach my $s ( @{$list} ) {
		next unless ref $s eq 'HASH';
		my $source = defined $s->{'source'} && !ref $s->{'source'} ? lc "$s->{'source'}" : 'watch';
		$source =~ s/[^a-z0-9_-]+/_/g;
		$source = 'watch' unless length $source;
		my ($from, $to, $steps) = @{$s}{qw(from to steps)};
		next unless defined $from && !ref $from && "$from" =~ /^\d+(?:\.\d+)?$/;
		next unless defined $to && !ref $to && "$to" =~ /^\d+(?:\.\d+)?$/;
		next unless defined $steps && !ref $steps && "$steps" =~ /^-?\d+(?:\.\d+)?$/;
		($from, $to, $steps) = ($from + 0, $to + 0, $steps + 0);
		next unless $to > $from && $steps > 0;
		push @spans, { source => $source, from => $from, to => $to, steps => $steps };
	}
	return \@spans;
}

sub step_spans_key {
	my ($span) = @_;
	return '' unless ref $span eq 'HASH';
	return join('|', ($span->{'source'} // 'watch'), sprintf('%.0f', $span->{'from'} // 0), sprintf('%.0f', $span->{'to'} // 0));
}

sub step_spans_merge {
	my ($left, $right) = @_;
	my %by_key;
	foreach my $list ( $left, $right ) {
		next unless ref $list eq 'ARRAY';
		foreach my $s ( @{$list} ) {
			next unless ref $s eq 'HASH';
			my $key = &step_spans_key($s);
			next unless length $key;
			my $steps = defined $s->{'steps'} && !ref $s->{'steps'} ? $s->{'steps'} + 0 : 0;
			next unless $steps > 0;
			if (!$by_key{$key} || $steps > $by_key{$key}->{'steps'}) {
				$by_key{$key} = {
					source => ($s->{'source'} // 'watch'),
					from => $s->{'from'} + 0,
					to => $s->{'to'} + 0,
					steps => $steps,
				};
			}
		}
	}
	return [ sort {
		$a->{'from'} <=> $b->{'from'} || $a->{'to'} <=> $b->{'to'} || $a->{'source'} cmp $b->{'source'}
	} values %by_key ];
}

# The timed measure entries for one hourly bucket: overlapping device spans are
# one stretch of walking seen twice, so a connected group of overlapping spans
# counts the larger device total once; a span no other device overlaps counts on
# its own. Each group's total is spread over its own time range in minute-sized
# pieces so the session and daily views keep their usual timestamps.
sub step_spans_measures {
	my ($spans, $bucket) = @_;
	$bucket = &step_bucket_ms($bucket);
	my $end = $bucket + $STEP_BUCKET_MS;
	my @clipped;
	foreach my $s ( ref $spans eq 'ARRAY' ? @{$spans} : () ) {
		next unless ref $s eq 'HASH';
		my $from = defined $s->{'from'} && !ref $s->{'from'} ? $s->{'from'} + 0 : 0;
		my $to   = defined $s->{'to'}   && !ref $s->{'to'}   ? $s->{'to'} + 0   : 0;
		my $steps = defined $s->{'steps'} && !ref $s->{'steps'} ? $s->{'steps'} + 0 : 0;
		next unless $to > $from && $steps > 0;
		my $a = $from > $bucket ? $from : $bucket;
		my $b = $to < $end ? $to : $end;
		next unless $b > $a;
		if ($from < $a || $to > $b) {
			$steps = $steps * ($b - $a) / ($to - $from);
		}
		next unless $steps > 0;
		push @clipped, {
			source => ($s->{'source'} // 'watch'),
			from => $a, to => $b, steps => $steps,
		};
	}
	return [] unless @clipped;
	my @parent = (0 .. $#clipped);
	my $find;
	$find = sub {
		my ($i) = @_;
		while ($parent[$i] != $i) {
			$parent[$i] = $parent[ $parent[$i] ];
			$i = $parent[$i];
		}
		return $i;
	};
	for my $i (0 .. $#clipped - 1) {
		for my $j ($i + 1 .. $#clipped) {
			next if $clipped[$i]->{'source'} eq $clipped[$j]->{'source'};
			my $a = $clipped[$i]->{'from'} > $clipped[$j]->{'from'} ? $clipped[$i]->{'from'} : $clipped[$j]->{'from'};
			my $b = $clipped[$i]->{'to'} < $clipped[$j]->{'to'} ? $clipped[$i]->{'to'} : $clipped[$j]->{'to'};
			next unless $b > $a;
			my ($ri, $rj) = ($find->($i), $find->($j));
			$parent[$ri] = $rj if $ri != $rj;
		}
	}
	my %group;
	for my $i (0 .. $#clipped) {
		my $root = $find->($i);
		push @{ $group{$root} }, $clipped[$i];
	}
	my @components;
	foreach my $rows ( values %group ) {
		my (%by_source, $from, $to);
		foreach my $s ( @{$rows} ) {
			$by_source{ $s->{'source'} } += $s->{'steps'};
			$from = $s->{'from'} if !defined $from || $s->{'from'} < $from;
			$to = $s->{'to'} if !defined $to || $s->{'to'} > $to;
		}
		my $total = 0;
		foreach my $v ( values %by_source ) { $total = $v if $v > $total; }
		next unless $total > 0 && defined $from && defined $to && $to > $from;
		push @components, { from => $from, to => $to, total => $total };
	}
	@components = sort {
		$a->{'from'} <=> $b->{'from'} || $a->{'to'} <=> $b->{'to'}
	} @components;
	my (@measures, $carry, $seq);
	$carry = 0;
	$seq = 0;
	foreach my $comp ( @components ) {
		my $span = $comp->{'to'} - $comp->{'from'};
		next unless $span > 0;
		my $chunks = int($span / 60000);
		$chunks++ if ($span - $chunks * 60000) > 0;
		$chunks = 1 if $chunks < 1;
		for my $c (0 .. $chunks - 1) {
			my $ca = $comp->{'from'} + $span * $c / $chunks;
			my $cb = $comp->{'from'} + $span * ($c + 1) / $chunks;
			next unless $cb > $ca;
			$carry += $comp->{'total'} * ($cb - $ca) / $span;
			my $take = int($carry + 1e-9);
			next unless $take > 0;
			my $ts = int($cb + 0.5);
			push @measures, {
				timestamp => $ts,
				steps => $take,
				uuid => 'steps-' . $bucket . '-' . $seq,
			};
			$seq++;
			$carry -= $take;
		}
	}
	if ($carry >= 0.5 && @measures) { $measures[-1]->{'steps'} += 1; }
	@measures = sort { $a->{'timestamp'} <=> $b->{'timestamp'} || $a->{'uuid'} cmp $b->{'uuid'} } @measures;
	return \@measures;
}

sub step_source_state_read {
	my ($source) = @_;
	$source = 'watch' unless defined $source && !ref $source && length $source;
	my $state = eval { &subs::cache_get({ app => '__president', context => 'step_source', subcontext => $source }) };
	return ref $state eq 'HASH' ? { %{$state} } : {};
}

sub step_source_state_write {
	my ($source, $state) = @_;
	$source = 'watch' unless defined $source && !ref $source && length $source;
	return {} unless ref $state eq 'HASH';
	eval { &subs::cache_set({ app => '__president', context => 'step_source', subcontext => $source, warranty => '-1y' }, $state) };
	return $state;
}

# Remember that a source was checked even when it had no reading (the phone
# bridge timed out), without moving the last sample's start time: the next
# sample's delta covers the whole interval since that sample, so shortening the
# span to the last check would inflate its rate and break overlap dedup.
sub step_source_touch {
	my ($source, $ts) = @_;
	$source = 'watch' unless defined $source && !ref $source && length $source;
	$ts = (defined $ts && !ref $ts && "$ts" =~ /^\d+(?:\.\d+)?$/) ? $ts + 0 : 0;
	return {} unless $ts > 0;
	my $state = &step_source_state_read($source);
	$state->{'checked'} = $ts if !defined $state->{'checked'} || $ts > $state->{'checked'};
	return &step_source_state_write($source, $state);
}

# The sources a repaired step row says were rebuilt. A repaired copy wins over
# an unrepaired peer's old artifact spans in step_appointment_union.
sub _step_data_repaired {
	my ($raw) = @_;
	my $doc = $raw;
	if (!ref $doc && defined $doc && length $doc) {
		$doc = eval { decode_json($doc) };
	}
	return {} unless ref $doc eq 'HASH' && ref $doc->{'repaired'} eq 'HASH';
	my %out;
	foreach my $source ( keys %{ $doc->{'repaired'} } ) {
		my $value = $doc->{'repaired'}{$source};
		next unless defined $value && !ref $value && $value;
		my $key = lc "$source";
		$key =~ s/[^a-z0-9_-]+/_/g;
		$out{$key} = $value if length $key;
	}
	return \%out;
}

# Merge two copies of one hourly step appointment into the fields to store.
# Both copies carry their raw spans in data, so the union is the same regardless
# of which machine wrote first or how sync delivered it. Returns ($fields, 1)
# when the stored row changes; $fields always carries the settled row so a relay
# can hand the whole picture on.
sub step_appointment_union {
	my ($existing, $incoming) = @_;
	$existing = {} unless ref $existing eq 'HASH';
	$incoming = {} unless ref $incoming eq 'HASH';
	my $bucket = &step_bucket_ms($existing->{'timestamp'} // $incoming->{'timestamp'});
	my $old_rep = &_step_data_repaired($existing->{'data'});
	my $new_rep = &_step_data_repaired($incoming->{'data'});
	my $old = &step_spans_decode($existing->{'data'});
	my $new = &step_spans_decode($incoming->{'data'});
	if ($old_rep->{'phone'} || $new_rep->{'phone'}) {
		# A repaired copy has rebuilt the phone spans; the other copy's short
		# phone spans up to the repair moment are the old lost-state artifacts
		# and must not union back. A later short span (a real reboot reset) is
		# kept.
		my $repair_cutoff = sub {
			my ($value) = @_;
			return (defined $value && "$value" =~ /^\d{12,}$/) ? $value + 0 : undef;
		};
		my $drop_artifacts = sub {
			my ($list, $cutoff) = @_;
			return [ grep {
				my $short_phone = (($_->{'source'} // 'watch') eq 'phone')
					&& ($_->{'to'} - $_->{'from'}) <= 61000;
				!$short_phone || (defined $cutoff && $_->{'to'} > $cutoff);
			} @{ $list } ];
		};
		$old = $drop_artifacts->($old, $repair_cutoff->($new_rep->{'phone'})) unless $old_rep->{'phone'};
		$new = $drop_artifacts->($new, $repair_cutoff->($old_rep->{'phone'})) unless $new_rep->{'phone'};
	}
	my $merged = &step_spans_merge($old, $new);
	my $canon = sub { return JSON::PP->new->canonical->encode($_[0]) };
	my $measures = &step_spans_measures($merged, $bucket);
	my $old_c = $canon->($old);
	my $new_c = $canon->($merged);
	my %repaired = (%{$old_rep}, %{$new_rep});
	if ($old_rep->{'phone'} && $new_rep->{'phone'}
		&& "$old_rep->{'phone'}" =~ /^\d+$/ && "$new_rep->{'phone'}" =~ /^\d+$/) {
		$repaired{'phone'} = ($old_rep->{'phone'} + 0 > $new_rep->{'phone'} + 0)
			? $old_rep->{'phone'} : $new_rep->{'phone'};
	}
	my $old_rep_c = $canon->($old_rep);
	my $new_rep_c = $canon->(\%repaired);
	my $old_measures = '';
	if (defined $existing->{'measures'} && length $existing->{'measures'}) {
		my $dec = eval { decode_json($existing->{'measures'}) };
		$old_measures = ref $dec eq 'ARRAY' ? $canon->($dec) : '';
	}
	my $measures_c = $canon->($measures);
	my $changed = ($old_c ne $new_c || $old_measures ne $measures_c || $old_rep_c ne $new_rep_c) ? 1 : 0;
	my $now = eval { &subs::rightNow() } || time() * 1000;
	my ($earliest, $latest);
	foreach my $s ( @{$merged} ) {
		$earliest = $s->{'from'} if !defined $earliest || $s->{'from'} < $earliest;
		$latest = $s->{'to'} if !defined $latest || $s->{'to'} > $latest;
	}
	my $duration = (defined $earliest && defined $latest) ? $latest - $earliest : 1;
	$duration = 1 if $duration <= 0;
	my %data = ( step_spans => $merged );
	$data{'repaired'} = { map { $_ => $repaired{$_} } sort keys %repaired } if keys %repaired;
	return ({
		measures => encode_json($measures),
		data => encode_json(\%data),
		duration => $duration,
		server_time => $now,
		seen => 'yes',
	}, $changed);
}

sub _step_split_into_buckets {
	my ($bucket_spans, $source, $from, $to, $steps) = @_;
	return unless ref $bucket_spans eq 'HASH';
	return unless defined $from && defined $to && $to > $from && $steps > 0;
	$from = int($from);
	$to = int($to);
	return unless $to > $from;
	my $total = $to - $from;
	my $first_bucket = int($from / $STEP_BUCKET_MS) * $STEP_BUCKET_MS;
	my $last_bucket = int($to / $STEP_BUCKET_MS) * $STEP_BUCKET_MS;
	my ($acc, $taken, $last_span) = (0, 0, undef);
	for (my $bucket = $first_bucket; $bucket <= $last_bucket; $bucket += $STEP_BUCKET_MS) {
		my $a = $from > $bucket ? $from : $bucket;
		my $b = $to < $bucket + $STEP_BUCKET_MS ? $to : $bucket + $STEP_BUCKET_MS;
		next unless $b > $a;
		$acc += $steps * ($b - $a) / $total;
		my $take = int($acc + 1e-9);
		$acc -= $take;
		next unless $take > 0;
		my $span = {
			source => $source,
			from => $a,
			to => $b,
			steps => $take,
		};
		push @{ $bucket_spans->{$bucket} }, $span;
		$last_span = $span;
		$taken += $take;
	}
	if ($taken < $steps) {
		if ($last_span) {
			$last_span->{'steps'} += $steps - $taken;
		}
		else {
			my $bucket = $first_bucket;
			my $a = $from > $bucket ? $from : $bucket;
			my $b = $to < $bucket + $STEP_BUCKET_MS ? $to : $bucket + $STEP_BUCKET_MS;
			push @{ $bucket_spans->{$bucket} }, {
				source => $source,
				from => $a,
				to => $b,
				steps => $steps,
			} if $b > $a;
		}
	}
	return 1;
}

sub step_ingest {
	# Turn a batch of cumulative pedometer samples into step spans and fold them
	# into the hourly appointment for the person. `$base` is the cumulative value
	# just before the batch (0 for a whole AP batch); a count that went backwards
	# means the pedometer reset, so that sample stands on its own rather than
	# losing the steps. `$opts->{source}` names the device class ('watch' or
	# 'phone') so the two pedometers are deduped by their timestamps.
	my ($steps, $base, $opts) = @_;
	return unless ref $steps eq 'ARRAY' && scalar @{$steps};
	$opts = {} unless ref $opts eq 'HASH';
	my $source = defined $opts->{'source'} && !ref $opts->{'source'} ? lc "$opts->{'source'}" : 'watch';
	$source =~ s/[^a-z0-9_-]+/_/g;
	$source = 'watch' unless length $source;
	my $state = &step_source_state_read($source);
	my $last_counter = (defined $state->{'counter'} && !ref $state->{'counter'} && "$state->{'counter'}" =~ /^-?\d+(?:\.\d+)?$/)
		? $state->{'counter'} + 0 : undef;
	my $last_ts = (defined $state->{'ts'} && !ref $state->{'ts'} && "$state->{'ts'}" =~ /^\d+(?:\.\d+)?$/)
		? $state->{'ts'} + 0 : undef;
	my $prev = (defined $base && !ref $base && "$base" =~ /^-?\d+(?:\.\d+)?$/) ? $base + 0 : 0;
	my $prev_ts = $last_ts;
	my $now_ms = eval { &subs::rightNow() } || time() * 1000;
	my $app = &subs::self_app()
		|| &subs::unformat_name(&subs::setting_grabber({ app => 'me', setting => 'my_name' }))
		|| 'me';
	my (%bucket_spans, $first_in_batch, $last_sample_ts, $last_raw, $sample_count);
	$first_in_batch = 1;
	foreach my $step ( @{$steps} ) {
		next unless ref $step eq 'HASH' && defined $step->{'steps'} && !ref $step->{'steps'};
		next unless "$step->{'steps'}" =~ /^-?\d+(?:\.\d+)?$/;
		my $raw = $step->{'steps'} + 0;
		my $sec = $step->{'timestamp'};
		my $to = (defined $sec && !ref $sec && "$sec" =~ /^\d+(?:\.\d+)?$/ && $sec > 0)
			? int($sec * 1000 + 0.5) : $now_ms;
		my $reset = $raw < $prev ? 1 : 0;
		my $delta = $reset ? $raw : ($raw - $prev);
		my $from;
		if (!$first_in_batch && defined $last_sample_ts) {
			$from = $last_sample_ts;
		}
		elsif ($reset) {
			$from = $to - $STEP_DEFAULT_SPAN_MS;
		}
		elsif (defined $prev_ts && $prev_ts > 0 && $prev_ts <= $to) {
			$from = $prev_ts;
		}
		else {
			$from = $to - $STEP_DEFAULT_SPAN_MS;
		}
		$from = $to - $STEP_DEFAULT_SPAN_MS if !defined $from || $from >= $to;
		if ($to - $from > $STEP_MAX_SPAN_MS) { $from = $to - $STEP_MAX_SPAN_MS; }
		if ($delta > 0) {
			&_step_split_into_buckets(\%bucket_spans, $source, $from, $to, $delta);
		}
		$prev = $raw;
		$prev_ts = $to;
		$last_sample_ts = $to;
		$last_raw = $raw;
		$first_in_batch = 0;
		$sample_count++;
	}
	return unless $sample_count;
	&step_source_state_write($source, {
		counter => (defined $last_raw ? $last_raw : $last_counter),
		ts => $last_sample_ts,
	});
	foreach my $bucket ( sort { $a <=> $b } keys %bucket_spans ) {
		my $spans = &step_spans_merge([], $bucket_spans{$bucket});
		next unless ref $spans eq 'ARRAY' && scalar @{$spans};
		my $measures = &step_spans_measures($spans, $bucket);
		next unless ref $measures eq 'ARRAY' && scalar @{$measures};
		my ($first_from, $last_to);
		foreach my $s ( @{$spans} ) {
			$first_from = $s->{'from'} if !defined $first_from || $s->{'from'} < $first_from;
			$last_to = $s->{'to'} if !defined $last_to || $s->{'to'} > $last_to;
		}
		my $duration = (defined $first_from && defined $last_to) ? $last_to - $first_from : 1;
		$duration = 1 if $duration <= 0;
		&Manager::appointment_writer(&subs::controller_builder(), {
			app => $app,
			type => 'measure',
			subtype => 'steps',
			uuid => &step_appointment_uuid($app, $bucket),
			timestamp => $bucket,
			measures => encode_json($measures),
			data => encode_json({ step_spans => $spans }),
			duration => $duration,
			seen => 'yes',
			server_time => $now_ms,
			quiet_child => 1,
		});
	}
	return 1;
}

# ---- repair: rebuild the phone spans a lost counter state inflated ----------
#
# Before the source state kept its warranty, alarm_haircut wiped it every hour.
# The next phone sample then read an empty state and counted its whole
# cumulative counter as one 60-second (or shorter, split at the hour) span. A
# short phone span is therefore a counter marker, not a minute's walking: its
# `steps` is the counter at its end, and the true steps are the difference from
# the previous known counter. Rebuild each app's phone spans from that sequence,
# drop hourly rows left empty, and mark each rewritten row so a peer's old copy
# cannot union the artifacts back.
sub _step_repair_doc {
	my ($raw) = @_;
	my $doc = $raw;
	if (!ref $doc && defined $doc && length $doc) {
		$doc = eval { decode_json($doc) };
	}
	return ref $doc eq 'HASH' ? { %{$doc} } : {};
}

sub _step_repair_phone_events {
	my ($spans) = @_;
	my @sorted = sort {
		$a->{'from'} <=> $b->{'from'}
			|| $a->{'to'} <=> $b->{'to'}
			|| $a->{'steps'} <=> $b->{'steps'}
	} @{ ref $spans eq 'ARRAY' ? $spans : [] };
	my @events;
	foreach my $s ( @sorted ) {
		my $short = $s->{'artifact'} ? 1 : 0;
		if (@events && $events[-1]{'artifact'} && $short
			&& $events[-1]{'to'} == $s->{'from'}
			&& ($s->{'to'} - $events[-1]{'from'}) <= 61000) {
			$events[-1]{'to'} = $s->{'to'} + 0;
			$events[-1]{'steps'} += $s->{'steps'} + 0;
			next;
		}
		push @events, {
			artifact => $short,
			from => $s->{'from'} + 0,
			to => $s->{'to'} + 0,
			steps => $s->{'steps'} + 0,
		};
	}
	return \@events;
}

sub _step_repair_rebuild_phone {
	my ($events) = @_;
	my @out;
	my ($raw, $prev_to);
	foreach my $ev ( @{ ref $events eq 'ARRAY' ? $events : [] } ) {
		if (!$ev->{'artifact'}) {
			push @out, {
				source => 'phone', from => $ev->{'from'}, to => $ev->{'to'}, steps => $ev->{'steps'},
			};
			$raw = (defined $raw ? $raw : 0) + $ev->{'steps'};
			$prev_to = $ev->{'to'};
			next;
		}
		my $new_raw = $ev->{'steps'};
		if (!defined $raw) {
			# The first counter reading is the baseline; counting its whole
			# since-boot value would invent a day of steps.
			$raw = $new_raw;
			$prev_to = $ev->{'to'};
			next;
		}
		my $delta = $new_raw >= $raw ? $new_raw - $raw : $new_raw;
		$raw = $new_raw;
		my $to = $ev->{'to'};
		my $from = defined $prev_to && $prev_to < $to ? $prev_to : $ev->{'from'};
		if ($to - $from > $STEP_MAX_SPAN_MS) { $from = $to - $STEP_MAX_SPAN_MS; }
		push @out, {
			source => 'phone', from => $from, to => $to, steps => $delta,
		} if $delta > 0 && $to > $from;
		$prev_to = $to;
	}
	return \@out;
}

sub steps_repair_plan {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $since = (defined $opts->{'since'} && !ref $opts->{'since'} && "$opts->{'since'}" =~ /^\d+$/)
		? $opts->{'since'} + 0 : 0;
	my $rows = &subs::db_query('select * from appointments where subtype = ? order by timestamp asc, uuid asc', 'steps')->hashes || [];
	my %by_app;
	push @{ $by_app{ $_->{'app'} // '' } }, $_ for @{$rows};
	my $now = eval { &subs::rightNow() } || time() * 1000;
	my $canon = sub { return JSON::PP->new->canonical->encode($_[0]) };
	my (@actions, %summary);
	my ($scanned, $artifacts, $before_total, $after_total) = (0, 0, 0, 0);
	foreach my $app ( sort keys %by_app ) {
		my $app_rows = $by_app{$app};
		my (%row_by_bucket, %bucket_spans, %old_doc, %old_rep, %existing_spans, @phone_spans);
		my $warranty;
		foreach my $row ( @{$app_rows} ) {
			$scanned++;
			my $bucket = &step_bucket_ms($row->{'timestamp'});
			my $rep = &_step_data_repaired($row->{'data'});
			my $spans = &step_spans_decode($row->{'data'});
			$row_by_bucket{$bucket} = $row;
			$old_doc{$bucket} = &_step_repair_doc($row->{'data'});
			$old_rep{$bucket} = $rep;
			$existing_spans{$bucket} = $spans;
			$warranty ||= $row->{'warranty'} if defined $row->{'warranty'} && length $row->{'warranty'};
			foreach my $s ( @{$spans} ) {
				if ( ($s->{'source'} // 'watch') eq 'phone' ) {
					my $artifact = (!$rep->{'phone'} && ($s->{'to'} - $s->{'from'}) <= 61000) ? 1 : 0;
					$artifacts++ if $artifact;
					$before_total += $s->{'steps'} if $s->{'steps'} > 0;
					push @phone_spans, { %{$s}, artifact => $artifact };
				}
				else {
					push @{ $bucket_spans{$bucket} }, $s;
				}
			}
		}
		next unless @phone_spans;
		my $events = &_step_repair_phone_events(\@phone_spans);
		my $rebuilt = &_step_repair_rebuild_phone($events);
		foreach my $s ( @{$rebuilt} ) {
			$after_total += $s->{'steps'} if $s->{'steps'} > 0;
			&_step_split_into_buckets(\%bucket_spans, 'phone', $s->{'from'}, $s->{'to'}, $s->{'steps'});
		}
		my %buckets = map { $_ => 1 } (keys %row_by_bucket, keys %bucket_spans);
		foreach my $bucket ( sort { $a <=> $b } keys %buckets ) {
			my $row = $row_by_bucket{$bucket};
			my $new_spans = &step_spans_merge([], $bucket_spans{$bucket} || []);
			my $old_spans = &step_spans_merge([], $existing_spans{$bucket} || []);
			my $new_measures = @{$new_spans} ? &step_spans_measures($new_spans, $bucket) : [];
			my $old_measures = [];
			if ($row && defined $row->{'measures'} && length $row->{'measures'}) {
				my $dec = eval { decode_json($row->{'measures'}) };
				$old_measures = $dec if ref $dec eq 'ARRAY';
			}
			my $spans_changed = $canon->($new_spans) ne $canon->($old_spans) ? 1 : 0;
			my $measures_changed = $canon->($new_measures) ne $canon->($old_measures) ? 1 : 0;
			next unless $spans_changed || $measures_changed || (!$row && @{$new_spans});
			next if $bucket < $since;
			my $before = 0;
			$before += $_->{'steps'} for grep { ($_->{'source'} // 'watch') eq 'phone' } @{$old_spans};
			my $after = 0;
			$after += $_->{'steps'} for grep { ($_->{'source'} // 'watch') eq 'phone' } @{$new_spans};
			if (!@{$new_spans}) {
				push @actions, {
					action => 'delete', app => $app, uuid => $row->{'uuid'},
					bucket => $bucket, before_phone => $before, after_phone => 0,
				} if $row;
				next;
			}
			my %repaired = %{ $old_rep{$bucket} || {} };
			my $cutoff = (defined $repaired{'phone'} && "$repaired{'phone'}" =~ /^\d+$/ 
				&& $repaired{'phone'} + 0 > $now) ? $repaired{'phone'} + 0 : $now;
			$repaired{'phone'} = $cutoff;
			my %doc = %{ $old_doc{$bucket} || {} };
			$doc{'step_spans'} = $new_spans;
			$doc{'repaired'} = { map { $_ => 1 } sort keys %repaired };
			my ($first_from, $last_to);
			foreach my $s ( @{$new_spans} ) {
				$first_from = $s->{'from'} if !defined $first_from || $s->{'from'} < $first_from;
				$last_to = $s->{'to'} if !defined $last_to || $s->{'to'} > $last_to;
			}
			my $duration = (defined $first_from && defined $last_to) ? $last_to - $first_from : 1;
			$duration = 1 if $duration <= 0;
			push @actions, {
				action => $row ? 'update' : 'insert',
				app => $app,
				uuid => $row ? $row->{'uuid'} : &step_appointment_uuid($app, $bucket),
				bucket => $bucket,
				data => encode_json(\%doc),
				measures => encode_json($new_measures),
				duration => $duration,
				warranty => ($row && defined $row->{'warranty'} && length $row->{'warranty'})
					? $row->{'warranty'} : $warranty,
				before_phone => $before,
				after_phone => $after,
			};
		}
	}
	my %counts = ( update => 0, insert => 0, delete => 0 );
	$counts{ $_->{'action'} }++ for @actions;
	return {
		actions => \@actions,
		now => $now,
		summary => {
			rows_scanned => $scanned,
			artifacts => $artifacts,
			updates => $counts{'update'} || 0,
			inserts => $counts{'insert'} || 0,
			deletes => $counts{'delete'} || 0,
			phone_before => $before_total,
			phone_after => $after_total,
		},
	};
}

sub steps_repair_apply {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $plan = &steps_repair_plan($opts);
	my %out = %{$plan};
	$out{'applied'} = 0;
	return \%out unless $opts->{'apply'};
	my $now = eval { &subs::rightNow() } || time() * 1000;
	my @deletions;
	my $applied = 0;
	my $warranty_default;
	foreach my $a ( sort { $a->{'bucket'} <=> $b->{'bucket'} } @{ $plan->{'actions'} } ) {
		if ($a->{'action'} eq 'update') {
			&subs::db_update('appointments', {
				data => $a->{'data'},
				measures => $a->{'measures'},
				duration => $a->{'duration'},
				seen => 'yes',
				server_time => $now,
			}, { uuid => $a->{'uuid'}, app => $a->{'app'} });
			$applied++;
		}
		elsif ($a->{'action'} eq 'insert') {
			my $warranty = $a->{'warranty'};
			if (!defined $warranty || !length $warranty) {
				unless (defined $warranty_default) {
					my $spec = &subs::setting_grabber({ app => 'me', setting => 'warranty' });
					$spec = '-10y' unless defined $spec && !ref $spec && length "$spec";
					$warranty_default = eval { &subs::ago_calc($spec, $now) };
				}
				$warranty = $warranty_default;
			}
			&subs::db_insert('appointments', {
				app => $a->{'app'},
				uuid => $a->{'uuid'},
				type => 'measure',
				subtype => 'steps',
				timestamp => $a->{'bucket'},
				data => $a->{'data'},
				measures => $a->{'measures'},
				duration => $a->{'duration'},
				seen => 'yes',
				server_time => $now,
				warranty => $warranty,
			});
			$applied++;
		}
		elsif ($a->{'action'} eq 'delete') {
			&subs::db_delete('appointments', { uuid => $a->{'uuid'}, app => $a->{'app'} });
			push @deletions, {
				table => 'appointments', app => $a->{'app'}, uuid => $a->{'uuid'},
				scope => 'single', server_time => $now,
			};
			$applied++;
		}
	}
	&subs::deletion_registration_many(\@deletions) if @deletions;
	my $days = 2;
	foreach my $a ( @{ $plan->{'actions'} } ) {
		my $d = int(($now - ($a->{'bucket'} || 0)) / (86400 * 1000)) + 2;
		$days = $d if $d > $days;
	}
	$days = 900 if $days > 900;
	eval { &subs::rollup_refresh(days => $days) };
	$out{'applied'} = $applied;
	$out{'rollup_days'} = $days;
	return \%out;
}

1;

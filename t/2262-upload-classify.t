#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/File.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc5.pm lib/JawnOS/Controller/manager_configure.pm
# covers:    uploads are classified by their real bytes (plaintext_verdict) before the browser Content-Type or the file name; risky uploads (executables, macro containers, type/name contradictions, ClamAV detections) are flagged on the record instead of being filed silently

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);

require JawnOS::Domain::Loader;
subs::preload('upload_head_bytes upload_mime_family upload_name_family upload_family upload_scan_clam upload_risk plaintext_verdict');

# --- the MIME family of a header / of a sniffed verdict ---------------------

is( &subs::upload_mime_family('image/png'), 'image', 'an image header is an image' );
is( &subs::upload_mime_family('VIDEO/MP4'), 'video', 'a video header is a video' );
is( &subs::upload_mime_family('audio/wav'), 'audio', 'an audio header is audio' );
is( &subs::upload_mime_family('application/ogg'), 'audio', 'an Ogg stream is audio' );
is( &subs::upload_mime_family('application/pdf'), 'scan', 'a PDF is a scan' );
is( &subs::upload_mime_family('application/zip'), 'software', 'other application containers are software' );
is( &subs::upload_mime_family('application/octet-stream'), '', 'octet-stream names no family' );
is( &subs::upload_mime_family('text/plain'), '', 'plain text names no family' );
is( &subs::upload_mime_family(undef), '', 'undef names no family' );

# --- the extension fallback --------------------------------------------------

is( &subs::upload_name_family('photo.JPG'), 'image', 'extension fallback names an image' );
is( &subs::upload_name_family('x.mkv'), 'video', 'extension fallback names a video' );
is( &subs::upload_name_family('voice.ogg'), 'audio', 'extension fallback names audio' );
is( &subs::upload_name_family('doc.pdf'), 'scan', 'extension fallback names a PDF' );
is( &subs::upload_name_family('notes.txt'), '', 'an unknown extension names no family' );

my $dir = tempdir(CLEANUP => 1);
write_file("$dir/pic.png", "\x89PNG\r\n\x1a\n" . "x" x 64);
my $shell = "#!/bin/sh\necho hi\n" . "x" x 64;
write_file("$dir/run.sh", $shell);

# --- upload_family: the bytes win over a generic or lying header ------------

{
	my $head = &subs::upload_head_bytes("$dir/pic.png");
	my $fam = &subs::upload_family($head, 'application/octet-stream', 'blob');
	is( $fam->{'family'}, 'image', 'a PNG sent as octet-stream is still filed as an image' );
	is( $fam->{'type'}, 'image', 'and its upload type is image' );
	is( $fam->{'folder'}, 'photo_location', 'in the photo folder' );
	ok( $fam->{'thumb'}, 'and it gets thumbnails' );
	is( $fam->{'mismatch'}, 0, 'no mismatch when the header named no family' );

	my $lied = &subs::upload_family($head, 'video/mp4', 'clip.mp4');
	is( $lied->{'family'}, 'image', 'a PNG that claimed to be a video is filed as an image' );
	is( $lied->{'mismatch'}, 1, 'and the contradiction is recorded' );

	my $unknown = &subs::upload_family('', 'video/mp4', 'clip.mp4');
	is( $unknown->{'family'}, 'video', 'unrecognised bytes fall back to the header' );
	is( $unknown->{'type'}, 'video', 'and the upload type follows it' );

	my $extonly = &subs::upload_family('', 'application/octet-stream', 'a.avi');
	is( $extonly->{'family'}, 'video', 'empty header and bytes fall back to the extension' );

	my $text = &subs::upload_family("a plain ascii sentence for the note, with a newline\n", 'text/plain', 'note.txt');
	is( $text->{'family'}, '', 'plain text has no media family' );
	is( $text->{'type'}, '', 'and no upload type of its own' );
	is( $text->{'folder'}, 'download_location', 'text lands in Downloads' );
	ok( !$text->{'thumb'}, 'text gets no thumbnails' );
}

# --- upload_risk: executable, macro, contradiction, clean -------------------

{
	my $exe = "MZ" . ("\0" x 58) . "PE\0\0" . ("\0" x 32);
	my $risk = &subs::upload_risk("$dir/missing", $exe, 'setup.exe', 'application/octet-stream');
	is( $risk->{'level'}, 'dangerous', 'a Windows executable is dangerous' );
	ok( grep({ /Windows executable/ } @{$risk->{'reasons'}}), 'the reason names the executable' );
	is( $risk->{'scan'}, 'unchecked', 'with no ClamAV the scan is unchecked, never clean' );

	my $png = &subs::upload_head_bytes("$dir/pic.png");
	my $claim = &subs::upload_risk("$dir/missing", $png, 'photo.png', 'video/mp4');
	is( $claim->{'level'}, 'suspicious', 'a picture claiming to be a video is suspicious' );
	ok( grep({ /claimed to be video\/mp4/ } @{$claim->{'reasons'}}), 'the contradiction is named' );

	my $script = &subs::upload_risk("$dir/missing", $shell, 'deploy.sh', 'text/plain');
	is( $script->{'level'}, 'dangerous', 'a script by extension is dangerous' );
	ok( grep({ /\.sh/ } @{$script->{'reasons'}}), 'the extension is named' );

	my $clean = &subs::upload_risk("$dir/missing", $png, 'photo.png', 'image/png');
	is( $clean->{'level'}, 'clean', 'a real PNG sent as an image is clean' );
	is_deeply( $clean->{'reasons'}, [], 'with no reasons' );
}

# --- ClamAV, when a scanner is on PATH: a detection is infected -------------

{
	my $bin = "$dir/bin";
	make_path($bin);
	write_file("$bin/clamdscan", "#!/bin/sh\necho '\$3: Eicar-Test-Signature FOUND'\nexit 1\n");
	chmod 0755, "$bin/clamdscan";
	local $ENV{'PATH'} = "$bin:/usr/bin:/bin";
	my $scan = &subs::upload_scan_clam("$dir/pic.png");
	is( $scan->{'verdict'}, 'infected', 'a FOUND line is read as infected' );
	is( $scan->{'detail'}, 'Eicar-Test-Signature', 'and the signature is kept' );
	my $png = &subs::upload_head_bytes("$dir/pic.png");
	my $risk = &subs::upload_risk("$dir/pic.png", $png, 'photo.png', 'image/png');
	is( $risk->{'level'}, 'infected', 'the upload risk escalates to infected' );
	ok( grep({ /virus scanner found Eicar-Test-Signature/ } @{$risk->{'reasons'}}), 'the infection reason is recorded' );

	write_file("$bin/clamdscan", "#!/bin/sh\necho OK\nexit 0\n");
	chmod 0755, "$bin/clamdscan";
	my $ok = &subs::upload_scan_clam("$dir/pic.png");
	is( $ok->{'verdict'}, 'clean', 'exit 0 is a clean answer from the scanner' );
}

# --- the routes use the helpers ---------------------------------------------

{
	my $misc5 = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_misc5.pm");
	like( $misc5, qr/upload_family\(&subs::upload_head_bytes\(\$upload->\{'path'\}\)/, 'the upload route classifies by the bytes it received' );
	like( $misc5, qr/upload_risk\(\$filename, &subs::upload_head_bytes\(\$filename\)/, 'and inspects the filed copy for risk' );
	like( $misc5, qr/mime => \(\$family->\{'mime'\} \|\| ''\)/, 'and records the sniffed MIME on the file record' );
	my $conf = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_configure.pm");
	like( $conf, qr/upload_family\(&subs::upload_head_bytes\(\$upload->\{'path'\}\)/, 'the attribute upload route classifies by the bytes too' );
	like( $conf, qr/upload_risk\(\$filename, &subs::upload_head_bytes\(\$filename\)/, 'and inspects the filed copy for risk' );
	my $dialog = read_file("$FindBin::Bin/../public/js/manager/dialog.js");
	like( $dialog, qr/function jawnosUploadRiskReview\(risks, context\)/, 'a risky upload opens a review dialog' );
	like( $dialog, qr/class="hover upload_risk_delete"/, 'which offers Delete' );
	like( $dialog, qr/class="hover upload_risk_save"/, 'and Save' );
	like( $dialog, qr/url: '\/manager\/delete_file'/, 'Delete removes the filed file through the delete route' );
	like( $dialog, qr/url\.indexOf\('\/manager\/upload_file'\) === -1/, 'every upload response is checked for risk' );
	like( $misc5, qr/returner->\{'risks'\}/, 'the upload route hands the page the risks it found' );
}

done_testing();

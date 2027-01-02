#!/usr/bin/perl
# tests-for: scripts/agent_write_mcp.pl scripts/media_agent.pl lib/JawnOS/Domain/MediaAgent.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/gb/coding_tools.jawncode perl/gb/coding_tools_generated.pl docs/agent-write-mcp.md docs/AGENTS-agents.md
# covers:    Media handling for the MCP server and the Coding agent. Domain
#           MediaAgent classifies files by magic bytes and extension, probes
#           image/audio/video metadata (ImageMagick, ffprobe), shrinks an image
#           to a small WebP, builds a video contact sheet, extracts PDF/office/
#           HTML/text, previews binary bytes, and renders an inspect result.
#           The MCP jawnos_media tool is listed, returns metadata text plus an
#           image content block for an image, extracts a document, previews a
#           binary, and jawnos_read now points binary files at it. The Coding
#           agent's media verb is in @gb::coding_tools, offered in every access
#           level as a read-only look, and Manager::coding_execute inspects
#           files, refuses escapes and its read verb refuses binary with a
#           media pointer. scripts/media_agent.pl probes a file without booting
#           the house and reports an unknown op as a failed result. Vision and
#           audio transcription need the house and are covered through the
#           stubbed bridge path only.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use MIME::Base64 qw(decode_base64 encode_base64);
use Symbol qw(gensym);
use Test::More;

use lib "$FindBin::Bin/../lib";

delete $ENV{'JAWNOS_AGENT'} if defined $ENV{'JAWNOS_AGENT'};

my $root = abs_path("$FindBin::Bin/..");
my $tmp = tempdir(CLEANUP => 1);

sub which {
	my ($name) = @_;
	return '' unless defined $name && length $name;
	for my $dir ( split /:/, ($ENV{'PATH'} // '') ) {
		next unless length $dir;
		my $cand = "$dir/$name";
		return $cand if -f $cand && -x $cand;
	}
	return '';
}

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub read_raw {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $raw = <$fh>;
	close $fh;
	return defined $raw ? $raw : '';
}

sub run_cmd {
	my (@argv) = @_;
	my $pid = fork();
	die "fork: $!" unless defined $pid;
	if ($pid == 0) {
		open(STDOUT, '>', '/dev/null');
		open(STDERR, '>', '/dev/null');
		exec { $argv[0] } @argv;
		exit 127;
	}
	waitpid($pid, 0);
	return $? >> 8;
}

my $magick = which('magick') || which('convert');
my $ffmpeg = which('ffmpeg');
my $ffprobe = which('ffprobe');
my $tesseract = which('tesseract');
my $zip_bin = which('zip');
my $sample_png = "$root/public/icons/edit.png";

# A tiny real PNG, a PDF with an uncompressed text stream, an HTML page, a text
# file and a binary blob in a scratch folder for the direct module checks.
my $media_dir = "$tmp/media";
make_path($media_dir);
my $png = "$media_dir/sample.png";
if (-f $sample_png) { copy($sample_png, $png) or die "copy png: $!"; }
else {
	# 1x1 transparent PNG, standard bytes.
	put_file($png, decode_base64('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+863lWQAAAABJRU5ErkJggg=='));
}
my $pdf = "$media_dir/doc.pdf";
put_file($pdf, "%PDF-1.4\n1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n2 0 obj\n<< /Type /Pages /Kids [3 0 R] /Count 1 >>\nendobj\n3 0 obj\n<< /Type /Page /Parent 2 0 R /Contents 4 0 R >>\nendobj\n4 0 obj\n<< /Length 54 >>\nstream\nBT /F1 12 Tf 72 720 Td (Hello Agent Media PDF) Tj ET\nendstream\nendobj\n%%EOF\n");
my $html = "$media_dir/page.html";
put_file($html, "<html><head><style>p{color:red}</style></head><body><h1>Hello Media Page</h1><script>hidden_script_token</script><p>Body words</p></body></html>");
my $txt = "$media_dir/notes.txt";
put_file($txt, "plain text for media\n");
my $blob = "$media_dir/blob.bin";
put_file($blob, "\x00\x01\x02\x03\xFFHelloBinaryWorld\x00");

# ---- Domain/MediaAgent: classification, probing and extraction -------------
require JawnOS::Domain::Loader;
require JawnOS::Domain::MediaAgent;

ok(subs::provides('media_agent_inspect'), 'Domain/Loader maps media_agent_inspect');
ok(subs::provides('media_agent_sniff'), 'Domain/Loader maps media_agent_sniff');

is(subs::media_agent_sniff($png)->{'kind'}, 'image', 'a PNG is classified as an image');
is(subs::media_agent_sniff($blob)->{'kind'}, 'binary', 'a blob with NUL bytes is binary');
is(subs::media_agent_sniff($txt)->{'kind'}, 'text', 'a text file is text');
is(subs::media_agent_sniff($pdf)->{'kind'}, 'pdf', 'a PDF header wins over the extension');

my $probe = subs::media_agent_probe($png);
ok($probe->{'ok'}, 'a PNG probes ok');
is($probe->{'mime'}, 'image/png', 'the PNG MIME type is image/png');
is($probe->{'bytes'}, -s $png, 'the byte count matches the file');
ok($probe->{'width'} > 0 && $probe->{'height'} > 0, 'the image has dimensions');
my @plines = subs::media_agent_probe_lines($probe);
like(join("\n", @plines), qr/type: image \(image\/png\)/, 'probe lines name the media type');

my $grab = subs::media_agent_image_grab($png);
ok($grab->{'ok'}, 'the image shrinks to a preview') or diag($grab->{'error'} // '');
my $grab_bytes = defined $grab->{'data'} ? decode_base64($grab->{'data'}) : '';
if (($grab->{'mime'} // '') eq 'image/webp') {
	is(substr($grab_bytes, 0, 4), 'RIFF', 'the WebP preview starts with RIFF');
	is(substr($grab_bytes, 8, 4), 'WEBP', 'and carries the WEBP tag');
}
else {
	like($grab->{'mime'} // '', qr/^image\//, 'without ImageMagick a small original image comes back as an image');
}
ok($grab->{'bytes'} > 0, 'the preview has bytes');

SKIP: {
	skip 'tesseract is not installed', 1 unless length $tesseract;
	my $ocr = subs::media_agent_image_ocr($grab);
	ok(defined $ocr, 'OCR on a prepared image returns text (possibly empty)');
}

my ($doc_text, $doc_method, $doc_note) = subs::media_agent_doc_text($pdf);
ok(defined $doc_text && $doc_text =~ /Hello Agent Media PDF/, 'PDF text is extracted')
	or diag("pdf text: " . (defined $doc_text ? $doc_text : 'undef') . " note: " . ($doc_note // ''));
like($doc_method // '', qr/^(?:pdftotext|mutool|gs|internal)$/, 'the PDF text method is named');

my ($html_text, $html_method) = subs::media_agent_doc_text($html);
like($html_text // '', qr/Hello Media Page/, 'HTML text is extracted');
like($html_text // '', qr/Body words/, 'HTML paragraphs are extracted');
unlike($html_text // '', qr/hidden_script_token/, 'HTML script content is stripped');

my $preview = subs::media_agent_preview($blob);
like($preview, qr/^00000000\s+00 01 02 03/m, 'binary preview shows a hex dump');
like($preview, qr/HelloBinaryWorld/, 'binary preview lists printable strings');

SKIP: {
	skip 'zip is not installed', 1 unless length $zip_bin;
	my $src = "$media_dir/docx_src";
	make_path("$src/word");
	put_file("$src/word/document.xml", '<w:document><w:body><w:p><w:r><w:t>Hello Docx Media</w:t></w:r></w:p></w:body></w:document>');
	my $docx = "$media_dir/report.docx";
	my $old_cwd = getcwd();
	chdir($src) or die "chdir $src: $!";
	my $rc = run_cmd($zip_bin, '-q', '-r', $docx, 'word');
	chdir($old_cwd) or die "chdir back: $!";
	my ($t, $m) = subs::media_agent_doc_text($docx);
	ok($rc == 0 && defined $t && $t =~ /Hello Docx Media/, 'DOCX text is extracted from word/document.xml')
		or diag("docx text: " . (defined $t ? $t : 'undef') . " method: " . ($m // ''));
}

SKIP: {
	skip 'ffmpeg/magick are not installed', 6 unless length $ffmpeg && length $magick;
	my $wav = "$media_dir/tone.wav";
	my $wrc = run_cmd($ffmpeg, '-nostdin', '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'sine=frequency=440:duration=1', $wav);
	skip 'ffmpeg could not make a test WAV', 6 unless $wrc == 0 && -s $wav;
	my $wprobe = subs::media_agent_probe($wav);
	ok($wprobe->{'ok'}, 'a WAV probes ok');
	is($wprobe->{'kind'}, 'audio', 'the WAV is audio');
	like(join("\n", subs::media_agent_probe_lines($wprobe)), qr/duration: /, 'audio probe reports a duration');
	my $trans = subs::media_agent_transcribe($wav, { language => 'en' });
	ok(ref $trans eq 'HASH' && !$trans->{'ok'}, 'transcription without the house reports why') or diag($trans->{'error'} // '');
	like($trans->{'error'} // '', qr/(?:house transcription engines|local speech model|ffmpeg)/, 'and names the missing engine');

	my $mp4 = "$media_dir/clip.mp4";
	my $vrc = run_cmd($ffmpeg, '-nostdin', '-y', '-loglevel', 'error', '-f', 'lavfi', '-i', 'testsrc=duration=2:size=160x120:rate=5', $mp4);
	skip 'ffmpeg could not make a test MP4', 1 unless $vrc == 0 && -s $mp4;
	my $frames = subs::media_agent_video_frames($mp4, { frames => 4 });
	ok(ref $frames eq 'HASH' && $frames->{'ok'} && ref $frames->{'frames'} eq 'ARRAY' && @{ $frames->{'frames'} } >= 1,
		'a video yields sampled frames in a contact sheet') or diag($frames->{'error'} // '');
}

# inspect a text file and a binary: lines and sections come back
my $inspect_txt = subs::media_agent_inspect($txt, { describe => 0, transcribe => 0, ocr => 0 });
ok($inspect_txt->{'ok'}, 'inspect reads a text file');
is($inspect_txt->{'kind'}, 'text', 'inspect names the kind');
like(subs::media_agent_render($inspect_txt), qr/plain text for media/, 'the rendered result carries the text');

my $inspect_blob = subs::media_agent_inspect($blob, { describe => 0, transcribe => 0, ocr => 0, base64 => 1 });
ok($inspect_blob->{'ok'}, 'inspect reads a binary file');
like($inspect_blob->{'base64'} // '', qr/^AAEC/, 'base64 of the blob is returned when asked');

# ---- scripts/media_agent.pl: the house-side bridge (probe op needs no house)
{
	my $script = "$root/scripts/media_agent.pl";
	ok(-f $script, 'scripts/media_agent.pl exists');
	my $req = "$media_dir/req.json";
	my $res = "$media_dir/res.json";
	put_file($req, JSON::PP->new->utf8->encode({ op => 'probe', path => $png }));
	my $rc = run_cmd($^X, $script, '--request', $req, '--result', $res);
	is($rc, 0, 'the bridge probe exits 0') or diag(read_raw($res));
	my $out = eval { JSON::PP->new->utf8->decode(read_raw($res)) };
	ok(ref $out eq 'HASH' && $out->{'ok'}, 'the bridge probe answers ok');
	is($out->{'probe'}{'kind'} // '', 'image', 'the bridge probe reports the kind');

	put_file($req, JSON::PP->new->utf8->encode({ op => 'bogus', path => $png }));
	$rc = run_cmd($^X, $script, '--request', $req, '--result', $res);
	is($rc, 1, 'an unknown bridge op exits 1');
	my $bad = eval { JSON::PP->new->utf8->decode(read_raw($res)) };
	like($bad->{'error'} // '', qr/unknown media op/, 'and names the unknown op');
}

# ---- MCP jawnos_media in a temp checkout -----------------------------------
{
	my $repo = "$tmp/jawnos";
	make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");
	copy("$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl")
		or die "copy agent_write_mcp.pl: $!";
	chmod(0755, "$repo/scripts/agent_write_mcp.pl");
	copy("$root/scripts/media_agent.pl", "$repo/scripts/media_agent.pl")
		or die "copy media_agent.pl: $!";
	chmod(0755, "$repo/scripts/media_agent.pl");
	copy("$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$repo/lib/JawnOS/Domain/PrivacyFilter.pm")
		or die "copy PrivacyFilter.pm: $!";
	copy("$root/lib/JawnOS/Domain/MediaAgent.pm", "$repo/lib/JawnOS/Domain/MediaAgent.pm")
		or die "copy MediaAgent.pm: $!";
	copy($png, "$repo/sample.png") or die "copy sample.png: $!";
	copy($pdf, "$repo/doc.pdf") or die "copy doc.pdf: $!";
	copy($txt, "$repo/notes.txt") or die "copy notes.txt: $!";
	put_file("$repo/blob.bin", "\x00\x01\x02\x03HelloBinaryWorld\x00binary data");

	my $mcp_line = sub { JSON::PP->new->utf8->encode($_[0]) . "\n" };
	my $run_mcp_steps = sub {
		my (@requests) = @_;
		local $ENV{'JAWNOS_MCP_LOG_OFF'} = 1;
		my $old = getcwd();
		chdir($repo) or die "chdir $repo: $!";
		my $in;
		my $out = gensym();
		my $err = gensym();
		my $pid = open3($in, $out, $err, $^X, "$repo/scripts/agent_write_mcp.pl");
		chdir($old);
		binmode($in, ':raw');
		binmode($out, ':raw');
		binmode($err, ':raw');
		my @msgs;
		for my $req (@requests) {
			my $line = $mcp_line->($req);
			my $off = 0;
			while ($off < length $line) {
				my $n = syswrite($in, $line, length($line) - $off, $off);
				die "write mcp request: $!" unless defined $n && $n > 0;
				$off += $n;
			}
			my $buf = '';
			my $sel = IO::Select->new($out, $err);
			while ($buf !~ /\n/) {
				my @ready = $sel->can_read(30);
				die 'timed out waiting for MCP response' unless @ready;
				for my $fh (@ready) {
					my $n = sysread($fh, my $chunk, 65536);
					if (!defined $n || $n == 0) { $sel->remove($fh); next; }
					$buf .= $chunk if fileno($fh) == fileno($out);
				}
			}
			my $msg = eval { JSON::PP->new->utf8->decode($buf) };
			push @msgs, defined $msg ? $msg : { parse_error => "$@" };
		}
		close $in;
		waitpid($pid, 0);
		return \@msgs;
	};
	my $call = sub {
		my ($id, $args) = @_;
		return { jsonrpc => '2.0', id => $id, method => 'tools/call',
			params => { name => 'jawnos_media', arguments => $args } };
	};

	my $msgs = $run_mcp_steps->(
		{ jsonrpc => '2.0', id => 1, method => 'initialize',
			params => { protocolVersion => '2024-11-05', clientInfo => { name => 'zed-media-test' } } },
		{ jsonrpc => '2.0', id => 2, method => 'tools/list', params => {} },
		$call->(3, { path => 'sample.png', describe => JSON::PP::false, ocr => JSON::PP::false, transcribe => JSON::PP::false }),
		$call->(4, { path => 'doc.pdf', describe => JSON::PP::false, ocr => JSON::PP::false, transcribe => JSON::PP::false }),
		$call->(5, { path => 'notes.txt', describe => JSON::PP::false, ocr => JSON::PP::false, transcribe => JSON::PP::false }),
		$call->(6, { path => 'blob.bin', describe => JSON::PP::false, ocr => JSON::PP::false, transcribe => JSON::PP::false }),
		$call->(7, {}),
		$call->(8, { path => 'sample.png', bogus => 1 }),
		$call->(9, { path => 'sample.png', language => 'english' }),
		{ jsonrpc => '2.0', id => 10, method => 'tools/call',
			params => { name => 'jawnos_read', arguments => { path => 'blob.bin' } } },
	);

	my ($listed) = grep { ($_->{'name'} // '') eq 'jawnos_media' } @{ $msgs->[1]{result}{tools} // [] };
	ok($listed, 'tools/list offers jawnos_media') or diag(JSON::PP->new->canonical->encode($msgs->[1]));
	is_deeply($listed->{'inputSchema'}{'required'}, ['path'], 'jawnos_media requires path');
	ok($listed->{'inputSchema'}{'properties'}{'describe'}, 'jawnos_media schema has describe');
	like($listed->{'description'} // '', qr/image content block/, 'jawnos_media says it returns an image content block');
	like($listed->{'description'} // '', qr/instead of jawnos_read for binary files/, 'jawnos_media says to use it for binary files');

	my $img_res = $msgs->[2]{result} // {};
	is($img_res->{'isError'}, 0, 'jawnos_media inspects an image') or diag(JSON::PP->new->canonical->encode($img_res));
	my @img_content = @{ $img_res->{'content'} || [] };
	ok(@img_content >= 2, 'the image call returns a text block and an image block');
	like($img_content[0]{'text'} // '', qr/type: image \(image\/png\)/, 'the text block names the image type');
	like($img_content[0]{'text'} // '', qr/dimensions: \d+x\d+/, 'the text block carries the dimensions');
	is($img_content[1]{'type'}, 'image', 'the second content block is an image');
	like($img_content[1]{'mimeType'} // '', qr/^image\//, 'the image block carries an image MIME type');
	ok(length($img_content[1]{'data'} // '') > 20, 'the image block carries base64 data');
	ok(length(decode_base64($img_content[1]{'data'} // '')) > 0, 'the image block decodes');

	my $pdf_res = $msgs->[3]{result}{content}[0]{text} // '';
	like($pdf_res, qr/Hello Agent Media PDF/, 'jawnos_media extracts PDF text');
	is($msgs->[3]{result}{isError}, 0, 'the PDF call is not an error');

	my $txt_res = $msgs->[4]{result}{content}[0]{text} // '';
	like($txt_res, qr/plain text for media/, 'jawnos_media extracts a text file');

	my $blob_res = $msgs->[5]{result}{content}[0]{text} // '';
	like($blob_res, qr/HelloBinaryWorld/, 'jawnos_media previews a binary file');
	like($blob_res, qr/^file: blob\.bin$/m, 'jawnos_media names the file');

	ok($msgs->[6]{error}, 'jawnos_media without path is a JSON-RPC error');
	like($msgs->[7]{error}{message} // '', qr/unknown argument/, 'an unknown argument is refused');
	like($msgs->[8]{error}{message} // '', qr/language must be/, 'a bad language code is refused');

	is($msgs->[9]{result}{isError}, 1, 'jawnos_read on a binary file is a tool error');
	like($msgs->[9]{result}{content}[0]{text} // '', qr/is a binary file; use jawnos_media/,
		'jawnos_read points binary files at jawnos_media');
}

# ---- the Coding agent: media verb ------------------------------------------
require JawnOS::Domain::Coding;
require JawnOS::Domain::Misc;
require "$root/perl/gb/03_engines_and_tools.pl";
require "$root/lib/JawnOS/Manager/Part29.pm";
{
	no warnings 'redefine';
	*Manager::coding_path = sub { &subs::coding_path(@_) };
}

my ($media_row) = grep { ($_->{'name'} // '') eq 'media' } @gb::coding_tools;
ok(ref $media_row eq 'HASH', 'the coding-tool registry has a media row');
my $media_example = eval { JSON::PP->new->utf8->decode($media_row->{'example'} // '') };
ok(ref $media_example eq 'HASH' && ($media_example->{'action'} // '') eq 'media', 'media has a valid JSON example for its own action');
like($media_row->{'desc'} // '', qr/binary file/, 'media describes its binary-file role');
ok(grep({ $_ eq 'media' } @subs::CODING_VERB_ORDER), 'media is in CODING_VERB_ORDER');
ok(grep({ $_ eq 'media' } @subs::CODING_SURVEY_READ_VERBS), 'media counts as a survey read');
ok(&subs::coding_action_read_only({ action => 'media', path => 'lib/x.png' }), 'media is a read-only action');
ok(&subs::coding_tool_offered('media', 'sandbox', 'read'), 'media is offered in Sandbox read tasks');
ok(&subs::coding_tool_offered('media', 'off', 'write'), 'media is offered in Off write tasks');

{
	my $crepo = "$tmp/crepo";
	make_path("$crepo/lib");
	copy($png, "$crepo/pic.png") or die "copy pic.png: $!";
	copy($pdf, "$crepo/doc.pdf") or die "copy doc.pdf: $!";
	put_file("$crepo/notes.txt", "hello coding media\n");
	put_file("$crepo/data.bin", "\x00\x01\x02\x03binary coding data");

	no warnings 'redefine';
	local *subs::coding_repo = sub { $crepo };
	local *Manager::coding_repo = sub { $crepo };
	my $act = sub { Manager::coding_execute(undef, $_[0], {}) };

	my $img = $act->({ action => 'media', path => 'pic.png', describe => 0, ocr => 0, transcribe => 0 });
	like($img, qr/^media: pic\.png/, 'the media verb reports the file it inspected');
	like($img, qr/type: image \(image\/png\)/, 'the media verb names the image type');
	like($img, qr/preview: \d+x\d+ image\//, 'the media verb reports the image preview');

	my $pdft = $act->({ action => 'media', path => 'doc.pdf', describe => 0, transcribe => 0 });
	like($pdft, qr/Hello Agent Media PDF/, 'the media verb extracts PDF text');

	my $txtt = $act->({ action => 'media', path => 'notes.txt', describe => 0, transcribe => 0 });
	like($txtt, qr/hello coding media/, 'the media verb reads a text file');

	my $bint = $act->({ action => 'media', path => 'data.bin', describe => 0, transcribe => 0 });
	like($bint, qr/binary coding data/, 'the media verb previews a binary file');

	like($act->({ action => 'media', path => '../etc/passwd' }), qr/^refused:/, 'the media verb refuses an escaping path');
	like($act->({ action => 'media' }), qr/^refused:/, 'the media verb requires a path');
	like($act->({ action => 'media', path => 'missing.png' }), qr/^no such file/, 'the media verb reports a missing file');

	my $rd = $act->({ action => 'read', path => 'pic.png' });
	like($rd, qr/^refused: pic\.png is a binary file/, 'the read verb refuses a binary file');
	like($rd, qr/use the media verb/, 'and points at the media verb');
}

done_testing();

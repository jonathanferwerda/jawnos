package subs;

# MediaAgent: inspect images, audio, video, PDF/office documents, archives and
# other binary files for the Coding agent and the MCP server. Pure core Perl
# plus optional local tools (ImageMagick, ffmpeg/ffprobe, tesseract); the
# house-only Vision and transcription helpers are called only when the house
# has booted (subs::ai_chat_role, subs::whisper_local_transcribe). Loaded
# lazily in the house through lib/JawnOS/Domain/Loader.pm; the standalone MCP
# server (scripts/agent_write_mcp.pl) requires this file directly, so nothing
# here assumes the house is loaded.
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use Encode ();
use File::Basename qw(basename);
use File::Temp ();
use IO::Select;
use IPC::Open3 ();
use JSON::PP ();
use MIME::Base64 qw(decode_base64 encode_base64);
use Symbol qw(gensym);

our $MEDIA_AGENT_MAX_TEXT = 20_000;
our $MEDIA_AGENT_MAX_TRANSCRIBE_BYTES = 80_000_000;
our $MEDIA_AGENT_MAX_HASH_BYTES = 64_000_000;
our $MEDIA_AGENT_FRAME_COUNT = 9;

# An executable on PATH (the Coding agent's own tool lookup survives a minimal
# environment through Platform/Toolchain.pm; this fallback reads PATH as given).
sub media_agent_which {
	my ($name) = @_;
	$name = '' unless defined $name && !ref $name;
	return '' unless length $name;
	for my $dir ( split /:/, ($ENV{'PATH'} // '/usr/local/bin:/usr/bin:/bin') ) {
		next unless length $dir;
		return "$dir/$name" if -f "$dir/$name" && -x "$dir/$name";
	}
	return '';
}

# The extension map: kind, MIME. Magic bytes win where they are decisive.
my %MEDIA_AGENT_EXT = (
	png  => [ 'image',   'image/png' ],
	jpg  => [ 'image',   'image/jpeg' ],
	jpeg => [ 'image',   'image/jpeg' ],
	jpe  => [ 'image',   'image/jpeg' ],
	gif  => [ 'image',   'image/gif' ],
	webp => [ 'image',   'image/webp' ],
	bmp  => [ 'image',   'image/bmp' ],
	tif  => [ 'image',   'image/tiff' ],
	tiff => [ 'image',   'image/tiff' ],
	heic => [ 'image',   'image/heic' ],
	heif => [ 'image',   'image/heif' ],
	svg  => [ 'image',   'image/svg+xml' ],
	ico  => [ 'image',   'image/x-icon' ],
	mp4  => [ 'video',   'video/mp4' ],
	m4v  => [ 'video',   'video/x-m4v' ],
	mov  => [ 'video',   'video/quicktime' ],
	webm => [ 'video',   'video/webm' ],
	mkv  => [ 'video',   'video/x-matroska' ],
	avi  => [ 'video',   'video/x-msvideo' ],
	wmv  => [ 'video',   'video/x-ms-wmv' ],
	flv  => [ 'video',   'video/x-flv' ],
	mpg  => [ 'video',   'video/mpeg' ],
	mpeg => [ 'video',   'video/mpeg' ],
	'3gp' => [ 'video',  'video/3gpp' ],
	ogv  => [ 'video',   'video/ogg' ],
	wav  => [ 'audio',   'audio/wav' ],
	mp3  => [ 'audio',   'audio/mpeg' ],
	ogg  => [ 'audio',   'audio/ogg' ],
	oga  => [ 'audio',   'audio/ogg' ],
	opus => [ 'audio',   'audio/ogg' ],
	flac => [ 'audio',   'audio/flac' ],
	m4a  => [ 'audio',   'audio/mp4' ],
	aac  => [ 'audio',   'audio/aac' ],
	aif  => [ 'audio',   'audio/aiff' ],
	aiff => [ 'audio',   'audio/aiff' ],
	wma  => [ 'audio',   'audio/x-ms-wma' ],
	amr  => [ 'audio',   'audio/amr' ],
	pdf  => [ 'pdf',     'application/pdf' ],
	doc  => [ 'document', 'application/msword' ],
	docx => [ 'document', 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' ],
	odt  => [ 'document', 'application/vnd.oasis.opendocument.text' ],
	rtf  => [ 'document', 'application/rtf' ],
	xls  => [ 'document', 'application/vnd.ms-excel' ],
	xlsx => [ 'document', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' ],
	ods  => [ 'document', 'application/vnd.oasis.opendocument.spreadsheet' ],
	ppt  => [ 'document', 'application/vnd.ms-powerpoint' ],
	pptx => [ 'document', 'application/vnd.openxmlformats-officedocument.presentationml.presentation' ],
	odp  => [ 'document', 'application/vnd.oasis.opendocument.presentation' ],
	epub => [ 'document', 'application/epub+zip' ],
	zip  => [ 'archive',  'application/zip' ],
	tar  => [ 'archive',  'application/x-tar' ],
	gz   => [ 'archive',  'application/gzip' ],
	tgz  => [ 'archive',  'application/gzip' ],
	bz2  => [ 'archive',  'application/x-bzip2' ],
	xz   => [ 'archive',  'application/x-xz' ],
	'7z' => [ 'archive',  'application/x-7z-compressed' ],
	rar  => [ 'archive',  'application/vnd.rar' ],
	txt  => [ 'text',     'text/plain' ],
	log  => [ 'text',     'text/plain' ],
	md   => [ 'text',     'text/markdown' ],
	csv  => [ 'text',     'text/csv' ],
	tsv  => [ 'text',     'text/tab-separated-values' ],
	json => [ 'text',     'application/json' ],
	xml  => [ 'text',     'application/xml' ],
	yaml => [ 'text',     'application/yaml' ],
	yml  => [ 'text',     'application/yaml' ],
	html => [ 'text',     'text/html' ],
	htm  => [ 'text',     'text/html' ],
	css  => [ 'text',     'text/css' ],
	js   => [ 'text',     'text/javascript' ],
	pl   => [ 'text',     'text/x-perl' ],
	pm   => [ 'text',     'text/x-perl' ],
	py   => [ 'text',     'text/x-python' ],
	sh   => [ 'text',     'text/x-shellscript' ],
	rs   => [ 'text',     'text/x-rust' ],
	sql  => [ 'text',     'application/sql' ],
	el   => [ 'text',     'text/plain' ],
);

sub media_agent_kind_for_name {
	my ($name) = @_;
	$name = defined $name ? "$name" : '';
	my ($ext) = $name =~ /\.([A-Za-z0-9]+)\z/;
	return undef unless defined $ext;
	my $row = $MEDIA_AGENT_EXT{lc $ext};
	return undef unless $row;
	return { kind => $row->[0], mime => $row->[1], ext => lc $ext };
}

# Classify a file by magic bytes, then extension, then text/binary sniffing.
sub media_agent_sniff {
	my ($abs) = @_;
	$abs = defined $abs ? "$abs" : '';
	my $head = '';
	if (open(my $fh, '<:raw', $abs)) {
		local $/;
		my $guess = <$fh>;
		$head = defined $guess ? substr($guess, 0, 4096) : '';
		close $fh;
	}
	my $base = basename($abs);
	my $by_name = &media_agent_kind_for_name($base);
	my $h = $head;
	my ($kind, $mime, $ext) = ('binary', 'application/octet-stream', $by_name ? $by_name->{'ext'} : '');
	if ($h =~ /^%PDF-/) { return { kind => 'pdf', mime => 'application/pdf', ext => 'pdf' }; }
	if ($h =~ /^\x89PNG\r\n\x1a\n/) { return { kind => 'image', mime => 'image/png', ext => 'png' }; }
	if ($h =~ /^\xFF\xD8\xFF/) { return { kind => 'image', mime => 'image/jpeg', ext => 'jpg' }; }
	if ($h =~ /^GIF8[79]a/) { return { kind => 'image', mime => 'image/gif', ext => 'gif' }; }
	if (length($h) >= 12 && substr($h, 0, 4) eq 'RIFF' && substr($h, 8, 4) eq 'WEBP') { return { kind => 'image', mime => 'image/webp', ext => 'webp' }; }
	if (length($h) >= 12 && substr($h, 0, 4) eq 'RIFF' && substr($h, 8, 4) eq 'WAVE') { return { kind => 'audio', mime => 'audio/wav', ext => 'wav' }; }
	if (length($h) >= 12 && substr($h, 0, 4) eq 'RIFF' && substr($h, 8, 4) eq 'AVI ') { return { kind => 'video', mime => 'video/x-msvideo', ext => 'avi' }; }
	if ($h =~ /^BM/) { return { kind => 'image', mime => 'image/bmp', ext => 'bmp' }; }
	if ($h =~ /^(?:II\x2A\x00|MM\x00\x2A)/) { return { kind => 'image', mime => 'image/tiff', ext => 'tif' }; }
	if ($h =~ /^fLaC/) { return { kind => 'audio', mime => 'audio/flac', ext => 'flac' }; }
	if ($h =~ /^OggS/) { return { kind => 'audio', mime => 'audio/ogg', ext => 'ogg' }; }
	if ($h =~ /^ID3/ || $h =~ /^\xFF[\xF2\xF3\xFB]/) { return { kind => 'audio', mime => 'audio/mpeg', ext => 'mp3' }; }
	if (length($h) >= 12 && substr($h, 4, 4) eq 'ftyp') {
		my $brand = substr($h, 8, 4);
		return { kind => 'image', mime => 'image/heic', ext => 'heic' } if $brand =~ /^(?:heic|heix|hevc|mif1|msf1)/;
		return { kind => 'audio', mime => 'audio/mp4', ext => 'm4a' } if $brand =~ /^M4A/;
		return { kind => 'video', mime => 'video/quicktime', ext => 'mov' } if $brand =~ /^qt/;
		return { kind => 'video', mime => 'video/mp4', ext => 'mp4' };
	}
	if ($h =~ /^\x1A\x45\xDF\xA3/) {
		return { kind => 'video', mime => 'video/webm', ext => 'webm' } if index($h, 'webm') >= 0;
		return { kind => 'video', mime => 'video/x-matroska', ext => 'mkv' };
	}
	if ($h =~ /^\x1F\x8B/) { return { kind => 'archive', mime => 'application/gzip', ext => 'gz' }; }
	if ($h =~ /^PK\x03\x04/) {
		if ($by_name && ($by_name->{'kind'} eq 'document' || $by_name->{'kind'} eq 'archive')) {
			return { kind => $by_name->{'kind'}, mime => $by_name->{'mime'}, ext => $by_name->{'ext'} };
		}
		return { kind => 'archive', mime => 'application/zip', ext => 'zip' };
	}
	if ($h =~ /^BZh/) { return { kind => 'archive', mime => 'application/x-bzip2', ext => 'bz2' }; }
	if ($h =~ /^\xFD7zXZ\x00/) { return { kind => 'archive', mime => 'application/x-xz', ext => 'xz' }; }
	if ($h =~ /^7z\xBC\xAF\x27\x1C/) { return { kind => 'archive', mime => 'application/x-7z-compressed', ext => '7z' }; }
	if ($h =~ /^Rar!/) { return { kind => 'archive', mime => 'application/vnd.rar', ext => 'rar' }; }
	if ($h =~ /^\x7FELF/) { return { kind => 'binary', mime => 'application/x-executable', ext => $ext }; }
	return { kind => $by_name->{'kind'}, mime => $by_name->{'mime'}, ext => $by_name->{'ext'} } if $by_name;
	if (length($h) && index($h, "\0") < 0) {
		my $printable = ($h =~ tr/\x09\x0A\x0D\x20-\x7E//);
		return { kind => 'text', mime => 'text/plain', ext => '' } if $printable > length($h) * 0.9;
	}
	return { kind => $kind, mime => $mime, ext => $ext };
}

sub media_agent_human_bytes {
	my ($n) = @_;
	$n = defined $n ? $n + 0 : 0;
	return "$n B" if $n < 1024;
	return sprintf('%.1f KB', $n / 1024) if $n < 1024 * 1024;
	return sprintf('%.1f MB', $n / 1024 / 1024) if $n < 1024 * 1024 * 1024;
	return sprintf('%.1f GB', $n / 1024 / 1024 / 1024);
}

# Run a local tool with no shell, bounded by a timeout. Returns
# { status, out (raw bytes), err (raw bytes), timed_out }.
sub media_agent_run {
	my ($argv, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$argv = [] unless ref $argv eq 'ARRAY';
	my $timeout = (defined $opt->{'timeout'} && !ref $opt->{'timeout'} && $opt->{'timeout'} > 0)
		? $opt->{'timeout'} + 0 : 30;
	return { status => -1, out => '', err => 'no command to run', timed_out => 0 } unless @$argv;
	my ($in, $out, $errh);
	my $errh_sym = gensym();
	my $pid = eval { IPC::Open3::open3($in, $out, $errh_sym, @$argv) };
	if (!$pid) {
		return { status => -1, out => '', err => 'could not start ' . $argv->[0] . ': ' . ($@ || $! || 'unknown error'), timed_out => 0 };
	}
	binmode($in);
	binmode($out);
	binmode($errh_sym);
	local $SIG{'PIPE'} = 'IGNORE';
	if (defined $opt->{'stdin'} && length $opt->{'stdin'}) {
		my $data = $opt->{'stdin'};
		my $off = 0;
		while ($off < length $data) {
			my $n = syswrite($in, $data, 65536, $off);
			last unless defined $n && $n > 0;
			$off += $n;
		}
	}
	close($in);
	my $sel = IO::Select->new($out, $errh_sym);
	my ($o, $e) = ('', '');
	my $deadline = time() + $timeout;
	my $timed_out = 0;
	my $out_fd = fileno($out);
	my $cap = 16_000_000;
	while ($sel->count) {
		my $left = $deadline - time();
		if ($left <= 0) { $timed_out = 1; last; }
		my $wait = $left > 2 ? 2 : $left;
		for my $fh ( $sel->can_read($wait) ) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) {
				$o .= $chunk if length($o) < $cap;
			}
			else {
				$e .= $chunk if length($e) < $cap;
			}
		}
	}
	if ($timed_out) {
		kill 'TERM', $pid;
		for (1 .. 20) {
			my $r = waitpid($pid, 1);
			last if $r == $pid || $r == -1;
			select(undef, undef, undef, 0.05);
		}
		kill 'KILL', $pid;
		waitpid($pid, 0);
		eval { close $out; close $errh_sym; };
		return { status => -1, out => $o, err => $e, timed_out => 1 };
	}
	waitpid($pid, 0);
	my $status = $? >> 8;
	eval { close $out; close $errh_sym; };
	return { status => $status, out => $o, err => $e, timed_out => 0 };
}

sub media_agent_decode_text {
	my ($raw) = @_;
	$raw = '' unless defined $raw;
	my $text = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
	$text = Encode::decode('UTF-8', $raw) unless defined $text;
	return defined $text ? $text : $raw;
}

# ImageMagick identify: (width, height, format) or empty list.
sub media_agent_identify {
	my ($path) = @_;
	return () unless defined $path && length $path && -s $path;
	my $id = &media_agent_which('magick') || &media_agent_which('identify');
	return () unless length $id;
	my @argv = ($id);
	push @argv, 'identify' if basename($id) eq 'magick';
	push @argv, '-format', '%w %h %m', $path;
	my $r = &media_agent_run(\@argv, { timeout => 15 });
	return () unless !$r->{'timed_out'} && $r->{'status'} == 0;
	my $out = &media_agent_decode_text($r->{'out'});
	return () unless $out =~ /^\s*(\d+)\s+(\d+)\s+(\S+)/;
	return ($1 + 0, $2 + 0, uc $3);
}

# PNG/GIF/JPEG header fallback when ImageMagick is absent.
sub media_agent_image_dims_raw {
	my ($abs) = @_;
	my $head = '';
	open(my $fh, '<:raw', $abs) or return ();
	local $/;
	$head = <$fh> // '';
	close $fh;
	if ($head =~ /^\x89PNG\r\n\x1a\n/ && length($head) >= 24) {
		my ($w, $h) = unpack('NN', substr($head, 16, 8));
		return ($w, $h, 'PNG');
	}
	if ($head =~ /^GIF8[79]a/ && length($head) >= 10) {
		my ($w, $h) = unpack('vv', substr($head, 6, 4));
		return ($w, $h, 'GIF');
	}
	if ($head =~ /^\xFF\xD8/) {
		my $i = 2;
		while ($i + 9 < length($head)) {
			my $m = substr($head, $i, 2);
			last unless $m eq "\xFF";
			my $marker = ord(substr($head, $i + 1, 1));
			last if $marker == 0xD9 || $marker == 0xDA;
			my $len = unpack('n', substr($head, $i + 2, 2));
			$len = 2 if $len < 2;
			if (($marker >= 0xC0 && $marker <= 0xC3) || ($marker >= 0xC5 && $marker <= 0xC7)
				|| ($marker >= 0xC9 && $marker <= 0xCB) || ($marker >= 0xCD && $marker <= 0xCF)) {
				my $h = unpack('n', substr($head, $i + 5, 2));
				my $w = unpack('n', substr($head, $i + 7, 2));
				return ($w, $h, 'JPEG') if $w > 0 && $h > 0;
			}
			$i += 2 + $len;
		}
	}
	return ();
}

sub media_agent_ffprobe {
	my ($abs) = @_;
	my $fp = &media_agent_which('ffprobe');
	return undef unless length $fp;
	my $r = &media_agent_run(
		[ $fp, '-v', 'error', '-print_format', 'json', '-show_format', '-show_streams', '--', $abs ],
		{ timeout => 20 });
	return undef unless !$r->{'timed_out'} && $r->{'status'} == 0;
	my $data = eval { JSON::PP->new->utf8->decode($r->{'out'}) };
	return ref $data eq 'HASH' ? $data : undef;
}

sub media_agent_probe {
	my ($abs) = @_;
	$abs = defined $abs ? "$abs" : '';
	return { ok => 0, error => 'no such file' } unless length $abs && -f $abs;
	my @st = stat($abs);
	return { ok => 0, error => 'stat failed' } unless @st;
	my $bytes = $st[7] + 0;
	my $sniff = &media_agent_sniff($abs);
	my %out = (
		ok => 1, path => $abs, name => basename($abs),
		kind => $sniff->{'kind'}, mime => $sniff->{'mime'}, ext => $sniff->{'ext'},
		bytes => $bytes,
	);
	if ($bytes <= $MEDIA_AGENT_MAX_HASH_BYTES) {
		my $sha = eval { Digest::SHA->new(256)->addfile($abs, 'b')->hexdigest };
		$out{'sha256'} = $sha if defined $sha && length $sha;
	}
	else {
		$out{'sha256_note'} = 'sha256 skipped (file larger than ' . &media_agent_human_bytes($MEDIA_AGENT_MAX_HASH_BYTES) . ')';
	}
	if ($sniff->{'kind'} eq 'image') {
		my ($w, $h, $fmt) = &media_agent_identify($abs);
		($w, $h, $fmt) = &media_agent_image_dims_raw($abs) unless defined $w && $w;
		$out{'width'} = $w if defined $w;
		$out{'height'} = $h if defined $h;
		$out{'format'} = $fmt if defined $fmt;
	}
	elsif ($sniff->{'kind'} eq 'audio' || $sniff->{'kind'} eq 'video') {
		my $fp = &media_agent_ffprobe($abs);
		if (ref $fp eq 'HASH') {
			my $fmt = ref $fp->{'format'} eq 'HASH' ? $fp->{'format'} : {};
			my $fname = defined $fmt->{'format_long_name'} ? $fmt->{'format_long_name'} : $fmt->{'format_name'};
			$out{'format_name'} = $fname if defined $fname && length $fname;
			$out{'duration'} = 0 + $fmt->{'duration'} if defined $fmt->{'duration'} && $fmt->{'duration'} =~ /^\d+(?:\.\d+)?$/;
			$out{'bit_rate'} = 0 + $fmt->{'bit_rate'} if defined $fmt->{'bit_rate'} && $fmt->{'bit_rate'} =~ /^\d+$/;
			my @streams;
			for my $s ( @{ ref $fp->{'streams'} eq 'ARRAY' ? $fp->{'streams'} : [] } ) {
				next unless ref $s eq 'HASH';
				my %row = ( type => $s->{'codec_type'} // '?', codec => $s->{'codec_name'} // '?' );
				$row{'width'} = 0 + $s->{'width'} if defined $s->{'width'} && $s->{'width'} =~ /^\d+$/;
				$row{'height'} = 0 + $s->{'height'} if defined $s->{'height'} && $s->{'height'} =~ /^\d+$/;
				$row{'sample_rate'} = 0 + $s->{'sample_rate'} if defined $s->{'sample_rate'} && $s->{'sample_rate'} =~ /^\d+$/;
				$row{'channels'} = 0 + $s->{'channels'} if defined $s->{'channels'} && $s->{'channels'} =~ /^\d+$/;
				$row{'duration'} = 0 + $s->{'duration'} if defined $s->{'duration'} && $s->{'duration'} =~ /^\d+(?:\.\d+)?$/;
				push @streams, \%row;
			}
			$out{'streams'} = \@streams if @streams;
			my ($v) = grep { ($_->{'type'} // '') eq 'video' } @streams;
			if ($v) {
				$out{'width'} = $v->{'width'} if defined $v->{'width'};
				$out{'height'} = $v->{'height'} if defined $v->{'height'};
			}
		}
		else {
			$out{'ffprobe'} = 'ffprobe is not installed or did not answer';
		}
	}
	elsif ($sniff->{'kind'} eq 'pdf') {
		if (open(my $fh, '<:raw', $abs)) {
			local $/;
			my $raw = <$fh>;
			close $fh;
			$raw = '' unless defined $raw;
			my $pages = () = $raw =~ m{/Type\s*/Page\b}g;
			$out{'pages_estimate'} = $pages if $pages > 0;
			$out{'version'} = "$1" if $raw =~ /^%PDF-(\d\.\d)/;
		}
	}
	return \%out;
}

# Format probe metadata as stable text lines.
sub media_agent_probe_lines {
	my ($p) = @_;
	$p = {} unless ref $p eq 'HASH';
	my @lines;
	push @lines, 'file: ' . ($p->{'name'} // $p->{'path'} // '?');
	push @lines, 'type: ' . ($p->{'kind'} // '?') . ' (' . ($p->{'mime'} // 'application/octet-stream') . ')';
	push @lines, 'size: ' . &media_agent_human_bytes($p->{'bytes'}) . ' (' . ($p->{'bytes'} // 0) . ' bytes)';
	push @lines, 'sha256: ' . $p->{'sha256'} if defined $p->{'sha256'};
	push @lines, 'note: ' . $p->{'sha256_note'} if defined $p->{'sha256_note'};
	if (defined $p->{'width'} && defined $p->{'height'}) {
		push @lines, 'dimensions: ' . $p->{'width'} . 'x' . $p->{'height'}
			. (defined $p->{'format'} ? ' (' . $p->{'format'} . ')' : '');
	}
	if (defined $p->{'duration'}) {
		my $d = $p->{'duration'};
		my $m = int($d / 60);
		my $s = $d - $m * 60;
		push @lines, 'duration: ' . $m . 'm ' . sprintf('%.1f', $s) . 's';
	}
	push @lines, 'format: ' . $p->{'format_name'} if defined $p->{'format_name'};
	push @lines, 'bitrate: ' . int($p->{'bit_rate'} / 1000) . ' kbps' if defined $p->{'bit_rate'} && $p->{'bit_rate'};
	if (ref $p->{'streams'} eq 'ARRAY' && @{ $p->{'streams'} }) {
		for my $s ( @{ $p->{'streams'} } ) {
			my @bits = ( $s->{'type'} // '?', $s->{'codec'} // '?' );
			push @bits, $s->{'width'} . 'x' . $s->{'height'} if defined $s->{'width'} && defined $s->{'height'};
			push @bits, $s->{'sample_rate'} . ' Hz' if defined $s->{'sample_rate'};
			push @bits, $s->{'channels'} . ' ch' if defined $s->{'channels'};
			push @lines, 'stream: ' . join(', ', @bits);
		}
	}
	push @lines, 'pages: ~' . $p->{'pages_estimate'} if defined $p->{'pages_estimate'};
	push @lines, 'pdf version: ' . $p->{'version'} if defined $p->{'version'};
	push @lines, 'note: ' . $p->{'ffprobe'} if defined $p->{'ffprobe'};
	return @lines;
}

# Shrink an image to a small WebP the model can read (max 1024x1024, quality 82,
# metadata stripped). Falls back to the original bytes only for an already
# small WebP/PNG/JPEG when ImageMagick is not installed. Returns
# { ok, mime, data (base64), bytes, width, height, src_mime, src_width,
#   src_height, src_bytes } or { ok => 0, error }.
sub media_agent_image_grab {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return { ok => 0, error => 'no image file to shrink' } unless defined $abs && -s $abs;
	my $sniff = &media_agent_sniff($abs);
	return { ok => 0, error => 'not an image file' } unless ($sniff->{'kind'} // '') eq 'image';
	my ($sw, $sh) = &media_agent_identify($abs);
	($sw, $sh) = &media_agent_image_dims_raw($abs) unless defined $sw && $sw;
	my $src_bytes = -s $abs;
	my $magick = &media_agent_which('magick');
	my $conv = length($magick) ? $magick : &media_agent_which('convert');
	my $max_side = (defined $opt->{'max_side'} && !ref $opt->{'max_side'} && $opt->{'max_side'} =~ /^\d+$/)
		? $opt->{'max_side'} + 0 : 1024;
	$max_side = 256 if $max_side < 256;
	$max_side = 2048 if $max_side > 2048;
	if (length $conv) {
		my $tmpdir = File::Temp->newdir(CLEANUP => 1);
		my $dir = "$tmpdir";
		my $webp = "$dir/media.webp";
		my $try = sub {
			my ($side, $q) = @_;
			my @argv = ($conv);
			push @argv, 'convert' if basename($conv) eq 'magick';
			push @argv, $abs, '-auto-orient', '-strip', '-resize', $side . 'x' . $side . '>', '-quality', $q, $webp;
			my $r = &media_agent_run(\@argv, { timeout => 25 });
			return -s $webp ? 1 : 0;
		};
		my $made = $try->($max_side, 82);
		if ($made && -s $webp > 300_000) {
			unlink $webp;
			$made = $try->(768, 70);
		}
		if ($made) {
			my $raw = '';
			if (open(my $fh, '<:raw', $webp)) {
				local $/;
				$raw = <$fh> // '';
				close $fh;
			}
			if (length $raw) {
				my ($w, $h, $fmt) = &media_agent_identify($webp);
				return {
					ok => 1, mime => 'image/webp', data => encode_base64($raw, ''), bytes => length($raw),
					width => (defined $w ? $w : ($sw // 0)), height => (defined $h ? $h : ($sh // 0)),
					src_mime => $sniff->{'mime'}, src_width => ($sw // 0), src_height => ($sh // 0),
					src_bytes => $src_bytes, tool => 'imagemagick',
				};
			}
		}
	}
	# No ImageMagick: a small original WebP/PNG/JPEG can still be returned as is.
	if (($sniff->{'mime'} eq 'image/webp' || $sniff->{'mime'} eq 'image/png' || $sniff->{'mime'} eq 'image/jpeg')
		&& $src_bytes <= 400_000) {
		my $raw = '';
		if (open(my $fh, '<:raw', $abs)) {
			local $/;
			$raw = <$fh> // '';
			close $fh;
		}
		if (length $raw) {
			return {
				ok => 1, mime => $sniff->{'mime'}, data => encode_base64($raw, ''), bytes => length($raw),
				width => ($sw // 0), height => ($sh // 0),
				src_mime => $sniff->{'mime'}, src_width => ($sw // 0), src_height => ($sh // 0),
				src_bytes => $src_bytes, tool => 'original',
			};
		}
	}
	return { ok => 0, error => 'ImageMagick convert is not installed and the image is too large to return as is' };
}

# OCR a prepared image grab with local tesseract. '' when tesseract is missing
# or reads nothing.
sub media_agent_image_ocr {
	my ($grab, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return '' unless ref $grab eq 'HASH' && $grab->{'ok'};
	my $tess = &media_agent_which('tesseract');
	return '' unless length $tess;
	my $td = File::Temp->newdir(CLEANUP => 1);
	my $ext = 'webp';
	if (($grab->{'mime'} // '') =~ m{^image/(webp|png|jpeg)}) { $ext = $1 eq 'jpeg' ? 'jpg' : $1; }
	my $f = "$td/image.$ext";
	open(my $fh, '>:raw', $f) or return '';
	print {$fh} decode_base64($grab->{'data'} // '');
	close $fh;
	my $r = &media_agent_run([ $tess, $f, 'stdout' ], { timeout => 30 });
	my $text = &media_agent_decode_text($r->{'out'} // '');
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	my $cap = (defined $opt->{'ocr_cap'} && $opt->{'ocr_cap'} > 0) ? $opt->{'ocr_cap'} : 1800;
	return length($text) > $cap ? substr($text, 0, $cap) : $text;
}

# Whether the house function is callable from this process.
sub media_agent_house_callable {
	my ($name) = @_;
	return 0 unless defined $name && $name =~ /^[A-Za-z_][A-Za-z0-9_]*\z/;
	return 1 if defined &subs::provides && eval { subs::provides($name) };
	no strict 'refs';
	return defined &{"subs::$name"} ? 1 : 0;
}

# Describe a prepared image grab in words through the house's Vision role
# (visual_assistant), with local tesseract OCR as the fallback and exact-text
# supplement. Never dies.
sub media_agent_image_describe {
	my ($grab, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return 'image capture failed: ' . ($grab->{'error'} // 'unknown error')
		unless ref $grab eq 'HASH' && $grab->{'ok'};
	my $question = (defined $opt->{'question'} && !ref $opt->{'question'}) ? "$opt->{'question'}" : '';
	$question =~ s/^\s+|\s+$//g;
	my $default_q = 'Describe this image for a software engineer. Name what it shows, any visible error message, dialog or text, and the key visible details. Be concise and factual; transcribe text exactly and do not guess text you cannot read.';
	if (($opt->{'context'} // '') eq 'video_frames') {
		$default_q = 'This is a contact sheet of frames sampled evenly from a video. Describe what the video shows across the frames, in order, naming any visible text, errors, people, objects, scenes or motion. Be concise and factual and do not guess text you cannot read.';
	}
	$question = $default_q unless length $question;
	my ($vision, $verr) = ('', '');
	if (&media_agent_house_callable('ai_chat_role')) {
		eval {
			my $thinking = &media_agent_house_callable('ai_role_thinking_effective')
				? &subs::ai_role_thinking_effective('visual_assistant') : undef;
			my ($text, $err) = &subs::ai_chat_role(
				'visual_assistant',
				[ { role => 'system', content => 'You look at images and report exactly what is visible. Be concise and factual. Transcribe error text exactly; do not guess text you cannot read.' },
				  { role => 'user', content => $question,
				    images => [ { data => $grab->{'data'}, mime => ($grab->{'mime'} || 'image/webp') } ] } ],
				$thinking
			);
			$vision = defined $text ? "$text" : '';
			$verr = defined $err ? "$err" : '';
			1;
		} or do { $verr = "$@" unless length $verr; };
	}
	else {
		$verr = 'the house model is not loaded';
	}
	my $want_ocr = exists $opt->{'ocr'} ? ($opt->{'ocr'} ? 1 : 0) : 1;
	my $ocr = '';
	my $ocr_ran = 0;
	if ($want_ocr) {
		$ocr_ran = 1 if length &media_agent_which('tesseract');
		$ocr = &media_agent_image_ocr($grab, $opt);
	}
	my @out;
	my $dim = ($grab->{'width'} && $grab->{'height'}) ? " ($grab->{'width'}x$grab->{'height'})" : '';
	push @out, "Image$dim:";
	if (length $vision) { push @out, $vision; }
	elsif (length $verr) { push @out, "Vision model unavailable: $verr"; }
	else { push @out, 'Vision model returned nothing.'; }
	push @out, "OCR text: $ocr" if length $ocr;
	push @out, '(no OCR tool installed)' if !$ocr_ran;
	my $text = join "\n", @out;
	$text = substr($text, 0, 6000) . "\n... [trimmed]" if length($text) > 6000;
	return $text;
}

# Extract a 16 kHz mono 16-bit PCM WAV from any audio/video file ffmpeg reads.
sub media_agent_audio_wav {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $ff = &media_agent_which('ffmpeg');
	return (undef, 'ffmpeg is not installed') unless length $ff;
	my @argv = ($ff, '-nostdin', '-y', '-loglevel', 'error', '-i', $abs);
	my $max_seconds = (defined $opt->{'max_seconds'} && !ref $opt->{'max_seconds'} && $opt->{'max_seconds'} =~ /^\d+$/)
		? $opt->{'max_seconds'} + 0 : 0;
	push @argv, '-t', $max_seconds if $max_seconds > 0;
	push @argv, '-vn', '-f', 'wav', '-ar', '16000', '-ac', '1', '-acodec', 'pcm_s16le', '-';
	my $r = &media_agent_run(\@argv, { timeout => 120 });
	my $why = $r->{'timed_out'} ? 'ffmpeg timed out converting the audio'
		: 'ffmpeg could not extract audio: ' . substr(&media_agent_decode_text($r->{'err'} // ''), 0, 300);
	return (undef, $why) unless !$r->{'timed_out'} && $r->{'status'} == 0 && length($r->{'out'} // '');
	return ($r->{'out'}, undef) if length($r->{'out'}) <= $MEDIA_AGENT_MAX_TRANSCRIBE_BYTES;
	return (substr($r->{'out'}, 0, $MEDIA_AGENT_MAX_TRANSCRIBE_BYTES),
		'audio truncated to ' . &media_agent_human_bytes($MEDIA_AGENT_MAX_TRANSCRIBE_BYTES));
}

# Transcribe audio (or a video's audio track) with the house's local engines
# (whisper.cpp first, tinyasr as the second local recogniser). Returns
# { ok, text, engine, note, error }. Never dies.
sub media_agent_transcribe {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return { ok => 0, text => '', error => 'no such file' } unless defined $abs && -f $abs;
	my $lang = (defined $opt->{'language'} && !ref $opt->{'language'} && $opt->{'language'} =~ /^[a-z]{2,3}$/)
		? "$opt->{'language'}" : 'en';
	my ($wav, $wav_note) = &media_agent_audio_wav($abs, $opt);
	return { ok => 0, text => '', error => $wav_note } unless defined $wav && length $wav;
	my ($text, $engine, @notes) = ('', '', ());
	push @notes, $wav_note if defined $wav_note && length $wav_note;
	my $have_whisper = &media_agent_house_callable('whisper_local_transcribe');
	my $have_tiny = &media_agent_house_callable('tinyasr_local_transcribe');
	if ($have_whisper) {
		my $t = eval { &subs::whisper_local_transcribe($wav, $lang) } // '';
		if (length $t) { $text = "$t"; $engine = 'whisper'; }
	}
	if (!length $text && $have_tiny) {
		my $t = eval { &subs::tinyasr_local_transcribe($wav, $lang) } // '';
		if (length $t) { $text = "$t"; $engine = 'tinyasr'; }
	}
	if (!length $text) {
		my $why = !$have_whisper && !$have_tiny
			? 'the house transcription engines are not loaded'
			: 'no installed local speech model answered (whisper.cpp / tinyasr)';
		return { ok => 0, text => '', engine => '', notes => \@notes, error => $why };
	}
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	my $cap = (defined $opt->{'transcript_cap'} && $opt->{'transcript_cap'} > 0) ? $opt->{'transcript_cap'} : 12_000;
	$text = substr($text, 0, $cap) . ' ... [trimmed]' if length($text) > $cap;
	return { ok => 1, text => $text, engine => $engine, notes => \@notes };
}

# Extract up to N frames spread across a video and tile them into one small
# WebP contact sheet (same grab shape as media_agent_image_grab, plus frames,
# duration, src_width, src_height). Never dies.
sub media_agent_video_frames {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return { ok => 0, error => 'no video file' } unless defined $abs && -s $abs;
	my $ff = &media_agent_which('ffmpeg');
	return { ok => 0, error => 'ffmpeg is not installed' } unless length $ff;
	my $probe = &media_agent_probe($abs);
	my $duration = (ref $probe eq 'HASH' && defined $probe->{'duration'} && $probe->{'duration'} > 0)
		? $probe->{'duration'} + 0 : 0;
	my $want = (defined $opt->{'frames'} && !ref $opt->{'frames'} && $opt->{'frames'} =~ /^\d+$/)
		? $opt->{'frames'} + 0 : $MEDIA_AGENT_FRAME_COUNT;
	$want = 1 if $want < 1;
	$want = 16 if $want > 16;
	my $count = $want;
	if ($duration > 0 && $duration < $want * 0.5) {
		$count = int($duration * 2) + 1;
		$count = 1 if $count < 1;
		$count = $want if $count > $want;
	}
	my @times;
	if ($duration > 0 && $count > 1) {
		for my $i (0 .. $count - 1) {
			push @times, $duration * $i / ($count - 1);
		}
	}
	else {
		@times = (0);
	}
	my $tmpdir = File::Temp->newdir(CLEANUP => 1);
	my $dir = "$tmpdir";
	my @frames;
	my $idx = 0;
	my ($sw, $sh) = (0, 0);
	for my $t (@times) {
		my $png = sprintf('%s/f%02d.png', $dir, $idx);
		my @argv = ($ff, '-nostdin', '-y', '-loglevel', 'error');
		push @argv, ('-ss', sprintf('%.3f', $t)) if $t > 0;
		push @argv, ('-i', $abs, '-frames:v', '1', '-vf', 'scale=640:-1', $png);
		my $r = &media_agent_run(\@argv, { timeout => 25 });
		if (-s $png) {
			push @frames, $png;
			if (!$sw) {
				my ($w, $h) = &media_agent_identify($png);
				($sw, $sh) = ($w, $h) if defined $w && $w;
			}
		}
		$idx++;
	}
	return { ok => 0, error => 'ffmpeg produced no frames from the video' } unless @frames;
	my $sheet = "$dir/sheet.webp";
	my $magick = &media_agent_which('magick');
	my $montage = &media_agent_which('montage');
	my $made = 0;
	my $cols = @frames <= 1 ? 1 : @frames <= 4 ? 2 : 3;
	if (length $magick) {
		my $r = &media_agent_run([ $magick, 'montage', @frames, '-tile', $cols . 'x', '-geometry', '+3+3', '-strip', '-quality', '82', $sheet ], { timeout => 30 });
		$made = -s $sheet ? 1 : 0;
	}
	elsif (length $montage) {
		my $r = &media_agent_run([ $montage, @frames, '-tile', $cols . 'x', '-geometry', '+3+3', '-quality', '82', $sheet ], { timeout => 30 });
		$made = -s $sheet ? 1 : 0;
	}
	if (!$made) {
		# Fallback: shrink the first extracted frame as the picture.
		my $g = &media_agent_image_grab($frames[0]);
		if (ref $g eq 'HASH' && $g->{'ok'}) {
			$g->{'frames'} = [ map { sprintf('%.2f', $_) } @times[0 .. (@frames - 1)] ];
			$g->{'duration'} = $duration if $duration > 0;
			$g->{'src_mime'} = $probe->{'mime'} if ref $probe eq 'HASH';
			$g->{'src_width'} = $probe->{'width'} if ref $probe eq 'HASH' && $probe->{'width'};
			$g->{'src_height'} = $probe->{'height'} if ref $probe eq 'HASH' && $probe->{'height'};
			$g->{'src_bytes'} = -s $abs;
			$g->{'tool'} = 'ffmpeg+imagemagick(first frame)';
			return $g;
		}
		return { ok => 0, error => 'could not build a contact sheet (ImageMagick is not installed)' };
	}
	my $raw = '';
	if (open(my $fh, '<:raw', $sheet)) {
		local $/;
		$raw = <$fh> // '';
		close $fh;
	}
	return { ok => 0, error => 'the video contact sheet was unreadable' } unless length $raw;
	my ($w, $h) = &media_agent_identify($sheet);
	return {
		ok => 1, mime => 'image/webp', data => encode_base64($raw, ''), bytes => length($raw),
		width => (defined $w ? $w : 0), height => (defined $h ? $h : 0),
		frames => [ map { sprintf('%.2f', $_) } @times[0 .. (@frames - 1)] ],
		duration => ($duration > 0 ? $duration : undef),
		src_mime => (ref $probe eq 'HASH' ? $probe->{'mime'} : undef),
		src_width => ($sw > 0 ? $sw : (ref $probe eq 'HASH' ? ($probe->{'width'} // 0) : 0)),
		src_height => ($sh > 0 ? $sh : (ref $probe eq 'HASH' ? ($probe->{'height'} // 0) : 0)),
		src_bytes => -s $abs,
		tool => 'ffmpeg+imagemagick',
	};
}

sub media_agent_clean_space {
	my ($text) = @_;
	$text = '' unless defined $text;
	$text =~ s/\r\n/\n/g;
	$text =~ s/\r/\n/g;
	$text =~ s/[ \t]+\n/\n/g;
	$text =~ s/\n{3,}/\n\n/g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

sub media_agent_xml_text {
	my ($xml) = @_;
	$xml = '' unless defined $xml;
	$xml =~ s/<w:p\b[^>]*>/\n/gi;
	$xml =~ s/<\/w:p>/\n/gi;
	$xml =~ s/<w:tab\b[^>]*\/>/ /gi;
	$xml =~ s/<w:br\b[^>]*\/>/\n/gi;
	$xml =~ s/<(?:text:p|text:h|a:p)\b[^>]*>/\n/gi;
	$xml =~ s/<\/(?:text:p|text:h|a:p)>/\n/gi;
	$xml =~ s/<text:tab\b[^>]*\/>/ /gi;
	$xml =~ s/<text:line-break\b[^>]*\/>/\n/gi;
	$xml =~ s/<a:br\b[^>]*\/>/\n/gi;
	$xml =~ s/<[^>]+>//g;
	$xml =~ s/&lt;/</g; $xml =~ s/&gt;/>/g;
	$xml =~ s/&quot;/"/g; $xml =~ s/&apos;/'/g;
	$xml =~ s/&amp;/&/g;
	$xml =~ s/&#x([0-9A-Fa-f]+);/chr(hex($1))/ge;
	$xml =~ s/&#(\d+);/chr($1)/ge;
	$xml =~ s/&nbsp;/ /g;
	return &media_agent_clean_space(&media_agent_decode_text($xml));
}

sub media_agent_pdf_text_internal {
	my ($bytes) = @_;
	$bytes = '' unless defined $bytes;
	my @streams;
	while ($bytes =~ m{stream\r?\n(.*?)\r?\n?endstream}sg) {
		push @streams, $1;
	}
	my $zlib = eval { require Compress::Zlib; 1 } ? 1 : 0;
	my @pieces;
	for my $raw (@streams) {
		next unless length $raw;
		my $data = $raw;
		if ($zlib && length($data) >= 2 && substr($data, 0, 1) eq "\x78") {
			my $u = eval { Compress::Zlib::uncompress($data) };
			$data = $u if defined $u && length $u;
		}
		next unless $data =~ /\b(?:BT|Tj|TJ)\b/;
		while ($data =~ /\(((?:\\.|[^\\()])*)\)\s*(?:Tj|'|")/sg) {
			my $s = $1;
			$s =~ s/\\([nrtbf])/$1 eq 'n' ? "\n" : $1 eq 'r' ? "\r" : $1 eq 't' ? "\t" : $1 eq 'b' ? "\b" : "\f"/ge;
			$s =~ s/\\([()\\])/$1/g;
			$s =~ s/\\([0-7]{1,3})/chr(oct($1) & 0xFF)/ge;
			push @pieces, $s;
		}
		while ($data =~ /\[(.*?)\]\s*TJ/sg) {
			my $arr = $1;
			my $line = '';
			while ($arr =~ /\(((?:\\.|[^\\()])*)\)/sg) {
				my $s = $1;
				$s =~ s/\\([()\\])/$1/g;
				$s =~ s/\\([0-7]{1,3})/chr(oct($1) & 0xFF)/ge;
				$line .= $s;
			}
			push @pieces, $line if length $line;
		}
	}
	return &media_agent_clean_space(&media_agent_decode_text(join("\n", @pieces)));
}

sub media_agent_office_text {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $ext = '';
	($ext) = lc(basename($abs)) =~ /\.([A-Za-z0-9]+)\z/;
	my $unzip = &media_agent_which('unzip');
	if (length $unzip) {
		my @names;
		if ($ext eq 'docx') { @names = ('word/document.xml'); }
		elsif ($ext eq 'odt' || $ext eq 'ods' || $ext eq 'odp') { @names = ('content.xml'); }
		elsif ($ext eq 'xlsx') { @names = ('xl/sharedStrings.xml'); }
		elsif ($ext eq 'pptx') {
			my $l = &media_agent_run([ $unzip, '-Z1', $abs ], { timeout => 15 });
			@names = sort grep { m{^ppt/slides/slide\d+\.xml\z} } split /\n/, &media_agent_decode_text($l->{'out'} // '');
		}
		if (@names) {
			my @out;
			for my $n (@names) {
				my $r = &media_agent_run([ $unzip, '-p', $abs, $n ], { timeout => 20 });
				next unless $r->{'status'} == 0 && length($r->{'out'} // '');
				my $t = &media_agent_xml_text($r->{'out'});
				push @out, $t if length $t;
			}
			return (join("\n\n", @out), 'unzip') if @out;
		}
	}
	my $ok = eval { require IO::Uncompress::Unzip; 1 };
	return (undef, 'no zip reader (unzip or IO::Uncompress::Unzip) is available') unless $ok;
	my $z = eval { IO::Uncompress::Unzip->new($abs) };
	return (undef, 'cannot open archive: ' . ($@ || 'unknown error')) unless $z;
	my @out;
	my $status = 1;
	while ($status > 0) {
		$status = $z->nextStream();
		last if $status <= 0;
		my $h = $z->getHeaderInfo() || {};
		my $name = $h->{'Name'} // '';
		my $want = 0;
		if ($ext eq 'docx') { $want = 1 if $name =~ m{^word/(?:document|header\d*|footer\d*|footnotes|endnotes)\.xml\z}; }
		elsif ($ext eq 'xlsx') { $want = 1 if $name =~ m{^xl/(?:sharedStrings|sheet\d*|comments\d*)\.xml\z}; }
		elsif ($ext eq 'pptx') { $want = 1 if $name =~ m{^ppt/(?:slides/slide\d+|notesSlides/notesSlide\d+)\.xml\z}; }
		elsif ($ext eq 'odt' || $ext eq 'ods' || $ext eq 'odp') { $want = 1 if $name eq 'content.xml'; }
		next unless $want;
		my $buf = '';
		while (1) {
			my $chunk = '';
			my $n = $z->read($chunk);
			last unless defined $n && $n > 0;
			$buf .= $chunk;
			last if length $buf > 2_000_000;
		}
		my $t = &media_agent_xml_text($buf);
		push @out, $t if length $t;
	}
	$z->close;
	return (join("\n\n", @out), 'io-uncompress-unzip') if @out;
	return (undef, 'no readable document text was found in the archive');
}

sub media_agent_archive_list {
	my ($abs) = @_;
	my $unzip = &media_agent_which('unzip');
	if (length $unzip) {
		my $r = &media_agent_run([ $unzip, '-l', $abs ], { timeout => 15 });
		return (&media_agent_decode_text($r->{'out'} // ''), 'unzip') if $r->{'status'} == 0 && length($r->{'out'} // '');
	}
	my $tar = &media_agent_which('tar');
	if (length $tar) {
		my $r = &media_agent_run([ $tar, '-tf', $abs ], { timeout => 15 });
		return (&media_agent_decode_text($r->{'out'} // ''), 'tar') if $r->{'status'} == 0 && length($r->{'out'} // '');
	}
	return (undef, 'no archive listing tool (unzip or tar) is installed');
}

# Extract readable text from a PDF, office document, HTML/XML/RTF or text
# file. Returns ($text, $method, $note) where $text is undef when nothing could
# be extracted.
sub media_agent_doc_text {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $probe = &media_agent_probe($abs);
	my $kind = ref $probe eq 'HASH' ? ($probe->{'kind'} // '') : '';
	my $ext = '';
	($ext) = lc(basename($abs)) =~ /\.([A-Za-z0-9]+)\z/;
	my $max = (defined $opt->{'max_text'} && !ref $opt->{'max_text'} && $opt->{'max_text'} =~ /^\d+$/)
		? $opt->{'max_text'} + 0 : $MEDIA_AGENT_MAX_TEXT;
	my $clip = sub {
		my ($t) = @_;
		$t = &media_agent_clean_space($t);
		return length($t) > $max ? substr($t, 0, $max) . "\n... [trimmed at $max chars]" : $t;
	};
	if ($kind eq 'pdf') {
		for my $tool (
			[ 'pdftotext', [ 'pdftotext', '-layout', $abs, '-' ] ],
			[ 'mutool', [ 'mutool', 'draw', '-F', 'txt', '-o', '-', $abs ] ],
			[ 'gs', [ 'gs', '-q', '-dNOPAUSE', '-dBATCH', '-sDEVICE=txtwrite', '-sOutputFile=-', $abs ] ],
		) {
			my $bin = &media_agent_which($tool->[0]);
			next unless length $bin;
			my @argv = @{ $tool->[1] };
			$argv[0] = $bin;
			my $r = &media_agent_run(\@argv, { timeout => 40 });
			next unless !$r->{'timed_out'} && $r->{'status'} == 0;
			my $t = &media_agent_decode_text($r->{'out'} // '');
			next unless $t =~ /\S/;
			return ($clip->($t), $tool->[0], undef);
		}
		if (open(my $fh, '<:raw', $abs)) {
			local $/;
			my $raw = <$fh> // '';
			close $fh;
			my $t = &media_agent_pdf_text_internal($raw);
			if (length $t) {
				return ($clip->($t), 'internal', 'no PDF text tool installed; extracted text streams directly (approximate)');
			}
		}
		return (undef, 'none', 'no PDF text tool (pdftotext, mutool, gs) is installed and no text streams were found');
	}
	if ($kind eq 'document' && $ext =~ /^(?:docx|xlsx|pptx|odt|ods|odp)$/) {
		my ($t, $method) = &media_agent_office_text($abs, $opt);
		return (defined $t ? ($clip->($t), $method, undef) : (undef, 'none', $method));
	}
	if ($kind eq 'archive') {
		my ($list, $method) = &media_agent_archive_list($abs);
		if (defined $list && length $list) {
			return ($clip->($list), $method, 'archive listing (member names and sizes)');
		}
		return (undef, 'none', 'archive contents could not be listed' . (defined $method ? ": $method" : ''));
	}
	if ($kind eq 'text' || $ext =~ /^(?:txt|md|csv|tsv|json|xml|yaml|yml|html|htm|css|js|pl|pm|py|sh|rs|sql|svg|log|ini|conf|toml)$/) {
		my $raw = '';
		if (open(my $fh, '<:raw', $abs)) {
			local $/;
			my $all = <$fh> // '';
			close $fh;
			$raw = substr($all, 0, ($max + 4096) * 4);
		}
		my $t = &media_agent_decode_text($raw);
		if ($ext =~ /^(?:html|htm|xml|svg)$/) {
			my $before = $t;
			$t =~ s/<script\b[^>]*>.*?<\/script>//gis;
			$t =~ s/<style\b[^>]*>.*?<\/style>//gis;
			$t =~ s/<[^>]+>/\n/g;
			$t =~ s/&lt;/</g; $t =~ s/&gt;/>/g; $t =~ s/&quot;/"/g; $t =~ s/&apos;/'/g; $t =~ s/&amp;/&/g;
			$t = &media_agent_clean_space($t);
			$t = $before if !length $t;
		}
		return ($clip->($t), 'text', undef);
	}
	if ($ext eq 'rtf' || ($kind eq 'document' && $ext eq 'rtf')) {
		my $raw = '';
		if (open(my $fh, '<:raw', $abs)) { local $/; $raw = <$fh> // ''; close $fh; }
		my $t = &media_agent_decode_text($raw);
		$t =~ s/\{\\\*[^{}]*\}//g;
		$t =~ s/\\par[d]?\b/\n/g;
		$t =~ s/\\[a-zA-Z]+-?\d* ?//g;
		$t =~ s/[{}]//g;
		return ($clip->($t), 'rtf', undef);
	}
	return (undef, 'none', 'no text extractor for that file type');
}

# A short hex dump and printable-strings preview of any binary file.
sub media_agent_preview {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $bytes = (defined $opt->{'preview_bytes'} && !ref $opt->{'preview_bytes'} && $opt->{'preview_bytes'} =~ /^\d+$/)
		? $opt->{'preview_bytes'} + 0 : 256;
	$bytes = 16 if $bytes < 16;
	$bytes = 4096 if $bytes > 4096;
	my $raw = '';
	if (open(my $fh, '<:raw', $abs)) {
		read($fh, $raw, $bytes);
		close $fh;
	}
	$raw = '' unless defined $raw;
	my @lines;
	my $shown = length($raw) > 128 ? 128 : length($raw);
	for (my $i = 0; $i < $shown; $i += 16) {
		my $chunk = substr($raw, $i, 16);
		my $hex = join(' ', map { sprintf('%02x', ord($_)) } split //, $chunk);
		my $asc = $chunk;
		$asc =~ s/[^\x20-\x7E]/./g;
		push @lines, sprintf('%08x  %-47s  %s', $i, $hex, $asc);
	}
	my @strings;
	my $all = '';
	if (open(my $sfh, '<:raw', $abs)) {
		read($sfh, $all, 65536);
		close $sfh;
	}
	$all = '' unless defined $all;
	while ($all =~ /([\x20-\x7E]{4,})/g) {
		my $s = substr($1, 0, 160);
		push @strings, $s;
		last if @strings >= 40;
	}
	my $text = join("\n", @lines);
	$text .= "\nstrings: " . join(' | ', @strings[0 .. (@strings > 12 ? 11 : $#strings)]) if @strings;
	return $text;
}

# Inspect any file and return structured facts plus text sections. Options:
#   describe (bool, default true when the house Vision role is loaded),
#   ocr (bool, default true), transcribe (bool, default true when the house
#   transcription engine is loaded), frames (1..16, default 9), question,
#   language, max_text, base64 (bool).
# Returns { ok, kind, mime, bytes, probe, lines=>[...], sections=>[{name,text}],
#   image=>$grab, text=>..., transcript=>..., notes=>[...] }.
sub media_agent_inspect {
	my ($abs, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$abs = defined $abs ? "$abs" : '';
	my $probe = &media_agent_probe($abs);
	return { ok => 0, error => ($probe->{'error'} // 'cannot inspect that file') } unless ref $probe eq 'HASH' && $probe->{'ok'};
	my $kind = $probe->{'kind'} // 'binary';
	my $mime = $probe->{'mime'} // 'application/octet-stream';
	my $have_vision = &media_agent_house_callable('ai_chat_role');
	my $have_trans = &media_agent_house_callable('whisper_local_transcribe')
		|| &media_agent_house_callable('tinyasr_local_transcribe');
	my $want_describe = exists $opt->{'describe'} ? ($opt->{'describe'} ? 1 : 0) : ($have_vision ? 1 : 0);
	my $want_ocr = exists $opt->{'ocr'} ? ($opt->{'ocr'} ? 1 : 0) : 1;
	my $want_trans = exists $opt->{'transcribe'} ? ($opt->{'transcribe'} ? 1 : 0) : ($have_trans ? 1 : 0);
	my $want_frames = exists $opt->{'frames'} ? $opt->{'frames'} : $MEDIA_AGENT_FRAME_COUNT;
	my %res = (
		ok => 1, path => $abs, kind => $kind, mime => $mime, bytes => $probe->{'bytes'} + 0,
		probe => $probe, lines => [ &media_agent_probe_lines($probe) ], sections => [], notes => [],
	);
	my $add = sub {
		my ($name, $text) = @_;
		return unless defined $text && length $text;
		push @{ $res{'sections'} }, { name => $name, text => $text };
	};
	if ($kind eq 'image') {
		my $grab = &media_agent_image_grab($abs, $opt);
		if (ref $grab eq 'HASH' && $grab->{'ok'}) {
			$res{'image'} = $grab;
			push @{ $res{'lines'} }, 'preview: ' . $grab->{'width'} . 'x' . $grab->{'height'}
				. ' ' . $grab->{'mime'} . ' (' . &media_agent_human_bytes($grab->{'bytes'}) . ') via ' . ($grab->{'tool'} // '?');
			if ($want_describe && $have_vision) {
				my $d = &media_agent_image_describe($grab, { question => $opt->{'question'}, ocr => $want_ocr });
				$res{'vision'} = $d;
				$add->('Vision', $d);
			}
			else {
				if ($want_ocr) {
					my $ocr = &media_agent_image_ocr($grab, $opt);
					if (length $ocr) { $res{'ocr'} = $ocr; $add->('OCR', $ocr); }
				}
				push @{ $res{'notes'} }, 'Vision description skipped (no house Vision role loaded; use the image block)' unless $have_vision;
			}
		}
		else {
			push @{ $res{'notes'} }, 'image preview unavailable: ' . ($grab->{'error'} // 'unknown error');
		}
	}
	elsif ($kind eq 'video') {
		my $grab = &media_agent_video_frames($abs, { frames => $want_frames });
		if (ref $grab eq 'HASH' && $grab->{'ok'}) {
			$res{'image'} = $grab;
			my @ts = @{ $grab->{'frames'} || [] };
			push @{ $res{'lines'} }, 'frames: ' . scalar(@ts) . ' sampled' . (@ts ? ' at ' . join(', ', map { $_ . 's' } @ts) : '');
			if ($want_describe && $have_vision) {
				my $d = &media_agent_image_describe($grab, { question => $opt->{'question'}, ocr => 0, context => 'video_frames' });
				$res{'vision'} = $d;
				$add->('Vision', $d);
			}
		}
		else {
			push @{ $res{'notes'} }, 'video frames unavailable: ' . ($grab->{'error'} // 'unknown error');
		}
		if ($want_trans) {
			my $tr = &media_agent_transcribe($abs, { language => $opt->{'language'}, max_seconds => $opt->{'max_seconds'} });
			if (ref $tr eq 'HASH' && $tr->{'ok'} && length($tr->{'text'} // '')) {
				$res{'transcript'} = $tr->{'text'};
				$add->('Transcript (' . $tr->{'engine'} . ')', $tr->{'text'});
				push @{ $res{'notes'} }, @{ $tr->{'notes'} || [] };
			}
			else {
				push @{ $res{'notes'} }, 'transcript unavailable: ' . (ref $tr eq 'HASH' ? ($tr->{'error'} // 'no speech recognised') : 'transcription failed');
			}
		}
		elsif (!$have_trans) {
			push @{ $res{'notes'} }, 'transcription skipped (no house speech engine loaded)';
		}
	}
	elsif ($kind eq 'audio') {
		if ($want_trans) {
			my $tr = &media_agent_transcribe($abs, { language => $opt->{'language'}, max_seconds => $opt->{'max_seconds'} });
			if (ref $tr eq 'HASH' && $tr->{'ok'} && length($tr->{'text'} // '')) {
				$res{'transcript'} = $tr->{'text'};
				$add->('Transcript (' . $tr->{'engine'} . ')', $tr->{'text'});
				push @{ $res{'notes'} }, @{ $tr->{'notes'} || [] };
			}
			else {
				push @{ $res{'notes'} }, 'transcript unavailable: ' . (ref $tr eq 'HASH' ? ($tr->{'error'} // 'no speech recognised') : 'transcription failed');
			}
		}
		elsif (!$have_trans) {
			push @{ $res{'notes'} }, 'transcription skipped (no house speech engine loaded)';
		}
	}
	elsif ($kind eq 'pdf' || $kind eq 'document' || $kind eq 'text' || $kind eq 'archive') {
		my ($t, $method, $note) = &media_agent_doc_text($abs, { max_text => $opt->{'max_text'} });
		if (defined $t && length $t) {
			$res{'text'} = $t;
			$add->('Text (' . ($method // 'extracted') . ')', $t);
		}
		if (defined $note && length $note) { push @{ $res{'notes'} }, $note; }
		if (!defined $t || !length $t) {
			my $p = &media_agent_preview($abs, $opt);
			$add->('Preview', $p) if length $p;
		}
	}
	else {
		my $p = &media_agent_preview($abs, $opt);
		$add->('Preview', $p) if length $p;
	}
	if ($opt->{'base64'}) {
		my $cap = (defined $opt->{'max_bytes'} && !ref $opt->{'max_bytes'} && $opt->{'max_bytes'} =~ /^\d+$/)
			? $opt->{'max_bytes'} + 0 : 1_000_000;
		$cap = 8_000_000 if $cap > 8_000_000;
		if ($probe->{'bytes'} <= $cap) {
			my $raw = '';
			if (open(my $fh, '<:raw', $abs)) { local $/; $raw = <$fh> // ''; close $fh; }
			$res{'base64'} = encode_base64($raw, '');
			$res{'base64_mime'} = $mime;
		}
		else {
			push @{ $res{'notes'} }, 'base64 skipped: file is larger than ' . &media_agent_human_bytes($cap);
		}
	}
	return \%res;
}

# Render an inspect result as plain text lines for a text-only tool result.
sub media_agent_render {
	my ($res) = @_;
	return 'media inspection failed' unless ref $res eq 'HASH' && $res->{'ok'};
	my @out = @{ $res->{'lines'} || [] };
	for my $s ( @{ $res->{'sections'} || [] } ) {
		next unless ref $s eq 'HASH';
		my $name = $s->{'name'} // 'Section';
		my $text = $s->{'text'} // '';
		next unless length $text;
		push @out, '', $name . ':', $text;
	}
	for my $n ( @{ $res->{'notes'} || [] } ) {
		next unless defined $n && length $n;
		push @out, '', 'note: ' . $n;
	}
	return join("\n", @out);
}

1;

package Manager;

# Manager helpers, part 18 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Temp qw(tempdir);
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;

use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;
use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# --- Bank statement import and reconciliation ------------------------------
# A statement is read into dated, signed lines, matched against the money the
# ledger already holds for one account, and shown as a screen where a person
# settles the rest. Reconciling writes the statement's ending balance as an
# inventory anchor, which is the number the Budget balance is measured from.
sub bank_date_ms {
	my ($d,$order) = @_;
	return undef unless defined $d && length $d;
	$d =~ s/^\s+|\s+$//g;
	$d =~ s/[\x{2018}\x{2019}']/\//g;   # a QIF year separator (10/14'26)
	$d =~ s/[T ].*$//;                   # drop a time part
	$d =~ s/\..*$//;
	my ($y,$m,$day);
	if ($d =~ /^(\d{4})[-\/.](\d{1,2})[-\/.](\d{1,2})/) { ($y,$m,$day) = ($1,$2,$3); }
	elsif ($d =~ /^(\d{4})(\d{2})(\d{2})/) { ($y,$m,$day) = ($1,$2,$3); }
	elsif ($d =~ /^(\d{1,2})[\-\/., ]*([A-Za-z]{3,})[\-\/., ]*(\d{2,4})/) {
		# a bank that spells the month out (Libro writes 19Oct2026)
		my %month = ( jan=>1, feb=>2, mar=>3, apr=>4, may=>5, jun=>6, jul=>7, aug=>8, sep=>9, oct=>10, nov=>11, dec=>12 );
		my $mm = $month{ lc substr($2,0,3) };
		return undef unless $mm;
		($day,$m) = ($1,$mm);
		my $yy = $3;
		$y = $yy < 100 ? ($yy < 70 ? 2000 + $yy : 1900 + $yy) : $yy;
	}
	elsif ($d =~ /^([A-Za-z]{3,})[\-\/., ]*(\d{1,2})[\-\/., ]*(\d{2,4})/) {
		my %month = ( jan=>1, feb=>2, mar=>3, apr=>4, may=>5, jun=>6, jul=>7, aug=>8, sep=>9, oct=>10, nov=>11, dec=>12 );
		my $mm = $month{ lc substr($1,0,3) };
		return undef unless $mm;
		($m,$day) = ($mm,$2);
		my $yy = $3;
		$y = $yy < 100 ? ($yy < 70 ? 2000 + $yy : 1900 + $yy) : $yy;
	}
	elsif ($d =~ /^(\d{1,2})[-\/.](\d{1,2})[-\/.](\d{2,4})/) {
		my ($a,$b,$yy) = ($1,$2,$3);
		if (($order || 'mdy') eq 'dmy') { ($day,$m) = ($a,$b); } else { ($m,$day) = ($a,$b); }
		$y = $yy < 100 ? ($yy < 70 ? 2000 + $yy : 1900 + $yy) : $yy;
	}
	else { return undef; }
	return undef unless $m >= 1 && $m <= 12 && $day >= 1 && $day <= 31 && $y >= 1900 && $y <= 2200;
	my $ms = eval { timelocal(0,0,12,$day,$m-1,$y) };
	return undef unless defined $ms;
	return $ms * 1000;
}

sub bank_amount_value {
	my $v = shift;
	return undef unless defined $v;
	$v =~ s/[^\d.,()\-+]//g;
	return undef unless $v =~ /\d/;
	my $neg = ($v =~ /^\s*\(/ || $v =~ /-\s*$/ || $v =~ /^-/) ? 1 : 0;
	$v =~ s/[()+\s]//g;
	$v =~ s/-//g;
	# a decimal comma (1.234,56 or 12,34) versus a thousands comma
	if ($v =~ /,(\d{1,2})$/) { $v =~ s/\.//g; $v =~ s/,/./; }
	else { $v =~ s/,//g; }
	return undef unless $v =~ /^\d+(?:\.\d+)?$/;
	$v = $neg ? -$v : $v;
	return $v + 0;
}

sub bank_csv_rows {
	my $text = shift;
	$text =~ s/\r\n/\n/g;
	$text =~ s/\r/\n/g;
	my @rows;
	foreach my $line ( split /\n/, $text ) {
		next unless length $line;
		my $commas = () = $line =~ /,/g;
		my $semis = () = $line =~ /;/g;
		my $tabs = () = $line =~ /\t/g;
		my $d = ',';
		$d = ';' if $semis > $commas && $semis >= $tabs;
		$d = "\t" if $tabs > $commas && $tabs > $semis;
		my @fields;
		my $field = '';
		my $quoted = 0;
		my @ch = split //, $line;
		for (my $i = 0; $i <= $#ch; $i++) {
			my $ch = $ch[$i];
			if ($quoted) {
				if ($ch eq '"') {
					if ($i < $#ch && $ch[$i+1] eq '"') { $field .= '"'; $i++; }
					else { $quoted = 0; }
				}
				else { $field .= $ch; }
			}
			elsif ($ch eq '"') { $quoted = 1; }
			elsif ($ch eq $d) { push @fields, $field; $field = ''; }
			else { $field .= $ch; }
		}
		push @fields, $field;
		push @rows, \@fields;
	}
	return \@rows;
}

sub bank_csv_column_map {
	my $header = shift;
	my %map;
	for (my $i = 0; $i < scalar @{$header}; $i++) {
		my $h = lc($header->[$i] // '');
		$h =~ s/^\s+|\s+$//g;
		$map{'date'} = $i if !defined $map{'date'} && $h =~ /date/;
		$map{'description'} = $i if !defined $map{'description'} && $h =~ /desc|payee|memo|detail|narrative|name/;
		$map{'debit'} = $i if !defined $map{'debit'} && $h =~ /debit|withdraw|money out|paid out/;
		$map{'credit'} = $i if !defined $map{'credit'} && $h =~ /credit|deposit|money in|paid in/;
		$map{'amount'} = $i if !defined $map{'amount'} && $h =~ /amount|value/;
		$map{'balance'} = $i if !defined $map{'balance'} && $h =~ /balance/;
		# some exports state the movement in its own column; Libro writes
		# e-transfers with a type of their own, and that word is better than a
		# guess from the sign
		$map{'type'} = $i if !defined $map{'type'} && $h =~ /type|category|kind/;
	}
	return \%map;
}

sub bank_statement_parse_csv {
	my ($text,$date_order) = @_;
	my $rows = &bank_csv_rows($text);
	my $lines = [];
	my $file_balance;
	my @balances;
	my $start = 0;
	my $map;
	# a bank export often opens with a name or an account number before the
	# column headings, so look a few rows in for a heading this can read
	for (my $r = 0; $r < scalar @{$rows} && $r < 10; $r++) {
		my $candidate = &bank_csv_column_map($rows->[$r]);
		if (defined $candidate->{'date'} && (defined $candidate->{'amount'} || defined $candidate->{'debit'} || defined $candidate->{'credit'})) {
			$map = $candidate;
			$start = $r + 1;
			last;
		}
	}
	unless ($map) {
		my $width = 0;
		for (my $r = 0; $r < scalar @{$rows} && $r < 10; $r++) {
			$width = scalar @{$rows->[$r]} if scalar @{$rows->[$r]} > $width;
		}
		$map = $width >= 4 ? { date => 0, description => 1, debit => 2, credit => 3 } : { date => 0, description => 1, amount => 2 };
	}
	for (my $r = $start; $r < scalar @{$rows}; $r++) {
		my $row = $rows->[$r];
		my $ts = &bank_date_ms($row->[$map->{'date'}], $date_order);
		next unless defined $ts;
		my $amount;
		if (defined $map->{'amount'} && defined $row->[$map->{'amount'}]) {
			$amount = &bank_amount_value($row->[$map->{'amount'}]);
		}
		else {
			my $debit = defined $map->{'debit'} ? &bank_amount_value($row->[$map->{'debit'}]) : undef;
			my $credit = defined $map->{'credit'} ? &bank_amount_value($row->[$map->{'credit'}]) : undef;
			$amount = defined $debit ? -abs($debit) : (defined $credit ? abs($credit) : undef);
		}
		next unless defined $amount;
		next if $amount == 0;
		my $description = defined $map->{'description'} ? ($row->[$map->{'description'}] // '') : '';
		$description =~ s/^\s+|\s+$//g;
		unless (length $description) {
			$description = join ' ', grep { defined && length && $_ !~ /^[\s\d.,$()\-+]+$/ } @{$row};
		}
		if (defined $map->{'balance'}) {
			my $b = &bank_amount_value($row->[$map->{'balance'}]);
			push @balances, [ $ts, $b, $amount ] if defined $b;
		}
		my $line_type = defined $map->{'type'} ? ($row->[$map->{'type'}] // '') : '';
		$line_type =~ s/^\s+|\s+$//g;
		push @{$lines}, { timestamp => $ts, amount => $amount, description => $description, type => $line_type };
	}
	# The balance column runs after each row's transaction, so the closing
	# balance is the one at the newest end of a file we do not know the
	# direction of. The running balance itself says which end that is: on a
	# newest-first file row i's balance equals the next row's plus row i's
	# amount, and the other way round on an oldest-first file.
	if (scalar @balances == 1) {
		$file_balance = $balances[0]->[1];
	}
	elsif (scalar @balances > 1) {
		my ($down,$up) = (0,0);
		for (my $i = 0; $i < $#balances; $i++) {
			my ($b0,$b1) = ($balances[$i]->[1], $balances[$i+1]->[1]);
			my ($a0,$a1) = ($balances[$i]->[2], $balances[$i+1]->[2]);
			$down++ if abs($b0 - ($b1 + $a0)) < 0.005;
			$up++ if abs($b1 - ($b0 + $a1)) < 0.005;
		}
		$file_balance = ($up > $down) ? $balances[-1]->[1] : $balances[0]->[1];
	}
	@{$lines} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$lines};
	return ($lines, $file_balance, undef, undef);
}

sub bank_statement_parse_qif {
	my ($text,$date_order) = @_;
	my $lines = [];
	my %cur;
	foreach my $l ( split /\n/, $text ) {
		$l =~ s/\r$//;
		if ($l =~ /^\^/) {
			my $ts = &bank_date_ms($cur{'date'}, $date_order);
			my $amount = &bank_amount_value($cur{'amount'});
			if (defined $ts && defined $amount && $amount != 0) {
				my $description = join ' ', grep { defined && length } ($cur{'payee'}, $cur{'memo'});
				push @{$lines}, { timestamp => $ts, amount => $amount, description => $description };
			}
			%cur = ();
			next;
		}
		my ($k,$v) = ($l =~ /^(.)(.*)$/s);
		next unless $k;
		if ($k eq 'D') { $cur{'date'} = $v; }
		elsif ($k eq 'T' || $k eq 'U') { $cur{'amount'} = $v if !defined $cur{'amount'} || $k eq 'T'; }
		elsif ($k eq 'P') { $cur{'payee'} = $v; }
		elsif ($k eq 'M') { $cur{'memo'} = $v; }
	}
	@{$lines} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$lines};
	my $error = scalar @{$lines} ? undef : 'No QIF transactions were found.';
	return ($lines, undef, $error, undef);
}

sub bank_statement_parse_ofx {
	my ($text,$date_order) = @_;
	my $lines = [];
	while ($text =~ m{<STMTTRN>(.*?)(?:</STMTTRN>|(?=<STMTTRN>)|$)}gis) {
		my $body = $1;
		my ($d) = $body =~ m{<DTPOSTED>\s*([0-9]+)}i;
		my ($a) = $body =~ m{<TRNAMT>\s*([-0-9.,]+)}i;
		my ($n) = $body =~ m{<NAME>\s*([^<\r\n]*)}i;
		my ($m) = $body =~ m{<MEMO>\s*([^<\r\n]*)}i;
		my ($t) = $body =~ m{<TRNTYPE>\s*([^<\r\n]*)}i;
		my $ts = &bank_date_ms($d, $date_order);
		my $amount = &bank_amount_value($a);
		next unless defined $ts && defined $amount && $amount != 0;
		my $description = join ' ', grep { defined && length } ($n, $m);
		push @{$lines}, { timestamp => $ts, amount => $amount, description => $description, type => ($t // '') };
	}
	my ($file_balance);
	if ($text =~ m{<LEDGERBAL>(.*?)(?:</LEDGERBAL>|$)}is) {
		my $block = $1;
		my ($bal) = $block =~ m{<BALAMT>\s*([-0-9.,]+)}i;
		$file_balance = &bank_amount_value($bal);
	}
	# the closing balance is as of the statement's end, which the bank states
	# itself; the last transaction often sits a day or two earlier
	my $statement_end;
	if ($text =~ m{<LEDGERBAL>.*?<DTASOF>\s*([0-9]{8,14})}is) {
		$statement_end = &bank_date_ms($1, $date_order);
	}
	if (!defined $statement_end && $text =~ m{<DTEND>\s*([0-9]{8,14})}i) {
		$statement_end = &bank_date_ms($1, $date_order);
	}
	@{$lines} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$lines};
	my $error = scalar @{$lines} ? undef : 'No OFX transactions were found.';
	return ($lines, $file_balance, $error, $statement_end);
}

sub bank_statement_parse {
	my ($filename,$text,$date_order) = @_;
	my $ext = lc($filename // '');
	$ext =~ s/.*\.//;
	return &bank_statement_parse_qif($text,$date_order) if $ext eq 'qif' || $text =~ /^!Type:/im;
	return &bank_statement_parse_ofx($text,$date_order) if $ext eq 'ofx' || $ext eq 'qfx' || $ext eq 'qbo' || $text =~ /<OFX>/i;
	return &bank_statement_parse_csv($text,$date_order);
}

# --- A screen recording of the bank's own activity list ---------------------
# A recording is not a statement file: there is no text to parse. Its frames
# are read by the Vision model into the same dated, signed lines a CSV import
# produces, so matching, review and apply below are the ordinary reconcile.
# A recording is sampled, not watched frame by frame: the list scrolls and each
# frame still holds several rows, so overlapping samples keep the rows whole.
sub bank_video_extension {
	my $filename = shift || '';
	my $ext = lc $filename;
	$ext =~ s/.*\.//;
	return $ext =~ /^(?:mp4|m4v|mov|webm|mkv|avi|3gp|3g2|ts)$/ ? $ext : '';
}

# Two frames a second is enough for a list that scrolls a few rows a second.
# A longer recording is sampled more thinly rather than read as thousands of
# images; the cap bounds the model calls, not the length of the video.
sub bank_video_frame_plan {
	my ($duration,$limit) = @_;
	$limit = 60 unless defined $limit && $limit > 0;
	$duration =~ s/^\s+|\s+$//g if defined $duration;
	my $seconds = (defined $duration && $duration =~ /^[0-9]+(?:\.[0-9]+)?$/) ? $duration + 0 : 0;
	my $fps = 2;
	$fps = $limit / $seconds if $seconds > 0 && $seconds * $fps > $limit;
	$fps = 0.1 if $fps < 0.1;
	my $expect = $seconds > 0 ? int($seconds * $fps) + 1 : 0;
	$expect = $limit if $expect > $limit;
	return { fps => $fps, expect => $expect };
}

# The frames of one recording, in order. A held screen repeats exactly, so the
# same bytes are sent once; the temp directory removes itself when the child
# exits, and the recording is never kept beside the ledger.
sub bank_video_frame_files {
	my ($video,$directory) = @_;
	my $quoted = &subs::shell_quote($video);
	my $duration = `ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 $quoted 2>/dev/null`;
	my $plan = &bank_video_frame_plan($duration, 60);
	my $fps = sprintf('%.4f', $plan->{'fps'});
	my $out = $directory . '/frame_%04d.jpg';
	# A list frame is read for text, not for a poster: 720 px is legible and
	# keeps a minute of sampling inside one call's image budget.
	system('ffmpeg','-nostdin','-loglevel','error','-i',$video,
		'-vf',"fps=$fps,scale=720:-2",'-q:v','4',$out);
	return [] unless $? == 0;
	my @files = sort glob($directory . '/frame_*.jpg');
	my %seen;
	@files = grep {
		my $bytes = read_file($_);
		defined $bytes && !$seen{ &subs::md5_sum($bytes) }++;
	} @files;
	return \@files;
}

sub bank_video_prompt {
	return 'These images are frames of ONE screen recording of a bank account\'s activity list, in time order. Each frame is a different scroll position of the same list. Return every distinct transaction visible in these frames exactly once. '
		. 'The row carries the merchant, the time and category under it, and the amount at the right. A date heading above a group of rows applies to every row below it until the next heading; carry it down. '
		. 'Money out is printed in black and is negative; money in is green, usually with a plus sign, and is positive; a refund is money in; "Pay Later" is still money out. '
		. 'Set direction to "out" or "in" for every row, and make amount agree with it. '
		. 'Copy the merchant exactly as printed, without the amount, time or category. Do not invent a row, a date or an amount. Leave out a row whose amount you cannot read. '
		. 'Return ONLY JSON, no prose: {"lines":[{"date":"YYYY-MM-DD","description":"the merchant as printed","direction":"out or in","amount":-12.34,"category":"the small category line, or empty","time":"the printed time such as 8:11 am, or empty"}],"balance":the account balance if one is printed, else null}.';
}

# The model's rows, normalised to the line shape bank_reconcile_match reads.
# The same purchase sits in two overlapping frames, so the date, the amount,
# the merchant and (when printed) the time are what make it one row. A row with
# no readable date is left out rather than guessed; the caller says how many.
sub bank_video_lines_from_model {
	my ($out) = @_;
	my @lines;
	my %seen;
	my $undated = 0;
	my $rows = (ref $out eq 'HASH' && ref $out->{'lines'} eq 'ARRAY') ? $out->{'lines'} : [];
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $date = $row->{'date'} || '';
		my $ts = &bank_date_ms($date, 'mdy');
		unless (defined $ts) { $undated++; next; }
		my $raw = $row->{'amount'};
		my $amount = &bank_amount_value($raw);
		next unless defined $amount && $amount != 0;
		my $direction = lc($row->{'direction'} || '');
		if ($direction eq 'out' || $direction eq 'expense' || $direction eq 'debit') { $amount = -abs($amount); }
		elsif ($direction eq 'in' || $direction eq 'income' || $direction eq 'credit') { $amount = abs($amount); }
		elsif (defined $raw && $raw =~ /^\s*\+/) { $amount = abs($amount); }
		my $description = $row->{'description'} || $row->{'merchant'} || '';
		$description =~ s/^\s+|\s+$//g;
		next unless length $description;
		my $time = $row->{'time'} || '';
		$time =~ s/^\s+|\s+$//g;
		my $category = $row->{'category'} || '';
		$category =~ s/^\s+|\s+$//g;
		my $merchant_key = lc $description;
		$merchant_key =~ s/[^a-z0-9]+/ /g;
		$merchant_key =~ s/^\s+|\s+$//g;
		my $time_key = lc $time;
		$time_key =~ s/\s+//g;
		my $key = join '|', $date, sprintf('%.2f',$amount), $merchant_key, $time_key;
		next if $seen{$key}++;
		push @lines, {
			timestamp => $ts, amount => $amount, description => $description,
			category => $category, time => $time
		};
	}
	@lines = sort { $a->{'timestamp'} <=> $b->{'timestamp'} || $a->{'time'} cmp $b->{'time'} } @lines;
	return (\@lines, $undated);
}

# Read one recording into statement lines. The model call is the slow part and
# the caller runs this in a child (render_in_subprocess), so the worker stays
# free while the frames are read. A batch repeats the previous batch's last
# frame so a date heading is not lost at the boundary.
sub bank_video_read {
	my ($bytes,$filename) = @_;
	my $ext = &bank_video_extension($filename) || 'mp4';
	return (undef, undef, 'That file is not a video this machine can read.', undef) unless length $ext;
	my $model = &subs::setting_grabber({ app => 'mail', setting => 'visual_assistant' }) || &subs::setting_grabber({ app => '__president', setting => 'visual_assistant' });
	return (undef, undef, 'No vision model is set (Configure, Plat, Vision).', undef) unless $model;
	my $ffmpeg = `command -v ffmpeg 2>/dev/null`;
	return (undef, undef, 'This machine cannot read video: ffmpeg is missing.', undef) unless $ffmpeg =~ /\S/;
	my $ffprobe = `command -v ffprobe 2>/dev/null`;
	return (undef, undef, 'This machine cannot read video: ffprobe is missing.', undef) unless $ffprobe =~ /\S/;
	if (defined $bytes && length($bytes) > 300 * 1024 * 1024) {
		return (undef, undef, 'That recording is larger than 300 MB. Keep it to the activity list.', undef);
	}
	my $dir = tempdir('jawnos_reconcile_XXXXXX', TMPDIR => 1, CLEANUP => 1);
	my $video = $dir . '/recording.' . $ext;
	write_file($video, $bytes);
	my $files = &bank_video_frame_files($video,$dir);
	unless ($files && scalar @{$files}) {
		return (undef, undef, 'No frames could be read from the recording.', undef);
	}
	my $ask = &bank_video_prompt();
	my $thinking = &subs::ai_role_thinking_effective('visual_assistant');
	my (@rows, $balance, $error);
	my $batch = 8;
	for (my $i = 0; $i < scalar @{$files}; $i += $batch) {
		my $last = $i + $batch - 1;
		$last = $#{$files} if $last > $#{$files};
		my @slice = @{$files}[$i .. $last];
		unshift @slice, $files->[$i - 1] if $i > 0;
		my @images = map { encode_base64(read_file($_), '') } grep { -e $_ } @slice;
		next unless scalar @images;
		my ($text,$err) = &subs::ai_chat_role('visual_assistant', [
			{ role => 'system', content => 'You read a bank activity list from screen frames and answer with strict JSON only, no prose.' },
			{ role => 'user', content => $ask, images => \@images },
		], $thinking);
		unless (defined $text && length $text) {
			$error = $err || 'the vision model returned nothing';
			next;
		}
		my ($json) = $text =~ /(\{.*\})/s;
		my $out = eval { decode_json $json } || {};
		next unless ref $out eq 'HASH';
		push @rows, @{$out->{'lines'}} if ref $out->{'lines'} eq 'ARRAY';
		$balance = &bank_amount_value($out->{'balance'}) if !defined $balance && defined $out->{'balance'};
	}
	unless (scalar @rows) {
		return (undef, undef, $error || 'The vision model read no transactions from the recording.', undef);
	}
	my ($lines,$undated) = &bank_video_lines_from_model({ lines => \@rows });
	unless ($lines && scalar @{$lines}) {
		return (undef, undef, 'The recording had rows, but none carried a readable date and amount.', undef);
	}
	my $statement_end;
	foreach my $l ( @{$lines} ) {
		$statement_end = $l->{'timestamp'} if !defined $statement_end || $l->{'timestamp'} > $statement_end;
	}
	return ($lines, $balance, ($undated ? "$undated row(s) had no readable date and were left out." : undef), $statement_end);
}

# --- Watch folders ----------------------------------------------------------
# The places a bank recording may land without being uploaded. The list is one
# house setting so every machine watches the same names; each machine resolves
# the name to the folders it actually has, so a desktop never looks for an
# Android -sdcard path and a phone never looks for a laptop's home.
sub budget_watch_folders {
	my $raw = eval { &subs::setting_grabber({ app => 'budget', setting => 'reconcile_watch', device => 'all' }) };
	my $stored = eval { decode_json $raw || '[]' } || [];
	$stored = [] unless ref $stored eq 'ARRAY';
	my %by_id = map { ($_->{'id'} || '') => $_ } grep { ref $_ eq 'HASH' } @{$stored};
	my @folders = (
		{ id => 'downloads', kind => 'downloads', label => &subs::ui('Downloads'), enabled => 1 },
		{ id => 'screen_recordings', kind => 'screen_recordings', label => &subs::ui('Camera / screen recordings'), enabled => 1 },
	);
	foreach my $f ( @folders ) {
		my $s = $by_id{ $f->{'id'} };
		$f->{'enabled'} = ($s && exists $s->{'enabled'}) ? ($s->{'enabled'} ? 1 : 0) : 1;
	}
	return \@folders;
}

sub budget_watch_save {
	my ($folders) = @_;
	my @out;
	foreach my $f ( @{$folders || []} ) {
		next unless ref $f eq 'HASH' && defined $f->{'id'} && length $f->{'id'};
		push @out, { id => $f->{'id'}, enabled => ($f->{'enabled'} ? 1 : 0) };
	}
	&subs::setting_setter({ app => 'budget', setting => 'reconcile_watch', device => 'all', source => 'panel', value => encode_json(\@out) });
	return \@out;
}

sub budget_watch_kinds {
	my ($folders) = @_;
	$folders ||= &budget_watch_folders();
	return [ map { $_->{'kind'} } grep { ref $_ eq 'HASH' && $_->{'enabled'} && $_->{'kind'} } @{$folders} ];
}

# The roots a kind means on this machine. `platform` exists for the tests: a
# desktop scan must never look at an Android path, and a phone must not scan a
# laptop's home. The dedicated screen-recording folder takes any video; the
# shared Camera and Downloads folders only take a name that says it is one.
sub budget_watch_roots {
	my ($kind,$platform) = @_;
	$platform = &subs::folder_host_is_android() ? 'android' : 'desktop' unless defined $platform && length $platform;
	my $home = &subs::home('~');
	my @roots;
	if (($kind || '') eq 'downloads') {
		push @roots, { id => 'download_android', label => &subs::ui('Downloads'), path => '/sdcard/Download' } if $platform eq 'android';
		push @roots, { id => 'downloads_home', label => &subs::ui('Downloads'), path => $home . '/Downloads' };
	}
	elsif (($kind || '') eq 'screen_recordings') {
		if ($platform eq 'android') {
			push @roots, { id => 'dcim_screen', label => &subs::ui('Screen recordings'), path => '/sdcard/DCIM/Screen recordings' };
			push @roots, { id => 'dcim_camera', label => &subs::ui('Camera'), path => '/sdcard/DCIM/Camera' };
			push @roots, { id => 'movies_screen', label => &subs::ui('Screen recordings'), path => '/sdcard/Movies/Screen recordings' };
			push @roots, { id => 'recordings', label => &subs::ui('Recordings'), path => '/sdcard/Recordings' };
		}
		# the Camera / screen recordings place is the phone's; a desktop has no
		# such folder, and a copied recording lands in Downloads instead
	}
	return \@roots;
}

sub budget_watch_video_file {
	my ($name,$root) = @_;
	return 0 unless defined $name && $name =~ /\.(?:mp4|m4v|mov|webm|mkv|avi|3gp|3g2|ts)$/i;
	my $path = lc(($root && $root->{'path'}) || '');
	my $label = lc(($root && $root->{'label'}) || '');
	return 1 if $path =~ /screen[ _-]?recordings?/i || $label =~ /screen recordings?/i;
	return $name =~ /screen[ _-]?record|screenrecord|recording/i ? 1 : 0;
}

sub budget_watch_video_key {
	my ($machine,$root_id,$name,$size,$mtime) = @_;
	return join '|', ($machine // ''), ($root_id // ''), ($name // ''), ($size // 0), ($mtime // 0);
}

# A key for a file already imported (or not a bill), so the next scan does not
# offer it again. The list is house-wide and bounded; it is a filter, not a
# history.
sub budget_watch_seen_keys {
	my $raw = eval { &subs::setting_grabber({ app => 'budget', setting => 'reconcile_watch_seen', device => 'all' }) };
	my $list = eval { decode_json $raw || '[]' } || [];
	$list = [] unless ref $list eq 'ARRAY';
	return { map { $_ => 1 } grep { defined $_ && !ref $_ && length $_ } @{$list} };
}

sub budget_watch_seen_add {
	my @keys = grep { defined $_ && !ref $_ && length $_ } @_;
	return 0 unless scalar @keys;
	my $raw = eval { &subs::setting_grabber({ app => 'budget', setting => 'reconcile_watch_seen', device => 'all' }) };
	my $list = eval { decode_json $raw || '[]' } || [];
	$list = [] unless ref $list eq 'ARRAY';
	my %have = map { $_ => 1 } @{$list};
	my $changed = 0;
	foreach my $k ( @keys ) {
		next if $have{$k}++;
		push @{$list}, $k;
		$changed++;
	}
	splice @{$list}, 0, scalar(@{$list}) - 500 if scalar @{$list} > 500;
	&subs::setting_setter({ app => 'budget', setting => 'reconcile_watch_seen', device => 'all', value => encode_json($list) }) if $changed;
	return $changed;
}

# The files under one set of roots, newest first. No content is read: a scan is
# a stat per candidate, so the press is cheap even when a folder holds a lot.
sub budget_watch_scan_roots {
	my ($machine,$roots,$seen) = @_;
	$seen ||= &budget_watch_seen_keys();
	my (@files,%seen_path);
	foreach my $root ( @{$roots || []} ) {
		next unless ref $root eq 'HASH' && defined $root->{'path'} && length $root->{'path'} && -d $root->{'path'};
		opendir(my $dh, $root->{'path'}) or next;
		my @names = grep { !/^\./ } readdir($dh);
		closedir $dh;
		my @found;
		foreach my $name ( @names ) {
			next unless &budget_watch_video_file($name,$root);
			my $path = $root->{'path'} . '/' . $name;
			next if $seen_path{$path}++;
			# a link in a watched folder is not a recording this house made
			next if -l $path;
			my @st = stat($path);
			next unless @st && -f _;
			next if $st[7] > 300 * 1024 * 1024;
			my $key = &budget_watch_video_key($machine,$root->{'id'},$name,$st[7],$st[9]);
			next if $seen->{$key};
			push @found, {
				machine => $machine, root_id => $root->{'id'}, folder => $root->{'label'},
				name => $name, size => $st[7], mtime => $st[9] * 1000, key => $key
			};
		}
		@found = sort { $b->{'mtime'} <=> $a->{'mtime'} } @found;
		splice @found, 20 if scalar @found > 20;
		push @files, @found;
	}
	@files = sort { $b->{'mtime'} <=> $a->{'mtime'} } @files;
	splice @files, 40 if scalar @files > 40;
	return \@files;
}

sub budget_watch_scan_local {
	my ($machine,$platform,$folders) = @_;
	$folders ||= &budget_watch_folders();
	my %done;
	my @roots;
	foreach my $kind ( @{ &budget_watch_kinds($folders) } ) {
		next if $done{$kind}++;
		push @roots, @{ &budget_watch_roots($kind,$platform) };
	}
	return &budget_watch_scan_roots($machine,\@roots);
}

# One file named by a scan, never a path from the browser. The root id chooses
# the folder; the name may not climb out of it.
sub budget_watch_path {
	my ($root_id,$file,$roots) = @_;
	return undef unless defined $root_id && length $root_id;
	return undef unless defined $file && length $file;
	return undef if $file =~ m{/|\\|\.\.};
	return undef if $file =~ /[\x00-\x1f]/;
	return undef unless $file =~ /\.(?:mp4|m4v|mov|webm|mkv|avi|3gp|3g2|ts)$/i;
	unless ($roots) {
		my %done;
		$roots = [];
		foreach my $kind (qw(downloads screen_recordings)) {
			next if $done{$kind}++;
			push @{$roots}, @{ &budget_watch_roots($kind) };
		}
	}
	foreach my $root ( @{$roots} ) {
		next unless ref $root eq 'HASH' && ($root->{'id'} || '') eq $root_id;
		my $path = $root->{'path'} . '/' . $file;
		next unless -f $path;
		next unless &subs::path_is_within($path,$root->{'path'});
		return $path;
	}
	return undef;
}

sub budget_watch_read {
	my ($root_id,$file) = @_;
	my $path = &budget_watch_path($root_id,$file);
	return undef unless $path;
	return read_file($path);
}

# Every machine's scan, plus this machine's own. The peer route answers only
# for itself (its `remoted` flag), so this fan-out is the one place a House
# scan happens. A peer that does not answer is named, not silently omitted.
sub budget_watch_scan_house {
	my ($machine,$platform) = @_;
	my $self = (defined $machine && length $machine) ? $machine : &subs::signatorial_designer();
	my @files = @{ &budget_watch_scan_local($self,$platform) };
	foreach my $f ( @files ) {
		$f->{'machine_uuid'} = 'self';
		$f->{'machine_label'} = &subs::machine_name() unless defined $f->{'machine_label'} && length $f->{'machine_label'};
		$f->{'key'} = &budget_watch_video_key($f->{'machine'}, $f->{'root_id'}, $f->{'name'}, $f->{'size'}, int(($f->{'mtime'} || 0) / 1000));
	}
	my @errors;
	my $kinds = join ',', @{ &budget_watch_kinds() };
	my $peers = eval { &subs::remote_machine_lister({ self => 'no' }) } || [];
	foreach my $rm ( @{$peers} ) {
		next unless ($rm->{'connection'} || '') eq 'active' && defined $rm->{'uuid'} && length $rm->{'uuid'};
		next if ($rm->{'device'} || '') eq 'controller';
		my $body = eval { &subs::relay_headless({ path => '/manager/budget/watch/scan', method => 'post', params => { local => 'yes', kinds => $kinds }, remote_uuid => $rm->{'uuid'} }) };
		my $peer = eval { decode_json $body } || {};
		unless (ref $peer eq 'HASH' && ref $peer->{'files'} eq 'ARRAY') {
			my $label = $rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'uuid'};
			push @errors, { machine => $label, error => &subs::ui('That machine did not answer the scan.') };
			next;
		}
		foreach my $f ( @{$peer->{'files'}} ) {
			next unless ref $f eq 'HASH';
			$f->{'machine'} = $rm->{'signatorial'} || $f->{'machine'} || '';
			$f->{'machine_uuid'} = $rm->{'uuid'};
			$f->{'machine_label'} = $rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'uuid'};
			$f->{'key'} = &budget_watch_video_key($f->{'machine'}, $f->{'root_id'}, $f->{'name'}, $f->{'size'}, int(($f->{'mtime'} || 0) / 1000));
			push @files, $f;
		}
	}
	# the peer's own seen list may not have synced yet; this machine's copy is
	# the one the import just wrote
	my $seen = &budget_watch_seen_keys();
	@files = grep { !$seen->{ $_->{'key'} || '' } } @files;
	@files = sort { $b->{'mtime'} <=> $a->{'mtime'} } @files;
	splice @files, 60 if scalar @files > 60;
	return { files => \@files, errors => \@errors };
}

# --- Shared statements from the phone ---------------------------------------
# Android's share target copies a shared statement or recording into
# ~/.jawn/share_inbox as <epoch>[-<n>]-<safe name> and opens Budget. The inbox
# is the manager's own home folder (the app's getFilesDir()/home is the same
# tree on the phone), so the list and the import only ever resolve a basename
# inside it.
sub budget_share_dir {
	return &subs::home('~/.jawn/share_inbox');
}

sub budget_share_name {
	my $id = shift || '';
	my $name = $id;
	# the app prefixes the staging epoch (and, for a multi-file share, an
	# index) to keep names apart; show the person the file's own name
	$name =~ s/^\d{10,16}(?:-\d+)?-//;
	return length $name ? $name : $id;
}

sub budget_share_kind {
	my $name = shift || '';
	return 'video' if &bank_video_extension($name) ne '';
	my $ext = lc $name;
	$ext =~ s/.*\.//;
	return 'statement' if $ext =~ /^(?:pdf|csv|txt|qif|ofx|qfx|qbo)$/;
	return undef;
}

sub budget_share_path {
	my $id = shift;
	return undef unless defined $id && length $id;
	return undef if $id =~ m{/|\\|\.\.};
	return undef if $id =~ /[\x00-\x1f]/;
	return undef if $id =~ /^\./;
	my $dir = &budget_share_dir();
	return undef unless -d $dir;
	my $path = $dir . '/' . $id;
	return undef if -l $path;
	return undef unless -f $path;
	return undef unless &subs::path_is_within($path,$dir);
	return $path;
}

sub budget_share_files {
	my ($limit) = @_;
	$limit = 50 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	$limit = 50 if $limit > 50;
	my $dir = &budget_share_dir();
	return [] unless -d $dir;
	opendir(my $dh,$dir) or return [];
	my @names = grep { !/^\./ } readdir($dh);
	closedir $dh;
	my @files;
	foreach my $id ( @names ) {
		next if $id =~ m{/|\\|\.\.};
		next if $id =~ /[\x00-\x1f]/;
		my $kind = &budget_share_kind($id);
		next unless $kind;
		my $path = $dir . '/' . $id;
		next if -l $path;
		my @st = stat($path);
		next unless @st && -f _;
		push @files, {
			id => $id,
			name => &budget_share_name($id),
			size => ($st[7] || 0) + 0,
			mtime => ($st[9] || 0) * 1000,
			kind => $kind,
			_sort_mtime => ($st[9] || 0) + 0
		};
	}
	@files = sort { $b->{'_sort_mtime'} <=> $a->{'_sort_mtime'} || $b->{'id'} cmp $a->{'id'} } @files;
	splice @files, $limit if scalar @files > $limit;
	delete $_->{'_sort_mtime'} for @files;
	return \@files;
}

# Remove one staged file by its basename. Only a real file inside the inbox
# resolves, so a failed import/mark never names anything else and a missing
# file is simply gone.
sub budget_share_delete {
	my $id = shift;
	my $path = &budget_share_path($id);
	return 0 unless $path;
	return unlink($path) ? 1 : 0;
}

# The money the ledger already holds for the account at the statement's end:
# its last inventory anchor plus every transaction after it. Purchase rows are
# breakdowns, not moves, so only type='transaction' is read.
sub bank_ledger_balance {
	my ($account,$end) = @_;
	my $anchor = &subs::db_query("select amount, timestamp from appointments where account=? and movement='inventory' and type='transaction' and cast(timestamp as integer) <= cast(? as integer) order by cast(timestamp as integer) desc limit 1", $account, $end)->hashes->[0];
	my $balance = $anchor ? ($anchor->{'amount'} || 0) + 0 : 0;
	my $since = $anchor ? ($anchor->{'timestamp'} || 0) + 0 : 0;
	my $sum = &subs::db_query("select coalesce(sum(cast(total as real)),0) as s from warehouse where kind='money' and type='transaction' and movement != 'inventory' and account=? and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer)", $account, $since, $end)->hashes->[0];
	$balance += ($sum->{'s'} || 0) + 0;
	return $balance;
}

# A statement line names a transfer in its own words - Libro writes "E-TRANSFER
# ..." and other exports carry a Type column of "Transfer" - or it is the
# other end of a leg the ledger already holds. Either way the money has two
# ends; it is not an expense, so the line starts on Transfer instead of letting
# the browser's first option decide.
sub bank_line_transfer_like {
	my $line = shift;
	my $type = lc(($line && $line->{'type'}) || '');
	return 1 if $type =~ /\b(?:e[\s_-]?transfer|etransfer|email\s+transfer|interac|xfer|transfer)\b/;
	my $text = lc(($line && $line->{'description'}) || '');
	return 1 if $text =~ /\b(?:e[\s_-]?transfer|etransfer|email\s+transfer|interac|xfer)\b/;
	return 1 if $text =~ /\btransfer\b/;
	return 0;
}

# Pair each bank line with at most one ledger row of the same amount within three
# days; the closest date wins. A line the ledger only partly holds - an e-transfer
# whose service charge was recorded on its own, as Libro writes it - is then
# settled from the few rows that make it up, and the screen records only the
# remainder. Rows left over are the money in Budget that the statement does not
# show. Finally the sequence pass pairs leftovers that sit alone between two
# exact anchors, and a merchant pass pairs what is left by shared words and a
# small amount move: both mark the row already in the ledger whose amount
# changed (a weekend FX price settling on Monday), so the person is offered
# Update instead of a duplicate Record.
sub bank_reconcile_match {
	my ($lines,$candidates) = @_;
	my $used = {};
	my $near = sub {
		my $line = shift;
		return grep {
			!$used->{$_->{'uuid'}}
			&& abs((($_->{'timestamp'} || 0) + 0) - $line->{'timestamp'}) <= 3 * 86400000
		} @{$candidates};
	};
	foreach my $line ( sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$lines} ) {
		my @near = grep { abs((($_->{'total'} || 0) + 0) - $line->{'amount'}) < 0.005 } &{$near}($line);
		next unless scalar @near;
		@near = sort { abs((($a->{'timestamp'} || 0) + 0) - $line->{'timestamp'}) <=> abs((($b->{'timestamp'} || 0) + 0) - $line->{'timestamp'}) } @near;
		my $match = $near[0];
		$used->{$match->{'uuid'}} = 1;
		$line->{'match'} = $match;
	}
	# a line made of more than one recorded move: take same-signed rows nearest
	# the line until it is covered; anything still short is what Record writes.
	# A fee is reserved for the line it sits nearest, or an earlier e-transfer
	# takes the next one's service charge and leaves that line a second transfer.
	my @todo = grep { !$_->{'match'} } @{$lines};
	foreach my $line ( sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @todo ) {
		# only an e-transfer is held as a transfer plus its fee; a plain service
		# fee line is one move and must not consume another line's charge
		next unless &bank_line_transfer_like($line);
		my $sign = $line->{'amount'} < 0 ? -1 : 1;
		my $remaining = $line->{'amount'} + 0;
		my $stated_fee = ($line->{'service_charge'} || 0) + 0;
		my @parts;
		my @near = sort { abs((($a->{'timestamp'} || 0) + 0) - $line->{'timestamp'}) <=> abs((($b->{'timestamp'} || 0) + 0) - $line->{'timestamp'}) }
			grep {
				my $candidate = $_;
				my $a = (($candidate->{'total'} || 0) + 0);
				my $dist = abs((($candidate->{'timestamp'} || 0) + 0) - $line->{'timestamp'});
				my $reserved = grep {
					$_ != $line
						&& abs((($candidate->{'timestamp'} || 0) + 0) - $_->{'timestamp'}) < $dist
						&& ((($candidate->{'total'} || 0) + 0) < 0 ? -1 : 1) == ($_->{'amount'} < 0 ? -1 : 1)
						&& abs($a) <= abs($_->{'amount'}) + 0.005
				} @todo;
				!$reserved
					&& $a != 0 && (($a < 0 ? -1 : 1) == $sign) && abs($a) <= abs($remaining) + 0.005
			} &{$near}($line);
		foreach my $candidate ( @near ) {
			my $a = (($candidate->{'total'} || 0) + 0);
			next if abs($a) > abs($remaining) + 0.005;
			# the description names the e-transfer's service charge, so once the
			# remainder is that fee only a row of that size may settle it
			next if $stated_fee > 0 && abs(abs($remaining) - $stated_fee) <= 0.05 && abs(abs($a) - $stated_fee) > 0.05;
			push @parts, $candidate;
			$used->{$candidate->{'uuid'}} = 1;
			$remaining -= $a;
			last if abs($remaining) < 0.005;
		}
		next unless scalar @parts;
		$line->{'parts'} = \@parts;
		# a cent or two of rounding (Libro's $4.00 fee against a $3.99 row) is the
		# same move, not a remainder worth writing
		$line->{'settled'} = 1 if abs($remaining) <= 0.05;
		$line->{'record_amount'} = $line->{'settled'} ? 0 : $remaining;
	}
	my $same_sign = sub {
		my ($a, $b) = @_;
		return ($a < 0 ? -1 : 1) == ($b < 0 ? -1 : 1);
	};
	# Sequence pass: between two exact anchors the leftovers line up in order.
	# One screen line and one ledger row alone in a gap, same sign, are the
	# same charge whose amount moved; neither neighbour has moved, so the
	# pairing needs no amount tolerance at all.
	my @anchored = sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
		grep { $_->{'match'} } @{$lines};
	my @bounds = (undef, @anchored, undef);
	for (my $gi = 0; $gi < @bounds - 1; $gi++) {
		my $lo_line = $bounds[$gi];
		my $hi_line = $bounds[$gi + 1];
		my $lo_cand = $lo_line ? $lo_line->{'match'} : undef;
		my $hi_cand = $hi_line ? $hi_line->{'match'} : undef;
		my @gap_lines = sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
			grep { !$_->{'match'} && !$_->{'parts'}
				&& (!$lo_line || ($_->{'timestamp'} || 0) > ($lo_line->{'timestamp'} || 0))
				&& (!$hi_line || ($_->{'timestamp'} || 0) < ($hi_line->{'timestamp'} || 0)) } @{$lines};
		next unless scalar @gap_lines;
		my @gap_cands = sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
			grep { !$used->{$_->{'uuid'}}
				&& (!$lo_cand || ($_->{'timestamp'} || 0) > ($lo_cand->{'timestamp'} || 0))
				&& (!$hi_cand || ($_->{'timestamp'} || 0) < ($hi_cand->{'timestamp'} || 0)) } @{$candidates};
		next unless scalar @gap_cands == scalar @gap_lines;
		my $pairs_ok = 1;
		foreach my $pair_i (0 .. $#gap_lines) {
			my $l = $gap_lines[$pair_i];
			my $c = $gap_cands[$pair_i];
			if (!&{$same_sign}(($l->{'amount'} || 0) + 0, ($c->{'total'} || 0) + 0)
				|| abs((($c->{'timestamp'} || 0) + 0) - ($l->{'timestamp'} || 0)) > 5 * 86400000) { $pairs_ok = 0; last; }
		}
		next unless $pairs_ok;
		foreach my $pair_i (0 .. $#gap_lines) {
			my $l = $gap_lines[$pair_i];
			my $c = $gap_cands[$pair_i];
			$used->{$c->{'uuid'}} = 1;
			$l->{'near_match'} = $c;
			$l->{'near_kind'} = 'sequence';
		}
	}
	# Merchant pass for whatever the sequence could not pair: same sign,
	# within three days, the description shares words with the recorded
	# vendor/item/app, and the move is within the greater of $5 or 5%.
	foreach my $line ( sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
		grep { !$_->{'match'} && !$_->{'parts'} && !$_->{'near_match'} } @{$lines} ) {
		my %desc = map { $_ => 1 } &bank_merchant_tokens($line->{'description'} || '');
		next unless scalar keys %desc;
		my @options;
		foreach my $c ( &{$near}($line) ) {
			my $total = ($c->{'total'} || 0) + 0;
			next if $total == 0 || !&{$same_sign}(($line->{'amount'} || 0) + 0, $total);
			my $delta = abs($total - (($line->{'amount'} || 0) + 0));
			next if $delta < 0.005 || $delta > (5 > 0.05 * abs($total) ? 5 : 0.05 * abs($total));
			my @ctoks = &bank_merchant_tokens(join ' ', $c->{'vendor'} || '', $c->{'item'} || '', $c->{'app'} || '');
			next unless scalar @ctoks;
			my $overlap = grep { $desc{$_} } @ctoks;
			next if $overlap < 1 || $overlap * 2 < scalar @ctoks;
			push @options, { cand => $c, delta => $delta };
		}
		next unless scalar @options;
		@options = sort { $a->{'delta'} <=> $b->{'delta'} } @options;
		my $pick = $options[0]->{'cand'};
		$used->{$pick->{'uuid'}} = 1;
		$line->{'near_match'} = $pick;
		$line->{'near_kind'} = 'merchant';
	}
	# Sign-flipped pass: the same amounts at opposite signs, paired in
	# sequence between the same exact anchors (Koho prints a Pay Later
	# cover draw as money in where the ledger recorded the payment out).
	# Only an exact absolute match pairs here; the person confirms with
	# Mark reconciled, which stamps the row without moving any money.
	my @flipped_bounds = (undef, @anchored, undef);
	for (my $gi = 0; $gi < @flipped_bounds - 1; $gi++) {
		my $lo_line = $flipped_bounds[$gi];
		my $hi_line = $flipped_bounds[$gi + 1];
		my $lo_cand = $lo_line ? $lo_line->{'match'} : undef;
		my $hi_cand = $hi_line ? $hi_line->{'match'} : undef;
		my @gap_lines = sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
			grep { !$_->{'match'} && !$_->{'parts'} && !$_->{'near_match'}
				&& (!$lo_line || ($_->{'timestamp'} || 0) > ($lo_line->{'timestamp'} || 0))
				&& (!$hi_line || ($_->{'timestamp'} || 0) < ($hi_line->{'timestamp'} || 0)) } @{$lines};
		next unless scalar @gap_lines;
		my @gap_cands = sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
			grep { !$used->{$_->{'uuid'}}
				&& (!$lo_cand || ($_->{'timestamp'} || 0) > ($lo_cand->{'timestamp'} || 0))
				&& (!$hi_cand || ($_->{'timestamp'} || 0) < ($hi_cand->{'timestamp'} || 0)) } @{$candidates};
		next unless scalar @gap_cands == scalar @gap_lines;
		my $pairs_ok = 1;
		foreach my $pair_i (0 .. $#gap_lines) {
			my $l = $gap_lines[$pair_i];
			my $c = $gap_cands[$pair_i];
			my $l_amount = ($l->{'amount'} || 0) + 0;
			my $c_total = ($c->{'total'} || 0) + 0;
			if (&{$same_sign}($l_amount, $c_total)
				|| abs(abs($l_amount) - abs($c_total)) >= 0.005
				|| abs((($c->{'timestamp'} || 0) + 0) - ($l->{'timestamp'} || 0)) > 5 * 86400000) { $pairs_ok = 0; last; }
		}
		next unless $pairs_ok;
		foreach my $pair_i (0 .. $#gap_lines) {
			my $l = $gap_lines[$pair_i];
			my $c = $gap_cands[$pair_i];
			$used->{$c->{'uuid'}} = 1;
			$l->{'near_match'} = $c;
			$l->{'near_kind'} = 'flipped';
		}
	}
	# Merchant flipped singles for whatever the sequence could not pair.
	foreach my $line ( sort { ($a->{'timestamp'} || 0) <=> ($b->{'timestamp'} || 0) }
		grep { !$_->{'match'} && !$_->{'parts'} && !$_->{'near_match'} } @{$lines} ) {
		my %desc = map { $_ => 1 } &bank_merchant_tokens($line->{'description'} || '');
		next unless scalar keys %desc;
		my @options;
		foreach my $c ( &{$near}($line) ) {
			my $total = ($c->{'total'} || 0) + 0;
			next if $total == 0 || &{$same_sign}(($line->{'amount'} || 0) + 0, $total);
			my $delta = abs(abs($total) - abs(($line->{'amount'} || 0) + 0));
			next if $delta > (5 > 0.05 * abs($total) ? 5 : 0.05 * abs($total));
			my @ctoks = &bank_merchant_tokens(join ' ', $c->{'vendor'} || '', $c->{'item'} || '', $c->{'app'} || '');
			next unless scalar @ctoks;
			my $overlap = grep { $desc{$_} } @ctoks;
			next if $overlap < 1 || $overlap * 2 < scalar @ctoks;
			push @options, { cand => $c, delta => $delta };
		}
		next unless scalar @options;
		@options = sort { $a->{'delta'} <=> $b->{'delta'} } @options;
		my $pick = $options[0]->{'cand'};
		$used->{$pick->{'uuid'}} = 1;
		$line->{'near_match'} = $pick;
		$line->{'near_kind'} = 'flipped';
	}
	my @outstanding = grep { !$used->{$_->{'uuid'}} } @{$candidates};
	return \@outstanding;
}

# The merchant memory: the app a description has consistently been filed under.
# It reads the old transactions' vendor (Libro writes 77 Vape Wyoming as
# 77_vape), then their item, then their app, and matches those words against a
# statement line. A suggestion is only a default - the line still waits to be
# confirmed.
sub bank_merchant_tokens {
	my $s = shift || '';
	$s = lc $s;
	$s =~ s/[^a-z0-9]+/ /g;
	return grep { length } split ' ', $s;
}

my %BANK_MERCHANT_STOP = map { $_ => 1 } qw(cash account payment purchase transfer deposit withdrawal online pos card debit credit the and inc ltd of for at service fee fees charge pre authorized authorization auth pending direct transaction bank branch statement);

sub bank_merchant_memory {
	my $rows = &subs::db_query("select app, vendor, item, movement, count(*) as n from warehouse where kind='money' and type='transaction' and movement in ('income','expense') group by app, vendor, item, movement")->hashes || [];
	my @memory;
	foreach my $r ( @{$rows} ) {
		my @vendor_tokens = grep { !$BANK_MERCHANT_STOP{$_} } &bank_merchant_tokens($r->{'vendor'} || '');
		my @item_tokens = grep { !$BANK_MERCHANT_STOP{$_} } &bank_merchant_tokens($r->{'item'} || '');
		my @app_tokens = grep { !$BANK_MERCHANT_STOP{$_} } &bank_merchant_tokens($r->{'app'} || '');
		next unless scalar(@vendor_tokens) || scalar(@item_tokens) || scalar(@app_tokens);
		push @memory, {
			vendor_tokens => \@vendor_tokens, item_tokens => \@item_tokens, app_tokens => \@app_tokens,
			app => ($r->{'app'} || ''), vendor => ($r->{'vendor'} || ''),
			item => ($r->{'item'} || ''), movement => ($r->{'movement'} || ''), n => (($r->{'n'} || 0) + 0)
		};
	}
	return \@memory;
}

sub bank_merchant_lookup {
	my ($memory,$description,$movement) = @_;
	my %bank = map { $_ => 1 } grep { !$BANK_MERCHANT_STOP{$_} } &bank_merchant_tokens($description);
	return undef unless scalar keys %bank;
	my $best;
	foreach my $c ( @{$memory} ) {
		next unless (($c->{'movement'} || '') eq ($movement || ''));
		my $score = 0;
		# Match the statement words against the vendor and the item separately:
		# a bank line names one of them ("Pre-Authorized Credit; LAMBTON CMSM" is
		# the county's vendor, "Basic Shelter" is the item), and generic banking
		# words are already dropped so one distinctive shared word is enough.
		foreach my $field (qw(vendor_tokens item_tokens app_tokens)) {
			my $tokens = $c->{$field} || [];
			next unless scalar @{$tokens};
			my $overlap = grep { $bank{$_} } @{$tokens};
			next unless $overlap;
			my $field_score = $overlap / scalar @{$tokens};
			$score = $field_score if $field_score > $score;
		}
		next if $score < 0.5;
		if (!$best || $score > $best->{'score'} + 0.0001 || (abs($score - $best->{'score'}) < 0.0001 && $c->{'n'} > $best->{'n'})) {
			$best = { %{$c}, score => $score };
		}
	}
	return $best;
}

# The pair of two legs of one transfer is the other side of the same move, so a
# missing leg is recorded as that transfer rather than as a new expense.
sub bank_reconcile_result {
	my ($account,$lines,$filename,$file_balance,$parse_error,$statement_end) = @_;
	my ($min,$max);
	foreach my $l ( @{$lines} ) {
		$min = $l->{'timestamp'} if !defined $min || $l->{'timestamp'} < $min;
		$max = $l->{'timestamp'} if !defined $max || $l->{'timestamp'} > $max;
	}
	my $start = defined $min ? $min : &subs::rightNow();
	my $end = defined $max ? $max : &subs::rightNow();
	# the statement's last day is the window's end, so a line stamped noon does
	# not push the end into the next morning and an anchor is written for the day
	# the closing balance belongs to
	if (defined $min) {
		my @s = localtime($min / 1000);
		my $midnight = eval { timelocal(0,0,0,$s[3],$s[4],$s[5]) };
		$start = $midnight * 1000 if defined $midnight;
	}
	if (defined $max) {
		my @e = localtime($max / 1000);
		my $night = eval { timelocal(59,59,23,$e[3],$e[4],$e[5]) };
		$end = $night * 1000 if defined $night;
	}
	# an OFX statement states the moment its closing balance belongs to; prefer
	# that over the last transaction's day (Libro closes two days after the last
	# transaction on the file)
	if (defined $statement_end) {
		my @e = localtime($statement_end / 1000);
		my $night = eval { timelocal(59,59,23,$e[3],$e[4],$e[5]) };
		$end = $night * 1000 if defined $night;
	}
	my $candidates = &subs::db_query("select * from warehouse where kind='money' and type='transaction' and account=? and movement != 'inventory' and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer) order by timestamp", $account, $start - 5 * 86400000, $end + 86400000)->hashes;
	my $outstanding = &bank_reconcile_match($lines, $candidates);
	my @inside = grep { (($_->{'timestamp'} || 0) + 0) >= $start && (($_->{'timestamp'} || 0) + 0) <= $end } @{$outstanding};
	my $anchor = &subs::db_query("select amount, timestamp from appointments where account=? and movement='inventory' and type='transaction' and cast(timestamp as integer) <= cast(? as integer) order by cast(timestamp as integer) desc limit 1", $account, $end)->hashes->[0];
	# money before the last inventory anchor is already in that one figure, not
	# itemised, so a statement line from that stretch cannot match and must not
	# be offered as something to record (that would write it twice)
	if ($anchor) {
		my $anchor_ts = ($anchor->{'timestamp'} || 0) + 0;
		foreach my $l ( @{$lines} ) {
			next if $l->{'match'} || $l->{'settled'};
			if (($l->{'timestamp'} + 0) <= $anchor_ts) {
				$l->{'covered'} = 1;
				$l->{'record_amount'} = 0;
			}
		}
	}
	# A transfer recorded on the other account alone (one leg of the pair was
	# lost) is the counterpart of this line: recording the line as a transfer
	# supplies the missing leg and leaves the other account's balance alone.
	my $counterparts = &subs::db_query("select * from warehouse where kind='money' and type='transaction' and movement='transfer' and account != ? and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer) order by timestamp", $account, $start - 3 * 86400000, $end + 3 * 86400000)->hashes;
	# The label the house files its own transfers under (Libro's lines say
	# e-transfer). A transfer line with no leg yet takes that label, so the new
	# leg is filed the same way as the ones already in the ledger.
	my $transfer_app = &subs::db_query("select app, count(*) as n from warehouse where kind='money' and type='transaction' and movement='transfer' and app is not null and app != '' group by app order by n desc, app limit 1")->hashes->[0];
	$transfer_app = $transfer_app ? $transfer_app->{'app'} : '';
	# The accounts a transfer can arrive in. A brand-new transfer needs both
	# ends, and the person names the other one here.
	my @accounts = map { $_->{'app'} } @{ &subs::db_query('select distinct(app) from settings where (setting=? or setting=?) and value=? order by app', 'pos', 'mab', 'account')->hashes || [] };
	push @accounts, map { $_->{'account'} } @{$counterparts};
	my %account_seen;
	@accounts = grep { defined $_ && length $_ && $_ ne $account && !$account_seen{$_}++ } @accounts;
	my %app_seen;
	my @app_choices;
	foreach my $l ( @{$lines} ) {
		next if $l->{'match'} || $l->{'settled'} || $l->{'covered'};
		my $amount = defined $l->{'record_amount'} ? $l->{'record_amount'} + 0 : $l->{'amount'} + 0;
		next if abs($amount) < 0.005;
		# Libro prints an e-transfer's service charge inside the row's
		# description ("including Service Charge of $-1.50"), so the scanned
		# amount spans the transfer and its fee. When nothing is recorded for
		# the move yet, the principal is the transfer between the accounts and
		# the charge is its own expense: the other account's leg is the
		# principal, not the lumped sum, and recording writes both moves.
		my $stated_fee = ($l->{'service_charge'} || 0) + 0;
		my $principal_amount;
		if ($stated_fee > 0 && !$l->{'parts'} && $amount < 0
			&& abs($stated_fee) < abs($amount) - 0.004 && &bank_line_transfer_like($l)) {
			$principal_amount = 0 + sprintf('%.2f', $amount + $stated_fee);
			$l->{'principal_amount'} = $principal_amount;
			$l->{'fee_amount'} = 0 + sprintf('%.2f', -$stated_fee);
		}
		my $lookup_amount = defined $principal_amount ? $principal_amount : $amount;
		my @near = grep {
			abs((($_->{'total'} || 0) + 0) + $lookup_amount) < 0.005
			&& abs((($_->{'timestamp'} || 0) + 0) - $l->{'timestamp'}) <= 3 * 86400000
		} @{$counterparts};
		$l->{'counterpart'} = $near[0] if scalar @near;
		# a line the file calls a transfer, or one whose other leg is already
		# in the ledger, is a transfer even before the person chooses; only a
		# plain line takes its direction from the sign
		my $transfer_like = !$l->{'counterpart'} && &bank_line_transfer_like($l);
		# A small remainder after a transfer end already in the ledger is the
		# service charge, not a second transfer: Libro writes the e-transfer and
		# its fee as one line, and the fee is the piece still missing.
		my $fee_remainder = $l->{'parts'}
			&& abs($amount) <= 5
			&& grep { ($_->{'movement'} || '') eq 'transfer' } @{$l->{'parts'}};
		$l->{'movement'} = $l->{'counterpart'} ? 'transfer'
			: ($transfer_like && !$fee_remainder) ? 'transfer'
			: ($amount < 0 ? 'expense' : 'income');
		$l->{'app_default'} = ($l->{'counterpart'} || ($transfer_like && !$fee_remainder)) && length $transfer_app
			? $transfer_app
			: ($l->{'counterpart'} ? $l->{'counterpart'}->{'account'} : $account);
	}
	# a merchant the house has paid before supplies a default app; the line is
	# still shown with Record/Ignore so the person confirms it
	my $memory = &bank_merchant_memory();
	foreach my $l ( @{$lines} ) {
		next if $l->{'match'} || $l->{'settled'} || $l->{'covered'} || $l->{'counterpart'} || $l->{'near_match'};
		my $suggestion = &bank_merchant_lookup($memory, $l->{'description'}, $l->{'movement'});
		next unless $suggestion;
		$l->{'suggested_app'} = $suggestion->{'app'};
		$l->{'suggested_vendor'} = $suggestion->{'vendor'};
		$l->{'suggested_item'} = $suggestion->{'item'};
		$l->{'suggested_count'} = $suggestion->{'n'};
		$l->{'app_default'} = $suggestion->{'app'} if $suggestion->{'app'} && length $suggestion->{'app'};
	}
	foreach my $choice ( $account, $transfer_app, map { $_->{'account'} } @{$counterparts} ) {
		next unless defined $choice && length $choice && !$app_seen{$choice}++;
		push @app_choices, $choice;
	}
	foreach my $row ( @{ &subs::db_query("select app, count(*) as c from appointments where type in ('transaction','purchase') and app is not null and app != '' group by app order by c desc limit 150")->hashes || [] } ) {
		next if !defined $row->{'app'} || !length $row->{'app'} || $app_seen{$row->{'app'}}++;
		push @app_choices, $row->{'app'};
	}
	my ($matched_count,$unmatched_count,$covered_count,$near_count,$matched_total,$unmatched_total,$covered_total,$near_total) = (0,0,0,0,0,0,0,0);
	foreach my $l ( @{$lines} ) {
		if ($l->{'covered'}) { $covered_count++; $covered_total += $l->{'amount'}; }
		elsif ($l->{'match'} || $l->{'settled'}) { $matched_count++; $matched_total += $l->{'amount'}; }
		elsif ($l->{'near_match'}) { $near_count++; $near_total += $l->{'amount'}; }
		else { $unmatched_count++; $unmatched_total += $l->{'amount'}; }
	}
	my $outstanding_total = 0;
	$outstanding_total += (($_->{'total'} || 0) + 0) for @inside;
	my $ledger_balance = 0 + sprintf('%.2f', &bank_ledger_balance($account, $end));
	my $statement_balance = defined $file_balance ? $file_balance : '';
	my $delta;
	my $delta_defined = 0;
	if (defined $file_balance) { $delta = 0 + sprintf('%.2f', $file_balance - $ledger_balance); $delta_defined = 1; }
	my $settings = &subs::settings_grabber({ app => $account, benign => 1 });
	return {
		account => $account,
		filename => $filename,
		parse_error => $parse_error,
		lines => $lines,
		outstanding => \@inside,
		app_choices => \@app_choices,
		accounts => \@accounts,
		transfer_app => $transfer_app,
		statement_end => $end,
		statement_start => $start,
		ledger_balance => $ledger_balance,
		statement_balance => $statement_balance,
		delta => $delta,
		delta_defined => $delta_defined,
		matched_count => $matched_count,
		unmatched_count => $unmatched_count,
		near_count => $near_count,
		near_total => $near_total,
		covered_count => $covered_count,
		matched_total => $matched_total,
		unmatched_total => $unmatched_total,
		covered_total => $covered_total,
		outstanding_total => $outstanding_total,
		last_inventory_amount => $anchor ? ($anchor->{'amount'} || 0) + 0 : undef,
		last_inventory_time => $anchor ? ($anchor->{'timestamp'} || 0) + 0 : undef,
		minimum => ($settings->{'minimum'} || 0) + 0,
		currency => $settings->{'currency'} || &subs::setting_grabber({ app => 'misc', setting => 'currency', benign => 1 }) || '[]'
	};
}

# House-zone calendar date for a millisecond stamp, for reconcile rows
# whose person has to tell a new charge from an ancient one at a glance.
sub bank_line_date {
	my ($ts) = @_;
	return '' unless defined $ts && $ts =~ /^-?[0-9]+$/ && $ts != 0;
	my $restore = eval { &subs::clock_zone_adopt(&subs::clock_zone_house()) };
	my @t = localtime(int($ts / 1000));
	my @months = qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec);
	my $out = sprintf('%s %d, %d', $months[$t[4]] || '', $t[3], $t[5] + 1900);
	$restore->() if ref $restore eq 'CODE';
	return $out;
}

# The figures a settled amount implies for one recorded transaction, scaled
# from the row as recorded so amount, tax, aux and every line item still add
# up: each line's amount/tax/aux/total moves by the same factor, the
# rounding residual lands on the largest line, the totals block is rebuilt
# from the lines, and the coded tax snapshot is rescaled to the row tax.
# Returns an error instead of figures when the row's own sums cannot be made
# to agree, so a caller never half-writes a transaction.
sub bank_transaction_rescale {
	my ($row, $new_total, $stamp) = @_;
	$row = {} unless ref $row eq 'HASH';
	my $round2 = sub { my ($v) = @_; 0 + sprintf('%.2f', ($v || 0) + 0) };
	my $old_total = ($row->{'total'} || 0) + 0;
	return { error => 'The recorded transaction has no total to update from.' } unless $old_total != 0;
	return { error => 'The settled amount is not a usable figure.' } unless defined $new_total && !ref $new_total && $new_total =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	$new_total = &{$round2}($new_total);
	return { error => 'The settled amount is zero.' } unless $new_total != 0;
	return { error => 'The settled amount points the other way from the recorded money.' }
		if ($new_total < 0) != ($old_total < 0);
	my $factor = $new_total / $old_total;
	my $tax = &{$round2}((($row->{'tax'} || 0) + 0) * $factor);
	my $aux = &{$round2}((($row->{'aux'} || 0) + 0) * $factor);
	my $amount = &{$round2}($new_total - $tax - $aux);
	my $data;
	my $data_out;
	if (defined $row->{'data'} && length $row->{'data'}) {
		$data = eval { decode_json($row->{'data'}) };
	}
	my @lines;
	my $movement_block;
	if (ref $data eq 'HASH') {
		my $movement_name = $row->{'movement'} || '';
		$movement_block = ref $data->{$movement_name} eq 'HASH' ? $data->{$movement_name} : undef;
		unless ($movement_block) {
			foreach my $key (keys %{$data}) {
				next if $key eq 'reconciled';
				if (ref $data->{$key} eq 'HASH' && ref $data->{$key}->{'totals'} eq 'HASH') { $movement_block = $data->{$key}; last; }
			}
		}
		if ($movement_block) {
			foreach my $key (keys %{$movement_block}) {
				next if $key eq 'totals' || $key eq 'crypto';
				push @lines, $movement_block->{$key} if ref $movement_block->{$key} eq 'HASH';
			}
		}
	}
	if (scalar @lines) {
		foreach my $line (@lines) {
			foreach my $k (qw(amount tax aux total)) {
				next unless defined $line->{$k} && $line->{$k} =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
				$line->{$k} = &{$round2}(($line->{$k} + 0) * $factor);
			}
		}
		my ($largest) = sort { abs(($b->{'total'} || 0) + 0) <=> abs(($a->{'total'} || 0) + 0) } @lines;
		my $line_sum = sub {
			my ($k) = @_;
			my $s = 0;
			foreach my $one (@lines) { $s += (($one->{$k} || 0) + 0); }
			return &{$round2}($s);
		};
		my $tax_gap = &{$round2}($tax - &{$line_sum}('tax'));
		if ($tax_gap != 0 && (exists $largest->{'tax'} || $tax != 0)) {
			$largest->{'tax'} = &{$round2}(($largest->{'tax'} || 0) + $tax_gap);
		}
		my $total_gap = &{$round2}($new_total - &{$line_sum}('total'));
		if ($total_gap != 0) {
			$largest->{'total'} = &{$round2}(($largest->{'total'} || 0) + $total_gap);
			$largest->{'amount'} = &{$round2}(($largest->{'amount'} || 0) + $total_gap);
		}
		my $amount_gap = &{$round2}($amount - &{$line_sum}('amount'));
		if ($amount_gap != 0) {
			$largest->{'amount'} = &{$round2}(($largest->{'amount'} || 0) + $amount_gap);
			$largest->{'total'} = &{$round2}(($largest->{'total'} || 0) + $amount_gap);
		}
		$amount = &{$line_sum}('amount');
		$tax = &{$line_sum}('tax');
		$new_total = &{$line_sum}('total');
		my $totals = ref $movement_block->{'totals'} eq 'HASH' ? $movement_block->{'totals'} : {};
		$totals->{'amount'} = $amount;
		$totals->{'tax'} = $tax;
		$totals->{'total'} = $new_total;
		$totals->{'aux'} = $aux;
		$movement_block->{'totals'} = $totals;
	}
	$data->{'reconciled'} = $stamp if $stamp && ref $data eq 'HASH';
	$data_out = encode_json($data) if ref $data eq 'HASH';
	my $taxes_out;
	if (defined $row->{'taxes'} && length $row->{'taxes'}) {
		my $entries = eval { decode_json($row->{'taxes'}) };
		if (ref $entries eq 'ARRAY') {
			foreach my $e (@{$entries}) {
				next unless ref $e eq 'HASH';
				$e->{'amount'} = $tax == 0 ? 0 : &{$round2}(($e->{'amount'} || 0) * $factor);
			}
			my @with_amounts = grep { ref $_ eq 'HASH' } @{$entries};
			if (scalar @with_amounts) {
				my $esum = 0;
				foreach my $e (@with_amounts) { $esum += ($e->{'amount'} || 0); }
				my $egap = &{$round2}(abs($tax) - $esum);
				if ($egap != 0) {
					my ($largest_e) = sort { abs(($b->{'amount'} || 0) + 0) <=> abs(($a->{'amount'} || 0) + 0) } @with_amounts;
					$largest_e->{'amount'} = &{$round2}(($largest_e->{'amount'} || 0) + $egap);
				}
			}
			$taxes_out = encode_json($entries);
		}
	}
	if (abs(($amount + $tax + $aux) - $new_total) > 0.005) {
		return { error => 'The updated figures do not add up, so nothing was changed.' };
	}
	return {
		amount => $amount, tax => $tax, aux => $aux, total => $new_total,
		factor => $factor,
		(defined $data_out ? (data => $data_out) : ()),
		(defined $taxes_out ? (taxes => $taxes_out) : ()),
	};
}

# A statement line that carries only a date (Libro writes no time of day) is
# stamped noon by bank_date_ms. When it is reconciled on that same day, the
# recorded moment is a better timestamp than noon (which can sit in the
# future); on any other day the noon default stays.
sub bank_reconcile_line_timestamp {
	my ($line,$recorded_at) = @_;
	my $ts = (($line && $line->{'timestamp'}) || 0) + 0;
	return $ts unless $ts > 0;
	my $at = (defined $recorded_at ? $recorded_at : 0) + 0;
	return $ts unless $at > 0;
	my @l = localtime(int($ts / 1000));
	my @r = localtime(int($at / 1000));
	my $noon = $l[0] == 0 && $l[1] == 0 && $l[2] == 12;
	my $same_day = $l[3] == $r[3] && $l[4] == $r[4] && $l[5] == $r[5];
	return ($noon && $same_day) ? $at : $ts;
}

# Apply a settled amount to the recorded transaction it belongs to: the
# appointment row and its warehouse mirror move together, and the purchase/
# sale children linked by source_uuid (the vendor mirror and the per-item
# rows the form wrote) are rescaled by the same factor so their amounts
# still sum to the parent. A row whose figures cannot be made to agree is
# refused whole, by bank_transaction_rescale.
sub bank_transaction_amount_update {
	my ($uuid, $new_total, $source) = @_;
	$uuid = '' unless defined $uuid && !ref $uuid;
	return { ok => 0, error => 'No recorded transaction was named.' } unless length $uuid;
	my $row = &subs::db_query('select * from appointments where uuid=?', $uuid)->hashes->[0];
	return { ok => 0, error => 'That recorded transaction no longer exists.' } unless ref $row eq 'HASH';
	return { ok => 0, error => 'Only a money transaction can be updated from a reconcile.' }
		unless (($row->{'type'} || '') eq 'transaction' && length($row->{'account'} || ''));
	my $server_time = &subs::rightNow();
	my $fig = &bank_transaction_rescale($row, $new_total, {
		at => $server_time, amount => ($new_total || 0) + 0, source => (length($source || '') ? $source : 'reconcile'),
	});
	return { ok => 0, error => $fig->{'error'} } if $fig->{'error'};
	my %upd = (
		amount => $fig->{'amount'}, tax => $fig->{'tax'}, aux => $fig->{'aux'},
		total => $fig->{'total'}, server_time => $server_time,
	);
	$upd{'data'} = $fig->{'data'} if defined $fig->{'data'};
	$upd{'taxes'} = $fig->{'taxes'} if defined $fig->{'taxes'};
	my $before = { %{$row} };
	&subs::db_update('appointments', \%upd, { uuid => $uuid });
	&appointment_edit_ledger(undef, $before, \%upd);
	my $round2 = sub { my ($v) = @_; 0 + sprintf('%.2f', ($v || 0) + 0) };
	my $children = &subs::db_query("select * from appointments where source_uuid=? and type in ('purchase','sale')", $uuid)->hashes || [];
	foreach my $child (@{$children}) {
		my $child_total = &{$round2}((($child->{'total'} || 0) + 0) * $fig->{'factor'});
		my $child_tax = &{$round2}((($child->{'tax'} || 0) + 0) * $fig->{'factor'});
		my $child_aux = &{$round2}((($child->{'aux'} || 0) + 0) * $fig->{'factor'});
		my %cupd = (
			amount => &{$round2}($child_total - $child_tax - $child_aux),
			tax => $child_tax, aux => $child_aux, total => $child_total,
			server_time => $server_time,
		);
		if (defined $child->{'taxes'} && length $child->{'taxes'}) {
			my $entries = eval { decode_json($child->{'taxes'}) };
			if (ref $entries eq 'ARRAY') {
				foreach my $e (@{$entries}) {
					$e->{'amount'} = $child_tax == 0 ? 0 : &{$round2}((($e->{'amount'} || 0) + 0) * $fig->{'factor'});
				}
				$cupd{'taxes'} = encode_json($entries);
			}
		}
		&subs::db_update('appointments', \%cupd, { uuid => $child->{'uuid'} });
	}
	eval {
		&Manager::appointment_log_record({
			appointment_uuid => $uuid, app => $row->{'app'},
			before => $before, after => { %{$before}, %upd },
			kind => 'update', source => 'reconcile',
		});
	};
	foreach my $circumstance (keys %{$gb::budget_modes}) {
		&subs::cache_delete({ app => $row->{'account'}, context => 'budget', subcontext => $circumstance });
	}
	&subs::cache_delete({ app => $row->{'account'}, context => 'template' });
	return { ok => 1, updated => 1, uuid => $uuid, old_total => ($before->{'total'} || 0) + 0,
		amount => $fig->{'amount'}, tax => $fig->{'tax'}, total => $fig->{'total'} };
}

# Move one recorded money transaction to another ledger account (the row, its
# children and the warehouse mirror travel together) so a row the bank screen
# does not show can be put on the account it was actually paid from. A transfer
# is refused because its two ends would no longer agree.
sub bank_transaction_account_update {
	my ($uuid, $new_account, $source) = @_;
	$uuid = '' unless defined $uuid && !ref $uuid;
	return { ok => 0, error => 'No recorded transaction was named.' } unless length $uuid;
	my $row = &subs::db_query('select * from appointments where uuid=?', $uuid)->hashes->[0];
	return { ok => 0, error => 'That recorded transaction no longer exists.' } unless ref $row eq 'HASH';
	return { ok => 0, error => 'Only a money transaction can be moved to another account.' }
		unless (($row->{'type'} || '') eq 'transaction' && length($row->{'account'} || ''));
	my $movement = $row->{'movement'} || '';
	return { ok => 0, error => 'Only an expense or income can be moved to another account.' }
		unless $movement eq 'expense' || $movement eq 'income';
	my $target = (defined $new_account && !ref $new_account) ? &subs::unformat_name($new_account) : '';
	$target = $new_account if !length $target && defined $new_account && !ref $new_account && $new_account =~ /^[a-z0-9_]+$/;
	return { ok => 0, error => 'Choose an account to move it to.' } unless length $target;
	my $old_account = $row->{'account'} || '';
	my $old_key = &subs::unformat_name($old_account);
	$old_key = $old_account unless length $old_key;
	return { ok => 0, error => 'That row is already on that account.' } if $target eq $old_key;
	my @setting_accounts = map { $_->{'app'} } @{ &subs::db_query('select distinct(app) from settings where (setting=? or setting=?) and value=?', 'pos', 'mab', 'account')->hashes || [] };
	my @warehouse_accounts = map { $_->{'account'} } @{ &subs::db_query("select distinct account from warehouse where kind='money' and account is not null and account != ''")->hashes || [] };
	my %known;
	foreach my $name ( @setting_accounts, @warehouse_accounts ) {
		next unless defined $name && length $name;
		my $key = &subs::unformat_name($name);
		$key = $name unless length $key;
		$known{$key} = 1;
	}
	return { ok => 0, error => 'That account is not a known money account.' } unless $known{$target};
	my $server_time = &subs::rightNow();
	my %upd = ( account => $target, server_time => $server_time );
	my $before = { %{$row} };
	&subs::db_update('appointments', \%upd, { uuid => $uuid });
	&appointment_edit_ledger(undef, $before, \%upd);
	my $children = &subs::db_query("select * from appointments where source_uuid=? and type in ('purchase','sale')", $uuid)->hashes || [];
	foreach my $child ( @{$children} ) {
		&subs::db_update('appointments', { account => $target, server_time => $server_time }, { uuid => $child->{'uuid'} });
	}
	eval {
		&Manager::appointment_log_record({
			appointment_uuid => $uuid, app => $row->{'app'},
			before => $before, after => { %{$before}, %upd },
			kind => 'update', source => 'reconcile',
		});
	};
	foreach my $acct ( $old_account, $target ) {
		next unless defined $acct && length $acct;
		foreach my $circumstance (keys %{$gb::budget_modes}) {
			&subs::cache_delete({ app => $acct, context => 'budget', subcontext => $circumstance });
		}
		&subs::cache_delete({ app => $acct, context => 'template' });
	}
	return { ok => 1, moved => 1, uuid => $uuid, account => $target, old_account => $old_account };
}

# Stamp a recorded transaction as reconciled without moving any money:
# the sign-flipped pairs (same amount, opposite sign) are the same charge
# seen from the other side, so the figures stay exactly as recorded.
sub bank_transaction_mark_reconciled {
	my ($uuid, $source) = @_;
	$uuid = '' unless defined $uuid && !ref $uuid;
	return { ok => 0, error => 'No recorded transaction was named.' } unless length $uuid;
	my $row = &subs::db_query('select * from appointments where uuid=?', $uuid)->hashes->[0];
	return { ok => 0, error => 'That recorded transaction no longer exists.' } unless ref $row eq 'HASH';
	return { ok => 0, error => 'Only a money transaction can be marked reconciled.' }
		unless (($row->{'type'} || '') eq 'transaction' && length($row->{'account'} || ''));
	my $server_time = &subs::rightNow();
	my $data = {};
	if (defined $row->{'data'} && length $row->{'data'}) {
		my $decoded = eval { decode_json($row->{'data'}) };
		$data = $decoded if ref $decoded eq 'HASH';
	}
	$data->{'reconciled'} = {
		at => $server_time, amount => ($row->{'total'} || 0) + 0,
		source => (length($source || '') ? $source : 'reconcile'), sign_flipped => 1,
	};
	&subs::db_update('appointments', { data => encode_json($data), server_time => $server_time }, { uuid => $uuid });
	foreach my $circumstance (keys %{$gb::budget_modes}) {
		&subs::cache_delete({ app => $row->{'account'}, context => 'budget', subcontext => $circumstance });
	}
	&subs::cache_delete({ app => $row->{'account'}, context => 'template' });
	return { ok => 1, marked => 1, uuid => $uuid };
}

# Lines the person has already decided on (recorded, updated or dismissed
# from the companion) so the next check does not offer them again. Keyed by
# the line fingerprint, pruned after ninety days.
sub bank_reviewed_read {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'accessibility_reviewed', device => 'all' }) };
	return {} unless defined $raw && !ref $raw && length $raw;
	my $data = eval { decode_json($raw) };
	return ref $data eq 'HASH' ? $data : {};
}

sub bank_reviewed_add {
	my ($fingerprint) = @_;
	return 0 unless defined $fingerprint && !ref $fingerprint && length $fingerprint;
	my $seen = &bank_reviewed_read;
	my $now = &subs::rightNow();
	$seen->{$fingerprint} = $now;
	my $cutoff = $now - 90 * 86400000;
	foreach my $key (keys %{$seen}) {
		delete $seen->{$key} if (($seen->{$key} || 0) + 0 < $cutoff);
	}
	my $key_count = scalar keys %{$seen};
	if ($key_count > 2000) {
		my @oldest = sort { ($seen->{$a} || 0) <=> ($seen->{$b} || 0) } keys %{$seen};
		my $drop = $key_count - 2000;
		foreach my $idx (0 .. $drop - 1) { delete $seen->{$oldest[$idx]}; }
	}
	eval { &subs::setting_setter({ app => '__president', setting => 'accessibility_reviewed', device => 'all', value => encode_json($seen) }) };
	return 1;
}

# --- Accessibility ledger check --------------------------------------------
# Read the latest Libro screen snapshot (or a supplied text in a test), parse
# its rows with the same statement matcher the CSV import uses, and write the
# deltas as actionable suggestions the companion shows without opening a
# speech bubble. A clean check writes an empty suggestion list.
sub accessibility_ledger_check {
	my ($arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	my $package = $arg->{'package'} || 'ca.libro.android';
	my $text = $arg->{'text'};
	my $snapshot_at = $arg->{'snapshot_at'};
	unless (defined $text && length $text) {
		if (&subs::device_setter() ne 'mobile' && &subs::accessibility_linux_supported()) {
			my %lopts = ( app_mode => 'ledger' );
			$lopts{'package'} = $package if length $package && $package ne 'ca.libro.android';
			my $linux = &subs::accessibility_linux_snapshot(\%lopts);
			return { ok => 0, error => $linux->{'error'} || 'Linux accessibility service did not answer' } unless $linux->{'ok'};
			return { ok => 0, error => (($package =~ /^ca\.libro(?:\.|$)/i) ? 'No Libro screen snapshot yet.' : 'No screen snapshot yet.') } unless length($linux->{'text'} || '');
			$text = $linux->{'text'};
			$snapshot_at = $linux->{'at'} unless defined $snapshot_at;
			$package = $linux->{'package'} if defined $linux->{'package'} && length $linux->{'package'};
		}
		else {
			# A manual check reads the screen as it is now: context captures a
			# fresh frame from the topmost app window (skipping the companion
			# overlay itself), while the snapshot call only returns the newest
			# ring frame, which can be days old if the list never scrolled.
			my $probe = &subs::accessibility_bridge_call('accessibility.context', { package => $package, capture_text => 1 }, 8);
			if (ref $probe eq 'HASH' && $probe->{'ok'} && ref $probe->{'result'} eq 'HASH'
				&& length($probe->{'result'}->{'text'} || '')
				&& (!length($probe->{'result'}->{'package'} || '') || !length($package) || ($probe->{'result'}->{'package'} || '') eq $package)) {
				$text = $probe->{'result'}->{'text'};
				$snapshot_at = ($probe->{'result'}->{'captured_at'} || &subs::rightNow()) unless defined $snapshot_at;
				$package = $probe->{'result'}->{'package'} if length($probe->{'result'}->{'package'} || '');
			}
			unless (defined $text && length $text) {
				my $bridge = &subs::accessibility_bridge_call('accessibility.snapshot', { package => $package, mode => 'ledger' }, 5);
				return { ok => 0, error => $bridge->{'error'} || 'Android bridge did not answer' } unless $bridge->{'ok'};
				my $snap = ref $bridge->{'result'} eq 'HASH' ? $bridge->{'result'}->{'snapshot'} : undef;
				my $bridge_libro = ($package =~ /^ca\.libro(?:\.|$)/i) ? 1 : 0;
				return { ok => 0, error => ($bridge_libro ? 'No Libro screen snapshot yet.' : 'No screen snapshot yet.') }
					unless ref $snap eq 'HASH' && length($snap->{'text'} || '');
				$text = $snap->{'text'};
				$snapshot_at = $snap->{'at'} unless defined $snapshot_at;
				$package = $snap->{'package'} if defined $snap->{'package'} && length $snap->{'package'};
			}
		}
	}
	my $account_arg = $arg->{'account'} || '';
	my $account_key = lc($account_arg);
	my $use_libro = ($package =~ /^ca\.libro(?:\.|$)/i ? 1 : 0)
		|| ($account_key eq lc('libro_chequing') ? 1 : 0);
	my $use_koho = ($package =~ /^ca\.koho(?:\.|$)/i ? 1 : 0)
		|| ($account_key eq lc('koho') ? 1 : 0);
	my $cfg = &subs::accessibility_for(&subs::signatorial_designer());
	my ($entry) = grep { ref $_ eq 'HASH' && ($_->{'package'} || '') eq $package } @{ $cfg->{'apps'} || [] };
	$entry ||= { package => $package, label => ($use_libro ? 'Libro' : ($use_koho ? 'Koho' : $package)), mode => 'ledger' };
	my ($lines, $file_balance) = $use_libro
		? &subs::accessibility_libro_lines($text)
		: $use_koho
			? &subs::accessibility_koho_lines($text)
			: &subs::accessibility_generic_lines($text);
	unless (ref $lines eq 'ARRAY' && scalar @{$lines}) {
		return { ok => 0, error => ($use_libro
			? 'No dated transaction lines were found on the Libro screen.'
			: $use_koho
				? 'No dated transaction lines were found on the Koho screen.'
				: 'No dated transaction lines were found on the screen.') };
	}
	my $account = $arg->{'account'} || &subs::accessibility_account_for($entry);
	return { ok => 0, error => 'No ledger account matches this app.' } unless defined $account && length $account;
	my $screen_name = $use_libro ? 'Libro' : ($use_koho ? ($entry->{'label'} || 'Koho') : ($entry->{'label'} || $entry->{'package'} || 'screen'));
	my $source_label = $use_libro ? 'libro-screen' : ($use_koho ? 'koho-screen' : 'screen');
	my $result = &bank_reconcile_result($account, $lines, $source_label, $file_balance, undef, undef);
	my $now = &subs::rightNow();
	my @suggestions;
	my $reviewed = &bank_reviewed_read;
	foreach my $line ( @{ $result->{'lines'} || [] } ) {
		next if $line->{'match'} || $line->{'settled'} || $line->{'covered'};
		my $amount = defined $line->{'record_amount'} ? $line->{'record_amount'} + 0 : ($line->{'amount'} || 0) + 0;
		next if abs($amount) < 0.005;
		my $fingerprint = &subs::md5_sum(join '|', $account, $line->{'timestamp'} || 0, $line->{'description'} || '', $amount);
		next if $reviewed->{$fingerprint};
		my $movement = $line->{'movement'} || ($amount < 0 ? 'expense' : 'income');
		my $date = &bank_line_date($line->{'timestamp'});
		if ($line->{'near_match'}) {
			my $near_row = $line->{'near_match'};
			my $old_amount = ($near_row->{'total'} || 0) + 0;
			my $new_amount = ($line->{'amount'} || 0) + 0;
			my $recorded_date = &bank_line_date($near_row->{'timestamp'});
			my $is_flipped = (($line->{'near_kind'} || '') eq 'flipped') ? 1 : 0;
			my $title = substr(($is_flipped ? 'Sign differs: ' : 'Amount settled: ') . ($line->{'description'} || ''), 0, 180);
			my $detail = $is_flipped
				? sprintf('%s · screen %s%.2f · recorded %s %s%.2f · same amount, opposite sign',
					$date, ($new_amount < 0 ? '-' : '+'), abs($new_amount),
					$recorded_date, ($old_amount < 0 ? '-' : '+'), abs($old_amount))
				: sprintf('%s · settled %s%.2f · recorded %s %s%.2f%s',
					$date, ($new_amount < 0 ? '-' : '+'), abs($new_amount),
					$recorded_date, ($old_amount < 0 ? '-' : '+'), abs($old_amount),
					(($line->{'near_kind'} || '') eq 'sequence' ? ' · same place in the list' : ''));
			my $actions = $is_flipped
				? [ { id => 'mark', label => 'Mark reconciled' }, { id => 'dismiss', label => 'Dismiss' } ]
				: [ { id => 'update', label => 'Update amount' }, { id => 'record', label => 'Record' }, { id => 'dismiss', label => 'Dismiss' } ];
			push @suggestions, {
				id       => 'upd:' . &subs::md5_sum(join '|', $account, $near_row->{'uuid'} || '', $new_amount, $old_amount),
				kind     => 'update_line',
				package  => $package,
				account  => $account,
				title    => $title,
				detail   => $detail,
				amount   => $new_amount,
				old_amount => $old_amount,
				movement => $movement,
				timestamp => $line->{'timestamp'} || 0,
				date     => $date,
				recorded_timestamp => ($near_row->{'timestamp'} || 0) + 0,
				recorded_date => $recorded_date,
				flipped  => $is_flipped ? 1 : 0,
				line     => {
					uuid            => $near_row->{'uuid'} || '',
					old_amount      => $old_amount,
					timestamp       => $line->{'timestamp'} || 0,
					recorded_timestamp => ($near_row->{'timestamp'} || 0) + 0,
					description     => $line->{'description'} || '',
					amount          => $new_amount,
					movement        => $movement,
					app_default     => $line->{'app_default'} || $account,
					suggested_app    => $line->{'suggested_app'} || '',
					suggested_vendor => $line->{'suggested_vendor'} || '',
					suggested_item   => $line->{'suggested_item'} || '',
				},
				actions  => $actions,
			};
			next;
		}
		my $id = 'rec:' . &subs::md5_sum(join '|', $account, $line->{'timestamp'} || 0, $line->{'description'} || '', $amount);
		my $split_note = '';
		if (defined $line->{'principal_amount'} && defined $line->{'fee_amount'}) {
			$split_note = sprintf(' · %s%.2f + %s%.2f fee',
				(($line->{'principal_amount'} || 0) < 0 ? '-' : '+'), abs($line->{'principal_amount'} + 0),
				(($line->{'fee_amount'} || 0) < 0 ? '-' : '+'), abs($line->{'fee_amount'} + 0));
		}
		my $detail = sprintf('%s · %s%.2f%s%s', $date,
			($movement eq 'income' ? '+' : '-'), abs($amount),
			$split_note,
			(length($line->{'suggested_app'} || '') ? ' · app ' . $line->{'suggested_app'} : ''));
		my $what = $movement eq 'transfer' ? 'transfer' : ($amount < 0 ? 'expense' : 'income');
		my $title = 'Record ' . $what . ': ' . ($line->{'description'} || '');
		$title = substr($title, 0, 180);
		push @suggestions, {
			id       => $id,
			kind     => 'record_line',
			package  => $package,
			account  => $account,
			title    => $title,
			detail   => $detail,
			amount   => $amount,
			movement => $movement,
			timestamp => $line->{'timestamp'} || 0,
			date     => $date,
			line     => {
				timestamp   => $line->{'timestamp'} || 0,
				description => $line->{'description'} || '',
				amount      => $amount,
				movement    => $movement,
				app_default => $line->{'app_default'} || $account,
				suggested_app    => $line->{'suggested_app'} || '',
				suggested_vendor => $line->{'suggested_vendor'} || '',
				suggested_item   => $line->{'suggested_item'} || '',
				(defined $line->{'principal_amount'} ? (principal_amount => $line->{'principal_amount'}) : ()),
				(defined $line->{'fee_amount'} ? (fee_amount => $line->{'fee_amount'}) : ()),
				(($line->{'counterpart'} && defined $line->{'counterpart'}->{'account'}) ? (to_account => $line->{'counterpart'}->{'account'}) : ()),
			},
			actions  => [ { id => 'record', label => 'Record' }, { id => 'dismiss', label => 'Dismiss' } ],
		};
	}
	# Rows the screen does not show are mostly older scrolling in one viewport,
	# so they are counted rather than listed. When the closing balance disagrees,
	# though, a row inside the on-screen date span that is still only on the
	# ledger is what the person needs to see: name it so they can move it to the
	# account it was actually paid from, or dismiss it.
	my $outstanding = ref $result->{'outstanding'} eq 'ARRAY' ? $result->{'outstanding'} : [];
	my $ledger_only_count = scalar @{$outstanding};
	my $delta_defined = $result->{'delta_defined'} ? 1 : 0;
	my $delta = $delta_defined && defined $result->{'delta'} ? 0 + sprintf('%.2f', $result->{'delta'}) : undef;
	my $ledger_balance = 0 + sprintf('%.2f', $result->{'ledger_balance'} || 0);
	my $balance_fp = ($delta_defined && defined $delta)
		? &subs::md5_sum(join '|', 'balance_delta', $account, sprintf('%.2f', $delta), sprintf('%.2f', defined $file_balance ? $file_balance : 0))
		: '';
	if ($delta_defined && defined $delta && abs($delta) >= 0.005) {
		my $account_key = &subs::unformat_name($account || '');
		$account_key = $account unless length $account_key;
		my (@move_accounts, %seen_move);
		foreach my $other ( @{ ref $result->{'accounts'} eq 'ARRAY' ? $result->{'accounts'} : [] } ) {
			next unless defined $other && !ref $other && length $other;
			my $key = &subs::unformat_name($other);
			$key = $other unless length $key;
			next if $key eq $account_key || $seen_move{$key}++;
			push @move_accounts, $key;
		}
		my $anchor_ts = (defined $result->{'last_inventory_time'} && $result->{'last_inventory_time'} =~ /^\d+$/) ? $result->{'last_inventory_time'} + 0 : undef;
		my $shown = 0;
		foreach my $row ( sort { (($b->{'timestamp'} || 0) + 0) <=> (($a->{'timestamp'} || 0) + 0) } grep { ref $_ eq 'HASH' } @{$outstanding} ) {
			last if $shown >= 6;
			next if defined $anchor_ts && (($row->{'timestamp'} || 0) + 0) <= $anchor_ts;
			my $total = ($row->{'total'} || 0) + 0;
			next if abs($total) < 0.005;
			my $fp = &subs::md5_sum(join '|', 'ledger_only', $account, $row->{'uuid'} || '', $total, ($row->{'timestamp'} || 0) + 0);
			next if $reviewed->{$fp};
			my $date = &bank_line_date($row->{'timestamp'});
			my $label = $row->{'vendor'} || $row->{'item'} || $row->{'app'} || 'recorded row';
			$label = &subs::format_name($label) if length $label;
			my @actions = map { { id => 'move', label => &subs::format_name($_), app => $_ } } @move_accounts;
			push @actions, { id => 'dismiss', label => 'Dismiss' };
			push @suggestions, {
				id          => 'led:' . $fp,
				fingerprint => $fp,
				kind        => 'ledger_only',
				package     => $package,
				account     => $account,
				title       => sprintf('Not on %s: %s %s%.2f', $screen_name, $label, ($total < 0 ? '-' : '+'), abs($total)),
				detail      => sprintf('%s · in the ledger, not on the screen%s', $date, (@move_accounts ? ' · move to:' : '')),
				amount      => $total,
				timestamp   => ($row->{'timestamp'} || 0) + 0,
				date        => $date,
				line        => {
					uuid => $row->{'uuid'} || '',
					timestamp => ($row->{'timestamp'} || 0) + 0,
					total => $total,
					account => $account,
					app => $row->{'app'} || '',
					vendor => $row->{'vendor'} || '',
					item => $row->{'item'} || '',
				},
				actions     => \@actions,
			};
			$shown++;
		}
	}
	if ($delta_defined && defined $delta && abs($delta) >= 0.005 && !scalar @suggestions
		&& !($balance_fp && $reviewed->{$balance_fp})) {
		push @suggestions, {
			id          => 'bal:' . $balance_fp,
			fingerprint => $balance_fp,
			kind        => 'balance_delta',
			package     => $package,
			account     => $account,
			title       => sprintf('%s shows $%.2f; ledger is $%.2f', $screen_name, $file_balance || 0, $ledger_balance),
			detail      => sprintf('Difference: $%.2f', $delta),
			actions     => [ { id => 'dismiss', label => 'Dismiss' } ],
		};
	}
	@suggestions = sort { ($b->{'timestamp'} || 0) <=> ($a->{'timestamp'} || 0) } @suggestions;
	my $payload = {
		at                => $now,
		checked_at        => $arg->{'checked_at'} || $now,
		package           => $package,
		account           => $account,
		source            => $arg->{'source'} || $source_label,
		snapshot_at       => defined $snapshot_at ? $snapshot_at + 0 : 0,
		snapshot_date     => &bank_line_date($snapshot_at),
		lines_count       => scalar @{$lines},
		matched_count     => $result->{'matched_count'} || 0,
		near_count        => $result->{'near_count'} || 0,
		ledger_only_count => $ledger_only_count,
		unmatched_count   => $result->{'unmatched_count'} || 0,
		covered_count     => $result->{'covered_count'} || 0,
		delta_defined     => $delta_defined,
		delta             => $delta,
		statement_balance => defined $result->{'statement_balance'} ? $result->{'statement_balance'} : '',
		ledger_balance    => $ledger_balance,
		count             => scalar @suggestions,
		suggestions       => \@suggestions,
	};
	&subs::accessibility_suggestions_write($payload) unless $arg->{'no_write'};
	&subs::log_writer('accessibility ledger check: account=' . $account
		. ' lines=' . scalar(@{$lines})
		. ' matched=' . ($result->{'matched_count'} || 0)
		. ' suggestions=' . scalar(@suggestions)
		. (defined $delta ? sprintf(' delta=%.2f', $delta) : ''));
	return { ok => 1, %{$payload} };
}

# Apply one suggestion's action: Record writes the missing ledger row through
# the same reconcile writer (no anchor), Dismiss drops it. Returns the updated
# suggestion payload so the companion list can redraw immediately.
sub accessibility_suggestions_act {
	my ($id, $op, $arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	$id = '' unless defined $id && !ref $id;
	$op = '' unless defined $op && !ref $op;
	my $payload = &subs::accessibility_suggestions_read();
	my @suggestions = @{ ref $payload->{'suggestions'} eq 'ARRAY' ? $payload->{'suggestions'} : [] };
	my ($found) = grep { ref $_ eq 'HASH' && (($_->{'id'} || '') eq $id) } @suggestions;
	unless ($found) { return { ok => 0, error => 'That suggestion is no longer current.' }; }
	my $kind = $found->{'kind'} || '';
	my $recorded = 0;
	my $remove = 1;
	my %extra;
	if ($op eq 'mark') {
		unless ($kind eq 'update_line') {
			return { ok => 0, error => 'That suggestion cannot be marked reconciled.' };
		}
		my $line = ref $found->{'line'} eq 'HASH' ? $found->{'line'} : {};
		my $res = &bank_transaction_mark_reconciled($line->{'uuid'} || '', $payload->{'source'} || 'companion');
		return { ok => 0, error => $res->{'error'} || 'The recorded transaction could not be marked.', suggestions => $payload } unless $res->{'ok'};
		$extra{'marked'} = 1;
		$extra{'uuid'} = $res->{'uuid'};
	}
	elsif ($op eq 'update') {
		unless ($kind eq 'update_line') {
			return { ok => 0, error => 'That suggestion cannot be updated.' };
		}
		my $line = ref $found->{'line'} eq 'HASH' ? $found->{'line'} : {};
		my $account = $found->{'account'} || $payload->{'account'} || '';
		my $amount = defined $line->{'amount'} ? $line->{'amount'} + 0 : ($found->{'amount'} || 0) + 0;
		my $res = &bank_transaction_amount_update($line->{'uuid'} || '', $amount, $payload->{'source'} || 'companion');
		return { ok => 0, error => $res->{'error'} || 'The recorded amount could not be updated.', suggestions => $payload } unless $res->{'ok'};
		$extra{'updated'} = 1;
		$extra{'uuid'} = $res->{'uuid'};
		$extra{'old_total'} = $res->{'old_total'};
	}
	elsif ($op eq 'record') {
		unless ($kind eq 'record_line' || $kind eq 'update_line') {
			return { ok => 0, error => 'That suggestion cannot be recorded.' };
		}
		my $line = ref $found->{'line'} eq 'HASH' ? $found->{'line'} : {};
		my $account = $found->{'account'} || $payload->{'account'} || '';
		my $app = &subs::unformat_name($line->{'suggested_app'} || $line->{'app_default'} || $account);
		$app = $account unless length $app;
		my $description = $line->{'description'} || '';
		my $vendor = &subs::unformat_name($line->{'suggested_vendor'} || $description);
		my $item = &subs::unformat_name($line->{'suggested_item'} || $description);
		my $amount = defined $line->{'amount'} ? $line->{'amount'} + 0 : ($found->{'amount'} || 0) + 0;
		my $movement = $line->{'movement'} || $found->{'movement'} || ($amount < 0 ? 'expense' : 'income');
		my %record = (
			action      => 'record',
			timestamp   => $line->{'timestamp'} || &subs::rightNow(),
			description => $description,
			amount      => $amount,
			record_amount => $amount,
			movement    => $movement,
			app         => $app,
			vendor      => $vendor,
			item        => $item,
		);
		foreach my $extra (qw(principal_amount fee_amount to_account)) {
			next unless defined $line->{$extra} && !ref $line->{$extra} && length $line->{$extra};
			$record{$extra} = $line->{$extra};
		}
		my $apply = &budget_reconcile_apply($account, undef, undef, [ \%record ]);
		$recorded = ref $apply eq 'HASH' ? ($apply->{'recorded'} || 0) : 0;
	}
	elsif ($kind eq 'selection') {
		if ($op eq 'note' || $op eq 'save_app') {
			my $app = $arg->{'app'};
			$app = $found->{'app'} if ($op eq 'save_app' && (!defined $app || !length $app));
			$app = '' if $op eq 'note' && !defined $app;
			my $res = &accessibility_selection_act($op, {
				text => $found->{'text'},
				app  => $app,
				to   => $arg->{'to'},
				id   => $id,
			});
			return { %{$res}, suggestions => $payload } unless $res->{'ok'};
			$extra{'saved'} = 1;
			$extra{'note_uuid'} = $res->{'note_uuid'} if defined $res->{'note_uuid'};
			$extra{'appt_uuid'} = $res->{'appt_uuid'} if defined $res->{'appt_uuid'};
		}
		elsif ($op eq 'translate' || $op eq 'speak') {
			my $res = &accessibility_selection_act($op, {
				text => $found->{'text'},
				to   => $arg->{'to'},
				voice => $arg->{'voice'},
				id   => $id,
			});
			return { %{$res}, suggestions => $payload } unless $res->{'ok'};
			$extra{'translated'} = 1 if $op eq 'translate';
			$extra{'spoke'} = 1 if $op eq 'speak';
			$extra{'translation'} = $res->{'translation'} if defined $res->{'translation'};
			$extra{'to'} = $res->{'to'} if defined $res->{'to'};
			$remove = 0;
		}
		elsif ($op ne 'dismiss') {
			return { ok => 0, error => 'Unknown suggestion action.' };
		}
	}
	elsif ($kind eq 'transcript') {
		if ($op eq 'save_note' || $op eq 'save_app') {
			my $app = $op eq 'save_note' ? 'notes' : ($arg->{'app'} // $found->{'app'} // '');
			my $res = &accessibility_transcript_save({
				package => $found->{'package'},
				app     => $app,
				text    => (defined $arg->{'text'} && length $arg->{'text'}) ? $arg->{'text'} : $found->{'text'},
				id      => $id,
			});
			return { %{$res}, suggestions => $payload } unless $res->{'ok'};
			$extra{'saved'} = 1;
			$extra{'note_uuid'} = $res->{'note_uuid'} if defined $res->{'note_uuid'};
			$extra{'appt_uuid'} = $res->{'appt_uuid'} if defined $res->{'appt_uuid'};
		}
		elsif ($op ne 'dismiss') {
			return { ok => 0, error => 'Unknown suggestion action.' };
		}
	}
	elsif ($kind eq 'ledger_only') {
		if ($op eq 'move') {
			my $line = ref $found->{'line'} eq 'HASH' ? $found->{'line'} : {};
			my $target = (defined $arg->{'app'} && !ref $arg->{'app'}) ? $arg->{'app'} : '';
			my $res = &bank_transaction_account_update($line->{'uuid'} || '', $target, $payload->{'source'} || 'companion');
			return { ok => 0, error => $res->{'error'} || 'The recorded transaction could not be moved.', suggestions => $payload } unless $res->{'ok'};
			$extra{'moved'} = 1;
			$extra{'uuid'} = $res->{'uuid'};
			$extra{'account'} = $res->{'account'};
		}
		elsif ($op ne 'dismiss') {
			return { ok => 0, error => 'Unknown suggestion action.' };
		}
	}
	elsif ($op ne 'dismiss') {
		return { ok => 0, error => 'Unknown suggestion action.' };
	}
	if ($remove) {
		if ($kind eq 'record_line' || $kind eq 'update_line') {
			my $sline = ref $found->{'line'} eq 'HASH' ? $found->{'line'} : {};
			my $saccount = $found->{'account'} || $payload->{'account'} || '';
			my $samount = defined $sline->{'amount'} ? $sline->{'amount'} + 0 : ($found->{'amount'} || 0) + 0;
			my $fingerprint = &subs::md5_sum(join '|', $saccount, $sline->{'timestamp'} || 0, $sline->{'description'} || '', $samount);
			&bank_reviewed_add($fingerprint);
		}
		elsif ($kind eq 'ledger_only' || $kind eq 'balance_delta') {
			my $fingerprint = $found->{'fingerprint'} || '';
			&bank_reviewed_add($fingerprint) if length $fingerprint;
			# dismissing the row that explained a balance difference also settles
			# the generic difference card for this figure
			if ($kind eq 'ledger_only' && $op eq 'dismiss'
				&& $payload->{'delta_defined'} && abs(($payload->{'delta'} || 0) + 0) >= 0.005) {
				my $bfp = &subs::md5_sum(join '|', 'balance_delta', $payload->{'account'} || '',
					sprintf('%.2f', $payload->{'delta'} || 0),
					sprintf('%.2f', $payload->{'statement_balance'} || 0));
				&bank_reviewed_add($bfp);
			}
		}
		@suggestions = grep { ref $_ eq 'HASH' && (($_->{'id'} || '') ne $id) } @suggestions;
	}
	$payload->{'suggestions'} = \@suggestions;
	$payload->{'count'} = scalar @suggestions;
	$payload->{'at'} = &subs::rightNow();
	&subs::accessibility_suggestions_write($payload) if $remove;
	&subs::budget_live_push($payload->{'account'} || '')
		if $extra{'marked'} || $extra{'updated'} || $extra{'moved'};
	return { ok => 1, recorded => $recorded, dismissed => ($op eq 'dismiss' ? 1 : 0), %extra, suggestions => $payload };
}

# Write the decisions of a reconciliation: each line left on Record becomes a
# transaction, then the statement's closing balance becomes the account's newest
# inventory anchor. Nothing is read back from the browser to decide this, so the
# same routine can run on a copy of the database in a test.
sub budget_reconcile_apply {
	my ($account,$statement_end,$ending,$lines) = @_;
	$lines = [] unless ref $lines eq 'ARRAY';
	my $currency = &subs::setting_grabber({ app => $account, setting => 'currency', benign => 1 });
	$currency = &subs::setting_grabber({ app => 'misc', setting => 'currency', benign => 1 }) unless defined $currency && length $currency;
	my $server_time = &subs::rightNow();
	my $recorded = 0;
	my $updated = 0;
	my $marked = 0;
	my @update_errors;
	# One money move: the appointment and the ledger row the Budget reads.
	my $write_leg = sub {
		my ($line, $movement, $leg) = @_;
		my $row = {
			app => $leg->{'app'},
			timestamp => $line->{'timestamp'},
			type => 'transaction',
			movement => $movement,
			account => $leg->{'account'},
			amount => $leg->{'amount'},
			total => $leg->{'amount'},
			item => $leg->{'item'},
			vendor => $leg->{'vendor'},
			uuid => $leg->{'uuid'},
			source_uuid => $leg->{'source_uuid'},
			server_time => $server_time,
			data => encode_json({ reconciled => { at => $server_time, amount => $leg->{'amount'} + 0, source => 'reconcile' } }),
			currency => $currency
		};
		&subs::db_insert('appointments', $row);
		&subs::warehouse_money_mirror($row);
		$recorded++;
	};
	my @setting_accounts = map { $_->{'app'} } @{ &subs::db_query('select distinct(app) from settings where (setting=? or setting=?) and value=?', 'pos', 'mab', 'account')->hashes || [] };
	my @warehouse_accounts = map { $_->{'account'} } @{ &subs::db_query("select distinct account from warehouse where kind='money' and account is not null and account != ''")->hashes || [] };
	my %known_account = map { $_ => 1 } ( @setting_accounts, @warehouse_accounts );
	foreach my $line ( @{$lines} ) {
		if (($line->{'action'} || '') eq 'mark') {
			my $uuid = $line->{'near_match_uuid'} || $line->{'match_uuid'} || '';
			if (length $uuid) {
				my $res = &bank_transaction_mark_reconciled($uuid, 'reconcile');
				if ($res->{'ok'}) { $marked++;
				} else { push @update_errors, $res->{'error'} || 'mark failed'; }
			}
			next;
		}
		if (($line->{'action'} || '') eq 'update') {
			my $uuid = $line->{'near_match_uuid'} || $line->{'match_uuid'} || '';
			my $amount = (defined $line->{'record_amount'} && $line->{'record_amount'} ne '') ? &bank_amount_value($line->{'record_amount'}) : &bank_amount_value($line->{'amount'});
			if (length $uuid && defined $amount && $amount != 0) {
				my $res = &bank_transaction_amount_update($uuid, $amount, 'reconcile');
				if ($res->{'ok'}) { $updated++;
				} else { push @update_errors, $res->{'error'} || 'update failed'; }
			}
			next;
		}
		next unless (($line->{'action'} || '') eq 'record');
		$line = { %{$line}, timestamp => &bank_reconcile_line_timestamp($line, $server_time) };
		my $amount = (defined $line->{'record_amount'} && $line->{'record_amount'} ne '') ? &bank_amount_value($line->{'record_amount'}) : &bank_amount_value($line->{'amount'});
		next unless defined $amount && $amount != 0;
		my $movement = $line->{'movement'} || ($amount < 0 ? 'expense' : 'income');
		$movement = ($amount < 0 ? 'expense' : 'income') unless $movement eq 'expense' || $movement eq 'income' || $movement eq 'transfer';
		# A lumped e-transfer (Libro writes "including Service Charge of $-1.50")
		# moves the principal between the accounts and charges its fee as an
		# expense of its own. A caller may name the split; when it names only
		# the fee, the principal is what remains of the amount.
		my $fee = (defined $line->{'fee_amount'} && $line->{'fee_amount'} ne '') ? &bank_amount_value($line->{'fee_amount'}) : undef;
		my $principal = (defined $line->{'principal_amount'} && $line->{'principal_amount'} ne '') ? &bank_amount_value($line->{'principal_amount'}) : undef;
		my $split_fee = ($movement eq 'transfer' && defined $fee && $fee != 0) ? -abs($fee) : 0;
		if ($split_fee && !defined $principal) {
			$principal = 0 + sprintf('%.2f', $amount - $split_fee);
		}
		my $transfer_amount = ($split_fee && defined $principal && $principal != 0 && $principal * $amount > 0) ? $principal : $amount;
		my $app = &subs::unformat_name($line->{'app'} || $account);
		$app = $account unless length $app;
		my $item = (defined $line->{'item'} && length $line->{'item'}) ? $line->{'item'} : ($line->{'description'} || 'imported');
		my $base = { app => $app, item => &subs::unformat_name($item), vendor => &subs::unformat_name($line->{'vendor'} || '') };
		if ($movement eq 'transfer') {
			# A transfer recorded on the other account alone is the missing end:
			# write just this leg and link it, so the pair the form would have
			# written is whole and the other account keeps its balance.
			my $other = &subs::db_query("select uuid, account from warehouse where kind='money' and type='transaction' and movement='transfer' and account != ? and abs(cast(total as real) + ?) < 0.005 and abs(cast(timestamp as integer) - cast(? as integer)) <= 3 * 86400000 order by timestamp limit 1", $account, $transfer_amount, $line->{'timestamp'})->hashes->[0];
			my $dest = &subs::unformat_name($line->{'to_account'} || '');
			if ($other) {
				$write_leg->($line, $movement, { %{$base}, account => $account, amount => $transfer_amount, uuid => &subs::random_string_creator(40), source_uuid => $other->{'uuid'} });
			}
			elsif ($dest ne '' && $dest ne $account && $known_account{$dest}) {
				# A brand-new transfer: both ends, one out and one in, exactly as
				# the transaction form records a transfer. One leg alone is what
				# leaves the other account a hundred dollars out.
				my $out_uuid = &subs::random_string_creator(40);
				my $in_uuid = &subs::random_string_creator(40);
				$write_leg->($line, $movement, { %{$base}, account => $account, amount => $transfer_amount, uuid => $out_uuid, source_uuid => $in_uuid });
				$write_leg->($line, $movement, { %{$base}, account => $dest, amount => $transfer_amount * -1, uuid => $in_uuid, source_uuid => $out_uuid });
			}
			else {
				# No other end is known or named; keep the end the statement proves.
				$write_leg->($line, $movement, { %{$base}, account => $account, amount => $transfer_amount, uuid => &subs::random_string_creator(40) });
			}
			if ($split_fee) {
				# The bank's service charge is its own expense, filed under the
				# bank named by the account (libro_chequing -> libro), as the
				# earlier e-transfer fees are.
				my $bank_vendor = $base->{'vendor'};
				if (!length $bank_vendor) {
					$bank_vendor = &subs::unformat_name($account);
					$bank_vendor =~ s/_.*$//;
				}
				$write_leg->($line, 'expense', { app => $app, item => '', vendor => $bank_vendor, account => $account, amount => $split_fee, uuid => &subs::random_string_creator(40) });
			}
		}
		else {
			my $main_uuid = &subs::random_string_creator(40);
			$write_leg->($line, $movement, { %{$base}, account => $account, amount => $amount, uuid => $main_uuid });
			# The transaction form also files the app's vendor and item as their
			# own child rows when the app remembers them. Do the same for a
			# reconciled line, so it lands in the same apps as a hand-recorded one.
			my $app_settings = {};
			my $flag_rows = eval { &subs::db_query("select setting, value from settings where app=? and setting in ('record_item','record_vendor')", $app)->hashes } || [];
			foreach my $row ( @{ $flag_rows } ) {
				my $name = $row->{'setting'} || '';
				$app_settings->{$name} = $row->{'value'} if length $name && (($row->{'value'} || '') eq 'on');
			}
			my $child_type = $movement eq 'income' ? 'sale' : 'purchase';
			if (($app_settings->{'record_vendor'} || '') eq 'on' && length($base->{'vendor'} || '')) {
				my $vendor_app = &subs::unformat_name($base->{'vendor'});
				if (length $vendor_app) {
					&subs::db_insert('appointments', {
						app => $vendor_app, timestamp => $line->{'timestamp'}, type => $child_type,
						movement => $movement, account => $account, amount => $amount, total => $amount,
						item => $base->{'item'}, vendor => '', uuid => &subs::random_string_creator(40),
						source_uuid => $main_uuid, server_time => $server_time, currency => $currency
					});
				}
			}
			if (($app_settings->{'record_item'} || '') eq 'on' && length($base->{'item'} || '')) {
				my @items = grep { length } split /,/, $base->{'item'};
				foreach my $item_name ( @items ) {
					my $item_app = &subs::unformat_name($item_name);
					next unless length $item_app;
					my $share = scalar @items ? $amount / scalar @items : $amount;
					&subs::db_insert('appointments', {
						app => $item_app, timestamp => $line->{'timestamp'}, type => $child_type,
						account => $account, amount => $share, total => $share,
						vendor => $base->{'vendor'}, item => '', uuid => &subs::random_string_creator(40),
						source_uuid => $main_uuid, server_time => $server_time, currency => $currency
					});
				}
			}
		}
	}
	my $anchored = 0;
	my $balance = &bank_amount_value($ending);
	if (defined $balance && defined $statement_end && $statement_end =~ /[0-9]/) {
		# a statement that closes today ends at midnight tonight; the anchor is
		# written no later than now so it is the balance the panel reads at once
		my $anchor_time = $statement_end + 0;
		$anchor_time = $server_time if $anchor_time > $server_time;
		my $uuid = &subs::random_string_creator(40);
		my $row = {
			app => $account,
			timestamp => $anchor_time,
			type => 'transaction',
			movement => 'inventory',
			account => $account,
			amount => $balance,
			total => $balance,
			uuid => $uuid,
			server_time => $server_time,
			currency => $currency
		};
		&subs::db_insert('appointments', $row);
		# the warehouse keeps the anchor beside it, as the transaction form does
		&subs::db_insert('warehouse', {
			kind => 'inventory',
			type => 'transaction',
			movement => 'inventory',
			app => $account,
			account => $account,
			item => $account,
			quantity => $balance,
			amount => $balance,
			total => $balance,
			uuid => &subs::random_string_creator(40),
			app_uuid => $uuid,
			timestamp => $anchor_time,
			server_time => $server_time
		});
		$anchored = 1;
	}
	foreach my $circumstance ( keys %{$gb::budget_modes} ) {
		&subs::cache_delete({ app => $account, context => 'budget', subcontext => $circumstance });
	}
	&subs::cache_delete({ app => $account, context => 'template' });
	&subs::budget_live_push($account);
	return { recorded => $recorded, updated => $updated, marked => $marked, update_errors => \@update_errors, anchored => $anchored, balance => &bank_ledger_balance($account, &subs::rightNow()) };
}

# --- Financial statements --------------------------------------------------
# The cash-basis statements read the same ledger the Budget view does: each
# account's money moves (type='transaction'), grouped by the app that carries
# the category. Nothing here writes.
sub accounting_moves {
	my ($accounts,$from,$to) = @_;
	my @rows;
	foreach my $a ( @{$accounts} ) {
		next unless defined $a && length $a;
		push @rows, @{ &subs::db_query("select * from warehouse where kind='money' and type='transaction' and movement != 'inventory' and account=? and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer) order by timestamp", $a, $from, $to)->hashes || [] };
	}
	return \@rows;
}

# Open invoices (not quotes) at a moment, with the balance and the age of each.
# There is no due date on an invoice, so the age is counted from the day it was
# written; the screen says so.
sub accounting_receivables {
	my $to = shift;
	my $returner = { rows => [], total => 0, count => 0, buckets => { current => 0, '31_60' => 0, '61_90' => 0, 'over_90' => 0 } };
	my $rows = &subs::db_query("select * from appointments where type='invoice' and cast(timestamp as integer) <= cast(? as integer) order by timestamp", $to)->hashes || [];
	foreach my $doc ( @{$rows} ) {
		my $data = eval { decode_json $doc->{'data'} } || {};
		my $numbers = $data->{'numbers'} || {};
		my $paid = 0;
		foreach my $p ( @{$data->{'payments'} || []} ) {
			$paid += (($p->{'amount'} || 0) + 0);
		}
		my $balance = defined $numbers->{'balance'} ? ($numbers->{'balance'} + 0) : (($numbers->{'total'} || 0) + 0) - $paid;
		next if $balance <= 0.005;
		my $issued = ($doc->{'timestamp'} || 0) + 0;
		my $age = int(($to - $issued) / 86400000);
		$age = 0 if $age < 0;
		my $bucket = $age <= 30 ? 'current' : $age <= 60 ? '31_60' : $age <= 90 ? '61_90' : 'over_90';
		$returner->{'total'} += $balance;
		$returner->{'buckets'}->{$bucket} += $balance;
		$returner->{'count'}++;
		push @{$returner->{'rows'}}, {
			app => $doc->{'app'},
			uuid => $doc->{'uuid'},
			id => $data->{'id'},
			timestamp => $issued,
			age => $age,
			bucket => $bucket,
			total => ($numbers->{'total'} || 0) + 0,
			paid => $paid,
			balance => $balance
		};
	}
	@{$returner->{'rows'}} = sort { $b->{'age'} <=> $a->{'age'} } @{$returner->{'rows'}};
	return $returner;
}


# --- Accessibility selection and transcript actions -------------------------
# Save text through the Notes app's own route actions: action_24950 creates the
# note row, and action_24989 turns that note into a note-type appointment in a
# chosen app when an app other than notes is named. The bridge only passes
# params and captures the JSON each action renders.
sub accessibility_save_text {
	my ($text, $app, $c) = @_;
	$text = &subs::accessibility_selection_text($text);
	return { ok => 0, error => 'Nothing is selected.' } unless length $text;
	require JawnOS::AccessibilityBridge unless defined &JawnOS::AccessibilityBridge::call_action;
	my $note = eval {
		JawnOS::AccessibilityBridge->call_action('action_24950', { text => $text, category => '', status => '' });
	} || {};
	return { ok => 0, error => 'The note could not be saved.' }
		unless ref $note eq 'HASH' && length($note->{'uuid'} || '');
	my $uuid = $note->{'uuid'};
	my $out = { ok => 1, uuid => $uuid, note_uuid => $uuid, app => 'notes', text => $text };
	my $target = defined $app && !ref $app ? $app : '';
	$target =~ s/^\s+|\s+$//g;
	if (length $target && lc($target) ne 'notes') {
		my $app_name = &subs::unformat_name($target);
		my $appt = eval {
			JawnOS::AccessibilityBridge->call_action('action_24989', { uuid => $uuid, app => $app_name, appt_uuid => '' });
		} || {};
		if (ref $appt eq 'HASH' && length($appt->{'uuid'} || '')) {
			$out->{'app'} = $app_name;
			$out->{'appt_uuid'} = $appt->{'uuid'};
			$out->{'appointment_created'} = $appt->{'created'} ? 1 : 0;
		}
		else {
			$out->{'ok'} = 0;
			$out->{'app'} = $app_name;
			$out->{'error'} = 'The note was saved, but the appointment could not be created.';
		}
	}
	return $out;
}

# Read the latest snapshot for a tracked selection app. A caller may name a
# package or let the first tracked selection app answer.
sub accessibility_selection_snapshot {
	my ($arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	my $package = $arg->{'package'} || '';
	my $cfg = eval { &subs::accessibility_for(&subs::signatorial_designer()) } || {};
	my @apps = grep { ref $_ eq 'HASH' && length($_->{'package'} || '') } @{ $cfg->{'apps'} || [] };
	my ($entry) = grep { ($_->{'package'} || '') eq $package } @apps;
	if (!length $package) {
		($entry) = grep { ($_->{'mode'} || '') eq 'selection' } @apps;
		$package = $entry->{'package'} if $entry;
		$entry ||= { package => $package, label => $package, mode => 'selection' };
	}
	return { ok => 0, error => 'No selection app is tracked.' } unless length $package;
	my $bridge = &subs::accessibility_bridge_call('accessibility.snapshot', { package => $package, mode => 'selection' }, 5);
	return { ok => 0, error => $bridge->{'error'} || 'Android bridge did not answer' } unless $bridge->{'ok'};
	my $snap = ref $bridge->{'result'} eq 'HASH' ? $bridge->{'result'}->{'snapshot'} : undef;
	return { ok => 0, error => 'No selection snapshot yet.' }
		unless ref $snap eq 'HASH' && length($snap->{'text'} || '');
	my $snap_pkg = (defined $snap->{'package'} && length $snap->{'package'}) ? $snap->{'package'} : $package;
	$entry ||= { package => $snap_pkg, label => ($snap->{'label'} || $snap_pkg), mode => 'selection' };
	return {
		ok          => 1,
		text        => $snap->{'text'},
		package     => $snap_pkg,
		label       => ($snap->{'label'} || $entry->{'label'} || $snap_pkg),
		snapshot_at => (($snap->{'at'} || 0) + 0),
		entry       => $entry,
	};
}

# Act on selected/picked text. Read-only until called: note/save_app saves it
# through the Notes routes, translate asks the existing on-demand translator,
# speak uses the existing speech helper. The text may be supplied (tests or a
# caller that already holds it) or read from the tracked app's latest snapshot.
sub accessibility_selection_act {
	my ($op, $arg) = @_;
	$op = '' unless defined $op && !ref $op;
	$arg = {} unless ref $arg eq 'HASH';
	my $text = $arg->{'text'};
	my $package = $arg->{'package'} || '';
	if (!defined $text || !length $text) {
		my $snap = &accessibility_selection_snapshot({ package => $package });
		return $snap unless $snap->{'ok'};
		$text = $snap->{'text'};
		$package = $snap->{'package'} unless length $package;
	}
	$text = &subs::accessibility_selection_text($text);
	return { ok => 0, error => 'Nothing is selected.' } unless length $text;
	if ($op eq 'note' || $op eq 'save_app') {
		my $app = defined $arg->{'app'} && !ref $arg->{'app'} ? $arg->{'app'} : '';
		my $res = &accessibility_save_text($text, $app);
		return $res unless $res->{'ok'};
		return { %{$res}, package => $package, selection => $text };
	}
	if ($op eq 'translate') {
		my $to = $arg->{'to'};
		$to = &subs::language() unless defined $to && !ref $to && length $to;
		my $res = eval { &subs::translate_engine({ to => $to, text => $text, any_source => 1 }) } || {};
		return { ok => 0, error => (ref $res eq 'HASH' && $res->{'error'}) ? $res->{'error'} : 'I could not translate that.' }
			unless ref $res eq 'HASH' && $res->{'ok'};
		my $out = $res->{'translation'};
		$out = $res->{'translations'}->{$text}
			if (!defined $out || !length $out) && ref $res->{'translations'} eq 'HASH';
		$out = '' unless defined $out;
		return { ok => 0, error => 'I could not translate that.' } unless length $out;
		my $to_name = $res->{'to'};
		$to_name = (ref $to_name eq 'HASH') ? ($to_name->{'name'} || $to_name->{'code'} || $to) : $to_name;
		return { ok => 1, translation => $out, to => $to_name, package => $package, selection => $text };
	}
	if ($op eq 'speak') {
		my $say_text = length($text) > 4000 ? substr($text, 0, 4000) : $text;
		my $voice = $arg->{'voice'};
		$voice = undef unless defined $voice && !ref $voice && length $voice;
		my $ok = eval { &subs::say_it($say_text, $voice); 1 } ? 1 : 0;
		return { ok => 0, error => 'I could not read that aloud.' } unless $ok;
		return { ok => 1, spoke => 1, chars => length($say_text), package => $package, selection => $text };
	}
	if ($op eq 'dismiss') {
		return { ok => 1, dismissed => 1, package => $package };
	}
	return { ok => 0, error => 'Unknown selection action.' };
}

# Build the quiet companion suggestion for a changed selection snapshot. It is
# only a card with action buttons; nothing is saved, translated or spoken until
# the person presses one (or acts through the Accessibility pill).
sub accessibility_selection_offer {
	my ($arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	my $text = &subs::accessibility_selection_text($arg->{'text'});
	return { ok => 0, error => 'Nothing is selected.' } unless length $text;
	my $package = $arg->{'package'} || '';
	my $entry = ref $arg->{'entry'} eq 'HASH' ? $arg->{'entry'} : {};
	my $label = $arg->{'label'} || $entry->{'label'} || $entry->{'package'} || $package || 'app';
	my $target = &subs::unformat_name($label);
	my $stored = length($text) > 8000 ? substr($text, 0, 8000) : $text;
	my $preview = $stored;
	$preview =~ s/\s+/ /g;
	$preview =~ s/^\s+|\s+$//g;
	$preview = substr($preview, 0, 160) . (length($preview) > 160 ? '…' : '');
	my @actions = ( { id => 'note', label => 'Save to Notes' } );
	push @actions, { id => 'save_app', label => 'Save to app', app => $target }
		if length $target && $target ne 'notes';
	push @actions,
		{ id => 'translate', label => 'Translate' },
		{ id => 'speak', label => 'Read aloud' },
		{ id => 'dismiss', label => 'Dismiss' };
	return {
		ok => 1,
		suggestion => {
			id      => 'sel:' . &subs::md5_sum($package),
			kind    => 'selection',
			package => $package,
			app     => $target,
			label   => $label,
			title   => 'Selection: ' . ($preview || 'selected text'),
			detail  => 'Selected text from ' . $label,
			text    => $stored,
			actions => \@actions,
		},
	};
}

# Ingest one changed snapshot for a transcript app: diff against the last
# snapshot, append only new clean lines to the stored transcript, cap it, and
# offer a save suggestion when lines were added. The state keeps both the last
# raw snapshot and the captured transcript so a later snapshot never duplicates
# lines already captured.
sub accessibility_transcript_ingest {
	my ($arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	my $text = &subs::accessibility_selection_text($arg->{'text'});
	my $package = $arg->{'package'} || '';
	return { ok => 0, error => 'No transcript app is tracked.' } unless length $package;
	return { ok => 0, error => 'No screen text yet.' } unless length $text;
	my $state_key = 'transcript_state_' . &subs::md5_sum($package);
	# A scroll arrives as several viewports in one tick. The caller can carry the
	# state from one to the next and persist it once, instead of reading and
	# rewriting the whole buffer per viewport.
	my $state = ref $arg->{'state'} eq 'HASH' ? $arg->{'state'} : undef;
	unless ($state) {
		my $raw = eval { &subs::setting_grabber({ app => 'accessibility', setting => $state_key }) };
		$state = {};
		if (defined $raw && !ref $raw && length $raw) {
			my $decoded = eval { decode_json($raw) };
			$state = $decoded if ref $decoded eq 'HASH';
		}
	}
	my $prev = (defined $state->{'last'} && !ref $state->{'last'}) ? $state->{'last'} : '';
	my $transcript = (defined $state->{'transcript'} && !ref $state->{'transcript'}) ? $state->{'transcript'} : '';
	my $entry = ref $arg->{'entry'} eq 'HASH' ? $arg->{'entry'} : {};
	my $label = $arg->{'label'} || $entry->{'label'} || $entry->{'package'} || $package;
	my $target = &subs::unformat_name($label);
	my $view = &subs::accessibility_transcript_lines($text, {
		window_title => $arg->{'window_title'},
		label        => $arg->{'label'} || $entry->{'label'},
		package      => $package,
	});
	# A viewport can be above, below or across what is stored. The merge finds
	# the shared run and splices only the lines on the far side of it, so a
	# scroll up lands older messages before the ones already held and a scroll
	# down appends. Appending every unseen line (the old diff) put a scrolled-up
	# message at the end, out of order, and again on the way back down.
	# A save clears the buffer but keeps the last snapshot on purpose: the next
	# viewport must start the buffer with the lines that arrived after that
	# save, not with everything already on screen.
	my $starting_fresh = !length $transcript;
	my $base = $starting_fresh
		? &subs::accessibility_transcript_lines($prev, {
			window_title => $arg->{'window_title'},
			label        => $arg->{'label'} || $entry->{'label'},
			package      => $package,
		})
		: $transcript;
	my $merged = &subs::accessibility_transcript_merge($base, $view, {
		max_lines => 400,
		max_chars => 8000,
	});
	$transcript = $starting_fresh
		? join("\n", @{ $merged->{'added'} || [] })
		: ($merged->{'transcript'} // $transcript);
	my @new = @{ $merged->{'added'} || [] };
	my $added = scalar @new;
	my $now = eval { &subs::rightNow() } || 0;
	$state = {
		last       => substr($text, 0, 20000),
		transcript => $transcript,
		updated_at => $now,
	};
	my $json = eval { encode_json($state) };
	eval { &subs::setting_setter({ app => 'accessibility', setting => $state_key, value => $json }) }
		if defined $json && !$arg->{'defer_write'};
	my $suggestion;
	if ($added && length $transcript) {
		my $preview = join ' / ', @new[0 .. ($#new > 2 ? 2 : $#new)];
		$preview =~ s/\s+/ /g;
		$preview = substr($preview, 0, 160) . (length($preview) > 160 ? '…' : '');
		my @actions = ( { id => 'save_note', label => 'Save transcript to Notes' } );
		push @actions, { id => 'save_app', label => 'Save transcript to app', app => $target }
			if length $target && $target ne 'notes';
		push @actions, { id => 'dismiss', label => 'Dismiss' };
		$suggestion = {
			id          => 'tr:' . &subs::md5_sum($package),
			kind        => 'transcript',
			package     => $package,
			app         => $target,
			label       => $label,
			title       => 'Transcript: ' . $label,
			detail      => $added . ' new ' . ($added == 1 ? 'line' : 'lines') . ($preview ne '' ? ' · ' . $preview : ''),
			text        => $transcript,
			lines_count => scalar(split /\n/, $transcript),
			actions     => \@actions,
		};
	}
	my %out = (
		ok         => 1,
		added      => $added,
		lines      => \@new,
		transcript => $transcript,
		suggestion => $suggestion,
	);
	if ($arg->{'defer_write'}) {
		$out{'state'} = $state;
		$out{'state_key'} = $state_key;
	}
	return \%out;
}

# File a captured messaging conversation into Chat: one mailbox row per message,
# keyed to the person's app (the contact), incoming or sent. Rows already stored
# for the same person with the same text are skipped so saving the same screen
# twice does not duplicate the conversation.
sub accessibility_transcript_to_chat {
	my ($text, $package, $source_app) = @_;
	my $messages = eval { &subs::accessibility_transcript_chat_messages($text) } || [];
	return { ok => 0, count => 0, contacts => [] } unless ref $messages eq 'ARRAY' && scalar @{$messages};
	my $now = eval { &subs::rightNow() } || 0;
	my $suds = eval { &subs::suds_grabber() } || '';
	return { ok => 0, count => 0, contacts => [] } unless defined $suds && length $suds;
	my (%have, %contacts, %existing_by_contact);
	my $added = 0;
	foreach my $m ( @{$messages} ) {
		my $contact = $m->{'contact'} || '';
		next unless length $contact;
		unless (exists $existing_by_contact{$contact}) {
			my $rows = eval { &subs::db_query('select body, ost from mailbox where contact = ? order by rowid desc limit 500', $contact)->hashes } || [];
			my %seen_text;
			foreach my $r ( @{$rows} ) {
				my $plain = eval { &subs::note_decrypter($suds, $r->{'body'}, $r->{'ost'}) } || '';
				$seen_text{lc $plain} = 1 if length $plain;
			}
			$existing_by_contact{$contact} = \%seen_text;
		}
		my $plain = $m->{'text'} || '';
		next unless length $plain;
		my $key = $contact . "\x1f" . lc($plain);
		next if $have{$key}++;
		next if $existing_by_contact{$contact}->{lc $plain};
		my $body = eval { &subs::note_encrypter($suds, $plain) };
		next unless defined $body && length $body;
		my $incoming = $m->{'incoming'} ? 1 : 0;
		my $ok = eval {
			&subs::db_insert('mailbox', {
				uuid         => &subs::random_string_creator(44),
				timestamp    => (($m->{'timestamp'} || $now) + 0),
				server_time  => $now,
				body         => $body,
				app          => ($source_app || ''),
				contact      => $contact,
				status       => ($incoming ? 'inbox' : 'sent'),
				sender       => ($incoming ? $contact : ''),
				manager_file => ($incoming ? ($m->{'conversation'} || $contact) : ''),
				seen         => ($incoming ? 'no' : 'yes'),
				ost          => $now,
			});
			1;
		};
		next unless $ok;
		$added++;
		$contacts{$contact} = $m->{'conversation'} || $contact;
	}
	return { ok => 1, count => $added, contacts => [ keys %contacts ] };
}

# Save the captured transcript (or supplied text) as a note, or as a note plus a
# note-type appointment in a chosen app, through the Notes route actions. A
# captured conversation (messaging lines under a thread header) is filed into
# Chat instead: one message per row under the person's app. Clear the
# transcript buffer but keep the last snapshot so the next screen change only
# adds lines that are genuinely new.
sub accessibility_transcript_save {
	my ($arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	my $package = $arg->{'package'} || '';
	my $text = defined $arg->{'text'} ? &subs::accessibility_selection_text($arg->{'text'}) : '';
	my $state_key = length $package ? ('transcript_state_' . &subs::md5_sum($package)) : '';
	if (!length $text && length $state_key) {
		my $raw = eval { &subs::setting_grabber({ app => 'accessibility', setting => $state_key }) };
		if (defined $raw && !ref $raw && length $raw) {
			my $state = eval { decode_json($raw) };
			$text = &subs::accessibility_selection_text($state->{'transcript'})
				if ref $state eq 'HASH' && defined $state->{'transcript'};
		}
	}
	return { ok => 0, error => 'No transcript has been captured yet.' } unless length $text;
	my $raw_app = (defined $arg->{'app'} && !ref $arg->{'app'}) ? $arg->{'app'} : '';
	my $chat = eval { &accessibility_transcript_to_chat($text, $package, $raw_app) } || {};
	my $res;
	if (ref $chat eq 'HASH' && ($chat->{'count'} || 0) > 0) {
		$res = { ok => 1, app => 'chat', chat_messages => $chat->{'count'}, contacts => ($chat->{'contacts'} || []) };
	}
	else {
		my $app = $raw_app;
		$app = 'notes' unless length $app;
		$res = &accessibility_save_text($text, $app);
		return $res unless $res->{'ok'};
	}
	if (length $state_key) {
		my $raw = eval { &subs::setting_grabber({ app => 'accessibility', setting => $state_key }) };
		my $state = {};
		if (defined $raw && !ref $raw && length $raw) {
			my $decoded = eval { decode_json($raw) };
			$state = $decoded if ref $decoded eq 'HASH';
		}
		$state->{'transcript'} = '';
		$state->{'updated_at'} = eval { &subs::rightNow() } || 0;
		my $json = eval { encode_json($state) };
		eval { &subs::setting_setter({ app => 'accessibility', setting => $state_key, value => $json }) }
			if defined $json;
		my $payload = eval { &subs::accessibility_suggestions_read() } || {};
		if (ref $payload eq 'HASH' && ref $payload->{'suggestions'} eq 'ARRAY') {
			my $id = 'tr:' . &subs::md5_sum($package);
			my @kept = grep { ref $_ eq 'HASH' && (($_->{'id'} || '') ne $id) } @{ $payload->{'suggestions'} };
			if (scalar @kept != scalar @{ $payload->{'suggestions'} }) {
				$payload->{'suggestions'} = \@kept;
				$payload->{'count'} = scalar @kept;
				&subs::accessibility_suggestions_write($payload);
			}
		}
	}
	return { ok => 1, %{$res}, package => $package, transcript => $text };
}

# --- thejawn screen capture save -------------------------------------------
# Save the masked circle crop as an image appointment. A named app files on
# that app's folder/appointment after refusing a hidden or private app; an
# unnamed capture goes to Camera's unclaimed pool with the same seven-day
# warranty a Camera snap gets, so /manager/unclaimed lists it and the claim box
# can file it later. ImageMagick normalizes non-PNG pictures to PNG when it is
# installed; a proper extension/mime is kept when it is not.
sub thejawn_capture_save {
	my ($c, $arg) = @_;
	$arg = {} unless ref $arg eq 'HASH';
	my $raw_image = (defined $arg->{'image'} && !ref $arg->{'image'}) ? $arg->{'image'} . '' : '';
	return { ok => 0, error => 'that snapshot was not readable' } unless $raw_image =~ /\S/;
	my $mime_hint = '';
	if ($raw_image =~ s{^data:(image/[A-Za-z0-9.+-]+);base64,}{}i) {
		$mime_hint = lc $1;
	}
	$raw_image =~ s/\s+//g;
	require MIME::Base64;
	my $bytes = eval { MIME::Base64::decode_base64($raw_image) };
	return { ok => 0, error => 'that snapshot was not readable' }
		unless defined $bytes && length($bytes) >= 100;
	return { ok => 0, error => 'that snapshot is too large' } if length($bytes) > 8 * 1024 * 1024;
	if (length $mime_hint && $mime_hint !~ /^image\/(?:png|jpe?g|webp|gif)$/) {
		return { ok => 0, error => 'that snapshot was not readable' };
	}
	my $fmt = '';
	if ($bytes =~ /^\x89PNG\r\n\x1a\n/s) { $fmt = 'png'; }
	elsif ($bytes =~ /^\xFF\xD8\xFF/s) { $fmt = 'jpeg'; }
	elsif ($bytes =~ /^GIF8[79]a/s) { $fmt = 'gif'; }
	elsif ($bytes =~ /^RIFF.{4}WEBP/s) { $fmt = 'webp'; }
	return { ok => 0, error => 'that snapshot was not readable' } unless length $fmt;

	my $raw_app = (defined $arg->{'app'} && !ref $arg->{'app'}) ? $arg->{'app'} . '' : '';
	$raw_app =~ s/^\s+|\s+$//g;
	my $unnamed = length($raw_app) ? 0 : 1;
	my $app;
	if ($unnamed) {
		$app = 'camera';
	}
	else {
		$app = &subs::unformat_name($raw_app);
		return { ok => 0, error => &subs::ui('That app is not available.') } unless length $app;
		if (&subs::app_hidden_now($app) || &subs::app_private_now($app)) {
			return { ok => 0, error => &subs::ui('That app is not available.') };
		}
	}

	my $out_bytes = $bytes;
	my $out_ext = $fmt eq 'jpeg' ? 'jpg' : $fmt;
	# Only non-PNG pictures need normalizing; PNG is already the house form.
	if ($fmt ne 'png') {
		my $conv = '';
		my $found = `command -v magick 2>/dev/null`;
		$conv = 'magick' if defined $found && $found =~ /\S/;
		unless (length $conv) {
			my $found2 = `command -v convert 2>/dev/null`;
			$conv = 'convert' if defined $found2 && $found2 =~ /\S/;
		}
		if (length $conv) {
			my $dir = tempdir('jawnos-capture-XXXXXX', TMPDIR => 1, CLEANUP => 1);
			if ($dir && -d $dir) {
				my $src = "$dir/in.$out_ext";
				my $png = "$dir/out.png";
				if (open(my $fh, '>:raw', $src)) {
					print $fh $bytes;
					close $fh;
					my $run = eval {
						&subs::subprocessor_command([ $conv, $src, $png ], {
							name => 'capture normalize', stdout => 'capture', stderr => 'stdout', warranty => '20s',
						});
					};
					unless (-s $png || defined $run) { eval { system($conv, $src, $png) }; }
					if (-s $png && open(my $pfh, '<:raw', $png)) {
						local $/;
						my $png_bytes = <$pfh> // '';
						close $pfh;
						if (length $png_bytes) {
							$out_bytes = $png_bytes;
							$out_ext = 'png';
						}
					}
				}
			}
		}
	}

	my $device = &subs::device_setter();
	my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $device });
	$folder = 'Pictures' unless defined $folder && !ref $folder && length $folder;
	my $dir = &subs::home($folder) . '/' . &subs::path_name($app);
	eval { require File::Path; File::Path::make_path($dir) } unless -d $dir;
	return { ok => 0, error => &subs::ui('The capture could not be saved.') } unless -d $dir;
	my $app_path = &subs::path_name($app);
	my $timestamp = &subs::rightNow();
	my $base = $dir . '/' . $app_path . '_' . $timestamp;
	my $filename = $base . '.' . $out_ext;
	my $suffix = 1;
	while (-e $filename && $suffix < 1000) {
		$filename = $base . '_' . $suffix . '.' . $out_ext;
		$suffix++;
	}
	my $out_fh;
	if (!open($out_fh, '>:raw', $filename)) {
		return { ok => 0, error => &subs::ui('The capture could not be saved.') };
	}
	print $out_fh $out_bytes;
	close $out_fh;
	unless (-s $filename) {
		unlink $filename;
		return { ok => 0, error => &subs::ui('The capture could not be saved.') };
	}

	my $server_time = &subs::rightNow();
	my $uuid = &subs::random_string_creator(20);
	my $file_uuid = &subs::random_string_creator(9);
	my $file_row = {
		server_time => $server_time,
		f           => $filename,
		uuid        => $file_uuid,
		type        => 'image',
	};
	my $write = {
		app         => $app,
		type        => 'image',
		timestamp   => $timestamp,
		server_time => $server_time,
		uuid        => $uuid,
		duration    => '1',
		file        => encode_json([ $file_row ]),
	};
	if ($unnamed) {
		$write->{'source'} = 'unclaimed';
		$write->{'warranty'} = &subs::rightNow() + (7 * 24 * 60 * 60 * 1000);
	}
	my $written = eval { &Manager::appointment_writer($c, $write); 1 };
	unless ($written) {
		unlink $filename;
		return { ok => 0, error => &subs::ui('The capture could not be saved.') };
	}
	eval {
		&subs::file_encrypter({
			app       => $app,
			timestamp => $timestamp,
			suds      => &subs::session_suds($c),
		});
	};
	return {
		ok                 => 1,
		app                => $app,
		app_name           => &subs::format_name($app),
		uuid               => $uuid,
		appointment_uuid   => $uuid,
		file               => $filename,
		unclaimed          => $unnamed ? 1 : 0,
	};
}

# Build the context-aware tap card for the companion: label, detail and up to
# four action chips from the tracked accessibility app, website, and selection
# providers. Private/hidden apps and accounts are never offered, and the
# selection words are never echoed in label or detail.
sub thejawn_context_for {
	my ($ctx) = @_;
	$ctx = {} unless ref $ctx eq 'HASH';
	my $clean = sub {
		my ($v, $max) = @_;
		return '' unless defined $v && !ref $v;
		my $s = "$v";
		$s =~ s/\r\n?/\n/g;
		$s =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
		$s =~ s/^\s+|\s+$//g;
		$s = substr($s, 0, $max) if defined $max && $max > 0 && length($s) > $max;
		return $s;
	};
	my $ctx_package = $clean->($ctx->{'package'}, 200);
	my $ctx_label = $clean->($ctx->{'label'}, 200);
	my $ctx_app = $clean->($ctx->{'app'}, 200);
	my $ctx_title = $clean->($ctx->{'title'}, 300);
	my $ctx_view = $clean->($ctx->{'view'}, 200);
	my $ctx_url = $clean->($ctx->{'url'}, 2000);
	my $ctx_selection = $clean->($ctx->{'selection'}, 8000);
	my $ctx_text = $clean->($ctx->{'text'}, 8000);

	my $cfg = eval { &subs::accessibility_for(&subs::signatorial_designer()) } || {};
	my @apps = grep { ref $_ eq 'HASH' && length($_->{'package'} || '') }
		@{ ref $cfg->{'apps'} eq 'ARRAY' ? $cfg->{'apps'} : [] };
	my $match_entry = sub {
		my ($pkg, $label, $app) = @_;
		my $lp = lc($pkg // '');
		my $ll = lc($label // '');
		my $la = lc($app // '');
		my $la_slug = length $la ? lc(&subs::unformat_name($la)) : '';
		foreach my $e ( @apps ) {
			my $ep = lc($e->{'package'} || '');
			my $el = lc(&subs::unformat_name($e->{'label'} || ''));
			return $e if length($lp) && $ep eq $lp;
			return $e if length($ll) && lc($e->{'label'} || '') eq $ll;
			return $e if length($la) && ($ep eq $la || (length($el) && ($el eq $la || $el eq $la_slug)));
		}
		return undef;
	};
	my $entry = $match_entry->($ctx_package, $ctx_label, $ctx_app);
	# A bank app may show its activity in a browser custom tab (Libro opens
	# Chrome Custom Tabs for its web banking). When the active package is a
	# browser, match a tracked ledger app whose label or account appears in the
	# page, and keep the active package so the reconcile check reads this screen.
	if (!$entry && length $ctx_package && $ctx_package =~ /(?:chrome|browser|firefox)/i) {
		my $page = lc join ' ', $ctx_url, $ctx_title, $ctx_text;
		if (length $page) {
			foreach my $cand ( @apps ) {
				next unless lc($cand->{'mode'} || 'ledger') eq 'ledger';
				next unless length($cand->{'account'} || '');
				my $label = lc($cand->{'label'} || '');
				my $slug = lc(&subs::unformat_name($cand->{'label'} || ''));
				next unless length $slug || length $label;
				my $hit = ($slug && $page =~ /(?<![a-z0-9])\Q$slug\E(?![a-z0-9])/)
					|| ($label && $page =~ /(?<![a-z0-9])\Q$label\E(?![a-z0-9])/);
				next unless $hit;
				$entry = { %{$cand}, package => $ctx_package };
				last;
			}
		}
	}
	# With no package or label in hand, the newest accessibility snapshot can
	# name the app. Best effort and short: a context tap must stay instant.
	if (!$entry && !length($ctx_package) && !length($ctx_label) && @apps
		&& lc($ctx_app) ne 'web' && !length($ctx_url)) {
		my $latest = eval {
			&subs::accessibility_bridge_call('accessibility.snapshots', { limit => 1 }, 1)
		};
		my $snap_pkg = '';
		if (ref $latest eq 'HASH' && $latest->{'ok'} && ref $latest->{'result'} eq 'HASH') {
			my $snaps = $latest->{'result'}->{'snapshots'};
			if (ref $snaps eq 'ARRAY' && @{$snaps} && ref $snaps->[-1] eq 'HASH') {
				$snap_pkg = $snaps->[-1]->{'package'} || '';
			}
			elsif (ref $latest->{'result'}->{'snapshot'} eq 'HASH') {
				$snap_pkg = $latest->{'result'}->{'snapshot'}->{'package'} || '';
			}
		}
		$snap_pkg = $clean->($snap_pkg, 200);
		if (length $snap_pkg) {
			$entry = $match_entry->($snap_pkg, '', '');
			$ctx_package = $snap_pkg unless length $ctx_package;
		}
	}
	if ($entry) {
		my $entry_label = $clean->($entry->{'label'}, 200);
		$entry_label = $clean->($entry->{'package'}, 200) unless length $entry_label;
		my $entry_pkg = $clean->($entry->{'package'}, 200);
		my $entry_slug = lc(&subs::unformat_name($entry_label));
		my $private = 0;
		$private = 1 if length($entry_pkg) && (&subs::app_hidden_now($entry_pkg) || &subs::app_private_now($entry_pkg));
		$private = 1 if length($entry_slug) && (&subs::app_hidden_now($entry_slug) || &subs::app_private_now($entry_slug));
		if ($private) {
			$entry = undef;
			$ctx_package = '';
			$ctx_label = '';
			$ctx_app = '';
		}
	}

	my (@actions, $label, $detail);
	my $out_app = $ctx_app;
	my $out_package = $ctx_package;
	my $mode = '';
	my $app_slug = '';
	if ($entry) {
		my $entry_label = $clean->($entry->{'label'}, 200);
		$entry_label = $clean->($entry->{'package'}, 200) unless length $entry_label;
		my $entry_pkg = $clean->($entry->{'package'}, 200);
		$mode = lc($entry->{'mode'} || 'ledger');
		$mode = 'ledger' unless $mode =~ /^(?:ledger|transcript|selection|probe)$/;
		$app_slug = lc(&subs::unformat_name($entry_label));
		if (length($app_slug) && (&subs::app_hidden_now($app_slug) || &subs::app_private_now($app_slug))) {
			$app_slug = '';
		}
		$out_package = $entry_pkg if length $entry_pkg;
		if (!length $out_app || lc($out_app) eq lc($entry_label) || lc($out_app) eq lc($entry_pkg)) {
			$out_app = $app_slug if length $app_slug;
		}
		if ($mode eq 'ledger') {
			my $account = $clean->(eval { &subs::accessibility_account_for($entry) }, 200);
			if (length($account) && (&subs::app_hidden_now($account) || &subs::app_private_now($account))) {
				$account = '';
			}
			$label = $entry_label;
			$label .= ' · ' . $account if length $account;
			my $act_label = &subs::ui('Reconcile');
			$act_label .= ' · ' . $account if length $account;
			push @actions, {
				id      => 'reconcile',
				label   => $act_label,
				op      => 'reconcile',
				package => $entry_pkg,
				account => $account,
				app     => $app_slug,
			};
			$detail = &subs::ui('Tracked ledger app');
		}
		elsif ($mode eq 'transcript') {
			$label = $entry_label;
			push @actions, {
				id      => 'save_conversation',
				label   => &subs::ui('Save this conversation'),
				op      => 'save_transcript',
				package => $entry_pkg,
				app     => $app_slug,
			};
			$detail = &subs::ui('Tracked conversation');
		}
		elsif ($mode eq 'selection') {
			$label = $entry_label;
			$detail = &subs::ui('Tracked selection app');
		}
		else {
			$label = $entry_label;
		}
	}

	if (lc($ctx_app) eq 'web' || length $ctx_url) {
		my $web_label = length $ctx_title ? $ctx_title : $ctx_url;
		$label = $web_label if !length $label && length $web_label;
		$out_app = 'web' unless length $out_app;
		my $site_app = '';
		if (length $ctx_url) {
			$site_app = eval {
				my $site_host = &subs::internet_site_host($ctx_url, '');
				my $domain_map = &subs::internet_domain_app_map();
				&subs::internet_site_app_for_host($domain_map, $site_host);
			} || '';
			$site_app = '' unless $site_app =~ /^[a-z0-9_]+$/;
			if (length $site_app && (&subs::app_hidden_now($site_app) || &subs::app_private_now($site_app))) {
				$site_app = '';
			}
		}
		my %web_act = ( url => $ctx_url );
		$web_act{'app'} = $site_app if length $site_app;
		push @actions,
			{ id => 'web_measure', label => &subs::ui('Use data as a measure…'), op => 'web_measure', %web_act },
			{ id => 'web_save', label => &subs::ui('Save this data…'), op => 'web_save', %web_act };
		$detail = $ctx_url if !length $detail && length $ctx_url;
	}

	my $selection_text = $ctx_selection;
	if (!length $selection_text && $entry && $mode eq 'selection') { $selection_text = $ctx_text; }
	if (length $selection_text) {
		my $sel = substr($selection_text, 0, 8000);
		my @sel_actions = (
			{ id => 'save_selection', label => &subs::ui('Save selection…'), op => 'save_selection', text => $sel },
			{ id => 'translate_selection', label => &subs::ui('Translate'), op => 'translate_selection', text => $sel },
			{ id => 'read_selection', label => &subs::ui('Read aloud'), op => 'read_selection', text => $sel },
		);
		foreach my $act ( @sel_actions ) {
			$act->{'package'} = $out_package if length $out_package;
			$act->{'app'} = $out_app if length $out_app;
		}
		push @actions, @sel_actions;
	}
	@actions = @actions[0 .. 3] if scalar @actions > 4;

	if (!length $label) {
		$label = $ctx_label if length $ctx_label;
		$label = $ctx_title if !length $label && length $ctx_title;
		$label = $ctx_app if !length $label && length $ctx_app;
	}
	if (!length $detail) {
		$detail = $ctx_title if length($ctx_title) && $ctx_title ne $label;
		$detail = $ctx_view if !length $detail && length $ctx_view;
	}
	return {
		ok      => 1,
		label   => $label,
		detail  => $detail,
		app     => $out_app,
		package => $out_package,
		actions => \@actions,
	};
}

1;

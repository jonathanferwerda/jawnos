#!/usr/bin/env perl
# jawn_web_placement.pl - compare where things land: jawn-web vs Qt WebEngine.
#
# Job 00001420 (parent 00001419, jawn-web speed/placement programme). The
# owner's target: jawn-web should place things where Qt WebEngine places them
# on the real Manager page. Nothing compared element geometry across engines
# before this harness: qa/ui/webkit_probe.py rendered the page and reported
# counts and a PNG, the jawn-web host rendered a PPM and trace timings, and no
# probe dumped getBoundingClientRect boxes for both.
#
# Each engine produces a geometry JSON file (rows in document order, rounded
# to 0.1 px):
#
#   {"engine":"qtwebengine","width":1366,"height":738,"geometry":[
#      {"i":0,"selector":"div#start_menu_toggle","tag":"div","id":"start_menu_toggle",
#       "cls":"","x":1346.0,"y":22.0,"w":20.5,"h":20.5}, ...]}
#
# Two ways to use it:
#
#   # run both probes on one page, then diff them
#   perl scripts/jawn_web_placement.pl --html view.html --width 1366 --height 738
#   perl scripts/jawn_web_placement.pl --url http://127.0.0.1:39247/manager
#   perl scripts/jawn_web_placement.pl --peer <uuid> --html ~/view.html [...]
#
#   # diff geometry files produced elsewhere
#   perl scripts/jawn_web_placement.pl --jawnweb-json a.json --qt-json b.json
#   perl scripts/jawn_web_placement.pl --diff a.json b.json
#
# The jawn-web probe is `cargo run --example oracle_probe -- --html FILE
# --runtime jawnjs --geometry OUT` (the engine's own layout boxes after the
# page scripts ran); the Qt probe is
# `qa/ui/webkit_probe.py <url> <report.json> --geometry OUT` under xvfb-run.
# It reports: rows compared, rows only in one engine, max/mean absolute drift
# (the worst of x, y, w, h and the centre distance), the top N misplaced rows
# (selector + both rects + delta), and the rows whose drift exceeds --tolerance
# (default 2 px). Exit 0 is within tolerance and the row sets line up, 1 when
# there is drift or a row-set mismatch, 2 on usage, a failed probe or a bad
# JSON file.
use strict;
use warnings;

# Decoded JSON and page text print through the UTF-8 output layer (t/2289).
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Cwd qw(abs_path);
use File::Basename qw(basename dirname);
use File::Spec;
use File::Temp qw(tempdir);
use Getopt::Long qw(GetOptionsFromArray :config no_auto_abbrev no_ignore_case);
use JSON::PP;
use MIME::Base64 qw(decode_base64 encode_base64);

my $ROUND = 1;
my $json_plain = JSON::PP->new->canonical;
my $json_pretty = JSON::PP->new->canonical->pretty;

my $here = abs_path(File::Spec->catdir(dirname(__FILE__)));
my $root = abs_path(File::Spec->catdir(dirname(__FILE__), '..'));
my $remote = File::Spec->catfile($root, 'scripts', 'remote_machine.pl');

sub usage {
	return <<'USAGE';
usage: perl scripts/jawn_web_placement.pl --html FILE [--width 1366] [--height 738]
            [--machine LABEL] [--out FILE] [--work DIR] [--top N] [--tolerance PX] [--json]
            [--peer MACHINE [--peer-root DIR]]
       perl scripts/jawn_web_placement.pl --url URL [...]
       perl scripts/jawn_web_placement.pl --jawnweb-json FILE --qt-json FILE
                                          [--top N] [--tolerance PX] [--json]
       perl scripts/jawn_web_placement.pl --diff JAWNWEB.json QT.json [...]
                                          [--top N] [--tolerance PX] [--json]

  --html FILE           run both probes on this HTML page (file seen on the machine)
  --url URL             run both probes on this URL (the jawn-web probe reads the
                        fetched HTML, the Qt probe loads the URL)
  --width N / --height N  viewport for the probes (default 1366x738)
  --work DIR            keep the probe outputs here (default: a temp dir)
  --peer MACHINE        run both probes on a JawnOS peer (remote_machine.pl) whose
                        checkout carries this script, oracle_probe --geometry and
                        webkit_probe.py --geometry
  --peer-root DIR       the peer's checkout root (default ~/jawnos)
  --machine LABEL       label for the report
  --out FILE            append the one-line JSON result to FILE
  --jawnweb-json FILE   geometry JSON the jawn-web probe wrote
  --qt-json FILE        geometry JSON the Qt WebEngine probe wrote
                        (can be repeated, e.g. --qt-json qt1.json --qt-json qt2.json)
  --diff A B            shorthand for --jawnweb-json A --qt-json B
  --top N               how many misplaced rows to list (default 20; 0 = all)
  --tolerance PX        px drift a row may have and still count as placed (default 2)
  --json                print one JSON object instead of the text report
USAGE
}

sub round1 {
	my ($v) = @_;
	return 0 + sprintf('%.1f', 0 + $v);
}

sub shellquote {
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/'/'\\''/g;
	return "'$value'";
}

sub peer_cd_shell {
	my ($dir) = @_;
	if ($dir =~ m{^~/(.*)$}) {
		my $rest = $1;
		$rest =~ s/(["\\$`])/\\$1/g;
		return '"$HOME/' . $rest . '"';
	}
	return shellquote($dir);
}

sub capture {
	my (@cmd) = @_;
	open(my $fh, '-|', @cmd) or return ('', 127);
	local $/;
	my $out = <$fh>;
	close $fh;
	my $status = $? >> 8;
	return (defined $out ? $out : '', $status);
}

sub read_geometry {
	my ($file) = @_;
	open(my $fh, '<:raw', $file) or die "cannot read $file: $!\n";
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $doc = eval { JSON::PP->new->decode(defined $raw ? $raw : '') };
	die "cannot parse $file as JSON: $@\n" unless ref $doc eq 'HASH';
	my $rows = $doc->{'geometry'};
	die "$file has no geometry array\n" unless ref $rows eq 'ARRAY';
	my @out;
	my $i = 0;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		push @out, {
			i => (defined $row->{'i'} && $row->{'i'} =~ /^\d+$/) ? 0 + $row->{'i'} : $i,
			selector => (defined $row->{'selector'} ? "$row->{'selector'}" : ''),
			tag => (defined $row->{'tag'} ? lc("$row->{'tag'}") : ''),
			id => (defined $row->{'id'} ? "$row->{'id'}" : ''),
			cls => (defined $row->{'cls'} ? "$row->{'cls'}" : ''),
			x => 0 + ($row->{'x'} // 0),
			y => 0 + ($row->{'y'} // 0),
			w => 0 + ($row->{'w'} // 0),
			h => 0 + ($row->{'h'} // 0),
		};
		$i++;
	}
	return ($doc, \@out);
}

# A row's identity across engines: the document-order index and the element it
# names, with the (loop, tag, id) shape as the fallback when a script changed the
# page's class list (a JS-added class renames the selector in one engine only).
sub row_key {
	my ($row) = @_;
	return ($row->{'i'} // 0) . '|' . ($row->{'tag'} // '') . '|' . ($row->{'id'} // '') . '|'
		. ($row->{'selector'} // '');
}

sub row_key_loose {
	my ($row) = @_;
	return ($row->{'i'} // 0) . '|' . ($row->{'tag'} // '') . '|' . ($row->{'id'} // '');
}

sub row_label {
	my ($row) = @_;
	my $sel = $row->{'selector'} // '';
	return $sel if length $sel;
	my $tag = $row->{'tag'} // '?';
	$tag .= '#' . $row->{'id'} if length($row->{'id'} // '');
	return $tag . '[' . ($row->{'i'} // 0) . ']';
}

sub compare_rows {
	my ($a, $b, $tolerance) = @_;
	my $dx = abs($a->{'x'} - $b->{'x'});
	my $dy = abs($a->{'y'} - $b->{'y'});
	my $dw = abs($a->{'w'} - $b->{'w'});
	my $dh = abs($a->{'h'} - $b->{'h'});
	my $cx = abs(($a->{'x'} + $a->{'w'} / 2) - ($b->{'x'} + $b->{'w'} / 2));
	my $cy = abs(($a->{'y'} + $a->{'h'} / 2) - ($b->{'y'} + $b->{'h'} / 2));
	my $center = sqrt($cx * $cx + $cy * $cy);
	my @deltas = ($dx, $dy, $dw, $dh);
	my $max = 0;
	foreach my $d (@deltas) { $max = $d if $d > $max; }
	my $over = ($max > $tolerance || $center > $tolerance) ? 1 : 0;
	return {
		dx => round1($dx), dy => round1($dy), dw => round1($dw), dh => round1($dh),
		center => round1($center), max => round1($max), over => $over,
	};
}

sub diff_sets {
	my ($mine, $ref, %opt) = @_;
	my $tolerance = (defined $opt{'tolerance'} && $opt{'tolerance'} =~ /^\d+(?:\.\d+)?$/) ? 0 + $opt{'tolerance'} : 2;
	my $top = (defined $opt{'top'} && $opt{'top'} =~ /^\d+$/) ? 0 + $opt{'top'} : 20;
	my %ref_by_key;
	my %ref_by_loose;
	foreach my $row ( @{$ref} ) {
		$ref_by_key{row_key($row)} ||= $row;
		$ref_by_loose{row_key_loose($row)} ||= $row;
	}
	my %mine_keys;
	my @matched;
	my @only_mine;
	foreach my $row ( @{$mine} ) {
		my $k = row_key($row);
		$mine_keys{$k} = 1;
		my $other = $ref_by_key{$k} || $ref_by_loose{row_key_loose($row)};
		if ($other) {
			my $d = compare_rows($row, $other, $tolerance);
			push @matched, { key => $k, label => row_label($row), mine => $row, ref => $other, %$d };
		}
		else {
			push @only_mine, { label => row_label($row), mine => $row };
		}
	}
	my @only_ref;
	my %mine_keys2 = %mine_keys;
	my %mine_loose = map { row_key_loose($_) => 1 } @{$mine};
	foreach my $row ( @{$ref} ) {
		next if $mine_keys2{row_key($row)} || $mine_loose{row_key_loose($row)};
		push @only_ref, { label => row_label($row), ref => $row };
	}
	my $n = scalar @matched;
	my ($sum_max, $sum_center, $max_all, $max_center) = (0, 0, 0, 0);
	my @over;
	foreach my $m ( @matched ) {
		$sum_max += $m->{'max'};
		$sum_center += $m->{'center'};
		$max_all = $m->{'max'} if $m->{'max'} > $max_all;
		$max_center = $m->{'center'} if $m->{'center'} > $max_center;
		push @over, $m if $m->{'over'};
	}
	@over = sort { $b->{'max'} <=> $a->{'max'} || $b->{'center'} <=> $a->{'center'} } @over;
	my @top = ($top && scalar @over > $top) ? @over[0 .. $top - 1] : @over;
	return {
		compared => $n,
		within_tolerance => $n - scalar(@over),
		over_tolerance => scalar @over,
		max_drift_px => round1($max_all),
		max_center_px => round1($max_center),
		mean_drift_px => $n ? round1($sum_max / $n) : 0,
		mean_center_px => $n ? round1($sum_center / $n) : 0,
		tolerance_px => $tolerance,
		only_in_jawnweb => scalar @only_mine,
		only_in_reference => scalar @only_ref,
		only_in_jawnweb_rows => [ map { { label => $_->{'label'}, i => $_->{'mine'}{'i'} } } @only_mine ],
		only_in_reference_rows => [ map { { label => $_->{'label'}, i => $_->{'ref'}{'i'} } } @only_ref ],
		top_misplaced => [ map {
			my $m = $_;
			{
				label => $m->{'label'},
				i => $m->{'mine'}{'i'},
				jawnweb => { map { my $k = $_; $k => round1($m->{'mine'}{$k}) } qw(x y w h) },
				reference => { map { my $k = $_; $k => round1($m->{'ref'}{$k}) } qw(x y w h) },
				dx => $m->{'dx'}, dy => $m->{'dy'}, dw => $m->{'dw'}, dh => $m->{'dh'},
				center => $m->{'center'}, max => $m->{'max'},
			}
		} @top ],
	};
}

sub report_text {
	my ($d, $opt) = @_;
	my @lines;
	my $mine = $opt->{'jawnweb_label'} || 'jawn-web';
	my $ref = $opt->{'qt_label'} || 'Qt WebEngine';
	my $vw = (defined $opt->{'width'} ? "$opt->{'width'}" : '?') . 'x' . (defined $opt->{'height'} ? "$opt->{'height'}" : '?');
	my $page = $opt->{'page'} || '(page not named)';
	push @lines, "jawn-web placement diff - $mine vs $ref, page $page, viewport $vw";
	push @lines, sprintf('compared %d row(s); within %.1f px: %d; over tolerance: %d',
		$d->{'compared'}, $d->{'tolerance_px'}, $d->{'within_tolerance'}, $d->{'over_tolerance'});
	push @lines, sprintf('drift: max %.1f px (centre %.1f px), mean %.1f px (centre %.1f px)',
		$d->{'max_drift_px'}, $d->{'max_center_px'}, $d->{'mean_drift_px'}, $d->{'mean_center_px'});
	push @lines, sprintf('rows only in one engine: jawn-web %d, %s %d', $d->{'only_in_jawnweb'}, $ref, $d->{'only_in_reference'});
	if (@{ $d->{'top_misplaced'} }) {
		push @lines, '', sprintf('%-42s %-30s %-30s %s', 'element', 'jawn-web x,y,w,h', $ref . ' x,y,w,h', 'dx,dy,dw,dh / centre');
		foreach my $m ( @{ $d->{'top_misplaced'} } ) {
			my $a = $m->{'jawnweb'};
			my $b = $m->{'reference'};
			push @lines, sprintf('%-42s %-30s %-30s %.1f,%.1f,%.1f,%.1f c%.1f',
				(substr($m->{'label'}, 0, 42)),
				sprintf('%.1f,%.1f,%.1f,%.1f', $a->{'x'}, $a->{'y'}, $a->{'w'}, $a->{'h'}),
				sprintf('%.1f,%.1f,%.1f,%.1f', $b->{'x'}, $b->{'y'}, $b->{'w'}, $b->{'h'}),
				$m->{'dx'}, $m->{'dy'}, $m->{'dw'}, $m->{'dh'}, $m->{'center'});
		}
	}
	else {
		push @lines, '', 'no row drifts past the tolerance';
	}
	if ($d->{'only_in_jawnweb'} || $d->{'only_in_reference'}) {
		push @lines, '';
		push @lines, "only in $mine: " . join(', ', map { $_->{'label'} } @{ $d->{'only_in_jawnweb_rows'} }) if $d->{'only_in_jawnweb'};
		push @lines, "only in $ref: " . join(', ', map { $_->{'label'} } @{ $d->{'only_in_reference_rows'} }) if $d->{'only_in_reference'};
	}
	return join("\n", @lines) . "\n";
}

# Run one command locally or on a peer checkout and return (output, status).
sub run_on {
	my ($opt, $inner) = @_;
	if (length($opt->{'peer'} // '')) {
		my $full = 'cd ' . peer_cd_shell($opt->{'peer_root'} // '~/jawnos') . ' && ' . $inner;
		return capture('perl', $remote, 'ssh', $opt->{'peer'}, '--', $full);
	}
	return capture('sh', '-c', 'cd ' . shellquote($root) . ' && ' . $inner);
}

# Read a text file from the machine the probes run on.
sub read_machine_file {
	my ($opt, $path) = @_;
	if (length($opt->{'peer'} // '')) {
		my ($out, $status) = capture('perl', $remote, 'ssh', $opt->{'peer'}, '--',
			'base64 -w0 ' . shellquote($path));
		return (undef, "cannot read $path on $opt->{'peer'} (exit $status)") if $status != 0 || !length $out;
		return (decode_base64($out), undef);
	}
	open(my $fh, '<:raw', $path) or return (undef, "cannot read $path: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	return (defined $raw ? $raw : '', undef);
}

# Run the jawn-web and Qt WebEngine probes on one page and return the two
# geometry documents (or an error string).
sub run_probes {
	my ($opt) = @_;
	my $width = defined $opt->{'width'} ? $opt->{'width'} : 1366;
	my $height = defined $opt->{'height'} ? $opt->{'height'} : 738;
	my $peer = $opt->{'peer'} // '';
	my $work;
	if (length $peer) {
		my ($dir, $status) = capture('perl', $remote, 'ssh', $peer, '--', 'mktemp -d /tmp/jawn-placement.XXXXXX');
		chomp $dir;
		return (undef, "cannot make a work dir on $peer (exit $status)") if $status != 0 || !length $dir;
		$work = $dir;
	}
	else {
		$work = defined($opt->{'work'}) && length($opt->{'work'})
			? $opt->{'work'}
			: tempdir('jawn-placement.XXXXXX', TMPDIR => 1, CLEANUP => 1);
		mkdir $work unless -d $work;
	}
	my $qt_url;
	my $html;
	if (length($opt->{'html'} // '')) {
		$html = $opt->{'html'};
		if (length $peer) {
			$qt_url = $html;
			$qt_url = 'file://' . $html if $html =~ m{^/};
		}
		else {
			my $abs = abs_path($html);
			$qt_url = 'file://' . defined($abs) ? $abs : $html;
		}
	}
	elsif (length($opt->{'url'} // '')) {
		$qt_url = $opt->{'url'};
		$html = "$work/page.html";
		my ($out, $status) = run_on($opt, 'curl -sk -m 30 -o ' . shellquote($html) . ' ' . shellquote($qt_url) . ' && test -s ' . shellquote($html));
		return (undef, "cannot fetch $qt_url for the jawn-web probe (exit $status)") if $status != 0;
	}
	else {
		return (undef, 'need --html FILE or --url URL');
	}
	my $jawn_geo = "$work/jawnweb.geometry.json";
	my $qt_geo = "$work/qtwebengine.geometry.json";
	my $jawn_report = "$work/jawnweb.report.json";
	my $qt_report = "$work/qtwebengine.report.json";
	my $qt_profile = "$work/qt-profile";
	run_on($opt, 'mkdir -p ' . shellquote($qt_profile) . '/data ' . shellquote($qt_profile) . '/cache ' . shellquote($qt_profile) . '/config');

	my $cargo_dir = (grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '')) ? '' : '$HOME/.cargo/bin:';
	my $jawn_inner = 'PATH="' . $cargo_dir . '$PATH" '
		. join(' ', map { shellquote($_) } (
			'cargo', 'run', '--offline', '--manifest-path', 'engine/Cargo.toml',
			'-p', 'jawn-web', '--features', 'jawnjs', '--example', 'oracle_probe', '--',
			'--html', $html, '--width', $width, '--height', $height,
			'--runtime', 'jawnjs',
			'--geometry', $jawn_geo, '--out', $jawn_report,
		));
	my ($jawn_out, $jawn_status) = run_on($opt, $jawn_inner);
	if ($jawn_status != 0) {
		my $tail = join("\n", (split /\n/, ($jawn_out // ''))[-8 .. -1] // '');
		return (undef, "jawn-web oracle_probe failed (exit $jawn_status): $tail");
	}

	my $xvfb = join(' ', map { shellquote($_) } (
		'xvfb-run', '-a', '-s', "-screen 0 ${width}x${height}x24",
		'env',
		'QT_QPA_PLATFORM=xcb',
		'QT_QPA_PLATFORMTHEME=generic',
		'QTWEBENGINE_CHROMIUM_FLAGS=--disable-gpu --no-sandbox --disable-dev-shm-usage',
		'QTWEBENGINE_DISABLE_SANDBOX=1',
		"XDG_DATA_HOME=$qt_profile/data",
		"XDG_CACHE_HOME=$qt_profile/cache",
		"XDG_CONFIG_HOME=$qt_profile/config",
		'python3', 'qa/ui/webkit_probe.py', $qt_url, $qt_report,
		'--geometry', $qt_geo, '--width', $width, '--height', $height,
	));
	my ($qt_out, $qt_status) = run_on($opt, $xvfb);
	if ($qt_status != 0) {
		my $tail = join("\n", (split /\n/, ($qt_out // ''))[-8 .. -1] // '');
		return (undef, "Qt webkit_probe failed (exit $qt_status): $tail");
	}

	my ($jawn_raw, $jawn_err) = read_machine_file($opt, $jawn_geo);
	return (undef, $jawn_err) if defined $jawn_err;
	my ($qt_raw, $qt_err) = read_machine_file($opt, $qt_geo);
	return (undef, $qt_err) if defined $qt_err;
	my $mine_doc = eval { JSON::PP->new->decode($jawn_raw) };
	return (undef, "cannot parse the jawn-web geometry: $@") unless ref $mine_doc eq 'HASH';
	my $ref_doc = eval { JSON::PP->new->decode($qt_raw) };
	return (undef, "cannot parse the Qt geometry: $@") unless ref $ref_doc eq 'HASH';

	# Re-decode into rows through the same reader the --json path uses.
	my ($scratch, $mine_rows) = (undef, undef);
	{
		my $tmp = "$work/normalized.jawnweb.json";
		my ($lane, $err) = write_local($opt, $tmp, $jawn_raw);
		return (undef, $err) if defined $err;
		($scratch, $mine_rows) = read_geometry($lane);
	}
	my ($scratch2, $ref_rows);
	{
		my $tmp = "$work/normalized.qt.json";
		my ($lane, $err) = write_local($opt, $tmp, $qt_raw);
		return (undef, $err) if defined $err;
		($scratch2, $ref_rows) = read_geometry($lane);
	}
	$mine_doc->{'page'} = $ref_doc->{'page'} if !length($mine_doc->{'page'} // '') && defined $ref_doc->{'page'};
	$mine_doc->{'width'} = $width unless defined $mine_doc->{'width'};
	$mine_doc->{'height'} = $height unless defined $mine_doc->{'height'};
	return ({ mine_doc => $mine_doc, ref_doc => $ref_doc, mine_rows => $mine_rows, ref_rows => $ref_rows,
		work => $work, width => $width, height => $height }, undef);
}

sub write_local {
	my ($opt, $path, $raw) = @_;
	open(my $fh, '>:raw', $path) or return (undef, "cannot write $path: $!");
	print {$fh} $raw;
	close $fh;
	return ($path, undef);
}

sub main {
	my @args = @ARGV;
	my %opt = (top => 20, tolerance => 2, json => 0, peer_root => '~/jawnos');
	my (@jawnweb, @qt, @diff);
	my $ok = GetOptionsFromArray(\@args, \%opt,
		'jawnweb-json=s' => sub { push @jawnweb, $_[1] },
		'qt-json=s'      => sub { push @qt, $_[1] },
		'diff=s{,2}'     => \@diff,
		'top=i'          => \$opt{'top'},
		'tolerance=f'    => \$opt{'tolerance'},
		'json!'          => \$opt{'json'},
		'help|h'         => \$opt{'help'},
		'width=i'        => \$opt{'width'},
		'height=i'       => \$opt{'height'},
		'page=s'         => \$opt{'page'},
		'html=s'         => \$opt{'html'},
		'url=s'          => \$opt{'url'},
		'out=s'          => \$opt{'out'},
		'work=s'         => \$opt{'work'},
		'machine=s'      => \$opt{'machine'},
		'peer=s'         => \$opt{'peer'},
		'peer-root=s'    => \$opt{'peer_root'},
	);
	if (!$ok || $opt{'help'} || scalar @args) {
		print STDERR usage();
		return $ok && $opt{'help'} ? 0 : 2;
	}
	if (@diff) {
		return do { print STDERR "--diff wants two files (jawn-web, Qt)\n"; 2 } unless @diff == 2;
		@jawnweb = ($diff[0]);
		@qt = ($diff[1]);
	}

	my ($mine_doc, $mine_rows, $ref_doc, @ref_rows, $ref_label);

	if (length($opt{'html'} // '') || length($opt{'url'} // '')) {
		my ($probes, $err) = run_probes(\%opt);
		if (defined $err) {
			print STDERR "jawn_web_placement: $err\n";
			return 2;
		}
		$mine_doc = $probes->{'mine_doc'};
		$mine_rows = $probes->{'mine_rows'};
		$ref_doc = $probes->{'ref_doc'};
		@ref_rows = @{ $probes->{'ref_rows'} };
		$ref_label = 'qtwebengine';
	}
	else {
		unless (@jawnweb && @qt) {
			print STDERR usage();
			return 2;
		}
		eval { ($mine_doc, $mine_rows) = read_geometry($jawnweb[0]); 1 } or do {
			my $err = $@; $err =~ s/\s+$//;
			print STDERR "jawn_web_placement: $err\n";
			return 2;
		};
		foreach my $file ( @qt ) {
			my ($doc, $rows);
			eval { ($doc, $rows) = read_geometry($file); 1 } or do {
				my $err = $@; $err =~ s/\s+$//;
				print STDERR "jawn_web_placement: $err\n";
				return 2;
			};
			$ref_doc ||= $doc;
			push @ref_rows, @{$rows};
		}
		$ref_label = join(',', map { basename($_) } @qt);
	}
	my $width = defined $opt{'width'} ? $opt{'width'} : ($mine_doc->{'width'} // $ref_doc->{'width'});
	my $height = defined $opt{'height'} ? $opt{'height'} : ($mine_doc->{'height'} // $ref_doc->{'height'});
	my %labels = (
		width => $width, height => $height,
		page => $opt{'page'} || $mine_doc->{'page'} || $ref_doc->{'page'} || '',
		jawnweb_label => $opt{'machine'} || (@jawnweb ? basename($jawnweb[0]) : 'jawn-web'),
		qt_label => $opt{'machine'} && $ref_label eq 'qtwebengine' ? 'Qt WebEngine' : $ref_label,
	);
	my $diff = diff_sets($mine_rows, \@ref_rows, top => $opt{'top'}, tolerance => $opt{'tolerance'});
	my $clean = (!$diff->{'over_tolerance'} && !$diff->{'only_in_jawnweb'} && !$diff->{'only_in_reference'}) ? 1 : 0;
	my $record = $json_plain->encode({ ok => $clean, %$diff, width => $width, height => $height,
		page => $labels{'page'}, machine => $opt{'machine'} || '' });
	if ($opt{'json'}) {
		print $record . "\n";
	}
	else {
		print report_text($diff, \%labels);
	}
	if (length($opt{'out'} // '')) {
		open my $fh, '>>', $opt{'out'} or do {
			print STDERR "jawn_web_placement: cannot append to $opt{'out'}: $!\n";
			return 2;
		};
		print {$fh} $record . "\n";
		close $fh;
	}
	return $clean ? 0 : 1;
}

exit(main()) unless caller;
1;

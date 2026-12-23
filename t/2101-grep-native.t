#!/usr/bin/perl
# tests-for: scripts/jawnos_grep/Cargo.toml scripts/jawnos_grep/Cargo.lock scripts/jawnos_grep/src/main.rs scripts/build_grep.pl scripts/agent_write_mcp.pl
# covers:    the optional Rust grep-helper build script, the helper's build/ignore
#           handling, its Rust unit tests, a Perl-vs-Rust superset check
#           (including Unicode /k/i vs the Kelvin sign), exact fallback through
#           jawnos_grep for patterns the safe prefilter refuses, and throughput.
# suite: exclusive

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Encode qw(decode encode);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;
use Time::HiRes qw(time);

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/build_grep.pl";
my $crate  = "$root/scripts/jawnos_grep";

sub capture {
	my @cmd = @_;
	my $err = gensym;
	my $pid = open3( my $in, my $out, $err, @cmd );
	close $in;
	my $sel = IO::Select->new( $out, $err );
	my ( $so, $se ) = ( '', '' );
	while ( $sel->count ) {
		for my $fh ( $sel->can_read( 60 ) ) {
			my $n = sysread( $fh, my $chunk, 65536 );
			if ( !defined $n || $n == 0 ) { $sel->remove($fh); next }
			if ( fileno($fh) == fileno($out) ) { $so .= $chunk }
			else { $se .= $chunk }
		}
	}
	close $out;
	close $err;
	waitpid( $pid, 0 );
	return ( $? >> 8, $so, $se );
}

sub put_file {
	my ( $path, $raw ) = @_;
	open( my $fh, '>:raw', $path ) or die "open $path: $!";
	print $fh $raw;
	close $fh;
}

sub find_cargo {
	my $given = $ENV{'CARGO'};
	return $given if defined $given && length $given && -x $given;
	for my $dir ( split /:/, ( $ENV{'PATH'} // '' ) ) {
		next unless length $dir;
		my $c = "$dir/cargo";
		return $c if -x $c;
	}
	if ( defined $ENV{'HOME'} && length $ENV{'HOME'} ) {
		my $c = "$ENV{'HOME'}/.cargo/bin/cargo";
		return $c if -x $c;
	}
	return '';
}

sub cargo_target_dir {
	my ($name) = @_;
	my $base = $ENV{'JAWNOS_CARGO_TARGET_CACHE'};
	if ( !defined $base || !length $base ) {
		my $cache = $ENV{'XDG_CACHE_HOME'};
		$cache = "$ENV{'HOME'}/.cache" unless defined $cache && length $cache;
		$base = "$cache/jawnos-cargo";
	}
	my $dir = "$base/$name";
	my $ok  = eval { make_path($dir); -d $dir && -w $dir };
	return $dir if $ok;
	return tempdir( CLEANUP => 1 );
}

# --- build script staging with a cargo stand-in -----------------------------
{
	my $dir = tempdir( CLEANUP => 1 );
	make_path( "$dir/scripts/jawnos_grep/src", "$dir/perl/grep" );
	copy( $script, "$dir/scripts/build_grep.pl" ) or die "copy: $!";
	put_file( "$dir/scripts/jawnos_grep/Cargo.toml", "[package]\nname=\"x\"\nversion=\"0.0.0\"\n" );
	put_file( "$dir/scripts/jawnos_grep/Cargo.lock", "" );
	put_file( "$dir/scripts/jawnos_grep/src/main.rs", "fn main() {}\n" );

	my ( $c0, $o0 ) = capture( $^X, "$dir/scripts/build_grep.pl", '--check' );
	is( $c0, 1, '--check reports a missing helper' );
	like( $o0, qr/^missing: /m, 'and names it missing' );

	my $fake = "$dir/fake-cargo";
	put_file( $fake, <<'SH' );
#!/bin/sh
if [ "$1" = "--version" ]; then
	echo "cargo 0.0.0 (fake)"
	exit 0
fi
if [ "$1" = "build" ]; then
	profile=debug
	for arg in "$@"; do
		[ "$arg" = "--release" ] && profile=release
	done
	[ -n "$CARGO_TARGET_DIR" ] || { echo "fake cargo: CARGO_TARGET_DIR unset" >&2; exit 1; }
	mkdir -p "$CARGO_TARGET_DIR/$profile" || exit 1
	bin="$CARGO_TARGET_DIR/$profile/jawnos-grep"
	printf '#!/bin/sh\necho fake-jawnos-grep\n' > "$bin" || exit 1
	chmod 0755 "$bin" || exit 1
	exit 0
fi
exit 2
SH
	chmod( 0755, $fake ) or die "chmod: $!";
	my $ware = "$dir/target";
	{
		local $ENV{'CARGO'}             = $fake;
		local $ENV{'CARGO_TARGET_DIR'}  = $ware;
		my ( $c1, $o1, $e1 ) = capture( $^X, "$dir/scripts/build_grep.pl" );
		is( $c1, 0, 'the build script stages the helper' ) or diag( $o1 . $e1 );
		like( $o1, qr/^built: /m, 'and says where' );
		ok( -x "$dir/perl/grep/jawnos-grep", 'the staged helper is executable' );
		my ( $cr, $or ) = capture("$dir/perl/grep/jawnos-grep");
		is( $cr, 0, 'the staged helper runs' );
		like( $or, qr/fake-jawnos-grep/, 'and is the fake binary' );

		my ( $c2, $o2 ) = capture( $^X, "$dir/scripts/build_grep.pl", '--if-stale' );
		is( $c2, 0, '--if-stale succeeds' );
		like( $o2, qr/^fresh: /m, 'and leaves a fresh helper alone' );

		my $src = "$dir/scripts/jawnos_grep/src/main.rs";
		utime( time() + 5, time() + 5, $src );
		my ( $c3, $o3 ) = capture( $^X, "$dir/scripts/build_grep.pl", '--if-stale' );
		is( $c3, 0, '--if-stale rebuilds a stale helper' );
		like( $o3, qr/^built: /m, 'and reports built' );
	}
	{
		local $ENV{'CARGO'} = '/nonexistent/cargo';
		my ( $c4, $o4, $e4 ) = capture( $^X, "$dir/scripts/build_grep.pl" );
		isnt( $c4, 0, 'a missing toolchain fails cleanly' );
		like( $o4 . $e4, qr/no cargo/, 'and names the missing cargo' );
	}
}

# --- helper exactness, MCP integration and throughput -----------------------
SKIP: {
	my $cargo = find_cargo();
	skip 'no cargo toolchain on this machine', 93 unless length $cargo;

	my $work = tempdir( CLEANUP => 1 );
	my $bin  = "$work/jawnos-grep";
	my $ware = cargo_target_dir('jawnos-grep');

	my ( $bc, $bo, $be );
	{
		local $ENV{'CARGO'}            = $cargo;
		local $ENV{'CARGO_TARGET_DIR'} = $ware;
		local $ENV{'CARGO_BUILD_JOBS'} = 2;
		( $bc, $bo, $be ) = capture( $^X, $script, '--out', $bin );
	}
	is( $bc, 0, 'the real crate builds and stages' ) or diag( $bo . $be );
	ok( -x $bin, 'and the helper binary is executable' );

	my ( $tc, $to, $te );
	{
		local $ENV{'CARGO_TARGET_DIR'} = $ware;
		local $ENV{'CARGO_BUILD_JOBS'} = 2;
		( $tc, $to, $te ) = capture(
			$cargo, 'test', '--offline', '--release', '--manifest-path', "$crate/Cargo.toml"
		);
	}
	is( $tc, 0, 'the helper crate unit tests pass' ) or diag( $to . $te );

	# Fixture repo for the candidate-superset check.
	my $repo = "$work/repo";
	make_path($repo);
	my $kelvin = "\x{212A}";
	my $long_s = "\x{017F}";
	put_file( "$repo/u.txt", encode( 'UTF-8', "$kelvin\nplain k\n$long_s\n" ) );
	put_file(
		"$repo/tricky.txt",
		encode(
			'UTF-8',
			"table\nTABLE\nlaptop\ntabl\nsub thing\nsub   thing\na1b\nabc\n"
				. "foo.bar\nfoobar\nfooXbar\n123\nfoo\nbar\naa\n"
				. "caf\x{e9}\nCAF\x{c9}\nQfoo.Ebar\n\x{263A}\n\x01\n"
		)
	);
	my ( $ic, $io, $ie ) = capture( 'git', '-C', $repo, 'init', '-q' );
	is( $ic, 0, 'fixture repo initialised' ) or diag($io . $ie);
	my ( $ac, $ao, $ae ) = capture( 'git', '-C', $repo, 'add', '.' );
	is( $ac, 0, 'fixture files added' ) or diag( $ao . $ae );

	my $ls_out = '';
	{
		my $err = gensym;
		my $pid = open3( my $in, my $out, $err, 'git', '-C', $repo, 'ls-files', '-z' );
		close $in;
		local $/;
		$ls_out = <$out> // '';
		close $out;
		close $err;
		waitpid( $pid, 0 );
	}
	my @fixture_files = grep { length } split /\0/, $ls_out;

	my $helper_candidates = sub {
		my ( $pattern, $ci ) = @_;
		my $pat_arg = $pattern =~ /[^\x00-\x7f]/ ? encode( 'UTF-8', $pattern ) : $pattern;
		my @cmd = ( $bin, '--root', $repo, '--target', '.', '--pattern', $pat_arg );
		push @cmd, '--ignore-case' if $ci;
		my ( $code, $out, $err ) = capture(@cmd);
		return ( $code, undef, $err ) if $code != 0;
		my %hit;
		my $pos = 0;
		while (1) {
			my $nul = index( $out, "\0", $pos );
			last if $nul < 0;
			my $nul2 = index( $out, "\0", $nul + 1 );
			last if $nul2 < 0;
			my $nl = index( $out, "\n", $nul2 + 1 );
			last if $nl < 0;
			my $f  = substr( $out, $pos,   $nul - $pos );
			my $ln = substr( $out, $nul + 1, $nul2 - $nul - 1 );
			$pos = $nl + 1;
			$hit{"$f:$ln"} = 1;
		}
		return ( 0, \%hit, $err );
	};

	my $perl_matches = sub {
		my ( $pattern, $ci ) = @_;
		my $re = eval { $ci ? qr/$pattern/i : qr/$pattern/ };
		die "bad fixture pattern $pattern: $@" unless $re;
		my %hit;
		for my $f (@fixture_files) {
			open( my $fh, '<:raw', "$repo/$f" ) or next;
			my $raw = do { local $/; <$fh> };
			close $fh;
			next if index( $raw, "\0" ) >= 0;
			my $text = eval { decode( 'UTF-8', $raw, Encode::FB_CROAK ) };
			$text = decode( 'UTF-8', $raw ) unless defined $text;
			my @lines = length($text) ? split /\n/, $text, -1 : ();
			pop @lines if @lines && substr( $text, -1 ) eq "\n";
			for my $i ( 0 .. $#lines ) {
				$hit{"$f:" . ( $i + 1 )} = 1 if $lines[$i] =~ $re;
			}
		}
		return \%hit;
	};

	my @exact_cases = (
		[ 'k',              1 ],
		[ 'k',              0 ],
		[ 's',              1 ],
		[ '\b(table|laptop)\b', 1 ],
		[ 'sub\s+thing',    1 ],
		[ '[a-z]+',         1 ],
		[ '\d+',            0 ],
		[ 'foo\.bar',       0 ],
		[ '(?i)foo|bar',    1 ],
		[ '(?i)a|(?-i)b|c', 1 ],
		[ '[^a]+',          1 ],
		[ '(?:ab)+',        0 ],
		[ 'a?b',            0 ],
		[ '\x41',           0 ],
		[ 'foo(?=bar)',     0 ],
		[ '(?<=foo)bar',    0 ],
		[ '(a)\1',          0 ],
		[ '\p{L}+',         0 ],
		[ '(?x)foo bar',    0 ],
		[ '\Qfoo.\Ebar',    0 ],
		[ 'caf\x{e9}',       0 ],
		[ 'caf\x{e9}',       1 ],
		[ '[\x{263A}]',     0 ],
		[ 'a*',             0 ],
		[ '^$',             0 ],
		[ '(?!foo)',        0 ],
		[ '\cA',            0 ],
	);
	for my $case (@exact_cases) {
		my ( $pattern, $ci ) = @$case;
		my ( $code, $cand, $err ) = $helper_candidates->( $pattern, $ci );
		is( $code, 0, "helper accepts $pattern" ) or diag($err);
		next if $code != 0;
		my $pm = $perl_matches->( $pattern, $ci );
		my @missed = grep { !$cand->{$_} } sort keys %$pm;
		is_deeply( \@missed, [], "candidates cover every Perl match for $pattern" )
			or diag( "missed: @missed" );
	}

	{
		my ( $code, $cand ) = $helper_candidates->( 'k', 1 );
		ok( $cand->{'u.txt:1'}, 'case-insensitive k keeps the Kelvin-sign line as a candidate' );
		my ( $ecode, $ecand ) = $helper_candidates->( 'k', 0 );
		ok( !$ecand->{'u.txt:1'}, 'case-sensitive k does not need the Kelvin-sign line' );
		ok( $ecand->{'u.txt:2'}, 'and still finds plain k' );
		my ( $scode, $scand ) = $helper_candidates->( 's', 1 );
		ok( $scand->{'u.txt:3'}, 'case-insensitive s keeps the long-s line as a candidate' );
	}

	for my $pattern ( '\10', '\N{LATIN SMALL LETTER A}', '[[:bogus:]]' ) {
		my ( $code, $cand, $err ) = $helper_candidates->( $pattern, 0 );
		is( $code, 3, "helper refuses an unsafe prefilter for $pattern" );
		like( $err, qr/exact Perl scanner/, 'and says the exact scanner is needed' );
	}

	# A symlink must not be followed (it could point at a forbidden file).
	if ( eval { symlink( 'u.txt', "$repo/link-k.txt" ) } ) {
		capture( 'git', '-C', $repo, 'add', 'link-k.txt' );
		my ( $lc, $lcand ) = $helper_candidates->( 'k', 1 );
		is( $lc, 0, 'helper scans with a symlink present' );
		ok( !$lcand->{'link-k.txt:1'}, 'and does not follow symlinks' );
	}
	else {
		skip 'symlink unavailable', 2;
	}

	# A file over the streaming threshold is scanned in bounded chunks.
	my $big_lines = 450_000;
	my $big_file  = "$repo/big.txt";
	put_file( $big_file, ( "filler-zzzzzzzzzz\n" x $big_lines ) . "needle-big-stream\n" );
	my ( $bgc, $bgcand, $bgerr ) = $helper_candidates->( 'needle-big-stream', 0 );
	is( $bgc, 0, 'the helper scans a large file' ) or diag($bgerr);
	ok( $bgcand->{'big.txt:' . ( $big_lines + 1 )}, 'and finds a line near its end' );
	unlink $big_file;

	# --- MCP integration: the superset is rechecked in Perl ------------------
	my $mrepo = "$work/mrepo";
	make_path( "$mrepo/scripts", "$mrepo/lib/JawnOS/Domain" );
	copy( "$root/scripts/agent_write_mcp.pl", "$mrepo/scripts/agent_write_mcp.pl" )
		or die "copy mcp: $!";
	chmod( 0755, "$mrepo/scripts/agent_write_mcp.pl" );
	copy( "$root/lib/JawnOS/Domain/PrivacyFilter.pm", "$mrepo/lib/JawnOS/Domain/PrivacyFilter.pm" )
		or die "copy filter: $!";
	put_file( "$mrepo/u.txt", encode( 'UTF-8', "$kelvin\nplain k\n$long_s\n" ) );
	put_file( "$mrepo/look.txt", "foobar\nbar\n" );
	put_file( "$mrepo/uni.txt", encode( 'UTF-8', "caf\x{e9}\n" ) );
	symlink( 'u.txt', "$mrepo/link.txt" );
	{
		my ( $rc, $ro, $re ) = capture( 'git', '-C', $mrepo, 'init', '-q' );
		is( $rc, 0, 'MCP fixture repo initialised' ) or diag( $ro . $re );
	}

	my $run_mcp = sub {
		my ($args) = @_;
		my $stdin = JSON::PP->new->utf8->encode( {
			jsonrpc => '2.0',
			id      => 1,
			method  => 'tools/call',
			params  => { name => 'jawnos_grep', arguments => $args },
		} ) . "\n";
		my $old = getcwd();
		chdir($mrepo) or die "chdir: $!";
		my $err = gensym();
		my $pid = open3( my $in, my $out, $err, $^X, "$mrepo/scripts/agent_write_mcp.pl" );
		chdir($old);
		binmode( $in, ':raw' );
		binmode( $out, ':raw' );
		binmode( $err, ':raw' );
		print $in $stdin;
		close $in;
		my $sel = IO::Select->new( $out, $err );
		my ( $so, $se ) = ( '', '' );
		while ( $sel->count ) {
			for my $fh ( $sel->can_read( 20 ) ) {
				my $n = sysread( $fh, my $chunk, 65536 );
				if ( !defined $n || $n == 0 ) { $sel->remove($fh); next }
				if ( fileno($fh) == fileno($out) ) { $so .= $chunk }
				else { $se .= $chunk }
			}
		}
		close $out;
		close $err;
		waitpid( $pid, 0 );
		my ($line) = split /\n/, $so;
		my $msg = defined $line ? eval { JSON::PP->new->utf8->decode($line) } : undef;
		return ( $? >> 8, $msg, $se );
	};

	{
		local $ENV{'JAWNOS_GREP_BIN'} = $bin;
		my ( $mc, $msg, $me ) = $run_mcp->( { pattern => 'k', path => 'u.txt', max_matches => 10 } );
		my $text = $msg && $msg->{result}{content}[0]{text} // '';
		ok( $msg && !$msg->{result}{isError}, 'MCP grep with the helper is not an error' )
			or diag("$me $text");
		like( $text, qr/u\.txt:1:.*\Q$kelvin\E/, 'MCP returns the Kelvin line Perl matched' );
		like( $text, qr/u\.txt:2:.*plain k/, 'and the ordinary line' );

		my ( $mce, $msge ) = $run_mcp->( {
			pattern => 'k', path => 'u.txt', max_matches => 10, case_sensitive => JSON::PP::true(),
		} );
		my $texte = $msge && $msge->{result}{content}[0]{text} // '';
		unlike( $texte, qr/u\.txt:1:/, 'case-sensitive MCP grep omits the Kelvin line' );
		like( $texte, qr/u\.txt:2:.*plain k/, 'and keeps the exact k line' );

		my ( $mcf, $msgf ) = $run_mcp->( {
			pattern => '^\N{LATIN SMALL LETTER B}ar$', path => 'look.txt', max_matches => 10,
		} );
		my $textf = $msgf && $msgf->{result}{content}[0]{text} // '';
		ok( $msgf && !$msgf->{result}{isError}, 'an unsupported pattern uses the exact fallback' );
		like( $textf, qr/look\.txt:2:.*bar/, 'and finds the named-char match' );

		my ( $mcu, $msgu ) = $run_mcp->( {
			pattern => 'caf\x{e9}', path => 'uni.txt', max_matches => 10, case_sensitive => JSON::PP::true(),
		} );
		my $textu = $msgu && $msgu->{result}{content}[0]{text} // '';
		like( $textu, qr/uni\.txt:1:.*caf\x{e9}/, 'a non-ASCII pattern runs through the helper' );
		my ( $mcu2, $msgu2 ) = $run_mcp->( {
			pattern => 'caf\x{c9}', path => 'uni.txt', max_matches => 10,
		} );
		like( $msgu2 && ( $msgu2->{result}{content}[0]{text} // '' ), qr/uni\.txt:1:.*caf\x{e9}/,
			'case-insensitive non-ASCII pattern still matches through Perl' );

		my ( $mci, $msgi ) = $run_mcp->( {
			pattern => 'k', path => '.', include => '*.txt', max_matches => 10,
		} );
		my $texti = $msgi && $msgi->{result}{content}[0]{text} // '';
		like( $texti, qr/u\.txt:1:.*\Q$kelvin\E/, 'a basename include reaches the matching file' );
		unlike( $texti, qr/scripts\//, 'and keeps nonmatching paths out of the result' );
		unlike( $texti, qr/link\.txt:/, 'and does not follow a symlink into a match' );

		my ( $mcl, $msgl ) = $run_mcp->( {
			pattern => 'k', include => ( 'a' x 501 ),
		} );
		like( $msgl->{error}{message} // '', qr/include is too long/,
			'a long include is refused' );
		my ( $mcc, $msgc ) = $run_mcp->( {
			pattern => 'k', include => "a\0b",
		} );
		like( $msgc->{error}{message} // '', qr/control characters/,
			'an include with a control character is refused' );

		my ( $mcj, $msgj ) = $run_mcp->( {
			pattern => 'k', path => '.', include => 'lib/**/*.pm', max_matches => 10,
		} );
		my $textj = $msgj && $msgj->{result}{content}[0]{text} // '';
		like( $textj, qr/lib\/JawnOS\/Domain\/PrivacyFilter\.pm:/, 'a slash include glob reaches the matching path' );
		unlike( $textj, qr/u\.txt:/, 'and excludes paths outside the glob' );
	}

	# --- throughput: a rare literal over a generated corpus ------------------
	my $perf = "$work/perf";
	make_path($perf);
	capture( 'git', '-C', $perf, 'init', '-q' );
	my $line = ( "alpha beta gamma delta epsilon zeta eta theta\n" x 4 );
	my $body = $line x 40;
	for my $i ( 0 .. 999 ) {
		my $sub = sprintf( "%s/d%04d", $perf, int( $i / 50 ) );
		make_path($sub) unless -d $sub;
		my $content = $body;
		$content =~ s/eta theta/eta needle-xyz-42/ if $i == 500;
		put_file( sprintf( "%s/f%04d.txt", $sub, $i ), $content );
	}
	my $t0 = time();
	my ( $pc, $po, $pe ) = capture(
		$bin, '--root', $perf, '--target', '.', '--pattern', 'needle-xyz-42'
	);
	my $elapsed = time() - $t0;
	is( $pc, 0, 'the throughput helper scan succeeds' ) or diag($pe);
	like( $po, qr/needle-xyz-42/, 'and finds the one matching line' );
	diag( sprintf( 'helper scanned 1000 files in %.3fs', $elapsed ) );
	cmp_ok( $elapsed, '<', 2.0, 'the native prefilter scans the corpus quickly' );
}

done_testing();

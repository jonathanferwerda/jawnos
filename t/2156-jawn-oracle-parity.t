# tests-for: qa/ui/oracle_parity.pl qa/ui/NOTES.md docs/compositor-backed-engine.md docs/AGENTS-web.md t/2156-jawn-oracle-parity.t
# covers:    jawn-oracle cross-engine parity: the same fixture page rendered
#            by oracle_probe (jawn-web), the Chromium probe and the Qt
#            WebEngine probe must produce one Oracle::judge verdict.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/qa/ui/oracle_parity.pl";
ok(-f $script, 'qa/ui/oracle_parity.pl exists');
is(system($^X, '-c', $script), 0, 'the parity script compiles');
my $src = read_file($script);
like($src, qr/Oracle::judge/, 'it judges every engine with the shared Oracle::judge');
like($src, qr/Ui->probe/, 'the Chromium engine runs the QA probe');
like($src, qr/Ui->qtwebengine/, 'the Qt WebEngine engine runs the QA probe');
like($src, qr/sub fixture_html/, 'it carries the clean and dirty fixture pages');
like($src, qr/eq 'charm'/, 'and the charm-fact fixture page');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
my $bin = "$root/engine/target/debug/examples/oracle_probe";
my $built = length($cargo) && -x $bin;
if (length($cargo) && !-x $bin) {
	my $out = `'$cargo' build --offline --manifest-path '$root/engine/Cargo.toml' -p jawn-web --example oracle_probe -j 4 2>&1`;
	$built = ($? >> 8) == 0 ? 1 : 0;
	diag(substr($out, -800)) unless $built;
}
ok($built || !length $cargo, 'the oracle_probe example is built (or no cargo is installed)');

require "$root/qa/lib/Ui.pm";
my $have_chromium = (Ui::chromium()
	&& scalar grep { -x "$_/node" } split /:/, ($ENV{'PATH'} || '')) ? 1 : 0;
my $have_qt = (Ui::xvfb() && Ui::qt_available()) ? 1 : 0;
diag('parity engines: jawnweb'
	. ($have_chromium ? ',chromium' : '')
	. ($have_qt ? ',qtwebengine' : ''));
my $want = 1 + $have_chromium + $have_qt;

sub run_parity {
	my (@args) = @_;
	my $cmd = join(' ', $^X, $script, map { "'$_'" } @args);
	my $out = `$cmd 2>/dev/null`;
	return ($? >> 8, $out);
}

my $expect_dirty = 'image_alt,overflow,small_targets,unlabeled_controls,unlabeled_inputs';

SKIP: {
	skip 'oracle_probe example is not built', 9 + 2 * $want unless $built;

	my ($rc, $out) = run_parity('--engine', 'jawnweb,chromium,qtwebengine',
		'--fixture', 'dirty', '--json', '--expect', $expect_dirty);
	is($rc, 0, 'dirty parity run exits 0');
	my $r = eval { JSON::PP->new->decode($out) };
	is(ref $r, 'HASH', 'dirty run prints one JSON object');
	is($r->{'verdict'}, $expect_dirty, 'the dirty fixture yields the five invariant rules');
	ok($r->{'agreement'}, 'all available engines agree on the dirty fixture');
	is($r->{'engines_available'}, $want, 'every installed engine took part');
	for my $name ('jawnweb',
		($have_chromium ? 'chromium' : ()),
		($have_qt ? 'qtwebengine' : ())) {
		ok($r->{'engines'}{$name}{'available'}, "$name is available");
		is(join(',', @{ $r->{'engines'}{$name}{'rules'} || [] }), $expect_dirty,
			"$name returns the same rules");
	}

	my @clean_engines = ('jawnweb', ($have_chromium ? 'chromium' : ()));
	($rc, $out) = run_parity('--engine', join(',', @clean_engines),
		'--fixture', 'clean', '--json', '--expect', 'none');
	is($rc, 0, 'clean parity run exits 0');
	my $c = eval { JSON::PP->new->decode($out) };
	is(ref $c, 'HASH', 'clean run prints one JSON object');
	is($c->{'verdict'}, '', 'the clean fixture has no findings');
	ok($c->{'agreement'}, 'the clean verdict agrees across engines');
}

my $have_charm = 1 + $have_chromium + $have_qt;
SKIP: {
	skip 'oracle_probe example is not built', 5 + 2 * $have_charm unless $built;
	skip 'no charm-fact engine is installed', 5 + 2 * $have_charm unless $have_charm;
	my $expect_charm = 'copy_help_bloat,visual_flat_palette';
	my @charm_engines = ('jawnweb', ($have_chromium ? 'chromium' : ()),
		($have_qt ? 'qtwebengine' : ()));
	my ($crc, $cout) = run_parity('--engine', join(',', @charm_engines),
		'--fixture', 'charm', '--json', '--expect', $expect_charm);
	is($crc, 0, 'charm parity run exits 0');
	my $cr = eval { JSON::PP->new->decode($cout) };
	is(ref $cr, 'HASH', 'charm run prints one JSON object');
	is($cr->{'verdict'}, $expect_charm, 'the charm fixture yields the two charm rules');
	ok($cr->{'agreement'}, 'all available charm-fact engines agree');
	is($cr->{'engines_available'}, $have_charm, 'every charm-fact engine took part');
	for my $name (@charm_engines) {
		ok($cr->{'engines'}{$name}{'available'}, "$name is available");
		is(join(',', @{ $cr->{'engines'}{$name}{'rules'} || [] }), $expect_charm,
			"$name returns the charm rules");
	}
}

done_testing();

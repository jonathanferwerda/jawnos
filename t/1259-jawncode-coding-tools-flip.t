# tests-for: perl/gb/coding_tools.jawncode perl/gb/coding_tools_generated.pl perl/gb/03_engines_and_tools.pl scripts/jawncode_emit_registry.pl lib/JawnOS/Domain/CapabilityLang.pm
# covers:    The coding-tool flip: @gb::coding_tools is built from the generated
#            data (perl/gb/coding_tools_generated.pl), and the generated data is
#            compiled from the checked-in perl/gb/coding_tools.jawncode. The
#            fallback still supplies the JSON example; the source owns the
#            description and the surfaces a prompt may offer the verb on. The
#            source bootstraps byte-for-byte from the fallback, the runtime
#            matches it row for row, and --coding-check / --coding-module-check
#            refuse a stale source or module.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use JawnOSTest;

my $root   = root();
my $script = "$root/scripts/jawncode_emit_registry.pl";
my $source = "$root/perl/gb/coding_tools.jawncode";
my $module = "$root/perl/gb/coding_tools_generated.pl";

my @live      = @gb::coding_tools;
my @fallback  = @gb::coding_tools_fallback;
my @generated = @gb::coding_tools_generated;

sub run_script {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	my $stdout = do { local $/; <$out> };
	my $stderr = do { local $/; <$err> };
	waitpid($pid, 0);
	my $rc = $? >> 8;
	return ($rc, (defined $stdout ? $stdout : '') . (defined $stderr ? $stderr : ''));
}

sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or die "cannot read $path: $!\n";
	my $bytes = do { local $/; <$fh> };
	close $fh;
	return $bytes;
}

ok(-f $source, 'the jawncode coding-tool source is checked in') or BAIL_OUT("missing $source");
ok(-f $module, 'the generated coding-tool module is checked in') or BAIL_OUT("missing $module");

is($gb::coding_tools_source, 'generated', 'the runtime coding tools are built from the generated data');

# ---- the pinned count -------------------------------------------------------
is(scalar @live,      25, 'the runtime coding-tool registry holds 25 rows');
is(scalar @fallback,  25, 'the hand-written fallback holds 25 rows');
is(scalar @generated, 25, 'the generated data holds 25 rows');

# ---- the generated module is data only -------------------------------------
sub has_code {
	my ($value) = @_;
	return 0 unless ref $value;
	return 1 if ref $value eq 'CODE';
	return 1 if ref $value eq 'HASH' && grep { has_code($_) } values %{$value};
	return 1 if ref $value eq 'ARRAY' && grep { has_code($_) } @{$value};
	return 0;
}
ok(!has_code(\@generated), 'the generated rows carry data, never code');
ok(!(grep { exists $_->{'verify'} } @generated),
	'coding-tool rows carry no app-action verify clause');

# ---- the source is the input, the fallback is the bootstrap ----------------
my ($out, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
close $out;
my ($rc, $log) = run_script('--coding-out', $tmp);
is($rc, 0, 'the source bootstraps from the fallback') or diag($log);
is(slurp($tmp), slurp($source), 'and the bootstrap is byte-identical to the checked-in source');

my ($mrc, $mlog) = run_script('--coding-module-out', "$tmp.module");
is($mrc, 0, 'the module builds from the source') or diag($mlog);
is(slurp("$tmp.module"), slurp($module), 'and is byte-identical to the checked-in module');
unlink "$tmp.module";

# ---- the runtime matches the fallback, row for row -------------------------
for my $i (0 .. $#fallback) {
	my $fb = $fallback[$i];
	my $live = $live[$i] || {};
	my $gen  = $generated[$i] || {};
	my $want_surfaces = ref $fb->{'surfaces'} eq 'ARRAY' ? $fb->{'surfaces'} : ['coding'];
	is($live->{'name'}, $fb->{'name'}, "row $i keeps the name $fb->{name}");
	is($live->{'desc'}, $fb->{'desc'}, "$fb->{name} keeps its description");
	is_deeply($live->{'surfaces'}, $want_surfaces, "$fb->{name} keeps the surfaces it declares");
	is($live->{'example'}, $fb->{'example'}, "$fb->{name} keeps its JSON example");
	is_deeply($gen, $live, "row $i is the generated row");
}

# ---- every row names a surface a prompt filters, and both are in use -------
my %on;
foreach my $t (@fallback) {
	my $surfaces = ref $t->{'surfaces'} eq 'ARRAY' ? $t->{'surfaces'} : ['coding'];
	ok(scalar(@$surfaces), "$t->{name} names at least one surface");
	foreach my $s (@$surfaces) {
		ok($s eq 'coding' || $s eq 'watch', "$t->{name} names only coding or watch");
		$on{$s}++;
	}
}
ok($on{'coding'}, 'some rows are offered to a conversation');
ok($on{'watch'}, 'some rows are offered to the error watch');

# ---- the source, not the fallback, owns the surfaces -----------------------
{
	my $text = slurp($source);
	my @forms = $text =~ /\(define-capability\s+\(([^)\s]+)\)/g;
	is_deeply(\@forms, [ map { $_->{'name'} } @fallback ], 'one form per row, in the fallback order');
	like($text, qr/\(surfaces :coding :watch\)\n  \(does \(tool "list"\)\)/,
		'a watch row carries both surfaces and its tool marker');
	unlike($text, qr/\(surfaces[^)]*:peer/, 'no coding row reaches the peer surface');
}

# ---- the checks refuse drift and a missing module --------------------------
my ($crc, $clog) = run_script('--coding-check', '--coding-module-check');
is($crc, 0, 'the source and module checks pass') or diag($clog);

{
	my ($fh2, $drift) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	close $fh2;
	my $text = slurp($source);
	$text =~ s/\(desc "list the files/(desc "list the files (changed/;
	open(my $w, '>', $drift) or die $!;
	print $w $text;
	close $w;
	my ($drc, $dlog) = run_script('--coding-check', '--coding', $drift);
	isnt($drc, 0, 'a changed form is refused');
	like($dlog, qr/drift|does not compile/, 'and the refusal names the drift or the compile error');
}

{
	my ($drc, $dlog) = run_script('--coding-module-check', '--coding-module', '/nonexistent/coding_tools.pl');
	isnt($drc, 0, 'a missing module is refused');
	like($dlog, qr/not found/, 'naming the missing file');
}

done_testing();

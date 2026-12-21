# tests-for: lib/JawnOS/Domain/CapabilityLang.pm perl/gb/guide_tools_generated.pl perl/gb/guide_tools.jawncode perl/gb/03_engines_and_tools.pl scripts/jawncode_emit_registry.pl
# covers:    The guide-tool flip: @gb::guide_tools is built from the generated
#            data (perl/gb/guide_tools_generated.pl), and the generated data is
#            compiled from the checked-in perl/gb/guide_tools.jawncode. An edit
#            to a form in a temporary source reaches a temporary module; the
#            fallback supplies only example, planned, peer and non-prose argument
#            examples. @gb::guide_tools matches the fallback for the current
#            data, and --tools-check / --tools-module-check refuse a stale source
#            or module.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use JawnOSTest;

# JawnOSTest loads gb.pl, which requires perl/gb/03_engines_and_tools.pl. That
# part reads perl/gb/guide_tools_generated.pl and builds @gb::guide_tools from
# it, so the array under test is the flipped one.
my $root   = root();
my $script = "$root/scripts/jawncode_emit_registry.pl";
my $source = "$root/perl/gb/guide_tools.jawncode";
my $module = "$root/perl/gb/guide_tools_generated.pl";

my @live      = @gb::guide_tools;
my @fallback  = @gb::guide_tools_fallback;
my @generated = @gb::guide_tools_generated;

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

ok(-f $module, 'the generated guide-tool module is checked in') or BAIL_OUT("missing $module");
ok(-f $source, 'the jawncode guide-tool source is checked in') or BAIL_OUT("missing $source");
ok(-f "$root/perl/gb/03_engines_and_tools.pl", 'the guide-tool part is present');

is($gb::guide_tools_source, 'generated', 'the runtime guide tools are built from the generated data');

# ---- the pinned count -------------------------------------------------------
is(scalar @live,      102, 'the runtime guide-tool registry holds 102 rows');
is(scalar @fallback,  102, 'the hand-written fallback holds 102 rows');
is(scalar @generated, 102, 'the generated data holds 102 rows');

# ---- the generated module is data only -------------------------------------
my $JSON = JSON::PP->new->canonical;

# Whether anything in a data tree is a coderef. A tool's args may hold arrays and
# hashes, but never code: the module is data only.
sub has_code {
	my ($value) = @_;
	return 0 unless ref $value;
	return 1 if ref $value eq 'CODE';
	return 1 if ref $value eq 'HASH' && grep { has_code($_) } values %{$value};
	return 1 if ref $value eq 'ARRAY' && grep { has_code($_) } @{$value};
	return 0;
}

ok(
	!(grep { ref $_ ne 'HASH' } @generated),
	'every generated guide-tool row is a hash',
);
ok(
	!(grep { ref($_->{'args'}) ne 'HASH' } @generated),
	'every generated row carries its args',
);
ok(
	!(grep { has_code($_->{'args'}) } @generated),
	'the generated module carries no coderef in args',
);
ok(
	!(grep { exists $_->{'verify'} } @generated),
	'guide-tool rows carry no app-action verify clause',
);

# ---- the runtime rows follow the generated source --------------------------
# The fallback is only the home of the JSON `example`, the `planned` marker, the
# `peer` flag and any non-prose argument example, so a source edit may change
# desc/args prose without failing this test.
my %live_by_name = map { ($_->{'name'} // '') => $_ } @live;

my @mismatch;
for my $fb (@fallback) {
	my $name = $fb->{'name'} // '';
	my $live = $live_by_name{$name};
	push @mismatch, "$name: missing from the runtime registry" unless $live;
	next unless $live;
	push @mismatch, "$name: example differs"
		if ($fb->{'example'} // '') ne ($live->{'example'} // '');
	push @mismatch, "$name: planned presence differs"
		if (exists $fb->{'planned'}) != (exists $live->{'planned'});
	push @mismatch, "$name: peer presence differs"
		if (exists $fb->{'peer'}) != (exists $live->{'peer'});
}
is_deeply(\@mismatch, [], 'the runtime registry carries every fallback row with its example/planned/peer fields')
	or diag join("\n", @mismatch[0 .. ($#mismatch > 9 ? 9 : $#mismatch)]);

# The live array is the generated one, not a copy of the fallback.
is_deeply(\@live, \@generated, '@gb::guide_tools is the generated data');

# ---- the checked-in jawncode source -----------------------------------------
my $read_back = subs::capability_lang_read(slurp($source));
ok($read_back->{ok}, 'the guide-tool source parses') or diag explain [ $read_back->{errors} ];

my $compiled = subs::capability_lang_compile(slurp($source));
ok($compiled->{ok}, 'the guide-tool source compiles') or diag explain [ $compiled->{errors} ];
is(scalar @{ $read_back->{forms} || [] }, scalar(@{ $compiled->{capabilities} || [] }),
	'one define-capability form per compiled capability');
my @source_names = sort map { $_->{name} // '' } @{ $compiled->{capabilities} || [] };
my @tool_names   = sort map { $_->{'name'} // '' } @fallback;
my %source_name = map { $_ => 1 } @source_names;
my @missing = grep { !$source_name{$_} } @tool_names;
is_deeply(\@missing, [], 'the compiled forms name every fallback guide tool');

# ---- the checked-in source and module are current ---------------------------
{
	my ($rc, $msg) = run_script('--tools-check');
	is($rc, 0, '--tools-check matches the checked-in source') or diag $msg;
}
{
	my ($rc, $msg) = run_script('--tools-module-check');
	is($rc, 0, '--tools-module-check matches the checked-in module') or diag $msg;
}

# A deliberately mutated copy of each is refused, and the drift is reported.
{
	my ($fh, $mutated) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	my $text = slurp($source);
	$text =~ s/\(desc "open one app's window"\)/(desc "open one app window now")/;
	print {$fh} $text;
	close $fh;
	my ($rc, $msg) = run_script('--tools-check', '--tools', $mutated);
	is($rc, 1, '--tools-check refuses a mutated source');
	like($msg, qr/drift|first difference/, 'the source drift is reported');
}
{
	# The source is the input, not just a pin: an edit reaches the generated data.
	my ($fh, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	my $text = slurp($source);
	$text =~ s/\(desc "open one app's window"\)/(desc "open one app window now")/;
	print {$fh} $text;
	close $fh;
	my ($mfh, $mod) = tempfile(SUFFIX => '.pl', UNLINK => 1);
	close $mfh;
	my ($rc, $msg) = run_script('--tools', $tmp, '--tools-module-out', $mod);
	is($rc, 0, 'an edited guide-tool source compiles') or diag $msg;
	like(slurp($mod), qr/open one app window now/,
		'the generated guide-tool module follows the source, not the fallback');
}
{
	my ($fh, $mutated) = tempfile(SUFFIX => '.pl', UNLINK => 1);
	print {$fh} slurp($module) . "\n# mutation\n";
	close $fh;
	my ($rc, $msg) = run_script('--tools-module-check', '--tools-module', $mutated);
	is($rc, 1, '--tools-module-check refuses a mutated module');
	like($msg, qr/drift|first difference/, 'the module drift is reported');
}

done_testing();

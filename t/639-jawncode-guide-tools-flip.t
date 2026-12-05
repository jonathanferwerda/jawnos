# tests-for: perl/gb/guide_tools_generated.pl perl/gb/guide_tools.jawncode perl/gb/03_engines_and_tools.pl scripts/jawncode_emit_registry.pl
# covers:    The guide-tool flip: @gb::guide_tools is built from the generated
#            data (perl/gb/guide_tools_generated.pl), and is identical to the
#            hand-written @gb::guide_tools_fallback in count, order, name, args,
#            desc, example and the derived voice group. The checked-in jawncode
#            source compiles to one capability per tool; the emitter's
#            --tools-check and --tools-module-check pass, and a mutated copy of
#            either is refused.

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
is(scalar @live,      47, 'the runtime guide-tool registry holds 47 rows');
is(scalar @fallback,  47, 'the hand-written fallback holds 47 rows');
is(scalar @generated, 47, 'the generated data holds 47 rows');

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

# ---- field-by-field equivalence, in order -----------------------------------
sub row_mismatch {
	my ($old, $new, $label) = @_;
	for my $field (qw(name desc example)) {
		return "$label: $field differs"
			if (($old->{$field} // '') ne ($new->{$field} // ''));
	}
	return "$label: args differ"
		if $JSON->encode($old->{'args'} || {}) ne $JSON->encode($new->{'args'} || {});
	return "$label: planned presence differs"
		if (exists $old->{'planned'}) != (exists $new->{'planned'});
	my $old_group = subs::voice_verb_group($old->{'name'} // '');
	my $new_group = subs::voice_verb_group($new->{'name'} // '');
	return "$label: voice group $new_group != $old_group"
		if $old_group ne $new_group;
	return '';
}

my @mismatch;
for my $i (0 .. $#fallback) {
	my $label = ($fallback[$i]->{'name'} // '?') . " ($i)";
	last if $i > $#live;
	my $why = row_mismatch($fallback[$i], $live[$i], $label);
	push @mismatch, $why if length $why;
}
push @mismatch, 'the runtime registry is shorter than the fallback'
	if @live < @fallback;
push @mismatch, 'the runtime registry is longer than the fallback'
	if @live > @fallback;

is_deeply(\@mismatch, [], 'the generated registry reproduces every fallback field in order')
	or diag join("\n", @mismatch[0 .. ($#mismatch > 9 ? 9 : $#mismatch)]);

# The live array is the generated one, not a copy of the fallback.
is_deeply(\@live, \@generated, '@gb::guide_tools is the generated data');

# ---- the checked-in jawncode source -----------------------------------------
my $read_back = subs::capability_lang_read(slurp($source));
ok($read_back->{ok}, 'the guide-tool source parses') or diag explain [ $read_back->{errors} ];
is(scalar @{ $read_back->{forms} || [] }, scalar(@fallback),
	'one define-capability form per guide tool');

my $compiled = subs::capability_lang_compile(slurp($source));
ok($compiled->{ok}, 'the guide-tool source compiles') or diag explain [ $compiled->{errors} ];
my @source_names = sort map { $_->{name} // '' } @{ $compiled->{capabilities} || [] };
my @tool_names   = sort map { $_->{'name'} // '' } @fallback;
is_deeply(\@source_names, \@tool_names, 'the compiled forms name exactly the guide tools');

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
	print {$fh} slurp($source) . "\n; mutation\n";
	close $fh;
	my ($rc, $msg) = run_script('--tools-check', '--tools', $mutated);
	is($rc, 1, '--tools-check refuses a mutated source');
	like($msg, qr/drift|first difference/, 'the source drift is reported');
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

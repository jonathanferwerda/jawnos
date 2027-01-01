#!/usr/bin/perl
# tests-for: scripts/charm_gate.pl docs/ferwerda-charm-roadmap.md
# covers:    The charm gate at scale: a 1000-rule pack (--rules) judges a
#            40-file / 200-line change in under 3 seconds. An anchored synthetic
#            rule still refuses its matching line (the word index never hides a
#            match), anchors are case-insensitive necessary conditions, class
#            scopes a rule to a file family, a bad rule pack exits 2, and the
#            report lists every rule (the built-in rules plus the pack).

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;
use Time::HiRes qw(time);

my $root = abs_path("$FindBin::Bin/..");
my $gate = "$root/scripts/charm_gate.pl";
my $gate_src = read_file($gate);
like($gate_src, qr/sub build_rule_index/, 'the gate indexes rules by anchor word');
like($gate_src, qr/--rules/, 'and takes a rule pack (--rules)');
like($gate_src, qr/sub file_class/, 'and scopes rules by file class');
like($gate_src, qr/sub prepare_diff_lines/, 'and reads one batch diff for the change set');

sub run_gate {
	my (@args) = @_;
	my $cmd = join(' ', $^X, $gate, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}

sub git_in {
	my ($dir, @args) = @_;
	my $cmd = join(' ', 'git', '-C', $dir, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}

sub commit_all {
	my ($dir, $msg) = @_;
	git_in($dir, 'add', '-A');
	my ($rc, $out) = git_in($dir, 'commit', '-qm', $msg);
	die "test commit failed: $out" if $rc != 0;
	my (undef, $sha) = git_in($dir, 'rev-parse', 'HEAD');
	$sha =~ s/\s+//g;
	return $sha;
}

my $dir = tempdir(CLEANUP => 1);
git_in($dir, 'init', '-q');
git_in($dir, 'config', 'user.email', 'charm-speed@test');
git_in($dir, 'config', 'user.name', 'Test');
git_in($dir, 'config', 'commit.gpgsign', 'false');
make_path("$dir/qa/ui", "$dir/lib", "$dir/public/js/manager");
write_file("$dir/qa/ui/charm_baseline.json", JSON::PP->new->encode({ version => 1, entries => [] }));

my @names;
for my $i (1 .. 40) {
	my $name = sprintf('lib/Mod%02d.pm', $i);
	push @names, $name;
	write_file("$dir/$name", "package subs;\n"
		. "sub keep_${i} { return 'That clip was empty. Press the mic and try again.'; }\n"
		. "1;\n");
}
write_file("$dir/public/js/manager/base.js", "var baseThing = 'clear words here';\n");
my $base = commit_all($dir, 'base');

# A 1000-rule pack: 897 rules with their own word, 100 rules sharing the common
# anchor 'return' (a hot anchor the index must still serve fast), and three
# rules with a real hit, a case test and a js-only class.
my @rules;
for my $i (1 .. 897) {
	push @rules, {
		rule => "syn-$i", pattern => '\bsynword' . $i . '\b', flags => 'i',
		anchors => [ "synword$i" ], detail => 'synthetic rule', fix => 'fix synthetic',
	};
}
for my $i (1 .. 100) {
	push @rules, {
		rule => "hot-$i", pattern => '\breturn\s+zzz_bad_' . $i . '\b', flags => 'i',
		anchors => [ 'return' ], detail => 'synthetic hot-anchor rule', fix => 'fix synthetic',
	};
}
push @rules, {
	rule => 'wombat-crime', pattern => '\bwombat\s+crime\b', flags => 'i',
	anchors => [ 'wombat' ], detail => 'synthetic match rule', fix => 'say what happened',
};
push @rules, {
	rule => 'kiwi-case', pattern => '\bkiwi\b', flags => 'i',
	anchors => [ 'kiwi' ], detail => 'synthetic case rule', fix => 'say what happened',
};
push @rules, {
	rule => 'js-only-flag', pattern => '\bjs_only_flag\b', flags => 'i',
	anchors => [ 'js_only_flag' ], class => [ 'js' ],
	detail => 'synthetic js-only rule', fix => 'say what happened',
};
is(scalar(@rules), 1000, 'the rule pack holds 1000 synthetic rules');
my $rules_file = "$dir/rules-1000.json";
write_file($rules_file, JSON::PP->new->utf8->canonical->encode(\@rules));

# 40 files x 5 clean changed lines = 200 changed lines.
for my $i (1 .. 40) {
	my $name = sprintf('lib/Mod%02d.pm', $i);
	write_file("$dir/$name", read_file("$dir/$name")
		. "sub clean_a_${i} { return 'still clear text here'; }\n"
		. "sub clean_b_${i} { return 'the clip is fine'; }\n"
		. "sub clean_c_${i} { return 'saved the note'; }\n"
		. "sub clean_d_${i} { return 'sheet updated'; }\n"
		. "sub clean_e_${i} { return 'all quiet'; }\n");
}
my $clean = commit_all($dir, 'clean change');

my $t0 = time;
my ($rc, $out) = run_gate('--root', $dir, '--range', "$base..$clean", '--rev', $clean,
	'--rules', $rules_file, '--today', '2026-12-25', '--json');
my $elapsed = time - $t0;
my $doc = eval { JSON::PP->new->utf8->decode($out) };
is($rc, 0, sprintf('a clean change passes the 1003-rule gate (%.2f s)', $elapsed)) or diag($out);
ok($elapsed < 3.0, sprintf('the 1000-rule gate finished in %.3f s (budget 3 s)', $elapsed));
# The built-in promoted rules are the `rule => 'name'` entries in the gate.
my @builtin = ($gate_src =~ /\brule\s*=>\s*'([a-z0-9-]+)'/g);
ok(scalar(@builtin) >= 3, 'the gate still declares its built-in rules (' . scalar(@builtin) . ')');
is(ref $doc eq 'HASH' ? scalar @{ $doc->{'source_rules'} || [] } : 0,
	scalar(@builtin) + 1000,
	'the report lists every built-in rule plus the 1000-rule pack');
is(ref $doc eq 'HASH' ? ($doc->{'source_files_judged'} // 0) : 0, 40, 'and judged all 40 changed files');
ok(ref $doc eq 'HASH' && $doc->{'ok'}, 'and answers ok');

# The word index never hides a match: a synthetic anchored rule still refuses.
write_file("$dir/lib/Mod07.pm", read_file("$dir/lib/Mod07.pm")
	. "sub bad_one { return 'the wombat crime'; }\n");
my $hit = commit_all($dir, 'wombat line');
($rc, $out) = run_gate('--root', $dir, '--range', "$clean..$hit", '--rev', $hit,
	'--rules', $rules_file, '--today', '2026-12-25', '--json');
is($rc, 1, 'an anchored synthetic rule refuses its matching line');
my $hd = eval { JSON::PP->new->utf8->decode($out) };
my $hv = ref $hd eq 'HASH' ? ($hd->{'violations'}[0] || {}) : {};
is($hv->{'rule'}, 'wombat-crime', 'the refusal names the synthetic rule');
is($hv->{'path'}, 'lib/Mod07.pm', 'and the file');
ok(($hv->{'line'} // 0) > 0, 'and the line');

# Anchors are case-insensitive: a line with 'Kiwi' (capital K) is refused by an
# anchor of 'kiwi'.
write_file("$dir/lib/Mod11.pm", read_file("$dir/lib/Mod11.pm")
	. "sub fruit { return 'Kiwi fruit'; }\n");
my $case = commit_all($dir, 'kiwi line');
($rc, $out) = run_gate('--root', $dir, '--range', "$hit..$case", '--rev', $case,
	'--rules', $rules_file, '--today', '2026-12-25', '--json');
is($rc, 1, 'an anchor matches case-insensitively');
$hd = eval { JSON::PP->new->utf8->decode($out) };
$hv = ref $hd eq 'HASH' ? ($hd->{'violations'}[0] || {}) : {};
is($hv->{'rule'}, 'kiwi-case', 'and the case rule refuses it');

# Class scope: js_only_flag in a Perl module is not the js-only rule's business;
# in a manager JS file it is.
write_file("$dir/lib/Mod13.pm", read_file("$dir/lib/Mod13.pm")
	. "sub not_js { return 'js_only_flag in perl'; }\n");
my $pmflag = commit_all($dir, 'js flag in perl');
($rc, $out) = run_gate('--root', $dir, '--range', "$case..$pmflag", '--rev', $pmflag,
	'--rules', $rules_file, '--today', '2026-12-25', '--json');
is($rc, 0, 'a js-only rule does not judge a Perl module') or diag($out);
write_file("$dir/public/js/manager/flag.js", "var thing = 'js_only_flag in js';\n");
my $jsflag = commit_all($dir, 'js flag in js');
($rc, $out) = run_gate('--root', $dir, '--range', "$pmflag..$jsflag", '--rev', $jsflag,
	'--rules', $rules_file, '--today', '2026-12-25', '--json');
is($rc, 1, 'and it refuses the same shape in a js file');
$hd = eval { JSON::PP->new->utf8->decode($out) };
$hv = ref $hd eq 'HASH' ? ($hd->{'violations'}[0] || {}) : {};
is($hv->{'rule'}, 'js-only-flag', 'under the js-only rule');

# A bad rule pack exits 2 and says why.
write_file("$dir/rules-bad.json", JSON::PP->new->encode([ { rule => 'broken' } ]));
($rc, $out) = run_gate('--root', $dir, '--range', "$base..$clean", '--rev', $clean,
	'--rules', "$dir/rules-bad.json", '--today', '2026-12-25');
is($rc, 2, 'a rules pack without a pattern is refused with exit 2');
like($out, qr/needs a name and a pattern|does not compile/, 'and says why');
write_file("$dir/rules-bad2.json", JSON::PP->new->encode(
	[ { rule => 'unclosed', pattern => 'bad[regex' } ]));
($rc, $out) = run_gate('--root', $dir, '--range', "$base..$clean", '--rev', $clean,
	'--rules', "$dir/rules-bad2.json", '--today', '2026-12-25');
is($rc, 2, 'a pattern that does not compile is refused with exit 2');

# The built-in rules still fire through the index with the pack loaded.
write_file("$dir/lib/Mod17.pm", read_file("$dir/lib/Mod17.pm")
	. "sub flat_copy { return 'An error occurred.'; }\n");
my $builtin = commit_all($dir, 'flat copy');
($rc, $out) = run_gate('--root', $dir, '--range', "$jsflag..$builtin", '--rev', $builtin,
	'--rules', $rules_file, '--today', '2026-12-25', '--json');
is($rc, 1, 'the built-in flat-error rule still refuses with a 1000-rule pack');
$hd = eval { JSON::PP->new->utf8->decode($out) };
$hv = ref $hd eq 'HASH' ? ($hd->{'violations'}[0] || {}) : {};
is($hv->{'rule'}, 'no-flat-error-copy', 'and names the built-in rule');

done_testing();

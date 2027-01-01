#!/usr/bin/perl
# tests-for: public/js/manager/dialog.js public/css/manager.css scripts/charm_gate.pl docs/ferwerda-charm-roadmap.md
# covers:    Ferwerda Charm armed-delete rule: a delete button never opens a dialog.
#            jawnosArmDelete/jawnosDisarmDelete arm the button red on the first press
#            (label + aria-pressed, not colour alone) and the second press confirms
#            (keyboard Enter/Space/Escape, blur, 2.4 s timeout, one armed at a time,
#            a disabled button never arms, original text and aria-label come back),
#            and scripts/charm_gate.pl refuses a new delete-dialog call.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $dialog = read_file("$root/public/js/manager/dialog.js");
my $css = read_file("$root/public/css/manager.css");
my $gate_src = read_file("$root/scripts/charm_gate.pl");
my $doc = read_file("$root/docs/ferwerda-charm-roadmap.md");

# --- the shared helper -------------------------------------------------------
like($dialog, qr/function jawnosArmDelete\(button, on_confirm, options\)/,
	'jawnosArmDelete is the one armed delete');
like($dialog, qr/function jawnosDisarmDelete\(button, options\)/,
	'with a disarm that puts the button back');
like($dialog, qr/jawnosDialogT\(options\.label \|\| 'Press again to delete'\)/,
	'the armed label names the second press instead of colour alone');
like($dialog, qr/\.attr\('armed', 'yes'\)\.attr\('aria-pressed', 'true'\)\.addClass\('jawnos_armed'\)/,
	'the armed state carries the attribute, aria-pressed and the red class');
like($dialog, qr/if \(prev\.aria !== undefined\) \{ b\.attr\('aria-label', label\); \}/,
	'an existing aria-label is turned into the armed name');
like($dialog, qr/if \(b\.prop\('disabled'\) \|\| b\.is\(':disabled'\)\) \{ return false; \}/,
	'a disabled button never arms');
like($dialog, qr/\$\('\.jawnos_armed'\)\.not\(b\)\.each\(function\(\) \{ jawnosDisarmDelete/,
	'only one delete is armed at a time');
like($dialog, qr/options\.timeout \|\| 2400/,
	'the armed state disarms itself after 2.4 s by default');
like($dialog, qr/e\.key === 'Escape'/,
	'Escape disarms');
like($dialog, qr/e\.key === 'Enter' \|\| e\.key === ' '/,
	'Enter or Space confirms on any element too');
like($dialog, qr/b\.on\('blur\.jawnosArm'/,
	'a blur disarms');
like($dialog, qr/jawnosDisarmDelete\(b, options\);[\s\S]{0,80}?if \(typeof on_confirm === 'function'\) \{ on_confirm\(\); \}/,
	'the second press confirms only after the disarm');
like($dialog, qr/if \(prev\.text !== undefined\) \{ b\.text\(prev\.text\); \}/,
	'and the button gets its own text back');
like($dialog, qr/if \(prev\.aria !== undefined\) \{ b\.attr\('aria-label', prev\.aria\); \}/,
	'and its own aria-label');

# --- the red state -----------------------------------------------------------
like($css, qr/button\.jawnos_armed,/,
	'manager.css styles the armed delete');
like($css, qr/background-color: var\(--danger, #c53030\) !important;/,
	'it turns red over an app tint');

# --- the rule in the gate and the roadmap ------------------------------------
like($gate_src, qr/rule => 'delete-armed-not-dialog'/,
	'charm_gate promotes the armed-delete rule');
like($gate_src, qr/throw\\s\+\[\^'"\]\{0,30\}\?\\baway/,
	'catching delete, remove, forget, purge, throw-away and clear-all dialogs');
like($gate_src, qr/use jawnosArmDelete\(button, do_delete\)/,
	'with a fix naming the helper');
like($doc, qr/delete-armed-not-dialog/,
	'the roadmap states the armed-delete rule');
like($doc, qr/jawnosArmDelete/,
	'and names the helper');
like($doc, qr/Press again to delete/,
	'and the armed label');

# --- the gate really refuses a delete dialog and passes the armed press ------
my $gate = "$root/scripts/charm_gate.pl";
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
git_in($dir, 'config', 'user.email', 'test@example.invalid');
git_in($dir, 'config', 'user.name', 'Test');
make_path("$dir/qa/ui", "$dir/lib", "$dir/public/js/manager");
write_file("$dir/qa/ui/charm_baseline.json", JSON::PP->new->utf8->canonical->pretty->encode({ version => 1, entries => [] }));
write_file("$dir/lib/Thing.pm", "package subs;\n"
	. "sub keep_me { return 'That clip was empty. Press the mic and try again.'; }\n"
	. "1;\n");
my $base = commit_all($dir, 'base');

# a new delete asked in the house dialog is refused
write_file("$dir/public/js/manager/thing.js",
	"\$(document).on('click', '.thing_delete', function() {\n"
	. "\tjawnosConfirm(jawnosT('Delete this thing?'), function() { run(); });\n"
	. "});\n");
my $bad = commit_all($dir, 'a delete dialog');
my ($rc, $out) = run_gate('--root', $dir, '--range', "$base..$bad", '--rev', $bad,
	'--today', '2027-01-01', '--json');
is($rc, 1, 'a new delete dialog is refused by the charm gate');
my $r = eval { JSON::PP->new->utf8->decode($out) };
is(ref $r, 'HASH', 'the refusal prints JSON');
my $v = $r->{'violations'}[0] || {};
is($v->{'path'}, 'public/js/manager/thing.js', 'the refusal names the file');
is($v->{'rule'}, 'delete-armed-not-dialog', 'under the armed-delete rule');
is($v->{'line'}, 2, 'and the line');
like($v->{'evidence'}, qr/Delete this thing/, 'and the evidence');
like($v->{'fix'}, qr/jawnosArmDelete/, 'and a fix naming the armed helper');

# the armed press and a non-delete question pass
write_file("$dir/public/js/manager/thing.js",
	"\$(document).on('click', '.thing_delete', function() {\n"
	. "\tjawnosArmDelete(this, function() { run(); });\n"
	. "});\n"
	. "\$(document).on('click', '.thing_rename', function() {\n"
	. "\tjawnosConfirm('Rename this thing?', function() { run(); });\n"
	. "});\n");
my $good = commit_all($dir, 'armed delete and a rename question');
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$good", '--rev', $good,
	'--today', '2027-01-01', '--json');
is($rc, 0, 'the armed delete and a non-delete question pass the gate');

done_testing();

#!/usr/bin/perl
# tests-for: scripts/doc_append.pl docs/AGENTS-concurrency.md
# covers:    the doc-append helper for docs-only slices - append a line or block
#            inside a named section (rebase-friendly hunk), idempotent repeat,
#            section created when missing, and opposite-order appends to two
#            sections producing the same file.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use IO::Select;
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/doc_append.pl";
ok(-f $script, 'doc_append.pl exists');

sub read_raw {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $d = <$fh>;
	close $fh;
	return defined $d ? $d : '';
}

sub write_raw {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $data;
	close $fh;
}

sub run_doc_append {
	my (@args) = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, $^X, $script, @args);
	close $in;
	my $sel = IO::Select->new($out, $err);
	my ($so, $se) = ('', '');
	my $out_fd = fileno($out);
	while ($sel->count) {
		for my $fh ($sel->can_read(20)) {
			my $n = sysread($fh, my $chunk, 65536);
			if (!defined $n || $n == 0) { $sel->remove($fh); next; }
			if (fileno($fh) == $out_fd) { $so .= $chunk } else { $se .= $chunk }
		}
	}
	waitpid($pid, 0);
	my $data = eval { JSON::PP->new->utf8->decode($so) };
	return ($? >> 8, $data, $se, $so);
}

my $tmp = tempdir(CLEANUP => 1);
my $base = "# Demo doc\n\n## Section A\n\nfirst A\n\n## Section B\n\nfirst B\n";
my $doc = "$tmp/demo.md";
write_raw($doc, $base);

my ($rc, $d, $err) = run_doc_append($doc, '--section', 'Section A', '--text', '- line A2', '--json');
is($rc, 0, 'append to section A exits 0') or diag("$err");
ok($d && $d->{ok} && $d->{changed} == 1, 'append reports changed');
is($d->{lines_added}, 1, 'one line added');
my $after = read_raw($doc);
my $a_pos = index($after, 'first A');
my $add_pos = index($after, '- line A2');
my $b_pos = index($after, '## Section B');
ok($a_pos >= 0 && $add_pos > $a_pos && $add_pos < $b_pos, 'line landed inside section A, before section B');
ok(index($after, 'first B') > $b_pos, 'section B content stays after its heading');
like($after, qr/first A\n\n- line A2\n\n## Section B/, 'blank lines separate the new line and the next heading');

($rc, $d, $err) = run_doc_append($doc, '--section', 'Section A', '--text', '- line A2', '--json');
is($rc, 0, 'repeating the append exits 0');
ok($d && $d->{changed} == 0, 'repeat append is a no-op');
is(read_raw($doc), $after, 'repeating the append changes nothing');

($rc, $d, $err) = run_doc_append($doc, '--section', 'Section B', '--text', "- line B2\n- line B3", '--json');
is($rc, 0, 'multi-line append to section B exits 0') or diag("$err");
is($d->{lines_added}, 2, 'two lines added');
my $after_b = read_raw($doc);
like($after_b, qr/first B\n\n- line B2\n- line B3\n\z/, 'multi-line block appends at the end of the last section');

($rc, $d, $err) = run_doc_append($doc, '--section', 'New Section', '--level', '3', '--text', 'created body', '--json');
is($rc, 0, 'missing section is created') or diag("$err");
ok($d && $d->{changed} == 1 && $d->{created_section}, 'section creation is reported');
like(read_raw($doc), qr/\n\n### New Section\n\ncreated body\n\z/, 'the new heading and body are appended at the end');

# Two slices appending to different sections in opposite order produce one file.
my $d1 = "$tmp/order1.md";
my $d2 = "$tmp/order2.md";
write_raw($d1, $base);
write_raw($d2, $base);
run_doc_append($d1, '--section', 'Section A', '--text', '- one A', '--json');
run_doc_append($d1, '--section', 'Section B', '--text', '- one B', '--json');
run_doc_append($d2, '--section', 'Section B', '--text', '- one B', '--json');
run_doc_append($d2, '--section', 'Section A', '--text', '- one A', '--json');
is(read_raw($d1), read_raw($d2), 'opposite-order section appends produce the same file');

($rc, $d, $err) = run_doc_append($doc, '--text', 'no section', '--json');
is($rc, 2, 'missing --section is a usage error');
($rc, $d, $err) = run_doc_append($doc, '--section', 'Section A', '--json');
is($rc, 2, 'missing --text is a usage error');
($rc, $d, $err) = run_doc_append("$tmp/nope.md", '--section', 'Section A', '--text', 'x', '--json');
is($rc, 1, 'a missing doc is a file error');

done_testing();

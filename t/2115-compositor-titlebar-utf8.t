# tests-for: desktop/compositor/titlebar.c desktop/compositor/titlebar.h
# covers:    the pure title-bar text helpers with UTF-8 titles: one fallback
#            glyph per code point for width, truncation and render.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $dir = "$root/desktop/compositor";
my $tb_h = read_file("$dir/titlebar.h");
my $tb_c = read_file("$dir/titlebar.c");

my $cc = $ENV{'CC'} || '';
if (!length $cc) {
	my $found = `command -v cc 2>/dev/null`;
	chomp $found;
	$cc = length $found ? $found : 'gcc';
}

like($tb_c, qr/^static int next_codepoint\(/m,
	'title bar text decodes UTF-8 code points');
like($tb_c, qr/while \(\*p != '\\0'\) \{\n\t\tnext_codepoint\(&p\);/,
	'width counts code points, not bytes');
like($tb_h, qr/Each UTF-8 code\n \* point counts as one glyph/,
	'and the header documents that rule');

subtest 'UTF-8 titles measure, truncate and render per code point' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $harness = "$tmp/titlebar_test.c";
	my $bin = "$tmp/titlebar_test";
	open(my $fh, '>', $harness) or die "$harness: $!";
	print {$fh} <<'C_END';
#include "titlebar.h"
#include <stdio.h>
#include <string.h>

static int failures = 0;
#define CHECK(expr) do { \
	if (!(expr)) { \
		fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #expr); \
		failures++; \
	} \
} while (0)

static int valid_utf8(const char *text) {
	const unsigned char *p = (const unsigned char *)text;
	while (*p != '\0') {
		unsigned char c = *p;
		if (c < 0x80) {
			p++;
		} else if ((c & 0xe0) == 0xc0 && (p[1] & 0xc0) == 0x80) {
			p += 2;
		} else if ((c & 0xf0) == 0xe0 && (p[1] & 0xc0) == 0x80
				&& (p[2] & 0xc0) == 0x80) {
			p += 3;
		} else if ((c & 0xf8) == 0xf0 && (p[1] & 0xc0) == 0x80
				&& (p[2] & 0xc0) == 0x80 && (p[3] & 0xc0) == 0x80) {
			p += 4;
		} else {
			return 0;
		}
	}
	return 1;
}

int main(void) {
	CHECK(jw_titlebar_text_width("") == 0);
	CHECK(jw_titlebar_text_width("AB") == 11);
	/* One em dash (3 bytes) is one fallback glyph, not three. */
	CHECK(jw_titlebar_text_width("\xe2\x80\x94") == 5);
	CHECK(jw_titlebar_text_width("A" "\xe2\x80\x94" "B") == 17);
	CHECK(jw_titlebar_text_width("\xf0\x9f\x98\x80") == 5);
	CHECK(jw_titlebar_text_width("\xff") == 5);
	CHECK(jw_titlebar_text_width("\xe2\x80") == 11);

	char label[64];
	CHECK(jw_titlebar_label("notes", "A\xe2\x80\x94very long window title here",
		60, false, label, sizeof(label)));
	CHECK(valid_utf8(label));
	CHECK(jw_titlebar_text_width(label) <= 60 - 2 * JW_TITLEBAR_PAD);
	CHECK(strstr(label, "..") != NULL);

	char tight[4];
	CHECK(jw_titlebar_label("", "\xe2\x80\x94\xe2\x80\x94", 400, false,
		tight, sizeof(tight)));
	CHECK(strcmp(tight, "\xe2\x80\x94") == 0);

	unsigned char plain[120 * 22 * 4];
	unsigned char utf8[120 * 22 * 4];
	memset(plain, 0, sizeof(plain));
	memset(utf8, 0, sizeof(utf8));
	CHECK(jw_titlebar_render(plain, 120, 22, 120 * 4, "", "?", true, false));
	CHECK(jw_titlebar_render(utf8, 120, 22, 120 * 4, "",
		"\xe2\x80\x94", true, false));
	CHECK(memcmp(plain, utf8, sizeof(plain)) == 0);

	if (failures > 0) {
		fprintf(stderr, "titlebar tests: %d failure(s)\n", failures);
		return 1;
	}
	printf("titlebar tests: ok\n");
	return 0;
}
C_END
	close $fh;

	my $cmd = "$cc -std=c11 -Wall -Wextra -Werror -I'$dir' '$dir/titlebar.c' '$harness' -o '$bin'";
	my $out = `$cmd 2>&1`;
	is($? >> 8, 0, 'titlebar.c compiles with the UTF-8 harness') or diag($out);
	my $run = `'$bin' 2>&1`;
	is($? >> 8, 0, 'the title-bar harness exits 0') or diag($run);
	like($run, qr/titlebar tests: ok/, 'UTF-8 titles measure and render per code point');
};

done_testing();

# tests-for: desktop/compositor/background.c desktop/compositor/background.h
# covers:    the pure compositor background helpers: #RRGGBB parsing and the
#            PPM loader, which accepts both binary P6 and ASCII P3 images into
#            BGRA pixels for the scene buffer.

use strict;
use warnings;

use File::Temp qw(tempdir);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";
my $dir = "$root/desktop/compositor";
my $bg_h = read_file("$dir/background.h");
my $bg_c = read_file("$dir/background.c");
my $root_main_c = read_file("$dir/main.c");

my $cc = $ENV{'CC'} || '';
if (!length $cc) {
	my $found = `command -v cc 2>/dev/null`;
	chomp $found;
	$cc = length $found ? $found : 'gcc';
}

like($bg_h, qr/^bool jw_load_ppm\(const char \*path, int \*width, int \*height,/m,
	'the pure PPM loader is declared');
like($bg_h, qr/ASCII P3/, 'the loader contract names ASCII P3 beside P6');
like($bg_h, qr/maxval 1\.\.65535/, 'and any PPM maxval scaled to 8 bits');
like($bg_c, qr/^static unsigned char scale_sample\(/m,
	'samples scale from the file maxval');
like($bg_c, qr/^static void decode_binary_row\(/m,
	'binary rows handle 8- and 16-bit samples');
like($bg_c, qr/strcmp\(magic, "P3"\)/, 'the loader recognises the P3 magic');
like($bg_c, qr/strcmp\(magic, "P6"\)/, 'and keeps the P6 magic');
like($bg_h, qr/^bool jw_cover_source\(int image_width, int image_height,/m,
	'the pure cover-fit helper is declared');
like($root_main_c, qr/jw_cover_source\(iw, ih, box\.width, box\.height, cover\)/,
	'and the compositor uses it for the background image');

subtest 'PPM P3 and P6 pixels load into BGRA' => sub {
	my $tmp = tempdir(CLEANUP => 1);
	my $harness = "$tmp/background_test.c";
	my $bin = "$tmp/background_test";
	open(my $fh, '>', $harness) or die "$harness: $!";
	print {$fh} <<'C_END';
#define _POSIX_C_SOURCE 200809L
#include "background.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int failures = 0;
#define CHECK(expr) do { \
	if (!(expr)) { \
		fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #expr); \
		failures++; \
	} \
} while (0)

static int write_bytes(const char *path, const unsigned char *body, size_t len) {
	FILE *out = fopen(path, "wb");
	if (out == NULL) {
		return 0;
	}
	size_t wrote = fwrite(body, 1, len, out);
	fclose(out);
	return wrote == len;
}

static void check_red_green(const unsigned char *p) {
	/* ARGB8888 little-endian bytes are B, G, R, A. */
	CHECK(p[0] == 0 && p[1] == 0 && p[2] == 255 && p[3] == 255);
	CHECK(p[4] == 0 && p[5] == 255 && p[6] == 0 && p[7] == 255);
}

int main(int argc, char **argv) {
	if (argc < 2) {
		return 2;
	}
	const char *dir = argv[1];
	char path[512];
	int w = 0, h = 0;
	unsigned char *pixels = NULL;
	char err[128] = {0};

	static const unsigned char p6[] =
		"P6\n# comment\n2 1\n255\n\xff\x00\x00\x00\xff\x00";
	snprintf(path, sizeof(path), "%s/p6.ppm", dir);
	CHECK(write_bytes(path, p6, sizeof(p6) - 1));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 2 && h == 1 && pixels != NULL);
	if (pixels != NULL) {
		check_red_green(pixels);
		free(pixels);
		pixels = NULL;
	}

	snprintf(path, sizeof(path), "%s/p3.ppm", dir);
	const char *p3 =
		"P3\n# note\n2 2\n255\n"
		"255 0 0  0 255 0\n"
		"0 0 255  255 255 255\n";
	CHECK(write_bytes(path, (const unsigned char *)p3, strlen(p3)));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 2 && h == 2 && pixels != NULL);
	if (pixels != NULL) {
		check_red_green(pixels);
		CHECK(pixels[8] == 255 && pixels[9] == 0 && pixels[10] == 0);
		CHECK(pixels[12] == 255 && pixels[13] == 255 && pixels[14] == 255);
		free(pixels);
		pixels = NULL;
	}

	snprintf(path, sizeof(path), "%s/p3-comment.ppm", dir);
	const char *p3_comment =
		"P3\n1 1\n255\n255 0 # red follows\n0\n";
	CHECK(write_bytes(path, (const unsigned char *)p3_comment,
		strlen(p3_comment)));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 1 && h == 1 && pixels != NULL);
	if (pixels != NULL) {
		CHECK(pixels[0] == 0 && pixels[1] == 0 && pixels[2] == 255);
		CHECK(pixels[3] == 255);
		free(pixels);
		pixels = NULL;
	}

	snprintf(path, sizeof(path), "%s/p2.ppm", dir);
	const char *p2 = "P2\n1 1\n255\n0\n";
	CHECK(write_bytes(path, (const unsigned char *)p2, strlen(p2)));
	CHECK(!jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(pixels == NULL);
	CHECK(strstr(err, "P3") != NULL);

	snprintf(path, sizeof(path), "%s/p3-range.ppm", dir);
	const char *p3_range = "P3\n1 1\n255\n256 0 0\n";
	CHECK(write_bytes(path, (const unsigned char *)p3_range,
		strlen(p3_range)));
	CHECK(!jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(pixels == NULL);

	snprintf(path, sizeof(path), "%s/p3-short.ppm", dir);
	const char *p3_short = "P3\n1 1\n255\n255 0\n";
	CHECK(write_bytes(path, (const unsigned char *)p3_short,
		strlen(p3_short)));
	CHECK(!jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(pixels == NULL);

	snprintf(path, sizeof(path), "%s/p3-100.ppm", dir);
	const char *p3_100 = "P3\n2 1\n100\n100 0 0 0 100 0\n";
	CHECK(write_bytes(path, (const unsigned char *)p3_100, strlen(p3_100)));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 2 && h == 1 && pixels != NULL);
	if (pixels != NULL) {
		check_red_green(pixels);
		free(pixels);
		pixels = NULL;
	}

	snprintf(path, sizeof(path), "%s/p3-1000.ppm", dir);
	const char *p3_1000 = "P3\n1 1\n1000\n500 0 0\n";
	CHECK(write_bytes(path, (const unsigned char *)p3_1000,
		strlen(p3_1000)));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 1 && h == 1 && pixels != NULL);
	if (pixels != NULL) {
		CHECK(pixels[0] == 0 && pixels[1] == 0 && pixels[2] == 128);
		CHECK(pixels[3] == 255);
		free(pixels);
		pixels = NULL;
	}

	snprintf(path, sizeof(path), "%s/p3-over.ppm", dir);
	const char *p3_over = "P3\n1 1\n100\n101 0 0\n";
	CHECK(write_bytes(path, (const unsigned char *)p3_over,
		strlen(p3_over)));
	CHECK(!jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(pixels == NULL);

	static const unsigned char p6_100[] =
		"P6\n2 1\n100\n" "\x64\x00\x00" "\x00\x64\x00";
	snprintf(path, sizeof(path), "%s/p6-100.ppm", dir);
	CHECK(write_bytes(path, p6_100, sizeof(p6_100) - 1));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 2 && h == 1 && pixels != NULL);
	if (pixels != NULL) {
		check_red_green(pixels);
		free(pixels);
		pixels = NULL;
	}

	static const unsigned char p6_16[] =
		"P6\n2 1\n65535\n"
		"\xff\xff" "\x00\x00" "\x00\x00"
		"\x00\x00" "\xff\xff" "\x00\x00";
	snprintf(path, sizeof(path), "%s/p6-16.ppm", dir);
	CHECK(write_bytes(path, p6_16, sizeof(p6_16) - 1));
	CHECK(jw_load_ppm(path, &w, &h, &pixels, err, sizeof(err)));
	CHECK(w == 2 && h == 1 && pixels != NULL);
	if (pixels != NULL) {
		check_red_green(pixels);
		free(pixels);
		pixels = NULL;
	}

	double cover[4] = {0, 0, 0, 0};
	/* A 16:9 image in a 4:3 box crops the sides, centred. */
	CHECK(jw_cover_source(1600, 900, 800, 600, cover));
	CHECK(cover[0] == 200.0 && cover[1] == 0.0
		&& cover[2] == 1200.0 && cover[3] == 900.0);
	/* A 4:3 image in a 16:9 box crops top and bottom, centred. */
	CHECK(jw_cover_source(800, 600, 1600, 900, cover));
	CHECK(cover[0] == 0.0 && cover[1] == 75.0
		&& cover[2] == 800.0 && cover[3] == 450.0);
	/* Matching aspects keep the whole image. */
	CHECK(jw_cover_source(640, 480, 1280, 960, cover));
	CHECK(cover[0] == 0.0 && cover[1] == 0.0
		&& cover[2] == 640.0 && cover[3] == 480.0);
	CHECK(!jw_cover_source(0, 10, 10, 10, cover));
	CHECK(!jw_cover_source(10, 10, 0, 10, cover));
	CHECK(!jw_cover_source(10, 10, 10, 10, NULL));

	CHECK(!jw_load_ppm("/tmp/jawnos-missing.ppm", &w, &h, &pixels, err,
		sizeof(err)));
	CHECK(pixels == NULL);

	if (failures > 0) {
		fprintf(stderr, "background tests: %d failure(s)\n", failures);
		return 1;
	}
	printf("background tests: ok\n");
	return 0;
}
C_END
	close $fh;

	my $cmd = "$cc -std=c11 -Wall -Wextra -Werror -I'$dir' '$dir/background.c' '$harness' -o '$bin'";
	my $out = `$cmd 2>&1`;
	is($? >> 8, 0, 'background.c compiles with the P3/P6 harness') or diag($out);
	my $run = `'$bin' '$tmp' 2>&1`;
	is($? >> 8, 0, 'the background harness exits 0') or diag($run);
	like($run, qr/background tests: ok/, 'P3 and P6 both decode into BGRA');
};

done_testing();

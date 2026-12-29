#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Reading.pm
# covers:    book kind detection, EPUB metadata/spine/chapter extraction (with
#            core IO::Uncompress::Unzip, no Archive::Zip dependency) and the
#            server-side PDF dispatch (no pdf.js client-extract marker). The DB-backed shelf/progress/session
#            subs mirror the gallery appointments file entries and are covered
#            by the route/controller contract tests.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use Archive::Zip qw(:ERROR_CODES);
use RepoSource;

my $root = repo_root();
my $file = "$root/lib/JawnOS/Domain/Reading.pm";
BAIL_OUT("Reading.pm missing at $file") unless -f $file;
require $file;

# --- kind detection -----------------------------------------------------------
is(subs::reading_book_kind({ type => 'epub' }), 'epub', 'epub by entry type');
is(subs::reading_book_kind({ type => 'pdf' }),  'pdf',  'pdf by entry type');
is(subs::reading_book_kind({ f => '/books/dune.epub' }), 'epub', 'epub by extension');
is(subs::reading_book_kind({ f => '/books/dune.PDF' }),  'pdf',  'pdf extension case-insensitive');
is(subs::reading_book_kind({ f => '/photos/a.jpg' }), '', 'jpg is not a book');
is(subs::reading_book_kind({ type => 'image', f => '/photos/a.jpg' }), '', 'image row is not a book');
is(subs::reading_book_kind({ type => 'book', f => '/books/x.epub' }), 'epub', 'generic book type resolves by extension');

# --- build a minimal valid EPUB in a temp dir ---------------------------------
my $dir = tempdir(CLEANUP => 1);
my $epub = "$dir/test.epub";

my $container = <<'XML';
<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>
XML

my $opf = <<'XML';
<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="bookid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="bookid">urn:uuid:reading-test</dc:identifier>
    <dc:title>Test Book</dc:title>
    <dc:creator>Jane Author</dc:creator>
    <dc:publisher>House Press</dc:publisher>
    <dc:language>en</dc:language>
  </metadata>
  <manifest>
    <item id="nav"  href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ch1"  href="ch1.xhtml"  media-type="application/xhtml+xml"/>
    <item id="ch2"  href="ch2.xhtml"  media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
    <itemref idref="ch2"/>
  </spine>
</package>
XML

my $nav = <<'XML';
<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<head><title>nav</title></head>
<body>
<nav epub:type="toc"><ol>
  <li><a href="ch1.xhtml">Chapter One</a></li>
  <li><a href="ch2.xhtml">Chapter Two</a></li>
</ol></nav>
</body>
</html>
XML

my $ch1 = <<'XML';
<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>Chapter One</title></head>
<body>
<h1>Chapter One</h1>
<p>Hello from the <em>first</em> chapter.</p>
</body>
</html>
XML

my $ch2 = <<'XML';
<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<head><title>Chapter Two</title></head>
<body>
<h1>Chapter Two</h1>
<p>Second chapter body text lives here.</p>
</body>
</html>
XML

my $zip = Archive::Zip->new();
$zip->addString('application/epub+zip', 'mimetype');
$zip->addString($container, 'META-INF/container.xml');
$zip->addString($opf,       'OEBPS/content.opf');
$zip->addString($nav,       'OEBPS/nav.xhtml');
$zip->addString($ch1,       'OEBPS/ch1.xhtml');
$zip->addString($ch2,       'OEBPS/ch2.xhtml');
my $rc = $zip->writeToFileNamed($epub);
is($rc, AZ_OK, 'epub fixture zip written');

# --- extract and assert -------------------------------------------------------
my $res = subs::reading_extract_epub($epub);
ok($res && $res->{ok}, 'epub extracted ok') or diag($res && $res->{error});
is($res->{format}, 'epub', 'format epub');
is($res->{title}, 'Test Book', 'dc:title metadata');
is($res->{author}, 'Jane Author', 'dc:creator author metadata');
is($res->{publisher}, 'House Press', 'dc:publisher metadata');
is(scalar @{$res->{chapters}}, 2, 'two spine chapters');
is($res->{chapters}[0]{title}, 'Chapter One', 'first chapter title');
is($res->{chapters}[1]{title}, 'Chapter Two', 'second chapter title');
like($res->{chapters}[0]{html}, qr/Hello from/, 'chapter one reflowed body text');
like($res->{chapters}[0]{html}, qr/first/, 'chapter one inline emphasis text kept');
like($res->{chapters}[1]{html}, qr/Second chapter body/, 'chapter two reflowed body text');
unlike($res->{chapters}[0]{html}, qr/<script/i, 'no script survives cleaning');

my $disp = subs::reading_extract_book($epub);
is($disp->{format}, 'epub', 'extract_book dispatches epub server-side');

# The Android app's bundled Perl has no Archive::Zip; the EPUB reader must use
# core IO modules and compile without it.
my $reading_src = read_file($file);
unlike($reading_src, qr/^\s*use\s+Archive::Zip\b/m, 'Reading.pm does not depend on Archive::Zip at load time');
like($reading_src, qr/IO::Uncompress::Unzip/, 'Reading.pm reads EPUB zips with core IO::Uncompress::Unzip');

my $pdf = subs::reading_extract_book('/nonexistent/book.pdf');
is($pdf->{format}, 'pdf', 'pdf dispatch format');
ok($pdf->{ok}, 'pdf dispatch ok even when no text is extracted');
ok(!$pdf->{client_extract}, 'no pdf.js marker: home JawnOS::PDF::Text server extractor');
is(ref($pdf->{chapters}), 'ARRAY', 'pdf chapters array');

my $bad = subs::reading_extract_book('/nonexistent/book.mobi');
ok(!$bad->{ok}, 'unsupported format rejected');

done_testing();

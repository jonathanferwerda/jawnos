# tests-for: templates/configure/plat_setting_list.html.ep perl/help/topics_configure.pl
# covers:    the Image editing role on the Plat -> AI panel - its setting name,
#           label, capability and Test hint - and the help topic that names it.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $template = read_file("$root/templates/configure/plat_setting_list.html.ep");
my $help     = read_file("$root/perl/help/topics_configure.pl");

like( $template, qr/'image_edit_assistant'/, 'the Image editing role names its setting' );
like( $template, qr/'Image editing'/,        'the role carries the on-screen label' );
like( $template, qr/'image-edit'/,           'the role asks for the image-edit capability' );

like( $template, qr/Edit a tiny test image/, 'the Test hint describes an image edit' );

like( $template, qr/'text_to_image_assistant',\s*'Image generation',\s*'image'/, 'image generation keeps its role row' );

like( $help, qr/Image editing/, 'the help topic mentions Image editing' );

done_testing();

#!/usr/bin/env perl
# tests-for: public/js/manager/design/01_sketch.js public/js/manager/design/02_graph.js public/js/manager/design/02_ingest.js public/js/manager/design/03_view3d.js public/js/manager/design/04_analysis.js public/js/manager/design/05_library.js public/js/manager/design/packs/board.js public/js/manager/design/packs/demo.js public/js/manager/design/packs/house.js public/js/manager/design/packs/network.js public/js/manager/design/packs/sewing.js public/js/manager/design/packs/vehicle.js
# covers:    Design JS parts post-layout audit (job 00001258): every Design part
#            and pack avoids native browser prompts/alerts/confirms, carries no
#            stale old-layout ids (#design_bar / .design_body), puts a hint or
#            aria-label on the controls it builds in its own HTML, keeps no
#            hard-coded UI background colour in inline styles, and passes
#            node --check.

use strict;
use warnings;

use FindBin;
use Test::More;

my $root = "$FindBin::Bin/..";
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
my $have_node = defined $node && length $node && -x $node;

my @parts = qw(
	public/js/manager/design/01_sketch.js
	public/js/manager/design/02_graph.js
	public/js/manager/design/02_ingest.js
	public/js/manager/design/03_view3d.js
	public/js/manager/design/04_analysis.js
	public/js/manager/design/05_library.js
	public/js/manager/design/packs/board.js
	public/js/manager/design/packs/demo.js
	public/js/manager/design/packs/house.js
	public/js/manager/design/packs/network.js
	public/js/manager/design/packs/sewing.js
	public/js/manager/design/packs/vehicle.js
);

my $GLOBAL = qr/(?<![A-Za-z0-9_\$])(?:window\.)?(?:prompt|alert|confirm)\s*\(/;

foreach my $part (@parts) {
	my $path = "$root/$part";
	ok(-f $path, "$part exists") or next;
	my $src = '';
	if (open my $fh, '<', $path) { local $/; $src = <$fh>; close $fh; }

	# No native browser prompt/alert/confirm: the house asks through the
	# jawnosPrompt dialog, never the browser's own one.
	unlike($src, $GLOBAL, "$part uses no native window.prompt/alert/confirm");

	# No stale ids/classes from the old single-bar layout.
	unlike($src, qr/\bdesign_bar\b/, "$part carries no stale design_bar id");
	unlike($src, qr/\bdesign_body\b/, "$part carries no stale design_body class");

	# Every control literal in the part's HTML carries a hint or aria-label.
	# A bare jQuery skeleton (`$('<button class="button hover"></button>')`)
	# sets its hint with .attr('hint', ...) right after, so it is skipped when
	# the file does that.
	my $sets_hint = ($src =~ /\.attr\(\s*'hint'/ ? 1 : 0);
	my @missing;
	while ($src =~ /(<(?:input|select|textarea|button)\b[^>]*>)/g) {
		my $tag = $1;
		next if $tag =~ /\b(?:hint|aria-label|aria-labelledby)\s*=/;
		next if $sets_hint && $tag eq '<button class="button hover">';
		push @missing, $tag;
	}
	is(scalar @missing, 0, "$part gives every control it builds a hint or aria-label")
		or diag("controls without hint/aria-label:\n" . join("\n", @missing[0..($#missing > 4 ? 4 : $#missing)]));

	# No hard-coded UI background colour in an inline style (canvas drawing
	# colours are fine and stay as they are).
	unlike($src, qr/style\.cssText\s*=\s*'[^']*background\s*:\s*#[0-9a-fA-F]{3,6}/,
		"$part sets no hard-coded hex background in an inline style");

	SKIP: {
		skip 'node is not installed', 1 unless $have_node;
		my $err = `$node --check '$path' 2>&1`;
		is($?, 0, "node --check passes on $part") or diag($err);
	}
}

# The ingested Correct flow asks through the house dialog, not a browser prompt.
my $ingest = '';
if (open my $fh, '<', "$root/public/js/manager/design/02_ingest.js") { local $/; $ingest = <$fh>; close $fh; }
like($ingest, qr/jawnosPrompt\s*\(/, 'the ingest Correct flow asks through jawnosPrompt');
unlike($ingest, qr/window\.prompt/, 'the ingest Correct flow has no native window.prompt');

# The parts the audit touched now carry hints on their built controls.
foreach my $check (
	[ 'public/js/manager/design/03_view3d.js', qr/design_v3_section hover" hint=/, 'the 3D section button carries a hint' ],
	[ 'public/js/manager/design/04_analysis.js', qr/design_param_name" aria-label=/, 'the parameter name input carries an aria-label' ],
	[ 'public/js/manager/design/05_library.js', qr/design_library_bom hover" hint=/, 'the BOM button carries a hint' ],
	[ 'public/js/manager/design/02_graph.js', qr/design_graph_layout" hint=/, 'the graph auto-layout button carries a hint' ],
	[ 'public/js/manager/design/packs/house.js', qr/design_house_packet hover" hint=/, 'the house packet button carries a hint' ],
	[ 'public/js/manager/design/packs/sewing.js', qr/background:Canvas/, 'the sewing preview overlay uses theme-safe system colours' ],
) {
	my ($file, $re, $name) = @{$check};
	my $src = '';
	if (open my $fh, '<', "$root/$file") { local $/; $src = <$fh>; close $fh; }
	like($src, $re, $name);
}

done_testing();

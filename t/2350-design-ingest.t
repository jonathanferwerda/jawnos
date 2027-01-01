#!/usr/bin/env perl
# tests-for: lib/JawnOS/Domain/Design/Ingest.pm public/js/manager/design/02_ingest.js lib/JawnOS/Domain/Loader.pm lib/JawnOS/Routes/manager_design.pm lib/JawnOS/Controller/manager_design.pm docs/design-roadmap.md
# covers:    Design slice 3: the underlay picture layer, two-point calibration math
#            (px -> mm transform, round trip, refusals), the mandatory calibration
#            check, deterministic trace assist (threshold, simplify, straighten,
#            90 degree snap, close loops), primitive validation, candidate geometry
#            accept/correct/discard into the sketch layer, a mocked vision reply,
#            the privacy note and the ingest dispatcher.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

my $root = "$FindBin::Bin/..";

require "$root/lib/JawnOS/Domain/Design/Ingest.pm";
require "$root/lib/JawnOS/Domain/Design/Sketch.pm";

sub fixture_doc {
	return {
		version => 1, name => 'Ingest fixture', units => { display => 'cm' }, pack => 'house',
		layers => [
			{ kind => 'raster', id => 'underlay_1', ref => '' },
			{ kind => 'sketch', id => 'sketch_1', geometry => [], constraints => [] },
		],
		entities => [], params => {}, variants => [], exports => [],
	};
}

my $tools = subs::design_ingest_handle({ op => 'tools' });
ok( $tools->{ok}, 'tools answer ok' );
is( join(',', sort @{ $tools->{primitives} }), 'arc,circle,line,point,polyline', 'tools list the five primitives' );
like( $tools->{privacy}, qr/leave this machine only to the configured model role/, 'tools carry the privacy note' );
ok( (grep { $_ eq 'trace' } @{ $tools->{ops} }), 'tools list trace' );
ok( (grep { $_ eq 'accept' } @{ $tools->{ops} }), 'tools list accept' );

# --- Underlay picture ---------------------------------------------------------
my $doc = fixture_doc();
my $under = subs::design_ingest_underlay($doc, src => 'data:image/png;base64,AAAA', name => 'sketch.jpg', width_px => 800, height_px => 600, rotation_deg => 2);
ok( $under->{ok}, 'underlay set' );
is( $under->{underlay}{width_px}, 800, 'underlay keeps the pixel width' );
is( $under->{document}{layers}[0]{kind}, 'raster', 'the raster layer stays first' );
is( $under->{document}{layers}[0]{ref}, 'data:image/png;base64,AAAA', 'the raster layer carries the picture' );
is( $under->{document}{layers}[0]{underlay}, 1, 'the raster layer is marked the underlay' );
is( $under->{document}{ingest}{underlay}{name}, 'sketch.jpg', 'the ingest underlay holds the name' );
is( $under->{document}{layers}[1]{kind}, 'sketch', 'the sketch layer is untouched' );
my $rotated = subs::design_ingest_underlay($under->{document}, rotation_deg => 15);
is( $rotated->{document}{ingest}{underlay}{transform}{rotation_deg}, 15, 'the underlay rotates' );
is( $rotated->{document}{ingest}{underlay}{src}, 'data:image/png;base64,AAAA', 'the picture survives a transform edit' );

# --- Two-point calibration math ----------------------------------------------
my $cal = subs::design_ingest_calibration({ x => 0, y => 0 }, { x => 100, y => 0 }, 100, unit => 'mm');
ok( $cal->{ok}, 'axis calibration answers ok' );
is( $cal->{mm_per_px}, 1, '100 mm over 100 px is 1 mm/px' );
is( $cal->{px_distance}, 100, 'the pixel distance is kept' );
is( $cal->{rotation_deg}, 0, 'a horizontal pair has no rotation' );
my $mm = subs::design_ingest_px_to_mm($cal, { x => 25, y => 40 });
is( $mm->{x}, 25, 'px -> mm x' );
is( $mm->{y}, 40, 'px -> mm y' );
my $back = subs::design_ingest_mm_to_px($cal, $mm);
is( $back->{x}, 25, 'mm -> px round trips x' );
is( $back->{y}, 40, 'mm -> px round trips y' );

# cm and rotation: a vertical pair 2 cm apart turns the +y pixel axis into +x mm
my $cal2 = subs::design_ingest_calibration([ 10, 10 ], [ 10, 110 ], 2, unit => 'cm');
ok( $cal2->{ok}, 'rotated calibration answers ok' );
is( $cal2->{distance_mm}, 20, '2 cm is 20 mm' );
is( $cal2->{mm_per_px}, 0.2, '20 mm over 100 px is 0.2 mm/px' );
is( $cal2->{rotation_deg}, 90, 'a downward pair is a 90 degree rotation' );
my $r2 = subs::design_ingest_px_to_mm($cal2, { x => 10, y => 110 });
is( $r2->{x}, 20, 'the second point lands 20 mm along +x' );
is( $r2->{y}, 0, 'the rotation removes the pixel skew' );
my $q2 = subs::design_ingest_px_to_mm($cal2, { x => 60, y => 10 });
is( $q2->{x}, 0, 'a point right of the origin stays at x=0 in mm' );
is( $q2->{y}, -10, 'a point right of the origin maps to -y in the drawing' );

is( subs::design_ingest_calibration({ x => 5, y => 5 }, { x => 5, y => 5 }, 10)->{error}, 'coincident_points', 'the same spot refuses' );
is( subs::design_ingest_calibration({ x => 0, y => 0 }, { x => 10, y => 0 }, 0)->{error}, 'bad_distance', 'a zero distance refuses' );
is( subs::design_ingest_calibration({ x => 0, y => 0 }, { x => 10, y => 0 }, 5, unit => 'furlong')->{error}, 'bad_unit', 'an unknown unit refuses' );
is( subs::design_ingest_calibration({ x => 0, y => 0 }, undef, 5)->{error}, 'bad_points', 'one point refuses' );

# --- Calibration is mandatory ------------------------------------------------
my $uncal = subs::design_ingest_calibration_check($doc);
ok( !$uncal->{calibrated}, 'a fresh design is not calibrated' );
is( $uncal->{error}, 'not_calibrated', 'the check names the missing calibration' );
like( $uncal->{message}, qr/pick two points/, 'the check tells the person what to do' );
is( subs::design_ingest_trace($doc, polylines => [ [ [ 0, 0 ], [ 10, 0 ] ] ])->{error}, 'not_calibrated', 'trace refuses before calibration' );
is( subs::design_ingest_vision_read($doc)->{error}, 'not_calibrated', 'the vision read refuses before calibration' );

my $stored = subs::design_ingest_calibrate($doc, p1 => { x => 0, y => 0 }, p2 => { x => 100, y => 0 }, distance => 100, unit => 'mm');
ok( $stored->{ok}, 'calibration stores on the document' );
$doc = $stored->{document};
my $check = subs::design_ingest_calibration_check($doc);
ok( $check->{calibrated}, 'the design is calibrated' );
is( $check->{calibration}{mm_per_px}, 1, 'the stored calibration keeps the scale' );

# --- Primitive validation ----------------------------------------------------
my $val = subs::design_ingest_validate_primitives([
	{ type => 'point', x => 1, y => 2 },
	{ type => 'line', from => { x => 0, y => 0 }, to => { x => 3, y => 4 } },
	{ type => 'circle', centre => { x => 5, y => 5 }, radius => 2 },
	{ type => 'arc', centre => { x => 0, y => 0 }, radius => 4, start => 0, end => 90 },
	{ type => 'polyline', points => [ [ 0, 0 ], [ 1, 1 ], [ 2, 0 ] ] },
	{ type => 'circle', centre => { x => 1, y => 1 }, radius => 0 },
	{ type => 'spline', points => [] },
	'not an object',
], $check->{calibration}, frame => 'mm');
ok( $val->{ok}, 'valid primitives pass' );
is( scalar @{ $val->{primitives} }, 5, 'five primitives survive' );
is( $val->{rejected}, 3, 'three bad primitives are rejected' );
is( scalar @{ $val->{errors} }, 3, 'each rejection carries a reason' );
is( $val->{primitives}[1]{length_mm}, 5, 'a 3-4-5 line reports its length' );
like( $val->{errors}[0]{message}, qr/radius|missing its numbers/, 'the zero-radius circle is explained' );
like( $val->{errors}[1]{message}, qr/unknown primitive type 'spline'/, 'the spline is refused by name' );

my $pxval = subs::design_ingest_validate_primitives({ primitives => [
	{ type => 'segment', from => { x => 0, y => 0 }, to => { x => 100, y => 0 } },
	{ type => 'circle', centre => { x => 0, y => 0 }, radius => 50 },
] }, $check->{calibration}, frame => 'px');
ok( $pxval->{ok}, 'pixel primitives convert through the calibration' );
is( $pxval->{primitives}[0]{to}{x}, 100, 'the segment end is in mm' );
is( $pxval->{primitives}[1]{radius}, 50, 'the pixel radius is scaled to mm' );
is( subs::design_ingest_validate_primitives([ { type => 'point', x => 1, y => 1 } ], undef, frame => 'px')->{error}, 'not_calibrated', 'px frame without calibration refuses' );
my $json_val = subs::design_ingest_validate_primitives('{"primitives":[{"type":"point","x":7,"y":8}]}', undef, frame => 'mm');
ok( $json_val->{ok}, 'a JSON string of primitives validates' );
is( $json_val->{primitives}[0]{x}, 7, 'the JSON point keeps its x' );

# --- Deterministic trace -----------------------------------------------------
# A hand-drawn L in pixels: a 100x2 drift that straightens to horizontal, then
# a vertical leg.
my $trace = subs::design_ingest_trace($doc,
	polylines => [ [ [ 0, 0 ], [ 25, 0.4 ], [ 50, 0.9 ], [ 75, 1.5 ], [ 100, 2 ], [ 100, 50 ] ] ],
	tol_px => 0.5, straighten_deg => 3, close_tol_mm => 0.5, explode_lines => 1);
ok( $trace->{ok}, 'the trace answers ok' );
is( $trace->{candidate}{source}, 'trace', 'the trace lands as a trace candidate' );
is( $trace->{candidate}{status}, 'pending', 'the candidate is pending' );
is( scalar @{ $trace->{candidate}{primitives} }, 2, 'the L straightens to two lines' );
my $l1 = $trace->{candidate}{primitives}[0];
is( $l1->{from}{x}, 0, 'the first line starts at the origin' );
is( $l1->{to}{x}, 100, 'the first line keeps its length' );
is( $l1->{to}{y}, 0, 'the drift is snapped to horizontal' );
my $l2 = $trace->{candidate}{primitives}[1];
is( $l2->{to}{y} - $l2->{from}{y}, 50, 'the vertical leg keeps its length' );
is( $l2->{to}{x}, 100, 'the vertical leg is snapped to vertical' );
is( scalar @{ $trace->{document}{layers}[1]{geometry} }, 0, 'the sketch layer is untouched by the trace' );
is( scalar @{ subs::design_ingest_candidates($trace->{document})->{candidates} }, 1, 'one candidate waits on the document' );

# close_loops joins two near-touching open ends
my $closed = subs::design_ingest_close_loops([
	[ [ 0, 0 ], [ 10, 0 ], [ 10, 10 ] ],
	[ [ 10.2, 10.1 ], [ 0, 0.1 ] ],
], 0.5);
is( $closed->{joined}, 2, 'both close ends of the loop join' );
my $loop0 = $closed->{polylines}[0];
my $loop1 = $closed->{polylines}[1];
is( $loop0->[0]{x}, $loop1->[-1]{x}, 'the joined corner shares x' );
is( $loop0->[0]{y}, $loop1->[-1]{y}, 'the joined corner shares y' );

my $simp = subs::design_ingest_simplify([ [ 0, 0 ], [ 1, 0.05 ], [ 2, 0 ], [ 3, -0.05 ], [ 4, 0 ] ], 0.5);
is( scalar @$simp, 2, 'a near-straight run simplifies to its ends' );
my $keep = subs::design_ingest_simplify([ [ 0, 0 ], [ 1, 5 ], [ 2, 0 ] ], 0.5);
is( scalar @$keep, 3, 'a real corner is kept' );

# Threshold: a dark 4x4 block in a 10x10 grid yields one closed loop, and the
# loop traces into candidate geometry.
my @gray = (255) x 100;
for my $y (3 .. 6) { for my $x (3 .. 6) { $gray[$y * 10 + $x] = 20; } }
my $thr = subs::design_ingest_threshold({ w => 10, h => 10, data => \@gray }, 128);
ok( $thr->{ok}, 'the threshold answers ok' );
is( $thr->{ink_pixels}, 16, 'the 4x4 block is ink' );
is( scalar @{ $thr->{loops} }, 1, 'one closed loop surrounds the block' );
my $tgrid = subs::design_ingest_trace($doc, grid => { w => 10, h => 10, data => \@gray }, threshold => 128);
ok( $tgrid->{ok}, 'the thresholded grid traces' );
is( $tgrid->{trace}{source}, 'threshold', 'the trace names the threshold source' );
ok( scalar @{ $tgrid->{candidate}{primitives} } >= 1, 'the traced block lands as candidate geometry' );
is( subs::design_ingest_trace($doc)->{error}, 'no_trace_input', 'trace without input refuses' );
is( subs::design_ingest_threshold({ w => 0, h => 0, data => [] })->{error}, 'bad_grid', 'an empty grid refuses' );

# --- Candidate geometry: accept, correct, discard ----------------------------
my $cand = subs::design_ingest_candidate_add($doc, {
	source => 'vision',
	primitives => [
		{ type => 'line', from => { x => 0, y => 0 }, to => { x => 200, y => 0 } },
		{ type => 'circle', centre => { x => 100, y => 100 }, radius => 25 },
	],
	note => 'test candidate',
});
ok( $cand->{ok}, 'a candidate adds' );
is( $cand->{candidate}{id}, 'cand_1', 'the first candidate is cand_1' );
my $withcand = $cand->{document};
is( scalar @{ $withcand->{layers}[1]{geometry} }, 0, 'adding a candidate writes no geometry' );

my $acc = subs::design_ingest_candidate_accept($withcand, 'cand_1');
ok( $acc->{ok}, 'the candidate accepts' );
is( $acc->{candidate}{status}, 'accepted', 'the candidate is marked accepted' );
is( scalar @{ $acc->{ids} }, 2, 'two sketch entities are created' );
my $geom = $acc->{document}{layers}[1]{geometry};
is( scalar @$geom, 2, 'the sketch layer holds the two entities' );
is( $geom->[0]{type}, 'line', 'the sketch line is added' );
is( $geom->[0]{to}{x}, 200, 'the sketch line keeps its millimetres' );
is( $geom->[1]{type}, 'circle', 'the sketch circle is added' );
is( $geom->[1]{radius}, 25, 'the sketch circle keeps its radius' );
is( subs::design_ingest_candidate_accept($acc->{document}, 'cand_1')->{error}, 'already_resolved', 'a second accept refuses' );
is( subs::design_ingest_candidate_discard($acc->{document}, 'cand_1')->{error}, 'already_resolved', 'an accepted candidate cannot be discarded' );

my $cand2 = subs::design_ingest_candidate_add($acc->{document}, {
	source => 'trace', primitives => [ { type => 'polyline', points => [ [ 0, 0 ], [ 10, 0 ], [ 10, 10 ] ] } ],
});
my $corr = subs::design_ingest_candidate_accept($cand2->{document}, $cand2->{candidate}{id}, primitives => [
	{ type => 'line', from => { x => 0, y => 0 }, to => { x => 150, y => 0 } },
]);
ok( $corr->{ok}, 'a corrected accept answers ok' );
is( $corr->{candidate}{status}, 'corrected', 'the candidate is marked corrected' );
is( scalar @{ $corr->{document}{layers}[1]{geometry} }, 3, 'the correction adds one entity' );
is( $corr->{document}{layers}[1]{geometry}[2]{to}{x}, 150, 'the corrected line is the corrected length' );
is( subs::design_ingest_candidate_accept($cand2->{document}, $cand2->{candidate}{id}, primitives => [])->{error}, 'bad_correction', 'an empty correction refuses' );

my $cand3 = subs::design_ingest_candidate_add($acc->{document}, {
	source => 'vision', primitives => [ { type => 'point', x => 5, y => 5 } ],
});
my $disc = subs::design_ingest_candidate_discard($cand3->{document}, $cand3->{candidate}{id});
ok( $disc->{ok}, 'the candidate discards' );
is( $disc->{candidate}{status}, 'discarded', 'the candidate is marked discarded' );
is( scalar @{ $disc->{document}{layers}[1]{geometry} }, 2, 'discarding writes no geometry' );
is( subs::design_ingest_candidate_discard($doc, 'cand_99')->{error}, 'no_candidate', 'an unknown candidate refuses' );
is( subs::design_ingest_candidate_accept($doc, 'cand_1')->{error}, 'no_candidate', 'accepting an unknown candidate refuses' );

# --- Vision read (mocked) ----------------------------------------------------
my $vision = subs::design_ingest_vision_read($doc,
	image => 'data:image/png;base64,AAAA',
	mock_reply => "Here is the sketch:\n```json\n{\"primitives\":[{\"type\":\"line\",\"from\":{\"x\":0,\"y\":0},\"to\":{\"x\":300,\"y\":0}},{\"type\":\"circle\",\"centre\":{\"x\":50,\"y\":50},\"radius\":0},{\"type\":\"blob\"}]}\n```",
);
ok( $vision->{ok}, 'the mocked vision reply is accepted' );
is( $vision->{candidate}{source}, 'vision', 'the read lands as a vision candidate' );
is( $vision->{candidate}{status}, 'pending', 'the vision candidate is pending' );
is( scalar @{ $vision->{primitives} }, 1, 'one good primitive survives the read' );
is( $vision->{rejected}, 2, 'the bad primitives are rejected' );
is( $vision->{primitives}[0]{to}{x}, 300, 'the vision line is in mm' );
is( $vision->{model}, 'mock-vision', 'the mock model is named' );
like( $vision->{privacy}, qr/leave this machine only to the configured model role/, 'the vision read carries the privacy note' );
like( $vision->{note}, qr/accept, correct or discard/, 'the vision read says it is candidate only' );
is( scalar @{ $vision->{document}{layers}[1]{geometry} }, 0, 'the vision read writes no sketch geometry' );

my $bad = subs::design_ingest_vision_read($doc, image => 'data:image/png;base64,AAAA', mock_reply => 'I cannot read this picture');
is( $bad->{error}, 'bad_vision_reply', 'a non-JSON reply is refused' );
like( $bad->{message}, qr/trace it by hand/, 'the refusal says what to do next' );
my $down = subs::design_ingest_vision_read($doc, image => 'data:image/png;base64,AAAA', caller => sub { return (undef, 'no vision role configured') });
is( $down->{error}, 'model_unavailable', 'a missing model role is reported' );
like( $down->{message}, qr/deterministic trace works without a model/, 'the refusal offers the local trace' );
my $noimg = subs::design_ingest_vision_read({ version => 1, layers => [], ingest => { calibration => $check->{calibration} } });
is( $noimg->{error}, 'no_image', 'the vision read needs a picture' );

# --- Dispatcher ---------------------------------------------------------------
my $h = subs::design_ingest_handle({ op => 'calibrate', document => fixture_doc(), p1 => { x => 0, y => 0 }, p2 => { x => 50, y => 0 }, distance => 10, unit => 'cm' });
ok( $h->{ok}, 'the dispatcher calibrates' );
is( $h->{'calibration'}{mm_per_px}, 2, '10 cm over 50 px is 2 mm/px' );
is( $h->{document}{ingest}{calibration}{mm_per_px}, 2, 'the dispatcher stores the calibration on the document' );
my $hdoc = $h->{document};
is( subs::design_ingest_handle({ op => 'check', document => $hdoc })->{calibrated}, 1, 'the dispatcher check answers calibrated' );
my $hunder = subs::design_ingest_handle({ op => 'underlay', document => $hdoc, src => 'data:image/png;base64,BBBB', name => 'plan.jpg' });
ok( $hunder->{ok}, 'the dispatcher sets the underlay' );
is( $hunder->{document}{ingest}{underlay}{name}, 'plan.jpg', 'the dispatcher keeps the underlay name' );
my $htrace = subs::design_ingest_handle({ op => 'trace', document => $hunder->{document}, polylines => [ [ [ 0, 0 ], [ 25, 0 ] ] ], explode_lines => 1 });
ok( $htrace->{ok}, 'the dispatcher traces' );
is( $htrace->{candidate}{source}, 'trace', 'the dispatcher trace lands a candidate' );
my $hcands = subs::design_ingest_handle({ op => 'candidates', document => $htrace->{document} });
is( scalar @{ $hcands->{candidates} }, 1, 'the dispatcher lists the candidate' );
my $hacc = subs::design_ingest_handle({ op => 'accept', document => $htrace->{document}, id => $htrace->{candidate}{id} });
ok( $hacc->{ok}, 'the dispatcher accepts the candidate' );
is( $hacc->{candidate}{status}, 'accepted', 'the dispatcher accept marks it accepted' );
my $hval = subs::design_ingest_handle({ op => 'validate', document => $hdoc, primitives => [ { type => 'point', x => 100, y => 0 } ], frame => 'px' });
ok( $hval->{ok}, 'the dispatcher validates pixel primitives' );
is( $hval->{primitives}[0]{x}, 200, 'the dispatcher scales the pixel point to mm' );
my $hvision = subs::design_ingest_handle({ op => 'vision', document => $hunder->{document}, mock_reply => '{"primitives":[{"type":"point","x":10,"y":20}]}' });
ok( $hvision->{ok}, 'the dispatcher runs the vision read with a mock reply' );
is( $hvision->{candidate}{source}, 'vision', 'the dispatcher vision candidate is named' );
is( subs::design_ingest_handle({ op => 'bogus' })->{error}, 'unknown_op', 'an unknown op refuses' );
is( subs::design_ingest_handle({ op => 'trace' })->{error}, 'no_document', 'a trace without a document refuses' );
is( subs::design_ingest_handle({ op => 'discard', document => $hdoc, id => 'cand_9' })->{error}, 'no_candidate', 'discarding an unknown candidate refuses' );

done_testing();

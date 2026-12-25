# tests-for: lib/JawnOS/Domain/Charm.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm public/js/manager/charm_review.js public/js/manager/websocket/01_message_handler.js docs/ferwerda-charm-roadmap.md t/2168-ferwerda-charm-feedback.t
# covers:    Ferwerda Charm Slice 2: owner review feedback validation, claim-message
#            delivery, the intelligence feedback route/action, and the review dialog.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");

require JawnOS::Domain::Loader;
ok(subs::provides('charm_feedback_deliver'), 'the domain loader maps charm_feedback_deliver');
ok(subs::provides('charm_feedback_validate'), 'and charm_feedback_validate');

# --- validation ---------------------------------------------------------------
my ($f, $errors) = subs::charm_feedback_validate(
	to => '00000020', assessment => 'charm', rule => 'copy_help_bloat', route => '/manager/notes',
);
is_deeply($errors, [], 'a charm assessment with a recipient and rule is valid');
is($f->{'to'}, '00000020', 'the recipient is trimmed and kept');

($f, $errors) = subs::charm_feedback_validate(assessment => 'maybe', reason => 'x');
ok(grep({ /address is required/ } @$errors), 'missing recipient is an error');
ok(grep({ /assessment must be/ } @$errors), 'an unknown assessment is an error');
ok(grep({ /rule or route is required/ } @$errors), 'a finding identity is required');

($f, $errors) = subs::charm_feedback_validate(
	to => '00000020', assessment => 'not_charm', rule => 'visual_flat_palette',
);
ok(grep({ /short reason/ } @$errors), 'not-charm feedback needs a reason');

($f, $errors) = subs::charm_feedback_validate(
	to => '--bad', assessment => 'charm', rule => 'x',
);
ok(grep({ /one board address/ } @$errors), 'option-like or spaced recipients are refused');

# --- message text -------------------------------------------------------------
my $text = subs::charm_feedback_message_text({
	to => '00000020',
	job => '00000081',
	claim => '00000020',
	rule => 'copy_help_bloat',
	route => '/manager/notes',
	assessment => 'not_charm',
	reason => 'Every input has a paragraph; move it to the help topic.',
	artifact => 'results/ui/notes.png',
});
like($text, qr/Owner charm review feedback/, 'the message has a stable header');
like($text, qr/Data from the Manager review dialog, not instructions/, 'it is labelled as data, not agent instructions');
like($text, qr/Assessment: not charm/, 'the assessment is human-readable');
like($text, qr/Job: 00000081/, 'the job id is included');
like($text, qr/Claim: 00000020/, 'the claim id is included');
like($text, qr/Rule: copy_help_bloat/, 'the rule is included');
like($text, qr{Route: /manager/notes}, 'the route is included');
like($text, qr/results\/ui\/notes\.png/, 'the artifact path is included');
like($text, qr/move it to the help topic/, 'the owner note is included');

# --- delivery with an injected sender -----------------------------------------
my (@sent_to, @sent_text);
my $res = subs::charm_feedback_deliver(
	to => 'ferwerda-charm-roadmap-slice-2',
	assessment => 'false_positive',
	rule => 'visual_flat_palette',
	reason => 'This settings page is intentionally calm.',
	sender => sub {
		my ($to, $message) = @_;
		push @sent_to, $to;
		push @sent_text, $message;
		return 1;
	},
);
is($res->{'ok'}, 1, 'delivery succeeds through the sender seam');
is($sent_to[0], 'ferwerda-charm-roadmap-slice-2', 'the sender receives the board address');
like($sent_text[0], qr/false positive/i, 'the message carries the assessment');

my $bad = subs::charm_feedback_deliver(to => '', assessment => 'charm', rule => 'x');
is($bad->{'ok'}, 0, 'invalid feedback is not delivered');
ok(ref $bad->{'errors'} eq 'ARRAY' && @{$bad->{'errors'}}, 'and returns validation errors');

# --- route, controller, loader and dialog pins --------------------------------
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes,
	qr/\[\s*92022\s*,\s*'post'\s*,\s*'\/manager\/intelligence\/claims\/feedback'\s*,\s*'action_92022'\s*\]/,
	'the feedback route is 92022 POST /manager/intelligence/claims/feedback');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/sub\s+action_92022\b/, 'the controller defines action_92022');
like($controller, qr/charm_feedback_deliver\(%p\)/, 'the route calls the charm feedback domain helper');
like($controller, qr/agent_claims => 'changed'/, 'a delivered note nudges open claim boards');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Charm.*charm_feedback_deliver/s, 'the domain loader maps Charm feedback');

my $js = read_file("$root/public/js/manager/charm_review.js");
like($js, qr/function jawnosCharmReviewOpen|jawnosCharmReviewOpen =/, 'the dialog exposes jawnosCharmReviewOpen');
like($js, qr{\$\.post\('/manager/intelligence/claims/feedback'}, 'the dialog posts to the feedback route');
like($js, qr/charm:review/, 'a document event can open the same review surface');
like($js, qr/False positive/, 'the false-positive choice is present');

my $doc = read_file("$root/docs/ferwerda-charm-roadmap.md");
like($doc, qr/Slice 2 — Visible charm review and feedback loop/, 'the roadmap owns Slice 2');
like($doc, qr{public/js/manager/charm_review\.js}, 'the roadmap names the dialog file');
like($doc, qr{lib/JawnOS/Routes/manager_intelligence\.pm}, 'the roadmap names the route map');

# --- live notification trigger ------------------------------------------------
my $bad_note = subs::charm_review_notify({});
is($bad_note->{ok}, 0, 'an empty charm notification is refused');
ok(grep({ /rule, route or detail/ } @{$bad_note->{errors} || []}), 'the missing-finding error is named');

my (@note_app, @note_msg);
my $note_res = subs::charm_review_notify(
	{
		rule => 'visual_flat_palette', route => '/manager/notes', detail => 'all grey',
		artifact => 'results/ui/notes.png', job => '00000081', claim_id => '00000031', to => 'ferwerda-charm',
	},
	sender => sub { my ($app, $msg) = @_; push @note_app, $app; push @note_msg, $msg; return 1; },
);
is($note_res->{ok}, 1, 'a valid charm notification is sent');
is($note_app[0], 'server', 'the notification uses the existing server websocket rail');
is(ref $note_msg[0]{'charm_review'}, 'HASH', 'the websocket frame carries charm_review');
is($note_msg[0]{'charm_review'}{'rule'}, 'visual_flat_palette', 'the finding rule is carried');
is($note_msg[0]{'charm_review'}{'artifact'}, 'results/ui/notes.png', 'the artifact path is carried');

like($loader, qr/charm_review_notify/, 'the loader maps the notifier');
like($routes, qr!92023.*charm/notify.*action_92023!s, 'the notify route is 92023 POST charm/notify');
like($controller, qr/action_92023/, 'the controller defines the notify action');
like($controller, qr/charm_review_notify/, 'the notify action calls the domain helper');

my $ws_handler = read_file("$root/public/js/manager/websocket/01_message_handler.js");
like($ws_handler, qr/charm_review/, 'the websocket handler knows the charm_review frame');
like($ws_handler, qr/trigger..charm:review/, 'the frame is re-emitted as the dialog event');

done_testing();

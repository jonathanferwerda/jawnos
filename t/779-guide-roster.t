# tests-for: public/js/manager/page_agent.js perl/help.pl
# covers:    Slice 3 guide roster. The page agent harvests the controls it
#           enumerates into the __president/guide_roster_<app> setting -
#           pageAgentSnapshot for an attached page (fields, selects, buttons)
#           and pageAgentControls for a scoped panel (buttons) both feed
#           pageAgentRememberRoster, which caps the roster (60 entries,
#           ~7000 chars), skips an unchanged roster by hash and sends at most
#           once per 30 s per app, fire-and-forget. help::guide_roster_lines
#           cites up to 20 known controls for a scoped app in the prompt
#           (called from learned_tool_lines after the gesture lines), and
#           stays silent on a missing, malformed or wrongly-shaped roster.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require './perl/help.pl';

my $root = root();

sub source {
	my ($rel) = @_;
	return read_file("$root/$rel");
}

# ---- source pins: the JS harvest --------------------------------------------
my $agent = source('public/js/manager/page_agent.js');

like($agent, qr/function pageAgentRememberRoster\(app, controls\)/,
	'the page agent defines the roster harvest');
like($agent, qr/settingSetter\(\{ app: '__president', setting: 'guide_roster_' \+ safe, value: value \}\)/,
	'it stores the roster under __president/guide_roster_<app>');
like($agent, qr/\[\^a-z0-9_\]/,
	'the app key is sanitized to [a-z0-9_] before it names a setting');
like($agent, qr/roster\.length < 60/,
	'the roster is capped at 60 entries');
like($agent, qr/value\.length > 7000/,
	'the stored JSON is capped at about 7000 chars');
like($agent, qr/last\.hash === hash/,
	'an unchanged roster is skipped by its hash');
like($agent, qr/< 30000/,
	'a changed roster is throttled to once per 30 s per app');
like($agent, qr/type === 'select' && \$\.isArray\(c\.options\)/,
	'options are carried only for selects');

my ($controls_body) = $agent =~ /(function pageAgentControls\(panel\).*?\n\})\n/s;
ok($controls_body, 'the scoped-controls enumeration is found');
like($controls_body, qr/pageAgentRememberRoster\(app, catalogue\.controls\)/,
	'the scoped flow harvests its catalogue controls');

my ($snapshot_body) = $agent =~ /(function pageAgentSnapshot\(panel\).*?\n\})\n/s;
ok($snapshot_body, 'the attached-page snapshot is found');
like($snapshot_body, qr/pageAgentRememberRoster\(snapshot\.app, fields\.concat\(buttons\)\)/,
	'the attached flow harvests fields and buttons together');

# ---- source pins: the server prompt -----------------------------------------
my $help = help_source();
like($help, qr/sub guide_roster_lines \{/,
	'help.pl defines guide_roster_lines');
like($help, qr/setting => 'guide_roster_' \. \$safe/,
	'it reads the setting the browser harvests');

my ($learned) = $help =~ /(sub learned_tool_lines \{.*?\n\})\n/s;
ok($learned, 'learned_tool_lines is found');
like($learned, qr/guide_roster_lines\(\$app\)/,
	'learned_tool_lines calls guide_roster_lines for a scoped app');
my $gesture_at = index($learned, q{_ability_cap_notice(scalar @gesture_show});
my $roster_at = index($learned, 'guide_roster_lines($app)');
ok($gesture_at >= 0 && $roster_at > $gesture_at,
	'the roster call sits after the gesture lines');

# ---- guide_roster_lines: valid, oversized, malformed, missing ----------------
{
	my $seen;
	local *subs::setting_grabber = sub {
		my ($arg) = @_;
		$seen = $arg;
		return encode_json({
			app => 'music',
			timestamp => 123,
			controls => [
				{ key => 'b1', label => 'Play', type => 'button' },
				{ key => 'f1', label => "Say \"hi\"\nnow", type => 'TEXT' },
				{ key => 'f2', label => 'Mode', type => 'select', options => ['On', 'Off'] },
				{ key => '', label => '', type => 'text' },
				'not a control',
			],
		});
	};
	my $got = help::guide_roster_lines('music');
	is($seen->{'app'}, '__president', 'the roster is read from __president');
	is($seen->{'setting'}, 'guide_roster_music', 'under the harvested setting name');
	is($got,
		"  known controls on music (seen before): b1 \"Play\" (button); "
		. "f1 \"Say 'hi' now\" (text); f2 \"Mode\" (select) [On, Off]\n",
		'a valid roster is cited capped and cleaned');
}

{
	local *subs::setting_grabber = sub {
		return encode_json({
			app => 'music',
			controls => [ map { { key => "b$_", label => "Label$_", type => 'button' } } 1 .. 25 ],
		});
	};
	my $got = help::guide_roster_lines('music');
	like($got, qr/Label20/, 'the twentieth control is shown');
	unlike($got, qr/Label21/, 'the twenty-first control is capped out');
	like($got, qr/\(and 5 more\)/, 'the cap is said, not silent');
}

{
	local *subs::setting_grabber = sub { return '{not json' };
	is(help::guide_roster_lines('music'), '', 'malformed JSON cites nothing');
}
{
	local *subs::setting_grabber = sub { return '[]' };
	is(help::guide_roster_lines('music'), '', 'a non-object roster cites nothing');
}
{
	local *subs::setting_grabber = sub { return encode_json({ controls => 'nope' }) };
	is(help::guide_roster_lines('music'), '', 'a non-array controls cites nothing');
}
{
	local *subs::setting_grabber = sub { return undef };
	is(help::guide_roster_lines('music'), '', 'a missing roster cites nothing');
}
{
	my $calls = 0;
	local *subs::setting_grabber = sub { $calls++; return '' };
	is(help::guide_roster_lines(''), '', 'no app, no roster');
	is($calls, 0, 'and the setting is not even read');
}

{
	my $seen;
	local *subs::setting_grabber = sub {
		my ($arg) = @_;
		$seen = $arg;
		return encode_json({ controls => [ { key => 'b1', label => 'Go', type => 'button' } ] });
	};
	my $got = help::guide_roster_lines('My App');
	is($seen->{'setting'}, 'guide_roster_my_app',
		'the app slug mirrors the JS sanitization server-side');
	like($got, qr/known controls on my_app \(seen before\)/,
		'and the cited app is the sanitized one');
}

# ---- learned_tool_lines carries the roster for a scoped app -------------------
{
	local *subs::setting_grabber = sub {
		my ($arg) = @_;
		return '' unless ($arg->{'setting'} // '') eq 'guide_roster_music';
		return encode_json({ controls => [ { key => 'b1', label => 'Play', type => 'button' } ] });
	};
	like(help::learned_tool_lines(0, 'guide', 'music'),
		qr/known controls on music \(seen before\): b1 "Play" \(button\)/,
		'a scoped prompt cites the controls seen before');
	unlike(help::learned_tool_lines(0, 'guide', ''),
		qr/known controls on/,
		'an unscoped prompt cites no roster');
}

done_testing();

# tests-for: lib/JawnOS/Controller/manager_sound.pm perl/help/topics_apps.pl perl/help/topics_configure.pl
# covers:    the circle-to-look route's accessibility text preference over the
#            Vision image/region path, whitespace-only text falling back to the
#            existing image/region path, trimmed and bounded text input, error
#            responses without a screen grab, and the help text for the route.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use MIME::Base64 qw(encode_base64);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Controller/manager_sound.pm";

{ package CircleCtl;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef }, $class;
	}
	sub param { my ($self, $key) = @_; return $self->{'params'}{$key}; }
	sub render {
		my ($self, @args) = @_;
		my %args = @args;
		$self->{'json'} = ref $args{'json'} eq 'HASH' ? $args{'json'} : undef;
		return;
	}
}
package main;

sub run_look {
	my ($params, $reply, $err, $role_seen) = @_;
	my $c = CircleCtl->new($params);
	my @calls;
	my @grabs;
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::coding_screen_grab = sub { push @grabs, 1; return { ok => 1, width => 100, height => 100, data => 'raw' }; };
	local *Manager::companion_look_crop = sub { return { ok => 1, mime => 'image/webp', data => 'crop', width => 50, height => 50 }; };
	local *subs::ai_chat_role = sub {
		my ($role, $messages, $thinking) = @_;
		push @calls, { role => $role, messages => $messages, thinking => $thinking };
		return (ref $reply eq 'CODE' ? $reply->($role, $messages) : $reply, $err);
	};
	Manager::action_53061($c);
	$role_seen->{'calls'} = \@calls;
	$role_seen->{'grabs'} = \@grabs;
	return ($c, \@calls, \@grabs);
}

# --- text is preferred over an image/region capture ---------------------------
{
	my $image = encode_base64('x' x 200, '');
	my %seen;
	my ($c, $calls, $grabs) = run_look(
		{ text => "  Settings\nWi-Fi: Home\nBluetooth: On  ", image => $image, shape => 'ellipse',
		  x => '0.1', y => '0.1', w => '0.5', h => '0.5' },
		'  The Settings page shows Wi-Fi and Bluetooth.  ', undef, \%seen
	);
	is(scalar(@$calls), 1, 'the text path calls the model once');
	is($calls->[0]{'role'}, 'help_assistant', 'the house Guide text role answers from accessibility text');
	like($calls->[0]{'messages'}[0]{'content'}, qr/accessibility text|text visible/, 'the system prompt names the supplied text');
	like($calls->[0]{'messages'}[1]{'content'}, qr/oval \(ellipse\)/, 'the user prompt names the drawn shape');
	like($calls->[0]{'messages'}[1]{'content'}, qr/person drew/, 'the prompt says the person circled an area');
	like($calls->[0]{'messages'}[1]{'content'}, qr/This is the text visible inside that shape/, 'the prompt identifies the text as what is inside the shape');
	like($calls->[0]{'messages'}[1]{'content'}, qr/Settings\nWi-Fi: Home\nBluetooth: On/, 'the prompt includes the trimmed text');
	like($calls->[0]{'messages'}[1]{'content'}, qr/do not invent/i, 'the prompt forbids inventing text');
	ok(!exists $calls->[0]{'messages'}[1]{'images'}, 'no image is passed to the text model');
	is(scalar(@$grabs), 0, 'no screen grab happens when text is supplied');
	is($c->{'json'}{'ok'}, 1, 'the text path succeeds');
	is($c->{'json'}{'text'}, 'The Settings page shows Wi-Fi and Bluetooth.', 'the reply is trimmed and returned as text');
	ok(!exists $c->{'json'}{'error'}, 'no error is returned');
}

# --- whitespace-only text falls back to the current image path ---------------
{
	my $image = encode_base64('y' x 200, '');
	my %seen;
	my ($c, $calls, $grabs) = run_look(
		{ text => " \n\t ", image => $image, shape => 'square' },
		'a square picture', undef, \%seen
	);
	is(scalar(@$calls), 1, 'the image path calls the model once');
	is($calls->[0]{'role'}, 'visual_assistant', 'empty text uses the Vision role');
	ok(ref $calls->[0]{'messages'}[1]{'images'} eq 'ARRAY', 'the image is passed to Vision');
	is(scalar(@$grabs), 0, 'a client image needs no local screen grab');
	is($c->{'json'}{'ok'}, 1, 'the image fallback succeeds');
	is($c->{'json'}{'text'}, 'a square picture', 'with the Vision reply');
}

# --- empty text with a region falls back to the current region path ----------
{
	my %seen;
	my ($c, $calls, $grabs) = run_look(
		{ text => '', x => '0.1', y => '0.1', w => '0.5', h => '0.5', shape => 'rectangle' },
		'a region picture', undef, \%seen
	);
	is(scalar(@$grabs), 1, 'a region with no text still grabs the host screen');
	is($calls->[0]{'role'}, 'visual_assistant', 'the region fallback uses the Vision role');
	is($c->{'json'}{'ok'}, 1, 'the region fallback succeeds');
	is($c->{'json'}{'text'}, 'a region picture', 'with the Vision reply');
}

# --- text is bounded to 10000 characters --------------------------------------
{
	my %seen;
	my $long = 'a' x 10000 . 'b' x 5000;
	my ($c, $calls) = run_look({ text => $long, shape => 'circle' }, 'summary', undef, \%seen);
	my $user = $calls->[0]{'messages'}[1]{'content'};
	like($user, qr/\Q@{[ 'a' x 10000 ]}\E/, 'the first 10000 characters are kept');
	unlike($user, qr/b{100}/, 'text beyond the cap is dropped');
	ok(length($user) < 10600, 'the prompt stays bounded');
	is($c->{'json'}{'ok'}, 1, 'a long text still succeeds');
}

# --- text model failure returns the error shape, never a screen grab ---------
{
	my %seen;
	my ($c, $calls, $grabs) = run_look(
		{ text => 'Accessibility text here', x => '0.1', y => '0.1', w => '0.5', h => '0.5', shape => 'circle' },
		undef, 'the text model is down', \%seen
	);
	is(scalar(@$calls), 1, 'only the text model is asked');
	is($calls->[0]{'role'}, 'help_assistant', 'the failure came from the Guide text role');
	is(scalar(@$grabs), 0, 'a text failure does not grab the screen');
	is($c->{'json'}{'ok'}, 0, 'the failure returns ok 0');
	is($c->{'json'}{'error'}, 'the text model is down', 'with the model error');
}

# --- an empty model reply is also a failure, not a fallback -------------------
{
	my %seen;
	my ($c, $calls, $grabs) = run_look(
		{ text => 'Some visible text', image => encode_base64('z' x 200, '') },
		undef, undef, \%seen
	);
	is($c->{'json'}{'ok'}, 0, 'an empty text reply fails');
	like($c->{'json'}{'error'}, qr/text model returned nothing/, 'naming the text model');
	is(scalar(@$grabs), 0, 'still no screen grab');
}

# --- a thrown model call returns the error shape ------------------------------
{
	my %seen;
	my ($c, $calls, $grabs) = run_look(
		{ text => 'Some visible text' },
		sub { die "boom\n" }, undef, \%seen
	);
	is($c->{'json'}{'ok'}, 0, 'a thrown model call fails');
	like($c->{'json'}{'error'}, qr/boom/, 'with the thrown error');
}

# --- help topics describe the accessibility text preference ------------------
require "$root/perl/help.pl";
my $apps = help::get('intelligence');
my $apps_body = $apps ? join(' ', @{ $apps->{'body'} || [] }, @{ $apps->{'steps'} || [] }) : '';
like($apps_body, qr/accessibility text for what is inside the shape/, 'the companion help names the accessibility text look');
my $cfg = help::get('configure');
my $cfg_body = $cfg ? join(' ', @{ $cfg->{'body'} || [] }) : '';
like($cfg_body, qr/circle-to-look also uses the accessibility text/, 'the Configure help notes the circle-to-look text path');

done_testing();

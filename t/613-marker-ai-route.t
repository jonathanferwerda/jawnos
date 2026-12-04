# tests-for: lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm
# covers:    Marker's AI edit route: the row and action are wired, the action
#            trims the prompt, accepts a data URL or bare base64, clamps the
#            strength, asks exactly one image editing model (the named one,
#            else the first configured) without cascading, and answers either
#            a data-URL image or a sentence the page can show.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Util qw(b64_decode);

my $controller_file = "$FindBin::Bin/../lib/JawnOS/Controller/manager_misc13.pm";
my $routes_file     = "$FindBin::Bin/../lib/JawnOS/Routes/manager_misc13.pm";
my $controller = read_file($controller_file);
my $routes     = read_file($routes_file);

# --- the wiring ---------------------------------------------------------------
like($routes,
	qr/\[\s*44850\s*,\s*'post'\s*,\s*'\/manager\/marker\/ai\/edit'\s*,\s*'action_44850'\s*\]/,
	'the route row POSTs /manager/marker/ai/edit to action_44850');
like($controller, qr/^\s*sub\s+action_44850\b/m,
	'the controller defines action_44850');
like($controller, qr/\bai_image_edit\b/,
	'the action calls the image edit backend');
like($controller, qr/\bimage_edit_assistant\b/,
	'and reads the image editing role');

my $index_rows = 0;
for my $file (glob "$FindBin::Bin/../lib/JawnOS/Routes/*.pm") {
	my $src = read_file($file);
	$index_rows += () = $src =~ /\[\s*44850\s*,\s*'[^'\n]*'\s*,\s*'[^'\n]*'\s*,\s*'action_\d+'\s*\]/g;
}
is($index_rows, 1, 'no other route row uses index 44850');

# --- drive the action with a stand-in controller ------------------------------
# A route action is a sub in the Manager package; the controller is not part of
# the harness's core, so load it here and hand it the parameters a browser would
# POST.
require $controller_file;

package RouteTestController {
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

package main;

my $run = sub {
	my (%param) = @_;
	my $c = RouteTestController->new(param => \%param);
	Manager::action_44850($c);
	return $c->{'rendered'};
};

{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('edit-model', '') };
	local *subs::ai_image_edit  = sub { return ('PNG', 'image/png', undef) };

	my $got = $run->(prompt => "  \n ", image => 'QUJD');
	is($got->{'ok'}, 0, 'a blank prompt is refused');
	is($got->{'error'}, 'Tell me how the AI should change the drawing.',
		'and the page is told what to do');
}

{
	no warnings 'redefine';
	my %seen;
	local *subs::ai_role_models = sub { return ('edit-model', '') };
	local *subs::ai_image_edit  = sub {
		my ($opt) = @_;
		%seen = %$opt;
		return ('PNG', 'image/png', undef);
	};

	my $got = $run->(prompt => '  make it blue  ', image => 'data:image/png;base64,QUJD');
	is($got->{'ok'}, 1, 'a successful edit answers ok');
	like($got->{'image'}, qr/\Adata:image\/png;base64,/, 'the image is a PNG data URL');
	my ($payload) = $got->{'image'} =~ /\Adata:[^;]+;base64,(.*)\z/s;
	is(b64_decode($payload // ''), 'PNG', 'and it decodes to the model bytes');
	is($got->{'mime'}, 'image/png', 'the mime travels with it');
	is($got->{'model'}, 'edit-model', 'and the model that answered');

	is($seen{'prompt'}, 'make it blue', 'the prompt is trimmed before the call');
	is($seen{'image'}, 'QUJD', 'the data URL prefix is stripped before the call');
	is($seen{'mime'}, 'image/png', 'the data URL mime replaces the default');
	is($seen{'strength'}, 0.65, 'the default strength is 0.65');
}

{
	no warnings 'redefine';
	my @calls;
	local *subs::ai_role_models = sub { return ('primary-model', 'backup-model') };
	local *subs::ai_image_edit  = sub {
		my ($opt) = @_;
		push @calls, $opt->{'model'};
		return (undef, undef, 'primary-model is down');
	};

	my $got = $run->(prompt => 'make it blue', image => 'QUJD');
	is_deeply(\@calls, ['primary-model'],
		'the first configured model is tried exactly once');
	is(scalar(grep { $_ eq 'backup-model' } @calls), 0,
		'the backup model is never called');
	is($got->{'ok'}, 0, 'a failing primary model fails the edit');
	is($got->{'error'}, 'primary-model is down',
		'and the model error is the answer');
}

{
	no warnings 'redefine';
	my @calls;
	local *subs::ai_role_models = sub { return ('primary-model', 'backup-model') };
	local *subs::ai_image_edit  = sub {
		my ($opt) = @_;
		push @calls, $opt->{'model'};
		return ('PNG', 'image/png', undef);
	};

	my $got = $run->(prompt => 'make it blue', image => 'QUJD', model => 'chosen-model');
	is_deeply(\@calls, ['chosen-model'],
		'an explicit model is the only one tried, not the role models');
	is($got->{'ok'}, 1, 'the explicit model answers');
	is($got->{'model'}, 'chosen-model', 'and it is named in the response');
}

{
	no warnings 'redefine';
	local *subs::ai_role_models = sub { return ('', '') };
	local *subs::ai_image_edit  = sub { die 'the model must not be called' };

	my $got = $run->(prompt => 'make it blue', image => 'QUJD');
	is($got->{'ok'}, 0, 'with no model configured the edit is refused');
	like($got->{'error'}, qr/Image editing/,
		'and the error points at the Image editing setting');
}

done_testing();

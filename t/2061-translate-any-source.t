# tests-for: lib/JawnOS/Domain/Format.pm lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Manager/Part18.pm
# covers:    any_source lets translate_engine translate arbitrary content into
#            English while ordinary English UI strings remain a no-op.

use strict;
use warnings;
no warnings 'redefine';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

my $root = root();
require "$root/lib/JawnOS/Domain/Format.pm";

{ package FakeCacheRow;
	sub hash { return undef; }
}
package main;

subs::preload($_) for qw(translation_language setting_grabber db_query cache_set
	evaluation_model_call_with_fallback ai_role_thinking_effective json_from_model);

my $lang = sub {
	my ($v) = @_;
	$v = lc(defined $v ? $v : '');
	return { code => 'en', native => 'English', name => 'English' } if $v =~ /^(?:en|english)$/;
	return { code => 'fr', native => 'French', name => 'French' } if $v =~ /^(?:fr|french)$/;
	return { code => 'es', native => 'Spanish', name => 'Spanish' } if $v =~ /^(?:es|spanish)$/;
	return undef;
};

{
	my $calls = 0;
	local *subs::translation_language = $lang;
	local *subs::setting_grabber = sub { return 'test-model' };
	local *subs::db_query = sub { return bless {}, 'FakeCacheRow' };
	local *subs::cache_set = sub { return 1 };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::json_from_model = sub { return eval { decode_json($_[0] // '') } || {} };
	local *subs::evaluation_model_call_with_fallback = sub {
		$calls++;
		return (encode_json({ 'Hola mundo' => 'Hello world' }), undef);
	};
	my $r = subs::translate_engine({ to => 'en', text => 'Hola mundo', any_source => 1 });
	is($calls, 1, 'any_source sends arbitrary content to the translation model for English');
	is($r->{'ok'}, 1, 'the translation succeeds');
	is($r->{'translation'}, 'Hello world', 'Spanish content translates into English');
	is($r->{'translated'}, 1, 'one string was translated');
}
{
	my $calls = 0;
	local *subs::translation_language = $lang;
	local *subs::setting_grabber = sub { return 'test-model' };
	local *subs::db_query = sub { return bless {}, 'FakeCacheRow' };
	local *subs::cache_set = sub { return 1 };
	local *subs::ai_role_thinking_effective = sub { return '' };
	local *subs::json_from_model = sub { return {} };
	local *subs::evaluation_model_call_with_fallback = sub { $calls++; return ('{}', undef); };
	my $r = subs::translate_engine({ to => 'en', text => 'Hello' });
	is($calls, 0, 'English UI strings translated to English stay a no-op');
	is($r->{'translation'}, 'Hello', 'the no-op returns the original string');
}

done_testing();

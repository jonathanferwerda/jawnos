# tests-for: lib/JawnOS/Controller/manager_misc13.pm
# covers:    the generic settings route seals the hub embedding key at rest
#           (JS1:...), and never seals an already sealed value again.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require 'JawnOS/Controller/manager_misc13.pm';

package SealTestController;
sub new { my ($class, %a) = @_; return bless { param => $a{'param'} || {}, rendered => undef }, $class }
sub param { return $_[0]->{'param'}{ $_[1] } }
sub render { my ($self, %a) = @_; $self->{'rendered'} = $a{'json'}; return 1 }
sub rendered { return $_[0]->{'rendered'} }
package main;

{
    my $seen;
    local *Manager::peer_action_gate = sub { return 1 };
    local *subs::suds_grabber = sub { return 'suds' };
    local *subs::note_encrypter = sub { my ($suds, $v) = @_; return 'SEALED(' . $v . ')' };
    local *subs::setting_setter = sub { my ($s) = @_; $seen = $s->{'value'}; return { ok => 1 } };
    my $c = SealTestController->new(param => {
        app => 'mail', setting => 'ollama_embed_key', value => 'tok123', device => 'all',
    });
    Manager::action_45199($c);
    is($seen, 'SEALED(tok123)', 'the embed key is sealed before the write');
}

{
    my $seen;
    local *Manager::peer_action_gate = sub { return 1 };
    local *subs::suds_grabber = sub { return 'suds' };
    local *subs::note_encrypter = sub { return 'SEALED-AGAIN' };
    local *subs::setting_setter = sub { my ($s) = @_; $seen = $s->{'value'}; return { ok => 1 } };
    my $c = SealTestController->new(param => {
        app => 'mail', setting => 'ollama_embed_key', value => 'JS1:already', device => 'all',
    });
    Manager::action_45199($c);
    is($seen, 'JS1:already', 'an already sealed value is not sealed again');
}

done_testing();

#!/usr/bin/perl
# suite: fresh-perl
# tests-for: engine/crates/jawn-web-host/src/dom_bindings.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/runtime_suspend.rs docs/engine-a-compatibility.md
# covers:    job 00001049 — per-node DOM style/classList/dataset helper objects
#            are cached and stop allocating per access, and jawnjs allocates the
#            arguments Array only for functions whose body reads `arguments`,
#            removing the transient ~2M-object heap peak on live Manager/Music.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $bindings = do { local $/; open(my $fh, '<', "$root/engine/crates/jawn-web-host/src/dom_bindings.rs") or die $!; <$fh> };
my $runtime = do { local $/; open(my $fh, '<', "$root/engine/crates/jawnjs/src/runtime.rs") or die $!; <$fh> };
my $suspend = do { local $/; open(my $fh, '<', "$root/engine/crates/jawnjs/src/runtime_suspend.rs") or die $!; <$fh> };

like($bindings, qr/var classLists = Object\.create\(null\)/, 'DOM shim caches classList helpers per node');
like($bindings, qr/var styles = Object\.create\(null\)/, 'DOM shim caches style helpers per node');
like($bindings, qr/var datasets = Object\.create\(null\)/, 'DOM shim caches dataset helpers per node');
like($bindings, qr/delete classLists\[n\];/, 'forgetSubtree drops cached classList helpers');
like($bindings, qr/delete styles\[n\];/, 'forgetSubtree drops cached style helpers');
like($bindings, qr/delete datasets\[n\];/, 'forgetSubtree drops cached dataset helpers');
like($bindings, qr/get classList\(\) \{ var id = this\._id;\s*var cached = classLists\[id\];/, 'classList getter returns the cached helper');
like($bindings, qr/get style\(\) \{ var id = this\._id;\s*var cached = styles\[id\];/, 'style getter returns the cached helper');
like($bindings, qr/get dataset\(\) \{ var id = this\._id;\s*var cached = datasets\[id\];/, 'dataset getter returns the cached helper');
like($bindings, qr/fn style_classlist_dataset_helpers_are_cached_per_node/, 'the host test pins the helper allocation budget');
like($runtime, qr/uses_arguments: bool/, 'UserFn records whether arguments is used');
like($runtime, qr/if !user\.arrow && user\.uses_arguments \{/, 'the arguments Array is allocated only when used');
like($runtime, qr/fn functions_not_using_arguments_do_not_allocate_an_arguments_object/, 'the runtime test pins the lazy arguments object');
like($suspend, qr/uses_arguments: body_uses_arguments\(body\)/, 'suspend hoisted functions use the same arguments check');

done_testing();

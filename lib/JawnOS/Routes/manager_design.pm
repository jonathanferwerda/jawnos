package JawnOS::Routes::manager_design;

# Design app routes (slice 1a): the page, its Design document, saving the
# document into the shared project record, and the kernel <-> pack contract.
# The document store and the design subs live in Domain/Design.pm (slice 1b).
our @routes = (
	[44890, 'get', '/manager/design', 'action_44890'],
	[44891, 'get', '/manager/design/document', 'action_44891'],
	[44892, 'post', '/manager/design/save', 'action_44892'],
	[44893, 'get', '/manager/design/packs', 'action_44893'],
	[44894, 'post', '/manager/design/kernel', 'action_44894'],
	[44895, 'post', '/manager/design/sketch', 'action_44895'],
	[44896, 'post', '/manager/design/house', 'action_44896'],
	[44897, 'post', '/manager/design/geometry', 'action_44897'],
	[44898, 'post', '/manager/design/board', 'action_44898'],
	[44899, 'post', '/manager/design/sewing', 'action_44899'],
	[44900, 'post', '/manager/design/network', 'action_44900'],
	[44902, 'post', '/manager/design/graph', 'action_44902'],
	[44903, 'post', '/manager/design/consultant', 'action_44903'],
	[44906, 'post', '/manager/design/ingest', 'action_44906'],
	[44904, 'post', '/manager/design/vehicle', 'action_44904'],
	[44907, 'post', '/manager/design/library', 'action_44907'],
	[44908, 'post', '/manager/design/project/save', 'action_44908'],
	[44909, 'get', '/manager/design/projects', 'action_44909'],
	[44910, 'get', '/manager/design/project/load', 'action_44910'],
	[44911, 'post', '/manager/design/project/delete', 'action_44911'],
	[44912, 'get', '/manager/design/last_project', 'action_44912'],
	[44914, 'get', '/manager/design/kernel', 'action_44914'],
	[44915, 'get', '/manager/design/sketch', 'action_44915'],
	[44916, 'get', '/manager/design/graph', 'action_44916'],
	[44917, 'get', '/manager/design/library', 'action_44917'],
);

sub routes { return @routes; }

1;

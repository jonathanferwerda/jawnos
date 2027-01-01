/* [[js-split]]
   design.js is part 1. The rest live in design/ in name order:
     00_shell.js  - the Design shell: the document state, the shared project
                    record, the views, the pack registry and the handoff back
                    to Marker. three.js and the heavy views load only when a
                    view is opened.
     01_sketch.js - the 2D sketch editor: tools, snap, constraints, undo/redo
                    and dimensions shown in the design unit.
     02_graph.js  - the graph view: the entity graph as nodes and edges with a
                    deterministic layered layout, manual drag, a node detail
                    pane and SVG/PDF diagram export.
     03_view3d.js - the 2.5D solid viewport: lazy three.js, orbit/pan/zoom,
                    section and dollhouse, extrude add/cut, STL/OBJ/GLB export.
     04_analysis.js - the analysis, rules and variants panel
     05_library.js - the part library, spec capture and bill of materials panel
     06_consultant.js - the consultant chat dock at the bottom of the stage: prompt, chat log, validated plan, one-at-a-time apply with undo, scenarios
     07_projects.js - the Studio-style design project library: saved project list, Open dialog, Save project, Open and Delete
     02_ingest.js - the underlay picture, two-point calibration, deterministic trace and the candidate geometry list (accept/correct/discard)
     packs/vehicle.js - the vehicle pack: tube sweeps, assembly tree,
                    envelope clearance, fastener roll-up, mass/CG and analyses.
     packs/demo.js - the example pack: the smallest complete pack a new domain
                    can copy (see docs/design-pack-authoring.md).
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */

// Design is a general workbench beside the Marker drawing: one shared project
// record (a Marker session row) carries the raster drawing as an underlay and
// the typed Design document in its `design` section. SI is stored; the unit
// dropdown (mm, cm, in; default cm) is display and entry only.
var designState = {
	doc: null,
	record: '',
	layers: [],
	view: 'sketch',
	units: ['mm', 'cm', 'in'],
	packs: {},
	busy: false
};

function designDefaultDoc(name) {
	return {
		version: 1,
		name: name || 'Design',
		system: 'si',
		units: 'cm',
		pack: 'house',
		layers: [
			{ kind: 'raster', id: 'underlay_1', ref: '' },
			{ kind: 'sketch', id: 'sketch_1', geometry: [], constraints: [] }
		],
		features: [],
		entities: [],
		params: {},
		variants: [],
		exports: []
	};
}

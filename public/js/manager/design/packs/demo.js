// Design example pack (slice 17): the smallest JS pack a new domain can copy.
// It registers itself in the pack registry the kernel publishes
// (window.jawnosDesignPacks) and declares the same schema, primitives, rules,
// views and exporters as lib/JawnOS/Domain/Design/Pack/Demo.pm. A pack never
// edits the kernel or the shell: registration is the whole contract.

registerDesignPack('demo', {
	title: 'Demo (example pack)',
	entity_schema: {
		item: { props: { name: 'string', mass_kg: 'number', qty: 'number', x_mm: 'number', y_mm: 'number', z_mm: 'number', length_mm: 'number' } },
		note: { props: { text: 'string' } }
	},
	primitives: ['mass_cg'],
	rules: ['item_no_mass', 'item_no_name'],
	views: ['sketch', 'sheet'],
	exporters: ['items_csv'],
	init: function () { /* the demo pack draws no UI of its own */ },
	drawSketch: function (ctx, doc) {
		// An item with a centroid is drawn as a small cross in the sketch view;
		// the drawing is in millimetres, the same frame as the sketch geometry.
		if (!ctx || typeof ctx.beginPath !== 'function') { return; }
		var entities = (doc && doc.entities) || [];
		for (var i = 0; i < entities.length; i++) {
			var e = entities[i];
			if (!e || e.type !== 'item' || !e.props) { continue; }
			var x = Number(e.props.x_mm || 0), y = Number(e.props.y_mm || 0);
			ctx.save();
			ctx.strokeStyle = '#8a5cf6';
			ctx.beginPath();
			ctx.moveTo(x - 40, y);
			ctx.lineTo(x + 40, y);
			ctx.moveTo(x, y - 40);
			ctx.lineTo(x, y + 40);
			ctx.stroke();
			ctx.restore();
		}
	}
});

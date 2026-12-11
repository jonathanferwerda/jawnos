/* [[js-split]]
   texture.js is part 1. The rest live in texture/ in name order:
     01_clothesline_label.js - the clothesline label's type, tint and printing
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The desk's material. One misc setting is seeded into jawnos_bar_settings by
// the layout and written onto <body data-texture>. universal.css reads that
// attribute for every button and hinted image; the functions here paint the
// same materials on the canvas clothesline, which CSS cannot reach.
//
// A material only ever layers over a control's own colour, so an active green
// or a destroy red keeps its meaning underneath. Plain is the desk exactly as
// it looked before the pills and materials (the clothesline's original solid
// rounded tile); round is the solid rounded pill that used to be called plain.

var jawnosTextureNames = [ 'classic', 'round', 'soft', 'sandglass', 'glass', 'paper', 'fabric', 'wood', 'metal' ];
// 'plain' was the solid rounded pill's old internal name: read it as round so a
// desk that had chosen it keeps the same look now that Plain means the original.
function jawnosTextureName(value) {
	if (value === 'plain') { return 'round'; }
	return value;
}
var jawnosTextureCurrent = (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings && jawnos_bar_settings.texture) || 'soft';
jawnosTextureCurrent = jawnosTextureName(jawnosTextureCurrent);
if (jawnosTextureNames.indexOf(jawnosTextureCurrent) < 0) { jawnosTextureCurrent = 'soft'; }

function jawnosTextureApply(value) {
	value = jawnosTextureName(value);
	if (!value || jawnosTextureNames.indexOf(value) < 0) { value = 'soft'; }
	jawnosTextureCurrent = value;
	if (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) { jawnos_bar_settings.texture = value; }
	if (document.body) { document.body.setAttribute('data-texture', value); }
	// the clothesline is canvas, not CSS: repaint it with the new material
	if (typeof clotheslineHanger == 'function' && typeof wardrobe != 'undefined' && wardrobe && wardrobe.length
		&& typeof hangingClothes != 'undefined' && hangingClothes == 0) {
		clotheslineHanger(wardrobe);
	}
}
if (document.body) { document.body.setAttribute('data-texture', jawnosTextureCurrent); }

function jawnosTextureDark() {
	var ink = (typeof jawnosInk == 'function') ? jawnosInk() : '#000000';
	return (typeof jawnosContrastInk == 'function') ? jawnosContrastInk(ink) === '#000000' : false;
}

// The Button Border width (a Misc setting). taskbar.js builds jawnosBars after
// this file has loaded, so the seeded setting is read too; 0 is a bare control
// and is kept, not defaulted away.
function jawnosButtonBorderWidth() {
	var raw;
	if (typeof jawnosBars != 'undefined' && jawnosBars && jawnosBars.button_border !== undefined) {
		raw = jawnosBars.button_border;
	}
	else if (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) {
		raw = jawnos_bar_settings['button_border'];
	}
	var v = parseInt(raw, 10);
	return isFinite(v) ? Math.max(0, v) : 1;
}

// The Button Border colour (a Misc setting): blank follows the theme, so a
// material keeps its own rim and the classic tile keeps the ink. A colour is
// painted on every pill's edge instead, matching the CSS-bordered controls.
function jawnosButtonBorderColour() {
	var raw;
	if (typeof jawnosBars != 'undefined' && jawnosBars && jawnosBars.button_border_colour !== undefined) {
		raw = jawnosBars.button_border_colour;
	}
	else if (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) {
		raw = jawnos_bar_settings['button_border_colour'];
	}
	return (raw == null) ? '' : ('' + raw).trim();
}

// ---- canvas material tiles ------------------------------------------------
// One tile per material and ink, kept for the life of the page. The rail is
// repainted whole on every appointment poll - one pill per garment, every few
// seconds - so a tile is looked up, never rebuilt: a material with no tile of
// its own (soft's pane carries its own breath of light; plain, round and classic
// wear no material) is answered before any canvas exists, and a miss is kept too
// so asking again is free. The materials the builder below makes a tile for are
// the ones named here; a material added to one belongs in the other, and
// t/321-texture-tile-cache.t pins the two together.
var jawnosTextureTiles = {};
var jawnosTextureTileKinds = { sandglass: 1, glass: 1, paper: 1, fabric: 1, wood: 1, metal: 1 };
function jawnosTextureTile(kind, dark) {
	var key = kind + (dark ? ':dark' : ':light');
	if (key in jawnosTextureTiles) { return jawnosTextureTiles[key]; }
	if (!jawnosTextureTileKinds[kind]) {
		// a canvas built only to be thrown away is a node (and its memory) the
		// page never got back before the next GC - one per pill, forever
		jawnosTextureTiles[key] = null;
		return null;
	}
	var c = document.createElement('canvas');
	var x;
	var img;
	var i;
	if (kind === 'sandglass') {
		// frosted grain: a greyed field at a readable alpha, with the odd bright
		// or dark crystal catching the light, instead of a uniform fog
		c.width = c.height = 64;
		x = c.getContext('2d');
		img = x.createImageData(64, 64);
		for (i = 0; i < img.data.length; i += 4) {
			var v = 150 + Math.floor(Math.random() * 70) - 35;
			var sparkle = Math.random();
			if (sparkle < 0.05) { v = 245; }
			else if (sparkle < 0.08) { v = 60; }
			img.data[i] = img.data[i + 1] = img.data[i + 2] = v;
			img.data[i + 3] = sparkle < 0.08 ? 52 : 26;
		}
		x.putImageData(img, 0, 0);
	}
	else if (kind === 'glass') {
		// a repeating specular band: the printers have no single bounding box to
		// build a shape-wide gloss from, so a small lit tile carries the shine onto
		// dots, bands and rings
		c.width = c.height = 64;
		x = c.getContext('2d');
		var glass = x.createLinearGradient(0, 0, 0, 64);
		glass.addColorStop(0, 'rgba(255,255,255,0.30)');
		glass.addColorStop(0.18, 'rgba(255,255,255,0.08)');
		glass.addColorStop(0.5, 'rgba(255,255,255,0)');
		glass.addColorStop(0.72, 'rgba(255,255,255,0.12)');
		glass.addColorStop(1, 'rgba(0,0,0,0.18)');
		x.fillStyle = glass;
		x.fillRect(0, 0, 64, 64);
		var glass_diagonal = x.createLinearGradient(0, 0, 64, 64);
		glass_diagonal.addColorStop(0.30, 'rgba(255,255,255,0)');
		glass_diagonal.addColorStop(0.46, 'rgba(255,255,255,0.16)');
		glass_diagonal.addColorStop(0.62, 'rgba(255,255,255,0)');
		x.fillStyle = glass_diagonal;
		x.fillRect(0, 0, 64, 64);
	}
	else if (kind === 'paper') {
		c.width = 96; c.height = 48;
		x = c.getContext('2d');
		img = x.createImageData(96, 48);
		for (i = 0; i < img.data.length; i += 4) {
			var w = 145 + Math.floor(Math.random() * 80) - 40;
			img.data[i] = Math.min(255, w + 8);
			img.data[i + 1] = w;
			img.data[i + 2] = Math.max(0, w - 12);
			img.data[i + 3] = dark ? 38 : 32;
		}
		x.putImageData(img, 0, 0);
		// short fibres, not a regular hatch: paper is matte and irregular.
		// Most lie along the sheet, a few cross it, and the odd dark fleck and
		// pale lint spot keep it from reading as a printed screen.
		for (var f = 0; f < 52; f++) {
			var fx = Math.random() * 96;
			var fy = Math.random() * 48;
			var fl = 2 + Math.random() * 11;
			var cross = Math.random() < 0.22;
			x.strokeStyle = dark ? 'rgba(255,240,215,0.22)' : 'rgba(120,95,60,0.20)';
			x.lineWidth = 0.7;
			x.beginPath();
			x.moveTo(fx, fy);
			if (cross) { x.lineTo(fx + (Math.random() * 1.6 - 0.8), fy + fl); }
			else { x.lineTo(fx + fl, fy + (Math.random() * 1.6 - 0.8)); }
			x.stroke();
		}
		for (var fleck = 0; fleck < 14; fleck++) {
			x.fillStyle = dark ? 'rgba(255,240,215,0.16)' : 'rgba(110,85,50,0.14)';
			x.fillRect(Math.random() * 96, Math.random() * 48, 1 + Math.random() * 2, 1);
		}
		for (var pl = 0; pl < 12; pl++) {
			var ply = Math.random() * 48;
			x.fillStyle = dark ? 'rgba(255,240,215,0.12)' : 'rgba(120,95,60,0.10)';
			x.fillRect(0, ply, 96, 1);
		}
	}
	else if (kind === 'fabric') {
		// a plain weave at eight pixels a thread: each cell is one thread seen
		// over or under, lit on its face and shaded at its edge; a thicker slub
		// yarn crosses the tile now and then, as hand-woven cloth does
		c.width = c.height = 32;
		x = c.getContext('2d');
		var thread = dark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.20)';
		var shade = dark ? 'rgba(0,0,0,0.20)' : 'rgba(0,0,0,0.10)';
		for (var yy = 0; yy < 32; yy += 8) {
			for (var xx = 0; xx < 32; xx += 8) {
				var over = (((xx + yy) / 8) % 2 === 0);
				x.fillStyle = over ? thread : shade;
				if (over) { x.fillRect(xx, yy, 8, 3); x.fillRect(xx, yy + 3, 8, 1); }
				else { x.fillRect(xx, yy, 3, 8); x.fillRect(xx + 3, yy, 1, 8); }
			}
		}
		x.fillStyle = dark ? 'rgba(255,255,255,0.12)' : 'rgba(255,255,255,0.16)';
		x.fillRect(0, 13, 32, 2);
		x.fillStyle = dark ? 'rgba(0,0,0,0.16)' : 'rgba(0,0,0,0.08)';
		x.fillRect(21, 0, 2, 32);
	}
	else if (kind === 'wood') {
		// timber on a plank-sized tile: long wavy grain along the piece, darker
		// latewood bands, pore specks in the grain, and two knots the grain bends
		// around. A pill sees a slice of grain; a wide band sees the boards.
		c.width = 256; c.height = 96;
		x = c.getContext('2d');
		x.lineWidth = 1;
		for (var y = 0; y < 96; y += 3) {
			var a = 0.13 + Math.random() * 0.15;
			x.strokeStyle = dark ? 'rgba(255,235,210,' + a + ')' : 'rgba(96,64,32,' + (a * 0.85) + ')';
			x.beginPath();
			for (var wx = 0; wx <= 256; wx += 8) {
				var wave = Math.sin(wx * 0.045 + y * 0.30) * 1.3 + Math.sin(wx * 0.011 + y * 0.8) * 1.8;
				if (wx === 0) { x.moveTo(wx, y + wave); }
				else { x.lineTo(wx, y + wave); }
			}
			x.stroke();
		}
		for (var band = 0; band < 3; band++) {
			var by = 10 + Math.random() * 76;
			x.lineWidth = 3;
			x.strokeStyle = dark ? 'rgba(255,220,170,0.13)' : 'rgba(80,50,24,0.16)';
			x.beginPath();
			for (var bx = 0; bx <= 256; bx += 8) {
				var bw = Math.sin(bx * 0.045 + by * 0.30) * 1.6 + Math.sin(bx * 0.011 + by * 0.8) * 2.0;
				if (bx === 0) { x.moveTo(bx, by + bw); }
				else { x.lineTo(bx, by + bw); }
			}
			x.stroke();
			x.lineWidth = 1;
		}
		var knots = [ [68, 34], [196, 66] ];
		for (var kn = 0; kn < knots.length; kn++) {
			for (var ring = 15; ring >= 2; ring -= 3) {
				x.strokeStyle = dark ? 'rgba(255,220,170,' + (0.24 - ring * 0.010) + ')' : 'rgba(80,48,20,' + (0.32 - ring * 0.014) + ')';
				x.lineWidth = 1.4;
				x.beginPath();
				if (x.ellipse) { x.ellipse(knots[kn][0], knots[kn][1], ring * 1.7, ring, 0, 0, Math.PI * 2); }
				else { x.arc(knots[kn][0], knots[kn][1], ring, 0, Math.PI * 2); }
				x.stroke();
			}
		}
		for (var pore = 0; pore < 240; pore++) {
			x.fillStyle = dark ? 'rgba(255,235,210,0.16)' : 'rgba(96,64,32,0.18)';
			x.fillRect(Math.random() * 256, Math.random() * 96, 1 + Math.random() * 2, 1);
		}
		x.lineWidth = 1;
	}
	else if (kind === 'metal') {
		// brushed metal: every row a hairline of its own (the brushing), a few
		// brighter and darker streaks, and short scratches along the grain
		c.width = c.height = 64;
		x = c.getContext('2d');
		for (var my = 0; my < 64; my++) {
			var ma = 0.06 + Math.random() * 0.14;
			x.fillStyle = dark ? 'rgba(255,255,255,' + ma + ')' : 'rgba(0,0,0,' + (ma * 0.75) + ')';
			x.fillRect(0, my, 64, 1);
		}
		x.fillStyle = dark ? 'rgba(255,255,255,0.14)' : 'rgba(255,255,255,0.16)';
		for (var sy = 0; sy < 64; sy += 5) { if (Math.random() < 0.7) { x.fillRect(0, sy, 64, 1); } }
		for (var scratch = 0; scratch < 26; scratch++) {
			x.fillStyle = Math.random() < 0.5 ? 'rgba(255,255,255,0.20)' : 'rgba(0,0,0,0.14)';
			x.fillRect(Math.random() * 56, Math.random() * 64, 4 + Math.random() * 18, 1);
		}
		// a few faint streaks across the brushing, as a handled plate carries
		for (var streak = 0; streak < 8; streak++) {
			x.fillStyle = Math.random() < 0.5 ? 'rgba(255,255,255,0.05)' : 'rgba(0,0,0,0.045)';
			x.fillRect(Math.random() * 62, 0, 1 + Math.random() * 2, 64);
		}
	}
	else {
		return null;
	}
	jawnosTextureTiles[key] = c;
	return c;
}

function jawnosTextureGrain(ctx, kind, dark, intensity) {
	// the pill's own sheen already carries the gloss
	if (kind === 'glass') { return; }
	var tile = jawnosTextureTile(kind, dark);
	if (!tile) { return; }
	var pattern = ctx.createPattern(tile, 'repeat');
	if (!pattern) { return; }
	// a pill carries a printed name, so its grain is walked back from full
	// strength (the caller's intensity); the printers, which draw shapes
	// without lettering, keep the whole tile
	ctx.save();
	if (intensity != null && intensity < 1) { ctx.globalAlpha = intensity; }
	ctx.fillStyle = pattern;
	ctx.fill();
	ctx.restore();
}

// The printers paint arbitrary paths, not the clothesline's pills: these
// helpers lay the same material over the app colour that path already wears.
function jawnosTexturePattern(ctx, kind, dark) {
	var tile = jawnosTextureTile(kind, dark);
	return tile ? ctx.createPattern(tile, 'repeat') : null;
}

function jawnosTextureFill(ctx, colour, dark) {
	ctx.fillStyle = colour;
	ctx.fill();
	if (jawnosTextureBare(jawnosTextureCurrent)) { return; }
	var pattern = jawnosTexturePattern(ctx, jawnosTextureCurrent, dark);
	if (pattern) { ctx.fillStyle = pattern; ctx.fill(); }
}

// Plain and round wear no material on the canvas either: the printers draw
// exactly what they drew before the materials, with no overlay.
function jawnosTextureBare(kind) {
	return kind === 'plain' || kind === 'round' || kind === 'classic';
}

function jawnosTextureStroke(ctx, colour, dark, width) {
	ctx.lineWidth = width;
	ctx.strokeStyle = colour;
	ctx.stroke();
	if (jawnosTextureBare(jawnosTextureCurrent)) { return; }
	var pattern = jawnosTexturePattern(ctx, jawnosTextureCurrent, dark);
	if (pattern) { ctx.strokeStyle = pattern; ctx.stroke(); }
}

function jawnosTextureFillRect(ctx, x, y, w, h, colour, dark) {
	ctx.save();
	ctx.beginPath();
	ctx.rect(x, y, w, h);
	jawnosTextureFill(ctx, colour, dark);
	ctx.restore();
}

function jawnosTextureFillCircle(ctx, x, y, r, colour, dark) {
	ctx.save();
	ctx.beginPath();
	ctx.arc(x, y, r, 0, Math.PI * 2);
	jawnosTextureFill(ctx, colour, dark);
	ctx.restore();
}

function jawnosTextureBase(kind, dark) {
	if (kind === 'soft') { return dark ? 'rgba(40,44,50,0.55)' : 'rgba(255,255,255,0.82)'; }
	if (kind === 'sandglass') { return dark ? 'rgba(52,58,66,0.58)' : 'rgba(255,255,255,0.64)'; }
	if (kind === 'glass') { return dark ? 'rgba(190,215,240,0.20)' : 'rgba(255,255,255,0.38)'; }
	if (kind === 'paper') { return dark ? 'rgba(118,104,82,0.74)' : 'rgba(250,244,228,0.92)'; }
	if (kind === 'fabric') { return dark ? 'rgba(70,74,82,0.70)' : 'rgba(243,243,240,0.86)'; }
	if (kind === 'wood') { return dark ? 'rgba(104,72,44,0.78)' : 'rgba(224,192,148,0.86)'; }
	if (kind === 'metal') { return dark ? 'rgba(98,106,116,0.68)' : 'rgba(230,234,238,0.86)'; }
	return 'rgba(0,0,0,0.2)';
}

function jawnosTextureSheen(ctx, kind, dark, x, y, w, h) {
	var g = ctx.createLinearGradient(0, y, 0, y + h);
	if (kind === 'soft') {
		// one breath of light along the top and a hairline shade at the foot: the
		// Deepjawn/Jawnfish register, without the glass or sandglass gloss
		g.addColorStop(0, dark ? 'rgba(255,255,255,0.10)' : 'rgba(255,255,255,0.42)');
		g.addColorStop(0.42, 'rgba(255,255,255,0)');
		g.addColorStop(0.58, 'rgba(0,0,0,0)');
		g.addColorStop(1, dark ? 'rgba(0,0,0,0.16)' : 'rgba(0,0,0,0.05)');
	}
	else if (kind === 'glass') {
		g.addColorStop(0, 'rgba(255,255,255,0.88)');
		g.addColorStop(0.20, 'rgba(255,255,255,0.38)');
		g.addColorStop(0.42, 'rgba(255,255,255,0.02)');
		g.addColorStop(0.52, 'rgba(255,255,255,0)');
		g.addColorStop(0.58, 'rgba(255,255,255,0.18)');
		g.addColorStop(0.66, 'rgba(255,255,255,0)');
		g.addColorStop(1, 'rgba(0,0,0,0.30)');
	}
	else if (kind === 'paper') {
		g.addColorStop(0, dark ? 'rgba(255,240,215,0.14)' : 'rgba(255,255,255,0.30)');
		g.addColorStop(0.55, 'rgba(255,255,255,0)');
		g.addColorStop(1, dark ? 'rgba(0,0,0,0.14)' : 'rgba(0,0,0,0.06)');
	}
	else if (kind === 'fabric') {
		g.addColorStop(0, dark ? 'rgba(255,255,255,0.15)' : 'rgba(255,255,255,0.26)');
		g.addColorStop(0.5, 'rgba(255,255,255,0)');
		g.addColorStop(1, dark ? 'rgba(0,0,0,0.17)' : 'rgba(0,0,0,0.08)');
	}
	else if (kind === 'wood') {
		g.addColorStop(0, dark ? 'rgba(255,225,180,0.16)' : 'rgba(255,240,210,0.36)');
		g.addColorStop(0.55, 'rgba(255,255,255,0)');
		g.addColorStop(1, dark ? 'rgba(0,0,0,0.22)' : 'rgba(0,0,0,0.11)');
	}
	else if (kind === 'metal') {
		g.addColorStop(0, 'rgba(255,255,255,0.46)');
		g.addColorStop(0.30, 'rgba(255,255,255,0.08)');
		g.addColorStop(0.52, 'rgba(0,0,0,0.12)');
		g.addColorStop(0.74, 'rgba(255,255,255,0.20)');
		g.addColorStop(1, 'rgba(0,0,0,0.24)');
	}
	else {
		g.addColorStop(0, dark ? 'rgba(255,255,255,0.16)' : 'rgba(255,255,255,0.65)');
		g.addColorStop(0.48, 'rgba(255,255,255,0.03)');
		g.addColorStop(0.55, 'rgba(255,255,255,0)');
		g.addColorStop(1, dark ? 'rgba(0,0,0,0.16)' : 'rgba(0,0,0,0.05)');
	}
	ctx.fillStyle = g;
	ctx.fill();
	if (kind === 'glass') {
		// a whisper of spectrum at the edges, as the CSS glass fringe wears it:
		// cyan where the light enters, rose where it leaves
		var side = ctx.createLinearGradient(x, 0, x + w, 0);
		side.addColorStop(0, 'rgba(140,210,255,0.16)');
		side.addColorStop(0.22, 'rgba(255,255,255,0)');
		side.addColorStop(0.78, 'rgba(255,255,255,0)');
		side.addColorStop(1, 'rgba(255,140,220,0.13)');
		ctx.fillStyle = side;
		ctx.fill();
		// the diagonal pane of light the CSS glass wears, crossing the pill
		var pane = ctx.createLinearGradient(x, y, x + w, y + h);
		pane.addColorStop(0.18, 'rgba(255,255,255,0)');
		pane.addColorStop(0.36, 'rgba(255,255,255,0.20)');
		pane.addColorStop(0.52, 'rgba(255,255,255,0)');
		ctx.fillStyle = pane;
		ctx.fill();
	}
}

function jawnosTextureRim(kind, dark) {
	if (kind === 'soft') { return dark ? 'rgba(255,255,255,0.24)' : 'rgba(0,0,0,0.18)'; }
	if (kind === 'paper') { return dark ? 'rgba(255,244,224,0.32)' : 'rgba(80,60,35,0.30)'; }
	if (kind === 'wood') { return dark ? 'rgba(255,220,180,0.36)' : 'rgba(90,55,25,0.36)'; }
	if (kind === 'metal') { return dark ? 'rgba(255,255,255,0.52)' : 'rgba(60,70,80,0.38)'; }
	if (kind === 'fabric') { return dark ? 'rgba(255,255,255,0.34)' : 'rgba(0,0,0,0.24)'; }
	if (kind === 'glass') { return dark ? 'rgba(255,255,255,0.70)' : 'rgba(0,0,0,0.30)'; }
	return dark ? 'rgba(255,255,255,0.52)' : 'rgba(0,0,0,0.26)';
}

// The rail's tiles wear the desk's window shadow (.wind in manager.css): a soft
// ambient spread and a tight contact line under the tile. Canvas carries one
// shadow colour at a time, so the two layers are painted as two passes. Both
// passes fill an opaque copy of the tile clipped to its outside (even-odd), so
// the shadow is cast at full strength and the pane above keeps whatever
// translucency its material gave it. Classic stays flat: it is the rail exactly
// as it looked before the pills and materials.
function jawnosTexturePillShadow(ctx, x, y, w, h, radius, dark) {
	ctx.save();
	ctx.beginPath();
	ctx.rect(0, 0, ctx.canvas.width, ctx.canvas.height);
	roundRectPath(ctx, x, y, w, h, radius);
	ctx.clip('evenodd');
	var layers = dark
		? [ [ 'rgba(0,0,0,0.52)', 14, 4 ], [ 'rgba(0,0,0,0.32)', 4, 2 ] ]
		: [ [ 'rgba(0,0,0,0.24)', 12, 4 ], [ 'rgba(0,0,0,0.12)', 4, 2 ] ];
	ctx.fillStyle = '#000000';
	for (var i = 0; i < layers.length; i++) {
		ctx.beginPath();
		roundRectPath(ctx, x, y, w, h, radius);
		ctx.shadowColor = layers[i][0];
		ctx.shadowBlur = layers[i][1];
		ctx.shadowOffsetY = layers[i][2];
		ctx.fill();
	}
	ctx.restore();
}

// A garment's pill: the material's pane, the app colour breathing through it,
// the grain and sheen, and the lit rim.
function jawnosTexturePill(ctx, x, y, w, h, colour, dark) {
	var kind = jawnosTextureCurrent;
	var radius = h / 2;
	// Soft is a rounded rect, not a capsule: the theme's corner sets the radius,
	// which is the single biggest difference between a designed desktop and a
	// row of jelly beans.
	if (kind === 'soft') {
		var corner = 12;
		// the Misc → Corner Radius slider reaches the rail too; 0 is square, so a
		// plain parse keeps it rather than falling back on a falsy 0
		try { corner = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--jawnos-corner')); } catch (e) { corner = 12; }
		if (isNaN(corner)) { corner = 12; }
		radius = Math.min(h / 2, Math.max(0, corner));
	}
	var edge = jawnosButtonBorderWidth();
	// the chosen Button Border colour, if any: it dresses every material's rim
	var edge_colour = (typeof jawnosButtonBorderColour == 'function') ? jawnosButtonBorderColour() : '';
	if (kind === 'classic') {
		// the clothesline exactly as it was drawn before the pills and materials:
		// a solid rounded rectangle, a thick themed ink border, and the name
		// printed plainly in the ink that reads on the tile
		ctx.save();
		ctx.beginPath();
		roundRectPath(ctx, x, y, w, h, 10);
		ctx.fillStyle = colour;
		ctx.fill();
		if (edge > 0) {
			ctx.lineWidth = edge;
			ctx.strokeStyle = edge_colour || ((typeof jawnosInk == 'function') ? jawnosInk() : (dark ? '#f0f4f8' : '#161a1e'));
			ctx.stroke();
		}
		ctx.restore();
		return;
	}
	if (kind === 'round') {
		jawnosTexturePillShadow(ctx, x, y, w, h, radius, dark);
		ctx.save();
		ctx.beginPath();
		roundRectPath(ctx, x, y, w, h, radius);
		ctx.fillStyle = colour;
		ctx.fill();
		var gloss = ctx.createLinearGradient(0, y, 0, y + h);
		gloss.addColorStop(0, 'rgba(255,255,255,0.36)');
		gloss.addColorStop(0.45, 'rgba(255,255,255,0.06)');
		gloss.addColorStop(0.5, 'rgba(255,255,255,0)');
		gloss.addColorStop(1, 'rgba(0,0,0,0.14)');
		ctx.fillStyle = gloss;
		ctx.fill();
		ctx.beginPath();
		roundRectPath(ctx, x, y, w, h, radius);
		ctx.lineWidth = edge;
		ctx.strokeStyle = edge_colour || (dark ? 'rgba(255,255,255,0.30)' : 'rgba(0,0,0,0.22)');
		if (edge > 0) { ctx.stroke(); }
		ctx.restore();
		return;
	}

	jawnosTexturePillShadow(ctx, x, y, w, h, radius, dark);
	ctx.save();
	ctx.beginPath();
	roundRectPath(ctx, x, y, w, h, radius);
	ctx.fillStyle = jawnosTextureBase(kind, dark);
	ctx.fill();
	// the app colour is the garment, as it is on the title bar: the material is
	// the 20% left over, and its grain and sheen carry the rest of the texture.
	// The old 0.12 let the neutral pane swallow the colour, so every glass or
	// paper pill looked the same grey.
	ctx.globalAlpha = 0.8;
	ctx.fillStyle = colour;
	ctx.fill();
	ctx.globalAlpha = 1;
	// the grain steps back on a garment, most where it is coarsest (the fabric
	// weave is eight pixels a thread against sixteen-pixel lettering); the
	// material still reads at the pill's edges and in its sheen and rim, and
	// the label printer lays its own calm plate behind the name besides
	var grain_intensity = { fabric: 0.5, wood: 0.72, metal: 0.72, paper: 0.8, sandglass: 0.85 }[kind];
	jawnosTextureGrain(ctx, kind, dark, grain_intensity == null ? 1 : grain_intensity);
	jawnosTextureSheen(ctx, kind, dark, x, y, w, h);
	ctx.beginPath();
	roundRectPath(ctx, x, y, w, h, radius);
	ctx.lineWidth = edge;
	ctx.strokeStyle = edge_colour || jawnosTextureRim(kind, dark);
	if (edge > 0) { ctx.stroke(); }
	ctx.restore();
}


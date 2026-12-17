// The month grid: seven columns, a row per week, weekday labels, day numbers,
// today ringed in ink, and a coloured dot per app with something on that day.
// The month shown is the month of the payload timestamp.

function calendarPrinter(appts,sort) {
	var canvas = document.getElementById('calendar');
	canvas.width = $(window).width();
	canvas.height = $(window).height();
	ctx = canvas.getContext('2d');
	ctx.clearRect(0, 0, canvas.width, canvas.height);
	headerPrinter(ctx,appts,'Calendar');

	var ink = (typeof jawnosPrinterInk == 'function') ? jawnosPrinterInk() : jawnosInk();
	var darkTheme = (typeof jawnosDeskDark == 'function') ? jawnosDeskDark() : ((typeof jawnosTextureDark == 'function') ? jawnosTextureDark() : false);
	var halo = typeof jawnosPrinterHalo == 'function' ? jawnosPrinterHalo() : undefined;
	var ts = numeral(appts['__specs'] ? appts['__specs']['timestamp'] : undefined).value();
	if (!isFinite(ts) || ts <= 0) { ts = Date.now(); }
	var now = new Date(ts);
	var year = now.getFullYear();
	var month = now.getMonth();
	var today = new Date();
	var isThisMonth = today.getFullYear() == year && today.getMonth() == month;

	var firstDay = new Date(year, month, 1).getDay();
	var daysInMonth = new Date(year, month + 1, 0).getDate();
	var weeks = Math.ceil((firstDay + daysInMonth) / 7);

	var monthNames = ['January', 'February', 'March', 'April', 'May', 'June',
		'July', 'August', 'September', 'October', 'November', 'December'];
	var weekNames = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

	// which apps have something on which day of the month, and which days a habit
	// is predicted to land on (drawn faded, after the real dots)
	var spots = {};
	var ghost_spots = {};
	// days the person was away, carried with the payload; the band sits behind
	// the day's other marks and names itself at the start of a run
	var away_days = {};
	var away_list = (appts['__specs'] && appts['__specs']['away_days']) || [];
	$.each(away_list, function(i,k) { away_days[String(k)] = 1; });
	function calendarDayKey(n) {
		var mm = (month + 1 < 10 ? '0' : '') + (month + 1);
		var dd = (n < 10 ? '0' : '') + n;
		return year + '-' + mm + '-' + dd;
	}
	// All-day events are bars across the top of their day, not dots at a clock
	// time. A row that spans several days is collected on every day it covers,
	// with first/last saying which ends wear the rounded cap.
	var day_spots = {};
	$.each(appts, function(i,v) {
		if ( i.match(/^__/) ) { return true; }
		var colour = jawnosApptColour(v['setting']) || ink;
		$.each(v['list'] || [], function(n,l) {
			var t = numeral(l['timestamp']).value();
			if (!isFinite(t) || t <= 0) { return true; }
			if (l['type'] === 'day') {
				var stop = numeral(l['stop_timestamp']).value();
				var firstDate = new Date(t);
				var lastDate = new Date(isFinite(stop) && stop > t ? stop - 1 : t);
				var cur = new Date(firstDate.getFullYear(), firstDate.getMonth(), firstDate.getDate(), 12);
				var endKey = lastDate.getFullYear() + '-' + lastDate.getMonth() + '-' + lastDate.getDate();
				var label = l['formatted_item'] || l['formatted_name'] || '';
				while (true) {
					var curKey = cur.getFullYear() + '-' + cur.getMonth() + '-' + cur.getDate();
					if (cur.getFullYear() == year && cur.getMonth() == month) {
						var cday = cur.getDate();
						if (!day_spots[cday]) { day_spots[cday] = []; }
						day_spots[cday].push({
							colour: colour,
							name: label,
							first: (curKey == firstDate.getFullYear() + '-' + firstDate.getMonth() + '-' + firstDate.getDate()),
							last: (curKey == endKey)
						});
					}
					if (curKey == endKey) { break; }
					cur = new Date(cur.getFullYear(), cur.getMonth(), cur.getDate() + 1, 12);
				}
				return true;
			}
			var d = new Date(t);
			if (d.getFullYear() != year || d.getMonth() != month) { return true; }
			var day = d.getDate();
			if (!spots[day]) { spots[day] = []; }
			if (spots[day].indexOf(colour) == -1) { spots[day].push(colour); }
		});
		var ghost_colour = jawnosApptColour(v['setting']) || ink;
		$.each(v['ghosts'] || [], function(n,gh) {
			var t = numeral(gh['timestamp']).value();
			if (!isFinite(t) || t <= 0) { return true; }
			var d = new Date(t);
			if (d.getFullYear() != year || d.getMonth() != month) { return true; }
			var day = d.getDate();
			if (!ghost_spots[day]) { ghost_spots[day] = []; }
			if (ghost_spots[day].indexOf(ghost_colour) == -1) { ghost_spots[day].push(ghost_colour); }
		});
	});

	// geometry: the grid is centred and sized for the window
	var gridTop = headerHeight + clothesLineHeight + 46;
	var cell = Math.floor(Math.min(canvas.width - 48, 1000) / 7);
	var gridWidth = cell * 7;
	var left = Math.round((canvas.width - gridWidth) / 2);
	var rowHeight = Math.floor(Math.min((canvas.height - gridTop - 24) / weeks, cell * 0.82));
	rowHeight = Math.max(rowHeight, 30);

	// the month, named, and the weekday labels
	jawnosPrinterText(ctx, monthNames[month] + ' ' + year, canvas.width / 2, headerHeight + clothesLineHeight + 20,
		{ font: '600 22px Arial', align: 'center', colour: ink, halo: halo });
	for (var c = 0; c < 7; c++) {
		jawnosPrinterText(ctx, weekNames[c], left + c * cell + (cell / 2), gridTop - 18,
			{ font: '600 15px Arial', align: 'center', colour: ink, halo: halo, alpha: 0.75 });
	}

	// the grid
	ctx.save();
	ctx.strokeStyle = ink;
	ctx.lineWidth = 1;
	ctx.globalAlpha = 0.25;
	for (var r = 0; r <= weeks; r++) {
		ctx.beginPath();
		ctx.moveTo(left, gridTop + r * rowHeight);
		ctx.lineTo(left + gridWidth, gridTop + r * rowHeight);
		ctx.stroke();
	}
	for (var c2 = 0; c2 <= 7; c2++) {
		ctx.beginPath();
		ctx.moveTo(left + c2 * cell, gridTop);
		ctx.lineTo(left + c2 * cell, gridTop + weeks * rowHeight);
		ctx.stroke();
	}
	ctx.restore();

	for (var day = 1; day <= daysInMonth; day++) {
		var slot = firstDay + day - 1;
		var cx = left + (slot % 7) * cell;
		var cy = gridTop + Math.floor(slot / 7) * rowHeight;
		var dow = slot % 7;

		// an away day is shaded, and the first day of a run says so
		var away = away_days[calendarDayKey(day)] ? 1 : 0;
		if (away) {
			ctx.save();
			ctx.globalAlpha = 0.16;
			ctx.fillStyle = ink;
			ctx.fillRect(cx, cy, cell, rowHeight);
			ctx.restore();
			if (day == 1 || !away_days[calendarDayKey(day - 1)]) {
				jawnosPrinterText(ctx, typeof jawnosT === 'function' ? jawnosT('Away') : 'Away',
					cx + cell - 8, cy + 14, { font: '600 12px Arial', align: 'right', colour: ink, halo: halo, alpha: 0.8 });
			}
		}

		// weekends get a whisper of shade
		if (dow == 0 || dow == 6) {
			ctx.save();
			ctx.globalAlpha = 0.05;
			ctx.fillStyle = ink;
			ctx.fillRect(cx, cy, cell, rowHeight);
			ctx.restore();
		}
		// today gets a ring
		if (isThisMonth && today.getDate() == day) {
			ctx.save();
			ctx.globalAlpha = 0.12;
			ctx.fillStyle = ink;
			ctx.fillRect(cx, cy, cell, rowHeight);
			ctx.globalAlpha = 0.8;
			ctx.strokeStyle = ink;
			ctx.lineWidth = 2;
			ctx.strokeRect(cx + 1, cy + 1, cell - 2, rowHeight - 2);
			ctx.restore();
		}

		jawnosPrinterText(ctx, day, cx + 8, cy + 14, { font: '400 17px Arial', colour: ink, halo: halo });

		// an all-day event is a bar across the top of the cell; a range joins its
		// neighbours with no gap at the inner edges
		var bars = day_spots[day] || [];
		var barTop = cy + 20;
		var barH = 8;
		var barGap = 2;
		$.each(bars.slice(0, 3), function(bi, bar) {
			var top = barTop + bi * (barH + barGap);
			if (top + barH > cy + rowHeight - 10) { return false; }
			var left = cx + (bar.first ? 3 : 0);
			var right = cx + cell - (bar.last ? 3 : 0);
			ctx.save();
			ctx.globalAlpha = 0.8;
			ctx.fillStyle = bar.colour;
			ctx.beginPath();
			if (ctx.roundRect) { ctx.roundRect(left, top, right - left, barH, barH / 2); ctx.fill(); }
			else { ctx.fillRect(left, top, right - left, barH); }
			ctx.restore();
			// the name rides the first day of the run (or the month's first day
			// when the run began last month), clipped to the cell
			if ((bar.first || day == 1) && bar.name) {
				ctx.save();
				ctx.beginPath();
				ctx.rect(cx + 4, top, cell - 8, barH);
				ctx.clip();
				jawnosPrinterText(ctx, bar.name, cx + 6, top + barH - 1, { font: '600 9px Arial', align: 'left', colour: ink, halo: halo, alpha: 0.9 });
				ctx.restore();
			}
		});
		if (bars.length > 3) {
			jawnosPrinterText(ctx, '+' + (bars.length - 3), cx + cell - 6,
				barTop + 3 * (barH + barGap) - 1,
				{ font: '600 9px Arial', align: 'right', colour: ink, halo: halo, alpha: 0.8 });
		}

		// a dot per app that has something timed on the day
		var colours = spots[day] || [];
		var dx = cx + 11;
		var dy = cy + rowHeight - 10;
		$.each(colours.slice(0, 8), function(i2,colour) {
			ctx.save();
			if (typeof jawnosTextureFillCircle == 'function') { jawnosTextureFillCircle(ctx, dx, dy, 4, colour, darkTheme); }
			else { ctx.fillStyle = colour; ctx.beginPath(); ctx.arc(dx, dy, 4, 0, (Math.PI * 2)); ctx.fill(); }
			ctx.strokeStyle = ink;
			ctx.lineWidth = 1;
			ctx.stroke();
			ctx.restore();
			dx += 11;
			if (dx > cx + cell - 10) { dx = cx + 11; dy -= 10; }
		});

		// the ghosts: what a habit predicts for the day's empty cells, picked up
		// where the real dots left off and drawn in the same faded ink
		$.each((ghost_spots[day] || []).slice(0, 8), function(i3,colour) {
			ctx.save();
			ctx.globalAlpha = 0.3;
			if (typeof jawnosTextureFillCircle == 'function') { jawnosTextureFillCircle(ctx, dx, dy, 4, colour, darkTheme); }
			else { ctx.fillStyle = colour; ctx.beginPath(); ctx.arc(dx, dy, 4, 0, (Math.PI * 2)); ctx.fill(); }
			ctx.strokeStyle = ink;
			ctx.lineWidth = 1;
			ctx.stroke();
			ctx.restore();
			dx += 11;
			if (dx > cx + cell - 10) { dx = cx + 11; dy -= 10; }
		});
	}
}

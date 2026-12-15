// The cast's own places: three environments for Jawn and for every
// make-believe Guide character, each one shaped by that character's part in
// the House (see docs/guide-characters.md). One data file feeds every surface
// that draws a character in a world:
//
//   * the cartoon screensaver (public/js/screensaver.js) runs each
//     environment both ways it knows - the 2d side-scrolling walk, with the
//     character bouncing through it, and the first-person 3d look-around -
//     because a scene there is only a painter family (`kind`), a palette, a
//     prop list and a landmark, and the same prop list fills both views;
//   * the Guide pill stage in Health (public/js/manager/health.js) dresses
//     its room from the day's environment for the chosen character: the
//     palette becomes CSS variables, the first props stand at its edges.
//
// An environment is { id, name, kind, particles, orb, sky, sky2, hill, hill2,
// ground, ground2, accent, props, landmark, pad }:
//   kind       the painter family: outdoors, house, cave or underwater
//   particles  what drifts: clouds, bubbles, motes or none (the kind's own
//              set when omitted)
//   orb        outdoors only: sun, moon or none
//   sky/sky2   the upper gradient (the wall colour for a house)
//   hill/hill2 the far and near hills of an outdoors side view
//   ground/ground2 the floor gradient
//   accent     the one bright note (the sun, the window moon, a torch core)
//   props      [folder, file] pairs from the house's own pictures, the same
//              folders the screensaver scenes use: make, deci, jbutton, cards
//   landmark   [folder, file, x, z, y, size, sky?] - the 3d thing worth
//              turning toward; it also rides in the side view's prop pool
//   pad        chair, table or window: the piece of furniture that belongs in
//              a character's first place. Health's Guide stage draws it when
//              its pad switch is on, sized against the character; the
//              screensaver ignores it.
//   art        the painted 512x768 backdrop for Health's Guide stage, under
//              public/images/rooms/guide/<character>/<id>.webp. It is an empty
//              painted place with open floor for the character; the CSS
//              palette above stays as its fallback, and the screensaver
//              ignores art and keeps painting the scene from its kind.
//
// Jawn's three are the worlds he already had: his room, the underground and
// the outdoors. The day's environment for a character is picked by calendar
// day, exactly as outfits rotate (thejawnFaceDayIndex).

var JAWN_CHARACTER_ENVIRONMENTS = {
	jawn: {
		character: ['jbutton', 'logo2.png'],
		environments: [
			{ id: 'his-room', art: '/images/rooms/guide/jawn/his-room.webp', pad: 'table', name: 'His room', kind: 'house', particles: 'none',
				sky: '#d9cdb6', sky2: '#d9cdb6', ground: '#9c6d3f', ground2: '#6d4728', accent: '#ffe9a6',
				props: [['deci', 'computer.png'], ['deci', 'phone.png'], ['deci', 'piano.png'], ['deci', 'clothesline.png'], ['deci', 'envelope.png'], ['deci', 'watch.png'], ['deci', 'nightlight.png'], ['deci', 'speaker.png'], ['deci', 'keyboard.png'], ['jbutton', 'logo3.png'], ['jbutton', 'doctor.png'], ['cards', 'the sun.png']],
				landmark: ['cards', 'the sun.png', 46, -14, 3.2, 2.2, 1] },
			{ id: 'the-underground', art: '/images/rooms/guide/jawn/the-underground.webp', name: 'The underground', kind: 'cave', particles: 'motes',
				sky: '#2b2232', sky2: '#3d2f40', ground: '#241c2a', ground2: '#1c1522', accent: '#ffc35a',
				props: [['make', 'bad.png'], ['make', 'eye.png'], ['make', 'key.png'], ['make', 'lock.png'], ['make', 'detour.png'], ['make', 'tire.png'], ['make', 'hat.png'], ['make', 'heart.png'], ['deci', 'tunnel.png'], ['deci', 'wrench.png'], ['cards', 'the tower.png'], ['cards', 'the devil.png']],
				landmark: ['make', 'eye.png', 42, 0, 2.6, 3.6, 1] },
			{ id: 'the-outdoors', art: '/images/rooms/guide/jawn/the-outdoors.webp', name: 'The outdoors', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#7cc8ff', sky2: '#eef9ff', hill: '#8fd08a', hill2: '#6fbb6b', ground: '#76c45b', ground2: '#3d7f2a', accent: '#ffe86b',
				props: [['make', 'house.png'], ['make', 'acorn.png'], ['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'tractor.png'], ['make', 'road ahead.png'], ['deci', 'church.png'], ['deci', 'stop sign.png'], ['deci', 'tunnel.png'], ['deci', 'the bird.png'], ['jbutton', 'home.png'], ['jbutton', 'thejunderground.png']],
				landmark: ['make', 'Mr. Sun.png', 55, -26, 7.5, 5, 1] }
		]
	},
	froggoli: {
		character: ['make', 'Froggoli.png'],
		environments: [
			{ id: 'pond-bank', art: '/images/rooms/guide/froggoli/pond-bank.webp', pad: 'chair', name: 'Pond bank', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#6fc3d8', sky2: '#d8f2e8', hill: '#7fc98a', hill2: '#57a86b', ground: '#5cab8a', ground2: '#2c6e4e', accent: '#ffe86b',
				props: [['make', 'water.png'], ['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'boot.png'], ['make', 'bowl.png'], ['make', 'heart.png'], ['make', 'eye.png'], ['deci', 'the bird.png'], ['cards', 'ace of cups.png'], ['cards', 'king of cups.png']],
				landmark: ['make', 'water.png', 40, -16, 0, 3.4] },
			{ id: 'lily-pond', art: '/images/rooms/guide/froggoli/lily-pond.webp', name: 'Under the surface', kind: 'underwater', particles: 'bubbles',
				sky: '#1293b8', sky2: '#0a5d7d', ground: '#1c7d72', ground2: '#083642', accent: '#bfe9ff',
				props: [['make', 'water.png'], ['make', 'boot.png'], ['make', 'tire.png'], ['make', 'key.png'], ['make', 'bowl.png'], ['make', 'shoe.png'], ['make', 'heart.png'], ['deci', 'gift.png'], ['cards', 'ace of cups.png'], ['cards', 'wheel of fortune.png']],
				landmark: ['make', 'crown.png', 35, -12, 0.6, 1.8] },
			{ id: 'errand-lane', art: '/images/rooms/guide/froggoli/errand-lane.webp', name: 'The errand lane', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#ffb26b', sky2: '#ffe3b3', hill: '#a8b86b', hill2: '#7d9b4f', ground: '#8fae52', ground2: '#4c702c', accent: '#ff9d3c',
				props: [['make', 'road ahead.png'], ['make', 'mailbox.png'], ['make', 'telephone line.png'], ['make', 'gps.png'], ['make', 'left arrow.png'], ['make', 'right arrow.png'], ['make', 'pointer.png'], ['deci', 'stop sign.png'], ['deci', 'church.png'], ['jbutton', 'home.png']],
				landmark: ['deci', 'church.png', 52, -20, 0, 3.0] }
		]
	},
	shrobbes: {
		character: ['make', 'Shrobbes.png'],
		environments: [
			{ id: 'the-pantry', art: '/images/rooms/guide/shrobbes/the-pantry.webp', pad: 'table', name: 'The pantry', kind: 'house', particles: 'none',
				sky: '#e8d3ae', sky2: '#e8d3ae', ground: '#8a5a33', ground2: '#5d3c22', accent: '#f2a03c',
				props: [['deci', 'shoppe.png'], ['make', 'bowl.png'], ['make', 'burger.png'], ['deci', 'cake.png'], ['deci', 'cash.png'], ['make', 'inventory.png'], ['deci', 'list.png'], ['deci', 'folder.png'], ['deci', 'feeder.png'], ['deci', 'gift.png']],
				landmark: ['deci', 'shoppe.png', 34, -12, 0, 2.2] },
			{ id: 'market-day', art: '/images/rooms/guide/shrobbes/market-day.webp', name: 'Market day', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#8fd0ff', sky2: '#e8f7ff', hill: '#9ccb7a', hill2: '#6fae52', ground: '#79bd58', ground2: '#437a2e', accent: '#ffe86b',
				props: [['make', 'road ahead.png'], ['make', 'tractor.png'], ['make', 'mailbox.png'], ['make', 'bowl.png'], ['make', 'boot.png'], ['make', 'hat.png'], ['deci', 'cash.png'], ['deci', 'church.png'], ['jbutton', 'shop.png'], ['jbutton', 'sale.png']],
				landmark: ['deci', 'church.png', 56, 20, 0, 3.0] },
			{ id: 'stockroom-deep', art: '/images/rooms/guide/shrobbes/stockroom-deep.webp', name: 'Stockroom deep', kind: 'cave', particles: 'motes',
				sky: '#33261e', sky2: '#4a3828', ground: '#2a1e16', ground2: '#17100b', accent: '#ffb35a',
				props: [['deci', 'tunnel.png'], ['make', 'key.png'], ['make', 'lock.png'], ['make', 'inventory.png'], ['make', 'tire.png'], ['deci', 'wrench.png'], ['deci', 'server.png'], ['deci', 'microchip.png'], ['deci', 'diskette.png'], ['deci', 'folder.png']],
				landmark: ['make', 'lock.png', 44, -14, 1.2, 2.4] }
		]
	},
	pillow: {
		character: ['make', 'Pillow.png'],
		environments: [
			{ id: 'the-bedroom', art: '/images/rooms/guide/pillow/the-bedroom.webp', pad: 'window', name: 'The bedroom', kind: 'house', particles: 'none',
				sky: '#5a5a7d', sky2: '#5a5a7d', ground: '#6b4a5a', ground2: '#45303c', accent: '#ffe9a6',
				props: [['deci', 'nightlight.png'], ['deci', 'headphones.png'], ['deci', 'speaker.png'], ['deci', 'watch.png'], ['deci', 'clothesline.png'], ['jbutton', 'home.png'], ['make', 'Pillow.png'], ['cards', 'the moon.png'], ['cards', 'ace of cups.png'], ['deci', 'gift.png']],
				landmark: ['cards', 'the moon.png', 48, -16, 3.4, 2.6, 1] },
			{ id: 'dream-deep', art: '/images/rooms/guide/pillow/dream-deep.webp', name: 'Dream-deep', kind: 'underwater', particles: 'bubbles',
				sky: '#1c4a8a', sky2: '#0a2e5c', ground: '#163a5c', ground2: '#06182e', accent: '#cfe4ff',
				props: [['cards', 'the moon.png'], ['cards', 'the star.png'], ['cards', 'ace of cups.png'], ['cards', 'wheel of fortune.png'], ['cards', 'king of cups.png'], ['cards', 'queen of cups.png'], ['make', 'bowl.png'], ['make', 'shoe.png'], ['make', 'heart.png']],
				landmark: ['cards', 'the moon.png', 54, 18, 5, 3.4, 1] },
			{ id: 'dusk-garden', art: '/images/rooms/guide/pillow/dusk-garden.webp', name: 'Dusk garden', kind: 'outdoors', particles: 'none', orb: 'moon',
				sky: '#4a4a8a', sky2: '#c98aa8', hill: '#4a5a7d', hill2: '#33404f', ground: '#3f6b52', ground2: '#1e3327', accent: '#ffe9a6',
				props: [['make', 'poppy.png'], ['make', 'clover.png'], ['make', 'house.png'], ['deci', 'church.png'], ['deci', 'the bird.png'], ['deci', 'nightlight.png'], ['make', 'heart.png'], ['jbutton', 'home.png']],
				landmark: ['make', 'house.png', 50, -22, 0, 3.2] }
		]
	},
	president: {
		character: ['make', 'Mr. President.png'],
		environments: [
			{ id: 'the-office', art: '/images/rooms/guide/president/the-office.webp', pad: 'table', name: 'The office', kind: 'house', particles: 'none',
				sky: '#cbb894', sky2: '#cbb894', ground: '#6d4a2b', ground2: '#453014', accent: '#b8232f',
				props: [['deci', 'computer.png'], ['deci', 'keyboard.png'], ['deci', 'diskette.png'], ['deci', 'list.png'], ['deci', 'folder.png'], ['deci', 'register.png'], ['deci', 'phone.png'], ['deci', 'watch.png'], ['jbutton', 'appts.png'], ['make', 'badge.png']],
				landmark: ['deci', 'computer.png', 36, -12, 0, 2.2] },
			{ id: 'vault-of-records', art: '/images/rooms/guide/president/vault-of-records.webp', name: 'Vault of records', kind: 'cave', particles: 'motes',
				sky: '#241d18', sky2: '#38302a', ground: '#1c1712', ground2: '#0e0b08', accent: '#ffc35a',
				props: [['make', 'lock.png'], ['make', 'key.png'], ['make', 'crown.png'], ['deci', 'server.png'], ['deci', 'microchip.png'], ['deci', 'diskette.png'], ['cards', 'judgment.png'], ['cards', 'the hierophant.png'], ['cards', 'the tower.png'], ['deci', 'tunnel.png']],
				landmark: ['make', 'crown.png', 46, -16, 1.4, 2.6] },
			{ id: 'parade-ground', art: '/images/rooms/guide/president/parade-ground.webp', name: 'Parade ground', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#7cc0f2', sky2: '#dff2ff', hill: '#8fc98a', hill2: '#5da653', ground: '#74b857', ground2: '#3c7529', accent: '#ffe86b',
				props: [['deci', 'church.png'], ['deci', 'stop sign.png'], ['make', 'house.png'], ['make', 'road ahead.png'], ['make', 'tractor.png'], ['make', 'crown.png'], ['make', 'badge.png'], ['make', 'balance.png'], ['deci', 'the bird.png']],
				landmark: ['deci', 'church.png', 58, -24, 0, 3.4] }
		]
	},
	sun: {
		character: ['make', 'new sun.png'],
		environments: [
			{ id: 'sunrise-hill', art: '/images/rooms/guide/sun/sunrise-hill.webp', pad: 'chair', name: 'Sunrise hill', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#ff9d6b', sky2: '#ffd9a8', hill: '#c9a45c', hill2: '#9a8a44', ground: '#a8ad4f', ground2: '#6d7030', accent: '#ffd21e',
				props: [['make', 'Mr. Sun.png'], ['make', 'new sun.png'], ['make', 'tractor.png'], ['make', 'road ahead.png'], ['make', 'house.png'], ['deci', 'the bird.png'], ['make', 'poppy.png'], ['make', 'clover.png'], ['deci', 'church.png'], ['cards', 'the sun.png']],
				landmark: ['make', 'Mr. Sun.png', 55, -26, 7.5, 5, 1] },
			{ id: 'sun-over-water', art: '/images/rooms/guide/sun/sun-over-water.webp', name: 'Sun over water', kind: 'underwater', particles: 'bubbles',
				sky: '#2fa8d8', sky2: '#0f6ea8', ground: '#2a7d8c', ground2: '#0a3d52', accent: '#ffe86b',
				props: [['make', 'water.png'], ['cards', 'wheel of fortune.png'], ['cards', 'the sun.png'], ['cards', 'ace of cups.png'], ['make', 'crown.png'], ['make', 'boot.png'], ['make', 'heart.png'], ['make', 'bowl.png']],
				landmark: ['cards', 'the sun.png', 52, 18, 5, 3.4, 1] },
			{ id: 'midday-garden', art: '/images/rooms/guide/sun/midday-garden.webp', name: 'Midday garden', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#8fd8ff', sky2: '#eafbff', hill: '#93d17e', hill2: '#65b34f', ground: '#7ec850', ground2: '#437a2e', accent: '#ffe86b',
				props: [['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'strawbeery.png'], ['make', 'house.png'], ['deci', 'church.png'], ['deci', 'the bird.png'], ['make', 'tractor.png'], ['make', 'boot.png'], ['cards', 'the sun.png']],
				landmark: ['make', 'house.png', 54, -20, 0, 3.2] }
		]
	},
	strawbeery: {
		character: ['make', 'strawbeery.png'],
		environments: [
			{ id: 'the-kitchen', art: '/images/rooms/guide/strawbeery/the-kitchen.webp', pad: 'table', name: 'The kitchen', kind: 'house', particles: 'none',
				sky: '#f0dcc0', sky2: '#f0dcc0', ground: '#9c6d3f', ground2: '#6d4728', accent: '#e86a5a',
				props: [['deci', 'cake.png'], ['make', 'bowl.png'], ['make', 'burger.png'], ['make', 'eat.png'], ['deci', 'feeder.png'], ['deci', 'gift.png'], ['deci', 'shoppe.png'], ['deci', 'list.png'], ['make', 'hat.png'], ['make', 'shoe.png']],
				landmark: ['deci', 'cake.png', 34, -12, 0, 2.0] },
			{ id: 'market-garden', art: '/images/rooms/guide/strawbeery/market-garden.webp', name: 'Market garden', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#a8dcff', sky2: '#f2fdff', hill: '#9ccb7a', hill2: '#6fae52', ground: '#79bd58', ground2: '#437a2e', accent: '#ffb35a',
				props: [['deci', 'shoppe.png'], ['make', 'tractor.png'], ['make', 'house.png'], ['make', 'poppy.png'], ['make', 'clover.png'], ['make', 'boot.png'], ['make', 'mailbox.png'], ['make', 'bowl.png'], ['deci', 'church.png'], ['jbutton', 'shop.png']],
				landmark: ['make', 'house.png', 52, -20, 0, 3.0] },
			{ id: 'preserves-cellar', art: '/images/rooms/guide/strawbeery/preserves-cellar.webp', name: 'Preserves cellar', kind: 'cave', particles: 'motes',
				sky: '#2e2018', sky2: '#453026', ground: '#241a12', ground2: '#120d08', accent: '#ffb35a',
				props: [['make', 'bowl.png'], ['deci', 'cake.png'], ['deci', 'gift.png'], ['make', 'key.png'], ['make', 'lock.png'], ['cards', 'four of pentacles.png'], ['cards', 'ace of pentacles.png'], ['make', 'heart.png'], ['deci', 'tunnel.png']],
				landmark: ['make', 'key.png', 44, -14, 1.2, 2.2] }
		]
	},
	leonard: {
		character: ['make', 'Leo-nard.png'],
		environments: [
			{ id: 'sunny-rock', art: '/images/rooms/guide/leonard/sunny-rock.webp', pad: 'chair', name: 'Sunny rock', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#a8d8f8', sky2: '#fdf3d0', hill: '#c2b06b', hill2: '#9a8a44', ground: '#b3a45c', ground2: '#77683a', accent: '#ffd76b',
				props: [['make', 'house.png'], ['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'boot.png'], ['make', 'hat.png'], ['make', 'shoe.png'], ['deci', 'the bird.png'], ['deci', 'church.png'], ['make', 'road ahead.png']],
				landmark: ['make', 'house.png', 52, -20, 0, 3.0] },
			{ id: 'warm-hollow', art: '/images/rooms/guide/leonard/warm-hollow.webp', name: 'Warm hollow', kind: 'cave', particles: 'motes',
				sky: '#3a2a20', sky2: '#54402c', ground: '#2a1e16', ground2: '#17100a', accent: '#ffb35a',
				props: [['make', 'tire.png'], ['make', 'hat.png'], ['make', 'shoe.png'], ['make', 'boot.png'], ['make', 'heart.png'], ['make', 'bad.png'], ['make', 'eye.png'], ['deci', 'tunnel.png']],
				landmark: ['make', 'heart.png', 42, -14, 1.0, 2.2] },
			{ id: 'sunny-windowsill', art: '/images/rooms/guide/leonard/sunny-windowsill.webp', name: 'Sunny windowsill', kind: 'house', particles: 'none',
				sky: '#ead9b0', sky2: '#ead9b0', ground: '#8a6238', ground2: '#5d4022', accent: '#ffb35a',
				props: [['deci', 'piano.png'], ['deci', 'nightlight.png'], ['deci', 'speaker.png'], ['deci', 'headphones.png'], ['deci', 'watch.png'], ['jbutton', 'home.png'], ['deci', 'clothesline.png'], ['deci', 'home.png'], ['make', 'music.png']],
				landmark: ['deci', 'piano.png', 34, 12, 0, 2.0] }
		]
	},
	appetite_advocate: {
		character: ['make', 'appetite advocate.png'],
		environments: [
			{ id: 'snack-bar', art: '/images/rooms/guide/appetite_advocate/snack-bar.webp', pad: 'table', name: 'Snack bar', kind: 'house', particles: 'none',
				sky: '#f2d8a0', sky2: '#f2d8a0', ground: '#7a4a33', ground2: '#4f2e20', accent: '#d6503a',
				props: [['make', 'burger.png'], ['deci', 'cake.png'], ['make', 'bowl.png'], ['make', 'eat.png'], ['deci', 'gift.png'], ['deci', 'feeder.png'], ['deci', 'shoppe.png'], ['jbutton', 'sale.png'], ['make', 'hat.png'], ['deci', 'envelope.png']],
				landmark: ['make', 'burger.png', 34, -12, 0, 2.0] },
			{ id: 'the-picnic', art: '/images/rooms/guide/appetite_advocate/the-picnic.webp', name: 'The picnic', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#9cd8ff', sky2: '#efffff', hill: '#8fc98a', hill2: '#5da653', ground: '#74b857', ground2: '#3c7529', accent: '#ff8a5a',
				props: [['deci', 'cake.png'], ['make', 'bowl.png'], ['make', 'burger.png'], ['deci', 'gift.png'], ['make', 'boot.png'], ['make', 'hat.png'], ['make', 'poppy.png'], ['make', 'clover.png'], ['make', 'mailbox.png'], ['deci', 'the bird.png']],
				landmark: ['make', 'house.png', 52, -20, 0, 3.0] },
			{ id: 'the-larder', art: '/images/rooms/guide/appetite_advocate/the-larder.webp', name: 'The larder', kind: 'cave', particles: 'motes',
				sky: '#2b1e18', sky2: '#40302a', ground: '#201512', ground2: '#120c0a', accent: '#ffb35a',
				props: [['make', 'key.png'], ['make', 'lock.png'], ['make', 'bowl.png'], ['deci', 'feeder.png'], ['deci', 'gift.png'], ['cards', 'four of pentacles.png'], ['cards', 'ace of pentacles.png'], ['deci', 'diskette.png'], ['deci', 'shoppe.png'], ['make', 'eat.png']],
				landmark: ['make', 'lock.png', 44, -14, 1.2, 2.4] }
		]
	},
	alien: {
		character: ['make', 'alien.png'],
		environments: [
			{ id: 'outside-looking-in', art: '/images/rooms/guide/alien/outside-looking-in.webp', pad: 'window', name: 'Outside looking in', kind: 'outdoors', particles: 'motes', orb: 'moon',
				sky: '#16264d', sky2: '#2a4a7a', hill: '#2c4a3a', hill2: '#1e362a', ground: '#2c5038', ground2: '#12241a', accent: '#ffe9a6',
				props: [['make', 'house.png'], ['deci', 'church.png'], ['deci', 'stop sign.png'], ['jbutton', 'home.png'], ['make', 'road ahead.png'], ['deci', 'the bird.png'], ['make', 'eye.png'], ['make', 'space.png'], ['cards', 'the star.png'], ['cards', 'the moon.png']],
				landmark: ['make', 'space.png', 54, -22, 6, 4, 1] },
			{ id: 'odd-corner', art: '/images/rooms/guide/alien/odd-corner.webp', name: 'The odd corner', kind: 'cave', particles: 'motes',
				sky: '#14261e', sky2: '#1e3a2e', ground: '#101c16', ground2: '#081008', accent: '#7df2a8',
				props: [['deci', 'server.png'], ['deci', 'microchip.png'], ['deci', 'computer.png'], ['deci', 'code.png'], ['deci', 'diskette.png'], ['deci', 'cdrom.png'], ['make', 'eye.png'], ['make', 'bad.png'], ['make', 'bullseye.png'], ['deci', 'question.png']],
				landmark: ['make', 'eye.png', 42, 0, 2.6, 3.6, 1] },
			{ id: 'bright-tank', art: '/images/rooms/guide/alien/bright-tank.webp', name: 'Bright tank', kind: 'underwater', particles: 'bubbles',
				sky: '#1a8a7d', sky2: '#0a4a5c', ground: '#14524a', ground2: '#06282e', accent: '#7df2e8',
				props: [['make', 'eye.png'], ['make', 'bullseye.png'], ['make', 'space.png'], ['make', 'key.png'], ['make', 'lock.png'], ['cards', 'wheel of fortune.png'], ['cards', 'the moon.png'], ['make', 'heart.png'], ['deci', 'question mark.png']],
				landmark: ['cards', 'the moon.png', 54, 18, 5, 3.4, 1] }
		]
	},
	canary: {
		character: ['make', 'canary.png'],
		environments: [
			{ id: 'song-post', art: '/images/rooms/guide/canary/song-post.webp', pad: 'chair', name: 'Song post', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#ffab8a', sky2: '#ffe8c8', hill: '#a8b86b', hill2: '#7d9b4f', ground: '#8fae52', ground2: '#4c702c', accent: '#ff8a3c',
				props: [['deci', 'the bird.png'], ['deci', 'church.png'], ['make', 'house.png'], ['make', 'poppy.png'], ['make', 'clover.png'], ['make', 'road ahead.png'], ['deci', 'stop sign.png'], ['make', 'telephone line.png'], ['make', 'music.png'], ['make', 'canary.png']],
				landmark: ['deci', 'church.png', 54, -22, 0, 3.2] },
			{ id: 'alarm-room', art: '/images/rooms/guide/canary/alarm-room.webp', name: 'Alarm room', kind: 'house', particles: 'none',
				sky: '#e8cdb4', sky2: '#e8cdb4', ground: '#8a5a38', ground2: '#5d3a22', accent: '#ff5a3c',
				props: [['deci', 'bell.png'], ['deci', 'watch.png'], ['deci', 'nightlight.png'], ['deci', 'speaker.png'], ['deci', 'headphones.png'], ['deci', 'phone.png'], ['make', 'music.png'], ['make', 'microphone.png'], ['deci', 'home.png']],
				landmark: ['deci', 'bell.png', 36, -12, 1.0, 1.8] },
			{ id: 'high-perch', art: '/images/rooms/guide/canary/high-perch.webp', name: 'High perch', kind: 'cave', particles: 'motes',
				sky: '#2a2438', sky2: '#3d3454', ground: '#201a2a', ground2: '#120e1a', accent: '#ffc35a',
				props: [['make', 'eye.png'], ['make', 'bullseye.png'], ['make', 'key.png'], ['make', 'heart.png'], ['make', 'crown.png'], ['make', 'smoke.png'], ['deci', 'the bird.png'], ['make', 'explosion.png']],
				landmark: ['make', 'eye.png', 44, -14, 2.4, 3.0, 1] }
		]
	},
	squirrelly: {
		character: ['make', 'Squirrelly.png'],
		environments: [
			{ id: 'hollow-tree', art: '/images/rooms/guide/squirrelly/hollow-tree.webp', pad: 'chair', name: 'Hollow tree', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#a8dcff', sky2: '#fff3c8', hill: '#b39a5c', hill2: '#8a6d3c', ground: '#9c7a44', ground2: '#5d4826', accent: '#ffb35a',
				props: [['make', 'acorn.png'], ['make', 'house.png'], ['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'boot.png'], ['make', 'key.png'], ['make', 'heart.png'], ['deci', 'church.png'], ['make', 'Squirrelly.png']],
				landmark: ['make', 'acorn.png', 40, -14, 0, 2.6] },
			{ id: 'spare-hoard', art: '/images/rooms/guide/squirrelly/spare-hoard.webp', name: 'Spare hoard', kind: 'cave', particles: 'motes',
				sky: '#33241a', sky2: '#4a3524', ground: '#261a12', ground2: '#140e08', accent: '#ffb35a',
				props: [['make', 'key.png'], ['make', 'lock.png'], ['make', 'tire.png'], ['make', 'boot.png'], ['make', 'shoe.png'], ['make', 'hat.png'], ['deci', 'wrench.png'], ['deci', 'diskette.png'], ['deci', 'cdrom.png'], ['make', 'inventory.png'], ['make', 'gps.png']],
				landmark: ['make', 'key.png', 44, -14, 1.2, 2.2] },
			{ id: 'lost-and-found', art: '/images/rooms/guide/squirrelly/lost-and-found.webp', name: 'Lost and found', kind: 'house', particles: 'none',
				sky: '#dccbb2', sky2: '#dccbb2', ground: '#7d5f3e', ground2: '#543e28', accent: '#e86aa8',
				props: [['deci', 'list.png'], ['deci', 'folder.png'], ['make', 'inventory.png'], ['deci', 'watch.png'], ['deci', 'diskette.png'], ['deci', 'clothesline.png'], ['jbutton', 'home.png'], ['deci', 'gift.png'], ['deci', 'question mark.png']],
				landmark: ['deci', 'question mark.png', 36, -12, 1.0, 1.8] }
		]
	},
	madam_withdrawal: {
		character: ['make', 'Madam Withdrawal.png'],
		environments: [
			{ id: 'quiet-corner', art: '/images/rooms/guide/madam_withdrawal/quiet-corner.webp', pad: 'window', name: 'Quiet corner', kind: 'house', particles: 'none',
				sky: '#cbb4c0', sky2: '#cbb4c0', ground: '#6b4a56', ground2: '#45303a', accent: '#e86aa8',
				props: [['deci', 'nightlight.png'], ['jbutton', 'home.png'], ['deci', 'clothesline.png'], ['deci', 'watch.png'], ['deci', 'headphones.png'], ['deci', 'speaker.png'], ['make', 'heart.png'], ['deci', 'gift.png'], ['deci', 'home.png']],
				landmark: ['jbutton', 'home.png', 36, -12, 0, 2.0] },
			{ id: 'stem-garden', art: '/images/rooms/guide/madam_withdrawal/stem-garden.webp', name: 'Stem garden', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#b8e8d8', sky2: '#f2ffe8', hill: '#93cc8a', hill2: '#65a85f', ground: '#79bd58', ground2: '#437a2e', accent: '#e86aa8',
				props: [['make', 'poppy.png'], ['make', 'clover.png'], ['make', 'acorn.png'], ['make', 'house.png'], ['deci', 'the bird.png'], ['make', 'boot.png'], ['make', 'bowl.png'], ['make', 'Madam Withdrawal.png'], ['make', 'heart.png']],
				landmark: ['make', 'house.png', 52, -20, 0, 3.0] },
			{ id: 'deep-calm', art: '/images/rooms/guide/madam_withdrawal/deep-calm.webp', name: 'Deep calm', kind: 'underwater', particles: 'bubbles',
				sky: '#2a6b7d', sky2: '#123a4a', ground: '#1c4a52', ground2: '#0a242e', accent: '#e8a8c8',
				props: [['cards', 'ace of cups.png'], ['cards', 'the moon.png'], ['make', 'heart.png'], ['make', 'bowl.png'], ['make', 'shoe.png'], ['make', 'water.png'], ['make', 'Withdrawal.png']],
				landmark: ['cards', 'the moon.png', 54, 18, 5, 3.4, 1] }
		]
	},
	doctor: {
		character: ['jbutton', 'doctor.png'],
		environments: [
			{ id: 'the-surgery', art: '/images/rooms/guide/doctor/the-surgery.webp', pad: 'table', name: 'The surgery', kind: 'house', particles: 'none',
				sky: '#dcebe8', sky2: '#dcebe8', ground: '#5f7a72', ground2: '#3c504a', accent: '#35b6e8',
				props: [['deci', 'computer.png'], ['deci', 'measures.png'], ['deci', 'watch.png'], ['make', 'microphone.png'], ['deci', 'list.png'], ['deci', 'folder.png'], ['make', 'heart.png'], ['make', 'eye.png'], ['deci', 'register.png'], ['deci', 'speaker.png']],
				landmark: ['make', 'heart.png', 36, -12, 0, 2.0] },
			{ id: 'dispensary', art: '/images/rooms/guide/doctor/dispensary.webp', name: 'Dispensary shelves', kind: 'cave', particles: 'motes',
				sky: '#1c2e2c', sky2: '#2a4440', ground: '#16211f', ground2: '#0a1210', accent: '#35b6e8',
				props: [['make', 'key.png'], ['make', 'lock.png'], ['deci', 'feeder.png'], ['deci', 'gift.png'], ['make', 'bowl.png'], ['deci', 'microchip.png'], ['deci', 'server.png'], ['deci', 'diskette.png'], ['cards', 'ace of pentacles.png'], ['deci', 'tunnel.png']],
				landmark: ['make', 'lock.png', 44, -14, 1.2, 2.4] },
			{ id: 'fresh-air-clinic', art: '/images/rooms/guide/doctor/fresh-air-clinic.webp', name: 'Fresh-air clinic', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#a8dcff', sky2: '#f2fdff', hill: '#8fc98a', hill2: '#5da653', ground: '#74b857', ground2: '#3c7529', accent: '#35b6e8',
				props: [['make', 'house.png'], ['deci', 'church.png'], ['deci', 'the bird.png'], ['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'road ahead.png'], ['jbutton', 'home.png'], ['make', 'boot.png'], ['make', 'heart.png']],
				landmark: ['deci', 'church.png', 54, -20, 0, 3.0] }
		]
	},
	scarapy: {
		character: ['make', 'Scarapy.png'],
		environments: [
			{ id: 'winding-path', art: '/images/rooms/guide/scarapy/winding-path.webp', pad: 'chair', name: 'Winding path', kind: 'outdoors', particles: 'none', orb: 'moon',
				sky: '#3a2a4a', sky2: '#7d5a8a', hill: '#4a3a56', hill2: '#33263e', ground: '#4a5a44', ground2: '#26301f', accent: '#ff8ad8',
				props: [['make', 'road ahead.png'], ['make', 'detour.png'], ['deci', 'tunnel.png'], ['deci', 'stop sign.png'], ['deci', 'church.png'], ['make', 'boot.png'], ['make', 'tire.png'], ['make', 'gps.png'], ['make', 'left arrow.png'], ['make', 'right arrow.png']],
				landmark: ['make', 'detour.png', 46, -16, 0, 2.6] },
			{ id: 'tight-corner', art: '/images/rooms/guide/scarapy/tight-corner.webp', name: 'Tight corner', kind: 'cave', particles: 'motes',
				sky: '#1e1626', sky2: '#322244', ground: '#171020', ground2: '#0c0812', accent: '#ff8ad8',
				props: [['deci', 'tunnel.png'], ['make', 'key.png'], ['make', 'lock.png'], ['make', 'eye.png'], ['cards', 'the tower.png'], ['cards', 'the devil.png'], ['make', 'smoke.png'], ['make', 'bad.png'], ['make', 'Scarapy.png']],
				landmark: ['cards', 'the tower.png', 50, -18, 0, 2.6] },
			{ id: 'side-stream', art: '/images/rooms/guide/scarapy/side-stream.webp', name: 'Side stream', kind: 'underwater', particles: 'bubbles',
				sky: '#3a3a7d', sky2: '#1c2a5c', ground: '#26304a', ground2: '#101826', accent: '#ff8ad8',
				props: [['make', 'water.png'], ['make', 'boot.png'], ['make', 'tire.png'], ['make', 'key.png'], ['make', 'crown.png'], ['make', 'heart.png'], ['cards', 'wheel of fortune.png'], ['make', 'Scarapy.png']],
				landmark: ['make', 'crown.png', 40, -14, 0.6, 1.8] }
		]
	},
	lilys_boyfriend: {
		character: ['make', "Lily's boyfriend.png"],
		environments: [
			{ id: 'under-the-cap', art: '/images/rooms/guide/lilys_boyfriend/under-the-cap.webp', pad: 'chair', name: 'Under the cap', kind: 'outdoors', particles: 'clouds', orb: 'sun',
				sky: '#ffc98a', sky2: '#fff0c8', hill: '#c2a45c', hill2: '#9a7d38', ground: '#a8883c', ground2: '#6d5426', accent: '#ff9d3c',
				props: [['make', 'acorn.png'], ['make', 'house.png'], ['make', 'clover.png'], ['make', 'poppy.png'], ['make', 'mailbox.png'], ['jbutton', 'home.png'], ['make', 'heart.png'], ['deci', 'the bird.png'], ['make', 'boot.png'], ['make', "Lily's boyfriend.png"]],
				landmark: ['make', 'acorn.png', 42, -14, 0, 2.8] },
			{ id: 'the-waiting-room', art: '/images/rooms/guide/lilys_boyfriend/the-waiting-room.webp', name: 'The waiting room', kind: 'house', particles: 'none',
				sky: '#ecd9b8', sky2: '#ecd9b8', ground: '#8a6238', ground2: '#5d4022', accent: '#e86a5a',
				props: [['jbutton', 'home.png'], ['deci', 'gift.png'], ['deci', 'cake.png'], ['deci', 'watch.png'], ['deci', 'clothesline.png'], ['deci', 'nightlight.png'], ['make', 'heart.png'], ['deci', 'piano.png'], ['deci', 'envelope.png']],
				landmark: ['deci', 'piano.png', 34, 12, 0, 2.0] },
			{ id: 'root-cellar', art: '/images/rooms/guide/lilys_boyfriend/root-cellar.webp', name: 'Root cellar', kind: 'cave', particles: 'motes',
				sky: '#2e2418', sky2: '#453626', ground: '#221a12', ground2: '#120e08', accent: '#ffb35a',
				props: [['make', 'key.png'], ['make', 'lock.png'], ['make', 'heart.png'], ['deci', 'gift.png'], ['make', 'bowl.png'], ['make', 'eye.png'], ['deci', 'tunnel.png'], ['make', 'acorn.png']],
				landmark: ['make', 'heart.png', 42, -14, 1.0, 2.2] }
		]
	},
	disoriented_cat: {
		character: ['make', 'disoriented cat.png'],
		environments: [
			{ id: 'the-tilting-room', art: '/images/rooms/guide/disoriented_cat/the-tilting-room.webp', pad: 'window', name: 'The tilting room', kind: 'house', particles: 'none',
				sky: '#cfd6b8', sky2: '#cfd6b8', ground: '#7a6a4a', ground2: '#52462e', accent: '#7ec8e8',
				props: [['make', 'bowl.png'], ['deci', 'watch.png'], ['deci', 'nightlight.png'], ['deci', 'clothesline.png'], ['jbutton', 'home.png'], ['deci', 'speaker.png'], ['deci', 'question mark.png'], ['make', 'bad.png'], ['deci', 'envelope.png']],
				landmark: ['deci', 'question mark.png', 36, -12, 1.0, 1.8] },
			{ id: 'wobbly-garden', art: '/images/rooms/guide/disoriented_cat/wobbly-garden.webp', name: 'Wobbly garden', kind: 'outdoors', particles: 'clouds', orb: 'none',
				sky: '#b8c8c0', sky2: '#e8f2e8', hill: '#8aa894', hill2: '#637a68', ground: '#7d947d', ground2: '#4a5c4a', accent: '#7ec8e8',
				props: [['make', 'poppy.png'], ['make', 'clover.png'], ['make', 'house.png'], ['make', 'road ahead.png'], ['make', 'boot.png'], ['make', 'detour.png'], ['deci', 'stop sign.png'], ['make', 'disoriented cat.png']],
				landmark: ['make', 'detour.png', 46, -16, 0, 2.6] },
			{ id: 'sick-bay-hollow', art: '/images/rooms/guide/disoriented_cat/sick-bay-hollow.webp', name: 'Sick-bay hollow', kind: 'cave', particles: 'motes',
				sky: '#26302a', sky2: '#3a4a3e', ground: '#1c241e', ground2: '#0e120e', accent: '#7ec8e8',
				props: [['make', 'bowl.png'], ['deci', 'feeder.png'], ['deci', 'gift.png'], ['make', 'lock.png'], ['make', 'key.png'], ['cards', 'temperance.png'], ['cards', 'the hermit.png'], ['make', 'bad.png'], ['make', 'eye.png']],
				landmark: ['cards', 'temperance.png', 44, -14, 1.2, 2.2] }
		]
	}
};

var JAWN_CHARACTER_ENVIRONMENT_DIRS = {
	make: '/images/make believe/',
	deci: '/images/decipherable/',
	jbutton: '/images/jbuttons/',
	cards: '/images/cards/'
};

// The day's environment for a character (dayIndex counts calendar days, as
// thejawnFaceDayIndex in persona_face.js). Unknown characters are Jawn.
function jawnCharacterEnvironmentFor(id, dayIndex) {
	var cast = JAWN_CHARACTER_ENVIRONMENTS[id] || JAWN_CHARACTER_ENVIRONMENTS.jawn;
	var list = cast.environments || [];
	if (!list.length) { return null; }
	var n = Number(dayIndex);
	if (!isFinite(n)) { n = 0; }
	var i = Math.floor(Math.abs(n)) % list.length;
	return list[i];
}

// Every environment flattened into a screensaver scene, in cast order: the
// painter `kind`, the character bouncing through it in the side view, and
// the shared prop list both views place.
function jawnCharacterEnvironmentScenes() {
	var out = [];
	var order = ['jawn', 'froggoli', 'shrobbes', 'pillow', 'president', 'sun', 'strawbeery', 'leonard', 'appetite_advocate', 'alien', 'canary', 'squirrelly', 'madam_withdrawal', 'doctor', 'scarapy', 'lilys_boyfriend', 'disoriented_cat'];
	for (var oi = 0; oi < order.length; oi++) {
		var id = order[oi];
		var cast = JAWN_CHARACTER_ENVIRONMENTS[id];
		if (!cast) { continue; }
		var list = cast.environments || [];
		for (var ei = 0; ei < list.length; ei++) {
			var env = list[ei];
			var scene = {};
			for (var key in env) {
				if (Object.prototype.hasOwnProperty.call(env, key)) { scene[key] = env[key]; }
			}
			scene.key = env.kind;
			scene.character = id;
			scene.charImg = cast.character;
			out.push(scene);
		}
	}
	return out;
}

// A prop's URL, for a surface that places the picture itself (the Health
// stage's edge props). Unknown folders fall back to the house pictures.
function jawnCharacterEnvironmentPropUrl(prop) {
	if (!prop || !prop[0] || !prop[1]) { return ''; }
	var dir = JAWN_CHARACTER_ENVIRONMENT_DIRS[prop[0]] || '/images/make believe/';
	return encodeURI(dir + prop[1]);
}

if (typeof window !== 'undefined') {
	window.JawnCharacterEnvironments = JAWN_CHARACTER_ENVIRONMENTS;
	window.JawnCharacterEnvironmentFor = jawnCharacterEnvironmentFor;
	window.JawnCharacterEnvironmentScenes = jawnCharacterEnvironmentScenes;
	window.JawnCharacterEnvironmentPropUrl = jawnCharacterEnvironmentPropUrl;
}
if (typeof module !== 'undefined' && module.exports) {
	module.exports = {
		environments: JAWN_CHARACTER_ENVIRONMENTS,
		forDay: jawnCharacterEnvironmentFor,
		scenes: jawnCharacterEnvironmentScenes,
		propUrl: jawnCharacterEnvironmentPropUrl
	};
}

# Guide characters

The Guide wears one of seven avatars. Jawn keeps his hand-written rig
(`templates/persona/face.html.ep`); Froggoli, Shrobbes, Pillow, Mr. President,
Mr. Sun and Strawbeery are data files under
`lib/JawnOS/Domain/Characters/`. Every one of them runs on the same
`public/js/manager/persona_face.js` engine, so the idle repertoire is identical:
breathing and blinking, the eyes following the pointer, `look`, `stretch`,
`yawn`, `wink`, `dance` and `doze`, the resting mouth, and the eight moods.

The chosen character is a house-wide setting, `health/guide_character`, picked
in **Health → Guide → Guide character**. The same avatar is drawn on the Guide
pill's portrait, in the large room scene on the Guide stage, and on the desktop
companion. Changing it swaps all three at once.

## One character, one JSON file

`lib/JawnOS/Domain/Characters/<id>.json`. The id is lower case and is also the
`data-character` attribute. `lib/JawnOS/Domain/GuideCharacters.pm` loads the
files, validates that they are drawable, and falls back to Jawn for a missing or
broken one.

```json
{
  "id": "froggoli",
  "name": "Froggoli",
  "default_outfit": "plain",
  "mouth_cx": 93,
  "mouth_cy": 170,
  "palette": {
    "body": "#7ec850",
    "skin": "#eef3b0",
    "ink": "#141414",
    "sclera": "#ffffff",
    "accent": "#2a7fa0"
  },
  "body_path": "M 40 60 Q 100 10 160 60 ... Z",
  "decor": "<g> ... ears, rays, spots, hair, a nose ... </g>",
  "clothes": {
    "plain": "<path d=\"...\" fill=\"#2a7fa0\" stroke=\"#141414\" stroke-width=\"2.5\"/>"
  },
  "accessories": {}
}
```

- `body_path` — the silhouette, a closed SVG path (`M ... Z`). It is filled,
  outlined, and used as the mouth mask, so it must cover the eyes and mouth.
- `decor_back` — optional raw SVG drawn behind the body: a tail, the sun's rays,
  long hair, a curl.
- `decor` — optional raw SVG drawn over the body and under the eyes: ears,
  spots, short hair, a nose. Use explicit hex colours.
- `decor_front` — optional raw SVG drawn over the mouth rim and under the eyes:
  a tongue, a drool drop, a bubble.
- `clothes` — an object of outfit name → raw SVG. `plain` is required. A second
  outfit is optional; when there is more than one the rig rotates them by the
  calendar day, exactly as Jawn rotates his wardrobe. Clothes paint after the
  eyes and mouth, so leave the mouth (around `x 93, y 170`) clear.
- `accessories` — optional object of name → raw SVG, hidden unless a caller asks
  for it.
- `palette` — `body` (the silhouette), `skin` (lids and arms, often the same as
  body), `ink` (outlines and pupils), `sclera` (eye whites), `accent` (spare).

## The rig contract

The template owns the animated geometry; the data only changes the drawing:

| part | fixed position | why |
| --- | --- | --- |
| eyes | centres `86,103` and `104,103`, sclera `rx 8 ry 11` | blink, wink, lid droop and gaze move them |
| brows | arcs around `y 88` | brow raise and furrow rotate them |
| mouth | `data-cx`/`data-cy`, default `93,170` | the aperture/curve engine rewrites the path |
| arms | pivots `58,166` and `142,166` | stretch, yawn and dance rotate them |
| canvas | `viewBox="0 0 200 240"` | every surface sizes the same rig |

So the body must cover x 78–112, y 92–114 for the eyes and x 63–123, y 152–188
for the mouth. A head-only character (Mr. President) is fine: draw the head to
fill that region and the clothes below it. A round character (Mr. Sun) is fine
too. The arms are hidden until an act raises them; draw a body that can carry
them, or accept that a stretch reaches out from the body's sides.

## Source art and clipped edges

The originals live in `public/images/make believe/` (Strawbeery is
`public/icons/original/images/make believe/strawbeery.png`). A few were cropped
by the canvas, and the vector version must draw what the crop hid:

- **Mr. Sun** — the bottom of the body and the bottom ray are cut off. `new sun.png`
  is the complete drawing; finish the ring.
- **Froggoli** — the left forefoot/toes touch the left edge. Give the frog a
  complete limb.
- **Shrobbes** — the ear tips touch the top edge. Finish both ears.
- **Pillow** — the ear tips touch the top edge. Finish both ears.
- **Mr. President** — a head only. Add the suit and tie.
- **Strawbeery** — the PNG is opaque and fills its frame. Redraw the whole
  character (long strawberry-orange hair) and give her clothes.

## Secondary motion

Any element with `data-motion` is animated by `persona_face.js` on top of the
shared repertoire. The role name is only a label; the attributes choose the
motion:

| attribute | meaning |
| --- | --- |
| `data-pivot="x y"` | rotation pivot |
| `data-swing="deg"` | base sway amplitude (default 6) |
| `data-speed="mult"` | base sway speed (default 1) |
| `data-phase="0..1"` | phase offset |
| `data-gesture="tongue"` | a short extension along `data-angle` |
| `data-gesture="twitch"` | a short extra twist on top of the sway |
| `data-gesture="spin"` | a continuous rotation at `data-spin` deg/sec |
| `data-gesture="pulse"` | a small scale pulse about the pivot |
| `data-period`, `data-length` | tongue/twitch timing, seconds |
| `data-reach="px"`, `data-angle="deg"` | tongue extension and direction |

A motion group must be one element (`<g>` or `<path>`). An authored
`transform` is preserved and the motion is composed after it. A
`data-motion="tongue"` group is hidden at rest and shown only during its pulse,
so draw it at the mouth as if it were already out. Reduced motion holds every
part at its authored pose.

Put a tail, the sun's rays or long hair in `decor_back` (behind the body); ears,
spots, short hair and a nose in `decor`; a tongue in `decor_front` (over the
mouth rim). The eyes and mouth stay the rig's; do not draw those.

## Looking at a motion frame

`perl scripts/guide_character_check.pl sun --t=1.2` also writes a still frame
with the real engine (`.shots/characters/sun-pose.png`). For a tongue pulse,
pick t at the peak: `local = ((t + phase*period) % period + period) % period`
equals `length/2`.

## Check one before you commit

```
perl scripts/guide_character_check.pl froggoli
```

It validates the JSON, renders `templates/persona/character.html.ep`, refuses a
rig missing any id `persona_face.js` looks up, and writes
`.shots/characters/<id>.svg` plus a Chromium-rendered `.png` so the art can be
looked at. `.shots/` is gitignored.

## Tests

`t/786-guide-characters.t` claims the loader, the template, every data file and
the check script: it renders each character and asserts the rig ids, the clothes
group and the palette, so a broken file fails the push instead of disappearing
behind the Jawn fallback.

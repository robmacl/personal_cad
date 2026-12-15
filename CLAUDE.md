# Personal CAD

Robert's own SolidWorks work: parts for 3D printing (FDM, his own printer) and for machining.

This is a git repository and a PUBLIC one (github.com/robmacl/personal_cad). Commit and push only
when Robert asks. Third-party files (datasheets, downloaded models) stay on disk but out of git
through `.gitignore`. Bambu Studio `.3mf` project files carry his Bambu account id: ask before
adding one.

## Before any design work

Load the `solidworks-cad` skill (`~/.claude/skills/solidworks-cad/SKILL.md`). It covers attaching to
the running SolidWorks, the generator pattern, API pitfalls, and checking. Claude designs and builds
the parts by script; it does not hand back sketches for Robert to model.

## Layout

- `3D print/` — older hand-modelled parts, 2021–2025 (gears, frames, caddies, brackets, boxes), with
  their STL/3MF exports, drawings and two Cura profiles (`pla_plus`, `overture_petg_coarse_black`).
  All of it is Robert's own work: read for reference, never overwrite. New exports get new names.
- `light_box/` — built by script, started Nov 2026. `light_box_notes.txt` is the record; its last
  entries say where the project stands and which print files are current.

## Convention for scripted projects

Each new project gets its own directory, laid out like `light_box/` (or the squeeze-controller
example the skill points to):

- `<project>/generate/` — `*_params.json` (every dimension, mm), the generator `.ps1`, the section
  and clash check, drawing script.
- `<project>/` — the SLDPRT/SLDASM output and a `*_notes.txt` design-notes file saying what the
  numbers mean, what was checked and what was not.
- `<project>/stl/` — dated print exports, current ones only; `<project>/stl/superseded/` — the
  old ones. `<project>/check/` — pictures and section drawings.

The JSON and the script are the design; the SLDPRT is output and is rebuilt in place.

## How a scripted project runs

- Robert measures, says how the thing is used, and decides. Claude designs, builds, checks, exports
  and writes it down. Ask him only for what is his: use, bench stock, measurements of real parts.
- Every change goes the whole way round: edit the JSON or script, rebuild, read the report, look at
  the picture, run the clash check on the meshes, export under a new dated name (`_2026-11-25`,
  then `a`, `b`, ...), add a dated entry to the notes (what changed and why, CHECKED, NOT CHECKED,
  which file it supersedes), close the project's documents in SolidWorks. Never close or save his.
- Tell him which print file is current every time one changes. A superseded export stays on disk
  but moves to `stl/superseded/` in the same step, so `stl/` holds only what is current. Never
  move or edit his slicer projects (`.3mf`).
- When a printed feature is off by far more than a print can be (a 5.6 hole that measures 4.0),
  find out which file was sliced before touching the design. A saved slicer project keeps the
  model it was made with, whatever the project is called. (A cap reprinted on Dec 1 came from
  the Nov 23 file inside a project named after a foot.) Give him a tell he can see on the part.
- A dimension scaled off a photo is good to a couple of millimetres. Mark it as an estimate, give
  the feature float to match, and get the one caliper reading before a long print.
- When his numbers don't close, suspect a misread before inventing geometry to explain it. (A
  channel width that would not close was a handwritten 3.32 read as 3.92.)
- Before using a catalogue figure, read the page's own words on how it is used and get the part
  measured, before reasoning from the numbers. (The heat-set insert hole was drawn wrong twice
  from the hole diameter alone. The page said in one sentence: drill a straight hole, then taper
  the top half. And the insert is not a plain cone: its widest knurls are near the middle.)
- Before a long print, go back over every fit and ask what absorbs each uncertainty, in each
  direction. (The handle's screw slots had float up and down but almost none along the channel.)
- When a dry fit misbehaves, find out what is touching what before prescribing. Pinched on its
  thickness, bottomed on an edge and hung up on a corner all feel the same from outside and want
  different fixes.
- He may not be able to reprint (no filament in that colour, no time). Give a fix for the parts in
  hand as well as the corrected file.
- For a set of identical parts, print one and try it before the rest.
- An untried fit gets a coupon first: a small piece with only that feature on it, built by the
  same code as the real part. (The handle's taper joint: a square of roof with one socket, and the
  end of one leg.) Say what to measure on it and what range is fine.
- With every print file, say how it lies on the bed in words he can match in the slicer: which
  face is down and what he will see when it loads. The STLs are in the design frame, not print
  orientation. And say which kind of support, or that there is none.
- Another Claude session may be driving the same SolidWorks (the Squeeze work). The scripts take
  turns through a build lock; the skill says how. A generator without the lock gets it first.

## Precision and fits

These are one-off parts, mostly 3D printed, fitted to materials Robert has on the bench. Don't go
crazy with precision.

- The default is a liberal gap. Unless there is a reason for a snug fit, give generous clearance.
  Too much slop means a rattle, which a dab of RTV cures; too little means filing or a reprint.
- Design in slop and overlap: slots, floating fits, clearance that a screw or adhesive takes up.
  A fit that only works if a caliper reading is right to 0.1 mm is a design fault, not a
  measurement problem. Don't chase hundredths on sheet metal, hardware-store extrusion or prints.
- But don't design to worst-case datasheet tolerances either. That piles up slop nobody needs
  (official tolerances on acrylic sheet thickness, for one, are very wide). Robert measures the
  actual material for the project so the design can use the measured value plus a modest margin.
  The point of his measuring is to catch big surprises, not to supply a fourth significant figure.
- So: measured value, sensible clearance, and one adjustable feature where two uncertain things meet.
  When his numbers don't quite close, pick the reading that matters for the part and move on.
- Not a blanket rule: for work projects and machined parts he sometimes holds tighter tolerances.
  Ask or follow the drawing there; this section is about the home one-offs.

### Tolerancing with his processes (a draft of the principles, in Claude's words, for him to edit)

His own description: seat of the pants and cut-and-try. For prototypes, removing material to make
things fit avoids scrapping a part; but it is nicer when things go together without modification.

1. A fit is only as good as the roughest process in it. A printed part meeting a sawn extrusion is
   a saw-tolerance joint, however well the print is made.
2. Decide for each fit which kind it is, and say so in the notes:
   - CLEARANCE: must go together untouched. Give it a liberal gap and something (a slot, a screw,
     adhesive, RTV) to take up what is left. This is the default.
   - FITTED: deliberately left with material to remove at assembly. Use it only where the fit has
     to be closer than the process can hold, or where a second part would be costly.
3. Put the error on the side that can be fixed with the tools at hand:
   - lengths and outside faces: leave long or proud (they can be trimmed or filed);
   - round holes that a drill can reach: leave small (they can be drilled);
   - slots, pockets and inside corners: leave BIG. Nobody can file inside a 3 mm slot or a blind
     corner, so these never get the "leave material" treatment.
4. One adjustable feature where two uncertain things meet, and know how much of it is used up.
5. Measured value plus a modest margin, as above; not the datasheet's worst case.

Numbers that came out of the light box, to start from next time:

- A printed slot that something slides into: 0.5 to 0.6 mm of drawn clearance. One drawn at 0.25
  came out at about 0.1 and pinched.
- Stock he cuts to length on the chop saw: allow +/-1.5 mm (his figure; one channel in four was
  1 mm short). A cut length must not be the only thing that sets a clearance; where two pieces
  must match, they are cut clamped together.
- Anything over a foot is measured with a ruler or tape unless it is on the milling machine's DRO.
  So a long dimension is known to about a millimetre at best. Get precision from short local
  features (a tongue, a slot, a seat), never from an overall length.
- Screw slots: at least +/-1 mm of float in every direction the parts could be off, not only the
  obvious one. Say which washer covers the slot.
- Count what locates each part. If it is located twice (a land and a screw, a foot and a bracket),
  all the error lands on one float: know which one and how much of it is left.
- A gap that screws pull closed is not a free clearance. Whichever way it is off, the part bends:
  pulled in if loose, sprung out if tight. Draw it size on size against the measured part (his
  call, on the handle legs that clamp onto the rivet-nut flanges).
- Get the distance a fit depends on as one direct reading, not as a sum of others. The distance
  across those flanges, built from a width and a small depth reading, was 0.9 mm out.
- A pocket that takes a square corner gets a relief at its inside corner, not a fillet. The sharp
  tip rides up on a fillet and stops the part short.
- Different materials grow differently: acrylic about three times as fast as aluminium. Leave room
  and don't bond rigidly all round.
- Two things fixed to each other at both ends of a long dimension (the frame on the lamp, top
  brackets and feet): one end locates, the other slides, and the sliding end gets float for the
  whole stack of both lengths. Add it up before drawing: length by tape 1, each hole position
  0.5, saw cut 1.5, seating 0.5, prints 0.5. On the light box that is 4.5 worst case and 2.1
  root sum square; the first brackets had 1.9 and the frame came 1 long. Now +/-4.4 at the top.
  (Not yet shown to have been needed: the cocked brackets of Dec 14 were the two hands swapped.)
- Something to think about on each design: can any of these parts be confused with one another,
  or put on the wrong way round, and what are we going to do about it this time? Ways that
  have come up so far: make the parts the same; make them so they really will not assemble
  wrong (a gross interference, where it costs nothing in function or looks); or mark them (a
  small L or R, an arrow for which end is up, somewhere it does not show). Which one is a
  judgment for the part in hand.
  The case behind it (Dec 14 2026): the two top brackets were mirror images that differed only
  by a relief pocket on the hidden face. They went on swapped, the plain edge sat against a
  screw head, and the brackets cocked: an interference too subtle to notice. Robert asked why
  there were two hands at all. The bracket became one part, relieved at both edges; the feet,
  which really are handed, got an L and an R under the sole.
- Those swapped brackets drew two wrong diagnoses from Claude in one day (float used up; pocket
  too shallow), each with new print files, before Robert's third photo showed the pocket on the
  wrong side. "What is touching what" includes the side that is not in the picture.
- A gap that is only there to keep two parts from touching wants a few millimetres, not half of
  one. Half a millimetre is a fit: fuzzy skin takes 0.2 of it and the rest goes in the stack.
  (Cap to foot sole: drawn 0.5, touching as built, 0.7 at most with the screws loose. Now 3.)

## 3D printing: things that have bitten

- Everything closes in. Walls come out a little fat, inside corners bulge, and a face on the bed
  spreads. Chamfer hole mouths and edges that sit on the bed.
  That is a rule for slots and small holes. A 25 mm open socket with a tenon in it came out
  loose, not tight (see the taper joint below). A plain 4.3 hole standing upright, mouth on the
  bed, measured 4.0 at the mouth and 3.84 at the bottom.
- Heat-set inserts: the hole prints to size, with a small chamfer on the mouth. No finish
  drilling. For the M3 tapered insert (McMaster 94180A333, 6.4 long) the hole is the catalogue's:
  straight 4.70 (No. 13) to 8 deep, opened at 8 degrees included over the top 3.2 only, 5.15 at
  the mouth. The insert measures 4.86 at the narrow end and 5.56 over the widest knurls, which
  sit about 2.8 below the flange top: 0.8 of bite there. Coupon `lb_test_insert` (three sizes,
  Dec 1 2026, plain PETG, hole compensation 0.15 a side): Robert chose the hole 0.2 over the
  catalogue (5.35 mouth, 4.90 straight, which gauged 4.93). Cold, the insert stood 2.5 proud with
  the wide band partly in. That is `insHoleComp` 0.2 and the caps of Dec 1; not yet set hot.
  The cap files from `_2026-12-01a` on also carry the print allowance in the drawing
  (`printHoleComp` 0.15 a side, so 5.20 drawn to print 4.90): slicer hole compensation OFF.
  (From Nov 25 to Dec 1 the taper wrongly ran the full length,
  5.6 at the mouth: half the bite.) Set the insert flush or a hair proud, never below the
  face, so the mating part clamps on the brass and the screw cannot jack the insert out.
- Print orientation is a strength decision: put bending along the strands. No snap fits or sprung
  legs that would bend across the layers; use flat legs, with a printed rail or land to take up
  the gap. (Loose spacer washers did the job on the handle but were fiddly to hold in place.)
- Screws and inserts run along the build direction where the part allows it.
- Supports: say where they are needed and where not, which kind, and ask for interface filament
  on faces that matter (the underside of a hand grip, faces that seat on another part). Tree
  supports are for small overhangs and for reaching in under horizontal holes, and they come away
  cleanly. Under a broad flat area they are slow (five hours in, most of it spent growing the
  forest) and on the one-piece handle they failed and took the print with them. There, use normal
  or tree-hybrid supports with interface filament.
- Better than any support: a part that wants a forest is two parts. Split it so each piece lies
  flat on a face of its own, and join them. (The handle: saddle printed roof down, bail printed
  lying on its side, neither with any support.)
- A bar printed lying down is octagonal, not round. The 45 degree chamfers meet the bed without
  an overhang, and a round bar touches it along a line.
- Joining two prints: a shallow taper, glued (Robert's idea: a taper takes up dimension error
  that a straight socket would need to be right). Draw the taper in plan so the nozzle traces it
  in X and Y and it is not stair-stepped in layers. No shoulder, so nothing can stop it short of
  wedging. Work out how far the seat moves for 0.1 mm of error (0.57 mm at 5 degrees a side) and
  leave that travel free at both ends. Grooves across both faces key the glue. Tried on
  coupons, Nov 29 2026: it locks dry on a hand push. Do not guess which way the print error
  will go. I drew it expecting 0.2 tight on the width and the pair came 0.26 loose by hand,
  0.38 tapped with a hammer, so it seated 3 mm deeper than drawn. Print the coupons, then correct
  one part by the measured amount and leave the other alone. (Done on the tenon: the second
  coupon seated 1.2 mm high of where the correction predicted, inside the travel. Expect the seat
  to repeat to about a millimetre from print to print, and bias it high: a high tenon can be
  filed down, one that goes through cannot be put back.)
- Walls count for more than infill in bending: 6 walls and about 25% infill for load-bearing parts.
- Robert may print with the slicer's X-Y hole compensation on (Bambu Studio: entered per side,
  positive is bigger; from Dec 1 2026, for the insert holes). Ask which way a part will be
  printed before trusting a fit calibrated on a coupon: the setting grows every closed opening
  in a layer, square ones too. The handle's taper sockets were calibrated with it off and must
  be printed with it off (0.15 a side would seat the bail 1.7 mm deeper).
  The amount depends on the filament (his finding, Dec 1): unreinforced PETG needs 0.15 a side
  to bring a 4.9 hole to size; carbon-fibre PETG prints crisp and to size with none. So a hole
  is drawn for "comes out to size" and the print note says which setting goes with which filament.
  Bambu Studio will not combine hole compensation with fuzzy skin (his finding, Dec 1). Then the
  allowance goes into the drawing as its own parameter, per side, named for what it is, and the
  print note says slicer compensation off. Never both: the hole comes out 0.3 too big.
- Fuzzy skin moves the wall in and out by about its thickness setting, and "contour" means every
  outside wall of the layer: slots, tongues and seats that are open at the layer edge get it too.
  Keep it off fitting faces (paint it on the show faces only) or give those fits the extra room.
  A fuzzy tongue can be filed; a fuzzy slot cannot.
- A long flat face printed on the bed does not come off flat. (The foot's 220 mm sole came 0.5
  hollow and the lamp rocked on its middle: 0.7 at the toe, 2 mm at the top of the lamp.) For
  anything that stands on a table, worth asking where exactly it touches. Seen so far: a pad at
  each end with the middle a couple of millimetres clear (Robert's choice on the foot; the gap
  wants support, and the scar is underneath), or separate bumpers or felt. The gap can be cut
  into the part or the pads can be added under it, and they are not the same thing. Claude cut
  it in, to keep the new foot level with the old ones, and that took a quarter of the tail's
  stiffness; Robert: "we can add material rather than cutting away at the foot". Added pads cost
  2 mm of height and nothing else. Which matters more is a question for the part in hand.
- He looks the part over in the slicer before he prints, and how it looks counts. Worth asking
  of any part before export, from what he caught on the foot (Dec 15 2026): Is each face square
  to the right thing? (The lamp leans 5 degrees. The tail end and a step were drawn square to
  the lamp, so on the table they leaned out, and on the bed they overhung.) Does a rib that ends
  near something run into it, or stop short and leave a slit? Is there one edge radius, or
  several by accident? Is there an acute pocket where two things meet that could simply be
  filled? What made it easy in the generator that time: all the bodies first, flush with one
  another; then the corners of the outline; then one radius run round the top edges as a tangent
  chain (a ramp with a round at its foot and at its top keeps the chain going). And a radius
  added in a corner takes room from whatever lives there: the washer beside the rib.

## Bench

- Printer: Bambu X1C, with support-interface filament available. PETG for most parts (plain PETG
  where toughness matters, and anywhere warm); carbon-fibre PLA is on hand.
- He sometimes prints a hole undersize and finishes it with a drill and stop bushing. That is a
  choice per hole (a "fitted" hole in the sense above), not a rule, and never for heat-set inserts.
  The earlier blanket rule here came from one SLS nylon part sent out for a small production run.
- Fasteners he has used here: M3 tapered brass heat-set inserts, M3 and M6 socket head cap screws,
  1/4 in flat washers (a standard M6 washer is only 12 OD). On the light box's
  four bracket M6 screws he uses fender washers about 7/8 in OD (22). When a slot needs a washer
  of a given OD, say the number.
- Reference on hand: `3D print/Self-tapping screws for thermoplastics.pdf`.

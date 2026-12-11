<p align="center">
  <img src="images/icon.png" alt="Farm Dev Helper icon" width="256"/>
</p>

<h1 align="center">FS25 Farm Dev Helper</h1>

A single-player helper mod for Farming Simulator 25 for setting up a farm quickly, for testing or for building
a save. You can cut a field and leave its grass, hay or straw lying in windrows, bale a field with the bales
left where a baler drops them, bring in a stack of full bales, or fill a silage pit, all from one menu.

> **This is a development tool.** It changes your field, puts bales down and fills pits the moment you pick an
> option. Bales can be taken away again, but a cut field can't be put back. Back up your savegame before you
> use it.

## Installation

1. Zip the contents of this folder so that `modDesc.xml` is at the top of the zip, and name it
   `FS25_FarmDevHelper.zip`.
2. Put the zip in your Farming Simulator 25 `mods` folder.
3. Enable **Farm Dev Helper** when you start or load a save.

It works in single-player, or for the host of a game. Multiplayer is not supported.

## The menu

Press **Alt+Y** while you're on foot. You can change the key under **Controls**, where it's called *Farm Dev
Helper menu*. The menu has four pages.

### Cut this field and drop windrows

Stand in a field and pick what to leave on it. The tool cuts the crop the way a harvest would, clears any old
heaps or windrows on the field, then drops the windrows.

| Growing on the field | What you can leave |
|---|---|
| Grass | grass, hay, or nothing (cut only) |
| Wheat, barley, oat (any crop with straw) | straw, or nothing (cut only) |
| Any other crop | nothing (cut only) |
| Nothing | grass, hay or straw, without cutting |

Then pick how to leave it:

- **Spread over the whole field**
- **Rows every 10 ft (3.05 m)**
- **Rows every 10 ft, and a headland row round the outside**
- **Rows every 30 ft (9.14 m)**
- **Rows every 30 ft, and a headland row round the outside**

Rows run the way you're facing. Each row holds what would have been cut either side of it, so the whole field
gives about the same amount of grass or straw whichever spacing you pick.

The headland row follows the field edge half a row spacing in, and the rows across stop where its strip starts.
If a field is too narrow for rows inside the headland, the headland row takes the whole field.

Last, pick **how heavy a crop**, for bigger windrows:

- **Normal:** what the field gives
- **Heavy:** 1.5 times as much in every row
- **Very heavy:** twice as much
- **Huge:** 3 times as much

A heavier crop puts more in every row at the same spacing, more than the field would really give, and the rows
come out wider as well as taller.

### Bale this field

Stand in a field and pick what to bale. A grass field gives **silage bales** (black wrap, already fermented),
**grass bales** (to wrap yourself) or **hay bales**, and a wheat, barley or oat field gives **straw bales**. A
field with nothing growing can be given any of them. Then pick the rows the baler follows (every 10 ft or
30 ft, with or without a headland row) and the bale size. Each size shows how many bales the field will give.

The tool cuts the field, as the windrow page does, and leaves the bales where a baler following the rows would
drop them:

- one bale each time the baler has picked up a bale's worth, carrying on from one row into the next, so the
  number of bales matches what the field yields;
- round bales with their round faces to the sides, square bales lying along the row;
- a bale that would land on a parked vehicle, a pallet, a bale already there, you or over the field edge moves
  a little along its row, or is left out if there's no room;
- at most 400 bales on one field. For small square bales on a big field, pick a bigger bale.

**Take away the last bales brought in** is on this page as well, and takes the field's bales away again. The
cut can't be undone. On a steep slope, round bales can roll away, as they can from a real baler.

### Bring in a stack of bales

Pick what's in the bales (silage, grass, hay or straw), the bale size and how many (1 to 48). The stack goes
down just in front of you, so face some clear ground. Every round and square bale size in the game is offered,
including bales added by other mods.

- Bales come out full.
- Silage bales come wrapped in black, already fermented.
- Square bales lie flat, up to 3 high.
- Round bales lie on their sides, round faces towards you, in a 2-high pyramid. Bigger stacks get more
  pyramids, one behind the other.

**Adding to a stack:** if you're near a stack of the same bales that you brought in earlier in the session,
the menu asks whether to add the new bales to it or start a new stack. Added bales fill the stack's free places
first, including a place a bale was moved off, then go into more pyramids or rows behind it, the same shape.
A stack won't be put down on top of another one you brought in.

**Taking bales away:** if you got it wrong, the bale menu has **Take away the last bales brought in**. It
removes the last lot you brought in, wherever those bales are now, and you can use it again to go further
back (up to 20 lots). This only works for bales brought in since you loaded the save.

### Silage pit (nearest)

Works on the bunker silo nearest the camera. It can fill the pit with covered, fermented silage, fill it to
2.0, 2.3, 2.6 or 3.0 m, empty it, or show the walls it measured and the heap it plans for 30 seconds.

The fill stays inside the walls, has a smooth rolled face where the side walls end, and is rounded off towards
each wall.

Some pits, like the Highlands clamp, have thin walls that a heap shows through. The mod keeps a pit it has
filled clear of those walls, and re-marks them each time the game rebuilds them, so **keep the mod enabled
while you use that pit.** The pits it looks after are kept in `modSettings/FS25_FarmDevHelper.xml`.

## Console commands

Open the console with `~`.

| Command | What it does |
|---|---|
| `fdhMenu` | opens the menu |
| `fdhField` | shows what you can do on the field you're standing in |
| `fdhField grass 30 headland` | cuts the field and drops grass in rows every 30 ft, with a headland row. Use `grass`, `hay`, `straw` or `cut`, then `spread`, `10` or `30`, and optionally `headland` |
| `fdhField grass 30 x2` | the same with a heavier crop: twice as much in every row. Anything from `x0.5` to `x5` |
| `fdhBales silage round 12` | brings in 12 round silage bales. Use `silage`, `grass`, `hay` or `straw`, then `round` or `square`, the count, and optionally a size number (the command lists the sizes). Near a stack of the same bales it adds to it; add `new` for a new stack instead |
| `fdhBales field silage round 30 headland` | bales the field you're standing in. Use `silage`, `grass`, `hay` or `straw`, then `round` or `square`, `10` or `30` for the rows, optionally `headland`, and optionally a size number. The command lists the sizes with how many bales each would give |
| `fdhBales undo` | takes away the last bales brought in |
| `bunkerFill` | fills the nearest pit to just under its walls |
| `bunkerFill 2.6` | fills the nearest pit to 2.6 m, or empties and refills a pit this mod filled |
| `bunkerFill gap 0.3` | keeps the heap 0.3 m off each wall (default 0.4), then refills |
| `bunkerFill edge 0.6` | rounds the heap top down 0.6 m towards each wall (default 1.0), then refills |
| `bunkerFill walls` | only measures the pit and prints what it found |
| `bunkerFill show` | draws the measured walls and the planned heap for 30 s |
| `bunkerFill block` | makes the nearest pit's walls hold heaps back, without filling it |
| `bunkerFill forget` | stops looking after the nearest pit's walls |
| `bunkerFill clear` | empties the nearest pit, and any chaff spilled around it |
| `bunkerFill list` | lists every pit with its distance, state and fill level |

## Credits

Made by ConGan98.

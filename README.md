<p align="center">
  <img src=".github/viduty-header.svg" alt="viDuty" width="100%">
</p>

<p align="center">
  <b>Play GTA VI as a police officer.</b><br>
  Go on duty, stop and question people, write tickets, pull cars over and book suspects at the station.<br>
  Everything happens through the game's own prompts, menus and hint boxes.
</p>

<p align="center">
  <img alt="GTA VI 1.0.2.1" src="https://img.shields.io/badge/GTA%20VI-1.0.2.1-EC3A9F?style=flat-square">
  <img alt="Built for VISE" src="https://img.shields.io/badge/built%20for-VISE-2b3240?style=flat-square">
  <img alt="Luau" src="https://img.shields.io/badge/Luau-scripts-2b3240?style=flat-square">
  <img alt="Status: work in progress" src="https://img.shields.io/badge/status-work%20in%20progress-2b3240?style=flat-square">
  <img alt="License: GPL-3.0" src="https://img.shields.io/badge/license-GPL--3.0-2b3240?style=flat-square">
</p>

---

viDuty is a police mod for GTA VI, written as Luau scripts for
[VISE](https://github.com/letilav0/VISE). It doesn't draw anything over
the game. The Order and Interact prompts, the talk list, the Dispatch box and
the status lines are all the game's own interface.

> [!NOTE]
> viDuty is a work in progress and has no release yet.

## Install

You need GTA VI **1.0.2.1** on PC and **[VISE](https://github.com/letilav0/VISE)**.

1. Build VISE from source from its `main` branch and install it into your
   game folder by following its README. A release build works too, but
   building from source gets you VISE's latest fixes.
2. Copy everything in this repo's `scripts` folder into the `scripts` folder
   VISE loads Luau scripts from, keeping `lib\viduty` as it is:

   ```
   scripts\
   ├── viduty.luau          the one script VISE loads
   └── lib\
       └── viduty\          the parts and modules it loads
           ├── duty.luau
           ├── talk.luau
           ├── …
           └── util.luau
   ```

3. Start the game, load your save and press **F8**.

> [!IMPORTANT]
> The uniform and the patrol car use two natives that aren't in VISE yet:
> `VISE::_LOAD_OUTFIT_COLLECTION`
> ([letilav0/VISE#73](https://github.com/letilav0/VISE/pull/73)) and
> `VISE::_CREATE_VEHICLE`
> ([letilav0/VISE#88](https://github.com/letilav0/VISE/pull/88)). The patrol
> car also needs natives to get buffers 16-byte aligned
> ([letilav0/VISE#86](https://github.com/letilav0/VISE/pull/86)). Until
> they're merged, everything else works, but you go on duty in your own
> clothes and without a patrol car.

To update, close the game and copy the new files over the old ones. VISE
reloads a script only when its own file changes, and most updates only change
files in `lib\viduty`.

Coming from the version with six `police_*.luau` scripts? Delete those and
`lib\viduty_*.luau` first, or the mod runs twice. Its saved values (duty,
career totals) don't carry over.

## Features

### Going on duty

Press **F8** and the police treat you as one of their own. You can't get a
wanted level, and officers near you stay calm.

- **Uniform:** you're dressed in the uniform of the nearest officer of your sex,
  and you keep your own face. With no officer nearby, the uniform from your last
  shift is used.
- **Patrol car:** when you go on duty on foot, a police car is parked on the
  nearest road with its engine running. It's yours, so there's no hotwiring.
- **Shift report:** going off duty gives your own clothes back and shows what
  you did that shift. Your career totals are kept between sessions.

  | In the report | What it counts |
  |---|---|
  | Stops | People you ordered to stop |
  | Tickets | Tickets you gave out |
  | Arrests | People you cuffed |
  | Bookings | Suspects you handed over at a station |
  | Calls | Dispatch calls you answered |

### Stopping and questioning people

Lock on to someone and press **Order**. They stop and put their hands up, and
an **Interact** prompt appears above them that opens the talk list.

| Option | What happens |
|---|---|
| Ask for ID | Their name and date of birth, and a warrant check. About 1 in 6 people are wanted |
| Frisk | What they're carrying. Anything illegal becomes a charge |
| Ask where they're going | Their answer |
| Let them go | They walk off |
| Arrest | They're handcuffed |
| Give a ticket | Jaywalking $50, Littering $75, Disorderly conduct $150 or Trespassing $250 |

### Scanning people with WAiNK

On duty, the phone's WAiNK app scans people as well as cars. Hold D-pad Up to
open WAiNK and aim at someone within 25 m: the WAiNK IT button lights up, as it
does on a car. Hold the scan button (RB / R1). A ring fills while you hold it,
and then a box titled WAiNK comes up:

- Someone with a warrant shows their name, date of birth and the warrant, the
  same ID that Ask for ID gives. The warrant counts toward their charges.
- Anyone else shows only John Doe (men) or Jane Doe (women).
  Ask for ID still gives their real name, the same person every time.

- Aim at the person's body, near the middle of the screen. A car under the
  crosshair is left to the game's own scan.
- The lit button and the filling ring are drawn on VISE's HUD overlay, over
  the game's own. If they're in the wrong place, set `HUD_SIZE` at the top of
  `lib\viduty\waink.luau` to your screen size (for example `"2560x1440"`).
- viDuty can't see the phone's screens, so it follows the buttons: holding
  D-pad Up opens WAiNK and B / Circle closes it. On a keyboard those are the
  Up arrow, Q to scan and Backspace to close.

### Arrests and booking

- **Arrest:** a cuffing animation plays, and the suspect stands still until you move them.
- **Escort:** you hold them by the arm and they walk at your side. **Let go** releases them.
- **Into the car:** get into a car while holding them and they sit in the back.
  A car with no back seat is refused.
- **Booking:** with a suspect in the back, your GPS routes to the nearest of
  three police stations. Stop within 40 m and they're booked: taken out of the
  car and sent to the state prison.
- **Uncuff** takes the cuffs off but keeps them stopped. **Let them go** frees them.

### Dispatch

Every few minutes on duty, Dispatch sends a call: a **wanted person**, a
**shoplifter**, a **disturbance** or someone **drunk in public**.

- The suspect is a real person 35 to 60 m away who matches the description. A
  GPS waypoint marks them and follows them as they move.
- Within 40 m the waypoint goes away, and a line at the bottom right tells you
  where they are, such as *Suspect: 18 m, to your left*.
- Their ID and what they're carrying match the call: the warrant, or the
  stolen goods.
- A ticket, an arrest or letting them go closes the call. A call that comes
  in while you're driving waits until you stop.

### Suspects who resist

Not everyone stops when ordered.

- **Runners:** chase them down and press Order within 8 m to put them on the
  ground. Then you can arrest them there.
- **Fighters:** subdue them, then order them down. They give up once they're hurt.
- Some suspects carry a weapon and will draw it.

### Traffic stops

In a police car, turn on the siren behind another car and it pulls over. Walk
up to the driver's window and press **Interact**.

| Option | What happens |
|---|---|
| Check licence | Valid, expired or suspended. A suspended licence adds a charge |
| Run the plate | Who the car is registered to, and whether it's reported stolen |
| Order out of the car | They get out and put their hands up |
| Give a ticket | Speeding $150, Running a red light $200, Phone at the wheel $100 or Careless driving $250 |
| Let them drive off | The stop ends and they drive away |

A ticket doesn't end the stop. The driver stays in the car until you let them
drive off. Some cars are stolen, and some of those won't stop for your siren
at all, so you have to chase them.

## Controls

The prompts show the buttons for whichever you're using, controller or
keyboard and mouse.

| To | Do this |
|---|---|
| Go on or off duty | Press **F8** (keyboard only for now) |
| Stop someone | Lock on to them and press the button the prompt labels **Order** |
| Talk to someone you stopped | Press **Interact** (Y / Triangle) |
| Move in the talk list | Up and down, accept to choose, back to close it |
| Close a hint box | Accept (A / Cross) |
| Let go of someone you're escorting | Press **Let go** (A / Cross) |
| Pull a car over | Turn on your siren behind it |
| Scan someone's ID | Open WAiNK (hold D-pad Up), aim at them and hold **RB / R1** |

## How it's built

VISE loads one script, `viduty.luau`. It loads seven parts from
`lib\viduty`, one for each part of the job, and gives each its own view of
VISE. Events go over the mod's own bus (`bus.luau`), so the parts hear each
other directly and other scripts can still listen in. Each part's saved
values sit under its name (`duty.on_duty`) in the one save file. If a part
fails to load, the error is logged and the rest still load.

| Part | What it does |
|---|---|
| `duty` | Duty on and off, Order, the hint box, IDs and frisks |
| `interact` | The Interact and Let go prompts above people |
| `talk` | The talk list, the driver's options and tickets |
| `arrest` | Cuffs, escorting, seating suspects in the car and booking |
| `dispatch` | Dispatch calls and the shift report |
| `traffic` | Traffic stops, plus the uniform and patrol car |
| `waink` | Scanning people's IDs with the phone's WAiNK app |

| Module | What it does |
|---|---|
| `bus` | Events between the parts, passed on to other scripts |
| `booking` | Police stations and booking |
| `clips` | Arrest animations |
| `hud` | The status text and the hint box |
| `kit` | The uniform |
| `patrol` | The patrol car |
| `people` | Who a person is: name, age, warrants, what they carry |
| `resist` | Suspects who run or fight |
| `util` | Small shared helpers |

## Known issues

- The duty key is F8 on the keyboard. There's no controller button for it yet.
- If you reload the scripts or restart the game while in uniform, going off
  duty can leave the duty belt and radio on. Change at a wardrobe to fix it.

## Credits

- [VISE](https://github.com/letilav0/VISE) by letilav0, the script extender
  viDuty runs on

## License

Copyright (C) 2026 keiranross. viDuty is free software under the
[GNU General Public License v3.0](LICENSE): you can use, change and share it,
and anything you share that's built on it has to be under the GPL too, with
its source.

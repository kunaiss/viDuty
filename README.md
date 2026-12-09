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
  <img alt="Built for reVISE" src="https://img.shields.io/badge/built%20for-reVISE-2b3240?style=flat-square">
  <img alt="Luau" src="https://img.shields.io/badge/Luau-scripts-2b3240?style=flat-square">
  <img alt="Status: work in progress" src="https://img.shields.io/badge/status-work%20in%20progress-2b3240?style=flat-square">
</p>

---

viDuty is a police mod for GTA VI, written as Luau scripts for
[reVISE](https://github.com/keiranross/reVISE). It doesn't draw anything over
the game. The Order and Interact prompts, the talk list, the Dispatch box and
the status lines are all the game's own interface.

> [!NOTE]
> viDuty is a work in progress and has no release yet.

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

## Requirements

- GTA VI **1.0.2.1** on PC
- **[reVISE](https://github.com/keiranross/reVISE)**, built from its `main`
  branch

viDuty uses reVISE's outfit loading and vehicle creation natives, which VISE
doesn't have yet. On VISE everything else works, but there's no uniform and no
patrol car.

## Install

1. Install reVISE into your game folder by following its README.
2. Copy everything in this repo's `scripts` folder into the `scripts` folder
   reVISE loads Luau scripts from, keeping `lib\viduty` as it is:

   ```
   scripts\
   ├── viduty.luau          the one script reVISE loads
   └── lib\
       └── viduty\          the parts and modules it loads
           ├── duty.luau
           ├── talk.luau
           ├── …
           └── util.luau
   ```

3. Start the game, load your save and press **F8**.

To update, close the game and copy the new files over the old ones. reVISE
reloads a script only when its own file changes, and most updates only change
files in `lib\viduty`.

Coming from the version with six `police_*.luau` scripts? Delete those and
`lib\viduty_*.luau` first, or the mod runs twice. Its saved values (duty,
career totals) don't carry over.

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

## How it's built

reVISE loads one script, `viduty.luau`. It loads six parts from
`lib\viduty`, one for each part of the job, and gives each its own view of
reVISE. Events go over the mod's own bus (`bus.luau`), so the parts hear each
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
- [reVISE](https://github.com/keiranross/reVISE), the fork with the natives
  viDuty needs

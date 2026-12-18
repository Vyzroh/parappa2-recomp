PaRappa the Rapper 2 Recompiled
===============================

You need your own dump of PaRappa the Rapper 2 (USA, SCUS-97167) as an
.iso (or .bin/.cue). No game files are included.

With RecompLauncher
-------------------
Install it from RecompLauncher, run Easy Setup, pick your disc, press Play.

Without RecompLauncher
----------------------
1. Unzip this folder anywhere.
2. Either put your .iso in this folder, or drag the .iso onto
   PaRappa2Runner.exe.
3. The first launch recompiles the game from your disc (a few seconds).
   After that, double-clicking PaRappa2Runner.exe is enough: the disc's
   location is remembered.

Your saves, settings and logs are in the ".local" folder inside this
folder. Keep it when you update.

Needs a GPU with Vulkan 1.3. If the game will not start, update your
graphics driver.

Controls
--------
Gamepad: A/B/X/Y = Cross/Circle/Square/Triangle, LB/RB = L1/R1,
         LT/RT = L2/R2, D-Pad and left stick = D-Pad, Start/Back = Start/Select

Keyboard:
Arrow keys    D-Pad
Z X A S       Cross, Circle, Square, Triangle
Q W           L1, R1
1 2           L2, R2
Enter / Right Shift   Start / Select
F3            show/hide FPS and frame timing in the window title
F9            screenshot
F11/Alt+Enter fullscreen

Settings
--------
.local\config.ini is created on the first launch, with every setting at
its default and a comment on each:

    [Video]   scale (auto or 1-8), fullscreen (true/false)
    [Audio]   muted (true/false), volume (0-100),
              latency_ms (20-250, default 40), offset_ms (-100..200, default 0)
    [General] show_fps (true/false)

A PS_ environment variable of the same setting (PS_SCALE, PS_AUDIO_LATENCY,
PS_AUDIO_OFFSET, PS_FPS ...) wins over the file. Start with
--user-dir=<folder> to keep the .local data somewhere else (for example when
the game is in Program Files and cannot write there).

Problems?
---------
Send .local\Logs\runner.log. It keeps your last 5 launches, with your
PC's details and a frame-rate summary for each one. For per-second timing
details, start the game from Command Prompt in this folder with:

    set PS_STATS=1
    PaRappa2Runner.exe

Tap timing feels off (for example with Bluetooth audio)? Set
offset_ms in config.ini (or PS_AUDIO_OFFSET=<ms> before starting): raise it
if you have to tap early, lower it if late.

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

Keys
----
F3            show/hide FPS and frame timing in the window title
F9            screenshot
F11/Alt+Enter fullscreen

Problems?
---------
Send .local\Logs\runner.log. It keeps your last 5 launches, with your
PC's details and a frame-rate summary for each one. For per-second timing
details, start the game from Command Prompt in this folder with:

    set PS_STATS=1
    PaRappa2Runner.exe

Tap timing feels off (for example with Bluetooth audio)? Set
PS_AUDIO_OFFSET=<ms> before starting: raise it if you have to tap early,
lower it if late.

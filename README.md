# Apollo Jam Recorder

A simple macOS recorder for jamming along with a backing track. It records the synth and computer audio as two stereo WAVs on the same timeline. Requires macOS 14.2 or later.

1. Download and unzip the [recorder and shortcut](https://github.com/theaccessvirus/apollo-jam-recorder/releases/latest). Move **Jam Recorder.app** to Applications, open it once, then double-click **Record Apollo Jam.shortcut** to add the launcher.
2. Choose your synth inputs (Apollo x8 defaults to **LINE 7/8**) and the output ports playing your backing track. Allow microphone and system audio access when prompted.
3. Press **Space** to record or stop. **Play Last Take** auditions both tracks. **Show Takes** opens the folder containing `Input.wav` and `System Guide.wav`.

**Save Folder** sets the parent for timestamped takes. Both WAVs follow the interface sample rate. Choose hardware bit depth or 32-bit float. Input monitoring starts muted, and the app remembers your settings.

To build from source on a Mac with Xcode installed, run `./build.command`. The app is written to `Distribution/`. For a notarized distribution build, set `JAM_SIGN_IDENTITY` and `JAM_NOTARY_PROFILE` before running the same command.

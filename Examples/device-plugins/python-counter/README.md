# Python Counter

A small SlashVibe plugin in Python, to run and to copy. It shows a counter on the
device screen: a title, the count, three step sizes and two key hints. It uses
only the Python standard library.

| Control | What it does |
|---|---|
| `KEY1` | Adds the selected step to the count |
| `KEY2` | Subtracts the selected step |
| Joystick up, down | Selects the step: 1, 5 or 10. The selection stops at both ends |
| `KEY3`, joystick left, right | Nothing |
| `KEY4` | Belongs to the app: it switches what the device shows |

A key counts when you release it. The count is not saved: it starts at 0 each
time the plugin starts.

## Files

| File | Contents |
|---|---|
| `manifest.json` | The plugin's id, name, entry file and the Python version it needs |
| `main.py` | The counter and the screen drawn from it |
| `pluginlink.py` | The connection to the app (PluginLink) |

## Run it

1. Check for Python 3.9 or later:

   ```sh
   python3 --version
   ```

   If it is missing or older, install it with `brew install python`. The system
   Python comes with the Command Line Tools (`xcode-select --install`).
2. In the app, open **Manage plugins**, click **Import Plugin** and choose the
   `python-counter` folder itself.

## After the import

The app copies the folder and starts the plugin at once. The plugin's status
becomes **Running**. If it says **Can't start**, install or upgrade Python, then
click **Restart Plugin**.

To see the screen:

- On the device, press `KEY4` until Python Counter is selected. Turn the device
  90 degrees clockwise to see the picture upright.
- Or select the plugin on **Manage plugins**: its detail page shows a preview.
  The keys and the joystick do nothing in a preview.
- Without a device, use the
  [simulated device](../../../README.md#simulated-device). It does take the keys.

What the plugin prints is on its **Output** tab.

The app runs its own copy of the folder. After you change a file, import the
folder again and confirm that you want to replace the plugin. **Restart Plugin**
alone does not pick up changes in your folder.

## Make it your own

1. Copy this folder.
2. In `manifest.json`, set a new `id` (a reverse domain name that no other
   plugin uses) and a new `displayName`.
3. Edit `Counter` in `main.py`: `press` receives the keys, `view` returns the
   screen. [display.md](../../../sdk/docs/display.md) lists the components.
4. Keep `pluginlink.py` as it is.

`press` and `view` must return within a moment, because the same thread answers
the app's heartbeat. The app kills and restarts a plugin that leaves a heartbeat
unanswered for 5 seconds. Slow work belongs on another thread or process.

`pluginlink.py` covers the screen, the keys and the joystick. For the
microphone, the speaker and a page, see
[protocol.md](../../../sdk/docs/protocol.md). For settings and saved data, see
[process.md](../../../sdk/docs/process.md#3-files), section 3 "Files".

## Tests

Run these from the repository root.

The [offline tests](../tests/test_python_counter.py) need neither the app nor a
device:

```sh
python3 -m unittest discover -s Examples/device-plugins/tests -v
```

To show that the plugin works on Python 3.9, run them with the oldest Python you
support. For the system Python of macOS:

```sh
/usr/bin/python3 -m unittest discover -s Examples/device-plugins/tests -v
```

To run the plugin against the app's real connection server and process host,
with Xcode and Node.js installed
([sdk/AGENTS.md](../../../sdk/AGENTS.md), section "Verify"):

```sh
TEST_RUNNER_SLASHVIBE_PLUGIN_SMOKE="$PWD/Examples/device-plugins/python-counter" \
  ./Scripts/testing/run_single_test.sh --keep-artifacts SlashVibeLogicTests/PluginSDKConformanceTests
```

The last line, `diagnostics retained:`, names a folder. Trust a pass only if
`single.log` in that folder shows
`pluginLink.session ready plugin=slashvibe.example.python-counter`.

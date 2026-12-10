# host-minimal

A minimal host for SlashVibe Screen, without the SlashVibe app. It sends the CTL1 hello, binds a device session, shows one task card (or one JPEG), then prints key and joystick input. Read the [host integration guide](../../docs/integration/host-integration-guide.md) first.

| File | Contents |
| --- | --- |
| `slashvibe_host.py` | Codec only: HDLC framing, CTL1 requests, session binding, a full task snapshot, input decoding and the JPEG header. No dependencies. |
| `host_minimal.py` | Command-line program that talks to the device. |
| `test_slashvibe_host.py` | Checks the codec against the shared vectors in `Tests/Fixtures/DeviceProtocols/`. |

## Run

Quit the SlashVibe app first: only one program can own the device's serial port.

```sh
python3 -m pip install -r requirements.txt
python3 host_minimal.py                      # show a task card, then print input
python3 host_minimal.py --title "Build passed"
python3 host_minimal.py --jpeg frame.jpg     # streaming mode; needs libusb for pyusb
```

The JPEG must be a Baseline JPEG of the 800 × 480 picture rotated 90° counter-clockwise to 480 × 800. On exit the example switches the device back to `agent_monitor`.

## Test without a device

```sh
python3 -m unittest -v
```

## Status

Tested on SlashVibe Screen V6 (firmware 0.3.193) with macOS: hello, session binding, a task card (committed by the device), the input baseline, and a streaming JPEG (checked with a device screenshot). Live key presses have not been checked on hardware yet. The codec also matches the shared protocol vectors.

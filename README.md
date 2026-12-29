# TV Remote

An Apple TV remote for the Mac that opens from Control Center or the menu bar, like the one on iPhone.

<img src="docs/remote.png" width="264" alt="The remote: touchpad, what's playing, Back, TV, play/pause, mute and volume">

## Install

Requires macOS 26+, Xcode 26+ and [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
make install      # builds "TV Remote.app", moves it to ~/Applications, launches it
```

The build signs with the first Developer ID or Apple Development certificate in your keychain. Set `SIGN_IDENTITY` to pick another.

1. Allow local network access when macOS asks.
2. Click **Pair** and type the code the Apple TV shows. The pairing is stored in your login Keychain.
3. Open Control Center, click **Edit Controls**, search for **TV Remote** and add it. There's also an **Apple TV Play/Pause** control that doesn't open anything.

## Using it

| | Trackpad or mouse | Keyboard |
|---|---|---|
| Swipe | Drag, or two-finger scroll | |
| Move one step | Click near an edge, or a wheel notch | Arrow keys |
| Select | Click (hold for a long press) | Return |
| Back | ‹ | Esc or Delete |
| Home (TV button) | Hold for the TV's Control Center | H |
| Play/pause | | Space |
| Volume, mute | | + and −, M |
| Siri | Hold the microphone button while you talk | Hold S |
| Close the remote | Click elsewhere (except during setup), or the menu bar icon | ⌘W |

- What's playing appears under the touchpad: title, show or artist, artwork and position, as far as the app on the TV provides them.
- Siri answers on the TV. The first time, macOS asks whether TV Remote may use the microphone. Hold the button, and talk once the remote says “Listening…”. It listens only until you let go, and what you say goes to the TV, which handles it like anything said into its own remote.
- When a text field is focused on the TV, a field appears in the remote and what you type goes straight to the TV. Passwords are hidden as you type.
- The grid button lists the TV's apps. The power button sleeps and wakes it.
- On a Mac with a touch screen, a finger works like the trackpad: swipe, tap or hold on the touchpad, and hold the microphone button for Siri.
- **⋯** (or right-clicking the menu bar icon) has Keep Open, Open at Login and Forget.

## Limitations

- **If the TV refuses AirPlay**, for example because access is restricted in its settings, only the title and play state show. The Companion protocol has little else.
- **Mute may need a recent tvOS.** It uses the button number in Apple's current software, which older versions may take for Page Up.
- **The remote can't tell whether the sound is muted**, and with HDMI-CEC the TV set or receiver decides what Mute does. On some, only volume up or down brings the sound back. An Apple TV that controls the volume by infrared can't change it for this app, because only its own remote sends infrared.
- **Touch screens are untested.** The code follows Apple's documentation, but nobody has tried it with a real finger yet.
- Apple doesn't document the protocol, so a tvOS update could break it.

## How it works

`Sources/CompanionKit` is a dependency-free Swift implementation of Apple's Companion protocol: OPACK serialization, HomeKit-style pairing (SRP, Ed25519, X25519) and ChaCha20-Poly1305 framing. What's playing comes from MediaRemote messages inside a remote-control-only AirPlay session with the same TV, which accepts the same pairing. Artwork comes from the TV too, so the app never contacts the internet. Speech for Siri goes over the Companion connection as Opus packets; that part was worked out from Apple's own frameworks. The protocol details come from the reverse-engineering work in [pyatv](https://github.com/postlund/pyatv).

```sh
make test       # unit tests, plus pairing and control against a fake Apple TV on loopback
make ui-tour    # drives the real app through every screen against the fake one
make fake       # just the fake Apple TV
make probe      # checks that your real Apple TVs answer; shows nothing on them
make run        # builds and opens a development copy
```

Everything except `make install` builds "TV Remote Dev", which has its own bundle ID, settings and pairings, so it never gets mixed up with the installed app.

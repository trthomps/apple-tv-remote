# TV Remote

[![CI](https://github.com/trthomps/apple-tv-remote/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/trthomps/apple-tv-remote/actions/workflows/ci.yml)
[![Latest version](https://img.shields.io/github/v/release/trthomps/apple-tv-remote?label=version)](https://github.com/trthomps/apple-tv-remote/releases/latest)

The missing Apple TV remote for the Mac. It opens from Control Center or the menu bar, just like on iPhone.

This is an unofficial project and isn't affiliated with or endorsed by Apple.

<p>
<img src="docs/remote.png" width="200" alt="The remote: touchpad, what's playing, Back, TV, play/pause, mute, volume, skip and Siri buttons">
<img src="docs/siri.png" width="200" alt="Talking to Siri: the touchpad shows a waveform and says Listening">
<img src="docs/typing.png" width="200" alt="Typing on the TV: a text field under the touchpad">
<img src="docs/pairing.png" width="200" alt="Pairing: a field for the code that's on the TV">
</p>

## Features

- **Opens from Control Center or the menu bar.** There's also a separate play/pause control that works without opening the remote.
- **Stays out of the way.** The remote floats above your other windows, and you can use the keyboard without leaving the app you're in.
- **Full touchpad and keyboard control.** Swipe, click or use the arrow keys. Press and hold works too.
- **Siri** through your Mac's microphone.
- **Typing on the TV** with your Mac's keyboard, passwords included.
- **What's playing**, with artwork and progress, and buttons to skip 10 seconds back or forward. It can also appear in your Mac's own Now Playing controls.
- **Apps and power.** Open any app on the TV, put it to sleep or wake it up.
- **Several Apple TVs.** Switch between them at the top of the remote. It remembers your choice.
- **Quick to reopen.** It stays connected for two minutes after you close it, and reconnects if the connection drops.
- **Accessibility and touch.** Controls are labeled for VoiceOver and sized for touch screens, but neither has been tested in everyday use yet.
- **Updates itself** if you let it, and shows the release notes first.
- **Private.** There's no account, pairings stay in your Keychain, and the app only goes online to check GitHub for updates.

## Install

Runs on macOS 26 or later. [Download the latest DMG](https://github.com/trthomps/apple-tv-remote/releases/latest), open it and drag TV Remote to Applications.

To build it yourself you need Xcode 26+ and [xcodegen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
make install      # builds "TV Remote.app", moves it to ~/Applications, launches it
```

The build signs with the first Developer ID or Apple Development certificate in your keychain. Set `SIGN_IDENTITY` to pick another.

1. Allow local network access when macOS asks.
2. Click **Pair** and type the code the Apple TV shows. The pairing is stored in your login Keychain.
3. Open Control Center, click **Edit Controls**, search for **TV Remote** and add it. There's also an **Apple TV Play/Pause** control if you just want a button.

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

- What's playing appears under the touchpad: title, show or artist, artwork and position, depending on what the app on the TV provides.
- **Show in Now Playing**, in the **⋯** menu, shows what's on the TV in your Mac's Now Playing controls, such as the one in Control Center. You can control the TV from there or with your Mac's media keys. It goes away when playback stops, or after 10 minutes on pause. While this is on, the app stays connected to the TV even when the remote is closed.
- Siri answers on the TV. The first time, macOS asks for permission to use the microphone. Hold the button and start talking when the remote says “Listening…”. It stops listening when you let go. Your voice goes to the TV, which handles it as if you'd used its own remote.
- When a text field is focused on the TV, a field appears in the remote and what you type goes straight to the TV. Passwords are hidden as you type.
- The menu with the TV's name switches between Apple TVs. You only need to pair each one once.
- The grid button lists the TV's apps. The power button puts the TV to sleep or wakes it up.
- The buttons next to the microphone skip 10 seconds back and forward, in apps that support it.
- On a Mac with a touch screen, a finger works like the trackpad: swipe, tap or hold on the touchpad, and hold the microphone button for Siri.
- **⋯** (or right-clicking the menu bar icon) has Keep Open, Show in Now Playing, Open at Login, Forget and Check for Updates.
- TV Remote asks before it starts checking GitHub for updates once a day. You'll see the release notes before you install one, and you can choose to install future updates automatically. If an update is found in the background, an orange dot appears on **⋯**.

## Limitations

- **Limited testing.** So far it's only been tested with an Apple TV 4K (3rd generation) on tvOS 27.2.1 and a Mac on macOS 27. Other setups may work, but they haven't been tested yet.
- **If the TV refuses AirPlay**, for example because access is restricted in its settings, you'll only see the title and whether it's playing.
- **Mute may need a recent tvOS.** Older versions may treat the button as Page Up instead.
- **The remote can't tell whether the sound is muted.** With HDMI-CEC, your TV or receiver decides what Mute does, and on some you have to press volume up or down to get the sound back. If your Apple TV remote controls the volume over infrared, the volume and mute buttons in this app won't work.
- **Touch screens are untested.** Touch support follows Apple's documentation, but it hasn't been tested on a real touch screen yet.
- **Now Playing is shared with your other apps.** If you're also playing music on your Mac, macOS decides which one the media keys control. The volume slider and volume keys always control your Mac, not the TV.
- **The sound stays on the TV.** You can't listen through your Mac or headphones connected to it.
- **It only controls the Apple TV.** Turning the television itself on and off relies on HDMI-CEC.
- **Only on your local network.** Your Mac and Apple TV need to be able to reach each other on it.
- **Updates could break it.** Apple doesn't document the protocol, so a tvOS update could stop the app from working.

## Security

Pairing gives this Mac control of your Apple TV until you choose Forget. The keys are stored only in your login Keychain. The pairing code, including the SRP key exchange, was written for this project and hasn't had a security audit. Its big-number arithmetic isn't constant-time.

The [security policy](SECURITY.md) says how to report a problem and how to check a download.

## How it works

`Sources/CompanionKit` is a dependency-free Swift implementation of Apple's Companion protocol: OPACK serialization, HomeKit-style pairing (SRP, Ed25519, X25519) and ChaCha20-Poly1305 framing. What's playing comes from MediaRemote messages inside a remote-control-only AirPlay session with the same TV, which accepts the same pairing. Artwork comes from the TV too. Speech for Siri goes over the Companion connection as Opus packets, which was worked out from Apple's own frameworks. Most of the other protocol details come from the reverse-engineering work in [pyatv](https://github.com/postlund/pyatv).

Updates use [Sparkle](https://sparkle-project.org). Each one has to be signed with a key that only the maintainer has. Development builds don't update themselves.

```sh
make test       # unit tests, plus pairing and control against a fake Apple TV on loopback
make ui-tour    # drives the real app through every screen against the fake one
make update-tour # updates a development copy from a feed on this Mac
make fake       # just the fake Apple TV
make probe      # checks that your real Apple TVs answer; shows nothing on them
make run        # builds and opens a development copy
make dmg        # a disk image with the notarized app; needs a Developer ID certificate
make release    # publishes a new version; for the maintainer
```

Everything except `make install`, `make dmg` and `make release` builds "TV Remote Dev", which has its own bundle ID, settings and pairings, so it never gets mixed up with the installed app.

## Reporting issues

[Open an issue](https://github.com/trthomps/apple-tv-remote/issues) for bugs and ideas, but check the existing ones first. For a bug, please include:

- what you did, what you expected and what happened instead
- the version of TV Remote, from **Get Info** in Finder
- your Apple TV model, and your tvOS and macOS versions
- whether the iPhone's remote or the TV's own remote can do the same thing

If the app can't find or connect to your Apple TV, please include the output of this command too. It won't show anything on the TV. Change the path if you installed the app somewhere else:

```sh
"/Applications/TV Remote.app/Contents/MacOS/TVRemote" --probe
```

Issues are public, so remove your device names and anything else you don't want to share. Report security problems privately, as the [security policy](SECURITY.md) describes.

## Contributing

Pull requests are welcome. This is a spare-time project, so replies may take a while. For anything bigger than a small fix, please open an issue first so we can talk it through before you put time into it.

1. Fork the repository and make a branch. You need Xcode 26+ and [xcodegen](https://github.com/yonaskolb/XcodeGen), but no Apple TV and no Apple developer account: `make fake` runs a pretend Apple TV.
2. Stick to one change per pull request, and add a test if it touches `Sources/CompanionKit`. If it adds or changes a control, add it to the tour in `App/DebugTour.swift`.
3. Run `make test` and `make ui-tour`. The tour opens the remote and clicks through it for about a minute; don't touch the mouse or keyboard while it's running.
4. In the pull request, say what you changed and why, and whether you tried it with a real Apple TV.

GitHub runs the same tests and `make update-tour` on every pull request. If it's your first contribution, a maintainer has to approve the run first. If the app's tests fail, you can download the screenshots and logs from the run.

By contributing you agree that your change is released under the [MIT license](LICENSE).

## License

[MIT](LICENSE). The app includes Sparkle, which has [its own license](https://github.com/sparkle-project/Sparkle/blob/2.x/LICENSE). Apple TV, tvOS, Siri and Mac are trademarks of Apple Inc.

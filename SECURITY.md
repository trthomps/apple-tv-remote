# Security policy

## Reporting a problem

Please don't describe security problems in a public issue. Use [Report a vulnerability](https://github.com/trthomps/apple-tv-remote/security/advisories/new) instead, which only the maintainer can read.

Please include:

- what someone could do with the problem, and what they need for it, such as being on the same network
- how to reproduce it; steps against the pretend Apple TV (`make fake`) are ideal
- the version of TV Remote, and your macOS and tvOS versions

Leave out pairing keys and codes, and use your own devices for testing.

This is a spare-time project without a bug bounty, so an answer may take a while. Once there's a fix, it goes out as a new release with a public advisory, which credits you if you like. Please keep the details private until then.

## Supported versions

Only the [latest release](https://github.com/trthomps/apple-tv-remote/releases/latest) gets fixes. Version 0.2.0 and later can update themselves.

## What counts

For example:

- controlling someone's Apple TV without having paired with it, or getting at the pairing keys
- a device on the network that makes the app crash, run code or reveal something
- the microphone listening when the Siri button isn't held
- an update being installed that the maintainer didn't sign
- a pull request getting more access than it should in this repository's CI

Already known, so there's no need to report them:

- The pairing code hasn't had a security audit, and its big-number arithmetic isn't constant-time. An attack that makes practical use of this is still welcome.
- Other software that runs as you on your Mac, and that you've allowed to read the pairing from your Keychain, can control the TV.

Report problems in tvOS or macOS to [Apple](https://security.apple.com), and problems in the update library to [Sparkle](https://github.com/sparkle-project/Sparkle/security).

## Checking a download

Releases are signed with the Developer ID of Travis Thompson (team `JUGVW498ZM`) and notarized by Apple. To check a copy:

```sh
codesign --verify --deep --strict -R='anchor apple generic and certificate leaf[subject.OU] = "JUGVW498ZM"' "/Applications/TV Remote.app" && echo OK
```

# Agent Lock

Keeps your Mac awake while Claude Code, Codex, a build or any long terminal job runs. Step away behind a privacy screen and come back to finished work.

![The Agent Lock window](docs/window.png)

## What it does

- Keeps the Mac awake for 30 minutes to 8 hours, or until you stop it.
- Shows whether Claude Code or Codex is running, and for how long.
- Gives you three screen modes:
  - **Stay Visible**: your screen behaves as usual.
  - **Agent Lock**: a full-screen privacy screen you close with Touch ID or your password.
  - **Apple Lock**: turns the display off so macOS can lock itself.

![The privacy screen](docs/privacy-screen.png)

It needs no account, no Accessibility permission and no network access.

## Install

There is no notarized download yet, so build it from source. You need macOS 13 or later and Apple's Command Line Tools (`xcode-select --install`).

```sh
git clone https://github.com/sumitsawant/agent-lock.git
cd agent-lock
./build.sh
open build
```

Drag **Agent Lock** from the `build` folder into Applications.

Tested on macOS 15 with Apple Silicon. Older versions and Intel Macs should build but are untested.

## Know the limits

- **Agent Lock is a privacy screen, not a security lock.** It hides what is on your screen. It does not try to block macOS shortcuts such as app switching, Spotlight or Force Quit. When security matters, use Apple Lock and set **System Settings > Lock Screen > Require password after screen saver begins or display is turned off** to **Immediately**.
- **Closing the lid can still put the Mac to sleep.** So can a low battery or overheating. For closed-lid use, follow Apple's external display setup.
- **"Busy" is only a CPU hint.** The app reads the local process list with `ps`, keeps the tool's name, running time and CPU use, and sends nothing anywhere.

If the privacy screen ever fails to unlock and your Mac asks for a password immediately, press Control+Command+Q and log in. That closes it.

## Development

The app is one file, `Sources/main.swift`. `./build.sh` writes the app and a disk image to `build/`. Run the built-in checks with:

```sh
"build/Agent Lock.app/Contents/MacOS/AgentAwake" --self-test
```

## License

[MIT](LICENSE). Not affiliated with Anthropic, OpenAI or Apple.

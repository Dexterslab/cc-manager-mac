<img src="icon/icon.png" width="96" align="right" alt="App icon">

# CC Manager for Mac

A small always-on-top widget for macOS that shows the usage of your Claude Code accounts side by side: one card per profile with the weekly limit, the per-model limit, when they reset, and any free limit resets you still have.

![The widget with sample data](docs/widget.png)

Minimized, it shrinks to a pill with the highest figure of each profile:

![Minimized](docs/minimized.png)

It is a Mac counterpart to the multi-account usage bars that exist for Windows, such as Claude Code Usage Monitor by Code Zeno, which inspired the card layout. It is an independent project: it shares no code with that app and is not affiliated with it.

This is an unofficial tool. It is not made or supported by Anthropic.

## What it shows

Per profile:

- the profile name and the email it is signed in with
- `7d`: how much of the weekly limit is used
- one line per model-specific weekly limit (for example `Fable`), with the reset time
- `5h`: the session limit, when the account has one
- free limit resets, merged by kind and expiry, for example `Fable x3 until Mar 9, 2027`. The date turns amber under 7 days and red under 48 hours.

The card with the orange border is the signed-in profile that was used most recently. A figure turns red at 90%.

## Requirements

- macOS 14 or later
- the Xcode command line tools (`xcode-select --install`), for `swiftc`
- Claude Code, signed in with a Claude subscription

## Build and run

    ./build.sh
    open build/CCManager.app

`build.sh` takes an optional output folder, so `./build.sh /Applications` installs it. The app shows no Dock icon while it runs, but you can keep it in the Dock: drag `CCManager.app` there. Clicking it starts the widget, or brings it forward and expands it when it is already running.

The app icon is drawn by `icon/make-icon.swift`; `icon/build-icon.sh` regenerates `icon/AppIcon.icns` from it.

- Drag the widget by pressing anywhere on it. It remembers its place.
- `–` minimizes it to the pill, the chevron expands it again.
- `×`, under the minimize button, closes the widget. Open the app again to bring it back.
- Right-click for `Minimize / expand`, `Refresh now` and `Quit CC Manager`.

It refreshes every 5 minutes and when the Mac wakes.

## Profiles

A profile is one Claude Code config directory (`CLAUDE_CONFIG_DIR`), each with its own login. With no settings file the widget shows the default profile (`~/.claude`) and every `~/.claude-<name>` folder that holds a login identity.

To choose the cards, their names and their order, create `~/Library/Application Support/CCManager/profiles.json`:

    [
      {"id": "work",     "configDir": "~/.claude"},
      {"id": "personal", "configDir": "~/.claude-personal", "command": "ccp"}
    ]

`command` is optional: the shell command you use to open that profile. It is only used in the hint on a signed-out card.

## How it gets the numbers, and what it does not do

For each profile the widget:

1. reads the saved Claude Code login from the macOS Keychain by running `/usr/bin/security find-generic-password`, the same way Claude Code reads it;
2. sends one `GET` to `https://api.anthropic.com/api/oauth/usage` with that login.

Things to know before you use it:

- The endpoint is not documented and can change or stop working at any time.
- The server only returns limit resets to the Claude Code client, so the request sends a `claude-cli/<version>` User-Agent, with the version read from your installed `claude`.
- The widget never refreshes a login, never writes to the Keychain, never spends a reset, and never logs or stores a token. The only file it writes is `~/Library/Application Support/CCManager/cache.json`, which holds the last usage figures.
- Because it does not refresh logins, a profile you have not used for some hours shows its last figures with an `as of` time until you open that profile in Claude Code once.

## Trying it without a login

    build/CCManager.app/Contents/MacOS/CCManager --demo --snapshot sample.png
    build/CCManager.app/Contents/MacOS/CCManager --once

`--demo` uses made-up data, `--snapshot` renders the cards to a picture, `--once` prints them as text, and `--collapsed` selects the minimized form.

## Licence

MIT, see [LICENSE](LICENSE).

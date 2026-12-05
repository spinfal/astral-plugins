# spin's astral plugins

Plugins for [astral](https://github.com/astral-app/astral), the client mod for Discord's iOS and Android app. Every plugin here is signed, so it installs without Developer mode.

## Install

On the phone with astral, open **https://spinfal.github.io/astral-plugins/** and tap **Add to astral**. astral asks you to trust the repository and shows its key fingerprint. The plugins then appear in astral's marketplace.

The repository link, if you'd rather open it directly:

```
astral://repo/add?url=https%3A%2F%2Fspinfal.github.io%2Fastral-plugins%2Findex.toml&key=L36V0k%2F%2FC0CEhSW0C8A5BfTsmz2ZwOu6l5sbiI2q9dk%3D&name=spin%27s%20plugins
```

Signing key: `L36V0k//C0CEhSW0C8A5BfTsmz2ZwOu6l5sbiI2q9dk=` (also in `repo-signing.pub`).

## Plugins

### Relationship Notifier

Tells you when a friend removes you, a friend request is cancelled or declined, or you're removed from a server or group DM. Friends and servers are also compared each time Discord opens, so changes from while you were away show up too. Your own unfriends, leaves and blocks stay quiet. A history of everything it noticed is on its settings page.

Based on Vencord's RelationshipNotifier by nick.

### Quote Card

Long-press a message and tap **Make Quote Card** to turn it into an image, preview it, pick a style and post it to the channel.

The default **Classic** style is made by the free [Voids "Make it a Quote" API](https://github.com/OpenMiQ/makeitaquote-voids) with the author's real profile picture. That sends the quote text, the author's names and their profile picture link to `api.voids.top`, which keeps the finished image at an unlisted `cdn.voids.top` link. Turn off **Real profile pictures on Classic cards** to draw every card on your phone instead. The other styles (Dark, Light, Blurple, Sunset) are always drawn on the phone.

## Development

Each plugin lives in `plugins/<name>/` with its manifest, Pluto source, translations and mocked tests. Test and lint with [astral-dev](https://github.com/astral-app/astral#writing-plugins):

```
astral-dev test plugins/relationship-notifier plugins/quote-card
astral-dev lint plugins/relationship-notifier plugins/quote-card
```

Releasing: bump `version` in the plugin's `manifest.toml` and in `index.toml`, then sign from the repository root with the private key, which never goes in this repository:

```
astral-dev sign --key <path to repo-signing.pem> .
```

`tools/astral_push.py` pushes a plugin to an iPhone with Developer mode on, over USB, from Windows (see the file's header for usage).

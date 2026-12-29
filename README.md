## What and Why

This project is my continuous stab at making my own notes app to do exactly what I need. I love Samsung Notes, especially how smooth it was for baseline writing. However, doing all this on a tiny screen, even an Ultra isn't ideal + proprietary + can't view elsewhere (couldn't even log in on Web to sync with Cloud), so I wanted to make my own, and this was the end result.

I also got much more comfortable with Obsidian, and wanted to integrate the modular bits that I loved there, here. 

So now I'm aiming for it to be an All-in-one that can handle native drawing as though it were a drawing tablet with super smooth drawing .

It is built around the S Pen on the Galaxy S23 Ultra, but it uses only Android's standard stylus APIs, so it is meant to work on any Android phone with an active stylus.

---

## Download

Get both files from the [latest release](https://github.com/SidhanthM/Syncr/releases/latest). Use the same version on the Mac and the phone, or they will not connect.

### Mac

Needs an Apple Silicon Mac on macOS 14 or later.

1. Download `Syncr-<version>-mac-arm64.dmg`, open it and drag Syncr into Applications.
2. Open Syncr. macOS blocks it the first time because it is not notarized by Apple.
3. Go to System Settings → Privacy & Security, scroll down and choose **Open Anyway**.

The AI companion is optional. It needs [Node.js](https://nodejs.org) or the Claude Code CLI installed.

### Android

Needs Android 8 or later on a 64-bit ARM phone. Tested on the Galaxy S23 Ultra only.

1. On the phone, download `Syncr-<version>-android-arm64.apk` and open it.
2. When asked, allow your browser or file app to install unknown apps.
3. On Samsung phones, if Auto Blocker stops the install, turn it off under Settings → Security and privacy, then turn it back on afterwards.

The link between phone and Mac is not encrypted yet, so use it only on a network you trust.

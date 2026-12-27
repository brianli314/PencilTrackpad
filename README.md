# Pencil Trackpad

Use an iPad and Apple Pencil as a trackpad or drawing tablet for your Mac, over the USB cable only.

- **iPad app** (`PencilTrackpad/`): reads the Pencil and your fingers.
- **Mac app** (`PencilTrackpadMac/`): sits in the menu bar and moves the cursor.

## Note: 
This app is not on the web store since I do not own an Apple developer account. The iPad app can only be built from Xcode running on a mac, and a free AppleID will only sign the app for 7 days before it must be refreshed. Any help with this would be much appreciated.


## Requirements

- A Mac on macOS 26.6 or later, with Xcode 27
- An iPad on iPadOS 17 or later
- A USB cable

## Set up

Update both apps together, since they share a message format.

1. Open `PencilTrackpad.xcodeproj`. In each target's **Signing & Capabilities**, pick your own team.
2. Run the **PencilTrackpadMac** scheme on your Mac. When macOS asks, allow it in System Settings > Privacy & Security > Accessibility.
3. Plug in the iPad and run the **PencilTrackpad** scheme on it. The first time, you may need to turn on Developer Mode and trust your developer certificate on the iPad.
4. With the app open on the iPad, click the pencil in the Mac's menu bar, then **Connect**, then **Pair**.

With a free Apple ID, the iPad app stops opening after 7 days. Run it from Xcode again to renew it.

## Use it

| Input | Action |
|---|---|
| Pencil or one finger, slide | Move the cursor |
| Tap | Click |
| Pencil, press harder (drag mode) | Drag |
| Pencil hover (supported iPads) | Move the cursor; touch to click or drag |
| Two fingers, slide | Scroll |
| Two-finger tap | Right-click |
| Pencil squeeze / double-tap | Right-click / drag lock (change these in Settings) |

**Settings** on the iPad has pointer speed, scrolling, Pencil gestures and **Drawpad**, which maps the iPad to the Mac's main display like a drawing tablet.

## Security

- **USB only:** the iPad app listens on its own loopback address (port 2345), which the Mac reaches through macOS's USB service. Nothing on your network can connect.
- **Pairing:** a new iPad needs your approval on the Mac. After that, every connection must prove it has the pairing key.
- **Forgetting:** "Forget pairing" on either device clears both and unpairs every iPad. If they aren't connected, the other side is cleared the next time they connect or pair.
- **Lockout:** 5 failed proofs within a minute block new connections for 5 minutes.
- **Pointer only:** the Mac accepts moves, clicks, drags and scrolling, never typing.

Known limits: the iPad doesn't check that the Mac is genuine, all paired iPads share one key, and the Mac keeps that key unencrypted in its preferences.

## Uninstall

- **iPad:** delete the app. Its key and settings go with it.
- **Mac:** click the pencil in the menu bar, then **More > Uninstall…**. It also clears a connected iPad's pairing. Dragging the app to the Trash instead leaves its preferences behind.

macOS keeps its own records, so check these in System Settings afterward and remove the app if it's still listed: **Privacy & Security > Accessibility** and **General > Login Items & Extensions**. Then empty the Trash. To look for leftover files, wait 10 seconds and run this (it only lists them):

```
find ~/Library -iname '*PencilTrackpadMac*' -not -path '*/Developer/*' 2>/dev/null
```

## Tests

```
swift test
```

This covers the pairing checks, the hover smoothing and which files Uninstall removes. The apps themselves are built from the Xcode project.

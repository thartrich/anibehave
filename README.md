# AniBehave

macOS window animation, the way NSWindow was meant to behave, on every app.

![AniBehave demo](demo.svg)

## Why

macOS 26 introduced a new scale and fade animation for opening and closing windows.
Unfortunately, each app decides for itself whether to use it, and even Apple's own apps
don't agree. Mail always animates. Safari never does. Most others fall somewhere in between.

AniBehave is a tiny menu bar app that gives every app's windows the same Mail-style
scale and fade when a window opens, and when you press ⌘W or ⌘Q.
It doesn't change other apps. It draws a short, click-through picture of the window on top.

## Install

1. Download the latest `AniBehave-<version>.dmg` from this repo's
   [Releases](https://github.com/thartrich/anibehave/releases) page.
2. Open it and drag **AniBehave** onto **Applications**.
3. Open AniBehave from Applications. It isn't notarized by Apple, so the first time macOS
   says it "Not Opened" because Apple could not verify it. Click **Done**, then go to System
   Settings > Privacy & Security, scroll down to the line about AniBehave and click
   **Open Anyway**, enter your password, and click **Open**. (On recent macOS,
   Control-clicking the app and choosing Open no longer skips this.) You only do this once.
4. A window icon appears in the menu bar. Allow it in System Settings > Privacy & Security:
   - **Accessibility** (to see windows open and catch ⌘W / ⌘Q)
   - **Screen Recording** (to take the picture it animates)
   Then quit it from its menu bar icon and open it again.
5. To start it at login: System Settings > General > Login Items > add AniBehave.

To update, quit AniBehave, drag the new version onto Applications and replace the old one.

The release build is for Apple silicon Macs.

## Build it yourself

1. Install Apple's command line tools if you haven't: `xcode-select --install`
2. In Terminal, clone the repo and build:
   ```
   git clone https://github.com/thartrich/anibehave.git
   cd anibehave
   bash build.sh
   ```
   This makes `AniBehave.app` and `AniBehave-<version>.dmg` next to it.
3. Open the DMG and drag AniBehave onto Applications (a build you made yourself opens without
   the step 3 warning above), or run `bash build.sh --install` to build, replace the one in
   /Applications and open it in one go.
4. Allow Accessibility and Screen Recording as in step 4 above.

## Make a release

1. Raise the version in `Info.plist` (`CFBundleShortVersionString`, for example `1.1`).
2. Run `bash build.sh` on the Mac that has the signing certificate (see below), so the release
   keeps the same signature and people's permissions carry over when they update.
3. On GitHub: Releases > Draft a new release. Make a tag like `v1.1`, add a few words on what
   changed, attach `AniBehave-1.1.dmg`, and click Publish release.

The DMG itself stays out of the repo (`.gitignore` skips it); it only goes on the release.

## Keep the permissions when you rebuild

Without a signing certificate, macOS treats every build as a new app, and you'd have to
remove AniBehave from Accessibility and Screen Recording, add it again and relaunch. Make a
certificate once and builds keep their permissions:

1. Open Keychain Access. In the menu bar: Keychain Access > Certificate Assistant >
   Create a Certificate…
2. Name: `AniBehave Signing` (exactly). Identity Type: Self Signed Root. Certificate Type:
   Code Signing. Click Create, then Done.
3. Build: `bash build.sh --install` (builds, quits the running AniBehave, replaces the one
   in /Applications and opens it). The first time, macOS asks to let codesign use the
   certificate: enter your Mac password and click Always Allow.
4. One last time, for this first build with the new signature: in System Settings > Privacy
   & Security, remove AniBehave from Accessibility and Screen Recording, add
   /Applications/AniBehave.app to both, and quit and reopen AniBehave.

From then on, `bash build.sh --install` is all it takes. If the build says it couldn't sign
with the certificate, open it in Keychain Access, set Trust > Code Signing to Always Trust,
and build again. If it says it signed ad hoc, the certificate's name doesn't match.

## Turn it off

Menu bar icon > uncheck **Animations**, or **Quit AniBehave**.
Each animation has its own toggle in the same menu, all on by default. Every app is
animated; **Skip <App>** is the only way to leave one out.

## Hide the menu bar icon

Choose Hide Menu Bar Icon in AniBehave's menu. AniBehave keeps running. To get the icon
back, open AniBehave again from Spotlight, Finder or Launchpad.

## Debug log

While **Debug Log** is ticked (it's off by default since 5 Dec; tick it in the menu before
sending a log), the app writes one line per window event to
`~/Library/Logs/AniBehave.log`: which app and window, and either "animated" or why it
skipped. **Open Debug Log** in the menu opens it.

To leave one app alone: use that app, click the menu bar icon and choose **Skip <App>**.
**Skipped Apps** lists them; click one to animate it again.

## Tune it

Everything adjustable is at the top of `Sources/Config.swift`: durations, scale amounts,
easing curves, shadow and timeouts. Rebuild after editing.



## If things feel slow

AniBehave should use about 0% CPU when you're not opening or closing a window. To check:

- **Activity Monitor**, CPU tab, search "AniBehave": % CPU should sit at 0 to 0.5 while you
  work, and Idle Wake Ups should be low.
- **Typing and clicking** should feel exactly as with AniBehave quit. If they don't, quit it
  and say so; that's a bug.
- **The log**: a line repeating many times a second, or "tap: macOS had switched it off",
  points at the cause.

How it keeps out of the way (since 5 Dec): the part that sees every key and click runs on a
thread of its own and never asks an app anything, so nothing slow can hold up your typing.
A key or click that may close or open a window is held at most half a second, then always
goes through (with no animation if the picture wasn't ready). Asking apps about windows and
reading their menus happens in the background, and an app that never answers is left alone.

## Known limits

- Finder is always left alone: its windows don't animate, AniBehave
  doesn't watch it, and its keys and clicks are never held. The menu shows "Finder is always
  skipped".
- New windows: nothing outside an app can stop a window's first frame reaching the screen.
  So for ⌘N (with ⇧ or ⌥ too), a menu item whose name starts with "New" and has "Window" in
  it (clicked, or its shortcut, like Safari's ⌥⇧⌘1 for a profile window), and a Dock click that opens a window (an app that isn't running, or is
  running with no windows), AniBehave freezes the screen with a still of itself first, lets
  the key or click through, and blooms the new window in from under the still. The Dock,
  menu bar and floating panels stay live. Any click or keystroke lets go of the freeze.
  If no window comes (⌘N made a tab or a new message in the same window), the freeze is let
  go after 0.35 s (1 s for a menu item, 0.4 s for a Dock click, 1.5 s while an app launches), so that change
  shows up that much later.
- Shortcuts are read from each app's first few menus a second after it comes to the front
  (later while it's still starting up), so a shortcut other than ⌘N may not animate in that
  first second. Choosing a menu
  item with the arrow keys and Return doesn't animate; clicking it does.
- Windows opened any other way (a link, Spotlight, Finder) only animate if AniBehave
  hears about them before they're visible. If one is already showing, it's left alone,
  because an animation after the window has appeared looks worse than none.
- A window that comes back after being closed (Music, Messages and other one-window apps
  hide their window on ⌘W rather than closing it) animates when a Dock click brings it back. Windows coming back from
  the Dock, from another Space or from ⌘H don't, because macOS already animates those.
- When an app plays macOS's own opening animation itself (Notes does), AniBehave lets it
  play and doesn't add its own, so the window doesn't animate twice.
- On ⌘W and ⌘Q, a still picture of the window goes up first, then the keystroke goes
  through. The picture is held until the window is gone, then it shrinks and fades. If the
  window is still there after 0.5 s, the picture is removed instantly (apps that are slow
  to close don't animate).
- ⌘W, the red close button, ⌘Q and the app menu's Quit animate. File > Close, the Dock's
  Quit and Quit and Keep Windows (⌥⌘Q) don't.
- The purple screen-recording dot in the menu bar shows briefly whenever AniBehave takes a
  picture (each open, close and quit). There's no way to hide it; nothing stays recording
  between animations.
- If an app asks "Save changes?", the picture is removed as soon as the question appears.
- Closing a tab (Safari, Chrome, Finder) doesn't animate: the window's title changes to the
  next tab, and the picture is removed straight away. Closing the last tab animates.
- The shadow during the animation is the window's own macOS shadow, captured with it. If the
  app has to fall back to the slower capture method, it draws a lighter shadow instead.
- Screenshots use an older capture call that Apple removed from the macOS 15 SDK; the app
  falls back to ScreenCaptureKit if macOS 27 no longer has it, which is slower and may lag.
- macOS may ask you to re-approve Screen Recording every so often.

## The purple dot

AniBehave needs Screen Recording permission, because the animation is a picture of the
window. macOS shows the purple recording indicator in the menu bar every time it takes one,
on each open, close and quit. There's no way around this, and AniBehave doesn't try to
hide it. Nothing is sent anywhere, and nothing records between animations: each picture is
kept only for the length of its animation. (The one exception is the Debug Log option, off
by default, which saves the last close's pictures to ~/Library/Logs/AniBehave-close/.)

## License

MIT. See LICENSE.

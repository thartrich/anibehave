import Foundation
import CoreGraphics
import AppKit

// Edit these, then run ./build.sh again.
enum Config {

    // MARK: Timing (seconds). Matched to Mail's own close on macOS 27, measured from a screen
    // recording: it fades out in about 0.1 s and shrinks only about 2 to 3 percent.
    static let openDuration: Double = 0.15
    static let closeDuration: Double = 0.12
    static let quitDuration: Double = 0.12

    // MARK: Scale. 1.0 is the window's real size.
    static let openScaleFrom: CGFloat = 0.97   // a new window grows from this size to 1.0
    static let closeScaleTo: CGFloat = 0.98    // a closing window shrinks from 1.0 to this size

    // Opacity a new window starts at (0 = invisible).
    static let openOpacityFrom: Float = 0.0

    // Easing curves, as cubic-bezier control points (same numbers as CSS cubic-bezier()).
    static let openCurve: (Float, Float, Float, Float) = (0.2, 0.8, 0.2, 1.0)
    static let closeCurve: (Float, Float, Float, Float) = (0.2, 0.0, 0.6, 1.0)

    // MARK: Open behaviour
    // Switch off in the menu bar ("Animate New Windows").
    static let openAnimationOnByDefault = true
    // Hide the real window under a picture of what's behind it while the bloom plays.
    // Turn off if you see a flash when windows open.
    static let coverRealWindowOnOpen = true
    // Wait this long after a window appears before taking its picture (lets it finish drawing).
    static let openDelay: Double = 0.0
    // A window we didn't see being opened (no ⌘N or Dock click) gets a freeze too, but only if
    // we hear of it before it's visible; this is the longest that freeze waits for it.
    static let openSettleTimeout: Double = 0.25
    // At the end of the bloom, cross-fade into the real window over this long instead of
    // cutting to it (hides small differences, such as a page that finished loading).
    static let openTailFade: Double = 0.08
    // Corner rounding of the window picture during opening (macOS 26 windows).
    static let openCornerRadius: CGFloat = 22

    // MARK: Freeze (opening)
    // Before ⌘N / ⇧⌘N or a Dock click that opens a window, a still of every screen's normal
    // windows is put up, so the new window appears underneath it and can be animated in from
    // nothing. The Dock, menu bar and floating panels stay live above it. Any click or keystroke
    // lets go of it at once. If no new window comes within these times, it's let go unchanged.
    static let freezeTimeout: Double = 0.35          // ⌘N, ⇧⌘N
    // A "New … Window" menu item or its shortcut. Safari's profile windows take ~0.6 s.
    static let freezeMenuTimeout: Double = 1.0
    static let freezeReopenTimeout: Double = 0.4     // Dock click on a running app with no windows showing
    static let freezeLaunchTimeout: Double = 1.5     // Dock click that launches the app
    // A window found under the freeze whose size is still changing (the app is growing it into
    // place, as Messages and Mail do when reopened from the Dock): the longest the freeze waits
    // for it to hold still before animating it. Windows that are steady at once don't wait.
    static let openSettleMax: Double = 0.3
    // Above normal windows, below floating panels, the Dock and the menu bar.
    static let freezeLevel = NSWindow.Level(rawValue: 2)

    // MARK: Close and quit behaviour
    // Longest time ⌘W / ⌘Q is held back while the window picture is taken.
    static let captureTimeout: Double = 0.20
    // On ⌘W / ⌘Q a still picture of the window is put up first, then the keystroke goes through
    // this long later (one screen frame), so the picture is on screen before the app reacts.
    static let overlayLeadTime: Double = 1.0 / 60.0
    // For ⌘W, ⌘Q and the close button, the keystroke goes through as soon as the screen is
    // really showing the picture: after two refreshes of the display (about 17 to 33 ms at
    // 60 Hz, half that at 120 Hz), going by the display's own signal rather than a set wait.
    // It's never held longer than this, even if the screen doesn't report in.
    static let closeLeadCap: Double = 0.05
    // For testing only, a set wait instead (seconds, at most 0.35):
    //   defaults write local.anibehave closeLeadTime -float 0.1   (then quit and reopen AniBehave)
    //   defaults delete local.anibehave closeLeadTime             (back to the display's signal)
    static var closeLeadOverride: Double? {
        let v = UserDefaults.standard.double(forKey: "closeLeadTime")
        return v > 0 ? min(v, 0.35) : nil
    }
    // After ⌘W, the longest the picture is held waiting for the window to go. A sheet or alert,
    // or a tab closing (the window's title changes), removes it straight away. If the window is
    // still there after this, the picture is removed instantly with no animation.
    static let closeConfirmTimeout: Double = 0.5
    // Apps with their own close animation (Mail, Music): ours starts as soon as the window is
    // closing, and the still of what's behind it stays up until the window has really gone,
    // never longer than this.
    static let closeLingerTimeout: Double = 1.0
    // If the window's title changes after ⌘W, wait this long for the window to go before
    // treating it as a closed tab (no animation).
    static let tabCloseGrace: Double = 0.12
    // The same for ⌘Q. A "Save changes?" dialog removes the pictures straight away.
    static let quitConfirmTimeout: Double = 1.5
    // Apps that take a long, varying time to take a window down on ⌘W or ⌘Q (their own close
    // animation, or a slow quit). For these the animation starts the moment the key goes
    // through, with the still of what's behind hiding the real window until it has gone. If the
    // app keeps the window after all (a "Save changes?" sheet, or it doesn't quit), the picture
    // is taken away and the window shows again.
    static let earlyStartApps: Set<String> = ["com.apple.mail", "com.apple.Music"]
    // For those apps, the longest the still is kept up waiting for the window to go.
    static let earlyConfirmTimeout: Double = 1.5
    static let maxQuitWindows = 8

    // MARK: Which windows
    static let minWindowSize = CGSize(width: 120, height: 80)
    // Skip windows that cover a whole screen (most games and full-screen video).
    static let skipScreenSizedWindows = true

    // MARK: Shadow
    // The picture is taken with the window's own macOS shadow, so the shadow you see during the
    // animation is the real one, shrinking and fading with the window. The settings below are
    // only used if that picture comes back without a shadow (the slower capture method).
    static let drawShadow = true
    static let shadowRadius: CGFloat = 18
    static let shadowOpacity: Float = 0.2
    static let shadowOffsetY: CGFloat = -8       // negative = downward
    static let windowCornerRadius: CGFloat = 16
    static let shadowPadding: CGFloat = 100      // room around the window for the shadow
    static let shadowCaptureMargin: CGFloat = 80 // how far around the window the picture reaches

    // MARK: Apps
    // Bundle IDs that are never touched. Find one with: osascript -e 'id of app "Name"'
    // Parts of macOS that aren't apps you use, plus Finder (it works fine as is, and
    // it's too important to the system to wait on anything). Nothing here is animated, watched
    // or has its keys and clicks held. To leave another app alone, use "Skip <App>" in the
    // menu bar.
    static let excludedApps: Set<String> = [
        "com.apple.ScreenSaver.Engine",
        "com.apple.loginwindow",
        "com.apple.finder",
    ]
    // Apps never to layer our animation on. Empty: every app gets the same behaviour.
    static let nativeAnimatedApps: Set<String> = []

    // How long after an app starts to keep looking for its first window.
    static let launchWatch: Double = 3.0
    // A first window only found after this long (macOS was slow to report it) isn't animated.
    static let launchLateLimit: Double = 1.2

    // Try the fast, older window-capture call first; fall back to ScreenCaptureKit if it's gone.
    static let preferLegacyCapture = true

    // MARK: Keeping out of the way (performance)

    // How long after an app comes to the front before its menus are read for window shortcuts.
    static let menuScanDelay: Double = 1.0
    // How long to wait for an app to answer when starting to watch it for new windows, and how
    // many tries (half a second apart) before leaving an app that never answers alone.
    static let attachTimeout: Float = 0.1
    static let attachTries = 8
}

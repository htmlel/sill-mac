# Sill for Mac

A Windows-style taskbar for macOS. Sill sits along the bottom of the screen
in place of the Dock: a button for every open app, window previews on hover,
a Start panel with search, a system tray and a clock.

![Sill](docs/screenshot.png)

## Features

- **Start panel** (grid button at the left): every app on the Mac with a
  search box. Type to filter, Return opens the first match, Esc closes.
- **Pinned apps** as icons. Drag a pin onto another to reorder them, or
  right-click any app to pin or unpin it, move it left or right, or quit it.
- **Right-click an open app** for its own New and Open commands, such as
  New Window, New Incognito Window or Reopen Closed Tab (read from the
  app's File menu; English menus only for now).
- **Open apps** as wide buttons with their name. Apps with more than one
  window show the count and a ▾.
- **Click** an app to open or switch to it; click the app you're already in
  to hide it, like Windows. An app with several windows shows them to pick
  from instead.
- **Window previews:** hover over an app to see its windows, click one to
  jump to it. Only that window comes forward, not the whole app.
- **Badges:** unread counts (Mail, Messages and so on) as red badges.
- **Trash** at the end of the pins: click to open, drop files on it to trash
  them, right-click to empty.
- **Tray:** Wi-Fi (on/off, networks in range, click to join), Bluetooth
  (on/off and connecting paired devices), Sound
  (volume, mute, output picker) and Battery, each with a small panel and a
  link to its System Settings page.
- **Clock** with the date.
- **Right-click the empty bar** for the taskbar menu: show or hide each
  tray button, Cascade windows, Show windows stacked, Show windows side by
  side, Show the desktop, and Activity Monitor.
- **Keeps windows clear of the bar:** a window that runs under it is
  shortened (or moved up if it can't shrink).
- **Out of the way in fullscreen:** the bar doesn't show over fullscreen apps
  and videos.

Finder isn't shown on the bar.

## What you need

- macOS Tahoe (26) or later.
  - Tested on a MacBook Air (13-inch, M4, 2025) with macOS Tahoe 26.6.2 and
    one external display. Other Macs should work but are untested.
- Sill only appears on the main display (the one with the menu bar).

## Setup

1. Get `Sill.zip` from the Releases page, unzip it and drag Sill into
   Applications.
2. The app isn't notarized by Apple, so macOS may say it can't be opened or
   is damaged. To allow it, run this once in Terminal:

       xattr -dr com.apple.quarantine /Applications/Sill.app

3. Open Sill. macOS asks for two permissions in System Settings › Privacy &
   Security. Allow both:
   - **Accessibility:** window counts, previews, badges and keeping windows
     clear of the bar.
   - **Screen Recording:** the window preview pictures. Quit Sill (Start
     panel › Quit Sill) and open it again after allowing this one.
4. Hide Apple's Dock, so the two don't sit on top of each other. In
   Terminal:

       defaults write com.apple.dock autohide-delay -float 1000
       osascript -e 'tell application "System Events" to set autohide of dock preferences to true'

   This keeps the Dock hidden unless the pointer rests on the bottom edge
   for about 17 minutes. To get the Dock back:

       defaults delete com.apple.dock autohide-delay
       osascript -e 'tell application "System Events" to set autohide of dock preferences to false'

5. To start Sill at login, add it in System Settings › General › Login
   Items.

## Good to know

- Sill can't reserve screen space the way the Dock does, so a maximized
  window may sit under the bar for a split second before Sill trims it.
- Dragging a window's bottom edge stops at the top of the bar: Sill holds
  the pointer there for the length of the drag.
- The Wi-Fi panel lists the networks in range and joins the one you click.
  macOS only gives network names to apps with Location access, so the panel
  asks for it once; until then it shows just "Connected". Location Services
  has to be on for the Mac (the panel says so and opens that setting). Sill
  never reads where you are.
- Turning Bluetooth on and off uses an undocumented Apple function (the one
  `blueutil` uses), and window previews use another
  (`_AXUIElementGetWindow`). A macOS update could break either.
- The Trash shows full or empty from the Trash folder's size, because
  reading the Trash needs Full Disk Access.

## Building from source

Needs Apple's Command Line Tools:

    xcode-select --install
    ./build.sh

`build.sh` compiles `main.swift` and `Tray.swift`, draws the icon from
`icon.swift`, signs the app (with your Apple Development certificate if you
have one, so permissions survive rebuilds), runs a self-test and copies the
app to `/Applications/Sill.app`.

## License

MIT

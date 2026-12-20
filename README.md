<img src="assets/AppIcon.svg" width="128" height="128" alt="MTPdroid icon: a white USB-C plug on deep green">

# MTPdroid

A free, open-source Mac app for copying files to and from Android phones over USB: a native
replacement for Google's discontinued Android File Transfer.

> **Early days.** So far it has been tested on two phones, a Samsung Galaxy S23 and a Galaxy S25+.
> Reports from other phones are very welcome.

## What it does

- Shows each phone's storage in a Finder-style window as soon as you plug it in. Several phones can
  be connected at once.
- Copies files and whole folders both ways: drag them in or out, or use Upload and Download. Copies
  to the Mac keep the phone's modification dates, and nothing is ever overwritten.
- Sorts by name, date modified or size, and remembers the order.
- Creates, renames and deletes files and folders on the phone.
- Shows progress for every copy. Cancel stops it and removes the partial copy.
- Handles files over 4 GB.
- Lists big folders quickly: about 3 seconds for 11,000 photos once the phone has read the folder,
  where tools built on libmtp took 128 seconds on the same phone.
- Says what's wrong when it can't reach a phone: which app is holding it, with a button to quit that
  app, or that the phone needs unlocking or switching to File transfer.
- Includes `mtpdroid`, a command-line tool for the same jobs in Terminal.

## Requirements

- A Mac with Apple silicon or Intel, on macOS 14 or later.
- An Android phone, and a USB cable that carries data: some cables only charge.
- To build: Xcode 16 or later (Swift 6) and [Homebrew](https://brew.sh).

## Install

1. Download the latest `MTPdroid-<version>.dmg` from
   [Releases](https://github.com/ashishbeck/mtp-droid/releases), open it, and drag MTPdroid onto the
   Applications folder next to it.
2. Open MTPdroid. The app isn't signed with an Apple Developer ID yet, so macOS stops it the first
   time: close the message, then go to **System Settings › Privacy & Security**, scroll down and
   click **Open Anyway** next to MTPdroid. After that it opens normally.

## Use

1. Plug the phone in and unlock it.
2. In the phone's USB notification, choose **File transfer**.
3. Open MTPdroid. The phone shows up in the sidebar with its storage; pick one to browse it.

If something is in the way, the window says what and how to fix it. When Image Capture, Photos or
Preview has the phone, for example, MTPdroid names the app and offers to quit it.

| To | Do this |
|---|---|
| Open a folder | Double-click it, or select it and press Return |
| Go back | Press ⌘[, or click a folder in the path at the top of the window |
| Copy to the Mac | Drag items to Finder, or select them and click Download to put them in Downloads |
| Copy to the phone | Drag files or folders onto the window, or click Upload |
| Sort | Click a column header; click it again to reverse the order |
| Rename or delete | Right-click an item, or press Delete to delete the selection |
| Make a folder | Click New Folder, or right-click an empty part of the list |
| See changes made on the phone | Press ⌘R |
| Stop a copy | Click ✕ next to its progress bar, or press Esc |

### Command line

The `mtpdroid` tool comes with the source; build it as in [Build](#build), then:

```bash
swift run mtpdroid devices                                        # is a phone connected?
swift run mtpdroid ls /                                           # the phone's storage
swift run mtpdroid ls "/Internal storage/DCIM"                    # a folder
swift run mtpdroid ls -l "/Internal storage/DCIM"                 # the same, sizes in bytes
swift run mtpdroid get "/Internal storage/DCIM/Screenshots"       # copy a folder to this Mac
swift run mtpdroid put ~/Movies/trip.mp4 "/Internal storage/Movies"
swift run mtpdroid rm -r "/Internal storage/Download/old stuff"   # -r is needed for folders
swift run mtpdroid rm "/Internal storage/Download/a.jpg" "/Internal storage/Download/b.jpg"  # several at once
```

Paths on the phone start with the storage's name, which `mtpdroid ls /` shows. Nothing is ever
overwritten, and Ctrl-C cancels a copy and removes what was copied so far.

## Build

```bash
brew install libusb
git clone https://github.com/ashishbeck/mtp-droid.git
cd mtp-droid
swift build             # the library, the command-line tool and the app
swift test
scripts/build-app.sh    # makes build/MTPdroid.app for Apple silicon and Intel, with its own libusb
open build/MTPdroid.app
scripts/make-dmg.sh     # packs it into build/MTPdroid.dmg, ready to drag to Applications
```

GitHub builds and tests every pull request the same way (except ones that only change Markdown or
`docs/`), and a `v*` tag (for example `v0.2.0`) publishes the app's disk image as a release. To build another branch, use Run workflow on the
Actions tab.

If `swift build` says it can't find libusb, another `pkg-config` (MacPorts', for example) is
probably hiding Homebrew's. Point it at Homebrew's files and build again:

```bash
export PKG_CONFIG_PATH="$(brew --prefix)/lib/pkgconfig"
```

## How it works

MTPdroid talks MTP, the protocol Android uses for file transfer, directly over USB through libusb.

- **Listing:** one `GetObjectPropList` request per property for the whole folder (names, sizes and
  types, plus dates for the file list), instead of one or two requests per file.
- **Copying:** Android's partial-object operations, 16 MB at a time. Chunks are what make Cancel
  work within a second and files over 4 GB possible.
- **Finding phones:** macOS's USB notifications wake the app whenever something is plugged in or
  removed. While a phone is locked or held by another app, which USB doesn't announce, it also
  checks every 2 seconds.
- **Naming who has the phone:** macOS records which program claimed a USB interface. MTPdroid reads
  that, and traces macOS's camera service back to Image Capture, Photos or Preview.

| Folder | What's in it |
|---|---|
| `Sources/MTPKit` | The MTP layer and the phone operations, shared by the app and the tool |
| `Sources/MTPdroidApp` | The SwiftUI app |
| `Sources/mtpdroid` | The command-line tool |
| `Tests/MTPKitTests` | Tests for the parts that don't need a phone |
| `scripts/build-app.sh` | Builds the app bundle for both chips, including libusb built for macOS 14+ |
| `scripts/make-dmg.sh` | Packs the app into a disk image with an Applications shortcut (layout in `dmg-settings.py`) |
| `.github/workflows/build.yml` | Builds and tests pull requests; publishes releases from `v*` tags |
| `assets/AppIcon.svg` | The app icon; `scripts/make-icon.sh` turns it into `AppIcon.icns` (needs Chrome) |
| `assets/dmg-background.svg` | The disk image window's arrow and hint; `scripts/make-icon.sh` renders it to the two PNGs next to it |
| `docs/libmtp-patch-plan.md` | A plan to bring the fast listing to libmtp upstream |

## Known limits

- The phone reads a big folder the first time it's opened, which can take a while before anything
  shows: 4 to 15 seconds for 11,000 photos on a Galaxy S23.
- Phones take turns: browsing one phone waits while a copy to or from another one runs.
- Files copied to the phone are dated with the time of the copy, because Android doesn't let MTP set
  a file's date.
- Copying a folder to the phone skips hidden files (like `.DS_Store`) and symbolic links.
- Needs MTP's `GetObjectPropList`, which Android has had since 4.0. Other MTP devices, such as
  cameras and music players, may not work.
- The command-line tool uses the first phone it finds.

## Contributing

Bug reports help most when they include the phone model, its Android version, and the exact error.
Please run `swift test` before opening a pull request.

## License

MIT, see [LICENSE](LICENSE). The app bundle built by `scripts/build-app.sh` includes
[libusb](https://github.com/libusb/libusb), which is licensed under the LGPL 2.1; its license is
copied into the app at `Contents/Resources/libusb-LICENSE.txt`.

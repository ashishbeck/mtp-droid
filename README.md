<img src="assets/AppIcon.svg" width="128" height="128" alt="MTPdroid icon: a white USB-C plug on deep green">

# MTPdroid

A free, open-source Mac app for copying files to and from Android phones over USB: a native
replacement for Google's discontinued Android File Transfer.

> **Early days.** So far it has been tested on one phone, a Samsung Galaxy S23. Reports from other
> phones are very welcome.

## What it does

- Shows the phone's storage in a Finder-style window, and finds the phone when you plug it in.
- Copies files and whole folders both ways: drag them in or out, or use Upload and Download.
- Creates, renames and deletes files and folders on the phone.
- Shows progress for every copy. Cancel stops it and removes the partial copy.
- Handles files over 4 GB.
- Lists big folders quickly: 11,206 photos in about 5 seconds, where tools built on libmtp took
  128 seconds on the same phone.
- Includes `mtpdroid`, a command-line tool that does the same from Terminal.

## Requirements

- A Mac with Apple silicon or Intel, on macOS 14 or later.
- An Android phone set to **File transfer** in its USB notification.
- To build: Xcode 16 or later (Swift 6) and [Homebrew](https://brew.sh).

## Install

1. Download the latest `MTPdroid-<version>.dmg` from
   [Releases](https://github.com/ashishbeck/mtp-droid/releases), open it, and drag MTPdroid onto the
   Applications folder next to it.
2. Open MTPdroid. The app isn't signed with an Apple Developer ID yet, so macOS stops it the first
   time: close the message, then go to **System Settings › Privacy & Security**, scroll down and
   click **Open Anyway** next to MTPdroid. After that it opens normally.

## Build

```bash
brew install libusb
git clone https://github.com/ashishbeck/mtp-droid.git
cd mtp-droid
swift build             # the library, the command-line tool and the app
swift test
scripts/build-app.sh    # makes build/MTPdroid.app for Apple silicon and Intel, with its own libusb
scripts/make-dmg.sh     # packs it into build/MTPdroid.dmg, ready to drag to Applications
```

GitHub builds and tests every pull request the same way, and a `v*` tag (for example `v0.1.0`)
publishes the app's disk image as a release. To build another branch, use Run workflow on the Actions tab.

If `swift build` says it can't find libusb, another `pkg-config` (MacPorts', for example) is
probably hiding Homebrew's. Point it at Homebrew's files and build again:

```bash
export PKG_CONFIG_PATH="$(brew --prefix)/lib/pkgconfig"
```

## Use

Plug the phone in, unlock it, and choose **File transfer** in its USB notification. Quit Android
File Transfer, OpenMTP, Image Capture and Photos first: only one app can talk to the phone at a time.

**The app:** `open build/MTPdroid.app`

**The command line:**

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

## How it works

MTPdroid talks MTP, the protocol Android uses for file transfer, directly over USB through libusb.

- **Listing:** one `GetObjectPropList` request per property (name, size, type, plus date modified for the file list) for the whole folder,
  instead of one or two requests per file.
- **Copying:** Android's partial-object operations, 16 MB at a time. Chunks are what make Cancel
  work within a second and files over 4 GB possible.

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

- One phone at a time.
- Needs MTP's `GetObjectPropList`, which Android has had since 4.0. Other MTP devices, such as
  cameras and music players, may not work.
- Copying a folder to the phone skips hidden files (like `.DS_Store`) and symbolic links.

## Contributing

Bug reports help most when they include the phone model, its Android version, and the exact error.
Please run `swift test` before opening a pull request.

## License

MIT, see [LICENSE](LICENSE). The app bundle built by `scripts/build-app.sh` includes
[libusb](https://github.com/libusb/libusb), which is licensed under the LGPL 2.1; its license is
copied into the app at `Contents/Resources/libusb-LICENSE.txt`.

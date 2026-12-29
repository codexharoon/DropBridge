# DropBridge

Send files between a Mac and an Android phone that AirDrop leaves out, such as the Pixel 8 Pro.
The Mac app speaks Quick Share, which is already built into the phone, so **the phone needs no app**.

Both devices must be on the same Wi-Fi.

<img src="docs/screenshot.png" width="420" alt="The DropBridge window, with a phone asking to send a photo and buttons to accept or decline">

## Get it

Download `DropBridge.zip` from the [latest release](https://github.com/codexharoon/DropBridge/releases/latest), unzip it
and move DropBridge to your Applications folder. It needs macOS 14 or later, on Apple silicon or Intel.

macOS blocks it the first time, because it isn't registered with Apple's paid developer program. Try to open it once,
then go to System Settings › Privacy & Security and click Open Anyway. Or build it yourself with the steps below.

## Use it

**Phone to Mac:** open a photo or file on the phone, tap Share › Quick Share, pick your Mac, then click Accept on the Mac.
Opening Quick Share by itself only lets the phone receive, so the Mac isn't listed there.

Each request also arrives as a notification with Accept and Decline, so the window can stay closed.

**Mac to phone:** drop files on DropBridge, scan the code with the phone's camera and tap the Quick Share link.
If the phone's Quick Share is open and set to Everyone, you can click its name instead.

You can also start from the Share menu in Finder, from right-click › Services, by dropping files on the Dock icon,
or with Send Clipboard (⇧⌘V) for links, text and pictures. Folders are sent as a zip.

**With AirDrop:** files that arrive on the Mac by AirDrop can go on to the phone, and files from the phone have an
AirDrop button for an iPhone, iPad or another Mac.

## Speed

The app itself moves files at hundreds of MB per second, so the Wi-Fi decides how long a transfer takes. Join the
5 GHz network on both devices for big files. Every byte crosses the air twice, phone to router and router to Mac.
Each transfer's speed is in the log: `log show --last 1h --predicate 'subsystem == "com.haroon.dropbridge"'`

## What it can't do

- The phone won't appear inside Apple's own AirDrop window, and AirDrop can't reach it directly. Files pass through the Mac.
- It doesn't work without shared Wi-Fi, or on public Wi-Fi that keeps devices apart.
- macOS doesn't let apps send the Bluetooth signal that wakes up Quick Share, which is why sending to the phone starts with a code.

## Build and test

Needs macOS 14 or later and Xcode.

    git clone https://github.com/codexharoon/DropBridge.git
    cd DropBridge
    ./build-app.sh     # makes DropBridge.app in this folder
    ./build-app.sh --download     # also makes DropBridge.zip to share
    ./run-tests.sh     # runs every test side by side

`Sources/QuickShareKit` is the protocol, `Sources/DropBridge` the app, `ShareExtension` the Share menu item,
and `Sources/FakePhone` a stand-in phone for testing. There are no third-party packages.

Protocol notes and message definitions: [NearDrop](https://github.com/grishka/NearDrop) (public domain) and Google's
published Nearby/UKEY2 sources. Not affiliated with Google or Apple.

## License

[MIT](LICENSE)

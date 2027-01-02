# Usage Monitor

A small Mac app that shows how much memory you have left, and which apps are using your memory, processor, energy and network.

## Download

**[Download Usage-Monitor.dmg](../../releases/latest/download/Usage-Monitor.dmg)**, open it and drag Usage Monitor into Applications. It needs macOS 14 or later.

The app isn't notarised by Apple, so macOS blocks it the first time you open it. To allow it, try to open it once, then go to System Settings > Privacy & Security, scroll down and click **Open Anyway**.

## What it shows

- The percentage of RAM left, in the menu bar and the window: green, then orange below 25%, then red below 10%.
- The battery time left, next to it in the menu bar.
- RAM, CPU, energy and network use for each app, with an app's helper processes counted under it.
- AI models held in memory by apps such as LM Studio, which Activity Monitor leaves out of the app's own figure.
- In the Energy view, roughly how long the battery will last, how much energy is left, what the whole Mac is drawing, how warm the processor and battery are, screen brightness, keyboard light and network traffic.
- Buttons to quit or force quit an app. Force quit stops the app and its helper processes at once. macOS asks for your administrator password only if part of it can't be stopped without one.

It lives in the menu bar, with no Dock icon. Closing the window leaves it running; to quit, click it in the menu bar and choose **Quit**.

In Settings you can choose which of the four views to show, what the menu bar displays, and whether the app opens when you log in.

## About the numbers

- macOS's own system processes aren't included in the per-app lists, so the apps don't add up to the total.
- Energy per app is processor power only. macOS doesn't report what the screen, keyboard light or network each draw, so those show their level, and the power left over after the processor is shown as one figure.
- Battery time is macOS's own estimate, and changes with what you're doing.
- macOS has no public way to read temperatures, so a future macOS update could stop them appearing.
- Network is traffic to and from other devices.

## Build it yourself

With Xcode or its command line tools installed:

```
./build.sh
```

The app and the disk image appear in the `build` folder.

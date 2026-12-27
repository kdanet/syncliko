# Changelog

Each release on [GitHub Releases](https://github.com/kdanet/syncliko/releases) carries `Syncliko.dmg` (macOS),
`Syncliko.apk` (Android) and `SHA256SUMS`. `scripts/release.sh` takes the release notes from the matching section
below.

## 0.7.0 — unreleased

**Mac**

- Quick paste works like ⌘Tab: keep ⌃⌥ down and press V again to go down the list, and let go to paste. Esc gives up, also
  with ⌃⌥ still down.
- The quick paste panel shows the selected clip in full next to the list, the text with its lines or the picture. ⌘Y or the
  button in the search field turns the preview on and off.
- In the panel, ⌘P pins the selected clip, ⌘⌫ deletes it, and ⌥↩ copies it without pasting.
- Undo brings back everything deleted since it was offered, not only the last clip.
- Search finds words anywhere in a long text, not only near its beginning, and shows what is around them. It finds a phrase
  also where a line ends within it.
- Opened over Spotlight, quick paste copies the clip and says so instead of pasting it into the app behind.
- When a text expander puts back what was on the clipboard, that no longer counts as a new copy.

**Android**

- Search finds words anywhere in a long text, not only near its beginning, and shows what is around them. It ignores accents and finds
  devices by name, too.

## 0.7.0-beta.1 — 2026-12-27

The first beta for Linux and Windows. It works with phones and Macs that have 0.6.0; nothing changes for them.

**Windows**

- A window for Windows 11, an icon in the taskbar, notifications and the `syncliko` command, in one installer.
- Quick paste: press Win+Alt+V in any program, pick a clip, and it's pasted there.

**Linux**

- A window for GNOME and other desktops, a tray icon, notifications and the `syncliko` command, as packages for Debian, Ubuntu, Fedora
  and Arch, and as one file for servers.
- Quick paste: Ctrl+Alt+V in any program. On X11 it pastes by itself; on Wayland you switch it on in Settings, the desktop asks once, and
  you press Ctrl+V yourself.
- A server without a screen gets only what you send to it. What it sends waits for your OK.

**Both**

- Pair with a phone, a Mac or another computer by a code, an invite, or by picking a computer nearby. The rest of your devices know it
  then.
- Recent keeps what you copied lately, here and on your other devices: with search, pins, Undo and hidden passwords. Hold the keys of quick paste
  and press V again to go down the list, and let go to paste.
- Send files and folders; a folder goes as a zip. The last files stay in the list, and one that failed can be sent again.
- Copies and files go directly between your devices, as before: no account, no server.
- Looks for a new version on GitHub once a day and tells you. It doesn't install anything by itself, and can be switched off.

**Not tried enough yet:** real PCs, above all sleep, Wi-Fi and notifications. Please [tell](https://github.com/kdanet/syncliko/issues) what
goes wrong.

## 0.6.1 — unreleased

**Mac**

- What a program puts on the clipboard only for a moment, such as a text expander does to paste, no longer goes to your other
  devices or to Recent. Passwords still do.
- The quick paste panel opens above Spotlight and other apps' floating windows.

## 0.6.0 — 2026-12-25

Everything since 0.4.0; there was no release of 0.5.

**One network for all your devices**

- Any number of Macs and phones share one clipboard. Pair a new device once, with any of yours. The others get to know it
  from that one, and are told who added it. There is still no account and no server.
- Update in any order: phones and Macs that are already paired move over by themselves, without pairing again. Until both
  sides have 0.6 they go on as before.
- Home and work can stay apart: the phone asks whether a second Mac should share with all your devices or only with the
  phone. Macs that are already paired with one phone stay apart, too.
- Removing a device asks whether you no longer use it or lost it. After a loss you see which devices it may have added.
- Adding and removing devices asks for your fingerprint, face or password.
- The new network uses P-384 keys.

**Files**

- Files of any type and size, both ways. They go only when you send them, and land in Downloads. A transfer goes on where it
  stopped after a lost connection, can be cancelled on either side, and is checked with SHA-256 at the end. Copying text
  stays quick while a big file is on its way. Both devices need 0.6.
- A new Files section above Recent shows progress and the last files.

**Mac**

- Quick paste: press ⌃⌥V in any app, pick a clip with the arrow keys, ⌘1–⌘9 or a click, or type to search, and it's
  pasted where you were typing. The first time it's only copied, and Syncliko offers to set up the permission that macOS
  wants for pasting; without it you press ⌘V yourself. The shortcut can be changed or turned off in Settings → General.
- Recent also keeps what you copy while your other devices are away, as long as the shortcut is on. Before, it kept only
  what was sent.
- Send files with Send Files… in the menu, with Send with Syncliko in Finder's menu (under Services or Quick Actions), or
  by dropping them on the menu bar icon. Folders are sent as a zip.
- `syncliko` in Terminal: `copy`, `paste`, `send`, `pair` and more. Settings → General shows how to set it up.
- From now on, a Mac set up with Migration Assistant from one that has 0.6 gets an identity of its own. Before, both
  answered as the same Mac.

**Android**

- Several Macs. Adding a Mac no longer replaces the one before. Each can be switched off in Settings.
- Send files with Share → Syncliko from any app, or with the Send files button. Received files are in Downloads/Syncliko.
  Sharing a single image up to 20 MB still puts it on the clipboard of your other devices; the button always sends files.
- "Send to Mac" is now "Send to my devices".
- Once a phone and its devices have moved to the new network, images go as PNG or JPEG, so an animated GIF arrives as a
  still picture.
- When the Mac had removed the phone and was showing a pairing code, the phone only said it couldn't reach the Mac. Now it
  says that they need to be paired again.

## 0.4.0 — 2026-12-23

**Both apps**

- An old copy no longer comes back. After a reconnect, or when Syncliko was opened on the phone, a clip delivered long
  ago could overwrite what you had copied since. If both devices copied something while apart, the newer copy wins.
- Recent: search, pinned clips, and Undo after Delete and Clear. Copies marked as secret show as "Password or code"
  until you reveal them (can be turned off).
- Pausing one device shows on the other: it says "paused" instead of "sent".
- Photos keep their rotation, and JPEG and PNG images are sent as they are instead of being converted first.
- A phone that was unpaired only on its side can be paired again; before, the Mac refused it every time.
- Copying a password again from Recent keeps its secret mark, and so do images marked as secret.
- Much less memory for history with many images, and long texts no longer make the list stutter.

**Mac**

- Point at a clip to open its link or image, pin it or delete it. ⌘F searches (arrow keys and Return pick a result),
  ⌘1–⌘9 copy one of the first nine clips.
- Settings has a Recent tab, so history stays within reach with the menu bar icon hidden, and a choice of how many
  clips to keep.
- Copying a file in Finder no longer sends its icon to the phone.
- The pairing window shows a code for downloading the Android app, can copy the pairing link, and offers to turn on what
  syncing needs once a phone is paired. If the phone drops out, it says so instead of showing a used code.
- The pairing request can't be accepted by an accidental Return any more.
- Links that an app copies without a text version are synced. So is the first image when several files are copied.
- The Tailscale name of the Mac reaches the phone (it was never found before).
- The menu bar icon dims while paused. ⌘W and Esc close windows.
- An update that was found is remembered after a restart, and can be put off with Later.
- The history folder is readable only by you. The clipboard isn't checked at all while syncing is paused or no device is
  paired.

**Android**

- Pairing works on phones with a "+" in their name (Galaxy S24+, Tab S9+); it always failed before.
- Android 12: scanning a code no longer crashes, and images are sent.
- Copying the same text again sends it again. "Copy link address", "Copy image" and similar menu items are recognised,
  and a message that happens to contain "copied" no longer triggers a read.
- "Send to Mac" on selected text isn't overwritten by the phone's old clipboard.
- Large images get through on slow connections instead of starting over every 15 seconds.
- Long texts from the Mac (over about 1 MB) reach the clipboard.
- Cancel really cancels pairing, and pairing with another Mac shows the code to compare.
- Opening the app sends only what you copied in the last 10 minutes. The Send clipboard button sends anything.
- Clear messages: too large, nothing to send, not paired, code expired, nobody confirmed. Recent shows a copy as waiting
  until the Mac has confirmed it, and as "Not sent" if it never got there.
- The status card no longer flickers while the Mac is away. Better support for TalkBack and large fonts.
- Fixed crashes when the Mac hangs up right after connecting and when the Keystore isn't available.
- If Android loses the phone's security key, for example after a system update, Syncliko says so and pairing again makes a
  new one. Before, it kept connecting forever, and pairing again didn't always help.
- Opening a pairing link asks for local network access first (Android 17); without it pairing just failed. A link that
  has been used isn't offered again after an update.
- Advanced mode shows that it's on as soon as you allow log access, not after the first copy.

## 0.3.4 — 2026-11-15

**Mac**

- The menu bar icon can be hidden: Settings → General → Show in menu bar. Syncliko keeps syncing in the
  background; open it again from Applications or Spotlight to get back to Settings.
- The Syncliko menu closes when you open Settings from it.

**Android**

- No changes; the version number moves with the Mac.

## 0.3.3 — 2026-11-15

**Android**

- The welcome and pairing screens were hard to read in the dark theme: their headings were black. They follow
  the theme now.
- The pairing screens use the Syncliko cobalt instead of the old violet, and the welcome screen shows the app
  icon.
- The pairing steps name the Mac menu item as it is now: Add Device.

**Mac**

- No changes; the version number moves with Android.

## 0.3.2 — 2026-11-14

The first public release.

**Both apps**

- A shared clipboard for an Android phone and a Mac: text, links and images up to 20 MB, in both directions.
- The devices talk directly over Wi-Fi (Bonjour) or Tailscale. TLS 1.3 with mutual authentication and pinned
  certificates, paired once with a QR code and a 6-digit check code. No account, no servers, no analytics.
- Everything you copy is synced, passwords and 2FA codes included. Copies a password manager marks as secret keep
  that mark on the other device.
- A copy made while the other device was away is delivered when it reconnects, if it's under 2 minutes old.
- New icon: a geometric S, one half for each device.

**Android**

- Three ways to send: Standard (an accessibility service notices Copy), Pro (follows Android's clipboard log over
  ADB, catches every app) and Manual (Send to Mac, Share, the Quick Settings tile).
- No permanent notification while the accessibility service is on.
- Easy on the battery: the connection closes 30 s after the screen turns off and comes back in about 0.2 s when it
  turns on.
- Signed with the Syncliko release key, so Obtainium can keep it up to date. If you installed a build from before
  this release, uninstall it first: it was signed with a different key.

**Mac**

- Redesigned menu: your devices and their state, recent clips, and the usual Settings and Quit rows.
- The menu bar icon animates on every synced clip, in the direction it went.
- Checks GitHub Releases for new versions once a day (Settings → Updates).
- Signed with a Developer ID, notarized by Apple, installed from a disk image.

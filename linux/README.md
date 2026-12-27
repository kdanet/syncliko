# Syncliko for Linux

One clipboard for all your devices, without an account. This folder has the network core that the other clients are tested against, the service with
its command line, and the window.

| Crate | What it is |
| --- | --- |
| `protocol` | Statements, membership, clips, frames. Pure: no network, no clock |
| `net` | TLS 1.3, connections, pairing, files, Bonjour |
| `cli` | `syncliko`: the service (`syncliko run`), the desktop agent (`syncliko agent`) and all commands |
| `desktop` | Clipboard (X11 and `ext-data-control`), the keys for quick paste, notifications, tray icon, sleep |
| `window` | The GTK 4 / libadwaita window. A client of the service's socket |

## Build

```
cargo build --release                       # the command line; Rust 1.90 or newer
cargo build --release -p syncliko-window    # the window: needs the headers of GTK 4.14 and libadwaita 1.5
cargo test
packaging/build.sh 0.7.0-beta.1                    # .deb, .rpm, Arch package and archive in dist/linux; needs nfpm
```

## Use

```
syncliko service install    # start with the session; the packages do this themselves
syncliko pair               # shows a code for the other device
syncliko join               # reads an invite from the other device
echo hi | syncliko copy     # on all your devices
syncliko paste
syncliko send report.pdf --to Pixel      # a folder goes as a zip
syncliko-window --recent                 # what was copied lately, to paste it
```

A machine without a desktop joins as a server: it gets only what you send to it, and can't add devices. `syncliko pair --full` on the other side makes it a full one.

## Recent and quick paste

What you copy and what your devices send is kept in `~/.local/share/syncliko/recent`, readable only by you: 30 clips, 100 or none, and those you pin. Only while the
agent of a desktop runs, so a server keeps nothing. Ctrl+Alt+V opens the list in any program, Enter pastes. Press V again while Ctrl+Alt are down to go
through the list, and let go to paste.

| Desktop | The keys | Pasting |
| --- | --- | --- |
| X11 | work at once | by itself |
| GNOME 48+, KDE, Hyprland on Wayland | choose them in Settings; the desktop asks once | press Ctrl+V |
| Others on Wayland | bind `syncliko-window --recent` in the settings of the desktop | press Ctrl+V |

## Which desktops

GNOME gives background programs no Wayland protocol for the clipboard, so the agent uses Xwayland there. KDE, Sway, Hyprland, niri and COSMIC have
`ext-data-control`. Checked so far, all in containers: GNOME Shell 51, KWin 6.8 and Sway, text and
images up to 15 MB both ways. Where a firewall is on, port 47833/tcp has to be open; the packages bring a
service named `syncliko` for firewalld and ufw.

Two folders help with trying things out: `SYNCLIKO_HOME` (identity, state and socket) and `SYNCLIKO_RECEIVED` (files).

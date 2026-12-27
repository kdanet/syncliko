# Syncliko for Windows

One clipboard for all your devices, without an account. Windows 11, x64 and ARM64.

| Project | What it is |
| --- | --- |
| `src/Syncliko.Network` | The network: protocol 2 as in `linux/crates`, and tested against it |
| `src/Syncliko.Agent` | `syncliko.exe`: the background program (clipboard, icon, notifications) and all commands. NativeAOT |
| `src/Syncliko.Window` | `SynclikoWindow.exe`: the WinUI 3 window, a client of the agent's named pipe |
| `src/Syncliko.Window.Core` | What the window knows and does, without WinUI, so it can be tested anywhere |
| `installer` | Inno Setup script and the icon |

## Build

```
dotnet test Syncliko.slnx                                             # .NET 10; also runs on Linux and macOS, without the Windows-only tests
dotnet publish src/Syncliko.Agent -c Release -r win-x64 -p:PublishAot=true -o out/agent      # on Windows, with the C++ build tools
dotnet publish src/Syncliko.Window -c Release -r win-x64 -o out/window                       # on Windows
ISCC /DVersion=0.7.0-beta.1 /DArch=x64 /DAgent=out\agent /DWindow=out\window installer\syncliko.iss
```

With `SYNCLIKO_REFERENCE=<linux/target/debug/syncliko>` the tests also run against the Rust reference. `WindowsTests` skip what would change the
clipboard of a PC in use unless `SYNCLIKO_DESKTOP=1` is set. `tools/xaml-on-linux/check.sh` compiles the window's XAML in a container.
[`windows.yml`](../.github/workflows/windows.yml) does all of it, and signs if the certificate is among the repository's secrets.

`tests/try-installer.ps1` installs Syncliko, uses it, takes pictures of the screen and uninstalls it again. It changes the clipboard and the settings
of the machine, so it's for CI or a virtual machine.

## Recent and quick paste

The agent keeps what was copied lately (`Service/Recent.cs`, the same rules as on the Mac) in `%LOCALAPPDATA%\Syncliko\recent`, which only the user can read. It also has the shortcut,
Win+Alt+V unless another one is chosen, and presses Ctrl+V. The panel is a window of `SynclikoWindow.exe` that only hides after the first time and goes for good after half an hour without
use. A program that runs as administrator doesn't take keys from Syncliko; the clip is on the clipboard then, and a notification says so.

## State

In beta. The tests run on Windows Server and Windows 11 in CI. Nobody has worked with it on a real PC yet: Bonjour between computers, sleep and
notifications are still to be checked there.

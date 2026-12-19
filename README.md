# Free RAM Manager

Free up RAM for local LLMs (Ollama, LM Studio, llama.cpp…) with one click, and bring your apps back afterwards. It also restarts startup apps that crashed or that you quit, so you don't have to restart the PC to get them back.

Windows 10/11, nothing to install: Windows PowerShell 5.1 + WinForms.

![Free RAM Manager main window](docs/main-window.png)

## Use

- Double-click **`Free RAM Manager.cmd`**, or run `Install-Shortcut.ps1` once to get a Desktop / Start menu shortcut.
- **Close apps…** shows a checklist of running apps, biggest memory users first. Confirm to close the checked ones. Use it as often as you like: each round adds to what Free RAM Manager remembers.
- **Relaunch apps…** shows a checklist of the apps Free RAM Manager closed, plus every *enabled* startup app that isn't running, whoever closed it. Confirm to launch them.
- Preview without changing anything: `powershell -ExecutionPolicy Bypass -File FreeRamManager.ps1 -List`

Coming from **LLM Mode** (the old name)? Your remembered apps and settings carry over on first start. Run `Install-Shortcut.ps1` again to replace the old shortcuts.

| Close apps | Relaunch apps |
|---|---|
| ![Close apps checklist](docs/close-apps.png) | ![Relaunch apps checklist](docs/relaunch-apps.png) |

## What gets checked in Close apps

| Kind | Default |
|---|---|
| App with an open window | checked |
| Background/tray app that is a startup app | checked |
| Other background processes | unchecked |
| Anything in the `keep` list (LLM runtimes, editors, terminals, python/node…) and windowless processes they started | unchecked |
| Anything in `C:\Windows`, the `protected` list, or Free RAM Manager's own process chain | never shown |

## How closing works

1. Windows get a normal close request, the same as clicking X, so apps save their state. Tray apps with no window are ended directly.
2. After `gracefulTimeoutSeconds`, an app that is still running but has no window left is force-closed. If a window is still open (probably a "save changes?" prompt), you're asked before anything is forced.
3. The app's command line is saved to `%LOCALAPPDATA%\FreeRamManager\state.json`, so Relaunch apps can start it again. Store/MSIX apps are relaunched by their app ID.

Helper processes started by another app (e.g. WebView2 inside Teams) aren't relaunched separately, because their parent app starts them again.

Free RAM Manager remembers a closed app until it is relaunched or is running again. Apps you leave unchecked in Relaunch apps are offered again next time.

## Startup apps in Relaunch apps

The same sources as Task Manager's Startup tab, with their enabled/disabled state:
the `Run` registry keys (user, machine, 32-bit), both Startup folders, and Store-app startup tasks.
Disabled entries and entries inside `C:\Windows` are ignored.

Relaunch apps also covers **apps that a service starts at sign-in**, such as TeamViewer. These aren't in Task Manager's Startup tab, so before this, a restart was the only way to get them back once you quit them. Free RAM Manager finds them by name next to a running auto-start service (`TeamViewer_Service.exe` → `TeamViewer.exe`). It skips console tools and apps whose own startup entry you disabled. A name match alone doesn't prove the service launches the app, so these apps are listed **unchecked** until Free RAM Manager has seen one running as a child of its service. Confirmed apps are pre-checked from then on. They're remembered in `%LOCALAPPDATA%\FreeRamManager\service-apps.json`.

An app counts as running when its executable is running. Apps started through a script host count only when that script is running. For example, `pythonw.exe my_script.py`, an `.ahk` or `.cmd` file, or a browser web app is matched by its script or app ID. Another script running in the same interpreter doesn't hide it.

## Keep list

Kept apps are never ticked for closing (you can still tick them yourself), and neither are background processes they start.

- **In the Close apps list:** select one or more rows and click **Always keep** (or right-click). Click **Stop keeping** to undo. This saves right away.
- **From the main window:** **Keep list…** lets you add names (it suggests running apps as you type) and remove them (select, then *Remove* or the Delete key).

## Settings

`config.json` (linked from the window as *Other settings*). Without it, the built-in defaults shown in [`config.example.json`](config.example.json) are used. Copy that file to `config.json` to start from it; the keep-list editor also creates the file the first time you save.
- `keep`: the keep list above (wildcards allowed)
- `protected`: never shown
- `gracefulTimeoutSeconds`
- `askBeforeForceClose`

## Limits

- Elevated (admin) apps can't be closed from a normal session; they're reported.
- Apps are relaunched in their default state (e.g. a browser restores tabs only if its own setting says so).

<div align="center">

# Rally

**Online co-op for Kingdom Rush, Frontiers and Origins on PC, over Steam.**

`v0.0.2` · `Windows 10 / 11 (64-bit)` · `Steam`

</div>

> [!NOTE]
> A fan-made mod. It is not made, endorsed or supported by Ironhide Game Studio. Each player needs their own Steam copy of the game.

## Install (one step)

Open **PowerShell** (Start menu, type `PowerShell`), paste this line and press **Enter**:

```powershell
irm https://github.com/tabsoverspacesdev/Project-Rally/releases/latest/download/install.ps1 | iex
```

No admin rights. It checks the release's signature and every file's SHA-256, installs the **Rally** launcher, adds Start menu and desktop shortcuts, and opens it. If a check fails, it installs nothing.

**Or download one file:** [`CoopModLauncher.exe`](https://github.com/tabsoverspacesdev/Project-Rally/releases/latest/download/CoopModLauncher.exe) from [Releases](https://github.com/tabsoverspacesdev/Project-Rally/releases). Put it in a new, empty folder and run it. It sets itself up the same way.

<details>
<summary><b>Browser or Windows warns about the download?</b></summary>

The launcher is new and has no paid certificate, so Edge and Windows ask first. The PowerShell line above avoids these warnings.

- Edge: **See more**, then **...**, **Keep**, then the arrow next to Delete, **Keep anyway**. Chrome: **Keep**.

  ![Edge: CoopModLauncher.exe isn't commonly downloaded](docs/images/edge-1-not-commonly-downloaded.png)
  ![Edge: Keep](docs/images/edge-2-keep.png)
  ![Edge: Keep anyway](docs/images/edge-3-keep-anyway.png)
- Windows: **More info**, then **Run anyway** (first run only).

  ![Windows protected your PC](docs/images/smartscreen-1.png)
  ![Run anyway](docs/images/smartscreen-2-run-anyway.png)

If Windows 11 **Smart App Control** is on, it blocks unsigned apps and the launcher can't run on that PC.

</details>

Then, in the launcher: close the game, click **Install co-op** on its row, and confirm. The launcher backs up the original game file first.

## What you get

- **Online co-op:** Up to 6 players over Steam.
- **Co-op in each game on its own:** Kingdom Rush, Frontiers or Origins.
- **One Kingdom:** your games join into one world map, played from one save. Works with all three games, or any two that include Kingdom Rush.
- **All three games' towers** in every level, and **all 45 heroes** in any campaign, plus a full Kingdom Rush hero skill tree.
- **Own gold per player** (share gold with your teammates from the top bar) and split tower plots.
- **Gnome Shop** with personal battle-bag items bought with gems, when Frontiers is installed (in One Kingdom with Frontiers, or in Frontiers co-op).
- **Separate CO-OP save slot**, so your solo saves stay untouched.

## Play together

Every player needs the same version and the same game.

1. **Everyone:** open **Rally** and click **Host One Kingdom** (Kingdom Rush or combined worlds), or **Host co-op** on the Frontiers or Origins row to play that game on its own.
2. **Host:** on the map, click **MULTIPLAYER**, then **HOST GAME**, and send the lobby ID to your friends.
3. **Friends:** click **MULTIPLAYER**, **JOIN GAME**, paste the ID and click **CONNECT**. Pick your heroes, **READY UP**, and the host starts a level.

## Uninstall

In the launcher, close the game and click **Settings**, **Rally**, **Remove** for each game. This restores the original game file. Then remove the launcher:

```powershell
& ([scriptblock]::Create((irm https://github.com/tabsoverspacesdev/Project-Rally/releases/latest/download/install.ps1))) -Uninstall
```

Your saves are not touched.

## Requirements

- Windows 10 or 11, 64-bit.
- Your own Steam copy of Kingdom Rush, Frontiers or Origins. Kingdom Rush is needed for One Kingdom; Frontiers is needed for the Gnome Shop.

## Notes

This repository holds only the mod's own code. It contains no game files. All changes apply to each player's own copy of the game. See [`CHANGELOG.md`](CHANGELOG.md) for what's new and known issues.

No license has been chosen yet, so all rights are reserved for now. See [`LICENSE`](LICENSE). Kingdom Rush is a trademark of its owners. This project is not affiliated with them.

# Pickpocket Tracker (WoW Forever)

A lightweight rogue addon for **World of Warcraft: Forever** (Interface 16001).

- Gold circle on the nameplate of every mob you've pickpocketed, cleared after 8 minutes
- Two-line gold banner: Raw (coin), Sellables (looted items, each valued at whichever pays more: its AH price after the 5% cut via Auctionator or TSM, or its vendor price), Total, gold from your current instance, elapsed time and gold per hour, with Start/Pause and Reset buttons
- Click the banner to open the stats window; hover it for a full breakdown of the session, current run and lifetime BRD total
- Optional auto start/pause: tracking starts when you enter a dungeon and pauses when you leave
- Rogues: right-click a locked box in your bags, or in the trade window's "Will not be traded" slot, to cast Pick Lock on it (out of combat)
- Settings in the game's own **Options → AddOns → Pickpocket Tracker** (`/ppt config`)
- **Scan coffer item prices** button (with Auctionator, at the AH): searches every item your coffers have dropped so AH values and break-even prices are current
- Stats window (`/ppt window` or click the minimap button):
  - **Coffers:** Relic Coffer and Dark Coffer averages and the break-even key price (vendoring or selling on the AH)
  - **BRD Runs:** average gold, time, gold/hour and coffers per Blackrock Depths run, best run, recent runs
  - **Overview & Settings:** lifetime totals (Blackrock Depths only) and toggles for the banner, auto tracking, nameplate circles and minimap button

## Install

**WowUp (recommended):** *Get Addons → Install from URL* and paste
`https://github.com/BenjaminSlate-cloud/Pickpocket-Tracker`. WowUp installs the
`-forever.zip` from the latest release and offers updates when a new one is published.

**Manual:** download `PickpocketTracker-vX.Y-forever.zip` from the latest release and
copy the `PickpocketTracker` folder into:

```
World of Warcraft/_forever_/Interface/AddOns/
```

Releases are built by `.github/workflows/release.yml` whenever the `## Version:` line in
`PickpocketTracker.toc` changes. Every push is checked with [luacheck](https://github.com/lunarmodules/luacheck)
first (settings in `.luacheckrc`), and a release is only published if the check passes.

## Commands

`/ppt` and `/pickpocket` both work. Type either on its own for this list in game.

| Command | What it does |
|---|---|
| **Banner** | |
| `/ppt start`, `/ppt pause` | Start or pause tracking |
| `/ppt gold` | Reset the banner: Raw, Sellables, Time and GPH (runs and lifetime totals are kept) |
| `/ppt show`, `/ppt hide` | Show or hide the banner |
| **Windows** | |
| `/ppt window` | Open the stats window |
| `/ppt config` | Open Options > AddOns > Pickpocket Tracker |
| `/ppt coffer`, `/ppt runs` | Open the stats window on that tab |
| `/ppt coffer report` | Print coffer stats to chat |
| `/ppt scan` | Search the AH for coffer item prices with Auctionator (AH must be open) |
| **Runs** | |
| `/ppt runs new` | Save the current run and start a new one |
| `/ppt runs gap <minutes>` | Minutes away before a new run starts automatically (default 30) |
| `/ppt runs ask <minutes>` | Minutes without a new BRD run before entering BRD asks (default 25) |
| **Pickpocket marks** | |
| `/ppt marks` | Clear pickpocket marks |
| `/ppt reset` | Clear pickpocket marks and reset the banner |
| **Clearing saved data** | |
| `/ppt coffer reset` | Clear coffer stats |
| `/ppt coffer merge` | Move unidentified containers into Relic Coffer stats |
| `/ppt runs reset` | Clear run history and restart the current run |
| `/ppt lifetime reset` | Clear lifetime totals (these only count Blackrock Depths) |
| **Troubleshooting** | |
| `/ppt debug` | Turn debug messages on or off |

**Minimap button:** click to open the stats window, right-click to show or hide the banner, drag to move. Data can only be reset with the commands above.

**How runs are counted:** a run is one copy of an instance. A new run starts when the game says "<instance> has been reset." and you enter again, when you enter a different instance, when you come back after more than 30 minutes away (logged-off time counts), or with `/ppt runs new`. If none of those happened and your current BRD run started 25+ minutes ago, entering BRD shows a popup asking whether this is a new run.

**How gold is counted:** coin goes to Raw. Each looted item goes to Sellables at whichever pays more: its AH price minus the AH's 5% cut (when Auctionator or TSM has a price), or its vendor price. Gold received while a vendor or mailbox is open is skipped, since those items were already counted when looted.

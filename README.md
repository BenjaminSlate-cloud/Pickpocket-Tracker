# Pickpocket Tracker (WoW Forever)

A lightweight rogue addon for **World of Warcraft: Forever** (Interface 16001).

- Gold circle on the nameplate of every mob you've pickpocketed, cleared after 8 minutes
- Two-line gold banner: Raw coin, Vendor (items valued at vendor price), AH (items valued at auction price via Auctionator or TSM), gold per hour (with Start/Pause), and gold from your most recent instance run
- Stats & settings window (`/ppt window` or click the minimap button):
  - **Coffers:** Relic Coffer and Dark Coffer averages, break-even key price, and profit at your key price
  - **BRD Runs:** average gold, time, gold/hour and coffers per Blackrock Depths run, best run, recent runs
  - **Overview & Settings:** lifetime totals and toggles for the banner, nameplate circles and minimap button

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
`PickpocketTracker.toc` changes.

## Commands

| Command | What it does |
|---|---|
| `/ppt start` / `/ppt pause` | Start or pause gold-per-hour tracking |
| `/ppt reset` | Reset pickpocket marks and the gold session |
| `/ppt show` / `/ppt hide` | Show or hide the gold banner |
| `/ppt marks` | Reset pickpocket marks only |
| `/ppt gold` | Reset the gold session only |
| `/ppt window` | Open the stats & settings window |
| `/ppt coffer` | Open the window on the Coffers tab |
| `/ppt coffer <price>` | Set the Relic Coffer Key price (e.g. `2g50s` or `2.5`) |
| `/ppt coffer report` | Print coffer stats to chat |
| `/ppt runs` | Open the window on the BRD Runs tab |
| `/ppt coffer reset` | Clear coffer stats |
| `/ppt coffer merge` | Move Unidentified BRD containers into Relic Coffer stats |
| `/ppt runs reset` | Clear run history |
| `/ppt lifetime reset` | Reset lifetime totals |
| `/ppt debug` | Toggle debug messages |

**Minimap button:** click opens the stats & settings window, right-click shows/hides the banner, drag to move. Data can only be reset with the commands above.

**How gold is counted:** coin goes to Raw. Each looted item goes to AH at its auction price if Auctionator or TSM has one higher than its vendor price, otherwise to Vendor at vendor price. Gold received while a vendor or mailbox is open is skipped, since those items were already counted when looted.

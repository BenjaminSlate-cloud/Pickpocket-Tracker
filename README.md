# Pickpocket Tracker (WoW Forever)

A lightweight rogue addon for **World of Warcraft: Forever** (Interface 16001).

- Gold circle on the nameplate of every mob you've pickpocketed, cleared after 8 minutes
- Two-line gold banner: Raw coin, Vendor (items valued at vendor price), AH (items valued at auction price via Auctionator or TSM), gold per hour (with Start/Pause), and gold from your most recent instance run
- Relic Coffer (BRD) panel with averages per coffer, break-even price for Relic Coffer Keys, and profit at your key price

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
| `/ppt reset` | Reset all data (pickpocket marks and gold) |
| `/ppt show` / `/ppt hide` | Show or hide the gold banner |
| `/ppt marks` | Reset pickpocket marks only |
| `/ppt gold` | Reset the gold session only |
| `/ppt coffer` | Show/hide the Relic Coffer panel |
| `/ppt coffer <price>` | Set the key price (e.g. `2g50s` or `2.5`) and open the panel |
| `/ppt coffer report` | Print Relic Coffer stats to chat |
| `/ppt coffer reset` | Clear Relic Coffer stats |
| `/ppt debug` | Toggle debug messages |

**Minimap button:** click resets marks, Shift-click resets gold, Ctrl-click shows/hides the Relic Coffer panel, right-click shows/hides the banner, drag to move.

**How gold is counted:** coin goes to Raw. Each looted item goes to AH at its auction price if Auctionator or TSM has one higher than its vendor price, otherwise to Vendor at vendor price. Gold received while a vendor or mailbox is open is skipped, since those items were already counted when looted.

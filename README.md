# Pickpocket Tracker (WoW Forever)

A lightweight rogue addon for **World of Warcraft: Forever** (Interface 16001).

- Gold circle on the nameplate of every mob you've pickpocketed, cleared after 8 minutes
- Two-line gold banner: Raw coin, vendor value of looted items, gold per hour (with Start/Pause), and gold from your most recent instance run
- Relic Coffer (BRD) stats with a break-even price for Relic Coffer Keys

## Install

Download the zip from the latest release (or *Code → Download ZIP*) and copy the
`PickpocketTracker` folder into:

```
World of Warcraft/_forever_/Interface/AddOns/
```

## Commands

| Command | What it does |
|---|---|
| `/ppt start` / `/ppt pause` | Start or pause gold-per-hour tracking |
| `/ppt reset` | Reset all data (pickpocket marks and gold) |
| `/ppt show` / `/ppt hide` | Show or hide the gold banner |
| `/ppt marks` | Reset pickpocket marks only |
| `/ppt gold` | Reset the gold session only |
| `/ppt coffer [price]` | Relic Coffer averages; add a key price (e.g. `2g50s` or `2.5`) to see profit per coffer |
| `/ppt coffer reset` | Clear Relic Coffer stats |
| `/ppt debug` | Toggle debug messages |

**Minimap button:** click resets marks, Shift-click resets gold, right-click shows/hides the banner, drag to move.

# LevelLedger

A World of Warcraft Forever addon that keeps a ledger of every level, on every character. For each level it records:
- how long the level took,
- XP gained and XP per hour,
- kills, quests and deaths,
- gold earned and spent, and where it came from and went,
- **reputation gained with each faction, and rep per hour**.

The same numbers are kept **per zone** and **per play session**. A live panel shows how this session is going. The window is laid out like AutoBiographer's Statistics page, built around levels and gold.

## Time per level

Time comes from the game's own `/played` timer: the server's count of time spent at your current level. That makes it exact. It also covers time spent at your current level before you installed the addon.

The addon asks for `/played` quietly at login and after every level-up, so you won't see the usual chat lines. Time is saved every 30 seconds and again at logout. **Nothing resets when you log out.**

## The window

Type `/ledger`. You can drag the window to move it and use the corner grip to resize it. It remembers its size and position.

**Toolbar**
- **Search** filters the rows as you type: a level number, a zone name or a date.
- **View** switches between **Levels**, **Zones**, **Sessions**, **Reputation** and **Gold sources**.
- **Level filter** offers All levels, Current level, Last 5, Last 10, or a Custom range with from/to boxes. It applies to every view.
- **Character** shows any character's ledger. Data is shared account-wide, so you don't have to log in to see an alt.
- **Share** posts a level or session summary to party, raid or guild, or puts it in your chat box to edit first. Click a level row first to share that level.
- **Options** has these settings:
  - level-up summary in chat,
  - coin icons or letters,
  - show copper,
  - reset the window's size and position,
  - re-sync `/played`,
  - forget a character's data.

**The live panel** shows:
- your level, XP progress and time played this level,
- the zone you're in,
- this session's length, XP, XP/hr, gold and kills,
- an estimate of time to your next level,
- this session's top 3 reputation gains, each with its rep/hour.

**The table**
- Click a red column header to sort by it. Click it again to reverse the order.
- Hover a header for what it measures, or a row for a quick breakdown.
- A pinned **Total** row adds up the rows shown. Its XP/hour is the combined rate, not a sum of the rates.
- The footer shows how many rows match. **Clear filters** resets the search and level filter.

| View | Columns |
|---|---|
| **Levels** | Level, Played, XP Gained, XP/hour, Money Gained, Money Lost, Money Net, Kills, Quests, Deaths |
| **Zones** | Zone, Time, XP Gained, XP/hour, Money Gained / Lost / Net, Kills, Quests, Deaths |
| **Sessions** | Date, Length, XP Gained, XP/hour, Money Gained / Lost / Net, Kills, Quests, Levels |
| **Reputation** | Faction, Standing, Progress, Rep Gained, Rep/hour, Time Earning, Next Standing |
| **Gold sources** | Source, Money Gained, % of Gained, Money Lost, % of Lost, Money Net |

In the Levels view, click a level to open its full breakdown:
- when it started and finished,
- quest, kill and other XP,
- every gold source,
- the zones where you spent the most time.

Click the panel to close it.

### Reputation

The Reputation view has one row per faction, so it stays tidy however many factions you've earned rep with. Sort it by Rep/hour to see which grind pays best, or search for a faction by name.

- **Rep/hour** counts only the time you spent earning that faction's rep: the time between gains less than 5 minutes apart. Flying, AFK and working on something else don't drag the rate down. A single one-off gain, like one quest turn-in, has no earning time, so its rate shows `-`.
- **Standing** and **Progress** come from your reputation panel. **Next Standing** estimates how long until you reach it at your current pace.
- Hover a faction to see gained versus lost and which zones the rep came from.
- Level rows and the level detail panel also list the rep you earned at that level.
- Session tooltips list each session's rep gains and rates.

### Markers

- **+** is the level you're on now.
- **\*** is a partial recording: the level you were on when you installed LevelLedger. Its time played is exact, but XP and gold only count from install, so its XP/hour uses only the time since install.

## Where gold comes from

The addon works out the source from whatever window was open when your gold changed:

| Earned from | Spent on |
|---|---|
| Looted | Bought from vendors |
| Quest rewards | Repairs |
| Sold to vendors | Training |
| Mail & AH sales | Flights |
| Trades | AH deposits & bids |
| Other income | Postage & COD, Trades, Other spending |

## Sessions

- A `/reload` or a relog within 5 minutes continues the same session instead of starting a new one.
- The session you're in now is listed at the top.
- The last 200 sessions are kept.

## Commands

| Command | What it does |
|---|---|
| `/ledger` | Open or close the window |
| `/ledger levels`, `zones`, `sessions`, `rep`, `gold` | Open straight to that view |
| `/ledger xp` | XP and XP/hr this session, and time to next level, in chat |
| `/ledger level` | Current level so far, in chat |
| `/ledger played` | Show `/played` normally and re-sync the timer |

`/levelledger` works too.

## Notes

- Zones and per-session kills are tracked from version 1.1 on, and reputation from 1.2 on. Earlier levels show no zone or rep rows.
- Levels from before you installed the addon have no record.

## Install

Copy the `LevelLedger` folder into `World of Warcraft\_forever_\Interface\AddOns\`, then `/reload` (or fully restart the game if it's a new install). Saved data is kept in `LevelLedgerDB`, and updating keeps it.

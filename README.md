# autotrade

An Ashita v4 addon for trading between your own characters (main ↔ alt).

Load it on the **alt**. When a character on its list trades the alt:

- the alt **accepts the trade** automatically
- when you press **OK** on your main, the alt **presses OK** too

The alt ignores trades from anyone not on its list.

## Install

1. Copy the `autotrade` folder into `addons/` in your Ashita folder, so you have `addons/autotrade/autotrade.lua`.
2. On the alt, run:

```
/addon load autotrade
/autotrade add YourMainName
```

The list is saved per character, so you only add your main once. If you want the addon to load every time, add `/addon load autotrade` to the alt's startup script.

## Commands

| Command | What it does |
| --- | --- |
| `/autotrade add <name>` | Auto-trade with this character |
| `/autotrade remove <name>` | Stop auto-trading with this character |
| `/autotrade list` | Show whether it's on and who's on the list |
| `/autotrade on` / `off` | Turn auto-trading on or off |

`/at` is a shortcut for `/autotrade`.

## Notes

- If you change the items on your main after the alt has confirmed, the game clears both OKs as usual. Press OK again and the alt will confirm again.
- Only add characters you own. The alt will confirm any trade those characters offer.

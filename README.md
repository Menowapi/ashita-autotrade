# autotrade

An Ashita v4 addon for trading between your own characters (main ↔ alt).

Load it on **both** characters (on the same PC) and add each other as partners. Then:

- **Trade icon:** click it on your main and a trade with your alt opens on both screens. It trades your current target if that's a partner, otherwise the closest partner. It's greyed out when no partner is in trade range. Drag it to move it, and right-click it for options.
- **Auto-accept:** when a partner trades you, the trade is accepted for you. When your partner presses **OK**, you press OK too. On trades you start with the icon, you always press OK yourself.

Trades from anyone not on the list are left alone.

## Install

1. Download `autotrade-v1.1.zip` from [Releases](https://github.com/Menowapi/ashita-autotrade/releases) and extract it into `addons/` in your Ashita folder, so you have `addons/autotrade/autotrade.lua` and `addons/autotrade/images/trade.png`.
2. On the alt, run:

```
/addon load autotrade
/autotrade add YourMainName
```

3. On the main, load it too and add the alt (`/autotrade add YourAltName`) so the trade icon knows who to trade.

The list is saved per character, so you only add each name once. If you want the addon to load every time, add `/addon load autotrade` to each character's startup script.

## Commands

| Command | What it does |
| --- | --- |
| `/autotrade` | Open the options window (Options, Help, GitHub tabs) |
| `/autotrade trade` | Trade your partner, same as clicking the icon (works in macros) |
| `/autotrade icon` | Show or hide the trade icon |
| `/autotrade tutorial` | Show the first-run tutorial again |
| `/autotrade add <name>` | Auto-trade with this character |
| `/autotrade remove <name>` | Stop auto-trading with this character |
| `/autotrade list` | Show whether it's on and who's on the list |
| `/autotrade on` / `off` | Turn auto-trading on or off |

`/at` is a shortcut for `/autotrade`.

## Notes

- If you change the items on your main after the alt has confirmed, the game clears both OKs as usual. Press OK again and the alt will confirm again.
- Only add characters you own. The alt will confirm any trade those characters offer.
- The first time you load it on a character, a short tutorial walks you through setup.

## Credits

The backgrounds are FFXI in-game screenshots. The tutorial's moogle (`images/moogle.png`) is the FFXI Moogle render from [BG-Wiki](https://www.bg-wiki.com/ffxi/File:Moogle.png). Final Fantasy XI and its art belong to Square Enix.

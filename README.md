# Hours of Twilight Market (HoTMarket)

A player-to-player marketplace for **The Hour of Twilight** (WoW 3.3.5, interface 30300).
Players post offers, browse what everyone else is offering, and trade directly. There are no
auctions and no gold fees. Each offer says what the seller wants in return, such as a number of
Shards, Gemstones, a Catalyst, an Orb, or a specific artifact.

The window uses the Hour of Twilight "HOT MARKET" skin, with two tabs: **Browse** and **My Offer**.
<img width="1406" height="815" alt="image" src="https://github.com/user-attachments/assets/cd543999-7ad6-44a8-9e80-a1a29f2c2e3b" />
---

## Installation

1. Unzip so the folder is `World of Warcraft/Interface/AddOns/HoTMarket/`.
   The folder must contain `HoTMarket.toc`, `HoTMarket.lua` and an `art/` folder.
2. Restart the game, or `/reload` if you are already logged in.
3. Make sure **HoTMarket** is ticked on the AddOns screen at character select.

Open the market with the **coin button on the minimap**, `/hotm`, or a key binding
(Key Bindings → *Hours of Twilight Market*).

Everyone who wants to see or post offers needs the addon installed.

---

## Browsing offers (Browse tab)

The left panel filters the list. Click a section header to collapse it.

| Section | Filters |
|---|---|
| **Search** | Item or seller name; seller status (Any / Online) |
| **Type Filters** | Category; minimum rarity |
| **Item Filters** | Minimum item level; stat text (for example `crit` or `spell power`) |
| **Trade Filters** | Currency; min and max price; how recently listed; hide my own offers |

**SEARCH** re-requests listings from other players. **CLEAR** resets every filter.

The search box also matches the artifact a seller *wants*. Shift-click an artifact you own and
you will see every offer asking for it.

Each result card shows the offered item (icon, rarity, item level, type), an arrow, and what the
seller wants in return, then the seller's status and a **Whisper** button (**Edit** on your own offers). **Best price** marks the cheapest of competing offers. Use **Sort** to order
by lowest price, highest price, item name, or recently listed.

### Mouse shortcuts on a result card

| Action | Result |
|---|---|
| Hover | Full item tooltip with stats, plus the stack total and the seller's note |
| Hover the wanted artifact | Tooltip for that artifact |
| Left-click **Whisper** | Whispers the seller to buy |
| Shift-click | Links the item to chat, or searches it if the chat box is closed |
| Right-click | Searches for similar items |
| Ctrl-click | Previews the item in the dressing room |
| Alt-click | Opens a whisper to the seller |

---

## Selling (My Offer tab)

### Creating an offer

1. **Offered item:** drop an item on the ornate slot, or shift-click it from your bags or chat.
   Right-click the slot to clear it.
2. **Wanted in return:** type an amount and pick a currency from the dropdown.
3. **Price check:** the box below shows how many others offer the same item for that currency,
   plus the lowest and median price. **Undercut lowest** fills in one less than the lowest.
4. **Quantity:** how many you are offering. **Max** uses your whole tradable stack.
5. **Note (optional):** up to 40 characters.
6. **POST OFFER.** If you already have an offer for that item, the button reads **UPDATE OFFER**.

### Asking for an artifact

Choose **Artifacts** from the currency dropdown. A slot appears; shift-click the artifact you want
(from chat, your bags, or the Browse tab) or drag it onto the slot. The amount box becomes how
many of that artifact you want (1 to 99; blank means 1).

- Click either slot to choose where your next shift-click goes. The one that is waiting glows.
- Right-click the artifact slot to clear it.
- You can't ask for the item you're offering.
- Items that bind on pickup are refused as wanted artifacts, because they can never be traded.

### Rules for offered items

- **Only unbound items can be listed.** Soulbound, "binds when picked up", quest and
  account-bound items are refused. Items that bind when equipped or used are allowed.
- You can list up to **20** offers at a time.
- An offer is removed automatically, within a few seconds, if the item leaves your bags or becomes soulbound.
- Offers belong to the character that posted them. Logging in on an alt leaves them saved and hidden until you return.

### My Active Offers

Each of your offers shows its status:

- **Lowest price**: nobody is cheaper.
- **Undercut**: someone else has a lower price.
- **Only seller**: no one else is offering that item.

It also shows the quantity listed and how many you still have tradable. **Edit Offer** loads
the offer back into the form; **Delete Offer** removes it (click twice to confirm).

### When a buyer contacts you

A small panel appears at the left of your screen (up to 5 at once) with **Invite**, **Trade**,
**Reply**, **Sold** (reduces the quantity by one, and removes the offer when it reaches zero) and
**X** (dismiss).
<img width="531" height="37" alt="image" src="https://github.com/user-attachments/assets/a45e36ff-0263-4517-a966-7704565ae6fc" />
<img width="423" height="77" alt="image" src="https://github.com/user-attachments/assets/d1020d3e-ded9-4ca4-bccc-be661de93fbe" />


---

## Currencies

| Code | Currency |
|---|---|
| `scu` `sex` `sma` `sfa` | Curios, Exceptional, Majestic, Fabled **Shard** |
| `cur` `exc` `maj` `fab` | Curios, Exceptional, Majestic, Fabled **Gemstone** |
| `fac` | Catalyst of Faceless |
| `unm` | Orb of Unmaking |
| `art` | **Artifact** (a specific item) |

Gold is no longer a selling currency. Old gold offers from other players still show in Browse.

Currency icons come from the real item when it is in your bags. To point a currency at a specific
item, run `/hotm setcurrency <code>` and shift-click the item.

---

## Commands

| Command | What it does |
|---|---|
| `/hotm` or `/market` | Open or close the window |
| `/hotm sell` | Open the My Offer tab |
| `/hotm <text>` | Open Browse and search for `<text>` |
| `/hotm clear` | Reset all filters |
| `/hotm refresh` | Ask other players to resend their listings (30-second cooldown) |
| `/hotm status` | Show listings known, sellers, channel number, and network message counts |
| `/hotm currencies` | List currency codes and whether each is linked to an item |
| `/hotm setcurrency <code> [item]` | Link a currency to a real item (shift-click the item) |
| `/hotm scale <0.5-1.5>` | Change window size |
| `/hotm help` | Print this list in chat |

Minimap button: **left-click** toggles the window, **right-click** opens My Offer.
The window closes with **Esc**. Drag the minimap button to move it.

---

## How it works

- Offers are shared over a hidden chat channel named `HoTMarket`. You won't see it in your chat
  windows, and no server-side database is involved.
- Every client keeps what it hears. Sellers re-broadcast their offers every **4 minutes** (give or take 20 seconds) while online.
- An offer disappears if its seller hasn't been heard from for **10 minutes**, so listings expire
  when a player logs off. A seller counts as *Online* if heard in the last **5 minutes**.
- The list only knows what has been broadcast since you logged in. Press **SEARCH** or
  `/hotm refresh` to ask others to resend; other players answer within about ten seconds.
- Messages are rate-limited to one per 1.3 seconds per player, and a single seller can show at most 30 offers.
- When someone searches or logs in, they ask everyone to resend. Each seller answers with **one**
  batch per 90 seconds at most, however many requests arrive, and identical messages are never queued twice.
  This keeps traffic flat when many players are online.
- Whispering a seller has a 10-second cooldown to prevent spam.
- The addon never moves items or gold. Every trade is made by you with the normal trade window.

### Compatibility

Players on older versions of the addon still see normal offers. They don't see artifact offers,
because older versions ignore currencies they don't know.

---

## Settings

The top of `HoTMarket.lua` holds a few constants you can edit:

| Constant | Default | Meaning |
|---|---|---|
| `MAX_MINE` | 20 | Offers per player |
| `HEARTBEAT` | 240 | Seconds between re-broadcasts |
| `EXPIRE` | 600 | Seconds before a silent seller's offers expire |
| `MAX_PER_SELLER` | 30 | Offers accepted from any one seller |
| `QUERY_COOLDOWN` | 90 | Seconds between full re-sends in answer to other players' requests |
| `QUEUE_CAP` | 200 | Outgoing messages held at once |
| `ARTIFACT_MIN_QUALITY` | 0 | Minimum rarity allowed for a wanted artifact. `0` allows any item; set `6` to allow only Artifact-quality (gold) items |

Saved data (your offers, linked currency items, window scale) is stored in
`WTF/Account/<name>/SavedVariables/HoTMarket.lua` as `HoTMarketDB`.

---

## Capacity and testing

The design needs no server and has no player limit of its own. Offers are small chat messages and every
client works through them locally. In testing with simulated clients, 50 sellers with 20 offers each
(1,000 listings) take about 50 ms of CPU to receive and a full list refresh takes a few milliseconds.
Steady traffic is roughly 4 messages per second per client from heartbeats alone, plus replies to
requests (capped as described above).

It depends on the server's custom chat channels working normally. If you plan a large launch, test it
with a handful of players first. Run `/hotm status` on a few clients: it shows the channel number
(or `NOT JOINED`), how many listings and sellers each client has heard, and the message counts.
Everyone should see about the same totals after a few minutes.

## Troubleshooting

- **No offers show up.** Wait a minute or two after login, then press SEARCH or run
  `/hotm refresh`. Other players may take up to 90 seconds to answer. Run `/hotm status` and check the
  channel is joined. Make sure the other players have the addon.
- **Item shows "loading item data...".** The client hasn't cached that item yet. It fills in by
  itself after a moment.
- **"Soulbound" message when listing.** The item is bound to you, or binds on pickup. Only
  tradable items can be listed.
- **Window too big or small.** Use `/hotm scale 0.8` (any value from 0.5 to 1.5).
- **Textures missing.** Check that the `art/` folder was unzipped inside `Interface/AddOns/HoTMarket/`.

---

## Files

```
HoTMarket/
  HoTMarket.toc    addon manifest
  HoTMarket.lua    all code (UI, filters, network, trade panel)
  Bindings.xml     the key binding
  README.md        this file
  art/             skin textures (edge_*, fill_*, rule, glow, dot, diamond), window tiles, arrows, chevrons, close button, item-slot frame, currency icons
```

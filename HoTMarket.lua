--[[
  Hours of Twilight Market  (HoTMarket) v3  -  WoW 3.3.5
  PoE-trade-site-style player marketplace.

  Network: listings travel over a hidden chat channel ("HoTMarket"); every client
  caches what it hears; listings re-broadcast periodically and expire when a seller
  goes offline. (Protocol unchanged, so older versions still interoperate.)

  v3 UI: dark flat theme, collapsible filter sections, result "cards" with item
  details / price icons / seller status / Whisper button, sort + listing-age filters,
  and a two-column Sell tab (create listing + your listings with undercut warnings).
]]

local CHANNEL        = "HoTMarket"
local PREFIX         = "HOTM~"
local HEARTBEAT      = 240
local EXPIRE         = 600
local ACTIVE_WINDOW  = 300
local SEND_GAP       = 1.3
local MAX_MINE       = 20
local MAX_PER_SELLER = 30
local MAX_NOTIFY     = 5
local BUY_COOLDOWN   = 10
local QUERY_COOLDOWN = 90      -- at most one full re-broadcast of your offers per this many seconds
local QUEUE_CAP      = 200     -- outgoing messages held at once

local db, me
local Market = {}                 -- [key] = {seller, link, price, qty, note, seen, first}
local UI = {}
local F = { sort = "price_asc", rarity = 0, name = "", stat = "", budget = 0 }

---------------------------------------------------------------------------
-- Utilities
---------------------------------------------------------------------------
local timers, queue, lastSend = {}, {}, 0
local NetStats = { recv = 0, sent = 0, since = GetTime() }   -- for /hotm status
local dirty, lastRefresh = false, 0
local DoRefresh

local function After(sec, fn) tinsert(timers, { t = GetTime() + sec, fn = fn }) end
-- outgoing messages: identical ones already waiting are dropped, and the queue is capped so a
-- burst of requests can never build up a backlog
local function Send(payload)
    for i = 1, #queue do if queue[i] == payload then return end end
    if #queue >= QUEUE_CAP then
        local dropped
        for i = 1, #queue do
            if queue[i]:sub(#PREFIX + 1, #PREFIX + 2) == "L~" then tremove(queue, i); dropped = true; break end
        end
        if not dropped then tremove(queue, 1) end
    end
    tinsert(queue, payload)
end
local function Refresh() dirty = true end

local function ItemString(link) return link and link:match("|H(item:[^|]+)|h") end
local function ItemName(link)   return link and link:match("%[(.-)%]") or "?" end
local function MakeKey(seller, link) return seller .. ":" .. (ItemString(link) or "?") end

-- cut to at most n bytes without splitting a UTF-8 character (accents, Cyrillic, etc.)
local function Utf8Cut(str, n)
    if #str <= n then return str end
    while n > 0 do
        local b = str:byte(n + 1)
        if b < 128 or b >= 192 then break end
        n = n - 1
    end
    return str:sub(1, n)
end
-- "~" separates protocol fields; a stray "|" is an invalid escape code that makes chat reject the message
local function CleanNote(note)
    return Utf8Cut((note or ""):gsub("[~|%c]", ""), 40)
end

local RCOLORS = { ["9d9d9d"] = 0, ["ffffff"] = 1, ["1eff00"] = 2, ["0070dd"] = 3,
                  ["a335ee"] = 4, ["ff8000"] = 5, ["e6cc80"] = 6 }
local function LinkRarity(link)
    local c = link:match("^|c%x%x(%x%x%x%x%x%x)")
    return c and RCOLORS[strlower(c)] or 1
end
local function RarityRGB(r)
    local c = ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[r]
    if c then return c.r, c.g, c.b end
    return 1, 1, 1
end

local GI = "|TInterface\\MoneyFrame\\UI-GoldIcon:12:12:2:0|t"
local SI = "|TInterface\\MoneyFrame\\UI-SilverIcon:12:12:2:0|t"
local CI = "|TInterface\\MoneyFrame\\UI-CopperIcon:12:12:2:0|t"

local function Money(c)
    c = c or 0
    local g, s, cc = floor(c / 10000), floor((c % 10000) / 100), c % 100
    local out = {}
    if g > 0 then tinsert(out, g .. GI) end
    if s > 0 then tinsert(out, s .. SI) end
    if cc > 0 or #out == 0 then tinsert(out, cc .. CI) end
    return table.concat(out, " ")
end

local function PlainMoney(c)
    c = c or 0
    local g, s, cc = floor(c / 10000), floor((c % 10000) / 100), c % 100
    local out = {}
    if g > 0 then tinsert(out, g .. "g") end
    if s > 0 then tinsert(out, s .. "s") end
    if cc > 0 or #out == 0 then tinsert(out, cc .. "c") end
    return table.concat(out, " ")
end

local function ParsePrice(str)
    str = strlower(strtrim(str or ""))
    if str == "" then return nil end
    local total, found = 0, false
    for num, unit in str:gmatch("(%d+%.?%d*)%s*([gsc]?)") do
        local n = tonumber(num)
        if n then
            found = true
            if unit == "s" then total = total + n * 100
            elseif unit == "c" then total = total + n
            else total = total + n * 10000 end
        end
    end
    if not found then return nil end
    total = floor(total)
    if total <= 0 then return nil end
    return total
end

local function Ago(sec)
    sec = max(0, floor(sec))
    if sec < 60 then return "just now" end
    if sec < 3600 then return floor(sec / 60) .. "m ago" end
    if sec < 86400 then return floor(sec / 3600) .. "h ago" end
    return floor(sec / 86400) .. "d ago"
end

local function Say(msg) DEFAULT_CHAT_FRAME:AddMessage("|cffc9a24a[HoT Market]|r " .. msg) end

local function ChatBoxFocused()
    for i = 1, NUM_CHAT_WINDOWS do
        local eb = _G["ChatFrame" .. i .. "EditBox"]
        if eb and eb:IsShown() and eb:HasFocus() then return true end
    end
    return false
end

---------------------------------------------------------------------------
-- Currencies  (edit names / aliases here if your server's items are named differently)
---------------------------------------------------------------------------
-- An item can be asked for in return: pick "Artifact" and shift-click the one you want.
-- 0 allows any item; set to 6 to only allow Artifact-quality (gold coloured) items.
local ARTIFACT_MIN_QUALITY = 0

local CURRENCIES = {
    { code = "g",   name = "Gold", short = "Gold", abbr = "Gold" },   -- legacy: still shown in Browse, no longer sellable
    -- Shards
    { code = "scu", name = "Curios Shard",      short = "Curios Shard",      abbr = "Cur. Shard",
      names = { "Curios Shard", "Curious Shard" },  icon = "Interface\\Icons\\INV_Enchant_ShardGlowingSmall" },
    { code = "sex", name = "Exceptional Shard", short = "Exceptional Shard", abbr = "Exc. Shard",
      names = { "Exceptional Shard" },              icon = "Interface\\Icons\\INV_Enchant_ShardBrilliantSmall" },
    { code = "sma", name = "Majestic Shard",    short = "Majestic Shard",    abbr = "Maj. Shard",
      names = { "Majestic Shard" },                 icon = "Interface\\Icons\\INV_Enchant_ShardRadiantSmall" },
    { code = "sfa", name = "Fabled Shard",      short = "Fabled Shard",      abbr = "Fab. Shard",
      names = { "Fabled Shard" },                   icon = "Interface\\Icons\\INV_Enchant_ShardPrismaticSmall" },
    -- Gemstones (codes kept from older versions so existing listings still work)
    { code = "cur", name = "Curios Gemstone",      short = "Curios Gemstone",      abbr = "Cur. Gem",
      names = { "Curios Gemstone", "Curious Gemstone" }, icon = "Interface\\Icons\\INV_Misc_Gem_Emerald_01" },
    { code = "exc", name = "Exceptional Gemstone", short = "Exceptional Gemstone", abbr = "Exc. Gem",
      names = { "Exceptional Gemstone" },           icon = "Interface\\Icons\\INV_Misc_Gem_Sapphire_01" },
    { code = "maj", name = "Majestic Gemstone",    short = "Majestic Gemstone",    abbr = "Maj. Gem",
      names = { "Majestic Gemstone" },              icon = "Interface\\Icons\\INV_Misc_Gem_Amethyst_01" },
    { code = "fab", name = "Fabled Gemstone",      short = "Fabled Gemstone",      abbr = "Fab. Gem",
      names = { "Fabled Gemstone" },                icon = "Interface\\Icons\\INV_Misc_Gem_Ruby_01" },
    -- Catalyst / Orb
    { code = "fac", name = "Catalyst of Faceless", short = "Catalyst of Faceless", abbr = "Catalyst",
      names = { "Catalyst of Faceless", "Catalyst of the Faceless" }, icon = "Interface\\Icons\\INV_Elemental_Mote_Mana" },
    { code = "unm", name = "Orb of Unmaking",      short = "Orb of Unmaking",      abbr = "Orb",
      names = { "Orb of Unmaking" },                icon = "Interface\\Icons\\INV_Misc_Orb_05" },
    -- a specific item (listing carries the wanted item id; "price" is how many of it)
    { code = "art", name = "Artifact", short = "Artifact", abbr = "Artifact",
      icon = "Interface\\Icons\\INV_Misc_Rune_01" },
}

-- The dropdown: 4 categories; hovering one shows the currencies inside it.
local CATEGORIES = {
    { name = "Shards",    codes = { "scu", "sex", "sma", "sfa" } },
    { name = "Gemstones", codes = { "cur", "exc", "maj", "fab" } },
    { name = "Catalyst",  codes = { "fac" } },
    { name = "Orb",       codes = { "unm" } },
    { name = "Artifacts", codes = { "art" } },
}
local CUR_BY_CODE, CUR_ORDER, CUR_OPTS, CUR_FILTER_OPTS = {}, {}, {}, { { label = "Any currency", value = false } }
for i, c in ipairs(CURRENCIES) do
    CUR_BY_CODE[c.code] = c
    CUR_ORDER[c.code] = i
    tinsert(CUR_OPTS, { label = c.short, value = c.code })
    tinsert(CUR_FILTER_OPTS, { label = c.short, value = c.code })
end

local function CurInfo(code) return CUR_BY_CODE[code or "g"] or CUR_BY_CODE.g end
local function CurOrder(code) return CUR_ORDER[code or "g"] or 99 end

local function CurIcon(code)
    local c = CurInfo(code)
    local id = db and db.cur and db.cur[c.code]
    if id then
        local tex = select(10, GetItemInfo(id))
        if tex then return tex end
    end
    return c.icon or "Interface\\Icons\\INV_Misc_QuestionMark"
end

-- amount is copper for gold, a plain count for every other currency
-- the wanted artifact: link, icon (nil until the client has the item cached)
local function WantInfo(id)
    if not id then return nil end
    local _, link, _, _, _, _, _, _, _, tex = GetItemInfo(id)
    return link, tex
end
local function AmountStr(code, amt, want)
    code = code or "g"
    if code == "g" then return Money(amt) end
    if code == "art" then
        local link, tex = WantInfo(want)
        if link then return amt .. "x |T" .. tex .. ":14:14:2:0|t " .. link end
        return amt .. "x |TInterface\\Icons\\INV_Misc_QuestionMark:14:14:2:0|t item #" .. tostring(want)
    end
    return amt .. " |T" .. CurIcon(code) .. ":14:14:2:0|t " .. CurInfo(code).name
end
local function AmountPlain(code, amt, want)
    code = code or "g"
    if code == "g" then return PlainMoney(amt) end
    if code == "art" then return amt .. "x " .. (WantInfo(want) or ("item #" .. tostring(want))) end
    return amt .. " " .. CurInfo(code).name
end
local function PriceInput(code, amt)
    if (code or "g") == "g" then return PlainMoney(amt) end
    return tostring(amt)
end

-- learn each currency's item (for its real icon) by scanning your bags
local function ScanCurrencies()
    if not db then return end
    db.cur = db.cur or {}
    for bag = 0, 4 do
        for slot = 1, GetContainerNumSlots(bag) do
            local link = GetContainerItemLink(bag, slot)
            if link then
                local nm = strlower(link:match("%[(.-)%]") or "")
                for _, c in ipairs(CURRENCIES) do
                    if c.names then
                        for _, n in ipairs(c.names) do
                            if strlower(n) == nm then
                                local id = tonumber(link:match("item:(%d+)"))
                                if id then db.cur[c.code] = id end
                            end
                        end
                    end
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Item metadata + tooltip text scanning (for filters / card details)
---------------------------------------------------------------------------
local metaCache, tipCache = {}, {}
local scanTip = CreateFrame("GameTooltip", "HoTMarketScanTip", nil, "GameTooltipTemplate")

local function QueryItem(link)
    F.pending = true
    if F.budget > 0 then
        F.budget = F.budget - 1
        scanTip:SetOwner(UIParent, "ANCHOR_NONE")
        scanTip:SetHyperlink(link)
    end
end

local function GetMeta(link)
    local istr = ItemString(link)
    local m = metaCache[istr]
    if m then return m end
    local name, _, rarity, ilvl, _, itype, subtype, _, _, tex = GetItemInfo(link)
    if name then
        m = { rarity = rarity, ilvl = ilvl, itype = itype, subtype = subtype, tex = tex }
        metaCache[istr] = m
        return m
    end
    QueryItem(link)
    return nil
end

local function TipText(link)
    local istr = ItemString(link)
    if tipCache[istr] then return tipCache[istr] end
    if not GetItemInfo(link) then QueryItem(link) return nil end
    scanTip:SetOwner(UIParent, "ANCHOR_NONE")
    scanTip:ClearLines()
    scanTip:SetHyperlink(link)
    local n = scanTip:NumLines()
    if n < 2 then return nil end
    local t = {}
    for i = 1, n do
        local fs = _G["HoTMarketScanTipTextLeft" .. i]
        if fs and fs:GetText() then tinsert(t, fs:GetText()) end
    end
    local s = strlower(table.concat(t, "\n"))
    tipCache[istr] = s
    return s
end

-- Only unbound items may be listed.  We read each bag item's tooltip for a binding line.
local BIND_LINES = {}
for _, k in ipairs({ "ITEM_SOULBOUND", "ITEM_BIND_ON_PICKUP", "ITEM_BIND_QUEST", "ITEM_BIND_TO_ACCOUNT", "ITEM_ACCOUNTBOUND" }) do
    if _G[k] then BIND_LINES[_G[k]] = true end
end
BIND_LINES["Soulbound"] = true; BIND_LINES["Binds when picked up"] = true
BIND_LINES["Quest Item"] = true; BIND_LINES["Binds to account"] = true

local bagCache, bagStale = nil, true
local function ScanBags()
    local t = {}
    for bag = 0, 4 do
        for slot = 1, GetContainerNumSlots(bag) do
            local link = GetContainerItemLink(bag, slot)
            local id = link and tonumber(link:match("item:(%d+)"))
            if id then
                scanTip:SetOwner(UIParent, "ANCHOR_NONE")
                scanTip:ClearLines()
                scanTip:SetBagItem(bag, slot)
                local bound = false
                for i = 1, scanTip:NumLines() do
                    local fs = _G["HoTMarketScanTipTextLeft" .. i]
                    local tx = fs and fs:GetText()
                    if tx and BIND_LINES[tx] then bound = true break end
                end
                if not bound then
                    local _, cnt = GetContainerItemInfo(bag, slot)
                    t[id] = (t[id] or 0) + (cnt or 1)
                end
            end
        end
    end
    return t
end

-- how many of this item you hold that are tradable (not soulbound / account-bound / quest)
local function TradableCount(link)
    if bagStale or not bagCache then bagCache = ScanBags(); bagStale = false end
    local id = link and tonumber(link:match("item:(%d+)"))
    return id and bagCache[id] or 0
end

local function Matches(l)
    local now = GetTime()
    if F.hideMine and l.seller == me then return false end
    if F.activeOnly and l.seller ~= me and now - l.seen > ACTIVE_WINDOW then return false end
    if F.listedWithin and now - (l.first or l.seen) > F.listedWithin then return false end
    if F.curFilter then
        if (l.cur or "g") ~= F.curFilter then return false end
        if F.minPrice and l.price < F.minPrice then return false end
        if F.maxPrice and l.price > F.maxPrice then return false end
    end
    if F.rarity > 0 and LinkRarity(l.link) < F.rarity then return false end
    if F.name ~= "" then
        local hit = strlower(ItemName(l.link)):find(F.name, 1, true) or strlower(l.seller):find(F.name, 1, true)
        if not hit and l.want then
            local wn = GetItemInfo(l.want)
            hit = wn and strlower(wn):find(F.name, 1, true)
        end
        if not hit then return false end
    end
    if F.cat or F.minIlvl then
        local m = GetMeta(l.link)
        if not m then return false end
        if F.cat and m.itype ~= F.cat then return false end
        if F.minIlvl and (m.ilvl or 0) < F.minIlvl then return false end
    end
    if F.stat ~= "" then
        local t = TipText(l.link)
        if not t or not t:find(F.stat, 1, true) then return false end
    end
    return true
end

local function PriceCheck(link, cur, want)
    cur = cur or "g"
    local name, prices = ItemName(link), {}
    for _, l in pairs(Market) do
        if l.seller ~= me and (l.cur or "g") == cur and ItemName(l.link) == name
           and (cur ~= "art" or l.want == want) then tinsert(prices, l.price) end
    end
    if #prices == 0 then return nil end
    table.sort(prices)
    return #prices, prices[1], prices[ceil(#prices / 2)]
end

---------------------------------------------------------------------------
-- Protocol
---------------------------------------------------------------------------
local function EncodeListing(l)
    local note = CleanNote(l.note)
    local cur = l.cur or "g"
    -- non-gold listings send price 0 in the legacy field so older versions ignore them
    local legacy = (cur == "g") and l.price or 0
    local msg = PREFIX .. "L~" .. l.link .. "~" .. legacy .. "~" .. l.qty .. "~" .. note .. "~" .. cur .. "~" .. l.price
    if cur == "art" and l.want then msg = msg .. "~" .. l.want end   -- wanted item id (short, keeps us under 255 chars)
    return msg
end

local lastBroadcast, replyPending = -999, false
local function BroadcastMine()
    lastBroadcast = GetTime()
    for _, l in pairs(db.mine) do Send(EncodeListing(l)) end
end

-- Someone asked for listings.  One scheduled reply answers everybody who asks before it goes out,
-- and we never re-send everything more than once per QUERY_COOLDOWN (heartbeats cover the rest).
local function ScheduleReply()
    if replyPending or not next(db.mine) then return end
    replyPending = true
    local wait = 1 + math.random() * 14
    local since = GetTime() - lastBroadcast
    if since < QUERY_COOLDOWN then wait = max(wait, QUERY_COOLDOWN - since + math.random() * 5) end
    After(wait, function() replyPending = false; BroadcastMine() end)
end

local function CountSeller(seller)
    local n = 0
    for _, l in pairs(Market) do if l.seller == seller then n = n + 1 end end
    return n
end

local function HandleMessage(sender, msg)
    if sender == me then return end
    NetStats.recv = NetStats.recv + 1
    local _, op, a, b, c, d, e, g2, g3 = strsplit("~", msg)
    if op == "L" then
        local link, price, qty, note = a, tonumber(b), tonumber(c), CleanNote(d)
        local cur = (e and e ~= "") and e or "g"
        if not link or not link:match("^|c%x+|Hitem:[%-%d:]+|h%[.-%]|h|r$") then return end
        local want
        if cur ~= "g" then
            if not CUR_BY_CODE[cur] then return end
            price = tonumber(g2)
            if not price or price < 1 or price > 99999 then return end
            if cur == "art" then
                want = tonumber(g3)
                if price > 99 or not want or want < 1 or want > 9999999 then return end
                want = floor(want)
            end
        end
        -- written as "not (in range)" so that "nan" from a broken or hostile client is rejected too
        if not price or not (price > 0 and price <= 2000000000000) then return end
        if not qty or not (qty >= 1) then qty = 1 end
        qty = floor(min(qty, 9999))
        local key = MakeKey(sender, link)
        local old = Market[key]
        if not old and CountSeller(sender) >= MAX_PER_SELLER then return end
        local now = GetTime()
        Market[key] = { seller = sender, link = link, price = floor(price), qty = qty, cur = cur, want = want,
                        note = note, seen = now, first = old and old.first or now, lastWhisper = old and old.lastWhisper }
        Refresh()
    elseif op == "R" then
        if a then Market[MakeKey(sender, a)] = nil; Refresh() end
    elseif op == "Q" then
        ScheduleReply()
    end
end

---------------------------------------------------------------------------
-- Own listings
---------------------------------------------------------------------------
local function AddListing(link, price, qty, note, cur, want)
    if TradableCount(link) == 0 then Say("That item is soulbound or not in your bags, so it can't be listed.") return false end
    local key = MakeKey(me, link)
    if not db.mine[key] then
        local n = 0; for _ in pairs(db.mine) do n = n + 1 end
        if n >= MAX_MINE then Say("You can only have " .. MAX_MINE .. " listings.") return false end
    end
    local now = GetTime()
    local old = db.mine[key]
    local l = { seller = me, link = link, price = price, qty = qty, note = note or "", cur = cur or "g",
                want = (cur == "art") and want or nil, seen = now, first = old and old.first or now }
    db.mine[key] = l
    Market[key] = l
    Send(EncodeListing(l))
    Refresh()
    return true
end

local function RemoveListing(key)
    local l = db.mine[key]
    if not l then return end
    db.mine[key] = nil
    Market[key] = nil
    Send(PREFIX .. "R~" .. l.link)
    Refresh()
end

local function SoldOne(key)
    local l = db.mine[key]
    if not l then return end
    l.qty = l.qty - 1
    if l.qty <= 0 then RemoveListing(key) else Send(EncodeListing(l)); Refresh() end
end

---------------------------------------------------------------------------
-- Hidden channel
---------------------------------------------------------------------------
local function IsOurChannel(name)
    return name and strlower(tostring(name)):find("hotmarket", 1, true)
end
local function ChatFilter(self, event, msg)
    if msg and msg:sub(1, #PREFIX) == PREFIX then return true end
end
local function NoticeFilter(self, event, msg, a2, a3, a4, a5, a6, a7, a8, a9)
    if IsOurChannel(a4) or IsOurChannel(a9) then return true end
end
ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL", ChatFilter)
ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL_NOTICE", NoticeFilter)
ChatFrame_AddMessageEventFilter("CHAT_MSG_CHANNEL_NOTICE_USER", NoticeFilter)

local started = false
local function StartNetwork()
    if started then return end
    started = true
    After(6, function()
        JoinChannelByName(CHANNEL)
        After(3, function()
            for i = 1, NUM_CHAT_WINDOWS do
                local cf = _G["ChatFrame" .. i]
                if cf then ChatFrame_RemoveChannel(cf, CHANNEL) end
            end
            Send(PREFIX .. "Q")
            BroadcastMine()
        end)
    end)
end

---------------------------------------------------------------------------
-- Driver
---------------------------------------------------------------------------
local PruneMine      -- defined below, next to the heartbeat that also uses it
local driver = CreateFrame("Frame")
driver:SetScript("OnUpdate", function()
    local now = GetTime()
    for i = #timers, 1, -1 do
        if now >= timers[i].t then
            local fn = timers[i].fn
            tremove(timers, i)
            fn()
        end
    end
    if #queue > 0 and now - lastSend >= SEND_GAP then
        local id = GetChannelName(CHANNEL)
        if id and id > 0 then
            SendChatMessage(tremove(queue, 1), "CHANNEL", nil, id)
            lastSend = now; NetStats.sent = NetStats.sent + 1
        end
    end
    if F.pending and now - (F.lastPoll or 0) > 1.5 then
        F.lastPoll = now
        F.pending = false
        dirty = true
    end
    if F.bagDirty and now - (F.lastScan or 0) > 5 then
        F.lastScan = now; F.bagDirty = false
        ScanCurrencies(); dirty = true
        if F.ready then PruneMine() end
    end
    if dirty and now - lastRefresh > 0.1 then
        dirty = false
        lastRefresh = now
        if UI.frame and UI.frame:IsShown() and DoRefresh then DoRefresh() end
    end
end)

-- drop offers whose item you no longer hold
function PruneMine()
    if not next(db.mine) then return end
    -- bags can read as empty around loading screens; never treat that as "everything was sold"
    local anything = false
    for bag = 0, 4 do
        for slot = 1, GetContainerNumSlots(bag) do
            if GetContainerItemLink(bag, slot) then anything = true break end
        end
        if anything then break end
    end
    if not anything then return end
    bagStale = true
    for key, l in pairs(db.mine) do
        if TradableCount(l.link) == 0 then
            RemoveListing(key)
            Say("Removed your offer for " .. l.link .. ": it's no longer tradable in your bags.")
        end
    end
end

local function Heartbeat()
    PruneMine()
    BroadcastMine()
    After(HEARTBEAT + math.random(-20, 20), Heartbeat)
end

local function Sweep()
    local now, changed = GetTime(), false
    for key, l in pairs(Market) do
        if l.seller ~= me and now - l.seen > EXPIRE then Market[key] = nil; changed = true end
    end
    if changed then Refresh() end
    After(30, Sweep)
end

local function KeepJoined()
    local id = GetChannelName(CHANNEL)
    if not id or id == 0 then JoinChannelByName(CHANNEL) end
    After(60, KeepJoined)
end

---------------------------------------------------------------------------
-- Flat "PoE trade" widget kit
---------------------------------------------------------------------------
local ART = "Interface\\AddOns\\HoTMarket\\art\\"
local COL = {
    bg      = { 0.02, 0.09, 0.10, 1 },
    panel   = { 0.05, 0.16, 0.18, 1 },
    header  = { 0.05, 0.25, 0.28, 1 },
    card    = { 0.07, 0.20, 0.22, 1 },
    cardHi  = { 0.10, 0.31, 0.34, 1 },
    btn     = { 0.34, 0.23, 0.11, 1 },
    btnPri  = { 0.08, 0.46, 0.51, 1 },
    input   = { 0.025, 0.09, 0.11, 1 },
    border  = { 0.82, 0.64, 0.30 },     -- bronze
    bronze  = { 0.74, 0.56, 0.27 },
    dim     = { 0.19, 0.46, 0.50 },     -- teal edge
    gold    = { 1.00, 0.84, 0.46 },
    cyan    = { 0.40, 0.95, 0.96 },
    cyanDim = { 0.26, 0.72, 0.76 },
}

-- Textured skin.  The textures are white/grey, so the usual backdrop colour calls tint them.
--   edge = bevelled border file and its on-screen size, fill = background shading
local Flat
do
local SKIN = {
    panel = { edge = "edge_panel", size = 14, fill = "mist",       inset = 3 },
    card  = { edge = "edge_soft",  size = 8,  fill = "fill_row",   inset = 1 },
    btn   = { edge = "edge_metal", size = 8,  fill = "fill_btn",   inset = 2 },
    input = { edge = "edge_thin",  size = 9,  fill = "fill_input", inset = 2 },
    small = { edge = "edge_thin",  size = 7,  fill = "fill_input", inset = 1 },
    bar   = { fill = "fill_card", inset = 0 },          -- header strips: shading only
}
for _, k in pairs(SKIN) do
    k.backdrop = {
        bgFile = ART .. k.fill .. ".tga", edgeFile = k.edge and (ART .. k.edge .. ".tga") or nil,
        tile = false, edgeSize = k.size,
        insets = { left = k.inset, right = k.inset, top = k.inset, bottom = k.inset },
    }
end

function Flat(fr, bg, border, kind)
    fr:SetBackdrop(SKIN[kind or "card"].backdrop)
    fr:SetBackdropColor(bg[1], bg[2], bg[3], bg[4] or 1)
    fr:SetBackdropBorderColor(border[1], border[2], border[3], 1)
end

end

-- the client's fantasy face, for headings
function UI.Fancy(fs, size, r, g, b)
    fs:SetFont("Fonts\\MORPHEUS.TTF", size)
    fs:SetShadowOffset(1, -1); fs:SetShadowColor(0, 0, 0, 1)
    if r then fs:SetTextColor(r, g, b) end
end

-- a line that fades out at both ends
function UI.Fade(tex, r, g, b, a)
    tex:SetTexture(ART .. "rule.tga")
    tex:SetVertexColor(r, g, b, a or 1)
end

-- soft additive light that fades in under the mouse
function UI.Glow(fr, r, g, b, strength)
    local t = fr:CreateTexture(nil, "OVERLAY")
    t:SetTexture(ART .. "light.tga"); t:SetBlendMode("ADD"); t:SetVertexColor(r, g, b)
    t:SetPoint("TOPLEFT", 4, -1); t:SetPoint("BOTTOMRIGHT", -4, 1)
    t:SetAlpha(0); t:Hide()
    fr:HookScript("OnEnter", function() UIFrameFadeIn(t, 0.15, t:GetAlpha(), strength) end)
    fr:HookScript("OnLeave", function() UIFrameFadeOut(t, 0.25, t:GetAlpha(), 0) end)
    fr:HookScript("OnHide", function() t:SetAlpha(0) end)
    return t
end

-- three pieces (pointed cap, stretch, pointed cap) so the shape never distorts
function UI.Plaque(fr, h, file, layer)
    local cap, parts = math.floor(h * 0.5 + 0.5), {}
    local coords = { { 0, 0.125 }, { 0.125, 0.875 }, { 0.875, 1 } }
    for i = 1, 3 do
        local t = fr:CreateTexture(nil, layer)
        t:SetTexture(ART .. file .. ".tga")
        t:SetTexCoord(coords[i][1], coords[i][2], 0, 1)
        parts[i] = t
    end
    parts[1]:SetPoint("TOPLEFT"); parts[1]:SetPoint("BOTTOMLEFT"); parts[1]:SetWidth(cap)
    parts[3]:SetPoint("TOPRIGHT"); parts[3]:SetPoint("BOTTOMRIGHT"); parts[3]:SetWidth(cap)
    parts[2]:SetPoint("TOPLEFT", cap, 0); parts[2]:SetPoint("BOTTOMRIGHT", -cap, 0)
    return parts
end
function UI.Tint(parts, r, g, b) for i = 1, 3 do parts[i]:SetVertexColor(r, g, b) end end

local function MakeButton(parent, w, h, text, primary, style)
    local b = CreateFrame("Button", nil, parent)
    b:SetWidth(w); b:SetHeight(h)
    local fontName = (style == "drop" and "GameFontHighlightSmall") or (style == "gold" and "GameFontNormal") or "GameFontNormalSmall"
    b.label = b:CreateFontString(nil, "OVERLAY", fontName)
    b.label:SetPoint("CENTER", 0, 0)
    b.label:SetText(text)
    function b:SetText(t) self.label:SetText(t) end

    if style == "drop" then       -- dropdowns stay as quiet input boxes
        Flat(b, COL.input, COL.dim, "input")
        b:SetScript("OnEnter", function(self) self:SetBackdropBorderColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 1) end)
        b:SetScript("OnLeave", function(self) self:SetBackdropBorderColor(COL.dim[1], COL.dim[2], COL.dim[3], 1) end)
        return b
    end

    local base = (style == "gold" and { 0.74, 0.47, 0.10 }) or (primary and { 0.08, 0.52, 0.58 }) or { 0.36, 0.25, 0.14 }
    local fill = UI.Plaque(b, h, "plaque_fill", "BACKGROUND")
    UI.Plaque(b, h, (primary or style == "gold") and "plaque_rim" or "plaque_rim_dim", "BORDER")
    UI.Tint(fill, base[1], base[2], base[3])
    UI.Fancy(b.label, style == "gold" and 17 or (h >= 22 and 13 or 11), 1, 0.94, 0.74)
    b:SetScript("OnEnter", function() UI.Tint(fill, min(1, base[1] * 1.3), min(1, base[2] * 1.3), min(1, base[3] * 1.3)) end)
    b:SetScript("OnLeave", function() UI.Tint(fill, base[1], base[2], base[3]) end)
    b:SetScript("OnMouseDown", function(self) self.label:SetPoint("CENTER", 0, -1) end)
    b:SetScript("OnMouseUp", function(self) self.label:SetPoint("CENTER", 0, 0) end)
    b:SetScript("PostClick", function() PlaySound("igMainMenuOptionCheckBoxOn") end)
    UI.Glow(b, 1, 0.85, 0.5, 0.45)
    return b
end

local function MakeEdit(parent, w, x, y, numeric)
    local e = CreateFrame("EditBox", nil, parent)
    e:SetWidth(w); e:SetHeight(22)
    e:SetPoint("TOPLEFT", x, y)
    Flat(e, COL.input, COL.dim, "input")
    e:SetFontObject("GameFontHighlight")
    e:SetTextInsets(6, 6, 0, 0)
    e:SetAutoFocus(false)
    if numeric then e:SetNumeric(true) end
    e:SetScript("OnEscapePressed", e.ClearFocus)
    e:SetScript("OnEnterPressed", e.ClearFocus)
    e:SetScript("OnEditFocusGained", function(self)
        self:SetBackdropBorderColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 1)
    end)
    e:SetScript("OnEditFocusLost", function(self)
        self:SetBackdropBorderColor(COL.dim[1], COL.dim[2], COL.dim[3], 1)
    end)
    return e
end

local function Label(parent, text, x, y, font)
    local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontNormalSmall")
    fs:SetPoint("TOPLEFT", x, y)
    fs:SetJustifyH("LEFT")
    fs:SetText(text)
    return fs
end

-- grey hint inside an empty box; hidden while typing or once there is text
local function Placeholder(e, text)
    local fs = e:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    fs:SetPoint("LEFT", 6, 0); fs:SetJustifyH("LEFT"); fs:SetText(text)
    local focused = false
    local function Update() if focused or (e:GetText() or "") ~= "" then fs:Hide() else fs:Show() end end
    e:HookScript("OnTextChanged", Update)
    e:HookScript("OnEditFocusGained", function() focused = true; Update() end)
    e:HookScript("OnEditFocusLost", function() focused = false; Update() end)
    Update()
end

-- click = next option, right-click = previous
local function AddChevron(b)
    b.chev = b:CreateTexture(nil, "OVERLAY")
    b.chev:SetTexture(ART .. "chev_down.tga")
    b.chev:SetWidth(14); b.chev:SetHeight(14); b.chev:SetPoint("RIGHT", -4, 0)
    b.label:ClearAllPoints(); b.label:SetPoint("LEFT", 7, 0); b.label:SetJustifyH("LEFT")
end

-- shrink a button's label font a little if the text would run into the chevron
local function FitLabel(btn, avail)
    local fp, size, flags = btn.label:GetFont()
    if not fp then return end
    btn.baseSize = btn.baseSize or size
    local sz = btn.baseSize
    btn.label:SetFont(fp, sz, flags)
    while btn.label:GetStringWidth() > avail and sz > 7 do
        sz = sz - 1; btn.label:SetFont(fp, sz, flags)
    end
end

-- Dropdown: click the button to open a list of every option, click an option to pick it.
-- opts = { {label=, value=}, ... } (may grow later, e.g. the category list).  API: Reset(), SetValue(v).
local function MakeCycle(parent, x, y, w, opts, onChange)
    local b = MakeButton(parent, w, 22, opts[1].label, false, "drop")
    b:SetPoint("TOPLEFT", x, y)
    AddChevron(b)
    b.opts, b.idx = opts, 1
    FitLabel(b, w - 29)

    local ROW_H = 20
    local menu = CreateFrame("Frame", nil, UIParent)
    menu:SetFrameStrata("FULLSCREEN_DIALOG"); menu:SetFrameLevel(50)
    Flat(menu, COL.panel, COL.border, "panel"); menu:EnableMouse(true); menu:Hide()
    local rows = {}

    local function Display()
        b:SetText(b.opts[b.idx].label)
        FitLabel(b, b:GetWidth() - 29)
    end
    local function Choose(i)
        b.idx = i; Display(); menu:Hide()
        onChange(b.opts[i].value)
    end
    local function Build()
        local n, mw = #b.opts, max(b:GetWidth(), 120)
        menu:SetWidth(mw); menu:SetHeight(n * ROW_H + 4)
        for i = 1, n do
            local r = rows[i]
            if not r then
                r = CreateFrame("Button", nil, menu)
                r:SetHeight(ROW_H); r:SetPoint("TOPLEFT", 2, -2 - (i - 1) * ROW_H)
                r.hl = r:CreateTexture(nil, "BACKGROUND")
                r.hl:SetAllPoints(); r.hl:SetTexture("Interface\\Buttons\\WHITE8X8")
                r.hl:SetVertexColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 0.22); r.hl:Hide()
                r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                r.text:SetPoint("LEFT", 8, 0); r.text:SetJustifyH("LEFT")
                r.mark = r:CreateTexture(nil, "OVERLAY")
                r.mark:SetTexture("Interface\\Buttons\\WHITE8X8")
                r.mark:SetVertexColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 1)
                r.mark:SetWidth(5); r.mark:SetHeight(5); r.mark:SetPoint("RIGHT", -8, 0)
                r:SetScript("OnEnter", function(self) self.hl:Show() end)
                r:SetScript("OnLeave", function(self) self.hl:Hide() end)
                r:SetScript("OnClick", function(self) Choose(self.index) end)
                rows[i] = r
            end
            r:SetWidth(mw - 4)
            r.index = i
            r.text:SetText(b.opts[i].label)
            if i == b.idx then r.mark:Show() else r.mark:Hide() end
            r.hl:Hide()
            r:Show()
        end
        for i = n + 1, #rows do rows[i]:Hide() end
    end

    menu:SetScript("OnUpdate", function()
        if (IsMouseButtonDown("LeftButton") or IsMouseButtonDown("RightButton"))
           and not MouseIsOver(b) and not MouseIsOver(menu) then menu:Hide() end
    end)
    b:SetScript("OnHide", function() menu:Hide() end)
    b:SetScript("OnClick", function()
        if menu:IsShown() then menu:Hide() return end
        Build()
        menu:SetScale(b:GetEffectiveScale() / UIParent:GetEffectiveScale())
        menu:ClearAllPoints(); menu:SetPoint("TOPLEFT", b, "BOTTOMLEFT", 0, -2)
        menu:Show()
    end)

    function b:Reset() self.idx = 1; Display() end
    function b:SetValue(v)
        for i, o in ipairs(self.opts) do
            if o.value == v then self.idx = i; Display() return end
        end
    end
    return b
end

-- Category dropdown. Click the button -> list of categories; hover a category -> flyout with its currencies.
-- opts.anyLabel adds a top "Any" entry (value false).  Same API as MakeCycle: Reset(), SetValue(v).
local function MakeCurrencyMenu(parent, x, y, w, onChange, opts)
    opts = opts or {}
    local placeholder = opts.placeholder or "Select currency"
    local b = MakeButton(parent, w, 22, placeholder, false, "drop")
    b:SetPoint("TOPLEFT", x, y)
    AddChevron(b)
    b.value = nil
    if opts.height then b:SetHeight(opts.height) end
    if opts.compact then
        -- narrow button: icon only (full name is shown on hover and in the price-check box)
        b.label:ClearAllPoints(); b.label:SetPoint("CENTER", -6, 0)
        b:HookScript("OnEnter", function(self)
            if not self.value then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(CurInfo(self.value).name)
            GameTooltip:Show()
        end)
        b:HookScript("OnLeave", function() GameTooltip:Hide() end)
    end

    local ROW_H, MENU_W, SUB_W = 22, math.max(w, 150), 190
    local menu = CreateFrame("Frame", nil, UIParent)
    menu:SetFrameStrata("FULLSCREEN_DIALOG"); menu:SetFrameLevel(50)
    Flat(menu, COL.panel, COL.border, "panel"); menu:SetWidth(MENU_W); menu:EnableMouse(true); menu:Hide()
    local sub = CreateFrame("Frame", nil, UIParent)
    sub:SetFrameStrata("FULLSCREEN_DIALOG"); sub:SetFrameLevel(60)
    Flat(sub, COL.panel, COL.border, "panel"); sub:SetWidth(SUB_W); sub:EnableMouse(true); sub:Hide()

    local function Display(v)
        if not v then b:SetText(opts.anyLabel or placeholder); FitLabel(b, b:GetWidth() - 29); return end
        local c = CurInfo(v)
        if opts.compact then b:SetText("|T" .. CurIcon(v) .. ":16:16:0:0|t") return end
        b:SetText("|T" .. CurIcon(v) .. ":14:14:0:0|t " .. c.name)
        FitLabel(b, b:GetWidth() - 29)
    end
    local function Choose(v)
        b.value = v; Display(v); menu:Hide(); sub:Hide()
        onChange(v)
    end

    local function RowButton(par, yoff, width)
        local r = CreateFrame("Button", nil, par)
        r:SetWidth(width - 4); r:SetHeight(ROW_H)
        r:SetPoint("TOPLEFT", 2, yoff)
        r.hl = r:CreateTexture(nil, "BACKGROUND")
        r.hl:SetAllPoints(); r.hl:SetTexture("Interface\\Buttons\\WHITE8X8")
        r.hl:SetVertexColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 0.22); r.hl:Hide()
        r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        r.text:SetPoint("LEFT", 8, 0); r.text:SetJustifyH("LEFT")
        return r
    end

    local subRows = {}
    local function ShowSub(cat, anchorRow)
        for _, r in ipairs(subRows) do r:Hide() end
        for i, code in ipairs(cat.codes) do
            local r = subRows[i]
            if not r then
                r = RowButton(sub, -2 - (i - 1) * ROW_H, SUB_W)
                r:SetScript("OnEnter", function(self) self.hl:Show() end)
                r:SetScript("OnLeave", function(self) self.hl:Hide() end)
                r:SetScript("OnClick", function(self) Choose(self.code) end)
                subRows[i] = r
            end
            r.code = code
            r.text:SetText("|T" .. CurIcon(code) .. ":16:16:0:0|t " .. CurInfo(code).name)
            r:Show()
        end
        sub:SetHeight(#cat.codes * ROW_H + 4)
        sub:ClearAllPoints(); sub:SetPoint("TOPLEFT", anchorRow, "TOPRIGHT", 2, 2)
        sub:Show()
    end

    local rows, n = {}, 0
    local function AddRow(label, onEnter, onClick, hasArrow)
        local r = RowButton(menu, -2 - n * ROW_H, MENU_W)
        r.text:SetText(label)
        if hasArrow then
            local a = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            a:SetPoint("RIGHT", -6, 0); a:SetText(">")
        end
        r:SetScript("OnEnter", function(self)
            for _, o in ipairs(rows) do o.hl:Hide() end
            self.hl:Show(); onEnter(self)
        end)
        r:SetScript("OnClick", onClick)
        tinsert(rows, r); n = n + 1
        return r
    end
    if opts.anyLabel then
        AddRow(opts.anyLabel, function() sub:Hide() end, function() Choose(false) end)
    end
    for _, cat in ipairs(CATEGORIES) do
        local multi = #cat.codes > 1
        AddRow(cat.name, function(self) ShowSub(cat, self) end,
               function() if not multi then Choose(cat.codes[1]) end end, true)
    end
    menu:SetHeight(n * ROW_H + 4)

    -- close on click elsewhere
    local function Over() return MouseIsOver(b) or MouseIsOver(menu) or (sub:IsShown() and MouseIsOver(sub)) end
    menu:SetScript("OnUpdate", function()
        if (IsMouseButtonDown("LeftButton") or IsMouseButtonDown("RightButton")) and not Over() then
            menu:Hide(); sub:Hide()
        end
    end)
    menu:SetScript("OnHide", function() sub:Hide() end)
    b:SetScript("OnHide", function() menu:Hide(); sub:Hide() end)
    b:SetScript("OnClick", function()
        if menu:IsShown() then menu:Hide(); sub:Hide() return end
        for _, o in ipairs(rows) do o.hl:Hide() end
        sub:Hide()
        local sc = b:GetEffectiveScale() / UIParent:GetEffectiveScale()
        menu:SetScale(sc); sub:SetScale(sc)
        menu:ClearAllPoints(); menu:SetPoint("TOPLEFT", b, "BOTTOMLEFT", 0, -2)
        menu:Show()
    end)

    function b:Reset() self.value = nil; Display(nil) end
    function b:SetValue(v) self.value = v or nil; Display(v or nil) end
    Display(nil)
    return b
end

local function MakeToggle(parent, x, y, text, onChange)
    local b = CreateFrame("Button", nil, parent)
    b:SetWidth(190); b:SetHeight(18); b:SetPoint("TOPLEFT", x, y)
    b.box = CreateFrame("Frame", nil, b)
    b.box:SetWidth(13); b.box:SetHeight(13); b.box:SetPoint("LEFT", 0, 0)
    Flat(b.box, COL.input, COL.dim, "small")
    b.check = b.box:CreateTexture(nil, "OVERLAY")
    b.check:SetTexture("Interface\\Buttons\\WHITE8X8")
    b.check:SetVertexColor(COL.cyan[1], COL.cyan[2], COL.cyan[3])
    b.check:SetPoint("TOPLEFT", 3, -3); b.check:SetPoint("BOTTOMRIGHT", -3, 3)
    b.check:Hide()
    local t = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    t:SetPoint("LEFT", b.box, "RIGHT", 8, 0); t:SetText(text); t:SetTextColor(0.82, 0.86, 0.84)
    b.on = false
    function b:SetOn(v) self.on = v and true or false; if self.on then self.check:Show() else self.check:Hide() end end
    b:SetScript("OnClick", function(self) self:SetOn(not self.on); onChange(self.on) end)
    return b
end

local function ChainTab(list)
    for i, e in ipairs(list) do
        local nxt = list[i % #list + 1]
        e:SetScript("OnTabPressed", function() nxt:SetFocus() end)
    end
end

---------------------------------------------------------------------------
-- Main window
---------------------------------------------------------------------------
local S = 0.85                       -- window scale (art was drawn at 1344x756)
local function PX(v) return v * S end
local NUM_ROWS = 6
local ROW_PITCH = 72.4
local function RowY(i) return 232 + (i - 1) * ROW_PITCH end

local f = CreateFrame("Frame", "HoTMarketFrame", UIParent)
UI.frame = f
f:SetWidth(PX(1344)); f:SetHeight(PX(756))
f:SetPoint("CENTER")
f:SetMovable(true); f:SetUserPlaced(true); f:EnableMouse(true); f:RegisterForDrag("LeftButton")
f:SetScript("OnDragStart", f.StartMoving)
f:SetScript("OnDragStop", f.StopMovingOrSizing)
f:SetFrameStrata("HIGH")
f:Hide()
tinsert(UISpecialFrames, "HoTMarketFrame")

-- frame artwork (cut from the design: ornate border, logo, title plaque, close button)
do
    local base = f:CreateTexture(nil, "BACKGROUND")
    base:SetTexture("Interface\\Buttons\\WHITE8X8")
    base:SetVertexColor(4 / 255, 22 / 255, 26 / 255, 1)
    base:SetPoint("TOPLEFT", f, "TOPLEFT", PX(56), -PX(184))
    base:SetPoint("BOTTOMRIGHT", f, "TOPLEFT", PX(1290), -PX(704))
    local tiles = { {0,0},{0,1},{0,2},{0,3},{0,4},{0,5},{1,0},{1,5},{2,0},{2,1},{2,2},{2,3},{2,4},{2,5} }
    for _, t in ipairs(tiles) do
        local tx = f:CreateTexture(nil, "ARTWORK")
        tx:SetTexture(ART .. "tile_" .. t[1] .. "_" .. t[2] .. ".tga")
        tx:SetTexCoord(1 / 256, 255 / 256, 1 / 256, 255 / 256)
        tx:SetWidth(PX(254)); tx:SetHeight(PX(254))
        tx:SetPoint("TOPLEFT", f, "TOPLEFT", PX(t[2] * 254), -PX(t[1] * 254))
    end
end

local closeBtn = CreateFrame("Button", nil, f)
closeBtn:SetWidth(PX(36)); closeBtn:SetHeight(PX(34))
closeBtn:SetPoint("TOPLEFT", f, "TOPLEFT", PX(1252), -PX(112))
closeBtn.hl = closeBtn:CreateTexture(nil, "OVERLAY")
closeBtn.hl:SetTexture(ART .. "close_hl.tga"); closeBtn.hl:SetAllPoints(); closeBtn.hl:Hide()
closeBtn:SetScript("OnEnter", function(self) self.hl:Show() end)
closeBtn:SetScript("OnLeave", function(self) self.hl:Hide() end)
closeBtn:SetScript("OnClick", function() f:Hide() end)

local browse = CreateFrame("Frame", nil, f); browse:SetAllPoints(f)
local sell = CreateFrame("Frame", nil, f); sell:SetAllPoints(f); sell:Hide()
UI.browse, UI.sell = browse, sell

-- panel at design coordinates
local function Panel(parent, x1, y1, x2, y2)
    local p = CreateFrame("Frame", nil, parent)
    p:SetPoint("TOPLEFT", f, "TOPLEFT", PX(x1), -PX(y1))
    p:SetWidth(PX(x2 - x1)); p:SetHeight(PX(y2 - y1))
    Flat(p, COL.panel, COL.border, "panel")
    local top = CreateFrame("Frame", nil, p)
    top:SetAllPoints(p); top:SetFrameLevel(p:GetFrameLevel() + 12)
    local size = PX(46)
    for _, c in ipairs({ { "TOPLEFT", 0, 1, 0, 1 }, { "TOPRIGHT", 1, 0, 0, 1 },
                         { "BOTTOMLEFT", 0, 1, 1, 0 }, { "BOTTOMRIGHT", 1, 0, 1, 0 } }) do
        local t = top:CreateTexture(nil, "OVERLAY")
        t:SetTexture(ART .. "corner.tga")
        t:SetTexCoord(c[2], c[3], c[4], c[5])
        t:SetWidth(size); t:SetHeight(size)
        t:SetPoint(c[1], p, c[1], c[1]:find("LEFT") and -2 or 2, c[1]:find("TOP") and 2 or -2)
    end
    return p
end

-- tabs
local tabs = {}
local function MakeTab(text, x, y, w, h)
    local b = CreateFrame("Button", nil, f)
    b:SetWidth(PX(w)); b:SetHeight(PX(h)); b:SetPoint("TOPLEFT", f, "TOPLEFT", PX(x), -PX(y))
    b.text = b:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    b.text:SetPoint("CENTER", 0, 0); b.text:SetText(text)
    UI.Fancy(b.text, 15)
    b.fill = UI.Plaque(b, PX(h), "plaque_fill", "BACKGROUND")
    b.lit = UI.Plaque(b, PX(h), "plaque_rim", "BORDER")
    b.unlit = UI.Plaque(b, PX(h), "plaque_rim_dim", "BORDER")
    UI.Glow(b, 0.4, 0.9, 1, 0.35)
    function b:Choose(on)
        for i = 1, 3 do
            if on then self.lit[i]:Show(); self.unlit[i]:Hide() else self.lit[i]:Hide(); self.unlit[i]:Show() end
        end
        if on then UI.Tint(self.fill, 0.09, 0.56, 0.62); self.text:SetTextColor(1, 0.95, 0.72)
        else UI.Tint(self.fill, 0.22, 0.17, 0.10); self.text:SetTextColor(0.80, 0.66, 0.42) end
    end
    return b
end
tabs.browse = MakeTab("BROWSE", 68, 148, 124, 33)
tabs.sell   = MakeTab("MY OFFER", 201, 150, 123, 31)

local function ShowTab(which)
    if which == "sell" then browse:Hide(); sell:Show(); ScanCurrencies() else sell:Hide(); browse:Show() end
    for k, b in pairs(tabs) do
        b:Choose(k == which)
    end
    Refresh()
end
tabs.browse:SetScript("OnClick", function() PlaySound("igCharacterInfoTab"); ShowTab("browse") end)
tabs.sell:SetScript("OnClick", function() PlaySound("igCharacterInfoTab"); ShowTab("sell") end)

-- result pager: "Page 1 of N" [<] [>]
local function MakePager(parent, tx, y)
    local p = { page = 1, pages = 1 }
    p.text = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    p.text:SetPoint("CENTER", f, "TOPLEFT", PX(tx), -PX(y))
    local function Arrow(dx, tex, delta)
        local b = CreateFrame("Button", nil, parent)
        b:SetWidth(18); b:SetHeight(18)
        b:SetPoint("CENTER", f, "TOPLEFT", PX(tx + dx), -PX(y))
        Flat(b, COL.input, COL.dim, "small")
        b.t = b:CreateTexture(nil, "OVERLAY"); b.t:SetTexture(ART .. tex); b.t:SetAllPoints()
        b:SetScript("OnEnter", function(self) self:SetBackdropBorderColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 1) end)
        b:SetScript("OnLeave", function(self) self:SetBackdropBorderColor(COL.dim[1], COL.dim[2], COL.dim[3], 1) end)
        b:SetScript("OnClick", function()
            local np = p.page + delta
            if np >= 1 and np <= p.pages then p.page = np; Refresh() end
        end)
        return b
    end
    p.prev = Arrow(46, "chev_left.tga", -1)
    p.next = Arrow(70, "chev_right.tga", 1)
    function p:Set(page, pages)
        self.page, self.pages = page, pages
        self.text:SetText("Page " .. page .. " of " .. pages)
        self.prev:SetAlpha(page > 1 and 1 or 0.35)
        self.next:SetAlpha(page < pages and 1 or 0.35)
    end
    function p:Wheel(delta)
        local np = self.page - delta
        if np >= 1 and np <= self.pages then self.page = np; Refresh() end
    end
    p:Set(1, 1)
    return p
end

---------------------------------------------------------------------------
-- Browse: filter sidebar
---------------------------------------------------------------------------
UI.side = Panel(browse, 66, 192, 317, 697)

-- design-grid helpers for the two left panels (both have their top-left at design 66,192)
local function FX(x) return PX(x - 66) end
local function FY(y) return -PX(y - 192) end
local function Rule(parent, point, rel, relPoint, x, y, w)
    local t = parent:CreateTexture(nil, "ARTWORK")
    UI.Fade(t, COL.border[1], COL.border[2], COL.border[3], 0.9)
    t:SetHeight(8); t:SetWidth(w)
    t:SetPoint(point, rel, relPoint, x, y)
    return t
end

-- Collapsible sections.  Metrics are the design's (header 25 tall, 236 wide, starting at x=73,y=199).
local sections = {}
local HDR_H = PX(25)
local function RelayoutSections()
    local y = PX(7)
    for _, sec in ipairs(sections) do
        sec.header:ClearAllPoints()
        sec.header:SetPoint("TOPLEFT", UI.side, "TOPLEFT", PX(7), -y)
        if sec.collapsed then
            sec.body:Hide()
            y = y + HDR_H + PX(5)
        else
            sec.body:ClearAllPoints()
            sec.body:SetPoint("TOPLEFT", UI.side, "TOPLEFT", PX(7), -(y + HDR_H))
            sec.body:Show()
            y = y + HDR_H + sec.h
        end
    end
end

-- pitch = design distance from this header's top to the next header's top
local function MakeSection(titleText, pitch)
    local sec = { h = PX(pitch - 25), collapsed = false, title = titleText }
    sec.header = CreateFrame("Button", nil, UI.side)
    sec.header:SetWidth(PX(236)); sec.header:SetHeight(HDR_H)
    local line = sec.header:CreateTexture(nil, "ARTWORK")
    UI.Fade(line, COL.border[1], COL.border[2], COL.border[3], 0.85)
    line:SetHeight(8); line:SetPoint("BOTTOMLEFT", 0, -2); line:SetPoint("BOTTOMRIGHT", 0, -2)
    sec.text = sec.header:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    sec.text:SetPoint("LEFT", 24, 0)
    UI.Fancy(sec.text, 14, 0.98, 0.88, 0.60)
    sec.gem = sec.header:CreateTexture(nil, "OVERLAY")
    sec.gem:SetTexture(ART .. "diamond.tga")
    sec.gem:SetWidth(10); sec.gem:SetHeight(10); sec.gem:SetPoint("LEFT", 9, 0)
    sec.body = CreateFrame("Frame", nil, UI.side)
    sec.body:SetWidth(PX(236)); sec.body:SetHeight(sec.h)
    local function SetTitle()
        sec.text:SetText(titleText)
        if sec.collapsed then sec.gem:SetVertexColor(0.45, 0.40, 0.28)     -- closed
        else sec.gem:SetVertexColor(COL.cyan[1], COL.cyan[2], COL.cyan[3]) end
    end
    SetTitle()
    sec.header:SetScript("OnClick", function()
        sec.collapsed = not sec.collapsed
        SetTitle(); RelayoutSections()
    end)
    tinsert(sections, sec)
    return sec.body
end

-- inside a section body:  BX = design x,  BO = design offset down from the section header's top
local function BX(x) return PX(x - 73) end
local function BO(o) return -PX(o - 25) end
local function RowLabel(parent, text, x, centerO)
    local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetPoint("LEFT", parent, "TOPLEFT", BX(x), BO(centerO))
    fs:SetJustifyH("LEFT"); fs:SetText(text); fs:SetTextColor(0.82, 0.86, 0.84)
    return fs
end
local function Tiny(e)            -- narrow number boxes use the small font so 5 digits fit
    e:SetFontObject("GameFontHighlightSmall"); e:SetTextInsets(4, 4, 0, 0)
end

-- price min/max are read in the currently selected currency (gold: "5g 20s", others: a number)
local function ReparsePrices()
    local c = F.curFilter
    local function parse(txt)
        if not c or not txt or strtrim(txt) == "" then return nil end
        if c == "g" then return ParsePrice(txt) end   -- legacy gold
        local n = tonumber(strtrim(txt))
        return (n and n >= 1) and floor(n) or nil
    end
    F.minPrice = parse(UI.minEdit and UI.minEdit:GetText())
    F.maxPrice = parse(UI.maxEdit and UI.maxEdit:GetText())
    Refresh()
end

-- Section 1: Search   (header y=199)
local s1 = MakeSection("Search", 98)
UI.nameEdit = MakeEdit(s1, PX(221), BX(81), BO(34))
UI.nameEdit:SetHeight(PX(22))
UI.nameEdit:SetScript("OnTextChanged", function(self) F.name = strlower(self:GetText() or ""); Refresh() end)
local function DropOnName()
    local kind, _, link = GetCursorInfo()
    if kind == "item" and link then UI.nameEdit:SetText(ItemName(link)); ClearCursor() end
end
UI.nameEdit:SetScript("OnReceiveDrag", DropOnName)
UI.nameEdit:SetScript("OnMouseUp", function() if CursorHasItem() then DropOnName() end end)
Placeholder(UI.nameEdit, "Item or seller name")
RowLabel(s1, "Seller status:", 81, 74)
UI.statusBtn = MakeCycle(s1, BX(160), BO(63), PX(141), {
    { label = "Any", value = false }, { label = "|cff55ff55Online|r", value = true },
}, function(v) F.activeOnly = v; Refresh() end)
UI.statusBtn:SetHeight(PX(22))

-- Section 2: Type filters   (header y=297)
local catOpts = { { label = "Any", value = false } }
local s2 = MakeSection("Type Filters", 99)
RowLabel(s2, "Category:", 81, 45)
UI.catBtn = MakeCycle(s2, BX(142), BO(34), PX(159), catOpts, function(v) F.cat = v or nil; Refresh() end)
UI.catBtn:SetHeight(PX(22))
RowLabel(s2, "Rarity:", 81, 75)
UI.rarityBtn = MakeCycle(s2, BX(142), BO(64), PX(159), {
    { label = "Any", value = 0 }, { label = "|cff1eff00Uncommon+|r", value = 2 },
    { label = "|cff0070ddRare+|r", value = 3 }, { label = "|cffa335eeEpic+|r", value = 4 },
    { label = "|cffff8000Legendary|r", value = 5 },
}, function(v) F.rarity = v; Refresh() end)
UI.rarityBtn:SetHeight(PX(22))

-- Section 3: Item filters   (header y=396)
local s3 = MakeSection("Item Filters", 98)
RowLabel(s3, "Min iLvl:", 81, 44)
UI.ilvlEdit = MakeEdit(s3, PX(43), BX(142), BO(33), true)
UI.ilvlEdit:SetHeight(PX(23)); Tiny(UI.ilvlEdit)
UI.ilvlEdit:SetScript("OnTextChanged", function(self) F.minIlvl = tonumber(self:GetText()); Refresh() end)
Placeholder(UI.ilvlEdit, "Any")
RowLabel(s3, "Stat text:", 81, 74)
UI.statEdit = MakeEdit(s3, PX(159), BX(142), BO(63))
UI.statEdit:SetHeight(PX(22))
UI.statEdit:SetScript("OnTextChanged", function(self) F.stat = strlower(strtrim(self:GetText() or "")); Refresh() end)

Placeholder(UI.statEdit, "e.g. spell power")

-- Section 4: Trade filters   (header y=494)
local s4 = MakeSection("Trade Filters", 154)
RowLabel(s4, "Currency:", 81, 45)
UI.curFilterBtn = MakeCurrencyMenu(s4, BX(142), BO(34), PX(159), function(v)
    F.curFilter = v or nil
    ReparsePrices()
end, { anyLabel = "Any currency", placeholder = "Any currency" })
UI.curFilterBtn:SetHeight(PX(22))
RowLabel(s4, "Min Price:", 81, 74)
UI.minEdit = MakeEdit(s4, PX(43), BX(142), BO(63), true)
UI.minEdit:SetHeight(PX(23)); UI.minEdit:SetMaxLetters(5); Tiny(UI.minEdit)
UI.minEdit:SetScript("OnTextChanged", function() ReparsePrices() end)
RowLabel(s4, "Max Price:", 195, 74)
UI.maxEdit = MakeEdit(s4, PX(43), BX(259), BO(63), true)
UI.maxEdit:SetHeight(PX(23)); UI.maxEdit:SetMaxLetters(5); Tiny(UI.maxEdit)
UI.maxEdit:SetScript("OnTextChanged", function() ReparsePrices() end)
Placeholder(UI.minEdit, "--"); Placeholder(UI.maxEdit, "--")
RowLabel(s4, "Listed:", 81, 104)
UI.listedBtn = MakeCycle(s4, BX(142), BO(93), PX(159), {
    { label = "Any time", value = false }, { label = "Last 10 min", value = 600 },
    { label = "Last hour", value = 3600 },
}, function(v) F.listedWithin = v or nil; Refresh() end)
UI.listedBtn:SetHeight(PX(22))
UI.mineToggle = MakeToggle(s4, BX(81), BO(124.5), "Hide my own offers", function(v) F.hideMine = v; Refresh() end)

ChainTab({ UI.nameEdit, UI.ilvlEdit, UI.statEdit, UI.minEdit, UI.maxEdit })

local function ClearFilters()
    UI.nameEdit:SetText(""); UI.statEdit:SetText(""); UI.ilvlEdit:SetText("")
    UI.minEdit:SetText(""); UI.maxEdit:SetText("")
    UI.rarityBtn:Reset(); UI.catBtn:Reset(); UI.statusBtn:Reset(); UI.listedBtn:Reset(); UI.curFilterBtn:Reset()
    UI.mineToggle:SetOn(false)
    F.rarity, F.cat, F.minIlvl, F.minPrice, F.maxPrice = 0, nil, nil, nil, nil
    F.activeOnly, F.hideMine, F.listedWithin, F.curFilter = false, false, nil, nil
    Refresh()
end

-- divider + SEARCH / CLEAR
Rule(UI.side, "TOPLEFT", UI.side, "TOPLEFT", FX(83), FY(648), PX(218))
UI.searchBtn = MakeButton(UI.side, PX(123), PX(28), "SEARCH", true)
UI.searchBtn:SetPoint("TOPLEFT", UI.side, "TOPLEFT", FX(81), FY(659))
UI.searchBtn:SetScript("OnClick", function()
    local now = GetTime()
    if now - (F.lastSync or 0) > 30 then F.lastSync = now; Send(PREFIX .. "Q") end
    Refresh()
end)
UI.clearBtn = MakeButton(UI.side, PX(86), PX(28), "CLEAR")
UI.clearBtn:SetPoint("TOPLEFT", UI.side, "TOPLEFT", FX(215), FY(659))
UI.clearBtn:SetScript("OnClick", ClearFilters)
RelayoutSections()

---------------------------------------------------------------------------
-- Browse: results header + cards
---------------------------------------------------------------------------
UI.main = Panel(browse, 331, 192, 1279, 697)
UI.main:EnableMouse(true); UI.main:EnableMouseWheel(true)
UI.main:RegisterForDrag("LeftButton")
UI.main:SetScript("OnDragStart", function() f:StartMoving() end)
UI.main:SetScript("OnDragStop", function() f:StopMovingOrSizing() end)

local hdr = CreateFrame("Frame", nil, UI.main)
hdr:SetPoint("TOPLEFT", 5, -5); hdr:SetPoint("TOPRIGHT", -5, -5); hdr:SetHeight(PX(31))
Flat(hdr, COL.header, COL.header, "bar")
local h1 = hdr:CreateFontString(nil, "OVERLAY", "GameFontNormal")
h1:SetPoint("LEFT", PX(20), 0); h1:SetText("OFFERED ITEM"); UI.Fancy(h1, 14, 0.98, 0.84, 0.48)
local h2 = hdr:CreateFontString(nil, "OVERLAY", "GameFontNormal")
h2:SetPoint("LEFT", PX(424), 0); h2:SetText("WANTED IN RETURN"); UI.Fancy(h2, 14, 0.98, 0.84, 0.48)
do
    local l = hdr:CreateTexture(nil, "OVERLAY")
    UI.Fade(l, COL.border[1], COL.border[2], COL.border[3])
    l:SetHeight(8); l:SetPoint("BOTTOMLEFT", 0, 0); l:SetPoint("BOTTOMRIGHT", 0, 0)
end

local h3 = hdr:CreateFontString(nil, "OVERLAY", "GameFontNormal")
h3:SetPoint("LEFT", PX(710), 0); h3:SetText("SELLER"); UI.Fancy(h3, 14, 0.98, 0.84, 0.48)

UI.sortBtn = MakeCycle(hdr, 0, 0, PX(112), {
    { label = "Lowest price", value = "price_asc" },
    { label = "Highest price", value = "price_desc" },
    { label = "Item name A-Z", value = "name" },
    { label = "Recently listed", value = "new" },
}, function(v) F.sort = v; Refresh() end)
UI.sortBtn:SetHeight(PX(22))
UI.sortBtn:ClearAllPoints(); UI.sortBtn:SetPoint("RIGHT", hdr, "RIGHT", -PX(9), 0)
local sortLbl = hdr:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
sortLbl:SetPoint("RIGHT", UI.sortBtn, "LEFT", -PX(7), 0); sortLbl:SetText("Sort:"); sortLbl:SetTextColor(0.82, 0.86, 0.84)

-- footer: rule, result count (left), tip (middle), pager (bottom right)
Rule(UI.main, "TOPLEFT", f, "TOPLEFT", PX(332), -PX(666), PX(946))
UI.pager = MakePager(UI.main, 1186, 681)
UI.main:SetScript("OnMouseWheel", function(self, d) UI.pager:Wheel(d) end)
UI.resultText = UI.main:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
UI.resultText:SetPoint("LEFT", f, "TOPLEFT", PX(351), -PX(681))
local help = CreateFrame("Button", nil, UI.main)
help:SetWidth(100); help:SetHeight(16); help:SetPoint("RIGHT", f, "TOPLEFT", PX(1135), -PX(681))
local helpText = help:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
helpText:SetPoint("RIGHT", 0, 0); helpText:SetText("Mouse shortcuts (?)")
help:SetScript("OnEnter", function(self)
    helpText:SetTextColor(COL.cyan[1], COL.cyan[2], COL.cyan[3])
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText("On an offer", 1, 0.82, 0)
    GameTooltip:AddDoubleLine("Shift-click", "link or search", 1, 1, 1, 0.8, 0.8, 0.8)
    GameTooltip:AddDoubleLine("Right-click", "find similar", 1, 1, 1, 0.8, 0.8, 0.8)
    GameTooltip:AddDoubleLine("Ctrl-click", "preview", 1, 1, 1, 0.8, 0.8, 0.8)
    GameTooltip:AddDoubleLine("Alt-click", "whisper", 1, 1, 1, 0.8, 0.8, 0.8)
    GameTooltip:Show()
end)
help:SetScript("OnLeave", function() helpText:SetTextColor(0.5, 0.5, 0.5); GameTooltip:Hide() end)

UI.empty = UI.main:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
UI.empty:SetPoint("CENTER", f, "TOPLEFT", PX(805), -PX(420))
UI.empty:SetWidth(PX(520)); UI.empty:SetJustifyH("CENTER"); UI.empty:Hide()

local function BuyFrom(l)
    if l.seller == me then return end
    local now = GetTime()
    if l.lastWhisper and now - l.lastWhisper < BUY_COOLDOWN then
        Say("Wait a few seconds before whispering again.") return
    end
    l.lastWhisper = now
    local fmt = "Hi, I would like to buy your %s listed for %s each. [HoT Market]"
    local msg = string.format(fmt, l.link, AmountPlain(l.cur, l.price, l.want))
    -- chat messages stop at 255 characters; two long item links would cut off the tag the seller's
    -- trade panel looks for, so name the wanted artifact in plain text instead
    if #msg > 255 and l.want then
        msg = string.format(fmt, l.link, l.price .. "x " .. (GetItemInfo(l.want) or ("item #" .. l.want)))
    end
    SendChatMessage(msg, "WHISPER", nil, l.seller)
    Say("Whisper sent to " .. l.seller .. ".")
end

-- builds one offer card:  [icon] item  <->  wanted price | seller   [button]
local function MakeCard(parent, width, arrowX, priceX, divX)
    local r = CreateFrame("Button", nil, parent)
    r:SetWidth(width); r:SetHeight(PX(64))
    Flat(r, COL.card, COL.dim)
    r.bar = r:CreateTexture(nil, "ARTWORK")
    r.bar:SetTexture(ART .. "glow.tga")
    r.bar:SetWidth(150); r.bar:SetPoint("TOPLEFT", 3, -3); r.bar:SetPoint("BOTTOMLEFT", 3, 3)
    r.iconBox = CreateFrame("Frame", nil, r)
    r.iconBox:SetWidth(44); r.iconBox:SetHeight(44); r.iconBox:SetPoint("LEFT", 9, 0)
    r.halo = r:CreateTexture(nil, "ARTWORK")
    r.halo:SetTexture(ART .. "light.tga"); r.halo:SetBlendMode("ADD")
    r.halo:SetWidth(78); r.halo:SetHeight(78); r.halo:SetPoint("CENTER", r.iconBox, "CENTER", 0, 0)
    r.frameArt = CreateFrame("Frame", nil, r.iconBox)
    r.frameArt:SetAllPoints(r.iconBox)
    local art = r.frameArt:CreateTexture(nil, "ARTWORK")
    art:SetTexture(ART .. "icon_frame.tga"); art:SetPoint("TOPLEFT", -3, 3); art:SetPoint("BOTTOMRIGHT", 3, -3)
    r.count = r.frameArt:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
    r.count:SetPoint("BOTTOMRIGHT", -4, 4)
    r.icon = r.iconBox:CreateTexture(nil, "ARTWORK")
    r.icon:SetPoint("TOPLEFT", 3, -3); r.icon:SetPoint("BOTTOMRIGHT", -3, 3)
    r.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    local tw = arrowX - 80
    r.name = r:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    r.name:SetPoint("TOPLEFT", 60, -8); r.name:SetJustifyH("LEFT"); r.name:SetHeight(14); r.name:SetWidth(tw)
    r.info = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.info:SetPoint("TOPLEFT", 60, -23); r.info:SetJustifyH("LEFT"); r.info:SetHeight(12); r.info:SetWidth(tw)
    r.sub = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    r.sub:SetPoint("TOPLEFT", 60, -37); r.sub:SetJustifyH("LEFT"); r.sub:SetHeight(12); r.sub:SetWidth(tw)
    r.arrow = r:CreateTexture(nil, "ARTWORK")
    r.arrow:SetTexture(ART .. "arrow.tga")
    r.arrow:SetWidth(32); r.arrow:SetHeight(16); r.arrow:SetPoint("CENTER", r, "LEFT", arrowX, 0)
    if divX then
        r.div = r:CreateTexture(nil, "ARTWORK")
        r.div:SetTexture("Interface\\Buttons\\WHITE8X8")
        r.div:SetVertexColor(COL.dim[1], COL.dim[2], COL.dim[3], 0.9)
        r.div:SetWidth(1); r.div:SetHeight(34); r.div:SetPoint("LEFT", r, "LEFT", divX, 0)
    end
    r.price = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    r.priceX = priceX
    r.price:SetPoint("TOPLEFT", priceX, -9); r.price:SetWidth(225); r.price:SetHeight(18); r.price:SetJustifyH("LEFT")
    r.each = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    r.each:SetPoint("TOPLEFT", priceX, -25); r.each:SetWidth(200); r.each:SetJustifyH("LEFT")
    r.total = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    r.total:SetPoint("TOPLEFT", priceX, -38); r.total:SetWidth(200); r.total:SetJustifyH("LEFT")
    -- hover the wanted artifact to see its stats; shift-click links it
    r.wantHit = CreateFrame("Button", nil, r)
    r.wantHit:SetPoint("TOPLEFT", r, "TOPLEFT", priceX, -6)
    r.wantHit:SetWidth(200); r.wantHit:SetHeight(18)
    r.wantHit:SetScript("OnEnter", function(self)
        if not self.id then return end
        GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
        pcall(GameTooltip.SetHyperlink, GameTooltip, "item:" .. self.id)
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Artifact wanted in return", 1, 0.82, 0)
        GameTooltip:Show()
    end)
    r.wantHit:SetScript("OnLeave", function() GameTooltip:Hide() end)
    r.wantHit:SetScript("OnClick", function(self)
        local link = self.id and WantInfo(self.id)
        if link and IsShiftKeyDown() then ChatEdit_InsertLink(link) end
    end)
    r.wantHit:Hide()
    r:SetScript("OnEnter", function(self)
        self:SetBackdropColor(COL.cardHi[1], COL.cardHi[2], COL.cardHi[3], 1)
        self:SetBackdropBorderColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 1)
        if not self.data then return end
        GameTooltip:SetOwner(self, "ANCHOR_CURSOR")
        pcall(GameTooltip.SetHyperlink, GameTooltip, ItemString(self.data.link) or self.data.link)
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Stack total: " .. AmountPlain(self.data.cur, self.data.price * self.data.qty, self.data.want), 1, 0.82, 0)
        if self.data.note and self.data.note ~= "" then
            GameTooltip:AddLine("Seller note: " .. self.data.note, 1, 1, 0.6, true)
        end
        if self.data.seller ~= me then
            GameTooltip:AddLine("Last heard from seller: " .. Ago(GetTime() - self.data.seen), 0.6, 0.6, 0.6)
        end
        GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function(self)
        local bg, edge = self.base or COL.card, self.edgeCol or COL.dim
        self:SetBackdropColor(bg[1], bg[2], bg[3], 1)
        self:SetBackdropBorderColor(edge[1], edge[2], edge[3], 1)
        GameTooltip:Hide()
    end)
    UI.Glow(r, 0.25, 0.75, 0.8, 0.22)
    return r
end

local function FillCardCommon(r, l)
    r.data = l
    if l.want then
        if not GetItemInfo(l.want) then QueryItem("item:" .. l.want) end
        r.wantHit.id = l.want; r.wantHit:Show()
    else
        r.wantHit:Hide()
    end
    local rar = LinkRarity(l.link)
    local cr, cg, cb = RarityRGB(rar)
    r.bar:SetVertexColor(cr, cg, cb, 0.38)
    r.halo:SetVertexColor(cr, cg, cb, 0.55)
    local m = GetMeta(l.link)
    r.icon:SetTexture((m and m.tex) or select(10, GetItemInfo(l.link)) or "Interface\\Icons\\INV_Misc_QuestionMark")
    r.count:SetText(l.qty > 1 and l.qty or "")
    r.name:SetText(l.link)
    local info = {}
    if m then
        if m.ilvl and m.ilvl > 0 then tinsert(info, "ilvl " .. m.ilvl) end
        if m.itype then tinsert(info, m.itype) end
        if m.subtype and m.subtype ~= m.itype then tinsert(info, m.subtype) end
    else
        tinsert(info, "loading item data...")
    end
    r.info:SetText("|cffbbbbbb" .. table.concat(info, "  -  ") .. "|r")
    return m
end

-- the price is what people scan for: large, and centred unless there is a second line under it
local function SetPrice(r, l, tag)
    local font = (l.cur == "art") and "GameFontHighlight" or "GameFontHighlightLarge"
    r.price:SetFontObject(font)
    if (l.cur or "g") == "g" or l.cur == "art" then
        r.price:SetText(AmountStr(l.cur, l.price, l.want))
    else
        r.price:SetText(l.price .. "  |T" .. CurIcon(l.cur) .. ":18:18:0:0|t " .. CurInfo(l.cur).name)
    end
    local lines = {}
    if l.qty > 1 then
        local total = (l.cur == "art") and ((l.price * l.qty) .. "x") or AmountPlain(l.cur, l.price * l.qty, l.want)
        tinsert(lines, "each  -  " .. total .. " for all " .. l.qty)
    end
    if tag then tinsert(lines, tag) end
    r.each:SetText(table.concat(lines, "\n"))
    r.total:SetText("")
    local top = (#lines == 0) and 18 or (#lines == 1 and 11 or 6)
    r.price:ClearAllPoints(); r.price:SetPoint("TOPLEFT", r.priceX, -top)
    r.each:ClearAllPoints(); r.each:SetPoint("TOPLEFT", r.priceX, -(top + 20))
    r.wantHit:ClearAllPoints(); r.wantHit:SetPoint("TOPLEFT", r, "TOPLEFT", r.priceX, -(top - 1))
end

local EditOffer      -- defined with the My Offer form

UI.rows = {}
for i = 1, NUM_ROWS do
    local r = MakeCard(browse, PX(924), PX(388), PX(412), PX(682))
    r:SetPoint("TOPLEFT", f, "TOPLEFT", PX(343), -PX(RowY(i)))
    r.seller = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    r.seller:SetPoint("TOPLEFT", PX(682) + 14, -11); r.seller:SetWidth(100); r.seller:SetJustifyH("LEFT")
    r.dot = r:CreateTexture(nil, "ARTWORK")
    r.dot:SetTexture(ART .. "dot.tga")
    r.dot:SetWidth(8); r.dot:SetHeight(8); r.dot:SetPoint("TOPLEFT", PX(682) + 14, -31)
    r.state = r:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    r.state:SetPoint("LEFT", r.dot, "RIGHT", 4, 0)
    r.btn = MakeButton(r, PX(93), PX(28), "Whisper", true)
    r.btn:SetPoint("RIGHT", -10, 0)
    r.btn:SetScript("OnClick", function()
        local d = r.data
        if not d then return end
        if d.seller == me then EditOffer(MakeKey(me, d.link))
        else
            BuyFrom(d)
            Refresh(); After(BUY_COOLDOWN + 0.2, Refresh)
        end
    end)
    r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    r:SetScript("OnClick", function(self, btn)
        local d = self.data
        if not d then return end
        if btn == "RightButton" then
            UI.nameEdit:SetText(ItemName(d.link))
        elseif IsShiftKeyDown() then
            ChatEdit_InsertLink(d.link)   -- chat box open: links it; otherwise our hook searches it
        elseif IsControlKeyDown() then
            if DressUpItemLink then DressUpItemLink(d.link) end
        elseif IsAltKeyDown() then
            if d.seller ~= me then ChatFrame_OpenChat("/w " .. d.seller .. " ") end
        end
    end)
    UI.rows[i] = r
end

---------------------------------------------------------------------------
-- My Offer tab: "Create Offer" form (left) + "My Active Offers" list (right)
-- Laid out on the same 1344x756 design grid as the Browse tab.
---------------------------------------------------------------------------
local sellLink
UI.form = Panel(sell, 66, 192, 317, 697)
local form = UI.form
-- header bar: "Create Offer"
local fhdr = CreateFrame("Frame", nil, form)
fhdr:SetPoint("TOPLEFT", 5, -5); fhdr:SetPoint("TOPRIGHT", -5, -5); fhdr:SetHeight(PX(31))
Flat(fhdr, COL.header, COL.header, "bar")
local fh = fhdr:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
fh:SetPoint("LEFT", PX(14), 0); fh:SetText("Create Offer"); UI.Fancy(fh, 18, 0.98, 0.84, 0.48)
do
    local l = fhdr:CreateTexture(nil, "OVERLAY")
    UI.Fade(l, COL.border[1], COL.border[2], COL.border[3])
    l:SetHeight(8); l:SetPoint("BOTTOMLEFT", 0, 0); l:SetPoint("BOTTOMRIGHT", 0, 0)
end

local function FLabel(text, y)
    local fs = form:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    fs:SetPoint("TOPLEFT", form, "TOPLEFT", FX(81), FY(y))
    fs:SetJustifyH("LEFT"); fs:SetText(text); fs:SetTextColor(0.86, 0.88, 0.86)
    return fs
end

-- item slot (ornate frame cut from the design)
local slot = CreateFrame("Button", nil, form)
slot:SetWidth(PX(88)); slot:SetHeight(PX(93))
slot:SetPoint("TOPLEFT", form, "TOPLEFT", FX(74), FY(231))
slot:RegisterForClicks("LeftButtonUp", "RightButtonUp")
slot.back = slot:CreateTexture(nil, "BACKGROUND")
slot.back:SetTexture("Interface\\Buttons\\WHITE8X8"); slot.back:SetVertexColor(0.01, 0.05, 0.06, 1)
slot.back:SetWidth(PX(54)); slot.back:SetHeight(PX(54)); slot.back:SetPoint("CENTER", slot, "TOPLEFT", PX(44), -PX(47))
slot.icon = slot:CreateTexture(nil, "ARTWORK")
slot.icon:SetWidth(PX(50)); slot.icon:SetHeight(PX(50)); slot.icon:SetPoint("CENTER", slot.back, "CENTER", 0, 0)
slot.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
slot.rar = CreateFrame("Frame", nil, slot)
slot.rar:SetAllPoints(slot.icon)
slot.rar:SetBackdrop({ edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
slot.rar:Hide()
slot.glow = CreateFrame("Frame", nil, slot)
slot.glow:SetPoint("TOPLEFT", slot.back, "TOPLEFT", -2, 2); slot.glow:SetPoint("BOTTOMRIGHT", slot.back, "BOTTOMRIGHT", 2, -2)
slot.glow:SetBackdrop({ edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
slot.glow:SetBackdropBorderColor(COL.cyan[1], COL.cyan[2], COL.cyan[3], 1)
slot.glow:Hide()
slot.frameTex = slot:CreateTexture(nil, "OVERLAY")
slot.frameTex:SetTexture(ART .. "slot_frame.tga")
slot.frameTex:SetTexCoord(0, 88 / 128, 0, 93 / 128)
slot.frameTex:SetAllPoints(slot)

local slotName = form:CreateFontString(nil, "OVERLAY", "GameFontNormal")
slotName:SetPoint("TOPLEFT", form, "TOPLEFT", FX(168), FY(237))
slotName:SetWidth(PX(133)); slotName:SetHeight(PX(81))
slotName:SetJustifyH("LEFT"); slotName:SetJustifyV("MIDDLE")
local SLOT_HINT = "|cffffd100Choose an item|r\n|cff7a8a8aShift-click it in your bags, or drag it here.|r"
slotName:SetText(SLOT_HINT)

-- wanted in return: [amount] [currency]
FLabel("Wanted in return:", 333)
local priceEdit = MakeEdit(form, PX(58), FX(81), FY(355), true)    -- numbers only
priceEdit:SetHeight(PX(25)); priceEdit:SetMaxLetters(5)
local sellCur = nil
local UpdatePriceHint, UpdateWant
local wantArt, aimAt = nil, "offer"    -- wanted artifact (item id); which slot the next shift-click fills
local curBtn = MakeCurrencyMenu(form, FX(147), FY(355), PX(154), function(v)
    sellCur = v or nil
    if sellCur == "art" then
        if not wantArt then aimAt = "want" end
    else
        wantArt = nil; aimAt = "offer"
    end
    UpdateWant(); UpdatePriceHint()
end, { bronze = true, placeholder = "Select currency", height = PX(25) })

-- the currencies you can sell for (gold is no longer one of them)
local function Sellable(code)
    for _, cat in ipairs(CATEGORIES) do
        for _, c in ipairs(cat.codes) do if c == code then return true end end
    end
    return false
end
local function SetSellCurrency(code)
    if code and Sellable(code) then sellCur = code; curBtn:SetValue(code)
    else sellCur = nil; curBtn:Reset() end
    if sellCur ~= "art" then wantArt = nil; aimAt = "offer" end
    UpdateWant()
end

-- price-check box
local box = CreateFrame("Frame", nil, form)
box:SetPoint("TOPLEFT", form, "TOPLEFT", FX(80), FY(398))
box:SetWidth(PX(221)); box:SetHeight(PX(105))
Flat(box, COL.input, COL.dim, "input")
local priceHint = box:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
priceHint:SetPoint("TOPLEFT", 8, -7); priceHint:SetWidth(PX(221) - 16)
priceHint:SetJustifyH("LEFT"); priceHint:SetJustifyV("TOP")
local priceNums = box:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
priceNums:SetPoint("TOPLEFT", 8, -41); priceNums:SetWidth(PX(221) - 16); priceNums:SetJustifyH("LEFT")
local undercutBtn = MakeButton(box, PX(221) - 16, 20, "Undercut lowest")
undercutBtn:SetPoint("BOTTOMLEFT", box, "BOTTOMLEFT", 8, 7)
undercutBtn:Hide()
local undercutPrice

-- "Artifact" wanted in return: a slot inside the price-check box
local wantSlot = CreateFrame("Button", nil, box)
wantSlot:SetWidth(PX(40)); wantSlot:SetHeight(PX(40))
wantSlot:SetPoint("TOPLEFT", box, "TOPLEFT", 8, -8)
Flat(wantSlot, COL.input, COL.dim, "small")
wantSlot:RegisterForClicks("LeftButtonUp", "RightButtonUp")
wantSlot.icon = wantSlot:CreateTexture(nil, "ARTWORK")
wantSlot.icon:SetPoint("TOPLEFT", 2, -2); wantSlot.icon:SetPoint("BOTTOMRIGHT", -2, 2)
wantSlot.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
local wantText = box:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
wantText:SetPoint("TOPLEFT", wantSlot, "TOPRIGHT", 8, 0)
wantText:SetWidth(PX(221) - 16 - PX(40) - 8); wantText:SetHeight(PX(40))
wantText:SetJustifyH("LEFT"); wantText:SetJustifyV("MIDDLE")
wantSlot:Hide(); wantText:Hide()

FLabel("Quantity:", 519)
local qtyEdit = MakeEdit(form, PX(82), FX(81), FY(543), true)
qtyEdit:SetHeight(PX(24)); qtyEdit:SetText("1")
local maxBtn = MakeButton(form, PX(52), PX(26), "Max")
maxBtn:SetPoint("TOPLEFT", form, "TOPLEFT", FX(173), FY(541))
maxBtn:SetScript("OnClick", function()
    if sellLink then qtyEdit:SetText(max(1, TradableCount(sellLink))) end
end)

FLabel("Note (optional):", 583)
local noteEdit = MakeEdit(form, PX(220), FX(81), FY(605))
noteEdit:SetHeight(PX(24)); noteEdit:SetMaxLetters(40)

Rule(form, "TOPLEFT", form, "TOPLEFT", FX(80), FY(648), PX(221))

local postBtn = MakeButton(form, PX(221), PX(27), "POST OFFER", false, "gold")
postBtn:SetPoint("TOPLEFT", form, "TOPLEFT", FX(81), FY(659))
postBtn:HookScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetText("Post Offer", 1, 0.82, 0)
    GameTooltip:AddLine("Offers re-broadcast automatically while you're online and disappear when the item leaves your bags. Buyers whisper you and a trade panel pops up on the left of your screen.", 1, 1, 1, true)
    GameTooltip:Show()
end)
postBtn:HookScript("OnLeave", function() GameTooltip:Hide() end)

local cancelBtn = MakeButton(fhdr, PX(62), 18, "Clear")
cancelBtn:SetPoint("RIGHT", -6, 0); cancelBtn:Hide()

postBtn.pulse = postBtn:CreateTexture(nil, "OVERLAY")
postBtn.pulse:SetTexture(ART .. "light.tga"); postBtn.pulse:SetBlendMode("ADD"); postBtn.pulse:SetVertexColor(1, 0.7, 0.2)
postBtn.pulse:SetPoint("TOPLEFT", 10, 4); postBtn.pulse:SetPoint("BOTTOMRIGHT", -10, -4); postBtn.pulse:Hide()
postBtn:SetScript("OnUpdate", function(self)
    if self.ready then self.pulse:SetAlpha(0.22 + 0.18 * math.sin(GetTime() * 3)) end
end)

local function RefreshPostLabel()
    local editing = sellLink and db and db.mine[MakeKey(me, sellLink)]
    postBtn:SetText(editing and "UPDATE OFFER" or "POST OFFER")
    fh:SetText(editing and "Edit Offer" or "Create Offer")
    cancelBtn:SetText(editing and "Cancel" or "Clear")
    if sellLink then cancelBtn:Show() else cancelBtn:Hide() end
end

-- dim POST until the offer is complete (still clickable, so it can say what is missing)
local function UpdatePostState()
    local n = tonumber(priceEdit:GetText())
    local ready = sellLink and sellCur and ((sellCur == "art" and wantArt) or (sellCur ~= "art" and n and n >= 1))
    postBtn:SetAlpha(ready and 1 or 0.45)
    postBtn.ready = ready and true or false
    if postBtn.ready then postBtn.pulse:Show() else postBtn.pulse:Hide() end
end
priceEdit:SetScript("OnTextChanged", UpdatePostState)
Placeholder(priceEdit, "Amount")
Placeholder(noteEdit, "e.g. meet in Dalaran")

function UpdatePriceHint()
    UpdatePostState()
    undercutBtn:Hide(); undercutPrice = nil
    priceNums:SetText("")
    local title = "|cffc9a24aPrice check|r\n"
    if not sellLink then
        priceHint:SetText(title .. "|cff7a8a8aDrop an item in the slot to see what others are charging.|r")
    elseif not sellCur then
        priceHint:SetText(title .. "|cff7a8a8aPick the currency you want in return.|r")
    elseif sellCur == "art" then
        if not wantArt then
            priceHint:SetText(title .. "|cff7a8a8aShift-click the artifact you want.|r")
        else
            local n = PriceCheck(sellLink, "art", wantArt)
            priceHint:SetText(title .. (n and (n .. " others offer this for it") or "Nobody else offers this for it."))
        end
    else
        local n, low, med = PriceCheck(sellLink, sellCur)
        local want = CurInfo(sellCur).name .. "\n"
        local function Ic(v) return v .. " |T" .. CurIcon(sellCur) .. ":14:14:2:0|t" end
        if n then
            priceHint:SetText(title .. n .. (n == 1 and " other offer in " or " other offers in ") .. CurInfo(sellCur).abbr)
            priceNums:SetText("|cff7a8a8aLowest|r " .. Ic(low) .. "    |cff7a8a8aMedian|r " .. Ic(med))
            if low > 1 then
                undercutPrice = low - 1
                undercutBtn:Show()
            end
        else
            priceHint:SetText(title .. want .. "Nobody else is selling this right now.")
        end
    end
end
undercutBtn:SetScript("OnClick", function()
    if undercutPrice then priceEdit:SetText(PriceInput(sellCur, undercutPrice)) end
end)

function UpdateWant()
    if sellCur ~= "art" then
        wantSlot:Hide(); wantText:Hide(); slot.glow:Hide()
        priceHint:ClearAllPoints(); priceHint:SetPoint("TOPLEFT", 8, -7)
        return
    end
    wantSlot:Show(); wantText:Show()
    priceHint:ClearAllPoints(); priceHint:SetPoint("TOPLEFT", 8, -(PX(40) + 14))
    local br, bg, bb = COL.dim[1], COL.dim[2], COL.dim[3]
    if wantArt then
        local name, link, rar, _, _, _, _, _, _, tex = GetItemInfo(wantArt)
        wantSlot.icon:SetTexture(tex or "Interface\\Icons\\INV_Misc_QuestionMark")
        wantText:SetText(link or ("item #" .. wantArt .. " (loading...)"))
        if not link then QueryItem("item:" .. wantArt) end
        if rar then br, bg, bb = RarityRGB(rar) end
    else
        wantSlot.icon:SetTexture(nil)
        wantText:SetText("|cff7a8a8aClick here, then shift-click the artifact you want.|r")
    end
    if aimAt == "want" then br, bg, bb = COL.cyan[1], COL.cyan[2], COL.cyan[3] end
    wantSlot:SetBackdropBorderColor(br, bg, bb, 1)
    if aimAt == "offer" then slot.glow:Show() else slot.glow:Hide() end
end

local function SetWantArt(link)
    local id = tonumber(link and link:match("item:(%d+)"))
    if not id then return false end
    local _, _, rar = GetItemInfo(link)
    if rar and rar < ARTIFACT_MIN_QUALITY then Say(link .. " isn't an artifact.") return false end
    if sellLink and id == tonumber(sellLink:match("item:(%d+)")) then
        Say("You can't ask for the same item you're offering.") return false
    end
    local t = TipText(link)      -- items that bind on pickup can never be traded to you
    if t and (t:find("binds when picked up", 1, true) or t:find("quest item", 1, true)) then
        Say(link .. " is soulbound, so it can't be traded. Pick a tradable artifact.") return false
    end
    wantArt = id; aimAt = "offer"
    UpdateWant(); UpdatePriceHint()
    return true
end

wantSlot:SetScript("OnReceiveDrag", function()
    local kind, _, link = GetCursorInfo()
    if kind == "item" and link then SetWantArt(link); ClearCursor() end
end)
wantSlot:SetScript("OnClick", function(self, btn)
    local kind, _, link = GetCursorInfo()
    if kind == "item" and link then SetWantArt(link); ClearCursor() return end
    if btn == "RightButton" then wantArt = nil end
    aimAt = "want"; UpdateWant(); UpdatePriceHint()
end)
wantSlot:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if wantArt then
        pcall(GameTooltip.SetHyperlink, GameTooltip, "item:" .. wantArt)
    else
        GameTooltip:SetText("Artifact wanted in return", 1, 0.82, 0)
        GameTooltip:AddLine("Click this slot, then shift-click the artifact you want (from chat, your bags or the Browse tab), or drag it here. Right-click clears it.", 1, 1, 1, true)
    end
    GameTooltip:Show()
end)
wantSlot:SetScript("OnLeave", function() GameTooltip:Hide() end)

-- true if this item can be listed; otherwise tells the player why
local function CanSell(link)
    if TradableCount(link) > 0 then return true end
    if GetItemCount(link) > 0 then Say(link .. " is soulbound (or otherwise untradable) and can't be listed.")
    else Say("You don't have " .. link .. " in your bags.") end
    return false
end

local function SetSellItem(link)
    if not CanSell(link) then return false end
    if sellLink and ItemString(sellLink) ~= ItemString(link) then
        -- switching items: don't carry the previous item's price, note or quantity across
        priceEdit:SetText(""); noteEdit:SetText(""); qtyEdit:SetText("1")
    end
    sellLink = link
    local tex = select(10, GetItemInfo(link))
    slot.icon:SetTexture(tex or "Interface\\Icons\\INV_Misc_QuestionMark")
    local cr, cg, cb = RarityRGB(LinkRarity(link))
    slot.rar:SetBackdropBorderColor(cr, cg, cb, 1); slot.rar:Show()
    local have = TradableCount(link)
    slotName:SetText(link .. "\n|cff7a8a8aYou have " .. have .. "\nRight-click to remove|r")
    local ex = db.mine[MakeKey(me, link)]
    if ex and strtrim(priceEdit:GetText()) == "" then
        SetSellCurrency(ex.cur)
        wantArt = ex.want
        priceEdit:SetText(sellCur and tostring(ex.price) or ""); qtyEdit:SetText(ex.qty); noteEdit:SetText(ex.note or "")
    end
    if sellCur == "art" and not wantArt then aimAt = "want" end
    UpdateWant()
    RefreshPostLabel()
    UpdatePriceHint()
    Refresh()
    return true
end

local function ClearSell()
    sellLink = nil
    slot.icon:SetTexture(nil); slot.rar:Hide()
    slotName:SetText(SLOT_HINT)
    priceEdit:SetText(""); noteEdit:SetText(""); qtyEdit:SetText("1")
    SetSellCurrency(nil)
    RefreshPostLabel()
    UpdatePriceHint()
    Refresh()
end
cancelBtn:SetScript("OnClick", ClearSell)

local function SlotReceive(self, btn)
    if btn == "RightButton" and not CursorHasItem() then ClearSell() return end
    local kind, id, link = GetCursorInfo()
    if kind == "item" and link then SetSellItem(link); ClearCursor()
    else aimAt = "offer"; UpdateWant() end
end
slot:SetScript("OnReceiveDrag", SlotReceive)
slot:SetScript("OnClick", SlotReceive)
slot:SetScript("OnEnter", function(self)
    if not sellLink then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    pcall(GameTooltip.SetHyperlink, GameTooltip, ItemString(sellLink) or sellLink)
    GameTooltip:Show()
end)
slot:SetScript("OnLeave", function() GameTooltip:Hide() end)

hooksecurefunc("ChatEdit_InsertLink", function(link)
    if not (f:IsShown() and link and link:find("|Hitem:")) or ChatBoxFocused() then return end
    if sell:IsVisible() then
        if sellCur == "art" and aimAt == "want" then SetWantArt(link) else SetSellItem(link) end
    else UI.nameEdit:SetText(ItemName(link)) end
end)

local function ListItem()
    if not sellLink then Say("Drop an item into the slot first.") return end
    if not sellCur then Say("Pick a currency from the dropdown first.") return end
    local price
    if sellCur == "art" then
        if not wantArt then Say("Click the artifact slot, then shift-click the artifact you want in return.") return end
        if wantArt == tonumber(sellLink:match("item:(%d+)")) then
            Say("You can't ask for the same item you're offering.") return
        end
        local txt = strtrim(priceEdit:GetText())
        local n = (txt == "") and 1 or tonumber(txt)
        price = (n and n >= 1 and n <= 99) and floor(n) or nil
        if not price then Say("Enter how many of that artifact you want (1-99).") return end
    else
        local n = tonumber(strtrim(priceEdit:GetText()))
        price = (n and n >= 1 and n <= 99999) and floor(n) or nil
        if not price then
            Say("Enter a whole number of " .. CurInfo(sellCur).name .. " (1-99999).")
            return
        end
    end
    local qty = tonumber(qtyEdit:GetText()) or 1
    if qty < 1 then qty = 1 end
    local have = TradableCount(sellLink)
    if have == 0 then CanSell(sellLink) return end
    if qty > have then qty = have; Say("You only have " .. have .. " tradable - listing that many.") end
    if AddListing(sellLink, price, qty, noteEdit:GetText(), sellCur, wantArt) then
        Say("Listed " .. sellLink .. " x" .. qty .. " for " .. AmountPlain(sellCur, price, wantArt) .. " each.")
        ClearSell()
    end
end
postBtn:SetScript("OnClick", ListItem)
for _, e in ipairs({ priceEdit, qtyEdit, noteEdit }) do e:SetScript("OnEnterPressed", ListItem) end
ChainTab({ priceEdit, qtyEdit, noteEdit })

-- "My Active Offers" (right side of the My Offer tab)
UI.mineMain = Panel(sell, 331, 192, 1279, 697)
UI.mineMain:EnableMouse(true); UI.mineMain:EnableMouseWheel(true)
UI.mineMain:RegisterForDrag("LeftButton")
UI.mineMain:SetScript("OnDragStart", function() f:StartMoving() end)
UI.mineMain:SetScript("OnDragStop", function() f:StopMovingOrSizing() end)
local mh = CreateFrame("Frame", nil, UI.mineMain)
mh:SetPoint("TOPLEFT", 5, -5); mh:SetPoint("TOPRIGHT", -5, -5); mh:SetHeight(PX(31))
Flat(mh, COL.header, COL.header, "bar")
local m1 = mh:CreateFontString(nil, "OVERLAY", "GameFontNormal")
m1:SetPoint("LEFT", PX(20), 0); m1:SetText("MY OFFERS"); UI.Fancy(m1, 14, 0.98, 0.84, 0.48)
UI.mineText = mh:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
UI.mineText:SetPoint("LEFT", m1, "RIGHT", 10, 0)
do
    local function Head(text, x)
        local h = mh:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        h:SetPoint("LEFT", PX(x), 0); h:SetText(text); UI.Fancy(h, 14, 0.98, 0.84, 0.48)
    end
    Head("WANTED IN RETURN", 424); Head("STATUS", 704)
end
do
    local l = mh:CreateTexture(nil, "OVERLAY")
    UI.Fade(l, COL.border[1], COL.border[2], COL.border[3])
    l:SetHeight(8); l:SetPoint("BOTTOMLEFT", 0, 0); l:SetPoint("BOTTOMRIGHT", 0, 0)
end

-- footer rule + pager ("Page 1 of N" [<] [>]) at the bottom right
Rule(UI.mineMain, "TOPLEFT", f, "TOPLEFT", PX(332), -PX(666), PX(946))
UI.minePager = MakePager(UI.mineMain, 1186, 681)
UI.mineMain:SetScript("OnMouseWheel", function(self, d) UI.minePager:Wheel(d) end)

UI.mineSummary = UI.mineMain:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
UI.mineSummary:SetPoint("LEFT", f, "TOPLEFT", PX(351), -PX(681))

-- faint outlines where further offers will go, so an empty list explains itself
UI.ghosts = {}
for i = 1, NUM_ROWS do
    local g = CreateFrame("Frame", nil, sell)
    g:SetWidth(PX(924)); g:SetHeight(PX(64))
    g:SetPoint("TOPLEFT", f, "TOPLEFT", PX(343), -PX(RowY(i)))
    Flat(g, { 0.02, 0.09, 0.10, 0.55 }, { 0.07, 0.20, 0.23 })
    g.text = g:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    g.text:SetPoint("CENTER", 0, 0)
    g:Hide()
    UI.ghosts[i] = g
end

-- same card as Browse:  [icon] item  <->  wanted | status      [Delete Offer]
--                                                              [Edit Offer  ]
UI.mineRows = {}
for i = 1, NUM_ROWS do
    local r = MakeCard(sell, PX(924), PX(388), PX(412), PX(682))
    r:SetPoint("TOPLEFT", f, "TOPLEFT", PX(343), -PX(RowY(i)))
    local sx, sw = PX(682) + 12, PX(137) - 14
    r.st1 = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    r.st1:SetPoint("TOPLEFT", sx, -9); r.st1:SetWidth(sw); r.st1:SetJustifyH("LEFT")
    r.st2 = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    r.st2:SetPoint("TOPLEFT", sx, -25); r.st2:SetWidth(sw); r.st2:SetJustifyH("LEFT")
    r.st3 = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    r.st3:SetPoint("TOPLEFT", sx, -38); r.st3:SetWidth(sw); r.st3:SetJustifyH("LEFT")

    r.edit = MakeButton(r, PX(92), PX(23), "Edit Offer", true)
    r.edit:SetPoint("TOPRIGHT", r, "TOPRIGHT", -PX(12), -PX(6))
    r.edit:SetScript("OnClick", function() if r.key then EditOffer(r.key) end end)
    r.remove = MakeButton(r, PX(92), PX(23), "Delete Offer")
    r.remove:SetPoint("TOPRIGHT", r, "TOPRIGHT", -PX(12), -PX(34))
    r.remove:SetScript("OnClick", function()
        if not r.key then return end
        -- first click arms the button, a second within 3 seconds deletes
        if r.armed == r.key and GetTime() < r.armedUntil then
            r.armed = nil
            RemoveListing(r.key)
        else
            r.armed, r.armedUntil = r.key, GetTime() + 3
            Refresh(); After(3.1, Refresh)
        end
    end)
    r:SetScript("OnClick", function(self)
        if self.data and IsShiftKeyDown() then ChatEdit_InsertLink(self.data.link) end
    end)
    UI.mineRows[i] = r
end

function EditOffer(key)
    local l = db.mine[key]
    if not l then return end
    ShowTab("sell")
    if not SetSellItem(l.link) then return end
    SetSellCurrency(l.cur)
    wantArt = l.want; aimAt = "offer"; UpdateWant()
    priceEdit:SetText(sellCur and tostring(l.price) or ""); qtyEdit:SetText(l.qty); noteEdit:SetText(l.note or "")
    RefreshPostLabel()
    UpdatePriceHint()
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------
function DoRefresh()
    F.budget = 6
    local now = GetTime()

    if browse:IsShown() then
        local list, sellers, seen, total = {}, 0, {}, 0
        for _, l in pairs(Market) do
            total = total + 1
            if Matches(l) then tinsert(list, l) end
            if not seen[l.seller] then seen[l.seller] = true; sellers = sellers + 1 end
        end
        local sk = F.sort
        table.sort(list, function(a, b)
            if sk ~= "name" and sk ~= "new" then
                local ca, cb = CurOrder(a.cur), CurOrder(b.cur)
                if ca ~= cb then return ca < cb end
            end
            if sk == "name" then
                local an, bn = ItemName(a.link), ItemName(b.link)
                if an ~= bn then return an < bn end
            elseif sk == "new" then
                local fa, fb = a.first or a.seen, b.first or b.seen
                if fa ~= fb then return fa > fb end
            elseif sk == "price_desc" then
                if a.price ~= b.price then return a.price > b.price end
            end
            if a.price ~= b.price then return a.price < b.price end
            return a.seller < b.seller
        end)
        local sig = table.concat({ tostring(F.name), tostring(F.stat), tostring(F.rarity), tostring(F.cat),
            tostring(F.minIlvl), tostring(F.minPrice), tostring(F.maxPrice), tostring(F.curFilter),
            tostring(F.activeOnly), tostring(F.hideMine), tostring(F.listedWithin), tostring(F.sort) }, "|")
        if sig ~= UI.lastSig then UI.lastSig = sig; UI.pager.page = 1 end
        local pages = max(1, ceil(#list / NUM_ROWS))
        local page = min(max(UI.pager.page, 1), pages)
        UI.pager:Set(page, pages)
        local offset = (page - 1) * NUM_ROWS

        -- lowest price for each item + currency, to flag the best offer when there is competition
        local best, rivals = {}, {}
        local function PriceKey(o) return ItemName(o.link) .. "|" .. (o.cur or "g") .. "|" .. tostring(o.want) end
        for _, o in pairs(Market) do
            local k = PriceKey(o)
            rivals[k] = (rivals[k] or 0) + 1
            if not best[k] or o.price < best[k] then best[k] = o.price end
        end

        local active = 0
        local function Count(on) if on and on ~= "" and on ~= 0 then active = active + 1 end end
        Count(F.name); Count(F.stat); Count(F.rarity); Count(F.cat); Count(F.minIlvl); Count(F.curFilter)
        Count(F.minPrice); Count(F.maxPrice); Count(F.activeOnly); Count(F.listedWithin); Count(F.hideMine)
        UI.clearBtn:SetText(active > 0 and ("CLEAR (" .. active .. ")") or "CLEAR")

        for _, e in ipairs({ UI.minEdit, UI.maxEdit }) do
            e:SetAlpha(F.curFilter and 1 or 0.4)
            e:EnableMouse(F.curFilter and true or false)
            if not F.curFilter then e:ClearFocus() end
        end

        if #list > 0 then UI.empty:Hide()
        else
            if total == 0 then
                UI.empty:SetText("No offers yet.\n\nPress SEARCH to ask other players for their listings.")
            else
                UI.empty:SetText("No offers match your filters.\n\nPress CLEAR to see all " .. total .. ".")
            end
            UI.empty:Show()
        end

        for i = 1, NUM_ROWS do
            local r, l = UI.rows[i], list[i + offset]
            if l then
                FillCardCommon(r, l)
                local k = PriceKey(l)
                SetPrice(r, l, (rivals[k] > 1 and l.price == best[k]) and "|cff55ff55Best price|r" or nil)
                local mine = l.seller == me
                r.base = mine and { 0.11, 0.11, 0.08 } or COL.card
                r.edgeCol = mine and COL.bronze or COL.dim
                Flat(r, r.base, r.edgeCol)
                local subTxt = "Listed " .. Ago(now - (l.first or l.seen))
                if l.note and l.note ~= "" then subTxt = subTxt .. "  -  |cffe0c070\"" .. Utf8Cut(l.note, 24) .. "\"|r" end
                r.sub:SetText(subTxt)
                if l.seller == me then
                    r.seller:SetText("|cffffd100You|r")
                    r.dot:SetVertexColor(1, 0.82, 0); r.state:SetText("|cffffd100Your offer|r")
                    r.btn:SetText("Edit"); r.btn:Show()
                else
                    r.seller:SetText(l.seller)
                    if now - l.seen <= ACTIVE_WINDOW then
                        r.dot:SetVertexColor(0.3, 1, 0.3); r.state:SetText("|cff55ff55Online|r")
                    else
                        r.dot:SetVertexColor(1, 0.8, 0.2); r.state:SetText("|cffffcc33Away|r")
                    end
                    local sent = l.lastWhisper and now - l.lastWhisper < BUY_COOLDOWN
                    r.btn:SetText(sent and "Sent" or "Whisper")
                    r.btn:Show()
                end
                r:Show()
            else
                r.data = nil; r:Hide()
            end
        end
        local shown = (#list == total) and (total .. " offers") or (#list .. " of " .. total .. " offers")
        UI.resultText:SetText(shown .. "  |cff808080-  " .. sellers .. (sellers == 1 and " seller|r" or " sellers|r"))
    else
        local arr = {}
        for key, l in pairs(db.mine) do tinsert(arr, { key = key, l = l }) end
        table.sort(arr, function(a, b) return ItemName(a.l.link) < ItemName(b.l.link) end)
        UI.mineText:SetText("|cff808080" .. #arr .. " / " .. MAX_MINE .. "|r")
        local undercut = 0
        for _, e in ipairs(arr) do
            local n, low = PriceCheck(e.l.link, e.l.cur, e.l.want)
            if n and low < e.l.price then undercut = undercut + 1 end
        end
        if #arr == 0 then UI.mineSummary:SetText("")
        elseif undercut == 0 then UI.mineSummary:SetText("|cff55ff55None of your offers are undercut|r")
        else UI.mineSummary:SetText("|cffff6a5a" .. undercut .. (undercut == 1 and " offer is" or " offers are") .. " undercut|r") end
        RefreshPostLabel()
        local editKey = sellLink and MakeKey(me, sellLink)
        local pages = max(1, ceil(#arr / NUM_ROWS))
        local page = min(max(UI.minePager.page, 1), pages)
        UI.minePager:Set(page, pages)
        local offset = (page - 1) * NUM_ROWS
        for i = 1, NUM_ROWS do
            local r, e = UI.mineRows[i], arr[i + offset]
            if e then
                local l = e.l
                r.key = e.key
                FillCardCommon(r, l)
                SetPrice(r, l)
                r.remove:SetText((r.armed == e.key and now < r.armedUntil) and "|cffff6a5aConfirm?|r" or "Delete Offer")
                local n, low = PriceCheck(l.link, l.cur, l.want)
                local isUndercut = n and low < l.price
                local editing = e.key == editKey
                r.base = editing and { 0.05, 0.22, 0.25 } or COL.card
                r.edgeCol = editing and COL.cyan or (isUndercut and { 0.55, 0.22, 0.18 }) or COL.dim
                Flat(r, r.base, r.edgeCol)
                r.edit:SetText(editing and "Editing..." or "Edit Offer")
                if isUndercut then
                    r.sub:SetText("|cffff6a5aCheaper listing exists: " .. AmountPlain(l.cur, low, l.want) .. "|r")
                    r.st1:SetText("|cffff6a5aUndercut|r")
                elseif n then
                    r.sub:SetText(n .. (n == 1 and " other offer" or " other offers") .. " for this item")
                    r.st1:SetText("|cff55ff55Lowest price|r")
                else
                    r.sub:SetText((l.note and l.note ~= "") and ("|cffe0c070\"" .. Utf8Cut(l.note, 40) .. "\"|r")
                                  or "Nobody else is offering this")
                    r.st1:SetText("|cff55ff55Only seller|r")
                end
                r.st2:SetText("Selling " .. l.qty)
                r.st3:SetText("You have " .. TradableCount(l.link))
                r:Show()
            else
                r.data = nil; r.key = nil; r:Hide()
            end
            local g = UI.ghosts[i]
            if e then g:Hide()
            else
                if i == #arr + 1 then
                    g.text:SetText(#arr == 0
                        and "|cffffd100You have no offers yet.|r  Choose an item on the left, set what you want, then press POST OFFER."
                        or "+  Shift-click an item in your bags to add another offer")
                else g.text:SetText("") end
                g:Show()
            end
        end
        UpdateWant()
        UpdatePriceHint()
    end
end

f:SetScript("OnShow", function()
    PlaySound("igCharacterInfoOpen")
    UIFrameFadeIn(f, 0.2, 0, 1)
    Refresh()
end)
f:SetScript("OnHide", function() PlaySound("igCharacterInfoClose") end)

---------------------------------------------------------------------------
-- Incoming trade notifications (seller side)
---------------------------------------------------------------------------
local N = { list = {}, rows = {} }
N.frame = CreateFrame("Frame", "HoTMarketNotify", UIParent)
N.frame:SetWidth(340); N.frame:SetHeight(MAX_NOTIFY * 64)
N.frame:SetPoint("LEFT", UIParent, "LEFT", 20, 120)
N.frame:SetMovable(true)
N.frame:SetUserPlaced(true)
N.frame:SetFrameStrata("DIALOG")

local function LayoutNotify()
    for i = 1, MAX_NOTIFY do
        local r, d = N.rows[i], N.list[i]
        if d then
            r.d = d
            local cr, cg, cb = RarityRGB(LinkRarity(d.link))
            r.bar:SetVertexColor(cr, cg, cb)
            r.t1:SetText("|cffffd100" .. d.buyer .. "|r wants to buy")
            local l = db.mine[d.key]
            r.t2:SetText(d.link .. (l and ("   " .. AmountStr(l.cur, l.price, l.want)) or ""))
            r:Show()
        else
            r.d = nil; r:Hide()
        end
    end
end

local function DismissNotify(d)
    for i, x in ipairs(N.list) do if x == d then tremove(N.list, i) break end end
    LayoutNotify()
end

for i = 1, MAX_NOTIFY do
    local r = CreateFrame("Frame", nil, N.frame)
    r:SetWidth(340); r:SetHeight(60)
    r:SetPoint("TOPLEFT", 0, -(i - 1) * 64)
    Flat(r, { 0.05, 0.16, 0.18, 0.97 }, COL.border, "panel")
    r.bar = r:CreateTexture(nil, "ARTWORK")
    r.bar:SetTexture("Interface\\Buttons\\WHITE8X8")
    r.bar:SetWidth(3); r.bar:SetPoint("TOPLEFT", 1, -1); r.bar:SetPoint("BOTTOMLEFT", 1, 1)
    r:EnableMouse(true); r:RegisterForDrag("LeftButton")
    r:SetScript("OnDragStart", function() N.frame:StartMoving() end)
    r:SetScript("OnDragStop", function() N.frame:StopMovingOrSizing() end)
    r.t1 = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    r.t1:SetPoint("TOPLEFT", 10, -7)
    r.t2 = r:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    r.t2:SetPoint("TOPLEFT", 10, -21); r.t2:SetWidth(322); r.t2:SetJustifyH("LEFT")
    r:SetScript("OnEnter", function(self)
        if not self.d then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        pcall(GameTooltip.SetHyperlink, GameTooltip, ItemString(self.d.link) or self.d.link)
        GameTooltip:Show()
    end)
    r:SetScript("OnLeave", function() GameTooltip:Hide() end)

    local function Btn(text, x, fn, primary)
        local b = MakeButton(r, 60, 18, text, primary)
        b:SetPoint("BOTTOMLEFT", x, 6)
        b:SetScript("OnClick", function() if r.d then fn(r.d) end end)
        return b
    end
    Btn("Invite", 10, function(d) InviteUnit(d.buyer) end, true)
    Btn("Trade", 74, function(d)
        TargetByName(d.buyer, true)
        if UnitExists("target") and UnitName("target") == d.buyer then InitiateTrade("target")
        else Say(d.buyer .. " isn't nearby - invite them or meet up first.") end
    end)
    Btn("Reply", 138, function(d)
        SendChatMessage("Hi, still available!", "WHISPER", nil, d.buyer)
    end)
    Btn("Sold", 202, function(d) SoldOne(d.key); DismissNotify(d) end)
    Btn("X", 266, function(d) DismissNotify(d) end)
    r:Hide()
    N.rows[i] = r
end

local function Notify(buyer, link, key)
    PlaySound("TellMessage")
    for _, d in ipairs(N.list) do
        if d.buyer == buyer and d.key == key then return end
    end
    if #N.list >= MAX_NOTIFY then tremove(N.list, 1) end
    tinsert(N.list, { buyer = buyer, link = link, key = key })
    LayoutNotify()
end

---------------------------------------------------------------------------
-- Minimap button
---------------------------------------------------------------------------
local PlaceMinimap
do
local mb = CreateFrame("Button", "HoTMarketMinimapButton", Minimap)
mb:SetWidth(31); mb:SetHeight(31)
mb:SetFrameStrata("MEDIUM"); mb:SetFrameLevel(8)
mb:RegisterForClicks("LeftButtonUp", "RightButtonUp")
mb:RegisterForDrag("LeftButton")
mb:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
local mbIcon = mb:CreateTexture(nil, "BACKGROUND")
mbIcon:SetWidth(20); mbIcon:SetHeight(20); mbIcon:SetPoint("TOPLEFT", 7, -5)
mbIcon:SetTexture("Interface\\Icons\\INV_Misc_Coin_01")
local mbBorder = mb:CreateTexture(nil, "OVERLAY")
mbBorder:SetWidth(53); mbBorder:SetHeight(53); mbBorder:SetPoint("TOPLEFT")
mbBorder:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")

function PlaceMinimap()
    local a = math.rad((db and db.mmAngle) or 200)
    mb:ClearAllPoints()
    mb:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * 80, math.sin(a) * 80)
end
mb:SetScript("OnDragStart", function(self)
    self:SetScript("OnUpdate", function()
        local mx, my = Minimap:GetCenter()
        local px, py = GetCursorPosition()
        local s = Minimap:GetEffectiveScale()
        db.mmAngle = math.deg(math.atan2(py / s - my, px / s - mx))
        PlaceMinimap()
    end)
end)
mb:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
mb:SetScript("OnClick", function(self, btn)
    if btn == "RightButton" then f:Show(); ShowTab("sell")
    elseif f:IsShown() then f:Hide() else f:Show(); ShowTab("browse") end
end)
mb:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_LEFT")
    GameTooltip:AddLine("Hours of Twilight Market")
    local n = 0; for _ in pairs(Market) do n = n + 1 end
    GameTooltip:AddLine(n .. " listings known", 1, 1, 1)
    GameTooltip:AddLine("Left-click: browse   Right-click: sell", 0.7, 0.7, 0.7)
    GameTooltip:Show()
end)
mb:SetScript("OnLeave", function() GameTooltip:Hide() end)
end

---------------------------------------------------------------------------
-- Events & slash commands
---------------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_ENTERING_WORLD")
ev:RegisterEvent("CHAT_MSG_CHANNEL")
ev:RegisterEvent("CHAT_MSG_WHISPER")
ev:RegisterEvent("BAG_UPDATE")
ev:RegisterEvent("PLAYER_LOGOUT")
pcall(ev.RegisterEvent, ev, "GET_ITEM_INFO_RECEIVED")
ev:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        if (...) ~= "HoTMarket" then return end
        HoTMarketDB = HoTMarketDB or {}
        db = HoTMarketDB
        db.cur = db.cur or {}
        if db.scale then f:SetScale(db.scale) end
        me = UnitName("player")
        -- offers are stored per character (and realm).  Versions up to 3.7 kept one account-wide
        -- list; each entry there records the character that last loaded it, so hand it back to them.
        db.chars = db.chars or {}
        local realm = GetRealmName()
        local function Store(name)
            local k = realm .. " - " .. name
            db.chars[k] = db.chars[k] or {}
            return db.chars[k]
        end
        for key, l in pairs(db.mine or {}) do
            local owner = l.seller or me
            Store(owner)[key] = l
        end
        db.mine = Store(me)     -- the rest of the addon reads db.mine; re-pointed at each login
        local now = GetTime()
        for key, l in pairs(db.mine) do l.seller = me; l.seen = now; l.first = now; Market[key] = l end
        PlaceMinimap()
        ShowTab("browse"); f:Hide()
    elseif event == "PLAYER_ENTERING_WORLD" then
        if #catOpts == 1 then
            local classes = { GetAuctionItemClasses() }
            for _, c in ipairs(classes) do tinsert(catOpts, { label = c, value = c }) end
        end
        -- this event fires again after every loading screen; the timers must only start once
        if not F.started then
            F.started = true
            StartNetwork()
            After(HEARTBEAT, Heartbeat)
            After(30, Sweep)
            After(10, ScanCurrencies)
            After(60, KeepJoined)
            After(60, function() F.ready = true; PruneMine() end)
        end
    elseif event == "CHAT_MSG_CHANNEL" then
        local msg, sender, _, _, _, _, _, _, channelName = ...
        if msg and msg:sub(1, #PREFIX) == PREFIX and IsOurChannel(channelName) then
            HandleMessage(sender, msg)
        end
    elseif event == "CHAT_MSG_WHISPER" then
        local msg, author = ...
        if msg and msg:find("[HoT Market]", 1, true) then
            local link = msg:match("(|c%x+|Hitem:[%-%d:]+|h%[.-%]|h|r)")
            if link then
                local key = MakeKey(me, link)
                if db.mine[key] then Notify(author, link, key) end
            end
        end
    elseif event == "PLAYER_LOGOUT" then
        if db then db.mine = nil end
    elseif event == "BAG_UPDATE" then
        bagStale = true
        F.bagDirty = true
    elseif event == "GET_ITEM_INFO_RECEIVED" then
        if f:IsShown() then Refresh() end
    end
end)

BINDING_HEADER_HOTM = "Hours of Twilight Market"
BINDING_NAME_HOTM_TOGGLE = "Toggle Market window"
function HoTMarket_Toggle()
    if f:IsShown() then f:Hide() else f:Show(); ShowTab("browse") end
end

SLASH_HOTM1 = "/hotm"
SLASH_HOTM2 = "/market"
SlashCmdList["HOTM"] = function(arg)
    arg = strtrim(arg or "")
    local low = strlower(arg)
    if low == "" then HoTMarket_Toggle()
    elseif low == "sell" then f:Show(); ShowTab("sell")
    elseif low == "refresh" then
        local now = GetTime()
        if now - (F.lastSync or 0) < 30 then Say("Please wait a few seconds before refreshing again.")
        else F.lastSync = now; Send(PREFIX .. "Q"); Say("Requested listings from other players.") end
    elseif low == "currencies" then
        for _, c in ipairs(CURRENCIES) do
            Say(c.code .. " = " .. c.name .. (db.cur[c.code] and "  (item linked)" or ""))
        end
        Say("To link the real item/icon: /hotm setcurrency <code> and then shift-click the item.")
    elseif low:find("^setcurrency") then
        local code, rest = arg:match("^%S+%s+(%S+)%s*(.*)$")
        local id = rest and tonumber(rest:match("item:(%d+)"))
        code = code and strlower(code)
        if code and CUR_BY_CODE[code] and code ~= "g" and id then
            db.cur[code] = id
            Say("Linked " .. CUR_BY_CODE[code].name .. " to item " .. id .. ".")
            Refresh()
        else
            Say("Usage: /hotm setcurrency <scu|sex|sma|sfa|cur|exc|maj|fab|fac|unm> [shift-click the item]")
        end
    elseif low:find("^scale") then
        local v = tonumber(low:match("^scale%s+([%d%.]+)"))
        if v and v >= 0.5 and v <= 1.5 then db.scale = v; f:SetScale(v); Say("Window scale set to " .. v .. ".")
        else Say("Usage: /hotm scale <0.5 - 1.5>   (current: " .. (db.scale or 1) .. ")") end
    elseif low == "status" then
        local n, sellers, seen, mine = 0, 0, {}, 0
        for _, l in pairs(Market) do
            n = n + 1
            if not seen[l.seller] then seen[l.seller] = true; sellers = sellers + 1 end
        end
        for _ in pairs(db.mine) do mine = mine + 1 end
        local mins = max(1, (GetTime() - NetStats.since) / 60)
        local ch = GetChannelName(CHANNEL)
        Say(string.format("%d listings from %d sellers (you have %d).", n, sellers, mine))
        Say(string.format("Channel %s. Heard %d messages (%.1f/min), sent %d, %d waiting to send.",
            (ch and ch > 0) and ("#" .. ch) or "NOT JOINED", NetStats.recv, NetStats.recv / mins, NetStats.sent, #queue))
    elseif low == "clear" then f:Show(); ShowTab("browse"); ClearFilters()
    elseif low == "help" then
        Say("/hotm - toggle window   /hotm sell - sell tab   /hotm <item name> - search")
        Say("/hotm clear - reset filters   /hotm refresh - re-request listings   /hotm status   /hotm currencies   /hotm scale <0.5-1.5>")
        Say("Shift-click any item to search it (Search tab) or sell it (Sell tab).")
    else f:Show(); ShowTab("browse"); UI.nameEdit:SetText(arg) end
end

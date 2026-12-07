-- Pickpocket Tracker (WoW Forever)
-- Event-driven: no combat log, no always-on OnUpdate.

local ADDON       = ...
local PICK_POCKET = 921          -- Pick Pocket spell ID (name is also checked, see below)
local RESET_TIME  = 8 * 60       -- seconds until a mob can be picked again
local SIZE        = 14           -- nameplate circle size in pixels
local GPH_REFRESH = 1            -- seconds between banner refreshes while tracking runs
local GPH_MIN     = 60           -- seconds of tracked time before GPH is shown

local GetTime, UnitGUID, C_Timer, GetMoney, time = GetTime, UnitGUID, C_Timer, GetMoney, time
local GetNamePlateForUnit = C_NamePlate.GetNamePlateForUnit
local issecret = issecretvalue or function() return false end

local DB                         -- PickpocketTrackerDB (saved)
local picked  = {}               -- [guid]  = expiry (survives the plate scrolling off screen)
local direct  = {}               -- [plate] = expiry (fallback if the game hides the GUID)
local plates  = {}               -- [nameplate unit] = guid or false (visible plates only)
local markers = {}               -- [plate] = marker frame
local hidden  = {}               -- { {secretGUID, expiry}, ... } when the game hides mob IDs
local UnitTokenFromGUID = UnitTokenFromGUID

local function ValidGUID(guid)
    return guid and not issecret(guid)
end

local function Debug(...)
    if DB and DB.debug then print("|cff88ccffPickpocket Tracker debug:|r", ...) end
end

-- Chat message with the addon's name in front.
local function Msg(text)
    print("|cffffd100Pickpocket Tracker:|r " .. text)
end

-- "1 coffer", "3 coffers"
local function Plural(n, word)
    return ("%d %s%s"):format(n, word, n == 1 and "" or "s")
end

-- "Dec 7" or "Dec 7, 2026" (no leading zero on the day)
local function ShortDate(t, withYear)
    local text = date(withYear and "%b %d, %Y" or "%b %d", t)
    return (text:gsub(" 0(%d)", " %1"))
end

local function SpellName(id)
    if C_Spell and C_Spell.GetSpellName then return C_Spell.GetSpellName(id) end
    return GetSpellInfo and (GetSpellInfo(id))
end
local PP_NAME = SpellName(PICK_POCKET) or "Pick Pocket"

local function IsPickPocket(spellID)
    if issecret(spellID) then return false end
    return spellID == PICK_POCKET or SpellName(spellID) == PP_NAME
end

---------------------------------------------------------------------------
-- Nameplate markers
---------------------------------------------------------------------------
local function GetMarker(plate)
    local m = markers[plate]
    if not m then
        -- own child frame, drawn well above the nameplate's own frames
        m = CreateFrame("Frame", nil, plate)
        m:SetSize(SIZE, SIZE)
        m:SetPoint("BOTTOM", plate, "TOP", 0, 2)
        m:SetFrameLevel(plate:GetFrameLevel() + 50)
        local tex = m:CreateTexture(nil, "OVERLAY")
        tex:SetAllPoints()
        tex:SetColorTexture(1, 0.82, 0, 1) -- gold
        local mask = m:CreateMaskTexture()
        mask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask",
            "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
        mask:SetAllPoints(tex)
        tex:AddMaskTexture(mask)
        markers[plate] = m
    end
    return m
end

local function Refresh(unit)
    local plate = GetNamePlateForUnit(unit)
    if not plate then return end
    local now, guid = GetTime(), plates[unit]
    local show = (guid and (picked[guid] or 0) > now) or ((direct[plate] or 0) > now)
    if show and not DB.hideCircles then
        GetMarker(plate):Show()
    elseif markers[plate] then
        markers[plate]:Hide()
    end
end

local function RefreshAll()
    for unit in pairs(plates) do Refresh(unit) end
end

local function MarkTarget(reason)
    if not UnitExists("target") then return end
    local exp = GetTime() + RESET_TIME
    local guid = UnitGUID("target")
    local plate = GetNamePlateForUnit("target")
    if ValidGUID(guid) then
        picked[guid] = exp
    elseif guid then
        hidden[#hidden + 1] = { guid, exp }   -- can't be a table key; kept to hand back to the game
    end
    if plate then direct[plate] = exp end
    Debug(("marked target (%s) guid=%s plate=%s"):format(reason,
        ValidGUID(guid) and "ok" or "HIDDEN", plate and "found" or "NONE"))
    RefreshAll()
    if plate then Refresh("target") end -- target may not be in our table yet
    C_Timer.After(RESET_TIME, function()
        local now = GetTime()
        if ValidGUID(guid) and picked[guid] and picked[guid] <= now then picked[guid] = nil end
        if plate and direct[plate] and direct[plate] <= now then direct[plate] = nil end
        RefreshAll()
    end)
end

-- When IDs are hidden: ask the game which unit each remembered mob is now.
-- Only runs when a nameplate appears and only over unexpired marks (usually a handful).
local function SameUnit(tok, unit)
    if tok == unit then return true end
    local ok, same = pcall(UnitIsUnit, tok, unit)
    return ok and not issecret(same) and same == true
end

local function MatchHidden(unit)
    if #hidden == 0 or not UnitTokenFromGUID then return end
    local plate = GetNamePlateForUnit(unit)
    if not plate then return end
    local now = GetTime()
    for i = #hidden, 1, -1 do
        local e = hidden[i]
        if e[2] <= now then
            table.remove(hidden, i)
        else
            local ok, tok = pcall(UnitTokenFromGUID, e[1])
            if ok and tok and not issecret(tok) and SameUnit(tok, unit) then
                direct[plate] = e[2]
                GetMarker(plate):Show()
                Debug("re-found hidden-ID mob on", unit)
                return
            end
        end
    end
end

local function ResetMarks(quiet)
    wipe(picked); wipe(direct); wipe(hidden)
    RefreshAll()
    if not quiet then Msg("Pickpocket marks cleared.") end
end

---------------------------------------------------------------------------
-- Gold tracking
---------------------------------------------------------------------------
local lastMoney
local atMerchant = false
local atMailbox = false
local inInstance, curMap, curName = false, nil, nil
local BRD_MAP = 230              -- Blackrock Depths

local function IsBRD(map, name)
    return map == BRD_MAP or name == "Blackrock Depths"
end

-- True while you're inside Blackrock Depths (lifetime totals only count BRD).
local function InBRDNow()
    return inInstance and IsBRD(curMap, curName)
end

local UpdateWindow               -- stats window refresh; defined with the window below
local OpenSettings               -- opens Options > AddOns > Pickpocket Tracker; defined below
local OpenWindow                 -- opens/closes the stats window; defined with the window below
local AskNewRun                  -- "start a new BRD run?" popup; defined with the zone code

local function Money(copper)
    copper = math.floor(copper or 0)
    local g = math.floor(copper / 10000)
    local s = math.floor(copper / 100) % 100
    local c = copper % 100
    if g > 0 then
        local gs = BreakUpLargeNumbers and BreakUpLargeNumbers(g) or tostring(g)
        return ("|cffffd700%s|rg |cffc7c7cf%02d|rs"):format(gs, s)
    elseif s > 0 then
        return ("|cffc7c7cf%d|rs |cffeda55f%02d|rc"):format(s, c)
    end
    return ("|cffeda55f%d|rc"):format(c)
end

-- True when Auctionator or TSM is loaded, so auction prices are available.
local function HasAH()
    return (Auctionator and Auctionator.API and Auctionator.API.v1) or (TSM_API and TSM_API.GetCustomPriceValue)
end

local function Elapsed()
    return DB.elapsed + (DB.running and (time() - DB.runStart) or 0)
end

local banner, toggleBtn, resetBtn
local cells, seps = {}, {}       -- banner grid: cells[row][col], seps[row][1..2] ("|")
local COL_GAP = 10               -- space on each side of a "|" separator

local function Clock(secs)
    secs = math.floor(secs or 0)
    return ("%d:%02d:%02d"):format(math.floor(secs / 3600), math.floor(secs / 60) % 60, secs % 60)
end

-- Seconds spent inside a run (only counts time actually inside the instance).
local function RunTime(r)
    return (r.timeIn or 0) + (r.enteredAt and (time() - r.enteredAt) or 0)
end

local function BannerTooltip()
    local tt = GameTooltip
    tt:SetOwner(banner, "ANCHOR_BOTTOM")
    tt:ClearLines()
    tt:AddLine("Pickpocket Tracker")
    local elapsed = Elapsed()
    local total = DB.raw + DB.vendor + DB.ah
    tt:AddLine(" ")
    tt:AddLine(DB.running and "Session (tracking)" or "Session (paused)", 1, 0.82, 0)
    tt:AddDoubleLine("Raw (coin)", Money(DB.raw), 1, 1, 1)
    tt:AddDoubleLine("Sellables (items)", Money(DB.vendor + DB.ah), 1, 1, 1)
    if HasAH() then
        tt:AddDoubleLine("    Best sold to a vendor", Money(DB.vendor), 0.7, 0.7, 0.7)
        tt:AddDoubleLine("    Best sold on the AH", Money(DB.ah), 0.7, 0.7, 0.7)
    end
    tt:AddDoubleLine("Total", Money(total), 1, 1, 1)
    tt:AddDoubleLine("Time tracked", Clock(elapsed), 1, 1, 1, 1, 1, 1)
    tt:AddDoubleLine("Gold per hour", elapsed >= GPH_MIN and Money(total / elapsed * 3600) or "--", 1, 1, 1, 1, 1, 1)
    local r = DB.inst
    if r.name then
        tt:AddLine(" ")
        tt:AddLine("Current run: " .. r.name, 1, 0.82, 0)
        tt:AddDoubleLine("Raw (coin)", Money(r.coin), 1, 1, 1)
        tt:AddDoubleLine("Sellables (items)", Money((r.vendor or 0) + (r.ah or 0)), 1, 1, 1)
        tt:AddDoubleLine("Total", Money(r.gold), 1, 1, 1)
        tt:AddDoubleLine("Time inside", Clock(RunTime(r)), 1, 1, 1, 1, 1, 1)
        tt:AddDoubleLine("Coffers opened", r.coffers or 0, 1, 1, 1, 1, 1, 1)
    end
    tt:AddLine(" ")
    tt:AddDoubleLine("Lifetime total (BRD)", Money(DB.life.coin + DB.life.vendor + DB.life.ah), 1, 0.82, 0)
    tt:AddLine(" ")
    tt:AddLine("Click to open the stats window. Drag to move.", 0.6, 0.6, 0.6, true)
    tt:Show()
end

local function UpdateBanner()
    if not banner or not banner:IsShown() then return end
    if GameTooltip:IsOwned(banner) then BannerTooltip() end
    local elapsed = Elapsed()
    local total = DB.raw + DB.vendor + DB.ah
    local gph = elapsed >= GPH_MIN and Money(total / elapsed * 3600) or "--"
    local inst = "Current Instance: " .. (DB.inst.name and Money(DB.inst.gold) or "--")
    local state = DB.running and "" or "  |cff999999(paused)|r"
    local text = {
        { "Raw: " .. Money(DB.raw), "Sellables: " .. Money(DB.vendor + DB.ah), "Total: " .. Money(total) },
        { inst, "Time: " .. Clock(elapsed), "GPH: " .. gph .. state },
    }
    -- Each column is as wide as its wider cell, so both lines end at the same
    -- point and the separators line up.
    local x = 0
    for col = 1, 3 do
        local w = 0
        for row = 1, 2 do
            cells[row][col]:SetText(text[row][col])
            w = math.max(w, cells[row][col]:GetStringWidth())
        end
        for row = 1, 2 do
            cells[row][col]:SetPoint("LEFT", cells[row].anchor, "RIGHT", 9 + x, 0)
            if col < 3 then seps[row][col]:SetPoint("LEFT", cells[row].anchor, "RIGHT", 9 + x + w + COL_GAP, 0) end
        end
        x = x + w + (col < 3 and (COL_GAP * 2 + seps[1][1]:GetStringWidth()) or 0)
    end
    toggleBtn:SetText(DB.running and "Pause" or "Start")
    banner:SetWidth(x + toggleBtn:GetWidth() + 24)
end

-- Buckets: Raw = coin, Vendor = items valued at vendor price, AH = items valued
-- at auction price (when that beats vendor). All three only count while running;
-- GPH uses their sum. Instance gold (everything) always counts.
local function AddEarned(copper, wasInInstance, bucket, wasInBRD)
    if not copper or copper <= 0 then return end
    if DB.running then
        if bucket == "vendor" then DB.vendor = DB.vendor + copper
        elseif bucket == "ah" then DB.ah = DB.ah + copper
        else DB.raw = DB.raw + copper end
    end
    local key = bucket or "coin"
    if wasInInstance then
        DB.inst.gold = DB.inst.gold + copper
        DB.inst[key] = (DB.inst[key] or 0) + copper
    end
    if wasInBRD then
        DB.life[key] = DB.life[key] + copper       -- lifetime totals: BRD only, even while paused
    end
    UpdateBanner()
    if UpdateWindow then UpdateWindow() end
end

local function StartGPH()
    if DB.running then return end
    DB.running, DB.runStart = true, time()
    UpdateBanner()
end

local function PauseGPH()
    if not DB.running then return end
    DB.elapsed = DB.elapsed + (time() - DB.runStart)
    DB.running = false
    UpdateBanner()
end

local function ToggleGPH()
    if DB.running then PauseGPH() else StartGPH() end
end

-- Save the finished run to history (kept to the most recent 300 runs).
local function ArchiveRun(r)
    if not r or not r.name then return end
    local secs = RunTime(r)
    if (r.gold or 0) <= 0 and secs < 60 then return end
    table.insert(DB.history, {
        map = r.map, name = r.name, date = r.started or time(), time = secs,
        gold = r.gold or 0, coin = r.coin or 0, vendor = r.vendor or 0, ah = r.ah or 0,
        coffers = r.coffers or 0,
    })
    while #DB.history > 300 do table.remove(DB.history, 1) end
end

local function NewInstance(map, name, zone)
    ArchiveRun(DB.inst)
    DB.inst = { map = map, name = name, zone = zone, gold = 0, started = time(),
                enteredAt = inInstance and time() or nil }
    UpdateBanner()
    if UpdateWindow then UpdateWindow() end
end

-- Resets only the banner session (Raw, Vendor, AH, time, GPH). Instance runs,
-- run history, coffer stats and lifetime totals are not touched.
local function ResetGold(quiet)
    DB.raw, DB.vendor, DB.ah, DB.elapsed, DB.runStart = 0, 0, 0, 0, time()
    UpdateBanner()
    if not quiet then Msg("Banner reset.") end
end

---------------------------------------------------------------------------
-- BRD coffers (Relic Coffer, Dark Coffer). Stats are kept per coffer type and
-- never cleared by /ppt reset, so the sample keeps growing across sessions.
---------------------------------------------------------------------------
local COFFER_TYPES = { "Relic Coffer", "Dark Coffer" }
local IS_COFFER    = { ["Relic Coffer"] = true, ["Dark Coffer"] = true }
local COFFER_KEY   = 11078        -- Relic Coffer Key
local OPENING      = 6477         -- generic "Opening" cast used on locked objects
local UNKNOWN      = "Unidentified"
local pendingOpen                 -- snapshot taken when an Opening cast starts
local activeCoffer                -- coffer type whose loot is coming in right now
local cofferGrace = 0

local function CofferData(kind)
    local c = DB.coffers[kind]
    if not c then
        c = { opened = 0, coin = 0, items = {} }
        DB.coffers[kind] = c
    end
    return c
end

local function CofferActive()
    if activeCoffer and (cofferGrace == 0 or GetTime() < cofferGrace) then return activeCoffer end
end

local function KeyCount()
    local byID = C_Item.GetItemCount(COFFER_KEY) or 0
    local byName = C_Item.GetItemCount("Relic Coffer Key") or 0   -- in case Forever uses a new item ID
    return math.max(byID, byName)
end

local function InBRD()
    if not inInstance then return false end
    local name, _, _, _, _, _, _, mapID = GetInstanceInfo()
    return IsBRD(mapID, name)
end

-- Name of the object under the mouse, read from the tooltip (nil if unavailable).
local function TooltipName()
    if not GameTooltip:IsShown() then return nil end
    local fs = _G.GameTooltipTextLeft1
    local txt = fs and fs:GetText()
    if txt and not issecret(txt) and txt ~= "" then return txt end
end

-- Name of the object you're about to interact with when using the interact key.
local function SoftInteractName()
    if not UnitExists("softinteract") then return nil end
    local name = UnitName("softinteract")
    if name and not issecret(name) and name ~= "" then return name end
end

local function ObjectName()
    return SoftInteractName() or TooltipName()
end

-- Object ID of the loot window's source, if it's a world object.
local function LootObjectID()
    if not GetLootSourceInfo or GetNumLootItems() == 0 then return nil end
    local guid = GetLootSourceInfo(1)
    if not guid or issecret(guid) then return nil end
    local kind, _, _, _, _, id = strsplit("-", guid)
    if kind == "GameObject" then return tonumber(id) end
end

-- Called on UNIT_SPELLCAST_SENT: remember what we were opening.
local function OnOpenStart(targetName, spellID)
    local isOpening = not issecret(spellID) and spellID == OPENING
    local name = targetName and not issecret(targetName) and targetName ~= "" and targetName or nil
    if not isOpening and not IS_COFFER[name or ""] then return end
    pendingOpen = { t = GetTime(), keys = KeyCount(), name = name, tip = ObjectName() }
    Debug(("opening: castTarget=%s object=%s keys=%d"):format(
        tostring(pendingOpen.name), tostring(pendingOpen.tip), pendingOpen.keys))
end

-- Called on LOOT_READY: which coffer (if any) is this loot window from?
-- Signals, strongest first: a learned object ID, the object's name (from the cast,
-- or the tooltip at cast time or right now), a Relic Coffer Key being used up,
-- and finally "an Opening cast inside BRD" (counted as Unidentified).
-- Every signal needs the loot to come from a world object, so doors, mobs and
-- lockboxes from your bags never count.
local lootHandled = false        -- LOOT_READY can fire more than once per window
local SACKS = { ["Fat Sack of Coins"] = true, ["Small Sack of Coins"] = true }
local cofferSlots = {}           -- [slot] = { itemID, quantity } for the open coffer

-- Snapshot the coffer's loot; each item is credited when its slot is taken.
local function SnapshotCofferSlots()
    wipe(cofferSlots)
    local ITEM = (Enum and Enum.LootSlotType and Enum.LootSlotType.Item) or 1
    for slot = 1, GetNumLootItems() do
        if GetLootSlotType(slot) == ITEM then
            local link = GetLootSlotLink(slot)
            local _, name, qty = GetLootSlotInfo(slot)
            local id = link and not issecret(link) and tonumber(link:match("|Hitem:(%d+)"))
            if id and not issecret(qty) then
                cofferSlots[slot] = { id, qty or 1, not issecret(name) and name or nil }
            end
        end
    end
end

local function CheckCofferLoot()
    if lootHandled then return activeCoffer and cofferGrace == 0 end
    lootHandled = true
    local p = pendingOpen
    pendingOpen = nil
    local obj = LootObjectID()
    if not obj then return end
    local recent = p and GetTime() - p.t < 5
    local named = (recent and (p.name or p.tip)) or ObjectName()
    local kind, why

    if DB.cofferObjects[obj] then
        kind, why = DB.cofferObjects[obj], "known object " .. obj
    elseif named then
        if IS_COFFER[named] then kind, why = named, "name" end
    elseif recent and KeyCount() < p.keys then
        kind, why = "Relic Coffer", "key used"
    elseif recent and InBRD() then
        kind, why = UNKNOWN, "Opening cast in BRD (guess)"
    end

    Debug(("loot: object=%s name=%s keysNow=%d inBRD=%s -> %s (%s)"):format(
        tostring(obj), tostring(named), KeyCount(), tostring(InBRD()),
        kind or "not a coffer", why or "no signal"))
    if not kind then return end

    -- remember this object's type, but only when we're sure
    if kind ~= UNKNOWN then DB.cofferObjects[obj] = kind end
    local c = CofferData(kind)
    c.opened = c.opened + 1
    DB.inst.coffers = (DB.inst.coffers or 0) + 1
    DB.life.coffers = DB.life.coffers + 1
    activeCoffer, cofferGrace = kind, 0
    SnapshotCofferSlots()
    Debug(kind .. " opened (#" .. c.opened .. ")")
    if UpdateWindow then UpdateWindow() end
    return true
end

local function CofferClosed()
    lootHandled = false
    wipe(cofferSlots)
    if activeCoffer then
        cofferGrace = GetTime() + 1.5     -- coin can land just after the window closes
    end
end

-- A coffer loot slot was taken: record that item.
local function CofferSlotCleared(slot)
    local info = cofferSlots[slot]
    if not info or not activeCoffer then return end
    cofferSlots[slot] = nil
    local c = CofferData(activeCoffer)
    c.items[info[1]] = (c.items[info[1]] or 0) + info[2]
    Debug(("coffer item %d x%d"):format(info[1], info[2]))
    -- sacks of coins: remember which coffer each one came from, so the coin
    -- inside is credited to that coffer when the sack is opened later
    if SACKS[info[3] or ""] then
        local q = DB.sackQueue[info[1]] or {}
        for _ = 1, info[2] do q[#q + 1] = activeCoffer end
        DB.sackQueue[info[1]] = q
        Debug(("%s from %s queued (%d waiting)"):format(info[3], activeCoffer, #q))
    end
    if UpdateWindow then UpdateWindow() end
end

-- Opening a sack from your bags. The bag click is seen through a secure hook
-- (no taint, no polling); the next loot window within 5 seconds is the sack.
-- Sacks with no recorded origin (looted before tracking existed) count toward
-- this coffer type, since that's where sacks of coins usually come from.
local SACK_DEFAULT = "Relic Coffer"

local pendingSack
local function OnUseContainerItem(bag, slot)
    local getID = (C_Container and C_Container.GetContainerItemID) or GetContainerItemID
    local id = getID and getID(bag, slot)
    if not id then return end
    local q = DB.sackQueue[id]
    if q and #q > 0 then
        pendingSack = { id = id, t = GetTime() }
    elseif SACKS[C_Item.GetItemNameByID(id) or ""] then
        pendingSack = { id = id, t = GetTime(), kind = SACK_DEFAULT }
    end
end
if C_Container and C_Container.UseContainerItem then
    hooksecurefunc(C_Container, "UseContainerItem", OnUseContainerItem)
elseif UseContainerItem then
    hooksecurefunc("UseContainerItem", OnUseContainerItem)
end

-- Called on LOOT_READY after the coffer check: is this the sack we just opened?
local function CheckSackLoot()
    local p = pendingSack
    pendingSack = nil
    if not p or GetTime() - p.t > 5 then return end
    local kind, q = p.kind, DB.sackQueue[p.id]
    if not kind then
        kind = q and table.remove(q, 1)
        if not kind then return end
        if #q == 0 then DB.sackQueue[p.id] = nil end
    end
    activeCoffer, cofferGrace = kind, 0           -- coin from this window goes to that coffer
    wipe(cofferSlots)
    Debug(("sack opened: coin goes to %s%s"):format(kind, p.kind and " (origin unknown)" or ""))
    return true
end

local function CofferCoin(copper)
    local kind = CofferActive()
    if kind then
        local c = CofferData(kind)
        c.coin = c.coin + copper
        if UpdateWindow then UpdateWindow() end
    end
end

-- Auction price from Auctionator or TSM if either is installed, else nil.
-- Pass an item link when you have one (exact variant), else an item ID.
-- What you actually receive from an AH sale: the price minus the AH's 5% cut.
local AH_CUT = 0.05
local function NetAH(price)
    return price and math.floor(price * (1 - AH_CUT)) or nil
end

local function AHPrice(id, link)
    id = id or (link and tonumber(link:match("|Hitem:(%d+)")))
    if Auctionator and Auctionator.API and Auctionator.API.v1 then
        local api = Auctionator.API.v1
        if link and api.GetAuctionPriceByItemLink then
            local ok, v = pcall(api.GetAuctionPriceByItemLink, ADDON, link)
            if ok and v then return v, "Auctionator" end
        end
        if id then
            local ok, v = pcall(api.GetAuctionPriceByItemID, ADDON, id)
            if ok and v then return v, "Auctionator" end
        end
    end
    if TSM_API and TSM_API.GetCustomPriceValue and id then
        local itemString = (link and TSM_API.ToItemString and TSM_API.ToItemString(link)) or ("i:" .. id)
        local ok, v = pcall(TSM_API.GetCustomPriceValue, "dbmarket", itemString)
        if ok and v then return v, "TSM" end
    end
end

local function Signed(copper)
    if copper < 0 then return "|cffff4040-|r" .. Money(-copper) end
    return "|cff40ff40+|r" .. Money(copper)
end

local function ParseMoney(str)
    if not str or str == "" then return nil end
    if str:match("^%d+%.?%d*$") then return math.floor(tonumber(str) * 10000 + 0.5) end
    local g, s, c = str:match("(%d+)g"), str:match("(%d+)s"), str:match("(%d+)c")
    if not (g or s or c) then return nil end
    return (tonumber(g) or 0) * 10000 + (tonumber(s) or 0) * 100 + (tonumber(c) or 0)
end

local function PlainMoney(copper)
    copper = math.floor(copper or 0)
    local g, sv, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
    local out = ""
    if g > 0 then out = out .. g .. "g" end
    if sv > 0 then out = out .. sv .. "s" end
    if c > 0 or out == "" then out = out .. c .. "c" end
    return out
end

-- Averages per coffer for one type. Items are stored as counts, so values use today's prices.
local function CofferStats(kind)
    local C = DB.coffers[kind] or { opened = 0, coin = 0, items = {} }
    local n = C.opened
    local st = { n = n, coin = C.coin, vendor = 0, ah = 0, rows = {} }
    for id, qty in pairs(C.items) do
        local v = select(11, C_Item.GetItemInfo(id))
        if not v then st.missing = true; C_Item.RequestLoadItemDataByID(id); v = 0 end
        local a, src = AHPrice(id)
        if src then st.ahSource = src end
        local each = math.max(NetAH(a) or 0, v)   -- best of AH (after 5% cut) or vendor
        st.vendor, st.ah = st.vendor + v * qty, st.ah + each * qty
        st.rows[#st.rows + 1] = { id = id, qty = qty, value = each * qty }
    end
    table.sort(st.rows, function(a, b) return a.value > b.value end)
    if n > 0 then
        st.perVendor = (C.coin + st.vendor) / n
        st.perAH = (C.coin + st.ah) / n
    end
    return st
end

local function CofferReport()
    local any = false
    for _, kind in ipairs(COFFER_TYPES) do
        local st = CofferStats(kind)
        if st.n > 0 then
            any = true
            local n = st.n
            print(("|cffffd100%s:|r %s opened%s"):format(kind, Plural(n, "coffer"),
                n < 20 and "  |cff999999(small sample)|r" or ""))
            print(("  Avg coin: %s   Avg items (vendor value): %s"):format(Money(st.coin / n), Money(st.vendor / n)))
            print(("  Break-even key price: %s vendoring%s"):format(Money(st.perVendor),
                st.ahSource and (", %s selling at best price"):format(Money(st.perAH)) or ""))
        end
    end
    local u = DB.coffers[UNKNOWN]
    if u and u.opened > 0 then
        print(("|cff999999%s not included above. Use /ppt coffer merge to add them to Relic Coffer.|r"):format(
            Plural(u.opened, "unidentified BRD container")))
    end
    if not any then Msg("No coffers opened yet.") end
end

-- Coin. Vendor sales and mailbox gold (AH sales) are skipped: those items were
-- already counted at their vendor/AH value when looted.
local function OnMoney()
    local now = GetMoney()
    local delta = now - (lastMoney or now)
    lastMoney = now
    if delta > 0 and not atMerchant and not atMailbox then
        -- coin from a BRD coffer's sack counts as BRD even if opened in town
        AddEarned(delta, inInstance, nil, InBRDNow() or CofferActive() ~= nil)
        CofferCoin(delta)
    end
end

-- Items: counted from "You receive loot:" messages, i.e. only items that
-- actually reached your bags (kills, pickpockets, opened lockboxes).
local function ToPattern(fmt)
    fmt = fmt:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
    fmt = fmt:gsub("%%s", "(.+)")
    fmt = fmt:gsub("%%d", "(%%d+)")
    return "^" .. fmt .. "$"
end
local LOOT_MULTI = ToPattern(LOOT_ITEM_SELF_MULTIPLE or "You receive loot: %sx%d.")
local LOOT_SINGLE = ToPattern(LOOT_ITEM_SELF or "You receive loot: %s.")

-- Each item goes to AH (at auction price) if it has one higher than its vendor
-- price, otherwise to Vendor. Soulbound/no-data items always land in Vendor.
local function CreditItem(link, qty)
    local wasInInstance, wasInBRD = inInstance, InBRDNow()
    local function credit()
        local v = select(11, C_Item.GetItemInfo(link)) or 0
        local a = NetAH(AHPrice(nil, link))          -- AH proceeds after the 5% cut
        if a and a > v then                          -- sells for more on the AH
            AddEarned(a * qty, wasInInstance, "ah", wasInBRD)
        else
            AddEarned(v * qty, wasInInstance, "vendor", wasInBRD)
        end
    end
    if select(11, C_Item.GetItemInfo(link)) then return credit() end
    Item:CreateFromItemLink(link):ContinueOnItemLoad(credit)
end

local function OnLootMessage(msg)
    if issecret(msg) then return end
    local link, qty = msg:match(LOOT_MULTI)
    if not link then link = msg:match(LOOT_SINGLE); qty = 1 end
    if link and link:find("|Hitem:") then
        qty = tonumber(qty) or 1
        CreditItem(link, qty)
    end
end

-- A run is one copy of an instance. The game gives addons the same instance ID
-- for every copy of a dungeon, so a new copy is recognised by the game's own
-- "<name> has been reset." message (or by entering a different instance).
-- Zoning out and back in, dying, or pickpocketing never splits a run.
-- Popup shown when you re-enter BRD and the current run started DB.askAfter+ minutes
-- ago without a new run being detected (no reset message, not away long enough).
local function AwayText(secs)
    local m = math.floor(secs / 60)
    if m < 60 then return m .. " minutes" end
    local h = math.floor(m / 60)
    if h < 24 then return ("%d hour%s %d min"):format(h, h == 1 and "" or "s", m % 60) end
    local d = math.floor(h / 24)
    return ("%d day%s"):format(d, d == 1 and "" or "s")
end

function AskNewRun(age)
    if not (inInstance and IsBRD(curMap, curName)) then return end
    StaticPopupDialogs.PPT_NEW_RUN = StaticPopupDialogs.PPT_NEW_RUN or {
        text = "Pickpocket Tracker\n\nNo new Blackrock Depths run has been detected in %s.\nWould you like to start a new run?",
        button1 = YES,
        button2 = NO,
        OnAccept = function()
            NewInstance(curMap, curName, nil)
            Msg("Started a new Blackrock Depths run.")
        end,
        OnCancel = function()
            DB.inst.confirmedAt = time()     -- don't ask again for another while
        end,
        timeout = 0, whileDead = true, hideOnEscape = true, preferredIndex = 3,
    }
    StaticPopup_Show("PPT_NEW_RUN", AwayText(age))
end

local function OnZoneChange()
    local wasIn = inInstance
    local isIn, iType = IsInInstance()
    inInstance = isIn and (iType == "party" or iType == "raid" or iType == "scenario")
    if not inInstance then
        if DB.inst.enteredAt then                  -- left the instance: bank the time inside
            DB.inst.timeIn = RunTime(DB.inst)
            DB.inst.enteredAt = nil
            DB.inst.leftAt = time()                -- for the new-run-after-a-break rule
        end
        if wasIn and DB.autoTrack then PauseGPH() end
        return
    end
    local name, _, _, _, _, _, _, mapID = GetInstanceInfo()
    curMap, curName = mapID, name
    if DB.inst.map ~= mapID then
        NewInstance(mapID, name, nil)
    elseif DB.resetPending and DB.resetPending[name] then
        DB.resetPending[name] = nil              -- "X has been reset" was seen: fresh copy
        NewInstance(mapID, name, nil)
    elseif not DB.inst.enteredAt and DB.inst.leftAt
           and time() - DB.inst.leftAt > DB.runGap * 60 then
        -- away longer than the game keeps an empty dungeon: it's a fresh copy
        -- (covers the first run of the day and coming back after logging off)
        NewInstance(mapID, name, nil)
    elseif not wasIn and not DB.inst.enteredAt then
        DB.inst.enteredAt = time()                 -- back inside the same run
        DB.inst.leftAt = nil
        -- No new run was detected, but this BRD run started a while ago: ask.
        -- measured from the run's start, or from your last "Same run" answer
        local age = time() - math.max(DB.inst.started or time(), DB.inst.confirmedAt or 0)
        if IsBRD(mapID, name) and age >= DB.askAfter * 60 then
            C_Timer.After(1, function() AskNewRun(age) end)   -- after the loading screen
        end
    end
    if not wasIn and DB.autoTrack then StartGPH() end
end

-- "Blackrock Depths has been reset." -> the next time you enter it is a new run.
local RESET_PAT
local function OnSystemMessage(msg)
    if not msg or issecret(msg) then return end
    RESET_PAT = RESET_PAT or ToPattern(INSTANCE_RESET_SUCCESS or "%s has been reset.")
    local name = msg:match(RESET_PAT)
    if name then
        DB.resetPending = DB.resetPending or {}
        DB.resetPending[name] = true
        Debug("reset seen for " .. name)
    end
end

---------------------------------------------------------------------------
-- Banner: [Start/Pause]  Raw | GPH | Instance   (drag to move)
---------------------------------------------------------------------------
local function CreateBanner()
    banner = CreateFrame("Frame", "PickpocketTrackerBanner", UIParent)
    banner:SetSize(240, 40)
    banner:SetFrameStrata("MEDIUM")
    banner:SetClampedToScreen(true)
    banner:SetMovable(true)
    banner:EnableMouse(true)
    banner:RegisterForDrag("LeftButton")

    local bg = banner:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0, 0, 0, 0.55)

    toggleBtn = CreateFrame("Button", nil, banner, "UIPanelButtonTemplate")
    toggleBtn:SetSize(50, 17)
    toggleBtn:SetPoint("TOPLEFT", 5, -3)
    toggleBtn:SetNormalFontObject("GameFontNormalSmall")
    toggleBtn:SetHighlightFontObject("GameFontHighlightSmall")
    toggleBtn:SetScript("OnClick", ToggleGPH)

    resetBtn = CreateFrame("Button", nil, banner, "UIPanelButtonTemplate")
    resetBtn:SetSize(50, 17)
    resetBtn:SetPoint("TOPLEFT", toggleBtn, "BOTTOMLEFT", 0, -1)
    resetBtn:SetNormalFontObject("GameFontNormalSmall")
    resetBtn:SetHighlightFontObject("GameFontHighlightSmall")
    resetBtn:SetText("Reset")
    resetBtn:SetScript("OnClick", function() ResetGold() end)
    resetBtn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Reset banner")
        GameTooltip:AddLine("Clears Raw, Sellables, Time and GPH.", 1, 1, 1, true)
        GameTooltip:AddLine("Runs, coffer stats and lifetime totals are kept.", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    resetBtn:SetScript("OnLeave", GameTooltip_Hide)

    -- 2 x 3 grid of text cells; row 1 sits beside Start/Pause, row 2 beside Reset
    for row, anchor in ipairs({ toggleBtn, resetBtn }) do
        cells[row], seps[row] = { anchor = anchor }, {}
        for col = 1, 3 do
            local fs = banner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetJustifyH("LEFT")
            cells[row][col] = fs
            if col < 3 then
                local sep = banner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                sep:SetText("||")          -- "||" shows a single "|" in WoW text
                sep:SetTextColor(0.6, 0.6, 0.6)
                seps[row][col] = sep
            end
        end
    end

    local p = DB.bannerPos
    banner:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    -- Click opens the stats window; click-and-drag moves the banner instead.
    banner:SetScript("OnMouseDown", function(self) self.dragged = false end)
    banner:SetScript("OnMouseUp", function(self, button)
        if button == "LeftButton" and not self.dragged then OpenWindow() end
    end)
    banner:SetScript("OnDragStart", function(self)
        self.dragged = true
        GameTooltip:Hide()
        self:StartMoving()
    end)
    banner:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self:SetUserPlaced(false)
        local point, _, rel, x, y = self:GetPoint()
        DB.bannerPos = { point, rel, x, y }
    end)
    banner:SetScript("OnShow", UpdateBanner)
    banner:SetScript("OnEnter", BannerTooltip)
    banner:SetScript("OnLeave", GameTooltip_Hide)

    banner:SetShown(DB.showBanner)
    C_Timer.NewTicker(GPH_REFRESH, function()
        if DB.running then UpdateBanner() end
    end)
    UpdateBanner()
end

local function SetBanner(show)
    DB.showBanner = show
    banner:SetShown(show)
end

---------------------------------------------------------------------------
-- Right-click lockpicking
-- Hovering a locked box in your bags (or in the trade window's "Will not be
-- traded" slot) puts an invisible secure button over it. Right-click casts
-- Pick Lock on that box; left-clicks pass through to the item as normal.
-- Spells can only be cast from clicks through secure buttons, and those can't
-- be moved in combat, so this only works out of combat. No polling: it reacts
-- to the item tooltip being shown.
---------------------------------------------------------------------------
local PICK_LOCK = 1804
local TRADE_SLOT = MAX_TRADE_ITEMS or 7          -- the "Will not be traded" slot

local picker                                     -- the secure overlay button

local function PickLockName()
    return SpellName(PICK_LOCK) or "Pick Lock"
end

local function CanPickLocks()
    if not DB or DB.rightClickPick == false then return false end
    if InCombatLockdown() then return false end
    return IsPlayerSpell and IsPlayerSpell(PICK_LOCK)
end

-- Does the tooltip that was just filled in say "Locked"?
local function TooltipSaysLocked(tt)
    local name = tt:GetName()
    for i = 2, math.min(tt:NumLines(), 8) do
        local fs = _G[name .. "TextLeft" .. i]
        local text = fs and fs:GetText()
        if text and not issecret(text) and text == (LOCKED or "Locked") then return true end
    end
end

local function HidePicker()
    if picker and picker:IsShown() and not InCombatLockdown() then
        picker:Hide()
        picker:ClearAllPoints()
        picker.owner = nil
    end
end

local function CreatePicker()
    picker = CreateFrame("Button", "PickpocketTrackerLockpick", UIParent, "SecureActionButtonTemplate")
    picker:SetFrameStrata("TOOLTIP")
    picker:RegisterForClicks("RightButtonUp", "RightButtonDown")
    picker:SetAttribute("type2", "macro")        -- right button only; left does nothing here
    if picker.SetPassThroughButtons then
        pcall(picker.SetPassThroughButtons, picker, "LeftButton")   -- left clicks reach the item
    end
    picker:SetScript("OnEnter", function(self)
        if self.showTip then self.showTip() end
    end)
    picker:SetScript("OnLeave", function()
        GameTooltip:Hide()
        HidePicker()
    end)
    -- runs only while the overlay is shown: drop it if the bag or trade window closes
    picker:SetScript("OnUpdate", function(self)
        if not self.owner or not self.owner:IsVisible() then HidePicker() end
    end)
    picker:Hide()
end

-- Put the overlay over `owner` with the macro that picks this box.
local function ShowPicker(owner, macro, showTip)
    if not CanPickLocks() or not owner or owner == picker then return end
    if not picker then CreatePicker() end
    picker:ClearAllPoints()
    picker:SetAllPoints(owner)
    picker:SetFrameLevel(owner:GetFrameLevel() + 10)
    picker:SetAttribute("macrotext2", macro)
    picker.owner, picker.showTip = owner, showTip
    picker:Show()
end

local function AddHint(tt)
    tt:AddLine("Right-click to pick the lock", 0.4, 0.8, 1)
    tt:Show()
end

-- Bags: Blizzard bags and most bag addons fill the tooltip with SetBagItem.
hooksecurefunc(GameTooltip, "SetBagItem", function(tt, bag, slot)
    if not CanPickLocks() or not TooltipSaysLocked(tt) then return end
    local owner = tt:GetOwner()
    if owner == picker then AddHint(tt); return end
    AddHint(tt)
    ShowPicker(owner, ("/cast %s\n/use %d %d"):format(PickLockName(), bag, slot), function()
        GameTooltip:SetOwner(picker, "ANCHOR_RIGHT")
        GameTooltip:SetBagItem(bag, slot)
    end)
end)

-- Trade window: the other player's box in the "Will not be traded" slot.
hooksecurefunc(GameTooltip, "SetTradeTargetItem", function(tt, index)
    if index ~= TRADE_SLOT or not CanPickLocks() or not TooltipSaysLocked(tt) then return end
    local owner = tt:GetOwner()
    if owner == picker then AddHint(tt); return end
    local button = _G["TradeRecipientItem" .. TRADE_SLOT .. "ItemButton"]
    if not button then return end
    AddHint(tt)
    ShowPicker(owner, ("/cast %s\n/click %s"):format(PickLockName(), button:GetName()), function()
        GameTooltip:SetOwner(picker, "ANCHOR_RIGHT")
        GameTooltip:SetTradeTargetItem(TRADE_SLOT)
    end)
end)

-- Hide the overlay when combat starts, and after a successful pick
-- (the box is unlocked, so the next right-click should open it normally).
local lockpickEvents = CreateFrame("Frame")
lockpickEvents:RegisterEvent("PLAYER_REGEN_DISABLED")
lockpickEvents:RegisterEvent("TRADE_CLOSED")
lockpickEvents:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
lockpickEvents:SetScript("OnEvent", function(_, event, _, _, spellID)
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        if issecret(spellID) or spellID ~= PICK_LOCK then return end
        GameTooltip:Hide()
    end
    HidePicker()
end)

---------------------------------------------------------------------------
-- "Scan coffer item prices": asks Auctionator to search the AH for every item
-- your coffers have dropped. Searches only work with the AH open, and other
-- addons can't start Auctionator's full scan, so this is a targeted search.
-- Auctionator records the prices it finds, and WatchAuctionator() refreshes
-- the stats window when they land.
---------------------------------------------------------------------------
local atAuctionHouse = false

local function CanSearchAH()
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    return api and api.MultiSearchExact and api
end

local function ScanCofferPrices()
    local api = CanSearchAH()
    if not api then
        Msg("Scanning needs Auctionator.")
        return
    end
    if not atAuctionHouse then
        Msg("Open the Auction House first, then click Scan coffer item prices.")
        return
    end
    local names, seen, waiting = {}, {}, 0
    for _, c in pairs(DB.coffers) do
        for id in pairs(c.items) do
            local name = C_Item.GetItemNameByID(id)
            if name and not seen[name] then
                seen[name] = true
                names[#names + 1] = name
            elseif not name then
                waiting = waiting + 1
                C_Item.RequestLoadItemDataByID(id)
            end
        end
    end
    if #names == 0 then
        Msg(waiting > 0 and "Item data is still loading. Try again in a moment."
                         or "No coffer items to scan yet. Open some coffers first.")
        return
    end
    local ok = pcall(api.MultiSearchExact, ADDON, names)
    if ok then
        Msg(("Searching the Auction House for %s from your coffers."):format(Plural(#names, "item")))
    else
        Msg("Auctionator couldn't start the search. Try its Shopping tab instead.")
    end
end

-- Standard button for both settings screens.
local function ScanButton(parent)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(180, 22)
    b:SetText("Scan coffer item prices")
    b:SetScript("OnClick", ScanCofferPrices)
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Scan coffer item prices")
        GameTooltip:AddLine("Searches the Auction House for every item your coffers have dropped, "
            .. "so AH values and break-even prices are up to date.", 1, 1, 1, true)
        GameTooltip:AddLine(CanSearchAH() and "Requires the Auction House to be open."
            or "Requires Auctionator.", 0.6, 0.6, 0.6, true)
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", GameTooltip_Hide)
    return b
end

---------------------------------------------------------------------------
-- Settings shared by the stats window and the Options > AddOns panel
---------------------------------------------------------------------------
local SETTING_DEFS = {
    { "banner", "Show gold banner",
        "The two-line gold tracker with Start/Pause and Reset buttons.",
        function() return DB.showBanner end,
        function(v) SetBanner(v) end },
    { "auto", "Start and pause tracking automatically",
        "Tracking starts when you enter a dungeon or raid and pauses when you leave.",
        function() return DB.autoTrack end,
        function(v) DB.autoTrack = v end },
    { "circles", "Show pickpocket circles on nameplates",
        "Shows a gold circle above mobs you've pickpocketed in the last 8 minutes.",
        function() return not DB.hideCircles end,
        function(v) DB.hideCircles = not v; RefreshAll() end },
    { "lockpick", "Right-click locked boxes to pick the lock",
        "Right-click a locked box in your bags, or in the trade window's \"Will not be traded\" slot, to cast Pick Lock on it. Rogues only, out of combat.",
        function() return DB.rightClickPick end,
        function(v) DB.rightClickPick = v; if not v then HidePicker() end end },
    { "minimap", "Show minimap button",
        "When hidden, open the stats window with /ppt window.",
        function() return not DB.hideMinimap end,
        function(v)
            DB.hideMinimap = not v
            local b = _G.PickpocketTrackerMinimapButton
            if b then b:SetShown(v) end
        end },
}

-- Standard checkbox bound to a SETTING_DEFS entry. Returns the checkbox and its height.
local function SettingCheck(parent, def, x, y)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetSize(26, 26)
    cb:SetPoint("TOPLEFT", x, y + 5)
    local fs = cb.Text or cb.text
    if fs then fs:SetText(def[2]); fs:SetFontObject("GameFontHighlight") end
    cb:SetScript("OnClick", function(self)
        PlaySound(self:GetChecked() and SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON
                                     or SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_OFF)
        def[5](self:GetChecked() and true or false)
    end)
    cb:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(def[2])
        GameTooltip:AddLine(def[3], 1, 1, 1, true)
        GameTooltip:Show()
    end)
    cb:SetScript("OnLeave", GameTooltip_Hide)
    cb.get = def[4]
    return cb, 26
end

---------------------------------------------------------------------------
-- Stats window: Coffers | BRD Runs | Overview & Settings
-- Uses Blizzard's standard frame, inset and tab templates.
-- Built the first time it's opened; only refreshes while shown.
---------------------------------------------------------------------------
local win, pages, curTab = nil, {}, "coffers"
local refreshQueued = false
local cofferCells, cofferNote = {}, nil
local runCells, recentLines, runNote = {}, {}, nil
local lifeCells, checks = {}, {}
local NONE = "|cff999999--|r"
local PAGE_W = 404                    -- usable width inside the inset
local ROW = 19

local function Hours(secs)
    secs = math.floor(secs or 0)
    if secs < 3600 then return ("%dm"):format(math.floor(secs / 60)) end
    return ("%dh %02dm"):format(math.floor(secs / 3600), math.floor(secs / 60) % 60)
end

local function Label(parent, text, x, y, font)
    local fs = parent:CreateFontString(nil, "ARTWORK", font or "GameFontHighlight")
    fs:SetPoint("TOPLEFT", x, y)
    fs:SetJustifyH("LEFT")
    if text then fs:SetText(text) end
    return fs
end

-- Right-aligned value whose right edge sits x pixels from the page's left.
local function Value(parent, x, y)
    local fs = parent:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    fs:SetPoint("TOPRIGHT", parent, "TOPLEFT", x, y)
    fs:SetJustifyH("RIGHT")
    return fs
end

-- Gold section header with a divider line, like the game's Settings panels.
local function Header(parent, text, y)
    Label(parent, text, 12, y, "GameFontNormal")
    local line = parent:CreateTexture(nil, "ARTWORK")
    line:SetTexture("Interface\\Common\\UI-TooltipDivider-Transparent")
    line:SetPoint("TOPLEFT", 10, y - 16)
    line:SetPoint("TOPRIGHT", parent, "TOPLEFT", PAGE_W - 10, y - 16)
    line:SetHeight(8)
    return y - 26
end

-- ---------- Coffers tab ----------
local COFFER_COLS = { ["Relic Coffer"] = 300, ["Dark Coffer"] = PAGE_W - 12 }

local function BuildCoffersPage(page)
    local y = Header(page, "Averages per coffer", -10)
    for kind, x in pairs(COFFER_COLS) do
        local h = page:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
        h:SetPoint("TOPRIGHT", page, "TOPLEFT", x, y)
        h:SetText(kind)
        cofferCells[kind] = {}
    end
    y = y - ROW
    local function Row(key, label)
        Label(page, label, 16, y)
        for kind, x in pairs(COFFER_COLS) do cofferCells[kind][key] = Value(page, x, y) end
        y = y - ROW
    end
    Row("opened", "Coffers opened")
    Row("coin",   "Avg coin")
    Row("vendor", "Avg items (vendor value)")
    Row("ah",     "Avg items (best price)")
    Row("top",    "Most valuable item")
    y = Header(page, "Break-even key price", y - 8)
    Row("beVendor", "Vendoring everything")
    Row("beAH",     "Selling at best price")
    cofferNote = Label(page, nil, 16, y - 8, "GameFontDisableSmall")
    cofferNote:SetWidth(PAGE_W - 32)
end

local function UpdateCoffersPage()
    local notes = {}
    for kind, cells in pairs(cofferCells) do
        local st = CofferStats(kind)
        local n = st.n
        cells.opened:SetText(n)
        if n == 0 then
            for k, fs in pairs(cells) do if k ~= "opened" then fs:SetText(NONE) end end
        else
            cells.coin:SetText(Money(st.coin / n))
            cells.vendor:SetText(Money(st.vendor / n))
            cells.ah:SetText(st.ahSource and Money(st.ah / n) or NONE)
            cells.beVendor:SetText(Money(st.perVendor))
            cells.beAH:SetText(st.ahSource and Money(st.perAH) or NONE)
            local top = st.rows[1]
            if top then
                local name = C_Item.GetItemNameByID(top.id) or ("item " .. top.id)
                if #name > 13 then name = name:sub(1, 12) .. "…" end
                cells.top:SetText(name)
            else
                cells.top:SetText(NONE)
            end
            if n < 20 then notes[#notes + 1] = kind .. ": fewer than 20 opened, so averages may still shift." end
            if st.missing then notes[#notes + 1] = "Some item prices are still loading." end
        end
    end
    if not HasAH() then
        notes[#notes + 1] = "Install Auctionator or TSM for AH values."
    end
    local u = DB.coffers[UNKNOWN]
    if u and u.opened > 0 then
        notes[#notes + 1] = Plural(u.opened, "unidentified BRD container") .. " not included. Use /ppt coffer merge to add them."
    end
    notes[#notes + 1] = "Best price: each item at its AH price after the 5% cut, or vendor price if higher. Break-even is the most a key can cost before a coffer loses money."
    cofferNote:SetText(table.concat(notes, "\n"))
end

-- ---------- BRD Runs tab ----------
-- Saved BRD runs plus the current one (if it has started earning or running).
local function BRDRuns()
    local runs = {}
    for _, r in ipairs(DB.history) do
        if IsBRD(r.map, r.name) then runs[#runs + 1] = r end
    end
    local c = DB.inst
    if c.name and IsBRD(c.map, c.name) and ((c.gold or 0) > 0 or RunTime(c) >= 60) then
        runs[#runs + 1] = { map = c.map, name = c.name, date = c.started or time(), time = RunTime(c),
            gold = c.gold or 0, coin = c.coin or 0, vendor = c.vendor or 0, ah = c.ah or 0,
            coffers = c.coffers or 0, current = true }
    end
    return runs
end

local function BuildRunsPage(page)
    local y = Header(page, "Averages per run", -10)
    local RIGHT = PAGE_W - 12
    local function Row(key, label)
        Label(page, label, 16, y)
        runCells[key] = Value(page, RIGHT, y)
        y = y - ROW
    end
    Row("runs",    "Runs recorded")
    Row("gold",    "Avg gold")
    Row("coin",    "    Avg coin")
    Row("vendor",  "    Avg items (vendor value)")
    Row("ah",      "    Avg items (AH value)")
    Row("time",    "Avg time inside")
    Row("gph",     "Avg gold per hour")
    Row("coffers", "Avg coffers opened")
    y = Header(page, "Totals", y - 6)
    Row("best",    "Best run")
    Row("total",   "All BRD runs")
    Row("current", "Current run")
    y = Header(page, "Recent runs", y - 6)
    for i = 1, 5 do
        recentLines[i] = Label(page, nil, 16, y, "GameFontHighlightSmall")
        y = y - 15
    end
    runNote = Label(page, nil, 16, y - 6, "GameFontDisableSmall")
    runNote:SetWidth(PAGE_W - 32)
end

local function UpdateRunsPage()
    local runs = BRDRuns()
    local n = #runs
    runCells.runs:SetText(n)
    if n == 0 then
        for k, fs in pairs(runCells) do if k ~= "runs" and k ~= "current" then fs:SetText(NONE) end end
        for i = 1, 5 do recentLines[i]:SetText(i == 1 and "|cff999999No runs recorded yet.|r" or "") end
    else
        local t = { gold = 0, coin = 0, vendor = 0, ah = 0, time = 0, coffers = 0 }
        local best
        for _, r in ipairs(runs) do
            for k in pairs(t) do t[k] = t[k] + (r[k] or 0) end
            if not best or r.gold > best.gold then best = r end
        end
        runCells.gold:SetText(Money(t.gold / n))
        runCells.coin:SetText(Money(t.coin / n))
        runCells.vendor:SetText(Money(t.vendor / n))
        runCells.ah:SetText(Money(t.ah / n))
        runCells.time:SetText(Hours(t.time / n))
        runCells.gph:SetText(t.time >= 60 and Money(t.gold / t.time * 3600) or NONE)
        runCells.coffers:SetText(("%.1f"):format(t.coffers / n))
        runCells.best:SetText(("%s  |cff999999%s|r"):format(Money(best.gold), ShortDate(best.date)))
        runCells.total:SetText(Money(t.gold))
        for i = 1, 5 do
            local r = runs[n - i + 1]
            recentLines[i]:SetText(r and ("%s %s    %s    %s    %s%s"):format(
                ShortDate(r.date), date("%H:%M", r.date), Hours(r.time), Money(r.gold),
                Plural(r.coffers or 0, "coffer"), r.current and "   |cff40ff40(current)|r" or "") or "")
        end
    end
    local cur = DB.inst
    if cur.name and IsBRD(cur.map, cur.name) then
        runCells.current:SetText(("%s  |cff999999%s|r"):format(Money(cur.gold), Hours(RunTime(cur))))
    else
        runCells.current:SetText(NONE)
    end
    runNote:SetText(("Includes the current run. Resets and %d+ min away start a new run.\nIf no new run is detected for %d min, entering BRD asks."):format(DB.runGap, DB.askAfter))
end

-- ---------- Overview & Settings tab ----------
local function BuildOverviewPage(page)
    local y = Header(page, "Lifetime totals (Blackrock Depths only)", -10)
    local RIGHT = PAGE_W - 12
    local function Row(key, label)
        Label(page, label, 16, y)
        lifeCells[key] = Value(page, RIGHT, y)
        y = y - ROW
    end
    Row("coin",        "Coin")
    Row("vendor",      "Items (vendor value)")
    Row("ah",          "Items (AH value)")
    Row("total",       "Total")
    Row("pickpockets", "Pickpockets")
    Row("coffers",     "Coffers opened")
    Row("since",       "Tracking since")

    y = Header(page, "Display", y - 6)
    for _, def in ipairs(SETTING_DEFS) do
        local cb, h = SettingCheck(page, def, 12, y)
        checks[def[1]] = cb
        y = y - h
    end
    local scanBtn = ScanButton(page)
    scanBtn:SetPoint("TOPLEFT", 16, y - 6)
    y = y - 34
    local hint = Label(page, "These settings are also in Options > AddOns (/ppt config). Saved data can only be cleared with commands; type /ppt to see them.", 16, y - 6, "GameFontDisableSmall")
    hint:SetWidth(PAGE_W - 32)
end

local function UpdateOverviewPage()
    local L = DB.life
    lifeCells.coin:SetText(Money(L.coin))
    lifeCells.vendor:SetText(Money(L.vendor))
    lifeCells.ah:SetText(Money(L.ah))
    lifeCells.total:SetText(Money(L.coin + L.vendor + L.ah))
    lifeCells.pickpockets:SetText(L.pickpockets)
    lifeCells.coffers:SetText(L.coffers)
    lifeCells.since:SetText(ShortDate(L.since, true))
    for _, cb in pairs(checks) do cb:SetChecked(cb.get()) end
end

-- ---------- window shell ----------
local PAGES = {
    { "coffers",  "Coffers",  BuildCoffersPage,  UpdateCoffersPage },
    { "runs",     "BRD Runs", BuildRunsPage,     UpdateRunsPage },
    { "overview", "Overview & Settings", BuildOverviewPage, UpdateOverviewPage },
}

function UpdateWindow()
    if not win or not win:IsShown() then return end
    for _, pg in ipairs(PAGES) do
        if pg[1] == curTab then pg[4]() end
    end
end

local function SelectTab(key)
    curTab = key
    DB.winTab = key
    for i, pg in ipairs(PAGES) do
        pages[pg[1]]:SetShown(pg[1] == key)
        if pg[1] == key then PanelTemplates_SetTab(win, i) end
    end
    UpdateWindow()
end

local function CreateWindow()
    win = CreateFrame("Frame", "PickpocketTrackerWindow", UIParent, "BasicFrameTemplateWithInset")
    win:SetSize(PAGE_W + 16, 470)   -- tall enough for the BRD Runs tab and its note
    win:SetFrameStrata("DIALOG")
    win:SetToplevel(true)
    win:SetClampedToScreen(true)
    win:SetMovable(true)
    win:EnableMouse(true)
    win:RegisterForDrag("LeftButton")
    win:SetScript("OnDragStart", win.StartMoving)
    win:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self:SetUserPlaced(false)
        local point, _, rel, x, y = self:GetPoint()
        DB.winPos = { point, rel, x, y }
    end)
    tinsert(UISpecialFrames, "PickpocketTrackerWindow")     -- Escape closes it

    local title = win.TitleText or win.title
    if not title then
        title = win:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        title:SetPoint("TOP", 0, -5)
    end
    title:SetText("Pickpocket Tracker")

    win.Tabs = {}
    for i, pg in ipairs(PAGES) do
        local key = pg[1]
        local page = CreateFrame("Frame", nil, win)
        page:SetPoint("TOPLEFT", 8, -28)
        page:SetPoint("BOTTOMRIGHT", -6, 6)
        page:Hide()
        pg[3](page)
        pages[key] = page

        local tab = CreateFrame("Button", "PickpocketTrackerWindowTab" .. i, win, "PanelTabButtonTemplate")
        tab:SetID(i)
        tab:SetText(pg[2])
        PanelTemplates_TabResize(tab, 0)
        if i == 1 then
            tab:SetPoint("TOPLEFT", win, "BOTTOMLEFT", 8, 2)
        else
            tab:SetPoint("TOPLEFT", win.Tabs[i - 1], "TOPRIGHT", 3, 0)
        end
        tab:SetScript("OnClick", function()
            PlaySound(SOUNDKIT.IG_CHARACTER_INFO_TAB)
            SelectTab(key)
        end)
        win.Tabs[i] = tab
    end
    PanelTemplates_SetNumTabs(win, #PAGES)

    local p = DB.winPos
    win:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    win:SetScript("OnShow", function(self)
        PlaySound(SOUNDKIT.IG_CHARACTER_INFO_OPEN)
        UpdateWindow()
        -- keep run times ticking while the window is open; stops when it closes
        self.ticker = self.ticker or C_Timer.NewTicker(2, function()
            if curTab == "runs" then UpdateWindow() end
        end)
    end)
    win:SetScript("OnHide", function(self)
        PlaySound(SOUNDKIT.IG_CHARACTER_INFO_CLOSE)
        if self.ticker then self.ticker:Cancel(); self.ticker = nil end
    end)
    win:Hide()
end

function OpenWindow(tab)
    if not win then CreateWindow() end
    if tab == nil and win:IsShown() then win:Hide(); return end
    win:Show()
    SelectTab(tab or DB.winTab or "coffers")
end

---------------------------------------------------------------------------
-- Options > AddOns panel (the game's own settings window)
---------------------------------------------------------------------------
local settingsCategory

local function RegisterSettings()
    if not (Settings and Settings.RegisterCanvasLayoutCategory) then return end
    local panel = CreateFrame("Frame")
    panel.name = "Pickpocket Tracker"

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("Pickpocket Tracker")
    local sub = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
    sub:SetText("Pickpocket marks, gold per hour, and Blackrock Depths coffer and run stats.")

    local y = -70
    local boxes = {}
    for _, def in ipairs(SETTING_DEFS) do
        local cb, h = SettingCheck(panel, def, 16, y)
        boxes[#boxes + 1] = cb
        y = y - h - 4
    end

    local open = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    open:SetSize(180, 24)
    open:SetPoint("TOPLEFT", 20, y - 14)
    open:SetText("Open stats window")
    open:SetScript("OnClick", function()
        if SettingsPanel and SettingsPanel:IsShown() then HideUIPanel(SettingsPanel) end
        OpenWindow("coffers")
    end)

    local scanBtn = ScanButton(panel)
    scanBtn:SetPoint("TOPLEFT", open, "BOTTOMLEFT", 0, -8)

    local hint = panel:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    hint:SetPoint("TOPLEFT", scanBtn, "BOTTOMLEFT", 0, -12)
    hint:SetText("Type /ppt in chat to see all commands. Saved data can only be cleared with commands.")

    panel:SetScript("OnShow", function()
        for _, cb in ipairs(boxes) do cb:SetChecked(cb.get()) end
    end)

    settingsCategory = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
    Settings.RegisterAddOnCategory(settingsCategory)
end

-- Refresh the stats window when Auctionator finishes a scan, so AH values and
-- break-even prices update without reopening it. Does nothing without Auctionator.
local function WatchAuctionator()
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    if not (api and api.RegisterForDBUpdate) then return end
    pcall(api.RegisterForDBUpdate, ADDON, function()
        Debug("Auctionator prices updated")
        UpdateWindow()
    end)
end

function OpenSettings()
    if settingsCategory and Settings and Settings.OpenToCategory then
        Settings.OpenToCategory(settingsCategory:GetID())
    else
        OpenWindow("overview")
    end
end

---------------------------------------------------------------------------
-- Minimap button (no libraries)
---------------------------------------------------------------------------
local btn

local function PositionButton(angle)
    local r = math.rad(angle)
    local radius = (Minimap:GetWidth() / 2) + 5
    btn:ClearAllPoints()
    btn:SetPoint("CENTER", Minimap, "CENTER", math.cos(r) * radius, math.sin(r) * radius)
end

local function DragUpdate()
    local mx, my = Minimap:GetCenter()
    local cx, cy = GetCursorPosition()
    local scale = Minimap:GetEffectiveScale()
    DB.angle = math.deg(math.atan2(cy / scale - my, cx / scale - mx))
    PositionButton(DB.angle)
end

local function CreateMinimapButton()
    btn = CreateFrame("Button", "PickpocketTrackerMinimapButton", Minimap)
    btn:SetSize(31, 31)
    btn:SetFrameStrata("MEDIUM")
    btn:SetFrameLevel(8)
    btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    btn:RegisterForDrag("LeftButton")
    btn:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")

    local bg = btn:CreateTexture(nil, "BACKGROUND")
    bg:SetTexture("Interface\\Minimap\\UI-Minimap-Background")
    bg:SetSize(20, 20)
    bg:SetPoint("CENTER")

    local icon = btn:CreateTexture(nil, "ARTWORK")
    local tex = (C_Spell and C_Spell.GetSpellTexture and C_Spell.GetSpellTexture(PICK_POCKET))
        or "Interface\\Icons\\INV_Misc_Bag_11"
    icon:SetTexture(tex)
    icon:SetSize(20, 20)
    icon:SetPoint("CENTER")
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    local iconMask = btn:CreateMaskTexture()
    iconMask:SetTexture("Interface\\CharacterFrame\\TempPortraitAlphaMask",
        "CLAMPTOBLACKADDITIVE", "CLAMPTOBLACKADDITIVE")
    iconMask:SetAllPoints(icon)
    icon:AddMaskTexture(iconMask)

    local border = btn:CreateTexture(nil, "OVERLAY")
    border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
    border:SetSize(53, 53)
    border:SetPoint("TOPLEFT")

    btn:SetScript("OnClick", function(_, button)
        if button == "RightButton" then
            SetBanner(not DB.showBanner)
        else
            OpenWindow()
        end
    end)
    btn:SetScript("OnDragStart", function(self) self:SetScript("OnUpdate", DragUpdate) end)
    btn:SetScript("OnDragStop",  function(self) self:SetScript("OnUpdate", nil) end)
    btn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine("Pickpocket Tracker")
        GameTooltip:AddLine("Click to open the stats window", 1, 1, 1)
        GameTooltip:AddLine("Right-click to show or hide the banner", 1, 1, 1)
        GameTooltip:AddLine("Drag to move", 1, 1, 1)
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", GameTooltip_Hide)

    PositionButton(DB.angle)
    btn:SetShown(not DB.hideMinimap)
end

---------------------------------------------------------------------------
-- Saved data: defaults + versioned migrations
-- DB.version records which migrations have run. To change the saved layout,
-- add MIGRATIONS[n + 1] and bump DB_VERSION; each runs once, in order, so
-- players who skip several updates are upgraded step by step.
---------------------------------------------------------------------------
local DB_VERSION = 5

local MIGRATIONS = {
    -- 2: everything from before saved data was versioned (v1.2 - v1.21)
    [2] = function(db)
        db.start = nil                                   -- v1.2-1.4 session start
        if db.coffer then                                -- v1.9-1.12 single Relic Coffer table
            local old = db.coffer
            db.coffers = db.coffers or {}
            db.cofferObjects = db.cofferObjects or {}
            db.coffers["Relic Coffer"] = { opened = old.opened or 0, coin = old.coin or 0,
                                           items = old.items or {} }
            for obj in pairs(old.objects or {}) do db.cofferObjects[obj] = "Relic Coffer" end
            db.coffer = nil
        end
        for _, c in pairs(db.coffers or {}) do c.keyPrice = nil end   -- v1.12-1.14 key price input
        db.cofferPos, db.showCoffer = nil, nil           -- v1.12 coffer panel
    end,
    -- 3: lifetime totals become BRD-only. Rebuild coin/vendor/AH from saved BRD
    -- runs (plus the current one); pickpockets can't be split by place, so restart at 0.
    [3] = function(db)
        if not db.life then return end
        local life = { coin = 0, vendor = 0, ah = 0, pickpockets = 0,
                       coffers = db.life.coffers or 0, since = time() }
        local runs = {}
        for _, r in ipairs(db.history or {}) do runs[#runs + 1] = r end
        if db.inst then runs[#runs + 1] = db.inst end
        for _, r in ipairs(runs) do
            if IsBRD(r.map, r.name) then
                life.coin = life.coin + (r.coin or 0)
                life.vendor = life.vendor + (r.vendor or 0)
                life.ah = life.ah + (r.ah or 0)
                local started = r.date or r.started
                if started and started < life.since then life.since = started end
            end
        end
        db.life = life
    end,
    -- 4: (v1.25 test build) away-time default briefly changed from 30 to 25 minutes
    [4] = function(db)
        if db.runGap == 30 then db.runGap = 25 end
    end,
    -- 5: auto-split is back at 30 minutes; the 25-minute value is now the popup's
    [5] = function(db)
        if db.runGap == 25 then db.runGap = 30 end
    end,
}

local DEFAULTS = {
    angle = 225, raw = 0, vendor = 0, ah = 0, elapsed = 0, running = false,
    showBanner = true, autoTrack = true, runGap = 30, askAfter = 25, rightClickPick = true,
    bannerPos = { "TOP", "TOP", 0, -120 }, winPos = { "CENTER", "CENTER", 0, 60 },
}

local function InitDB()
    local from = DB.version or 1
    for v = from + 1, DB_VERSION do
        if MIGRATIONS[v] then MIGRATIONS[v](DB) end
    end
    DB.version = DB_VERSION
    for k, v in pairs(DEFAULTS) do
        if DB[k] == nil then DB[k] = type(v) == "table" and CopyTable(v) or v end
    end
    DB.runStart      = DB.runStart or time()
    DB.inst          = DB.inst or { gold = 0 }
    DB.coffers       = DB.coffers or {}
    DB.cofferObjects = DB.cofferObjects or {}
    DB.sackQueue     = DB.sackQueue or {}
    DB.history       = DB.history or {}
    DB.life          = DB.life or { coin = 0, vendor = 0, ah = 0, pickpockets = 0, coffers = 0, since = time() }
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local f = CreateFrame("Frame")
for _, e in ipairs({
    "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA",
    "PLAYER_MONEY", "CHAT_MSG_LOOT", "LOOT_READY", "MERCHANT_SHOW", "MERCHANT_CLOSED",
    "NAME_PLATE_UNIT_ADDED", "NAME_PLATE_UNIT_REMOVED", "UI_ERROR_MESSAGE",
    "LOOT_CLOSED", "MAIL_SHOW", "MAIL_CLOSED", "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "LOOT_SLOT_CLEARED", "GET_ITEM_INFO_RECEIVED",
    "CHAT_MSG_SYSTEM",
}) do f:RegisterEvent(e) end
f:RegisterEvent("PLAYER_LOGOUT")
f:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
f:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")

f:SetScript("OnEvent", function(_, event, a1, a2, a3, a4)
    if event == "NAME_PLATE_UNIT_ADDED" then
        local guid = UnitGUID(a1)
        guid = ValidGUID(guid) and guid or false
        plates[a1] = guid
        Refresh(a1)
        if not guid then MatchHidden(a1) end

    elseif event == "NAME_PLATE_UNIT_REMOVED" then
        plates[a1] = nil
        local plate = GetNamePlateForUnit(a1)
        if plate then
            direct[plate] = nil               -- plate frames get reused for other mobs
            if markers[plate] then markers[plate]:Hide() end
        end

    elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
        if DB.debug then
            Debug("cast", issecret(a3) and "(hidden id)" or a3,
                issecret(a3) and "" or (SpellName(a3) or "?"))
        end
        if IsPickPocket(a3) then
            MarkTarget("cast")
            if InBRDNow() then DB.life.pickpockets = DB.life.pickpockets + 1 end
        end

    elseif event == "UNIT_SPELLCAST_SENT" then
        -- unit, targetName, castGUID, spellID
        OnOpenStart(a2, a4)

    elseif event == "LOOT_CLOSED" then
        CofferClosed()

    elseif event == "CHAT_MSG_SYSTEM" then
        OnSystemMessage(a1)

    elseif event == "LOOT_SLOT_CLEARED" then
        CofferSlotCleared(a1)

    elseif event == "GET_ITEM_INFO_RECEIVED" then
        -- item prices finished loading: refresh the window once (batched)
        if win and win:IsShown() and not refreshQueued then
            refreshQueued = true
            C_Timer.After(0.5, function() refreshQueued = false; UpdateWindow() end)
        end

    elseif event == "LOOT_READY" then
        if CheckCofferLoot() or CheckSackLoot() then return end
        -- backup detection: a loot window while stealthed on a living hostile target is a pickpocket
        if IsStealthed() and UnitExists("target") and not UnitIsDead("target")
           and UnitCanAttack("player", "target") then
            MarkTarget("loot")
        end

    elseif event == "UI_ERROR_MESSAGE" then
        if ERR_ALREADY_PICKPOCKETED and not issecret(a2) and a2 == ERR_ALREADY_PICKPOCKETED then
            MarkTarget("already picked")
        end

    elseif event == "PLAYER_MONEY" then
        OnMoney()

    elseif event == "CHAT_MSG_LOOT" then
        OnLootMessage(a1)

    elseif event == "MERCHANT_SHOW" then
        lastMoney, atMerchant = GetMoney(), true

    elseif event == "MERCHANT_CLOSED" then
        lastMoney, atMerchant = GetMoney(), false

    elseif event == "MAIL_SHOW" then
        lastMoney, atMailbox = GetMoney(), true

    elseif event == "MAIL_CLOSED" then
        lastMoney, atMailbox = GetMoney(), false

    elseif event == "AUCTION_HOUSE_SHOW" then
        atAuctionHouse = true

    elseif event == "AUCTION_HOUSE_CLOSED" then
        atAuctionHouse = false

    elseif event == "ZONE_CHANGED_NEW_AREA" then
        OnZoneChange()

    elseif event == "PLAYER_ENTERING_WORLD" then
        -- a1 = isInitialLogin: fresh, paused gold session on login; kept across /reload
        if a1 then
            DB.raw, DB.vendor, DB.ah, DB.elapsed, DB.running = 0, 0, 0, 0, false
            if DB.inst.enteredAt then                -- don't count time spent logged out
                DB.inst.timeIn = (DB.inst.timeIn or 0) + math.max(0, (DB.lastSeen or time()) - DB.inst.enteredAt)
                DB.inst.enteredAt = nil
                DB.inst.leftAt = DB.lastSeen or time()  -- the break started when you logged out
            end
        end
        lastMoney = GetMoney()
        OnZoneChange()
        UpdateBanner()

    elseif event == "PLAYER_LOGOUT" then
        DB.lastSeen = time()

    elseif event == "ADDON_LOADED" and a1 == ADDON then
        PickpocketTrackerDB = PickpocketTrackerDB or {}
        DB = PickpocketTrackerDB
        InitDB()
        CreateMinimapButton()
        CreateBanner()
        RegisterSettings()
        WatchAuctionator()
        f:UnregisterEvent("ADDON_LOADED")
    end
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local function Help()
    local H = function(t) print("|cffffd100" .. t .. "|r") end
    local L = function(cmd, what) print(("  |cffffffff%s|r  |cffaaaaaa%s|r"):format(cmd, what)) end
    H("Pickpocket Tracker commands (/ppt or /pickpocket)")
    H("Banner")
    L("/ppt start, /ppt pause", "Start or pause tracking")
    L("/ppt gold", "Reset the banner (runs and lifetime totals are kept)")
    L("/ppt show, /ppt hide", "Show or hide the banner")
    H("Windows")
    L("/ppt window", "Open the stats window")
    L("/ppt config", "Open Options > AddOns > Pickpocket Tracker")
    L("/ppt coffer, /ppt runs", "Open the stats window on that tab")
    L("/ppt coffer report", "Print coffer stats to chat")
    L("/ppt scan", "Search the AH for coffer item prices (AH must be open)")
    H("Runs")
    L("/ppt runs new", "Save the current run and start a new one")
    L("/ppt runs gap <minutes>", "Minutes away before a new run starts automatically (default 30)")
    L("/ppt runs ask <minutes>", "Minutes without a new BRD run before entering BRD asks (default 25)")
    H("Pickpocket marks")
    L("/ppt marks", "Clear pickpocket marks")
    L("/ppt reset", "Clear pickpocket marks and reset the banner")
    H("Clearing saved data")
    L("/ppt coffer reset", "Clear coffer stats")
    L("/ppt coffer merge", "Move unidentified containers into Relic Coffer stats")
    L("/ppt runs reset", "Clear run history and restart the current run")
    L("/ppt lifetime reset", "Clear lifetime totals")
    H("Troubleshooting")
    L("/ppt debug", "Turn debug messages on or off")
end

SLASH_PICKPOCKETTRACKER1 = "/ppt"
SLASH_PICKPOCKETTRACKER2 = "/pickpocket"
SlashCmdList.PICKPOCKETTRACKER = function(msg)
    msg = strtrim((msg or ""):lower())
    if msg == "reset" then
        ResetMarks(true); ResetGold(true)
        Msg("Pickpocket marks cleared and banner reset.")
    elseif msg == "start" then StartGPH()
    elseif msg == "pause" then PauseGPH()
    elseif msg == "show"  then SetBanner(true)
    elseif msg == "hide"  then SetBanner(false)
    elseif msg == "marks" then ResetMarks()
    elseif msg == "gold"  then ResetGold()
    elseif msg == "window" or msg == "stats" then
        OpenWindow()
    elseif msg == "scan" then
        ScanCofferPrices()
    elseif msg == "config" or msg == "options" or msg == "settings" then
        OpenSettings()
    elseif msg == "runs" then
        OpenWindow("runs")
    elseif msg:match("^runs gap") then
        local m = tonumber(msg:match("^runs gap%s+(%d+)$"))
        if m and m >= 1 then DB.runGap = m end
        Msg(("A new run starts automatically after %s away from an instance."):format(Plural(DB.runGap, "minute")))
    elseif msg:match("^runs ask") then
        local m = tonumber(msg:match("^runs ask%s+(%d+)$"))
        if m and m >= 1 then DB.askAfter = m end
        Msg(("If no new run is detected for %s, entering Blackrock Depths asks whether to start one."):format(Plural(DB.askAfter, "minute")))
    elseif msg == "runs new" then
        NewInstance(DB.inst.map, DB.inst.name, nil)   -- saves the current run, starts a fresh one
        Msg("Started a new run.")
    elseif msg == "runs reset" then
        wipe(DB.history)
        local c = DB.inst                    -- the current run starts over too (not saved)
        DB.inst = { map = c.map, name = c.name, zone = c.zone, gold = 0, started = time(),
                    enteredAt = inInstance and time() or nil }
        UpdateBanner()
        UpdateWindow()
        Msg("Run history cleared and current run restarted.")
    elseif msg == "lifetime reset" then
        DB.life = { coin = 0, vendor = 0, ah = 0, pickpockets = 0, coffers = 0, since = time() }
        UpdateWindow()
        Msg("Lifetime totals cleared.")
    elseif msg:match("^coffer") then
        local arg = strtrim(msg:sub(7))
        if arg == "" then OpenWindow("coffers")
        elseif arg == "report" then CofferReport()
        elseif arg == "reset" then
            for kind in pairs(DB.coffers) do
                DB.coffers[kind] = { opened = 0, coin = 0, items = {} }
            end
            wipe(DB.sackQueue)        -- sacks from before the reset shouldn't count
            UpdateWindow()
            Msg("Coffer stats cleared.")
        elseif arg == "merge" then
            -- fold "Unidentified" BRD containers into Relic Coffer stats
            local u = DB.coffers[UNKNOWN]
            if u and u.opened > 0 then
                local r = CofferData("Relic Coffer")
                r.opened, r.coin = r.opened + u.opened, r.coin + u.coin
                for id, q in pairs(u.items) do r.items[id] = (r.items[id] or 0) + q end
                DB.coffers[UNKNOWN] = nil
                for _, q in pairs(DB.sackQueue) do          -- waiting sacks follow the merge
                    for i, kind in ipairs(q) do if kind == UNKNOWN then q[i] = "Relic Coffer" end end
                end
                Msg(("Moved %s into Relic Coffer stats."):format(Plural(u.opened, "unidentified container")))
            else
                Msg("There are no unidentified containers to merge.")
            end
            UpdateWindow()
        else
            Msg("Unknown option. Try /ppt coffer, /ppt coffer report, /ppt coffer reset or /ppt coffer merge.")
        end
    elseif msg == "debug" then
        DB.debug = not DB.debug
        Msg(DB.debug and "Debug messages on." or "Debug messages off.")
    else Help() end
end

-- Pickpocket Tracker (WoW Forever)
-- Event-driven: no combat log, no always-on OnUpdate.

local ADDON       = ...
local PICK_POCKET = 921          -- Pick Pocket spell ID (name is also checked, see below)
local RESET_TIME  = 8 * 60       -- seconds until a mob can be picked again
local SIZE        = 14           -- nameplate circle size in pixels
local GPH_REFRESH = 5            -- seconds between banner refreshes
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
    if DB and DB.debug then print("|cff88ccffPPT debug:|r", ...) end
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
    if reason == "cast" then DB.life.pickpockets = DB.life.pickpockets + 1 end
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
    if not quiet then print("|cffffd100Pickpocket Tracker:|r pickpocket marks reset.") end
end

---------------------------------------------------------------------------
-- Gold tracking
---------------------------------------------------------------------------
local lastMoney
local atMerchant = false
local atMailbox = false
local inInstance, curMap, curName = false, nil, nil
local needZoneCheck = false
local UpdateWindow               -- stats window refresh; defined with the window below

local function Money(copper)
    copper = math.floor(copper or 0)
    local g = math.floor(copper / 10000)
    local s = math.floor(copper / 100) % 100
    local c = copper % 100
    if g > 0 then
        return ("|cffffd700%d|rg |cffc7c7cf%02d|rs"):format(g, s)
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

local banner, line1, line2, toggleBtn
local NAME_MAX = 12              -- instance names longer than this get abbreviated

-- "Shadowfang Keep" -> "SK", "Blackrock Depths" -> "BD", "Deadmines" stays.
local SKIP = { the = true, of = true, ["and"] = true }
local function ShortName(name)
    if not name then return nil end
    name = name:gsub(":.*$", "")                 -- drop wing suffixes like ": Graveyard"
    if #name <= NAME_MAX then return name end
    local abbr = ""
    for word in name:gmatch("[%w']+") do
        if not SKIP[word:lower()] then abbr = abbr .. word:sub(1, 1):upper() end
    end
    if #abbr >= 2 then return abbr end
    return name:sub(1, NAME_MAX - 1) .. "…"
end

local function UpdateBanner()
    if not banner or not banner:IsShown() then return end
    local elapsed = Elapsed()
    local total = DB.raw + DB.vendor + DB.ah
    local gph = elapsed >= GPH_MIN and Money(total / elapsed * 3600) or "--"
    local inst = DB.inst.name and (ShortName(DB.inst.name) .. ": " .. Money(DB.inst.gold)) or "Inst: -"
    local state = DB.running and "" or "  |cff999999(paused)|r"
    local ah = HasAH() and ("   |   AH: " .. Money(DB.ah)) or ""
    line1:SetText(("Raw: %s   |   Vendor: %s%s"):format(Money(DB.raw), Money(DB.vendor), ah))
    line2:SetText(("GPH: %s   |   %s%s"):format(gph, inst, state))
    toggleBtn:SetText(DB.running and "Pause" or "Start")
    local w = math.max(line1:GetStringWidth(), line2:GetStringWidth())
    banner:SetWidth(w + toggleBtn:GetWidth() + 24)
end

-- Buckets: Raw = coin, Vendor = items valued at vendor price, AH = items valued
-- at auction price (when that beats vendor). All three only count while running;
-- GPH uses their sum. Instance gold (everything) always counts.
local function AddEarned(copper, wasInInstance, bucket)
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
    DB.life[key] = DB.life[key] + copper           -- lifetime totals count even while paused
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

-- Seconds spent inside a run (only counts time actually inside the instance).
local function RunTime(r)
    return (r.timeIn or 0) + (r.enteredAt and (time() - r.enteredAt) or 0)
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

local function ResetGold(quiet)
    DB.raw, DB.vendor, DB.ah, DB.elapsed, DB.runStart = 0, 0, 0, 0, time()
    ArchiveRun(DB.inst)
    DB.inst = { gold = 0 }
    if inInstance then NewInstance(curMap, curName, nil); needZoneCheck = true end
    UpdateBanner()
    if not quiet then print("|cffffd100Pickpocket Tracker:|r gold session reset.") end
end

---------------------------------------------------------------------------
-- BRD coffers (Relic Coffer, Dark Coffer). Stats are kept per coffer type and
-- never cleared by /ppt reset, so the sample keeps growing across sessions.
---------------------------------------------------------------------------
local COFFER_TYPES = { "Relic Coffer", "Dark Coffer" }
local IS_COFFER    = { ["Relic Coffer"] = true, ["Dark Coffer"] = true }
local COFFER_KEY   = 11078        -- Relic Coffer Key
local OPENING      = 6477         -- generic "Opening" cast used on locked objects
local BRD_MAP      = 230          -- Blackrock Depths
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

local function IsBRD(map, name)
    return map == BRD_MAP or name == "Blackrock Depths"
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
local cofferSlots = {}           -- [slot] = { itemID, quantity } for the open coffer

-- Snapshot the coffer's loot; each item is credited when its slot is taken.
local function SnapshotCofferSlots()
    wipe(cofferSlots)
    local ITEM = (Enum and Enum.LootSlotType and Enum.LootSlotType.Item) or 1
    for slot = 1, GetNumLootItems() do
        if GetLootSlotType(slot) == ITEM then
            local link = GetLootSlotLink(slot)
            local _, _, qty = GetLootSlotInfo(slot)
            local id = link and not issecret(link) and tonumber(link:match("|Hitem:(%d+)"))
            if id and not issecret(qty) then cofferSlots[slot] = { id, qty or 1 } end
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
    if UpdateWindow then UpdateWindow() end
end

local function CofferCoin(copper)
    local kind = CofferActive()
    if kind then
        local c = CofferData(kind)
        c.coin = c.coin + copper
    end
end

-- Auction price from Auctionator or TSM if either is installed, else nil.
-- Pass an item link when you have one (exact variant), else an item ID.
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
    local st = { n = n, coin = C.coin, vendor = 0, ah = 0, rows = {}, keyPrice = C.keyPrice }
    for id, qty in pairs(C.items) do
        local v = select(11, C_Item.GetItemInfo(id))
        if not v then st.missing = true; C_Item.RequestLoadItemDataByID(id); v = 0 end
        local a, src = AHPrice(id)
        if src then st.ahSource = src end
        local each = math.max(a or 0, v)          -- AH price, or vendor if it can't be auctioned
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
            print(("|cffffd100%s:|r %d opened%s"):format(kind, n,
                n < 20 and "  |cff999999(small sample)|r" or ""))
            print(("  Avg coin: %s   Avg items (vendor): %s"):format(Money(st.coin / n), Money(st.vendor / n)))
            print(("  Break-even key: %s vendoring%s"):format(Money(st.perVendor),
                st.ahSource and (", %s with AH"):format(Money(st.perAH)) or ""))
            if st.keyPrice then
                print(("  At %s per key: %s vendoring%s"):format(Money(st.keyPrice), Signed(st.perVendor - st.keyPrice),
                    st.ahSource and (", %s with AH"):format(Signed(st.perAH - st.keyPrice)) or ""))
            end
        end
    end
    local u = DB.coffers[UNKNOWN]
    if u and u.opened > 0 then
        print(("|cff999999%d unidentified BRD containers (counted by the BRD fallback, not in the averages above).|r"):format(u.opened))
    end
    if not any then print("|cffffd100Pickpocket Tracker:|r no coffers opened yet.") end
end

-- Coin. Vendor sales and mailbox gold (AH sales) are skipped: those items were
-- already counted at their vendor/AH value when looted.
local function OnMoney()
    local now = GetMoney()
    local delta = now - (lastMoney or now)
    lastMoney = now
    if delta > 0 and not atMerchant and not atMailbox then
        AddEarned(delta, inInstance)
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
    local wasInInstance = inInstance
    local function credit()
        local v = select(11, C_Item.GetItemInfo(link)) or 0
        local a = AHPrice(nil, link)
        if a and a > v then
            AddEarned(a * qty, wasInInstance, "ah")
        else
            AddEarned(v * qty, wasInInstance, "vendor")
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

local function OnZoneChange()
    local wasIn = inInstance
    local isIn, iType = IsInInstance()
    inInstance = isIn and (iType == "party" or iType == "raid" or iType == "scenario")
    if not inInstance then
        needZoneCheck = false
        if DB.inst.enteredAt then                  -- left the instance: bank the time inside
            DB.inst.timeIn = RunTime(DB.inst)
            DB.inst.enteredAt = nil
        end
        return
    end
    local name, _, _, _, _, _, _, mapID = GetInstanceInfo()
    curMap, curName = mapID, name
    if DB.inst.map ~= mapID then
        NewInstance(mapID, name, nil)
    elseif not wasIn and not DB.inst.enteredAt then
        DB.inst.enteredAt = time()                 -- back inside the same run
    end
    needZoneCheck = true
end

-- Creature GUID: Creature-0-server-mapID-zoneUID-npcID-spawnUID
-- zoneUID differs between copies of the same dungeon, so a reset shows up as a new value.
local function CheckZone(guid)
    local kind, _, _, map, zone = strsplit("-", guid)
    if (kind ~= "Creature" and kind ~= "Vehicle") or tonumber(map) ~= curMap then return end
    needZoneCheck = false
    if DB.inst.zone == nil then
        DB.inst.zone = zone
    elseif DB.inst.zone ~= zone then
        NewInstance(curMap, curName, zone)
    end
end

---------------------------------------------------------------------------
-- Banner: [Start/Pause]  Raw | GPH | Instance   (drag to move)
---------------------------------------------------------------------------
local function CreateBanner()
    banner = CreateFrame("Frame", "PickpocketTrackerBanner", UIParent)
    banner:SetSize(240, 36)
    banner:SetFrameStrata("MEDIUM")
    banner:SetClampedToScreen(true)
    banner:SetMovable(true)
    banner:EnableMouse(true)
    banner:RegisterForDrag("LeftButton")

    local bg = banner:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0, 0, 0, 0.55)

    toggleBtn = CreateFrame("Button", nil, banner, "UIPanelButtonTemplate")
    toggleBtn:SetSize(50, 18)
    toggleBtn:SetPoint("LEFT", 5, 0)
    toggleBtn:SetNormalFontObject("GameFontNormalSmall")
    toggleBtn:SetHighlightFontObject("GameFontHighlightSmall")
    toggleBtn:SetScript("OnClick", ToggleGPH)

    line1 = banner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    line1:SetPoint("BOTTOMLEFT", toggleBtn, "RIGHT", 9, 1)
    line1:SetJustifyH("LEFT")
    line2 = banner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    line2:SetPoint("TOPLEFT", toggleBtn, "RIGHT", 9, -1)
    line2:SetJustifyH("LEFT")

    local p = DB.bannerPos
    banner:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    banner:SetScript("OnDragStart", banner.StartMoving)
    banner:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self:SetUserPlaced(false)
        local point, _, rel, x, y = self:GetPoint()
        DB.bannerPos = { point, rel, x, y }
    end)
    banner:SetScript("OnShow", UpdateBanner)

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
-- Stats window: Coffers | BRD Runs | Overview & Settings
-- Built the first time it's opened; only refreshes while shown.
---------------------------------------------------------------------------
local win, tabs, pages, curTab = nil, {}, {}, "coffers"
local refreshQueued = false
local cofferCells, keyBoxes, cofferNote = {}, {}, nil
local runCells, recentLines, runNote = {}, {}, nil
local lifeCells, checks = {}, {}
local NONE = "|cff999999--|r"

local function Hours(secs)
    secs = math.floor(secs or 0)
    if secs < 3600 then return ("%dm"):format(math.floor(secs / 60)) end
    return ("%dh %02dm"):format(math.floor(secs / 3600), math.floor(secs / 60) % 60)
end

local function Label(parent, text, x, y, font)
    local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
    fs:SetPoint("TOPLEFT", x, y)
    fs:SetJustifyH("LEFT")
    if text then fs:SetText(text) end
    return fs
end

local function Value(parent, x, y)
    local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    fs:SetPoint("TOPRIGHT", parent, "TOPLEFT", x, y)
    fs:SetJustifyH("RIGHT")
    return fs
end

-- ---------- Coffers tab ----------
local function BuildCoffersPage(page)
    local COLS = { ["Relic Coffer"] = 285, ["Dark Coffer"] = 385 }   -- right edge of each column
    Label(page, "Relic Coffer", 220, -8, "GameFontNormalSmall")
    Label(page, "Dark Coffer", 320, -8, "GameFontNormalSmall")
    local rows = {
        { "opened",   "Opened" },
        { "coin",     "Avg coin" },
        { "vendor",   "Avg items (vendor)" },
        { "ah",       "Avg items (AH)" },
        { "beVendor", "Break-even key (vendor)" },
        { "beAH",     "Break-even key (AH)" },
        { "key",      "Key price" },
        { "pVendor",  "Profit / coffer (vendor)" },
        { "pAH",      "Profit / coffer (AH)" },
        { "top",      "Best item / coffer" },
    }
    local y = -28
    for _, r in ipairs(rows) do
        Label(page, r[2], 12, y)
        for kind, x in pairs(COLS) do
            cofferCells[kind] = cofferCells[kind] or {}
            if r[1] == "key" then
                local box = CreateFrame("EditBox", nil, page, "InputBoxTemplate")
                box:SetSize(80, 18)
                box:SetPoint("TOPRIGHT", page, "TOPLEFT", x, y + 3)
                box:SetAutoFocus(false)
                box:SetJustifyH("RIGHT")
                local function restore(self)
                    local kp = DB.coffers[kind] and DB.coffers[kind].keyPrice
                    self:SetText(kp and PlainMoney(kp) or "")
                end
                box:SetScript("OnEnterPressed", function(self)
                    local txt = strtrim(self:GetText():lower())
                    if txt == "" then
                        CofferData(kind).keyPrice = nil
                    else
                        local v = ParseMoney(txt)
                        if v then CofferData(kind).keyPrice = v
                        else print("|cffffd100Pickpocket Tracker:|r couldn't read that price. Try 2g50s or 2.5") end
                    end
                    restore(self)
                    self:ClearFocus()
                    UpdateWindow()
                end)
                box:SetScript("OnEscapePressed", function(self) restore(self); self:ClearFocus() end)
                box.restore = restore
                keyBoxes[kind] = box
            else
                cofferCells[kind][r[1]] = Value(page, x, y)
            end
        end
        y = y - (r[1] == "key" and 23 or 17)
    end
    cofferNote = Label(page, nil, 12, y - 6, "GameFontDisableSmall")
    cofferNote:SetWidth(370)
end

local function UpdateCoffersPage()
    local notes = {}
    for kind, cells in pairs(cofferCells) do
        local st = CofferStats(kind)
        local n = st.n
        cells.opened:SetText(n)
        if not keyBoxes[kind]:HasFocus() then keyBoxes[kind].restore(keyBoxes[kind]) end
        if n == 0 then
            for k, fs in pairs(cells) do if k ~= "opened" then fs:SetText(NONE) end end
        else
            cells.coin:SetText(Money(st.coin / n))
            cells.vendor:SetText(Money(st.vendor / n))
            cells.ah:SetText(st.ahSource and Money(st.ah / n) or NONE)
            cells.beVendor:SetText(Money(st.perVendor))
            cells.beAH:SetText(st.ahSource and Money(st.perAH) or NONE)
            local kp = st.keyPrice
            cells.pVendor:SetText(kp and Signed(st.perVendor - kp) or NONE)
            cells.pAH:SetText((kp and st.ahSource) and Signed(st.perAH - kp) or NONE)
            local top = st.rows[1]
            if top then
                local name = C_Item.GetItemNameByID(top.id) or ("item " .. top.id)
                if #name > 12 then name = name:sub(1, 11) .. "…" end
                cells.top:SetText(name)
            else
                cells.top:SetText(NONE)
            end
            if n < 20 then notes[#notes + 1] = kind .. ": small sample, averages will swing." end
            if st.missing then notes[#notes + 1] = "Some item prices still loading." end
        end
    end
    if not HasAH() then notes[#notes + 1] = "Install Auctionator or TSM for AH prices." end
    local u = DB.coffers[UNKNOWN]
    if u and u.opened > 0 then
        notes[#notes + 1] = u.opened .. " unidentified BRD containers (not in the averages)."
    end
    notes[#notes + 1] = "Enter a key price (2g50s or 2.5) and press Enter."
    cofferNote:SetText(table.concat(notes, "\n"))
end

-- ---------- BRD Runs tab ----------
local function BRDRuns()
    local runs = {}
    for _, r in ipairs(DB.history) do
        if IsBRD(r.map, r.name) then runs[#runs + 1] = r end
    end
    return runs
end

local function BuildRunsPage(page)
    local rows = {
        { "runs",    "Runs recorded" },
        { "gold",    "Avg gold / run" },
        { "coin",    "  Avg coin / run" },
        { "vendor",  "  Avg vendor items / run" },
        { "ah",      "  Avg AH items / run" },
        { "time",    "Avg time / run" },
        { "gph",     "Gold / hour inside BRD" },
        { "coffers", "Avg coffers / run" },
        { "best",    "Best run" },
        { "total",   "Total from BRD" },
        { "current", "Current run" },
    }
    local y = -10
    for _, r in ipairs(rows) do
        Label(page, r[2], 12, y)
        runCells[r[1]] = Value(page, 385, y)
        y = y - 17
    end
    Label(page, "Recent runs", 12, y - 6, "GameFontNormalSmall")
    y = y - 24
    for i = 1, 5 do
        recentLines[i] = Label(page, nil, 12, y)
        y = y - 15
    end
    runNote = Label(page, nil, 12, y - 4, "GameFontDisableSmall")
    runNote:SetWidth(250)
end

local function UpdateRunsPage()
    local runs = BRDRuns()
    local n = #runs
    runCells.runs:SetText(n)
    if n == 0 then
        for k, fs in pairs(runCells) do if k ~= "runs" and k ~= "current" then fs:SetText(NONE) end end
        for i = 1, 5 do recentLines[i]:SetText("") end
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
        runCells.best:SetText(("%s  (%s)"):format(Money(best.gold), date("%b %d", best.date)))
        runCells.total:SetText(Money(t.gold))
        for i = 1, 5 do
            local r = runs[n - i + 1]
            recentLines[i]:SetText(r and ("%s   %s   %s   %d coffers"):format(
                date("%b %d %H:%M", r.date), Hours(r.time), Money(r.gold), r.coffers or 0) or "")
        end
    end
    local cur = DB.inst
    if cur.name and IsBRD(cur.map, cur.name) then
        runCells.current:SetText(("%s in %s"):format(Money(cur.gold), Hours(RunTime(cur))))
    else
        runCells.current:SetText(NONE)
    end
    runNote:SetText("A run is saved when you enter a different instance or a reset copy " ..
        "of BRD. The current run joins the averages then.")
end

-- ---------- Overview & Settings tab ----------
local function BuildOverviewPage(page)
    Label(page, "Lifetime totals", 12, -8, "GameFontNormalSmall")
    local rows = {
        { "coin",        "Coin" },
        { "vendor",      "Items (vendor value)" },
        { "ah",          "Items (AH value)" },
        { "total",       "Total" },
        { "pickpockets", "Pickpockets" },
        { "coffers",     "Coffers opened" },
        { "since",       "Tracking since" },
    }
    local y = -26
    for _, r in ipairs(rows) do
        Label(page, r[2], 12, y)
        lifeCells[r[1]] = Value(page, 385, y)
        y = y - 17
    end

    Label(page, "Settings", 12, y - 10, "GameFontNormalSmall")
    y = y - 28
    local function Check(key, text, get, set)
        local cb = CreateFrame("CheckButton", nil, page, "UICheckButtonTemplate")
        cb:SetSize(22, 22)
        cb:SetPoint("TOPLEFT", 8, y)
        local fs = cb.Text or cb.text
        if fs then fs:SetText(text); fs:SetFontObject("GameFontHighlightSmall") end
        cb:SetScript("OnClick", function(self) set(self:GetChecked()) end)
        cb.get = get
        checks[key] = cb
        y = y - 24
    end
    Check("banner", "Show gold banner",
        function() return DB.showBanner end,
        function(v) SetBanner(v) end)
    Check("circles", "Show pickpocket circles on nameplates",
        function() return not DB.hideCircles end,
        function(v) DB.hideCircles = not v; RefreshAll() end)
    Check("minimap", "Show minimap button",
        function() return not DB.hideMinimap end,
        function(v)
            DB.hideMinimap = not v
            local b = _G.PickpocketTrackerMinimapButton
            if b then b:SetShown(v) end
            if not v then print("|cffffd100Pickpocket Tracker:|r minimap button hidden. Use /ppt window to open this window.") end
        end)
end

local function UpdateOverviewPage()
    local L = DB.life
    lifeCells.coin:SetText(Money(L.coin))
    lifeCells.vendor:SetText(Money(L.vendor))
    lifeCells.ah:SetText(Money(L.ah))
    lifeCells.total:SetText(Money(L.coin + L.vendor + L.ah))
    lifeCells.pickpockets:SetText(L.pickpockets)
    lifeCells.coffers:SetText(L.coffers)
    lifeCells.since:SetText(date("%b %d, %Y", L.since))
    for _, cb in pairs(checks) do cb:SetChecked(cb.get()) end
end

-- ---------- window shell ----------
local PAGES = {
    { "coffers",  "Coffers",             BuildCoffersPage,  UpdateCoffersPage },
    { "runs",     "BRD Runs",            BuildRunsPage,     UpdateRunsPage },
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
    for k, page in pairs(pages) do page:SetShown(k == key) end
    for k, b in pairs(tabs) do b:SetEnabled(k ~= key) end
    UpdateWindow()
end

local function CreateWindow()
    win = CreateFrame("Frame", "PickpocketTrackerWindow", UIParent)
    win:SetSize(400, 340)
    win:SetFrameStrata("DIALOG")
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

    local bg = win:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0.05, 0.05, 0.05, 0.92)
    local edge = win:CreateTexture(nil, "BORDER")
    edge:SetPoint("TOPLEFT", 0, -26)
    edge:SetPoint("TOPRIGHT", 0, -26)
    edge:SetHeight(1)
    edge:SetColorTexture(1, 0.82, 0, 0.4)

    local title = win:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 10, -7)
    title:SetText("Pickpocket Tracker")

    local close = CreateFrame("Button", nil, win, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 2, 2)

    local x = 8
    for _, pg in ipairs(PAGES) do
        local key = pg[1]
        local b = CreateFrame("Button", nil, win, "UIPanelButtonTemplate")
        b:SetText(pg[2])
        b:SetSize(b:GetFontString():GetStringWidth() + 20, 20)
        b:SetPoint("TOPLEFT", x, -32)
        b:SetScript("OnClick", function() SelectTab(key) end)
        x = x + b:GetWidth() + 4
        tabs[key] = b

        local page = CreateFrame("Frame", nil, win)
        page:SetPoint("TOPLEFT", 0, -56)
        page:SetPoint("BOTTOMRIGHT")
        page:Hide()
        pg[3](page)
        pages[key] = page
    end

    local p = DB.winPos
    win:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    win:SetScript("OnShow", UpdateWindow)
    win:Hide()
end

local function OpenWindow(tab)
    if not win then CreateWindow() end
    if tab == nil and win:IsShown() then win:Hide(); return end
    win:Show()
    SelectTab(tab or DB.winTab or "coffers")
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
        GameTooltip:AddLine("Click: open stats & settings window", 1, 1, 1)
        GameTooltip:AddLine("Right-click: show/hide gold banner", 1, 1, 1)
        GameTooltip:AddLine("Drag: move button", 1, 1, 1)
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", GameTooltip_Hide)

    PositionButton(DB.angle)
    btn:SetShown(not DB.hideMinimap)
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local f = CreateFrame("Frame")
for _, e in ipairs({
    "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA",
    "PLAYER_MONEY", "CHAT_MSG_LOOT", "LOOT_READY", "MERCHANT_SHOW", "MERCHANT_CLOSED",
    "NAME_PLATE_UNIT_ADDED", "NAME_PLATE_UNIT_REMOVED", "UI_ERROR_MESSAGE",
    "LOOT_CLOSED", "MAIL_SHOW", "MAIL_CLOSED", "LOOT_SLOT_CLEARED", "GET_ITEM_INFO_RECEIVED",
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
        if needZoneCheck and guid then CheckZone(guid) end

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
        if IsPickPocket(a3) then MarkTarget("cast") end

    elseif event == "UNIT_SPELLCAST_SENT" then
        -- unit, targetName, castGUID, spellID
        OnOpenStart(a2, a4)

    elseif event == "LOOT_CLOSED" then
        CofferClosed()

    elseif event == "LOOT_SLOT_CLEARED" then
        CofferSlotCleared(a1)

    elseif event == "GET_ITEM_INFO_RECEIVED" then
        -- item prices finished loading: refresh the window once (batched)
        if win and win:IsShown() and not refreshQueued then
            refreshQueued = true
            C_Timer.After(0.5, function() refreshQueued = false; UpdateWindow() end)
        end

    elseif event == "LOOT_READY" then
        if CheckCofferLoot() then return end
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

    elseif event == "ZONE_CHANGED_NEW_AREA" then
        OnZoneChange()

    elseif event == "PLAYER_ENTERING_WORLD" then
        -- a1 = isInitialLogin: fresh, paused gold session on login; kept across /reload
        if a1 then
            DB.raw, DB.vendor, DB.ah, DB.elapsed, DB.running = 0, 0, 0, 0, false
            if DB.inst.enteredAt then                -- don't count time spent logged out
                DB.inst.timeIn = (DB.inst.timeIn or 0) + math.max(0, (DB.lastSeen or time()) - DB.inst.enteredAt)
                DB.inst.enteredAt = nil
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
        DB.angle     = DB.angle or 225
        DB.raw       = DB.raw or 0
        DB.vendor    = DB.vendor or 0
        DB.ah        = DB.ah or 0
        DB.elapsed   = DB.elapsed or 0
        DB.runStart  = DB.runStart or time()
        DB.running   = DB.running or false
        DB.inst      = DB.inst or { gold = 0 }
        DB.coffers   = DB.coffers or {}
        DB.cofferObjects = DB.cofferObjects or {}
        DB.history   = DB.history or {}
        DB.life      = DB.life or { coin = 0, vendor = 0, ah = 0, pickpockets = 0, coffers = 0, since = time() }
        DB.winPos    = DB.winPos or { "CENTER", "CENTER", 0, 60 }
        if DB.coffer then                          -- migrate v1.9-1.12 single Relic Coffer stats
            local old = DB.coffer
            DB.coffers["Relic Coffer"] = { opened = old.opened or 0, coin = old.coin or 0,
                                           items = old.items or {}, keyPrice = old.keyPrice }
            for obj in pairs(old.objects or {}) do DB.cofferObjects[obj] = "Relic Coffer" end
            DB.coffer = nil
        end
        DB.cofferPos, DB.showCoffer = nil, nil
        DB.cofferPos = DB.cofferPos or { "CENTER", "CENTER", 300, 0 }
        DB.bannerPos = DB.bannerPos or { "TOP", "TOP", 0, -120 }
        DB.start     = nil   -- old field from v1.2-1.4
        if DB.showBanner == nil then DB.showBanner = true end
        CreateMinimapButton()
        CreateBanner()
        f:UnregisterEvent("ADDON_LOADED")
    end
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local function Help()
    print("|cffffd100Pickpocket Tracker commands:|r")
    print("  /ppt start  - start gold-per-hour tracking")
    print("  /ppt pause  - pause gold-per-hour tracking")
    print("  /ppt reset  - reset all data (pickpocket marks and gold)")
    print("  /ppt show   - show the gold banner")
    print("  /ppt hide   - hide the gold banner")
    print("  /ppt marks  - reset pickpocket marks only")
    print("  /ppt gold   - reset gold session only")
    print("  /ppt window          - open the stats & settings window")
    print("  /ppt coffer          - open the window on the Coffers tab")
    print("  /ppt coffer <price>  - set the Relic Coffer Key price (e.g. 2g50s or 2.5)")
    print("  /ppt coffer report   - print coffer stats to chat")
    print("  /ppt runs            - open the window on the BRD Runs tab")
    print("  /ppt coffer reset    - clear coffer stats")
    print("  /ppt coffer merge    - move Unidentified containers into Relic Coffer stats")
    print("  /ppt runs reset      - clear run history")
    print("  /ppt lifetime reset  - reset lifetime totals")
    print("  /ppt debug  - toggle debug messages")
end

SLASH_PICKPOCKETTRACKER1 = "/ppt"
SlashCmdList.PICKPOCKETTRACKER = function(msg)
    msg = strtrim((msg or ""):lower())
    if msg == "reset" then
        ResetMarks(true); ResetGold(true)
        print("|cffffd100Pickpocket Tracker:|r all data reset.")
    elseif msg == "start" then StartGPH()
    elseif msg == "pause" then PauseGPH()
    elseif msg == "show"  then SetBanner(true)
    elseif msg == "hide"  then SetBanner(false)
    elseif msg == "marks" then ResetMarks()
    elseif msg == "gold"  then ResetGold()
    elseif msg == "window" or msg == "options" or msg == "stats" then
        OpenWindow()
    elseif msg == "runs" then
        OpenWindow("runs")
    elseif msg == "runs reset" then
        wipe(DB.history)
        UpdateWindow()
        print("|cffffd100Pickpocket Tracker:|r run history cleared.")
    elseif msg == "lifetime reset" then
        DB.life = { coin = 0, vendor = 0, ah = 0, pickpockets = 0, coffers = 0, since = time() }
        UpdateWindow()
        print("|cffffd100Pickpocket Tracker:|r lifetime totals reset.")
    elseif msg:match("^coffer") then
        local arg = strtrim(msg:sub(7))
        if arg == "" then OpenWindow("coffers")
        elseif arg == "report" then CofferReport()
        elseif arg == "reset" then
            for kind, c in pairs(DB.coffers) do
                DB.coffers[kind] = { opened = 0, coin = 0, items = {}, keyPrice = c.keyPrice }
            end
            UpdateWindow()
            print("|cffffd100Pickpocket Tracker:|r coffer stats cleared.")
        elseif arg == "merge" then
            -- fold "Unidentified" BRD containers into Relic Coffer stats
            local u = DB.coffers[UNKNOWN]
            if u and u.opened > 0 then
                local r = CofferData("Relic Coffer")
                r.opened, r.coin = r.opened + u.opened, r.coin + u.coin
                for id, q in pairs(u.items) do r.items[id] = (r.items[id] or 0) + q end
                DB.coffers[UNKNOWN] = nil
                print(("|cffffd100Pickpocket Tracker:|r moved %d unidentified containers into Relic Coffer."):format(u.opened))
            else
                print("|cffffd100Pickpocket Tracker:|r no unidentified containers to merge.")
            end
            UpdateWindow()
        else
            local v = ParseMoney(arg)
            if v then
                CofferData("Relic Coffer").keyPrice = v
                OpenWindow("coffers")
            else
                print("|cffffd100Pickpocket Tracker:|r couldn't read that price. Try /ppt coffer 2g50s or /ppt coffer 2.5")
            end
        end
    elseif msg == "debug" then
        DB.debug = not DB.debug
        print("|cffffd100Pickpocket Tracker:|r debug " .. (DB.debug and "on" or "off"))
    else Help() end
end

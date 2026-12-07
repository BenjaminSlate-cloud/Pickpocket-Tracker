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
    if show then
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
    if wasInInstance then DB.inst.gold = DB.inst.gold + copper end
    UpdateBanner()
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

local function NewInstance(map, name, zone)
    DB.inst = { map = map, name = name, zone = zone, gold = 0 }
    UpdateBanner()
end

local function ResetGold(quiet)
    DB.raw, DB.vendor, DB.ah, DB.elapsed, DB.runStart = 0, 0, 0, 0, time()
    DB.inst = { gold = 0 }
    if inInstance then NewInstance(curMap, curName, nil); needZoneCheck = true end
    UpdateBanner()
    if not quiet then print("|cffffd100Pickpocket Tracker:|r gold session reset.") end
end

---------------------------------------------------------------------------
-- Relic Coffer stats (BRD). Kept separately and never cleared by /ppt reset,
-- so the sample keeps growing across sessions.
---------------------------------------------------------------------------
local COFFER_NAME = "Relic Coffer"
local COFFER_KEY  = 11078        -- Relic Coffer Key
local OPENING     = 6477         -- generic "Opening" cast used on locked objects
local BRD_MAP     = 230          -- Blackrock Depths
local pendingOpen                -- snapshot taken when an Opening cast starts
local cofferOpen, cofferGrace = false, 0
local UpdateCofferPanel          -- defined with the panel below; refreshes it if shown

local function CofferActive()
    return cofferOpen or GetTime() < cofferGrace
end

local function KeyCount()
    return C_Item.GetItemCount(COFFER_KEY) or 0
end

local function InBRD()
    if not inInstance then return false end
    local name, _, _, _, _, _, _, mapID = GetInstanceInfo()
    return mapID == BRD_MAP or name == "Blackrock Depths"
end

-- Name of the object under the mouse, read from the tooltip (nil if unavailable).
local function TooltipName()
    if not GameTooltip:IsShown() then return nil end
    local fs = _G.GameTooltipTextLeft1
    local txt = fs and fs:GetText()
    if txt and not issecret(txt) and txt ~= "" then return txt end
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
    if not isOpening and name ~= COFFER_NAME then return end
    pendingOpen = { t = GetTime(), keys = KeyCount(), name = name, tip = TooltipName() }
    Debug(("opening: castTarget=%s tooltip=%s keys=%d"):format(
        tostring(pendingOpen.name), tostring(pendingOpen.tip), pendingOpen.keys))
end

-- Called on LOOT_READY: was this loot window a coffer?
-- Signals, strongest first: a learned coffer object ID, the object's name,
-- a Relic Coffer Key being used up, and finally "an Opening cast inside BRD".
local function CheckCofferLoot()
    local p = pendingOpen
    pendingOpen = nil
    local obj = LootObjectID()
    local isCoffer, why

    if obj and DB.coffer.objects[obj] then
        isCoffer, why = true, "known object " .. obj
    elseif p and obj and GetTime() - p.t < 5 then
        -- obj is required: doors never open a loot window, and mob loot isn't an object
        local named = p.name or p.tip
        if named then
            isCoffer, why = (named == COFFER_NAME), "name '" .. named .. "'"
        elseif KeyCount() < p.keys then
            isCoffer, why = true, "key used"
        elseif InBRD() then
            isCoffer, why = true, "Opening cast in BRD (guess)"
        end
    end

    if p or (obj and DB.debug) then
        Debug(("loot: object=%s keysNow=%d inBRD=%s -> %s (%s)"):format(
            tostring(obj), KeyCount(), tostring(InBRD()), isCoffer and "COFFER" or "not a coffer", why or "no signal"))
    end
    if not isCoffer then return end

    -- remember this object as a coffer, but only when we're sure (not from the BRD guess)
    if obj and why ~= "Opening cast in BRD (guess)" then DB.coffer.objects[obj] = true end
    cofferOpen = true
    DB.coffer.opened = DB.coffer.opened + 1
    Debug("Relic Coffer opened (#" .. DB.coffer.opened .. ")")
    UpdateCofferPanel()
    return true
end

local function CofferClosed()
    if cofferOpen then
        cofferOpen = false
        cofferGrace = GetTime() + 1.5     -- loot messages can land just after the window closes
    end
end

local function CofferCoin(copper)
    if CofferActive() then
        DB.coffer.coin = DB.coffer.coin + copper
        UpdateCofferPanel()
    end
end

local function CofferItem(link, qty)
    if not CofferActive() then return end
    local id = tonumber(link:match("|Hitem:(%d+)"))
    if id then
        DB.coffer.items[id] = (DB.coffer.items[id] or 0) + qty
        UpdateCofferPanel()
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

-- Averages per coffer. Items are stored as counts, so values use today's prices.
local function CofferStats()
    local C = DB.coffer
    local n = C.opened
    local st = { n = n, coin = C.coin, vendor = 0, ah = 0, rows = {} }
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
    local P = "|cffffd100Relic Coffers:|r "
    local st = CofferStats()
    if st.n == 0 then
        print(P .. "none opened yet. Open some in BRD and run /ppt coffer report again.")
        return
    end
    local n = st.n
    print(P .. n .. " opened" .. (n < 20 and "  |cff999999(small sample - averages will swing)|r" or ""))
    print(("  Avg coin: %s   Avg items (vendor): %s"):format(Money(st.coin / n), Money(st.vendor / n)))
    print(("  Break-even key price (vendoring everything): %s"):format(Money(st.perVendor)))
    if st.ahSource then
        print(("  Break-even key price (selling on AH via %s): %s"):format(st.ahSource, Money(st.perAH)))
    else
        print("  |cff999999Install Auctionator or TSM to include auction prices.|r")
    end
    for i = 1, math.min(3, #st.rows) do
        local r = st.rows[i]
        local name = C_Item.GetItemNameByID(r.id) or ("item " .. r.id)
        print(("  Top %d: %s x%d (%s per coffer)"):format(i, name, r.qty, Money(r.value / n)))
    end
    local price = DB.coffer.keyPrice
    if price then
        local line = ("  At %s per key: %s per coffer vendoring"):format(Money(price), Signed(st.perVendor - price))
        if st.ahSource then line = line .. (", %s with AH"):format(Signed(st.perAH - price)) end
        print(line)
    end
    if st.missing then print("  |cff999999Some item prices were still loading; run it again for exact numbers.|r") end
end

---------------------------------------------------------------------------
-- Relic Coffer panel (hidden by default; drag to move)
---------------------------------------------------------------------------
local cofferPanel, cofferVals, keyBox, cofferNote

function UpdateCofferPanel()
    if not cofferPanel or not cofferPanel:IsShown() then return end
    local st = CofferStats()
    local V = cofferVals
    local none = "|cff999999--|r"
    V.opened:SetText(st.n)
    if st.n == 0 then
        for k, fs in pairs(V) do if k ~= "opened" then fs:SetText(none) end end
        cofferNote:SetText("|cff999999Open a Relic Coffer in BRD to start.|r")
        return
    end
    local n = st.n
    V.coin:SetText(Money(st.coin / n))
    V.vendor:SetText(Money(st.vendor / n))
    V.ah:SetText(st.ahSource and Money(st.ah / n) or none)
    V.beVendor:SetText(Money(st.perVendor))
    V.beAH:SetText(st.ahSource and Money(st.perAH) or none)
    local price = DB.coffer.keyPrice
    V.profitVendor:SetText(price and Signed(st.perVendor - price) or none)
    V.profitAH:SetText((price and st.ahSource) and Signed(st.perAH - price) or none)
    local top = st.rows[1]
    if top then
        local name = C_Item.GetItemNameByID(top.id) or ("item " .. top.id)
        if #name > 16 then name = name:sub(1, 15) .. "…" end
        V.top:SetText(name .. " " .. Money(top.value / n))
    else
        V.top:SetText(none)
    end
    local notes = {}
    if n < 20 then notes[#notes + 1] = "Small sample - averages will swing." end
    if not st.ahSource then notes[#notes + 1] = "Install Auctionator or TSM for AH prices." end
    if st.missing then notes[#notes + 1] = "Some prices still loading." end
    cofferNote:SetText("|cff999999" .. table.concat(notes, "\n") .. "|r")
end

local function SetCofferPanel(show)
    DB.showCoffer = show
    cofferPanel:SetShown(show)
end

local function SetKeyPrice(copper)
    DB.coffer.keyPrice = copper
    if keyBox then keyBox:SetText(copper and PlainMoney(copper) or "") end
    UpdateCofferPanel()
end

local function CreateCofferPanel()
    local W, ROW = 250, 16
    cofferPanel = CreateFrame("Frame", "PickpocketTrackerCofferPanel", UIParent)
    cofferPanel:SetSize(W, 262)
    cofferPanel:SetFrameStrata("MEDIUM")
    cofferPanel:SetClampedToScreen(true)
    cofferPanel:SetMovable(true)
    cofferPanel:EnableMouse(true)
    cofferPanel:RegisterForDrag("LeftButton")
    cofferPanel:SetScript("OnDragStart", cofferPanel.StartMoving)
    cofferPanel:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        self:SetUserPlaced(false)
        local point, _, rel, x, y = self:GetPoint()
        DB.cofferPos = { point, rel, x, y }
    end)

    local bg = cofferPanel:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints()
    bg:SetColorTexture(0, 0, 0, 0.75)

    local title = cofferPanel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", 10, -8)
    title:SetText("Relic Coffers")

    local close = CreateFrame("Button", nil, cofferPanel, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", 2, 2)
    close:SetScript("OnClick", function() SetCofferPanel(false) end)

    cofferVals = {}
    local y = -30
    local function Row(key, label)
        local l = cofferPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        l:SetPoint("TOPLEFT", 10, y)
        l:SetText(label)
        local v = cofferPanel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        v:SetPoint("TOPRIGHT", -10, y)
        v:SetJustifyH("RIGHT")
        cofferVals[key] = v
        y = y - ROW
    end
    Row("opened",   "Coffers opened")
    Row("coin",     "Avg coin")
    Row("vendor",   "Avg items (vendor)")
    Row("ah",       "Avg items (AH)")
    y = y - 4
    Row("beVendor", "Break-even key (vendor)")
    Row("beAH",     "Break-even key (AH)")
    y = y - 6

    local kl = cofferPanel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    kl:SetPoint("TOPLEFT", 10, y - 3)
    kl:SetText("Key price")
    keyBox = CreateFrame("EditBox", nil, cofferPanel, "InputBoxTemplate")
    keyBox:SetSize(90, 20)
    keyBox:SetPoint("TOPRIGHT", -12, y + 1)
    keyBox:SetAutoFocus(false)
    keyBox:SetText(DB.coffer.keyPrice and PlainMoney(DB.coffer.keyPrice) or "")
    keyBox:SetScript("OnEnterPressed", function(self)
        local txt = strtrim(self:GetText():lower())
        if txt == "" then SetKeyPrice(nil)
        else
            local v = ParseMoney(txt)
            if v then SetKeyPrice(v)
            else
                print("|cffffd100Pickpocket Tracker:|r couldn't read that price. Try 2g50s or 2.5")
                self:SetText(DB.coffer.keyPrice and PlainMoney(DB.coffer.keyPrice) or "")
            end
        end
        self:ClearFocus()
    end)
    keyBox:SetScript("OnEscapePressed", function(self)
        self:SetText(DB.coffer.keyPrice and PlainMoney(DB.coffer.keyPrice) or "")
        self:ClearFocus()
    end)
    y = y - 26

    Row("profitVendor", "Profit / coffer (vendor)")
    Row("profitAH",     "Profit / coffer (AH)")
    y = y - 4
    Row("top",          "Best item / coffer")

    cofferNote = cofferPanel:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    cofferNote:SetPoint("TOPLEFT", 10, y - 4)
    cofferNote:SetPoint("RIGHT", -10, 0)
    cofferNote:SetJustifyH("LEFT")

    local p = DB.cofferPos
    cofferPanel:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    cofferPanel:SetScript("OnShow", UpdateCofferPanel)
    cofferPanel:SetShown(DB.showCoffer)
    UpdateCofferPanel()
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
        CofferItem(link, qty)
    end
end

local function OnZoneChange()
    local isIn, iType = IsInInstance()
    inInstance = isIn and (iType == "party" or iType == "raid" or iType == "scenario")
    if not inInstance then needZoneCheck = false; return end
    local name, _, _, _, _, _, _, mapID = GetInstanceInfo()
    curMap, curName = mapID, name
    if DB.inst.map ~= mapID then NewInstance(mapID, name, nil) end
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
        elseif IsControlKeyDown() then
            SetCofferPanel(not DB.showCoffer)
        elseif IsShiftKeyDown() then
            ResetGold()
        else
            ResetMarks()
        end
    end)
    btn:SetScript("OnDragStart", function(self) self:SetScript("OnUpdate", DragUpdate) end)
    btn:SetScript("OnDragStop",  function(self) self:SetScript("OnUpdate", nil) end)
    btn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine("Pickpocket Tracker")
        GameTooltip:AddLine("Click: reset pickpocket marks", 1, 1, 1)
        GameTooltip:AddLine("Shift-click: reset gold session", 1, 1, 1)
        GameTooltip:AddLine("Right-click: show/hide gold banner", 1, 1, 1)
        GameTooltip:AddLine("Ctrl-click: show/hide Relic Coffer panel", 1, 1, 1)
        GameTooltip:AddLine("Drag: move button", 1, 1, 1)
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", GameTooltip_Hide)

    PositionButton(DB.angle)
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local f = CreateFrame("Frame")
for _, e in ipairs({
    "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "ZONE_CHANGED_NEW_AREA",
    "PLAYER_MONEY", "CHAT_MSG_LOOT", "LOOT_READY", "MERCHANT_SHOW", "MERCHANT_CLOSED",
    "NAME_PLATE_UNIT_ADDED", "NAME_PLATE_UNIT_REMOVED", "UI_ERROR_MESSAGE",
    "LOOT_CLOSED", "MAIL_SHOW", "MAIL_CLOSED",
}) do f:RegisterEvent(e) end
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
        end
        lastMoney = GetMoney()
        OnZoneChange()
        UpdateBanner()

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
        DB.coffer    = DB.coffer or { opened = 0, coin = 0, items = {} }
        DB.coffer.objects = DB.coffer.objects or {}
        DB.cofferPos = DB.cofferPos or { "CENTER", "CENTER", 300, 0 }
        DB.bannerPos = DB.bannerPos or { "TOP", "TOP", 0, -120 }
        DB.start     = nil   -- old field from v1.2-1.4
        if DB.showBanner == nil then DB.showBanner = true end
        CreateMinimapButton()
        CreateBanner()
        CreateCofferPanel()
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
    print("  /ppt coffer          - show/hide the Relic Coffer panel")
    print("  /ppt coffer <price>  - set the key price (e.g. 2g50s or 2.5) and open the panel")
    print("  /ppt coffer report   - print Relic Coffer stats to chat")
    print("  /ppt coffer reset    - clear Relic Coffer stats")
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
    elseif msg:match("^coffer") then
        local arg = strtrim(msg:sub(7))
        if arg == "" then
            SetCofferPanel(not DB.showCoffer)
        elseif arg == "reset" then
            DB.coffer = { opened = 0, coin = 0, items = {},
                          objects = DB.coffer.objects, keyPrice = DB.coffer.keyPrice }
            UpdateCofferPanel()
            print("|cffffd100Pickpocket Tracker:|r Relic Coffer stats cleared.")
        elseif arg == "report" then
            CofferReport()
        else
            local v = ParseMoney(arg)
            if v then
                SetKeyPrice(v)
                SetCofferPanel(true)
            else
                print("|cffffd100Pickpocket Tracker:|r couldn't read that price. Try /ppt coffer 2g50s or /ppt coffer 2.5")
            end
        end
    elseif msg == "debug" then
        DB.debug = not DB.debug
        print("|cffffd100Pickpocket Tracker:|r debug " .. (DB.debug and "on" or "off"))
    else Help() end
end

-- luacheck config for Pickpocket Tracker (WoW Forever, Lua 5.1)
-- Only global-variable checks are enabled: they catch misspelled names and
-- local functions used before they're defined, which break the addon in game.
-- Style warnings (unused variables, line length) never block a release.
std = "lua51"
max_line_length = false
only = { "1" }

-- Globals the addon creates
globals = {
    "PickpocketTrackerDB",
    "SLASH_PICKPOCKETTRACKER1", "SLASH_PICKPOCKETTRACKER2", "SlashCmdList",
    "StaticPopupDialogs",   -- the addon adds its "start a new run?" popup here
}

-- WoW API and UI globals the addon reads
read_globals = {
    -- Lua helpers WoW adds
    "date", "time", "strsplit", "strtrim", "wipe", "tinsert", "CopyTable",
    "hooksecurefunc", "issecretvalue", "BreakUpLargeNumbers",
    -- namespaces
    "C_Container", "C_Item", "C_NamePlate", "C_Spell", "Enum", "Item", "Settings",
    -- functions
    "CreateFrame", "GetContainerItemID", "GetCursorPosition", "GetInstanceInfo",
    "GetLootSlotInfo", "GetLootSlotLink", "GetLootSlotType", "GetLootSourceInfo",
    "GetNumLootItems", "GetSpellInfo", "HideUIPanel", "IsInInstance", "IsStealthed",
    "PanelTemplates_SetNumTabs", "PanelTemplates_SetTab", "PanelTemplates_TabResize",
    "PlaySound", "StaticPopup_Show", "UnitCanAttack", "UnitExists", "UnitIsDead", "UnitIsUnit", "UnitName",
    "UseContainerItem", "GameTooltip_Hide", "InCombatLockdown", "IsPlayerSpell",
    "UnitGUID", "UnitTokenFromGUID", "GetTime", "GetMoney", "IsControlKeyDown",
    "IsShiftKeyDown", "C_Timer",
    -- frames and tables
    "GameTooltip", "Minimap", "SettingsPanel", "UIParent", "UISpecialFrames", "SOUNDKIT", "_G",
    -- global strings
    "YES", "NO", "LOCKED", "MAX_TRADE_ITEMS",
    "ERR_ALREADY_PICKPOCKETED", "INSTANCE_RESET_SUCCESS", "LOOT_ITEM_SELF", "LOOT_ITEM_SELF_MULTIPLE",
    -- optional addons
    "Auctionator", "TSM_API",
}

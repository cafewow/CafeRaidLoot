local _, CRL = ...

local AceAddon = LibStub("AceAddon-3.0")
local AceDB = LibStub("AceDB-3.0")

-- Like CafeRaidPlanner, we deliberately avoid AceEvent-3.0 (shared frame =
-- taint risk) and own a single event frame instead.
local Core = AceAddon:NewAddon("CafeRaidLoot", "AceConsole-3.0")
CRL.Core = Core

local defaults = {
    global = {
        sessions = {},          -- [sessionId] = session table (see Session.lua)
        masterName = nil,        -- RL-elected session master (synced to the group)
        activeSessionId = nil,   -- the session the host is currently filling
        prefs = {
            autoAdd = true,      -- host auto-captures epic+ loot it picks up
            autoTrade = true,    -- drop assigned items into the trade window
            announce = true,     -- announce assignments to chat
            announceChannel = "RAID",  -- RAID_WARNING|RAID|PARTY|GUILD|OFFICER|SAY
            minQuality = CRL.QUALITY_EPIC,
            -- Test mode: capture loot in dungeons too, ignore host/trade-window
            -- gates, and lower the quality bar so common drops qualify. For
            -- exercising the flow in 5-mans — turn off for real raids.
            testMode = false,
            testMinQuality = 2,  -- 2 = Uncommon (green)
        },
        debug = false,
    },
    char = {
        showTraded = false,      -- host: show traded items too, vs only untraded
        hostMode = false,        -- act as loot host regardless of RL/ML status
        viewSessionId = nil,     -- host: pinned view session; nil = follow live
        window = {
            position = nil,      -- { point, relPoint, x, y }; nil → center
            size = nil,          -- { w, h }
        },
    },
}

local eventFrame

function Core:OnInitialize()
    self.db = AceDB:New("CafeRaidLootDB", defaults, true)
    CRL.db = self.db

    self:RegisterChatCommand("crl", "SlashHandler")
    self:RegisterChatCommand("caferaidloot", "SlashHandler")

    if CRL.Comms and CRL.Comms.Init then CRL.Comms:Init() end

    -- Alt+click an item in your bags to add it to the session (master only).
    -- HandleModifiedItemClick is the common entry point for modified item clicks
    -- across the default bags and most bag addons.
    if HandleModifiedItemClick then
        hooksecurefunc("HandleModifiedItemClick", function(link)
            if IsAltKeyDown() and link then CRL.Session:ManualAddByLink(link) end
        end)
    end

    eventFrame = CreateFrame("Frame", "CafeRaidLootEventFrame")
    eventFrame:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
    eventFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
    eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    eventFrame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
    eventFrame:RegisterEvent("CHAT_MSG_LOOT")
    eventFrame:RegisterEvent("BAG_UPDATE")
    eventFrame:RegisterEvent("GET_ITEM_INFO_RECEIVED")
    eventFrame:RegisterEvent("TRADE_SHOW")
    eventFrame:RegisterEvent("TRADE_CLOSED")
    eventFrame:SetScript("OnEvent", function(_, event, ...)
        local S = CRL.Session
        if not S then return end
        if event == "COMBAT_LOG_EVENT_UNFILTERED" then
            S:OnCombatLog()
        elseif event == "PLAYER_TARGET_CHANGED" then
            S:OnGUIDSeen(UnitGUID("target"))
        elseif event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
            S:OnZoneChanged()
        elseif event == "CHAT_MSG_LOOT" then
            S:OnChatMsgLoot(...)
        elseif event == "BAG_UPDATE" then
            S:OnBagUpdate()
        elseif event == "TRADE_SHOW" then
            S:OnTradeShow()
        elseif event == "TRADE_CLOSED" then
            S:OnTradeClosed()
        elseif event == "GET_ITEM_INFO_RECEIVED" then
            S:OnItemInfoReceived()
        end
    end)
end

function Core:OnEnable()
    -- UI is built lazily on first show.
end

function Core:Debug(...)
    if CRL.db and CRL.db.global.debug then
        print("|cff8888ffCRL debug|r", ...)
    end
end

function Core:SlashHandler(input)
    input = (input or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if input == "" or input == "show" or input == "toggle" or input == "bid" then
        -- The master gets both windows at once; everyone else just the bid window.
        if CRL.Session:IsMaster() then
            if CRL.ui.Window:IsShown() or CRL.ui.Bid:IsShown() then
                CRL.ui.Window:Hide(); CRL.ui.Bid:Hide()
            else
                CRL.ui.Window:Show(); CRL.ui.Bid:Show()
            end
        else
            CRL.ui.Bid:Toggle()
        end
    elseif input == "master" then
        CRL.ui.Window:Toggle()
    elseif input == "hide" or input == "close" then
        CRL.ui.Bid:Hide()
        CRL.ui.Window:Hide()
    elseif input == "open" then
        local ok, err = CRL.Comms:BroadcastOpen()
        if ok then self:Print("Opened loot window for the raid.")
        else self:Print("Can't open: " .. tostring(err)) end
    elseif input == "clear" then
        CRL.Session:ClearActive()
        if CRL.ui.Window then CRL.ui.Window:Refresh() end
        self:Print("Active session cleared.")
    elseif input == "history" then
        CRL.ui.Window:Show()
        CRL.ui.Window:ShowHistory()
    elseif input == "options" or input == "config" then
        CRL.ui.Options:Toggle()
    elseif input == "autoadd on" or input == "autoadd" then
        CRL.db.global.prefs.autoAdd = true
        self:Print("Auto-add epic+ loot: on.")
    elseif input == "autoadd off" then
        CRL.db.global.prefs.autoAdd = false
        self:Print("Auto-add epic+ loot: off.")
    elseif input == "autotrade on" or input == "autotrade" then
        CRL.db.global.prefs.autoTrade = true
        self:Print("Auto-trade assigned items: on.")
    elseif input == "autotrade off" then
        CRL.db.global.prefs.autoTrade = false
        self:Print("Auto-trade assigned items: off.")
    elseif input == "test on" or input == "test" then
        CRL.db.global.prefs.testMode = true
        if CRL.ui.Window then CRL.ui.Window:Refresh() end
        self:Print("Test mode: ON — capturing Uncommon+ loot in dungeons (and raids). Turn off for real raids.")
    elseif input == "test off" then
        CRL.db.global.prefs.testMode = false
        if CRL.ui.Window then CRL.ui.Window:Refresh() end
        self:Print("Test mode: OFF — back to epic+ raid loot only.")
    elseif input == "debug on" or input == "debug" then
        CRL.db.global.debug = true
        self:Print("Debug: on — tracked GUIDs will print their fields.")
    elseif input == "debug off" then
        CRL.db.global.debug = false
        self:Print("Debug: off.")
    else
        self:Print("Usage: /crl [show(bid) | master | open | clear | history | options | autoadd on|off | autotrade on|off | test on|off | debug on|off]")
    end
end

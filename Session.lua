local _, CRL = ...

local Session = {}
CRL.Session = Session

-- C_Container / C_Item shims (modern engine, BCC interface number).
local GetContainerNumSlots = (C_Container and C_Container.GetContainerNumSlots) or _G.GetContainerNumSlots
local GetContainerItemLink = (C_Container and C_Container.GetContainerItemLink) or _G.GetContainerItemLink
local PickupContainerItem = (C_Container and C_Container.PickupContainerItem) or _G.PickupContainerItem

-- Localized "you may trade this for the next %s" line, prefix only, plain-matched.
local TRADE_PREFIX = BIND_TRADE_TIME_REMAINING and BIND_TRADE_TIME_REMAINING:match("^(.-)%s*%%s")

-- equipLoc -> inventory slot id(s) the bidder's currently-equipped item lives in.
local EQUIP_SLOTS = {
    INVTYPE_HEAD = {1}, INVTYPE_NECK = {2}, INVTYPE_SHOULDER = {3},
    INVTYPE_BODY = {4}, INVTYPE_CHEST = {5}, INVTYPE_ROBE = {5},
    INVTYPE_WAIST = {6}, INVTYPE_LEGS = {7}, INVTYPE_FEET = {8},
    INVTYPE_WRIST = {9}, INVTYPE_HAND = {10},
    INVTYPE_FINGER = {11, 12}, INVTYPE_TRINKET = {13, 14},
    INVTYPE_CLOAK = {15},
    INVTYPE_WEAPON = {16, 17}, INVTYPE_2HWEAPON = {16},
    INVTYPE_WEAPONMAINHAND = {16}, INVTYPE_WEAPONOFFHAND = {17},
    INVTYPE_SHIELD = {17}, INVTYPE_HOLDABLE = {17},
    INVTYPE_RANGED = {18}, INVTYPE_RANGEDRIGHT = {18}, INVTYPE_THROWN = {18},
    INVTYPE_RELIC = {18}, INVTYPE_TABARD = {19},
}

-- Links the local player currently has equipped in the slot(s) the item uses.
-- Used by the bidding client so the host can see what each bidder would replace.
function CRL.EquippedFor(equipLoc)
    local slots = EQUIP_SLOTS[equipLoc]
    if not slots then return {} end
    local out = {}
    for _, slot in ipairs(slots) do
        local link = GetInventoryItemLink("player", slot)
        if link then out[#out + 1] = link end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- GUID parsing — Creature-0-<serverID>-<mapID>-<zoneUID>-<npcID>-<spawnUID>.
-- Field names in the WoW format are misleading: field 4 ("instanceID") is the
-- map id and stays constant across resets; field 5 ("zoneUID") increments each
-- time a fresh instance is spawned. See CafeRaidPlanner/Tracker.lua for the
-- empirical verification. We use mapID+zoneUID to draw session boundaries.
-- ---------------------------------------------------------------------------
local function parseCreatureGUID(guid)
    if not guid then return nil end
    local kind, _, serverID, mapID, zoneUID = strsplit("-", guid)
    if kind ~= "Creature" and kind ~= "Vehicle" then return nil end
    if not mapID or not zoneUID then return nil end
    return mapID, zoneUID, serverID
end

local processedGUIDs = {}   -- in-memory dedupe of UNIT_DIED within a run

local function runState()
    local s = CRL.db.global.runState
    if not s then
        s = { seenInstances = {}, fingerprint = nil, zoneName = nil }
        CRL.db.global.runState = s
    end
    if type(s.seenInstances) ~= "table" then s.seenInstances = {} end
    return s
end

-- ---------------------------------------------------------------------------
-- Session boundary detection.
-- A session spans multiple zones (SSC -> TK keeps the same session). It ends
-- only when a map we've already cleared in this run reappears with a *different*
-- zoneUID — i.e. the instance was reset and a fresh clear has begun.
-- ---------------------------------------------------------------------------
function Session:OnGUIDSeen(guid)
    local mapID, zoneUID, serverID = parseCreatureGUID(guid)
    if not mapID then return end

    local s = runState()
    local prevZone = s.seenInstances[mapID]

    CRL.Core:Debug(string.format("GUID map=%s zone=%s prevZone=%s fp=%s",
        tostring(mapID), tostring(zoneUID), tostring(prevZone), tostring(s.fingerprint)))

    local changed = false

    if prevZone and prevZone ~= zoneUID then
        -- Same map, new instance => reset => start a fresh run. The old hosted
        -- session (if any) stays archived in db.global.sessions as history.
        wipe(s.seenInstances)
        CRL.db.global.activeSessionId = nil
        changed = true
        if CRL.db.global.debug then
            print("|cff8888ffCRL:|r instance reset detected — new session will start on next loot.")
        end
    end

    s.seenInstances[mapID] = zoneUID
    local fingerprint = (serverID or "?") .. "-" .. zoneUID
    if s.fingerprint ~= fingerprint then s.fingerprint = fingerprint; changed = true end
    local zone = GetRealZoneText()
    if zone and zone ~= s.zoneName then s.zoneName = zone; changed = true end

    -- Only refresh on a real change — not on every mob we target/kill, which
    -- otherwise rebuilds the rows and makes the timers flicker.
    if changed then CRL.RefreshUI() end
end

function Session:OnCombatLog()
    local _, subevent, _, _, _, _, _, destGUID = CombatLogGetCurrentEventInfo()
    if subevent ~= "UNIT_DIED" and subevent ~= "PARTY_KILL" then return end
    if not destGUID or processedGUIDs[destGUID] then return end
    processedGUIDs[destGUID] = true
    self:OnGUIDSeen(destGUID)
end

function Session:OnZoneChanged()
    local s = runState()
    s.zoneName = GetRealZoneText() or s.zoneName
    CRL.RefreshUI()
end

-- ---------------------------------------------------------------------------
-- Hosted session lifecycle. The record materializes on the first added item,
-- so merely walking around a raid never makes a client a "host".
-- ---------------------------------------------------------------------------
-- Two distinct pointers:
--   activeSessionId (global) = the CAPTURE session — where auto-add lands. Driven
--                              by the instance/boundary logic; never changed by
--                              just looking at another session.
--   viewSessionId (char)     = the VIEW session — what the host window shows and
--                              what host actions target. nil = follow capture.
-- They're the same in the normal case (viewing the live raid); they diverge only
-- when the host pins a past session to finish trading it out.
function Session:ActiveSession()
    local id = CRL.db.global.activeSessionId
    if id then return CRL.db.global.sessions[id] end
    return nil
end

-- The session the host is currently looking at / acting on.
function Session:ViewSession()
    local vid = CRL.db.char.viewSessionId
    if vid and CRL.db.global.sessions[vid] then
        return CRL.db.global.sessions[vid], vid
    end
    return self:ActiveSession(), CRL.db.global.activeSessionId
end

-- True when the view is the live capture session (or following it).
function Session:IsViewingCapture()
    local vid = CRL.db.char.viewSessionId
    return (not vid) or (vid == CRL.db.global.activeSessionId)
end

-- Pin the view to a stored session, or follow live (nil / the capture id).
-- Pushes the newly-viewed session to clients so they mirror what we're showing
-- (this also re-broadcasts any items captured while parked on another session).
function Session:SetView(id)
    if id == CRL.db.global.activeSessionId then id = nil end
    CRL.db.char.viewSessionId = id
    -- Reconcile the newly-viewed session against our bags before presenting it,
    -- so already-gone items are flagged traded and not pushed to clients.
    self:SweepTradedItems()
    if CRL.Comms then CRL.Comms:BroadcastSession() end
    CRL.RefreshUI()
end

function Session:EnsureActiveSession()
    local existing = self:ActiveSession()
    if existing then return existing end
    local s = runState()
    local id = (s.fingerprint or "loot") .. "-" .. time()
    local session = {
        id = id,
        startedAt = time(),
        host = CRL.PlayerName(),
        fingerprint = s.fingerprint,
        zoneName = s.zoneName or GetRealZoneText(),
        note = "",
        items = {},
        nextUid = 1,
    }
    CRL.db.global.sessions[id] = session
    CRL.db.global.activeSessionId = id
    return session
end

-- Clears the VIEW session. If that's the live capture session, also drop the
-- capture pointer so the next loot starts a fresh one.
function Session:ClearActive()
    local session, sid = self:ViewSession()
    if session then session.items = {} end
    if sid and sid == CRL.db.global.activeSessionId then
        CRL.db.global.activeSessionId = nil
    end
    if CRL.Comms then CRL.Comms:BroadcastClear() end
end

function Session:ItemByUid(session, uid)
    if not session then return nil end
    for _, item in ipairs(session.items) do
        if item.uid == uid then return item end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Host eligibility + auto-add of freshly looted epic+ BoP items.
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- Session master (elected by the raid leader, synced to the group) + officers.
-- ---------------------------------------------------------------------------
function Session:MasterName()
    return CRL.db.global.masterName
end

local function sameName(a, b)
    return a and b and CRL.ShortName(a):lower() == CRL.ShortName(b):lower()
end

function Session:IsMaster()
    return sameName(CRL.db.global.masterName, CRL.PlayerName())
end

-- Only the raid/party leader may elect the master.
function Session:CanDesignateMaster()
    if IsInRaid() or IsInGroup() then return UnitIsGroupLeader("player") end
    return true  -- solo (testing)
end

-- Set the elected master (RL action): persist locally + tell the group.
function Session:SetMaster(name)
    CRL.db.global.masterName = name
    if CRL.Comms then CRL.Comms:BroadcastMaster(name) end
    CRL.RefreshUI()
    if CRL.ui.Bid then CRL.ui.Bid:Refresh() end
end

-- Officer = can edit officer notes (a guild rank permission). Used to let
-- officers open the master window read-only for Discord input.
function Session:AmIOfficer()
    if IsInGuild and not IsInGuild() then return false end
    if C_GuildInfo and C_GuildInfo.IsGuildOfficer then
        local ok = C_GuildInfo.IsGuildOfficer()
        if ok ~= nil then return ok end
    end
    return (CanEditOfficerNote and CanEditOfficerNote()) or false
end

function Session:IsHostEligible()
    -- Once a master is elected, only that person hosts.
    if CRL.db.global.masterName then return self:IsMaster() end
    if CRL.db.char.hostMode then return true end        -- explicitly designated host
    if CRL.db.global.prefs.testMode then return true end
    if GetLootMethod and GetLootMethod() == "master" then
        -- The master looter is the natural host.
        local _, mlPartyID, mlRaidID = GetLootMethod()
        if IsInRaid() then
            if mlRaidID and UnitIsUnit("raid" .. mlRaidID, "player") then return true end
        elseif mlPartyID == 0 then
            return true
        end
    end
    -- Otherwise allow raid leaders / assistants to host.
    if IsInRaid() then
        return UnitIsGroupLeader("player") or (UnitIsGroupAssistant and UnitIsGroupAssistant("player"))
    end
    return false
end

local scanTip
local function isTradeableBoP(bag, slot)
    if not TRADE_PREFIX then return false end
    if not scanTip then
        scanTip = CreateFrame("GameTooltip", "CafeRaidLootScanTip", nil, "GameTooltipTemplate")
    end
    scanTip:SetOwner(UIParent, "ANCHOR_NONE")
    if C_Container and C_Container.GetContainerItemInfo and scanTip.SetBagItem then
        scanTip:SetBagItem(bag, slot)
    elseif scanTip.SetBagItem then
        scanTip:SetBagItem(bag, slot)
    else
        return false
    end
    for i = 1, scanTip:NumLines() do
        local fs = _G["CafeRaidLootScanTipTextLeft" .. i]
        local text = fs and fs:GetText()
        if text and text:find(TRADE_PREFIX, 1, true) then
            scanTip:Hide()
            return true
        end
    end
    scanTip:Hide()
    return false
end

local function itemGUIDFor(bag, slot)
    if C_Item and C_Item.GetItemGUID and ItemLocation and ItemLocation.CreateFromBagAndSlot then
        local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
        if loc and C_Item.DoesItemExist(loc) then
            return C_Item.GetItemGUID(loc)
        end
    end
    return nil
end

local function sessionHasItem(session, guid, link)
    for _, item in ipairs(session.items) do
        if guid and item.guid == guid then return true end
        if not guid and link and item.link == link and item.status == "BIDDING" then return true end
    end
    return false
end

-- We only auto-add items the player *just looted*, never whatever already sits
-- in their bags. CHAT_MSG_LOOT for self gives us the trigger; we stash the
-- looted link and resolve it to a bag slot on the next BAG_UPDATE (so we can
-- read its GUID / trade-window state). Pending entries expire after 2 minutes.
local SELF_LOOT_PREFIX = LOOT_ITEM_SELF and LOOT_ITEM_SELF:match("^(.-)%%s")
local pendingLoot = {}        -- { { link=, at= }, ... }

local function addResolvedItem(session, bag, slot, link)
    local name, _, quality, ilvl, _, _, _, _, equipLoc, texture, _, classID, subclassID = GetItemInfo(link)
    if not name then return false end  -- not cached yet; retry next pass

    local item = {
        uid = session.nextUid,
        guid = itemGUIDFor(bag, slot),
        id = (GetItemInfoInstant and select(1, GetItemInfoInstant(link))) or nil,
        link = link,
        name = name,
        quality = quality,
        ilvl = ilvl,
        equipLoc = equipLoc,
        texture = texture,
        classID = classID,
        subclassID = subclassID,
        lootedAt = time(),
        status = "BIDDING",
        winner = nil,
        bids = {},   -- [player] = { resp, equipped, note }
    }
    session.nextUid = session.nextUid + 1
    session.items[#session.items + 1] = item

    -- Only push to clients when the host is presenting the live session; if
    -- they've pinned a past session, capture is silent until they follow again.
    if CRL.Comms and CRL.Session:IsViewingCapture() then CRL.Comms:BroadcastAddItem(item) end
    CRL.RefreshUI()
    return true
end

local scanPending = false
local function processPendingLoot()
    scanPending = false
    local Session = CRL.Session
    local prefs = CRL.db.global.prefs
    if not prefs.autoAdd or #pendingLoot == 0 then return end
    if not Session:IsHostEligible() then return end
    local _, instType = IsInInstance()
    if prefs.testMode then
        if instType ~= "party" and instType ~= "raid" then return end  -- dungeons + raids
    elseif instType ~= "raid" then
        return
    end

    local session = Session:EnsureActiveSession()
    local minQ = prefs.testMode and prefs.testMinQuality or prefs.minQuality
    local now = time()
    local used, still = {}, {}

    for _, p in ipairs(pendingLoot) do
        if now - p.at > 120 then
            -- expired; drop
        else
            local resolved = false
            for bag = 0, 4 do
                local n = GetContainerNumSlots and GetContainerNumSlots(bag) or 0
                for slot = 1, n do
                    local key = bag .. "-" .. slot
                    if not used[key] and GetContainerItemLink(bag, slot) == p.link then
                        local _, _, quality = GetItemInfo(p.link)
                        local okQuality = (quality or 0) >= minQ
                        -- Real raid loot is gated on the live BoP trade window;
                        -- test mode skips it (old content has no trade window).
                        local okTrade = prefs.testMode or isTradeableBoP(bag, slot)
                        if okQuality and okTrade then
                            local guid = itemGUIDFor(bag, slot)
                            if sessionHasItem(session, guid, p.link)
                               or addResolvedItem(session, bag, slot, p.link) then
                                used[key] = true
                                resolved = true
                            end
                        else
                            -- matched a slot but failed a gate → don't add, don't retry
                            used[key] = true
                            resolved = true
                        end
                        break
                    end
                end
                if resolved then break end
            end
            if not resolved then still[#still + 1] = p end
        end
    end
    pendingLoot = still
end

local function scheduleScan()
    if scanPending then return end
    scanPending = true
    C_Timer.After(0.4, processPendingLoot)   -- debounce the BAG_UPDATE / loot storm
end

-- CHAT_MSG_LOOT: queue items the *local player* received for resolution.
function Session:OnChatMsgLoot(msg)
    if not msg or not SELF_LOOT_PREFIX then return end
    if msg:find(SELF_LOOT_PREFIX, 1, true) ~= 1 then return end  -- only "you receive" lines
    local link = msg:match("|c%x+|Hitem:.-|h.-|h|r")
    if not link then return end
    pendingLoot[#pendingLoot + 1] = { link = link, at = time() }
    scheduleScan()
end

function Session:OnBagUpdate()
    if #pendingLoot > 0 then scheduleScan() end
end

-- An item we were waiting on may now be cached; retry resolving pending loot.
-- (We render rows from stored fields, so no UI refresh is needed here.)
function Session:OnItemInfoReceived()
    if #pendingLoot > 0 then scheduleScan() end
end

-- Master manually adds an item they alt-clicked in their bags. Bypasses the
-- epic+/trade-window gates (an explicit add), but must be in the bags.
-- Alt-click only gives us the item *link*, not which slot — so for duplicates
-- (e.g. several tier tokens) we add the first physical copy (by GUID) that
-- isn't in the session yet, so repeated alt-clicks add each one in turn.
function Session:ManualAddByLink(link)
    if not link or not self:IsHostEligible() then return end
    if not link:find("|Hitem:") then return end
    local session = self:ViewSession() or self:EnsureActiveSession()
    local found = false
    for bag = 0, 4 do
        local n = GetContainerNumSlots and GetContainerNumSlots(bag) or 0
        for slot = 1, n do
            if GetContainerItemLink(bag, slot) == link then
                found = true
                local guid = itemGUIDFor(bag, slot)
                if not sessionHasItem(session, guid, link)
                   and addResolvedItem(session, bag, slot, link) then
                    print("|cff38c24fCafeRaidLoot:|r added " .. link .. " to the session.")
                    return
                end
            end
        end
    end
    if found then
        print("|cff38c24fCafeRaidLoot:|r every copy of that item is already in the session.")
    end
    -- Not in bags at all → the alt-click was on something else; ignore silently.
end

-- ---------------------------------------------------------------------------
-- Mutations (host side) + bid recording.
-- ---------------------------------------------------------------------------
function Session:RemoveItem(uid)
    local session = self:ViewSession()
    if not session then return end
    for i, item in ipairs(session.items) do
        if item.uid == uid then
            table.remove(session.items, i)
            if CRL.Comms then CRL.Comms:BroadcastDeleteItem(uid) end
            CRL.RefreshUI()
            return
        end
    end
end

function Session:AssignItem(uid, winner)
    local session = self:ViewSession()
    local item = self:ItemByUid(session, uid)
    if not item then return end
    if item.status == "ASSIGNED" and item.winner == winner then
        -- Clicking the current winner again clears the assignment.
        item.status = "BIDDING"
        item.winner = nil
    else
        item.status = "ASSIGNED"
        item.winner = winner
        self:AnnounceAssignment(item)
    end
    if CRL.Comms then CRL.Comms:BroadcastAssign(uid, item.winner) end
    CRL.RefreshUI()
end

-- Announce an assignment to the configured chat channel.
function Session:AnnounceAssignment(item)
    local prefs = CRL.db.global.prefs
    if not prefs.announce or not item or not item.winner then return end
    local channel = prefs.announceChannel or "RAID"
    -- RAID_WARNING requires lead/assist; fall back to RAID otherwise.
    if channel == "RAID_WARNING" and IsInRaid()
       and not (UnitIsGroupLeader("player") or (UnitIsGroupAssistant and UnitIsGroupAssistant("player"))) then
        channel = "RAID"
    end
    -- RAID/PARTY need a group; downgrade to SAY if solo (e.g. testing).
    if (channel == "RAID" or channel == "RAID_WARNING") and not IsInRaid() then
        channel = IsInGroup() and "PARTY" or "SAY"
    elseif channel == "PARTY" and not IsInGroup() then
        channel = "SAY"
    end
    local bid = item.bids[item.winner]
    local respStr = (bid and bid.resp) and (" (" .. (CRL.RESP_LABEL[bid.resp] or bid.resp) .. ")") or ""
    local msg = (item.link or item.name or "Item") .. " -> " .. CRL.ShortName(item.winner) .. respStr
    pcall(SendChatMessage, msg, channel)
end

-- Host applies an incoming bid from a client (or the local player). A bid is a
-- response, the bidder's currently-equipped item(s), and an optional note the
-- client wrote for the master looter. Any field may update independently.
function Session:RecordBid(player, uid, resp, equipped, note)
    local session = self:ViewSession()
    local item = self:ItemByUid(session, uid)
    if not item then return end
    if not resp and (not note or note == "") then
        -- Fully deselected with nothing to say → no longer a bidder.
        item.bids[player] = nil
    else
        item.bids[player] = { resp = resp, equipped = equipped or {}, note = note or "" }
    end
    CRL.RefreshUI()
    -- Push updated bids to officers viewing the master window (throttled).
    if CRL.Comms then CRL.Comms:ScheduleSessionBroadcast() end
end

-- ---------------------------------------------------------------------------
-- Trade-window helpers.
-- ---------------------------------------------------------------------------
function Session:RemainingFor(item)
    if not item or not item.lootedAt then return nil end
    return CRL.TRADE_WINDOW - (time() - item.lootedAt)
end

-- Smallest remaining trade time across still-biddable items (the one about to
-- expire), or nil if nothing is pending.
function Session:LowestTradeRemaining()
    local session = self:ViewSession()
    if not session then return nil end
    local lowest
    for _, item in ipairs(session.items) do
        if item.status == "BIDDING" then
            local r = self:RemainingFor(item)
            if r and (not lowest or r < lowest) then lowest = r end
        end
    end
    return lowest
end

-- ---------------------------------------------------------------------------
-- Auto-trade: when the host opens a trade with someone they've assigned loot
-- to, drop those items straight into the trade window (max 6 trade slots).
-- ---------------------------------------------------------------------------
local TRADE_ITEM_SLOTS = 6  -- the 7th slot is the non-tradeable/enchant slot
local tradePartner          -- short, lowercased name of the current trade target

local function findItemInBags(item)
    for bag = 0, 4 do
        local n = GetContainerNumSlots and GetContainerNumSlots(bag) or 0
        for slot = 1, n do
            local link = GetContainerItemLink(bag, slot)
            if link then
                if item.guid then
                    if itemGUIDFor(bag, slot) == item.guid then return bag, slot end
                elseif link == item.link then
                    return bag, slot
                end
            end
        end
    end
end

function Session:OnTradeShow()
    -- Capture the partner for completion tracking (independent of auto-trade).
    local partner = UnitName("NPC")
    if (not partner or partner == "") and TradeFrameRecipientNameText then
        partner = TradeFrameRecipientNameText:GetText()
    end
    tradePartner = (partner and partner ~= "") and CRL.ShortName(partner):lower() or nil

    -- Auto-fill assigned items into the trade window if enabled. Uses the viewed
    -- session, so you can park on a past session and trade out its leftovers.
    if not CRL.db.global.prefs.autoTrade then return end
    if not PickupContainerItem or not ClickTradeButton then return end
    local session = self:ViewSession()
    if not session or not tradePartner then return end

    local tradeSlot = 1
    for _, item in ipairs(session.items) do
        if tradeSlot > TRADE_ITEM_SLOTS then break end
        if not item.traded and item.status == "ASSIGNED" and item.winner
           and CRL.ShortName(item.winner):lower() == tradePartner then
            local bag, slot = findItemInBags(item)
            if bag then
                ClearCursor()
                PickupContainerItem(bag, slot)
                ClickTradeButton(tradeSlot)
                ClearCursor()
                tradeSlot = tradeSlot + 1
            end
        end
    end
end

-- After any trade closes, flag assigned items that have left our bags as traded
-- (kept in storage, hidden from the window unless "show traded" is on). "Gone
-- from bags" is the reliable success signal — a cancelled trade leaves
-- everything in place, so nothing gets flagged.
function Session:OnTradeClosed()
    tradePartner = nil
    C_Timer.After(0.5, function() CRL.Session:SweepTradedItems() end)
end

function Session:SweepTradedItems()
    local session = self:ViewSession()
    if not session then return end
    -- Only valid against the bags of the player who looted the session — these
    -- sessions are account-wide, so don't sweep someone else's items vs our bags.
    if session.host and session.host ~= CRL.PlayerName() then return end
    local swept = {}
    for _, item in ipairs(session.items) do
        -- Any item no longer in our bags is gone (traded/handled), assigned or
        -- not — flag it. The record is kept; it's just hidden from the window.
        if not item.traded and not findItemInBags(item) then
            item.traded = true
            swept[#swept + 1] = item.uid
        end
    end
    if #swept > 0 then
        if CRL.Comms then CRL.Comms:BroadcastTraded(swept) end  -- one batched message
        CRL.RefreshUI()
    end
end

-- Sessions sorted newest-first, for the picker.
function Session:AllSessionsByRecency()
    local list = {}
    for id, s in pairs(CRL.db.global.sessions) do
        list[#list + 1] = { id = id, session = s }
    end
    table.sort(list, function(a, b)
        return (a.session.startedAt or 0) > (b.session.startedAt or 0)
    end)
    return list
end

local _, CRL = ...

local Comms = {}
CRL.Comms = Comms

local AceComm = LibStub("AceComm-3.0")
local AceSerializer = LibStub("AceSerializer-3.0")

local PREFIX = "CRLoot"

-- Message types.
local T_OPEN     = "OPEN"      -- host -> raid: open the window, loot is ready
local T_ADD      = "ADD"       -- host -> raid: a new item
local T_DEL      = "DEL"       -- host -> raid: remove an item
local T_CLEAR    = "CLEAR"     -- host -> raid: clear the session
local T_ASSIGN   = "ASSIGN"    -- host -> raid: item assigned to winner
local T_SYNCREQ  = "SYNCREQ"   -- client -> host: send me the current items
local T_SYNCRESP = "SYNCRESP"  -- host -> client: full item list
local T_BID      = "BID"       -- client -> host: my response + equipped
local T_TRADED   = "TRADED"    -- host -> raid: item traded out, hide it
local T_MASTER   = "MASTER"    -- RL -> raid: elected session master name

-- Client-side mirror of the host's session. Same shape the UI renders for a
-- hosted session, plus `myResp` per uid for the local player's own pick.
-- Not persisted: the host owns the truth and re-syncs on open.
Comms.clientSession = nil

local function currentChannel()
    if IsInRaid() then return "RAID" end
    if IsInGroup() then return "PARTY" end
    return nil
end

local function isSelf(sender)
    return CRL.ShortName(sender):lower() == CRL.ShortName(CRL.PlayerName()):lower()
end

local function send(t, payload, channel, target)
    payload = payload or {}
    payload.t = t
    local msg = AceSerializer:Serialize(payload)
    AceComm:SendCommMessage(PREFIX, msg, channel, target)
end

-- A network copy of an item. Includes bids so officers can view the master
-- window; raiders' bid window simply ignores other players' bids.
local function slimItem(item)
    return {
        uid = item.uid, link = item.link, name = item.name,
        texture = item.texture, ilvl = item.ilvl, equipLoc = item.equipLoc,
        status = item.status, winner = item.winner, lootedAt = item.lootedAt,
        bids = item.bids,
    }
end

-- ---------------------------------------------------------------------------
-- Host -> raid broadcasts
-- ---------------------------------------------------------------------------
-- Full snapshot of the viewed session for clients (traded items omitted).
local function viewSessionPayload()
    local session = CRL.Session:ViewSession()
    if not session then return nil end
    local items = {}
    for _, item in ipairs(session.items) do
        if not item.traded then items[#items + 1] = slimItem(item) end
    end
    return { items = items, zoneName = session.zoneName, note = session.note }
end

-- Push the viewed session's full state to the whole group. Called when the host
-- opens the window for everyone and whenever they switch which session they view
-- — so clients always mirror exactly what the master is looking at.
function Comms:BroadcastSession()
    local channel = currentChannel()
    if not channel then return end
    local payload = viewSessionPayload()
    if payload then send(T_SYNCRESP, payload, channel) end
end

function Comms:BroadcastOpen()
    local channel = currentChannel()
    if not channel then return false, "not in a group" end
    -- Present whatever the host is currently viewing (live session by default).
    local session = CRL.Session:ViewSession() or CRL.Session:EnsureActiveSession()
    send(T_OPEN, { zoneName = session.zoneName, note = session.note }, channel)
    self:BroadcastSession()
    if CRL.ui.Bid then CRL.ui.Bid:Show() end  -- open the master's own bid window too
    return true
end

function Comms:BroadcastAddItem(item)
    local channel = currentChannel()
    if not channel then return end
    send(T_ADD, { item = slimItem(item) }, channel)
end

function Comms:BroadcastDeleteItem(uid)
    local channel = currentChannel()
    if not channel then return end
    send(T_DEL, { uid = uid }, channel)
end

function Comms:BroadcastClear()
    local channel = currentChannel()
    if not channel then return end
    send(T_CLEAR, {}, channel)
end

function Comms:BroadcastAssign(uid, winner)
    local channel = currentChannel()
    if not channel then return end
    send(T_ASSIGN, { uid = uid, winner = winner }, channel)
end

-- uids: a list of item uids that were flagged traded (sent as one message).
function Comms:BroadcastTraded(uids)
    local channel = currentChannel()
    if not channel or not uids or #uids == 0 then return end
    send(T_TRADED, { uids = uids }, channel)
end

-- RL announces the elected session master to the whole group.
function Comms:BroadcastMaster(name)
    local channel = currentChannel()
    if not channel then return end
    send(T_MASTER, { name = name }, channel)
end

-- Coalesce frequent session re-broadcasts (e.g. a flurry of bids) into at most
-- one full sync every ~1.5s, so officers' master windows stay current cheaply.
local sessionBroadcastPending = false
function Comms:ScheduleSessionBroadcast()
    if sessionBroadcastPending then return end
    sessionBroadcastPending = true
    C_Timer.After(1.5, function()
        sessionBroadcastPending = false
        Comms:BroadcastSession()
    end)
end

-- ---------------------------------------------------------------------------
-- Client actions (also used by the master bidding on their own session).
-- ---------------------------------------------------------------------------

-- The master's own bid lives directly in their session's item.bids[self]; a
-- client's lives in clientSession.myResp/myNote. These getters hide that.
function Comms:MyResp(uid)
    if CRL.Session:IsMaster() then
        local item = CRL.Session:ItemByUid(CRL.Session:ViewSession(), uid)
        local b = item and item.bids[CRL.PlayerName()]
        return b and b.resp
    end
    local cs = self.clientSession
    return cs and cs.myResp and cs.myResp[uid]
end

function Comms:MyNote(uid)
    if CRL.Session:IsMaster() then
        local item = CRL.Session:ItemByUid(CRL.Session:ViewSession(), uid)
        local b = item and item.bids[CRL.PlayerName()]
        return (b and b.note) or ""
    end
    local cs = self.clientSession
    return (cs and cs.myNote and cs.myNote[uid]) or ""
end

-- Master records their own bid locally (keeping the existing note/resp for the
-- field we're not changing).
local function masterSelfBid(uid, resp, note)
    local item = CRL.Session:ItemByUid(CRL.Session:ViewSession(), uid)
    if not item then return end
    local me = CRL.PlayerName()
    local b = item.bids[me]
    if resp == "__keep__" then resp = b and b.resp end
    if note == "__keep__" then note = b and b.note end
    CRL.Session:RecordBid(me, uid, resp, CRL.EquippedFor(item.equipLoc), note)
    if CRL.ui.Bid then CRL.ui.Bid:Refresh() end
end

-- Record the local player's response choice, then push the bid immediately
-- (a discrete click, not spammy).
function Comms:SubmitBid(uid, resp)
    if CRL.Session:IsMaster() then return masterSelfBid(uid, resp, "__keep__") end
    local cs = self.clientSession
    if cs then cs.myResp = cs.myResp or {}; cs.myResp[uid] = resp end
    self:SendBid(uid)
end

-- Live note typing. Store the text right away (so the field reflects it) but
-- coalesce the actual send: at most one whisper per NOTE_THROTTLE, and only if
-- the player has an active non-Pass selection — the ML doesn't need notes from
-- people who aren't bidding.
local NOTE_THROTTLE = 1.5
local notePending = {}
local noteTimerRunning = false

function Comms:QueueNote(uid, text)
    -- Master commits notes on focus-loss/enter (SubmitNote); no throttle needed.
    if CRL.Session:IsMaster() then return end
    local cs = self.clientSession
    if cs then cs.myNote = cs.myNote or {}; cs.myNote[uid] = text or "" end
    notePending[uid] = true
    if not noteTimerRunning then
        noteTimerRunning = true
        C_Timer.After(NOTE_THROTTLE, function()
            noteTimerRunning = false
            local pending = notePending
            notePending = {}
            for u in pairs(pending) do Comms:FlushNote(u) end
        end)
    end
end

-- Immediate note send (Enter / focus lost). Still gated on interest.
function Comms:SubmitNote(uid, text)
    if CRL.Session:IsMaster() then return masterSelfBid(uid, "__keep__", text or "") end
    local cs = self.clientSession
    if cs then cs.myNote = cs.myNote or {}; cs.myNote[uid] = text or "" end
    notePending[uid] = nil
    self:FlushNote(uid)
end

function Comms:FlushNote(uid)
    local cs = self.clientSession
    if not cs then return end
    local resp = cs.myResp and cs.myResp[uid]
    if not resp or resp == "PASS" then return end
    self:SendBid(uid)
end

-- Whisper the local player's current response + note + equipped for an item to
-- the host. Only meaningful from the client view (the host sees bidder lines,
-- not response/note inputs), so a no-op when we have no host session. The note
-- only rides along for a real (non-Pass) selection.
function Comms:SendBid(uid)
    local cs = self.clientSession
    if not cs or not cs.host then return end
    local equipLoc
    for _, item in ipairs(cs.items) do
        if item.uid == uid then equipLoc = item.equipLoc break end
    end
    local resp = cs.myResp and cs.myResp[uid]
    local note = (resp and resp ~= "PASS" and cs.myNote and cs.myNote[uid]) or ""
    send(T_BID, { uid = uid, resp = resp, equipped = CRL.EquippedFor(equipLoc), note = note },
        "WHISPER", cs.host)
    if CRL.ui.Bid then CRL.ui.Bid:Refresh() end
end

function Comms:RequestSync()
    local cs = self.clientSession
    if cs and cs.host then
        send(T_SYNCREQ, {}, "WHISPER", cs.host)
    end
end

-- ---------------------------------------------------------------------------
-- Receive
-- ---------------------------------------------------------------------------
local function ensureClientSession(host)
    local cs = Comms.clientSession
    if not cs or cs.host ~= host then
        cs = { host = host, items = {}, myResp = {}, note = "", zoneName = nil }
        Comms.clientSession = cs
    end
    return cs
end

local function clientItemByUid(cs, uid)
    for _, item in ipairs(cs.items) do
        if item.uid == uid then return item end
    end
    return nil
end

local function refreshUI()
    if CRL.ui.Window then CRL.ui.Window:Refresh() end
    if CRL.ui.Bid then CRL.ui.Bid:Refresh() end
end

local handlers = {}

handlers[T_OPEN] = function(p, sender)
    local cs = ensureClientSession(sender)
    cs.zoneName = p.zoneName
    cs.note = p.note or ""
    if CRL.ui.Bid then CRL.ui.Bid:Show() end  -- "loot ready" → open raiders' bid window
    refreshUI()
    Comms:RequestSync()
end

handlers[T_ADD] = function(p, sender)
    local cs = ensureClientSession(sender)
    if p.item then
        local existing = clientItemByUid(cs, p.item.uid)
        if existing then
            for k, v in pairs(p.item) do existing[k] = v end
        else
            cs.items[#cs.items + 1] = p.item
        end
    end
    refreshUI()
end

handlers[T_DEL] = function(p, sender)
    local cs = Comms.clientSession
    if not cs then return end
    for i, item in ipairs(cs.items) do
        if item.uid == p.uid then table.remove(cs.items, i) break end
    end
    refreshUI()
end

handlers[T_CLEAR] = function(p, sender)
    if Comms.clientSession then Comms.clientSession.items = {} end
    refreshUI()
end

handlers[T_ASSIGN] = function(p, sender)
    local cs = Comms.clientSession
    if not cs then return end
    local item = clientItemByUid(cs, p.uid)
    if item then
        -- A nil winner means the host unassigned (toggled off).
        item.status = p.winner and "ASSIGNED" or "BIDDING"
        item.winner = p.winner
    end
    refreshUI()
end

handlers[T_TRADED] = function(p, sender)
    local cs = Comms.clientSession
    if not cs then return end
    for _, uid in ipairs(p.uids or {}) do
        local item = clientItemByUid(cs, uid)
        if item then item.traded = true end
    end
    refreshUI()
end

-- Anyone learns who the elected master is. (Trusting the RL; we don't hard-gate
-- on sender being leader so a late re-broadcast still propagates.)
handlers[T_MASTER] = function(p, sender)
    CRL.db.global.masterName = p.name
    if CRL.ui.Window then CRL.ui.Window:Refresh() end
    if CRL.ui.Bid then CRL.ui.Bid:Refresh() end
end

-- Host receives a client's bid.
handlers[T_BID] = function(p, sender)
    CRL.Session:RecordBid(sender, p.uid, p.resp, p.equipped, p.note)
end

-- Host receives a sync request; reply with the full current item list.
handlers[T_SYNCREQ] = function(p, sender)
    local payload = viewSessionPayload()
    if payload then send(T_SYNCRESP, payload, "WHISPER", sender) end
end

handlers[T_SYNCRESP] = function(p, sender)
    local cs = ensureClientSession(sender)
    cs.items = p.items or {}
    cs.zoneName = p.zoneName
    cs.note = p.note or ""
    refreshUI()
end

function Comms:Init()
    AceComm:RegisterComm(PREFIX, function(prefix, message, distribution, sender)
        if isSelf(sender) then return end
        local ok, payload = AceSerializer:Deserialize(message)
        if not ok or type(payload) ~= "table" then return end
        local h = handlers[payload.t]
        if h then h(payload, sender) end
    end)
end

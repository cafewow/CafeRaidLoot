local _, CRL = ...

local Window = {}
CRL.ui.Window = Window

local FRAME_W, FRAME_H = 560, 520
local MIN_W, MIN_H = 320, 260
local MAX_W, MAX_H = 900, 1000
local PAD = 12
local ICON = 30
local ROW_GAP = 6

local frame                 -- main frame, built lazily
local rowPool = {}          -- reusable item-row frames
local liveRows = {}         -- { {row=, item=, isHost=} } for timer ticking
local expandedItems = {}    -- [uid] = true → show that item's bidder table

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------
local function fmtTime(sec)
    if not sec then return "" end
    if sec <= 0 then return "|cffff4040expired|r" end
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = math.floor(sec % 60)
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%d:%02d", m, s)
end

-- One trade timer for the whole session: the earliest-looted item still around
-- expires first, so its remaining window is the min across non-traded items.
local function sessionTradeRemaining(session)
    if not session then return nil end
    local lowest
    for _, item in ipairs(session.items) do
        if not item.traded and item.lootedAt then
            local r = CRL.TRADE_WINDOW - (time() - item.lootedAt)
            if not lowest or r < lowest then lowest = r end
        end
    end
    return lowest
end

-- The master window shows the master's session. The master sees their own live
-- session; officers see the synced mirror (read-only) for Discord input.
function Window:Session()
    if CRL.Session:IsMaster() then return CRL.Session:ViewSession() end
    if CRL.Session:AmIOfficer() then return CRL.Comms.clientSession end
    return nil
end

function Window:CanEdit()
    return CRL.Session:IsMaster()
end

function Window:CanView()
    return CRL.Session:IsMaster() or CRL.Session:AmIOfficer()
end

local function itemTooltip(self)
    if not self.link then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(self.link)
    GameTooltip:Show()
end
local function hideTooltip() GameTooltip:Hide() end

-- Hover over an embedded item link (e.g. a bidder's equipped gear) → its tooltip.
local function hyperlinkEnter(self, link)
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:SetHyperlink(link)
    GameTooltip:Show()
end

-- Word-wrap a string into lines of at most maxChars. Breaks on spaces, and
-- hard-breaks any single word longer than maxChars (e.g. a note with no
-- spaces). The GameTooltip AddLine wrap flag is unreliable here, so we wrap
-- explicitly.
local function wrapText(text, maxChars)
    local lines, line = {}, ""
    local function emit() if line ~= "" then lines[#lines + 1] = line; line = "" end end
    for word in tostring(text):gmatch("%S+") do
        while #word > maxChars do
            emit()
            lines[#lines + 1] = word:sub(1, maxChars)
            word = word:sub(maxChars + 1)
        end
        if line == "" then
            line = word
        elseif #line + 1 + #word <= maxChars then
            line = line .. " " .. word
        else
            emit()
            line = word
        end
    end
    emit()
    return lines
end

-- ---------------------------------------------------------------------------
-- Row pooling
-- ---------------------------------------------------------------------------
local function acquireRow(index)
    local row = rowPool[index]
    if row then return row end

    row = CreateFrame("Frame", nil, frame.content)
    row:SetPoint("LEFT", frame.content, "LEFT", 0, 0)
    row:SetPoint("RIGHT", frame.content, "RIGHT", 0, 0)

    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(ICON, ICON)
    row.icon:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
    row.iconBtn = CreateFrame("Button", nil, row)
    row.iconBtn:SetAllPoints(row.icon)
    row.iconBtn:SetScript("OnEnter", itemTooltip)
    row.iconBtn:SetScript("OnLeave", hideTooltip)

    row.title = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    row.title:SetPoint("TOPLEFT", row.icon, "TOPRIGHT", 6, -2)
    row.title:SetJustifyH("LEFT")
    row.titleBtn = CreateFrame("Button", nil, row)
    row.titleBtn:SetScript("OnEnter", itemTooltip)
    row.titleBtn:SetScript("OnLeave", hideTooltip)

    row.timer = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.timer:SetPoint("TOPLEFT", row.title, "BOTTOMLEFT", 0, -2)
    row.timer:SetJustifyH("LEFT")

    row.status = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.status:SetPoint("LEFT", row.timer, "RIGHT", 8, 0)
    row.status:SetJustifyH("LEFT")

    row.remove = CreateFrame("Button", nil, row, "UIPanelCloseButton")
    row.remove:SetSize(20, 20)
    row.remove:SetPoint("TOPRIGHT", row, "TOPRIGHT", 0, 2)

    row.respButtons = {}    -- client: BIS/Upgrade/OS/Pass
    row.bidLines = {}       -- host: clickable bidder rows

    -- Client: free-text note sent to the master looter with the bid.
    row.cnote = CreateFrame("EditBox", nil, row, "InputBoxTemplate")
    row.cnote:SetAutoFocus(false)
    row.cnote:SetHeight(18)
    row.cnote:SetFontObject("GameFontHighlightSmall")
    -- Live typing: throttled send (only when userInput, so programmatic
    -- SetText during Refresh doesn't trigger a whisper).
    row.cnote:SetScript("OnTextChanged", function(self, userInput)
        if userInput and self.uid then CRL.Comms:QueueNote(self.uid, self:GetText()) end
    end)
    row.cnote:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    row.cnote:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    -- Commit the final value when the user leaves the field.
    row.cnote:SetScript("OnEditFocusLost", function(self)
        if self.uid then CRL.Comms:SubmitNote(self.uid, self:GetText()) end
    end)
    row.cnoteLabel = row:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    row.cnoteLabel:SetText("note:")

    -- Client: response dropdown (replaces the row of BIS/Upgrade/OS/Pass buttons).
    row.dropBtn = CreateFrame("Button", nil, row)
    row.dropBtn:SetHeight(20)
    row.dropBtn.bg = row.dropBtn:CreateTexture(nil, "BACKGROUND")
    row.dropBtn.bg:SetAllPoints()
    row.dropBtn.bg:SetColorTexture(0, 0, 0, 0.4)
    row.dropBtn.border = CreateFrame("Frame", nil, row.dropBtn, "BackdropTemplate")
    row.dropBtn.border:SetAllPoints()
    row.dropBtn.border:SetBackdrop({ edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
    row.dropBtn.border:SetBackdropBorderColor(0.4, 0.4, 0.4, 0.8)
    row.dropBtn.text = row.dropBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.dropBtn.text:SetPoint("LEFT", 5, 0)
    row.dropBtn.text:SetPoint("RIGHT", -4, 0)
    row.dropBtn.text:SetJustifyH("LEFT")
    row.dropBtn:SetScript("OnClick", function(self) Window:ToggleRespMenu(self) end)
    row.dropBtn:SetScript("OnEnter", function(self) self.bg:SetColorTexture(0.25, 0.25, 0.25, 0.6) end)
    row.dropBtn:SetScript("OnLeave", function(self) self.bg:SetColorTexture(0, 0, 0, 0.4) end)

    -- Host: column headers for the per-item bidder table.
    row.bidHeader = {}
    for i = 1, 4 do
        local fs = row:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        fs:SetJustifyH("LEFT")
        fs:SetWordWrap(false)
        row.bidHeader[i] = fs
    end

    rowPool[index] = row
    return row
end

local function getRespButton(row, i)
    local b = row.respButtons[i]
    if b then return b end
    b = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
    b:SetSize(58, 18)
    row.respButtons[i] = b
    return b
end

-- A bidder row in the per-item table: Name | Pick | Note | Wearing. The whole
-- line is a button (click anywhere = assign to that bidder); equipped links in
-- the Wearing cell are hoverable for their tooltip.
local function makeCell(parent, font)
    local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
    fs:SetJustifyH("LEFT")
    fs:SetWordWrap(false)
    return fs
end

local function getBidLine(row, i)
    local b = row.bidLines[i]
    if b then return b end
    b = CreateFrame("Button", nil, row)
    b:SetHeight(15)
    b.hl = b:CreateTexture(nil, "HIGHLIGHT")
    b.hl:SetAllPoints()
    b.hl:SetColorTexture(1, 1, 1, 0.10)
    b.cName = makeCell(b)
    b.cSel  = makeCell(b)
    b.cNote = makeCell(b)
    b.cWear = makeCell(b)
    b:SetHyperlinksEnabled(true)
    b:SetScript("OnHyperlinkEnter", hyperlinkEnter)
    b:SetScript("OnHyperlinkLeave", hideTooltip)
    b:SetScript("OnHyperlinkClick", function(self) if self.assign then self.assign() end end)

    -- Hover region over the (possibly clipped) note cell → full note tooltip.
    -- Still forwards clicks to assign so the row behaves uniformly.
    b.noteBtn = CreateFrame("Button", nil, b)
    b.noteBtn:SetScript("OnEnter", function(self)
        if not self.note or self.note == "" then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:ClearLines()
        GameTooltip:AddLine("Note", 0.6, 0.6, 0.6)
        for _, line in ipairs(wrapText(self.note, 42)) do
            GameTooltip:AddLine(line, 1, 1, 1)
        end
        GameTooltip:Show()
    end)
    b.noteBtn:SetScript("OnLeave", hideTooltip)
    b.noteBtn:SetScript("OnClick", function(self) if self.assign then self.assign() end end)

    row.bidLines[i] = b
    return b
end

-- Column geometry for the bidder table, derived from the row width.
local function bidColumns(width)
    local gap = 8
    local xName = ICON + 6
    local nameW = 84
    local selW = 46
    local xSel = xName + nameW + gap
    local xNote = xSel + selW + gap
    local rest = math.max(120, width - xNote - 8)
    local noteW = math.max(60, math.floor(rest * 0.42))
    local xWear = xNote + noteW + gap
    local wearW = math.max(60, width - xWear - 8)
    return { xName = xName, nameW = nameW, xSel = xSel, selW = selW,
             xNote = xNote, noteW = noteW, xWear = xWear, wearW = wearW }
end

local function hideExtras(row)
    for _, b in ipairs(row.respButtons) do b:Hide() end
    for _, b in ipairs(row.bidLines) do b:Hide() end
    for _, fs in ipairs(row.bidHeader) do fs:Hide() end
    row.cnote:Hide()
    row.cnoteLabel:Hide()
    row.dropBtn:Hide()
end

-- ---------------------------------------------------------------------------
-- Row population
-- ---------------------------------------------------------------------------
local function fillCommon(row, item, contentWidth)
    row.link = item.link
    row.iconBtn.link = item.link
    row.titleBtn.link = item.link
    row.icon:SetTexture(item.texture or 134400) -- question-mark fallback
    local ilvl = item.ilvl and (" |cff808080(" .. item.ilvl .. ")|r") or ""
    row.title:SetText((item.link or item.name or "Item") .. ilvl)
    row.title:SetWidth(contentWidth - ICON - 30)
    row.titleBtn:SetAllPoints(row.title)
end

-- Host row: timer + status + clickable bidder list (click = assign). canEdit is
-- false for officers (view-only): no remove button, bidder rows don't assign.
local function fillHostRow(row, item, contentWidth, canEdit)
    fillCommon(row, item, contentWidth)
    row.timer:SetText("")  -- per-item timers removed; session timer lives in the header
    row.remove:SetShown(canEdit)
    row.remove:SetScript("OnClick", function() CRL.Session:RemoveItem(item.uid) end)

    -- Timer text is painted by UpdateTimers (run at the end of DoRefresh and
    -- once a second) so it's a single source of truth and appears with the row.
    if item.traded then
        row.status:SetText("|cff808080Traded to " .. CRL.ShortName(item.winner or "?") .. "|r")
    elseif item.status == "ASSIGNED" then
        row.status:SetText("|cff40ff40Assigned: " .. CRL.ShortName(item.winner or "?") .. "|r")
    else
        row.status:SetText("")
    end

    -- Collect + sort bidders by response priority, then name. (Carry the note!)
    local bidders = {}
    for name, info in pairs(item.bids) do
        bidders[#bidders + 1] = {
            name = name, resp = info.resp, equipped = info.equipped, note = info.note,
        }
    end
    table.sort(bidders, function(a, b)
        local oa, ob = CRL.RESP_ORDER[a.resp] or 99, CRL.RESP_ORDER[b.resp] or 99
        if oa ~= ob then return oa < ob end
        return a.name < b.name
    end)

    -- Collapsible: click the item (icon/title) to expand its bidder table.
    local expanded = expandedItems[item.uid]
    local ilvl = item.ilvl and (" |cff808080(" .. item.ilvl .. ")|r") or ""
    local arrow = (#bidders > 0) and (expanded and "|cffffd100-|r " or "|cffffd100+|r ") or "   "
    local count = (#bidders > 0)
        and ("  |cffaaaaaa" .. #bidders .. " bid" .. (#bidders > 1 and "s" or "") .. "|r") or ""
    row.title:SetText(arrow .. (item.link or item.name or "Item") .. ilvl .. count)
    local function toggle()
        if expandedItems[item.uid] then expandedItems[item.uid] = nil
        else expandedItems[item.uid] = true end
        Window:Refresh()
    end
    row.titleBtn:SetScript("OnClick", toggle)
    row.iconBtn:SetScript("OnClick", toggle)

    local c = bidColumns(contentWidth)
    local y = ICON + 4
    local dash = "|cff606060—|r"

    -- Column header (only when expanded with bidders).
    if expanded and #bidders > 0 then
        local hdr, labels = row.bidHeader, { "Name", "Pick", "Note", "Wearing" }
        local xs = { c.xName, c.xSel, c.xNote, c.xWear }
        local ws = { c.nameW, c.selW, c.noteW, c.wearW }
        for i = 1, 4 do
            hdr[i]:ClearAllPoints()
            hdr[i]:SetPoint("TOPLEFT", row, "TOPLEFT", xs[i], -y)
            hdr[i]:SetWidth(ws[i])
            hdr[i]:SetText(labels[i])
            hdr[i]:Show()
        end
        y = y + 14
    end

    -- One table row per bidder, only while expanded. Clicking a row assigns.
    local lineCount = 0
    for _, bid in ipairs(expanded and bidders or {}) do
        local b = getBidLine(row, lineCount + 1)
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", row, "TOPLEFT", 0, -y)
        b:SetPoint("RIGHT", row, "RIGHT", 0, 0)

        -- Mark the currently-assigned bidder (click again to unassign).
        local isWinner = (item.status == "ASSIGNED" and item.winner == bid.name)
        if isWinner then b:LockHighlight() else b:UnlockHighlight() end
        local nameText = CRL.ShortName(bid.name)
        if isWinner then nameText = "|cff40ff40> " .. nameText .. "|r" end
        b.cName:ClearAllPoints(); b.cName:SetPoint("TOPLEFT", b, "TOPLEFT", c.xName, 0)
        b.cName:SetWidth(c.nameW); b.cName:SetText(nameText)

        local color = CRL.RESP_COLOR[bid.resp] or "ffffffff"
        b.cSel:ClearAllPoints(); b.cSel:SetPoint("TOPLEFT", b, "TOPLEFT", c.xSel, 0)
        b.cSel:SetWidth(c.selW)
        b.cSel:SetText(CRL.Colorize(color, bid.resp and (CRL.RESP_LABEL[bid.resp] or bid.resp) or "—"))

        b.cNote:ClearAllPoints(); b.cNote:SetPoint("TOPLEFT", b, "TOPLEFT", c.xNote, 0)
        b.cNote:SetWidth(c.noteW)
        b.cNote:SetText((bid.note and bid.note ~= "") and bid.note or dash)

        -- Show the full note on hover only when it's actually clipped.
        local clipped = (bid.note and bid.note ~= "") and b.cNote:GetStringWidth() > c.noteW + 1
        b.noteBtn:ClearAllPoints()
        b.noteBtn:SetPoint("TOPLEFT", b, "TOPLEFT", c.xNote, 0)
        b.noteBtn:SetSize(c.noteW, 15)
        b.noteBtn.note = clipped and bid.note or nil

        b.cWear:ClearAllPoints(); b.cWear:SetPoint("TOPLEFT", b, "TOPLEFT", c.xWear, 0)
        b.cWear:SetWidth(c.wearW)
        b.cWear:SetText((bid.equipped and #bid.equipped > 0) and table.concat(bid.equipped, " ") or dash)

        b.assign = canEdit and function() CRL.Session:AssignItem(item.uid, bid.name) end or nil
        b.noteBtn.assign = b.assign
        b.noteBtn:Show()
        b:SetScript("OnClick", b.assign)
        b:Show()
        lineCount = lineCount + 1
        y = y + 16
    end
    for i = lineCount + 1, #row.bidLines do row.bidLines[i]:Hide() end

    row:SetHeight(y + 6)
end

-- Client row: a single line — icon | item | dropdown | note.
local function fillClientRow(row, item, contentWidth, cs)
    row.link = item.link
    row.iconBtn.link = item.link
    row.titleBtn.link = item.link
    row.iconBtn:SetScript("OnClick", nil)
    row.titleBtn:SetScript("OnClick", nil)
    row.icon:SetTexture(item.texture or 134400)
    row.remove:Hide()
    row.timer:SetText("")  -- clients don't show the trade timer

    -- Item title, vertically centred next to the icon.
    local ilvl = item.ilvl and (" |cff808080(" .. item.ilvl .. ")|r") or ""
    row.title:ClearAllPoints()
    row.title:SetPoint("LEFT", row, "LEFT", ICON + 6, 0)
    row.titleBtn:SetAllPoints(row.title)

    if item.status == "ASSIGNED" then
        row.title:SetWidth(contentWidth - ICON - 130)
        row.title:SetText((item.link or item.name or "Item") .. ilvl)
        row.status:ClearAllPoints()
        row.status:SetPoint("RIGHT", row, "RIGHT", -8, 0)
        row.status:SetText("|cff40ff40Won by " .. CRL.ShortName(item.winner or "?") .. "|r")
        row:SetHeight(ICON)
        return
    end
    row.status:SetText("")

    -- Lay out dropdown + note from the right edge.
    local noteW, dropW, gap = 130, 78, 6
    local noteLeft = contentWidth - noteW - 4
    local dropLeft = noteLeft - gap - dropW
    row.title:SetWidth(math.max(40, dropLeft - gap - (ICON + 6)))
    row.title:SetText((item.link or item.name or "Item") .. ilvl)

    -- Dropdown showing the current response.
    local myResp = cs and cs.myResp and cs.myResp[item.uid]
    row.dropBtn:ClearAllPoints()
    row.dropBtn:SetPoint("LEFT", row, "LEFT", dropLeft, 0)
    row.dropBtn:SetWidth(dropW)
    local label = myResp and (CRL.RESP_LABEL[myResp] or myResp) or "Select"
    local color = myResp and CRL.RESP_COLOR[myResp] or "ffaaaaaa"
    row.dropBtn.text:SetText(CRL.Colorize(color, label) .. "  |cff808080v|r")
    row.dropBtn.uid = item.uid
    row.dropBtn:Show()

    -- Note field.
    row.cnote.uid = item.uid
    local myNote = (cs and cs.myNote and cs.myNote[item.uid]) or ""
    if not row.cnote:HasFocus() then row.cnote:SetText(myNote) end
    row.cnote:ClearAllPoints()
    row.cnote:SetPoint("LEFT", row, "LEFT", noteLeft, 0)
    row.cnote:SetPoint("RIGHT", row, "RIGHT", -8, 0)
    row.cnote:Show()

    row:SetHeight(ICON)
end

-- ---------------------------------------------------------------------------
-- Build / Refresh
-- ---------------------------------------------------------------------------
function Window:Build()
    if frame then return end
    frame = CreateFrame("Frame", "CafeRaidLootWindow", UIParent, "BackdropTemplate")
    frame:SetSize(FRAME_W, FRAME_H)
    frame:SetFrameStrata("HIGH")
    frame:SetClampedToScreen(true)
    frame:SetMovable(true)
    frame:SetResizable(true)
    frame:EnableMouse(true)
    frame:RegisterForDrag("LeftButton")
    if frame.SetResizeBounds then
        frame:SetResizeBounds(MIN_W, MIN_H, MAX_W, MAX_H)
    elseif frame.SetMinResize then
        frame:SetMinResize(MIN_W, MIN_H)
    end
    frame:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 24,
        insets = { left = 6, right = 6, top = 6, bottom = 6 },
    })
    frame:SetScript("OnDragStart", frame.StartMoving)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, relPoint, x, y = self:GetPoint()
        CRL.db.char.window.position = { point = point, relPoint = relPoint, x = x, y = y }
    end)

    -- Restore position / size.
    local pos = CRL.db.char.window.position
    if pos then
        frame:SetPoint(pos.point, UIParent, pos.relPoint, pos.x, pos.y)
    else
        frame:SetPoint("CENTER")
    end
    local sz = CRL.db.char.window.size
    if sz then frame:SetSize(sz.w, sz.h) end

    frame.title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    frame.title:SetPoint("TOPLEFT", PAD, -PAD)
    frame.title:SetText("CafeRaidLoot — Master")

    frame.close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
    frame.close:SetPoint("TOPRIGHT", -4, -4)

    frame.subtitle = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    frame.subtitle:SetPoint("TOPLEFT", frame.title, "BOTTOMLEFT", 0, -4)
    frame.subtitle:SetJustifyH("LEFT")

    -- Action buttons (host).
    frame.openBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    frame.openBtn:SetSize(140, 22)
    frame.openBtn:SetPoint("TOPLEFT", frame.subtitle, "BOTTOMLEFT", 0, -8)
    frame.openBtn:SetText("Open for everyone")
    frame.openBtn:SetScript("OnClick", function()
        local ok, err = CRL.Comms:BroadcastOpen()
        if not ok then CRL.Core:Print("Can't open: " .. tostring(err)) end
    end)

    frame.clearBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    frame.clearBtn:SetSize(70, 22)
    frame.clearBtn:SetPoint("LEFT", frame.openBtn, "RIGHT", 8, 0)
    frame.clearBtn:SetText("Clear")
    frame.clearBtn:SetScript("OnClick", function()
        CRL.Session:ClearActive()
        Window:Refresh()
    end)

    -- Session picker (host): swap which stored session is shown.
    frame.sessionBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    frame.sessionBtn:SetSize(110, 22)
    frame.sessionBtn:SetPoint("LEFT", frame.clearBtn, "RIGHT", 8, 0)
    frame.sessionBtn:SetText("Sessions")
    frame.sessionBtn:SetScript("OnClick", function() Window:ToggleSessionMenu() end)

    frame.sessionMenu = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    frame.sessionMenu:SetFrameStrata("DIALOG")
    frame.sessionMenu:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    frame.sessionMenu:SetPoint("TOPLEFT", frame.sessionBtn, "BOTTOMLEFT", 0, -2)
    frame.sessionMenu:Hide()
    frame.sessionMenu.buttons = {}

    -- Options button (host). Toggles are housed in the options panel.
    frame.optionsBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
    frame.optionsBtn:SetSize(80, 22)
    frame.optionsBtn:SetPoint("LEFT", frame.sessionBtn, "RIGHT", 8, 0)
    frame.optionsBtn:SetText("Options")
    frame.optionsBtn:SetScript("OnClick", function() CRL.ui.Options:Toggle() end)

    -- Shared dropdown for the client response picker.
    frame.respMenu = CreateFrame("Frame", nil, frame, "BackdropTemplate")
    frame.respMenu:SetFrameStrata("FULLSCREEN_DIALOG")
    frame.respMenu:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    frame.respMenu:Hide()
    frame.respMenu.buttons = {}
    do
        local opts = {
            { resp = "BIS" }, { resp = "UPGRADE" }, { resp = "OS" },
            { resp = "PASS" }, { resp = nil, label = "Clear" },
        }
        local W, ROWH, PAD2 = 90, 18, 6
        for i, opt in ipairs(opts) do
            local b = CreateFrame("Button", nil, frame.respMenu)
            b:SetSize(W - PAD2 * 2, ROWH)
            b:SetPoint("TOPLEFT", frame.respMenu, "TOPLEFT", PAD2, -(PAD2 + (i - 1) * ROWH))
            b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            b.text:SetPoint("LEFT", 2, 0)
            local color = opt.resp and CRL.RESP_COLOR[opt.resp] or "ffcccccc"
            b.text:SetText(CRL.Colorize(color, opt.label or CRL.RESP_LABEL[opt.resp] or opt.resp))
            local hl = b:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.12)
            b:SetScript("OnClick", function()
                CRL.Comms:SubmitBid(frame.respMenu.uid, opt.resp)
                frame.respMenu:Hide()
            end)
            frame.respMenu.buttons[i] = b
        end
        frame.respMenu:SetSize(W, PAD2 * 2 + #opts * ROWH)
    end

    -- Scroll area.
    frame.scroll = CreateFrame("ScrollFrame", "CafeRaidLootScroll", frame, "UIPanelScrollFrameTemplate")
    frame.scroll:SetPoint("TOPLEFT", frame.openBtn, "BOTTOMLEFT", 0, -8)
    frame.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -30, PAD + 8)
    frame.content = CreateFrame("Frame", nil, frame.scroll)
    frame.content:SetSize(1, 1)
    frame.scroll:SetScrollChild(frame.content)

    frame.empty = frame.content:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    frame.empty:SetPoint("TOPLEFT", 4, -4)
    frame.empty:SetJustifyH("LEFT")
    frame.empty:SetText("No loot yet. Epic+ items you pick up appear here.")

    -- Resize grip.
    frame.grip = CreateFrame("Button", nil, frame)
    frame.grip:SetSize(16, 16)
    frame.grip:SetPoint("BOTTOMRIGHT", -4, 4)
    frame.grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    frame.grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    -- Use drag (not mouse-down) so it only resizes once you actually drag,
    -- instead of snapping the moment you press the grip.
    frame.grip:RegisterForDrag("LeftButton")
    frame.grip:SetScript("OnDragStart", function()
        -- Re-anchor to a single TOPLEFT point first so sizing tracks the cursor
        -- 1:1. With the default CENTER anchor, StartSizing grows the frame
        -- symmetrically (both edges move) and the size appears to jump.
        local left, top = frame:GetLeft(), frame:GetTop()
        frame:ClearAllPoints()
        frame:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", left, top)
        frame:StartSizing("BOTTOMRIGHT")
    end)
    frame.grip:SetScript("OnDragStop", function()
        frame:StopMovingOrSizing()
        CRL.db.char.window.size = { w = frame:GetWidth(), h = frame:GetHeight() }
        local point, _, relPoint, x, y = frame:GetPoint()
        CRL.db.char.window.position = { point = point, relPoint = relPoint, x = x, y = y }
        Window:Refresh()
    end)

    -- Live timer tick (1s throttle).
    frame.elapsed = 0
    frame:SetScript("OnUpdate", function(self, dt)
        self.elapsed = self.elapsed + dt
        if self.elapsed < 1 then return end
        self.elapsed = 0
        Window:UpdateTimers()
    end)

    frame:Hide()  -- frames start shown; hide so Toggle works on the first press
end

-- Tick the single session trade timer in the header (no per-row timers).
function Window:UpdateTimers()
    if not frame or not frame:IsShown() then return end
    self:RefreshSubtitle()
end

function Window:RefreshSubtitle()
    local session = self:Session()
    local zone = session and session.zoneName or GetRealZoneText() or ""
    local rem = sessionTradeRemaining(session)
    local timer = rem and ("  |cffffd100trade: " .. fmtTime(rem) .. "|r") or ""
    local role = self:CanEdit() and "" or "  |cff808080(officer view — read only)|r"
    local pinned = ""
    if self:CanEdit() and not CRL.Session:IsViewingCapture() then
        pinned = "  |cffff8000(viewing past session — capture is live)|r"
    end
    frame.subtitle:SetText((zone ~= "" and zone or "Not in a raid") .. timer .. role .. pinned)
end

-- Coalesce bursts of Refresh() calls (sweep + sync + throttled comms arriving
-- back-to-back) into a single rebuild on the next frame, so rows don't flicker.
local refreshScheduled = false
function Window:Refresh()
    if not frame then return end
    if refreshScheduled then return end
    refreshScheduled = true
    C_Timer.After(0, function()
        refreshScheduled = false
        if frame then Window:DoRefresh() end
    end)
end

function Window:DoRefresh()
    if not frame then return end
    local session = self:Session()
    local canEdit = self:CanEdit()

    -- Capture/distribution controls are master-only; officers view read-only.
    frame.openBtn:SetShown(canEdit)
    frame.clearBtn:SetShown(canEdit)
    frame.sessionBtn:SetShown(canEdit)
    frame.optionsBtn:SetShown(true)
    if not canEdit then frame.sessionMenu:Hide() end

    -- Controls sit on one line; the list starts under them (master) or under the
    -- subtitle (officer, no buttons).
    frame.scroll:ClearAllPoints()
    frame.scroll:SetPoint("TOPLEFT", canEdit and frame.openBtn or frame.subtitle,
        "BOTTOMLEFT", 0, -8)
    frame.scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -30, PAD + 8)

    wipe(liveRows)
    local items = session and session.items or {}
    local showTraded = CRL.db.char.showTraded

    local contentWidth = frame.scroll:GetWidth()
    frame.content:SetWidth(contentWidth)

    -- Traded items stay in storage but are hidden unless "show traded" is on.
    local shown, y = 0, 0
    for _, item in ipairs(items) do
        if showTraded or not item.traded then
            shown = shown + 1
            local row = acquireRow(shown)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", frame.content, "TOPLEFT", 0, y)
            row:SetPoint("TOPRIGHT", frame.content, "TOPRIGHT", 0, y)
            hideExtras(row)
            fillHostRow(row, item, contentWidth, canEdit)
            row:Show()
            liveRows[#liveRows + 1] = { row = row, item = item, isHost = true }
            y = y - (row:GetHeight() + ROW_GAP)
        end
    end
    for i = shown + 1, #rowPool do rowPool[i]:Hide() end

    frame.empty:SetShown(shown == 0)
    frame.content:SetHeight(math.max(1, -y))
    -- Paint timers now (same frame as the rebuild) and resync the 1s ticker.
    self:UpdateTimers()
    frame.elapsed = 0
    self:RefreshSubtitle()
end

-- ---------------------------------------------------------------------------
-- Session picker (saved sessions)
-- ---------------------------------------------------------------------------
function Window:ToggleSessionMenu()
    local m = frame.sessionMenu
    if m:IsShown() then m:Hide(); return end

    local list = CRL.Session:AllSessionsByRecency()
    if #list == 0 then
        CRL.Core:Print("No saved sessions yet.")
        return
    end

    local W, ROWH, PADX, PADY = 300, 20, 8, 8
    for i, entry in ipairs(list) do
        local b = m.buttons[i]
        if not b then
            b = CreateFrame("Button", nil, m)
            b:SetHeight(ROWH)
            b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            b.text:SetPoint("LEFT", b, "LEFT", 4, 0)
            b.text:SetJustifyH("LEFT")
            b.hl = b:CreateTexture(nil, "HIGHLIGHT")
            b.hl:SetAllPoints()
            b.hl:SetColorTexture(1, 1, 1, 0.12)
            m.buttons[i] = b
        end
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", m, "TOPLEFT", PADX, -(PADY + (i - 1) * ROWH))
        b:SetPoint("RIGHT", m, "RIGHT", -PADX, 0)

        local s = entry.session
        local visible = 0
        for _, it in ipairs(s.items) do if not it.traded then visible = visible + 1 end end
        local when = s.startedAt and date("%m/%d %H:%M", s.startedAt) or "?"
        local activeId = CRL.db.global.activeSessionId
        local viewedId = CRL.db.char.viewSessionId or activeId
        local marker = (entry.id == viewedId) and "|cff40ff40> |r" or "   "
        local live = (entry.id == activeId) and "  |cff40ff40[live]|r" or ""
        b.text:SetText(string.format("%s%s  %s  (%d)%s",
            marker, when, s.zoneName or "?", visible, live))
        b.sid = entry.id
        b:SetScript("OnClick", function(self) CRL.Session:SetView(self.sid); m:Hide() end)
        b:Show()
    end
    for i = #list + 1, #m.buttons do m.buttons[i]:Hide() end

    m:SetSize(W, PADY * 2 + #list * ROWH)
    m:Show()
end

function Window:ShowHistory()
    self:Show()
    if not frame.sessionMenu:IsShown() then self:ToggleSessionMenu() end
end

-- Open the shared response dropdown anchored under a row's dropdown button.
function Window:ToggleRespMenu(dropBtn)
    local m = frame.respMenu
    if m:IsShown() and m.anchorBtn == dropBtn then m:Hide(); return end
    m.uid = dropBtn.uid
    m.anchorBtn = dropBtn
    m:ClearAllPoints()
    m:SetPoint("TOPLEFT", dropBtn, "BOTTOMLEFT", 0, -2)
    m:Show()
end

-- ---------------------------------------------------------------------------
-- Visibility
-- ---------------------------------------------------------------------------
function Window:Show()
    if not self:CanView() then
        CRL.Core:Print("The master window is for the loot master and officers.")
        return
    end
    self:Build()
    frame:Show()
    -- Master reconciles the session against their bags on open (traded-away
    -- items get flagged/hidden even if missed after a reload).
    if self:CanEdit() then CRL.Session:SweepTradedItems() end
    self:Refresh()
end

function Window:Hide()
    if frame then frame:Hide() end
end

function Window:Toggle()
    if not self:CanView() then
        CRL.Core:Print("The master window is for the loot master and officers.")
        return
    end
    self:Build()
    if frame:IsShown() then frame:Hide() else self:Show() end
end

-- ---------------------------------------------------------------------------
-- Options panel — houses the toggles and the announce channel.
-- ---------------------------------------------------------------------------
local Options = {}
CRL.ui.Options = Options

local oframe
local CHANNELS = { "RAID_WARNING", "RAID", "PARTY", "GUILD", "OFFICER", "SAY" }

local function gprefs() return CRL.db.global.prefs end

-- Each row: { label, get() -> bool, set(bool) }.
local OPTION_ROWS = {
    { "Auto-add epic+ loot (host)",
      function() return gprefs().autoAdd end,
      function(v) gprefs().autoAdd = v end },
    { "Auto-trade assigned items",
      function() return gprefs().autoTrade end,
      function(v) gprefs().autoTrade = v end },
    { "Test mode (capture Uncommon+ in dungeons)",
      function() return gprefs().testMode end,
      function(v) gprefs().testMode = v end },
    { "Announce assignments to chat",
      function() return gprefs().announce end,
      function(v) gprefs().announce = v end },
    { "I am the loot host (ignore RL/ML check)",
      function() return CRL.db.char.hostMode end,
      function(v) CRL.db.char.hostMode = v end },
    { "Show traded items",
      function() return CRL.db.char.showTraded end,
      function(v) CRL.db.char.showTraded = v end },
}

function Options:Build()
    if oframe then return end
    oframe = CreateFrame("Frame", "CafeRaidLootOptions", UIParent, "BackdropTemplate")
    oframe:SetSize(340, 300)
    oframe:SetPoint("CENTER")
    oframe:SetFrameStrata("DIALOG")
    oframe:SetClampedToScreen(true)
    oframe:EnableMouse(true)
    oframe:SetMovable(true)
    oframe:RegisterForDrag("LeftButton")
    oframe:SetScript("OnDragStart", oframe.StartMoving)
    oframe:SetScript("OnDragStop", oframe.StopMovingOrSizing)
    oframe:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 24,
        insets = { left = 6, right = 6, top = 6, bottom = 6 },
    })

    local title = oframe:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 14, -14)
    title:SetText("CafeRaidLoot Options")

    local close = CreateFrame("Button", nil, oframe, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", -4, -4)

    oframe.checks = {}
    local y = -44
    for i, row in ipairs(OPTION_ROWS) do
        local cb = CreateFrame("CheckButton", nil, oframe, "UICheckButtonTemplate")
        cb:SetSize(24, 24)
        cb:SetPoint("TOPLEFT", 14, y)
        local txt = oframe:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        txt:SetPoint("LEFT", cb, "RIGHT", 2, 0)
        txt:SetText(row[1])
        cb.set = row[3]
        cb:SetScript("OnClick", function(self)
            cb.set(self:GetChecked() and true or false)
            if CRL.ui.Window then CRL.ui.Window:Refresh() end
        end)
        oframe.checks[i] = cb
        y = y - 26
    end

    -- Announce channel cycle button.
    local chanLabel = oframe:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    chanLabel:SetPoint("TOPLEFT", 16, y - 6)
    chanLabel:SetText("Announce channel:")
    oframe.chanBtn = CreateFrame("Button", nil, oframe, "UIPanelButtonTemplate")
    oframe.chanBtn:SetSize(130, 22)
    oframe.chanBtn:SetPoint("LEFT", chanLabel, "RIGHT", 8, 0)
    oframe.chanBtn:SetScript("OnClick", function() Options:ToggleChanMenu() end)

    -- Channel dropdown.
    oframe.chanMenu = CreateFrame("Frame", nil, oframe, "BackdropTemplate")
    oframe.chanMenu:SetFrameStrata("FULLSCREEN_DIALOG")
    oframe.chanMenu:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    oframe.chanMenu:SetPoint("TOPLEFT", oframe.chanBtn, "BOTTOMLEFT", 0, -2)
    oframe.chanMenu:Hide()
    local ROWH, PAD2 = 18, 6
    for i, ch in ipairs(CHANNELS) do
        local b = CreateFrame("Button", nil, oframe.chanMenu)
        b:SetSize(130 - PAD2 * 2, ROWH)
        b:SetPoint("TOPLEFT", oframe.chanMenu, "TOPLEFT", PAD2, -(PAD2 + (i - 1) * ROWH))
        b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        b.text:SetPoint("LEFT", 2, 0)
        b.text:SetText(ch)
        local hl = b:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.12)
        b:SetScript("OnClick", function()
            gprefs().announceChannel = ch
            oframe.chanMenu:Hide()
            Options:RefreshState()
        end)
    end
    oframe.chanMenu:SetSize(130, PAD2 * 2 + #CHANNELS * ROWH)

    -- Loot master election (raid leader only).
    local mLabel = oframe:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    mLabel:SetPoint("TOPLEFT", 16, y - 36)
    mLabel:SetText("Loot Master:")
    oframe.masterBtn = CreateFrame("Button", nil, oframe, "UIPanelButtonTemplate")
    oframe.masterBtn:SetSize(150, 22)
    oframe.masterBtn:SetPoint("LEFT", mLabel, "RIGHT", 8, 0)
    oframe.masterBtn:SetScript("OnClick", function() Options:ToggleMasterMenu() end)
    oframe.masterHint = oframe:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    oframe.masterHint:SetPoint("TOPLEFT", mLabel, "BOTTOMLEFT", 0, -4)
    oframe.masterHint:SetText("Only the raid leader can change this.")

    oframe.masterMenu = CreateFrame("Frame", nil, oframe, "BackdropTemplate")
    oframe.masterMenu:SetFrameStrata("FULLSCREEN_DIALOG")
    oframe.masterMenu:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    oframe.masterMenu:SetPoint("TOPLEFT", oframe.masterBtn, "BOTTOMLEFT", 0, -2)
    oframe.masterMenu:Hide()
    oframe.masterMenu.buttons = {}

    oframe:Hide()  -- start hidden so Toggle opens on the first press
end

function Options:ToggleMasterMenu()
    if not CRL.Session:CanDesignateMaster() then
        CRL.Core:Print("Only the raid leader can set the loot master.")
        return
    end
    local m = oframe.masterMenu
    if m:IsShown() then m:Hide(); return end

    local names = {}
    if IsInRaid() then
        for i = 1, GetNumGroupMembers() do
            local n = GetRaidRosterInfo(i)
            if n then names[#names + 1] = n end
        end
    elseif IsInGroup() then
        names[#names + 1] = UnitName("player")
        for i = 1, GetNumGroupMembers() - 1 do
            local n = UnitName("party" .. i)
            if n then names[#names + 1] = n end
        end
    else
        names[#names + 1] = UnitName("player")
    end
    table.sort(names)

    local W, ROWH, P = 150, 18, 6
    for i, name in ipairs(names) do
        local b = m.buttons[i]
        if not b then
            b = CreateFrame("Button", nil, m)
            b:SetHeight(ROWH)
            b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            b.text:SetPoint("LEFT", 4, 0)
            local hl = b:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.12)
            m.buttons[i] = b
        end
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", m, "TOPLEFT", P, -(P + (i - 1) * ROWH))
        b:SetPoint("RIGHT", m, "RIGHT", -P, 0)
        b.text:SetText(name)
        b.pname = name
        b:SetScript("OnClick", function(self)
            CRL.Session:SetMaster(self.pname); m:Hide(); Options:RefreshState()
        end)
        b:Show()
    end
    for i = #names + 1, #m.buttons do m.buttons[i]:Hide() end
    m:SetSize(W, P * 2 + #names * ROWH)
    m:Show()
end

function Options:ToggleChanMenu()
    if not oframe then return end
    if oframe.chanMenu:IsShown() then oframe.chanMenu:Hide() else oframe.chanMenu:Show() end
end

function Options:RefreshState()
    if not oframe then return end
    for i, cb in ipairs(oframe.checks) do
        cb:SetChecked(OPTION_ROWS[i][2]() and true or false)
    end
    oframe.chanBtn:SetText(gprefs().announceChannel or "RAID")
    local master = CRL.Session:MasterName()
    oframe.masterBtn:SetText(master and CRL.ShortName(master) or "— none —")
    if CRL.Session:CanDesignateMaster() then
        oframe.masterBtn:Enable(); oframe.masterHint:Hide()
    else
        oframe.masterBtn:Disable(); oframe.masterHint:Show()
    end
end

function Options:Toggle()
    self:Build()
    if oframe:IsShown() then oframe:Hide() else self:RefreshState(); oframe:Show() end
end

-- ===========================================================================
-- Bid window — the "normal" window everyone uses to place a selection.
-- One line per item: icon | item | response dropdown | note.
-- ===========================================================================
local Bid = {}
CRL.ui.Bid = Bid

local bframe
local bRows = {}

-- The master bids on their own live session; everyone else on the synced mirror.
function Bid:Session()
    if CRL.Session:IsMaster() then return CRL.Session:ViewSession() end
    return CRL.Comms.clientSession
end

local function bidRow(i)
    local row = bRows[i]
    if row then return row end
    row = CreateFrame("Frame", nil, bframe.content)
    row:SetHeight(ICON)

    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(ICON, ICON)
    row.icon:SetPoint("TOPLEFT", 0, 0)
    row.iconBtn = CreateFrame("Button", nil, row)
    row.iconBtn:SetAllPoints(row.icon)
    row.iconBtn:SetScript("OnEnter", itemTooltip)
    row.iconBtn:SetScript("OnLeave", hideTooltip)

    row.title = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    row.title:SetJustifyH("LEFT")
    row.titleBtn = CreateFrame("Button", nil, row)
    row.titleBtn:SetScript("OnEnter", itemTooltip)
    row.titleBtn:SetScript("OnLeave", hideTooltip)

    row.status = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.status:SetJustifyH("RIGHT")

    row.dropBtn = CreateFrame("Button", nil, row)
    row.dropBtn:SetHeight(20)
    row.dropBtn.bg = row.dropBtn:CreateTexture(nil, "BACKGROUND")
    row.dropBtn.bg:SetAllPoints(); row.dropBtn.bg:SetColorTexture(0, 0, 0, 0.4)
    row.dropBtn.border = CreateFrame("Frame", nil, row.dropBtn, "BackdropTemplate")
    row.dropBtn.border:SetAllPoints()
    row.dropBtn.border:SetBackdrop({ edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
    row.dropBtn.border:SetBackdropBorderColor(0.4, 0.4, 0.4, 0.8)
    row.dropBtn.text = row.dropBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.dropBtn.text:SetPoint("LEFT", 5, 0); row.dropBtn.text:SetPoint("RIGHT", -4, 0)
    row.dropBtn.text:SetJustifyH("LEFT")
    row.dropBtn:SetScript("OnClick", function(self) Bid:ToggleRespMenu(self) end)
    row.dropBtn:SetScript("OnEnter", function(self) self.bg:SetColorTexture(0.25, 0.25, 0.25, 0.6) end)
    row.dropBtn:SetScript("OnLeave", function(self) self.bg:SetColorTexture(0, 0, 0, 0.4) end)

    row.cnote = CreateFrame("EditBox", nil, row, "InputBoxTemplate")
    row.cnote:SetAutoFocus(false); row.cnote:SetHeight(18)
    row.cnote:SetFontObject("GameFontHighlightSmall")
    row.cnote:SetScript("OnTextChanged", function(self, userInput)
        if userInput and self.uid then CRL.Comms:QueueNote(self.uid, self:GetText()) end
    end)
    row.cnote:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    row.cnote:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    row.cnote:SetScript("OnEditFocusLost", function(self)
        if self.uid then CRL.Comms:SubmitNote(self.uid, self:GetText()) end
    end)

    bRows[i] = row
    return row
end

local function fillBidRow(row, item, contentWidth)
    row.link = item.link
    row.iconBtn.link = item.link
    row.titleBtn.link = item.link
    row.icon:SetTexture(item.texture or 134400)

    local ilvl = item.ilvl and (" |cff808080(" .. item.ilvl .. ")|r") or ""
    row.title:ClearAllPoints()
    row.title:SetPoint("LEFT", row, "LEFT", ICON + 6, 0)
    row.titleBtn:SetAllPoints(row.title)

    if item.status == "ASSIGNED" then
        row.title:SetWidth(contentWidth - ICON - 140)
        row.title:SetText((item.link or item.name or "Item") .. ilvl)
        row.status:ClearAllPoints(); row.status:SetPoint("RIGHT", row, "RIGHT", -8, 0)
        row.status:SetText("|cff40ff40Won by " .. CRL.ShortName(item.winner or "?") .. "|r")
        row.status:Show(); row.dropBtn:Hide(); row.cnote:Hide()
        return
    end
    row.status:Hide()

    local noteW, dropW, gap = 130, 78, 6
    local noteLeft = contentWidth - noteW - 4
    local dropLeft = noteLeft - gap - dropW
    row.title:SetWidth(math.max(40, dropLeft - gap - (ICON + 6)))
    row.title:SetText((item.link or item.name or "Item") .. ilvl)

    local myResp = CRL.Comms:MyResp(item.uid)
    row.dropBtn:ClearAllPoints(); row.dropBtn:SetPoint("LEFT", row, "LEFT", dropLeft, 0)
    row.dropBtn:SetWidth(dropW)
    local label = myResp and (CRL.RESP_LABEL[myResp] or myResp) or "Select"
    local color = myResp and CRL.RESP_COLOR[myResp] or "ffaaaaaa"
    row.dropBtn.text:SetText(CRL.Colorize(color, label) .. "  |cff808080v|r")
    row.dropBtn.uid = item.uid
    row.dropBtn:Show()

    row.cnote.uid = item.uid
    if not row.cnote:HasFocus() then row.cnote:SetText(CRL.Comms:MyNote(item.uid)) end
    row.cnote:ClearAllPoints()
    row.cnote:SetPoint("LEFT", row, "LEFT", noteLeft, 0)
    row.cnote:SetPoint("RIGHT", row, "RIGHT", -8, 0)
    row.cnote:Show()
end

function Bid:Build()
    if bframe then return end
    bframe = CreateFrame("Frame", "CafeRaidLootBid", UIParent, "BackdropTemplate")
    bframe:SetSize(440, 380)
    bframe:SetFrameStrata("HIGH")
    bframe:SetClampedToScreen(true)
    bframe:SetMovable(true); bframe:SetResizable(true); bframe:EnableMouse(true)
    bframe:RegisterForDrag("LeftButton")
    if bframe.SetResizeBounds then bframe:SetResizeBounds(MIN_W, MIN_H, MAX_W, MAX_H) end
    bframe:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 24,
        insets = { left = 6, right = 6, top = 6, bottom = 6 },
    })
    local cw = CRL.db.char.bidWindow or {}
    bframe:SetScript("OnDragStart", bframe.StartMoving)
    bframe:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, relPoint, x, y = self:GetPoint()
        CRL.db.char.bidWindow = CRL.db.char.bidWindow or {}
        CRL.db.char.bidWindow.position = { point = point, relPoint = relPoint, x = x, y = y }
    end)
    if cw.position then
        bframe:SetPoint(cw.position.point, UIParent, cw.position.relPoint, cw.position.x, cw.position.y)
    else
        bframe:SetPoint("CENTER", -260, 0)
    end
    if cw.size then bframe:SetSize(cw.size.w, cw.size.h) end

    bframe.title = bframe:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    bframe.title:SetPoint("TOPLEFT", PAD, -PAD)
    bframe.title:SetText("CafeRaidLoot — Bids")
    bframe.close = CreateFrame("Button", nil, bframe, "UIPanelCloseButton")
    bframe.close:SetPoint("TOPRIGHT", -4, -4)
    bframe.subtitle = bframe:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    bframe.subtitle:SetPoint("TOPLEFT", bframe.title, "BOTTOMLEFT", 0, -4)
    bframe.subtitle:SetJustifyH("LEFT")

    bframe.scroll = CreateFrame("ScrollFrame", "CafeRaidLootBidScroll", bframe, "UIPanelScrollFrameTemplate")
    bframe.scroll:SetPoint("TOPLEFT", bframe.subtitle, "BOTTOMLEFT", 0, -8)
    bframe.scroll:SetPoint("BOTTOMRIGHT", bframe, "BOTTOMRIGHT", -30, PAD + 8)
    bframe.content = CreateFrame("Frame", nil, bframe.scroll)
    bframe.content:SetSize(1, 1)
    bframe.scroll:SetScrollChild(bframe.content)
    bframe.empty = bframe.content:CreateFontString(nil, "OVERLAY", "GameFontDisable")
    bframe.empty:SetPoint("TOPLEFT", 4, -4)
    bframe.empty:SetText("No loot to bid on yet.")

    bframe.grip = CreateFrame("Button", nil, bframe)
    bframe.grip:SetSize(16, 16)
    bframe.grip:SetPoint("BOTTOMRIGHT", -4, 4)
    bframe.grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    bframe.grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    bframe.grip:RegisterForDrag("LeftButton")
    bframe.grip:SetScript("OnDragStart", function()
        local left, top = bframe:GetLeft(), bframe:GetTop()
        bframe:ClearAllPoints()
        bframe:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", left, top)
        bframe:StartSizing("BOTTOMRIGHT")
    end)
    bframe.grip:SetScript("OnDragStop", function()
        bframe:StopMovingOrSizing()
        CRL.db.char.bidWindow = CRL.db.char.bidWindow or {}
        CRL.db.char.bidWindow.size = { w = bframe:GetWidth(), h = bframe:GetHeight() }
        local point, _, relPoint, x, y = bframe:GetPoint()
        CRL.db.char.bidWindow.position = { point = point, relPoint = relPoint, x = x, y = y }
        Bid:Refresh()
    end)

    -- Response dropdown shared by the rows.
    bframe.respMenu = CreateFrame("Frame", nil, bframe, "BackdropTemplate")
    bframe.respMenu:SetFrameStrata("FULLSCREEN_DIALOG")
    bframe.respMenu:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 16, edgeSize = 16,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    bframe.respMenu:Hide()
    do
        local opts = {
            { resp = "BIS" }, { resp = "UPGRADE" }, { resp = "OS" },
            { resp = "PASS" }, { resp = nil, label = "Clear" },
        }
        local W, ROWH, PAD2 = 90, 18, 6
        for i, opt in ipairs(opts) do
            local b = CreateFrame("Button", nil, bframe.respMenu)
            b:SetSize(W - PAD2 * 2, ROWH)
            b:SetPoint("TOPLEFT", bframe.respMenu, "TOPLEFT", PAD2, -(PAD2 + (i - 1) * ROWH))
            b.text = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            b.text:SetPoint("LEFT", 2, 0)
            local color = opt.resp and CRL.RESP_COLOR[opt.resp] or "ffcccccc"
            b.text:SetText(CRL.Colorize(color, opt.label or CRL.RESP_LABEL[opt.resp] or opt.resp))
            local hl = b:CreateTexture(nil, "HIGHLIGHT"); hl:SetAllPoints(); hl:SetColorTexture(1, 1, 1, 0.12)
            b:SetScript("OnClick", function()
                CRL.Comms:SubmitBid(bframe.respMenu.uid, opt.resp)
                bframe.respMenu:Hide()
                Bid:Refresh()
            end)
        end
        bframe.respMenu:SetSize(W, PAD2 * 2 + #opts * ROWH)
    end

    bframe:Hide()  -- start hidden so Toggle opens on the first press
end

function Bid:ToggleRespMenu(dropBtn)
    local m = bframe.respMenu
    if m:IsShown() and m.anchorBtn == dropBtn then m:Hide(); return end
    m.uid = dropBtn.uid
    m.anchorBtn = dropBtn
    m:ClearAllPoints()
    m:SetPoint("TOPLEFT", dropBtn, "BOTTOMLEFT", 0, -2)
    m:Show()
end

local bidRefreshScheduled = false
function Bid:Refresh()
    if not bframe then return end
    if bidRefreshScheduled then return end
    bidRefreshScheduled = true
    C_Timer.After(0, function()
        bidRefreshScheduled = false
        if bframe then Bid:DoRefresh() end
    end)
end

function Bid:DoRefresh()
    if not bframe then return end
    local session = self:Session()
    local contentWidth = bframe.scroll:GetWidth()
    bframe.content:SetWidth(contentWidth)

    local items = session and session.items or {}
    local shown, y = 0, 0
    for _, item in ipairs(items) do
        if not item.traded then
            shown = shown + 1
            local row = bidRow(shown)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", bframe.content, "TOPLEFT", 0, y)
            row:SetPoint("TOPRIGHT", bframe.content, "TOPRIGHT", 0, y)
            fillBidRow(row, item, contentWidth)
            row:Show()
            y = y - (ICON + ROW_GAP)
        end
    end
    for i = shown + 1, #bRows do bRows[i]:Hide() end
    bframe.empty:SetShown(shown == 0)
    bframe.content:SetHeight(math.max(1, -y))

    local zone = session and session.zoneName or ""
    local host = (session and session.host)
        and ("  |cff808080loot: " .. CRL.ShortName(session.host) .. "|r") or ""
    bframe.subtitle:SetText((zone ~= "" and zone or "No loot session") .. host)
end

function Bid:Show()
    self:Build()
    bframe:Show()
    self:Refresh()
end

function Bid:Hide() if bframe then bframe:Hide() end end

function Bid:Toggle()
    self:Build()
    if bframe:IsShown() then bframe:Hide() else self:Show() end
end

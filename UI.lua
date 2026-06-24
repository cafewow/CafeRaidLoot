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

-- Which view to render. A clientSession only exists when another player has
-- opened loot for us, so it takes precedence — otherwise a stale capture session
-- in our own saved data would wrongly show the host view instead of their loot.
function Window:CurrentView()
    if CRL.Comms.clientSession then return "client", CRL.Comms.clientSession end
    local view = CRL.Session:ViewSession()
    if view then return "host", view end
    return "host", nil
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

-- Host row: timer + status + clickable bidder list (click = assign).
local function fillHostRow(row, item, contentWidth)
    fillCommon(row, item, contentWidth)
    row.remove:Show()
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

        b.assign = function() CRL.Session:AssignItem(item.uid, bid.name) end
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

-- Client row: response buttons + winner text.
local function fillClientRow(row, item, contentWidth, cs)
    fillCommon(row, item, contentWidth)
    row.remove:Hide()
    -- Timer painted by UpdateTimers (see fillHostRow note).

    if item.status == "ASSIGNED" then
        row.status:SetText("|cff40ff40Won by " .. CRL.ShortName(item.winner or "?") .. "|r")
        for _, b in ipairs(row.respButtons) do b:Hide() end
        row:SetHeight(ICON + 6)
        return
    end
    row.status:SetText("")

    -- Response buttons.
    local rowTop = ICON + 2
    local myResp = cs and cs.myResp and cs.myResp[item.uid]
    local x = 0
    for i, resp in ipairs(CRL.RESP) do
        local b = getRespButton(row, i)
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", row, "TOPLEFT", ICON + 6 + x, -rowTop)
        b:SetText(CRL.RESP_LABEL[resp])
        if myResp == resp then
            b:SetNormalFontObject("GameFontHighlight")
            b:LockHighlight()
        else
            b:SetNormalFontObject("GameFontDisable")
            b:UnlockHighlight()
        end
        -- Click to select; click the active one again to deselect.
        b:SetScript("OnClick", function()
            local cur = cs and cs.myResp and cs.myResp[item.uid]
            CRL.Comms:SubmitBid(item.uid, (cur == resp) and nil or resp)
        end)
        b:Show()
        x = x + 60
    end
    for i = #CRL.RESP + 1, #row.respButtons do row.respButtons[i]:Hide() end

    -- Note for the master looter (sent with the bid).
    local noteY = rowTop + 24
    row.cnote.uid = item.uid
    local myNote = (cs and cs.myNote and cs.myNote[item.uid]) or ""
    if not row.cnote:HasFocus() then row.cnote:SetText(myNote) end
    row.cnoteLabel:ClearAllPoints()
    row.cnoteLabel:SetPoint("TOPLEFT", row, "TOPLEFT", ICON + 6, -noteY)
    row.cnote:ClearAllPoints()
    row.cnote:SetPoint("TOPLEFT", row.cnoteLabel, "TOPLEFT", 34, 4)
    row.cnote:SetPoint("RIGHT", row, "RIGHT", -10, 0)
    row.cnoteLabel:Show()
    row.cnote:Show()

    row:SetHeight(noteY + 24)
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
    frame.title:SetText("CafeRaidLoot")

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

    -- Test-mode toggle (host only). Mirrors `/crl test on|off`.
    frame.testCheck = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
    frame.testCheck:SetSize(22, 22)
    frame.testCheck:SetPoint("TOPLEFT", frame.openBtn, "BOTTOMLEFT", 0, -6)
    frame.testCheck.label = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    frame.testCheck.label:SetPoint("LEFT", frame.testCheck, "RIGHT", 2, 0)
    frame.testCheck.label:SetText("Test mode (capture Uncommon+ in dungeons)")
    frame.testCheck:SetScript("OnClick", function(self)
        CRL.db.global.prefs.testMode = self:GetChecked() and true or false
        Window:Refresh()
    end)

    -- Show-traded toggle (host only). Off → only untraded items are listed.
    frame.tradedCheck = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
    frame.tradedCheck:SetSize(22, 22)
    frame.tradedCheck:SetPoint("TOPLEFT", frame.testCheck, "BOTTOMLEFT", 0, -2)
    frame.tradedCheck.label = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    frame.tradedCheck.label:SetPoint("LEFT", frame.tradedCheck, "RIGHT", 2, 0)
    frame.tradedCheck.label:SetText("Show traded items")
    frame.tradedCheck:SetScript("OnClick", function(self)
        CRL.db.char.showTraded = self:GetChecked() and true or false
        Window:Refresh()
    end)

    -- Scroll area.
    frame.scroll = CreateFrame("ScrollFrame", "CafeRaidLootScroll", frame, "UIPanelScrollFrameTemplate")
    frame.scroll:SetPoint("TOPLEFT", frame.tradedCheck, "BOTTOMLEFT", 0, -8)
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
end

-- Paint each visible row's trade-window countdown. The single source of truth
-- for timer text — called at the end of DoRefresh and once per second. Traded
-- items (shown via "Show traded") keep their countdown too.
function Window:UpdateTimers()
    if not frame or not frame:IsShown() then return end
    for _, e in ipairs(liveRows) do
        e.row.timer:SetText(fmtTime(CRL.Session:RemainingFor(e.item)))
    end
end

function Window:RefreshSubtitle()
    local view, session = self:CurrentView()
    local zone = session and (session.zoneName) or GetRealZoneText() or ""
    local who = (view == "client" and session) and ("  |cff808080host: " .. CRL.ShortName(session.host) .. "|r") or ""
    local pinned = ""
    if view == "host" and not CRL.Session:IsViewingCapture() then
        pinned = "  |cffff8000(viewing past session — capture is live)|r"
    end
    frame.subtitle:SetText((zone ~= "" and zone or "Not in a raid") .. who .. pinned)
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
    local view, session = self:CurrentView()
    local isHost = (view == "host")

    -- Host-only controls.
    frame.openBtn:SetShown(isHost)
    frame.clearBtn:SetShown(isHost)
    frame.sessionBtn:SetShown(isHost)
    if not isHost then frame.sessionMenu:Hide() end
    frame.testCheck:SetShown(isHost)
    frame.testCheck.label:SetShown(isHost)
    frame.testCheck:SetChecked(CRL.db.global.prefs.testMode and true or false)
    frame.tradedCheck:SetShown(isHost)
    frame.tradedCheck.label:SetShown(isHost)
    frame.tradedCheck:SetChecked(CRL.db.char.showTraded and true or false)

    wipe(liveRows)
    local items = session and session.items or {}
    -- Host can opt to show traded items; clients always hide them.
    local showTraded = isHost and CRL.db.char.showTraded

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
            if isHost then
                fillHostRow(row, item, contentWidth)
            else
                fillClientRow(row, item, contentWidth, session)
            end
            row:Show()
            liveRows[#liveRows + 1] = { row = row, item = item, isHost = isHost }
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

-- ---------------------------------------------------------------------------
-- Visibility
-- ---------------------------------------------------------------------------
function Window:Show()
    self:Build()
    frame:Show()
    -- Reconcile the viewed session against our bags on open, so anything traded
    -- away (e.g. missed after a reload) is flagged and hidden. Host only.
    if select(1, self:CurrentView()) == "host" then
        CRL.Session:SweepTradedItems()
    end
    self:Refresh()
end

function Window:Hide()
    if frame then frame:Hide() end
end

function Window:Toggle()
    self:Build()
    if frame:IsShown() then frame:Hide() else self:Show() end
end

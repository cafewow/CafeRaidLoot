local addonName, CRL = ...
_G[addonName] = CRL

CRL.version = "0.1.0-dev"

-- Submodule tables. Populated by the files that follow in the .toc load order.
CRL.ui = {}            -- UI submodule (CRL.ui.Window)

-- Bid responses, in priority order (highest interest first). Index doubles as
-- the sort weight the host uses to rank bidders on an item.
CRL.RESP = { "BIS", "UPGRADE", "OS", "PASS" }
CRL.RESP_LABEL = { BIS = "BIS", UPGRADE = "Upgrade", OS = "OS", PASS = "Pass" }
CRL.RESP_ORDER = { BIS = 1, UPGRADE = 2, OS = 3, PASS = 4 }
CRL.RESP_COLOR = {
    BIS     = "ff40ff40", -- green
    UPGRADE = "ffffd100", -- gold
    OS      = "ffff8000", -- orange
    PASS    = "ff808080", -- grey
}

-- Bind-on-pickup trade window: 2 hours. Anchored to a server `time()` stamp so
-- the countdown survives a /reload or a full client restart.
CRL.TRADE_WINDOW = 2 * 60 * 60

-- Minimum quality auto-captured by the host (4 = Epic).
CRL.QUALITY_EPIC = 4

-- Color a string with a WoW |c..|r escape.
function CRL.Colorize(hex, text)
    return "|c" .. hex .. tostring(text) .. "|r"
end

-- Refresh both windows (master + bid). Local actions must update both, since
-- only inbound comms went through Comms' two-window refresh.
function CRL.RefreshUI()
    if CRL.ui.Window then CRL.ui.Window:Refresh() end
    if CRL.ui.Bid then CRL.ui.Bid:Refresh() end
end

function CRL.PlayerName()
    local name, realm = UnitFullName("player")
    if realm and realm ~= "" then return name .. "-" .. realm end
    return name or UnitName("player")
end

-- Strip a "-Realm" suffix for display / same-player comparisons.
function CRL.ShortName(full)
    if not full then return "" end
    return (full:gsub("%-.*$", ""))
end

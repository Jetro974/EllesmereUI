if EUI_CLIENT_BLOCKED then return end -- pre-12.1 client failsafe (EllesmereUI_ClientGate.lua)
-------------------------------------------------------------------------------
--  EllesmereUIQoL_InviteDetails.lua
--  Invite Details: a small panel under the group invite windows showing the
--  group that invites you, so you know before accepting which classes you
--  would share loot with and which roles are filled: the activity and its
--  head count, the group's places (filled and free, drawn as the Group Finder
--  list draws them), then each member's class, role, name and level, members
--  of your own class marked in the accent colour. Hovering a member shows
--  where they are.
--
--  The invite itself only names the inviter. The whole group comes from the
--  Group Finder:
--   1. a listing the client holds now: the groups you applied to (retail),
--      then every listing of your last search, in whatever languages it
--      covered (Choose Languages on WoW Forever widens it), shown in the
--      list or filtered out;
--   2. a listing seen earlier this session: each search's listings are noted
--      as they arrive (plain values, never result ids), since the next
--      search replaces the client's; the panel says how long ago;
--   3. else the inviter alone: class from the invite's GUID, level from
--      Battle.net, the guild roster or the friend list, and a Who button for
--      the rest (the game takes a /who only from a click).
--  A search that comes back while the panel shows looks again, so opening
--  the Group Finder during an invite fills the panel in. Retail's premade
--  invite (LFGListInviteDialog: a group accepted you) lists its group too;
--  WoW Forever has no sign ups, so no such window there.
--
--  Taint / secret-value safety:
--   - The panel is our own frame, anchored to Blizzard's windows. Nothing of
--     theirs is moved, resized or written to: their hide is followed with
--     HookScript, the premade invite with hooksecurefunc.
--   - Group Finder data can read secret (chat lockdown). A listing that can't
--     be read is skipped; a secret name, class name or level is only handed
--     to SetText; icons, colours, the own-class mark and tooltips need clean
--     values.
--   - Off by default: no events registered, no hooks installed, no frame
--     built. On: the invite events and LFG_LIST_SEARCH_RESULTS_RECEIVED (it
--     fires only after a search); WHO_LIST_UPDATE only from a Who click to
--     its answer.
-------------------------------------------------------------------------------
local EUI = EllesmereUI
local issecretvalue = issecretvalue or function() return false end

local enabled, wired, hooked = false, false, false
local evFrame, panel
-- the invite the panel shows: { anchor, name, guid, row (the inviter alone) }
local current
-- the inviter's short name while their /who answer is awaited
local whoPending

local PANEL_W, HEAD_H, LINE_H, ROW_H, PAD = 264, 22, 20, 18, 8
local ICON, SLOT, MAX_ROWS, MAX_SLOTS = 14, 16, 10, 10
local INNER_W = PANEL_W - 2 * PAD
local CLASS_W, LEVEL_W = 64, 24
local CLASS_ICONS = "Interface\\AddOns\\EllesmereUI\\media\\icons\\class-full\\modern.tga"
local PANEL_BG = "Interface\\AddOns\\EllesmereUI\\media\\modern_blizz.png"
local ROLE_RANK  = { TANK = 1, HEALER = 2, DAMAGER = 3 }
local ROLE_ORDER = { "TANK", "HEALER", "DAMAGER" }
-- the Group Finder list's own icons (Blizzard_LFGVanilla_Browse.lua)
local ROLE_ATLAS = {
    TANK    = "groupfinder-icon-role-micro-tank",
    HEALER  = "groupfinder-icon-role-micro-heal",
    DAMAGER = "groupfinder-icon-role-micro-dps",
}
local SLOT_ATLAS = {
    TANK    = "groupfinder-icon-role-large-tank",
    HEALER  = "groupfinder-icon-role-large-heal",
    DAMAGER = "groupfinder-icon-role-large-dps",
}
local EMPTY_ATLAS = "groupfinder-icon-emptyslot"

-- listings seen this session, by each member's short name (one table per
-- listing, shared by its members). The next search replaces the client's.
local seen, seenN = {}, 0
local SEEN_MAX = 500

local function Clean(v)
    if v == nil or issecretvalue(v) then return nil end
    return v
end

local function Readable(t)
    return type(t) == "table" and not issecretvalue(t) and (not canaccesstable or canaccesstable(t))
end

local function Short(name)
    name = Clean(name)
    if type(name) ~= "string" then return nil end
    return Ambiguate(name, "short")
end

local function MyClass()
    return (select(2, UnitClass("player")))
end

-------------------------------------------------------------------------------
--  Group Finder listings
-------------------------------------------------------------------------------
local function ByRole(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.mine ~= b.mine then return a.mine end
    return a.k < b.k
end

-- the roles a member shows: the party's role, or a lone lister's picks
local function RolesOf(p, solo)
    local role = Clean(p.assignedRole)
    if ROLE_RANK[role] then return { role }, role end
    local picks = solo and p.lfgRoles
    if not Readable(picks) then return {}, nil end
    local t = {}
    if Clean(picks.tank) then t[#t + 1] = "TANK" end
    if Clean(picks.healer) then t[#t + 1] = "HEALER" end
    if Clean(picks.dps) then t[#t + 1] = "DAMAGER" end
    return t, t[1]
end

-- one listing read now: { title, max, n, counts, rows }, nil when it can't be
-- read. It holds plain values, so it outlives the result id.
local function ReadListing(id, mine)
    id = Clean(id)
    if not id then return nil end
    local info = C_LFGList.GetSearchResultInfo(id)
    if not Readable(info) then return nil end
    local n = Clean(info.numMembers)
    if type(n) ~= "number" or n < 1 then return nil end
    local g = { n = n, rows = {} }
    local acts = info.activityIDs
    local act = Readable(acts) and Clean(acts[1])
    local ai = act and C_LFGList.GetActivityInfoTable(act)
    if Readable(ai) then
        g.title = Clean(ai.fullName)
        g.max = Clean(ai.maxNumPlayers)
    end
    -- not in the API documentation, but the Group Finder list reads it
    if C_LFGList.GetSearchResultMemberCounts then
        local c = C_LFGList.GetSearchResultMemberCounts(id)
        if Readable(c) then
            local t, h, d = Clean(c.TANK), Clean(c.HEALER), Clean(c.DAMAGER)
            if type(t) == "number" and type(h) == "number" and type(d) == "number" then
                g.counts = { TANK = t, HEALER = h, DAMAGER = d }
            end
        end
    end
    local solo = n == 1
    for k = 1, n do
        local p = C_LFGList.GetSearchResultPlayerInfo(id, k)
        if Readable(p) then
            local roles, role = RolesOf(p, solo)
            local class = Clean(p.classFilename)
            g.rows[#g.rows + 1] = {
                roles = roles, class = p.classFilename, name = p.name,
                className = p.className, level = p.level, zone = Clean(p.areaName),
                rank = ROLE_RANK[role] or 4, mine = class ~= nil and class == mine, k = k,
            }
        end
    end
    if #g.rows == 0 then return nil end
    table.sort(g.rows, ByRole)
    return g
end

local function HasMember(g, want)
    for _, r in ipairs(g.rows) do
        if Short(r.name) == want then return true end
    end
    return false
end

-- the listing the client holds now with this player in it: the groups we
-- applied to first, then every listing of the last search
local function FindLive(want)
    local mine = MyClass()
    if C_LFGList.GetApplications then
        for _, id in ipairs(C_LFGList.GetApplications() or {}) do
            local g = ReadListing(id, mine)
            if g and HasMember(g, want) then return g end
        end
    end
    local _, results = C_LFGList.GetSearchResults()
    if not Readable(results) then return nil end
    for _, id in ipairs(results) do
        local g = ReadListing(id, mine)
        if g and HasMember(g, want) then return g end
    end
end

-- a search came back: note its listings, as the next one replaces them
local function NoteSearch()
    local _, results = C_LFGList.GetSearchResults()
    if not Readable(results) then return end
    local mine, now = MyClass(), GetTime()
    for _, id in ipairs(results) do
        local g = ReadListing(id, mine)
        if g then
            g.t = now
            for _, r in ipairs(g.rows) do
                local key = Short(r.name)
                if key then
                    if not seen[key] then
                        if seenN >= SEEN_MAX then wipe(seen); seenN = 0 end
                        seenN = seenN + 1
                    end
                    seen[key] = g
                end
            end
        end
    end
end

-------------------------------------------------------------------------------
--  The inviter alone
-------------------------------------------------------------------------------
-- level / class the client knows for a player who is not in our group
local function GuildInfo(want)
    if not (IsInGuild and IsInGuild() and GetNumGuildMembers and GetGuildRosterInfo) then return end
    for i = 1, (GetNumGuildMembers() or 0) do
        local n, _, _, level, className, zone, _, _, _, _, classFile = GetGuildRosterInfo(i)
        if Short(n) == want then return level, className, classFile, zone end
    end
end

local function FriendInfo(name)
    local fi = C_FriendList.GetFriendInfo(name)
    if Readable(fi) then return fi.level, fi.className, fi.area end
end

local function InviterRow(name, guid)
    local row = { name = Short(name) or name, roles = {}, rank = 4, k = 1 }
    guid = Clean(guid)
    if guid then
        local className, classFile = GetPlayerInfoByGUID(guid)
        row.className, row.class = Clean(className), Clean(classFile)
        local gi = C_BattleNet and C_BattleNet.GetGameAccountInfoByGUID and C_BattleNet.GetGameAccountInfoByGUID(guid)
        if Readable(gi) then
            row.level = Clean(gi.characterLevel)
            row.zone = Clean(gi.areaName)
        end
    end
    -- no GUID, or a stranger to Battle.net: guild roster, then friend list
    if not row.level or not row.className then
        local level, className, classFile, zone = GuildInfo(Short(name))
        if not level then level, className, zone = FriendInfo(name) end
        row.level = row.level or Clean(level)
        row.className = row.className or Clean(className)
        row.class = row.class or Clean(classFile)
        row.zone = row.zone or Clean(zone)
    end
    if type(row.level) ~= "number" or row.level < 1 then row.level = nil end
    row.mine = row.class ~= nil and row.class == MyClass()
    return row
end

-- the answer came, or the invite went: back to chat output and no event
local function FinishWho()
    if not whoPending then return end
    whoPending = nil
    if evFrame then evFrame:UnregisterEvent("WHO_LIST_UPDATE") end
    C_FriendList.SetWhoToUi(false)
end

-------------------------------------------------------------------------------
--  Panel (the look of the LFG Reminder popup: EllesmereUIQoL_TeleportPrompt)
-------------------------------------------------------------------------------
local Lookup

local function MakeLabel(parent, size, r, g, b, a)
    local fs = parent:CreateFontString(nil, "OVERLAY")
    local flags = (EUI.GetFontOutlineFlag("extras")) or ""
    EUI.PrimeFontShadow(fs, flags == "")
    fs:SetFont((EUI.GetFontPath("extras")) or "Fonts\\FRIZQT__.TTF", size, flags)
    fs:SetTextColor(r or 1, g or 1, b or 1, a or 1)
    fs:SetWordWrap(false)
    return fs
end

local function SetValue(fs, v, r, g, b, a)
    if v == nil then fs:SetText(""); return end
    -- a secret value may only be passed to SetText
    fs:SetText(v)
    fs:SetTextColor(r or 1, g or 1, b or 1, a or 1)
end

-- where a member is, on hover (clean values only)
local tipOwner
local function RowEnter(self)
    local zone = self.zone
    if not zone then return end
    tipOwner = self
    EUI.ShowWidgetTooltip(self, zone)
end
-- only our own tooltip: leaving the panel never closes another one
local function RowLeave()
    if not tipOwner then return end
    tipOwner = nil
    EUI.HideWidgetTooltip()
end

local function NewRow(i)
    local f = panel.rows[i]
    if f then return f end
    f = CreateFrame("Frame", nil, panel)
    f:SetHeight(ROW_H)
    -- hover only: a click goes through to the Who button
    f:SetMouseClickEnabled(false)
    f:SetMouseMotionEnabled(true)
    f:SetScript("OnEnter", RowEnter)
    f:SetScript("OnLeave", RowLeave)
    -- your own class: an accent wash and an accent edge
    f.mark = f:CreateTexture(nil, "BACKGROUND")
    f.mark:SetAllPoints()
    f.edge = f:CreateTexture(nil, "BORDER")
    f.edge:SetPoint("TOPLEFT"); f.edge:SetPoint("BOTTOMLEFT")
    f.edge:SetWidth(2)
    f.hover = f:CreateTexture(nil, "HIGHLIGHT")
    f.hover:SetAllPoints()
    f.hover:SetColorTexture(1, 1, 1, 0.06)
    f.classIcon = f:CreateTexture(nil, "ARTWORK")
    f.classIcon:SetSize(ICON, ICON)
    f.classIcon:SetPoint("LEFT", f, "LEFT", PAD - 1, 0)
    f.icons = {}
    for k = 1, 3 do
        local t = f:CreateTexture(nil, "ARTWORK")
        t:SetSize(ICON, ICON)
        t:SetPoint("LEFT", f, "LEFT", PAD - 1 + ICON + 3 + (k - 1) * ICON, 0)
        f.icons[k] = t
    end
    f.name = MakeLabel(f, 11)
    f.name:SetJustifyH("LEFT")
    f.class = MakeLabel(f, 10)
    f.class:SetJustifyH("LEFT")
    f.class:SetWidth(CLASS_W)
    f.class:SetPoint("LEFT", f, "LEFT", PAD - 1 + INNER_W - LEVEL_W - CLASS_W, 0)
    f.level = MakeLabel(f, 10)
    f.level:SetJustifyH("RIGHT")
    f.level:SetWidth(LEVEL_W)
    f.level:SetPoint("RIGHT", f, "RIGHT", -(PAD - 1), 0)
    panel.rows[i] = f
    return f
end

-- a /who for the inviter, from a click on the panel's button
local function AskWho()
    local cur = current
    local full, short = cur and Clean(cur.name), cur and Short(cur.name)
    if not (full and short) or whoPending then return end
    whoPending = short
    evFrame:RegisterEvent("WHO_LIST_UPDATE")
    -- the answer comes to the event, not the chat window
    C_FriendList.SetWhoToUi(true)
    C_FriendList.SendWho('n-"' .. full .. '"')
    panel.who:Disable()
    panel.who.label:SetTextColor(1, 1, 1, 0.35)
end

local function GetPanel()
    if panel then return panel end
    panel = CreateFrame("Frame", nil, UIParent)
    panel:SetFrameStrata("DIALOG")
    panel:SetFrameLevel(50)
    panel:SetWidth(PANEL_W)
    panel:Hide()
    panel:SetScript("OnHide", function()
        FinishWho()
        current = nil
        RowLeave()
    end)
    panel.rows, panel.slots = {}, {}
    local bg = panel:CreateTexture(nil, "BACKGROUND", nil, 0)
    bg:SetAllPoints()
    bg:SetTexture(PANEL_BG)
    bg:SetTexCoord(0.25, 1, 0, 0.75)
    local overlay = panel:CreateTexture(nil, "BACKGROUND", nil, 1)
    overlay:SetAllPoints()
    overlay:SetColorTexture(0, 0, 0, 0.55)
    local PP = EUI.PP
    if PP and PP.CreateBorder then PP.CreateBorder(panel, 0.1, 0.1, 0.1, 1, 1, "OVERLAY", 7) end
    -- header: the activity, and its head count in the accent colour
    local hdr = panel:CreateTexture(nil, "BORDER")
    hdr:SetColorTexture(0, 0, 0, 0.25)
    hdr:SetPoint("TOPLEFT", 1, -1); hdr:SetPoint("TOPRIGHT", -1, -1); hdr:SetHeight(HEAD_H)
    panel.count = MakeLabel(panel, 11)
    panel.count:SetPoint("RIGHT", hdr, "RIGHT", -(PAD - 1), 0)
    panel.title = MakeLabel(panel, 11)
    panel.title:SetPoint("LEFT", hdr, "LEFT", PAD - 1, 0)
    panel.title:SetPoint("RIGHT", panel.count, "LEFT", -6, 0)
    panel.title:SetJustifyH("LEFT")
    panel.line = MakeLabel(panel, 10, 0.8, 0.8, 0.8)
    panel.line:SetJustifyH("LEFT")
    panel.age = MakeLabel(panel, 10, 0.6, 0.6, 0.6)
    panel.age:SetJustifyH("RIGHT")
    panel.more = MakeLabel(panel, 10, 0.6, 0.6, 0.6)
    -- the Who button, where the lone inviter's level goes (the look of the
    -- LFG Reminder's teleport button)
    local who = CreateFrame("Button", nil, panel)
    who:SetFrameLevel(panel:GetFrameLevel() + 5)  -- over the rows
    who:SetSize(40, ROW_H - 4)
    local wbg = who:CreateTexture(nil, "BACKGROUND")
    wbg:SetAllPoints()
    wbg:SetColorTexture(0.044, 0.034, 0.026, 0.9)
    if PP and PP.CreateBorder then PP.CreateBorder(who, 0, 0, 0, 1, 1, "OVERLAY", 7) end
    local hover = who:CreateTexture(nil, "HIGHLIGHT")
    hover:SetAllPoints()
    hover:SetColorTexture(1, 1, 1, 0.12)
    who.label = MakeLabel(who, 10, 1, 1, 1, 0.85)
    who.label:SetPoint("CENTER")
    who.label:SetText(WHO)
    who:SetScript("OnClick", AskWho)
    who:Hide()
    panel.who = who
    return panel
end

-- the group's places as the Group Finder list draws them: each filled role,
-- then the free places; the game's count line instead for a raid
local function PaintPlaces(p, view, y)
    local counts, max, n = view.counts, view.max, view.n
    for _, t in ipairs(p.slots) do t:Hide() end
    p.line:Hide()
    if not counts then return false end
    if type(max) == "number" and max >= n and max <= MAX_SLOTS then
        local i = 0
        local function Put(atlas)
            i = i + 1
            local t = p.slots[i]
            if not t then
                t = p:CreateTexture(nil, "ARTWORK")
                t:SetSize(SLOT, SLOT)
                p.slots[i] = t
            end
            t:SetAtlas(atlas, false)
            t:ClearAllPoints()
            t:SetPoint("LEFT", p, "TOPLEFT", PAD - 2 + (i - 1) * (SLOT + 1), y - LINE_H / 2)
            t:Show()
        end
        for _, role in ipairs(ROLE_ORDER) do
            for _ = 1, counts[role] do
                if i < max then Put(SLOT_ATLAS[role]) end
            end
        end
        while i < max do Put(EMPTY_ATLAS) end
    else
        p.line:ClearAllPoints()
        p.line:SetPoint("LEFT", p, "TOPLEFT", PAD - 1, y - LINE_H / 2)
        p.line:SetFormattedText(LFG_LIST_TOOLTIP_MEMBERS, n, counts.TANK, counts.HEALER, counts.DAMAGER)
        p.line:Show()
    end
    return true
end

-- view: { title, rows, n, counts, max, age, who }; row values may be secret
local function Show(anchor, kind, view)
    if not enabled or not anchor then return end
    local rows = view.rows
    if #rows == 0 then return end
    local p = GetPanel()
    p.owner, p.kind = anchor, kind
    local ar, ag, ab = EUI.GetAccentColor()
    p.title:SetText(view.title)
    if type(view.max) == "number" and view.max > 0 then
        p.count:SetFormattedText("%d/%d", view.n, view.max)
        p.count:SetTextColor(ar, ag, ab, 1)
    else
        p.count:SetText("")
    end
    local y = -(HEAD_H + 2)
    -- the places, and how long ago a remembered listing was seen
    local places = PaintPlaces(p, view, y)
    if view.age then
        p.age:ClearAllPoints()
        p.age:SetPoint("RIGHT", p, "TOPRIGHT", -(PAD - 1), y - LINE_H / 2)
        if view.age < 60 then
            p.age:SetText(EllesmereUI.L("Seen just now"))
        else
            p.age:SetText(EllesmereUI.Lf("Seen %d min ago", math.floor(view.age / 60)))
        end
        p.age:Show()
    else
        p.age:Hide()
    end
    if places or view.age then y = y - LINE_H end
    local shown = math.min(#rows, MAX_ROWS)
    local most = 1
    for i = 1, shown do most = math.max(most, #rows[i].roles) end
    local nameX = PAD - 1 + ICON + 3 + most * ICON + 4
    local nameW = INNER_W - (nameX - PAD + 1) - CLASS_W - LEVEL_W - 4
    for i = 1, shown do
        local r, row = rows[i], NewRow(i)
        local ry = y - (i - 1) * ROW_H
        row:ClearAllPoints()
        row:SetPoint("TOPLEFT", p, "TOPLEFT", 1, ry)
        row:SetPoint("TOPRIGHT", p, "TOPRIGHT", -1, ry)
        local class = Clean(r.class)
        local color = class and RAID_CLASS_COLORS[class]
        local cr, cg, cb = 1, 1, 1
        if color then cr, cg, cb = color.r, color.g, color.b end
        if r.mine then
            row.mark:SetColorTexture(ar, ag, ab, 0.14)
            row.edge:SetColorTexture(ar, ag, ab, 1)
            row.mark:Show(); row.edge:Show()
        else
            row.mark:Hide(); row.edge:Hide()
        end
        local coords = class and EUI.CLASS_ICON_SPRITE_COORDS[class]
        if coords then
            row.classIcon:SetTexture(CLASS_ICONS)
            row.classIcon:SetTexCoord(coords[1], coords[2], coords[3], coords[4])
            row.classIcon:Show()
        else
            row.classIcon:Hide()
        end
        for k = 1, 3 do
            local role = r.roles[k]
            if role then row.icons[k]:SetAtlas(ROLE_ATLAS[role], false); row.icons[k]:Show()
            else row.icons[k]:Hide() end
        end
        row.name:ClearAllPoints()
        row.name:SetPoint("LEFT", row, "LEFT", nameX, 0)
        row.name:SetWidth(nameW)
        SetValue(row.name, r.name, cr, cg, cb)
        SetValue(row.class, r.className, cr, cg, cb, 0.8)
        SetValue(row.level, r.level, 0.8, 0.8, 0.8)
        row.zone = r.zone
        row:Show()
    end
    for i = shown + 1, #p.rows do p.rows[i]:Hide() end
    y = y - shown * ROW_H
    -- the Who button stands where the lone inviter's level goes
    if view.who then
        p.who:ClearAllPoints()
        p.who:SetPoint("RIGHT", p.rows[1], "RIGHT", -(PAD - 2), 0)
        p.who:SetEnabled(not whoPending)
        p.who.label:SetTextColor(1, 1, 1, whoPending and 0.35 or 0.85)
        p.who:Show()
    else
        p.who:Hide()
    end
    local total = #rows
    if total > shown then
        p.more:ClearAllPoints()
        p.more:SetPoint("TOP", p, "TOP", 0, y - 2)
        p.more:SetFormattedText("+%d", total - shown)
        p.more:Show()
        y = y - ROW_H
    else
        p.more:Hide()
    end
    local h = -y + PAD - 2
    p:SetHeight(h)
    p:SetScale((anchor:GetEffectiveScale() or 1) / (UIParent:GetEffectiveScale() or 1))
    p:ClearAllPoints()
    local bottom = anchor:GetBottom()
    if bottom and bottom * (anchor:GetEffectiveScale() or 1) < (h + 12) * p:GetEffectiveScale() then
        p:SetPoint("BOTTOM", anchor, "TOP", 0, 4)
    else
        p:SetPoint("TOP", anchor, "BOTTOM", 0, -4)
    end
    p:Show()
end

local hookedFrames = setmetatable({}, { __mode = "k" })
local function FollowHide(frame)
    if hookedFrames[frame] or not frame.HookScript then return end
    hookedFrames[frame] = true
    frame:HookScript("OnHide", function(self)
        if panel and panel.owner == self then panel:Hide() end
    end)
end

local function GroupView(g, age)
    return { title = g.title or EllesmereUI.L("Group members"), rows = g.rows, n = g.n, counts = g.counts, max = g.max, age = age }
end

-- retail's premade invite: the group that accepted us
local function ShowForResult(dialog, resultID)
    if not (enabled and dialog and resultID) then return end
    local g = ReadListing(resultID, MyClass())
    if not g then return end
    FollowHide(dialog)
    Show(dialog, "list", GroupView(g))
end

-- the invite's group: held now, else seen this session, else the inviter alone
function Lookup()
    local cur = current
    if not (enabled and cur) then return end
    local want = Short(cur.name)
    local g = want and FindLive(want)
    local age
    if not g and want then
        g = seen[want]
        if g then age = GetTime() - g.t end
    end
    if g then
        Show(cur.anchor, "invite", GroupView(g, age))
        return
    end
    local row = cur.row
    if not row then
        row = InviterRow(cur.name, cur.guid)
        cur.row = row
    end
    Show(cur.anchor, "invite", { title = EllesmereUI.L("Invited by"), rows = { row }, who = not row.level and not row.asked })
end

local function ShowForInvite(name, guid)
    if not enabled or not Clean(name) then return end
    local anchor = LFGInvitePopup and LFGInvitePopup:IsShown() and LFGInvitePopup
    if not anchor then
        local pop = StaticPopup_FindVisible("PARTY_INVITE")
        if pop and pop:IsShown() then anchor = pop end
    end
    if not anchor then return end
    FollowHide(anchor)
    FinishWho()
    current = { anchor = anchor, name = name, guid = guid }
    Lookup()
end

-- the /who answer for the inviter: fill what the row was missing
local function OnWho()
    local want = whoPending
    if not want then return end
    local found
    for i = 1, (C_FriendList.GetNumWhoResults() or 0) do
        local w = C_FriendList.GetWhoInfo(i)
        if Readable(w) and Short(w.fullName) == want then found = w; break end
    end
    FinishWho()
    local cur = current
    local row = cur and cur.row
    if not row then return end
    row.asked = true
    if found then
        local level = Clean(found.level)
        if type(level) == "number" and level > 0 then row.level = level end
        row.className = row.className or Clean(found.classStr)
        row.class = row.class or Clean(found.filename)
        row.zone = row.zone or Clean(found.area)
        row.mine = row.class ~= nil and row.class == MyClass()
    end
    Lookup()
end

-------------------------------------------------------------------------------
--  Events
-------------------------------------------------------------------------------
local function OnEvent(_, event, ...)
    if event == "PARTY_INVITE_REQUEST" then
        -- the GUID is the one "Player-" string among the arguments (its place
        -- differs between clients)
        local name, guid = Clean((...)), nil
        for i = 1, select("#", ...) do
            local v = Clean((select(i, ...)))
            if type(v) == "string" and v:find("^Player%-") then guid = v end
        end
        -- after Blizzard's own handler has put its window up
        C_Timer.After(0, function() ShowForInvite(name, guid) end)
    elseif event == "PARTY_INVITE_CANCEL" then
        if panel and panel.kind == "invite" then panel:Hide() end
    elseif event == "LFG_LIST_SEARCH_RESULTS_RECEIVED" then
        NoteSearch()
        if current and panel and panel:IsShown() and panel.kind == "invite" then Lookup() end
    elseif event == "WHO_LIST_UPDATE" then
        OnWho()
    end
end

-- Login, option changes and profile swaps share this path.
function EUI._applyInviteDetails()
    enabled = EUI.QoLExtrasGet("inviteDetails") == true
    if enabled and not wired then
        wired = true
        evFrame = CreateFrame("Frame")
        evFrame:SetScript("OnEvent", OnEvent)
    end
    if not evFrame then return end
    if enabled then
        evFrame:RegisterEvent("PARTY_INVITE_REQUEST")
        evFrame:RegisterEvent("PARTY_INVITE_CANCEL")
        evFrame:RegisterEvent("LFG_LIST_SEARCH_RESULTS_RECEIVED")
        if not hooked then
            hooked = true
            -- retail's premade invite; that addon does not load on WoW Forever
            EventUtil.ContinueOnAddOnLoaded("Blizzard_GroupFinder", function()
                if not LFGListInviteDialog_Show then return end
                hooksecurefunc("LFGListInviteDialog_Show", function(dialog, resultID)
                    if enabled then ShowForResult(dialog, resultID) end
                end)
            end)
        end
    else
        FinishWho()
        evFrame:UnregisterAllEvents()
        wipe(seen); seenN = 0
        current = nil
        if panel then panel:Hide() end
    end
end

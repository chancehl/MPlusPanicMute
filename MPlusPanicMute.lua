local addonName, ns = ...
local addon = {}

-- Binding labels (shown in the in-game keybinds menu).
BINDING_HEADER_MPLUSPANICMUTE = "M+ Panic Mute"

-- Binding actions offered on the options page, in display order. Each must match
-- a <Binding name="..."> in Bindings.xml. Players' saved keys are stored under
-- these names, so renaming one unbinds it for everybody.
local BINDING_ACTIONS = {
  "Mute current party",
  "Clear party mutes",
  "Clear entire ignore list",
}

local playerFullName
local db
local muteButton
local pendingMute
local pendingMuteId = 0

local function formatName(name, realm)
  if not name then
    return nil
  end

  if not realm or realm == "" then
    realm = GetNormalizedRealmName() or ""
  end

  if realm ~= "" then
    return string.format("%s-%s", name, realm)
  end

  return name
end

function addon:Print(msg)
  DEFAULT_CHAT_FRAME:AddMessage(string.format("|cff00d8ffM+ Mute:|r %s", msg))
end

function addon:GetFullUnitName(unit)
  local name, realm = UnitFullName(unit)
  return formatName(name, realm)
end

local function normalize(name)
  return name and string.lower(name) or nil
end

local function shortName(fullName)
  return fullName and fullName:match("^[^-]+") or nil
end

-- Reduce a name to one comparable "name-realm" spelling.
--
-- The two sources disagree about how to spell the same player: unit APIs
-- always give a realm, while the ignore list drops it for same-realm players,
-- so ignoring "Bob-Illidan" reads back as plain "Bob". Filling the player's
-- own realm in for a bare name makes both spellings meet in the middle.
--
-- Matching on the bare name instead would also collapse distinct players --
-- an ignored "Bob-Area52" would make "Bob-Stormrage" look ignored, and that
-- party member would silently escape being muted.
local function canonicalName(name)
  if not name then
    return nil
  end

  local realm = name:match("^[^-]+-(.+)$")
  return normalize(formatName(shortName(name), realm))
end

function addon:EnsureDB()
  if not MPlusPanicMuteDB then
    MPlusPanicMuteDB = {}
  end

  if not MPlusPanicMuteDB.trackedIgnores then
    MPlusPanicMuteDB.trackedIgnores = {}
  end

  db = MPlusPanicMuteDB
end

function addon:TrackIgnored(fullName)
  if not db then
    return
  end

  local key = canonicalName(fullName)
  if key then
    db.trackedIgnores[key] = { name = fullName, addedAt = time() }
  end
end

function addon:ForgetTracked(fullName)
  if not db then
    return
  end

  -- canonicalName absorbs the ignore list's bare same-realm spelling, so one
  -- lookup covers both "Bob" and "Bob-Illidan".
  local key = canonicalName(fullName)
  if not key then
    return
  end

  if db.trackedIgnores[key] then
    db.trackedIgnores[key] = nil
    return
  end

  -- Entries saved by an older version may be keyed differently; fall back to
  -- comparing the stored names themselves.
  for k, info in pairs(db.trackedIgnores) do
    if canonicalName(info.name) == key then
      db.trackedIgnores[k] = nil
      return
    end
  end
end

function addon:GetTrackedNamesSet()
  local set = {}

  if not db or not db.trackedIgnores then
    return set
  end

  for _, info in pairs(db.trackedIgnores) do
    local key = canonicalName(info.name)
    if key then
      set[key] = info.name
    end
  end

  return set
end

function addon:BuildIgnoreSet()
  local set = {}
  for _, name in ipairs(self:GetIgnoreList()) do
    local key = canonicalName(name)
    if key then
      set[key] = name
    end
  end

  return set
end

function addon:IsIgnoredName(fullName, ignoreSet)
  local key = canonicalName(fullName)
  if not key then
    return false
  end

  ignoreSet = ignoreSet or self:BuildIgnoreSet()

  return ignoreSet[key] or false
end

function addon:GetIgnoreList()
  local ignores = {}
  local num = C_FriendList.GetNumIgnores() or 0
  local getIgnoreName = C_FriendList.GetIgnoreName or GetIgnoreName

  for i = 1, num do
    local name = getIgnoreName(i)
    if name then
      table.insert(ignores, name)
    end
  end

  return ignores
end

function addon:ClearIgnores(opts)
  local onlyTracked = opts and opts.onlyTracked
  local names = self:GetIgnoreList()

  if #names == 0 then
    self:Print("Ignore list is already empty.")
    return
  end

  local tracked = self:GetTrackedNamesSet()
  local removed, skipped = {}, {}

  for _, name in ipairs(names) do
    local key = canonicalName(name)
    if not onlyTracked or (key and tracked[key]) then
      C_FriendList.DelIgnore(name)
      self:ForgetTracked(name)
      table.insert(removed, name)
    else
      table.insert(skipped, name)
    end
  end

  if #removed == 0 then
    self:Print(onlyTracked and "No tracked ignores to clear." or "Unable to clear ignores.")
    return
  end

  local parts = { string.format("Cleared %d ignore(s).", #removed) }
  if onlyTracked and #skipped > 0 then
    table.insert(parts, string.format("Skipped %d untracked.", #skipped))
  end

  self:Print(table.concat(parts, " "))
end

function addon:ClearPartyIgnores()
  if not IsInGroup() or IsInRaid() then
    self:Print("You are not in a party. Nothing to clear.")
    return
  end

  local units = self:CollectGroupUnits()
  if #units == 0 then
    self:Print("No party members found to clear.")
    return
  end

  local partySet = {}
  for _, unit in ipairs(units) do
    local key = canonicalName(self:GetFullUnitName(unit))
    if key then
      partySet[key] = true
    end
  end

  local tracked = self:GetTrackedNamesSet()
  local removed = {}

  for _, name in ipairs(self:GetIgnoreList()) do
    local key = canonicalName(name)
    if key and partySet[key] and tracked[key] then
      C_FriendList.DelIgnore(name)
      self:ForgetTracked(name)
      table.insert(removed, name)
    end
  end

  if #removed == 0 then
    self:Print("No tracked party ignores to clear.")
    return
  end

  self:Print(string.format("Cleared %d party ignore(s).", #removed))
end

function addon:IsEligibleMythicParty()
  if not IsInGroup() or IsInRaid() then
    return false
  end

  local num = GetNumGroupMembers() or 0
  return num > 1 and num <= 5
end

function addon:UpdateMuteButtonState()
  if not muteButton then
    return
  end

  local enabled = self:IsEligibleMythicParty()
  muteButton:SetEnabled(enabled)

  if enabled then
    muteButton:EnableMouse(true)
    muteButton:SetAlpha(1)
  else
    muteButton:EnableMouse(false)
    muteButton:SetAlpha(0.5)
  end
end

function addon:CollectGroupUnits()
  local units = {}

  if IsInRaid() then
    for i = 1, 40 do
      local unit = string.format("raid%d", i)
      if UnitExists(unit) then
        table.insert(units, unit)
      end
    end
  elseif IsInGroup() then
    for i = 1, 4 do
      local unit = string.format("party%d", i)
      if UnitExists(unit) then
        table.insert(units, unit)
      end
    end
  end

  return units
end

function addon:ReportMuteResults(requested, already)
  local ignoreSet = self:BuildIgnoreSet()
  local added, failed = {}, {}

  for _, fullName in ipairs(requested) do
    if self:IsIgnoredName(fullName, ignoreSet) then
      table.insert(added, fullName)
      self:TrackIgnored(fullName)
    else
      table.insert(failed, fullName)
    end
  end

  if #added == 0 and #already == 0 and #failed == 0 then
    self:Print("No one else is in your party to mute.")
    return
  end

  local parts = {}
  if #added > 0 then
    table.insert(parts, string.format("Muted: %s", table.concat(added, ", ")))
  end
  if #already > 0 then
    table.insert(parts, string.format("Already ignored: %s", table.concat(already, ", ")))
  end
  if #failed > 0 then
    table.insert(parts, string.format("Failed: %s", table.concat(failed, ", ")))
  end

  self:Print(table.concat(parts, " | "))
end

function addon:FlushMuteReport()
  if not pendingMute then
    return
  end

  local requested = pendingMute.requested or {}
  local already = pendingMute.already or {}
  pendingMute = nil

  self:ReportMuteResults(requested, already)
end

function addon:MuteGroup()
  if not IsInGroup() then
    self:Print("You are not in a party. Nothing to mute.")
    return
  end

  if not self:IsEligibleMythicParty() then
    self:Print("Mute is limited to 5-player (Mythic+) parties.")
    return
  end

  local units = self:CollectGroupUnits()
  if #units == 0 then
    self:Print("No party members found to mute.")
    return
  end

  local already, requested = {}, {}
  local ignoreSet = self:BuildIgnoreSet()

  for _, unit in ipairs(units) do
    local fullName = self:GetFullUnitName(unit)

    -- Use UnitIsUnit to guard against a nil or stale playerFullName.
    if fullName and not UnitIsUnit(unit, "player") then
      if self:IsIgnoredName(fullName, ignoreSet) then
        table.insert(already, fullName)
      else
        table.insert(requested, fullName)
      end
    end
  end

  if #requested > 0 then
    local MAX_IGNORES = 50
    local currentCount = C_FriendList.GetNumIgnores() or 0
    local slotsAvailable = MAX_IGNORES - currentCount

    if slotsAvailable <= 0 then
      self:Print(string.format("Ignore list is full (%d/%d). Cannot mute party.", currentCount, MAX_IGNORES))
      return
    end

    if #requested > slotsAvailable then
      self:Print(string.format("Ignore list almost full (%d/%d slots used). Only %d of %d can be muted.", currentCount, MAX_IGNORES, slotsAvailable, #requested))
      while #requested > slotsAvailable do
        table.remove(requested)
      end
    end

    for _, fullName in ipairs(requested) do
      C_FriendList.AddIgnore(fullName)
    end

    pendingMuteId = pendingMuteId + 1
    local currentId = pendingMuteId
    pendingMute = { id = currentId, requested = requested, already = already }
    C_Timer.After(1.0, function()
      if pendingMute and pendingMute.id == currentId then
        addon:FlushMuteReport()
      end
    end)
  else
    self:ReportMuteResults(requested, already)
  end
end

function addon:BuildFrame()
  if self.frame then
    return
  end

  local f = CreateFrame("Frame", "MPlusPanicMuteFrame", UIParent, "BasicFrameTemplateWithInset")
  f:SetSize(260, 180)
  f:SetPoint("CENTER")
  f:Hide()

  f.title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  f.title:SetPoint("LEFT", f.TitleBg, "LEFT", 5, 0)
  f.title:SetText("M+ Panic Mute")

  local button = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  button:SetSize(190, 26)
  button:SetPoint("TOP", f, "TOP", 0, -36)
  button:SetText("Mute current group")
  button:SetScript("OnClick", function()
    addon:MuteGroup()
  end)
  muteButton = button

  local clearTrackedBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  clearTrackedBtn:SetSize(190, 22)
  clearTrackedBtn:SetPoint("TOP", button, "BOTTOM", 0, -10)
  clearTrackedBtn:SetText("Clear addon ignores")
  clearTrackedBtn:SetScript("OnClick", function()
    addon:ClearIgnores({ onlyTracked = true })
  end)

  local clearAllBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
  clearAllBtn:SetSize(190, 22)
  clearAllBtn:SetPoint("TOP", clearTrackedBtn, "BOTTOM", 0, -6)
  clearAllBtn:SetText("Clear all ignores")
  clearAllBtn:SetScript("OnClick", function()
    addon:ClearIgnores({ onlyTracked = false })
  end)

  local label = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  label:SetPoint("TOP", clearAllBtn, "BOTTOM", 0, -10)
  label:SetText("Slash: /mplusmute · /mplusclear (clears all tracked)\nKeybinds: Options → AddOns → M+ Panic Mute\n\"Clear party mutes\" keybind: current party only")

  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)

  self.frame = f
  self:UpdateMuteButtonState()
end

function addon:ToggleFrame()
  if not self.frame then
    self:BuildFrame()
  end

  if self.frame:IsShown() then
    self.frame:Hide()
  else
    self.frame:Show()
    self:UpdateMuteButtonState()
  end
end

-- Add a page under Options > AddOns with a key-binding row per action. The rows
-- are the game's own, so capturing keys, conflict warnings and saving all behave
-- as they do in the Keybindings menu.
function addon:RegisterOptions()
  if self.optionsCategory then
    return
  end

  local category, layout = Settings.RegisterVerticalLayoutCategory("M+ Panic Mute")

  for _, action in ipairs(BINDING_ACTIONS) do
    local bindingIndex = C_KeyBindings.GetBindingIndex(action)
    if bindingIndex then
      layout:AddInitializer(CreateKeybindingEntryInitializer(bindingIndex, true))
    end
  end

  Settings.RegisterAddOnCategory(category)
  self.optionsCategory = category
end

-- Global function used by the keybinding.
function MPlusPanicMute_MuteGroup()
  addon:MuteGroup()
end

-- Global function used by the keybinding.
function MPlusPanicMute_ClearPartyMutes()
  addon:ClearPartyIgnores()
end

-- Global function used by the keybinding.
function MPlusPanicMute_ClearAllIgnores()
  addon:ClearIgnores({ onlyTracked = false })
end

-- Initialize player name on login to avoid nils before the player is fully loaded.
local loginFrame = CreateFrame("Frame")
loginFrame:RegisterEvent("PLAYER_LOGIN")
loginFrame:RegisterEvent("GROUP_ROSTER_UPDATE")
loginFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
loginFrame:RegisterEvent("FRIENDLIST_UPDATE")
loginFrame:SetScript("OnEvent", function(_, event)
  if event == "FRIENDLIST_UPDATE" then
    if pendingMute then
      -- Only flush once every requested ignore has been confirmed. FRIENDLIST_UPDATE
      -- fires once per operation (and for unrelated social events), so flushing on
      -- the first fire would misreport the remaining ignores as failed.
      local ignoreSet = addon:BuildIgnoreSet()
      local allConfirmed = true
      for _, name in ipairs(pendingMute.requested) do
        if not addon:IsIgnoredName(name, ignoreSet) then
          allConfirmed = false
          break
        end
      end
      if allConfirmed then
        addon:FlushMuteReport()
      end
    end
    return
  end

  addon:EnsureDB()
  playerFullName = addon:GetFullUnitName("player")
  addon:BuildFrame()
  addon:RegisterOptions()
  addon:UpdateMuteButtonState()
end)

-- Slash commands to show the panic button frame.
SLASH_MPLUSMUTE1 = "/mplusmute"
SLASH_MPLUSMUTE2 = "/mppm"
SlashCmdList.MPLUSMUTE = function()
  addon:ToggleFrame()
end

-- Slash command to clear only tracked ignores.
SLASH_MPLUSCLEARMUTE1 = "/mplusclear"
SlashCmdList.MPLUSCLEARMUTE = function()
  addon:ClearIgnores({ onlyTracked = true })
end

-- Expose internals to the test suite in spec/. The client passes a private
-- table as the second vararg that only this addon's files can see, so nothing
-- here leaks into the global namespace in-game.
if ns then
  ns.addon = addon
  ns.internals = {
    formatName = formatName,
    normalize = normalize,
    shortName = shortName,
    canonicalName = canonicalName,
  }
end

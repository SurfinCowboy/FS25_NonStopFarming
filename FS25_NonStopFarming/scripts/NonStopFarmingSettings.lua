--
-- NonStopBalerSettings
--
-- Puts the mod's options on the game's own settings page, under
-- ESC > Settings > General, so the modSettings XML never has to be edited.
--
-- HOW THIS WORKS
--
-- Same technique as FarmIndexGameSettings, and for the same reason: there is no
-- "register a mod setting" API, and InGameMenuSettingsFrame is one of the classes
-- missing from the decompiled scripts. The settings page is a layout full of rows,
-- and GuiElement:clone() copies one. So we find a row of the right type, clone it,
-- point its callback at us, and drop the copy back into the layout.
--
-- The three traps carried over from FarmIndex, all still true here:
--   1. Cloned elements need FRESH focus ids, or keyboard nav breaks page-wide.
--   2. Controls must be handed to the FocusManager when the GUI is shown.
--   3. Values must be pushed in on onFrameOpen; the page never asks for them.
--
-- Load order matters: this file must come AFTER NonStopBaler.lua in modDesc, since
-- it calls into NonStopBaler for load/save/apply.
--

NonStopBalerSettings = {}

NonStopBalerSettings.CONTROLS = {}

local function log(msg)
    print("[NonStopBaler] " .. tostring(msg))
end

-- Routine confirmation, silent unless debugLogging is on. Anything that means the page is
-- BROKEN keeps using log() -- a settings row that silently failed to appear is exactly the
-- kind of thing that must not be hidden behind a debug flag.
local function debugLog(msg)
    if NonStopBaler ~= nil and NonStopBaler.debugLog ~= nil then
        NonStopBaler.debugLog("%s", tostring(msg))
    end
end

local function tryCall(obj, methodName, ...)
    if obj == nil then
        return nil
    end
    local fn = obj[methodName]
    if type(fn) ~= "function" then
        return nil
    end
    local ok, result = pcall(fn, obj, ...)
    return ok and result or nil
end

-- Build the value lists once. Each entry is {value, label}.
local function buildPercentChoices(from, to, step)
    local choices = {}
    local v = from
    while v <= to + 0.0001 do
        table.insert(choices, { value = v, label = string.format("%d %%", math.floor(v * 100 + 0.5)) })
        v = v + step
    end
    return choices
end

local function buildMsChoices(from, to, step)
    local choices = {}
    for v = from, to, step do
        table.insert(choices, { value = v, label = string.format("%.1f s", v / 1000) })
    end
    return choices
end

-- Pre-chamber size, in fractions of one bale. Goes past 100% deliberately: machines with
-- a long eject cycle (cotton module builders) need more than a bale of buffer to cover it.
local function buildCapacityChoices()
    local choices = buildPercentChoices(0.10, 1.00, 0.05)
    for _, v in ipairs({1.25, 1.50, 1.75, 2.00, 2.50, 3.00}) do
        table.insert(choices, { value = v, label = string.format("%d %%", math.floor(v * 100 + 0.5)) })
    end
    return choices
end

local BOOLEAN_OPTIONS = {
    {
        id      = "nsb_wrapper",
        key     = "applyToWrapperBalers",
        title   = "Include baler-wrapper combos",
        tooltip = "Fit a pre-chamber to wrapper combos too. The pickup still pauses while a finished bale waits for the wrapper.",
    },
    {
        id      = "nsb_fillMain",
        key     = "fillMainUnitAfterOverload",
        title   = "Feed chamber directly when clear",
        tooltip = "Once the pre-chamber has emptied, send crop straight to the bale chamber. Smoother, slightly less realistic.",
    },
    {
        id      = "nsb_early",
        key     = "earlyUnload",
        title   = "Unload part-formed bales",
        tooltip = "Let any baler eject a bale before it is full, not just the few whose XML allows it. Stands down automatically whenever a finished bale is waiting, so wrapper handoffs are untouched.",
    },
    {
        id      = "nsf_directSeed",
        key     = "directSeedingAll",
        title   = "Direct seeding on all seeders",
        tooltip = "Every seeder sows straight into stubble, like a direct seeder. Seeders that are already direct seeders are not changed. Off puts every seeder back to normal.",
    },
    {
        id      = "nsf_banana",
        key     = "bananasStayRipe",
        title   = "Bananas stay ripe (seasons off)",
        tooltip = "With seasonal growth off, ripe bananas wait to be picked instead of withering, like coffee and grapes. Needs the Beans and Alpacas DLC. No effect with seasonal growth on.",
    },
    {
        id      = "nsf_rain",
        key     = "harvestInRain",
        title   = "Harvest in rain",
        tooltip = "Combines harvest in rain without losing half the yield, and the rain warning goes away. Machines already built to harvest in rain are not changed. Off puts every combine back to normal.",
    },
    {
        id      = "nsb_debug",
        key     = "debugLogging",
        title   = "Debug",
        tooltip = "Log routine activity for troubleshooting. Warnings and errors always appear regardless.",
    },
    -- No "Show pre-chamber on HUD" row. The HUD merges fill bars by crop
    -- (ControlBarDisplay.lua:624-627), so the option could never do anything except
    -- corrupt the bale progress bar next to it. See the note in NonStopBaler.lua.
}

-- The one list row: straw drop delay (NonStopCombine.lua). Shown right after the row named
-- in afterId. Its value is synced, but it is not an On/Off value, so refresh() locks it for
-- players who may not edit on its own branch.
local STRAW_OPTION = {
    id      = "nsf_strawDelay",
    key     = "strawDropDelay",
    afterId = "nsf_rain",
    title   = "Straw drop delay",
    tooltip = "How soon after cutting the combine starts dropping straw. Game's own keeps each combine's own time (3 to 5 s on base-game combines); the other choices only make it faster, never slower. A change waits until the combine has dropped the straw it is carrying.",
}

--- "Game's own" (-1), then 0.5 s to 4.5 s in steps of 0.5 s: 10 entries. The numbers come
-- from NonStopBaler.lua, which also checks values read from the file and the network.
local function buildStrawChoices()
    local choices = { { value = -1, label = "Game's own" } }
    local from = NonStopBaler.STRAW_DROP_DELAY_MIN or 0.5
    local to = NonStopBaler.STRAW_DROP_DELAY_MAX or 4.5
    local step = NonStopBaler.STRAW_DROP_DELAY_STEP or 0.5
    local count = math.floor((to - from) / step + 0.5)
    for i = 0, count do
        local v = from + i * step
        table.insert(choices, { value = v, label = string.format("%.1f s", v) })
    end
    return choices
end

local STRAW_CHOICES = buildStrawChoices()

--- The list position of a straw delay value; 1 (Game's own) if it is not in the list.
local function strawStateFor(value)
    if type(value) == "number" then
        for i, choice in ipairs(STRAW_CHOICES) do
            if math.abs(choice.value - value) < 0.01 then
                return i
            end
        end
    end
    return 1
end
--------------------------------------------------------------------------------
-- Cloning helpers
--------------------------------------------------------------------------------

--- Give a cloned element tree brand new focus ids.
local function updateFocusIds(element)
    if element == nil then
        return
    end

    element.focusId = FocusManager:serveAutoFocusId()

    for _, child in pairs(element.elements) do
        updateFocusIds(child)
    end
end

local function isa(element, class)
    if type(element) ~= "table" or type(element.isa) ~= "function" or class == nil then
        return false
    end
    local ok, result = pcall(element.isa, element, class)
    return ok and result == true
end

--- A boolean row to clone. Any CheckedOptionElement row will do.
local function findBooleanTemplate(settingsPage, settingsLayout)
    if type(settingsLayout.elements) == "table" then
        for _, box in ipairs(settingsLayout.elements) do
            if type(box) == "table" and type(box.elements) == "table"
                and isa(box.elements[1], CheckedOptionElement) then
                return box
            end
        end
    end

    return settingsPage.checkWoodHarvesterAutoCutBox
end

--- Put a heading above our options.
local function addSectionHeader(settingsPage, settingsLayout, title)
    if type(settingsLayout.elements) == "table" then
        for _, element in ipairs(settingsLayout.elements) do
            if type(element) == "table" and element.name == "sectionHeader" then
                local clone = element:clone(settingsLayout)
                if clone ~= nil then
                    tryCall(clone, "setText", title)
                    clone.focusId = FocusManager:serveAutoFocusId()
                    table.insert(settingsPage.controlsList, clone)
                    return clone
                end
            end
        end
    end

    if TextElement == nil then
        return nil
    end

    local header = TextElement.new()
    header:applyProfile("fs25_settingsSectionHeader", true)
    tryCall(header, "setText", title)
    header.name = "sectionHeader"
    settingsLayout:addElement(header)

    return header
end

local function finishRow(settingsPage, settingsLayout, box, control, option, callbackName)
    box.id = option.id .. "box"

    control.target = NonStopBalerSettings
    control.id = option.id
    control:setCallback("onClickCallback", callbackName)
    control:setDisabled(false)

    -- elements[1] of the control is its tooltip; elements[2] of the box is the
    -- row title. Both come from the row that was cloned.
    if control.elements[1] ~= nil then
        tryCall(control.elements[1], "setText", option.tooltip)
    end
    if box.elements[2] ~= nil then
        tryCall(box.elements[2], "setText", option.title)
    end

    updateFocusIds(box)
    table.insert(settingsPage.controlsList, box)
end

local function addBooleanOption(settingsPage, settingsLayout, option)
    local original = findBooleanTemplate(settingsPage, settingsLayout)
    if original == nil then
        log("WARNING: no boolean row to clone; skipping '" .. option.id .. "'")
        return nil
    end

    local box = original:clone(settingsLayout)
    if box == nil or box.elements[1] == nil then
        log("WARNING: cloning a boolean row failed for '" .. option.id .. "'")
        return nil
    end

    local control = box.elements[1]
    control:setTexts({ g_i18n:getText("ui_off"), g_i18n:getText("ui_on") })
    finishRow(settingsPage, settingsLayout, box, control, option, "onBooleanChanged")

    return control
end

--- A plain list row: a MultiTextOptionElement that is NOT one of its On/Off subclasses
-- (CheckedOptionElement.lua:4, BinaryOptionElement.lua:9 both build on it).
local function isPlainList(control)
    return isa(control, MultiTextOptionElement)
        and not isa(control, BinaryOptionElement)
        and not isa(control, CheckedOptionElement)
end

--- A list row to clone. The game's own Economic difficulty row first (control id
-- economicDifficulty, a plain <MultiTextOption> in InGameMenuSettingsFrame.xml, on the Game
-- tab); if a patch moves it, any plain list row on the Game or General tab.
local function findListTemplate(settingsPage)
    local control = settingsPage.economicDifficulty
    if isPlainList(control) and type(control.parent) == "table"
        and type(control.parent.elements) == "table" and control.parent.elements[1] == control then
        return control.parent
    end

    for _, layoutName in ipairs({ "gameSettingsLayout", "generalSettingsLayout" }) do
        local layout = settingsPage[layoutName]
        if type(layout) == "table" and type(layout.elements) == "table" then
            for _, box in ipairs(layout.elements) do
                if type(box) == "table" and type(box.elements) == "table" and isPlainList(box.elements[1]) then
                    return box
                end
            end
        end
    end

    return nil
end

local function addListOption(settingsPage, settingsLayout, option, choices)
    local original = findListTemplate(settingsPage)
    if original == nil then
        log("WARNING: no plain list row to clone; skipping '" .. option.id ..
            "' (the value still works from the settings file)")
        return nil
    end

    local box = original:clone(settingsLayout)
    if box == nil or box.elements[1] == nil then
        log("WARNING: cloning a list row failed for '" .. option.id .. "'")
        return nil
    end

    local control = box.elements[1]

    -- Point the copy at us FIRST, before anything can raise its click callback: the copy
    -- came with the game's own Economic difficulty callback. setState is only ever called
    -- without forceEvent, which would raise it.
    control.target = NonStopBalerSettings
    control:setCallback("onClickCallback", "onListChanged")

    local texts = {}
    for _, choice in ipairs(choices) do
        table.insert(texts, choice.label)
    end
    control:setTexts(texts)

    finishRow(settingsPage, settingsLayout, box, control, option, "onListChanged")

    -- The copy starts as the original was at mod load (possibly hidden or locked on a
    -- player in multiplayer). refresh() sets the lock each time the page opens.
    tryCall(box, "setVisible", true)
    tryCall(control, "setVisible", true)

    return control
end

--------------------------------------------------------------------------------
-- Callbacks
--------------------------------------------------------------------------------

--- Persist a change and push it straight out to the balers in the world.
--
-- saveSettings writes the WHOLE table, which is what quietly repairs a settings
-- file written by an older version: any attribute the file was missing appears
-- the moment you touch any option.
-- Deferred, deliberately.
--
-- The first version wrote the settings file and then re-read it on EVERY change. A
-- MultiTextOption fires its callback once per step, so walking "pre-chamber size" from 10%
-- to 70% meant a dozen write-read-reapply cycles, each one re-parsing the XML and
-- iterating every baler in the world. A real session produced about sixty of these in
-- fifty seconds.
--
-- Now a change only updates the table in memory and marks it dirty; the file is written
-- and the world re-applied ONCE, when you leave the settings page. The reload after saving
-- is gone entirely -- we had just written those values, so reading them back taught us
-- nothing.
local pendingSave = false

local function commit()
    pendingSave = true
end

local function flush()
    if not pendingSave then
        return
    end
    pendingSave = false

    NonStopBaler.saveSettings()
    -- Only someone who may edit sends the settings out. Debug is not synced, so its row
    -- stays open to every player; without this check a normal player switching Debug
    -- would send the event and the server would log a refused change.
    if NonStopBaler.isMultiplayerGame ~= nil and NonStopBaler.isMultiplayerGame()
        and NonStopBaler.canEditSettings ~= nil and NonStopBaler.canEditSettings() then
        pcall(NonStopBaler.broadcastSettings)
    end

    -- Re-apply to balers already in the world. Deliberately NOT refresh(), which would
    -- reload the file we just wrote.
    if NonStopBaler.applySettingsToWorld ~= nil then
        pcall(NonStopBaler.applySettingsToWorld)
    end
end

function NonStopBalerSettings:onBooleanChanged(state, element)
    local id = element ~= nil and element.id or nil
    if id == nil then
        return
    end

    for _, option in ipairs(BOOLEAN_OPTIONS) do
        if option.id == id then
            NonStopBaler.settings[option.key] = (state == CheckedOptionElement.STATE_CHECKED)
            commit()
            return
        end
    end
end

function NonStopBalerSettings:onListChanged(state, element)
    if element == nil or element.id ~= STRAW_OPTION.id then
        return
    end

    local choice = STRAW_CHOICES[state]
    if choice == nil then
        return
    end

    NonStopBaler.settings[STRAW_OPTION.key] = choice.value
    commit()
end

--- Push current values into the controls when the settings page opens.
function NonStopBalerSettings.refresh()
    local s = NonStopBaler.settings

    local isMP = NonStopBaler.isMultiplayerGame ~= nil and NonStopBaler.isMultiplayerGame()
    local editable = NonStopBaler.canEditSettings ~= nil and NonStopBaler.canEditSettings()
    local synced = {}
    if NonStopBaler.SYNCED_BOOLEAN_SETTINGS ~= nil then
        for _, key in ipairs(NonStopBaler.SYNCED_BOOLEAN_SETTINGS) do
            synced[key] = true
        end
    end

    for _, option in ipairs(BOOLEAN_OPTIONS) do
        local control = NonStopBalerSettings.CONTROLS[option.id]
        if control ~= nil then
            if option.singlePlayerOnly then
                -- Shown as off as well as disabled, so it reads the way it behaves.
                tryCall(control, "setDisabled", isMP)
                tryCall(control, "setIsChecked", not isMP and s[option.key] == true)
            else
                tryCall(control, "setIsChecked", s[option.key] == true)
                tryCall(control, "setDisabled", synced[option.key] and not editable)
            end
        end
    end

    -- The list row. Synced from the host, so locked for players who may not edit. No
    -- forceEvent on setState: only a click should count as a change.
    local strawControl = NonStopBalerSettings.CONTROLS[STRAW_OPTION.id]
    if strawControl ~= nil then
        tryCall(strawControl, "setState", strawStateFor(s[STRAW_OPTION.key]))
        tryCall(strawControl, "setDisabled", not editable)
    end
end

--------------------------------------------------------------------------------
-- Installation, at mod load
--------------------------------------------------------------------------------

local function install()
    if g_gui == nil or InGameMenu == nil or NonStopBaler == nil then
        return false
    end

    local inGameMenu = g_gui.screenControllers[InGameMenu]
    local settingsPage = inGameMenu ~= nil and inGameMenu.pageSettings or nil
    local settingsLayout = settingsPage ~= nil and settingsPage.generalSettingsLayout or nil

    if settingsLayout == nil then
        log("WARNING: general settings layout unavailable; options will not appear in game settings")
        return false
    end

    addSectionHeader(settingsPage, settingsLayout, "Non-Stop Farming")

    for _, option in ipairs(BOOLEAN_OPTIONS) do
        NonStopBalerSettings.CONTROLS[option.id] = addBooleanOption(settingsPage, settingsLayout, option)

        if option.id == STRAW_OPTION.afterId then
            NonStopBalerSettings.CONTROLS[STRAW_OPTION.id] =
                addListOption(settingsPage, settingsLayout, STRAW_OPTION, STRAW_CHOICES)
        end
    end

    settingsLayout:invalidateLayout()

    -- The settings table is only populated once a baler has loaded, so make sure
    -- the file has been read before we show its values.
    if InGameMenuSettingsFrame ~= nil then
        -- One write per visit to the page, not one per click.
        if InGameMenuSettingsFrame.onFrameClose ~= nil then
            InGameMenuSettingsFrame.onFrameClose = Utils.appendedFunction(
                InGameMenuSettingsFrame.onFrameClose, flush)
        else
            log("WARNING: InGameMenuSettingsFrame.onFrameClose missing; settings will " ..
                "save on every change instead of once")
        end

        InGameMenuSettingsFrame.onFrameOpen = Utils.appendedFunction(
            InGameMenuSettingsFrame.onFrameOpen,
            function()
                if not NonStopBaler.settingsLoaded then
                    pcall(NonStopBaler.loadSettings)
                end
                NonStopBalerSettings.refresh()
            end)
    end

    -- Registering with the FocusManager any earlier than this does not stick.
    FocusManager.setGui = Utils.appendedFunction(FocusManager.setGui, function(_, gui)
        if gui ~= "ingameMenuSettings" then
            return
        end

        for _, control in pairs(NonStopBalerSettings.CONTROLS) do
            if control.focusId == nil
                or FocusManager.currentFocusData.idToElementMapping[control.focusId] == nil then
                FocusManager:loadElementFromCustomValues(control, nil, nil, false, false)
            end
        end

        settingsLayout:invalidateLayout()
    end)

    debugLog("settings page installed")
    return true
end

-- Wrapped: everything above reaches into base game internals a patch could move.
-- Losing the settings rows is survivable; taking the mod down with them is not.
local ok, err = pcall(install)
if not ok then
    log("ERROR: could not add options to the game settings: " .. tostring(err))
end

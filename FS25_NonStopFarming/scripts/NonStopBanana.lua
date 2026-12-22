-- Bananas stay ripe with seasonal growth off.
--
-- One setting, "Bananas stay ripe (seasons off)" (NonStopBaler.settings.bananasStayRipe),
-- On by default. Only does anything with the Beans and Alpacas DLC.
--
-- THE PROBLEM
--
-- The banana crop is defined in a BASE GAME file, data/foliage/banana/banana.xml (the DLC
-- loads it from $data). Its <nonSeasonal> block, the rules used when seasonal growth is
-- off, ends like this:
--     harvestReady      -> harvestReady2      -> withered
--     harvestReadySick  -> harvestReadySick2  -> withered
-- so ripe bananas wither two growth steps after ripening. Coffee (same DLC), grapes and
-- olives have no rule out of harvest-ready in their <nonSeasonal> block, so they wait to
-- be picked. The banana block is an exact copy of its seasonal months, so this looks like
-- an oversight.
--
-- HOW IT WORKS
--
-- (Read from the decompiled game scripts in References\gameSource2, not yet confirmed in
-- game.)
-- FruitTypeDesc:loadGrowth turns <nonSeasonal> into one table, growthMapping, where
-- growthMapping[state] = the state it grows into. A state with no rule points at itself,
-- which is why coffee stays ripe.
-- With seasonal growth off (GrowthMode.DAILY), GrowthSystem:setMonthEngineState reads that
-- table on EVERY growth pass and hands it to the engine. So changing two entries in it is
-- the whole fix, and it never touches the seasonal rules.
--
-- We change the table just before every growth pass, from a hook in front of
-- setMonthEngineState. That way the saved setting is always the one used, even on a save
-- with no balers, where the settings file would otherwise not be read until the settings
-- page is opened.
--
-- The game's own rule for each state is remembered on the banana's rule table itself
-- (growthData.nsfStock). Fruit types are rebuilt on every map load, so a remembered value
-- can never leak from one savegame into the next.
--
-- MULTIPLAYER
--
-- Crop growth only runs on the host (GrowthSystem:onTerrainLoad builds the crop updaters
-- only when isServer). bananasStayRipe is in NonStopBaler.SYNCED_BOOLEAN_SETTINGS so the
-- row shows the host's value and locks for non-admins.

NonStopBanana = {}

-- The last ripe states. Stock rules move each of them on to withered.
NonStopBanana.HOLD_STATES = { "harvestReady2", "harvestReadySick2" }

local function log(fmt, ...)
    print(string.format("[NonStopBanana] " .. fmt, ...))
end

-- Routine activity. Silent unless the mod's Debug setting is on.
local function debugLog(fmt, ...)
    if NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.debugLogging == true then
        log(fmt, ...)
    end
end

local function settingOn()
    return NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.bananasStayRipe == true
end

--- The banana fruit type and its non-seasonal rules, or nil without the DLC.
local function getBananaRules()
    if g_fruitTypeManager == nil then
        return nil
    end

    local desc = g_fruitTypeManager:getFruitTypeByName("BANANA")
    if desc == nil or desc.getNonSeasonalGrowthData == nil then
        return nil
    end

    local data = desc:getNonSeasonalGrowthData()
    if data == nil or data.growthMapping == nil then
        return nil
    end

    return desc, data
end

--- Remember the game's own rule for each hold state, the first time only.
--
-- Must run before we ever change growthMapping, or we would remember our own change as
-- the game's. data.nsfStock is keyed by state number: [state] = the state it grows into.
local function rememberStock(desc, data)
    if data.nsfStock ~= nil then
        return
    end

    data.nsfStock = {}
    for _, name in ipairs(NonStopBanana.HOLD_STATES) do
        local state = desc:getGrowthStateByName(name)
        if state ~= nil then
            data.nsfStock[state] = data.growthMapping[state]
        else
            log("WARNING: banana has no growth state '%s'; the game's banana file has changed", name)
        end
    end
end

--- Set the banana rules to match the setting. Returns false without the DLC.
function NonStopBanana.apply()
    local desc, data = getBananaRules()
    if desc == nil then
        return false
    end

    rememberStock(desc, data)
    local on = settingOn()

    -- On: each last ripe stage grows into itself, so it stays ripe until picked.
    -- Off: put back the game's own rule (on to withered).
    for state, stockNext in pairs(data.nsfStock) do
        if on then
            data.growthMapping[state] = state
        else
            data.growthMapping[state] = stockNext
        end
    end

    return true
end

-- =============================================================================
-- Growth hook
-- =============================================================================

local function beforeGrowthPass()
    -- Growth runs on the host. Read the savegame's settings file first if nothing has
    -- yet (no balers loaded, settings page not opened), or a saved Off would be ignored.
    if NonStopBaler ~= nil and not NonStopBaler.settingsLoaded and NonStopBaler.loadSettings ~= nil then
        local ok, err = pcall(NonStopBaler.loadSettings)
        if not ok then
            log("WARNING: could not read the settings before a growth pass: %s", tostring(err))
        end
    end

    local ok, result = pcall(NonStopBanana.apply)
    if not ok then
        log("WARNING: could not apply the banana setting: %s", tostring(result))
    elseif result then
        debugLog("growth pass: bananas stay ripe is %s", settingOn() and "ON" or "OFF")
    end
end

-- =============================================================================
-- Console
-- =============================================================================

local GROWTH_MODE_NAMES = { [1] = "seasonal", [2] = "seasons off (daily)", [3] = "growth off" }

--- nsfBananaInfo: the setting, the growth mode, and where each ripe state grows next.
function NonStopBanana:consoleInfo()
    local lines = {}
    table.insert(lines, string.format("Bananas stay ripe (seasons off): %s", settingOn() and "ON" or "OFF"))

    local mode = g_currentMission ~= nil and g_currentMission.missionInfo ~= nil
        and g_currentMission.missionInfo.growthMode or nil
    table.insert(lines, string.format("Growth mode: %s (%s)", tostring(mode),
        GROWTH_MODE_NAMES[mode] or "unknown"))

    local desc, data = getBananaRules()
    if desc == nil then
        table.insert(lines, "No banana crop on this map (Beans and Alpacas DLC not loaded).")
        return table.concat(lines, "\n")
    end

    NonStopBanana.apply()

    for _, name in ipairs(NonStopBanana.HOLD_STATES) do
        local state = desc:getGrowthStateByName(name)
        if state ~= nil then
            local now = data.growthMapping[state]
            local stock = data.nsfStock ~= nil and data.nsfStock[state] or nil
            table.insert(lines, string.format("  %s (%d) grows into %s (%s); game's own rule: %s",
                name, state, tostring(desc:getGrowthStateName(now)), tostring(now),
                tostring(desc:getGrowthStateName(stock))))
        end
    end

    return table.concat(lines, "\n")
end

-- =============================================================================
-- Install
-- =============================================================================

if GrowthSystem ~= nil and GrowthSystem.setMonthEngineState ~= nil then
    -- The game calls this as self:setMonthEngineState(period), looked up on the
    -- GrowthSystem class, so replacing it here reaches the mission's growth system.
    GrowthSystem.setMonthEngineState = Utils.prependedFunction(GrowthSystem.setMonthEngineState,
        beforeGrowthPass)

    addConsoleCommand("nsfBananaInfo", "Show the bananas-stay-ripe setting and the banana growth rules",
        "consoleInfo", NonStopBanana)

    log("loaded (bananas stay ripe with seasons off: a setting, on by default)")
else
    log("GrowthSystem.setMonthEngineState not found, banana setting not installed")
end

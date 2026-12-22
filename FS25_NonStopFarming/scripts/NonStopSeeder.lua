-- Direct seeding on all seeders.
--
-- One setting, "Direct seeding on all seeders" (NonStopBaler.settings.directSeedingAll).
-- On: every seeder that is not a direct seeder sows like one. Off: every seeder sows the
-- way its own XML says. Seeders built as direct seeders are never touched either way.
--
-- HOW IT WORKS
--
-- The base game keeps one true/false per seeder, spec_sowingMachine.useDirectPlanting,
-- read once from the seeder's XML (SowingMachine.lua:166, default false). The game reads
-- it again every time the seeder works a patch of ground, to pick how to sow:
--     updateSowingArea        normal: cultivated or plowed ground only
--     updateDirectSowingArea  direct: also stubble and harvested ground
-- (SowingMachine.lua:555-561; seeders that also fertilize, FertilizingSowingMachine.lua:165-169).
-- Because it is read live, changing the value takes effect on the next patch of ground,
-- with no reload.
--
-- The AI helper reads it too, to know which ground it may drive over and sow
-- (SowingMachine.updateAiParameters, :1221). The game works that out on load, on seed
-- change and on turn on / off (:304, :412, :923, :946). After changing the value on a
-- seeder that is already in the world, we ask the game to work it out again.
--
-- Each seeder remembers its own value from its XML once, the first time we see it
-- (spec.nsfStockDirectPlanting), so switching the setting off can put it back exactly.
--
-- MULTIPLAYER
--
-- The seeder works the ground on the host AND on players near it (SowingMachine.lua:532),
-- so every machine must agree. directSeedingAll is one of the host's synced settings
-- (NonStopBaler.SYNCED_BOOLEAN_SETTINGS). When the host's settings reach a player, or the
-- host changes them, NonStopBaler.applySettingsToWorld runs on that machine and calls
-- NonStopSeeder.applyToWorld below.
--
-- Precision Farming's environmental score reads the same value
-- (EnvironmentalScoreTillage.lua:186, :201; EnvironmentalScoreValue.lua:149), so with
-- the setting on its score treats every seeder as a direct seeder.

NonStopSeeder = {}

NonStopSeeder.MOD_NAME = g_currentModName

local function log(fmt, ...)
    print(string.format("[NonStopSeeder] " .. fmt, ...))
end

-- Routine activity. Silent unless the mod's Debug setting is on. NonStopBaler.lua loads
-- first and owns that setting.
local function debugLog(fmt, ...)
    if NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.debugLogging == true then
        log(fmt, ...)
    end
end

local function vehicleLabel(vehicle)
    if vehicle == nil then
        return "?"
    end
    if vehicle.getFullName ~= nil then
        local ok, name = pcall(vehicle.getFullName, vehicle)
        if ok and name ~= nil then
            return tostring(name)
        end
    end
    return tostring(vehicle.configFileName)
end

local function settingOn()
    return NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.directSeedingAll == true
end

--- Remember the seeder's own value, the first time only.
--
-- Must run before we ever change useDirectPlanting, or we would remember our own change
-- as "stock". sowingMachineOnLoad is the first place we see a seeder, and nothing has
-- changed it yet there.
local function rememberStock(spec)
    if spec.nsfStockDirectPlanting == nil then
        spec.nsfStockDirectPlanting = spec.useDirectPlanting == true
    end
end

--- What the seeder should be right now: its own value, or direct if the setting is on.
-- A seeder built as a direct seeder stays direct whatever the setting says.
function NonStopSeeder.wantedValue(spec)
    rememberStock(spec)
    return spec.nsfStockDirectPlanting or settingOn()
end

--- Set one seeder to what it should be. Returns true if the value changed.
function NonStopSeeder.applyToVehicle(vehicle)
    local spec = vehicle ~= nil and vehicle.spec_sowingMachine or nil
    if spec == nil then
        return false
    end

    local wanted = NonStopSeeder.wantedValue(spec)
    if spec.useDirectPlanting == wanted then
        return false
    end

    spec.useDirectPlanting = wanted
    return true
end

-- =============================================================================
-- Seeder load
-- =============================================================================

--- Appended to SowingMachine.onLoad. self is the seeder.
--
-- Runs before the game's own onPostLoad, which works out the AI helper's ground rules
-- (SowingMachine.lua:304). So setting the value here is enough; no refresh needed.
function NonStopSeeder.sowingMachineOnLoad(self, savegame)
    local spec = self.spec_sowingMachine
    if spec == nil then
        return
    end

    rememberStock(spec)

    -- The settings file is otherwise first read when a baler loads or the settings page
    -- opens. A save with seeders and no balers would then ignore a saved "On". On a
    -- player who joined someone else's game this returns at once; the host's settings
    -- arrive separately and reach this seeder through applyToWorld.
    if NonStopBaler ~= nil and not NonStopBaler.settingsLoaded and NonStopBaler.loadSettings ~= nil then
        local ok, err = pcall(NonStopBaler.loadSettings)
        if not ok then
            log("WARNING: could not read the settings file: %s", tostring(err))
        end
    end

    if NonStopSeeder.applyToVehicle(self) then
        debugLog("%s: direct seeding on (loaded)", vehicleLabel(self))
    end
end

-- =============================================================================
-- Settings changed
-- =============================================================================

--- Set every seeder in the world to the current setting.
--
-- Called from NonStopBaler.applySettingsToWorld. Logs one line when anything changed, so
-- a switch of the setting can be checked in log.txt without the Debug setting.
function NonStopSeeder.applyToWorld()
    if g_currentMission == nil or g_currentMission.vehicleSystem == nil then
        return
    end

    local changed, total = 0, 0
    for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
        if vehicle.spec_sowingMachine ~= nil then
            total = total + 1
            if NonStopSeeder.applyToVehicle(vehicle) then
                changed = changed + 1

                -- The AI helper's ground rules were worked out with the old value.
                -- Same call the game makes on turn on / off.
                if SowingMachine ~= nil and SowingMachine.updateAiParameters ~= nil then
                    local ok, err = pcall(SowingMachine.updateAiParameters, vehicle)
                    if not ok then
                        log("WARNING: %s: could not refresh the helper's ground rules: %s",
                            vehicleLabel(vehicle), tostring(err))
                    end
                end

                debugLog("%s: direct seeding %s", vehicleLabel(vehicle),
                    vehicle.spec_sowingMachine.useDirectPlanting and "on" or "off")
            end
        end
    end

    if changed > 0 then
        log("Direct seeding on all seeders is %s: %d of %d seeder(s) switched",
            settingOn() and "ON" or "OFF", changed, total)
    end
end

-- =============================================================================
-- Console
-- =============================================================================

--- nssInfo: every seeder, its own value and what it does now.
function NonStopSeeder:consoleInfo()
    local lines = {}

    if g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil then
        for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
            local spec = vehicle.spec_sowingMachine
            if spec ~= nil then
                rememberStock(spec)
                local note
                if spec.nsfStockDirectPlanting then
                    note = "built as a direct seeder, never changed"
                elseif spec.useDirectPlanting then
                    note = "direct, set by this mod"
                else
                    note = "normal"
                end
                table.insert(lines, string.format("  %s [%s]: %s",
                    vehicleLabel(vehicle), tostring(vehicle.configFileNameClean), note))
            end
        end
    end

    local header = string.format("Direct seeding on all seeders: %s", settingOn() and "ON" or "OFF")
    if #lines == 0 then
        return header .. "\nNo seeders found."
    end

    table.sort(lines)
    return string.format("%s\nSeeders (%d):\n%s", header, #lines, table.concat(lines, "\n"))
end

-- =============================================================================
-- Install
-- =============================================================================

if SowingMachine ~= nil and SowingMachine.onLoad ~= nil then
    -- An event listener. The game looks it up by name on the SowingMachine table each
    -- time it raises the event (SpecializationUtil.raiseEvent), so adding to it here
    -- reaches every seeder type, base game or mod.
    SowingMachine.onLoad = Utils.appendedFunction(SowingMachine.onLoad, NonStopSeeder.sowingMachineOnLoad)

    if SowingMachine.updateAiParameters == nil then
        log("WARNING: SowingMachine.updateAiParameters missing; after switching the setting, " ..
            "a helper may use the old ground rules until the seeder is turned off and on")
    end

    addConsoleCommand("nssInfo", "List seeders and whether each sows as a direct seeder",
        "consoleInfo", NonStopSeeder)

    log("loaded (direct seeding on all seeders: a setting, off by default)")
else
    log("SowingMachine not found, direct seeding setting not installed")
end

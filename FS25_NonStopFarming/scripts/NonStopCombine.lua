-- Combine settings (COMBINE_PLAN.md): harvest in rain (Step 1) and straw drop delay (Step 2).
--
-- Two settings, both in NonStopBaler.settings:
--   harvestInRain   On: every combine harvests in rain with its full yield and without the
--                   rain warning. Off: every combine does what its own XML says. Machines
--                   built to harvest in rain are never changed either way.
--   strawDropDelay  -1 (default): every combine keeps its own time from cutting to dropping
--                   straw. 0.5 to 4.5 s: combines that drop straw use the SHORTER of their
--                   own time and this one, so the setting can only make a combine faster,
--                   never slower (Surfin, 2026-12-16).
--
-- Line numbers below are from References\gameSource_2026-12-08 (game 1.26.0.0),
-- vehicles\specializations\Combine.lua unless another file is named.
--
-- =============================================================================
-- HARVEST IN RAIN: HOW IT WORKS
-- =============================================================================
--
-- The base game keeps one true/false per combine, spec_combine.allowThreshingDuringRain,
-- read once from the combine's XML (:537, vehicle.combine#allowThreshingDuringRain,
-- default false). The game reads it live in Combine:getIsThreshingDuringRain (:1083-1098).
-- When it is false and it is raining (rain scale 0.1 or more, rain less than 20 minutes
-- ago), that function answers "yes", and then:
--     addCutterArea  halves the crop going into the tank, except on contract fields (:989-991)
--     onDraw         blinks the "rain reduces yield" warning (:520-527)
-- So changing the value takes effect at once, with no reload.
--
-- In the base game 25 machines already have it true (forage, beet, potato, grape and
-- olive harvesters, and others), so in practice the setting changes grain combines and
-- cotton harvesters.
--
-- Each combine remembers its own value from its XML once, the first time we see it
-- (spec.nsfStockRain), so switching the setting off puts it back exactly.
--
-- =============================================================================
-- STRAW DROP DELAY: HOW IT WORKS
-- =============================================================================
--
-- Each combine has one time from cutting to dropping straw, spec.processing.toggleTime in
-- ms, read once from its XML (vehicle.combine.processing#toggleTime, else the length of the
-- chopper animation, :586-593). The straw itself goes through a ring of slots,
-- spec.processing.inputBuffer, built ONCE at load from that time (:594-608):
--     slotCount    = clamp(ceil(toggleTime / 300), 2, 20)
--     slotDuration = ceil(toggleTime / slotCount)          (ms)
-- Cut straw goes into the fill slot (addCutterArea, :1004-1019). Every slotDuration the
-- ring turns one step (onUpdateTick, server only, :475-492), and straw drops from the drop
-- slot (onStartWorkAreaProcessing :1378-1410, onEndWorkAreaProcessing :1412-1416). The drop
-- slot is one ahead of the fill slot, so straw waits between (slotCount - 2) and
-- (slotCount - 1) turns. A turn takes the slot length plus up to one update tick (the ring
-- turns on the first tick after the slot ends, :476), so the first drop comes about 0 to
-- 0.3 s after the first cut at our 0.5 s, and about 3.5 to 4.1 s for a Lexion on its own
-- 4.1 s (14 slots of 293 ms). Checked off-game against a copy of these steps, 2026-12-16.
--
-- So a different delay needs a new ring, not just a new number. We build it with the
-- game's own formula, and only when the ring holds no straw: a new ring is empty, so
-- building it while straw is inside would throw that straw away. A combine carrying straw
-- is marked "waiting" (spec.nsfPendingStraw) and tried again on every update tick and when
-- it is turned on, so in practice the change lands at the next headland or stop. At load
-- the ring is always empty, so it applies at once.
--
-- toggleTime is also read live for when the grain tank fill effect starts and stops (:451,
-- :1023), so a shorter delay starts that effect sooner too. Visual only: the grain goes
-- into the tank at once either way (:1078).
--
-- Never 0 s: no base-game machine that drops straw uses 0, and the game's 0 s path
-- (:1389-1390) looks like it can count straw twice. 0.5 s uses the normal path.
--
-- Only combines with a swath or a chopper are changed; forage, beet and potato harvesters
-- and the like are left alone. Each combine remembers its own time once
-- (spec.nsfStockToggleTime, ms), so "Game's own" puts it back exactly.
--
-- =============================================================================
-- MULTIPLAYER
-- =============================================================================
--
-- The rain yield cut runs on the host (addCutterArea) and the warning is drawn on every
-- player's screen (onDraw), so every machine must agree. The straw ring only runs on the
-- host; players get the value too so the grain-fill effect timing matches and nscInfo reads
-- the same. Both are synced settings. When the host's settings reach a player, or the host
-- changes them, NonStopBaler.applySettingsToWorld runs on that machine and calls
-- NonStopCombine.applyToWorld below.

NonStopCombine = {}

NonStopCombine.MOD_NAME = g_currentModName

-- Below this many litres a ring slot counts as empty (0.1 ml). The game takes straw out of
-- a slot with a float subtraction clamped at 0 (:1415), so "exactly 0" is not guaranteed.
NonStopCombine.EMPTY_LITERS = 0.0001

-- Debug strip measurement: a strip ends this long after the last cut, on top of the
-- combine's own delay, so the ring has time to empty first.
NonStopCombine.STRIP_END_QUIET_MS = 3000

local function log(fmt, ...)
    print(string.format("[NonStopCombine] " .. fmt, ...))
end

local function debugOn()
    return NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.debugLogging == true
end

-- Routine activity. Silent unless the mod's Debug setting is on. NonStopBaler.lua loads
-- first and owns that setting.
local function debugLog(fmt, ...)
    if debugOn() then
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

local function rainSettingOn()
    return NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.harvestInRain == true
end

--- The straw drop delay setting in seconds, or -1 for each combine's own time.
local function strawSetting()
    local v = NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.strawDropDelay or nil
    if type(v) ~= "number" or v <= 0 then
        return -1
    end
    return v
end

local function strawSettingText()
    local v = strawSetting()
    if v < 0 then
        return "Game's own"
    end
    return string.format("%.1f s", v)
end

--- Remember the combine's own values, the first time only.
--
-- Must run before we ever change allowThreshingDuringRain or toggleTime, or we would
-- remember our own change as "stock". combineOnLoad is the first place we see a combine,
-- and nothing has changed them yet there (the game sets both in loadCombineSetup, called
-- from its own onLoad, which runs before ours because ours is appended).
local function rememberStock(spec)
    if spec.nsfStockRain == nil then
        spec.nsfStockRain = spec.allowThreshingDuringRain == true
    end
    if spec.nsfStockToggleTime == nil and spec.processing ~= nil
        and type(spec.processing.toggleTime) == "number" then
        spec.nsfStockToggleTime = spec.processing.toggleTime
    end
end

-- =============================================================================
-- Harvest in rain
-- =============================================================================

--- What the combine should be right now: its own value, or "may harvest in rain" if the
-- setting is on. A machine built to harvest in rain stays that way whatever the setting
-- says, so the setting can only ever add the ability, never take it away.
function NonStopCombine.wantedRain(spec)
    rememberStock(spec)
    return spec.nsfStockRain or rainSettingOn()
end

--- Set one combine to what it should be. Returns true if the value changed.
function NonStopCombine.applyToVehicle(vehicle)
    local spec = vehicle ~= nil and vehicle.spec_combine or nil
    if spec == nil then
        return false
    end

    local wanted = NonStopCombine.wantedRain(spec)
    if spec.allowThreshingDuringRain == wanted then
        return false
    end

    spec.allowThreshingDuringRain = wanted
    return true
end

-- =============================================================================
-- Straw drop delay
-- =============================================================================

--- True for combines that drop straw: a swath or a chopper is available (:553-560, :564-570).
local function dropsStraw(spec)
    return (spec.swath ~= nil and spec.swath.isAvailable == true)
        or (spec.chopper ~= nil and spec.chopper.isAvailable == true)
end

--- The time this combine should use, in ms: its own time on "Game's own", else the
-- shorter of its own time and the setting. Never longer than its own time. nil if we
-- never learned its own time.
function NonStopCombine.wantedStrawMs(spec)
    rememberStock(spec)
    local stock = spec.nsfStockToggleTime
    if stock == nil then
        return nil
    end

    local setting = strawSetting()
    if setting < 0 then
        return stock
    end
    return math.min(stock, setting * 1000)
end

--- True if the ring has every field the game's own code uses. A future patch could change
-- it; then we leave that combine alone, with one warning.
local function ringLooksRight(vehicle, spec)
    local processing = spec.processing
    local ring = processing ~= nil and processing.inputBuffer or nil
    local ok = ring ~= nil and type(processing.toggleTime) == "number"
        and type(ring.buffer) == "table" and type(ring.slotCount) == "number"
        and type(ring.slotDuration) == "number" and type(ring.fillIndex) == "number"
        and type(ring.dropIndex) == "number" and type(ring.slotTimer) == "number"

    if not ok and not spec.nsfStrawBroken then
        spec.nsfStrawBroken = true
        log("WARNING: %s: the game's straw queue is not as expected (game update?); " ..
            "straw drop delay left alone on this combine", vehicleLabel(vehicle))
    end
    return ok
end

--- Litres of straw in the ring now.
local function strawInRing(ring)
    local total = 0
    for _, slot in ipairs(ring.buffer) do
        total = total + (tonumber(slot.liters) or 0)
    end
    return total
end

--- True if no slot holds straw. Only "liters" is straw. "inputLiters" is a helper the game
-- uses to pace dropping (:1387, :1392); with liters at 0 nothing is left to drop.
local function ringIsEmpty(ring)
    for _, slot in ipairs(ring.buffer) do
        if (tonumber(slot.liters) or 0) > NonStopCombine.EMPTY_LITERS then
            return false
        end
    end
    return true
end

--- Set the delay to ms and build a new, empty ring with the game's own formula
-- (:593-608). Only call this when ringIsEmpty.
local function rebuildRing(spec, ms)
    local processing = spec.processing
    processing.toggleTime = ms

    local ring = {}
    -- Same as math.clamp(math.ceil(ms / 300), 2, 20) at :596.
    ring.slotCount = math.max(2, math.min(20, math.ceil(ms / 300)))
    ring.slotDuration = math.ceil(ms / ring.slotCount)
    ring.fillIndex = 1
    ring.dropIndex = ring.fillIndex + 1
    ring.slotTimer = ring.slotDuration
    ring.activeTimeout = ring.slotDuration * (ring.slotCount + 2)
    ring.activeTimer = ring.activeTimeout
    ring.buffer = {}
    for _ = 1, ring.slotCount do
        table.insert(ring.buffer, { area = 0, liters = 0, inputLiters = 0, strawRatio = 0, effectDensity = 0.2 })
    end
    processing.inputBuffer = ring
end

--- Bring one combine's straw delay to what it should be.
-- Returns "changed", "waiting", "same" or "skip" (does not drop straw, or unknown ring).
function NonStopCombine.applyStraw(vehicle)
    local spec = vehicle ~= nil and vehicle.spec_combine or nil
    if spec == nil then
        return "skip"
    end

    rememberStock(spec)
    if not dropsStraw(spec) or spec.nsfStrawBroken then
        return "skip"
    end

    local wanted = NonStopCombine.wantedStrawMs(spec)
    if wanted == nil or not ringLooksRight(vehicle, spec) then
        return "skip"
    end

    -- Within half a millisecond is "the same": own times like 4.1 s are 4100.000000000001 ms.
    if math.abs(spec.processing.toggleTime - wanted) < 0.5 then
        spec.nsfPendingStraw = nil
        return "same"
    end

    if not ringIsEmpty(spec.processing.inputBuffer) then
        if not spec.nsfPendingStraw then
            spec.nsfPendingStraw = true
            log("%s: straw drop delay waiting: %.1f l of straw still in the combine, the change " ..
                "comes when it has dropped", vehicleLabel(vehicle), strawInRing(spec.processing.inputBuffer))
        end
        return "waiting"
    end

    local wasWaiting = spec.nsfPendingStraw == true
    rebuildRing(spec, wanted)
    spec.nsfPendingStraw = nil

    if wasWaiting then
        log("%s: straw drop delay now %.2f s (%d slots of %d ms), changed after waiting",
            vehicleLabel(vehicle), wanted / 1000, spec.processing.inputBuffer.slotCount,
            spec.processing.inputBuffer.slotDuration)
    end
    return "changed"
end

-- =============================================================================
-- Straw test measurement (Debug only, host only)
-- =============================================================================
--
-- For the test in COMBINE_PLAN.md: how long from the first cut to the first straw drop,
-- and whether straw is made or lost. Per strip (from the first cut until the combine has
-- not cut for its own delay plus 3 s) it counts:
--   in       straw put into the ring. Read from the fill slot just BEFORE the game turns
--            the ring (a prepended onUpdateTick): after each turn the new fill slot is the
--            old drop slot, which the game has just emptied (:487-491), so every increase
--            of the fill slot's inputLiters is new straw from the cutter.
--   left     straw that left the ring: the drop slot's litres before and after the game's
--            onEndWorkAreaProcessing (:1415).
--   still    straw in the ring when the strip ends.
--   dropped  the game's own count of what it dropped (workAreaParameters.droppedLiters).
--            This is the game's bookkeeping, in chopper mode too, and can be a little more
--            than what went in, even without this mod (small leftovers are counted again,
--            :1392-1403, :778-779).
-- Pass: in = left + still at every setting, and dropped/in about the same at 0.5 s as at
-- Game's own. Switching chopper/swath mid-strip empties the ring (:698-701), so don't.

local function stripEnd(vehicle, spec, t)
    local ring = spec.processing.inputBuffer
    local still = strawInRing(ring)
    local ha = (tonumber(spec.workedHectars) or 0) - t.startHa
    log("Straw test, %s: strip done. Straw in %.1f l, left the queue %.1f l, still in queue %.1f l " ..
        "(in - left - still = %.2f l). Game's dropped count %.1f l (%.1f %% of in). Cut %.4f ha. " ..
        "Delay now %.2f s, %d slots of %d ms",
        vehicleLabel(vehicle), t.inLiters, t.leftLiters, still, t.inLiters - t.leftLiters - still,
        t.gameDropped, t.inLiters > 0 and t.gameDropped / t.inLiters * 100 or 0, ha,
        spec.processing.toggleTime / 1000, ring.slotCount, ring.slotDuration)
    spec.nsfStrawTest = nil
end

--- Prepended to Combine.onUpdateTick: count straw going into the ring, start and end strips.
function NonStopCombine.combineBeforeUpdateTick(self, _dt)
    local spec = self.spec_combine
    if spec == nil then
        return
    end
    if not debugOn() or not self.isServer then
        spec.nsfStrawTest = nil
        return
    end
    if not dropsStraw(spec) or spec.nsfStrawBroken or spec.processing == nil
        or spec.processing.inputBuffer == nil or type(spec.processing.inputBuffer.buffer) ~= "table" then
        return
    end

    local ring = spec.processing.inputBuffer
    local slot = ring.buffer[ring.fillIndex]
    local input = slot ~= nil and (tonumber(slot.inputLiters) or 0) or 0
    local t = spec.nsfStrawTest
    local now = g_currentMission.time

    if t == nil then
        -- Only a fresh cut starts a strip: a combine that wakes up with old straw in its
        -- fill slot would otherwise start one with a stale start time.
        if input <= NonStopCombine.EMPTY_LITERS
            or now - (spec.lastCuttersAreaTime or -math.huge) > 1000 then
            return
        end
        t = {
            -- The time of the latest cut; at most one update tick after the first.
            startTime = spec.lastCuttersAreaTime or now,
            startHa = tonumber(spec.workedHectars) or 0,
            inLiters = 0, leftLiters = 0, gameDropped = 0,
            firstDropDone = false,
        }
        spec.nsfStrawTest = t
        debugLog("Straw test, %s: first cut, delay %.2f s (%d slots of %d ms)", vehicleLabel(self),
            spec.processing.toggleTime / 1000, ring.slotCount, ring.slotDuration)
    end

    if t.lastRing == ring and t.lastFillIndex == ring.fillIndex then
        local added = input - t.lastFillInput
        if added > 0 then
            t.inLiters = t.inLiters + added
        elseif added < 0 then
            -- The game emptied the slot (:383-388) and maybe filled it again since.
            t.inLiters = t.inLiters + input
        end
    else
        -- A new fill slot (the ring turned; it started empty) or a new ring (we rebuilt it).
        t.inLiters = t.inLiters + input
    end
    t.lastRing = ring
    t.lastFillIndex = ring.fillIndex
    t.lastFillInput = input

    local sinceCut = now - (spec.lastCuttersAreaTime or now)
    if sinceCut > spec.processing.toggleTime + NonStopCombine.STRIP_END_QUIET_MS then
        stripEnd(self, spec, t)
    end
end

--- Prepended to Combine.onEndWorkAreaProcessing: the drop slot's straw before the game
-- takes out what it dropped.
function NonStopCombine.combineBeforeEndWorkArea(self, _dt, _hasProcessed)
    local spec = self.spec_combine
    local t = spec ~= nil and spec.nsfStrawTest or nil
    if t == nil then
        return
    end
    local ring = spec.processing.inputBuffer
    local slot = ring.buffer[ring.dropIndex]
    t.dropRing = ring
    t.dropSlot = slot
    t.dropBefore = slot ~= nil and (tonumber(slot.liters) or 0) or 0
end

--- Appended to Combine.onEndWorkAreaProcessing: what left the ring, and the first drop.
function NonStopCombine.combineAfterEndWorkArea(self, _dt, _hasProcessed)
    local spec = self.spec_combine
    local t = spec ~= nil and spec.nsfStrawTest or nil
    if t == nil or t.dropSlot == nil then
        return
    end

    local ring = spec.processing.inputBuffer
    if t.dropRing == ring and ring.buffer[ring.dropIndex] == t.dropSlot then
        local left = t.dropBefore - (tonumber(t.dropSlot.liters) or 0)
        if left > 0 then
            t.leftLiters = t.leftLiters + left
            if not t.firstDropDone then
                t.firstDropDone = true
                debugLog("Straw test, %s: first straw drop %.2f s after the first cut " ..
                    "(delay %.2f s, %d slots of %d ms)", vehicleLabel(self),
                    (g_currentMission.time - t.startTime) / 1000, spec.processing.toggleTime / 1000,
                    ring.slotCount, ring.slotDuration)
            end
        end
    end
    t.dropSlot = nil

    local params = spec.workAreaParameters
    if params ~= nil then
        t.gameDropped = t.gameDropped + math.max(0, tonumber(params.droppedLiters) or 0)
    end
end

-- =============================================================================
-- Combine load, update, turn on
-- =============================================================================

--- Appended to Combine.onLoad. self is the combine.
function NonStopCombine.combineOnLoad(self, savegame)
    local spec = self.spec_combine
    if spec == nil then
        return
    end

    rememberStock(spec)

    -- The settings file is otherwise first read when a baler loads or the settings page
    -- opens. A save with combines and no balers would then ignore a saved "On". On a
    -- player who joined someone else's game this returns at once; the host's settings
    -- arrive separately and reach this combine through applyToWorld.
    if NonStopBaler ~= nil and not NonStopBaler.settingsLoaded and NonStopBaler.loadSettings ~= nil then
        local ok, err = pcall(NonStopBaler.loadSettings)
        if not ok then
            log("WARNING: could not read the settings file: %s", tostring(err))
        end
    end

    if NonStopCombine.applyToVehicle(self) then
        debugLog("%s: harvest in rain on (loaded)", vehicleLabel(self))
    end

    -- So the first change of the setting this session is logged even if it changes no
    -- combine (see applyToWorld).
    if NonStopCombine.lastStrawSetting == nil then
        NonStopCombine.lastStrawSetting = strawSetting()
    end

    -- The ring is empty at load, so this applies at once.
    if NonStopCombine.applyStraw(self) == "changed" then
        debugLog("%s: straw drop delay %.2f s (own %.2f s, loaded)", vehicleLabel(self),
            spec.processing.toggleTime / 1000, spec.nsfStockToggleTime / 1000)
    end
end

--- Appended to Combine.onUpdateTick: a combine that was waiting tries again. Returns at
-- once for every other combine.
function NonStopCombine.combineAfterUpdateTick(self, _dt)
    local spec = self.spec_combine
    if spec ~= nil and spec.nsfPendingStraw then
        NonStopCombine.applyStraw(self)
    end
end

--- Appended to Combine.onTurnedOn: a combine that was waiting tries again.
function NonStopCombine.combineOnTurnedOn(self)
    local spec = self.spec_combine
    if spec ~= nil and spec.nsfPendingStraw then
        NonStopCombine.applyStraw(self)
    end
end

-- =============================================================================
-- Settings changed
-- =============================================================================

-- The straw setting at the last applyToWorld, so a change is logged even when it changes
-- no combine (every combine already at or below the new time).
NonStopCombine.lastStrawSetting = nil

--- Set every combine in the world to the current settings.
--
-- Called from NonStopBaler.applySettingsToWorld. Logs one line per setting when anything
-- changed, so a switch can be checked in log.txt without the Debug setting.
function NonStopCombine.applyToWorld()
    if g_currentMission == nil or g_currentMission.vehicleSystem == nil then
        return
    end

    local changed, total = 0, 0
    local strawChanged, strawWaiting, strawTotal = 0, 0, 0
    for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
        local spec = vehicle.spec_combine
        if spec ~= nil then
            total = total + 1
            if NonStopCombine.applyToVehicle(vehicle) then
                changed = changed + 1
                debugLog("%s: harvest in rain %s", vehicleLabel(vehicle),
                    spec.allowThreshingDuringRain and "on" or "off")
            end

            local result = NonStopCombine.applyStraw(vehicle)
            if result ~= "skip" then
                strawTotal = strawTotal + 1
            end
            if result == "changed" then
                strawChanged = strawChanged + 1
                debugLog("%s: straw drop delay %.2f s (own %.2f s), %d slots of %d ms", vehicleLabel(vehicle),
                    spec.processing.toggleTime / 1000, spec.nsfStockToggleTime / 1000,
                    spec.processing.inputBuffer.slotCount, spec.processing.inputBuffer.slotDuration)
            elseif result == "waiting" then
                strawWaiting = strawWaiting + 1
            end
        end
    end

    if changed > 0 then
        log("Harvest in rain is %s: %d of %d combine(s) switched",
            rainSettingOn() and "ON" or "OFF", changed, total)
    end

    local setting = strawSetting()
    local settingMoved = NonStopCombine.lastStrawSetting ~= nil and NonStopCombine.lastStrawSetting ~= setting
    if strawChanged > 0 or strawWaiting > 0 or settingMoved then
        log("Straw drop delay is %s: %d of %d straw-dropping combine(s) changed, %d waiting " ..
            "for their straw to drop", strawSettingText(), strawChanged, strawTotal, strawWaiting)
    end
    NonStopCombine.lastStrawSetting = setting
end

-- =============================================================================
-- Console
-- =============================================================================

--- The game's rain numbers, for nscInfo. nil if the weather is not there.
local function rainNow()
    local env = g_currentMission ~= nil and g_currentMission.environment or nil
    local weather = env ~= nil and env.weather or nil
    if weather == nil or weather.getRainFallScale == nil then
        return nil
    end
    local okScale, scale = pcall(weather.getRainFallScale, weather)
    local okSince, since = pcall(weather.getTimeSinceLastRain, weather)
    return okScale and scale or nil, okSince and since or nil
end

--- The straw part of one nscInfo line.
local function strawInfo(spec)
    local processing = spec.processing
    if processing == nil or type(processing.toggleTime) ~= "number" then
        return "straw: ?"
    end
    local ring = processing.inputBuffer
    local shape = ring ~= nil and string.format("%s slots of %s ms", tostring(ring.slotCount),
        tostring(ring.slotDuration)) or "no queue"
    local own = spec.nsfStockToggleTime or processing.toggleTime
    local times = string.format("own %.2f s, now %.2f s (%s)", own / 1000, processing.toggleTime / 1000, shape)

    local note
    if not dropsStraw(spec) then
        note = "no straw (no swath or chopper), never changed"
    elseif spec.nsfStrawBroken then
        note = "left alone (queue not as expected)"
    elseif spec.nsfPendingStraw then
        note = string.format("WAITING: %.1f l of straw still to drop, then %.2f s",
            ring ~= nil and strawInRing(ring) or 0, (NonStopCombine.wantedStrawMs(spec) or 0) / 1000)
    elseif strawSetting() < 0 then
        note = "game's own"
    elseif own < strawSetting() * 1000 - 0.5 then
        note = "own time kept (shorter than the setting)"
    elseif own <= strawSetting() * 1000 + 0.5 then
        note = "own time kept (same as the setting)"
    else
        note = "set by this mod"
    end

    return string.format("straw: %s; %s", times, note)
end

--- nscInfo: every combine, its own rain value, what it does now, and the game's own answer
-- to "is rain cutting the yield right now". That one answer (getIsThreshingDuringRain)
-- drives both the halved yield and the warning, so it measures the feature directly.
-- Then the straw delay: own time, time now, ring shape, and why.
function NonStopCombine:consoleInfo()
    local lines = {}

    if g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil then
        for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
            local spec = vehicle.spec_combine
            if spec ~= nil then
                rememberStock(spec)

                local note
                if spec.nsfStockRain then
                    note = "built for rain, never changed"
                elseif spec.allowThreshingDuringRain then
                    note = "rain OK, set by this mod"
                else
                    note = "normal"
                end

                local cut = "?"
                if vehicle.getIsThreshingDuringRain ~= nil then
                    local ok, answer = pcall(vehicle.getIsThreshingDuringRain, vehicle, false)
                    if ok then
                        cut = answer == true and "YES" or "no"
                    end
                end

                table.insert(lines, string.format("  %s [%s]: %s; rain cutting yield now: %s; %s",
                    vehicleLabel(vehicle), tostring(vehicle.configFileNameClean), note, cut, strawInfo(spec)))
            end
        end
    end

    local scale, since = rainNow()
    local header = string.format("Harvest in rain: %s. Rain scale %s (the game cuts yield from 0.1), " ..
        "minutes since rain %s.\nStraw drop delay: %s (never slower than a combine's own time).",
        rainSettingOn() and "ON" or "OFF",
        scale ~= nil and string.format("%.2f", scale) or "?",
        since ~= nil and string.format("%.0f", since) or "?",
        strawSettingText())

    if #lines == 0 then
        return header .. "\nNo combines found."
    end

    table.sort(lines)
    return string.format("%s\nCombines (%d):\n%s", header, #lines, table.concat(lines, "\n"))
end

-- =============================================================================
-- Install
-- =============================================================================

if Combine ~= nil and Combine.onLoad ~= nil then
    -- Event listeners. The game looks each one up by name on the Combine table every time
    -- it raises the event (SpecializationUtil.lua:16-26), so changing them here reaches
    -- every combine type, base game or mod. All are registered listeners (:148, :157,
    -- :161, :166). addCutterArea and startThreshing are per-vehicle functions
    -- (registerFunction, :117-122), so they are NOT hooked.
    Combine.onLoad = Utils.appendedFunction(Combine.onLoad, NonStopCombine.combineOnLoad)

    if Combine.onUpdateTick ~= nil then
        Combine.onUpdateTick = Utils.prependedFunction(Combine.onUpdateTick, NonStopCombine.combineBeforeUpdateTick)
        Combine.onUpdateTick = Utils.appendedFunction(Combine.onUpdateTick, NonStopCombine.combineAfterUpdateTick)
    else
        log("WARNING: Combine.onUpdateTick not found; a straw delay change waits until the combine is turned on")
    end

    if Combine.onTurnedOn ~= nil then
        Combine.onTurnedOn = Utils.appendedFunction(Combine.onTurnedOn, NonStopCombine.combineOnTurnedOn)
    end

    if Combine.onEndWorkAreaProcessing ~= nil then
        Combine.onEndWorkAreaProcessing = Utils.prependedFunction(Combine.onEndWorkAreaProcessing,
            NonStopCombine.combineBeforeEndWorkArea)
        Combine.onEndWorkAreaProcessing = Utils.appendedFunction(Combine.onEndWorkAreaProcessing,
            NonStopCombine.combineAfterEndWorkArea)
    end

    addConsoleCommand("nscInfo", "List combines: harvest in rain and straw drop delay",
        "consoleInfo", NonStopCombine)

    log("loaded (harvest in rain: off by default; straw drop delay: game's own by default)")
else
    log("Combine not found, combine settings not installed")
end

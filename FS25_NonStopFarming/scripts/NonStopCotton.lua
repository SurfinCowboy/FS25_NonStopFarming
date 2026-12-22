-- Gives Cotton Harvesters like the CaseIH Module Express a buffer so the header keeps cutting while the harvester ejects a bale.
-- Adds a Pre-Chamber to the Cotton Harvester so it can continually harvest while a bale is being ejected.

NonStopCotton = {}

-- Pre-chamber size as a share of one full bale. Fixed at 70%, the same as the round
-- balers (NonStopBaler.BUFFER_CAPACITY_PCT) -- keep the two in sync.
NonStopCotton.BUFFER_CAPACITY_PCT = 0.7

-- Drain rate for buffer -> main chamber, in liters/second. Originally set to JD's own
-- cp690 rate (2500L preChamber / 5s = 500 L/s) to avoid flooding the main chamber
-- faster than native bale-completion could keep up with -- the cause of both the
-- bale-explosion bug and a real script error, back when intake could still get
-- redirected into the main chamber mid-drain. That redirect is gone now (intake never
-- targets the main chamber at all, see balerOnUpdateTick), so the original reason to
-- stay slow no longer applies.
--
-- Raised so a cotton-sized buffer (20000L stock capacity * 0.7 = 14000L) drains in
-- ~5s: 14000 / 5 = 2800 L/s. Still a size-scaled RATE, not a flat duration -- a bigger
-- buffer (e.g. hemp, 30000L stock * 0.7 = 21000L) still takes proportionally longer
-- (~7.5s), it just moves faster per liter than JD's own real pace. Adjust this one
-- number if 5s still feels off once actually tested.
NonStopCotton.OVERLOAD_RATE_LPS = 2800

-- Routine per-vehicle/per-tick activity. Silent unless debugLogging is on. Shares
-- NonStopBaler's setting rather than adding a second one -- both scripts ship in the same
-- FS25_NonStopFarming package/settings page, and NonStopBaler.lua always loads first
-- (already a hard dependency here via NonStopBaler.buildBufferFillUnit below), so
-- NonStopBaler.settings is guaranteed to exist with its default (false) by the time this
-- runs even before any settings file has loaded.
local function debugLog(fmt, ...)
    if NonStopBaler.settings.debugLogging then
        print(string.format("[NonStopCotton] " .. fmt, ...))
    end
end

function NonStopCotton.shouldApply(vehicle)
    if vehicle.spec_baler == nil then
        return false, "no baler spec"
    end

    if vehicle.spec_combine == nil then
        return false, "no combine spec"
    end

    if not vehicle.spec_baler.hasUnloadingAnimation then
        return false, "no unloading animation"
    end
    
    if vehicle.spec_combine.bufferFillUnitIndex ~= nil then
        return false, "combine already has a buffer"
    end

    if vehicle.spec_baler.nonStopBaling then
        return false, "baler already has native non-stop support"
    end

    return true
end

function NonStopCotton.installWorkAreaGuard(vehicle)
    if vehicle.getIsWorkAreaActive == nil then
        return false
    end

    local baseGetIsWorkAreaActive = vehicle.getIsWorkAreaActive
    local specBaler = vehicle.spec_baler
    local specCombine = vehicle.spec_combine
    specBaler.buffer.fillUnitIndex = specCombine.bufferFillUnitIndex

    vehicle.getIsWorkAreaActive = function(self, workArea)
        -- Check whichever target is actually live right now: the main chamber while
        -- redirecting (bufferFillUnitIndex is hidden then, see balerOnUpdateTick), the
        -- buffer otherwise. Reading the native bufferFillUnitIndex field directly here
        -- would go dark for the whole redirect window and fall back to native default
        -- behavior, which is why the header would appear to stop mid-redirect.
        local targetIndex = specCombine.fillUnitIndex 
        if not specCombine.nonStopCottonUnloading then
            targetIndex = specCombine.nonStopCottonBufferIndex
        end
        local freeCapacity = self:getFillUnitFreeCapacity(targetIndex)
        if freeCapacity == nil or freeCapacity <= 0 then
            return baseGetIsWorkAreaActive(self, workArea)
        end

        local original = specBaler.nonStopBaling
        specBaler.nonStopBaling = true
        local result = baseGetIsWorkAreaActive(self, workArea)
        specBaler.nonStopBaling = original
        return result
    end

    return true
end

function NonStopCotton.installCombineGuard(vehicle)
    if vehicle.verifyCombine == nil then
        return false
    end

    local baseVerifyCombine = vehicle.verifyCombine
    local specCombine = vehicle.spec_combine

    vehicle.verifyCombine = function(self, fruitType, outputFillType)
        if specCombine.nonStopCottonFitted then
            -- Same reasoning as installWorkAreaGuard: check the real current intake
            -- target (main while redirecting, buffer otherwise) via our own fields, not
            -- the native one we temporarily hide.
            local targetIndex = specCombine.fillUnitIndex
            if not specCombine.nonStopCottonUnloading then
                targetIndex = specCombine.nonStopCottonBufferIndex
            end
            local freeCapacity = self:getFillUnitFreeCapacity(targetIndex)
            if freeCapacity ~= nil and freeCapacity > 0 then
                return self
            end
        end

    return baseVerifyCombine(self, fruitType, outputFillType)
    end
end

-- Buffer fills first (the permanent default intake target below), then once it's
-- completely full, intake redirects to the main chamber directly until THAT'S full too
-- -- matching round-baler pickup redirect (Baler.lua:2023-2032,
-- fillMainUnitAfterOverload) and Surfin's own description of how JD's real cp690 behaves.
--
-- This is the SAME approach tried and abandoned on 2026-09-15 after it caused
-- bale-explosion bugs -- but the actual cause of those was a separate, since-fixed bug:
-- finishBale() never clears the chamber's fill level for hasUnloadingAnimation balers,
-- so re-adding crop to an already-full chamber spawned a duplicate bale every single
-- tick. That's fixed now (the exit check below returns before ever touching an
-- already-full chamber), so redirecting intake here again should be safe.
--
-- Also dropped the earlier "wait for the door to finish closing" condition from the
-- EXIT trigger this time (it was used for a different reason before). Once the chamber
-- is genuinely full, the buffer needs to become available again immediately -- delaying
-- it means any crop cut during the eject animation has nowhere to go at all and is lost
-- at the header, which is worse than the minor visual oddity the door-wait avoided.
function NonStopCotton.balerOnUpdateTick(vehicle, dt)
    local specCombine = vehicle.spec_combine
    if specCombine == nil or not specCombine.nonStopCottonFitted then
        return
    end

    local bufferIndex = specCombine.nonStopCottonBufferIndex
    local chamberIndex = specCombine.fillUnitIndex

    -- Latch: don't start the redirect until the buffer is completely full. Matches
    -- native Baler.lua's spec.buffer.unloadingStarted for round balers.
    if not specCombine.nonStopCottonUnloading then
        if vehicle:getFillUnitFreeCapacity(bufferIndex) > 0 then
            return
        end
        specCombine.nonStopCottonUnloading = true
        -- Hide the buffer from native intake (Combine.lua:1455-1460 checks
        -- spec.bufferFillUnitIndex fresh every tick) so fresh crop goes straight to the
        -- main chamber instead of topping the buffer back up. Restored below once the
        -- main chamber is full.
        specCombine.bufferFillUnitIndex = nil

        debugLog("REDIRECT START buffer=%.0f/%.0f chamber=%.0f/%.0f bales=%d",
            vehicle:getFillUnitFillLevel(bufferIndex), vehicle:getFillUnitCapacity(bufferIndex),
            vehicle:getFillUnitFillLevel(chamberIndex), vehicle:getFillUnitCapacity(chamberIndex),
            #(vehicle.spec_baler.bales or {}))
    end

    -- Exit once the main chamber is genuinely full -- not once the buffer empties.
    -- That's what keeps intake feeding the main chamber directly for the WHOLE redirect
    -- window (however long it takes to fill), not just for the few seconds the buffer
    -- itself takes to drain. This also doubles as the guard against the bale-explosion
    -- bug: once we return here, nothing below ever touches an already-full chamber.
    local chamberFreeCapacity = vehicle:getFillUnitFreeCapacity(chamberIndex)
    if chamberFreeCapacity ~= nil and chamberFreeCapacity <= 0 then
        specCombine.nonStopCottonUnloading = false
        specCombine.bufferFillUnitIndex = bufferIndex
        debugLog("REDIRECT STOP (chamber full) chamber=%.0f/%.0f bales=%d",
            vehicle:getFillUnitFillLevel(chamberIndex), vehicle:getFillUnitCapacity(chamberIndex),
            #(vehicle.spec_baler.bales or {}))
        return
    end

    local bufferLevel = vehicle:getFillUnitFillLevel(bufferIndex)
    if bufferLevel <= 0 then
        -- Nothing left to actively drain, but STAY in redirect mode -- intake keeps
        -- feeding the chamber directly (buffer's still hidden) until it fills up on its
        -- own. This is the actual behavior change from the old version, which exited
        -- here instead and went straight back to buffer-first.
        return
    end

    local amount = dt * (vehicle:getFillUnitCapacity(bufferIndex) / specCombine.nonStopCottonUnloadingTime)
    amount = math.min(amount, bufferLevel)
    local fillType = vehicle:getFillUnitFillType(bufferIndex)
    local farmId = vehicle:getOwnerFarmId()

    local chamberBefore = vehicle:getFillUnitFillLevel(chamberIndex)

    -- Add to the chamber FIRST and trust its real, post-clamp return value, rather than
    -- pre-computing how much will fit from a getFillUnitFreeCapacity() snapshot and
    -- removing that much from the buffer up front -- a snapshot taken before both calls
    -- can go stale if anything else touches the chamber in between (native intake,
    -- while the buffer's hidden, is also adding to this same chamber). Removing only
    -- what the chamber actually confirmed it accepted means nothing can be silently
    -- destroyed.
    local added = vehicle:addFillUnitFillLevel(farmId, chamberIndex, amount, fillType, ToolType.UNDEFINED)
    if added > 0 then
        vehicle:addFillUnitFillLevel(farmId, bufferIndex, -added, fillType, ToolType.UNDEFINED)
    end

    debugLog(
        "tick dt=%d amount=%.2f added=%.2f buffer=%.1f chamberBefore=%.1f chamberAfter=%.1f bales=%d",
        dt, amount, added, vehicle:getFillUnitFillLevel(bufferIndex), chamberBefore,
        vehicle:getFillUnitFillLevel(chamberIndex), #(vehicle.spec_baler.bales or {}))
end

function NonStopCotton.consoleInfo()
    if g_currentMission == nil or g_currentMission.vehicleSystem == nil then
        return "No mission loaded."
    end

    local out = {}
    local found = 0

    for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
        local specCombine = vehicle.spec_combine
        if specCombine ~= nil and specCombine.nonStopCottonFitted then
            found = found + 1
            local bufferIndex = specCombine.nonStopCottonBufferIndex
            local chamberIndex = specCombine.fillUnitIndex

            table.insert(out, string.format("--- %s", tostring(vehicle.configFileNameClean)))
            table.insert(out, string.format("  buffer  : %.0f / %.0f l  (free %.0f)",
                vehicle:getFillUnitFillLevel(bufferIndex) or 0,
                vehicle:getFillUnitCapacity(bufferIndex) or 0,
                vehicle:getFillUnitFreeCapacity(bufferIndex) or 0))
            table.insert(out, string.format("  chamber : %.0f / %.0f l",
                vehicle:getFillUnitFillLevel(chamberIndex) or 0,
                vehicle:getFillUnitCapacity(chamberIndex) or 0))

            local specCutter = vehicle.spec_cutter
            table.insert(out, string.format("  cutter  : lowered=%s  allowRaised=%s",
                tostring(vehicle:getIsLowered(true)),
                tostring(specCutter ~= nil and specCutter.allowCuttingWhileRaised)))
            
            table.insert(out, string.format("  moving  : direction=%s", tostring(vehicle.movingDirection)))
            
            local specWorkArea = vehicle.spec_workArea
            if specWorkArea ~= nil then
                for _, workArea in ipairs(specWorkArea.workAreas) do
                    local groundActive = "n/a"
                    if workArea.groundReferenceNode ~= nil then
                        groundActive = tostring(vehicle:getIsGroundReferenceNodeActive(workArea.groundReferenceNode))
                    end

                    table.insert(out, string.format("  workArea:  type=%s onlyLowered=%s groundContact=%s disableBack=%s groundActive=%s",
                        tostring(workArea.type),
                        tostring(workArea.onlyActiveWhenLowered),
                        tostring(workArea.requiresGroundContact),
                        tostring(workArea.disableBackwards),
                        groundActive))

                    table.insert(out, string.format("  isActive: %s", tostring(vehicle:getIsWorkAreaActive(workArea))))
                end
            end
        end
    end

    if found == 0 then
        return "No NonStopCotton-fitted balers found."
    end

    return table.concat(out, "\n")
end

-- Some vehicles (JD cp690) ship a native pre-chamber already, so shouldApply correctly
-- skips them (nonStopBaling is already true, and fitting a second buffer on top would
-- conflict with it). But the native buffer is sized flat in the vehicle's own XML -- JD's
-- is 2500L -- with no awareness of the actual bale capacity.
--
-- FIRST ATTEMPT, WRONG: read the main chamber's capacity once and set the buffer's
-- .capacity to that number directly. Looked right on Case cotton, broke on a lavender bale
-- from MountainHill: the buffer got stuck at 30000L (whatever the main chamber's capacity
-- happened to read at that one moment) while the actual lavender bale only holds 15000L, so
-- the buffer filled past what a single bale could absorb. Real bale capacity is not a fixed
-- XML number -- BaleManager:getBaleCapacityByBaleIndex looks it up per fill type, and it can
-- genuinely differ crop to crop and mod to mod. A number captured once at load time goes
-- stale the moment a different crop's real capacity differs from whatever was loaded then.
--
-- CORRECT: set spec.buffer.capacityPercentage instead of touching .capacity directly.
-- Baler:onChangedFillType (Baler.lua:1131) already reads this every time the fill type
-- changes and rescales the buffer to baleCapacity * capacityPercentage -- the same dynamic
-- mechanism NonStopBaler and NonStopCotton's own from-scratch buffers already rely on for
-- exactly this reason. 1.0 keeps the buffer continuously matched to the CURRENT bale
-- capacity, whatever crop is actually loaded, instead of a one-time snapshot.
function NonStopCotton.installNativeBufferResize(vehicle)
    local specBaler = vehicle.spec_baler
    if specBaler == nil or specBaler.buffer == nil then
        return false
    end

    -- Belt and suspenders: nonStopBalerFitted marks a buffer NonStopBaler.lua itself fit
    -- (NonStopBaler.lua, "Marks a pre-chamber as OURS"). shouldApply already can't reach
    -- this function for a vehicle NonStopBaler.lua would touch (it requires spec_combine,
    -- which NonStopBaler.shouldApply's own pickup-work-area check excludes), but resizing
    -- a buffer we already sized correctly ourselves is never the intent here -- only a
    -- genuinely native, XML-authored one.
    if specBaler.nonStopBalerFitted then
        return false
    end

    if specBaler.buffer.fillUnitIndex == nil then
        return false
    end

    -- Already dynamic (a map, another mod, or a future GIANTS update already gave it a
    -- ratio) -- nothing to do.
    if specBaler.buffer.capacityPercentage ~= nil then
        return false
    end

    specBaler.buffer.capacityPercentage = 1.0

    debugLog("switched %s's native buffer to dynamic sizing (matches 100%% of the current " ..
        "bale capacity, whatever crop is loaded)", tostring(vehicle.configFileNameClean))

    return true
end

function NonStopCotton.balerOnLoad(vehicle, savegame)
    local ok, reason = NonStopCotton.shouldApply(vehicle)
    debugLog("%s: %s (%s)", tostring(vehicle.configFileNameClean), tostring(ok), tostring(reason))

    if not ok then
        if reason == "baler already has native non-stop support" then
            NonStopCotton.installNativeBufferResize(vehicle)
        end
        return
    end
    local specFU = vehicle.spec_fillUnit
    local specCombine = vehicle.spec_combine
    local main = specFU.fillUnits[specCombine.fillUnitIndex]
    if main == nil then
        return
    end
    
    local baseCapacity = main.capacity
    if baseCapacity == nil or baseCapacity == math.huge or baseCapacity <= 0 then
        baseCapacity = 4000
    end
    baseCapacity = baseCapacity * NonStopCotton.BUFFER_CAPACITY_PCT

    local bufferIndex = #specFU.fillUnits + 1
    table.insert(specFU.fillUnits, NonStopBaler.buildBufferFillUnit(vehicle, main,bufferIndex, baseCapacity, "SQUAREBALE_COTTON"))

    specCombine.bufferFillUnitIndex = bufferIndex
    specCombine.nonStopCottonBufferIndex = bufferIndex

    -- specCombine.bufferUnloadingTime is NOT ours -- it's read by a second, entirely
    -- native drain in Combine.lua (line ~493) that fires whenever cutting has been idle
    -- for a moment, draining the buffer into the main chamber completely independently
    -- of our own latch below. Its own schema comment says so outright: "Will be emptied
    -- if stopped to harvest." We only just found this tonight -- every time we set this
    -- field for OUR OWN drain math, we were ALSO configuring that separate system,
    -- which has no idea our latch exists and doesn't wait for the buffer to be full.
    -- Two uncoordinated drains fighting over the same fill unit is what caused the
    -- lag/explosions, especially right when harvesting paused (matches exactly what was
    -- observed: stopping the harvester visibly triggered an instant transfer).
    --
    -- Fix: neuter native's copy (math.huge -> its own drain amount rounds to ~0) and
    -- keep our own rate in a field name only WE read, so the two systems can never
    -- collide again.
    specCombine.bufferUnloadingTime = math.huge
    specCombine.nonStopCottonUnloadingTime = (baseCapacity / NonStopCotton.OVERLOAD_RATE_LPS) * 1000
    specCombine.turnOffWhenFull = false
    specCombine.nonStopCottonFitted = true
    specCombine.nonStopCottonUnloading = false

    NonStopCotton.installWorkAreaGuard(vehicle)
    NonStopCotton.installCombineGuard(vehicle)
    
    debugLog("fitted buffer to %s: unit %s, %s l", tostring(vehicle.configFileNameClean), tostring(bufferIndex), tostring(baseCapacity))
end

-- Combine:onPostLoad (native) automatically links a main/buffer pair for HUD purposes
-- the instant it sees spec.bufferFillUnitIndex set: buffer.parentUnitOnHud = main's
-- index, main.childUnitOnHud = buffer's index. That's built for vanilla's merged
-- single-bar-with-nested-segment display -- FillUnit:getFillLevelInformation forces a
-- unit's displayed capacity to 0 whenever parentUnitOnHud is set, which is why the
-- buffer bar was showing real liters but stuck at 0%. JD's cp690 doesn't use
-- bufferFillUnitIndex at all (its two chambers are just ordinary fill units), which is
-- why its two bars are fully separate. Since our balerOnLoad runs before Combine's own
-- onPostLoad, we get pulled into that link by accident -- undo it right after so the
-- two bars go back to being independent.
function NonStopCotton.combineOnPostLoad(vehicle, savegame)
    local specCombine = vehicle.spec_combine
    if specCombine == nil or not specCombine.nonStopCottonFitted then
        return
    end

    local main = vehicle:getFillUnitByIndex(specCombine.fillUnitIndex)
    local buffer = vehicle:getFillUnitByIndex(specCombine.bufferFillUnitIndex)

    if main ~= nil then
        main.childUnitOnHud = nil
    end
    if buffer ~= nil then
        buffer.parentUnitOnHud = nil
    end
end

-- Baler:onChangedFillType (Baler.lua:1138) rescales the MAIN chamber's own capacity on
-- every fill-type change, unconditionally, using BaleManager:getBaleCapacityByBaleIndex --
-- which pulls straight from each crop's own bale XML file. Confirmed genuinely different
-- per crop on MountainHill (maps/objects/bales/.../*.xml): cotton bales are 20000L, hemp/
-- tobacco/lavender are 30000L. Our own buffer's capacity was only ever read ONCE, in
-- balerOnLoad, before any crop has ever been loaded -- always the raw XML default, never
-- a crop-rescaled value. Same "static snapshot goes stale" shape as the original JD
-- buffer-resize bug, just on our own synthetic Case buffer instead of a native one.
--
-- Fix: hook the same event ourselves and keep the buffer's capacity (and our own drain
-- rate, which is also sized off it) tracking the chamber's CURRENT capacity, whatever
-- crop that turns out to be.
function NonStopCotton.balerOnChangedFillType(vehicle, fillUnitIndex, fillTypeIndex, oldFillTypeIndex)
    local specCombine = vehicle.spec_combine
    if specCombine == nil or not specCombine.nonStopCottonFitted then
        return
    end

    -- Only care about the MAIN chamber changing -- that's the one native code just
    -- rescaled. The buffer's own fillType changes too (it holds real crop), but its
    -- capacity should always be derived FROM the chamber, never independently.
    if fillUnitIndex ~= specCombine.fillUnitIndex then
        return
    end

    local chamberCapacity = vehicle:getFillUnitCapacity(specCombine.fillUnitIndex)
    if chamberCapacity == nil or chamberCapacity == math.huge or chamberCapacity <= 0 then
        return
    end

    local newBufferCapacity = chamberCapacity * NonStopCotton.BUFFER_CAPACITY_PCT

    -- onChangedFillType fires repeatedly for the SAME fill type during active harvesting
    -- -- confirmed live, tens of calls a second with an identical capacity each time
    -- (see HANDOFF.md, the "storm"). Every one of those was recomputing and printing
    -- here even though nothing was actually changing, which is what was flooding the
    -- log. setFillUnitCapacity below already no-ops on an unchanged value
    -- (FillUnit.lua:860) -- the real fix is to not even get that far when the capacity
    -- we'd set matches what's already there.
    --
    -- Read/write nonStopCottonBufferIndex here, NOT bufferFillUnitIndex -- the latter is
    -- deliberately nil'd out for the whole redirect window (balerOnUpdateTick, hides the
    -- buffer from native intake). This function fires from live crop hitting the chamber
    -- during a redirect just as often as during normal buffer-filling, so reading the
    -- native field here silently no-ops the resize (getFillUnitCapacity(nil) /
    -- setFillUnitCapacity(nil, ...) both do nothing) every time it fires mid-redirect --
    -- the buffer's real capacity gets stuck at whatever it was before that redirect
    -- started instead of tracking the current crop. Same "check the real target, not the
    -- one we temporarily hide" rule installWorkAreaGuard/installCombineGuard already
    -- follow, just missed here originally.
    if newBufferCapacity == vehicle:getFillUnitCapacity(specCombine.nonStopCottonBufferIndex) then
        return
    end

    -- noEventSend = false so clients stay in sync. Shrinking below the buffer's current
    -- contents doesn't clamp fillLevel (same caveat NonStopBaler.refitVehicle already
    -- documents) -- self-correcting, our own drain empties the overfull buffer into the
    -- chamber as soon as it's triggered.
    vehicle:setFillUnitCapacity(specCombine.nonStopCottonBufferIndex, newBufferCapacity, false)
    specCombine.nonStopCottonUnloadingTime = (newBufferCapacity / NonStopCotton.OVERLOAD_RATE_LPS) * 1000

    debugLog("%s: main chamber capacity now %.0f l, resized buffer to %.0f l",
        tostring(vehicle.configFileNameClean), chamberCapacity, newBufferCapacity)
end

-- ===========================================================================
-- Install
-- ===========================================================================

if Combine ~= nil and Baler ~= nil then
    Baler.onLoad = Utils.appendedFunction(Baler.onLoad, NonStopCotton.balerOnLoad)
    Baler.onUpdateTick = Utils.appendedFunction(Baler.onUpdateTick, NonStopCotton.balerOnUpdateTick)
    Combine.onPostLoad = Utils.appendedFunction(Combine.onPostLoad, NonStopCotton.combineOnPostLoad)
    Baler.onChangedFillType = Utils.appendedFunction(Baler.onChangedFillType, NonStopCotton.balerOnChangedFillType)
    addConsoleCommand("ncInfo", "Show buffer/chamber fill levels for NonStopCotton-fitted balers", "consoleInfo", NonStopCotton)
    print("[NonStopCotton] loaded")

else
    print("[NonStopCotton] Combine or Baler not found, skipping NonStopCotton")
end

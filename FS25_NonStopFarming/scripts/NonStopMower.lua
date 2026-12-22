-- Mower "field only" toggle.
--
-- A key switches a mower between cutting everything (the base game) and "field only",
-- which leaves alone the meadow grass and decoration plants that are not on field ground.
--
-- Build plan, decisions and the game-source findings: MOWER_FIELD_ONLY_PLAN.md.
--
-- Steps 1 to 4 of the plan: the key, saved per mower, synced in multiplayer.
--
-- HOW IT WORKS
--
-- The mower asks the game to cut once per crop, through
--     FSDensityMapUtil.updateMowerArea(crop, ..., limitToField)        Mower.lua:475
-- limitToField is the game's own "field only" switch. The game sets it only while an AI
-- helper drives (Mower.lua:473). When the player asks for field only, we make the game's
-- cut call ourselves with that switch on (see NonStopMower.cut for why we do not just
-- pass it down).
--
-- We do NOT replace Mower.processMowerArea. Every vehicle keeps its own copy of that
-- function from the moment it is created (WorkArea.lua:404), so a replacement made here
-- might never be called. updateMowerArea is looked up by name on every call, so wrapping
-- it always takes effect.
--
-- The wrapper has no idea which mower is calling it. So each mower says "it is me, and
-- this is my mode" just before its work areas are processed, and takes that back just
-- after (onStartWorkAreaProcessing / onEndWorkAreaProcessing, WorkArea.lua:209 and :326;
-- nothing between those two can skip the second one).
--
-- MULTIPLAYER
--
-- The cut runs on the host AND on players near the mower (Mower.lua:456), so every
-- machine must agree on the mode. A key press sends NonStopMowerFieldOnlyEvent to the
-- host, which applies it and passes it on to everyone else. A player who joins later is
-- sent each mower's mode when that mower first reaches them (onWriteStream/onReadStream).

NonStopMower = {}

NonStopMower.MOD_NAME = g_currentModName

-- Set between a mower's onStartWorkAreaProcessing and onEndWorkAreaProcessing.
NonStopMower.activeVehicle = nil
NonStopMower.activeFieldOnly = false

-- One key press must flip the mode once, however many mowers are attached and however
-- many of them the game hands the press to. Presses closer together than this are one.
NonStopMower.TOGGLE_DEBOUNCE_MS = 250
NonStopMower.lastToggleTime = -math.huge

-- The cut log adds up for this long, then writes one line per mower and crop.
NonStopMower.LOG_INTERVAL_MS = 1000

local function log(fmt, ...)
    print(string.format("[NonStopMower] " .. fmt, ...))
end

-- Routine activity. Silent unless the mod's Debug setting is on. NonStopBaler.lua loads
-- first and owns that setting; if it is somehow missing we stay silent.
local function debugEnabled()
    return NonStopBaler ~= nil and NonStopBaler.settings ~= nil
        and NonStopBaler.settings.debugLogging == true
end

local function debugLog(fmt, ...)
    if debugEnabled() then
        log(fmt, ...)
    end
end

local function vehicleLabel(vehicle)
    if vehicle == nil then
        return "?"
    end
    if vehicle.getFullName ~= nil then
        return tostring(vehicle:getFullName())
    end
    return tostring(vehicle.configFileName)
end

local function modeText(fieldOnly)
    return fieldOnly and "field only" or "everything"
end

-- =============================================================================
-- Multiplayer event
-- =============================================================================
--
-- Same shape as NonStopBalerWrappingEvent (NonStopBaler.lua:583-615), which is tested in
-- two-machine multiplayer.

NonStopMowerFieldOnlyEvent = {}
local NonStopMowerFieldOnlyEvent_mt = Class(NonStopMowerFieldOnlyEvent, Event)
InitEventClass(NonStopMowerFieldOnlyEvent, "NonStopMowerFieldOnlyEvent")

function NonStopMowerFieldOnlyEvent.emptyNew()
    return Event.new(NonStopMowerFieldOnlyEvent_mt)
end

function NonStopMowerFieldOnlyEvent.new(vehicle, state)
    local self = NonStopMowerFieldOnlyEvent.emptyNew()
    self.vehicle = vehicle
    self.state = state
    return self
end

function NonStopMowerFieldOnlyEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.readNodeObject(streamId)
    self.state = streamReadBool(streamId)
    self:run(connection)
end

function NonStopMowerFieldOnlyEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.vehicle)
    streamWriteBool(streamId, self.state)
end

function NonStopMowerFieldOnlyEvent:run(connection)
    -- The mower may have been sold or removed while the message was on its way.
    if self.vehicle == nil or self.vehicle.isDeleted or self.vehicle.spec_mower == nil then
        return
    end

    NonStopMower.setFieldOnly(self.vehicle, self.state, true)

    -- Arrived at the host from a player: pass it on to everyone except that player.
    if not connection:getIsServer() then
        g_server:broadcastEvent(NonStopMowerFieldOnlyEvent.new(self.vehicle, self.state),
            nil, connection, self.vehicle)
    end
end

-- =============================================================================
-- Mode
-- =============================================================================

function NonStopMower.getFieldOnly(vehicle)
    local spec = vehicle ~= nil and vehicle.spec_mower or nil
    return spec ~= nil and spec.nonStopFieldOnly == true
end

--- Every mower on the same tractor as this one, this one included.
-- A self-propelled mower (Krone BiG M 450) is its own root and is returned on its own.
function NonStopMower.getMowersInChain(vehicle)
    local mowers = {}
    local root = vehicle.rootVehicle or vehicle

    local children = root.getChildVehicles ~= nil and root:getChildVehicles() or nil
    if children ~= nil then
        for _, child in pairs(children) do
            if child.spec_mower ~= nil then
                table.insert(mowers, child)
            end
        end
    end

    -- The list should already hold the mower we started from. If the game's list was
    -- missing or built differently than expected, never lose that one.
    local found = false
    for _, mower in ipairs(mowers) do
        if mower == vehicle then
            found = true
            break
        end
    end
    if not found and vehicle.spec_mower ~= nil then
        table.insert(mowers, vehicle)
    end

    return mowers
end

--- Is this mower in its working position?
-- Foldable:getIsUnfolded (Foldable.lua:936) answers true for a machine with nothing to
-- fold, and a mower with no Foldable part at all has no such function. Both count as
-- ready, so a small fixed mower always gets the key.
function NonStopMower.getIsReady(vehicle)
    if vehicle.getIsUnfolded == nil then
        return true
    end
    return vehicle:getIsUnfolded() == true
end

--- Show the key only while the mower is unfolded (Surfin, 2026-11-14).
-- Called every tick, so it only talks to the input system when the answer changes.
-- Registering the key and showing it are separate: it stays registered so it can be
-- rebound in the controls menu, and is switched off and hidden while folded. Same
-- pattern as the game's Work mode key (WorkMode.lua:391-395).
function NonStopMower.updateActionEventState(vehicle)
    local spec = vehicle.spec_mower
    if spec == nil or spec.nonStopMowerActionEvents == nil then
        return
    end

    local actionEvent = spec.nonStopMowerActionEvents[InputAction.NSF_MOWER_FIELD_ONLY]
    if actionEvent == nil or actionEvent.actionEventId == nil then
        return
    end

    local ready = NonStopMower.getIsReady(vehicle)
    if spec.nonStopMowerKeyShown == ready then
        return
    end
    spec.nonStopMowerKeyShown = ready

    g_inputBinding:setActionEventActive(actionEvent.actionEventId, ready)
    g_inputBinding:setActionEventTextVisibility(actionEvent.actionEventId, ready)
end

--- The help-box (F1) text says what the key WILL do, like the plow's own key (Plow.lua:229-237).
-- Off: the plow's own text, "Limit to fields", in the player's language. On: the plow says
-- "Allow create fields", which is not what a mower does, so that one is ours.
function NonStopMower.updateActionEventText(vehicle)
    local spec = vehicle.spec_mower
    if spec == nil or spec.nonStopMowerActionEvents == nil then
        return
    end

    local actionEvent = spec.nonStopMowerActionEvents[InputAction.NSF_MOWER_FIELD_ONLY]
    if actionEvent ~= nil and actionEvent.actionEventId ~= nil then
        g_inputBinding:setActionEventText(actionEvent.actionEventId,
            spec.nonStopFieldOnly and "Allow mowing outside fields"
                                   or g_i18n:getText("action_limitToFields"))
    end
end

--- Set one mower's mode. Shaped like Plow:setPlowLimitToField (Plow.lua:446).
-- noEventSend = true when the change came from the network or the savegame, so it is
-- not sent out again.
function NonStopMower.setFieldOnly(vehicle, state, noEventSend)
    local spec = vehicle ~= nil and vehicle.spec_mower or nil
    if spec == nil then
        return
    end

    state = state == true
    if spec.nonStopFieldOnly == state then
        return
    end

    spec.nonStopFieldOnly = state
    NonStopMower.updateActionEventText(vehicle)

    if noEventSend ~= true then
        if g_server ~= nil then
            g_server:broadcastEvent(NonStopMowerFieldOnlyEvent.new(vehicle, state), nil, nil, vehicle)
        elseif g_client ~= nil then
            g_client:getServerConnection():sendEvent(NonStopMowerFieldOnlyEvent.new(vehicle, state))
        end
    end

    -- Always logged, not only in debug: it is one line per change, and it is how a test
    -- is checked without anyone having to judge the screen.
    log("'%s' now mows %s", vehicleLabel(vehicle), modeText(state))
end

--- Key handler. Flips every mower on the tractor to the same new mode.
function NonStopMower.actionToggleFieldOnly(vehicle)
    if vehicle == nil or vehicle.spec_mower == nil then
        return
    end

    -- The key is switched off while folded, but a press can still arrive in the tick
    -- before that takes hold.
    if not NonStopMower.getIsReady(vehicle) then
        return
    end

    -- Two mowers may each be handed the same key press. The first call does the work.
    local now = g_time or 0
    if now - NonStopMower.lastToggleTime < NonStopMower.TOGGLE_DEBOUNCE_MS then
        return
    end
    NonStopMower.lastToggleTime = now

    local newState = not NonStopMower.getFieldOnly(vehicle)
    local mowers = NonStopMower.getMowersInChain(vehicle)

    for _, mower in ipairs(mowers) do
        NonStopMower.setFieldOnly(mower, newState)
    end

    local text = "Limit to fields: " .. (newState and "on" or "off")
    if NonStopBaler ~= nil and NonStopBaler.notify ~= nil then
        NonStopBaler.notify(vehicle, text)
    end
    debugLog("key pressed on '%s': %d mower(s) set to %s",
        vehicleLabel(vehicle), #mowers, modeText(newState))
end

-- =============================================================================
-- Hooks on the Mower specialization
-- =============================================================================

function NonStopMower.mowerOnLoad(vehicle, savegame)
    local spec = vehicle.spec_mower
    if spec == nil then
        return
    end

    -- Off until the player asks, unless the savegame says otherwise.
    spec.nonStopFieldOnly = false

    -- savegame is nil for a mower bought from the shop, and on a joining player's
    -- machine (they get the mode from the host instead, see mowerOnReadStream).
    -- resetVehicles is the game's "reset vehicle" path, which starts the vehicle fresh.
    if savegame == nil or savegame.resetVehicles or savegame.xmlFile == nil then
        return
    end

    if not NonStopMower.ensureSavegameSchema() then
        return
    end

    -- savegame.key is the VEHICLE key here, vehicles.vehicle(N), so ".mower" is spelled
    -- out. saveToXMLFile below is handed a key that already ends in ".mower". Same split
    -- as the baler: see the note at NonStopBaler.lua:222.
    local path = savegame.key .. ".mower." .. NonStopMower.SAVEGAME_KEY .. "#fieldOnly"
    spec.nonStopFieldOnly = savegame.xmlFile:getValue(path, false) == true

    if spec.nonStopFieldOnly then
        log("'%s' loaded from savegame: mows field only", vehicleLabel(vehicle))
    end
end

--- A player is joining: tell them this mower's mode. Runs on the host, once per mower,
-- the moment that mower is first sent to the new player. Written after the game's own
-- Mower data, and read back in the same order below.
function NonStopMower.mowerOnWriteStream(vehicle, streamId, connection)
    streamWriteBool(streamId, NonStopMower.getFieldOnly(vehicle))
end

function NonStopMower.mowerOnReadStream(vehicle, streamId, connection)
    local state = streamReadBool(streamId)
    local spec = vehicle.spec_mower
    if spec ~= nil then
        -- The raw value only: the key is not registered yet, and nothing must be sent
        -- back to the host.
        spec.nonStopFieldOnly = state
        if state then
            debugLog("'%s' joined with mode field only", vehicleLabel(vehicle))
        end
    end
end

-- =============================================================================
-- Savegame
-- =============================================================================
--
-- Lands in vehicles.xml as
--     <vehicle ...>
--         <mower>
--             <nonStopFarming fieldOnly="true"/>
--         </mower>
-- Written only when true, so a mower nobody switched adds nothing to the savegame.
--
-- Mower has no save function of its own (Mower.registerEventListeners has none). The
-- game saves each part of a vehicle by calling saveToXMLFile on that part's table if it
-- exists, with the key vehicles.vehicle(N).<part name> (Vehicle.lua:1546-1551). The part
-- tables are the spec classes themselves (TypeManager.lua:228), so giving Mower a
-- saveToXMLFile here is enough for every mower, base game or mod.

NonStopMower.SAVEGAME_KEY = "nonStopFarming"

-- Compared by object, not a plain "done" flag: the schema is rebuilt for each mission,
-- so after quitting to the menu and loading another save a flag would lie.
NonStopMower.registeredSchema = nil

function NonStopMower.ensureSavegameSchema()
    local schema = Vehicle ~= nil and Vehicle.xmlSchemaSavegame or nil
    if schema == nil then
        return false
    end

    if NonStopMower.registeredSchema == schema then
        return true
    end

    -- Same form the game uses for its own parts, e.g. Plow.lua:57.
    schema:register(XMLValueType.BOOL,
        "vehicles.vehicle(?).mower." .. NonStopMower.SAVEGAME_KEY .. "#fieldOnly",
        "Non-Stop Farming: this mower mows field only", false)

    NonStopMower.registeredSchema = schema
    return true
end

function NonStopMower.mowerSaveToXMLFile(vehicle, xmlFile, key, usedModNames)
    local spec = vehicle.spec_mower
    if spec == nil or spec.nonStopFieldOnly ~= true then
        return
    end

    -- Writing a path the schema does not know is refused, attribute by attribute.
    if not NonStopMower.ensureSavegameSchema() then
        return
    end

    -- key already ends in ".mower".
    local path = key .. "." .. NonStopMower.SAVEGAME_KEY .. "#fieldOnly"
    xmlFile:setValue(path, true)
    debugLog("saved %s = true for '%s'", path, vehicleLabel(vehicle))
end

-- Mower:onRegisterActionEvents clears spec.actionEvents (Mower.lua:688), so we keep our
-- own table or ours would be wiped every time the mower re-registers.
function NonStopMower.mowerOnRegisterActionEvents(vehicle, isActiveForInput, isActiveForInputIgnoreSelection)
    if not vehicle.isClient then
        return
    end

    local spec = vehicle.spec_mower
    if spec == nil then
        return
    end

    spec.nonStopMowerActionEvents = spec.nonStopMowerActionEvents or {}
    vehicle:clearActionEventsTable(spec.nonStopMowerActionEvents)

    if not isActiveForInputIgnoreSelection then
        return
    end

    if InputAction.NSF_MOWER_FIELD_ONLY == nil or vehicle.addActionEvent == nil then
        return
    end

    -- Same call shape as the plow's own limit-to-field key (Plow.lua:807). addActionEvent,
    -- not addPoweredActionEvent: the mode can be changed with the engine off.
    local ok, actionEventId = vehicle:addActionEvent(spec.nonStopMowerActionEvents,
        InputAction.NSF_MOWER_FIELD_ONLY, vehicle, NonStopMower.actionToggleFieldOnly,
        false, true, false, true, nil)

    if ok and actionEventId ~= nil then
        g_inputBinding:setActionEventTextPriority(actionEventId, GS_PRIO_NORMAL)
        NonStopMower.updateActionEventText(vehicle)

        -- A fresh registration starts active and visible. Forget what we last told the
        -- input system so the folded check below is applied to this new one.
        spec.nonStopMowerKeyShown = nil
        NonStopMower.updateActionEventState(vehicle)
    end
end

function NonStopMower.mowerOnStartWorkAreaProcessing(vehicle)
    -- Always set, true or false, so one mower's mode can never leak into the next.
    NonStopMower.activeVehicle = vehicle
    NonStopMower.activeFieldOnly = NonStopMower.getFieldOnly(vehicle)
end

function NonStopMower.mowerOnEndWorkAreaProcessing(vehicle)
    NonStopMower.activeVehicle = nil
    NonStopMower.activeFieldOnly = false

    -- This runs every tick for an active mower, folded or not (WorkArea.lua:207-326),
    -- which makes it the place to keep the key in step with the fold state.
    if vehicle.isClient then
        NonStopMower.updateActionEventState(vehicle)
    end

    if debugEnabled() then
        NonStopMower.flushCutLog(vehicle)
    end
end

-- =============================================================================
-- The switch itself
-- =============================================================================

--- Wrapper around FSDensityMapUtil.updateMowerArea.
-- limitToField is the 8th argument (FSDensityMapUtil.lua, updateMowerArea).
function NonStopMower.updateMowerArea(superFunc, fruitType, sx, sz, wx, wz, hx, hz, limitToField, ...)
    local fieldOnly = NonStopMower.activeFieldOnly == true

    local vehicle = NonStopMower.activeVehicle
    if vehicle == nil or not debugEnabled() then
        return NonStopMower.cut(superFunc, fieldOnly, fruitType, sx, sz, wx, wz, hx, hz, limitToField, ...)
    end

    -- Debug only from here: keep every return value, look at the first, hand them all on.
    local results = table.pack(NonStopMower.cut(superFunc, fieldOnly, fruitType, sx, sz, wx, wz, hx, hz, limitToField, ...))
    NonStopMower.recordCut(vehicle, fruitType, results, fieldOnly)
    return table.unpack(results, 1, results.n)
end

--- Do the cut.
--
-- Mode off: hand the call on exactly as it arrived. Nothing about the mower changes.
--
-- Field only: do NOT hand it on. Call the game's cutFruitArea ourselves, with its
-- limitToField argument set.
--
-- WHY NOT JUST PASS limitToField = true DOWN THE CHAIN (what 1.7.5.0 to 1.7.5.2 did):
-- found in game on 2026-11-14. Courseplay (8.1.0.3, scripts/ai/controllers/
-- MowerController.lua) also replaces FSDensityMapUtil.updateMowerArea, and its version
-- always sets limitToField to false before calling on. Courseplay loads before this mod,
-- so its replacement sat between ours and the game: we passed true, it turned that into
-- false, and the edge was cut. A measuring build proved it: meadow on ground type 0 was
-- cut while we were passing true. 1.7.5.3 fixed it this way and was confirmed in game.
--
-- The line below is what the game's own updateMowerArea does when limitToField is true
-- (gameSourceFresh FSDensityMapUtil.lua:1971-1976): it skips the decoration plants and
-- makes this one call. Calling it ourselves works whichever order the mods load in.
-- If a game patch changes updateMowerArea, check this line against it again.
function NonStopMower.cut(superFunc, fieldOnly, fruitType, sx, sz, wx, wz, hx, hz, limitToField, ...)
    if fieldOnly and FSDensityMapUtil.cutFruitArea ~= nil then
        return FSDensityMapUtil.cutFruitArea(fruitType, sx, sz, wx, wz, hx, hz,
            true, false, nil, nil, true)
    end

    return superFunc(fruitType, sx, sz, wx, wz, hx, hz, limitToField, ...)
end

-- =============================================================================
-- Cut log (Debug setting only)
-- =============================================================================

--- Add one cutting call to this mower's running totals.
--
-- cutFruitArea gives back a single 0 when the crop is not under the mower at all, and
-- twelve values when it is (gameSourceFresh FSDensityMapUtil.lua:95 and :199). So "more
-- than one value, and the first is 0" means: the crop was there and nothing was cut.
-- That is what a protected edge looks like.
function NonStopMower.recordCut(vehicle, fruitType, results, limited)
    local spec = vehicle.spec_mower
    if spec == nil or results.n <= 1 then
        return
    end

    spec.nonStopCutLog = spec.nonStopCutLog or {}
    local entry = spec.nonStopCutLog[fruitType]
    if entry == nil then
        entry = { area = 0, cutCalls = 0, blockedCalls = 0 }
        spec.nonStopCutLog[fruitType] = entry
    end
    entry.limited = limited

    local area = tonumber(results[1]) or 0
    if area > 0 then
        entry.area = entry.area + area
        entry.cutCalls = entry.cutCalls + 1
    else
        entry.blockedCalls = entry.blockedCalls + 1
    end
end

--- Write the totals at most once per LOG_INTERVAL_MS, then start again.
function NonStopMower.flushCutLog(vehicle)
    local spec = vehicle.spec_mower
    if spec == nil or spec.nonStopCutLog == nil or next(spec.nonStopCutLog) == nil then
        return
    end

    local now = g_time or 0
    if now - (spec.nonStopCutLogTime or 0) < NonStopMower.LOG_INTERVAL_MS then
        return
    end
    spec.nonStopCutLogTime = now

    for fruitType, entry in pairs(spec.nonStopCutLog) do
        local desc = g_fruitTypeManager:getFruitTypeByIndex(fruitType)
        local name = desc ~= nil and tostring(desc.name) or tostring(fruitType)

        log("cut '%s' crop=%s mode=%s area=%.0f cutCalls=%d presentButNotCut=%d",
            vehicleLabel(vehicle), name, modeText(entry.limited),
            entry.area, entry.cutCalls, entry.blockedCalls)
    end

    spec.nonStopCutLog = {}
end

-- =============================================================================
-- Console
-- =============================================================================

--- nsmInfo: every mower in the world and its mode.
function NonStopMower:consoleInfo()
    local lines = {}

    if g_currentMission ~= nil and g_currentMission.vehicleSystem ~= nil then
        for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
            if vehicle.spec_mower ~= nil then
                table.insert(lines, string.format("  %s: %s",
                    vehicleLabel(vehicle), modeText(NonStopMower.getFieldOnly(vehicle))))
            end
        end
    end

    if #lines == 0 then
        return "No mowers found."
    end

    table.sort(lines)
    return string.format("Mowers (%d):\n%s", #lines, table.concat(lines, "\n"))
end

-- =============================================================================
-- Install
-- =============================================================================

local function modVersion()
    if g_modManager ~= nil and g_modManager.getModByName ~= nil and NonStopMower.MOD_NAME ~= nil then
        local mod = g_modManager:getModByName(NonStopMower.MOD_NAME)
        if mod ~= nil and mod.version ~= nil then
            return tostring(mod.version)
        end
    end
    return "unknown"
end

if Mower ~= nil and FSDensityMapUtil ~= nil and FSDensityMapUtil.updateMowerArea ~= nil then
    -- These are event listeners. The game looks them up by name on the Mower table each
    -- time it raises the event (SpecializationUtil.raiseEvent), so adding to them here
    -- reaches every mower type, base game or mod.
    Mower.onLoad = Utils.appendedFunction(Mower.onLoad, NonStopMower.mowerOnLoad)
    Mower.onRegisterActionEvents = Utils.appendedFunction(Mower.onRegisterActionEvents,
        NonStopMower.mowerOnRegisterActionEvents)
    Mower.onStartWorkAreaProcessing = Utils.appendedFunction(Mower.onStartWorkAreaProcessing,
        NonStopMower.mowerOnStartWorkAreaProcessing)
    Mower.onEndWorkAreaProcessing = Utils.appendedFunction(Mower.onEndWorkAreaProcessing,
        NonStopMower.mowerOnEndWorkAreaProcessing)

    -- Joining players. Both are Mower's own listeners (Mower.lua:279, :291); ours runs
    -- after the game's in both, so the read order matches the write order.
    if Mower.onWriteStream ~= nil and Mower.onReadStream ~= nil then
        Mower.onWriteStream = Utils.appendedFunction(Mower.onWriteStream, NonStopMower.mowerOnWriteStream)
        Mower.onReadStream = Utils.appendedFunction(Mower.onReadStream, NonStopMower.mowerOnReadStream)
    else
        log("WARNING: Mower.onWriteStream/onReadStream missing; a player who joins may see " ..
            "the wrong mowing mode until someone presses the key")
    end

    -- Saving. If some other mod already gave Mower a save function, add to it rather
    -- than replace it.
    if Mower.saveToXMLFile ~= nil then
        Mower.saveToXMLFile = Utils.appendedFunction(Mower.saveToXMLFile, NonStopMower.mowerSaveToXMLFile)
    else
        Mower.saveToXMLFile = NonStopMower.mowerSaveToXMLFile
    end

    -- Register the save path in the same pass the game fills that schema: once, after
    -- mods load, before any vehicle exists. Same place NonStopBaler.lua:2055 uses.
    if Vehicle ~= nil and Vehicle.postInit ~= nil then
        Vehicle.postInit = Utils.appendedFunction(Vehicle.postInit, function()
            if not NonStopMower.ensureSavegameSchema() then
                log("WARNING: savegame schema unavailable; mower modes will not be saved")
            end
        end)
    end

    -- Wrapped by hand, not with Utils.overwrittenFunction: that helper is made for
    -- methods and puts the old function SECOND, after "self" (gameSource2 Utils.lua:394).
    -- This is a plain function with no self, so its first argument (the crop) would land
    -- in the wrong place.
    local baseUpdateMowerArea = FSDensityMapUtil.updateMowerArea
    FSDensityMapUtil.updateMowerArea = function(...)
        return NonStopMower.updateMowerArea(baseUpdateMowerArea, ...)
    end

    addConsoleCommand("nsmInfo", "List mowers and whether each mows everything or field only",
        "consoleInfo", NonStopMower)

    log("loaded, mod version %s (field-only toggle: saved per mower, multiplayer sync)", modVersion())
else
    log("Mower or FSDensityMapUtil.updateMowerArea not found, field-only toggle not installed")
end

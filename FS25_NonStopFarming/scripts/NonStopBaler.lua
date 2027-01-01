--
-- NonStopBaler
--
-- Retrofits the base game's built-in "non-stop baling" buffer onto round balers that
-- did not ship with one, so the pickup keeps working while a finished bale is ejected.
--
-- HOW THIS WORKS
--
-- FS25's Baler specialization already implements the whole pre-chamber mechanic. It is
-- gated behind one line in Baler:onLoad:
--
--     spec.nonStopBaling = spec.buffer.fillUnitIndex ~= nil        -- Baler.lua:591
--
-- and the stop-and-wait behaviour we are removing lives in Baler:getIsWorkAreaActive:
--
--     if spec.hasUnloadingAnimation and not spec.nonStopBaling then
--         if #spec.bales > 0 or spec.unloadingState ~= Baler.UNLOADING_CLOSED then
--             return false                                         -- Baler.lua:2384
--         end
--     end
--
-- Everything the buffer path touches is either a plain Lua table or an optional,
-- nil-guarded visual (dummy bale node, overload animation, effects, sounds). So all we
-- have to do is append a second fill unit and populate spec.buffer ourselves. No i3d
-- work, no Giants Editor, no per-baler XML patching.
--
-- Verified against decompiled dataS/scripts (Baler.lua, FillUnit.lua, FillVolume.lua,
-- SpecializationUtil.lua, SoundManager.lua). Line references above are to that source.
--

NonStopBaler = {}

NonStopBaler.MOD_NAME = g_currentModName
NonStopBaler.MOD_DIR = g_currentModDirectory

-- The settings file in the savegame folder. Renamed together with the zip on 2026-12-31: a
-- save that only has the old file is still read (getSettingsReadPath), and its next save
-- writes the new one.
NonStopBaler.FILE_NAME = "FS25_SCG_NonStopFarming.xml"
NonStopBaler.OLD_FILE_NAME = "FS25_NonStopFarming.xml"

-- The zip names this mod had before. Switched on next to this one, both would hook the same
-- machines (see warnAboutOldCopy).
NonStopBaler.OLD_MOD_NAMES = { "FS25_NonStopFarming", "FS25_NonStopRoundBaler" }

-- Buffer capacity as a fraction of the bale chamber's own capacity. 1.0 means the
-- buffer can hold a full bale's worth before it starts draining into the main chamber;
-- 0.7 means shorter, more frequent fill-buffer/drain-to-main cycles. Matches
-- NonStopCotton.BUFFER_CAPACITY_PCT -- keep the two in sync.
NonStopBaler.BUFFER_CAPACITY_PCT = 0.7

NonStopBaler.settings = {
    -- Master switch. Per-baler <baler> entries override this in both directions.
    enabled = true,

    -- Fixed. No longer configurable -- see HANDOFF.md 2026-09-13 for why.
    overloadingDuration = 2500,
    overloadingStartFillLevelPct = 1.0,

    -- After the buffer has emptied, keep feeding the main chamber directly instead of
    -- routing everything through the buffer. Slightly smoother, slightly less realistic.
    fillMainUnitAfterOverload = true,

    -- Square balers with an eject cycle can use this too; off by default because most of
    -- them do not visibly stop. An explicit <baler> entry bypasses this check.
    applyToSquareBalers = false,

    -- Baler-wrapper combos. OFF by default, and that default is deliberate.
    --
    -- The non-stop bale handoff assumes a dynamic mount platform (Baler.lua:1281:
    -- "mount the bale directly to the bale dropper since we never stop moving"). A
    -- wrapper combo that is not configured with one has nothing catching the bale once
    -- we remove the stop, so it gets released while the machine is still rolling and the
    -- next bale collides with it. Baler:isUnloadingAllowed also branches on
    -- spec_baleWrapper and defers to allowsGrabbingBale (Baler.lua:1720), which our
    -- overload gate knows nothing about.
    --
    -- An explicit <baler enabled="true"> entry still overrides this if you want to
    -- experiment on a specific machine.
    applyToWrapperBalers = false,

    -- Let any baler eject a part-formed bale, not just the few whose XML allows it.
    --
    -- The engine implements this fully already and gates it on two attributes that default
    -- to off (Baler.lua:481-482). See installEarlyUnload.
    -- OFF by default. 1.1.0.0 had no early unload and wrapping worked; 1.2.0.0 added it and
    -- wrapping broke. Until that is understood, the shipped default is the behaviour that
    -- was known good, and this is opt-in.
    earlyUnload = false,

    -- How full the chamber must be before a part-bale can be ejected, as a fraction of a
    -- full bale. Stored as a percentage rather than the engine's litre value because the
    -- chamber is resized per bale type and crop (Baler.lua:1517) -- a fixed litre figure
    -- would mean something different on every bale size.
    earlyUnloadThresholdPct = 0.2,

    -- Who owns the bale wrapping toggle.
    --   0 = Auto        install ours unless something else already offers one
    --   1 = Always on   install ours regardless
    --   2 = Off         never install ours
    --
    -- Auto exists because a map can provide its own wrapping control -- MountainHill does,
    -- on Ctrl+Alt -- and ours does not merely duplicate the keybind: applyWrappingState
    -- writes skipWrapping EVERY TICK, so two owners means we would silently overwrite
    -- theirs forever. Standing down has to mean standing down completely.
    wrappingToggleMode = 0,

    -- Print the routine chatter -- every bale claimed, every baler skipped, every settings
    -- write. Off by default: those lines were how the mod got debugged, and once a thing is
    -- known to work they are just noise in the log. Warnings and errors ignore this and
    -- always print.
    debugLogging = false,

    -- Every seeder that is not a direct seeder sows like one: straight into stubble or
    -- harvested ground, no cultivating first. Off by default. Seeders built as direct
    -- seeders are never touched, and switching this off puts every seeder back to what its
    -- own XML says. The seeder side lives in NonStopSeeder.lua.
    directSeedingAll = false,

    -- With seasonal growth off, ripe bananas (Beans and Alpacas DLC) stay ripe until picked
    -- instead of withering two growth steps later, the way coffee, grapes and olives already
    -- behave. On by default. Does nothing without the DLC or with seasonal growth on. The
    -- growth side lives in NonStopBanana.lua.
    bananasStayRipe = true,

    -- Combines harvest in rain with their full yield and no rain warning. Off by default.
    -- Machines built to harvest in rain are never changed, and switching this off puts
    -- every combine back to what its own XML says. The combine side lives in
    -- NonStopCombine.lua.
    harvestInRain = false,

    -- Straw drop delay for combines, in seconds; -1 = each combine's own time (default).
    -- Otherwise 0.5 to 4.5 in steps of 0.5. A combine never gets slower than its own time:
    -- it uses the shorter of the two. The combine side lives in NonStopCombine.lua.
    -- In the settings stream since 1.11.0.0 (one Float32 after the fixed values).
    strawDropDelay = -1,

    -- There is deliberately no showOnHud setting.
    --
    -- ControlBarDisplay:addFillLevel MERGES entries that share a fill type
    -- (ControlBarDisplay.lua:624-627), summing fillLevel AND capacity. The pre-chamber
    -- always holds the same crop as the bale chamber, so it can never get its own bar
    -- once it has anything in it -- and while it is merged, the chamber's bar is drawn
    -- against chamber + pre-chamber capacity, so the bale progress reads low and wrong.
    -- The option existed, never worked, and quietly broke the bar next to it.
}

-- [configFileNameClean] = { enabled = bool }
NonStopBaler.overrides = {}

NonStopBaler.settingsLoaded = false

-- ["configFile|reason"] = true, so a baler we cannot fit is only announced once.
-- Cleared by nsbApply so a settings change re-reports what is still excluded.
NonStopBaler.reportedSkips = {}

local function log(fmt, ...)
    print(string.format("[NonStopBaler] " .. fmt, ...))
end

NonStopBaler.log = log

-- Routine activity. Silent unless debugLogging is on. Never use this for a warning: a
-- problem the player cannot see is worse than a noisy log.
local function debugLog(fmt, ...)
    if NonStopBaler.settings.debugLogging then
        print(string.format("[NonStopBaler] " .. fmt, ...))
    end
end

NonStopBaler.debugLog = debugLog

-- =============================================================================
-- Settings
-- =============================================================================

NonStopBaler.XML_KEY = "nonStopRoundBaler"

-- XMLFile:setValue and :getValue both resolve the value type through the file's schema
-- (XMLFile.lua:395). A file created or loaded without one errors on every single
-- attribute, so the schema is not optional here.
function NonStopBaler.createSchema()
    local schema = XMLSchema.new("nonStopRoundBaler")
    local key = NonStopBaler.XML_KEY
    local d = NonStopBaler.settings

    schema:register(XMLValueType.BOOL,  key .. "#fillMainUnitAfterOverload",
        "Feed the bale chamber directly once the pre-chamber is clear", d.fillMainUnitAfterOverload)
    schema:register(XMLValueType.BOOL,  key .. "#applyToSquareBalers",
        "Also fit a pre-chamber to square balers with an eject cycle", d.applyToSquareBalers)
    schema:register(XMLValueType.INT,   key .. "#wrappingToggleMode",
        "Who owns the wrapping toggle: 0 auto, 1 always ours, 2 never ours",
        d.wrappingToggleMode)
    schema:register(XMLValueType.BOOL,  key .. "#earlyUnload",
        "Allow ejecting a part-formed bale on balers whose XML does not enable it",
        d.earlyUnload)
    schema:register(XMLValueType.FLOAT, key .. "#earlyUnloadThresholdPct",
        "How full the chamber must be to eject a part-bale [0-0.95]", d.earlyUnloadThresholdPct)
    schema:register(XMLValueType.BOOL,  key .. "#debugLogging",
        "Print routine per-bale and per-baler activity to the log", d.debugLogging)
    schema:register(XMLValueType.BOOL,  key .. "#applyToWrapperBalers",
        "Also fit a pre-chamber to baler-wrapper combos. Known to break the bale " ..
        "handoff on machines without a dynamic mount platform.", d.applyToWrapperBalers)
    schema:register(XMLValueType.BOOL,  key .. "#directSeedingAll",
        "Every seeder sows like a direct seeder. Seeders built as direct seeders are " ..
        "never changed.", d.directSeedingAll)
    schema:register(XMLValueType.BOOL,  key .. "#bananasStayRipe",
        "With seasonal growth off, ripe bananas stay ripe instead of withering",
        d.bananasStayRipe)
    schema:register(XMLValueType.BOOL,  key .. "#harvestInRain",
        "Combines harvest in rain without the yield loss. Machines built for rain are " ..
        "never changed.", d.harvestInRain)
    schema:register(XMLValueType.FLOAT, key .. "#strawDropDelay",
        "Combine straw drop delay in seconds: -1 = each combine's own time, or 0.5 to 4.5 " ..
        "in steps of 0.5. Never slower than a combine's own time.", d.strawDropDelay)

    -- Per-baler entries. configFile is the baler's XML filename without extension,
    -- exactly as printed by the nsbInfo console command.
    schema:register(XMLValueType.STRING, key .. ".baler(?)#configFile",
        "Baler XML filename without extension, as printed by nsbInfo")
    schema:register(XMLValueType.BOOL,   key .. ".baler(?)#enabled",
        "Whether this specific baler gets a pre-chamber. Overrides the master switch " ..
        "and applyToSquareBalers in both directions.", true)
    return schema
end

NonStopBaler.xmlSchema = NonStopBaler.createSchema()

-- Per-vehicle savegame state for the wrapping toggle. Vehicle.xmlSchemaSavegame is the
-- schema the savegame writer uses (Vehicle.lua:293), and XMLFile:setValue refuses to
-- write a path that is not registered in it.
--
-- Registering at mod-load time does NOT work: Vehicle.init() creates the schema
-- (Vehicle.lua:293) and mod source files run before that, so the register call lands on
-- a nil schema and every later save writes an unregistered path -- one error per
-- attribute.
--
-- The right hook is Vehicle.postInit (Vehicle.lua:300). That is where the game itself
-- populates this schema, and it runs after mods have loaded but before any vehicle is
-- instantiated. Appending to it registers our path in the same pass, which is exactly
-- where it belongs.
--
-- ensureSavegameSchema stays idempotent and is also called on baler load, purely as a
-- cheap guard in case postInit is ever missing or reordered.
NonStopBaler.SAVEGAME_KEY = "nonStopRoundBaler"
NonStopBaler.savegameSchemaReady = false

-- Tracked by IDENTITY, not by a boolean.
--
-- Vehicle.init() runs on every mission start and builds a BRAND NEW schema object each
-- time, so "have we registered yet" is the wrong question -- after quitting to the menu
-- and loading a second save, a plain flag would still say yes while the live schema knew
-- nothing about our path. Comparing the object we registered against catches that.
NonStopBaler.registeredSchema = nil

function NonStopBaler.ensureSavegameSchema()
    local schema = Vehicle ~= nil and Vehicle.xmlSchemaSavegame or nil

    if schema == nil then
        NonStopBaler.savegameSchemaReady = false
        return false
    end

    if NonStopBaler.registeredSchema == schema then
        return true
    end

    -- NOTE THE ".baler." -- it is not decoration, and getting it wrong cost us a silent
    -- feature. The game hands the two halves of savegame IO different keys:
    --
    --   saveToXMLFile(vehicle, xmlFile, key)   key         = vehicles.vehicle(N).baler
    --   onLoad(vehicle, savegame)              savegame.key = vehicles.vehicle(N)
    --
    -- Proof of both, from the base spec itself: Baler:saveToXMLFile writes
    -- key.."#baleTypeIndex" and it lands as <baler baleTypeIndex="2">, while Baler:onLoad
    -- reads savegame.key..".baler#workAreaMissionUniqueId" for an attribute on that same
    -- element (Baler.lua:672).
    --
    -- So the value lives at vehicles.vehicle(N).baler.nonStopRoundBaler#wrappingEnabled, and
    -- all three of schema / save / load must say exactly that. Writing a path the schema does
    -- not know is refused, which is why the first version wrote nothing whatsoever and said
    -- nothing about it.
    schema:register(XMLValueType.BOOL,
        "vehicles.vehicle(?).baler." .. NonStopBaler.SAVEGAME_KEY .. "#wrappingEnabled",
        "Non-Stop Farming: whether this baler-wrapper still wraps its bales", true)

    NonStopBaler.registeredSchema = schema
    NonStopBaler.savegameSchemaReady = true
    return true
end

--- Server or Admin. Matching FlexibleContracts.canEditSettings.
function NonStopBaler.canEditSettings()
    if g_currentMission == nil then
        return false
    end
    local isServer = g_currentMission.getIsServer ~= nil and g_currentMission:getIsServer()
    return isServer or g_currentMission.isMasterUser == true
end

--- True on the machine that runs the game: single player, the host of a hosted game, or a
-- dedicated server. Only this machine reads and writes the settings file. An admin who
-- joined a dedicated server can EDIT the settings (canEditSettings), but the file lives on
-- the server, so the admin's changes travel there and the server saves them.
function NonStopBaler.isServer()
    return g_currentMission ~= nil and g_currentMission.getIsServer ~= nil
        and g_currentMission:getIsServer() == true
end

--- Server only: may the player on this connection change the settings?
--
-- Asks the user record directly (UserManager:getUserByConnection, users\UserManager.lua:73;
-- User:getIsMasterUser, users\User.lua:91). The game's own one-call helper
-- UserManager:getIsConnectionMasterUser (:173) is not used: the decompiled copy of it has
-- lost its answer (it always says false), so we cannot confirm what it really returns.
function NonStopBaler.isConnectionAdmin(connection)
    if connection == nil or g_currentMission == nil then
        return false
    end
    if connection.getIsLocal ~= nil and connection:getIsLocal() then
        return true
    end
    local userManager = g_currentMission.userManager
    if userManager == nil or userManager.getUserByConnection == nil then
        return false
    end
    local user = userManager:getUserByConnection(connection)
    return user ~= nil and user.getIsMasterUser ~= nil and user:getIsMasterUser() == true
end

function NonStopBaler.getSettingsPath()
    if g_currentMission == nil or g_currentMission.missionInfo == nil then
        return nil
    end

    local directory = g_currentMission.missionInfo.savegameDirectory
    if directory == nil then
        -- A brand new save has no directory until it is first saved.
        return nil
    end

    return directory .. "/" .. NonStopBaler.FILE_NAME
end

--- The file to READ: the new name, or the old one in a save the renamed mod has not saved
-- yet. Once the new file exists the old one is never read again. Second result: true when it
-- is the old file.
function NonStopBaler.getSettingsReadPath()
    local path = NonStopBaler.getSettingsPath()
    if path == nil or fileExists(path) then
        return path, false
    end

    local oldPath = g_currentMission.missionInfo.savegameDirectory .. "/" .. NonStopBaler.OLD_FILE_NAME
    if fileExists(oldPath) then
        return oldPath, true
    end

    return path, false
end

-- The straw drop delay choices, in seconds, after -1 (each combine's own time). The settings
-- row and the clean-up below both use this, so the list lives in one place.
NonStopBaler.STRAW_DROP_DELAY_MIN = 0.5
NonStopBaler.STRAW_DROP_DELAY_MAX = 4.5
NonStopBaler.STRAW_DROP_DELAY_STEP = 0.5

--- Make a straw drop delay one of the allowed values: -1, or 0.5 to 4.5 in steps of 0.5.
-- Anything else becomes -1 with a warning, naming where it came from. A value a hair off a
-- step (a float written by hand, "1.50001") is snapped to that step without a warning.
-- Never 0: the game's 0 s straw path looks like it can count straw twice (COMBINE_PLAN.md).
function NonStopBaler.cleanStrawDropDelay(value, source)
    if type(value) ~= "number" or value ~= value then
        if value ~= nil then
            log("WARNING: straw drop delay '%s' from %s is not a number; using the game's own times",
                tostring(value), tostring(source))
        end
        return -1
    end

    if math.abs(value + 1) < 0.001 then
        return -1
    end

    local step = NonStopBaler.STRAW_DROP_DELAY_STEP
    local snapped = math.floor(value / step + 0.5) * step
    if math.abs(snapped - value) < 0.01
        and snapped >= NonStopBaler.STRAW_DROP_DELAY_MIN - 0.001
        and snapped <= NonStopBaler.STRAW_DROP_DELAY_MAX + 0.001 then
        return snapped
    end

    log("WARNING: straw drop delay %s s from %s is not one of the choices (-1, or 0.5 to 4.5 " ..
        "in steps of 0.5); using the game's own times", tostring(value), tostring(source))
    return -1
end

function NonStopBaler.loadSettings()
    NonStopBaler.settingsLoaded = true

    -- Server only, not "anyone who may edit": an admin who joined a dedicated server may
    -- edit, but a settings file on the admin's own PC is not the server's.
    if not NonStopBaler.isServer() then
        debugLog("joined as a client; using the host's settings rather than any file here")
        return
    end

    local path, isOldFile = NonStopBaler.getSettingsReadPath()
    if path == nil then
        return
    end

    if not fileExists(path) then
        NonStopBaler.saveSettings()
        return
    end

    local xmlFile = XMLFile.load("nonStopFarmingSettings", path, NonStopBaler.xmlSchema)
    if xmlFile == nil then
        log("WARNING: could not read %s, using defaults", path)
        return
    end

    local s = NonStopBaler.settings
    local key = NonStopBaler.XML_KEY

    s.fillMainUnitAfterOverload   = xmlFile:getValue(key .. "#fillMainUnitAfterOverload", s.fillMainUnitAfterOverload)
    s.applyToSquareBalers         = xmlFile:getValue(key .. "#applyToSquareBalers", s.applyToSquareBalers)
    s.applyToWrapperBalers        = xmlFile:getValue(key .. "#applyToWrapperBalers", s.applyToWrapperBalers)
    s.debugLogging                = xmlFile:getValue(key .. "#debugLogging", s.debugLogging)
    s.wrappingToggleMode          = math.max(0, math.min(2,
        xmlFile:getValue(key .. "#wrappingToggleMode", s.wrappingToggleMode)))
    s.earlyUnload                 = xmlFile:getValue(key .. "#earlyUnload", s.earlyUnload)
    s.earlyUnloadThresholdPct     = math.max(0, math.min(0.95,
        xmlFile:getValue(key .. "#earlyUnloadThresholdPct", s.earlyUnloadThresholdPct)))
    s.directSeedingAll            = xmlFile:getValue(key .. "#directSeedingAll", s.directSeedingAll)
    s.bananasStayRipe             = xmlFile:getValue(key .. "#bananasStayRipe", s.bananasStayRipe)
    s.harvestInRain               = xmlFile:getValue(key .. "#harvestInRain", s.harvestInRain)
    s.strawDropDelay              = NonStopBaler.cleanStrawDropDelay(
        xmlFile:getValue(key .. "#strawDropDelay", s.strawDropDelay), "the settings file")

    NonStopBaler.overrides = {}
    local count = 0
    local i = 0
    while true do
        local balerKey = string.format("%s.baler(%d)", key, i)
        if not xmlFile:hasProperty(balerKey) then
            break
        end

        local name = xmlFile:getValue(balerKey .. "#configFile")
        if name ~= nil and name ~= "" then
            local entry = {}
            entry.enabled = xmlFile:getValue(balerKey .. "#enabled", true)

            NonStopBaler.overrides[name] = entry
            count = count + 1
        else
            log("WARNING: <baler> entry %d has no 'configFile' attribute, ignoring", i)
        end

        i = i + 1
    end

    xmlFile:delete()

    if isOldFile then
        log("settings read from the old file %s; the next save writes %s",
            NonStopBaler.OLD_FILE_NAME, NonStopBaler.FILE_NAME)
    end
    debugLog("Settings loaded from %s (%d per-baler override(s))", path, count)
end

function NonStopBaler.saveSettings()
    -- Server only (see loadSettings). An admin's change on a dedicated server reaches the
    -- server as a NonStopBalerSettingsEvent, and the server saves it there.
    if not NonStopBaler.isServer() then
        return
    end

    local path = NonStopBaler.getSettingsPath()
    if path == nil then
        return
    end

    local xmlFile = XMLFile.create("nonStopFarmingSettings", path, NonStopBaler.XML_KEY, NonStopBaler.xmlSchema)
    if xmlFile == nil then
        log("WARNING: could not write %s", path)
        return
    end

    local s = NonStopBaler.settings
    local key = NonStopBaler.XML_KEY

    xmlFile:setValue(key .. "#fillMainUnitAfterOverload", s.fillMainUnitAfterOverload)
    xmlFile:setValue(key .. "#applyToSquareBalers", s.applyToSquareBalers)
    xmlFile:setValue(key .. "#applyToWrapperBalers", s.applyToWrapperBalers)
    xmlFile:setValue(key .. "#debugLogging", s.debugLogging)
    xmlFile:setValue(key .. "#wrappingToggleMode", s.wrappingToggleMode)
    xmlFile:setValue(key .. "#earlyUnload", s.earlyUnload)
    xmlFile:setValue(key .. "#earlyUnloadThresholdPct", s.earlyUnloadThresholdPct)
    xmlFile:setValue(key .. "#directSeedingAll", s.directSeedingAll)
    xmlFile:setValue(key .. "#bananasStayRipe", s.bananasStayRipe)
    xmlFile:setValue(key .. "#harvestInRain", s.harvestInRain)
    xmlFile:setValue(key .. "#strawDropDelay", s.strawDropDelay or -1)

    -- No placeholder <baler> entry is written. XMLFile has no API for emitting comments,
    -- so an example would have to be a live element, and a live element that looks like
    -- documentation is just confusing. The syntax is in the README; nsbInfo prints the
    -- exact configFile names to use.

    xmlFile:save()
    xmlFile:delete()

    -- Not "default settings": this writes the CURRENT table, and since the in-game
    -- settings page saves on every change, that message showed up once per toggle
    -- and read as if the mod had just reset itself.
    debugLog("Saved settings to %s", path)
end

-- Only the settings that affect shared vehicle behavior sync -- debugging is a local
-- log-verbosity preference, not something that needs to match across machines.
NonStopBaler.SYNCED_BOOLEAN_SETTINGS = {
    "fillMainUnitAfterOverload",
    "applyToSquareBalers",
    "applyToWrapperBalers",
    "earlyUnload",
    -- Keep new entries at the END. The stream sends these by position, so inserting one
    -- in the middle would hand every later value to the wrong setting.
    -- Synced because the seeder works the ground on the host AND on nearby players
    -- (SowingMachine.lua:532), so every machine must agree on which way it sows.
    "directSeedingAll",
    -- Crop growth only runs on the host (GrowthSystem:onTerrainLoad builds the crop
    -- updaters only when isServer), so only the host's value changes anything. Synced
    -- anyway so every player sees the same value and the row locks for non-admins.
    "bananasStayRipe",
    -- The yield cut runs on the host (Combine:addCutterArea) and the rain warning is drawn
    -- on every player's screen (Combine:onDraw), so every machine must agree.
    "harvestInRain",
}

function NonStopBaler.writeSettingsToStream(streamId)
    -- A dedicated server has no settings page, so on a save with no baler, seeder or
    -- combine nothing would have read the file before the first player joins. Read it now,
    -- or that player would be sent the defaults.
    if NonStopBaler.isServer() and not NonStopBaler.settingsLoaded then
        local ok, err = pcall(NonStopBaler.loadSettings)
        if not ok then
            log("WARNING: could not read the settings file: %s", tostring(err))
        end
    end

    local s = NonStopBaler.settings
    local keys = NonStopBaler.SYNCED_BOOLEAN_SETTINGS

    streamWriteUInt8(streamId,#keys)
    for _, key in ipairs(keys) do
        streamWriteBool(streamId, s[key] == true)
    end
    streamWriteUInt8(streamId, s.wrappingToggleMode or 0)
    streamWriteFloat32(streamId, s.earlyUnloadThresholdPct or 0.2)
    -- Added in 1.11.0.0, used since 1.11.1.0 (straw drop delay). Fixed values after the
    -- On/Off list are NOT covered by the count check, so every fixed value is added in the
    -- same version as its reader.
    streamWriteFloat32(streamId, s.strawDropDelay or -1)
end

function NonStopBaler.readSettingsFromStream(streamId)
    local count = streamReadUInt8(streamId)
    local keys = NonStopBaler.SYNCED_BOOLEAN_SETTINGS

    local values = {}
    for i = 1, count do
        local flag = streamReadBool(streamId)
        local key = keys[i]
        if key ~= nil then 
            values[key] = flag
        end
    end
    values.wrappingToggleMode = streamReadUInt8(streamId)
    values.earlyUnloadThresholdPct = streamReadFloat32(streamId)
    values.strawDropDelay = NonStopBaler.cleanStrawDropDelay(streamReadFloat32(streamId), "the network")

    if count ~= #keys then
        log("WARNING: the host sent %d settings and this build expects %d. Versions differ; " ..
            "install the same version on every machine.", count, #keys)
        return nil
    end

    return values
end
function NonStopBaler.applySyncedSettings(values)
    if values == nil then
        return
    end

    local s = NonStopBaler.settings
    for key, value in pairs(values) do
        s[key] = value
    end

    debugLog("using the host's settings")
    NonStopBaler.applySettingsToWorld()
end

NonStopBalerSettingsEvent ={}
local NonStopBalerSettingsEvent_mt = Class(NonStopBalerSettingsEvent, Event)
InitEventClass(NonStopBalerSettingsEvent, "NonStopBalerSettingsEvent")

function NonStopBalerSettingsEvent.emptyNew()
    return Event.new(NonStopBalerSettingsEvent_mt)
end

function NonStopBalerSettingsEvent.new()
    return NonStopBalerSettingsEvent.emptyNew()
end

function NonStopBalerSettingsEvent:writeStream(streamId, connection)
    NonStopBaler.writeSettingsToStream(streamId)
end

function NonStopBalerSettingsEvent:readStream(streamId, connection)
    local values = NonStopBaler.readSettingsFromStream(streamId)

    if connection:getIsServer() then
        -- We are a player and this came from the server: take it.
        NonStopBaler.applySyncedSettings(values)
        return
    end

    -- We are the server and a player sent this. Only an admin may change the settings,
    -- the same rule the game uses for its own savegame settings
    -- (SavegameSettingsEvent.lua:42). The settings page already locks the rows for other
    -- players; this is the check that counts.
    if not NonStopBaler.isConnectionAdmin(connection) then
        log("WARNING: a player who is not an admin sent a settings change; ignored")
        -- Put that player back on the server's values.
        connection:sendEvent(NonStopBalerSettingsEvent.new())
        return
    end

    if values == nil then
        -- Version mismatch, already warned about in readSettingsFromStream.
        return
    end

    NonStopBaler.applySyncedSettings(values)

    -- Save on the server. Before 1.11.0.0 only the machine where the page was closed
    -- saved, which on a dedicated server is a player with no savegame folder, so an
    -- admin's change was lost when the server restarted.
    NonStopBaler.saveSettings()
    log("settings changed by an admin and saved on the server")

    if g_server ~= nil then
        g_server:broadcastEvent(NonStopBalerSettingsEvent.new(), nil, connection, nil)
    end
end

--- Publish a change. Called when the settings page closes, not on every click.
function NonStopBaler.broadcastSettings()
    if g_server ~= nil then
        g_server:broadcastEvent(NonStopBalerSettingsEvent.new())
        return true
    end

    if g_client ~= nil then
        g_client:getServerConnection():sendEvent(NonStopBalerSettingsEvent.new())
        return true
    end
    
    return false
end

function NonStopBaler.installSettingsSync()
    if Player == nil or Player.readStream == nil or Player.writeStream == nil then
        log("WARNING: Player streaming unavailable; multiplayer clients will use their own " ..
            "settings instead of the host's")
        return false
    end

    Player.readStream =Utils.appendedFunction(Player.readStream,
        function(_, streamId, connection)
            local values = NonStopBaler.readSettingsFromStream(streamId)
            NonStopBaler.applySyncedSettings(values)
        end)

    Player.writeStream = Utils.appendedFunction(Player.writeStream,
        function(_, streamId, connection)
            NonStopBaler.writeSettingsToStream(streamId)
        end)

    return true
end

-- =============================================================================
-- Fill unit construction
-- =============================================================================

-- Clone the baler's bale-chamber fill unit and strip everything that is bound to a
-- scene graph node or to a visual. FillUnit:loadFillUnitFromXML builds a fairly wide
-- table (FillUnit.lua:1772-1975) and new fields get added between patches, so copying a
-- known-good entry is safer than hand-listing every field.
function NonStopBaler.buildBufferFillUnit(vehicle, source, index, capacity, mainChamberDisplayFillType)
    local entry = {}
    for k, v in pairs(source) do
        entry[k] = v
    end

    entry.fillUnitIndex = index
    entry.capacity = capacity
    entry.defaultCapacity = capacity

    entry.fillLevel = 0
    entry.fillLevelSent = 0
    entry.fillType = FillType.UNKNOWN
    entry.fillTypeSent = FillType.UNKNOWN
    entry.fillTypeToDisplay = FillType.UNKNOWN
    entry.fillLevelToDisplay = nil
    entry.capacityToDisplay = nil
    entry.lastValidFillType = FillType.UNKNOWN
    entry.lastValidFillTypeSent = FillType.UNKNOWN

    entry.startFillLevel = nil
    entry.startFillTypeIndex = nil

    -- Never share node-bound state with the source unit.
    entry.exactFillRootNode = nil       -- would clobber spec.exactFillRootNodeToFillUnit
    entry.autoAimTarget = {}
    entry.fillPlane = nil               -- no geometry, so no fill plane
    entry.lastFillPlaneType = nil
    entry.alarmTriggers = {}
    entry.measurementNodes = {}
    entry.fillLevelAnimations = {}
    entry.fillAnimation = nil
    entry.fillAnimationLoadTime = nil
    entry.fillAnimationEmptyTime = nil

    -- fillMassNode IS shared on purpose: FillUnit sums mass per component node
    -- (FillUnit.lua:2523), so crop sitting in the pre-chamber correctly adds weight.

    -- The player should not be able to unload or refill the pre-chamber directly.
    entry.canBeUnloaded = false

    entry.showOnHud = true

    -- Forces the MAIN chamber (not this buffer) to display as a distinct "baled" pseudo
    -- fill type instead of its real crop -- e.g. ROUNDBALE_COTTON, ROUNDBALE. Same
    -- mechanism the native game uses (Baler.lua's own onLoad, via balerDisplayType).
    -- Without this, the buffer and the main chamber would both report the SAME real crop
    -- fillType, and ControlBarDisplay:addFillLevel merges any two bars that share one --
    -- which is exactly why an earlier attempt at this "quietly broke the bar next to it."
    local displayFillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(mainChamberDisplayFillType)
    if displayFillTypeIndex ~= nil then
        vehicle:setFillUnitFillTypeToDisplay(source.fillUnitIndex, displayFillTypeIndex, true)
    end

    -- Giants' own convention for buffer fill units: Combine.lua:299 logs a warning if a
    -- buffer unit is shown in the info HUD. Follow it.
    entry.showOnInfoHud = false

    -- Copy the shared sets so we can never mutate the source unit's tables.
    entry.supportedFillTypes = {}
    for k, v in pairs(source.supportedFillTypes or {}) do
        entry.supportedFillTypes[k] = v
    end

    entry.supportedToolTypes = {}
    for k, v in pairs(source.supportedToolTypes or {}) do
        entry.supportedToolTypes[k] = v
    end

    return entry
end

-- =============================================================================
-- Wrapping toggle (baler-wrapper combos only)
-- =============================================================================

-- Multiplayer sync for the toggle.
NonStopBalerWrappingEvent = {}
local NonStopBalerWrappingEvent_mt = Class(NonStopBalerWrappingEvent, Event)
InitEventClass(NonStopBalerWrappingEvent, "NonStopBalerWrappingEvent")

function NonStopBalerWrappingEvent.emptyNew()
    return Event.new(NonStopBalerWrappingEvent_mt)
end

function NonStopBalerWrappingEvent.new(vehicle, state)
    local self = NonStopBalerWrappingEvent.emptyNew()
    self.vehicle = vehicle
    self.state = state
    return self
end

function NonStopBalerWrappingEvent:readStream(streamId, connection)
    self.vehicle = NetworkUtil.readNodeObject(streamId)
    self.state = streamReadBool(streamId)
    self:run(connection)
end

function NonStopBalerWrappingEvent:writeStream(streamId, connection)
    NetworkUtil.writeNodeObject(streamId, self.vehicle)
    streamWriteBool(streamId, self.state)
end

function NonStopBalerWrappingEvent:run(connection)
    NonStopBaler.setWrappingEnabled(self.vehicle, self.state, true)

    if not connection:getIsServer() then
        g_server:broadcastEvent(NonStopBalerWrappingEvent.new(self.vehicle, self.state), nil, connection, self.vehicle)
    end
end

--- Is something else already offering a bale wrapping control?
--
-- Scans the registered input actions for a wrapping TOGGLE that is not ours. The base game
-- defines no action with "WRAP" in its name, so any hit came from a mod or a map.
--
-- THIS USED TO BE WRONG IN TWO WAYS, both found the first time it ran for real.
--
-- It matched bare "WRAP" and returned on the first hit. pairs() order is undefined, so on a
-- load with FS25_UnloadBaleWrap present it returned BALE_WRAPPER_DROP_CUSTOM -- a DROP
-- action, not a toggle -- and never reached the one it was written for. So: collect every
-- candidate, reject the ones that name a different verb, and require a toggle word.
--
-- The real target, for reference (MountainHill's map specialization):
--
--     MMT_RBW_TOGGLE_BALE_WRAPPER_BUTTON   -- wrapper on/off   <- this one
--     MMT_RBW_CHANGE_DROP_MODE_BUTTON      -- manual/auto/full    not this one
--
-- Note the second contains DROP but not WRAP, and the first contains both WRAPPER and
-- TOGGLE. The two rules below separate all three names cleanly.
--
-- Cached: actions do not appear or vanish mid-session.
NonStopBaler.externalWrappingControl = nil
NonStopBaler.externalWrappingChecked = false

-- A name carrying one of these is about moving a bale, not about whether to wrap it.
NonStopBaler.WRAP_ACTION_REJECT = { "DROP", "UNLOAD", "EJECT", "COLLECT", "MODE" }

-- ...and a toggle says so.
NonStopBaler.WRAP_ACTION_REQUIRE = { "TOGGLE", "SWITCH", "ENABLE", "ONOFF", "ON_OFF" }

local function containsAny(haystack, needles)
    for _, needle in ipairs(needles) do
        if haystack:find(needle, 1, true) ~= nil then
            return needle
        end
    end
    return nil
end

function NonStopBaler.detectExternalWrappingControl()
    if NonStopBaler.externalWrappingChecked then
        return NonStopBaler.externalWrappingControl
    end
    NonStopBaler.externalWrappingChecked = true

    if type(InputAction) ~= "table" then
        return nil
    end

    -- Collect, do not return early: pairs() order is undefined, so the first WRAP-ish name
    -- we see is not necessarily the most likely toggle.
    local candidates = {}

    for name in pairs(InputAction) do
        if type(name) == "string" and name ~= "NSB_TOGGLE_WRAPPING" then
            local upper = name:upper()

            if upper:find("WRAP", 1, true) ~= nil
                and containsAny(upper, NonStopBaler.WRAP_ACTION_REJECT) == nil
                and containsAny(upper, NonStopBaler.WRAP_ACTION_REQUIRE) ~= nil then

                table.insert(candidates, name)
            end
        end
    end

    -- Sorted so a given load order always reports the same name in the log.
    table.sort(candidates)

    NonStopBaler.externalWrappingControl = candidates[1]
    NonStopBaler.externalWrappingControls = candidates

    return NonStopBaler.externalWrappingControl
end

--- Should we install our own wrapping toggle at all?
--
-- Auto WARNS, it does not stand down. Standing down was the original behaviour and it was
-- the wrong default, for two reasons that only became visible once we could read the map:
--
--  1. The controls share one flag, not a keybind: MMT's doStateChange reads
--     baleType.skipWrapping, the same flag ours drives, so they compose on the VALUE.
--     They do NOT compose on TIMING -- MMT's doStateChange has no nil-guard on the bale
--     (MMT_SwitchableExtensionForRoundBaleWrappers.lua:358), so flipping skipWrapping while
--     a bale is in the cradle crashes its update and freezes the vehicle. Safe only because
--     applyWrappingState now writes these flags only while baleWrapperState is STATE_NONE;
--     do not remove that idle-gate.
--
--  2. Theirs is not always available. MMT deactivates its button unless the fill type is
--     GRASS_WINDROW, so on straw or hay there is no toggle at all. Standing down there costs
--     the player the feature outright.
--
-- A false positive now costs one line in the log. Mode 2 remains the deliberate override for
-- anyone who really does want ours gone.
function NonStopBaler.shouldInstallWrappingToggle()
    local mode = NonStopBaler.settings.wrappingToggleMode or 0

    if mode == 2 then
        return false, "turned off in settings"
    end
    if mode == 1 then
        return true, "forced on in settings"
    end

    local other = NonStopBaler.detectExternalWrappingControl()
    if other ~= nil then
        return true, string.format("'%s' looks like another wrapping toggle; ours stays "
            .. "active (set Wrapping toggle to Off if you want only theirs)", other)
    end

    return true, "nothing else provides one"
end

-- Turning wrapping off must let the bale PASS THROUGH the wrapper, not be refused by it.
--
-- The first version of this refused the bale outright (getIsBaleWrappable -> false,
-- skipUnsupportedBales -> false) so it was left on the field. That is right for a towed
-- wrapper you drive past, and wrong for a baler-wrapper combo: on a combo the BALER puts
-- the bale into the wrapper's cradle itself. Refuse it there and it just sits in the
-- cradle until the next bale is ejected into it -- which is the collision you hit.
--
-- The game already has the concept we want. BaleWrapper's schema calls it skipWrapping,
-- described as "Bale is picked up, but not wrapped" (BaleWrapper.lua:110), and it is a
-- per-baleType flag on wrapper.allowedBaleTypes. Setting it changes three decisions:
--
--   :1634  getIsBaleWrappable stops reporting the bale as wrappable
--   :1428  doStateChange takes the skipWrapping branch, finishing immediately
--   :1570  the wrap counter and wrap consumable are skipped
--
-- so the bale is taken in, passed through and dropped unwrapped. Because the grabber
-- still picks it up, the "This bale is not supported!" branch is never reached either.
--
-- The one extra thing needed is skipUnsupportedBales = true: with skipWrapping set, the
-- bale is no longer "wrappable", so the pickup at :1052 only happens on that flag.
--
-- No function overrides here at all now -- these are plain data flags the engine reads
-- each time, which is why the toggle can flip mid-cycle.
--
-- Only checks that there IS a wrapper. Deliberately does not look at allowedBaleTypes:
-- this runs from Baler.onLoad, which may be before the wrapper spec has loaded them, so
-- an empty list here means "too early to tell", not "nothing to flip".
function NonStopBaler.installWrappingToggle(vehicle)
    return vehicle.spec_baleWrapper ~= nil
end

-- Keep the wrapper's flags matching the toggle, and silence "This bale is not supported!".
--
-- WHY THIS RUNS EVERY TICK RATHER THAN ONCE AT LOAD
--
-- The flags live on data the BaleWrapper spec builds in its OWN onLoad:
-- loadWrapperFromXML (called at BaleWrapper.lua:291 and :294) creates allowedBaleTypes and
-- reads skipUnsupportedBales. Our code hangs off Baler.onLoad, and nothing orders one
-- specialization's onLoad against another's. Writing the flags there was a bet that Baler
-- runs second -- if it does not, we captured "originals" from a table that was still empty
-- and then had our writes overwritten seconds later by the real XML load. Either way the
-- machine ends up in a state neither we nor the game intended, which is what stopped it
-- wrapping in both positions of the toggle.
--
-- By the first update tick everything is loaded, so applying here needs no assumptions
-- about order, and re-applying costs a couple of table writes over two or three bale
-- types. It also self-heals: anything else that rewrites these flags is corrected on the
-- next tick rather than silently winning.
--
-- The warning clear stays here too. showInvalidBaleWarning is recomputed from scratch each
-- tick (BaleWrapper.lua:1044), and update runs before draw, so clearing it afterwards
-- means the draw at :1124 never sees it.
function NonStopBaler.installWrapperTickHook()
    if BaleWrapper == nil or BaleWrapper.onUpdateTick == nil then
        log("WARNING: BaleWrapper.onUpdateTick missing; the bale wrapping toggle will " ..
            "not work on baler-wrapper combos")
        return false
    end

    BaleWrapper.onUpdateTick = Utils.appendedFunction(BaleWrapper.onUpdateTick, function(self)
        local specBaler = self.spec_baler
        -- nil means this is not one of our balers; false/true both need enforcing.
        if specBaler == nil or specBaler.nonStopBalerWrappingEnabled == nil then
            return
        end

        NonStopBaler.applyWrappingState(self)

        if specBaler.nonStopBalerWrappingEnabled == false then
            local spec = self.spec_baleWrapper
            if spec ~= nil then
                spec.showInvalidBaleWarning = false
            end
        end
    end)

    return true
end

-- Push the toggle out to the wrapper's data flags, remembering the machine's own values.
--
-- Originals are stored the first time we touch each flag, so restoring puts the machine
-- back exactly as its XML configured it -- a wrapper that legitimately ships with
-- skipWrapping or skipUnsupportedBales set keeps them when wrapping is switched back on.
function NonStopBaler.applyWrappingState(vehicle)
    local specWrapper = vehicle.spec_baleWrapper
    if specWrapper == nil then
        return
    end

    -- MMT's doStateChange reads baleType.skipWrapping every wrapper cycle and has no
    -- nil-guard on the bale (MMT_SwitchableExtensionForRoundBaleWrappers.lua:358), so a
    -- value change while a bale is in the cradle can crash its update. Only write these
    -- flags when the cradle is empty; the tick hook keeps calling us, so a toggle pressed
    -- mid-cycle is applied the moment the wrapper returns to idle.
    if specWrapper.baleWrapperState ~= nil
        and specWrapper.baleWrapperState ~= BaleWrapper.STATE_NONE then
        return
    end

    local spec = vehicle.spec_baler
    local disabled = spec ~= nil and spec.nonStopBalerWrappingEnabled == false

    for _, wrapperKey in ipairs({"roundBaleWrapper", "squareBaleWrapper"}) do
        local wrapper = specWrapper[wrapperKey]
        if type(wrapper) == "table" then
            -- Pick the bale up even though it is no longer "wrappable" (BaleWrapper:1052).
            if wrapper.nonStopBalerOrigSkipUnsupported == nil then
                wrapper.nonStopBalerOrigSkipUnsupported = wrapper.skipUnsupportedBales or false
            end
            -- Written out rather than "disabled and true or orig": that idiom collapses a
            -- legitimate false into the fallback, and these are all booleans.
            if disabled then
                wrapper.skipUnsupportedBales = true
            else
                wrapper.skipUnsupportedBales = wrapper.nonStopBalerOrigSkipUnsupported
            end

            -- ...and pass it straight back out without wrapping it.
            if type(wrapper.allowedBaleTypes) == "table" then
                for _, baleType in ipairs(wrapper.allowedBaleTypes) do
                    if type(baleType) == "table" then
                        if baleType.nonStopBalerOrigSkipWrapping == nil then
                            baleType.nonStopBalerOrigSkipWrapping = baleType.skipWrapping or false
                        end
                        if disabled then
                            baleType.skipWrapping = true
                        else
                            baleType.skipWrapping = baleType.nonStopBalerOrigSkipWrapping
                        end
                    end
                end
            end
        end
    end
end

function NonStopBaler.setWrappingEnabled(vehicle, state, noEventSend)
    local spec = vehicle.spec_baler
    if spec == nil then
        return
    end

    spec.nonStopBalerWrappingEnabled = state
    NonStopBaler.applyWrappingState(vehicle)

    -- requestActionEventUpdate() recycles action-event ids across the WHOLE vehicle (see
    -- the warning in balerUpdateActionEvents) -- the same operation applyWrappingState
    -- above already refuses to run while a bale is mid-cycle in the wrapper
    -- (baleWrapperState ~= STATE_NONE), for the identical reason (MMT's doStateChange has
    -- no nil-guard on the bale and can crash/hang on a value change mid-cycle). Forcing a
    -- full action-event recycle at that same unsafe moment was the actual freeze: toggling
    -- wrapping while a bale sat in the cradle left the whole vehicle uncontrollable, no
    -- error in the log, root-caused live 2026-09-16. Skip it here too; the prompt still
    -- catches up on its own the moment the wrapper goes idle, since balerUpdateActionEvents
    -- runs every tick regardless (Baler.updateActionEvents, called from onUpdateTick).
    local specWrapper = vehicle.spec_baleWrapper
    local wrapperIdle = specWrapper == nil or specWrapper.baleWrapperState == nil
        or specWrapper.baleWrapperState == BaleWrapper.STATE_NONE

    if wrapperIdle and vehicle.requestActionEventUpdate ~= nil then
        vehicle:requestActionEventUpdate()
    end

    if noEventSend ~= true then
        if g_server ~= nil then
            g_server:broadcastEvent(NonStopBalerWrappingEvent.new(vehicle, state), nil, nil, vehicle)
        elseif g_client ~= nil then
            g_client:getServerConnection():sendEvent(NonStopBalerWrappingEvent.new(vehicle, state))
        end
    end
end

function NonStopBaler.actionToggleWrapping(vehicle)
    local spec = vehicle.spec_baler
    if spec == nil then
        return
    end
    NonStopBaler.setWrappingEnabled(vehicle, not spec.nonStopBalerWrappingEnabled)
end

-- Fixes the reconnect gap: NonStopBalerWrappingEvent only fires when a player actively
-- toggles wrapping, so a client that (re)connects never learns the CURRENT state of a
-- vehicle someone toggled before they joined -- it just keeps the hardcoded default from
-- onLoad (nonStopBalerWrappingEnabled = true, above) forever, same as a savegame value
-- never gets read on a client since there is no local savegame to read it from.
--
-- Baler:onReadStream / Baler:onWriteStream (Baler.lua:655, 695) are the vanilla per-vehicle
-- hooks that already do exactly this job for bale count, fill level, etc. -- they fire once,
-- the moment THIS vehicle is first sent to a newly connecting client, so there is no
-- ordering risk about whether the vehicle exists yet (unlike Player streaming, which can
-- fire before any vehicle has loaded).
--
-- Only sets the raw field, same as the savegame-load path a few lines up: does NOT call
-- setWrappingEnabled / applyWrappingState here, because that comment's warning applies just
-- as much to a freshly-streamed-in vehicle as it does to a freshly-loaded one -- the
-- wrapper's own spec may not be ready yet. The existing tick hook applies it safely once it
-- is.
function NonStopBaler.balerOnWriteStream(vehicle, streamId, connection)
    local spec = vehicle.spec_baler
    local hasToggle = spec ~= nil and spec.nonStopBalerWrappingEnabled ~= nil

    streamWriteBool(streamId, hasToggle)
    if hasToggle then
        streamWriteBool(streamId, spec.nonStopBalerWrappingEnabled)
    end
end

function NonStopBaler.balerOnReadStream(vehicle, streamId, connection)
    local hasToggle = streamReadBool(streamId)
    if not hasToggle then
        return
    end

    local state = streamReadBool(streamId)
    local spec = vehicle.spec_baler
    if spec ~= nil then
        spec.nonStopBalerWrappingEnabled = state
    end
end

-- Baler:onRegisterActionEvents clears spec.actionEvents (Baler.lua), so we keep our own
-- table or ours would be wiped every time the baler re-registers.
--- Eject whatever is in the chamber right now, without waiting for a full bale.
--
-- WHY A DEDICATED KEY RATHER THAN THE BALER'S OWN UNLOAD
--
-- On a machine with a platform -- every baler-wrapper combo -- the stock unload key is a
-- two-way branch, not a command (Baler.actionEventUnloading, :2765):
--
--     if self:getCanUnloadUnfinishedBale() and not spec.platformReadyToDrop then
--         self:handleUnloadingBaleEvent()   -- form a part-bale
--     else
--         self:dropBaleFromPlatform(false)  -- hand the finished bale on
--     end
--
-- So the same keypress means "eject a part bale" or "drop the finished one" depending on
-- machine state you cannot see from the seat. This key always means the first thing, so
-- there is nothing to guess.
--
-- The threshold check is the game's own (:2287), which already counts our pre-chamber:
--
--     local fillLevel = self:getFillUnitFillLevel(spec.fillUnitIndex)
--     if spec.buffer.fillUnitIndex ~= nil then
--         fillLevel = fillLevel + self:getFillUnitFillLevel(spec.buffer.fillUnitIndex)
--     end
--     return spec.canUnloadUnfinishedBale and fillLevel > spec.unfinishedBaleThreshold
--- Can this baler eject a part-bale right now? Returns false plus a reason when not.
--
-- One function, two callers: the key handler and the HUD prompt. They used to disagree --
-- the prompt was always shown and the handler decided on press -- which is how you end up
-- with a control that is advertised and then refuses.
--
-- The conditions mirror the base game's own (Baler.updateActionEvents, :2799): unloading
-- must be closed, unloading must be allowed, and the machine must have somewhere to put a
-- bale. We add the settings gate and the platform check.
--
-- The second result is the text KEY of the reason (translations/), not the text: this runs
-- every frame, and only the key press needs the words.
function NonStopBaler.canUnloadPartialNow(vehicle)
    local spec = vehicle.spec_baler
    if spec == nil then
        return false, nil
    end

    if vehicle.getCanUnloadUnfinishedBale == nil or vehicle.handleUnloadingBaleEvent == nil then
        return false, nil
    end

    if not NonStopBaler.settings.earlyUnload then
        return false, "NSF_refusedSetting"
    end

    if not (spec.hasUnloadingAnimation or spec.allowsBaleUnloading) then
        return false, nil
    end

    if spec.unloadingState ~= Baler.UNLOADING_CLOSED then
        return false, "NSF_refusedUnloading"
    end

    -- A finished bale takes priority and the baler's own unload key handles it. Ours is
    -- only ever about the part-formed contents of the chamber.
    if #spec.bales > 0 then
        return false, "NSF_refusedFinishedBale"
    end

    -- A bale on the platform is on its way to the wrapper. Ejecting into that is how two
    -- bales end up occupying the same place.
    if spec.platformReadyToDrop == true or spec.platformDropInProgress == true then
        return false, "NSF_refusedPlatform"
    end

    if vehicle.isUnloadingAllowed ~= nil and not vehicle:isUnloadingAllowed() then
        return false, nil
    end

    if not vehicle:getCanUnloadUnfinishedBale() then
        local pct = math.floor((NonStopBaler.settings.earlyUnloadThresholdPct or 0.5) * 100)
        return false, string.format("Not enough in the chamber yet (needs %d%%)", pct)
    end

    return true, nil
end

--- Can this machine be told to overload its buffer into the bale chamber right now?
--
-- Two-chamber machines -- cotton harvesters, and balers like the Rotana 180 Xtra-V -- do not
-- want a part-bale ejected. What you want from them is "move chamber one into chamber two
-- NOW" so the buffer stops being full and the header keeps working. The engine already does
-- this automatically at a threshold:
--
--     spec.buffer.overloadingStartFillLevelPct
--
-- so forcing it early is just lowering that number and putting it back afterwards. No new
-- state machine, and nothing to undo if the mod is removed mid-cycle.
--
-- ONLY FACTORY BUFFERS. A pre-chamber WE fitted is excluded deliberately: ours already
-- overloads on its own whenever the main chamber has room, so forcing it does nothing useful
-- and would put our own auto-overload logic in a race with the player.
function NonStopBaler.canOverloadNow(vehicle)
    local spec = vehicle.spec_baler
    if spec == nil or spec.buffer == nil or spec.buffer.fillUnitIndex == nil then
        return false, nil
    end

    if spec.nonStopBalerFitted then
        return false, nil
    end

    -- Same exclusion, other fitter: NonStopCotton builds its own from-scratch buffer too
    -- (installWorkAreaGuard sets spec.buffer.fillUnitIndex directly), but marks it via
    -- specCombine.nonStopCottonFitted, not spec.nonStopBalerFitted -- the check above never
    -- catches it. Without this, a cotton harvester's buffer read as a "factory buffer"
    -- eligible for forcing, which incorrectly won this function priority over
    -- canUnloadPartialNow in actionUnloadPartialBale every time (confirmed live
    -- 2026-09-17: "O" always showed "Overload the buffer now" on cotton, never the
    -- part-formed-bale prompt, since this returned true first and the caller returns
    -- immediately on that branch).
    if vehicle.spec_combine ~= nil and vehicle.spec_combine.nonStopCottonFitted then
        return false, nil
    end

    if spec.buffer.overloadingStartFillLevelPct == nil then
        return false, nil
    end

    -- A machine that always overloads immediately has nothing to force.
    if spec.nonStopBalerOrigOverloadPct == 0 then
        return false, nil
    end

    if spec.buffer.unloadingStarted then
        return false, nil
    end

    if vehicle.getIsTurnedOn ~= nil and not vehicle:getIsTurnedOn() then
        return false, nil
    end

    local level = vehicle:getFillUnitFillLevel(spec.buffer.fillUnitIndex) or 0
    local capacity = vehicle:getFillUnitCapacity(spec.buffer.fillUnitIndex) or 0
    -- At a 0% threshold we still need something in there, or the prompt would never go away.
    local required = math.max(1, capacity * (NonStopBaler.settings.earlyUnloadThresholdPct or 0.5))

    if level < required then
        return false, nil
    end

    return true, nil
end

--- Force the overload by lowering the engine's own threshold. Restored in the tick hook.
function NonStopBaler.startOverloading(vehicle)
    local spec = vehicle.spec_baler

    if spec.nonStopBalerOrigOverloadPct == nil then
        spec.nonStopBalerOrigOverloadPct = spec.buffer.overloadingStartFillLevelPct
    end

    spec.buffer.overloadingStartFillLevelPct = 0
    spec.nonStopBalerOverloadForced = true

    debugLog("forced overload on '%s' (threshold %s -> 0)",
        tostring(vehicle.configFileNameClean), tostring(spec.nonStopBalerOrigOverloadPct))
end

--- Eject whatever is in the chamber, without waiting for the bale to finish.
--
-- Deliberately thin. Everything that makes a part-bale correct is already in the base game
-- and we would only break it by reimplementing:
--
--     -- Baler:setIsUnloadingBale, :1795
--     spec.lastBaleFillLevel = fillLevel                    -- the REAL amount, chamber+buffer
--     self:addFillUnitFillLevel(..., delta, ...)            -- top the chamber up to full
--
--     -- Baler:dropBale, :2161
--     if spec.lastBaleFillLevel ~= nil and #spec.bales == 1 then
--         baleObject:setFillLevel(spec.lastBaleFillLevel)
--
-- So the engine already fills the chamber so the animation and physics behave, and then
-- writes the true litres onto the bale that lands. It also folds our pre-chamber into that
-- figure and drains it (:1805), which is exactly what we want on a mod whose whole purpose
-- is adding that pre-chamber.
--
-- FS25_UnloadBalesEarly hand-rolls both steps (scaleBaleToMax + a createBale interceptor)
-- because it calls finishBale() directly and so skips setIsUnloadingBale entirely. That is
-- the price of supporting cotton harvesters and two-chamber overloading, and copying it here
-- would mean re-doing work the engine is already doing correctly for us.
function NonStopBaler.actionUnloadPartialBale(vehicle)
    -- Overload first. On a two-chamber machine it is the more useful action and the one the
    -- player means; on everything else canOverloadNow is false and this costs a table lookup.
    if NonStopBaler.canOverloadNow(vehicle) then
        NonStopBaler.startOverloading(vehicle)
        return
    end

    local ok, reason = NonStopBaler.canUnloadPartialNow(vehicle)
    if not ok then
        if reason ~= nil then
            NonStopBaler.notify(vehicle, g_i18n:getText(reason))
        end
        return
    end

    vehicle:handleUnloadingBaleEvent()
end

--- Show the prompt only while the key would actually do something.
--
-- Baler.updateActionEvents is a plain static called from three places (:1229, :1703, :2660),
-- so appending reaches every baler without per-vehicle patching.
function NonStopBaler.balerUpdateActionEvents(vehicle)
    local spec = vehicle.spec_baler
    if spec == nil or spec.nonStopBalerActionEvents == nil
        or InputAction.NSB_UNLOAD_PARTIAL == nil then
        return
    end

    -- 1.4.2.0 stashed this id on the spec and poked it every frame. Action event ids are
    -- RECYCLED: requestActionEventUpdate() (AutoDrive, Courseplay, Baler:setBalerAutomaticDrop)
    -- frees the event in g_inputBinding but does NOT clear our table, so the entry below can
    -- name an id that now belongs to someone else's action. Symptom was a bale that would not
    -- leave the platform, with nothing in the log, because poking a live-but-unrelated id is a
    -- legal call. The parentEventsTable check after the lookup is what makes the write safe.

    local entry = spec.nonStopBalerActionEvents[InputAction.NSB_UNLOAD_PARTIAL]
    local actionEventId = entry ~= nil and entry.actionEventId or nil
    if actionEventId == nil then
        return
    end
    -- The id above is a cache, and requestActionEventUpdate() (AutoDrive / Courseplay,
    -- and Baler:setBalerAutomaticDrop) frees the event in g_inputBinding without clearing
    -- our table. Confirm the live event at this id is still the one we registered before
    -- we touch it -- a recycled id belongs to someone else's action.
    local liveEvent = g_inputBinding.events[actionEventId]
    if liveEvent == nil or liveEvent.parentEventsTable ~= spec.nonStopBalerActionEvents then
        return
    end

    -- One key, two meanings, so the prompt has to say which one you are about to get.
    local canOverload = NonStopBaler.canOverloadNow(vehicle)
    local usable = canOverload or NonStopBaler.canUnloadPartialNow(vehicle)

    if usable then
        g_inputBinding:setActionEventText(actionEventId,
            g_i18n:getText(canOverload and "NSF_overloadNow" or "NSF_unloadPartial"))
    end

    g_inputBinding:setActionEventActive(actionEventId, usable)
    g_inputBinding:setActionEventTextVisibility(actionEventId, usable)
end

--- Short on-screen message, falling back to the log if the HUD is unavailable.
function NonStopBaler.notify(vehicle, text)
    if g_currentMission ~= nil and g_currentMission.hud ~= nil
        and g_currentMission.hud.addSideNotification ~= nil then
        local ok = pcall(g_currentMission.hud.addSideNotification, g_currentMission.hud,
            FSBaseMission.INGAME_NOTIFICATION_INFO, text)
        if ok then
            return
        end
    end
    debugLog("%s", text)
end

-- Baler:onRegisterActionEvents clears spec.actionEvents (Baler.lua), so we keep our own
-- table or ours would be wiped every time the baler re-registers.
function NonStopBaler.balerOnRegisterActionEvents(vehicle, isActiveForInput, isActiveForInputIgnoreSelection)
    if not vehicle.isClient then
        return
    end

    -- EVERY baler, not just the ones we fitted a pre-chamber to.
    --
    -- This used to require spec.nonStopBalerFitted, which is set only on machines we added a
    -- buffer to. So anything with a FACTORY buffer -- cotton harvesters, the Goweil combos,
    -- two-chamber balers like the Rotana 180 Xtra-V -- never got the key, even though our
    -- early-unload tick hook was already running on them and already setting
    -- canUnloadUnfinishedBale. The capability was there; only the button was missing.
    --
    -- The wrapping toggle below is still gated on spec_baleWrapper, which is the right gate
    -- for it. This one has no reason to care how the chamber got there.
    local spec = vehicle.spec_baler
    if spec == nil or spec.fillUnitIndex == nil then
        return
    end

    spec.nonStopBalerActionEvents = spec.nonStopBalerActionEvents or {}
    vehicle:clearActionEventsTable(spec.nonStopBalerActionEvents)

    if not isActiveForInputIgnoreSelection then
        return
    end

    -- addActionEvent is preferred (the toggle should work with the PTO off);
    -- addPoweredActionEvent is the one Baler itself uses and is the safe fallback.
    local addFn = vehicle.addActionEvent or vehicle.addPoweredActionEvent
    if addFn == nil then
        return
    end

    -- Wrapping toggle: only meaningful on a machine that actually has a wrapper.
    if vehicle.spec_baleWrapper ~= nil and InputAction.NSB_TOGGLE_WRAPPING ~= nil then
        local ok, actionEventId = addFn(vehicle, spec.nonStopBalerActionEvents,
            InputAction.NSB_TOGGLE_WRAPPING, vehicle, NonStopBaler.actionToggleWrapping,
            false, true, false, true, nil)

        if ok and actionEventId ~= nil then
            g_inputBinding:setActionEventTextPriority(actionEventId, GS_PRIO_NORMAL)
            -- Imperative, describing what the key WILL do, to match the game's own entries
            -- ("Turn off baler", "Turn on automatic drop"). The old text reported current
            -- state instead, so "Bale wrapping: off" sat in a list of commands and read as
            -- an offer to switch wrapping off when it was already off.
            g_inputBinding:setActionEventText(actionEventId,
                g_i18n:getText(spec.nonStopBalerWrappingEnabled and "NSF_wrappingTurnOff"
                                                                 or "NSF_wrappingTurnOn"))
        end
    end

    -- Part-bale unload: every baler, wrapper or not.
    --
    -- Registered unconditionally, then shown or hidden per frame by
    -- balerUpdateActionEvents. Registration and visibility are different questions: the
    -- action has to exist for the key to be bindable at all, but the prompt should only
    -- appear while pressing it would do something.
    --
    -- The id is already nil at this point, cleared beside clearActionEventsTable above.
    if InputAction.NSB_UNLOAD_PARTIAL ~= nil then
        local ok, actionEventId = addFn(vehicle, spec.nonStopBalerActionEvents,
            InputAction.NSB_UNLOAD_PARTIAL, vehicle, NonStopBaler.actionUnloadPartialBale,
            false, true, false, true, nil)

        if ok and actionEventId ~= nil then
            g_inputBinding:setActionEventTextPriority(actionEventId, GS_PRIO_NORMAL)
            g_inputBinding:setActionEventText(actionEventId, g_i18n:getText("NSF_unloadPartial"))
            g_inputBinding:setActionEventActive(actionEventId, false)
        else
            log("WARNING: could not register the part-bale unload action; another mod may " ..
                "be bound to the same key")
        end
    end
end

function NonStopBaler.balerSaveToXMLFile(vehicle, xmlFile, key, usedModNames)
    -- Writing a path the savegame schema does not know about errors on every
    -- attribute, so stay silent rather than spam the log. Re-checked against the LIVE
    -- schema rather than trusting the flag, since the schema is rebuilt per mission.
    if not NonStopBaler.ensureSavegameSchema() then
        return
    end

    local spec = vehicle.spec_baler
    if spec == nil or spec.nonStopBalerWrappingEnabled == nil then
        return
    end
    -- key already ends in ".baler"; do not add it again. Logged so a future failure is
    -- visible with Debug on instead of being another silent nothing.
    local path = key .. "." .. NonStopBaler.SAVEGAME_KEY .. "#wrappingEnabled"
    xmlFile:setValue(path, spec.nonStopBalerWrappingEnabled)
    debugLog("saved %s = %s", path, tostring(spec.nonStopBalerWrappingEnabled))
end

-- Wrapper combos need a narrower stop than the one we removed.
--
-- Stock Baler:getIsWorkAreaActive blocks the pickup whenever a finished bale exists OR
-- the tailgate is not closed (Baler.lua:2384). Turning on nonStopBaling drops both
-- conditions. For a plain baler that is exactly what we want. For a baler-wrapper it is
-- too much: the wrapper only accepts a bale while it is idle
-- (BaleWrapper:allowsGrabbingBale, BaleWrapper.lua:1164, true only when
-- baleWrapperState == STATE_NONE), and a wrap cycle is far longer than an eject. Without
-- a stop, the baler finishes the next bale into a chamber whose outlet is still blocked,
-- and the two bales collide.
--
-- So we restore just one condition: a finished bale is waiting AND the wrapper cannot
-- take it. Everything else stays non-stop, including the whole tailgate cycle whenever
-- the wrapper is free, which is the part worth having.
function NonStopBaler.installWrapperGuard(vehicle)
    if vehicle.getIsWorkAreaActive == nil or vehicle.allowsGrabbingBale == nil then
        return false
    end

    local baseGetIsWorkAreaActive = vehicle.getIsWorkAreaActive

    vehicle.getIsWorkAreaActive = function(self, workArea)
        local spec = self.spec_baler
        if spec ~= nil and spec.bales ~= nil and #spec.bales > 0 then
            local ok, allowed = pcall(self.allowsGrabbingBale, self)
            if ok and not allowed then
                return false
            end
        end
        return baseGetIsWorkAreaActive(self, workArea)
    end

    return true
end

-- Baler.lua:1372 calls self:getFillVolumeUnloadInfo() unconditionally while overloading.
-- That function belongs to the FillVolume specialization, which is NOT a Baler
-- prerequisite (Baler.lua:198-203) — a baler without it would hard-crash every frame of
-- the overload. nil is a valid unloadInfo (the same function passes nil explicitly on
-- the main-unit path), so a stub is the correct fallback.
function NonStopBaler.getFillVolumeUnloadInfoStub(vehicle, unloadInfoIndex)
    return nil
end

-- =============================================================================
-- Eligibility
-- =============================================================================

function NonStopBaler.getOverride(vehicle)
    local name = vehicle.configFileNameClean
    if name == nil then
        return nil
    end
    return NonStopBaler.overrides[name]
end

-- Preference-only check: "do the current settings want this baler to have a
-- pre-chamber?" Deliberately says nothing about whether it already has one, so the live
-- refresh can ask the question about a baler we have already fitted.
function NonStopBaler.isWantedNow(vehicle, spec)
    local override = NonStopBaler.getOverride(vehicle)
    if override ~= nil then
        -- An explicit entry wins over the master switch AND over applyToSquareBalers,
        -- in both directions. Naming a machine means you meant that machine.
        if override.enabled then
            return true, "explicitly enabled in settings file"
        end
        return false, "excluded by settings file"
    end

    if not NonStopBaler.settings.enabled then
        return false, "disabled in settings"
    end

    -- spec_baleWrapper is the field Baler itself tests to detect a wrapper combo
    -- (Baler.lua:1720).
    if vehicle.spec_baleWrapper ~= nil and not NonStopBaler.settings.applyToWrapperBalers then
        return false, "baler-wrapper combo (applyToWrapperBalers is off)"
    end

    if not spec.isRoundBaler and not NonStopBaler.settings.applyToSquareBalers then
        return false, "square baler (applyToSquareBalers is off)"
    end

    return true, "eligible"
end

function NonStopBaler.shouldApply(vehicle, spec)
    -- Hard correctness checks first: these are not preferences, so an explicit
    -- per-baler override must not be able to bypass them.
    if spec.nonStopBaling then
        return false, "baler already has a buffer"
    end

    if not spec.hasUnloadingAnimation then
        return false, "no unloading animation"
    end

    if spec.fillUnitIndex == nil or vehicle.spec_fillUnit == nil then
        return false, "no fill unit"
    end

    -- No baler pickup means nothing can ever route crop into a pre-chamber.
    --
    -- Only a work area with functionName="processBalerArea" feeds the buffer. A machine
    -- like the modded Module Express 635 declares exactly one work area:
    --
    --     <workArea type="cutter" functionName="processCutterArea">
    --
    -- and gets its crop from <combine fillUnitIndex="1">, i.e. threshed straight into the
    -- bale chamber. Its maxPickupLitersPerSecond is never used because there is no pickup.
    --
    -- Fitting a buffer there is worse than useless. Baler:getIsWorkAreaActive:2371 reads
    --
    --     getFillUnitFreeCapacity(spec.buffer.fillUnitIndex or spec.fillUnitIndex)
    --
    -- so once a buffer exists that test switches from the bale chamber to the buffer. On a
    -- machine where nothing fills the buffer it always reports free space, the work area
    -- stops recognising that the chamber is full, and the header keeps running over crop it
    -- cannot take. That is the "kept driving, stopped harvesting, missed strips" case.
    --
    -- Tested by work area rather than by "has a combine spec", which would have wrongly
    -- excluded a cutting baler like the Premos 5000: those thresh AND have a real pickup.
    --
    -- Hard check, not a preference -- no per-baler override can conjure a pickup.
    local specWorkArea = vehicle.spec_workArea
    if specWorkArea ~= nil and type(specWorkArea.workAreas) == "table" then
        local hasBalerArea = false
        for _, workArea in ipairs(specWorkArea.workAreas) do
            if type(workArea) == "table" and workArea.functionName == "processBalerArea" then
                hasBalerArea = true
                break
            end
        end

        if not hasBalerArea then
            return false, "no baler pickup work area, so nothing would fill the pre-chamber"
        end
    end

    return NonStopBaler.isWantedNow(vehicle, spec)
end

-- =============================================================================
-- The hook
-- =============================================================================


-- Claim bales an autoload trailer is trying to collect.
--
-- BaleLoader.getBaleInRange (BaleLoader.lua:1751) is where the refusal happens:
--
--     local activeFarmId = self:getActiveFarm()
--     if activeFarmId ~= bale.ownerFarmId
--     and not accessHandler:canFarmAccessOtherId(activeFarmId, bale.ownerFarmId) then
--         if self.spec_baler == nil then
--             foundBaleType = nil
--             warning = spec.texts.youDoNotOwnBale
--
-- So the ownership has to change BEFORE that test runs -- hooking the pickup itself is too
-- late, because the loader never gets as far as picking anything up. We claim every bale
-- sitting in the grabber's trigger, then let the stock function run and find them ours.
--
-- Patched globally, not per vehicle: getBaleInRange is declared with a dot and called as
-- BaleLoader.getBaleInRange(self, ...) at :1267, so it is NOT one of the functions
-- SpecializationUtil.registerFunction copies onto the vehicle type. The call site resolves
-- it fresh every time.
--
-- MULTIPLAYER: refused outright. This would let you take bales belonging to another
-- player simply by driving a loader over them, which is not a decision to leave to a
-- setting someone might not read. isMultiplayerGame is checked per call rather than cached
-- because the mod loads before a mission exists.
function NonStopBaler.isMultiplayerGame()
    return g_currentMission ~= nil
       and g_currentMission.missionDynamicInfo ~= nil
       and g_currentMission.missionDynamicInfo.isMultiplayer == true
end


-- Let any baler dump a part-formed bale.
--
-- Nothing new is built here: the engine already has the whole path, switched off by two
-- XML attributes that default to unset (Baler.lua:481-482).
--
--     spec.unfinishedBaleThreshold = xmlFile:getValue(... "#unfinishedBaleThreshold", 2000)
--     spec.canUnloadUnfinishedBale = xmlFile:getValue(... "#canUnloadUnfinishedBale", false)
--
-- With those set, getCanUnloadUnfinishedBale (:2295) starts returning true, the eject
-- action appears (:1734), and setIsUnloadingBale forms the partial bale (:1802). It is
-- already pre-chamber aware -- both :1805 and :2292 add the buffer's contents to the fill
-- level, and :1819 drains the buffer into the bale -- so it composes with what we fit.
--
-- WHY PER TICK
--
-- The threshold the engine wants is a LITRE value, but the chamber is resized per bale type
-- and crop (:1517), so any fixed number silently means a different fraction of a bale after
-- the player switches bale size. We hold a percentage and recompute the litre value from
-- the live capacity -- but only when that capacity actually changes, so the common case is
-- one comparison.
--
-- Both readers must agree: getCanUnloadUnfinishedBale decides whether the action is
-- offered, setIsUnloadingBale (:1813) re-checks before forming the bale. Overriding only
-- the first would produce an eject prompt that does nothing.
function NonStopBaler.installEarlyUnload()
    if Baler == nil or Baler.onUpdateTick == nil then
        log("WARNING: Baler.onUpdateTick missing; unloading part-formed bales will not work")
        return false
    end

    Baler.onUpdateTick = Utils.appendedFunction(Baler.onUpdateTick, function(self)
        local spec = self.spec_baler
        if spec == nil or spec.fillUnitIndex == nil then
            return
        end

        -- Remember what the machine itself allowed, so switching the feature off puts it
        -- back rather than leaving every baler permanently able to dump part-bales.
        if spec.nonStopBalerOrigCanUnloadUnfinished == nil then
            spec.nonStopBalerOrigCanUnloadUnfinished = spec.canUnloadUnfinishedBale or false
            spec.nonStopBalerOrigUnfinishedThreshold = spec.unfinishedBaleThreshold
        end

        -- Capture the factory overload threshold before anyone forces it, and put it back the
        -- moment the overload it triggered has actually started. Leaving it at 0 would turn a
        -- one-off "go now" into a permanent change to how the machine behaves.
        if spec.buffer ~= nil and spec.buffer.fillUnitIndex ~= nil
            and spec.nonStopBalerOrigOverloadPct == nil and not spec.nonStopBalerFitted then
            spec.nonStopBalerOrigOverloadPct = spec.buffer.overloadingStartFillLevelPct
        end

        if spec.nonStopBalerOverloadForced and spec.buffer ~= nil
            and spec.buffer.unloadingStarted then
            spec.buffer.overloadingStartFillLevelPct = spec.nonStopBalerOrigOverloadPct
            spec.nonStopBalerOverloadForced = false
            debugLog("overload started; threshold restored to %s",
                tostring(spec.nonStopBalerOrigOverloadPct))
        end

        -- WHEN the flag is true matters as much as whether it is set.
        --
        -- Baler.actionEventUnloading (:2770) uses it as a two-way branch, not a permission:
        --
        --     if self:getCanUnloadUnfinishedBale() and not spec.platformReadyToDrop then
        --         self:handleUnloadingBaleEvent()   -- form a part-bale
        --     else
        --         self:dropBaleFromPlatform(false)  -- hand the finished bale on
        --     end
        --
        -- On a baler-wrapper the platform is the route to the wrapper, so a flag that is
        -- unconditionally true is a standing invitation to take the wrong branch.
        --
        -- So mirror the engine's own guard instead of fighting it: claim "can unload
        -- unfinished" ONLY while there is genuinely nothing else in the pipeline. The
        -- moment a real bale exists, or one is sitting on the platform, or a drop is
        -- running, the flag goes back to whatever the machine shipped with and every
        -- handoff behaves exactly as the base game intends.
        --
        -- This is why the feature can now apply to wrapper combos as well: it is no longer
        -- competing with the handoff, it stands down for it.
        if not NonStopBaler.settings.earlyUnload then
            -- Restore once, then write NOTHING on later ticks.
            --
            -- The first version rewrote both flags every tick even when disabled, so "off"
            -- was never the same as not having the feature at all -- which is exactly the
            -- difference between 1.1.0.0, where wrapping worked, and 1.2.0.0, where it did
            -- not. Turning the setting off could not restore the old behaviour because the
            -- hook kept running regardless.
            if not spec.nonStopBalerEarlyUnloadRestored then
                spec.nonStopBalerEarlyUnloadRestored = true
                spec.canUnloadUnfinishedBale = spec.nonStopBalerOrigCanUnloadUnfinished
                spec.unfinishedBaleThreshold = spec.nonStopBalerOrigUnfinishedThreshold
                spec.nonStopBalerLastChamberCapacity = nil
            end
            return
        end

        spec.nonStopBalerEarlyUnloadRestored = false

        local nothingElsePending = #spec.bales == 0
            and spec.platformReadyToDrop ~= true
            and spec.platformDropInProgress ~= true

        if not nothingElsePending then
            -- Stand down. Deliberately does NOT reset lastChamberCapacity: the threshold
            -- stays valid, we simply stop claiming the part-bale branch.
            spec.canUnloadUnfinishedBale = spec.nonStopBalerOrigCanUnloadUnfinished
            return
        end

        spec.canUnloadUnfinishedBale = true

        local capacity = self:getFillUnitCapacity(spec.fillUnitIndex)
        if capacity == nil or capacity == math.huge or capacity <= 0 then
            return
        end

        local pct = NonStopBaler.settings.earlyUnloadThresholdPct
        if capacity ~= spec.nonStopBalerLastChamberCapacity
            or pct ~= spec.nonStopBalerLastThresholdPct then

            spec.nonStopBalerLastChamberCapacity = capacity
            spec.nonStopBalerLastThresholdPct = pct
            spec.unfinishedBaleThreshold = math.max(1, capacity * pct)
        end
    end)

    return true
end

function NonStopBaler.balerOnLoad(vehicle, savegame)
    local spec = vehicle.spec_baler
    if spec == nil or spec.buffer == nil then
        return
    end

    if not NonStopBaler.settingsLoaded then
        NonStopBaler.loadSettings()
    end

    local label = tostring(vehicle.configFileNameClean or vehicle.configFileName)

    local ok, reason = NonStopBaler.shouldApply(vehicle, spec)
    if not ok then
        -- Report each baler/reason pair ONCE. Baler.onLoad runs again every time the
        -- vehicle is reconfigured, so browsing configurations in the shop produced a dozen
        -- identical "skipped" lines in a row and buried everything else in the log.
        local skipKey = label .. "|" .. tostring(reason)
        if not NonStopBaler.reportedSkips[skipKey] then
            NonStopBaler.reportedSkips[skipKey] = true
            debugLog("skipped '%s' (%s)", label, tostring(reason))
        end
        return
    end

    local specFU = vehicle.spec_fillUnit
    local main = specFU.fillUnits[spec.fillUnitIndex]
    if main == nil then
        log("WARNING: %s has no fill unit %d, skipping", label, spec.fillUnitIndex)
        return
    end

    local s = NonStopBaler.settings
    local pct = NonStopBaler.BUFFER_CAPACITY_PCT

    -- Bale chamber capacity is not final at load time (it is rewritten per bale type and
    -- crop in Baler:onFillUnitFillLevelChanged), so this is only a starting value. The
    -- engine resizes the buffer for us at Baler.lua:1520 because we set
    -- capacityPercentage below.
    local baseCapacity = main.capacity
    if baseCapacity == nil or baseCapacity == math.huge or baseCapacity <= 0 then
        baseCapacity = 4000
    end

    local bufferIndex = #specFU.fillUnits + 1
    local bufferCapacity = baseCapacity * pct

    table.insert(specFU.fillUnits, NonStopBaler.buildBufferFillUnit(vehicle, main, bufferIndex, bufferCapacity, "ROUNDBALE"))

    if vehicle.getFillVolumeUnloadInfo == nil then
        vehicle.getFillVolumeUnloadInfo = NonStopBaler.getFillVolumeUnloadInfoStub
    end

    -- Populate spec.buffer exactly as Baler:onLoad would have from XML (Baler.lua:559-591).
    spec.buffer.fillUnitIndex = bufferIndex
    spec.buffer.unloadInfoIndex = 1
    spec.buffer.capacityPercentage = pct
    spec.buffer.overloadingDuration = s.overloadingDuration
    spec.buffer.overloadingDelay = 0
    spec.buffer.overloadingTimer = 0
    spec.buffer.overloadingStartFillLevelPct = MathUtil.round(s.overloadingStartFillLevelPct, 2)
    spec.buffer.fillMainUnitAfterOverload = s.fillMainUnitAfterOverload
    spec.buffer.unloadingStarted = false
    spec.buffer.fillLevelToEmpty = 0

    -- Visuals we cannot provide without an i3d. Every one of these is nil-guarded on the
    -- engine side; the sample/effect tables must be empty tables rather than nil because
    -- SoundManager:playSamples iterates them directly (SoundManager.lua:1207).
    spec.buffer.dummyBale.available = false
    spec.buffer.overloadAnimation = nil
    spec.buffer.loadingStateAnimation = nil

    if vehicle.isClient then
        spec.buffer.overloadingEffects = spec.buffer.overloadingEffects or {}
        spec.buffer.overloadingAnimationNodes = spec.buffer.overloadingAnimationNodes or {}
        spec.buffer.samplesOverloadingStart = spec.buffer.samplesOverloadingStart or {}
        spec.buffer.samplesOverloadingStop = spec.buffer.samplesOverloadingStop or {}
        spec.buffer.samplesOverloadingWork = spec.buffer.samplesOverloadingWork or {}
    end

    -- The switch.
    spec.nonStopBaling = true

    -- Marks a pre-chamber as OURS. A factory buffer must never be touched by the live
    -- refresh, and we need the distinction to know what is safe to resize.
    spec.nonStopBalerFitted = true

    -- Always guard a wrapper combo, however it got enabled. Fitting one without this is
    -- what makes bales collide on the way out.
    local guarded = false
    -- Standing down means writing nothing at all: leaving nonStopBalerWrappingEnabled nil
    -- makes the BaleWrapper tick hook return immediately, so skipWrapping is never touched
    -- and whatever else owns wrapping is left alone.
    if vehicle.spec_baleWrapper ~= nil and NonStopBaler.shouldInstallWrappingToggle() then
        -- Wrapping toggle: default on, restored from the savegame if present.
        -- Register the savegame path now; the schema does not exist at mod load.
        NonStopBaler.ensureSavegameSchema()
        spec.nonStopBalerWrappingEnabled = true
        if savegame ~= nil and not savegame.resetVehicles then
            -- savegame.key is the VEHICLE key here, unlike the key saveToXMLFile is given,
            -- so ".baler" has to be spelled out. See ensureSavegameSchema.
            spec.nonStopBalerWrappingEnabled = savegame.xmlFile:getValue(
                savegame.key .. ".baler." .. NonStopBaler.SAVEGAME_KEY .. "#wrappingEnabled",
                true)
        end

        -- Deliberately NOT applying the state here. The wrapper's own onLoad may not have
        -- run yet, so its flags and bale types may not exist. The tick hook does it.
        if NonStopBaler.installWrappingToggle(vehicle) then
            debugLog("  '%s' wrapping toggle available (LSHIFT+Z), currently %s",
                label, spec.nonStopBalerWrappingEnabled and "on" or "off")
        else
            log("  WARNING: '%s' wrapping toggle unavailable (no bale wrapper spec)", label)
        end

        guarded = NonStopBaler.installWrapperGuard(vehicle)
        if guarded then
            debugLog("  '%s' is a baler-wrapper: pickup will still pause while a finished " ..
                "bale waits for the wrapper", label)
        else
            log("  WARNING: '%s' is a baler-wrapper but the wrapper guard could not be " ..
                "installed. Expect bales to collide during ejection.", label)
        end
    end

    debugLog("fitted pre-chamber to '%s': fill unit %d, %.0f l (matches %.0f l bale chamber), " ..
        "overload %d ms starting at %.0f%%",
        label, bufferIndex, bufferCapacity, baseCapacity,
        s.overloadingDuration, spec.buffer.overloadingStartFillLevelPct * 100)
end

-- =============================================================================
-- Live refresh
-- =============================================================================

-- Re-apply current settings to a baler that already has OUR pre-chamber.
-- Everything the buffer path reads at runtime is a plain field on spec.buffer plus the
-- fill unit's capacity, so all of it can be rewritten in place.
function NonStopBaler.refitVehicle(vehicle)
    local spec = vehicle.spec_baler
    local s = NonStopBaler.settings
    local pct = NonStopBaler.BUFFER_CAPACITY_PCT

    spec.buffer.capacityPercentage = pct
    spec.buffer.overloadingDuration = s.overloadingDuration
    spec.buffer.overloadingStartFillLevelPct = MathUtil.round(s.overloadingStartFillLevelPct, 2)
    spec.buffer.fillMainUnitAfterOverload = s.fillMainUnitAfterOverload

    -- Size off the CURRENT chamber capacity, not the load-time one: the engine rewrites
    -- it per bale type and crop (Baler.lua:1517).
    local mainCapacity = vehicle:getFillUnitCapacity(spec.fillUnitIndex)
    if mainCapacity == nil or mainCapacity == math.huge or mainCapacity <= 0 then
        mainCapacity = 4000
    end

    local newCapacity = mainCapacity * pct
    local bufferIndex = spec.buffer.fillUnitIndex
    local level = vehicle:getFillUnitFillLevel(bufferIndex) or 0

    -- noEventSend = false so the new capacity is synced to clients.
    vehicle:setFillUnitCapacity(bufferIndex, newCapacity, false)

    local bufferUnit = vehicle.spec_fillUnit.fillUnits[bufferIndex]
    if bufferUnit ~= nil then
        bufferUnit.defaultCapacity = newCapacity
    end

    -- setFillUnitCapacity does not clamp fillLevel (FillUnit.lua:1111), so shrinking
    -- below the current contents leaves the unit overfull. That is self-correcting --
    -- the overload loop drains it into the chamber -- but the pickup may cut out for a
    -- moment on the way, so say so rather than letting it look like a bug.
    local overfull = level > newCapacity

    return newCapacity, level, overfull
end

-- Reload settings from disk, THEN push them to the world.
--
-- Kept split from applySettingsToWorld because the in-game settings page already holds the
-- new values in memory -- it needs the applying half without the re-reading half.
function NonStopBaler.refresh()
    NonStopBaler.loadSettings()
    return NonStopBaler.applySettingsToWorld()
end

-- Push the CURRENT settings table to every baler in the world. Does not touch the file.
function NonStopBaler.applySettingsToWorld()
    -- Settings just changed, so what is excluded may have changed too. Let it be
    -- reported again rather than staying silent about a decision that is now different.
    NonStopBaler.reportedSkips = {}

    if g_currentMission == nil or g_currentMission.vehicleSystem == nil then
        return "Settings applied. No mission loaded, so nothing to re-apply."
    end

    -- Seeders first, before the baler loop below can return early on a save with no
    -- balers. Every path that changes settings ends here: leaving the settings page,
    -- the host's settings reaching a client, and nsbReloadSettings.
    if NonStopSeeder ~= nil and NonStopSeeder.applyToWorld ~= nil then
        local ok, err = pcall(NonStopSeeder.applyToWorld)
        if not ok then
            log("WARNING: could not apply direct seeding to the seeders: %s", tostring(err))
        end
    end

    -- Combines, for the same reason: before the baler loop's early return.
    if NonStopCombine ~= nil and NonStopCombine.applyToWorld ~= nil then
        local ok, err = pcall(NonStopCombine.applyToWorld)
        if not ok then
            log("WARNING: could not apply the combine settings: %s", tostring(err))
        end
    end

    -- Bananas too, so nsfBananaInfo shows the new rule straight away. The growth hook in
    -- NonStopBanana.lua applies it again before every growth pass anyway.
    if NonStopBanana ~= nil and NonStopBanana.apply ~= nil then
        local ok, err = pcall(NonStopBanana.apply)
        if not ok then
            log("WARNING: could not apply the banana setting: %s", tostring(err))
        end
    end

    local lines = {}
    local updated, fitted, blocked = 0, 0, 0

    for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
        local spec = vehicle.spec_baler
        if spec ~= nil and spec.buffer ~= nil then
            local label = tostring(vehicle.configFileNameClean)

            if spec.nonStopBalerFitted then
                -- Ours: retune in place.
                local newCapacity, level, overfull = NonStopBaler.refitVehicle(vehicle)
                updated = updated + 1
                table.insert(lines, string.format("  %s: resized to %.0f l%s",
                    label, newCapacity,
                    overfull and string.format(" (holding %.0f l, will drain down)", level) or ""))

                -- We deliberately do NOT remove a pre-chamber that is now excluded.
                -- Deleting a fill unit would shift every index above it, and spec fields
                -- all over the vehicle store indices by value.
                if not NonStopBaler.isWantedNow(vehicle, spec) then
                    table.insert(lines, "    now excluded by settings - restart to fully remove")
                    blocked = blocked + 1
                end
            elseif spec.nonStopBaling then
                table.insert(lines, string.format("  %s: factory buffer, left alone", label))
            elseif NonStopBaler.shouldApply(vehicle, spec) then
                -- Newly eligible: run the normal fitting path.
                NonStopBaler.balerOnLoad(vehicle, nil)
                if spec.nonStopBalerFitted then
                    fitted = fitted + 1
                end
            end
        end
    end

    if #lines == 0 then
        return "Settings reloaded. No balers in the world."
    end

    return string.format(
        "Settings reloaded. %d retuned, %d newly fitted, %d need a restart.\n%s\n" ..
        "NOTE: newly fitting a baler adds a fill unit, which is not safe mid-session " ..
        "in multiplayer. Single-player only.",
        updated, fitted, blocked, table.concat(lines, "\n"))
end

-- =============================================================================
-- Console commands
-- =============================================================================

function NonStopBaler:consoleReloadSettings()
    return NonStopBaler.refresh()
end


--- Dump the unloading state of every baler in the world.
--
-- Built for one symptom: a bale that will not move. The unload path is a knot of
-- interacting flags -- spec.bales, the platform pair, unloadingState, and the
-- canUnloadUnfinishedBale branch at Baler.actionEventUnloading (:2770) -- and guessing
-- which one is stuck has already cost a session. This prints all of them at once.
function NonStopBaler:consoleBalerState()
    local out = {}

    local stateNames = {}
    if Baler ~= nil then
        for _, name in ipairs({"UNLOADING_CLOSED", "UNLOADING_OPENING", "UNLOADING_OPEN",
                               "UNLOADING_CLOSING"}) do
            if Baler[name] ~= nil then
                stateNames[Baler[name]] = name
            end
        end
    end

    if g_currentMission == nil or g_currentMission.vehicleSystem == nil then
        return "No mission loaded."
    end

    local found = 0
    for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
        local spec = vehicle.spec_baler
        if spec ~= nil then
            found = found + 1
            table.insert(out, string.format("--- %s", tostring(vehicle.configFileNameClean)))
            table.insert(out, string.format("  bales pending      : %d", #spec.bales))
            table.insert(out, string.format("  unloadingState     : %s",
                stateNames[spec.unloadingState] or tostring(spec.unloadingState)))
            table.insert(out, string.format("  hasPlatform        : %s  readyToDrop=%s  dropInProgress=%s",
                tostring(spec.hasPlatform), tostring(spec.platformReadyToDrop),
                tostring(spec.platformDropInProgress)))
            table.insert(out, string.format("  canUnloadUnfinished: %s   (shipped as %s)",
                tostring(spec.canUnloadUnfinishedBale),
                tostring(spec.nonStopBalerOrigCanUnloadUnfinished)))
            table.insert(out, string.format("  threshold          : %s   (shipped as %s)",
                tostring(spec.unfinishedBaleThreshold),
                tostring(spec.nonStopBalerOrigUnfinishedThreshold)))

            for _, call in ipairs({"getCanUnloadUnfinishedBale", "isUnloadingAllowed"}) do
                if vehicle[call] ~= nil then
                    local ok, v = pcall(vehicle[call], vehicle)
                    table.insert(out, string.format("  %-19s: %s", call, ok and tostring(v) or "error"))
                end
            end

            if spec.fillUnitIndex ~= nil then
                -- The crop matters more than the litres. Bale.lua:822 sets supportsWrapping
                -- from the bale definition PER FILL TYPE, defaulting to false (:1398), so a
                -- crop the map does not mark wrappable can never be wrapped by any machine.
                local ftName = "?"
                local ftIndex = vehicle:getFillUnitFillType(spec.fillUnitIndex)
                if ftIndex ~= nil and g_fillTypeManager ~= nil then
                    local ok, n = pcall(g_fillTypeManager.getFillTypeNameByIndex,
                        g_fillTypeManager, ftIndex)
                    ftName = (ok and n) and tostring(n) or tostring(ftIndex)
                end
                table.insert(out, string.format("  chamber            : %.0f / %.0f l   fillType=%s",
                    vehicle:getFillUnitFillLevel(spec.fillUnitIndex) or 0,
                    vehicle:getFillUnitCapacity(spec.fillUnitIndex) or 0, ftName))
            end
            if spec.buffer ~= nil and spec.buffer.fillUnitIndex ~= nil then
                table.insert(out, string.format("  pre-chamber        : %.0f / %.0f l",
                    vehicle:getFillUnitFillLevel(spec.buffer.fillUnitIndex) or 0,
                    vehicle:getFillUnitCapacity(spec.buffer.fillUnitIndex) or 0))
            end

            local w = vehicle.spec_baleWrapper
            if w ~= nil then
                table.insert(out, string.format("  wrapping enabled   : %s",
                    tostring(spec.nonStopBalerWrappingEnabled)))
                table.insert(out, string.format("  baleWrapperState   : %s",
                    tostring(w.baleWrapperState)))
                table.insert(out, string.format("  currentBaleTypeIdx : %s",
                    tostring(spec.currentBaleTypeIndex)))

                -- The two things that decide whether a bale is actually wrapped
                -- (BaleWrapper.lua:1570):
                --     if bale:getSupportsWrapping() and not baleType.skipWrapping then
                -- We only control the second. Print both.
                for _, key in ipairs({"roundBaleWrapper", "squareBaleWrapper"}) do
                    local wrapper = w[key]
                    if type(wrapper) == "table" then
                        table.insert(out, string.format("  %s:", key))
                        table.insert(out, string.format("    skipUnsupported  : %s   (shipped as %s)",
                            tostring(wrapper.skipUnsupportedBales),
                            tostring(wrapper.nonStopBalerOrigSkipUnsupported)))
                        table.insert(out, string.format("    isCurrentWrapper : %s",
                            tostring(w.currentWrapper == wrapper)))

                        if type(wrapper.allowedBaleTypes) == "table" then
                            for i, baleType in ipairs(wrapper.allowedBaleTypes) do
                                if type(baleType) == "table" then
                                    table.insert(out, string.format(
                                        "    baleType[%d] skipWrapping = %s   (shipped as %s)",
                                        i, tostring(baleType.skipWrapping),
                                        tostring(baleType.nonStopBalerOrigSkipWrapping)))
                                end
                            end
                        else
                            table.insert(out, "    allowedBaleTypes : MISSING")
                        end
                    end
                end

                local currentBale = nil
                if w.currentWrapper ~= nil and w.currentWrapper.currentBale ~= nil
                    and NetworkUtil ~= nil then
                    local ok, b = pcall(NetworkUtil.getObject, w.currentWrapper.currentBale)
                    currentBale = ok and b or nil
                end
                if currentBale ~= nil then
                    local ok, supports = pcall(currentBale.getSupportsWrapping, currentBale)
                    table.insert(out, string.format("  bale in cradle     : supportsWrapping=%s  wrappingState=%s",
                        ok and tostring(supports) or "error",
                        tostring(currentBale.wrappingState)))
                else
                    table.insert(out, "  bale in cradle     : none")
                end
            end

            table.insert(out, "")
        end
    end

    if found == 0 then
        return "No balers in the world."
    end

    return table.concat(out, "\n")
end

function NonStopBaler:consoleInfo()
    if g_currentMission == nil or g_currentMission.vehicleSystem == nil then
        return "No mission loaded."
    end

    local lines = {}
    local count = 0

    for _, vehicle in pairs(g_currentMission.vehicleSystem.vehicles) do
        local spec = vehicle.spec_baler
        if spec ~= nil then
            count = count + 1
            local name = tostring(vehicle.configFileNameClean)
            local fullName = vehicle.getFullName ~= nil and vehicle:getFullName() or name

            if spec.nonStopBaling and spec.buffer ~= nil and spec.buffer.fillUnitIndex ~= nil then
                local level = vehicle:getFillUnitFillLevel(spec.buffer.fillUnitIndex) or 0
                local cap = vehicle:getFillUnitCapacity(spec.buffer.fillUnitIndex) or 0
                table.insert(lines, string.format(
                    "  %s [configFile=%s]: NON-STOP  unit %d  %.0f/%.0f l  overloading=%s  startPct=%.2f  duration=%dms",
                    fullName, name, spec.buffer.fillUnitIndex, level, cap,
                    tostring(spec.buffer.unloadingStarted),
                    spec.buffer.overloadingStartFillLevelPct or -1,
                    spec.buffer.overloadingDuration or -1))
            else
                local _, reason = NonStopBaler.shouldApply(vehicle, spec)
                table.insert(lines, string.format(
                    "  %s [configFile=%s]: stock  (%s)", fullName, name, tostring(reason)))
            end
        end
    end

    if count == 0 then
        return "No balers found."
    end

    return string.format("Balers (%d):\n%s", count, table.concat(lines, "\n"))
end

-- =============================================================================
-- Install
-- =============================================================================

if Baler ~= nil then
    -- SpecializationUtil.raiseEvent resolves spec[eventName] at call time
    -- (SpecializationUtil.lua:56), so replacing the field here is picked up by every
    -- vehicle type that already registered Baler as a listener.
    -- Register the savegame path in the same pass the game populates that schema.
    -- Runs once, after mods load, before any vehicle is instantiated.
    if Vehicle ~= nil and Vehicle.postInit ~= nil then
        Vehicle.postInit = Utils.appendedFunction(Vehicle.postInit, function()
            if NonStopBaler.ensureSavegameSchema() then
                debugLog("savegame schema registered")
            else
                log("WARNING: savegame schema unavailable in postInit; the wrapping " ..
                    "toggle will not persist")
            end
        end)
    else
        log("WARNING: Vehicle.postInit missing; falling back to lazy savegame schema registration")
    end

    Baler.onLoad = Utils.appendedFunction(Baler.onLoad, NonStopBaler.balerOnLoad)
    Baler.onRegisterActionEvents = Utils.appendedFunction(Baler.onRegisterActionEvents, NonStopBaler.balerOnRegisterActionEvents)

    -- Keeps the part-bale prompt in step with whether the key would actually work.
    if Baler.updateActionEvents ~= nil then
        Baler.updateActionEvents = Utils.appendedFunction(Baler.updateActionEvents, NonStopBaler.balerUpdateActionEvents)
    else
        log("WARNING: Baler.updateActionEvents missing; the part-bale prompt will always show")
    end
    Baler.saveToXMLFile = Utils.appendedFunction(Baler.saveToXMLFile, NonStopBaler.balerSaveToXMLFile)

    -- Pushes the wrapping toggle's current state to a client the moment this vehicle first
    -- streams to them, fixing the reconnect gap the active-toggle-only event left open.
    if Baler.onWriteStream ~= nil and Baler.onReadStream ~= nil then
        Baler.onWriteStream = Utils.appendedFunction(Baler.onWriteStream, NonStopBaler.balerOnWriteStream)
        Baler.onReadStream = Utils.appendedFunction(Baler.onReadStream, NonStopBaler.balerOnReadStream)
    else
        log("WARNING: Baler.onWriteStream/onReadStream missing; a client that (re)connects " ..
            "may see the wrong wrapping-toggle state until someone toggles it")
    end

    if ItemSystem ~= nil and ItemSystem.save ~= nil then
        ItemSystem.save = Utils.prependedFunction(ItemSystem.save, function()
            pcall(NonStopBaler.saveSettings)
        end)

    else
        log("WARNING: ItemSystem.save missing; settings are only written when you leave the " ..
            "settings page")
    end

    NonStopBaler.installSettingsSync()

    -- Patched on the BaleWrapper spec, not per vehicle: it has to run after BaleWrapper's
    -- own onUpdateTick, every tick, for every wrapper combo.
    NonStopBaler.installWrapperTickHook()

    -- Global for the same reason as the wrapper hook: onUpdateTick is an event listener
    -- (Baler.lua:272), so raiseEvent resolves it fresh each call.
    NonStopBaler.installEarlyUnload()

    addConsoleCommand("nsbBaler", "Dump the unloading state of every baler, for a stuck bale", "consoleBalerState", NonStopBaler)
    addConsoleCommand("nsbInfo", "List balers and their pre-chamber state", "consoleInfo", NonStopBaler)
    addConsoleCommand("nsbReloadSettings", "Reload settings from disk and re-apply to all balers in the world", "consoleReloadSettings", NonStopBaler)
    addConsoleCommand("nsbApply", "Alias for nsbReloadSettings", "consoleReloadSettings", NonStopBaler)

    local wrapOk, wrapWhy = NonStopBaler.shouldInstallWrappingToggle()
    log("Installed. Wrapping toggle %s (%s).",
        wrapOk and "enabled" or "standing down", tostring(wrapWhy))
else
    log("ERROR: Baler specialization not found, mod inactive.")
end

-- =============================================================================
-- An older copy of this mod, switched on as well
-- =============================================================================

--- Says so once, in the log and on screen. It changes nothing by itself.
function NonStopBaler.warnAboutOldCopy()
    for _, modName in ipairs(NonStopBaler.OLD_MOD_NAMES) do
        if modName ~= NonStopBaler.MOD_NAME and g_modIsLoaded ~= nil and g_modIsLoaded[modName] == true then
            log("ERROR: an older copy of this mod is switched on too: %s.zip. Both change the same machines. " ..
                "Quit without saving, delete %s.zip and load the save again.", modName, modName)

            if g_dedicatedServer == nil and InfoDialog ~= nil and InfoDialog.show ~= nil then
                InfoDialog.show(string.format(g_i18n:getText("NSF_oldCopy"), modName, modName))
            end
            return
        end
    end
end

-- Waits for the game to start, because the game fills g_modIsLoaded one mod at a time while
-- loading. It also waits for a closed menu, so the message does not land on top of one. A
-- dedicated server has nobody to close a menu, so it does not wait for that.
local oldCopyCheck = { done = false }

function oldCopyCheck:update(dt)
    if self.done or g_currentMission == nil or not g_currentMission.isMissionStarted then
        return
    end
    if g_dedicatedServer == nil and (g_gui == nil or g_gui:getIsGuiVisible()) then
        return
    end

    self.done = true
    local ok, err = pcall(NonStopBaler.warnAboutOldCopy)
    if not ok then
        log("WARNING: could not check for an older copy of this mod: %s", tostring(err))
    end
end

addModEventListener(oldCopyCheck)

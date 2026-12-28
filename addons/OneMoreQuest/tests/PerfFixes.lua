-- Regression tests for the performance fixes: database passThrough, view-bound warming, coalesced quest log
-- checks and idle map work.

local function loadChunk(path, ns, env)
    local chunk = assert(loadfile(path))
    if env then
        setfenv(chunk, env)
    end
    chunk("OneMoreQuest", ns)
end

test("AvailabilityIndex.build wraps DB scan in Database.passThrough", function()
    local passThroughCalls = 0
    local inPassThrough = false
    local readsDuringPass = 0
    local ns = {
        Database = {
            getQuestIds = function()
                return { 1, 2, 3 }
            end,
            getQuestField = function()
                if inPassThrough then
                    readsDuringPass = readsDuringPass + 1
                end
                return nil
            end,
            getCreatureField = function()
                return nil
            end,
            getObjectField = function()
                return nil
            end,
            getItemField = function()
                return nil
            end,
            getZoneId = function()
                return nil
            end,
            getAreaIds = function()
                return {}
            end,
            passThrough = function(fn, ...)
                passThroughCalls = passThroughCalls + 1
                inPassThrough = true
                local ok, err = pcall(fn, ...)
                inPassThrough = false
                if not ok then
                    error(err, 0)
                end
            end,
        },
        QuestHiding = {
            isHidden = function()
                return false
            end,
        },
        HiddenQuests = {},
        EventQuests = {},
        LearnedDungeons = {
            isInDungeon = function()
                return false
            end,
            getAreaIds = function()
                return {}
            end,
            getQuestIds = function()
                return {}
            end,
        },
        Chain = {},
        Log = {
            isOpen = function()
                return false
            end,
        },
        settings = {},
    }
    loadChunk("Quests/AvailabilityIndex.lua", ns)
    local built
    ns.AvailabilityIndex.build(function(index)
        built = index
    end)
    assert(built ~= nil, "index should be built")
    assert(passThroughCalls == 1, "expected 1 passThrough call, got " .. passThroughCalls)
    assert(readsDuringPass > 0, "expected quest DB reads inside passThrough")
end)

test("GatheringSpots build wraps DB scan in Database.passThrough", function()
    local env = setmetatable({
        C_Minimap = {
            GetNumTrackingTypes = function()
                return 1
            end,
            GetTrackingInfo = function()
                return { active = true, spellID = 2383 }
            end,
        },
    }, { __index = _G })
    local ns = {
        CreateFrame = function()
            return {
                SetScript = function() end,
                Show = function() end,
                Hide = function() end,
            }
        end,
        registerModule = function() end,
        GatheringNodes = { herb = { 1618, 1619 } },
        Database = {
            isAvailable = function()
                return true
            end,
            getObjectField = function()
                return { [1411] = { { 10, 20 } } }
            end,
            getUiMapId = function()
                return nil
            end,
            passThrough = function(fn, ...)
                fn(...)
            end,
        },
        Geometry = {
            getWorldPosition = function()
                return nil
            end,
        },
    }
    loadChunk("Map/GatheringSpots.lua", ns, env)
    ns.GatheringSpots.readTracking()
    local source = readFile("Map/GatheringSpots.lua")
    assert(
        source:find("ns%.Database%.passThrough%(fileSlice%)"),
        "expected passThrough(fileSlice) in GatheringSpots.lua"
    )
end)

test("MapMarks.warmGivers uses view bounds (not EVERYWHERE) and caches nil as NONE", function()
    local seenBounds, getQuestsCalls = nil, 0
    local viewBounds = { left = 0.2, right = 0.8, top = 0.2, bottom = 0.8 }
    local ns = {
        frameNumber = 10,
        settings = { shouldShowLowLevel = false },
        Availability = {
            isReady = function()
                return true
            end,
            isShownOnMap = function()
                return true
            end,
            getChangeKey = function()
                return "1:true"
            end,
            getQuests = function()
                getQuestsCalls = getQuestsCalls + 1
                return nil -- nil used to cause infinite re-queries!
            end,
        },
        Database = {
            getAreaId = function(id)
                return id
            end,
            getParentZoneId = function(id)
                return id
            end,
        },
        MapPins = {
            getView = function()
                return {
                    getZoneMapIds = function(_, bounds)
                        seenBounds = bounds
                        return { 1411, 1412 }
                    end,
                },
                    viewBounds
            end,
        },
        Timing = {
            measure = function(_, fn, ...)
                return fn(...)
            end,
        },
        MapMarks = {},
        MapMarksWorld = {
            isOn = function()
                return false
            end,
        },
        QuestState = {},
        on = function() end,
        registerModule = function() end,
    }
    loadChunk("Map/Marks/Compose.lua", ns)
    assert(ns.MapMarks.warmGivers(1411) == true, "first zone warmed")
    assert(seenBounds == viewBounds, "warmGivers must pass visible bounds, not EVERYWHERE")
    assert(ns.MapMarks.warmGivers(1411) == true, "second zone warmed")
    assert(ns.MapMarks.warmGivers(1411) == false, "all visible zones done")
    assert(ns.MapMarks.warmGivers(1411) == false, "should stay done (no re-query loop)")
    assert(getQuestsCalls == 2, "each nil zone should only be queried once, got " .. getQuestsCalls)
end)

test("Core coalesces 10 burst QUEST_LOG_UPDATE events into 1 signature check", function()
    local timers = {}
    local signatureCalls = 0
    local capturedOnEvent
    local env = setmetatable({
        CreateFrame = function()
            return {
                SetScript = function(_, script, fn)
                    if script == "OnEvent" then
                        capturedOnEvent = fn
                    end
                end,
                RegisterEvent = function() end,
            }
        end,
        C_Timer = {
            After = function(delay, fn)
                timers[#timers + 1] = { delay = delay, fn = fn }
            end,
            NewTicker = function()
                return { Cancel = function() end }
            end,
        },
        C_EventUtils = {
            IsEventValid = function()
                return true
            end,
        },
        C_Map = {},
        GetLocale = function()
            return "enUS"
        end,
        GetTime = function()
            return 100
        end,
        debugprofilestop = function()
            return 0
        end,
        SlashCmdList = {},
    }, { __index = _G })
    env._G = env
    local ns = {
        Timing = {
            isRecording = false,
            measure = function(_, fn, ...)
                return fn(...)
            end,
            noteCause = function() end,
            watchProblems = function() end,
        },
        Database = {
            isAvailable = function()
                return true
            end,
        },
        loadSettings = function(db)
            return db or {}
        end,
        tidySavedData = function() end,
    }
    loadChunk("Core/Core.lua", ns, env)
    ns.frameNumber = 5 -- live game mode
    ns.registerModule({
        name = "QuestState",
        changes = {
            QUEST_LOG_UPDATE = function()
                signatureCalls = signatureCalls + 1
                return false
            end,
        },
    })
    local source = readFile("Core/Core.lua")
    assert(source:find("queueLogCheck%(%)"), "Core.lua should call queueLogCheck() for QUEST_LOG_UPDATE")
    assert(capturedOnEvent ~= nil, "expected OnEvent handler")
    for _ = 1, 10 do
        capturedOnEvent(nil, "QUEST_LOG_UPDATE")
    end
    assert(signatureCalls == 0, "expected 0 synchronous sig checks during burst, got " .. signatureCalls)
    assert(#timers == 1, "expected exactly 1 deferred check timer, got " .. #timers)
    timers[1].fn()
    assert(signatureCalls == 1, "expected 1 signature check after debounce, got " .. signatureCalls)
end)

test("MapHover skips updateBoth when map closed and mouse off minimap (with 1 cleanup pass)", function()
    local onUpdate
    local mapVisible = false
    local env = setmetatable({
        WorldMapFrame = {
            IsVisible = function()
                return mapVisible
            end,
        },
        Minimap = {
            IsMouseOver = function()
                return false
            end,
        },
        CreateFrame = function()
            return {
                RegisterEvent = function() end,
                SetScript = function(_, script, fn)
                    if script == "OnUpdate" then
                        onUpdate = fn
                    end
                end,
            }
        end,
    }, { __index = _G })
    local ns = {
        CreateFrame = env.CreateFrame,
        registerModule = function() end,
        Timing = {
            measure = function(_, fn, ...)
                return fn(...)
            end,
        },
    }
    loadChunk("Map/MapHover.lua", ns, env)
    local calls = 0
    ns.MapHover.updateBoth = function()
        calls = calls + 1
    end
    ns.MapHover.create()
    assert(onUpdate ~= nil, "expected OnUpdate")
    -- Idle with map closed and cursor off minimap
    for _ = 1, 5 do
        onUpdate(nil, 0.1)
    end
    assert(calls == 0, "expected 0 calls while idle, got " .. calls)
    -- Open map -> active
    mapVisible = true
    onUpdate(nil, 0.1)
    assert(calls == 1, "expected call while map open")
    -- Close map -> 1 cleanup pass, then silent
    mapVisible = false
    onUpdate(nil, 0.1)
    assert(calls == 2, "expected 1 cleanup call on close")
    onUpdate(nil, 0.1)
    assert(calls == 2, "expected 0 calls after cleanup")
end)

test("MinimapPins.slide skips redundant placeCanvas calls when stationary", function()
    local source = readFile("Map/MinimapPins.lua")
    assert(
        source:find("if north == lastSlidNorth and west == lastSlidWest and pixelsPerYard == lastSlidScale then"),
        "expected stationary early-return in MinimapPins.slide"
    )
    assert(source:find("FULL_MOVE_SECONDS = 5"), "expected FULL_MOVE_SECONDS = 5")
    assert(source:find("FOREIGN_SCAN_SECONDS = 2%.0"), "expected FOREIGN_SCAN_SECONDS = 2.0")
end)

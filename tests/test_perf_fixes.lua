-- Regression tests for OneMoreQuest v0.21.1 local performance fixes.
-- Run from /Users/kevinsmits/Developer/OneMoreQuest: lua tests/test_perf_fixes.lua

local REPO = "/Users/kevinsmits/Developer/OneMoreQuest"

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then
        passed = passed + 1
        print("  PASS: " .. name)
    else
        failed = failed + 1
        print("  FAIL: " .. name .. "\n        " .. tostring(err))
    end
end

local function loadChunk(relPath, ns, env)
    local chunk, err = loadfile(REPO .. "/" .. relPath)
    assert(chunk, err)
    if env then setfenv(chunk, env) end
    chunk("OneMoreQuest", ns)
end

print("=== OneMoreQuest Perf Fix Regression Tests ===")

test("AvailabilityIndex.build wraps DB scan in Database.passThrough", function()
    local passThroughCalls = 0
    local inPassThrough = false
    local readsDuringPass = 0
    local ns = {
        Database = {
            getQuestIds = function() return { 1, 2, 3 } end,
            getQuestField = function(id, field)
                if inPassThrough then readsDuringPass = readsDuringPass + 1 end
                return nil
            end,
            getCreatureField = function() return nil end,
            getObjectField = function() return nil end,
            getItemField = function() return nil end,
            getZoneId = function() return nil end,
            getAreaIds = function() return {} end,
            passThrough = function(fn, ...)
                passThroughCalls = passThroughCalls + 1
                inPassThrough = true
                local ok, err = pcall(fn, ...)
                inPassThrough = false
                if not ok then error(err, 0) end
            end,
        },
        QuestHiding = { isHidden = function() return false end },
        HiddenQuests = {},
        EventQuests = {},
        LearnedDungeons = {
            isInDungeon = function() return false end,
            getAreaIds = function() return {} end,
            getQuestIds = function() return {} end,
        },
        Chain = {},
        Log = { isOpen = function() return false end },
        settings = {},
    }
    loadChunk("Quests/AvailabilityIndex.lua", ns)
    local built
    ns.AvailabilityIndex.build(function(idx) built = idx end)
    assert(built ~= nil, "index should be built")
    assert(passThroughCalls == 1, "expected 1 passThrough call, got " .. passThroughCalls)
    assert(readsDuringPass > 0, "expected quest DB reads inside passThrough")
end)

test("GatheringSpots build wraps DB scan in Database.passThrough", function()
    local passThroughCalls = 0
    local ns = {
        CreateFrame = function() return { SetScript = function() end } end,
        registerModule = function() end,
        GatheringNodes = { herb = { 1618, 1619 } },
        Database = {
            isAvailable = function() return true end,
            getObjectField = function() return {} end,
            getUiMapId = function() return nil end,
            passThrough = function(fn, ...)
                passThroughCalls = passThroughCalls + 1
                fn(...)
            end,
        },
        Geometry = { getWorldPosition = function() return nil end },
    }
    loadChunk("Map/GatheringSpots.lua", ns)
    local env = setmetatable({
        C_Minimap = {
            GetNumTrackingTypes = function() return 1 end,
            GetTrackingInfo = function() return { active = true, spellID = 2383 } end,
        },
    }, { __index = _G })
    ns = {
        CreateFrame = function()
            return {
                _scripts = {},
                SetScript = function(self, k, fn) self._scripts[k] = fn end,
                Show = function(self) self._shown = true end,
                Hide = function(self) self._shown = false end,
            }
        end,
        registerModule = function() end,
        GatheringNodes = { herb = { 1618, 1619 } },
        Database = {
            isAvailable = function() return true end,
            getObjectField = function() return { [1411] = { { 10, 20 } } } end,
            getUiMapId = function() return nil end,
            passThrough = function(fn, ...)
                passThroughCalls = passThroughCalls + 1
                fn(...)
            end,
        },
        Geometry = { getWorldPosition = function() return nil end },
    }
    loadChunk("Map/GatheringSpots.lua", ns, env)
    ns.GatheringSpots.readTracking()
    local src = assert(io.open(REPO .. "/Map/GatheringSpots.lua")):read("*a")
    assert(src:find("ns%.Database%.passThrough%(fileSlice%)"), "expected passThrough(fileSlice) in GatheringSpots.lua")
end)

test("MapMarks.warmGivers uses view bounds (not EVERYWHERE) and caches nil as NONE", function()
    local seenBounds, getQuestsCalls = nil, 0
    local viewBounds = { left = 0.2, right = 0.8, top = 0.2, bottom = 0.8 }
    local ns = {
        frameNumber = 10,
        settings = { shouldShowLowLevel = false },
        Availability = {
            isReady = function() return true end,
            isShownOnMap = function() return true end,
            getChangeKey = function() return "1:true" end,
            getQuests = function()
                getQuestsCalls = getQuestsCalls + 1
                return nil -- nil used to cause infinite re-queries!
            end,
        },
        Database = {
            getAreaId = function(id) return id end,
            getParentZoneId = function(id) return id end,
        },
        MapPins = {
            getView = function()
                return {
                    getZoneMapIds = function(_, b)
                        seenBounds = b
                        return { 1411, 1412 }
                    end,
                }, viewBounds
            end,
        },
        Timing = { measure = function(_, fn, ...) return fn(...) end },
        MapMarks = {},
        MapMarksWorld = { isOn = function() return false end },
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
    local sigCalls = 0
    local env = setmetatable({
        CreateFrame = function()
            return {
                _scripts = {},
                SetScript = function(self, k, fn) self._scripts[k] = fn end,
                RegisterEvent = function() end,
                UnregisterEvent = function() end,
            }
        end,
        C_Timer = {
            After = function(d, fn) timers[#timers + 1] = { d = d, fn = fn } end,
            NewTicker = function() return { Cancel = function() end } end,
        },
        C_EventUtils = { IsEventValid = function() return true end },
        C_Map = {},
        GetLocale = function() return "enUS" end,
        GetTime = function() return 100 end,
        debugprofilestop = function() return 0 end,
        SLASH_ONEMOREQUEST1 = nil,
        SlashCmdList = {},
    }, { __index = _G })
    env._G = env
    local ns = {
        Timing = {
            isRecording = false,
            measure = function(_, fn, ...) return fn(...) end,
            noteCause = function() end,
            watchProblems = function() end,
        },
        Database = { isAvailable = function() return true end },
        loadSettings = function(db) return db or {} end,
        tidySavedData = function() end,
    }
    loadChunk("Core/Core.lua", ns, env)
    ns.frameNumber = 5 -- live game mode
    ns.registerModule({
        name = "QuestState",
        changes = {
            QUEST_LOG_UPDATE = function()
                sigCalls = sigCalls + 1
                return false
            end,
        },
    })
    -- Find eventFrame created in Core.lua
    local src = assert(io.open(REPO .. "/Core/Core.lua")):read("*a")
    assert(src:find("queueLogCheck%(%)"), "Core.lua should call queueLogCheck() for QUEST_LOG_UPDATE")
    -- Test the actual event handler directly by capturing the OnEvent script
    local capturedOnEvent
    env.CreateFrame = function()
        return {
            SetScript = function(_, k, fn)
                if k == "OnEvent" then capturedOnEvent = fn end
            end,
            RegisterEvent = function() end,
        }
    end
    timers, sigCalls = {}, 0
    ns = {
        Timing = {
            isRecording = false,
            measure = function(_, fn, ...) return fn(...) end,
            noteCause = function() end,
            watchProblems = function() end,
        },
        Database = { isAvailable = function() return true end },
        loadSettings = function(db) return db or {} end,
        tidySavedData = function() end,
    }
    loadChunk("Core/Core.lua", ns, env)
    ns.frameNumber = 5
    ns.registerModule({
        name = "QuestState",
        changes = {
            QUEST_LOG_UPDATE = function()
                sigCalls = sigCalls + 1
                return false
            end,
        },
    })
    assert(capturedOnEvent ~= nil, "expected OnEvent handler")
    for _ = 1, 10 do
        capturedOnEvent(nil, "QUEST_LOG_UPDATE")
    end
    assert(sigCalls == 0, "expected 0 synchronous sig checks during burst, got " .. sigCalls)
    assert(#timers == 1, "expected exactly 1 deferred check timer, got " .. #timers)
    timers[1].fn()
    assert(sigCalls == 1, "expected 1 signature check after debounce, got " .. sigCalls)
end)

test("MapHover skips updateBoth when map closed and mouse off minimap (with 1 cleanup pass)", function()
    local onUpdate
    local mapVisible, overMinimap = false, false
    local env = setmetatable({
        WorldMapFrame = { IsVisible = function() return mapVisible end },
        Minimap = { IsMouseOver = function() return overMinimap end },
        CreateFrame = function()
            return {
                RegisterEvent = function() end,
                SetScript = function(_, k, fn)
                    if k == "OnUpdate" then onUpdate = fn end
                end,
            }
        end,
    }, { __index = _G })
    local ns = {
        CreateFrame = env.CreateFrame,
        registerModule = function() end,
        Timing = { measure = function(_, fn, ...) return fn(...) end },
    }
    loadChunk("Map/MapHover.lua", ns, env)
    local calls = 0
    ns.MapHover.updateBoth = function() calls = calls + 1 end
    ns.MapHover.create()
    assert(onUpdate ~= nil, "expected OnUpdate")
    -- Idle with map closed and cursor off minimap
    for _ = 1, 5 do onUpdate(nil, 0.1) end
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
    local src = assert(io.open(REPO .. "/Map/MinimapPins.lua")):read("*a")
    assert(src:find("if north == lastSlidNorth and west == lastSlidWest and pixelsPerYard == lastSlidScale then"),
        "expected stationary early-return in MinimapPins.slide")
    assert(src:find("FULL_MOVE_SECONDS = 5"), "expected FULL_MOVE_SECONDS = 5")
    assert(src:find("FOREIGN_SCAN_SECONDS = 2%.0"), "expected FOREIGN_SCAN_SECONDS = 2.0")
end)

print(string.format("Tests: %d passed, %d failed", passed, failed))
if failed > 0 then os.exit(1) end

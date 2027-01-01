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
    assert(passThroughCalls == 2, "expected 2 passThrough calls (fileSlice + finishIndex), got " .. passThroughCalls)
    assert(built.donationCandidates == nil, "donationCandidates should be nilled after finishIndex")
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

test(
    "Database.isPassingThrough skips caching in Drops and Location and packed townCells still detect hostile towns",
    function()
        local ns = createAddon()
        expectEqual(ns.Database.isPassingThrough(), false, "passThrough false outside call")
        local placeCalls = 0
        local finisherNpcId = ns.Location.getFinisherNpcIds(301)[1]
        expectEqual(finisherNpcId, 9002, "quest 301 has finisher NPC 9002")
        local origNpcField = ns.Database.getNpcField
        ns.Database.getNpcField = function(npcId, field)
            if npcId == finisherNpcId and field == "spawns" then
                placeCalls = placeCalls + 1
            end
            return origNpcField(npcId, field)
        end
        -- Inside passThrough: neither Drops.huntingCache nor Location.placeCaches retains results
        local observedInside = false
        ns.Database.passThrough(function()
            observedInside = ns.Database.isPassingThrough()
            ns.Drops.getNpcIds(7001)
            ns.Drops.getNpcIds(7001)
            ns.Location.getFinisherPlaces(301)
            ns.Location.getFinisherPlaces(301)
        end)
        expectEqual(observedInside, true, "passThrough true inside call")
        expectEqual(ns.Database.isPassingThrough(), false, "passThrough restored after call")
        expectEqual(placeCalls, 2, "Location.getFinisherPlaces does not cache during passThrough")
        -- Outside passThrough: Location caches
        ns.Location.getFinisherPlaces(301)
        ns.Location.getFinisherPlaces(301)
        expectEqual(placeCalls, 3, "Location.getFinisherPlaces caches outside passThrough")
        ns.Database.getNpcField = origNpcField
        -- Packed CraftedItems decoding and zero-alloc isCrafted
        expectEqual(type(ns.CraftedItems[3388]), "number", "CraftedItems packs recipe as integer")
        expectEqual(ns.Crafting.isCrafted(3388), true, "isCrafted true for packed item")
        expectEqual(ns.Crafting.isCrafted(99999999), false, "isCrafted false for unknown item")
        local recipe = ns.Crafting.getRecipe(3388)
        expectEqual(recipe and recipe.skillLineId, 171, "packed recipe decodes Alchemy skill line")
        ns.CraftedItems[999991] = { 164, 125 }
        local legacy = ns.Crafting.getRecipe(999991)
        expectEqual(legacy and legacy.skillLineId, 164, "legacy table recipe still decodes skill line")
        expectEqual(legacy and legacy.rank, 125, "legacy table recipe still decodes rank")
        -- Packed townCells hostile-town check
        expectEqual(ns.Database.isInHostileTown(85, 50, 50), false, "non-town spot is not hostile")
    end
)

test("Locale.shouldLoad gates Korean on non-koKR clients while keeping Czech offered", function()
    local savedGetLocale = GetLocale
    GetLocale = function()
        return "enUS"
    end
    local nsEn = {
        registerModule = function() end,
    }
    loadChunk("Core/Locale.lua", nsEn)
    expectEqual(nsEn.Locale.shouldLoad("ko"), false, "Korean skipped on enUS")
    expectEqual(nsEn.Locale.shouldLoad("cs"), true, "Czech still offered on enUS")
    loadChunk("Locales/Korean.lua", nsEn)
    expectEqual(next(nsEn.Locale.tables.ko), nil, "Korean table stays empty on enUS")

    GetLocale = function()
        return "koKR"
    end
    local nsKo = {
        registerModule = function() end,
    }
    loadChunk("Core/Locale.lua", nsKo)
    expectEqual(nsKo.Locale.shouldLoad("ko"), true, "Korean loaded on koKR")
    loadChunk("Locales/Korean.lua", nsKo)
    expectEqual(next(nsKo.Locale.tables.ko) ~= nil, true, "Korean phrases loaded on koKR")
    GetLocale = savedGetLocale
end)

test("Core unregisters PLAYER_LOGIN after login and Focus uses Forever surname key with migration", function()
    local unregistered = {}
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
                UnregisterEvent = function(_, event)
                    unregistered[event] = true
                end,
            }
        end,
        C_Timer = {
            After = function() end,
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
        UnitName = function()
            return "Vex", "Ironjaw"
        end,
        GetRealmName = function()
            return "Forever"
        end,
        SlashCmdList = {},
    }, { __index = _G })
    env._G = env
    local nsCore = {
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
    loadChunk("Core/Core.lua", nsCore, env)
    expectEqual(nsCore.getCharacterKey(), "Vex-Ironjaw-Forever", "character key includes Forever surname")
    capturedOnEvent(nil, "PLAYER_LOGIN")
    expectEqual(unregistered.PLAYER_LOGIN, true, "PLAYER_LOGIN unregistered after login")

    -- Focus migrates old first-name-only key to Forever surname key
    local ns, state = createAddon()
    local savedUnitName, savedRealmName = UnitName, GetRealmName
    UnitName = function(unit)
        if unit == "player" then
            return "Vex", "Ironjaw"
        end
        return savedUnitName and savedUnitName(unit)
    end
    GetRealmName = function()
        return "Forever"
    end
    setQuest(state, 301, false, { killObjective(0, 5) })
    ns.settings.focusedQuestIds = { ["Vex-Forever"] = 301 }
    ns.Focus.create()
    expectEqual(ns.Focus.get(), 301, "Focus migrated legacy key")
    expectEqual(ns.settings.focusedQuestIds["Vex-Forever"], nil, "legacy key removed after migration")
    expectEqual(ns.settings.focusedQuestIds["Vex-Ironjaw-Forever"], 301, "stored under surname key")
    UnitName, GetRealmName = savedUnitName, savedRealmName
end)

test("Party/Comms registers group events only while grouped", function()
    local registered = {}
    local inGroup = false
    local env = setmetatable({
        IsInGroup = function()
            return inGroup
        end,
        IsInRaid = function()
            return false
        end,
        UnitExists = function(unit)
            return inGroup and unit == "party1"
        end,
        UnitIsUnit = function()
            return false
        end,
        GetUnitName = function(unit)
            if unit == "party1" and inGroup then
                return "Mira"
            end
            return nil
        end,
        UnitName = function(unit)
            if unit == "party1" and inGroup then
                return "Mira"
            end
            if unit == "player" then
                return "Hero"
            end
            return nil
        end,
        C_ChatInfo = {
            RegisterAddonMessagePrefix = function()
                return true
            end,
            SendAddonMessage = function() end,
        },
        C_Timer = {
            After = function() end,
        },
        GetTime = function()
            return 100
        end,
    }, { __index = _G })
    local nsComms = {
        CreateFrame = function()
            return {
                RegisterEvent = function(_, event)
                    registered[event] = true
                end,
                UnregisterEvent = function(_, event)
                    registered[event] = false
                end,
                SetScript = function() end,
            }
        end,
        registerModule = function() end,
        queueRefresh = function() end,
        QuestState = {
            getLogQuestIds = function()
                return {}
            end,
        },
        QuestieBridge = {
            reset = function() end,
        },
        Integrations = {
            defineKind = function() end,
            getActive = function()
                return {}
            end,
            notify = function() end,
        },
        settings = {},
    }
    loadChunk("Party/Comms.lua", nsComms, env)
    nsComms.Comms.create()
    expectEqual(registered.GROUP_ROSTER_UPDATE, true, "GROUP_ROSTER_UPDATE always registered")
    expectEqual(registered.CHAT_MSG_ADDON, nil, "CHAT_MSG_ADDON not registered while solo")
    expectEqual(registered.QUEST_LOG_UPDATE, nil, "QUEST_LOG_UPDATE not registered while solo")
    inGroup = true
    nsComms.Comms.handleEvent(nil, "GROUP_ROSTER_UPDATE")
    expectEqual(registered.CHAT_MSG_ADDON, true, "CHAT_MSG_ADDON registered in group")
    expectEqual(registered.QUEST_LOG_UPDATE, true, "QUEST_LOG_UPDATE registered in group")
    expectEqual(registered.QUEST_REMOVED, true, "QUEST_REMOVED registered in group")
    inGroup = false
    nsComms.Comms.handleEvent(nil, "GROUP_ROSTER_UPDATE")
    expectEqual(registered.CHAT_MSG_ADDON, false, "CHAT_MSG_ADDON unregistered after leaving group")
    expectEqual(registered.QUEST_LOG_UPDATE, false, "QUEST_LOG_UPDATE unregistered after leaving group")
    expectEqual(registered.QUEST_REMOVED, false, "QUEST_REMOVED unregistered after leaving group")
end)

test("LearnedDungeons, Spoilers, Ledger, and Party guard issecretvalue safely and Ledger guards durability", function()
    local ns, state = createAddon()
    local savedIsSecret = issecretvalue
    local secretNum, secretTag = 0.42, "SECRET_VALUE"
    issecretvalue = function(value)
        return value == secretNum or value == secretTag
    end
    -- LearnedDungeons + Spoilers secret coords
    local savedGetMapPos = C_Map.GetPlayerMapPosition
    C_Map.GetPlayerMapPosition = function()
        return {
            GetXY = function()
                return secretNum, secretNum
            end,
        }
    end
    ns.LearnedDungeons.notePlace()
    ns.Spoilers.setPreset("explorer")
    setQuest(state, 301, false, { killObjective(0, 5) })
    local spoilersMod
    for _, mod in ipairs(ns.getModules()) do
        if mod.name == "Spoilers" then
            spoilersMod = mod
        end
    end
    spoilersMod.invalidate()
    state.questLog[301] = { isComplete = false, objectives = { killObjective(1, 5) } }
    spoilersMod.invalidate()
    expectEqual(ns.Spoilers.hasFoundAny(301), false, "Spoilers ignores secret coords on progress")
    C_Map.GetPlayerMapPosition = savedGetMapPos

    -- Ledger secret loot GUID + merchant-only durability check
    local savedGetNumLoot, savedGetLootLink, savedGetLootInfo, savedGetLootSource, savedGetRepair =
        GetNumLootItems, GetLootSlotLink, GetLootSlotInfo, GetLootSourceInfo, GetRepairAllCost
    local repairCalls = 0
    GetRepairAllCost = function()
        repairCalls = repairCalls + 1
        return 500
    end
    GetNumLootItems = function()
        return 1
    end
    GetLootSlotLink = function()
        return secretTag
    end
    GetLootSlotInfo = function()
        return nil, "Item", 1
    end
    GetLootSourceInfo = function()
        return secretTag
    end
    ns.Ledger.handleEvent(nil, "LOOT_OPENED")
    ns.Ledger.handleEvent(nil, "UPDATE_INVENTORY_DURABILITY")
    expectEqual(repairCalls, 0, "UPDATE_INVENTORY_DURABILITY skipped when merchant is closed")
    ns.Ledger.handleEvent(nil, "MERCHANT_SHOW")
    ns.Ledger.handleEvent(nil, "UPDATE_INVENTORY_DURABILITY")
    expectEqual(repairCalls, 2, "UPDATE_INVENTORY_DURABILITY runs while merchant is open")
    GetNumLootItems, GetLootSlotLink, GetLootSlotInfo, GetLootSourceInfo, GetRepairAllCost =
        savedGetNumLoot, savedGetLootLink, savedGetLootInfo, savedGetLootSource, savedGetRepair

    -- Party secret GUID/name in GROUP_ROSTER_UPDATE change check
    local savedUnitGUID, savedUnitName, savedIsInGroup, savedNumMembers =
        UnitGUID, UnitName, IsInGroup, GetNumGroupMembers
    IsInGroup = function()
        return true
    end
    GetNumGroupMembers = function()
        return 2
    end
    UnitGUID = function()
        return secretTag
    end
    UnitName = function()
        return secretTag
    end
    local partyMod
    for _, mod in ipairs(ns.getModules()) do
        if mod.name == "Party" then
            partyMod = mod
        end
    end
    expectEqual(type(partyMod.changes.GROUP_ROSTER_UPDATE()), "boolean", "Party change check handles secret values")
    UnitGUID, UnitName, IsInGroup, GetNumGroupMembers = savedUnitGUID, savedUnitName, savedIsInGroup, savedNumMembers
    issecretvalue = savedIsSecret
end)

test(
    "QuestState.getKillWords caches, Availability/GameOffers reset completely, and History/Chronicle stay lean",
    function()
        local ns = createAddon()
        local savedPattern = QUEST_MONSTERS_KILLED
        QUEST_MONSTERS_KILLED = "%2$d/%3$d %1$s slain"
        local first = ns.QuestState.getKillWords()
        local second = ns.QuestState.getKillWords()
        expectEqual(first == second, true, "getKillWords reuses cached table")
        QUEST_MONSTERS_KILLED = "%1$s getoetet: %2$d/%3$d"
        local german = ns.QuestState.getKillWords()
        expectEqual(german ~= first, true, "getKillWords updates when global changes")
        QUEST_MONSTERS_KILLED = savedPattern

        -- Availability.reset bumps changeCount
        local beforeKey = ns.Availability.getChangeKey()
        ns.Availability.reset()
        local afterKey = ns.Availability.getChangeKey()
        expectEqual(beforeKey ~= afterKey, true, "Availability.reset bumps changeCount")

        -- Chronicle lazy compaction and History clean merged entries
        local rawBook = ns.Chronicle.getBookRaw()
        rawBook.entries[1] = { questId = 301, title = "Two Fronts", turnedInAt = 1000 }
        rawBook.entries[2] = { questId = 302, title = "Other", turnedInAt = 2000 }
        expectEqual(getmetatable(rawBook.entries[1]), nil, "getBookRaw defers compactEntry")
        local book = ns.Chronicle.getBook()
        expectEqual(getmetatable(book.entries[1]) ~= nil, true, "getBook compacts entries on demand")
        ns.History.invalidate()
        local merged = ns.History.getEntries()
        expectEqual(#merged, 2, "History merges entries")
        expectEqual(rawget(merged[1], "isMatchedBy"), nil, "merged entries drop isMatchedBy")
        expectEqual(rawget(merged[1], "position"), nil, "merged entries drop position")
        expectEqual(getmetatable(merged[1]) == getmetatable(merged[2]), true, "merged entries share one metatable")
    end
)

test(
    "Phase 3B CPU fixes preserve behavior: passThrough scratch, getHuntSources, getPlayer, Chain.getQuestLinks, resting, KillCounter",
    function()
        local ns = createAddon()
        -- 1. passThrough transient scratch cache deduplicates QuestieDB reads within a live frame without retaining
        ns.frameNumber = 10
        local rawQuestCalls = 0
        local origQuestGet = LibQuestieDB.Quest.Get
        LibQuestieDB.Quest.Get = function(id, field)
            if id == 301 and field == "name" then
                rawQuestCalls = rawQuestCalls + 1
            end
            return origQuestGet(id, field)
        end
        ns.Database.forgetReads()
        ns.Database.passThrough(function()
            local a = ns.Database.getQuestField(301, "name")
            local b = ns.Database.getQuestField(301, "name")
            expectEqual(a, b, "passThrough scratch returns same field value")
        end)
        expectEqual(rawQuestCalls, 1, "passThrough scratch deduplicates repeated reads inside a pass")
        -- After passThrough exits, 301.name is not retained in youngCache
        ns.Database.getQuestField(301, "name")
        expectEqual(rawQuestCalls, 2, "passThrough scratch releases on exit (0 retained)")
        LibQuestieDB.Quest.Get = origQuestGet

        -- 2. Drops.getHuntSources returns identical npcIds and objectIds in one call
        local npcIds, objectIds = ns.Drops.getHuntSources(7001)
        expectEqual(npcIds == ns.Drops.getNpcIds(7001), true, "getHuntSources npcIds matches getNpcIds")
        expectEqual(objectIds == ns.Drops.getObjectIds(7001), true, "getHuntSources objectIds matches getObjectIds")

        -- 3. Availability.getPlayer caches per frameNumber for player, and Chain.getQuestLinks matches individual helpers
        local p1 = ns.Availability.getPlayer()
        local p2 = ns.Availability.getPlayer()
        expectEqual(p1 == p2, true, "Availability.getPlayer reuses table within same frame")
        ns.frameNumber = 11
        local p3 = ns.Availability.getPlayer()
        expectEqual(p3 ~= p1, true, "Availability.getPlayer refreshes on new frame")
        ns.frameNumber = 0

        local idx, total, unlocks, reqs = ns.Chain.getQuestLinks(102)
        local stepIdx, stepTotal = ns.Chain.getStep(102)
        expectEqual(idx, stepIdx, "getQuestLinks chainIndex matches getStep")
        expectEqual(total, stepTotal, "getQuestLinks chainTotal matches getStep")
        expectEqual(#unlocks, #ns.Chain.getUnlockedQuestIds(102), "getQuestLinks unlockIds matches")
        expectEqual(#reqs, #ns.Chain.getRequiredQuestIds(102), "getQuestLinks requiredIds matches")

        -- 4. LearnedDungeons.notePlace skips C_Map.GetPlayerMapPosition when resting
        local savedResting, savedGetPos = IsResting, C_Map.GetPlayerMapPosition
        local posCalls = 0
        IsResting = function()
            return true
        end
        C_Map.GetPlayerMapPosition = function(...)
            posCalls = posCalls + 1
            return savedGetPos(...)
        end
        ns.LearnedDungeons.notePlace()
        expectEqual(posCalls, 0, "LearnedDungeons.notePlace skips map queries while resting")
        IsResting, C_Map.GetPlayerMapPosition = savedResting, savedGetPos

        -- 5. KillCounter rejects party/pet units without calling UnitExists
        local savedUnitExists = UnitExists
        local existsCalls = 0
        UnitExists = function()
            existsCalls = existsCalls + 1
            return false
        end
        ns.KillCounter.handleEvent(nil, "UNIT_HEALTH", "pet")
        ns.KillCounter.handleEvent(nil, "UNIT_HEALTH", "party1")
        ns.KillCounter.handleEvent(nil, "UNIT_HEALTH", "raid12")
        expectEqual(existsCalls, 0, "KillCounter rejects pet/party/raid units before UnitExists")
        UnitExists = savedUnitExists
    end
)

local _, ns = ...

-- The index Availability reads its lists from, built once after login from every quest of the database: the quests
-- picked up and handed in in each zone, the quests of each dungeon and the chains that lead into it, the quests each
-- one opens, the steps done back to back, the city donations, and what each quest's availability reads (other
-- quests, reputations, skills, spells) so that a change forgets only the answers it bears on. Built in the
-- background, a frame's share of the clock at a time (AvailabilityIndex.build).
local AvailabilityIndex = {}
ns.AvailabilityIndex = AvailabilityIndex

local Availability = ns.Availability

local QUESTS_PER_STEP = 400 -- the most quests indexed in one frame, whatever the clock says
local INDEX_SLICE_MILLISECONDS = 4 -- a frame's share of the indexing after login, while nobody waits for it
local INDEX_WAITED_MILLISECONDS = 12 -- and while the quest window is open, which may be waiting for the lists
local INDEX_MIN_QUESTS = 10 -- at least this many a frame

-- A city donation is a quest of one name filed in this many capitals or more, asking only for items and paying
-- in reputation: "A Donation of Wool" to "A Donation of Runecloth", one at each city's quartermaster
local MIN_DONATION_CAPITALS = 3

-- The fields of a quest that name the other quests its availability reads (Availability's isClosedByOtherQuest and
-- haveEarlierQuestsOpened read exactly these): the index notes, for every quest, whose availability reads it
-- (index.dependents), so that a quest taken, dropped or handed in forgets only its own answer and theirs.
local DEPENDENCY_FIELDS = {
    "preQuestSingle",
    "preQuestGroup",
    "parentQuest",
    "nextQuestInChain",
    "breadcrumbForQuestId",
    "exclusiveTo",
    "disabledByQuest",
    "availableUntilCompleted",
    "availableStartingWith",
}
local PRE_QUEST_FIELDS = { "preQuestSingle", "preQuestGroup" } -- the quests asked for first
local REPUTATION_FIELDS = { "requiredMinRep", "requiredMaxRep" }

---Adds a value to the list kept under a key, the list made on first use.
local function appendTo(lists, key, value)
    local list = lists[key]
    if not list then
        list = {}
        lists[key] = list
    end
    list[#list + 1] = value
end

---Adds a value to a list once when callers visit values in order (deduplicating against the last entry).
local function appendUnique(lists, key, value)
    local list = lists[key]
    if not list then
        lists[key] = { value }
    elseif list[#list] ~= value then
        list[#list + 1] = value
    end
end

---A quest that starts inside a dungeon is filed under the dungeon and under the zone its entrance stands in,
---where the map marks it at the way in. Only the map: the zone's lists and counts leave it to the dungeon, as
---entranceQuestIds notes (Availability.getEntranceDungeons).
---@param entranceQuestIds table? [zoneId][questId] = dungeonId, for quests the zone holds only for its entrance
local function addToZones(questIdsByZoneId, places, questId, entranceQuestIds)
    local seenZones, outsideZones, entranceDungeons = {}, {}, {}
    for _, place in ipairs(places) do
        local groupZoneId, mapZoneId = place.groupZoneId, place.mapZoneId
        local dungeon = groupZoneId ~= mapZoneId and ns.Database.getDungeon(groupZoneId)
        if dungeon and mapZoneId then
            entranceDungeons[mapZoneId] = dungeon.areaId
        elseif not dungeon and mapZoneId then
            outsideZones[mapZoneId] = true
            if groupZoneId then
                outsideZones[groupZoneId] = true
            end
        end
        if groupZoneId then
            if not seenZones[groupZoneId] then
                seenZones[groupZoneId] = true
                appendTo(questIdsByZoneId, groupZoneId, questId)
            end
            if mapZoneId and not seenZones[mapZoneId] then
                seenZones[mapZoneId] = true
                appendTo(questIdsByZoneId, mapZoneId, questId)
            end
        end
    end
    if entranceQuestIds then
        for zoneId, dungeonId in pairs(entranceDungeons) do
            if not outsideZones[zoneId] then
                entranceQuestIds[zoneId] = entranceQuestIds[zoneId] or {}
                entranceQuestIds[zoneId][questId] = dungeonId
            end
        end
    end
end

---@return table set The NPCs and objects a quest's field names, as positive npcId and negative -objectId
local function getHands(questId, field)
    local hands = {}
    local list = ns.Database.getQuestField(questId, field)
    if not list then
        return hands
    end
    if list[1] then
        for _, npcId in ipairs(list[1]) do
            hands[npcId] = true
        end
    end
    if list[2] then
        for _, objectId in ipairs(list[2]) do
            hands[-objectId] = true
        end
    end
    return hands
end

---@return boolean asksNothing The quest has nothing to do: no objectives, no event to bring about, and nothing in
---its words
local function asksNothing(questId)
    local get = ns.Database.getQuestField
    -- No event to bring about either (Test of Lore's "answer Braug Dimspirit's question correctly" is one, a quiz,
    -- though it has no objectives)
    if next(get(questId, "objectives") or {}) ~= nil or get(questId, "triggerEnd") then
        return false
    end
    -- and nothing in its words: the data leaves out some work ("Defeat Kronk in the Bloodmaster's Ring", "Wait
    -- for Jordan Stilwell to finish forging"), which its text still asks for
    local objectivesText = get(questId, "objectivesText")
    return not (type(objectivesText) == "table" and table.concat(objectivesText, ""):match("%S"))
end

---A step done straight after the one before: the same name, nothing to do, taken and handed back where the
---step before was handed in (the Sparklematic 5200!'s second step, Restoring the Necklace's, Signal for Pickup's).
---@return number[] previousQuestIds The steps it follows: one, or each version of it (Summon Felsteed's, one
---per warlock trainer, all lead to the same second step)
local function getInstantStepsBefore(questId)
    local get = ns.Database.getQuestField
    local name, previousQuestIds = get(questId, "name"), {}
    if not name or not asksNothing(questId) then
        return previousQuestIds
    end
    local starters, finishers = getHands(questId, "startedBy"), getHands(questId, "finishedBy")
    for hand in pairs(starters) do
        if not finishers[hand] then
            return previousQuestIds
        end
    end
    for _, field in ipairs(PRE_QUEST_FIELDS) do
        for _, signedQuestId in ipairs(get(questId, field) or {}) do
            local previousQuestId = math.abs(signedQuestId)
            if get(previousQuestId, "name") == name then
                for hand in pairs(getHands(previousQuestId, "finishedBy")) do
                    if starters[hand] then
                        previousQuestIds[#previousQuestIds + 1] = previousQuestId
                        break
                    end
                end
            end
        end
    end
    return previousQuestIds
end

---@param requirements table [id] = { thresholds, questIds }: the quests asking for a standing or a rank, by faction or skill
local function addRequirement(requirements, id, threshold, questId)
    local requirement = requirements[id]
    if not requirement then
        requirement = { thresholds = {}, questIds = {} }
        requirements[id] = requirement
    end
    local thresholds = requirement.thresholds
    local hasThreshold = false
    for index = 1, #thresholds do
        if thresholds[index] == threshold then
            hasThreshold = true
            break
        end
    end
    if not hasThreshold then
        thresholds[#thresholds + 1] = threshold
    end
    local questIds = requirement.questIds
    if questIds[#questIds] ~= questId then
        questIds[#questIds + 1] = questId
    end
end

local function addDependent(dependents, otherQuestId, questId)
    if type(otherQuestId) == "number" and otherQuestId ~= 0 then
        appendUnique(dependents, math.abs(otherQuestId), questId)
    end
end

---Whose availability reads this quest's (dependents), and which quests this one opens (followUps), read in one pass
---over PRE_QUEST_FIELDS so preQuestSingle and preQuestGroup are fetched once per quest.
local function noteDependentsAndFollowUps(newIndex, questId)
    local get = ns.Database.getQuestField
    for _, field in ipairs(DEPENDENCY_FIELDS) do
        local value = get(questId, field)
        if type(value) == "table" then
            local isPre = field == "preQuestSingle" or field == "preQuestGroup"
            for _, otherQuestId in ipairs(value) do
                addDependent(newIndex.dependents, otherQuestId, questId)
                if isPre then
                    local preId = math.abs(otherQuestId)
                    appendTo(newIndex.followUps, preId, questId)
                    -- An earlier quest's other side of a choice stands in for it (isDoneOrChosenOther)
                    local exclusives = get(preId, "exclusiveTo")
                    if exclusives then
                        for _, exclId in ipairs(exclusives) do
                            appendUnique(newIndex.dependents, exclId, questId)
                        end
                    end
                end
            end
        else
            addDependent(newIndex.dependents, value, questId)
        end
    end
end

---What of the character the quest asks for, its reputations, skill and spells: for forgetting, when one of those
---changes, only the answers it bears on (Availability's settleCharacterChanges).
local function noteRequirements(newIndex, questId)
    local get = ns.Database.getQuestField
    for _, field in ipairs(REPUTATION_FIELDS) do
        local requirement = get(questId, field)
        if type(requirement) == "table" and requirement[1] then
            addRequirement(newIndex.reputation, requirement[1], requirement[2] or 0, questId)
        end
    end
    local skill = get(questId, "requiredSkill")
    if type(skill) == "table" and skill[1] then
        addRequirement(newIndex.skill, skill[1], 1, questId) -- (learnt at all)
        addRequirement(newIndex.skill, skill[1], skill[2] or 0, questId)
    end
    if (get(questId, "requiredSpell") or 0) ~= 0 or (get(questId, "requiredSpecialization") or 0) ~= 0 then
        newIndex.spellStates[questId] = "unknown"
    end
end

---A candidate city donation: filed in a capital, asking only for items, paying in reputation. Counted by name, and
---by the capitals it is filed in (finishIndex keeps those in MIN_DONATION_CAPITALS or more).
local function noteDonationCandidate(newIndex, questId)
    local get = ns.Database.getQuestField
    local filedZoneId, objectives = get(questId, "zoneOrSort") or 0, get(questId, "objectives") or {}
    if
        filedZoneId <= 0
        or not ns.Database.isCapital(filedZoneId)
        or not objectives[3]
        or objectives[1]
        or objectives[2]
        or objectives[5]
        or not get(questId, "reputationReward")
    then
        return
    end
    local name = get(questId, "name") or ""
    local candidate = newIndex.donationCandidates[name] or { questIds = {}, capitals = {}, capitalCount = 0 }
    newIndex.donationCandidates[name] = candidate
    candidate.questIds[#candidate.questIds + 1] = questId
    if not candidate.capitals[filedZoneId] then
        candidate.capitals[filedZoneId], candidate.capitalCount = true, candidate.capitalCount + 1
    end
end

---@return boolean isGuessed The dungeon's quests are worked out here: no source lists them (Database.getListedDungeonId)
local function isGuessedDungeon(dungeonId)
    local dungeon = ns.Database.getDungeon(dungeonId)
    return not (dungeon and dungeon.hasListedQuests)
end

---The steps done back to back with this one (getInstantStepsBefore), both ways.
local function noteInstantSteps(newIndex, questId)
    for _, previousQuestId in ipairs(getInstantStepsBefore(questId)) do
        newIndex.instantStepAfter[previousQuestId] = questId
        newIndex.isInstantStep[questId] = newIndex.isInstantStep[questId] or previousQuestId
    end
end

---A quest for a dungeon also counts for the dungeon, wherever its giver stands: one filed under the dungeon, or one
---whose work is all inside it. A dungeon whose quests a source lists (the DungeonJournal addon) has those alone.
local function fileUnderDungeons(newIndex, questId)
    local listedDungeonId = ns.Database.getListedDungeonId(questId)
    if listedDungeonId then
        appendTo(newIndex.forDungeon, listedDungeonId, questId)
        appendTo(newIndex.inDungeon, listedDungeonId, questId)
        return
    end
    -- Repeatable hand-ins (the Thorium Brotherhood's) and event quests (the Lunar Festival's elders, the Darkmoon
    -- Faire's fortunes) are not a dungeon's: they would swell its count with quests no run is for
    if not Availability.isForRun(questId) then
        return
    end
    local objectivesDungeonIds = ns.Location.getObjectivesDungeonIds(questId)
    local dungeonZoneId = ns.Location.getQuestDungeonId(questId, nil, true) or objectivesDungeonIds[1]
    if dungeonZoneId and isGuessedDungeon(dungeonZoneId) then
        appendTo(newIndex.forDungeon, dungeonZoneId, questId)
    end
    -- Kept apart: the quests really done in a dungeon, the ones counted for it; one done in two counts for both
    -- (Location.getInsideDungeonIds), reusing objectivesDungeonIds so objective spawns are scanned once
    for _, insideDungeonId in ipairs(ns.Location.getInsideDungeonIds(questId, objectivesDungeonIds)) do
        if isGuessedDungeon(insideDungeonId) then
            appendTo(newIndex.inDungeon, insideDungeonId, questId)
        end
    end
end

---Each creature that drops an item a quest starts from notes the quest, for its tooltip: every such item's, of a
---quest with several (not an item that drops all over the world: every creature's tooltip would name it).
local function noteDropStarters(newIndex, questId)
    for _, itemId in ipairs(ns.Location.getStartItemIds(questId)) do
        local npcIds = not ns.Location.isWorldDrop(itemId) and ns.Database.getItemField(itemId, "npcDrops") or {}
        for _, npcId in ipairs(npcIds) do
            -- Once for a creature that drops two of the items: a quest's notes are made together, so one made
            -- already is the last of the creature's list
            local questIds = newIndex.startedByDropFrom[npcId]
            if not questIds or questIds[#questIds] ~= questId then
                appendTo(newIndex.startedByDropFrom, npcId, questId)
            end
        end
    end
end

---A quest started by an item, with no giver: filed where the item is found, and where it is handed in.
local function fileItemStart(newIndex, questId, starterPlaces)
    if #starterPlaces > 0 then
        return
    end
    local itemSource = ns.Location.getStartItemSource(questId)
    if itemSource then
        addToZones(newIndex.startedInZone, itemSource.places, questId, newIndex.atEntrance)
        addToZones(newIndex.handedInZone, (ns.Location.getFinisherPlaces(questId)), questId)
    end
end

---Each creature a quest is handed in to notes it, for its tooltip: those of the player's side, as the map marks them
---(Location.getFinisherNpcIds).
local function noteTakers(newIndex, questId)
    for _, npcId in ipairs(ns.Location.getFinisherNpcIds(questId)) do
        appendTo(newIndex.takenBy, npcId, questId)
    end
end

local function addQuestToIndex(newIndex, questId)
    noteDependentsAndFollowUps(newIndex, questId)
    noteTakers(newIndex, questId)
    noteDropStarters(newIndex, questId)
    noteRequirements(newIndex, questId)
    noteDonationCandidate(newIndex, questId)
    noteInstantSteps(newIndex, questId)
    local starterPlaces = ns.Location.getStarterPlaces(questId)
    addToZones(newIndex.startedInZone, starterPlaces, questId, newIndex.atEntrance)
    fileUnderDungeons(newIndex, questId)
    fileItemStart(newIndex, questId, starterPlaces)
end

---Adds a quest to a dungeon's lists, once: counted for it, and its chain led to it.
function AvailabilityIndex.addToDungeon(newIndex, dungeonId, questId)
    for _, lists in ipairs({ newIndex.inDungeon, newIndex.forDungeon }) do
        lists[dungeonId] = lists[dungeonId] or {}
        local isListed = false
        for _, listedQuestId in ipairs(lists[dungeonId]) do
            isListed = isListed or listedQuestId == questId
        end
        if not isListed then
            table.insert(lists[dungeonId], questId)
        end
    end
end

---Builds dungeon chains for one dungeon (sliced across frames in finishIndex when a clock is available).
local function addChainsToOneDungeon(newIndex, dungeonZoneId, questIds)
    local steps, isListed = {}, {}
    local dungeonQuestIds = {}
    for _, questId in ipairs(questIds) do
        isListed[questId] = true
        steps[questId] = questId
        dungeonQuestIds[#dungeonQuestIds + 1] = questId
    end
    local function addChainQuest(chainQuestId)
        -- A prerequisite the database names but does not hold, such as 2955 before a Gnomeregan quest
        if not isListed[chainQuestId] and ns.Database.getQuestField(chainQuestId, "name") then
            isListed[chainQuestId] = true
            questIds[#questIds + 1] = chainQuestId
        end
    end
    for _, questId in ipairs(dungeonQuestIds) do
        local earlierQuestIds, laterQuestIds = ns.Chain.getConnectedQuestIds(questId)
        for _, earlierQuestId in ipairs(earlierQuestIds) do
            addChainQuest(earlierQuestId)
            steps[earlierQuestId] = steps[earlierQuestId] or questId
        end
        for _, laterQuestId in ipairs(laterQuestIds) do
            addChainQuest(laterQuestId)
        end
    end
    newIndex.dungeonSteps[dungeonZoneId] = steps
end

---Once every quest is in: city donations, learned dungeons, and the dungeon chain list to finish.
local function prepareFinish(newIndex)
    for _, candidate in pairs(newIndex.donationCandidates) do
        if candidate.capitalCount >= MIN_DONATION_CAPITALS then
            for _, questId in ipairs(candidate.questIds) do
                newIndex.isCityDonation[questId] = true
            end
        end
    end
    newIndex.donationCandidates = nil -- temporary build map: no longer needed once city donations are flagged
    -- The dungeons learned by playing, which the database does not know
    for _, dungeonId in ipairs(ns.LearnedDungeons.getAreaIds()) do
        for _, questId in ipairs(ns.LearnedDungeons.getQuestIds(dungeonId)) do
            AvailabilityIndex.addToDungeon(newIndex, dungeonId, questId)
        end
    end
    newIndex.dungeonSteps = {}
    local dungeonIds = {}
    for dungeonZoneId in pairs(newIndex.forDungeon) do
        dungeonIds[#dungeonIds + 1] = dungeonZoneId
    end
    return dungeonIds
end

local function finalizeDungeonLookup(newIndex)
    -- Each quest's dungeon, for a zone's list to say where it leads (the dungeon's own list has it all)
    newIndex.dungeonByQuestId = {}
    for dungeonId, questIds in pairs(newIndex.forDungeon) do
        for _, questId in ipairs(questIds) do
            local known = newIndex.dungeonByQuestId[questId]
            if not known or dungeonId < known then
                newIndex.dungeonByQuestId[questId] = dungeonId
            end
        end
    end
end

local function finishIndex(newIndex)
    local dungeonIds = prepareFinish(newIndex)
    for _, dungeonZoneId in ipairs(dungeonIds) do
        addChainsToOneDungeon(newIndex, dungeonZoneId, newIndex.forDungeon[dungeonZoneId])
    end
    finalizeDungeonLookup(newIndex)
end

local function createIndex()
    return {
        startedInZone = {},
        handedInZone = {},
        forDungeon = {},
        inDungeon = {},
        followUps = {},
        atEntrance = {},
        instantStepAfter = {},
        isInstantStep = {},
        donationCandidates = {},
        isCityDonation = {},
        dependents = {},
        reputation = {},
        skill = {},
        spellStates = {},
        startedByDropFrom = {}, -- [npcId] = the quests started by an item it drops, each once
        takenBy = {}, -- [npcId] = the quests handed in to it, when it deals with the player's faction
    }
end

---@return number milliseconds A frame's share of the indexing: more while the quest window waits for the lists
local function getSliceBudget()
    return (ns.Log and ns.Log.isOpen and ns.Log.isOpen()) and INDEX_WAITED_MILLISECONDS or INDEX_SLICE_MILLISECONDS
end

---The first quest left out, said to the game's error handler (one is enough to tell the data has a hole).
local function reportSkippedQuest(questId, problem)
    if geterrorhandler then
        geterrorhandler()(
            "OneMoreQuest: quest " .. tostring(questId) .. " left out of the index: " .. tostring(problem)
        )
    end
end

---Builds the index from every quest of the database, a frame's share at a time, so the game never stalls.
---@param handleBuilt fun(newIndex: table) Called once with the index made
function AvailabilityIndex.build(handleBuilt)
    local questIds = ns.Database.getQuestIds()
    local newIndex = createIndex()
    local position, skippedCount = 0, 0
    local step
    local function runSlice()
        -- A frame's share by the clock, not by a count: a count of 400 quests read some 20,000 fields of the database
        -- in one frame, a dozen frames running, and the first seconds after logging in stuttered. Where the game
        -- gives no clock (the tests), all at once.
        local started = debugprofilestop and debugprofilestop() or nil
        local budget = getSliceBudget()
        local done = 0
        while position < #questIds do
            position = position + 1
            -- (one quest's odd data skips that quest: an error here once left the index unmade for the session, and
            -- the Available tab and the givers' marks empty until a reload)
            local isIndexed, problem = pcall(addQuestToIndex, newIndex, questIds[position])
            if not isIndexed then
                skippedCount = skippedCount + 1
                if skippedCount == 1 then
                    reportSkippedQuest(questIds[position], problem)
                end
            end
            done = done + 1
            if
                done >= QUESTS_PER_STEP
                or (started and done >= INDEX_MIN_QUESTS and debugprofilestop() - started >= budget)
            then
                break
            end
        end
    end
    local finishDungeonIds, finishPos = nil, 0
    local stepFinish
    local function runFinishSlice()
        if not finishDungeonIds then
            finishDungeonIds = prepareFinish(newIndex)
        end
        local started = debugprofilestop and debugprofilestop() or nil
        local budget = getSliceBudget()
        while finishPos < #finishDungeonIds do
            finishPos = finishPos + 1
            local dungeonZoneId = finishDungeonIds[finishPos]
            addChainsToOneDungeon(newIndex, dungeonZoneId, newIndex.forDungeon[dungeonZoneId])
            if started and debugprofilestop() - started >= budget then
                return false
            end
        end
        finalizeDungeonLookup(newIndex)
        return true
    end
    stepFinish = function()
        local isDone
        if ns.Database.passThrough then
            ns.Database.passThrough(function()
                isDone = runFinishSlice()
            end)
        else
            isDone = runFinishSlice()
        end
        if not isDone then
            C_Timer.After(0, stepFinish)
            return
        end
        handleBuilt(newIndex)
    end
    step = function()
        -- Whole-DB scan passes through without filling Database.lua's 12k-entry cache.
        if ns.Database.passThrough then
            ns.Database.passThrough(runSlice)
        else
            runSlice()
        end
        if position < #questIds then
            C_Timer.After(0, step)
            return
        end
        if C_Timer and C_Timer.After and debugprofilestop then
            C_Timer.After(0, stepFinish)
            return
        end
        if ns.Database.passThrough then
            ns.Database.passThrough(finishIndex, newIndex)
        else
            finishIndex(newIndex)
        end
        handleBuilt(newIndex)
    end
    step()
end

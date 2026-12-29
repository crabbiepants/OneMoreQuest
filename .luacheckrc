-- luacheck (the Lua linter) for our addons and tools: bun run lint:lua. Formatting is StyLua's
-- (stylua.toml); this looks for mistakes: globals made or read by accident (an addon's most common bug: a missing
-- "local" leaks into every other addon), unused variables and values, redefinitions, unreachable code.
std = "lua51"
max_line_length = false -- StyLua's (stylua.toml): what it cannot wrap (a long string) stays as written
ignore = {
    "212", -- an unused argument: event handlers and methods keep the signature the game gives them
    "42.", -- shadowing a local, and
    "43.", -- an upvalue: closures reuse a name on purpose (self, frame)
    "542", -- an empty if branch: written for its comment, saying what is left alone
    "581", -- "not (x == y)": sometimes written so on purpose
}
exclude_files = { "node_modules/**" }

-- Every global the game offers on Forever (the client's API, the game's own Lua and frames, QuestieDB's), kept
-- alongside the addon so a name the client lacks is caught as well as a misspelled one.
local function readList(path)
    local chunk = loadfile(path)
    return chunk and chunk() or {}
end
read_globals = readList(".luacheck/forever-globals.lua")
local function add(list, names)
    for _, name in ipairs(names) do
        list[#list + 1] = name
    end
end
-- Other addons ours work with when they are there (each use checks first)
add(read_globals, {
    "Questie",
    "QuestieLoader",
    "TomTom",
    "Auctionator",
    "TnnysMobLoot_Starter",
    "TnnysMobLoot_Forever",
    "ChatThrottleLib",
    "GetLibQuestieDB", -- (QuestieDB 1.1.12 and later; the list above is made with an older one)
})
-- The game's frames from addons it loads on demand: there once loaded (each use checks first)
add(read_globals, { "BattlefieldMapFrame" })
-- Older clients' functions, Forever has none of them: each is only a fallback behind the C_ function first asked
-- (C_QuestLog.GetInfo before GetQuestLogTitle...). Not GetItemInfo and its kin: the ledger asked for those alone and
-- kept no loot on Forever: each such fallback is excused on its own line ("luacheck: ignore 113"), so a new use
-- of them stays a warning
add(read_globals, {
    "GetSpellInfo",
    "GetFactionInfoByID",
    "SendAddonMessage",
    "RegisterAddonMessagePrefix",
    "DisableAddOn",
    "GetNumAddOns",
    "GetAddOnInfo",
    "IsAddOnLoaded",
    "GetAddOnMetadata",
    "GetNumTradeSkills",
    "GetTradeSkillInfo",
    "GetTradeSkillItemLink",
    "GetTrackingTexture",
    "GetQuestsCompleted",
    "GetQuestTagInfo",
    "GetMouseFocus",
    "GetCoinTextureString",
    "GetQuestLogTitle",
    "GetNumQuestLogEntries",
})

-- What our addons make global on purpose: their saved variables, slash commands and popups
files["addons/OneMoreQuest/**"] = {
    globals = {
        "OneMoreQuestDB",
        "SlashCmdList",
        "StaticPopupDialogs",
        "SLASH_ONEMOREQUEST1",
        "SLASH_ONEMOREQUEST2",
        -- The public API (Core/PublicAPI.lua), and the list an addon loaded before it registers through
        "OneMoreQuestAPI",
        "OneMoreQuestPending",
    },
}
-- A function of the addon a reader can hold in their head (CLAUDE.md, Style): over this, split it into named steps.
-- (Not the tests and scenarios: they are long scripts on purpose.)
files["addons/OneMoreQuest/**"].max_cyclomatic_complexity = 25
-- The parts of the log and the map marks each start with the same header naming their sibling parts (local Compose,
-- Look, Layout... = MapMarks.Compose...) and the addon's name: kept whole in every part, used or not
for _, folder in ipairs({ "Log", "Map/Marks" }) do
    files["addons/OneMoreQuest/" .. folder .. "/**"] = { ignore = { "211/^%u%l", "211/addonName" } }
end
-- The public API's example addon (docs/API.md) calls the API
-- (an example puts its start on OneMoreQuest's waiting list, which it may make)
files["tools/examples/**"] = { read_globals = { "OneMoreQuestAPI" }, globals = { "OneMoreQuestPending" } }
-- (MapUtils' own table of tabs, which OneMoreQuest adds its tab to)
files["addons/OneMoreQuest/Integrations/MapUtils.lua"] = { globals = { "_G" } }

-- The unit tests run outside the game on a fake one (tests/FakeGame.lua), which sets the game's globals up itself;
-- a helper's several answers are read one at a time
files["addons/OneMoreQuest/tests/**"] = { ignore = { "11.", "12.", "311" }, max_cyclomatic_complexity = false }

-- ManureFillCore.lua
-- The menu's manure pit page and the fdhManure console command: fill (or
-- empty) the nearest slurry, manure or digestate store of your farm.
--
--   * the stores are the game's own storages: a barn's own storage (its slurry
--     pit), slurry tanks and lagoons (silo placeables), silo extensions and
--     manure heaps;
--   * the fill is set with the store's own setFillLevel, as a delivery does:
--     a tank raises its fill plane;
--   * a manure heap with walls (the game's manure pit) is filled like a silage
--     pit instead (BunkerFillCore.fillHeap): flat just under its walls, a
--     sloped face at the open end, kept off the thin walls. Its storage holds
--     4,000,000 l, and the game's own tipping piles that against the walls and
--     through them. "Full" there means up to the walls, the others a share of
--     that height. A heap with no walls found is filled the game's way;
--   * "full" is all the store can take of that fill type: what is in it plus
--     its free capacity (a store shared by several fill types counts the
--     others, as the game does). A store that takes one kind at a time (a
--     slurry tank with digestate in it) is left alone, with a note saying so.

ManureFillCore = {}
local P = ManureFillCore

P.FILLTYPES = {
    {key = "slurry", name = "LIQUIDMANURE", title = "slurry"},
    {key = "manure", name = "MANURE", title = "manure"},
    {key = "digestate", name = "DIGESTATE", title = "digestate"}
}
P.AMOUNTS = {
    {key = "full", label = "Full", share = 1},
    {key = "75", label = "Three quarters full", share = 0.75},
    {key = "50", label = "Half full", share = 0.5},
    {key = "25", label = "A quarter full", share = 0.25},
    {key = "empty", label = "Empty it", share = 0}
}
P.MAX_DISTANCE = 100 -- m from you to the store
P.last = {fillType = 1, amount = 1}

local function log(fmt, ...)
    FarmDevHelper.log("manure: " .. fmt, ...)
end

local function notify(text, isError)
    FarmDevHelper.notify(text, isError)
end

local function thousands(value)
    local s = string.format("%d", math.floor(value + 0.5))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return (out:gsub("^,", ""))
end

---------------------------------------------------------------------------
-- the stores
---------------------------------------------------------------------------

-- the storages a placeable keeps
local function storagesOf(placeable)
    local list = {}
    local husbandry = placeable.spec_husbandry
    if husbandry ~= nil and husbandry.storage ~= nil then
        table.insert(list, husbandry.storage)
    end
    local silo = placeable.spec_silo
    if silo ~= nil then
        for _, storage in ipairs(silo.storages or {}) do
            table.insert(list, storage)
        end
    end
    local extension = placeable.spec_siloExtension
    if extension ~= nil and extension.storage ~= nil then
        table.insert(list, extension.storage)
    end
    local heap = placeable.spec_manureHeap
    if heap ~= nil and heap.manureHeap ~= nil then
        table.insert(list, heap.manureHeap)
    end
    return list
end

local function whereYouAre()
    if g_localPlayer ~= nil then
        local x, _, z = g_localPlayer:getPosition()
        if x ~= nil then
            return x, z
        end
    end
    local x, _, z = getWorldTranslation(getCamera())
    return x, z
end

-- every store of slurry, manure or digestate, nearest first:
-- {placeable, storage, name, distance, isMine, fillTypes = {{key, index, title}}}
function P.findStores()
    local list = {}
    local mission = g_currentMission
    if mission == nil or mission.placeableSystem == nil then
        return list
    end
    local farmId = mission:getFarmId()
    local px, pz = whereYouAre()
    for _, placeable in ipairs(mission.placeableSystem.placeables) do
        for _, storage in ipairs(storagesOf(placeable)) do
            local fillTypes = {}
            for _, entry in ipairs(P.FILLTYPES) do
                local index = g_fillTypeManager:getFillTypeIndexByName(entry.name)
                if index ~= nil and storage:getIsFillTypeSupported(index) then
                    table.insert(fillTypes, {key = entry.key, index = index, title = entry.title})
                end
            end
            if #fillTypes > 0 then
                local node = storage.rootNode
                if node == nil or node == 0 then
                    node = placeable.rootNode
                end
                local x, _, z = getWorldTranslation(node)
                local owner = storage.getOwnerFarmId ~= nil and storage:getOwnerFarmId() or placeable:getOwnerFarmId()
                local entry = {
                    placeable = placeable,
                    storage = storage,
                    name = placeable:getName() or "?",
                    distance = math.sqrt((x - px) ^ 2 + (z - pz) ^ 2),
                    isMine = owner == farmId,
                    fillTypes = fillTypes
                }
                local heap = placeable.spec_manureHeap
                if heap ~= nil and heap.manureHeap == storage then
                    entry.pit = BunkerFillCore.heapEntry(placeable, storage)
                end
                table.insert(list, entry)
            end
        end
    end
    table.sort(list, function(a, b) return a.distance < b.distance end)
    return list
end

-- the nearest store of your farm within MAX_DISTANCE, or nil and why not
function P.nearest()
    local stores = P.findStores()
    for _, entry in ipairs(stores) do
        if entry.isMine and entry.distance <= P.MAX_DISTANCE then
            return entry
        end
    end
    if #stores == 0 then
        return nil, "no slurry tanks, manure heaps or barns with a slurry pit on this map"
    end
    local first = stores[1]
    if first.distance <= P.MAX_DISTANCE then
        return nil, string.format("%s (%.0f m away) is not your farm's", first.name, first.distance)
    end
    return nil, string.format("no slurry tank, manure heap or barn of yours within %d m (nearest: %s, %.0f m away). Go to it first.",
        P.MAX_DISTANCE, first.name, first.distance)
end

-- what is in it now, and the most it can hold, of one fill type
function P.levels(entry, fillType)
    local storage = entry.storage
    local now = storage:getFillLevel(fillType.index) or 0
    local most = now + math.max(storage:getFreeCapacity(fillType.index) or 0, 0)
    return now, most
end

-- when nothing of this fill type fits because another kind is in it:
-- that kind's title, litres and console word (nil if it is free)
function P.blockedBy(entry, fillType)
    local now, most = P.levels(entry, fillType)
    if most > 0 or now > 0 then
        return nil
    end
    local storage = entry.storage
    local levels = storage.getFillLevels ~= nil and storage:getFillLevels() or {}
    for index, litres in pairs(levels) do
        if index ~= fillType.index and litres > 0.5 then
            local title, key = nil, nil
            for _, other in ipairs(entry.fillTypes) do
                if other.index == index then
                    title, key = other.title, other.key
                end
            end
            if title == nil then
                local info = g_fillTypeManager:getFillTypeByIndex(index)
                title = info ~= nil and string.lower(info.title or "?") or "something else"
            end
            return title, litres, key
        end
    end
    return nil
end

function P.describe(entry)
    if entry.pit ~= nil then
        local now = P.levels(entry, entry.fillTypes[1])
        return string.format("%s, %.0f m away: %s l of manure in it", entry.name, entry.distance, thousands(now))
    end
    local parts = {}
    for _, fillType in ipairs(entry.fillTypes) do
        local now, most = P.levels(entry, fillType)
        table.insert(parts, string.format("%s %s of %s l", fillType.title, thousands(now), thousands(most)))
    end
    return string.format("%s, %.0f m away: %s", entry.name, entry.distance, table.concat(parts, ", "))
end

-- sets one fill type to amount.litres, or amount.share of all it can hold
-- (clamped to what it can hold). Returns the text, and true when refused.
-- A walled manure heap: amount.share of "up to the walls", amount.height (m)
-- or amount.litres, tipped like a pit.
function P.fill(entry, fillType, amount)
    if entry.pit ~= nil then
        local wantsSome = (amount.height or amount.litres or amount.share or 0) > 0
        if not wantsSome then
            local removed = BunkerFillCore.clearHeap(entry.pit)
            local text = string.format("%s: emptied of manure (%s l taken away)", entry.name, thousands(removed))
            log("%s", text)
            return text
        end
        local text, refused = BunkerFillCore.fillHeap(entry.pit, amount)
        if text ~= nil then
            return text, refused
        end
        log("%s: %s; filled the game's way instead", entry.name, tostring(refused))
        if amount.height ~= nil then
            return string.format("%s: found no walls, so a height can't be used here; pick full, a share or litres", entry.name), true
        end
    end
    local now, most = P.levels(entry, fillType)
    local litres = amount.litres or most * amount.share
    local otherTitle, otherLitres, otherKey = P.blockedBy(entry, fillType)
    if otherTitle ~= nil and (amount.litres or amount.share) > 0 then
        local how = otherKey ~= nil and string.format(" (fdhManure %s empty, or Empty it in the menu)", otherKey) or ""
        return string.format("%s has %s l of %s in it and takes one kind at a time: empty that first%s",
            entry.name, thousands(otherLitres), otherTitle, how), true
    end
    local target = math.max(0, math.min(litres, most))
    entry.storage:setFillLevel(target, fillType.index)
    local text
    if target <= 0 then
        text = string.format("%s: emptied of %s (%s l taken away)", entry.name, fillType.title, thousands(now))
    else
        text = string.format("%s: %s l of %s now (was %s l, holds %s l)", entry.name, thousands(target),
            fillType.title, thousands(now), thousands(most))
    end
    log("%s", text)
    return text
end

---------------------------------------------------------------------------
-- menu and console
---------------------------------------------------------------------------

-- a walled heap: amounts by height, up to just under its walls
local function chooseHeapAmount(entry, plan)
    local labels = {}
    for i, amount in ipairs(P.AMOUNTS) do
        if amount.share >= 1 then
            labels[i] = string.format("Full: just under the walls (%.1f m, about %s l)", plan.height, thousands(plan.volume))
        elseif amount.share > 0 then
            labels[i] = string.format("%s (%.1f m high)", amount.label, math.max(plan.height * amount.share, BunkerFillCore.MIN_HEIGHT))
        else
            labels[i] = amount.label
        end
    end
    FarmDevHelper.choose("Manure", P.describe(entry) .. ". Fills between the walls, with a slope at the open end.", labels,
        function(index)
            P.last.amount = index
            local share = P.AMOUNTS[index].share
            if share > 0 then
                share = math.max(share, BunkerFillCore.MIN_HEIGHT / plan.height)
            end
            local text, refused = P.fill(entry, entry.fillTypes[1], {share = share})
            notify(text, refused)
        end, P.last.amount)
end

local function chooseAmount(entry, fillType)
    if entry.pit ~= nil then
        local plan = BunkerFillCore.makePlan(entry.pit, nil, true)
        if plan ~= nil then
            chooseHeapAmount(entry, plan)
            return
        end
    end
    local _, most = P.levels(entry, fillType)
    if P.blockedBy(entry, fillType) ~= nil then
        local text = P.fill(entry, fillType, {share = 1})
        notify(text, true)
        return
    end
    local labels = {}
    for i, amount in ipairs(P.AMOUNTS) do
        if amount.share > 0 then
            labels[i] = string.format("%s (%s l)", amount.label, thousands(most * amount.share))
        else
            labels[i] = amount.label
        end
    end
    local title = fillType.title:sub(1, 1):upper() .. fillType.title:sub(2)
    FarmDevHelper.choose(title, P.describe(entry), labels, function(index)
        P.last.amount = index
        local text, refused = P.fill(entry, fillType, {share = P.AMOUNTS[index].share})
        notify(text, refused)
    end, P.last.amount)
end

function P.openMenu()
    local entry, err = P.nearest()
    if entry == nil then
        notify("Farm Dev Helper: " .. err, true)
        return
    end
    if #entry.fillTypes == 1 then
        chooseAmount(entry, entry.fillTypes[1])
        return
    end
    local labels = {}
    for i, fillType in ipairs(entry.fillTypes) do
        labels[i] = fillType.title:sub(1, 1):upper() .. fillType.title:sub(2)
    end
    local default = P.last.fillType
    if default > #labels then
        default = 1
    end
    FarmDevHelper.choose("Manure pit", P.describe(entry), labels, function(index)
        P.last.fillType = index
        chooseAmount(entry, entry.fillTypes[index])
    end, default)
end

-- fdhManure [slurry|manure|digestate] [full|75|50|25|empty|<litres>] | list
function P.consoleCommand(...)
    local words = {}
    for i = 1, select("#", ...) do
        local word = select(i, ...)
        if word ~= nil and tostring(word) ~= "" then
            for part in string.gmatch(string.lower(tostring(word)), "%S+") do
                table.insert(words, part)
            end
        end
    end
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return "fdhManure only works in a single-player game or on the host"
    end
    if words[1] == "list" then
        local stores = P.findStores()
        for _, entry in ipairs(stores) do
            log("%s%s", P.describe(entry), entry.isMine and "" or " (not yours)")
        end
        return string.format("%d slurry and manure stores listed in the log", #stores)
    end
    local entry, err = P.nearest()
    if entry == nil then
        return err
    end
    local keys = {}
    for i, fillType in ipairs(entry.fillTypes) do
        keys[i] = fillType.key
    end
    local usage = string.format("%s. Usage: fdhManure [%s] [full|75|50|25|empty|<litres>%s], or fdhManure list",
        P.describe(entry), table.concat(keys, "|"), entry.pit ~= nil and "|<height>m] [show|walls" or "")

    if words[1] == "show" or words[1] == "walls" then
        if entry.pit == nil then
            return entry.name .. " is not a manure heap with walls"
        end
        local plan, err = BunkerFillCore.makePlan(entry.pit, nil)
        if plan == nil then
            return err
        end
        if words[1] == "show" then
            return BunkerFillCore.showPlan(plan)
        end
        log("%s walls: %s. %s", entry.name, plan.wallText, table.concat(plan.toeText, ", "))
        return string.format("%s: fills to %.2f m (about %s l). %s (details in the log)", entry.name, plan.height,
            thousands(plan.volume), BunkerFillCore.wallSummary(plan))
    end

    local fillType, amount = nil, nil
    for _, word in ipairs(words) do
        local found = false
        for _, ft in ipairs(entry.fillTypes) do
            if ft.key == word then
                fillType, found = ft, true
            end
        end
        if not found then
            if word == "full" then
                amount = {share = 1}
            elseif word == "empty" then
                amount = {share = 0}
            elseif string.match(word, "^%d*%.?%d+m$") ~= nil then
                if entry.pit == nil then
                    return "a height only works on a manure heap with walls. " .. usage
                end
                amount = {height = tonumber(string.sub(word, 1, -2))}
            elseif tonumber(word) ~= nil then
                -- up to 100 is a percentage, more is litres
                local value = tonumber(word)
                amount = value <= 100 and {share = math.max(value, 0) / 100} or {litres = value}
            else
                return "not here: " .. word .. ". " .. usage
            end
        end
    end
    if #words == 0 then
        return usage
    end
    fillType = fillType or entry.fillTypes[1]
    local text = P.fill(entry, fillType, amount or {share = 1})
    return text
end

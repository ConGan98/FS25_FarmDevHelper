-- BunkerFillCore.lua
-- The "bunkerFill" console command and the menu's silage pit page (FarmDevHelper.lua).
--
--   bunkerFill            fill the nearest pit (covered, fermented silage)
--   bunkerFill 2.2        fill the nearest pit to 2.2 m above the floor
--   bunkerFill open       fill it but leave it open, not rolled: roll it and
--                         cover it yourself ('open half': half rolled already).
--                         Works with a height too: bunkerFill 2.6 open
--   bunkerFill walls      only measure the pit and print what it found
--   bunkerFill show       draw the measured walls and planned heap for 30 s
--   bunkerFill 2.6        (on a pit this mod filled) empty it and refill to 2.6 m
--   bunkerFill gap 0.3    heap stays 0.3 m off each wall (default 0.4), then refill
--   bunkerFill edge 0.6   heap top rounds down 0.6 m towards each wall (default 1.0)
--   bunkerFill block      make the nearest pit's walls block heaps, no filling
--   bunkerFill forget     stop keeping the nearest pit's walls blocking heaps
--   bunkerFill clear      empty the nearest pit (and chaff spilled around it)
--   bunkerFill list       list every pit with distance, state and fill level
--
-- How the fill stays inside the pit:
--   * sideways rays from the middle of the pit find the inner face of each wall
--     (no hit = open end) and where the side walls stop at an open end;
--   * the game already marks the clamp walls in its tip-collision layer as
--     value 2 (heaps stand against it), about 1 m wide. But its heap cells are
--     0.5 m, at 45 degrees to this pit, so cells on the thin wall line show
--     through it as jagged tarp. So the wall marking is widened to WALL_GAP m
--     inside each face (and 1.2 m past it), with the same value 2; value 1
--     would make the heap slope away from the walls. The pit is remembered
--     (modSettings/FS25_FarmDevHelper.xml) and its strips are re-marked
--     whenever the game regenerates that layer (at load, around the husbandry
--     next door);
--   * chaff is tipped in rows with a tight radius, each capped at a target
--     height: flat under the walls, with a smooth rolled face down to the floor
--     where the side walls end;
--   * chaff that still ends up outside the walls is removed before covering.
--
-- A walled manure heap (the game's manure pit) is filled the same way, with
-- manure, from ManureFillCore.lua: C.heapEntry, C.fillHeap, C.clearHeap.

BunkerFillCore = {}
local C = BunkerFillCore

C.MAX_PICK_DISTANCE = 80  -- m from the camera to the pit centre
C.GRID = 0.25             -- m between tipping rows, and segment length
C.INNER_RADIUS = 0.2      -- full height this far around a tipping line
C.OUTER_RADIUS = 0.3      -- nothing tipped further than this from a line
C.WALL_MARGIN = 0.15      -- heap top this far under a measured wall top
C.MAX_WALL_READING = 3.0  -- a taller reading is a guard/rail collision box, not concrete
C.DEFAULT_HEIGHT = 2.3    -- m, used when the concrete top can't be measured
C.MIN_HEIGHT = 0.5
C.MAX_HEIGHT = 3.5
C.SLOPE_FACTOR = 0.7      -- face ramp at 70 % of the heap's steepest angle
C.TOE_ROUND = 0.75        -- m of rounding where the face meets the floor
C.SHOULDER_ROUND = 1.5    -- m of rounding where the face meets the top
C.AMOUNT = 5000           -- litres offered per segment per pass
C.MAX_PASSES = 80
C.CALLS_PER_FRAME = 300
C.SETTLE_TIME = 2000      -- ms before checking for spill and covering
C.BAND = 4                -- m outside the pit checked for spilled chaff
C.NEAR_BAND = 1.0         -- m past a manure heap's wall face swept when emptying it
C.HEAP_SETTLE = 1000      -- ms before an emptied manure heap counts again
-- Wall strips marked in the map's tip-collision layer as wall (value 2, what
-- the game writes for the clamp walls; heaps stand against it. Value 1 makes
-- heaps slope away from it at their slide angle, which gave a narrow ridge).
-- They reach WALL_GAP m inside the wall face, so no heap cell straddles the
-- thin wall (those show through it as jagged tarp), and STRIP_OUTSIDE m past it.
C.WALL_GAP = 0.4          -- default, changed in game with 'bunkerFill gap <m>'
C.MAX_WALL_GAP = 1.5
-- Along the walls the heap top rounds down by EDGE_DROP m (changed in game
-- with 'bunkerFill edge <m>'), so the stepped edge it stands on against the
-- wall marks is lower: the heap grid is 0.5 m squares at 45 degrees to this
-- pit, so any upright edge along a wall comes out stepped.
C.EDGE_DROP = 1.0
C.MAX_EDGE_DROP = 2.5
C.EDGE_SLOPE_FACTOR = 0.9 -- rounded edge at 90 % of the heap's steepest angle
C.EDGE_SHOULDER = 0.6     -- m of rounding where the edge meets the top
C.STRIP_OUTSIDE = 1.2
C.WALL_BIT = 1            -- channel of the wall bit (value 2)
C.OLD_BIT = 0             -- channel earlier versions wrongly wrote (value 1)
C.BLOCKED_ENOUGH = 0.98   -- share of a wall strip that must block heaps
C.WATCH_INTERVAL = 2000   -- ms between checks that remembered pits still block
C.SETTINGS_FILE = "FS25_FarmDevHelper.xml" -- in modSettings: pits to keep blocking
C.OLD_SETTINGS_FILE = "FS25_FillBunkerSilo.xml" -- read when the new file is not there yet
C.SHOW_TIME = 30000       -- ms the "show" lines stay up

local RAY_MASK = CollisionFlag.STATIC_OBJECT + CollisionFlag.BUILDING
local EDGES = {"front", "back", "left", "right"}

local STATE_NAMES = {
    [BunkerSilo.STATE_FILL] = "filling",
    [BunkerSilo.STATE_CLOSED] = "covered, fermenting",
    [BunkerSilo.STATE_FERMENTED] = "covered, fermented",
    [BunkerSilo.STATE_DRAIN] = "opened for feeding"
}

local function log(fmt, ...)
    print("[FarmDevHelper] bunker: " .. string.format(fmt, ...))
end

local function median(values)
    local t = {}
    for i, v in ipairs(values) do
        t[i] = v
    end
    table.sort(t)
    return t[math.ceil(#t / 2)]
end

---------------------------------------------------------------------------
-- finding pits
---------------------------------------------------------------------------

function C.getSilos()
    local list = {}
    local mission = g_currentMission
    if mission == nil or mission.placeableSystem == nil then
        return list
    end

    for _, placeable in ipairs(mission.placeableSystem.placeables) do
        local spec = placeable.spec_bunkerSilo
        if spec ~= nil and spec.bunkerSilo ~= nil then
            table.insert(list, {silo = spec.bunkerSilo, placeable = placeable, index = 1})
        end
        local multi = placeable.spec_multiBunkerSilo
        if multi ~= nil and multi.bunkerSilos ~= nil then
            for i, silo in ipairs(multi.bunkerSilos) do
                table.insert(list, {silo = silo, placeable = placeable, index = i})
            end
        end
    end

    local cx, _, cz = getWorldTranslation(getCamera())
    for _, entry in ipairs(list) do
        local a = entry.silo.bunkerSiloArea
        local mx = a.sx + 0.5 * (a.dwx + a.dhx)
        local mz = a.sz + 0.5 * (a.dwz + a.dhz)
        entry.distance = MathUtil.vector2Length(mx - cx, mz - cz)
        entry.name = entry.placeable:getName() or "?"
    end
    table.sort(list, function(e1, e2) return e1.distance < e2.distance end)

    return list
end

function C.describe(entry)
    local silo = entry.silo
    local a = silo.bunkerSiloArea
    local state = STATE_NAMES[silo.state] or tostring(silo.state)
    if silo.state == BunkerSilo.STATE_FILL and (silo.fillLevel or 0) > 0 then
        state = string.format("%s, %d%% rolled", state, silo.compactedPercent or 0)
    end
    return string.format("%s (farm %d) %.0f m away: %.1f x %.1f m, %s, %d l",
        entry.name, entry.placeable:getOwnerFarmId() or 0, entry.distance,
        MathUtil.vector2Length(a.dwx, a.dwz), MathUtil.vector2Length(a.dhx, a.dhz),
        state, silo.fillLevel or 0)
end

---------------------------------------------------------------------------
-- pit geometry: positions are (w, l) metres across / along the silo area,
-- from its start node; "front" is l = 0, "back" l = length, "left" w = 0
---------------------------------------------------------------------------

-- the parallelogram a pit entry covers: a bunker silo's area, or the tip
-- area of a manure heap (C.heapEntry)
local function areaOf(entry)
    return entry.area or entry.silo.bunkerSiloArea
end

local function getGeometry(a)
    local g = {
        sx = a.sx, sy = a.sy, sz = a.sz,
        dwx = a.dwx, dwy = a.dwy, dwz = a.dwz,
        dhx = a.dhx, dhy = a.dhy, dhz = a.dhz,
        width = MathUtil.vector2Length(a.dwx, a.dwz),
        length = MathUtil.vector2Length(a.dhx, a.dhz)
    }
    g.wnx, g.wnz = a.dwx / g.width, a.dwz / g.width
    g.hnx, g.hnz = a.dhx / g.length, a.dhz / g.length
    return g
end

local function xzAt(g, w, l)
    local u, v = w / g.width, l / g.length
    return g.sx + u * g.dwx + v * g.dhx, g.sz + u * g.dwz + v * g.dhz
end

local function floorAt(g, w, l)
    local u, v = w / g.width, l / g.length
    local x, z = xzAt(g, w, l)
    local nodeY = g.sy + u * g.dwy + v * g.dhy
    return math.max(nodeY, getTerrainHeightAtWorldPos(g_terrainNode, x, 0, z))
end

-- parallelogram (sx, sz, wx, wz, hx, hz) for the (w, l) box [w0, w1] x [l0, l1]
local function boxCoords(g, w0, w1, l0, l1)
    local sx, sz = xzAt(g, w0, l0)
    local wx, wz = xzAt(g, w1, l0)
    local hx, hz = xzAt(g, w0, l1)
    return {sx, sz, wx, wz, hx, hz, w0 = w0, w1 = w1, l0 = l0, l1 = l1}
end

-- an edge seen from the pit centre: which axis it closes, the direction out
-- of the pit, the distance from the centre to the area edge, the edge span
local function edgeInfo(g, edge)
    if edge == "left" or edge == "right" then
        local sign = edge == "left" and -1 or 1
        return {axis = "w", sign = sign, half = g.width / 2, span = g.length, dx = sign * g.wnx, dz = sign * g.wnz}
    end
    local sign = edge == "front" and -1 or 1
    return {axis = "l", sign = sign, half = g.length / 2, span = g.width, dx = sign * g.hnx, dz = sign * g.hnz}
end

-- (w, l) of the point "along" metres along the edge, "out" metres from the
-- pit centre towards the edge
local function wlOf(g, e, along, out)
    if e.axis == "w" then
        return g.width / 2 + e.sign * out, along
    end
    return along, g.length / 2 + e.sign * out
end

---------------------------------------------------------------------------
-- raycasts
---------------------------------------------------------------------------

function C:rayCallback(hitObjectId, x, y, z, distance)
    if hitObjectId ~= 0 and hitObjectId ~= g_terrainNode and C.hits ~= nil then
        table.insert(C.hits, {id = hitObjectId, y = y, distance = distance})
    end
    return true
end

local function rayAll(x, y, z, dx, dy, dz, distance)
    C.hits = {}
    raycastAll(x, y, z, dx, dy, dz, distance, "rayCallback", C, RAY_MASK)
    local hits = C.hits
    C.hits = nil
    return hits
end

-- nearest wall hit sideways from the pit's centre line at "along" (m along
-- the edge), 1 m above the floor; returns distance and hit object
local function sideRay(g, e, along)
    local w0, l0 = wlOf(g, e, along, 0)
    local x0, z0 = xzAt(g, w0, l0)
    local y0 = floorAt(g, w0, l0)
    local nearest, id = nil, nil
    for _, hit in ipairs(rayAll(x0, y0 + 1.0, z0, e.dx, 0, e.dz, e.half + 1.5)) do
        if nearest == nil or hit.distance < nearest then
            nearest, id = hit.distance, hit.id
        end
    end
    return nearest, id
end

-- Inner face distance (from the pit centre), concrete top and collision
-- flags of one edge's wall, or nil when that edge is open.
local function measureWall(g, edge)
    local e = edgeInfo(g, edge)
    local fractions = {0.15, 0.3, 0.45, 0.55, 0.7, 0.85}
    local faces, tops = {}, {}
    local group = 0
    local names = {}

    for _, t in ipairs(fractions) do
        local along = t * e.span
        local nearest, id = sideRay(g, e, along)

        if nearest ~= nil then
            table.insert(faces, nearest)
            group = bit32.bor(group, getCollisionFilterGroup(id))
            names[getName(id)] = true

            -- top of the wall: first ray just behind the face that hits
            -- anything solid; its lowest hit is the concrete, not the rails
            local wIn, lIn = wlOf(g, e, along, nearest - 0.2)
            local floorY = floorAt(g, wIn, lIn)
            local top = nil
            local off = 0.03
            while top == nil and off <= 0.6 do
                local w, l = wlOf(g, e, along, nearest + off)
                local x, z = xzAt(g, w, l)
                for _, hit in ipairs(rayAll(x, floorY + 4.5, z, 0, -1, 0, 4.1)) do
                    local h = hit.y - floorY
                    if h >= 0.5 and (top == nil or h < top) then
                        top = h
                    end
                end
                off = off + 0.05
            end
            if top ~= nil then
                table.insert(tops, top)
            end
        end
    end

    if #faces < 4 then
        return nil
    end

    local nameList = {}
    for name in pairs(names) do
        table.insert(nameList, name)
    end
    local wall = {
        face = median(faces),
        group = group,
        tipBlocking = bit32.btest(group, CollisionFlag.GROUND_TIP_BLOCKING),
        names = table.concat(nameList, "/")
    }
    if #tops >= 3 then
        wall.reading = median(tops)
        -- some walls (the Highlands clamp) have one collision box up to the
        -- top rail, so the concrete top can't be found by raycasts
        if wall.reading <= C.MAX_WALL_READING then
            wall.top = wall.reading
        end
    end
    return wall
end

-- Where the side walls stop towards an open front/back edge, in l. Scans
-- from the middle of the pit outwards in small steps; a side counts as
-- present when its ray hits within 0.5 m of the face found earlier.
local function findWallEnd(g, walls, openEdge)
    local dir = openEdge == "back" and 1 or -1
    local sides = {}
    for _, edge in ipairs({"left", "right"}) do
        if walls[edge] ~= nil then
            table.insert(sides, {e = edgeInfo(g, edge), face = walls[edge].face})
        end
    end
    if #sides == 0 then
        return nil
    end

    local lastHit = nil
    local misses = 0
    local l = g.length / 2
    while l >= -3 and l <= g.length + 3 do
        local allHit = true
        for _, side in ipairs(sides) do
            local d = sideRay(g, side.e, l)
            if d == nil or math.abs(d - side.face) > 0.5 then
                allHit = false
            end
        end
        if allHit then
            lastHit = l
            misses = 0
        elseif lastHit ~= nil then
            misses = misses + 1
            if misses >= 4 then
                break
            end
        end
        l = l + dir * 0.25
    end
    return lastHit
end

---------------------------------------------------------------------------
-- tip collision (where heaps are not allowed to flow)
---------------------------------------------------------------------------

local function blockedShare(box)
    local map = g_densityMapHeightManager.tipCollisionMap
    if map == nil then
        return nil
    end
    local modifier = DensityMapModifier.new(map, C.WALL_BIT, 1, g_terrainNode)
    local filter = DensityMapFilter.new(map, C.WALL_BIT, 1)
    modifier:setParallelogramWorldCoords(box[1], box[2], box[3], box[4], box[5], box[6], DensityCoordType.POINT_POINT_POINT)
    filter:setValueCompareParams(DensityValueCompareType.EQUAL, 1)
    local _, numPixels, totalPixels = modifier:executeGet(filter)
    if totalPixels == nil or totalPixels <= 0 then
        return 0
    end
    return numPixels / totalPixels
end

local function markBlocked(box)
    local map = g_densityMapHeightManager.tipCollisionMap
    if map == nil then
        return
    end
    local modifier = DensityMapModifier.new(map, C.WALL_BIT, 1, g_terrainNode)
    modifier:setParallelogramWorldCoords(box[1], box[2], box[3], box[4], box[5], box[6], DensityCoordType.POINT_POINT_POINT)
    modifier:executeSet(1)
end

-- clears one bit in a box; returns how many cells had it. Used for the
-- value-1 marks earlier versions put inside the pit (the game has none
-- there) and for wall marks left inside the heap area by a bigger gap
local function clearBit(box, channel)
    local map = g_densityMapHeightManager.tipCollisionMap
    if map == nil or box == nil then
        return 0
    end
    local modifier = DensityMapModifier.new(map, channel, 1, g_terrainNode)
    local filter = DensityMapFilter.new(map, channel, 1)
    modifier:setParallelogramWorldCoords(box[1], box[2], box[3], box[4], box[5], box[6], DensityCoordType.POINT_POINT_POINT)
    filter:setValueCompareParams(DensityValueCompareType.EQUAL, 1)
    local _, numPixels = modifier:executeGet(filter)
    if numPixels ~= nil and numPixels > 0 then
        modifier:executeSet(0)
        return numPixels
    end
    return 0
end

local function shareText(strips)
    local parts = {}
    for _, edge in ipairs(EDGES) do
        if strips[edge] ~= nil then
            local share = blockedShare(strips[edge])
            table.insert(parts, string.format("%s %s", edge, share ~= nil and string.format("%.0f%%", share * 100) or "?"))
        end
    end
    return table.concat(parts, ", ")
end

local function allBlocked(strips)
    for _, box in pairs(strips) do
        local share = blockedShare(box)
        if share ~= nil and share < C.BLOCKED_ENOUGH then
            return false
        end
    end
    return true
end

function C.getCellSize()
    local map = g_densityMapHeightManager.tipCollisionMap
    if map ~= nil and g_currentMission.terrainSize ~= nil then
        local size = getBitVectorMapSize(map)
        if size ~= nil and size > 0 then
            return g_currentMission.terrainSize / size
        end
    end
    return 0.5
end

-- Makes the walls stop heaps by marking the wall strips in the tip-collision
-- layer (the Highlands clamp's own wall collision lacks the flag for it).
-- Returns true when something had to be marked.
function C.ensureWallsBlock(plan, quiet)
    if g_densityMapHeightManager.tipCollisionMap == nil then
        log("no tip collision map on this map; walls can't be marked")
        return false
    end
    local old = clearBit(plan.interior, C.OLD_BIT) + clearBit(plan.heapArea, C.WALL_BIT)
    if old > 0 and not quiet then
        log("removed %d old marks inside %s", old, plan.entry.name)
    end
    if allBlocked(plan.strips) then
        return old > 0
    end
    local before = quiet and "" or shareText(plan.strips)
    for _, box in pairs(plan.strips) do
        markBlocked(box)
    end
    if not quiet then
        log("walls blocking heaps: before %s; after marking %s", before, shareText(plan.strips))
    end
    return true
end

---------------------------------------------------------------------------
-- remembered pits: their wall strips are re-marked while the mod is active,
-- because the game regenerates the tip-collision layer now and then (for
-- example around a husbandry next door)
---------------------------------------------------------------------------

local function settingsPath()
    return getUserProfileAppPath() .. "modSettings/" .. C.SETTINGS_FILE
end

local function savegameIndex()
    local info = g_currentMission ~= nil and g_currentMission.missionInfo or nil
    return info ~= nil and info.savegameIndex or 0
end

local function pitKey(entry)
    local id = entry.placeable.getUniqueId ~= nil and entry.placeable:getUniqueId() or tostring(entry.placeable.rootNode)
    return id .. "#" .. tostring(entry.index or 1)
end

-- settings file: remembered pits plus the in-game settings
local SETTINGS = {
    wallGap = {default = C.WALL_GAP, min = 0, max = C.MAX_WALL_GAP},
    edgeDrop = {default = C.EDGE_DROP, min = 0, max = C.MAX_EDGE_DROP}
}

local function loadSettingsFile()
    local list = {}
    local values = {}
    local path = settingsPath()
    if not fileExists(path) then
        -- pits remembered by the old Fill Bunker Silo helper
        local old = getUserProfileAppPath() .. "modSettings/" .. C.OLD_SETTINGS_FILE
        if fileExists(old) then
            path = old
        end
    end
    local xmlFile = XMLFile.loadIfExists("fillBunkerSilo", path)
    if xmlFile ~= nil then
        for name in pairs(SETTINGS) do
            values[name] = xmlFile:getFloat("fillBunkerSilo#" .. name)
        end
        local i = 0
        while true do
            local key = string.format("fillBunkerSilo.pit(%d)", i)
            if not xmlFile:hasProperty(key) then
                break
            end
            table.insert(list, {savegame = xmlFile:getInt(key .. "#savegame", 0), pit = xmlFile:getString(key .. "#pit", "")})
            i = i + 1
        end
        xmlFile:delete()
    end
    return list, values
end

function C.loadRemembered()
    local list = loadSettingsFile()
    return list
end

local function saveSettingsFile(list, values)
    createFolder(getUserProfileAppPath() .. "modSettings/")
    local xmlFile = XMLFile.create("fillBunkerSilo", settingsPath(), "fillBunkerSilo")
    if xmlFile == nil then
        return
    end
    for name in pairs(SETTINGS) do
        if values[name] ~= nil then
            xmlFile:setFloat("fillBunkerSilo#" .. name, values[name])
        end
    end
    for i, item in ipairs(list) do
        local key = string.format("fillBunkerSilo.pit(%d)", i - 1)
        xmlFile:setInt(key .. "#savegame", item.savegame)
        xmlFile:setString(key .. "#pit", item.pit)
    end
    xmlFile:save()
    xmlFile:delete()
end

local function saveRemembered(list)
    local _, values = loadSettingsFile()
    saveSettingsFile(list, values)
end

function C.getSetting(name)
    C.settings = C.settings or {}
    if C.settings[name] == nil then
        local _, values = loadSettingsFile()
        local def = SETTINGS[name]
        C.settings[name] = values[name] ~= nil and math.clamp(values[name], def.min, def.max) or def.default
    end
    return C.settings[name]
end

function C.setSetting(name, value)
    local def = SETTINGS[name]
    C.settings = C.settings or {}
    C.settings[name] = math.clamp(value, def.min, def.max)
    local list, values = loadSettingsFile()
    values[name] = C.settings[name]
    saveSettingsFile(list, values)
    -- remembered pits get their strips re-planned
    C.watched = nil
    return C.settings[name]
end

function C.getWallGap()
    return C.getSetting("wallGap")
end

function C.isRemembered(entry)
    local index, key = savegameIndex(), pitKey(entry)
    for _, item in ipairs(C.loadRemembered()) do
        if item.savegame == index and item.pit == key then
            return true
        end
    end
    return false
end

function C.remember(entry, plan)
    if not C.isRemembered(entry) then
        local list = C.loadRemembered()
        table.insert(list, {savegame = savegameIndex(), pit = pitKey(entry)})
        saveRemembered(list)
    end
    if C.pending ~= nil then
        C.pending[pitKey(entry)] = nil
    end
    if C.watched ~= nil then
        for _, watched in ipairs(C.watched) do
            if watched.key == pitKey(entry) then
                watched.plan = plan
                return
            end
        end
        table.insert(C.watched, {key = pitKey(entry), plan = plan, name = entry.name, marks = 0})
    end
end

function C.forget(entry)
    local index, key = savegameIndex(), pitKey(entry)
    local list = {}
    for _, item in ipairs(C.loadRemembered()) do
        if not (item.savegame == index and item.pit == key) then
            table.insert(list, item)
        end
    end
    saveRemembered(list)
    if C.pending ~= nil then
        C.pending[key] = nil
    end
    if C.watched ~= nil then
        for i = #C.watched, 1, -1 do
            if C.watched[i].key == key then
                table.remove(C.watched, i)
            end
        end
    end
end

-- called by FarmDevHelper:update every WATCH_INTERVAL
function C.watch()
    if g_currentMission == nil or not g_currentMission:getIsServer() or g_densityMapHeightManager.tipCollisionMap == nil then
        return
    end
    if C.watched == nil then
        C.watched = {}
        C.pending = {}
        C.pendingTries = 0
        local index = savegameIndex()
        for _, item in ipairs(C.loadRemembered()) do
            if item.savegame == index then
                C.pending[item.pit] = true
            end
        end
    end
    -- remembered pits still to be measured (retried a few times, in case
    -- the pit's collision wasn't ready yet)
    if next(C.pending) ~= nil and C.pendingTries < 5 then
        C.pendingTries = C.pendingTries + 1
        local entries = C.getSilos()
        for _, entry in ipairs(C.getHeaps()) do
            table.insert(entries, entry)
        end
        for _, entry in ipairs(entries) do
            local key = pitKey(entry)
            if C.pending[key] then
                local plan = C.makePlan(entry, nil, true)
                if plan ~= nil then
                    C.pending[key] = nil
                    table.insert(C.watched, {key = key, plan = plan, name = entry.name, marks = 0})
                    log("keeping the walls of %s blocking heaps", entry.name)
                end
            end
        end
    end
    for i = #C.watched, 1, -1 do
        local watched = C.watched[i]
        local placeable = watched.plan.entry ~= nil and watched.plan.entry.placeable or nil
        if placeable ~= nil and (placeable.isDeleted or placeable.isDeleting or placeable.markedForDeletion) then
            -- sold or demolished: stop marking its walls. It stays in the
            -- settings file, in case the game is quit without saving.
            table.remove(C.watched, i)
            log("%s is gone: no longer keeping its walls blocking heaps", watched.name)
        elseif C.ensureWallsBlock(watched.plan, true) then
            watched.marks = watched.marks + 1
            if watched.marks <= 5 then
                log("re-marked the walls of %s (the game had reset them)", watched.name)
            end
        end
    end
end

---------------------------------------------------------------------------
-- plan: walls, target heights and the tipping segments
---------------------------------------------------------------------------

local function getSlopeTan(fillTypes, quiet)
    local angle = nil
    local parts = {}
    for _, fillType in ipairs(fillTypes) do
        local heightType = g_densityMapHeightManager:getDensityMapHeightTypeByFillTypeIndex(fillType)
        if heightType ~= nil and heightType.maxSurfaceAngle ~= nil then
            angle = angle == nil and heightType.maxSurfaceAngle or math.min(angle, heightType.maxSurfaceAngle)
            table.insert(parts, string.format("%s %.0f", g_fillTypeManager:getFillTypeNameByIndex(fillType) or "?", math.deg(heightType.maxSurfaceAngle)))
        end
    end
    angle = angle or math.rad(26)
    if not quiet then
        log("heap angles (deg): %s; face ramp %.0f deg, wall edges %.0f deg", table.concat(parts, ", "),
            math.deg(math.atan(math.tan(angle) * C.SLOPE_FACTOR)), math.deg(math.atan(math.tan(angle) * C.EDGE_SLOPE_FACTOR)))
    end
    return math.tan(angle) * C.SLOPE_FACTOR, math.tan(angle) * C.EDGE_SLOPE_FACTOR
end

-- height of a rolled face at distance d from its toe: a ramp of slope k,
-- rounded where it meets the floor and where it meets the top
local function faceProfile(d, height, k)
    if d <= 0 then
        return 0
    end
    local c = C.TOE_ROUND
    local b = math.min(C.SHOULDER_ROUND, math.max(0.05, height / k - c))
    local d0 = height / k + c -- where the straight ramp would reach the top
    if d <= 2 * c then
        return math.min(height, k * d * d / (4 * c))
    elseif d >= d0 + b then
        return height
    elseif d >= d0 - b then
        return height - k * (d0 + b - d) ^ 2 / (4 * b)
    end
    return k * (d - c)
end

-- height along a wall at distance d from the heap's edge: starts drop m
-- under the top, rises with slope k and rounds over into the top
local function edgeProfile(d, height, drop, k)
    if drop <= 0 then
        return height
    end
    drop = math.min(drop, height)
    local rise = k * math.max(d, 0)
    local d0 = drop / k -- where the straight ramp would reach the top
    local b = math.min(C.EDGE_SHOULDER, d0)
    if d >= d0 + b then
        return height
    elseif d >= d0 - b then
        return height - k * (d0 + b - d) ^ 2 / (4 * b)
    end
    return height - drop + rise
end

function C.makePlan(entry, forcedHeight, quiet)
    local log = quiet and function() end or log
    local silo = entry.silo
    local g = getGeometry(areaOf(entry))
    local plan = {entry = entry, g = g, walls = {}}

    -- heap cells next to a wall are kept free (see WALL_GAP)
    plan.cell = C.getCellSize()
    plan.inside = C.getWallGap()
    plan.outside = math.max(C.STRIP_OUTSIDE, 2.5 * plan.cell)
    plan.gap = plan.inside + 0.1

    local wallParts = {}
    local numWalls = 0
    for _, edge in ipairs(EDGES) do
        local wall = measureWall(g, edge)
        plan.walls[edge] = wall
        if wall ~= nil then
            numWalls = numWalls + 1
            local text
            if wall.top ~= nil then
                text = string.format("%.2f m", wall.top)
            elseif wall.reading ~= nil then
                text = string.format("collision %.2f m", wall.reading)
            else
                text = "? m"
            end
            table.insert(wallParts, string.format("%s %s", edge, text))
            log("%s wall: face %.2f m from the middle, %s, shapes %s, flags %s", edge, wall.face, text, wall.names,
                CollisionFlag.getFlagsStringFromMask(wall.group) or tostring(wall.group))
        else
            table.insert(wallParts, edge .. " open")
        end
    end
    plan.wallText = table.concat(wallParts, ", ")

    if numWalls == 0 then
        return nil, "found no walls around " .. entry.name .. ", nothing tipped. Send this line to Claude."
    end

    -- region to fill, in (w, l), from the wall faces (open edges: area edge)
    local walls = plan.walls
    local function faceAt(edge)
        local e = edgeInfo(g, edge)
        local w, l = wlOf(g, e, 0, walls[edge].face)
        return e.axis == "w" and w or l
    end
    plan.faces = {}
    for _, edge in ipairs(EDGES) do
        if walls[edge] ~= nil then
            plan.faces[edge] = faceAt(edge)
        end
    end
    plan.wMin = walls.left ~= nil and math.max(plan.faces.left + plan.gap, 0) or 0
    plan.wMax = walls.right ~= nil and math.min(plan.faces.right - plan.gap, g.width) or g.width
    plan.lMin = walls.front ~= nil and math.max(plan.faces.front + plan.gap, 0) or 0
    plan.lMax = walls.back ~= nil and math.min(plan.faces.back - plan.gap, g.length) or g.length

    -- an open end stops where the side walls stop
    plan.toeText = {}
    for _, edge in ipairs({"front", "back"}) do
        if walls[edge] == nil then
            local wallEnd = findWallEnd(g, walls, edge)
            if wallEnd ~= nil then
                if edge == "back" then
                    table.insert(plan.toeText, string.format("side walls end %.1f m %s the area edge", math.abs(g.length - wallEnd), wallEnd <= g.length and "inside" or "past"))
                    plan.lMax = math.min(plan.lMax, wallEnd)
                else
                    table.insert(plan.toeText, string.format("side walls end %.1f m %s the area edge", math.abs(wallEnd), wallEnd >= 0 and "inside" or "past"))
                    plan.lMin = math.max(plan.lMin, wallEnd)
                end
            end
        end
    end

    if plan.wMax - plan.wMin < 1 or plan.lMax - plan.lMin < 1 then
        return nil, string.format("the space between the walls looks too small (%.1f x %.1f m), nothing tipped",
            plan.wMax - plan.wMin, plan.lMax - plan.lMin)
    end

    -- target height: just under the lower side wall
    local height = forcedHeight
    if height == nil then
        local tops = {}
        for _, edge in ipairs({"left", "right", "front", "back"}) do
            if walls[edge] ~= nil and walls[edge].top ~= nil and (#tops == 0 or edge == "left" or edge == "right") then
                table.insert(tops, walls[edge].top)
            end
        end
        if #tops == 0 then
            height = C.DEFAULT_HEIGHT
            log("concrete top not measurable, using %.2f m (pick another with 'bunkerFill <height>')", height)
        else
            height = math.min(unpack(tops)) - C.WALL_MARGIN
        end
    end
    plan.height = math.clamp(height, C.MIN_HEIGHT, C.MAX_HEIGHT)
    local fillTypes = entry.fillType ~= nil and {entry.fillType}
        or {silo.inputFillType, silo.fermentingFillType, silo.outputFillType}
    plan.k, plan.kEdge = getSlopeTan(fillTypes, quiet)
    -- litres in a cubic metre of heap (a fluffy windrow holds fewer)
    local heightType = g_densityMapHeightManager:getDensityMapHeightTypeByFillTypeIndex(fillTypes[1])
    local scale = heightType ~= nil and heightType.fillToGroundScale or 1
    plan.litresPerCubic = 1000 / ((scale ~= nil and scale > 0) and scale or 1)
    plan.edgeDrop = C.getSetting("edgeDrop")

    -- height limit at a point: flat at the target, rolled face at open
    -- edges, staying under a lower measured wall
    local k = plan.k
    function plan.heightAt(w, l)
        local h = plan.height
        local distances = {left = w - plan.wMin, right = plan.wMax - w, front = l - plan.lMin, back = plan.lMax - l}
        for _, edge in ipairs(EDGES) do
            local wall = walls[edge]
            if wall == nil then
                h = math.min(h, faceProfile(distances[edge], plan.height, k))
            else
                h = math.min(h, edgeProfile(distances[edge], plan.height, plan.edgeDrop, plan.kEdge))
                if forcedHeight == nil and wall.top ~= nil then
                    h = math.min(h, wall.top - C.WALL_MARGIN + math.max(distances[edge], 0) * k)
                end
            end
        end
        return h
    end

    -- rows across the pit, split into short segments, equal heights merged;
    -- plan.volume: about how many litres that is (rows are GRID apart)
    plan.segments = {}
    plan.volume = 0
    local wA, wB = plan.wMin + C.INNER_RADIUS, plan.wMax - C.INNER_RADIUS
    local numPieces = math.max(1, math.ceil((wB - wA) / C.GRID))
    local pieceLength = (wB - wA) / numPieces
    local l = plan.lMin + C.INNER_RADIUS
    while l <= plan.lMax - C.INNER_RADIUS + 0.001 do
        local runStart, runHeight = nil, nil
        local function closeRun(wEnd)
            if runStart ~= nil and runHeight >= 0.03 then
                local x1, z1 = xzAt(g, runStart, l)
                local x2, z2 = xzAt(g, wEnd, l)
                table.insert(plan.segments, {
                    x1, floorAt(g, runStart, l) + runHeight, z1,
                    x2, floorAt(g, wEnd, l) + runHeight, z2,
                    h = runHeight
                })
                plan.volume = plan.volume + runHeight * (wEnd - runStart) * C.GRID * plan.litresPerCubic
            end
        end
        for i = 0, numPieces - 1 do
            local w1 = wA + i * pieceLength
            local h = plan.heightAt(w1 + 0.5 * pieceLength, l)
            if runStart ~= nil and math.abs(h - runHeight) < 0.02 then
                runHeight = math.min(runHeight, h)
            else
                closeRun(w1)
                runStart, runHeight = w1, h
            end
        end
        closeRun(wB)
        l = l + C.GRID
    end

    -- wall strips that must block heaps, from plan.inside inside each wall
    -- face to plan.outside past it (open edges: just past the heap)
    local fL = walls.left ~= nil and plan.faces.left or plan.wMin
    local fR = walls.right ~= nil and plan.faces.right or plan.wMax
    local fF = walls.front ~= nil and plan.faces.front or plan.lMin
    local fB = walls.back ~= nil and plan.faces.back or plan.lMax
    local sIn, sOut = plan.inside, plan.outside
    local lStripMin = walls.front ~= nil and fF - sOut or plan.lMin - 0.25
    local lStripMax = walls.back ~= nil and fB + sOut or plan.lMax + 0.25
    plan.strips = {}
    if walls.left ~= nil then
        plan.strips.left = boxCoords(g, fL - sOut, fL + sIn, lStripMin, lStripMax)
    end
    if walls.right ~= nil then
        plan.strips.right = boxCoords(g, fR - sIn, fR + sOut, lStripMin, lStripMax)
    end
    if walls.front ~= nil then
        plan.strips.front = boxCoords(g, fL - sOut, fR + sOut, fF - sOut, fF + sIn)
    end
    if walls.back ~= nil then
        plan.strips.back = boxCoords(g, fL - sOut, fR + sOut, fB - sIn, fB + sOut)
    end

    -- spill bands start 0.25 m inside a wall face (in the strip the heap is
    -- kept out of, so anything there straddles the wall) or 0.3 m past a toe
    -- inside the faces (for old value-1 marks) and the heap area inside the
    -- strips (for wall marks left there by a bigger gap)
    local lA = walls.front ~= nil and fF or plan.lMin - 0.25
    local lB = walls.back ~= nil and fB or plan.lMax + 0.25
    plan.interior = boxCoords(g, fL, fR, lA, lB)
    plan.heapArea = boxCoords(g, walls.left ~= nil and fL + sIn + 0.05 or fL, walls.right ~= nil and fR - sIn - 0.05 or fR,
        walls.front ~= nil and fF + sIn + 0.05 or lA, walls.back ~= nil and fB - sIn - 0.05 or lB)

    plan.bands = {}
    local inWall = -math.min(0.25, 0.5 * plan.inside)
    local gapL = walls.left ~= nil and inWall or 0.3
    local gapR = walls.right ~= nil and inWall or 0.3
    local gapF = walls.front ~= nil and inWall or 0.3
    local gapB = walls.back ~= nil and inWall or 0.3
    plan.bands.left = boxCoords(g, fL - gapL - C.BAND, fL - gapL, fF - gapF - C.BAND, fB + gapB + C.BAND)
    plan.bands.right = boxCoords(g, fR + gapR, fR + gapR + C.BAND, fF - gapF - C.BAND, fB + gapB + C.BAND)
    plan.bands.front = boxCoords(g, fL - gapL, fR + gapR, fF - gapF - C.BAND, fF - gapF)
    plan.bands.back = boxCoords(g, fL - gapL, fR + gapR, fB + gapB, fB + gapB + C.BAND)
    -- behind a wall there may be another pit (a multi-bunker, clamps side by side)
    plan.bandHasWall = {left = walls.left ~= nil, right = walls.right ~= nil, front = walls.front ~= nil, back = walls.back ~= nil}
    -- just past each wall: what straddles it (emptying a manure heap the game
    -- overfilled), not as far as the heap of a pit built against it
    local near = C.NEAR_BAND
    plan.nearBands = {
        left = boxCoords(g, fL - near, fL - gapL, fF - near, fB + near),
        right = boxCoords(g, fR + gapR, fR + near, fF - near, fB + near),
        front = boxCoords(g, fL - near, fR + near, fF - near, fF - gapF),
        back = boxCoords(g, fL - near, fR + near, fB + gapB, fB + near)
    }

    log("plan for %s: %.2f m high, %.1f x %.1f m of heap, %d segments, heap cells %.2f m, wall gap %.2f m, edge rounding %.2f m, strips %.2f m past the walls%s",
        entry.name, plan.height, plan.wMax - plan.wMin, plan.lMax - plan.lMin, #plan.segments, plan.cell, sIn, plan.edgeDrop, sOut,
        #plan.toeText > 0 and (", " .. table.concat(plan.toeText, ", ")) or "")
    return plan
end

-- Takes one fill type off the ground in a box (sx, sz, wx, wz, hx, hz).
-- The game's DensityMapHeightUtil.removeFromGroundByArea clears the cells'
-- fill type first and then their height, filtered on that same type, so the
-- heights stay: the heap is still drawn, with no fill type, not solid, and
-- counted as empty. This clears the height first. Heights left with no fill
-- type at all (by that function) are cleared in the box too.
-- Returns the cells cleared that had no fill type.
function C.removeFromGround(fillType, box)
    local heightType = g_densityMapHeightManager:getDensityMapHeightTypeByFillTypeIndex(fillType)
    local id = DensityMapHeightUtil.terrainDetailHeightId
    if heightType == nil or id == nil then
        return 0
    end
    local heightModifier = DensityMapModifier.new(id, DensityMapHeightUtil.heightFirstChannel, DensityMapHeightUtil.heightNumChannels)
    local typeModifier = DensityMapModifier.new(id, DensityMapHeightUtil.typeFirstChannel, DensityMapHeightUtil.typeNumChannels)
    local ofType = DensityMapFilter.new(typeModifier)
    ofType:setValueCompareParams(DensityValueCompareType.EQUAL, heightType.index)
    local noType = DensityMapFilter.new(typeModifier)
    noType:setValueCompareParams(DensityValueCompareType.EQUAL, 0)
    local hasHeight = DensityMapFilter.new(heightModifier)
    hasHeight:setValueCompareParams(DensityValueCompareType.GREATER, 0)
    heightModifier:setParallelogramWorldCoords(box[1], box[2], box[3], box[4], box[5], box[6], DensityCoordType.POINT_POINT_POINT)
    typeModifier:setParallelogramWorldCoords(box[1], box[2], box[3], box[4], box[5], box[6], DensityCoordType.POINT_POINT_POINT)
    -- height first, while the type still marks the cells
    heightModifier:executeSet(0, ofType)
    typeModifier:executeSet(0, ofType)
    local _, stale = heightModifier:executeGet(hasHeight, noType)
    if stale ~= nil and stale > 0 then
        heightModifier:executeSet(0, noType)
        return stale
    end
    return 0
end

local function chaffInBox(fillType, box)
    return DensityMapHeightUtil.getFillLevelAtArea(fillType, box[1], box[2], box[3], box[4], box[5], box[6])
end

---------------------------------------------------------------------------
-- filling job (runs over a few frames)
---------------------------------------------------------------------------

local Job = {}
local Job_mt = Class(Job)

-- delay: ms to wait first (after emptying the pit, so the heap is gone
-- before tipping starts)
function Job.new(plan, delay)
    local self = setmetatable({}, Job_mt)
    self.plan = plan
    self.silo = plan.entry.silo
    self.fillType = plan.entry.fillType or self.silo.inputFillType
    self.index = 1
    self.pass = 0
    self.passPlaced = 0
    self.total = 0
    self.phase = "wait"
    self.timer = delay or 0
    return self
end

function Job:update(dt)
    if self.phase == "wait" then
        self.timer = self.timer - dt
        if self.timer > 0 then
            return
        end
        -- chaff that was already lying around the pit is left alone
        self.baseline = {}
        for edge, band in pairs(self.plan.bands) do
            self.baseline[edge] = chaffInBox(self.fillType, band)
        end
        self.phase = "tip"
    end

    if self.phase == "tip" then
        local segments = self.plan.segments
        local calls = 0
        while calls < C.CALLS_PER_FRAME and self.index <= #segments do
            local s = segments[self.index]
            local dropped = DensityMapHeightUtil.tipToGroundAroundLine(nil, C.AMOUNT, self.fillType,
                s[1], s[2], s[3], s[4], s[5], s[6], C.INNER_RADIUS, C.OUTER_RADIUS, nil, true, nil)
            self.passPlaced = self.passPlaced + (dropped or 0)
            self.index = self.index + 1
            calls = calls + 1
        end

        if self.index > #segments then
            self.total = self.total + self.passPlaced
            self.pass = self.pass + 1
            if self.passPlaced < 1 or self.pass >= C.MAX_PASSES then
                log("tipped %.0f l in %d passes", self.total, self.pass)
                self.phase = "settle"
                self.timer = C.SETTLE_TIME
            else
                self.index = 1
                self.passPlaced = 0
            end
        end
    elseif self.phase == "settle" then
        self.timer = self.timer - dt
        if self.timer <= 0 then
            self:finish()
        end
    end
end

function Job:finish()
    g_currentMission:removeUpdateable(self)
    FarmDevHelper.bunkerJob = nil

    local plan = self.plan
    local silo = self.silo
    local name = plan.entry.name

    -- anything that got past the walls is taken away again
    local spilled = 0
    for edge, band in pairs(plan.bands) do
        local level = chaffInBox(self.fillType, band)
        if level > 0.5 then
            if self.baseline[edge] < 1 then
                C.removeFromGround(self.fillType, band)
                spilled = spilled + level
                log("removed %.0f l spilled past the %s edge", level, edge)
            else
                log("chaff outside the %s edge (%.0f l) was there before, left alone", edge, level)
            end
        end
    end

    if plan.entry.heap ~= nil then
        local heap = plan.entry.heap
        heap.manureToDrop, heap.manureToPick = 0, 0
        heap:updateTotalFillLevel(true)
        local level = heap:getFillLevel(heap.fillTypeIndex) or 0
        log("filled %s: %.0f l of manure, %.2f m high (%.0f l spill removed). Save the game to keep it.",
            name, level, plan.height, spilled)
        FarmDevHelper.notify(string.format("%s: %s l of manure, %.2f m high, inside the walls", name,
            C.litres(level), plan.height))
        return
    end

    silo:updateFillLevel()
    if silo.fillLevel <= 0 then
        log("nothing landed inside %s; it is unchanged", name)
        return
    end

    if plan.open then
        -- left as the game leaves a pit being filled: chaff, rolled this much
        -- of the way (the game lets you cover it once it is 100 % rolled)
        silo:updateCompacting(silo.fillLevel * (plan.rolled or 0))
        log("filled %s: %.0f l of chaff, %.2f m high, left open, %d%% rolled (%.0f l spill removed). Save the game to keep it.",
            name, silo.fillLevel, plan.height, silo.compactedPercent or 0, spilled)
        FarmDevHelper.notify(string.format("%s filled, left open and %d%% rolled: roll it and cover it", name,
            silo.compactedPercent or 0))
        return
    end

    -- the game's own steps: cover (chaff -> tarp), then fermented, fully rolled
    silo:setState(BunkerSilo.STATE_CLOSED, false)
    silo.fermentingPercent = 1
    silo:setState(BunkerSilo.STATE_FERMENTED, true)
    silo:updateFillLevel()
    silo:updateCompacting(silo.fillLevel)

    log("filled %s: %.0f l of silage, %.2f m high, covered and fermented (%.0f l spill removed). Save the game to keep it.",
        name, silo.fillLevel, plan.height, spilled)
end

---------------------------------------------------------------------------
-- "show": draws the plan in the world for a while
---------------------------------------------------------------------------

local ShowJob = {}
local ShowJob_mt = Class(ShowJob)

function ShowJob.new(plan)
    local self = setmetatable({}, ShowJob_mt)
    self.plan = plan
    self.timer = C.SHOW_TIME
    local g = plan.g

    -- lines: {x1, y1, z1, x2, y2, z2, r, g, b}
    self.lines = {}
    local function addLine(w1, l1, h1, w2, l2, h2, r, gg, b)
        local x1, z1 = xzAt(g, w1, l1)
        local x2, z2 = xzAt(g, w2, l2)
        table.insert(self.lines, {x1, floorAt(g, w1, l1) + h1, z1, x2, floorAt(g, w2, l2) + h2, z2, r, gg, b})
    end

    -- fill outline on the floor (green) and at the target height (yellow)
    local corners = {{plan.wMin, plan.lMin}, {plan.wMax, plan.lMin}, {plan.wMax, plan.lMax}, {plan.wMin, plan.lMax}}
    for i = 1, 4 do
        local p, q = corners[i], corners[i % 4 + 1]
        addLine(p[1], p[2], 0.05, q[1], q[2], 0.05, 0, 1, 0)
    end

    -- heap profile along both sides and down the middle (yellow)
    local step = 0.25
    for _, w in ipairs({plan.wMin + 0.3, (plan.wMin + plan.wMax) / 2, plan.wMax - 0.3}) do
        local l = plan.lMin
        while l < plan.lMax do
            local l2 = math.min(l + step, plan.lMax)
            addLine(w, l, plan.heightAt(w, l), w, l2, plan.heightAt(w, l2), 1, 1, 0)
            l = l2
        end
    end

    -- wall strips that must block heaps (blue)
    for _, box in pairs(plan.strips) do
        addLine(box.w0, box.l0, 0.1, box.w1, box.l0, 0.1, 0, 0.4, 1)
        addLine(box.w1, box.l0, 0.1, box.w1, box.l1, 0.1, 0, 0.4, 1)
        addLine(box.w1, box.l1, 0.1, box.w0, box.l1, 0.1, 0, 0.4, 1)
        addLine(box.w0, box.l1, 0.1, box.w0, box.l0, 0.1, 0, 0.4, 1)
    end

    -- toe of an open end (red)
    if plan.walls.back == nil then
        addLine(plan.wMin, plan.lMax, 0.05, plan.wMax, plan.lMax, 0.05, 1, 0, 0)
        addLine(plan.wMin, plan.lMax, 0, plan.wMin, plan.lMax, 3, 1, 0, 0)
        addLine(plan.wMax, plan.lMax, 0, plan.wMax, plan.lMax, 3, 1, 0, 0)
    end
    if plan.walls.front == nil then
        addLine(plan.wMin, plan.lMin, 0.05, plan.wMax, plan.lMin, 0.05, 1, 0, 0)
        addLine(plan.wMin, plan.lMin, 0, plan.wMin, plan.lMin, 3, 1, 0, 0)
        addLine(plan.wMax, plan.lMin, 0, plan.wMax, plan.lMin, 3, 1, 0, 0)
    end
    return self
end

function ShowJob:update(dt)
    for _, ln in ipairs(self.lines) do
        drawDebugLine(ln[1], ln[2], ln[3], ln[7], ln[8], ln[9], ln[4], ln[5], ln[6], ln[7], ln[8], ln[9], true)
    end
    self.timer = self.timer - dt
    if self.timer <= 0 then
        g_currentMission:removeUpdateable(self)
        if FarmDevHelper.bunkerShow == self then
            FarmDevHelper.bunkerShow = nil
        end
    end
end

-- draws a plan for SHOW_TIME; returns what the colours mean
function C.showPlan(plan)
    if FarmDevHelper.bunkerShow ~= nil then
        g_currentMission:removeUpdateable(FarmDevHelper.bunkerShow)
    end
    FarmDevHelper.bunkerShow = ShowJob.new(plan)
    g_currentMission:addUpdateable(FarmDevHelper.bunkerShow)
    return string.format("showing %s for %d s: green = fill outline, yellow = heap top, red = end of the face, blue = wall strips. Walls: %s",
        plan.entry.name, C.SHOW_TIME / 1000, plan.wallText)
end

function C.litres(value)
    local text = string.format("%d", math.floor(value + 0.5))
    text = text:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return (text:gsub("^,", ""))
end

---------------------------------------------------------------------------
-- manure heaps with walls (the game's manure pit): filled like a pit, with
-- manure, after emptying. The heap counts what lies in its tip area.
---------------------------------------------------------------------------

-- the walls in plain words, without the area's own front/back/left/right
-- (a manure heap's tip area starts at its back wall)
function C.wallSummary(plan)
    local count, open, lowest = 0, 0, nil
    for _, edge in ipairs(EDGES) do
        local wall = plan.walls[edge]
        if wall ~= nil then
            count = count + 1
            if wall.top ~= nil and (lowest == nil or wall.top < lowest) then
                lowest = wall.top
            end
        else
            open = open + 1
        end
    end
    local text = string.format("%d wall%s", count, count == 1 and "" or "s")
    if lowest ~= nil then
        text = text .. string.format(", %.2f m high", lowest)
    end
    if open == 1 then
        text = text .. ", open at one end"
    elseif open > 1 then
        text = text .. string.format(", open on %d sides", open)
    end
    return text
end

-- a pit entry for a manure heap, or nil if it has no tip area
function C.heapEntry(placeable, heap)
    if heap == nil or heap.area == nil or not heap.area.isAvailable then
        return nil
    end
    local sx, sy, sz = getWorldTranslation(heap.area.start)
    local wx, wy, wz = getWorldTranslation(heap.area.width)
    local hx, hy, hz = getWorldTranslation(heap.area.height)
    return {
        heap = heap,
        placeable = placeable,
        index = "manure",
        fillType = heap.fillTypeIndex,
        area = {sx = sx, sy = sy, sz = sz, dwx = wx - sx, dwy = wy - sy, dwz = wz - sz, dhx = hx - sx, dhy = hy - sy, dhz = hz - sz},
        name = placeable:getName() or "?"
    }
end

-- every manure heap with a tip area, for re-marking remembered ones
function C.getHeaps()
    local list = {}
    local mission = g_currentMission
    if mission == nil or mission.placeableSystem == nil then
        return list
    end
    for _, placeable in ipairs(mission.placeableSystem.placeables) do
        local spec = placeable.spec_manureHeap
        local entry = spec ~= nil and C.heapEntry(placeable, spec.manureHeap) or nil
        if entry ~= nil then
            table.insert(list, entry)
        end
    end
    return list
end

-- counts the heap again once the removed manure is gone from the map
local HeapSettle = {}
local HeapSettle_mt = Class(HeapSettle)

function HeapSettle.new(heap)
    local self = setmetatable({}, HeapSettle_mt)
    self.heap = heap
    self.timer = C.HEAP_SETTLE
    return self
end

function HeapSettle:update(dt)
    self.timer = self.timer - dt
    if self.timer <= 0 then
        g_currentMission:removeUpdateable(self)
        self.heap.manureToDrop, self.heap.manureToPick = 0, 0
        self.heap:updateTotalFillLevel(true)
    end
end

-- empties a manure heap: its tip and clear areas, between its walls, in front
-- of its open end and just past its walls; drops what the game still had to
-- tip or pick up. Returns the litres taken away.
function C.clearHeap(entry, quiet)
    local heap = entry.heap
    local ft = entry.fillType
    local removed, stale = 0, 0
    local function sweep(box)
        if box ~= nil then
            removed = removed + chaffInBox(ft, box)
            stale = stale + C.removeFromGround(ft, box)
        end
    end
    local a = entry.area
    sweep({a.sx, a.sz, a.sx + a.dwx, a.sz + a.dwz, a.sx + a.dhx, a.sz + a.dhz})
    local clear = heap.clearArea
    if clear ~= nil and clear.isAvailable then
        local sx, _, sz = getWorldTranslation(clear.start)
        local wx, _, wz = getWorldTranslation(clear.width)
        local hx, _, hz = getWorldTranslation(clear.height)
        sweep({sx, sz, wx, wz, hx, hz})
    end
    local plan = C.makePlan(entry, nil, true)
    if plan ~= nil then
        sweep(plan.interior)
        for _, edge in ipairs(EDGES) do
            sweep(plan.bandHasWall[edge] and plan.nearBands[edge] or plan.bands[edge])
        end
    end
    local queued = (heap.manureToDrop or 0) - (heap.manureToPick or 0)
    heap.manureToDrop, heap.manureToPick = 0, 0
    heap:updateTotalFillLevel(true)
    g_currentMission:addUpdateable(HeapSettle.new(heap))
    if not quiet then
        log("emptied %s: %.0f l of manure taken away (%.0f l the game still had to tip dropped, %d cells of heap with no fill type cleared)",
            entry.name, removed, math.max(queued, 0), stale)
    end
    return removed
end

-- fills a walled manure heap after emptying it. amount: {share = 0..1 of
-- "just under the walls"}, {height = m} or {litres = l}. Returns the text and
-- whether it was refused, or nil and why when the heap has no walls (then
-- the game's own tipping is the way to fill it).
function C.fillHeap(entry, amount)
    if FarmDevHelper.bunkerJob ~= nil then
        return "still filling a pit, wait a few seconds", true
    end
    local full, err = C.makePlan(entry, nil)
    if full == nil then
        return nil, err
    end
    local height = full.height
    if amount.height ~= nil then
        height = amount.height
    elseif amount.litres ~= nil then
        height = full.height * math.min(amount.litres / math.max(full.volume, 1), 1)
    elseif amount.share ~= nil then
        height = full.height * amount.share
    end
    if height < C.MIN_HEIGHT then
        return string.format("%s: that is under %.1f m of manure; pick more, or empty it", entry.name, C.MIN_HEIGHT), true
    end
    local plan = full
    if math.abs(height - full.height) > 0.005 then
        plan = C.makePlan(entry, height, true)
    end
    -- a heap that holds less than the pit: lower until it fits
    local capacity = entry.heap.capacity or math.huge
    local tries = 0
    while plan ~= nil and plan.volume > capacity and tries < 4 do
        height = plan.height * capacity / plan.volume * 0.98
        if height < C.MIN_HEIGHT then
            return string.format("%s holds only %s l: too little to fill its pit", entry.name, C.litres(capacity)), true
        end
        plan = C.makePlan(entry, height, true)
        tries = tries + 1
    end
    if plan == nil then
        return full.wallText, true
    end

    C.clearHeap(entry)
    C.ensureWallsBlock(plan)
    C.remember(entry, plan)
    FarmDevHelper.bunkerJob = Job.new(plan, 1000)
    g_currentMission:addUpdateable(FarmDevHelper.bunkerJob)
    return string.format("filling %s with manure to %.2f m (about %s l), it settles in a few seconds. %s",
        entry.name, plan.height, C.litres(plan.volume), C.wallSummary(plan))
end

---------------------------------------------------------------------------
-- commands
---------------------------------------------------------------------------

function C.clear(entry)
    local silo = entry.silo
    local plan = C.makePlan(entry, 2.0)
    silo:clearSiloArea()
    local removed = 0
    if plan ~= nil then
        -- chaff in front of the open ends only: behind a wall may be the next
        -- pit's chaff (what this mod spilled over a wall it took away already)
        for edge, band in pairs(plan.bands) do
            if not plan.bandHasWall[edge] then
                removed = removed + chaffInBox(silo.inputFillType, band)
                C.removeFromGround(silo.inputFillType, band)
            end
        end
    end
    silo:setState(BunkerSilo.STATE_FILL, false)
    silo:updateFillLevel()
    silo:updateCompacting(0)
    log("cleared %s (and %.0f l of chaff around it)", entry.name, removed)
    return string.format("cleared %s (and %.0f l of chaff around it)", entry.name, removed)
end

-- the console passes each word as its own argument
function C.run(...)
    local words = {}
    for i = 1, select("#", ...) do
        local word = select(i, ...)
        if word ~= nil and tostring(word) ~= "" then
            table.insert(words, tostring(word))
        end
    end
    local arg = table.concat(words, " ")
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return "bunkerFill only works in a single-player game or on the host"
    end
    if FarmDevHelper.bunkerJob ~= nil then
        return "bunkerFill is still filling a pit, wait a few seconds"
    end

    local silos = C.getSilos()
    if #silos == 0 then
        return "no bunker silos found"
    end

    arg = string.lower(string.trim(arg))

    -- 'open' (and 'half'): leave the pit open to roll, instead of covered
    local open, rolled = false, 0
    local rest = {}
    for word in string.gmatch(arg, "%S+") do
        if word == "open" then
            open = true
        elseif word == "half" then
            rolled = 0.5
        else
            table.insert(rest, word)
        end
    end
    if rolled > 0 and not open then
        return "'half' goes with 'open': bunkerFill open half (filled, left open, half rolled)"
    end
    arg = table.concat(rest, " ")

    if arg == "list" then
        for i, entry in ipairs(silos) do
            log("%d: %s", i, C.describe(entry))
        end
        return string.format("%d bunker silos listed in the log", #silos)
    end

    local entry = silos[1]
    if entry.distance > C.MAX_PICK_DISTANCE then
        return string.format("no pit within %d m of the camera (nearest: %s). Go to the pit first.",
            C.MAX_PICK_DISTANCE, C.describe(entry))
    end
    log("nearest pit: %s", C.describe(entry))

    if arg == "clear" then
        return C.clear(entry)
    end

    if arg == "forget" then
        C.forget(entry)
        -- give the area back to the game's own tip collision
        local g = getGeometry(areaOf(entry))
        local minX, minZ, maxX, maxZ = math.huge, math.huge, -math.huge, -math.huge
        for _, wl in ipairs({{-3, -3}, {g.width + 3, -3}, {-3, g.length + 3}, {g.width + 3, g.length + 3}}) do
            local x, z = xzAt(g, wl[1], wl[2])
            minX, maxX = math.min(minX, x), math.max(maxX, x)
            minZ, maxZ = math.min(minZ, z), math.max(maxZ, z)
        end
        g_densityMapHeightManager:updateCollisionMap(minX, minZ, maxX, maxZ)
        log("forgot %s: its walls are no longer kept blocking heaps", entry.name)
        return string.format("%s: walls no longer kept blocking heaps (the game's own tip collision is back)", entry.name)
    end

    local gapArg = string.match(arg, "^gap%s*(.*)$")
    if gapArg ~= nil then
        if gapArg ~= "" then
            local value = tonumber(gapArg)
            if value == nil then
                return "usage: bunkerFill gap 0.5   (metres the heap stays off each wall, 0 to " .. C.MAX_WALL_GAP .. ")"
            end
            C.setSetting("wallGap", value)
            log("wall gap set to %.2f m", C.getWallGap())
            return string.format("wall gap now %.2f m. Refill to use it: bunkerFill <height>, e.g. bunkerFill 2.3", C.getWallGap())
        end
        return string.format("wall gap is %.2f m (heap stays this far off each wall). Change it with: bunkerFill gap 0.3", C.getWallGap())
    end

    local edgeArg = string.match(arg, "^edge%s*(.*)$")
    if edgeArg ~= nil then
        if edgeArg ~= "" then
            local value = tonumber(edgeArg)
            if value == nil then
                return "usage: bunkerFill edge 1.0   (metres the heap rounds down towards each wall, 0 = square edge, up to " .. C.MAX_EDGE_DROP .. ")"
            end
            C.setSetting("edgeDrop", value)
            log("edge rounding set to %.2f m", C.getSetting("edgeDrop"))
            return string.format("edge rounding now %.2f m. Refill to use it: bunkerFill <height>, e.g. bunkerFill 2.3", C.getSetting("edgeDrop"))
        end
        return string.format("edge rounding is %.2f m (heap top rounds down this much towards each wall). Change it with: bunkerFill edge 0.6", C.getSetting("edgeDrop"))
    end

    if arg == "block" then
        local plan, err = C.makePlan(entry, nil)
        if plan == nil then
            return err
        end
        C.ensureWallsBlock(plan)
        C.remember(entry, plan)
        return string.format("%s: walls now block heaps (%s) and are kept that way in this savegame", entry.name, shareText(plan.strips))
    end

    if arg == "walls" or arg == "show" then
        local plan, err = C.makePlan(entry, nil)
        if plan == nil then
            return err
        end
        local blocking = shareText(plan.strips) .. (C.isRemembered(entry) and " (kept blocking)" or " (not kept blocking)")
        log("walls blocking heaps now: %s", blocking)
        if arg == "show" then
            return C.showPlan(plan)
        end
        return string.format("%s: would fill to %.2f m. Walls: %s. Blocking heaps: %s. %s",
            entry.name, plan.height, plan.wallText, blocking, table.concat(plan.toeText, ", "))
    end

    local forcedHeight = nil
    if arg ~= "" then
        forcedHeight = tonumber(arg)
        if forcedHeight == nil then
            return "usage: bunkerFill [height in m] [open [half]] | gap <m> | edge <m> | walls | show | block | forget | clear | list"
        end
    end

    -- a pit this mod filled is emptied and refilled when a height is given
    local refill = false
    if entry.silo.state ~= BunkerSilo.STATE_FILL or (entry.silo.fillLevel or 0) > 1 then
        if forcedHeight ~= nil and C.isRemembered(entry) then
            refill = true
        elseif entry.silo.state ~= BunkerSilo.STATE_FILL then
            if C.isRemembered(entry) then
                return string.format("%s is %s already. Refill it at another height with 'bunkerFill 2.5' (or empty it with 'bunkerFill clear').",
                    entry.name, STATE_NAMES[entry.silo.state] or "busy")
            end
            return string.format("%s is %s already, and this mod did not fill it. Empty it first ('bunkerFill clear', or Empty the pit in the menu), then fill it.",
                entry.name, STATE_NAMES[entry.silo.state] or "busy")
        end
    end

    -- the plan first, so a pit that can't be refilled is left as it is
    local plan, err = C.makePlan(entry, forcedHeight)
    if plan == nil then
        return err
    end
    plan.open, plan.rolled = open, rolled
    local delay = nil
    if refill then
        C.clear(entry)
        delay = 1000
    end

    C.ensureWallsBlock(plan)
    C.remember(entry, plan)

    FarmDevHelper.bunkerJob = Job.new(plan, delay)
    g_currentMission:addUpdateable(FarmDevHelper.bunkerJob)
    local after = "it covers itself in a few seconds"
    if open then
        after = rolled > 0 and "left open and half rolled: roll it and cover it yourself"
            or "left open, not rolled: roll it and cover it yourself"
    end
    return string.format("%s %s to %.2f m (wall gap %.2f m, edge rounding %.2f m), %s. Walls: %s",
        delay ~= nil and "refilling" or "filling", entry.name, plan.height, plan.inside, plan.edgeDrop, after, plan.wallText)
end

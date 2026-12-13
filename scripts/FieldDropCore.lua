-- FieldDropCore.lua
-- The menu's field page and the fdhField console command: cut the field you are
-- standing in (as a harvest does) and leave its grass, hay or straw on the
-- ground, spread over the field or in rows every 10 ft or 30 ft, running the
-- way you are facing.
--
--   * the field is the one whose outline holds the player;
--   * its crop is the most common fruit under a grid of samples over it;
--   * the cut is the game's own FieldUpdateTask, set up the way
--     FieldManager.harvestField sets it up, run at once. It also clears old
--     heaps and windrows on the field, so running it twice does not stack up;
--   * the windrows are tipped the way a mower or rake drops them
--     (DensityMapHeightUtil.tipToGroundAroundLine), in 4 m pieces along rows
--     clipped to the field outline, with each heap kept on the field. Each row
--     carries the crop's windrow litres per m2 x the row spacing: what was cut
--     either side of it;
--   * headland rows (10 ft and 30 ft rows, 1 to 4 of them) follow the field
--     edge as if it were mowed round first: pass k runs k - 0.5 spacings in
--     and carries the strip between k - 1 and k spacings in, and the rows
--     across stop where the headland ends. The last pass that fits carries
--     all of a field too narrow for rows inside it. Islands (a copse joined
--     to the edge by a thin cut, as maps draw them) get their own headland,
--     a pass leaves out the bits where the field is too narrow for it, and
--     stray spikes in the outline are ignored;
--   * a crop with no windrow of its own that the game's mower makes straw
--     of (oilseed rape, soybean) leaves straw;
--   * the same rows are where BaleStackCore leaves a field's bales.

FieldDropCore = {}
local F = FieldDropCore

-- spacing: metres between rows; radius: half the width of one row's heap;
-- feet: the spacing in feet, for the headland labels.
-- A spacing can also have headland passes round the outside (F.withHeadland).
F.SPACINGS = {
    {key = "spread", label = "Spread over the whole field", spacing = 1.5, radius = 0.75, text = "spread over the field"},
    {key = "10", label = "Rows every 10 ft (3.05 m)", spacing = 3.048, radius = 0.45, feet = 10, text = "in rows every 10 ft"},
    {key = "30", label = "Rows every 30 ft (9.14 m)", spacing = 9.144, radius = 0.6, feet = 30, text = "in rows every 30 ft"}
}

-- headland passes: the edge mowed round first, up to MAX_HEADLAND times. Each
-- pass leaves one row following the edge and carries a strip one row spacing
-- wide, so the rows across the field stop that many spacings short of the edge.
F.MAX_HEADLAND = 4

-- how heavy a crop: the litres left on the ground, times what the field gives.
-- More litres make a bigger heap; its flat top widens with the square root,
-- so a heavier row comes out fuller, not just taller (not for spread, whose
-- strips already cover the field).
F.WEIGHTS = {
    {factor = 1, label = "Normal: what the field gives"},
    {factor = 1.5, label = "Heavy: 1.5 times as much in every row"},
    {factor = 2, label = "Very heavy: twice as much"},
    {factor = 3, label = "Huge: 3 times as much"}
}
F.MIN_WEIGHT = 0.5
F.MAX_WEIGHT = 5

-- what an empty field can be given (nothing growing to cut)
F.MATERIALS = {
    {key = "grass", name = "grass", fillType = "GRASS_WINDROW", fruit = "GRASS", fallbackLitres = 4.37},
    {key = "hay", name = "hay", fillType = "DRYGRASS_WINDROW", fruit = "GRASS", fallbackLitres = 4.37},
    {key = "straw", name = "straw", fillType = "STRAW", fruit = "WHEAT", fallbackLitres = 3.68}
}

F.HEADLAND = 1.5          -- m the rows stop short of the field edge (with no headland rows)
F.PIECE_LENGTH = 4.0      -- m of row per tip call
F.CALLS_PER_FRAME = 200   -- tip calls per frame
F.SAMPLES = 9             -- crop samples per side of the field's bounding box
F.MAX_CARRY_METRES = 20   -- undropped litres carried along a row, in metres of row
F.CHECK_STEP = 2.0        -- m between the points of a headland loop checked against the edge
F.BAND = 5.0              -- m high bands of the outline's edges, for inside tests
F.MIN_RUN = 4.0           -- m: shorter bits of a headland row are left out
F.NEEDLE_TURN = 150       -- degrees: an outline turning back this sharply...
F.NEEDLE_WIDTH = 1.5      -- ...in a spike less than this wide is a drawing slip, taken out
F.CUT_WIDTH = 0.5         -- m: edges closer than this, running opposite ways, are a cut to an island

F.job = nil
F.lastSpacing = 3         -- rows every 30 ft
F.lastHeadland = 2        -- one headland pass
F.lastWeight = 1

local function log(fmt, ...)
    FarmDevHelper.log("field: " .. fmt, ...)
end

local function notify(text, isError)
    FarmDevHelper.notify(text, isError)
end

local function lower(text)
    return string.lower(tostring(text or ""))
end

local function thousands(value)
    local s = string.format("%d", math.floor(value + 0.5))
    local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
    return (out:gsub("^,", ""))
end

---------------------------------------------------------------------------
-- headland passes
---------------------------------------------------------------------------

-- "a headland row", "3 headland rows"
function F.headlandText(passes)
    if passes == 1 then
        return "a headland row"
    end
    return string.format("%d headland rows", passes)
end

-- how many headland passes a spacing has (0 to MAX_HEADLAND)
function F.headlandPasses(spacing)
    local passes = spacing ~= nil and spacing.headland or nil
    if passes == true then
        return 1
    end
    return math.max(0, math.min(math.floor(tonumber(passes) or 0), F.MAX_HEADLAND))
end

-- this row spacing with `passes` headland passes round the outside (0: none)
function F.withHeadland(spacing, passes)
    if spacing ~= nil and spacing.base ~= nil then
        spacing = spacing.base
    end
    passes = math.min(math.floor(tonumber(passes) or 0), F.MAX_HEADLAND)
    if spacing == nil or spacing.key == "spread" or passes <= 0 then
        return spacing
    end
    local copy = {}
    for k, v in pairs(spacing) do
        copy[k] = v
    end
    copy.base = spacing
    copy.key = spacing.key .. "h" .. (passes > 1 and tostring(passes) or "")
    copy.headland = passes
    copy.text = spacing.text .. " and " .. F.headlandText(passes)
    return copy
end

-- the menu's headland choices for a row spacing: none, then 1 to MAX_HEADLAND
function F.headlandLabels(spacing)
    local labels = {"No headland: the rows run right up to the edge"}
    for passes = 1, F.MAX_HEADLAND do
        labels[passes + 1] = string.format("%d headland pass%s: a %d ft strip round the edge", passes,
            passes == 1 and "" or "es", passes * (spacing.feet or 0))
    end
    return labels
end

F.HEADLAND_TEXT = "How many times round the edge first? Each pass leaves a row following the edge, "
    .. "a row spacing further in, and the rows across the field stop where the headland ends."

-- a console word for headland passes: headland or h (1 pass), h2 to h4,
-- headland2 to headland4, or rows with passes: 10h, 30h, 10h2 to 30h4.
-- Returns the rows ("10", "30" or nil) and the passes, or nil for other words.
function F.headlandWord(word)
    local rows, passes = string.match(word, "^(%d+)h(%d*)$")
    if rows == nil then
        passes = string.match(word, "^headland(%d*)$") or string.match(word, "^h(%d*)$")
    end
    if passes == nil then
        return nil, nil
    end
    return rows, passes == "" and 1 or tonumber(passes)
end

---------------------------------------------------------------------------
-- the field
---------------------------------------------------------------------------

local function polygonOf(field)
    local points = {}
    local nodes = field.getPolygonPoints ~= nil and field:getPolygonPoints() or nil
    for _, node in ipairs(nodes or {}) do
        local x, _, z = getWorldTranslation(node)
        table.insert(points, {x = x, z = z})
    end
    return points
end

local function isInside(points, x, z)
    local inside = false
    local j = #points
    for i = 1, #points do
        local a, b = points[i], points[j]
        if (a.z > z) ~= (b.z > z) and x < (b.x - a.x) * (z - a.z) / (b.z - a.z) + a.x then
            inside = not inside
        end
        j = i
    end
    return inside
end

local function bounds(points)
    local minX, minZ, maxX, maxZ = math.huge, math.huge, -math.huge, -math.huge
    for _, p in ipairs(points) do
        minX, maxX = math.min(minX, p.x), math.max(maxX, p.x)
        minZ, maxZ = math.min(minZ, p.z), math.max(maxZ, p.z)
    end
    return minX, minZ, maxX, maxZ
end

local function fieldName(field)
    local name = field.getName ~= nil and field:getName() or nil
    return "field " .. tostring(name or (field.getId ~= nil and field:getId()) or "?")
end

-- the field whose outline holds the player, and where the player is
function F.findField()
    if g_localPlayer == nil or g_fieldManager == nil then
        return nil, "no player or fields yet"
    end
    local x, _, z = g_localPlayer:getPosition()
    if x == nil then
        return nil, "could not find where you are"
    end

    -- the farmland under the player first: its field is the usual answer
    if g_farmlandManager ~= nil then
        local farmland = g_farmlandManager:getFarmlandAtWorldPosition(x, z)
        if farmland ~= nil then
            local field = g_fieldManager:getFieldById(farmland:getId())
            if field ~= nil then
                local points = polygonOf(field)
                if #points >= 3 and isInside(points, x, z) then
                    return field
                end
            end
        end
    end

    for _, field in pairs(g_fieldManager:getFields() or {}) do
        local points = polygonOf(field)
        if #points >= 3 and isInside(points, x, z) then
            return field
        end
    end
    return nil, "stand inside a field first (you are not on one)"
end

-- the most common fruit over the field, or nil when nothing grows on it
function F.cropOf(field)
    local points = polygonOf(field)
    local minX, minZ, maxX, maxZ = bounds(points)
    local counts = {}
    local samples, growing = 0, 0
    for i = 1, F.SAMPLES do
        for j = 1, F.SAMPLES do
            local x = minX + (maxX - minX) * (i - 0.5) / F.SAMPLES
            local z = minZ + (maxZ - minZ) * (j - 0.5) / F.SAMPLES
            if isInside(points, x, z) then
                samples = samples + 1
                local index = FSDensityMapUtil.getFruitTypeIndexAtWorldPos(x, z)
                if index ~= nil and index ~= FruitType.UNKNOWN then
                    counts[index] = (counts[index] or 0) + 1
                    growing = growing + 1
                end
            end
        end
    end
    local best, bestCount = nil, 0
    for index, count in pairs(counts) do
        if count > bestCount then
            best, bestCount = index, count
        end
    end
    -- a few stray plants on a bare field do not make it a crop
    if best ~= nil and samples > 0 and bestCount < samples * 0.2 then
        best = nil
    end
    return best
end

F.polygonOf = polygonOf
F.isInside = isInside
F.fieldName = fieldName

local function cropName(fruit)
    if fruit.fillType ~= nil and fruit.fillType.title ~= nil then
        return lower(fruit.fillType.title)
    end
    return lower(fruit.name)
end

local function fillTypeName(index)
    local fillType = g_fillTypeManager:getFillTypeByIndex(index)
    if fillType ~= nil and fillType.title ~= nil then
        return lower(fillType.title)
    end
    return "windrows"
end

local function emptyFieldMaterial(entry)
    local fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(entry.fillType)
    if fillTypeIndex == nil then
        return nil
    end
    local litres = entry.fallbackLitres
    local fruit = g_fruitTypeManager:getFruitTypeByName(entry.fruit)
    if fruit ~= nil then
        litres = fruit.windrowLiterPerSqm or fruit.literPerSqm or litres
    end
    return {fillTypeIndex = fillTypeIndex, litresPerSqm = litres, name = entry.name}
end

-- what can be done on this field: {key, label, cut, fruitIndex, material}
function F.choicesFor(fruitIndex)
    local list = {}
    local fruit = fruitIndex ~= nil and g_fruitTypeManager:getFruitTypeByIndex(fruitIndex) or nil
    if fruit == nil then
        for _, entry in ipairs(F.MATERIALS) do
            local material = emptyFieldMaterial(entry)
            if material ~= nil then
                table.insert(list, {key = entry.key, label = "Drop " .. entry.name .. " (nothing growing to cut)",
                    cut = false, material = material})
            end
        end
        return list, nil
    end

    local name = cropName(fruit)
    local windrow = fruit.windrowFillType
    local litres = fruit.windrowLiterPerSqm or fruit.literPerSqm or 0
    if windrow == nil then
        -- no windrow of its own, but cut with a mower it leaves one: the
        -- game's MOWER converter turns oilseed rape and soybean into straw
        local converter = g_fruitTypeManager.getConverterDataByName ~= nil
            and g_fruitTypeManager:getConverterDataByName("MOWER") or nil
        local data = converter ~= nil and converter[fruitIndex] or nil
        if data ~= nil and data.fillTypeIndex ~= nil then
            windrow = g_fillTypeManager:getFillTypeByIndex(data.fillTypeIndex)
            litres = litres * (data.conversionFactor or 1)
        end
    end
    if windrow ~= nil then
        if windrow.index == FillType.GRASS_WINDROW then
            table.insert(list, {key = "grass", label = "Cut the " .. name .. ", leave grass", cut = true, fruitIndex = fruitIndex,
                material = {fillTypeIndex = FillType.GRASS_WINDROW, litresPerSqm = litres, name = "grass"}})
            local hay = g_fillTypeManager:getFillTypeIndexByName("DRYGRASS_WINDROW")
            if hay ~= nil then
                -- the tedder turns grass into hay litre for litre
                table.insert(list, {key = "hay", label = "Cut the " .. name .. ", leave hay", cut = true, fruitIndex = fruitIndex,
                    material = {fillTypeIndex = hay, litresPerSqm = litres, name = "hay"}})
            end
        else
            local leave = fillTypeName(windrow.index)
            table.insert(list, {key = lower(windrow.name), label = "Cut the " .. name .. ", leave " .. leave, cut = true, fruitIndex = fruitIndex,
                material = {fillTypeIndex = windrow.index, litresPerSqm = litres, name = leave}})
        end
    end
    table.insert(list, {key = "cut", label = "Cut the " .. name .. " only, leave nothing", cut = true, fruitIndex = fruitIndex})
    return list, name
end

---------------------------------------------------------------------------
-- rows
---------------------------------------------------------------------------

-- rows across the field at `spacing`, running along (dx, dz), each clipped to
-- the field outline (or outlines: the outside and its islands) and stopped
-- `margin` short of it
function F.makeRows(points, dx, dz, spacing, margin)
    local rings = (points[1] ~= nil and points[1].x ~= nil) and {points} or points
    local px, pz = -dz, dx -- across the rows
    local minP, maxP = math.huge, -math.huge
    for _, ring in ipairs(rings) do
        for _, p in ipairs(ring) do
            local s = p.x * px + p.z * pz
            minP, maxP = math.min(minP, s), math.max(maxP, s)
        end
    end
    local usable = maxP - minP - 2 * margin
    if usable < 0 then
        return {}
    end
    local count = math.floor(usable / spacing) + 1
    local first = (minP + maxP) * 0.5 - (count - 1) * spacing * 0.5

    local rows = {}
    for r = 0, count - 1 do
        local o = first + r * spacing
        local ts = {}
        for _, ring in ipairs(rings) do
            local n = #ring
            for i = 1, n do
                local a, b = ring[i], ring[i % n + 1]
                local sa = a.x * px + a.z * pz - o
                local sb = b.x * px + b.z * pz - o
                if (sa < 0) ~= (sb < 0) then
                    local f = sa / (sa - sb)
                    local x = a.x + (b.x - a.x) * f
                    local z = a.z + (b.z - a.z) * f
                    table.insert(ts, x * dx + z * dz)
                end
            end
        end
        table.sort(ts)
        for k = 1, #ts - 1, 2 do
            local t1, t2 = ts[k] + margin, ts[k + 1] - margin
            if t2 - t1 > 1 then
                table.insert(rows, {o = o, t1 = t1, t2 = t2})
            end
        end
    end
    return rows
end

local function signedArea2(points)
    local sum = 0
    local n = #points
    for i = 1, n do
        local a, b = points[i], points[i % n + 1]
        sum = sum + a.x * b.z - b.x * a.z
    end
    return sum
end

local function pathLength(points)
    local total = 0
    for i = 2, #points do
        total = total + math.sqrt((points[i].x - points[i - 1].x) ^ 2 + (points[i].z - points[i - 1].z) ^ 2)
    end
    return total
end

-- the field outline moved `d` inwards, as a closed loop (first point repeated
-- at the end), or nil when the field is too small or narrow for it.
-- Each edge moves in square to itself and its neighbours meet where the moved
-- edges cross. An edge that comes out back to front (a short edge of a rounded
-- corner, moved in further than the corner's radius) is dropped and its
-- neighbours meet instead, so the loop does not tie a knot at the corner.
-- loose: keep a loop that has turned inside out or crossed over (in a neck,
-- moved in further than half its width) for F.clearRuns to cut up, instead
-- of nil. side: which side of the outline the field is, 1 left, -1 right (as
-- it goes round); by default the inside. An island's outline, split from the
-- field's, goes round it the field's way: moved "in", it moves out round it.
function F.insetPolygon(points, d, loose, side)
    local pts = {}
    for _, p in ipairs(points) do
        local last = pts[#pts]
        if last == nil or (p.x - last.x) ^ 2 + (p.z - last.z) ^ 2 > 0.01 then
            table.insert(pts, p)
        end
    end
    if #pts >= 2 and (pts[1].x - pts[#pts].x) ^ 2 + (pts[1].z - pts[#pts].z) ^ 2 <= 0.01 then
        table.remove(pts)
    end
    local n = #pts
    if n < 3 then
        return nil
    end
    local area2 = signedArea2(pts)
    side = side or (area2 > 0 and 1 or -1) -- which side of each edge is inside

    -- every edge, a to b along (ex, ez), and its ends moved in by d
    local edges = {}
    for i = 1, n do
        local a, b = pts[i], pts[i % n + 1]
        local length = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
        local ex, ez = (b.x - a.x) / length, (b.z - a.z) / length
        local nx, nz = -ez * side, ex * side -- inwards
        edges[i] = {a = a, b = b, ex = ex, ez = ez, nx = nx, nz = nz,
            sx = a.x + nx * d, sz = a.z + nz * d, tx = b.x + nx * d, tz = b.z + nz * d}
    end

    -- the loop's points where edge e1 (coming in) meets edge e2 (going out)
    local function corner(e1, e2)
        local ax, az = e1.tx, e1.tz -- e1's end, moved in
        local bx, bz = e2.sx, e2.sz -- e2's start, moved in
        local cross = e1.ex * e2.ez - e1.ez * e2.ex
        if math.abs(cross) < 1e-4 then
            return {{x = (ax + bx) * 0.5, z = (az + bz) * 0.5}}
        end
        -- where the two moved edges meet
        local s = ((bx - ax) * e2.ez - (bz - az) * e2.ex) / cross
        local qx, qz = ax + s * e1.ex, az + s * e1.ez
        -- a sharp point of the field keeps the meeting point: it is inside,
        -- however far in. A sharp notch into the field (an inside corner)
        -- would run far past it: the loop goes round its point at d instead.
        local notch = cross * side < 0
        local px, pz = (e1.b.x + e2.a.x) * 0.5, (e1.b.z + e2.a.z) * 0.5
        if not notch or (qx - px) ^ 2 + (qz - pz) ^ 2 <= (4 * d) ^ 2 then
            return {{x = qx, z = qz}}
        end
        if e1.b ~= e2.a then
            return {{x = ax, z = az}, {x = bx, z = bz}}
        end
        local a1 = math.atan2(e1.nz, e1.nx)
        local a2 = math.atan2(e2.nz, e2.nx)
        local am = math.atan2(e1.ez - e2.ez, e1.ex - e2.ex) -- into the field, past the point
        local sweep = (a2 - a1) % (2 * math.pi)
        if (am - a1) % (2 * math.pi) > sweep then
            sweep = sweep - 2 * math.pi
        end
        local steps = math.max(1, math.ceil(math.abs(sweep) / (math.pi / 8)))
        local round = {}
        for step = 0, steps do
            local angle = a1 + sweep * step / steps
            table.insert(round, {x = px + math.cos(angle) * d, z = pz + math.sin(angle) * d})
        end
        return round
    end

    local live = {}
    for i = 1, n do
        live[i] = edges[i]
    end
    while #live >= 3 do
        local m = #live
        local corners = {}
        for c = 1, m do
            corners[c] = corner(live[(c - 2) % m + 1], live[c]) -- where edge c starts
        end
        -- the edge most back to front, if any
        local worst, worstAlong = nil, 0
        for c = 1, m do
            local e = live[c]
            local from, to = corners[c][#corners[c]], corners[c % m + 1][1]
            local along = (to.x - from.x) * e.ex + (to.z - from.z) * e.ez
            if along < worstAlong then
                worst, worstAlong = c, along
            end
        end
        if worst == nil then
            local out = {}
            for c = 1, m do
                for _, p in ipairs(corners[c]) do
                    table.insert(out, p)
                end
            end
            local inset2 = signedArea2(out)
            if not loose and (inset2 * area2 <= 0 or math.abs(inset2) < math.abs(area2) * 0.05) then
                return nil
            end
            table.insert(out, {x = out[1].x, z = out[1].z})
            return out
        end
        table.remove(live, worst)
    end
    return nil
end

-- an outline (a list of points) or a list of outlines, as a list of outlines
local function asRings(t)
    if t[1] ~= nil and t[1].x ~= nil then
        return {t}
    end
    return t
end

-- the edges of these outlines, each {ax, az, bx, bz}
local function edgesOf(rings)
    local edges = {}
    for _, ring in ipairs(asRings(rings)) do
        local n = #ring
        for i = 1, n do
            local a, b = ring[i], ring[i % n + 1]
            table.insert(edges, {a.x, a.z, b.x, b.z})
        end
    end
    return edges
end

-- the distance from (x, z) to an edge, squared
local function edgeDistance2(e, x, z)
    local dx, dz = e[3] - e[1], e[4] - e[2]
    local l2 = dx * dx + dz * dz
    local t = 0
    if l2 > 0 then
        t = math.max(0, math.min(1, ((x - e[1]) * dx + (z - e[2]) * dz) / l2))
    end
    local ox, oz = x - e[1] - t * dx, z - e[2] - t * dz
    return ox * ox + oz * oz
end

-- the edges by the grid cells (`cell` m square) they run through, found by
-- stepping along each edge a quarter of a cell at a time: an edge closer
-- than a cell to a point is in a cell at most 2 from the point's
local function edgeGrid(edges, cell)
    local grid = {}
    for i, e in ipairs(edges) do
        local length = math.sqrt((e[3] - e[1]) ^ 2 + (e[4] - e[2]) ^ 2)
        local steps = math.max(1, math.ceil(length / (cell * 0.25)))
        for step = 0, steps do
            local f = step / steps
            local cx = math.floor((e[1] + (e[3] - e[1]) * f) / cell)
            local cz = math.floor((e[2] + (e[4] - e[2]) * f) / cell)
            local column = grid[cx]
            if column == nil then
                column = {}
                grid[cx] = column
            end
            local list = column[cz]
            if list == nil then
                list = {}
                column[cz] = list
            end
            if list[#list] ~= i then
                table.insert(list, i)
            end
        end
    end
    return grid
end

-- the edges by band of z (`band` m high), for inside tests
local function edgeBands(edges, band)
    local bands = {}
    for i, e in ipairs(edges) do
        for k = math.floor(math.min(e[2], e[4]) / band), math.floor(math.max(e[2], e[4]) / band) do
            local list = bands[k]
            if list == nil then
                list = {}
                bands[k] = list
            end
            table.insert(list, i)
        end
    end
    return bands
end

-- a test of whether (x, z) is on the field (inside its outline, or its
-- outlines: the outside and its islands) and at least d (less a little) from
-- any edge
function F.fitTest(outline, d)
    local want = d - math.max(0.1, d * 0.05)
    local want2 = math.max(want, 0) ^ 2
    local cell = math.max(want, 2)
    local edges = edgesOf(outline)
    local grid = edgeGrid(edges, cell)
    local bands = edgeBands(edges, F.BAND)
    return function(x, z)
        local inside = false
        for _, i in ipairs(bands[math.floor(z / F.BAND)] or {}) do
            local e = edges[i]
            if (e[2] > z) ~= (e[4] > z) and x < (e[3] - e[1]) * (z - e[2]) / (e[4] - e[2]) + e[1] then
                inside = not inside
            end
        end
        if not inside then
            return false
        end
        local cx, cz = math.floor(x / cell), math.floor(z / cell)
        for gx = cx - 2, cx + 2 do
            local column = grid[gx]
            if column ~= nil then
                for gz = cz - 2, cz + 2 do
                    local list = column[gz]
                    if list ~= nil then
                        for _, i in ipairs(list) do
                            if edgeDistance2(edges[i], x, z) < want2 then
                                return false
                            end
                        end
                    end
                end
            end
        end
        return true
    end
end

-- the parts of a path (its points; closed: a loop, the first point repeated
-- at the end) that are on the field and at least d (less a little) from its
-- edge, checked every CHECK_STEP m. All of it: the path itself, in a list.
-- Else open runs, cut (to a few cm) where the path comes too close to the
-- edge or leaves the field: where a field is narrower than 2d, in a neck or
-- an arm, the moved-in edges cross over. Runs under MIN_RUN m are left out.
-- fits: F.fitTest(outline, d), when there is one already.
function F.clearRuns(path, closed, outline, d, fits)
    fits = fits or F.fitTest(outline, d)
    local samples = {} -- {x, z, vertex}
    for i = 1, #path - 1 do
        local a, b = path[i], path[i + 1]
        local steps = math.max(1, math.ceil(math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2) / F.CHECK_STEP))
        for step = 0, steps - 1 do
            local f = step / steps
            table.insert(samples, {x = a.x + (b.x - a.x) * f, z = a.z + (b.z - a.z) * f, vertex = step == 0})
        end
    end
    local last = path[#path]
    table.insert(samples, {x = last.x, z = last.z, vertex = true})

    -- where fits changes between two samples (on one straight piece)
    local function edgeBetween(p, q, pFits)
        local lo, hi = 0, 1
        for _ = 1, 8 do
            local mid = (lo + hi) * 0.5
            if fits(p.x + (q.x - p.x) * mid, p.z + (q.z - p.z) * mid) == pFits then
                lo = mid
            else
                hi = mid
            end
        end
        local f = pFits and lo or hi
        return {x = p.x + (q.x - p.x) * f, z = p.z + (q.z - p.z) * f}
    end

    local runs, run, prev = {}, nil, nil
    local all = true
    for _, s in ipairs(samples) do
        local ok = fits(s.x, s.z)
        if ok then
            if run == nil then
                run = {prev ~= nil and edgeBetween(prev, s, false) or {x = s.x, z = s.z}}
                if prev ~= nil and s.vertex then
                    table.insert(run, {x = s.x, z = s.z})
                end
            elseif s.vertex then
                table.insert(run, {x = s.x, z = s.z})
            end
        else
            all = false
            if run ~= nil then
                table.insert(run, edgeBetween(prev, s, true))
                table.insert(runs, run)
                run = nil
            end
        end
        prev = s
    end
    if all then
        return {path}
    end
    if run ~= nil then
        table.insert(runs, run)
        -- a loop that fits where it starts and ends: its last run goes on into its first
        if closed and #runs > 1 and fits(samples[1].x, samples[1].z) then
            local first = table.remove(runs, 1)
            for k = 2, #first do
                table.insert(run, first[k])
            end
        end
    end
    local kept = {}
    for _, r in ipairs(runs) do
        if #r >= 2 and pathLength(r) >= F.MIN_RUN then
            table.insert(kept, r)
        end
    end
    return kept
end

-- whether all of a loop moved in by d is on the field and at least d (less a
-- little) from its edge
function F.clearOfEdges(loop, outline, d)
    local runs = F.clearRuns(loop, true, outline, d)
    return #runs == 1 and runs[1] == loop
end

-- the field outline without what drawing it can leave behind: points within
-- 0.1 m of the one before, and thin spikes where the edge runs out and
-- straight back (turning back more than NEEDLE_TURN degrees, under
-- NEEDLE_WIDTH m across). A spike like that can cross the edge beside it,
-- and a headland row would have no room past it.
function F.cleanOutline(points)
    local function dedupe(list)
        local out = {}
        for _, p in ipairs(list) do
            local last = out[#out]
            if last == nil or (p.x - last.x) ^ 2 + (p.z - last.z) ^ 2 > 0.01 then
                table.insert(out, p)
            end
        end
        if #out >= 2 and (out[1].x - out[#out].x) ^ 2 + (out[1].z - out[#out].z) ^ 2 <= 0.01 then
            table.remove(out)
        end
        return out
    end
    local pts = dedupe(points)
    local turnBack = math.cos(math.rad(F.NEEDLE_TURN))
    local removed = true
    while removed and #pts > 3 do
        removed = false
        local n = #pts
        for i = 1, n do
            local a, b, c = pts[(i - 2) % n + 1], pts[i], pts[i % n + 1]
            local ux, uz = b.x - a.x, b.z - a.z
            local vx, vz = c.x - b.x, c.z - b.z
            local lu, lv = math.sqrt(ux * ux + uz * uz), math.sqrt(vx * vx + vz * vz)
            if (ux * vx + uz * vz) < turnBack * lu * lv then
                local lw = math.sqrt((c.x - a.x) ^ 2 + (c.z - a.z) ^ 2)
                local width = math.abs(ux * (c.z - a.z) - uz * (c.x - a.x)) / math.max(lu, lv, lw)
                if width < F.NEEDLE_WIDTH then
                    table.remove(pts, i)
                    pts = dedupe(pts)
                    removed = true
                    break
                end
            end
        end
    end
    return pts
end

-- where an outline runs out along a thin cut and back beside it: two edges,
-- not next to each other, running opposite ways less than CUT_WIDTH m apart
-- for at least half the shorter one. The indices of the two edges, or nil.
local function findCut(ring)
    local n = #ring
    for i = 1, n - 2 do
        local a, b = ring[i], ring[i + 1]
        local ux, uz = b.x - a.x, b.z - a.z
        local lu = math.sqrt(ux * ux + uz * uz)
        if lu > 0.5 then
            ux, uz = ux / lu, uz / lu
            for j = i + 2, (i == 1) and n - 1 or n do
                local c, d = ring[j], ring[j % n + 1]
                local vx, vz = d.x - c.x, d.z - c.z
                local lv = math.sqrt(vx * vx + vz * vz)
                if lv > 0.5 and (ux * vx + uz * vz) < -0.98 * lv then
                    -- how far c and d are off a-b's line, and where along it
                    local offC = math.abs((c.x - a.x) * uz - (c.z - a.z) * ux)
                    local offD = math.abs((d.x - a.x) * uz - (d.z - a.z) * ux)
                    if offC < F.CUT_WIDTH and offD < F.CUT_WIDTH then
                        local tc = (c.x - a.x) * ux + (c.z - a.z) * uz
                        local td = (d.x - a.x) * ux + (d.z - a.z) * uz
                        local overlap = math.min(lu, tc) - math.max(0, td)
                        if overlap > 0.5 * math.min(lu, lv) then
                            return i, j
                        end
                    end
                end
            end
        end
    end
    return nil
end

-- the field outline as one or more outlines: where the map joins an island
-- (trees, a pond) to the edge with a thin cut, the outside and the island
-- apart, each going round the field's way, without the cut. A headland row
-- goes round each, and none runs up and down the cut.
function F.splitRings(points)
    local done, todo = {}, {points}
    while #todo > 0 do
        local ring = table.remove(todo)
        local i, j = findCut(ring)
        if i == nil then
            table.insert(done, ring)
        else
            local n = #ring
            local a, b = {}, {}
            for k = i + 1, j do
                table.insert(a, ring[k])
            end
            for k = j + 1, n + i do
                table.insert(b, ring[(k - 1) % n + 1])
            end
            if #a >= 3 then
                table.insert(todo, a)
            end
            if #b >= 3 then
                table.insert(todo, b)
            end
        end
    end
    return done
end

---------------------------------------------------------------------------
-- cutting and dropping
---------------------------------------------------------------------------

local function cutField(field, choice)
    local task = FieldUpdateTask.new()
    task:setField(field)
    if choice.cut then
        local fruit = g_fruitTypeManager:getFruitTypeByIndex(choice.fruitIndex)
        task:setFruit(choice.fruitIndex, fruit.cutState)
        task:setWeedState(0)
        task:setGroundAngle(field:getAngle())
        task:setSprayType(FieldSprayType.NONE)
    end
    -- clears old heaps and windrows on the field as well
    task:clearHeight()
    g_fieldManager:addFieldUpdateTask(task, true)
end

-- the rows (and headland rows) a field is raked into, running along (dx, dz):
-- paths of points, each with the litres per metre of row it carries. Also how
-- many rows across, and how many headland rows. radius: the heap's
-- half-width (spacing.radius when nil).
function F.rowPaths(field, spacing, dx, dz, litresPerSqm, radius)
    radius = radius or spacing.radius
    local name = fieldName(field)
    local outline = F.cleanOutline(polygonOf(field))
    local rings = F.splitRings(outline)
    local side = signedArea2(outline) > 0 and 1 or -1 -- the field is left of its outline
    local gap = spacing.spacing
    local litresPerMetre = litresPerSqm * gap
    local paths = {}

    -- every outline moved d into the field (the outside in, islands out),
    -- without the repeated first points when not loose; nil when nothing is
    -- left of the outside. The area between them.
    local function moveIn(d, loose)
        local moved, outside = {}, false
        for _, ring in ipairs(rings) do
            local m = F.insetPolygon(ring, d, loose, side)
            if m ~= nil then
                if not loose then
                    table.remove(m)
                end
                table.insert(moved, m)
                outside = outside or signedArea2(ring) * side > 0
            end
        end
        return outside and moved or nil
    end
    local function areaOf(list)
        local sum = 0
        for _, ring in ipairs(list) do
            sum = sum + signedArea2(ring) * side
        end
        return sum * 0.5
    end

    -- the headland rows first, outside in, as the edge is mowed round first,
    -- and round each island. Pass k runs k - 0.5 spacings in and carries the
    -- strip between k - 1 and k spacings in (square to every edge, however
    -- the rows cross it). Where the field is too narrow for it (a neck, an
    -- arm, an island near the edge) the pass leaves that bit out and goes on
    -- round the rest; the last pass carries all that is left when there is
    -- no room for rows inside it.
    local wanted = F.headlandPasses(spacing)
    local fieldArea = areaOf(rings)
    local inner = rings -- inside the passes so far; nil once nothing is left
    local innerArea = fieldArea
    local covered = 0 -- m2 the passes so far have raked up
    local passes = 0
    for k = 1, wanted do
        local d = (k - 0.5) * gap
        local fits = F.fitTest(rings, d)
        local runs, whole = {}, true
        for _, loop in ipairs(moveIn(d, true) or {}) do
            local kept = F.clearRuns(loop, true, rings, d, fits)
            whole = whole and #kept == 1 and kept[1] == loop
            for _, run in ipairs(kept) do
                table.insert(runs, run)
            end
        end
        local length = 0
        for _, run in ipairs(runs) do
            length = length + pathLength(run)
        end
        if length < F.MIN_RUN then
            break
        end
        local nextInner = moveIn(k * gap)
        -- the strip: what is left when it is the last, else the area between
        -- the insides of this pass and the one before; a row's width all
        -- along where that comes out far off (the pass has gaps, or the
        -- inside crosses over in a neck) or with islands (whose insides can
        -- run into the outside's)
        local plain = length * gap
        local strip
        if nextInner == nil then
            strip = math.max(fieldArea - covered, plain)
        else
            local nextArea = areaOf(nextInner)
            strip = innerArea - nextArea
            innerArea = nextArea
            if not whole or #rings > 1 or strip < plain * 0.8 or strip > plain * 1.25 then
                strip = plain
            end
        end
        covered = covered + strip
        local perMetre = strip * litresPerSqm / length
        for _, run in ipairs(runs) do
            table.insert(paths, {points = run, headland = true, pass = k, litresPerMetre = perMetre})
        end
        passes = k
        inner = nextInner
        if inner == nil then
            break -- too narrow for rows inside it: this pass takes the rest
        end
    end
    if passes < wanted then
        log("%s has room for %d of %d headland rows", name, passes, wanted)
    end

    -- with headland rows the rows stop where the headland ends: clipped to the
    -- inside of the passes, and kept that far from the edge where the inside
    -- crosses over (a neck too narrow for the passes). Without, clipped to the
    -- outline moved in a heap's half-width, so a row beside an edge it runs
    -- along stays on the field, and stopped the rest of F.HEADLAND short of
    -- the edges they cross.
    local rowOutline, margin = rings, F.HEADLAND
    if passes > 0 then
        rowOutline, margin = inner, 0.25
    else
        local inset = moveIn(radius)
        if inset ~= nil then
            rowOutline, margin = inset, math.max(F.HEADLAND - radius, 0.25)
        end
    end
    local rows = rowOutline ~= nil and F.makeRows(rowOutline, dx, dz, gap, margin) or {}
    local rowFits = passes > 0 and F.fitTest(rings, passes * gap) or nil
    local rowCount = 0
    for index, row in ipairs(rows) do
        local points = {
            {x = row.o * -dz + row.t1 * dx, z = row.o * dx + row.t1 * dz},
            {x = row.o * -dz + row.t2 * dx, z = row.o * dx + row.t2 * dz}
        }
        local pieces = rowFits ~= nil and F.clearRuns(points, false, rings, passes * gap, rowFits) or {points}
        for _, piece in ipairs(pieces) do
            table.insert(paths, {litresPerMetre = litresPerMetre, points = piece, row = index})
        end
        if #pieces > 0 then
            rowCount = rowCount + 1
        end
    end

    -- never more than the field grew: where passes run close beside each
    -- other (round an island near the edge) their strips overlap
    local total = 0
    for _, path in ipairs(paths) do
        total = total + path.litresPerMetre * pathLength(path.points)
    end
    local most = fieldArea * litresPerSqm
    if total > most and total > 0 then
        for _, path in ipairs(paths) do
            path.litresPerMetre = path.litresPerMetre * most / total
        end
    end
    return paths, rowCount, passes
end

F.cutField = cutField

-- the heap half-width for rows of this crop weight
function F.radiusFor(spacing, factor)
    if spacing.key == "spread" then
        return spacing.radius
    end
    return math.min(spacing.radius * math.sqrt(factor), spacing.spacing * 0.3)
end

local function weightText(factor)
    if factor == 1 then
        return ""
    end
    return string.format(", %gx the crop", factor)
end

-- choice from choicesFor, spacing from F.SPACINGS (nil for cut only), factor:
-- how heavy a crop (1 = what the field gives)
function F.start(field, choice, spacing, dx, dz, factor)
    factor = factor or 1
    if F.job ~= nil then
        return false, "still dropping on " .. F.job.fieldName .. ", wait a moment"
    end
    local length = math.sqrt(dx * dx + dz * dz)
    if length < 0.001 then
        return false, "could not tell which way you are facing"
    end
    dx, dz = dx / length, dz / length

    cutField(field, choice)

    local name = fieldName(field)
    local did = choice.cut and "cut" or "cleared of old heaps"
    if choice.material == nil or spacing == nil then
        local text = string.format("%s %s", name, did)
        log("%s", text)
        return true, text
    end

    local litresPerSqm = choice.material.litresPerSqm * factor
    local litresPerMetre = litresPerSqm * spacing.spacing
    local radius = F.radiusFor(spacing, factor)
    local paths, rowCount, passes = F.rowPaths(field, spacing, dx, dz, litresPerSqm, radius)
    if #paths == 0 then
        return false, string.format("%s %s, but it is too small for rows", name, did)
    end

    local rowText = string.format("%d rows", rowCount)
    if passes > 0 then
        rowText = rowText .. " and " .. F.headlandText(passes)
    end
    if passes < F.headlandPasses(spacing) then
        rowText = rowText .. ", no room for " .. F.headlandText(F.headlandPasses(spacing))
    end
    F.job = {
        fieldName = name,
        did = did,
        paths = paths,
        pathIndex = 1,
        pointIndex = 1,
        along = 0,
        rowText = rowText,
        fillTypeIndex = choice.material.fillTypeIndex,
        material = choice.material.name,
        litresPerMetre = litresPerMetre,
        radius = radius,
        spacingText = spacing.text,
        weightText = weightText(factor),
        lineOffset = 0,
        carry = 0,
        planned = 0,
        dropped = 0
    }
    local text = string.format("%s %s, dropping %s %s (%s%s)...", name, did, choice.material.name, spacing.text, rowText,
        weightText(factor))
    log("%s, %.1f l per m of row, heap half-width %.2f m", text, litresPerMetre, radius)
    return true, text
end

-- tips one piece of path, at most PIECE_LENGTH long; false when the job is done
local function dropNextPiece(job)
    while true do
        local path = job.paths[job.pathIndex]
        if path == nil then
            return false
        end
        local a, b = path.points[job.pointIndex], path.points[job.pointIndex + 1]
        if b == nil then
            job.pathIndex = job.pathIndex + 1
            job.pointIndex = 1
            job.along = 0
            job.lineOffset = 0
        else
            local length = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
            if job.along >= length - 0.001 then
                job.pointIndex = job.pointIndex + 1
                job.along = 0
            else
                local t1 = job.along
                local t2 = math.min(t1 + F.PIECE_LENGTH, length)
                local sx, sz = a.x + (b.x - a.x) * t1 / length, a.z + (b.z - a.z) * t1 / length
                local ex, ez = a.x + (b.x - a.x) * t2 / length, a.z + (b.z - a.z) * t2 / length
                local sy = getTerrainHeightAtWorldPos(g_terrainNode, sx, 0, sz)
                local ey = getTerrainHeightAtWorldPos(g_terrainNode, ex, 0, ez)

                local perMetre = path.litresPerMetre or job.litresPerMetre
                local share = perMetre * (t2 - t1)
                job.planned = job.planned + share
                local litres = share + job.carry
                local dropped, lineOffset = DensityMapHeightUtil.tipToGroundAroundLine(nil, litres, job.fillTypeIndex,
                    sx, sy, sz, ex, ey, ez, job.radius, nil, job.lineOffset, false, nil, false)
                dropped = dropped or 0
                job.lineOffset = lineOffset or 0
                job.dropped = job.dropped + dropped
                -- what did not fit goes on along the row (thin layers drop in steps)
                job.carry = math.min(math.max(litres - dropped, 0), perMetre * F.MAX_CARRY_METRES)
                job.along = t2
                return true
            end
        end
    end
end

function F.update(dt)
    local job = F.job
    if job == nil then
        return
    end
    if g_terrainNode == nil then
        F.job = nil
        return
    end
    for _ = 1, F.CALLS_PER_FRAME do
        if not dropNextPiece(job) then
            F.finish(job)
            return
        end
    end
end

function F.finish(job)
    F.job = nil
    local text = string.format("%s %s: %s l of %s %s (%s%s)", job.fieldName, job.did,
        thousands(job.dropped), job.material, job.spacingText, job.rowText, job.weightText or "")
    if job.planned > 0 and job.dropped < job.planned * 0.9 then
        text = text .. string.format(", %d%% of the %s l planned", math.floor(100 * job.dropped / job.planned), thousands(job.planned))
    end
    log("%s", text)
    notify(text)
end

---------------------------------------------------------------------------
-- menu and console
---------------------------------------------------------------------------

local function facing()
    local dx, dz = g_localPlayer:getCurrentFacingDirection()
    return dx or 0, dz or 1
end

function F.openMenu()
    if F.job ~= nil then
        notify("Still dropping on " .. F.job.fieldName .. ", wait a moment", true)
        return
    end
    local field, err = F.findField()
    if field == nil then
        notify("Farm Dev Helper: " .. err, true)
        return
    end
    local choices, crop = F.choicesFor(F.cropOf(field))
    if #choices == 0 then
        notify("Farm Dev Helper: nothing to do on " .. fieldName(field), true)
        return
    end

    local labels = {}
    for i, choice in ipairs(choices) do
        labels[i] = choice.label
    end
    local area = field.getAreaHa ~= nil and field:getAreaHa() or nil
    local text = string.format("%s%s: %s.", fieldName(field), area ~= nil and string.format(" (%.2f ha)", area) or "",
        crop ~= nil and ("growing " .. crop) or "nothing growing")

    FarmDevHelper.choose("Cut field", text, labels, function(index)
        local choice = choices[index]
        if choice.material == nil then
            local ok, result = F.start(field, choice, nil, facing())
            notify(result, not ok)
            return
        end
        local spacingLabels = {}
        for i, spacing in ipairs(F.SPACINGS) do
            spacingLabels[i] = spacing.label
        end
        local function chooseWeight(spacing)
            local weightLabels = {}
            for i, weight in ipairs(F.WEIGHTS) do
                weightLabels[i] = weight.label
            end
            FarmDevHelper.choose("How heavy a crop?",
                "A heavier crop leaves bigger windrows: more " .. choice.material.name .. " in every row than the field would really give.",
                weightLabels, function(weightIndex)
                    F.lastWeight = weightIndex
                    local dx, dz = facing()
                    local ok, result = F.start(field, choice, spacing, dx, dz, F.WEIGHTS[weightIndex].factor)
                    notify(result, not ok)
                end, F.lastWeight)
        end
        FarmDevHelper.choose("How to leave the " .. choice.material.name,
            "Rows run the way you are facing now. Old heaps on the field are cleared first.",
            spacingLabels, function(spacingIndex)
                F.lastSpacing = spacingIndex
                local spacing = F.SPACINGS[spacingIndex]
                if spacing.key == "spread" then
                    chooseWeight(spacing)
                    return
                end
                FarmDevHelper.choose("Headland", F.HEADLAND_TEXT, F.headlandLabels(spacing), function(headlandIndex)
                    F.lastHeadland = headlandIndex
                    chooseWeight(F.withHeadland(spacing, headlandIndex - 1))
                end, F.lastHeadland)
            end, F.lastSpacing)
    end)
end

-- fdhField [grass|hay|straw|cut] [spread|10|30] [headland|h2|h3|h4] [x1.5|x2|x3]
-- (or 10h, 30h3; headland 3 and headland3 work too, and 2x)
function F.consoleCommand(...)
    local words = {}
    for i = 1, select("#", ...) do
        local word = select(i, ...)
        if word ~= nil and tostring(word) ~= "" then
            for part in string.gmatch(lower(word), "%S+") do
                table.insert(words, part)
            end
        end
    end
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return "fdhField only works in a single-player game or on the host"
    end
    local field, err = F.findField()
    if field == nil then
        return err
    end
    local choices, crop = F.choicesFor(F.cropOf(field))
    local keys = {}
    for i, choice in ipairs(choices) do
        keys[i] = choice.key
    end
    local usage = string.format("%s, %s. Usage: fdhField <%s> [spread|10|30] [headland|h2|h3|h4] [x1.5|x2|x3]", fieldName(field),
        crop ~= nil and ("growing " .. crop) or "nothing growing", table.concat(keys, "|"))
    if #words == 0 then
        return usage
    end

    local choice = nil
    for _, c in ipairs(choices) do
        if c.key == words[1] then
            choice = c
        end
    end
    if choice == nil then
        return "not on this field: " .. words[1] .. ". " .. usage
    end
    local spacing = nil
    local factor = 1
    if choice.material ~= nil then
        local key, passes = nil, nil
        local i = 2
        while i <= #words do
            local word = words[i]
            local weight = string.match(word, "^x(%d*%.?%d+)$") or string.match(word, "^(%d*%.?%d+)x$")
            local rows, headland = F.headlandWord(word)
            if weight ~= nil then
                factor = tonumber(weight)
            elseif headland ~= nil then
                passes = headland
                key = rows or key
                -- "headland 3": how many passes, as a word of its own
                if (word == "headland" or word == "h") and string.match(words[i + 1] or "", "^%d$") then
                    passes = tonumber(words[i + 1])
                    i = i + 1
                end
            else
                key = word
            end
            i = i + 1
        end
        key = key or "spread"
        for _, s in ipairs(F.SPACINGS) do
            if s.key == key then
                spacing = s
            end
        end
        if spacing == nil then
            return "spacing must be spread, 10 or 30. " .. usage
        end
        if passes ~= nil and spacing.key == "spread" then
            return "headland rows go with rows every 10 or 30 ft, not spread. " .. usage
        end
        if passes ~= nil and (passes < 1 or passes > F.MAX_HEADLAND) then
            return string.format("headland rows are 1 to %d. %s", F.MAX_HEADLAND, usage)
        end
        spacing = F.withHeadland(spacing, passes)
        if factor == nil or factor < F.MIN_WEIGHT or factor > F.MAX_WEIGHT then
            return string.format("a heavier crop is x%g to x%g. %s", F.MIN_WEIGHT, F.MAX_WEIGHT, usage)
        end
    end
    local dx, dz = facing()
    local _, result = F.start(field, choice, spacing, dx, dz, factor)
    return result
end

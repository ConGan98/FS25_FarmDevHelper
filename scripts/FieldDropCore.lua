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
--   * a headland row (10 ft and 30 ft rows) follows the field edge half a
--     spacing in, and the rows across stop a whole spacing in from the edge.
--     The headland row carries the strip between the edge and the rows (all
--     of a field too narrow for rows inside it).
--   * the same rows are where BaleStackCore leaves a field's bales.

FieldDropCore = {}
local F = FieldDropCore

-- spacing: metres between rows; radius: half the width of one row's heap.
-- headland: one more row round the outside, as if the edge were mowed first.
-- It carries a strip one spacing wide, so it runs half a spacing in from the
-- edge, and the rows across the field stop a whole spacing short of the edge.
F.SPACINGS = {
    {key = "spread", label = "Spread over the whole field", spacing = 1.5, radius = 0.75, text = "spread over the field"},
    {key = "10", label = "Rows every 10 ft (3.05 m)", spacing = 3.048, radius = 0.45, text = "in rows every 10 ft"},
    {key = "10h", label = "Rows every 10 ft, and a headland row round the outside", spacing = 3.048, radius = 0.45,
        headland = true, text = "in rows every 10 ft and a headland row"},
    {key = "30", label = "Rows every 30 ft (9.14 m)", spacing = 9.144, radius = 0.6, text = "in rows every 30 ft"},
    {key = "30h", label = "Rows every 30 ft, and a headland row round the outside", spacing = 9.144, radius = 0.6,
        headland = true, text = "in rows every 30 ft and a headland row"}
}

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

F.HEADLAND = 1.5          -- m the rows stop short of the field edge
F.PIECE_LENGTH = 4.0      -- m of row per tip call
F.CALLS_PER_FRAME = 200   -- tip calls per frame
F.SAMPLES = 9             -- crop samples per side of the field's bounding box
F.MAX_CARRY_METRES = 20   -- undropped litres carried along a row, in metres of row

F.job = nil
F.lastSpacing = 5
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
    if windrow ~= nil then
        local litres = fruit.windrowLiterPerSqm or fruit.literPerSqm or 0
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
-- the field outline and stopped `margin` short of it
function F.makeRows(points, dx, dz, spacing, margin)
    local px, pz = -dz, dx -- across the rows
    local minP, maxP = math.huge, -math.huge
    for _, p in ipairs(points) do
        local s = p.x * px + p.z * pz
        minP, maxP = math.min(minP, s), math.max(maxP, s)
    end
    local usable = maxP - minP - 2 * margin
    if usable < 0 then
        return {}
    end
    local count = math.floor(usable / spacing) + 1
    local first = (minP + maxP) * 0.5 - (count - 1) * spacing * 0.5

    local rows = {}
    local n = #points
    for r = 0, count - 1 do
        local o = first + r * spacing
        local ts = {}
        for i = 1, n do
            local a, b = points[i], points[i % n + 1]
            local sa = a.x * px + a.z * pz - o
            local sb = b.x * px + b.z * pz - o
            if (sa < 0) ~= (sb < 0) then
                local f = sa / (sa - sb)
                local x = a.x + (b.x - a.x) * f
                local z = a.z + (b.z - a.z) * f
                table.insert(ts, x * dx + z * dz)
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
-- at the end), or nil when the field is too small or narrow for it
function F.insetPolygon(points, d)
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
    local side = area2 > 0 and 1 or -1 -- which side of each edge is inside

    local out = {}
    for i = 1, n do
        local p0, p1, p2 = pts[(i - 2) % n + 1], pts[i], pts[i % n + 1]
        local l1 = math.sqrt((p1.x - p0.x) ^ 2 + (p1.z - p0.z) ^ 2)
        local l2 = math.sqrt((p2.x - p1.x) ^ 2 + (p2.z - p1.z) ^ 2)
        local e1x, e1z = (p1.x - p0.x) / l1, (p1.z - p0.z) / l1
        local e2x, e2z = (p2.x - p1.x) / l2, (p2.z - p1.z) / l2
        -- this corner on each edge, moved inwards
        local ax, az = p1.x - e1z * side * d, p1.z + e1x * side * d
        local bx, bz = p1.x - e2z * side * d, p1.z + e2x * side * d
        local cross = e1x * e2z - e1z * e2x
        if math.abs(cross) < 1e-4 then
            table.insert(out, {x = (ax + bx) * 0.5, z = (az + bz) * 0.5})
        else
            -- where the two moved edges meet
            local s = ((bx - ax) * e2z - (bz - az) * e2x) / cross
            local qx, qz = ax + s * e1x, az + s * e1z
            -- a sharp point of the field keeps the meeting point: it is inside,
            -- however far in. A sharp notch into the field (an inside corner)
            -- is cut off instead of running far past it.
            local notch = cross * side < 0
            if notch and (qx - p1.x) ^ 2 + (qz - p1.z) ^ 2 > (4 * d) ^ 2 then
                table.insert(out, {x = ax, z = az})
                table.insert(out, {x = bx, z = bz})
            else
                table.insert(out, {x = qx, z = qz})
            end
        end
    end

    local inset2 = signedArea2(out)
    if inset2 * area2 <= 0 or math.abs(inset2) < math.abs(area2) * 0.05 then
        return nil
    end
    table.insert(out, {x = out[1].x, z = out[1].z})
    return out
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

-- the rows (and headland row) a field is raked into, running along (dx, dz):
-- paths of points, each with the litres per metre of row it carries. Also how
-- many rows across, and whether there is a headland row. radius: the heap's
-- half-width (spacing.radius when nil).
function F.rowPaths(field, spacing, dx, dz, litresPerSqm, radius)
    radius = radius or spacing.radius
    local name = fieldName(field)
    local outline = polygonOf(field)
    local litresPerMetre = litresPerSqm * spacing.spacing
    local paths = {}

    -- the headland row first, as the edge is mowed first
    local headland = nil
    if spacing.headland then
        headland = F.insetPolygon(outline, spacing.spacing * 0.5)
        if headland ~= nil then
            table.insert(paths, {points = headland, headland = true, litresPerMetre = litresPerMetre})
        else
            log("%s is too narrow for a headland row", name)
        end
    end

    -- with a headland the rows stop where its strip starts: clipped to the
    -- outline moved in a whole spacing (square to every edge, however the rows
    -- cross it). Without one, clipped to the outline moved in a heap's
    -- half-width, so a row beside an edge it runs along stays on the field,
    -- and stopped the rest of F.HEADLAND short of the edges they cross.
    local rowOutline, margin = outline, F.HEADLAND
    if headland ~= nil then
        local inner = F.insetPolygon(outline, spacing.spacing)
        if inner ~= nil then
            table.remove(inner) -- the repeated first point
            rowOutline, margin = inner, 0.25
        else
            rowOutline = nil -- too narrow for rows: the headland row takes it all
        end
        -- the headland row carries the strip between the edge and the rows
        local strip = math.abs(signedArea2(outline)) * 0.5
        if inner ~= nil then
            strip = strip - math.abs(signedArea2(inner)) * 0.5
        end
        local loop = pathLength(headland)
        if loop > 0 then
            paths[1].litresPerMetre = math.max(strip, 0) * litresPerSqm / loop
        end
    else
        local inner = F.insetPolygon(outline, radius)
        if inner ~= nil then
            table.remove(inner)
            rowOutline, margin = inner, math.max(F.HEADLAND - radius, 0.25)
        end
    end
    local rows = rowOutline ~= nil and F.makeRows(rowOutline, dx, dz, spacing.spacing, margin) or {}
    for _, row in ipairs(rows) do
        table.insert(paths, {litresPerMetre = litresPerMetre, points = {
            {x = row.o * -dz + row.t1 * dx, z = row.o * dx + row.t1 * dz},
            {x = row.o * -dz + row.t2 * dx, z = row.o * dx + row.t2 * dz}
        }})
    end
    return paths, #rows, headland ~= nil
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
    local paths, rowCount, hasHeadland = F.rowPaths(field, spacing, dx, dz, litresPerSqm, radius)
    if #paths == 0 then
        return false, string.format("%s %s, but it is too small for rows", name, did)
    end

    local rowText = string.format("%d rows%s", rowCount, hasHeadland and " and a headland row" or "")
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
        FarmDevHelper.choose("How to leave the " .. choice.material.name,
            "Rows run the way you are facing now. Old heaps on the field are cleared first.",
            spacingLabels, function(spacingIndex)
                F.lastSpacing = spacingIndex
                local weightLabels = {}
                for i, weight in ipairs(F.WEIGHTS) do
                    weightLabels[i] = weight.label
                end
                FarmDevHelper.choose("How heavy a crop?",
                    "A heavier crop leaves bigger windrows: more " .. choice.material.name .. " in every row than the field would really give.",
                    weightLabels, function(weightIndex)
                        F.lastWeight = weightIndex
                        local dx, dz = facing()
                        local ok, result = F.start(field, choice, F.SPACINGS[spacingIndex], dx, dz,
                            F.WEIGHTS[weightIndex].factor)
                        notify(result, not ok)
                    end, F.lastWeight)
            end, F.lastSpacing)
    end)
end

-- fdhField [grass|hay|straw|cut] [spread|10|30] [headland] [x1.5|x2|x3]   (or 10h, 30h; 2x works too)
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
    local usage = string.format("%s, %s. Usage: fdhField <%s> [spread|10|30] [headland] [x1.5|x2|x3]", fieldName(field),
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
        local key, headland = nil, false
        for i = 2, #words do
            local word = words[i]
            local weight = string.match(word, "^x(%d*%.?%d+)$") or string.match(word, "^(%d*%.?%d+)x$")
            if weight ~= nil then
                factor = tonumber(weight)
            elseif word == "headland" or word == "h" then
                headland = true
            else
                key = word
            end
        end
        key = key or "spread"
        if headland and (key == "10" or key == "30") then
            key = key .. "h"
        end
        for _, s in ipairs(F.SPACINGS) do
            if s.key == key then
                spacing = s
            end
        end
        if spacing == nil then
            return "spacing must be spread, 10, 30, 10h or 30h. " .. usage
        end
        if factor == nil or factor < F.MIN_WEIGHT or factor > F.MAX_WEIGHT then
            return string.format("a heavier crop is x%g to x%g. %s", F.MIN_WEIGHT, F.MAX_WEIGHT, usage)
        end
    end
    local dx, dz = facing()
    local _, result = F.start(field, choice, spacing, dx, dz, factor)
    return result
end

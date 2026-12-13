-- BaleStackCore.lua
-- The menu's bale page and the fdhBales console command: bring in a stack of
-- full bales (silage, grass, hay or straw; any round or square size the game
-- or a bale mod has) and set it down just in front of you.
--
--   * bales are made the way the game's own gsBaleAdd command makes them
--     (Bale.new, loadFromConfigXML, setFillType full, wrapping, owner, register);
--   * silage bales come wrapped, the way a wrapped grass bale ends up once it
--     has fermented, in black wrap: the colour of the game's RaniPlast Black
--     roll, set with Bale:setColor the way a bale wrapper does (it is saved
--     with the bale);
--   * square bales lie flat, long side away from you, up to their stack height
--     (3 for the game's bales);
--   * round bales lie on their sides, round faces towards you, in a pyramid:
--     a bottom row touching side by side and the next row sitting in the
--     hollows between them, one bale fewer. Longer stacks get more pyramids
--     behind the first, end to end. A round bale's round axis is its local z
--     (the game's object storage turns one 90 degrees about x to stand it up);
--   * a few bales a frame, bottom layer first, with a short pause before each
--     layer so the one below has settled;
--   * near a stack of the same bales brought in this session, new bales can
--     go on that stack instead: into its free places, then more pyramids or
--     rows behind it, the same shape;
--   * the last bales brought in can be taken away again (the last 20 lots,
--     this session only: a save reloads bales as new objects);
--   * "Bale this field" cuts the field you stand in and leaves its bales where
--     a baler following its rows (FieldDropCore's rows) drops them: one each
--     time it has picked up a bale's worth (the bale's capacity for that fill
--     type), round bales with their round faces to the sides, square bales
--     along the row. A bale moves along its row to miss bales, vehicles, the
--     player and the field edge;
--   * no bale is put down on another bale already there, whoever made it (the
--     game keeps every bale in its bale limit list).

BaleStackCore = {}
local B = BaleStackCore

B.MATERIALS = {
    -- windrow: what a baler picks up to make them
    {key = "silage", label = "Silage (black wrap)", name = "silage", fillType = "SILAGE", wrap = 1,
        windrow = "GRASS_WINDROW", fieldLabel = "silage bales (black wrap)"},
    {key = "grass", label = "Grass", name = "grass", fillType = "GRASS_WINDROW", wrap = 0,
        windrow = "GRASS_WINDROW", fieldLabel = "grass bales (to wrap yourself)"},
    {key = "hay", label = "Hay", name = "hay", fillType = "DRYGRASS_WINDROW", wrap = 0,
        windrow = "DRYGRASS_WINDROW", fieldLabel = "hay bales"},
    {key = "straw", label = "Straw", name = "straw", fillType = "STRAW", wrap = 0,
        windrow = "STRAW", fieldLabel = "straw bales"}
}
B.COUNTS = {1, 2, 4, 6, 8, 12, 16, 24, 32, 48}
-- wrap colour of wrapped bales: RANI_PLAST_BLACK in
-- data/objects/consumables/baleWrap/raniPlast/raniPlast.xml
B.WRAP_COLOR = {0.05, 0.05, 0.05}

B.GAP = 0.04         -- m between square bales, and between pyramids
B.ROUND_GAP = 0.02   -- m between round bales side by side in a pyramid
B.LIFT = 0.05        -- m each layer starts above where it will rest
B.DISTANCE = 2.5     -- m from you to the near side of the stack
B.PER_FRAME = 3      -- bales made per frame
B.LAYER_PAUSE = 400  -- ms before each layer after the first
B.ROUND_LAYERS = 2   -- rows in a round bale pyramid (the one in the photo)
B.ROUND_ACROSS = 10  -- most bales side by side in a pyramid's bottom row
B.ADD_REACH = 25     -- m from a stack's nearest bale within which bales can go on it
B.HISTORY = 20       -- lots of bales remembered for taking away again
B.FIELD_MAX = 400    -- most bales left on one field
B.FIELD_SLIDE = 6    -- m a field's bale may move along its row to miss something in the way
B.PLAYER_CLEAR = 1.0 -- m round the player kept free of a field's bales

B.job = nil
B.stacks = {}        -- stacks brought in this session
B.history = {}       -- each lot brought in, newest last: {stack, bales, text, time, adding}
B.last = {material = 1, size = {}, count = 6, fieldMaterial = 1, fieldSpacing = 2, fieldHeadland = 2}

local function log(fmt, ...)
    FarmDevHelper.log("bales: " .. fmt, ...)
end

local function notify(text, isError)
    FarmDevHelper.notify(text, isError)
end

---------------------------------------------------------------------------
-- which bales exist
---------------------------------------------------------------------------

local function sizeLabel(bale)
    local label
    if bale.isRoundbale then
        label = string.format("Round, %.2f m across, %.2f m wide", bale.diameter, bale.width)
    else
        label = string.format("Square, %.2f x %.2f x %.2f m", bale.width, bale.height, bale.length)
    end
    if bale.customEnvironment ~= nil then
        label = label .. " (" .. tostring(bale.customEnvironment) .. ")"
    end
    return label
end

-- the bale types that hold this fill type: round first, then square, small to big
function B.balesFor(fillTypeIndex)
    local list = {}
    if g_baleManager == nil or fillTypeIndex == nil then
        return list
    end
    for _, bale in ipairs(g_baleManager.bales or {}) do
        if bale.isAvailable ~= false and bale.xmlFilename ~= nil then
            for _, fillType in ipairs(bale.fillTypes or {}) do
                if fillType.fillTypeIndex == fillTypeIndex then
                    table.insert(list, bale)
                    break
                end
            end
        end
    end
    table.sort(list, function(a, b)
        if a.isRoundbale ~= b.isRoundbale then
            return a.isRoundbale
        end
        if a.isRoundbale then
            if a.diameter ~= b.diameter then
                return a.diameter < b.diameter
            end
            return a.width < b.width
        end
        local va, vb = a.width * a.height * a.length, b.width * b.height * b.length
        if va ~= vb then
            return va < vb
        end
        return a.xmlFilename < b.xmlFilename
    end)
    return list
end

---------------------------------------------------------------------------
-- the stack: a fixed grid of slots, so more bales can go on it later
---------------------------------------------------------------------------
-- A stack is made of units side by side away from the player: pyramids of
-- round bales, or rows of square bale columns. Each unit has layers, and
-- each layer has places across. A new stack fills them layer by layer over
-- all its units, the way the first version laid them; bales added later go
-- into the free places of the units there (bottom first), then into new
-- units behind, the same shape.

local function groundUnder(x, z, halfAcross, halfAlong, rx, rz, fx, fz)
    local top = -math.huge
    for _, c in ipairs({{0, 0}, {1, 1}, {1, -1}, {-1, 1}, {-1, -1}}) do
        local sx = x + rx * halfAcross * c[1] + fx * halfAlong * c[2]
        local sz = z + rz * halfAcross * c[1] + fz * halfAlong * c[2]
        top = math.max(top, getTerrainHeightAtWorldPos(g_terrainNode, sx, 0, sz))
    end
    return top
end

-- how many bales a pyramid with `across` in its bottom row holds
local function pyramidHolds(across, layers)
    local total = 0
    for layer = 0, layers - 1 do
        total = total + math.max(across - layer, 0)
    end
    return total
end

-- a stack's shape for `count` bales in front of the player at (px, pz), facing (fx, fz)
local function newStack(bale, count, px, pz, fx, fz)
    local s = {
        xmlFilename = bale.xmlFilename,
        isRound = bale.isRoundbale and true or false,
        px = px, pz = pz, fx = fx, fz = fz,
        rx = fz, rz = -fx, -- sideways
        yaw = MathUtil.getYRotationFromDirection(fx, fz), -- local z (a round bale's round axis) points away
        slots = {},  -- place key -> the bale put there
        ground = {}, -- ground under each unit (or column), worked out once
        made = 0     -- bales made into it over its life
    }
    if s.isRound then
        -- on their sides, round faces towards the player; each upper bale sits
        -- in the hollow between the two below it, touching both. As few
        -- pyramids as fit, then as narrow as they can be.
        s.d, s.length = bale.diameter, bale.width
        s.layers = math.max(1, math.min(bale.maxStackHeight or B.ROUND_LAYERS, B.ROUND_LAYERS))
        local pyramids = 1
        while pyramidHolds(B.ROUND_ACROSS, s.layers) * pyramids < count do
            pyramids = pyramids + 1
        end
        local across = 1
        while pyramidHolds(across, s.layers) * pyramids < count do
            across = across + 1
        end
        s.across, s.units = across, pyramids
        s.step = s.d + B.ROUND_GAP
        s.rise = math.sqrt(math.max(s.d * s.d - (s.step * 0.5) ^ 2, 0)) -- centre to centre, one layer up
        s.reach = s.d * 0.6
    else
        -- flat, long side (local z) away from the player, in columns up to
        -- the bale's stack height, a roughly square footprint
        s.w, s.h, s.l = bale.width, bale.height, bale.length
        s.layers = math.max(1, bale.maxStackHeight or 3)
        local layers = math.min(s.layers, count)
        local perLayer = math.ceil(count / layers)
        local cols = math.max(1, math.ceil(math.sqrt(perLayer * s.l / s.w)))
        cols = math.min(cols, perLayer)
        s.across, s.units = cols, math.ceil(perLayer / cols)
        s.reach = math.min(s.w, s.h, s.l) * 0.6
    end
    return s
end

-- places across in one layer of a unit
local function placesIn(s, layer)
    if s.isRound then
        return s.across - layer
    end
    return s.across
end

local function placeKey(unit, layer, j)
    return unit .. ":" .. layer .. ":" .. j
end

-- where the bale in place (unit, layer, j) goes, as a spot for makeBale
local function placeSpot(s, unit, layer, j)
    local x, y, z
    if s.isRound then
        local base = s.ground[unit]
        if base == nil then
            -- every pyramid sits on one level: the highest ground under its bottom row
            local ahead = B.DISTANCE + s.length * 0.5 + unit * (s.length + B.GAP)
            local ground = -math.huge
            for k = 0, s.across - 1 do
                local sideways = (k - (s.across - 1) * 0.5) * s.step
                ground = math.max(ground, groundUnder(s.px + s.fx * ahead + s.rx * sideways, s.pz + s.fz * ahead + s.rz * sideways,
                    s.d * 0.5, s.length * 0.5, s.rx, s.rz, s.fx, s.fz))
            end
            base = {ahead = ahead, ground = ground}
            s.ground[unit] = base
        end
        local sideways = (j - (placesIn(s, layer) - 1) * 0.5) * s.step
        x = s.px + s.fx * base.ahead + s.rx * sideways
        z = s.pz + s.fz * base.ahead + s.rz * sideways
        y = base.ground + B.LIFT * (layer + 1) + s.d * 0.5 + layer * s.rise
    else
        -- one ground height per column, under every layer of it
        local key = unit .. ":" .. j
        local column = s.ground[key]
        if column == nil then
            local sideways = (j - (s.across - 1) * 0.5) * (s.w + B.GAP)
            local ahead = B.DISTANCE + s.l * 0.5 + unit * (s.l + B.GAP)
            local cx = s.px + s.fx * ahead + s.rx * sideways
            local cz = s.pz + s.fz * ahead + s.rz * sideways
            column = {x = cx, z = cz, ground = groundUnder(cx, cz, s.w * 0.5, s.l * 0.5, s.rx, s.rz, s.fx, s.fz)}
            s.ground[key] = column
        end
        x, z = column.x, column.z
        y = column.ground + B.LIFT + layer * (s.h + B.GAP) + s.h * 0.5
    end
    return {x = x, y = y, z = z, rx = 0, ry = s.yaw, rz = 0, layer = layer,
        key = placeKey(unit, layer, j), unit = unit, j = j}
end

-- the places a bale in (unit, layer, j) rests on
local function supportsOf(s, unit, layer, j)
    if layer == 0 then
        return {}
    end
    if s.isRound then
        return {placeKey(unit, layer - 1, j), placeKey(unit, layer - 1, j + 1)}
    end
    return {placeKey(unit, layer - 1, j)}
end

local function balePosition(bale)
    if bale == nil or bale.isDeleted or bale.nodeId == nil or bale.nodeId == 0 then
        return nil
    end
    return getWorldTranslation(bale.nodeId)
end

-- is a bale of this stack lying in this place (it may have been moved off it)
local function placeTaken(s, spot)
    for _, bale in pairs(s.slots) do
        local x, y, z = balePosition(bale)
        if x ~= nil and (x - spot.x) ^ 2 + (y - spot.y) ^ 2 + (z - spot.z) ^ 2 < s.reach * s.reach then
            return true
        end
    end
    return false
end

-- how many of the stack's bales are still in their places, and how near the
-- nearest of them is to (px, pz)
local function stackState(s, px, pz)
    local count, nearest = 0, math.huge
    for key, bale in pairs(s.slots) do
        local x, y, z = balePosition(bale)
        if x ~= nil then
            local unit, layer, j = string.match(key, "^(%d+):(%d+):(%d+)$")
            local spot = placeSpot(s, tonumber(unit), tonumber(layer), tonumber(j))
            if (x - spot.x) ^ 2 + (y - spot.y) ^ 2 + (z - spot.z) ^ 2 < s.reach * s.reach then
                count = count + 1
                if px ~= nil then
                    nearest = math.min(nearest, math.sqrt((x - px) ^ 2 + (z - pz) ^ 2))
                end
            end
        end
    end
    return count, nearest
end

-- spots for a new stack of `count`: layer by layer over all its units
local function firstSpots(s, count)
    local spots = {}
    for layer = 0, s.layers - 1 do
        for unit = 0, s.units - 1 do
            for j = 0, placesIn(s, layer) - 1 do
                if #spots < count then
                    table.insert(spots, placeSpot(s, unit, layer, j))
                end
            end
        end
    end
    return spots
end

-- spots for `count` more bales on a stack: free places of the units there,
-- bottom first, then new units behind
local function moreSpots(s, count)
    local spots = {}
    local planned = {}
    local function filled(key, spot)
        if planned[key] then
            return true
        end
        local bale = s.slots[key]
        if bale ~= nil then
            local x, y, z = balePosition(bale)
            if x ~= nil and (x - spot.x) ^ 2 + (y - spot.y) ^ 2 + (z - spot.z) ^ 2 < s.reach * s.reach then
                return true
            end
        end
        return false
    end
    local unit = 0
    while #spots < count and unit < s.units + count do
        for layer = 0, s.layers - 1 do
            for j = 0, placesIn(s, layer) - 1 do
                if #spots < count then
                    local spot = placeSpot(s, unit, layer, j)
                    if not filled(spot.key, spot) and not placeTaken(s, spot) then
                        local resting = true
                        for _, below in ipairs(supportsOf(s, unit, layer, j)) do
                            local bu, bl, bj = string.match(below, "^(%d+):(%d+):(%d+)$")
                            if not filled(below, placeSpot(s, tonumber(bu), tonumber(bl), tonumber(bj))) then
                                resting = false
                            end
                        end
                        if resting then
                            planned[spot.key] = true
                            table.insert(spots, spot)
                        end
                    end
                end
            end
        end
        unit = unit + 1
    end
    return spots
end

local function shapeText(s, spots)
    local units, high = 0, 0
    for _, spot in ipairs(spots) do
        units = math.max(units, spot.unit + 1)
        high = math.max(high, spot.layer + 1)
    end
    if s.isRound then
        return string.format("%d pyramid(s), %d in the bottom row, %d high", units, s.across, high)
    end
    return string.format("%d layer(s) of %d across x %d deep", high, s.across, units)
end

-- positions for `count` bales in a new stack in front of the player, bottom layer first
function B.layout(bale, count, px, pz, fx, fz)
    local s = newStack(bale, count, px, pz, fx, fz)
    local spots = firstSpots(s, count)
    return spots, shapeText(s, spots)
end

-- the nearest stack of these bales brought in this session that you are near
-- (within ADD_REACH m of one of its bales), and how many bales it has
function B.findStack(bale, material, px, pz)
    local best, bestCount, bestDistance = nil, 0, B.ADD_REACH
    for i = #B.stacks, 1, -1 do
        local s = B.stacks[i]
        local count, nearest = stackState(s, px, pz)
        if count == 0 then
            table.remove(B.stacks, i) -- taken away or moved: nothing to add to
        elseif s.xmlFilename == bale.xmlFilename and s.materialKey == material.key and nearest <= bestDistance then
            best, bestCount, bestDistance = s, count, nearest
        end
    end
    return best, bestCount, bestDistance
end

---------------------------------------------------------------------------
-- making bales, and taking them away again
---------------------------------------------------------------------------

local function makeBale(xmlFilename, fillTypeIndex, wrap, spot, farmId)
    local bale = Bale.new(g_currentMission:getIsServer(), g_currentMission:getIsClient())
    if bale:loadFromConfigXML(xmlFilename, spot.x, spot.y, spot.z, spot.rx, spot.ry, spot.rz) then
        bale:setFillType(fillTypeIndex, true)
        bale:setWrappingState(wrap)
        if wrap > 0 and bale.setColor ~= nil then
            bale:setColor(B.WRAP_COLOR[1], B.WRAP_COLOR[2], B.WRAP_COLOR[3])
        end
        bale:setOwnerFarmId(farmId, true)
        bale:register()
        return bale
    end
    return nil
end

-- every bale in the game: the game keeps them all in its bale limit list
local function allBales()
    local slotSystem = g_currentMission ~= nil and g_currentMission.slotSystem or nil
    local limits = slotSystem ~= nil and slotSystem.objectLimits or nil
    local entry = limits ~= nil and SlotSystem ~= nil and limits[SlotSystem.LIMITED_OBJECT_BALE] or nil
    return entry ~= nil and entry.objects or {}
end

-- can the game take this many more bales (consoles have a bale limit)
local function roomFor(count)
    local slotSystem = g_currentMission.slotSystem
    if slotSystem == nil or slotSystem.getCanAddLimitedObjects == nil or SlotSystem == nil then
        return true
    end
    return slotSystem:getCanAddLimitedObjects(SlotSystem.LIMITED_OBJECT_BALE, count)
end

local function ownerFarm()
    local farmId = g_currentMission:getFarmId()
    if farmId == nil or farmId == FarmManager.SPECTATOR_FARM_ID then
        farmId = 1
    end
    return farmId
end

-- the longest side on the ground of a stack's bales, or of a bale
local function sizeOf(s)
    if s.isRound ~= nil then
        return s.isRound and math.max(s.d, s.length) or math.max(s.w, s.l)
    end
    local size
    if s.isRoundbale then
        size = math.max(s.diameter or 0, s.width or 0)
    else
        size = math.max(s.width or 0, s.length or 0)
    end
    return size > 0 and size or 2
end

-- would these spots land on bales already there (other than the stack's own,
-- which may have been moved about), whoever made them
local function landsOnOthers(stack, spots)
    local own = {}
    for _, bale in pairs(stack.slots) do
        own[bale] = true
    end
    for _, other in pairs(allBales()) do
        if not own[other] then
            local x, _, z = balePosition(other)
            if x ~= nil then
                local reach = 0.45 * (sizeOf(stack) + sizeOf(other))
                for _, spot in ipairs(spots) do
                    if (spot.x - x) ^ 2 + (spot.z - z) ^ 2 < reach * reach then
                        return true
                    end
                end
            end
        end
    end
    return false
end

local function balesText(count, bale, material)
    return string.format("%d %s %s bale%s", count, bale.isRoundbale and "round" or "square",
        material.name, count == 1 and "" or "s")
end

-- material from B.MATERIALS, bale from B.balesFor; stack from B.findStack to
-- add to it, nil for a new stack in front of the player
function B.start(material, bale, count, stack)
    if B.job ~= nil then
        return false, "still bringing in bales, wait a moment"
    end
    if g_localPlayer == nil or g_terrainNode == nil then
        return false, "no player yet"
    end
    local fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(material.fillType)
    if fillTypeIndex == nil then
        return false, "this game has no " .. material.fillType .. " fill type"
    end
    local px, _, pz = g_localPlayer:getPosition()
    if px == nil then
        return false, "could not tell where you are"
    end

    local spots
    if stack == nil then
        -- in a vehicle the player's position is the vehicle's middle, so the
        -- stack would land in its bonnet
        if g_localPlayer.getIsInVehicle ~= nil and g_localPlayer:getIsInVehicle() then
            return false, "get out of the vehicle first: the stack goes down just in front of you"
        end
        local fx, fz = g_localPlayer:getCurrentFacingDirection()
        local length = math.sqrt((fx or 0) ^ 2 + (fz or 0) ^ 2)
        if length < 0.001 then
            return false, "could not tell where you are facing"
        end
        stack = newStack(bale, count, px, pz, fx / length, fz / length)
        stack.materialKey = material.key
        spots = firstSpots(stack, count)
    else
        spots = moreSpots(stack, count)
    end
    if #spots == 0 then
        return false, "no room for more bales on that stack"
    end
    -- not on top of the player (bales added go behind a stack, where you may stand)
    local clear = 0.8 + 0.5 * (stack.isRound and math.max(stack.d, stack.length) or math.max(stack.w, stack.l))
    for _, spot in ipairs(spots) do
        if (spot.x - px) ^ 2 + (spot.z - pz) ^ 2 < clear * clear then
            return false, "stand clear of where the bales go first"
        end
    end
    if landsOnOthers(stack, spots) then
        if stack.made > 0 then
            return false, "no room behind that stack: other bales are in the way"
        end
        return false, "that would land on bales already there: face some clear ground"
    end
    if not roomFor(#spots) then
        return false, "the game's bale limit is reached"
    end

    local adding = stack.made > 0
    if not adding then
        table.insert(B.stacks, stack)
    end
    local batch = {stack = stack, bales = {}, text = balesText(#spots, bale, material),
        time = g_currentMission.time or 0, adding = adding}
    table.insert(B.history, batch)
    while #B.history > B.HISTORY do
        table.remove(B.history, 1)
    end
    B.job = {
        xmlFilename = bale.xmlFilename,
        fillTypeIndex = fillTypeIndex,
        wrap = material.wrap,
        farmId = ownerFarm(),
        stack = stack,
        batch = batch,
        spots = spots,
        index = 1,
        made = 0,
        lastLayer = spots[1].layer,
        pause = 0,
        text = batch.text
    }
    log("%s (%s): %s, %s%s", batch.text, sizeLabel(bale), shapeText(stack, spots), bale.xmlFilename,
        adding and ", added to a stack" or "")
    if adding then
        return true, "Adding " .. batch.text .. " to your stack..."
    end
    return true, "Bringing in " .. batch.text .. "..."
end

---------------------------------------------------------------------------
-- bales left on a field, where a baler following the rows drops them
---------------------------------------------------------------------------

local function unit(dx, dz)
    local length = math.sqrt((dx or 0) ^ 2 + (dz or 0) ^ 2)
    if length < 0.001 then
        return nil
    end
    return dx / length, dz / length
end

-- the bales a field can give: {label, cut, litresPerSqm, material (from
-- B.MATERIALS), fieldChoice (the FieldDropCore choice that cuts it)}
function B.fieldChoices(fruitIndex)
    local list = {}
    local choices, crop = FieldDropCore.choicesFor(fruitIndex)
    for _, choice in ipairs(choices) do
        if choice.material ~= nil then
            for _, material in ipairs(B.MATERIALS) do
                local windrow = g_fillTypeManager:getFillTypeIndexByName(material.windrow)
                local fillType = g_fillTypeManager:getFillTypeIndexByName(material.fillType)
                if windrow ~= nil and windrow == choice.material.fillTypeIndex and #B.balesFor(fillType) > 0 then
                    local label
                    if choice.cut then
                        label = string.format("Cut the %s, leave %s", crop, material.fieldLabel)
                    else
                        label = string.format("Leave %s (nothing growing to cut)", material.fieldLabel)
                    end
                    table.insert(list, {label = label, cut = choice.cut, litresPerSqm = choice.material.litresPerSqm,
                        material = material, fieldChoice = choice})
                end
            end
        end
    end
    return list, crop
end

-- litres of this material the bale holds
function B.capacityOf(bale, material)
    local fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(material.fillType)
    for _, fillType in ipairs(bale.fillTypes or {}) do
        if fillType.fillTypeIndex == fillTypeIndex then
            return fillType.capacity or 0
        end
    end
    return 0
end

-- where a baler following these paths drops its bales: each time it has
-- picked up a bale's worth. It goes on from one row into the next, driving
-- the rows up and back in turn, and drops the last bale where it stops if it
-- is at least half full. Spots are {x, z, dx, dz}, (dx, dz) the way the baler
-- was going. Stops counting once there are more than FIELD_MAX.
function B.fieldSpots(paths, capacity)
    local spots = {}
    if capacity <= 0 then
        return spots
    end
    local have = 0 -- litres in the bale chamber
    local last = nil
    local row = 0
    for _, path in ipairs(paths) do
        local points = path.points
        if not path.headland then
            row = path.row or (row + 1) -- the bits of a row cut by a neck go the same way
            if row % 2 == 0 then
                local back = {}
                for k = #points, 1, -1 do
                    table.insert(back, points[k])
                end
                points = back
            end
        end
        local perMetre = path.litresPerMetre or 0
        for k = 1, #points - 1 do
            local a, b = points[k], points[k + 1]
            local length = math.sqrt((b.x - a.x) ^ 2 + (b.z - a.z) ^ 2)
            if length > 0.001 and perMetre > 0 then
                local dx, dz = (b.x - a.x) / length, (b.z - a.z) / length
                local t = 0
                while true do
                    local need = (capacity - have) / perMetre
                    if t + need > length then
                        have = have + (length - t) * perMetre
                        break
                    end
                    t = t + need
                    have = 0
                    table.insert(spots, {x = a.x + dx * t, z = a.z + dz * t, dx = dx, dz = dz})
                    if #spots > B.FIELD_MAX then
                        return spots
                    end
                end
                last = {x = b.x, z = b.z, dx = dx, dz = dz}
            end
        end
    end
    if last ~= nil and have >= capacity * 0.5 then
        table.insert(spots, last)
    end
    return spots
end

-- half a bale's length along the row and half its width across, lying as a
-- baler drops it: round faces to the sides, a square bale's long side along
-- the row
local function rowFootprint(bale)
    if bale.isRoundbale then
        return bale.diameter * 0.5, bale.width * 0.5
    end
    return bale.length * 0.5, bale.width * 0.5
end

-- half the diagonal of a bale lying there, whichever way it lies
local function reachOf(bale)
    local a, b
    if bale.isRoundbale then
        a, b = bale.diameter or 0, bale.width or 0
    else
        a, b = bale.width or 0, bale.length or 0
    end
    local r = 0.5 * math.sqrt(a * a + b * b)
    return r > 0 and r or 1.4
end

-- what the field's bales must miss, as circles {x, z, r}: bales already
-- there, vehicles (pallets are vehicles too) and the player
local function obstacles()
    local list = {}
    for _, bale in pairs(allBales()) do
        local x, _, z = balePosition(bale)
        if x ~= nil then
            table.insert(list, {x = x, z = z, r = reachOf(bale)})
        end
    end
    local vehicleSystem = g_currentMission.vehicleSystem
    for _, vehicle in pairs(vehicleSystem ~= nil and vehicleSystem.vehicles or {}) do
        local node = vehicle.rootNode
        if node ~= nil and node ~= 0 and not vehicle.isDeleted then
            local size = vehicle.size or {}
            local w, l = size.width or 3, size.length or 6
            local x, _, z = localToWorld(node, size.widthOffset or 0, 0, size.lengthOffset or 0)
            table.insert(list, {x = x, z = z, r = 0.5 * math.sqrt(w * w + l * l)})
        end
    end
    if g_localPlayer ~= nil then
        local px, _, pz = g_localPlayer:getPosition()
        if px ~= nil then
            table.insert(list, {x = px, z = pz, r = B.PLAYER_CLEAR})
        end
    end
    return list
end

-- the bales' places: where the baler drops them, or moved up to FIELD_SLIDE m
-- along the row to miss something in the way, the field edge or each other
-- (first with the whole bale on the field, then with just its middle).
-- Returns spots for makeBale and how many found no place.
local function placeOnField(raw, bale, outline)
    local along, across = rowFootprint(bale)
    local reach = math.sqrt(along * along + across * across)
    local blocked = obstacles()
    local placed = {}
    local spots, skipped = {}, 0

    local function fits(x, z, dx, dz, whole)
        if whole then
            for _, c in ipairs({{1, 1}, {1, -1}, {-1, 1}, {-1, -1}}) do
                local cx = x + dx * along * c[1] - dz * across * c[2]
                local cz = z + dz * along * c[1] + dx * across * c[2]
                if not FieldDropCore.isInside(outline, cx, cz) then
                    return false
                end
            end
        elseif not FieldDropCore.isInside(outline, x, z) then
            return false
        end
        for _, o in ipairs(blocked) do
            if (x - o.x) ^ 2 + (z - o.z) ^ 2 < (o.r + reach) ^ 2 then
                return false
            end
        end
        for _, p in ipairs(placed) do
            if (x - p.x) ^ 2 + (z - p.z) ^ 2 < (2 * reach) ^ 2 then
                return false
            end
        end
        return true
    end

    local steps = math.floor(B.FIELD_SLIDE / 0.5)
    for _, s in ipairs(raw) do
        local x, z = nil, nil
        for _, whole in ipairs({true, false}) do
            for step = 0, steps do
                for _, sign in ipairs(step == 0 and {1} or {1, -1}) do
                    local cx, cz = s.x + s.dx * sign * step * 0.5, s.z + s.dz * sign * step * 0.5
                    if x == nil and fits(cx, cz, s.dx, s.dz, whole) then
                        x, z = cx, cz
                    end
                end
            end
            if x ~= nil then
                break
            end
        end
        if x == nil then
            skipped = skipped + 1
        else
            table.insert(placed, {x = x, z = z})
            local rx, rz = -s.dz, s.dx -- across the row
            local ground = groundUnder(x, z, across, along, rx, rz, s.dx, s.dz)
            local yaw, half
            if bale.isRoundbale then
                -- the round axis (local z) across the row, as it rolls out of the baler
                yaw, half = MathUtil.getYRotationFromDirection(rx, rz), bale.diameter * 0.5
            else
                -- the long side (local z) along the row
                yaw, half = MathUtil.getYRotationFromDirection(s.dx, s.dz), bale.height * 0.5
            end
            table.insert(spots, {x = x, y = ground + B.LIFT + half, z = z, rx = 0, ry = yaw, rz = 0, layer = 0})
        end
    end
    return spots, skipped
end

local function rowsText(spacing)
    return (string.gsub(spacing.text, "^in ", "along "))
end

-- field from FieldDropCore.findField, choice from B.fieldChoices, bale from
-- B.balesFor, spacing a row spacing from FieldDropCore.SPACINGS (with any
-- headland rows: FieldDropCore.withHeadland), (dx, dz) the way the rows run.
-- Cuts the field, then leaves the bales on it.
function B.startField(field, choice, bale, spacing, dx, dz)
    if B.job ~= nil then
        return false, "still bringing in bales, wait a moment"
    end
    if FieldDropCore.job ~= nil then
        return false, "still dropping windrows, wait a moment"
    end
    if g_terrainNode == nil then
        return false, "no map yet"
    end
    local material = choice.material
    local fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(material.fillType)
    if fillTypeIndex == nil then
        return false, "this game has no " .. material.fillType .. " fill type"
    end
    dx, dz = unit(dx, dz)
    if dx == nil then
        return false, "could not tell which way you are facing"
    end
    local name = FieldDropCore.fieldName(field)
    local capacity = B.capacityOf(bale, material)
    if capacity <= 0 then
        return false, "that bale cannot hold " .. material.name
    end
    local paths, _, passes = FieldDropCore.rowPaths(field, spacing, dx, dz, choice.litresPerSqm)
    if passes < FieldDropCore.headlandPasses(spacing) then
        -- the field had no room for them all: say how many there are
        spacing = FieldDropCore.withHeadland(spacing, passes)
    end
    local raw = B.fieldSpots(paths, capacity)
    if #raw == 0 then
        return false, string.format("%s is too small for one full bale", name)
    end
    if #raw > B.FIELD_MAX then
        return false, string.format("that would be over %d bales on %s: pick a bigger bale", B.FIELD_MAX, name)
    end
    local outline = FieldDropCore.polygonOf(field)
    local spots, skipped = placeOnField(raw, bale, outline)
    -- bales lying on the field already stay where they are
    local already = 0
    for _, other in pairs(allBales()) do
        local x, _, z = balePosition(other)
        if x ~= nil and FieldDropCore.isInside(outline, x, z) then
            already = already + 1
        end
    end
    if #spots == 0 then
        return false, string.format("no room for bales on %s: something is in the way", name)
    end
    if not roomFor(#spots) then
        return false, "the game's bale limit is reached"
    end

    FieldDropCore.cutField(field, choice.fieldChoice)

    local balesNow = balesText(#spots, bale, material)
    local batch = {stack = nil, bales = {}, text = balesNow .. " on " .. name,
        time = g_currentMission.time or 0, adding = false}
    table.insert(B.history, batch)
    while #B.history > B.HISTORY do
        table.remove(B.history, 1)
    end
    local doneText = string.format("%s left on %s %s", balesNow, name, rowsText(spacing))
    if skipped > 0 then
        doneText = doneText .. string.format(" (%d more left out: something was in the way)", skipped)
    end
    if already > 0 then
        doneText = doneText .. string.format(". The %d bale%s already on it were left as they were", already,
            already == 1 and "" or "s")
    end
    B.job = {
        xmlFilename = bale.xmlFilename,
        fillTypeIndex = fillTypeIndex,
        wrap = material.wrap,
        farmId = ownerFarm(),
        stack = nil,
        batch = batch,
        spots = spots,
        index = 1,
        made = 0,
        lastLayer = 0,
        pause = 0,
        text = batch.text,
        doneText = doneText
    }
    local did = choice.cut and "cut" or "cleared of old heaps"
    log("%s %s: %s (%s), %d l each, %s%s", name, did, balesNow, sizeLabel(bale), capacity, rowsText(spacing),
        skipped > 0 and string.format(", %d with no room", skipped) or "")
    return true, string.format("%s %s, leaving %s %s...", name, did, balesNow, rowsText(spacing))
end

---------------------------------------------------------------------------
-- making them, a few a frame
---------------------------------------------------------------------------

function B.update(dt)
    local job = B.job
    if job == nil then
        return
    end
    if job.pause > 0 then
        job.pause = job.pause - dt
        return
    end
    for _ = 1, B.PER_FRAME do
        local spot = job.spots[job.index]
        if spot == nil then
            B.job = nil
            local text = job.doneText
            if text == nil then
                text = job.batch.adding and (job.text .. " added to your stack") or (job.text .. " stacked in front of you")
            end
            if job.made == #job.spots then
                notify(text .. ". Take them away again from the bale menu if you need to.")
            else
                notify(string.format("%s: only %d of %d made, see the log", job.text, job.made, #job.spots), true)
            end
            return
        end
        if spot.layer > job.lastLayer then
            -- let the layer below settle first
            job.lastLayer = spot.layer
            job.pause = B.LAYER_PAUSE
            return
        end
        job.lastLayer = spot.layer
        local bale = makeBale(job.xmlFilename, job.fillTypeIndex, job.wrap, spot, job.farmId)
        if bale ~= nil then
            job.made = job.made + 1
            if job.stack ~= nil then
                job.stack.made = job.stack.made + 1
                job.stack.slots[spot.key] = bale
            end
            table.insert(job.batch.bales, bale)
        else
            log("could not load %s", job.xmlFilename)
        end
        job.index = job.index + 1
    end
end

local function agoText(batch)
    local minutes = math.floor(((g_currentMission.time or 0) - batch.time) / 60000)
    if minutes < 1 then
        return "just now"
    elseif minutes == 1 then
        return "1 min ago"
    end
    return string.format("%d min ago", minutes)
end

-- what undo would take away, for the menu; nil when there is nothing
function B.undoLabel()
    local batch = B.history[#B.history]
    if batch == nil then
        return nil
    end
    return string.format("Take away the last bales brought in (%s, %s)", batch.text, agoText(batch))
end

-- takes away the last bales brought in (wherever they are now), and stops
-- them coming if they still are
function B.undo()
    local batch = table.remove(B.history)
    if batch == nil then
        return false, "no bales brought in to take away (only bales from this session can be)"
    end
    local stopped = B.job ~= nil and B.job.batch == batch
    if stopped then
        B.job = nil
    end
    local removed = 0
    for _, bale in ipairs(batch.bales) do
        if not bale.isDeleted then
            bale:delete()
            removed = removed + 1
        end
    end
    local s = batch.stack -- nil for a field's bales
    if s ~= nil then
        for key, bale in pairs(s.slots) do
            if bale.isDeleted then
                s.slots[key] = nil
            end
        end
        if next(s.slots) == nil then
            for i = #B.stacks, 1, -1 do
                if B.stacks[i] == s then
                    table.remove(B.stacks, i)
                end
            end
        end
    end
    local text
    if removed == #batch.bales then
        text = string.format("took away the last bales brought in: %s", batch.text)
    else
        text = string.format("took away %d of the last %s (the rest were gone already)", removed, batch.text)
    end
    if stopped then
        text = text .. ", and stopped bringing in the rest"
    end
    log("%s", text)
    return true, text
end

function B.reset()
    B.job = nil
    B.stacks = {}
    B.history = {}
end

---------------------------------------------------------------------------
-- menu and console
---------------------------------------------------------------------------

-- after the count: add to a stack of these you are near, or make a new one
local function bringIn(material, bale, count)
    local px, _, pz = g_localPlayer:getPosition()
    local stack, have, distance = nil, 0, 0
    if px ~= nil then
        stack, have, distance = B.findStack(bale, material, px, pz)
    end
    if stack == nil then
        local ok, result = B.start(material, bale, count, nil)
        notify(result, not ok)
        return
    end
    FarmDevHelper.choose("Your stack",
        string.format("You have a stack of %d of these bales %.0f m away.", have, distance),
        {"Add them to that stack", "Start a new stack in front of me (face clear ground)"}, function(choice)
            local ok, result = B.start(material, bale, count, choice == 1 and stack or nil)
            notify(result, not ok)
        end, 1)
end

function B.openMenu()
    if B.job ~= nil then
        notify("Still bringing in bales, wait a moment", true)
        return
    end
    local labels = {}
    for i, material in ipairs(B.MATERIALS) do
        labels[i] = material.label
    end
    local undo = B.undoLabel()
    if undo ~= nil then
        table.insert(labels, undo)
    end
    local default = B.last.material
    if default > #B.MATERIALS then
        default = 1
    end
    FarmDevHelper.choose("Bales", "What is in the bales?", labels, function(materialIndex)
        if materialIndex > #B.MATERIALS then
            local ok, result = B.undo()
            notify(result, not ok)
            return
        end
        B.last.material = materialIndex
        local material = B.MATERIALS[materialIndex]
        local bales = B.balesFor(g_fillTypeManager:getFillTypeIndexByName(material.fillType))
        if #bales == 0 then
            notify("No " .. material.name .. " bales in this game", true)
            return
        end
        local sizeLabels = {}
        for i, bale in ipairs(bales) do
            sizeLabels[i] = sizeLabel(bale)
        end
        local lastSize = B.last.size[material.key]
        if lastSize == nil or lastSize > #bales then
            lastSize = 1
        end
        FarmDevHelper.choose("Bale size", "Which " .. material.name .. " bale?", sizeLabels, function(sizeIndex)
            B.last.size[material.key] = sizeIndex
            local bale = bales[sizeIndex]
            local countLabels = {}
            local lastCount = 1
            for i, count in ipairs(B.COUNTS) do
                countLabels[i] = string.format("%d bale%s", count, count == 1 and "" or "s")
                if count == B.last.count then
                    lastCount = i
                end
            end
            FarmDevHelper.choose("How many", "A new stack goes down just in front of you, so face some clear ground.",
                countLabels, function(countIndex)
                    B.last.count = B.COUNTS[countIndex]
                    bringIn(material, bale, B.COUNTS[countIndex])
                end, lastCount)
        end, lastSize)
    end, default)
end


-- the row spacings a baler can follow (not spread)
local function rowSpacings()
    local list = {}
    for _, spacing in ipairs(FieldDropCore.SPACINGS) do
        if spacing.key ~= "spread" then
            table.insert(list, spacing)
        end
    end
    return list
end

local function countText(count)
    if count > B.FIELD_MAX then
        return string.format("over %d bales, too many", B.FIELD_MAX)
    elseif count == 0 then
        return "not one full bale"
    end
    return string.format("%d bale%s", count, count == 1 and "" or "s")
end

function B.openFieldMenu()
    if B.job ~= nil then
        notify("Still bringing in bales, wait a moment", true)
        return
    end
    if FieldDropCore.job ~= nil then
        notify("Still dropping windrows, wait a moment", true)
        return
    end
    local field, err = FieldDropCore.findField()
    if field == nil then
        notify("Farm Dev Helper: " .. err, true)
        return
    end
    local name = FieldDropCore.fieldName(field)
    local choices, crop = B.fieldChoices(FieldDropCore.cropOf(field))
    local labels = {}
    for i, choice in ipairs(choices) do
        labels[i] = choice.label
    end
    local undo = B.undoLabel()
    if undo ~= nil then
        table.insert(labels, undo)
    end
    if #labels == 0 then
        notify(string.format("Farm Dev Helper: nothing to bale on %s (growing %s)", name, tostring(crop)), true)
        return
    end
    local area = field.getAreaHa ~= nil and field:getAreaHa() or nil
    local text = string.format("%s%s: %s. The bales are left where a baler would drop them.", name,
        area ~= nil and string.format(" (%.2f ha)", area) or "", crop ~= nil and ("growing " .. crop) or "nothing growing")
    local default = B.last.fieldMaterial
    if default > #choices then
        default = 1
    end

    FarmDevHelper.choose("Bale this field", text, labels, function(index)
        if index > #choices then
            local ok, result = B.undo()
            notify(result, not ok)
            return
        end
        B.last.fieldMaterial = index
        local choice = choices[index]
        local spacings = rowSpacings()
        local spacingLabels = {}
        for i, spacing in ipairs(spacings) do
            spacingLabels[i] = spacing.label
        end
        FarmDevHelper.choose("Rows", "The baler follows rows running the way you are facing now. Old heaps on the field are cleared first.",
            spacingLabels, function(spacingIndex)
                B.last.fieldSpacing = spacingIndex
                local rows = spacings[spacingIndex]
                FarmDevHelper.choose("Headland", FieldDropCore.HEADLAND_TEXT .. " The baler goes round the headland first.",
                    FieldDropCore.headlandLabels(rows), function(headlandIndex)
                        B.last.fieldHeadland = headlandIndex
                        local spacing = FieldDropCore.withHeadland(rows, headlandIndex - 1)
                        local dx, dz = unit(g_localPlayer:getCurrentFacingDirection())
                        if dx == nil then
                            notify("Farm Dev Helper: could not tell which way you are facing", true)
                            return
                        end
                        local bales = B.balesFor(g_fillTypeManager:getFillTypeIndexByName(choice.material.fillType))
                        local paths = FieldDropCore.rowPaths(field, spacing, dx, dz, choice.litresPerSqm)
                        local sizeLabels = {}
                        for i, bale in ipairs(bales) do
                            sizeLabels[i] = sizeLabel(bale) .. ": " .. countText(#B.fieldSpots(paths, B.capacityOf(bale, choice.material)))
                        end
                        local lastSize = B.last.size[choice.material.key]
                        if lastSize == nil or lastSize > #bales then
                            lastSize = 1
                        end
                        FarmDevHelper.choose("Bale size", "Which " .. choice.material.name .. " bale? Each holds what the baler picks up along the rows.",
                            sizeLabels, function(sizeIndex)
                                B.last.size[choice.material.key] = sizeIndex
                                local ok, result = B.startField(field, choice, bales[sizeIndex], spacing, dx, dz)
                                notify(result, not ok)
                            end, lastSize)
                    end, B.last.fieldHeadland)
            end, B.last.fieldSpacing)
    end, default)
end

-- fdhBales field <silage|grass|hay|straw> [round|square] [10|30] [headland|h2|h3|h4] [size number]
-- (or 10h, 30h3; with no rows given, rows every 30 ft and a headland row)
local function consoleField(words)
    local usage = "usage: fdhBales field <silage|grass|hay|straw> [round|square] [10|30] [headland|h2|h3|h4] [size number]"
    local field, err = FieldDropCore.findField()
    if field == nil then
        return err
    end
    local name = FieldDropCore.fieldName(field)
    local choices, crop = B.fieldChoices(FieldDropCore.cropOf(field))
    local choice = nil
    local keys = {}
    for i, c in ipairs(choices) do
        keys[i] = c.material.key
        if c.material.key == words[2] then
            choice = c
        end
    end
    if choice == nil then
        return string.format("%s, %s: %s. %s", name, crop ~= nil and ("growing " .. crop) or "nothing growing",
            #keys > 0 and ("it can give " .. table.concat(keys, ", ") .. " bales") or "nothing to bale", usage)
    end
    local wantRound, rows, passes, pick = true, nil, nil, 1
    for i = 3, #words do
        local word = words[i]
        local headlandRows, headland = FieldDropCore.headlandWord(word)
        if word == "round" or word == "square" then
            wantRound = word == "round"
        elseif word == "10" or word == "30" then
            rows = word
        elseif headland ~= nil then
            rows, passes = headlandRows or rows, headland
        elseif tonumber(word) ~= nil then
            pick = math.floor(tonumber(word))
        else
            return "not understood: " .. word .. ". " .. usage
        end
    end
    if passes ~= nil and (passes < 1 or passes > FieldDropCore.MAX_HEADLAND) then
        return string.format("headland rows are 1 to %d. %s", FieldDropCore.MAX_HEADLAND, usage)
    end
    if rows == nil then
        rows, passes = "30", passes or 1
    end
    local spacing = nil
    for _, s in ipairs(rowSpacings()) do
        if s.key == rows then
            spacing = FieldDropCore.withHeadland(s, passes)
        end
    end
    if spacing == nil then
        return "rows must be 10 or 30. " .. usage
    end

    local matching = {}
    for _, bale in ipairs(B.balesFor(g_fillTypeManager:getFillTypeIndexByName(choice.material.fillType))) do
        if bale.isRoundbale == wantRound then
            table.insert(matching, bale)
        end
    end
    if #matching == 0 then
        return string.format("no %s %s bales in this game", wantRound and "round" or "square", choice.material.name)
    end
    local dx, dz = unit(g_localPlayer:getCurrentFacingDirection())
    if dx == nil then
        return "could not tell which way you are facing"
    end
    local paths = FieldDropCore.rowPaths(field, spacing, dx, dz, choice.litresPerSqm)
    local sizes = {}
    for i, bale in ipairs(matching) do
        sizes[i] = string.format("%d = %s, %s", i, sizeLabel(bale),
            countText(#B.fieldSpots(paths, B.capacityOf(bale, choice.material))))
    end
    local bale = matching[math.max(1, math.min(pick, #matching))]
    local _, result = B.startField(field, choice, bale, spacing, dx, dz)
    return result .. " Sizes: " .. table.concat(sizes, "; ")
end

-- fdhBales <silage|grass|hay|straw> [round|square] [count] [size number] [new]
-- fdhBales field <silage|grass|hay|straw> [round|square] [10|30] [headland|h2|h3|h4] [size number]
-- fdhBales undo
function B.consoleCommand(...)
    local words = {}
    local fresh = false
    for i = 1, select("#", ...) do
        local word = select(i, ...)
        if word ~= nil and tostring(word) ~= "" then
            for part in string.gmatch(string.lower(tostring(word)), "%S+") do
                if part == "new" then
                    fresh = true
                else
                    table.insert(words, part)
                end
            end
        end
    end
    local usage = "usage: fdhBales <silage|grass|hay|straw> [round|square] [count] [size number] [new], "
        .. "fdhBales field <silage|grass|hay|straw> [round|square] [10|30] [headland|h2|h3|h4] [size number], or fdhBales undo"
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return "fdhBales only works in a single-player game or on the host"
    end
    if words[1] == "undo" or words[1] == "remove" then
        local _, result = B.undo()
        return result
    end
    if words[1] == "field" then
        if fresh then
            return usage
        end
        return consoleField(words)
    end
    local material = nil
    for _, m in ipairs(B.MATERIALS) do
        if m.key == words[1] then
            material = m
        end
    end
    if material == nil then
        return usage
    end
    local wantRound = words[2] ~= "square"
    local count = math.max(1, math.min(math.floor(tonumber(words[3] or "") or 6), 200))
    local pick = tonumber(words[4] or "") or 1

    local matching = {}
    for _, bale in ipairs(B.balesFor(g_fillTypeManager:getFillTypeIndexByName(material.fillType))) do
        if bale.isRoundbale == wantRound then
            table.insert(matching, bale)
        end
    end
    if #matching == 0 then
        return string.format("no %s %s bales in this game", wantRound and "round" or "square", material.name)
    end
    local sizes = {}
    for i, bale in ipairs(matching) do
        sizes[i] = string.format("%d = %s", i, sizeLabel(bale))
    end
    local bale = matching[math.max(1, math.min(math.floor(pick), #matching))]
    local stack = nil
    if not fresh and g_localPlayer ~= nil then
        local px, _, pz = g_localPlayer:getPosition()
        if px ~= nil then
            stack = B.findStack(bale, material, px, pz)
        end
    end
    local _, result = B.start(material, bale, count, stack)
    if stack ~= nil then
        result = result .. " (add 'new' for a new stack instead)"
    end
    return result .. " Sizes: " .. table.concat(sizes, "; ")
end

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
--     layer so the one below has settled.

BaleStackCore = {}
local B = BaleStackCore

B.MATERIALS = {
    {key = "silage", label = "Silage (black wrap)", name = "silage", fillType = "SILAGE", wrap = 1},
    {key = "grass", label = "Grass", name = "grass", fillType = "GRASS_WINDROW", wrap = 0},
    {key = "hay", label = "Hay", name = "hay", fillType = "DRYGRASS_WINDROW", wrap = 0},
    {key = "straw", label = "Straw", name = "straw", fillType = "STRAW", wrap = 0}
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

B.job = nil
B.last = {material = 1, size = {}, count = 6}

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
-- the stack
---------------------------------------------------------------------------

local function groundUnder(x, z, halfAcross, halfAlong, rx, rz, fx, fz)
    local top = -math.huge
    for _, c in ipairs({{0, 0}, {1, 1}, {1, -1}, {-1, 1}, {-1, -1}}) do
        local sx = x + rx * halfAcross * c[1] + fx * halfAlong * c[2]
        local sz = z + rz * halfAcross * c[1] + fz * halfAlong * c[2]
        top = math.max(top, getTerrainHeightAtWorldPos(g_terrainNode, sx, 0, sz))
    end
    return top
end

-- square bales: flat, long side (local z) pointing away from the player, in
-- columns up to their stack height
local function squareLayout(bale, count, px, pz, fx, fz)
    local yaw = MathUtil.getYRotationFromDirection(fx, fz)
    local across, along, height = bale.width, bale.length, bale.height
    local maxLayers = math.max(1, bale.maxStackHeight or 3)

    local layers = math.min(maxLayers, count)
    local perLayer = math.ceil(count / layers)
    -- a roughly square footprint
    local cols = math.max(1, math.ceil(math.sqrt(perLayer * along / across)))
    cols = math.min(cols, perLayer)
    local rows = math.ceil(perLayer / cols)

    local rx, rz = fz, -fx -- sideways
    local stepAcross, stepAlong, stepUp = across + B.GAP, along + B.GAP, height + B.GAP

    -- one ground height per column, under every layer of it
    local spots = {}
    local columns = {}
    for r = 0, rows - 1 do
        for c = 0, cols - 1 do
            local sideways = (c - (cols - 1) * 0.5) * stepAcross
            local ahead = B.DISTANCE + along * 0.5 + r * stepAlong
            local x = px + fx * ahead + rx * sideways
            local z = pz + fz * ahead + rz * sideways
            local ground = groundUnder(x, z, across * 0.5, along * 0.5, rx, rz, fx, fz)
            table.insert(columns, {x = x, z = z, ground = ground})
        end
    end
    for layer = 0, layers - 1 do
        for _, column in ipairs(columns) do
            if #spots < count then
                table.insert(spots, {
                    x = column.x,
                    y = column.ground + B.LIFT + layer * stepUp + height * 0.5,
                    z = column.z,
                    rx = 0, ry = yaw, rz = 0,
                    layer = layer
                })
            end
        end
    end
    return spots, string.format("%d layer(s) of %d across x %d deep", layers, cols, rows)
end

-- how many bales a pyramid with `across` in its bottom row holds
local function pyramidHolds(across, layers)
    local total = 0
    for layer = 0, layers - 1 do
        total = total + math.max(across - layer, 0)
    end
    return total
end

-- round bales: on their sides, round faces towards the player, in pyramids.
-- Each upper bale sits in the hollow between the two below it, touching both.
local function roundLayout(bale, count, px, pz, fx, fz)
    local yaw = MathUtil.getYRotationFromDirection(fx, fz) -- local z, the round axis, points away
    local d, length = bale.diameter, bale.width
    local layers = math.max(1, math.min(bale.maxStackHeight or B.ROUND_LAYERS, B.ROUND_LAYERS))

    -- as few pyramids as fit, then as narrow as they can be
    local pyramids = 1
    while pyramidHolds(B.ROUND_ACROSS, layers) * pyramids < count do
        pyramids = pyramids + 1
    end
    local across = 1
    while pyramidHolds(across, layers) * pyramids < count do
        across = across + 1
    end

    local rx, rz = fz, -fx -- sideways
    local step = d + B.ROUND_GAP
    local rise = math.sqrt(math.max(d * d - (step * 0.5) ^ 2, 0)) -- centre to centre, one layer up

    -- every pyramid sits on one level: the highest ground under its bottom row
    local bases = {}
    for p = 0, pyramids - 1 do
        local ahead = B.DISTANCE + length * 0.5 + p * (length + B.GAP)
        local ground = -math.huge
        for j = 0, across - 1 do
            local sideways = (j - (across - 1) * 0.5) * step
            local x = px + fx * ahead + rx * sideways
            local z = pz + fz * ahead + rz * sideways
            ground = math.max(ground, groundUnder(x, z, d * 0.5, length * 0.5, rx, rz, fx, fz))
        end
        bases[p] = {ahead = ahead, ground = ground}
    end

    local spots = {}
    for layer = 0, layers - 1 do
        local inRow = across - layer
        for p = 0, pyramids - 1 do
            for j = 0, inRow - 1 do
                if #spots < count then
                    local sideways = (j - (inRow - 1) * 0.5) * step
                    local base = bases[p]
                    table.insert(spots, {
                        x = px + fx * base.ahead + rx * sideways,
                        y = base.ground + B.LIFT * (layer + 1) + d * 0.5 + layer * rise,
                        z = pz + fz * base.ahead + rz * sideways,
                        rx = 0, ry = yaw, rz = 0,
                        layer = layer
                    })
                end
            end
        end
    end
    local high = 0
    for _, spot in ipairs(spots) do
        high = math.max(high, spot.layer + 1)
    end
    return spots, string.format("%d pyramid(s), %d in the bottom row, %d high", pyramids, across, high)
end

-- positions for `count` bales in front of the player, bottom layer first
function B.layout(bale, count, px, pz, fx, fz)
    if bale.isRoundbale then
        return roundLayout(bale, count, px, pz, fx, fz)
    end
    return squareLayout(bale, count, px, pz, fx, fz)
end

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
        return true
    end
    return false
end

-- material from B.MATERIALS, bale from B.balesFor
function B.start(material, bale, count)
    if B.job ~= nil then
        return false, "still bringing in bales, wait a moment"
    end
    if g_localPlayer == nil or g_terrainNode == nil then
        return false, "no player yet"
    end
    -- in a vehicle the player's position is the vehicle's middle, so the stack
    -- would land in its bonnet
    if g_localPlayer.getIsInVehicle ~= nil and g_localPlayer:getIsInVehicle() then
        return false, "get out of the vehicle first: the stack goes down just in front of you"
    end
    local fillTypeIndex = g_fillTypeManager:getFillTypeIndexByName(material.fillType)
    if fillTypeIndex == nil then
        return false, "this game has no " .. material.fillType .. " fill type"
    end
    local px, _, pz = g_localPlayer:getPosition()
    local fx, fz = g_localPlayer:getCurrentFacingDirection()
    local length = math.sqrt((fx or 0) ^ 2 + (fz or 0) ^ 2)
    if px == nil or length < 0.001 then
        return false, "could not tell where you are facing"
    end
    fx, fz = fx / length, fz / length

    local spots, shape = B.layout(bale, count, px, pz, fx, fz)
    local farmId = g_currentMission:getFarmId()
    if farmId == nil or farmId == FarmManager.SPECTATOR_FARM_ID then
        farmId = 1
    end
    B.job = {
        xmlFilename = bale.xmlFilename,
        fillTypeIndex = fillTypeIndex,
        wrap = material.wrap,
        farmId = farmId,
        spots = spots,
        index = 1,
        made = 0,
        layer = 0,
        pause = 0,
        text = string.format("%d %s %s bale%s", count, bale.isRoundbale and "round" or "square",
            material.name, count == 1 and "" or "s")
    }
    log("%s (%s): %s, %s", B.job.text, sizeLabel(bale), shape, bale.xmlFilename)
    return true, "Bringing in " .. B.job.text .. "..."
end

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
        if spot ~= nil and (spot.layer or 0) > job.layer then
            -- let the layer below settle first
            job.layer = spot.layer
            job.pause = B.LAYER_PAUSE
            return
        end
        if spot == nil then
            B.job = nil
            if job.made == #job.spots then
                notify(job.text .. " stacked in front of you")
            else
                notify(string.format("%s: only %d of %d made, see the log", job.text, job.made, #job.spots), true)
            end
            return
        end
        if makeBale(job.xmlFilename, job.fillTypeIndex, job.wrap, spot, job.farmId) then
            job.made = job.made + 1
        else
            log("could not load %s", job.xmlFilename)
        end
        job.index = job.index + 1
    end
end

---------------------------------------------------------------------------
-- menu and console
---------------------------------------------------------------------------

function B.openMenu()
    if B.job ~= nil then
        notify("Still bringing in bales, wait a moment", true)
        return
    end
    local labels = {}
    for i, material in ipairs(B.MATERIALS) do
        labels[i] = material.label
    end
    FarmDevHelper.choose("Bales", "What is in the bales?", labels, function(materialIndex)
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
            FarmDevHelper.choose("How many", "The stack goes down just in front of you, so face some clear ground.",
                countLabels, function(countIndex)
                    B.last.count = B.COUNTS[countIndex]
                    local ok, result = B.start(material, bale, B.COUNTS[countIndex])
                    notify(result, not ok)
                end, lastCount)
        end, lastSize)
    end, B.last.material)
end

-- fdhBales <silage|grass|hay|straw> [round|square] [count] [size number]
function B.consoleCommand(...)
    local words = {}
    for i = 1, select("#", ...) do
        local word = select(i, ...)
        if word ~= nil and tostring(word) ~= "" then
            for part in string.gmatch(string.lower(tostring(word)), "%S+") do
                table.insert(words, part)
            end
        end
    end
    local usage = "usage: fdhBales <silage|grass|hay|straw> [round|square] [count] [size number]"
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        return "fdhBales only works in a single-player game or on the host"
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
    local _, result = B.start(material, bale, count)
    return result .. " Sizes: " .. table.concat(sizes, "; ")
end

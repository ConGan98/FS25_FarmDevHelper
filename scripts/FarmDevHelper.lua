-- FarmDevHelper.lua
-- Farm Dev Helper: a single-player helper for setting up a farm quickly.
--
--   Alt+Y on foot (rebind it under Controls) opens the menu:
--     Cut this field and drop windrows   FieldDropCore.lua
--     Bale this field                    BaleStackCore.lua (bales left on the field)
--     Bring in a stack of bales          BaleStackCore.lua
--     Silage pit (nearest)               BunkerFillCore.lua (covered, or open to roll)
--     Manure pit (nearest)               ManureFillCore.lua
--
--   Console:
--     fdhMenu                                   open the menu
--     fdhField [grass|hay|straw|cut] [spread|10|30] [headland|h2|h3|h4] [x1.5|x2|x3]
--     fdhBales <silage|grass|hay|straw> [round|square] [count] [size number] [new]
--     fdhBales field <silage|grass|hay|straw> [round|square] [10|30] [headland|h2|h3|h4] [size number]
--     fdhBales undo                             take away the last bales brought in
--     bunkerFill [height] [open [half]] | gap|edge|walls|show|block|forget|clear|list
--     fdhManure [slurry|manure|digestate] [full|75|50|25|empty|<litres>] | list
--
-- source() reads each file once per game session, so script changes need a
-- game restart.

FarmDevHelper = {}
local M = FarmDevHelper

M.ACTION = "FDH_MENU"
M.FIRST_WATCH_DELAY = 10000 -- ms after loading before the first pit wall check
M.queue = {}                -- run on the next frame: menus opened from a menu
M.bunkerJob = nil
M.bunkerShow = nil
M.lastMain = 1
M.lastBunker = 1

function M.log(fmt, ...)
    print("[FarmDevHelper] " .. string.format(fmt, ...))
end

function M.notify(text, isError)
    text = tostring(text or "")
    M.log("%s", text)
    local mission = g_currentMission
    if mission ~= nil and mission.hud ~= nil and mission.addIngameNotification ~= nil then
        local kind = isError and FSBaseMission.INGAME_NOTIFICATION_CRITICAL or FSBaseMission.INGAME_NOTIFICATION_OK
        mission:addIngameNotification(kind, text)
    end
end

-- one list to pick from (the game's option dialog). The pick runs on the next
-- frame, once this dialog has closed, so it can open the next one.
function M.choose(title, text, labels, callback, default)
    if OptionDialog == nil or OptionDialog.INSTANCE == nil then
        M.notify("Farm Dev Helper: the game's option dialog is missing", true)
        return
    end
    if default == nil or default < 1 or default > #labels then
        default = 1
    end
    OptionDialog.show(function(state)
        if state ~= nil and state > 0 then
            table.insert(M.queue, function()
                callback(state)
            end)
        end
    end, text, title, labels, default)
end

---------------------------------------------------------------------------
-- the menu
---------------------------------------------------------------------------

M.BUNKER_ITEMS = {
    {label = "Fill to just under the walls", arg = "", fill = true},
    {label = "Fill (or refill) to 2.0 m", arg = "2.0", fill = true},
    {label = "Fill (or refill) to 2.3 m", arg = "2.3", fill = true},
    {label = "Fill (or refill) to 2.6 m", arg = "2.6", fill = true},
    {label = "Fill (or refill) to 3.0 m", arg = "3.0", fill = true},
    {label = "Empty the pit", arg = "clear"},
    {label = "Show its walls and plan for 30 s", arg = "show"}
}
-- how a filled pit is left
M.BUNKER_FINISH = {
    {label = "Covered: fermented silage, ready to open", arg = ""},
    {label = "Open, not rolled: roll it and cover it yourself", arg = " open"},
    {label = "Open, half rolled", arg = " open half"}
}
M.lastFinish = 1

function M.openBunkerMenu()
    local labels = {}
    for i, item in ipairs(M.BUNKER_ITEMS) do
        labels[i] = item.label
    end
    M.choose("Silage pit", "Works on the bunker silo nearest the camera. More settings: bunkerFill in the console.",
        labels, function(index)
            M.lastBunker = index
            local item = M.BUNKER_ITEMS[index]
            if not item.fill then
                M.notify(BunkerFillCore.run(item.arg) or "done")
                return
            end
            local finishLabels = {}
            for i, finish in ipairs(M.BUNKER_FINISH) do
                finishLabels[i] = finish.label
            end
            M.choose("Covered or open?", "Covered pits are fermented silage. An open pit is chaff, for rolling and covering yourself.",
                finishLabels, function(finishIndex)
                    M.lastFinish = finishIndex
                    M.notify(BunkerFillCore.run(item.arg .. M.BUNKER_FINISH[finishIndex].arg) or "done")
                end, M.lastFinish)
        end, M.lastBunker)
end

M.MAIN_ITEMS = {
    {label = "Cut this field and drop windrows", open = function() FieldDropCore.openMenu() end},
    {label = "Bale this field (bales left where a baler drops them)", open = function() BaleStackCore.openFieldMenu() end},
    {label = "Bring in a stack of bales", open = function() BaleStackCore.openMenu() end},
    {label = "Silage pit (nearest)", open = function() M.openBunkerMenu() end},
    {label = "Manure pit (nearest): slurry, manure or digestate", open = function() ManureFillCore.openMenu() end}
}

function M.openMenu()
    if g_currentMission == nil or not g_currentMission:getIsServer() then
        M.notify("Farm Dev Helper only works in a single-player game or on the host", true)
        return
    end
    if g_gui ~= nil and g_gui:getIsGuiVisible() then
        return
    end
    local labels = {}
    for i, item in ipairs(M.MAIN_ITEMS) do
        labels[i] = item.label
    end
    M.choose("Farm Dev Helper", "What do you want to do?", labels, function(index)
        M.lastMain = index
        M.MAIN_ITEMS[index].open()
    end, M.lastMain)
end

function M:onMenuKey()
    M.openMenu()
end

---------------------------------------------------------------------------
-- the key (Alt+Y), on foot only
---------------------------------------------------------------------------

-- Hooked onto the player's own action registration, so the key survives
-- getting into and out of vehicles (the action list is rebuilt each time).
-- On foot only: the field and bale tools work from where you stand.
function M.addActionEvents()
    if g_inputBinding == nil or PlayerInputComponent == nil then
        return
    end
    local context = g_inputBinding.registrationContext
    local name = context ~= nil and context.name or nil
    if name == nil or name == "" then
        name = g_inputBinding:getContextName()
    end
    if name ~= (PlayerInputComponent.INPUT_CONTEXT_NAME or "PLAYER") then
        return
    end
    -- on release, so the key is up again by the time the menu is open
    local ok, eventId = g_inputBinding:registerActionEvent(M.ACTION, M, M.onMenuKey,
        true, false, false, true, nil, false)
    if ok and eventId ~= nil then
        g_inputBinding:setActionEventTextVisibility(eventId, false)
    end
end

-- Must be in place before the player registers its actions, which happens
-- before loadMap: so it is installed when this file is read.
if PlayerInputComponent ~= nil and type(PlayerInputComponent.registerGlobalPlayerActionEvents) == "function" then
    PlayerInputComponent.registerGlobalPlayerActionEvents = Utils.appendedFunction(
        PlayerInputComponent.registerGlobalPlayerActionEvents, M.addActionEvents)
else
    M.log("player input hook missing: the menu key will not work, use fdhMenu in the console")
end

---------------------------------------------------------------------------
-- console
---------------------------------------------------------------------------

function M:consoleMenu()
    table.insert(M.queue, M.openMenu)
    return "opening the Farm Dev Helper menu (close the console with ~)"
end

function M:consoleBunkerFill(...)
    return BunkerFillCore.run(...)
end

function M:consoleField(...)
    return FieldDropCore.consoleCommand(...)
end

function M:consoleBales(...)
    return BaleStackCore.consoleCommand(...)
end

function M:consoleManure(...)
    return ManureFillCore.consoleCommand(...)
end

---------------------------------------------------------------------------
-- mod events
---------------------------------------------------------------------------

function M:loadMap()
    addConsoleCommand("fdhMenu", "Opens the Farm Dev Helper menu (Alt+Y on foot)", "consoleMenu", M)
    addConsoleCommand("fdhField", "Cuts the field you stand in and drops windrows", "consoleField", M,
        "[grass|hay|straw|cut] [spread|10|30] [headland|h2|h3|h4] [x1.5|x2|x3]")
    addConsoleCommand("fdhBales", "Brings in a stack of bales in front of you, or bales the field you stand in", "consoleBales", M,
        "<silage|grass|hay|straw> [round|square] [count] [size number] [new] | field <silage|grass|hay|straw> [round|square] [10|30] [headland|h2|h3|h4] [size number] | undo")
    addConsoleCommand("bunkerFill", "Fills the nearest bunker silo with covered, fermented silage (or open, to roll)", "consoleBunkerFill", M,
        "[height] [open [half]] | gap|edge|walls|show|block|forget|clear|list")
    addConsoleCommand("fdhManure", "Fills or empties your nearest slurry tank, manure heap or barn slurry pit", "consoleManure", M,
        "[slurry|manure|digestate] [full|75|50|25|empty|<litres>] | list")
    BunkerFillCore.watched = nil
    BaleStackCore.reset()
    M.watchTimer = M.FIRST_WATCH_DELAY
    M.watchFailed = false
    M.queue = {}
end

function M:update(dt)
    if #M.queue > 0 then
        local queue = M.queue
        M.queue = {}
        for _, fn in ipairs(queue) do
            local ok, err = pcall(fn)
            if not ok then
                M.notify("Farm Dev Helper error: " .. tostring(err), true)
            end
        end
    end

    -- a job that fails is stopped (and said so once), not retried every frame
    local ok, err = pcall(FieldDropCore.update, dt)
    if not ok then
        FieldDropCore.job = nil
        M.notify("Farm Dev Helper: dropping windrows stopped: " .. tostring(err), true)
    end
    ok, err = pcall(BaleStackCore.update, dt)
    if not ok then
        BaleStackCore.job = nil
        M.notify("Farm Dev Helper: bringing in bales stopped: " .. tostring(err), true)
    end

    -- keeps remembered pits' walls blocking heaps (the game regenerates the
    -- tip-collision layer at load and around husbandries)
    M.watchTimer = (M.watchTimer or 0) - dt
    if M.watchTimer <= 0 and not M.watchFailed then
        M.watchTimer = BunkerFillCore.WATCH_INTERVAL
        ok, err = pcall(BunkerFillCore.watch)
        if not ok then
            M.watchFailed = true
            M.log("silage pit wall check stopped for this session: %s", tostring(err))
        end
    end
end

function M:deleteMap()
    removeConsoleCommand("fdhMenu")
    removeConsoleCommand("fdhField")
    removeConsoleCommand("fdhBales")
    removeConsoleCommand("bunkerFill")
    removeConsoleCommand("fdhManure")
    if M.bunkerJob ~= nil then
        g_currentMission:removeUpdateable(M.bunkerJob)
        M.bunkerJob = nil
    end
    if M.bunkerShow ~= nil then
        g_currentMission:removeUpdateable(M.bunkerShow)
        M.bunkerShow = nil
    end
    FieldDropCore.job = nil
    BaleStackCore.reset()
    BunkerFillCore.watched = nil
    M.queue = {}
end

addModEventListener(FarmDevHelper)

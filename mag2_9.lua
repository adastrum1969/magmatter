local component = require("component")
local event = require("event")
local sides = require("sides")

-- ===================== CONFIG =====================
local pollDelay  = 0.5   -- seconds between checks while something is in progress
local idleCheck  = 5     -- with a Redstone I/O connected: backup check interval while idle
                         -- (a redstone change wakes the script instantly)
local alertAfter = 30    -- seconds of continuous problems before a chat alert

local chatName     = "MAGMATTER"
local chatMsg      = "Exoticizer Module Has Stopped Working!!!"
local chatRecover  = "Exoticizer Module is working again."

-- Substrings (lowercase) used to recognise the two input fluids by label or name
local fluidAKey = "temporal"   -- Tachyon Rich Temporal Fluid
local fluidBKey = "spatial"    -- Spatially Enlarged Fluid

-- Transposers and sides are auto-detected. To set them by hand instead, fill this in
-- (address can be the first few characters of the transposer's address):
local manual = nil
--[[
manual = {
    fluid = { address = "1a2b", interface = sides.south, quad = sides.north },  -- interface -> quad hatch
    item  = { address = "1a2b", input = sides.down, interface = sides.south },  -- dust input -> interface
}
]]
-- ==================================================

local map = {
    ["Infinity Dust"]           = { id = "plasma.infinity",          label = "Infinity Plasma" },
    ["Hypogen Dust"]            = { id = "plasma.hypogen",           label = "Hypogen Plasma" },
    ["Chromatic Glass Dust"]    = { id = "plasma.chromaticglass",    label = "Chromatic Glass Plasma" },
    ["Rhugnor Dust"]            = { id = "plasma.rhugnor",           label = "Rhugnor Plasma" },
    ["Dragonblood Dust"]        = { id = "plasma.dragonblood",       label = "Dragonblood Plasma" },
    ["Draconium Dust"]          = { id = "plasma.draconium",         label = "Draconium Plasma" },
    ["Awakened Draconium Dust"] = { id = "plasma.draconiumawakened", label = "Awakened Draconium Plasma" },
    ["Bedrockium Dust"]         = { id = "plasma.bedrockium",        label = "Bedrockium Plasma" },
    ["Celestial Tungsten Dust"] = { id = "plasma.celestialtungsten", label = "Celestial Tungsten Plasma" },
    ["Cosmic Neutronium Dust"]  = { id = "plasma.cosmicneutronium",  label = "Cosmic Neutronium Plasma" },
    ["Tritanium Dust"]          = { id = "plasma.tritanium",         label = "Tritanium Plasma" },
    ["Neutronium Dust"]         = { id = "plasma.neutronium",        label = "Neutronium Plasma" },
    ["Ichorium Dust"]           = { id = "plasma.ichorium",          label = "Ichorium Plasma" },
    ["Flerovium Dust"]          = { id = "plasma.flerovium_gt5u",    label = "Flerovium Plasma" }
}

local multiplier = 144

-- Result states for one loop
local OK, IDLE, PROBLEM = "ok", "idle", "problem"

-- ==================================================

local computer = require("computer")

local function log(msg)
    print(os.date("[%H:%M:%S] ") .. msg)
end

-- Status lines are collected per check and only printed when they differ from the
-- previous check, so fast polling doesn't spam the screen with the same messages
local tickLines, lastStatus = {}, nil
local function status(msg)
    tickLines[#tickLines + 1] = msg
end
local function flushStatus()
    local joined = table.concat(tickLines, "\n")
    if joined ~= lastStatus then
        for _, l in ipairs(tickLines) do log(l) end
        lastStatus = joined
    end
    tickLines = {}
end

local function short(addr) return addr:sub(1, 8) end

-- Returns a list of non-empty fluids on a side: { {name, label, amount}, ... }
local function readFluids(t, side)
    local out = {}
    local tankCount = t.getTankCount(side)
    for tank = 1, tankCount do
        local f = t.getFluidInTank(side, tank)
        if f and f.amount and f.amount > 0 then
            out[#out + 1] = { name = f.name or "", label = f.label or f.name or "?", amount = f.amount }
        end
    end
    return out
end

local function matches(fluid, key)
    return fluid.label:lower():find(key, 1, true) or fluid.name:lower():find(key, 1, true)
end

local function findInputItem(t, side)
    local size = t.getInventorySize(side) or 0
    for slot = 1, size do
        local item = t.getStackInSlot(side, slot)
        if item then
            return item.label or item.name, slot
        end
    end
    return nil
end

-- ============== TRANSPOSER / SIDE DETECTION ==============

local function probeSide(t, side)
    local info = { side = side }
    local ok, name = pcall(t.getInventoryName, side)
    info.name = (ok and type(name) == "string") and name or nil
    local ok2, size = pcall(t.getInventorySize, side)
    info.invSize = (ok2 and type(size) == "number") and size or 0
    local ok3, tanks = pcall(t.getTankCount, side)
    info.tanks = (ok3 and type(tanks) == "number") and tanks or 0
    info.fluids = (info.tanks > 0) and readFluids(t, side) or {}
    info.isInterface = info.name ~= nil and info.name:lower():find("interface", 1, true) ~= nil
    info.hasInputFluid = false
    for _, f in ipairs(info.fluids) do
        if matches(f, fluidAKey) or matches(f, fluidBKey) then info.hasInputFluid = true end
    end
    return info
end

local function hasMapItem(t, side)
    local size = t.getInventorySize(side) or 0
    for slot = 1, size do
        local item = t.getStackInSlot(side, slot)
        if item and item.label and map[item.label] then return true end
    end
    return false
end

local function filterSides(infos, fn)
    local out = {}
    for side = 0, 5 do if fn(infos[side]) then out[#out + 1] = side end end
    return out
end

-- Can this transposer move plasma from an interface into the quad hatch?
local function fluidRole(infos)
    local ifaces = filterSides(infos, function(i) return i.isInterface and i.tanks > 0 end)
    if #ifaces == 0 then ifaces = filterSides(infos, function(i) return i.isInterface end) end
    if #ifaces ~= 1 then return nil end

    -- Prefer the side holding temporal/spatial fluid; otherwise the side with the most tanks (quad hatch = 4)
    local hatch = filterSides(infos, function(i) return not i.isInterface and i.hasInputFluid end)
    if #hatch == 0 then
        local most = 0
        for side = 0, 5 do
            local i = infos[side]
            if not i.isInterface and i.tanks > most then most = i.tanks end
        end
        if most > 0 then
            hatch = filterSides(infos, function(i) return not i.isInterface and i.tanks == most end)
        end
    end
    if #hatch ~= 1 then return nil end

    return { interface = ifaces[1], quad = hatch[1] }
end

-- Can this transposer move dust from an input inventory into an interface?
local function itemRole(t, infos, excludeSide)
    local ifaces = filterSides(infos, function(i) return i.isInterface and i.invSize > 0 end)
    if #ifaces == 0 then return nil end

    local inputs = filterSides(infos, function(i)
        return not i.isInterface and i.invSize > 0 and i.side ~= excludeSide
    end)
    if #inputs > 1 then
        local withDust = {}
        for _, s in ipairs(inputs) do if hasMapItem(t, s) then withDust[#withDust + 1] = s end end
        if #withDust > 0 then inputs = withDust end
    end
    if #inputs ~= 1 then return nil end

    return { input = inputs[1], interface = ifaces[1], hasDust = hasMapItem(t, inputs[1]) }
end

local function printView(all)
    print("What each transposer sees:")
    for _, tr in ipairs(all) do
        print("  Transposer " .. short(tr.address))
        for side = 0, 5 do
            local i = tr.infos[side]
            print(string.format("    %-6s %-38s slots=%d tanks=%d", sides[side], i.name or "(nothing)", i.invSize, i.tanks))
        end
    end
end

local function resolveAddress(prefix)
    local addr = component.get(prefix, "transposer")
    if not addr then print("No transposer matching address '" .. prefix .. "'") os.exit() end
    return component.proxy(addr)
end

local fluidT, fluidSides, itemT, itemSides

if manual then
    fluidT, fluidSides = resolveAddress(manual.fluid.address), manual.fluid
    itemT, itemSides = resolveAddress(manual.item.address), manual.item
else
    local all = {}
    for addr in component.list("transposer") do
        local t = component.proxy(addr)
        local infos = {}
        for side = 0, 5 do infos[side] = probeSide(t, side) end
        all[#all + 1] = { address = addr, t = t, infos = infos }
    end

    if #all == 0 then print("Missing Transposer") os.exit() end

    local fluidOpts, itemOpts = {}, {}
    for _, tr in ipairs(all) do
        local f = fluidRole(tr.infos)
        if f then fluidOpts[#fluidOpts + 1] = { tr = tr, s = f } end
        -- Don't mistake this transposer's quad hatch for the dust input
        local it = itemRole(tr.t, tr.infos, f and f.quad or nil)
        if it then itemOpts[#itemOpts + 1] = { tr = tr, s = it } end
    end

    -- Tie-breaks for the item role: prefer an input holding dust, then the fluid transposer
    if #itemOpts > 1 then
        local withDust = {}
        for _, o in ipairs(itemOpts) do if o.s.hasDust then withDust[#withDust + 1] = o end end
        if #withDust > 0 then itemOpts = withDust end
    end
    if #itemOpts > 1 and #fluidOpts == 1 then
        for _, o in ipairs(itemOpts) do
            if o.tr == fluidOpts[1].tr then itemOpts = { o } break end
        end
    end

    local err
    if #fluidOpts ~= 1 then
        err = (#fluidOpts == 0) and "no transposer touches both an interface and the quad input hatch"
                                 or "more than one transposer could feed the quad input hatch"
    elseif #itemOpts ~= 1 then
        err = (#itemOpts == 0) and "no transposer touches both the dust input and an interface"
                               or "more than one possible dust input"
    end

    if err then
        print("Auto-detect failed: " .. err)
        printView(all)
        print("Tip: start this while the quad hatch has fluid and the input has dust,")
        print("or fill in 'manual' in the CONFIG section.")
        os.exit()
    end

    fluidT, fluidSides = fluidOpts[1].tr.t, fluidOpts[1].s
    itemT, itemSides = itemOpts[1].tr.t, itemOpts[1].s
end

print(string.format("Fluid: transposer %s | interface %s -> quad hatch %s",
    short(fluidT.address), sides[fluidSides.interface], sides[fluidSides.quad]))
print(string.format("Item:  transposer %s | input %s -> interface %s",
    short(itemT.address), sides[itemSides.input], sides[itemSides.interface]))

-- ================= ME INTERFACE COMPONENT =================

-- The interface is controlled through an OC Adapter placed against it (name differs by block/mod version)
local interfaceNames = { "fluid_interface", "me_dual_interface", "me_interface" }
local me, meName
for _, n in ipairs(interfaceNames) do
    if component.isAvailable(n) then
        me, meName = component[n], n
        break
    end
end

if not me then
    print("Missing ME Interface component. Looked for: " .. table.concat(interfaceNames, ", "))
    print("Transposers can't configure the interface - place an Adapter touching the interface")
    print("the plasma is pulled from (" .. sides[fluidSides.interface] .. " of transposer " .. short(fluidT.address) .. "),")
    print("connected to this computer.")
    os.exit()
end
print("Using interface component: " .. meName)

-- Database is only needed for the older (database-based) interface API
local db = component.isAvailable("database") and component.database or nil

-- Chat box is optional: alerts are sent if one is connected
local chat = component.isAvailable("chat_box") and component.chat_box or nil

-- Prepare database entries for the older API (same as 2.8)
if db then
    local slot = 1
    for _, data in pairs(map) do
        data.dbSlot = slot
        db.set(slot, "ae2fc:fluid_drop", 0, string.format('{ Fluid: "%s" }', data.id))
        slot = slot + 1
    end
end

local currentPlasmaId = nil

local function setInterfacePlasma(plasma)
    if currentPlasmaId == plasma.id then return end
    status("Configuring interface for " .. plasma.label)

    -- Newer API: fluid given directly as a table
    local ok, err = pcall(me.setFluidInterfaceConfiguration, 0, { name = plasma.id, amount = 0 })
    if not ok then
        -- Older API: fluid given as a database entry
        if not db then
            error("Interface rejected fluid config (" .. tostring(err) .. ") and no Database is connected for the fallback")
        end
        me.setFluidInterfaceConfiguration(0, db.address, plasma.dbSlot)
    end
    currentPlasmaId = plasma.id
end

-- ==================================================

-- One processing attempt. Returns OK, IDLE or PROBLEM.
local function tick()
    -- Sort the quad input's fluids into A, B and anything else (leftover plasma)
    local amountA, amountB = 0, 0
    local leftovers = {}
    for _, f in ipairs(readFluids(fluidT, fluidSides.quad)) do
        if matches(f, fluidAKey) then
            amountA = amountA + f.amount
        elseif matches(f, fluidBKey) then
            amountB = amountB + f.amount
        else
            leftovers[#leftovers + 1] = f
        end
    end

    local itemName, itemSlot = findInputItem(itemT, itemSides.input)

    -- Nothing requested at all: normal idle state
    if not itemName and amountA <= 0 and amountB <= 0 then
        status("Idle. Waiting for input...")
        return IDLE
    end

    if #leftovers > 0 then
        status(string.format("Return tank not empty (%s: %d L). Waiting...", leftovers[1].label, leftovers[1].amount))
        return PROBLEM
    end

    if amountA <= 0 or amountB <= 0 then
        status(string.format("Missing input fluid (Temporal: %d L, Spatial: %d L). Waiting...", amountA, amountB))
        return PROBLEM
    end

    if not itemName then
        status("Fluids present but no dust in input. Waiting...")
        return PROBLEM
    end

    status("Found " .. itemName)
    local plasma = map[itemName]
    if not plasma then
        status("Invalid item: " .. itemName)
        return PROBLEM
    end

    local difference = math.abs(amountA - amountB)
    if difference == 0 then
        status("Fluid amounts are equal (difference 0). Skipping.")
        return PROBLEM
    end
    local calculatedAmount = difference * multiplier

    status(string.format("Plasma: %s | Difference: %d L | Need: %d L", plasma.label, difference, calculatedAmount))

    setInterfacePlasma(plasma)

    -- Interface must only contain the correct plasma; transferFluid can't pick which fluid it moves
    local interfaceAmount = 0
    for _, f in ipairs(readFluids(fluidT, fluidSides.interface)) do
        if f.name ~= plasma.id then
            status("Interface still holds " .. f.label .. ". Waiting for it to clear...")
            return PROBLEM
        end
        interfaceAmount = interfaceAmount + f.amount
    end

    if interfaceAmount < calculatedAmount then
        status(string.format("Interface has %d L / Need %d L", interfaceAmount, calculatedAmount))
        return PROBLEM
    end

    -- Working: always show this check's lines, then the transfer steps
    for _, l in ipairs(tickLines) do log(l) end
    tickLines = {}
    log("Transferring " .. calculatedAmount .. " L")
    local ok, moved = fluidT.transferFluid(fluidSides.interface, fluidSides.quad, calculatedAmount)
    moved = moved or 0
    if not ok or moved < calculatedAmount then
        log(string.format("Fluid transfer incomplete (%d / %d L). Not returning item.", moved, calculatedAmount))
        lastStatus = nil
        return PROBLEM
    end

    log("Returning item")
    itemT.transferItem(itemSides.input, itemSides.interface, 1, itemSlot)

    log("Done")
    print("--------------------------------------------------")
    lastStatus = nil
    return OK
end

-- ==================================================

if chat then chat.setName(chatName) else print("No Chat Box found - alerts disabled") end
print("Scanning for fluids and items... (Ctrl+C to stop)\n")

-- Redstone trigger (optional): any redstone change on a Redstone I/O / redstone card wakes the script
local useRedstone = component.isAvailable("redstone")
if useRedstone then
    print("Redstone trigger enabled")
else
    print("No Redstone I/O found - polling every " .. pollDelay .. "s")
end

local function wakeFilter(name)
    return name == "interrupted" or name == "redstone_changed"
end

local problemSince = nil   -- uptime when the current run of problems started
local alerted = false

while true do
    local success, result = pcall(tick)

    if not success then
        if tostring(result):find("interrupted", 1, true) then break end
        status("ERROR: " .. tostring(result))
        result = PROBLEM
    end
    flushStatus()

    if result == PROBLEM then
        problemSince = problemSince or computer.uptime()
        if not alerted and computer.uptime() - problemSince >= alertAfter then
            log("Sending alert")
            if chat then chat.say(chatMsg) end
            alerted = true
        end
    else
        problemSince = nil
        if result == OK and alerted then
            if chat then chat.say(chatRecover) end
            alerted = false
        end
    end

    -- After a successful cycle check again right away. While waiting on something
    -- (interface filling, module consuming) poll quickly. While idle, sleep until a
    -- redstone change if a Redstone I/O is connected, with a slow backup check.
    local delay
    if result == OK then
        delay = 0.05
    elseif result == IDLE and useRedstone then
        delay = idleCheck
    else
        delay = pollDelay
    end

    -- Wakes on timeout, redstone change or Ctrl+C
    local ok, ev = pcall(event.pullFiltered, delay, wakeFilter)
    if not ok or ev == "interrupted" then break end
end

print("\nStopped.")
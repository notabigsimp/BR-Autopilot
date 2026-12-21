-- BR Autopilot: adaptive-driving script for British Railway (Roblox).
-- GUI shell and custom loading screen ported from SCR-Autopilot (scrap.luau).

local env = getgenv()
local previous = env.BRAutopilot
if previous and previous.destroy then previous.destroy() end
-- Instance-backed shutdown survives per-execution getgenv views.
local playerGui = game:GetService("Players").LocalPlayer:WaitForChild("PlayerGui")
local oldShutdown = playerGui:FindFirstChild("BRAutopilotShutdown")
if oldShutdown and oldShutdown:IsA("BindableEvent") then oldShutdown:Fire(); oldShutdown:Destroy() end
-- Recover GUI remnants left by an older version whose Unload failed.
-- Only remove ScreenGuis containing this script's exact window frame.
local staleGuis = {}
for _, item in ipairs(game:GetService("CoreGui"):GetDescendants()) do
    if item:IsA("Frame") and item.Name == "BR Autopilot"
        and item.Parent and item.Parent:IsA("ScreenGui") then
        staleGuis[item.Parent] = true
    end
end
for gui in pairs(staleGuis) do gui:Destroy() end
local shutdown = Instance.new("BindableEvent")
shutdown.Name = "BRAutopilotShutdown"
shutdown.Parent = playerGui

-- DRIVING CONTROLLER: runs inside the game's own Luau VM (British Railway keeps its
-- driving state in an actor-less VM separate from the executor's). It talks to the GUI
-- only through attributes on the Link instance: Cfg* attributes in, St* attributes out.
local CONTROLLER_SOURCE = [==[
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local holder = Players.LocalPlayer:WaitForChild("PlayerGui"):FindFirstChild("BRAutopilotShutdown")
local link = holder and holder:FindFirstChild("Link")
if not link then return end

local genv = (getgenv and getgenv()) or _G
if genv.BRAutopilotController and genv.BRAutopilotController.stop then pcall(genv.BRAutopilotController.stop) end
local self = { alive = true }
genv.BRAutopilotController = self

local M = game.ReplicatedFirst.src.Modules
local TH = require(M.Gameplay.TrainHandling)
local Inputs = require(M.Core.Inputs)
local Triggers = require(M.Core.Triggers)
local Handler = require(M.Core.Inputs.Handler)
local Sensors = require(M.Gameplay.TrainHandling.Core.Sensors)
local ActivityQueue = require(M.Gameplay.TrainHandling.ActivityQueue)
local si = TH.signalInfo

-- Units: game speeds are mph; signalInfo distances are miles; 2640 studs = 1 mile.
local MILE = 1609.34
local STUD = MILE / 2640
local PLAN_BRAKE = 0.5        -- service brake level the speed curves are planned with
local MAX_BRAKE = 0.8         -- full service (above 0.81 the game treats it as emergency)
local SIGNAL_MARGIN = 12      -- metres short of a red signal (the game's "near" zone is 30 m)
local SIGNAL_MIN_MARGIN = 3   -- closest approach to a red signal when a stop board lies before it
local DOOR_BOARD_TOLERANCE = 3 -- metres short of the board at which a stopped train may still open doors
local MARKER_MARGIN = 0.4     -- metres short of a platform stop board (reached within ~1 m)
local BUFFER_MARGIN = 1.5     -- metres short of the buffer-stop sensor
local LIMIT_MARGIN = 0        -- mph below each limit (the game only penalises limit + 6)

local connections, cleanups = {}, {}
local function cfg(name, default) local v = link:GetAttribute(name) if v == nil then return default end return v end
local function out(name, value) if link.Parent then link:SetAttribute(name, value) end end

-- Live train table (u143) and physics handler (u132) are the upvalues of getStoppingDistance.
local function trainAndPhysics()
    local ok1, tr = pcall(debug.getupvalue, si.getStoppingDistance, 1)
    local ok2, ph = pcall(debug.getupvalue, si.getStoppingDistance, 2)
    if not (ok1 and ok2) or type(tr) ~= "table" or type(ph) ~= "table" then return end
    if not tr.model or not tr.speed or not ph.profile then return end
    return tr, ph
end

-- Door state lives in toggleDoors' upvalues: 3 closing, 4 in station, 5 doors open, 15 utils, 16 departure time.
local toggleDoorsFn
do
    local entry = Handler._callbacks and Handler._callbacks["Toggle Doors"]
    local cb = entry and entry.callback
    local fn = type(cb) == "table" and cb.fn or cb
    if type(fn) == "function" then
        local ok, inner = pcall(debug.getupvalue, fn, 1)
        if ok and type(inner) == "function" then toggleDoorsFn = inner end
    end
end
local function doorState()
    if not toggleDoorsFn then return nil end
    -- Keep false values: "doors closed" is false, and `ok and v or nil` would turn it into nil.
    local up = function(i) local ok, v = pcall(debug.getupvalue, toggleDoorsFn, i) if ok then return v end return nil end
    local closing, inStation, open, utils, departAt = up(3), up(4), up(5), up(15), up(16)
    if type(inStation) ~= "boolean" or type(open) ~= "boolean" then return nil end
    local now = (type(utils) == "table" and type(utils.tick) == "function") and utils:tick() or os.time()
    return { inStation = inStation, open = open, closing = closing == true,
        departReady = type(departAt) ~= "number" or departAt <= now }
end

-- Wrap the game's LimitWarning sensor handler so warnings that apply to this train are seen.
local pendingWarning
local sensorTable = select(2, pcall(debug.getupvalue, Sensors.add, 1))
local originalWarning = type(sensorTable) == "table" and sensorTable.front and sensorTable.front.LimitWarning
if type(originalWarning) == "function" then
    local wrapper
    wrapper = function(a1, a2, a3, ...)
        local results = table.pack(pcall(originalWarning, a1, a2, a3, ...))
        for i = 1, 6 do
            local ok, v = pcall(debug.getupvalue, originalWarning, i)
            if ok and type(v) == "table" and type(v.newLimit) == "number"
                and type(v.currentTime) == "number" and math.abs(tick() - v.currentTime) < 1 then
                pendingWarning = { limit = v.newLimit, at = os.clock() }
            end
        end
        if not results[1] then error(results[2], 0) end
        return table.unpack(results, 2, results.n)
    end
    sensorTable.front.LimitWarning = wrapper
    table.insert(cleanups, function()
        if sensorTable.front.LimitWarning == wrapper then sensorTable.front.LimitWarning = originalWarning end
    end)
end

-- Cancel AWS shortly after it sounds; clearAWS is a no-op when nothing is active.
local function onAws()
    if self.alive and cfg("CfgEnabled", false) and cfg("CfgCancelAws", true) then
        task.delay(0.4, function() if self.alive then pcall(Triggers.call, Triggers, "AWS") end end)
    end
end
Triggers:add("AWSVisual", onAws)
table.insert(cleanups, function() Triggers:remove("AWSVisual", onAws) end)

-- Power-up uses the same functions the game's "No power" prompt buttons call.
local powerFns = {}
for _, name in ipairs({ "toggleEngine", "toggleBattery", "togglePantograph" }) do
    local ok, fn = pcall(filtergc, "function", { Name = name }, true)
    if ok and type(fn) == "function" then powerFns[name] = fn end
end
local nextPowerAttempt = 0
local function powerUp(ph)
    if os.clock() < nextPowerAttempt then return end
    nextPowerAttempt = os.clock() + 5
    local okT, types = pcall(ph.getPowerTypes, ph)
    types = okT and type(types) == "table" and types or {}
    local action
    if types.OHLE and not ph.pantoState then action = "togglePantograph"
    elseif types.Battery and not ph.batteryState and ph:getBatteryPercent() > 0 then action = "toggleBattery"
    elseif types.Diesel and not ph.engineSounds and not ph.engineState then action = "toggleEngine" end
    if action and powerFns[action] then pcall(powerFns[action]) end
    return action
end

-- Stopping maths built on the game's own braking model (metres, mph).
local function stopDist(ph, v, b)
    if v <= 0 then return 0 end
    local ok, d = pcall(ph.getStoppingDistance, ph, v, b)
    return (ok and type(d) == "number") and d or v * v * 0.06
end
local function allowedSpeed(ph, d, vt)
    if d <= 0 then return vt end
    local base = stopDist(ph, vt, PLAN_BRAKE)
    local lo, hi = vt, 200
    for _ = 1, 14 do
        local mid = (lo + hi) / 2
        if stopDist(ph, mid, PLAN_BRAKE) - base <= d then lo = mid else hi = mid end
    end
    return lo
end
local function requiredBrake(ph, v, d, vt)
    if v <= vt then return 0 end
    if d <= 0.05 then return MAX_BRAKE end
    if stopDist(ph, v, MAX_BRAKE) - stopDist(ph, vt, MAX_BRAKE) > d then return MAX_BRAKE end
    local lo, hi = 0.02, MAX_BRAKE
    for _ = 1, 12 do
        local mid = (lo + hi) / 2
        if stopDist(ph, v, mid) - stopDist(ph, vt, mid) > d then lo = mid else hi = mid end
    end
    return hi
end

-- Signal aspects: 0 is danger for every head. Caution = not clear (AWS's own clear test).
local function signalCaution(kind, st)
    if st == 0 then return false end
    if kind == "ShuntSignal" then return false end
    if kind == "TwoAspect" then return false end
    return st <= 1
end

-- Speed-limit sensors ahead (streamed ~2000 studs out). Direction-specific: look vector along travel.
local function geometry(tr)
    local bogies = tr.bogies
    if type(bogies) ~= "table" or #bogies < 2 then return end
    local front, rear = bogies[1], bogies[#bogies]
    if tr.reversed then front, rear = rear, front end
    if typeof(front) ~= "Instance" or typeof(rear) ~= "Instance" then return end
    local heading = (front.Position - rear.Position) * Vector3.new(1, 0, 1)
    if heading.Magnitude < 1 then return end
    return front.Position, heading.Unit
end
local function sensorLimit(tr, part)
    return (tr.canTilt and part:GetAttribute("EPSLimit")) or part:GetAttribute("Limit")
end
local function limitSensorsAhead(tr)
    local pos, heading = geometry(tr)
    if not pos then return {} end
    local found = {}
    for _, part in ipairs(CollectionService:GetTagged("Sensors")) do
        if part.Name == "SpeedLimit" and part:IsA("BasePart") and part.CFrame.LookVector:Dot(heading) > 0.7 then
            local rel = (part.Position - pos) * Vector3.new(1, 0, 1)
            local fwd = rel:Dot(heading)
            local lat = (rel - heading * fwd).Magnitude
            local limit = sensorLimit(tr, part)
            if type(limit) == "number" and fwd > 0 and fwd < 2600 then
                table.insert(found, { fwd = fwd, lat = lat, limit = limit })
            end
        end
    end
    return found
end

-- Controls: write values already on the game's notch grid so its snapping leaves them alone.
local function quantThrottle(t)
    local steps = Inputs:getThrottleSteps()
    t = math.clamp(t, 0, 1)
    if steps and steps > 0 then return math.round(t * steps) / steps end
    return t < 0.1 and 0 or t
end
local function quantBrake(b)
    local steps = Inputs:getBrakeSteps()
    b = math.clamp(b, 0, MAX_BRAKE)
    if b <= 0 then return 0 end
    if steps and steps >= 2 then
        local q = math.round(b * 1.25 * (steps - 1)) * 0.8 / (steps - 1)
        if q <= 0 then q = 0.8 / (steps - 1) end
        return q
    end
    return math.max(b, 0.1)
end
local function apply(tr, throttle, brake, target)
    local kind = Inputs:getThrottleType()
    if kind == "SpeedSet" then
        local top = tr.maxSpeed or 100
        local wanted = (brake > 0 and target < 1) and 0 or math.clamp(target / top, 0, 1)
        if math.abs(Inputs:getSpeedTarget() - wanted) > 1e-3 then Inputs:setSpeedTarget(wanted) end
        return
    end
    local t, b = quantThrottle(throttle), quantBrake(brake)
    if t > 0 then b = 0 end
    if kind == "T" then
        if Inputs.tap.state:get() ~= 3 then Inputs.tap.state:set(3) end
        if Inputs.tap.displayVal:get() ~= 3 then Inputs.tap.displayVal:set(3) end
        if Inputs.tap.outputThrottle:get() ~= t then Inputs.tap.outputThrottle:set(t) end
        if Inputs:getThrottle() ~= t then Inputs:setThrottle(t) end
        if Inputs:getBrake() ~= b then Inputs:setBrake(b) end
        return
    end
    local value = t > 0 and t or -b
    local current = kind == "C" and Inputs:getCBTC() or (Inputs:getThrottle() - Inputs:getBrake())
    if math.abs(current - value) > 1e-3 then Inputs:setThrottleBrakeValue(value) end
end

local previousAssists
local doorCooldown, stoppedSince, doorsOpenedAt = 0, nil, nil
local lastNextStn, markerSeen = nil, false
local lastSensorScan, cachedSensors = 0, {}
local wasEnabled = false

local function fmtSignal()
    local kind, st, d = si.signalType:get(), si.signalState:get(), si.dist:get() * MILE
    if kind == "" or d <= 0 then return "—" end
    local aspect = st == 0 and "RED" or (signalCaution(kind, st) and "CAUTION" or "CLEAR")
    return string.format("%s %s %dm", tostring(si.signalId:get()), aspect, math.floor(d))
end

local function step(dt)
    local enabled = cfg("CfgEnabled", false)
    local tr, ph = trainAndPhysics()
    if not enabled then
        if wasEnabled then
            wasEnabled = false
            if tr then pcall(apply, tr, 0, (tr.speed < 0.5) and PLAN_BRAKE or 0, 0) end
            if previousAssists ~= nil then si.stopAssistsEnabled:set(previousAssists); previousAssists = nil end
        end
        out("StStatus", "Disabled")
        return
    end
    if not wasEnabled then
        wasEnabled = true
        previousAssists = si.stopAssistsEnabled:get()
        -- markerDist is only computed while stop assists are on.
        if not previousAssists then si.stopAssistsEnabled:set(true) end
    end
    if not tr then out("StStatus", "Waiting for a train"); return end

    local v = math.max(0, tr.speed)
    local userMax = cfg("CfgMaxSpeed", 0)
    -- Aim for the line limit itself. The game's physics stops traction at maxSpeed + 0.5 and clamps
    -- speed at maxSpeed + 5 without penalty, so the train settles at its top speed on the flat
    -- and can use that margin downhill.
    local cruise = (tr.limit or 999) - LIMIT_MARGIN
    if userMax and userMax > 0 then cruise = math.min(cruise, userMax) end
    cruise = math.max(cruise, 0)
    local constraints = {}
    local function add(d, vt, why) table.insert(constraints, { d = d, v = math.max(0, vt), why = why }) end

    -- Speed limits ahead.
    if pendingWarning and (tr.limit or 999) <= pendingWarning.limit + 1 then pendingWarning = nil end
    if os.clock() - lastSensorScan > 0.25 then lastSensorScan = os.clock(); cachedSensors = limitSensorsAhead(tr) end
    local warnMatched = false
    for _, s in ipairs(cachedSensors) do
        local target = s.limit - LIMIT_MARGIN
        if target < cruise then
            local onLine = s.lat <= 3 + s.fwd * 0.012
            local matchesWarning = pendingWarning and s.limit == pendingWarning.limit and s.lat <= 40 + s.fwd * 0.25
            if onLine or matchesWarning then
                add(s.fwd * STUD - 3, target, "Limit " .. s.limit)
                if matchesWarning then warnMatched = true end
            end
        end
    end
    if pendingWarning and not warnMatched then cruise = math.min(cruise, pendingWarning.limit - LIMIT_MARGIN) end

    -- Platform stop board state (read first: a board just before a red signal changes where to stop).
    local nextStn = si.nextStn:get()
    if nextStn ~= lastNextStn then lastNextStn = nextStn; markerSeen = false end
    local markerD = (si.markerDist and si.markerDist:get() or 0) * MILE
    local stopping = not si.hasStopped:get() and ActivityQueue.getRemainingRouteLength() > 0

    -- Next signal.
    local kind, st, sigD = si.signalType:get(), si.signalState:get(), si.dist:get() * MILE
    if kind ~= "" and sigD > 0 then
        if st == 0 then
            -- Normally stop well short of a red signal, but when the platform's stop board sits
            -- in front of it, run up to the board (keeping 3 m clear of the signal).
            local margin = SIGNAL_MARGIN
            local boardDue = stopping and si.renderMarker and si.renderMarker:get()
            if boardDue and markerD > 0 and markerD < sigD - SIGNAL_MIN_MARGIN then margin = SIGNAL_MIN_MARGIN end
            add(sigD - margin, 0, "Red signal")
        elseif signalCaution(kind, st) then add(sigD, cfg("CfgCautionSpeed", 45), "Caution signal") end
    end

    -- Platform stop board and buffers.
    if stopping and markerD > 0 then markerSeen = true; add(markerD - MARKER_MARGIN, 0, "Stop at " .. tostring(nextStn)) end
    -- renderMarker stays on while the stop board is in range, and markerDist drops to 0 once the
    -- board is reached (within ~1 m), so this holds even straight after a reload.
    local boardShown = stopping and si.renderMarker and si.renderMarker:get()
    local markerReached = (boardShown or (stopping and markerSeen)) and markerD <= 1
    if markerReached then add(0, 0, "At " .. tostring(nextStn)) end
    local bufferD = (si.bufferDist and si.renderBuffer and si.renderBuffer:get()) and si.bufferDist:get() * MILE or 0
    if bufferD > 0 then add(bufferD - BUFFER_MARGIN, 0, "Buffer stop") end

    -- Station dwell: hold the brake while the doors are open, until the stop is completed.
    local doors = doorState()
    if doors and doors.open then add(0, 0, "Loading at " .. tostring(nextStn)) end

    -- Pick the most restrictive braking curve.
    local target, active = cruise, nil
    for _, c in ipairs(constraints) do
        local allow = allowedSpeed(ph, c.d, c.v)
        if allow < target then target, active = allow, c end
    end

    local throttle, brake = 0, 0
    local statusText
    local locked = Inputs:getThrottleLocked()
    if target < 0.3 and v < 0.6 then
        brake = PLAN_BRAKE
        statusText = active and active.why or "Holding"
    elseif active and v >= target - 0.5 then
        brake = math.clamp(requiredBrake(ph, v, active.d, active.v) * 1.08, 0.1, MAX_BRAKE)
        statusText = "Braking: " .. active.why
    elseif v > cruise + 0.5 then
        brake = math.clamp((v - cruise) * 0.12, 0.15, MAX_BRAKE)
        statusText = "Slowing for limit"
    else
        local err = target - v
        local ok, hold = pcall(ph.getThrottleNeededForConstantSpeed, ph, v)
        hold = ok and hold or 0.3
        throttle = err > 4 and 1 or math.clamp(hold + err * 0.3, 0, 1)
        if err < 0.4 and throttle < 0.1 then throttle = 0 end
        -- Coast just under a braking curve instead of flicking between power and brake.
        if active and err < 1.5 then throttle = 0 end
        statusText = active and ("Approaching: " .. active.why) or "Running"
    end
    if locked and throttle > 0 then throttle = 0; brake = PLAN_BRAKE; statusText = "Controls locked" end
    if Inputs.states.DRA:get() and throttle > 0 then statusText = "DRA is set - release it to depart" end
    if throttle > 0 and not ph:isPowered() then
        local action = cfg("CfgAutoPower", true) and powerUp(ph)
        if action then statusText = "Powering up (" .. (action:gsub("^toggle", "")) .. ")"
        elseif ph.engineSounds or ph.engineState or ph.pantoState or ph.batteryState then statusText = "Waiting for power"
        else statusText = "No power - start the engine or raise the pantograph" end
    end
    apply(tr, throttle, brake, target)

    -- Automatic doors.
    if cfg("CfgAutoDoors", true) and doors and os.clock() > doorCooldown and v <= 0 then
        -- Open only at the stop board; stations without a board (no marker shown) open where stopped.
        local nearBoard = boardShown and markerD <= DOOR_BOARD_TOLERANCE
        if not doors.open and doors.inStation and (markerReached or nearBoard or (stopping and not boardShown and not markerSeen))
            and Inputs:getOverallThrottle() < 0 then
            stoppedSince = stoppedSince or os.clock()
            if os.clock() - stoppedSince > 0.8 then
                doorCooldown = os.clock() + 2
                pcall(toggleDoorsFn)
                doorsOpenedAt = os.clock()
            end
        elseif doors.open and not doors.closing and doors.departReady
            and os.clock() - (doorsOpenedAt or 0) > 6 and ActivityQueue.getRemainingRouteLength() > 0 then
            doorCooldown = os.clock() + 2
            pcall(toggleDoorsFn)
        end
    end
    if v > 0 then stoppedSince = nil end
    if doors and doors.open then statusText = doors.departReady and "Closing doors" or "Loading passengers" end

    out("StStatus", statusText)
    out("StSpeed", math.floor(v * 10 + 0.5) / 10)
    out("StLimit", tr.limit or 0)
    out("StTarget", math.floor(target * 10 + 0.5) / 10)
    out("StThrottle", math.floor((throttle > 0 and throttle or -brake) * 100 + 0.5) / 100)
    out("StSignal", fmtSignal())
    out("StNext", nextStn and string.format("%s%s", tostring(nextStn), markerD > 0 and string.format(" %dm", math.floor(markerD)) or "") or "—")
    out("StMode", tostring(Inputs:getThrottleType()))
end

function self.stop()
    if not self.alive then return end
    self.alive = false
    for _, c in ipairs(connections) do c:Disconnect() end
    for _, fn in ipairs(cleanups) do pcall(fn) end
    if wasEnabled then
        local tr = trainAndPhysics()
        if tr then pcall(apply, tr, 0, (tr.speed < 0.5) and PLAN_BRAKE or 0, 0) end
        if previousAssists ~= nil then pcall(function() si.stopAssistsEnabled:set(previousAssists) end) end
    end
    if genv.BRAutopilotController == self then genv.BRAutopilotController = nil end
end

-- Automatic wipers. Weather sets workspace.RainIntensity (0..1) on the client; any rain above 0
-- puts droplets on the glass. The wiper speed (0..3) is upvalue 3 of the "Wipers" input callback,
-- whose upvalues are: 1 train, 2 UserInputService, 3 speed, 4 HUD buttons, 5 animationHandler.
-- The speed is set directly, the way the game's own code does it, rather than by stepping the
-- callback: stepping wraps through 3 on the way to 0, depends on Shift being held, and the game
-- never stops the animation when the cycle reaches 0, so the blades would keep sweeping at full
-- speed. It only acts when the wanted speed or the train changes (the game resets the speed to 0
-- for each new train), so a manual change by the player is left alone until the rain changes.
do
    local entry = Handler._callbacks and Handler._callbacks["Wipers"]
    local cb = entry and entry.callback
    local wiperFn = type(cb) == "table" and cb.fn or cb
    local function upvalue(i)
        local ok, v = pcall(debug.getupvalue, wiperFn, i)
        if ok then return v end
    end
    local function wiperSpeed()
        local v = upvalue(3)
        return type(v) == "number" and v or nil
    end
    local function setWipers(tr, speed)
        local buttons, anim = upvalue(4), upvalue(5)
        pcall(debug.setupvalue, wiperFn, 3, speed)
        local button = type(buttons) == "table" and buttons.Wipers
        if button and button.activationState then pcall(button.activationState.set, button.activationState, speed > 0 and "on" or "off") end
        local model = tr.wipers[tr.reversed and #tr.wipers or 1]
        local animId = typeof(model) == "Instance" and model:GetAttribute("AnimID")
        if animId and type(anim) == "table" then
            pcall(anim.updateProperties, animId, speed, true, true)
            if speed == 0 then pcall(anim.setTime, animId, 0, true) end
        end
    end
    local function wantedSpeed(rain, current)
        -- Hysteresis so light drizzle around a threshold does not flick the wipers.
        if rain >= 0.75 or (current == 3 and rain >= 0.65) then return 3 end
        if rain >= 0.4 or (current >= 2 and rain >= 0.3) then return 2 end
        if rain >= 0.08 or (current >= 1 and rain >= 0.03) then return 1 end
        return 0
    end
    local lastWanted, lastModel = nil, nil
    task.spawn(function()
        while self.alive do
            if not cfg("CfgAutoWipers", false) then
                lastWanted = nil
            elseif type(wiperFn) == "function" and wiperSpeed() ~= nil then
                local rain = workspace:GetAttribute("RainIntensity") or 0
                local tr = trainAndPhysics()
                if tr and type(tr.wipers) == "table" and #tr.wipers > 0 then
                    if tr.model ~= lastModel then lastModel = tr.model; lastWanted = nil end
                    local wanted = wantedSpeed(rain, lastWanted or 0)
                    if wanted ~= lastWanted then
                        if wiperSpeed() ~= wanted then setWipers(tr, wanted) end
                        lastWanted = wanted
                    end
                end
                out("StWipers", string.format("rain %.2f, wipers %s", rain, tostring(wiperSpeed())))
            end
            task.wait(1)
        end
    end)
end

table.insert(connections, RunService.Heartbeat:Connect(function(dt)
    if not self.alive then return end
    if not link.Parent then self.stop(); return end
    local ok, err = pcall(step, dt)
    if not ok then out("StStatus", "Controller error: " .. tostring(err)) end
end))
table.insert(connections, link.AncestryChanged:Connect(function() if not link.Parent then self.stop() end end))
out("StReady", true)
]==]

-- STARTUP: the Rayfield main window stays compact until initialization finishes.
local startup = {}
do
    local tweenService = game:GetService("TweenService")
    local runService = game:GetService("RunService")
    local connections, tweens = {}, {}
    local closed, face, title, stage, track, pulse, shownAt
    local show, oldClipping, childVisibility
    local loadingSize = UDim2.fromOffset(320, 134)
    local function animate(item, info, properties)
        local tween = tweenService:Create(item, info, properties)
        table.insert(tweens, tween)
        tween:Play()
        return tween
    end
    function startup:close()
        if closed then return end
        closed = true
        for _, tween in ipairs(tweens) do tween:Cancel() end
        for _, connection in ipairs(connections) do connection:Disconnect() end
        local window = self.window
        if window and not window.unloaded then
            if show then window.Show = show end
            if oldClipping ~= nil then window.main.ClipsDescendants = oldClipping end
            if face then window:DestroySubtree(face); face = nil end
        end
    end
    function startup:stage(text)
        if stage and not closed then stage.Text = text end
    end
    -- Gen2 has no loading-screen option. Suppress only its new startup logo.
    local existing = {}
    for _, root in ipairs({ game:GetService("CoreGui"), playerGui }) do
        for _, item in ipairs(root:GetDescendants()) do
            if item:IsA("ScreenGui") then existing[item] = true end
        end
        table.insert(connections, root.DescendantAdded:Connect(function(item)
            setthreadidentity(8)
            if item:IsA("ImageLabel") and item.Name == "Banner" and item.Size == UDim2.fromOffset(262, 60) then
                local screen = item:FindFirstAncestorOfClass("ScreenGui")
                if screen and not existing[screen] then item.Visible = false end
            end
        end))
    end
    table.insert(connections, shutdown.Event:Connect(function()
        startup:close()
        if startup.window and not startup.window.unloaded then startup.window:Unload() end
    end))
    function startup:attach(window)
        self.window = window
        if closed then window:Unload(); return false end
        show = window.Show
        assert(type(show) == "function" and type(window._firstShow) == "function", "Unsupported Rayfield startup API")
        -- Hold Gen2's delayed auto-show and keyboard toggle while controls are built.
        window.Show = function() end
        oldClipping = window.main.ClipsDescendants
        childVisibility = {}
        for _, child in ipairs(window.main:GetChildren()) do
            if child:IsA("GuiObject") then childVisibility[child] = child.Visible; child.Visible = false end
        end
        window.drag.drag.Visible = false
        local function create(class, properties, theme)
            return window:Create(class, properties, theme)
        end
        face = create("Frame", {
            Name = "StartupContent", BackgroundTransparency = 1, Size = UDim2.fromScale(1, 1),
            ZIndex = 20, Parent = window.main,
        })
        title = create("TextLabel", {
            Position = UDim2.fromOffset(24, 22), Size = UDim2.new(1, -48, 0, 26),
            BackgroundTransparency = 1, Text = window.name, TextSize = 20, TextTransparency = 1,
            TextXAlignment = Enum.TextXAlignment.Left, ZIndex = 21, Parent = face,
        }, { FontFace = "TitleFont", TextColor3 = "TitlingColor" })
        stage = create("TextLabel", {
            Position = UDim2.fromOffset(24, 56), Size = UDim2.new(1, -48, 0, 20),
            BackgroundTransparency = 1, Text = "Loading interface", TextSize = 12, TextTransparency = 1,
            TextXAlignment = Enum.TextXAlignment.Left, ZIndex = 21, Parent = face,
        }, { FontFace = "Font", TextColor3 = "TitlingColor" })
        track = create("Frame", {
            Position = UDim2.fromOffset(24, 100), Size = UDim2.new(1, -48, 0, 3),
            BackgroundColor3 = Color3.fromRGB(48, 48, 48), BackgroundTransparency = 1,
            BorderSizePixel = 0, ClipsDescendants = true, ZIndex = 21, Parent = face,
        })
        create("UICorner", { CornerRadius = UDim.new(1, 0), Parent = track })
        local indicator = create("Frame", {
            Position = UDim2.fromScale(-0.3, 0), Size = UDim2.fromScale(0.3, 1),
            BackgroundColor3 = Color3.fromRGB(190, 190, 190), BorderSizePixel = 0,
            ZIndex = 22, Parent = track,
        })
        window.main.Size = UDim2.fromOffset(270, 0)
        window.main.BackgroundTransparency = 1
        window.main.ClipsDescendants = true
        window.main.Visible = true
        shownAt = os.clock()
        -- Render the initial state before using the same growth motion as Gen2.
        runService.RenderStepped:Wait()
        runService.RenderStepped:Wait()
        if closed or window.unloaded then return false end
        local entrance = animate(window.main, TweenInfo.new(0.5, Enum.EasingStyle.Exponential,
            Enum.EasingDirection.InOut), { Size = loadingSize, BackgroundTransparency = 0 })
        entrance.Completed:Wait()
        if closed or window.unloaded then return false end
        local fade = TweenInfo.new(0.2, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
        animate(title, fade, { TextTransparency = 0 })
        animate(stage, fade, { TextTransparency = 0.35 })
        local contentFade = animate(track, fade, { BackgroundTransparency = 0 })
        pulse = animate(indicator, TweenInfo.new(1.1, Enum.EasingStyle.Sine,
            Enum.EasingDirection.InOut, -1), { Position = UDim2.fromScale(1, 0) })
        -- Begin Autopilot initialization only after the entire entrance is visible.
        contentFade.Completed:Wait()
        return not closed and not window.unloaded
    end
    function startup:finish()
        local window = self.window
        if closed or not window or window.unloaded then self:close(); return end
        local remaining = 1.5 - (os.clock() - shownAt)
        if remaining > 0 then task.wait(remaining) end
        if closed or window.unloaded then self:close(); return end
        -- Remove only loading content. The same main Frame remains on screen.
        self:close()
        for child, visible in pairs(childVisibility) do child.Visible = visible end
        window:Show()
    end
    function startup:fail()
        local window = self.window
        if closed or not window or window.unloaded or not face then self:close(); return false end
        for _, tween in ipairs(tweens) do tween:Cancel() end
        track.Visible = false
        window.main.Size = loadingSize
        window.main.BackgroundTransparency = 0
        title.Text = "Couldn't load Autopilot"
        title.TextTransparency = 0
        stage.Text = "Check the executor console for details."
        stage.TextTransparency = 0.35
        local close = window:Create("TextButton", {
            Position = UDim2.fromOffset(24, 91), Size = UDim2.new(1, -48, 0, 28),
            BackgroundColor3 = Color3.fromRGB(40, 40, 40), BorderSizePixel = 0,
            Text = "Close", TextSize = 12, ZIndex = 21, Parent = face,
        }, { FontFace = "Font", TextColor3 = "TitlingColor" })
        window:Create("UICorner", { CornerRadius = UDim.new(0, 8), Parent = close })
        table.insert(connections, close.Activated:Connect(function()
            startup:close()
            if not window.unloaded then window:Unload() end
        end))
        return true
    end
end

local startupOk, startupError = xpcall(function()
local Rayfield = loadstring(game:HttpGet("https://sirius.menu/gen2"))()
local window = Rayfield:CreateWindow({ name = "BR Autopilot", subtitle = "v0.1.0", sidebarLayout = false, showName = "BR Autopilot", showIcon = 129821264902164 })
-- RAYFIELD BACKGROUNDS: shifted gradients can render as hard black bands.
-- Use solid window/popup surfaces and one shared solid tile colour.
do
    local elementGradient = window.theme.ElementGradient
    if typeof(elementGradient) == "ColorSequence" then
        local points = elementGradient.Keypoints
        local solid = ColorSequence.new(points[#points].Value)
        -- Newly created controls inherit this theme value.
        window.theme.ElementGradient = solid
        -- Rayfield's own settings controls already exist inside CreateWindow.
        for instance, properties in pairs(window.themeProperties) do
            if instance:IsA("UIGradient") and properties.Color == "ElementGradient" then
                instance.Color = solid
            end
        end
    end
    local function solidBackground(frame)
        if typeof(frame) ~= "Instance" then return end
        frame.BackgroundColor3 = Color3.fromRGB(23, 23, 23)
        for _, child in ipairs(frame:GetChildren()) do
            if child:IsA("UIGradient") then child.Enabled = false end
        end
    end
    solidBackground(window.main)
    if window.bottomFade then window.bottomFade.Visible = false end
    local createPopup = window.Popup
    window.Popup = function(self, ...)
        local popup = createPopup(self, ...)
        if popup then solidBackground(popup.card) end
        return popup
    end
end
-- END RAYFIELD BACKGROUNDS
if not startup:attach(window) then return end
startup:stage("Building controls")

local tab = window:CreateTab({ name = "Autopilot", icon = 129821264902164 })
local misc = window:CreateTab({ name = "Misc", icon = 77809595764614 })
local diagnostics = window:CreateTab({ name = "Diagnostics", icon = 97570727772308 })

local state = { alive = true, enabled = false, mode = "Disabled", confirmationPopup = nil }
env.BRAutopilot = state

local status = tab:CreateText({ name = "Operating status", text = "Disabled" })
local health = diagnostics:CreateText({ name = "Runtime health", text = "Waiting for updates." })
local console = diagnostics:CreateConsole({ name = "Results", height = 280, follow = true, maxLines = 250 })

-- Signal/deferred callbacks need their executor GUI capabilities refreshed.
-- Dynamic data also bypasses Gen2's locale binding.
local function setLiveText(control, text)
    setthreadidentity(8)
    if control.text == text and control.body.Text == text then return end
    control.text = text
    control.body.Text = text
    control.body.Visible = text ~= ""
end
local function log(message)
    if not state.alive then return end
    setthreadidentity(8)
    console:Append(string.format("[%s] %s", os.date("%H:%M:%S"), message))
end
local function setStatus(message)
    if not state.alive then return end
    setLiveText(status, message)
    if message ~= state.mode then state.mode = message; log(message) end
end
local function notify(message)
    if not state.alive then return end
    window:Notify({ title = "BR Autopilot", content = message, duration = 6 })
end
state.log, state.setStatus, state.notify, state.setLiveText = log, setStatus, notify, setLiveText

-- DRIVING: the controller runs in the game's own VM; this side only configures and reads it.
local shutdownHolder = shutdown
local link = Instance.new("Configuration")
link.Name = "Link"
link:SetAttribute("CfgEnabled", false)
link:SetAttribute("CfgMaxSpeed", 0)
link:SetAttribute("CfgCautionSpeed", 45)
link:SetAttribute("CfgAutoDoors", true)
link:SetAttribute("CfgCancelAws", true)
link:SetAttribute("CfgAutoPower", true)
link:SetAttribute("CfgAutoWipers", false)
link.Parent = shutdownHolder

-- Find the game's VM without loading modules into the others: requiring TrainHandling in a
-- foreign VM runs its UI setup there and leaves duplicate HUD panels behind.
local function findGameThread()
    local probeKey = "BRAutopilotProbe"
    -- The game's VM is usually the actor-less thread, but some sessions report an actor for it,
    -- so every thread is probed (the probe itself loads nothing), actor-less ones first.
    local threads = {}
    for _, thread in ipairs((getactorthreads and getactorthreads()) or {}) do
        if not getactorfromthread or getactorfromthread(thread) == nil then table.insert(threads, 1, thread)
        else table.insert(threads, thread) end
    end
    for index, thread in ipairs(threads) do
        do
            link:SetAttribute(probeKey, nil)
            pcall(run_on_thread, thread, ([[
                local ok, hit = pcall(filtergc, "table", { Keys = { "signalInfo", "redHold" } }, true)
                local holder = game:GetService("Players").LocalPlayer.PlayerGui:FindFirstChild("BRAutopilotShutdown")
                local link = holder and holder:FindFirstChild("Link")
                if link then link:SetAttribute("%s", ok and hit ~= nil and %d or -1) end
            ]]):format(probeKey, index))
            local deadline = os.clock() + 0.5
            while link:GetAttribute(probeKey) == nil and os.clock() < deadline do task.wait() end
            if link:GetAttribute(probeKey) == index then link:SetAttribute(probeKey, nil); return thread end
        end
    end
    link:SetAttribute(probeKey, nil)
    local ok, hit = pcall(filtergc, "table", { Keys = { "signalInfo", "redHold" } }, true)
    if ok and hit then return "local" end
end

local controllerStarted = false
local function startController()
    if controllerStarted then return true end
    local thread = findGameThread()
    if not thread then return false, "British Railway's driving module was not found." end
    if thread == "local" then
        local fn, err = loadstring(CONTROLLER_SOURCE)
        if not fn then return false, err end
        task.spawn(fn)
    else
        run_on_thread(thread, CONTROLLER_SOURCE)
    end
    local deadline = os.clock() + 3
    while not link:GetAttribute("StReady") and os.clock() < deadline do task.wait() end
    if not link:GetAttribute("StReady") then return false, "The driving controller did not start." end
    controllerStarted = true
    log("Driving controller attached")
    return true
end

local tiles = {}
for _, entry in ipairs({ { "speed", "Speed / target" }, { "signal", "Next signal" }, { "stop", "Next stop" }, { "control", "Controls" } }) do
    tiles[entry[1]] = tab:CreateText({ name = entry[2], text = "—" })
end

local function setAutopilot(value)
    if not state.alive then return end
    if value then
        local ok, err = startController()
        if not ok then setStatus("Unavailable: " .. tostring(err)); notify(tostring(err)); return end
    end
    state.enabled = value
    link:SetAttribute("CfgEnabled", value)
    if not value then setStatus("Disabled") end
end
state.setAutopilot = setAutopilot
tab:CreateToggle({ name = "Autopilot", value = false, forgetState = true,
    description = "Drive automatically: obeys speed limits and stops at red signals, stop boards and buffers.",
    callback = setAutopilot })
tab:CreateSlider({ name = "Maximum speed", range = { 0, 125 }, increment = 1, value = 0, suffix = " mph",
    description = "Extra speed cap. 0 follows the line speed limit.",
    callback = function(value) link:SetAttribute("CfgMaxSpeed", value) end })
tab:CreateSlider({ name = "Caution signal speed", range = { 10, 125 }, increment = 1, value = 45, suffix = " mph",
    description = "Speed to be down to at a single or double yellow signal. Red signals always mean a stop.",
    callback = function(value) link:SetAttribute("CfgCautionSpeed", value) end })
tab:CreateToggle({ name = "Operate doors at stations", value = true,
    description = "Open the doors at each stop and close them once the dwell time is over.",
    callback = function(value) link:SetAttribute("CfgAutoDoors", value) end })
tab:CreateToggle({ name = "Power up automatically", value = true,
    description = "Start the engine, switch on the battery or raise the pantograph when the train has no power.",
    callback = function(value) link:SetAttribute("CfgAutoPower", value) end })
tab:CreateToggle({ name = "Acknowledge AWS", value = true,
    callback = function(value) link:SetAttribute("CfgCancelAws", value) end })

local function setAutoWipers(value)
    if not state.alive then return end
    if value then
        local ok, err = startController()
        if not ok then notify(tostring(err)); return end
    end
    link:SetAttribute("CfgAutoWipers", value)
end
state.setAutoWipers = setAutoWipers
misc:CreateToggle({ name = "Automatic wipers", value = false,
    description = "Turn the wipers on while it rains (faster in heavy rain) and off when it stops.",
    callback = setAutoWipers })

local lastTileUpdate = 0
state.linkConnection = game:GetService("RunService").Heartbeat:Connect(function()
    if not state.alive or not state.enabled or os.clock() - lastTileUpdate < 0.2 then return end
    lastTileUpdate = os.clock()
    local a = function(name) return link:GetAttribute(name) end
    setStatus(tostring(a("StStatus") or "Waiting for the controller"))
    setLiveText(tiles.speed, string.format("%s / %s mph (limit %s)", tostring(a("StSpeed") or "—"), tostring(a("StTarget") or "—"), tostring(a("StLimit") or "—")))
    setLiveText(tiles.signal, tostring(a("StSignal") or "—"))
    setLiveText(tiles.stop, tostring(a("StNext") or "—"))
    local control = a("StThrottle") or 0
    setLiveText(tiles.control, string.format("%s %d%%  [%s]", control >= 0 and "Power" or "Brake", math.floor(math.abs(control) * 100 + 0.5), tostring(a("StMode") or "?")))
end)
state.link = link

diagnostics:CreateButton({ name = "Copy result to clipboard", callback = function()
    local ok, copied = pcall(function() return console:Copy() end)
    notify(ok and copied and "Results copied to clipboard." or "Clipboard copy failed.")
end })
diagnostics:CreateButton({ name = "Clear results", callback = function() console:Clear() end })

local elapsed = 0
local connection = game:GetService("RunService").Heartbeat:Connect(function(dt)
    if not state.alive then return end
    elapsed += dt
    if elapsed < 1 then return end
    elapsed = 0
    setLiveText(health, string.format("Mode: %s\nUpdated: %s", state.mode, os.date("%H:%M:%S")))
end)

-- TERMINATION ANIMATION: runtime teardown finishes before the window closes.
local function unloadWindow(animate)
    if window.unloaded then return end
    if animate ~= true or window.hidden or window.animating or not window.main.Visible then
        window:Unload()
        return
    end
    local tweenService = game:GetService("TweenService")
    local ok, err = pcall(function()
        -- Disconnect UI input before yielding, so no controls can restart stopped work.
        window.animating = true
        window._revealing = true
        window.hidden = true
        for _, item in ipairs(window.connections) do item:Disconnect() end
        if window.drag then window.drag.drag.Visible = false end
        local fade = TweenInfo.new(0.18, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
        for _, item in ipairs(window.main:GetDescendants()) do
            local properties
            if item:IsA("TextLabel") or item:IsA("TextButton") or item:IsA("TextBox") then
                properties = { TextTransparency = 1, TextStrokeTransparency = 1, BackgroundTransparency = 1 }
            elseif item:IsA("ImageLabel") or item:IsA("ImageButton") then
                properties = { ImageTransparency = 1, BackgroundTransparency = 1 }
            elseif item:IsA("GuiObject") then
                properties = { BackgroundTransparency = 1 }
            elseif item:IsA("UIStroke") or item:IsA("UIShadow") then
                properties = { Transparency = 1 }
            end
            if properties then tweenService:Create(item, fade, properties):Play() end
        end
        task.wait(fade.Time)
        if window.unloaded then return end
        for _, child in ipairs(window.main:GetChildren()) do
            if child:IsA("GuiObject") then child.Visible = false end
        end
        window.main.ClipsDescendants = true
        local targetWidth = math.max(0, window.main.AbsoluteSize.X - 50)
        local disappear = tweenService:Create(window.main, TweenInfo.new(0.4,
            Enum.EasingStyle.Exponential, Enum.EasingDirection.InOut), {
                Size = UDim2.fromOffset(targetWidth, 0), BackgroundTransparency = 1,
            })
        disappear:Play()
        disappear.Completed:Wait()
    end)
    -- An animation error must never prevent the GUI from being removed.
    if not window.unloaded then window:Unload() end
    if not ok then warn("BR Autopilot closing animation failed: " .. tostring(err)) end
end
-- END TERMINATION ANIMATION

local shutdownConnection
state.destroy = function(animate)
    if not state.alive then return end
    -- Termination is independent of UI callbacks: teardown continues even if a widget is gone.
    state.alive = false; state.enabled = false
    state.mode = "Terminated"
    if state.confirmationPopup then state.confirmationPopup:Close(); state.confirmationPopup = nil end
    connection:Disconnect()
    if state.linkConnection then state.linkConnection:Disconnect(); state.linkConnection = nil end
    if shutdownConnection then shutdownConnection:Disconnect(); shutdownConnection = nil end
    -- Destroying the link stops the in-game controller and hands the controls back.
    pcall(function() link:SetAttribute("CfgEnabled", false) end)
    task.wait(0.1)
    pcall(function() link:Destroy() end)
    shutdown:Destroy()
    if env.BRAutopilot == state then env.BRAutopilot = nil end
    local ok, err = pcall(function() unloadWindow(animate) end)
    if not ok then warn("BR Autopilot GUI unload failed: " .. tostring(err)) end
end
shutdownConnection = shutdown.Event:Connect(function() state.destroy() end)

local function confirmTermination()
    if not state.alive then return end
    if state.confirmationPopup and not state.confirmationPopup._closed then return end
    local popup = window:Popup({
        title = "⚠ Terminate Script?",
        content = "This removes the GUI and stops all Autopilot work. Hold the red button for 2 seconds to quit. Release early to cancel the hold.",
        dismissable = false,
        options = {
            { text = "Cancel", style = "neutral" },
            { text = "HOLD TO TERMINATE", style = "danger" },
        },
    })
    state.confirmationPopup = popup
    local footer = popup.card:FindFirstChild("Footer")
    local danger
    for _, child in ipairs(footer:GetChildren()) do
        if child:IsA("Frame") and child.LayoutOrder == 2 then danger = child end
    end
    local interact = danger:FindFirstChildOfClass("TextButton")
    local label = danger:FindFirstChildOfClass("TextLabel")
    -- Replace the default click-to-close behavior on the danger option only.
    for _, item in ipairs(getconnections(interact.MouseButton1Click)) do window:Disconnect(item) end
    local heldInput, started
    local function resetHold()
        heldInput = nil; started = nil
        if not popup._closed then label.Text = "HOLD TO TERMINATE" end
    end
    local function connect(signal, callback)
        table.insert(popup._connections, window:Connect(signal, callback))
    end
    connect(interact.InputBegan, function(input)
        if popup._closed or not state.alive or heldInput then return end
        if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
            heldInput = input; started = os.clock()
        end
    end)
    connect(game:GetService("UserInputService").InputEnded, function(input)
        if input == heldInput or input.UserInputType == Enum.UserInputType.MouseButton1 then resetHold() end
    end)
    connect(interact.MouseLeave, resetHold)
    connect(game:GetService("UserInputService").WindowFocusReleased, resetHold)
    connect(game:GetService("RunService").Heartbeat, function()
        if popup._closed or not state.alive or state.confirmationPopup ~= popup or not started then return end
        if heldInput.UserInputState == Enum.UserInputState.End or heldInput.UserInputState == Enum.UserInputState.Cancel then
            resetHold(); return
        end
        if heldInput.UserInputType == Enum.UserInputType.Touch then
            local point, origin, size = heldInput.Position, interact.AbsolutePosition, interact.AbsoluteSize
            if point.X < origin.X or point.X > origin.X + size.X or point.Y < origin.Y or point.Y > origin.Y + size.Y then
                resetHold(); return
            end
        end
        local remaining = 2 - (os.clock() - started)
        label.Text = string.format("HOLD… %.1fs", math.max(0, remaining))
        if remaining <= 0 then resetHold(); state.destroy(true) end
    end)
end

diagnostics:CreateDivider({ text = "DANGER ZONE" })
local terminateButton = diagnostics:CreateButton({
    name = "⚠ TERMINATE SCRIPT",
    description = "WARNING: Quits the script and removes the GUI. Confirmation requires a 2-second hold.",
    callback = confirmTermination,
})
-- Gen2 exposes the button's backing instances; style only this danger action.
terminateButton.main.BackgroundColor3 = Color3.fromRGB(190, 35, 45)
for _, child in ipairs(terminateButton.main:GetChildren()) do
    if child:IsA("UIGradient") then child.Color = ColorSequence.new(Color3.new(1, 1, 1)) end
end
terminateButton.title.TextColor3 = Color3.new(1, 1, 1)
terminateButton.stroke.Color = Color3.fromRGB(255, 90, 100)

log("Ready. Enable Autopilot only after the train has loaded.")
startup:stage("Ready")
startup:finish()
end, function(err) return debug.traceback(tostring(err), 2) end)

if not startupOk then
    local running = env.BRAutopilot
    if running and type(running.destroy) == "function" then pcall(running.destroy) end
    if not startup:fail() and startup.window and not startup.window.unloaded then
        pcall(function() startup.window:Unload() end)
    end
    warn("BR Autopilot startup failed: " .. tostring(startupError))
end
-- END STARTUP

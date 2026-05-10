-- NischMotion Telemetry Client (NUI WebSocket)
--
-- Reads vehicle telemetry via GTA V natives every frame, computes
-- local-frame acceleration, sends to NUI page which relays via
-- WebSocket to NischMotion on localhost.
--
-- Works on ANY FiveM server — client-only, no server component needed.

local G       = 9.80665
local DEG2RAD = math.pi / 180.0
local SEND_INTERVAL = 16 -- ms (~60 Hz, WebSocket has no event overflow)

local prevVelX, prevVelY, prevVelZ = 0, 0, 0
local prevPitch, prevRoll, prevYaw = 0, 0, 0
local prevTime     = 0
local hasPrev      = false
local lastSendTime = 0

local function wrapDelta(diff)
    while diff >  180 do diff = diff - 360 end
    while diff < -180 do diff = diff + 360 end
    return diff
end

local function normalize(x, y, z)
    local len = math.sqrt(x*x + y*y + z*z)
    if len < 0.0001 then return 1, 0, 0 end
    local inv = 1 / len
    return x*inv, y*inv, z*inv
end

-- /time <hour> command (e.g. /time 12, /time off to stop)
local frozenHour = nil

RegisterCommand("time", function(source, args)
    if args[1] == "off" then
        frozenHour = nil
        print("[NischTelemetry] Time unfrozen")
    else
        frozenHour = tonumber(args[1]) or 12
        print("[NischTelemetry] Time frozen to " .. frozenHour .. ":00")
    end
end, false)

Citizen.CreateThread(function()
    while true do
        Citizen.Wait(0)
        if frozenHour then
            NetworkOverrideClockTime(frozenHour, 0, 0)
        end
    end
end)

-- /car <model> command (e.g. /car sultan, /car adder)
RegisterCommand("car", function(source, args)
    local model = args[1] or "sultan"
    local hash = GetHashKey(model)
    RequestModel(hash)
    Citizen.CreateThread(function()
        while not HasModelLoaded(hash) do Citizen.Wait(10) end
        local ped = PlayerPedId()
        local pos = GetEntityCoords(ped, true)
        local car = CreateVehicle(hash, pos.x + 3, pos.y, pos.z, GetEntityHeading(ped), true, false)
        SetPedIntoVehicle(ped, car, -1)
        SetModelAsNoLongerNeeded(hash)
    end)
end, false)

Citizen.CreateThread(function()
    while true do
        Citizen.Wait(0) -- every frame

        local ped = PlayerPedId()
        local now = GetGameTimer()

        if not IsPedInAnyVehicle(ped, false) then
            if now - lastSendTime >= SEND_INTERVAL then
                lastSendTime = now
                SendNUIMessage({ type = "telemetry", inVehicle = false })
            end
            hasPrev = false
            goto continue
        end

        local veh = GetVehiclePedIsIn(ped, false)
        if veh == 0 then
            if now - lastSendTime >= SEND_INTERVAL then
                lastSendTime = now
                SendNUIMessage({ type = "telemetry", inVehicle = false })
            end
            hasPrev = false
            goto continue
        end

        -- Read natives
        local pitchDeg, rollDeg, yawDeg = table.unpack(GetEntityRotation(veh, 2))
        local velX, velY, velZ = table.unpack(GetEntityVelocity(veh))
        local fwdX, fwdY, fwdZ = table.unpack(GetEntityForwardVector(veh))
        local posX, posY, posZ = table.unpack(GetEntityCoords(veh, true))

        local speed       = GetEntitySpeed(veh)
        local rpm         = GetVehicleCurrentRpm(veh)
        local gear        = GetVehicleCurrentGear(veh)
        local steeringDeg = GetVehicleSteeringAngle(veh)
        local throttle    = math.max(0, math.min(1, GetVehicleThrottleOffset(veh)))
        local brake       = GetControlNormal(0, 72)
        local handbrake   = IsControlPressed(0, 76) and 1 or 0

        -- Build local frame: forward / right / up
        local rollRad = rollDeg * DEG2RAD

        local rfX, rfY, rfZ
        if math.abs(fwdZ) > 0.99 then
            rfX, rfY, rfZ = -fwdZ, 0, fwdX
        else
            rfX, rfY, rfZ = fwdY, -fwdX, 0
        end
        rfX, rfY, rfZ = normalize(rfX, rfY, rfZ)

        local ufX = rfY * fwdZ - rfZ * fwdY
        local ufY = rfZ * fwdX - rfX * fwdZ
        local ufZ = rfX * fwdY - rfY * fwdX

        local cr = math.cos(rollRad)
        local sr = math.sin(rollRad)

        local rightX = rfX * cr + ufX * sr
        local rightY = rfY * cr + ufY * sr
        local rightZ = rfZ * cr + ufZ * sr

        local upX = ufX * cr - rfX * sr
        local upY = ufY * cr - rfY * sr
        local upZ = ufZ * cr - rfZ * sr

        -- Acceleration & angular velocity
        local surge, sway, heave = 0, 0, 0
        local pitchRate, rollRate, yawRate = 0, 0, 0

        if hasPrev then
            local dt = (now - prevTime) / 1000.0
            if dt > 0.001 and dt < 0.2 then
                local rawAx = (velX - prevVelX) / dt
                local rawAy = (velY - prevVelY) / dt
                local rawAz = (velZ - prevVelZ) / dt

                local dotFwd   = rawAx * fwdX   + rawAy * fwdY   + rawAz * fwdZ
                local dotRight = rawAx * rightX  + rawAy * rightY + rawAz * rightZ
                local dotUp    = rawAx * upX     + rawAy * upY    + rawAz * upZ

                surge = dotFwd   + G * fwdZ
                sway  = dotRight + G * rightZ
                heave = dotUp    + G * (upZ - 1)

                pitchRate = wrapDelta(pitchDeg - prevPitch) / dt
                rollRate  = wrapDelta(rollDeg  - prevRoll)  / dt
                yawRate   = wrapDelta(yawDeg   - prevYaw)   / dt
            end
        end

        prevVelX, prevVelY, prevVelZ = velX, velY, velZ
        prevPitch, prevRoll, prevYaw = pitchDeg, rollDeg, yawDeg
        prevTime = now
        hasPrev  = true

        -- Send to NUI for WebSocket relay (throttled)
        if now - lastSendTime >= SEND_INTERVAL then
            lastSendTime = now
            SendNUIMessage({
                type = "telemetry",
                inVehicle = true,
                pitch = pitchDeg,
                roll  = rollDeg,
                yaw   = yawDeg,
                pitchRate = pitchRate,
                rollRate  = rollRate,
                yawRate   = yawRate,
                surge = surge,
                sway  = sway,
                heave = heave,
                speed = speed,
                rpm   = rpm,
                gear  = gear,
                steering = steeringDeg,
                throttle = throttle,
                brake    = brake,
                handbrake = handbrake,
                velX = velX, velY = velY, velZ = velZ,
                posX = posX, posY = posY, posZ = posZ,
            })
        end

        ::continue::
    end
end)

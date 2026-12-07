local busy = false
local autoActive = false
local nearbySamples = {}
local watchingClosest = false
local preferenceKey = 'nearby_shifting_enabled'
local preference = GetResourceKvpInt(preferenceKey)
local persistentEnabled = preference ~= -1
local motorcycleClass = 8
local shiftRadius = 250.0

local function log(message)
    print('[npc_shifting_manualtransmission_fivem] ' .. message)
end

local function npcDriver(vehicle)
    if vehicle == 0 or not DoesEntityExist(vehicle) then
        return 0
    end
    if not IsThisModelACar(GetEntityModel(vehicle)) and GetVehicleClass(vehicle) ~= motorcycleClass then
        return 0
    end
    local driver = GetPedInVehicleSeat(vehicle, -1)
    if driver == 0 or IsPedAPlayer(driver) then
        return 0
    end
    return driver
end

local function hasControl(vehicle)
    local networked = NetworkGetEntityIsNetworked(vehicle)
    if networked == false or networked == 0 then return true end

    local control = NetworkHasControlOfEntity(vehicle)
    return control == true or control == 1
end

local function findTarget()
    local player = PlayerPedId()
    local occupied = GetVehiclePedIsIn(player, false)
    if npcDriver(occupied) ~= 0 then
        return occupied
    end

    local position = GetEntityCoords(player)
    local nearest, distance = 0, shiftRadius
    for _, vehicle in ipairs(GetGamePool('CVehicle')) do
        if npcDriver(vehicle) ~= 0 and hasControl(vehicle) and GetEntitySpeed(vehicle) >= 3.0 then
            local candidateDistance = #(GetEntityCoords(vehicle) - position)
            if candidateDistance <= distance then
                nearest, distance = vehicle, candidateDistance
            end
        end
    end
    return nearest
end

local function setGear(vehicle, gear)
    SetVehicleNextGear(vehicle, gear)
    SetVehicleCurrentGear(vehicle, gear)
end

local function runProbe(writeGear)
    local vehicle = findTarget()
    if vehicle == 0 then
        log(('No moving NPC car or motorcycle under local control within %g m.'):format(shiftRadius))
        return
    end
    local driver = npcDriver(vehicle)
    local started = GetGameTimer()
    log(('vehicle=%d model=%s mode=%s'):format(vehicle, tostring(GetEntityModel(vehicle)),
        writeGear and 'upshift' or 'observe'))

    local function sample(label)
        if npcDriver(vehicle) ~= driver then
            log('Stopped because the NPC driver or vehicle changed.')
            return
        end
        local gear = GetVehicleCurrentGear(vehicle)
        local speed = GetEntitySpeed(vehicle)
        log(('%s +%dms gear=%d next=%d rpm=%.3f speed=%.1f km/h control=%s'):format(
            label, GetGameTimer() - started, gear, GetVehicleNextGear(vehicle),
            GetVehicleCurrentRpm(vehicle), speed * 3.6, tostring(hasControl(vehicle))))
        return gear, speed
    end

    for index = 1, 5 do
        if index > 1 then Wait(250) end
        if not sample('baseline') then return end
    end

    if writeGear then
        local gear, speed = sample('pre-write')
        if not gear then return end
        if not hasControl(vehicle) or speed < 3.0 or gear < 1 or gear >= GetVehicleHighGear(vehicle) then
            log('Upshift skipped. Need local control, forward motion, and a higher available gear.')
            return
        end
        local target = gear + 1
        log(('Commanding one upshift from %d to %d.'):format(gear, target))
        setGear(vehicle, target)
        if not sample('immediate') then return end
        Wait(0)
        if not sample('next-frame') then return end
    end

    for _ = 1, 8 do
        Wait(250)
        if not sample('follow-up') then return end
    end
    log('Probe finished.')
end

local function updateAutomaticGear(vehicle, state, now, quiet)
    local gear = GetVehicleCurrentGear(vehicle)
    if gear < 1 or gear ~= GetVehicleNextGear(vehicle) then
        return 'gearUnavailable'
    end

    local rpm = GetVehicleCurrentRpm(vehicle)
    local speed = GetEntitySpeed(vehicle)
    local elapsed = now - state.lastShift
    local target
    if rpm >= 0.82 and speed >= 5.0 then
        if gear >= GetVehicleHighGear(vehicle) then return 'topGear' end
        if elapsed < 650 then return 'cooldown' end
        target = gear + 1
    elseif gear > 1 and (rpm < 0.36 or speed < 2.0) then
        if gear == 2 and speed > 20.0 / 3.6 then return 'firstGearSpeed' end
        if elapsed < 1250 then return 'cooldown' end
        local currentRatio = math.abs(GetVehicleGearRatio(vehicle, gear))
        local lowerRatio = math.abs(GetVehicleGearRatio(vehicle, gear - 1))
        if currentRatio == 0 or lowerRatio == 0 or rpm * lowerRatio / currentRatio > 0.72 then
            return 'downshiftRatio'
        end
        target = gear - 1
    else
        return 'hold'
    end

    setGear(vehicle, target)
    state.lastShift = now
    if not quiet then
        log(('auto vehicle=%d %d -> %d rpm=%.3f speed=%.1f km/h'):format(vehicle, gear, target, rpm, speed * 3.6))
    end
    return 'shift'
end

local function runAutomatic()
    local vehicle = findTarget()
    if vehicle == 0 or not hasControl(vehicle) then
        log('No eligible NPC car or motorcycle under local control.')
        return
    end

    local driver = npcDriver(vehicle)
    local started = GetGameTimer()
    local state = { lastShift = started }
    log(('Automatic test started for vehicle=%d, up to 60 seconds.'):format(vehicle))

    while autoActive and GetGameTimer() - started < 60000 do
        if npcDriver(vehicle) ~= driver or not hasControl(vehicle) then
            log('Automatic test ended because the driver, vehicle, or local control changed.')
            return
        end
        if #(GetEntityCoords(vehicle) - GetEntityCoords(PlayerPedId())) > shiftRadius then
            log(('Automatic test ended because the vehicle left the %g m test range.'):format(shiftRadius))
            return
        end

        updateAutomaticGear(vehicle, state, GetGameTimer())
        Wait(200)
    end
    log('Automatic test finished.')
end

local function getSkitchCar()
    if GetResourceState('skateboard') == 'started' then
        local ok, car = pcall(function() return exports.skateboard:GetSkitchVehicle() end)
        if ok and car then return car end
    end
    return 0
end

local function getPriorityCar(player)
    local occupied = GetVehiclePedIsIn(player, false)
    return occupied ~= 0 and occupied or getSkitchCar()
end

local function isAmbientTraffic(entity)
    local population = GetEntityPopulationType(entity)
    return population >= 1 and population <= 5 and not IsEntityAMissionEntity(entity)
end

local highwayCruiseKmh = 80.0 * 1.609344

local function trafficCruiseKmh(position)
    local found, _, flags = GetVehicleNodeProperties(position.x, position.y, position.z)
    if found and flags then
        if (flags & 1) ~= 0 then return highwayCruiseKmh * (45 / 125) end
        if (flags & 64) ~= 0 then return highwayCruiseKmh end
    end

    local roadFound, _, _, forwardLanes, backwardLanes = GetClosestRoad(
        position.x, position.y, position.z, 0.0, 1, false)
    if roadFound and math.max(forwardLanes, backwardLanes) >= 2 then
        return highwayCruiseKmh * (85 / 125)
    end
    return highwayCruiseKmh * (65 / 125)
end

local function getRaceCar()
    if GetResourceState('npc-street-race') == 'started' then
        local ok, car = pcall(function() return exports['npc-street-race']:GetActiveRaceVehicle() end)
        if ok and car then return car end
    end
    return 0
end

local function updateTrafficCruise()
    local position = GetEntityCoords(PlayerPedId())
    local skitchCar = getSkitchCar()
    local raceCar = getRaceCar()
    for _, vehicle in ipairs(GetGamePool('CVehicle')) do
        local vehiclePosition = GetEntityCoords(vehicle)
        if vehicle ~= skitchCar and vehicle ~= raceCar and #(vehiclePosition - position) <= 120.0
            and IsThisModelACar(GetEntityModel(vehicle)) then
            local driver = npcDriver(vehicle)
            if driver ~= 0 and hasControl(vehicle) and hasControl(driver)
                and isAmbientTraffic(vehicle) and isAmbientTraffic(driver)
                and GetActiveVehicleMissionType(vehicle) == 1 then
                -- Keep the standard stop-for-traffic style with the road-speed flag clear.
                local targetSpeed = trafficCruiseKmh(vehiclePosition) / 3.6
                -- Ease down when a car leaves a faster road.
                local cruiseSpeed = math.max(targetSpeed, GetEntitySpeed(vehicle) - 5.0)
                SetDriveTaskDrivingStyle(driver, 786603)
                SetDriveTaskMaxCruiseSpeed(driver, cruiseSpeed)
                SetDriveTaskCruiseSpeed(driver, cruiseSpeed)
            end
        end
    end
end

CreateThread(function()
    while true do
        Wait(2000)
        updateTrafficCruise()
    end
end)

local function selectNearbyVehicles(player, position, previous, now)
    local candidates = {}
    local priority = getPriorityCar(player)
    local requestVehicle, requestDistance = 0, shiftRadius
    for _, vehicle in ipairs(GetGamePool('CVehicle')) do
        local distance = #(GetEntityCoords(vehicle) - position)
        if distance <= shiftRadius then
            local driver = npcDriver(vehicle)
            if driver ~= 0 then
                if hasControl(vehicle) then
                    candidates[#candidates + 1] = {
                        vehicle = vehicle, driver = driver, distance = vehicle == priority and -1 or distance
                    }
                elseif vehicle == priority then
                    requestVehicle, requestDistance = vehicle, -1
                elseif distance <= requestDistance and GetEntitySpeed(vehicle) >= 3.0 then
                    local population = GetEntityPopulationType(vehicle)
                    if population >= 1 and population <= 5 then
                        requestVehicle, requestDistance = vehicle, distance
                    end
                end
            end
        end
    end
    if requestVehicle ~= 0 then
        NetworkRequestControlOfEntity(requestVehicle)
    end
    table.sort(candidates, function(a, b) return a.distance < b.distance end)

    local selected = {}
    local count = math.min(#candidates, 8)
    for index = 1, count do
        local candidate = candidates[index]
        local state = previous[candidate.vehicle]
        if not state or state.driver ~= candidate.driver then
            state = { driver = candidate.driver, lastShift = now }
        end
        selected[candidate.vehicle] = state
    end
    return selected, count
end

local function runNearbyAutomatic(persistent)
    local started = GetGameTimer()
    local nextScan = started
    local selected = {}
    local peakCount = 0
    local tracked = {}
    local trackedCount = 0
    local outcomes = {
        shift = 0, hold = 0, topGear = 0, firstGearSpeed = 0,
        downshiftRatio = 0, gearUnavailable = 0, cooldown = 0
    }
    if not persistent then
        log(('Nearby automatic test started, up to 8 NPC vehicles within %g m for 60 seconds.'):format(shiftRadius))
    end

    while autoActive and (persistent or GetGameTimer() - started < 60000) do
        local now = GetGameTimer()
        local player = PlayerPedId()
        local position = GetEntityCoords(player)
        if now >= nextScan then
            local count
            selected, count = selectNearbyVehicles(player, position, selected, now)
            nearbySamples = {}
            peakCount = math.max(peakCount, count)
            nextScan = now + 1000
        end

        for vehicle, state in pairs(selected) do
            if npcDriver(vehicle) ~= state.driver or not hasControl(vehicle)
                or #(GetEntityCoords(vehicle) - position) > shiftRadius then
                selected[vehicle] = nil
                nearbySamples[vehicle] = nil
            else
                local outcome = updateAutomaticGear(vehicle, state, now, persistent)
                nearbySamples[vehicle] = outcome
                if not persistent and not tracked[vehicle] then
                    tracked[vehicle] = true
                    trackedCount = trackedCount + 1
                end
                if not persistent then outcomes[outcome] = outcomes[outcome] + 1 end
            end
        end
        Wait(200)
    end
    nearbySamples = {}
    if persistent then return end
    log(('Nearby automatic test finished. Peak eligible vehicles=%d. Tracked vehicles=%d. Shifts=%d.'):format(
        peakCount, trackedCount, outcomes.shift))
    log(('Sample outcomes: hold=%d topGear=%d firstGearSpeed=%d downshiftRatio=%d gearUnavailable=%d cooldown=%d'):format(
        outcomes.hold, outcomes.topGear, outcomes.firstGearSpeed, outcomes.downshiftRatio,
        outcomes.gearUnavailable, outcomes.cooldown))
end

local function startProbe(test, ...)
    if busy then
        log('A probe is already running.')
        return
    end
    busy = true
    local args = { ... }
    CreateThread(function()
        local ok, err = pcall(test, table.unpack(args))
        autoActive = false
        busy = false
        if not ok then log('Probe error: ' .. tostring(err)) end
    end)
end

RegisterCommand('npcgearwatch', function() startProbe(runProbe, false) end, false)
RegisterCommand('npcgearshift', function() startProbe(runProbe, true) end, false)

local function toggleAutomatic(test)
    if persistentEnabled then
        log('Persistent shifting is enabled. Run npcgearpersist to turn it off before a timed test.')
        return
    end
    if autoActive then
        autoActive = false
        return
    end
    if busy then
        log('A probe is already running.')
        return
    end
    autoActive = true
    startProbe(test)
end

RegisterCommand('npcgearauto', function() toggleAutomatic(runAutomatic) end, false)
RegisterCommand('npcgearnearby', function() toggleAutomatic(runNearbyAutomatic) end, false)


local function startPersistent()
    autoActive = true
    startProbe(runNearbyAutomatic, true)
    log('Persistent nearby NPC shifting started. Run npcgearpersist status to see the active modes.')
end

RegisterCommand('npcgearpersist', function(_, args)
    local option = args[1]
    if option == 'status' then
        local mode = persistentEnabled and 'all modes' or 'off'
        log(('Persistent shifting: mode=%s running=%s'):format(mode, tostring(persistentEnabled and autoActive)))
        return
    end
    if option == 'off' or (not option and persistentEnabled) then
        if not persistentEnabled then
            log('Persistent nearby NPC shifting is already disabled.')
            return
        end
        persistentEnabled = false
        preference = -1
        SetResourceKvpInt(preferenceKey, preference)
        autoActive = false
        log('Persistent nearby NPC shifting disabled.')
        return
    end
    if option and option ~= 'on' then
        log('Usage: npcgearpersist [on|off|status]')
        return
    end
    if persistentEnabled and autoActive then
        preference = 1
        SetResourceKvpInt(preferenceKey, preference)
        log('Persistent nearby NPC shifting enabled in all modes.')
        return
    end
    if busy then
        log('A probe is already running.')
        return
    end
    persistentEnabled = true
    preference = 1
    SetResourceKvpInt(preferenceKey, preference)
    startPersistent()
end, false)

if persistentEnabled then startPersistent() end


RegisterCommand('npcgearclosest', function()
    if watchingClosest then return end
    watchingClosest = true
    CreateThread(function()
        local position = GetEntityCoords(PlayerPedId())
        local vehicle, distance = 0, shiftRadius
        for _, candidate in ipairs(GetGamePool('CVehicle')) do
            if npcDriver(candidate) ~= 0 then
                local candidateDistance = #(GetEntityCoords(candidate) - position)
                if candidateDistance <= distance then
                    vehicle, distance = candidate, candidateDistance
                end
            end
        end
        if vehicle == 0 then
            log(('Closest check: no NPC-driven car or motorcycle within %g m.'):format(shiftRadius))
        else
            local driver = npcDriver(vehicle)
            for index = 1, 10 do
                if npcDriver(vehicle) ~= driver then break end
                distance = #(GetEntityCoords(vehicle) - GetEntityCoords(PlayerPedId()))
                log(('closest vehicle=%d distance=%.1f m control=%s gear=%d next=%d max=%d rpm=%.3f speed=%.1f km/h outcome=%s'):format(
                    vehicle, distance, tostring(hasControl(vehicle)), GetVehicleCurrentGear(vehicle),
                    GetVehicleNextGear(vehicle), GetVehicleHighGear(vehicle), GetVehicleCurrentRpm(vehicle),
                    GetEntitySpeed(vehicle) * 3.6, nearbySamples[vehicle] or (autoActive and 'not selected' or 'automatic shifting inactive')))
                if index < 10 then Wait(500) end
            end
        end
        watchingClosest = false
    end)
end, false)

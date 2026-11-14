RedTape = {}
RedTape.dir = g_currentModDirectory
RedTape.SaveKey = "RedTape"

source(RedTape.dir .. "src/gui/MenuRedTape.lua")

function RedTape:loadMap()
    g_currentMission.RedTape = self

    MessageType.RT_DATA_UPDATED = nextMessageTypeId()

    self.monthStarted = 0
    self.leaseDeals = {}
    self.constantChecksUpdateIntervalMs = 2000    -- interval for constant checks
    self.constantChecksUpdateTime = 5000          -- initial interval post load
    self.infrequentChecksUpdateIntervalMs = 30000 -- interval for infrequent checks
    self.infrequentChecksUpdateTime = 30000       -- initial interval for infrequent checks
    self.sprayAreaCheckInterval = 500             -- interval for spray area checks
    self.sprayCheckTime = 0                       -- initial time for spray area checks
    self.saltHUDCheckIntervalMs = 2000
    self.saltHUDCheckTime = 2000
    self.fillTypeCache = nil

    g_gui:loadProfiles(RedTape.dir .. "src/gui/guiProfiles.xml")

    local guiRedTape = MenuRedTape.new(g_i18n)
    g_gui:loadGui(RedTape.dir .. "src/gui/MenuRedTape.xml", "menuRedTape", guiRedTape, true)

    RedTape.addIngameMenuPage(guiRedTape, "menuRedTape", { 0, 0, 1024, 1024 },
        RedTape:makeCheckEnabledPredicate(), "pageSettings")
    guiRedTape:initialize()

    self.TaxSystem = RTTaxSystem.new()
    self.SchemeSystem = RTSchemeSystem.new()
    self.PolicySystem = RTPolicySystem.new()
    self.GrantSystem = RTGrantSystem.new()
    self.InfoGatherer = RTInfoGatherer.new()
    self.EventLog = RTEventLog.new()
    self.SaltSchemeHUD = RTSaltSchemeHUD.new()
    self.RedTapeMenu = guiRedTape
    self.didLoadFromXML = false
    self.missionStarted = false
    self.settings = {}

    g_messageCenter:subscribe(MessageType.HOUR_CHANGED, RedTape.hourChanged)
    g_messageCenter:subscribe(MessageType.PERIOD_CHANGED, RedTape.periodChanged)
    g_messageCenter:subscribe(MessageType.PLAYER_FARM_CHANGED, RedTape.playerFarmChanged)

    self:loadFromXMLFile()
    RedTape.injectMenu()

    if g_currentMission:getIsServer() then
        -- Not gated behind cheat commands: this is the recovery hatch for savegames whose
        -- crop rotation history was polluted by the old harvest detection.
        addConsoleCommand("rtResetCropRotation",
            "Clear all recorded crop rotation history so the next evaluation cannot penalise any field. Usage: rtResetCropRotation",
            "consoleCommandResetCropRotation", self)
    end

    if g_addCheatCommands and g_currentMission:getIsServer() then
        addConsoleCommand("rtAddPoints", "Add or remove policy points for current farm. Usage: rtAddPoints amount", "consoleCommandAddPoints", self)
        addConsoleCommand("rtTriggerDemo", "Make a demo scheme available for current farm. Usage: rtTriggerDemo [tractor|brand]", "consoleCommandTriggerDemo", self)
    end
end

function RedTape:delete()
    removeConsoleCommand("rtResetCropRotation")

    if g_addCheatCommands then
        removeConsoleCommand("rtAddPoints")
        removeConsoleCommand("rtTriggerDemo")
    end
end

function RedTape:consoleCommandResetCropRotation()
    if not g_currentMission:getIsServer() then return "Server only" end

    local gatherer = g_currentMission.RedTape.InfoGatherer.gatherers[INFO_KEYS.FARMLANDS]

    local cleared = 0
    for _, farmlandData in pairs(gatherer.data) do
        if #farmlandData.harvestedCropsHistory > 0 then
            cleared = cleared + 1
        end
    end

    g_client:getServerConnection():sendEvent(RTCropRotationResetEvent.new())

    return string.format(
        "Cleared crop rotation history for %d farmland(s). The next crop rotation evaluation will not penalise any field.",
        cleared)
end

function RedTape:consoleCommandAddPoints(amount)
    if not g_currentMission:getIsServer() then return "Server only" end
    local numAmount = tonumber(amount)
    if numAmount == nil then
        return "Usage: rtAddPoints amount (e.g. rtAddPoints 100 or rtAddPoints -50)"
    end
    
    local farm = g_farmManager:getFarmByUserId(g_currentMission.playerUserId)
    if farm == nil or farm.farmId == 0 then
        return "Error: No farm found for current player"
    end

    g_client:getServerConnection():sendEvent(RTPolicyPointsEvent.new(farm.farmId, numAmount, g_i18n:getText("rt_policy_custom")))
    return string.format("Applied %d points to farm %d", numAmount, farm.farmId)
end

function RedTape:consoleCommandTriggerDemo(demoType)
    if not g_currentMission:getIsServer() then return "Server only" end

    demoType = (demoType or "tractor"):lower()
    local schemeIndex
    if demoType == "tractor" then
        schemeIndex = RTSchemeIds.TRACTOR_DEMO
    elseif demoType == "brand" then
        schemeIndex = RTSchemeIds.BRAND_DEMO
    else
        return "Usage: rtTriggerDemo [tractor|brand]"
    end

    local farm = g_farmManager:getFarmByUserId(g_currentMission.playerUserId)
    if farm == nil or farm.farmId == 0 then
        return "Error: No farm found for current player"
    end

    local policySystem = g_currentMission.RedTape.PolicySystem
    local farmTier = policySystem:getProgressForCurrentFarm().tier

    local scheme = RTScheme.new()
    scheme.tier = farmTier
    scheme.schemeIndex = schemeIndex
    if not scheme:initialise() then
        return string.format("Could not create %s demo scheme, see log for details", demoType)
    end

    g_client:getServerConnection():sendEvent(RTSchemeActivatedEvent.new(scheme))
    return string.format("Created %s demo scheme at tier %s", demoType, RTPolicySystem.TIER_NAMES[farmTier])
end

function RedTape:update(dt)
    if self.constantChecksUpdateTime > 0 then
        self.constantChecksUpdateTime = self.constantChecksUpdateTime - dt
    else
        self.InfoGatherer:runConstantChecks()
        self.constantChecksUpdateTime = self.constantChecksUpdateIntervalMs
    end

    if self.infrequentChecksUpdateTime > 0 then
        self.infrequentChecksUpdateTime = self.infrequentChecksUpdateTime - dt
    else
        self.InfoGatherer:runInfrequentChecks()
        self.infrequentChecksUpdateTime = self.infrequentChecksUpdateIntervalMs
    end

    self.SchemeSystem:checkPendingVehicles()

    if g_currentMission:getIsServer() then
        self.InfoGatherer.gatherers[INFO_KEYS.FARMS]:updateSaltSync(dt)
    end

    self.saltHUDCheckTime = self.saltHUDCheckTime - dt
    if self.saltHUDCheckTime <= 0 then
        self.saltHUDCheckTime = self.saltHUDCheckIntervalMs
        self.SaltSchemeHUD:syncVisibility()
    end
end

function RedTape:makeCheckEnabledPredicate()
    return function() return true end
end

function RedTape:hourChanged()
    if (not g_currentMission:getIsServer()) then return end
    local rt = g_currentMission.RedTape

    rt.InfoGatherer:hourChanged()
end

function RedTape:periodChanged()
    local rt = g_currentMission.RedTape
    rt.EventLog:pruneOld()

    if (not g_currentMission:getIsServer()) then return end
    rt.InfoGatherer:periodChanged()
    rt.PolicySystem:periodChanged()
    rt.SchemeSystem:periodChanged()
    rt.TaxSystem:periodChanged()
    rt.GrantSystem:periodChanged()
    rt.InfoGatherer:resetMonthlyData()

    local month = RedTape.periodToMonth(g_currentMission.environment.currentPeriod)
    if month == 6 or month == 12 then
        rt.InfoGatherer:resetBiAnnualData()
    end
end

function RedTape:populateFillTypeCache()
    self.fillTypeCache = {}
    for k, v in pairs(g_fillTypeManager.indexToTitle) do
        self.fillTypeCache[v] = k
    end
end

function RedTape:getFillTypeCache()
    if self.fillTypeCache == nil then
        self:populateFillTypeCache()
    end
    return self.fillTypeCache
end

function RedTape:loadFromXMLFile()
    if (not g_currentMission:getIsServer()) then return end

    local savegameFolderPath = g_currentMission.missionInfo.savegameDirectory;
    if savegameFolderPath == nil then
        savegameFolderPath = ('%ssavegame%d'):format(getUserProfileAppPath(), g_currentMission.missionInfo.savegameIndex)
    end
    savegameFolderPath = savegameFolderPath .. "/"

    if fileExists(savegameFolderPath .. RedTape.SaveKey .. ".xml") then
        local xmlFile = loadXMLFile(RedTape.SaveKey, savegameFolderPath .. RedTape.SaveKey .. ".xml");
        self.monthStarted = getXMLInt(xmlFile, RedTape.SaveKey .. "#monthStarted") or 8
        g_currentMission.RedTape.PolicySystem:loadFromXMLFile(xmlFile)
        g_currentMission.RedTape.SchemeSystem:loadFromXMLFile(xmlFile)
        g_currentMission.RedTape.TaxSystem:loadFromXMLFile(xmlFile)
        g_currentMission.RedTape.GrantSystem:loadFromXMLFile(xmlFile)
        g_currentMission.RedTape.EventLog:loadFromXMLFile(xmlFile)
        g_currentMission.RedTape.InfoGatherer:loadFromXMLFile(xmlFile)

        -- Load settings
        for _, id in pairs(RedTape.menuItems) do
            local setting = RedTape.SETTINGS[id]
            if setting then
                local xmlValueKey = RedTape.SaveKey .. ".settings." .. id .. "#value"
                local defaultValue = setting.values[setting.default]
                local value = defaultValue
                local value_string = tostring(value)

                if hasXMLProperty(xmlFile, xmlValueKey) then
                    if type(defaultValue) == 'number' then
                        value = getXMLFloat(xmlFile, xmlValueKey) or defaultValue

                        if value == math.floor(value) then
                            value_string = tostring(value)
                        else
                            value_string = string.format("%.3f", value)
                        end
                    elseif type(defaultValue) == 'boolean' then
                        local xmlBool = getXMLBool(xmlFile, xmlValueKey)
                        if xmlBool ~= nil then
                            value = xmlBool
                        else
                            value = defaultValue
                        end
                        value_string = tostring(value)
                    end
                end
                g_currentMission.RedTape.settings[id] = value
            end
        end

        self.didLoadFromXML = true

        delete(xmlFile)
    end
end

function RedTape:saveToXmlFile()
    if (not g_currentMission:getIsServer()) then return end

    local savegameFolderPath = g_currentMission.missionInfo.savegameDirectory .. "/"
    if savegameFolderPath == nil then
        savegameFolderPath = ('%ssavegame%d'):format(getUserProfileAppPath(),
            g_currentMission.missionInfo.savegameIndex .. "/")
    end

    local xmlFile = createXMLFile(RedTape.SaveKey, savegameFolderPath .. RedTape.SaveKey .. ".xml", RedTape.SaveKey);

    setXMLInt(xmlFile, RedTape.SaveKey .. "#monthStarted", g_currentMission.RedTape.monthStarted)

    g_currentMission.RedTape.PolicySystem:saveToXmlFile(xmlFile)
    g_currentMission.RedTape.SchemeSystem:saveToXmlFile(xmlFile)
    g_currentMission.RedTape.TaxSystem:saveToXmlFile(xmlFile)
    g_currentMission.RedTape.GrantSystem:saveToXmlFile(xmlFile)
    g_currentMission.RedTape.EventLog:saveToXmlFile(xmlFile)
    g_currentMission.RedTape.InfoGatherer:saveToXmlFile(xmlFile)

    -- Save settings
    for _, id in pairs(RedTape.menuItems) do
        if RedTape.SETTINGS[id] then
            local xmlValueKey = RedTape.SaveKey .. ".settings." .. id .. "#value"
            local value = g_currentMission.RedTape.settings[id]
            if type(value) == 'number' then
                setXMLFloat(xmlFile, xmlValueKey, value)
            elseif type(value) == 'boolean' then
                setXMLBool(xmlFile, xmlValueKey, value)
            end
        end
    end

    saveXMLFile(xmlFile);
    delete(xmlFile);
end

function RedTape:sendInitialClientState(connection, user, farm)
    connection:sendEvent(RTInitialClientStateEvent.new())
end

-- from Courseplay
function RedTape.addIngameMenuPage(frame, pageName, uvs, predicateFunc, insertAfter)
    local targetPosition = 0

    -- remove all to avoid warnings
    for k, v in pairs({ pageName }) do
        g_inGameMenu.controlIDs[v] = nil
    end

    for i = 1, #g_inGameMenu.pagingElement.elements do
        local child = g_inGameMenu.pagingElement.elements[i]
        if child == g_inGameMenu[insertAfter] then
            targetPosition = i + 1;
            break
        end
    end

    g_inGameMenu[pageName] = frame
    g_inGameMenu.pagingElement:addElement(g_inGameMenu[pageName])

    g_inGameMenu:exposeControlsAsFields(pageName)

    for i = 1, #g_inGameMenu.pagingElement.elements do
        local child = g_inGameMenu.pagingElement.elements[i]
        if child == g_inGameMenu[pageName] then
            table.remove(g_inGameMenu.pagingElement.elements, i)
            table.insert(g_inGameMenu.pagingElement.elements, targetPosition, child)
            break
        end
    end

    for i = 1, #g_inGameMenu.pagingElement.pages do
        local child = g_inGameMenu.pagingElement.pages[i]
        if child.element == g_inGameMenu[pageName] then
            table.remove(g_inGameMenu.pagingElement.pages, i)
            table.insert(g_inGameMenu.pagingElement.pages, targetPosition, child)
            break
        end
    end

    g_inGameMenu.pagingElement:updateAbsolutePosition()
    g_inGameMenu.pagingElement:updatePageMapping()

    g_inGameMenu:registerPage(g_inGameMenu[pageName], nil, predicateFunc)

    local iconFileName = Utils.getFilename('images/menuIcon.dds', RedTape.dir)
    g_inGameMenu:addPageTab(g_inGameMenu[pageName], iconFileName, GuiUtils.getUVs(uvs))

    for i = 1, #g_inGameMenu.pageFrames do
        local child = g_inGameMenu.pageFrames[i]
        if child == g_inGameMenu[pageName] then
            table.remove(g_inGameMenu.pageFrames, i)
            table.insert(g_inGameMenu.pageFrames, targetPosition, child)
            break
        end
    end

    g_inGameMenu:rebuildTabList()
end

function RedTape.periodToMonth(period)
    period = period + 2
    if period > 12 then
        period = period - 12
    end
    return period
end

-- Whether the map is in the southern hemisphere (a negative latitude), as vanilla's
-- I18N:formatPeriod decides it.
function RedTape.isSouthern()
    local environment = g_currentMission ~= nil and g_currentMission.environment or nil
    return environment ~= nil and environment.daylight ~= nil and environment.daylight.latitude ~= nil and
        environment.daylight.latitude < 0
end

-- Months from periodToMonth are seasonal: period 1, the first month of spring, is always
-- month 3, and all the seasonal logic (slurry closed period, tax months, scheme windows)
-- works in those. A southern map calls that month September, so for display only the
-- month is moved on six.
function RedTape.getDisplayMonth(month)
    if month == nil or not RedTape.isSouthern() then
        return month
    end
    return (month + 6 - 1) % 12 + 1
end

-- The year to show alongside a seasonal month and the year getActualYear gave for it.
-- getActualYear moves January and February onto the next year; on a southern map the
-- game year starts in September, so January to August (seasonal months 7 to 12, and
-- 1 and 2, which getActualYear has already moved) show the next year.
function RedTape.getDisplayYear(month, year)
    if RedTape.isSouthern() and month ~= nil and month >= 7 then
        return year + 1
    end
    return year
end

-- Takes a seasonal month (see getDisplayMonth)
function RedTape.monthToString(month)
    month = RedTape.getDisplayMonth(month)
    if month == 1 then
        return g_i18n:getText("ui_month1")
    elseif month == 2 then
        return g_i18n:getText("ui_month2")
    elseif month == 3 then
        return g_i18n:getText("ui_month3")
    elseif month == 4 then
        return g_i18n:getText("ui_month4")
    elseif month == 5 then
        return g_i18n:getText("ui_month5")
    elseif month == 6 then
        return g_i18n:getText("ui_month6")
    elseif month == 7 then
        return g_i18n:getText("ui_month7")
    elseif month == 8 then
        return g_i18n:getText("ui_month8")
    elseif month == 9 then
        return g_i18n:getText("ui_month9")
    elseif month == 10 then
        return g_i18n:getText("ui_month10")
    elseif month == 11 then
        return g_i18n:getText("ui_month11")
    elseif month == 12 then
        return g_i18n:getText("ui_month12")
    end
end

function RedTape.tableHasValue(tab, val)
    for _, value in ipairs(tab) do
        if value == val then
            return true
        end
    end
    return false
end

function RedTape.tableHasKey(tab, key)
    return tab[key] ~= nil
end

function RedTape.tableCount(tab)
    local count = 0

    if type(tab) ~= "table" then
        return 0
    end

    for _, _ in pairs(tab) do
        count = count + 1
    end
    return count
end

function RedTape.logWarning(message)
    print("RedTape Warning: " .. tostring(message))
end

-- A store item we can safely offer and spawn: a vehicle whose xml is present and whose brand
-- is installed. Checked from data the store already holds, so no third-party code runs.
function RedTape.isUsableStoreItem(item)
    if item == nil or type(item.xmlFilename) ~= "string" then
        return false
    end
    if string.find(item.xmlFilename, "/pdlc/") then
        return false
    end
    if item.species ~= StoreSpecies.VEHICLE then
        return false
    end
    if item.brandIndex == nil or g_brandManager:getBrandByIndex(item.brandIndex) == nil then
        return false
    end
    return fileExists(item.xmlFilename)
end

function RedTape.getStoreItemBrandTitle(item)
    if item == nil or item.brandIndex == nil then
        return nil
    end
    local brand = g_brandManager:getBrandByIndex(item.brandIndex)
    return brand ~= nil and brand.title or nil
end

-- Brand and name for a store item referenced by a saved xml filename. The item can be missing
-- (its mod was removed since the scheme was offered), so both fall back to something printable.
function RedTape.getStoreItemDisplayInfo(xmlFilename)
    local storeItem = nil
    if type(xmlFilename) == "string" then
        storeItem = g_storeManager:getItemByXMLFilename(xmlFilename)
    end

    local brand = RedTape.getStoreItemBrandTitle(storeItem)
    if brand == nil and storeItem ~= nil then
        brand = storeItem.brandNameRaw
    end

    local name = storeItem ~= nil and storeItem.name or nil
    if name == nil and type(xmlFilename) == "string" then
        name = xmlFilename:match("([^/\\]+)%.xml$")
    end

    return brand or "", name or ""
end

-- Loads one store spec (e.g. "combinations", "fillTypes") without StoreItemUtil.loadSpecsFromXML,
-- which runs every registered spec loader including those added by other mods. Results are
-- cached here rather than written to item.specs, so the shop still loads the full specs itself.
RedTape.storeItemSpecCache = {}
local SPEC_NOT_FOUND = {}

function RedTape.loadStoreItemSpec(item, specName)
    if item == nil or type(item.xmlFilename) ~= "string" then
        return nil
    end
    if item.specs ~= nil then
        return item.specs[specName]
    end

    local itemCache = RedTape.storeItemSpecCache[item.xmlFilename]
    if itemCache == nil then
        itemCache = {}
        RedTape.storeItemSpecCache[item.xmlFilename] = itemCache
    end
    local cached = itemCache[specName]
    if cached ~= nil then
        if cached == SPEC_NOT_FOUND then
            return nil
        end
        return cached
    end
    itemCache[specName] = SPEC_NOT_FOUND

    local specType = g_storeManager:getSpecTypeByName(specName)
    if specType == nil or specType.loadFunc == nil or specType.species ~= item.species then
        return nil
    end
    if item.xmlSchema == nil or not fileExists(item.xmlFilename) then
        return nil
    end

    local xmlFile = XMLFile.load("rtStoreItemSpec", item.xmlFilename, item.xmlSchema)
    if xmlFile == nil then
        return nil
    end
    local value = specType.loadFunc(xmlFile, item.customEnvironment, item.baseDir)
    xmlFile:delete()

    if value ~= nil then
        itemCache[specName] = value
    end
    return value
end

function RedTape.generateId()
    local template = 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'
    return (string.gsub(template, '[xy]', function(c)
        local v = (c == 'x') and math.random(0, 0xf) or math.random(8, 0xb)
        return string.format('%x', v)
    end))
end

function RedTape.getCumulativeMonth()
    local month = RedTape.periodToMonth(g_currentMission.environment.currentPeriod)
    local year = g_currentMission.environment.currentYear - 1

    if month < 3 then
        year = year + 1
    end

    return (year * 12) + month
end

-- Never below 1, so it is always safe to divide by
function RedTape.getDaysPerPeriod()
    return math.max(1, g_currentMission.environment.daysPerPeriod or 1)
end

function RedTape.getElapsedMonths()
    return RedTape.getCumulativeMonth() - g_currentMission.RedTape.monthStarted
end

function RedTape.getActualYear()
    local month = RedTape.periodToMonth(g_currentMission.environment.currentPeriod)
    local year = g_currentMission.environment.currentYear

    if month < 3 then
        year = year + 1
    end

    return year
end

function RedTape.getGridPosition(x, y, z, gridSize)
    gridSize = gridSize or 10

    local gridX = math.floor(x / gridSize) * gridSize + gridSize / 2
    local gridY = math.floor(y / gridSize) * gridSize + gridSize / 2
    local gridZ = math.floor(z / gridSize) * gridSize + gridSize / 2

    return gridX, gridY, gridZ
end

--- Collect the world space bounding boxes of every placeable manure heap area.
--- A manure heap holds its manure in the terrain height density map, exactly like
--- manure tipped on open ground, so anything inside these boxes is already counted
--- through the heap's own fill level and must not be counted again by the ground scan.
function RedTape.getManureHeapAreas()
    local areas = {}

    local placeableSystem = g_currentMission and g_currentMission.placeableSystem
    if placeableSystem == nil then
        return areas
    end

    for _, placeable in pairs(placeableSystem.placeables) do
        local spec = placeable.spec_manureHeap
        local heap = spec ~= nil and spec.manureHeap or nil
        if heap ~= nil and heap.area ~= nil and heap.area.isAvailable then
            local sx, _, sz = getWorldTranslation(heap.area.start)
            local wx, _, wz = getWorldTranslation(heap.area.width)
            local hx, _, hz = getWorldTranslation(heap.area.height)
            -- The area is a parallelogram defined by three corners, the fourth is implied
            local ox, oz = wx + hx - sx, wz + hz - sz

            table.insert(areas, {
                minX = math.min(sx, wx, hx, ox),
                maxX = math.max(sx, wx, hx, ox),
                minZ = math.min(sz, wz, hz, oz),
                maxZ = math.max(sz, wz, hz, oz)
            })
        end
    end

    return areas
end

--- Exclude a vehicle from FS25_AdvancedDamageSystem processing. Scheme vehicles are
--- not owned by the player, so they cannot be repaired or serviced when ADS drains
--- their battery or breaks them down.
function RedTape.setADSExcluded(vehicle, excluded)
    local spec = vehicle.spec_AdvancedDamageSystem
    if spec == nil then
        return
    end

    -- Preferred path: ADS' own setter also syncs to clients and persists the flag
    -- in the savegame, so the exclusion survives a save/load round trip.
    if vehicle.setADSUserExcluded ~= nil then
        vehicle:setADSUserExcluded(excluded)
        return
    end

    -- Fallback for older ADS versions without the setter.
    spec.isExcludedVehicle = excluded
end

-- Fill types that a tedder can convert into something else are, by definition, grass-like
-- forage lying on the ground (grass, meadow, alfalfa, clover and any map specific variant
-- such as FIELDGRASS). Deriving the list from the converter keeps us map agnostic instead
-- of relying on a hardcoded list of base game FruitType constants.
function RedTape.getGrassFillTypes()
    if RedTape.grassFillTypeCache ~= nil then
        return RedTape.grassFillTypeCache
    end

    local cache = {}
    local converter = g_fillTypeManager:getConverterDataByName("TEDDER")
    if converter ~= nil then
        for fromFillType, to in pairs(converter) do
            if to.targetFillTypeIndex ~= nil and to.targetFillTypeIndex ~= fromFillType then
                cache[fromFillType] = true
            end
        end
    end

    RedTape.grassFillTypeCache = cache
    return cache
end

-- Returns the fruit type indices that count as grass/forage. Grass is exempt from crop
-- rotation rules because mowing the same ley several times a year is not a monoculture.
function RedTape.getGrassTypes()
    if RedTape.grassFruitTypeCache ~= nil then
        return RedTape.grassFruitTypeCache
    end

    local result = {}
    local seen = {}

    local function add(fruitTypeIndex)
        if fruitTypeIndex ~= nil and not seen[fruitTypeIndex] then
            seen[fruitTypeIndex] = true
            table.insert(result, fruitTypeIndex)
        end
    end

    local grassFillTypes = RedTape.getGrassFillTypes()
    local fruitTypes = g_fruitTypeManager.fruitTypes
    if fruitTypes == nil and g_fruitTypeManager.getFruitTypes ~= nil then
        fruitTypes = g_fruitTypeManager:getFruitTypes()
    end

    for _, fruitType in pairs(fruitTypes or {}) do
        local fillType = g_fruitTypeManager:getFillTypeByFruitTypeIndex(fruitType.index)
        if fillType ~= nil and grassFillTypes[fillType.index] then
            add(fruitType.index)
        end
    end

    -- Safety net in case the TEDDER converter is missing or a grass fruit does not use a
    -- tedderable fill type. These are nil on maps that remove them, hence the nil check.
    add(FruitType.GRASS)
    add(FruitType.MEADOW)
    add(FruitType.ALFALFA)
    add(FruitType.CLOVER)

    RedTape.grassFruitTypeCache = result
    return result
end

function RedTape:onStartMission()
    MissionManager.getIsMissionWorkAllowed = Utils.overwrittenFunction(MissionManager.getIsMissionWorkAllowed,
        RTMissionManagerExtension.getIsMissionWorkAllowed)
    Farm.changeBalance = Utils.appendedFunction(Farm.changeBalance, RTFarmExtension.changeBalance)

    -- Fruit and fill types are map specific, so drop any cache built for a previous map.
    RedTape.grassFillTypeCache = nil
    RedTape.grassFruitTypeCache = nil

    local rt = g_currentMission.RedTape
    rt.missionStarted = true
    local ig = rt.InfoGatherer
    local farmGatherer = ig.gatherers[INFO_KEYS.FARMS]

    if g_currentMission:getIsServer() then
        -- Initialize RedTape on new game
        if not rt.didLoadFromXML then
            rt.monthStarted = RedTape.getCumulativeMonth()
            local husbandries = g_currentMission.husbandrySystem.placeables
            for _, husbandry in pairs(husbandries) do
                farmGatherer:addProductivityException(husbandry, 24)
            end

            -- Set all settings to their defaults
            for _, id in pairs(RedTape.menuItems) do
                if RedTape.SETTINGS[id] then
                    local defaultValue = RedTape.SETTINGS[id].values[RedTape.SETTINGS[id].default]
                    g_currentMission.RedTape.settings[id] = defaultValue
                end
            end

            rt:periodChanged()
        end

    end
end

function RedTape:draw()
    if g_currentMission.RedTape ~= nil and g_currentMission.RedTape.SaltSchemeHUD ~= nil then
        g_currentMission.RedTape.SaltSchemeHUD:draw()
    end
end

function RedTape:playerFarmChanged()
    g_messageCenter:publish(MessageType.RT_DATA_UPDATED)
end

function RedTape.installSaveHook()
    if RedTape.saveHookInstalled then
        return
    end

    -- Mission00.saveSavegame is inherited from FSBaseMission via metatable, so it is
    -- ALWAYS non-nil even when Mission00 has no override of its own. Checking it directly
    -- (without rawget) would make us always shadow Mission00, permanently orphaning any
    -- mod that later hooks FSBaseMission.saveSavegame (the standard convention most mods
    -- use, e.g. inside FSBaseMission.onStartMission). Only target Mission00 if another mod
    -- has already put its own property there — otherwise stay on FSBaseMission so we remain
    -- part of the shared chain.
    local target = FSBaseMission
    if Mission00 ~= nil and rawget(Mission00, "saveSavegame") ~= nil then
        target = Mission00
    end

    target.saveSavegame = Utils.appendedFunction(target.saveSavegame, RedTape.saveToXmlFile)
    RedTape.saveHookInstalled = true
end

FSBaseMission.sendInitialClientState = Utils.appendedFunction(FSBaseMission.sendInitialClientState,
    RedTape.sendInitialClientState)
RedTape.installSaveHook()
FSBaseMission.onStartMission = Utils.prependedFunction(FSBaseMission.onStartMission, RedTape.onStartMission)

addModEventListener(RedTape)

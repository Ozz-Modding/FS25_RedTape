-- Southern hemisphere maps: vanilla names period 1 (the first month of spring)
-- March, or September when the map's latitude is negative. RedTape's months
-- stay seasonal for its logic and only the shown month and year move.

local function setup(latitude)
    local world = stubs.install()
    if latitude ~= nil then
        g_currentMission.environment.daylight = { latitude = latitude }
    end
    return world
end

test("a northern map or one without daylight data is not southern", function()
    setup()
    assertTrue(not RedTape.isSouthern(), "no daylight")
    setup(52)
    assertTrue(not RedTape.isSouthern(), "positive latitude")
    setup(-35)
    assertTrue(RedTape.isSouthern(), "negative latitude")
end)

test("months show as vanilla does: period 1 is March, or September on a southern map", function()
    setup(52)
    assertEquals(RedTape.monthToString(RedTape.periodToMonth(1)), g_i18n:getText("ui_month3"))
    assertEquals(RedTape.monthToString(RedTape.periodToMonth(12)), g_i18n:getText("ui_month2"))
    setup(-35)
    assertEquals(RedTape.monthToString(RedTape.periodToMonth(1)), g_i18n:getText("ui_month9"))
    assertEquals(RedTape.monthToString(RedTape.periodToMonth(4)), g_i18n:getText("ui_month12"))
    assertEquals(RedTape.monthToString(RedTape.periodToMonth(5)), g_i18n:getText("ui_month1"))
    assertEquals(RedTape.monthToString(RedTape.periodToMonth(12)), g_i18n:getText("ui_month8"))
end)

test("the seasonal month is unchanged on a southern map", function()
    setup(-35)
    assertEquals(RedTape.periodToMonth(1), 3)
    assertEquals(RedTape.getCumulativeMonth(), 3)
end)

test("an unknown month still shows as nothing", function()
    setup(-35)
    assertEquals(RedTape.monthToString(nil), nil)
end)

test("on a southern map January to August show the next year", function()
    setup(52)
    assertEquals(RedTape.getDisplayYear(9, 1), 1, "northern")
    setup(-35)
    -- seasonal month 3 is September, 6 is December: still year 1
    assertEquals(RedTape.getDisplayYear(3, 1), 1, "September")
    assertEquals(RedTape.getDisplayYear(6, 1), 1, "December")
    -- seasonal month 7 is January, 12 is June
    assertEquals(RedTape.getDisplayYear(7, 1), 2, "January")
    assertEquals(RedTape.getDisplayYear(12, 1), 2, "June")
    -- seasonal months 1 and 2 (July, August): getActualYear has already moved them on
    assertEquals(RedTape.getDisplayYear(1, 2), 2, "July")
end)

test("the restricted slurry description names the southern months", function()
    setup(-35)
    local info = RTPolicies[RTPolicyIds.RESTRICTED_SLURRY]
    local months = info.getRestrictedMonths(info)
    local description = info.getDescription(info)
    local first = RedTape.monthToString(months[1])
    assertTrue(string.find(description, first, 1, true) ~= nil, description)
    assertTrue(first ~= g_i18n:getText("ui_month" .. months[1]), "shifted six months")
end)

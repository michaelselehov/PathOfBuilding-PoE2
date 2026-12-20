local dkjson = require "dkjson"

describe("TradeUpgradeFinder", function()
	local tradeQuery, finder, row_idx, popupCount, listings, searches

	local function makeRaw(base, runes, mods)
		local lines = { "Rarity: RARE", "Test Item", base, "Sockets: " .. string.rep("S ", #runes) }
		for _, rune in ipairs(runes) do
			table.insert(lines, "Rune: " .. rune)
		end
		table.insert(lines, "Implicits: 0")
		for _, mod in ipairs(mods) do
			table.insert(lines, mod)
		end
		return table.concat(lines, "\n")
	end

	local function equip(slotName, raw)
		local item = new("Item"):Item(raw)
		build.itemsTab:AddItem(item, true)
		build.itemsTab.slots[slotName]:SetSelItemId(item.id)
	end

	local function recalculate()
		build.itemsTab:PopulateSlots()
		build.buildFlag = true
		runCallback("OnFrame")
	end

	local function getStat(name)
		for _, stat in ipairs(data.powerStatList) do
			if stat.stat == name then
				return stat
			end
		end
	end

	local function addListing(id, amount, weight, mods, runes)
		table.insert(listings, { id = id, amount = amount, currency = "exalted", weight = weight, item_string = makeRaw("Stocky Mitts", runes or { }, mods) })
	end

	before_each(function()
		newBuild()
		popupCount = #main.popups
		equip("Boots", makeRaw("Rough Greaves", { "Greater Desert Rune" }, { }))
		equip("Gloves", makeRaw("Stocky Mitts", { }, { "+50 to maximum Life", "+20% to Cold Resistance" }))
		recalculate()

		tradeQuery = build.itemsTab.tradeQuery
		tradeQuery.PullCXData = function() end
		tradeQuery.UpdateRealms = function() end
		tradeQuery:PriceItem()
		tradeQuery.pbRealm, tradeQuery.pbLeague = "poe2", "Test"
		finder = tradeQuery.upgradeFinder
		for index, slotTbl in ipairs(tradeQuery.slotTables) do
			if slotTbl.slotName == "Gloves" then
				row_idx = index
			end
		end

		listings, searches = { }, { }
		local requests = tradeQuery.tradeQueryRequests
		requests.PerformSearch = function(_, realm, league, body, callback)
			local query = dkjson.decode(body)
			table.insert(searches, query)
			local ids = { }
			for _, listing in ipairs(listings) do
				if listing.weight >= query.query.stats[1].value.min then
					table.insert(ids, listing.id)
				end
			end
			callback({ id = "query" .. #searches, result = ids, total = #ids }, #ids == 0 and "No Matching Results Found" or nil)
		end
		requests.FetchResultBlock = function(_, url, callback)
			local result = { }
			-- the order of the response should not matter
			for index = #listings, 1, -1 do
				if (url:match("fetch/(.-)%?") .. ","):find(listings[index].id .. ",", 1, true) then
					table.insert(result, copyTable(listings[index]))
				end
			end
			callback(result)
		end
	end)

	after_each(function()
		for _, name in ipairs({ "TradeQueryRunes", "TradeQueryRequests", "TradeQueryGenerator", "TradeUpgradeFinder" }) do
			main.onFrameFuncs[name] = nil
		end
		while #main.popups > popupCount do
			main:ClosePopup()
		end
	end)

	local function run(goal)
		finder:Start(row_idx, build.itemsTab.slots.Gloves, goal, { includeCorrupted = false })
		for _ = 1, 2000 do
			if tradeQuery.tradeQueryGenerator.calcContext.co then
				tradeQuery.tradeQueryGenerator:OnFrame()
			elseif finder:IsActive() then
				finder:OnFrame()
			else
				return tradeQuery.resultTbl[row_idx]
			end
		end
		error("the search did not finish")
	end

	local function getPopupText()
		local lines = { }
		for _, control in ipairs(main.popups[1].controls) do
			table.insert(lines, control.label)
		end
		return table.concat(lines, "\n")
	end

	it("finds the cheapest item which reaches the goal", function()
		addListing("bad", 1, 5000, { "+51 to maximum Life" })
		addListing("good", 5, 5000, { "+500 to maximum Life" })
		addListing("expensive", 50, 5000, { "+900 to maximum Life" })
		local results = run({ target = { stat = getStat("Life"), change = 10 }, limits = { } })
		assert.are.equals("good", results[1].id)
		assert.are.equals(1, #results)
		assert.is_true(results[1].goal.passes)
		assert.is_truthy(getPopupText():find("5 exalted", 1, true))
		assert.is_truthy(finder:GetResultDetail(results[1]):find("Life", 1, true))
		assert.is_truthy(tradeQuery.controls["uri" .. row_idx].buf:find("query", 1, true))
	end)

	it("assumes that the quality is improved", function()
		addListing("a", 1, 10, { "+100 to maximum Life" })
		listings[1].item_string = listings[1].item_string:gsub("\nSockets:", "\nQuality: 5\nSockets:")
		local results = run({ target = { stat = getStat("Life"), change = 5 }, limits = { } })
		assert.are.equals(main.defaultItemQuality, new("Item"):Item(results[1].item_string).quality)
	end)

	it("searches for instant buyout by price", function()
		tradeQuery.tradeQueryGenerator.tradeTypeIndex = 5
		tradeQuery.tradeQueryGenerator.lastMaxPrice = 3
		addListing("good", 5, 5000, { "+500 to maximum Life" })
		run({ target = { stat = getStat("Life"), change = 10 }, limits = { } })
		assert.is_true(#searches > 0)
		for _, search in ipairs(searches) do
			assert.are.equals("securable", search.query.status.option)
			assert.are.same({ price = "asc" }, search.sort)
			assert.is_nil(search.query.filters.trade_filters)
		end
		assert.are.equals(3, tradeQuery.tradeQueryGenerator.lastMaxPrice)
	end)

	it("respects the limits for other stats", function()
		addListing("cheap", 1, 5000, { "+500 to maximum Life" })
		addListing("both", 9, 5000, { "+500 to maximum Life", "+300 to maximum Mana" })
		equip("Gloves", makeRaw("Stocky Mitts", { }, { "+50 to maximum Life", "+200 to maximum Mana" }))
		recalculate()
		local goal = { target = { stat = getStat("Life"), change = 10 }, limits = { { stat = getStat("Mana"), change = 0 } } }
		assert.are.equals("both", run(goal)[1].id)
	end)

	it("reports the closest item if nothing reaches the goal", function()
		addListing("worse", 1, 5000, { "+60 to maximum Life" })
		addListing("closest", 2, 5000, { "+90 to maximum Life" })
		local results = run({ target = { stat = getStat("Life"), change = 10000 }, limits = { } })
		assert.are.equals("closest", results[1].id)
		assert.is_false(results[1].goal.passes)
		assert.is_truthy(getPopupText():find("Nothing found", 1, true))
	end)

	it("handles searches without any results", function()
		assert.is_nil(run({ target = { stat = getStat("Life"), change = 10 }, limits = { } }))
		assert.is_truthy(getPopupText():find("Nothing found", 1, true))
	end)

	it("takes rune changes into account", function()
		-- only good enough if the boots provide cold resistance instead of fire
		addListing("swap", 1, 5000, { "+50 to maximum Life", "+40% to Fire Resistance" })
		local goal = { target = { stat = getStat("ColdResist") or { label = "Cold", stat = "ColdResist" }, change = 1 }, limits = { } }
		equip("Gloves", makeRaw("Stocky Mitts", { }, { "+10% to Cold Resistance" }))
		equip("Amulet", makeRaw("Crimson Amulet", { }, { "+60% to Cold Resistance" }))
		recalculate()
		tradeQuery.optimiseRunes = false
		assert.is_false(run(goal)[1].goal.passes)
		main:ClosePopup()
		tradeQuery.optimiseRunes = true
		local results = run(goal)
		assert.is_true(results[1].goal.passes)
		assert.are.equals("Boots", results[1].runeSwap.changes[1].slotName)
		assert.is_truthy(getPopupText():find("Greater Glacial Rune", 1, true))
	end)

	it("generates the weights for the goal instead of the trader's search weights", function()
		addListing("good", 5, 5000, { "+500 to maximum Life" })
		tradeQuery.optimiseRunes = true
		tradeQuery.statSortSelectionList = { { label = "Life", stat = "Life", weightMult = 1 }, { label = "Mana", stat = "Mana", weightMult = 1 } }
		local results = run({ target = { stat = getStat("Life"), change = 10 }, limits = { } })
		assert.are.equals("good", results[1].id)
		assert.is_true(#searches[1].query.stats[1].filters > 0)
	end)

	it("does not require the impossible from stats the build doesn't have", function()
		local base = { Life = 100, Mana = 0 }
		local _, ratio = finder:GetStatWeights({ target = { stat = { stat = "Life" }, change = 10 }, limits = { { stat = { stat = "Mana" }, change = 0 } } }, base)
		assert.is_true(math.abs(ratio - 1.1) < 1e-9)
	end)

	it("stops when the build changes", function()
		finder:Start(row_idx, build.itemsTab.slots.Gloves, { target = { stat = getStat("Life"), change = 10 }, limits = { } }, { })
		recalculate()
		finder:OnFrame()
		assert.is_false(finder:IsActive())
	end)

	it("reads the goal from the popup", function()
		local started
		finder.Start = function(_, _, _, goal) started = goal end
		finder:OpenPopup(row_idx, build.itemsTab.slots.Gloves)
		local controls = main.popups[1].controls
		controls.targetChange:SetText("12.5")
		controls.limitChange1:SetText("2")
		controls.search.onClick()
		assert.are.equals("TotalEHP", started.target.stat.stat)
		assert.are.equals(12.5, started.target.change)
		assert.are.equals("FullDPS", started.limits[1].stat.stat)
		assert.are.equals(-2, started.limits[1].change)
		-- the values are remembered
		finder:OpenPopup(row_idx, build.itemsTab.slots.Gloves)
		assert.are.equals("12.5", main.popups[1].controls.targetChange.buf)
		assert.are.equals("2", main.popups[1].controls.limitChange1.buf)
	end)
end)

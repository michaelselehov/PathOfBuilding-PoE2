describe("TradeQuery rune optimisation", function()
	local tradeQuery, popupCount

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

	local function getGlovesRow()
		for row_idx, slotTbl in ipairs(tradeQuery.slotTables) do
			if slotTbl.slotName == "Gloves" then
				return row_idx
			end
		end
	end

	local function finishJobs()
		for _ = 1, 1000 do
			if not tradeQuery.runeJobs[1] then
				return
			end
			tradeQuery:ProcessRuneJobs()
		end
		error("rune jobs did not finish")
	end

	local function getResultOrder(row_idx)
		local order = { }
		for _, entry in ipairs(tradeQuery.sortedResultTbl[row_idx]) do
			table.insert(order, entry.index)
		end
		return order
	end

	before_each(function()
		newBuild()
		popupCount = #main.popups
		-- fire comes from the boots, cold from the gloves, and both are exactly at the maximum
		equip("Boots", makeRaw("Rough Greaves", { "Greater Desert Rune" }, { }))
		equip("Gloves", makeRaw("Stocky Mitts", { }, { "+20% to Cold Resistance" }))
		recalculate()
		local output = build.calcsTab.mainOutput
		equip("Amulet", makeRaw("Crimson Amulet", { }, {
			"+" .. output.MissingFireResist .. "% to Fire Resistance",
			"+" .. output.MissingColdResist .. "% to Cold Resistance",
			"+" .. output.MissingLightningResist .. "% to Lightning Resistance",
		}))
		recalculate()

		tradeQuery = build.itemsTab.tradeQuery
		-- these access the network
		tradeQuery.PullCXData = function() end
		tradeQuery.UpdateRealms = function() end
		tradeQuery.statSortSelectionList = { { label = "Effective Hit Pool", stat = "TotalEHP", weightMult = 1 } }
		tradeQuery:PriceItem()
	end)

	after_each(function()
		main.onFrameFuncs["TradeQueryRunes"] = nil
		main.onFrameFuncs["TradeQueryRequests"] = nil
		main.onFrameFuncs["TradeQueryGenerator"] = nil
		while #main.popups > popupCount do
			main:ClosePopup()
		end
	end)

	local function setResults(row_idx)
		tradeQuery.resultTbl[row_idx] = {
			-- slightly better than the second one, unless the boots provide cold
			{ item_string = makeRaw("Stocky Mitts", { }, { "+12% to Cold Resistance" }), amount = 1, currency = "exalted" },
			{ item_string = makeRaw("Stocky Mitts", { }, { "+25% to Fire Resistance", "+2% to Cold Resistance" }), amount = 1, currency = "exalted" },
		}
		tradeQuery:UpdateControlsWithItems(row_idx)
	end

	it("starts with capped resistances", function()
		local output = build.calcsTab.mainOutput
		assert.are.same({ 0, 0, 0 }, { output.MissingFireResist, output.MissingColdResist, output.MissingLightningResist })
	end)

	it("does nothing while disabled", function()
		local row_idx = getGlovesRow()
		setResults(row_idx)
		assert.are.equals(0, #tradeQuery.runeJobs)
		assert.are.same({ 1, 2 }, getResultOrder(row_idx))
		assert.is_nil(tradeQuery.resultTbl[row_idx][2].runeSwap)
	end)

	it("ranks results by what they are worth with other runes", function()
		local row_idx = getGlovesRow()
		setResults(row_idx)
		local plainWeight = tradeQuery.resultTbl[row_idx][2].evaluation[1].weight

		tradeQuery.controls.optimiseRunes.changeFunc(true)
		assert.are.equals(1, #tradeQuery.runeJobs)
		finishJobs()

		assert.are.same({ 2, 1 }, getResultOrder(row_idx))
		local result = tradeQuery.resultTbl[row_idx][2]
		assert.are.same({ { slotName = "Boots", index = 1, from = "Greater Desert Rune", to = "Greater Glacial Rune" } }, result.runeSwap.changes)
		assert.is_true(result.evaluation[1].weight > plainWeight)
		assert.are.same({ }, result.evaluation[1].lostResistCaps)
		assert.are.same({ "Cold 67/75" }, tradeQuery.resultTbl[row_idx][1].evaluation[1].lostResistCaps)

		-- the equipped item stays as it is
		local boots = build.itemsTab.items[build.itemsTab.slots.Boots.selItemId]
		assert.are.same({ "Greater Desert Rune" }, boots.runes)

		tradeQuery.controls.optimiseRunes.changeFunc(false)
		assert.are.same({ 1, 2 }, getResultOrder(row_idx))
		assert.are.equals(plainWeight, tradeQuery.resultTbl[row_idx][2].evaluation[1].weight)
	end)

	it("lists the changes in the tooltip", function()
		local row_idx = getGlovesRow()
		setResults(row_idx)
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		finishJobs()
		local tooltip = new("Tooltip"):Tooltip()
		local function getTooltipText(dropdownIndex)
			tradeQuery.controls["resultDropdown" .. row_idx].tooltipFunc(tooltip, "DROP", dropdownIndex, nil)
			local lines = { }
			for _, line in ipairs(tooltip.lines) do
				table.insert(lines, line.text or "")
			end
			return table.concat(lines, "\n")
		end
		local changedText = getTooltipText(1)
		assert.is_truthy(changedText:find("Boots #1: Greater Desert Rune -> Greater Glacial Rune", 1, true))
		assert.is_truthy(changedText:find("including the rune changes listed below", 1, true))
		local text = getTooltipText(2)
		assert.is_nil(text:find("including the rune changes listed below", 1, true))
		assert.is_truthy(text:find("No rune changes needed", 1, true))
		assert.is_truthy(text:find("Below maximum resistance: Cold 67/75", 1, true))
	end)

	it("marks the results until the runes are optimised", function()
		local row_idx = getGlovesRow()
		local dropdown = tradeQuery.controls["resultDropdown" .. row_idx]
		local function getMarks()
			local tooltip = new("Tooltip"):Tooltip()
			dropdown.tooltipFunc(tooltip, "DROP", 1, nil)
			local inTooltip = false
			for _, line in ipairs(tooltip.lines) do
				inTooltip = inTooltip or (line.text or ""):find("Rune changes are still being calculated", 1, true) ~= nil
			end
			return { dropdown.list[1].detail:find("(calculating runes)", 1, true) ~= nil, inTooltip }
		end
		setResults(row_idx)
		assert.are.same({ false, false }, getMarks())
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		assert.are.same({ true, true }, getMarks())
		finishJobs()
		assert.are.same({ false, false }, getMarks())
	end)

	it("keeps the result picked by the user selected", function()
		local row_idx = getGlovesRow()
		local dropdown = tradeQuery.controls["resultDropdown" .. row_idx]
		setResults(row_idx)
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		dropdown:SetSel(2)
		assert.are.equals(2, tradeQuery.itemIndexTbl[row_idx])
		finishJobs()
		-- the second result is now the first one in the list
		assert.are.same({ 2, 1 }, getResultOrder(row_idx))
		assert.are.equals(2, tradeQuery.itemIndexTbl[row_idx])
		assert.are.equals(1, dropdown.selIndex)

		dropdown:SetSel(2)
		tradeQuery.controls.prioritiseResistCap.changeFunc(true)
		finishJobs()
		assert.are.equals(1, tradeQuery.itemIndexTbl[row_idx])
		assert.are.equals(tradeQuery.sortedResultTbl[row_idx][dropdown.selIndex].index, 1)

		-- a new search starts from the best result again
		setResults(row_idx)
		finishJobs()
		assert.are.equals(1, dropdown.selIndex)
		assert.are.equals(2, tradeQuery.itemIndexTbl[row_idx])
	end)

	it("compares stats in the tooltip with the rune changes", function()
		local row_idx = getGlovesRow()
		setResults(row_idx)
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		finishJobs()
		local result = tradeQuery.resultTbl[row_idx][2]
		local compared
		local originalFunc = build.AddStatComparesToTooltip
		build.AddStatComparesToTooltip = function(_, _, _, output)
			compared = compared or output
		end
		tradeQuery.controls["resultDropdown" .. row_idx].tooltipFunc(new("Tooltip"):Tooltip(), "DROP", 1, nil)
		build.AddStatComparesToTooltip = originalFunc
		assert.are.equals(result.evaluation[1].output.TotalEHP, compared.TotalEHP)
		assert.are.equals(0, compared.MissingColdResist)
	end)

	describe("query weights", function()
		local function getWeights(slotName)
			local generator = tradeQuery.tradeQueryGenerator
			generator.tradeTypeIndex = 1
			generator.requesterContext = { }
			generator.requesterCallback = function() end
			generator:StartQuery(build.itemsTab.slots[slotName], { statWeights = tradeQuery.statSortSelectionList })
			while generator.calcContext.co do
				generator:OnFrame()
			end
			local weights = { }
			for _, entry in ipairs(generator.modWeights) do
				weights[entry.tradeModId] = entry.weight
			end
			return weights, generator.calcContext
		end
		local fire, cold = "explicit.stat_3372524247", "explicit.stat_4220027924"

		it("ignores resistances above the maximum by default", function()
			local weights = getWeights("Gloves")
			assert.is_nil(weights[fire])
			assert.is_true(weights[cold] > 0)
		end)

		it("values resistances which make a rune available", function()
			tradeQuery.optimiseRunes = true
			local weights = getWeights("Gloves")
			assert.is_true(weights[fire] > 0)
			assert.is_true(weights[cold] > 0)
			local boots = build.itemsTab.items[build.itemsTab.slots.Boots.selItemId]
			assert.are.same({ "Greater Desert Rune" }, boots.runes)
		end)

		it("does not optimise runes for charms and flasks", function()
			tradeQuery.optimiseRunes = true
			assert.is_truthy(tradeQuery:ShouldOptimiseRunes("Gloves"))
			assert.is_falsy(tradeQuery:ShouldOptimiseRunes("Charm 1"))
			assert.is_falsy(tradeQuery:ShouldOptimiseRunes("Flask 1"))
		end)
	end)

	it("optimises again when the build or the settings change", function()
		local row_idx = getGlovesRow()
		setResults(row_idx)
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		finishJobs()
		local result = tradeQuery.resultTbl[row_idx][2]
		assert.is_not_nil(tradeQuery:GetRuneSwap(result))

		tradeQuery.controls.prioritiseResistCap.changeFunc(true)
		assert.is_nil(tradeQuery:GetRuneSwap(result))
		finishJobs()
		assert.is_not_nil(tradeQuery:GetRuneSwap(result))

		tradeQuery.controls.prioritiseResistCap.changeFunc(false)
		assert.is_nil(tradeQuery:GetRuneSwap(result))
	end)

	describe("cached runes", function()
		local row_idx, result
		before_each(function()
			row_idx = getGlovesRow()
			setResults(row_idx)
			tradeQuery.controls.optimiseRunes.changeFunc(true)
			finishJobs()
			result = tradeQuery.resultTbl[row_idx][2]
		end)
		local function reopen()
			main:ClosePopup()
			tradeQuery:PriceItem()
		end

		it("are kept when nothing has changed", function()
			local runeSwap = result.runeSwap
			local evaluation = result.evaluation
			-- like importing the same character again
			equip("Boots", makeRaw("Rough Greaves", { "Greater Desert Rune" }, { }))
			recalculate()
			reopen()
			assert.are.equals(0, #tradeQuery.runeJobs)
			assert.are.equals(runeSwap, tradeQuery:GetRuneSwap(result))
			assert.are.equals(evaluation, result.evaluation)
			assert.is_falsy(tradeQuery.controls.recalculateRunes:IsEnabled())
			assert.are.same({ 2, 1 }, getResultOrder(row_idx))
		end)

		it("keep the selected result when the trader is opened again", function()
			tradeQuery.controls["resultDropdown" .. row_idx]:SetSel(2)
			reopen()
			assert.are.equals(1, tradeQuery.itemIndexTbl[row_idx])
			assert.are.equals(2, tradeQuery.controls["resultDropdown" .. row_idx].selIndex)
		end)

		it("are applied to the new equipment until they are recalculated", function()
			equip("Boots", makeRaw("Rough Greaves", { "Greater Desert Rune" }, { "+50 to maximum Life" }))
			recalculate()
			reopen()
			assert.are.equals(0, #tradeQuery.runeJobs)
			local runeSwap = tradeQuery:GetRuneSwap(result)
			assert.are.equals(result.runeSwap, runeSwap.source)
			assert.are.equals(1, #runeSwap.changes)
			assert.are.same({ "Greater Glacial Rune" }, runeSwap.equippedItems.Boots.runes)
			assert.is_truthy(runeSwap.equippedItems.Boots:BuildRaw():find("+50 to maximum Life", 1, true))
			assert.are.equals(runeSwap, result.evaluation.runeSwap)
			assert.are.equals(runeSwap, tradeQuery:GetRuneSwap(result))

			assert.is_truthy(tradeQuery.controls.recalculateRunes:IsEnabled())
			tradeQuery.controls.recalculateRunes.onClick()
			assert.are.equals(1, #tradeQuery.runeJobs)
			finishJobs()
			assert.is_nil(tradeQuery:GetRuneSwap(result).source)
			assert.is_falsy(tradeQuery.controls.recalculateRunes:IsEnabled())
		end)

		it("leave out changes which are no longer possible", function()
			equip("Boots", makeRaw("Rough Greaves", { "Greater Glacial Rune" }, { }))
			recalculate()
			reopen()
			local runeSwap = tradeQuery:GetRuneSwap(result)
			assert.are.same({ }, runeSwap.changes)
			assert.are.same({ }, runeSwap.equippedItems)
		end)

		it("are included when copying the item", function()
			local originalCopy = Copy
			local copied
			_G.Copy = function(text) copied = text end
			tradeQuery.controls["copyButton" .. row_idx].onClick()
			_G.Copy = originalCopy
			assert.are.equals("Slot: Gloves\nTest Item", copied:sub(1, 22))
			for _, text in ipairs({ "Stocky Mitts", "+25% to Fire Resistance", "Score Breakdown:", "Effective Hit Pool: +",
				"Boots #1: Greater Desert Rune -> Greater Glacial Rune", "Price: 1 exalted" }) do
				assert.is_truthy(copied:find(text, 1, true), text)
			end
			assert.is_nil(copied:find("^", 1, true))
			assert.is_nil(copied:find("Tip:", 1, true))
		end)
	end)

	it("spreads the work over several frames", function()
		local originalGetTime = GetTime
		local time = 0
		-- every look at the clock takes longer than a frame may
		_G.GetTime = function()
			time = time + 100
			return time
		end
		local row_idx = getGlovesRow()
		setResults(row_idx)
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		tradeQuery:ProcessRuneJobs()
		local jobsAfterFirstFrame = #tradeQuery.runeJobs
		local progress = tradeQuery:GetRuneProgressText()
		finishJobs()
		_G.GetTime = originalGetTime

		assert.are.equals(1, jobsAfterFirstFrame)
		assert.are.equals("^7Runes: 0/2", progress)
		assert.are.equals("", tradeQuery:GetRuneProgressText())
		assert.are.same({ 2, 1 }, getResultOrder(row_idx))
	end)

	describe("current runes", function()
		local function optimiseCurrentRunes()
			tradeQuery.controls.optimiseCurrentRunes.onClick()
			for _ = 1, 1000 do
				if not tradeQuery.currentRunesJob then
					return main.popups[1]
				end
				tradeQuery:ProcessRuneJobs()
			end
			error("the runes were not optimised")
		end
		local function getPopupText(popup)
			local lines = { }
			for _, control in ipairs(popup.controls) do
				table.insert(lines, control.label)
			end
			return table.concat(lines, "\n")
		end
		local function getBoots()
			return build.itemsTab.items[build.itemsTab.slots.Boots.selItemId]
		end

		it("says so when there is nothing to improve", function()
			local popup = optimiseCurrentRunes()
			assert.is_truthy(getPopupText(popup):find("already the best", 1, true))
			assert.are.same({ "Greater Desert Rune" }, getBoots().runes)
		end)

		it("applies the changes only after confirming, as a single undo step", function()
			-- cold is now below the maximum, while the rune in the boots is the wrong one
			equip("Gloves", makeRaw("Stocky Mitts", { }, { "+20% to Fire Resistance" }))
			recalculate()
			build.itemsTab:ResetUndo()
			local oldMissing = build.calcsTab.mainOutput.MissingColdResist
			local oldEHP = build.calcsTab.mainOutput.TotalEHP
			assert.is_true(oldMissing > 0)

			local popup = optimiseCurrentRunes()
			assert.is_truthy(getPopupText(popup):find("Boots #1: Greater Desert Rune -> Greater Glacial Rune", 1, true))
			assert.are.same({ "Greater Desert Rune" }, getBoots().runes)

			popup.controls.confirm.onClick()
			runCallback("OnFrame")
			assert.are.same({ "Greater Glacial Rune" }, getBoots().runes)
			assert.are.equals(oldMissing - 18, build.calcsTab.mainOutput.MissingColdResist)
			assert.is_true(build.calcsTab.mainOutput.TotalEHP > oldEHP)

			build.itemsTab:Undo()
			assert.are.same({ "Greater Desert Rune" }, getBoots().runes)
		end)

		it("compares existing results with the new runes", function()
			equip("Gloves", makeRaw("Stocky Mitts", { }, { "+20% to Fire Resistance" }))
			recalculate()
			local row_idx = getGlovesRow()
			setResults(row_idx)
			local oldWeight = tradeQuery.resultTbl[row_idx][1].evaluation[1].weight
			optimiseCurrentRunes().controls.confirm.onClick()
			runCallback("OnFrame")
			tradeQuery:ProcessRuneJobs()
			assert.are_not.equals(oldWeight, tradeQuery.resultTbl[row_idx][1].evaluation[1].weight)
		end)
	end)

	it("stops when the trader is closed", function()
		local row_idx = getGlovesRow()
		setResults(row_idx)
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		main:ClosePopup()
		tradeQuery:ProcessRuneJobs()
		assert.are.equals(0, #tradeQuery.runeJobs)
		assert.is_nil(tradeQuery.resultTbl[row_idx][2].runeSwap)
	end)

	it("saves the settings with the build", function()
		tradeQuery.optimiseRunes = true
		tradeQuery.prioritiseResistCap = true
		tradeQuery.lockedRuneSlots = { Helmet = true, ["Body Armour"] = true }
		local xmlText = build:SaveDB("test")
		loadBuildFromXML(xmlText)
		local loaded = build.itemsTab.tradeQuery
		assert.are.same({ true, false, true }, { loaded.optimiseRunes, loaded.optimiseDefenceRunes, loaded.prioritiseResistCap })
		assert.are.same({ Helmet = true, ["Body Armour"] = true }, loaded.lockedRuneSlots)
	end)

	it("disables the other settings together with the optimisation", function()
		local controls = tradeQuery.controls
		assert.is_falsy(controls.optimiseDefenceRunes:IsEnabled())
		assert.is_falsy(controls.prioritiseResistCap:IsEnabled())
		controls.optimiseRunes.changeFunc(true)
		assert.is_truthy(controls.optimiseDefenceRunes:IsEnabled())
		assert.is_truthy(controls.prioritiseResistCap:IsEnabled())
	end)

	describe("per item setting", function()
		local function getCheckBox(slotName)
			for row_idx, slotTbl in ipairs(tradeQuery.slotTables) do
				if slotTbl.slotName == slotName then
					return tradeQuery.controls["changeRunes" .. row_idx]
				end
			end
		end

		it("is only shown for items with runes which can be changed", function()
			if main.popups[1].scrollBarFunc then
				-- rows are hidden until the scroll bar has been laid out by drawing the popup
				main.popups[1].scrollBarFunc()
			end
			assert.is_truthy(tradeQuery.controls["name" .. getGlovesRow()]:IsShown())
			assert.is_falsy(getCheckBox("Boots"):IsShown())
			tradeQuery.controls.optimiseRunes.changeFunc(true)
			assert.is_truthy(getCheckBox("Boots"):IsShown())
			-- these have no runes
			assert.is_falsy(getCheckBox("Gloves"):IsShown())
			assert.is_falsy(getCheckBox("Amulet"):IsShown())
		end)

		it("keeps the runes of an item", function()
			local row_idx = getGlovesRow()
			setResults(row_idx)
			tradeQuery.controls.optimiseRunes.changeFunc(true)
			finishJobs()
			assert.are.equals(1, #tradeQuery.resultTbl[row_idx][2].runeSwap.changes)

			getCheckBox("Boots").changeFunc(false)
			finishJobs()
			assert.are.same({ }, tradeQuery.resultTbl[row_idx][2].runeSwap.changes)
			assert.are.same({ 1, 2 }, getResultOrder(row_idx))

			getCheckBox("Boots").changeFunc(true)
			finishJobs()
			assert.are.equals(1, #tradeQuery.resultTbl[row_idx][2].runeSwap.changes)
		end)

		it("still allows other runes in the items found", function()
			tradeQuery.lockedRuneSlots = { Gloves = true, Boots = true }
			tradeQuery.optimiseRunes = true
			-- fire is at the maximum and cold is not, so the rune should become a cold one
			local item = new("Item"):Item(makeRaw("Stocky Mitts", { "Greater Desert Rune" }, { }))
			local swap = tradeQuery:OptimiseItemRunes("Gloves", item, tradeQuery:GetRuneState())
			assert.are.same({ { slotName = "Gloves", index = 1, from = "Greater Desert Rune", to = "Greater Glacial Rune" } }, swap.changes)
		end)

		it("also applies to the current runes", function()
			equip("Gloves", makeRaw("Stocky Mitts", { }, { "+20% to Fire Resistance" }))
			recalculate()
			tradeQuery.lockedRuneSlots = { Boots = true }
			tradeQuery.controls.optimiseCurrentRunes.onClick()
			while tradeQuery.currentRunesJob do
				tradeQuery:ProcessRuneJobs()
			end
			local text = ""
			for _, control in ipairs(main.popups[1].controls) do
				text = text .. control.label .. "\n"
			end
			assert.is_truthy(text:find("already the best", 1, true))
			assert.is_truthy(text:find("Left unchanged as configured: Boots", 1, true))
		end)
	end)

	it("keeps the rune column clear of the other controls", function()
		tradeQuery.controls.optimiseRunes.changeFunc(true)
		local controls = tradeQuery.controls
		local paneX, _ = main.popups[1]:GetPos()
		local paneWidth = main.popups[1]:GetSize()
		for row_idx, slotTbl in ipairs(tradeQuery.slotTables) do
			local checkBox = controls["changeRunes" .. row_idx]
			if checkBox then
				local x = checkBox:GetPos()
				for _, name in ipairs({ "priceButton", "whisperButton" }) do
					local otherX = controls[name .. row_idx]:GetPos()
					assert.is_true(x >= otherX + controls[name .. row_idx]:GetSize() + 4, name .. " " .. slotTbl.slotName)
				end
				assert.is_true(x + 18 <= paneX + paneWidth - 12)
			end
		end
	end)

	it("places the settings on their own row", function()
		local controls = tradeQuery.controls
		local _, y = controls.tradeTypeSelection:GetPos()
		local previousX = -math.huge
		for _, name in ipairs({ "runeProgress", "optimiseRunes", "optimiseDefenceRunes", "meetAttributes", "prioritiseResistCap" }) do
			local x, controlY = controls[name]:GetPos()
			assert.is_true(math.abs(controlY - y) <= 4, name)
			assert.is_true(x > previousX, name)
			previousX = x
		end
		-- in line with the label which a check box draws next to itself
		local _, checkBoxY = controls.prioritiseResistCap:GetPos()
		local _, labelY = controls.runeColumnLabel:GetPos()
		assert.are.equals(checkBoxY + 2, labelY)
		assert.are.equals(controls.prioritiseResistCap.width - 4, controls.runeColumnLabel.height)
	end)
end)

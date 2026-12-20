describe("Attribute optimiser", function()
	local attributeOptimiser = LoadModule("Modules/AttributeOptimiser")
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
		return build.calcsTab.mainOutput
	end

	-- Allocates passives close to the start of the class
	local function allocateAttributes(attributeNames)
		local spec = build.spec
		for _, name in ipairs(attributeNames) do
			local closest
			for _, node in pairs(spec.nodes) do
				if node.isAttribute and not node.alloc and node.path and (not closest or #node.path < #closest.path or #node.path == #closest.path and node.id < closest.id) then
					closest = node
				end
			end
			spec.attributeIndex = spec:GetAttributeIndexForNodeId(closest.id, name)
			spec:AllocNode(closest)
		end
		recalculate()
	end

	local function countAttributes()
		local counts = { }
		for _, node in pairs(build.spec.allocNodes) do
			if node.isAttribute then
				counts[node.dn] = (counts[node.dn] or 0) + 1
			end
		end
		return counts
	end

	-- Equips an amulet which leaves the given number of points above the requirements
	local function setSpare(spare)
		equip("Amulet", makeRaw("Crimson Amulet", { }, { "+100 to Strength", "+100 to Dexterity", "+100 to Intelligence" }))
		local output = recalculate()
		local mods = { }
		for attribute, name in pairs({ Str = "Strength", Dex = "Dexterity", Int = "Intelligence" }) do
			local value = (output["Req" .. attribute] or 0) + spare[attribute] - output[attribute] + 100
			table.insert(mods, string.format("%+d to %s", value, name))
		end
		equip("Amulet", makeRaw("Crimson Amulet", { }, mods))
		recalculate()
	end

	local function getSpare(output)
		local spare = { }
		for _, attribute in ipairs({ "Str", "Dex", "Int" }) do
			spare[attribute] = output[attribute] - (output["Req" .. attribute] or 0)
		end
		return spare
	end

	local function plan(override)
		local calcFunc = build.calcsTab:GetMiscCalculator()
		local count = 0
		local result, output = attributeOptimiser.CreatePlanner(build, tradeQuery:GetCalculatedWeaponSet()).Plan(function(plan)
			count = count + 1
			local full = { addNodes = plan and plan.addNodes, removeNodes = plan and plan.removeNodes }
			for key, value in pairs(override or { }) do
				full[key] = value
			end
			return calcFunc(full)
		end)
		return result, output, count
	end

	before_each(function()
		newBuild()
		popupCount = #main.popups
		-- needs all three attributes
		equip("Body Armour", makeRaw("Sacrificial Regalia", { }, { }))
		allocateAttributes({ "Dexterity", "Dexterity", "Dexterity", "Strength", "Intelligence" })
		tradeQuery = build.itemsTab.tradeQuery
		tradeQuery.PullCXData = function() end
		tradeQuery.UpdateRealms = function() end
		tradeQuery.statSortSelectionList = { { label = "Life", stat = "Life", weightMult = 1 } }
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

	describe("planner", function()
		it("changes nothing if all requirements are met", function()
			setSpare({ Str = 0, Dex = 0, Int = 0 })
			local result, _, count = plan()
			assert.are.same({ }, result.switches)
			assert.are.equals(0, result.shortage)
			assert.are.equals(1, count)
		end)

		it("switches as few passives as possible", function()
			setSpare({ Str = 3, Dex = 12, Int = -7 })
			local result, output = plan()
			assert.are.same({ { from = "Dexterity", to = "Intelligence", count = 2 } }, result.switches)
			assert.are.same({ Str = 3, Dex = 2, Int = 3 }, getSpare(output))
		end)

		it("never causes another shortage", function()
			setSpare({ Str = 4, Dex = 6, Int = -5 })
			local result, output = plan()
			assert.are.same({ { from = "Dexterity", to = "Intelligence", count = 1 } }, result.switches)
			assert.are.same({ Str = 4, Dex = 1, Int = 0 }, getSpare(output))
		end)

		it("changes nothing if that wouldn't be enough", function()
			setSpare({ Str = 4, Dex = 6, Int = -10 })
			local result = plan()
			assert.are.same({ }, result.switches)
			assert.are.equals(10, result.shortage)
		end)

		it("still helps one attribute if another one is hopeless", function()
			setSpare({ Str = -50, Dex = 6, Int = -5 })
			local result = plan()
			assert.are.same({ { from = "Dexterity", to = "Intelligence", count = 1 } }, result.switches)
			assert.are.equals(50, result.shortage)
		end)

		it("takes from several attributes", function()
			setSpare({ Str = 5, Dex = 10, Int = -15 })
			local result, output = plan()
			assert.are.equals(0, result.shortage)
			assert.are.equals(3, result.count)
			assert.are.same({ Str = 0, Dex = 0, Int = 0 }, getSpare(output))
		end)

		it("helps several attributes", function()
			setSpare({ Str = -5, Dex = 20, Int = -3 })
			local result = plan()
			assert.are.same({ { from = "Dexterity", to = "Strength", count = 1 }, { from = "Dexterity", to = "Intelligence", count = 1 } }, result.switches)
			assert.are.equals(0, result.shortage)
		end)

		it("considers increased attributes", function()
			equip("Ring 1", makeRaw("Iron Ring", { }, { "100% increased Intelligence" }))
			local output = recalculate()
			-- the amulet is worth twice as much as well
			local missing = output.ReqInt - 18 - output.Int
			equip("Amulet", makeRaw("Crimson Amulet", { }, { "+200 to Dexterity", "+200 to Strength", string.format("%+d to Intelligence", math.floor(missing / 2)) }))
			local shortage = -getSpare(recalculate()).Int
			assert.is_true(shortage > 10 and shortage <= 20)
			-- each passive is worth 10 points
			local result = plan()
			assert.are.equals(0, result.shortage)
			assert.are.equals(2, result.count)
		end)

		it("calculates the same as when the passives are really switched", function()
			setSpare({ Str = 3, Dex = 12, Int = -7 })
			local result, output = plan()
			attributeOptimiser.Apply(build, result)
			runCallback("OnFrame")
			local applied = build.calcsTab.mainOutput
			for _, stat in ipairs({ "Str", "Dex", "Int", "Life", "Mana", "Evasion", "Accuracy", "TotalEHP" }) do
				assert.are.equals(applied[stat], output[stat], stat)
			end
			assert.are.same({ Dexterity = 1, Strength = 1, Intelligence = 3 }, countAttributes())
		end)

		it("leaves the tree alone until the plan is applied", function()
			setSpare({ Str = 3, Dex = 12, Int = -7 })
			plan()
			recalculate()
			assert.are.same({ Dexterity = 3, Strength = 1, Intelligence = 1 }, countAttributes())
			assert.are.equals(-7, getSpare(build.calcsTab.mainOutput).Int)
		end)

		it("updates a plan for a tree which has been loaded again", function()
			setSpare({ Str = 0, Dex = 20, Int = -8 })
			local result, output = plan()
			assert.are.equals(2, result.count)
			local oldSpec = build.spec
			build.treeTab:SetActiveSpec(1)
			loadBuildFromXML(build:SaveDB("test"))
			runCallback("OnFrame")
			assert.are_not.equals(oldSpec, build.spec)
			local weaponSet = build.itemsTab.tradeQuery:GetCalculatedWeaponSet()
			local updated = attributeOptimiser.UpdatePlan(build, weaponSet, result)
			assert.are.same(result.switches, updated.switches)
			assert.are.same(result.choices, updated.choices)
			for node in pairs(updated.removeNodes) do
				assert.are.equals(build.spec.allocNodes[node.id], node)
			end
			local newOutput = build.calcsTab:GetMiscCalculator()({ addNodes = updated.addNodes, removeNodes = updated.removeNodes })
			assert.are.same({ output.Str, output.Dex, output.Int }, { newOutput.Str, newOutput.Dex, newOutput.Int })

			-- nothing is left to do after the passives have been switched
			attributeOptimiser.Apply(build, updated)
			runCallback("OnFrame")
			assert.are.equals(0, attributeOptimiser.UpdatePlan(build, weaponSet, result).count)
		end)

		it("can be undone", function()
			setSpare({ Str = 3, Dex = 12, Int = -7 })
			build.spec:ResetUndo()
			attributeOptimiser.Apply(build, (plan()))
			build.spec:Undo()
			assert.are.same({ Dexterity = 3, Strength = 1, Intelligence = 1 }, countAttributes())
		end)

		it("ignores passives of the other weapon set", function()
			setSpare({ Str = 0, Dex = 50, Int = -5 })
			for _, node in pairs(build.spec.allocNodes) do
				if node.isAttribute then
					node.allocMode = tradeQuery:GetCalculatedWeaponSet() == 1 and 2 or 1
				end
			end
			local planner = attributeOptimiser.CreatePlanner(build, tradeQuery:GetCalculatedWeaponSet())
			local result = planner.Plan(function() return { Str = 10, Dex = 50, Int = 0, ReqInt = 5 } end)
			assert.are.same({ }, result.switches)
			assert.are.equals(5, result.shortage)
		end)
	end)

	describe("with runes", function()
		local function optimise(slotName, raw)
			return tradeQuery:OptimiseItemRunes(slotName, new("Item"):Item(raw), tradeQuery:GetRuneState())
		end
		local function getOutput(swap)
			return (build.calcsTab:GetMiscCalculator())(tradeQuery:GetRuneSwapOverride(swap))
		end

		before_each(function()
			equip("Boots", makeRaw("Rough Greaves", { "Greater Desert Rune" }, { }))
			recalculate()
			tradeQuery.optimiseRunes = true
			tradeQuery.meetAttributes = true
		end)

		it("does nothing while disabled", function()
			setSpare({ Str = 3, Dex = 12, Int = 0 })
			tradeQuery.meetAttributes = false
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { "-7 to Intelligence" }))
			assert.is_nil(swap.attributePlan)
			assert.are.same({ }, swap.changes)
		end)

		it("only switches passives if that is enough", function()
			setSpare({ Str = 3, Dex = 12, Int = 0 })
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { "-7 to Intelligence" }))
			assert.are.same({ }, swap.changes)
			assert.are.same({ "Switch 2 attribute passives: Dexterity -> Intelligence" }, tradeQuery:GetRuneSwapTexts(swap))
			assert.are.equals(0, attributeOptimiser.GetShortage(getOutput(swap)))
		end)

		it("exchanges a resistance rune if the passives aren't enough", function()
			setSpare({ Str = 0, Dex = 5, Int = 0 })
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { "-12 to Intelligence" }))
			assert.are.same({ { slotName = "Boots", index = 1, from = "Greater Desert Rune", to = "Greater Resolve Rune" } }, swap.changes)
			assert.are.equals(0, attributeOptimiser.GetShortage(getOutput(swap)))
		end)

		it("keeps as many resistances as possible", function()
			-- strength is worth life, which must not be a reason to give up the other rune
			equip("Helmet", makeRaw("Rusted Greathelm", { "Greater Desert Rune" }, { }))
			recalculate()
			setSpare({ Str = 0, Dex = 0, Int = 0 })
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { "-12 to Intelligence" }))
			local attributeRunes = 0
			for _, change in ipairs(swap.changes) do
				local isResistance = change.to:match("Desert") or change.to:match("Glacial") or change.to:match("Storm")
				attributeRunes = attributeRunes + (isResistance and 0 or 1)
			end
			assert.are.equals(1, attributeRunes)
			assert.are.equals(0, attributeOptimiser.GetShortage(getOutput(swap)))
		end)

		it("keeps the runes if that wouldn't be enough either", function()
			setSpare({ Str = 0, Dex = 0, Int = 0 })
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { "-30 to Intelligence" }))
			for _, change in ipairs(swap.changes) do
				assert.is_truthy(change.to:match("Desert") or change.to:match("Glacial") or change.to:match("Storm"))
			end
			assert.are.same({ }, swap.attributePlan.switches)
		end)

		it("exchanges an attribute rune for a missing resistance", function()
			equip("Boots", makeRaw("Rough Greaves", { "Greater Adept Rune" }, { }))
			recalculate()
			setSpare({ Str = 0, Dex = 20, Int = 0 })
			tradeQuery.prioritiseResistCap = true
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { }))
			assert.are.equals(1, #swap.changes)
			assert.are.equals("Greater Adept Rune", swap.changes[1].from)
			assert.is_truthy(swap.changes[1].to:match("Desert") or swap.changes[1].to:match("Glacial") or swap.changes[1].to:match("Storm"))
			assert.are.equals(0, attributeOptimiser.GetShortage(getOutput(swap)))
		end)

		it("respects runes which must not be changed", function()
			setSpare({ Str = 0, Dex = 0, Int = 0 })
			tradeQuery.lockedRuneSlots = { Boots = true }
			local swap = optimise("Gloves", makeRaw("Stocky Mitts", { }, { "-12 to Intelligence" }))
			assert.are.same({ }, swap.changes)
			assert.are.equals(12, swap.attributePlan.shortage)
		end)

		it("sorts items last which can't be used", function()
			setSpare({ Str = 0, Dex = 5, Int = 0 })
			local row_idx
			for index, slotTbl in ipairs(tradeQuery.slotTables) do
				row_idx = slotTbl.slotName == "Gloves" and index or row_idx
			end
			tradeQuery.resultTbl[row_idx] = {
				{ item_string = makeRaw("Stocky Mitts", { }, { "+100 to maximum Life", "-50 to Intelligence" }), amount = 1, currency = "exalted" },
				{ item_string = makeRaw("Stocky Mitts", { }, { "+10 to maximum Life", "-5 to Intelligence" }), amount = 1, currency = "exalted" },
			}
			tradeQuery:UpdateControlsWithItems(row_idx)
			assert.are.equals(1, tradeQuery.sortedResultTbl[row_idx][1].index)
			for _ = 1, 1000 do
				if not tradeQuery.runeJobs[1] then
					break
				end
				tradeQuery:ProcessRuneJobs()
			end
			assert.are.equals(2, tradeQuery.sortedResultTbl[row_idx][1].index)
			local dropdown = tradeQuery.controls["resultDropdown" .. row_idx]
			assert.is_nil(dropdown.list[1].detail:find("Int", 1, true))
			assert.is_truthy(dropdown.list[2].detail:find("%(Int %d+/%d+%)"))

			local function getTooltipText(index)
				local tooltip = new("Tooltip"):Tooltip()
				dropdown.tooltipFunc(tooltip, "DROP", index, nil)
				local lines = { }
				for _, line in ipairs(tooltip.lines) do
					table.insert(lines, line.text or "")
				end
				return table.concat(lines, "\n")
			end
			assert.is_truthy(getTooltipText(1):find("Switch 1 attribute passive: Dexterity -> Intelligence", 1, true))
			assert.is_truthy(getTooltipText(1):find("including the passive changes listed below", 1, true))
			assert.is_truthy(getTooltipText(2):find("Missing attributes: Int", 1, true))
		end)

		it("fixes the attributes of the current build after confirming", function()
			setSpare({ Str = 0, Dex = 12, Int = -7 })
			tradeQuery.controls.optimiseCurrentRunes.onClick()
			while tradeQuery.currentRunesJob do
				tradeQuery:ProcessRuneJobs()
			end
			local popup = main.popups[1]
			local text = ""
			for _, control in ipairs(popup.controls) do
				text = text .. control.label .. "\n"
			end
			assert.is_truthy(text:find("Switch 2 attribute passives: Dexterity -> Intelligence", 1, true))
			assert.are.equals(-7, getSpare(build.calcsTab.mainOutput).Int)
			popup.controls.confirm.onClick()
			runCallback("OnFrame")
			assert.are.same({ Str = 0, Dex = 2, Int = 3 }, getSpare(build.calcsTab.mainOutput))
		end)

		it("doesn't accept upgrades which can't be used", function()
			setSpare({ Str = 0, Dex = 5, Int = 0 })
			local finder = tradeQuery.upgradeFinder
			local job = { slotName = "Gloves", resumeTime = GetTime(), baseValue = 0, goal = { target = { stat = { label = "Life", stat = "Life" }, change = 1 }, limits = { } } }
			job.calcFunc, job.baseOutput = build.calcsTab:GetMiscCalculator()
			job.statWeights = finder:GetStatWeights(job.goal, job.baseOutput)
			local function evaluate(mods)
				local listing = { item_string = makeRaw("Stocky Mitts", { }, mods), amount = 1, currency = "exalted", weight = "1" }
				return finder:Evaluate(job, listing), listing
			end
			local good, goodListing = evaluate({ "+50 to maximum Life", "-5 to Intelligence" })
			assert.is_true(good.passes)
			assert.are.equals(1, goodListing.runeSwap.attributePlan.count)
			local bad, badListing = evaluate({ "+100 to maximum Life", "-50 to Intelligence" })
			assert.is_false(bad.passes)
			assert.is_true(bad.shortfall > 1000)
			assert.is_truthy(badListing.goal.missingAttributes[1]:find("Int", 1, true))
			tradeQuery.meetAttributes = false
			assert.is_true(evaluate({ "+100 to maximum Life", "-50 to Intelligence" }).passes)
		end)

		it("saves the setting with the build", function()
			loadBuildFromXML(build:SaveDB("test"))
			assert.is_true(build.itemsTab.tradeQuery.meetAttributes)
		end)
	end)
end)

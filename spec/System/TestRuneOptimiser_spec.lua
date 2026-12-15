describe("RuneOptimiser", function()
	local runeOptimiser = LoadModule("Modules/RuneOptimiser")
	local resistanceOnly = { runeOptimiser.kinds.elementalResistance }
	local resistanceAndDefences = { runeOptimiser.kinds.elementalResistance, runeOptimiser.kinds.localDefences }

	local bases = {
		Helmet = "Rusted Greathelm",
		["Body Armour"] = "Rusted Cuirass",
		Gloves = "Stocky Mitts",
		Boots = "Rough Greaves",
	}

	before_each(function()
		newBuild()
	end)

	local function makeItem(base, runes, mods, suffix)
		local lines = { "Rarity: RARE", "Test Item", base, "Sockets: " .. string.rep("S ", #runes) }
		for _, rune in ipairs(runes) do
			table.insert(lines, "Rune: " .. rune)
		end
		table.insert(lines, "Implicits: 0")
		for _, mod in ipairs(mods or { }) do
			table.insert(lines, mod)
		end
		table.insert(lines, suffix)
		local item = new("Item"):Item(table.concat(lines, "\n"))
		assert.is_truthy(item.base)
		return item
	end

	local function equip(slotName, runes, mods)
		local item = makeItem(bases[slotName], runes, mods)
		build.itemsTab:AddItem(item, true)
		build.itemsTab.slots[slotName]:SetSelItemId(item.id)
		return item
	end

	local function recalculate()
		build.itemsTab:PopulateSlots()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab:GetMiscCalculator()
	end

	-- score by how far the resistances are from a target
	local function getResistScore(calcFunc, target, override)
		return function(changedItems)
			local output = calcFunc({ repItems = changedItems, repSlotName = override and override.repSlotName, repItem = override and override.repItem })
			local score = 0
			for _, element in ipairs({ "Fire", "Cold", "Lightning" }) do
				score = score + math.min(output[element .. "ResistTotal"], target[element])
			end
			return score
		end
	end

	local function getSocketNames(sockets)
		local names = { }
		for _, socket in ipairs(sockets) do
			table.insert(names, socket.slotName .. " " .. socket.index)
		end
		return names
	end

	describe("repItems", function()
		it("gives the same result as equipping the items", function()
			equip("Boots", { "Greater Desert Rune" })
			equip("Helmet", { "Greater Desert Rune" })
			local calcFunc = recalculate()
			local newBoots = makeItem(bases.Boots, { "Greater Glacial Rune" })
			local newHelmet = makeItem(bases.Helmet, { "Greater Iron Rune" })
			local replaced = calcFunc({ repItems = { Boots = newBoots, Helmet = newHelmet } })

			equip("Boots", { "Greater Glacial Rune" })
			equip("Helmet", { "Greater Iron Rune" })
			local _, equipped = recalculate()

			for _, stat in ipairs({ "FireResistTotal", "ColdResistTotal", "LightningResistTotal", "Armour", "TotalEHP" }) do
				assert.are.equals(equipped[stat], replaced[stat])
			end
		end)

		it("can be combined with a single replaced item", function()
			equip("Boots", { "Greater Desert Rune" })
			local calcFunc, base = recalculate()
			local output = calcFunc({
				repSlotName = "Gloves",
				repItem = makeItem(bases.Gloves, { }, { "+30% to Lightning Resistance" }),
				repItems = { Boots = makeItem(bases.Boots, { "Greater Glacial Rune" }) },
			})
			assert.are.equals(base.FireResistTotal - 18, output.FireResistTotal)
			assert.are.equals(base.ColdResistTotal + 18, output.ColdResistTotal)
			assert.are.equals(base.LightningResistTotal + 30, output.LightningResistTotal)
		end)
	end)

	describe("GetSockets", function()
		it("offers runes of the same tier", function()
			local items = { Boots = makeItem(bases.Boots, { "Greater Desert Rune" }) }
			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly)
			assert.are.equals(1, #sockets)
			assert.are.same({ "Greater Desert Rune", "Greater Glacial Rune", "Greater Storm Rune" }, sockets[1].candidates)
		end)

		it("only mixes kinds which are passed together", function()
			local items = { Boots = makeItem(bases.Boots, { "Greater Iron Rune" }) }
			assert.are.equals(0, #runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly))
			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceAndDefences)
			assert.are.same({ "Greater Desert Rune", "Greater Glacial Rune", "Greater Iron Rune", "Greater Storm Rune" }, sockets[1].candidates)
		end)

		it("leaves empty sockets, other runes and weapons alone", function()
			local items = {
				["Body Armour"] = makeItem(bases["Body Armour"], { "Greater Body Rune", "Greater Storm Rune", "None" }),
				["Weapon 1"] = makeItem("Wooden Club", { "Greater Desert Rune" }),
			}
			assert.are.same({ "Body Armour 2" }, getSocketNames(runeOptimiser.GetSockets(build.itemsTab, items, resistanceAndDefences)))
		end)

		it("leaves mirrored items alone", function()
			local items = { Boots = makeItem(bases.Boots, { "Greater Desert Rune" }, nil, "Mirrored") }
			assert.is_true(items.Boots.mirrored)
			assert.are.equals(0, #runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly))
		end)
	end)

	describe("GetResistShortage", function()
		local function shortage(fire, cold, lightning)
			return runeOptimiser.GetResistShortage({ MissingFireResist = fire, MissingColdResist = cold, MissingLightningResist = lightning })
		end

		it("prefers raising the lowest resistance", function()
			assert.are.equals(0, shortage(0, 0, 0))
			assert.is_true(shortage(20, 20, 20) < shortage(0, 20, 40))
			assert.is_true(shortage(0, 20, 20) < shortage(20, 20, 20))
		end)
	end)

	describe("Optimise", function()
		it("keeps the penalty as low as possible before looking at the score", function()
			local items = { Boots = makeItem(bases.Boots, { "Greater Desert Rune" }) }
			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceAndDefences)
			local scores = {
				["Greater Desert Rune"] = { 1, 5 },
				["Greater Glacial Rune"] = { 2, 0 },
				["Greater Storm Rune"] = { 3, 0 },
				["Greater Iron Rune"] = { 100, 1 },
			}
			local result = runeOptimiser.Optimise(items, sockets, function(changedItems)
				return unpack(scores[(changedItems.Boots or items.Boots).runes[1]])
			end)
			assert.are.same({ "Greater Storm Rune" }, result.items.Boots.runes)
			assert.are.same({ 3, 0, 1, 5 }, { result.score, result.penalty, result.baseScore, result.basePenalty })
		end)

		it("moves a resistance rune in the boots to make new gloves work", function()
			-- fire comes from the boots, cold from the old gloves
			local items = { Boots = equip("Boots", { "Greater Desert Rune" }) }
			equip("Gloves", { }, { "+18% to Cold Resistance" })
			local calcFunc, base = recalculate()
			local target = { Fire = base.FireResistTotal, Cold = base.ColdResistTotal, Lightning = base.LightningResistTotal }
			local newGloves = makeItem(bases.Gloves, { }, { "+25% to Fire Resistance" })
			local scoreFunc = getResistScore(calcFunc, target, { repSlotName = "Gloves", repItem = newGloves })

			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly)
			local result = runeOptimiser.Optimise(items, sockets, scoreFunc)

			assert.are.same({ { slotName = "Boots", index = 1, from = "Greater Desert Rune", to = "Greater Glacial Rune" } }, result.changes)
			assert.are.equals(18, result.score - result.baseScore)
			assert.are.equals(target.Fire + target.Cold + target.Lightning, result.score)
		end)

		it("does not modify the given items", function()
			local items = { Boots = equip("Boots", { "Greater Desert Rune" }) }
			local calcFunc = recalculate()
			local raw = items.Boots:BuildRaw()
			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly)
			local result = runeOptimiser.Optimise(items, sockets, function(changedItems)
				return calcFunc({ repItems = changedItems }).ColdResistTotal
			end)
			assert.are.same({ "Greater Glacial Rune" }, result.items.Boots.runes)
			assert.are.equals(items.Boots.id, result.items.Boots.id)
			assert.are.same({ "Greater Desert Rune" }, items.Boots.runes)
			assert.are.equals(raw, items.Boots:BuildRaw())
		end)

		it("changes nothing when there is nothing to gain", function()
			local items = {
				Boots = equip("Boots", { "Greater Desert Rune" }),
				Helmet = equip("Helmet", { "Greater Glacial Rune" }),
			}
			local calcFunc, base = recalculate()
			local target = { Fire = base.FireResistTotal, Cold = base.ColdResistTotal, Lightning = base.LightningResistTotal }
			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly)
			local result = runeOptimiser.Optimise(items, sockets, getResistScore(calcFunc, target))
			assert.are.same({ }, result.changes)
			assert.are.same({ }, result.items)
			assert.are.equals(result.baseScore, result.score)
		end)

		it("handles having no sockets to change", function()
			local result = runeOptimiser.Optimise({ }, { }, function() return 5 end)
			assert.are.equals(5, result.score)
			assert.are.same({ }, result.changes)
		end)

		it("replaces spare resistance with defences and the other way around", function()
			local items = {
				["Body Armour"] = equip("Body Armour", { "Greater Desert Rune" }, { "+200 to Armour" }),
				Boots = equip("Boots", { "Greater Iron Rune" }),
			}
			local calcFunc, base = recalculate()
			local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceAndDefences)
			-- fire is still needed, but the iron rune is worth more on the body armour
			local result = runeOptimiser.Optimise(items, sockets, function(changedItems)
				local output = calcFunc({ repItems = changedItems })
				return output.Armour + 10000 * math.min(output.FireResistTotal - base.FireResistTotal, 0)
			end)
			assert.are.same({
				{ slotName = "Body Armour", index = 1, from = "Greater Desert Rune", to = "Greater Iron Rune" },
				{ slotName = "Boots", index = 1, from = "Greater Iron Rune", to = "Greater Desert Rune" },
			}, result.changes)
			assert.is_true(result.score > result.baseScore)
		end)

		describe("with many sockets", function()
			local items, calcFunc, scoreFunc
			before_each(function()
				items = {
					["Body Armour"] = equip("Body Armour", { "Greater Desert Rune", "Greater Desert Rune" }, { "+100 to Armour" }),
					Boots = equip("Boots", { "Greater Desert Rune" }),
					Gloves = equip("Gloves", { "Greater Desert Rune" }, { "+40 to Armour" }),
					Helmet = equip("Helmet", { "Greater Desert Rune" }),
				}
				local base
				calcFunc, base = recalculate()
				local target = { Fire = base.FireResistTotal - 54, Cold = base.ColdResistTotal + 30, Lightning = base.LightningResistTotal + 18 }
				local resistScore = getResistScore(calcFunc, target)
				scoreFunc = function(changedItems)
					return 1000 * resistScore(changedItems) + calcFunc({ repItems = changedItems }).Armour
				end
			end)

			-- tries every assignment without any shortcuts
			local function getBestScore(sockets)
				local best = -math.huge
				local runes = { }
				local function try(socketIndex)
					local socket = sockets[socketIndex]
					if not socket then
						local changedItems = { }
						for slotName, item in pairs(items) do
							changedItems[slotName] = new("Item"):Item(item:BuildRaw())
						end
						for index, runeName in ipairs(runes) do
							changedItems[sockets[index].slotName].runes[sockets[index].index] = runeName
						end
						for _, item in pairs(changedItems) do
							item:UpdateRunes()
							item:BuildAndParseRaw()
						end
						best = math.max(best, scoreFunc(changedItems))
						return
					end
					for _, runeName in ipairs(socket.candidates) do
						runes[socketIndex] = runeName
						try(socketIndex + 1)
					end
				end
				try(1)
				return best
			end

			it("scores equivalent resistance assignments once and finds the best", function()
				local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly)
				assert.are.equals(5, #sockets)
				local result = runeOptimiser.Optimise(items, sockets, scoreFunc)
				assert.is_true(result.exhaustive)
				-- ways to distribute 5 sockets between 3 elements, rather than 3^5
				assert.are.equals(21, result.evaluations)
				assert.are.equals(getBestScore(sockets), result.score)
				assert.are.equals(3, #result.changes)
				assert.are.equals(result.score, scoreFunc(result.items))
			end)

			it("finds the best mix of kinds with both search methods", function()
				-- keeps trying every assignment fast
				items.Helmet = nil
				local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceAndDefences)
				local best = getBestScore(sockets)
				local full = runeOptimiser.Optimise(items, sockets, scoreFunc, { maxEvaluations = 10000 })
				assert.is_true(full.exhaustive)
				assert.is_true(math.abs(best - full.score) < 0.001)
				local localSearch = runeOptimiser.Optimise(items, sockets, scoreFunc, { maxEvaluations = 10 })
				assert.is_false(localSearch.exhaustive)
				assert.is_true(math.abs(best - localSearch.score) < 0.001)
			end)

			it("reports every evaluation", function()
				local sockets = runeOptimiser.GetSockets(build.itemsTab, items, resistanceOnly)
				local calls = 0
				local result = runeOptimiser.Optimise(items, sockets, scoreFunc, { onEvaluate = function() calls = calls + 1 end })
				assert.are.equals(result.evaluations, calls)
			end)
		end)
	end)
end)

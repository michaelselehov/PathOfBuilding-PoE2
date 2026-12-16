describe("TestTrapSockets", function()
	before_each(function()
		newBuild()
	end)

	local function equip(raw)
		local item = new("Item"):Item(raw)
		build.itemsTab:AddItem(item)
		build.itemsTab:EquipItemInSet(item, build.itemsTab.activeItemSetId)
		return item
	end

	local equippedTrap = "Rarity: RARE\nEquipped\nBasket Trap\nSockets: S S S\nRune: Iron Rune\nRune: Iron Rune\nRune: Ancient Rune of Mechanism"

	it("has a socket limit for all Traps", function()
		for name, base in pairs(data.itemBases) do
			if base.type == "Trap" then
				assert.are.equals(4, base.socketLimit, name)
			end
		end
	end)

	it("copies augments to a Trap with fewer sockets", function()
		equip(equippedTrap)
		for _, sockets in ipairs({ "", "Sockets: S\n", "Sockets: S S\n" }) do
			local item = new("Item"):Item("Rarity: RARE\nNew\nClay Trap\n" .. sockets .. "20% increased Physical Damage")
			build.itemsTab:CopyAnointsAndAugments(item, true, true, "Weapon 1")
			assert.are.equals(3, #item.sockets)
			assert.are.same({ "Iron Rune", "Iron Rune", "Ancient Rune of Mechanism" }, item.runes)
		end
	end)

	it("keeps the sockets of items with an unknown socket limit", function()
		equip(equippedTrap)
		local item = new("Item"):Item("Rarity: RARE\nNew\nClay Trap\nSockets: S\n20% increased Physical Damage")
		item.base = setmetatable({ socketLimit = false }, { __index = item.base })
		build.itemsTab:CopyAnointsAndAugments(item, true, true, "Weapon 1")
		assert.are.equals(1, #item.sockets)
		assert.are.same({ "Iron Rune" }, item.runes)
	end)

	it("processes the trade results of Traps", function()
		equip(equippedTrap)
		build.itemsTab.tradeQuery:PriceItem()
		local tradeQuery = build.itemsTab.tradeQuery
		tradeQuery.tradeQueryGenerator.lastAugmentBehaviour = "Copy Current"
		local results = { { item_string = "Rarity: RARE\nNew\nClay Trap\nSockets: S S\n20% increased Physical Damage" } }
		tradeQuery:ApplyAugmentBehaviour(results, "Weapon 1")
		assert.are.equals(3, #new("Item"):Item(results[1].item_string).runes)
		main:ClosePopup()
	end)
end)

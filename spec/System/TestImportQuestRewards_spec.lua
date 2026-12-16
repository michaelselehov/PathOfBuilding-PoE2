describe("TestImportQuestRewards", function()
	local input
	local bossFaces = "63 [BrokenFace|Broken Boss Faces]"
	local firstSpirit, secondSpirit, lastSpirit = "questAct 1FreythornKing In The Mists", "questAct 3Azak BogIgnagduk", "questInterlude 3Kriar VillageLythara"
	local venomDraught = "questAct 3Venom CryptsVenom Draught"
	local sevenPillars = "questInterlude 2QimahSeven Pillars"

	before_each(function()
		newBuild()
		input = build.configTab.input
	end)

	local function import(questStats, hashes)
		build.importTab:ImportQuestRewardConfig(questStats, hashes)
		runCallback("OnFrame")
	end

	it("knows the passive of every quest with a fixed reward", function()
		local seen = { }
		for _, quest in ipairs(data.questRewards) do
			if quest.useConfig and quest.Stat then
				assert.is_number(quest.PassiveHash, quest.Info)
			end
			if quest.PassiveHash then
				assert.is_nil(seen[quest.PassiveHash], quest.Info)
				seen[quest.PassiveHash] = true
			end
		end
	end)

	it("imports completed quests from the passives", function()
		import({ bossFaces }, { 46213, 14354, 55625, 1234 })
		assert.is_true(input[firstSpirit])
		assert.is_true(input[secondSpirit])
		assert.is_true(input[lastSpirit])
		assert.is_false(input["questAct 1ClearfellBeira"])
		assert.are.equals(100, build.calcsTab.mainOutput.Spirit)
		assert.are.equals(63, build.configTab.placeholder.configBossFaceBroken)
	end)

	it("disables quests which are not completed", function()
		input[lastSpirit] = true
		import({ bossFaces }, { 46213 })
		assert.is_true(input[firstSpirit])
		assert.is_false(input[secondSpirit])
		assert.is_false(input[lastSpirit])
	end)

	it("keeps the chosen rewards of completed quests", function()
		input[venomDraught] = "25% increased Stun Threshold"
		input[sevenPillars] = "+5 to all Attributes"
		import({ bossFaces }, { 52660 })
		assert.are.equals("25% increased Stun Threshold", input[venomDraught])
		assert.are.equals("+5 to all Attributes", input[sevenPillars])
		import({ bossFaces }, { })
		assert.are.equals("None", input[venomDraught])
		assert.are.equals("+5 to all Attributes", input[sevenPillars])
	end)

	it("still imports quest stats", function()
		import({ bossFaces, "+70 to [Spirit|Spirit]", "25% increased Stun Threshold" }, { 14354 })
		assert.is_true(input[firstSpirit])
		assert.is_false(input[secondSpirit])
		assert.is_true(input[lastSpirit])
		assert.are.equals("25% increased Stun Threshold", input[venomDraught])
	end)
end)

describe("Infiltrator", function()
	before_each(function()
		newBuild()
	end)

	local function setMods(mods)
		build.configTab.input.customMods = mods
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	local function setOption(var, value)
		build.configTab.input[var] = value
		build.configTab:BuildModList()
		build.buildFlag = true
		runCallback("OnFrame")
		return build.calcsTab.mainOutput
	end

	local function equip(raw)
		build.itemsTab:CreateDisplayItemFromRaw(raw)
		build.itemsTab:AddDisplayItem()
		runCallback("OnFrame")
	end

	it("parses all of its modifiers with an effect on the calculations", function()
		for _, line in ipairs({
			"20% of Damage from Hits is taken from your nearest Shade's Life before you",
			"Shades have 20% increased maximum Life",
			"Non-Instant Skills with Cooldowns have +1 Cooldown Use",
			"Non-Persistent Area Fire Skills are Detonators",
			"Skills detonated by Detonators deal 20% more Damage",
			"You have Stolen Sight while a Blinded enemy is in your Presence",
			"+1 to maximum Runic Ward per 5 Armour and Evasion on Equipped Body Armour",
			"+2 to maximum Runic Ward per 5 Energy Shield on Equipped Body Armour",
			"Chosen Skill has 100% increased Runic Ward Cost Efficiency and no Reservation",
		}) do
			local mods, extra = modLib.parseMod(line)
			assert.is_true(mods ~= nil and #mods > 0, line)
			assert.is_nil(extra, line)
		end
	end)

	it("grants Runic Ward from the Equipped Body Armour", function()
		equip("New Item\nRusted Cuirass\nQuality: 0")
		local base = build.calcsTab.mainOutput
		local armour, ward = base["ArmourOnBody Armour"], base.Ward or 0
		assert.is_true(armour > 0)
		local output = setMods("+1 to maximum Runic Ward per 5 Armour and Evasion on Equipped Body Armour")
		assert.are.equals(ward + math.floor(armour / 5), output.Ward)
	end)

	it("applies Stolen Sight only against Blinded enemies", function()
		local evasion = setMods("+1000 to Evasion Rating").Evasion
		local mods = "+1000 to Evasion Rating\nYou have Stolen Sight while a Blinded enemy is in your Presence"
		assert.are.equals(evasion, setMods(mods).Evasion)
		assert.is_near(evasion * 1.2, setOption("conditionEnemyBlinded", true).Evasion, 1)
	end)

	it("takes damage from the Life of a Shade", function()
		local mods = "20% of Damage from Hits is taken from your nearest Shade's Life before you"
		local before = setMods(mods).PhysicalMaximumHitTaken
		setOption("TotalShadeLife", 100000)
		assert.are.equals(before, build.calcsTab.mainOutput.PhysicalMaximumHitTaken)
		local output = setOption("conditionHaveShade", true)
		assert.is_near(before / 0.8, output.PhysicalMaximumHitTaken, before * 0.02)
		-- a Shade can't take more than its Life
		assert.is_near(before + 10, setOption("TotalShadeLife", 10).PhysicalMaximumHitTaken, 6)
	end)

	it("uses the Life of Shade Skills", function()
		local gemName
		for _, gem in pairs(data.gems) do
			for _, statSet in ipairs(gem.grantedEffect.statSets or { }) do
				if isValueInArray(statSet.stats or { }, "skill_shade_base_maximum_life") and not gem.grantedEffect.support then
					gemName = (not gemName or gem.name < gemName) and gem.name or gemName
				end
			end
		end
		assert.is_not_nil(gemName)
		build.skillsTab:PasteSocketGroup(gemName .. " 20/0 1")
		setOption("conditionHaveShade", true)
		local mods = "20% of Damage from Hits is taken from your nearest Shade's Life before you"
		local life = setMods(mods).TotalShadeLife
		assert.is_true(life > 0)
		assert.is_near(life * 1.2, setMods(mods .. "\nShades have 20% increased maximum Life").TotalShadeLife, 1)
	end)

	it("turns Non-Persistent Area Fire Skills into Detonators", function()
		equip("New Item\nBasket Trap")
		build.skillsTab:PasteSocketGroup("Fireball 20/0 1")
		build.mainSocketGroup = #build.skillsTab.socketGroupList
		setMods("")
		assert.is_nil(build.calcsTab.mainEnv.player.mainSkill.skillTypes[SkillType.Detonator])
		setMods("Non-Persistent Area Fire Skills are Detonators")
		assert.is_true(build.calcsTab.mainEnv.player.mainSkill.skillTypes[SkillType.Detonator])
	end)

	it("applies more Damage to detonated Skills", function()
		local mods = "Skills detonated by Detonators deal 20% more Damage"
		local function getDamage(gemName)
			newBuild()
			build.skillsTab:PasteSocketGroup(gemName .. " 20/0 1")
			build.mainSocketGroup = #build.skillsTab.socketGroupList
			local before = setMods(mods).AverageDamage
			return before, setOption("conditionDetonatedByDetonator", true).AverageDamage
		end
		local before, after = getDamage("Frost Bomb")
		assert.is_true(before > 0)
		assert.is_near(before * 1.2, after, before * 0.005)
		before, after = getDamage("Fireball")
		assert.is_true(before > 0)
		assert.are.equals(before, after)
	end)

	describe("Cadigan's Forge", function()
		local function allocate(skillLine)
			for id, node in pairs(build.spec.tree.nodes) do
				if node.ascendancyName == "Infiltrator" and node.isMultipleChoiceVariant then
					for _, option in ipairs(node.options) do
						if isValueInArray(option.stats, skillLine) then
							build.spec:SelectClass(build.spec.tree.ascendNameMap.Infiltrator.classId)
							build.spec:SelectAscendClass(build.spec.tree.ascendNameMap.Infiltrator.ascendClassId)
							build.spec:AllocNode(build.spec.nodes[id])
							build.spec:SwitchVariantNode(id, option.effectId)
							build.buildFlag = true
							runCallback("OnFrame")
							return option
						end
					end
				end
			end
		end

		local function getSkill(name)
			for _, activeSkill in ipairs(build.calcsTab.mainEnv.player.activeSkillList) do
				if activeSkill.activeEffect.grantedEffect.name == name then
					return activeSkill
				end
			end
		end

		it("removes the Reservation of the chosen Skill", function()
			assert.is_not_nil(allocate("Grants Skill: Leylines"))
			local leylines = getSkill("Leylines")
			assert.is_not_nil(leylines)
			assert.are.equals(0, leylines.activeEffect.grantedEffectLevel.spiritReservationFlat)
			assert.are.equals(0, build.calcsTab.mainOutput.SpiritReserved or 0)
		end)

		it("halves the Runic Ward Cost of the chosen Skill", function()
			assert.is_not_nil(allocate("Grants Skill: Conductive Runes"))
			local runes = getSkill("Conductive Runes")
			assert.is_not_nil(runes)
			assert.are.equals(100, runes.skillModList:Sum("INC", runes.skillCfg, "WardCostEfficiency"))
			for index, group in ipairs(build.skillsTab.socketGroupList) do
				if group.gemList[1] and group.gemList[1].skillId == runes.activeEffect.grantedEffect.id then
					build.mainSocketGroup = index
				end
			end
			build.buildFlag = true
			runCallback("OnFrame")
			assert.are.equals("Conductive Runes", build.calcsTab.mainEnv.player.mainSkill.activeEffect.grantedEffect.name)
			assert.is_near(7.5, build.calcsTab.mainOutput.WardCost, 0.51)
		end)
	end)

	it("only adds Cooldown Uses to Skills with Cooldowns", function()
		local line = "Non-Instant Skills with Cooldowns have +1 Cooldown Use"
		local function getUses(gemName)
			newBuild()
			build.skillsTab:PasteSocketGroup(gemName .. " 20/0 1")
			build.mainSocketGroup = #build.skillsTab.socketGroupList
			setMods(line)
			local skill = build.calcsTab.mainEnv.player.mainSkill
			return skill.skillModList:Sum("BASE", skill.skillCfg, "AdditionalCooldownUses")
		end
		assert.are.equals(1, getUses("Frost Bomb"))
		assert.are.equals(0, getUses("Fireball"))
	end)
end)

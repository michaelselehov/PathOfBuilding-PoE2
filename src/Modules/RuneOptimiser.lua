-- Path of Building
--
-- Module: Rune Optimiser
-- Finds the best way to swap runes between the sockets of a set of items.
--
-- The search does not know what a rune does. Which runes may replace each other is described by
-- rune kinds, and how good a result is gets decided by the score function given by the caller.
--
local ipairs = ipairs
local pairs = pairs
local t_concat = table.concat
local t_insert = table.insert
local t_sort = table.sort

---@class RuneKind
---@field matches fun(lines: string[]): boolean Receives the rune's lines on a given item, without Bonded lines

---@class RuneSocket
---@field slotName string
---@field index integer Socket index on the item
---@field rune string Current rune name
---@field candidates string[] Rune names which can be placed here, including the current one

---@class RuneVariant
---@field runes string[]
---@field changes integer Number of sockets which differ from the original item
---@field key string

---@class RuneChange
---@field slotName string
---@field index integer
---@field from string
---@field to string

---@class RuneOptimiserResult
---@field score number
---@field baseScore number Score without any changes
---@field penalty number|number[]
---@field basePenalty number|number[] Penalty without any changes
---@field detail any What the score function returned in addition for the best result
---@field changes RuneChange[]
---@field items table<string, Item> Only the items whose runes changed, keyed by slot name
---@field evaluations integer Number of times the score function was called
---@field exhaustive boolean Whether every combination was considered

local runeOptimiser = { }

local function allLinesMatch(lines, patterns)
	for _, line in ipairs(lines) do
		local matched = false
		for _, pattern in ipairs(patterns) do
			if line:match(pattern) then
				matched = true
				break
			end
		end
		if not matched then
			return false
		end
	end
	return #lines > 0
end

-- Runes are grouped by what they do on the item they are in, as e.g. a Desert Rune grants
-- resistance on armour but damage on weapons.
---@type table<string, RuneKind>
runeOptimiser.kinds = {
	elementalResistance = {
		matches = function(lines)
			return allLinesMatch(lines, {
				"^%+%d+%% to Fire Resistance$",
				"^%+%d+%% to Cold Resistance$",
				"^%+%d+%% to Lightning Resistance$",
			})
		end,
	},
	localDefences = {
		matches = function(lines)
			return allLinesMatch(lines, { "^%d+%% increased Armour, Evasion and Energy Shield$" })
		end,
	},
	attributes = {
		matches = function(lines)
			return allLinesMatch(lines, {
				"^%+%d+ to Strength$",
				"^%+%d+ to Dexterity$",
				"^%+%d+ to Intelligence$",
			})
		end,
	},
}

local elements = { "Fire", "Cold", "Lightning" }

-- Returns how far the elemental resistances are below their maximum, for use as a penalty.
-- Shortages are squared, so the lowest resistance matters the most and gets raised first.
---@param output Output
---@return number
function runeOptimiser.GetResistShortage(output)
	local shortage = 0
	for _, element in ipairs(elements) do
		shortage = shortage + (output["Missing" .. element .. "Resist"] or 0) ^ 2
	end
	return shortage
end

local function isInterchangeable(rune, kinds)
	if rune.type ~= "Rune" or rune.isSocketBound or rune.limit then
		return false
	end
	local lines = { }
	for _, modLine in ipairs(rune.modLines) do
		if not modLine.bonded then
			t_insert(lines, modLine.line)
		end
	end
	for _, kind in ipairs(kinds) do
		if kind.matches(lines) then
			return true
		end
	end
	return false
end

local function canSocketInItem(item, runeName)
	if not (item.corrupted or item.sanctified) then
		return true
	end
	for _, runeMod in pairs(data.itemMods.Runes[runeName] or { }) do
		if not runeMod.canSocketInCorruptedSanctified then
			return false
		end
	end
	return true
end

-- Returns the sockets whose rune can be exchanged for another one of the same tier.
-- Sockets which are empty or hold a rune of another kind are left alone.
---@param itemsTab ItemsTab
---@param items table<string, Item> Items keyed by slot name
---@param kinds RuneKind[] Kinds whose runes can all replace each other
---@return RuneSocket[]
function runeOptimiser.GetSockets(itemsTab, items, kinds)
	local sockets = { }
	for slotName, item in pairsSortByKey(items) do
		if item.base and item.itemSocketCount > 0 and not item.mirrored then
			local runesByName = { }
			local interchangeable = { }
			for _, rune in ipairs(itemsTab:GetValidRunesForItem(item)) do
				if rune.name ~= "None" and isInterchangeable(rune, kinds) and canSocketInItem(item, rune.name) then
					runesByName[rune.name] = rune
					t_insert(interchangeable, rune)
				end
			end
			for index = 1, item.itemSocketCount do
				local current = runesByName[item.runes[index]]
				if current then
					local candidates = { }
					for _, rune in ipairs(interchangeable) do
						if rune.req == current.req then
							t_insert(candidates, rune.name)
						end
					end
					if #candidates > 1 then
						t_sort(candidates)
						t_insert(sockets, { slotName = slotName, index = index, rune = current.name, candidates = candidates })
					end
				end
			end
		end
	end
	return sockets
end

-- Calculations add up modifiers in varying order, so rounding noise is ignored
local function compare(a, b)
	if math.abs(a - b) <= 1e-9 * math.max(1, math.abs(a), math.abs(b)) then
		return 0
	end
	return a > b and 1 or -1
end

-- Returns 1 if the first penalty is higher, -1 if it is lower and 0 if both are the same.
-- The first difference decides if there are several penalties.
---@param a number|number[]
---@param b number|number[]
---@return integer
function runeOptimiser.ComparePenalties(a, b)
	if type(a) == "number" then
		return compare(a, b)
	end
	for index, penalty in ipairs(a) do
		local comparison = compare(penalty, b[index])
		if comparison ~= 0 then
			return comparison
		end
	end
	return 0
end

---@param item Item
---@param runes string[]
---@return Item
function runeOptimiser.CopyItemWithRunes(item, runes)
	local copy = new("Item"):Item(item:BuildRaw())
	-- modifier sources refer to the item by id
	copy.id = item.id
	for index, runeName in ipairs(runes) do
		copy.runes[index] = runeName
	end
	copy:UpdateRunes()
	copy:BuildAndParseRaw()
	return copy
end

-- Identifies what the runes do, so that assignments with identical effects are only scored once.
-- Global modifiers on worn armour work the same in every slot, unless the item scales its runes.
local function getRuneEffectKey(slotName, item, runeName)
	local scalesRunes = (item.socketedRuneEffectModifier or 0) ~= 0 or (item.socketedAugmentItemEffectModifier or 0) ~= 0
	if item.base.armour and not scalesRunes and not slotName:match("^Weapon") then
		local baseType, specificType = item:GetSocketedAugmentTypes()
		local runeMods = data.itemMods.Runes[runeName]
		local lines = { }
		for _, slotType in ipairs({ baseType, specificType }) do
			local runeMod = runeMods[slotType]
			if runeMod then
				if runeMod.localMod then
					return slotName .. ":" .. runeName
				end
				for _, line in ipairs(runeMod) do
					t_insert(lines, line)
				end
				for _, line in ipairs(runeMod.bonded or { }) do
					t_insert(lines, "Bonded: " .. line)
				end
			end
		end
		return t_concat(lines, "\n")
	end
	return slotName .. ":" .. runeName
end

-- Returns every distinct set of runes the item can hold. Order within an item does not matter,
-- so the arrangement needing the fewest changes is used for each set.
---@return RuneVariant[]
local function getItemVariants(slotName, item, sockets)
	local variants = { }
	local variantsByKey = { }
	local runes = { }
	for index = 1, item.itemSocketCount do
		runes[index] = item.runes[index] or "None"
	end
	local function addVariants(socketIndex, changes)
		local socket = sockets[socketIndex]
		if not socket then
			local names, effects = { }, { }
			for _, changedSocket in ipairs(sockets) do
				local name = runes[changedSocket.index]
				t_insert(names, name)
				t_insert(effects, getRuneEffectKey(slotName, item, name))
			end
			t_sort(names)
			local key = t_concat(names, "|")
			local variant = variantsByKey[key]
			if not variant then
				variant = { key = key, effects = effects }
				variantsByKey[key] = variant
				t_insert(variants, variant)
			end
			if not variant.changes or changes < variant.changes then
				variant.changes = changes
				variant.runes = copyTable(runes)
			end
			return
		end
		for _, runeName in ipairs(socket.candidates) do
			runes[socket.index] = runeName
			addVariants(socketIndex + 1, changes + (runeName ~= socket.rune and 1 or 0))
		end
		runes[socket.index] = socket.rune
	end
	addVariants(1, 0)
	-- the unchanged item always comes first
	t_sort(variants, function(a, b)
		if a.changes ~= b.changes then
			return a.changes < b.changes
		end
		return a.key < b.key
	end)
	return variants
end

-- Finds the runes which give the lowest penalty, and among those the highest score. If several assignments share both,
-- the one needing the fewest changes is returned.
---@param items table<string, Item> Items keyed by slot name
---@param sockets RuneSocket[] The sockets which may be changed, see GetSockets
---@param scoreFunc fun(changedItems: table<string, Item>): number, (number|number[])?, any Receives only the items which differ from the given ones. Returns the score and optionally a penalty, which is always more important than the score. Penalties can also be a list, starting with the most important one. Anything returned after that is passed on with the result
---@param options? { maxEvaluations: integer?, onEvaluate: fun()?, getExtraChanges: fun(detail: any): integer } maxEvaluations limits how many assignments are tried before switching from trying everything to a local search. onEvaluate is called after each evaluation, e.g. to yield. getExtraChanges returns how many changes other than runes a result needs
---@return RuneOptimiserResult
function runeOptimiser.Optimise(items, sockets, scoreFunc, options)
	options = options or { }
	local maxEvaluations = options.maxEvaluations or 100

	local slots = { }
	local slotsByName = { }
	for _, socket in ipairs(sockets) do
		local slot = slotsByName[socket.slotName]
		if not slot then
			slot = { name = socket.slotName, item = items[socket.slotName], sockets = { }, variantItems = { } }
			slotsByName[socket.slotName] = slot
			t_insert(slots, slot)
		end
		t_insert(slot.sockets, socket)
	end
	for _, slot in ipairs(slots) do
		slot.variants = getItemVariants(slot.name, slot.item, slot.sockets)
	end

	-- a selection holds the index of the chosen variant for each slot
	local function getChangedItems(selection)
		local changedItems = { }
		for slotIndex, slot in ipairs(slots) do
			local variant = slot.variants[selection[slotIndex]]
			if variant.changes > 0 then
				slot.variantItems[variant] = slot.variantItems[variant] or runeOptimiser.CopyItemWithRunes(slot.item, variant.runes)
				changedItems[slot.name] = slot.variantItems[variant]
			end
		end
		return changedItems
	end
	local function getChangeCount(selection)
		local changes = 0
		for slotIndex, slot in ipairs(slots) do
			changes = changes + slot.variants[selection[slotIndex]].changes
		end
		return changes
	end
	local function getEffectKey(selection)
		local effects = { }
		for slotIndex, slot in ipairs(slots) do
			for _, effect in ipairs(slot.variants[selection[slotIndex]].effects) do
				t_insert(effects, effect)
			end
		end
		t_sort(effects)
		return t_concat(effects, "|")
	end

	local evaluations = 0
	local scores = { }
	local penalties = { }
	local details = { }
	local function getScore(selection)
		local key = getEffectKey(selection)
		if not scores[key] then
			local score, penalty, detail = scoreFunc(getChangedItems(selection))
			scores[key] = score
			penalties[key] = penalty or 0
			details[key] = detail
			evaluations = evaluations + 1
			if options.onEvaluate then
				options.onEvaluate()
			end
		end
		return scores[key], penalties[key], options.getExtraChanges and options.getExtraChanges(details[key]) or 0
	end

	local best = { }
	for slotIndex in ipairs(slots) do
		best[slotIndex] = 1
	end
	local baseScore, basePenalty, baseExtraChanges = getScore(best)
	local bestScore = baseScore
	local bestPenalty = basePenalty
	local bestChanges = baseExtraChanges
	local function considerSelection(selection)
		local score, penalty, extraChanges = getScore(selection)
		local changes = getChangeCount(selection) + extraChanges
		local comparison = runeOptimiser.ComparePenalties(bestPenalty, penalty)
		if comparison == 0 then
			comparison = compare(score, bestScore)
		end
		if comparison == 0 then
			comparison = compare(bestChanges, changes)
		end
		if comparison > 0 then
			best = copyTable(selection)
			bestScore = score
			bestPenalty = penalty
			bestChanges = changes
			return true
		end
		return false
	end

	-- Collect one selection per distinct effect, giving up once there are too many to try them all
	local distinct = { }
	local distinctByKey = { }
	local exhaustive = true
	local combinations = 1
	for _, slot in ipairs(slots) do
		combinations = combinations * #slot.variants
	end
	if combinations > maxEvaluations * 100 then
		exhaustive = false
	else
		local selection = { }
		local function collect(slotIndex)
			if not slots[slotIndex] then
				local key = getEffectKey(selection)
				local changes = getChangeCount(selection)
				local entry = distinctByKey[key]
				if not entry then
					if #distinct >= maxEvaluations then
						return false
					end
					entry = { }
					distinctByKey[key] = entry
					t_insert(distinct, entry)
				end
				if not entry.changes or changes < entry.changes then
					entry.changes = changes
					entry.selection = copyTable(selection)
				end
				return true
			end
			for variantIndex in ipairs(slots[slotIndex].variants) do
				selection[slotIndex] = variantIndex
				if not collect(slotIndex + 1) then
					return false
				end
			end
			return true
		end
		exhaustive = collect(1)
	end

	if exhaustive then
		for _, entry in ipairs(distinct) do
			considerSelection(entry.selection)
		end
	else
		-- Change one item at a time for as long as that helps, and only try changing two at once
		-- when it no longer does, e.g. to trade a defensive rune for a resistance in another item
		local improved = true
		while improved do
			improved = false
			for slotIndex, slot in ipairs(slots) do
				for variantIndex in ipairs(slot.variants) do
					local selection = copyTable(best)
					selection[slotIndex] = variantIndex
					improved = considerSelection(selection) or improved
				end
			end
			if not improved then
				for firstIndex = 1, #slots - 1 do
					for secondIndex = firstIndex + 1, #slots do
						for firstVariant in ipairs(slots[firstIndex].variants) do
							for secondVariant in ipairs(slots[secondIndex].variants) do
								local selection = copyTable(best)
								selection[firstIndex] = firstVariant
								selection[secondIndex] = secondVariant
								improved = considerSelection(selection) or improved
							end
						end
					end
				end
			end
		end
	end

	local changes = { }
	for slotIndex, slot in ipairs(slots) do
		local runes = slot.variants[best[slotIndex]].runes
		for _, socket in ipairs(slot.sockets) do
			if runes[socket.index] ~= socket.rune then
				t_insert(changes, { slotName = slot.name, index = socket.index, from = socket.rune, to = runes[socket.index] })
			end
		end
	end
	return {
		score = bestScore,
		baseScore = baseScore,
		penalty = bestPenalty,
		basePenalty = basePenalty,
		detail = details[getEffectKey(best)],
		changes = changes,
		items = getChangedItems(best),
		evaluations = evaluations,
		exhaustive = exhaustive,
	}
end

return runeOptimiser

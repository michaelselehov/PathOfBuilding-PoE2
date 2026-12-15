-- Path of Building
--
-- Module: Upgrade Finder
-- Finds the cheapest listing on the trade site which reaches a goal.
--
-- The trade site can only filter by a weighted sum of modifiers, which roughly predicts how good an item is.
-- Searches are sorted by price, so the first listing which really reaches the goal is the cheapest one above the
-- minimum weight. The minimum is raised until there is such a listing, and then lowered to look for cheaper ones.
--
local ipairs = ipairs
local m_max = math.max
local m_min = math.min
local t_insert = table.insert
local t_sort = table.sort

---@class UpgradeEvaluation
---@field passes boolean Whether the goal is reached
---@field shortfall number How far away the goal is, 0 if it is reached
---@field value number Exact value in the same unit as the weighted sum
---@field weight number? Weighted sum given by the trade site

---@class UpgradeFinderContext
---@field requiredValue number Value an item needs to reach the goal
---@field search fun(minWeight: number): { ids: string[], total: integer }?, string? Returns the first listing ids, cheapest first, and the number of all matches, or nil and an error
---@field fetch fun(ids: string[]): table[]?, string? Returns the listings in the same order, each with an id. Some may be missing
---@field evaluate fun(listing: table): UpgradeEvaluation? Returns nil for listings which can't be used
---@field onProgress? fun(progress: UpgradeFinderResult)
---@field maxSearches integer?
---@field maxListingsPerSearch integer?

---@class UpgradeFinderResult
---@field best table? Cheapest listing which reaches the goal
---@field found table[] All listings which reach the goal, cheapest first
---@field closest table? The listing closest to the goal, if none reaches it
---@field searches integer
---@field evaluated integer
---@field errMsg string?

local upgradeFinder = { }

local BLOCK_SIZE = 10

-- Estimates which weighted sum corresponds to the required value, based on the listings seen so far
local function estimateRequiredWeight(samples, requiredValue)
	if #samples < 5 then
		return nil
	end
	local ratios = { }
	for _, sample in ipairs(samples) do
		t_insert(ratios, sample.weight / sample.value)
	end
	t_sort(ratios)
	return requiredValue * ratios[math.ceil(#ratios / 2)]
end

-- The callbacks may yield, so this can be run in a coroutine
---@param context UpgradeFinderContext
---@return UpgradeFinderResult
function upgradeFinder.Find(context)
	local maxSearches = context.maxSearches or 12
	local maxListingsPerSearch = context.maxListingsPerSearch or 60
	local result = { found = { }, searches = 0, evaluated = 0 }
	local seen = { }
	local samples = { }
	local closestShortfall

	-- Goes through unseen listings from the cheapest one on, until one reaches the goal.
	-- Returns whether there is one, and whether all listings up to the best one have been seen
	local function checkListings(ids, total)
		local unseen = { }
		-- the trade site only returns the first ids
		local complete = total <= #ids
		for _, id in ipairs(ids) do
			if result.best and id == result.best.id then
				complete = true
				break
			end
			if not seen[id] then
				t_insert(unseen, id)
			end
		end
		local limit = m_min(#unseen, maxListingsPerSearch)
		for first = 1, limit, BLOCK_SIZE do
			local block = { }
			for index = first, m_min(first + BLOCK_SIZE - 1, limit) do
				t_insert(block, unseen[index])
				seen[unseen[index]] = true
			end
			local listings, errMsg = context.fetch(block)
			if not listings then
				result.errMsg = errMsg
				return false, false
			end
			for _, listing in ipairs(listings) do
				local evaluation = context.evaluate(listing)
				result.evaluated = result.evaluated + 1
				if evaluation then
					if evaluation.weight and evaluation.weight > 0 and evaluation.value > 0 then
						t_insert(samples, evaluation)
					end
					if evaluation.passes then
						result.best = listing
						result.closest = nil
						t_insert(result.found, 1, listing)
						return true, true
					elseif not result.best and (not closestShortfall or evaluation.shortfall < closestShortfall) then
						closestShortfall = evaluation.shortfall
						result.closest = listing
					end
				end
				if context.onProgress then
					context.onProgress(result)
				end
			end
		end
		return false, complete and limit == #unseen
	end

	-- weighted sums ignore that modifiers multiply each other, so less than the required value can be enough
	local minWeight = m_max(context.requiredValue * 0.8, 1)
	local tooLow, tooHigh
	-- every listing from this weighted sum on which is cheaper than the best one has been checked
	local checkedWeight
	local misses = 0
	while result.searches < maxSearches do
		result.searches = result.searches + 1
		if context.onProgress then
			context.onProgress(result)
		end
		local response, errMsg = context.search(minWeight)
		if not response then
			result.errMsg = errMsg
			break
		end
		local hadBest = result.best ~= nil
		local found, complete = checkListings(response.ids, response.total)
		if result.errMsg then
			break
		end
		if result.best then
			-- anything cheaper has to have a lower weighted sum
			misses = (found or not hadBest) and 0 or misses + 1
			if misses >= 3 then
				break
			end
			if complete then
				checkedWeight = minWeight
				minWeight = minWeight * 0.8
			else
				-- there are too many cheaper listings to check, so only look at the more promising ones
				minWeight = (minWeight + checkedWeight) / 2
			end
		elseif #response.ids == 0 then
			tooHigh = minWeight
			if tooLow then
				if tooHigh / tooLow < 1.05 then
					break
				end
				minWeight = (tooLow + tooHigh) / 2
			else
				minWeight = minWeight * 0.7
			end
		elseif complete then
			-- nothing with this weighted sum is good enough, but the prediction may be off
			misses = misses + 1
			if misses > 3 then
				break
			end
			tooHigh = m_min(tooHigh or minWeight, minWeight)
			tooLow = nil
			minWeight = minWeight * 0.85
		else
			tooLow = minWeight
			if tooHigh then
				if tooHigh / tooLow < 1.05 then
					break
				end
				minWeight = (tooLow + tooHigh) / 2
			else
				local estimate = estimateRequiredWeight(samples, context.requiredValue) or 0
				minWeight = m_min(m_max(minWeight * 1.15, estimate), minWeight * 1.6)
			end
		end
	end
	return result
end

return upgradeFinder

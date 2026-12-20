-- Path of Building
--
-- Class: Trade Upgrade Finder
-- Looks for the cheapest item on the trade site which improves a stat by a given amount.
--
local dkjson = require "dkjson"
local attributeOptimiser = LoadModule("Modules/AttributeOptimiser")
local runeOptimiser = LoadModule("Modules/RuneOptimiser")
local upgradeFinder = LoadModule("Modules/UpgradeFinder")

local ipairs = ipairs
local m_max = math.max
local s_format = string.format
local t_insert = table.insert

local LIMIT_COUNT = 3
-- items which can't be used are never closer to the goal than others
local UNUSABLE_SHORTFALL = 1e6

---@class UpgradeGoal
---@field target { stat: PowerStat, change: number } Minimum change in percent
---@field limits { stat: PowerStat, change: number }[] Minimum changes in percent, usually 0 or less

---@class TradeUpgradeFinder
local TradeUpgradeFinderClass = newClass("TradeUpgradeFinder")

---@param tradeQuery TradeQuery
function TradeUpgradeFinderClass:TradeUpgradeFinder(tradeQuery)
	self.tradeQuery = tradeQuery
	self.itemsTab = tradeQuery.itemsTab
	-- the search in progress
	self.job = nil
	-- last values entered
	self.lastGoal = nil
	return self
end

-- Returns the change in percent, where more is always better
local function getChange(tradeQuery, baseOutput, output, stat)
	return tradeQuery:ComputeStatDetails(baseOutput, output, { stat })[1].percentChange
end

-- Returns how far away the goal is, as the sum of missing percentages
---@param goal UpgradeGoal
---@return number shortfall
---@return number change Change of the target stat in percent
function TradeUpgradeFinderClass:GetShortfall(goal, baseOutput, output)
	local change = getChange(self.tradeQuery, baseOutput, output, goal.target.stat)
	local shortfall = m_max(0, goal.target.change - change)
	for _, limit in ipairs(goal.limits) do
		shortfall = shortfall + m_max(0, limit.change - getChange(self.tradeQuery, baseOutput, output, limit.stat))
	end
	-- ignore rounding noise
	return shortfall > 1e-6 and shortfall or 0, change
end

-- Every stat counts the same, as reaching the goal depends on all of them
---@param goal UpgradeGoal
---@return table[] statWeights
---@return number requiredRatio Weighted ratio of an item which just reaches the goal
function TradeUpgradeFinderClass:GetStatWeights(goal, baseOutput)
	local statWeights = { }
	local requiredRatio = 0
	for _, entry in ipairs({ goal.target, unpack(goal.limits) }) do
		local stat = entry.stat
		t_insert(statWeights, { label = stat.label, stat = stat.stat, transform = stat.transform, weightMult = 1 })
		requiredRatio = requiredRatio + entry.change / 100
	end
	return statWeights, requiredRatio + self.tradeQuery.tradeQueryGenerator.WeightedRatioOutputs(baseOutput, baseOutput, statWeights)
end

---@param row_idx integer
function TradeUpgradeFinderClass:IsActive(row_idx)
	return self.job ~= nil and (not row_idx or self.job.row_idx == row_idx)
end

function TradeUpgradeFinderClass:Cancel()
	self.job = nil
	main.onFrameFuncs["TradeUpgradeFinder"] = nil
	self:SetNotice("")
end

function TradeUpgradeFinderClass:SetNotice(text)
	local notice = self.tradeQuery.controls.pbNotice
	if notice then
		self.tradeQuery:SetNotice(notice, text)
	end
end

-- Generates the weights, and then starts searching
---@param row_idx integer
---@param slot ItemSlotControl
---@param goal UpgradeGoal
---@param options { includeCorrupted: boolean }
function TradeUpgradeFinderClass:Start(row_idx, slot, goal, options)
	local generator = self.tradeQuery.tradeQueryGenerator
	local job = { row_idx = row_idx, slotName = slot.slotName, goal = goal }
	job.calcFunc, job.baseOutput = self.itemsTab.build.calcsTab:GetMiscCalculator()
	job.statWeights, job.requiredRatio = self:GetStatWeights(goal, job.baseOutput)
	self.job = job
	main.onFrameFuncs["TradeUpgradeFinder"] = function()
		self:OnFrame()
	end

	generator.tradeTypeIndex = generator.tradeTypeIndex or 1
	generator.lastAugmentBehaviour = generator.lastAugmentBehaviour or "Copy Current"
	generator.lastAnointBehaviour = generator.lastAnointBehaviour or "Copy Current"
	generator.requesterContext = { }
	generator.requesterCallback = function(_, query, errMsg)
		if self.job ~= job then
			return
		elseif errMsg then
			self:Cancel()
			self:SetNotice(colorCodes.NEGATIVE .. errMsg)
			return
		end
		job.baseValue = generator.calcContext.baseStatValue
		self:StartSearch(query)
	end
	-- the maximum price of other searches doesn't make sense here
	local lastMaxPrice = generator.lastMaxPrice
	local lastContext = generator.calcContext
	generator.lastMaxPrice = nil
	generator:StartQuery(slot, {
		statWeights = job.statWeights,
		includeCorrupted = options.includeCorrupted,
		includeMirrored = generator.lastIncludeMirrored ~= false,
		jewelType = "Base",
	})
	generator.lastMaxPrice = lastMaxPrice
	if generator.calcContext == lastContext then
		self:Cancel()
		self:SetNotice(colorCodes.NEGATIVE .. "Searching for this kind of item is not supported")
	end
end

-- Waits for a request to finish. Has to be called in the coroutine of the job
---@param request fun(callback: fun(result: any, errMsg: string?))
local function await(request)
	local done, result, errMsg
	request(function(...)
		done = true
		result, errMsg = ...
	end)
	while not done do
		coroutine.yield()
	end
	return result, errMsg
end

---@param query table See TradeQueryGenerator:FinishQuery
function TradeUpgradeFinderClass:StartSearch(query)
	local job = self.job
	local tradeQuery = self.tradeQuery
	local requests = tradeQuery.tradeQueryRequests
	-- other listings often have prices which the seller doesn't honour
	query.status = { option = "securable" }

	local function search(minWeight)
		query.stats[1].value = { min = minWeight }
		local body = dkjson.encode({ query = query, sort = { price = "asc" } })
		local response, errMsg = await(function(callback)
			requests:PerformSearch(tradeQuery.pbRealm, tradeQuery.pbLeague, body, callback)
		end)
		if errMsg == "No Matching Results Found" then
			return { ids = { }, total = 0 }
		elseif errMsg then
			return nil, errMsg
		end
		job.query, job.queryId = body, response.id
		return { ids = response.result, total = response.total or #response.result }
	end

	local function fetch(ids)
		local url = requests.hostName .. "api/trade2/fetch/" .. table.concat(ids, ",") .. "?query=" .. job.queryId
		local listings, errMsg = await(function(callback)
			requests:FetchResultBlock(url, callback)
		end)
		if not listings then
			return nil, errMsg
		end
		local order = { }
		for index, id in ipairs(ids) do
			order[id] = index
		end
		table.sort(listings, function(a, b)
			return (order[a.id] or 0) < (order[b.id] or 0)
		end)
		return listings
	end

	job.co = coroutine.create(function()
		return upgradeFinder.Find({
			requiredValue = job.requiredRatio * 1000 - job.baseValue,
			search = search,
			fetch = fetch,
			evaluate = function(listing)
				return self:Evaluate(job, listing)
			end,
			onProgress = function(progress)
				if progress.best and progress.best ~= job.best then
					job.best = progress.best
					job.bestQuery, job.bestQueryId = job.query, job.queryId
				end
				-- there is only little space next to the buttons
				self:SetNotice(s_format("^7%d checked%s", progress.evaluated,
					progress.best and ", best: " .. self:GetPriceText(progress.best) or ""))
			end,
		})
	end)
end

-- Calculates whether a listing reaches the goal, with other runes if necessary
---@return UpgradeEvaluation?
function TradeUpgradeFinderClass:Evaluate(job, listing)
	local tradeQuery = self.tradeQuery
	local function yieldIfNeeded()
		if GetTime() - job.resumeTime > 50 then
			coroutine.yield()
		end
	end
	yieldIfNeeded()
	if not tradeQuery:FilterToSafeItems({ listing }, job.slotName)[1] then
		return nil
	end
	local safeItem = new("Item"):Item(listing.item_string)
	-- like for "Find best", assume that the user adds quality if they buy the item
	if safeItem.base then
		safeItem:NormaliseQuality()
		listing.item_string = safeItem:BuildRaw()
	end
	tradeQuery:ApplyAugmentBehaviour({ listing }, job.slotName)
	local item = new("Item"):Item(listing.item_string)

	local state = tradeQuery:GetRuneState()
	local function getScore(output)
		local shortfall = self:GetShortfall(job.goal, job.baseOutput, output)
		local resistShortage = state.prioritiseResistCap and runeOptimiser.GetResistShortage(output) or 0
		return tradeQuery.tradeQueryGenerator.WeightedRatioOutputs(job.baseOutput, output, job.statWeights), shortfall, resistShortage
	end
	local output = job.calcFunc({ repSlotName = job.slotName, repItem = item })
	local optimise = tradeQuery:ShouldOptimiseRunes(job.slotName)
	local score, shortfall, resistShortage = getScore(output)
	local runeSwap = optimise and { state = state, slotName = job.slotName, item = item, equippedItems = { }, changes = { }, weight = score } or nil
	local meetAttributes = optimise and state.meetAttributes
	local attributeShortage = meetAttributes and attributeOptimiser.GetShortage(output) or 0
	if optimise and (shortfall > 0 or resistShortage > 0 or attributeShortage > 0) then
		runeSwap = tradeQuery:OptimiseItemRunes(job.slotName, item, state, yieldIfNeeded, function(newOutput)
			local newScore, newShortfall, newResistShortage = getScore(newOutput)
			-- reaching the goal is more important than the resistances
			return newScore, newShortfall * 1e6 + newResistShortage
		end)
		output = job.calcFunc(tradeQuery:GetRuneSwapOverride(runeSwap))
		score, shortfall = getScore(output)
		attributeShortage = meetAttributes and attributeOptimiser.GetShortage(output) or 0
	end
	listing.runeSwap = runeSwap
	local changes = { }
	for _, entry in ipairs({ job.goal.target, unpack(job.goal.limits) }) do
		t_insert(changes, { label = entry.stat.label, change = getChange(tradeQuery, job.baseOutput, output, entry.stat), required = entry.change })
	end
	local passes = shortfall == 0 and attributeShortage == 0
	listing.goal = {
		state = state,
		optimise = tradeQuery.optimiseRunes,
		changes = changes,
		passes = passes,
		missingAttributes = meetAttributes and attributeOptimiser.GetMissing(output) or { },
	}
	return {
		passes = passes,
		shortfall = shortfall + (attributeShortage > 0 and UNUSABLE_SHORTFALL + attributeShortage or 0),
		value = score * 1000 - job.baseValue,
		weight = tonumber((tostring(listing.weight):gsub(",", ""))),
	}
end

function TradeUpgradeFinderClass:OnFrame()
	local job = self.job
	if not job or not self.tradeQuery:IsTraderOpen() then
		self:Cancel()
		return
	end
	if job.calcFunc ~= self.itemsTab.build.calcsTab:GetMiscCalculator() then
		self:Cancel()
		self:SetNotice(colorCodes.WARNING .. "Search stopped, as the build has changed")
		return
	end
	if not job.co then
		-- the weights are still being generated
		return
	end
	job.resumeTime = GetTime()
	local success, result = coroutine.resume(job.co)
	if not success then
		self:Cancel()
		if launch.devMode then
			error(result)
		end
		self:SetNotice(colorCodes.NEGATIVE .. "Error: the search failed")
	elseif coroutine.status(job.co) == "dead" then
		self:Finish(job, result)
	end
end

---@param result UpgradeFinderResult
function TradeUpgradeFinderClass:Finish(job, result)
	local tradeQuery = self.tradeQuery
	self:Cancel()
	local listings = result.best and result.found or { result.closest }
	if listings[1] then
		tradeQuery.resultTbl[job.row_idx] = listings
		tradeQuery.lastQueries[job.row_idx] = job.bestQuery or job.query
		-- found from the cheapest one on
		tradeQuery.keepResultOrder[job.row_idx] = true
		tradeQuery:UpdateControlsWithItems(job.row_idx)
		tradeQuery.controls["uri" .. job.row_idx]:SetText(tradeQuery.tradeQueryRequests:buildUrl(tradeQuery.hostName .. "trade2/search", tradeQuery.pbRealm, tradeQuery.pbLeague, job.bestQueryId or job.queryId), true)
	end

	local lines = { }
	local target = job.goal.target
	local goalText = s_format("%+g%% %s", target.change, target.stat.label)
	if result.best then
		t_insert(lines, "^7Cheapest item found for " .. goalText .. ":")
	elseif result.closest then
		t_insert(lines, "^7Nothing found for " .. goalText .. ". The closest item is:")
	elseif not result.errMsg then
		t_insert(lines, "^7Nothing found for " .. goalText .. ".")
	end
	local listing = listings[1]
	if listing then
		local item = new("Item"):Item(listing.item_string)
		t_insert(lines, s_format("%s%s^7 for %s%s", colorCodes[item.rarity] or "^7", item.name, colorCodes.CURRENCY, self:GetPriceText(listing)))
		t_insert(lines, "")
		for _, text in ipairs(self:GetChangeTexts(listing)) do
			t_insert(lines, text)
		end
		if listing.goal.missingAttributes[1] then
			t_insert(lines, colorCodes.NEGATIVE .. "Missing attributes: " .. table.concat(listing.goal.missingAttributes, ", "))
		end
		local changeTexts = listing.runeSwap and tradeQuery:GetRuneSwapTexts(listing.runeSwap) or { }
		if changeTexts[1] then
			t_insert(lines, "")
			t_insert(lines, "^7With these changes:")
			for _, text in ipairs(changeTexts) do
				t_insert(lines, "^7" .. text)
			end
		end
		t_insert(lines, "")
	end
	if result.errMsg then
		t_insert(lines, colorCodes.NEGATIVE .. "The search was stopped early: " .. result.errMsg)
	end
	t_insert(lines, s_format("^8%d searches, %d items checked", result.searches, result.evaluated))
	main:OpenMessagePopup("Find upgrade", table.concat(lines, "\n"))
end

-- Returns e.g. "2 chaos (14.3 exalted)"
---@return string
function TradeUpgradeFinderClass:GetPriceText(listing)
	local text = s_format("%s %s", listing.amount, listing.currency)
	if listing.currency ~= "exalted" then
		local price = self.tradeQuery:ConvertCurrencyToDivs(listing.currency, listing.amount)
		local exalted = self.tradeQuery:ConvertCurrencyToDivs("exalted", 1)
		if price and exalted and exalted > 0 then
			text = s_format("%s (%.1f exalted)", text, price / exalted)
		end
	end
	return text
end

-- Returns one line for each stat of the goal
---@return string[]
function TradeUpgradeFinderClass:GetChangeTexts(listing)
	local texts = { }
	for _, entry in ipairs(listing.goal.changes) do
		local color = entry.change >= entry.required - 1e-6 and colorCodes.POSITIVE or colorCodes.NEGATIVE
		t_insert(texts, s_format("^7%s: %s%+.1f%%^7 (at least %+g%%)", entry.label, color, entry.change, entry.required))
	end
	return texts
end

-- Returns the text shown next to a result, unless it was found differently or is outdated
---@return string?
function TradeUpgradeFinderClass:GetResultDetail(result)
	local goal = result.goal
	if not goal or goal.optimise ~= self.tradeQuery.optimiseRunes or not self.tradeQuery:IsRuneStateCurrent(goal.state) then
		return nil
	end
	local target = goal.changes[1]
	return s_format("%s%+.1f%% %s", goal.passes and colorCodes.POSITIVE or colorCodes.WARNING, target.change, target.label)
end

-- Asks for the goal
---@param row_idx integer
---@param slot ItemSlotControl
function TradeUpgradeFinderClass:OpenPopup(row_idx, slot)
	local generator = self.tradeQuery.tradeQueryGenerator
	local stats, limitStats = { }, { { label = "None" } }
	for _, stat in ipairs(data.powerStatList) do
		if stat.stat and not stat.ignoreForItems then
			t_insert(stats, stat)
			t_insert(limitStats, stat)
		end
	end
	local function selectStat(control, statName)
		for index, stat in ipairs(control.list) do
			if stat.stat == statName then
				control.selIndex = index
			end
		end
	end

	-- suggest improving the defences without losing what else is being searched for
	local last = self.lastGoal
	if not last then
		last = { target = { stat = { stat = "TotalEHP" }, change = 10 }, limits = { } }
		for _, stat in ipairs(self.tradeQuery.statSortSelectionList) do
			if stat.stat ~= "TotalEHP" and #last.limits < LIMIT_COUNT then
				t_insert(last.limits, { stat = stat, change = 0 })
			end
		end
	end

	local controls = { }
	controls.target = new("DropDownControl"):DropDownControl({ "TOPLEFT", nil, "TOPLEFT" }, { 130, 30, 220, 20 }, stats)
	selectStat(controls.target, last.target.stat.stat)
	controls.targetLabel = new("LabelControl"):LabelControl({ "RIGHT", controls.target, "LEFT" }, { -5, 0, 0, 16 }, "^7Improve:")
	controls.targetChange = new("EditControl"):EditControl({ "LEFT", controls.target, "RIGHT" }, { 85, 0, 60, 20 }, tostring(last.target.change), nil, "^%d.", 5)
	controls.targetChangeLabel = new("LabelControl"):LabelControl({ "RIGHT", controls.targetChange, "LEFT" }, { -5, 0, 0, 16 }, "^7by at least")
	controls.targetPercent = new("LabelControl"):LabelControl({ "LEFT", controls.targetChange, "RIGHT" }, { 4, 0, 0, 16 }, "^7%")
	local lastControl = controls.target
	for index = 1, LIMIT_COUNT do
		local limit = last.limits[index]
		local control = new("DropDownControl"):DropDownControl({ "TOPLEFT", lastControl, "BOTTOMLEFT" }, { 0, index == 1 and 12 or 4, 220, 20 }, limitStats)
		if limit then
			selectStat(control, limit.stat.stat)
		end
		controls["limit" .. index] = control
		controls["limitLabel" .. index] = new("LabelControl"):LabelControl({ "RIGHT", control, "LEFT" }, { -5, 0, 0, 16 }, index == 1 and "^7Don't lose:" or "^7and:")
		local change = new("EditControl"):EditControl({ "LEFT", control, "RIGHT" }, { 85, 0, 60, 20 }, limit and tostring(0 - limit.change) or "0", nil, "^%d.", 5)
		change.enabled = function() return control.selIndex > 1 end
		controls["limitChange" .. index] = change
		controls["limitChangeLabel" .. index] = new("LabelControl"):LabelControl({ "RIGHT", change, "LEFT" }, { -5, 0, 0, 16 }, "^7more than")
		controls["limitPercent" .. index] = new("LabelControl"):LabelControl({ "LEFT", change, "RIGHT" }, { 4, 0, 0, 16 }, "^7%")
		lastControl = control
	end
	controls.maxLevel = new("EditControl"):EditControl({ "TOPLEFT", lastControl, "BOTTOMLEFT" }, { 0, 12, 60, 20 }, generator.lastMaxLevel and tostring(generator.lastMaxLevel) or "", nil, "%D", 3)
	controls.maxLevelLabel = new("LabelControl"):LabelControl({ "RIGHT", controls.maxLevel, "LEFT" }, { -5, 0, 0, 16 }, "^7Max Level:")
	controls.includeCorrupted = new("CheckBoxControl"):CheckBoxControl({ "LEFT", controls.maxLevel, "RIGHT" }, { 140, 0, 20 }, "^7Corrupted Mods:", nil, "Includes corruption implicit modifiers in the weighted sum.", generator.lastIncludeCorrupted ~= false)
	controls.note = new("LabelControl"):LabelControl({ "TOPLEFT", nil, "TOPLEFT" }, { 20, 172, 0, 14 }, "^8Only searches for instant buyout. Rune settings of the trader are used.")

	controls.search = new("ButtonControl"):ButtonControl({ "BOTTOM", nil, "BOTTOM" }, { -45, -10, 80, 20 }, "Search", function()
		local goal = {
			target = { stat = controls.target:GetSelValue(), change = tonumber(controls.targetChange.buf) },
			limits = { },
		}
		for index = 1, LIMIT_COUNT do
			local stat = controls["limit" .. index]:GetSelValue()
			if stat.stat and stat.stat ~= goal.target.stat.stat then
				t_insert(goal.limits, { stat = stat, change = 0 - (tonumber(controls["limitChange" .. index].buf) or 0) })
			end
		end
		self.lastGoal = goal
		generator.lastMaxLevel = tonumber(controls.maxLevel.buf)
		generator.lastIncludeCorrupted = controls.includeCorrupted.state
		main:ClosePopup()
		self:Start(row_idx, slot, goal, { includeCorrupted = controls.includeCorrupted.state })
	end)
	controls.search.enabled = function()
		return (tonumber(controls.targetChange.buf) or 0) > 0
	end
	controls.cancel = new("ButtonControl"):ButtonControl({ "BOTTOM", nil, "BOTTOM" }, { 45, -10, 80, 20 }, "Cancel", function()
		main:ClosePopup()
	end)
	main:OpenPopup(530, 235, "Find cheapest upgrade", controls, "search", "targetChange", "cancel")
end

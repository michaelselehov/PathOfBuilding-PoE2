describe("UpgradeFinder", function()
	local upgradeFinder = LoadModule("Modules/UpgradeFinder")

	-- A market where the weighted sum only roughly predicts the value, and the value only roughly predicts the price
	local function makeMarket(seed, count, weightNoise)
		-- the results should not depend on the platform's random number generator
		local state = seed
		local function random()
			state = (state * 16807) % 2147483647
			return state / 2147483647
		end
		local market = { }
		for index = 1, count do
			local value = 100 * random() ^ 2 * 3
			local weight = value * (0.8 + weightNoise * (random() - 0.5) * 2)
			local price = math.exp(value / 40) * (0.5 + 3 * random() ^ 2)
			table.insert(market, { id = "id" .. index, value = value, weight = weight, price = price })
		end
		table.sort(market, function(a, b) return a.price < b.price end)
		return market
	end

	local function makeContext(market, requiredValue)
		local byId = { }
		for _, listing in ipairs(market) do
			byId[listing.id] = listing
		end
		return {
			requiredValue = requiredValue,
			search = function(minWeight)
				local ids, total = { }, 0
				for _, listing in ipairs(market) do
					if listing.weight >= minWeight then
						total = total + 1
						if #ids < 100 then
							table.insert(ids, listing.id)
						end
					end
				end
				return { ids = ids, total = total }
			end,
			fetch = function(ids)
				assert.is_true(#ids <= 10)
				local listings = { }
				for _, id in ipairs(ids) do
					table.insert(listings, byId[id])
				end
				return listings
			end,
			evaluate = function(listing)
				return {
					passes = listing.value >= requiredValue,
					shortfall = math.max(0, requiredValue - listing.value),
					value = listing.value,
					weight = listing.weight,
				}
			end,
		}
	end

	local function getCheapest(market, requiredValue)
		for _, listing in ipairs(market) do
			if listing.value >= requiredValue then
				return listing
			end
		end
	end

	it("finds the cheapest listing when the weights are exact", function()
		for seed = 1, 20 do
			local market = makeMarket(seed, 3000, 0)
			local result = upgradeFinder.Find(makeContext(market, 120))
			assert.are.equals(getCheapest(market, 120).id, result.best and result.best.id)
		end
	end)

	it("gets close to the cheapest listing when the weights are rough", function()
		local runs, optimal, overpaid = 0, 0, 0
		for seed = 1, 40 do
			for _, requiredValue in ipairs({ 40, 120, 220 }) do
				local market = makeMarket(seed, 3000, 0.2)
				local result = upgradeFinder.Find(makeContext(market, requiredValue))
				local cheapest = getCheapest(market, requiredValue)
				assert.is_not_nil(result.best)
				assert.is_true(result.best.value >= requiredValue)
				runs = runs + 1
				optimal = optimal + (result.best == cheapest and 1 or 0)
				overpaid = overpaid + result.best.price / cheapest.price - 1
				if os.getenv("PRINT_FINDER") then
					print(string.format("F seed %d goal %d: %.1f vs %.1f, %d searches, %d evaluated", seed, requiredValue, result.best.price, cheapest.price, result.searches, result.evaluated))
				end
			end
		end
		if os.getenv("PRINT_FINDER") then
			print(string.format("F optimal %d/%d, overpaid %.1f%%", optimal, runs, overpaid / runs * 100))
		end
		assert.is_true(optimal / runs >= 0.8)
		assert.is_true(overpaid / runs <= 0.1)
	end)

	it("returns the closest listing when the goal can't be reached", function()
		local market = makeMarket(1, 500, 0.1)
		local result = upgradeFinder.Find(makeContext(market, 1000))
		assert.is_nil(result.best)
		assert.are.same({ }, result.found)
		assert.is_not_nil(result.closest)
		assert.is_true(result.searches <= 12)
	end)

	it("lists what it found from the cheapest on", function()
		local result = upgradeFinder.Find(makeContext(makeMarket(3, 3000, 0.2), 120))
		assert.are.equals(result.best, result.found[1])
		for index = 2, #result.found do
			assert.is_true(result.found[index - 1].price <= result.found[index].price)
		end
	end)

	it("stops on errors, but keeps what it has found", function()
		local context = makeContext(makeMarket(1, 3000, 0.2), 120)
		local search = context.search
		local searches = 0
		context.search = function(minWeight)
			searches = searches + 1
			local result = upgradeFinder and search(minWeight)
			if context.failing then
				return nil, "rate limited"
			end
			return result
		end
		context.onProgress = function(progress)
			context.failing = progress.best ~= nil
		end
		local result = upgradeFinder.Find(context)
		assert.are.equals("rate limited", result.errMsg)
		assert.is_not_nil(result.best)
	end)

	it("copes with listings which are gone or can't be used", function()
		local market = makeMarket(2, 3000, 0.1)
		local context = makeContext(market, 120)
		local fetch, evaluate = context.fetch, context.evaluate
		context.fetch = function(ids)
			local listings = fetch(ids)
			table.remove(listings)
			return listings
		end
		local count = 0
		context.evaluate = function(listing)
			count = count + 1
			return count % 3 ~= 0 and evaluate(listing) or nil
		end
		local result = upgradeFinder.Find(context)
		assert.is_true(result.best.value >= 120)
	end)
end)

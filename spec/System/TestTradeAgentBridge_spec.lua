local dkjson = require "dkjson"

describe("TradeAgentBridge", function()
	local tradeQuery, bridge, popupCount, folder, listings, searches, fetches, pendingSearch, now
	local realNewFileSearch, realDeflate, realTime = NewFileSearch, Deflate, os.time

	local function writeRequest(name, content)
		local file = assert(io.open(folder .. "requests/" .. name .. ".json", "wb"))
		file:write(type(content) == "string" and content or dkjson.encode(content))
		file:close()
	end

	local function read(name)
		local file = io.open(folder .. name .. ".json", "rb")
		if not file then
			return nil
		end
		local content = dkjson.decode(file:read("*a"))
		file:close()
		return content
	end

	-- Requests are looked for once per second
	local function tick()
		now = now + 1
		main.onFrameFuncs["TradeAgentBridge"]()
	end

	local function newRequest(count)
		return { count = count, query = { status = { option = "any" }, stats = { { type = "weight", value = { min = 5 }, filters = { { id = "explicit.stat_1", value = { weight = 2 } } } } } } }
	end

	before_each(function()
		newBuild()
		popupCount = #main.popups
		folder = os.tmpname()
		os.remove(folder)
		folder = folder .. "/"
		os.execute("mkdir -p " .. folder .. "requests " .. folder .. "results")
		now = 1000
		os.time = function(...) return ... and realTime(...) or now end
		-- the headless version of this never finds anything
		_G.NewFileSearch = function(spec)
			local names = { }
			local pipe = io.popen("ls " .. spec .. " 2>/dev/null")
			for path in pipe:lines() do
				table.insert(names, path:match("[^/]+$"))
			end
			pipe:close()
			return names[1] and {
				GetFileName = function() return names[1] end,
				NextFile = function() table.remove(names, 1) return names[1] ~= nil end,
			} or nil
		end
		_G.Deflate = function(text) return text end

		tradeQuery = build.itemsTab.tradeQuery
		tradeQuery.PullCXData = function() end
		tradeQuery.UpdateRealms = function() end
		tradeQuery:PriceItem()
		tradeQuery.pbRealm, tradeQuery.pbLeague = "poe2", "Test League"
		tradeQuery.pbCurrencyConversion = { poe2 = { ["Test League"] = { exalted = 0.01 } } }
		bridge = tradeQuery.agentBridge
		bridge.folder = folder

		listings, searches, fetches, pendingSearch = { }, { }, { }, nil
		local requests = tradeQuery.tradeQueryRequests
		requests.PerformSearch = function(_, realm, league, body, callback)
			table.insert(searches, (dkjson.decode(body)))
			local ids = { }
			for _, listing in ipairs(listings) do
				table.insert(ids, listing.id)
			end
			pendingSearch = function()
				callback({ id = "abc", result = ids, total = #ids }, #ids == 0 and "No Matching Results Found" or nil)
			end
		end
		requests.FetchResultBlock = function(_, url, callback)
			table.insert(fetches, url)
			local result = { }
			-- the order of the response should not matter
			for index = #listings, 1, -1 do
				if (url:match("fetch/(.-)%?") .. ","):find(listings[index].id .. ",", 1, true) and not listings[index].sold then
					table.insert(result, listings[index])
				end
			end
			callback(result)
		end
	end)

	after_each(function()
		bridge:SetEnabled(false)
		os.execute("rm -rf " .. folder)
		os.time, _G.NewFileSearch, _G.Deflate = realTime, realNewFileSearch, realDeflate
		for _, name in ipairs({ "TradeQueryRunes", "TradeQueryRequests", "TradeQueryGenerator" }) do
			main.onFrameFuncs[name] = nil
		end
		while #main.popups > popupCount do
			main:ClosePopup()
		end
	end)

	local function addListings(count)
		for index = 1, count do
			table.insert(listings, { id = "id" .. index .. "x", amount = index, currency = "exalted", trader = "Seller" .. index, weight = "1,234.5", item_string = "Item " .. index })
		end
	end

	it("does nothing unless it is enabled", function()
		writeRequest("a", newRequest())
		assert.is_false(tradeQuery.controls.agentSearches.state)
		assert.is_nil(main.onFrameFuncs["TradeAgentBridge"])
		assert.are.equal(0, #searches)
	end)

	it("answers a request with priced listings and links", function()
		addListings(25)
		listings[2].sold = true
		writeRequest("belt", newRequest(12))
		bridge:SetEnabled(true)
		tick()
		-- only instant buyout is searched, whatever was requested
		assert.are.equal("securable", searches[1].query.status.option)
		assert.are.equal("desc", searches[1].sort["statgroup.0"])
		pendingSearch()

		local result = read("results/belt")
		assert.is_nil(result.error)
		assert.are.equal(25, result.total)
		assert.are.equal(2, #fetches)
		assert.are.equal(11, #result.listings)
		assert.are.equal("id1x", result.listings[1].id)
		assert.are.equal("id3x", result.listings[2].id)
		assert.are.equal("Item 3", result.listings[2].item)
		assert.are.equal("exalted", result.listings[2].currency)
		assert.is_true(math.abs(result.listings[2].divines - 0.03) < 1e-9)
		-- the request was taken
		assert.is_nil(read("requests/belt"))
		tick()
		assert.are.equal(1, #searches)

		local league, encoded = result.listings[2].url:match("^https://www%.pathofexile%.com/trade2/search/([^/]+)/(.+)$")
		assert.are.equal("Test%20League", league)
		local query = dkjson.decode((require("base64").decode((encoded:gsub("-", "+"):gsub("_", "/")))))
		assert.are.equal("Seller3", query.filters.trade_filters.filters.account.input)
		assert.are.equal(1233.5, query.stats[1].value.min)
		assert.are.equal(1235.5, query.stats[1].value.max)
		assert.are.equal("explicit.stat_1", query.stats[1].filters[1].id)
	end)

	it("works on one request at a time", function()
		addListings(1)
		writeRequest("b", newRequest())
		writeRequest("a", newRequest())
		bridge:SetEnabled(true)
		tick()
		tick()
		assert.are.equal(1, #searches)
		pendingSearch()
		assert.is_not_nil(read("results/a"))
		assert.is_nil(read("results/b"))
		tick()
		pendingSearch()
		assert.is_not_nil(read("results/b"))
	end)

	it("reports missing results and broken requests", function()
		writeRequest("a", newRequest())
		writeRequest("b", "{ not json")
		writeRequest("c", { count = 1 })
		bridge:SetEnabled(true)
		tick()
		pendingSearch()
		assert.are.equal(0, read("results/a").total)
		assert.is_nil(read("results/a").error)
		tick()
		tick()
		assert.is_not_nil(read("results/b").error)
		assert.is_not_nil(read("results/c").error)
		assert.are.equal(1, #searches)
	end)

	it("stops at the search limit until it is enabled again", function()
		bridge.maxSearches = 1
		for _, name in ipairs({ "a", "b", "c" }) do
			writeRequest(name, newRequest())
		end
		bridge:SetEnabled(true)
		tick()
		pendingSearch()
		tick()
		assert.are.equal("The search limit is reached", read("results/b").error)
		assert.are.equal(1, #searches)
		bridge:SetEnabled(false)
		bridge:SetEnabled(true)
		tick()
		assert.are.equal(2, #searches)
	end)

	it("stops when the trader is closed", function()
		addListings(1)
		writeRequest("a", newRequest())
		bridge:SetEnabled(true)
		tick()
		assert.is_true(read("status").enabled)
		assert.are.equal("Test League", read("status").league)
		assert.are.equal(0.01, read("status").rates.exalted)
		assert.is_nil(read("status").token)
		main:ClosePopup()
		tick()
		assert.is_false(bridge.enabled)
		assert.is_false(read("status").enabled)
		assert.is_not_nil(read("results/a").error)
		-- a late answer is ignored
		pendingSearch()
		assert.is_not_nil(read("results/a").error)
		assert.are.equal(0, #fetches)
	end)

	it("keeps the program running in the background only while it is enabled", function()
		local function countSuspended()
			local count = 0
			for co in pairs(coroutine._list()) do
				count = count + (coroutine.status(co) == "suspended" and 1 or 0)
			end
			return count
		end
		collectgarbage()
		local before = countSuspended()
		bridge:SetEnabled(true)
		assert.are.equal(before + 1, countSuspended())
		tick()
		collectgarbage()
		assert.are.equal(before + 1, countSuspended())
		bridge:SetEnabled(false)
		assert.are.equal(before, countSuspended())
	end)

	it("pauses between frames only while the cursor is elsewhere", function()
		local realGetCursorPos = GetCursorPos
		local x, y, pauses = 10, 10, 0
		_G.GetCursorPos = function() return x, y end
		bridge.sleep = function() pauses = pauses + 1 end
		bridge:SetEnabled(true)
		tick()
		local inside = pauses
		x = -5
		tick()
		x, y = 10, 100000
		tick()
		_G.GetCursorPos = realGetCursorPos
		assert.are.equal(0, inside)
		assert.are.equal(2, pauses)
	end)
end)

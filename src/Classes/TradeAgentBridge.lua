-- Path of Building
--
-- Class: Trade Agent Bridge
-- Runs trade searches requested by another program through files, so that it needs neither a login nor its own rate limiting.
--
-- Requests are read from "TradeAgent/requests/<name>.json" in the user folder, and answered in "TradeAgent/results/<name>.json".
-- A request has a "query" as used by the trade site, and optionally "sort" and "count". Only instant buyout listings are searched.
-- Both sides should write files under another name first and rename them afterwards, so that nobody reads half a file.
--
local dkjson = require "dkjson"

local ipairs = ipairs
local m_max = math.max
local m_min = math.min
local t_insert = table.insert

local BLOCK_SIZE = 10
local DEFAULT_COUNT = 20
local MAX_COUNT = 50
local MAX_SEARCHES = 40
local STATUS_INTERVAL = 10
-- pause per frame in milliseconds while the cursor is elsewhere
local BACKGROUND_PAUSE = 50

-- Returns a function which pauses the program, or nil if there is none
local function getSleepFunction()
	local success, sleep = pcall(function()
		local ffi = require("ffi")
		if ffi.os ~= "Windows" then
			return nil
		end
		ffi.cdef("void __stdcall Sleep(uint32_t milliseconds);")
		return ffi.C.Sleep
	end)
	return success and sleep or nil
end

---@class TradeAgentBridge
local TradeAgentBridgeClass = newClass("TradeAgentBridge")

---@param tradeQuery TradeQuery
function TradeAgentBridgeClass:TradeAgentBridge(tradeQuery)
	self.tradeQuery = tradeQuery
	self.enabled = false
	self.searches = 0
	self.maxSearches = MAX_SEARCHES
	-- the request in progress
	self.job = nil
	self.sleep = getSleepFunction()
	return self
end

function TradeAgentBridgeClass:GetFolder()
	return (self.folder or main.userPath .. "TradeAgent/")
end

---@param enabled boolean
function TradeAgentBridgeClass:SetEnabled(enabled)
	if enabled == self.enabled then
		return
	end
	self.enabled = enabled
	if enabled then
		self.searches = 0
		self.lastScan, self.lastStatus = nil, nil
		MakeDir(self:GetFolder())
		MakeDir(self:GetFolder() .. "requests")
		MakeDir(self:GetFolder() .. "results")
		-- frames are skipped in the background, unless there is a suspended coroutine
		self.keepAwake = coroutine.create(function()
			coroutine.yield()
		end)
		coroutine.resume(self.keepAwake)
		main.onFrameFuncs["TradeAgentBridge"] = function()
			self:OnFrame()
		end
	else
		main.onFrameFuncs["TradeAgentBridge"] = nil
		coroutine.resume(self.keepAwake)
		self.keepAwake = nil
		if self.job then
			self:Finish(self.job, { error = "Agent searches were disabled" })
		end
		self:WriteStatus()
	end
end

---@param name string Path in the folder of the bridge
---@param content table
function TradeAgentBridgeClass:WriteFile(name, content)
	local path = self:GetFolder() .. name
	local file, errMsg = io.open(path .. ".tmp", "wb")
	if not file then
		ConPrintf("Could not write %s: %s", path, errMsg)
		return
	end
	file:write(dkjson.encode(content, { indent = true }))
	file:close()
	-- renaming doesn't replace existing files on Windows
	os.remove(path)
	os.rename(path .. ".tmp", path)
end

function TradeAgentBridgeClass:WriteStatus()
	local tradeQuery = self.tradeQuery
	local rates = tradeQuery.pbCurrencyConversion[tradeQuery.pbRealm]
	self:WriteFile("status.json", {
		enabled = self.enabled,
		time = os.time(),
		loggedIn = main.api.authToken ~= nil,
		realm = tradeQuery.pbRealm,
		league = tradeQuery.pbLeague,
		searches = self.searches,
		maxSearches = self.maxSearches,
		-- value of each currency in Divine Orbs
		rates = rates and rates[tradeQuery.pbLeague],
	})
end

-- Returns the name of a waiting request without its extension
---@return string?
function TradeAgentBridgeClass:GetNextRequestName()
	local first
	local handle = NewFileSearch(self:GetFolder() .. "requests/*.json")
	while handle do
		local name = handle:GetFileName():match("^(.+)%.json$")
		if name and (not first or name < first) then
			first = name
		end
		if not handle:NextFile() then
			break
		end
	end
	return first
end

-- The suspended coroutine also lifts the frame limit in the background, which would waste resources next to the game
function TradeAgentBridgeClass:PauseInBackground()
	local x, y = GetCursorPos()
	local width, height = GetVirtualScreenSize()
	if self.sleep and (x < 0 or y < 0 or x >= width or y >= height) then
		self.sleep(BACKGROUND_PAUSE)
	end
end

function TradeAgentBridgeClass:OnFrame()
	if not self.tradeQuery:IsTraderOpen() then
		self:SetEnabled(false)
		return
	end
	self:PauseInBackground()
	local now = os.time()
	if not self.lastStatus or now - self.lastStatus >= STATUS_INTERVAL then
		self.lastStatus = now
		self:WriteStatus()
	end
	-- the league list is still being loaded right after opening the trader
	if self.job or now == self.lastScan or not self.tradeQuery.pbLeague then
		return
	end
	self.lastScan = now
	local name = self:GetNextRequestName()
	if name then
		self:Start(name)
	end
end

---@param name string
function TradeAgentBridgeClass:Start(name)
	local job = { name = name }
	self.job = job
	local path = self:GetFolder() .. "requests/" .. name .. ".json"
	local file = io.open(path, "rb")
	local request = file and dkjson.decode(file:read("*a"))
	if file then
		file:close()
	end
	-- each request is only handled once, even if it fails
	os.remove(path)
	if type(request) ~= "table" or type(request.query) ~= "table" then
		return self:Finish(job, { error = "The request is not valid JSON with a \"query\"" })
	elseif self.searches >= self.maxSearches then
		return self:Finish(job, { error = "The search limit is reached" })
	end

	local tradeQuery = self.tradeQuery
	local requests = tradeQuery.tradeQueryRequests
	-- other listings need the seller to be online, and often have prices which aren't honoured
	request.query.status = { option = "securable" }
	job.body = dkjson.encode({ query = request.query, sort = request.sort or { ["statgroup.0"] = "desc" } })
	job.count = m_max(1, m_min(tonumber(request.count) or DEFAULT_COUNT, MAX_COUNT))
	job.realm, job.league = tradeQuery.pbRealm, tradeQuery.pbLeague
	self.searches = self.searches + 1
	requests:PerformSearch(job.realm, job.league, job.body, function(response, errMsg)
		if self.job ~= job then
			return
		elseif errMsg == "No Matching Results Found" then
			return self:Finish(job, { total = 0, listings = { } })
		elseif errMsg then
			return self:Finish(job, { error = errMsg })
		end
		job.queryId = response.id
		job.total = response.total or #response.result
		job.ids = { unpack(response.result, 1, m_min(#response.result, job.count)) }
		job.listings = { }
		self:FetchBlock(job, 1)
	end)
end

-- Fetches the listings block by block, and finishes the job after the last one
---@param first integer
function TradeAgentBridgeClass:FetchBlock(job, first)
	local requests = self.tradeQuery.tradeQueryRequests
	local function finish(errMsg)
		self:Finish(job, {
			-- listings which were already fetched are still useful
			error = errMsg,
			total = job.total,
			url = requests:buildUrl(self.tradeQuery.hostName .. "trade2/search", job.realm, job.league, job.queryId),
			listings = job.listings,
		})
	end
	if first > #job.ids then
		return finish()
	end
	local ids = { unpack(job.ids, first, m_min(first + BLOCK_SIZE - 1, #job.ids)) }
	requests:FetchResultBlock(requests.hostName .. "api/trade2/fetch/" .. table.concat(ids, ",") .. "?query=" .. job.queryId, function(listings, errMsg)
		if self.job ~= job then
			return
		elseif errMsg then
			return finish(errMsg)
		end
		local byId = { }
		for _, listing in ipairs(listings) do
			byId[listing.id] = listing
		end
		for _, id in ipairs(ids) do
			local listing = byId[id]
			-- some may have been sold in the meantime
			if listing then
				t_insert(job.listings, {
					id = id,
					amount = listing.amount,
					currency = listing.currency,
					divines = self.tradeQuery:ConvertCurrencyToDivs(listing.currency, listing.amount),
					seller = listing.trader,
					weight = listing.weight,
					item = listing.item_string,
					url = self.tradeQuery:GetListingUrl(job.body, listing, job.league),
				})
			end
		end
		self:FetchBlock(job, first + BLOCK_SIZE)
	end)
end

---@param result table
function TradeAgentBridgeClass:Finish(job, result)
	self.job = nil
	result.searches, result.maxSearches = self.searches, self.maxSearches
	self:WriteFile("results/" .. job.name .. ".json", result)
end

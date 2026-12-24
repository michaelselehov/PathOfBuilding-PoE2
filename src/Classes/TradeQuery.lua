-- Path of Building
--
-- Module: Trade Query
-- Provides PoB Trader pane for interacting with PoE Trade
--


local dkjson = require "dkjson"
local itemSlotHelper = LoadModule("Modules/ItemSlotHelper")
local tradeHelpers = require("Classes.TradeHelpers")
local runeOptimiser = LoadModule("Modules/RuneOptimiser")
local attributeOptimiser = LoadModule("Modules/AttributeOptimiser")

local get_time = os.time
local t_insert = table.insert
local t_remove = table.remove
local t_sort = table.sort
local m_max = math.max
local m_min = math.min
local m_ceil = math.ceil
local s_format = string.format

local baseSlots = { "Weapon 1", "Weapon 2", "Weapon 1 Swap", "Weapon 2 Swap", "Weapon 1 Set 3", "Weapon 2 Set 3", "Helmet", "Body Armour", "Gloves", "Boots", "Amulet", "Ring 1", "Ring 2", "Ring 3", "Belt", "Charm 1", "Charm 2", "Charm 3", "Charm 4", "Charm 5", "Charm 6", "Flask 1", "Flask 2" }

---@class TradeQuery
local TradeQueryClass = newClass("TradeQuery")

function TradeQueryClass:FormatOAuthLoginStatus(secondsLeft)
	return "URL copied - Login (" .. secondsLeft .. ")"
end

---@param itemsTab ItemsTab
function TradeQueryClass:TradeQuery(itemsTab)
	self.itemsTab = itemsTab
	self.itemsTab.leagueDropList = { }
	self.totalPrice = { }
	self.controls = { }
	-- table of price results index by slot and number of fetched results
	self.resultTbl = { }
	self.sortedResultTbl = { }
	self.itemIndexTbl = { }
	-- results picked by the user, keyed by row
	self.chosenResults = { }
	-- rows whose results are already in a meaningful order
	self.keepResultOrder = { }
	self.upgradeFinder = new("TradeUpgradeFinder"):TradeUpgradeFinder(self)
	self.agentBridge = new("TradeAgentBridge"):TradeAgentBridge(self)
	-- slots whose equipped items keep their runes
	self.lockedRuneSlots = { }
	self.changeableRunesCache = setmetatable({ }, { __mode = "k" })
	-- tooltip acceleration tables
	self.onlyWeightedBaseOutput = { }
	self.lastComparedWeightList = { }

	-- rune optimisation settings, saved with the build
	self.optimiseRunes = false
	self.optimiseDefenceRunes = false
	self.prioritiseResistCap = false
	self.meetAttributes = false
	-- rows waiting for their runes to be optimised, the first one is being worked on
	self.runeJobs = { }

	-- default set of trade item sort selection
	self.slotTables = { }
	self.pbItemSortSelectionIndex = 1
	-- for each realm and league, a table of values of each currency in div
	--- @type table<string, table<string, table<string, number>>>
	self.pbCurrencyConversion = {}
	self.pbRealm = ""
	self.pbRealmIndex = 1
	self.pbLeagueIndex = 1
	-- table holding all realm/league pairs. (allLeagues[realm] = [league.id,...])
	self.allLeagues = {}
	-- realm id-text table to pair realm name with API parameter
	self.realmIds = {
		["PoE 2"]   = "poe2",
	}
	--- @type integer?
	self.backoffFinish = nil
	-- last query for each row
	self.lastQueries = {}

	self.tradeQueryRequests = new("TradeQueryRequests"):TradeQueryRequests()
	if not main.api then
		main.api = new("PoEAPI"):PoEAPI(main.lastToken, main.lastRefreshToken, main.tokenExpiry)
	end

	-- set
	self.hostName = "https://www.pathofexile.com/"
	return self
end



-- Method to pull down and interpret available leagues from PoE
function TradeQueryClass:PullLeagueList()
	launch:DownloadPage(
		self.hostName .. "api/leagues?type=main&compact=1",
		function(response, errMsg)
			if errMsg then
				self:SetNotice(self.controls.pbNotice, "Error: " .. tostring(errMsg))
				return "POE ERROR", "Error: "..errMsg
			else
				local json_data = dkjson.decode(response.body)
				if not json_data then
					self:SetNotice(self.controls.pbNotice, "Failed to Get PoE League List response")
					return
				end
				table.sort(json_data, function(a, b)
					if a.endAt == nil then return false end
					if b.endAt == nil then return true end
					return a.id < b.id
				end)
				self.itemsTab.leagueDropList = {}
				for _, league_data in pairs(json_data) do
					if not league_data.id:find("SSF") then
						t_insert(self.itemsTab.leagueDropList,league_data.id)
					end
				end
				self.controls.league:SetList(self.itemsTab.leagueDropList)
				self.controls.league.selIndex = 1
				self.pbLeague = self.itemsTab.leagueDropList[self.controls.league.selIndex]
			end
		end)
end

--- @param currencyId string
--- @param amount integer
--- @return number?
function TradeQueryClass:ConvertCurrencyToDivs(currencyId, amount)
	local map = self.pbCurrencyConversion[self.pbRealm] and self.pbCurrencyConversion[self.pbRealm][self.pbLeague]
	if map and map[currencyId] then
		return amount * map[currencyId]
	end
end

local generalCurrencies = {
	["Metadata/Items/Currency/CurrencyModValues"] = true,
	["Metadata/Items/Currency/CurrencyRerollRare"] = true
}

-- Method to pull down and interpret the Currency Exchange JSON endpoint data
function TradeQueryClass:PullCXData()
	local realm = self.pbRealm
	if realm == "" then
		return
	end
	local now = get_time()
	-- Limit Currency Conversion request to 1 per hour
	if self.pbCurrencyConversion[realm] and ((now - self.pbCurrencyConversion[realm].timestamp) < 61 * 60) then
		return
	end

	-- download json containing short names for each item id
	launch:DownloadPage("https://www.pathofexile.com/api/trade2/data/static", function(response, errMsg)
		if errMsg then
			self:SetNotice(self.controls.pbNotice, "Error: " .. tostring(errMsg))
			return
		end

		local static = dkjson.decode(response.body)
		if not static then
			self:SetNotice(self.controls.pbNotice, "Could not decode static trade data")
			return
		end
		local url = "https://web.poecdn.com/api/currency-exchange"
		if realm ~= "pc" then
			url = url .. "/" .. realm
		end
		local hourSeconds = 60 * 60
		url = url .. "/" .. ((math.floor(now / hourSeconds) - 1) * hourSeconds)
		launch:DownloadPage(url, function(response, errMsg)
			if errMsg then
				self:SetNotice(self.controls.pbNotice, "Error: " .. tostring(errMsg))
				return
			end
			local json = dkjson.decode(response.body)
			if not json then
				self:SetNotice(self.controls.pbNotice, "Malformed CX API response")
				return
			end
			if json.error then
				self:SetNotice(self.controls.pbNotice, "CX error: " .. json.error.message)
				return
			end
			local success, result = pcall(function()
				-- short currency names for each base item type id
				local currencyNames = {}
				local currencyIdMap = {}
				for id, name in pairs(require("Data.CurrencyNames")) do
					currencyIdMap[name] = id
				end
				for _, entry in ipairs(static.result[1].entries) do
					if entry.id ~= "sep" then
						local itemID = currencyIdMap[entry.text]
						-- Not every bulk trade item is exported as currency.
						if itemID then
							currencyNames[itemID] = entry.id
						end
					end
				end

				local out = {}
				for _, entry in ipairs(json.markets) do
					local league = entry.league
					if not out[league] then
						out[league] = {}
					end
					local leagueOut = out[league]

					-- Base type IDs are in the form Metadata/Items/.../CurrencyModValues.
					local fromID = entry.market_pair[1]
					local toID = entry.market_pair[2]

					-- Normalize entries to price each currency in chaos or divines.
					if generalCurrencies[fromID] and toID ~= "Metadata/Items/Currency/CurrencyModValues" then
						fromID, toID = toID, fromID
					end

					local fromShort = currencyNames[fromID]
					local toShort = currencyNames[toID]
					if not fromShort or not generalCurrencies[toID] or entry.lowest_ratio[fromID] == 0 then
						goto CXContinue
					end

					local newEntry = {
						currency = toShort,
						price = entry.lowest_ratio[toID] / entry.lowest_ratio[fromID],
						stock = entry.highest_stock[fromID]
					}
					-- Only keep the most popular option.
					if not leagueOut[fromShort] or leagueOut[fromShort].stock < newEntry.stock then
						leagueOut[fromShort] = newEntry
					end
					::CXContinue::
				end

				-- Convert any chaos prices to divine equivalent prices.
				for leagueName, leagueEntries in pairs(out) do
					for from, to in pairs(leagueEntries) do
						if to.currency ~= "divine" then
							local divEntry = leagueEntries[to.currency]
							if not divEntry then
								leagueEntries[from] = nil
							else
								leagueEntries[from] = divEntry.price * to.price
							end
						end
					end
					for from, to in pairs(leagueEntries) do
						if type(to) == "table" then
							leagueEntries[from] = to.price
						end
					end
					if not next(leagueEntries) then
						out[leagueName] = nil
					else
						leagueEntries.divine = 1
					end
				end

				return out
			end)
			if not success then
				self:SetNotice(self.controls.pbNotice, "Failed to process CX response")
				ConPrintf("CX error: %s", result)
				return
			end
			result.timestamp = now
			self.pbCurrencyConversion[realm] = result
		end)
	end)
end

local function initStatSortSelectionList(list)
	t_insert(list,  {
		label = "Full DPS",
		stat = "FullDPS",
		weightMult = 1.0,
	})
	t_insert(list,  {
		label = "Effective Hit Pool",
		stat = "TotalEHP",
		weightMult = 0.5,
	})
end

-- we do not want to overwrite previous list if the new list is the default, e.g. hitting reset multiple times in a row
local function isSameAsDefaultList(list)
	return list and #list == 2
		and list[1].stat == "FullDPS" and list[1].weightMult == 1.0
		and list[2].stat == "TotalEHP" and list[2].weightMult == 0.5
end

-- Opens the item pricing popup
-- Position of the checkboxes for changing runes, to the right of the other controls in a row
local runeColumnX = 891

function TradeQueryClass:PriceItem()
	self.tradeQueryGenerator = new("TradeQueryGenerator"):TradeQueryGenerator(self)
	main.onFrameFuncs["TradeQueryGenerator"] = function()
		self.tradeQueryGenerator:OnFrame()
	end
	main.onFrameFuncs["TradeQueryRunes"] = function()
		self:ProcessRuneJobs()
	end

	-- Set main Price Builder pane height and width
	local row_height = 20
	local row_vertical_padding = 4
	local top_pane_alignment_ref = nil
	local pane_margins_horizontal = 16
	local pane_margins_vertical = 16

	local newItemList = { }
	for index, itemSetId in ipairs(self.itemsTab.itemSetOrderList) do
		local itemSet = self.itemsTab.itemSets[itemSetId]
		t_insert(newItemList, itemSet.title or "Default")
	end
	self.controls.setSelect = new("DropDownControl"):DropDownControl({ "TOPLEFT", nil, "TOPLEFT" }, { pane_margins_horizontal, pane_margins_vertical, 188, row_height }, newItemList, function(index, value)
		self.itemsTab:SetActiveItemSet(self.itemsTab.itemSetOrderList[index])
		self.itemsTab:AddUndoState()
	end)
	self.controls.setSelect.enableDroppedWidth = true
	self.controls.setSelect.enabled = function()
		return #self.itemsTab.itemSetOrderList > 1
	end

	self.loginStatus = function()
		if main.api.authToken then
			self.clickTime = nil
			return "Authenticated"
		elseif self.clickTime then
			local left = m_max(0,(self.clickTime + 60) - os.time())
			if left == 0 then
				self.clickTime = nil
				return "Not authenticated"
			else
				return self:FormatOAuthLoginStatus(left)
			end
		else
			return colorCodes.WARNING.."Not authenticated"
		end
	end

	if main.api.authToken then
		main.api:ValidateAuth(function(valid, _updateSettings)
			if valid then
				return
			else
				main.api:ResetDetails()
			end
		end)
	end
	self.controls.poesessidButton = new("ButtonControl"):ButtonControl({ "TOPLEFT", self.controls.setSelect, "TOPLEFT" }, { 0, row_height + row_vertical_padding, 188, row_height }, self.loginStatus, function()
		-- LOGIN
		if not main.api.authToken then
			main.api:FetchAuthToken(function()
				if main.api.authToken then
					self.loginStatus = "Authenticated"

					main.lastToken = main.api.authToken
					main.lastRefreshToken = main.api.refreshToken
					main.tokenExpiry = main.api.tokenExpiry
					main:SaveSettings()
				else
					self.loginStatus = colorCodes.WARNING.."Not authenticated"
				end
			end)
			self.clickTime = os.time()
		-- LOGOUT
		else
			main.lastToken = nil
			main.api.authToken = nil
			main.lastRefreshToken = nil
			main.api.refreshToken = nil
			main.tokenExpiry = nil
			main.api.tokenExpiry = nil
			main:SaveSettings()
		end
	end)
	self.controls.poesessidButton.tooltipText = [[
The Trader feature supports two modes of operation depending on the authorization availability.
You can click this button to authorize PoB by logging in.

^2Session Mode^7
- Requires authorization on pathofexile.com.
- You can search, compare, and quickly import items without leaving Path of Building.
- You can select an item and search it directly.
- You can generate and perform searches for the private leagues you are participating.

^xFF9922No Session Mode^7
- Doesn't require authorization.
- You cannot search and compare items in Path of Building.
- You can generate weighted search URLs but have to visit the trade site and manually import items.
- You can only generate weighted searches for public leagues. (Generated searches can be modified
on trade site to work on other leagues and realms)]]

	-- Buyout selection
	self.tradeTypes = {
		"Instant buyout",
		"Instant buyout and in person",
		"In person (online in league)",
		"In person (online)",
		"Any (includes offline)"
	}

	self.controls.tradeTypeSelection = new("DropDownControl"):DropDownControl({ "TOPLEFT", self.controls.poesessidButton, "BOTTOMLEFT" },
		{ 0, row_vertical_padding, 188, row_height }, self.tradeTypes, function(index, value)
			self.tradeTypeIndex = index
		end)
	-- remember previous choice
	self.controls.tradeTypeSelection:SetSel(self.tradeTypeIndex or 1)

	-- Fetches Box
	self.maxFetchPerSearchDefault = 2
	self.controls.fetchCountEdit = new("EditControl"):EditControl({ "TOPRIGHT", nil, "TOPRIGHT" }, { -12, 19, 150, row_height }, "", "Fetch Pages", "%D", 3, function(buf)
		self.maxFetchPages = m_min(m_max(tonumber(buf) or self.maxFetchPerSearchDefault, 1), 10)
		self.tradeQueryRequests.maxFetchPerSearch = 10 * self.maxFetchPages
		self.controls.fetchCountEdit.focusValue = self.maxFetchPages
	end)
	self.controls.fetchCountEdit.focusValue = self.maxFetchPerSearchDefault
	self.tradeQueryRequests.maxFetchPerSearch = 10 * self.maxFetchPerSearchDefault
	self.controls.fetchCountEdit:SetText(tostring(self.maxFetchPages or self.maxFetchPerSearchDefault))
	function self.controls.fetchCountEdit:OnFocusLost()
		self:SetText(tostring(self.focusValue))
	end
	self.controls.fetchCountEdit.tooltipFunc = function(tooltip)
		tooltip:Clear()
		tooltip:AddLine(16, "Specify maximum number of item pages to retrieve per search from PoE Trade.")
		tooltip:AddLine(16, "Each page fetches up to 10 items.")
		tooltip:AddLine(16, "Acceptable Range is: 1 to 10")
	end

	-- Searches requested by another program, never enabled without asking
	self.agentBridge:SetEnabled(false)
	self.controls.agentSearches = new("CheckBoxControl"):CheckBoxControl({ "RIGHT", self.controls.fetchCountEdit, "LEFT" }, { -58, 0, 18 }, "Agent searches:", function(state)
		self.agentBridge:SetEnabled(state)
	end, [[Let another program on this computer, such as an AI agent, search the trade site through Path of Building.
It places requests in the "TradeAgent" folder next to your settings, and finds the results there.
It can only search for instant buyout listings. It never sees your login, and can't buy anything.

The searches count towards the rate limits of your account. There is a limit of ]] .. self.agentBridge.maxSearches .. [[ searches,
tick this again to allow more. Disabled when you close the trader.]], false)
	self.controls.agentSearchCount = new("LabelControl"):LabelControl({ "LEFT", self.controls.agentSearches, "RIGHT" }, { 6, 0, 0, 16 }, function()
		return s_format("^7%d/%d", self.agentBridge.searches, self.agentBridge.maxSearches)
	end)
	self.controls.agentSearchCount.shown = function() return self.agentBridge.enabled end

	-- Stat sort popup button
	-- if the list is nil or empty, set default sorting, otherwise keep whatever was loaded from xml
	if not self.statSortSelectionList or (#self.statSortSelectionList) == 0 then
		self.statSortSelectionList = { }
		initStatSortSelectionList(self.statSortSelectionList)
	end
	self.controls.StatWeightMultipliersButton = new("ButtonControl"):ButtonControl({ "TOPRIGHT", self.controls.fetchCountEdit, "BOTTOMRIGHT" }, { 0, row_vertical_padding, 150, row_height }, "^7Adjust search weights", function()
		self.itemsTab.modFlag = true
		self:SetStatWeights()
	end)
	self.controls.StatWeightMultipliersButton.tooltipFunc = function(tooltip)
		tooltip:Clear()
		tooltip:AddLine(16, "Sorts the weights by the stats selected multiplied by a value")
		tooltip:AddLine(16, "Currently sorting by:")
		for _, stat in ipairs(self.statSortSelectionList) do
			tooltip:AddLine(16, s_format("%s: %.2f", stat.label, stat.weightMult))
		end
	end
	self.sortModes = {
		StatValue = "(Highest) Stat Value",
		StatValuePrice = "Stat Value / Price",
		Price = "(Lowest) Price",
		Weight = "(Highest) Weighted Sum",
	}
	-- Item sort dropdown
	self.itemSortSelectionList = {
		self.sortModes.StatValue,
		self.sortModes.StatValuePrice,
		self.sortModes.Price,
		self.sortModes.Weight,
	}
	self.controls.itemSortSelection = new("DropDownControl"):DropDownControl({ "TOPRIGHT", self.controls.StatWeightMultipliersButton, "TOPLEFT" }, { -8, 0, 170, row_height }, self.itemSortSelectionList, function(index, value)
		self.pbItemSortSelectionIndex = index
		self.keepResultOrder = { }
		for row_idx, _ in pairs(self.resultTbl) do
			self:UpdateControlsWithItems(row_idx)
		end
	end)
	self.controls.itemSortSelection.tooltipText =
[[Weighted Sum searches will always sort using descending weighted sum
Additional post filtering options can be done these include:
Highest Stat Value - Sort from highest to lowest Stat Value change of equipping item
Highest Stat Value / Price - Sorts from highest to lowest by estimated Stat Value per currency
Lowest Price - Sorts from lowest to highest price of retrieved items
Highest Weight - Displays the order retrieved from trade]]
	-- avoid calling selFunc to avoid updating controls before they are initialised
	self.controls.itemSortSelection:SetSel(self.pbItemSortSelectionIndex, true)
	self.controls.itemSortSelectionLabel = new("LabelControl"):LabelControl({ "TOPRIGHT", self.controls.itemSortSelection, "TOPLEFT" }, { -4, 0, 56, 16 }, "^7Sort By:")

	-- Rune optimisation, right aligned while leaving room for the rune column
	local function refreshResults()
		self:RefreshRuneResults()
	end
	self.controls.prioritiseResistCap = new("CheckBoxControl"):CheckBoxControl({ "TOPRIGHT", self.controls.StatWeightMultipliersButton, "BOTTOMRIGHT" }, { -48, row_vertical_padding + 1, 18 }, "Prioritise res. cap:", function(state)
		self.prioritiseResistCap = state
		refreshResults()
	end, [[Choose runes which bring elemental resistances as close to their maximum as possible,
raising the lowest one first, and only then look at the search weights.
If disabled, resistances may drop below their maximum when the search weights make up for it.

This only affects how runes are chosen. Items are still sorted by the search weights.]], self.prioritiseResistCap)
	self.controls.meetAttributes = new("CheckBoxControl"):CheckBoxControl({ "TOPRIGHT", self.controls.prioritiseResistCap, "TOPLEFT" }, { -131, 0, 18 }, "Meet attributes:", function(state)
		self.meetAttributes = state
		refreshResults()
	end, [[Make sure that you have enough attributes for all of your items and gems, which is more important than anything else.
As few attribute passives as possible are switched first, only using attributes you have to spare. If that is not enough,
attribute runes and elemental resistance runes of the same tier may also replace each other.
The changes are listed in the tooltip of each result. Items which you still couldn't use are sorted last.

Only the active weapon set is considered.]], self.meetAttributes)
	self.controls.optimiseDefenceRunes = new("CheckBoxControl"):CheckBoxControl({ "TOPRIGHT", self.controls.meetAttributes, "TOPLEFT" }, { -116, 0, 18 }, "Use Iron Runes:", function(state)
		self.optimiseDefenceRunes = state
		refreshResults()
	end, [[Also allow replacing resistance runes in armour with Iron Runes of the same tier, and Iron Runes with resistance runes.
This takes noticeably longer.]], self.optimiseDefenceRunes)
	self.controls.optimiseRunes = new("CheckBoxControl"):CheckBoxControl({ "TOPRIGHT", self.controls.optimiseDefenceRunes, "TOPLEFT" }, { -118, 0, 18 }, "Optimise runes:", function(state)
		self.optimiseRunes = state
		refreshResults()
	end, [[Evaluate each result with the best elemental resistance runes in it and in your other equipped items.
Runes are only replaced by runes of the same tier. Their cost is not considered, and empty sockets are left empty.
The changes are listed in the tooltip of each result.

Your current runes are assumed to be optimal already, use "Optimise current runes" first if they aren't.]], self.optimiseRunes)
	self.controls.prioritiseResistCap.enabled = function() return self.optimiseRunes end
	self.controls.meetAttributes.enabled = function() return self.optimiseRunes end
	self.controls.optimiseDefenceRunes.enabled = function() return self.optimiseRunes end
	self.controls.runeColumnLabel = new("LabelControl"):LabelControl({ "TOP", self.controls.tradeTypeSelection, "TOPLEFT" }, { runeColumnX + 9, 6, 0, 14 }, "^7Runes")
	self.controls.runeColumnLabel.shown = function() return self.optimiseRunes end
	self.controls.runeProgress = new("LabelControl"):LabelControl({ "LEFT", self.controls.tradeTypeSelection, "RIGHT" }, { 8, 0, 0, 16 }, function()
		return self:GetRuneProgressText()
	end)

	-- Realm selection
	self.controls.realmLabel = new("LabelControl"):LabelControl({ "LEFT", self.controls.setSelect, "RIGHT" }, { 18, 0, 20, row_height - 4 }, "^7Realm:")
	self.controls.realm = new("DropDownControl"):DropDownControl({ "LEFT", self.controls.realmLabel, "RIGHT" }, { 6, 0, 150, row_height }, self.realmDropList, function(index, value)
		self.pbRealmIndex = index
		if self.pbRealm ~= self.realmIds[value] then
			self.pbRealm = self.realmIds[value]
			self:PullCXData()
		end
		local function setLeagueDropList()
			self.itemsTab.leagueDropList = copyTable(self.allLeagues[self.pbRealm])
			self.controls.league:SetList(self.itemsTab.leagueDropList)
			-- invalidate selIndex to trigger select function call in the SetSel
			self.controls.league.selIndex = nil
			self.controls.league:SetSel(self.pbLeagueIndex)
		end
		if self.allLeagues[self.pbRealm] then
			setLeagueDropList()
		else
			self.tradeQueryRequests:FetchLeagues(self.pbRealm, function(leagues, errMsg)
				if errMsg then
					self:SetNotice(self.controls.pbNotice, "Error while fetching league list: "..errMsg)
					return
				end
				local sorted_leagues = { }
				for _, league in ipairs(leagues) do
					if league ~= "Standard" and league ~= "Hardcore" then
						t_insert(sorted_leagues, league)
					end
				end
				t_insert(sorted_leagues, "Standard")
				t_insert(sorted_leagues, "Hardcore")
				self.allLeagues[self.pbRealm] = sorted_leagues
				setLeagueDropList()
			end)
		end
	end)
	self.controls.realm:SetSel(self.pbRealmIndex)
	self.controls.realm.enabled = function()
		return #self.controls.realm.list > 1
	end

	-- League selection
	self.controls.leagueLabel = new("LabelControl"):LabelControl({ "TOPRIGHT", self.controls.realmLabel, "TOPRIGHT" }, { 0, row_height + row_vertical_padding, 20, row_height - 4 }, "^7League:")
	self.controls.league = new("DropDownControl"):DropDownControl({ "LEFT", self.controls.leagueLabel, "RIGHT" }, { 6, 0, 150, row_height }, self.itemsTab.leagueDropList, function(index, value)
		self.pbLeagueIndex = index
		self.pbLeague = value
	end)
	self.controls.league:SetSel(self.pbLeagueIndex)
	self.controls.league.enabled = function()
		return #self.controls.league.list > 1
	end

	if self.pbRealm == "" then
		self:UpdateRealms()
	end

	local activeJewelSockets = {
		["Weapon 1"] = { }, ["Weapon 2"] = { }, ["Weapon 1 Swap"] = { }, ["Weapon 2 Swap"] = { }, ["Weapon 1 Set 3"] = { }, ["Weapon 2 Set 3"] = { }, ["Helmet"] = { },
		["Body Armour"] = { }, ["Gloves"] = { }, ["Boots"] = { },
		["Belt"] = { }, ["Ring 1"] = { }, ["Ring 2"] = { }, ["Ring 3"] = { },
	}
	-- loop all slots, set any active jewel sockets
	for index, slot in pairs(self.itemsTab.slots) do
		if index:find("Jewel Socket") and slot.shown() then
			t_insert(activeJewelSockets[slot.parentSlot.slotName], slot)
		end
	end
	for _, jewel in pairs(activeJewelSockets) do -- sort Jewel #1 > Jewel #2
		t_sort(jewel, function(a, b)
			return a.label < b.label
		end)
	end

	-- Individual slot rows
	local slotTables = {}
	for _, slotName in ipairs(baseSlots) do
		if self.itemsTab.slots[slotName].shown() then
			t_insert(slotTables, { slotName = slotName })
		end
		-- add jewel sockets to slotTables if exist for this slot
		if activeJewelSockets[slotName] then
			for _, jewelSocket in pairs(activeJewelSockets[slotName]) do
				t_insert(slotTables, { slotName = jewelSocket.label, fullName = jewelSocket.slotName }) -- actual slotName doesn't fit/excessive in slotName on popup but is needed for exact matching later
			end
		end
	end
	local activeSocketList = { }
	for nodeId, slot in pairs(self.itemsTab.sockets) do
		if not slot.inactive then
			t_insert(activeSocketList, nodeId)
		end
	end
	table.sort(activeSocketList)
	local activeUniqueJewelSocket
	for _, nodeId in ipairs(activeSocketList) do
		if not activeUniqueJewelSocket and not self.itemsTab.build.spec.nodes[nodeId].containJewelSocket then
			activeUniqueJewelSocket = nodeId
		end
		t_insert(slotTables, { slotName = self.itemsTab.sockets[nodeId].label, nodeId = nodeId })
	end

	self.controls.authenticateButton = new("ButtonControl"):ButtonControl({ "TOPLEFT", self.controls.characterImportAnchor, "TOPLEFT" }, { 0, 0, 200, 16 }, "^7Authorize with Path of Exile", function()
		main.api:FetchAuthToken(function()
			if main.api.authToken then
				self.charImportStatus = "Authenticated"

				main.lastToken = main.api.authToken
				main.lastRefreshToken = main.api.refreshToken
				main.tokenExpiry = main.api.tokenExpiry
				main:SaveSettings()

				TradeQueryClass:SetNotice(self.controls.pbNotice, "")
			else
				self.charImportStatus = colorCodes.WARNING.."Not authenticated"
			end
		end)
		local clickTime = os.time()
		self.charImportStatus = function() return "Logging in... (" .. m_max(0, (clickTime + 30) - os.time()) .. ")" end
	end)
	self.controls.authenticateButton.shown = function()
		return self.charImportMode == "AUTHENTICATION"
	end

	self.controls.sectionAnchor = new("LabelControl"):LabelControl({ "LEFT", self.controls.tradeTypeSelection, "LEFT" }, { 0, row_vertical_padding, 0, 0 }, "")
	top_pane_alignment_ref = {"TOPLEFT", self.controls.sectionAnchor, "TOPLEFT"}
	local scrollBarShown = #slotTables > 21 -- clipping starts beyond this
	if scrollBarShown then
		-- the pane gets wider, while the rune column stays next to the rows
		self.controls.prioritiseResistCap.x = self.controls.prioritiseResistCap.x - 25
	end
	-- dynamically hide rows that are above or below the scrollBar
	local hideRowFunc = function(self, index)
		if scrollBarShown then
			local rowWithPadding = row_height + row_vertical_padding
			-- this many items fit in the scrollBar "box" so as the offset moves, we need to dynamically show what is within the boundaries
			local maxItemsInView = math.floor(self.controls.scrollBar.height / rowWithPadding) - 2
			if (index <= maxItemsInView and (self.controls.scrollBar.offset < (rowWithPadding * (index - 1) + row_vertical_padding))) or
				-- the second and in this applies if we have more than 44 slots because we need to hide the next "page" of rows as they go above the line, e.g. #23 could be above or below the "box"
				(index >= maxItemsInView + 1 and (self.controls.scrollBar.offset > rowWithPadding * (index - maxItemsInView) and self.controls.scrollBar.offset < rowWithPadding * (index - 1))) then
				return true
			end
		else
			return true
		end
		return false
	end
	for index, slotTbl in pairs(slotTables) do
		self.slotTables[index] = slotTbl
		self:PriceItemRowDisplay(index, top_pane_alignment_ref, row_vertical_padding, row_height)
		self.controls["name"..index].shown = function()
			return hideRowFunc(self, index)
		end
	end

	self.controls.otherTradesLabel = new("LabelControl"):LabelControl(top_pane_alignment_ref, { 0, (#slotTables + 1) * (row_height + row_vertical_padding), 100, 16 }, "^8Other trades:")
	self.controls.otherTradesLabel.shown = function()
		return hideRowFunc(self, #slotTables+1)
	end
	local row_count = #slotTables + 1
	self.slotTables[row_count] = { slotName = "Megalomaniac", unique = true, alreadyCorrupted = true, selectedJewelNodeId = activeUniqueJewelSocket }
	self:PriceItemRowDisplay(row_count, top_pane_alignment_ref, row_vertical_padding, row_height)
	self.controls["name"..row_count].y = self.controls["name"..row_count].y + (row_height + row_vertical_padding) -- Megalomaniac needs to drop an extra row for "Other Trades"
	self.controls["name"..row_count].shown = function()
		return hideRowFunc(self, row_count)
	end

	row_count = row_count + 1
	self.slotTables[row_count] = { slotName = "Heart of the Well", unique = true, selectedJewelNodeId = activeUniqueJewelSocket }
	self:PriceItemRowDisplay(row_count, top_pane_alignment_ref, row_vertical_padding, row_height)
	self.controls["name"..row_count].y = self.controls["name"..row_count].y + (row_height + row_vertical_padding)
	self.controls["name"..row_count].shown = function()
		return hideRowFunc(self, row_count)
	end

	row_count = row_count + 1
	self.slotTables[row_count] = { slotName = "Against the Darkness", unique = true, selectedJewelNodeId = activeUniqueJewelSocket }
	self:PriceItemRowDisplay(row_count, top_pane_alignment_ref, row_vertical_padding, row_height)
	self.controls["name"..row_count].y = self.controls["name"..row_count].y + (row_height + row_vertical_padding)
	self.controls["name"..row_count].shown = function()
		return hideRowFunc(self, row_count)
	end

	row_count = row_count + 1
	self.slotTables[row_count] = { slotName = "Pale Sovereign's Demand", unique = true, alreadyCorrupted = true, selectedJewelNodeId = activeUniqueJewelSocket }
	self:PriceItemRowDisplay(row_count, top_pane_alignment_ref, row_vertical_padding, row_height)
	self.controls["name"..row_count].y = self.controls["name"..row_count].y + (row_height + row_vertical_padding)
	self.controls["name"..row_count].shown = function()
		return hideRowFunc(self, row_count)
	end

	-- fix case where the row count is reduced from the last time the popup was
	-- opened, which would leave extra row controls in the menu
	for k, v in pairs(self.controls) do
		local number = k:match("(%d+)")
		if number and tonumber(number) > row_count then
			self.controls[k] = nil
		end
	end

	row_count = row_count + 2

	local effective_row_count = row_count - ((scrollBarShown and #slotTables >= 19) and #slotTables-19 or 0) + 2 + 2 -- Two top menu rows, two bottom rows, slots after #19 overlap the other controls at the bottom of the pane
	self.effective_rows_height = row_height * (effective_row_count - #slotTables + (18 - (#slotTables > 37 and 3 or 0))) -- scrollBar height, "18 - slotTables > 37" logic is fine tuning whitespace after last row
	self.pane_height = (row_height + row_vertical_padding) * effective_row_count + 3 * pane_margins_vertical + row_height / 2
	local pane_width = 943 + (scrollBarShown and 25 or 0)

	self.controls.scrollBar = new("ScrollBarControl"):ScrollBarControl({ "TOPRIGHT", self.controls["StatWeightMultipliersButton"], "TOPRIGHT" }, { 0, 25, 18, 0 }, 50, "VERTICAL", false)
	self.controls.scrollBar.shown = function() return scrollBarShown end

	self.controls.fullPrice = new("LabelControl"):LabelControl({ "BOTTOM", nil, "BOTTOM" }, { 0, -row_height - pane_margins_vertical - row_vertical_padding, pane_width - 2 * pane_margins_horizontal, row_height }, "")
	self.controls.close = new("ButtonControl"):ButtonControl({ "BOTTOM", nil, "BOTTOM" }, { 0, -pane_margins_vertical, 90, row_height }, "Done", function()
		main:ClosePopup()
	end)

	self.controls.optimiseCurrentRunes = new("ButtonControl"):ButtonControl({ "BOTTOMLEFT", nil, "BOTTOMLEFT" }, { pane_margins_horizontal, -pane_margins_vertical, 170, row_height }, function()
		return self.currentRunesJob and "Calculating..." or "Optimise current runes"
	end, function()
		self.currentRunesJob = { }
	end)
	self.controls.optimiseCurrentRunes.enabled = function()
		return not self.currentRunesJob
	end
	self.controls.optimiseCurrentRunes.tooltipText = [[Find the best resistance runes for the items you have equipped, using the search weights
and the "Use Iron Runes", "Meet attributes", "Prioritise res. cap" and per item settings as they are ticked,
even while "Optimise runes" is disabled.
The changes are shown before anything is applied.]]

	self.controls.recalculateRunes = new("ButtonControl"):ButtonControl({ "LEFT", self.controls.optimiseCurrentRunes, "RIGHT" }, { 8, 0, 140, row_height }, "Recalculate runes", function()
		self:RecalculateRunes()
	end)
	self.controls.recalculateRunes.shown = function() return self.optimiseRunes end
	self.controls.recalculateRunes.enabled = function() return self:HasOutdatedRunes() end
	self.controls.recalculateRunes.tooltipText = [[Find the best runes for all results again.
Available once your build has changed. Until then the results keep the runes which were chosen for them before.]]

	self.controls.pbNotice = new("LabelControl"):LabelControl({ "BOTTOMRIGHT", nil, "BOTTOMRIGHT" }, { -row_height - pane_margins_vertical - row_vertical_padding, -pane_margins_vertical, 300, row_height }, "")

	-- used in PopupDialog:Draw()
	local function scrollBarFunc()
		self.controls.scrollBar.height = self.pane_height-100
		self.controls.scrollBar:SetContentDimension(self.pane_height-100, self.effective_rows_height)
		self.controls.sectionAnchor.y = -self.controls.scrollBar.offset
	end

	local function onRateLimit(backoff)
		self.backoffFinish = get_time() + backoff
		self.countDown = coroutine.create(function()
			while self.backoffFinish  do
				local now = get_time()
				if self.backoffFinish < (now + 0.5) then
					self.backoffFinish = nil
					self:SetNotice(self.controls.pbNotice, "")
					return
				end
				local msg = s_format("Rate limited. Retrying after %s seconds...",  self.backoffFinish - now)
				self:SetNotice(self.controls.pbNotice, colorCodes.WARNING..msg)
				coroutine.yield()
			end
		end)
	end
	main.onFrameFuncs["TradeQueryRequests"] = function()
		self.tradeQueryRequests:ProcessQueue(onRateLimit)
		if self.countDown then
			coroutine.resume(self.countDown)
			if coroutine.status(self.countDown) == "dead" then
				self.countDown = nil
			end
		end
	end
	self:PullCXData()
	-- the build may have changed since the trader was closed
	self:UpdateAllResults()
	main:OpenPopup(pane_width, self.pane_height, "Trader", self.controls, nil, nil, "close", (scrollBarShown and scrollBarFunc or nil))
end

-- Popup to set stat weight multipliers for sorting
function TradeQueryClass:SetStatWeights(previousSelectionList)
	previousSelectionList = previousSelectionList or {}
	local controls = { }
	local statList = { }
	local sliderController = { index = 1 }
	local popupHeight = 500

	local listYOffset = 45
	-- account for top gap, bottom button size and gap, and a gap before buttons
	local listHeight = popupHeight - 45 - 30 - 10

	controls.ListControl = new("TradeStatWeightMultiplierListControl"):TradeStatWeightMultiplierListControl({ "TOPLEFT", nil, "TOPRIGHT" },
		{ -410, 45, 400, listHeight }, statList, sliderController)

	for _, stat in ipairs(data.powerStatList) do
		if not stat.ignoreForItems and stat.label ~= "Name" then
			t_insert(statList, {
				label = "0      :  "..stat.label,
				stat = {
					label = stat.label,
					stat = stat.stat,
					transform = stat.transform,
					weightMult = 0,
				}
			})
		end
	end

	controls.SliderLabel = new("LabelControl"):LabelControl({ "TOPLEFT", nil, "TOPRIGHT" }, { -410, 20, 0, 16 }, "^7" .. statList[1].stat.label .. ":")
	controls.Slider = new("SliderControl"):SliderControl({ "TOPLEFT", controls.SliderLabel, "TOPRIGHT" }, { 20, 0, 150, 16 }, function(value)
		if value == 0 then
			controls.SliderValue.label = "^7Disabled"
			statList[sliderController.index].stat.weightMult = 0
			statList[sliderController.index].label = s_format("%d      :  ", 0)..statList[sliderController.index].stat.label
		else
			controls.SliderValue.label = s_format("^7%.2f", 0.01 + value * 0.99)
			statList[sliderController.index].stat.weightMult = 0.01 + value * 0.99
			statList[sliderController.index].label = s_format("%.2f :  ", 0.01 + value * 0.99)..statList[sliderController.index].stat.label
		end
	end)
	controls.SliderValue = new("LabelControl"):LabelControl({ "TOPLEFT", controls.Slider, "TOPRIGHT" }, { 20, 0, 0, 16 }, "^7Disabled")
	controls.Slider.tooltip.realDraw = controls.Slider.tooltip.Draw
	controls.Slider.tooltip.Draw = function(self, x, y, width, height, viewPort)
		local sliderOffsetX = round(184 * (1 - controls.Slider.val))
		local tooltipWidth, tooltipHeight = self:GetSize()
		if main.screenW >= 1338 - sliderOffsetX then
			return controls[stat.label.."Slider"].tooltip.realDraw(self, x - 8 - sliderOffsetX, y - 4 - tooltipHeight, width, height, viewPort)
		end
		return controls.Slider.tooltip.realDraw(self, x, y, width, height, viewPort)
	end
	sliderController.SliderLabel = controls.SliderLabel
	sliderController.Slider = controls.Slider
	sliderController.SliderValue = controls.SliderValue

	for _, statBase in ipairs(self.statSortSelectionList) do
		for _, stat in ipairs(statList) do
			if stat.stat.stat == statBase.stat then
				stat.stat.weightMult = statBase.weightMult
				stat.label = s_format("%.2f :  ", statBase.weightMult)..statBase.label
				if statList[sliderController.index].stat.stat == statBase.stat then
					controls.Slider:SetVal(statBase.weightMult == 1 and 1 or statBase.weightMult - 0.01)
				end
			end
		end
	end

	controls.finalise = new("ButtonControl"):ButtonControl({ "BOTTOM", nil, "BOTTOM" }, { -90, -10, 80, 20 }, "Save", function()
		main:ClosePopup()

		-- used in ItemsTab to save to xml under TradeSearchWeights node
		local statSortSelectionList = {}
		for stat, statTable in pairs(statList) do
			if statTable.stat.weightMult > 0 then
				t_insert(statSortSelectionList, statTable.stat)
			end
		end
		if (#statSortSelectionList) > 0 then
			--THIS SHOULD REALLY GIVE A WARNING NOT JUST USE PREVIOUS
			self.statSortSelectionList = statSortSelectionList
		end
		for row_idx in pairs(self.resultTbl) do
			self:UpdateControlsWithItems(row_idx)
		end
    end)
	controls.cancel = new("ButtonControl"):ButtonControl({ "BOTTOM", nil, "BOTTOM" }, { 0, -10, 80, 20 }, "Cancel", function()
		if previousSelectionList and #previousSelectionList > 0 then
			self.statSortSelectionList = copyTable(previousSelectionList, true)
		end
		main:ClosePopup()
	end)
	controls.reset = new("ButtonControl"):ButtonControl({ "BOTTOM", nil, "BOTTOM" }, { 90, -10, 80, 20 }, "Reset", function()
		local previousSelection = { }
		if isSameAsDefaultList(self.statSortSelectionList) then
			previousSelection = copyTable(previousSelectionList, true)
		else
			previousSelection = copyTable(self.statSortSelectionList, true) -- this is so we can revert if user hits Cancel after Reset
		end
		self.statSortSelectionList = { }
		initStatSortSelectionList(self.statSortSelectionList)
		main:ClosePopup()
		self:SetStatWeights(previousSelection)
	end)
	main:OpenPopup(420, popupHeight, "Stat Weight Multipliers", controls)
end

-- Method to set the notice message in upper right of PoB Trader pane
function TradeQueryClass:SetNotice(notice_control, msg)
	if msg:find("No Matching Results") then
		msg = colorCodes.WARNING .. msg
	elseif msg:find("Error") then
		msg = colorCodes.NEGATIVE .. msg
	end
	notice_control.label = msg
end

-- Method to reduce the full output to only the values that were 'weighted'
function TradeQueryClass:ReduceOutput(output)
	local smallOutput = {}
	for _, statTable in ipairs(self.statSortSelectionList) do
		smallOutput[statTable.stat] = data.powerStatList.GetFromOutput(output, statTable)
		if statTable.stat == "FullDPS" and not output.FullDPS then
			smallOutput.TotalDPS = data.powerStatList.GetFromOutput(output, { stat = "TotalDPS" })
			smallOutput.TotalDotDPS = data.powerStatList.GetFromOutput(output, { stat = "TotalDotDPS" })
			smallOutput.CombinedDPS = data.powerStatList.GetFromOutput(output, { stat = "CombinedDPS" })
		end
	end
	return smallOutput
end

local function getTradeStatValue(output, statTable, useFullDpsFallback)
	if useFullDpsFallback then
		return data.powerStatList.GetFromOutput(output, { stat = "TotalDPS" }, true) +
			data.powerStatList.GetFromOutput(output, { stat = "TotalDotDPS" }, true) +
			data.powerStatList.GetFromOutput(output, { stat = "CombinedDPS" }, true)
	end
	return data.powerStatList.GetFromOutput(output, statTable, true)
end

local function getTradeStatRatio(baseOutput, newOutput, statTable)
	local useFullDpsFallback = statTable.stat == "FullDPS" and not (baseOutput.FullDPS and newOutput.FullDPS)
	local baseStat = getTradeStatValue(baseOutput, statTable, useFullDpsFallback)
	local newStat = getTradeStatValue(newOutput, statTable, useFullDpsFallback)
	if baseStat == math.huge then
		return newStat == math.huge and 1 or 0
	elseif newStat == math.huge then
		return data.misc.maxStatIncrease
	elseif baseStat == 0 then
		if newStat == 0 then
			return 1
		end
		return newStat > 0 and data.misc.maxStatIncrease or 0
	end
	return m_min(newStat / ((baseStat ~= 0) and baseStat or 1), data.misc.maxStatIncrease)
end

---@param stats? table[] Defaults to the search weights
function TradeQueryClass:ComputeStatDetails(baseOutput, newOutput, stats)
	local details = {}
	for _, statTable in ipairs(stats or self.statSortSelectionList) do
		local statRatio = getTradeStatRatio(baseOutput, newOutput, statTable)
		local percentChange = (statRatio - 1) * 100
		if statTable.transform then
			percentChange = (statTable.transform(statRatio) - statTable.transform(1)) * 100
		end
		t_insert(details, {
			label = statTable.label,
			stat = statTable.stat,
			percentChange = percentChange,
			weightMult = statTable.weightMult or 0,
		})
	end
	return details
end

function TradeQueryClass:GetResultScorePercent(evaluation)
	if not evaluation or not evaluation.statDetails then
		return nil
	end
	local totalWeight = 0
	local scorePercent = 0
	for _, detail in ipairs(evaluation.statDetails) do
		local weightMult = detail.weightMult or 0
		totalWeight = totalWeight + weightMult
		scorePercent = scorePercent + (detail.percentChange or 0) * weightMult
	end
	return totalWeight > 0 and scorePercent / totalWeight or nil
end

-- Evaluates the results again after a setting for runes has changed
function TradeQueryClass:RefreshRuneResults()
	self.itemsTab.modFlag = true
	self:UpdateAllResults()
end

-- Evaluates and sorts all results again, as far as that is necessary
function TradeQueryClass:UpdateAllResults()
	for row_idx in pairs(self.slotTables) do
		if self.resultTbl[row_idx] and self.controls["resultDropdown" .. row_idx] then
			self:UpdateControlsWithItems(row_idx, true)
		end
	end
end

-- Returns e.g. "Boots,Helmet"
---@return string
function TradeQueryClass:GetLockedRuneSlotsString()
	local slotNames = { }
	for slotName in pairs(self.lockedRuneSlots) do
		t_insert(slotNames, slotName)
	end
	t_sort(slotNames)
	return table.concat(slotNames, ",")
end

-- Whether the item equipped in a slot has any runes which could be exchanged
---@param slotName string
---@return boolean
function TradeQueryClass:HasChangeableRunes(slotName)
	local item = self:GetItemsWithRunes()[slotName]
	if not item or not item.runes[1] then
		return false
	end
	-- this is checked on every frame
	local runes = table.concat(item.runes, ",")
	local cached = self.changeableRunesCache[item]
	if not cached or cached.runes ~= runes or cached.meetAttributes ~= self.meetAttributes then
		local kinds = { runeOptimiser.kinds.elementalResistance, runeOptimiser.kinds.localDefences }
		if self.meetAttributes then
			t_insert(kinds, runeOptimiser.kinds.attributes)
		end
		cached = { runes = runes, meetAttributes = self.meetAttributes, changeable = #runeOptimiser.GetSockets(self.itemsTab, { [slotName] = item }, kinds) > 0 }
		self.changeableRunesCache[item] = cached
	end
	return cached.changeable
end

-- Flasks and charms don't provide anything that runes could make up for, and Megalomaniac is evaluated by its passives
---@param slotName string
---@return boolean
function TradeQueryClass:ShouldOptimiseRunes(slotName)
	return self.optimiseRunes and slotName ~= "Megalomaniac" and not slotName:match("^Flask") and not slotName:match("^Charm")
end

local function getRowItemSlotName(slotTbl)
	local jewelNodeId = slotTbl.nodeId or slotTbl.selectedJewelNodeId
	return jewelNodeId and "Jewel " .. tostring(jewelNodeId) or slotTbl.fullName or slotTbl.slotName
end

-- Identifies the current state of the build by its contents. The calculations are replaced whenever the build is
-- recalculated, e.g. by importing the same character again, which doesn't mean that anything has changed.
---@return string
function TradeQueryClass:GetBuildKey()
	local calcFunc, baseOutput = self.itemsTab.build.calcsTab:GetMiscCalculator()
	if self.buildKey and self.buildKeyCalcFunc == calcFunc then
		return self.buildKey
	end
	local parts = { "Weapon set " .. self:GetCalculatedWeaponSet() }
	for stat, value in pairs(baseOutput) do
		if type(value) == "number" then
			-- the order of additions isn't always the same
			t_insert(parts, s_format("%s=%.6g", stat, value))
		elseif type(value) ~= "table" then
			t_insert(parts, s_format("%s=%s", stat, tostring(value)))
		end
	end
	for slotName, item in pairs(self:GetItemsWithRunes()) do
		t_insert(parts, slotName .. "=" .. item:BuildRaw():gsub("Unique ID: [^\n]*\n", ""))
	end
	for nodeId, node in pairs(self.itemsTab.build.spec.allocNodes) do
		t_insert(parts, s_format("Node %s=%s", nodeId, node.dn))
	end
	t_sort(parts)
	self.buildKey = table.concat(parts, "\n")
	self.buildKeyCalcFunc = calcFunc
	return self.buildKey
end

-- Identifies the settings which the choice of runes depends on
---@return string
function TradeQueryClass:GetRuneSettingsKey()
	local parts = { tostring(self.optimiseDefenceRunes), tostring(self.prioritiseResistCap), tostring(self.meetAttributes), self:GetLockedRuneSlotsString() }
	for _, stat in ipairs(self.statSortSelectionList) do
		t_insert(parts, s_format("%s=%s", tostring(stat.stat), tostring(stat.weightMult)))
	end
	return table.concat(parts, "|")
end

-- Everything that the choice of runes depends on, apart from the result itself
function TradeQueryClass:GetRuneState()
	return {
		calcFunc = (self.itemsTab.build.calcsTab:GetMiscCalculator()),
		buildKey = self:GetBuildKey(),
		settingsKey = self:GetRuneSettingsKey(),
		statWeights = self.statSortSelectionList,
		optimiseDefenceRunes = self.optimiseDefenceRunes,
		prioritiseResistCap = self.prioritiseResistCap,
		meetAttributes = self.meetAttributes,
	}
end

function TradeQueryClass:IsRuneStateCurrent(state)
	return state.settingsKey == self:GetRuneSettingsKey() and state.buildKey == self:GetBuildKey()
end

-- Whether the calculations used by a state have been replaced, even if they would return the same
function TradeQueryClass:IsRuneStateRecalculated(state)
	return state.calcFunc ~= self.itemsTab.build.calcsTab:GetMiscCalculator()
end

-- Returns the optimised runes of a result, unless they are missing or the settings have changed.
-- If the build has changed, the same changes are made to what is equipped now, see RecalculateRunes.
---@return RuneSwap?
function TradeQueryClass:GetRuneSwap(result)
	local runeSwap = result.runeSwap
	if not self.optimiseRunes or not runeSwap or runeSwap.state.settingsKey ~= self:GetRuneSettingsKey() then
		return nil
	end
	if runeSwap.state.buildKey ~= self:GetBuildKey() then
		if not result.outdatedRuneSwap or result.outdatedRuneSwap.source ~= runeSwap or result.outdatedRuneSwap.state.buildKey ~= self:GetBuildKey() then
			result.outdatedRuneSwap = self:CreateOutdatedRuneSwap(runeSwap)
		end
		runeSwap = result.outdatedRuneSwap
	end
	local plan = runeSwap.attributePlan
	for node in pairs(plan and plan.removeNodes or { }) do
		if self.itemsTab.build.spec.allocNodes[node.id] ~= node then
			-- the tree has been loaded again
			runeSwap.attributePlan = attributeOptimiser.UpdatePlan(self.itemsTab.build, self:GetCalculatedWeaponSet(), plan)
			break
		end
	end
	return runeSwap
end

-- Makes the changes of a rune swap to the items and passives of the current build, as far as they are still possible
---@param runeSwap RuneSwap
---@return RuneSwap
function TradeQueryClass:CreateOutdatedRuneSwap(runeSwap)
	local items = self:GetItemsWithRunes()
	local runes = { }
	local changes = { }
	for _, change in ipairs(runeSwap.changes) do
		local item = items[change.slotName]
		local oldItem = runeSwap.equippedItems[change.slotName]
		if change.slotName == runeSwap.slotName then
			t_insert(changes, change)
		elseif item and oldItem and item.type == oldItem.type and item.runes[change.index] == change.from then
			runes[change.slotName] = runes[change.slotName] or copyTable(item.runes)
			runes[change.slotName][change.index] = change.to
			t_insert(changes, change)
		end
	end
	local equippedItems = { }
	for slotName, itemRunes in pairs(runes) do
		equippedItems[slotName] = runeOptimiser.CopyItemWithRunes(items[slotName], itemRunes)
	end
	local plan = runeSwap.attributePlan
	return {
		state = self:GetRuneState(),
		source = runeSwap,
		slotName = runeSwap.slotName,
		item = runeSwap.item,
		equippedItems = equippedItems,
		changes = changes,
		weight = runeSwap.weight,
		attributePlan = plan and attributeOptimiser.UpdatePlan(self.itemsTab.build, self:GetCalculatedWeaponSet(), plan),
	}
end

-- Whether the runes of any result were chosen for an earlier state of the build
---@return boolean
function TradeQueryClass:HasOutdatedRunes()
	if not self.optimiseRunes then
		return false
	end
	local buildKey = self:GetBuildKey()
	for row_idx in pairs(self.slotTables) do
		for _, result in ipairs(self.resultTbl[row_idx] or { }) do
			if result.runeSwap and result.runeSwap.state.buildKey ~= buildKey then
				return true
			end
		end
	end
	return false
end

-- Chooses the runes again for all results which are based on an earlier state of the build
function TradeQueryClass:RecalculateRunes()
	local buildKey = self:GetBuildKey()
	for row_idx in pairs(self.slotTables) do
		for _, result in ipairs(self.resultTbl[row_idx] or { }) do
			if result.runeSwap and result.runeSwap.state.buildKey ~= buildKey then
				result.runeSwap = nil
				result.outdatedRuneSwap = nil
			end
		end
	end
	self:UpdateAllResults()
end

-- Returns the weapon set which the calculations are based on
---@return integer
function TradeQueryClass:GetCalculatedWeaponSet()
	local mainEnv = self.itemsTab.build.calcsTab.mainEnv
	return mainEnv and mainEnv.weaponSet or self.itemsTab.activeItemSet.weaponSet
end

-- Returns the equipped items which are part of the calculations, keyed by slot name
---@return table<string, Item>
function TradeQueryClass:GetItemsWithRunes()
	local weaponSet = self:GetCalculatedWeaponSet()
	local items = { }
	for _, slot in pairs(self.itemsTab.orderedSlots) do
		local item = self.itemsTab.items[slot.selItemId]
		if item and not slot.nodeId and (not slot.weaponSet or slot.weaponSet == weaponSet) then
			items[slot.slotName] = item
		end
	end
	return items
end

---@param items table<string, Item> Items keyed by slot name
---@param state table See GetRuneState
---@param getOutput fun(changedItems: table<string, Item>, plan: AttributePlan?): Output The plan has the passives to switch, if any
---@param onEvaluate? fun() Called after each calculation
---@param newItemSlotName? string The slot of an item which isn't equipped yet, so its runes can always be chosen
---@param getScore? fun(output: Output): number, number? Replaces the search weights, see RuneOptimiser
---@return RuneOptimiserResult result The detail is the AttributePlan if attributes have to be met
function TradeQueryClass:OptimiseRunes(items, state, getOutput, onEvaluate, newItemSlotName, getScore)
	local _, baseOutput = self.itemsTab.build.calcsTab:GetMiscCalculator()
	local kinds = { runeOptimiser.kinds.elementalResistance }
	if state.optimiseDefenceRunes then
		t_insert(kinds, runeOptimiser.kinds.localDefences)
	end
	local changeableItems = { }
	for slotName, item in pairs(items) do
		if slotName == newItemSlotName or not self.lockedRuneSlots[slotName] then
			changeableItems[slotName] = item
		end
	end
	getScore = getScore or function(output)
		local weight = self.tradeQueryGenerator.WeightedRatioOutputs(baseOutput, output, state.statWeights)
		return weight, state.prioritiseResistCap and runeOptimiser.GetResistShortage(output) or 0
	end
	local sockets = runeOptimiser.GetSockets(self.itemsTab, changeableItems, kinds)
	if not state.meetAttributes then
		return runeOptimiser.Optimise(items, sockets, function(changedItems)
			return getScore(getOutput(changedItems))
		end, { onEvaluate = onEvaluate })
	end

	local planner = attributeOptimiser.CreatePlanner(self.itemsTab.build, self:GetCalculatedWeaponSet())
	local function optimise(usedSockets, keepResistances)
		return runeOptimiser.Optimise(items, usedSockets, function(changedItems)
			local plan, output = planner.Plan(function(plan)
				return getOutput(changedItems, plan)
			end)
			local score, penalty = getScore(output)
			return score, { plan.shortage, penalty or 0, keepResistances and runeOptimiser.GetResistShortage(output) or 0 }, plan
		end, { onEvaluate = onEvaluate, getExtraChanges = function(plan) return plan.count end })
	end
	local optimised = optimise(sockets)
	-- Attribute runes are only involved when switching passives isn't enough, or when they could make up for something else
	t_insert(kinds, runeOptimiser.kinds.attributes)
	local allSockets = runeOptimiser.GetSockets(self.itemsTab, changeableItems, kinds)
	if allSockets[1] and (optimised.penalty[1] > 0 or optimised.penalty[2] > 0 and #allSockets > #sockets) then
		-- only give up resistances as far as necessary, even if the search weights don't need them
		local withAttributes = optimise(allSockets, true)
		-- a requirement which is only almost met isn't worth giving up anything
		local meetsMore = withAttributes.penalty[1] == 0 and optimised.penalty[1] > 0
		local isBetter = withAttributes.penalty[1] == optimised.penalty[1] and runeOptimiser.ComparePenalties(withAttributes.penalty[2], optimised.penalty[2]) < 0
		if meetsMore or isBetter then
			optimised = withAttributes
		end
	end
	return optimised
end

---@class RuneSwap
---@field state table The state this is based on, see GetRuneState
---@field slotName string
---@field item Item The new item with its best runes
---@field equippedItems table<string, Item> Equipped items whose runes changed, keyed by slot name
---@field changes RuneChange[]
---@field weight number
---@field attributePlan? AttributePlan The attribute passives to switch, if attributes have to be met
---@field source? RuneSwap What this is based on, if the runes were chosen for an earlier state of the build

-- Returns what has to be passed to the calculations to include all changes
---@param runeSwap RuneSwap
---@return CalcOverride
function TradeQueryClass:GetRuneSwapOverride(runeSwap)
	local plan = runeSwap.attributePlan
	return {
		repSlotName = runeSwap.slotName,
		repItem = runeSwap.item,
		repItems = runeSwap.equippedItems,
		addNodes = plan and plan.addNodes,
		removeNodes = plan and plan.removeNodes,
	}
end

-- Returns one line for each change of runes or passives
---@param runeSwap { changes: RuneChange[], attributePlan: AttributePlan? }
---@return string[]
function TradeQueryClass:GetRuneSwapTexts(runeSwap)
	local texts = attributeOptimiser.GetSwitchTexts(runeSwap.attributePlan)
	for _, change in ipairs(runeSwap.changes) do
		t_insert(texts, s_format("%s #%d: %s -> %s", change.slotName, change.index, change.from, change.to))
	end
	return texts
end

-- Finds the best runes for a new item and the equipped items
---@param slotName string
---@param newItem Item
---@param state table See GetRuneState
---@param onEvaluate? fun() Called after each calculation
---@param getScore? fun(output: Output): number, number? See OptimiseRunes
---@return RuneSwap
function TradeQueryClass:OptimiseItemRunes(slotName, newItem, state, onEvaluate, getScore)
	local items = self:GetItemsWithRunes()
	items[slotName] = newItem

	-- separates the result from the equipped items
	local function splitItems(changedItems)
		local equippedItems = copyTable(changedItems, true)
		equippedItems[slotName] = nil
		return changedItems[slotName] or newItem, equippedItems
	end
	local optimised = self:OptimiseRunes(items, state, function(changedItems, plan)
		local item, equippedItems = splitItems(changedItems)
		return state.calcFunc(self:GetRuneSwapOverride({ slotName = slotName, item = item, equippedItems = equippedItems, attributePlan = plan }))
	end, onEvaluate, slotName, getScore)

	local item, equippedItems = splitItems(optimised.items)
	return { state = state, slotName = slotName, item = item, equippedItems = equippedItems, changes = optimised.changes, weight = optimised.score, attributePlan = optimised.detail }
end

-- Whether the results of a row are still shown without their rune changes
function TradeQueryClass:IsRuneJobPending(row_idx)
	for _, job in ipairs(self.runeJobs) do
		if job.row_idx == row_idx then
			return true
		end
	end
	return false
end

-- Starts optimising runes for all results of a row which need it
function TradeQueryClass:QueueRuneJob(row_idx)
	if not self.slotTables[row_idx] or not self:ShouldOptimiseRunes(self.slotTables[row_idx].slotName) then
		return
	end
	if self:IsRuneJobPending(row_idx) then
		return
	end
	for _, result in ipairs(self.resultTbl[row_idx] or { }) do
		if not self:GetRuneSwap(result) then
			t_insert(self.runeJobs, { row_idx = row_idx })
			return
		end
	end
end

function TradeQueryClass:IsTraderOpen()
	for _, popup in ipairs(main.popups) do
		if popup.controls == self.controls then
			return true
		end
	end
	return false
end

-- Replaces equipped items with copies which have other runes
---@param items table<string, Item> See RuneOptimiserResult
---@param plan? AttributePlan Attribute passives to switch
function TradeQueryClass:ApplyRuneChanges(items, plan)
	for _, item in pairs(items) do
		-- the original is left untouched, as undo states refer to its contents
		self.itemsTab:AddItem(item, true)
	end
	if next(items) then
		self.itemsTab:PopulateSlots()
		self.itemsTab:AddUndoState()
	end
	if plan then
		attributeOptimiser.Apply(self.itemsTab.build, plan)
	end
	self.itemsTab.build.buildFlag = true
	-- the results are compared with the new runes as soon as the build has been recalculated
	self.outdatedCalcFunc = self.itemsTab.build.calcsTab:GetMiscCalculator()
end

-- Shows how the runes of the equipped items can be improved
---@param state table See GetRuneState
---@param optimised RuneOptimiserResult
function TradeQueryClass:OpenCurrentRunesPopup(state, optimised)
	local lockedSlots = { }
	for slotName in pairsSortByKey(self.lockedRuneSlots) do
		if self:HasChangeableRunes(slotName) then
			t_insert(lockedSlots, slotName)
		end
	end
	local lockedText = lockedSlots[1] and "^7Left unchanged as configured: " .. table.concat(lockedSlots, ", ")
	local _, baseOutput = self.itemsTab.build.calcsTab:GetMiscCalculator()
	local plan = optimised.detail
	local changeTexts = self:GetRuneSwapTexts({ changes = optimised.changes, attributePlan = plan })
	if not changeTexts[1] then
		local message = "Your current runes are already the best ones for these search weights."
		local missing = state.meetAttributes and attributeOptimiser.GetMissing(baseOutput) or { }
		if missing[1] then
			message = message .. "\n" .. colorCodes.NEGATIVE .. "Missing attributes: " .. table.concat(missing, ", ")
		end
		main:OpenMessagePopup("Optimise current runes", lockedText and message .. "\n" .. lockedText or message)
		return
	end
	local output = state.calcFunc({ repItems = optimised.items, addNodes = plan and plan.addNodes, removeNodes = plan and plan.removeNodes })
	local lines = { "^7Changes:" }
	for _, text in ipairs(changeTexts) do
		t_insert(lines, "^7" .. text)
	end
	t_insert(lines, lockedText)
	t_insert(lines, "")
	local function addChange(label, percentChange)
		t_insert(lines, s_format("^7%s: %s%+.1f%%", label, percentChange >= 0 and colorCodes.POSITIVE or colorCodes.NEGATIVE, percentChange))
	end
	local statDetails = self:ComputeStatDetails(baseOutput, output)
	for _, detail in ipairs(statDetails) do
		addChange(detail.label, detail.percentChange)
	end
	local scorePercent = self:GetResultScorePercent({ statDetails = statDetails })
	if scorePercent then
		addChange("Overall", scorePercent)
	end
	t_insert(lines, "")
	for _, element in ipairs({ "Fire", "Cold", "Lightning" }) do
		local resist, newResist = baseOutput[element .. "Resist"], output[element .. "Resist"]
		local missing = output["Missing" .. element .. "Resist"] or 0
		t_insert(lines, s_format("^7%s Resistance: %d%% -> %s%d%%^7 (maximum %d%%)", element, resist, missing > 0 and colorCodes.WARNING or "^7", newResist, newResist + missing))
	end
	if state.meetAttributes then
		for _, attribute in ipairs({ "Str", "Dex", "Int" }) do
			local required = output["Req" .. attribute] or 0
			t_insert(lines, s_format("^7%s: %d -> %s%d^7 (%d required)", attribute, baseOutput[attribute], output[attribute] < required and colorCodes.NEGATIVE or "^7", output[attribute], required))
		end
	end
	main:OpenConfirmPopup("Optimise current runes", table.concat(lines, "\n"), "Apply", function()
		self:ApplyRuneChanges(optimised.items, plan)
	end)
end

-- Works on the runes of the equipped items for a short time, see ProcessRuneJobs
function TradeQueryClass:ProcessCurrentRunesJob()
	local job = self.currentRunesJob
	if not self:IsTraderOpen() then
		self.currentRunesJob = nil
		return
	end
	if not job.co or self:IsRuneStateRecalculated(job.state) or not self:IsRuneStateCurrent(job.state) then
		job.state = self:GetRuneState()
		job.co = coroutine.create(function()
			return self:OptimiseRunes(self:GetItemsWithRunes(), job.state, function(changedItems, plan)
				return job.state.calcFunc({ repItems = changedItems, addNodes = plan and plan.addNodes, removeNodes = plan and plan.removeNodes })
			end, function()
				if GetTime() - job.resumeTime > 50 then
					coroutine.yield()
				end
			end)
		end)
	end
	job.resumeTime = GetTime()
	local success, result = coroutine.resume(job.co)
	if not success then
		self.currentRunesJob = nil
		if launch.devMode then
			error(result)
		end
		self:SetNotice(self.controls.pbNotice, colorCodes.NEGATIVE .. "Failed to optimise runes")
	elseif coroutine.status(job.co) == "dead" then
		self.currentRunesJob = nil
		self:OpenCurrentRunesPopup(job.state, result)
	end
end

-- Works on the first queued row for a short time, so that the interface stays responsive
function TradeQueryClass:ProcessRuneJobs()
	if self.outdatedCalcFunc and self.outdatedCalcFunc ~= self.itemsTab.build.calcsTab:GetMiscCalculator() then
		self.outdatedCalcFunc = nil
		if self:IsTraderOpen() then
			self:RecalculateRunes()
		end
	end
	if self.currentRunesJob then
		self:ProcessCurrentRunesJob()
		return
	end
	local job = self.runeJobs[1]
	if not job then
		return
	end
	local results = self.resultTbl[job.row_idx]
	if not results or not self.optimiseRunes or not self:IsTraderOpen() then
		-- the row is queued again when the trader is opened the next time
		t_remove(self.runeJobs, 1)
		return
	end
	if not job.co or job.results ~= results or self:IsRuneStateRecalculated(job.state) or not self:IsRuneStateCurrent(job.state) then
		job.results = results
		job.state = self:GetRuneState()
		job.done = 0
		local function yieldIfNeeded()
			if GetTime() - job.resumeTime > 50 then
				coroutine.yield()
			end
		end
		job.co = coroutine.create(function()
			for _, result in ipairs(results) do
				if not self:GetRuneSwap(result) then
					local item = new("Item"):Item(result.item_string)
					result.runeSwap = self:OptimiseItemRunes(getRowItemSlotName(self.slotTables[job.row_idx]), item, job.state, yieldIfNeeded)
				end
				job.done = job.done + 1
				yieldIfNeeded()
			end
		end)
	end
	job.resumeTime = GetTime()
	local success, errMsg = coroutine.resume(job.co)
	if not success then
		t_remove(self.runeJobs, 1)
		if launch.devMode then
			error(errMsg)
		end
		self:SetNotice(self.controls.pbNotice, colorCodes.NEGATIVE .. "Failed to optimise runes")
	elseif coroutine.status(job.co) == "dead" then
		t_remove(self.runeJobs, 1)
		self:UpdateControlsWithItems(job.row_idx, true)
	end
end

function TradeQueryClass:GetRuneProgressText()
	local job = self.runeJobs[1]
	if not job or not job.results then
		return ""
	end
	return s_format("^7Runes: %d/%d", job.done, #job.results)
end

-- Returns e.g. "Cold 74/75" for each elemental resistance which drops below its maximum
local function getLostResistCaps(baseOutput, output)
	local lostCaps = { }
	for _, element in ipairs({ "Fire", "Cold", "Lightning" }) do
		local missing = output["Missing" .. element .. "Resist"] or 0
		if missing > 0 and (baseOutput["Missing" .. element .. "Resist"] or 0) <= 0 then
			local resist = output[element .. "Resist"]
			t_insert(lostCaps, s_format("%s %d/%d", element, resist, resist + missing))
		end
	end
	return lostCaps
end

-- Method to evaluate a result by getting it's output and weight
function TradeQueryClass:GetResultEvaluation(row_idx, result_index, calcFunc, baseOutput)
	local result = self.resultTbl[row_idx][result_index]
	local runeSwap = self:GetRuneSwap(result)
	if not calcFunc then -- Always evaluate when calcFunc is given
		calcFunc, baseOutput = self.itemsTab.build.calcsTab:GetMiscCalculator()
		local onlyWeightedBaseOutput = self:ReduceOutput(baseOutput)
		if not self.onlyWeightedBaseOutput[row_idx] then
			self.onlyWeightedBaseOutput[row_idx] = { }
		end
		if not self.lastComparedWeightList[row_idx] then
			self.lastComparedWeightList[row_idx] = { }
		end
		-- If the interesting stats are the same (the build hasn't changed) and result has already been evaluated, then just return that
		if result.evaluation and result.evaluation.runeSwap == runeSwap and tableDeepEquals(onlyWeightedBaseOutput, self.onlyWeightedBaseOutput[row_idx][result_index]) and tableDeepEquals(self.statSortSelectionList, self.lastComparedWeightList[row_idx][result_index]) then
			return result.evaluation
		end
		self.onlyWeightedBaseOutput[row_idx][result_index] = onlyWeightedBaseOutput
		self.lastComparedWeightList[row_idx][result_index] = self.statSortSelectionList
	end

	local slotTbl = self.slotTables[row_idx]
	if slotTbl.slotName == "Megalomaniac" then
		local addedNodes = {}
		for nodeName in (result.item_string.."\r\n"):gmatch("Allocates (.-)\r?\n") do
			local node = self.itemsTab.build.spec.tree.notableMap[nodeName:lower()]
			if node and node.recipes ~= nil then
				addedNodes[node] = true
			end
		end

		local fullNewOutput = calcFunc({ addNodes = addedNodes })
		local output = self:ReduceOutput(fullNewOutput)
		local weight = self.tradeQueryGenerator.WeightedRatioOutputs(baseOutput, output, self.statSortSelectionList)
		local statDetails = self:ComputeStatDetails(baseOutput, fullNewOutput)
		result.evaluation = {{ output = output, weight = weight, statDetails = statDetails }}
	else
		local slotName = getRowItemSlotName(slotTbl)
		local item = runeSwap and runeSwap.item or new("Item"):Item(result.item_string)

		local fullNewOutput = calcFunc(runeSwap and self:GetRuneSwapOverride(runeSwap) or { repSlotName = slotName, repItem = item })
		local output = self:ReduceOutput(fullNewOutput)
		local weight = self.tradeQueryGenerator.WeightedRatioOutputs(baseOutput, output, self.statSortSelectionList)
		local statDetails = self:ComputeStatDetails(baseOutput, fullNewOutput)
		local lostResistCaps = runeSwap and getLostResistCaps(baseOutput, fullNewOutput)
		local missingAttributes = runeSwap and runeSwap.state.meetAttributes and attributeOptimiser.GetMissing(fullNewOutput) or nil
		result.evaluation = {{ output = output, weight = weight, statDetails = statDetails, lostResistCaps = lostResistCaps, missingAttributes = missingAttributes }, runeSwap = runeSwap }
	end
	return result.evaluation
end

-- Method to update controls after a search is completed
function TradeQueryClass:UpdateDropdownList(row_idx)
	local dropdownLabels = {}
	local dropdown = self.controls["resultDropdown".. row_idx]

	if not dropdown or not self.resultTbl[row_idx] or not self.sortedResultTbl[row_idx] then return end

	self:QueueRuneJob(row_idx)
	local runeJobPending = self:IsRuneJobPending(row_idx)
	for result_index = 1, #self.sortedResultTbl[row_idx] do
		local pb_index = self.sortedResultTbl[row_idx][result_index].index
		local result = self.resultTbl[row_idx][pb_index]
		if result then
			local price = s_format(" %s(%s %s)", colorCodes["CURRENCY"], tostring(result.amount), result.currency)
			local item = new("Item"):Item(result.item_string)
			local eval = result.evaluation
			if self.itemsTab.build then
				eval = self:GetResultEvaluation(row_idx, pb_index)
			end
			local scorePercent = eval and self:GetResultScorePercent(eval[1])
			local scoreDetail = scorePercent and s_format("%s%+.1f%%", scorePercent >= 0 and colorCodes.POSITIVE or colorCodes.NEGATIVE, scorePercent)
			local goalDetail = self.upgradeFinder:GetResultDetail(result)
			scoreDetail = goalDetail or scoreDetail
			local lostResistCaps = eval and eval[1] and eval[1].lostResistCaps
			if scoreDetail and lostResistCaps and lostResistCaps[1] then
				scoreDetail = s_format("%s(%s) %s", colorCodes.WARNING, table.concat(lostResistCaps, ", "), scoreDetail)
			end
			local missingAttributes = eval and eval[1] and eval[1].missingAttributes
			if scoreDetail and missingAttributes and missingAttributes[1] then
				scoreDetail = s_format("%s(%s) %s", colorCodes.NEGATIVE, table.concat(missingAttributes, ", "), scoreDetail)
			end
			if scoreDetail and runeJobPending then
				scoreDetail = colorCodes.WARNING .. "(calculating runes) " .. scoreDetail
			end
			t_insert(dropdownLabels, {
				label = colorCodes[item.rarity] .. item.name .. price,
				detail = scoreDetail,
				strikethrough = not goalDetail and scorePercent and scorePercent < 0,
			})
		end
	end
	dropdown.selIndex = 1
	dropdown:SetList(dropdownLabels)
end
function TradeQueryClass:ResetResultRow(rowIdx)
	self.itemIndexTbl[rowIdx] = nil
	self.sortedResultTbl[rowIdx] = nil
	self.resultTbl[rowIdx] = nil
	self.keepResultOrder[rowIdx] = nil
	self.totalPrice[rowIdx] = nil
	self:UpdateDropdownList(rowIdx)
	self.controls.fullPrice.label = "^7Total Price: " .. self:GetTotalPriceString()
end
---@param row_idx integer
---@param keepSelection? boolean Keeps the result picked by the user selected, instead of selecting the first one
function TradeQueryClass:UpdateControlsWithItems(row_idx, keepSelection)
	local sortMode = self.keepResultOrder[row_idx] and self.sortModes.Weight or self.itemSortSelectionList[self.pbItemSortSelectionIndex]
	local sortedItems, errMsg = self:SortFetchResults(row_idx, sortMode)
	if errMsg == "MissingConversionRates" then
		self:SetNotice(self.controls.pbNotice, "^4Currency rates unavailable. Falling back to Stat Value sort.")
		sortedItems, errMsg = self:SortFetchResults(row_idx, self.sortModes.StatValue)
	elseif errMsg then
		self:SetNotice(self.controls.pbNotice, "Error: " .. errMsg)
		return
	else
		self:SetNotice(self.controls.pbNotice, "")
	end

	self.sortedResultTbl[row_idx] = sortedItems
	if not sortedItems[1] then
		self:ResetResultRow(row_idx)
		self:SetNotice(self.controls.pbNotice, "^4No compatible items found for this slot.")
		return
	end
	local selectedIndex = 1
	if keepSelection then
		for index, entry in ipairs(sortedItems) do
			if self.resultTbl[row_idx][entry.index] == self.chosenResults[row_idx] then
				selectedIndex = index
				break
			end
		end
	else
		self.chosenResults[row_idx] = nil
	end
	local pb_index = sortedItems[selectedIndex].index
	self.itemIndexTbl[row_idx] = pb_index
	self.controls["priceButton".. row_idx].tooltipText = "Sorted by " .. (self.keepResultOrder[row_idx] and self.sortModes.Price or self.itemSortSelectionList[self.pbItemSortSelectionIndex])
	self.totalPrice[row_idx] = {
		currency = self.resultTbl[row_idx][pb_index].currency,
		amount = self.resultTbl[row_idx][pb_index].amount,
	}
	self.controls.fullPrice.label = "^7Total Price: " .. self:GetTotalPriceString()
	self:UpdateDropdownList(row_idx)
	local dropdown = self.controls["resultDropdown" .. row_idx]
	if dropdown then
		dropdown.selIndex = selectedIndex
	end
end

-- Method to set the current result return in the pane based of an index
function TradeQueryClass:SetFetchResultReturn(row_idx, index)
	if self.resultTbl[row_idx] and self.resultTbl[row_idx][index] then
		self.totalPrice[row_idx] = {
			currency = self.resultTbl[row_idx][index].currency,
			amount = self.resultTbl[row_idx][index].amount,
		}
		self.controls.fullPrice.label = "^7Total Price: " .. self:GetTotalPriceString()
	end
end

-- Method to sort the fetched results
function TradeQueryClass:SortFetchResults(row_idx, mode)
	local calcFunc, baseOutput
	local function getResultWeight(result_index)
		if not calcFunc then
			calcFunc, baseOutput = self.itemsTab.build.calcsTab:GetMiscCalculator()
		end
		local sum = 0
		for _, eval in ipairs(self:GetResultEvaluation(row_idx, result_index)) do
			sum = sum + eval.weight
		end
		return sum
	end
	-- Puts items last which can't be used because of missing attributes
	local function sortResults(results, isBetter)
		local unusable = { }
		for _, entry in ipairs(results) do
			local missing = self.optimiseRunes and self.meetAttributes and self:GetResultEvaluation(row_idx, entry.index)[1].missingAttributes
			unusable[entry] = missing and missing[1] ~= nil or false
		end
		table.sort(results, function(a, b)
			if unusable[a] ~= unusable[b] then
				return unusable[b]
			end
			return isBetter(a.outputAttr, b.outputAttr)
		end)
	end
	local function isHigher(a, b) return a > b end
	local function isLower(a, b) return a < b end
	--- @return table<integer, number>?
	local function getPriceTable()
		--- @type table<integer, number>
		local divPrices = {}
		for idx, item in ipairs(self.resultTbl[row_idx]) do
			if item.currency and item.amount then
				local divs = self:ConvertCurrencyToDivs(item.currency, item.amount)
				if not divs then
					return nil
				end
				divPrices[idx] = divs
			else return nil end
		end
		return divPrices
	end
	local newTbl = {}
	if mode == self.sortModes.Weight then
		for index, _ in pairs(self.resultTbl[row_idx]) do
			t_insert(newTbl, { outputAttr = index, index = index })
		end
		return newTbl
	elseif mode == self.sortModes.StatValue  then
		for result_index = 1, #self.resultTbl[row_idx] do
			t_insert(newTbl, { outputAttr = getResultWeight(result_index), index = result_index })
		end
		sortResults(newTbl, isHigher)
	elseif mode == self.sortModes.StatValuePrice then
		local priceTable = getPriceTable()
		if priceTable == nil then
			return nil, "MissingConversionRates"
		end
		for result_index = 1, #self.resultTbl[row_idx] do
			-- generally, because we are filtering our results to only the top
			-- contenders, we will end up with a small spread of result weights.
			-- this is however not true for prices as *decent* items might start
			-- at a couple of div while perfect items are worth hundreds of
			-- divs. I think the best option here is weight - k * log10(price)
			-- to prioritise good items while only slightly punishing high
			-- prices. another option would be weight / log10(price), but it
			-- still seems to overrate very cheap items that are bad

			-- scaling factor for price
			local k = 0.1
			t_insert(newTbl,
				{ outputAttr = getResultWeight(result_index) - k * math.log(priceTable[result_index], 10), index =
				result_index })
		end
		sortResults(newTbl, isHigher)
	elseif mode == self.sortModes.Price then
		local priceTable = getPriceTable()
		if priceTable == nil then
			return nil, "MissingConversionRates"
		end
		for result_index, price in pairs(priceTable) do
			t_insert(newTbl, { outputAttr = price, index = result_index })
		end
		sortResults(newTbl, isLower)
	else
		return nil, "InvalidSort"
	end
	return newTbl
end

-- ensure we only take in items that parse properly to avoid crash issues and fit in the
-- provided slotName
---@param itemEntries table
---@param slotName string
function TradeQueryClass:FilterToSafeItems(itemEntries, slotName)
	local itemsSafe = {}
	for _, entry in ipairs(itemEntries) do
		local item = new("Item"):Item(entry.item_string)
		if item.base and ((not slotName) or self.itemsTab:IsItemValidForSlot(item, slotName)) then
			t_insert(itemsSafe, entry)
		end
	end
	return itemsSafe
end

-- Changes the augments and anoints of results as chosen for the search
---@param itemsSafe table[] See FilterToSafeItems
---@param slotName string
function TradeQueryClass:ApplyAugmentBehaviour(itemsSafe, slotName)
	if self.tradeQueryGenerator.lastAugmentBehaviour == "Copy Current" or self.tradeQueryGenerator.lastAnointBehaviour == "Copy Current" then
		for i, _ in ipairs(itemsSafe) do
			local item = new("Item"):Item(itemsSafe[i].item_string)
			-- avoid interacting with badly parsed stuff
			if item.base and item.type then
				self.itemsTab:CopyAnointsAndAugments(item, true, true, slotName)
				itemsSafe[i].item_string = item:BuildRaw()
			end
		end
	elseif self.tradeQueryGenerator.lastAugmentBehaviour == "Remove" then
		for item_idx, _ in ipairs(itemsSafe) do
			local item = new("Item"):Item(itemsSafe[item_idx].item_string)
			-- sockets are kept as-is so the user can see e.g. exceptional or corrupted sockets
			local validRunes = self.itemsTab:GetValidRunesForItem(item)
			for rune_idx, _ in ipairs(item.runes or {}) do
				if not self.itemsTab:IsSocketBoundRune(item, item.runes[rune_idx], validRunes) then
					item.runes[rune_idx] = "None"
				end
			end
			item:UpdateRunes()
			itemsSafe[item_idx].item_string = item:BuildRaw()
		end
	elseif self.tradeQueryGenerator.lastAnointBehaviour == "Remove" then
		for i, _ in ipairs(itemsSafe) do
			local item = new("Item"):Item(itemsSafe[i].item_string)
			item.enchantModLines = {}
			itemsSafe[i].item_string = item:BuildRaw()
		end
	end
end

-- Lists the rune changes which the evaluation is based on
function TradeQueryClass:AddRuneSwapTooltip(tooltip, evaluation)
	local texts = self:GetRuneSwapTexts(evaluation.runeSwap)
	if not texts[1] then
		tooltip:AddLine(16, "^7No rune changes needed")
	else
		tooltip:AddLine(16, "^7Evaluated with these changes:")
		for _, text in ipairs(texts) do
			tooltip:AddLine(16, "^7  " .. text)
		end
	end
	if evaluation.runeSwap.source then
		tooltip:AddLine(16, colorCodes.WARNING .. "Chosen for an earlier state of your build, use \"Recalculate runes\" to update")
	end
	local missingAttributes = evaluation[1].missingAttributes
	if missingAttributes and missingAttributes[1] then
		tooltip:AddLine(16, colorCodes.NEGATIVE .. "Missing attributes: " .. table.concat(missingAttributes, ", "))
	end
	local lostResistCaps = evaluation[1].lostResistCaps
	if lostResistCaps and lostResistCaps[1] then
		tooltip:AddLine(16, colorCodes.WARNING .. "Below maximum resistance: " .. table.concat(lostResistCaps, ", "))
	end
end

-- Method to generate pane elements for each item slot
function TradeQueryClass:PriceItemRowDisplay(row_idx, top_pane_alignment_ref, row_vertical_padding, row_height)
	local controls = self.controls
	local slotTbl = self.slotTables[row_idx]
	local activeSlotRef = slotTbl.nodeId and self.itemsTab.activeItemSet[slotTbl.nodeId] or self.itemsTab.activeItemSet[slotTbl.slotName]
	local nodeId = slotTbl.nodeId or slotTbl.selectedJewelNodeId
	local activeSlot = nodeId and self.itemsTab.sockets[nodeId] or
						slotTbl.slotName and (self.itemsTab.slots[slotTbl.slotName] or
						slotTbl.slotName == "Watcher's Eye" and self:findValidSlotForWatchersEye() or
						slotTbl.fullName and self.itemsTab.slots[slotTbl.fullName]) -- fullName for Abyssal Sockets
	local function getSelectedSlot()
		local selectedNodeId = slotTbl.nodeId or slotTbl.selectedJewelNodeId
		return selectedNodeId and self.itemsTab.sockets[selectedNodeId] or activeSlot
	end
	local nameColor = slotTbl.unique and colorCodes.UNIQUE or "^7"
	controls["name" .. row_idx] = new("LabelControl"):LabelControl(top_pane_alignment_ref, { 0, row_idx * (row_height + row_vertical_padding), 165, row_height - 4 }, nameColor .. slotTbl.slotName)
	if not slotTbl.nodeId and not slotTbl.unique and not slotTbl.fullName then
		local slotName = slotTbl.slotName
		controls["changeRunes" .. row_idx] = new("CheckBoxControl"):CheckBoxControl({ "LEFT", controls["name" .. row_idx], "LEFT" }, { runeColumnX, 0, 18 }, nil, function(state)
			self.lockedRuneSlots[slotName] = not state or nil
			self:RefreshRuneResults()
		end, [[Allow changing the runes of the item you have equipped in this slot.
Items found by a search can always get other runes.]], not self.lockedRuneSlots[slotName])
		controls["changeRunes" .. row_idx].shown = function()
			return self.optimiseRunes and self:HasChangeableRunes(slotName)
		end
	end
	controls["bestButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "LEFT", controls["name" .. row_idx], "LEFT" }, { 165 + 8, 0, 80, row_height }, "Find best", function()
		---@param query table A table of filters
		local function requestQueryHandler(context, query, errMsg)
			if errMsg then
				self:SetNotice(context.controls.pbNotice, colorCodes.NEGATIVE .. errMsg)
				return
			else
				self:SetNotice(context.controls.pbNotice, "")
			end
			if main.api.authToken == nil then
				local url = self.tradeQueryRequests:buildUrl(self.hostName .. "trade2/search", self.pbRealm, self.pbLeague)
				url = url .. "/" .. tradeHelpers.B64GzipEncode(dkjson.encode(query))
				controls["uri"..context.row_idx]:SetText(url, true)
				return
			end
			context.controls["priceButton"..context.row_idx].label = "Searching..."
			-- the query that can be included in the url only contains the filters, which means we
			-- need to modify the query slightly for the POST endpoint
			query = dkjson.encode({
				query = query,
				sort = { ["statgroup.0"] = "desc" },
			})
			self.lastQueries[row_idx] = query
			self.tradeQueryRequests:SearchWithQueryWeightAdjusted(self.pbRealm, self.pbLeague, query,
				function(items, errMsg)
					if errMsg then
						self:SetNotice(context.controls.pbNotice, colorCodes.NEGATIVE .. errMsg)
						context.controls["priceButton"..context.row_idx].label =  "Price Item"
						return
					else
						self:SetNotice(context.controls.pbNotice, "")
					end

					local selectedSlot = getSelectedSlot()
					local itemsSafe = self:FilterToSafeItems(items, selectedSlot and selectedSlot.slotName)
					for i, _ in ipairs(itemsSafe) do
						local item = new("Item"):Item(itemsSafe[i].item_string)
						-- assume the user will add quality if they buy the item
						if item.base then
							item:NormaliseQuality()
							itemsSafe[i].item_string = item:BuildRaw()
						end
					end

					self:ApplyAugmentBehaviour(itemsSafe, context.slotTbl.slotName)

					self.resultTbl[context.row_idx] = itemsSafe
					self:UpdateControlsWithItems(context.row_idx)
					context.controls["priceButton"..context.row_idx].label =  "Price Item"
				end,
				{
					callbackQueryId = function(queryId)
						local url = self.tradeQueryRequests:buildUrl(self.hostName .. "trade2/search", self.pbRealm, self.pbLeague, queryId)
						controls["uri"..context.row_idx]:SetText(url, true)
					end
				}
			)
		end
		self.tradeQueryGenerator:RequestQuery(activeSlot, { slotTbl = slotTbl, controls = controls, row_idx = row_idx }, self.statSortSelectionList, requestQueryHandler)
	end)
	controls["bestButton"..row_idx].shown = function() return not self.resultTbl[row_idx] end
	controls["bestButton"..row_idx].enabled = function() return self.pbLeague end
	controls["bestButton"..row_idx].tooltipText = [[Creates a weighted search to find the highest Stat Value items for this slot.
Note that even if you are authenticated, you can click this button again to show the search link.
If you have additional requirements that the trade tool doesn't cover (e.g. Adorned Magic jewels),
you can add them, copy the link here, and press "Price Item" to evaluate the items.]]
	controls["bestButton" .. row_idx].onHover = function()
		local button = controls["bestButton" .. row_idx]

		local x, y = button:GetPos()
		local buttonWidth, _ = button:GetSize()

		local nodeId = slotTbl.nodeId

		if not nodeId then return end

		local boxSize = 250
		-- anchor bottom to top of button
		local viewerY = y - boxSize - 4
		local viewerX = x - boxSize / 2 + buttonWidth / 2
		itemSlotHelper.DrawViewer(self.itemsTab, nodeId, viewerX, viewerY, boxSize, boxSize)
	end
	local pbURL
	controls["upgradeButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "TOPLEFT", controls["bestButton" .. row_idx], "TOPRIGHT" }, { 8, 0, 100, row_height }, function()
		return self.upgradeFinder:IsActive(row_idx) and "Stop" or "Find upgrade"
	end, function()
		if self.upgradeFinder:IsActive(row_idx) then
			self.upgradeFinder:Cancel()
		elseif main.api.authToken == nil then
			self:SetNotice(controls.pbNotice, colorCodes.WARNING .. "Please log in to search for upgrades")
		else
			self.upgradeFinder:OpenPopup(row_idx, activeSlot)
		end
	end)
	controls["upgradeButton" .. row_idx].enabled = function()
		return activeSlot ~= nil and not slotTbl.unique and (not self.upgradeFinder:IsActive() or self.upgradeFinder:IsActive(row_idx))
	end
	controls["upgradeButton" .. row_idx].tooltipText = "Find the cheapest item which improves a stat by a given amount."
	controls["uri" .. row_idx] = new("EditControl"):EditControl({ "TOPLEFT", controls["upgradeButton" .. row_idx], "TOPRIGHT" }, { 8, 0, 406, row_height }, nil, nil, "^%C\t\n", nil, function(buf)
		local subpath = buf:match(self.hostName .. "trade2/search/(.+)$") or ""
		local paths = {}
		for path in subpath:gmatch("[^/]+") do
			table.insert(paths, path)
		end
		controls["uri"..row_idx].validURL = #paths == 2 or #paths == 3
		if controls["uri"..row_idx].validURL then
			pbURL = buf
		elseif buf == "" then
			pbURL = ""
		end
		if not activeSlotRef and slotTbl.nodeId then
			self.itemsTab.activeItemSet[slotTbl.nodeId] = { pbURL = "" }
			activeSlotRef = self.itemsTab.activeItemSet[slotTbl.nodeId]
		end
	end, nil)
	controls["uri"..row_idx]:SetPlaceholder("Paste trade URL here...")
	if pbURL and pbURL ~= "" then
		controls["uri"..row_idx]:SetText(pbURL, true)
	end
	controls["uri"..row_idx].tooltipFunc = function(tooltip)
		tooltip:Clear()
		if controls["uri"..row_idx].buf:find('^'..self.hostName..'trade2/search/') ~= nil then
			tooltip:AddLine(16, "Control + click to open in web-browser")
		end
	end
	controls["priceButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "TOPLEFT", controls["uri" .. row_idx], "TOPRIGHT" }, { 8, 0, 100, row_height }, "Price Item",
		function()
			controls["priceButton"..row_idx].label = "Searching..."
			self.tradeQueryRequests:SearchWithURL(controls["uri"..row_idx].buf, function(items, errMsg, query)
				if errMsg then
					self:SetNotice(controls.pbNotice, "Error: " .. errMsg)
				else
					self:SetNotice(controls.pbNotice, "")
					self.lastQueries[row_idx] = query
					local selectedSlot = getSelectedSlot()
					local itemsSafe = self:FilterToSafeItems(items, selectedSlot and selectedSlot.slotName)
					self.resultTbl[row_idx] = itemsSafe
					self:UpdateControlsWithItems(row_idx)
				end
				controls["priceButton"..row_idx].label = "Price Item"
			end)
		end)
	controls["priceButton"..row_idx].enabled = function()
		local isAuthorized = main.api.authToken ~= nil
		local validURL = controls["uri"..row_idx].validURL
		local isSearching = controls["priceButton"..row_idx].label == "Searching..."
		local selectedJewelSlot = slotTbl.selectedJewelNodeId and self.itemsTab.sockets[slotTbl.selectedJewelNodeId]
		local hasRequiredJewelSlot = not slotTbl.unique or selectedJewelSlot and not selectedJewelSlot.inactive
		return isAuthorized and validURL and not isSearching and hasRequiredJewelSlot
	end
	controls["priceButton"..row_idx].tooltipFunc = function(tooltip)
		tooltip:Clear()
		if not main.api.authToken then
			tooltip:AddLine(16, "You must log in to use the search feature")
		elseif not controls["uri"..row_idx].validURL then
			tooltip:AddLine(16, "Enter a valid trade URL")
		elseif slotTbl.unique and (not slotTbl.selectedJewelNodeId or not self.itemsTab.sockets[slotTbl.selectedJewelNodeId] or self.itemsTab.sockets[slotTbl.selectedJewelNodeId].inactive) then
			tooltip:AddLine(16, "Requires an active Jewel Socket")
		end
	end
	local clampItemIndex = function(index)
		return m_min(m_max(index or 1, 1), self.sortedResultTbl[row_idx] and #self.sortedResultTbl[row_idx] or 1)
	end
	controls["changeButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "LEFT", controls["name" .. row_idx], "LEFT" }, { 165 + 8, 0, 80, row_height }, "<< Search", function()
		self:ResetResultRow(row_idx)
	end)
	controls["changeButton"..row_idx].shown = function() return self.resultTbl[row_idx] end
	controls["resultDropdown" .. row_idx] = new("DropDownControl"):DropDownControl({ "TOPLEFT", controls["changeButton" .. row_idx], "TOPRIGHT" }, { 8, 0, 315, row_height }, {}, function(index)
		self.itemIndexTbl[row_idx] = self.sortedResultTbl[row_idx][index].index
		self.chosenResults[row_idx] = self.resultTbl[row_idx][self.itemIndexTbl[row_idx]]
		self:SetFetchResultReturn(row_idx, self.itemIndexTbl[row_idx])
	end)
	controls["resultDropdown"..row_idx].enableDroppedWidth = true
	controls["resultDropdown"..row_idx].maxDroppedWidth = 600
	self:UpdateDropdownList(row_idx)
	local function addResultTooltip(tooltip, result)
		local item = new("Item"):Item(result.item_string)
		tooltip:Clear()
		local tooltipSlot = slotTbl.selectedJewelNodeId and self.itemsTab.sockets[slotTbl.selectedJewelNodeId] or activeSlot
		local eval = result.evaluation
		self.itemsTab:AddItemTooltip(tooltip, item, tooltipSlot, nil, nil, eval and eval.runeSwap)
		tooltip:AddSeparator(10)
		if self:IsRuneJobPending(row_idx) then
			tooltip:AddLine(20, colorCodes.WARNING .. "Rune changes are still being calculated")
			tooltip:AddSeparator(10)
		end
		if eval and eval[1] and eval[1].statDetails then
			local scorePercent = self:GetResultScorePercent(eval[1])
			local scoreColor = scorePercent and scorePercent >= 0 and colorCodes.POSITIVE or colorCodes.NEGATIVE
			tooltip:AddLine(16, "^7Score Breakdown:")
			for _, detail in ipairs(eval[1].statDetails) do
				local color = detail.percentChange >= 0 and colorCodes.POSITIVE or colorCodes.NEGATIVE
				tooltip:AddLine(16, s_format("  %s%s: %+.1f%%^7 (weight: %.2f)", color, detail.label, detail.percentChange, detail.weightMult))
			end
			if scorePercent then
				tooltip:AddLine(16, s_format("  %sOverall: %+.1f%%", scoreColor, scorePercent))
			end
			tooltip:AddSeparator(10)
		end
		if eval and eval.runeSwap then
			self:AddRuneSwapTooltip(tooltip, eval)
			tooltip:AddSeparator(10)
		end
		tooltip:AddLine(16, string.format("^7Price: %s %s", result.amount, result.currency))
	end
	controls["resultDropdown"..row_idx].tooltipFunc = function(tooltip, dropdown_mode, dropdown_index, dropdown_display_string)
		local sortedRow = self.sortedResultTbl[row_idx]
		if not sortedRow or not sortedRow[dropdown_index] then
			return
		end
		local pb_index = sortedRow[dropdown_index].index
		local result = self.resultTbl[row_idx] and self.resultTbl[row_idx][pb_index]
		if result then
			addResultTooltip(tooltip, result)
		end
	end
	controls["copyButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "TOPLEFT", controls["resultDropdown" .. row_idx], "TOPRIGHT" }, { 8, 0, 40, row_height }, "Copy", function()
		local tooltip = new("Tooltip"):Tooltip()
		addResultTooltip(tooltip, self.resultTbl[row_idx][self.itemIndexTbl[row_idx]])
		Copy("Slot: " .. slotTbl.slotName .. "\n" .. tradeHelpers.GetTooltipText(tooltip))
	end)
	controls["copyButton" .. row_idx].enabled = function()
		return self.itemIndexTbl[row_idx] and self.resultTbl[row_idx] and self.resultTbl[row_idx][self.itemIndexTbl[row_idx]] ~= nil
	end
	controls["copyButton" .. row_idx].tooltipText = "Copy the selected item as text, including its price and everything else shown in its tooltip."
	controls["importButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "TOPLEFT", controls["copyButton" .. row_idx], "TOPRIGHT" }, { 8, 0, 88, row_height }, "Import Item", function()
		self.itemsTab:CreateDisplayItemFromRaw(self.resultTbl[row_idx][self.itemIndexTbl[row_idx]].item_string)
		local item = self.itemsTab.displayItem
		-- pass "true" to not auto equip it as we will have our own logic
		self.itemsTab:AddDisplayItem(true)
		-- Autoequip it
		local jewelNodeId = slotTbl.nodeId or slotTbl.selectedJewelNodeId
		local slot = getSelectedSlot()
		if slot and (jewelNodeId or slotTbl.slotName == slot.label) and slot:IsShown() and self.itemsTab:IsItemValidForSlot(item, slot.slotName) then
			slot:SetSelItemId(item.id)
			self.itemsTab:PopulateSlots()
			self.itemsTab:AddUndoState()
			self.itemsTab.build.buildFlag = true
		end
	end)
	controls["importButton"..row_idx].tooltipFunc = function(tooltip)
		tooltip:Clear()
		local selected_result_index = self.itemIndexTbl[row_idx]
		local item_string = self.resultTbl[row_idx][selected_result_index].item_string
		if selected_result_index and item_string then
			-- TODO: item parsing bug caught here.
			-- item.baseName is nil and throws error in the following AddItemTooltip func
			-- if the item is unidentified
			local item = new("Item"):Item(item_string)
			local tooltipSlot = slotTbl.selectedJewelNodeId and self.itemsTab.sockets[slotTbl.selectedJewelNodeId] or activeSlot
			self.itemsTab:AddItemTooltip(tooltip, item, tooltipSlot, true)
		end
	end
	controls["importButton"..row_idx].enabled = function()
		return self.itemIndexTbl[row_idx] and self.resultTbl[row_idx][self.itemIndexTbl[row_idx]].item_string ~= nil
	end
	-- Whisper so we can copy to clipboard
	controls["whisperButton" .. row_idx] = new("ButtonControl"):ButtonControl({ "TOPLEFT", controls["importButton" .. row_idx], "TOPRIGHT" }, { 8, 0, 155, row_height }, function()
			local itemResult = self.itemIndexTbl[row_idx] and self.resultTbl[row_idx][self.itemIndexTbl[row_idx]]

			if not itemResult then return "" end

			local price = self.totalPrice[row_idx] and
				self.totalPrice[row_idx].amount .. " " .. self.totalPrice[row_idx].currency

			-- we also check the price type so we can prefer instant buyout over
			-- whisper
			if itemResult.whisper and (itemResult.priceType ~= "~b/o") then
				return price and "Whisper for " .. price or "Whisper"
			else
				return price and "Search for " .. price or "Search"
			end

		end, function()
			local itemResult = self.itemIndexTbl[row_idx] and self.resultTbl[row_idx][self.itemIndexTbl[row_idx]]
			if  itemResult.whisper and (itemResult.priceType ~= "~b/o") then
				Copy(itemResult.whisper)
			else
				local encodedUrl = self:GetListingUrl(self.lastQueries[row_idx], itemResult, self.pbLeague)

				Copy(encodedUrl)
				OpenURL(encodedUrl)
			end
		end)

	controls["whisperButton" .. row_idx].tooltipFunc = function(tooltip)
		tooltip:Clear()
		tooltip.center = true
		local itemResult = self.itemIndexTbl[row_idx] and self.resultTbl[row_idx][self.itemIndexTbl[row_idx]]
		local text = itemResult.whisper and "Copies the item purchase whisper to the clipboard" or
			"Opens the search page to show the item"
		tooltip:AddLine(16, text)
	end
end

-- Returns a link to a search which only finds the given listing
---@param queryJson string The search which found the listing
---@param listing table
---@param league string
---@return string
function TradeQueryClass:GetListingUrl(queryJson, listing, league)
	local query = dkjson.decode(queryJson).query
	-- use trade sum to get the specific item. both min and max
	-- weight on site uses floats but only shows integer in the api
	-- e.g. weight of 172.3 shows up as 172 in the api
	local weightGroup = query.stats and query.stats[1]
	if weightGroup and weightGroup.type == "weight" then
		local weight = tonumber((tostring(listing.weight):gsub(",", "")))
		weightGroup.value = { min = floor(weight, 1) - 1, max = round(weight, 1) + 1 }
	end
	-- also apply trader name. this should make false positives
	-- extremely unlikely. this doesn't seem to take up a filter slot
	query.filters = query.filters or { }
	query.filters.trade_filters = query.filters.trade_filters or { filters = { } }
	query.filters.trade_filters.filters = query.filters.trade_filters.filters or { }
	query.filters.trade_filters.filters.account = { input = listing.trader }
	local encodedQuery = tradeHelpers.B64GzipEncode(dkjson.encode(query))
	return s_format("https://www.pathofexile.com/trade2/search/%s/%s", (league:gsub(" ", "%%20")), encodedQuery)
end

-- Method to update the Total Price string sum of all items
function TradeQueryClass:GetTotalPriceString()
	local text = ""
	-- sum up prices
	local prices = { }
	for _, entry in pairs(self.totalPrice) do
		if prices[entry.currency] then
			prices[entry.currency] = prices[entry.currency] + entry.amount
		else
			prices[entry.currency] = entry.amount
		end
	end

	-- try to sort by the value of each currency, i.e. 1 mirror > 9999 div, 1 chaos > 123 ex
	-- if currency data isn't available, just sort by currency name
	local currencies = {}
	for currency, _ in pairs(prices) do
		table.insert(currencies, currency)
	end
	local currencyMap = self.pbCurrencyConversion[self.pbRealm] and
		self.pbCurrencyConversion[self.pbRealm][self.pbLeague]
		or {}
	table.sort(currencies, function(a, b)
		if currencyMap[a] and currencyMap[b] then
			return currencyMap[a] > currencyMap[b]
		else
			return a > b
		end
	end)
	for _, currency in ipairs(currencies) do
		local value = prices[currency]
		text = text .. tostring(value) .. " " .. currency .. ", "
	end
	if text ~= "" then
		text = text:sub(1, -3)
	end
	return text
end

-- Method to update realms and leagues
function TradeQueryClass:UpdateRealms()
	local function setRealmDropList()
		self.realmDropList = {}
		for realm, _ in pairs(self.realmIds) do
			t_insert(self.realmDropList, realm)
		end
		self.controls.realm:SetList(self.realmDropList)
		-- invalidate selIndex to trigger select function call in the SetSel
		-- DropDownControl doesn't check if the inner list has changed so selecting the first item doesn't count as an update after list refresh
		self.controls.realm.selIndex = nil
		self.controls.realm:SetSel(self.pbRealmIndex)
	end

	-- use trade leagues api to get trade leagues including private leagues is valid.
	for _, realmId in pairs (self.realmIds) do
		self.tradeQueryRequests:FetchLeagues(realmId, function(leagues, errMsg)
			if errMsg then
				self:SetNotice(self.controls.pbNotice, "Using Fallback Error while fetching league list: "..errMsg)
			end
			self.allLeagues = {}
			for _, league in ipairs(leagues) do
				if not self.allLeagues[realmId] then self.allLeagues[realmId] = {} end
				t_insert(self.allLeagues[realmId], league)
			end
			setRealmDropList()

		end)
	end

	-- perform a generic search to make sure the authorization is valid.
	self.tradeQueryRequests:PerformSearch("poe2", "Standard", [[{"query":{"status":{"option":"online"},"stats":[{"type":"and","filters":[]}]},"sort":{"price":"asc"}}]], function(response, errMsg)
		if errMsg then
			-- a 403 here likely means that the user has an outdated scope
			if errMsg == "Response code: 403" then
				main.api:ResetDetails()
				errMsg = errMsg.."\nPlease re-authenticate"
			end
			self:SetNotice(self.controls.pbNotice, "Error: " .. tostring(errMsg))
		end
	end)
end

-- Path of Building
--
-- Module: Attribute Optimiser
-- Finds out which attribute passives have to be switched to another attribute, so that the requirements of all
-- items and gems are met.
--
local ipairs = ipairs
local m_ceil = math.ceil
local m_floor = math.floor
local m_max = math.max
local m_min = math.min
local s_format = string.format
local t_insert = table.insert
local t_sort = table.sort

---@class AttributeSwitch
---@field from string Attribute name, or "None" if none has been chosen for the passive
---@field to string
---@field count integer

---@class AttributePlan
---@field switches AttributeSwitch[] Empty if no passives need to be switched
---@field addNodes? table<Node, boolean> For the calculations, see CalcOverride
---@field removeNodes? table<Node, boolean>
---@field choices table<integer, string> New attribute name by node id
---@field shortage number Attribute points which are still missing
---@field count integer Number of passives to switch

local attributeOptimiser = { }

local attributes = { "Str", "Dex", "Int" }
local sources = { "None", "Str", "Dex", "Int" }
local attributeNames = { Str = "Strength", Dex = "Dexterity", Int = "Intelligence", None = "None" }
local attributeByName = { Strength = "Str", Dexterity = "Dex", Intelligence = "Int" }
local POINTS_PER_NODE = 5

local function getSpare(output, attribute)
	return (output[attribute] or 0) - (output["Req" .. attribute] or 0)
end

-- Returns how many attribute points are missing to use all items and gems
---@param output Output
---@return number
function attributeOptimiser.GetShortage(output)
	local shortage = 0
	for _, attribute in ipairs(attributes) do
		shortage = shortage + m_max(0, -getSpare(output, attribute))
	end
	return shortage
end

-- Returns e.g. "Int 87/92" for each attribute which is too low
---@param output Output
---@return string[]
function attributeOptimiser.GetMissing(output)
	local missing = { }
	for _, attribute in ipairs(attributes) do
		if getSpare(output, attribute) < 0 then
			t_insert(missing, s_format("%s %d/%d", attribute, output[attribute] or 0, output["Req" .. attribute]))
		end
	end
	return missing
end

-- Returns e.g. "Switch 3 attribute passives: Dexterity -> Intelligence" for each kind of switch
---@param plan? AttributePlan
---@return string[]
function attributeOptimiser.GetSwitchTexts(plan)
	local texts = { }
	for _, switch in ipairs(plan and plan.switches or { }) do
		t_insert(texts, s_format("Switch %d attribute passive%s: %s -> %s", switch.count, switch.count == 1 and "" or "s",
			switch.from == "None" and "not chosen" or switch.from, switch.to))
	end
	return texts
end

-- Returns the allocated passives which can be switched, grouped by the attribute they grant at the moment
---@param spec PassiveSpec
---@param weaponSet integer Passives of the other weapon set don't affect the calculations
---@return table<string, Node[]>
local function getSwitchableNodes(spec, weaponSet)
	local nodes = { Str = { }, Dex = { }, Int = { }, None = { } }
	for _, node in pairs(spec.allocNodes) do
		local allocMode = node.allocMode or 0
		if node.isAttribute and not node.conqueredBy and (allocMode == 0 or allocMode == weaponSet) then
			local attribute = attributeByName[node.dn]
			if attribute then
				t_insert(nodes[attribute], node)
			elseif spec:GetAttributeIndexForNodeId(node.id, node.dn) == 0 then
				t_insert(nodes.None, node)
			end
		end
	end
	for _, list in pairs(nodes) do
		t_sort(list, function(a, b)
			return a.id < b.id
		end)
	end
	return nodes
end

-- Returns a copy of an attribute passive which grants another attribute
local function createSwitchedNode(spec, node, attribute)
	local treeNode = spec.tree.nodes[node.id]
	local option = treeNode.options[spec:GetAttributeIndexForNodeId(node.id, attributeNames[attribute])]
	local newNode = copyTableSafe(treeNode, true, true)
	spec:ReplaceNode(newNode, option)
	spec.tree:ProcessStats(newNode)
	newNode.alloc = true
	newNode.allocMode = node.allocMode
	return newNode
end

---@class AttributePlanner
---@field Plan fun(getOutput: fun(plan: AttributePlan?): Output): AttributePlan, Output

-- Creates a planner for the passives which are allocated right now
---@param build Build
---@param weaponSet integer
---@return AttributePlanner
function attributeOptimiser.CreatePlanner(build, weaponSet)
	local spec = build.spec
	local nodes = getSwitchableNodes(spec, weaponSet)
	local switchedNodes = { }
	local modDB = build.calcsTab.mainEnv and build.calcsTab.mainEnv.player.modDB
	local initialGain = { }
	for _, attribute in ipairs(attributes) do
		initialGain[attribute] = m_max(1, POINTS_PER_NODE * (modDB and calcLib.mod(modDB, nil, attribute) or 1))
	end

	-- moves[to][from] is the number of passives to switch
	local function createPlan(moves)
		local plan = { switches = { }, addNodes = { }, removeNodes = { }, choices = { }, shortage = 0, count = 0 }
		local used = { Str = 0, Dex = 0, Int = 0, None = 0 }
		for _, to in ipairs(attributes) do
			for _, from in ipairs(sources) do
				local count = moves[to][from] or 0
				if count > 0 then
					t_insert(plan.switches, { from = attributeNames[from], to = attributeNames[to], count = count })
					plan.count = plan.count + count
					for _ = 1, count do
						used[from] = used[from] + 1
						local node = nodes[from][used[from]]
						local key = node.id .. to
						switchedNodes[key] = switchedNodes[key] or createSwitchedNode(spec, node, to)
						plan.addNodes[switchedNodes[key]] = true
						plan.removeNodes[node] = true
						plan.choices[node.id] = attributeNames[to]
					end
				end
			end
		end
		return plan
	end

	-- Takes passives from the attributes with the most points to spare
	local function getMoves(output, gain)
		local moves = { Str = { }, Dex = { }, Int = { } }
		local available = { None = #nodes.None }
		local short = { }
		for _, attribute in ipairs(attributes) do
			local spare = getSpare(output, attribute)
			available[attribute] = m_max(0, m_min(#nodes[attribute], m_floor(spare / gain[attribute] + 1e-9)))
			if spare < 0 then
				t_insert(short, attribute)
			end
		end
		-- the smallest shortage first, as at least that one may be fixed if there aren't enough passives
		t_sort(short, function(a, b)
			local spareA, spareB = getSpare(output, a), getSpare(output, b)
			if spareA ~= spareB then
				return spareA > spareB
			end
			return a < b
		end)
		local count = 0
		for _, to in ipairs(short) do
			local needed = m_ceil(-getSpare(output, to) / gain[to] - 1e-9)
			if needed > available.None + available.Str + available.Dex + available.Int then
				-- a requirement which is only almost met doesn't help
				needed = 0
			end
			for _ = 1, needed do
				local from
				if available.None > 0 then
					from = "None"
				else
					for _, attribute in ipairs(attributes) do
						if available[attribute] > 0 and (not from or available[attribute] > available[from]) then
							from = attribute
						end
					end
				end
				available[from] = available[from] - 1
				moves[to][from] = (moves[to][from] or 0) + 1
				count = count + 1
			end
		end
		return moves, count
	end

	local planner = { }

	-- Switches as few passives as possible. Attributes which would still be too low are left alone.
	function planner.Plan(getOutput)
		local baseOutput = getOutput()
		local best = { switches = { }, choices = { }, shortage = attributeOptimiser.GetShortage(baseOutput), count = 0 }
		local bestOutput = baseOutput
		if best.shortage == 0 then
			return best, bestOutput
		end
		local gain = copyTable(initialGain)
		local tried = { }
		for _ = 1, 4 do
			local moves, count = getMoves(baseOutput, gain)
			if count == 0 then
				break
			end
			local plan = createPlan(moves)
			local key = table.concat(attributeOptimiser.GetSwitchTexts(plan), "|")
			if tried[key] then
				break
			end
			tried[key] = true
			local output = getOutput(plan)
			plan.shortage = attributeOptimiser.GetShortage(output)
			if plan.shortage < best.shortage then
				best, bestOutput = plan, output
			end
			if plan.shortage == 0 then
				break
			end
			-- other modifiers can change how much a passive is worth, so try again with what it really was
			for _, attribute in ipairs(attributes) do
				local change = 0
				for _, from in ipairs(sources) do
					change = change + (moves[attribute][from] or 0)
				end
				for _, to in ipairs(attributes) do
					change = change - (moves[to][attribute] or 0)
				end
				if change ~= 0 then
					gain[attribute] = m_max(1, (output[attribute] - baseOutput[attribute]) / change)
				end
			end
		end
		return best, bestOutput
	end
	return planner
end

-- Returns a plan with the same choices for the passives which are allocated now, e.g. after the tree has been imported again.
-- Passives which can't be switched anymore, or already grant the chosen attribute, are left out.
---@param build Build
---@param weaponSet integer
---@param plan AttributePlan
---@return AttributePlan
function attributeOptimiser.UpdatePlan(build, weaponSet, plan)
	local nodes = getSwitchableNodes(build.spec, weaponSet)
	local newPlan = { switches = { }, addNodes = { }, removeNodes = { }, choices = { }, shortage = plan.shortage, count = 0 }
	for _, to in ipairs(attributes) do
		for _, from in ipairs(sources) do
			local count = 0
			for _, node in ipairs(from ~= to and nodes[from] or { }) do
				if plan.choices[node.id] == attributeNames[to] then
					newPlan.addNodes[createSwitchedNode(build.spec, node, to)] = true
					newPlan.removeNodes[node] = true
					newPlan.choices[node.id] = attributeNames[to]
					count = count + 1
				end
			end
			if count > 0 then
				t_insert(newPlan.switches, { from = attributeNames[from], to = attributeNames[to], count = count })
				newPlan.count = newPlan.count + count
			end
		end
	end
	return newPlan
end

-- Switches the passives of the current tree
---@param build Build
---@param plan AttributePlan
function attributeOptimiser.Apply(build, plan)
	if not next(plan.choices) then
		return
	end
	local spec = build.spec
	for nodeId, attributeName in pairs(plan.choices) do
		spec:SwitchAttributeNode(nodeId, spec:GetAttributeIndexForNodeId(nodeId, attributeName))
	end
	spec:BuildAllDependsAndPaths()
	spec:AddUndoState()
	build.buildFlag = true
end

return attributeOptimiser

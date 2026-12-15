describe("DropDownControl", function()
	local originals

	before_each(function()
		originals = { DrawStringWidth = DrawStringWidth, SetViewport = SetViewport, DrawString = DrawString }
	end)

	after_each(function()
		for name, func in pairs(originals) do
			_G[name] = func
		end
	end)

	-- Returns the horizontal area in which each text of the closed dropdown is visible
	local function drawClosed(item)
		local viewport
		local drawn = { }
		_G.DrawStringWidth = function(_, _, text)
			return #text * 10
		end
		_G.SetViewport = function(x, _, width)
			viewport = x and { x = x, width = width }
		end
		_G.DrawString = function(left, _, _, _, _, text)
			if viewport then
				drawn[text] = {
					from = viewport.x + left,
					to = viewport.x + math.min(viewport.width, left + #text * 10),
				}
			end
		end
		new("DropDownControl"):DropDownControl(nil, { 0, 0, 300, 20 }, { item }):Draw({ x = 0, y = 0, width = 1000, height = 1000 })
		return drawn
	end

	it("cuts a long label off before the detail", function()
		local drawn = drawClosed({ label = "A very long item name", detail = "(detail) +1%" })
		assert.is_true(drawn["A very long item name"].to < drawn["(detail) +1%"].from)
	end)

	it("does not cut a short label off", function()
		local drawn = drawClosed({ label = "Short", detail = "+1%" })
		assert.are.equals(50, drawn["Short"].to - drawn["Short"].from)
		assert.are.equals(30, drawn["+1%"].to - drawn["+1%"].from)
	end)
end)

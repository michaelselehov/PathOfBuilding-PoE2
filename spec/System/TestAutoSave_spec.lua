describe("Auto-save", function()
	local originalGetTime = GetTime
	local originalOpen = io.open
	local time, saves, popupCount

	before_each(function()
		newBuild()
		runCallback("OnFrame")
		popupCount = #main.popups
		time = 1000
		saves = { }
		_G.GetTime = function() return time end
		io.open = function(fileName, mode)
			if fileName ~= "test-build.xml" then
				return originalOpen(fileName, mode)
			end
			return { write = function(_, text) table.insert(saves, text) end, close = function() end }
		end
		build.dbFileName = "test-build.xml"
		build.buildName = "test-build"
		build:ResetModFlags()
		main.autoSave = true
	end)

	after_each(function()
		_G.GetTime = originalGetTime
		io.open = originalOpen
		main.autoSave = false
		build.dbFileName = false
		while #main.popups > popupCount do
			main:ClosePopup()
		end
	end)

	local function wait(duration)
		runCallback("OnFrame")
		time = time + duration
		runCallback("OnFrame")
	end

	it("saves changes after a short delay", function()
		wait(10000)
		assert.are.equals(0, #saves)
		build.modFlag = true
		wait(1000)
		assert.are.equals(0, #saves)
		wait(5000)
		assert.are.equals(1, #saves)
		assert.is_truthy(saves[1]:find("<PathOfBuilding2", 1, true))
		assert.is_falsy(build.unsaved)
		wait(10000)
		assert.are.equals(1, #saves)
	end)

	it("does nothing while disabled or before the build has a name", function()
		main.autoSave = false
		build.modFlag = true
		wait(10000)
		main.autoSave = true
		build.dbFileName = false
		wait(10000)
		assert.are.equals(0, #saves)
		assert.are.equals(popupCount, #main.popups)
	end)

	it("stops after an error", function()
		io.open = function() return nil end
		build.modFlag = true
		wait(10000)
		wait(10000)
		assert.are.equals(popupCount + 1, #main.popups)
		assert.is_truthy(build.unsaved)
	end)

	it("saves without asking when leaving the build", function()
		local closed = false
		local originalFunc = build.CloseBuild
		build.CloseBuild = function() closed = true end
		build.modFlag = true
		runCallback("OnFrame")
		build:OpenSavePopup("LIST")
		build.CloseBuild = originalFunc
		assert.is_true(closed)
		assert.are.equals(1, #saves)
		assert.are.equals(popupCount, #main.popups)
	end)
end)

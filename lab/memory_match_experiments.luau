--!nocheck
-- Lab experiments to find out why the raw Memory Match flow gave zero prizes.
--
-- Test B: does the next raw Start reuse the same board after Finish?
-- Test C: in a normal-order game (no early RevealAll), make a real matching
--         pair by chance, then Finish and watch for prize packets/stat diffs.
--
-- Headless: never opens the GUI, never moves the character, no ToyEvent.
-- ALT ONLY: raw MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Memory Match"
local GAME_TYPE = "Basic"
local MAX_MATCH_ATTEMPTS = 16

local typeInfo = GameTypes[GAME_TYPE]
local numTiles = typeInfo.NumRows * typeInfo.NumCols

local function getActiveBoard()
	local ok, active = pcall(debug.getupvalue, Manager.SetActiveGame, 2)
	if not ok or type(active) ~= "table" then
		return nil
	end
	if active.Finished then
		return nil
	end
	return active
end

if getActiveBoard() then
	print("local Memory Match board open; aborting experiments without touching it.")
	return
end

local function fire(action, payload)
	payload = payload or {}
	payload.Action = action
	MemoryMatchEvent:FireServer(payload)
end

local function waitFor(predicate, timeout)
	local deadline = os.clock() + timeout
	while not predicate() and os.clock() < deadline do
		task.wait(0.05)
	end
	return predicate()
end

local collected = {}
local revealCount = 0

local mmConnection = MemoryMatchEvent.OnClientEvent:Connect(function(packet)
	if type(packet) ~= "table" or packet.Action ~= "RevealTile" then
		return
	end
	collected[packet.TileIndex] = packet.TileType
	revealCount += 1
	print(("RevealTile %s -> %s"):format(tostring(packet.TileIndex), tostring(packet.TileType)))
end)

local rewardPacks = {}
local packConnection = nil
local packEvent = EventsFolder:WaitForChild("ServerItemPackEvent", 5)
if packEvent then
	packConnection = packEvent.OnClientEvent:Connect(function(action, pack)
		if type(pack) ~= "table" then
			return
		end
		local category = pack.C or pack.Category
		local source = pack.S or pack.Source
		-- Ignore constant farming pollen/honey noise.
		if source == nil and (category == "Pollen" or category == "Honey") then
			return
		end
		local packType = pack.T or pack.Type
		local amount = pack.A or pack.Amount
		table.insert(rewardPacks, {
			action = action,
			category = category,
			packType = packType,
			amount = amount,
			source = source,
		})
		print(("PRIZE PACK: %s %s/%s x%s source=%s"):format(
			tostring(action),
			tostring(category),
			tostring(packType),
			tostring(amount),
			tostring(source)
		))
	end)
end

local function statsSnapshot()
	local ok, stats = pcall(function()
		return require(ReplicatedStorage.ClientStatCache):Get()
	end)
	if not ok or type(stats) ~= "table" then
		return nil
	end
	local eggs = {}
	if type(stats.Eggs) == "table" then
		for key, value in pairs(stats.Eggs) do
			eggs[key] = value
		end
	end
	return {
		Honey = stats.Honey,
		Eggs = eggs,
		packCount = #rewardPacks,
	}
end

local function printStatDiff(label, before, after)
	if not before or not after then
		print(label, "stat snapshot unavailable")
		return false
	end
	local changed = false
	for key, value in pairs(after.Eggs) do
		local old = before.Eggs[key] or 0
		if old ~= value then
			print(("%s Egg %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
			changed = true
		end
	end
	for key, value in pairs(before.Eggs) do
		if after.Eggs[key] == nil then
			print(("%s Egg %s removed (was %s)"):format(label, tostring(key), tostring(value)))
			changed = true
		end
	end
	if before.Honey ~= after.Honey then
		print(("%s Honey: %s -> %s"):format(label, tostring(before.Honey), tostring(after.Honey)))
		changed = true
	end
	local newPacks = (after.packCount or 0) - (before.packCount or 0)
	print(("%s new prize packs: %d"):format(label, newPacks))
	return changed or newPacks > 0
end

local function resetCollected()
	table.clear(collected)
	revealCount = 0
end

local function boardTable()
	local copy = {}
	for index = 1, numTiles do
		copy[index] = collected[index]
	end
	return copy
end

local function boardString(board)
	local parts = {}
	for index = 1, numTiles do
		parts[index] = ("%d=%s"):format(index, tostring(board[index]))
	end
	return table.concat(parts, ",")
end

local function startRaw()
	fire("Start", { GameType = GAME_TYPE })
	task.wait(0.6)
end

local function revealAllAndCollect(timeout)
	fire("RevealAll")
	waitFor(function()
		return revealCount >= numTiles
	end, timeout or 2.5)
	task.wait(0.15)
end

local function finishRaw(waitBeforeFinish)
	if waitBeforeFinish and waitBeforeFinish > 0 then
		task.wait(waitBeforeFinish)
	end
	fire("Finish")
	task.wait(0.6)
end

print("=== Test B: board persistence after Finish ===")
resetCollected()
startRaw()
revealAllAndCollect(2.5)
local boardA = boardTable()
print(("BOARD A (%d/%d): %s"):format(revealCount, numTiles, boardString(boardA)))
finishRaw(1.5)

resetCollected()
startRaw()
revealAllAndCollect(2.5)
local boardB = boardTable()
print(("BOARD B (%d/%d): %s"):format(revealCount, numTiles, boardString(boardB)))
local reused = boardString(boardA) == boardString(boardB)
print("BOARD_REUSED_AFTER_FINISH:", tostring(reused))
finishRaw(1.0)

if reused then
	print("=== Test B2: exploit reused board without RevealAll ===")
	local tilePairs = {}
	local firstByType = {}
	for index = 1, numTiles do
		local tileType = boardA[index]
		if tileType then
			local first = firstByType[tileType]
			if first then
				table.insert(tilePairs, { first, index })
				firstByType[tileType] = nil
			else
				firstByType[tileType] = index
			end
		end
	end
	resetCollected()
	local before = statsSnapshot()
	startRaw()
	for _, tilePair in ipairs(tilePairs) do
		for _, index in ipairs({ tilePair[1], tilePair[2] }) do
			fire("SelectTile", { TileIndex = index })
			task.wait(0.15)
		end
		task.wait(0.8)
	end
	revealAllAndCollect(2.5)
	task.wait(2.0)
	finishRaw(0)
	task.wait(2.0)
	printStatDiff("B2", before, statsSnapshot())
else
	print("=== Test C: natural match payout via normal order ===")
	local found = false
	for attempt = 1, MAX_MATCH_ATTEMPTS do
		resetCollected()
		local before = statsSnapshot()
		startRaw()

		local matchedPair = nil
		for pairIndex = 1, 2 do
			local firstIndex = (pairIndex - 1) * 2 + 1
			local secondIndex = firstIndex + 1

			fire("SelectTile", { TileIndex = firstIndex })
			waitFor(function()
				return collected[firstIndex] ~= nil
			end, 1.0)
			task.wait(0.15)

			fire("SelectTile", { TileIndex = secondIndex })
			waitFor(function()
				return collected[secondIndex] ~= nil
			end, 1.0)
			task.wait(0.4)

			local typeFirst = collected[firstIndex]
			local typeSecond = collected[secondIndex]
			if typeFirst and typeFirst == typeSecond then
				matchedPair = { firstIndex, secondIndex, typeFirst }
				print(("attempt %d pair %d: MATCH (%d,%d)=%s"):format(
					attempt, pairIndex, firstIndex, secondIndex, tostring(typeFirst)
				))
			else
				print(("attempt %d pair %d: no match (%s/%s)"):format(
					attempt, pairIndex, tostring(typeFirst), tostring(typeSecond)
				))
			end
		end

		revealAllAndCollect(2.0)
		task.wait(0.5)
		finishRaw(0)
		task.wait(0.5)

		if matchedPair then
			print(("attempt %d finished a natural match; checking payout"):format(attempt))
			printStatDiff("C", before, statsSnapshot())
			found = true
			break
		end

		-- If prize packs arrived even without a match, report and stop.
		if #rewardPacks > (before.packCount or 0) then
			print(("attempt %d unexpected prize packets without a match"):format(attempt))
			printStatDiff("C-unexpected", before, statsSnapshot())
			found = true
			break
		end
	end

	if not found then
		print(("no natural match in %d attempts"):format(MAX_MATCH_ATTEMPTS))
	end
end

print("experiments done; prize packs seen:", #rewardPacks)
if packConnection then
	packConnection:Disconnect()
end
mmConnection:Disconnect()

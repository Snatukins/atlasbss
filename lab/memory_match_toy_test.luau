--!nocheck
-- Test D: does a server-validated machine activation (raw ToyEvent) make the
-- raw Memory Match Start/RevealAll/pairs/Finish flow pay prizes?
--
-- This fires ToyEvent("Memory Match") once on the alt: the Basic machine must
-- be off cooldown and it can spend the normal 25k Honey activation cost.
-- No GUI, no character movement, no local timer edits.
-- ALT ONLY: raw ToyEvent/MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local ToyEvent = EventsFolder:WaitForChild("ToyEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Memory Match"
local GAME_TYPE = "Basic"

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
	print("local Memory Match board open; aborting toy test without touching it.")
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
		print(("REWARD PACK: %s %s/%s x%s source=%s"):format(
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
	local toyTime = nil
	if type(stats.ToyTimes) == "table" then
		toyTime = stats.ToyTimes[MACHINE_NAME]
	end
	return {
		Honey = stats.Honey,
		Eggs = eggs,
		ToyTime = toyTime,
		packCount = #rewardPacks,
	}
end

local function printDiff(label, before, after)
	if not before or not after then
		print(label, "stat snapshot unavailable")
		return
	end
	print(("%s Honey: %s -> %s, ToyTime: %s -> %s"):format(
		label,
		tostring(before.Honey),
		tostring(after.Honey),
		tostring(before.ToyTime),
		tostring(after.ToyTime)
	))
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
	local newPacks = (after.packCount or 0) - (before.packCount or 0)
	print(("%s new reward packs: %d"):format(label, newPacks))
	if not changed and newPacks == 0 then
		print(label, "no reward changes")
	end
end

local beforeToy = statsSnapshot()

print("firing raw ToyEvent for", MACHINE_NAME)
ToyEvent:FireServer(MACHINE_NAME)
task.wait(1.0)

local afterToy = statsSnapshot()
printDiff("after ToyEvent", beforeToy, afterToy)

-- ValidateGame may or may not have started the server board already.
-- Try RevealAll first, then fall back to raw Start.
fire("RevealAll")
waitFor(function()
	return revealCount > 0
end, 0.75)
if revealCount == 0 then
	print("no active board after ToyEvent; sending raw Start")
	fire("Start", { GameType = GAME_TYPE })
	task.wait(0.75)
	fire("RevealAll")
end
waitFor(function()
	return revealCount >= numTiles
end, 2.5)

local pendingIndex = nil
if revealCount < numTiles then
	print(("RevealAll returned %d/%d; retrying through SelectTile(1)"):format(revealCount, numTiles))
	local mark = revealCount
	fire("SelectTile", { TileIndex = 1 })
	if not waitFor(function()
		return revealCount > mark
	end, 1.5) then
		print("server rejected Start/SelectTile after ToyEvent; aborting")
		if packConnection then
			packConnection:Disconnect()
		end
		mmConnection:Disconnect()
		return
	end
	pendingIndex = 1
	fire("RevealAll")
	waitFor(function()
		return revealCount >= numTiles
	end, 2.5)
end

if revealCount < numTiles then
	print(("incomplete board (%d/%d); aborting"):format(revealCount, numTiles))
	fire("Finish")
	task.wait(0.3)
	if packConnection then
		packConnection:Disconnect()
	end
	mmConnection:Disconnect()
	return
end

local boardParts = {}
for index = 1, numTiles do
	boardParts[index] = ("%d=%s"):format(index, tostring(collected[index]))
end
print("full board:", table.concat(boardParts, ","))

-- Pair tiles, rarest first.
local firstByType = {}
local tilePairs = {}
for index = 1, numTiles do
	local tileType = collected[index]
	if tileType then
		local first = firstByType[tileType]
		if first then
			table.insert(tilePairs, { first, index, tileType })
			firstByType[tileType] = nil
		else
			firstByType[tileType] = index
		end
	end
end

local function chanceFor(tileType)
	local entry = typeInfo.PoolByName and typeInfo.PoolByName[tileType]
	return entry and (entry.Chance or 1) or 1
end

table.sort(tilePairs, function(a, b)
	local chanceA = chanceFor(a[3])
	local chanceB = chanceFor(b[3])
	if chanceA == chanceB then
		return a[1] < b[1]
	end
	return chanceA < chanceB
end)

if pendingIndex then
	for i, tilePair in ipairs(tilePairs) do
		if tilePair[1] == pendingIndex or tilePair[2] == pendingIndex then
			if i > 1 then
				table.remove(tilePairs, i)
				table.insert(tilePairs, 1, tilePair)
			end
			break
		end
	end
end

local pairParts = {}
for i, tilePair in ipairs(tilePairs) do
	pairParts[i] = ("(%d,%d)=%s"):format(tilePair[1], tilePair[2], tilePair[3])
end
print("pairs:", table.concat(pairParts, " "))

local beforeFinish = statsSnapshot()

local sentSelects = 0
for _, tilePair in ipairs(tilePairs) do
	for _, index in ipairs({ tilePair[1], tilePair[2] }) do
		if index ~= pendingIndex then
			fire("SelectTile", { TileIndex = index })
			sentSelects += 1
			task.wait(0.15)
		end
	end
	pendingIndex = nil
	-- Match animation on the real client is 0.2 + 0.8 = 1.0s.
	task.wait(1.0)
end
print(("pairs sent: %d/%d, SelectTile calls: %d"):format(#tilePairs, #tilePairs, sentSelects))

fire("RevealAll")
task.wait(1.0)
fire("Finish")
print("Finish sent; waiting for rewards")
task.wait(3.0)

printDiff("after Finish", beforeFinish, statsSnapshot())
print("total reward packs seen:", #rewardPacks)

if packConnection then
	packConnection:Disconnect()
end
mmConnection:Disconnect()

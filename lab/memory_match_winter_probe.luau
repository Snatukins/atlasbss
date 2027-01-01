--!nocheck
-- Test I: use the untouched Winter Memory Match (cost 0, off cooldown) as a
-- validation token for raw games, to check whether validation is per-GameType
-- or player-wide, and whether double Finish double-pays.
-- No ToyEvent is fired for machines on cooldown.
-- ALT ONLY: raw MemoryMatchEvent/ToyEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local ToyEvent = EventsFolder:WaitForChild("ToyEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Winter Memory Match"
local MAX_PAIRS = 8
local currentLabel = "init"
local watchAlerts = false
local roundAlerts = {}
local rewardPacks = {}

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
	print("local Memory Match board open; aborting without touching it.")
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
		task.wait(0.02)
	end
	return predicate()
end

local revealed = {}
local revealCount = 0
local mmConnection = MemoryMatchEvent.OnClientEvent:Connect(function(packet)
	if type(packet) ~= "table" or packet.Action ~= "RevealTile" then
		return
	end
	if revealed[packet.TileIndex] == nil then
		revealCount += 1
	end
	revealed[packet.TileIndex] = packet.TileType
end)

local packConnection = nil
local packEvent = EventsFolder:WaitForChild("ServerItemPackEvent", 5)
if packEvent then
	packConnection = packEvent.OnClientEvent:Connect(function(action, pack)
		if type(pack) ~= "table" then
			return
		end
		local category = pack.C or pack.Category
		if category == "Pollen" or category == "Honey" then
			return
		end
		local source = pack.S or pack.Source
		local packType = pack.T or pack.Type
		local amount = pack.A or pack.Amount
		table.insert(rewardPacks, {
			label = currentLabel,
			category = category,
			packType = packType,
			amount = amount,
			source = source,
		})
		print(("PACK[%s]: %s %s/%s x%s source=%s"):format(
			currentLabel,
			tostring(action),
			tostring(category),
			tostring(packType),
			tostring(amount),
			tostring(source)
		))
	end)
end

local alertConnection = nil
local alertEvent = EventsFolder:WaitForChild("ReceiveAlert", 5)
if alertEvent then
	alertConnection = alertEvent.OnClientEvent:Connect(function(message)
		if watchAlerts then
			local text = tostring(message)
			table.insert(roundAlerts, text)
			print(("ALERT[%s]: %s"):format(currentLabel, text))
		end
	end)
end

local function getStats()
	local ok, stats = pcall(function()
		return require(ReplicatedStorage.ClientStatCache):Get()
	end)
	if not ok or type(stats) ~= "table" then
		return nil
	end
	return stats
end

local function snapshot()
	local stats = getStats()
	if not stats then
		return nil
	end
	local eggs = {}
	if type(stats.Eggs) == "table" then
		for key, value in pairs(stats.Eggs) do
			eggs[key] = value
		end
	end
	local toyTimes = {}
	if type(stats.ToyTimes) == "table" then
		for key, value in pairs(stats.ToyTimes) do
			toyTimes[key] = value
		end
	end
	return {
		Honey = stats.Honey,
		Eggs = eggs,
		ToyTimes = toyTimes,
		packCount = #rewardPacks,
	}
end

local function printSnapshotDiff(label, before, after)
	if not before or not after then
		print(label, "snapshot unavailable")
		return
	end
	if before.Honey ~= after.Honey then
		print(("DIFF[%s] Honey: %s -> %s"):format(label, tostring(before.Honey), tostring(after.Honey)))
	end
	for key, value in pairs(after.Eggs) do
		local old = before.Eggs[key] or 0
		if old ~= value then
			print(("DIFF[%s] Egg %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
		end
	end
	for key, value in pairs(before.Eggs) do
		if after.Eggs[key] == nil then
			print(("DIFF[%s] Egg %s removed (was %s)"):format(label, tostring(key), tostring(value)))
		end
	end
	for key, value in pairs(after.ToyTimes) do
		local old = before.ToyTimes[key]
		if old ~= value then
			print(("DIFF[%s] ToyTime %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
		end
	end
	print(("[%s] new packs: %d"):format(label, (after.packCount or 0) - (before.packCount or 0)))
end

local function resetBoard()
	table.clear(revealed)
	revealCount = 0
end

local function firstHidden(numTiles)
	for index = 1, numTiles do
		if revealed[index] == nil then
			return index
		end
	end
	return nil
end

local function findKnownPair(numTiles, matched)
	local seen = {}
	for index = 1, numTiles do
		local tileType = revealed[index]
		if tileType and not matched[index] then
			local other = seen[tileType]
			if other then
				return other, index
			end
			seen[tileType] = index
		end
	end
	return nil
end

local function findKnownMatch(numTiles, matched, tileType, exclude)
	for index = 1, numTiles do
		if index ~= exclude and not matched[index] and revealed[index] == tileType then
			return index
		end
	end
	return nil
end

local function playRawRound(label, gameType, finishCount)
	currentLabel = label
	roundAlerts = {}
	local typeInfo = GameTypes[gameType]
	if not typeInfo then
		print(("ROUND %s unknown GameType %s"):format(label, tostring(gameType)))
		return false
	end
	local numTiles = typeInfo.NumRows * typeInfo.NumCols
	resetBoard()
	local matched = {}
	local matchedCount = 0
	local before = snapshot()
	print(("ROUND %s start GameType=%s finishCount=%d"):format(label, gameType, finishCount or 1))

	fire("Start", { GameType = gameType })
	task.wait(0.75)

	local boardOpened = false
	for pairIndex = 1, MAX_PAIRS do
		if matchedCount > 0 and pairIndex > typeInfo.Chances then
			break
		end
		local firstIndex, secondIndex, firstType, secondType

		local knownA, knownB = findKnownPair(numTiles, matched)
		if knownA then
			firstIndex, secondIndex = knownA, knownB
			firstType, secondType = revealed[knownA], revealed[knownB]
			fire("SelectTile", { TileIndex = firstIndex })
			task.wait(0.12)
			fire("SelectTile", { TileIndex = secondIndex })
			task.wait(0.12)
			boardOpened = true
		else
			firstIndex = firstHidden(numTiles)
			if not firstIndex then
				break
			end
			fire("SelectTile", { TileIndex = firstIndex })
			if not waitFor(function()
				return revealed[firstIndex] ~= nil
			end, 1.3) then
				print(("ROUND %s first pick %d no response"):format(label, firstIndex))
				break
			end
			boardOpened = true
			task.wait(0.10)
			firstType = revealed[firstIndex]

			secondIndex = findKnownMatch(numTiles, matched, firstType, firstIndex)
			if secondIndex then
				secondType = revealed[secondIndex]
				fire("SelectTile", { TileIndex = secondIndex })
				task.wait(0.15)
			else
				secondIndex = firstHidden(numTiles)
				if not secondIndex then
					break
				end
				fire("SelectTile", { TileIndex = secondIndex })
				if not waitFor(function()
					return revealed[secondIndex] ~= nil
				end, 1.3) then
					print(("ROUND %s second pick %d no response"):format(label, secondIndex))
					break
				end
				task.wait(0.10)
				secondType = revealed[secondIndex]
			end
		end

		local isMatch = firstType ~= nil and firstType == secondType
		if isMatch and not matched[firstIndex] and not matched[secondIndex] then
			matched[firstIndex] = true
			matched[secondIndex] = true
			matchedCount += 1
		end
		print(("ROUND %s P%d (%d,%d)=%s/%s %s total=%d"):format(
			label,
			pairIndex,
			firstIndex,
			secondIndex,
			tostring(firstType),
			tostring(secondType),
			isMatch and "MATCH" or "miss",
			matchedCount
		))
		task.wait(isMatch and 0.85 or 0.60)
	end

	if not boardOpened then
		print(("ROUND %s no board responses"):format(label))
		fire("Finish")
		task.wait(0.3)
		return false
	end
	print(("ROUND %s pairs done matched=%d reveals=%d"):format(label, matchedCount, revealCount))

	fire("RevealAll")
	waitFor(function()
		return revealCount >= numTiles
	end, 1.8)
	task.wait(1.3)
	watchAlerts = true
	local count = finishCount or 1
	for i = 1, count do
		fire("Finish")
	end
	task.wait(3.0)
	watchAlerts = false

	local after = snapshot()
	printSnapshotDiff(label, before, after)
	local newPacks = 0
	for _, pack in ipairs(rewardPacks) do
		if pack.label == label then
			newPacks += 1
		end
	end
	local gotReward = newPacks > 0 or #roundAlerts > 0
	print(("ROUND %s done matched=%d reward=%s alerts=%d packs=%d"):format(
		label,
		matchedCount,
		tostring(gotReward),
		#roundAlerts,
		newPacks
	))
	return gotReward
end

local beforeToy = snapshot()
if beforeToy then
	print(("winter_ready ToyTime=%s Snowflake=%s Honey=%s"):format(
		tostring(beforeToy.ToyTimes[MACHINE_NAME]),
		tostring(beforeToy.Eggs.Snowflake),
		tostring(beforeToy.Honey)
	))
end

print("firing raw ToyEvent for", MACHINE_NAME)
ToyEvent:FireServer(MACHINE_NAME)
task.wait(1.0)

local afterToy = snapshot()
printSnapshotDiff("winter_toyevent", beforeToy, afterToy)
local winterAccepted = beforeToy ~= nil
	and afterToy ~= nil
	and (beforeToy.ToyTimes[MACHINE_NAME] ~= afterToy.ToyTimes[MACHINE_NAME]
		or (beforeToy.Eggs.Snowflake or 0) ~= (afterToy.Eggs.Snowflake or 0))

if not winterAccepted then
	print("Winter ToyEvent not accepted; aborting before touching other machines.")
else
	print("Winter ToyEvent accepted; testing cross-type validation")
	playRawRound("basic_after_winter_double", "Basic", 2)
	playRawRound("basic_second", "Basic", 1)
	playRawRound("winter_double_finish", "Winter", 2)
end

if packConnection then
	packConnection:Disconnect()
end
if alertConnection then
	alertConnection:Disconnect()
end
mmConnection:Disconnect()
print("probe done")

--!nocheck
-- Test H: cooldown bypass probes.
-- 1) Does the validated state persist for raw games (BadgeGuild)?
-- 2) Do free/internal GameTypes (SunBear, SpiritBear, Ticket) pay without ToyEvent?
-- 3) Does ToyEvent refresh/fire after a raw Basic board/match while Basic is on cooldown?
-- No ToyEvent is fired on machines that are off cooldown.
-- ALT ONLY: raw MemoryMatchEvent/ToyEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local ToyEvent = EventsFolder:WaitForChild("ToyEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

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
		table.insert(rewardPacks, category)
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

local function eggsSnapshot()
	local stats = getStats()
	if not stats or type(stats.Eggs) ~= "table" then
		return nil
	end
	local eggs = {}
	for key, value in pairs(stats.Eggs) do
		eggs[key] = value
	end
	return eggs
end

local function printEggChanges(label, before, after)
	if not before or not after then
		print(label, "egg snapshot unavailable")
		return false
	end
	local changed = false
	for key, value in pairs(after) do
		local old = before[key] or 0
		if old ~= value then
			print(("REWARD[%s] Egg %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
			changed = true
		end
	end
	for key, value in pairs(before) do
		if after[key] == nil then
			print(("REWARD[%s] Egg %s removed (was %s)"):format(label, tostring(key), tostring(value)))
			changed = true
		end
	end
	return changed
end

local function toyState(toyName)
	local stats = getStats()
	if not stats or type(stats.ToyTimes) ~= "table" then
		return nil
	end
	return stats.ToyTimes[toyName], stats.Honey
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

local function playRawRound(label, gameType, toyAfterMatch)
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
	local beforeEggs = eggsSnapshot()
	print(("ROUND %s start GameType=%s"):format(label, gameType))

	fire("Start", { GameType = gameType })
	task.wait(0.75)

	local boardOpened = false
	for pairIndex = 1, MAX_PAIRS do
		if matchedCount > 0 and pairIndex > typeInfo.Chances then
			break
		end
		local firstIndex = nil
		local secondIndex = nil
		local firstType = nil
		local secondType = nil

		local knownA, knownB = findKnownPair(numTiles, matched)
		if knownA then
			firstIndex = knownA
			secondIndex = knownB
			firstType = revealed[knownA]
			secondType = revealed[knownB]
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

	local toyChanged = nil
	local toyAccepted = false
	if toyAfterMatch then
		local machineName = toyAfterMatch
		local beforeTime, beforeHoney = toyState(machineName)
		print(("ROUND %s firing ToyEvent(%s) after match on cooldown: time=%s honey=%s"):format(
			label,
			machineName,
			tostring(beforeTime),
			tostring(beforeHoney)
		))
		ToyEvent:FireServer(machineName)
		task.wait(1.0)
		local afterTime, afterHoney = toyState(machineName)
		toyChanged = afterTime
		toyAccepted = beforeTime ~= nil and afterTime ~= nil and afterTime > beforeTime
		print(("ROUND %s ToyEvent after match: time %s -> %s honey %s -> %s accepted=%s"):format(
			label,
			tostring(beforeTime),
			tostring(afterTime),
			tostring(beforeHoney),
			tostring(afterHoney),
			tostring(toyAccepted)
		))
	end

	fire("RevealAll")
	waitFor(function()
		return revealCount >= numTiles
	end, 1.8)
	watchAlerts = true
	fire("Finish")
	task.wait(2.5)
	watchAlerts = false

	local eggChanged = printEggChanges(label, beforeEggs, eggsSnapshot())
	local gotReward = eggChanged or #roundAlerts > 0
	print(("ROUND %s done matched=%d reward=%s alerts=%d packsTotal=%d toyAccepted=%s"):format(
		label,
		matchedCount,
		tostring(gotReward),
		#roundAlerts,
		#rewardPacks,
		tostring(toyAccepted)
	))
	return gotReward
end

local tests = {
	{ "persist_mega", "BadgeGuild", nil },
	{ "sunbear", "SunBear", nil },
	{ "spiritbear", "SpiritBear", nil },
	{ "ticket", "Ticket", nil },
	{ "toy_after_match_basic", "Basic", "Memory Match" },
}

for _, test in ipairs(tests) do
	local rewarded = playRawRound(test[1], test[2], test[3])
	if rewarded then
		print("SUCCESS:", test[1])
		break
	end
	task.wait(0.3)
end

print("probe done; reward packs seen:", #rewardPacks)
if packConnection then
	packConnection:Disconnect()
end
if alertConnection then
	alertConnection:Disconnect()
end
mmConnection:Disconnect()

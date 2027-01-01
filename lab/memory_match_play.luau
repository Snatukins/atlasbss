--!nocheck
-- Test E: exact client-order Memory Match game without the GUI.
-- Raw Start -> 3 chances (6 selections, reusing revealed cards to force a match)
-- -> RevealAll -> Finish. No ToyEvent, no GUI, no movement.
-- ALT ONLY: raw MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Memory Match"
local GAME_TYPE = "Basic"
local MAX_GAMES = 8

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
		task.wait(0.03)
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

local rewardPacks = {}
local packEvent = EventsFolder:WaitForChild("ServerItemPackEvent", 5)
local packConnection = nil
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

local alerts = {}
local alertConnection = nil
local alertEvent = EventsFolder:WaitForChild("ReceiveAlert", 5)
if alertEvent then
	alertConnection = alertEvent.OnClientEvent:Connect(function(message, a, b, c)
		table.insert(alerts, tostring(message))
		local text = tostring(message)
		if text:find("luck") or text:find("Memory") or text:find("match") then
			print(("ALERT: %s"):format(text))
		end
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
		alertCount = #alerts,
	}
end

local function printDiff(label, before, after)
	if not before or not after then
		print(label, "stat snapshot unavailable")
		return false
	end
	local changed = false
	for key, value in pairs(after.Eggs) do
		local old = before.Eggs[key] or 0
		if old ~= value then
			print(("REWARD %s Egg %s: %s -> %s"):format(label, tostring(key), tostring(old), tostring(value)))
			changed = true
		end
	end
	for key, value in pairs(before.Eggs) do
		if after.Eggs[key] == nil then
			print(("REWARD %s Egg %s removed"):format(label, tostring(key)))
			changed = true
		end
	end
	if before.Honey ~= after.Honey then
		print(("CHANGE %s Honey: %s -> %s"):format(label, tostring(before.Honey), tostring(after.Honey)))
		changed = true
	end
	local newPacks = (after.packCount or 0) - (before.packCount or 0)
	if newPacks > 0 then
		changed = true
	end
	local newAlerts = (after.alertCount or 0) - (before.alertCount or 0)
	if newAlerts > 0 then
		print(("%s new alerts: %d"):format(label, newAlerts))
	end
	return changed
end

local function resetBoard()
	table.clear(revealed)
	revealCount = 0
end

local function nextUnrevealed()
	for index = 1, numTiles do
		if revealed[index] == nil then
			return index
		end
	end
	return nil
end

local function findKnownMatch(tileType, matched, picked)
	for index = 1, numTiles do
		if not matched[index] and not picked[index] and revealed[index] == tileType then
			return index
		end
	end
	return nil
end

local function playGame(gameNumber)
	resetBoard()
	local matched = {}
	local matchedCount = 0
	local before = statsSnapshot()
	local cooldown = (before and before.ToyTime) and math.max(0, before.ToyTime - workspace:GetServerTimeNow()) or -1
	print(("G%d start cooldown=%.0fs"):format(gameNumber, cooldown))

	fire("Start", { GameType = GAME_TYPE })
	task.wait(0.75)

	for chance = 1, typeInfo.Chances do
		local picked = {}
		local firstIndex = nextUnrevealed()
		if not firstIndex then
			break
		end
		picked[firstIndex] = true
		fire("SelectTile", { TileIndex = firstIndex })
		waitFor(function()
			return revealed[firstIndex] ~= nil
		end, 1.5)
		task.wait(0.12)

		local firstType = revealed[firstIndex]
		if firstType == nil then
			print(("G%d chance%d first pick %d got no tile"):format(gameNumber, chance, firstIndex))
			break
		end

		local secondIndex = findKnownMatch(firstType, matched, picked)
		local secondKnown = secondIndex ~= nil
		if not secondIndex then
			secondIndex = nextUnrevealed()
		end
		if not secondIndex then
			break
		end
		picked[secondIndex] = true

		local secondType = revealed[secondIndex]
		if not secondKnown then
			fire("SelectTile", { TileIndex = secondIndex })
			waitFor(function()
				return revealed[secondIndex] ~= nil
			end, 1.5)
			secondType = revealed[secondIndex]
		else
			fire("SelectTile", { TileIndex = secondIndex })
			task.wait(0.05)
		end

		local isMatch = firstType ~= nil and firstType == secondType
		if isMatch then
			matched[firstIndex] = true
			matched[secondIndex] = true
			matchedCount += 1
		end
		print(("G%d chance%d (%d,%d)=%s/%s %s"):format(
			gameNumber,
			chance,
			firstIndex,
			secondIndex,
			tostring(firstType),
			tostring(secondType),
			isMatch and "MATCH" or "miss"
		))

		-- Client resolve timing: 0.2s then 0.8s on match, 0.5s on miss.
		task.wait(isMatch and 0.95 or 0.65)
		if revealed[secondIndex] == nil and not secondKnown then
			print(("G%d chance%d second pick %d got no tile"):format(gameNumber, chance, secondIndex))
		end
	end

	-- Client Finish(): RevealAll, wait for full board, then Finish.
	fire("RevealAll")
	waitFor(function()
		return revealCount >= numTiles
	end, 2.0)
	task.wait(1.0)
	fire("Finish")
	task.wait(2.5)

	local after = statsSnapshot()
	local gotReward = printDiff(("G%d"):format(gameNumber), before, after)
	local newPacks = (after and before) and ((after.packCount or 0) - (before.packCount or 0)) or 0
	local newAlerts = (after and before) and ((after.alertCount or 0) - (before.alertCount or 0)) or 0
	print(("G%d done matches=%d reveals=%d packs=%d alerts=%d reward=%s"):format(
		gameNumber,
		matchedCount,
		revealCount,
		newPacks,
		newAlerts,
		tostring(gotReward)
	))
	return gotReward, matchedCount
end

local anyMatch = false
for gameNumber = 1, MAX_GAMES do
	local rewarded, matches = playGame(gameNumber)
	if matches > 0 then
		anyMatch = true
	end
	if rewarded then
		print("SUCCESS: payout observed on raw game", gameNumber)
		break
	end
	if anyMatch and gameNumber >= 3 then
		-- Stop after a few completed matched games if still nothing.
		break
	end
end

print("probe done; total reward packs:", #rewardPacks, "alerts:", #alerts)
if packConnection then
	packConnection:Disconnect()
end
if alertConnection then
	alertConnection:Disconnect()
end
mmConnection:Disconnect()

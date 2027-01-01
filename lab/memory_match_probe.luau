--!nocheck
-- Hardened headless Memory Match bypass for the Basic "Memory Match" machine.
--
-- Flow (all through ReplicatedStorage.Events.MemoryMatchEvent):
--   1. clear any stale raw board
--   2. raw Start (no ToyEvent, no machine cooldown, no GUI)
--   3. RevealAll to read the hidden board
--   4. SelectTile known pairs, rarest first
--   5. RevealAll + Finish to settle the raw server board
--
-- No GUI, no character movement, no local timer edits, no ToyEvent.
-- Aborts without firing if a local/Atlas Memory Match board is already open.
-- ALT ONLY: raw MemoryMatchEvent traffic can be flagged.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local EventsFolder = ReplicatedStorage.Events
local MemoryMatchEvent = EventsFolder:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)
local GameTypes = require(ReplicatedStorage.MemoryMatchGameTypes)

local MACHINE_NAME = "Memory Match"
local START_SETTLE = 0.75
local REVEAL_WAIT = 2.5
local SELECT_DELAY = 0.18
local PAIR_DELAY = 0.3
local CLEANUP_DELAY = 0.3
local REWARD_WAIT = 2.0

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

local function getMachineInfo(name)
	local toys = workspace:FindFirstChild("Toys")
	local model = toys and toys:FindFirstChild(name)
	if not model then
		return nil, nil
	end

	local gameType = model:FindFirstChild("GameType")
	local cooldown = model:FindFirstChild("Cooldown")
	return gameType and gameType.Value or nil, cooldown and cooldown.Value or nil
end

local function fire(action, payload)
	payload = payload or {}
	payload.Action = action
	MemoryMatchEvent:FireServer(payload)
end

if getActiveBoard() then
	print("Memory Match board already open locally; aborting without touching it.")
	return
end

local gameType, cooldown = getMachineInfo(MACHINE_NAME)
gameType = gameType or "Basic"

local typeInfo = GameTypes[gameType]
if not typeInfo then
	warn("unknown Memory Match GameType: " .. tostring(gameType))
	return
end
local numTiles = typeInfo.NumRows * typeInfo.NumCols

local cacheOk, cache = pcall(function()
	return require(ReplicatedStorage.ClientStatCache):Get()
end)
local toyTimes = cacheOk and type(cache) == "table" and cache.ToyTimes or nil
local lastUsed = toyTimes and toyTimes[MACHINE_NAME] or nil
local remaining = nil
if cooldown and lastUsed then
	remaining = math.max(0, cooldown - (workspace:GetServerTimeNow() - lastUsed))
end

print(
	("bypassing %s (%s): local cooldown left=%s, tiles=%d"):format(
		MACHINE_NAME,
		tostring(gameType),
		remaining and ("%ds"):format(math.floor(remaining)) or "unknown",
		numTiles
	)
)

-- Clear any stale raw board from a previous run before attaching the listener.
fire("RevealAll")
task.wait(CLEANUP_DELAY)
fire("Finish")
task.wait(CLEANUP_DELAY)

local function describe(value)
	if type(value) == "string" or type(value) == "number" or type(value) == "boolean" then
		return tostring(value)
	end
	local ok, encoded = pcall(HttpService.JSONEncode, HttpService, value)
	if ok then
		return encoded
	end
	return type(value)
end

local function decodePack(pack)
	if type(pack) ~= "table" then
		return describe(pack)
	end
	local category = pack.C or pack.Category
	local packType = pack.T or pack.Type
	local amount = pack.A or pack.Amount
	local source = pack.S or pack.Source
	return ("%s/%s x%s (source=%s)"):format(
		tostring(category),
		tostring(packType),
		tostring(amount),
		tostring(source)
	)
end

local rewardPackets = {}
local rewardConnections = {}

local function listenRemote(name, handler)
	local remote = EventsFolder:WaitForChild(name, 5)
	if not remote then
		print(("reward listener: %s missing"):format(name))
		return
	end
	table.insert(rewardConnections, remote.OnClientEvent:Connect(handler))
end

listenRemote("ServerItemPackEvent", function(action, pack)
	local category = type(pack) == "table" and (pack.C or pack.Category) or nil
	local source = type(pack) == "table" and (pack.S or pack.Source) or nil
	-- Skip passive Atlas farming pollen/honey packets so alerts stay readable.
	if source == nil and (category == "Pollen" or category == "Honey") then
		return
	end
	table.insert(rewardPackets, { action = action, pack = pack })
	print(("reward pack: %s %s"):format(tostring(action), decodePack(pack)))
end)

listenRemote("ReceiveAlert", function(...)
	local args = { ... }
	local parts = {}
	for i = 1, select("#", ...) do
		parts[i] = describe(args[i])
	end
	print("alert:", table.concat(parts, " | "))
end)

local function disconnectRewardListeners()
	for _, conn in ipairs(rewardConnections) do
		conn:Disconnect()
	end
	table.clear(rewardConnections)
end

local function snapshotStats()
	local stats = require(ReplicatedStorage.ClientStatCache):Get()
	if type(stats) ~= "table" then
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
		TotalHoney = stats.Totals and stats.Totals.Honey,
		Eggs = eggs,
	}
end

local statsBefore = snapshotStats()

local seen = {}
local seenCount = 0
local revealPackets = 0

local function onPacket(packet)
	if type(packet) ~= "table" then
		return
	end

	if packet.Action == "RevealTile" then
		revealPackets += 1
		if seen[packet.TileIndex] == nil then
			seenCount += 1
		end
		seen[packet.TileIndex] = packet.TileType
		print(("RevealTile %s -> %s"):format(tostring(packet.TileIndex), tostring(packet.TileType)))
	else
		print("event", tostring(packet.Action))
	end
end

local function waitUntil(predicate, timeout)
	local deadline = os.clock() + timeout
	while not predicate() and os.clock() < deadline do
		task.wait(0.05)
	end
	return predicate()
end

local connection = MemoryMatchEvent.OnClientEvent:Connect(onPacket)

local function cleanupAndDisconnect()
	if connection then
		connection:Disconnect()
		connection = nil
	end
	fire("RevealAll")
	task.wait(CLEANUP_DELAY)
	fire("Finish")
	task.wait(CLEANUP_DELAY)
end

-- Raw Start: no ToyEvent, no machine cooldown check, no Honey deduction expected.
fire("Start", { GameType = gameType })
task.wait(START_SETTLE)

-- Try a direct RevealAll first; fall back to the proven SelectTile(1) -> RevealAll path.
fire("RevealAll")
waitUntil(function()
	return seenCount >= numTiles
end, REVEAL_WAIT)

local pendingIndex = nil
if seenCount < numTiles then
	print(("direct RevealAll returned %d/%d; retrying through SelectTile(1)"):format(seenCount, numTiles))

	local mark = revealPackets
	fire("SelectTile", { TileIndex = 1 })
	if not waitUntil(function()
		return revealPackets > mark
	end, 1.5) then
		print("server rejected raw Start/SelectTile; no bypass")
		cleanupAndDisconnect()
		disconnectRewardListeners()
		return
	end

	pendingIndex = 1
	fire("RevealAll")
	waitUntil(function()
		return seenCount >= numTiles
	end, REVEAL_WAIT)
end

if seenCount < numTiles then
	print(("incomplete board after RevealAll (%d/%d); aborting"):format(seenCount, numTiles))
	cleanupAndDisconnect()
	disconnectRewardListeners()
	return
end

print(("full board: %d/%d tiles"):format(seenCount, numTiles))

-- Group tiles into tilePairs (do not shadow the global pairs function).
local firstByType = {}
local tilePairs = {}
for index = 1, numTiles do
	local tileType = seen[index]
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

if #tilePairs * 2 ~= numTiles then
	print(("could not pair full board (%d pairs for %d tiles); aborting"):format(#tilePairs, numTiles))
	cleanupAndDisconnect()
	disconnectRewardListeners()
	return
end

-- Prefer rarer prizes first because the server caps the number of selections.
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

-- If tile 1 is still the pending first pick, its pair must be completed first.
if pendingIndex then
	for i, pair in ipairs(tilePairs) do
		if pair[1] == pendingIndex or pair[2] == pendingIndex then
			if i > 1 then
				table.remove(tilePairs, i)
				table.insert(tilePairs, 1, pair)
			end
			break
		end
	end
end

local pairParts = {}
for i, pair in ipairs(tilePairs) do
	pairParts[i] = ("(%d,%d)=%s"):format(pair[1], pair[2], pair[3])
end
print("pairs:", table.concat(pairParts, " "))

-- After RevealAll the server already has every tile marked revealed and may not
-- send another RevealTile for SelectTile. Send pairs on fixed pacing instead of
-- waiting for a response packet.
local sentSelects = 0
local sentPairs = 0

for _, pair in ipairs(tilePairs) do
	for _, index in ipairs({ pair[1], pair[2] }) do
		if index ~= pendingIndex then
			fire("SelectTile", { TileIndex = index })
			sentSelects += 1
			task.wait(SELECT_DELAY)
		end
	end

	pendingIndex = nil
	sentPairs += 1
	task.wait(PAIR_DELAY)
end

print(("pairs sent: %d/%d, SelectTile calls sent: %d"):format(sentPairs, #tilePairs, sentSelects))

-- Give the server time to resolve the final pair before Finish.
task.wait(0.5)
cleanupAndDisconnect()
print("raw board finished; waiting for reward packets")

task.wait(REWARD_WAIT)

local statsAfter = snapshotStats()
if statsBefore and statsAfter then
	local changed = false

	if statsBefore.Honey ~= statsAfter.Honey then
		print(("Honey: %s -> %s"):format(tostring(statsBefore.Honey), tostring(statsAfter.Honey)))
		changed = true
	end
	if statsBefore.TotalHoney ~= statsAfter.TotalHoney then
		print(("Totals.Honey: %s -> %s"):format(tostring(statsBefore.TotalHoney), tostring(statsAfter.TotalHoney)))
		changed = true
	end
	for key, value in pairs(statsAfter.Eggs) do
		local old = statsBefore.Eggs[key] or 0
		if old ~= value then
			print(("Egg %s: %s -> %s"):format(tostring(key), tostring(old), tostring(value)))
			changed = true
		end
	end
	for key, value in pairs(statsBefore.Eggs) do
		if statsAfter.Eggs[key] == nil then
			print(("Egg %s removed (was %s)"):format(tostring(key), tostring(value)))
			changed = true
		end
	end

	if not changed then
		print("no Honey/Egg stat changes")
	end
else
	print("stat snapshot unavailable")
end

print(("reward packets received: %d"):format(#rewardPackets))
disconnectRewardListeners()

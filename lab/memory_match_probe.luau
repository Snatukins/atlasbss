--!nocheck
-- Standalone executor probe. Not part of the Atlas build.
--
-- Safe while AtlasBSS is farming:
--   * never opens the Memory Match GUI, never moves the character,
--     never edits Atlas config/tasks, never clears local timers
--   * if a board is already open: probes that board
--   * if no board is open: attempts a headless raw Start / ToyEvent sequence
--     to test whether the server actually enforces the machine cooldown
--
-- ALT ONLY: raw events can start or desync a server-side Memory Match board.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local MemoryMatchEvent = ReplicatedStorage.Events:WaitForChild("MemoryMatchEvent")
local ToyEvent = ReplicatedStorage.Events:WaitForChild("ToyEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)

local TEST_MACHINE = "Memory Match" -- Basic, cheapest if the server accepts it
local SETTLE_SECONDS = 0.75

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

local seen = {}
local seenCount = 0
local packets = {}

local function onPacket(packet)
	if type(packet) ~= "table" then
		return
	end

	table.insert(packets, packet)

	if packet.Action == "RevealTile" then
		if seen[packet.TileIndex] == nil then
			seenCount += 1
		end
		seen[packet.TileIndex] = packet.TileType
		print(("RevealTile %s -> %s"):format(tostring(packet.TileIndex), tostring(packet.TileType)))
	else
		print("event", tostring(packet.Action))
	end
end

local function printBoard()
	if seenCount == 0 then
		return
	end

	local indices = {}
	for index in pairs(seen) do
		table.insert(indices, index)
	end
	table.sort(indices)

	local parts = {}
	for _, index in ipairs(indices) do
		table.insert(parts, ("%d=%s"):format(index, tostring(seen[index])))
	end
	print("board:", table.concat(parts, ", "))
end

local function probeOpenBoard(active)
	local numTiles = active.NumTiles or (active.NumRows * active.NumCols)
	print(
		("probing open %s board: %d tiles"):format(
			tostring(active.GameType and active.GameType.Name or "unknown"),
			numTiles
		)
	)

	-- Probe 1: fire SelectTile for every index without respecting WaitingForResponse.
	for index = 1, numTiles do
		if not getActiveBoard() then
			break
		end

		MemoryMatchEvent:FireServer({ Action = "SelectTile", TileIndex = index })
		task.wait(0.05)
	end

	task.wait(SETTLE_SECONDS)
	print(("after SelectTile flood: %d/%d tiles revealed"):format(seenCount, numTiles))

	-- Probe 2: ask the server to reveal all while the board is still live.
	if getActiveBoard() then
		MemoryMatchEvent:FireServer({ Action = "RevealAll" })
		task.wait(1)
	end
	print(("after RevealAll: %d/%d tiles revealed"):format(seenCount, numTiles))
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

local active = getActiveBoard()
if active then
	local connection = MemoryMatchEvent.OnClientEvent:Connect(onPacket)

	-- Let the server register the Start action before sending raw probes.
	task.wait(SETTLE_SECONDS)
	active = getActiveBoard()
	if active then
		probeOpenBoard(active)
	end

	print(("captured %d packets"):format(#packets))
	printBoard()
	connection:Disconnect()
	return
end

-- Headless cooldown test: no GUI, no local timer edits, no ToyEvent until phase 2.
local gameType, cooldown = getMachineInfo(TEST_MACHINE)
gameType = gameType or "Basic"

local ok, cache = pcall(function()
	return require(ReplicatedStorage.ClientStatCache):Get()
end)
local toyTimes = ok and type(cache) == "table" and cache.ToyTimes or nil
local lastUsed = toyTimes and toyTimes[TEST_MACHINE] or nil
local remaining = nil
if cooldown and lastUsed then
	remaining = math.max(0, cooldown - (workspace:GetServerTimeNow() - lastUsed))
end
print(
	("no open board; headless test on %s (GameType=%s, local cooldown left=%s)"):format(
		TEST_MACHINE,
		tostring(gameType),
		remaining and ("%ds"):format(math.floor(remaining)) or "unknown"
	)
)

-- Close any stale raw board left by an earlier headless run.
MemoryMatchEvent:FireServer({ Action = "RevealAll" })
task.wait(0.5)
MemoryMatchEvent:FireServer({ Action = "Finish" })
task.wait(0.5)

local connection = MemoryMatchEvent.OnClientEvent:Connect(onPacket)

-- Phase 1: raw Start + SelectTile with no ToyEvent and no Honey spend expected.
MemoryMatchEvent:FireServer({ Action = "Start", GameType = gameType })
task.wait(SETTLE_SECONDS)
MemoryMatchEvent:FireServer({ Action = "SelectTile", TileIndex = 1 })
task.wait(SETTLE_SECONDS)
print(("phase 1 (raw Start, no ToyEvent): %d RevealTile packets"):format(seenCount))

if seenCount == 0 then
	-- Phase 2: mimic the real client order Start -> ToyEvent -> SelectTile.
	MemoryMatchEvent:FireServer({ Action = "Start", GameType = gameType })
	task.wait(0.25)
	ToyEvent:FireServer(TEST_MACHINE)
	task.wait(1)
	MemoryMatchEvent:FireServer({ Action = "SelectTile", TileIndex = 1 })
	task.wait(SETTLE_SECONDS)
	print(("phase 2 (raw Start + ToyEvent + SelectTile): %d RevealTile packets"):format(seenCount))
end

if seenCount > 0 then
	local Types = require(ReplicatedStorage.MemoryMatchGameTypes)
	local info = Types[gameType]
	local numTiles = if info then info.NumRows * info.NumCols else 16

	-- Ask for the full reveal before burning more SelectTile calls.
	MemoryMatchEvent:FireServer({ Action = "RevealAll" })
	task.wait(1)
	print(("after headless RevealAll: %d/%d tiles revealed"):format(seenCount, numTiles))

	if seenCount < numTiles then
		print("filling remaining tiles with SelectTile (skipping seen indices)")
		for index = 1, numTiles do
			if seen[index] == nil then
				MemoryMatchEvent:FireServer({ Action = "SelectTile", TileIndex = index })
				task.wait(0.05)
			end
		end

		task.wait(1)
		print(("after SelectTile fill: %d/%d tiles revealed"):format(seenCount, numTiles))
	end

	-- Finish the raw board so it does not stay open server-side.
	MemoryMatchEvent:FireServer({ Action = "RevealAll" })
	task.wait(0.5)
	MemoryMatchEvent:FireServer({ Action = "Finish" })
	task.wait(0.5)
end

print(("captured %d packets"):format(#packets))
printBoard()
connection:Disconnect()

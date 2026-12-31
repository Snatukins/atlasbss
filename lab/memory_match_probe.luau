--!nocheck
-- Standalone executor probe. Not part of the Atlas build.
--
-- Safe while AtlasBSS is farming:
--   * never opens a machine, never fires ToyEvent, never moves the character,
--     never edits Atlas config/tasks
--   * waits for an already-open Memory Match board, then probes it
--   * if no board opens before WAIT_SECONDS, exits without firing anything
--
-- ALT ONLY: once a board is open this fires raw MemoryMatchEvent calls and can
-- finish/desync that board. Main farming resumes after the board ends.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local MemoryMatchEvent = ReplicatedStorage.Events:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)

local WAIT_SECONDS = 120
local POLL_INTERVAL = 0.5
local SETTLE_SECONDS = 1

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
local connection = nil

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
	end
end

local function startListening()
	if connection then
		return
	end

	connection = MemoryMatchEvent.OnClientEvent:Connect(onPacket)
end

-- Passive wait: do not touch the game until a board is already open.
local active = getActiveBoard()
local deadline = os.clock() + WAIT_SECONDS

if not active then
	print(("waiting up to %ds for an open Memory Match board (Atlas keeps farming)..."):format(WAIT_SECONDS))
	while not active and os.clock() < deadline do
		task.wait(POLL_INTERVAL)
		active = getActiveBoard()
	end
end

if not active then
	print("No Memory Match board opened; nothing was fired.")
	return
end

startListening()

-- Let the server register the Start action before sending raw probes.
task.wait(SETTLE_SECONDS)
active = getActiveBoard()
if not active then
	print("Board closed before probe started; nothing was fired.")
	return
end

local numTiles = active.NumTiles or (active.NumRows * active.NumCols)
print(
	("probing %s board: %d tiles"):format(
		tostring(active.GameType and active.GameType.Name or "unknown"),
		numTiles
	)
)

-- Probe 1: fire SelectTile for every index without respecting WaitingForResponse.
for index = 1, numTiles do
	active = getActiveBoard()
	if not active then
		break
	end

	MemoryMatchEvent:FireServer({ Action = "SelectTile", TileIndex = index })
	task.wait(0.05)
end

task.wait(0.75)
print(("after SelectTile flood: %d/%d tiles revealed"):format(seenCount, numTiles))

-- Probe 2: ask the server to reveal all while the board is still live.
if getActiveBoard() then
	MemoryMatchEvent:FireServer({ Action = "RevealAll" })
	task.wait(1)
end
print(("after RevealAll: %d/%d tiles revealed"):format(seenCount, numTiles))

-- Print the full hidden board if anything leaked.
if seenCount > 0 then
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

print(("captured %d packets"):format(#packets))
if connection then
	connection:Disconnect()
end

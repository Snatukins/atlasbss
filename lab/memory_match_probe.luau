--!nocheck
-- Standalone executor probe. Not part of the Atlas build.
-- Run while a Memory Match board is open.
--
-- ALT ONLY: this fires raw MemoryMatchEvent calls and may finish/desync the current board.
-- It answers two questions:
--   1. Does the server accept SelectTile spam for every tile without WaitingForResponse?
--   2. Does an early RevealAll return the hidden board?
--
-- If the server is authoritative, expect at most the normal flips and 0 extra tiles leaked.
-- If it trusts the client, you will see RevealTile events for indices you never clicked.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local MemoryMatchEvent = ReplicatedStorage.Events:WaitForChild("MemoryMatchEvent")
local Manager = require(ReplicatedStorage.MemoryMatchManager)

local active = debug.getupvalue(Manager.SetActiveGame, 2)
if not active then
	warn("Open a Memory Match board first")
	return
end

if active.Finished then
	warn("That board is already finished")
	return
end

local numTiles = active.NumTiles or (active.NumRows * active.NumCols)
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

print(
	("probing %s board: %d tiles"):format(
		tostring(active.GameType and active.GameType.Name or "unknown"),
		numTiles
	)
)

local conn = MemoryMatchEvent.OnClientEvent:Connect(onPacket)

-- Probe 1: fire SelectTile for every index without respecting client-side WaitingForResponse.
for index = 1, numTiles do
	MemoryMatchEvent:FireServer({ Action = "SelectTile", TileIndex = index })
	task.wait(0.05)
end
task.wait(0.75)
print(("after SelectTile flood: %d/%d tiles revealed"):format(seenCount, numTiles))

-- Probe 2: ask the server to reveal all on the live board.
MemoryMatchEvent:FireServer({ Action = "RevealAll" })
task.wait(1)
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
conn:Disconnect()

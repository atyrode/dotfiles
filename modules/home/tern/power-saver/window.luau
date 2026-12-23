--!strict
-- Lightens Tern while the Mac runs on battery or on a charger too weak to feed
-- it, and brings the full look back on a proper one
-- (docs/tern-workspace.md#lighter-on-battery).

local POLL_MS = 15000
-- A plane or USB socket gives 5 to 15 W, the smallest charger Apple sells for a Mac 30 W.
local WEAK_WATTS = 30

-- Every window runs this file, and all of them set the same values. The Mac's
-- declared settings leave these two keys to it (../package.nix).
local FULL = { material = "Glass", frame_rate = "display" }
local LIGHT = { material = "Solid", frame_rate = "30" }

local light: boolean? = nil

--- Whether the Mac needs the light look; nil for a charger that does not report its power.
local function weak(report: string): boolean?
	if string.find(report, "No adapter attached", 1, true) then
		return true
	end
	local watts = tonumber(string.match(report, "Wattage = (%d+)W"))
	return if watts then watts < WEAK_WATTS else nil
end

local function check()
	-- First the next round: a failed one must not end them.
	tern.timer(POLL_MS, check)
	tern.process.run({ "pmset", "-g", "ac" }, { timeout_ms = 5000 }, function(result, cx)
		local now = weak(result.stdout)
		-- Only a change of power sets anything, so a look chosen by hand stays until then.
		if not cx or now == nil or now == light then
			return
		end
		light = now
		cx.settings:set_many(if now then LIGHT else FULL)
	end)
end
-- A timer rather than `window_start`, which does not run again after a reload.
tern.timer(0, check)

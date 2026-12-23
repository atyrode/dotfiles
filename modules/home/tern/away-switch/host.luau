--!strict
-- The button for the operator's away switch (docs/agent-tools.md#autopilot).
-- It sets the machine's state, which also ends every chat's own.
-- It runs where the session daemon runs, beside the file that OMP's
-- autopilot plugin and myParcelle's release timer read.

local POLL_MS = 2000

type State = { mode: string, pace: string?, text: string, detail: string, tone: string }

-- The release timer knows only the modes "away" and "available".
local STATES: { [string]: State } = {
	away = { mode = "away", text = "Away", detail = "agents go on without me", tone = "warn" },
	available = { mode = "available", text = "Available", detail = "agents ask me", tone = "ok" },
	fast = { mode = "available", pace = "fast", text = "Fast", detail = "quick rounds together", tone = "accent" },
	unknown = { mode = "", text = "Not set", detail = "agents ask me", tone = "muted" },
}

local CHOICES = { "away", "available", "fast" }

local function setting(name: string): string?
	local value = tern.getenv(name)
	return if value ~= "" then value else nil
end

local directory = (setting("XDG_STATE_HOME") or `{setting("HOME") or ""}/.local/state`) .. "/myparcelle/orchestration"

local function read(): string
	local ok, value = pcall(function(): any
		return tern.json.decode(tern.fs.read(directory .. "/presence.json", 4096))
	end)
	if not ok or type(value) ~= "table" then
		return "unknown"
	elseif value.mode == "available" then
		return if value.pace == "fast" then "fast" else "available"
	end
	return if value.mode == "away" then "away" else "unknown"
end

local current = read()

local function update()
	local state = read()
	if state ~= current then
		current = state
		tern.chrome.refresh()
	end
end

-- tern.fs.write truncates in place. Readers must see the old file or the new one.
local SAVE = [[
umask 077
mkdir -p "$1" && temporary=$(mktemp "$1/.presence-XXXXXXXX") || exit 1
cat >"$temporary" && mv -fT "$temporary" "$1/presence.json" && exit 0
rm -f "$temporary"
exit 1
]]

tern.chrome.widget("switch", {
	name = "Away switch",
	description = "How much autonomy agents have in every chat: away, available or fast",
	render = function()
		local state = STATES[current]
		local card = {}
		for _, id in CHOICES do
			local choice = STATES[id]
			table.insert(card, {
				id = id,
				label = choice.text,
				text = choice.detail .. (if id == current then " · now" else ""),
				tone = if id == current then choice.tone else nil,
				-- Also on the current one: it brings back a chat that has its own.
				actions = { { id = "set", label = "Set for all chats" } },
			})
		end
		return { text = state.text, tone = state.tone, card = card }
	end,
})

tern.on("widget_action", function(event, cx)
	local state = STATES[event.row]
	if event.widget ~= "switch" or not state then
		return
	end
	local content = tern.json.encode({
		mode = state.mode,
		pace = state.pace,
		since = os.date("!%Y-%m-%dT%H:%M:%S.000Z"),
	})
	tern.process.run({ "sh", "-c", SAVE, "sh", directory }, { stdin = content .. "\n", timeout_ms = 5000 }, function(result)
		update()
		if result.status ~= 0 then
			cx:toast("error", "The away switch could not be saved", result.stderr)
		end
	end)
end)

local function poll()
	-- First the next round: a failed update must not end them.
	tern.timer(POLL_MS, poll)
	update()
end
tern.timer(POLL_MS, poll)

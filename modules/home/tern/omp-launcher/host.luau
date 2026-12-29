--!strict
-- Tern wakes, restores, reopens and forks an omp chat with the program the chat
-- reported or was started with. When that is the bare Nix package, this runs the
-- installed `omp` instead: the launcher with the agents' Git identity, gh guard
-- and tools, at the current version. A new chat runs what was asked for.
-- docs/tern-workspace.md#restored-chats

-- Runs "$@". When "$1" is the bare package, however it is reached, the installed
-- omp takes the same arguments: the one on the PATH, else the user profile's
-- (the pane's PATH may be short). With neither, "$@" runs as Tern asked, so a
-- chat never fails to come back for want of the swap. Quoted into a command line
-- below: no single quotes.
local SWAP = [[p=$(readlink -f -- "$1") || p=$1; case $p in /nix/store/*-omp-[0-9]*/libexec/omp | /nix/store/*-omp-[0-9]*/bin/omp) for o in "$(command -v omp)" "/etc/profiles/per-user/$USER/bin/omp"; do if [ -x "$o" ]; then shift; exec "$o" "$@"; fi; done ;; esac; exec "$@"]]

local function session_flag(word: string?): boolean
	return word == "--restore" or word == "--resume" or word == "--fork"
end

tern.on("spawn", function(spec: SpawnSpec): SpawnSpec?
	local args = spec.args
	-- Both forms Tern uses to bring a chat back: `<shell> -c SCRIPT tern ...`.
	if args[1] ~= "-c" or args[3] ~= "tern" then
		return nil
	end
	-- The chat's reported command: SCRIPT runs `tern PROGRAM --restore SESSION ...`.
	local program = args[4]
	if program and string.match(program, "/omp$") and session_flag(args[5]) then
		for i, word in { "/bin/sh", "-c", SWAP, "omp-launcher" } do
			table.insert(args, 3 + i, word)
		end
		return spec
	end
	-- The pane's own command: SCRIPT is `PROGRAM ... --fork "$1"`.
	local first, rest = string.match(args[2], "^(%S*/omp)( .*)$")
	if first and session_flag(string.match(rest :: string, ' (%-%-%a+) "%$1"$')) then
		args[2] = "/bin/sh -c '" .. SWAP .. "' omp-launcher " .. args[2]
		return spec
	end
	return nil
end)

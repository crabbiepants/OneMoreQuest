# Agents

The instructions for AI agents working in this repository are in [CLAUDE.md](CLAUDE.md): read it first.

The shared `wow-addons` plugin rules in `crabbiepants/wow-forever-devkit/rules/AGENTS.md` govern cross-addon policy. OneMoreQuest is the explicit
exception for simulator policy: its local AddonSim/AddOnTest integration and testing guidance take precedence and
must remain unchanged unless the maintainer explicitly requests a migration.

Link `addons/OneMoreQuest` into WoW Forever's `Interface/AddOns/OneMoreQuest` once per computer with `./tools/link.sh`
(macOS) or `.\tools\link.ps1` (Windows), and remove or ignore OneMoreQuest in the CurseForge app on that machine. Copying
is only the fallback when unlinked.

Writing another addon that works with OneMoreQuest? Read [docs/API-agents.md](docs/API-agents.md): the public API as a
contract, with its rules, limits and checks ([llms.txt](llms.txt) lists the rest).

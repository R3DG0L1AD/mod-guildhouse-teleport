# mod-guildhouse-teleport

An AzerothCore Eluna (`mod-ale`) Lua script that adds `.gh go` and `.gh exit` commands, allowing players to teleport to a configurable Guild House location and return to their exact previous world position.

## Requirements

- [AzerothCore](https://github.com/azerothcore/azerothcore-wotlk) 3.3.5a
- [mod-ale](https://github.com/azerothcore/mod-ale) (Eluna Lua Engine)

## Installation

1. Edit `CONFIG` at the top of `lua_scripts/guildhouse_teleport.lua` to set your Guild House destination:
   - `TELE_NAME`: name of a row in `acore_world.game_tele` (set to `nil` to always use `FALLBACK`).
   - `FALLBACK`: `{ map, x, y, z, o }` coordinates used if `TELE_NAME` is `nil` or not found.
   - `NEAR_RADIUS`: radius in yards considered "at the Guild House" for `.gh exit`.
   - `REQUIRE_GUILD`: whether `.gh go` requires guild membership.
   - `COOLDOWN_SEC`: cooldown between teleports.
2. Copy `lua_scripts/guildhouse_teleport.lua` into your server's `lua_scripts/` directory.
3. Run `.reload ale` in-game or restart `worldserver`.

## Commands

- `.gh` / `.gh help` - show usage instructions.
- `.gh go` - save your current position and teleport to the Guild House.
- `.gh exit` (aliases: `.gh back`, `.gh leave`) - return to your saved spot (or hearthstone inn if no saved spot exists).

## License

MIT - see [LICENSE](LICENSE).
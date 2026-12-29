--[[
  Guild House Teleport with Return Trip (AzerothCore mod-ale)

  Commands (any player in a guild, no GM level needed - type in chat):
    .gh  /  .gh help      show how it works
    .gh go                save where you are standing, then teleport to the Guild House
    .gh exit              go back to the spot you saved with .gh go   (also: .gh back / .gh leave)
                          no saved spot? -> you go to your hearthstone (inn) instead

  Rules:
    * .gh go needs a guild (every guild shares this Guild House); no guild -> friendly message.
      .gh exit always works so nobody gets stuck after leaving a guild. GM level 3 is exempt.
    * not in combat, not dead/ghost, not on a flight path, not on a boat/zeppelin
    * not inside a dungeon, raid, battleground or arena (instance spots can't be saved safely)
    * Configurable cooldown between uses (GM level 3 is exempt)
    * .gh go while already at the Guild House does NOT overwrite your saved spot
    * .gh exit only works while you are at the Guild House (so it can't be used as a
      free "recall anywhere"); your saved spot is kept until you use it
    * playerbots ignore these commands

  The saved spot lives in acore_characters.guildhouse_return (configurable via CONFIG.TABLE) (one row per character),
  so it survives logout and server restarts. Row is deleted after a successful .gh exit.

  Guild House landing spot: read from acore_world.game_tele name = CONFIG.TELE_NAME
  ("GuildHouse", id 1997) when the script loads; CONFIG.FALLBACK is used if that row is missing.
  Change the spot: edit CONFIG below (or the game_tele row), then `.reload ale`.
]]

local CONFIG = {
  TELE_NAME     = "GuildHouse",                   -- game_tele row to use (set to nil to always use FALLBACK)
  FALLBACK      = { map = 1, x = 16222.0, y = 16264.0, z = 13.25, o = 1.65 }, -- GM Island guild house yard
  Z_LIFT        = 0.5,      -- land half a yard above the stored z so nobody clips into the ground
  NEAR_RADIUS   = 250,      -- yards from the landing spot that count as "at the Guild House"
  COOLDOWN_SEC  = 10,
  EXIT_ONLY_AT_GUILDHOUSE = true,
  REQUIRE_GUILD = true,     -- require guild membership for .gh go (GM level 3 exempt)
  TABLE         = "guildhouse_return", -- characters DB table for saved return points
  OPTIONAL_SPELL_ID = 0,    -- optional custom spell ID that triggers .gh go (0 = disabled)
}

local PLAYER_EVENT_ON_COMMAND = 42
local SEC_ADMINISTRATOR = 3
local UNIT_STATE_IN_FLIGHT = 0x00000100
local TABLE = CONFIG.TABLE
local TAG = "[GuildHouse]"

local COLOR_OK   = "|cff4CFF00"
local COLOR_ERR  = "|cffFF5050"
local COLOR_INFO = "|cffFFD100"

-- ---------------------------------------------------------------- helpers
local function msg(player, color, text)
  pcall(function() player:SendBroadcastMessage(color .. text .. "|r") end)
end

local function log(fmt, ...)
  print(TAG .. " " .. string.format(fmt, ...))
end

local function safeCall(obj, method, ...)
  local f = obj and obj[method]
  if type(f) ~= "function" then return nil end
  local ok, r = pcall(f, obj, ...)
  if ok then return r end
  return nil
end

local function IsBot(player)
  local ip = safeCall(player, "GetPlayerIP")
  if ip == "headless" then return true end
  local acc = safeCall(player, "GetAccountName")
  if type(acc) == "string" then
    local u = string.upper(acc)
    if u:find("^RNDBOT") or u:find("PLAYERBOT") or u:find("^AHBOT") then return true end
  end
  return false
end

local function IsAdmin(player)
  return (safeCall(player, "GetGMRank") or 0) >= SEC_ADMINISTRATOR
end

local function InGuild(player)
  local gid = safeCall(player, "GetGuildId")
  return type(gid) == "number" and gid > 0
end

local function finite(n) return type(n) == "number" and n == n and n > -1e6 and n < 1e6 end

-- ------------------------------------------------------- guild house spot
local GH = { map = CONFIG.FALLBACK.map, x = CONFIG.FALLBACK.x, y = CONFIG.FALLBACK.y,
             z = CONFIG.FALLBACK.z, o = CONFIG.FALLBACK.o, source = "CONFIG.FALLBACK" }

if CONFIG.TELE_NAME then
  local ok, q = pcall(WorldDBQuery, string.format(
    "SELECT map, position_x, position_y, position_z, orientation FROM game_tele WHERE name = '%s' LIMIT 1",
    CONFIG.TELE_NAME))
  if ok and q then
    local m, x, y, z, o = q:GetUInt32(0), q:GetFloat(1), q:GetFloat(2), q:GetFloat(3), q:GetFloat(4)
    if finite(x) and finite(y) and finite(z) then
      GH = { map = m, x = x, y = y, z = z, o = o or 0, source = "game_tele '" .. CONFIG.TELE_NAME .. "'" }
    end
  elseif not ok then
    log("game_tele lookup failed (%s); using fallback coords", tostring(q))
  end
end

local function AtGuildHouse(p)
  if p:GetMapId() ~= GH.map then return false end
  local dx, dy = p:GetX() - GH.x, p:GetY() - GH.y
  return (dx * dx + dy * dy) <= CONFIG.NEAR_RADIUS * CONFIG.NEAR_RADIUS
end

-- ------------------------------------------------------- state checks
local function InInstance(p)
  if safeCall(p, "InBattleground") or safeCall(p, "InArena") then return true end
  local m = safeCall(p, "GetMap")
  if not m then return false end
  return (safeCall(m, "IsDungeon") or safeCall(m, "IsRaid") or safeCall(m, "IsBattleground")
          or safeCall(m, "IsArena")) and true or false
end

-- Returns a friendly reason the player can't teleport right now, or nil.
local function Blocker(p)
  if not safeCall(p, "IsAlive") then return "You need to be alive. Find your body or the Spirit Healer first." end
  if safeCall(p, "IsInCombat") then return "You're in a fight! Try again when the fight is over." end
  if safeCall(p, "HasUnitState", UNIT_STATE_IN_FLIGHT) then return "You're on a flight path. Try again after you land." end
  if safeCall(p, "GetTransport") ~= nil then return "You're on a boat or zeppelin. Try again after it docks." end
  if InInstance(p) then return "That doesn't work inside a dungeon, raid or battleground. Walk outside first." end
  return nil
end

-- ------------------------------------------------------- saved spot (DB)
local function LoadSpot(guid)
  local ok, q = pcall(CharDBQuery, string.format(
    "SELECT map, x, y, z, o FROM %s WHERE guid = %d", TABLE, guid))
  if not ok then log("load failed: %s", tostring(q)) return nil end
  if not q then return nil end
  local s = { map = q:GetUInt32(0), x = q:GetFloat(1), y = q:GetFloat(2), z = q:GetFloat(3), o = q:GetFloat(4) }
  if not (finite(s.x) and finite(s.y) and finite(s.z)) then return nil end
  return s
end

local function SaveSpot(p)
  local o = p:GetO()
  if not finite(o) then o = 0 end
  CharDBExecute(string.format(
    "REPLACE INTO %s (guid, map, x, y, z, o) VALUES (%d, %d, %.4f, %.4f, %.4f, %.4f)",
    TABLE, p:GetGUIDLow(), p:GetMapId(), p:GetX(), p:GetY(), p:GetZ(), o))
end

local function ClearSpot(guid)
  CharDBExecute(string.format("DELETE FROM %s WHERE guid = %d", TABLE, guid))
end

local function Where(p)
  local name
  if type(GetAreaName) == "function" then
    local ok, a = pcall(GetAreaName, p:GetAreaId())
    if ok and a and a ~= "" then name = a end
  end
  return name or ("map " .. p:GetMapId())
end

-- ------------------------------------------------------------ sub commands
local function ShowHelp(player)
  msg(player, COLOR_INFO, "Guild House teleport:")
  msg(player, COLOR_INFO, "  .gh go    - go to your guild's Guild House (I remember where you were)")
  msg(player, COLOR_INFO, "  .gh exit  - go back to where you were")
  msg(player, COLOR_INFO, "  You need to be in a guild. Not in fights, dungeons, battlegrounds, or on flights/boats.")
end

local function DoGo(player)
  if not InGuild(player) and not IsAdmin(player) then
    msg(player, COLOR_INFO, "The Guild House is for guild members. Join a guild (or start one with a friend), then try .gh go again!")
    return false, "not in a guild"
  end
  local block = Blocker(player)
  if block then msg(player, COLOR_ERR, block) return false end

  local guid = player:GetGUIDLow()
  local detail
  if AtGuildHouse(player) then
    -- never overwrite the real return spot with a Guild House spot
    detail = "already at GH, return spot kept"
    msg(player, COLOR_INFO, "You're already at the Guild House. Your saved spot is safe - use .gh exit to go back.")
  else
    SaveSpot(player)
    detail = "saved " .. Where(player) .. string.format(" (map %d %.1f %.1f %.1f)",
      player:GetMapId(), player:GetX(), player:GetY(), player:GetZ())
    msg(player, COLOR_OK, "Saved your spot in " .. Where(player) .. ". Off to the Guild House! Type .gh exit to come back.")
  end

  local ok = player:Teleport(GH.map, GH.x, GH.y, GH.z + CONFIG.Z_LIFT, GH.o)
  if not ok then
    msg(player, COLOR_ERR, "The teleport failed. Please try again or contact a GM.")
    return false, "teleport to GH failed; " .. detail
  end
  return true, detail
end

local function DoExit(player)
  local block = Blocker(player)
  if block then msg(player, COLOR_ERR, block) return false end

  local guid = player:GetGUIDLow()
  local atGH = AtGuildHouse(player)
  if CONFIG.EXIT_ONLY_AT_GUILDHOUSE and not atGH and not IsAdmin(player) then
    msg(player, COLOR_ERR, ".gh exit only works at the Guild House. (Your saved spot is kept for later.)")
    return false
  end

  local s = LoadSpot(guid)
  if s then
    local ok = player:Teleport(s.map, s.x, s.y, s.z, s.o)
    if not ok then
      msg(player, COLOR_ERR, "Could not return you to your saved spot. Your saved spot has been kept - please try again or contact a GM.")
      return false, string.format("return to map %d failed", s.map)
    end
    ClearSpot(guid)
    msg(player, COLOR_OK, "Taking you back to where you were!")
    return true, string.format("returned to map %d %.1f %.1f %.1f", s.map, s.x, s.y, s.z)
  end

  -- nothing saved: send them to their hearthstone (inn) instead
  local hb = safeCall(player, "GetHomebind")
  if type(hb) == "table" and hb.mapId and finite(hb.x) and finite(hb.y) and finite(hb.z) then
    local ok = player:Teleport(hb.mapId, hb.x, hb.y, hb.z + CONFIG.Z_LIFT, player:GetO())
    if ok then
      msg(player, COLOR_OK, "No saved spot, so I'm sending you to your hearthstone inn.")
      return true, string.format("no saved spot -> homebind map %d", hb.mapId)
    end
  end
  msg(player, COLOR_ERR, "No saved spot found and could not locate your inn. Please use your Hearthstone.")
  return false, "no saved spot, homebind failed"
end

local SUB = {
  go = DoGo,
  exit = DoExit, back = DoExit, leave = DoExit,
}

-- --------------------------------------------------------------- dispatch
local lastUse = {}   -- guid -> os.time() of last successful teleport

local function OnCommand(event, player, command)
  if not player or type(command) ~= "string" then return true end   -- console: not ours
  local name, args = command:match("^%s*(%S+)%s*(.-)%s*$")
  if not name or string.lower(name) ~= "gh" then return true end    -- not ours
  if IsBot(player) then return false end

  local sub = string.lower((args or ""):match("^(%S*)") or "")
  if sub == "" or sub == "help" or sub == "?" then ShowHelp(player) return false end
  local fn = SUB[sub]
  if not fn then
    msg(player, COLOR_ERR, "I don't know '.gh " .. sub .. "'.")
    ShowHelp(player)
    return false
  end

  local guid = player:GetGUIDLow()
  local now = os.time()
  if not IsAdmin(player) and lastUse[guid] and now - lastUse[guid] < CONFIG.COOLDOWN_SEC then
    msg(player, COLOR_ERR, "Wait " .. (CONFIG.COOLDOWN_SEC - (now - lastUse[guid])) .. " more seconds, then try again.")
    return false
  end

  local ok, success, detail = pcall(fn, player)
  if not ok then
    msg(player, COLOR_ERR, "Something went wrong. Please contact a GM.")
    log("ERROR %s .gh %s: %s", player:GetName(), sub, tostring(success))
    return false
  end
  if success then lastUse[guid] = now end
  log("%s (acct %d) .gh %s -> %s%s", player:GetName(), player:GetAccountId(), sub,
    success and "ok" or "refused", detail and ("  [" .. detail .. "]") or "")
  return false   -- handled
end

-- table for saved return spots (idempotent)
pcall(CharDBExecute, "CREATE TABLE IF NOT EXISTS " .. TABLE .. " (" ..
  "guid INT UNSIGNED NOT NULL PRIMARY KEY, " ..
  "map SMALLINT UNSIGNED NOT NULL, " ..
  "x FLOAT NOT NULL, y FLOAT NOT NULL, z FLOAT NOT NULL, o FLOAT NOT NULL DEFAULT 0, " ..
  "saved_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP" ..
  ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Guild House .gh go return points (guildhouse_teleport.lua)'")

RegisterPlayerEvent(PLAYER_EVENT_ON_COMMAND, OnCommand)
log("guild house teleport loaded: .gh go / .gh exit -> map %d (%.2f, %.2f, %.2f) from %s",
  GH.map, GH.x, GH.y, GH.z, GH.source)
-- review fix (Stage 2 review): a stray literal "\\n" line here broke the whole file
-- ------------------------------------------------- Optional spell trigger
-- If CONFIG.OPTIONAL_SPELL_ID > 0, casting that spell (e.g. from an NPC menu) triggers DoGo.
if CONFIG.OPTIONAL_SPELL_ID and CONFIG.OPTIONAL_SPELL_ID > 0 then
  local SPELL_EVENT_ON_CAST = 1
  local function AsPlayer(o)
    if not o then return nil end
    local f = o.ToPlayer
    if type(f) == "function" then
      local ok, p = pcall(f, o)
      if ok and p then return p end
    end
    return nil
  end
  local function ResolvePlayer(caster, spell)
    local p = AsPlayer(caster)
    if p then return p end
    local ok, tgt = pcall(function() return spell:GetTarget() end)
    if ok then p = AsPlayer(tgt) if p then return p end end
    if caster then
      local ok2, owner = pcall(function() return caster:GetOwner() end)
      if ok2 then p = AsPlayer(owner) if p then return p end end
    end
    return nil
  end
  local function OnOptionalGhCast(_, caster, spell)
    local player = ResolvePlayer(caster, spell)
    if not player or IsBot(player) then return end
    local guid = player:GetGUIDLow()
    local now = os.time()
    if not IsAdmin(player) and lastUse[guid] and now - lastUse[guid] < CONFIG.COOLDOWN_SEC then
      msg(player, COLOR_ERR, "Wait " .. (CONFIG.COOLDOWN_SEC - (now - lastUse[guid])) .. " more seconds, then try again.")
      return
    end
    local ok2, success, detail = pcall(DoGo, player)
    if not ok2 then
      msg(player, COLOR_ERR, "Something went wrong. Please contact a GM.")
      log("ERROR %s spell-gh: %s", player:GetName(), tostring(success))
      return
    end
    if success then lastUse[guid] = now end
  end
  RegisterSpellEvent(CONFIG.OPTIONAL_SPELL_ID, SPELL_EVENT_ON_CAST, OnOptionalGhCast)
  log("Optional spell hand-off registered: spell %d -> DoGo", CONFIG.OPTIONAL_SPELL_ID)
end
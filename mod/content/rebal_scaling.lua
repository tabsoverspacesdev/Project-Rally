-- rebal_scaling.lua (TASK-712)
-- Canonical data for "One Kingdom Rebalanced": N-player scaling, cross-game
-- stack guardrails, and the per-level boss upgrade / map tweak lists.
-- Source: docs/design/multiplayer-2p-to-6p-rebalance-plan.md sections 3.2-3.8.
-- Pure data plus one pure helper. No hooks, no game state, no side effects.
-- Only the host applies enemy/boss HP (it spawns); clients get HP through the
-- host spawn and HP correction path.

local M = {}

M.VERSION = 1

-- 3.2: player hero damage and max HP x f(N). Armor, speed, range, cooldowns
-- and respawn stay unchanged.
M.HERO_DMG_MULT = { [1] = 1.00, [2] = 0.78, [3] = 0.65, [4] = 0.56, [5] = 0.50, [6] = 0.45 }
M.HERO_HP_MULT  = { [1] = 1.00, [2] = 0.78, [3] = 0.65, [4] = 0.56, [5] = 0.50, [6] = 0.45 }
-- 3.2: XP gain x 1/f(N), so levelling keeps pace with the damage nerf.
M.HERO_XP_MULT  = { [1] = 1.00, [2] = 1.28, [3] = 1.54, [4] = 1.79, [5] = 2.00, [6] = 2.22 }

-- 3.3: H(N) non-boss and B(N) boss max HP, on top of the game's difficulty HP.
-- B replaces H for bosses.
M.ENEMY_HP_MULT = { [1] = 1.00, [2] = 1.12, [3] = 1.16, [4] = 1.19, [5] = 1.23, [6] = 1.25 }
M.BOSS_HP_MULT  = { [1] = 1.00, [2] = 1.11, [3] = 1.19, [4] = 1.25, [5] = 1.30, [6] = 1.34 }

-- 3.7: Impossible = top difficulty x this extra on H and B.
M.IMPOSSIBLE_EXTRA_MULT = 1.15

-- 3.4: each wallet starts at max(floor(S / N), FIRST_TOWER_FLOOR).
M.FIRST_TOWER_FLOOR = 70

-- 3.8: caps that bite only when effects from different towers stack.
-- strongest = 1.0 weight, second (next) = second weight.
M.STACK_CAPS = {
  armor_shred = { strongest = 1.0, second = 0.5 },
  damage_amp  = { strongest = 1.0, second = 0.5, max_total = 2.2 },
  slow        = { strongest = 1.0, second = 0.25, max = 0.75, max_boss = 0.50 },
  -- after `limit` s stunned within `window` s, `immune` s immunity; bosses unchanged
  stun        = { window = 6, limit = 4, immune = 1.5, bosses_unchanged = true },
  -- same aura id twice: strongest only; different auras stack
  aura        = { dedup = "same_id" },
}

-- 3.5: per-level boss upgrade list, empty until playtest round 1 fills it.
-- At most 2 upgrades per boss, own kit only. Entry schema (keyed by boss
-- template name):
--   ["<boss_template>"] = {
--     cooldown_mult   = 0.8,   -- own ability cooldowns x 0.8
--     extra_summon    = 1,     -- one extra use of its own summon/spawn
--     phase_threshold = <0..1>,-- moved phase/HP threshold (bosses with phases)
--   }
M.BOSS_UPGRADES = {}
M.BOSS_UPGRADE_DEFAULTS = { cooldown_mult = 0.8, extra_summon = 1, max_upgrades = 2 }

-- 3.5: per-level map tweak list, empty until play fills it. Entry schema
-- (keyed by level index): { waves = { <wave> = { group }, ... } } with at most
-- 3 waves, enemy templates already in that level, or a group moved to a
-- second path. Every tweak spawn follows MAP_TWEAK_RULES.
M.MAP_TWEAKS = {}
M.MAP_TWEAK_RULES = {
  bounty          = 0,     -- tweak spawns pay 0 bounty, gold stays 1x
  max_alive_ratio = 1.15,  -- wait while alive >= ratio * vanilla_peak_alive(level)
  max_alive_cap   = 150,
  wait_timeout    = 20,    -- seconds; dropped after this
  max_waves       = 3,
}

-- 3.6: pending owner decision (Q6); both off.
M.OPTIONAL_Q6 = { pack_breaker = false, spell_ward = false }

-- Clamp a lobby size to 1..6. Non-numbers, NaN and +/-inf give 1.
function M.clamp_n(n)
  if type(n) ~= "number" or n ~= n or n == math.huge or n == -math.huge then
    return 1
  end
  n = math.floor(n)
  if n < 1 then return 1 end
  if n > 6 then return 6 end
  return n
end

return M

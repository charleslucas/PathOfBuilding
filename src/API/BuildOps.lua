-- API/BuildOps.lua
-- Thin wrappers around PoB headless objects for programmatic operations

local M = {}

-- PoB 2.67 and older construct with new("Item", raw); PoB 3.30 splits this into
-- new("Item"):Item(raw) and its new() rejects constructor arguments. Only the old
-- new() is variadic, so detect which class system is loaded.
local function construct(className, ...)
  if debug.getinfo(new, 'u').isvararg then return new(className, ...) end
  local object = new(className)
  return object[className](object, ...)
end

-- PoB titles may carry colour codes (^4, ^xRRGGBB); strip them for display and for
-- matching user input. Set-to-set matching keeps the raw title, as PoB does.
local function strip_colors(s)
  return (s:gsub('%^x%x%x%x%x%x%x', ''):gsub('%^%d', ''))
end

-- Constants
local MIN_PLAYER_LEVEL = 1
local MAX_PLAYER_LEVEL = 100
local NUM_FLASK_SLOTS = 5
local MAX_ITEM_TEXT_LENGTH = 10240  -- 10KB

-- Ensure outputs are (re)built and return the main output table safely
function M.get_main_output()
  if not build or not build.calcsTab then
    return nil, "build not initialized"
  end
  if build.calcsTab.BuildOutput then
    build.calcsTab:BuildOutput()
  end
  local output = build.calcsTab and build.calcsTab.mainOutput or nil
  if not output then
    return nil, "no output available"
  end
  return output
end

-- Export a subset of useful stats from main output
-- If fields is provided, only export those keys (when present)
local function numericStats(tbl)
  local out = {}
  for k, v in pairs(tbl) do
    if type(k) == 'string' and type(v) == 'number' and v == v and v ~= math.huge and v ~= -math.huge then
      out[k] = v
    end
  end
  return out
end

-- Every finite numeric key of PoB's main output (curated stat sets miss most of
-- them), plus per-skill full-DPS rows and the minion output. (Ported from upstream
-- pob-mcp #48.)
function M.export_full_stats()
  local output, err = M.get_main_output()
  if not output then return nil, err end
  local result = numericStats(output)
  if type(output.SkillDPS) == 'table' then
    local skills = {}
    for _, row in ipairs(output.SkillDPS) do
      if type(row) == 'table' and type(row.dps) == 'number' and row.dps == row.dps and row.dps ~= math.huge then
        table.insert(skills, { name = tostring(row.name), dps = row.dps, count = tonumber(row.count) })
      end
    end
    result._skillDPS = skills
  end
  if type(output.Minion) == 'table' then
    result._minion = numericStats(output.Minion)
  end
  result._meta = {
    treeVersion = build and build.spec and build.spec.treeVersion and tostring(build.spec.treeVersion) or nil,
    level = build and tonumber(build.characterLevel) or nil,
    buildName = build and build.buildName and tostring(build.buildName) or nil,
  }
  return result
end

-- Minion stats sit under output.Minion, not at the top level of a calc result.
local function minion_dps(out)
  local minion = out and out.Minion
  if type(minion) ~= 'table' then return 0 end
  local combined = tonumber(minion.CombinedDPS) or 0
  if combined > 0 then return combined end
  return tonumber(minion.TotalDPS) or 0
end

-- The main skill's DPS, whether the player or its minions deal it.
local function main_skill_dps(out)
  if not out then return 0 end
  local player = tonumber(out.CombinedDPS) or 0
  if player <= 0 then player = tonumber(out.TotalDPS) or 0 end
  if player > 0 then return player end
  return minion_dps(out)
end

function M.export_stats(fields)
  local output, err = M.get_main_output()
  if not output then
    return nil, err
  end
  local wanted = fields or {
    "TotalDPS", "CombinedDPS", "FullDPS", "MinionTotalDPS", "MinionCombinedDPS",
    "Life", "EnergyShield", "Armour", "Evasion",
    "FireResist", "ColdResist", "LightningResist", "ChaosResist",
    "BlockChance", "SpellBlockChance",
    "LifeRegen", "Mana", "ManaRegen",
    "Ward", "DodgeChance", "SpellDodgeChance",
    "TotalEHP",
  }
  local result = {}
  local minion = type(output.Minion) == 'table' and output.Minion or nil
  for _, k in ipairs(wanted) do
    if type(output[k]) ~= 'nil' then
      result[k] = output[k]
    elseif minion and k:sub(1, 6) == 'Minion' and type(minion[k:sub(7)]) ~= 'nil' then
      -- "MinionTotalDPS" and friends are requested flat but stored as Minion.TotalDPS.
      result[k] = minion[k:sub(7)]
    end
  end
  -- include some metadata if available
  result._meta = result._meta or {}
  -- build.targetVersion is PoB's game-version setting ("3_0" = PoE 1), not the tree.
  if build and build.spec and build.spec.treeVersion then
    result._meta.treeVersion = tostring(build.spec.treeVersion)
  end
  if build and build.characterLevel then
    result._meta.level = tonumber(build.characterLevel)
  end
  if build and build.buildName then
    result._meta.buildName = tostring(build.buildName)
  end
  return result
end

-- Read current tree allocation and metadata
local MAX_PARSE_MOD_LINES = 200

local function modLineTexts(modLines, into)
  into = into or {}
  for _, line in ipairs(modLines or {}) do
    if #into >= MAX_PARSE_MOD_LINES then break end
    if type(line) == 'table' and type(line.line) == 'string' then
      table.insert(into, line.line)
    end
  end
  return into
end

-- (Ported from upstream pob-mcp #55.) Dry-run an item through PoB's own parser without touching the build: the item
-- is constructed and its mods built, but never added to itemsTab, so the loaded
-- build, its item list and its undo history are exactly as they were.
function M.parse_item(params)
  if type(params) ~= 'table' or type(params.text) ~= 'string' then
    return nil, 'missing item text'
  end
  if #params.text == 0 then return nil, 'item text cannot be empty' end
  if #params.text > MAX_ITEM_TEXT_LENGTH then
    return nil, string.format('item text too long (max %d bytes)', MAX_ITEM_TEXT_LENGTH)
  end

  local ok, item = pcall(construct, 'Item', params.text)
  if not ok then return nil, 'invalid item text: ' .. tostring(item) end
  if not item or not item.baseName then
    return nil, 'failed to parse item: no recognised base type'
  end

  local built, buildErr = pcall(function()
    item:NormaliseQuality()
    item:BuildModList()
  end)
  if not built then return nil, 'item mods could not be built: ' .. tostring(buildErr) end

  local crafted, fractured, explicits = {}, {}, {}
  local unparsed = {}
  for _, line in ipairs(item.explicitModLines or {}) do
    if type(line) == 'table' and type(line.line) == 'string' and #explicits + #crafted + #fractured < MAX_PARSE_MOD_LINES then
      if line.crafted then table.insert(crafted, line.line)
      elseif line.fractured then table.insert(fractured, line.line)
      else table.insert(explicits, line.line) end
    end
  end
  -- PoB keeps a line it could not turn into a modifier (typo, wrong wording,
  -- unsupported mod) with `extra` set. Such a line is calculated as nothing.
  for _, group in ipairs({ item.enchantModLines or {}, item.implicitModLines or {}, item.explicitModLines or {} }) do
    for _, line in ipairs(group) do
      if type(line) == 'table' and line.extra ~= nil and type(line.line) == 'string' and #unparsed < MAX_PARSE_MOD_LINES then
        table.insert(unparsed, line.line)
      end
    end
  end

  local req = type(item.requirements) == 'table' and item.requirements or {}
  return {
    name = item.name,
    base = item.baseName,
    rarity = item.rarity,
    type = item.type,
    itemLevel = item.itemLevel,
    quality = item.quality,
    corrupted = item.corrupted == true,
    identified = item.identified ~= false,
    implicits = modLineTexts(item.implicitModLines),
    explicits = explicits,
    crafted = crafted,
    fractured = fractured,
    enchants = modLineTexts(item.enchantModLines),
    unparsed = unparsed,
    requirements = { level = req.level, str = req.str, dex = req.dex, int = req.int },
  }
end

-- (Ported from upstream pob-mcp #51.) Timeless jewels as PoB actually applied them. For each socketed timeless jewel:
-- its seed, conqueror, whether its lookup table loaded, and every passive it
-- conquered with the stats PoB now gives that passive. A jewel whose `lutLoaded` is
-- false, or that conquers nothing while allocated, is a silent no-op in the calc.
-- Output: { zlib = bool, jewels = [ { itemId, name, socketNodeId, socketAllocated,
--   seed, conqueror = {type, id}, jewelType, lutLoaded, conqueredCount,
--   conquered = [ { nodeId, name, originalName, type, allocated, stats = [string] } ] } ] }
local TIMELESS_TYPE_BY_CONQUEROR = {
  vaal = 1, karui = 2, maraketh = 3, templar = 4, eternal = 5, kalguur = 6,
  abyss_murderous = 7, abyss_searching = 8, abyss_hypnotic = 9, abyss_ghastly = 10, abyss_special = 11,
}
-- zlib stream of the string 'timeless'. Timeless lookup tables are zlib data read
-- through Inflate, so round-tripping a known stream shows whether it can work.
local ZLIB_PROBE = string.char(120, 156, 43, 201, 204, 77, 205, 73, 45, 46, 6, 0, 15, 70, 3, 103)
function M.get_timeless_jewels()
  if not build or not build.spec or not build.itemsTab then return nil, 'build/spec not initialized' end
  local spec = build.spec
  local okInflate, inflated = pcall(function() return Inflate and Inflate(ZLIB_PROBE) end)
  local zlibOk = okInflate and inflated == 'timeless'
  local jewels = {}
  for socketId, itemId in pairs(spec.jewels or {}) do
    local item = build.itemsTab.items[itemId]
    local conqueredBy = item and item.jewelData and item.jewelData.conqueredBy
    if conqueredBy then
      local jewelType = TIMELESS_TYPE_BY_CONQUEROR[conqueredBy.conqueror and conqueredBy.conqueror.type]
      local lut = data and data.timelessJewelLUTs and jewelType and data.timelessJewelLUTs[jewelType]
      local conquered = {}
      for id, node in pairs(spec.nodes) do
        if node.conqueredBy and node.type ~= 'Socket' and node.conqueredBy.id == conqueredBy.id
          and node.conqueredBy.conqueror and node.conqueredBy.conqueror.type == conqueredBy.conqueror.type then
          local original = spec.tree.nodes[id]
          local stats = {}
          for _, line in ipairs(node.sd or {}) do table.insert(stats, line) end
          table.insert(conquered, {
            nodeId = id,
            name = node.dn,
            originalName = original and original.dn or nil,
            type = node.type,
            allocated = spec.allocNodes[id] ~= nil,
            stats = stats,
          })
        end
      end
      table.sort(conquered, function(a, b)
        if a.allocated ~= b.allocated then return a.allocated end
        return a.nodeId < b.nodeId
      end)
      table.insert(jewels, {
        itemId = itemId,
        name = item.title or item.name,
        socketNodeId = socketId,
        socketAllocated = spec.allocNodes[socketId] ~= nil,
        seed = conqueredBy.id,
        conqueror = { type = conqueredBy.conqueror.type, id = conqueredBy.conqueror.id },
        jewelType = jewelType,
        lutLoaded = lut ~= nil and (lut.data ~= nil or next(lut) ~= nil),
        conqueredCount = #conquered,
        conquered = conquered,
      })
    end
  end
  table.sort(jewels, function(a, b) return a.socketNodeId < b.socketNodeId end)
  return { zlib = zlibOk, jewels = jewels }
end

function M.get_tree()
  if not build or not build.spec then
    return nil, "build/spec not initialized"
  end
  local spec = build.spec
  local out = {
    treeVersion = spec.treeVersion,
    classId = tonumber(spec.curClassId) or 0,
    ascendClassId = tonumber(spec.curAscendClassId) or 0,
    secondaryAscendClassId = tonumber(spec.curSecondaryAscendClassId or 0) or 0,
    nodes = {},
    masteryEffects = {},
  }
  for id, _ in pairs(spec.allocNodes or {}) do
    table.insert(out.nodes, id)
  end
  for mastery, effect in pairs(spec.masterySelections or {}) do
    out.masteryEffects[mastery] = effect
  end
  table.sort(out.nodes)
  -- pointsUsed/ascendancyPointsUsed: consumed by the MCP layer to warn on the 8-point
  -- ascendancy cap. These were read as `tree.ascendancyPointsUsed` for a long time while
  -- nothing ever emitted them, so the cap warning could never fire.
  local pointsUsed, ascUsed, secondaryAscUsed = spec:CountAllocNodes()
  out.pointsUsed = pointsUsed or 0
  out.ascendancyPointsUsed = ascUsed or 0
  out.secondaryAscendancyPointsUsed = secondaryAscUsed or 0
  return out
end

-- Set tree allocation from parameters
-- Mastery selections the caller supplies, merged OVER the spec's existing ones, with ids
-- and effects coerced to numbers (JSON object keys arrive as strings). Ported in spirit
-- from pob-mcp upstream 7d6557c: ImportFromNodeList wipes masterySelections and drops any
-- Mastery without a selection, so a partial map used to silently clear the rest.
local function merge_mastery(spec, extra)
  local merged = {}
  for k, v in pairs(spec.masterySelections or {}) do merged[k] = v end
  if type(extra) == 'table' then
    for nodeId, effectId in pairs(extra) do
      merged[tonumber(nodeId) or nodeId] = tonumber(effectId) or effectId
    end
  end
  return merged
end

-- Cluster-jewel nodes (ids >= 65536) are re-allocated on every ImportFromNodeList from
-- spec.allocExtendedNodes, so a removed cluster node silently came back (and the tree
-- ended up a point over budget). Keep only the cluster nodes in the requested list.
-- get_tree includes allocated cluster nodes, so round trips keep them; a caller that
-- sends only base-tree ids drops them. (Ported from upstream pob-mcp #39.)
local function prune_extended_nodes(spec, nodes)
  if type(spec.allocExtendedNodes) ~= 'table' or type(nodes) ~= 'table' then return end
  local wanted = {}
  for _, id in ipairs(nodes) do wanted[tonumber(id)] = true end
  local keep = {}
  for _, id in ipairs(spec.allocExtendedNodes) do
    if wanted[tonumber(id)] then table.insert(keep, id) end
  end
  spec.allocExtendedNodes = keep
end

-- params: { classId, ascendClassId, secondaryAscendClassId?, nodes:[int], masteryEffects?:{[id]=effect}, treeVersion? }
function M.set_tree(params)
  if not build or not build.spec then
    return nil, "build/spec not initialized"
  end
  if type(params) ~= 'table' then
    return nil, "invalid params"
  end
  local classId = tonumber(params.classId or 0) or 0
  local ascendId = tonumber(params.ascendClassId or 0) or 0
  local secondaryId = tonumber(params.secondaryAscendClassId or 0) or 0
  local nodes = {}
  if type(params.nodes) == 'table' then
    for _, v in ipairs(params.nodes) do
      table.insert(nodes, tonumber(v))
    end
  end
  -- Bug 1: Preserve existing mastery selections. ImportFromNodeList wipes masterySelections
  -- before setting them, so the caller's map is merged over the existing one (a partial map
  -- used to clear every mastery it didn't mention).
  local mastery = merge_mastery(build.spec, params.masteryEffects)
  -- Bug 2c: Preserve existing hashOverrides (tattoo/node replacement data).
  -- Passing {} drops all node overrides that were loaded from the build XML.
  local hashOverrides = (build.spec.hashOverrides ~= nil) and build.spec.hashOverrides or {}
  local treeVersion = params.treeVersion
  -- Import (resets nodes internally and rebuilds).
  -- ⚠ PoB 3.29 added a LEADING `className` parameter:
  --   ImportFromNodeList(className, classId, ascendClassId, secondaryAscendClassId,
  --                      hashList, hashOverrides, masteryEffects, treeVersion)
  -- Passing the old 7-arg form shifted every argument by one: our numeric classId landed
  -- in `className`, which is truthy, so PoB did classNameMap[<number>] -> nil and then
  -- SelectClass(nil) -> "attempt to index local 'class' (a nil value)". Pass nil for
  -- className so the numeric classId/ascendClassId path is used.
  prune_extended_nodes(build.spec, nodes)
  build.spec:ImportFromNodeList(nil, classId, ascendId, secondaryId, nodes, hashOverrides, mastery, treeVersion)
  -- Rebuild calcs to reflect changes
  M.get_main_output()
  return true
end

-- Export full build XML
-- Close the current build and return to the build list screen.
function M.close_build()
  if _G.main and main.SetMode then
    main:SetMode('LIST')
    _G.build = nil
    return { ok = true }
  end
  return nil, 'main:SetMode not available'
end

-- True when the open build has changes PoB hasn't saved. Mirrors Build:OnFrame's
-- `self.unsaved = self.modFlag or <tab>.modFlag ...`, evaluated now rather than read
-- from build.unsaved, which is only refreshed on the next frame.
function M.build_has_unsaved_changes()
  if not build then return false end
  if build.unsaved or build.modFlag then return true end
  for _, tab in ipairs({ 'notesTab', 'partyTab', 'configTab', 'treeTab', 'skillsTab', 'itemsTab', 'calcsTab' }) do
    if build[tab] and build[tab].modFlag then return true end
  end
  if build.spec and build.spec.modFlag then return true end
  return false
end

-- Open an existing build XML into PoB's GUI (TCP mode: makes it the active build).
-- Pass xml=nil (or omit) to create a brand-new empty build using PoB's own defaults.
-- Refuses when the open build has unsaved changes, because switching discards them
-- without PoB's usual "save changes?" prompt. params.force = true skips the check
-- (restore_snapshot uses it when reloading the same build it just restored).
-- params.fromFile = true (with a path): the XML is that file's content, so let PoB
-- load the file itself. PoB marks a build opened from XML text as modified
-- (Build:Init sets modFlag for imports), which would make every build the API opens
-- look unsaved; a file load opens it clean, as PoB's own build list does.
function M.open_build_xml(params)
  if not _G.main or not main.SetMode then
    return nil, 'main:SetMode not available (headless mode?)'
  end
  if not (type(params) == 'table' and params.force == true) and M.build_has_unsaved_changes() then
    local openName = (build and build.buildName) or 'the open build'
    return nil, 'UNSAVED_CHANGES: "' .. tostring(openName) .. '" has unsaved changes in PoB, and opening another build '
      .. 'would discard them. Save it first (Ctrl+S in PoB, or lua_save_build), or ask the user before discarding.'
  end
  local path = (type(params) == 'table' and params.path) or ''
  local xml  = (type(params) == 'table' and type(params.xml) == 'string') and params.xml or nil

  -- BuildMode:Init(dbFileName, buildName, buildXML, ...)
  -- dbFileName = nil  → new unsaved build
  -- buildName must be non-nil or Init() immediately returns to LIST mode
  -- BuildMode:Init(dbFileName, buildName, buildXML, ...)
  -- dbFileName = false → new/unsaved build (matches how PoB itself creates new builds)
  -- dbFileName = path  → loading from file
  local buildName = (type(params) == 'table' and params.name) or 'New Build'
  if xml and path ~= '' and params.fromFile == true then
    main:SetMode('BUILD', path, buildName)
  elseif xml then
    if path ~= '' then
      main:SetMode('BUILD', path, buildName, xml)
    else
      main:SetMode('BUILD', false, buildName, xml)
    end
  else
    main:SetMode('BUILD', false, buildName)
  end

  -- Refresh _G.build reference (may take a frame or two to fully initialize).
  if main.modes and main.modes['BUILD'] then
    _G.build = main.modes['BUILD']
  end
  local ready = _G.build and _G.build.calcsTab and _G.build.importTab and true or false
  return { ok = true, ready = ready }
end

function M.export_build_xml()
  if not build or not build.SaveDB then
    return nil, 'build not initialized'
  end
  -- Ensure the calculation environment (mainEnv) is populated before saving,
  -- since Build:Save() references calcsTab.mainEnv for PlayerStat elements.
  if build.calcsTab and build.calcsTab.BuildOutput then
    pcall(build.calcsTab.BuildOutput, build.calcsTab)
  end
  local xml = build:SaveDB('api-export')
  if not xml then return nil, 'failed to compose xml' end
  return xml
end

-- Save build XML to a file path
function M.save_build(filePath)
  if not filePath or type(filePath) ~= 'string' or filePath == '' then
    return nil, 'missing or invalid file path'
  end
  local xml, err = M.export_build_xml()
  if not xml then return nil, err end
  local f, ferr = io.open(filePath, 'w')
  if not f then return nil, 'cannot open file for writing: ' .. tostring(ferr) end
  f:write(xml)
  f:close()
  -- Clear PoB's "unsaved changes" flags so the UI doesn't prompt on navigation.
  if build then
    build.modFlag = false
    if build.notesTab  then build.notesTab.modFlag  = false end
    if build.configTab then build.configTab.modFlag = false end
    if build.treeTab   then build.treeTab.modFlag   = false end
    if build.skillsTab then build.skillsTab.modFlag = false end
    if build.itemsTab  then build.itemsTab.modFlag  = false end
  end
  return { size = #xml, path = filePath }
end

-- Set player level and rebuild
function M.set_level(level)
  if not build or not build.configTab then
    return nil, 'build/config not initialized'
  end
  local lvl = tonumber(level)
  if not lvl or lvl < MIN_PLAYER_LEVEL or lvl > MAX_PLAYER_LEVEL then
    return nil, string.format('invalid level (must be %d-%d)', MIN_PLAYER_LEVEL, MAX_PLAYER_LEVEL)
  end
  build.characterLevel = lvl
  build.characterLevelAutoMode = false
  if build.configTab and build.configTab.BuildModList then
    build.configTab:BuildModList()
  end
  M.get_main_output()
  return true
end

-- Switch the visible GUI tab (build.viewMode). TCP/GUI only; harmless headless.
-- These are exactly the modes PoB's own tab buttons set (see Modules/Build.lua);
-- the frame loop redraws to the selected tab on the next frame.
local VALID_VIEW_MODES = {
  TREE = true, SKILLS = true, ITEMS = true, CALCS = true,
  CONFIG = true, NOTES = true, IMPORT = true, PARTY = true, COMPARE = true,
}
function M.set_view_mode(mode)
  if not build then
    return nil, 'build not initialized'
  end
  if type(mode) ~= 'string' or mode == '' then
    return nil, 'missing mode'
  end
  local m = string.upper(mode)
  if not VALID_VIEW_MODES[m] then
    return nil, 'invalid view mode "' .. tostring(mode) .. '" (expected TREE/SKILLS/ITEMS/CALCS/CONFIG/NOTES/IMPORT/PARTY/COMPARE)'
  end
  build.viewMode = m
  return true, m
end

-- Basic build info
function M.get_build_info()
  if not build then return nil, 'build not initialized' end
  local spec = build.spec
  -- build.buildClassName / build.buildAscendName are not real PoB fields (never defined
  -- anywhere in the codebase, upstream or ours) -- always nil, so class/ascendancy always
  -- reported as "Unknown"/"None" regardless of the actual build. The real, live values are
  -- on the passive spec: curClassName / curAscendClassName (see PassiveSpec.lua's own
  -- display logic, which prefers curClassName when no ascendancy is selected, i.e.
  -- curAscendClassId == 0).
  local className = spec and spec.curClassName or nil
  local ascendClassName = nil
  if spec and spec.curAscendClassId and spec.curAscendClassId ~= 0 then
    ascendClassName = spec.curAscendClassName
  end
  local info = {
    name = build.buildName,
    level = build.characterLevel,
    className = className,
    ascendClassName = ascendClassName,
    treeVersion = (spec and spec.treeVersion) or nil,  -- not build.targetVersion: that is the game version ("3_0")
    -- File the open build was loaded from / saves to (false/nil for a never-saved build).
    path = (type(build.dbFileName) == 'string' and build.dbFileName ~= '') and build.dbFileName or nil,
    unsaved = M.build_has_unsaved_changes(),
  }
  return info
end

-- Update tree by delta lists
-- Incrementally add/remove passive nodes.
--
-- Adds are routed through PoB's own spec:AllocNode(), which allocates the target AND every
-- node along node.path -- i.e. real auto-pathing. The previous implementation simply unioned
-- the requested IDs into a node list and handed it to ImportFromNodeList, which SILENTLY DROPS
-- anything not already connected to the tree. Asking for one non-adjacent notable therefore
-- allocated nothing while still reporting success.
--
-- Returns actual outcomes (never the requested counts) so callers cannot report a phantom edit:
--   added        - nodes newly allocated that the caller explicitly asked for
--   removed      - nodes actually deallocated
--   autoPathedNodes - intermediates PoB pulled in to maintain connectivity
--   droppedNodes - requested adds that could NOT be allocated (no path / bad ID)
--   skippedAscendancyNodes - adds refused because they'd exceed the 8-point ascendancy cap
--   masteryNoEffect - requested Mastery nodes refused because no effect was chosen
--                     (params.masteryEffects = { [nodeId] = effectId } allocates one)
function M.update_tree_delta(params)
  if not build or not build.spec then return nil, 'build/spec not initialized' end
  local spec = build.spec
  local current, err = M.get_tree()
  if not current then return nil, err end
  params = params or {}

  local before = {}
  for _, id in ipairs(current.nodes) do before[tonumber(id)] = true end

  local masteryReq = {}
  if type(params.masteryEffects) == 'table' then
    for nodeId, effectId in pairs(params.masteryEffects) do
      local n, e = tonumber(nodeId), tonumber(effectId)
      if n and e then masteryReq[n] = e end
    end
  end
  -- Effect changes on masteries that are already allocated apply directly.
  for n, e in pairs(masteryReq) do
    if before[n] then spec.masterySelections[n] = e end
  end

  -- Phase 1: removals, via ImportFromNodeList (rebuilding the list is the only way to
  -- deallocate, and it correctly prunes anything orphaned by the removal).
  local removeReq = {}
  if type(params.removeNodes) == 'table' then
    for _, id in ipairs(params.removeNodes) do removeReq[tonumber(id)] = true end
  end
  if next(removeReq) then
    local keep = {}
    for id in pairs(before) do
      if not removeReq[id] then table.insert(keep, id) end
    end
    table.sort(keep)
    local mastery  = merge_mastery(spec, nil)
    local classId  = params.classId or current.classId or 0
    local ascendId = params.ascendClassId or current.ascendClassId or 0
    local secId    = params.secondaryAscendClassId or current.secondaryAscendClassId or 0
    local tv       = params.treeVersion or current.treeVersion
    -- Bug 2c: Preserve existing hashOverrides (tattoo/node overrides loaded from build XML).
    local hashOverrides = (spec.hashOverrides ~= nil) and spec.hashOverrides or {}
    -- See the signature note in set_tree: PoB 3.29 prepended a `className` parameter.
    prune_extended_nodes(spec, keep)
    spec:ImportFromNodeList(nil, tonumber(classId) or 0, tonumber(ascendId) or 0, tonumber(secId) or 0, keep, hashOverrides, mastery, tv)
  end

  -- Phase 2: additions, via PoB's pathfinder.
  local addReq, dropped, skippedAsc, masteryNoEffect = {}, {}, {}, {}
  if type(params.addNodes) == 'table' then
    for _, id in ipairs(params.addNodes) do
      local n = tonumber(id)
      if n then addReq[n] = true end
    end
  end
  if next(addReq) then
    -- Populates node.path / node.pathDist, which AllocNode walks.
    spec:BuildAllDependsAndPaths()
    -- Deterministic order so a failure is reproducible rather than pairs()-order dependent.
    local ordered = {}
    for id in pairs(addReq) do table.insert(ordered, id) end
    table.sort(ordered)
    for _, id in ipairs(ordered) do
      -- Node keys may be numeric or string depending on how the spec was built; probe both
      -- (same defensive lookup as calc_with).
      local node = spec.nodes[id] or spec.nodes[tostring(id)]
      local function isAllocated()
        return (spec.allocNodes[id] or spec.allocNodes[tostring(id)]) ~= nil
      end
      if not node then
        table.insert(dropped, id)
      elseif not isAllocated() then
        local _, ascUsed = spec:CountAllocNodes()
        local nodeId = tonumber(node.id) or id
        local isMastery = node.type == "Mastery"
        if node.ascendancyName and (ascUsed or 0) >= 8 then
          table.insert(skippedAsc, id)
        elseif isMastery and not masteryReq[nodeId] and not spec.masterySelections[nodeId] then
          -- Allocating it would spend a point on a node that grants nothing.
          table.insert(masteryNoEffect, id)
        else
          spec:AllocNode(node)
          -- The selection must be set AFTER AllocNode: BuildAllDependsAndPaths clears the
          -- selection of any mastery that isn't allocated yet.
          if isMastery and masteryReq[nodeId] and isAllocated() then
            spec.masterySelections[nodeId] = masteryReq[nodeId]
          end
          -- AllocNode is a no-op when node.path is nil (unreachable).
          if not isAllocated() then
            table.insert(dropped, id)
          else
            -- Newly reachable nodes may exist now; refresh paths for the next iteration.
            spec:BuildAllDependsAndPaths()
          end
        end
      end
    end
  end

  spec:BuildAllDependsAndPaths()
  build.buildFlag = true
  M.get_main_output()

  -- Phase 3: report what ACTUALLY happened by diffing against the pre-edit snapshot.
  local after, added, removed, autoPathed = {}, {}, {}, {}
  for id in pairs(spec.allocNodes or {}) do after[tonumber(id)] = true end
  for id in pairs(after) do
    if not before[id] then
      if addReq[id] then table.insert(added, id) else table.insert(autoPathed, id) end
    end
  end
  for id in pairs(before) do
    if not after[id] then table.insert(removed, id) end
  end
  table.sort(added); table.sort(removed); table.sort(autoPathed)
  table.sort(dropped); table.sort(skippedAsc); table.sort(masteryNoEffect)

  return {
    added = added,
    removed = removed,
    autoPathedNodes = autoPathed,
    droppedNodes = dropped,
    skippedAscendancyNodes = skippedAsc,
    masteryNoEffect = masteryNoEffect,
  }
end


-- Can this build spend a point on `node`? spec.nodes holds the WHOLE tree, including every
-- other class's ascendancy, class starts and cluster proxies; simulating one of those is not
-- a meaningful what-if and can take the calculator down. Masteries are allocatable only with
-- an effect, so callers that don't supply one pass allowMastery=false.
-- (Ported from pob-mcp upstream b36a9b4.)
function M.is_allocatable(node, allowMastery)
  if type(node) ~= 'table' then return false end
  if (node.type == 'Mastery' or node.isMastery) and not allowMastery then return false end
  if node.type == 'ClassStart' or node.classStartIndex then return false end
  if node.isProxy then return false end
  local asc = node.ascendancyName
  if asc and asc ~= '' then
    local own = build and build.spec and build.spec.curAscendClassName
    if not own or own == '' or asc ~= own then return false end
  end
  return true
end

-- Calculate what-if scenario without persisting changes
-- params: { addNodes?: number[], removeNodes?: number[], masteryEffects?: {[id]=effectId}, useFullDPS?: boolean }
-- Item lines PoB could not turn into modifiers. A line it does not understand
-- contributes nothing, so a substituted item carrying one calculates to a zero
-- delta that looks exactly like a mod that simply does not matter. PoB marks such
-- lines (and the unparsed remainder of partly understood ones) with modLine.extra.
-- (Ported from upstream pob-mcp #61.)
local UNPARSED_LINE_LISTS = {
  'enchantModLines', 'scourgeModLines', 'implicitModLines', 'explicitModLines', 'crucibleModLines',
}
function M.unrecognised_item_lines(item)
  local found = {}
  for _, listName in ipairs(UNPARSED_LINE_LISTS) do
    for _, modLine in ipairs(item[listName] or {}) do
      if type(modLine) == 'table' and modLine.extra then
        local text = tostring(modLine.line or modLine.extra):gsub('{[^}]*}', '')
        table.insert(found, text)
      end
    end
  end
  return found
end

-- params: { addNodes?, removeNodes?, masteryEffects?: {[nodeId]=effectId},
--           repItem?: string (item text), repSlotName?: string (itemsTab slot name),
--           toggleFlask?: number (1-NUM_FLASK_SLOTS) }
-- Returns out, baseOut, unrecognisedLines (repItem lines PoB could not parse, or nil).
function M.calc_with(params)
  if not build or not build.calcsTab then return nil, 'build not initialized' end

  -- Item substitution / flask toggle (ported from upstream pob-mcp #36). Validated
  -- before anything is patched so an error return leaves the build untouched.
  local repItem, repSlotName, toggleFlask, unrecognised = nil, nil, nil, nil
  if params and (params.repItem ~= nil or params.repSlotName ~= nil) then
    if type(params.repItem) ~= 'string' or type(params.repSlotName) ~= 'string' then
      return nil, 'repItem (item text) and repSlotName must be given together'
    end
    if #params.repItem == 0 then return nil, 'repItem text cannot be empty' end
    if #params.repItem > MAX_ITEM_TEXT_LENGTH then
      return nil, string.format('repItem text too long (max %d bytes)', MAX_ITEM_TEXT_LENGTH)
    end
    -- CalcSetup matches repSlotName against itemsTab slot names, not base types; a
    -- name it never matches ("Ring", "Chest") would silently return the unchanged build.
    if not (build.itemsTab and build.itemsTab.slots and build.itemsTab.slots[params.repSlotName]) then
      return nil, 'unknown slot: ' .. params.repSlotName
    end
    local parsed, item = pcall(construct, 'Item', params.repItem)
    if not parsed then return nil, 'invalid item text: ' .. tostring(item) end
    if not item or not item.baseName then return nil, 'failed to parse item' end
    item:NormaliseQuality()
    item:BuildModList()  -- quality moves the item's mods; rebuild as ItemsTab does
    repItem, repSlotName = item, params.repSlotName
    unrecognised = M.unrecognised_item_lines(item)
  end
  if params and params.toggleFlask ~= nil then
    local idx = tonumber(params.toggleFlask)
    if not idx or idx < 1 or idx > NUM_FLASK_SLOTS then
      return nil, string.format('invalid flask index (must be 1-%d)', NUM_FLASK_SLOTS)
    end
    local slot = build.itemsTab and build.itemsTab.slots and build.itemsTab.slots['Flask ' .. tostring(idx)]
    -- The override toggles membership of env.flasks; an item not in the slot would
    -- switch on a flask the character does not carry.
    local flask = slot and slot.selItemId and build.itemsTab.items[slot.selItemId]
    if not flask then return nil, 'no flask equipped in Flask ' .. tostring(idx) end
    toggleFlask = flask
  end

  -- Collect nodes to temporarily add/remove (only unallocated add / allocated remove)
  local toAdd, toRemove = {}, {}
  if params and type(params.addNodes) == 'table' then
    for _, id in ipairs(params.addNodes) do
      local n = build.spec.nodes[tonumber(id)] or build.spec.nodes[tostring(id)]
      if n and not build.spec.allocNodes[n.id] and M.is_allocatable(n, true) then table.insert(toAdd, n) end
    end
  end
  if params and type(params.removeNodes) == 'table' then
    for _, id in ipairs(params.removeNodes) do
      local n = build.spec.nodes[tonumber(id)] or build.spec.nodes[tostring(id)]
      if n and build.spec.allocNodes[n.id] then table.insert(toRemove, n) end
    end
  end

  -- Mastery effects: calcs.initEnv reads each node's modList directly and ignores
  -- override.masteryEffects, so patch the mastery node's sd/modList for the duration
  -- of the calc. Works for an allocated mastery (effect swap) and for a mastery node
  -- being added in this same call (addNodes + its effect). Restored before returning.
  local spec = build.spec
  local tree = spec and spec.tree
  local savedState = {}
  local function restoreMasteries()
    for node, saved in pairs(savedState) do
      node.sd = saved.sd
      node.modList = saved.modList
    end
  end
  if params and type(params.masteryEffects) == 'table' then
    local adding = {}
    for _, n in ipairs(toAdd) do adding[n.id] = true end
    for k, v in pairs(params.masteryEffects) do
      local nodeId   = tonumber(k)
      local effectId = tonumber(v)
      if nodeId and effectId then
        local node = (spec.allocNodes and spec.allocNodes[nodeId]) or (adding[nodeId] and spec.nodes[nodeId]) or nil
        local effect = tree and tree.masteryEffects and tree.masteryEffects[effectId]
        if node and effect and not savedState[node] then
          savedState[node] = { sd = node.sd, modList = node.modList }
          node.sd = effect.sd
          tree:ProcessStats(node)  -- rebuilds node.modList from the new sd
        end
      end
    end
  end

  local calcFunc, baseOut = build.calcsTab:GetMiscCalculator()

  -- Nothing to simulate: return the base calc directly
  if #toAdd == 0 and #toRemove == 0 and next(savedState) == nil and not repItem and not toggleFlask then
    return baseOut, baseOut
  end

  local override = {}
  if #toAdd > 0 then
    override.addNodes = {}
    for _, n in ipairs(toAdd) do override.addNodes[n] = true end
  end
  if #toRemove > 0 then
    override.removeNodes = {}
    for _, n in ipairs(toRemove) do override.removeNodes[n] = true end
  end
  if repItem then override.repSlotName, override.repItem = repSlotName, repItem end
  if toggleFlask then override.toggleFlask = toggleFlask end

  -- Bypass calcFullDPS which runs unconditionally when viewMode=="TREE",
  -- making each call 30+ seconds. calcs.perform correctly sets CombinedDPS.
  local savedViewMode = build.viewMode
  build.viewMode = "CALCULATOR"
  local ok, out = pcall(calcFunc, override, false)
  build.viewMode = savedViewMode
  restoreMasteries()
  if not ok then return nil, 'calc_with failed: ' .. tostring(out) end
  return out, baseOut, unrecognised
end


-- Get basic config values
function M.get_config()
  if not build or not build.configTab then return nil, 'build/config not initialized' end
  -- Return EVERY set config option, not just the four special ones — callers need to
  -- read back what actually landed (set_config used to silently drop everything else).
  local cfg = {}
  local input = build.configTab.input
  if type(input) == 'table' then
    for k, v in pairs(input) do
      local t = type(v)
      if t == 'string' or t == 'number' or t == 'boolean' then cfg[k] = v end
    end
  end
  cfg.bandit = (input and input.bandit) or build.bandit
  cfg.pantheonMajorGod = (input and input.pantheonMajorGod) or build.pantheonMajorGod
  cfg.pantheonMinorGod = (input and input.pantheonMinorGod) or build.pantheonMinorGod
  cfg.enemyLevel = build.configTab.enemyLevel
  return cfg
end

-- PoB's own option table: var -> varData (type, list of {val,label}). Dropdowns store a val
-- that often differs from what the GUI shows (bandit "None" reads "Kill all"; pantheon
-- "TheBrineKing" reads "Soul of the Brine King"). (Ported from pob-mcp upstream 767410d.)
local configVarIndex
local function getConfigVarIndex()
  if configVarIndex then return configVarIndex end
  local ok, varList = pcall(LoadModule, "Modules/ConfigOptions")
  if not ok or type(varList) ~= 'table' then return nil end
  configVarIndex = {}
  for _, varData in ipairs(varList) do
    if varData.var then configVarIndex[varData.var] = varData end
  end
  return configVarIndex
end

-- For a list-type option, accept either the stored val or the GUI label (case-insensitive).
-- Returns (val) for a match, (nil, err) for a list option with no match, or (value) unchanged
-- for anything that is not a list option.
local function resolveListValue(var, value)
  local index = getConfigVarIndex()
  local varData = index and index[var]
  if not varData or varData.type ~= 'list' or value == nil then return value end
  local s = tostring(value)
  local labels = {}
  for _, entry in ipairs(varData.list or {}) do
    if tostring(entry.val) == s then return entry.val end
    if entry.label and tostring(entry.label):lower() == s:lower() then return entry.val end
    table.insert(labels, tostring(entry.label or entry.val) .. ' (' .. tostring(entry.val) .. ')')
  end
  return nil, '"' .. s .. '" is not a valid option for ' .. var .. ' — one of: ' .. table.concat(labels, ', ')
end

function M.config_value_label(var, value)
  local index = getConfigVarIndex()
  local varData = index and index[var]
  if not varData or varData.type ~= 'list' then return nil end
  for _, entry in ipairs(varData.list or {}) do
    if tostring(entry.val) == tostring(value) then return entry.label end
  end
  return nil
end

function M.get_config_labels()
  local cfg, err = M.get_config()
  if not cfg then return nil, err end
  local labels = {}
  for k, v in pairs(cfg) do
    local label = M.config_value_label(k, v)
    if label then labels[k] = label end
  end
  return labels
end

-- Set selected config values and rebuild
function M.set_config(params)
  if not build or not build.configTab then return nil, 'build/config not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  local input = build.configTab.input or {}
  build.configTab.input = input
  local changed = false
  -- Dropdown values may arrive as GUI labels; map them to stored vals before validating.
  for _, k in ipairs({ 'bandit', 'pantheonMajorGod', 'pantheonMinorGod' }) do
    if params[k] ~= nil then
      local v, lerr = resolveListValue(k, params[k])
      if lerr then return nil, lerr end
      params[k] = v
    end
  end
  if params.bandit ~= nil then input.bandit = tostring(params.bandit); changed = true end
  -- Pantheon values MUST be a valid id from data.pantheons (or "None"). An invalid value
  -- poisons the build: CalcSetup.lua skips the lookup only for exactly "None", so any other
  -- unknown value makes data.pantheons[v] = nil and PantheonTools.applySoulMod(nil) crash-loops
  -- every frame (blocking popup in the GUI). Reject up front instead of storing the poison.
  -- Note: these are internal ids (e.g. "Solaris", "Ralakesh"), NOT display names ("Soul of Solaris").
  local function pantheonError(slot, v)
    local ids = {}
    if data and data.pantheons then for id in pairs(data.pantheons) do table.insert(ids, id) end end
    table.sort(ids)
    return slot .. ' "' .. v .. '" is not a valid pantheon id — use "None" or one of: ' ..
           table.concat(ids, ', ') .. ' (internal ids, not display names like "Soul of Solaris")'
  end
  if params.pantheonMajorGod ~= nil then
    local v = tostring(params.pantheonMajorGod)
    if v ~= 'None' and not (data and data.pantheons and data.pantheons[v]) then
      return nil, pantheonError('pantheonMajorGod', v)
    end
    input.pantheonMajorGod = v; changed = true
  end
  if params.pantheonMinorGod ~= nil then
    local v = tostring(params.pantheonMinorGod)
    if v ~= 'None' and not (data and data.pantheons and data.pantheons[v]) then
      return nil, pantheonError('pantheonMinorGod', v)
    end
    input.pantheonMinorGod = v; changed = true
  end
  if params.enemyLevel ~= nil then build.configTab.enemyLevel = tonumber(params.enemyLevel) or build.configTab.enemyLevel; changed = true end

  -- Generic passthrough for every OTHER Config-tab option (charges, conditions, buffs,
  -- enemy state, multipliers...). Previously these were silently DISCARDED while the
  -- caller was told the write succeeded, so sims quietly used stale config.
  --
  -- Validate against the tab's own registry so a typo is a loud error, not a silent no-op.
  -- `varControls` is keyed by every option's var name; `defaultState` carries a value of the
  -- option's expected type (check->boolean, count->number, list/string->string), which is how
  -- we coerce without duplicating ConfigOptions' type table.
  local SPECIAL = { bandit = true, pantheonMajorGod = true, pantheonMinorGod = true, enemyLevel = true, customMods = true }
  local applied, rejected = {}, {}

  -- Custom Modifiers (ported from upstream pob-mcp #47). Current PoB keeps them as
  -- named groups per config set (configSet.customModsList); older PoB reads
  -- input.customMods. Write a dedicated "pob-mcp" group so the user's own groups
  -- are never overwritten (an empty string removes ours), and report lines PoB
  -- cannot parse instead of silently dropping them.
  if params.customMods ~= nil then
    local value = params.customMods
    if type(value) ~= 'string' then
      return nil, 'customMods expects a string of modifier lines'
    end
    local tab = build.configTab
    local set = tab.configSets and tab.configSets[tab.activeConfigSetId]
    if set and set.customModsList then
      local block
      for i, blk in ipairs(set.customModsList) do
        if blk.title == 'pob-mcp' then
          block = blk
          if value == '' then table.remove(set.customModsList, i) end
          break
        end
      end
      if value ~= '' then
        if not block then
          block = { title = 'pob-mcp', enabled = true, text = '' }
          table.insert(set.customModsList, block)
        end
        block.text, block.enabled = value, true
      end
      if #set.customModsList == 0 then
        table.insert(set.customModsList, { title = 'Default', enabled = true, text = '' })
      end
      if tab.UpdateCustomModsControls then pcall(function() tab:UpdateCustomModsControls() end) end
    else
      input.customMods = value
    end
    local unparsed = {}
    for line in value:gmatch('([^\n]*)\n?') do
      local stripped = line:match('^%s*(.-)%s*$')
      if stripped ~= '' then
        local mods, extra = modLib.parseMod(stripped)
        if not mods or extra then table.insert(unparsed, stripped) end
      end
    end
    applied.customMods = value
    if #unparsed > 0 then rejected.customModsUnparsed = unparsed end
    changed = true
  end
  for k, v in pairs(params) do
    if not SPECIAL[k] then
      local known = build.configTab.varControls and build.configTab.varControls[k]
      if not known then
        return nil, 'unknown config option "' .. tostring(k) .. '" (must match a Config tab var name, e.g. multiplierWitheredStackCount, minionbuffUnholyMight, usePowerCharges)'
      end
      local def = build.configTab.defaultState and build.configTab.defaultState[k]
      local dt = type(def)
      if v == '__unset__' then
        -- Clear an option back to PoB's default (ported from upstream pob-mcp #42).
        input[k] = nil
        applied[k] = '__unset__'
        changed = true
        goto continue
      end
      local lv, lerr = resolveListValue(k, v)
      if lerr then return nil, lerr end
      v = lv
      if dt == 'boolean' then
        input[k] = (v == true or v == 'true' or v == 1)
      elseif dt == 'number' then
        local n = tonumber(v)
        if not n then return nil, 'config option "' .. k .. '" expects a number, got ' .. tostring(v) end
        input[k] = n
      elseif v == nil then
        input[k] = nil
      else
        input[k] = tostring(v)
      end
      applied[k] = input[k]
      changed = true
    end
    ::continue::
  end

  if changed then
    -- Mirror what the GUI does on a control change: refresh controls (so the visible tab
    -- matches), rebuild the mod list, and flag the build dirty so outputs recompute.
    if build.configTab.UpdateControls then pcall(function() build.configTab:UpdateControls() end) end
    if build.configTab.BuildModList then build.configTab:BuildModList() end
    build.buildFlag = true
  end
  M.get_main_output()
  return { applied = applied, rejected = next(rejected) and rejected or nil }
end


-- Skills API
function M.get_skills()
  if not build or not build.skillsTab or not build.calcsTab then return nil, 'skills not initialized' end
  local groups = {}
  for idx, g in ipairs(build.skillsTab.socketGroupList or {}) do
    local names = {}
    if g.displaySkillList then
      for _, eff in ipairs(g.displaySkillList) do
        if eff and eff.activeEffect and eff.activeEffect.grantedEffect then
          table.insert(names, eff.activeEffect.grantedEffect.name)
        end
      end
    end
    local gems = {}
    if g.gemList then
      for gemIdx, gem in ipairs(g.gemList) do
        local grantedEffect = gem.grantedEffect or (gem.gemData and gem.gemData.grantedEffect)
        local isSupport = grantedEffect ~= nil and grantedEffect.support == true
        table.insert(gems, {
          index = gemIdx,
          name = gem.nameSpec or '?',
          level = gem.level or 1,
          quality = gem.quality or 0,
          enabled = gem.enabled ~= false,
          is_support = isSupport,
        })
      end
    end
    table.insert(groups, {
      index = idx,
      label = g.label,
      slot = g.slot,
      enabled = g.enabled,
      includeInFullDPS = g.includeInFullDPS,
      mainActiveSkill = g.mainActiveSkill,
      skills = names,
      gems = gems,
    })
  end
  local result = {
    mainSocketGroup = build.mainSocketGroup,
    calcsSkillNumber = build.calcsTab.input and build.calcsTab.input.skill_number or nil,
    groups = groups,
  }
  return result
end

function M.set_main_selection(params)
  if not build or not build.skillsTab or not build.calcsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if params.mainSocketGroup ~= nil then
    build.mainSocketGroup = tonumber(params.mainSocketGroup) or build.mainSocketGroup
  end
  local g = build.skillsTab.socketGroupList[build.mainSocketGroup]
  if not g then return nil, 'invalid mainSocketGroup' end
  if params.mainActiveSkill ~= nil then
    g.mainActiveSkill = tonumber(params.mainActiveSkill) or g.mainActiveSkill
  end
  if params.skillPart ~= nil then
    local idx = g.mainActiveSkill or 1
    local src = g.displaySkillList and g.displaySkillList[idx] and g.displaySkillList[idx].activeEffect and g.displaySkillList[idx].activeEffect.srcInstance
    if src then src.skillPart = tonumber(params.skillPart) end
  end
  -- Keep calcsTab in sync: use active group index
  build.calcsTab.input.skill_number = build.mainSocketGroup
  M.get_main_output()
  return true
end

-- Items API
function M.add_item_text(params)
  if not build or not build.itemsTab then return nil, 'items not initialized' end
  if type(params) ~= 'table' or type(params.text) ~= 'string' then return nil, 'missing text' end

  -- Validate input to prevent potential issues
  if #params.text == 0 then return nil, 'item text cannot be empty' end
  if #params.text > MAX_ITEM_TEXT_LENGTH then
    return nil, string.format('item text too long (max %d bytes)', MAX_ITEM_TEXT_LENGTH)
  end

  -- Use pcall to safely handle item creation
  -- An unknown slot used to be skipped silently: the item was added unequipped
  -- and the call reported success. Check it before changing anything.
  if params.slotName ~= nil and not build.itemsTab.slots[tostring(params.slotName)] then
    return nil, 'slot not found: ' .. tostring(params.slotName)
  end

  local ok, item = pcall(construct, 'Item', params.text)
  if not ok then return nil, 'invalid item text: ' .. tostring(item) end
  if not item or not item.baseName then return nil, 'failed to parse item' end

  item:NormaliseQuality()
  -- Bug 4: When slotName is provided, force noAutoEquip so AddItem does not auto-equip
  -- to a different slot (e.g. Flask 5 instead of Flask 4). We will explicitly set the
  -- target slot below.
  local noAutoEquip = params.noAutoEquip == true or (params.slotName ~= nil)
  build.itemsTab:AddItem(item, noAutoEquip)
  if params.slotName then
    local slot = tostring(params.slotName)
    if build.itemsTab.slots[slot] then
      build.itemsTab.slots[slot]:SetSelItemId(item.id)
      build.itemsTab:PopulateSlots()
    end
  end
  build.itemsTab:AddUndoState()
  build.buildFlag = true
  M.get_main_output()
  return { id = item.id, name = item.name, slot = params.slotName or item:GetPrimarySlot() }
end

-- Clear (unequip) an item from a specific slot
-- params: { slotName: string }
function M.clear_item_slot(params)
  if not build or not build.itemsTab then return nil, 'items not initialized' end
  if type(params) ~= 'table' or type(params.slotName) ~= 'string' then return nil, 'slotName required' end
  local slot = build.itemsTab.slots[params.slotName]
  if not slot then return nil, 'slot not found: ' .. params.slotName end
  slot:SetSelItemId(0)
  build.itemsTab:PopulateSlots()
  build.itemsTab:AddUndoState()
  build.buildFlag = true
  M.get_main_output()
  return { slot = params.slotName, cleared = true }
end

-- Put a slot back to an existing item and delete scratch items, e.g. after a
-- compare that equipped candidates one at a time via add_item_text. Restoring by
-- id keeps the original item (no duplicate copy), and deleting the candidates
-- leaves the item list as it was.
-- params: { slotName: string, itemId: number (0 = empty), deleteIds?: number[] }
function M.restore_item_slot(params)
  if not build or not build.itemsTab then return nil, 'items not initialized' end
  if type(params) ~= 'table' or type(params.slotName) ~= 'string' then return nil, 'slotName required' end
  local it = build.itemsTab
  local slot = it.slots[params.slotName]
  if not slot then return nil, 'slot not found: ' .. params.slotName end
  local itemId = tonumber(params.itemId) or 0
  if itemId ~= 0 and not it.items[itemId] then return nil, 'no item with id ' .. tostring(itemId) end
  slot:SetSelItemId(itemId)
  local deleted = {}
  for _, id in ipairs(params.deleteIds or {}) do
    id = tonumber(id)
    if id and id ~= itemId and it.items[id] then
      it:DeleteItem(it.items[id], true)
      table.insert(deleted, id)
    end
  end
  it:PopulateSlots()
  it:AddUndoState()
  build.buildFlag = true
  M.get_main_output()
  return { slot = params.slotName, itemId = itemId, deleted = deleted }
end

function M.set_flask_active(params)
  if not build or not build.itemsTab then return nil, 'items not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  local idx = tonumber(params.index)
  local active = params.active == true
  if not idx or idx < 1 or idx > NUM_FLASK_SLOTS then
    return nil, string.format('invalid flask index (must be 1-%d)', NUM_FLASK_SLOTS)
  end
  local slotName = 'Flask ' .. tostring(idx)
  if not build.itemsTab.activeItemSet or not build.itemsTab.activeItemSet[slotName] then return nil, 'slot not found' end
  -- ⚠ The calc reads the flask's active state off the SLOT CONTROL, not the item-set entry:
  -- CalcSetup.lua iterates `build.itemsTab.orderedSlots` and tests `slot.active` to populate
  -- env.flasks. Writing only activeItemSet[slotName].active left the calc untouched, so this
  -- tool reported success while flask effects never applied (armour/EHP/PDR unchanged either
  -- way). Set the slot control, and keep the item-set flag in sync for persistence.
  build.itemsTab.activeItemSet[slotName].active = active
  local slotCtrl = build.itemsTab.slots and build.itemsTab.slots[slotName]
  if slotCtrl then
    slotCtrl.active = active
  else
    return nil, 'flask slot control not found for ' .. slotName
  end
  build.itemsTab:AddUndoState()
  build.buildFlag = true
  M.get_main_output()
  return true
end


-- Get equipped items summary
function M.get_items()
  if not build or not build.itemsTab then return nil, 'items not initialized' end
  local itemsTab = build.itemsTab
  local result = { }
  -- Prefer orderedSlots for deterministic order
  local ordered = itemsTab.orderedSlots or {}
  local seen = {}
  local function add_slot(slotName)
    if seen[slotName] then return end
    seen[slotName] = true
    local slotCtrl = itemsTab.slots[slotName]
    if not slotCtrl then return end
    local selId = slotCtrl.selItemId or 0
    local entry = { slot = slotName, id = selId }
    if selId > 0 then
      local it = itemsTab.items[selId]
      if it then
        entry.name = it.name
        entry.baseName = it.baseName
        entry.type = it.type
        entry.rarity = it.rarity
        entry.raw = it.raw
      end
    end
    -- Flask/Tincture activation flag stored in activeItemSet
    local set = itemsTab.activeItemSet
    if set and set[slotName] and set[slotName].active ~= nil then
      entry.active = set[slotName].active and true or false
    end
    table.insert(result, entry)
  end
  for _, slot in ipairs(ordered) do
    if slot and slot.slotName then add_slot(slot.slotName) end
  end
  -- Add any remaining slots not in ordered list
  for slotName, _ in pairs(itemsTab.slots or {}) do add_slot(slotName) end
  return result
end


-- Skill/Gem Creation and Modification API

-- Create a new socket group
-- params: { label?: string, slot?: string, enabled?: boolean, includeInFullDPS?: boolean }
function M.create_socket_group(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then params = {} end

  local socketGroup = {
    label = params.label or '',
    slot = params.slot,
    enabled = params.enabled ~= false,
    includeInFullDPS = params.includeInFullDPS == true,
    gemList = {},
    mainActiveSkill = 1,
    mainActiveSkillCalcs = 1,
  }

  -- Get the active skill set
  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end

  -- Add to socket group list
  table.insert(skillSet.socketGroupList, socketGroup)
  local index = #skillSet.socketGroupList

  -- Process the socket group
  if build.skillsTab.ProcessSocketGroup then
    build.skillsTab:ProcessSocketGroup(socketGroup)
  end

  build.buildFlag = true
  M.get_main_output()

  return { index = index, label = socketGroup.label }
end

-- Add a gem to a socket group
-- params: { groupIndex: number, gemName: string, level?: number, quality?: number, qualityId?: string, enabled?: boolean }
function M.add_gem(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if not params.groupIndex or not params.gemName then return nil, 'missing groupIndex or gemName' end

  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end

  local groupIndex = tonumber(params.groupIndex)
  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found at index ' .. tostring(groupIndex) end

  -- Create gem instance
  local gemInstance = {
    nameSpec = tostring(params.gemName),
    level = tonumber(params.level) or 20,
    quality = tonumber(params.quality) or 0,
    qualityId = params.qualityId or 'Default',
    enabled = params.enabled ~= false,
    enableGlobal1 = true,
    enableGlobal2 = false,
    count = tonumber(params.count) or 1,
  }

  -- Try to find gem data
  if build.data and build.data.gems then
    for _, gemData in pairs(build.data.gems) do
      if gemData.name == gemInstance.nameSpec or gemData.nameSpec == gemInstance.nameSpec then
        gemInstance.gemId = gemData.id
        if gemData.grantedEffect then
          gemInstance.skillId = gemData.grantedEffect.id
        elseif gemData.grantedEffectId then
          gemInstance.skillId = gemData.grantedEffectId
        end
        gemInstance.gemData = gemData
        break
      end
    end
  end

  table.insert(socketGroup.gemList, gemInstance)
  local gemIndex = #socketGroup.gemList

  if build.skillsTab.ProcessSocketGroup then
    build.skillsTab:ProcessSocketGroup(socketGroup)
  end

  build.buildFlag = true
  M.get_main_output()

  return { gemIndex = gemIndex, name = gemInstance.nameSpec }
end

-- Set gem level
-- params: { groupIndex: number, gemIndex: number, level: number }
function M.set_gem_level(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if not params.groupIndex or not params.gemIndex or not params.level then
    return nil, 'missing groupIndex, gemIndex, or level'
  end

  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end

  local groupIndex = tonumber(params.groupIndex)
  local gemIndex = tonumber(params.gemIndex)
  local level = tonumber(params.level)

  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found' end

  local gemInstance = socketGroup.gemList[gemIndex]
  if not gemInstance then return nil, 'gem not found' end

  if level < 1 or level > 40 then return nil, 'invalid level (must be 1-40)' end

  gemInstance.level = level

  if build.skillsTab.ProcessSocketGroup then
    build.skillsTab:ProcessSocketGroup(socketGroup)
  end

  build.buildFlag = true
  M.get_main_output()

  return true
end

-- Set gem quality
-- params: { groupIndex: number, gemIndex: number, quality: number, qualityId?: string }
function M.set_gem_quality(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if not params.groupIndex or not params.gemIndex or not params.quality then
    return nil, 'missing groupIndex, gemIndex, or quality'
  end

  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end

  local groupIndex = tonumber(params.groupIndex)
  local gemIndex = tonumber(params.gemIndex)
  local quality = tonumber(params.quality)

  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found' end

  local gemInstance = socketGroup.gemList[gemIndex]
  if not gemInstance then return nil, 'gem not found' end

  if quality < 0 or quality > 23 then return nil, 'invalid quality (must be 0-23)' end

  gemInstance.quality = quality
  if params.qualityId then
    gemInstance.qualityId = tostring(params.qualityId)
  end

  if build.skillsTab.ProcessSocketGroup then
    build.skillsTab:ProcessSocketGroup(socketGroup)
  end

  build.buildFlag = true
  M.get_main_output()

  return true
end

-- Remove a socket group
-- params: { groupIndex: number }
function M.remove_skill(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if not params.groupIndex then return nil, 'missing groupIndex' end

  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end

  local groupIndex = tonumber(params.groupIndex)
  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found' end

  -- Don't allow removing special groups with sources
  if socketGroup.source then
    return nil, 'cannot remove special socket groups (item/node granted skills)'
  end

  table.remove(skillSet.socketGroupList, groupIndex)

  build.buildFlag = true
  M.get_main_output()

  return true
end

-- Remove a gem from a socket group
-- params: { groupIndex: number, gemIndex: number }
function M.remove_gem(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if not params.groupIndex or not params.gemIndex then
    return nil, 'missing groupIndex or gemIndex'
  end

  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end

  local groupIndex = tonumber(params.groupIndex)
  local gemIndex = tonumber(params.gemIndex)

  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found' end

  local gemInstance = socketGroup.gemList[gemIndex]
  if not gemInstance then return nil, 'gem not found' end

  table.remove(socketGroup.gemList, gemIndex)

  if build.skillsTab.ProcessSocketGroup then
    build.skillsTab:ProcessSocketGroup(socketGroup)
  end

  build.buildFlag = true
  M.get_main_output()

  return true
end


-- Search for passive tree nodes by keyword
-- params: { keyword: string, nodeType?: string ('normal'|'notable'|'keystone'), maxResults?: number, includeAllocated?: boolean }
-- Return the current state of a single passive node, including any stat
-- transformations applied by socketed Timeless Jewels (Lethal Pride, etc.).
-- PoB computes these in PassiveSpec:BuildAllDependsAndPathsFor — by the time
-- we read node.sd here, it already reflects the transformed text.
--
-- Returns a flat structure:
--   { id, dn, type, allocated, sd, conqueredBy = {seed, conqueror_type} | nil }
--
-- dn is the (possibly transformed) display name. sd is the array of
-- (possibly transformed) stat description lines. conqueredBy is set only when
-- the node is being transformed by a Timeless Jewel; it indicates which one.
function M.get_node_state(params)
  if not build or not build.spec then return nil, 'build/spec not initialized' end
  if type(params) ~= 'table' then return nil, 'missing params' end
  local nodeId = params.node_id or params.nodeId
  if not nodeId then return nil, 'missing node_id' end
  -- node IDs may arrive as strings; PoB indexes by numeric ID
  local idNum = tonumber(nodeId)
  if not idNum then return nil, 'node_id must be numeric' end

  local node = build.spec.nodes and build.spec.nodes[idNum]
  if not node then return nil, 'node not found: ' .. tostring(nodeId) end

  local allocated = build.spec.allocNodes and build.spec.allocNodes[idNum] ~= nil

  local nType = 'normal'
  if node.isKeystone then nType = 'keystone'
  elseif node.isNotable then nType = 'notable'
  elseif node.isJewelSocket then nType = 'jewel'
  elseif node.isMultipleChoiceOption then nType = 'mastery'
  elseif node.ascendancyName then nType = 'ascendancy'
  end

  -- Copy stat descriptions defensively; PoB may reuse the underlying table.
  local sd = {}
  if type(node.sd) == 'table' then
    for i, line in ipairs(node.sd) do sd[i] = line end
  end

  local conqueredBy = nil
  if node.conqueredBy then
    local cq = node.conqueredBy
    conqueredBy = {
      seed = cq.id,
      conqueror_type = cq.conqueror and cq.conqueror.type or nil,
    }
  end

  return {
    id = idNum,
    dn = node.dn or node.name,
    type = nType,
    allocated = allocated,
    sd = sd,
    conqueredBy = conqueredBy,
    ascendancyName = node.ascendancyName,
  }
end

-- Tabulate the modifiers contributing to a given stat, with source
-- attribution. Uses the live calc env's player (or minion) modDB and
-- ModStore:Tabulate to enumerate each contributing modifier's value, type
-- (BASE/INC/MORE/OVERRIDE/FLAG), and source ("Tree:nodeId", item name, etc).
--
-- Accuracy note: a nil config is used, so only UNCONDITIONAL modifiers are
-- captured. This is complete for defensive/attribute stats (Life, resists,
-- Strength, Armour, EnergyShield, regen, etc.) but INCOMPLETE for damage and
-- other skill-conditional stats, where mods depend on the active skill's
-- config. The caller is told this so it can scope expectations.
function M.get_stat_breakdown(params)
  if not build or not build.calcsTab then return nil, 'build not initialized' end
  if type(params) ~= 'table' then return nil, 'missing params' end
  local statName = params.stat or params.name
  if type(statName) ~= 'string' or statName == '' then
    return nil, 'missing stat name'
  end

  if build.calcsTab.BuildOutput then
    pcall(build.calcsTab.BuildOutput, build.calcsTab)
  end
  local env = build.calcsTab.mainEnv
  if not env then return nil, 'no calc env available' end

  local actorName = (params.actor == 'minion') and 'minion' or 'player'
  local actor = env[actorName]
  if not actor then return nil, 'no actor ' .. actorName end

  -- Choose the modifier store + config:
  --   default            -> actor.modDB with nil cfg (unconditional mods only)
  --   use_skill_config    -> the MAIN skill's skillModList + skillCfg, which
  --                          captures skill-conditional mods (damage, speed,
  --                          crit, etc.) for that specific skill.
  local store, cfg, configMode, configNote
  if params.use_skill_config then
    local skill = actor.mainSkill
    if not skill or not skill.skillModList or not skill.skillCfg then
      return nil, 'no main skill / skill config available for actor ' .. actorName
    end
    store = skill.skillModList
    cfg = skill.skillCfg
    configMode = 'skill'
    local ge = skill.activeEffect and skill.activeEffect.grantedEffect
    configNote = ge and ge.name or 'main skill'
  else
    store = actor.modDB
    cfg = nil
    configMode = 'global'
    if not store then return nil, 'no modDB for actor ' .. actorName end
  end

  local contributions = {}
  local modTypes = { 'BASE', 'INC', 'MORE', 'OVERRIDE', 'FLAG' }
  for _, modType in ipairs(modTypes) do
    local ok, tab = pcall(function() return store:Tabulate(modType, cfg, statName) end)
    if ok and type(tab) == 'table' then
      for _, entry in ipairs(tab) do
        local mod = entry.mod
        local v = entry.value
        -- Keep only JSON-safe scalar values; skip table-valued (LIST) mods.
        local vt = type(v)
        if vt == 'number' or vt == 'boolean' or vt == 'string' then
          table.insert(contributions, {
            modType = modType,
            value = v,
            source = (mod and mod.source) or '?',
            name = (mod and mod.name) or statName,
            flags = (mod and mod.flags) or 0,
          })
        end
      end
    end
  end

  -- Aggregate inc-sum / more-product for this mod name (the inc-vs-more
  -- diagnosis). Single mod name only — not the full damage stat set.
  local incSum, moreProduct
  pcall(function() incSum = store:Sum('INC', cfg, statName) end)
  pcall(function() moreProduct = store:More(cfg, statName) end)

  local output = build.calcsTab.mainOutput
  local outVal = nil
  if output and type(output[statName]) ~= 'nil' then
    outVal = output[statName]
  end

  return {
    stat = statName,
    actor = actorName,
    config = configMode,
    config_note = configNote,
    output_value = outVal,
    inc_sum = incSum,
    more_multiplier = moreProduct,
    contributions = contributions,
  }
end

-- Strip PoB console color codes (^7, ^xRRGGBB) from a display string.
local function stripColorCodes(s)
  if type(s) ~= 'string' then return s end
  s = s:gsub('%^[xX]%x%x%x%x%x%x', '')
  s = s:gsub('%^%d', '')
  return s
end

-- Keys that hold heavy object refs / potential cycles — never recurse into them.
local BREAKDOWN_SKIP_KEYS = {
  item = true, modList = true, cfg = true, actor = true, env = true,
  skill = true, mainSkill = true, parent = true, mod = true,
}

-- Flatten one of PoB's heterogeneous breakdown entries into display text
-- lines. Handles: plain strings, nested string arrays, `.label`, `.slots`
-- (per-source rows), `.rowList`/`.colList` (table displays), and generic
-- scalar named fields. Skips heavy object refs. Depth-guarded.
local function flattenBreakdown(entry, lines, indent, depth)
  depth = depth or 0
  indent = indent or ''
  if depth > 6 then return end
  local t = type(entry)
  if t == 'string' then
    local s = stripColorCodes(entry)
    if s and s:gsub('%s', '') ~= '' then table.insert(lines, indent .. s) end
    return
  elseif t == 'number' or t == 'boolean' then
    table.insert(lines, indent .. tostring(entry))
    return
  elseif t ~= 'table' then
    return
  end

  if type(entry.label) == 'string' then
    table.insert(lines, indent .. stripColorCodes(entry.label))
  end

  -- array part (the common multiplier-chain lines)
  for _, v in ipairs(entry) do
    flattenBreakdown(v, lines, indent, depth + 1)
  end

  -- per-source slot rows
  if type(entry.slots) == 'table' then
    for _, slot in ipairs(entry.slots) do
      if type(slot) == 'table' then
        local src = stripColorCodes(tostring(slot.sourceName or slot.source or '?'))
        local parts = { indent .. '  ' .. src .. ':' }
        if slot.base ~= nil then table.insert(parts, ' base ' .. tostring(slot.base)) end
        if slot.inc then table.insert(parts, stripColorCodes(tostring(slot.inc))) end
        if slot.more then table.insert(parts, stripColorCodes(tostring(slot.more))) end
        if slot.total ~= nil then table.insert(parts, ' = ' .. stripColorCodes(tostring(slot.total))) end
        table.insert(lines, table.concat(parts))
      end
    end
  end

  -- table display (rowList + colList)
  if type(entry.rowList) == 'table' and type(entry.colList) == 'table' then
    local cols = {}
    for _, col in ipairs(entry.colList) do
      if type(col) == 'table' and col.key then table.insert(cols, col) end
    end
    for _, row in ipairs(entry.rowList) do
      if type(row) == 'table' then
        local cells = {}
        for _, col in ipairs(cols) do
          local val = row[col.key]
          if val ~= nil then
            local label = col.label and stripColorCodes(tostring(col.label)) or col.key
            table.insert(cells, label .. '=' .. stripColorCodes(tostring(val)))
          end
        end
        if #cells > 0 then table.insert(lines, indent .. '  ' .. table.concat(cells, '  ')) end
      end
    end
  end

  -- generic scalar named fields not handled above (surfaces unexpected shapes)
  for k, v in pairs(entry) do
    if type(k) == 'string' and not BREAKDOWN_SKIP_KEYS[k]
       and k ~= 'label' and k ~= 'slots' and k ~= 'rowList' and k ~= 'colList' then
      local vt = type(v)
      if vt == 'string' then
        local s = stripColorCodes(v)
        if s and s:gsub('%s', '') ~= '' then table.insert(lines, indent .. k .. ': ' .. s) end
      elseif vt == 'number' or vt == 'boolean' then
        table.insert(lines, indent .. k .. ': ' .. tostring(v))
      end
    end
  end
end

-- Surface PoB's own computed breakdown for an output stat (the multiplier
-- chain shown on the Calcs tab): base -> added -> conversion -> increased ->
-- more -> crit -> ailment, etc. Reads the CALCS-mode env that PoB already
-- builds and keeps (build.calcsTab.calcsEnv) — no extra calc run, and no math
-- re-derived on our side; we just flatten PoB's display structure to text.
function M.get_calc_breakdown(params)
  if not build or not build.calcsTab then return nil, 'build not initialized' end
  if type(params) ~= 'table' then params = {} end

  if build.calcsTab.BuildOutput then
    pcall(build.calcsTab.BuildOutput, build.calcsTab)
  end
  local env = build.calcsTab.calcsEnv
  if not env then return nil, 'no CALCS env available (breakdowns require CALCS mode)' end
  local actorName = (params.actor == 'minion') and 'minion' or 'player'
  local actor = env[actorName]
  if not actor then return nil, 'no actor ' .. actorName end
  local bd = actor.breakdown
  if type(bd) ~= 'table' then return nil, 'no breakdown table for actor ' .. actorName end

  -- enumerate available breakdown keys (stats that currently have one).
  -- Skip function values: PoB stores its breakdown.* helper builders (mod,
  -- slot, simple, multiChain, area, dot, critDot, effMult, leech) on the
  -- same table — those are not stat breakdowns.
  local available = {}
  for k, v in pairs(bd) do
    if type(k) == 'string' and type(v) ~= 'function' then
      table.insert(available, k)
    end
  end
  table.sort(available)

  local statName = params.stat or params.name
  if type(statName) ~= 'string' or statName == '' then
    return { available = available }
  end

  local entry = bd[statName]
  if entry == nil then
    return { stat = statName, found = false, available = available }
  end

  local lines = {}
  flattenBreakdown(entry, lines, '', 0)

  local output = build.calcsTab.calcsOutput or {}
  local outVal = nil
  if type(output[statName]) ~= 'nil' then outVal = output[statName] end

  return {
    stat = statName,
    found = true,
    actor = actorName,
    output_value = outVal,
    lines = lines,
  }
end

function M.search_nodes(params)
  if not build or not build.spec then return nil, 'build/spec not initialized' end
  if type(params) ~= 'table' or type(params.keyword) ~= 'string' then
    return nil, 'missing or invalid keyword'
  end

  local keyword = params.keyword:lower()
  local nodeType = params.nodeType and params.nodeType:lower() or nil
  if nodeType == "any" or nodeType == "" then nodeType = nil end
  local maxResults = tonumber(params.maxResults) or 50
  local includeAllocated = params.includeAllocated ~= false

  local results = {}
  local count = 0

  -- Get allocated nodes set for quick lookup
  local allocatedSet = {}
  if build.spec.allocNodes then
    for id, _ in pairs(build.spec.allocNodes) do
      allocatedSet[id] = true
    end
  end

  -- Search through all nodes
  for id, node in pairs(build.spec.nodes) do
    -- Collect every match, then sort and truncate: stopping the unordered pairs()
    -- walk at maxResults returned an arbitrary subset that changed between loads.

    -- Skip if already allocated and we don't want allocated nodes
    if not includeAllocated and allocatedSet[id] then
      goto continue
    end

    -- Filter by node type if specified
    if nodeType then
      local nType = 'normal'
      if node.isKeystone then nType = 'keystone'
      elseif node.isNotable then nType = 'notable'
      elseif node.isJewelSocket then nType = 'jewel'
      elseif node.isMultipleChoiceOption then nType = 'mastery'
      elseif node.ascendancyName then nType = 'ascendancy'
      end
      if nType ~= nodeType then goto continue end
    end

    -- Check if keyword matches name
    local matches = false
    if node.name and node.name:lower():find(keyword, 1, true) then
      matches = true
    end

    -- Check if keyword matches stats/modifiers
    if not matches and node.sd then
      for _, stat in ipairs(node.sd) do
        if type(stat) == 'string' and stat:lower():find(keyword, 1, true) then
          matches = true
          break
        end
      end
    end

    -- Check modifiers list
    if not matches and node.modList then
      for _, mod in ipairs(node.modList) do
        local modStr = tostring(mod)
        if modStr:lower():find(keyword, 1, true) then
          matches = true
          break
        end
      end
    end

    if matches then
      local nodeType = 'normal'
      if node.isKeystone then nodeType = 'keystone'
      elseif node.isNotable then nodeType = 'notable'
      elseif node.isJewelSocket then nodeType = 'jewel'
      elseif node.isMultipleChoiceOption then nodeType = 'mastery'
      elseif node.ascendancyName then nodeType = 'ascendancy'
      end

      local stats = {}
      if node.sd then
        for _, stat in ipairs(node.sd) do
          if type(stat) == 'string' then
            table.insert(stats, stat)
          end
        end
      end

      table.insert(results, {
        id = id,
        name = node.name or 'Unnamed',
        type = nodeType,
        stats = stats,
        allocated = allocatedSet[id] == true,
        x = node.x,
        y = node.y,
        orbit = node.orbit,
        orbitIndex = node.orbitIndex,
        ascendancyName = node.ascendancyName,
        -- Blight notables sit off the tree and are reached by anointing, not by
        -- spending a point; callers need to tell them apart from real nodes.
        isBlighted = node.isBlighted == true,
      })
      count = count + 1
    end

    ::continue::
  end

  -- Sort results: keystones first, then notables, then normal
  table.sort(results, function(a, b)
    local typeOrder = { keystone = 1, notable = 2, jewel = 3, mastery = 4, ascendancy = 5, normal = 6 }
    local aOrder = typeOrder[a.type] or 99
    local bOrder = typeOrder[b.type] or 99
    if aOrder ~= bOrder then
      return aOrder < bOrder
    end
    if (a.name or '') ~= (b.name or '') then
      return (a.name or '') < (b.name or '')
    end
    return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
  end)
  while #results > maxResults do table.remove(results) end

  return { nodes = results, count = #results }
end


-- ============================================================
-- Spec (passive tree spec) management
-- ============================================================

local function spec_info(spec, index, activeIndex)
  return {
    index = index,
    title = strip_colors(spec.title or ('Spec ' .. tostring(index))),
    className = spec.curClassName or 'Unknown',
    ascendClassName = spec.curAscendClassName or 'None',
    nodeCount = spec.allocNodes and (function() local n=0; for _ in pairs(spec.allocNodes) do n=n+1 end; return n end)() or 0,
    treeVersion = spec.treeVersion,
    active = (index == activeIndex),
  }
end

local function get_spec_list()
  if not build or not build.treeTab then return nil, 'build not initialized' end
  local tt = build.treeTab
  local specs = tt.specList or {}
  local activeIdx = tt.activeSpec or 1
  local result = {}
  for i, spec in ipairs(specs) do
    table.insert(result, spec_info(spec, i, activeIdx))
  end
  return { specs = result, activeSpec = activeIdx }
end

function M.list_specs()
  return get_spec_list()
end

function M.select_spec(index)
  if not build or not build.treeTab then return nil, 'build not initialized' end
  local tt = build.treeTab
  local specs = tt.specList or {}
  if not specs[index] then return nil, 'spec index out of range: ' .. tostring(index) end
  -- SetActiveSpec also re-sockets each spec's own jewels and refreshes item slots;
  -- assigning activeSpec/build.spec alone kept the previous spec's jewels.
  local ok = tt.SetActiveSpec and pcall(tt.SetActiveSpec, tt, index)
  if not ok then
    tt.activeSpec = index
    build.spec = specs[index]
  end
  build.buildFlag = true
  M.get_main_output()
  return get_spec_list()
end

function M.create_spec(params)
  if not build or not build.treeTab then return nil, 'build not initialized' end
  local tt = build.treeTab
  local specs = tt.specList or {}
  -- Build a REAL PassiveSpec via PoB's own constructor + copy pattern (TreeTab.lua:599-602),
  -- NOT a hand-fabricated table. A plain table omits fields a genuine spec has (jewels, nodes,
  -- allocNodes, hashOverrides, ...); native code that iterates every spec then crashes — e.g.
  -- ItemsTab:DeleteItem does pairs(spec.jewels) during import's clear-items step and throws on
  -- a fake spec, corrupting the import (root-caused 2026-07-09).
  local newSpec
  if params and params.copyFrom and specs[params.copyFrom] then
    local src = specs[params.copyFrom]
    newSpec = construct("PassiveSpec", build, src.treeVersion)
    newSpec.title = params.title or ((src.title or 'Default') .. ' (copy)')
    newSpec.jewels = copyTable(src.jewels)
    newSpec:RestoreUndoState(src:CreateUndoState(), src.treeVersion)
    -- As TreeTab:ConvertToVersion does: cluster-jewel subgraph nodes (ids >= 65536)
    -- and nodes reached through them are only queued by ImportFromNodeList and get
    -- allocated here. Without it a copied spec silently lost them (seen live: two
    -- jewel sockets and five cluster nodes missing, -44% FullDPS).
    if newSpec.BuildClusterJewelGraphs then newSpec:BuildClusterJewelGraphs() end
  else
    newSpec = construct("PassiveSpec", build, latestTreeVersion)
    newSpec.title = (params and params.title) or ('Spec ' .. tostring(#specs + 1))
  end
  table.insert(specs, newSpec)
  tt.specList = specs
  local newIdx = #specs
  if params and params.activate then
    tt.activeSpec = newIdx
    build.spec = newSpec
    M.get_main_output()
  end
  return get_spec_list()
end

function M.delete_spec(index)
  if not build or not build.treeTab then return nil, 'build not initialized' end
  local tt = build.treeTab
  local specs = tt.specList or {}
  if #specs <= 1 then return nil, 'cannot delete the last spec' end
  if not specs[index] then return nil, 'spec index out of range: ' .. tostring(index) end
  table.remove(specs, index)
  -- Adjust active spec index if needed
  if tt.activeSpec >= index and tt.activeSpec > 1 then
    tt.activeSpec = tt.activeSpec - 1
  end
  build.spec = specs[tt.activeSpec]
  M.get_main_output()
  return get_spec_list()
end

function M.rename_spec(index, title)
  if not build or not build.treeTab then return nil, 'build not initialized' end
  local tt = build.treeTab
  local specs = tt.specList or {}
  if not specs[index] then return nil, 'spec index out of range: ' .. tostring(index) end
  specs[index].title = tostring(title)
  return get_spec_list()
end


-- ============================================================
-- Item set management
-- ============================================================

local function itemset_info(set, id, activeId)
  return {
    id = id,
    title = strip_colors(set.title or ('Item Set ' .. tostring(id))),
    useSecondWeaponSet = set.useSecondWeaponSet == true,
    active = (id == activeId),
  }
end

local function get_itemset_list()
  if not build or not build.itemsTab then return nil, 'build not initialized' end
  local it = build.itemsTab
  local sets = it.itemSets or {}
  local order = it.itemSetOrderList or {}
  local activeId = it.activeItemSetId or 1
  local result = {}
  for _, id in ipairs(order) do
    local set = sets[id]
    if set then
      table.insert(result, itemset_info(set, id, activeId))
    end
  end
  return { itemSets = result, activeItemSetId = activeId }
end

function M.list_item_sets()
  return get_itemset_list()
end

function M.select_item_set(id)
  if not build or not build.itemsTab then return nil, 'build not initialized' end
  local it = build.itemsTab
  local sets = it.itemSets or {}
  if not sets[id] then return nil, 'item set id not found: ' .. tostring(id) end
  if it.SetActiveItemSet then
    it:SetActiveItemSet(id)
  else
    it.activeItemSetId = id
    it.activeItemSet = sets[id]
  end
  build.buildFlag = true
  M.get_main_output()
  return get_itemset_list()
end

function M.create_item_set(params)
  if not build or not build.itemsTab then return nil, 'build not initialized' end
  local it = build.itemsTab
  local sets = it.itemSets or {}
  local order = it.itemSetOrderList or {}

  -- Generate a unique numeric ID
  local newId = 1
  while sets[newId] do
    newId = newId + 1
  end

  -- Use PoB's own NewItemSet so all slot entries are properly initialised.
  -- copyTable skipped the sync between live slot.selItemId and the stored
  -- itemSet data, producing an effectively-empty copy.
  local newSet
  if it.NewItemSet then
    newSet = it:NewItemSet(newId)  -- registers in it.itemSets[newId], zeroes all slots
  else
    newSet = { id = newId }
    for slotName, slot in pairs(it.slots or {}) do
      if not slot.nodeId then
        newSet[slotName] = { selItemId = 0 }
      end
    end
    sets[newId] = newSet
  end

  newSet.title = (params and params.title) or ('Item Set ' .. tostring(newId))

  -- Copy slot assignments from source set if requested.
  if params and params.copyFrom and sets[params.copyFrom] then
    local srcSet = sets[params.copyFrom]
    local isActiveSrc = (params.copyFrom == it.activeItemSetId)
    for slotName, slot in pairs(it.slots or {}) do
      if not slot.nodeId and newSet[slotName] then
        if isActiveSrc then
          -- For the active set, live slot values are authoritative
          newSet[slotName].selItemId = slot.selItemId
          newSet[slotName].active = slot.active
        elseif srcSet[slotName] then
          newSet[slotName].selItemId = srcSet[slotName].selItemId
          newSet[slotName].active = srcSet[slotName].active
        end
      end
    end
    if not (params and params.title) then
      local srcTitle = srcSet.title or ('Item Set ' .. tostring(params.copyFrom))
      newSet.title = srcTitle .. ' (copy)'
    end
  end

  table.insert(order, newId)
  it.itemSetOrderList = order

  if params and params.activate then
    if it.SetActiveItemSet then
      it:SetActiveItemSet(newId)
    else
      it.activeItemSetId = newId
      it.activeItemSet = newSet
    end
  end

  build.buildFlag = true
  M.get_main_output()
  return get_itemset_list()
end


-- ============================================================
-- Skill set management
-- ============================================================

local function skillset_info(set, id, activeId)
  return {
    id = id,
    title = strip_colors(set.title or ('Skill Set ' .. tostring(id))),
    socketGroupCount = set.socketGroupList and #set.socketGroupList or 0,
    active = (id == activeId),
  }
end

local function get_skillset_list()
  if not build or not build.skillsTab then return nil, 'build not initialized' end
  local st = build.skillsTab
  local sets = st.skillSets or {}
  local order = st.skillSetOrderList or {}
  local activeId = st.activeSkillSetId
  local result = {}
  for _, id in ipairs(order) do
    local set = sets[id]
    if set then
      table.insert(result, skillset_info(set, id, activeId))
    end
  end
  return { skillSets = result, activeSkillSetId = activeId }
end

function M.list_skill_sets()
  return get_skillset_list()
end

function M.select_skill_set(id)
  if not build or not build.skillsTab then return nil, 'build not initialized' end
  local st = build.skillsTab
  local sets = st.skillSets or {}
  if not sets[id] then return nil, 'skill set id not found: ' .. tostring(id) end
  -- SetActiveSkillSet swaps socketGroupList, rebuilds imbued-support state and calls
  -- SyncLoadouts; without it the calc keeps reading the previous set's gems.
  if st.SetActiveSkillSet then
    st:SetActiveSkillSet(id)
  else
    st.activeSkillSetId = id
    st.socketGroupList = sets[id].socketGroupList
  end
  build.buildFlag = true
  M.get_main_output()
  return get_skillset_list()
end


-- ============================================================
-- Config set management
-- ============================================================

local function configset_info(set, id, activeId)
  return {
    id = id,
    title = strip_colors(set.title or 'Default'),
    customModCount = set.customModsList and #set.customModsList or 0,
    active = (id == activeId),
  }
end

local function get_configset_list()
  if not build or not build.configTab then return nil, 'build not initialized' end
  local ct = build.configTab
  local sets = ct.configSets or {}
  local order = ct.configSetOrderList or {}
  local activeId = ct.activeConfigSetId
  local result = {}
  for _, id in ipairs(order) do
    local set = sets[id]
    if set then
      table.insert(result, configset_info(set, id, activeId))
    end
  end
  return { configSets = result, activeConfigSetId = activeId }
end

function M.list_config_sets()
  return get_configset_list()
end

function M.select_config_set(id)
  if not build or not build.configTab then return nil, 'build not initialized' end
  local ct = build.configTab
  local sets = ct.configSets or {}
  if not sets[id] then return nil, 'config set id not found: ' .. tostring(id) end
  -- Swaps ct.input / ct.placeholder and rebuilds the mod list, so the calc picks
  -- up this set's enemy/config assumptions instead of the previous ones.
  if ct.SetActiveConfigSet then
    ct:SetActiveConfigSet(id)
  else
    ct.activeConfigSetId = id
    ct.input = sets[id].input
    ct.placeholder = sets[id].placeholder
  end
  build.buildFlag = true
  M.get_main_output()
  return get_configset_list()
end


-- ============================================================
-- Skill / config set creation, and whole-loadout creation
-- ============================================================
-- A loadout is not stored data: PoB (Modules/Build.lua:SyncLoadouts) derives it
-- from one set per family that shares a title. Creating one therefore means
-- creating a tree spec + item set + skill set + config set with the same title.
-- create_spec and create_item_set already existed; these fill the two missing
-- families and tie all four together.

-- PoB's own undo-state copy pattern (SkillsTab:CreateUndoState): a shallow
-- copyTable (noRecurse) of each group, then one per gem, so gem tables are not
-- shared between sets (sharing them made a level change in one set silently
-- apply to the other). Gem fields that stay shared (gemData, grantedEffect) are
-- read-only game data.
local function copy_socket_groups(srcGroups)
  local out = {}
  for i, group in ipairs(srcGroups or {}) do
    local g = copyTable(group, true)
    g.gemList = {}
    for j, gem in ipairs(group.gemList or {}) do
      g.gemList[j] = copyTable(gem, true)
    end
    out[i] = g
  end
  return out
end

local function find_title_in_order(order, sets, title)
  for _, id in ipairs(order or {}) do
    local s = sets and sets[id]
    if s and (s.title or 'Default') == title then return id end
  end
  return nil
end

function M.create_skill_set(params)
  if not build or not build.skillsTab then return nil, 'build not initialized' end
  local st = build.skillsTab
  local sets = st.skillSets or {}
  if params and params.copyFrom and not sets[params.copyFrom] then
    return nil, 'no skill set with id ' .. tostring(params.copyFrom)
  end
  local newId = 1
  while sets[newId] do newId = newId + 1 end
  local newSet = st:NewSkillSet(newId)
  newSet.title = (params and params.title) or ('Skill Set ' .. tostring(newId))
  if params and params.copyFrom and sets[params.copyFrom] then
    newSet.socketGroupList = copy_socket_groups(sets[params.copyFrom].socketGroupList)
  end
  table.insert(st.skillSetOrderList, newId)
  if params and params.activate then
    st:SetActiveSkillSet(newId)
    build.buildFlag = true
    M.get_main_output()
  end
  return get_skillset_list()
end

function M.create_config_set(params)
  if not build or not build.configTab then return nil, 'build not initialized' end
  local ct = build.configTab
  local sets = ct.configSets or {}
  if params and params.copyFrom and not sets[params.copyFrom] then
    return nil, 'no config set with id ' .. tostring(params.copyFrom)
  end
  local newId = 1
  while sets[newId] do newId = newId + 1 end
  local src = params and params.copyFrom and sets[params.copyFrom] or nil
  local newSet = ct:NewConfigSet(newId)
  newSet.title = (params and params.title) or ('Config Set ' .. tostring(newId))
  if src then
    -- Deep copies: customModsList holds one table per custom-mod entry, and a
    -- shallow copy would let editing one set's custom mods change the other's.
    newSet.input = src.input and copyTable(src.input) or newSet.input
    newSet.placeholder = src.placeholder and copyTable(src.placeholder) or newSet.placeholder
    newSet.customModsList = src.customModsList and copyTable(src.customModsList) or newSet.customModsList
  end
  table.insert(ct.configSetOrderList, newId)
  if params and params.activate then
    ct:SetActiveConfigSet(newId)
    build.buildFlag = true
    M.get_main_output()
  end
  return get_configset_list()
end

-- params: { title = string, copyFrom = { spec, items, skills, config }, activate? }
-- Families that already contain a set with this title are reused instead of
-- duplicated, so re-running is safe (e.g. an item set created earlier).
-- A gear/skill/config family with exactly ONE set is a wildcard in SyncLoadouts:
-- that set belongs to every loadout. Adding a second set would end the wildcard
-- and leave every existing loadout without a match in that family, so such a
-- family is shared (reported in `shared`), not given a new set.
function M.create_loadout(params)
  if not build then return nil, 'build not initialized' end
  local title = params and params.title
  if type(title) ~= 'string' or title:match('^%s*$') then return nil, 'title required' end
  title = title:gsub('^%s+', ''):gsub('%s+$', '')
  local src = (params and params.copyFrom) or {}
  local created, shared = {}, {}
  local function needs_set(order, sets, key)
    if find_title_in_order(order, sets, title) then return false end
    if #(order or {}) == 1 then shared[key] = true return false end
    return true
  end

  local specs = build.treeTab and build.treeTab.specList or {}
  local specExists = false
  for _, spec in ipairs(specs) do
    if (spec.title or 'Default') == title then specExists = true break end
  end
  if not specExists then
    local _, err = M.create_spec({ title = title, copyFrom = src.spec })
    if err then return nil, 'spec: ' .. err end
    created.spec = true
  end

  local it = build.itemsTab
  if not it then return nil, 'items not initialized' end
  if needs_set(it.itemSetOrderList, it.itemSets, 'items') then
    local _, err = M.create_item_set({ title = title, copyFrom = src.items })
    if err then return nil, 'items: ' .. err end
    created.items = true
  end

  local st = build.skillsTab
  if not st then return nil, 'skills not initialized' end
  if needs_set(st.skillSetOrderList, st.skillSets, 'skills') then
    local _, err = M.create_skill_set({ title = title, copyFrom = src.skills })
    if err then return nil, 'skills: ' .. err end
    created.skills = true
  end

  local ct = build.configTab
  if not ct then return nil, 'config not initialized' end
  if needs_set(ct.configSetOrderList, ct.configSets, 'config') then
    local _, err = M.create_config_set({ title = title, copyFrom = src.config })
    if err then return nil, 'config: ' .. err end
    created.config = true
  end

  build:SyncLoadouts()
  build.buildFlag = true
  if params and params.activate == false then
    return { title = title, created = created, shared = shared, activated = false }
  end
  local res, err = M.select_loadout({ name = title })
  if not res then return nil, err end
  res.created, res.shared = created, shared
  return res
end


-- ============================================================
-- Loadouts
-- ============================================================
-- PoB does not store loadouts as data: buildMode:SyncLoadouts() (Modules/Build.lua)
-- derives the dropdown from sets that share a title across four families (tree spec,
-- item set, skill set, config set), treating a family with a single set as a wildcard,
-- and supports "{grp}" link identifiers in titles. Mirror that derivation here so the
-- API lists/selects exactly what the GUI shows. A loadout is therefore just a
-- consistent choice of one set per family, not an object that can be saved or renamed.

-- Split a set title into its plain name plus any "{id1,id2}" link identifiers,
-- following PoB's own parsing (Modules/Build.lua, SyncLoadouts).
local function link_parts(title)
  local ids = {}
  local base = title
  local found = title:match('%{([%w,]+)%}')
  if found then
    base = title:gsub('%{' .. found .. '%}', '')
    for id in found:gmatch('[^,]+') do ids[id] = true end
  end
  base = base:gsub('^%s+', ''):gsub('%s+$', '')
  if base == '' then base = 'Default' end
  return base, ids
end

local function family_entries(sets, order, activeId)
  local entries = {}
  for _, id in ipairs(order or {}) do
    local set = sets and sets[id]
    if set then
      local title = set.title or 'Default'
      local base, linkIds = link_parts(title)
      table.insert(entries, { id = id, title = title, base = base, linkIds = linkIds })
    end
  end
  return entries, activeId
end

local function tree_entries()
  local tt = build.treeTab
  local entries = {}
  for i, spec in ipairs(tt.specList or {}) do
    local title = spec.title or 'Default'
    local base, linkIds = link_parts(title)
    table.insert(entries, { id = i, title = title, base = base, linkIds = linkIds })
  end
  return entries
end

local function entry_report(entry, activeId)
  if not entry then return nil end
  return { id = entry.id, title = strip_colors(entry.title), base = entry.base, active = (entry.id == activeId) }
end

-- Match one family to a loadout name/link. With a single set in the family PoB
-- treats it as a wildcard; otherwise linked titles match by shared identifier and
-- plain titles match by exact name, as in SyncLoadouts.
local function match_family(entries, activeId, refBase, refLinkIds)
  if #entries == 0 then return nil end
  local hasLinks = next(refLinkIds) ~= nil
  for _, entry in ipairs(entries) do
    if #entries == 1 then
      return entry_report(entry, activeId)
    elseif hasLinks then
      for linkId in pairs(refLinkIds) do
        if entry.linkIds[linkId] then
          return entry_report(entry, activeId)
        end
      end
    elseif not next(entry.linkIds) and entry.base == refBase then
      return entry_report(entry, activeId)
    end
  end
  return nil
end

local FAMILY_LABELS = { 'tree spec', 'item set', 'skill set', 'config set' }

local function missing_families(row)
  local missing = {}
  local reports = { row.treeSpec, row.itemSet, row.skillSet, row.configSet }
  for i, label in ipairs(FAMILY_LABELS) do
    if not reports[i] then table.insert(missing, label) end
  end
  return missing
end

-- One row per loadout PoB's dropdown would offer, plus incomplete ones (flagged).
-- A tree spec titled "Name {1,2}" yields one row per link id ("Name {1}", "Name {2}"),
-- as SyncLoadouts does; each row's title is what select_loadout matches first.
local function build_loadout_list()
  if not build or not build.treeTab or not build.itemsTab or not build.skillsTab or not build.configTab then
    return nil, 'build not initialized'
  end
  local tt, it, st, ct = build.treeTab, build.itemsTab, build.skillsTab, build.configTab
  local itemEntries, itemActive = family_entries(it.itemSets, it.itemSetOrderList, it.activeItemSetId)
  local skillEntries, skillActive = family_entries(st.skillSets, st.skillSetOrderList, st.activeSkillSetId)
  local configEntries, configActive = family_entries(ct.configSets, ct.configSetOrderList, ct.activeConfigSetId)

  local loadouts = {}
  for _, tree in ipairs(tree_entries()) do
    local refs = {}
    if next(tree.linkIds) then
      local ids = {}
      for linkId in pairs(tree.linkIds) do table.insert(ids, linkId) end
      table.sort(ids)
      for _, linkId in ipairs(ids) do
        table.insert(refs, { title = tree.base .. ' {' .. linkId .. '}', links = { [linkId] = true } })
      end
    else
      table.insert(refs, { title = tree.title, links = {} })
    end
    for _, ref in ipairs(refs) do
      local row = {
        name = strip_colors(tree.base),
        title = strip_colors(ref.title),
        treeSpec = entry_report(tree, tt.activeSpec),
        itemSet = match_family(itemEntries, itemActive, tree.base, ref.links),
        skillSet = match_family(skillEntries, skillActive, tree.base, ref.links),
        configSet = match_family(configEntries, configActive, tree.base, ref.links),
      }
      row.complete = (row.itemSet and row.skillSet and row.configSet) ~= nil
      row.active = row.complete and row.treeSpec.active
        and row.itemSet.active and row.skillSet.active and row.configSet.active or false
      table.insert(loadouts, row)
    end
  end

  return {
    loadouts = loadouts,
    active = {
      treeSpecIndex = tt.activeSpec,
      itemSetId = itemActive,
      skillSetId = skillActive,
      configSetId = configActive,
    },
  }
end

function M.list_loadouts()
  return build_loadout_list()
end

local function loadout_titles(listing)
  local titles = {}
  for _, row in ipairs(listing.loadouts) do table.insert(titles, row.title) end
  return #titles > 0 and table.concat(titles, ', ') or 'none'
end

-- Select a loadout from list_loadouts by title, by name when that is unambiguous, or by
-- 1-based index. The row's own matches are used, so a linked loadout selected by its
-- plain name still switches its linked sets. An incomplete loadout is refused unless
-- params.allowPartial is set, so the build is never silently left in a mixed state.
function M.select_loadout(params)
  if type(params) ~= 'table' then return nil, 'invalid params' end
  local listing, err = build_loadout_list()
  if not listing then return nil, err end

  local row
  local name = params.name or params.title
  if name == nil and params.index ~= nil then
    row = listing.loadouts[tonumber(params.index) or 0]
    if not row then return nil, 'loadout index out of range: ' .. tostring(params.index) end
  else
    if type(name) ~= 'string' or name == '' then return nil, 'missing loadout name' end
    local wanted = strip_colors(name):gsub('^%s+', ''):gsub('%s+$', ''):lower()
    for _, lo in ipairs(listing.loadouts) do
      if lo.title:lower() == wanted then row = lo break end
    end
    if not row then
      local hits = {}
      for _, lo in ipairs(listing.loadouts) do
        if lo.name:lower() == wanted then table.insert(hits, lo) end
      end
      if #hits > 1 then
        local titles = {}
        for _, lo in ipairs(hits) do table.insert(titles, lo.title) end
        return nil, 'loadout name is ambiguous: ' .. name .. ' (use one of: ' .. table.concat(titles, ', ') .. ')'
      end
      row = hits[1]
    end
    if not row then
      return nil, 'loadout not found: ' .. name .. ' (available: ' .. loadout_titles(listing) .. ')'
    end
  end

  local missing = missing_families(row)
  if #missing > 0 and not params.allowPartial then
    return nil, 'loadout "' .. row.title .. '" is incomplete: no matching ' .. table.concat(missing, ', ')
      .. '. Nothing was switched. Pass allowPartial to switch only the sets that match.'
  end

  -- Same order as PoB's loadout dropdown handler.
  local tt, it, st, ct = build.treeTab, build.itemsTab, build.skillsTab, build.configTab
  if row.treeSpec and tt.activeSpec ~= row.treeSpec.id then tt:SetActiveSpec(row.treeSpec.id) end
  if row.itemSet and it.activeItemSetId ~= row.itemSet.id then it:SetActiveItemSet(row.itemSet.id) end
  if row.skillSet and st.activeSkillSetId ~= row.skillSet.id then st:SetActiveSkillSet(row.skillSet.id) end
  if row.configSet and ct.activeConfigSetId ~= row.configSet.id then ct:SetActiveConfigSet(row.configSet.id) end

  build.buildFlag = true
  M.get_main_output()

  -- Report after the switch, so the active flags reflect the new state.
  local result = build_loadout_list()
  local function mark_active(report)
    if report then report.active = true end
    return report
  end
  result.selected = {
    name = row.name,
    title = row.title,
    treeSpec = mark_active(row.treeSpec),
    itemSet = mark_active(row.itemSet),
    skillSet = mark_active(row.skillSet),
    configSet = mark_active(row.configSet),
    complete = #missing == 0,
    missing = missing,
  }
  return result
end


-- ============================================================
-- Mastery options
-- ============================================================

function M.get_mastery_options()
  if not build or not build.spec then return nil, 'build not initialized' end
  local spec = build.spec
  local result = {}
  for id, node in pairs(spec.nodes or {}) do
    if (node.m or node.isMastery) and not node.ascendancyName then
      local options = {}
      for _, effect in ipairs(node.masteryEffects or {}) do
        local eid = effect.effect  -- effect.effect is the numeric ID; effect.id is nil
        local selected = (spec.masterySelections and spec.masterySelections[node.id] == eid) == true
        table.insert(options, { effectId = eid, stats = effect.stats or {}, selected = selected })
      end
      if #options > 0 then
        table.insert(result, { nodeId = id, name = node.name or node.dn or 'Mastery', options = options })
      end
    end
  end
  -- pairs() order is not stable across loads; list masteries by node id.
  table.sort(result, function(a, b) return (tonumber(a.nodeId) or 0) < (tonumber(b.nodeId) or 0) end)
  return { masteries = result }
end


-- ============================================================
-- Socket group and gem enable/disable toggles
-- ============================================================

function M.set_socket_group_enabled(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if params.groupIndex == nil or params.enabled == nil then return nil, 'missing groupIndex or enabled' end
  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end
  local groupIndex = tonumber(params.groupIndex)
  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found at index ' .. tostring(groupIndex) end
  socketGroup.enabled = params.enabled == true
  -- Full-DPS inclusion + instance count were previously settable only at group CREATION,
  -- so a minion build's swarm DPS could not be measured over the API at all — the user had
  -- to tick "Include in Full DPS" and set Count by hand in the GUI. Allow updating them here.
  if params.includeInFullDPS ~= nil then
    socketGroup.includeInFullDPS = params.includeInFullDPS == true
  end
  if params.count ~= nil then
    local n = tonumber(params.count)
    if not n or n < 1 then return nil, 'count must be a positive number (the real minion/instance quantity)' end
    socketGroup.groupCount = n
  end
  if build.skillsTab.ProcessSocketGroup then build.skillsTab:ProcessSocketGroup(socketGroup) end
  build.buildFlag = true
  M.get_main_output()
  return {
    groupIndex = groupIndex,
    label = socketGroup.label or '',
    enabled = socketGroup.enabled,
    includeInFullDPS = socketGroup.includeInFullDPS,
    count = socketGroup.groupCount,
  }
end

function M.set_gem_enabled(params)
  if not build or not build.skillsTab then return nil, 'skills not initialized' end
  if type(params) ~= 'table' then return nil, 'invalid params' end
  if not params.groupIndex or not params.gemIndex or params.enabled == nil then
    return nil, 'missing groupIndex, gemIndex, or enabled'
  end
  local skillSetId = build.skillsTab.activeSkillSetId or 1
  local skillSet = build.skillsTab.skillSets[skillSetId]
  if not skillSet then return nil, 'active skill set not found' end
  local groupIndex = tonumber(params.groupIndex)
  local gemIndex = tonumber(params.gemIndex)
  local socketGroup = skillSet.socketGroupList[groupIndex]
  if not socketGroup then return nil, 'socket group not found' end
  local gemInstance = socketGroup.gemList[gemIndex]
  if not gemInstance then return nil, 'gem not found' end
  gemInstance.enabled = params.enabled == true
  if build.skillsTab.ProcessSocketGroup then build.skillsTab:ProcessSocketGroup(socketGroup) end
  build.buildFlag = true
  M.get_main_output()
  return true
end

-- ============================================================
-- Spectre list (which spectres are "raised" for calc purposes)
-- ============================================================
-- The PoE character API never reports raised spectres, so imports can't set these;
-- until now they were GUI-only (the picker appears only when Raise Spectre is the
-- selected main skill). build.spectreList is plain data: an array of monster
-- metadata ids, resolved against build.data.spectres.

local function spectre_library()
  local lib = build and build.data and build.data.spectres
  if not lib then return nil, 'spectre data not available' end
  return lib
end

-- Resolve a name or metadata id to an id in the spectre library.
-- Matching: exact id -> exact name (case-insensitive) -> unique substring of name.
local function resolve_spectre(lib, query)
  if lib[query] then return query end
  local q = query:lower()
  local exact, partial = {}, {}
  for id, minion in pairs(lib) do
    local name = (minion.name or ''):lower()
    if name == q then
      table.insert(exact, id)
    elseif name:find(q, 1, true) then
      table.insert(partial, id)
    end
  end
  if #exact == 1 then return exact[1] end
  if #exact > 1 then return nil, 'ambiguous exact name (multiple ids share it)' end
  if #partial == 1 then return partial[1] end
  if #partial > 1 then
    local names = {}
    for i, id in ipairs(partial) do
      if i > 8 then table.insert(names, '...') break end
      table.insert(names, (lib[id].name or id))
    end
    return nil, 'ambiguous: matches ' .. table.concat(names, ', ')
  end
  return nil, 'no spectre matches "' .. query .. '"'
end

function M.list_spectres(params)
  if not build then return nil, 'build not initialized' end
  local lib, err = spectre_library()
  if not lib then return nil, err end
  local active = {}
  for _, id in ipairs(build.spectreList or {}) do
    local minion = lib[id]
    table.insert(active, { id = id, name = minion and minion.name or '?' })
  end
  local result = { active = active }
  local query = params and params.search
  if query and query ~= '' then
    local q = query:lower()
    local matches = {}
    for id, minion in pairs(lib) do
      if (minion.name or ''):lower():find(q, 1, true) then
        table.insert(matches, { id = id, name = minion.name or '?' })
      end
    end
    table.sort(matches, function(a, b) return a.name < b.name end)
    result.search_results = matches
  end
  return result
end

function M.set_spectres(params)
  if not build then return nil, 'build not initialized' end
  if type(params) ~= 'table' or type(params.spectres) ~= 'table' then
    return nil, 'missing spectres (array of names or metadata ids)'
  end
  local lib, err = spectre_library()
  if not lib then return nil, err end
  local mode = params.mode or 'replace'
  if mode ~= 'replace' and mode ~= 'add' then return nil, 'mode must be "replace" or "add"' end
  local resolved = {}
  for _, query in ipairs(params.spectres) do
    local id, rerr = resolve_spectre(lib, tostring(query))
    if not id then return nil, rerr end
    table.insert(resolved, id)
  end
  if mode == 'replace' then
    wipeTable(build.spectreList)
  end
  for _, id in ipairs(resolved) do
    local already = false
    for _, existing in ipairs(build.spectreList) do
      if existing == id then already = true break end
    end
    if not already then table.insert(build.spectreList, id) end
  end
  build.modFlag = true
  build.buildFlag = true
  M.get_main_output()
  local active = {}
  for _, id in ipairs(build.spectreList) do
    table.insert(active, { id = id, name = lib[id] and lib[id].name or '?' })
  end
  return { active = active }
end


-- ============================================================
-- Anointment evaluation
-- ============================================================

function M.evaluate_anoint_candidates(params)
  if not build or not build.itemsTab or not build.calcsTab then return nil, 'build not initialized' end
  local slotName = (params and params.slot) or 'Amulet'
  local focus    = (params and params.focus) or 'both'
  local limit    = tonumber(params and params.limit) or 50

  -- Only Amulet and (Cord) Belt support anointment
  if slotName ~= 'Amulet' and slotName ~= 'Belt' then
    return nil, 'anointment is only supported for Amulet and Belt slots'
  end

  local activeItemSet = build.itemsTab.activeItemSet
  local slotEntry = activeItemSet and activeItemSet[slotName]
  local item = slotEntry and build.itemsTab.items[slotEntry.selItemId]
  if not item then
    return nil, 'no item equipped in slot: ' .. slotName
  end

  -- Save state, then point displayItem at the target item
  local savedDisplayItem   = build.itemsTab.displayItem
  local savedAnointSlot    = build.itemsTab.anointEnchantSlot
  build.itemsTab.displayItem     = item
  build.itemsTab.anointEnchantSlot = 1

  -- slotType drives the calc engine replacement slot
  local slotType = item.base and item.base.type or slotName

  local calcFunc = build.calcsTab:GetMiscCalculator()
  if not calcFunc then
    build.itemsTab.displayItem     = savedDisplayItem
    build.itemsTab.anointEnchantSlot = savedAnointSlot
    return nil, 'failed to get calc function'
  end

  -- Scoring reads the main skill only, so skip Full DPS: on a large minion build it
  -- costs seconds per candidate, across ~400 candidates.
  local savedViewMode = build.viewMode
  build.viewMode = 'CALCULATOR'

  -- Base stats without any anoint
  local okBase, baseCalc = pcall(calcFunc, { repSlotName = slotType, repItem = build.itemsTab:anointItem(nil) }, false)
  if not okBase then
    build.viewMode = savedViewMode
    build.itemsTab.displayItem     = savedDisplayItem
    build.itemsTab.anointEnchantSlot = savedAnointSlot
    return nil, 'baseline calc failed: ' .. tostring(baseCalc)
  end
  local baseDPS  = main_skill_dps(baseCalc)
  local baseEHP  = baseCalc and (baseCalc.TotalEHP or 0) or 0

  local candidates = {}
  local evaluated  = 0
  local skipped    = 0

  for id, node in pairs(build.spec.nodes or {}) do
    -- Only anointable notables not already allocated
    if node.recipe and #node.recipe >= 1 and node.isNotable and not node.isKeystone
        and not node.ascendancyName and not build.spec.allocNodes[id] then
      local ok, output = pcall(function()
        return calcFunc({ repSlotName = slotType, repItem = build.itemsTab:anointItem(node) }, false)
      end)
      if ok and output then
        local dps      = main_skill_dps(output)
        local ehp      = output.TotalEHP or 0
        local dpsDelta = dps - baseDPS
        local ehpDelta = ehp - baseEHP
        local score
        if focus == 'dps' then
          score = baseDPS > 0 and (dpsDelta / baseDPS) or dpsDelta
        elseif focus == 'defence' then
          score = baseEHP > 0 and (ehpDelta / baseEHP) or ehpDelta
        else
          local dpsN = baseDPS > 0 and (dpsDelta / baseDPS) or 0
          local ehpN = baseEHP > 0 and (ehpDelta / baseEHP) or 0
          score = dpsN + 0.5 * ehpN
        end
        table.insert(candidates, {
          nodeId   = id,
          name     = node.dn or node.name or 'Unknown',
          dpsDelta = dpsDelta,
          ehpDelta = ehpDelta,
          score    = score,
          recipe   = node.recipe,
        })
        evaluated = evaluated + 1
      else
        skipped = skipped + 1
      end
    end
  end

  -- Restore state
  build.viewMode = savedViewMode
  build.itemsTab.displayItem     = savedDisplayItem
  build.itemsTab.anointEnchantSlot = savedAnointSlot

  -- Ties (common: many notables add nothing) keep a fixed order by node id.
  table.sort(candidates, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return (tonumber(a.nodeId) or 0) < (tonumber(b.nodeId) or 0)
  end)

  local top = {}
  for i = 1, math.min(limit, #candidates) do top[i] = candidates[i] end

  return {
    candidates = top,
    base       = { CombinedDPS = baseDPS, TotalEHP = baseEHP },
    evaluated  = evaluated,
    skipped    = skipped,
    slot       = slotName,
    baseType   = item.baseName or item.name or slotName,
    focus      = focus,
  }
end

-- Probe the build's sensitivity to individual stat mods WITHOUT mutating it.
-- For each probe mod line, clones the item in a carrier slot, appends the mod,
-- and evaluates through the non-mutating GetMiscCalculator closure (same
-- pattern as evaluate_anoint_candidates: no AddItem, no undo state, no
-- buildFlag — nothing the user sees changes).
-- params: { slot?: string, mods: string[] }
function M.probe_stat_weights(params)
  if not build or not build.itemsTab or not build.calcsTab then return nil, 'build not initialized' end
  local mods = params and params.mods
  if type(mods) ~= 'table' or #mods == 0 then return nil, 'mods list required' end
  if #mods > 40 then return nil, 'too many probe mods (max 40)' end

  -- Pick a carrier slot: probe mods are appended to a clone of this slot's item.
  local activeItemSet = build.itemsTab.activeItemSet
  local function itemIn(name)
    local entry = activeItemSet and activeItemSet[name]
    return entry and build.itemsTab.items[entry.selItemId]
  end
  local slotName = params and params.slot
  local item
  if slotName then
    item = itemIn(slotName)
    if not item then return nil, 'no item equipped in slot: ' .. slotName end
  else
    for _, cand in ipairs({ 'Ring 1', 'Ring 2', 'Amulet', 'Belt', 'Helmet', 'Boots', 'Gloves' }) do
      item = itemIn(cand)
      if item then slotName = cand; break end
    end
    if not item then return nil, 'no equipped item found to carry probe mods; pass slot explicitly' end
  end

  -- repSlotName is matched against the SLOT NAME (CalcSetup.lua:
  -- `slotName == override.repSlotName`) — "Ring 1", not base type "Ring".
  -- (evaluate_anoint_candidates gets away with base.type only because the
  -- Amulet/Belt slot names happen to equal their base types.)
  local repSlot = slotName
  local rawText
  if item.BuildRaw then
    local okRaw, r = pcall(function() return item:BuildRaw() end)
    if okRaw and type(r) == 'string' and #r > 0 then rawText = r end
  end
  rawText = rawText or item.raw
  if type(rawText) ~= 'string' or #rawText == 0 then return nil, 'could not serialize carrier item' end
  local originalModCount = #(item.explicitModLines or {})

  local calcFunc = build.calcsTab:GetMiscCalculator()
  if not calcFunc then return nil, 'failed to get calc function' end

  -- Bypass calcFullDPS (see calc_with): keeps each probe call fast.
  local savedViewMode = build.viewMode
  build.viewMode = 'CALCULATOR'

  -- Baseline runs the UNCHANGED carrier through the same replacement path, so
  -- clone/normalisation artifacts cancel out of every delta.
  local baseDPS, baseEHP, baseMinionDPS, baseFullDPS = 0, 0, 0, 0
  local okBase, baseErr = pcall(function()
    local baseItem = construct('Item', rawText)
    if not baseItem or not baseItem.baseName then error('failed to re-parse carrier item') end
    local out = calcFunc({ repSlotName = repSlot, repItem = baseItem })
    baseDPS = out and (out.CombinedDPS or out.TotalDPS or 0) or 0
    baseEHP = out and (out.TotalEHP or 0) or 0
    baseMinionDPS = minion_dps(out)
    baseFullDPS = out and (out.FullDPS or 0) or 0
  end)
  if not okBase then
    build.viewMode = savedViewMode
    return nil, 'baseline calc failed: ' .. tostring(baseErr)
  end

  local results = {}
  local evaluated, failed = 0, 0
  for _, modLine in ipairs(mods) do
    if type(modLine) == 'string' and #modLine > 0 and #modLine < 200 then
      local ok, res = pcall(function()
        local probeItem = construct('Item', rawText .. '\n' .. modLine)
        if not probeItem or not probeItem.baseName then error('probe item parse failed') end
        local out = calcFunc({ repSlotName = repSlot, repItem = probeItem })
        local dps = out and (out.CombinedDPS or out.TotalDPS or 0) or 0
        local ehp = out and (out.TotalEHP or 0) or 0
        local mdps = minion_dps(out)
        local fdps = out and (out.FullDPS or 0) or 0
        -- Distinguish "no effect on this build" from "PoB didn't understand
        -- the mod line": an unrecognized line parses with .extra set.
        local lines = probeItem.explicitModLines or {}
        local last = lines[#lines]
        local recognized = (#lines > originalModCount) and last ~= nil and (last.extra == nil)
        return { dps = dps, ehp = ehp, mdps = mdps, fdps = fdps, recognized = recognized }
      end)
      if ok and res then
        evaluated = evaluated + 1
        table.insert(results, {
          mod            = modLine,
          dpsDelta       = res.dps - baseDPS,
          ehpDelta       = res.ehp - baseEHP,
          minionDpsDelta = res.mdps - baseMinionDPS,
          fullDpsDelta   = res.fdps - baseFullDPS,
          recognized     = res.recognized,
        })
      else
        failed = failed + 1
        table.insert(results, { mod = modLine, error = tostring(res) })
      end
    else
      failed = failed + 1
      table.insert(results, { mod = tostring(modLine), error = 'invalid mod line' })
    end
  end

  build.viewMode = savedViewMode

  return {
    base      = { CombinedDPS = baseDPS, TotalEHP = baseEHP, MinionCombinedDPS = baseMinionDPS, FullDPS = baseFullDPS },
    slot      = slotName,
    carrier   = item.name or item.baseName or slotName,
    results   = results,
    evaluated = evaluated,
    failed    = failed,
  }
end

-- Full DPS per-skill breakdown — reads PoB's already-cached MAIN output.
-- calcs.buildOutput unconditionally computes calcFullDPS and stores the
-- per-skill list on mainOutput.SkillDPS ({name, dps, count, trigger,
-- skillPart, source}); dps is PER-INSTANCE (per single minion), count is the
-- socket group's manually-set "Count" field. FREE: no recompute, no mutation.
function M.get_full_dps_breakdown()
  if not build or not build.calcsTab then return nil, 'build not initialized' end
  local output, err = M.get_main_output()
  if not output then return nil, err end

  local skills = {}
  for _, s in ipairs(output.SkillDPS or {}) do
    table.insert(skills, {
      name      = s.name,
      dps       = tonumber(s.dps) or 0,
      count     = tonumber(s.count) or 1,
      trigger   = s.trigger,
      skillPart = s.skillPart,
      source    = s.source,
    })
  end

  return {
    skills     = skills,
    fullDPS    = tonumber(output.FullDPS) or 0,
    fullDotDPS = tonumber(output.FullDotDPS) or 0,
    playerDPS  = tonumber(output.CombinedDPS or output.TotalDPS) or 0,
  }
end


-- ============================================================
-- Weighted trade query generation (mirrors PoB's Find Upgrade)
-- ============================================================

function M.generate_weighted_trade_query(params)
  if not build or not build.itemsTab then return nil, 'build not initialized' end
  local slotName = params and params.slot
  if not slotName then return nil, 'slot is required' end

  local slot = build.itemsTab.slots[slotName]
  if not slot then return nil, 'slot not found: ' .. tostring(slotName) end

  local tradeQuery = build.itemsTab.tradeQuery
  if not tradeQuery then return nil, 'tradeQuery not initialized' end

  -- Ensure default stat weights exist
  if not tradeQuery.statSortSelectionList or #tradeQuery.statSortSelectionList == 0 then
    tradeQuery.statSortSelectionList = {
      { label = 'Full DPS',          stat = 'FullDPS',   weightMult = 1.0 },
      { label = 'Effective Hit Pool', stat = 'TotalEHP', weightMult = 0.5 },
    }
  end

  -- Build options with sensible defaults for headless use
  local options = {
    influence1       = 1,
    influence2       = 1,
    includeCorrupted = false,
    includeMirrored  = false,
    includeScourge   = false,
    includeEldritch  = false,
    includeSynthesis = false,
    statWeights      = tradeQuery.statSortSelectionList,
  }

  -- Apply any caller-supplied overrides
  if params.options and type(params.options) == 'table' then
    for k, v in pairs(params.options) do
      options[k] = v
    end
  end

  -- Instantiate a generator against the build's tradeQuery object
  local ok_gen, gen = pcall(function() return construct("TradeQueryGenerator", tradeQuery) end)
  if not ok_gen or not gen then
    return nil, 'failed to create TradeQueryGenerator: ' .. tostring(gen)
  end

  -- Capture result via callback
  local capturedJson, capturedErr
  gen.requesterCallback = function(_, queryJson, errMsg)
    capturedJson = queryJson
    capturedErr  = errMsg
  end
  gen.requesterContext = nil

  -- Launch the query (creates coroutine, opens no-op GUI popup in headless)
  local ok_start, startErr = pcall(gen.StartQuery, gen, slot, options)
  if not ok_start then
    return nil, 'StartQuery failed: ' .. tostring(startErr)
  end

  -- Drive the coroutine to completion (replaces the OnFrame loop)
  if gen.calcContext and gen.calcContext.co then
    local maxIter = 200000
    local iter = 0
    while coroutine.status(gen.calcContext.co) ~= 'dead' and iter < maxIter do
      local ok_resume, resumeErr = coroutine.resume(gen.calcContext.co, gen)
      if not ok_resume then
        return nil, 'coroutine error: ' .. tostring(resumeErr)
      end
      iter = iter + 1
    end
    -- FinishQuery builds the trade JSON and fires the callback
    local ok_finish, finishErr = pcall(gen.FinishQuery, gen)
    if not ok_finish then
      return nil, 'FinishQuery failed: ' .. tostring(finishErr)
    end
  end

  if not capturedJson then
    return nil, capturedErr or 'no query generated'
  end

  return { query = capturedJson, warning = capturedErr }
end

function M.get_notes()
  if not build or not build.notesTab then return nil, 'build/notesTab not initialized' end
  return { notes = build.notesTab.controls.edit.buf or '' }
end

function M.set_notes(params)
  if not build or not build.notesTab then return nil, 'build/notesTab not initialized' end
  local text = (type(params) == 'table' and type(params.text) == 'string') and params.text or ''
  if build.notesTab.controls.edit.SetText then
    build.notesTab.controls.edit:SetText(text)
  else
    build.notesTab.controls.edit.buf = text
  end
  build.notesTab.modFlag = true
  build.modFlag = true
  return { ok = true }
end

-- ============================================================
-- Node Power
-- ============================================================

function M.get_node_power(params)
  if not build or not build.spec or not build.calcsTab then
    return nil, 'build not initialized'
  end
  params = params or {}
  local mode     = params.mode     or 'combined'
  local filter   = params.filter   or 'unallocated'
  local maxDepth = params.max_depth   -- nil = no depth limit
  local limit    = params.limit    or 20
  local doRecalc = params.recalculate == true

  if doRecalc then
    build.calcsTab.powerBuildFlag = true
    if not _G.main then
      -- Headless: no frame loop, so pump the coroutine to completion.
      ConPrintf('[PoB API] Node power recalculation started (headless)')
      local safety = 0
      repeat
        build.calcsTab:BuildPower()
        safety = safety + 1
      until (not build.calcsTab.powerBuilder) or safety > 5000
      ConPrintf('[PoB API] Node power recalculation complete')
    else
      -- TCP: kick the coroutine into existence with a small inline pump so
      -- partial data is available immediately; frame loop finishes the rest.
      -- (TcpServer.lua detects the start/complete transitions and logs them.)
      for _ = 1, 10 do
        build.calcsTab:BuildPower()
        if not build.calcsTab.powerBuilder then break end
      end
    end
  end

  local spec    = build.spec
  local powerMax = build.calcsTab.powerMax or {}

  -- BFS from allocated nodes to compute hop-distance for each reachable node.
  local nodeDistance = nil
  if maxDepth then
    nodeDistance = {}
    local queue = {}
    local qOut, qIn = 1, 1

    for _, node in pairs(spec.allocNodes or {}) do
      nodeDistance[node.id] = 0
      for _, linked in ipairs(node.linked or {}) do
        if not nodeDistance[linked.id] then
          nodeDistance[linked.id] = 1
          queue[qIn] = { node = linked, dist = 1 }
          qIn = qIn + 1
        end
      end
    end

    while qOut < qIn do
      local entry = queue[qOut]
      qOut = qOut + 1
      local n    = entry.node
      local dist = entry.dist
      if dist < maxDepth then
        for _, linked in ipairs(n.linked or {}) do
          if not nodeDistance[linked.id]
            and n.type ~= 'Mastery'
            and linked.type ~= 'ClassStart'
            and linked.type ~= 'AscendClassStart'
          then
            nodeDistance[linked.id] = dist + 1
            queue[qIn] = { node = linked, dist = dist + 1 }
            qIn = qIn + 1
          end
        end
      end
    end
  end

  -- Collect qualifying nodes.
  local results = {}
  for nodeId, node in pairs(spec.nodes or {}) do
    local isAlloc = spec.allocNodes[nodeId] ~= nil

    -- Allocation filter
    if filter == 'unallocated' and isAlloc then
    elseif filter == 'allocated' and not isAlloc then
    else
      -- Depth filter
      local depthOk = true
      local depth = nil
      if maxDepth then
        depth = nodeDistance and nodeDistance[nodeId]
        if not depth or depth > maxDepth then depthOk = false end
      end

      if depthOk then
        local power = node.power
        if power then
          local off  = power.offence or 0
          local def  = power.defence or 0
          if off ~= 0 or def ~= 0 then
            table.insert(results, {
              id       = nodeId,
              name     = node.name or '?',
              type     = node.type or 'Normal',
              allocated = isAlloc,
              offence  = off,
              defence  = def,
              combined = off + def,
              depth    = depth,
            })
          end
        end
      end
    end
  end

  -- Sort
  table.sort(results, function(a, b)
    if mode == 'offence' then return a.offence > b.offence
    elseif mode == 'defence' then return a.defence > b.defence
    else return a.combined > b.combined
    end
  end)

  -- Apply limit
  local out = {}
  for i = 1, math.min(limit, #results) do
    out[i] = results[i]
  end

  local recalcPending = build.calcsTab.powerBuildFlag == true
                     or build.calcsTab.powerBuilder ~= nil

  return {
    nodes         = out,
    total         = #results,
    has_data      = #results > 0,
    recalc_pending = recalcPending,
    mode          = mode,
    filter        = filter,
    power_max     = {
      offence = powerMax.offence or 0,
      defence = powerMax.defence or 0,
    },
  }
end

-- Get static gem data straight from PoB's own game data (no build required).
-- Reuses PoB's renderers (calcLib.buildSkillInstanceStats + data.describeStats), so the
-- output matches the in-game gem tooltip exactly. Works with no character loaded.
-- params: { gemName: string, levels?: number[] }
-- Returns: { name, baseTypeName, tags, support, castTime, description, variants[],
--            maxLevel, perLevel:[{level, levelRequirement, reqStr, reqDex, reqInt,
--            critChance, damageEffectiveness, cost, statLines[]}], qualityLines[] }
function M.get_gem_detail(params)
  if type(params) ~= 'table' then return nil, 'invalid params' end
  local gemName = params.gemName and tostring(params.gemName) or nil
  if not gemName or gemName == '' then return nil, 'missing gemName' end
  if not data or not data.gems then return nil, 'game data not loaded' end

  -- Resolve gem: base-name index first (handles "Fireball"), then a full-name scan
  -- (handles "Vaal Fireball" and transfigured "Firestorm of Meteors").
  local gemId = data.gemForBaseName[gemName:lower()]
  if not gemId then
    local target = gemName:lower()
    for id, gem in pairs(data.gems) do
      local nm = gem.name and gem.name:lower()
      local bt = gem.baseTypeName and gem.baseTypeName:lower()
      if nm == target or bt == target then gemId = id; break end
    end
  end
  if not gemId then return nil, 'gem not found: ' .. gemName end

  local gem = data.gems[gemId]
  local grantedEffect = gem.grantedEffect
  if not grantedEffect then return nil, 'gem has no granted effect: ' .. gemName end

  -- Sibling variants sharing this base (base / Vaal / transfigured), by gameId
  local variants = {}
  if gem.gameId and data.gemsByGameId and data.gemsByGameId[gem.gameId] then
    for _, v in pairs(data.gemsByGameId[gem.gameId]) do
      if v.name then table.insert(variants, v.name) end
    end
    table.sort(variants)
  end

  local maxLevel = #grantedEffect.levels

  -- Level selection: caller-supplied, else 1 / mid / max (mirrors the current output).
  local levels = {}
  if type(params.levels) == 'table' and #params.levels > 0 then
    for _, n in ipairs(params.levels) do
      local v = tonumber(n)
      if v and v >= 1 and v <= maxLevel then table.insert(levels, v) end
    end
  else
    if maxLevel >= 1 then table.insert(levels, 1) end
    if maxLevel >= 10 then table.insert(levels, math.min(10, maxLevel - 1)) end
    if maxLevel > 1 then table.insert(levels, maxLevel) end
  end

  -- Format a level's resource cost the same way GemSelectControl does.
  local function formatCost(levelData)
    if not levelData.cost or not data.costs then return nil end
    local parts = nil
    for _, res in ipairs(data.costs) do
      local v = levelData.cost[res.Resource]
      if v then
        local str = res.ResourceString:gsub('{0}', string.format('%g', math.floor(v / res.Divisor * 100 + 0.5) / 100))
        parts = (parts and (parts .. ', ') or '') .. str
      end
    end
    return parts
  end

  local perLevel = {}
  for _, n in ipairs(levels) do
    local levelData = grantedEffect.levels[n] or {}
    local inst = { level = n, quality = 0, gemData = gem, actorLevel = levelData.levelRequirement }
    local stats = calcLib.buildSkillInstanceStats(inst, grantedEffect)
    local statLines = {}
    if data.describeStats and grantedEffect.statDescriptionScope then
      local descriptions = data.describeStats(stats, grantedEffect.statDescriptionScope)
      for _, line in ipairs(descriptions) do table.insert(statLines, line) end
    end
    local reqLevel = levelData.levelRequirement or 1
    table.insert(perLevel, {
      level               = n,
      levelRequirement    = reqLevel,
      reqStr              = calcLib.getGemStatRequirement(reqLevel, grantedEffect.support, gem.reqStr or 0),
      reqDex              = calcLib.getGemStatRequirement(reqLevel, grantedEffect.support, gem.reqDex or 0),
      reqInt              = calcLib.getGemStatRequirement(reqLevel, grantedEffect.support, gem.reqInt or 0),
      critChance          = levelData.critChance,
      damageEffectiveness = levelData.damageEffectiveness and (levelData.damageEffectiveness * 100) or nil,
      cost                = formatCost(levelData),
      statLines           = statLines,
    })
  end

  -- Quality bonus, rendered at +20% (matches SkillsTab quality preview).
  local qualityLines = {}
  if grantedEffect.qualityStats and data.describeStats and grantedEffect.statDescriptionScope then
    local qstats = {}
    for _, stat in ipairs(grantedEffect.qualityStats) do
      qstats[stat[1]] = (qstats[stat[1]] or 0) + math.floor(stat[2] * 20)
    end
    local qdesc = data.describeStats(qstats, grantedEffect.statDescriptionScope)
    for _, line in ipairs(qdesc) do table.insert(qualityLines, line) end
  end

  return {
    name         = gem.name,
    baseTypeName = gem.baseTypeName,
    tags         = gem.tagString,
    support      = grantedEffect.support and true or false,
    castTime     = grantedEffect.castTime,
    description  = grantedEffect.description,
    variants     = variants,
    maxLevel     = maxLevel,
    perLevel     = perLevel,
    qualityLines = qualityLines,
  }
end

-- Ported from pob-mcp upstream (lua/pob_ops.lua, feat/ailment-magnitude).
-- PoB colour codes are display-only: "^8" for grey, "^xRRGGBB" for literal.
local function stripColourCodes(text)
  if type(text) ~= 'string' then return text end
  return (text:gsub('%^[xX]%x%x%x%x%x%x', ''):gsub('%^%d', ''))
end

local function leadingNumber(text)
  return tonumber(tostring(stripColourCodes(text)):match('%-?%d+%.?%d*') or '')
end

-- PoB only *applies* a non-damaging ailment to the enemy when the source is
-- guaranteed (a ShockBase/Override/Minimum mod) or when the player has filled
-- in the matching "Effect of X" config. A chance-to-shock skill produces
-- neither, so output.CurrentShock stays 0 and every downstream number silently
-- ignores the ailment. The magnitude the skill would actually inflict is
-- computed in CalcOffence, but only into the CALCS-mode breakdown table, never
-- into output. Read it back out so callers can see both halves.
--
-- breakdown[<Ailment>DPS].rowList is an effect-by-enemy-threshold curve. The
-- one row whose threshold carries a colour-coded tag is the enemy currently
-- configured; the rest are reference points.
local function readAilmentBreakdown(breakdown, ailment)
  local rows = breakdown and breakdown[ailment .. 'DPS'] and breakdown[ailment .. 'DPS'].rowList
  if type(rows) ~= 'table' then return nil, nil end
  local table_, atConfiguredEnemy = {}, nil
  for _, row in ipairs(rows) do
    local threshold = leadingNumber(row.thresh)
    local effect = leadingNumber(row.effect)
    if threshold and effect then
      local isConfiguredEnemy = type(row.thresh) == 'string' and row.thresh:find('%^') ~= nil
      table_[#table_ + 1] = {
        ailmentThreshold = threshold,
        effect = effect,
        note = stripColourCodes(row.effect):match('%((.-)%)'),
        isConfiguredEnemy = isConfiguredEnemy or nil,
      }
      if isConfiguredEnemy then atConfiguredEnemy = effect end
    end
  end
  if #table_ == 0 then return nil, nil end
  return table_, atConfiguredEnemy
end

-- PoB names the enemy-ailment config vars five different ways
-- (conditionShockEffect but conditionEnemyChilledEffect but
-- conditionScorchedEffect...), so guessing them from the ailment name is wrong
-- for most of them. Derive both vars from the option list itself: the effect
-- control is a 'count' gated on the enemy condition it belongs to, and that
-- gate names the ailment.
local ailmentConfigIndex
local function getAilmentConfigIndex()
  if ailmentConfigIndex then return ailmentConfigIndex end
  ailmentConfigIndex = {}
  local ok, varList = pcall(LoadModule, "Modules/ConfigOptions")
  if not ok or type(varList) ~= 'table' then return ailmentConfigIndex end
  for _, varData in ipairs(varList) do
    local gate = varData.var and varData.type == 'count' and varData.ifOption
    local suffix = type(gate) == 'string' and gate:match('^conditionEnemy(%a+)$')
    -- More than one count control hangs off the same gate (ShockStacks shares
    -- conditionEnemyShocked with the effect field), so match the label too.
    local isEffectControl = suffix
      and stripColourCodes(varData.label or ''):match('^Effect of') ~= nil
    if isEffectControl then
      -- "Shocked" -> Shock, "Scorched" -> Scorch, "Brittle" -> Brittle.
      -- Longest match wins so a future ailment cannot shadow a shorter name.
      local best
      for name in pairs((data and data.nonDamagingAilment) or {}) do
        if suffix:sub(1, #name) == name and (not best or #name > #best) then best = name end
      end
      if best then
        ailmentConfigIndex[best] = { effectVar = varData.var, enabledVar = gate }
      end
    end
  end
  return ailmentConfigIndex
end

function M.get_ailments()
  local output, err = M.get_main_output()
  if not output then return nil, err end
  local configInput = build.configTab and build.configTab.input or {}
  local configIndex = getAilmentConfigIndex()
  -- BuildOutput populates two environments; the breakdown only exists in the
  -- CALCS-mode one, and get_main_output hands back the MAIN-mode output.
  local env = build.calcsTab.calcsEnv
  local breakdown = env and env.player and env.player.breakdown or nil

  -- Freeze is the one non-damaging ailment measured in seconds rather than as
  -- an effect magnitude, and CalcPerform's ailment loop skips it for that
  -- reason. It is also the only entry with no default magnitude, so filter on
  -- the data rather than hardcoding a list that would drift.
  local names = {}
  for name, ailment in pairs((data and data.nonDamagingAilment) or {}) do
    if ailment.default ~= nil then names[#names + 1] = name end
  end
  table.sort(names)

  local result = {}
  for _, name in ipairs(names) do
    local chanceOnHit = tonumber(output[name .. 'ChanceOnHit']) or 0
    local chanceOnCrit = tonumber(output[name .. 'ChanceOnCrit']) or 0
    if chanceOnHit > 0 or chanceOnCrit > 0 or (tonumber(output['Current' .. name]) or 0) > 0 then
      local thresholdTable, calculated = readAilmentBreakdown(breakdown, name)
      local applied = tonumber(output['Current' .. name]) or 0
      -- Below the game's minimum the ailment does not land at all, so a small
      -- calculatedEffect must not be read as "a small amount of shock".
      local minimum = data.nonDamagingAilment[name].min
      local config = configIndex[name] or {}
      result[#result + 1] = {
        name = name,
        chanceOnHit = chanceOnHit,
        chanceOnCrit = chanceOnCrit,
        effectMod = tonumber(output[name .. 'EffectMod']),
        duration = tonumber(output[name .. 'Duration']),
        minimumEffect = minimum,
        maximumEffect = tonumber(output['Maximum' .. name]),
        appliedEffect = applied,
        calculatedEffect = calculated,
        -- Scorch, Brittle and Sap have a minimum of 0, so a zero magnitude
        -- would otherwise read as "lands" and raise a warning about nothing.
        landsOnConfiguredEnemy = (calculated ~= nil and calculated > 0
          and calculated >= (minimum or 0)) or nil,
        creditedInCalc = applied > 0,
        effectConfigVar = config.effectVar,
        enabledConfigVar = config.enabledVar,
        enabledOnEnemy = config.enabledVar ~= nil
          and configInput[config.enabledVar] == true or nil,
        thresholdTable = thresholdTable,
      }
    end
  end
  return { ailments = result }
end

-- PoB's own warning list: the exact lines rendered behind the "N Warnings" bar
-- in the GUI (Build.lua: self.controls.warnings.lines). This is the only
-- reliable source for things PoB validates internally but never exposes as a
-- stat: unmet attribute requirements ("You do not meet the Dexterity
-- requirement of Faster Attacks"), unreserved-mana problems, passive point
-- overruns, and so on. buildMode:RefreshStatList() is what clears and refills
-- the list (OnFrame calls it after each rebuild), so rebuild the output and call
-- it here; otherwise the lines are from the last frame, before any API change in
-- this request.
function M.get_warnings()
  if not build then
    return nil, "build not initialized"
  end
  if build.calcsTab and build.calcsTab.BuildOutput then
    build.calcsTab:BuildOutput()
  end
  if build.RefreshStatList and build.controls and build.controls.warnings then
    local ok, err = pcall(build.RefreshStatList, build)
    if not ok then return nil, "RefreshStatList failed: " .. tostring(err) end
  end
  local lines = build.controls and build.controls.warnings and build.controls.warnings.lines
  local out = {}
  if type(lines) == "table" then
    for _, line in pairs(lines) do
      if type(line) == "string" then
        table.insert(out, line)
      end
    end
  end
  table.sort(out)
  return { warnings = out, count = #out }
end

-- ============================================================
-- batch_modify: up to 25 changes applied all-or-nothing
-- ============================================================
-- Ported from upstream ianderse/pob-mcp #58 (9f7b382). Every change is validated
-- before anything is touched, the build is snapshotted with SaveDB, and the first
-- change that fails (or raises) restores the snapshot.
--
-- Rollback differs by mode. Headless: loadBuildFromXML reloads synchronously and
-- the restored stats are checked here. GUI (TCP): PoB switches builds on its next
-- frame, so the reload can only be started here; the result says so and carries
-- the pre-batch stats for the caller to verify once the reload has happened.
local MAX_BATCH_CHANGES = 25

local function finiteNumbers(tbl)
  local out = {}
  for k, v in pairs(tbl or {}) do
    if type(k) == 'string' and type(v) == 'number' and v == v and v ~= math.huge and v ~= -math.huge then
      out[k] = v
    end
  end
  return out
end

-- Reject a malformed change before the build is touched.
local function validateBatchChange(change)
  if type(change) ~= 'table' then return 'change must be an object' end
  local ctype = change.type
  if ctype == 'equip_item' then
    if type(change.item_text) ~= 'string' or #change.item_text == 0 then return 'equip_item needs item_text' end
    if #change.item_text > MAX_ITEM_TEXT_LENGTH then
      return string.format('item_text too long (max %d bytes)', MAX_ITEM_TEXT_LENGTH)
    end
    if type(change.slot) ~= 'string' or change.slot == '' then return 'equip_item needs slot (an exact PoB slot name such as "Body Armour")' end
    if not (build.itemsTab and build.itemsTab.slots and build.itemsTab.slots[change.slot]) then
      return 'unknown slot: ' .. change.slot
    end
  elseif ctype == 'set_config' then
    if type(change.config) ~= 'table' or next(change.config) == nil then return 'set_config needs a non-empty config object' end
  elseif ctype == 'set_tree' then
    if type(change.nodes) ~= 'table' then return 'set_tree needs a nodes array' end
  elseif ctype == 'update_tree_delta' then
    if type(change.addNodes) ~= 'table' and type(change.removeNodes) ~= 'table' then
      return 'update_tree_delta needs addNodes and/or removeNodes'
    end
  elseif ctype == 'set_flask_active' then
    local idx = tonumber(change.index)
    if not idx or idx < 1 or idx > NUM_FLASK_SLOTS or type(change.active) ~= 'boolean' then
      return string.format('set_flask_active needs index 1-%d and a boolean active', NUM_FLASK_SLOTS)
    end
  elseif ctype == 'set_level' then
    local lvl = tonumber(change.level)
    if not lvl or lvl < MIN_PLAYER_LEVEL or lvl > MAX_PLAYER_LEVEL then
      return string.format('set_level needs level %d-%d', MIN_PLAYER_LEVEL, MAX_PLAYER_LEVEL)
    end
  else
    return 'unknown change type: ' .. tostring(ctype)
  end
  return nil
end

-- true on success, or false plus a reason. A partial application counts as failure.
local function applyBatchChange(change)
  local ctype = change.type
  local res, err
  if ctype == 'equip_item' then
    res, err = M.add_item_text({ text = change.item_text, slotName = change.slot })
  elseif ctype == 'set_config' then
    local cfg = {}
    for k, v in pairs(change.config) do cfg[k] = v end
    res, err = M.set_config(cfg)
    if res and type(res.rejected) == 'table' and next(res.rejected) ~= nil then
      local parts = {}
      for key, why in pairs(res.rejected) do table.insert(parts, tostring(key) .. ': ' .. tostring(why)) end
      table.sort(parts)
      return false, 'config rejected (' .. table.concat(parts, '; ') .. ')'
    end
  elseif ctype == 'set_tree' then
    res, err = M.set_tree(change)
    if res then
      -- set_tree reports no dropped nodes; check every requested node landed.
      local missing = {}
      for _, id in ipairs(change.nodes) do
        local n = tonumber(id)
        if n and not (build.spec.allocNodes and build.spec.allocNodes[n]) then table.insert(missing, tostring(n)) end
      end
      if #missing > 0 then
        return false, 'nodes not allocated (disconnected or invalid): ' .. table.concat(missing, ', ')
      end
    end
  elseif ctype == 'update_tree_delta' then
    res, err = M.update_tree_delta(change)
    if res and res.droppedNodes and #res.droppedNodes > 0 then
      local ids = {}
      for _, id in ipairs(res.droppedNodes) do table.insert(ids, tostring(id)) end
      return false, 'nodes could not be allocated (disconnected or invalid): ' .. table.concat(ids, ', ')
    end
  elseif ctype == 'set_flask_active' then
    res, err = M.set_flask_active(change)
  elseif ctype == 'set_level' then
    res, err = M.set_level(change.level)
  end
  if not res then return false, tostring(err or 'operation failed') end
  return true
end

-- Returns { applied, delta } on success. On failure returns nil, message, info,
-- where info.rollback is 'verified' / 'differs' / 'failed' (headless) or
-- 'pending' (GUI, with info.before = the pre-batch stats to verify against).
function M.batch_modify(params, hooks)
  if not build or not build.calcsTab then return nil, 'build not initialized' end
  if type(params) ~= 'table' or type(params.changes) ~= 'table' or #params.changes == 0 then
    return nil, 'changes must be a non-empty array'
  end
  local changes = params.changes
  if #changes > MAX_BATCH_CHANGES then
    return nil, string.format('too many changes (max %d)', MAX_BATCH_CHANGES)
  end
  for i, change in ipairs(changes) do
    local bad = validateBatchChange(change)
    if bad then return nil, string.format('change %d invalid: %s (nothing was applied)', i, bad) end
  end

  local headless = type(_G.loadBuildFromXML) == 'function'
  if not headless and not (_G.main and main.SetMode) then
    return nil, 'cannot restore a snapshot in this mode, so nothing was applied'
  end

  local output, err = M.get_main_output()
  if not output then return nil, err end
  local before = finiteNumbers(output)

  -- No snapshot, no batch: without one a failure part-way could not be undone.
  local snapshot = build:SaveDB('batch-rollback')
  if type(snapshot) ~= 'string' or #snapshot == 0 then
    return nil, 'cannot snapshot the build, so nothing was applied'
  end
  local buildName = build.buildName and tostring(build.buildName) or 'API Build'
  local dbFileName = (type(build.dbFileName) == 'string') and build.dbFileName or ''

  local function rollback()
    if not headless then
      -- Same preparation the open_build_xml handler does before PoB reloads.
      if hooks and type(hooks.beforeReload) == 'function' then pcall(hooks.beforeReload) end
      local ok, rerr = M.open_build_xml({ xml = snapshot, name = buildName, path = dbFileName, force = true })
      if not ok then return 'failed', 'ROLLBACK FAILED, the build is in an unknown state: ' .. tostring(rerr) end
      return 'pending', 'restoring the pre-batch snapshot (PoB reloads it on its next frame)'
    end
    local loaded, loadErr = pcall(_G.loadBuildFromXML, snapshot, buildName)
    if not loaded then return 'failed', 'ROLLBACK FAILED, the build is in an unknown state: ' .. tostring(loadErr) end
    if not build or not build.calcsTab then return 'failed', 'ROLLBACK FAILED, the build did not reload' end
    local restored = M.get_main_output()
    if not restored then return 'differs', 'rolled back, but stats could not be re-read to verify' end
    local after = finiteNumbers(restored)
    local differing = {}
    for k, v in pairs(before) do
      if after[k] == nil or math.abs(after[k] - v) > 1e-6 * math.max(1, math.abs(v)) then table.insert(differing, k) end
    end
    if #differing > 0 then
      table.sort(differing)
      return 'differs', string.format('rolled back, but %d stat(s) differ from before (e.g. %s)', #differing, differing[1])
    end
    return 'verified', 'rolled back, restored build verified identical'
  end

  for i, change in ipairs(changes) do
    local called, ok, why = pcall(applyBatchChange, change)
    if not called then ok, why = false, tostring(ok) end
    if not ok then
      local state, note = rollback()
      return nil, string.format('change %d (%s) failed: %s; %s', i, tostring(change.type), tostring(why), note),
        { rollback = state, before = before }
    end
  end

  build.buildFlag = true
  local afterOutput = M.get_main_output()
  if not afterOutput then
    local state, note = rollback()
    return nil, 'could not read stats after the changes; ' .. note, { rollback = state, before = before }
  end
  local after = finiteNumbers(afterOutput)
  local delta = {}
  for k, v in pairs(after) do
    local b = before[k]
    if b ~= nil and math.abs(v - b) > 1e-6 then
      delta[k] = { before = b, after = v }
    end
  end
  return { applied = #changes, delta = delta }
end

return M

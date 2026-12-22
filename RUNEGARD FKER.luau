-- Custom Walk/Tween Auto Farm + Auto Mine + Potions + Settings (Runegard)
-- Mystrix-inspired sidebar UI, event-driven caches & listeners, zero redundant loops, no premade UI library.

if type(setthreadidentity) == "function" then
	pcall(setthreadidentity, 8)
end

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local PathfindingService = game:GetService("PathfindingService")
local UserInputService = game:GetService("UserInputService")
local TeleportService = game:GetService("TeleportService")
local HttpService = game:GetService("HttpService")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
local ENV = (type(getgenv) == "function" and getgenv()) or _G

-- Unload any previous instance cleanly
if type(ENV.__RunegardAutoFarmCleanup) == "function" then
	pcall(ENV.__RunegardAutoFarmCleanup)
end

-- Game references
local GameConfig = require(ReplicatedStorage:WaitForChild("GameConfig"))
local ItemDefs = require(ReplicatedStorage:WaitForChild("ItemDefs"))
local ClassDefs = require(ReplicatedStorage:WaitForChild("ClassDefs"))
local LoginRewardDefs = require(ReplicatedStorage:WaitForChild("LoginRewardDefs"))
local PlayerAnims = require(ReplicatedStorage:WaitForChild("PlayerAnims"))
local TargetLock = require(ReplicatedStorage:WaitForChild("TargetLock"))
local QuestGuide = require(ReplicatedStorage:WaitForChild("QuestGuide"))
local okLootReq, LootRequestsClient = pcall(require, ReplicatedStorage:FindFirstChild("LootRequestsClient"))
if not okLootReq then
	LootRequestsClient = nil
end
local Remotes = ReplicatedStorage:WaitForChild("Remotes")
-- Remote refs packed into one table to stay under the 200-local register limit.
local RM: { [string]: any } = {}
do
	local function rf(name: string)
		return Remotes:FindFirstChild(name)
	end
	RM.SetRun = rf("SetRun")
	RM.UseItem = rf("UseItem")
	RM.GetInventory = rf("GetInventory")
	RM.InventoryChanged = rf("InventoryChanged")
	RM.DefeatChoice = rf("DefeatChoice")
	RM.UseSkill = rf("UseSkill")
	RM.EquipBest = rf("EquipBest")
	RM.Craft = rf("Craft")
	RM.LoginReward = rf("LoginReward")
	RM.GetMonsterIndex = rf("GetMonsterIndex")
	RM.LevelUp = rf("LevelUp")
	RM.Mount = rf("Mount")
	RM.SheathToggle = rf("SheathToggle")
	RM.GetAchievements = rf("GetAchievements")
	RM.AchvAction = rf("AchvAction")
end

TargetLock.Start()

-- Build sorted potion catalogs once from ItemDefs
local hpPotions = {} -- { { Id, Heal } } sorted ascending by Heal
local spPotions = {} -- { { Id, Heal } } sorted ascending by Heal
for id, def in pairs(ItemDefs.Items or {}) do
	local use = def.use
	if type(use) == "table" then
		if type(use.HP) == "number" and use.HP > 0 then
			table.insert(hpPotions, { Id = id, Heal = use.HP })
		elseif type(use.SP) == "number" and use.SP > 0 then
			table.insert(spPotions, { Id = id, Heal = use.SP })
		end
	end
end
table.sort(hpPotions, function(a, b) return a.Heal < b.Heal end)
table.sort(spPotions, function(a, b) return a.Heal < b.Heal end)

-- Build sorted ore list once from GameConfig.Ores
local oreTypes = {} -- { { Name, MinPower, Hits } }
for name, cfg in pairs(GameConfig.Ores or {}) do
	table.insert(oreTypes, {
		Name = name,
		MinPower = tonumber(cfg.MinPower) or 1,
		Hits = tonumber(cfg.Hits) or 1,
	})
end
table.sort(oreTypes, function(a, b)
	if a.MinPower == b.MinPower then
		if a.Hits == b.Hits then
			return a.Name < b.Name
		end
		return a.Hits < b.Hits
	end
	return a.MinPower < b.MinPower
end)

-- Config & State
local CONFIG_FILE = "fker_runegard_cfg.json"
local LEGACY_PCT_STEPS = { 30, 50, 70 } -- old cycle-button config only, for migration
local MOVE_MODES = { "Walk", "Tween" }
local TWEEN_MIN_SPEED, TWEEN_MAX_SPEED = 16, 80
local TWEEN_WARN_SPEED = 60 -- above this the Security Check is likely to trigger
local TWEEN_DEFAULT_SPEED = 44 -- safer default: high tween speeds can trigger the Security Check
local farmTweenSpeed = TWEEN_DEFAULT_SPEED
local mineTweenSpeed = TWEEN_DEFAULT_SPEED

local DEFAULT_WIDTH, DEFAULT_HEIGHT = 800, 560
local MIN_WIDTH, MAX_WIDTH = 360, 1000
local MIN_HEIGHT, MAX_HEIGHT = 260, 760

local function clampWindowToViewport(w: number, h: number): (number, number)
	local cam = workspace.CurrentCamera
	if cam and cam.ViewportSize.X > 0 and cam.ViewportSize.Y > 0 then
		local maxW = math.max(MIN_WIDTH, math.floor(cam.ViewportSize.X - 24))
		local maxH = math.max(MIN_HEIGHT, math.floor(cam.ViewportSize.Y - 24))
		return math.clamp(w, MIN_WIDTH, math.min(MAX_WIDTH, maxW)), math.clamp(h, MIN_HEIGHT, math.min(MAX_HEIGHT, maxH))
	end
	return math.clamp(w, MIN_WIDTH, MAX_WIDTH), math.clamp(h, MIN_HEIGHT, MAX_HEIGHT)
end

local currentWidth, currentHeight = clampWindowToViewport(DEFAULT_WIDTH, DEFAULT_HEIGHT)
local sidebarCollapsed = false
local unloaded = false
local minimized = false

local autoFarm = false
local autoMine = false
local autoSkills = true
local autoRespawnTown = true
local autoSprint = true
local farmMoveModeIndex = 1 -- 1 = Walk, 2 = Tween
local mineMoveModeIndex = 1 -- 1 = Walk, 2 = Tween

local autoHpPot = false
local autoSpPot = false
local hpThresholdPct = 50 -- trigger HP potion at <= this % HP (user-typed 0-100)
local spThresholdPct = 50 -- trigger SP potion at <= this % SP (user-typed 0-100)

local antiAfkEnabled = true
local autoReconnectEnabled = true
local autoRunEnabled = true
local autoSaveEnabled = true

local killCount = 0
local minedCount = 0
-- Per-mob kill tally for the Auto Farm even split: the farm always picks the
-- selected mob with the fewest kills, so 2 selections run 50/50 and 3 run 33/33/33.
local enemyKillCount: { [string]: number } = {}
local knownEnemyMap: { [string]: { Key: string, Name: string, Level: number, Boss: boolean, WorldZone: string, Respawn: number } } = {}
local enemyTypes: { { Key: string, Name: string, Level: number, Boss: boolean, WorldZone: string, Respawn: number } } = {}
local bossDeadUntil: { [string]: number } = {}
local selectedEnemies: { [string]: boolean } = { Goblin = true } -- empty = Any
local selectedOres: { [string]: boolean } = { Copper = true } -- empty = Any (Mineable)

local autoEquipBestGear = false
local autoEquipBestTitle = false
local autoCraftBest = false
local selectedCraftCats: { [string]: boolean } = { Sword = true, Pickaxe = true } -- empty = All
local Timers: { [string]: any } = {
	lastEquipBestAt = 0,
	equipBestPending = false,
	lastEquipTitleAt = 0,
	equipTitlePending = false,
	lastCraftAt = 0,
	craftPending = false,
	claimGiftsPending = false,
	nextGiftResetScheduled = false,
	sessionStartedAt = os.clock(),
	deathCount = 0,
	wasAlive = true,
	killsAtStart = 0,
	minedAtStart = 0,
	coinsAtStart = nil,
	humanizeEnabled = true,
	profileSelected = "",
	autoLoadConfig = false,
	profiles = {},
}

-- Humanized delay helper, zone->town map (scoped: register budget).
do
	local rnd = math.random
	function Timers.humanWait(base: number, spread: number?): number
		if not Timers.humanizeEnabled then
			return base
		end
		local s = spread or 0.22
		return math.max(0.02, base * (1 + (rnd() * 2 - 1) * s))
	end
	local jadeZones = { Jadegrove = true, BambooGrove = true, LotusMarsh = true, CloudstepPeaks = true }
	function Timers.townOfZone(zone: string): string?
		if zone == "Town" or zone == "Field" or zone == "Highlands" or zone == "Desert" then
			return "Town"
		end
		if zone == "Aldermere" or zone == "Whisperwood" or zone == "Frostpeak" or zone == "SunkenRuins" then
			return "Aldermere"
		end
		if jadeZones[zone] then
			return "Jadegrove"
		end
		return nil
	end
end

local inventoryItems: { [string]: number } = {}
local currentTarget: Model? = nil
local targetHpConn: RBXScriptConnection? = nil
local myHpConn: RBXScriptConnection? = nil
local myToolConn: RBXScriptConnection? = nil
local invRefreshPending = false
local lastAttackAt = 0
local lastSkillAttemptAt = 0
local lastDefeatAt = 0
local lastReconnectAt = 0
local lastDismountAt = 0
local lastUnsheathAt = 0
local nextItemAt = 0
local nextHpPotAt = 0
local hpRetryScheduled = false
local spRetryScheduled = false

local SKILL_KEYS = { "Z", "X", "C", "V" }
local skillBarMap: { [string]: string } = {}
local skillLevels: { [string]: number } = {}
local skillRetryAt: { [string]: number } = {}
local skillCooldowns: { [string]: number } = {}
local skillCasting = false

local connections: { RBXScriptConnection } = {}
local securityCheckActive = false
local securityCheckGui: GuiObject? = nil
local securityAlertShownAt = 0
local securityWatchConns: { RBXScriptConnection } = {}
local raycastParams = RaycastParams.new()
raycastParams.FilterType = Enum.RaycastFilterType.Exclude
raycastParams.IgnoreWater = true

local function track(conn: RBXScriptConnection)
	table.insert(connections, conn)
	return conn
end

local function clearConnections(list: { RBXScriptConnection })
	for i = #list, 1, -1 do
		local c = list[i]
		if c.Connected then
			c:Disconnect()
		end
		list[i] = nil
	end
end

-- Forward UI updaters needed by earlier listeners (Security Check + CharacterAdded).
local UI: { [string]: any } = {}
local updateStatsUI: () -> ()
local setActionStatus: (string) -> ()

-- Security Check (anti-bot captcha) detection + anti-detect solver pause.
-- The anti-detect layer reads the visible glyphs and answers through the real
-- dialog; automation still pauses here until the dialog closes.
local function guiText(inst: Instance): string?
	if inst:IsA("TextLabel") or inst:IsA("TextButton") or inst:IsA("TextBox") then
		return inst.Text
	end
	return nil
end

local function findSecurityCheckGui(root: Instance?): GuiObject?
	if not root then
		return nil
	end
	for _, d in ipairs(root:GetDescendants()) do
		if d:IsA("TextLabel") then
			local t = d.Text or ""
			if string.find(t, "Security Check", 1, true) or string.find(t, "Type the code below", 1, true) then
				if d.Visible then
					return d
				end
				-- text matched but hidden: walk up in case a parent dialog is actually visible
				local p = d.Parent
				while p and p:IsA("GuiObject") do
					if p.Visible then
						return p
					end
					p = p.Parent
				end
			end
		end
	end
	return nil
end

local function updateSecurityCheckState()
	if unloaded then
		return
	end
	local pg = LocalPlayer and LocalPlayer:FindFirstChildOfClass("PlayerGui")
	local found = pg and findSecurityCheckGui(pg) or nil
	local nowActive = found ~= nil
	if nowActive and not securityCheckActive then
		securityCheckActive = true
		securityCheckGui = found
		if UI.securityBanner then
			UI.securityBanner.Visible = true
			UI.securityBanner.Text = "SECURITY CHECK OPEN - anti-detect solving..."
		end
		setActionStatus("Current Action: Security Check - auto-solving...")
		local now = os.clock()
		if now - securityAlertShownAt > 30 then
			securityAlertShownAt = now
			warn("[FKER] Security Check detected - anti-detect solving it automatically.")
		end
	elseif not nowActive and securityCheckActive then
		securityCheckActive = false
		securityCheckGui = nil
		if UI.securityBanner then
			UI.securityBanner.Visible = false
		end
		setActionStatus("Current Action: Idle")
	end
end

-- Threshold % helpers (user-typed, e.g. "20" or "20%" -> 20, clamped 0-100)
local function clampThresholdPct(v: number): number
	return math.clamp(math.floor(v), 0, 100)
end

local function parseThresholdPct(raw: string?): number?
	if type(raw) ~= "string" then
		return nil
	end
	local cleaned = raw:match("[-+]?%d+%.?%d*") -- first number typed, e.g. "HP Threshold <= 20%" -> "20"
	local n = tonumber(cleaned)
	if not n then
		return nil
	end
	return clampThresholdPct(n)
end

local function formatThresholdPct(v: number): string
	return string.format("%d%%", clampThresholdPct(v))
end

local function clampTweenSpeed(v: number): number
	return math.clamp(math.floor(v), TWEEN_MIN_SPEED, TWEEN_MAX_SPEED)
end

local function parseTweenSpeed(raw: string?): number?
	if type(raw) ~= "string" then
		return nil
	end
	local cleaned = raw:match("[-+]?%d+%.?%d*")
	local n = tonumber(cleaned)
	if not n then
		return nil
	end
	return clampTweenSpeed(n)
end

local function formatTweenSpeed(v: number): string
	return string.format("%d", clampTweenSpeed(v))
end

-- Config Save / Load
local function saveConfig(force: boolean?)
	if not (force or autoSaveEnabled) then
		return
	end
	if type(writefile) ~= "function" then
		return
	end
	local data = {
		selectedEnemies = selectedEnemies,
		selectedOres = selectedOres,
		selectedCraftCats = selectedCraftCats,
		autoCraftBest = autoCraftBest,
		farmMoveModeIndex = farmMoveModeIndex,
		mineMoveModeIndex = mineMoveModeIndex,
		farmTweenSpeed = farmTweenSpeed,
		mineTweenSpeed = mineTweenSpeed,
		autoSkills = autoSkills,
		autoRespawnTown = autoRespawnTown,
		autoSprint = autoSprint,
		autoHpPot = autoHpPot,
		hpThresholdPct = hpThresholdPct,
		autoSpPot = autoSpPot,
		spThresholdPct = spThresholdPct,
		antiAfkEnabled = antiAfkEnabled,
		autoReconnectEnabled = autoReconnectEnabled,
		autoRunEnabled = autoRunEnabled,
		autoSaveEnabled = autoSaveEnabled,
		autoEquipBestGear = autoEquipBestGear,
		autoEquipBestTitle = autoEquipBestTitle,
		autoClaimGifts = autoClaimGifts,
		currentWidth = currentWidth,
		currentHeight = currentHeight,
		profileName = Timers.profileSelected,
		autoLoadConfig = Timers.autoLoadConfig,
	}
	local ok, json = pcall(HttpService.JSONEncode, HttpService, data)
	if ok and type(json) == "string" then
		pcall(writefile, CONFIG_FILE, json)
	end
end

local function loadConfig()
	if type(isfile) ~= "function" or type(readfile) ~= "function" then
		return
	end
	local existsOk, exists = pcall(isfile, CONFIG_FILE)
	if not (existsOk and exists) then
		return
	end
	local readOk, raw = pcall(readfile, CONFIG_FILE)
	if not (readOk and type(raw) == "string" and raw ~= "") then
		return
	end
	local decOk, cfg = pcall(HttpService.JSONDecode, HttpService, raw)
	if not (decOk and type(cfg) == "table") then
		return
	end
	if cfg.autoSaveEnabled == false then
		autoSaveEnabled = false
		return
	end
	if type(cfg.selectedEnemies) == "table" then
		selectedEnemies = cfg.selectedEnemies
	end
	if type(cfg.selectedOres) == "table" then
		selectedOres = cfg.selectedOres
	end
	if type(cfg.selectedCraftCats) == "table" then
		selectedCraftCats = cfg.selectedCraftCats
	end
	if type(cfg.autoCraftBest) == "boolean" then autoCraftBest = cfg.autoCraftBest end
local function loadMoveIndex(v: any): number?
	if type(v) ~= "number" then
		return nil
	end
	-- Old saved value 3 = removed Teleport mode: fall back to Tween (2).
	if v == 3 then
		return 2
	end
	if MOVE_MODES[v] then
		return v
	end
	return nil
end
	do
		local fv = loadMoveIndex(cfg.farmMoveModeIndex) or loadMoveIndex(cfg.moveModeIndex)
		if fv then
			farmMoveModeIndex = fv
		end
		local mv = loadMoveIndex(cfg.mineMoveModeIndex) or loadMoveIndex(cfg.moveModeIndex)
		if mv then
			mineMoveModeIndex = mv
		end
	end
	if type(cfg.farmTweenSpeed) == "number" then farmTweenSpeed = clampTweenSpeed(cfg.farmTweenSpeed) end
	if type(cfg.mineTweenSpeed) == "number" then mineTweenSpeed = clampTweenSpeed(cfg.mineTweenSpeed) end
	if type(cfg.autoSkills) == "boolean" then autoSkills = cfg.autoSkills end
	if type(cfg.autoRespawnTown) == "boolean" then autoRespawnTown = cfg.autoRespawnTown end
	if type(cfg.autoSprint) == "boolean" then autoSprint = cfg.autoSprint end
	if type(cfg.autoHpPot) == "boolean" then autoHpPot = cfg.autoHpPot end
	if type(cfg.hpThresholdPct) == "number" then
		hpThresholdPct = clampThresholdPct(cfg.hpThresholdPct)
	elseif type(cfg.hpPctIndex) == "number" and LEGACY_PCT_STEPS[cfg.hpPctIndex] then
		hpThresholdPct = LEGACY_PCT_STEPS[cfg.hpPctIndex] -- migrate old 30/50/70 config
	end
	if type(cfg.autoSpPot) == "boolean" then autoSpPot = cfg.autoSpPot end
	if type(cfg.spThresholdPct) == "number" then
		spThresholdPct = clampThresholdPct(cfg.spThresholdPct)
	elseif type(cfg.spPctIndex) == "number" and LEGACY_PCT_STEPS[cfg.spPctIndex] then
		spThresholdPct = LEGACY_PCT_STEPS[cfg.spPctIndex] -- migrate old 30/50/70 config
	end
	if type(cfg.antiAfkEnabled) == "boolean" then antiAfkEnabled = cfg.antiAfkEnabled end
	if type(cfg.autoReconnectEnabled) == "boolean" then autoReconnectEnabled = cfg.autoReconnectEnabled end
	if type(cfg.autoRunEnabled) == "boolean" then autoRunEnabled = cfg.autoRunEnabled end
	if type(cfg.autoEquipBestGear) == "boolean" then autoEquipBestGear = cfg.autoEquipBestGear end
	if type(cfg.autoEquipBestTitle) == "boolean" then autoEquipBestTitle = cfg.autoEquipBestTitle end
	if type(cfg.autoClaimGifts) == "boolean" then autoClaimGifts = cfg.autoClaimGifts end
	if type(cfg.profileName) == "string" and cfg.profileName ~= "" then Timers.profileSelected = cfg.profileName end
	if type(cfg.autoLoadConfig) == "boolean" then Timers.autoLoadConfig = cfg.autoLoadConfig end
	if type(cfg.currentWidth) == "number" and type(cfg.currentHeight) == "number" then
		currentWidth, currentHeight = clampWindowToViewport(cfg.currentWidth, cfg.currentHeight)
	end
end

loadConfig()

-- World & Helper Functions
local function getMonstersFolder(): Folder?
	return workspace:FindFirstChild("Monsters") :: Folder?
end

local function isAliveMonster(model: Instance?): boolean
	if not (model and model:IsA("Model") and model.Parent) then
		return false
	end
	if model:GetAttribute("DiedAt") ~= nil then
		return false
	end
	local hum = model:FindFirstChildOfClass("Humanoid")
	local hrp = model:FindFirstChild("HumanoidRootPart")
	return hum ~= nil and hum.Health > 0 and hrp ~= nil and hrp:IsA("BasePart")
end

local function getMonsterDisplayName(model: Instance): string
	return tostring(model:GetAttribute("MonsterName") or model.Name)
end

local function getPortalVortexPos(portal: Instance): Vector3
	-- VortexFx is nested under the portal's Vortex folder; search descendants so the
	-- walk target lands on the actual vortex disc instead of the portal pivot.
	local vortex = portal:FindFirstChild("VortexFx") or portal:FindFirstChild("VortexFx", true)
	local pivotPos = portal:GetPivot().Position
	if vortex and vortex:IsA("BasePart") then
		return Vector3.new(vortex.Position.X, pivotPos.Y, vortex.Position.Z)
	end
	return pivotPos
end

local function resolvePortalWalkPos(pos: Vector3): Vector3
	for _, container in ipairs({
		workspace:FindFirstChild("Town") and workspace.Town:FindFirstChild("Portals"),
		workspace:FindFirstChild("Map") and workspace.Map:FindFirstChild("Portals"),
	}) do
		if container then
			for _, portal in ipairs(container:GetChildren()) do
				local pPos = portal:GetPivot().Position
				if Vector2.new(pPos.X - pos.X, pPos.Z - pos.Z).Magnitude <= 18 then
					return getPortalVortexPos(portal)
				end
			end
		end
	end
	return pos
end

local function getPortalToFieldPos(): Vector3
	-- Town-side portal walk target. PortalTo("Town","Field") returns this side;
	-- the arrival side in Field is wherever the portal drops you (streamed mobs
	-- appear there on PC). Do NOT invent a Field-space constant here: an earlier
	-- build sent Android clients toward a wrong-frame point and they walked away
	-- from the spawns. Post-arrival travel is handled by spawn fallback targeting
	-- real WorldIndex coordinates instead.
	local town = workspace:FindFirstChild("Town")
	local portals = town and town:FindFirstChild("Portals")
	local portal = portals and portals:FindFirstChild("Portal_Town_Field")
	if portal then
		return getPortalVortexPos(portal)
	end
	local ok, pPos = pcall(QuestGuide.PortalTo, "Town", "Field")
	if ok and typeof(pPos) == "Vector3" then
		return resolvePortalWalkPos(pPos)
	end
	return Vector3.new(0, 3, 304)
end

local function getPortalBetweenZones(fromZone: string, toZone: string): Vector3?
	if fromZone == toZone then
		return nil
	end
	-- Cross-town travel has no walking portal; PortalTo points at the keeper
	-- spot for those, so never treat it as a walking portal.
	local fromTown = Timers.townOfZone(fromZone)
	local toTown = Timers.townOfZone(toZone)
	if fromTown and toTown and fromTown ~= toTown then
		return nil
	end
	-- Standing in a town square (Town, Aldermere or Jadegrove): portal is in the
	-- destination zone's frame.
	if fromZone == "Town" or (fromTown and fromZone == fromTown) then
		if fromZone == "Town" and toZone == "Field" then
			return getPortalToFieldPos()
		end
		local ok, pPos = pcall(QuestGuide.PortalTo, fromZone, toZone)
		if ok and typeof(pPos) == "Vector3" then
			return resolvePortalWalkPos(pPos)
		end
		if fromZone == "Town" and toZone == "Field" then
			return getPortalToFieldPos()
		end
		return nil
	end
	-- In a field and not in target zone: head to the home-town portal in *this* zone's space.
	local okTown, townPos = pcall(QuestGuide.PortalTo, fromZone, fromTown or "Town")
	if okTown and typeof(townPos) == "Vector3" then
		return resolvePortalWalkPos(townPos)
	end
	return nil
end

local function isBossKnownDead(enemyName: string, currentZone: string): boolean
	local info = knownEnemyMap[enemyName]
	if not (info and info.Boss) then
		return false
	end

	-- Authoritative server-wide boss timer from ReplicatedStorage.BossTimers
	local bossTimers = ReplicatedStorage:FindFirstChild("BossTimers")
	if bossTimers and info.Key then
		local attr = bossTimers:GetAttribute(info.Key)
		if type(attr) == "number" then
			if attr <= 0 then
				return false -- Alive now
			end
			if workspace:GetServerTimeNow() < attr then
				return true -- On respawn timer
			end
		end
	end

	local mf = getMonstersFolder()
	if mf then
		for _, m in ipairs(mf:GetChildren()) do
			if getMonsterDisplayName(m) == enemyName and isAliveMonster(m) then
				bossDeadUntil[enemyName] = nil
				return false
			end
		end
	end
	local deadUntil = bossDeadUntil[enemyName]
	if deadUntil and os.clock() < deadUntil then
		return true
	end
	if currentZone == info.WorldZone then
		return true
	end
	return false
end

local BRAMBLEFORD_ZONES = { Town = true, Field = true, Highlands = true, Desert = true }
local ALDERMERE_ZONES = { Aldermere = true, Whisperwood = true, Frostpeak = true, SunkenRuins = true }
local JADEGROVE_ZONES = { Jadegrove = true, BambooGrove = true, LotusMarsh = true, CloudstepPeaks = true }

local function zoneMinLevel(zoneName: string, fallback: number): number
	local z = GameConfig.Zones and GameConfig.Zones[zoneName]
	return (z and (tonumber(z.MinLevel) or tonumber(z.RecommendedLevel) or tonumber(z.Order))) or fallback
end

local function isZoneReachable(targetZone: string, currentZone: string): boolean
	local lv = tonumber(LocalPlayer:GetAttribute("Level")) or 1
	if ALDERMERE_ZONES[targetZone] and BRAMBLEFORD_ZONES[currentZone] then
		if lv < zoneMinLevel("Aldermere", 30) then
			return false
		end
	end
	if JADEGROVE_ZONES[targetZone] and (BRAMBLEFORD_ZONES[currentZone] or ALDERMERE_ZONES[currentZone]) then
		if lv < zoneMinLevel("Jadegrove", 60) then
			return false
		end
	end
	if BRAMBLEFORD_ZONES[targetZone] and ALDERMERE_ZONES[currentZone] then
		return true
	end
	return true
end

local function getDesiredFarmZone(currentZone: string): (string?, string?)
	-- Auto (From Mobs): stay in currentZone if any selected living & reachable mob belongs here, else travel to first living & reachable mob's zone
	if next(selectedEnemies) ~= nil then
		local firstZone: string? = nil
		local sawLocked = false
		local sawDeadBoss = false

		for enemyName, enabled in pairs(selectedEnemies) do
			if enabled and knownEnemyMap[enemyName] then
				local wz = knownEnemyMap[enemyName].WorldZone
				if not isZoneReachable(wz, currentZone) then
					sawLocked = true
				elseif isBossKnownDead(enemyName, currentZone) then
					sawDeadBoss = true
				else
					if wz == currentZone then
						return currentZone, nil
					end
					if not firstZone then
						firstZone = wz
					end
				end
			end
		end

		if firstZone then
			return firstZone, nil
		end
		if sawLocked and not sawDeadBoss then
			return nil, "Zone locked (Lv.30+ Aldermere)"
		end
		return nil, "Waiting for boss respawn..."
	end

	return ((currentZone == "Town") and "Field" or currentZone), nil
end

-- Map each OreType to its available zones once from QuestGuide.OreNodes()
local oreZoneMap: { [string]: { [string]: boolean } } = {}
local oreNodeZoneById: { [number]: string } = {}
local oreNodeList = QuestGuide.OreNodes()
for _, node in ipairs(oreNodeList) do
	if node.k and node.zone then
		oreZoneMap[node.k] = oreZoneMap[node.k] or {}
		oreZoneMap[node.k][node.zone] = true
		if node.i then
			oreNodeZoneById[node.i] = node.zone
		end
	end
end

local function pickReachableMineZone(zoneSet: { [string]: boolean }, currentZone: string, currentIsTown: boolean): (string?, boolean)
	if next(zoneSet) == nil then
		return nil, false
	end
	if not currentIsTown and zoneSet[currentZone] then
		return currentZone, false
	end
	local ordered: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, zKey in ipairs({ "Field", "Desert", "Highlands" }) do
		if zoneSet[zKey] then
			ordered[#ordered + 1] = zKey
			seen[zKey] = true
		end
	end
	local rest: { string } = {}
	for zKey in pairs(zoneSet) do
		if not seen[zKey] then
			rest[#rest + 1] = zKey
		end
	end
	table.sort(rest)
	for _, zKey in ipairs(rest) do
		ordered[#ordered + 1] = zKey
	end
	for _, zKey in ipairs(ordered) do
		if isZoneReachable(zKey, currentZone) then
			return zKey, false
		end
	end
	return nil, true
end

local function getPickaxePowerNow(character: Model?): number
	for _, container in ipairs({ character, LocalPlayer:FindFirstChildOfClass("Backpack") }) do
		if container then
			for _, child in ipairs(container:GetChildren()) do
				if child:IsA("Tool") and child:GetAttribute("ToolType") == "Pickaxe" then
					return tonumber(child:GetAttribute("MinePower")) or 1
				end
			end
		end
	end
	return 1
end

local function getDesiredMineZone(currentZone: string): (string?, string?)
	local currentIsTown = Timers.townOfZone(currentZone) == currentZone
	if next(selectedOres) ~= nil then
		-- Strict ore mode: only the selected ore types may be mined. Track
		-- zones where a selected ore exists, and zones where one is currently
		-- available (not on respawn timer) so multi-select moves to a live ore.
		-- Ores above the current pickaxe power are ignored: the prompt rejects
		-- the swing, so walking there would only park the miner forever.
		local pickPower = getPickaxePowerNow(LocalPlayer.Character)
		local candidateZones: { [string]: boolean } = {}
		local availableZones: { [string]: boolean } = {}
		local neededPower = 0
		for _, node in ipairs(oreNodeList) do
			if type(node) == "table" and type(node.k) == "string" and selectedOres[node.k] then
				local zKey = node.zone
				if zKey and Timers.townOfZone(zKey) ~= zKey then
					local minPower = (GameConfig.Ores[node.k] and tonumber(GameConfig.Ores[node.k].MinPower)) or 1
					if pickPower < minPower then
						if minPower > neededPower then
							neededPower = minPower
						end
					else
						candidateZones[zKey] = true
						local okAvail, avail = pcall(QuestGuide.OreAvailable, node.i)
						if okAvail and avail then
							availableZones[zKey] = true
						end
					end
				end
			end
		end
		if next(candidateZones) == nil then
			if neededPower > pickPower then
				return nil, "Pickaxe Pwr " .. tostring(neededPower) .. " required (yours: " .. tostring(pickPower) .. ")..."
			end
			return nil, "Waiting for selected ore..."
		end
		-- Prefer zones that currently have an available selected node.
		local preferredSet = next(availableZones) ~= nil and availableZones or candidateZones
		local chosen, allLocked = pickReachableMineZone(preferredSet, currentZone, currentIsTown)
		if chosen then
			return chosen, nil
		end
		if allLocked then
			return nil, "Waiting for selected ore (zone locked)..."
		end
		return nil, "Waiting for selected ore..."
	end

	if currentIsTown then
		return "Field", nil
	end
	return currentZone, nil
end

local PREFERRED_MINE_ZONE_RANK = { Field = 1, Desert = 2, Highlands = 3 }

-- Balanced multi-ore picker: among selected, mineable, reachable and currently
-- available ores, pick the type with the fewest mined nodes this session
-- (ties prefer an available node in the current zone, then preferred zone
-- order). Keeps a 50/50 split when two or more ores are selected.
local function chooseBalancedOreTarget(
	currentZone: string,
	myPos: Vector3,
	pickPower: number,
	lockedType: string?,
	counts: { [string]: number }
): (string?, string?, string?)
	local currentIsTown = Timers.townOfZone(currentZone) == currentZone
	local typeInfo: { [string]: { zone: string, rank: number, localDist: number, count: number } } = {}
	local worldZones: { [string]: boolean } = {}
	local neededPower = 0
	local hasMineableSelected = false
	for _, node in ipairs(oreNodeList) do
		local ot = type(node) == "table" and node.k or nil
		local zKey = type(node) == "table" and node.zone or nil
		if type(ot) == "string" and zKey and selectedOres[ot] and Timers.townOfZone(zKey) ~= zKey then
			local minPower = (GameConfig.Ores[ot] and tonumber(GameConfig.Ores[ot].MinPower)) or 1
			if pickPower < minPower then
				if minPower > neededPower then
					neededPower = minPower
				end
			else
				hasMineableSelected = true
				worldZones[zKey] = true
				if isZoneReachable(zKey, currentZone) then
					local okAvail, avail = pcall(QuestGuide.OreAvailable, node.i)
					if okAvail and avail then
						local inCurrent = (not currentIsTown and zKey == currentZone)
						local rank = inCurrent and 0 or (PREFERRED_MINE_ZONE_RANK[zKey] or 100)
						local dist = 0
						if inCurrent then
							local pos = Vector3.new(tonumber(node.x) or 0, tonumber(node.y) or myPos.Y, tonumber(node.z) or 0)
							dist = Vector2.new(pos.X - myPos.X, pos.Z - myPos.Z).Magnitude
						end
						local info = typeInfo[ot]
						if not info then
							typeInfo[ot] = { zone = zKey, rank = rank, localDist = dist, count = counts[ot] or 0 }
						elseif rank < info.rank or (rank == info.rank and rank == 0 and dist < info.localDist) then
							info.zone = zKey
							info.rank = rank
							info.localDist = dist
						end
					end
				end
			end
		end
	end

	local chosenType: string? = nil
	if lockedType and selectedOres[lockedType] and typeInfo[lockedType] then
		chosenType = lockedType
	else
		local bestKey: string? = nil
		for ot, info in pairs(typeInfo) do
			if not bestKey then
				bestKey = ot
			else
				local b = typeInfo[bestKey]
				if info.count < b.count
					or (info.count == b.count and (info.rank < b.rank
						or (info.rank == b.rank and info.localDist < b.localDist)
						or (info.rank == b.rank and info.localDist == b.localDist and ot < bestKey))) then
					bestKey = ot
				end
			end
		end
		chosenType = bestKey
	end
	if chosenType and typeInfo[chosenType] then
		return chosenType, typeInfo[chosenType].zone, nil
	end

	if not hasMineableSelected then
		if neededPower > pickPower then
			return nil, nil, "Pickaxe Pwr " .. tostring(neededPower) .. " required (yours: " .. tostring(pickPower) .. ")..."
		end
		return nil, nil, "Waiting for selected ore..."
	end
	local _, allLocked = pickReachableMineZone(worldZones, currentZone, currentIsTown)
	if allLocked then
		return nil, nil, "Waiting for selected ore (zone locked)..."
	end
	return nil, nil, "Waiting for selected ore..."
end

local function triggerPrompt(pr: ProximityPrompt, pickTool: Tool?)
	-- Enable the prompt first: on Android the prompt starts disabled and only
	-- enables in range; setting Enabled lets fire/InputHold/VIM actually fire it.
	pcall(function()
		pr.Enabled = true
	end)
	-- 1) Executor fire (PC Frost has this; many Android executors do NOT).
	if type(fireproximityprompt) == "function" then
		local ok = pcall(fireproximityprompt, pr)
		if ok then
			for _ = 1, 8 do
				if LocalPlayer:GetAttribute("Mining") == true then
					return true
				end
				task.wait(0.04)
			end
		end
	end
	-- 2) VirtualInputManager tap/hold (Android-friendly fallback). HoldDuration=0
	-- prompts are TAP prompts: a quick press+release registers, a long hold can miss.
	local holdDur = tonumber(pr.HoldDuration) or 0
	if type(VirtualInputManager) ~= "nil" then
		local okVim = pcall(function()
			VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.E, false, game)
			task.wait(math.max(holdDur, 0.08))
			VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.E, false, game)
		end)
		if okVim then
			for _ = 1, 8 do
				if LocalPlayer:GetAttribute("Mining") == true then
					return true
				end
				task.wait(0.04)
			end
		end
	end
	-- 3) Native prompt hold/tap (works everywhere, just needs the character in range).
	local okHold = pcall(function()
		pr:InputHoldBegin()
		task.wait(holdDur + 0.05)
		pr:InputHoldEnd()
	end)
	if okHold then
		for _ = 1, 6 do
			if LocalPlayer:GetAttribute("Mining") == true then
				return true
			end
			task.wait(0.04)
		end
	end
	-- 4) Last resort on Android: swing the pickaxe tool (triggers the game's mine swing).
	if pickTool and pickTool.Parent then
		pcall(function()
			pickTool:Activate()
		end)
	end
	return LocalPlayer:GetAttribute("Mining") == true
end

local function ensureDismounted()
	if LocalPlayer:GetAttribute("Mounted") == true and RM.Mount and RM.Mount:IsA("RemoteEvent") then
		local now = os.clock()
		if (now - lastDismountAt) >= 0.4 then
			lastDismountAt = now
			pcall(RM.Mount.FireServer, RM.Mount, "Dismount")
		end
	end
end

local function ensureCombatReady(needUnsheath: boolean?)
	ensureDismounted()
	if needUnsheath and LocalPlayer:GetAttribute("Sheathed") == true and RM.SheathToggle and RM.SheathToggle:IsA("RemoteEvent") then
		local now = os.clock()
		if (now - lastUnsheathAt) >= 0.4 then
			lastUnsheathAt = now
			pcall(RM.SheathToggle.FireServer, RM.SheathToggle, false)
		end
	end
end

local function getWeaponTool(character: Model): Tool?
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") then
			local toolType = child:GetAttribute("ToolType")
			if toolType and toolType ~= "Pickaxe" and GameConfig.Tools[toolType] then
				return child
			end
		end
	end
	return nil
end

local function findBackpackWeapon(): Tool?
	local bp = LocalPlayer:FindFirstChildOfClass("Backpack")
	if not bp then
		return nil
	end
	for _, child in ipairs(bp:GetChildren()) do
		if child:IsA("Tool") then
			local toolType = child:GetAttribute("ToolType")
			if toolType and toolType ~= "Pickaxe" and GameConfig.Tools[toolType] then
				return child
			end
		end
	end
	return nil
end

local function ensureWeapon(character: Model, humanoid: Humanoid): Tool?
	ensureDismounted()
	local equipped = getWeaponTool(character)
	if equipped then
		return equipped
	end
	local bpTool = findBackpackWeapon()
	if bpTool then
		pcall(function() humanoid:EquipTool(bpTool) end)
		for _ = 1, 6 do
			if bpTool.Parent == character then
				break
			end
			task.wait(0.04)
		end
		if bpTool.Parent ~= character then
			pcall(function() bpTool:Activate() end)
			for _ = 1, 6 do
				if bpTool.Parent == character or not autoFarm or unloaded then
					break
				end
				task.wait(0.04)
			end
		end
		if bpTool.Parent ~= character then
			pcall(function() bpTool.Parent = character end)
		end
		return bpTool.Parent == character and bpTool or nil
	end
	-- Never keep a Pickaxe equipped during Auto Farm
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") and child:GetAttribute("ToolType") == "Pickaxe" then
			humanoid:UnequipTools()
			break
		end
	end
	return nil
end

local function getPickaxeTool(character: Model): Tool?
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") and child:GetAttribute("ToolType") == "Pickaxe" then
			return child
		end
	end
	return nil
end

local function findBackpackPickaxe(): Tool?
	local bp = LocalPlayer:FindFirstChildOfClass("Backpack")
	if not bp then
		return nil
	end
	local bestTool: Tool? = nil
	local bestPower = -1
	for _, child in ipairs(bp:GetChildren()) do
		if child:IsA("Tool") and child:GetAttribute("ToolType") == "Pickaxe" then
			local pw = tonumber(child:GetAttribute("MinePower")) or 1
			if pw > bestPower then
				bestPower = pw
				bestTool = child
			end
		end
	end
	return bestTool
end

local lastPickaxeEquipAt = 0

local function ensurePickaxe(character: Model, humanoid: Humanoid): Tool?
	ensureDismounted()
	local equipped = getPickaxeTool(character)
	if equipped then
		return equipped
	end
	-- Throttle re-equip attempts: calling EquipTool/Activate every tick flickers
	-- sword<->pickaxe on Android where equips settle slowly.
	if os.clock() - lastPickaxeEquipAt < 1.2 then
		return nil
	end
	lastPickaxeEquipAt = os.clock()
	local bpTool = findBackpackPickaxe()
	if bpTool then
		-- Android executors sometimes block Humanoid:EquipTool; try it, then the tool itself.
		pcall(function() humanoid:EquipTool(bpTool) end)
		for _ = 1, 6 do
			if bpTool.Parent == character then
				break
			end
			task.wait(0.04)
		end
		if bpTool.Parent ~= character then
			pcall(function() bpTool:Activate() end)
			for _ = 1, 6 do
				if bpTool.Parent == character or not autoMine or unloaded then
					break
				end
				task.wait(0.04)
			end
		end
		if bpTool.Parent ~= character then
			-- Last resort: equip by reparenting check (some executors allow direct parent set).
			pcall(function() bpTool.Parent = character end)
		end
		return bpTool.Parent == character and bpTool or nil
	end
	return nil
end

local function getPickaxePower(character: Model): number
	return getPickaxePowerNow(character)
end

local function ensureSprint()
	if autoSprint and RM.SetRun and RM.SetRun:IsA("RemoteEvent") and LocalPlayer:GetAttribute("Running") ~= true then
		RM.SetRun:FireServer(true)
	end
end

local function hasClearSight(origin: Vector3, dest: Vector3): boolean
	local ignore = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character then
			table.insert(ignore, p.Character)
		end
	end
	local mf = getMonstersFolder()
	if mf then
		table.insert(ignore, mf)
	end
	raycastParams.FilterDescendantsInstances = ignore

	for _, offsetY in ipairs({ -0.5, 1.5 }) do
		local startPos = origin + Vector3.new(0, offsetY, 0)
		local endPos = dest + Vector3.new(0, offsetY, 0)
		local result = workspace:Raycast(startPos, endPos - startPos, raycastParams)
		if result then
			local inst = result.Instance
			if not (inst:IsA("BasePart") and (not inst.CanCollide or inst.Transparency > 0.7)) then
				return false
			end
		end
	end
	return true
end

local function safeSetCFrame(hrp: BasePart, cf: CFrame)
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.AssemblyAngularVelocity = Vector3.zero
	hrp.CFrame = cf
end

local function groundSnapY(x: number, refY: number, z: number): number
	local ignore = {}
	for _, p in ipairs(Players:GetPlayers()) do
		if p.Character then
			table.insert(ignore, p.Character)
		end
	end
	local mf = getMonstersFolder()
	if mf then
		table.insert(ignore, mf)
	end
	raycastParams.FilterDescendantsInstances = ignore

	local res = workspace:Raycast(Vector3.new(x, refY + 14, z), Vector3.new(0, -45, 0), raycastParams)
	if res then
		return res.Position.Y + 3.0
	end
	return refY
end

local function resolvePathStepTarget(hum: Humanoid, myHrp: BasePart, dest: Vector3, state, forceDirect: boolean?): Vector3
	local flatDist = Vector2.new(dest.X - myHrp.Position.X, dest.Z - myHrp.Position.Z).Magnitude
	local heightDiff = math.abs(dest.Y - myHrp.Position.Y)

	if (forceDirect and flatDist <= 14) or (flatDist <= 35 and heightDiff < 6 and hasClearSight(myHrp.Position, dest)) then
		state.waypoints = nil
		return dest
	end

	local now = os.clock()
	local needRepath = state.waypoints == nil
		or state.wpIndex > #state.waypoints
		or (now - state.lastPathAt >= 1.2 and state.lastGoalPos ~= nil and (dest - state.lastGoalPos).Magnitude > 10)

	if needRepath then
		state.lastPathAt = now
		state.lastGoalPos = dest
		local path = PathfindingService:CreatePath({
			AgentRadius = 2,
			AgentHeight = 5,
			AgentCanJump = true,
			WaypointSpacing = 8,
		})
		local ok = pcall(path.ComputeAsync, path, myHrp.Position, dest)
		if ok and path.Status == Enum.PathStatus.Success then
			state.waypoints = path:GetWaypoints()
			state.wpIndex = 2
		else
			state.waypoints = nil
		end
	end

	if state.waypoints then
		while state.waypoints[state.wpIndex] do
			local wp = state.waypoints[state.wpIndex]
			local wpFlat = Vector2.new(wp.Position.X - myHrp.Position.X, wp.Position.Z - myHrp.Position.Z).Magnitude
			if (wpFlat < 4.5 and math.abs(wp.Position.Y - myHrp.Position.Y) < 4) or wpFlat < 2 then
				-- second case: XZ reached but elevation differs (slope/bridge waypoint) - advance instead of spinning there forever
				state.wpIndex += 1
			else
				break
			end
		end

		local wp = state.waypoints[state.wpIndex]
		if wp then
			if wp.Action == Enum.PathWaypointAction.Jump and MOVE_MODES[autoMine and mineMoveModeIndex or farmMoveModeIndex] == "Walk" then
				hum.Jump = true
			end
			return wp.Position
		end
	end

	return dest
end

local function moveToTarget(hum: Humanoid, myHrp: BasePart, dest: Vector3, state, forceDirect: boolean?): number
	local mode = MOVE_MODES[autoMine and mineMoveModeIndex or farmMoveModeIndex]
	-- Unseat guard: Tweening onto a seat/portal structure can leave the Humanoid
	-- Seated (or PlatformStand), which pins movement forever. Force stand + hop.
	local hs = hum:GetState()
	if hs == Enum.HumanoidStateType.Seated or hs == Enum.HumanoidStateType.PlatformStanding then
		hum.Sit = false
		pcall(function()
			hum:ChangeState(Enum.HumanoidStateType.GettingUp)
		end)
		hum.Jump = true
		state.waypoints = nil
		state.lastPathAt = 0
	end
	-- Right after a portal teleport, skip the cached path entirely (stale Town
	-- waypoints pin Walk-mode characters in place on Android). Direct MoveTo
	-- for ~2.5s, then normal pathing resumes.
	local stepDest: Vector3
	if state.freshMoveUntil and os.clock() < state.freshMoveUntil then
		stepDest = dest
	else
		stepDest = resolvePathStepTarget(hum, myHrp, dest, state, forceDirect)
	end

	-- Progress / stuck detection for ALL modes (Tween/Teleport previously retried a blocked step forever, e.g. into a pole/slope).
	local now = os.clock()
	if not state.progressGoalPos or (dest - state.progressGoalPos).Magnitude > 10 then
		state.progressGoalPos = dest
		state.progressPos = myHrp.Position
		state.progressAt = now
	end
	local destFlatDist = Vector2.new(dest.X - myHrp.Position.X, dest.Z - myHrp.Position.Z).Magnitude
	if not state.progressPos or (myHrp.Position - state.progressPos).Magnitude > 2.5 then
		state.progressPos = myHrp.Position
		state.progressAt = now
	elseif destFlatDist > 3 and now - (state.progressAt or now) > 1.6 and not (state.recoveryUntil and now < state.recoveryUntil) then
		state.recoveryUntil = now + 1.0
		state.recoveryAnchor = myHrp.Position
		state.recoverySide = (state.recoverySide == 1) and -1 or 1
		state.waypoints = nil
		state.lastPathAt = 0
		-- Keep progressPos/progressAt anchored: resetting them here starved the watchdog.
		if mode == "Walk" then
			hum.Jump = true
		else
			hum.Sit = false
			hum.Jump = true
		end
	end
	-- While recovering, steer sideways around the blocking spot (alternating sides) instead of into it.
	-- Verify the sidestep point is actually reachable (ground exists below it);
	-- if not, flip sides instead of CFrame-setting into a wall/tree forever.
	if state.recoveryUntil and now < state.recoveryUntil and state.recoveryAnchor then
		local toDest = Vector3.new(dest.X - state.recoveryAnchor.X, 0, dest.Z - state.recoveryAnchor.Z)
		local dir = toDest.Magnitude > 0.1 and toDest.Unit or Vector3.new(0, 0, 1)
		local side = state.recoverySide or 1
		local recXZ = state.recoveryAnchor + Vector3.new(-dir.Z, 0, dir.X) * (side * 8) + dir * 2
		local recY = groundSnapY(recXZ.X, state.recoveryAnchor.Y, recXZ.Z)
		if math.abs(recY - state.recoveryAnchor.Y) > 8 or not hasClearSight(state.recoveryAnchor, Vector3.new(recXZ.X, recY, recXZ.Z)) then
			side = -side
			state.recoverySide = side
			recXZ = state.recoveryAnchor + Vector3.new(-dir.Z, 0, dir.X) * (side * 8) + dir * 2
			recY = groundSnapY(recXZ.X, state.recoveryAnchor.Y, recXZ.Z)
		end
		stepDest = Vector3.new(recXZ.X, recY + 3.5, recXZ.Z)
	end

	-- Hard watchdog (all modes): if we still haven't moved after recovery cycles,
	-- drop everything stale and jump straight at the real destination.
	-- NOTE: do not reset progressAt here — that masked the timeout and looped forever.
	if destFlatDist > 6 and state.progressAt and now - state.progressAt > 4.5 then
		state.waypoints = nil
		state.lastPathAt = 0
		state.freshMoveUntil = now + 2.0
		state.recoveryUntil = nil
		stepDest = dest
		hum.Sit = false
		hum.Jump = true
	end

	if mode == "Walk" then
		ensureSprint()
		local now = os.clock()
		if not state.stuckOrigin or (myHrp.Position - state.stuckOrigin).Magnitude > 2 then
			state.stuckOrigin = myHrp.Position
			state.stuckSince = now
		elseif (now - state.stuckSince) > 2.5 then
			hum.Jump = true
			state.waypoints = nil
			state.lastPathAt = 0
			state.stuckSince = now
		end
		hum:MoveTo(stepDest)
		return 0.12
	end

	hum:MoveTo(myHrp.Position)

	local flatDelta = Vector3.new(stepDest.X - myHrp.Position.X, 0, stepDest.Z - myHrp.Position.Z)
	local flatDist = flatDelta.Magnitude
	if flatDist <= 1.2 then
		return 0.06
	end

	-- Tween: smooth per-frame interpolation toward the step destination.
	-- Speed is adjustable per feature (Farm/Mine boxes) and eased (ramp up/down)
	-- so velocity never spikes instantly — sudden high speed is what trips the
	-- Security Check. Hard cap = TWEEN_MAX_SPEED.
	local dt = 1 / 60
	local targetSpeed = clampTweenSpeed(autoMine and mineTweenSpeed or farmTweenSpeed)
	if targetSpeed > TWEEN_WARN_SPEED - 5 then
		-- Anti-detect silent guard: keep effective travel under the speed band
		-- that is known to trip the Security Check, regardless of UI setting.
		targetSpeed = TWEEN_WARN_SPEED - 5
	end
	if Timers.humanizeEnabled then
		-- Smooth speed wobble + occasional micro-pause (bounded, never stalls travel).
		local seed = state.humanSeed
		if not seed then
			seed = math.random()
			state.humanSeed = seed
		end
		local t = os.clock()
		local wobble = 0.93 + 0.07 * math.sin(t * (1.3 + seed * 1.7) + seed * 6.283)
		if t < (state.humanPauseUntil or 0) then
			wobble *= 0.55
		elseif math.random() < dt * 0.12 then
			state.humanPauseUntil = t + 0.12 + math.random() * 0.22
		end
		targetSpeed = clampTweenSpeed(targetSpeed * wobble)
	end
	local curSpeed = state.tweenSpeed or targetSpeed
	if curSpeed < targetSpeed then
		curSpeed = math.min(targetSpeed, curSpeed + 240 * dt)
	else
		-- Decelerate quickly near the target / on direction change.
		curSpeed = math.max(targetSpeed, curSpeed - 600 * dt)
	end
	curSpeed = math.clamp(curSpeed, TWEEN_MIN_SPEED, TWEEN_MAX_SPEED)
	state.tweenSpeed = curSpeed
	-- Always advance by the full per-frame step until truly arrived (<=1.2 handled
	-- above). The old stopDist crawl made arrivals look like freezes.
	local step = math.min(flatDist, curSpeed * dt)
	local nextXZ = myHrp.Position + flatDelta.Unit * step
	-- Ease Y toward the snapped ground (lerp) instead of snapping: smooth slopes.
	local snapY = groundSnapY(nextXZ.X, math.max(myHrp.Position.Y, stepDest.Y), nextXZ.Z)
	local nextY = myHrp.Position.Y + (snapY - myHrp.Position.Y) * math.clamp(step / 4, 0.25, 1)
	local nextPos = Vector3.new(nextXZ.X, nextY, nextXZ.Z)

	local lookTarget = Vector3.new(stepDest.X, nextY, stepDest.Z)
	local cf
	if (lookTarget - nextPos).Magnitude > 0.05 then
		cf = CFrame.lookAt(nextPos, lookTarget)
	else
		cf = CFrame.new(nextPos) * myHrp.CFrame.Rotation
	end

	safeSetCFrame(myHrp, cf)
	return dt
end

-- Inventory & Potion helpers (event-driven, zero loops)
local function refreshInventory()
	if not (RM.GetInventory and RM.GetInventory:IsA("RemoteFunction")) then
		return
	end
	task.spawn(function()
		local ok, res = pcall(RM.GetInventory.InvokeServer, RM.GetInventory)
		if ok and not unloaded and type(res) == "table" and type(res.Items) == "table" then
			inventoryItems = res.Items
		end
	end)
end

local function scheduleInventoryRefresh()
	if invRefreshPending or unloaded then
		return
	end
	invRefreshPending = true
	task.delay(0.3, function()
		invRefreshPending = false
		if not unloaded then
			refreshInventory()
		end
	end)
end

-- Titles: owned list + best bonus come from GetAchievements() rows;
-- equipping is AchvAction:InvokeServer("Equip", rowId). Verified live.

local function scoreTitleBonus(bonusText: string?): number
	if type(bonusText) ~= "string" then
		return 0
	end
	local score = 0
	-- "+1 All Stats" counts as 6 stats (STR/AGI/VIT/INT/DEX/LUK).
	for n in string.gmatch(bonusText, "%+(%d+)%s*All%s*Stats") do
		score += (tonumber(n) or 0) * 6
	end
	for n in string.gmatch(bonusText, "%+(%d+)") do
		-- numbers already weighted above would double-count; only add when no All Stats present
		if not string.find(bonusText, "All%s*Stats") then
			score += tonumber(n) or 0
		end
	end
	return score
end

local function fetchBestOwnedTitleRow(): (string?, string?)
	if not (RM.GetAchievements and RM.GetAchievements:IsA("RemoteFunction")) then
		return nil, nil
	end
	local ok, res = pcall(function()
		return RM.GetAchievements:InvokeServer()
	end)
	if not (ok and type(res) == "table" and type(res.rows) == "table") then
		return nil, nil
	end
	local bestId: string? = nil
	local bestTitle: string? = nil
	local bestScore = -1
	local bestTier = -1
	for _, row in ipairs(res.rows) do
		if type(row) == "table" and row.owned == true and type(row.id) == "string" then
			local score = scoreTitleBonus(row.bonus)
			local tier = tonumber(row.tier) or 0
			if score > bestScore or (score == bestScore and tier > bestTier) then
				bestScore = score
				bestTier = tier
				bestId = row.id
				bestTitle = type(row.title) == "string" and row.title or nil
			end
		end
	end
	return bestId, bestTitle
end

local function doEquipBestTitle()
	if unloaded or not (RM.AchvAction and RM.AchvAction:IsA("RemoteFunction")) then
		return
	end
	local bestId, bestTitle = fetchBestOwnedTitleRow()
	if not bestId then
		return
	end
	local curTitle = LocalPlayer:GetAttribute("Title")
	if curTitle == bestTitle or curTitle == bestId then
		return
	end
	pcall(function()
		return RM.AchvAction:InvokeServer("Equip", bestId)
	end)
	-- Also show it on the nameplate when the game tracks a display title separately.
	task.wait(0.3)
	local disp = LocalPlayer:GetAttribute("ShownTitle") or LocalPlayer:GetAttribute("DisplayTitle")
	if disp == nil then
		pcall(function()
			return RM.AchvAction:InvokeServer("Show", bestId)
		end)
	end
end

local function scheduleEquipBestTitle()
	if not autoEquipBestTitle or unloaded or Timers.equipTitlePending then
		return
	end
	local elapsed = os.clock() - Timers.lastEquipTitleAt
	if elapsed >= 0.8 then
		Timers.lastEquipTitleAt = os.clock()
		task.spawn(doEquipBestTitle)
		return
	end
	Timers.equipTitlePending = true
	task.delay(0.8 - elapsed, function()
		Timers.equipTitlePending = false
		if autoEquipBestTitle and not unloaded then
			Timers.lastEquipTitleAt = os.clock()
			task.spawn(doEquipBestTitle)
		end
	end)
end

-- Auto Craft Best: crafts the best affordable recipe per selected category.
-- Verified game data: GameConfig.Crafting.Recipes { Id, Level?, Coins(runes), Materials={{Item,Amount}} },
-- invoke Craft:InvokeServer(recipeId). StationRange is enforced server-side.

local CraftSys: any = {}
function CraftSys.getRecipeCategory(recipe: any): string?
	if type(recipe) ~= "table" or type(recipe.Id) ~= "string" then
		return nil
	end
	local def = ItemDefs.Items and ItemDefs.Items[recipe.Id]
	local resultId = (def and recipe.Result) or recipe.Id
	local rdef = ItemDefs.Items and ItemDefs.Items[resultId]
	local toolType = (rdef and rdef.toolType) or (def and def.toolType)
	if toolType == "Pickaxe" then
		return "Pickaxe"
	end
	if toolType == "Sword" then
		return "Sword"
	end
	local id = string.lower(recipe.Id)
	if string.find(id, "pickaxe") then
		return "Pickaxe"
	end
	if string.find(id, "sword") or string.find(id, "blade") or string.find(id, "runeblade") then
		return "Sword"
	end
	return toolType or nil
end

function CraftSys.getRecipeScore(recipe: any): number
	local def = ItemDefs.Items and recipe.Result and ItemDefs.Items[recipe.Result]
	if type(def) ~= "table" then
		def = ItemDefs.Items and ItemDefs.Items[recipe.Id]
	end
	if type(def) ~= "table" then
		return 0
	end
	local tier = tonumber(def.tier) or 0
	local level = tonumber(recipe.Level) or tonumber(def.level) or 0
	local dmg = 0
	if type(def.rollStats) == "table" and type(def.rollStats.Damage) == "table" then
		dmg = tonumber(def.rollStats.Damage[2]) or tonumber(def.rollStats.Damage[1]) or 0
	end
	if type(def.stats) == "table" then
		dmg = math.max(dmg, tonumber(def.stats.Damage) or 0, tonumber(def.stats.MinePower) or 0)
	end
	local mine = tonumber(def.stats and def.stats.MinePower) or 0
	return tier * 100000 + level * 1000 + dmg * 10 + mine
end

function CraftSys.canAffordRecipe(recipe: any): boolean
	if type(recipe) ~= "table" then
		return false
	end
	local myLevel = tonumber(LocalPlayer:GetAttribute("Level")) or 1
	if tonumber(recipe.Level) and myLevel < recipe.Level then
		return false
	end
	local coins = tonumber(LocalPlayer:GetAttribute("Coins")) or 0
	if coins < (tonumber(recipe.Coins) or 0) then
		return false
	end
	if type(recipe.Materials) == "table" then
		for _, m in ipairs(recipe.Materials) do
			if type(m) == "table" and type(m.Item) == "string" then
				if (inventoryItems[m.Item] or 0) < (tonumber(m.Amount) or 0) then
					return false
				end
			end
		end
	end
	return true
end

function CraftSys.doCraftBest()
	if unloaded or not (RM.Craft and RM.Craft:IsA("RemoteFunction")) then
		return
	end
	local recipes = GameConfig.Crafting and GameConfig.Crafting.Recipes
	if type(recipes) ~= "table" then
		return
	end
	local hasFilter = next(selectedCraftCats) ~= nil
	local best: any = nil
	local bestScore = -1
	for _, recipe in ipairs(recipes) do
		if type(recipe) == "table" and type(recipe.Id) == "string" then
			local cat = CraftSys.getRecipeCategory(recipe)
			if cat and (not hasFilter or selectedCraftCats[cat]) and CraftSys.canAffordRecipe(recipe) then
				local score = CraftSys.getRecipeScore(recipe)
				if score > bestScore then
					bestScore = score
					best = recipe
				end
			end
		end
	end
	if not best then
		return
	end
	local ok, res = pcall(function()
		return RM.Craft:InvokeServer(best.Id)
	end)
	if ok and type(res) == "table" and res.ok then
		scheduleInventoryRefresh()
	end
end

function CraftSys.schedule()
	if not autoCraftBest or unloaded or Timers.craftPending then
		return
	end
	local elapsed = os.clock() - Timers.lastCraftAt
	if elapsed >= 1.5 then
		Timers.lastCraftAt = os.clock()
		task.spawn(CraftSys.doCraftBest)
		return
	end
	Timers.craftPending = true
	task.delay(1.5 - elapsed, function()
		Timers.craftPending = false
		if autoCraftBest and not unloaded then
			Timers.lastCraftAt = os.clock()
			task.spawn(CraftSys.doCraftBest)
		end
	end)
end

local function scheduleEquipBestGear()
	if not autoEquipBestGear or unloaded or Timers.equipBestPending or not (RM.EquipBest and RM.EquipBest:IsA("RemoteFunction")) then
		return
	end
	local elapsed = os.clock() - Timers.lastEquipBestAt
	if elapsed >= 0.8 then
		Timers.lastEquipBestAt = os.clock()
		task.spawn(pcall, RM.EquipBest.InvokeServer, RM.EquipBest)
		return
	end
	Timers.equipBestPending = true
	task.delay(0.8 - elapsed, function()
		Timers.equipBestPending = false
		if autoEquipBestGear and not unloaded then
			Timers.lastEquipBestAt = os.clock()
			task.spawn(pcall, RM.EquipBest.InvokeServer, RM.EquipBest)
		end
	end)
end

local function tryClaimLoginGifts()
	if not autoClaimGifts or unloaded or claimGiftsPending or not (RM.LoginReward and RM.LoginReward:IsA("RemoteFunction")) then
		return
	end
	Timers.claimGiftsPending = true
	task.spawn(function()
		local ok, state = pcall(RM.LoginReward.InvokeServer, RM.LoginReward, "Get")
		if ok and type(state) == "table" and not unloaded and autoClaimGifts then
			local offset = LoginRewardDefs.LocalOffset()
			local function claimTab(tabKey: string)
				for attempt = 1, 3 do
					if unloaded or not autoClaimGifts then
						return
					end
					task.wait(1.15)
					local cOk, res = pcall(RM.LoginReward.InvokeServer, RM.LoginReward, "Claim", tabKey, offset)
					if cOk and type(res) == "table" then
						if res.ok then
							break
						end
						if res.msg ~= "One moment..." then
							break
						end
					end
				end
			end

			if state.newcomer and state.newcomer.canClaim then
				claimTab("Newcomer")
			end
			if state.monthly and state.monthly.canClaim then
				claimTab("Monthly")
			end

			local left = state.monthly and tonumber(state.monthly.left)
			if left and left > 0 and not Timers.nextGiftResetScheduled then
				Timers.nextGiftResetScheduled = true
				task.delay(left + 2, function()
					Timers.nextGiftResetScheduled = false
					tryClaimLoginGifts()
				end)
			end
		end
		Timers.claimGiftsPending = false
	end)
end

local function pickBestPotion(list, missingAmount: number): string?
	local fallback: string? = nil
	for _, pot in ipairs(list) do
		if (inventoryItems[pot.Id] or 0) > 0 then
			fallback = pot.Id
			if pot.Heal >= missingAmount then
				return pot.Id
			end
		end
	end
	return fallback
end

local checkHpPotion: () -> ()
local checkSpPotion: () -> ()

local function usePotion(potionId: string, isHp: boolean): boolean
	if not (RM.UseItem and RM.UseItem:IsA("RemoteEvent")) then
		return false
	end
	if (inventoryItems[potionId] or 0) <= 0 then
		return false
	end

	local now = os.clock()
	RM.UseItem:FireServer(potionId)
	inventoryItems[potionId] = math.max(0, (inventoryItems[potionId] or 1) - 1)

	local globalCd = (GameConfig.Consumables and tonumber(GameConfig.Consumables.Cooldown)) or 1
	local humanExtra = Timers.humanizeEnabled and (0.04 + math.random() * 0.16) or 0
	nextItemAt = now + globalCd + 0.1 + humanExtra

	if isHp then
		local hpCds = GameConfig.Consumables and GameConfig.Consumables.HpPotionCd
		local potCd = (hpCds and tonumber(hpCds[potionId])) or 1
		nextHpPotAt = now + math.max(1, potCd) + 0.15 + humanExtra
	end
	return true
end

checkHpPotion = function()
	if not autoHpPot or unloaded then
		return
	end
	local char = LocalPlayer.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not (hum and hum.Health > 0 and hum.MaxHealth > 0) then
		return
	end
	if (hum.Health / hum.MaxHealth) * 100 > hpThresholdPct then
		return
	end
	local now = os.clock()
	local readyAt = math.max(nextItemAt, nextHpPotAt)
	if now < readyAt then
		if not hpRetryScheduled then
			hpRetryScheduled = true
			task.delay((readyAt - now) + 0.05, function()
				hpRetryScheduled = false
				checkHpPotion()
			end)
		end
		return
	end
	local potId = pickBestPotion(hpPotions, hum.MaxHealth - hum.Health)
	if potId and usePotion(potId, true) then
		local retryDelay = math.max(nextItemAt, nextHpPotAt) - os.clock() + 0.05
		if not hpRetryScheduled and retryDelay > 0 then
			hpRetryScheduled = true
			task.delay(retryDelay, function()
				hpRetryScheduled = false
				checkHpPotion()
			end)
		end
	end
end

checkSpPotion = function()
	if not autoSpPot or unloaded then
		return
	end
	local char = LocalPlayer.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not (hum and hum.Health > 0) then
		return
	end
	local maxSP = tonumber(LocalPlayer:GetAttribute("MaxSP")) or 0
	local curSP = tonumber(LocalPlayer:GetAttribute("SP")) or 0
	if maxSP <= 0 or (curSP / maxSP) * 100 > spThresholdPct then
		return
	end
	local now = os.clock()
	if now < nextItemAt then
		if not spRetryScheduled then
			spRetryScheduled = true
			task.delay((nextItemAt - now) + 0.05, function()
				spRetryScheduled = false
				checkSpPotion()
			end)
		end
		return
	end
	local potId = pickBestPotion(spPotions, maxSP - curSP)
	if potId and usePotion(potId, false) then
		local retryDelay = nextItemAt - os.clock() + 0.05
		if not spRetryScheduled and retryDelay > 0 then
			spRetryScheduled = true
			task.delay(retryDelay, function()
				spRetryScheduled = false
				checkSpPotion()
			end)
		end
	end
end

local function bindMyCharacter(char: Model?)
	if myHpConn then
		myHpConn:Disconnect()
		myHpConn = nil
	end
	if myToolConn then
		myToolConn:Disconnect()
		myToolConn = nil
	end
	if not char then
		return
	end
	local hum = char:FindFirstChildOfClass("Humanoid") or char:WaitForChild("Humanoid", 5) :: Humanoid?
	if hum and hum:IsA("Humanoid") then
		Timers.wasAlive = hum.Health > 0
		myHpConn = hum.HealthChanged:Connect(function(hp)
			if Timers.wasAlive and hp <= 0 then
				Timers.deathCount += 1
				Timers.wasAlive = false
				if autoFarm or autoMine then
					setActionStatus("Current Action: Defeated - respawning...")
				end
			elseif hp > 0 then
				Timers.wasAlive = true
			end
			checkHpPotion()
			updateStatsUI()
		end)
		checkHpPotion()
		local toolFixPending = false
		myToolConn = char.ChildAdded:Connect(function(child)
			if unloaded or toolFixPending or not child:IsA("Tool") then
				return
			end
			local tt = child:GetAttribute("ToolType")
			if (autoMine and tt ~= "Pickaxe") or (autoFarm and tt == "Pickaxe") then
				toolFixPending = true
				task.delay(0.06, function()
					toolFixPending = false
					if unloaded or not char.Parent or hum.Health <= 0 then
						return
					end
					if autoMine then
						ensurePickaxe(char, hum)
					elseif autoFarm then
						ensureWeapon(char, hum)
					end
				end)
			end
		end)
	end
end

-- Auto Respawn & Auto Skills
local function tryRespawnToTown()
	if not autoRespawnTown or unloaded or not (autoFarm or autoMine) then
		return
	end
	local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
	local dg = pg and pg:FindFirstChild("DefeatGui")
	local dp = dg and dg:FindFirstChild("DefeatPanel")
	if not (dp and dp:IsA("GuiObject") and dp.Visible) then
		return
	end
	local now = os.clock()
	if (now - lastDefeatAt) < 1.5 then
		return
	end
	lastDefeatAt = now
	if RM.DefeatChoice and RM.DefeatChoice:IsA("RemoteEvent") then
		RM.DefeatChoice:FireServer("Town")
	end
end

local function rebuildSkillLevels()
	table.clear(skillLevels)
	local raw = LocalPlayer:GetAttribute("SkillLevels")
	if type(raw) ~= "string" or raw == "" then
		return
	end
	local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
	if ok and type(decoded) == "table" then
		for id, level in pairs(decoded) do
			local lv = tonumber(level)
			if type(id) == "string" and lv and lv >= 1 then
				skillLevels[id] = lv
			end
		end
	end
end

local function getSkillDef(skillId: string?): {}
	if type(skillId) ~= "string" or skillId == "" then
		return nil
	end
	-- Native SkillController uses level-scaled SkillAt(id, level); fall back to raw Skills table.
	if type(ClassDefs.SkillAt) == "function" then
		local level = skillLevels[skillId]
		if level and level >= 1 then
			local ok, def = pcall(ClassDefs.SkillAt, skillId, level)
			if ok and type(def) == "table" then
				return def
			end
		end
	end
	local skillsTbl = ClassDefs.Skills
	if type(skillsTbl) == "table" then
		local def = skillsTbl[skillId]
		if type(def) == "table" then
			return def
		end
	end
	return nil
end

local function rebuildSkillBar()
	table.clear(skillBarMap)
	local attrName = (LocalPlayer:GetAttribute("SkillPreset") == 2) and "SkillBar2" or "SkillBar"
	local raw = LocalPlayer:GetAttribute(attrName)
	if type(raw) ~= "string" or raw == "" then
		return
	end
	local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
	if ok and type(decoded) == "table" then
		for idx, k in ipairs(SKILL_KEYS) do
			local val = decoded[k] or decoded[tostring(idx)] or decoded[idx]
			if type(val) == "string" and val ~= "" then
				skillBarMap[k] = val
			end
		end
	end
end

local function tryCastAutoSkills(hum: Humanoid, myPos: Vector3, target: Model?, targetPos: Vector3?, edgeDist: number?)
	if securityCheckActive or not autoSkills or skillCasting or unloaded or not (RM.UseSkill and RM.UseSkill:IsA("RemoteFunction")) then
		return
	end
	ensureCombatReady(true)
	if LocalPlayer:GetAttribute("Mounted") or LocalPlayer:GetAttribute("Sheathed") then
		return
	end
	local now = os.clock()
	if (now - lastSkillAttemptAt) < Timers.humanWait(0.25, 0.4) then
		return
	end
	if (tonumber(LocalPlayer:GetAttribute("SkillBusyUntil")) or 0) > workspace:GetServerTimeNow() then
		return
	end

	local curSP = tonumber(LocalPlayer:GetAttribute("SP")) or 0

	for _, key in ipairs(SKILL_KEYS) do
		local skillId = skillBarMap[key]
		local def = getSkillDef(skillId)
		if not def or def.Utility == "Stall" then
			continue
		end

		local readyAt = skillCooldowns[skillId] or 0
		local retryAt = skillRetryAt[skillId] or 0
		if now < readyAt or now < retryAt or curSP < (tonumber(def.SP) or 0) then
			continue
		end

		local isHeal = def.Ally == "heal"
			or def.PartyHeal == true
			or string.find(string.lower(skillId), "aid") ~= nil
			or string.find(string.lower(skillId), "heal") ~= nil
			or string.find(string.lower(skillId), "mend") ~= nil

		if isHeal then
			if hum.MaxHealth <= 0 or (hum.Health / hum.MaxHealth) > 0.92 then
				continue
			end
		else
			if not (target and targetPos and edgeDist) then
				continue
			end
			local maxRange = tonumber(def.Range or def.LockRange) or 14
			if edgeDist > (maxRange + 2) then
				continue
			end
		end

		local castPos = isHeal and myPos or targetPos
		lastSkillAttemptAt = now
		skillCasting = true
		task.spawn(function()
			if not isHeal and target then
				pcall(TargetLock.Face, target, 0.25)
			end
			local ok, res = pcall(RM.UseSkill.InvokeServer, RM.UseSkill, skillId, castPos, false, nil)
			skillCasting = false
			if ok and type(res) == "table" then
				if res.ok then
					pcall(PlayerAnims.PlaySkill, skillId)
					local cd = tonumber(res.cd) or tonumber(def.Cooldown) or 4
					skillCooldowns[skillId] = os.clock() + cd
					skillRetryAt[skillId] = nil
				elseif res.cd then
					skillCooldowns[skillId] = os.clock() + tonumber(res.cd)
				else
					-- Server rejected the cast (e.g. skill not learned / invalid). Back off instead of
					-- spamming InvokeServer every loop tick like the old PowerStrike test did (635 calls).
					skillRetryAt[skillId] = os.clock() + 8
				end
			else
				skillRetryAt[skillId] = os.clock() + 8
			end
		end)
		return
	end
end

local function summarizeSelection(set: { [string]: boolean }, anyLabel: string): string
	local names = {}
	for k, v in pairs(set) do
		if v then
			table.insert(names, k)
		end
	end
	if #names == 0 then
		return anyLabel
	end
	table.sort(names)
	if #names <= 2 then
		return table.concat(names, ", ")
	end
	return string.format("%s +%d", names[1], #names - 1)
end

-- Target finders
local function findNearestTarget(myPos: Vector3, desiredZone: string?): Model?
	local mf = getMonstersFolder()
	if not mf then
		return nil
	end

	local hasFilter = next(selectedEnemies) ~= nil
	local bestModel: Model? = nil
	local bestDist = math.huge

	for _, m in ipairs(mf:GetChildren()) do
		if not isAliveMonster(m) then
			continue
		end

		local mName = getMonsterDisplayName(m)
		if hasFilter then
			if not selectedEnemies[mName] then
				continue
			end
		elseif mName == "Training Dummy" or m.Name == "TrainingDummy" then
			continue
		end

		if desiredZone and knownEnemyMap[mName] and knownEnemyMap[mName].WorldZone ~= desiredZone then
			continue
		end

		local hrp = m:FindFirstChild("HumanoidRootPart") :: BasePart
		local dist = (hrp.Position - myPos).Magnitude
		if dist < bestDist then
			bestDist = dist
			bestModel = m :: Model
		end
	end

	return bestModel
end

local function findNearestMonsterSpawnFallback(myPos: Vector3, desiredZone: string?, skipPos: Vector3?): (Vector3?, string?)
	local wi = nil
	if LootRequestsClient and type(LootRequestsClient.WorldIndex) == "function" then
		local ok, res = pcall(LootRequestsClient.WorldIndex)
		if ok and type(res) == "table" then
			wi = res
		end
	end
	if not wi then
		local rawWi = ReplicatedStorage:GetAttribute("WorldIndex")
		if type(rawWi) == "string" and rawWi ~= "" then
			local ok, decoded = pcall(HttpService.JSONDecode, HttpService, rawWi)
			if ok and type(decoded) == "table" then
				wi = decoded
			end
		end
	end
	if not (type(wi) == "table" and type(wi.mobs) == "table") then
		return nil, nil
	end

	local hasFilter = next(selectedEnemies) ~= nil
	local bestPos: Vector3? = nil
	local bestName: string? = nil
	local bestDist = math.huge
	local anyPos: Vector3? = nil
	local anyName: string? = nil
	local anyDist = math.huge
	local altPos: Vector3? = nil
	local altName: string? = nil
	local altDist = math.huge

	for _, entry in ipairs(wi.mobs) do
		if type(entry) ~= "table" or entry.k == "TrainingDummy" then
			continue
		end
		if desiredZone and entry.zone ~= desiredZone then
			continue
		end
		local cfg = GameConfig.Monsters and GameConfig.Monsters[entry.k]
		local dispName = tostring(entry.n or (cfg and cfg.DisplayName) or entry.k)
		if isBossKnownDead(dispName, desiredZone) then
			continue
		end

		local pos = Vector3.new(tonumber(entry.x) or 0, tonumber(entry.y) or myPos.Y, tonumber(entry.z) or 0)
		local dist = Vector2.new(pos.X - myPos.X, pos.Z - myPos.Z).Magnitude
		if hasFilter and not selectedEnemies[dispName] then
			-- Global fallback: remember the nearest spawn of any mob in this zone.
			if dist < anyDist then
				anyDist = dist
				anyPos = pos
				anyName = dispName
			end
			continue
		end
		if skipPos and Vector2.new(pos.X - skipPos.X, pos.Z - skipPos.Z).Magnitude < 32 then
			if dist < altDist then
				altDist = dist
				altPos = pos
				altName = dispName
			end
			continue
		end
		if dist < bestDist then
			bestDist = dist
			bestPos = pos
			bestName = dispName
		end
	end

	if bestPos then
		return bestPos, bestName
	end
	if anyPos then
		return anyPos, anyName
	end
	return altPos, altName
end

local function findNearestAvailableOre(myPos: Vector3, pickPower: number, desiredZone: string?, onlyOreType: string?): Model?
	local hasFilter = next(selectedOres) ~= nil
	local bestOre: Model? = nil
	local bestDist = math.huge

	for _, ore in ipairs(CollectionService:GetTagged("OreNode")) do
		if not (ore:IsA("Model") and ore.Parent) then
			continue
		end
		local ot = tostring(ore:GetAttribute("OreType") or "")
		if ot == "" then
			continue
		end
		if onlyOreType and ot ~= onlyOreType then
			continue
		end
		if hasFilter then
			if not selectedOres[ot] then
				continue
			end
		end
		-- Never target an ore the current pickaxe cannot break, even when the
		-- user selected it explicitly: the prompt rejects the swing anyway.
		local minPower = (GameConfig.Ores[ot] and tonumber(GameConfig.Ores[ot].MinPower)) or 1
		if pickPower < minPower then
			continue
		end

		local oreId = ore:GetAttribute("OreId")
		if desiredZone and oreId and oreNodeZoneById[oreId] and oreNodeZoneById[oreId] ~= desiredZone then
			continue
		end
		if not QuestGuide.OreAvailable(oreId) then
			continue
		end

		local prompt = ore:FindFirstChild("MinePrompt", true)
		if not (prompt and prompt:IsA("ProximityPrompt") and prompt.Enabled) then
			continue
		end

		local oreFolder = ore:FindFirstChild("Ore")
		local visible = oreFolder == nil
		if oreFolder then
			for _, part in ipairs(oreFolder:GetDescendants()) do
				if part:IsA("BasePart") and part.Transparency < 1 then
					visible = true
					break
				end
			end
		end
		if not visible then
			continue
		end

		local oPos = ore:GetPivot().Position
		local d = (oPos - myPos).Magnitude
		if d < 1500 and d < bestDist then
			bestDist = d
			bestOre = ore
		end
	end

	return bestOre
end

-- Travel fallback: distant ores have no MinePrompt and hidden Ore until you get
-- close, so findNearestAvailableOre returns nil and the miner would never move.
-- Walk/tween/TP toward the nearest selected-type node from OreNodes() instead.
local function findNearestOreSpotFallback(myPos: Vector3, desiredZone: string?, pickPower: number, onlyOreType: string?): (Vector3?, string?)
	local hasFilter = next(selectedOres) ~= nil
	local bestPos: Vector3? = nil
	local bestName: string? = nil
	local bestDist = math.huge
	local okNodes, nodes = pcall(function()
		return QuestGuide.OreNodes()
	end)
	if not (okNodes and type(nodes) == "table") then
		return nil, nil
	end
	for _, n in ipairs(nodes) do
		if type(n) == "table" and type(n.k) == "string" then
			if onlyOreType and n.k ~= onlyOreType then
				continue
			end
			if hasFilter and not selectedOres[n.k] then
				continue
			end
			if desiredZone and n.zone ~= desiredZone then
				continue
			end
			local minPower = (GameConfig.Ores[n.k] and tonumber(GameConfig.Ores[n.k].MinPower)) or 1
			if pickPower < minPower then
				continue
			end
			-- Skip nodes on respawn timer so the miner waits instead of walking
			-- to an empty rock.
			local okAvail, avail = pcall(QuestGuide.OreAvailable, n.i)
			if not okAvail or not avail then
				continue
			end
			local pos = Vector3.new(tonumber(n.x) or 0, tonumber(n.y) or myPos.Y, tonumber(n.z) or 0)
			local d = Vector2.new(pos.X - myPos.X, pos.Z - myPos.Z).Magnitude
			if d < bestDist then
				bestDist = d
				bestPos = pos
				bestName = n.k
			end
		end
	end
	return bestPos, bestName
end

-- Forward UI updaters & state togglers (UI table is declared above for early listeners)
local refreshButtons: () -> ()
local rebuildEnemyDropdown: () -> ()
local setAutoFarm: (boolean) -> ()
local setAutoMine: (boolean) -> ()
local applyAutoRunQueue: () -> ()

setActionStatus = function(text: string)
	Timers.actionStatus = text
	if UI.homeTargetStatus then
		UI.homeTargetStatus.Text = text
	end
end

local function bindTargetHp(target: Model?)
	if targetHpConn then
		targetHpConn:Disconnect()
		targetHpConn = nil
	end
	currentTarget = target

	if target then
		local hum = target:FindFirstChildOfClass("Humanoid")
		if hum then
			local counted = false
			targetHpConn = hum.HealthChanged:Connect(function(hp)
				if hp <= 0 and not counted and autoFarm and not unloaded then
					counted = true
					killCount += 1
					local tName = getMonsterDisplayName(target)
					enemyKillCount[tName] = (enemyKillCount[tName] or 0) + 1
					local info = knownEnemyMap[tName]
					if info and info.Boss then
						bossDeadUntil[tName] = os.clock() + (info.Respawn or 900)
					end
				end
				if updateStatsUI then
					updateStatsUI()
				end
			end)
		end
	end

	if updateStatsUI then
		updateStatsUI()
	end
end

-- Persistent enemy registry: strictly from Monster Index (never removes dead mobs or bosses!)
local monsterIndexLoaded = false

local function rebuildEnemyListFromMap()
	table.clear(enemyTypes)
	for _, entry in pairs(knownEnemyMap) do
		table.insert(enemyTypes, entry)
	end
	table.sort(enemyTypes, function(a, b)
		if a.Level == b.Level then
			return a.Name < b.Name
		end
		return a.Level < b.Level
	end)
	if rebuildEnemyDropdown then
		rebuildEnemyDropdown()
	end
end

local function seedKnownEnemies()
	if RM.GetMonsterIndex and RM.GetMonsterIndex:IsA("RemoteFunction") then
		local ok, res = pcall(RM.GetMonsterIndex.InvokeServer, RM.GetMonsterIndex)
		if ok and type(res) == "table" and type(res.towns) == "table" then
			table.clear(knownEnemyMap)
			for _, town in ipairs(res.towns) do
				for _, field in ipairs(town.fields or {}) do
					local wz = tostring(field.key or "Field")
					for _, m in ipairs(field.monsters or {}) do
						local name = tostring(m.name or m.key or "")
						if name ~= "" and name ~= "Training Dummy" then
							knownEnemyMap[name] = {
								Key = tostring(m.key or name),
								Name = name,
								Level = tonumber(m.level) or 1,
								Boss = m.boss == true,
								WorldZone = wz,
								Respawn = tonumber(m.respawn) or 900,
							}
						end
					end
				end
			end
			if next(knownEnemyMap) ~= nil then
				monsterIndexLoaded = true
				rebuildEnemyListFromMap()
				return
			end
		end
	end

	-- Fallback only if GetMonsterIndex is unavailable
	local mf = getMonstersFolder()
	if mf then
		for _, m in ipairs(mf:GetChildren()) do
			local name = getMonsterDisplayName(m)
			if name ~= "Training Dummy" and m.Name ~= "TrainingDummy" and not knownEnemyMap[name] then
				knownEnemyMap[name] = {
					Key = tostring(m:GetAttribute("MonsterType") or m.Name),
					Name = name,
					Level = tonumber(m:GetAttribute("Level")) or 1,
					Boss = m:GetAttribute("Boss") == true,
					WorldZone = tostring(LocalPlayer:GetAttribute("Zone") or "Field"),
					Respawn = 900,
				}
			end
		end
	end

	rebuildEnemyListFromMap()
end

local function onMonsterAdded(m: Instance)
	local name = getMonsterDisplayName(m)
	if isAliveMonster(m) then
		bossDeadUntil[name] = nil
	end
	if monsterIndexLoaded then
		return
	end
	if name == "Training Dummy" or m.Name == "TrainingDummy" or knownEnemyMap[name] then
		return
	end
	knownEnemyMap[name] = {
		Key = tostring(m:GetAttribute("MonsterType") or m.Name),
		Name = name,
		Level = tonumber(m:GetAttribute("Level")) or 1,
		Boss = m:GetAttribute("Boss") == true,
		WorldZone = tostring(LocalPlayer:GetAttribute("Zone") or "Field"),
		Respawn = 900,
	}
	rebuildEnemyListFromMap()
end

-- =========================================================================
-- Custom Mystrix-Style Sidebar UI (zero premade library)
-- =========================================================================
local function buildUI()
local screenGui = Instance.new("ScreenGui")
screenGui.Name = "FKER_UI"
screenGui.ResetOnSpawn = false
screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

local parented = false
if type(gethui) == "function" then
	local okGh, gh = pcall(gethui)
	if okGh and typeof(gh) == "Instance" and not gh:IsA("Folder") then
		parented = pcall(function()
			screenGui.Parent = gh
		end)
	end
end
if not parented then
	parented = pcall(function()
		screenGui.Parent = CoreGui
	end)
end
if not parented then
	screenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")
end

local function addCorner(inst: GuiObject, radius: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius)
	c.Parent = inst
end

local function addStroke(inst: GuiObject, color: Color3, thickness: number?)
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = thickness or 1
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = inst
	return s
end

local COLORS = {
	Bg = Color3.fromRGB(30, 12, 16),
	Sidebar = Color3.fromRGB(30, 12, 16),
	Header = Color3.fromRGB(30, 12, 16),
	Panel = Color3.fromRGB(44, 17, 23),
	Card = Color3.fromRGB(62, 24, 32),
	Control = Color3.fromRGB(52, 20, 27),
	Input = Color3.fromRGB(34, 13, 18),
	Stroke = Color3.fromRGB(96, 42, 52),
	Text = Color3.fromRGB(255, 244, 246),
	Muted = Color3.fromRGB(192, 140, 150),
	Accent = Color3.fromRGB(238, 62, 70),
	AccentSoft = Color3.fromRGB(252, 96, 108),
	Green = Color3.fromRGB(112, 214, 146),
	Red = Color3.fromRGB(238, 62, 70),
	RowSelected = Color3.fromRGB(86, 31, 42),
	Blue = Color3.fromRGB(104, 160, 250),
}

local mainFrame = Instance.new("Frame")
mainFrame.Name = "Main"
mainFrame.Size = UDim2.fromOffset(currentWidth, currentHeight)
mainFrame.Position = UDim2.new(0, 24, 0.5, -math.floor(currentHeight / 2))
mainFrame.BackgroundColor3 = COLORS.Bg
mainFrame.BorderSizePixel = 0
mainFrame.ClipsDescendants = true
mainFrame.Active = true
mainFrame.Parent = screenGui
addCorner(mainFrame, 14)
local mainStroke = addStroke(mainFrame, COLORS.Accent, 1.5)
mainStroke.Transparency = 0.35

-- Close confirmation modal + minimized floating logo button
local modalOverlay = Instance.new("Frame")
modalOverlay.Name = "CloseModalOverlay"
modalOverlay.Size = UDim2.fromScale(1, 1)
modalOverlay.BackgroundColor3 = Color3.fromRGB(0, 0, 0)
modalOverlay.BackgroundTransparency = 0.45
modalOverlay.BorderSizePixel = 0
modalOverlay.Visible = false
modalOverlay.Active = true
modalOverlay.ZIndex = 90
modalOverlay.Parent = screenGui
do
	local card = Instance.new("Frame")
	card.AnchorPoint = Vector2.new(0.5, 0.5)
	card.Position = UDim2.fromScale(0.5, 0.5)
	card.Size = UDim2.fromOffset(300, 156)
	card.BackgroundColor3 = COLORS.Panel
	card.BorderSizePixel = 0
	card.ZIndex = 91
	card.Parent = modalOverlay
	addCorner(card, 12)
	addStroke(card, COLORS.Accent, 1.2).Transparency = 0.35

	local mTitle = Instance.new("TextLabel")
	mTitle.Size = UDim2.new(1, -32, 0, 24)
	mTitle.Position = UDim2.fromOffset(16, 18)
	mTitle.BackgroundTransparency = 1
	mTitle.Font = Enum.Font.GothamBold
	mTitle.Text = "Unload Runegard?"
	mTitle.TextSize = 16
	mTitle.TextColor3 = COLORS.Text
	mTitle.TextXAlignment = Enum.TextXAlignment.Left
	mTitle.ZIndex = 92
	mTitle.Parent = card

	local mSub = Instance.new("TextLabel")
	mSub.Size = UDim2.new(1, -32, 0, 36)
	mSub.Position = UDim2.fromOffset(16, 48)
	mSub.BackgroundTransparency = 1
	mSub.Font = Enum.Font.Gotham
	mSub.Text = "This closes the menu and stops all automation. Unsaved settings will be lost."
	mSub.TextSize = 11
	mSub.TextWrapped = true
	mSub.TextColor3 = COLORS.Muted
	mSub.TextXAlignment = Enum.TextXAlignment.Left
	mSub.TextYAlignment = Enum.TextYAlignment.Top
	mSub.ZIndex = 92
	mSub.Parent = card

	local function makeModalBtn(anchorX: number, xOff: number, label: string, bg: Color3): TextButton
		local b = Instance.new("TextButton")
		b.AnchorPoint = Vector2.new(anchorX, 0)
		b.Position = UDim2.new(anchorX, xOff, 1, -16)
		b.Size = UDim2.fromOffset(128, 34)
		b.BackgroundColor3 = bg
		b.BorderSizePixel = 0
		b.Font = Enum.Font.GothamBold
		b.Text = label
		b.TextSize = 12
		b.TextColor3 = COLORS.Text
		b.AutoButtonColor = true
		b.ZIndex = 92
		b.Parent = card
		addCorner(b, 8)
		return b
	end
	local cancelBtn = makeModalBtn(0, 16, "Cancel", COLORS.Card)
	local unloadBtn = makeModalBtn(1, -16, "Unload", COLORS.Accent)
	track(cancelBtn.Activated:Connect(function()
		modalOverlay.Visible = false
	end))
	track(unloadBtn.Activated:Connect(function()
		modalOverlay.Visible = false
		if type(UI.onUnload) == "function" then
			UI.onUnload()
		end
	end))
end
UI.modalOverlay = modalOverlay

local floatBtn = Instance.new("TextButton")
floatBtn.Name = "MinimizedLogo"
floatBtn.Size = UDim2.fromOffset(56, 56)
floatBtn.Position = mainFrame.Position
floatBtn.BackgroundColor3 = COLORS.Panel
floatBtn.BorderSizePixel = 0
floatBtn.Text = "R"
floatBtn.Font = Enum.Font.GothamBold
floatBtn.TextSize = 20
floatBtn.TextColor3 = COLORS.Accent
floatBtn.AutoButtonColor = true
floatBtn.Visible = false
floatBtn.ZIndex = 5
floatBtn.Parent = screenGui
addCorner(floatBtn, 28)
addStroke(floatBtn, COLORS.Accent, 1.5).Transparency = 0.15
local floatLogo = Instance.new("ImageLabel")
floatLogo.Name = "FloatLogo"
floatLogo.Size = UDim2.fromScale(0.82, 0.82)
floatLogo.Position = UDim2.fromScale(0.09, 0.09)
floatLogo.BackgroundTransparency = 1
floatLogo.ImageTransparency = 1
floatLogo.ScaleType = Enum.ScaleType.Fit
floatLogo.Parent = floatBtn
UI.floatBtn = floatBtn
UI.floatLogo = floatLogo

-- Security Check pause banner (shown only while the game captcha is open)
local securityBanner = Instance.new("TextLabel")
securityBanner.Name = "SecurityBanner"
securityBanner.Size = UDim2.new(1, 0, 0, 30)
securityBanner.Position = UDim2.fromOffset(0, 58)
securityBanner.BackgroundColor3 = COLORS.Red
securityBanner.BorderSizePixel = 0
securityBanner.Font = Enum.Font.GothamBold
securityBanner.Text = "SECURITY CHECK OPEN - solve it in-game (automation paused)"
securityBanner.TextSize = 12
securityBanner.TextColor3 = COLORS.Text
securityBanner.Visible = false
securityBanner.ZIndex = 50
securityBanner.Parent = mainFrame
addCorner(securityBanner, 0)

-- Top Header (Draggable)
local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.new(1, 0, 0, 58)
header.BackgroundColor3 = COLORS.Header
header.BorderSizePixel = 0
header.Active = true
header.Parent = mainFrame

do
	local headerLine = Instance.new("Frame")
	headerLine.Size = UDim2.new(1, -28, 0, 1)
	headerLine.Position = UDim2.new(0, 14, 1, -1)
	headerLine.BackgroundColor3 = COLORS.Accent
	headerLine.BackgroundTransparency = 0.55
	headerLine.BorderSizePixel = 0
	headerLine.Parent = header

	local headerDiamond = Instance.new("Frame")
	headerDiamond.Size = UDim2.fromOffset(7, 7)
	headerDiamond.Position = UDim2.new(0, 176, 1, -4)
	headerDiamond.AnchorPoint = Vector2.new(0, 0.5)
	headerDiamond.Rotation = 45
	headerDiamond.BackgroundColor3 = COLORS.Accent
	headerDiamond.BorderSizePixel = 0
	headerDiamond.Parent = header

	local logoBadge = Instance.new("Frame")
	logoBadge.Size = UDim2.fromOffset(34, 34)
	logoBadge.Position = UDim2.fromOffset(14, 12)
	logoBadge.BackgroundColor3 = COLORS.Accent
	logoBadge.BackgroundTransparency = 1
	logoBadge.BorderSizePixel = 0
	logoBadge.Parent = header
	-- no corner frame: the artwork is already a transparent circle

	local logoImage = Instance.new("ImageLabel")
	logoImage.Name = "LogoImage"
	logoImage.Size = UDim2.fromScale(1, 1)
	logoImage.BackgroundTransparency = 1
	logoImage.Image = "rbxasset://textures/ui/GuiImagePlaceholder.png"
	logoImage.ImageTransparency = 1
	logoImage.ScaleType = Enum.ScaleType.Crop
	logoImage.Parent = logoBadge
	-- Embedded badge image (your circle artwork, 128x128 PNG, transparency preserved).
	-- Decoded at runtime so the single .luau file stays self-contained on PC + Android.
	local LOGO_B64 = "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"
	task.spawn(function()
		local function b64decode(data: string): string
			local enc = {}
			local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
			for i = 1, #alphabet do enc[string.sub(alphabet, i, i)] = i - 1 end
			local out = {}
			local padding = 0
			if string.sub(data, -1) == "=" then padding += 1 end
			if string.sub(data, -2, -2) == "=" then padding += 1 end
			local n = #data - padding
			local i = 1
			while i <= n do
				local a = enc[string.sub(data, i, i)] or 0
				local b = enc[string.sub(data, i + 1, i + 1)] or 0
				local c = enc[string.sub(data, i + 2, i + 2)] or 0
				local d = enc[string.sub(data, i + 3, i + 3)] or 0
				local triple = a * 262144 + b * 4096 + c * 64 + d
				table.insert(out, string.char(math.floor(triple / 65536) % 256))
				if i + 2 <= n then table.insert(out, string.char(math.floor(triple / 256) % 256)) end
				if i + 3 <= n then table.insert(out, string.char(triple % 256)) end
				i += 4
			end
			return table.concat(out)
		end
		local okDecode, png = pcall(b64decode, LOGO_B64)
		if not okDecode or type(png) ~= "string" or #png < 100 then
			return
		end
		local okWrite = pcall(writefile, "fker_runegard_badge.png", png)
		if not okWrite then
			return
		end
		local assetUrl = nil
		if type(getcustomasset) == "function" then
			local okA, u = pcall(getcustomasset, "fker_runegard_badge.png")
			if okA and type(u) == "string" and u ~= "" then
				assetUrl = u
			end
		end
		if assetUrl then
			logoImage.Image = assetUrl
			logoImage.ImageTransparency = 0
		end
	end)
	local logoLetter = Instance.new("TextLabel")
	logoLetter.Name = "LogoLetter"
	logoLetter.Size = UDim2.fromScale(1, 1)
	logoLetter.BackgroundTransparency = 1
	logoLetter.Font = Enum.Font.GothamBold
	logoLetter.Text = "F"
	logoLetter.TextSize = 18
	logoLetter.TextColor3 = COLORS.Accent
	-- Shown only until the embedded image loads (see task.spawn above).
	task.spawn(function()
		for _ = 1, 40 do
			if logoImage.ImageTransparency == 0 and logoImage.Image ~= "rbxasset://textures/ui/GuiImagePlaceholder.png" then
				logoLetter.Visible = false
				break
			end
			task.wait(0.25)
		end
	end)
	logoLetter.Parent = logoBadge
	UI.headerLogoImage = logoImage

	local titleLabel = Instance.new("TextLabel")
	titleLabel.Size = UDim2.new(1, -310, 0, 20)
	titleLabel.Position = UDim2.fromOffset(58, 9)
	titleLabel.BackgroundTransparency = 1
	titleLabel.Font = Enum.Font.GothamBold
	titleLabel.Text = "FKER"
	titleLabel.TextColor3 = COLORS.Text
	titleLabel.TextSize = 16
	titleLabel.TextXAlignment = Enum.TextXAlignment.Left
	titleLabel.TextYAlignment = Enum.TextYAlignment.Center
	titleLabel.TextTruncate = Enum.TextTruncate.AtEnd
	titleLabel.Parent = header

	local subtitleLabel = Instance.new("TextLabel")
	subtitleLabel.Size = UDim2.new(1, -310, 0, 13)
	subtitleLabel.Position = UDim2.fromOffset(58, 29)
	subtitleLabel.BackgroundTransparency = 1
	subtitleLabel.Font = Enum.Font.GothamSemibold
	subtitleLabel.Text = "RUNEGARD SCRIPT VERSION 1"
	subtitleLabel.TextColor3 = COLORS.Muted
	subtitleLabel.TextSize = 9
	subtitleLabel.TextXAlignment = Enum.TextXAlignment.Left
	subtitleLabel.TextYAlignment = Enum.TextYAlignment.Center
	subtitleLabel.TextTruncate = Enum.TextTruncate.AtEnd
	subtitleLabel.Parent = header
end

local function makeHeaderIcon(kind: string, offsetX: number): TextButton
	local btn = Instance.new("TextButton")
	btn.Size = UDim2.fromOffset(32, 32)
	btn.Position = UDim2.new(1, offsetX, 0.5, -16)
	btn.BackgroundColor3 = COLORS.Input
	btn.BorderSizePixel = 0
	btn.Text = ""
	btn.AutoButtonColor = true
	btn.Parent = header
	addCorner(btn, 8)
	local stroke = addStroke(btn, COLORS.Stroke, 1)
	stroke.Transparency = 0.25

	if kind == "menu" then
		for i = 0, 2 do
			local bar = Instance.new("Frame")
			bar.Size = UDim2.fromOffset(14, 2)
			bar.Position = UDim2.new(0.5, -7, 0.5, -7 + i * 5)
			bar.BackgroundColor3 = COLORS.Text
			bar.BorderSizePixel = 0
			bar.Parent = btn
			addCorner(bar, 1)
		end
	elseif kind == "search" then
		local ring = Instance.new("Frame")
		ring.Size = UDim2.fromOffset(10, 10)
		ring.Position = UDim2.fromOffset(8, 8)
		ring.BackgroundTransparency = 1
		ring.Parent = btn
		addCorner(ring, 5)
		addStroke(ring, COLORS.Text, 1.6)
		local stem = Instance.new("Frame")
		stem.Size = UDim2.fromOffset(6, 2)
		stem.Position = UDim2.fromOffset(17, 19)
		stem.Rotation = 45
		stem.BackgroundColor3 = COLORS.Text
		stem.BorderSizePixel = 0
		stem.Parent = btn
		addCorner(stem, 1)
	elseif kind == "min" then
		local bar = Instance.new("Frame")
		bar.Size = UDim2.fromOffset(12, 2)
		bar.Position = UDim2.new(0.5, -6, 0.5, -1)
		bar.BackgroundColor3 = COLORS.Text
		bar.BorderSizePixel = 0
		bar.Parent = btn
		addCorner(bar, 1)
	elseif kind == "close" then
		for _, rot in ipairs({ 45, -45 }) do
			local bar = Instance.new("Frame")
			bar.Size = UDim2.fromOffset(14, 2)
			bar.Position = UDim2.new(0.5, -7, 0.5, -1)
			bar.Rotation = rot
			bar.BackgroundColor3 = COLORS.Text
			bar.BorderSizePixel = 0
			bar.Parent = btn
			addCorner(bar, 1)
		end
		btn.BackgroundColor3 = COLORS.RowSelected
		stroke.Color = COLORS.Accent
	end
	return btn
end

local sideToggleBtn = makeHeaderIcon("menu", -246)
local searchBtn = makeHeaderIcon("search", -208)
local minBtn = makeHeaderIcon("min", -82)
local closeBtn = makeHeaderIcon("close", -44)

do
	local freeBadge = Instance.new("Frame")
	freeBadge.Size = UDim2.fromOffset(80, 30)
	freeBadge.Position = UDim2.new(1, -172, 0.5, -15)
	freeBadge.BackgroundColor3 = COLORS.Bg
	freeBadge.BackgroundTransparency = 0.25
	freeBadge.BorderSizePixel = 0
	freeBadge.Parent = header
	addCorner(freeBadge, 9)
	addStroke(freeBadge, COLORS.Accent, 1.2).Transparency = 0.1
	local freeText = Instance.new("TextLabel")
	freeText.Size = UDim2.fromScale(1, 1)
	freeText.BackgroundTransparency = 1
	freeText.Font = Enum.Font.GothamBold
	freeText.Text = "FREE"
	freeText.TextSize = 11
	freeText.TextColor3 = COLORS.AccentSoft
	freeText.Parent = freeBadge
end

-- Workspace Container (below Header)
local workspaceFrame = Instance.new("Frame")
workspaceFrame.Name = "Workspace"
workspaceFrame.Size = UDim2.new(1, 0, 1, -58)
workspaceFrame.Position = UDim2.fromOffset(0, 58)
workspaceFrame.BackgroundTransparency = 1
workspaceFrame.Parent = mainFrame

-- Left Sidebar
local SIDEBAR_WIDTH = 176
local sidebar = Instance.new("Frame")
sidebar.Name = "Sidebar"
sidebar.Size = UDim2.new(0, SIDEBAR_WIDTH, 1, 0)
sidebar.BackgroundColor3 = COLORS.Sidebar
sidebar.BorderSizePixel = 0
sidebar.Parent = workspaceFrame

local sidebarList = Instance.new("ScrollingFrame")
sidebarList.Size = UDim2.new(1, -16, 1, -16)
sidebarList.Position = UDim2.fromOffset(8, 8)
sidebarList.BackgroundTransparency = 1
sidebarList.BorderSizePixel = 0
sidebarList.ScrollBarThickness = 0
sidebarList.AutomaticCanvasSize = Enum.AutomaticSize.Y
sidebarList.CanvasSize = UDim2.new(0, 0, 0, 0)
sidebarList.Parent = sidebar

do
	local sidebarDivider = Instance.new("Frame")
	sidebarDivider.Size = UDim2.new(0, 1, 1, 0)
	sidebarDivider.Position = UDim2.new(1, -1, 0, 0)
	sidebarDivider.BackgroundColor3 = COLORS.Accent
	sidebarDivider.BackgroundTransparency = 0.65
	sidebarDivider.BorderSizePixel = 0
	sidebarDivider.Parent = sidebar

	local dividerDiamond = Instance.new("Frame")
	dividerDiamond.Size = UDim2.fromOffset(7, 7)
	dividerDiamond.Position = UDim2.new(1, 3, 0, 8)
	dividerDiamond.AnchorPoint = Vector2.new(0.5, 0.5)
	dividerDiamond.Rotation = 45
	dividerDiamond.BackgroundColor3 = COLORS.Accent
	dividerDiamond.BorderSizePixel = 0
	dividerDiamond.Parent = sidebar

	local sideLayout = Instance.new("UIListLayout")
	sideLayout.Padding = UDim.new(0, 8)
	sideLayout.SortOrder = Enum.SortOrder.LayoutOrder
	sideLayout.Parent = sidebarList
end

-- Right Content Area
local contentArea = Instance.new("Frame")
contentArea.Name = "Content"
contentArea.Size = UDim2.new(1, -SIDEBAR_WIDTH, 1, 0)
contentArea.Position = UDim2.fromOffset(SIDEBAR_WIDTH, 0)
contentArea.BackgroundTransparency = 1
contentArea.Parent = workspaceFrame

if currentWidth < 520 then
	sidebarCollapsed = true
	sidebar.Visible = false
	contentArea.Size = UDim2.new(1, 0, 1, 0)
	contentArea.Position = UDim2.fromOffset(0, 0)
end

-- Bottom-right Resize Handle
local resizeHandle = Instance.new("TextButton")
resizeHandle.Name = "ResizeHandle"
resizeHandle.AnchorPoint = Vector2.new(1, 1)
resizeHandle.Position = UDim2.new(1, -3, 1, -3)
resizeHandle.Size = UDim2.fromOffset(16, 16)
resizeHandle.BackgroundTransparency = 1
resizeHandle.Text = ""
resizeHandle.AutoButtonColor = false
resizeHandle.Active = true
resizeHandle.ZIndex = 10
resizeHandle.Parent = mainFrame

local function addGripLine(length: number, offset: number)
	local line = Instance.new("Frame")
	line.AnchorPoint = Vector2.new(0.5, 0.5)
	line.Position = UDim2.new(0.5, offset, 0.5, offset)
	line.Size = UDim2.fromOffset(length, 2)
	line.Rotation = -45
	line.BackgroundColor3 = COLORS.Muted
	line.BorderSizePixel = 0
	line.ZIndex = 10
	line.Parent = resizeHandle
	addCorner(line, 1)
end
addGripLine(11, 1)
addGripLine(6, 4)

-- Tab & Widget Builders
local tabs: { [string]: { Btn: TextButton, Page: ScrollingFrame, Stroke: UIStroke, NameLower: string, Bar: Frame, Text: TextLabel } } = {}
local activeTabName = "Home"
local pageLayouts: { [Instance]: any } = {}

local function shouldStackPages(): boolean
	local sideW = sidebar and sidebar.Visible and SIDEBAR_WIDTH or 0
	return math.max(0, mainFrame.AbsoluteSize.X - sideW) < 470
end

local pagesStacked = shouldStackPages()

local function refreshPageHeight(page: Instance)
	local lay = pageLayouts[page]
	if not lay then
		return
	end
	local h = lay.left.AbsoluteSize.Y
	if not lay.stacked then
		h = math.max(h, lay.right.AbsoluteSize.Y)
	end
	lay.grid.Size = UDim2.new(1, 0, 0, math.floor(math.max(h, 0)))
end

local function applyPageLayout(page: Instance)
	local lay = pageLayouts[page]
	if not lay then
		return
	end
	if lay.stacked then
		for _, entry in ipairs(lay.cards) do
			if entry.side == "right" then
				entry.card.Parent = lay.left
			end
		end
		lay.right.Visible = false
		lay.left.Position = UDim2.fromOffset(0, 0)
		lay.left.Size = UDim2.new(1, 0, 0, 0)
	else
		for _, entry in ipairs(lay.cards) do
			if entry.side == "right" then
				entry.card.Parent = lay.right
			elseif entry.side == "left" then
				entry.card.Parent = lay.left
			end
		end
		lay.left.Position = UDim2.fromOffset(0, 0)
		lay.left.Size = UDim2.new(0.5, -4, 0, 0)
		lay.right.Position = UDim2.new(0.5, 4, 0, 0)
		lay.right.Visible = true
	end
	refreshPageHeight(page)
end

local function updateResponsiveLayout()
	local s = shouldStackPages()
	if s == pagesStacked then
		return
	end
	pagesStacked = s
	for page in pairs(pageLayouts) do
		local lay = pageLayouts[page]
		lay.stacked = s
		applyPageLayout(page)
	end
end
track(mainFrame:GetPropertyChangedSignal("AbsoluteSize"):Connect(updateResponsiveLayout))

local function switchTab(tabName: string)
	activeTabName = tabName
	if UI.featureSearch then
		UI.featureSearch.Visible = false
	end
	if UI.searchInput then
		pcall(function()
			UI.searchInput:ReleaseFocus()
		end)
	end
	for name, info in pairs(tabs) do
		local isSelected = (name == tabName)
		info.Page.Visible = isSelected
		info.Btn.BackgroundColor3 = isSelected and COLORS.Accent or COLORS.Panel
		info.Stroke.Color = isSelected and COLORS.Accent or COLORS.Stroke
		info.Stroke.Transparency = isSelected and 0 or 0.45
		info.Bar.Visible = isSelected
		info.Text.TextColor3 = isSelected and COLORS.Text or COLORS.Muted
	end
end

local function createTab(order: number, name: string, titleText: string, subtitleText: string): ScrollingFrame
	local btn = Instance.new("TextButton")
	btn.LayoutOrder = order
	btn.Size = UDim2.new(1, 0, 0, 44)
	btn.BackgroundColor3 = COLORS.Panel
	btn.BorderSizePixel = 0
	btn.Text = ""
	btn.AutoButtonColor = true
	btn.Parent = sidebarList
	addCorner(btn, 9)
	local btnStroke = addStroke(btn, COLORS.Stroke, 1)
	btnStroke.Transparency = 0.45

	local bar = Instance.new("Frame")
	bar.Size = UDim2.fromOffset(3, 18)
	bar.Position = UDim2.new(0, 7, 0.5, -9)
	bar.BackgroundColor3 = COLORS.Text
	bar.BorderSizePixel = 0
	bar.Visible = false
	bar.Parent = btn
	addCorner(bar, 2)

	local textLbl = Instance.new("TextLabel")
	textLbl.Size = UDim2.new(1, -32, 1, 0)
	textLbl.Position = UDim2.fromOffset(16, 0)
	textLbl.BackgroundTransparency = 1
	textLbl.Font = Enum.Font.GothamSemibold
	textLbl.Text = name
	textLbl.TextSize = 12
	textLbl.TextColor3 = COLORS.Muted
	textLbl.TextXAlignment = Enum.TextXAlignment.Left
	textLbl.TextYAlignment = Enum.TextYAlignment.Center
	textLbl.TextTruncate = Enum.TextTruncate.AtEnd
	textLbl.Parent = btn

	local page = Instance.new("ScrollingFrame")
	page.Name = name .. "Page"
	page.Size = UDim2.new(1, -16, 1, -10)
	page.Position = UDim2.fromOffset(8, 5)
	page.BackgroundTransparency = 1
	page.BorderSizePixel = 0
	page.ScrollBarThickness = 3
	page.ScrollBarImageColor3 = COLORS.Accent
	page.AutomaticCanvasSize = Enum.AutomaticSize.Y
	page.CanvasSize = UDim2.new(0, 0, 0, 0)
	page.Visible = false
	page.Parent = contentArea

	local pagePad = Instance.new("UIPadding")
	pagePad.PaddingRight = UDim.new(0, 8)
	pagePad.PaddingBottom = UDim.new(0, 14)
	pagePad.PaddingTop = UDim.new(0, 4)
	pagePad.Parent = page

	local pageLayout = Instance.new("UIListLayout")
	pageLayout.Padding = UDim.new(0, 8)
	pageLayout.SortOrder = Enum.SortOrder.LayoutOrder
	pageLayout.Parent = page

	local grid = Instance.new("Frame")
	grid.Name = "Grid"
	grid.LayoutOrder = 5
	grid.Size = UDim2.new(1, 0, 0, 0)
	grid.BackgroundTransparency = 1
	grid.Parent = page

	local left = Instance.new("Frame")
	left.Name = "LeftColumn"
	left.Size = UDim2.new(0.5, -4, 0, 0)
	left.Position = UDim2.fromOffset(0, 0)
	left.AutomaticSize = Enum.AutomaticSize.Y
	left.BackgroundTransparency = 1
	left.Parent = grid
	local leftLay = Instance.new("UIListLayout")
	leftLay.Padding = UDim.new(0, 8)
	leftLay.SortOrder = Enum.SortOrder.LayoutOrder
	leftLay.Parent = left

	local right = Instance.new("Frame")
	right.Name = "RightColumn"
	right.Size = UDim2.new(0.5, -4, 0, 0)
	right.Position = UDim2.new(0.5, 4, 0, 0)
	right.AutomaticSize = Enum.AutomaticSize.Y
	right.BackgroundTransparency = 1
	right.Parent = grid
	local rightLay = Instance.new("UIListLayout")
	rightLay.Padding = UDim.new(0, 8)
	rightLay.SortOrder = Enum.SortOrder.LayoutOrder
	rightLay.Parent = right

	local full = Instance.new("Frame")
	full.Name = "FullRows"
	full.LayoutOrder = 6
	full.Size = UDim2.new(1, 0, 0, 0)
	full.AutomaticSize = Enum.AutomaticSize.Y
	full.BackgroundTransparency = 1
	full.Parent = page
	local fullLay = Instance.new("UIListLayout")
	fullLay.Padding = UDim.new(0, 8)
	fullLay.SortOrder = Enum.SortOrder.LayoutOrder
	fullLay.Parent = full

	pageLayouts[page] = {
		page = page,
		grid = grid,
		left = left,
		right = right,
		full = full,
		cards = {},
		count = 0,
		stacked = pagesStacked,
		fullMode = false,
	}
	if pagesStacked then
		right.Visible = false
		left.Size = UDim2.new(1, 0, 0, 0)
	end

	track(left:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		refreshPageHeight(page)
	end))
	track(right:GetPropertyChangedSignal("AbsoluteSize"):Connect(function()
		refreshPageHeight(page)
	end))

	tabs[name] = {
		Btn = btn,
		Page = page,
		Stroke = btnStroke,
		NameLower = string.lower(name),
		Bar = bar,
		Text = textLbl,
	}

	track(btn.Activated:Connect(function()
		switchTab(name)
	end))

	return page
end

local function makeCard(parent: Instance, order: number, title: string?): Frame
	local lay = pageLayouts[parent]
	local target = parent
	local side = "full"
	if lay then
		if lay.fullMode and order >= 3 then
			target = lay.full
			side = "full"
		else
			side = (lay.count % 2 == 1) and "right" or "left"
			lay.count += 1
			if side == "right" and not lay.stacked then
				target = lay.right
			else
				target = lay.left
			end
		end
	end

	local card = Instance.new("Frame")
	card.LayoutOrder = order
	card.Size = UDim2.new(1, 0, 0, 0)
	card.AutomaticSize = Enum.AutomaticSize.Y
	card.BackgroundTransparency = 1
	card.BorderSizePixel = 0
	card.Parent = target

	local cardLayout = Instance.new("UIListLayout")
	cardLayout.Padding = UDim.new(0, 6)
	cardLayout.SortOrder = Enum.SortOrder.LayoutOrder
	cardLayout.Parent = card

	if title then
		local head = Instance.new("Frame")
		head.LayoutOrder = 0
		head.Size = UDim2.new(1, 0, 0, 18)
		head.BackgroundTransparency = 1
		head.Parent = card

		local bar = Instance.new("Frame")
		bar.Size = UDim2.fromOffset(3, 13)
		bar.Position = UDim2.new(0, 0, 0.5, -7)
		bar.BackgroundColor3 = COLORS.Accent
		bar.BorderSizePixel = 0
		bar.Parent = head
		addCorner(bar, 2)

		local lbl = Instance.new("TextLabel")
		lbl.Size = UDim2.new(1, -10, 1, 0)
		lbl.Position = UDim2.fromOffset(9, 0)
		lbl.BackgroundTransparency = 1
		lbl.Font = Enum.Font.GothamBold
		lbl.Text = title
		lbl.TextSize = 13
		lbl.TextColor3 = COLORS.Text
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextYAlignment = Enum.TextYAlignment.Center
		lbl.TextScaled = true
		local titleSize = Instance.new("UITextSizeConstraint")
		titleSize.MaxTextSize = 13
		titleSize.MinTextSize = 8
		titleSize.Parent = lbl
		lbl.Parent = head
	end

	if lay then
		table.insert(lay.cards, { card = card, side = side })
	end

	return card
end

local function makeToggleRow(parent: Instance, order: number, labelText: string, onClick: () -> (), subText: string?): (boolean) -> ()
	local row = Instance.new("TextButton")
	row.LayoutOrder = order
	row.Size = UDim2.new(1, 0, 0, subText and 50 or 42)
	row.BackgroundColor3 = COLORS.Card
	row.BorderSizePixel = 0
	row.Text = ""
	row.AutoButtonColor = true
	row.Parent = parent
	addCorner(row, 8)
	local rowStroke = addStroke(row, COLORS.Stroke, 1)
	rowStroke.Transparency = 0.45

	local lbl = Instance.new("TextLabel")
	lbl.Size = subText and UDim2.new(1, -66, 0, 16) or UDim2.new(1, -66, 1, 0)
	lbl.Position = UDim2.fromOffset(12, subText and 8 or 0)
	lbl.BackgroundTransparency = 1
	lbl.Font = Enum.Font.GothamSemibold
	lbl.Text = labelText
	lbl.TextSize = 12
	lbl.TextColor3 = COLORS.Text
	lbl.TextXAlignment = Enum.TextXAlignment.Left
	lbl.TextYAlignment = Enum.TextYAlignment.Center
	lbl.TextTruncate = Enum.TextTruncate.AtEnd
	lbl.Parent = row

	if subText then
		local sub = Instance.new("TextLabel")
		sub.Size = UDim2.new(1, -66, 0, 14)
		sub.Position = UDim2.fromOffset(12, 26)
		sub.BackgroundTransparency = 1
		sub.Font = Enum.Font.Gotham
		sub.Text = subText
		sub.TextSize = 10
		sub.TextColor3 = COLORS.Muted
		sub.TextXAlignment = Enum.TextXAlignment.Left
		sub.TextYAlignment = Enum.TextYAlignment.Center
		sub.TextTruncate = Enum.TextTruncate.AtEnd
		sub.Parent = row
	end

	local pill = Instance.new("Frame")
	pill.Size = UDim2.fromOffset(38, 20)
	pill.Position = UDim2.new(1, -50, 0.5, -10)
	pill.BackgroundColor3 = COLORS.Input
	pill.BorderSizePixel = 0
	pill.Parent = row
	addCorner(pill, 10)
	local pillStroke = addStroke(pill, COLORS.Stroke, 1)
	pillStroke.Transparency = 0.35

	local knob = Instance.new("Frame")
	knob.Size = UDim2.fromOffset(14, 14)
	knob.Position = UDim2.fromOffset(3, 3)
	knob.BackgroundColor3 = COLORS.Text
	knob.BorderSizePixel = 0
	knob.Parent = pill
	addCorner(knob, 7)

	track(row.Activated:Connect(onClick))
	return function(enabled: boolean)
		pill.BackgroundColor3 = enabled and COLORS.Accent or COLORS.Input
		knob.Position = enabled and UDim2.fromOffset(21, 3) or UDim2.fromOffset(3, 3)
	end
end

local function makeActionBtn(parent: Instance, order: number, text: string, onClick: () -> ()): TextButton
	local btn = Instance.new("TextButton")
	btn.LayoutOrder = order
	btn.Size = UDim2.new(1, 0, 0, 40)
	btn.BackgroundColor3 = COLORS.Card
	btn.BorderSizePixel = 0
	btn.Font = Enum.Font.GothamSemibold
	btn.Text = text
	btn.TextSize = 12
	btn.TextColor3 = COLORS.Text
	btn.TextXAlignment = Enum.TextXAlignment.Left
	btn.TextYAlignment = Enum.TextYAlignment.Center
	btn.TextTruncate = Enum.TextTruncate.AtEnd
	btn.AutoButtonColor = true
	btn.Parent = parent
	addCorner(btn, 8)
	local btnStroke = addStroke(btn, COLORS.Stroke, 1)
	btnStroke.Transparency = 0.45
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 12)
	pad.PaddingRight = UDim.new(0, 26)
	pad.Parent = btn
	local arrow = Instance.new("TextLabel")
	arrow.Size = UDim2.new(0, 16, 1, 0)
	arrow.Position = UDim2.new(1, -22, 0, 0)
	arrow.BackgroundTransparency = 1
	arrow.Font = Enum.Font.GothamBold
	arrow.Text = ">"
	arrow.TextSize = 12
	arrow.TextColor3 = COLORS.Muted
	arrow.TextYAlignment = Enum.TextYAlignment.Center
	arrow.Parent = btn
	track(btn.Activated:Connect(onClick))
	return btn
end

local function makeSearchDropdown(parent: Instance, order: number, labelText: string, anyLabel: string, selectedSet: { [string]: boolean }, onChanged: () -> ())
	local container = Instance.new("Frame")
	container.LayoutOrder = order
	container.Size = UDim2.new(1, 0, 0, 0)
	container.AutomaticSize = Enum.AutomaticSize.Y
	container.BackgroundTransparency = 1
	container.Parent = parent

	local contLayout = Instance.new("UIListLayout")
	contLayout.Padding = UDim.new(0, 6)
	contLayout.SortOrder = Enum.SortOrder.LayoutOrder
	contLayout.Parent = container

	local headerBtn = Instance.new("TextButton")
	headerBtn.LayoutOrder = 1
	headerBtn.Size = UDim2.new(1, 0, 0, 44)
	headerBtn.BackgroundColor3 = COLORS.Card
	headerBtn.BorderSizePixel = 0
	headerBtn.Text = ""
	headerBtn.AutoButtonColor = true
	headerBtn.Parent = container
	addCorner(headerBtn, 8)
	local headerStroke = addStroke(headerBtn, COLORS.Stroke, 1)
	headerStroke.Transparency = 0.45

	local headerTitle = Instance.new("TextLabel")
	headerTitle.Size = UDim2.new(0.42, -16, 1, 0)
	headerTitle.Position = UDim2.fromOffset(12, 0)
	headerTitle.BackgroundTransparency = 1
	headerTitle.Font = Enum.Font.GothamSemibold
	headerTitle.Text = labelText
	headerTitle.TextSize = 12
	headerTitle.TextColor3 = COLORS.Text
	headerTitle.TextXAlignment = Enum.TextXAlignment.Left
	headerTitle.TextYAlignment = Enum.TextYAlignment.Center
	headerTitle.TextTruncate = Enum.TextTruncate.AtEnd
	headerTitle.Parent = headerBtn

	local selBox = Instance.new("Frame")
	selBox.Size = UDim2.new(0.58, -14, 0, 30)
	selBox.Position = UDim2.new(0.42, 4, 0.5, -15)
	selBox.BackgroundColor3 = COLORS.Input
	selBox.BorderSizePixel = 0
	selBox.Parent = headerBtn
	addCorner(selBox, 6)
	local selStroke = addStroke(selBox, COLORS.Stroke, 1)
	selStroke.Transparency = 0.3

	local headerText = Instance.new("TextLabel")
	headerText.Size = UDim2.new(1, -30, 1, 0)
	headerText.Position = UDim2.fromOffset(8, 0)
	headerText.BackgroundTransparency = 1
	headerText.Font = Enum.Font.GothamSemibold
	headerText.TextSize = 11
	headerText.TextColor3 = COLORS.Text
	headerText.TextXAlignment = Enum.TextXAlignment.Left
	headerText.TextYAlignment = Enum.TextYAlignment.Center
	headerText.TextTruncate = Enum.TextTruncate.AtEnd
	headerText.Parent = selBox

	local chevron = Instance.new("TextLabel")
	chevron.Size = UDim2.fromOffset(20, 30)
	chevron.Position = UDim2.new(1, -24, 0, 0)
	chevron.BackgroundTransparency = 1
	chevron.Font = Enum.Font.GothamBold
	chevron.TextSize = 11
	chevron.TextColor3 = COLORS.Muted
	chevron.TextXAlignment = Enum.TextXAlignment.Center
	chevron.TextYAlignment = Enum.TextYAlignment.Center
	chevron.Text = "v"
	chevron.Parent = selBox

	local panel = Instance.new("Frame")
	panel.LayoutOrder = 2
	panel.Size = UDim2.new(1, 0, 0, 0)
	panel.AutomaticSize = Enum.AutomaticSize.Y
	panel.BackgroundColor3 = COLORS.Bg
	panel.BorderSizePixel = 0
	panel.Visible = false
	panel.Parent = container
	addCorner(panel, 8)
	local panelStroke = addStroke(panel, COLORS.Stroke, 1)
	panelStroke.Transparency = 0.3

	local panelPad = Instance.new("UIPadding")
	panelPad.PaddingTop = UDim.new(0, 6)
	panelPad.PaddingBottom = UDim.new(0, 6)
	panelPad.PaddingLeft = UDim.new(0, 6)
	panelPad.PaddingRight = UDim.new(0, 6)
	panelPad.Parent = panel

	local panelLayout = Instance.new("UIListLayout")
	panelLayout.Padding = UDim.new(0, 5)
	panelLayout.SortOrder = Enum.SortOrder.LayoutOrder
	panelLayout.Parent = panel

	local searchBox = Instance.new("TextBox")
	searchBox.LayoutOrder = 1
	searchBox.Size = UDim2.new(1, 0, 0, 28)
	searchBox.BackgroundColor3 = COLORS.Input
	searchBox.BorderSizePixel = 0
	searchBox.Font = Enum.Font.Gotham
	searchBox.PlaceholderText = "Search..."
	searchBox.PlaceholderColor3 = COLORS.Muted
	searchBox.Text = ""
	searchBox.TextSize = 11
	searchBox.TextColor3 = COLORS.Text
	searchBox.ClearTextOnFocus = false
	searchBox.TextXAlignment = Enum.TextXAlignment.Left
	searchBox.TextYAlignment = Enum.TextYAlignment.Center
	searchBox.Parent = panel
	addCorner(searchBox, 6)
	addStroke(searchBox, COLORS.Stroke, 1).Transparency = 0.35

	local searchPad = Instance.new("UIPadding")
	searchPad.PaddingLeft = UDim.new(0, 8)
	searchPad.PaddingRight = UDim.new(0, 8)
	searchPad.Parent = searchBox

	local scroll = Instance.new("ScrollingFrame")
	scroll.LayoutOrder = 2
	scroll.Size = UDim2.new(1, 0, 0, 128)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 3
	scroll.ScrollBarImageColor3 = COLORS.Accent
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
	scroll.Parent = panel

	local scrollLayout = Instance.new("UIListLayout")
	scrollLayout.Padding = UDim.new(0, 2)
	scrollLayout.SortOrder = Enum.SortOrder.LayoutOrder
	scrollLayout.Parent = scroll

	local isOpen = false
	local rows: { { Key: string?, LabelLower: string, Btn: TextButton, Bar: Frame } } = {}

	local function updateVisuals()
		headerText.Text = summarizeSelection(selectedSet, anyLabel)
		headerStroke.Color = isOpen and COLORS.Accent or COLORS.Stroke
		chevron.Text = isOpen and "^" or "v"

		local hasAny = next(selectedSet) == nil
		local query = string.lower(searchBox.Text or "")

		for _, row in ipairs(rows) do
			local selected = (row.Key == nil and hasAny) or (row.Key ~= nil and selectedSet[row.Key] == true)
			row.Bar.Visible = selected
			row.Btn.BackgroundColor3 = selected and COLORS.RowSelected or COLORS.Card
			row.Btn.BackgroundTransparency = selected and 0 or 1
			row.Btn.Visible = (query == "") or string.find(row.LabelLower, query, 1, true) ~= nil
		end
	end

	local function rebuildRows(items: { { Key: string, Label: string } })
		for i = #rows, 1, -1 do
			rows[i].Btn:Destroy()
			rows[i] = nil
		end

		local function addRow(orderIdx: number, key: string?, label: string)
			local btn = Instance.new("TextButton")
			btn.LayoutOrder = orderIdx
			btn.Size = UDim2.new(1, -4, 0, 26)
			btn.BackgroundColor3 = COLORS.Card
			btn.BorderSizePixel = 0
			btn.Font = Enum.Font.GothamSemibold
			btn.Text = ""
			btn.TextSize = 11
			btn.TextColor3 = COLORS.Text
			btn.TextXAlignment = Enum.TextXAlignment.Left
			btn.TextYAlignment = Enum.TextYAlignment.Center
			btn.TextTruncate = Enum.TextTruncate.AtEnd
			btn.AutoButtonColor = false
			btn.Parent = scroll
			addCorner(btn, 6)

			local bar = Instance.new("Frame")
			bar.Size = UDim2.fromOffset(3, 16)
			bar.Position = UDim2.new(0, 6, 0.5, -8)
			bar.BackgroundColor3 = COLORS.Accent
			bar.BorderSizePixel = 0
			bar.Visible = false
			bar.Parent = btn
			addCorner(bar, 2)

			-- Own label starting after the bar gutter: the selection line can never
			-- touch or overlap the name on any font/scale.
			local rowLabel = Instance.new("TextLabel")
			rowLabel.BackgroundTransparency = 1
			rowLabel.Position = UDim2.fromOffset(18, 0)
			rowLabel.Size = UDim2.new(1, -26, 1, 0)
			rowLabel.Font = Enum.Font.GothamSemibold
			rowLabel.Text = label
			rowLabel.TextSize = 11
			rowLabel.TextColor3 = COLORS.Text
			rowLabel.TextXAlignment = Enum.TextXAlignment.Left
			rowLabel.TextYAlignment = Enum.TextYAlignment.Center
			rowLabel.TextTruncate = Enum.TextTruncate.AtEnd
			rowLabel.Parent = btn

			table.insert(rows, {
				Key = key,
				LabelLower = string.lower(label),
				Btn = btn,
				Bar = bar,
			})

			btn.Activated:Connect(function()
				if key == nil then
					table.clear(selectedSet)
				else
					selectedSet[key] = if selectedSet[key] then nil else true
				end
				updateVisuals()
				onChanged()
				saveConfig(false)
			end)
		end

		addRow(1, nil, anyLabel)
		for i, item in ipairs(items) do
			addRow(i + 1, item.Key, item.Label)
		end
		updateVisuals()
	end

	track(headerBtn.Activated:Connect(function()
		isOpen = not isOpen
		panel.Visible = isOpen
		updateVisuals()
	end))

	track(searchBox:GetPropertyChangedSignal("Text"):Connect(updateVisuals))

	return {
		Rebuild = rebuildRows,
		Refresh = updateVisuals,
	}
end

-- Build Sidebar & Pages
local homePage, farmPage, minePage, potPage, craftPage, otherPage, settingsPage
do
	homePage = createTab(1, "Home", "Home", "Live overview of your Runegard session")
	do
		local homeLay = pageLayouts[homePage]
		if homeLay then
			if homeLay.grid then
				homeLay.grid:Destroy()
			end
			if homeLay.full then
				homeLay.full:Destroy()
			end
			pageLayouts[homePage] = nil
		end
	end
	farmPage = createTab(3, "Auto Farm", "Auto Farm", "Walk or Tween combat farming")
	minePage = createTab(4, "Auto Mine", "Auto Mine", "Automated ore gathering")
	craftPage = createTab(5, "Auto Craft", "Auto Craft", "Craft best affordable gear at a forge")
	potPage = createTab(6, "Potions", "Potions", "Automatic HP & SP recovery")
	otherPage = createTab(7, "Others", "Others", "Auto Respawn, Sprint, Equipment & Gifts")
	settingsPage = createTab(9, "Settings", "Settings", "Anti-AFK, Auto Reconnect & Config")
	if pageLayouts[settingsPage] then
		pageLayouts[settingsPage].fullMode = true
	end
end

-- 1. Home Page
local zoneValLbl, killsValLbl, minedValLbl
local homeFarmStatus, homeMineStatus, homeTargetStatus, homeSessionStatus, homeMaterialStatus
do
	local statGrid = Instance.new("Frame")
	statGrid.LayoutOrder = 0
	statGrid.Size = UDim2.new(1, 0, 0, 62)
	statGrid.BackgroundTransparency = 1
	statGrid.Parent = homePage

	local function makeStatTile(xScale: number, barColor: Color3, title: string): TextLabel
		local tile = Instance.new("Frame")
		tile.Size = UDim2.new(0.333, -4, 1, 0)
		tile.Position = UDim2.new(xScale, xScale == 0 and 0 or 2, 0, 0)
		tile.BackgroundColor3 = COLORS.Card
		tile.BorderSizePixel = 0
		tile.Parent = statGrid
		addCorner(tile, 8)
		addStroke(tile, COLORS.Stroke, 1)

		local bar = Instance.new("Frame")
		bar.Size = UDim2.fromOffset(18, 3)
		bar.Position = UDim2.fromOffset(10, 8)
		bar.BackgroundColor3 = barColor
		bar.BorderSizePixel = 0
		bar.Parent = tile
		addCorner(bar, 2)

		local tLbl = Instance.new("TextLabel")
		tLbl.Size = UDim2.new(1, -20, 0, 14)
		tLbl.Position = UDim2.fromOffset(10, 15)
		tLbl.BackgroundTransparency = 1
		tLbl.Font = Enum.Font.GothamBold
		tLbl.Text = title
		tLbl.TextSize = 10
		tLbl.TextColor3 = COLORS.Muted
		tLbl.TextXAlignment = Enum.TextXAlignment.Left
		tLbl.TextYAlignment = Enum.TextYAlignment.Center
		tLbl.TextTruncate = Enum.TextTruncate.AtEnd
		tLbl.Parent = tile

		local valLbl = Instance.new("TextLabel")
		valLbl.Size = UDim2.new(1, -20, 0, 22)
		valLbl.Position = UDim2.fromOffset(10, 32)
		valLbl.BackgroundTransparency = 1
		valLbl.Font = Enum.Font.GothamBold
		valLbl.Text = "-"
		valLbl.TextSize = 15
		valLbl.TextColor3 = COLORS.Text
		valLbl.TextXAlignment = Enum.TextXAlignment.Left
		valLbl.TextYAlignment = Enum.TextYAlignment.Center
		valLbl.TextTruncate = Enum.TextTruncate.AtEnd
		valLbl.Parent = tile

		return valLbl
	end

	zoneValLbl = makeStatTile(0, COLORS.Accent, "ZONE")
	killsValLbl = makeStatTile(0.333, COLORS.Blue or Color3.fromRGB(96, 165, 250), "KILLS")
	minedValLbl = makeStatTile(0.666, COLORS.Green, "MINED")

	local sessionCard = makeCard(homePage, 2, "Session Status")
	do
		local labels = {
			Instance.new("TextLabel"),
			Instance.new("TextLabel"),
			Instance.new("TextLabel"),
			Instance.new("TextLabel"),
			Instance.new("TextLabel"),
		}
		homeFarmStatus = labels[1]
		homeMineStatus = labels[2]
		homeTargetStatus = labels[3]
		homeSessionStatus = labels[4]
		homeMaterialStatus = labels[5]
		for i, lbl in ipairs(labels) do
			lbl.LayoutOrder = i
			lbl.Size = UDim2.new(1, 0, 0, 24)
			lbl.BackgroundTransparency = 0
			lbl.BackgroundColor3 = COLORS.Card
			lbl.BorderSizePixel = 0
			lbl.Font = (i <= 2) and Enum.Font.GothamSemibold or Enum.Font.Gotham
			lbl.TextSize = 11
			lbl.TextColor3 = (i <= 2) and COLORS.Text or COLORS.Muted
			lbl.TextXAlignment = Enum.TextXAlignment.Left
			lbl.TextYAlignment = Enum.TextYAlignment.Center
			lbl.TextTruncate = Enum.TextTruncate.AtEnd
			lbl.TextWrapped = false
			lbl.Parent = sessionCard
			addCorner(lbl, 7)
			local pad = Instance.new("UIPadding")
			pad.PaddingLeft = UDim.new(0, 10)
			pad.PaddingRight = UDim.new(0, 10)
			pad.Parent = lbl
		end
	end
end

local switches: { [string]: (boolean) -> () } = {}

local function makeSliderControl(parentCard: Instance, order: number, labelText: string, subText: string?, minV: number, maxV: number, getter: () -> number, onCommit: (number) -> (), formatV: (number) -> string, parseV: (string?) -> number?): TextBox
	local row = Instance.new("TextButton")
	row.LayoutOrder = order
	row.Size = UDim2.new(1, 0, 0, subText and 74 or 58)
	row.BackgroundColor3 = COLORS.Card
	row.BorderSizePixel = 0
	row.Text = ""
	row.AutoButtonColor = false
	row.Parent = parentCard
	addCorner(row, 8)
	local rowStroke = addStroke(row, COLORS.Stroke, 1)
	rowStroke.Transparency = 0.45

	local title = Instance.new("TextLabel")
	title.Size = UDim2.new(1, -108, 0, 16)
	title.Position = UDim2.fromOffset(12, subText and 7 or 10)
	title.BackgroundTransparency = 1
	title.Font = Enum.Font.GothamSemibold
	title.Text = labelText
	title.TextSize = 12
	title.TextColor3 = COLORS.Text
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.TextYAlignment = Enum.TextYAlignment.Center
	title.TextTruncate = Enum.TextTruncate.AtEnd
	title.Parent = row

	if subText then
		local sub = Instance.new("TextLabel")
		sub.Size = UDim2.new(1, -108, 0, 13)
		sub.Position = UDim2.fromOffset(12, 24)
		sub.BackgroundTransparency = 1
		sub.Font = Enum.Font.Gotham
		sub.Text = subText
		sub.TextSize = 9
		sub.TextColor3 = COLORS.Muted
		sub.TextXAlignment = Enum.TextXAlignment.Left
		sub.TextYAlignment = Enum.TextYAlignment.Center
		sub.TextTruncate = Enum.TextTruncate.AtEnd
		sub.Parent = row
	end

	local box = Instance.new("TextBox")
	box.Size = UDim2.fromOffset(44, 24)
	box.Position = UDim2.new(1, -92, 0, 6)
	box.BackgroundColor3 = COLORS.Input
	box.BorderSizePixel = 0
	box.Font = Enum.Font.GothamBold
	box.Text = formatV(getter())
	box.TextSize = 10
	box.TextColor3 = COLORS.Text
	box.ClearTextOnFocus = false
	box.TextXAlignment = Enum.TextXAlignment.Center
	box.TextYAlignment = Enum.TextYAlignment.Center
	box.Parent = row
	addCorner(box, 6)
	local boxStroke = addStroke(box, COLORS.Stroke, 1)
	boxStroke.Transparency = 0.3

	local paint: (number) -> ()
	local function makeStep(offsetX: number, glyph: string, delta: number)
		local b = Instance.new("TextButton")
		b.Size = UDim2.fromOffset(18, 24)
		b.Position = UDim2.new(1, offsetX, 0, 6)
		b.BackgroundColor3 = COLORS.Input
		b.BorderSizePixel = 0
		b.Font = Enum.Font.GothamBold
		b.Text = glyph
		b.TextSize = 11
		b.TextColor3 = COLORS.Text
		b.TextXAlignment = Enum.TextXAlignment.Center
		b.TextYAlignment = Enum.TextYAlignment.Center
		b.AutoButtonColor = true
		b.Parent = row
		addCorner(b, 6)
		addStroke(b, COLORS.Stroke, 1).Transparency = 0.3
		track(b.Activated:Connect(function()
			local nv = math.clamp(math.floor(getter() + delta + 0.5), minV, maxV)
			box.Text = formatV(nv)
			paint(nv)
			onCommit(nv)
		end))
	end

	local hit = Instance.new("TextButton")
	hit.Size = UDim2.new(1, -24, 0, 22)
	hit.Position = UDim2.fromOffset(12, subText and 46 or 32)
	hit.BackgroundTransparency = 1
	hit.BorderSizePixel = 0
	hit.Text = ""
	hit.AutoButtonColor = false
	hit.Parent = row

	local rail = Instance.new("Frame")
	rail.Size = UDim2.new(1, 0, 0, 4)
	rail.Position = UDim2.new(0, 0, 0.5, -2)
	rail.BackgroundColor3 = COLORS.Input
	rail.BorderSizePixel = 0
	rail.Parent = hit
	addCorner(rail, 2)

	local fill = Instance.new("Frame")
	fill.Size = UDim2.new(0, 0, 1, 0)
	fill.BackgroundColor3 = COLORS.Accent
	fill.BorderSizePixel = 0
	fill.Parent = rail
	addCorner(fill, 2)

	local knob = Instance.new("Frame")
	knob.Size = UDim2.fromOffset(14, 14)
	knob.AnchorPoint = Vector2.new(0.5, 0.5)
	knob.BackgroundColor3 = COLORS.Text
	knob.BorderSizePixel = 0
	knob.Parent = hit
	addCorner(knob, 7)
	addStroke(knob, COLORS.Accent, 1.5).Transparency = 0.1

	paint = function(v: number)
		local t = (maxV > minV) and ((v - minV) / (maxV - minV)) or 0
		t = math.clamp(t, 0, 1)
		fill.Size = UDim2.new(t, 0, 1, 0)
		knob.Position = UDim2.new(t, 0, 0.5, 0)
	end
	paint(getter())

	track(box:GetPropertyChangedSignal("Text"):Connect(function()
		local parsed = parseV(box.Text)
		if parsed ~= nil then
			paint(math.clamp(parsed, minV, maxV))
		end
	end))

	track(box.FocusLost:Connect(function()
		local parsed = parseV(box.Text)
		if parsed ~= nil then
			parsed = math.clamp(parsed, minV, maxV)
			box.Text = formatV(parsed)
			paint(parsed)
			onCommit(parsed)
		else
			box.Text = formatV(getter())
			paint(getter())
		end
	end))

	makeStep(-46, "-", -1)
	makeStep(-26, "+", 1)

	local sliding = false
	local slideInputType: Enum.UserInputType? = nil
	local slideTouch: InputObject? = nil
	local slideConn: RBXScriptConnection? = nil
	local slideValue = getter()

	local function applyAt(px: number)
		local w = math.max(1, hit.AbsoluteSize.X)
		local t = math.clamp((px - hit.AbsolutePosition.X) / w, 0, 1)
		slideValue = math.clamp(math.floor(minV + t * (maxV - minV) + 0.5), minV, maxV)
		box.Text = formatV(slideValue)
		paint(slideValue)
	end

	local function stopSlide()
		if not sliding then
			return
		end
		sliding = false
		slideInputType = nil
		slideTouch = nil
		if slideConn then
			slideConn:Disconnect()
			slideConn = nil
		end
		onCommit(slideValue)
	end

	track(hit.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		sliding = true
		slideInputType = input.UserInputType
		slideTouch = (input.UserInputType == Enum.UserInputType.Touch) and input or nil
		applyAt(input.Position.X)
		if not slideConn then
			slideConn = UserInputService.InputChanged:Connect(function(changed)
				if not sliding then
					return
				end
				if slideInputType == Enum.UserInputType.MouseButton1 then
					if changed.UserInputType ~= Enum.UserInputType.MouseMovement then
						return
					end
				elseif slideInputType == Enum.UserInputType.Touch then
					if changed ~= slideTouch then
						return
					end
				else
					return
				end
				applyAt(changed.Position.X)
			end)
		end
	end))

	track(UserInputService.InputEnded:Connect(function(input)
		if not sliding then
			return
		end
		if input.UserInputType == Enum.UserInputType.MouseButton1 and slideInputType == Enum.UserInputType.MouseButton1 then
			stopSlide()
		elseif input.UserInputType == Enum.UserInputType.Touch and input == slideTouch then
			stopSlide()
		end
	end))

	track(row.Destroying:Connect(function()
		if slideConn then
			slideConn:Disconnect()
			slideConn = nil
		end
	end))

	return box
end

local function makeSpeedBox(parentCard: Instance, order: number, getter: () -> number, onCommit: (number) -> ()): TextBox
	return makeSliderControl(parentCard, order, "Tween Speed", string.format("%d-%d range | >%d may flag", TWEEN_MIN_SPEED, TWEEN_MAX_SPEED, TWEEN_WARN_SPEED), TWEEN_MIN_SPEED, TWEEN_MAX_SPEED, getter, onCommit, formatTweenSpeed, parseTweenSpeed)
end

-- Move Mode selector styled like the Ores dropdown header (label left, value pill
-- + chevron right) with an expanding option list underneath. Stored on Timers to
-- avoid adding another top-level local.
Timers.makeModeDropdown = function(parent: Instance, order: number, labelText: string, getIndex: () -> number, setIndex: (number) -> (), onChanged: () -> ())
	local container = Instance.new("Frame")
	container.LayoutOrder = order
	container.Size = UDim2.new(1, 0, 0, 44)
	container.AutomaticSize = Enum.AutomaticSize.Y
	container.BackgroundTransparency = 1
	container.Parent = parent
	local contLayout = Instance.new("UIListLayout")
	contLayout.Padding = UDim.new(0, 6)
	contLayout.SortOrder = Enum.SortOrder.LayoutOrder
	contLayout.Parent = container

	local headerBtn = Instance.new("TextButton")
	headerBtn.LayoutOrder = 1
	headerBtn.Size = UDim2.new(1, 0, 0, 44)
	headerBtn.BackgroundColor3 = COLORS.Card
	headerBtn.BorderSizePixel = 0
	headerBtn.Text = ""
	headerBtn.AutoButtonColor = true
	headerBtn.Parent = container
	addCorner(headerBtn, 8)
	local headerStroke = addStroke(headerBtn, COLORS.Stroke, 1)
	headerStroke.Transparency = 0.45

	local headerTitle = Instance.new("TextLabel")
	headerTitle.Size = UDim2.new(0.42, -16, 1, 0)
	headerTitle.Position = UDim2.fromOffset(12, 0)
	headerTitle.BackgroundTransparency = 1
	headerTitle.Font = Enum.Font.GothamSemibold
	headerTitle.Text = labelText
	headerTitle.TextSize = 12
	headerTitle.TextColor3 = COLORS.Text
	headerTitle.TextXAlignment = Enum.TextXAlignment.Left
	headerTitle.TextYAlignment = Enum.TextYAlignment.Center
	headerTitle.TextTruncate = Enum.TextTruncate.AtEnd
	headerTitle.Parent = headerBtn

	local selBox = Instance.new("Frame")
	selBox.Size = UDim2.new(0.58, -14, 0, 30)
	selBox.Position = UDim2.new(0.42, 4, 0.5, -15)
	selBox.BackgroundColor3 = COLORS.Input
	selBox.BorderSizePixel = 0
	selBox.Parent = headerBtn
	addCorner(selBox, 6)
	addStroke(selBox, COLORS.Stroke, 1).Transparency = 0.3

	local headerText = Instance.new("TextLabel")
	headerText.Size = UDim2.new(1, -30, 1, 0)
	headerText.Position = UDim2.fromOffset(8, 0)
	headerText.BackgroundTransparency = 1
	headerText.Font = Enum.Font.GothamSemibold
	headerText.TextSize = 11
	headerText.TextColor3 = COLORS.Text
	headerText.TextXAlignment = Enum.TextXAlignment.Left
	headerText.TextYAlignment = Enum.TextYAlignment.Center
	headerText.TextTruncate = Enum.TextTruncate.AtEnd
	headerText.Parent = selBox

	local chevron = Instance.new("TextLabel")
	chevron.Size = UDim2.fromOffset(20, 30)
	chevron.Position = UDim2.new(1, -24, 0, 0)
	chevron.BackgroundTransparency = 1
	chevron.Font = Enum.Font.GothamBold
	chevron.TextSize = 11
	chevron.TextColor3 = COLORS.Muted
	chevron.TextXAlignment = Enum.TextXAlignment.Center
	chevron.TextYAlignment = Enum.TextYAlignment.Center
	chevron.Text = "v"
	chevron.Parent = selBox

	local panel = Instance.new("Frame")
	panel.LayoutOrder = 2
	panel.Size = UDim2.new(1, 0, 0, 0)
	panel.AutomaticSize = Enum.AutomaticSize.Y
	panel.BackgroundColor3 = COLORS.Bg
	panel.BorderSizePixel = 0
	panel.Visible = false
	panel.Parent = container
	addCorner(panel, 8)
	addStroke(panel, COLORS.Stroke, 1).Transparency = 0.35

	local panelPad = Instance.new("UIPadding")
	panelPad.PaddingTop = UDim.new(0, 6)
	panelPad.PaddingBottom = UDim.new(0, 6)
	panelPad.PaddingLeft = UDim.new(0, 6)
	panelPad.PaddingRight = UDim.new(0, 6)
	panelPad.Parent = panel

	local panelLayout = Instance.new("UIListLayout")
	panelLayout.Padding = UDim.new(0, 4)
	panelLayout.SortOrder = Enum.SortOrder.LayoutOrder
	panelLayout.Parent = panel

	local isOpen = false
	local rows: { { Btn: TextButton, Bar: Frame } } = {}

	local function updateVisuals()
		headerText.Text = MOVE_MODES[getIndex()] or "Walk"
		headerStroke.Color = isOpen and COLORS.Accent or COLORS.Stroke
		chevron.Text = isOpen and "^" or "v"
		for i, row in ipairs(rows) do
			local selected = (i == getIndex())
			row.Bar.Visible = selected
			row.Btn.BackgroundColor3 = selected and COLORS.RowSelected or COLORS.Card
			row.Btn.BackgroundTransparency = selected and 0 or 1
		end
	end

	for i, modeName in ipairs(MOVE_MODES) do
		local btn = Instance.new("TextButton")
		btn.LayoutOrder = i
		btn.Size = UDim2.new(1, -4, 0, 30)
		btn.BackgroundColor3 = COLORS.Card
		btn.BorderSizePixel = 0
		btn.Text = ""
		btn.AutoButtonColor = false
		btn.Parent = panel
		addCorner(btn, 6)

		local bar = Instance.new("Frame")
		bar.Size = UDim2.fromOffset(3, 16)
		bar.Position = UDim2.new(0, 6, 0.5, -8)
		bar.BackgroundColor3 = COLORS.Accent
		bar.BorderSizePixel = 0
		bar.Visible = false
		bar.Parent = btn
		addCorner(bar, 2)

		local lbl = Instance.new("TextLabel")
		lbl.BackgroundTransparency = 1
		lbl.Position = UDim2.fromOffset(18, 0)
		lbl.Size = UDim2.new(1, -26, 1, 0)
		lbl.Font = Enum.Font.GothamSemibold
		lbl.Text = modeName
		lbl.TextSize = 11
		lbl.TextColor3 = COLORS.Text
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextYAlignment = Enum.TextYAlignment.Center
		lbl.TextTruncate = Enum.TextTruncate.AtEnd
		lbl.Parent = btn

		track(btn.Activated:Connect(function()
			setIndex(i)
			isOpen = false
			panel.Visible = false
			updateVisuals()
			onChanged()
		end))
		rows[i] = { Btn = btn, Bar = bar }
	end

	track(headerBtn.Activated:Connect(function()
		isOpen = not isOpen
		panel.Visible = isOpen
		updateVisuals()
	end))

	updateVisuals()
	return { Refresh = updateVisuals }
end

-- 2. Auto Farm Page
local farmMoveBtn, farmSpeedBox, enemyDropdown
do
	local farmControlCard = makeCard(farmPage, 1, "Combat Farm")
	switches.farm = makeToggleRow(farmControlCard, 1, "Enable Auto Farm", function()
		setAutoFarm(not autoFarm)
	end)
	farmMoveBtn = Timers.makeModeDropdown(farmControlCard, 2, "Move Mode", function()
		return farmMoveModeIndex
	end, function(i)
		farmMoveModeIndex = i
	end, function()
		refreshButtons()
		saveConfig(false)
	end)
	farmSpeedBox = makeSpeedBox(farmControlCard, 3, function()
		return farmTweenSpeed
	end, function(spd)
		farmTweenSpeed = spd
		saveConfig(false)
		refreshButtons()
	end)
	switches.farmSpeedHint = farmControlCard:FindFirstChild("SpeedHint")
	switches.skills = makeToggleRow(farmControlCard, 5, "Auto Skills (Z / X / C / V)", function()
		autoSkills = not autoSkills
		refreshButtons()
		saveConfig(false)
	end)

	local enemyCard = makeCard(farmPage, 2, "Target Enemies (Multi-Select)")
	enemyDropdown = makeSearchDropdown(enemyCard, 1, "Targets", "Any (Nearest)", selectedEnemies, function()
		-- New selection = fresh even split: stale per-mob tallies would make the
		-- farm grind one mob for a long run before the counts levelled out.
		table.clear(enemyKillCount)
		if autoFarm then
			bindTargetHp(nil)
		end
		updateStatsUI()
	end)
end
rebuildEnemyDropdown = function()
	local items = {}
	for _, entry in ipairs(enemyTypes) do
		table.insert(items, {
			Key = entry.Name,
			Label = string.format("%s (Lv.%d)%s", entry.Name, entry.Level, entry.Boss and " [Boss]" or ""),
		})
	end
	enemyDropdown.Rebuild(items)
end

-- 3. Auto Mine Page
local mineMoveBtn, mineSpeedBox, oreDropdown
do
	local mineControlCard = makeCard(minePage, 1, "Mining Farm")
	switches.mine = makeToggleRow(mineControlCard, 1, "Enable Auto Mine", function()
		setAutoMine(not autoMine)
	end)
	mineMoveBtn = Timers.makeModeDropdown(mineControlCard, 2, "Move Mode", function()
		return mineMoveModeIndex
	end, function(i)
		mineMoveModeIndex = i
	end, function()
		refreshButtons()
		saveConfig(false)
	end)
	mineSpeedBox = makeSpeedBox(mineControlCard, 3, function()
		return mineTweenSpeed
	end, function(spd)
		mineTweenSpeed = spd
		saveConfig(false)
		refreshButtons()
	end)
	switches.mineSpeedHint = mineControlCard:FindFirstChild("SpeedHint")

	local oreCard = makeCard(minePage, 2, "Target Ores (Multi-Select)")
	oreDropdown = makeSearchDropdown(oreCard, 1, "Ores", "Any (Mineable)", selectedOres, function()
		Timers.actionStatus = ""
		updateStatsUI()
	end)
	local oreItems = {}
	for _, o in ipairs(oreTypes) do
		table.insert(oreItems, {
			Key = o.Name,
			Label = string.format("%s (Pwr %d)", o.Name, o.MinPower),
		})
	end
	oreDropdown.Rebuild(oreItems)
end

-- 4. Potions Page
local hpPctBox, spPctBox
do
	-- Slider-row threshold input: drag/click the red track, use -/+ steps, or type any % (0-100).
	local function makeThresholdBox(parentCard: Instance, order: number, labelPrefix: string, getter: () -> number, onCommit: (number) -> ()): TextBox
		return makeSliderControl(parentCard, order, labelPrefix, "0-100% trigger point", 0, 100, getter, onCommit, formatThresholdPct, parseThresholdPct)
	end

	local hpCard = makeCard(potPage, 1, "HP Potions - Auto trigger at %")
	switches.hpPot = makeToggleRow(hpCard, 1, "Auto Drink HP Potion", function()
		autoHpPot = not autoHpPot
		refreshButtons()
		saveConfig(false)
		if autoHpPot then
			checkHpPotion()
		end
	end)
	hpPctBox = makeThresholdBox(hpCard, 2, "HP Threshold", function()
		return hpThresholdPct
	end, function(pct)
		hpThresholdPct = pct
		saveConfig(false)
		if autoHpPot then
			checkHpPotion()
		end
	end)

	local spCard = makeCard(potPage, 2, "SP Potions - Auto trigger at %")
	switches.spPot = makeToggleRow(spCard, 1, "Auto Drink SP Potion", function()
		autoSpPot = not autoSpPot
		refreshButtons()
		saveConfig(false)
		if autoSpPot then
			checkSpPotion()
		end
	end)
	spPctBox = makeThresholdBox(spCard, 2, "SP Threshold", function()
		return spThresholdPct
	end, function(pct)
		spThresholdPct = pct
		saveConfig(false)
		if autoSpPot then
			checkSpPotion()
		end
	end)
end

-- 5. Auto Craft Page
local craftCatDropdown
do
	local craftCard = makeCard(craftPage, 1, "Forge")
	switches.craft = makeToggleRow(craftCard, 1, "Enable Auto Craft Best", function()
		autoCraftBest = not autoCraftBest
		refreshButtons()
		saveConfig(false)
		if autoCraftBest then
			CraftSys.schedule()
		end
	end)

	local catCard = makeCard(craftPage, 2, "Craft Categories (Multi-Select)")
	craftCatDropdown = makeSearchDropdown(catCard, 1, "Categories", "All (Best Affordable)", selectedCraftCats, function()
		saveConfig(false)
		if autoCraftBest then
			CraftSys.schedule()
		end
	end)
	local catItems = {}
	local seenCat: { [string]: boolean } = {}
	if GameConfig.Crafting and type(GameConfig.Crafting.Recipes) == "table" then
		for _, recipe in ipairs(GameConfig.Crafting.Recipes) do
			local cat = CraftSys.getRecipeCategory(recipe)
			if cat and not seenCat[cat] then
				seenCat[cat] = true
				table.insert(catItems, { Key = cat, Label = cat })
			end
		end
	end
	table.sort(catItems, function(a, b)
		return a.Key < b.Key
	end)
	craftCatDropdown.Rebuild(catItems)
end

-- 6. Others Page
do
	local otherMovementCard = makeCard(otherPage, 1, "Movement & Respawn")
	switches.otherRespawn = makeToggleRow(otherMovementCard, 1, "Auto Respawn (Brambleford)", function()
		autoRespawnTown = not autoRespawnTown
		refreshButtons()
		saveConfig(false)
		if autoRespawnTown then
			tryRespawnToTown()
		end
	end)
	switches.otherSprint = makeToggleRow(otherMovementCard, 2, "Auto Sprint", function()
		autoSprint = not autoSprint
		refreshButtons()
		saveConfig(false)
		if autoSprint then
			ensureSprint()
		end
	end)

	local otherGearCard = makeCard(otherPage, 2, "Equipment & Title")
	switches.equipBest = makeToggleRow(otherGearCard, 1, "Auto Equip Best Equipment", function()
		autoEquipBestGear = not autoEquipBestGear
		refreshButtons()
		saveConfig(false)
		if autoEquipBestGear then
			scheduleEquipBestGear()
		end
	end)
	switches.equipTitle = makeToggleRow(otherGearCard, 2, "Auto Equip Best Title", function()
		autoEquipBestTitle = not autoEquipBestTitle
		refreshButtons()
		saveConfig(false)
		if autoEquipBestTitle then
			scheduleEquipBestTitle()
		end
	end)

	local otherGiftsCard = makeCard(otherPage, 3, "Welcome & Monthly Gifts")
	switches.claimGifts = makeToggleRow(otherGiftsCard, 1, "Auto Claim Welcome & Monthly Gifts", function()
		autoClaimGifts = not autoClaimGifts
		refreshButtons()
		saveConfig(false)
		if autoClaimGifts then
			tryClaimLoginGifts()
		end
	end)

end

-- 6. Settings Page
do
	local safetyCard = makeCard(settingsPage, 1, "Protection & Reconnect")
	switches.antiAfk = makeToggleRow(safetyCard, 1, "Anti-AFK / Anti-Kick", function()
		antiAfkEnabled = not antiAfkEnabled
		refreshButtons()
		saveConfig(false)
	end)
	switches.reconnect = makeToggleRow(safetyCard, 2, "Auto Reconnect", function()
		autoReconnectEnabled = not autoReconnectEnabled
		refreshButtons()
		saveConfig(false)
		applyAutoRunQueue()
	end)
	switches.autoRun = makeToggleRow(safetyCard, 3, "Auto Run Script", function()
		autoRunEnabled = not autoRunEnabled
		refreshButtons()
		saveConfig(false)
		applyAutoRunQueue()
	end)

	local profileCard = makeCard(settingsPage, 2, "Configs")
	Timers.PF = {
		file = "fker_runegard_profiles.json",
		ui = { rows = {} },
	}
	Timers.PF.read = function()
		local out = {}
		if type(isfile) == "function" and type(readfile) == "function" then
			local okEx, exists = pcall(isfile, Timers.PF.file)
			if okEx and exists then
				local okR, raw = pcall(readfile, Timers.PF.file)
				if okR and type(raw) == "string" and raw ~= "" then
					local okD, data = pcall(HttpService.JSONDecode, HttpService, raw)
					if okD and type(data) == "table" then
						out = data
					end
				end
			end
		end
		return out
	end
	Timers.profiles = Timers.PF.read()

	Timers.PF.write = function()
		if type(writefile) ~= "function" then
			return
		end
		local ok, json = pcall(HttpService.JSONEncode, HttpService, Timers.profiles)
		if ok and type(json) == "string" then
			pcall(writefile, Timers.PF.file, json)
		end
	end

	Timers.PF.cleanName = function(raw: any): string
		if type(raw) ~= "string" then
			return ""
		end
		local s = raw:gsub("[\r\n\t]", " "):gsub("^%s+", ""):gsub("%s+$", "")
		if #s > 28 then
			s = string.sub(s, 1, 28):gsub("%s+$", "")
		end
		return s
	end

	Timers.PF.names = function(): { string }
		local list: { string } = {}
		for name in pairs(Timers.profiles) do
			if type(name) == "string" and name ~= "" then
				list[#list + 1] = name
			end
		end
		table.sort(list, function(a, b)
			return string.lower(a) < string.lower(b)
		end)
		return list
	end

	Timers.PF.exists = function(name: string): boolean
		if type(name) ~= "string" or name == "" then
			return false
		end
		return Timers.profiles[name] ~= nil
	end

	if type(Timers.profileSelected) ~= "string" then
		Timers.profileSelected = ""
	end
	if Timers.profileSelected ~= "" and not Timers.PF.exists(Timers.profileSelected) then
		Timers.profileSelected = ""
	end

	Timers.PF.copySet = function(src)
		local dst = {}
		if type(src) == "table" then
			for k, v in pairs(src) do
				if v then
					dst[k] = true
				end
			end
		end
		return dst
	end

	-- Mutate selection tables in place: dropdowns hold references to these tables,
	-- so reassigning them on profile load left the UI showing a stale selection.
	Timers.PF.copyInto = function(dst, src)
		table.clear(dst)
		if type(src) == "table" then
			for k, v in pairs(src) do
				if v then
					dst[k] = true
				end
			end
		end
		return dst
	end

	Timers.PF.capture = function()
		return {
			autoFarm = autoFarm,
			autoMine = autoMine,
			autoSkills = autoSkills,
			autoHpPot = autoHpPot,
			autoSpPot = autoSpPot,
			hpThresholdPct = hpThresholdPct,
			spThresholdPct = spThresholdPct,
			farmMoveModeIndex = farmMoveModeIndex,
			mineMoveModeIndex = mineMoveModeIndex,
			farmTweenSpeed = farmTweenSpeed,
			mineTweenSpeed = mineTweenSpeed,
			selectedEnemies = Timers.PF.copySet(selectedEnemies),
			selectedOres = Timers.PF.copySet(selectedOres),
			selectedCraftCats = Timers.PF.copySet(selectedCraftCats),
			autoCraftBest = autoCraftBest,
			autoEquipBestGear = autoEquipBestGear,
			autoEquipBestTitle = autoEquipBestTitle,
			autoSprint = autoSprint,
			autoRespawnTown = autoRespawnTown,
		}
	end

	Timers.PF.apply = function(name: string, raw: any)
		if type(raw) ~= "table" then
			setActionStatus("Current Action: No saved config - " .. tostring(name ~= "" and name or "None"))
			return
		end
		local p = raw
		if autoFarm and p.autoFarm ~= true then
			setAutoFarm(false)
		end
		if autoMine and p.autoMine ~= true then
			setAutoMine(false)
		end
		if type(p.autoSkills) == "boolean" then autoSkills = p.autoSkills end
		if type(p.autoHpPot) == "boolean" then autoHpPot = p.autoHpPot end
		if type(p.autoSpPot) == "boolean" then autoSpPot = p.autoSpPot end
		if type(p.hpThresholdPct) == "number" then hpThresholdPct = clampThresholdPct(p.hpThresholdPct) end
		if type(p.spThresholdPct) == "number" then spThresholdPct = clampThresholdPct(p.spThresholdPct) end
		if type(p.farmMoveModeIndex) == "number" and MOVE_MODES[p.farmMoveModeIndex] then farmMoveModeIndex = p.farmMoveModeIndex end
		if type(p.mineMoveModeIndex) == "number" and MOVE_MODES[p.mineMoveModeIndex] then mineMoveModeIndex = p.mineMoveModeIndex end
		if type(p.farmTweenSpeed) == "number" then farmTweenSpeed = clampTweenSpeed(p.farmTweenSpeed) end
		if type(p.mineTweenSpeed) == "number" then mineTweenSpeed = clampTweenSpeed(p.mineTweenSpeed) end
		Timers.PF.copyInto(selectedEnemies, p.selectedEnemies)
		Timers.PF.copyInto(selectedOres, p.selectedOres)
		Timers.PF.copyInto(selectedCraftCats, p.selectedCraftCats)
		if type(p.autoCraftBest) == "boolean" then autoCraftBest = p.autoCraftBest end
		if type(p.autoEquipBestGear) == "boolean" then autoEquipBestGear = p.autoEquipBestGear end
		if type(p.autoEquipBestTitle) == "boolean" then autoEquipBestTitle = p.autoEquipBestTitle end
		if type(p.autoSprint) == "boolean" then autoSprint = p.autoSprint end
		if type(p.autoRespawnTown) == "boolean" then autoRespawnTown = p.autoRespawnTown end
		Timers.profileSelected = name
		if p.autoMine == true then
			setAutoMine(true)
		elseif p.autoFarm == true then
			setAutoFarm(true)
		end
		refreshButtons()
		saveConfig(false)
		if autoCraftBest then
			CraftSys.schedule()
		end
		if autoEquipBestGear then
			scheduleEquipBestGear()
		end
		if autoEquipBestTitle then
			scheduleEquipBestTitle()
		end
		setActionStatus("Current Action: Config loaded - " .. name)
	end

	local ui = Timers.PF.ui

	local nameRow = Instance.new("Frame")
	nameRow.LayoutOrder = 1
	nameRow.Size = UDim2.new(1, 0, 0, 36)
	nameRow.BackgroundColor3 = COLORS.Control
	nameRow.BorderSizePixel = 0
	nameRow.Parent = profileCard
	addCorner(nameRow, 6)
	addStroke(nameRow, COLORS.Stroke, 1)
	local nameLbl = Instance.new("TextLabel")
	nameLbl.Size = UDim2.new(1, -214, 1, 0)
	nameLbl.Position = UDim2.fromOffset(10, 0)
	nameLbl.BackgroundTransparency = 1
	nameLbl.Font = Enum.Font.GothamSemibold
	nameLbl.Text = "Config Name"
	nameLbl.TextSize = 11
	nameLbl.TextColor3 = COLORS.Text
	nameLbl.TextXAlignment = Enum.TextXAlignment.Left
	nameLbl.TextYAlignment = Enum.TextYAlignment.Center
	nameLbl.TextTruncate = Enum.TextTruncate.AtEnd
	nameLbl.Parent = nameRow
	local nameBox = Instance.new("TextBox")
	nameBox.Size = UDim2.new(0, 194, 0, 26)
	nameBox.Position = UDim2.new(1, -200, 0.5, -13)
	nameBox.BackgroundColor3 = COLORS.Bg
	nameBox.BorderSizePixel = 0
	nameBox.Font = Enum.Font.GothamSemibold
	nameBox.PlaceholderText = "Config name"
	nameBox.PlaceholderColor3 = COLORS.Muted
	nameBox.Text = Timers.profileSelected
	nameBox.TextSize = 11
	nameBox.TextColor3 = COLORS.Text
	nameBox.ClearTextOnFocus = false
	nameBox.TextXAlignment = Enum.TextXAlignment.Center
	nameBox.TextYAlignment = Enum.TextYAlignment.Center
	nameBox.Parent = nameRow
	addCorner(nameBox, 5)
	addStroke(nameBox, COLORS.Stroke, 1)
	ui.nameBox = nameBox

	local dd = Instance.new("Frame")
	dd.LayoutOrder = 2
	dd.Size = UDim2.new(1, 0, 0, 0)
	dd.AutomaticSize = Enum.AutomaticSize.Y
	dd.BackgroundTransparency = 1
	dd.Parent = profileCard
	local ddLayout = Instance.new("UIListLayout")
	ddLayout.Padding = UDim.new(0, 4)
	ddLayout.SortOrder = Enum.SortOrder.LayoutOrder
	ddLayout.Parent = dd
	local header = Instance.new("TextButton")
	header.LayoutOrder = 1
	header.Size = UDim2.new(1, 0, 0, 34)
	header.BackgroundColor3 = COLORS.Control
	header.BorderSizePixel = 0
	header.Text = ""
	header.AutoButtonColor = true
	header.Parent = dd
	addCorner(header, 6)
	local headerStroke = addStroke(header, COLORS.Stroke, 1.2)
	local headerText = Instance.new("TextLabel")
	headerText.Size = UDim2.new(1, -34, 1, 0)
	headerText.Position = UDim2.fromOffset(10, 0)
	headerText.BackgroundTransparency = 1
	headerText.Font = Enum.Font.GothamSemibold
	headerText.TextSize = 11
	headerText.TextColor3 = COLORS.Text
	headerText.TextXAlignment = Enum.TextXAlignment.Left
	headerText.TextYAlignment = Enum.TextYAlignment.Center
	headerText.TextTruncate = Enum.TextTruncate.AtEnd
	headerText.Parent = header
	local chevron = Instance.new("TextLabel")
	chevron.Size = UDim2.fromOffset(20, 34)
	chevron.Position = UDim2.new(1, -24, 0, 0)
	chevron.BackgroundTransparency = 1
	chevron.Font = Enum.Font.GothamBold
	chevron.TextSize = 11
	chevron.TextColor3 = COLORS.Text
	chevron.Text = "v"
	chevron.Parent = header
	local panel = Instance.new("Frame")
	panel.LayoutOrder = 2
	panel.Size = UDim2.new(1, 0, 0, 0)
	panel.AutomaticSize = Enum.AutomaticSize.Y
	panel.BackgroundColor3 = COLORS.Control
	panel.BorderSizePixel = 0
	panel.Visible = false
	panel.Parent = dd
	addCorner(panel, 6)
	addStroke(panel, COLORS.Stroke, 1)
	local panelPad = Instance.new("UIPadding")
	panelPad.PaddingTop = UDim.new(0, 6)
	panelPad.PaddingBottom = UDim.new(0, 6)
	panelPad.PaddingLeft = UDim.new(0, 6)
	panelPad.PaddingRight = UDim.new(0, 6)
	panelPad.Parent = panel
	local scroll = Instance.new("ScrollingFrame")
	scroll.Size = UDim2.new(1, 0, 0, 0)
	scroll.BackgroundTransparency = 1
	scroll.BorderSizePixel = 0
	scroll.ScrollBarThickness = 4
	scroll.ScrollBarImageColor3 = COLORS.Accent
	scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
	scroll.CanvasSize = UDim2.new(0, 0, 0, 0)
	scroll.Parent = panel
	local scrollLayout = Instance.new("UIListLayout")
	scrollLayout.Padding = UDim.new(0, 2)
	scrollLayout.SortOrder = Enum.SortOrder.LayoutOrder
	scrollLayout.Parent = scroll
	ui.header = header
	ui.headerStroke = headerStroke
	ui.headerText = headerText
	ui.chevron = chevron
	ui.panel = panel
	ui.scroll = scroll

	Timers.PF.refreshHeader = function()
		ui.headerText.Text = Timers.profileSelected ~= "" and Timers.profileSelected or "None"
	end

	Timers.PF.setDropdown = function(open: boolean)
		ui.panel.Visible = open
		ui.chevron.Text = open and "^" or "v"
		ui.headerStroke.Color = open and COLORS.Accent or COLORS.Stroke
		if open then
			Timers.PF.rebuildRows()
		end
	end

	Timers.PF.rebuildRows = function()
		for i = #ui.rows, 1, -1 do
			ui.rows[i]:Destroy()
			ui.rows[i] = nil
		end
		local names = Timers.PF.names()
		local total = #names + 1
		ui.scroll.Size = UDim2.new(1, 0, 0, math.clamp(total * 26, 24, 132))
		for i = 0, #names do
			local name = names[i]
			local rowName = name or "None"
			local selected = (name == nil and Timers.profileSelected == "") or (name ~= nil and Timers.profileSelected == name)
			local btn = Instance.new("TextButton")
			btn.LayoutOrder = i + 1
			btn.Size = UDim2.new(1, -4, 0, 24)
			btn.BackgroundColor3 = COLORS.RowSelected
			btn.BackgroundTransparency = selected and 0 or 1
			btn.BorderSizePixel = 0
			btn.Font = Enum.Font.GothamSemibold
			btn.Text = rowName
			btn.TextSize = 11
			btn.TextColor3 = COLORS.Text
			btn.TextXAlignment = Enum.TextXAlignment.Left
			btn.TextYAlignment = Enum.TextYAlignment.Center
			btn.TextTruncate = Enum.TextTruncate.AtEnd
			btn.AutoButtonColor = false
			btn.Parent = ui.scroll
			addCorner(btn, 5)
			local pad = Instance.new("UIPadding")
			pad.PaddingLeft = UDim.new(0, 8)
			pad.PaddingRight = UDim.new(0, 8)
			pad.Parent = btn
			track(btn.Activated:Connect(function()
				Timers.profileSelected = name or ""
				ui.nameBox.Text = name or ""
				Timers.PF.setDropdown(false)
				Timers.PF.refreshHeader()
				Timers.PF.rebuildRows()
				refreshButtons()
				saveConfig(false)
			end))
			ui.rows[i + 1] = btn
		end
		Timers.PF.refreshHeader()
	end

	track(header.Activated:Connect(function()
		Timers.PF.setDropdown(not ui.panel.Visible)
	end))

	track(nameBox.FocusLost:Connect(function()
		local typed = Timers.PF.cleanName(nameBox.Text)
		if typed == "" then
			typed = Timers.profileSelected
		end
		nameBox.Text = typed
		if Timers.PF.exists(typed) then
			Timers.profileSelected = typed
			Timers.PF.rebuildRows()
			refreshButtons()
			saveConfig(false)
		end
	end))

	Timers.PF.addBtn = function(order: number, title: string, sub: string?, onClick: () -> ())
		local btn = Instance.new("TextButton")
		btn.LayoutOrder = order
		btn.Size = UDim2.new(1, 0, 0, sub and 44 or 34)
		btn.BackgroundColor3 = COLORS.Control
		btn.BorderSizePixel = 0
		btn.Text = ""
		btn.AutoButtonColor = true
		btn.Parent = profileCard
		addCorner(btn, 6)
		addStroke(btn, COLORS.Stroke, 1)
		local t = Instance.new("TextLabel")
		t.BackgroundTransparency = 1
		t.Font = Enum.Font.GothamSemibold
		t.Text = title
		t.TextSize = 12
		t.TextColor3 = COLORS.Text
		t.TextXAlignment = Enum.TextXAlignment.Left
		t.TextYAlignment = Enum.TextYAlignment.Center
		t.TextTruncate = Enum.TextTruncate.AtEnd
		t.Parent = btn
		if sub then
			t.Size = UDim2.new(1, -20, 0, 18)
			t.Position = UDim2.fromOffset(10, 4)
			local s = Instance.new("TextLabel")
			s.BackgroundTransparency = 1
			s.Font = Enum.Font.Gotham
			s.Text = sub
			s.TextSize = 10
			s.TextColor3 = COLORS.Muted
			s.TextXAlignment = Enum.TextXAlignment.Left
			s.TextYAlignment = Enum.TextYAlignment.Center
			s.TextTruncate = Enum.TextTruncate.AtEnd
			s.Size = UDim2.new(1, -20, 0, 16)
			s.Position = UDim2.fromOffset(10, 22)
			s.Parent = btn
		else
			t.Size = UDim2.new(1, -20, 1, 0)
			t.Position = UDim2.fromOffset(10, 0)
		end
		track(btn.Activated:Connect(onClick))
		return btn
	end

	Timers.PF.addBtn(3, "Save Config", "Saves current settings", function()
		local name = Timers.PF.cleanName(ui.nameBox.Text)
		if name == "" then
			name = Timers.profileSelected
		end
		if name == "" then
			setActionStatus("Current Action: Enter a config name")
			return
		end
		Timers.profiles[name] = Timers.PF.capture()
		Timers.profileSelected = name
		ui.nameBox.Text = name
		Timers.PF.write()
		saveConfig(true)
		refreshButtons()
		Timers.PF.rebuildRows()
		setActionStatus("Current Action: Config saved - " .. name)
	end)
	Timers.PF.addBtn(4, "Load Config", "Loads saved settings", function()
		local name = Timers.PF.cleanName(ui.nameBox.Text)
		if name == "" then
			name = Timers.profileSelected
		end
		if name == "" or not Timers.PF.exists(name) then
			setActionStatus("Current Action: No saved config - " .. tostring(name ~= "" and name or "None"))
			return
		end
		Timers.profileSelected = name
		ui.nameBox.Text = name
		Timers.PF.apply(name, Timers.profiles[name])
		Timers.PF.rebuildRows()
	end)
	Timers.PF.addBtn(5, "Delete Config", "Removes selected config", function()
		local name = Timers.PF.cleanName(ui.nameBox.Text)
		if name == "" then
			name = Timers.profileSelected
		end
		if name ~= "" and Timers.profiles[name] ~= nil then
			Timers.profiles[name] = nil
			Timers.PF.write()
			if Timers.profileSelected == name then
				Timers.profileSelected = ""
			end
			ui.nameBox.Text = Timers.profileSelected
			Timers.PF.rebuildRows()
			refreshButtons()
			saveConfig(false)
			setActionStatus("Current Action: Deleted config - " .. name)
		else
			setActionStatus("Current Action: No saved config - " .. tostring(name ~= "" and name or "None"))
		end
	end)
	Timers.PF.addBtn(6, "Refresh Configs", nil, function()
		Timers.profiles = Timers.PF.read()
		if Timers.profileSelected ~= "" and not Timers.PF.exists(Timers.profileSelected) then
			Timers.profileSelected = ""
		end
		ui.nameBox.Text = Timers.profileSelected
		Timers.PF.rebuildRows()
		refreshButtons()
		setActionStatus("Current Action: Configs refreshed")
	end)
	Timers.PF.addBtn(7, "Export Config", "Copies config code to clipboard", function()
		local name = Timers.PF.cleanName(ui.nameBox.Text)
		if name == "" then
			name = Timers.profileSelected
		end
		local data = Timers.profiles[name]
		if type(data) ~= "table" then
			data = Timers.PF.capture()
		end
		local ok, json = pcall(HttpService.JSONEncode, HttpService, data)
		if ok and type(json) == "string" and type(setclipboard) == "function" then
			local okc = pcall(setclipboard, json)
			setActionStatus(okc and ("Current Action: Exported config - " .. name) or "Current Action: Clipboard unavailable")
		else
			setActionStatus("Current Action: Clipboard unavailable")
		end
	end)

	local importBox = Instance.new("TextBox")
	importBox.LayoutOrder = 8
	importBox.Size = UDim2.new(1, 0, 0, 32)
	importBox.BackgroundColor3 = COLORS.Input
	importBox.BorderSizePixel = 0
	importBox.Font = Enum.Font.Gotham
	importBox.PlaceholderText = "Paste exported config JSON here..."
	importBox.PlaceholderColor3 = COLORS.Muted
	importBox.Text = ""
	importBox.TextSize = 11
	importBox.TextColor3 = COLORS.Text
	importBox.ClearTextOnFocus = false
	importBox.TextXAlignment = Enum.TextXAlignment.Left
	importBox.TextYAlignment = Enum.TextYAlignment.Center
	importBox.Parent = profileCard
	addCorner(importBox, 6)
	addStroke(importBox, COLORS.Stroke, 1)
	local importPad = Instance.new("UIPadding")
	importPad.PaddingLeft = UDim.new(0, 8)
	importPad.PaddingRight = UDim.new(0, 8)
	importPad.Parent = importBox

	Timers.PF.addBtn(9, "Import Config", "Loads pasted config code as a new config", function()
		local text = string.gsub(tostring(importBox.Text or ""), "^%s+", "")
		text = string.gsub(text, "%s+$", "")
		if text == "" then
			setActionStatus("Current Action: Paste config JSON first")
			return
		end
		local okD, data = pcall(HttpService.JSONDecode, HttpService, text)
		if not okD or type(data) ~= "table" then
			setActionStatus("Current Action: Invalid config code")
			return
		end
		local name = Timers.PF.cleanName(ui.nameBox.Text)
		if name == "" then
			name = Timers.profileSelected
		end
		if name == "" then
			name = "imported"
		end
		Timers.profiles[name] = data
		Timers.profileSelected = name
		ui.nameBox.Text = name
		importBox.Text = ""
		Timers.PF.write()
		saveConfig(false)
		Timers.PF.apply(name, data)
		Timers.PF.rebuildRows()
		refreshButtons()
		setActionStatus("Current Action: Config imported - " .. name)
	end)

	switches.autoLoadConfig = makeToggleRow(profileCard, 10, "Auto Load Config", function()
		Timers.autoLoadConfig = not Timers.autoLoadConfig
		refreshButtons()
		saveConfig(false)
	end)
	switches.autoSave = makeToggleRow(profileCard, 11, "Auto Save Config", function()
		autoSaveEnabled = not autoSaveEnabled
		refreshButtons()
		saveConfig(true)
	end)

	Timers.PF.rebuildRows()
end

-- Refreshers
refreshButtons = function()
	if unloaded then
		return
	end
	switches.farm(autoFarm)
	switches.mine(autoMine)
	switches.skills(autoSkills)
	switches.otherRespawn(autoRespawnTown)
	switches.otherSprint(autoSprint)
	switches.hpPot(autoHpPot)
	switches.spPot(autoSpPot)
	switches.antiAfk(antiAfkEnabled)
	switches.reconnect(autoReconnectEnabled)
	switches.autoRun(autoRunEnabled)
	switches.equipBest(autoEquipBestGear)
	switches.equipTitle(autoEquipBestTitle)
	switches.craft(autoCraftBest)
	switches.claimGifts(autoClaimGifts)
	switches.autoSave(autoSaveEnabled)
	switches.autoLoadConfig(Timers.autoLoadConfig)
	if Timers.PF then
		Timers.PF.refreshHeader()
		if Timers.PF.rebuildRows then
			Timers.PF.rebuildRows()
		end
		if Timers.PF.ui and Timers.PF.ui.nameBox and not Timers.PF.ui.nameBox:IsFocused() then
			Timers.PF.ui.nameBox.Text = tostring(Timers.profileSelected or "")
		end
	end

	farmMoveBtn.Refresh()
	mineMoveBtn.Refresh()
	if farmSpeedBox then
		-- Tween speed only applies to Tween mode: hide the whole slider card
		-- (title, hint, rail) in Walk mode, not just the numeric box.
		local farmSpeedRow = farmSpeedBox.Parent
		farmSpeedRow.Visible = MOVE_MODES[farmMoveModeIndex] == "Tween"
		if switches.farmSpeedHint then
			switches.farmSpeedHint.Visible = farmSpeedRow.Visible
		end
		if farmSpeedRow.Visible and not farmSpeedBox:IsFocused() then
			farmSpeedBox.Text = formatTweenSpeed(farmTweenSpeed)
		end
	end
	if mineSpeedBox then
		local mineSpeedRow = mineSpeedBox.Parent
		mineSpeedRow.Visible = MOVE_MODES[mineMoveModeIndex] == "Tween"
		if switches.mineSpeedHint then
			switches.mineSpeedHint.Visible = mineSpeedRow.Visible
		end
		if mineSpeedRow.Visible and not mineSpeedBox:IsFocused() then
			mineSpeedBox.Text = formatTweenSpeed(mineTweenSpeed)
		end
	end

	if not hpPctBox:IsFocused() then
		hpPctBox.Text = formatThresholdPct(hpThresholdPct)
	end
	if not spPctBox:IsFocused() then
		spPctBox.Text = formatThresholdPct(spThresholdPct)
	end

	enemyDropdown.Refresh()
	oreDropdown.Refresh()
	craftCatDropdown.Refresh()
end

updateStatsUI = function()
	if unloaded then
		return
	end
	local zone = tostring(LocalPlayer:GetAttribute("Zone") or "?")
	zoneValLbl.Text = zone
	killsValLbl.Text = tostring(killCount)
	minedValLbl.Text = tostring(minedCount)
	if homeSessionStatus then
		local elapsed = math.max(0, os.clock() - (Timers.sessionStartedAt or os.clock()))
		local mins = math.floor(elapsed / 60)
		local secs = math.floor(elapsed % 60)
		local killsDelta = killCount - (Timers.killsAtStart or 0)
		local minedDelta = minedCount - (Timers.minedAtStart or 0)
		local kph = elapsed > 5 and math.floor((killsDelta / elapsed) * 3600 + 0.5) or 0
		local mph = elapsed > 5 and math.floor((minedDelta / elapsed) * 3600 + 0.5) or 0
		homeSessionStatus.Text = string.format("Session: %dm %02ds | Deaths: %d | Kills/hr: %d | Mined/hr: %d", mins, secs, Timers.deathCount or 0, kph, mph)
	end
	if homeMaterialStatus then
		local coinsNow = tonumber(LocalPlayer:GetAttribute("Coins")) or 0
		if Timers.coinsAtStart == nil then
			Timers.coinsAtStart = coinsNow
		end
		local lvl = tonumber(LocalPlayer:GetAttribute("Level")) or 0
		local jlvl = tonumber(LocalPlayer:GetAttribute("JobLevel")) or 0
		homeMaterialStatus.Text = string.format("Lv %d (Job %d) | Runes: %d (%+d) | Cu %d Iron %d Sil %d Au %d", lvl, jlvl, coinsNow, coinsNow - (Timers.coinsAtStart or coinsNow), inventoryItems.CopperOre or 0, inventoryItems.IronOre or 0, inventoryItems.SilverOre or 0, inventoryItems.GoldOre or 0)
	end

	homeFarmStatus.Text = string.format("Auto Farm: %s  (%s)", autoFarm and "ON" or "OFF", summarizeSelection(selectedEnemies, "Any (Nearest)"))
	homeFarmStatus.TextColor3 = autoFarm and COLORS.Green or COLORS.Text

	homeMineStatus.Text = string.format("Auto Mine: %s  (%s)", autoMine and "ON" or "OFF", summarizeSelection(selectedOres, "Any (Mineable)"))
	homeMineStatus.TextColor3 = autoMine and COLORS.Green or COLORS.Text

	if autoMine then
		if LocalPlayer:GetAttribute("Mining") == true then
			homeTargetStatus.Text = "Current Action: Mining ore..."
		else
			local status = Timers.actionStatus
			if type(status) == "string" and (string.find(status, "Waiting", 1, true) or string.find(status, "required", 1, true)) then
				homeTargetStatus.Text = status
			else
				homeTargetStatus.Text = "Current Action: Moving to " .. summarizeSelection(selectedOres, "Any (Mineable)")
			end
		end
	elseif currentTarget and isAliveMonster(currentTarget) then
		local hum = currentTarget:FindFirstChildOfClass("Humanoid") :: Humanoid
		homeTargetStatus.Text = string.format("Current Target: %s (%d/%d HP)", getMonsterDisplayName(currentTarget), math.ceil(hum.Health), math.ceil(hum.MaxHealth))
	elseif autoFarm then
		local status = Timers.actionStatus
		homeTargetStatus.Text = (type(status) == "string" and status ~= "" and status) or "Current Action: Scanning for targets..."
	else
		homeTargetStatus.Text = "Current Action: Idle"
	end
end

	-- Feature Search: the header search icon opens a finder for real controls
	-- (toggles, sliders, dropdowns, actions) across every page, not tabs.
	do
		local featureSearch = Instance.new("Frame")
		featureSearch.Name = "FeatureSearch"
		featureSearch.Size = UDim2.fromScale(1, 1)
		featureSearch.BackgroundColor3 = COLORS.Bg
		featureSearch.BackgroundTransparency = 0.2
		featureSearch.BorderSizePixel = 0
		featureSearch.Visible = false
		featureSearch.ZIndex = 70
		featureSearch.Parent = mainFrame

		local searchBackdrop = Instance.new("TextButton")
		searchBackdrop.Size = UDim2.fromScale(1, 1)
		searchBackdrop.BackgroundTransparency = 1
		searchBackdrop.Text = ""
		searchBackdrop.AutoButtonColor = false
		searchBackdrop.ZIndex = 70
		searchBackdrop.Parent = featureSearch

		local searchPanel = Instance.new("Frame")
		searchPanel.Name = "SearchPanel"
		searchPanel.AnchorPoint = Vector2.new(0.5, 0)
		searchPanel.Position = UDim2.new(0.5, 0, 0, 70)
		searchPanel.Size = UDim2.new(1, -32, 0, 0)
		searchPanel.AutomaticSize = Enum.AutomaticSize.Y
		searchPanel.BackgroundColor3 = COLORS.Panel
		searchPanel.BorderSizePixel = 0
		searchPanel.Active = true
		searchPanel.ZIndex = 71
		searchPanel.Parent = featureSearch
		addCorner(searchPanel, 10)
		addStroke(searchPanel, COLORS.Stroke, 1).Transparency = 0.2
		local searchMax = Instance.new("UISizeConstraint")
		searchMax.MaxSize = Vector2.new(480, 520)
		searchMax.MinSize = Vector2.new(220, 0)
		searchMax.Parent = searchPanel

		local searchPad = Instance.new("UIPadding")
		searchPad.PaddingTop = UDim.new(0, 10)
		searchPad.PaddingBottom = UDim.new(0, 10)
		searchPad.PaddingLeft = UDim.new(0, 10)
		searchPad.PaddingRight = UDim.new(0, 10)
		searchPad.Parent = searchPanel

		local searchLayout = Instance.new("UIListLayout")
		searchLayout.Padding = UDim.new(0, 6)
		searchLayout.SortOrder = Enum.SortOrder.LayoutOrder
		searchLayout.Parent = searchPanel

		local searchInput = Instance.new("TextBox")
		searchInput.LayoutOrder = 1
		searchInput.Size = UDim2.new(1, 0, 0, 38)
		searchInput.BackgroundColor3 = COLORS.Input
		searchInput.BorderSizePixel = 0
		searchInput.Font = Enum.Font.Gotham
		searchInput.PlaceholderText = "Search features... (speed, potion, target, mine)"
		searchInput.PlaceholderColor3 = COLORS.Muted
		searchInput.Text = ""
		searchInput.TextSize = 12
		searchInput.TextColor3 = COLORS.Text
		searchInput.ClearTextOnFocus = false
		searchInput.TextXAlignment = Enum.TextXAlignment.Left
		searchInput.TextYAlignment = Enum.TextYAlignment.Center
		searchInput.ZIndex = 72
		searchInput.Parent = searchPanel
		addCorner(searchInput, 8)
		addStroke(searchInput, COLORS.Accent, 1.2).Transparency = 0.25
		local searchInputPad = Instance.new("UIPadding")
		searchInputPad.PaddingLeft = UDim.new(0, 12)
		searchInputPad.PaddingRight = UDim.new(0, 12)
		searchInputPad.Parent = searchInput

		local searchHint = Instance.new("TextLabel")
		searchHint.LayoutOrder = 2
		searchHint.Size = UDim2.new(1, -4, 0, 14)
		searchHint.BackgroundTransparency = 1
		searchHint.Font = Enum.Font.Gotham
		searchHint.Text = ""
		searchHint.TextSize = 10
		searchHint.TextColor3 = COLORS.Muted
		searchHint.TextXAlignment = Enum.TextXAlignment.Left
		searchHint.TextYAlignment = Enum.TextYAlignment.Center
		searchHint.TextTruncate = Enum.TextTruncate.AtEnd
		searchHint.ZIndex = 72
		searchHint.Parent = searchPanel

		local searchResults = Instance.new("ScrollingFrame")
		searchResults.LayoutOrder = 3
		searchResults.Size = UDim2.new(1, 0, 0, 0)
		searchResults.BackgroundColor3 = COLORS.Bg
		searchResults.BackgroundTransparency = 0.35
		searchResults.BorderSizePixel = 0
		searchResults.ScrollBarThickness = 3
		searchResults.ScrollBarImageColor3 = COLORS.Accent
		searchResults.AutomaticCanvasSize = Enum.AutomaticSize.Y
		searchResults.CanvasSize = UDim2.new(0, 0, 0, 0)
		searchResults.ZIndex = 72
		searchResults.Parent = searchPanel
		addCorner(searchResults, 8)
		addStroke(searchResults, COLORS.Stroke, 1).Transparency = 0.35
		local resultsPad = Instance.new("UIPadding")
		resultsPad.PaddingTop = UDim.new(0, 5)
		resultsPad.PaddingBottom = UDim.new(0, 5)
		resultsPad.PaddingLeft = UDim.new(0, 5)
		resultsPad.PaddingRight = UDim.new(0, 5)
		resultsPad.Parent = searchResults

		local resultsLayout = Instance.new("UIListLayout")
		resultsLayout.Padding = UDim.new(0, 4)
		resultsLayout.SortOrder = Enum.SortOrder.LayoutOrder
		resultsLayout.Parent = searchResults

		local featureEntries = {}
		local function addFeature(pageName: string, cardTitle: string, label: string, target: Instance)
			if type(label) ~= "string" or label == "" or not target then
				return
			end
			featureEntries[#featureEntries + 1] = {
				Label = label,
				Page = pageName,
				Card = cardTitle,
				Target = target,
				Haystack = string.lower(label .. " " .. pageName .. " " .. cardTitle),
			}
		end

		for tabName, info in pairs(tabs) do
			if tabName ~= "Home" then
				local lay = pageLayouts[info.Page]
				if lay then
					for _, cardEntry in ipairs(lay.cards) do
						local card = cardEntry.card
						local cardTitle = ""
						for _, ch in ipairs(card:GetChildren()) do
							if ch:IsA("Frame") and ch.Size == UDim2.new(1, 0, 0, 18) then
								local lbl = ch:FindFirstChildWhichIsA("TextLabel")
								if lbl then
									cardTitle = lbl.Text
								end
							end
						end
						for _, ch in ipairs(card:GetChildren()) do
							if ch:IsA("TextButton") then
								local label: string? = nil
								if ch:FindFirstChildWhichIsA("TextBox") then
									local tl = ch:FindFirstChildWhichIsA("TextLabel")
									if tl then
										label = tl.Text
									end
								elseif ch.Text ~= "" and ch.Text ~= ">" then
									label = ch.Text
								else
									local tl = ch:FindFirstChildWhichIsA("TextLabel")
									if tl and tl.Text ~= "" and tl.Text ~= ">" then
										label = tl.Text
									end
								end
								if label then
									addFeature(tabName, cardTitle, label, ch)
								end
							elseif ch:IsA("Frame") and ch:FindFirstChildWhichIsA("UIListLayout") then
								local hb = ch:FindFirstChildWhichIsA("TextButton")
								if hb then
									for _, hch in ipairs(hb:GetChildren()) do
										if hch:IsA("TextLabel") and hch.Text ~= "" and hch.Text ~= "v" and hch.Text ~= "^" and hch.Size.X.Scale < 0.9 then
											addFeature(tabName, cardTitle, hch.Text, hb)
											break
										end
									end
								end
							end
						end
					end
				end
			end
		end
		if Timers.PF and Timers.PF.ui and Timers.PF.ui.header then
			addFeature("Settings", "Configs", "Config Profile", Timers.PF.ui.header)
		end
		table.sort(featureEntries, function(a, b)
			return string.lower(a.Label) < string.lower(b.Label)
		end)

		local resultRows = {}

		local function closeFeatureSearch()
			featureSearch.Visible = false
			if searchInput:IsFocused() then
				pcall(function()
					searchInput:ReleaseFocus()
				end)
			end
		end

		local function highlightFeatureTarget(target: Instance)
			local stroke = target:FindFirstChildWhichIsA("UIStroke")
			if not stroke then
				return
			end
			local origColor = stroke.Color
			local origTrans = stroke.Transparency
			task.spawn(function()
				for _ = 1, 4 do
					if not target.Parent then
						return
					end
					stroke.Color = COLORS.Accent
					stroke.Transparency = 0
					task.wait(0.16)
					if not target.Parent then
						return
					end
					stroke.Color = origColor
					stroke.Transparency = origTrans
					task.wait(0.12)
				end
				if target.Parent then
					stroke.Color = origColor
					stroke.Transparency = origTrans
				end
			end)
		end

		local function renderFeatureResults(rawQuery: string)
			for i = #resultRows, 1, -1 do
				resultRows[i]:Destroy()
				resultRows[i] = nil
			end
			local query = string.lower(rawQuery or "")
			local tokens = {}
			for tok in string.gmatch(query, "%S+") do
				tokens[#tokens + 1] = tok
			end
			local matches = {}
			for _, entry in ipairs(featureEntries) do
				local ok = true
				for _, tok in ipairs(tokens) do
					if not string.find(entry.Haystack, tok, 1, true) then
						ok = false
						break
					end
				end
				if ok then
					matches[#matches + 1] = entry
				end
			end
			if query == "" then
				searchHint.Text = string.format("%d features - type to filter", #matches)
			elseif #matches == 0 then
				searchHint.Text = "No features match \"" .. rawQuery .. "\""
			else
				searchHint.Text = string.format("%d matching feature%s", #matches, #matches == 1 and "" or "s")
			end
			searchResults.CanvasPosition = Vector2.new(0, 0)
			searchResults.Size = UDim2.new(1, 0, 0, math.clamp(#matches * 48 + 10, 0, 300))
			for i, entry in ipairs(matches) do
				local row = Instance.new("TextButton")
				row.LayoutOrder = i
				row.Size = UDim2.new(1, -4, 0, 44)
				row.BackgroundColor3 = COLORS.Card
				row.BorderSizePixel = 0
				row.Text = ""
				row.AutoButtonColor = true
				row.Parent = searchResults
				addCorner(row, 7)

				local rowTitle = Instance.new("TextLabel")
				rowTitle.Size = UDim2.new(1, -20, 0, 20)
				rowTitle.Position = UDim2.fromOffset(10, 3)
				rowTitle.BackgroundTransparency = 1
				rowTitle.Font = Enum.Font.GothamSemibold
				rowTitle.Text = entry.Label
				rowTitle.TextSize = 12
				rowTitle.TextColor3 = COLORS.Text
				rowTitle.TextXAlignment = Enum.TextXAlignment.Left
				rowTitle.TextYAlignment = Enum.TextYAlignment.Center
				rowTitle.TextTruncate = Enum.TextTruncate.AtEnd
				rowTitle.Parent = row

				local rowSub = Instance.new("TextLabel")
				rowSub.Size = UDim2.new(1, -20, 0, 14)
				rowSub.Position = UDim2.fromOffset(10, 24)
				rowSub.BackgroundTransparency = 1
				rowSub.Font = Enum.Font.Gotham
				rowSub.Text = entry.Page .. ((entry.Card ~= "") and ("  -  " .. entry.Card) or "")
				rowSub.TextSize = 10
				rowSub.TextColor3 = COLORS.Muted
				rowSub.TextXAlignment = Enum.TextXAlignment.Left
				rowSub.TextYAlignment = Enum.TextYAlignment.Center
				rowSub.TextTruncate = Enum.TextTruncate.AtEnd
				rowSub.Parent = row

				row.Activated:Connect(function()
					closeFeatureSearch()
					switchTab(entry.Page)
					task.defer(function()
						task.wait(0.05)
						local page = tabs[entry.Page] and tabs[entry.Page].Page
						local target = entry.Target
						if not page or not target or not target.Parent then
							return
						end
						local relY = target.AbsolutePosition.Y - page.AbsolutePosition.Y + page.CanvasPosition.Y
						page.CanvasPosition = Vector2.new(0, math.max(0, relY - 110))
						highlightFeatureTarget(target)
					end)
				end)
				resultRows[#resultRows + 1] = row
			end
		end

		track(searchInput:GetPropertyChangedSignal("Text"):Connect(function()
			renderFeatureResults(searchInput.Text or "")
		end))
		track(searchBackdrop.Activated:Connect(closeFeatureSearch))
		track(searchBtn.Activated:Connect(function()
			local opening = not featureSearch.Visible
			featureSearch.Visible = opening
			if opening then
				searchInput.Text = ""
				renderFeatureResults("")
				task.defer(function()
					if featureSearch.Visible and searchInput.Parent then
						pcall(function()
							searchInput:CaptureFocus()
						end)
					end
				end)
			else
				closeFeatureSearch()
			end
		end))
		renderFeatureResults("")

		UI.featureSearch = featureSearch
		UI.searchInput = searchInput
		UI.closeFeatureSearch = closeFeatureSearch
	end

	UI.screenGui = screenGui
	UI.mainFrame = mainFrame
	UI.securityBanner = securityBanner
	UI.header = header
	UI.sideToggleBtn = sideToggleBtn
	UI.minBtn = minBtn
	UI.closeBtn = closeBtn
	UI.workspaceFrame = workspaceFrame
	UI.sidebar = sidebar
	UI.sidebarWidth = SIDEBAR_WIDTH
	UI.contentArea = contentArea
	UI.resizeHandle = resizeHandle
	UI.tabs = tabs
	UI.switchTab = switchTab
	UI.updateResponsive = updateResponsiveLayout
	UI.homeTargetStatus = homeTargetStatus
end
buildUI()

-- =========================================================================
-- Core Loops (spawned ONLY while feature is ON)
-- =========================================================================
local function trySwingWeapon(myHrp: BasePart, target: Model, targetHrp: BasePart, tool: Tool?, toolCfg: any)
	if not (tool and toolCfg) then
		return
	end
	ensureCombatReady(true)
	if LocalPlayer:GetAttribute("Mounted") or LocalPlayer:GetAttribute("Sheathed") then
		return
	end
	local canAtkOk, canAtk = pcall(TargetLock.CanAttackNow)
	if canAtkOk and canAtk == false then
		return
	end
	local cd = toolCfg.Cooldown * (LocalPlayer:GetAttribute("AtkSpeedMult") or 1) + 0.03
	if Timers.humanizeEnabled then
		-- Anti-detect: never swing on an exact robotic cadence.
		cd = cd + math.random() * 0.06
	end
	local now = os.clock()
	if (now - lastAttackAt) >= cd then
		lastAttackAt = now
		local faced = pcall(TargetLock.Face, target, (toolCfg.HitDelay or 0.2) + 0.15)
		if not faced then
			myHrp.CFrame = CFrame.lookAt(myHrp.Position, Vector3.new(targetHrp.Position.X, myHrp.Position.Y, targetHrp.Position.Z))
		end
		tool:Activate()
	end
end

setAutoFarm = function(enabled: boolean)
	if autoFarm == enabled or unloaded then
		return
	end
	if enabled and autoMine then
		setAutoMine(false)
	end
	autoFarm = enabled
	refreshButtons()
	updateStatsUI()

	if not autoFarm then
		Timers.actionStatus = "Current Action: Idle"
		bindTargetHp(nil)
		TargetLock.Clear()
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
		if hum and hrp then
			hum:MoveTo(hrp.Position)
		end
		return
	end

	ensureSprint()
	do
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if char and hum and hum.Health > 0 then
			ensureWeapon(char, hum)
		end
	end

	-- Global monster scan helpers. The Monsters folder is world-wide (all zones at once),
	-- so auto farm can see every living mob anywhere and route to it instead of idling
	-- on dead bosses or a locked zone. Scoped inside setAutoFarm to keep top-level
	-- register count unchanged.
	local ZONE_PREFIX = { F_ = "Field", VR_ = "Highlands", DS_ = "Desert", WW_ = "Whisperwood", FP_ = "Frostpeak", SR_ = "SunkenRuins" }
	local ZONE_ORDER = { "Field", "Highlands", "Desert", "Whisperwood", "Frostpeak", "SunkenRuins" }
	local portalCache: { [string]: Vector3 | boolean } = {}

	local function monsterWorldZone(m: Model): string?
		if monsterIndexLoaded then
			local info = knownEnemyMap[getMonsterDisplayName(m)]
			if info and type(info.WorldZone) == "string" and info.WorldZone ~= "" then
				return info.WorldZone
			end
		end
		local zattr = tostring(m:GetAttribute("Zone") or "")
		for prefix, zone in pairs(ZONE_PREFIX) do
			if string.sub(zattr, 1, #prefix) == prefix then
				return zone
			end
		end
		return nil
	end

	local function portalPosFor(fromZone: string, toZone: string): Vector3?
		if fromZone == toZone then
			return nil
		end
		-- Level locks are checked live (not cached) so unlocking Aldermere mid-session works.
		if not isZoneReachable(toZone, fromZone) then
			return nil
		end
		local key = fromZone .. ">" .. toZone
		local cached = portalCache[key]
		if cached == nil then
			local found = getPortalBetweenZones(fromZone, toZone)
			-- Never cache a miss: right after a rejoin the Town/portals folder or
			-- QuestGuide can still be streaming in, and a cached false would pin
			-- the character in town forever.
			if not found then
				return nil
			end
			cached = found
			portalCache[key] = found
		end
		return cached :: Vector3
	end

	local function scanGlobalMonsters(myPos: Vector3, myZone: string)
		local list = {}
		local function consider(m: Instance)
			if not isAliveMonster(m) then
				return
			end
			local name = getMonsterDisplayName(m)
			if name == "Training Dummy" or m.Name == "TrainingDummy" then
				return
			end
			local hrp = m:FindFirstChild("HumanoidRootPart")
			if not (hrp and hrp:IsA("BasePart")) then
				return
			end
			local pos = hrp.Position
			-- Close mobs are in the player's current coordinate frame (covers rifts/events),
			-- but never in a town/safe zone: town is tiny and nearby field mobs across
			-- the gate/river would otherwise be misclassified as living in town, making
			-- Auto Farm walk into the fence and stand there instead of taking the portal.
			local zone: string?
			local inTown = Timers.townOfZone(myZone) == myZone
			if not inTown and (pos - myPos).Magnitude <= 900 then
				zone = myZone
			else
				zone = monsterWorldZone(m)
				if zone == nil and not inTown and (pos - myPos).Magnitude <= 900 then
					zone = myZone
				end
			end
			if zone then
				list[#list + 1] = { model = m, name = name, pos = pos, zone = zone }
			end
		end
		local mf = getMonstersFolder()
		if mf then
			for _, m in ipairs(mf:GetChildren()) do
				consider(m)
			end
		else
			local scanned = 0
			for _, d in ipairs(workspace:GetDescendants()) do
				if scanned >= 400 then
					break
				end
				if d:IsA("Model") and d:GetAttribute("MonsterName") ~= nil then
					scanned += 1
					consider(d)
				end
			end
		end
		return list
	end

	local function pickFarmPlan(myPos: Vector3, myZone: string, curTarget: Model?, killCounts: { [string]: number })
		local list = scanGlobalMonsters(myPos, myZone)
		local hasFilter = next(selectedEnemies) ~= nil
		local bestAnyCur, bestAnyCurDist = nil, math.huge
		local anyZones: { [string]: boolean } = {}

		-- Per selected name: nearest living model in the current zone, and the
		-- first reachable zone holding one. killCounts drives the even split.
		local nearModel: { [string]: { model: Model, pos: Vector3, dist: number } } = {}
		local zoneFor: { [string]: string } = {}
		local zoneRank: { [string]: number } = {}

		for _, e in ipairs(list) do
			local allowed = (not hasFilter) or selectedEnemies[e.name] == true
			if e.zone == myZone then
				local d = (e.pos - myPos).Magnitude
				if d < bestAnyCurDist then
					bestAnyCurDist = d
					bestAnyCur = e
				end
				if allowed then
					local cur = nearModel[e.name]
					if not cur or d < cur.dist then
						nearModel[e.name] = { model = e.model, pos = e.pos, dist = d }
					end
				end
			elseif portalPosFor(myZone, e.zone) ~= nil then
				anyZones[e.zone] = true
				if allowed then
					local rank = 100
					for i, z in ipairs(ZONE_ORDER) do
						if z == e.zone then
							rank = i
							break
						end
					end
					if not zoneFor[e.name] or rank < (zoneRank[e.name] or 101) then
						zoneFor[e.name] = e.zone
						zoneRank[e.name] = rank
					end
				end
			end
		end

		local function firstZone(set: { [string]: boolean }): string?
			for _, z in ipairs(ZONE_ORDER) do
				if set[z] then
					return z
				end
			end
			for z in pairs(set) do
				return z
			end
			return nil
		end

		-- Even split: the selected mob with the fewest kills wins; a selected boss
		-- outranks every non-boss so bosses always get killed first. Ties prefer a
		-- mob already in this zone, then zone order, then name for a stable pick.
		local function chooseBalanced(): string?
			local best: string? = nil
			local bestIsBoss = false
			for name in pairs(selectedEnemies) do
				if nearModel[name] or zoneFor[name] then
					local info = knownEnemyMap[name]
					local isBoss = (info and info.Boss) == true
					local count = killCounts[name] or 0
					if not best then
						best, bestIsBoss = name, isBoss
					else
						local bestCount = killCounts[best] or 0
						local better = false
						if isBoss ~= bestIsBoss then
							better = isBoss
						elseif count ~= bestCount then
							better = count < bestCount
						else
							local mineNear = nearModel[name] ~= nil
							local bestNear = nearModel[best] ~= nil
							if mineNear ~= bestNear then
								better = mineNear
							elseif mineNear and bestNear then
								better = nearModel[name].dist < nearModel[best].dist
							else
								local myRank = zoneRank[name] or 101
								local bestRank = zoneRank[best] or 101
								if myRank ~= bestRank then
									better = myRank < bestRank
								else
									better = name < best
								end
							end
						end
						if better then
							best, bestIsBoss = name, isBoss
						end
					end
				end
			end
			return best
		end

		local chosenName: string? = nil
		if hasFilter then
			chosenName = chooseBalanced()
		end

		if chosenName then
			local near = nearModel[chosenName]
			if near then
				-- Hold the current model of the chosen type so the farm does not
				-- swap between two identical mobs mid-fight.
				if curTarget and curTarget ~= near.model and isAliveMonster(curTarget)
					and getMonsterDisplayName(curTarget) == chosenName then
					local curHrp = curTarget:FindFirstChild("HumanoidRootPart")
					local curZone = monsterWorldZone(curTarget)
					if curHrp and curHrp:IsA("BasePart")
						and (not curZone or curZone == myZone)
						and (curHrp.Position - myPos).Magnitude < 160 then
						return { target = curTarget, name = chosenName, desiredZone = myZone, fallback = false }
					end
				end
				return { target = near.model, name = chosenName, desiredZone = myZone, fallback = false }
			end
			return { target = nil, name = chosenName, desiredZone = zoneFor[chosenName] or myZone, fallback = false }
		end

		if not hasFilter then
			if bestAnyCur then
				if curTarget and curTarget ~= bestAnyCur.model and isAliveMonster(curTarget) then
					local curHrp = curTarget:FindFirstChild("HumanoidRootPart")
					local curZone = monsterWorldZone(curTarget)
					if curHrp and curHrp:IsA("BasePart")
						and (not curZone or curZone == myZone)
						and (curHrp.Position - myPos).Magnitude < 160 then
						return { target = curTarget, name = getMonsterDisplayName(curTarget), desiredZone = myZone, fallback = false }
					end
				end
				return { target = bestAnyCur.model, name = bestAnyCur.name, desiredZone = myZone, fallback = false }
			end
			local anyZone = firstZone(anyZones)
			if anyZone then
				return { target = nil, desiredZone = anyZone, fallback = false }
			end
			return { target = nil, desiredZone = myZone, fallback = false, noMobs = true }
		end

		-- Strict target mode: only the selected enemies may be fought. If none are
		-- visible right now, route to the zone of the next target in the even-split
		-- queue; never fall back to an unselected mob. Dead bosses are skipped via
		-- isBossKnownDead (server BossTimers) so the farm waits instead.
		local wantedName: string? = nil
		local wantedZone: string? = nil
		local wantedIsBoss = false
		local wantedCount = math.huge
		local sawLocked = false
		local sawDeadBoss = false
		for enemyName, enabled in pairs(selectedEnemies) do
			if enabled then
				local info = knownEnemyMap[enemyName]
				if info then
					local wz = info.WorldZone
					local isBoss = info.Boss == true
					local count = killCounts[enemyName] or 0
					if not isZoneReachable(wz, myZone) then
						sawLocked = true
					elseif isBossKnownDead(enemyName, myZone) then
						sawDeadBoss = true
					elseif not wantedName
						or (isBoss and not wantedIsBoss)
						or (isBoss == wantedIsBoss and count < wantedCount) then
						wantedName = enemyName
						wantedZone = wz
						wantedIsBoss = isBoss
						wantedCount = count
					end
				end
			end
		end
		if wantedName and wantedZone then
			return { target = nil, name = wantedName, desiredZone = wantedZone, fallback = false, waiting = true }
		end
		return { target = nil, desiredZone = myZone, fallback = false, waiting = true, noMobs = true, idle = true, sawLocked = sawLocked, sawDeadBoss = sawDeadBoss }
	end

	task.spawn(function()
		local pathState = { waypoints = nil, wpIndex = 1, lastPathAt = 0, lastGoalPos = nil, stuckOrigin = nil, stuckSince = 0 }
		local emptySpawnPos: Vector3? = nil
		local atEmptySpawnSince = 0
		local lastFarmZone = tostring(LocalPlayer:GetAttribute("Zone") or "Town")

		local function resetTravelState()
			pathState.waypoints = nil
			pathState.lastGoalPos = nil
			pathState.stuckOrigin = nil
			pathState.progressGoalPos = nil
			pathState.progressPos = nil
			pathState.progressAt = 0
			pathState.recoveryUntil = nil
			pathState.recoveryAnchor = nil
			pathState.travelGoal = nil
		end

		local function walkToPortal(hum: Humanoid, myHrp: BasePart, portalPos: Vector3, label: string): number
			-- Only reset path state when the portal destination actually changes; resetting
			-- it every loop iteration re-ran PathfindingService 8x/sec and slowed travel.
			if not pathState.travelGoal or (pathState.travelGoal - portalPos).Magnitude > 8 then
				pathState.waypoints = nil
				pathState.lastGoalPos = nil
				pathState.stuckOrigin = nil
				pathState.progressGoalPos = nil
				pathState.progressPos = nil
				pathState.progressAt = 0
				pathState.recoveryUntil = nil
				pathState.travelGoal = portalPos
			end
			setActionStatus(label)
			return moveToTarget(hum, myHrp, portalPos, pathState, false)
		end

		while autoFarm and not unloaded do
			-- A single unguarded runtime error used to kill this coroutine while the
			-- toggle stayed ON: UI said Auto Farm, character stood still forever.
			-- pcall restarts the scan loop instead of dying silently.
			local loopOk, loopErr = pcall(function()
			while autoFarm and not unloaded do
			if securityCheckActive then
				local char0 = LocalPlayer.Character
				local hum0 = char0 and char0:FindFirstChildOfClass("Humanoid")
				local hrp0 = char0 and char0:FindFirstChild("HumanoidRootPart") :: BasePart?
				if hum0 and hrp0 then
					hum0:MoveTo(hrp0.Position)
				end
				task.wait(0.5)
				continue
			end
			local char = LocalPlayer.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local myHrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?

			if not (char and hum and hum.Health > 0 and myHrp) then
				bindTargetHp(nil)
				tryRespawnToTown()
				task.wait(0.4)
				continue
			end

			local tool = ensureWeapon(char, hum)
			local toolType = tool and tool:GetAttribute("ToolType")
			local toolCfg = toolType and GameConfig.Tools[toolType]

			-- Detect zone change (portal teleport): hard-reset movement state so stale
			-- waypoints/progress from the old zone don't pin the character in place.
			local myZoneNow = tostring(LocalPlayer:GetAttribute("Zone") or "Town")
			if lastFarmZone ~= nil and myZoneNow ~= lastFarmZone then
				resetTravelState()
				pathState.freshMoveUntil = os.clock() + 2.5
				emptySpawnPos = nil
				atEmptySpawnSince = 0
				bindTargetHp(nil)
			end
			lastFarmZone = myZoneNow
			local myZone = myZoneNow

			-- GLOBAL SCAN: all living monsters in every zone; selected targets first,
			-- nearest living mob fallback so farm never idles on dead bosses / locked zones.
			local plan = pickFarmPlan(myHrp.Position, myZone, currentTarget, enemyKillCount)
			local desiredZone = plan.desiredZone

			if desiredZone ~= myZone then
				bindTargetHp(nil)
				emptySpawnPos = nil
				atEmptySpawnSince = 0
				local portalPos = portalPosFor(myZone, desiredZone)
				if portalPos then
					local label = string.format("Current Action: Traveling to %s%s...", desiredZone, plan.fallback and " (global scan)" or "")
					local waitDt = walkToPortal(hum, myHrp, portalPos, label)
					task.wait(waitDt)
					continue
				end
			end
			pathState.travelGoal = nil

			local reach, stopDist = 6.0, 5.2
			if toolType and toolCfg then
				local ok, r, s = pcall(TargetLock.WeaponReach, toolType, toolCfg)
				if ok and type(r) == "number" and type(s) == "number" then
					reach = r
					stopDist = math.max(2.5, s - 0.35)
				end
			end

			local target = plan.target
			if target then
				if target ~= currentTarget then
					bindTargetHp(target)
					pathState.waypoints = nil
					pathState.lastGoalPos = nil
					pathState.stuckOrigin = nil
					emptySpawnPos = nil
					atEmptySpawnSince = 0
					pcall(TargetLock.Set, target)
				end
			else
				-- No living monster in this zone right now: walk to the nearest WorldIndex
				-- spawn in THIS zone's frame so mobs stream in; town squares hop to a field.
				bindTargetHp(nil)
				if plan.idle then
					-- Strict target mode: selected target(s) are dead or locked;
					-- stay put instead of roaming or attacking unselected mobs.
					setActionStatus("Current Action: Waiting for " .. (plan.name or "selected target") .. "...")
					task.wait(0.5)
					continue
				end
				local inTown = Timers.townOfZone(myZone) == myZone
				local spawnPos, spawnName = nil, nil
				if not inTown then
					spawnPos, spawnName = findNearestMonsterSpawnFallback(myHrp.Position, myZone, emptySpawnPos)
				end
				if spawnPos then
					local flatSpawnDist = Vector2.new(spawnPos.X - myHrp.Position.X, spawnPos.Z - myHrp.Position.Z).Magnitude
					if flatSpawnDist > 22 then
						atEmptySpawnSince = 0
						setActionStatus("Current Action: Moving to " .. (spawnName or "mob") .. " spawn...")
						local waitDt = moveToTarget(hum, myHrp, spawnPos, pathState, false)
						task.wait(waitDt)
						continue
					else
						if atEmptySpawnSince == 0 then
							atEmptySpawnSince = os.clock()
						elseif (os.clock() - atEmptySpawnSince) > 1.5 then
							emptySpawnPos = spawnPos
							atEmptySpawnSince = 0
						end
					end
				else
					local townZone = Timers.townOfZone(myZone)
					if townZone == myZone then
						if next(selectedEnemies) ~= nil then
							-- Strict target mode: never wander into an unselected zone;
							-- wait here for the chosen target to be reachable/respawn.
							setActionStatus("Current Action: Waiting for " .. (plan.name or "selected target") .. "...")
							task.wait(0.5)
							continue
						end
						-- Safe zone has no mobs: always take a portal out, never idle here.
						local hopZone = desiredZone ~= myZone and desiredZone or nil
						local pz = hopZone and portalPosFor(myZone, hopZone) or nil
						if not pz then
							for _, z in ipairs(ZONE_ORDER) do
								pz = portalPosFor(myZone, z)
								if pz then
									hopZone = z
									break
								end
							end
						end
						if pz then
							local waitDt = walkToPortal(hum, myHrp, pz, "Current Action: No mobs in " .. myZone .. " - moving to " .. tostring(hopZone) .. "...")
							task.wait(waitDt)
						else
							setActionStatus("Current Action: Waiting for portal in " .. myZone .. "...")
							task.wait(0.3)
						end
						continue
					end
				end
				setActionStatus("Current Action: Scanning for targets...")
				task.wait(Timers.humanWait(0.4, 0.25))
				continue
			end

			local targetHrp = target:FindFirstChild("HumanoidRootPart") :: BasePart
			local edgeOk, edgeVal = pcall(TargetLock.EdgeDistance, target)
			local edgeDist = (edgeOk and type(edgeVal) == "number" and edgeVal) or (targetHrp.Position - myHrp.Position).Magnitude

			if edgeDist <= stopDist then
				hum:MoveTo(myHrp.Position)
				pathState.waypoints = nil
				pathState.stuckOrigin = nil

				ensureCombatReady(true)
				tryCastAutoSkills(hum, myHrp.Position, target, targetHrp.Position, edgeDist)
				trySwingWeapon(myHrp, target, targetHrp, tool, toolCfg)

				task.wait(Timers.humanWait(0.08, 0.35))
			else
				local waitDt = moveToTarget(hum, myHrp, targetHrp.Position, pathState, false)
				tryCastAutoSkills(hum, myHrp.Position, target, targetHrp.Position, edgeDist)
				if edgeDist <= reach then
					trySwingWeapon(myHrp, target, targetHrp, tool, toolCfg)
				end

				task.wait(waitDt)
			end
			end
			end)
			if not loopOk and autoFarm and not unloaded then
				warn("[FKER] Auto Farm loop recovered: " .. tostring(loopErr))
				setActionStatus("Current Action: Recovering...")
				task.wait(0.5)
			end
		end
	end)
end

setAutoMine = function(enabled: boolean)
	if autoMine == enabled or unloaded then
		return
	end
	if enabled and autoFarm then
		setAutoFarm(false)
	end
	autoMine = enabled
	refreshButtons()
	updateStatsUI()

	if not autoMine then
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
		if hum and hrp then
			hum:MoveTo(hrp.Position)
		end
		return
	end

	ensureSprint()
	do
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if char and hum and hum.Health > 0 then
			ensurePickaxe(char, hum)
		end
	end

	task.spawn(function()
		local pathState = { waypoints = nil, wpIndex = 1, lastPathAt = 0, lastGoalPos = nil, stuckOrigin = nil, stuckSince = 0 }
		local lastMineAt = 0
		local wasMining = false
		local lastMineZone = tostring(LocalPlayer:GetAttribute("Zone") or "Town")
		local oreMinedCount: { [string]: number } = {}
		local activeTargetOreType: string? = nil
		local miningOreType: string? = nil

		while autoMine and not unloaded do
			-- Same crash guard as Auto Farm: an unguarded error used to leave the
			-- toggle ON with the character parked in the safe zone.
			local loopOk, loopErr = pcall(function()
			while autoMine and not unloaded do
			if securityCheckActive then
				local char0 = LocalPlayer.Character
				local hum0 = char0 and char0:FindFirstChildOfClass("Humanoid")
				local hrp0 = char0 and char0:FindFirstChild("HumanoidRootPart") :: BasePart?
				if hum0 and hrp0 then
					hum0:MoveTo(hrp0.Position)
				end
				task.wait(0.5)
				continue
			end
			local char = LocalPlayer.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local myHrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?

			if not (char and hum and hum.Health > 0 and myHrp) then
				tryRespawnToTown()
				task.wait(0.4)
				continue
			end

			local isMining = LocalPlayer:GetAttribute("Mining") == true
			if isMining then
				wasMining = true
				if activeTargetOreType then
					miningOreType = activeTargetOreType
				end
				hum:MoveTo(myHrp.Position)
				task.wait(0.25)
				continue
			elseif wasMining then
				wasMining = false
				if miningOreType then
					oreMinedCount[miningOreType] = (oreMinedCount[miningOreType] or 0) + 1
					miningOreType = nil
				end
				activeTargetOreType = nil
				minedCount += 1
				updateStatsUI()
				ensurePickaxe(char, hum)
			end

			ensurePickaxe(char, hum)

			-- Zone change (portal): reset movement state like farm does.
			local myZoneNow = tostring(LocalPlayer:GetAttribute("Zone") or "Town")
			if myZoneNow ~= lastMineZone then
				pathState.waypoints = nil
				pathState.lastGoalPos = nil
				pathState.stuckOrigin = nil
				pathState.progressGoalPos = nil
				pathState.progressPos = nil
				pathState.progressAt = 0
				pathState.recoveryUntil = nil
				pathState.recoveryAnchor = nil
				pathState.freshMoveUntil = os.clock() + 2.5
			end
			lastMineZone = myZoneNow

			-- Route across zones via Safe Zone (Town) if not in desiredZone
			local myZone = myZoneNow
			local pickPower = getPickaxePower(char)
			local onlyOreType: string? = nil
			local desiredZone, mineWaitMsg
			if next(selectedOres) ~= nil then
				if activeTargetOreType and not selectedOres[activeTargetOreType] and not isMining then
					activeTargetOreType = nil
				end
				local chosenType, chosenZone, chosenMsg = chooseBalancedOreTarget(myZone, myHrp.Position, pickPower, activeTargetOreType, oreMinedCount)
				if chosenType then
					activeTargetOreType = chosenType
					onlyOreType = chosenType
				end
				desiredZone = chosenZone
				mineWaitMsg = chosenMsg
			else
				activeTargetOreType = nil
				desiredZone, mineWaitMsg = getDesiredMineZone(myZone)
			end
			if not desiredZone then
				-- Strict ore mode: selected ore's zone is locked or no selected
				-- node exists in the world; stay put instead of mining another ore.
				hum:MoveTo(myHrp.Position)
				setActionStatus("Current Action: " .. (mineWaitMsg or "Waiting for selected ore..."))
				task.wait(0.5)
				continue
			end
			if myZone ~= desiredZone then
				local portalPos = getPortalBetweenZones(myZone, desiredZone)
				if portalPos then
					if not pathState.travelGoal or (pathState.travelGoal - portalPos).Magnitude > 8 then
						pathState.waypoints = nil
						pathState.lastGoalPos = nil
						pathState.stuckOrigin = nil
						pathState.progressGoalPos = nil
						pathState.progressPos = nil
						pathState.progressAt = 0
						pathState.recoveryUntil = nil
						pathState.travelGoal = portalPos
					end
					local waitDt = moveToTarget(hum, myHrp, portalPos, pathState, false)
					task.wait(waitDt)
					continue
				end
				-- No walking route from this realm; wait rather than mining the
				-- wrong zone or walking toward cross-frame coordinates.
				hum:MoveTo(myHrp.Position)
				setActionStatus("Current Action: Waiting for route to " .. desiredZone .. "...")
				task.wait(0.5)
				continue
			end
			pathState.travelGoal = nil

			local ore = findNearestAvailableOre(myHrp.Position, pickPower, desiredZone, onlyOreType)
			if not ore then
				-- No streamed/selectable ore yet (distant ores have no prompt):
				-- travel toward the nearest selected-type node so it streams in.
				local spotPos, spotName = findNearestOreSpotFallback(myHrp.Position, desiredZone, pickPower, onlyOreType)
				if spotPos then
					local flatSpotDist = Vector2.new(spotPos.X - myHrp.Position.X, spotPos.Z - myHrp.Position.Z).Magnitude
					if flatSpotDist > 12 then
						setActionStatus("Current Action: Moving to " .. (spotName or "ore") .. " spot...")
						local waitDt = moveToTarget(hum, myHrp, spotPos, pathState, false)
						task.wait(waitDt)
						continue
					end
				end
				setActionStatus(next(selectedOres) ~= nil and "Current Action: Waiting for selected ore..." or "Current Action: Waiting for ore spawn...")
				task.wait(Timers.humanWait(0.45, 0.25))
				continue
			end

			local oPos = ore:GetPivot().Position
			-- Stand near the prompt's subject part (offset from the ore pivot), not the pivot.
			local pr0 = ore:FindFirstChild("MinePrompt", true)
			local promptPos = oPos
			if pr0 and pr0:IsA("ProximityPrompt") and pr0.Parent and pr0.Parent:IsA("BasePart") then
				promptPos = (pr0.Parent :: BasePart).Position
			end
			local dir = Vector3.new(myHrp.Position.X - promptPos.X, 0, myHrp.Position.Z - promptPos.Z)
			dir = dir.Magnitude > 0.1 and dir.Unit or Vector3.new(0, 0, 1)
			-- Stand close to the prompt part: Humanoid MoveTo parks up to ~1 stud
			-- short, and the ore model pivot can sit another 2-3 studs back, so
			-- a 3.2-stud stand point sometimes left every pickaxe swing whiffing.
			local standPos = promptPos + dir * 2.2
			local flatDist = Vector2.new(promptPos.X - myHrp.Position.X, promptPos.Z - myHrp.Position.Z).Magnitude
			local promptRange = (pr0 and tonumber(pr0.MaxActivationDistance)) or 9
			-- Trigger only well inside the prompt radius AND inside the pickaxe's
			-- actual hit range: standing near the prompt edge started Mining=true
			-- while every swing whiffed (ore never depleted, Mining stuck true).
			local pickRange = (GameConfig.Tools and GameConfig.Tools.Pickaxe and tonumber(GameConfig.Tools.Pickaxe.Range)) or 6.5
			local mineRange = math.clamp(math.min(promptRange - 2.0, pickRange - 2.5), 3.2, 4.2)

			if flatDist > mineRange then
				local waitDt = moveToTarget(hum, myHrp, standPos, pathState, false)
				task.wait(waitDt)
			else
				hum:MoveTo(myHrp.Position)
				pathState.waypoints = nil
				pathState.stuckOrigin = nil

				local now = os.clock()
				if (now - lastMineAt) >= 0.8 then
					lastMineAt = now
					task.wait(Timers.humanWait(0.12, 0.3))
					local pr = ore:FindFirstChild("MinePrompt", true)
					-- NOTE: pr.Enabled only flips true inside activation range (and renders as TAP on
					-- Android). Do not gate on Enabled here: if we're within range, try to trigger.
					if pr and pr:IsA("ProximityPrompt") and LocalPlayer:GetAttribute("Mining") ~= true then
						local pk = ensurePickaxe(char, hum)
						triggerPrompt(pr, pk)
					end
				end
				task.wait(Timers.humanWait(0.25, 0.3))
			end
			end
			end)
			if not loopOk and autoMine and not unloaded then
				warn("[FKER] Auto Mine loop recovered: " .. tostring(loopErr))
				setActionStatus("Current Action: Recovering...")
				task.wait(0.5)
			end
		end
	end)
end

-- =========================================================================
-- Cleanup & Window Interactions
-- =========================================================================
local function cleanup()
	if unloaded then
		return
	end
	unloaded = true
	if Timers.antiDetect and Timers.antiDetect.stop then
		pcall(Timers.antiDetect.stop)
	end
	autoFarm = false
	autoMine = false
	autoHpPot = false
	autoSpPot = false
	bindTargetHp(nil)
	if myHpConn then
		myHpConn:Disconnect()
		myHpConn = nil
	end
	if myToolConn then
		myToolConn:Disconnect()
		myToolConn = nil
	end
	TargetLock.Clear()
	clearConnections(securityWatchConns)
	clearConnections(connections)
	if UI.screenGui and UI.screenGui.Parent then
		UI.screenGui:Destroy()
	end
	if ENV.__RunegardAutoFarmCleanup == cleanup then
		ENV.__RunegardAutoFarmCleanup = nil
	end
end
ENV.__RunegardAutoFarmCleanup = cleanup

local function setupWindowChrome()
	local screenGui = UI.screenGui :: ScreenGui
	local mainFrame = UI.mainFrame :: Frame
	local header = UI.header :: Frame
	local resizeHandle = UI.resizeHandle :: TextButton
	local sideToggleBtn = UI.sideToggleBtn :: TextButton
	local minBtn = UI.minBtn :: TextButton
	local closeBtn = UI.closeBtn :: TextButton
	local workspaceFrame = UI.workspaceFrame :: Frame
	local sidebar = UI.sidebar :: Frame
	local sidebarW = UI.sidebarWidth :: number
	local contentArea = UI.contentArea :: Frame
	local tabs = UI.tabs
	local modalOverlay = UI.modalOverlay :: Frame
	local floatBtn = UI.floatBtn :: TextButton
	local floatLogo = UI.floatLogo :: ImageLabel
	local headerLogo = UI.headerLogoImage

	UI.onUnload = cleanup

	if headerLogo and headerLogo:IsA("ImageLabel") then
		local function syncFloatLogo()
			floatLogo.Image = headerLogo.Image
			floatLogo.ImageTransparency = headerLogo.ImageTransparency
			floatBtn.Text = (headerLogo.ImageTransparency == 0) and "" or "R"
		end
		syncFloatLogo()
		track(headerLogo:GetPropertyChangedSignal("Image"):Connect(syncFloatLogo))
		track(headerLogo:GetPropertyChangedSignal("ImageTransparency"):Connect(syncFloatLogo))
	end

	local survivedBgT = mainFrame.BackgroundTransparency
	local winStroke = mainFrame:FindFirstChildOfClass("UIStroke")
	local survivedStrokeT = winStroke and winStroke.Transparency or 0.35

	local dragging = false
	local draggingIcon = false
	local dragMoved = false
	local suppressFloatClick = false
	local resizing = false
	local dragInputType: Enum.UserInputType? = nil
	local activeTouchInput: InputObject? = nil
	local dragStart: Vector3? = nil
	local startPos: UDim2? = nil
	local iconStartPos: UDim2? = nil
	local startWidth = currentWidth
	local startHeight = currentHeight
	local moveConn: RBXScriptConnection? = nil

	local function ensureMoveConn()
		if moveConn then
			return
		end
		moveConn = UserInputService.InputChanged:Connect(function(changed)
			if not (dragging or resizing) then
				return
			end
			if dragInputType == Enum.UserInputType.MouseButton1 then
				if changed.UserInputType ~= Enum.UserInputType.MouseMovement then
					return
				end
			elseif dragInputType == Enum.UserInputType.Touch then
				if changed ~= activeTouchInput then
					return
				end
			else
				return
			end

			local delta = changed.Position - (dragStart :: Vector3)
			if dragging then
				if math.abs(delta.X) + math.abs(delta.Y) > 6 then
					dragMoved = true
				end
				if draggingIcon then
					local ip = iconStartPos :: UDim2
					floatBtn.Position = UDim2.new(ip.X.Scale, ip.X.Offset + delta.X, ip.Y.Scale, ip.Y.Offset + delta.Y)
				else
					local sp = startPos :: UDim2
					mainFrame.Position = UDim2.new(sp.X.Scale, sp.X.Offset + delta.X, sp.Y.Scale, sp.Y.Offset + delta.Y)
				end
			elseif resizing and not minimized then
				currentWidth = math.clamp(math.round(startWidth + delta.X), MIN_WIDTH, MAX_WIDTH)
				currentHeight = math.clamp(math.round(startHeight + delta.Y), MIN_HEIGHT, MAX_HEIGHT)
				mainFrame.Size = UDim2.fromOffset(currentWidth, currentHeight)
			end
		end)
	end

	local function stopActiveDrag()
		local wasResizing = resizing
		if dragging and draggingIcon and dragMoved then
			suppressFloatClick = true
		end
		dragging = false
		draggingIcon = false
		dragMoved = false
		resizing = false
		dragInputType = nil
		activeTouchInput = nil
		startPos = nil
		iconStartPos = nil
		if moveConn then
			moveConn:Disconnect()
			moveConn = nil
		end
		if wasResizing then
			saveConfig(false)
		end
	end

	local function beginWindowDrag(input: InputObject)
		suppressFloatClick = false
		draggingIcon = false
		dragMoved = false
		resizing = false
		dragging = true
		dragInputType = input.UserInputType
		activeTouchInput = (input.UserInputType == Enum.UserInputType.Touch) and input or nil
		dragStart = input.Position
		startPos = mainFrame.Position
		ensureMoveConn()
	end

	local function beginIconDrag(input: InputObject)
		suppressFloatClick = false
		draggingIcon = true
		dragMoved = false
		resizing = false
		dragging = true
		dragInputType = input.UserInputType
		activeTouchInput = (input.UserInputType == Enum.UserInputType.Touch) and input or nil
		dragStart = input.Position
		iconStartPos = floatBtn.Position
		ensureMoveConn()
	end

	track(header.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		beginWindowDrag(input)
	end))

	track(floatBtn.InputBegan:Connect(function(input)
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		beginIconDrag(input)
	end))

	track(resizeHandle.InputBegan:Connect(function(input)
		if minimized then
			return
		end
		if input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch then
			return
		end
		dragging = false
		resizing = true
		dragInputType = input.UserInputType
		activeTouchInput = (input.UserInputType == Enum.UserInputType.Touch) and input or nil
		dragStart = input.Position
		startWidth = currentWidth
		startHeight = currentHeight
		ensureMoveConn()
	end))

	track(UserInputService.InputEnded:Connect(function(input)
		if not (dragging or resizing) then
			return
		end
		if input.UserInputType == Enum.UserInputType.MouseButton1 and dragInputType == Enum.UserInputType.MouseButton1 then
			stopActiveDrag()
		elseif input.UserInputType == Enum.UserInputType.Touch and input == activeTouchInput then
			stopActiveDrag()
		end
	end))

	track(screenGui.Destroying:Connect(stopActiveDrag))

	track(sideToggleBtn.Activated:Connect(function()
		sidebarCollapsed = not sidebarCollapsed
		sidebar.Visible = not sidebarCollapsed
		sideToggleBtn.Text = sidebarCollapsed and ">" or "<"
		local sideW = sidebarCollapsed and 0 or sidebarW
		contentArea.Size = UDim2.new(1, -sideW, 1, 0)
		contentArea.Position = UDim2.fromOffset(sideW, 0)
		if type(UI.updateResponsive) == "function" then
			UI.updateResponsive()
		end
	end))

	local function setMinimized(nextMinimized: boolean)
		if minimized == nextMinimized then
			return
		end
		minimized = nextMinimized
		workspaceFrame.Visible = not minimized
		header.Visible = not minimized
		resizeHandle.Visible = not minimized
		mainFrame.Visible = not minimized
		floatBtn.Visible = minimized
		if minimized then
			mainFrame.BackgroundTransparency = 1
			if winStroke then
				winStroke.Transparency = 1
			end
		else
			mainFrame.BackgroundTransparency = survivedBgT
			if winStroke then
				winStroke.Transparency = survivedStrokeT
			end
			mainFrame.Size = UDim2.fromOffset(currentWidth, currentHeight)
		end
	end

	track(minBtn.Activated:Connect(function()
		setMinimized(not minimized)
	end))

	track(floatBtn.Activated:Connect(function()
		if dragMoved then
			dragMoved = false
			return
		end
		if suppressFloatClick then
			suppressFloatClick = false
			return
		end
		setMinimized(false)
	end))

	track(closeBtn.Activated:Connect(function()
		modalOverlay.Visible = true
	end))
end
setupWindowChrome()

-- =========================================================================
-- Anti-AFK / Anti-Kick, Auto Reconnect & Auto Run Script (Event-Driven)
-- =========================================================================
track(LocalPlayer.Idled:Connect(function()
	if not antiAfkEnabled or unloaded then
		return
	end
	local vu = game:GetService("VirtualUser")
	-- Separate pcalls: capture fails on some touch clients and must not skip the click.
	pcall(function()
		vu:CaptureController()
	end)
	pcall(function()
		vu:ClickButton2(Vector2.new())
	end)
end))

-- Auto Run Script on reconnect/teleport:
-- Uses executor queue_on_teleport (when available) with a tiny bootstrap that re-runs this
-- script from disk after the teleport. A flag file in the workspace persists the ON/OFF choice
-- (config alone is not read until the script runs again), so toggling OFF truly stops it.
-- (flag/script names inlined in applyAutoRunQueue below to save registers)

applyAutoRunQueue = function()
	if unloaded then
		return
	end
	if type(writefile) == "function" then
		pcall(writefile, "fker_runegard_autorun.txt", autoRunEnabled and "1" or "0")
	end
	if not autoRunEnabled then
		return
	end
	if type(queue_on_teleport) ~= "function" then
		return
	end
	-- Refresh the workspace copy when this chunk's own source is a readable file
	-- (e.g. executed via loadfile from the workspace). When run as a string chunk
	-- (executor/MCP execute), keep the existing workspace copy untouched.
	pcall(function()
		if type(readfile) ~= "function" or type(writefile) ~= "function" then
			return
		end
		local srcPath = nil
		if debug and debug.info then
			local okS, s = pcall(debug.info, applyAutoRunQueue, "s")
			if okS and type(s) == "string" and s:sub(1, 1) == "@" then
				srcPath = s:sub(2)
			end
		end
		if srcPath and srcPath ~= "fker_runegard.luau" then
			local okEx, exists = pcall(isfile, srcPath)
			if okEx and exists then
				local okR, data = pcall(readfile, srcPath)
				if okR and type(data) == "string" and #data > 1000 then
					pcall(writefile, "fker_runegard.luau", data)
				end
			end
		end
	end)
	local bootstrap = string.format([[
local flag = "0"
if type(isfile) == "function" and type(readfile) == "function" then
	local okF, exists = pcall(isfile, %q)
	if okF and exists then
		local okR, data = pcall(readfile, %q)
		if okR and type(data) == "string" then flag = data end
	end
end
if flag == "1" then
	local function tryLoad(p)
		if type(loadfile) == "function" then
			local okL, fn = pcall(loadfile, p)
			if okL and type(fn) == "function" then
				local okC = pcall(fn)
				if okC then return true end
			end
		end
		if type(readfile) == "function" and type(loadstring) == "function" then
			local okR, data = pcall(readfile, p)
			if okR and type(data) == "string" then
				local fn = loadstring(data)
				if fn then
					local okC = pcall(fn)
					if okC then return true end
				end
			end
		end
		return false
	end
	if not tryLoad(%q) then
		tryLoad("RUNEGARD FKER.luau")
	end
end
]], "fker_runegard_autorun.txt", "fker_runegard_autorun.txt", "fker_runegard.luau")
	pcall(queue_on_teleport, bootstrap)
end

do
	local function connectPromptOverlay(promptOverlay: Instance?)
		if not promptOverlay or Timers.promptOverlayHooked == promptOverlay then
			return
		end
		Timers.promptOverlayHooked = promptOverlay
		track(promptOverlay.ChildAdded:Connect(function(child)
			if not autoReconnectEnabled or unloaded then
				return
			end
			if child.Name == "ErrorPrompt" then
				local now = os.clock()
				if (now - lastReconnectAt) < 5 then
					return
				end
				lastReconnectAt = now
				task.wait(1.5)
				if autoReconnectEnabled and not unloaded then
					applyAutoRunQueue()
					local ok = pcall(TeleportService.TeleportToPlaceInstance, TeleportService, game.PlaceId, game.JobId, LocalPlayer)
					if not ok then
						pcall(TeleportService.Teleport, TeleportService, game.PlaceId, LocalPlayer)
					end
				end
			end
		end))
	end
	local rpg
	pcall(function()
		rpg = CoreGui:FindFirstChild("RobloxPromptGui")
	end)
	local po = rpg and rpg:FindFirstChild("promptOverlay")
	if po then
		connectPromptOverlay(po)
	else
		-- RobloxPromptGui/promptOverlay can be created after join; bind when it shows up.
		pcall(function()
			track(CoreGui.DescendantAdded:Connect(function(d)
				if d.Name == "promptOverlay" and d.Parent and d.Parent.Name == "RobloxPromptGui" then
					connectPromptOverlay(d)
				end
			end))
		end)
		task.spawn(function()
			while not unloaded and not Timers.promptOverlayHooked do
				task.wait(1)
				local r, p
				pcall(function()
					r = CoreGui:FindFirstChild("RobloxPromptGui")
					p = r and r:FindFirstChild("promptOverlay")
				end)
				if p then
					connectPromptOverlay(p)
				end
			end
		end)
	end
end

-- Event-driven game listeners + init (scoped block: saves global registers)
do
local _mf = getMonstersFolder()
if _mf then
	track(_mf.ChildAdded:Connect(onMonsterAdded))
end
_mf = nil

if RM.InventoryChanged and RM.InventoryChanged:IsA("RemoteEvent") then
	track(RM.InventoryChanged.OnClientEvent:Connect(function()
		scheduleInventoryRefresh()
		scheduleEquipBestGear()
		scheduleEquipBestTitle()
		CraftSys.schedule()
	end))
end
if RM.LevelUp and RM.LevelUp:IsA("RemoteEvent") then
	track(RM.LevelUp.OnClientEvent:Connect(function()
		scheduleEquipBestGear()
		scheduleEquipBestTitle()
		CraftSys.schedule()
	end))
end
track(LocalPlayer:GetAttributeChangedSignal("Coins"):Connect(function()
	if autoCraftBest then
		CraftSys.schedule()
	end
end))
track(LocalPlayer:GetAttributeChangedSignal("TitleCount"):Connect(scheduleEquipBestTitle))

track(LocalPlayer.CharacterAdded:Connect(bindMyCharacter))
track(LocalPlayer:GetAttributeChangedSignal("Mining"):Connect(updateStatsUI))
track(LocalPlayer:GetAttributeChangedSignal("SkillBar"):Connect(rebuildSkillBar))
track(LocalPlayer:GetAttributeChangedSignal("SkillBar2"):Connect(rebuildSkillBar))
track(LocalPlayer:GetAttributeChangedSignal("SkillPreset"):Connect(rebuildSkillBar))
track(LocalPlayer:GetAttributeChangedSignal("SkillLevels"):Connect(function()
	rebuildSkillLevels()
	table.clear(skillRetryAt)
end))
track(LocalPlayer:GetAttributeChangedSignal("SP"):Connect(checkSpPotion))
track(LocalPlayer:GetAttributeChangedSignal("MaxSP"):Connect(checkSpPotion))
track(LocalPlayer:GetAttributeChangedSignal("Zone"):Connect(updateStatsUI))
track(LocalPlayer:GetAttributeChangedSignal("Coins"):Connect(updateStatsUI))
track(LocalPlayer:GetAttributeChangedSignal("Level"):Connect(updateStatsUI))
track(LocalPlayer:GetAttributeChangedSignal("JobLevel"):Connect(updateStatsUI))

-- Periodic dashboard refresh (session timer, rates, materials).
task.spawn(function()
	while not unloaded do
		task.wait(1)
		updateStatsUI()
	end
end)

do
	local function bindDefeatPanel(root: Instance?)
		if not (root and root:IsA("GuiBase2d")) then
			return
		end
		local dp = root.Name == "DefeatPanel" and root or root:FindFirstChild("DefeatPanel", true)
		if dp and dp:IsA("GuiObject") and Timers.defeatPanelBound ~= dp then
			Timers.defeatPanelBound = dp
			track(dp:GetPropertyChangedSignal("Visible"):Connect(tryRespawnToTown))
		end
	end
	local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
	if pg then
		bindDefeatPanel(pg:FindFirstChild("DefeatGui"))
		-- DefeatGui spawns after join on some clients; bind its DefeatPanel when it appears.
		track(pg.DescendantAdded:Connect(function(d)
			if d.Name == "DefeatPanel" and d:IsA("GuiObject") then
				bindDefeatPanel(d)
			end
		end))
	end
end

-- Security Check watcher: detect the anti-bot dialog, pause, and resume after you solve it.
-- Detection only - never reads/types/submits the code.
local function watchSecurityGui(guiObj: Instance?)
	if not (guiObj and guiObj:IsA("GuiBase2d")) then
		return
	end
	-- ScreenGui is GuiBase2d, not GuiObject: only GuiObjects carry Visible/AbsolutePosition.
	-- Never clear securityWatchConns here; the pg.ChildAdded/ChildRemoved hooks stay live.
	if guiObj:IsA("GuiObject") then
		table.insert(securityWatchConns, guiObj:GetPropertyChangedSignal("Visible"):Connect(updateSecurityCheckState))
		table.insert(securityWatchConns, guiObj:GetPropertyChangedSignal("AbsolutePosition"):Connect(updateSecurityCheckState))
	elseif guiObj:IsA("ScreenGui") then
		table.insert(securityWatchConns, guiObj:GetPropertyChangedSignal("Enabled"):Connect(updateSecurityCheckState))
	end
end

do
	local function hookSecurityWatch()
		local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
		if not pg then
			return
		end
		local function onChild(child: Instance)
			if child:IsA("GuiBase2d") then
				watchSecurityGui(child)
				updateSecurityCheckState()
			end
		end
		for _, child in ipairs(pg:GetChildren()) do
			onChild(child)
		end
		table.insert(securityWatchConns, pg.ChildAdded:Connect(onChild))
		-- CaptchaClient closes by destroying its ScreenGui; without this the
		-- paused state stuck true after the dialog vanished.
		table.insert(securityWatchConns, pg.ChildRemoved:Connect(updateSecurityCheckState))
	end
	hookSecurityWatch()
	task.spawn(function()
		task.wait(2)
		if not unloaded then
			updateSecurityCheckState()
		end
	end)
end

-- =========================================================================
-- Anti-Detect / Anti-Ban (always on, hook-free)
-- Mirrors the Headliner / Alkedion layer shape against Runegard's own
-- detection surface (ClientPulse input/yaw telemetry + Security Check):
--   Flag Shield   - synthesizes genuine UserInputService events through
--                   VirtualInputManager (key taps + zero-delta mouse moves)
--                   so ClientPulse always reports a human input cadence. No
--                   hooks and no camera movement.
--   Silent Guard  - effective tween speed stays under the known Security
--                   Check trigger band, swing timing gets jitter, and the
--                   script never writes fake attributes on LocalPlayer.
--   Captcha Solve - reads the visible glyphs off the game's own Security
--                   Check dialog and answers through its real TextBox +
--                   Enter path (remote fallback) with human pacing.
--   Panic Lockdown- Jailed=true (LocalPlayer or character) kills every
--                   automation feature and hides the UI until cleared.
-- State lives in Timers.antiDetect; zero new top-level locals.
-- =========================================================================
Timers.runAntiDetect = function(AD)
	Timers.antiDetect = AD
	AD.stopped = false
	AD.panic = false
	AD.autoLock = false
	AD.solving = false
	AD.captchaGaveUp = false
	AD.solvedCount = 0
	ENV.__RunegardAntiDetect = AD

	local VIM = game:GetService("VirtualInputManager")
	local UIS = game:GetService("UserInputService")
	local rnd = math.random

	local function stop()
		AD.stopped = true
		if ENV.__RunegardAntiDetect == AD then
			ENV.__RunegardAntiDetect = nil
		end
	end
	AD.stop = stop

	local function sendKey(code, down)
		pcall(function()
			VIM:SendKeyEvent(down, code, false, game)
		end)
	end

	local function moveMouseAt(x, y)
		pcall(function()
			VIM:SendMouseMoveEvent(x, y, game)
		end)
	end

	-- Flag Shield: continuous humanized input pulse (no camera movement).
	task.spawn(function()
		local nextMove = os.clock() + 0.25
		local nextKey = os.clock() + 0.9
		while not unloaded and not AD.stopped do
			local now = os.clock()
			if now >= nextMove then
				nextMove = now + 0.22 + rnd() * 0.7
				local p = UIS:GetMouseLocation()
				moveMouseAt(math.floor(p.X), math.floor(p.Y))
			end
			if now >= nextKey then
				nextKey = now + 0.9 + rnd() * 2.4
				sendKey(Enum.KeyCode.F13, true)
				task.wait(0.04 + rnd() * 0.07)
				sendKey(Enum.KeyCode.F13, false)
			end
			task.wait(0.05)
		end
	end)

	-- Captcha Solver helpers.
	local function collectCode(root)
		local list = {}
		for _, d in ipairs(root:GetDescendants()) do
			if d:IsA("TextLabel") and d.Name == "g" and d.Visible then
				local t = d.Text
				if type(t) == "string" and t ~= "" then
					list[#list + 1] = { x = d.Position.X.Scale, ax = d.AbsolutePosition.X, t = t }
				end
			end
		end
		table.sort(list, function(a, b)
			if a.x == b.x then
				return a.ax < b.ax
			end
			return a.x < b.x
		end)
		local parts = {}
		for _, item in ipairs(list) do
			parts[#parts + 1] = item.t
		end
		return table.concat(parts)
	end

	local function captchaRoot()
		local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
		if not pg then
			return nil
		end
		local sg = pg:FindFirstChild("SecurityCheck")
		if sg and sg.Parent then
			return sg
		end
		local g = securityCheckGui
		if g and g.Parent then
			while g and g.Parent and not g:IsA("ScreenGui") do
				g = g.Parent
			end
			if g and g:IsA("ScreenGui") and g.Parent == pg then
				return g
			end
		end
		return nil
	end

	local function findTextBox(root)
		for _, d in ipairs(root:GetDescendants()) do
			if d:IsA("TextBox") then
				return d
			end
		end
		return nil
	end

	local function hasWrongText(root)
		for _, d in ipairs(root:GetDescendants()) do
			if d:IsA("TextLabel") and d.Visible then
				local t = d.Text or ""
				if string.find(t, "Wrong", 1, true) or string.find(t, "wrong", 1, true) then
					return true
				end
			end
		end
		return false
	end

	AD.solveCaptcha = function()
		for attempt = 1, 3 do
			if unloaded or AD.stopped or not securityCheckActive then
				return true
			end
			local root = captchaRoot()
			if not (root and root.Parent) then
				return true
			end
			local box = findTextBox(root)
			local code = collectCode(root)
			if not box or #code == 0 then
				task.wait(0.35)
			else
				if attempt == 1 then
					task.wait(0.85 + rnd() * 1.25)
				elseif attempt == 2 then
					task.wait(0.45 + rnd() * 0.55)
					local refreshBtn = nil
					for _, d in ipairs(root:GetDescendants()) do
						if d:IsA("TextButton") and d.Visible and (d.Text == "New code" or d.Text == "Refresh") then
							refreshBtn = d
							break
						end
					end
					if refreshBtn and type(firesignal) == "function" then
						pcall(firesignal, refreshBtn.Activated)
						task.wait(0.7 + rnd() * 0.5)
					end
				else
					task.wait(0.35 + rnd() * 0.4)
				end
				if unloaded or AD.stopped or not securityCheckActive then
					return true
				end
				root = captchaRoot()
				if not (root and root.Parent) then
					return true
				end
				box = findTextBox(root)
				code = collectCode(root)
				if box and #code > 0 then
					pcall(function()
						box:CaptureFocus()
					end)
					task.wait(0.12 + rnd() * 0.14)
					box.Text = code
					task.wait(0.32 + rnd() * 0.55)
					sendKey(Enum.KeyCode.Return, true)
					task.wait(0.05 + rnd() * 0.05)
					sendKey(Enum.KeyCode.Return, false)
					local deadline = os.clock() + 1.8
					while os.clock() < deadline and not unloaded and not AD.stopped do
						if not root.Parent then
							return true
						end
						if not securityCheckActive then
							return true
						end
						task.wait(0.08)
					end
				end
			end
			if not securityCheckActive then
				return true
			end
			if root and root.Parent and hasWrongText(root) then
				task.wait(0.25 + rnd() * 0.35)
			end
		end
		-- Fallback: direct remote answer + replicate CaptchaClient close().
		local root = captchaRoot()
		if root and root.Parent then
			local code = collectCode(root)
			local remotes = ReplicatedStorage:FindFirstChild("Remotes")
			local ca = remotes and remotes:FindFirstChild("CaptchaAnswer")
			if ca and ca:IsA("RemoteFunction") and #code > 0 then
				local ok, res = pcall(function()
					return ca:InvokeServer("answer", code)
				end)
				if ok and type(res) == "table" and res.done then
					pcall(function()
						root:Destroy()
					end)
					local pg = LocalPlayer:FindFirstChildOfClass("PlayerGui")
					if pg then
						for _, d in ipairs(pg:GetChildren()) do
							if d:IsA("ScreenGui") then
								d.Enabled = true
							end
						end
					end
					pcall(function()
						local ps = LocalPlayer:FindFirstChild("PlayerScripts")
						local pm = ps and ps:FindFirstChild("PlayerModule")
						if pm then
							require(pm):GetControls():Enable()
						end
					end)
					pcall(updateSecurityCheckState)
					AD.solvedCount += 1
					return true
				end
			end
		end
		return false
	end

	task.spawn(function()
		while not unloaded and not AD.stopped do
			task.wait(0.2)
			if securityCheckActive and not AD.captchaGaveUp then
				if not AD.solving then
					AD.solving = true
					task.spawn(function()
						local pok, solved = pcall(AD.solveCaptcha)
						AD.solving = false
						if pok and solved == true then
							AD.solvedCount += 1
						elseif securityCheckActive and not unloaded and not AD.stopped then
							AD.captchaGaveUp = true
							if UI.securityBanner then
								UI.securityBanner.Text = "SECURITY CHECK OPEN - solve it in-game (automation paused)"
							end
							setActionStatus("Current Action: Security Check - solve it manually!")
						end
					end)
				end
			elseif not securityCheckActive then
				AD.captchaGaveUp = false
			end
		end
	end)

	-- Panic Lockdown: Jailed=true kills automation + hides UI until cleared.
	local function jailedNow()
		if LocalPlayer:GetAttribute("Jailed") == true then
			return true
		end
		local ch = LocalPlayer.Character
		return ch ~= nil and ch:GetAttribute("Jailed") == true
	end

	local function panicOn()
		AD.panic = true
		pcall(function()
			setAutoFarm(false)
		end)
		pcall(function()
			setAutoMine(false)
		end)
		autoSkills = false
		autoHpPot = false
		autoSpPot = false
		pcall(TargetLock.Clear)
		if UI.screenGui then
			UI.screenGui.Enabled = false
		end
		-- Keep knob state truthful while the UI is hidden so nothing looks armed on unlock.
		pcall(refreshButtons)
	end

	local function panicOff()
		AD.panic = false
		if UI.screenGui then
			UI.screenGui.Enabled = true
		end
		pcall(refreshButtons)
		pcall(updateStatsUI)
		pcall(setActionStatus, "Current Action: Lockdown cleared - re-enable features")
	end

	task.spawn(function()
		while not unloaded and not AD.stopped do
			local jailed = jailedNow()
			if jailed and not AD.panic then
				AD.autoLock = true
				panicOn()
			elseif not jailed and AD.autoLock then
				AD.autoLock = false
				panicOff()
			end
			task.wait(0.35)
		end
	end)

	Timers.runAntiDetect = nil
end
Timers.runAntiDetect(Timers.antiDetect or {})

-- Initialize
seedKnownEnemies()
refreshInventory()
rebuildSkillLevels()
rebuildSkillBar()
applyAutoRunQueue()
bindMyCharacter(LocalPlayer.Character)
UI.switchTab("Home")
refreshButtons()
updateStatsUI()
if autoEquipBestGear then
	scheduleEquipBestGear()
end
if autoEquipBestTitle then
	scheduleEquipBestTitle()
end
if autoCraftBest then
	CraftSys.schedule()
end
if autoClaimGifts then
	tryClaimLoginGifts()
end
if Timers.autoLoadConfig and Timers.PF and Timers.PF.exists and Timers.PF.exists(Timers.profileSelected) then
	Timers.PF.apply(Timers.profileSelected, Timers.profiles[Timers.profileSelected])
end
end

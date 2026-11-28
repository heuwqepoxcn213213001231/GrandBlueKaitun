--[[
    Anime Champions X (GameId: 10778033190) — Marines Raid + Spirit User Hybrid Speedrun
    - Alternates 2x Marines Raid (configurable Tier & RaidsPerSpiritCycle) <-> Spirit User Overworld Boss
    - Auto-persists cycle & stats across teleports via queue_on_teleport + acx_marine_raid_session.json
    - Raid: Unit-centroid pack targeting, 80 studs/s CHAMPION_FLIGHT trigger, 0.12s ability spam, DPS card vote, free chests
    - Spirit User: InstantTP Team-Swap unit snap in Overworld + 5s chest claim + Cooldown/Missing-Boss fallbacks
    - Rich Discord Webhooks for both Raid runs and Spirit User runs (Shattered Earring X/100 progress bar)
    - Sleek draggable HUD with RUN/PAUSE, T-/T+, 3D ON/OFF, SPIRIT NOW buttons + F8 / RightControl hotkeys
]]

if not game:IsLoaded() then
    game.Loaded:Wait()
end

local EXPECTED_GAME_ID = 10778033190
if game.GameId ~= EXPECTED_GAME_ID then
    warn(string.format("[ACX Marine Raid] Expected GameId %d, got %d — aborting.", EXPECTED_GAME_ID, game.GameId))
    return
end

local env = (type(getgenv) == "function" and getgenv()) or _G
if type(env.__ACX_KAITUN_CLEANUP) == "function" then pcall(env.__ACX_KAITUN_CLEANUP) end
if type(env.__ACX_HUB_CLEANUP) == "function" then pcall(env.__ACX_HUB_CLEANUP) end
if type(env.__ACX_MARINE_RAID_CLEANUP) == "function" then pcall(env.__ACX_MARINE_RAID_CLEANUP) end

--// Configuration
local DEFAULT_CONFIG = {
    RaidBaseId = "marines",
    RaidTier = 11,
    FarmSpiritUser = true,
    RaidsPerSpiritCycle = 1,
    SpiritAreaId = "city",
    SpiritBossId = "spirit_user",
    SpiritMaxWaitSec = 60,
    MaxSpiritHops = 5,
    SpiritFightTimeoutSec = 90,
    EarringGoal = 100,
    WebhookUrl = "https://discord.com/api/webhooks/1366080424375484578/bEOLZbGrpt0PxLnnEZzDTdfIsaKYY5d-aibjymaWr02l6R1g10ezUzJv02J69P2oFWvu",
    HideUsernameInWebhook = false,
    AutoRetry = true,
    OpenVictoryChests = true,
    OpenKeyChests = false,
    OptimizeGraphics = true,
    FpsCap = 60,
    Disable3DRenderOnStart = false,
    Toggle3DKey = Enum.KeyCode.F8,
    ToggleHudKey = Enum.KeyCode.RightControl,
    AutoQueueOnTeleport = true,
    AntiAFK = true,
    CardPriority = {
        "second_wind",
        "giant_slayer",
        "overload",
        "quickcast",
        "elemental_fury",
        "killer_instinct",
        "showdown",
        "shackles",
        "grievous_wounds",
        "mend",
        "antidote",
        "steady_footing",
        "double_dose",
        "no_respite",
    },
}

local function resolveKeyCode(val: any, fallback: Enum.KeyCode): Enum.KeyCode
    if typeof(val) == "EnumItem" and val.EnumType == Enum.KeyCode then
        return val :: Enum.KeyCode
    elseif type(val) == "string" then
        local ok, kc = pcall(function() return (Enum.KeyCode :: any)[val] end)
        if ok and typeof(kc) == "EnumItem" then
            return kc :: Enum.KeyCode
        end
    end
    return fallback
end

local Config = {}
for k, v in pairs(DEFAULT_CONFIG) do Config[k] = v end
if type(env.ACXMarineRaidConfig) == "table" then
    for k, v in pairs(env.ACXMarineRaidConfig) do Config[k] = v end
end
Config.Toggle3DKey = resolveKeyCode(Config.Toggle3DKey, Enum.KeyCode.F8)
Config.ToggleHudKey = resolveKeyCode(Config.ToggleHudKey, Enum.KeyCode.RightControl)
env.ACXMarineRaidConfig = Config

--// Services
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CollectionService = game:GetService("CollectionService")
local HttpService = game:GetService("HttpService")
local Lighting = game:GetService("Lighting")
local Workspace = game:GetService("Workspace")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")
local UserInputService = game:GetService("UserInputService")
local VirtualUser = game:GetService("VirtualUser")
local CoreGui = game:GetService("CoreGui")

local LocalPlayer = Players.LocalPlayer
while not LocalPlayer do
    task.wait(0.1)
    LocalPlayer = Players.LocalPlayer
end

ReplicatedStorage:WaitForChild("Network", 30)
ReplicatedStorage:WaitForChild("Shared", 30)
ReplicatedStorage:WaitForChild("Config", 30)
ReplicatedStorage:WaitForChild("Client", 30)

--// Verified Game Modules
local Network = require(ReplicatedStorage.Network)
local Fusion = require(ReplicatedStorage.Packages.Fusion)
local peek = Fusion.peek

local ecsWorld = require(ReplicatedStorage.Shared.ecs.world)
local replicator = require(ReplicatedStorage.Client.replicator)
local Components = require(ReplicatedStorage.Shared.Components)
local Packs = require(ReplicatedStorage.Shared.combat.Packs)
local ChestClaimants = require(ReplicatedStorage.Shared.ChestClaimants)
local OverworldMode = require(ReplicatedStorage.Config.OverworldMode)

local ClientDataService = require(ReplicatedStorage.Client.services.ClientDataService)
local ClientLobbyService = require(ReplicatedStorage.Client.services.ClientLobbyService)
local ClientMatchResultsService = require(ReplicatedStorage.Client.services.ClientMatchResultsService)
local ClientUnitOrderService = require(ReplicatedStorage.Client.services.ClientUnitOrderService)
local ClientRosterService = require(ReplicatedStorage.Client.services.ClientRosterService)
local ClientSettingsService = require(ReplicatedStorage.Client.services.ClientSettingsService)
local UIGlobals = require(ReplicatedStorage.Client.services.ClientUIService.UIGlobals)

--// Session Persistence (keeps W/L and Raid<->Spirit cycle across teleports)
local SESSION_FILE = "acx_marine_raid_session.json"
local Session = {
    wins = 0,
    losses = 0,
    raidsSinceSpirit = 0,
    pendingSpiritUser = false,
    spiritKills = 0,
    earringsGained = 0,
    lastSpiritTime = 0,
    spiritHopCount = 0,
    visitedJobIds = {} :: { string },
}

if type(readfile) == "function" then
    local ok, raw = pcall(readfile, SESSION_FILE)
    if ok and type(raw) == "string" and #raw > 2 then
        local okDec, dec = pcall(function() return HttpService:JSONDecode(raw) end)
        if okDec and type(dec) == "table" then
            Session.wins = tonumber(dec.wins) or 0
            Session.losses = tonumber(dec.losses) or 0
            Session.raidsSinceSpirit = tonumber(dec.raidsSinceSpirit) or 0
            Session.pendingSpiritUser = dec.pendingSpiritUser == true
            Session.spiritKills = tonumber(dec.spiritKills) or 0
            Session.earringsGained = tonumber(dec.earringsGained) or 0
            Session.lastSpiritTime = tonumber(dec.lastSpiritTime) or 0
            Session.spiritHopCount = tonumber(dec.spiritHopCount) or 0
            if type(dec.visitedJobIds) == "table" then
                for _, jid in ipairs(dec.visitedJobIds) do
                    if type(jid) == "string" then
                        table.insert(Session.visitedJobIds, jid)
                    end
                end
            end
        end
    end
end

local function saveSession()
    if type(writefile) == "function" then
        pcall(function() writefile(SESSION_FILE, HttpService:JSONEncode(Session)) end)
    end
end

--// State & Cleanup
local State = {
    running = true,
    paused = false,
    phase = "Init",
    detail = "Waiting for data...",
    connections = {},
    claimedDrops = {},
    openedChests = {},
    lockedPack = nil,
    lastEngagePack = nil,
    lastEngageAt = 0,
    lastCardVote = nil,
    lastCardVoteAt = 0,
    lastReadyFire = 0,
    inResults = false,
    raidTimerStarted = false,
    phoneActive = false,
    hudMinimized = false,
    spiritFighting = false,
    spiritChestCooldown = 0,
    spiritCooldownAt = 0,
    savedMainTeam = nil :: { string }?,
    runStartTime = os.clock(),
    startGems = 0,
    startGold = 0,
    startMedals = 0,
    startTokens = 0,
    aliveEnemies = 0,
    unitDist = 0,
    render3d = not Config.Disable3DRenderOnStart,
    hudVisible = true,
    hudGui = nil :: ScreenGui?,
    queued = false,
}
env.__ACX_MARINE_RAID_STATE = State

local function cleanup()
    State.running = false
    State.spiritFighting = false
    for _, c in ipairs(State.connections) do
        pcall(function() c:Disconnect() end)
    end
    table.clear(State.connections)
    if State.savedMainTeam and #State.savedMainTeam > 0 then
        pcall(function() Network.SetEquippedChampions:FireServer(State.savedMainTeam) end)
        State.savedMainTeam = nil
    end
    pcall(function() RunService:Set3dRenderingEnabled(true) end)
    if State.hudGui then
        pcall(function() State.hudGui:Destroy() end)
        State.hudGui = nil
    end
end
env.__ACX_MARINE_RAID_CLEANUP = cleanup

--// Auto Queue On Teleport (no autoexec required)
local function enqueueSelf(force: boolean?)
    if not Config.AutoQueueOnTeleport or (State.queued and not force) then return end
    local qFn = (type(queue_on_teleport) == "function" and queue_on_teleport)
        or (type(queueonteleport) == "function" and queueonteleport)
        or (type(syn) == "table" and syn.queue_on_teleport)
        or (type(fluxus) == "table" and fluxus.queue_on_teleport)
    if not qFn then return end
    State.queued = true
    local cfgJson = HttpService:JSONEncode({
        RaidBaseId = Config.RaidBaseId,
        RaidTier = Config.RaidTier,
        FarmSpiritUser = Config.FarmSpiritUser,
        RaidsPerSpiritCycle = Config.RaidsPerSpiritCycle,
        SpiritAreaId = Config.SpiritAreaId,
        SpiritBossId = Config.SpiritBossId,
        SpiritMaxWaitSec = Config.SpiritMaxWaitSec,
        MaxSpiritHops = Config.MaxSpiritHops,
        SpiritFightTimeoutSec = Config.SpiritFightTimeoutSec,
        EarringGoal = Config.EarringGoal,
        WebhookUrl = Config.WebhookUrl,
        HideUsernameInWebhook = Config.HideUsernameInWebhook,
        AutoRetry = Config.AutoRetry,
        OpenVictoryChests = Config.OpenVictoryChests,
        OpenKeyChests = Config.OpenKeyChests,
        OptimizeGraphics = Config.OptimizeGraphics,
        FpsCap = Config.FpsCap,
        Disable3DRenderOnStart = Config.Disable3DRenderOnStart,
        Toggle3DKey = Config.Toggle3DKey.Name,
        ToggleHudKey = Config.ToggleHudKey.Name,
        AutoQueueOnTeleport = Config.AutoQueueOnTeleport,
        AntiAFK = Config.AntiAFK,
        CardPriority = Config.CardPriority,
    })
    local payload = string.format([[
        repeat task.wait(0.2) until game:IsLoaded()
        local HttpService = game:GetService("HttpService")
        local env = (type(getgenv) == "function" and getgenv()) or _G
        env.ACXMarineRaidConfig = HttpService:JSONDecode(%q)
        if type(readfile) == "function" then
            local ok, src = pcall(readfile, "acx_raid_marine.luau")
            if ok and type(src) == "string" and #src > 0 then
                local fn = loadstring(src, "@acx_raid_marine.luau")
                if fn then task.spawn(fn) end
            end
        end
    ]], cfgJson)
    pcall(qFn, payload)
end

if Config.AutoQueueOnTeleport then
    local tpConn = LocalPlayer.OnTeleport:Connect(function(tpState)
        if tpState == Enum.TeleportState.Started then enqueueSelf() end
    end)
    table.insert(State.connections, tpConn)
    enqueueSelf()
end

--// OverworldBoss_ChestCooldown listener
pcall(function()
    local sig = Network.OverworldBoss_ChestCooldown
    if sig and sig.OnClientEvent then
        table.insert(State.connections, sig.OnClientEvent:Connect(function(bossId, remainingSec)
            if bossId == nil or bossId == Config.SpiritBossId then
                State.spiritChestCooldown = tonumber(remainingSec) or 300
                State.spiritCooldownAt = os.clock()
            end
        end))
    end
end)

--// Wait for ClientDataService
ClientDataService.WaitUntilReady()
while State.running and peek(ClientDataService.Status) ~= "ready" do
    task.wait(0.15)
end
if not State.running then return end

--// Data & Format Helpers
local function getItems(): { [string]: number }
    return peek(ClientDataService.Fusion.Items) or {}
end

local function snapshotRunStart()
    local items = getItems()
    State.runStartTime = os.clock()
    State.startGems = items.gems or 0
    State.startGold = items.gold or 0
    State.startMedals = items.raid_medal or 0
    State.startTokens = items.trait_tokens or 0
    State.lastCardVote = nil
    State.lastCardVoteAt = 0
    State.raidTimerStarted = false
    table.clear(State.openedChests)
end
snapshotRunStart()

local function fmtComma(n: number): string
    local s = tostring(math.floor(n + 0.5))
    while true do
        local k
        s, k = string.gsub(s, "^(-?%d+)(%d%d%d)", "%1,%2")
        if k == 0 then break end
    end
    return s
end

local function fmtShort(n: number): string
    if n >= 1e9 then return string.format("%.2fB", n / 1e9)
    elseif n >= 1e6 then return string.format("%.2fM", n / 1e6)
    elseif n >= 1e3 then return string.format("%.1fK", n / 1e3)
    end
    return fmtComma(n)
end

local function fmtDur(sec: number): string
    local s = math.max(0, math.floor(sec + 0.5))
    return string.format("%d:%02d", math.floor(s / 60), s % 60)
end

local function buildProgressBar(current: number, goal: number, width: number): string
    local g = math.max(1, goal)
    local ratio = math.clamp(current / g, 0, 1)
    local filled = math.floor(ratio * width + 0.5)
    local empty = math.max(0, width - filled)
    return string.format("[%s%s] %s/%s (%d%%)",
        string.rep("█", filled),
        string.rep("░", empty),
        fmtComma(current),
        fmtComma(g),
        math.floor(ratio * 100 + 0.5)
    )
end

--// Discord Webhook Senders
local function getHttpRequest()
    if type(request) == "function" then return request
    elseif type(http_request) == "function" then return http_request
    elseif type(http) == "table" and type(http.request) == "function" then return http.request
    elseif type(syn) == "table" and type(syn.request) == "function" then return syn.request
    end
    return nil
end

local function postWebhook(payload: table)
    if not Config.WebhookUrl or Config.WebhookUrl == "" then return end
    local httpReq = getHttpRequest()
    if not httpReq then return end
    task.spawn(function()
        pcall(httpReq, {
            Url = Config.WebhookUrl,
            Method = "POST",
            Headers = { ["Content-Type"] = "application/json" },
            Body = HttpService:JSONEncode(payload),
        })
    end)
end

local function sendRaidWebhook(isVictory: boolean, durationSec: number, dGems: number, dMedals: number, dGold: number)
    local items = getItems()
    local totalRuns = math.max(1, Session.wins + Session.losses)
    local wr = math.floor((Session.wins / totalRuns) * 100 + 0.5)

    postWebhook({
        username = "REBASE Marine Raid",
        embeds = {
            {
                title = isVictory and "Victory — Marines Raid" or "Defeat — Marines Raid",
                color = isVictory and 3066993 or 15158332,
                fields = {
                    {
                        name = "Raid",
                        value = string.format("**Marines (Tier %d)**", Config.RaidTier),
                        inline = true,
                    },
                    {
                        name = "Run",
                        value = string.format(
                            "• **Duration**: %s\n• **Session**: %dW · %dL (%d%% WR)",
                            fmtDur(durationSec), Session.wins, Session.losses, wr
                        ),
                        inline = true,
                    },
                    {
                        name = "Rewards",
                        value = string.format(
                            "• **Gems**: +%s\n• **Raid Medals**: +%s\n• **Gold**: +%s",
                            fmtComma(math.max(0, dGems)),
                            fmtComma(math.max(0, dMedals)),
                            fmtComma(math.max(0, dGold))
                        ),
                        inline = true,
                    },
                    {
                        name = "Resources",
                        value = string.format(
                            "• **Gold**: %s\n• **Gems**: %s\n• **Medals**: %s\n• **Earrings**: %s/%s",
                            fmtShort(items.gold or 0),
                            fmtComma(items.gems or 0),
                            fmtComma(items.raid_medal or 0),
                            fmtComma(items.shattered_earring or 0),
                            fmtComma(Config.EarringGoal)
                        ),
                        inline = true,
                    },
                },
                footer = { text = "Anime Champions X • Marines + Spirit Hybrid" },
                timestamp = DateTime.now():ToIsoDate(),
            },
        },
    })
end

local function sendSpiritWebhook(statusTitle: string, colorInt: number, durationSec: number, dEarrings: number, dFruit: number, dGems: number, dGold: number, noteText: string?)
    local items = getItems()
    local earrings = items.shattered_earring or 0
    local progressStr = buildProgressBar(earrings, Config.EarringGoal, 12)

    local desc = string.format("**Awakened Sorcerer Evo Progress**\n`%s`", progressStr)
    if noteText and noteText ~= "" then
        desc = desc .. "\n" .. noteText
    end

    postWebhook({
        username = "REBASE Spirit User",
        embeds = {
            {
                title = statusTitle,
                description = desc,
                color = colorInt,
                fields = {
                    {
                        name = "Boss Run",
                        value = string.format(
                            "• **Boss**: Spirit User (`city`)\n• **Duration**: %s",
                            fmtDur(durationSec)
                        ),
                        inline = false,
                    },
                    {
                        name = "Drops",
                        value = string.format(
                            "• **Shattered Earrings**: +%s\n• **City Fruit**: +%s\n• **Gems**: +%s\n• **Gold**: +%s",
                            fmtComma(math.max(0, dEarrings)),
                            fmtComma(math.max(0, dFruit)),
                            fmtComma(math.max(0, dGems)),
                            fmtComma(math.max(0, dGold))
                        ),
                        inline = true,
                    },
                    {
                        name = "Inventory",
                        value = string.format(
                            "• **Shattered Earrings**: %s\n• **City Fruit**: %s\n• **Gems**: %s\n• **Gold**: %s",
                            fmtComma(earrings),
                            fmtComma(items.city_fruit or 0),
                            fmtComma(items.gems or 0),
                            fmtShort(items.gold or 0)
                        ),
                        inline = true,
                    },
                },
                footer = { text = "Anime Champions X • Spirit User Overworld" },
                timestamp = DateTime.now():ToIsoDate(),
            },
        },
    })
end

--// Graphics & FPS Optimization
if Config.OptimizeGraphics then
    pcall(function() ClientSettingsService.SetAfkMode(true) end)
    pcall(function()
        settings().Rendering.QualityLevel = Enum.QualityLevel.Level01
        if Config.FpsCap and Config.FpsCap > 0 and type(setfpscap) == "function" then
            setfpscap(Config.FpsCap)
        end
    end)
    pcall(function()
        Lighting.GlobalShadows = false
        Lighting.FogEnd = 9e9
        for _, inst in ipairs(Lighting:GetChildren()) do
            if inst:IsA("PostEffect") then inst.Enabled = false end
        end
        local terrain = Workspace:FindFirstChildOfClass("Terrain")
        if terrain then
            terrain.WaterWaveSize = 0
            terrain.WaterWaveSpeed = 0
            terrain.WaterReflectance = 0
            terrain.WaterTransparency = 0
        end
    end)
    local function stripFx(inst: Instance)
        if inst:IsA("ParticleEmitter") or inst:IsA("Trail") or inst:IsA("Beam")
            or inst:IsA("Fire") or inst:IsA("Smoke") or inst:IsA("Sparkles") then
            inst.Enabled = false
        elseif inst:IsA("Sound") then
            inst.Volume = 0
        elseif inst:IsA("BasePart") then
            inst.CastShadow = false
        end
    end
    task.spawn(function()
        for i, inst in ipairs(Workspace:GetDescendants()) do
            if not State.running then break end
            pcall(stripFx, inst)
            if i % 500 == 0 then task.wait() end
        end
    end)
    table.insert(State.connections, Workspace.DescendantAdded:Connect(function(inst)
        if State.running then pcall(stripFx, inst) end
    end))
end

pcall(function() RunService:Set3dRenderingEnabled(State.render3d) end)
table.insert(State.connections, UserInputService.InputBegan:Connect(function(input, gp)
    if not gp and input.KeyCode == Config.Toggle3DKey then
        State.render3d = not State.render3d
        pcall(function() RunService:Set3dRenderingEnabled(State.render3d) end)
    end
end))

table.insert(State.connections, LocalPlayer.Idled:Connect(function()
    if Config.AntiAFK then
        pcall(function()
            VirtualUser:CaptureController()
            VirtualUser:ClickButton2(Vector2.new(0, 0))
        end)
    end
end))

--// Character, ECS & Max-Speed Combat Engine
local function getCharacterParts(): (Model?, BasePart?)
    local char = LocalPlayer.Character
    if not char then return nil, nil end
    local root = char:FindFirstChild("HumanoidRootPart") or char.PrimaryPart
    if root and not root:IsA("BasePart") then root = nil end
    return char, root :: BasePart?
end

local function getMyUnitsCentroid(): Vector3?
    if not ecsWorld then return nil end
    local myEnt = nil
    pcall(function()
        for ent, plr in ecsWorld:query(Components.Player) do
            if plr == LocalPlayer then myEnt = ent; break end
        end
    end)
    if not myEnt then return nil end
    local okP, myPack = pcall(Packs.ownedPack, myEnt)
    if not okP or not myPack then return nil end
    local okC, cen = pcall(Packs.activeCentroid, myPack)
    return (okC and typeof(cen) == "Vector3") and cen or nil
end

local function getActiveRosterUids(): { string }
    local roster = peek(ClientRosterService.ActiveRoster)
    if type(roster) == "table" and #roster > 0 then
        local out = {}
        for _, u in ipairs(roster) do
            if type(u) == "table" and u.uid then table.insert(out, u.uid)
            elseif type(u) == "string" then table.insert(out, u) end
        end
        if #out > 0 then return out end
    end
    return peek(ClientDataService.Fusion.EquippedChampions) or {}
end

-- InstantTP Team-Swap Unit Respawn in Overworld (snaps units straight onto target in ~0.4s)
local function instantTeleportUnitsTo(targetPos: Vector3): boolean
    local combatState = LocalPlayer:GetAttribute("OverworldCombatState")
    if combatState ~= "out" then return false end
    if peek(UIGlobals.TeamChangeBlock) ~= nil then return false end

    local equipped = peek(ClientDataService.Fusion.EquippedChampions) or {}
    if #equipped == 0 then return false end

    local mainTeam = {}
    local eqSet = {}
    for _, uid in ipairs(equipped) do
        table.insert(mainTeam, uid)
        eqSet[uid] = true
    end

    local allChamps = peek(ClientDataService.Fusion.Champions) or {}
    local spareUid: string? = nil
    for uid in pairs(allChamps) do
        if type(uid) == "string" and not eqSet[uid] then
            spareUid = uid
            break
        end
    end
    if not spareUid then return false end

    local char = LocalPlayer.Character
    if not char then return false end

    State.savedMainTeam = mainTeam
    pcall(function() char:PivotTo(CFrame.new(targetPos + Vector3.new(0, 2.5, 0))) end)
    pcall(function() Network.SetEquippedChampions:FireServer({ spareUid }) end)
    task.wait(0.18)
    pcall(function() char:PivotTo(CFrame.new(targetPos + Vector3.new(0, 2.5, 0))) end)
    pcall(function() Network.SetEquippedChampions:FireServer(mainTeam) end)
    State.savedMainTeam = nil
    task.wait(0.22)
    return true
end

-- Frame-tight ability rotation (0.10s loop in Raid or Spirit User fight)
task.spawn(function()
    while State.running do
        local gm = peek(UIGlobals.GamemodeId)
        local shouldCast = (gm == "raid" and State.aliveEnemies > 0 and State.unitDist <= 65)
            or (State.spiritFighting and State.aliveEnemies > 0 and State.unitDist <= 55)
        if not State.paused and shouldCast then
            for _, uid in ipairs(getActiveRosterUids()) do
                local ok = pcall(ClientUnitOrderService.ActivateAbility, uid)
                if not ok then
                    pcall(function() Network.UseChampionAbility:FireServer(uid) end)
                end
            end
        end
        task.wait(0.10)
    end
end)

-- Instant drop collector (0.15s loop)
task.spawn(function()
    while State.running do
        if not State.paused and ecsWorld then
            local now = os.clock()
            pcall(function()
                for _, _, dropInfo in ecsWorld:query(Components.Position, Components.DropInfo):with(Components.Drop) do
                    if dropInfo and dropInfo.id ~= nil then
                        local prev = State.claimedDrops[dropInfo.id]
                        if now >= (dropInfo.pickupAt or 0) and (not prev or now - prev > 2.5) then
                            State.claimedDrops[dropInfo.id] = now
                            Network.ClaimDrop:FireServer(dropInfo.id)
                        end
                    end
                end
            end)
        end
        task.wait(0.15)
    end
end)

-- Find optimal next enemy pack measured from UNITS' centroid (prioritizing Marine Phone)
local function findFastestRaidPack(): (number?, Vector3?, boolean)
    if not ecsWorld then
        State.phoneActive = false
        return nil, nil, false
    end
    local unitCen = getMyUnitsCentroid()
    local _, root = getCharacterParts()
    local refPos = unitCen or (root and root.Position) or Vector3.zero

    local packs = {}
    local alive = 0
    local phoneFound = false
    pcall(function()
        for ent, pos, team in ecsWorld:query(Components.Position, Components.Team):with(Components.Targetable):without(Components.Sealed) do
            if team == "enemy" then
                local hp = ecsWorld:get(ent, Components.CurrentHealth)
                if (hp == nil or hp > 0) and not ecsWorld:has(ent, Components.Unhurtable) then
                    local packEnt = (Packs.packOf and Packs.packOf(ent)) or ent
                    local srvPack = replicator and replicator:get_server_entity(packEnt)
                    if srvPack then
                        alive = alive + 1
                        local entry = packs[packEnt]
                        if not entry then
                            entry = { packEnt = packEnt, srvPack = srvPack, sumPos = Vector3.zero, count = 0, bonus = 0, isPhone = false }
                            packs[packEnt] = entry
                        end
                        entry.sumPos = entry.sumPos + pos
                        entry.count = entry.count + 1
                        local charId = ecsWorld:get(ent, Components.Character)
                        if charId == "marine_phone" then
                            entry.bonus = math.max(entry.bonus, 12000)
                            entry.isPhone = true
                            phoneFound = true
                        elseif charId == "marine_cannoneer" then
                            entry.bonus = math.max(entry.bonus, 8000)
                        elseif charId == "marine_rifleman" then
                            entry.bonus = math.max(entry.bonus, 5000)
                        elseif Components.FeaturedEnemy and ecsWorld:has(ent, Components.FeaturedEnemy) then
                            entry.bonus = math.max(entry.bonus, 2500)
                        end
                    end
                end
            end
        end
    end)

    State.aliveEnemies = alive
    State.phoneActive = phoneFound
    local bestSrv, bestCen, bestIsPhone = nil, nil, false
    local bestScore = -math.huge
    for _, entry in pairs(packs) do
        local cen = (Packs.activeCentroid and Packs.activeCentroid(entry.packEnt)) or (entry.sumPos / math.max(1, entry.count))
        local distFromUnits = (cen - refPos).Magnitude
        local score = entry.bonus - distFromUnits
        if State.lockedPack == entry.srvPack then
            score = score + 1800
        end
        if score > bestScore then
            bestScore = score
            bestSrv = entry.srvPack
            bestCen = cen
            bestIsPhone = entry.isPhone
        end
    end
    return bestSrv, bestCen, bestIsPhone
end

-- Find Spirit User entity in Overworld ("city")
local function findSpiritUserBoss(): (number?, Vector3?)
    if not ecsWorld then return nil, nil end
    local foundSrv, foundPos = nil, nil
    pcall(function()
        for ent, pos, team in ecsWorld:query(Components.Position, Components.Team):with(Components.Targetable):without(Components.Sealed) do
            if team == "enemy" then
                local charId = ecsWorld:get(ent, Components.Character)
                if charId == Config.SpiritBossId then
                    local hp = ecsWorld:get(ent, Components.CurrentHealth)
                    if (hp == nil or hp > 0) and not ecsWorld:has(ent, Components.Unhurtable) then
                        local packEnt = (Packs.packOf and Packs.packOf(ent)) or ent
                        local srvPack = replicator and replicator:get_server_entity(packEnt)
                        if srvPack then
                            foundSrv = srvPack
                            foundPos = pos
                            break
                        end
                    end
                end
            end
        end
    end)
    return foundSrv, foundPos
end

local function getSpiritCampPosition(): Vector3
    for _, inst in ipairs(CollectionService:GetTagged("OverworldCampMarker")) do
        if inst:GetAttribute("CampId") == Config.SpiritBossId then
            local ok, cf = pcall(function() return inst:IsA("Model") and inst:GetPivot() or inst.CFrame end)
            if ok and typeof(cf) == "CFrame" then
                return cf.Position
            end
        end
    end
    return Vector3.new(7487, 90, 8193)
end

-- Reads exact OverworldBossRespawn billboard/part attributes from ReplicatedStorage.Client.tags.OverworldBossRespawn
local function getSpiritRespawnSecondsLeft(): number?
    for _, inst in ipairs(CollectionService:GetTagged("OverworldBossRespawn")) do
        if inst:GetAttribute(OverworldMode.BossWorldAttribute) == Config.SpiritAreaId
            and inst:GetAttribute(OverworldMode.BossCampAttribute) == Config.SpiritBossId then
            local respawnAt = inst:GetAttribute(OverworldMode.BossRespawnAtAttribute)
            if type(respawnAt) == "number" then
                return math.max(0, math.ceil(respawnAt - Workspace:GetServerTimeNow()))
            end
        end
    end
    return nil
end

local function hopLowPlayerServer(reasonSec: number?): boolean
    local httpReq = getHttpRequest()
    if not httpReq then return false end

    local visited = {}
    for _, jid in ipairs(Session.visitedJobIds) do
        visited[jid] = true
    end
    if type(game.JobId) == "string" and game.JobId ~= "" then
        visited[game.JobId] = true
    end

    local candidates = {}
    local cursor: string? = nil
    for _ = 1, 2 do
        local url = string.format(
            "https://games.roblox.com/v1/games/%d/servers/Public?sortOrder=Asc&limit=100%s",
            game.PlaceId,
            cursor and ("&cursor=" .. HttpService:UrlEncode(cursor)) or ""
        )
        local ok, resp = pcall(httpReq, { Url = url, Method = "GET" })
        if not ok or type(resp) ~= "table" or type(resp.Body) ~= "string" then
            break
        end
        local okDec, data = pcall(function() return HttpService:JSONDecode(resp.Body) end)
        if not okDec or type(data) ~= "table" or type(data.data) ~= "table" then
            break
        end
        for _, srv in ipairs(data.data) do
            if type(srv) == "table" and type(srv.id) == "string" and not visited[srv.id] then
                local playing = tonumber(srv.playing) or 0
                local maxP = tonumber(srv.maxPlayers) or 12
                if playing > 0 and playing < maxP then
                    table.insert(candidates, { id = srv.id, playing = playing })
                end
            end
        end
        if #candidates > 0 then break end
        cursor = type(data.nextPageCursor) == "string" and data.nextPageCursor ~= "" and data.nextPageCursor or nil
        if not cursor then break end
    end

    if #candidates == 0 then
        return false
    end

    table.sort(candidates, function(a, b) return a.playing < b.playing end)
    local topN = math.min(3, #candidates)
    local chosen = candidates[math.random(1, topN)]

    if type(game.JobId) == "string" and game.JobId ~= "" then
        table.insert(Session.visitedJobIds, game.JobId)
        while #Session.visitedJobIds > 15 do
            table.remove(Session.visitedJobIds, 1)
        end
    end
    Session.spiritHopCount = Session.spiritHopCount + 1
    Session.pendingSpiritUser = true
    saveSession()
    enqueueSelf(true)

    State.detail = string.format("Hop %d/%d (%dp, CD %ss)",
        Session.spiritHopCount, Config.MaxSpiritHops, chosen.playing, reasonSec and tostring(reasonSec) or "?")
    local okTp = pcall(function()
        TeleportService:TeleportToPlaceInstance(game.PlaceId, chosen.id, LocalPlayer)
    end)
    if okTp then
        task.wait(4.0)
        return true
    end
    return false
end

-- Exact 1-14 Raid Boon Card priority picker (matches Hub order)
local function pickBestDpsCard(cards: any): string?
    if type(cards) ~= "table" then return nil end
    local rankMap = {}
    if type(Config.CardPriority) == "table" then
        for idx, cardId in ipairs(Config.CardPriority) do
            if type(cardId) == "string" then
                rankMap[string.lower(cardId)] = idx
            end
        end
    end
    local bestId, bestRank = nil, math.huge
    for _, card in ipairs(cards) do
        local id = type(card) == "table" and (card.id or card.cardId) or card
        if type(id) == "string" then
            local rank = rankMap[string.lower(id)] or 999
            if rank < bestRank then
                bestRank = rank
                bestId = id
            end
        end
    end
    return bestId
end

local function openAvailableChests(forceFree: boolean?): number
    if not forceFree and not Config.OpenVictoryChests then return 0 end
    local myId = LocalPlayer.UserId
    local items = getItems()
    local char = LocalPlayer.Character
    local openedCount = 0
    for _, inst in ipairs(CollectionService:GetTagged("Chest")) do
        local chestId = inst:GetAttribute("ChestId")
        if chestId and not State.openedChests[chestId] then
            local okClaim = true
            local claimants = inst:GetAttribute(ChestClaimants.ATTRIBUTE)
            if claimants ~= nil then
                local ok, allowed = pcall(ChestClaimants.mayClaim, claimants, myId)
                if ok and not allowed then okClaim = false end
            end
            local lockKey = inst:GetAttribute(ChestClaimants.KEY_ATTRIBUTE)
            if okClaim and type(lockKey) == "string" and lockKey ~= "" then
                local freeAttr = inst:GetAttribute(ChestClaimants.FREE_ATTRIBUTE)
                local okFree, isFree = pcall(ChestClaimants.opensFor, freeAttr, myId, 0)
                if not (okFree and isFree) then
                    if not Config.OpenKeyChests then
                        okClaim = false
                    else
                        local okOpen, opens = pcall(ChestClaimants.opensFor, freeAttr, myId, items[lockKey] or 0)
                        if okOpen and not opens then okClaim = false end
                    end
                end
            end
            if okClaim then
                local okP, cf = pcall(function() return inst:IsA("Model") and inst:GetPivot() or inst.CFrame end)
                if okP and cf and char then
                    pcall(function() char:PivotTo(CFrame.new(cf.Position + Vector3.new(0, 2.5, 0))) end)
                    task.wait(0.06)
                end
                pcall(function() Network.OpenChest:FireServer(chestId) end)
                State.openedChests[chestId] = true
                openedCount = openedCount + 1
            end
        end
    end
    return openedCount
end

--// Tactical Marine Command HUD
local function createHud()
    local gui = Instance.new("ScreenGui")
    gui.Name = "ACXMarineRaidHUD"
    gui.ResetOnSpawn = false
    pcall(function() gui.Parent = CoreGui end)
    if not gui.Parent then gui.Parent = LocalPlayer:WaitForChild("PlayerGui") end
    State.hudGui = gui

    local EXPANDED_SIZE = UDim2.fromOffset(328, 214)
    local COLLAPSED_SIZE = UDim2.fromOffset(218, 32)

    local frame = Instance.new("Frame")
    frame.Size = EXPANDED_SIZE
    frame.Position = UDim2.new(1, -344, 0, 16)
    frame.BackgroundColor3 = Color3.fromRGB(11, 13, 17)
    frame.BackgroundTransparency = 0.04
    frame.BorderSizePixel = 0
    frame.ClipsDescendants = true
    frame.Active = true
    frame.Draggable = true
    frame.Parent = gui
    Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 4)
    local stroke = Instance.new("UIStroke", frame)
    stroke.Color = Color3.fromRGB(36, 42, 54)
    stroke.Thickness = 1

    local accentRail = Instance.new("Frame")
    accentRail.Size = UDim2.new(1, 0, 0, 2)
    accentRail.Position = UDim2.fromOffset(0, 0)
    accentRail.BackgroundColor3 = Color3.fromRGB(230, 175, 58)
    accentRail.BorderSizePixel = 0
    accentRail.Parent = frame

    -- Header Bar
    local statusDot = Instance.new("Frame")
    statusDot.Size = UDim2.fromOffset(7, 7)
    statusDot.Position = UDim2.fromOffset(10, 13)
    statusDot.BackgroundColor3 = Color3.fromRGB(230, 175, 58)
    statusDot.BorderSizePixel = 0
    statusDot.Parent = frame
    Instance.new("UICorner", statusDot).CornerRadius = UDim.new(1, 0)

    local title = Instance.new("TextLabel")
    title.Size = UDim2.new(1, -138, 0, 20)
    title.Position = UDim2.fromOffset(22, 7)
    title.BackgroundTransparency = 1
    title.Font = Enum.Font.GothamBold
    title.TextSize = 11
    title.TextColor3 = Color3.fromRGB(232, 236, 245)
    title.TextXAlignment = Enum.TextXAlignment.Left
    title.Text = "REBASE // MARINE"
    title.Parent = frame

    local modeBadge = Instance.new("TextLabel")
    modeBadge.Size = UDim2.fromOffset(82, 18)
    modeBadge.Position = UDim2.new(1, -112, 0, 8)
    modeBadge.BackgroundColor3 = Color3.fromRGB(36, 30, 16)
    modeBadge.Font = Enum.Font.GothamBold
    modeBadge.TextSize = 9
    modeBadge.TextColor3 = Color3.fromRGB(240, 190, 75)
    modeBadge.Text = "RAID 0/2"
    modeBadge.Parent = frame
    Instance.new("UICorner", modeBadge).CornerRadius = UDim.new(0, 3)
    local badgeStroke = Instance.new("UIStroke", modeBadge)
    badgeStroke.Color = Color3.fromRGB(165, 125, 42)
    badgeStroke.Thickness = 1

    local minBtn = Instance.new("TextButton")
    minBtn.Size = UDim2.fromOffset(20, 18)
    minBtn.Position = UDim2.new(1, -26, 0, 8)
    minBtn.BackgroundColor3 = Color3.fromRGB(20, 24, 32)
    minBtn.Font = Enum.Font.GothamBold
    minBtn.TextSize = 12
    minBtn.TextColor3 = Color3.fromRGB(170, 180, 200)
    minBtn.Text = "-"
    minBtn.Parent = frame
    Instance.new("UICorner", minBtn).CornerRadius = UDim.new(0, 3)
    local minStroke = Instance.new("UIStroke", minBtn)
    minStroke.Color = Color3.fromRGB(40, 48, 62)
    minStroke.Thickness = 1

    local body = Instance.new("Frame")
    body.Size = UDim2.new(1, 0, 1, -32)
    body.Position = UDim2.fromOffset(0, 32)
    body.BackgroundTransparency = 1
    body.Parent = frame

    minBtn.MouseButton1Click:Connect(function()
        State.hudMinimized = not State.hudMinimized
        frame.Size = State.hudMinimized and COLLAPSED_SIZE or EXPANDED_SIZE
        body.Visible = not State.hudMinimized
        minBtn.Text = State.hudMinimized and "+" or "-"
    end)

    -- Recessed Status Banner
    local statusBanner = Instance.new("Frame")
    statusBanner.Size = UDim2.new(1, -20, 0, 24)
    statusBanner.Position = UDim2.fromOffset(10, 2)
    statusBanner.BackgroundColor3 = Color3.fromRGB(18, 21, 28)
    statusBanner.BorderSizePixel = 0
    statusBanner.Parent = body
    Instance.new("UICorner", statusBanner).CornerRadius = UDim.new(0, 4)
    local bannerStroke = Instance.new("UIStroke", statusBanner)
    bannerStroke.Color = Color3.fromRGB(32, 38, 50)
    bannerStroke.Thickness = 1

    local phaseLbl = Instance.new("TextLabel")
    phaseLbl.Size = UDim2.new(0.45, -8, 1, 0)
    phaseLbl.Position = UDim2.fromOffset(8, 0)
    phaseLbl.BackgroundTransparency = 1
    phaseLbl.Font = Enum.Font.GothamBold
    phaseLbl.TextSize = 10
    phaseLbl.TextColor3 = Color3.fromRGB(230, 175, 58)
    phaseLbl.TextXAlignment = Enum.TextXAlignment.Left
    phaseLbl.Text = "INIT"
    phaseLbl.Parent = statusBanner

    local detailLbl = Instance.new("TextLabel")
    detailLbl.Size = UDim2.new(0.55, -8, 1, 0)
    detailLbl.Position = UDim2.new(0.45, 0, 0, 0)
    detailLbl.BackgroundTransparency = 1
    detailLbl.Font = Enum.Font.GothamMedium
    detailLbl.TextSize = 10
    detailLbl.TextColor3 = Color3.fromRGB(182, 192, 212)
    detailLbl.TextXAlignment = Enum.TextXAlignment.Right
    detailLbl.Text = "Waiting..."
    detailLbl.Parent = statusBanner

    -- Shattered Earrings 10-Segment Evo Gauge
    local evoTitle = Instance.new("TextLabel")
    evoTitle.Size = UDim2.new(0.6, -10, 0, 14)
    evoTitle.Position = UDim2.fromOffset(10, 32)
    evoTitle.BackgroundTransparency = 1
    evoTitle.Font = Enum.Font.GothamBold
    evoTitle.TextSize = 9
    evoTitle.TextColor3 = Color3.fromRGB(130, 142, 165)
    evoTitle.TextXAlignment = Enum.TextXAlignment.Left
    evoTitle.Text = "SHATTERED EARRINGS"
    evoTitle.Parent = body

    local evoVal = Instance.new("TextLabel")
    evoVal.Size = UDim2.new(0.4, -10, 0, 14)
    evoVal.Position = UDim2.new(0.6, 0, 0, 32)
    evoVal.BackgroundTransparency = 1
    evoVal.Font = Enum.Font.GothamBold
    evoVal.TextSize = 10
    evoVal.TextColor3 = Color3.fromRGB(215, 224, 240)
    evoVal.TextXAlignment = Enum.TextXAlignment.Right
    evoVal.Text = "0 / 100 · 0%"
    evoVal.Parent = body

    local segRow = Instance.new("Frame")
    segRow.Size = UDim2.new(1, -20, 0, 8)
    segRow.Position = UDim2.fromOffset(10, 48)
    segRow.BackgroundTransparency = 1
    segRow.Parent = body

    local segFills = {}
    local SEG_COUNT = 10
    for i = 1, SEG_COUNT do
        local segBg = Instance.new("Frame")
        segBg.Size = UDim2.new(1 / SEG_COUNT, -2, 1, 0)
        segBg.Position = UDim2.new((i - 1) / SEG_COUNT, 0, 0, 0)
        segBg.BackgroundColor3 = Color3.fromRGB(24, 28, 38)
        segBg.BorderSizePixel = 0
        segBg.Parent = segRow
        Instance.new("UICorner", segBg).CornerRadius = UDim.new(0, 2)

        local fill = Instance.new("Frame")
        fill.Size = UDim2.new(0, 0, 1, 0)
        fill.BackgroundColor3 = Color3.fromRGB(48, 208, 172)
        fill.BorderSizePixel = 0
        fill.Parent = segBg
        Instance.new("UICorner", fill).CornerRadius = UDim.new(0, 2)
        segFills[i] = fill
    end

    -- 2x2 Recessed Metric Grid
    local function makeMetricCell(xScale: number, yOff: number, labelTxt: string): TextLabel
        local cell = Instance.new("Frame")
        cell.Size = UDim2.new(0.5, -13, 0, 32)
        cell.Position = UDim2.new(xScale, xScale == 0 and 10 or 3, 0, yOff)
        cell.BackgroundColor3 = Color3.fromRGB(16, 19, 25)
        cell.BorderSizePixel = 0
        cell.Parent = body
        Instance.new("UICorner", cell).CornerRadius = UDim.new(0, 4)
        local cStroke = Instance.new("UIStroke", cell)
        cStroke.Color = Color3.fromRGB(28, 33, 44)
        cStroke.Thickness = 1

        local kLbl = Instance.new("TextLabel")
        kLbl.Size = UDim2.new(1, -12, 0, 12)
        kLbl.Position = UDim2.fromOffset(6, 3)
        kLbl.BackgroundTransparency = 1
        kLbl.Font = Enum.Font.GothamBold
        kLbl.TextSize = 8
        kLbl.TextColor3 = Color3.fromRGB(115, 126, 148)
        kLbl.TextXAlignment = Enum.TextXAlignment.Left
        kLbl.Text = labelTxt
        kLbl.Parent = cell

        local vLbl = Instance.new("TextLabel")
        vLbl.Size = UDim2.new(1, -12, 0, 15)
        vLbl.Position = UDim2.fromOffset(6, 14)
        vLbl.BackgroundTransparency = 1
        vLbl.Font = Enum.Font.GothamBold
        vLbl.TextSize = 11
        vLbl.TextColor3 = Color3.fromRGB(232, 238, 248)
        vLbl.TextXAlignment = Enum.TextXAlignment.Left
        vLbl.Text = "-"
        vLbl.Parent = cell
        return vLbl
    end

    local valTimeWL = makeMetricCell(0, 62, "TIMER · W/L")
    local valCycleSpirit = makeMetricCell(0.5, 62, "CYCLE · SPIRIT KILLS")
    local valGemsMed = makeMetricCell(0, 98, "GEMS · MEDALS")
    local valGoldTier = makeMetricCell(0.5, 98, "GOLD · DIST")

    -- Bottom Control Dock (5 flat tactical buttons)
    local dock = Instance.new("Frame")
    dock.Size = UDim2.new(1, -20, 0, 24)
    dock.Position = UDim2.fromOffset(10, 136)
    dock.BackgroundTransparency = 1
    dock.Parent = body

    local function makeDockBtn(text: string, xPos: number, w: number, bg: Color3, borderCol: Color3): (TextButton, UIStroke)
        local b = Instance.new("TextButton")
        b.Size = UDim2.fromOffset(w, 24)
        b.Position = UDim2.fromOffset(xPos, 0)
        b.BackgroundColor3 = bg
        b.Font = Enum.Font.GothamBold
        b.TextSize = 10
        b.TextColor3 = Color3.fromRGB(236, 240, 248)
        b.Text = text
        b.Parent = dock
        Instance.new("UICorner", b).CornerRadius = UDim.new(0, 4)
        local bs = Instance.new("UIStroke", b)
        bs.Color = borderCol
        bs.Thickness = 1
        return b, bs
    end

    local pauseBtn, pauseStroke = makeDockBtn("RUN", 0, 62, Color3.fromRGB(22, 54, 42), Color3.fromRGB(48, 165, 112))
    local tierMinus = makeDockBtn("T-", 67, 32, Color3.fromRGB(22, 26, 34), Color3.fromRGB(44, 52, 68))
    local tierPlus = makeDockBtn("T+", 103, 32, Color3.fromRGB(22, 26, 34), Color3.fromRGB(44, 52, 68))
    local renderBtn, renderStroke = makeDockBtn("3D ON", 140, 64, Color3.fromRGB(20, 34, 52), Color3.fromRGB(60, 128, 198))
    local spiritBtn, spiritStroke = makeDockBtn("SPIRIT NOW", 209, 99, Color3.fromRGB(20, 42, 40), Color3.fromRGB(48, 175, 148))

    pauseBtn.MouseButton1Click:Connect(function()
        State.paused = not State.paused
    end)

    tierMinus.MouseButton1Click:Connect(function()
        Config.RaidTier = math.max(1, Config.RaidTier - 1)
    end)

    tierPlus.MouseButton1Click:Connect(function()
        Config.RaidTier = math.min(12, Config.RaidTier + 1)
    end)

    renderBtn.MouseButton1Click:Connect(function()
        State.render3d = not State.render3d
        pcall(function() RunService:Set3dRenderingEnabled(State.render3d) end)
    end)

    spiritBtn.MouseButton1Click:Connect(function()
        Session.pendingSpiritUser = not Session.pendingSpiritUser
        saveSession()
    end)

    local footer = Instance.new("TextLabel")
    footer.Size = UDim2.new(1, -20, 0, 14)
    footer.Position = UDim2.fromOffset(10, 164)
    footer.BackgroundTransparency = 1
    footer.Font = Enum.Font.Gotham
    footer.TextSize = 9
    footer.TextColor3 = Color3.fromRGB(108, 118, 138)
    footer.TextXAlignment = Enum.TextXAlignment.Left
    footer.Text = string.format("%s 3D  ·  %s HIDE  ·  MARINES T%d", Config.Toggle3DKey.Name, Config.ToggleHudKey.Name, Config.RaidTier)
    footer.Parent = body

    table.insert(State.connections, UserInputService.InputBegan:Connect(function(input, gp)
        if not gp and input.KeyCode == Config.ToggleHudKey then
            State.hudVisible = not State.hudVisible
            frame.Visible = State.hudVisible
        end
    end))

    task.spawn(function()
        while State.running and State.hudGui do
            local items = getItems()
            local earrings = items.shattered_earring or 0
            local goal = math.max(1, Config.EarringGoal)
            local ratio = math.clamp(earrings / goal, 0, 1)

            evoVal.Text = string.format("%s / %s · %d%%", fmtComma(earrings), fmtComma(goal), math.floor(ratio * 100 + 0.5))
            local exactSegs = ratio * SEG_COUNT
            for i = 1, SEG_COUNT do
                local fillAmt = math.clamp(exactSegs - (i - 1), 0, 1)
                segFills[i].Size = UDim2.new(fillAmt, 0, 1, 0)
            end

            pauseBtn.Text = State.paused and "PAUSED" or "RUN"
            pauseBtn.BackgroundColor3 = State.paused and Color3.fromRGB(62, 24, 28) or Color3.fromRGB(22, 54, 42)
            pauseStroke.Color = State.paused and Color3.fromRGB(200, 68, 68) or Color3.fromRGB(48, 165, 112)

            renderBtn.Text = State.render3d and "3D ON" or "3D OFF"
            renderBtn.BackgroundColor3 = State.render3d and Color3.fromRGB(20, 34, 52) or Color3.fromRGB(42, 28, 56)
            renderStroke.Color = State.render3d and Color3.fromRGB(60, 128, 198) or Color3.fromRGB(145, 92, 210)

            spiritBtn.Text = Session.pendingSpiritUser and "QUEUED" or "SPIRIT NOW"
            spiritBtn.BackgroundColor3 = Session.pendingSpiritUser and Color3.fromRGB(24, 62, 54) or Color3.fromRGB(20, 34, 34)
            spiritStroke.Color = Session.pendingSpiritUser and Color3.fromRGB(52, 215, 178) or Color3.fromRGB(48, 130, 115)

            local accentColor
            if State.paused then
                accentColor = Color3.fromRGB(200, 68, 68)
                modeBadge.Text = "PAUSED"
                modeBadge.BackgroundColor3 = Color3.fromRGB(48, 20, 24)
            elseif State.phoneActive then
                accentColor = Color3.fromRGB(245, 92, 62)
                modeBadge.Text = "PHONE!"
                modeBadge.BackgroundColor3 = Color3.fromRGB(56, 24, 18)
            elseif Session.pendingSpiritUser then
                accentColor = Color3.fromRGB(48, 208, 172)
                modeBadge.Text = "SPIRIT"
                modeBadge.BackgroundColor3 = Color3.fromRGB(18, 46, 40)
            else
                accentColor = Color3.fromRGB(230, 175, 58)
                modeBadge.Text = string.format("RAID %d/%d", Session.raidsSinceSpirit, Config.RaidsPerSpiritCycle)
                modeBadge.BackgroundColor3 = Color3.fromRGB(36, 30, 16)
            end

            accentRail.BackgroundColor3 = accentColor
            statusDot.BackgroundColor3 = accentColor
            modeBadge.TextColor3 = accentColor
            badgeStroke.Color = accentColor
            phaseLbl.TextColor3 = accentColor

            phaseLbl.Text = string.upper(State.phase)
            detailLbl.Text = State.detail

            valTimeWL.Text = string.format("%s · %dW/%dL", fmtDur(os.clock() - State.runStartTime), Session.wins, Session.losses)
            valCycleSpirit.Text = string.format("%d/%d · %d Kills", Session.raidsSinceSpirit, Config.RaidsPerSpiritCycle, Session.spiritKills)
            valGemsMed.Text = string.format("%s · %s", fmtComma(items.gems or 0), fmtComma(items.raid_medal or 0))
            valGoldTier.Text = string.format("%s · %dst", fmtShort(items.gold or 0), State.unitDist)

            footer.Text = string.format("%s 3D  ·  %s HIDE  ·  MARINES T%d · %d MOBS",
                Config.Toggle3DKey.Name, Config.ToggleHudKey.Name, Config.RaidTier, State.aliveEnemies)

            task.wait(0.25)
        end
    end)
end
createHud()

--// Spirit User Overworld Cycle (runs in "city" when Session.pendingSpiritUser == true)
local function runSpiritUserCycle()
    State.phase = "Spirit User"
    State.detail = "Traveling to City"

    -- 1) Ensure we are in "city"
    if peek(UIGlobals.AreaId) ~= Config.SpiritAreaId then
        if OverworldMode.isInCombat(LocalPlayer:GetAttribute("OverworldCombatState")) then
            pcall(function() Network.RetreatUnits:FireServer() end)
            task.wait(0.6)
        end
        local okT, pose = pcall(function() return Network.Overworld_Travel:InvokeServer(Config.SpiritAreaId) end)
        if okT and typeof(pose) == "CFrame" and LocalPlayer.Character then
            pcall(function() LocalPlayer.Character:PivotTo(pose) end)
        end
        task.wait(0.7)
        return
    end

    -- 2) Pivot near camp & check boss or OverworldBossRespawn cooldown
    local campPos = getSpiritCampPosition()
    local char = LocalPlayer.Character
    if char then
        pcall(function() char:PivotTo(CFrame.new(campPos + Vector3.new(0, 3, 0))) end)
    end

    local probeStart = os.clock()
    local srvPack, bossPos = findSpiritUserBoss()
    local secLeft = getSpiritRespawnSecondsLeft()
    while State.running and not State.paused and not srvPack and secLeft == nil and (os.clock() - probeStart) < 4.0 do
        State.detail = "Checking boss / CD"
        task.wait(0.25)
        srvPack, bossPos = findSpiritUserBoss()
        secLeft = getSpiritRespawnSecondsLeft()
    end

    if not State.running or State.paused then return end

    if not srvPack then
        secLeft = secLeft or getSpiritRespawnSecondsLeft()
        if secLeft ~= nil and secLeft <= Config.SpiritMaxWaitSec then
            -- Cooldown <= 60s: wait right at camp until Spirit User spawns
            local waitStart = os.clock()
            local maxWait = secLeft + 15
            while State.running and not State.paused and not srvPack and (os.clock() - waitStart) < maxWait do
                local curCd = getSpiritRespawnSecondsLeft()
                local rem = curCd or math.max(0, math.ceil(maxWait - (os.clock() - waitStart)))
                State.detail = string.format("Respawn in %ds", rem)
                task.wait(0.5)
                srvPack, bossPos = findSpiritUserBoss()
            end
            if not State.running or State.paused then return end
        end
    end

    if not srvPack or not bossPos then
        local curCd = getSpiritRespawnSecondsLeft()
        if Session.spiritHopCount < Config.MaxSpiritHops then
            State.phase = "Spirit Hop"
            State.detail = string.format("CD %ss > %ds -> Hop %d/%d",
                curCd and tostring(curCd) or "?", Config.SpiritMaxWaitSec,
                Session.spiritHopCount + 1, Config.MaxSpiritHops)
            if hopLowPlayerServer(curCd) then
                return
            end
        end

        -- Hop limit reached or HTTP/teleport failed -> fallback to Marines Raid cleanly
        State.phase = "Spirit Skip"
        State.detail = "Max hops / CD -> Raid"
        sendSpiritWebhook(
            "Spirit User — On Cooldown (Skipped)",
            15105570,
            os.clock() - probeStart,
            0, 0, 0, 0,
            string.format("Cooldown %ss (>%ds), hops %d/%d. Returning to Marines Raid.",
                curCd and tostring(curCd) or "unknown", Config.SpiritMaxWaitSec, Session.spiritHopCount, Config.MaxSpiritHops)
        )
        Session.pendingSpiritUser = false
        Session.raidsSinceSpirit = 0
        Session.spiritHopCount = 0
        table.clear(Session.visitedJobIds)
        saveSession()
        task.wait(0.5)
        return
    end

    -- Boss found! Clear hop counters before fighting
    Session.spiritHopCount = 0
    table.clear(Session.visitedJobIds)
    saveSession()

    -- 3) Snapshot pre-fight resources & InstantTP units onto Spirit User
    local preItems = getItems()
    local startEarrings = preItems.shattered_earring or 0
    local startFruit = preItems.city_fruit or 0
    local startGems = preItems.gems or 0
    local startGold = preItems.gold or 0
    local fightStart = os.clock()
    State.spiritChestCooldown = 0
    table.clear(State.openedChests)

    State.detail = "Snapping units (InstantTP)"
    instantTeleportUnitsTo(bossPos)

    State.spiritFighting = true
    State.lastEngagePack = nil
    State.lastEngageAt = 0

    local bossDeadStreak = 0
    local bossKilled = false
    local fightDeadline = fightStart + Config.SpiritFightTimeoutSec

    while State.running and not State.paused and os.clock() < fightDeadline do
        local curSrv, curPos = findSpiritUserBoss()
        if curSrv and curPos then
            bossDeadStreak = 0
            State.aliveEnemies = 1
            State.detail = string.format("Fighting (%ds)", math.floor(os.clock() - fightStart))
            local c, r = getCharacterParts()
            if c and r and (r.Position - curPos).Magnitude > 8 then
                pcall(function() c:PivotTo(CFrame.new(curPos + Vector3.new(0, 2.5, 0))) end)
            end
            local unitCen = getMyUnitsCentroid()
            State.unitDist = unitCen and math.floor((unitCen - curPos).Magnitude + 0.5) or 0

            local now = os.clock()
            if State.lastEngagePack ~= curSrv or (now - State.lastEngageAt) > 0.65 then
                State.lastEngagePack = curSrv
                State.lastEngageAt = now
                pcall(function() Network.EngagePack:FireServer(curSrv) end)
            end
        else
            State.aliveEnemies = 0
            bossDeadStreak = bossDeadStreak + 1
            if bossDeadStreak >= 4 then
                bossKilled = true
                break
            end
        end
        task.wait(0.15)
    end

    State.spiritFighting = false
    State.aliveEnemies = 0

    -- 4) Poll up to 5.0s for Spirit User Chest & claim
    State.detail = "Claiming Spirit chest"
    local totalOpened = 0
    local chestDeadline = os.clock() + 5.0
    while State.running and os.clock() < chestDeadline do
        totalOpened = totalOpened + openAvailableChests(true)
        if totalOpened > 0 then
            task.wait(0.6)
            openAvailableChests(true)
            break
        end
        task.wait(0.25)
    end

    task.wait(0.6)
    local postItems = getItems()
    local dEarrings = (postItems.shattered_earring or 0) - startEarrings
    local dFruit = (postItems.city_fruit or 0) - startFruit
    local dGems = (postItems.gems or 0) - startGems
    local dGold = (postItems.gold or 0) - startGold

    if bossKilled then
        Session.spiritKills = Session.spiritKills + 1
    end
    Session.earringsGained = Session.earringsGained + math.max(0, dEarrings)
    Session.lastSpiritTime = os.time()
    Session.pendingSpiritUser = false
    Session.raidsSinceSpirit = 0
    saveSession()

    local note = nil
    local title = "Spirit User Cleared"
    local colorInt = 10181046
    if State.spiritChestCooldown > 0 and dEarrings <= 0 then
        title = "Spirit User — Chest On Cooldown"
        colorInt = 15105570
        note = string.format("Chest cooldown active (~%ds remaining). Returning to Marines Raid.", math.floor(State.spiritChestCooldown))
    elseif not bossKilled then
        title = "Spirit User — Fight Timeout"
        colorInt = 15158332
        note = "Fight hit timeout; returning to Marines Raid."
    end

    sendSpiritWebhook(title, colorInt, os.clock() - fightStart, dEarrings, dFruit, dGems, dGold, note)

    -- Retreat cleanly if still flagged in combat before warping back to Champion City
    if OverworldMode.isInCombat(LocalPlayer:GetAttribute("OverworldCombatState")) then
        pcall(function() Network.RetreatUnits:FireServer() end)
        task.wait(0.5)
    end
end

--// Main Hybrid Orchestrator (0.08s tick in Raid)
task.spawn(function()
    while State.running do
        if State.paused then
            task.wait(0.25)
            continue
        end

        local ok, err = pcall(function()
            local gm = peek(UIGlobals.GamemodeId)

            if gm == "raid" then
                if peek(UIGlobals.SceneHold) then
                    Network.StageScene_Continue:FireServer()
                end

                -- 1) Match Results -> Chest -> Cycle Check -> Webhook -> Retry or Lobby (for Spirit User)
                local outcome = ClientMatchResultsService.Outcome and peek(ClientMatchResultsService.Outcome)
                local hasRes = (outcome == "victory" or outcome == "defeat")
                    or (ClientMatchResultsService.HasMatchResults and peek(ClientMatchResultsService.HasMatchResults) and not peek(ClientMatchResultsService.MatchOngoing))
                if hasRes then
                    if not State.inResults then
                        State.inResults = true
                        State.phase = "Results"
                        local dur = os.clock() - State.runStartTime
                        local isWin = (outcome == "victory")
                        if isWin then Session.wins = Session.wins + 1 else Session.losses = Session.losses + 1 end
                        Session.raidsSinceSpirit = Session.raidsSinceSpirit + 1
                        if Config.FarmSpiritUser and Session.raidsSinceSpirit >= Config.RaidsPerSpiritCycle then
                            Session.pendingSpiritUser = true
                        end
                        saveSession()

                        local voteOpt = (Session.pendingSpiritUser or not Config.AutoRetry) and "lobby" or "retry"
                        State.detail = Session.pendingSpiritUser and "Chest -> Spirit User" or "Chest -> Retry"

                        -- Poll up to 3.5s for victory chest spawn & claim
                        local totalOpened = 0
                        local chestDeadline = os.clock() + 3.5
                        while State.running and os.clock() < chestDeadline do
                            totalOpened = totalOpened + openAvailableChests(false)
                            if totalOpened > 0 then
                                task.wait(0.55)
                                openAvailableChests(false)
                                break
                            end
                            task.wait(0.25)
                        end

                        local items = getItems()
                        sendRaidWebhook(
                            isWin,
                            dur,
                            (items.gems or 0) - State.startGems,
                            (items.raid_medal or 0) - State.startMedals,
                            (items.gold or 0) - State.startGold
                        )
                        State.lastReadyFire = os.clock()
                        pcall(function() Network.MatchResults_SetVote:FireServer(voteOpt, nil) end)
                    else
                        openAvailableChests(false)
                        local voteOpt = (Session.pendingSpiritUser or not Config.AutoRetry) and "lobby" or "retry"
                        if os.clock() - State.lastReadyFire > 2.5 then
                            State.lastReadyFire = os.clock()
                            pcall(function() Network.MatchResults_SetVote:FireServer(voteOpt, nil) end)
                        end
                    end
                    task.wait(0.3)
                    return
                elseif State.inResults then
                    State.inResults = false
                    State.lockedPack = nil
                    State.lastEngagePack = nil
                    snapshotRunStart()
                end

                -- 2) Intermission -> Instant DPS Card Vote & Ready Next Stage
                local rawInter = peek(UIGlobals.RaidIntermission)
                if rawInter ~= nil and rawInter ~= "" then
                    local inter = rawInter
                    if type(rawInter) == "string" then
                        local okD, dec = pcall(function() return HttpService:JSONDecode(rawInter) end)
                        if okD then inter = dec end
                    end
                    if type(inter) == "table" then
                        State.phase = "Intermission"
                        State.detail = "Voting card & readying"
                        local cardId = pickBestDpsCard(inter.cards)
                        local nowInter = os.clock()
                        if cardId and not inter.votedCard and (State.lastCardVote ~= cardId or (nowInter - State.lastCardVoteAt) > 1.0) then
                            State.lastCardVote = cardId
                            State.lastCardVoteAt = nowInter
                            pcall(function() Network.Raid_VoteCard:FireServer(cardId) end)
                        end
                        if (nowInter - State.lastReadyFire) > 0.20 then
                            State.lastReadyFire = nowInter
                            pcall(function() Network.Raid_ReadyNextStage:FireServer() end)
                        end
                    end
                else
                    State.lastCardVote = nil
                    State.lastCardVoteAt = 0
                end

                -- 3) Active Raid Combat -> Marine Phone Priority / Closest Pack + Dynamic CHAMPION_FLIGHT + Engage
                local srvPack, cen, isPhone = findFastestRaidPack()
                if srvPack and cen then
                    if not State.raidTimerStarted then
                        State.raidTimerStarted = true
                        State.runStartTime = os.clock()
                    end
                    if isPhone then
                        State.phase = "Phone Priority"
                        State.detail = string.format("Marine Phone (%d mobs)", State.aliveEnemies)
                    else
                        State.phase = "Raid Combat"
                        State.detail = string.format("T%d (%d mobs)", Config.RaidTier, State.aliveEnemies)
                    end
                    State.lockedPack = srvPack
                    local char, root = getCharacterParts()
                    if char and root and (root.Position - cen).Magnitude > 6 then
                        pcall(function() char:PivotTo(CFrame.new(cen + Vector3.new(0, 2.5, 0))) end)
                    end

                    local unitCen = getMyUnitsCentroid()
                    local uDist = unitCen and (unitCen - cen).Magnitude or 0
                    State.unitDist = math.floor(uDist + 0.5)

                    if State.lastEngagePack ~= srvPack and uDist >= 48 then
                        -- Delay slightly after PivotTo so server initiates 80 studs/s CHAMPION_FLIGHT before EngagePack
                        State.detail = string.format("Flight (%dst)", State.unitDist)
                        task.wait(0.25)
                        local startDist = uDist
                        local tStart = os.clock()
                        local maxWait = math.clamp(uDist / 58 + 0.55, 0.85, 2.6)
                        local deadline = tStart + maxWait
                        while State.running and os.clock() < deadline do
                            task.wait(0.05)
                            local c = getMyUnitsCentroid()
                            if not c then break end
                            local d = (c - cen).Magnitude
                            State.unitDist = math.floor(d + 0.5)
                            if d <= 14 then break end
                            if (os.clock() - tStart) >= 0.80 and (startDist - d) < 10 then
                                break
                            end
                        end
                    end

                    local now = os.clock()
                    if State.lastEngagePack ~= srvPack or (now - State.lastEngageAt) > 0.45 then
                        State.lastEngagePack = srvPack
                        State.lastEngageAt = now
                        pcall(function() Network.EngagePack:FireServer(srvPack) end)
                    end
                else
                    State.lockedPack = nil
                    State.phase = "Waiting Wave"
                    State.detail = "Next wave spawning"
                end

                task.wait(0.08)
                return
            end

            -- Overworld: Spirit User Turn OR Queue Marines Raid
            if Config.FarmSpiritUser and Session.pendingSpiritUser then
                runSpiritUserCycle()
                return
            end

            State.phase = "Queueing"
            State.detail = string.format("Marines T%d", Config.RaidTier)
            if peek(UIGlobals.AreaId) ~= "champion_city" then
                if OverworldMode.isInCombat(LocalPlayer:GetAttribute("OverworldCombatState")) then
                    pcall(function() Network.RetreatUnits:FireServer() end)
                    task.wait(0.5)
                end
                local okT, pose = pcall(function() return Network.Overworld_Travel:InvokeServer("champion_city") end)
                if okT and typeof(pose) == "CFrame" and LocalPlayer.Character then
                    pcall(function() LocalPlayer.Character:PivotTo(pose) end)
                end
                task.wait(0.6)
                return
            end

            pcall(function()
                local pose = Network.HubWarp_Request:InvokeServer("Raids")
                if typeof(pose) == "CFrame" and LocalPlayer.Character then
                    LocalPlayer.Character:PivotTo(pose)
                end
            end)
            task.wait(0.25)
            pcall(function() ClientLobbyService.SetChosenChallenge(Config.RaidBaseId, Config.RaidTier) end)
            task.wait(0.25)
            pcall(ClientLobbyService.ToggleReady)
            snapshotRunStart()
            task.wait(1.2)
        end)

        if not ok and err then
            State.phase = "Error"
            State.detail = tostring(err)
            task.wait(0.5)
        end
    end
end)

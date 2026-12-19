--[[
    BloxStrike — Silent Aim / Aimbot / Triggerbot / ESP
    RoSploit XV style GUI

    BUILD-DEPENDENT VALUES:
      - Character folders: Workspace.Characters.Terrorists / Counter-Terrorists (from dump)
      - Head size: ~1.2×1.2×1.2 (from dump)
      - Camera FOV: 50 (from dump, Scriptable camera)
      - ShootWeapon remote: NetworkRemotes.Inventory.ShootWeapon (from dump)
      - No Teams service — team detection via character folder membership

    CANNOT VERIFY IN-GAME FROM HERE:
      - Exact silent aim hook behavior (raycast override vs camera spoof)
      - ShootWeapon remote fire args (need packet sniff or decompile)
      - Whether BAC checks camera CFrame or raycast origin
      - Triggerbot fire timing / weapon cooldown detection

    Architecture: external overlay ESP via Drawing API,
    silent aim via workspace.Raycast hook,
    aimbot via camera CFrame manipulation,
    triggerbot via simulated mouse input
]]

-- ═══════════════════════════════════════════════════════
-- Services
-- ═══════════════════════════════════════════════════════
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local Workspace = game:GetService("Workspace")
local VirtualInputManager = game:GetService("VirtualInputManager")
local VirtualUser = game:GetService("VirtualUser")

local LocalPlayer = Players.LocalPlayer
local Camera = Workspace.CurrentCamera
local Mouse = LocalPlayer:GetMouse()

-- ═══════════════════════════════════════════════════════
-- Config — all build-dependent paths in one place
-- Source: BloxStrike dump, PlaceVersion 9986
-- ═══════════════════════════════════════════════════════
local Config = {
    -- Character folder paths (from dump: Workspace.Characters has Terrorists / Counter-Terrorists / Hostages)
    CharactersFolder = "Characters",
    TeamFolders = { "Terrorists", "Counter-Terrorists" },

    -- Part names on character models (from dump: Head, UpperTorso, LowerTorso, HumanoidRootPart + limbs)
    HeadPart = "Head",
    RootPart = "HumanoidRootPart",
    TorsoPart = "UpperTorso",

    -- Head size from dump: ~1.2×1.2×1.2
    HeadSize = Vector3.new(1.2, 1.2, 1.2),

    -- Camera FOV from dump: 50
    BaseFOV = 50,

    -- Drawing
    ESPColor_Enemy = Color3.fromRGB(255, 50, 50),
    ESPColor_Teammate = Color3.fromRGB(50, 255, 50),
    ESPColor_Visible = Color3.fromRGB(255, 255, 50),

    -- Aimbot
    AimbotFOV = 120,          -- px radius on screen — UNCALIBRATED, tune in-game
    AimbotSmoothing = 0.15,   -- lower = snappier — UNCALIBRATED

    -- Silent Aim
    SilentAimFOV = 200,       -- px radius — UNCALIBRATED

    -- Triggerbot
    TriggerbotDelay = 0.05,   -- seconds between checks — UNCALIBRATED
}

-- ═══════════════════════════════════════════════════════
-- State
-- ═══════════════════════════════════════════════════════
local State = {
    -- Feature toggles
    ESP = false,
    SilentAim = false,
    Aimbot = false,
    Triggerbot = false,

    -- Sub-options
    ESPBoxes = true,
    ESPNames = true,
    ESPHealth = true,
    ESPTracers = false,
    AimbotTarget = "Head",    -- "Head" or "Torso"
    SilentAimTarget = "Head",

    -- Runtime
    Running = true,
    ESPObjects = {},          -- [character model] = { drawings }
    LocalTeamFolder = nil,    -- "Terrorists" or "Counter-Terrorists"
    CurrentAimbotTarget = nil,
    RaycastHooked = false,
}

-- ═══════════════════════════════════════════════════════
-- Team Detection
-- From dump: no Teams service. Characters placed in
--   Workspace.Characters.Terrorists
--   Workspace.Characters.Counter-Terrorists
-- We find which folder contains the local player's character.
-- ═══════════════════════════════════════════════════════

-- DO NOT cache at load time — folder only exists during a match
local function getCharactersRoot()
    return Workspace:FindFirstChild(Config.CharactersFolder)
end

local function getLocalTeamFolder()
    local root = getCharactersRoot()
    if not root then return nil end
    local char = LocalPlayer.Character
    if not char then return nil end
    local charName = char.Name

    for _, folderName in ipairs(Config.TeamFolders) do
        local folder = root:FindFirstChild(folderName)
        if folder then
            -- Characters in these folders are named after the player
            -- or share the same name as the workspace character
            for _, child in ipairs(folder:GetChildren()) do
                if child.Name == charName or child.Name == LocalPlayer.Name then
                    return folderName
                end
            end
        end
    end
    return nil
end

local function getEnemyFolder()
    local myTeam = getLocalTeamFolder()
    if not myTeam then return nil end
    for _, folderName in ipairs(Config.TeamFolders) do
        if folderName ~= myTeam then
            return folderName
        end
    end
    return nil
end

local function isEnemy(characterModel)
    local root = getCharactersRoot()
    if not root then return false end
    local enemyFolderName = getEnemyFolder()
    if not enemyFolderName then return true end -- can't determine = treat as enemy
    local enemyFolder = root:FindFirstChild(enemyFolderName)
    if not enemyFolder then return false end

    -- Check if this character model's name matches anyone in the enemy folder
    for _, child in ipairs(enemyFolder:GetChildren()) do
        if child.Name == characterModel.Name then
            return true
        end
    end
    return false
end

local function isTeammate(characterModel)
    local root = getCharactersRoot()
    if not root then return false end
    local myTeam = getLocalTeamFolder()
    if not myTeam then return false end
    local myFolder = root:FindFirstChild(myTeam)
    if not myFolder then return false end

    for _, child in ipairs(myFolder:GetChildren()) do
        if child.Name == characterModel.Name then
            return true
        end
    end
    return false
end

-- ═══════════════════════════════════════════════════════
-- Utilities
-- ═══════════════════════════════════════════════════════
local function worldToScreen(position)
    local screenPos, onScreen = Camera:WorldToScreenPoint(position)
    return Vector2.new(screenPos.X, screenPos.Y), onScreen, screenPos.Z
end

local function getTargetPart(characterModel, targetName)
    -- Characters in Workspace.Characters folders do NOT have Humanoid (from dump)
    -- But the workspace-level player models DO have Humanoid
    -- We need to find the right part on either model type
    local part = characterModel:FindFirstChild(targetName)
    if part and part:IsA("BasePart") then
        return part
    end
    -- Try nested (CharacterArmor has sub-models)
    for _, child in ipairs(characterModel:GetDescendants()) do
        if child.Name == targetName and child:IsA("BasePart") then
            return child
        end
    end
    return nil
end

local function isAlive(characterModel)
    -- Check workspace-level character (has Humanoid)
    local humanoid = characterModel:FindFirstChildOfClass("Humanoid")
    if humanoid then
        return humanoid.Health > 0
    end
    -- Characters in Workspace.Characters folders: check if Head/HumanoidRootPart exists
    -- If the character is in Debris it's a ragdoll (from dump: Workspace.Debris has ragdolls)
    local head = getTargetPart(characterModel, Config.HeadPart)
    local root = getTargetPart(characterModel, Config.RootPart)
    return head ~= nil and root ~= nil
end

local function getHealth(characterModel)
    local humanoid = characterModel:FindFirstChildOfClass("Humanoid")
    if humanoid then
        return humanoid.Health, humanoid.MaxHealth
    end
    return 100, 100 -- unknown, assume full
end

local function isVisible(origin, targetPos)
    local direction = (targetPos - origin)
    local rayParams = RaycastParams.new()
    rayParams.FilterType = Enum.RaycastFilterType.Exclude

    -- Exclude local player character + all teammate characters
    local filterList = {}
    if LocalPlayer.Character then
        table.insert(filterList, LocalPlayer.Character)
    end
    -- Exclude Debris (ragdolls, bullet markers from dump)
    local debris = Workspace:FindFirstChild("Debris")
    if debris then table.insert(filterList, debris) end

    rayParams.FilterDescendantsInstances = filterList

    local result = Workspace:Raycast(origin, direction, rayParams)
    if not result then return true end -- nothing hit = visible

    -- Check if what we hit belongs to an enemy character
    local hitPart = result.Instance
    if hitPart then
        local hitModel = hitPart:FindFirstAncestorOfClass("Model")
        if hitModel then
            return true -- hit a character model = visible
        end
    end
    return false
end

local function getAllEnemyCharacters()
    local enemies = {}
    local root = getCharactersRoot()
    if not root then return enemies end

    local enemyFolderName = getEnemyFolder()
    if not enemyFolderName then
        -- Can't determine team, treat all non-local as enemies
        for _, folderName in ipairs(Config.TeamFolders) do
            local folder = root:FindFirstChild(folderName)
            if folder then
                for _, child in ipairs(folder:GetChildren()) do
                    if child:IsA("Model") and child.Name ~= LocalPlayer.Name then
                        table.insert(enemies, child)
                    end
                end
            end
        end
        return enemies
    end

    local enemyFolder = root:FindFirstChild(enemyFolderName)
    if enemyFolder then
        for _, child in ipairs(enemyFolder:GetChildren()) do
            if child:IsA("Model") then
                table.insert(enemies, child)
            end
        end
    end
    return enemies
end

local function getClosestEnemyToScreen(fovRadius, targetPartName)
    local closest = nil
    local closestDist = fovRadius
    local screenCenter = Vector2.new(Camera.ViewportSize.X / 2, Camera.ViewportSize.Y / 2)

    local enemies = getAllEnemyCharacters()
    for _, enemy in ipairs(enemies) do
        if isAlive(enemy) then
            local part = getTargetPart(enemy, targetPartName or Config.HeadPart)
            if part then
                local screenPos, onScreen, depth = worldToScreen(part.Position)
                if onScreen and depth > 0 then
                    local dist = (screenPos - screenCenter).Magnitude
                    if dist < closestDist then
                        -- Optional: visibility check for aimbot
                        closestDist = dist
                        closest = { model = enemy, part = part, screenPos = screenPos, distance = dist }
                    end
                end
            end
        end
    end
    return closest
end

-- ═══════════════════════════════════════════════════════
-- ESP System — Drawing API
-- ═══════════════════════════════════════════════════════
local function createESPDrawings()
    local drawings = {
        Box = Drawing.new("Square"),
        Name = Drawing.new("Text"),
        Health = Drawing.new("Line"),
        HealthBg = Drawing.new("Line"),
        Tracer = Drawing.new("Line"),
    }

    drawings.Box.Thickness = 1
    drawings.Box.Filled = false
    drawings.Box.Transparency = 0.8

    drawings.Name.Size = 13
    drawings.Name.Center = true
    drawings.Name.Outline = true
    drawings.Name.OutlineColor = Color3.new(0, 0, 0)
    drawings.Name.Font = Drawing.Fonts.UI

    drawings.Health.Thickness = 2
    drawings.HealthBg.Thickness = 4
    drawings.HealthBg.Color = Color3.new(0, 0, 0)

    drawings.Tracer.Thickness = 1
    drawings.Tracer.Transparency = 0.6

    return drawings
end

local function updateESP()
    if not State.ESP then
        -- Hide all
        for model, drawings in pairs(State.ESPObjects) do
            for _, d in pairs(drawings) do
                d.Visible = false
            end
        end
        return
    end

    -- Collect all characters from both team folders
    local allCharacters = {}
    local root = getCharactersRoot()
    if root then
        for _, folderName in ipairs(Config.TeamFolders) do
            local folder = root:FindFirstChild(folderName)
            if folder then
                for _, child in ipairs(folder:GetChildren()) do
                    if child:IsA("Model") then
                        allCharacters[child] = true
                    end
                end
            end
        end
    end

    -- Remove ESP for characters that no longer exist
    for model, drawings in pairs(State.ESPObjects) do
        if not allCharacters[model] or not model.Parent then
            for _, d in pairs(drawings) do
                d:Remove()
            end
            State.ESPObjects[model] = nil
        end
    end

    -- Update/create ESP for each character
    for model, _ in pairs(allCharacters) do
        -- Skip local player's character name
        if model.Name == LocalPlayer.Name then continue end

        -- Create drawings if needed
        if not State.ESPObjects[model] then
            State.ESPObjects[model] = createESPDrawings()
        end

        local drawings = State.ESPObjects[model]
        local root = getTargetPart(model, Config.RootPart)
        local head = getTargetPart(model, Config.HeadPart)

        if not root or not head then
            for _, d in pairs(drawings) do
                d.Visible = false
            end
            continue
        end

        -- Alive check
        if not isAlive(model) then
            for _, d in pairs(drawings) do
                d.Visible = false
            end
            continue
        end

        local rootPos = root.Position
        local headPos = head.Position + Vector3.new(0, 0.6, 0) -- slightly above head
        local footPos = rootPos - Vector3.new(0, 3, 0)

        local screenHead, headOnScreen = worldToScreen(headPos)
        local screenFoot, footOnScreen = worldToScreen(footPos)
        local screenRoot, rootOnScreen, depth = worldToScreen(rootPos)

        if not headOnScreen or not footOnScreen or depth <= 0 then
            for _, d in pairs(drawings) do
                d.Visible = false
            end
            continue
        end

        local enemy = isEnemy(model)
        local color = enemy and Config.ESPColor_Enemy or Config.ESPColor_Teammate

        -- Visibility check for enemies
        if enemy and State.ESP then
            local camPos = Camera.CFrame.Position
            local vis = isVisible(camPos, head.Position)
            if vis then
                color = Config.ESPColor_Visible
            end
        end

        local boxHeight = math.abs(screenFoot.Y - screenHead.Y)
        local boxWidth = boxHeight * 0.55

        -- Box
        if State.ESPBoxes then
            drawings.Box.Size = Vector2.new(boxWidth, boxHeight)
            drawings.Box.Position = Vector2.new(screenHead.X - boxWidth / 2, screenHead.Y)
            drawings.Box.Color = color
            drawings.Box.Visible = true
        else
            drawings.Box.Visible = false
        end

        -- Name
        if State.ESPNames then
            drawings.Name.Position = Vector2.new(screenHead.X, screenHead.Y - 16)
            drawings.Name.Text = model.Name
            drawings.Name.Color = color
            drawings.Name.Visible = true
        else
            drawings.Name.Visible = false
        end

        -- Health bar
        if State.ESPHealth then
            local hp, maxHp = getHealth(model)
            local healthPct = math.clamp(hp / maxHp, 0, 1)

            local barX = screenHead.X - boxWidth / 2 - 5
            local barTop = screenHead.Y
            local barBottom = screenHead.Y + boxHeight
            local barMid = barBottom - (boxHeight * healthPct)

            drawings.HealthBg.From = Vector2.new(barX, barTop)
            drawings.HealthBg.To = Vector2.new(barX, barBottom)
            drawings.HealthBg.Visible = true

            local hpColor = Color3.fromRGB(
                math.floor(255 * (1 - healthPct)),
                math.floor(255 * healthPct),
                0
            )
            drawings.Health.From = Vector2.new(barX, barMid)
            drawings.Health.To = Vector2.new(barX, barBottom)
            drawings.Health.Color = hpColor
            drawings.Health.Visible = true
        else
            drawings.Health.Visible = false
            drawings.HealthBg.Visible = false
        end

        -- Tracer
        if State.ESPTracers then
            drawings.Tracer.From = Vector2.new(Camera.ViewportSize.X / 2, Camera.ViewportSize.Y)
            drawings.Tracer.To = screenFoot
            drawings.Tracer.Color = color
            drawings.Tracer.Visible = true
        else
            drawings.Tracer.Visible = false
        end
    end
end

-- ═══════════════════════════════════════════════════════
-- Silent Aim — Raycast Hook
-- When enabled, hooks workspace:Raycast so that shots
-- originating from near the camera redirect toward the
-- closest enemy's head within the FOV circle.
--
-- CANNOT VERIFY: whether the game's combat system uses
-- workspace:Raycast directly or goes through a module.
-- If it uses a custom raycast, this hook won't catch it
-- and you'd need to hook the specific module instead.
-- ═══════════════════════════════════════════════════════
local OriginalNamecall = nil

local function hookRaycast()
    if State.RaycastHooked then return end

    -- Check executor capabilities first
    if not getrawmetatable or not newcclosure or not getnamecallmethod then
        warn("[BloxStrike] Executor missing getrawmetatable/newcclosure/getnamecallmethod — silent aim unavailable")
        return
    end

    local mt = getrawmetatable(Workspace)
    if not mt then
        warn("[BloxStrike] Can't get rawmetatable — silent aim unavailable")
        return
    end

    OriginalNamecall = mt.__namecall
    local setreadonly_fn = setreadonly or make_writeable or function() end

    setreadonly_fn(mt, false)

    mt.__namecall = newcclosure(function(self, ...)
        -- Always pass through if not a Raycast on Workspace with SilentAim on
        local ok, method = pcall(getnamecallmethod)
        if not ok or method ~= "Raycast" or self ~= Workspace or not State.SilentAim then
            return OriginalNamecall(self, ...)
        end

        -- It's a Raycast call and silent aim is on — try to redirect
        local args = { ... }
        local origin = args[1]
        local direction = args[2]
        local params = args[3]

        -- Validate types before doing anything
        if typeof(origin) ~= "Vector3" or typeof(direction) ~= "Vector3" then
            return OriginalNamecall(self, ...)
        end

        -- Only hook rays near the camera (combat rays, not movement/physics)
        local camDist = (origin - Camera.CFrame.Position).Magnitude
        if camDist > 10 then
            return OriginalNamecall(self, ...)
        end

        -- Find closest enemy — wrapped in pcall so errors never break shooting
        local succ, target = pcall(getClosestEnemyToScreen,
            Config.SilentAimFOV,
            State.SilentAimTarget == "Head" and Config.HeadPart or Config.TorsoPart
        )

        if succ and target and target.part then
            local newDir = (target.part.Position - origin).Unit * direction.Magnitude
            return OriginalNamecall(self, origin, newDir, params)
        end

        -- No target found or error — pass through unmodified
        return OriginalNamecall(self, ...)
    end)

    setreadonly_fn(mt, true)
    State.RaycastHooked = true
end

-- ═══════════════════════════════════════════════════════
-- Aimbot — Camera Smoothing
-- Smoothly rotates the camera toward the closest enemy.
-- Activated while right mouse button (aim) is held.
--
-- CANNOT VERIFY: whether the game's CameraController
-- overrides CFrame every frame. If so, aimbot would need
-- to hook the camera controller module instead.
-- ═══════════════════════════════════════════════════════
local function runAimbot()
    task.spawn(function()
        while State.Running do
            if State.Aimbot and UserInputService:IsMouseButtonPressed(Enum.UserInputType.MouseButton2) then
                local target = getClosestEnemyToScreen(
                    Config.AimbotFOV,
                    State.AimbotTarget == "Head" and Config.HeadPart or Config.TorsoPart
                )

                if target and target.part then
                    local targetPos = target.part.Position
                    local camPos = Camera.CFrame.Position
                    local currentLook = Camera.CFrame.LookVector
                    local desiredLook = (targetPos - camPos).Unit

                    -- Smooth interpolation
                    local smoothed = currentLook:Lerp(desiredLook, Config.AimbotSmoothing)
                    Camera.CFrame = CFrame.lookAt(camPos, camPos + smoothed)
                end
            end
            task.wait()
        end
    end)
end

-- ═══════════════════════════════════════════════════════
-- Triggerbot — Auto Fire
-- When enabled and aiming (right click held), fires
-- automatically if the crosshair is near an enemy.
--
-- CANNOT VERIFY: whether VirtualInputManager mouse clicks
-- trigger the weapon system, or if the game reads input
-- through a custom system. May need to fire the
-- ShootWeapon remote directly instead.
-- ═══════════════════════════════════════════════════════
local function runTriggerbot()
    task.spawn(function()
        while State.Running do
            if State.Triggerbot then
                local screenCenter = Vector2.new(Camera.ViewportSize.X / 2, Camera.ViewportSize.Y / 2)

                -- Check if any enemy head/torso is near crosshair
                local enemies = getAllEnemyCharacters()
                local shouldFire = false

                for _, enemy in ipairs(enemies) do
                    if isAlive(enemy) then
                        local head = getTargetPart(enemy, Config.HeadPart)
                        local torso = getTargetPart(enemy, Config.TorsoPart)

                        local checkParts = {}
                        if head then table.insert(checkParts, head) end
                        if torso then table.insert(checkParts, torso) end

                        for _, part in ipairs(checkParts) do
                            local screenPos, onScreen = worldToScreen(part.Position)
                            if onScreen then
                                local dist = (screenPos - screenCenter).Magnitude
                                -- Triggerbot activation radius — roughly the size of a head on screen
                                if dist < 30 then
                                    shouldFire = true
                                    break
                                end
                            end
                        end
                    end
                    if shouldFire then break end
                end

                if shouldFire then
                    -- Simulate left click
                    pcall(function()
                        VirtualInputManager:SendMouseButtonEvent(
                            screenCenter.X, screenCenter.Y,
                            0, true, game, 0
                        )
                        task.wait(0.02)
                        VirtualInputManager:SendMouseButtonEvent(
                            screenCenter.X, screenCenter.Y,
                            0, false, game, 0
                        )
                    end)
                end
            end
            task.wait(Config.TriggerbotDelay)
        end
    end)
end

-- ═══════════════════════════════════════════════════════
-- GUI — RoSploit XV Style
-- Same dark sidebar + content panel design as the
-- Blox Fruits script
-- ═══════════════════════════════════════════════════════
local function createGUI()
    -- Destroy existing
    local existing = game:GetService("CoreGui"):FindFirstChild("BloxStrikeGUI")
    if existing then existing:Destroy() end

    local ScreenGui = Instance.new("ScreenGui")
    ScreenGui.Name = "BloxStrikeGUI"
    ScreenGui.ResetOnSpawn = false
    ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling

    pcall(function()
        ScreenGui.Parent = game:GetService("CoreGui")
    end)
    if not ScreenGui.Parent then
        ScreenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")
    end

    -- Colors
    local colors = {
        bg = Color3.fromRGB(18, 18, 24),
        sidebar = Color3.fromRGB(14, 14, 20),
        accent = Color3.fromRGB(130, 80, 255),
        accentDark = Color3.fromRGB(90, 50, 200),
        card = Color3.fromRGB(28, 28, 38),
        cardHover = Color3.fromRGB(35, 35, 48),
        text = Color3.fromRGB(220, 220, 230),
        textDim = Color3.fromRGB(140, 140, 160),
        toggleOn = Color3.fromRGB(80, 220, 120),
        toggleOff = Color3.fromRGB(60, 60, 75),
        red = Color3.fromRGB(255, 70, 70),
        yellow = Color3.fromRGB(255, 200, 50),
    }

    -- Main Frame
    local MainFrame = Instance.new("Frame")
    MainFrame.Name = "Main"
    MainFrame.Size = UDim2.new(0, 520, 0, 360)
    MainFrame.Position = UDim2.new(0.5, -260, 0.5, -180)
    MainFrame.BackgroundColor3 = colors.bg
    MainFrame.BorderSizePixel = 0
    MainFrame.Parent = ScreenGui
    MainFrame.Active = true
    MainFrame.Draggable = true

    local mainCorner = Instance.new("UICorner")
    mainCorner.CornerRadius = UDim.new(0, 10)
    mainCorner.Parent = MainFrame

    local mainStroke = Instance.new("UIStroke")
    mainStroke.Color = Color3.fromRGB(50, 50, 70)
    mainStroke.Thickness = 1
    mainStroke.Parent = MainFrame

    -- Sidebar
    local Sidebar = Instance.new("Frame")
    Sidebar.Name = "Sidebar"
    Sidebar.Size = UDim2.new(0, 56, 1, 0)
    Sidebar.BackgroundColor3 = colors.sidebar
    Sidebar.BorderSizePixel = 0
    Sidebar.Parent = MainFrame

    local sideCorner = Instance.new("UICorner")
    sideCorner.CornerRadius = UDim.new(0, 10)
    sideCorner.Parent = Sidebar

    -- Fix right side of sidebar (cover rounded corner)
    local sidebarFix = Instance.new("Frame")
    sidebarFix.Size = UDim2.new(0, 10, 1, 0)
    sidebarFix.Position = UDim2.new(1, -10, 0, 0)
    sidebarFix.BackgroundColor3 = colors.sidebar
    sidebarFix.BorderSizePixel = 0
    sidebarFix.Parent = Sidebar

    -- Logo area
    local LogoFrame = Instance.new("Frame")
    LogoFrame.Size = UDim2.new(1, 0, 0, 56)
    LogoFrame.BackgroundTransparency = 1
    LogoFrame.Parent = Sidebar

    local LogoText = Instance.new("TextLabel")
    LogoText.Size = UDim2.new(1, 0, 1, 0)
    LogoText.BackgroundTransparency = 1
    LogoText.Text = "RS"
    LogoText.TextColor3 = colors.accent
    LogoText.TextSize = 22
    LogoText.Font = Enum.Font.GothamBold
    LogoText.Parent = LogoFrame

    -- Navigation buttons
    local navButtons = {}
    local pages = { "Aim", "ESP", "Misc" }
    local navIcons = { "🎯", "👁", "⚙" }
    local currentPage = "Aim"

    for i, pageName in ipairs(pages) do
        local btn = Instance.new("TextButton")
        btn.Name = "Nav_" .. pageName
        btn.Size = UDim2.new(1, -8, 0, 44)
        btn.Position = UDim2.new(0, 4, 0, 56 + (i - 1) * 48)
        btn.BackgroundColor3 = colors.accent
        btn.BackgroundTransparency = 1
        btn.Text = navIcons[i]
        btn.TextSize = 20
        btn.TextColor3 = colors.textDim
        btn.Font = Enum.Font.Gotham
        btn.BorderSizePixel = 0
        btn.ZIndex = 2
        btn.Parent = Sidebar

        local btnCorner = Instance.new("UICorner")
        btnCorner.CornerRadius = UDim.new(0, 8)
        btnCorner.Parent = btn

        navButtons[pageName] = btn
    end

    -- Content area
    local Content = Instance.new("Frame")
    Content.Name = "Content"
    Content.Size = UDim2.new(1, -66, 1, -10)
    Content.Position = UDim2.new(0, 61, 0, 5)
    Content.BackgroundTransparency = 1
    Content.Parent = MainFrame

    -- Title bar
    local TitleBar = Instance.new("Frame")
    TitleBar.Size = UDim2.new(1, 0, 0, 40)
    TitleBar.BackgroundTransparency = 1
    TitleBar.Parent = Content

    local TitleText = Instance.new("TextLabel")
    TitleText.Size = UDim2.new(1, -40, 1, 0)
    TitleText.BackgroundTransparency = 1
    TitleText.Text = "BloxStrike — Aim"
    TitleText.TextColor3 = colors.text
    TitleText.TextSize = 16
    TitleText.Font = Enum.Font.GothamBold
    TitleText.TextXAlignment = Enum.TextXAlignment.Left
    TitleText.Parent = TitleBar

    -- Close button
    local CloseBtn = Instance.new("TextButton")
    CloseBtn.Size = UDim2.new(0, 30, 0, 30)
    CloseBtn.Position = UDim2.new(1, -30, 0, 5)
    CloseBtn.BackgroundColor3 = colors.red
    CloseBtn.BackgroundTransparency = 0.8
    CloseBtn.Text = "×"
    CloseBtn.TextColor3 = colors.text
    CloseBtn.TextSize = 18
    CloseBtn.Font = Enum.Font.GothamBold
    CloseBtn.BorderSizePixel = 0
    CloseBtn.ZIndex = 2
    CloseBtn.Parent = TitleBar

    local closeCorner = Instance.new("UICorner")
    closeCorner.CornerRadius = UDim.new(0, 6)
    closeCorner.Parent = CloseBtn

    -- Scroll frame for page content
    local PageScroll = Instance.new("ScrollingFrame")
    PageScroll.Name = "PageScroll"
    PageScroll.Size = UDim2.new(1, 0, 1, -45)
    PageScroll.Position = UDim2.new(0, 0, 0, 42)
    PageScroll.BackgroundTransparency = 1
    PageScroll.ScrollBarThickness = 3
    PageScroll.ScrollBarImageColor3 = colors.accent
    PageScroll.BorderSizePixel = 0
    PageScroll.CanvasSize = UDim2.new(0, 0, 0, 0)
    PageScroll.Parent = Content

    local pageLayout = Instance.new("UIListLayout")
    pageLayout.SortOrder = Enum.SortOrder.LayoutOrder
    pageLayout.Padding = UDim.new(0, 6)
    pageLayout.Parent = PageScroll

    local pagePadding = Instance.new("UIPadding")
    pagePadding.PaddingLeft = UDim.new(0, 4)
    pagePadding.PaddingRight = UDim.new(0, 4)
    pagePadding.Parent = PageScroll

    -- Toggle widget builder
    local function createToggle(parent, label, default, order, callback)
        local card = Instance.new("Frame")
        card.Size = UDim2.new(1, -8, 0, 38)
        card.BackgroundColor3 = colors.card
        card.BorderSizePixel = 0
        card.LayoutOrder = order
        card.Parent = parent

        local cCorner = Instance.new("UICorner")
        cCorner.CornerRadius = UDim.new(0, 8)
        cCorner.Parent = card

        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(1, -60, 1, 0)
        lbl.Position = UDim2.new(0, 12, 0, 0)
        lbl.BackgroundTransparency = 1
        lbl.Text = label
        lbl.TextColor3 = colors.text
        lbl.TextSize = 13
        lbl.Font = Enum.Font.Gotham
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.Parent = card

        local toggleBg = Instance.new("Frame")
        toggleBg.Size = UDim2.new(0, 38, 0, 20)
        toggleBg.Position = UDim2.new(1, -50, 0.5, -10)
        toggleBg.BackgroundColor3 = default and colors.toggleOn or colors.toggleOff
        toggleBg.BorderSizePixel = 0
        toggleBg.Parent = card

        local tCorner = Instance.new("UICorner")
        tCorner.CornerRadius = UDim.new(1, 0)
        tCorner.Parent = toggleBg

        local circle = Instance.new("Frame")
        circle.Size = UDim2.new(0, 16, 0, 16)
        circle.Position = default and UDim2.new(1, -18, 0.5, -8) or UDim2.new(0, 2, 0.5, -8)
        circle.BackgroundColor3 = Color3.new(1, 1, 1)
        circle.BorderSizePixel = 0
        circle.Parent = toggleBg

        local cCircle = Instance.new("UICorner")
        cCircle.CornerRadius = UDim.new(1, 0)
        cCircle.Parent = circle

        local toggled = default

        local btn = Instance.new("TextButton")
        btn.Size = UDim2.new(1, 0, 1, 0)
        btn.BackgroundTransparency = 1
        btn.Text = ""
        btn.ZIndex = 2
        btn.Parent = card

        btn.MouseButton1Click:Connect(function()
            toggled = not toggled
            toggleBg.BackgroundColor3 = toggled and colors.toggleOn or colors.toggleOff
            circle.Position = toggled and UDim2.new(1, -18, 0.5, -8) or UDim2.new(0, 2, 0.5, -8)
            if callback then callback(toggled) end
        end)

        return card
    end

    -- Section header builder
    local function createSection(parent, text, order)
        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(1, 0, 0, 24)
        lbl.BackgroundTransparency = 1
        lbl.Text = text
        lbl.TextColor3 = colors.accent
        lbl.TextSize = 12
        lbl.Font = Enum.Font.GothamBold
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.LayoutOrder = order
        lbl.Parent = parent
        return lbl
    end

    -- Dropdown builder
    local function createDropdown(parent, label, options, default, order, callback)
        local card = Instance.new("Frame")
        card.Size = UDim2.new(1, -8, 0, 38)
        card.BackgroundColor3 = colors.card
        card.BorderSizePixel = 0
        card.LayoutOrder = order
        card.Parent = parent

        local cCorner = Instance.new("UICorner")
        cCorner.CornerRadius = UDim.new(0, 8)
        cCorner.Parent = card

        local lbl = Instance.new("TextLabel")
        lbl.Size = UDim2.new(0.5, 0, 1, 0)
        lbl.Position = UDim2.new(0, 12, 0, 0)
        lbl.BackgroundTransparency = 1
        lbl.Text = label
        lbl.TextColor3 = colors.text
        lbl.TextSize = 13
        lbl.Font = Enum.Font.Gotham
        lbl.TextXAlignment = Enum.TextXAlignment.Left
        lbl.Parent = card

        local currentIdx = table.find(options, default) or 1

        local valBtn = Instance.new("TextButton")
        valBtn.Size = UDim2.new(0, 90, 0, 26)
        valBtn.Position = UDim2.new(1, -100, 0.5, -13)
        valBtn.BackgroundColor3 = colors.accentDark
        valBtn.Text = options[currentIdx]
        valBtn.TextColor3 = colors.text
        valBtn.TextSize = 12
        valBtn.Font = Enum.Font.Gotham
        valBtn.BorderSizePixel = 0
        valBtn.ZIndex = 2
        valBtn.Parent = card

        local vCorner = Instance.new("UICorner")
        vCorner.CornerRadius = UDim.new(0, 6)
        vCorner.Parent = valBtn

        valBtn.MouseButton1Click:Connect(function()
            currentIdx = currentIdx % #options + 1
            valBtn.Text = options[currentIdx]
            if callback then callback(options[currentIdx]) end
        end)

        return card
    end

    -- ═══════════════════════════════════════════════
    -- Page content builders
    -- ═══════════════════════════════════════════════
    local pageWidgets = {}

    local function clearPage()
        for _, w in ipairs(pageWidgets) do
            w:Destroy()
        end
        pageWidgets = {}
    end

    local function buildAimPage()
        clearPage()
        local p = PageScroll
        local o = 0

        local function add(w) table.insert(pageWidgets, w) end

        add(createSection(p, "SILENT AIM", o)); o += 1
        add(createToggle(p, "Enable Silent Aim", State.SilentAim, o, function(v)
            State.SilentAim = v
            if v and not State.RaycastHooked then hookRaycast() end
        end)); o += 1
        add(createDropdown(p, "Target", { "Head", "Torso" }, State.SilentAimTarget, o, function(v)
            State.SilentAimTarget = v
        end)); o += 1

        add(createSection(p, "AIMBOT", o)); o += 1
        add(createToggle(p, "Enable Aimbot", State.Aimbot, o, function(v)
            State.Aimbot = v
        end)); o += 1
        add(createDropdown(p, "Target", { "Head", "Torso" }, State.AimbotTarget, o, function(v)
            State.AimbotTarget = v
        end)); o += 1

        add(createSection(p, "TRIGGERBOT", o)); o += 1
        add(createToggle(p, "Enable Triggerbot", State.Triggerbot, o, function(v)
            State.Triggerbot = v
        end)); o += 1

        -- Update canvas
        task.defer(function()
            PageScroll.CanvasSize = UDim2.new(0, 0, 0, pageLayout.AbsoluteContentSize.Y + 10)
        end)
    end

    local function buildESPPage()
        clearPage()
        local p = PageScroll
        local o = 0

        local function add(w) table.insert(pageWidgets, w) end

        add(createSection(p, "ESP", o)); o += 1
        add(createToggle(p, "Enable ESP", State.ESP, o, function(v)
            State.ESP = v
        end)); o += 1
        add(createToggle(p, "Boxes", State.ESPBoxes, o, function(v)
            State.ESPBoxes = v
        end)); o += 1
        add(createToggle(p, "Names", State.ESPNames, o, function(v)
            State.ESPNames = v
        end)); o += 1
        add(createToggle(p, "Health Bars", State.ESPHealth, o, function(v)
            State.ESPHealth = v
        end)); o += 1
        add(createToggle(p, "Tracers", State.ESPTracers, o, function(v)
            State.ESPTracers = v
        end)); o += 1

        task.defer(function()
            PageScroll.CanvasSize = UDim2.new(0, 0, 0, pageLayout.AbsoluteContentSize.Y + 10)
        end)
    end

    local function buildMiscPage()
        clearPage()
        local p = PageScroll
        local o = 0

        local function add(w) table.insert(pageWidgets, w) end

        add(createSection(p, "MISC", o)); o += 1
        add(createToggle(p, "Anti-AFK", true, o, function(v)
            -- Anti-AFK is always on by default
        end)); o += 1

        -- FOV display circle toggle
        add(createToggle(p, "Show Aim FOV Circle", false, o, function(v)
            if v then
                if not State.FOVCircle then
                    State.FOVCircle = Drawing.new("Circle")
                    State.FOVCircle.Radius = Config.AimbotFOV
                    State.FOVCircle.Color = Color3.fromRGB(255, 255, 255)
                    State.FOVCircle.Thickness = 1
                    State.FOVCircle.Filled = false
                    State.FOVCircle.Transparency = 0.5
                    State.FOVCircle.Visible = true
                end
            else
                if State.FOVCircle then
                    State.FOVCircle:Remove()
                    State.FOVCircle = nil
                end
            end
        end)); o += 1

        -- Info label
        local info = Instance.new("TextLabel")
        info.Size = UDim2.new(1, -8, 0, 60)
        info.BackgroundColor3 = colors.card
        info.BorderSizePixel = 0
        info.LayoutOrder = o
        info.Text = "BloxStrike Script\nPlaceVersion: 9986\nToggle GUI: Right Ctrl"
        info.TextColor3 = colors.textDim
        info.TextSize = 11
        info.Font = Enum.Font.Gotham
        info.TextWrapped = true
        info.Parent = p
        add(info)

        local iCorner = Instance.new("UICorner")
        iCorner.CornerRadius = UDim.new(0, 8)
        iCorner.Parent = info

        task.defer(function()
            PageScroll.CanvasSize = UDim2.new(0, 0, 0, pageLayout.AbsoluteContentSize.Y + 10)
        end)
    end

    -- Page switching
    local function switchPage(pageName)
        currentPage = pageName
        TitleText.Text = "BloxStrike — " .. pageName

        for name, btn in pairs(navButtons) do
            if name == pageName then
                btn.BackgroundTransparency = 0.7
                btn.TextColor3 = colors.text
            else
                btn.BackgroundTransparency = 1
                btn.TextColor3 = colors.textDim
            end
        end

        if pageName == "Aim" then
            buildAimPage()
        elseif pageName == "ESP" then
            buildESPPage()
        elseif pageName == "Misc" then
            buildMiscPage()
        end
    end

    -- Connect nav buttons
    for name, btn in pairs(navButtons) do
        btn.MouseButton1Click:Connect(function()
            switchPage(name)
        end)
    end

    -- Close button
    CloseBtn.MouseButton1Click:Connect(function()
        MainFrame.Visible = not MainFrame.Visible
    end)

    -- Toggle GUI with Right Ctrl
    UserInputService.InputBegan:Connect(function(input, processed)
        if processed then return end
        if input.KeyCode == Enum.KeyCode.RightControl then
            MainFrame.Visible = not MainFrame.Visible
        end
    end)

    -- Build initial page
    switchPage("Aim")

    return ScreenGui
end

-- ═══════════════════════════════════════════════════════
-- Anti-AFK
-- ═══════════════════════════════════════════════════════
local function startAntiAFK()
    task.spawn(function()
        while State.Running do
            pcall(function()
                VirtualUser:CaptureController()
                VirtualUser:ClickButton2(Vector2.zero)
            end)
            task.wait(60)
        end
    end)
end

-- ═══════════════════════════════════════════════════════
-- Main Loop — ESP + FOV Circle update
-- ═══════════════════════════════════════════════════════
local function startMainLoop()
    task.spawn(function()
        while State.Running do
            pcall(function()
                -- Refresh team detection periodically
                State.LocalTeamFolder = getLocalTeamFolder()

                -- Update ESP
                updateESP()

                -- Update FOV circle position
                if State.FOVCircle and State.FOVCircle.Visible then
                    State.FOVCircle.Position = Vector2.new(
                        Camera.ViewportSize.X / 2,
                        Camera.ViewportSize.Y / 2
                    )
                end
            end)
            task.wait(1 / 60) -- ~60fps ESP update
        end
    end)
end

-- ═══════════════════════════════════════════════════════
-- Cleanup
-- ═══════════════════════════════════════════════════════
local function cleanup()
    State.Running = false

    -- Remove all ESP drawings
    for _, drawings in pairs(State.ESPObjects) do
        for _, d in pairs(drawings) do
            pcall(function() d:Remove() end)
        end
    end
    State.ESPObjects = {}

    -- Remove FOV circle
    if State.FOVCircle then
        pcall(function() State.FOVCircle:Remove() end)
        State.FOVCircle = nil
    end

    -- Remove GUI
    local gui = game:GetService("CoreGui"):FindFirstChild("BloxStrikeGUI")
    if gui then gui:Destroy() end
end

-- ═══════════════════════════════════════════════════════
-- Init
-- ═══════════════════════════════════════════════════════
do
    -- Validate character folders exist
    if not getCharactersRoot() then
        warn("[BloxStrike] Workspace.Characters folder not found — are you in a match?")
        warn("[BloxStrike] ESP and aim features need an active round with characters spawned")
    end

    createGUI()
    startAntiAFK()
    startMainLoop()
    runAimbot()
    runTriggerbot()

    -- DO NOT hook raycast at load — it breaks shooting
    -- Hook is installed lazily when Silent Aim is first toggled on
    -- (see the toggle callback in buildAimPage)

    print("[BloxStrike] Loaded~ uwu")
    print("[BloxStrike] Toggle GUI: Right Ctrl")
end

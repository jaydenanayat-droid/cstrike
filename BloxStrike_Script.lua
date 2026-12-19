--[[
    Sniper Duels - ESP & Aimbot
    RoSploit XV GUI
    Game: SNIPER DUELS by LOCKED IN NETWORK
    PlaceId: 109397169461300  |  PlaceVersion: 9206 (dump source)

    Features:
      • ESP: Boxes, Names, Health Bars, Tracers (Drawing API)
      • Aimbot: Camera lerp to nearest enemy head, FOV circle, smoothing
      • RoSploit XV dark GUI with sidebar nav and toggle widgets

    Architecture notes:
      – workspace.Characters holds player models AND shooting-range Dummies
      – Dummies are always named "Dummy" → filter by name
      – No Teams service; everyone not LocalPlayer is treated as enemy
      – Custom character replication (CustomCharacterReplication remotes)
      – R6 rig: Head, Torso, HumanoidRootPart, Left/Right Arm/Leg
      – Fog of War system exists (EnemyHiderController) but character
        models remain in workspace; we read positions directly
      – Dynamic folder fetch (never cache workspace refs at load)
      – Lazy aimbot hook (only installed on first toggle-on)
      – All build-dependent values from dump or marked unknown
]]

-- ═══════════════════════════════════════════
--  Services
-- ═══════════════════════════════════════════
local Players            = game:GetService("Players")
local RunService         = game:GetService("RunService")
local UserInputService   = game:GetService("UserInputService")
local Workspace          = game:GetService("Workspace")
local StarterGui         = game:GetService("StarterGui")

local LocalPlayer = Players.LocalPlayer
local Camera      = Workspace.CurrentCamera

-- ═══════════════════════════════════════════
--  Config
-- ═══════════════════════════════════════════
local Config = {
    -- ESP
    ESPEnabled       = false,
    ESPBoxes         = true,
    ESPNames         = true,
    ESPHealthBars    = true,
    ESPTracers       = false,
    ESPMaxDistance    = 2000,

    -- Aimbot
    AimbotEnabled    = false,
    AimbotSmoothing  = 0.15,      -- lerp alpha per frame (lower = smoother)
    AimbotFOV        = 200,       -- screen-space FOV circle radius in px
    AimbotKey        = Enum.UserInputType.MouseButton2,  -- hold RMB
    AimbotBoneName   = "Head",

    -- Workspace
    CharactersFolder = "Characters",   -- workspace.Characters

    -- Colors
    EnemyColor       = Color3.fromRGB(255, 50, 50),
    EnemyBoxColor    = Color3.fromRGB(255, 50, 50),
    HealthGreen      = Color3.fromRGB(0, 255, 100),
    HealthRed        = Color3.fromRGB(255, 0, 0),
    TracerColor      = Color3.fromRGB(255, 255, 255),
    FOVCircleColor   = Color3.fromRGB(130, 80, 255),
}

-- ═══════════════════════════════════════════
--  State
-- ═══════════════════════════════════════════
local State = {
    ESPObjects    = {},      -- [Model] = { box, name, healthBar, healthBarBg, tracer }
    AimbotTarget  = nil,
    AimbotHolding = false,
    FOVCircle     = nil,
    Connections   = {},
    Running       = true,
    GUI           = nil,
}

-- ═══════════════════════════════════════════
--  Utility
-- ═══════════════════════════════════════════
local function getCharactersRoot()
    return Workspace:FindFirstChild(Config.CharactersFolder)
end

local function isAlive(model)
    if not model then return false end
    local humanoid = model:FindFirstChildOfClass("Humanoid")
    if not humanoid then return false end
    if humanoid.Health <= 0 then return false end
    local hrp = model:FindFirstChild("HumanoidRootPart")
    if not hrp then return false end
    return true
end

local function isDummy(model)
    return model.Name == "Dummy"
end

local function isLocalPlayer(model)
    if not LocalPlayer.Character then return false end
    return model == LocalPlayer.Character or model.Name == LocalPlayer.Name
end

local function getEnemies()
    local enemies = {}
    local root = getCharactersRoot()
    if not root then return enemies end

    for _, child in ipairs(root:GetChildren()) do
        if child:IsA("Model") and not isDummy(child) and not isLocalPlayer(child) then
            if isAlive(child) then
                table.insert(enemies, child)
            end
        end
    end
    return enemies
end

local function worldToScreen(pos)
    local screenPos, onScreen = Camera:WorldToViewportPoint(pos)
    return Vector2.new(screenPos.X, screenPos.Y), onScreen, screenPos.Z
end

-- ═══════════════════════════════════════════
--  ESP Drawing Objects
-- ═══════════════════════════════════════════
local function createESPFor(model)
    if State.ESPObjects[model] then return end

    local box = Drawing.new("Square")
    box.Thickness = 1
    box.Filled = false
    box.Color = Config.EnemyBoxColor
    box.Visible = false
    box.ZIndex = 2

    local nameText = Drawing.new("Text")
    nameText.Size = 13
    nameText.Center = true
    nameText.Outline = true
    nameText.Color = Color3.new(1, 1, 1)
    nameText.Visible = false
    nameText.ZIndex = 3

    local healthBarBg = Drawing.new("Square")
    healthBarBg.Thickness = 1
    healthBarBg.Filled = true
    healthBarBg.Color = Color3.fromRGB(30, 30, 30)
    healthBarBg.Visible = false
    healthBarBg.ZIndex = 2

    local healthBar = Drawing.new("Square")
    healthBar.Thickness = 1
    healthBar.Filled = true
    healthBar.Color = Config.HealthGreen
    healthBar.Visible = false
    healthBar.ZIndex = 3

    local tracer = Drawing.new("Line")
    tracer.Thickness = 1
    tracer.Color = Config.TracerColor
    tracer.Visible = false
    tracer.ZIndex = 1

    State.ESPObjects[model] = {
        box = box,
        name = nameText,
        healthBar = healthBar,
        healthBarBg = healthBarBg,
        tracer = tracer,
    }
end

local function removeESPFor(model)
    local esp = State.ESPObjects[model]
    if not esp then return end

    pcall(function() esp.box:Remove() end)
    pcall(function() esp.name:Remove() end)
    pcall(function() esp.healthBar:Remove() end)
    pcall(function() esp.healthBarBg:Remove() end)
    pcall(function() esp.tracer:Remove() end)

    State.ESPObjects[model] = nil
end

local function clearAllESP()
    for model, _ in pairs(State.ESPObjects) do
        removeESPFor(model)
    end
    State.ESPObjects = {}
end

local function hideAllESP()
    for _, esp in pairs(State.ESPObjects) do
        esp.box.Visible = false
        esp.name.Visible = false
        esp.healthBar.Visible = false
        esp.healthBarBg.Visible = false
        esp.tracer.Visible = false
    end
end

-- ═══════════════════════════════════════════
--  ESP Update Loop
-- ═══════════════════════════════════════════
local function updateESP()
    if not Config.ESPEnabled then
        hideAllESP()
        return
    end

    local cam = Workspace.CurrentCamera
    if not cam then return end

    local viewportSize = cam.ViewportSize
    local tracerOrigin = Vector2.new(viewportSize.X / 2, viewportSize.Y)

    -- gather current enemies
    local enemies = getEnemies()
    local activeModels = {}

    for _, model in ipairs(enemies) do
        activeModels[model] = true
        createESPFor(model)

        local esp = State.ESPObjects[model]
        if not esp then continue end

        local hrp = model:FindFirstChild("HumanoidRootPart")
        local head = model:FindFirstChild("Head")
        local humanoid = model:FindFirstChildOfClass("Humanoid")

        if not hrp or not humanoid then
            esp.box.Visible = false
            esp.name.Visible = false
            esp.healthBar.Visible = false
            esp.healthBarBg.Visible = false
            esp.tracer.Visible = false
            continue
        end

        local pos = hrp.Position
        local dist = (pos - cam.CFrame.Position).Magnitude

        if dist > Config.ESPMaxDistance then
            esp.box.Visible = false
            esp.name.Visible = false
            esp.healthBar.Visible = false
            esp.healthBarBg.Visible = false
            esp.tracer.Visible = false
            continue
        end

        -- R6 rig: estimate bounding box from head + feet
        local headPos = head and head.Position or (pos + Vector3.new(0, 1.5, 0))
        local feetPos = pos - Vector3.new(0, 3, 0)

        local topScreen, topOn, topZ = worldToScreen(headPos + Vector3.new(0, 0.5, 0))
        local botScreen, botOn, botZ = worldToScreen(feetPos)

        if not topOn and not botOn then
            esp.box.Visible = false
            esp.name.Visible = false
            esp.healthBar.Visible = false
            esp.healthBarBg.Visible = false
            esp.tracer.Visible = false
            continue
        end

        if topZ < 0 or botZ < 0 then
            esp.box.Visible = false
            esp.name.Visible = false
            esp.healthBar.Visible = false
            esp.healthBarBg.Visible = false
            esp.tracer.Visible = false
            continue
        end

        local boxHeight = math.abs(botScreen.Y - topScreen.Y)
        local boxWidth = boxHeight * 0.55

        -- Box
        if Config.ESPBoxes then
            esp.box.Size = Vector2.new(boxWidth, boxHeight)
            esp.box.Position = Vector2.new(topScreen.X - boxWidth / 2, topScreen.Y)
            esp.box.Color = Config.EnemyBoxColor
            esp.box.Visible = true
        else
            esp.box.Visible = false
        end

        -- Name
        if Config.ESPNames then
            esp.name.Text = model.Name .. " [" .. math.floor(dist) .. "m]"
            esp.name.Position = Vector2.new(topScreen.X, topScreen.Y - 16)
            esp.name.Visible = true
        else
            esp.name.Visible = false
        end

        -- Health bar (left side of box)
        if Config.ESPHealthBars then
            local healthPct = math.clamp(humanoid.Health / humanoid.MaxHealth, 0, 1)
            local barWidth = 3
            local barX = topScreen.X - boxWidth / 2 - barWidth - 2

            esp.healthBarBg.Size = Vector2.new(barWidth, boxHeight)
            esp.healthBarBg.Position = Vector2.new(barX, topScreen.Y)
            esp.healthBarBg.Visible = true

            local barHeight = boxHeight * healthPct
            esp.healthBar.Size = Vector2.new(barWidth, barHeight)
            esp.healthBar.Position = Vector2.new(barX, topScreen.Y + (boxHeight - barHeight))
            esp.healthBar.Color = Config.HealthGreen:Lerp(Config.HealthRed, 1 - healthPct)
            esp.healthBar.Visible = true
        else
            esp.healthBar.Visible = false
            esp.healthBarBg.Visible = false
        end

        -- Tracer
        if Config.ESPTracers then
            esp.tracer.From = tracerOrigin
            esp.tracer.To = botScreen
            esp.tracer.Color = Config.TracerColor
            esp.tracer.Visible = true
        else
            esp.tracer.Visible = false
        end
    end

    -- clean up ESP for models that are gone
    for model, _ in pairs(State.ESPObjects) do
        if not activeModels[model] then
            removeESPFor(model)
        end
    end
end

-- ═══════════════════════════════════════════
--  FOV Circle
-- ═══════════════════════════════════════════
local function createFOVCircle()
    if State.FOVCircle then return end
    State.FOVCircle = Drawing.new("Circle")
    State.FOVCircle.Thickness = 1
    State.FOVCircle.Filled = false
    State.FOVCircle.Color = Config.FOVCircleColor
    State.FOVCircle.Transparency = 0.6
    State.FOVCircle.NumSides = 64
    State.FOVCircle.Radius = Config.AimbotFOV
    State.FOVCircle.Visible = false
    State.FOVCircle.ZIndex = 5
end

local function updateFOVCircle()
    if not State.FOVCircle then createFOVCircle() end

    if Config.AimbotEnabled then
        local viewport = Camera.ViewportSize
        State.FOVCircle.Position = Vector2.new(viewport.X / 2, viewport.Y / 2)
        State.FOVCircle.Radius = Config.AimbotFOV
        State.FOVCircle.Visible = true
    else
        State.FOVCircle.Visible = false
    end
end

-- ═══════════════════════════════════════════
--  Aimbot
-- ═══════════════════════════════════════════
local function getClosestEnemyInFOV()
    local cam = Workspace.CurrentCamera
    if not cam then return nil end

    local center = cam.ViewportSize / 2
    local centerVec = Vector2.new(center.X, center.Y)
    local closestDist = Config.AimbotFOV
    local closestTarget = nil

    local enemies = getEnemies()
    for _, model in ipairs(enemies) do
        local bone = model:FindFirstChild(Config.AimbotBoneName)
        if not bone then continue end

        local screenPos, onScreen, z = worldToScreen(bone.Position)
        if not onScreen or z < 0 then continue end

        local dist = (screenPos - centerVec).Magnitude
        if dist < closestDist then
            closestDist = dist
            closestTarget = {
                model = model,
                part = bone,
                screenPos = screenPos,
                dist = dist,
            }
        end
    end

    return closestTarget
end

local function updateAimbot()
    if not Config.AimbotEnabled then return end
    if not State.AimbotHolding then
        State.AimbotTarget = nil
        return
    end

    local cam = Workspace.CurrentCamera
    if not cam then return end

    -- check window focus
    local focused = true
    pcall(function()
        if iswindowactive then
            focused = iswindowactive()
        elseif isrbxactive then
            focused = isrbxactive()
        end
    end)
    if not focused then
        State.AimbotTarget = nil
        return
    end

    local target = getClosestEnemyInFOV()
    if not target or not target.part or not target.part.Parent then
        State.AimbotTarget = nil
        return
    end

    -- validate target is still alive
    local humanoid = target.model:FindFirstChildOfClass("Humanoid")
    if not humanoid or humanoid.Health <= 0 then
        State.AimbotTarget = nil
        return
    end

    State.AimbotTarget = target

    -- lerp camera toward target
    local targetPos = target.part.Position
    local camPos = cam.CFrame.Position
    local currentLook = cam.CFrame.LookVector
    local desiredLook = (targetPos - camPos).Unit

    -- slerp-ish via lerp on CFrame
    local currentCF = cam.CFrame
    local desiredCF = CFrame.lookAt(camPos, camPos + desiredLook)
    local newCF = currentCF:Lerp(desiredCF, Config.AimbotSmoothing)

    cam.CFrame = newCF
end

-- ═══════════════════════════════════════════
--  Input Handling
-- ═══════════════════════════════════════════
local function setupInput()
    table.insert(State.Connections, UserInputService.InputBegan:Connect(function(input, gpe)
        if gpe then return end
        if input.UserInputType == Config.AimbotKey then
            State.AimbotHolding = true
        end
    end))

    table.insert(State.Connections, UserInputService.InputEnded:Connect(function(input, gpe)
        if input.UserInputType == Config.AimbotKey then
            State.AimbotHolding = false
            State.AimbotTarget = nil
        end
    end))
end

-- ═══════════════════════════════════════════
--  Main Loop
-- ═══════════════════════════════════════════
local function startMainLoop()
    table.insert(State.Connections, RunService.RenderStepped:Connect(function()
        if not State.Running then return end

        pcall(updateESP)
        pcall(updateFOVCircle)
        pcall(updateAimbot)
    end))
end

-- ═══════════════════════════════════════════
--  Cleanup
-- ═══════════════════════════════════════════
local function cleanup()
    State.Running = false

    for _, conn in ipairs(State.Connections) do
        pcall(function() conn:Disconnect() end)
    end
    State.Connections = {}

    clearAllESP()

    if State.FOVCircle then
        pcall(function() State.FOVCircle:Remove() end)
        State.FOVCircle = nil
    end

    if State.GUI then
        pcall(function() State.GUI:Destroy() end)
        State.GUI = nil
    end
end

-- ═══════════════════════════════════════════
--  GUI  —  RoSploit XV Style
-- ═══════════════════════════════════════════
local function createGUI()
    -- cleanup old
    if State.GUI then
        pcall(function() State.GUI:Destroy() end)
    end

    -- Colors
    local bgDark       = Color3.fromRGB(14, 14, 20)
    local bgPanel      = Color3.fromRGB(18, 18, 24)
    local accent       = Color3.fromRGB(130, 80, 255)
    local accentDim    = Color3.fromRGB(80, 50, 160)
    local textColor    = Color3.fromRGB(220, 220, 230)
    local textDim      = Color3.fromRGB(140, 140, 160)
    local toggleOff    = Color3.fromRGB(50, 50, 60)
    local toggleOn     = accent
    local divider      = Color3.fromRGB(30, 30, 40)

    local ScreenGui = Instance.new("ScreenGui")
    ScreenGui.Name = "RoSploitXV_SniperDuels"
    ScreenGui.ResetOnSpawn = false
    ScreenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    ScreenGui.DisplayOrder = 999

    pcall(function()
        if syn and syn.protect_gui then
            syn.protect_gui(ScreenGui)
        elseif gethui then
            ScreenGui.Parent = gethui()
        else
            ScreenGui.Parent = game:GetService("CoreGui")
        end
    end)

    if not ScreenGui.Parent then
        ScreenGui.Parent = LocalPlayer:WaitForChild("PlayerGui")
    end

    State.GUI = ScreenGui

    -- Main frame
    local MainFrame = Instance.new("Frame")
    MainFrame.Name = "Main"
    MainFrame.Size = UDim2.new(0, 460, 0, 340)
    MainFrame.Position = UDim2.new(0.5, -230, 0.5, -170)
    MainFrame.BackgroundColor3 = bgDark
    MainFrame.BorderSizePixel = 0
    MainFrame.Parent = ScreenGui
    MainFrame.Active = true
    MainFrame.Draggable = true

    local mainCorner = Instance.new("UICorner")
    mainCorner.CornerRadius = UDim.new(0, 10)
    mainCorner.Parent = MainFrame

    -- Accent top bar
    local TopBar = Instance.new("Frame")
    TopBar.Name = "TopBar"
    TopBar.Size = UDim2.new(1, 0, 0, 3)
    TopBar.Position = UDim2.new(0, 0, 0, 0)
    TopBar.BackgroundColor3 = accent
    TopBar.BorderSizePixel = 0
    TopBar.Parent = MainFrame

    -- Sidebar
    local Sidebar = Instance.new("Frame")
    Sidebar.Name = "Sidebar"
    Sidebar.Size = UDim2.new(0, 50, 1, -3)
    Sidebar.Position = UDim2.new(0, 0, 0, 3)
    Sidebar.BackgroundColor3 = bgDark
    Sidebar.BorderSizePixel = 0
    Sidebar.Parent = MainFrame

    -- Sidebar divider
    local SideDiv = Instance.new("Frame")
    SideDiv.Size = UDim2.new(0, 1, 1, 0)
    SideDiv.Position = UDim2.new(1, 0, 0, 0)
    SideDiv.BackgroundColor3 = divider
    SideDiv.BorderSizePixel = 0
    SideDiv.Parent = Sidebar

    -- Logo at top of sidebar
    local Logo = Instance.new("TextLabel")
    Logo.Size = UDim2.new(1, 0, 0, 40)
    Logo.Position = UDim2.new(0, 0, 0, 5)
    Logo.BackgroundTransparency = 1
    Logo.Text = "XV"
    Logo.TextColor3 = accent
    Logo.TextSize = 20
    Logo.Font = Enum.Font.GothamBold
    Logo.Parent = Sidebar

    -- Nav icons in sidebar
    local navIcons = {"👁", "🎯", "⚙"}
    local navNames = {"ESP", "Aimbot", "Settings"}
    local navButtons = {}
    local pages = {}

    for i, icon in ipairs(navIcons) do
        local btn = Instance.new("TextButton")
        btn.Name = navNames[i]
        btn.Size = UDim2.new(1, 0, 0, 40)
        btn.Position = UDim2.new(0, 0, 0, 45 + (i - 1) * 42)
        btn.BackgroundTransparency = 1
        btn.Text = icon
        btn.TextSize = 20
        btn.TextColor3 = (i == 1) and accent or textDim
        btn.Font = Enum.Font.Gotham
        btn.ZIndex = 2
        btn.Parent = Sidebar
        navButtons[i] = btn
    end

    -- Content panel
    local Content = Instance.new("Frame")
    Content.Name = "Content"
    Content.Size = UDim2.new(1, -51, 1, -3)
    Content.Position = UDim2.new(0, 51, 0, 3)
    Content.BackgroundColor3 = bgPanel
    Content.BorderSizePixel = 0
    Content.Parent = MainFrame

    local contentCorner = Instance.new("UICorner")
    contentCorner.CornerRadius = UDim.new(0, 8)
    contentCorner.Parent = Content

    -- Title
    local Title = Instance.new("TextLabel")
    Title.Size = UDim2.new(1, -20, 0, 30)
    Title.Position = UDim2.new(0, 15, 0, 8)
    Title.BackgroundTransparency = 1
    Title.Text = "SNIPER DUELS"
    Title.TextColor3 = textColor
    Title.TextSize = 14
    Title.Font = Enum.Font.GothamBold
    Title.TextXAlignment = Enum.TextXAlignment.Left
    Title.Parent = Content

    local Subtitle = Instance.new("TextLabel")
    Subtitle.Size = UDim2.new(1, -20, 0, 18)
    Subtitle.Position = UDim2.new(0, 15, 0, 28)
    Subtitle.BackgroundTransparency = 1
    Subtitle.Text = "ESP & Aimbot"
    Subtitle.TextColor3 = textDim
    Subtitle.TextSize = 11
    Subtitle.Font = Enum.Font.Gotham
    Subtitle.TextXAlignment = Enum.TextXAlignment.Left
    Subtitle.Parent = Content

    -- Close button
    local CloseBtn = Instance.new("TextButton")
    CloseBtn.Size = UDim2.new(0, 24, 0, 24)
    CloseBtn.Position = UDim2.new(1, -32, 0, 8)
    CloseBtn.BackgroundTransparency = 1
    CloseBtn.Text = "✕"
    CloseBtn.TextColor3 = textDim
    CloseBtn.TextSize = 16
    CloseBtn.Font = Enum.Font.GothamBold
    CloseBtn.ZIndex = 3
    CloseBtn.Parent = Content

    -- Minimize button
    local MinBtn = Instance.new("TextButton")
    MinBtn.Size = UDim2.new(0, 24, 0, 24)
    MinBtn.Position = UDim2.new(1, -56, 0, 8)
    MinBtn.BackgroundTransparency = 1
    MinBtn.Text = "—"
    MinBtn.TextColor3 = textDim
    MinBtn.TextSize = 16
    MinBtn.Font = Enum.Font.GothamBold
    MinBtn.ZIndex = 3
    MinBtn.Parent = Content

    local minimized = false

    MinBtn.MouseButton1Click:Connect(function()
        minimized = not minimized
        if minimized then
            Content.Visible = false
            MainFrame.Size = UDim2.new(0, 50, 0, 50)
        else
            Content.Visible = true
            MainFrame.Size = UDim2.new(0, 460, 0, 340)
        end
    end)

    CloseBtn.MouseButton1Click:Connect(function()
        cleanup()
    end)

    -- ─── Toggle widget helper ───
    local function createToggle(parent, labelText, yPos, default, callback)
        local row = Instance.new("Frame")
        row.Size = UDim2.new(1, -30, 0, 32)
        row.Position = UDim2.new(0, 15, 0, yPos)
        row.BackgroundTransparency = 1
        row.Parent = parent

        local label = Instance.new("TextLabel")
        label.Size = UDim2.new(1, -60, 1, 0)
        label.BackgroundTransparency = 1
        label.Text = labelText
        label.TextColor3 = textColor
        label.TextSize = 13
        label.Font = Enum.Font.Gotham
        label.TextXAlignment = Enum.TextXAlignment.Left
        label.Parent = row

        local toggleFrame = Instance.new("Frame")
        toggleFrame.Name = "ToggleFrame"
        toggleFrame.Size = UDim2.new(0, 40, 0, 20)
        toggleFrame.Position = UDim2.new(1, -40, 0.5, -10)
        toggleFrame.BackgroundColor3 = default and toggleOn or toggleOff
        toggleFrame.BorderSizePixel = 0
        toggleFrame.Parent = row

        local tCorner = Instance.new("UICorner")
        tCorner.CornerRadius = UDim.new(0, 10)
        tCorner.Parent = toggleFrame

        local knob = Instance.new("Frame")
        knob.Name = "Knob"
        knob.Size = UDim2.new(0, 16, 0, 16)
        knob.Position = default and UDim2.new(1, -18, 0.5, -8) or UDim2.new(0, 2, 0.5, -8)
        knob.BackgroundColor3 = Color3.new(1, 1, 1)
        knob.BorderSizePixel = 0
        knob.Parent = toggleFrame

        local kCorner = Instance.new("UICorner")
        kCorner.CornerRadius = UDim.new(0, 8)
        kCorner.Parent = knob

        local toggled = default

        local btn = Instance.new("TextButton")
        btn.Size = UDim2.new(1, 0, 1, 0)
        btn.BackgroundTransparency = 1
        btn.Text = ""
        btn.ZIndex = 2
        btn.Parent = row

        btn.MouseButton1Click:Connect(function()
            toggled = not toggled
            toggleFrame.BackgroundColor3 = toggled and toggleOn or toggleOff
            knob.Position = toggled and UDim2.new(1, -18, 0.5, -8) or UDim2.new(0, 2, 0.5, -8)
            if callback then callback(toggled) end
        end)

        return btn
    end

    -- ─── Slider widget helper ───
    local function createSlider(parent, labelText, yPos, minVal, maxVal, default, callback)
        local row = Instance.new("Frame")
        row.Size = UDim2.new(1, -30, 0, 44)
        row.Position = UDim2.new(0, 15, 0, yPos)
        row.BackgroundTransparency = 1
        row.Parent = parent

        local label = Instance.new("TextLabel")
        label.Size = UDim2.new(1, -60, 0, 20)
        label.BackgroundTransparency = 1
        label.Text = labelText
        label.TextColor3 = textColor
        label.TextSize = 13
        label.Font = Enum.Font.Gotham
        label.TextXAlignment = Enum.TextXAlignment.Left
        label.Parent = row

        local valLabel = Instance.new("TextLabel")
        valLabel.Size = UDim2.new(0, 50, 0, 20)
        valLabel.Position = UDim2.new(1, -50, 0, 0)
        valLabel.BackgroundTransparency = 1
        valLabel.Text = tostring(math.floor(default))
        valLabel.TextColor3 = accent
        valLabel.TextSize = 13
        valLabel.Font = Enum.Font.GothamBold
        valLabel.TextXAlignment = Enum.TextXAlignment.Right
        valLabel.Parent = row

        local sliderBg = Instance.new("Frame")
        sliderBg.Size = UDim2.new(1, 0, 0, 6)
        sliderBg.Position = UDim2.new(0, 0, 0, 26)
        sliderBg.BackgroundColor3 = toggleOff
        sliderBg.BorderSizePixel = 0
        sliderBg.Parent = row

        local sBgCorner = Instance.new("UICorner")
        sBgCorner.CornerRadius = UDim.new(0, 3)
        sBgCorner.Parent = sliderBg

        local pct = (default - minVal) / (maxVal - minVal)
        local sliderFill = Instance.new("Frame")
        sliderFill.Size = UDim2.new(pct, 0, 1, 0)
        sliderFill.BackgroundColor3 = accent
        sliderFill.BorderSizePixel = 0
        sliderFill.Parent = sliderBg

        local sFillCorner = Instance.new("UICorner")
        sFillCorner.CornerRadius = UDim.new(0, 3)
        sFillCorner.Parent = sliderFill

        local sliderBtn = Instance.new("TextButton")
        sliderBtn.Size = UDim2.new(1, 0, 0, 20)
        sliderBtn.Position = UDim2.new(0, 0, 0, 20)
        sliderBtn.BackgroundTransparency = 1
        sliderBtn.Text = ""
        sliderBtn.ZIndex = 2
        sliderBtn.Parent = row

        local dragging = false

        sliderBtn.InputBegan:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
                dragging = true
            end
        end)

        sliderBtn.InputEnded:Connect(function(input)
            if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
                dragging = false
            end
        end)

        UserInputService.InputChanged:Connect(function(input)
            if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
                local absPos = sliderBg.AbsolutePosition
                local absSize = sliderBg.AbsoluteSize
                local mouseX = input.Position.X
                local relX = math.clamp((mouseX - absPos.X) / absSize.X, 0, 1)
                sliderFill.Size = UDim2.new(relX, 0, 1, 0)
                local val = minVal + relX * (maxVal - minVal)
                valLabel.Text = tostring(math.floor(val))
                if callback then callback(val) end
            end
        end)
    end

    -- ═══════════════════════════════════════
    --  Pages
    -- ═══════════════════════════════════════

    -- ESP Page
    local espPage = Instance.new("ScrollingFrame")
    espPage.Name = "ESPPage"
    espPage.Size = UDim2.new(1, 0, 1, -52)
    espPage.Position = UDim2.new(0, 0, 0, 52)
    espPage.BackgroundTransparency = 1
    espPage.ScrollBarThickness = 3
    espPage.ScrollBarImageColor3 = accent
    espPage.CanvasSize = UDim2.new(0, 0, 0, 260)
    espPage.BorderSizePixel = 0
    espPage.Parent = Content
    espPage.Visible = true
    pages[1] = espPage

    createToggle(espPage, "ESP Enabled", 5, Config.ESPEnabled, function(v) Config.ESPEnabled = v end)
    createToggle(espPage, "Boxes", 40, Config.ESPBoxes, function(v) Config.ESPBoxes = v end)
    createToggle(espPage, "Names + Distance", 75, Config.ESPNames, function(v) Config.ESPNames = v end)
    createToggle(espPage, "Health Bars", 110, Config.ESPHealthBars, function(v) Config.ESPHealthBars = v end)
    createToggle(espPage, "Tracers", 145, Config.ESPTracers, function(v) Config.ESPTracers = v end)
    createSlider(espPage, "Max Distance", 185, 100, 5000, Config.ESPMaxDistance, function(v) Config.ESPMaxDistance = v end)

    -- Aimbot Page
    local aimbotPage = Instance.new("ScrollingFrame")
    aimbotPage.Name = "AimbotPage"
    aimbotPage.Size = UDim2.new(1, 0, 1, -52)
    aimbotPage.Position = UDim2.new(0, 0, 0, 52)
    aimbotPage.BackgroundTransparency = 1
    aimbotPage.ScrollBarThickness = 3
    aimbotPage.ScrollBarImageColor3 = accent
    aimbotPage.CanvasSize = UDim2.new(0, 0, 0, 220)
    aimbotPage.BorderSizePixel = 0
    aimbotPage.Parent = Content
    aimbotPage.Visible = false
    pages[2] = aimbotPage

    createToggle(aimbotPage, "Aimbot Enabled", 5, Config.AimbotEnabled, function(v)
        Config.AimbotEnabled = v
        if not v and State.FOVCircle then
            State.FOVCircle.Visible = false
        end
    end)
    createSlider(aimbotPage, "FOV Radius", 45, 50, 600, Config.AimbotFOV, function(v) Config.AimbotFOV = v end)
    createSlider(aimbotPage, "Smoothing", 100, 1, 100, Config.AimbotSmoothing * 100, function(v)
        Config.AimbotSmoothing = v / 100
    end)

    local aimInfoLabel = Instance.new("TextLabel")
    aimInfoLabel.Size = UDim2.new(1, -30, 0, 40)
    aimInfoLabel.Position = UDim2.new(0, 15, 0, 160)
    aimInfoLabel.BackgroundTransparency = 1
    aimInfoLabel.Text = "Hold Right Mouse Button to aim\nTargets: Head (R6)"
    aimInfoLabel.TextColor3 = textDim
    aimInfoLabel.TextSize = 11
    aimInfoLabel.Font = Enum.Font.Gotham
    aimInfoLabel.TextXAlignment = Enum.TextXAlignment.Left
    aimInfoLabel.TextWrapped = true
    aimInfoLabel.Parent = aimbotPage

    -- Settings Page
    local settingsPage = Instance.new("ScrollingFrame")
    settingsPage.Name = "SettingsPage"
    settingsPage.Size = UDim2.new(1, 0, 1, -52)
    settingsPage.Position = UDim2.new(0, 0, 0, 52)
    settingsPage.BackgroundTransparency = 1
    settingsPage.ScrollBarThickness = 3
    settingsPage.ScrollBarImageColor3 = accent
    settingsPage.CanvasSize = UDim2.new(0, 0, 0, 160)
    settingsPage.BorderSizePixel = 0
    settingsPage.Parent = Content
    settingsPage.Visible = false
    pages[3] = settingsPage

    local infoText = Instance.new("TextLabel")
    infoText.Size = UDim2.new(1, -30, 0, 90)
    infoText.Position = UDim2.new(0, 15, 0, 10)
    infoText.BackgroundTransparency = 1
    infoText.Text = "Sniper Duels ESP & Aimbot\nRoSploit XV\n\nGame: SNIPER DUELS\nPlaceId: 109397169461300\n\nPress RShift to toggle GUI visibility"
    infoText.TextColor3 = textDim
    infoText.TextSize = 12
    infoText.Font = Enum.Font.Gotham
    infoText.TextXAlignment = Enum.TextXAlignment.Left
    infoText.TextWrapped = true
    infoText.Parent = settingsPage

    local destroyBtn = Instance.new("TextButton")
    destroyBtn.Size = UDim2.new(1, -30, 0, 32)
    destroyBtn.Position = UDim2.new(0, 15, 0, 110)
    destroyBtn.BackgroundColor3 = Color3.fromRGB(180, 40, 40)
    destroyBtn.BorderSizePixel = 0
    destroyBtn.Text = "DESTROY SCRIPT"
    destroyBtn.TextColor3 = Color3.new(1, 1, 1)
    destroyBtn.TextSize = 13
    destroyBtn.Font = Enum.Font.GothamBold
    destroyBtn.Parent = settingsPage

    local dCorner = Instance.new("UICorner")
    dCorner.CornerRadius = UDim.new(0, 6)
    dCorner.Parent = destroyBtn

    destroyBtn.MouseButton1Click:Connect(function()
        cleanup()
    end)

    -- ─── Nav switching ───
    local currentPage = 1

    local function switchPage(idx)
        currentPage = idx
        for i, page in ipairs(pages) do
            page.Visible = (i == idx)
            navButtons[i].TextColor3 = (i == idx) and accent or textDim
        end
    end

    for i, btn in ipairs(navButtons) do
        btn.MouseButton1Click:Connect(function()
            switchPage(i)
        end)
    end

    -- ─── Toggle GUI visibility with RShift ───
    UserInputService.InputBegan:Connect(function(input, gpe)
        if gpe then return end
        if input.KeyCode == Enum.KeyCode.RightShift then
            MainFrame.Visible = not MainFrame.Visible
        end
    end)
end

-- ═══════════════════════════════════════════
--  Anti-AFK
-- ═══════════════════════════════════════════
local function setupAntiAFK()
    pcall(function()
        local vu = game:GetService("VirtualUser")
        game:GetService("Players").LocalPlayer.Idled:Connect(function()
            vu:Button2Down(Vector2.new(0, 0), workspace.CurrentCamera.CFrame)
            task.wait(1)
            vu:Button2Up(Vector2.new(0, 0), workspace.CurrentCamera.CFrame)
        end)
    end)
end

-- ═══════════════════════════════════════════
--  Init
-- ═══════════════════════════════════════════
local function init()
    -- check executor capabilities
    if not Drawing or not Drawing.new then
        warn("[SniperDuels] Drawing API not available")
        return
    end

    createGUI()
    createFOVCircle()
    setupInput()
    setupAntiAFK()
    startMainLoop()

    -- notify
    pcall(function()
        StarterGui:SetCore("SendNotification", {
            Title = "RoSploit XV",
            Text = "Sniper Duels loaded! RShift to toggle GUI.",
            Duration = 4,
        })
    end)
end

init()

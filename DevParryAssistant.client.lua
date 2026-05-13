--[[
	Mink Ball — client helper (blade-ball style).
	Place as LocalScript under StarterPlayer > StarterPlayerScripts (or PlayerScripts).

	Ball folder discovery runs in the background (CONFIG.DeferBallRootInit) so the UI is not blocked for up to WaitForBallRootSeconds.
	Menu: Insert or RightShift, or MINK MENU (lower-left). Threat, ball speed, ETA, and the ring live in a right-side panel. Set CONFIG.SkipBootSplash = false to restore the animated boot screen.
	Set CONFIG.StartupNotification = nil to disable the toast.
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local StarterGui = game:GetService("StarterGui")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local TweenService = game:GetService("TweenService")

local Player = Players.LocalPlayer or Players.PlayerAdded:Wait()

local _parent = typeof(script) == "Instance" and script.Parent or nil
if _parent and _parent:IsA("Model") and Players:GetPlayerFromCharacter(_parent) == Player then
	warn("[MinkBall] Put this script under StarterPlayer > StarterPlayerScripts — not under Character.")
end

--------------------------------------------------------------------- CONFIG
local CONFIG = {
	BallRootFolderNames = { "Balls" },
	RealBallAttribute = "realBall",
	TargetHighlightName = "Highlight",
	RemotesFolderName = "Remotes",
	ParryRemoteName = "Parry",
	TargetUserIdAttribute = nil,
	TargetNameAttribute = nil,
	ZoomiesAttachmentName = "zoomies",
	AutoParryCooldown = 0.09,
	AutoParryCooldownFast = 0.055,
	BallSpeedForFastCooldown = 220,
	ParryFallbackRatioBonus = 0.18,
	ParryVirtualKeyCode = Enum.KeyCode.F,
	AutoMoveRequireBallInWorkspace = true,
	AutoMoveDisableWithinStudsOfRespawn = 76,
	TriangleScaleStuds = 32,
	TriangleReachStuds = 5,
	PreferAssemblyVelocityAbove = 0.25,
	WaitForBallRootSeconds = 12,
	-- Wait for Balls in a background thread so the menu + HUD can load immediately.
	DeferBallRootInit = true,
	-- Skip the 2s boot splash so the panel can open right away (set false for animated boot).
	SkipBootSplash = true,
	-- Raise above most game overlays (Blade Ball UIs often use high DisplayOrder).
	MenuDisplayOrder = 2147483647,
	BallRootPaths = {},
	StartupNotification = {
		Title = "Mink Ball",
		Text = "Systems online.",
		Duration = 6,
		Button1 = "OK",
		DelayBeforeSeconds = 0.5,
	},
	VisualizerRingRadiusStuds = 7.2,
	-- Glass ring height uses Head when present, else HRP + this offset (studs).
	RingHeightAboveHeadStuds = 4.8,
	-- Mink Ball AI: extra scan cadence + looser ratio (assembly-heavy velocity).
	MinkBallAIScanIntervalSec = 0.048,
	MinkBallAIRatioExtra = 0.11,
	StandoffLooseNoTarget = true,
	StandoffSpeedFloorStudsPerSec = 18,
	CombatNearbyStuds = 32,
	CombatNearbyMinHumanoidSpeed = 14,
	EmergencyParryDistStuds = 22,
	EmergencyParryClosingStuds = 75,
	EmergencyParryDistCloseStuds = 11,
	EmergencyParryClosingCloseStuds = 38,
	-- Position jump in one sample window → treat as teleport-style move (studs).
	TeleportStepStuds = 26,
	TeleportSampleMaxAgeSec = 0.38,
}

--------------------------------------------------------------------- combat tuning (Hub-style ratio + PreSim)
local autoParryEnabled = false
local lastAutoParryTick = 0
local targetNameMode: "off" | "target" | "config" = "target"

local maxTimeToImpact = 0.09
local minTimeToImpact = 0.008
local maxThreatDistance = 62
local minClosingStudsPerSec = 22
local minApproachCos = 0.86
local requireHighlightForAutoParry = false
local requireRealBallMarker = true
local useRatioTimingInsteadOfGeometric = true
local maxDistanceOverSpeed = 0.62
local useHubStyleLatch = true
local virtualClickPressOnly = false
local showVisualizer = true
local useTimingFallback = true
local fallbackRatioBonus = CONFIG.ParryFallbackRatioBonus
local standoffLooseNoTarget = CONFIG.StandoffLooseNoTarget

local parryLatchConsumed = false
local targetAttrConn: RBXScriptConnection? = nil

local vizWorldFolder: Folder? = nil
local vizRingPart: BasePart? = nil
local vizRingAccent: BasePart? = nil
local vizHudGui: ScreenGui? = nil
local vizHudDonutStroke: UIStroke? = nil
local vizLabelRatio: TextLabel? = nil
local vizLabelDist: TextLabel? = nil
local vizLabelCombat: TextLabel? = nil

local trackedBalls: { [BasePart]: boolean } = {}
local ballSample: { [BasePart]: { lastPos: Vector3, lastTick: number } } = {}
local ballRoots: { Instance } = {}
local ringRecoverGateTick = 0
local minkBallAIScanAccum = 0

local minkBallAIEnabled = false
local themeRgbCycle = false
local minkThemeName = "cyan"
local crosshairEnabled = false
local hitFlashEnabled = false
local ballTrailsEnabled = false
local parryRadiusHudEnabled = true
local watermarkEnabled = true
local mobileFloatEnabled = false
local antiAfkEnabled = false
local smoothFps = 60
local accentCycleHue = 0
local trailByBall: { [BasePart]: Trail } = {}

local telemetryGui: ScreenGui? = nil
local uiStatusParry: TextLabel? = nil
local uiStatusPing: TextLabel? = nil
local uiStatusFps: TextLabel? = nil
local uiThreatLabel: TextLabel? = nil
local uiBallSpeedFill: Frame? = nil
local uiParryRadiusRing: Frame? = nil
local uiParryRadiusStroke: UIStroke? = nil
local uiCrosshair: Frame? = nil
local uiHitFlash: Frame? = nil
local uiWatermark: TextLabel? = nil
local uiMobileParry: TextButton? = nil
local uiMobileMenu: TextButton? = nil
local uiToastHolder: Frame? = nil
local uiThemeStrokeRefs: { UIStroke } = {}
local uiPredLabel: TextLabel? = nil

local function getPingMs(): number
	local ok, v = pcall(function()
		return (Player :: any):GetNetworkPing()
	end)
	if ok and type(v) == "number" and v == v then
		if v > 2 then
			return v
		end
		return v * 1000
	end
	return 0
end

local function getPingRatioBonus(): number
	if not autoParryEnabled then
		return 0
	end
	return math.clamp(getPingMs() / 820 * 0.02, 0, 0.055)
end

-- When you are in a crowd and the ball is absurdly fast, replication lags distance vs speed slightly.
-- Pull threat a hair “closer” so ratio timing still fires before it is too late.
local function hyperfastProximityLead(relSpeed: number, nearby: number): number
	if nearby <= 0 or relSpeed < 195 then
		return 0
	end
	return math.min(3.8, (relSpeed - 195) * 0.0095 + nearby * 0.42)
end

--------------------------------------------------------------------- primary ball
local function getPrimaryBallModel(): Instance?
	local folder = workspace:FindFirstChild("Balls")
	if not folder then
		return nil
	end
	for _, child in ipairs(folder:GetChildren()) do
		if child:GetAttribute(CONFIG.RealBallAttribute) == true then
			return child
		end
	end
	return nil
end

local function getPrimaryBallBasePart(): BasePart?
	local inst = getPrimaryBallModel()
	if not inst then
		return nil
	end
	if inst:IsA("BasePart") then
		return inst
	end
	if inst:IsA("Model") and inst.PrimaryPart then
		return inst.PrimaryPart
	end
	return inst:FindFirstChildWhichIsA("BasePart", true)
end

local function bindPrimaryBallTargetListener()
	if targetAttrConn then
		targetAttrConn:Disconnect()
		targetAttrConn = nil
	end
	local ball = getPrimaryBallModel()
	if ball then
		targetAttrConn = ball:GetAttributeChangedSignal("target"):Connect(function()
			parryLatchConsumed = false
		end)
	end
end

local function IsTarget(): boolean
	local char = Player.Character
	if not char then
		return false
	end
	return char:FindFirstChild(CONFIG.TargetHighlightName) ~= nil
end

local function getAttributeFromBallOrModel(ball: BasePart, attr: string): any
	local v = ball:GetAttribute(attr)
	if v ~= nil then
		return v
	end
	local model = ball:FindFirstAncestorWhichIsA("Model")
			if model then
		return model:GetAttribute(attr)
	end
	return nil
end

local function targetNameMatchesPlayer(t: any): boolean
	if t == nil then
		return false
	end
	local s = tostring(t)
	if s == "" then
		return false
	end
	return s == Player.Name or s == Player.DisplayName
end

local function isIncomingRelaxedStandoff(ball: BasePart, hrp: BasePart, relVel: Vector3): boolean
	local toPlayer = hrp.Position - ball.Position
	local dist = toPlayer.Magnitude
	if dist < 1.5 or dist > maxThreatDistance then
		return false
	end
	local dirToPlayer = toPlayer / dist
	local vmag = relVel.Magnitude
	if vmag < 1e-2 then
		return false
	end
	local vdir = relVel / vmag
	if vdir:Dot(dirToPlayer) < 0.65 then
		return false
	end
	return relVel:Dot(dirToPlayer) >= 8
end

local function IsBallLockedToPlayer(ball: BasePart, hrp: BasePart?, relVel: Vector3?): boolean
	local uidAttr = CONFIG.TargetUserIdAttribute
	if type(uidAttr) == "string" and uidAttr ~= "" then
		local uid = getAttributeFromBallOrModel(ball, uidAttr)
		if uid == nil or uid ~= Player.UserId then
			return false
		end
	end
	local nameAttr: string? = nil
	if targetNameMode == "target" then
		nameAttr = "target"
	elseif targetNameMode == "config" then
		local c = CONFIG.TargetNameAttribute
		if type(c) == "string" and c ~= "" then
			nameAttr = c
		end
	end
	if type(nameAttr) == "string" and nameAttr ~= "" then
		local t = getAttributeFromBallOrModel(ball, nameAttr)
		if targetNameMatchesPlayer(t) then
			return true
		end
		if standoffLooseNoTarget and hrp and relVel then
			if t == nil or tostring(t) == "" then
				return isIncomingRelaxedStandoff(ball, hrp, relVel)
			end
		end
		return false
	end
	return true
end

local function IsUnderAnyBallRoot(inst: Instance): boolean
	for _, root in ipairs(ballRoots) do
		if typeof(root) == "Instance" and root.Parent ~= nil and inst:IsDescendantOf(root) then
			return true
		end
	end
	return false
end

local function HasRealBallMarker(part: BasePart): boolean
	if not requireRealBallMarker then
		return true
	end
	local inst: Instance? = part
	while inst do
		if inst:GetAttribute(CONFIG.RealBallAttribute) == true then
			return true
		end
		inst = inst.Parent
	end
	return false
end

local function LockOnSatisfied(): boolean
	if not requireHighlightForAutoParry then
		return true
	end
	return IsTarget()
end

local function VerifyBall(Ball: Instance): boolean
	if typeof(Ball) ~= "Instance" or not Ball:IsA("BasePart") then
		return false
	end
	if not IsUnderAnyBallRoot(Ball) then
		return false
	end
	return HasRealBallMarker(Ball)
end

local function getBallVelocity(ball: BasePart, now: number): Vector3
	local av = ball.AssemblyLinearVelocity
	local sample = ballSample[ball]
	if sample then
		local dt = now - sample.lastTick
		local rawDelta = ball.Position - sample.lastPos
		local stepMag = rawDelta.Magnitude
		if stepMag >= CONFIG.TeleportStepStuds and dt > 1e-4 and dt < CONFIG.TeleportSampleMaxAgeSec then
			local teleVel = rawDelta / dt
			if av.Magnitude > 1e-3 then
				return av:Lerp(teleVel, 0.82)
			end
			return teleVel
		end
	end
	if av.Magnitude >= CONFIG.PreferAssemblyVelocityAbove then
		return av
	end
	if not sample then
		return av.Magnitude > 1e-3 and av or Vector3.zero
	end
	local dt = now - sample.lastTick
	local minDt = av.Magnitude > 210 and (1 / 520) or (1 / 240)
	if dt < minDt then
		return av.Magnitude > 1e-3 and av or Vector3.zero
	end
	local delta = (ball.Position - sample.lastPos) / dt
	if delta.Magnitude > 1e-3 then
		if av.Magnitude > 1e-3 then
			local blend = av.Magnitude > 200 and 0.72 or 0.55
			return av:Lerp(delta, blend)
		end
		return delta
	end
	return av
end

local function findZoomiesAttachment(ball: BasePart): Attachment?
	local name = CONFIG.ZoomiesAttachmentName
	if type(name) ~= "string" or name == "" then
		return nil
	end
	local z = ball:FindFirstChild(name)
	if z and z:IsA("Attachment") then
		return z
	end
	if ball.Parent then
		z = ball.Parent:FindFirstChild(name)
		if z and z:IsA("Attachment") then
			return z
		end
	end
	return nil
end

local function getThreatSpeedScalar(ball: BasePart, relVel: Vector3): number
	local att = findZoomiesAttachment(ball)
	if att then
		local m = att.VectorVelocity.Magnitude
		if m >= 1e-2 then
			return m
		end
	end
	return math.max(relVel.Magnitude, ball.AssemblyLinearVelocity.Magnitude * 0.35)
end

-- Assembly-heavy blend: helps when position deltas lag behind replication.
local function getMinkBallAIRelVelocity(ball: BasePart, hrp: BasePart, now: number): Vector3
	local sample = ballSample[ball]
	if sample then
		local dt = math.max(1e-4, now - sample.lastTick)
		local rawDelta = ball.Position - sample.lastPos
		if rawDelta.Magnitude >= CONFIG.TeleportStepStuds and dt < CONFIG.TeleportSampleMaxAgeSec then
			return rawDelta / dt - hrp.AssemblyLinearVelocity
		end
	end
	local av = ball.AssemblyLinearVelocity
	if av.Magnitude >= 14 then
		return av - hrp.AssemblyLinearVelocity
	end
	return getBallVelocity(ball, now) - hrp.AssemblyLinearVelocity
end

local function effectiveMaxThreatDistance(hrp: BasePart, ball: BasePart, relSpeed: number, nearbyCount: number?): number
	local nearby = nearbyCount or 0
	local d = (hrp.Position - ball.Position).Magnitude
	local ext = 0
	if d < 28 then
		ext += 18
	end
	if relSpeed > 180 then
		ext += 14 + math.min(24, (relSpeed - 180) * 0.08)
	end
	if nearby > 0 and relSpeed > 245 then
		ext += math.min(18, 6 + (relSpeed - 245) * 0.055 + nearby * 2.2)
	end
	return maxThreatDistance + ext
end

local function effectiveRatioCap(relSpeed: number, nearbyCombat: number): number
	local cap = maxDistanceOverSpeed + fallbackRatioBonus * (useTimingFallback and 1 or 0)
	if relSpeed > 140 then
		cap += 0.04 + math.min(0.14, (relSpeed - 140) * 0.0008)
	end
	if nearbyCombat > 0 then
		cap += 0.03 + 0.02 * nearbyCombat
	end
	if nearbyCombat > 0 and relSpeed > 210 then
		cap += math.min(0.12, (relSpeed - 210) * 0.00042 + nearbyCombat * 0.02)
	end
	if nearbyCombat > 0 and relSpeed > 290 then
		cap += math.min(0.06, (relSpeed - 290) * 0.0003)
	end
	return cap
end

local function countNearbyFighters(hrp: BasePart): number
	local n = 0
	local p = hrp.Position
	for _, plr in ipairs(Players:GetPlayers()) do
		if plr ~= Player then
			local ch = plr.Character
			local o = ch and ch:FindFirstChild("HumanoidRootPart")
			local hum = ch and ch:FindFirstChildOfClass("Humanoid")
			if o and o:IsA("BasePart") and hum then
				if (o.Position - p).Magnitude <= CONFIG.CombatNearbyStuds then
					if hum.MoveDirection.Magnitude > 0.2 or hum:GetState() == Enum.HumanoidStateType.Running then
						n += 1
					elseif o.AssemblyLinearVelocity.Magnitude >= CONFIG.CombatNearbyMinHumanoidSpeed then
						n += 1
					end
				end
			end
		end
	end
	return n
end

local function threatByDistanceOverSpeedMaxRatio(
	ball: BasePart,
	hrp: BasePart,
	relVel: Vector3,
	ratioMax: number,
	virtualCloserStuds: number?,
	nearbyForThreatRange: number?
): (boolean, number)
	local closer = virtualCloserStuds or 0
	local nearbyR = nearbyForThreatRange or 0
	local dist = math.max(0.2, (hrp.Position - ball.Position).Magnitude - closer)
	local relSpeed = relVel.Magnitude
	if dist < 1e-3 or dist > effectiveMaxThreatDistance(hrp, ball, relSpeed, nearbyR) then
		return false, math.huge
	end
	local speed = getThreatSpeedScalar(ball, relVel)
	if speed < 1e-2 then
		if standoffLooseNoTarget then
			local t = getAttributeFromBallOrModel(ball, "target")
			if t == nil or tostring(t) == "" then
				speed = math.max(speed, CONFIG.StandoffSpeedFloorStudsPerSec)
			end
		end
	end
	if speed < 1e-2 then
		return false, math.huge
	end
	-- Curve / arc: closing speed toward you can exceed "speed scalar" when velocity is oblique.
	local toPlayer = hrp.Position - ball.Position
	local dmag = toPlayer.Magnitude
	if dmag > 1e-2 then
		local closing = relVel:Dot(toPlayer / dmag)
		if closing > 8 then
			speed = math.max(speed, closing * 0.94)
		end
	end
	local ratio = dist / speed
	if ratio <= ratioMax then
		return true, ratio
	end
	-- Pure closing-time window (helps curved paths where dist/|v| is pessimistic).
	if dmag > 1e-2 then
		local closing2 = relVel:Dot(toPlayer / dmag)
		if closing2 > 12 and dist / closing2 <= ratioMax * 1.12 then
			return true, dist / closing2
		end
	end
	return false, ratio
end

local function updateBallSample(ball: BasePart, now: number)
	local s = ballSample[ball]
	if not s then
		ballSample[ball] = { lastPos = ball.Position, lastTick = now }
		return
	end
	s.lastPos = ball.Position
	s.lastTick = now
end

local function destroyWorldViz()
	if vizWorldFolder and vizWorldFolder.Parent then
		vizWorldFolder:Destroy()
	end
	vizWorldFolder = nil
	vizRingPart = nil
	vizRingAccent = nil
end

local function destroyHudGui()
	if vizHudGui and vizHudGui.Parent then
		vizHudGui:Destroy()
	end
	vizHudGui = nil
	vizHudDonutStroke = nil
	vizLabelRatio = nil
	vizLabelDist = nil
	vizLabelCombat = nil
end

local function destroyCombatReadoutHud()
	if telemetryGui and telemetryGui.Parent then
		telemetryGui:Destroy()
	end
	telemetryGui = nil
	uiThreatLabel = nil
	uiBallSpeedFill = nil
	uiParryRadiusRing = nil
	uiParryRadiusStroke = nil
	uiPredLabel = nil
end

local function ensureCombatReadoutHud()
	if telemetryGui and telemetryGui.Parent then
		return
	end
	local playerGui = Player:WaitForChild("PlayerGui") :: PlayerGui
	local sg = Instance.new("ScreenGui")
	sg.Name = "MinkBallTelemetry"
	sg.ResetOnSpawn = false
	sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	sg.IgnoreGuiInset = true
	sg.DisplayOrder = math.max(0, CONFIG.MenuDisplayOrder - 25)
	pcall(function()
		(sg :: any).ClipToDeviceSafeArea = false
	end)
	sg.Parent = playerGui
	telemetryGui = sg

	local deck = Instance.new("Frame")
	deck.Name = "CombatReadoutDeck"
	deck.AnchorPoint = Vector2.new(1, 0.5)
	deck.Position = UDim2.new(1, -18, 0.5, 0)
	deck.Size = UDim2.fromOffset(220, 276)
	deck.BackgroundColor3 = Color3.fromRGB(6, 8, 16)
	deck.BackgroundTransparency = 0.1
	deck.BorderSizePixel = 0
	deck.Parent = sg
	Instance.new("UICorner", deck).CornerRadius = UDim.new(0, 18)
	local dGrad = Instance.new("UIGradient", deck)
	dGrad.Rotation = 120
	dGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(20, 28, 48)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(8, 10, 20)),
	})
	local dStroke = Instance.new("UIStroke", deck)
	dStroke.Color = Color3.fromRGB(100, 230, 255)
	dStroke.Thickness = 1.6
	dStroke.Transparency = 0.28

	local pad = Instance.new("UIPadding", deck)
	pad.PaddingTop = UDim.new(0, 12)
	pad.PaddingBottom = UDim.new(0, 12)
	pad.PaddingLeft = UDim.new(0, 12)
	pad.PaddingRight = UDim.new(0, 12)

	local threatLbl = Instance.new("TextLabel")
	threatLbl.Name = "ThreatReadout"
	threatLbl.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
	threatLbl.BackgroundTransparency = 0.25
	threatLbl.Size = UDim2.new(1, 0, 0, 32)
	threatLbl.Position = UDim2.new(0, 0, 0, 0)
	threatLbl.Font = Enum.Font.GothamMedium
	threatLbl.TextSize = 12
	threatLbl.TextColor3 = Color3.fromRGB(210, 230, 255)
	threatLbl.TextXAlignment = Enum.TextXAlignment.Left
	threatLbl.Text = "Threat  →  —"
	threatLbl.Parent = deck
	Instance.new("UICorner", threatLbl).CornerRadius = UDim.new(0, 10)
	Instance.new("UIPadding", threatLbl).PaddingLeft = UDim.new(0, 10)
	uiThreatLabel = threatLbl

	local spdHdr = Instance.new("TextLabel")
	spdHdr.BackgroundTransparency = 1
	spdHdr.Position = UDim2.new(0, 0, 0, 40)
	spdHdr.Size = UDim2.new(1, 0, 0, 14)
	spdHdr.Font = Enum.Font.Gotham
	spdHdr.TextSize = 10
	spdHdr.TextTransparency = 0.35
	spdHdr.TextXAlignment = Enum.TextXAlignment.Left
	spdHdr.TextColor3 = Color3.fromRGB(150, 175, 210)
	spdHdr.Text = "Ball speed"
	spdHdr.Parent = deck

	local spdBg = Instance.new("Frame")
	spdBg.Name = "BallSpeedMeter"
	spdBg.Size = UDim2.new(1, 0, 0, 9)
	spdBg.Position = UDim2.new(0, 0, 0, 56)
	spdBg.BackgroundColor3 = Color3.fromRGB(18, 22, 36)
	spdBg.BorderSizePixel = 0
	spdBg.Parent = deck
	Instance.new("UICorner", spdBg).CornerRadius = UDim.new(1, 0)
	local spdFill = Instance.new("Frame")
	spdFill.Name = "Fill"
	spdFill.Size = UDim2.new(0.06, 0, 1, 0)
	spdFill.BackgroundColor3 = Color3.fromRGB(100, 255, 200)
	spdFill.BorderSizePixel = 0
	spdFill.Parent = spdBg
	Instance.new("UICorner", spdFill).CornerRadius = UDim.new(1, 0)
	local spdGlow = Instance.new("UIGradient", spdFill)
	spdGlow.Color = ColorSequence.new(Color3.fromRGB(130, 255, 230), Color3.fromRGB(70, 180, 255))
	uiBallSpeedFill = spdFill

	local row = Instance.new("Frame")
	row.Name = "RingEtaRow"
	row.BackgroundTransparency = 1
	row.Position = UDim2.new(0, 0, 0, 78)
	row.Size = UDim2.new(1, 0, 0, 108)
	row.Parent = deck

	local ringHolder = Instance.new("Frame")
	ringHolder.Name = "ParryRadiusHud"
	ringHolder.Size = UDim2.fromOffset(86, 86)
	ringHolder.Position = UDim2.new(0, 0, 0, 6)
	ringHolder.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
	ringHolder.BackgroundTransparency = 0.12
	ringHolder.BorderSizePixel = 0
	ringHolder.Parent = row
	Instance.new("UICorner", ringHolder).CornerRadius = UDim.new(1, 0)
	local ringInner = Instance.new("Frame")
	ringInner.Name = "Ring"
	ringInner.AnchorPoint = Vector2.new(0.5, 0.5)
	ringInner.Position = UDim2.new(0.5, 0, 0.5, 0)
	ringInner.Size = UDim2.fromScale(0.56, 0.56)
	ringInner.BackgroundTransparency = 1
	ringInner.Parent = ringHolder
	Instance.new("UICorner", ringInner).CornerRadius = UDim.new(1, 0)
	local ringS = Instance.new("UIStroke", ringInner)
	ringS.Thickness = 3
	ringS.Color = Color3.fromRGB(100, 220, 255)
	uiParryRadiusRing = ringInner
	uiParryRadiusStroke = ringS

	local pred = Instance.new("TextLabel")
	pred.Name = "EtaReadout"
	pred.BackgroundTransparency = 1
	pred.Position = UDim2.new(0, 96, 0, 0)
	pred.Size = UDim2.new(1, -100, 1, 0)
	pred.Font = Enum.Font.GothamMedium
	pred.TextSize = 11
	pred.TextColor3 = Color3.fromRGB(175, 195, 225)
	pred.TextXAlignment = Enum.TextXAlignment.Left
	pred.TextYAlignment = Enum.TextYAlignment.Top
	pred.TextWrapped = true
	pred.Text = "ETA / closing"
	pred.Parent = row
	uiPredLabel = pred
end

local function destroyVisualizer()
	destroyWorldViz()
	destroyHudGui()
end

local function ensurePersistentHud()
	if vizHudGui and vizHudGui.Parent then
		return
	end
	local playerGui = Player:WaitForChild("PlayerGui") :: PlayerGui
	local sg = Instance.new("ScreenGui")
	sg.Name = "MinkBallHud"
	sg.ResetOnSpawn = false
	sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	sg.IgnoreGuiInset = true
	sg.DisplayOrder = math.max(0, CONFIG.MenuDisplayOrder - 10)
	sg.Parent = playerGui
	vizHudGui = sg

	local root = Instance.new("Frame")
	root.Name = "Root"
	root.AnchorPoint = Vector2.new(0, 1)
	root.Position = UDim2.new(0, 12, 1, -112)
	root.Size = UDim2.fromOffset(276, 92)
	root.BackgroundColor3 = Color3.fromRGB(8, 10, 18)
	root.BackgroundTransparency = 0.05
	root.BorderSizePixel = 0
	root.Parent = sg
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(22, 28, 48)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(12, 14, 24)),
	})
	g.Rotation = 110
	g.Parent = root
	local rootCorner = Instance.new("UICorner")
	rootCorner.CornerRadius = UDim.new(0, 14)
	rootCorner.Parent = root
	local rootStroke = Instance.new("UIStroke")
	rootStroke.Color = Color3.fromRGB(120, 220, 255)
	rootStroke.Thickness = 1.2
	rootStroke.Transparency = 0.45
	rootStroke.Parent = root

	local donut = Instance.new("Frame")
	donut.Name = "Donut"
	donut.AnchorPoint = Vector2.new(0.5, 0.5)
	donut.Position = UDim2.new(0.16, 0, 0.5, 0)
	donut.Size = UDim2.fromOffset(68, 68)
	donut.BackgroundColor3 = Color3.fromRGB(16, 20, 34)
	donut.BackgroundTransparency = 0.5
	donut.BorderSizePixel = 0
	donut.Parent = root
	Instance.new("UICorner", donut).CornerRadius = UDim.new(1, 0)
	local donutStroke = Instance.new("UIStroke")
	donutStroke.Thickness = 5
	donutStroke.Color = Color3.fromRGB(100, 210, 255)
	donutStroke.Transparency = 0.25
	donutStroke.Parent = donut
	vizHudDonutStroke = donutStroke

	local textWrap = Instance.new("Frame")
	textWrap.BackgroundTransparency = 1
	textWrap.Position = UDim2.new(0.29, 0, 0, 0)
	textWrap.Size = UDim2.new(0.71, -6, 1, 0)
	textWrap.Parent = root

	local ratioLbl = Instance.new("TextLabel")
	ratioLbl.BackgroundTransparency = 1
	ratioLbl.Size = UDim2.new(1, 0, 0.32, 0)
	ratioLbl.Font = Enum.Font.GothamMedium
	ratioLbl.TextSize = 13
	ratioLbl.TextColor3 = Color3.fromRGB(180, 200, 230)
	ratioLbl.Text = "—"
	ratioLbl.TextXAlignment = Enum.TextXAlignment.Left
	ratioLbl.Parent = textWrap
	vizLabelRatio = ratioLbl

	local distLbl = Instance.new("TextLabel")
	distLbl.BackgroundTransparency = 1
	distLbl.Position = UDim2.new(0, 0, 0.3, 0)
	distLbl.Size = UDim2.new(1, 0, 0.38, 0)
	distLbl.Font = Enum.Font.GothamBold
	distLbl.TextSize = 28
	distLbl.TextColor3 = Color3.fromRGB(245, 250, 255)
	distLbl.Text = "—"
	distLbl.TextXAlignment = Enum.TextXAlignment.Left
	distLbl.Parent = textWrap
	vizLabelDist = distLbl

	local cmb = Instance.new("TextLabel")
	cmb.BackgroundTransparency = 1
	cmb.Position = UDim2.new(0, 0, 0.72, 0)
	cmb.Size = UDim2.new(1, 0, 0.22, 0)
	cmb.Font = Enum.Font.Gotham
	cmb.TextSize = 11
	cmb.TextTransparency = 0.35
	cmb.TextColor3 = Color3.fromRGB(150, 170, 200)
	cmb.Text = "—"
	cmb.TextXAlignment = Enum.TextXAlignment.Left
	cmb.Parent = textWrap
	vizLabelCombat = cmb
end

local function attachAnimatedRing(char: Model)
	destroyWorldViz()
	if not showVisualizer or not char then
		return
	end
	local hrp = char:WaitForChild("HumanoidRootPart", 15)
	if not hrp or not hrp:IsA("BasePart") or not char.Parent then
		return
	end
	local folder = Instance.new("Folder")
	folder.Name = "MinkBallRing"
	folder.Parent = char
	vizWorldFolder = folder

	local r = CONFIG.VisualizerRingRadiusStuds
	local ring = Instance.new("Part")
	ring.Name = "GlassRing"
	ring.Shape = Enum.PartType.Cylinder
	ring.Material = Enum.Material.Glass
	ring.Color = Color3.fromRGB(190, 220, 255)
	ring.Reflectance = 0.45
	ring.Transparency = 0.52
	ring.CanCollide = false
	ring.CanQuery = false
	ring.CastShadow = false
	ring.Massless = true
	ring.Anchored = true
	ring.Size = Vector3.new(r * 2, 0.1, r * 2)
	ring.Parent = folder
	vizRingPart = ring

	local inner = Instance.new("Part")
	inner.Name = "NeonAccent"
	inner.Shape = Enum.PartType.Cylinder
	inner.Material = Enum.Material.Neon
	inner.Color = Color3.fromRGB(90, 255, 220)
	inner.Transparency = 0.38
	inner.Reflectance = 0.08
	inner.CanCollide = false
	inner.CanQuery = false
	inner.CastShadow = false
	inner.Massless = true
	inner.Anchored = true
	inner.Size = Vector3.new(r * 1.72, 0.055, r * 1.72)
	inner.Parent = folder
	vizRingAccent = inner
end

local function attachVisualizer(char: Model)
	if not showVisualizer then
		destroyWorldViz()
		return
	end
	ensurePersistentHud()
	task.defer(function()
		if not char.Parent or not showVisualizer then
			return
		end
		attachAnimatedRing(char)
	end)
end

local function RequestParryFromGame(silent: boolean?): boolean
	local folder = ReplicatedStorage:FindFirstChild(CONFIG.RemotesFolderName)
	local remote = folder and folder:FindFirstChild(CONFIG.ParryRemoteName)
	if remote and (remote:IsA("RemoteEvent") or remote:IsA("UnreliableRemoteEvent")) then
		local ok, err = pcall(function()
			remote:FireServer()
		end)
		if ok then
			return true
		end
		if not silent then
			warn(("[MinkBall] Parry remote failed: %s"):format(tostring(err)))
		end
		return false
	end
	if not silent then
		warn(
			("[MinkBall] Missing RemoteEvent at ReplicatedStorage.%s.%s")
				:format(CONFIG.RemotesFolderName, CONFIG.ParryRemoteName)
		)
	end
	return false
end

local function SendVirtualParryClick()
	if virtualClickPressOnly then
		pcall(function()
			VirtualInputManager:SendMouseButtonEvent(0, 0, 0, true, game, 0)
		end)
		return
	end
	pcall(function()
		VirtualInputManager:SendMouseButtonEvent(0, 0, 0, true, game, 0)
		VirtualInputManager:SendMouseButtonEvent(0, 0, 0, false, game, 0)
	end)
end

local function SendVirtualParryKey()
	local kc = CONFIG.ParryVirtualKeyCode
	if typeof(kc) ~= "EnumItem" or kc.EnumType ~= Enum.KeyCode then
		return
	end
	pcall(function()
		VirtualInputManager:SendKeyEvent(true, kc :: Enum.KeyCode, false, game)
		VirtualInputManager:SendKeyEvent(false, kc :: Enum.KeyCode, false, game)
	end)
end

local function primaryBallTargetIsNonEmpty(): boolean
	local m = getPrimaryBallModel()
	if not m then
		return false
	end
	local t = m:GetAttribute("target")
	return t ~= nil and tostring(t) ~= ""
end

local function TryAutoParry(relSpeedForCooldown: number)
	if not autoParryEnabled then
		return
	end
	local now = tick()
	local cd = CONFIG.AutoParryCooldown
	if relSpeedForCooldown >= CONFIG.BallSpeedForFastCooldown then
		cd = math.min(cd, CONFIG.AutoParryCooldownFast)
	end
	cd *= math.clamp(58 / math.max(smoothFps, 28), 0.88, 1.14)
	cd *= math.clamp(1 + getPingMs() / 2200 * 0.07, 1, 1.09)
	if now - lastAutoParryTick < cd then
		return
	end
	if useHubStyleLatch and parryLatchConsumed and primaryBallTargetIsNonEmpty() then
		return
	end
	if not LockOnSatisfied() then
		return
	end
	lastAutoParryTick = now

	local anySuccess = false
	local ok, res = pcall(function()
		return RequestParryFromGame(true)
	end)
	if ok and res then
		anySuccess = true
	end
	if pcall(SendVirtualParryClick) then
		anySuccess = true
	end
	if pcall(SendVirtualParryKey) then
		anySuccess = true
	end
	if useHubStyleLatch and anySuccess then
		parryLatchConsumed = true
	end
	if hitFlashEnabled and anySuccess and uiHitFlash and uiHitFlash.Parent then
		uiHitFlash.BackgroundTransparency = 0.78
		task.defer(function()
			if uiHitFlash and uiHitFlash.Parent then
				TweenService:Create(uiHitFlash, TweenInfo.new(0.14, Enum.EasingStyle.Quad), {
					BackgroundTransparency = 1,
				}):Play()
			end
		end)
	end
end

--------------------------------------------------------------------- emergency parry (fast / point-blank)
local function shouldEmergencyParry(ball: BasePart, hrp: BasePart, relVel: Vector3, now: number): boolean
	local offset = hrp.Position - ball.Position
	local dist = offset.Magnitude
	if dist < 1e-3 then
		return true
	end
	local dir = offset / dist
	local closing = relVel:Dot(dir)
	local sample = ballSample[ball]
	if sample then
		local dt = math.max(1e-4, now - sample.lastTick)
		local step = (ball.Position - sample.lastPos).Magnitude
		if step >= CONFIG.TeleportStepStuds and dt < CONFIG.TeleportSampleMaxAgeSec then
			local stepDir = (ball.Position - sample.lastPos) / step
			local implied = (step / dt) * stepDir:Dot(dir)
			if implied >= 55 and dist <= CONFIG.EmergencyParryDistStuds * 1.45 then
				return true
			end
			if implied >= 35 and dist <= CONFIG.EmergencyParryDistCloseStuds * 1.6 then
				return true
			end
		end
	end
	-- Fast shave: huge speed, you are close, still somewhat inbound.
	if dist <= 16 and relVel.Magnitude >= 150 and closing >= 22 then
		return true
	end
	if dist <= CONFIG.EmergencyParryDistCloseStuds and closing >= CONFIG.EmergencyParryClosingCloseStuds then
		return true
	end
	if dist <= CONFIG.EmergencyParryDistStuds and closing >= CONFIG.EmergencyParryClosingStuds then
		return true
	end
	return false
end

--------------------------------------------------------------------- WASD triangle patrol
local autoMovementEnabled = false
local spawnAnchorForMovement: Vector3? = nil
local triVerts: { Vector3 } = {}
local triIndex = 1
local wasdHeld = { W = false, A = false, S = false, D = false }

local function scheduleCaptureRespawnAnchorForMovement()
	task.defer(function()
		task.wait(0.28)
		local char = Player.Character
		local hrp = char and char:FindFirstChild("HumanoidRootPart")
		if hrp and hrp:IsA("BasePart") then
			spawnAnchorForMovement = hrp.Position
		end
	end)
end

local function releaseAllMoveKeys()
	local keyMap: { [string]: Enum.KeyCode } = {
		W = Enum.KeyCode.W,
		A = Enum.KeyCode.A,
		S = Enum.KeyCode.S,
		D = Enum.KeyCode.D,
	}
	for keyName, held in pairs(wasdHeld) do
		if held then
			local code = keyMap[keyName]
			if code then
				pcall(function()
					VirtualInputManager:SendKeyEvent(false, code, false, game)
				end)
			end
			wasdHeld[keyName] = false
		end
	end
end

local function setKeyDown(code: Enum.KeyCode, keyName: string, want: boolean)
	local held = wasdHeld[keyName]
	if want and not held then
		pcall(function()
			VirtualInputManager:SendKeyEvent(true, code, false, game)
		end)
		wasdHeld[keyName] = true
	elseif not want and held then
		pcall(function()
			VirtualInputManager:SendKeyEvent(false, code, false, game)
		end)
		wasdHeld[keyName] = false
	end
end

local function buildTriangleAround(origin: Vector3)
	local scale = CONFIG.TriangleScaleStuds
	local a0 = math.random() * math.pi * 2
	local function pt(ang: number, r: number): Vector3
		return origin + Vector3.new(math.cos(ang) * r, 0, math.sin(ang) * r)
	end
	triVerts = {
		pt(a0, scale * (0.42 + math.random() * 0.25)),
		pt(a0 + 2.094, scale * (0.42 + math.random() * 0.25)),
		pt(a0 + 4.189, scale * (0.42 + math.random() * 0.25)),
	}
	triIndex = 1
end

local function tickWasdTriangle()
	if not autoMovementEnabled then
		releaseAllMoveKeys()
		return
	end
	if CONFIG.AutoMoveRequireBallInWorkspace and getPrimaryBallModel() == nil then
		releaseAllMoveKeys()
		return
	end
	local char = Player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local hrp = char and char:FindFirstChild("HumanoidRootPart")
	if not hum or not hrp or not hrp:IsA("BasePart") or hum.Health <= 0 then
		releaseAllMoveKeys()
		return
	end
	if not spawnAnchorForMovement then
		releaseAllMoveKeys()
		return
	end
	if (hrp.Position - spawnAnchorForMovement).Magnitude < CONFIG.AutoMoveDisableWithinStudsOfRespawn then
		releaseAllMoveKeys()
		triVerts = {}
		return
	end
	if #triVerts < 3 then
		buildTriangleAround(hrp.Position)
	end
	local goal = triVerts[triIndex]
	local flat = (goal - hrp.Position) * Vector3.new(1, 0, 1)
	if flat.Magnitude < CONFIG.TriangleReachStuds then
		triIndex += 1
		if triIndex > 3 then
			buildTriangleAround(hrp.Position)
		end
		goal = triVerts[triIndex]
		flat = (goal - hrp.Position) * Vector3.new(1, 0, 1)
	end
	if flat.Magnitude < 0.5 then
		releaseAllMoveKeys()
		return
	end
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local look = Vector3.new(cam.CFrame.LookVector.X, 0, cam.CFrame.LookVector.Z)
	local right = Vector3.new(cam.CFrame.RightVector.X, 0, cam.CFrame.RightVector.Z)
	if look.Magnitude < 1e-3 or right.Magnitude < 1e-3 then
		return
	end
	look = look.Unit
	right = right.Unit
	local dir = flat.Unit
	local f = dir:Dot(look)
	local r = dir:Dot(right)
	local dead = 0.18
	setKeyDown(Enum.KeyCode.W, "W", f > dead)
	setKeyDown(Enum.KeyCode.S, "S", f < -dead)
	setKeyDown(Enum.KeyCode.D, "D", r > dead)
	setKeyDown(Enum.KeyCode.A, "A", r < -dead)
end

--------------------------------------------------------------------- time-to-impact (geometric fallback)
local function threatTimeToImpactFixed(ball: BasePart, hrp: BasePart, velocity: Vector3): (boolean, number)
	local toPlayer = hrp.Position - ball.Position
	local dist = toPlayer.Magnitude
	if dist < 1e-3 or dist > effectiveMaxThreatDistance(hrp, ball, velocity.Magnitude) then
		return false, math.huge
	end
	local dirToPlayer = toPlayer / dist
	local vmag = velocity.Magnitude
	if vmag < 1e-3 then
		return false, math.huge
	end
	local vdir = velocity / vmag
	local approachCos = minApproachCos
	if dist < 40 then
		approachCos = math.max(0.42, approachCos - (40 - dist) * 0.009)
	end
	if vmag > 160 then
		approachCos = math.max(0.4, approachCos - math.min(0.28, (vmag - 160) * 0.0011))
	end
	if vdir:Dot(dirToPlayer) < approachCos then
		return false, math.huge
	end
	local closing = velocity:Dot(dirToPlayer)
	local minClose = minClosingStudsPerSec
	if dist < 24 then
		minClose *= 0.52
	end
	if vmag > 185 then
		minClose *= math.clamp(1 - (vmag - 185) * 0.001, 0.62, 1)
	end
	if closing < minClose then
		return false, math.huge
	end
	local tti = dist / closing
	local lo = minTimeToImpact
	local hi = maxTimeToImpact
	if lo >= hi then
		lo, hi = hi - 0.02, hi
	end
	if tti <= lo or tti > hi then
		return false, tti
	end
	return true, tti
end

--------------------------------------------------------------------- visualizer tick (HUD + ring motion)
local function tickVisualizerForCharacter()
	local char = Player.Character
	local hrpInst = char and char:FindFirstChild("HumanoidRootPart")
	local hrp = (hrpInst and hrpInst:IsA("BasePart")) and hrpInst or nil

	if not showVisualizer then
		if vizHudGui then
			vizHudGui.Enabled = false
		end
		return
	end
	ensurePersistentHud()
	if vizHudGui then
		vizHudGui.Enabled = true
	end

	local ballPart = getPrimaryBallBasePart()
	local nearby = hrp and countNearbyFighters(hrp) or 0
	if vizLabelCombat then
		vizLabelCombat.Text = nearby > 0 and ("Nearby activity · " .. tostring(nearby)) or "Sector clear"
	end

	if vizLabelRatio and vizLabelDist then
		if not ballPart or not hrp then
			vizLabelRatio.Text = "—"
			vizLabelDist.Text = hrp and "—" or "No link"
			if vizHudDonutStroke then
				vizHudDonutStroke.Color = Color3.fromRGB(80, 90, 120)
				vizHudDonutStroke.Transparency = 0.5
			end
		else
		local dist = (hrp.Position - ballPart.Position).Magnitude
		local now = tick()
		local relVel = getBallVelocity(ballPart, now) - hrp.AssemblyLinearVelocity
		local speed = getThreatSpeedScalar(ballPart, relVel)
		if speed < 1e-2 and standoffLooseNoTarget then
			local t = getAttributeFromBallOrModel(ballPart, "target")
			if t == nil or tostring(t) == "" then
				speed = math.max(speed, CONFIG.StandoffSpeedFloorStudsPerSec)
			end
		end
		local cap = effectiveRatioCap(relVel.Magnitude, nearby)
		if speed < 1e-2 then
			vizLabelRatio.Text = "—"
			vizLabelDist.Text = string.format("%.1f m", dist)
		else
			local toward = cap > 1e-4 and (dist / speed) / cap or 0
			vizLabelRatio.Text = string.format("%.2f σ", toward)
			vizLabelDist.Text = string.format("%.1f", dist)
			if toward >= 1 then
				vizLabelRatio.TextColor3 = Color3.fromRGB(160, 240, 255)
				if vizHudDonutStroke then
					vizHudDonutStroke.Color = Color3.fromRGB(80, 255, 220)
					vizHudDonutStroke.Transparency = 0.05
				end
			elseif toward >= 0.82 then
				vizLabelRatio.TextColor3 = Color3.fromRGB(255, 220, 140)
				if vizHudDonutStroke then
					vizHudDonutStroke.Color = Color3.fromRGB(255, 190, 90)
					vizHudDonutStroke.Transparency = 0.12
				end
			else
				vizLabelRatio.TextColor3 = Color3.fromRGB(185, 200, 230)
				if vizHudDonutStroke then
					vizHudDonutStroke.Color = Color3.fromRGB(100, 200, 255)
					vizHudDonutStroke.Transparency = 0.22
				end
			end
		end
	end
	end

	if showVisualizer and char and hrp then
		local needRing = not vizRingPart or not vizRingPart.Parent
		if needRing and (tick() - ringRecoverGateTick) > 0.35 then
			ringRecoverGateTick = tick()
			task.defer(function()
				if char.Parent and showVisualizer then
					attachAnimatedRing(char)
				end
			end)
		end
	end

	if vizRingPart and hrp and vizRingPart.Parent then
	local now = tick()
		local head = char and char:FindFirstChild("Head")
		local worldY: number
		if head and head:IsA("BasePart") then
			worldY = head.Position.Y + head.Size.Y * 0.38
		else
			worldY = hrp.Position.Y + hrp.Size.Y * 0.5 + CONFIG.RingHeightAboveHeadStuds
		end
		local p = hrp.Position
		local horiz = ballPart and (Vector3.new(p.X, worldY, p.Z) - ballPart.Position).Magnitude or 99
		local spin = now * (2 + 2.2 * math.clamp(1 - horiz / 72, 0, 1))
		local baseR = CONFIG.VisualizerRingRadiusStuds * (0.985 + 0.015 * math.sin(now * 6.5))
		local thickness = 0.09 + 0.022 * math.sin(now * 11)
		vizRingPart.Size = Vector3.new(baseR * 2, thickness, baseR * 2)
		local cf = CFrame.new(Vector3.new(p.X, worldY, p.Z)) * CFrame.Angles(0, spin, 0)
		vizRingPart.CFrame = cf
		local urgency = ballPart and math.clamp(1 - (hrp.Position - ballPart.Position).Magnitude / 58, 0, 1) or 0
		vizRingPart.Color = Color3.fromRGB(200, 230, 255):Lerp(Color3.fromRGB(255, 150, 210), urgency * 0.42 + (nearby > 0 and 0.14 or 0))
		vizRingPart.Transparency = math.clamp(0.42 + 0.32 * (1 - urgency), 0.34, 0.78)
		if vizRingAccent then
			vizRingAccent.CFrame = cf
			vizRingAccent.Size = Vector3.new(baseR * 1.74, thickness * 0.5, baseR * 1.74)
			vizRingAccent.Transparency = math.clamp(0.3 + 0.28 * (1 - urgency), 0.2, 0.62)
		end
	end
end

--------------------------------------------------------------------- Mink Ball custom UI (no Rayfield)
local uiGui: ScreenGui? = nil
local panelOpen = true
local minkDragRenderConn: RBXScriptConnection? = nil
local minkDragEndConn: RBXScriptConnection? = nil
local minkTogglePanel: (() -> ())? = nil

local function saveToggle(name: string, val: boolean)
	pcall(function()
		local pg = Player:FindFirstChild("PlayerGui")
		if not pg then
		return
	end
		local folder = pg:FindFirstChild("MinkBallSettings") :: Folder?
		if not folder then
			folder = Instance.new("Folder")
			folder.Name = "MinkBallSettings"
			folder.Parent = pg
		end
		local b = folder:FindFirstChild(name) :: BoolValue?
		if not b then
			b = Instance.new("BoolValue")
			b.Name = name
			b.Parent = folder
		end
		b.Value = val
	end)
end

local function loadToggle(name: string, defaultVal: boolean): boolean
	local pg = Player:FindFirstChild("PlayerGui")
	if not pg then
		return defaultVal
	end
	local folder = pg:FindFirstChild("MinkBallSettings")
	if not folder then
		return defaultVal
	end
	local b = folder:FindFirstChild(name)
	if b and b:IsA("BoolValue") then
		return b.Value
	end
	return defaultVal
end

local function saveStringSetting(name: string, val: string)
	pcall(function()
		local pg = Player:FindFirstChild("PlayerGui")
		if not pg then
		return
	end
		local folder = pg:FindFirstChild("MinkBallSettings") :: Folder?
		if not folder then
			folder = Instance.new("Folder")
			folder.Name = "MinkBallSettings"
			folder.Parent = pg
		end
		local s = folder:FindFirstChild(name) :: StringValue?
		if not s then
			s = Instance.new("StringValue")
			s.Name = name
			s.Parent = folder
		end
		s.Value = val
	end)
end

local function loadStringSetting(name: string, defaultVal: string): string
	local pg = Player:FindFirstChild("PlayerGui")
	if not pg then
		return defaultVal
	end
	local folder = pg:FindFirstChild("MinkBallSettings")
	if not folder then
		return defaultVal
	end
	local s = folder:FindFirstChild(name)
	if s and s:IsA("StringValue") then
		return s.Value
	end
	return defaultVal
end

local function getThreatDisplayString(): string
	local m = getPrimaryBallModel()
	if not m then
		return "—"
	end
	local t = m:GetAttribute("target")
	if t == nil then
		return "—"
	end
	local s = tostring(t)
	if s == "" then
		return "No lock"
	end
	local plr = Players:FindFirstChild(s)
	if plr and plr:IsA("Player") then
		return plr.Name
	end
	for _, p in ipairs(Players:GetPlayers()) do
		if p.DisplayName == s then
			return p.Name
		end
	end
	return s
end

local function tryDetachBallTrail(ball: BasePart)
	local tr = trailByBall[ball]
	if tr and tr.Parent then
		tr:Destroy()
	end
	trailByBall[ball] = nil
end

local function tryAttachBallTrail(ball: BasePart)
	if not ballTrailsEnabled or trailByBall[ball] or not ball.Parent then
		return
	end
	pcall(function()
		local a0 = Instance.new("Attachment")
		a0.Name = "MinkTrailA"
		a0.Position = Vector3.new(0, 0.28, 0)
		a0.Parent = ball
		local a1 = Instance.new("Attachment")
		a1.Name = "MinkTrailB"
		a1.Position = Vector3.new(0, -0.28, 0)
		a1.Parent = ball
		local tr = Instance.new("Trail")
		tr.Name = "MinkBallTrail"
		tr.Attachment0 = a0
		tr.Attachment1 = a1
		tr.FaceCamera = true
		tr.Lifetime = 0.42
		tr.MinLength = 0.05
		tr.Color = ColorSequence.new(Color3.fromRGB(255, 120, 220), Color3.fromRGB(90, 200, 255))
		tr.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.25),
			NumberSequenceKeypoint.new(1, 1),
		})
		tr.WidthScale = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 1),
			NumberSequenceKeypoint.new(1, 0),
		})
		tr.Parent = ball
		trailByBall[ball] = tr
	end)
end

local toastStackY = 0
local function pushToast(msg: string)
	local holder = uiToastHolder
	if not holder or not holder.Parent then
		return
	end
	local wrap = Instance.new("Frame")
	wrap.BackgroundTransparency = 1
	wrap.Size = UDim2.new(0, 240, 0, 36)
	wrap.AnchorPoint = Vector2.new(1, 0)
	wrap.Position = UDim2.new(1, 260, 0, toastStackY)
	wrap.Parent = holder
	local t = Instance.new("TextLabel")
	t.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
	t.BackgroundTransparency = 0.18
	t.Size = UDim2.new(1, 0, 1, 0)
	t.Font = Enum.Font.GothamMedium
	t.TextSize = 12
	t.TextColor3 = Color3.fromRGB(220, 240, 255)
	t.Text = msg
	t.TextTruncate = Enum.TextTruncate.AtEnd
	t.Parent = wrap
	Instance.new("UICorner", t).CornerRadius = UDim.new(0, 10)
	local ts = Instance.new("UIStroke", t)
	ts.Thickness = 1
	ts.Color = Color3.fromRGB(120, 220, 255)
	ts.Transparency = 0.35
	toastStackY += 40
	task.defer(function()
		TweenService:Create(wrap, TweenInfo.new(0.38, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), {
			Position = UDim2.new(1, -10, 0, wrap.Position.Y.Offset),
		}):Play()
	end)
	task.delay(3.4, function()
		if not wrap.Parent then
			return
		end
		TweenService:Create(wrap, TweenInfo.new(0.28), { Position = UDim2.new(1, 280, 0, wrap.Position.Y.Offset) }):Play()
		TweenService:Create(t, TweenInfo.new(0.28), { TextTransparency = 1, BackgroundTransparency = 1 }):Play()
		TweenService:Create(ts, TweenInfo.new(0.28), { Transparency = 1 }):Play()
		task.wait(0.32)
		toastStackY = math.max(0, toastStackY - 40)
		if wrap.Parent then
			wrap:Destroy()
		end
	end)
end

local function tickMinkChrome(_dt: number)
	smoothFps = smoothFps * 0.88 + (_dt > 1e-5 and (1 / _dt) or smoothFps) * 0.12
	local ping = getPingMs()
	if uiStatusParry and uiStatusParry.Parent then
		uiStatusParry.Text = autoParryEnabled and "Parry: ON" or "Parry: OFF"
		uiStatusParry.TextColor3 = autoParryEnabled and Color3.fromRGB(120, 255, 190) or Color3.fromRGB(160, 170, 190)
	end
	if uiStatusPing and uiStatusPing.Parent then
		uiStatusPing.Text = string.format("Ping: %.0fms", ping)
	end
	if uiStatusFps and uiStatusFps.Parent then
		uiStatusFps.Text = string.format("FPS: %.0f", smoothFps)
	end
	if uiThreatLabel and uiThreatLabel.Parent then
		uiThreatLabel.Text = "Threat  →  " .. getThreatDisplayString()
	end
	local char = Player.Character
	local hrp = char and char:FindFirstChild("HumanoidRootPart") :: BasePart?
	local ballPart = getPrimaryBallBasePart()
	if uiBallSpeedFill and uiBallSpeedFill.Parent then
		if ballPart and hrp then
			local now = tick()
			local relVel = getBallVelocity(ballPart, now) - hrp.AssemblyLinearVelocity
			local spd = getThreatSpeedScalar(ballPart, relVel)
			uiBallSpeedFill.Size = UDim2.new(math.clamp(spd / 340, 0, 1), 0, 1, 0)
		else
			uiBallSpeedFill.Size = UDim2.new(0.04, 0, 1, 0)
		end
	end
	if uiParryRadiusRing and uiParryRadiusStroke and uiParryRadiusRing.Parent then
		if hrp and ballPart then
			uiParryRadiusRing.Visible = parryRadiusHudEnabled
			local now = tick()
			local nearby = countNearbyFighters(hrp)
			local relVel = getBallVelocity(ballPart, now) - hrp.AssemblyLinearVelocity
			local speed = getThreatSpeedScalar(ballPart, relVel)
			if speed < 1e-2 and standoffLooseNoTarget then
				local t = getAttributeFromBallOrModel(ballPart, "target")
				if t == nil or tostring(t) == "" then
					speed = math.max(speed, CONFIG.StandoffSpeedFloorStudsPerSec)
				end
			end
			local dist = (hrp.Position - ballPart.Position).Magnitude
			local cap = effectiveRatioCap(relVel.Magnitude, nearby) + getPingRatioBonus() * 0.85
			local toward = (speed > 1e-3 and cap > 1e-4) and math.clamp((dist / speed) / cap, 0, 1.35) or 0
			local sc = 0.42 + toward * 0.55
			uiParryRadiusRing.Size = UDim2.fromScale(sc, sc)
			uiParryRadiusStroke.Color = toward >= 1 and Color3.fromRGB(255, 120, 160) or Color3.fromRGB(100, 220, 255)
		else
			uiParryRadiusRing.Visible = false
		end
	end
	if uiPredLabel and uiPredLabel.Parent then
		if hrp and ballPart then
			local now = tick()
			local relVel = getBallVelocity(ballPart, now) - hrp.AssemblyLinearVelocity
			local toP = hrp.Position - ballPart.Position
			local dist = toP.Magnitude
			local closing = dist > 1e-3 and relVel:Dot(toP / dist) or 0
			if closing > 12 then
				uiPredLabel.Text = string.format("ETA ≈ %.3fs  ·  closing %.0f", dist / closing, closing)
			else
				uiPredLabel.Text = "ETA  ·  curve / low closing"
			end
		else
			uiPredLabel.Text = "ETA  ·  —"
		end
	end
	if uiCrosshair and uiCrosshair.Parent then
		uiCrosshair.Visible = crosshairEnabled
	end
	if uiWatermark and uiWatermark.Parent then
		uiWatermark.Visible = watermarkEnabled
	end
	if uiMobileParry and uiMobileMenu and uiMobileParry.Parent then
		local showM = mobileFloatEnabled and UserInputService.TouchEnabled
		uiMobileParry.Visible = showM
		uiMobileMenu.Visible = showM
	end
	if themeRgbCycle then
		accentCycleHue = (accentCycleHue + _dt * 0.35) % 1
		local c = Color3.fromHSV(accentCycleHue, 0.75, 1)
		for _, st in ipairs(uiThemeStrokeRefs) do
			if st and st.Parent then
				st.Color = c
			end
		end
	end
end

local function buildMinkUI()
	if minkDragRenderConn then
		minkDragRenderConn:Disconnect()
		minkDragRenderConn = nil
	end
	if minkDragEndConn then
		minkDragEndConn:Disconnect()
		minkDragEndConn = nil
	end
	if uiGui and uiGui.Parent then
		uiGui:Destroy()
	end
	minkTogglePanel = nil
	local playerGui = Player:WaitForChild("PlayerGui") :: PlayerGui
	if not game:IsLoaded() then
		game.Loaded:Wait()
	end
	local sg = Instance.new("ScreenGui")
	sg.Name = "MinkBallUI"
	sg.ResetOnSpawn = false
	sg.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	sg.IgnoreGuiInset = true
	sg.DisplayOrder = CONFIG.MenuDisplayOrder
	pcall(function()
		(sg :: any).ClipToDeviceSafeArea = false
	end)
	sg.Parent = playerGui
	uiGui = sg
	uiThemeStrokeRefs = {}

	local toastHolder = Instance.new("Frame")
	toastHolder.Name = "Toasts"
	toastHolder.AnchorPoint = Vector2.new(1, 0)
	toastHolder.Position = UDim2.new(1, -8, 0, 10)
	toastHolder.Size = UDim2.fromOffset(268, 420)
	toastHolder.BackgroundTransparency = 1
	toastHolder.ZIndex = 90
	toastHolder.Parent = sg
	uiToastHolder = toastHolder

	local hitFlash = Instance.new("Frame")
	hitFlash.Name = "HitFlash"
	hitFlash.Size = UDim2.new(1, 0, 1, 0)
	hitFlash.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	hitFlash.BackgroundTransparency = 1
	hitFlash.BorderSizePixel = 0
	hitFlash.ZIndex = 300
	hitFlash.Active = false
	hitFlash.Parent = sg
	uiHitFlash = hitFlash

	local crosshair = Instance.new("Frame")
	crosshair.Name = "Crosshair"
	crosshair.AnchorPoint = Vector2.new(0.5, 0.5)
	crosshair.Position = UDim2.new(0.5, 0, 0.5, 0)
	crosshair.Size = UDim2.fromOffset(26, 26)
	crosshair.BackgroundTransparency = 1
	crosshair.Visible = false
	crosshair.ZIndex = 50
	crosshair.Parent = sg
	local chV = Instance.new("Frame")
	chV.Size = UDim2.fromOffset(2, 18)
	chV.AnchorPoint = Vector2.new(0.5, 0.5)
	chV.Position = UDim2.new(0.5, 0, 0.5, 0)
	chV.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	chV.BackgroundTransparency = 0.35
	chV.BorderSizePixel = 0
	chV.Parent = crosshair
	Instance.new("UICorner", chV).CornerRadius = UDim.new(1, 0)
	local chH = Instance.new("Frame")
	chH.Size = UDim2.fromOffset(18, 2)
	chH.AnchorPoint = Vector2.new(0.5, 0.5)
	chH.Position = UDim2.new(0.5, 0, 0.5, 0)
	chH.BackgroundColor3 = Color3.fromRGB(255, 255, 255)
	chH.BackgroundTransparency = 0.35
	chH.BorderSizePixel = 0
	chH.Parent = crosshair
	Instance.new("UICorner", chH).CornerRadius = UDim.new(1, 0)
	uiCrosshair = crosshair

	local wmMark = Instance.new("TextLabel")
	wmMark.Name = "Watermark"
	wmMark.BackgroundTransparency = 1
	wmMark.AnchorPoint = Vector2.new(0, 1)
	wmMark.Position = UDim2.new(0, 10, 1, -10)
	wmMark.Size = UDim2.fromOffset(120, 18)
	wmMark.Font = Enum.Font.GothamMedium
	wmMark.TextSize = 11
	wmMark.TextTransparency = 0.35
	wmMark.TextColor3 = Color3.fromRGB(180, 200, 230)
	wmMark.Text = "MINK BALL"
	wmMark.TextXAlignment = Enum.TextXAlignment.Left
	wmMark.ZIndex = 20
	wmMark.Parent = sg
	uiWatermark = wmMark

	local mobParry = Instance.new("TextButton")
	mobParry.Name = "MobileParry"
	mobParry.Size = UDim2.fromOffset(56, 56)
	mobParry.AnchorPoint = Vector2.new(1, 1)
	mobParry.Position = UDim2.new(1, -16, 1, -120)
	mobParry.BackgroundColor3 = Color3.fromRGB(14, 18, 30)
	mobParry.TextColor3 = Color3.fromRGB(200, 240, 255)
	mobParry.Font = Enum.Font.GothamBold
	mobParry.TextSize = 11
	mobParry.Text = "PARRY"
	mobParry.Visible = false
	mobParry.ZIndex = 70
	mobParry.AutoButtonColor = true
	mobParry.Parent = sg
	Instance.new("UICorner", mobParry).CornerRadius = UDim.new(0, 14)
	local mps = Instance.new("UIStroke", mobParry)
	mps.Color = Color3.fromRGB(255, 120, 200)
	mps.Thickness = 1.2
	uiMobileParry = mobParry
	local function fireParryTap()
		TryAutoParry(400)
	end
	mobParry.Activated:Connect(fireParryTap)

	local mobMenu = Instance.new("TextButton")
	mobMenu.Name = "MobileMenu"
	mobMenu.Size = UDim2.fromOffset(56, 56)
	mobMenu.AnchorPoint = Vector2.new(1, 1)
	mobMenu.Position = UDim2.new(1, -16, 1, -188)
	mobMenu.BackgroundColor3 = Color3.fromRGB(14, 18, 30)
	mobMenu.TextColor3 = Color3.fromRGB(200, 240, 255)
	mobMenu.Font = Enum.Font.GothamBold
	mobMenu.TextSize = 11
	mobMenu.Text = "MENU"
	mobMenu.Visible = false
	mobMenu.ZIndex = 50001
	mobMenu.AutoButtonColor = true
	mobMenu.Selectable = true
	mobMenu.Parent = sg
	Instance.new("UICorner", mobMenu).CornerRadius = UDim.new(0, 14)
	local mms = Instance.new("UIStroke", mobMenu)
	mms.Color = Color3.fromRGB(120, 200, 255)
	mms.Thickness = 1.2
	uiMobileMenu = mobMenu

	local panel = Instance.new("Frame")
	panel.Name = "Panel"
	panel.Size = UDim2.fromOffset(356, 508)
	panel.Position = UDim2.new(1, -372, 0, 48)
	panel.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
	panel.BackgroundTransparency = 0
	panel.BorderSizePixel = 0
	panel.Visible = false
	panel.ZIndex = 20
	panel.Parent = sg
	local panelScale = Instance.new("UIScale")
	panelScale.Scale = 0.88
	panelScale.Parent = panel
	local pGrad = Instance.new("UIGradient", panel)
	pGrad.Rotation = 125
	pGrad.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Color3.fromRGB(26, 34, 56)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(12, 16, 30)),
	})
	Instance.new("UICorner", panel).CornerRadius = UDim.new(0, 18)
	local pStroke = Instance.new("UIStroke", panel)
	pStroke.Color = Color3.fromRGB(120, 255, 230)
	pStroke.Thickness = 1.4
	pStroke.Transparency = 0.35
	table.insert(uiThemeStrokeRefs, pStroke)

	local THEME_COLORS: { [string]: Color3 } = {
		cyan = Color3.fromRGB(90, 240, 255),
		red = Color3.fromRGB(255, 85, 110),
		purple = Color3.fromRGB(205, 125, 255),
		white = Color3.fromRGB(235, 240, 255),
	}
	local function applyPanelTheme()
		if themeRgbCycle then
			return
		end
		local c = THEME_COLORS[minkThemeName] or THEME_COLORS.cyan
		for _, st in ipairs(uiThemeStrokeRefs) do
			if st and st.Parent then
				st.Color = c
			end
		end
	end

	local function refreshAllBallTrails()
		for ball in pairs(trackedBalls) do
			tryDetachBallTrail(ball)
			if ballTrailsEnabled and ball.Parent then
				tryAttachBallTrail(ball)
			end
		end
	end

	local dragHandle = Instance.new("TextButton")
	dragHandle.Name = "DragHandle"
	dragHandle.Size = UDim2.new(1, 0, 0, 36)
	dragHandle.Position = UDim2.new(0, 0, 0, 0)
	dragHandle.BackgroundColor3 = Color3.fromRGB(20, 28, 48)
	dragHandle.BackgroundTransparency = 0.38
	dragHandle.BorderSizePixel = 0
	dragHandle.AutoButtonColor = false
	dragHandle.Text = ""
	dragHandle.Parent = panel
	Instance.new("UICorner", dragHandle).CornerRadius = UDim.new(0, 18)
	local dragHint = Instance.new("TextLabel")
	dragHint.BackgroundTransparency = 1
	dragHint.Size = UDim2.new(1, -20, 1, 0)
	dragHint.Position = UDim2.new(0, 10, 0, 0)
	dragHint.Font = Enum.Font.GothamMedium
	dragHint.TextSize = 12
	dragHint.TextTransparency = 0.12
	dragHint.TextXAlignment = Enum.TextXAlignment.Left
	dragHint.TextColor3 = Color3.fromRGB(200, 220, 245)
	dragHint.Text = "  · · ·  drag"
	dragHint.Parent = dragHandle

	local title = Instance.new("TextLabel")
	title.BackgroundTransparency = 1
	title.Size = UDim2.new(1, -24, 0, 26)
	title.Position = UDim2.new(0, 14, 0, 40)
	title.Font = Enum.Font.GothamBlack
	title.TextSize = 20
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.TextColor3 = Color3.fromRGB(248, 252, 255)
	title.Text = "MINK"
	title.Parent = panel

	local sub = Instance.new("TextLabel")
	sub.BackgroundTransparency = 1
	sub.Size = UDim2.new(1, -24, 0, 16)
	sub.Position = UDim2.new(0, 14, 0, 64)
	sub.Font = Enum.Font.GothamMedium
	sub.TextSize = 13
	sub.TextTransparency = 0.08
	sub.TextXAlignment = Enum.TextXAlignment.Left
	sub.TextColor3 = Color3.fromRGB(205, 220, 240)
	sub.Text = "Combat / Visuals / Misc"
	sub.Parent = panel

	local tabRow = Instance.new("Frame")
	tabRow.Name = "Tabs"
	tabRow.Size = UDim2.new(1, -24, 0, 30)
	tabRow.Position = UDim2.new(0, 12, 0, 86)
	tabRow.BackgroundTransparency = 1
	tabRow.Parent = panel

	local function mkTab(name: string, x: number, w: number): TextButton
		local b = Instance.new("TextButton")
		b.Name = "Tab_" .. name
		b.Size = UDim2.new(0, w, 1, 0)
		b.Position = UDim2.new(0, x, 0, 0)
		b.BackgroundColor3 = Color3.fromRGB(20, 26, 44)
		b.BackgroundTransparency = 0.18
		b.Text = name
		b.Font = Enum.Font.GothamBold
		b.TextSize = 13
		b.TextColor3 = Color3.fromRGB(210, 220, 245)
		b.AutoButtonColor = false
		b.BorderSizePixel = 0
		b.Parent = tabRow
		Instance.new("UICorner", b).CornerRadius = UDim.new(0, 8)
		local ts = Instance.new("UIStroke", b)
		ts.Thickness = 1
		ts.Color = Color3.fromRGB(70, 110, 150)
		ts.Transparency = 0.55
		table.insert(uiThemeStrokeRefs, ts)
		return b
	end

	local tabCombatF = Instance.new("ScrollingFrame")
	tabCombatF.Name = "TabCombat"
	tabCombatF.Size = UDim2.new(1, -24, 1, -154)
	tabCombatF.Position = UDim2.new(0, 12, 0, 120)
	tabCombatF.BackgroundTransparency = 1
	tabCombatF.BorderSizePixel = 0
	tabCombatF.ScrollBarThickness = 3
	tabCombatF.ScrollBarImageTransparency = 0.2
	tabCombatF.CanvasSize = UDim2.new(0, 0, 0, 220)
	tabCombatF.Parent = panel

	local tabVisF = Instance.new("ScrollingFrame")
	tabVisF.Name = "TabVisuals"
	tabVisF.Size = tabCombatF.Size
	tabVisF.Position = tabCombatF.Position
	tabVisF.BackgroundTransparency = 1
	tabVisF.BorderSizePixel = 0
	tabVisF.ScrollBarThickness = 3
	tabVisF.ScrollBarImageTransparency = 0.2
	tabVisF.CanvasSize = UDim2.new(0, 0, 0, 420)
	tabVisF.Visible = false
	tabVisF.Parent = panel

	local tabMiscF = Instance.new("ScrollingFrame")
	tabMiscF.Name = "TabMisc"
	tabMiscF.Size = tabCombatF.Size
	tabMiscF.Position = tabCombatF.Position
	tabMiscF.BackgroundTransparency = 1
	tabMiscF.BorderSizePixel = 0
	tabMiscF.ScrollBarThickness = 3
	tabMiscF.ScrollBarImageTransparency = 0.2
	tabMiscF.CanvasSize = UDim2.new(0, 0, 0, 280)
	tabMiscF.Visible = false
	tabMiscF.Parent = panel

	local tCombat = mkTab("COMBAT", 0, 104)
	local tVis = mkTab("VISUALS", 112, 104)
	local tMisc = mkTab("MISC", 224, 104)

	local function paintTab(active: TextButton)
		for _, tb in ipairs({ tCombat, tVis, tMisc }) do
			local on = tb == active
			tb.BackgroundTransparency = on and 0.06 or 0.2
			tb.TextColor3 = on and Color3.fromRGB(248, 252, 255) or Color3.fromRGB(188, 200, 228)
			local s = tb:FindFirstChildWhichIsA("UIStroke")
			if s then
				s.Transparency = on and 0.12 or 0.42
			end
		end
	end

	local function switchTab(which: number)
		tabCombatF.Visible = which == 1
		tabVisF.Visible = which == 2
		tabMiscF.Visible = which == 3
		if which == 1 then
			paintTab(tCombat)
		elseif which == 2 then
			paintTab(tVis)
		else
			paintTab(tMisc)
		end
	end

	tCombat.MouseButton1Click:Connect(function()
		switchTab(1)
	end)
	tVis.MouseButton1Click:Connect(function()
		switchTab(2)
	end)
	tMisc.MouseButton1Click:Connect(function()
		switchTab(3)
	end)
	switchTab(1)

	local statusStrip = Instance.new("Frame")
	statusStrip.Name = "StatusStrip"
	statusStrip.AnchorPoint = Vector2.new(0, 1)
	statusStrip.Position = UDim2.new(0, 10, 1, -10)
	statusStrip.Size = UDim2.new(1, -20, 0, 28)
	statusStrip.BackgroundColor3 = Color3.fromRGB(10, 14, 24)
	statusStrip.BackgroundTransparency = 0.25
	statusStrip.BorderSizePixel = 0
	statusStrip.Parent = panel
	Instance.new("UICorner", statusStrip).CornerRadius = UDim.new(0, 8)
	local ssStroke = Instance.new("UIStroke", statusStrip)
	ssStroke.Thickness = 1
	ssStroke.Color = Color3.fromRGB(80, 120, 160)
	ssStroke.Transparency = 0.55
	table.insert(uiThemeStrokeRefs, ssStroke)

	local spParry = Instance.new("TextLabel")
	spParry.BackgroundTransparency = 1
	spParry.Size = UDim2.new(0.34, 0, 1, 0)
	spParry.Position = UDim2.new(0, 8, 0, 0)
	spParry.Font = Enum.Font.GothamBold
	spParry.TextSize = 13
	spParry.TextXAlignment = Enum.TextXAlignment.Left
	spParry.TextColor3 = Color3.fromRGB(200, 255, 220)
	spParry.Text = "Parry: OFF"
	spParry.Parent = statusStrip
	uiStatusParry = spParry

	local spPing = Instance.new("TextLabel")
	spPing.BackgroundTransparency = 1
	spPing.Size = UDim2.new(0.33, 0, 1, 0)
	spPing.Position = UDim2.new(0.34, 0, 0, 0)
	spPing.Font = Enum.Font.GothamMedium
	spPing.TextSize = 13
	spPing.TextXAlignment = Enum.TextXAlignment.Center
	spPing.TextColor3 = Color3.fromRGB(210, 225, 245)
	spPing.Text = "Ping: —"
	spPing.Parent = statusStrip
	uiStatusPing = spPing

	local spFps = Instance.new("TextLabel")
	spFps.BackgroundTransparency = 1
	spFps.Size = UDim2.new(0.32, 0, 1, 0)
	spFps.Position = UDim2.new(0.68, 0, 0, 0)
	spFps.Font = Enum.Font.GothamMedium
	spFps.TextSize = 13
	spFps.TextXAlignment = Enum.TextXAlignment.Right
	spFps.TextColor3 = Color3.fromRGB(210, 225, 245)
	spFps.Text = "FPS: —"
	spFps.Parent = statusStrip
	uiStatusFps = spFps

	local loadedParry = loadToggle("AutoParry", false)
	local loadedAI = loadToggle("MinkBallAI", loadToggle("WarMachine", false))
	local loadedViz = loadToggle("ShowViz", true)
	local loadedMove = loadToggle("AutoMove", false)
	local loadedRgb = loadToggle("ThemeRGB", false)
	local loadedXh = loadToggle("Crosshair", false)
	local loadedHit = loadToggle("HitFlash", false)
	local loadedTrail = loadToggle("BallTrails", false)
	local loadedRadHud = loadToggle("ParryRadiusHud", true)
	local loadedWm = loadToggle("Watermark", true)
	local loadedMob = loadToggle("MobileFloat", false)
	local loadedAfk = loadToggle("AntiAfk", false)
	minkThemeName = loadStringSetting("MinkTheme", "cyan")
	autoParryEnabled = loadedParry
	minkBallAIEnabled = loadedAI
	showVisualizer = loadedViz
	autoMovementEnabled = loadedMove
	themeRgbCycle = loadedRgb
	crosshairEnabled = loadedXh
	hitFlashEnabled = loadedHit
	ballTrailsEnabled = loadedTrail
	parryRadiusHudEnabled = loadedRadHud
	watermarkEnabled = loadedWm
	mobileFloatEnabled = loadedMob
	antiAfkEnabled = loadedAfk

	local function makeToggle(
		parent: Instance,
		label: string,
		yPos: number,
		initial: boolean,
		flag: string,
		onChange: (boolean) -> ()
	)
		local row = Instance.new("TextButton")
		row.Name = flag
		row.Size = UDim2.new(1, -16, 0, 40)
		row.Position = UDim2.new(0, 8, 0, yPos)
		row.BackgroundColor3 = Color3.fromRGB(18, 24, 40)
		row.Text = ""
		row.AutoButtonColor = false
		row.Parent = parent
		Instance.new("UICorner", row).CornerRadius = UDim.new(0, 10)
		local rs = Instance.new("UIStroke", row)
		rs.Color = Color3.fromRGB(70, 110, 150)
		rs.Transparency = 0.45
		table.insert(uiThemeStrokeRefs, rs)
		local knob = Instance.new("Frame")
		knob.Size = UDim2.fromOffset(24, 24)
		knob.Position = UDim2.new(1, -36, 0.5, -12)
		knob.BackgroundColor3 = initial and Color3.fromRGB(80, 255, 200) or Color3.fromRGB(50, 60, 80)
		knob.Parent = row
		Instance.new("UICorner", knob).CornerRadius = UDim.new(1, 0)
		local lbl = Instance.new("TextLabel")
		lbl.BackgroundTransparency = 1
		lbl.Size = UDim2.new(1, -80, 1, 0)
		lbl.Position = UDim2.new(0, 10, 0, 0)
		lbl.Font = Enum.Font.GothamBold
		lbl.TextSize = 14
		lbl.TextXAlignment = Enum.TextXAlignment.Left
		lbl.TextColor3 = Color3.fromRGB(235, 242, 255)
		lbl.Text = label
		lbl.Parent = row

		local function paint(on: boolean)
			knob.Position = UDim2.new(on and 1 or 0, on and -36 or 8, 0.5, -12)
			knob.BackgroundColor3 = on and Color3.fromRGB(80, 255, 200) or Color3.fromRGB(50, 60, 80)
			rs.Color = on and Color3.fromRGB(100, 220, 255) or Color3.fromRGB(60, 100, 140)
		end
		paint(initial)

		row.MouseButton1Click:Connect(function()
			initial = not initial
			paint(initial)
			saveToggle(flag, initial)
			onChange(initial)
		end)
	end

	local cy = 6
	makeToggle(tabCombatF, "Auto parry (triple + ping + FPS sync)", cy, loadedParry, "AutoParry", function(v)
		autoParryEnabled = v
	end)
	cy += 48
	makeToggle(tabCombatF, "Mink Ball AI (extra scan)", cy, loadedAI, "MinkBallAI", function(v)
		minkBallAIEnabled = v
		pushToast(v and "Mink Ball AI armed" or "Mink Ball AI standby")
	end)
	cy += 52

	local vy = 6
	makeToggle(tabVisF, "Visualizer + ring", vy, loadedViz, "ShowViz", function(v)
		showVisualizer = v
		if v then
			ensurePersistentHud()
			local ch = Player.Character
			if ch then
				attachVisualizer(ch :: Model)
			else
				destroyWorldViz()
			end
		else
			destroyVisualizer()
		end
	end)
	vy += 48
	makeToggle(tabVisF, "Triangle patrol (WASD)", vy, loadedMove, "AutoMove", function(v)
		autoMovementEnabled = v
		if not v then
			releaseAllMoveKeys()
			triVerts = {}
		end
	end)
	vy += 52

	local themeLbl = Instance.new("TextLabel")
	themeLbl.BackgroundTransparency = 1
	themeLbl.Size = UDim2.new(1, -16, 0, 16)
	themeLbl.Position = UDim2.new(0, 8, 0, vy)
	themeLbl.Font = Enum.Font.GothamBold
	themeLbl.TextSize = 12
	themeLbl.TextTransparency = 0
	themeLbl.TextXAlignment = Enum.TextXAlignment.Left
	themeLbl.TextColor3 = Color3.fromRGB(200, 215, 240)
	themeLbl.Text = "Theme"
	themeLbl.Parent = tabVisF
	vy += 22

	local themeRow = Instance.new("Frame")
	themeRow.Size = UDim2.new(1, -16, 0, 30)
	themeRow.Position = UDim2.new(0, 8, 0, vy)
	themeRow.BackgroundTransparency = 1
	themeRow.Parent = tabVisF
	local tx = 0
	for _, name in ipairs({ "cyan", "red", "purple", "white" }) do
		local tb = Instance.new("TextButton")
		tb.Size = UDim2.new(0, 76, 1, 0)
		tb.Position = UDim2.new(0, tx, 0, 0)
		tb.BackgroundColor3 = Color3.fromRGB(18, 22, 36)
		tb.Text = string.upper(string.sub(name, 1, 1)) .. string.sub(name, 2)
		tb.Font = Enum.Font.GothamBold
		tb.TextSize = 12
		tb.TextColor3 = Color3.fromRGB(235, 242, 255)
		tb.AutoButtonColor = true
		tb.Parent = themeRow
		Instance.new("UICorner", tb).CornerRadius = UDim.new(0, 8)
		local tbs = Instance.new("UIStroke", tb)
		tbs.Thickness = 1
		tbs.Color = THEME_COLORS[name]
		tbs.Transparency = 0.35
		table.insert(uiThemeStrokeRefs, tbs)
		tb.MouseButton1Click:Connect(function()
			minkThemeName = name
			themeRgbCycle = false
			saveStringSetting("MinkTheme", name)
			saveToggle("ThemeRGB", false)
			applyPanelTheme()
			pushToast("Theme: " .. name)
		end)
		tx += 82
	end
	vy += 40

	makeToggle(tabVisF, "RGB accent cycle", vy, loadedRgb, "ThemeRGB", function(v)
		themeRgbCycle = v
		if not v then
			applyPanelTheme()
		end
	end)
	vy += 48
	makeToggle(tabVisF, "Crosshair", vy, loadedXh, "Crosshair", function(v)
		crosshairEnabled = v
	end)
	vy += 48
	makeToggle(tabVisF, "Hit flash on parry", vy, loadedHit, "HitFlash", function(v)
		hitFlashEnabled = v
	end)
	vy += 48
	makeToggle(tabVisF, "Ball particle trails", vy, loadedTrail, "BallTrails", function(v)
		ballTrailsEnabled = v
		refreshAllBallTrails()
	end)
	vy += 48
	makeToggle(tabVisF, "Parry radius HUD ring", vy, loadedRadHud, "ParryRadiusHud", function(v)
		parryRadiusHudEnabled = v
	end)

	local my = 6
	makeToggle(tabMiscF, "Corner watermark", my, loadedWm, "Watermark", function(v)
		watermarkEnabled = v
	end)
	my += 48
	makeToggle(tabMiscF, "Mobile float buttons", my, loadedMob, "MobileFloat", function(v)
		mobileFloatEnabled = v
	end)
	my += 48
	makeToggle(tabMiscF, "Anti-AFK (saved only)", my, loadedAfk, "AntiAfk", function(v)
		antiAfkEnabled = v
		pushToast("Anti-AFK: UI flag only — map-dependent")
	end)
	my += 56

	local keys = Instance.new("TextLabel")
	keys.BackgroundTransparency = 1
	keys.Size = UDim2.new(1, -16, 0, 72)
	keys.Position = UDim2.new(0, 8, 0, my)
	keys.Font = Enum.Font.GothamMedium
	keys.TextSize = 13
	keys.TextColor3 = Color3.fromRGB(210, 225, 248)
	keys.TextXAlignment = Enum.TextXAlignment.Left
	keys.TextYAlignment = Enum.TextYAlignment.Top
	keys.TextWrapped = true
	keys.Text = "Insert or RightShift — open / close menu\nLower-left: MINK MENU\nThreat, ball speed, ETA — right-side panel\nAuto parry includes ping + FPS cooldown sync\nVirtual parry — "
		.. tostring(CONFIG.ParryVirtualKeyCode.Name)
	keys.Parent = tabMiscF

	local floatMenu = Instance.new("TextButton")
	floatMenu.Name = "FloatingMenuOpen"
	floatMenu.AnchorPoint = Vector2.new(0, 1)
	-- Hug the bottom so we sit under the game’s left stack / “Welcome Back” strip instead of overlapping it.
	floatMenu.Position = UDim2.new(0, 12, 1, -10)
	floatMenu.Size = UDim2.fromOffset(168, 46)
	floatMenu.BackgroundColor3 = Color3.fromRGB(8, 10, 20)
	floatMenu.BackgroundTransparency = 0.08
	floatMenu.TextColor3 = Color3.fromRGB(235, 248, 255)
	floatMenu.Font = Enum.Font.GothamBold
	floatMenu.TextSize = 16
	floatMenu.Text = "MINK MENU"
	floatMenu.ZIndex = 50002
	floatMenu.AutoButtonColor = true
	floatMenu.Selectable = true
	floatMenu.Parent = sg
	Instance.new("UICorner", floatMenu).CornerRadius = UDim.new(0, 12)
	local fms = Instance.new("UIStroke", floatMenu)
	fms.Thickness = 2
	fms.Color = Color3.fromRGB(90, 220, 255)
	fms.Transparency = 0.2
	table.insert(uiThemeStrokeRefs, fms)

	ensureCombatReadoutHud()

	applyPanelTheme()
	if ballTrailsEnabled then
		task.defer(refreshAllBallTrails)
	end

	local dragging = false
	local dragGrab = Vector2.zero

	dragHandle.MouseButton1Down:Connect(function()
		local m = UserInputService:GetMouseLocation()
		local ax, ay = panel.AbsolutePosition.X, panel.AbsolutePosition.Y
		dragGrab = Vector2.new(m.X - ax, m.Y - ay)
		dragging = true
	end)

	minkDragEndConn = UserInputService.InputEnded:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = false
		end
	end)

	minkDragRenderConn = RunService.RenderStepped:Connect(function()
		if not dragging or not panel.Parent then
			return
		end
		local m = UserInputService:GetMouseLocation()
		panel.Position = UDim2.fromOffset(m.X - dragGrab.X, m.Y - dragGrab.Y)
	end)

	local function setPanelOpen(open: boolean)
		panelOpen = open
		panel.Visible = open
		local fm = sg:FindFirstChild("FloatingMenuOpen") :: TextButton?
		if fm then
			fm.Text = open and "HIDE MENU" or "MINK MENU"
		end
		if open then
			panelScale.Scale = 0.9
			TweenService:Create(panelScale, TweenInfo.new(0.42, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
				Scale = 1,
			}):Play()
		end
	end

	minkTogglePanel = function()
		setPanelOpen(not panel.Visible)
	end

	mobMenu.Activated:Connect(function()
		if minkTogglePanel then
			minkTogglePanel()
		end
	end)
	floatMenu.Activated:Connect(function()
		if minkTogglePanel then
			minkTogglePanel()
		end
	end)

	if CONFIG.SkipBootSplash then
		panelScale.Scale = 1
		setPanelOpen(panelOpen)
	else
		------------------------------------------------------------------ boot splash
		local boot = Instance.new("Frame")
		boot.Name = "BootSplash"
		boot.Size = UDim2.new(1, 0, 1, 0)
		boot.BackgroundColor3 = Color3.fromRGB(2, 4, 10)
		boot.BackgroundTransparency = 0.08
		boot.BorderSizePixel = 0
		boot.ZIndex = 200
		boot.Parent = sg

		local bootGrad = Instance.new("UIGradient", boot)
		bootGrad.Rotation = 90
		bootGrad.Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Color3.fromRGB(8, 14, 32)),
			ColorSequenceKeypoint.new(0.5, Color3.fromRGB(4, 8, 20)),
			ColorSequenceKeypoint.new(1, Color3.fromRGB(12, 22, 40)),
		})

		local card = Instance.new("Frame")
		card.Name = "BootCard"
		card.AnchorPoint = Vector2.new(0.5, 0.5)
		card.Position = UDim2.new(0.5, 0, 0.5, 0)
		card.Size = UDim2.fromOffset(300, 168)
		card.BackgroundColor3 = Color3.fromRGB(10, 14, 26)
		card.BackgroundTransparency = 0.12
		card.BorderSizePixel = 0
		card.ZIndex = 201
		card.Parent = boot
		Instance.new("UICorner", card).CornerRadius = UDim.new(0, 18)
		local cStroke = Instance.new("UIStroke", card)
		cStroke.Color = Color3.fromRGB(100, 240, 255)
		cStroke.Thickness = 1.5
		cStroke.Transparency = 0.55

		local bootTitle = Instance.new("TextLabel")
		bootTitle.BackgroundTransparency = 1
		bootTitle.Size = UDim2.new(1, -32, 0, 44)
		bootTitle.Position = UDim2.new(0, 16, 0, 18)
		bootTitle.Font = Enum.Font.GothamBlack
		bootTitle.TextSize = 26
		bootTitle.TextXAlignment = Enum.TextXAlignment.Left
		bootTitle.TextColor3 = Color3.fromRGB(230, 255, 255)
		bootTitle.Text = "MINK BALL"
		bootTitle.ZIndex = 202
		bootTitle.Parent = card

		local bootSub = Instance.new("TextLabel")
		bootSub.BackgroundTransparency = 1
		bootSub.Size = UDim2.new(1, -32, 0, 22)
		bootSub.Position = UDim2.new(0, 16, 0, 58)
		bootSub.Font = Enum.Font.GothamMedium
		bootSub.TextSize = 13
		bootSub.TextTransparency = 0.3
		bootSub.TextXAlignment = Enum.TextXAlignment.Left
		bootSub.TextColor3 = Color3.fromRGB(150, 200, 230)
		bootSub.Text = "Syncing neural link…"
		bootSub.ZIndex = 202
		bootSub.Parent = card

		local barBg = Instance.new("Frame")
		barBg.Name = "BarBg"
		barBg.Size = UDim2.new(1, -32, 0, 6)
		barBg.Position = UDim2.new(0, 16, 1, -36)
		barBg.BackgroundColor3 = Color3.fromRGB(25, 35, 55)
		barBg.BorderSizePixel = 0
		barBg.ZIndex = 202
		barBg.Parent = card
		Instance.new("UICorner", barBg).CornerRadius = UDim.new(1, 0)

		local barFill = Instance.new("Frame")
		barFill.Name = "BarFill"
		barFill.Size = UDim2.new(0.08, 0, 1, 0)
		barFill.BackgroundColor3 = Color3.fromRGB(80, 255, 210)
		barFill.BorderSizePixel = 0
		barFill.ZIndex = 203
		barFill.Parent = barBg
		Instance.new("UICorner", barFill).CornerRadius = UDim.new(1, 0)
		local barGrad = Instance.new("UIGradient", barFill)
		barGrad.Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Color3.fromRGB(120, 255, 240)),
			ColorSequenceKeypoint.new(1, Color3.fromRGB(80, 180, 255)),
		})

		task.defer(function()
			task.wait(0.15)
			bootSub.Text = "Calibrating parry windows…"
			TweenService:Create(barFill, TweenInfo.new(1.35, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
				Size = UDim2.new(1, 0, 1, 0),
			}):Play()
			task.wait(1.45)
			bootSub.Text = "Link established."
			task.wait(0.35)
			TweenService:Create(card, TweenInfo.new(0.35, Enum.EasingStyle.Quad), {
				BackgroundTransparency = 1,
			}):Play()
			TweenService:Create(bootTitle, TweenInfo.new(0.35), { TextTransparency = 1 }):Play()
			TweenService:Create(bootSub, TweenInfo.new(0.35), { TextTransparency = 1 }):Play()
			TweenService:Create(barBg, TweenInfo.new(0.35), { BackgroundTransparency = 1 }):Play()
			TweenService:Create(barFill, TweenInfo.new(0.35), { BackgroundTransparency = 1 }):Play()
			TweenService:Create(cStroke, TweenInfo.new(0.35), { Transparency = 1 }):Play()
			TweenService:Create(boot, TweenInfo.new(0.5, Enum.EasingStyle.Quad), { BackgroundTransparency = 1 }):Play()
			task.wait(0.52)
			if boot.Parent then
				boot:Destroy()
			end
			setPanelOpen(panelOpen)
			TweenService:Create(panelScale, TweenInfo.new(0.45, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
				Scale = 1,
			}):Play()
		end)
	end
end

--------------------------------------------------------------------- ball roots (unchanged structure)
local function unregisterBall(Ball: BasePart)
	tryDetachBallTrail(Ball)
	trackedBalls[Ball] = nil
	ballSample[Ball] = nil
end

local function registerBall(Ball: BasePart)
	if not VerifyBall(Ball) then
		return
	end
	trackedBalls[Ball] = true
	if not ballSample[Ball] then
		ballSample[Ball] = { lastPos = Ball.Position, lastTick = tick() }
	end
	if ballTrailsEnabled then
		task.defer(function()
			if trackedBalls[Ball] and Ball.Parent then
				tryAttachBallTrail(Ball)
			end
		end)
	end
end

local function tryRegisterPart(inst: Instance)
	if inst:IsA("BasePart") then
		registerBall(inst)
	end
end

local function pruneDeadBallRoots()
	local i = 1
	while i <= #ballRoots do
		local r = ballRoots[i]
		if typeof(r) ~= "Instance" or r.Parent == nil then
			table.remove(ballRoots, i)
		else
			i += 1
		end
	end
end

local function isBallFolderName(name: string): boolean
	for _, n in ipairs(CONFIG.BallRootFolderNames) do
		if n == name then
			return true
		end
	end
	return false
end

local function isRootAlreadyTracked(root: Instance): boolean
	for _, r in ipairs(ballRoots) do
		if r == root then
			return true
		end
	end
	return false
end

local function setupBallRoot(root: Instance)
	if isRootAlreadyTracked(root) then
		return
	end
	table.insert(ballRoots, root)
	for _, d in ipairs(root:GetDescendants()) do
		tryRegisterPart(d)
	end
	root.DescendantAdded:Connect(tryRegisterPart)
	root.DescendantRemoving:Connect(function(inst)
		if inst:IsA("BasePart") then
			unregisterBall(inst)
		end
	end)
	if root.Name == "Balls" then
		local function reboundTargets()
			task.defer(bindPrimaryBallTargetListener)
		end
		root.ChildAdded:Connect(reboundTargets)
		root.ChildRemoved:Connect(reboundTargets)
		task.defer(bindPrimaryBallTargetListener)
	end
end

local function resolveWorkspacePath(path: string): Instance?
	local current: Instance = workspace
	for segment in string.gmatch(path, "[^/]+") do
		local nextInst = current:FindFirstChild(segment)
		if not nextInst then
			return nil
		end
		current = nextInst
	end
	return current
end

local function initBallRootsAndPaths()
for _, folderName in ipairs(CONFIG.BallRootFolderNames) do
	local root = workspace:WaitForChild(folderName, CONFIG.WaitForBallRootSeconds)
	if root then
		setupBallRoot(root)
	else
			warn(("[MinkBall] Ball root not found: %q"):format(folderName))
	end
end

for _, path in ipairs(CONFIG.BallRootPaths or {}) do
	local root = resolveWorkspacePath(path)
	if root then
		setupBallRoot(root)
	else
			warn(("[MinkBall] Ball path not found: %q"):format(path))
	end
end

if #ballRoots == 0 then
		warn("[MinkBall] No ball roots yet — map may still be loading, or folder names differ from CONFIG.")
	end
end

if CONFIG.DeferBallRootInit then
	task.spawn(initBallRootsAndPaths)
else
	initBallRootsAndPaths()
end

workspace.ChildAdded:Connect(function(child: Instance)
	if not isBallFolderName(child.Name) then
		return
	end
	task.defer(function()
		if typeof(child) ~= "Instance" or child.Parent == nil then
			return
		end
		if not isRootAlreadyTracked(child) then
			setupBallRoot(child)
		end
	end)
end)

task.defer(bindPrimaryBallTargetListener)

--------------------------------------------------------------------- scan
local function runAutoParryScanOnly()
	if not autoParryEnabled then
		return
	end
	if not LockOnSatisfied() then
		return
	end
	local char = Player.Character
	local hrpInst = char and char:FindFirstChild("HumanoidRootPart")
	if not hrpInst or not hrpInst:IsA("BasePart") then
		return
	end
	local hrp = hrpInst
	local now = tick()
	local bestTTI = math.huge
	local maxRelSpeed = 0

	local dropBalls: { BasePart } = {}
	for ball in pairs(trackedBalls) do
		if not ball.Parent or not VerifyBall(ball) then
			table.insert(dropBalls, ball)
		end
	end
	for _, ball in ipairs(dropBalls) do
		unregisterBall(ball)
	end

	local nearby = countNearbyFighters(hrp)
	local pingB = getPingRatioBonus()

	for ball in pairs(trackedBalls) do
		if ball.Parent and VerifyBall(ball) then
			local velBall = getBallVelocity(ball, now)
			local relVel = velBall - hrp.AssemblyLinearVelocity
			maxRelSpeed = math.max(maxRelSpeed, relVel.Magnitude)
			updateBallSample(ball, now)

			if IsBallLockedToPlayer(ball, hrp, relVel) then
				if shouldEmergencyParry(ball, hrp, relVel, now) then
					bestTTI = math.min(bestTTI, 0)
				end

				local lead = hyperfastProximityLead(relVel.Magnitude, nearby)
				local ratioCap = effectiveRatioCap(relVel.Magnitude, nearby) + pingB
				local ok: boolean, metric: number
				if useRatioTimingInsteadOfGeometric then
					local okStrict, mStrict =
						threatByDistanceOverSpeedMaxRatio(ball, hrp, relVel, maxDistanceOverSpeed + pingB, lead, nearby)
					local okLoose = false
					local mLoose = math.huge
					if useTimingFallback and fallbackRatioBonus > 1e-4 then
						okLoose, mLoose = threatByDistanceOverSpeedMaxRatio(ball, hrp, relVel, ratioCap, lead, nearby)
					end
					ok = okStrict or okLoose
					metric = math.huge
					if okStrict then
						metric = math.min(metric, mStrict)
					end
					if okLoose then
						metric = math.min(metric, mLoose)
			end
		else
					ok, metric = threatTimeToImpactFixed(ball, hrp, relVel)
				end
				if ok and metric < bestTTI then
					bestTTI = metric
				end
			end
		end
	end

	if bestTTI < math.huge then
		TryAutoParry(maxRelSpeed)
	end
end

-- Second pass: Mink Ball AI — looser timing + assembly-heavy velocity (toggle).
local function runMinkBallAIParryScanOnly()
	if not minkBallAIEnabled or not autoParryEnabled then
		return
	end
	if not LockOnSatisfied() then
		return
	end
	local char = Player.Character
	local hrpInst = char and char:FindFirstChild("HumanoidRootPart")
	if not hrpInst or not hrpInst:IsA("BasePart") then
		return
	end
	local hrp = hrpInst
	local now = tick()
	local bestTTI = math.huge
	local maxRelSpeed = 0
	local nearby = countNearbyFighters(hrp)
	local extra = CONFIG.MinkBallAIRatioExtra + getPingRatioBonus() * 0.45

	for ball in pairs(trackedBalls) do
		if ball.Parent and VerifyBall(ball) then
			local relVel = getMinkBallAIRelVelocity(ball, hrp, now)
			maxRelSpeed = math.max(maxRelSpeed, relVel.Magnitude)
			if IsBallLockedToPlayer(ball, hrp, relVel) then
				if shouldEmergencyParry(ball, hrp, relVel, now) then
					bestTTI = math.min(bestTTI, 0)
				end
				local lead = hyperfastProximityLead(relVel.Magnitude, nearby)
				local ratioCap = effectiveRatioCap(relVel.Magnitude, nearby) + extra
				local ok: boolean, metric: number
				if useRatioTimingInsteadOfGeometric then
					local okStrict, mStrict = threatByDistanceOverSpeedMaxRatio(
						ball,
						hrp,
						relVel,
						maxDistanceOverSpeed + extra * 0.35,
						lead,
						nearby
					)
					local okLoose = false
					local mLoose = math.huge
					if useTimingFallback then
						okLoose, mLoose = threatByDistanceOverSpeedMaxRatio(ball, hrp, relVel, ratioCap, lead, nearby)
					end
					ok = okStrict or okLoose
					metric = math.huge
					if okStrict then
						metric = math.min(metric, mStrict)
					end
					if okLoose then
						metric = math.min(metric, mLoose)
					end
				else
					ok, metric = threatTimeToImpactFixed(ball, hrp, relVel)
				end
				if ok and metric < bestTTI then
					bestTTI = metric
				end
			end
		end
	end

	if bestTTI < math.huge then
		TryAutoParry(maxRelSpeed)
	end
end

Player.CharacterAdded:Connect(function(char: Model)
	parryLatchConsumed = false
	triVerts = {}
	triIndex = 1
	scheduleCaptureRespawnAnchorForMovement()
	task.defer(function()
		bindPrimaryBallTargetListener()
		if showVisualizer then
			attachVisualizer(char)
		end
	end)
end)
if Player.Character then
	scheduleCaptureRespawnAnchorForMovement()
	task.defer(function()
		bindPrimaryBallTargetListener()
		if showVisualizer then
			attachVisualizer(Player.Character :: Model)
		end
	end)
end

task.defer(function()
	local ok, err = pcall(buildMinkUI)
	if not ok then
		warn("[MinkBall] buildMinkUI failed — " .. tostring(err))
	end
end)

task.defer(function()
	if showVisualizer then
		ensurePersistentHud()
		local ch = Player.Character
		if ch then
			attachVisualizer(ch :: Model)
		else
			destroyWorldViz()
		end
	end
	scheduleCaptureRespawnAnchorForMovement()
	task.defer(bindPrimaryBallTargetListener)
end)

task.defer(function()
	local n = CONFIG.StartupNotification
	if type(n) == "table" and type(n.Title) == "string" and type(n.Text) == "string" then
		local delay = n.DelayBeforeSeconds
		if type(delay) == "number" and delay > 0 then
			task.wait(delay)
		end
		pcall(function()
			local payload: { [string]: any } = {
				Title = n.Title,
				Text = n.Text,
				Duration = type(n.Duration) == "number" and n.Duration or 8,
				Icon = type(n.Icon) == "string" and n.Icon or nil,
			}
			if type(n.Button1) == "string" then
				payload.Button1 = n.Button1
			end
			StarterGui:SetCore("SendNotification", payload)
		end)
	end
end)

UserInputService.InputBegan:Connect(function(input, gp)
	if gp then
		return
	end
	if input.KeyCode == Enum.KeyCode.Insert or input.KeyCode == Enum.KeyCode.RightShift then
		if minkTogglePanel then
			minkTogglePanel()
		end
	end
end)

RunService.RenderStepped:Connect(function(dt)
	tickVisualizerForCharacter()
	tickWasdTriangle()
	tickMinkChrome(dt)
end)

RunService.Heartbeat:Connect(function(dt: number)
	pruneDeadBallRoots()
	runAutoParryScanOnly()
	minkBallAIScanAccum += dt
	if minkBallAIScanAccum >= CONFIG.MinkBallAIScanIntervalSec then
		minkBallAIScanAccum = 0
		runMinkBallAIParryScanOnly()
	end
end)

RunService.PreSimulation:Connect(function()
	runAutoParryScanOnly()
end)

-- turret system: every part tagged "Turret" becomes an automatic turret
-- one module owns the turrets and their bullets, so a single Heartbeat drives everything
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")

export type Config = {
	range: number,
	damage: number,
	fireDelay: number,
	bulletSpeed: number,
	gravity: number,
	turnSharpness: number,
	heatPerShot: number,
	coolRate: number,
}

type Connection = { disconnect: () -> () }

-- defaults live in one table so a part attribute with the same name can override any of them
local DEFAULTS: Config = {
	range = 90,
	damage = 8,
	fireDelay = 0.25,
	bulletSpeed = 180,
	gravity = 35,
	turnSharpness = 9,
	heatPerShot = 9,
	coolRate = 28,
}

local TAG = "Turret"
local MAX_HEAT = 100
local BULLET_LIFE = 2
local SCAN_DELAY = 0.15

-- every object we create goes in one folder, so one raycast filter can ignore all of them
local runtimeFolder = Instance.new("Folder")
runtimeFolder.Name = "TurretRuntime"
runtimeFolder.Parent = workspace

local Signal = {}
Signal.__index = Signal

-- a small signal keeps game rules (score, sounds) outside of the turret logic
function Signal.new()
	return setmetatable({ _callbacks = {} :: { [any]: (...any) -> () } }, Signal)
end

function Signal.connect(self: any, callback: (...any) -> ()): Connection
	-- a unique table as the key makes disconnecting O(1) without searching
	local key = {}
	self._callbacks[key] = callback
	return {
		disconnect = function()
			self._callbacks[key] = nil
		end,
	}
end

function Signal.fire(self: any, ...: any): ()
	-- task.spawn isolates listeners, so an error in one cannot stop the Heartbeat loop
	for _, callback in self._callbacks do
		task.spawn(callback, ...)
	end
end

local TurretService = {}
TurretService.onElimination = Signal.new()

local turrets: { [BasePart]: any } = {}
local bullets: { any } = {}
local bulletPool: { BasePart } = {}
local started = false

-- shared builder avoids repeating the same property block for heads, barrels and bullets
local function makePart(size: Vector3, color: Color3, material: Enum.Material): Part
	local part = Instance.new("Part")
	part.Size = size
	part.Color = color
	part.Material = material
	-- anchored because we set CFrame ourselves, the physics engine must not fight it
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = false
	part.Parent = runtimeFolder
	return part
end

local function makeParams(base: BasePart): RaycastParams
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = { runtimeFolder, base }
	return params
end

-- finds WHEN a bullet can meet a moving target, so the turret leads instead of trailing
local function interceptTime(offset: Vector3, velocity: Vector3, speed: number): number
	-- from |offset + velocity * t| = speed * t, squared into a*t^2 + b*t + c = 0
	local a = velocity:Dot(velocity) - speed * speed
	local b = 2 * offset:Dot(velocity)
	local c = offset:Dot(offset)
	local direct = offset.Magnitude / speed

	-- a near zero means the equation is no longer quadratic, so aim straight
	if math.abs(a) < 1e-3 then
		return direct
	end

	local discriminant = b * b - 4 * a * c
	if discriminant < 0 then
		return direct
	end

	local root = math.sqrt(discriminant)
	local first = (-b - root) / (2 * a)
	local second = (-b + root) / (2 * a)
	-- negative times are in the past, so take the smallest positive answer
	local low, high = math.min(first, second), math.max(first, second)
	if low > 0 then
		return low
	end
	return if high > 0 then high else direct
end

-- reusing parts avoids creating and destroying an instance for every shot
local function takeBullet(): BasePart
	local part = table.remove(bulletPool)
	if not part then
		part = makePart(Vector3.new(0.25, 0.25, 2), Color3.fromRGB(255, 190, 40), Enum.Material.Neon)
	end
	part.Parent = runtimeFolder
	return part
end

local function releaseBullet(index: number): ()
	local bullet = bullets[index]
	bullet.part.Parent = nil
	table.insert(bulletPool, bullet.part)
	-- swap with the last item: order does not matter and it avoids shifting the array
	bullets[index] = bullets[#bullets]
	bullets[#bullets] = nil
end

local Turret = {}
Turret.__index = Turret

function Turret.new(base: BasePart): any
	local config = table.clone(DEFAULTS)
	for name, default in DEFAULTS :: any do
		local value = base:GetAttribute(name)
		-- type check stops a wrongly typed attribute from breaking the math later
		if type(value) == type(default) then
			(config :: any)[name] = value
		end
	end

	local pivot = base.Position + Vector3.yAxis * (base.Size.Y / 2 + 1)
	local head = makePart(Vector3.new(2, 1.5, 2), Color3.fromRGB(70, 75, 90), Enum.Material.Metal)
	head.CFrame = CFrame.new(pivot)
	local barrel = makePart(Vector3.new(0.5, 0.5, 2.5), Color3.fromRGB(30, 30, 35), Enum.Material.Metal)

	local self = setmetatable({
		base = base,
		config = config,
		head = head,
		barrel = barrel,
		params = makeParams(base),
		target = nil :: Model?,
		heat = 0,
		overheated = false,
		cooldown = 0,
		scanTimer = 0,
	}, Turret)

	self:_placeBarrel()
	return self
end

-- the barrel is positioned relative to the head, so it inherits every rotation
function Turret._placeBarrel(self: any): ()
	-- -Z is forward in Roblox, so a negative offset pushes the barrel out of the front
	self.barrel.CFrame = self.head.CFrame * CFrame.new(0, 0, -2)
end

-- returns the root only for targets that are alive, in range and not behind a wall
function Turret._validRoot(self: any, character: Model?): BasePart?
	if not character or character:GetAttribute("TurretImmune") then
		return nil
	end

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local root = character:FindFirstChild("HumanoidRootPart") :: BasePart?
	if not humanoid or humanoid.Health <= 0 or not root then
		return nil
	end

	local offset = root.Position - self.head.Position
	if offset.Magnitude > self.config.range then
		return nil
	end

	-- the first thing the ray hits must belong to the character, otherwise it is cover
	local hit = workspace:Raycast(self.head.Position, offset, self.params)
	if hit and not hit.Instance:IsDescendantOf(character) then
		return nil
	end
	return root
end

function Turret._findTarget(self: any): Model?
	local best: Model? = nil
	local bestDistance = math.huge
	for _, player in Players:GetPlayers() do
		local root = self:_validRoot(player.Character)
		if root then
			local distance = (root.Position - self.head.Position).Magnitude
			if distance < bestDistance then
				best, bestDistance = player.Character, distance
			end
		end
	end
	return best
end

-- predicts where to point so the arc of the bullet meets the moving target
function Turret._aimPoint(self: any, root: BasePart): Vector3
	local offset = root.Position - self.head.Position
	local velocity = root.AssemblyLinearVelocity
	local t = interceptTime(offset, velocity, self.config.bulletSpeed)
	-- gravity drops the bullet by g*t^2/2, so we aim that much higher to cancel it
	local lift = Vector3.yAxis * (0.5 * self.config.gravity * t * t)
	return root.Position + velocity * t + lift
end

function Turret._fire(self: any): ()
	local direction = self.head.CFrame.LookVector
	local part = takeBullet()
	local origin = self.barrel.Position + direction * 1.5
	part.CFrame = CFrame.lookAt(origin, origin + direction)

	table.insert(bullets, {
		part = part,
		position = origin,
		velocity = direction * self.config.bulletSpeed,
		life = BULLET_LIFE,
		turret = self,
	})

	self.cooldown = self.config.fireDelay
	self.heat += self.config.heatPerShot
	-- overheating is a latch: it only clears at zero, which forces a real pause
	if self.heat >= MAX_HEAT then
		self.overheated = true
		TweenService:Create(self.barrel, TweenInfo.new(0.2), { Color = Color3.fromRGB(255, 80, 30) }):Play()
	end
end

function Turret._cool(self: any, dt: number): ()
	self.heat = math.max(self.heat - self.config.coolRate * dt, 0)
	if self.overheated and self.heat == 0 then
		self.overheated = false
		TweenService:Create(self.barrel, TweenInfo.new(0.4), { Color = Color3.fromRGB(30, 30, 35) }):Play()
	end
end

function Turret.update(self: any, dt: number): ()
	self.cooldown -= dt
	self.scanTimer -= dt
	self:_cool(dt)

	-- searching all players is the expensive part, so it runs a few times per second only
	if self.scanTimer <= 0 then
		self.scanTimer = SCAN_DELAY
		self.target = self:_findTarget()
	end

	local root = self:_validRoot(self.target)
	if not root then
		return
	end

	local goal = CFrame.lookAt(self.head.Position, self:_aimPoint(root))
	-- exponential smoothing gives the same turning feel at any frame rate
	local alpha = 1 - math.exp(-self.config.turnSharpness * dt)
	self.head.CFrame = self.head.CFrame:Lerp(goal, alpha)
	self:_placeBarrel()

	-- the dot product of unit vectors is the cosine of the angle, 0.98 is about 11 degrees
	local aligned = self.head.CFrame.LookVector:Dot(goal.LookVector) > 0.98
	if aligned and self.cooldown <= 0 and not self.overheated then
		self:_fire()
	end
end

function Turret.destroy(self: any): ()
	self.head:Destroy()
	self.barrel:Destroy()
end

local function applyDamage(turret: any, instance: BasePart): ()
	local character = instance:FindFirstAncestorOfClass("Model")
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not character or not humanoid or humanoid.Health <= 0 then
		return
	end
	if character:GetAttribute("TurretImmune") then
		return
	end

	humanoid:TakeDamage(turret.config.damage)
	-- checked after damage because a ForceField can block it completely
	if humanoid.Health <= 0 then
		TurretService.onElimination:fire(Players:GetPlayerFromCharacter(character), turret.base)
	end
end

local function stepBullets(dt: number): ()
	-- iterate backwards so swap-removal never skips an unprocessed bullet
	for index = #bullets, 1, -1 do
		local bullet = bullets[index]
		bullet.life -= dt
		local nextVelocity = bullet.velocity - Vector3.yAxis * bullet.turret.config.gravity * dt
		-- averaging old and new velocity is exact for constant acceleration
		local movement = (bullet.velocity + nextVelocity) * 0.5 * dt
		-- a ray along the whole step stops fast bullets from tunnelling through thin parts
		local hit = workspace:Raycast(bullet.position, movement, bullet.turret.params)

		if hit then
			applyDamage(bullet.turret, hit.Instance)
			releaseBullet(index)
		elseif bullet.life <= 0 then
			releaseBullet(index)
		else
			bullet.position += movement
			bullet.velocity = nextVelocity
			bullet.part.CFrame = CFrame.lookAt(bullet.position, bullet.position + nextVelocity)
		end
	end
end

local function addTurret(instance: Instance): ()
	if instance:IsA("BasePart") and instance:IsDescendantOf(workspace) and not turrets[instance] then
		turrets[instance] = Turret.new(instance)
	end
end

local function removeTurret(instance: Instance): ()
	local turret = turrets[instance :: BasePart]
	if turret then
		turret:destroy()
		turrets[instance :: BasePart] = nil
	end
end

function TurretService.start(): ()
	if started then
		return
	end
	started = true

	-- CollectionService lets builders add turrets by tagging parts, without editing code
	CollectionService:GetInstanceAddedSignal(TAG):Connect(addTurret)
	CollectionService:GetInstanceRemovedSignal(TAG):Connect(removeTurret)
	for _, instance in CollectionService:GetTagged(TAG) do
		addTurret(instance)
	end

	RunService.Heartbeat:Connect(function(dt: number)
		for _, turret in turrets do
			turret:update(dt)
		end
		stepBullets(dt)
	end)
end

return TurretService

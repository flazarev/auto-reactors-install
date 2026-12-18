local startX, startZ, y, configPath = ...
if startX == "run" then
  assert(not y and not configPath, "Укажи X Z Y без слова run или вызови fill.lua run для сохранённого старта")
  configPath, startX, startZ = startZ, nil, nil
elseif not (startX and startZ and y) then
  print("fill.lua run [ПУТЬ_К_CONFIG.LUA]")
  print("fill.lua X Z Y [ПУТЬ_К_CONFIG.LUA]")
  print("Старт как у install.lua: (X, Y+2, Z), лицом на восток, МЭ-интерфейс сзади")
  return
end

configPath = configPath or "/home/reactor_installer/config.lua"
local directory = configPath:match("^(.*/)") or ""
local installer = assert(loadfile(directory .. "install.lua"))
local plan = installer("layout", startX, startZ, y, configPath)
assert(plan, "Обнови install.lua рядом с config.lua, чтобы получить маршрут")
local config = dofile(configPath)

local component = require("component")
assert(component.isAvailable("robot"), "Выполни эту команду на роботе")
assert(component.isAvailable("geolyzer"), "На роботе нужен геолайзер")
assert(component.isAvailable("inventory_controller"), "На роботе нужен контроллер инвентаря")
local robot = require("robot")
local sides = require("sides")
local inventory = component.inventory_controller
local geolyzer = component.geolyzer
local slots = robot.inventorySize()

-- Ряды и обозначения из gribland_reactor_vents.txt.
local rows = {
  ".A.A.A.A.",
  "ACACACACA",
  ".A.A.A.A.",
  "A.A.A.A.A",
  "ACAACAACA",
  ".A.A.A.A.",
}
local items = {A = "IC2:reactorVentGold", C = "IC2:reactorVentSpread"}
local ventTypes = {items.A, items.C}
local reactorSlots = 58 -- 54 слота схемы и четыре служебных слота IC2 2.2.827.
local pattern, ventsPerReactor = {}, {}
for row, line in ipairs(rows) do
  for column = 1, #line do
    local item = items[line:sub(column, column)]
    if item then
      pattern[#pattern + 1] = {slot = (row - 1) * 9 + column, row = row, column = column, item = item}
      ventsPerReactor[item] = (ventsPerReactor[item] or 0) + 1
    end
  end
end

local mover, stopReason
local function stop(message)
  stopReason = message .. ". Робот " .. mover.describe()
  error(stopReason, 0)
end
mover = plan.createMover(robot, plan.startX, plan.startZ, plan.travelY, stop)

local function selectSlot(slot)
  if robot.select(slot) ~= slot then stop("Не удалось выбрать внутренний слот " .. slot) end
end

local function readSlot(side, slot)
  local stack, reason = inventory.getStackInSlot(side, slot)
  if not stack and reason then return nil, tostring(reason) end
  return stack
end

local function correct(stack, cell)
  return stack and stack.name == cell.item and stack.size == 1
end

local function conflict(cell, stack)
  return ("ряд %d, столбец %d: нужен %s, найден %s ×%d")
    :format(cell.row, cell.column, cell.item, stack.name, stack.size)
end

local function snapshot()
  if not inventory.getAllStacks then return end
  local ok, stacks = pcall(function()
    local stacks = inventory.getAllStacks(sides.down)
    return stacks and stacks.getAll()
  end)
  -- getAll() нумерует слоты с нуля и возвращает пустые таблицы для пустых слотов.
  if ok and type(stacks) == "table" and type(stacks[0]) == "table"
    and type(stacks[reactorSlots - 1]) == "table" then return stacks end
end

local function inspect()
  local cover, reason = geolyzer.analyze(sides.down)
  if not cover or not cover.name then stop(reason or "Геолайзер не прочитал блок снизу") end
  if cover.name ~= config.chamber.block or cover.metadata ~= config.chamber.meta then
    return nil, "нет верхней камеры", true
  end
  print("Верхняя камера найдена. Проверяю доступ к инвентарю.")
  local size, failure = inventory.getInventorySize(sides.down)
  if size ~= reactorSlots then
    return nil, "недоступен полный инвентарь реактора IC2 (" .. tostring(failure or size) .. ")"
  end

  print(("Проверяю %d ячеек схемы охлаждения."):format(#pattern))
  local contents = snapshot()
  if not contents then print("Читаю ячейки по одной.") end
  local pending = {}
  for i, cell in ipairs(pattern) do
    local stack, err
    if contents then
      stack = contents[cell.slot - 1]
      if stack and not stack.name then stack = nil end
    else
      if i > 1 and (i - 1) % 10 == 0 then print(("Проверено ячеек %d/%d."):format(i - 1, #pattern)) end
      stack, err = readSlot(sides.down, cell.slot)
      if err then return nil, "не удалось прочитать слот " .. cell.slot .. " (" .. err .. ")" end
    end
    if not stack then
      pending[#pending + 1] = cell
    elseif not correct(stack, cell) then
      return nil, conflict(cell, stack)
    end
  end
  return pending
end

local function sameStack(first, second)
  return first and second and first.name == second.name and first.damage == second.damage
    and first.size == second.size
end

local function internalStock(rejectedSlots)
  local stock, empty = {[items.A] = 0, [items.C] = 0}, {}
  local sources = {[items.A] = {}, [items.C] = {}}
  for slot = 1, slots do
    local stack = inventory.getStackInInternalSlot(slot)
    if not stack then
      empty[#empty + 1] = slot
    elseif sources[stack.name] and not sameStack(stack, rejectedSlots and rejectedSlots[slot]) then
      local matches = sources[stack.name]
      matches[#matches + 1] = slot
      stock[stack.name] = stock[stack.name] + stack.size
    end
  end
  return stock, empty, sources
end

local function neededTypes(needed)
  local names = {}
  if (needed[items.A] or 0) > 0 then names[#names + 1] = "улучшенные" end
  if (needed[items.C] or 0) > 0 then names[#names + 1] = "компонентные" end
  return table.concat(names, " и ")
end

local function takeVents(needed, slotBudget, rejectedSlots)
  mover.park()
  mover.face(2)
  local size = inventory.getInventorySize(sides.front)
  if not size then
    mover.face(0)
    return nil, "МЭ-интерфейс за стартовой точкой не доступен как инвентарь"
  end
  local stock, destinations = internalStock(rejectedSlots)
  slotBudget = math.min(slotBudget or slots, #destinations)
  if slotBudget == 0 then
    mover.face(0)
    return nil, "Нет свободных слотов для теплоотводов"
  end

  local required, waiting = {}, 0
  for _, item in ipairs(ventTypes) do
    if (needed[item] or 0) > 0 and stock[item] == 0 and waiting < slotBudget then
      required[item] = 1
      waiting = waiting + 1
    end
  end
  local loaded, idle, waitPolls, nextSlot = 0, 0, 0, 1
  local remaining = (needed[items.A] or 0) + (needed[items.C] or 0)
  while remaining > 0 and nextSlot <= slotBudget and idle < 4 do
    local before = loaded
    for source = 1, size do
      if nextSlot > slotBudget or remaining == 0 then break end
      local offered, err = readSlot(sides.front, source)
      if err then stop("Не удалось прочитать МЭ-интерфейс (" .. err .. ")") end
      local requested = offered and needed[offered.name] or 0
      if requested > 0 and (waiting == 0 or required[offered.name]) then
        local destination = destinations[nextSlot]
        if robot.count(destination) ~= 0 then stop("Содержимое инвентаря робота изменилось во время загрузки") end
        selectSlot(destination)
        inventory.suckFromSlot(sides.front, source, math.min(requested, offered.size))
        local received = inventory.getStackInInternalSlot(destination)
        if received then
          if received.name ~= offered.name or received.size > requested then
            stop("Содержимое МЭ-интерфейса изменилось во время загрузки")
          end
          loaded = loaded + received.size
          remaining = remaining - received.size
          needed[offered.name] = requested - received.size
          nextSlot = nextSlot + 1
          if required[offered.name] then
            required[offered.name] = nil
            waiting = waiting - 1
            waitPolls = 0
          end
        end
      end
    end
    if waiting > 0 then
      if waitPolls % 5 == 0 then print("Жду у МЭ-интерфейса теплоотводы: " .. neededTypes(required) .. ".") end
      waitPolls = waitPolls + 1
      os.sleep(2)
    else
      idle = loaded > before and 0 or idle + 1
      if idle > 0 and idle < 4 then os.sleep(0.5) end
    end
  end
  mover.face(0)
  if loaded == 0 then
    return nil, ("МЭ-интерфейс не выдал теплоотводы. Нужно улучшенных %d, компонентных %d")
      :format(needed[items.A] or 0, needed[items.C] or 0)
  end
  return loaded
end

local function loadInitialStock()
  local stock, empty, sources = internalStock()
  local free = #empty
  local carried = stock[items.A] + stock[items.C]
  if free == 0 and carried == 0 then stop("Нет свободных слотов для теплоотводов") end
  if free > 0 then
    -- Один свободный слот позволяет дозагрузить другой тип у частично заполненного реактора.
    local budget = free > 2 and free - 1 or free
    local capacity = carried + budget
    local componentTarget = math.min(ventsPerReactor[items.C], math.ceil(capacity * ventsPerReactor[items.C] / #pattern))
    local advancedTarget = math.min(ventsPerReactor[items.A], capacity - componentTarget)
    local needed = {
      [items.A] = math.max(0, advancedTarget - stock[items.A]),
      [items.C] = math.max(0, componentTarget - stock[items.C]),
    }
    if capacity == 1 then needed[items.A] = 1 end
    if needed[items.A] + needed[items.C] > 0 then
      local loaded, reason = takeVents(needed, budget)
      if not loaded then
        if carried == 0 then stop(reason) end
        print("Пополнение на старте: " .. reason)
      end
      stock, empty, sources = internalStock()
    end
  end
  print(("Перед выездом в роботе улучшенных %d, компонентных %d."):format(stock[items.A], stock[items.C]))
  for _, item in ipairs(ventTypes) do
    local matches = sources[item]
    if #matches > 0 then print(("%s в слотах %s."):format(item, table.concat(matches, ", "))) end
  end
end

local function confirmPlacement(cell, attempts, fail)
  for attempt = 1, attempts do
    local stack, readError = readSlot(sides.down, cell.slot)
    if correct(stack, cell) then return true end
    if stack then fail(conflict(cell, stack)) end
    if attempt == attempts then return false, readError end
    os.sleep(0.25)
  end
end

local function placeVent(cell, available, rejectedSlots, fail)
  local candidates, lastAttempt = 0, "ранее проверенные предметы остались в тех же слотах"
  for i, source in ipairs(available) do
    local vent = inventory.getStackInInternalSlot(source)
    if not vent or vent.name ~= cell.item then fail("инвентарь робота изменился во время выкладки") end
    if not sameStack(vent, rejectedSlots[source]) then
      candidates = candidates + 1
      selectSlot(source)
      local accepted, failure = inventory.dropIntoSlot(sides.down, cell.slot, 1)
      local verified, readError = confirmPlacement(cell, accepted and 3 or 1, fail)
      if verified then
        if accepted and vent.size == 1 then table.remove(available, i) end
        return accepted and 1 or 0
      end

      lastAttempt = ("слот робота %d, метаданные %s, ответ %s")
        :format(source, tostring(vent.damage), tostring(readError or failure or "ячейка осталась пустой"))
      local after = inventory.getStackInInternalSlot(source)
      if accepted or readError or not sameStack(vent, after) then
        fail(("ряд %d, столбец %d: перенос %s не подтверждён (%s)")
          :format(cell.row, cell.column, cell.item, lastAttempt))
      end
      if candidates == 1 and i < #available then
        print(("Ячейка отклонила теплоотвод из слота %d. Пробую другой того же типа."):format(source))
      end
      rejectedSlots[source] = vent
    end
  end
  return nil, ("ряд %d, столбец %d пуст. Реактор не принял %s из проверенных слотов (%d). Последняя попытка: %s")
    :format(cell.row, cell.column, cell.item, candidates, lastAttempt)
end

local function placeBatch(pending, alreadyPlaced, rejectedCells, fail)
  local needed, batch = {}, 0
  local _, _, sources = internalStock()
  print(("Пустых ячеек %d. Выкладываю теплоотводы из инвентаря."):format(#pending))
  for index, cell in ipairs(pending) do
    local available = sources[cell.item]
    if #available > 0 then
      local stack, reason = readSlot(sides.down, cell.slot)
      if reason then fail("не удалось прочитать слот " .. cell.slot .. " (" .. reason .. ")") end
      if not stack then
        if batch == 0 then print(("Ставлю первый теплоотвод порции, ряд %d, столбец %d."):format(cell.row, cell.column)) end
        local rejectedSlots = rejectedCells[cell.slot] or {}
        local added, rejection = placeVent(cell, available, rejectedSlots, fail)
        if next(rejectedSlots) then rejectedCells[cell.slot] = rejectedSlots end
        if not added then
          local replacements = 0
          for i = index, #pending do
            if pending[i].item == cell.item then replacements = replacements + 1 end
          end
          return batch, {[cell.item] = replacements}, cell, rejection
        end
        if added > 0 then
          batch = batch + added
          if batch % 5 == 0 then print(("Выложено на реактор %d теплоотводов."):format(alreadyPlaced + batch)) end
        end
      elseif not correct(stack, cell) then
        fail(conflict(cell, stack))
      end
    else
      needed[cell.item] = (needed[cell.item] or 0) + 1
    end
  end
  return batch, needed
end

local function recheckCurrent(fail)
  for attempt = 1, 3 do
    local pending, reason = inspect()
    if pending then return pending end
    if attempt == 3 then fail(reason) end
    print("Повторяю проверку текущего реактора. " .. reason)
    os.sleep(0.5)
  end
end

local function fillReactor(target, index)
  local name = ("Реактор %d (%d, %d, %d)"):format(index, target.x, plan.y, target.z)
  local function fail(reason)
    stop(name .. " остался незавершённым. " .. reason)
  end

  mover.moveTo(target.x, target.z)
  print(name .. ". Проверяю верхнюю камеру.")
  local pending, reason, missing = inspect()
  if not pending then return 0, reason, missing end

  local placed, replacements, rejectedCells = 0, {}, {}
  while #pending > 0 do
    local previous = #pending
    local batch, needed, rejectedCell, rejection = placeBatch(pending, placed, rejectedCells, fail)
    placed = placed + batch
    if rejectedCell then
      if replacements[rejectedCell.slot] then fail(rejection .. ". Замена из МЭ-интерфейса тоже отклонена") end
      replacements[rejectedCell.slot] = true
      print(("Ряд %d, столбец %d. Еду за заменой для отклонённого теплоотвода.")
        :format(rejectedCell.row, rejectedCell.column))
    end
    local replenishing = next(needed) ~= nil
    if replenishing then
      print(name .. ". Еду к МЭ-интерфейсу за теплоотводами: " .. neededTypes(needed) .. ".")
      local loaded, reason = takeVents(needed, nil, rejectedCell and rejectedCells[rejectedCell.slot])
      if not loaded then fail(reason) end
      print("Возвращаюсь к той же точке. " .. name .. ".")
      mover.moveTo(target.x, target.z)
    else
      print(name .. ". Сверяю все ячейки перед выездом.")
    end

    pending = recheckCurrent(fail)
    if #pending >= previous and (not replenishing or batch > 0) then
      fail(("после выкладки осталось пустых ячеек %d"):format(#pending))
    end
  end
  return placed
end

local function run()
  if plan.usingSaved then
    print("Беру стартовую точку из progress.log.")
    mover.face(2)
    local size = inventory.getInventorySize(sides.front)
    mover.face(0)
    if not size then stop("На старте не найден МЭ-интерфейс. Верни робота на сохранённую точку лицом на восток") end
  end
  print(("Старт (%d, %d, %d), лицом на восток. Выкладка схемы охлаждения.")
    :format(plan.startX, plan.travelY, plan.startZ))
  loadInitialStock()
  if plan.rememberStart then plan.rememberStart() end
  local index, ready, missing, skipped, placed = 0, 0, 0, 0, 0
  for _, group in ipairs(plan.groups) do
    for _, target in ipairs(group.targets) do
      index = index + 1
      local added, reason, absent = fillReactor(target, index)
      placed = placed + added
      if reason then
        if absent then missing = missing + 1 else skipped = skipped + 1 end
      else
        ready = ready + 1
      end
      print(("Реактор %d (%d, %d, %d) %s"):format(index, target.x, plan.y, target.z,
        reason and ("пропуск, " .. reason) or ("схема готова, добавлено " .. added)))
    end
  end
  mover.park()
  print(("Готово схем %d. Без верхней камеры %d. Других пропусков %d. Поставлено теплоотводов %d.")
    :format(ready, missing, skipped, placed))
end

local ok, failure = pcall(run)
if not ok then
  if not stopReason or failure ~= stopReason then error(failure, 0) end
  io.stderr:write(stopReason, "\n")
  return false, stopReason
end

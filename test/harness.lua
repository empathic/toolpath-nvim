-- Minimal test harness for toolpath.nvim
-- Usage: local T = require("test.harness")  /  T.test("name", fn)  /  os.exit(T.run())

local T = {}

local tests = {}

function T.test(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

function T.eq(a, b, msg)
  if type(a) == "table" and type(b) == "table" then
    local ok, err = T._table_eq(a, b, "")
    if not ok then
      error((msg and (msg .. ": ") or "") .. err, 2)
    end
    return
  end
  if a ~= b then
    error((msg and (msg .. ": ") or "")
      .. "expected " .. tostring(a) .. " == " .. tostring(b), 2)
  end
end

function T._table_eq(a, b, path)
  if type(a) ~= type(b) then
    return false, path .. ": type mismatch (" .. type(a) .. " vs " .. type(b) .. ")"
  end
  if type(a) ~= "table" then
    if a ~= b then
      return false, path .. ": " .. tostring(a) .. " ~= " .. tostring(b)
    end
    return true
  end
  for k, v in pairs(a) do
    local ok, err = T._table_eq(v, b[k], path .. "." .. tostring(k))
    if not ok then return false, err end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false, path .. "." .. tostring(k) .. ": unexpected key in second table"
    end
  end
  return true
end

function T.run()
  local passed, failed = 0, 0
  for _, t in ipairs(tests) do
    local ok, err = pcall(t.fn)
    if ok then
      passed = passed + 1
      print("PASS " .. t.name)
    else
      failed = failed + 1
      print("FAIL " .. t.name .. ": " .. tostring(err))
    end
  end
  print(string.format("\n%d passed, %d failed", passed, failed))
  return failed > 0 and 1 or 0
end

return T

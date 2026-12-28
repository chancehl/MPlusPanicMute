local helper = require("spec.spec_helper")

local function rowActions(page)
  local actions = {}
  for i, row in ipairs(page.rows) do
    actions[i] = row.action
  end
  return actions
end

describe("options page", function()
  it("offers a key-binding row for each action", function()
    local env = helper.bootstrap()

    assert.equal(1, #env.optionsPages)
    assert.equal("M+ Panic Mute", env.optionsPages[1].name)
    assert.same(
      { "Mute current party", "Clear party mutes", "Clear entire ignore list" },
      rowActions(env.optionsPages[1])
    )
  end)

  it("is registered only once across zone and roster changes", function()
    local env = helper.bootstrap()

    env:fireEvent("PLAYER_ENTERING_WORLD")
    env:fireEvent("GROUP_ROSTER_UPDATE")

    assert.equal(1, #env.optionsPages)
  end)

  it("skips an action the client has no binding for", function()
    local env = helper.bootstrap({ login = false })
    table.remove(env.bindings, 3)
    env:fireEvent("PLAYER_LOGIN")

    assert.same({ "Mute current party", "Clear party mutes" }, rowActions(env.optionsPages[1]))
  end)
end)

describe("bound keys", function()
  it("mute and then unmute the current party", function()
    local env = helper.bootstrap({
      group = { "Bob-Illidan", "Amy-Area52" },
      ignores = { "Troll-Stormrage" },
    })

    env:pressBinding("Mute current party")
    env:resolveIgnores()
    assert.same({ "amy-area52", "bob", "troll-stormrage" }, helper.sortedIgnores(env))

    env:pressBinding("Clear party mutes")
    assert.same({ "troll-stormrage" }, helper.sortedIgnores(env))
  end)

  it("clear the whole ignore list, tracked or not, outside a party", function()
    local env = helper.bootstrap({ ignores = { "Bob-Illidan", "Troll-Stormrage" } })

    env:pressBinding("Clear entire ignore list")

    assert.same({}, env:ignoreList())
    assert.equal("M+ Mute: Cleared 2 ignore(s).", env:lastChat())
  end)
end)

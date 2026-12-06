local assdraw = require "mp.assdraw"
local input = require "mp.input"
local update_dialog = require "src.ui.components.update_dialog"

local prompt_actions = {}

-- the console scales with the window like the OSD
local function console_scale(height)
  return mp.get_property_native("osd-scale-by-window") and height / 720 or
    (mp.get_property_number("display-hidpi-scale") or 1)
end

-- asks for text with mpv's console, its line moved in from the edges to fit
-- the pill; options is runtime.input_prompt meanwhile
function prompt_actions.open(options, runtime, dp, set_active)
  local scale = console_scale(runtime.viewport.h)
  local x, y = mp.get_property_number("osd-margin-x"), mp.get_property_number("osd-margin-y")
  mp.set_property_number("osd-margin-x", math.ceil(dp(40) / scale))
  mp.set_property_number("osd-margin-y", math.ceil(dp(45) / scale - 12))
  options.text = options.default_text or ""
  -- reopened in place to move the cursor; the earlier one's closing is ignored
  local opens = 0
  function options.move_cursor(position)
    opens = opens + 1
    local this = opens
    input.get({
      prompt = options.prompt, default_text = options.text,
      cursor_position = position, submit = options.submit,
      edited = function(text) options.text = text end,
      opened = function() runtime.input_prompt = options; set_active(true) end,
      closed = function()
        if this ~= opens then return end
        runtime.input_prompt = nil
        mp.set_property_number("osd-margin-x", x)
        mp.set_property_number("osd-margin-y", y)
        set_active(false)
      end
    })
  end
  options.move_cursor()
end

-- a pill behind the console's line, with Cancel and Search (or Save) beside
-- it so the prompt can be finished with the mouse too
function prompt_actions.new(services)
  local ui, state = services.ui, services.state
  local dp, Rect = ui.dp, ui.Rect
  local node = {modifier = ui.Modifier()}
  node.cancel = update_dialog.action(services, "prompt-cancel", "Cancel", input.terminate)
  node.submit = update_dialog.action(services, "prompt-submit", "", function()
    local prompt = state.input_prompt
    if prompt then input.terminate(); prompt.submit(prompt.text) end
  end, true)
  -- the controls are hidden meanwhile; show the hover anyway
  node.cancel.modifier.ignore_controller_fade = true
  node.submit.modifier.ignore_controller_fade = true
  -- the console draws its text at z 0, under the OSC's layers
  local field = mp.create_osd_overlay("ass-events")
  field.z = -1

  -- a press in the text puts the cursor there: the console has no mouse, so
  -- its line is measured to find the pressed character
  local measure = mp.create_osd_overlay("ass-events")
  measure.compute_bounds, measure.hidden = true, true
  local function width(text)
    -- a mark at the end, as a trailing space has no width of its own
    measure.data = "{\\fs24\\bord0\\fsp0\\q2}" ..
      (mp.command_native({"escape-ass", text .. "|"}) or text)
    local box = measure:update()
    return box and box.x1 and box.x1 - box.x0 or 0
  end
  local function place_cursor()
    local prompt, w, h = state.input_prompt, state.viewport.w, state.viewport.h
    if not prompt or state.pointer.x > w - node.place.x - dp(228) then return end
    local scale = console_scale(h)
    measure.res_x, measure.res_y = w / scale, h / scale
    -- the prompt, a space and the text, from the left margin
    local target = state.pointer.x / scale -
      (mp.get_property_number("osd-margin-x") or 25) + width("")
    local line, done = prompt.prompt .. " ", ""
    local before = width(line)
    for char in prompt.text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
      local after = width(line .. done .. char)
      if target < (before + after) / 2 then break end
      done, before = done .. char, after
    end
    prompt.move_cursor(#done + 1)
  end
  -- the whole bar takes the mouse, so a press on it doesn't reach the video
  node.area = {draw = function() end, measure = function(_, parent) return parent end,
    modifier = ui.Modifier():pointerArea({name = "prompt-field", on_press = place_cursor})}

  function node:measure(parent) return parent end
  function node:draw(ass, bounds)
    local prompt, shown = state.input_prompt, state.prompt_reveal.value
    if prompt then self.submit.label = prompt.action end
    if not prompt and shown <= 0.001 then
      if field.data ~= "" then field.data = ""; field:remove() end
      return
    end
    -- around the console's line (its 24-unit font sits on the OSD margins);
    -- kept while the pills leave
    local w, h, bar_h = bounds.w, bounds.h, dp(58)
    if prompt or not self.place then
      local scale = console_scale(h)
      local lift = ((mp.get_property_native("user-data/osc/margins") or {}).b or 0) * h
      self.place = {
        x = (mp.get_property_number("osd-margin-x") or 25) * scale - dp(24),
        y = h - lift - ((mp.get_property_number("osd-margin-y") or 22) + 12) * scale - bar_h / 2
      }
    end
    local x, y = self.place.x, self.place.y
    ui.draw_node(self.area, ass, Rect({x = x, y = y, w = w - x * 2, h = bar_h}))
    -- they come and go like the controls (controls_animation)
    local style = services.config.opts.controls_animation
    local opacity = style == "fade" and ui.clamp(shown, 0, 1) or 1
    if style == "slide" then y = y + (1 - shown) * (h - y) end
    local buttons_x, fill = w - x - dp(220), ui.alpha(opacity)

    local behind = assdraw.ass_new()
    ui.grow(Rect({x = x, y = y, w = buttons_x - dp(8) - x, h = bar_h}), "left", shown, function()
      ui.draw_box(behind, x, y, buttons_x - dp(8), y + bar_h, bar_h / 2, "#111416", fill, true)
    end)
    if field.data ~= behind.text or field.res_x ~= w or field.res_y ~= h then
      field.data, field.res_x, field.res_y = behind.text, w, h
      field:update()
    end
    self.cancel.opacity, self.submit.opacity = opacity, opacity
    ui.grow(Rect({x = buttons_x, y = y, w = dp(220), h = bar_h}), "right", shown, function()
      ui.draw_box(ass, buttons_x, y, w - x, y + bar_h, bar_h / 2, "#111416", fill, true)
      ui.draw_node(self.cancel, ass, Rect({x = buttons_x + dp(8), y = y + dp(8), w = dp(92), h = dp(42)}))
      ui.draw_node(self.submit, ass, Rect({x = buttons_x + dp(108), y = y + dp(8), w = dp(104), h = dp(42)}))
    end)
  end
  return node
end

return prompt_actions

-- Typeless (typeless-omarchy). Installed to ~/.config/hypr/typeless.lua and
-- loaded with require("hypr.typeless") from hyprland.lua.

-- Floating bar: a transparent 750x500 XWayland canvas that Typeless positions
-- itself (bottom-centre) with the pill drawn inside, so no move rule. Keep it
-- on every workspace, undecorated, out of focus, default opacity, and out of
-- the compositor's blur: the canvas is transparent, so blurring it frosts the
-- whole 750x500 rectangle over whatever is behind it.
--
-- no_focus is also what keeps the rest of the transparent canvas click-through:
-- Hyprland hit-tests XWayland windows by their full window box, so without it
-- the whole 750x500 canvas swallows clicks while the bar is visible. The timer
-- below temporarily clears no_focus only while the pointer is over the actual
-- pill, which keeps the Done / Dismiss buttons clickable without locking the
-- mouse everywhere else.
o.window({ class = "^Typeless-floating-bar$" }, {
  float = true,
  pin = true,
  decorate = false,
  no_shadow = true,
  no_blur = true,
  no_focus = true,
  no_follow_mouse = true,
  tag = "-default-opacity",
})

-- Virtual key from typeless-mic-button (the USB mic's mute button). Typeless
-- reads it straight from /dev/input; keep it away from apps.
hl.device({ name = "typeless-mic-button", enabled = false })

-- Clicking the floating bar makes it the active window for the click. Restore
-- the previous window immediately so the transcript is still pasted into the
-- app that was focused when dictation started.
local BAR_CLASS = "Typeless-floating-bar"
local previous_window = nil
hl.on("window.active", function(window)
  if not window then
    return
  end
  if window.class == BAR_CLASS then
    if previous_window and hl.get_window("address:" .. previous_window.address) then
      hl.dispatch(hl.dsp.focus({ window = "address:" .. previous_window.address }))
    end
  else
    previous_window = window
  end
end)

-- Hitbox around the pill at the bottom centre of the floating-bar window:
-- 240px wide and 72px tall, which covers the pill in every state including the
-- countdown. The bar window itself is 750x500.
local BAR_HITBOX_HALF_WIDTH = 120
local BAR_HITBOX_HEIGHT = 72
local last_bar_address = nil
local last_inside = nil

local function update_bar_input()
  local bars = hl.get_windows({ class = BAR_CLASS })
  local bar = bars[1]
  if not bar then
    last_bar_address = nil
    last_inside = nil
    return
  end

  local cursor = hl.get_cursor_pos()
  local inside = false
  if cursor then
    local center_x = bar.at.x + bar.size.x / 2
    local bottom = bar.at.y + bar.size.y
    inside = cursor.x >= center_x - BAR_HITBOX_HALF_WIDTH
      and cursor.x <= center_x + BAR_HITBOX_HALF_WIDTH
      and cursor.y >= bottom - BAR_HITBOX_HEIGHT
      and cursor.y <= bottom
  end

  if bar.address == last_bar_address and inside == last_inside then
    return
  end
  last_bar_address = bar.address
  last_inside = inside
  hl.dispatch(hl.dsp.window.set_prop({
    prop = "no_focus",
    value = inside and "0" or "1",
    window = "address:" .. bar.address,
  }))
end

local bar_input_timer = hl.timer(update_bar_input, { timeout = 50, type = "repeat" })

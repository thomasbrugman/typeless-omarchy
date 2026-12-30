-- Typeless (typeless-omarchy). Installed to ~/.config/hypr/typeless.lua and
-- loaded with require("hypr.typeless") from hyprland.lua.

-- Floating bar: a transparent 750x500 XWayland canvas that Typeless positions
-- itself (bottom-centre) with the pill drawn inside, so no move rule. Keep it
-- on every workspace, undecorated, out of focus, default opacity, and out of
-- the compositor's blur: the canvas is transparent, so blurring it frosts the
-- whole 750x500 rectangle over whatever is behind it.
--
-- Do NOT use no_focus here: Hyprland's no_focus rule also removes the window
-- from pointer hit-testing, so the bar's Done and Dismiss buttons never receive
-- clicks (the waveform still animates because it is drawn by Typeless). Use
-- no_follow_mouse instead so hovering the bar does not pull focus, and hand
-- focus back to the previous window right after a click activates the bar.
o.window({ class = "^Typeless-floating-bar$" }, {
  float = true,
  pin = true,
  decorate = false,
  no_shadow = true,
  no_blur = true,
  no_follow_mouse = true,
  tag = "-default-opacity",
})

-- Virtual key from typeless-mic-button (the USB mic's mute button). Typeless
-- reads it straight from /dev/input; keep it away from apps.
hl.device({ name = "typeless-mic-button", enabled = false })

-- Clicking the floating bar briefly makes it the active window (Hyprland has
-- no "pointer input but no keyboard focus" window rule). Restore the previous
-- window immediately so the transcript is still pasted into the app that was
-- focused when dictation started.
local previous_window = nil
hl.on("window.active", function(window)
  if not window then
    return
  end
  if window.class == "Typeless-floating-bar" then
    if previous_window and hl.get_window("address:" .. previous_window.address) then
      hl.dispatch(hl.dsp.focus({ window = "address:" .. previous_window.address }))
    end
  else
    previous_window = window
  end
end)

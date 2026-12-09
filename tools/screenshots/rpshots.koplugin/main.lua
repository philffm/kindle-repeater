-- Screenshot helper for the README. Only active when RP_SHOT is set; make.sh installs and removes it.
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen

local Shots = WidgetContainer:extend{ name = "rpshots" }

function Shots:init()
    local out = os.getenv("RP_SHOT")
    if not out or Shots.started then return end
    Shots.started = true
    UIManager:scheduleIn(1.5, function() self.ui.repeater:open() end)
    if os.getenv("RP_SCENE") == "options" then
        UIManager:scheduleIn(3, function()
            for _, w in ipairs(UIManager._window_stack) do
                if w.widget.openOptions then w.widget:openOptions() end
            end
        end)
    end
    UIManager:scheduleIn(4.5, function()
        UIManager:setDirty("all", "full")
        UIManager:scheduleIn(1.5, function()
            Screen:shot(out)
            UIManager:quit()
        end)
    end)
end

return Shots

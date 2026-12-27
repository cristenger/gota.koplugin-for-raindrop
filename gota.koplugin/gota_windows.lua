-- UIManager owns the stack. Keep references only while a Gota window is on
-- it, including when Back, a swipe or the title bar closes the native widget.
local UIManager = require("ui/uimanager")
local Windows = {}

function Windows.show(owner, name, widget)
    if owner and owner.widgets then
        local current = owner.widgets[name]
        if current and current ~= widget then UIManager:close(current) end
        owner.widgets[name] = widget
        local onCloseWidget = widget.onCloseWidget
        function widget:onCloseWidget(...)
            if owner.widgets[name] == self then owner.widgets[name] = nil end
            if onCloseWidget then return onCloseWidget(self, ...) end
        end
    end
    UIManager:show(widget)
    return widget
end

return Windows

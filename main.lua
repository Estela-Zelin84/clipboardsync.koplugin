--[[--
Bidirectional clipboard sync between KOReader and your phone/computer
using ntfy.sh (or a self-hosted ntfy instance).

No companion app or server required — both devices act as HTTP clients
to the ntfy relay service. Works over any network (not just LAN).

Setup:
  1. Pick a hard-to-guess topic name (e.g. "my-clip-a7x9k2")
  2. On your phone: install the ntfy app, subscribe to <topic>-k2p
     to receive text from KOReader. Create a shortcut that POSTs
     clipboard text to https://ntfy.sh/<topic>-p2k to send to KOReader.
  3. In KOReader: set the same topic name in Settings.

@module koplugin.ClipboardSync
--]]--
local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

-- JSON decoder (try rapidjson first, then json)
local json_decoder
local ok, mod = pcall(require, "rapidjson")
if ok then
    json_decoder = mod
else
    ok, mod = pcall(require, "json")
    if ok then
        json_decoder = mod
    end
end

local ClipboardSync = WidgetContainer:extend{
    name = "clipboardsync",
    is_doc_only = false,
}

-- Settings file path
local settings_file = DataStorage:getSettingsDir() .. "/clipboardsync.lua"

-- Default configuration
local DEFAULT_SERVER = "https://ntfy.sh"
local DEFAULT_TOPIC  = ""

------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------

function ClipboardSync:init()
    self:loadSettings()
    if self.document then
        self:addToHighlightDialog()
    end
    self.ui.menu:registerToMainMenu(self)
end

function ClipboardSync:loadSettings()
    if not self.settings_obj then
        self.settings_obj = LuaSettings:open(settings_file)
    end
    self.settings = self.settings_obj:readSetting("settings", {})
    if not self.settings.ntfy_server then
        self.settings.ntfy_server = DEFAULT_SERVER
    end
    if not self.settings.topic then
        self.settings.topic = DEFAULT_TOPIC
    end
    self.ntfy_server = self.settings.ntfy_server
    self.topic       = self.settings.topic
end

function ClipboardSync:onFlushSettings()
    if self.updated then
        self.settings_obj:saveSetting("settings", self.settings)
        self.settings_obj:flush()
        self.updated = nil
    end
end

------------------------------------------------------------------------
-- Topic helpers
------------------------------------------------------------------------

--- Kindle → Phone topic
function ClipboardSync:getPushTopic()
    return self.topic .. "-k2p"
end

--- Phone → Kindle topic
function ClipboardSync:getPullTopic()
    return self.topic .. "-p2k"
end

--- Strip trailing slashes from server URL
function ClipboardSync:getServerBase()
    return (self.ntfy_server or ""):gsub("/+$", "")
end

------------------------------------------------------------------------
-- Network helpers
------------------------------------------------------------------------

function ClipboardSync:doWhenConnected(callback)
    if NetworkMgr:isConnected() then
        callback()
        return
    end
    if NetworkMgr.runWhenConnected then
        NetworkMgr:runWhenConnected(callback)
    else
        UIManager:show(InfoMessage:new{
            text = _("Please connect to WiFi first."),
            timeout = 3,
        })
    end
end

--- Pick the right HTTP module based on URL scheme.
function ClipboardSync:getHttpModule(url)
    if url:match("^https://") then
        return require("ssl.https")
    end
    return require("socket.http")
end

--- Perform an HTTP request.
-- @string url     Full URL
-- @string method  "GET" or "POST"
-- @string body    Request body (POST only)
-- @treturn number HTTP status code, or nil on failure
-- @treturn string Response body, or error message
function ClipboardSync:httpRequest(url, method, body)
    logger.dbg("ClipboardSync:", method, url)

    socketutil:set_timeout(5, 15)

    local response_chunks = {}
    local request = {
        url     = url,
        method  = method,
        sink    = socketutil.table_sink(response_chunks),
        headers = {},
    }

    if body then
        request.headers["Content-Type"]   = "text/plain; charset=utf-8"
        request.headers["Content-Length"] = tostring(#body)
        request.source = ltn12.source.string(body)
    end

    local http_mod = self:getHttpModule(url)
    local ok, code_or_err = http_mod.request(request)
    socketutil:reset_timeout()

    if not ok then
        logger.warn("ClipboardSync: request failed:", code_or_err)
        return nil, code_or_err or "unknown error"
    end

    return code_or_err, table.concat(response_chunks)
end

------------------------------------------------------------------------
-- Core actions
------------------------------------------------------------------------

--- Push text to the phone via ntfy (Kindle → Phone).
function ClipboardSync:pushToPhone(text)
    if not text or text == "" then
        UIManager:show(InfoMessage:new{
            text = _("No text to send."),
            timeout = 3,
        })
        return
    end

    if not self.topic or self.topic == "" then
        self:showNoTopicError()
        return
    end

    local url  = self:getServerBase() .. "/" .. self:getPushTopic()
    local code, err = self:httpRequest(url, "POST", text)

    if code == 200 then
        UIManager:show(InfoMessage:new{
            text = _("Sent to device."),
            timeout = 3,
        })
    else
        self:showError(code, err)
    end
end

--- Pull the latest clipboard from the phone via ntfy (Phone → Kindle).
function ClipboardSync:pullFromPhone()
    if not self.topic or self.topic == "" then
        self:showNoTopicError()
        return
    end

    -- poll=1 returns immediately after cached messages
    -- since=latest returns only the most recent message
    local url  = self:getServerBase() .. "/" .. self:getPullTopic()
                .. "/json?poll=1&since=latest"
    local code, body = self:httpRequest(url, "GET")

    if code ~= 200 or not body then
        self:showError(code, body)
        return
    end

    -- Parse NDJSON response: find the last line with event="message"
    local last_message = nil
    if json_decoder then
        for line in body:gmatch("[^\r\n]+") do
            local ok, decoded = pcall(json_decoder.decode, line)
            if ok and decoded and decoded.event == "message" then
                last_message = decoded.message
            end
        end
    else
        -- Fallback: simple string extraction if no JSON library
        for line in body:gmatch("[^\r\n]+") do
            if line:match('"event"%s*:%s*"message"') then
                local msg = line:match('"message"%s*:%s*"(.*)"')
                if msg then
                    -- Unescape basic JSON string escapes
                    last_message = msg:gsub('\\n', '\n')
                                       :gsub('\\t', '\t')
                                       :gsub('\\"', '"')
                                       :gsub('\\\\', '\\')
                end
            end
        end
    end

    if not last_message or last_message == "" then
        UIManager:show(InfoMessage:new{
            text = _("No clipboard found.\nMake sure the phone has sent something."),
            timeout = 5,
        })
        return
    end

    if Device:hasClipboard() then
        Device.input.setClipboardText(last_message)
    end
    self.last_pulled = last_message

    UIManager:show(InfoMessage:new{
        text = T(_("Clipboard received:\n%1"), self:shorten(last_message, 120)),
        timeout = 5,
    })
end

------------------------------------------------------------------------
-- UI helpers
------------------------------------------------------------------------

function ClipboardSync:shorten(text, max_len)
    if not text or #text <= max_len then return text or "" end
    return text:sub(1, max_len) .. "…"
end

function ClipboardSync:showError(code, err)
    local msg
    if code then
        msg = T(_("HTTP error: %1"), tostring(code))
    else
        msg = T(_("Network error: %1"), tostring(err))
    end
    UIManager:show(InfoMessage:new{
        text = msg,
        timeout = 5,
    })
end

function ClipboardSync:showNoTopicError()
    UIManager:show(InfoMessage:new{
        text = _("Please set a topic name in Settings first."),
        timeout = 5,
    })
end

------------------------------------------------------------------------
-- Highlight-dialog integration
------------------------------------------------------------------------

function ClipboardSync:addToHighlightDialog()
    self.ui.highlight:addToHighlightDialog("13_clipboardsync_push", function(this)
        return {
            text = _("Push to device"),
            callback = function()
                this:highlightFromHoldPos()
                if not (this.selected_text
                        and this.selected_text.pos0
                        and this.selected_text.pos1) then
                    return
                end

                local text
                if this.ui.rolling then
                    local extended = this.document:extendXPointersToSentenceSegment(
                        this.selected_text.pos0, this.selected_text.pos1)
                    text = extended and extended.text
                end
                text = util.cleanupSelectedText(text or this.selected_text.text)

                if Device:hasClipboard() then
                    Device.input.setClipboardText(text)
                end

                this:onClose(true)

                self:doWhenConnected(function()
                    self:pushToPhone(text)
                end)
            end,
        }
    end)
end

------------------------------------------------------------------------
-- Settings dialogs
------------------------------------------------------------------------

function ClipboardSync:editTopic(touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = _("Topic name"),
        input = self.topic,
        input_hint = _("e.g.  my-clip-a7x9k2"),
        description = _([[Pick a hard-to-guess name.
Two channels are created automatically:
  <topic>-k2p  (Kindle → phone)
  <topic>-p2k  (phone → Kindle)]]),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    self.topic = dialog:getInputText()
                    self.settings.topic = self.topic
                    self.updated = true
                    UIManager:close(dialog)
                    if touchmenu_instance then
                        touchmenu_instance:updateItems()
                    end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ClipboardSync:editServer(touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = _("ntfy server"),
        input = self.ntfy_server,
        input_hint = "https://ntfy.sh",
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    self.ntfy_server = dialog:getInputText()
                    self.settings.ntfy_server = self.ntfy_server
                    self.updated = true
                    UIManager:close(dialog)
                    if touchmenu_instance then
                        touchmenu_instance:updateItems()
                    end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

------------------------------------------------------------------------
-- Main menu
------------------------------------------------------------------------

function ClipboardSync:addToMainMenu(menu_items)
    menu_items.clipboardsync = {
        text = _("Clipboard sync"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Pull from device"),
                callback = function()
                    self:doWhenConnected(function()
                        self:pullFromPhone()
                    end)
                end,
            },
            {
                text = _("Push clipboard to device"),
                enabled_func = function()
                    return Device:hasClipboard()
                end,
                callback = function()
                    local text
                    if Device:hasClipboard() then
                        text = Device.input.getClipboardText()
                    elseif self.last_pulled then
                        text = self.last_pulled
                    end
                    if not text or text == "" then
                        UIManager:show(InfoMessage:new{
                            text = _("Clipboard is empty."),
                            timeout = 3,
                        })
                        return
                    end
                    self:doWhenConnected(function()
                        self:pushToPhone(text)
                    end)
                end,
            },
            {
                text = _("Settings"),
                separator = true,
                sub_item_table = {
                    {
                        text_func = function()
                            if self.topic == "" then
                                return _("Topic: (not set)")
                            end
                            return T(_("Topic: %1"), self.topic)
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:editTopic(touchmenu_instance)
                        end,
                    },
                    {
                        text_func = function()
                            return T(_("Server: %1"), self.ntfy_server)
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:editServer(touchmenu_instance)
                        end,
                    },
                    {
                        text = _("Help"),
                        keep_menu_open = true,
                        callback = function()
                            UIManager:show(InfoMessage:new{
                                text = _([[Clipboard sync via ntfy

1. Install the ntfy app on your phone
2. Subscribe to topic:  <topic>-k2p
3. Create a phone shortcut that POSTs clipboard to:
   https://ntfy.sh/<topic>-p2k

See README for detailed setup.]]),
                            })
                        end,
                    },
                },
            },
        },
    }
end

return ClipboardSync

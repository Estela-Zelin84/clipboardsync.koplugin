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
local Dispatcher = require("dispatcher")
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

-- JSON 解析器(优先使用 rapidjson,其次是 json)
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

-- 设置文件路径
local settings_file = DataStorage:getSettingsDir() .. "/clipboardsync.lua"

-- 默认配置
local DEFAULT_SERVER = "https://ntfy.sh"
local DEFAULT_TOPIC  = ""

------------------------------------------------------------------------
-- 生命周期
------------------------------------------------------------------------

function ClipboardSync:init()
    self:loadSettings()
    self:onDispatcherRegisterActions()
    if self.document then
        self:addToHighlightDialog()
    end
    self.ui.menu:registerToMainMenu(self)
end

function ClipboardSync:onDispatcherRegisterActions()
    Dispatcher:registerAction("clipboardsync_pull", {
        category = "none",
        event = "ClipboardSyncPull",
        title = _("从设备拉取剪贴板"),
        general = true,
    })
    Dispatcher:registerAction("clipboardsync_push", {
        category = "none",
        event = "ClipboardSyncPush",
        title = _("推送剪贴板到设备"),
        general = true,
    })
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
-- 主题相关辅助函数
------------------------------------------------------------------------

--- Kindle → 手机 频道
function ClipboardSync:getPushTopic()
    return self.topic .. "-k2p"
end

--- 手机 → Kindle 频道
function ClipboardSync:getPullTopic()
    return self.topic .. "-p2k"
end

--- 去掉服务器 URL 末尾的斜杠
function ClipboardSync:getServerBase()
    return (self.ntfy_server or ""):gsub("/+$", "")
end

------------------------------------------------------------------------
-- 网络辅助函数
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
            text = _("请先连接 WiFi。"),
            timeout = 3,
        })
    end
end

--- 根据 URL 协议选择对应的 HTTP 模块。
function ClipboardSync:getHttpModule(url)
    if url:match("^https://") then
        return require("ssl.https")
    end
    return require("socket.http")
end

--- 执行 HTTP 请求。
-- @string url     完整 URL
-- @string method  "GET" 或 "POST"
-- @string body    请求体(仅 POST)
-- @treturn number HTTP 状态码,失败时为 nil
-- @treturn string 响应体或错误信息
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
        logger.warn("ClipboardSync: 请求失败:", code_or_err)
        return nil, code_or_err or "未知错误"
    end

    return code_or_err, table.concat(response_chunks)
end

------------------------------------------------------------------------
-- 核心动作
------------------------------------------------------------------------

--- 通过 ntfy 将文本推送到手机(Kindle → 手机)。
function ClipboardSync:pushToPhone(text)
    if not text or text == "" then
        UIManager:show(InfoMessage:new{
            text = _("没有可发送的文本。"),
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
            text = _("已发送到设备。"),
            timeout = 3,
        })
    else
        self:showError(code, err)
    end
end

--- 通过 ntfy 从手机拉取最新剪贴板(手机 → Kindle)。
function ClipboardSync:pullFromPhone()
    if not self.topic or self.topic == "" then
        self:showNoTopicError()
        return
    end

    -- poll=1 拉取缓存消息后立即返回
    -- since=latest 只返回最新一条消息
    local url  = self:getServerBase() .. "/" .. self:getPullTopic()
                .. "/json?poll=1&since=latest"
    local code, body = self:httpRequest(url, "GET")

    if code ~= 200 or not body then
        self:showError(code, body)
        return
    end

    -- 解析 NDJSON 响应:找到最后一条 event="message" 的行
    local last_message = nil
    if json_decoder then
        for line in body:gmatch("[^\r\n]+") do
            local ok, decoded = pcall(json_decoder.decode, line)
            if ok and decoded and decoded.event == "message" then
                last_message = decoded.message
            end
        end
    else
        -- 兜底:如果没有 JSON 库,用简单字符串提取
        for line in body:gmatch("[^\r\n]+") do
            if line:match('"event"%s*:%s*"message"') then
                local msg = line:match('"message"%s*:%s*"(.*)"')
                if msg then
                    -- 还原基本的 JSON 字符串转义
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
            text = _("未找到剪贴板内容。\n请确认手机端已发送。"),
            timeout = 5,
        })
        return
    end

    if Device:hasClipboard() then
        Device.input.setClipboardText(last_message)
    end
    self.last_pulled = last_message

    UIManager:show(InfoMessage:new{
        text = T(_("已收到剪贴板内容:\n%1"), self:shorten(last_message, 120)),
        timeout = 5,
    })
end

------------------------------------------------------------------------
-- 手势 / Dispatcher 事件处理
------------------------------------------------------------------------

--- "从设备拉取剪贴板" 手势动作的事件处理。
function ClipboardSync:onClipboardSyncPull()
    self:doWhenConnected(function()
        self:pullFromPhone()
    end)
end

--- "推送剪贴板到设备" 手势动作的事件处理。
function ClipboardSync:onClipboardSyncPush()
    local text
    if Device:hasClipboard() then
        text = Device.input.getClipboardText()
    elseif self.last_pulled then
        text = self.last_pulled
    end
    if not text or text == "" then
        UIManager:show(InfoMessage:new{
            text = _("剪贴板为空。"),
            timeout = 3,
        })
        return
    end
    self:doWhenConnected(function()
        self:pushToPhone(text)
    end)
end

------------------------------------------------------------------------
-- UI 辅助函数
------------------------------------------------------------------------

function ClipboardSync:shorten(text, max_len)
    if not text or #text <= max_len then return text or "" end
    return text:sub(1, max_len) .. "…"
end

function ClipboardSync:showError(code, err)
    local msg
    if code then
        msg = T(_("HTTP 错误: %1"), tostring(code))
    else
        msg = T(_("网络错误: %1"), tostring(err))
    end
    UIManager:show(InfoMessage:new{
        text = msg,
        timeout = 5,
    })
end

function ClipboardSync:showNoTopicError()
    UIManager:show(InfoMessage:new{
        text = _("请先在设置中填写主题名称。"),
        timeout = 5,
    })
end

------------------------------------------------------------------------
-- 高亮弹窗集成
------------------------------------------------------------------------

function ClipboardSync:addToHighlightDialog()
    -- 将选中文本推送到手机
    self.ui.highlight:addToHighlightDialog("13_clipboardsync_push", function(this)
        return {
            text = _("推送到设备"),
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

    -- 从手机拉取剪贴板
    self.ui.highlight:addToHighlightDialog("14_clipboardsync_pull", function(this)
        return {
            text = _("从设备拉取"),
            callback = function()
                -- 先关闭高亮弹窗,让结果可见
                this:onClose(true)

                self:doWhenConnected(function()
                    -- 从 ntfy 拉取
                    local url  = self:getServerBase() .. "/" .. self:getPullTopic()
                                .. "/json?poll=1&since=latest"
                    local code, body = self:httpRequest(url, "GET")

                    if code ~= 200 or not body then
                        self:showError(code, body)
                        return
                    end

                    local last_message = nil
                    if json_decoder then
                        for line in body:gmatch("[^\r\n]+") do
                            local ok, decoded = pcall(json_decoder.decode, line)
                            if ok and decoded and decoded.event == "message" then
                                last_message = decoded.message
                            end
                        end
                    else
                        for line in body:gmatch("[^\r\n]+") do
                            if line:match('"event"%s*:%s*"message"') then
                                local msg = line:match('"message"%s*:%s*"(.*)"')
                                if msg then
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
                            text = _("未找到剪贴板内容。\n请确认手机端已发送。"),
                            timeout = 5,
                        })
                        return
                    end

                    -- 保存到剪贴板
                    if Device:hasClipboard() then
                        Device.input.setClipboardText(last_message)
                    end
                    self.last_pulled = last_message

                    UIManager:show(InfoMessage:new{
                        text = T(_("已收到剪贴板内容:\n%1"),
                                 self:shorten(last_message, 120)),
                        timeout = 5,
                    })
                end)
            end,
        }
    end)
end

------------------------------------------------------------------------
-- 设置对话框
------------------------------------------------------------------------

function ClipboardSync:editTopic(touchmenu_instance)
    local dialog
    dialog = InputDialog:new{
        title = _("主题名称"),
        input = self.topic,
        input_hint = _("例如:my-clip-a7x9k2"),
        description = _([[取一个不易猜到的名称。
会自动创建两个频道:
  <topic>-k2p  (Kindle → 手机)
  <topic>-p2k  (手机 → Kindle)]]),
        buttons = {{
            {
                text = _("取消"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("保存"),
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
        title = _("ntfy 服务器"),
        input = self.ntfy_server,
        input_hint = "https://ntfy.sh",
        buttons = {{
            {
                text = _("取消"),
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = _("保存"),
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
-- 主菜单
------------------------------------------------------------------------

function ClipboardSync:addToMainMenu(menu_items)
    menu_items.clipboardsync = {
        text = _("剪贴板同步"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("从设备拉取"),
                callback = function()
                    self:doWhenConnected(function()
                        self:pullFromPhone()
                    end)
                end,
            },
            {
                text = _("推送剪贴板到设备"),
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
                            text = _("剪贴板为空。"),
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
                text = _("设置"),
                separator = true,
                sub_item_table = {
                    {
                        text_func = function()
                            if self.topic == "" then
                                return _("主题:未设置")
                            end
                            return T(_("主题:%1"), self.topic)
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:editTopic(touchmenu_instance)
                        end,
                    },
                    {
                        text_func = function()
                            return T(_("服务器:%1"), self.ntfy_server)
                        end,
                        keep_menu_open = true,
                        callback = function(touchmenu_instance)
                            self:editServer(touchmenu_instance)
                        end,
                    },
                    {
                        text = _("手势设置"),
                        keep_menu_open = true,
                        callback = function()
                            UIManager:show(InfoMessage:new{
                                text = _([[为剪贴板同步绑定手势:

1. 进入 设置 → 手势
2. 选择一个手势(如 双指上滑)
3. 选择"从设备拉取剪贴板"
   或"推送剪贴板到设备"

可用的两个动作:
- 从设备拉取剪贴板
- 推送剪贴板到设备]]),
                            })
                        end,
                    },
                    {
                        text = _("帮助"),
                        keep_menu_open = true,
                        callback = function()
                            UIManager:show(InfoMessage:new{
                                text = _([[通过 ntfy 实现剪贴板同步

1. 手机上安装 ntfy App
2. 订阅频道: <topic>-k2p
3. 创建手机快捷方式,将剪贴板 POST 到:
   https://ntfy.sh/<topic>-p2k

详见 README.md]]),
                            })
                        end,
                    },
                },
            },
        },
    }
end

return ClipboardSync

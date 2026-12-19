addon.name      = 'autotrade';
addon.author    = 'Menowapi + Claude';
addon.version   = '1.1';
addon.desc      = 'Auto-accepts trades from your own characters, plus a one-click trade icon.';
addon.link      = 'https://github.com/Menowapi/ashita-autotrade';

require('common');
local chat     = require('chat');
local settings = require('settings');
local imgui    = require('imgui');
local ffi      = require('ffi');
local d3d      = require('d3d8');

--[[
* Load this on BOTH characters and add each other with /autotrade add <Name>.
* ALT:  when a partner trades it, it accepts the window, and presses OK after the partner does.
* MAIN: click the trade icon to open a trade with your partner (current target if it's a
*       partner, otherwise the closest partner in the zone). Right-click the icon for options.
* Trades from anyone not on the list are left alone.
--]]

local GITHUB_URL     = 'https://github.com/Menowapi/ashita-autotrade';
local DRAG_THRESHOLD = 3;
local TRADE_RANGE    = 6.0;   -- yalms; only used to grey the icon, clicks are still sent

local default_settings = T{
    enabled   = true,
    partners  = T{ },  -- lowercase character names
    delay     = 0.5,   -- seconds before responding (looks less instant, gives the client time)
    show_icon = true,
    lock_icon = false,
    icon_size = 40,
    icon_x    = 200,
    icon_y    = 200,
    tutorial_done = false,
};

local state = T{
    settings = settings.load(default_settings),
    partner  = nil,   -- server id of the character we're currently trading with
    counter  = 0,     -- trade counter, required by the confirm packet
    giving   = false, -- true while WE asked for this trade via the icon (don't auto-press OK)
    ask_name = nil,   -- partner we asked to send us a trade (lowercase)
    ask_until = 0,    -- os.time() until which an incoming trade from ask_name counts as ours
    poll_at  = 0,
    local_req = nil,  -- server id of the local trade request we fed our own client (see poll_request)
};

local ui = T{
    open       = { false },
    add_buf    = { '' },
    tex        = nil,     -- keep the texture object referenced, or the GC frees it while drawn
    tex_handle = nil,
    tex_failed = false,
    textures   = { },     -- file -> { tex = <kept alive>, handle = number } or false
    tut_step   = 1,
    pressed    = false,
    dragging   = false,
    start_mx   = 0, start_my = 0,
    start_ix   = 0, start_iy = 0,
    target     = nil,     -- cached { index, id, name, dist }
    target_at  = 0,
};

-- Settings saved by v1.0 don't have the icon keys yet.
local function fill_defaults(s)
    for k, v in pairs(default_settings) do
        if (s[k] == nil) then s[k] = v; end
    end
    return s;
end
fill_defaults(state.settings);

settings.register('settings', 'settings_update', function (s)
    if (s ~= nil) then state.settings = fill_defaults(s); end
    settings.save();
end);

local function msg(text)
    print(chat.header(addon.name):append(chat.message(text)));
end

local function is_partner(name)
    if (name == nil or name == '') then return false; end
    return state.settings.partners:contains(name:lower());
end

-------------------------------------------------------------------------------
-- Packets
-------------------------------------------------------------------------------

-- Outgoing 0x033: Trade response. kind 0 = accept request, 1 = cancel, 2 = confirm (OK)
local function send_trade_response(kind, counter)
    local packet = {
        0x33, 0x06, 0x00, 0x00,
        kind, 0x00, 0x00, 0x00,
        bit.band(counter, 0xFF), bit.rshift(bit.band(counter, 0xFF00), 8), 0x00, 0x00,
    };
    AshitaCore:GetPacketManager():AddOutgoingPacket(0x33, packet);
end

-- Outgoing 0x032: Trade request to a target (server id + entity index)
local function send_trade_request(id, index)
    local packet = {
        0x32, 0x06, 0x00, 0x00,
        bit.band(id, 0xFF), bit.band(bit.rshift(id, 8), 0xFF),
        bit.band(bit.rshift(id, 16), 0xFF), bit.band(bit.rshift(id, 24), 0xFF),
        bit.band(index, 0xFF), bit.band(bit.rshift(index, 8), 0xFF), 0x00, 0x00,
    };
    AshitaCore:GetPacketManager():AddOutgoingPacket(0x32, packet);
end

local function name_from_packet(data, idOffset, indexOffset)
    local id    = struct.unpack('I', data, idOffset + 1);
    local index = struct.unpack('H', data, indexOffset + 1);
    local ent   = AshitaCore:GetMemoryManager():GetEntity();
    if (ent:GetServerId(index) ~= id) then return id, nil; end
    return id, ent:GetName(index);
end

-------------------------------------------------------------------------------
-- Finding the partner to trade with
-------------------------------------------------------------------------------

local function my_name()
    local party = AshitaCore:GetMemoryManager():GetParty();
    local n = party:GetMemberName(0);
    return (n or ''):lower();
end

local function entity_info(index)
    local ent = AshitaCore:GetMemoryManager():GetEntity();
    local id  = ent:GetServerId(index);
    if (id == nil or id == 0) then return nil; end
    if (bit.band(ent:GetRenderFlags0(index), 0x200) ~= 0x200) then return nil; end
    local name = ent:GetName(index);
    if (not is_partner(name) or name:lower() == my_name()) then return nil; end
    return { index = index, id = id, name = name, dist = math.sqrt(ent:GetDistance(index)) };
end

-- Current target if it's a partner, otherwise the closest partner loaded in the zone.
local function find_trade_target()
    if (#state.settings.partners == 0) then return nil; end

    local tgt = AshitaCore:GetMemoryManager():GetTarget();
    local tidx = tgt:GetTargetIndex(tgt:GetIsSubTargetActive());
    if (tidx ~= nil and tidx > 0) then
        local info = entity_info(tidx);
        if (info ~= nil) then return info; end
    end

    local best = nil;
    for i = 0x400, 0x6FF do
        local info = entity_info(i);
        if (info ~= nil and (best == nil or info.dist < best.dist)) then best = info; end
    end
    return best;
end

local function cached_target()
    local now = os.clock();
    if (now - ui.target_at > 0.25) then
        ui.target    = find_trade_target();
        ui.target_at = now;
    end
    return ui.target;
end

--[[
* How the icon trade works:
* The trade window only opens on the side that RECEIVES the request and accepts it
* (FFXI has no /trade command, and a request we inject opens no window for us).
* So the main asks the partner to send the request instead: it writes a small file
* in this addon's folder, the partner's autotrade (same PC) picks it up and trades
* the main, and the main auto-accepts it, which opens the window on the main.
--]]
local REQUEST_FILE = addon.path .. '\\trade_request.txt';

local function do_trade()
    local t = find_trade_target();
    if (t == nil) then
        if (#state.settings.partners == 0) then
            msg('No partners yet. Add one with /autotrade add <name> or in the options window.');
        else
            msg('No partner found nearby.');
        end
        return;
    end

    local f = io.open(REQUEST_FILE, 'w');
    if (f == nil) then
        msg('Could not write the trade request file.');
        return;
    end
    f:write(string.format('%s|%s|%d', t.name:lower(), my_name(), os.time()));
    f:close();

    state.ask_name  = t.name:lower();
    state.ask_until = os.time() + 8;
    msg(string.format('Asking %s to trade you (%.1f yalms).', t.name, t.dist));
end

-- Partner side: a request from the main's icon. Find the main and send it a trade request.
local function poll_request()
    local now = os.clock();
    if (now - state.poll_at < 0.25) then return; end
    state.poll_at = now;

    local f = io.open(REQUEST_FILE, 'r');
    if (f == nil) then return; end
    local line = f:read('*l') or '';
    f:close();

    local to, from, when = line:match('^([^|]+)|([^|]+)|(%d+)$');
    if (to == nil or to ~= my_name()) then return; end
    os.remove(REQUEST_FILE);

    if (os.time() - tonumber(when) > 5) then return; end
    if (not is_partner(from)) then
        msg(from .. ' asked for a trade but is not on your partner list.');
        return;
    end

    local ent = AshitaCore:GetMemoryManager():GetEntity();
    for i = 0x400, 0x6FF do
        local id = ent:GetServerId(i);
        if (id ~= 0 and (ent:GetName(i) or ''):lower() == from) then
            send_trade_request(id, i);
            -- Our client didn't ask for this trade through its own menu, so it would ignore
            -- the server's "trade opened" and show no window here. Give it a local copy of
            -- a trade request from the main (never sent to the server) so it has a pending
            -- trade, and the window opens on this side too.
            state.local_req = id;
            AshitaCore:GetPacketManager():AddIncomingPacket(0x21, {
                0x21, 0x06, 0x00, 0x00,
                bit.band(id, 0xFF), bit.band(bit.rshift(id, 8), 0xFF),
                bit.band(bit.rshift(id, 16), 0xFF), bit.band(bit.rshift(id, 24), 0xFF),
                bit.band(i, 0xFF), bit.band(bit.rshift(i, 8), 0xFF), 0x00, 0x00,
            });
            msg('Sending trade to ' .. ent:GetName(i) .. '.');
            return;
        end
    end
    msg('Could not find ' .. from .. ' nearby to trade.');
end

-------------------------------------------------------------------------------
-- Trade icon (drawn on the foreground draw list, same approach as DIUI's warp icon)
-------------------------------------------------------------------------------

-- Loads images\<file> once. The texture object is kept in ui.textures on purpose:
-- if nothing references it, the GC frees the D3D texture while ImGui still draws it.
local function texture(file, quiet)
    local t = ui.textures[file];
    if (t ~= nil) then return t and t.handle or nil; end
    if (quiet and not ashita.fs.exists(string.format('%s\\images\\%s', addon.path, file))) then
        ui.textures[file] = false;
        return nil;
    end
    local path = string.format('%s\\images\\%s', addon.path, file);
    local ptr  = ffi.new('IDirect3DTexture8*[1]');
    if (ffi.C.D3DXCreateTextureFromFileA(d3d.get_device(), path, ptr) ~= ffi.C.S_OK) then
        ui.textures[file] = false;
        msg('Could not load images\\' .. file .. '.');
        return nil;
    end
    local tex = d3d.gc_safe_release(ffi.cast('IDirect3DTexture8*', ptr[0]));
    ui.textures[file] = { tex = tex, handle = tonumber(ffi.cast('uint32_t', tex)) };
    return ui.textures[file].handle;
end

local function get_icon_handle()
    return texture('trade.png');
end

local function player_ready()
    local party = AshitaCore:GetMemoryManager():GetParty();
    if (party:GetMemberIsActive(0) == 0) then return false; end
    local player = GetPlayerEntity();
    return player ~= nil;
end

local function render_icon()
    local s = state.settings;
    if (not s.show_icon or not player_ready()) then return; end

    local size = s.icon_size;
    local x, y = s.icon_x, s.icon_y;
    local mx, my = imgui.GetMousePos();
    local hovered = mx >= x and mx <= x + size and my >= y and my <= y + size;

    if (hovered or ui.pressed) then
        imgui.GetIO().WantCaptureMouse = true;
    end

    if (hovered and imgui.IsMouseClicked(1)) then
        ui.open[1] = not ui.open[1];
    end

    if (not ui.pressed) then
        if (hovered and imgui.IsMouseClicked(0)) then
            ui.pressed, ui.dragging = true, false;
            ui.start_mx, ui.start_my = mx, my;
            ui.start_ix, ui.start_iy = x, y;
        end
    elseif (imgui.IsMouseDown(0)) then
        local dx, dy = mx - ui.start_mx, my - ui.start_my;
        if (ui.dragging) then
            s.icon_x, s.icon_y = ui.start_ix + dx, ui.start_iy + dy;
            x, y = s.icon_x, s.icon_y;
        elseif (not s.lock_icon and math.sqrt(dx * dx + dy * dy) >= DRAG_THRESHOLD) then
            ui.dragging = true;
        end
    else
        if (ui.dragging) then
            settings.save();
        elseif (hovered) then
            do_trade();
        end
        ui.pressed, ui.dragging = false, false;
    end

    local dl = imgui.GetForegroundDrawList();
    if (dl == nil) then return; end

    local t = cached_target();
    local ready = t ~= nil and t.dist <= TRADE_RANGE;
    local c = ready and 255 or 120;
    local tint = bit.bor(bit.lshift(ready and 255 or 170, 24), bit.lshift(c, 16), bit.lshift(c, 8), c);

    local handle = get_icon_handle();
    if (handle ~= nil) then
        dl:AddImage(handle, { x, y }, { x + size, y + size }, { 0, 0 }, { 1, 1 }, tint);
    else
        dl:AddRectFilled({ x, y }, { x + size, y + size }, 0xE0101010, 4);
        dl:AddText({ x + 4, y + size / 2 - 7 }, 0xFFFFFFFF, 'Trade');
    end
    -- Bezel: light top/left edge, dark bottom/right edge, inside a thin outer frame.
    -- Colors are 0xAABBGGRR. The frame turns a soft gold on hover.
    local FRAME, BEVEL = 2, 2;                       -- thickness in pixels
    local i1 = FRAME + BEVEL / 2;                   -- bevel sits just inside the frame
    local x1, y1, x2, y2 = x + i1, y + i1, x + size - i1, y + size - i1;
    dl:AddLine({ x1, y1 }, { x2, y1 }, 0x80FFFFFF, BEVEL);   -- top highlight
    dl:AddLine({ x1, y1 }, { x1, y2 }, 0x80FFFFFF, BEVEL);   -- left highlight
    dl:AddLine({ x1, y2 }, { x2, y2 }, 0xC0000000, BEVEL);   -- bottom shadow
    dl:AddLine({ x2, y1 }, { x2, y2 }, 0xC0000000, BEVEL);   -- right shadow
    local h = FRAME / 2;                             -- AddRect strokes centred on the edge
    dl:AddRect({ x + h, y + h }, { x + size - h, y + size - h },
        hovered and 0xFF7FC8E6 or 0xFF6A6A6A, 3, 0, FRAME);

    if (hovered and not ui.dragging) then
        local line;
        if (t == nil) then
            line = (#s.partners == 0) and 'No partners set' or 'No partner nearby';
        elseif (t.dist > TRADE_RANGE) then
            line = string.format('%s is too far (%.1f yalms)', t.name, t.dist);
        else
            line = string.format('Trade %s (%.1f yalms)', t.name, t.dist);
        end
        imgui.SetTooltip(line .. '\nLeft-click: trade   Right-click: options' ..
            (s.lock_icon and '' or '\nDrag to move'));
    end
end

-------------------------------------------------------------------------------
-- Options window (compact, black theme)
-------------------------------------------------------------------------------

local THEME = {
    { ImGuiCol_WindowBg,         { 0.03, 0.03, 0.03, 1.00 } },
    { ImGuiCol_PopupBg,          { 0.03, 0.03, 0.03, 0.96 } },
    { ImGuiCol_Border,           { 0.22, 0.22, 0.22, 1.00 } },
    { ImGuiCol_TitleBg,          { 0.00, 0.00, 0.00, 1.00 } },
    { ImGuiCol_TitleBgActive,    { 0.06, 0.06, 0.06, 1.00 } },
    { ImGuiCol_TitleBgCollapsed, { 0.00, 0.00, 0.00, 1.00 } },
    { ImGuiCol_FrameBg,          { 0.10, 0.10, 0.10, 1.00 } },
    { ImGuiCol_FrameBgHovered,   { 0.16, 0.16, 0.16, 1.00 } },
    { ImGuiCol_FrameBgActive,    { 0.20, 0.20, 0.20, 1.00 } },
    { ImGuiCol_Button,           { 0.12, 0.12, 0.12, 1.00 } },
    { ImGuiCol_ButtonHovered,    { 0.20, 0.20, 0.20, 1.00 } },
    { ImGuiCol_ButtonActive,     { 0.27, 0.27, 0.27, 1.00 } },
    { ImGuiCol_Tab,              { 0.08, 0.08, 0.08, 1.00 } },
    { ImGuiCol_TabHovered,       { 0.22, 0.22, 0.22, 1.00 } },
    { ImGuiCol_TabActive,        { 0.16, 0.16, 0.16, 1.00 } },
    { ImGuiCol_Header,           { 0.12, 0.12, 0.12, 1.00 } },
    { ImGuiCol_HeaderHovered,    { 0.20, 0.20, 0.20, 1.00 } },
    { ImGuiCol_HeaderActive,     { 0.27, 0.27, 0.27, 1.00 } },
    { ImGuiCol_CheckMark,        { 0.90, 0.90, 0.90, 1.00 } },
    { ImGuiCol_SliderGrab,       { 0.55, 0.55, 0.55, 1.00 } },
    { ImGuiCol_SliderGrabActive, { 0.80, 0.80, 0.80, 1.00 } },
    { ImGuiCol_Separator,        { 0.22, 0.22, 0.22, 1.00 } },
    { ImGuiCol_Text,             { 0.96, 0.96, 0.96, 1.00 } },
    { ImGuiCol_TextDisabled,     { 0.50, 0.50, 0.50, 1.00 } },
};

local DIM   = { 0.74, 0.74, 0.74, 1.0 };
local LINK  = { 0.45, 0.70, 1.00, 1.0 };
local GOLD  = { 1.00, 0.85, 0.40, 1.0 };   -- Party Finder's heading colour
local GREEN = { 0.20, 0.50, 0.20, 1.0 };   -- Party Finder's Next/Finish button
local GREEN_HOVER = { 0.28, 0.62, 0.28, 1.0 };
-- Backgrounds are pre-darkened in the PNG itself so text stays readable on top.
local BG_OPTIONS  = { file = 'bg_forest.png', w = 640, h = 400 };
local BG_TUTORIAL = { file = 'bg_beach.png',  w = 640, h = 360 };
local MOOGLE_FILE, MOOGLE_SIZE = 'moogle.png', 72;  -- optional: shown in the tutorial if present

local function push_theme()
    for _, c in ipairs(THEME) do imgui.PushStyleColor(c[1], c[2]); end
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding, 4);
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding, 3);
    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding, { 8, 6 });
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing, { 6, 4 });
end

local function pop_theme()
    imgui.PopStyleVar(4);
    imgui.PopStyleColor(#THEME);
end

-- A background image filling the window under the title bar, cropped (not stretched)
-- to the window's shape. Call right after Begin so everything else draws on top.
local function draw_bg(bg)
    local handle = texture(bg.file);
    if (handle == nil) then return; end
    local px, py = imgui.GetWindowPos();
    local w, h   = imgui.GetWindowSize();
    local top    = imgui.GetFrameHeight();
    h = h - top;
    if (w <= 0 or h <= 0) then return; end

    local u0, v0, u1, v1 = 0, 0, 1, 1;
    local img, area = bg.w / bg.h, w / h;
    if (area < img) then
        local uw = area / img;
        u0 = (1 - uw) / 2;
        u1 = u0 + uw;
    else
        local vh = img / area;
        v0 = (1 - vh) / 2;
        v1 = v0 + vh;
    end
    imgui.GetWindowDrawList():AddImage(handle, { px, py + top }, { px + w, py + top + h },
        { u0, v0 }, { u1, v1 }, 0xFFFFFFFF);
end

local function checkbox(label, key)
    local v = { state.settings[key] };
    if (imgui.Checkbox(label, v)) then
        state.settings[key] = v[1];
        settings.save();
    end
end

-- Partner list with remove buttons and an Add box. Used by the Options tab and the tutorial.
local function partner_editor()
    local s = state.settings;
    local remove = nil;
    for i, name in ipairs(s.partners) do
        imgui.PushID(i);
        if (imgui.SmallButton('x')) then remove = name; end
        imgui.PopID();
        imgui.SameLine();
        imgui.Text((name:gsub('^%l', string.upper)));
    end
    if (#s.partners == 0) then imgui.TextColored(DIM, '(none)'); end
    if (remove ~= nil) then
        s.partners = s.partners:filteri(function (v) return v ~= remove; end);
        settings.save();
    end

    imgui.PushItemWidth(150);
    local submit = imgui.InputText('##add', ui.add_buf, 32, ImGuiInputTextFlags_EnterReturnsTrue);
    imgui.PopItemWidth();
    imgui.SameLine();
    if ((imgui.Button('Add') or submit) and ui.add_buf[1] ~= '') then
        local n = ui.add_buf[1]:lower():gsub('%s', '');
        if (n ~= '' and not s.partners:contains(n)) then s.partners:append(n); end
        settings.save();
        ui.add_buf[1] = '';
    end
end

local function tab_options()
    local s = state.settings;
    checkbox('Show trade icon', 'show_icon');
    checkbox('Lock icon position', 'lock_icon');
    checkbox('Auto-accept from partners', 'enabled');

    imgui.PushItemWidth(150);
    local size = { s.icon_size };
    if (imgui.SliderInt('Icon size', size, 24, 64)) then s.icon_size = size[1]; end
    if (imgui.IsItemDeactivatedAfterEdit()) then settings.save(); end
    local delay = { s.delay };
    if (imgui.SliderFloat('Reply delay', delay, 0.0, 2.0, '%.1fs')) then s.delay = delay[1]; end
    if (imgui.IsItemDeactivatedAfterEdit()) then settings.save(); end
    imgui.PopItemWidth();

    imgui.Spacing();
    imgui.Separator();
    imgui.TextColored(GOLD, 'Partners');
    partner_editor();
end

-- imgui.BulletText never wraps, so build a bullet whose text wraps inside the window.
local function bullet(text)
    imgui.Bullet();
    imgui.SameLine();
    imgui.TextWrapped(text);
end

local function heading(text)
    imgui.Spacing();
    imgui.TextColored(GOLD, text);
end

-- A command on its own line, its description wrapped and indented under it.
local function command(cmd, desc)
    imgui.Text(cmd);
    imgui.Indent(12);
    imgui.PushStyleColor(ImGuiCol_Text, DIM);
    imgui.TextWrapped(desc);
    imgui.PopStyleColor();
    imgui.Unindent(12);
end

local function tab_help()
    imgui.PushTextWrapPos(0);
    imgui.TextColored(GOLD, 'Setup');
    bullet('Load autotrade on both characters (same PC).');
    bullet('On each, add the other as a partner.');
    heading('Trade icon');
    bullet('Left-click: your partner sends you a trade and the window opens here.');
    bullet('Trades your target if it is a partner, otherwise the closest one.');
    bullet('Greyed out when no partner is in trade range.');
    bullet('Drag to move. Right-click for this window.');
    heading('Auto-accept');
    bullet('Partner trades are accepted, and OK is pressed after theirs.');
    heading('Commands (/at = /autotrade)');
    command('/at', 'Open this window');
    command('/at trade', 'Trade your partner (for macros)');
    command('/at add <name>', 'Add a partner');
    command('/at remove <name>', 'Remove a partner');
    command('/at on | off', 'Turn auto-accept on or off');
    command('/at icon', 'Show or hide the icon');
    command('/at tutorial', 'Show the tutorial again');
    imgui.Spacing();
    if (imgui.Button('Show tutorial', { -1, 0 })) then
        state.settings.tutorial_done = false;
        ui.tut_step = 1;
        settings.save();
    end
    imgui.PopTextWrapPos();
end

local function tab_github()
    imgui.PushTextWrapPos(0);
    imgui.TextColored(GOLD, 'autotrade v' .. addon.version);
    imgui.TextColored(DIM, 'by ' .. addon.author);
    imgui.Spacing();
    imgui.PushStyleColor(ImGuiCol_Text, LINK);
    imgui.TextWrapped((GITHUB_URL:gsub('^https://', '')));
    imgui.PopStyleColor();
    imgui.Spacing();
    if (imgui.Button('Open in browser')) then
        local ok = pcall(function () ashita.misc.open_url(GITHUB_URL); end);
        if (not ok) then
            imgui.SetClipboardText(GITHUB_URL);
            msg('Could not open the browser; link copied to clipboard.');
        end
    end
    imgui.SameLine();
    if (imgui.Button('Copy link')) then
        imgui.SetClipboardText(GITHUB_URL);
        msg('GitHub link copied.');
    end
    imgui.Spacing();
    imgui.PushStyleColor(ImGuiCol_Text, DIM);
    imgui.TextWrapped('Report bugs under Issues. New versions are under Releases.');
    imgui.PopStyleColor();
    imgui.PopTextWrapPos();
end

local function render_window()
    if (not ui.open[1]) then return; end

    push_theme();

    -- Docked beside the trade icon: to its right, or to its left if that would run
    -- off-screen. Kept on screen vertically. Follows the icon when it's dragged.
    local s = state.settings;
    local WIN_W, GAP = 280, 6;
    local disp = imgui.GetIO().DisplaySize;
    local sw, sh = disp.x or disp[1], disp.y or disp[2];
    local wx = s.icon_x + s.icon_size + GAP;
    if (wx + WIN_W > sw) then wx = s.icon_x - WIN_W - GAP; end
    local wy = math.max(0, math.min(s.icon_y, sh - (ui.win_h or 0)));
    local flags = bit.bor(ImGuiWindowFlags_AlwaysAutoResize, ImGuiWindowFlags_NoCollapse);
    if (s.show_icon) then
        imgui.SetNextWindowPos({ math.max(0, wx), wy }, ImGuiCond_Always);
        flags = bit.bor(flags, ImGuiWindowFlags_NoMove);
    end

    imgui.SetNextWindowSizeConstraints({ WIN_W, 0 }, { WIN_W, 600 });
    if (imgui.Begin('autotrade##options', ui.open, flags)) then
        local _, h = imgui.GetWindowSize();
        ui.win_h = h;
        draw_bg(BG_OPTIONS);
        if (imgui.BeginTabBar('##attabs')) then
            if (imgui.BeginTabItem('Options')) then tab_options(); imgui.EndTabItem(); end
            if (imgui.BeginTabItem('Help'))    then tab_help();    imgui.EndTabItem(); end
            if (imgui.BeginTabItem('GitHub'))  then tab_github();  imgui.EndTabItem(); end
            imgui.EndTabBar();
        end
    end
    imgui.End();
    pop_theme();
end

-------------------------------------------------------------------------------
-- First-run tutorial (same layout as Party Finder's Getting Started window)
-------------------------------------------------------------------------------

-- A moogle walks you through it. Brief on purpose: the Help tab has the details.
local TUTORIAL = {
    { title = 'Welcome, kupo!', body = function ()
        imgui.TextWrapped('I\'ll help you trade with your alt in one click, kupo!');
        imgui.Spacing();
        imgui.TextWrapped('Load autotrade on both characters first.');
    end },
    { title = 'Add your partner', body = function ()
        imgui.TextWrapped('Type your other character\'s name, kupo.');
        imgui.Spacing();
        partner_editor();
        imgui.Spacing();
        imgui.TextColored(DIM, 'Then do the same on that character.');
    end },
    { title = 'Ready to trade!', body = function ()
        imgui.TextWrapped('Click the trade icon and the trade opens here, kupo!');
        imgui.Spacing();
        imgui.TextWrapped('Add your items and press OK. Your partner confirms.');
        imgui.Spacing();
        imgui.TextColored(DIM, 'Right-click the icon for options and Help.');
    end },
};

local function finish_tutorial()
    state.settings.tutorial_done = true;
    ui.tut_step = 1;
    settings.save();
end

local function render_tutorial()
    if (state.settings.tutorial_done) then return; end

    local W, H, BTN, GAP = 360, 230, 74, 6;
    push_theme();
    imgui.SetNextWindowSize({ W, H }, ImGuiCond_Always);
    local disp = imgui.GetIO().DisplaySize;
    imgui.SetNextWindowPos({ (disp.x or disp[1]) / 2, (disp.y or disp[2]) / 2 },
        ImGuiCond_Appearing, { 0.5, 0.5 });

    local open = { true };
    if (imgui.Begin('autotrade - Getting Started', open,
            bit.bor(ImGuiWindowFlags_NoResize, ImGuiWindowFlags_NoCollapse))) then
        draw_bg(BG_TUTORIAL);
        local step = math.max(1, math.min(#TUTORIAL, ui.tut_step));
        local page = TUTORIAL[step];

        imgui.Spacing();
        imgui.TextColored(GOLD, page.title);
        imgui.Separator();
        imgui.Spacing();

        -- Moogle on the left (if images/moogle.png exists), the page beside it.
        local moogle = texture(MOOGLE_FILE, true);
        if (moogle ~= nil) then
            imgui.Image(moogle, { MOOGLE_SIZE, MOOGLE_SIZE });
            imgui.SameLine();
        end
        imgui.BeginChild('##tutbody', { 0, -30 }, ImGuiChildFlags_None, ImGuiWindowFlags_NoBackground);
        imgui.PushTextWrapPos(0);
        page.body();
        imgui.PopTextWrapPos();
        imgui.EndChild();

        imgui.Separator();
        imgui.TextColored(DIM, string.format('Step %d of %d', step, #TUTORIAL));
        imgui.SameLine();
        imgui.SetCursorPosX(W - BTN * 2 - GAP - 8);

        if (step > 1) then
            if (imgui.Button('Back', { BTN, 0 })) then ui.tut_step = step - 1; end
        elseif (imgui.Button('Skip', { BTN, 0 })) then
            finish_tutorial();
        end
        imgui.SameLine(0, GAP);

        imgui.PushStyleColor(ImGuiCol_Button, GREEN);
        imgui.PushStyleColor(ImGuiCol_ButtonHovered, GREEN_HOVER);
        if (step < #TUTORIAL) then
            if (imgui.Button('Next', { BTN, 0 })) then ui.tut_step = step + 1; end
        elseif (imgui.Button('Finish', { BTN, 0 })) then
            finish_tutorial();
        end
        imgui.PopStyleColor(2);
    end
    imgui.End();
    pop_theme();

    if (not open[1]) then finish_tutorial(); end
end

ashita.events.register('d3d_present', 'autotrade_present', function ()
    if (player_ready()) then poll_request(); end
    render_icon();
    render_window();
    if (player_ready()) then render_tutorial(); end
end);

-------------------------------------------------------------------------------
-- Auto-accept
-------------------------------------------------------------------------------

ashita.events.register('packet_in', 'autotrade_packet_in', function (e)
    -- Incoming 0x021: Trade request (someone wants to trade us)
    if (e.id == 0x021) then
        local id, name = name_from_packet(e.data, 0x04, 0x08);

        -- Our own local copy from poll_request: we started this trade, so don't accept it.
        -- The partner will accept; we only press OK after they do.
        if (state.local_req ~= nil and id == state.local_req) then
            state.local_req = nil;
            state.partner   = id;
            state.counter   = 0;
            state.giving    = false;
            return;
        end

        if (not is_partner(name)) then return; end

        -- Did we ask for this one with the icon? Then accept it even if auto-accept is off,
        -- and leave OK to the player, since they're the one putting items in.
        local asked = state.ask_name == name:lower() and os.time() <= state.ask_until;
        if (not asked and not state.settings.enabled) then return; end
        state.ask_name = nil;

        state.partner = id;
        state.counter = 0;
        state.giving  = asked;
        ashita.tasks.once(state.settings.delay, function ()
            send_trade_response(0, 0);
        end);
        msg('Accepting trade from ' .. name .. '.');
        return;
    end

    if (state.partner == nil and not state.settings.enabled) then return; end

    -- Incoming 0x023: Other party changed an item/gil slot. Track the trade counter.
    if (e.id == 0x023) then
        if (state.partner ~= nil) then
            state.counter = struct.unpack('H', e.data, 0x08 + 1);
        end
        return;
    end

    -- Incoming 0x022: Trade action (0 = started, 1 = cancelled, 2 = other party pressed OK, 9 = complete)
    if (e.id == 0x022) then
        local id   = struct.unpack('I', e.data, 0x04 + 1);
        local kind = struct.unpack('I', e.data, 0x08 + 1);

        if (kind == 0) then
            -- Trade window opened. If the alt started the trade, still only track whitelisted partners.
            local _, name = name_from_packet(e.data, 0x04, 0x0C);
            if (is_partner(name)) then
                state.partner = id;
                state.counter = 0;
            end
        elseif (kind == 2) then
            if (state.partner ~= nil and id == state.partner and not state.giving) then
                local counter = state.counter;
                ashita.tasks.once(state.settings.delay, function ()
                    send_trade_response(2, counter);
                end);
                msg('Partner confirmed, confirming trade.');
            end
        elseif (kind == 1 or kind == 9) then
            state.partner = nil;
            state.counter = 0;
            state.giving  = false;
            state.local_req = nil;
        end
        return;
    end
end);

-------------------------------------------------------------------------------
-- Commands
-------------------------------------------------------------------------------

ashita.events.register('command', 'autotrade_command', function (e)
    local args = e.command:args();
    if (#args == 0 or (args[1]:lower() ~= '/autotrade' and args[1]:lower() ~= '/at')) then return; end
    e.blocked = true;

    local sub = (args[2] or ''):lower();
    if (sub == '' or sub == 'config' or sub == 'options') then
        ui.open[1] = not ui.open[1];
    elseif (sub == 'trade') then
        do_trade();
    elseif (sub == 'tutorial') then
        state.settings.tutorial_done = false;
        ui.tut_step = 1;
        settings.save();
    elseif (sub == 'icon') then
        state.settings.show_icon = not state.settings.show_icon;
        settings.save();
        msg('Trade icon ' .. (state.settings.show_icon and 'shown.' or 'hidden.'));
    elseif (sub == 'add' and args[3]) then
        local n = args[3]:lower();
        if (not state.settings.partners:contains(n)) then state.settings.partners:append(n); end
        settings.save();
        msg('Added ' .. args[3] .. '.');
    elseif ((sub == 'remove' or sub == 'del') and args[3]) then
        local n = args[3]:lower();
        state.settings.partners = state.settings.partners:filteri(function (v) return v ~= n; end);
        settings.save();
        msg('Removed ' .. args[3] .. '.');
    elseif (sub == 'on' or sub == 'off') then
        state.settings.enabled = (sub == 'on');
        settings.save();
        msg('Auto-trade ' .. (state.settings.enabled and 'enabled.' or 'disabled.'));
    elseif (sub == 'list') then
        msg('Enabled: ' .. tostring(state.settings.enabled) .. '  Partners: ' ..
            (#state.settings.partners > 0 and state.settings.partners:concat(', ') or '(none)'));
    else
        msg('/autotrade [options] | trade | icon | tutorial | add <name> | remove <name> | list | on | off');
    end
end);

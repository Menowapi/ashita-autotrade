addon.name      = 'autotrade';
addon.author    = 'Menowapi + Claude';
addon.version   = '1.0';
addon.desc      = 'Auto-accepts and auto-confirms trades from your own whitelisted characters.';
addon.link      = '';

require('common');
local chat     = require('chat');
local settings = require('settings');

--[[
* Load this on the ALT. Add your main's name with: /autotrade add <MainName>
* When the main trades the alt, the alt accepts the trade window.
* When the main presses OK, the alt presses OK too.
* Trades from anyone not on the list are left alone.
--]]

local default_settings = T{
    enabled  = true,
    partners = T{ },  -- lowercase character names
    delay    = 0.5,   -- seconds before responding (looks less instant, gives the client time)
};

local state = T{
    settings = settings.load(default_settings),
    partner  = nil,   -- server id of the character we're currently trading with
    counter  = 0,     -- trade counter, required by the confirm packet
};

settings.register('settings', 'settings_update', function (s)
    if (s ~= nil) then state.settings = s; end
    settings.save();
end);

local function msg(text)
    print(chat.header(addon.name):append(chat.message(text)));
end

local function is_partner(name)
    if (name == nil or name == '') then return false; end
    return state.settings.partners:contains(name:lower());
end

-- Outgoing 0x033: Trade response. kind 0 = accept request, 1 = cancel, 2 = confirm (OK)
local function send_trade_response(kind, counter)
    local packet = {
        0x33, 0x06, 0x00, 0x00,
        kind, 0x00, 0x00, 0x00,
        bit.band(counter, 0xFF), bit.rshift(bit.band(counter, 0xFF00), 8), 0x00, 0x00,
    };
    AshitaCore:GetPacketManager():AddOutgoingPacket(0x33, packet);
end

local function name_from_packet(data, idOffset, indexOffset)
    local id    = struct.unpack('I', data, idOffset + 1);
    local index = struct.unpack('H', data, indexOffset + 1);
    local ent   = AshitaCore:GetMemoryManager():GetEntity();
    if (ent:GetServerId(index) ~= id) then return id, nil; end
    return id, ent:GetName(index);
end

ashita.events.register('packet_in', 'autotrade_packet_in', function (e)
    if (not state.settings.enabled) then return; end

    -- Incoming 0x021: Trade request (someone wants to trade us)
    if (e.id == 0x021) then
        local id, name = name_from_packet(e.data, 0x04, 0x08);
        if (not is_partner(name)) then return; end

        state.partner = id;
        state.counter = 0;
        ashita.tasks.once(state.settings.delay, function ()
            send_trade_response(0, 0);
        end);
        msg('Accepting trade from ' .. name .. '.');
        return;
    end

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
            if (state.partner ~= nil and id == state.partner) then
                local counter = state.counter;
                ashita.tasks.once(state.settings.delay, function ()
                    send_trade_response(2, counter);
                end);
                msg('Partner confirmed, confirming trade.');
            end
        elseif (kind == 1 or kind == 9) then
            state.partner = nil;
            state.counter = 0;
        end
        return;
    end
end);

ashita.events.register('command', 'autotrade_command', function (e)
    local args = e.command:args();
    if (#args == 0 or (args[1]:lower() ~= '/autotrade' and args[1]:lower() ~= '/at')) then return; end
    e.blocked = true;

    local sub = (args[2] or ''):lower();
    if (sub == 'add' and args[3]) then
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
        msg('/autotrade add <name> | remove <name> | list | on | off');
    end
end);

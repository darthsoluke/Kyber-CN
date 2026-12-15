// Licensed under GPLv3.
#pragma once

#include <algorithm>
#include <charconv>
#include <cstdint>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace Kyber
{
struct RoomCommand
{
    std::string name;
    std::string args;
    std::string originalName;
    uint32_t targetSession = 0;

    static bool Number(std::string_view text, uint64_t minValue, uint64_t maxValue)
    {
        if (text.empty()) return false;
        uint64_t value = 0;
        auto result = std::from_chars(text.data(), text.data() + text.size(), value);
        return result.ec == std::errc{} && result.ptr == text.data() + text.size() && value >= minValue && value <= maxValue;
    }

    static std::string_view Token(std::string_view& input)
    {
        auto token = input.substr(0, input.find(' '));
        input.remove_prefix(token.size());
        while (!input.empty() && input.front() == ' ') input.remove_prefix(1);
        return token;
    }

    static bool ValidMap(std::string_view map, std::string_view mode)
    {
        auto identifier = [](std::string_view s) {
            return !s.empty() && s.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-/") == s.npos;
        };
        return identifier(map) && identifier(mode) && map.front() != '/' && map.back() != '/' &&
               map.find('/') != map.npos && map.find("//") == map.npos && mode.find('/') == mode.npos &&
               map.size() <= 240 && mode.size() <= 80;
    }

    bool Parse(std::string_view input)
    {
        if (input.empty() || input.size() > 384 || input.find_first_of(";|\r\n") != input.npos ||
            std::any_of(input.begin(), input.end(), [](unsigned char c) { return c < 32 || c == 127; })) return false;
        targetSession = 0;
        originalName = Token(input);
        name = originalName;
        for (char& c : name) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        args = input;
        if (name == "kyber.broadcast") return !input.empty() && input.size() <= 127;
        if (name == "kyber.restart" || name == "kyber.startgame" || name == "kyber.toggletimer" ||
            name == "kyber.fullteamswap" || name == "kyber.shuffleteams") return input.empty();

        const auto first = Token(input);
        if (name == "kyber.kickplayerbyid" || name == "kyber.banplayerbyid")
            return Number(first, 1, UINT64_MAX) && input.size() <= 127;
        if (name == "kyber.loadlevel" || name == "kyber.addlevel") return ValidMap(first, input);
        if (name == "kyber.localmoderator")
            return Number(first, 1, UINT32_MAX) && (input == "0" || input == "1");
        if (name == "kyber.setteambyid" || name == "kyber.setteam" || name == "kyber.setteambyindex")
        {
            const auto team = Token(input);
            if (team != "1" && team != "2") return false;
            if (name == "kyber.setteambyid")
                return Number(first, 1, UINT64_MAX) && (input.empty() || Number(input, 1, UINT32_MAX));
            return input.empty() && (name == "kyber.setteam" ? !first.empty() : Number(first, 0, 63));
        }
        if (!input.empty()) return false;
        if (name == "autoplayers.forcefillgameplaybotsteam1" || name == "autoplayers.forcefillgameplaybotsteam2")
            return first.empty() || Number(first, 0, 32);
        if (name == "autoplayers.aimnoisescale") return first.empty() || Number(first, 0, 12);
        if (name == "kyber.enableshuffleteams" || name == "autoplayers.updateai" || name == "autoplayers.ignorehumanplayers" ||
            name == "syncedgame.enablefriendlyfire" || name == "syncedgame.disableregeneratehealth")
            return first.empty() || first == "0" || first == "1";
        return false;
    }
};

// RPC threads only submit values. Invalidate the entire batch at a map boundary.
class RoomCommandQueue
{
public:
    void SetReady(bool ready)
    {
        std::lock_guard lock(m_mutex);
        m_ready = ready;
        m_changingLevel = false;
        if (!ready)
        {
            ++m_epoch;
            m_commands.clear();
        }
    }

    bool Submit(RoomCommand command)
    {
        std::lock_guard lock(m_mutex);
        if (!m_ready || m_commands.size() >= 64 || m_changingLevel) return false;
        if (command.name == "kyber.loadlevel" || command.name == "kyber.restart") m_changingLevel = true;
        m_commands.push_back(std::move(command));
        return true;
    }

    template<class Apply>
    void Process(Apply apply)
    {
        std::vector<RoomCommand> batch;
        uint64_t epoch;
        {
            std::lock_guard lock(m_mutex);
            if (m_commands.empty()) return;
            epoch = m_epoch;
            batch.swap(m_commands);
            m_changingLevel = false;
        }
        for (const auto& command : batch)
        {
            {
                std::lock_guard lock(m_mutex);
                if (m_epoch != epoch) return;
            }
            apply(command);
        }
    }

private:
    std::mutex m_mutex;
    std::vector<RoomCommand> m_commands;
    uint64_t m_epoch = 0;
    bool m_ready = false;
    bool m_changingLevel = false;
};

} // namespace Kyber

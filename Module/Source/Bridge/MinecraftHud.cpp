// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#include <Bridge/MinecraftHud.h>

#include <nlohmann/json.hpp>

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <set>
#include <stdexcept>

namespace Kyber
{
namespace
{
using Json = nlohmann::json;
int Integer(const Json& object, const char* key, int fallback, int minimum, int maximum)
{
    const auto found = object.find(key);
    if (found == object.end())
    {
        return fallback;
    }
    if (!found->is_number_integer())
    {
        throw std::runtime_error("HUD field must be an integer");
    }
    const auto value = found->get<int64_t>();
    if (value < minimum || value > maximum)
    {
        throw std::runtime_error("HUD integer is outside its limit");
    }
    return static_cast<int>(value);
}
float Number(const Json& object, const char* key, float fallback, float minimum, float maximum)
{
    const auto found = object.find(key);
    if (found == object.end())
    {
        return fallback;
    }
    if (!found->is_number())
    {
        throw std::runtime_error("HUD field must be a number");
    }
    const auto value = found->get<float>();
    if (!std::isfinite(value) || value < minimum || value > maximum)
    {
        throw std::runtime_error("Invalid HUD number");
    }
    return value;
}
size_t Utf8Codepoints(const std::string& value)
{
    size_t count = 0;
    for (size_t i = 0; i < value.size();)
    {
        const auto lead = static_cast<unsigned char>(value[i]);
        size_t bytes = 0;
        uint32_t codepoint = 0;
        if (lead <= 0x7f) { bytes = 1; codepoint = lead; }
        else if (lead >= 0xc2 && lead <= 0xdf) { bytes = 2; codepoint = lead & 0x1f; }
        else if (lead >= 0xe0 && lead <= 0xef) { bytes = 3; codepoint = lead & 0x0f; }
        else if (lead >= 0xf0 && lead <= 0xf4) { bytes = 4; codepoint = lead & 0x07; }
        else throw std::runtime_error("HUD text is not valid UTF-8");
        if (i + bytes > value.size()) throw std::runtime_error("HUD text is not valid UTF-8");
        for (size_t j = 1; j < bytes; ++j)
        {
            const auto next = static_cast<unsigned char>(value[i + j]);
            if ((next & 0xc0) != 0x80) throw std::runtime_error("HUD text is not valid UTF-8");
            codepoint = (codepoint << 6) | (next & 0x3f);
        }
        if ((bytes == 2 && codepoint < 0x80) || (bytes == 3 && codepoint < 0x800) ||
            (bytes == 4 && codepoint < 0x10000) || codepoint > 0x10ffff || (codepoint >= 0xd800 && codepoint <= 0xdfff))
            throw std::runtime_error("HUD text is not valid UTF-8");
        i += bytes;
        ++count;
    }
    return count;
}
uint64_t Tick(const Json& object)
{
    const auto found = object.find("tick");
    if (found == object.end() || !found->is_number_integer())
    {
        throw std::runtime_error("HUD tick must be an integer");
    }
    constexpr uint64_t Maximum = 9007199254740991ULL;
    if (found->is_number_unsigned())
    {
        const auto value = found->get<uint64_t>();
        if (value > Maximum) throw std::runtime_error("HUD tick is outside its limit");
        return value;
    }
    const auto value = found->get<int64_t>();
    if (value < 0 || static_cast<uint64_t>(value) > Maximum) throw std::runtime_error("HUD tick is outside its limit");
    return static_cast<uint64_t>(value);
}
std::string Text(const Json& object, const char* key, size_t limit = 256)
{
    const auto found = object.find(key);
    if (found == object.end())
    {
        return {};
    }
    if (!found->is_string())
    {
        throw std::runtime_error("HUD field must be text");
    }
    std::string value = found->get<std::string>();
    if (value.size() > limit || value.find('\0') != std::string::npos)
    {
        throw std::runtime_error("HUD text is too large");
    }
    Utf8Codepoints(value);
    return value;
}
std::string Asset(const Json& object, const char* key)
{
    const std::string value = Text(object, key);
    if (!value.empty() &&
        (value.find("..") != std::string::npos || value.front() == '/' || value.front() == '\\' || value.find(':') != std::string::npos ||
            value.find('\\') != std::string::npos || value.size() < 4 || value.substr(value.size() - 4) != ".png"))
    {
        throw std::runtime_error("HUD asset is not a relative PNG");
    }
    return value;
}
MinecraftHudCreativeTab CreativeTab(const Json& object)
{
    if (!object.is_object())
    {
        throw std::runtime_error("Invalid creative tab");
    }
    MinecraftHudCreativeTab tab;
    tab.id = Text(object, "id", 128);
    tab.name = Text(object, "name", 96);
    tab.iconFile = Asset(object, "iconFile");
    tab.selectedSprite = Asset(object, "selectedSprite");
    tab.unselectedSprite = Asset(object, "unselectedSprite");
    tab.column = Integer(object, "column", -1, 0, 6);
    tab.top = object.value("top", true);
    tab.rightAligned = object.value("rightAligned", false);
    tab.selected = object.value("selected", false);
    if (tab.id.empty())
    {
        throw std::runtime_error("Creative tab has no identifier");
    }
    return tab;
}
MinecraftHudItem Item(const Json& object)
{
    if (!object.is_object())
    {
        throw std::runtime_error("Invalid HUD item");
    }
    MinecraftHudItem item;
    item.id = Text(object, "itemId", 128);
    item.name = Text(object, "name");
    item.iconFile = Asset(object, "iconFile");
    item.count = Integer(object, "count", 0, 0, 999999);
    item.maxDamage = Integer(object, "maxDamage", 0, 0, 1000000000);
    item.damage = Integer(object, "damage", 0, 0, 1000000000);
    if (item.maxDamage && item.damage > item.maxDamage)
    {
        throw std::runtime_error("Invalid item durability");
    }
    return item;
}
struct Layout
{
    float scale = 1, left = 0, top = 0;
};
Layout MenuLayout(const MinecraftHudSnapshot& snapshot, int width, int height)
{
    const float scale = std::max(1.0f, std::min({ 4.0f, std::floor(width / 320.0f), std::floor(height / 240.0f) }));
    return { scale, (width - snapshot.screenWidth * scale) * 0.5f, (height - snapshot.screenHeight * scale) * 0.5f };
}
int CreativeTabX(const MinecraftHudSnapshot& snapshot, const MinecraftHudCreativeTab& tab)
{
    return tab.rightAligned ? snapshot.screenWidth - 27 * (7 - tab.column) + 1 : 27 * tab.column;
}
int CreativeTabY(const MinecraftHudSnapshot& snapshot, const MinecraftHudCreativeTab& tab)
{
    return tab.top ? -32 : snapshot.screenHeight - 4;
}
class Drawing
{
public:
    Drawing(int width, int height)
        : m_width(width)
        , m_height(height)
    {}
    void Rect(float x, float y, float width, float height, glm::vec4 color, const std::string& texture = {}, glm::vec4 uv = { 0, 0, 1, 1 })
    {
        if (width <= 0 || height <= 0)
        {
            return;
        }
        if (m_frame.batches.empty() || m_frame.batches.back().textureFile != texture)
        {
            m_frame.batches.push_back({ texture, {} });
        }
        auto& vertices = m_frame.batches.back().vertices;
        const float left = x * 2 / m_width - 1, right = (x + width) * 2 / m_width - 1;
        const float top = 1 - y * 2 / m_height, bottom = 1 - (y + height) * 2 / m_height;
        const float textured = texture.empty() ? 0.0f : 1.0f;
        const MinecraftHudVertex a{ { left, top, 0 }, color, { uv.x, uv.y }, textured };
        const MinecraftHudVertex b{ { right, top, 0 }, color, { uv.z, uv.y }, textured };
        const MinecraftHudVertex c{ { right, bottom, 0 }, color, { uv.z, uv.w }, textured };
        const MinecraftHudVertex d{ { left, bottom, 0 }, color, { uv.x, uv.w }, textured };
        vertices.insert(vertices.end(), { a, b, c, a, c, d });
    }
    void Digits(int number, float right, float bottom, float scale, glm::vec4 color)
    {
        constexpr std::array<std::array<uint8_t, 5>, 10> font = { { { 7, 5, 5, 5, 7 }, { 2, 6, 2, 2, 7 }, { 7, 1, 7, 4, 7 },
            { 7, 1, 7, 1, 7 }, { 5, 5, 7, 1, 1 }, { 7, 4, 7, 1, 7 }, { 7, 4, 7, 5, 7 }, { 7, 1, 1, 1, 1 }, { 7, 5, 7, 5, 7 },
            { 7, 5, 7, 1, 7 } } };
        const std::string digits = std::to_string(std::max(number, 0));
        float x = right - digits.size() * 4 * scale;
        for (char digit : digits)
        {
            for (int row = 0; row < 5; ++row)
            {
                for (int column = 0; column < 3; ++column)
                {
                    if (font[digit - '0'][row] & (4 >> column))
                    {
                        Rect(x + column * scale, bottom - (5 - row) * scale, scale, scale, color);
                    }
                }
            }
            x += 4 * scale;
        }
    }
    void TinyText(const std::string& value, float x, float y, float maxWidth, float scale, glm::vec4 color)
    {
        // Compact 3x5 UI font for the native search field. The real query still
        // lives in Minecraft's EditBox; this mirrors its text without inventing
        // a separate search implementation.
        const auto glyph = [](char raw) -> std::array<uint8_t, 5> {
            const char c = static_cast<char>(std::toupper(static_cast<unsigned char>(raw)));
            switch (c)
            {
            case 'A': return { 2, 5, 7, 5, 5 }; case 'B': return { 6, 5, 6, 5, 6 }; case 'C': return { 3, 4, 4, 4, 3 };
            case 'D': return { 6, 5, 5, 5, 6 }; case 'E': return { 7, 4, 6, 4, 7 }; case 'F': return { 7, 4, 6, 4, 4 };
            case 'G': return { 3, 4, 5, 5, 3 }; case 'H': return { 5, 5, 7, 5, 5 }; case 'I': return { 7, 2, 2, 2, 7 };
            case 'J': return { 1, 1, 1, 5, 2 }; case 'K': return { 5, 5, 6, 5, 5 }; case 'L': return { 4, 4, 4, 4, 7 };
            case 'M': return { 5, 7, 7, 5, 5 }; case 'N': return { 5, 7, 7, 7, 5 }; case 'O': return { 2, 5, 5, 5, 2 };
            case 'P': return { 6, 5, 6, 4, 4 }; case 'Q': return { 2, 5, 5, 3, 1 }; case 'R': return { 6, 5, 6, 5, 5 };
            case 'S': return { 3, 4, 2, 1, 6 }; case 'T': return { 7, 2, 2, 2, 2 }; case 'U': return { 5, 5, 5, 5, 7 };
            case 'V': return { 5, 5, 5, 5, 2 }; case 'W': return { 5, 5, 7, 7, 5 }; case 'X': return { 5, 5, 2, 5, 5 };
            case 'Y': return { 5, 5, 2, 2, 2 }; case 'Z': return { 7, 1, 2, 4, 7 };
            case '0': return { 7, 5, 5, 5, 7 }; case '1': return { 2, 6, 2, 2, 7 }; case '2': return { 6, 1, 2, 4, 7 };
            case '3': return { 6, 1, 2, 1, 6 }; case '4': return { 5, 5, 7, 1, 1 }; case '5': return { 7, 4, 6, 1, 6 };
            case '6': return { 3, 4, 6, 5, 2 }; case '7': return { 7, 1, 2, 2, 2 }; case '8': return { 2, 5, 2, 5, 2 };
            case '9': return { 2, 5, 3, 1, 6 }; case ':': return { 0, 2, 0, 2, 0 }; case '-': return { 0, 0, 7, 0, 0 };
            case '_': return { 0, 0, 0, 0, 7 }; case '.': return { 0, 0, 0, 0, 2 }; case '/': return { 4, 2, 2, 1, 1 };
            case ' ': return { 0, 0, 0, 0, 0 };
            case '?': return { 6, 1, 2, 0, 2 };
            default: return { 0, 0, 0, 0, 0 };
            }
        };
        const float advance = 4 * scale;
        std::vector<char> characters;
        characters.reserve(Utf8Codepoints(value));
        for (size_t i = 0; i < value.size();)
        {
            const auto lead = static_cast<unsigned char>(value[i]);
            const size_t bytes = lead <= 0x7f ? 1 : lead <= 0xdf ? 2 : lead <= 0xef ? 3 : 4;
            characters.push_back(lead <= 0x7f ? static_cast<char>(lead) : '?');
            i += bytes;
        }
        const size_t limit = std::min(characters.size(), static_cast<size_t>(std::max(0.0f, std::floor(maxWidth / advance))));
        const size_t begin = characters.size() - limit;
        for (size_t i = 0; i < limit; ++i)
        {
            const auto rows = glyph(characters[begin + i]);
            for (int row = 0; row < 5; ++row)
            {
                for (int column = 0; column < 3; ++column)
                {
                    if ((rows[row] & (4 >> column)) != 0)
                    {
                        Rect(x + (i * 4 + column) * scale, y + row * scale, scale, scale, color);
                    }
                }
            }
        }
    }
    void Icon(const MinecraftHudItem& item, float x, float y, float scale)
    {
        if (!item.count)
        {
            return;
        }
        if (!item.iconFile.empty())
        {
            Rect(x, y, 16 * scale, 16 * scale, { 1, 1, 1, 1 }, item.iconFile);
        }
        else
        {
            Rect(x + 3 * scale, y + 3 * scale, 10 * scale, 10 * scale, { 0.45f, 0.48f, 0.5f, 1 });
        }
        if (item.maxDamage && item.damage)
        {
            const float remaining = 1.0f - static_cast<float>(item.damage) / item.maxDamage;
            Rect(x + scale, y + 13 * scale, 14 * scale, 2 * scale, { 0, 0, 0, 1 });
            Rect(x + scale, y + 13 * scale, 13 * scale * remaining, scale, { 1 - remaining, remaining, 0, 1 });
        }
        if (item.count > 1)
        {
            Digits(item.count, x + 16 * scale + scale, y + 16 * scale + scale, scale, { 0, 0, 0, 1 });
            Digits(item.count, x + 16 * scale, y + 16 * scale, scale, { 1, 1, 1, 1 });
        }
    }
    MinecraftHudFrame Finish(uint32_t slots)
    {
        m_frame.slotCount = slots;
        return std::move(m_frame);
    }

private:
    int m_width, m_height;
    MinecraftHudFrame m_frame;
};
} // namespace

bool MinecraftHudState::Apply(const Json& packet, const std::string& expectedControlSession)
{
    if (expectedControlSession.empty() || Text(packet, "controlSession", 128) != expectedControlSession)
    {
        return false;
    }
    const std::string kind = Text(packet, "kind", 32);
    if (kind == "control_status")
    {
        MinecraftHudSnapshot next = m_snapshot;
        const uint64_t statusTick = Tick(packet);
        if (m_statusTick && statusTick < m_statusTick)
        {
            return false;
        }
        next.world = Text(packet, "world", 256);
        next.session = Text(packet, "session", 64);
        next.controlSession = expectedControlSession;
        next.active = packet.value("active", false);
        next.reason = Text(packet, "reason");
        next.screen = Text(packet, "screen", 128);
        next.containerId = Integer(packet, "containerId", -1, -1, 1000000);
        next.guiWidth = Integer(packet, "guiWidth", 0, 0, 16384);
        next.guiHeight = Integer(packet, "guiHeight", 0, 0, 16384);
        next.screenLeft = Integer(packet, "screenLeft", 0, -16384, 16384);
        next.screenTop = Integer(packet, "screenTop", 0, -16384, 16384);
        next.creative = packet.value("creative", false);
        const bool hasContainer = !next.screen.empty() && next.containerId >= 0;
        next.menuOpen = next.active && hasContainer;
        // Minecraft exports zero dimensions for gameplay and screens without a container.
        // Keep real container dimensions strict even while a control lease is inactive.
        next.screenWidth = Integer(packet, "screenWidth", 176, hasContainer ? 16 : 0, 2048);
        next.screenHeight = Integer(packet, "screenHeight", 166, hasContainer ? 16 : 0, 2048);
        if (!next.screenWidth)
        {
            next.screenWidth = 176;
        }
        if (!next.screenHeight)
        {
            next.screenHeight = 166;
        }
        next.selectedSlot = Integer(packet, "selectedSlot", 0, 0, 8);
        next.health = Number(packet, "health", 20, 0, 1000000);
        next.maxHealth = Number(packet, "maxHealth", 20, 0.01f, 1000000);
        next.food = Number(packet, "food", 20, 0, 20);
        next.xp = Number(packet, "xp", 0, 0, 1);
        next.xpLevel = Integer(packet, "xpLevel", 0, 0, 1000000);
        next.breakProgress = Number(packet, "breakProgress", 0, 0, 1);
        if (next.creative)
        {
            next.creativeTab = Text(packet, "creativeTab", 128);
            next.creativeSearch = Text(packet, "creativeSearch", 200);
            next.creativeScroll = Number(packet, "creativeScroll", 0, 0, 1);
            next.creativeCanScroll = packet.value("creativeCanScroll", false);
            next.creativeSearchFocused = packet.value("creativeSearchFocused", false);
            next.creativeSearchVisible = packet.value("creativeSearchVisible", false);
            if (next.guiWidth <= 0 || next.guiHeight <= 0 || Utf8Codepoints(next.creativeSearch) > 50 || next.creativeTab.empty())
            {
                throw std::runtime_error("Incomplete creative screen view state");
            }
        }
        else
        {
            next.creativeTab.clear();
            next.creativeSearch.clear();
            next.creativeTabs.clear();
            next.creativeScroll = 0;
            next.creativeCanScroll = next.creativeSearchFocused = next.creativeSearchVisible = false;
        }
        next.usingItem = packet.value("usingItem", false);
        const auto hotbar = packet.find("hotbar");
        if (hotbar == packet.end() || !hotbar->is_array() || hotbar->size() != 9)
        {
            throw std::runtime_error("HUD hotbar must contain nine slots");
        }
        next.hotbar.clear();
        for (const auto& item : *hotbar)
        {
            next.hotbar.push_back(Item(item));
        }
        if (packet.contains("carriedItem"))
        {
            next.carried = Item(packet.at("carriedItem"));
        }
        if (packet.contains("assets"))
        {
            const auto& assets = packet.at("assets");
            next.assets = { Asset(assets, "hotbar"), Asset(assets, "hotbarSelection"), Asset(assets, "heartFull"),
                Asset(assets, "heartEmpty"), Asset(assets, "foodFull"), Asset(assets, "foodEmpty"), Asset(assets, "inventory"),
                Asset(assets, "heartHalf"), Asset(assets, "foodHalf") };
            next.assets.creativeScroller = Asset(packet, "creativeScroller");
            next.assets.creativeScrollerDisabled = Asset(packet, "creativeScrollerDisabled");
            next.assets.creativeSearch = Asset(packet, "creativeSearchSprite");
        }
        const bool menuGeometryChanged = next.screenWidth != m_snapshot.screenWidth || next.screenHeight != m_snapshot.screenHeight ||
                                         next.guiWidth != m_snapshot.guiWidth || next.guiHeight != m_snapshot.guiHeight ||
                                         next.screenLeft != m_snapshot.screenLeft || next.screenTop != m_snapshot.screenTop;
        const bool creativeViewChanged = next.creative != m_snapshot.creative || next.creativeTab != m_snapshot.creativeTab ||
                                         next.creativeSearch != m_snapshot.creativeSearch || next.creativeScroll != m_snapshot.creativeScroll;
        if (!next.menuOpen || next.containerId != m_snapshot.containerId || next.screen != m_snapshot.screen ||
            expectedControlSession != m_snapshot.controlSession || menuGeometryChanged || creativeViewChanged)
        {
            next.slots.clear();
            next.backgroundFile.clear();
            m_received.clear();
            m_batches.clear();
            m_expectedBatches = 0;
        }
        if (!next.creative || creativeViewChanged || menuGeometryChanged || next.containerId != m_snapshot.containerId ||
            next.screen != m_snapshot.screen || expectedControlSession != m_snapshot.controlSession)
        {
            next.creativeTabs.clear();
            m_creativeUiTick = 0;
            m_creativeUiContainer = -1;
            m_creativeUiExpectedBatches = 0;
            m_creativeUiReceived.clear();
            m_creativeUiBatches.clear();
        }
        m_statusTick = statusTick;
        m_snapshot = std::move(next);
        m_nativeGuiSnapshot = {};
        return true;
    }
    if (kind == "creative_ui")
    {
        if (!m_snapshot.active || !m_snapshot.menuOpen || !m_snapshot.creative ||
            expectedControlSession != m_snapshot.controlSession)
        {
            return false;
        }
        const uint64_t tick = Tick(packet);
        const int container = Integer(packet, "containerId", -1, 0, 32767);
        const size_t batch = Integer(packet, "batch", -1, 0, 7), batches = Integer(packet, "batches", 0, 1, 8);
        if (Text(packet, "world", 256) != m_snapshot.world || Text(packet, "session", 64) != m_snapshot.session ||
            Text(packet, "controlSession", 128) != m_snapshot.controlSession || tick != m_statusTick || container != m_snapshot.containerId ||
            Text(packet, "screen", 128) != m_snapshot.screen ||
            Integer(packet, "screenWidth", 0, 16, 2048) != m_snapshot.screenWidth ||
            Integer(packet, "screenHeight", 0, 16, 2048) != m_snapshot.screenHeight ||
            Integer(packet, "guiWidth", 0, 1, 16384) != m_snapshot.guiWidth ||
            Integer(packet, "guiHeight", 0, 1, 16384) != m_snapshot.guiHeight ||
            Integer(packet, "screenLeft", 0, -16384, 16384) != m_snapshot.screenLeft ||
            Integer(packet, "screenTop", 0, -16384, 16384) != m_snapshot.screenTop ||
            Text(packet, "creativeTab", 128) != m_snapshot.creativeTab ||
            Text(packet, "creativeSearch", 200) != m_snapshot.creativeSearch ||
            Number(packet, "creativeScroll", -1, 0, 1) != m_snapshot.creativeScroll ||
            packet.value("creativeCanScroll", false) != m_snapshot.creativeCanScroll ||
            packet.value("creativeSearchFocused", false) != m_snapshot.creativeSearchFocused ||
            packet.value("creativeSearchVisible", false) != m_snapshot.creativeSearchVisible || batch >= batches)
        {
            return false;
        }
        const auto& tabs = packet.at("tabs");
        if (!tabs.is_array() || tabs.empty() || tabs.size() > 4 || (batch + 1 < batches && tabs.size() != 4))
        {
            throw std::runtime_error("Invalid creative UI chunk");
        }
        if (!m_creativeUiExpectedBatches || tick != m_creativeUiTick || container != m_creativeUiContainer || batches != m_creativeUiExpectedBatches)
        {
            m_creativeUiTick = tick;
            m_creativeUiContainer = container;
            m_creativeUiExpectedBatches = batches;
            m_creativeUiReceived.assign(batches, false);
            m_creativeUiBatches.assign(batches, {});
        }
        if (m_creativeUiReceived[batch])
        {
            return false;
        }
        std::vector<MinecraftHudCreativeTab> part;
        part.reserve(tabs.size());
        for (const auto& tab : tabs)
        {
            part.push_back(CreativeTab(tab));
        }
        m_creativeUiBatches[batch] = std::move(part);
        m_creativeUiReceived[batch] = true;
        if (!std::all_of(m_creativeUiReceived.begin(), m_creativeUiReceived.end(), [](bool received) { return received; }))
        {
            return true;
        }
        std::set<std::string> tabIds;
        std::vector<MinecraftHudCreativeTab> complete;
        for (const auto& chunk : m_creativeUiBatches)
        {
            for (const auto& tab : chunk)
            {
                if (!tabIds.insert(tab.id).second)
                {
                    throw std::runtime_error("Duplicate creative tab id");
                }
                complete.push_back(tab);
            }
        }
        if (complete.empty() || complete.size() > 32 ||
            std::count_if(complete.begin(), complete.end(), [](const auto& tab) { return tab.selected; }) != 1 ||
            std::none_of(complete.begin(), complete.end(), [this](const auto& tab) { return tab.selected && tab.id == m_snapshot.creativeTab; }))
        {
            m_creativeUiExpectedBatches = 0;
            m_creativeUiReceived.clear();
            m_creativeUiBatches.clear();
            throw std::runtime_error("Incomplete creative UI frame");
        }
        m_snapshot.creativeTabs = std::move(complete);
        return true;
    }
    if (kind != "inventory" || !m_snapshot.active || !m_snapshot.menuOpen)
    {
        return false;
    }
    const int container = Integer(packet, "containerId", -1, 0, 1000000);
    if (container != m_snapshot.containerId)
    {
        return false;
    }
    const uint64_t tick = Tick(packet);
    const size_t batch = Integer(packet, "batch", -1, 0, 15), batches = Integer(packet, "batches", 0, 1, 16);
    if (batch >= batches)
    {
        throw std::runtime_error("Invalid inventory batch");
    }
    if (m_expectedBatches && tick < m_tick)
    {
        return false;
    }
    const auto& slots = packet.at("slots");
    if (!slots.is_array() || slots.size() > 8)
    {
        throw std::runtime_error("Invalid inventory slot batch");
    }
    std::vector<MinecraftHudSlot> part;
    for (const auto& slot : slots)
    {
        part.push_back({ Integer(slot, "slot", -1, 0, 127), Integer(slot, "inventoryIndex", -1, -1, 1000000),
            Integer(slot, "x", 0, -8192, 8192), Integer(slot, "y", 0, -8192, 8192), Item(slot) });
    }
    const auto background = Asset(packet, "backgroundFile");
    const int width = Integer(packet, "screenWidth", m_snapshot.screenWidth, 16, 2048);
    const int height = Integer(packet, "screenHeight", m_snapshot.screenHeight, 16, 2048);
    const int backgroundWidth = Integer(packet, "backgroundWidth", 256, 16, 4096);
    const int backgroundHeight = Integer(packet, "backgroundHeight", 256, 16, 4096);
    const int guiWidth = Integer(packet, "guiWidth", m_snapshot.guiWidth, 0, 16384);
    const int guiHeight = Integer(packet, "guiHeight", m_snapshot.guiHeight, 0, 16384);
    const int screenLeft = Integer(packet, "screenLeft", m_snapshot.screenLeft, -16384, 16384);
    const int screenTop = Integer(packet, "screenTop", m_snapshot.screenTop, -16384, 16384);
    const bool creative = packet.value("creative", m_snapshot.creative);
    const std::string creativeTab = creative ? Text(packet, "creativeTab", 128) : std::string{};
    const std::string creativeSearch = creative ? Text(packet, "creativeSearch", 200) : std::string{};
    const float creativeScroll = creative ? Number(packet, "creativeScroll", 0, 0, 1) : 0;
    const bool creativeCanScroll = creative && packet.value("creativeCanScroll", false);
    const bool creativeSearchFocused = creative && packet.value("creativeSearchFocused", false);
    const bool creativeSearchVisible = creative && packet.value("creativeSearchVisible", false);
    if (creative && (tick != m_statusTick || packet.contains("creativeTabs")))
    {
        return false;
    }
    std::vector<MinecraftHudCreativeTab> creativeTabs = m_snapshot.creativeTabs;
    if (creative)
    {
        if (creativeTab.empty() || Utf8Codepoints(creativeSearch) > 50 || creativeTabs.empty() ||
            std::count_if(creativeTabs.begin(), creativeTabs.end(), [](const auto& tab) { return tab.selected; }) != 1 || background.empty())
        {
            throw std::runtime_error("Incomplete creative inventory metadata");
        }
    }
    if (!background.empty() && (width > backgroundWidth || height > backgroundHeight))
    {
        throw std::runtime_error("Inventory image crop exceeds the PNG size");
    }
    const auto carried = packet.contains("carriedItem") ? Item(packet.at("carriedItem")) : m_snapshot.carried;
    if (!m_expectedBatches || tick != m_tick || container != m_container)
    {
        m_tick = tick;
        m_container = container;
        m_expectedBatches = batches;
        m_received.assign(batches, false);
        m_batches.assign(batches, {});
        m_backgroundFile = background;
        m_width = width;
        m_height = height;
        m_backgroundWidth = backgroundWidth;
        m_backgroundHeight = backgroundHeight;
        m_carried = carried;
        m_guiWidth = guiWidth;
        m_guiHeight = guiHeight;
        m_screenLeft = screenLeft;
        m_screenTop = screenTop;
        m_creative = creative;
        m_creativeTab = creativeTab;
        m_creativeSearch = creativeSearch;
        m_creativeScroll = creativeScroll;
        m_creativeTabs = creativeTabs;
        m_creativeCanScroll = creativeCanScroll;
        m_creativeSearchFocused = creativeSearchFocused;
        m_creativeSearchVisible = creativeSearchVisible;
    }
    const auto sameTabs = [](const auto& left, const auto& right) {
        if (left.size() != right.size()) return false;
        for (size_t index = 0; index < left.size(); ++index)
        {
            const auto& a = left[index];
            const auto& b = right[index];
            if (a.id != b.id || a.name != b.name || a.iconFile != b.iconFile || a.selectedSprite != b.selectedSprite ||
                a.unselectedSprite != b.unselectedSprite || a.column != b.column || a.top != b.top || a.rightAligned != b.rightAligned ||
                a.selected != b.selected)
            {
                return false;
            }
        }
        return true;
    };
    if (batches != m_expectedBatches || width != m_width || height != m_height || background != m_backgroundFile ||
        backgroundWidth != m_backgroundWidth || backgroundHeight != m_backgroundHeight || carried.id != m_carried.id ||
        carried.count != m_carried.count || carried.iconFile != m_carried.iconFile || carried.damage != m_carried.damage ||
        guiWidth != m_guiWidth || guiHeight != m_guiHeight || screenLeft != m_screenLeft || screenTop != m_screenTop ||
        creative != m_creative || creativeTab != m_creativeTab || creativeSearch != m_creativeSearch || creativeScroll != m_creativeScroll ||
        creativeCanScroll != m_creativeCanScroll || creativeSearchFocused != m_creativeSearchFocused ||
        creativeSearchVisible != m_creativeSearchVisible || !sameTabs(creativeTabs, m_creativeTabs))
    {
        throw std::runtime_error("Inventory metadata changed inside a batch");
    }
    m_batches[batch] = std::move(part);
    m_received[batch] = true;
    if (!std::all_of(m_received.begin(), m_received.end(), [](bool received) { return received; }))
    {
        return true;
    }
    std::set<int> ids;
    std::vector<MinecraftHudSlot> full;
    for (const auto& pending : m_batches)
    {
        for (const auto& slot : pending)
        {
            if (!ids.insert(slot.slot).second)
            {
                throw std::runtime_error("Duplicate inventory slot");
            }
            full.push_back(slot);
        }
    }
    m_snapshot.slots = std::move(full);
    m_snapshot.backgroundFile = m_backgroundFile;
    m_snapshot.screenWidth = m_width;
    m_snapshot.screenHeight = m_height;
    m_snapshot.backgroundWidth = m_backgroundWidth;
    m_snapshot.backgroundHeight = m_backgroundHeight;
    m_snapshot.carried = m_carried;
    m_snapshot.guiWidth = m_guiWidth;
    m_snapshot.guiHeight = m_guiHeight;
    m_snapshot.screenLeft = m_screenLeft;
    m_snapshot.screenTop = m_screenTop;
    m_snapshot.creative = m_creative;
    m_snapshot.creativeTab = m_creativeTab;
    m_snapshot.creativeSearch = m_creativeSearch;
    m_snapshot.creativeScroll = m_creativeScroll;
    m_snapshot.creativeTabs = m_creativeTabs;
    m_snapshot.creativeCanScroll = m_creativeCanScroll;
    m_snapshot.creativeSearchFocused = m_creativeSearchFocused;
    m_snapshot.creativeSearchVisible = m_creativeSearchVisible;
    return true;
}
void MinecraftHudState::Clear()
{
    m_snapshot = {};
    m_nativeGuiSnapshot = {};
    m_tick = 0;
    m_container = -1;
    m_expectedBatches = 0;
    m_received.clear();
    m_batches.clear();
    m_guiWidth = m_guiHeight = m_screenLeft = m_screenTop = 0;
    m_creative = false;
    m_creativeTab.clear();
    m_creativeSearch.clear();
    m_creativeScroll = 0;
    m_creativeTabs.clear();
    m_creativeCanScroll = m_creativeSearchFocused = m_creativeSearchVisible = false;
}
const MinecraftHudSnapshot& MinecraftHudState::Snapshot() const
{
    return m_nativeGuiSnapshot.nativeGui ? m_nativeGuiSnapshot : m_snapshot;
}
void MinecraftHudState::SetGameplayState(const MinecraftGameplaySnapshot& gameplay)
{
    m_snapshot.gameplay = gameplay;
    m_nativeGuiSnapshot.gameplay = gameplay;
}
void MinecraftHudState::SetNativeGuiFrame(std::shared_ptr<const MinecraftGuiSurfaceFrame> frame)
{
    m_nativeGuiSnapshot = {};
    if (!frame || !m_snapshot.active ||
        frame->identity.world != m_snapshot.world || frame->identity.session != m_snapshot.session ||
        frame->identity.controlSession != m_snapshot.controlSession) return;
    // GPU readback can trail a tick. A still-fresh capture of the same screen
    // remains usable; an older, different screen must never supply a click map.
    if (frame->tick < m_statusTick && (frame->screen != m_snapshot.screen || frame->menuOpen != m_snapshot.menuOpen ||
        frame->creative != m_snapshot.creative || frame->containerId != m_snapshot.containerId ||
        frame->guiWidth != m_snapshot.guiWidth || frame->guiHeight != m_snapshot.guiHeight ||
        (frame->menuOpen && (frame->screenLeft != m_snapshot.screenLeft || frame->screenTop != m_snapshot.screenTop ||
            frame->screenWidth != m_snapshot.screenWidth || frame->screenHeight != m_snapshot.screenHeight)))) return;
    m_nativeGuiSnapshot = m_snapshot;
    auto& view = m_nativeGuiSnapshot;
    view.screen = frame->screen;
    view.menuOpen = frame->menuOpen;
    view.creative = frame->creative;
    view.containerId = frame->containerId;
    view.guiWidth = frame->guiWidth;
    view.guiHeight = frame->guiHeight;
    view.screenLeft = frame->screenLeft;
    view.screenTop = frame->screenTop;
    view.screenWidth = frame->screenWidth;
    view.screenHeight = frame->screenHeight;
    // Slot metadata may belong to an older picker; native Screen handles clicks.
    view.slots.clear();
    view.nativeGui = std::move(frame);
}

MinecraftHudHit HitTestMinecraftHud(const MinecraftHudSnapshot& snapshot, int width, int height, glm::vec2 cursor)
{
    if (!snapshot.active || !snapshot.menuOpen || width <= 0 || height <= 0 || !std::isfinite(cursor.x) || !std::isfinite(cursor.y))
    {
        return {};
    }
    if (snapshot.nativeGui)
    {
        const auto& frame = *snapshot.nativeGui;
        const auto rect = MinecraftGuiSurfaceFitRect(frame, width, height);
        if (rect.width <= 0 || rect.height <= 0 || frame.guiWidth <= 0 || frame.guiHeight <= 0) return {};
        MinecraftHudHit result;
        result.containerId = frame.containerId;
        result.screenX = (cursor.x * width - rect.left) * frame.guiWidth / rect.width;
        result.screenY = (cursor.y * height - rect.top) * frame.guiHeight / rect.height;
        result.localX = static_cast<float>(result.screenX - frame.screenLeft);
        result.localY = static_cast<float>(result.screenY - frame.screenTop);
        result.insideMenu = result.localX >= 0 && result.localY >= 0 &&
            result.localX < frame.screenWidth && result.localY < frame.screenHeight;
        return result;
    }
    const auto layout = MenuLayout(snapshot, width, height);
    const float x = (cursor.x * width - layout.left) / layout.scale, y = (cursor.y * height - layout.top) / layout.scale;
    bool inside = x >= 0 && y >= 0 && x < snapshot.screenWidth && y < snapshot.screenHeight;
    if (snapshot.creative)
    {
        for (const auto& tab : snapshot.creativeTabs)
        {
            const float tabX = static_cast<float>(CreativeTabX(snapshot, tab)), tabY = static_cast<float>(CreativeTabY(snapshot, tab));
            inside |= x >= tabX && y >= tabY && x < tabX + 26 && y < tabY + 32;
        }
    }
    MinecraftHudHit result;
    result.containerId = snapshot.containerId;
    result.insideMenu = inside;
    result.localX = x;
    result.localY = y;
    result.screenX = snapshot.screenLeft + x;
    result.screenY = snapshot.screenTop + y;
    for (const auto& slot : snapshot.slots)
    {
        if (x >= slot.x && y >= slot.y && x < slot.x + 16 && y < slot.y + 16)
        {
            result.slot = slot.slot;
            break;
        }
    }
    return result;
}

MinecraftHudFrame BuildMinecraftHud(const MinecraftHudSnapshot& snapshot, int width, int height, glm::vec2 cursor)
{
    if (!snapshot.active || width <= 0 || height <= 0)
    {
        return {};
    }
    Drawing drawing(width, height);
    const auto layout = MenuLayout(snapshot, width, height);
    const float scale = layout.scale, barX = width * 0.5f - 91 * scale, barY = height - 24 * scale;
    const glm::vec4 white{ 1, 1, 1, 1 };
    drawing.Rect(barX, barY, 182 * scale, 22 * scale, snapshot.assets.hotbar.empty() ? glm::vec4{ 0.15f, 0.15f, 0.15f, 0.9f } : white,
        snapshot.assets.hotbar);
    drawing.Rect(barX - scale + snapshot.selectedSlot * 20 * scale, barY - scale, 24 * scale, 23 * scale,
        snapshot.assets.hotbarSelection.empty() ? glm::vec4{ 0.75f, 0.75f, 0.75f, 0.7f } : white, snapshot.assets.hotbarSelection);
    for (size_t i = 0; i < std::min<size_t>(9, snapshot.hotbar.size()); ++i)
    {
        const float itemX = barX + (3 + i * 20) * scale, itemY = barY + 3 * scale;
        drawing.Icon(snapshot.hotbar[i], itemX, itemY, scale);
        if (static_cast<int>(i) == snapshot.selectedSlot && snapshot.gameplay.selectedCooldownActive)
        {
            const float progress = snapshot.gameplay.selectedCooldownProgress;
            drawing.Rect(itemX, itemY + 16 * scale * (1.0f - progress), 16 * scale, 16 * scale * progress,
                { 0, 0, 0, 0.62f });
        }
        if (static_cast<int>(i) == snapshot.selectedSlot && snapshot.gameplay.usingItem && snapshot.gameplay.useDurationTicks > 0)
        {
            const float progress = 1.0f - static_cast<float>(snapshot.gameplay.useRemainingTicks) / snapshot.gameplay.useDurationTicks;
            drawing.Rect(itemX, itemY, 16 * scale * std::clamp(progress, 0.0f, 1.0f), scale,
                { 1.0f, 0.82f, 0.28f, 1 });
        }
    }
    if (!snapshot.gameplay.world.empty())
    {
        drawing.Rect(width * 0.5f - 9 * scale, barY + 21 * scale, 18 * scale, 2 * scale, { 0, 0, 0, 0.75f });
        drawing.Rect(width * 0.5f - 9 * scale, barY + 21 * scale, 18 * scale * snapshot.gameplay.attackCharge, 2 * scale,
            { 1, 1, 1, 0.95f });
        size_t iconIndex = 0;
        for (const auto& effect : snapshot.gameplay.effects)
        {
            if (effect.iconFile.empty()) continue;
            const float x = width - 24 * scale, y = 8 * scale + iconIndex * 26 * scale;
            if (y + 24 * scale > height) break;
            drawing.Rect(x, y, 18 * scale, 18 * scale, white, effect.iconFile);
            const bool asciiDuration = std::all_of(effect.durationText.begin(), effect.durationText.end(), [](unsigned char c) { return c < 0x80; });
            if (!effect.durationText.empty() && asciiDuration)
                drawing.TinyText(effect.durationText, x - 2 * scale, y + 18 * scale, 24 * scale, scale, white);
            ++iconIndex;
        }
    }
    for (int i = 0; i < 10; ++i)
    {
        const float health = snapshot.health / snapshot.maxHealth * 20;
        const bool full = health >= (i + 1) * 2, half = !full && health > i * 2;
        const auto& heart = full ? snapshot.assets.heartFull : half ? snapshot.assets.heartHalf : snapshot.assets.heartEmpty;
        drawing.Rect(barX + i * 8 * scale, barY - 19 * scale, 9 * scale, 9 * scale,
            heart.empty() ? (full ? glm::vec4{ 0.9f, 0.1f, 0.15f, 1 } : glm::vec4{ 0.2f, 0.1f, 0.1f, 1 }) : white, heart);
        const bool fed = snapshot.food >= (i + 1) * 2, halfFed = !fed && snapshot.food > i * 2;
        const auto& food = fed ? snapshot.assets.foodFull : halfFed ? snapshot.assets.foodHalf : snapshot.assets.foodEmpty;
        drawing.Rect(barX + (173 - i * 8) * scale, barY - 19 * scale, 9 * scale, 9 * scale,
            food.empty() ? (fed ? glm::vec4{ 0.7f, 0.4f, 0.15f, 1 } : glm::vec4{ 0.2f, 0.15f, 0.1f, 1 }) : white, food);
    }
    drawing.Rect(barX, barY - 6 * scale, 182 * scale, 4 * scale, { 0.1f, 0.18f, 0.05f, 1 });
    drawing.Rect(barX, barY - 6 * scale, 182 * scale * snapshot.xp, 4 * scale, { 0.4f, 0.9f, 0.1f, 1 });
    if (snapshot.xpLevel)
    {
        drawing.Digits(snapshot.xpLevel, width * 0.5f + 6 * scale, barY - 8 * scale, scale, { 0.5f, 1, 0.2f, 1 });
    }
    if (!snapshot.menuOpen)
    {
        return drawing.Finish(9);
    }
    drawing.Rect(0, 0, width, height, { 0, 0, 0, 0.6f });
    const auto background = !snapshot.backgroundFile.empty() ? snapshot.backgroundFile : (snapshot.creative ? std::string{} : snapshot.assets.inventory);
    drawing.Rect(layout.left, layout.top, snapshot.screenWidth * scale, snapshot.screenHeight * scale,
        background.empty() ? glm::vec4{ 0.72f, 0.72f, 0.72f, 1 } : white, background,
        { 0, 0, snapshot.screenWidth / static_cast<float>(snapshot.backgroundWidth),
            snapshot.screenHeight / static_cast<float>(snapshot.backgroundHeight) });
    const auto hit = HitTestMinecraftHud(snapshot, width, height, cursor);
    if (snapshot.creative)
    {
        for (const auto& tab : snapshot.creativeTabs)
        {
            const float tabX = layout.left + CreativeTabX(snapshot, tab) * scale;
            const float tabY = layout.top + CreativeTabY(snapshot, tab) * scale;
            const std::string& sprite = tab.selected ? tab.selectedSprite : tab.unselectedSprite;
            drawing.Rect(tabX, tabY, 26 * scale, 32 * scale, white, sprite);
            const float iconX = tabX + 5 * scale, iconY = tabY + (tab.top ? 9 : 7) * scale;
            MinecraftHudItem icon;
            icon.iconFile = tab.iconFile;
            icon.count = tab.iconFile.empty() ? 0 : 1;
            drawing.Icon(icon, iconX, iconY, scale);
        }
        if (snapshot.creativeSearchVisible)
        {
            const float searchX = layout.left + 82 * scale, searchY = layout.top + 6 * scale;
            drawing.Rect(searchX, searchY, 80 * scale, 9 * scale, white, snapshot.assets.creativeSearch);
            drawing.TinyText(snapshot.creativeSearch, searchX + 2 * scale, searchY + 2 * scale, 76 * scale, scale,
                { 0.86f, 0.86f, 0.86f, 1 });
            if (snapshot.creativeSearchFocused)
            {
                const size_t visibleCharacters = std::min<size_t>(Utf8Codepoints(snapshot.creativeSearch), 19);
                const float caretX = searchX + (2 + visibleCharacters * 4) * scale;
                if (caretX < searchX + 78 * scale) drawing.Rect(caretX, searchY + 2 * scale, scale, 5 * scale, white);
            }
        }
        if (snapshot.creativeCanScroll)
        {
            const float scrollX = layout.left + 175 * scale, trackY = layout.top + 18 * scale;
            const std::string& sprite = snapshot.assets.creativeScroller;
            drawing.Rect(scrollX, trackY + 95 * scale * snapshot.creativeScroll, 12 * scale, 15 * scale,
                sprite.empty() ? glm::vec4{ 0.55f, 0.55f, 0.55f, 1 } : white, sprite);
        }
    }
    for (const auto& slot : snapshot.slots)
    {
        if (slot.x < 0 || slot.y < 0 || slot.x + 16 > snapshot.screenWidth || slot.y + 16 > snapshot.screenHeight)
        {
            continue;
        }
        const float x = layout.left + slot.x * scale, y = layout.top + slot.y * scale;
        if (background.empty())
        {
            drawing.Rect(x - scale, y - scale, 18 * scale, 18 * scale, { 0.4f, 0.4f, 0.4f, 1 });
        }
        drawing.Icon(slot.item, x, y, scale);
        if (slot.slot == hit.slot)
        {
            drawing.Rect(x, y, 16 * scale, 16 * scale, { 1, 1, 1, 0.25f });
        }
    }
    const float cursorX = std::clamp(cursor.x, 0.0f, 1.0f) * width, cursorY = std::clamp(cursor.y, 0.0f, 1.0f) * height;
    drawing.Icon(snapshot.carried, cursorX - 8 * scale, cursorY - 8 * scale, scale);
    drawing.Rect(cursorX - 1, cursorY - 1, 8, 3, { 0, 0, 0, 1 });
    drawing.Rect(cursorX - 1, cursorY - 1, 3, 8, { 0, 0, 0, 1 });
    drawing.Rect(cursorX, cursorY, 6, 1, white);
    drawing.Rect(cursorX, cursorY, 1, 6, white);
    return drawing.Finish(static_cast<uint32_t>(snapshot.slots.size()));
}
} // namespace Kyber

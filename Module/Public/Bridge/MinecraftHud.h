// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <Bridge/MinecraftGameplay.h>
#include <Bridge/MinecraftGuiSurface.h>

#include <glm/glm.hpp>
#include <nlohmann/json_fwd.hpp>

#include <cstdint>
#include <string>
#include <vector>

namespace Kyber
{
struct MinecraftHudItem
{
    std::string id, name, iconFile;
    int count = 0, damage = 0, maxDamage = 0;
};
struct MinecraftHudSlot
{
    int slot = -1, inventoryIndex = -1, x = 0, y = 0;
    MinecraftHudItem item;
};
struct MinecraftHudCreativeTab
{
    std::string id, name, iconFile, selectedSprite, unselectedSprite;
    int column = 0;
    bool top = true, rightAligned = false, selected = false;
};
struct MinecraftHudAssets
{
    std::string hotbar, hotbarSelection, heartFull, heartEmpty, foodFull, foodEmpty, inventory, heartHalf, foodHalf;
    std::string creativeScroller, creativeScrollerDisabled, creativeSearch;
};
struct MinecraftHudSnapshot
{
    bool active = false, menuOpen = false, usingItem = false, creative = false;
    std::string screen, reason, world, session, controlSession, backgroundFile;
    int containerId = -1, selectedSlot = 0, screenWidth = 176, screenHeight = 166, xpLevel = 0;
    int guiWidth = 0, guiHeight = 0, screenLeft = 0, screenTop = 0;
    int backgroundWidth = 256, backgroundHeight = 256;
    std::string creativeTab, creativeSearch;
    float creativeScroll = 0;
    bool creativeCanScroll = false, creativeSearchFocused = false, creativeSearchVisible = false;
    std::vector<MinecraftHudCreativeTab> creativeTabs;
    float health = 20, maxHealth = 20, food = 20, xp = 0, breakProgress = 0;
    std::vector<MinecraftHudItem> hotbar;
    std::vector<MinecraftHudSlot> slots;
    MinecraftHudItem carried;
    MinecraftGameplaySnapshot gameplay;
    std::shared_ptr<const MinecraftGuiSurfaceFrame> nativeGui;
    MinecraftHudAssets assets;
};
struct MinecraftHudVertex
{
    glm::vec3 position;
    glm::vec4 color;
    glm::vec2 uv;
    float textured = 0;
};
struct MinecraftHudBatch
{
    std::string textureFile;
    std::vector<MinecraftHudVertex> vertices;
};
struct MinecraftHudFrame
{
    std::vector<MinecraftHudBatch> batches;
    uint32_t slotCount = 0;
};
struct MinecraftHudHit
{
    int containerId = -1, slot = -1;
    bool insideMenu = false;
    float localX = 0, localY = 0;
    double screenX = 0, screenY = 0;
};

// Owned by the bridge update thread. Inventory batches are committed only as
// one complete, current menu snapshot; partially replaced menus cannot be clicked.
class MinecraftHudState
{
public:
    bool Apply(const nlohmann::json& packet, const std::string& expectedControlSession);
    void SetGameplayState(const MinecraftGameplaySnapshot& gameplay);
    void SetNativeGuiFrame(std::shared_ptr<const MinecraftGuiSurfaceFrame> frame);
    void Clear();
    const MinecraftHudSnapshot& Snapshot() const;

private:
    MinecraftHudSnapshot m_snapshot;
    MinecraftHudSnapshot m_nativeGuiSnapshot;
    uint64_t m_tick = 0;
    int m_container = -1;
    size_t m_expectedBatches = 0;
    std::vector<bool> m_received;
    std::vector<std::vector<MinecraftHudSlot>> m_batches;
    std::string m_backgroundFile;
    MinecraftHudItem m_carried;
    int m_width = 176, m_height = 166, m_backgroundWidth = 256, m_backgroundHeight = 256;
    int m_guiWidth = 0, m_guiHeight = 0, m_screenLeft = 0, m_screenTop = 0;
    uint64_t m_statusTick = 0, m_creativeUiTick = 0;
    int m_creativeUiContainer = -1;
    size_t m_creativeUiExpectedBatches = 0;
    std::vector<bool> m_creativeUiReceived;
    std::vector<std::vector<MinecraftHudCreativeTab>> m_creativeUiBatches;
    bool m_creative = false;
    std::string m_creativeTab, m_creativeSearch;
    float m_creativeScroll = 0;
    bool m_creativeCanScroll = false, m_creativeSearchFocused = false, m_creativeSearchVisible = false;
    std::vector<MinecraftHudCreativeTab> m_creativeTabs;
};

MinecraftHudFrame BuildMinecraftHud(
    const MinecraftHudSnapshot& snapshot, int width, int height, glm::vec2 cursorNormalized = { 0.5f, 0.5f });
MinecraftHudHit HitTestMinecraftHud(const MinecraftHudSnapshot& snapshot, int width, int height, glm::vec2 cursorNormalized);
} // namespace Kyber

// Copyright Armchair Developers / Sean Kahler. Licensed under GPLv3.
#pragma once

#include <string>

namespace Kyber
{
struct UpdateParameters;
// Read-only diagnostics for the independently rendered Minecraft scene.
// Runtime initialization is opt-in through minecraft-bridge.json or the environment.
// Characters remain hidden until foreground F4 with a living native soldier;
// the next fresh local-player frame establishes the feet-to-feet world origin.
std::string MinecraftBridgeStatusJson();
// Called after the client's native pre-frame update. The standalone Frosty
// adapter uses this without initializing the KYBER launcher or networking.
void TickMinecraftBridgeRuntime(const UpdateParameters& params);
void ShutdownMinecraftBridgeRuntime();
} // namespace Kyber

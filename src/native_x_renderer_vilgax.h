// vilgax_attacks - Ben 10: Alien Force - Vilgax Attacks XDK D3D Hooks & Profile
#pragma once

#include <native_x_renderer/native_x_renderer.h>

namespace vilgax_attacks {

const native_x_renderer::Profile& GetVilgaxProfile();
void SetVilgaxHooksActive(bool active);
bool AreVilgaxHooksActive();
void PrintVilgaxHookTelemetry();

}  // namespace vilgax_attacks

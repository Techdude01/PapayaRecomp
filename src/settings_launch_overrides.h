#pragma once
#include "product_settings.h"
#include <string_view>

namespace cosmic::settings {
// Read-only SDK adapter. Call after CLI/environment flags have been resolved;
// it does not import their values into user preferences or change any cvar.
std::vector<Field> ExplicitLaunchLocks();
// Apply a saved preference only when environment/CLI/runtime has not taken ownership.
bool ApplySavedLaunchFlag(std::string_view name, std::string_view value);
}  // namespace cosmic::settings

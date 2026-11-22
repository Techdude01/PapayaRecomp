// cosmic_destruct - High-FPS (>60 Hz) timing and Havok physics fixes

#pragma once

namespace cosmic {

void SetHighFpsFixesEnabled(bool enabled);
bool AreHighFpsFixesEnabled();
void SetDrawDistanceScale(float scale);
float GetDrawDistanceScale();
void PrintHighFpsFixesSummary();

}  // namespace cosmic

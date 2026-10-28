# KosmicKrisp Provenance and Driver Licensing

## Pinned Driver Identification
- **Driver Name**: `KosmicKrisp`
- **Driver Info**: `Mesa 26.2.0-devel (git-c5fb1c3265)`
- **Vulkan API Version**: `1.3.0`
- **Host Library Path**: `/Applications/Astris.app/Contents/Frameworks/libvulkan_kosmickrisp.dylib`
- **SHA256 Hash**: `98f3259c7c53ea3c263bb62574bbe9f8148aa991ff19c2eb5753b06f03ce0ac0`
- **Source Upstream**: Mesa 3D Graphics Library (Honeykrisp / AGX Apple Silicon Vulkan driver)
- **License**: MIT License (SPDX: `MIT`)
- **Mode**: Local read-only development library; not redistributed with the project.

## Opt-in Integration
- **Default Driver**: MoltenVK (`libMoltenVK.dylib`, Vulkan 1.4.0) remains default.
- **Opt-in Selection**: 
  - CVar: `vulkan_driver = "kosmickrisp"` (in configuration TOML or `--vulkan_driver=kosmickrisp`).
  - CLI Flag: `--kosmickrisp` in `replay-ben` / runner tools.
  - Manifest: Points loader via non-destructive environment override (`VK_DRIVER_FILES`). Original `MoltenVK_icd.json` is never overwritten or mutated.
- **Run Receipt Logging**: Every run receipt (`run-receipt.json`) records `vulkan_driver.selection`, `vulkan_driver.active_driver_name`, and `vulkan_driver.active_driver_info`.

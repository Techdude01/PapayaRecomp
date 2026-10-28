# Ben Tennyson Face, Body Diagonals & Eye Occlusion Investigation Dossier

> **Status**: Open / Unresolved  
> **Human Acceptance Standard ([AGENTS.md](file://./AGENTS.md#L31))**: Only the human user determines whether the rendering looks fixed. Model visual heuristics or automated image checks are strictly non-authoritative.

---

## 1. Executive Summary & Observed Symptoms

In the macOS ARM64 static recompilation of *Ben 10: Ultimate Alien — Cosmic Destruction* (`cosmicR`), the character model of Ben Tennyson displays persistent visual rendering defects across his head, face, eyes, and torso.

### Primary Symptoms Reported by the Human User:
1. **Green Nose**: A distinct greenish / cyan line or discoloration along the bridge/ridge of Ben's nose.
2. **Body & Facial Diagonals**: Periodic patterned diagonal hatching lines cutting across the chest, jacket, vertical white stripe, arms, and face.
3. **Submerged Eyes & Popping Eyelids**: The eyes appear sunken or occluded behind the eyelid/face skin, and during idle blinking animations the eyelids pop in and out unnaturally.
4. **The Mip 0/1 vs. Mip 3/4 Clue**: When textures are forced to lower-resolution mips (such as Mip 3 or Mip 4), the diagonal hatching lines disappear and the rendering looks smooth, but native high-resolution mips (Mip 0 and Mip 1) exhibit severe diagonal banding.

---

## 2. Visual Evidence

### A. Original Human User Reference (Annotated)
The user provided the reference below with magenta annotations marking the green nose, eye/eyelid anomalies, and diagonal artifacts across the body:

![User Annotated Reference](/Users/<user>/.gemini/antigravity-cli/brain/51776bf6-8a4c-463d-afdb-573bb1ecb0b8/images/user_annotated_reference.png)

---

### B. Recent Diagnostic Validation Captures (Frame 8680)

````carousel
![Full Body Side-by-Side](/Users/<user>/.gemini/antigravity-cli/brain/51776bf6-8a4c-463d-afdb-573bb1ecb0b8/images/side_by_side_validation.png)
<!-- slide -->
![Face & Eye Zoom Side-by-Side](/Users/<user>/.gemini/antigravity-cli/brain/51776bf6-8a4c-463d-afdb-573bb1ecb0b8/images/face_zoom_comparison.png)
<!-- slide -->
![Jacket Stripe Zoom Side-by-Side](/Users/<user>/.gemini/antigravity-cli/brain/51776bf6-8a4c-463d-afdb-573bb1ecb0b8/images/stripe_zoom_comparison.png)
````

---

## 3. Grounded Technical Measurements & Draw Pipeline

### A. The Draw Sequence (Authentic Frame 8680)

| Draw Ordinal | Submesh / Purpose | Vertex Shader | Pixel Shader | Host Indices | Depth State | Notes |
|:---:|---|:---:|:---:|:---:|:---:|---|
| **Draw 25** | Skinned Character Mesh | `41B062C33EE4A804` | `ED58716070696DA4` | — | G-Buffer Pass | Writes world-space normals into EDRAM Color 1 (resolved at Draw 45 to `0x0E1B8000`, `tf13`). |
| **Draw 45** | G-Buffer Resolve & Clear | `99981ADD7E290464` | `18156850FF8D8BB1` | — | Resolve | Clears EDRAM Color 0 via `RB_COLOR_CLEAR`. |
| **Draws 46–57** | Deferred Lighting Accumulation | `2FD14D3D03C603F3` | `3CC2A52F0A5CB063` | Convex meshes | Additive (`1+1`) | Accumulates point/spot lights onto EDRAM Color 0; resolved at Draw 57 to `0x0DE20000` (`tf14`). |
| **Draw 107 / 323** | Ben Base Head & Body | `8A449D0796A656D7` | `79A3448304FA0D22` | 22,914 | $Z \le Z_{\text{buf}}$, write=1 | Samples diffuse `tf0`, shadow `tf2`, lighting `tf14`. $oC0 = tf0 \times tf14$. |
| **Draw 324** | Eyeball Submesh | `7FF3708774FB5864` | `AC8BA94BD9146611` | 882 | $Z \le Z_{\text{buf}}$, write=1 | Rendered immediately after head/skin. |

---

### B. Confirmed Measurement Facts

1. **Diffuse Texture `tf0` is Clean**:
   - Decoded raw DXT1 guest bytes for `tf0` ([`tf0_guest_bytes_frame8694.bin`](file://./out/face-lod0-ab-20261021/tf0_guest_bytes_frame8694.bin)).
   - Clean, warm skin tones across all mips ($512\times 512$ down to $32\times 32$): $G - R \le -39$ everywhere.
   - Zero green pixels, zero corrupt texels, and zero diagonal lines exist in `tf0`.
2. **Normal Map `tf4` is Clean**:
   - Decoded raw DXT1 bytes in `load1` (`0x0C0DB000`).
   - $100\%$ of texels have $N_z \ge +0.294$. On the nose ridge, tangent normal is flat $(0, 0, 1)$.
3. **Depth Culling Winner**:
   - Draw 107 has depth $Z \approx 0.9587$, whereas subsequent passes (Draws 113–117) have $Z \approx 0.9831$. Draw 107 is closer to the camera and is **not overwritten** by subsequent draws on the nose.
4. **Eye Coplanar Depth Conflict**:
   - Post-VS measurement across 1,193 overlapping triangle pairs between eyeball (Draw 324) and eyelid/skin (Draw 323) shows $z_{\text{eye}} - z_{\text{lid}} \in [-0.000937, +0.000640]$.
   - 555 samples have eyeball depth strictly greater than eyelid depth, causing Draw 324 fragments to be depth-culled by Draw 323.

---

## 4. Debunked Hypotheses (What Does NOT Cause the Bug)

| Hypothesis | Test / Investigation Result | Verdict |
|---|---|:---:|
| **Texture Atlas Wrap Bleed** | Clamping UV address mode produced identical output; green texels on atlas are far from face UVs. | **DEBUNKED** |
| **Index / UV Format Decoding** | Indices are valid; declaration uses standard float2 UVs without half-float truncation. | **DEBUNKED** |
| **Draw Overwrites / Discard** | Subsequent draws 111–117 have larger depth $Z \ge 0.983$ and fail depth test; Draw 107 is the sole writer. | **DEBUNKED** |
| **Normal Map Format / Swizzle** | Normal map `tf4` is DXT1 with forward-facing $N_z$ across all 262k texels. | **DEBUNKED** |
| **`RB_COLOR_CLEAR` Swizzle Swap** | Inverting Red and Blue in clear color made the entire game tint red; human user rejected: *"now the whole game is just more red so it didn't fix the green on the nose or diagonals"*. | **REVERTED & REJECTED** |
| **Simple Anisotropy Override** | Forcing anisotropy 3 vs 0 does not solve the root defect; user found default cleaner. | **INSUFFICIENT** |

---

## 5. Candidate Mechanisms Under Scrutiny

### 1. Geometric Discontinuity / Centroid Interpolation / Derivative Helper Invocations
- In `spirv_translator_fetch.cpp`, texture sampling uses coarse quad derivatives (`OpDPdxCoarse`, `OpDPdyCoarse`).
- Across triangle boundaries of curved quad meshes, derivative discontinuities can cause adjacent triangles to sample different LODs, or helper invocations across rasterization boundaries can cause gradient explosion.

### 2. Vertex Skinning / Bone Matrix Normal & Tangent Distortion
- Eyeball bones 8/13 vs eyelid bones 10/11/15/16 displace during animations.
- If skinning transformations in `VS=41B062C33EE4A804` or `VS=4197798218650D43` introduce non-orthogonal tangent frames or precision loss under ARM64 NEON / Vulkan SPIR-V, normal dot products $\mathbf{N} \cdot \mathbf{L}$ can collapse along bone-weight seams.

### 3. Screen-Space Lighting (`tf14`) Normal & Depth Reconstruction
- In `shader_3CC2A52F0A5CB063.ucode.frag`, world position $P$ is reconstructed from screen coordinates and depth `tf11`, dotted against normal `tf13`.
- If screen UV or depth linearizing formulas in the deferred pass deviate from the forward geometry pass, self-shadow boundaries will misalign with surface geometry.

---

## 6. Self-Contained Handoff Prompt for a Stronger Model

Copy and paste the prompt below into your next AI assistant session:

```markdown
I need an expert 3D graphics and emulation engineer to diagnose and fix a persistent rendering defect in cosmicR (a static recompilation of the Xbox 360 title "Ben 10: Ultimate Alien — Cosmic Destruction" targeting macOS ARM64 and Vulkan via MoltenVK / Metal).

### Complete Investigation Context
Read the full diagnostic dossier in:
/Users/<user>/.gemini/antigravity-cli/brain/51776bf6-8a4c-463d-afdb-573bb1ecb0b8/BEN_FACE_AND_BODY_RENDERING_INVESTIGATION.md
and issue tracker:
./bugs/003-ben-face-rendering/issue.md

### Core Symptoms
1. "Green nose": Sickly green/cyan discoloration along the bridge of Ben's nose.
2. "Body & facial diagonals": Periodic patterned diagonal hatching lines cutting across Ben's chest, jacket, white jacket stripe, arms, and face.
3. "Submerged eyes & popping eyelids": Eyeballs submerged behind socket/eyelid skin; eyelids popping in and out during idle blinking.
4. "Mip 0/1 vs Mip 3/4": Low-res mips (Mip 3, Mip 4) look completely smooth without diagonals, while high-res mips (Mip 0, Mip 1) exhibit severe diagonal banding.

### Crucial Established Facts
- Diffuse texture (tf0, DXT1 at 0x0C0AB000) is 100% clean across all mip levels (Mip 0 to 4 are warm skin, G - R <= -39 everywhere).
- Normal map (tf4, DXT1 at 0x0C0DB000) is clean (all Nz >= +0.294, flat tangent +Z on nose).
- Base head draw (Draw 107/323, VS 4197798218650D43, PS 79A3448304FA0D22) has depth Z ~ 0.9587 and wins the depth test; subsequent draws 113-117 (Z ~ 0.983) are depth-culled on the nose.
- Eyeball submesh (Draw 324, VS 7FF3708774FB5864, PS AC8BA94BD9146611, 882 indices) shares skinned vertex buffer with head, but 555/1193 overlap samples have eyeball Z > eyelid Z by up to +0.00064 NDC units, failing depth test (submerged).
- Swapping RB_COLOR_CLEAR R <-> B was tested and REJECTED by the user (it tinted the entire game red without fixing the nose or diagonals).
- The human user is the SOLE visual correctness judge per AGENTS.md.

### Mission
Analyze the rendering pipeline in external/rexglue-sdk (specifically SPIR-V translation in spirv_translator_fetch.cpp, vertex skinning in VS 41B062C33EE4A804 / 4197798218650D43, screen-space deferred lighting reconstruction in PS 3CC2A52F0A5CB063, and depth bias / polygon offset handling in command_processor.cpp / pipeline_cache.cpp). Identify why Mip 0/1 produces the diagonal hatching pattern across triangles, why the eyeball geometry penetrates behind the eyelid, and formulate a root-cause fix that preserves overall game color balance.
```

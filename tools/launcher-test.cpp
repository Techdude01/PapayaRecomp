#include "launcher_model.h"
#include "launcher_view.h"
#include "launcher-preview.h"
#include <imgui.h>
#include <algorithm>
#include <chrono>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <thread>
#include <unistd.h>

using namespace cosmic;
namespace fs = std::filesystem;
static void Check(bool ok, const char* message) { if (!ok) throw std::runtime_error(message); }
struct Temporary {
  fs::path root;
  Temporary() { char name[] = "/tmp/cosmic-launcher-XXXXXX"; auto* p = mkdtemp(name); Check(p, "mkdtemp failed"); root = p; }
  ~Temporary() { std::error_code ignored; fs::remove_all(root, ignored); }
};
static void Settle(launcher::Model& model) {
  auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (model.Busy() && std::chrono::steady_clock::now() < deadline) {
    model.Tick(); std::this_thread::yield();
  }
  Check(!model.Busy(), "offline validator did not complete");
}
int main(int argc, char** argv) {
  try {
    Temporary temp;
    settings::Values values; values.game_data_root = temp.root / "game";
    auto store = std::make_shared<settings::Store>(temp.root / "config.toml", values);
    int starts = 0, validations = 0;
    launcher::Model model(store, [&](const fs::path& root) {
      ++validations; return launcher::Validation{true, root, "Verified fixture"};
    }, [&](const auto&, const auto&, std::string&) { ++starts; return true; });
    Check(starts == 0, "guest launched just by constructing launcher");
    model.Verify(); Settle(model);
    Check(model.Verified() && starts == 0, "verification started guest");
    model.Play(); model.Play(); Settle(model);
    Check(model.Started() && starts == 1 && validations == 2, "Play must reverify and resume exactly once");
    model.Play(); model.Tick(); Check(starts == 1, "double launch accepted");
    model.Cancel(); Check(!model.CanResume(), "cancelled deferred resume remained live");

    auto other = std::make_shared<settings::Store>(temp.root / "other.toml", values);
    launcher::Model bad(other, [](const fs::path& root) { return launcher::Validation{false, root, "Wrong XEX"}; },
                        [&](const auto&, const auto&, std::string&) { ++starts; return true; });
    bad.Play(); Settle(bad); Check(starts == 1 && !bad.Started(), "invalid files bypassed verification");

    std::promise<void> release;
    auto wait = release.get_future().share();
    launcher::Model cancelled(other, [wait](const fs::path& root) {
      wait.wait(); return launcher::Validation{true, root, "Late verification"};
    }, [&](const auto&, const auto&, std::string&) { ++starts; return true; });
    cancelled.Play(); cancelled.Cancel(); release.set_value(); Settle(cancelled);
    Check(starts == 1 && !cancelled.Started(), "late verification launched after cancel");

    std::promise<void> edited_release;
    auto edited_wait = edited_release.get_future().share();
    launcher::Model edited(other, [edited_wait](const fs::path& root) {
      edited_wait.wait(); return launcher::Validation{true, root, "Old path"};
    }, [&](const auto&, const auto&, std::string&) { ++starts; return true; });
    edited.Play(); edited.SelectGameFolder(temp.root / "new-game"); edited_release.set_value(); Settle(edited);
    Check(starts == 1 && !edited.Verified(), "stale folder verification was accepted");

    launcher::Model rejected(other, [](const fs::path& root) { return launcher::Validation{true, root, "Verified"}; },
        [](const auto&, const auto&, std::string& error) { error = "Resize failed"; return false; });
    rejected.Play(); Settle(rejected);
    Check(!rejected.Started() && rejected.Message() == "Resize failed", "failed preparation marked game started");

    const auto malformed = temp.root / "malformed.toml";
    { std::ofstream out(malformed); out << "schema_version=999\n"; }
    auto invalid_store = std::make_shared<settings::Store>(malformed, values);
    launcher::Model save_fails(invalid_store, [](const fs::path& root) { return launcher::Validation{true, root, "Verified"}; },
        [&](const auto&, const auto&, std::string&) { ++starts; return true; });
    save_fails.Play(); Settle(save_fails); Check(starts == 1, "save failure still launched guest");

    Check(!launcher::VerifyGameDirectory(temp.root / "missing").ok, "missing folder accepted");
    fs::create_directory(temp.root / "wrong");
    { std::ofstream out(temp.root / "wrong/default.xex"); out << "not a game binary"; }
    Check(!launcher::VerifyGameDirectory(temp.root / "wrong").ok, "wrong XEX accepted");
    if (argc == 2) {
      auto verified = launcher::VerifyGameDirectory(fs::absolute(argv[1]));
      Check(verified.ok, verified.message.c_str());
    }

    // Headless ImGui draw smoke: all pages generate UI without a window/device
    // or any guest execution. This is not a human visual-acceptance claim.
    ImGui::CreateContext();
    auto& io = ImGui::GetIO(); io.DisplaySize = ImVec2(1280,800); io.DeltaTime = 1.f/60;
    io.IniFilename = nullptr; io.Fonts->AddFontDefault();
    auto fonts = launcher::LoadFonts(io.Fonts);
    unsigned char* pixels; int width, height; io.Fonts->GetTexDataAsRGBA32(&pixels, &width, &height);
    launcher::View view;
    view.fonts = fonts;
    Check(fonts.body && fonts.small && fonts.title, "launcher fonts missing");
    launcher::Model preview(other, [](const fs::path& root) {
      return launcher::Validation{true,root,"Game files checked. Play verifies them again before launch."};
    }, [](const auto&,const auto&,std::string&) { throw std::runtime_error("offline preview attempted guest launch"); return false; });
    preview.SetLiveHudAvailable(true);
    preview.Verify(); Settle(preview);
    for (auto size : {ImVec2(1280,800),ImVec2(800,600)}) {
    io.DisplaySize = size;
    for (auto page : {launcher::Page::Play, launcher::Page::Video, launcher::Page::GameFiles}) {
      view.page = page;
      for (int frame = 0; frame < 2; ++frame) {
        ImGui::NewFrame(); launcher::Draw(view, preview); ImGui::Render();
        Check(ImGui::GetDrawData()->TotalVtxCount > 0, "launcher page emitted no UI");
        if (frame == 1) if (const char* output = std::getenv("COSMIC_LAUNCHER_PREVIEW")) {
          fs::create_directories(output);
          WriteLauncherPreview(fs::path(output) / (std::to_string(int(page)) + "-" +
              std::to_string(int(size.x)) + ".ppm"),pixels,width,height);
        }
      }
    }
    }
    ImGui::DestroyContext();
    Check(starts == 1, "drawing UI started guest");
    std::cout << "Launcher contracts and three headless UI pages passed; no game launched.\n";
  } catch (const std::exception& error) { std::cerr << error.what() << '\n'; return 1; }
}

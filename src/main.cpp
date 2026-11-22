// cosmic_destruct - ReXGlue Recompiled Project

#include "generated/default/cosmic_destruct_init.h"

#include "cosmic_destruct_app.h"

static int CosmicDestructMain(CosmicDestructApp& app, const rex::CLIArgList& args) {
  std::set_terminate([]() {
    try {
      std::exception_ptr e = std::current_exception();
      if (e) std::rethrow_exception(e);
    } catch (const std::exception& exc) {
      fprintf(stderr, "FATAL TERMINATE EXCEPTION: %s\n", exc.what());
    } catch (...) {
      fprintf(stderr, "FATAL TERMINATE UNKNOWN EXCEPTION\n");
    }
    abort();
  });
  if (app.Init(args)) {
    while (app.IsWaitingForLauncher() && app.RunFrame()) {
    }
    if (!rex::app::IsShutdownRequested()) {
      if (app.IsMetalLifecycleProbe()) {
        app.Run();
      } else if (app.LaunchTitle()) {
        app.Run();
      }
    }
  }
  app.ReleaseTitleHandles();
  return app.Shutdown();
}

REX_TITLE_APP_MAIN(CosmicDestructApp, CosmicDestructMain)

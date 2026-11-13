#include <rex/graphics/register_debug.h>
#include <spdlog/sinks/ostream_sink.h>

#include <cstdio>
#include <sstream>
#include <stdexcept>

int main() {
  rex::InitLogging(nullptr, spdlog::level::info);
  auto* logger = rex::GetLoggerRaw(rex::log::gpu());
  if (!logger) throw std::runtime_error("GPU logger unavailable");
  std::ostringstream messages;
  auto previous_sinks = logger->sinks();
  logger->sinks() = {std::make_shared<spdlog::sinks::ostream_sink_mt>(messages)};
  rex::graphics::RegisterFile registers;
  uint32_t known = 0, unknown = 0;
  while (known < registers.kRegisterCount && !registers.GetRegisterInfo(known)) ++known;
  while (unknown < registers.kRegisterCount && registers.GetRegisterInfo(unknown)) ++unknown;
  if (known == registers.kRegisterCount || unknown == registers.kRegisterCount)
    throw std::runtime_error("known/unknown register fixture unavailable");
  for (bool lazy : {false, true}) {
    for (auto level : {spdlog::level::info, spdlog::level::debug, spdlog::level::off, spdlog::level::debug}) {
      messages.str("");
      messages.clear();
      logger->set_level(level);
      rex::graphics::detail::LogRegisterWriteDiagnostic(registers, known, 0x12345678, lazy);
      logger->flush();
      if (!messages.str().empty()) throw std::runtime_error("known register produced an unknown diagnostic");
      rex::graphics::detail::LogRegisterWriteDiagnostic(registers, unknown, 0x12345678, lazy);
      logger->flush();
      const bool logged = messages.str().find("GPU: Write to unknown register") != std::string::npos;
      if (logged != (level == spdlog::level::debug))
        throw std::runtime_error("unknown-register diagnostic did not follow live GPU log level");
    }
  }
  logger->sinks() = std::move(previous_sinks);
  rex::ShutdownLogging();
  std::puts("Register diagnostics preserve known/unknown behavior and live log-level changes");
}

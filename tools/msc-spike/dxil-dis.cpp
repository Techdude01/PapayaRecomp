// DXIL payload extracted from the DXBC container by inspect.py.
#include <cstdio>
#include <fstream>
#include <iterator>
#include <string>
#include <llvm-c/BitReader.h>
#include <llvm-c/Core.h>
int main(int argc, char** argv) {
  if (argc != 3) { std::fprintf(stderr, "usage: msc_dxil_dis module.bc output.ll\n"); return 2; }
  LLVMMemoryBufferRef buffer = nullptr;
  LLVMModuleRef module = nullptr;
  char* error = nullptr;
  // DXC's filesystem adapter needs runtime TLS initialization. This reader
  // needs no DXC runtime: use standard C++ I/O and an explicit LLVM context.
  std::ifstream input(argv[1], std::ios::binary);
  if (!input) return 1;
  std::string bytes{std::istreambuf_iterator<char>(input), {}};
  buffer = LLVMCreateMemoryBufferWithMemoryRangeCopy(bytes.data(), bytes.size(), argv[1]);
  auto context = LLVMContextCreate();
  if (LLVMParseBitcodeInContext(context, buffer, &module, &error)) {
    std::fprintf(stderr, "%s\n", error); LLVMDisposeMessage(error);
    LLVMDisposeMemoryBuffer(buffer); LLVMContextDispose(context); return 1;
  }
  char* text = LLVMPrintModuleToString(module);
  std::ofstream output(argv[2]);
  output << text;
  const int failed = !output;
  LLVMDisposeMessage(text);
  LLVMDisposeModule(module);
  LLVMDisposeMemoryBuffer(buffer);
  LLVMContextDispose(context);
  return failed;
}

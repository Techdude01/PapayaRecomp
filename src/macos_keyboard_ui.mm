#include "macos_keyboard_ui.h"

#if defined(__APPLE__)
#import <AppKit/AppKit.h>
#import <dispatch/dispatch.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <string>
#include <vector>

#include <rex/kernel/object/notification_broadcaster.h>
#include <rex/kernel/thread_registry.h>
#include <rex/kernel/title_runtime.h>
#include <rex/kernel/types/status.h>
#include <rex/logging/log_category.h>

namespace papaya {

namespace {

constexpr uint32_t kGuestMemoryLimit = 0x20000000u;

bool HasVisibleAppWindow() {
  __block bool visible = false;
  auto check = ^{
    @autoreleasepool {
      for (NSWindow* w in [NSApp windows]) {
        if (w.isVisible) {
          visible = true;
          break;
        }
      }
    }
  };
  if ([NSThread isMainThread]) {
    check();
  } else {
    dispatch_sync(dispatch_get_main_queue(), check);
  }
  return visible;
}

std::u16string ReadGuestBEUtf16(const uint8_t* base, uint32_t addr, size_t max_chars = 512) {
  std::u16string out;
  if (!base || !addr || addr >= kGuestMemoryLimit) return out;
  for (size_t i = 0; i < max_chars; ++i) {
    const uint32_t off = addr + uint32_t(i * 2);
    if (off + 2 > kGuestMemoryLimit) break;
    const uint16_t ch = (uint16_t(base[off]) << 8) | uint16_t(base[off + 1]);
    if (ch == 0) break;
    out.push_back(static_cast<char16_t>(ch));
  }
  return out;
}

void WriteGuestBEUtf16(uint8_t* base, uint32_t addr, uint32_t buffer_length,
                       const std::u16string& text) {
  if (!base || !addr || !buffer_length || addr >= kGuestMemoryLimit) return;
  const uint32_t max_copy = buffer_length > 0 ? buffer_length - 1 : 0;
  const uint32_t count = std::min<uint32_t>(max_copy, uint32_t(text.size()));
  for (uint32_t i = 0; i < count; ++i) {
    const uint32_t off = addr + i * 2;
    if (off + 2 > kGuestMemoryLimit) break;
    const uint16_t ch = static_cast<uint16_t>(text[i]);
    base[off] = uint8_t(ch >> 8);
    base[off + 1] = uint8_t(ch & 0xFFu);
  }
  const uint32_t term_off = addr + count * 2;
  if (term_off + 2 <= kGuestMemoryLimit) {
    base[term_off] = 0;
    base[term_off + 1] = 0;
  }
}

NSString* U16ToNSString(const std::u16string& s) {
  if (s.empty()) return @"";
  return [[NSString alloc] initWithBytes:s.data()
                                  length:s.size() * sizeof(char16_t)
                                encoding:NSUTF16LittleEndianStringEncoding];
}

std::u16string NSStringToU16(NSString* s) {
  std::u16string out;
  if (!s) return out;
  const NSUInteger len = s.length;
  out.resize(len);
  if (len > 0) {
    [s getCharacters:reinterpret_cast<unichar*>(out.data()) range:NSMakeRange(0, len)];
  }
  return out;
}

bool ShowNativeTextPrompt(const std::u16string& title_u16,
                          const std::u16string& desc_u16,
                          const std::u16string& def_u16,
                          uint32_t max_chars,
                          std::u16string& out_text) {
  __block bool accepted = false;
  __block std::u16string entered;

  auto present = ^{
    @autoreleasepool {
      NSAlert* alert = [[NSAlert alloc] init];
      NSString* title_ns = U16ToNSString(title_u16);
      NSString* desc_ns = U16ToNSString(desc_u16);
      if (title_ns.length == 0) {
        title_ns = desc_ns.length > 0 ? desc_ns : @"Keyboard Input";
        if (desc_ns.length > 0) desc_ns = @"";
      }
      alert.messageText = title_ns;
      alert.informativeText = desc_ns;
      alert.alertStyle = NSAlertStyleInformational;
      [alert addButtonWithTitle:@"OK"];
      [alert addButtonWithTitle:@"Cancel"];

      NSTextField* field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
      field.stringValue = U16ToNSString(def_u16);
      field.editable = YES;
      field.selectable = YES;
      alert.accessoryView = field;
      alert.window.initialFirstResponder = field;

      [NSApp activateIgnoringOtherApps:YES];
      const NSModalResponse resp = [alert runModal];
      if (resp == NSAlertFirstButtonReturn) {
        std::u16string text = NSStringToU16(field.stringValue);
        if (max_chars > 0 && text.size() >= max_chars) {
          text.resize(max_chars - 1);
        }
        entered = std::move(text);
        accepted = true;
      }
    }
  };

  if ([NSThread isMainThread]) {
    present();
  } else {
    dispatch_sync(dispatch_get_main_queue(), present);
  }
  if (accepted) {
    out_text = std::move(entered);
  }
  return accepted;
}

}  // namespace

bool HandleMacosKeyboardUI(PPCContext& ctx, uint8_t* base) {
  // Never block headless automated tests or hidden benchmark replays.
  if (!HasVisibleAppWindow()) {
    return false;
  }

  const uint32_t default_addr = ctx.r5.u32;
  const uint32_t title_addr = ctx.r6.u32;
  const uint32_t desc_addr = ctx.r7.u32;
  const uint32_t buffer_addr = ctx.r8.u32;
  const uint32_t buffer_len = ctx.r9.u32;
  const uint32_t overlapped = ctx.r10.u32;

  if (!buffer_addr || !buffer_len) {
    ctx.r3.u64 = rex::kernel::X_ERROR_INVALID_PARAMETER;
    return true;
  }

  const std::u16string default_u16 = ReadGuestBEUtf16(base, default_addr, buffer_len);
  const std::u16string title_u16 = ReadGuestBEUtf16(base, title_addr);
  const std::u16string desc_u16 = ReadGuestBEUtf16(base, desc_addr);

  auto* rt = rex::kernel::GetProcessRuntime();
  if (rt) {
    rt->GetNotificationBroadcaster().BroadcastNotification(0x9, true);
  }

  std::u16string entered;
  const bool ok = ShowNativeTextPrompt(title_u16, desc_u16, default_u16, buffer_len, entered);
  if (ok) {
    WriteGuestBEUtf16(base, buffer_addr, buffer_len, entered);
  }

  if (rt) {
    rt->GetNotificationBroadcaster().BroadcastNotification(0x9, false);
  }

  const uint32_t ext_err =
      ok ? static_cast<uint32_t>(rex::kernel::X_ERROR_SUCCESS)
         : static_cast<uint32_t>(rex::kernel::X_ERROR_CANCELLED);

  if (overlapped && overlapped + 28 <= kGuestMemoryLimit) {
    auto write_be32 = [base](uint32_t off, uint32_t v) {
      base[off + 0] = uint8_t((v >> 24) & 0xFFu);
      base[off + 1] = uint8_t((v >> 16) & 0xFFu);
      base[off + 2] = uint8_t((v >> 8) & 0xFFu);
      base[off + 3] = uint8_t(v & 0xFFu);
    };
    // Complete XOVERLAPPED immediately: InternalLow = X_ERROR_SUCCESS (0),
    // InternalHigh = 0, dwExtendedError = 0 or X_ERROR_CANCELLED.
    write_be32(overlapped + 0x00, static_cast<uint32_t>(rex::kernel::X_ERROR_SUCCESS));
    write_be32(overlapped + 0x04, 0u);
    write_be32(overlapped + 0x18, ext_err);
    ctx.r3.u64 = static_cast<uint32_t>(rex::kernel::X_ERROR_IO_PENDING);
    return true;
  }

  ctx.r3.u64 = ext_err;
  return true;
}

}  // namespace papaya

#else
namespace papaya {
bool HandleMacosKeyboardUI(PPCContext&, uint8_t*) { return false; }
}  // namespace papaya
#endif

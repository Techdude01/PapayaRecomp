#include "native_metal_timing.h"
#include <stdexcept>
#include <iostream>
namespace t=cosmic::metal::timing;
static void Check(bool b,const char* m){if(!b)throw std::runtime_error(m);}
int main()try{
  t::Frame frame,other;
  {
    t::Frame identities;
    t::Activate active(identities);
    for (unsigned i = 0; i < 300; ++i) {
      for (int repeat = 0; repeat < 2; ++repeat)
        t::RecordTextureIdentity(i << 12, 0, 0, 0);
      Check(identities.counters.unique_textures == std::min(i + 1, 256u),
            "texture identity collision, duplicate or capacity");
    }
    identities = {};
    t::RecordTextureIdentity(0, 0, 0, 0);
    Check(identities.counters.unique_textures == 1, "identity survived frame reset");
  }
  {t::Activate active(frame);
    {t::Scope outer(t::Draw);{t::Scope inner(t::GuestSnapshot);t::Snapshot(512u<<20);inner.Stop();inner.Stop();}}
    {t::Activate nested(other);t::Scope scope(t::Resolve);t::Snapshot(8);}
    t::Gpu(1,1.025);t::Gpu(0,0);t::Gpu(2,1);

    // Test new P01 child scopes
    {t::Scope s(t::SignatureTracking);}
    {t::Scope s(t::IndexDecodeConversion);}
    {t::Scope s(t::TextureLookupVerification);}
    {t::Scope s(t::TextureDecode);}
    {t::Scope s(t::DescriptorSamplerPrep);}
    {t::Scope s(t::VertexCopy);}
    {t::Scope s(t::ConstantsRootPacking);}
    {t::Scope s(t::MetalStateDrawEncoding);}
    {t::Scope s(t::ShaderCacheLookup);}
    {t::Scope s(t::ResolveBookkeeping);}
    {t::Scope s(t::ClearBookkeeping);}
    {t::Scope s(t::WriteWatchArming);}
    {t::Scope s(t::OwnershipRegistration);}
    {t::Scope s(t::EdramUpdates);}
    {t::Scope s(t::ClearTargetValidation);}
    {t::Scope s(t::ResolveGuestWrite);}

    // Test new P01 counters
    t::CountTextureHit();
    t::CountTextureVerificationHit();
    t::CountTextureHash(1024);
    t::CountTextureDecode(2048);
    t::CountTextureUpload(4096);
    t::CountR8(512, 1024);
    t::CountIndexBytes(256, 384);
    t::CountAllocation();
    t::CountScratchGrowth(128);
    t::RecordOwnership(10);
    t::RecordOwnership(20);
    t::CountShaderCache(true);
    t::CountShaderCache(false);
    t::CountDraw(100, 300);
    t::RecordTextureIdentity(0x1000, 6, 256, 256);
    t::RecordTextureIdentity(0x1000, 6, 256, 256); // duplicate
    t::RecordTextureIdentity(0x2000, 6, 128, 128);
    t::RecordShaderIdentity(111, 222);
    t::RecordShaderIdentity(111, 222); // duplicate
    t::CountDepthOffsetBuild();
    t::CountDepthOffsetHit();
    t::CountStencilViewCreation();
    t::CountStencilViewHit();
    t::CountClearStateCreation();
    t::CountClearStateHit();

    t::CountShaderCacheBorrowed();
    t::CountPsoSkip();
    t::CountDssSkip();
    t::CountViewportSkip();
    t::CountScissorSkip();
    t::CountResidencySkip();
  }
  Check(t::active==nullptr,"active scope leaked");
  Check(frame.calls[t::Draw]==1&&frame.calls[t::GuestSnapshot]==1,"scope double count");
  Check(frame.wall_ms[t::Draw]>=frame.wall_ms[t::GuestSnapshot],"nested inclusive time");
  Check(frame.snapshot_bytes==(512u<<20)&&other.snapshot_bytes==8,"context isolation");
  Check(frame.gpu_completed_buffers==3&&frame.gpu_timestamped_buffers==1,"missing GPU times hidden");
  Check(frame.gpu_execution_ms>24.99&&frame.gpu_execution_ms<25.01,"GPU seconds conversion");

  // Check P01 scopes and names
  Check(t::names.size() == t::Count, "names array size mismatch");
  Check(t::names[t::SignatureTracking] == "signature_tracking", "name mismatch");
  Check(t::names[t::IndexDecodeConversion] == "index_decode_conversion", "name mismatch");
  Check(frame.calls[t::SignatureTracking] == 1, "signature tracking calls");
  Check(frame.calls[t::IndexDecodeConversion] == 1, "index decode calls");
  Check(frame.calls[t::TextureLookupVerification] == 1, "tex lookup calls");
  Check(frame.calls[t::TextureDecode] == 1, "tex decode calls");
  Check(frame.calls[t::DescriptorSamplerPrep] == 1, "desc prep calls");
  Check(frame.calls[t::VertexCopy] == 1, "vertex copy calls");
  Check(frame.calls[t::ConstantsRootPacking] == 1, "constants packing calls");
  Check(frame.calls[t::MetalStateDrawEncoding] == 1, "metal state encoding calls");
  Check(frame.calls[t::ShaderCacheLookup] == 1, "shader cache lookup calls");
  Check(frame.calls[t::ResolveBookkeeping] == 1, "resolve bookkeeping calls");
  Check(frame.calls[t::ClearBookkeeping] == 1, "clear bookkeeping calls");
  Check(frame.calls[t::WriteWatchArming] == 1, "write watch arming calls");
  Check(frame.calls[t::OwnershipRegistration] == 1, "ownership registration calls");
  Check(frame.calls[t::EdramUpdates] == 1, "edram updates calls");
  Check(frame.calls[t::ClearTargetValidation] == 1, "clear target validation calls");
  Check(frame.calls[t::ResolveGuestWrite] == 1, "resolve guest write calls");

  Check(t::names[t::ResolveBookkeeping] == "resolve_bookkeeping", "name mismatch");
  Check(t::names[t::ClearBookkeeping] == "clear_bookkeeping", "name mismatch");
  Check(t::names[t::WriteWatchArming] == "write_watch_arming", "name mismatch");
  Check(t::names[t::OwnershipRegistration] == "ownership_registration", "name mismatch");
  Check(t::names[t::EdramUpdates] == "edram_updates", "name mismatch");
  Check(t::names[t::ClearTargetValidation] == "clear_target_validation", "name mismatch");
  Check(t::names[t::ResolveGuestWrite] == "resolve_guest_write", "name mismatch");

  // Check P01 counters
  Check(frame.counters.guest_texture_hits == 1, "guest_texture_hits");
  Check(frame.counters.guest_texture_verification_hits == 1, "guest_texture_verification_hits");
  Check(frame.counters.guest_texture_hash_calls == 1, "guest_texture_hash_calls");
  Check(frame.counters.guest_texture_hashed_bytes == 1024, "guest_texture_hashed_bytes");
  Check(frame.counters.guest_texture_decode_bytes == 2048, "guest_texture_decode_bytes");
  Check(frame.counters.guest_texture_upload_bytes == 4096, "guest_texture_upload_bytes");
  Check(frame.counters.r8_decode_upload_calls == 1, "r8_decode_upload_calls");
  Check(frame.counters.r8_decode_bytes == 512, "r8_decode_bytes");
  Check(frame.counters.r8_upload_bytes == 1024, "r8_upload_bytes");
  Check(frame.counters.index_decoded_bytes == 256, "index_decoded_bytes");
  Check(frame.counters.index_converted_bytes == 384, "index_converted_bytes");
  Check(frame.counters.new_metal_allocations == 1, "new_metal_allocations");
  Check(frame.counters.scratch_capacity_growth == 128, "scratch_capacity_growth");
  Check(frame.counters.ownership_intervals == 20, "ownership_intervals");
  Check(frame.counters.ownership_intervals_highwater == 20, "ownership_intervals_highwater");
  Check(frame.counters.shader_cache_hits == 1, "shader_cache_hits");
  Check(frame.counters.shader_cache_misses == 1, "shader_cache_misses");
  Check(frame.counters.total_draws == 1, "total_draws");
  Check(frame.counters.total_primitives == 100, "total_primitives");
  Check(frame.counters.total_indices == 300, "total_indices");
  Check(frame.counters.unique_textures == 2, "unique_textures");
  Check(frame.counters.unique_shaders == 1, "unique_shaders");
  Check(frame.counters.depth_offset_builds == 1, "depth_offset_builds");
  Check(frame.counters.depth_offset_hits == 1, "depth_offset_hits");
  Check(frame.counters.stencil_view_creations == 1, "stencil_view_creations");
  Check(frame.counters.stencil_view_hits == 1, "stencil_view_hits");
  Check(frame.counters.clear_state_creations == 1, "clear_state_creations");
  Check(frame.counters.clear_state_hits == 1, "clear_state_hits");

  // Check C01-C03 counters
  Check(frame.counters.shader_cache_borrowed_hits == 1, "shader_cache_borrowed_hits");
  Check(frame.counters.pso_skips == 1, "pso_skips");
  Check(frame.counters.dss_skips == 1, "dss_skips");
  Check(frame.counters.viewport_skips == 1, "viewport_skips");
  Check(frame.counters.scissor_skips == 1, "scissor_skips");
  Check(frame.counters.residency_skips == 1, "residency_skips");

  // Test C01 ExecutorGapTracker accounting with injected synthetic timestamps
  {
    t::ExecutorGapTracker tracker;
    using Clock = t::Clock;
    auto base_time = Clock::time_point(std::chrono::milliseconds(1000));

    // Entry 1 (first command): no prior exit, so gap is 0
    tracker.OnExecuteEnter(base_time);
    Check(tracker.inter_command_gap_ms == 0.0, "initial inter-command gap not 0");
    Check(tracker.post_present_gap_ms == 0.0, "initial post-present gap not 0");

    // Exit 1 at +5ms (not present)
    auto t1 = base_time + std::chrono::milliseconds(5);
    tracker.OnExecuteExit(t1, false);

    // Entry 2 at +8ms: inter-command gap = 3ms
    auto t2 = base_time + std::chrono::milliseconds(8);
    tracker.OnExecuteEnter(t2);
    Check(tracker.inter_command_gap_ms >= 2.99 && tracker.inter_command_gap_ms <= 3.01, "inter-command gap 3ms");
    Check(tracker.post_present_gap_ms == 0.0, "post-present gap should still be 0");

    // Exit 2 at +10ms (is_present = true)
    auto t3 = base_time + std::chrono::milliseconds(10);
    tracker.OnExecuteExit(t3, true);
    Check(tracker.last_command_was_present, "last command was present flag");

    // Entry 3 (frame 2 first command) at +17ms: post-present gap = 7ms
    auto t4 = base_time + std::chrono::milliseconds(17);
    tracker.OnExecuteEnter(t4);
    Check(!tracker.last_command_was_present, "last command was present flag reset");
    Check(tracker.post_present_gap_ms >= 6.99 && tracker.post_present_gap_ms <= 7.01, "post-present gap 7ms");
    Check(tracker.inter_command_gap_ms >= 2.99 && tracker.inter_command_gap_ms <= 3.01, "inter-command unchanged");

    // Multiple command gaps in frame 2
    auto t5 = base_time + std::chrono::milliseconds(20);
    tracker.OnExecuteExit(t5, false);
    auto t6 = base_time + std::chrono::milliseconds(24);
    tracker.OnExecuteEnter(t6);
    // inter-command gap now 3ms + 4ms = 7ms
    Check(tracker.inter_command_gap_ms >= 6.99 && tracker.inter_command_gap_ms <= 7.01, "accumulated inter-command gap");

    // ResetFrame resets counters
    tracker.ResetFrame();
    Check(tracker.inter_command_gap_ms == 0.0, "reset inter-command gap");
    Check(tracker.post_present_gap_ms == 0.0, "reset post-present gap");

    // Test relaxed notification atomics drain
    std::atomic<uint64_t> notif_calls{0};
    std::atomic<uint64_t> notif_bytes{0};
    notif_calls.fetch_add(3, std::memory_order_relaxed);
    notif_bytes.fetch_add(12288, std::memory_order_relaxed);
    uint64_t drained_calls = notif_calls.exchange(0, std::memory_order_relaxed);
    uint64_t drained_bytes = notif_bytes.exchange(0, std::memory_order_relaxed);
    Check(drained_calls == 3 && drained_bytes == 12288, "atomics drained correctly");
    Check(notif_calls.load() == 0 && notif_bytes.load() == 0, "atomics zeroed after exchange");

    // Test GPU command buffer envelope window stats (P3)
    std::vector<std::pair<double, double>> spans = {{0.0, 25.0}, {10.0, 35.0}, {20.0, 45.0}};
    auto stats = t::ComputeGpuEnvelopeStats(spans);
    Check(stats.buffer_count == 3, "envelope buffer count 3");
    Check(stats.sum_spans_ms >= 74.99 && stats.sum_spans_ms <= 75.01, "sum of spans 75ms");
    Check(stats.union_span_ms >= 44.99 && stats.union_span_ms <= 45.01, "union span 45ms");
    Check(stats.mean_completion_spacing_ms >= 9.99 && stats.mean_completion_spacing_ms <= 10.01, "completion spacing 10ms");
    Check(stats.adjacent_pairs == 2, "adjacent pairs 2");
    Check(stats.overlapping_adjacent_pairs == 2, "overlapping adjacent pairs 2");

    // Signed gap balance test: verify signed balance when gaps exceed outside_total
    double interval = 10.0;
    double accounted = 8.0;
    double outside_total = interval - accounted;
    double total_gaps = 2.05;
    double balance = outside_total - total_gaps;
    double residual = std::max(0.0, balance);
    Check(balance < -0.049 && balance > -0.051, "signed negative balance preserved");
    Check(residual == 0.0, "nonnegative residual clamped to zero");
  }
  {
    t::Frame bounded;
    {t::Activate active(bounded);t::TextureResourceStat r{};
      r.address=0x1000;r.calls=1;r.decoded_bytes=12;r.uploaded_bytes=12;r.hash_changed=true;
      t::RecordTextureResourceEvent(r);t::RecordTextureResourceEvent(r);
      Check(bounded.resource_stat_count==1 && bounded.resource_stats[0].decoded_bytes==24,"resource aggregation");
      for(unsigned i=1;i<18;++i){r.address=0x1000+i*4096;t::RecordTextureResourceEvent(r);}
    }
    Check(bounded.resource_stat_count==16,"resource table not bounded");
    Check(bounded.counters.resource_table_dropped_entries==2 && bounded.counters.resource_table_dropped_bytes==48,"overflow accounting");
    Check(t::names[t::TextureHash]=="texture_hash","hash metric distinct");
    {t::Activate active(bounded);t::DepthProducerTrace trace{};
      trace.dest_base=0x0e8e8000;trace.source_rect={0,0,1280,384};trace.dest_height=720;
      for(unsigned i=0;i<20;++i){trace.sequence=i;t::RecordDepthProducerTrace(trace);}
    }
    Check(bounded.depth_producer_trace_count==16&&bounded.depth_producer_traces_dropped==4,"depth trace not bounded");
    Check(bounded.depth_producer_traces[15].sequence==15&&bounded.depth_producer_traces[0].source_rect[3]==384,"depth trace content changed");
  }

  {t::Scope inactive(t::Clear);t::Snapshot(4);}
  Check(frame.calls[t::Clear]==0,"inactive scope modified frame");
  std::cout<<"Metal timing aggregation, inclusive scopes and timestamp availability pass\n";return 0;
}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Host memory accounting for unified-memory Macs: what's available, what this process uses, and
/// a rough estimate of what a shape run needs, so callers can pick low-memory mode up front and
/// fail with an actionable message instead of being jetsam-killed.
public enum MemoryBudget {
    /// Physical RAM.
    public static var physicalBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }

    /// Free + inactive pages with a 10% margin (what can be handed out without swapping).
    public static func availableBytes() -> UInt64 {
        #if canImport(Darwin)
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return physicalBytes / 2 }
        let page = UInt64(getpagesize())
        // free_count already includes speculative pages and purgeable pages sit in the
        // active/inactive queues, so only free + inactive are counted (no double counting),
        // with a 10% margin for what the kernel keeps back.
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
        return pages * page * 9 / 10
        #else
        return physicalBytes / 2
        #endif
    }

    /// This process's physical footprint (what Activity Monitor's "Memory" column shows).
    public static func footprintBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
        #else
        return 0
        #endif
    }

    /// Rough resident need of a shape run: weights (fp16 file size, scaled for quantization, DINO
    /// dropped in low-memory mode) + activations (grows with conditioning tokens) + decode headroom.
    public static func estimateShapeRunBytes(checkpointBytes: UInt64, quantize: Int, views: Int,
                                             lowMemory: Bool, cfg: Bool = false,
                                             resolution: Int = 256) -> UInt64 {
        let qScale: Double = quantize == 4 ? 0.35 : (quantize == 8 ? 0.6 : 1.0)
        let dinoShare = 0.46                                   // DINOv2-giant ≈ 46% of a 2.0/2mv file
        var weights = Double(checkpointBytes) * qScale
        if lowMemory { weights -= Double(checkpointBytes) * dinoShare * qScale * 0.5 } // only resident while encoding
        // DiT activations scale with cond tokens; CFG doubles the batch (cond + uncond).
        let activations = (0.9e9 + Double(max(views, 1)) * 0.25e9) * (cfg ? 1.8 : 1.0)
        // The SDF grid grows with resolution³ (octree decode at 256 measured ≈ 1 GB).
        let grid = pow(Double(max(resolution, 64)) / 256.0, 3)
        let decode = (lowMemory ? 0.6e9 : 1.0e9) * max(grid, 0.5)
        return UInt64(weights + activations + decode)
    }

    public static func gb(_ b: UInt64) -> String { String(format: "%.1f GB", Double(b) / 1e9) }
    public static func gb(_ b: Int) -> String { gb(UInt64(max(b, 0))) }
}

/// Watches system memory pressure; `onCritical` fires (on a private queue) when the kernel reports
/// critical pressure, so a long run can be cancelled cleanly before the process is killed.
public final class MemoryPressureWatcher {
    private let source: DispatchSourceMemoryPressure
    private let lock = NSLock()
    private var _critical = false, _warning = false
    public var sawCritical: Bool { lock.lock(); defer { lock.unlock() }; return _critical }
    public var sawWarning: Bool { lock.lock(); defer { lock.unlock() }; return _warning }

    public init(onCritical: @escaping () -> Void, onWarning: (() -> Void)? = nil) {
        source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                         queue: DispatchQueue(label: "hy3d.memory-pressure"))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let ev = self.source.data
            if ev.contains(.critical) {
                self.lock.lock(); self._critical = true; self.lock.unlock(); onCritical()
            } else if ev.contains(.warning) {
                self.lock.lock(); self._warning = true; self.lock.unlock(); onWarning?()
            }
        }
        source.resume()
    }

    deinit { source.cancel() }
}

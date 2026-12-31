import AVFoundation
import Foundation

/// Captures the Mac microphone and encodes it into 44.1 kHz stereo AAC-LC ADTS frames
/// for the call-relay `/telephone_handoff/input` WSS (official format: 1 WS binary
/// message = 1 complete ADTS frame, 1024 PCM samples per access unit).
///
/// While `muted` is true we still keep the audio graph alive but skip emitting frames
/// to the network — mirroring official `AudioSender` which skips `QIODevice::write`
/// when the local mute flag is set.
final class CallMicCapture {
    static func isMicAuthorized() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestMicPermission(_ done: @escaping (Bool) -> Void) {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .restricted {
            DispatchQueue.main.async { done(false) }
            return
        }
        // Hand straight to TCC: do NOT pre-filter on authorizationStatus. Some
        // macOS releases report .denied for apps never registered in TCC yet,
        // which would otherwise short-circuit requestAccess and never prompt
        // (nor add the app to the System Settings microphone list).
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Invoked on the audio tap thread with complete ADTS frames. Must not block.
    var onADTSFrame: ((Data) -> Void)?
    /// Invoked once per emitted ADTS frame (for local uplink counters).
    var onFrameSent: (() -> Void)?

    var muted = false

    private let engine = AVAudioEngine()
    private var pcmConverter: AVAudioConverter?
    private var aacConverter: AVAudioConverter?
    private var pcmFormat: AVAudioFormat?
    private var aacFormat: AVAudioFormat?
    private var lock = NSLock()
    private var running = false
    private var accum: [Float] = []          // interleaved stereo floats (L, R, ...)
    private var encodeQueue: [AVAudioPCMBuffer] = []
    private var loggedEncodeError = false

    func start() -> Bool {
        lock.lock()
        if running { lock.unlock(); return true }
        lock.unlock()

        let input = engine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0,
              let pcmFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false),
              let pcmConv = AVAudioConverter(from: inFormat, to: pcmFmt)
        else {
            log("call-mic: cannot build 44.1k stereo PCM converter (input \(inFormat.sampleRate)Hz)")
            return false
        }
        var aacASBD = AudioStreamBasicDescription(
            mSampleRate: 44100, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let aacFmt = AVAudioFormat(streamDescription: &aacASBD),
              let aacConv = AVAudioConverter(from: pcmFmt, to: aacFmt)
        else {
            log("call-mic: cannot build AAC-LC encoder")
            return false
        }

        pcmFormat = pcmFmt
        aacFormat = aacFmt
        pcmConverter = pcmConv
        aacConverter = aacConv
        accum.removeAll(keepingCapacity: true)
        encodeQueue.removeAll()
        loggedEncodeError = false

        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buf, _ in
            self?.handleTap(buf)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            log("call-mic: engine start failed: \(error.localizedDescription)")
            return false
        }
        lock.lock(); running = true; lock.unlock()
        log("call-mic: capturing mic → AAC-LC 44.1kHz stereo ADTS")
        return true
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            log("call-mic: capture stopped")
        }
        pcmConverter = nil
        aacConverter = nil
        encodeQueue.removeAll()
        accum.removeAll()
    }

    private func handleTap(_ inBuf: AVAudioPCMBuffer) {
        lock.lock()
        let isRunning = running
        lock.unlock()
        guard isRunning, let pcmConverter, let pcmFormat else { return }

        let ratio = 44100.0 / max(inBuf.format.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(inBuf.frameLength) * ratio) + 2048
        guard let convBuf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: capacity) else { return }
        var convErr: NSError?
        var supplied = false
        _ = pcmConverter.convert(to: convBuf, error: &convErr) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return inBuf
        }
        guard convBuf.frameLength > 0 else { return }

        let n = Int(convBuf.frameLength)
        guard let chData = convBuf.floatChannelData else { return }
        let l = chData[0]
        let r = chData[1]
        lock.lock()
        accum.reserveCapacity(accum.count + n * 2)
        for i in 0..<n {
            accum.append(l[i])
            accum.append(r[i])
        }

        // Cut into 1024-sample (1024 stereo frames = 2048 floats) encoder inputs.
        while accum.count >= 2048 {
            guard let frame = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 1024) else { break }
            frame.frameLength = 1024
            if let dst = frame.floatChannelData {
                for i in 0..<1024 {
                    dst[0][i] = accum[i * 2]
                    dst[1][i] = accum[i * 2 + 1]
                }
            }
            accum.removeFirst(2048)
            encodeQueue.append(frame)
        }
        drainEncodeLocked()
        lock.unlock()
    }

    /// Encode queued 1024-frame PCM buffers into ADTS frames (tested pattern: one
    /// 1024-frame input buffer per compressed output call yields one AAC access unit).
    /// Caller holds `lock`.
    private func drainEncodeLocked() {
        guard let aacConverter, let aacFormat else { return }
        while !encodeQueue.isEmpty {
            let out = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 1, maximumPacketSize: 8192)
            var error: NSError?
            var served = false
            let status = aacConverter.convert(to: out, error: &error) { [weak self] _, outStatus in
                guard let self else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                if served || self.encodeQueue.isEmpty {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let b = self.encodeQueue.removeFirst()
                served = true
                outStatus.pointee = .haveData
                return b
            }
            if out.byteLength > 0 {
                emitADTS(Data(bytes: out.data, count: Int(out.byteLength)))
            } else if status == .error {
                if !loggedEncodeError {
                    loggedEncodeError = true
                    log("call-mic: AAC encode error: \(error?.localizedDescription ?? "unknown")")
                }
                encodeQueue.removeAll()
                return
            } else {
                return
            }
        }
    }

    private func emitADTS(_ au: Data) {
        let total = au.count + 7
        var hdr = [UInt8](repeating: 0, count: 7)
        hdr[0] = 0xFF
        hdr[1] = 0xF1   // MPEG-4 AAC, no CRC (official constant)
        hdr[2] = 0x50   // AAC-LC profile, 44100 Hz (idx 4), stereo
        hdr[3] = UInt8(0x80 | ((total >> 11) & 3))
        hdr[4] = UInt8((total >> 3) & 0xFF)
        hdr[5] = UInt8(((total & 7) << 5) | 0x1F)
        hdr[6] = 0xFC
        var packet = Data(hdr)
        packet.append(au)
        // Official AudioSender skips network write while muted.
        guard !muted else { return }
        onADTSFrame?(packet)
        onFrameSent?()
    }
}

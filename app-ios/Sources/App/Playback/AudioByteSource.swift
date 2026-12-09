import AVFAudio
import Foundation

/// Decoded PCM provider for the playback producer: 48 kHz non-interleaved stereo Float32 on an `Int64`
/// frame timeline. An instance is used by one thread at a time (the producer queue, or a scanner task).
protocol AudioByteSource: AnyObject, Sendable {
    var sampleRate: Double { get }
    /// Best known length in output frames (exact for MP4/M4B, an estimate for VBR MP3).
    var lengthFrames: Int64 { get }
    func seek(toFrame frame: Int64) throws
    /// Returns the number of frames decoded; `0` means end of stream.
    func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, maxFrames: Int) throws -> Int
}

struct AudioByteSourceError: LocalizedError {
    let operation: String
    let status: OSStatus

    var errorDescription: String? {
        "\(operation) failed (\(Self.describe(status)))"
    }

    private static func describe(_ status: OSStatus) -> String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian) { Array($0) }
        if bytes.allSatisfy({ (0x20...0x7E).contains($0) }) {
            return "'\(String(decoding: bytes, as: UTF8.self))'"
        }
        return "OSStatus \(status)"
    }
}

/// Local file decoder: bytes come from a `FileHandle` through `AudioFileOpenWithCallbacks`, and
/// `ExtAudioFileWrapAudioFileID` converts any codec and sample rate (22.05 kHz MP3, 44.1/48 kHz AAC, mono or
/// stereo) to the shared 48 kHz stereo client format using Mastering-quality SRC when resampling is needed.
final class LocalFileByteSource: AudioByteSource, @unchecked Sendable {
    let url: URL
    let sampleRate: Double = TimelineMapper.standard.sampleRateHz
    let lengthFrames: Int64
    let fileSampleRate: Double

    private let reader: FileReader
    private let audioFile: AudioFileID
    private let extFile: ExtAudioFileRef
    private let bufferList: UnsafeMutableAudioBufferListPointer

    /// Opens (and parses the container of) `url` off the caller's actor.
    @concurrent
    static func open(_ url: URL) async throws -> LocalFileByteSource {
        try LocalFileByteSource(url: url)
    }

    init(url: URL) throws {
        self.url = url
        let reader = try FileReader(url: url)

        var fileID: AudioFileID?
        var status = AudioFileOpenWithCallbacks(
            Unmanaged.passUnretained(reader).toOpaque(),
            { client, position, requestCount, buffer, actualCount in
                Unmanaged<FileReader>.fromOpaque(client).takeUnretainedValue()
                    .read(at: position, count: Int(requestCount), into: buffer, actualCount: actualCount)
            },
            nil,
            { client in Unmanaged<FileReader>.fromOpaque(client).takeUnretainedValue().size },
            nil,
            Self.typeHint(for: url),
            &fileID
        )
        guard status == noErr, let fileID else {
            throw AudioByteSourceError(operation: "Opening \(url.lastPathComponent)", status: status)
        }

        var wrapped: ExtAudioFileRef?
        status = ExtAudioFileWrapAudioFileID(fileID, false, &wrapped)
        guard status == noErr, let wrapped else {
            AudioFileClose(fileID)
            throw AudioByteSourceError(operation: "Wrapping \(url.lastPathComponent)", status: status)
        }

        do {
            var fileFormat = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(ExtAudioFileGetProperty(wrapped, kExtAudioFileProperty_FileDataFormat, &size, &fileFormat), "Reading format")
            guard fileFormat.mSampleRate > 0 else {
                throw AudioByteSourceError(operation: "Reading format", status: kAudioFileUnsupportedDataFormatError)
            }

            var clientFormat = Self.clientFormat
            try Self.check(
                ExtAudioFileSetProperty(wrapped, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &clientFormat),
                "Setting client format"
            )

            var clientLayout = AudioChannelLayout()
            clientLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            _ = ExtAudioFileSetProperty(
                wrapped,
                kExtAudioFileProperty_ClientChannelLayout,
                UInt32(MemoryLayout<AudioChannelLayout>.size),
                &clientLayout
            )

            if fileFormat.mSampleRate != TimelineMapper.standard.sampleRateHz {
                Self.configureMasteringSRC(on: wrapped)
            }

            var fileFrames: Int64 = 0
            size = UInt32(MemoryLayout<Int64>.size)
            try Self.check(ExtAudioFileGetProperty(wrapped, kExtAudioFileProperty_FileLengthFrames, &size, &fileFrames), "Reading length")

            fileSampleRate = fileFormat.mSampleRate
            lengthFrames = Int64((Double(max(0, fileFrames)) * TimelineMapper.standard.sampleRateHz / fileFormat.mSampleRate).rounded())
        } catch {
            ExtAudioFileDispose(wrapped)
            AudioFileClose(fileID)
            throw error
        }

        self.reader = reader
        audioFile = fileID
        extFile = wrapped
        bufferList = AudioBufferList.allocate(maximumBuffers: 2)
    }

    deinit {
        ExtAudioFileDispose(extFile)
        AudioFileClose(audioFile)
        free(bufferList.unsafeMutablePointer)
    }

    /// `ExtAudioFileSeek` takes frames at the file's own sample rate (measured: seeking a 48 kHz file by
    /// 44.1 kHz frames lands early), so the output frame is rescaled first.
    func seek(toFrame frame: Int64) throws {
        let fileFrame = Int64((Double(max(0, frame)) * fileSampleRate / sampleRate).rounded())
        try Self.check(ExtAudioFileSeek(extFile, fileFrame), "Seeking")
    }

    func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, maxFrames: Int) throws -> Int {
        guard maxFrames > 0 else { return 0 }
        let byteSize = UInt32(maxFrames * MemoryLayout<Float>.size)
        bufferList[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: left)
        bufferList[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: byteSize, mData: right)
        var frames = UInt32(maxFrames)
        try Self.check(ExtAudioFileRead(extFile, &frames, bufferList.unsafeMutablePointer), "Decoding")
        return Int(frames)
    }

    private static let clientFormat = AudioStreamBasicDescription(
        mSampleRate: TimelineMapper.standard.sampleRateHz,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4,
        mFramesPerPacket: 1,
        mBytesPerFrame: 4,
        mChannelsPerFrame: 2,
        mBitsPerChannel: 32,
        mReserved: 0
    )

    private static func typeHint(for url: URL) -> AudioFileTypeID {
        switch url.pathExtension.lowercased() {
        case "m4b": return kAudioFileM4BType
        case "m4a", "mp4", "aac": return kAudioFileM4AType
        case "mp3": return kAudioFileMP3Type
        case "wav": return kAudioFileWAVEType
        case "caf": return kAudioFileCAFType
        default: break
        }
        // Sniff magic bytes for extension-neutral `.audio` podcast files so AudioFileOpenWithCallbacks
        // gets an accurate container hint on MP3/M4A/WAV/CAF enclosures.
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count >= 4 else { return 0 }
        let b = [UInt8](header)
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 { return kAudioFileMP3Type } // "ID3"
        if b[0] == 0xFF, (b[1] & 0xE0) == 0xE0 { return kAudioFileMP3Type } // MPEG sync
        if b.count >= 8, b[4] == 0x66, b[5] == 0x74, b[6] == 0x79, b[7] == 0x70 { return kAudioFileM4AType } // "ftyp"
        if b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46 { return kAudioFileWAVEType } // "RIFF"
        if b[0] == 0x63, b[1] == 0x61, b[2] == 0x66, b[3] == 0x66 { return kAudioFileCAFType } // "caff"
        return 0
    }

    private static func configureMasteringSRC(on extFile: ExtAudioFileRef) {
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        guard ExtAudioFileGetProperty(extFile, kExtAudioFileProperty_AudioConverter, &size, &converter) == noErr,
              let converter else { return }
        var quality = kAudioConverterQuality_Max
        _ = AudioConverterSetProperty(converter, kAudioConverterSampleRateConverterQuality, UInt32(MemoryLayout<UInt32>.size), &quality)
        var complexity = kAudioConverterSampleRateConverterComplexity_Mastering
        _ = AudioConverterSetProperty(converter, kAudioConverterSampleRateConverterComplexity, UInt32(MemoryLayout<UInt32>.size), &complexity)
        var nullConfig: UnsafeRawPointer?
        withUnsafePointer(to: &nullConfig) { ptr in
            _ = ExtAudioFileSetProperty(extFile, kExtAudioFileProperty_ConverterConfig, UInt32(MemoryLayout<CFArray?>.size), ptr)
        }
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw AudioByteSourceError(operation: operation, status: status) }
    }
}

private final class FileReader {
    let handle: FileHandle
    let size: Int64

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = Int64(try handle.seekToEnd())
    }

    deinit {
        try? handle.close()
    }

    func read(at position: Int64, count: Int, into buffer: UnsafeMutableRawPointer, actualCount: UnsafeMutablePointer<UInt32>) -> OSStatus {
        let descriptor = handle.fileDescriptor
        var total = 0
        while total < count {
            let n = pread(descriptor, buffer + total, count - total, off_t(position) + off_t(total))
            if n < 0 {
                if errno == EINTR { continue }
                actualCount.pointee = UInt32(total)
                return kAudioFilePositionError
            }
            if n == 0 { break }
            total += n
        }
        actualCount.pointee = UInt32(total)
        return noErr
    }
}

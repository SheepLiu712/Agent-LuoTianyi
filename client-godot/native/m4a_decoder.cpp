#include "m4a_decoder.h"
#include <godot_cpp/core/class_db.hpp>
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <algorithm>
#include <cstring>

using namespace godot;

namespace {
constexpr int64_t MAX_SECONDS = 1800;
constexpr int64_t MAX_FRAMES = 192000LL * MAX_SECONDS;

bool write_temporary(const PackedByteArray &bytes, std::wstring &path, String &code) {
    wchar_t directory[MAX_PATH] = {};
    if (GetTempPathW(MAX_PATH, directory) == 0) {
        code = "AAC_TEMP_FAILED";
        return false;
    }
    wchar_t file[MAX_PATH] = {};
    if (GetTempFileNameW(directory, L"m4a", 0, file) == 0) {
        code = "AAC_TEMP_FAILED";
        return false;
    }
    HANDLE handle = CreateFileW(file, GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
        FILE_ATTRIBUTE_TEMPORARY, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
        DeleteFileW(file);
        code = "AAC_TEMP_FAILED";
        return false;
    }
    const char *data = reinterpret_cast<const char *>(bytes.ptr());
    size_t remaining = static_cast<size_t>(bytes.size());
    bool ok = true;
    while (remaining > 0) {
        DWORD written = 0;
        const DWORD chunk = static_cast<DWORD>(std::min<size_t>(remaining, 1 << 20));
        if (!WriteFile(handle, data, chunk, &written, nullptr) || written == 0) {
            ok = false;
            break;
        }
        data += written;
        remaining -= written;
    }
    CloseHandle(handle);
    if (!ok) {
        DeleteFileW(file);
        code = "AAC_TEMP_FAILED";
        return false;
    }
    path = file;
    return true;
}
}

void M4aDecoder::_bind_methods() {
    ClassDB::bind_method(D_METHOD("open", "bytes"), &M4aDecoder::open);
    ClassDB::bind_method(D_METHOD("get_status"), &M4aDecoder::get_status);
    ClassDB::bind_method(D_METHOD("read_frames", "max_count"), &M4aDecoder::read_frames);
    ClassDB::bind_method(D_METHOD("close"), &M4aDecoder::close);
}

M4aDecoder::~M4aDecoder() {
    cleanup();
}

void M4aDecoder::fail(const char *reason) {
    code = reason;
    std::vector<Vector2>().swap(frames);
    read_offset = 0;
    decoded = 0;
}

void M4aDecoder::cleanup() {
    if (reader != nullptr) {
        reader->Release();
        reader = nullptr;
    }
    if (media_foundation) {
        MFShutdown();
        media_foundation = false;
    }
    if (!temporary_path.empty()) {
        DeleteFileW(temporary_path.c_str());
        temporary_path.clear();
    }
}

bool M4aDecoder::open(const PackedByteArray &bytes) {
    close();
    code = String();
    frames.clear();
    read_offset = 0;
    decoded = 0;
    rate = 0;
    channels = 0;
    bits = 0;
    float_pcm = false;
    if (bytes.is_empty()) {
        fail("EMPTY_AUDIO");
        return false;
    }
    if (bytes.size() > 16 * 1024 * 1024) {
        fail("BUFFER_LIMIT");
        return false;
    }
    if (FAILED(MFStartup(MF_VERSION))) {
        fail("AAC_OPEN_FAILED");
        return false;
    }
    media_foundation = true;
    if (!write_temporary(bytes, temporary_path, code)) {
        cleanup();
        return false;
    }
    const HRESULT created = MFCreateSourceReaderFromURL(temporary_path.c_str(), nullptr, &reader);
    if (FAILED(created) || reader == nullptr) {
        fail("AAC_OPEN_FAILED");
        cleanup();
        return false;
    }
    // Ask Media Foundation for float PCM first; fall back to 16-bit PCM.
    IMFMediaType *output = nullptr;
    if (SUCCEEDED(MFCreateMediaType(&output)) && output != nullptr) {
        output->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
        output->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_Float);
        if (FAILED(reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, nullptr, output))) {
            output->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
            if (FAILED(reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, nullptr, output))) {
                output->Release();
                fail("UNSUPPORTED_AUDIO");
                cleanup();
                return false;
            }
        }
        output->Release();
    }
    if (!read_media_type() || !decode_all()) {
        cleanup();
        return false;
    }
    if (decoded <= 0) {
        fail("EMPTY_AUDIO");
        cleanup();
        return false;
    }
    return code.is_empty();
}

bool M4aDecoder::read_media_type() {
    IMFMediaType *type = nullptr;
    if (FAILED(reader->GetCurrentMediaType(MF_SOURCE_READER_FIRST_AUDIO_STREAM, &type)) || type == nullptr) {
        fail("AAC_DECODE_FAILED");
        return false;
    }
    UINT32 value = 0;
    if (FAILED(type->GetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, &value))) {
        type->Release();
        fail("AAC_DECODE_FAILED");
        return false;
    }
    rate = static_cast<int>(value);
    if (FAILED(type->GetUINT32(MF_MT_AUDIO_NUM_CHANNELS, &value))) {
        type->Release();
        fail("AAC_DECODE_FAILED");
        return false;
    }
    channels = static_cast<int>(value);
    if (FAILED(type->GetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, &value))) {
        value = 32;
    }
    bits = static_cast<int>(value);
    GUID subtype = {};
    if (SUCCEEDED(type->GetGUID(MF_MT_SUBTYPE, &subtype))) {
        float_pcm = subtype == MFAudioFormat_Float;
    }
    type->Release();
    if (rate < 8000 || rate > 192000 || channels < 1 || channels > 2 ||
            !((bits == 32 && float_pcm) || bits == 16)) {
        fail("UNSUPPORTED_AUDIO");
        return false;
    }
    return true;
}

bool M4aDecoder::decode_all() {
    for (;;) {
        DWORD flags = 0;
        LONGLONG timestamp = 0;
        IMFSample *sample = nullptr;
        const HRESULT result = reader->ReadSample(MF_SOURCE_READER_FIRST_AUDIO_STREAM, 0,
            nullptr, &flags, &timestamp, &sample);
        if (FAILED(result)) {
            if (sample != nullptr) sample->Release();
            fail("AAC_DECODE_FAILED");
            return false;
        }
        if ((flags & MF_SOURCE_READERF_ENDOFSTREAM) != 0) {
            if (sample != nullptr) sample->Release();
            return true;
        }
        if (sample == nullptr) {
            continue;
        }
        const bool consumed = consume_sample(sample);
        sample->Release();
        if (!consumed) {
            return false;
        }
    }
}

bool M4aDecoder::consume_sample(IMFSample *sample) {
    IMFMediaBuffer *buffer = nullptr;
    if (FAILED(sample->ConvertToContiguousBuffer(&buffer)) || buffer == nullptr) {
        fail("AAC_DECODE_FAILED");
        return false;
    }
    BYTE *data = nullptr;
    DWORD maximum = 0;
    DWORD length = 0;
    if (FAILED(buffer->Lock(&data, &maximum, &length)) || data == nullptr) {
        buffer->Release();
        fail("AAC_DECODE_FAILED");
        return false;
    }
    const int width = bits / 8;
    const size_t frame_bytes = static_cast<size_t>(width) * channels;
    const size_t count = frame_bytes > 0 ? length / frame_bytes : 0;
    if (decoded + static_cast<int64_t>(count) > MAX_FRAMES ||
            frames.size() - read_offset + count > static_cast<size_t>(MAX_FRAMES)) {
        buffer->Unlock();
        buffer->Release();
        fail("BUFFER_LIMIT");
        return false;
    }
    for (size_t frame = 0; frame < count; ++frame) {
        float values[2] = {0.f, 0.f};
        for (int channel = 0; channel < channels; ++channel) {
            const size_t offset = frame * frame_bytes + static_cast<size_t>(channel) * width;
            if (bits == 32 && float_pcm) {
                float value = 0.f;
                std::memcpy(&value, data + offset, sizeof(value));
                values[channel] = value;
            } else {
                int16_t value = 0;
                std::memcpy(&value, data + offset, sizeof(value));
                values[channel] = static_cast<float>(value) / 32768.f;
            }
        }
        if (channels == 1) {
            values[1] = values[0];
        }
        frames.emplace_back(values[0], values[1]);
        ++decoded;
    }
    buffer->Unlock();
    buffer->Release();
    return true;
}

Dictionary M4aDecoder::get_status() const {
    Dictionary status;
    status["ok"] = code.is_empty();
    status["code"] = code;
    status["sample_rate"] = rate;
    status["channels"] = channels;
    status["bits"] = bits;
    status["frames"] = static_cast<int64_t>(decoded);
    status["duration_ms"] = rate > 0 ? static_cast<int64_t>(decoded) * 1000 / rate : 0;
    status["queued_frames"] = static_cast<int64_t>(frames.size() - read_offset);
    return status;
}

PackedVector2Array M4aDecoder::read_frames(int max_count) {
    PackedVector2Array output;
    if (max_count <= 0 || read_offset >= frames.size()) {
        return output;
    }
    const size_t count = std::min<size_t>(static_cast<size_t>(max_count), frames.size() - read_offset);
    output.resize(static_cast<int>(count));
    std::copy_n(frames.data() + read_offset, count, output.ptrw());
    read_offset += count;
    if (read_offset >= frames.size()) {
        std::vector<Vector2>().swap(frames);
        read_offset = 0;
    }
    return output;
}

void M4aDecoder::close() {
    cleanup();
    std::vector<Vector2>().swap(frames);
    read_offset = 0;
    decoded = 0;
    rate = 0;
    channels = 0;
    bits = 0;
    float_pcm = false;
    code = String();
}

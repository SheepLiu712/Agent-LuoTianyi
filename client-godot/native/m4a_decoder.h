#pragma once
#include <godot_cpp/classes/ref_counted.hpp>
#include <godot_cpp/variant/dictionary.hpp>
#include <godot_cpp/variant/packed_byte_array.hpp>
#include <godot_cpp/variant/packed_vector2_array.hpp>
#include <cstdint>
#include <string>
#include <vector>

struct IMFSourceReader;
struct IMFSample;

namespace godot {
class M4aDecoder : public RefCounted {
    GDCLASS(M4aDecoder, RefCounted);
    IMFSourceReader *reader = nullptr;
    std::wstring temporary_path;
    std::vector<Vector2> frames;
    size_t read_offset = 0;
    int rate = 0;
    int channels = 0;
    int bits = 0;
    bool float_pcm = false;
    int64_t decoded = 0;
    bool media_foundation = false;
    String code;
    void fail(const char *reason);
    void cleanup();
    bool decode_all();
    bool read_media_type();
    bool consume_sample(IMFSample *sample);
protected:
    static void _bind_methods();
public:
    ~M4aDecoder();
    bool open(const PackedByteArray &bytes);
    Dictionary get_status() const;
    PackedVector2Array read_frames(int max_count);
    void close();
};
}

/**
 * 依赖模块私有二维码码字组件与标准库，生成版本 3-L、掩码 0 的 SVG 数据地址。
 */
#pragma once

#include <array>
#include <cstddef>
#include <string>
#include <vector>
#include "qr_codewords.hpp"
#include <algorithm>
#include <cstdlib>
#include <utility>

namespace agentluo::pairing_detail {
inline std::string base64(const std::string& bytes) {
    constexpr const char* kAlphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    std::string output;
    for (std::size_t i = 0; i < bytes.size(); i += 3) {
        unsigned value = static_cast<unsigned char>(bytes[i]) << 16;
        if (i + 1 < bytes.size())
            value |= static_cast<unsigned char>(bytes[i + 1]) << 8;
        if (i + 2 < bytes.size())
            value |= static_cast<unsigned char>(bytes[i + 2]);
        output += kAlphabet[value >> 18];
        output += kAlphabet[(value >> 12) & 63];
        output += i + 1 < bytes.size() ? kAlphabet[(value >> 6) & 63] : '=';
        output += i + 2 < bytes.size() ? kAlphabet[value & 63] : '=';
    }
    return output;
}

// 纯模块点阵，行从上到下，'1' 为深色。显示时四边各补 4 个模块的白色静区。
struct QrMatrix {
    int size{};
    std::vector<std::string> rows;
};

class QrEncoder {
    static constexpr int kSide = 29;
    QrMatrix matrix_{kSide, std::vector<std::string>(kSide, std::string(kSide, '0'))};
    std::array<std::array<bool, kSide>, kSide> reserved_{};

    void put(int column, int row, bool dark) {
        matrix_.rows[row][column] = dark ? '1' : '0';
        reserved_[row][column] = true;
    }

    void finder_patterns() {
        for (const auto& [center_column, center_row] :
             {std::pair{3, 3}, std::pair{kSide - 4, 3}, std::pair{3, kSide - 4}}) {
            for (int row_offset = -4; row_offset <= 4; ++row_offset) {
                for (int column_offset = -4; column_offset <= 4; ++column_offset) {
                    const int column = center_column + column_offset;
                    const int row = center_row + row_offset;
                    const int distance = std::max(std::abs(column_offset), std::abs(row_offset));
                    if (column >= 0 && column < kSide && row >= 0 && row < kSide)
                        put(column, row, distance != 2 && distance != 4);
                }
            }
        }
    }

    void patterns() {
        finder_patterns();
        for (int i = 8; i < kSide - 8; ++i) {
            put(i, 6, i % 2 == 0);
            put(6, i, i % 2 == 0);
        }
        for (int row_offset = -2; row_offset <= 2; ++row_offset)
            for (int column_offset = -2; column_offset <= 2; ++column_offset)
                put(22 + column_offset, 22 + row_offset, std::max(std::abs(column_offset), std::abs(row_offset)) != 1);
        // L 级与掩码 0 的 BCH 格式码，已异或 0x5412。
        constexpr unsigned kFormat = 0x77c4;
        auto bit = [](int index) {
            return ((kFormat >> index) & 1) != 0;
        };
        for (int i = 0; i < 6; ++i)
            put(8, i, bit(i));
        put(8, 7, bit(6));
        put(8, 8, bit(7));
        put(7, 8, bit(8));
        for (int i = 9; i < 15; ++i)
            put(14 - i, 8, bit(i));
        for (int i = 0; i < 8; ++i)
            put(kSide - 1 - i, 8, bit(i));
        for (int i = 8; i < 15; ++i)
            put(8, kSide - 15 + i, bit(i));
        put(8, kSide - 8, true);
    }

    void place_data(const std::vector<unsigned char>& data) {
        std::size_t index = 0;
        for (int right = kSide - 1; right >= 1; right -= 2) {
            if (right == 6)
                right = 5;
            for (int vertical = 0; vertical < kSide; ++vertical) {
                for (int j = 0; j < 2; ++j) {
                    const int column = right - j;
                    const int row = ((right + 1) & 2) == 0 ? kSide - 1 - vertical : vertical;
                    if (reserved_[row][column])
                        continue;
                    const bool dark = index < data.size() * 8 && ((data[index / 8] >> (7 - index % 8)) & 1);
                    matrix_.rows[row][column] = (dark ^ ((column + row) % 2 == 0)) ? '1' : '0';
                    ++index;
                }
            }
        }
    }

  public:
    QrMatrix encode(const std::string& text) && {
        const auto data = qr_codewords(text);
        patterns();
        place_data(data);
        return std::move(matrix_);
    }
};

struct PairingQr {
    QrMatrix matrix;
    std::string data_url;

    static PairingQr encode(const std::string& url) {
        auto matrix = QrEncoder{}.encode(url);
        std::string svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 37 37\" "
                          "shape-rendering=\"crispEdges\"><path fill=\"white\" d=\"M0 0h37v37H0z\"/><path d=\"";
        for (int row = 0; row < matrix.size; ++row)
            for (int column = 0; column < matrix.size; ++column)
                if (matrix.rows[row][column] == '1')
                    svg += "M" + std::to_string(column + 4) + " " + std::to_string(row + 4) + "h1v1h-1z";
        return {std::move(matrix), "data:image/svg+xml;base64," + base64(svg + "\"/></svg>")};
    }
};
} // namespace agentluo::pairing_detail

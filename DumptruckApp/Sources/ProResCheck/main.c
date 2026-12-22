// prores-check: find ProRes frames whose compressed picture data is damaged.
//
// Reads a raw ProRes stream on stdin (ffmpeg -c copy -f data) and walks every
// slice of every frame. The codes in each plane must decode to a legal run and
// level and stay inside the bytes the slice declares. Whether
// a decoder accepts a frame that breaks this depends on the decoder: Apple's
// refuses it on some Macs and draws it on others. This check reads only the
// bits, so it gives the same answer everywhere.
//
// Output, one line each:
//   ok <byte offset>             a sound frame starts here
//   bad <byte offset> <reason>   a damaged frame, or bytes that are no frame
// Zeros between frames are padding and get no line.
//   done <bytes read>

#include <dispatch/dispatch.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { TAIL = 16, MAX_FRAME = 256 << 20 };

typedef struct {
    const uint8_t *bytes;  // At least 8 readable bytes follow the plane.
    int64_t bits, at;
} Bits;

// The next 32 bits, with zeros past the end of the plane.
static inline uint32_t peek(const Bits *b) {
    uint64_t word;
    memcpy(&word, b->bytes + (b->at >> 3), 8);
    uint32_t next = (uint32_t)(__builtin_bswap64(word) << (b->at & 7) >> 32);
    int64_t left = b->bits - b->at;
    if (left >= 32) return next;
    return left <= 0 ? 0 : next & (uint32_t)~(0xffffffffu >> left);
}

// Rice and exponential-Golomb codes, as in SMPTE RDD 36.
static inline bool code(Bits *b, int book, uint32_t *value) {
    int rice = book >> 5, order = (book >> 2) & 7, limit = book & 3;
    uint32_t next = peek(b);
    if (!next) return false;
    int zeros = __builtin_clz(next), length;
    if (zeros > limit) {
        length = order - limit + zeros * 2;
        if (length > 31) return false;
        *value = (next >> (32 - length)) - (1u << order) + ((uint32_t)(limit + 1) << rice);
    } else {
        length = zeros + 1 + rice;
        uint32_t low = rice ? next << (zeros + 1) >> (32 - rice) : 0;
        *value = ((uint32_t)zeros << rice) + low;
    }
    b->at += length;
    return b->at <= b->bits;
}

static const uint8_t DC[7] = {0x04, 0x28, 0x28, 0x4D, 0x4D, 0x70, 0x70};
static const uint8_t RUN[16] = {0x06, 0x06, 0x05, 0x05, 0x04, 0x29, 0x29, 0x29,
                                0x29, 0x28, 0x28, 0x28, 0x28, 0x28, 0x28, 0x4C};
static const uint8_t LEVEL[10] = {0x04, 0x0A, 0x05, 0x06, 0x04, 0x28, 0x28, 0x28, 0x28, 0x4C};

static bool plane_ok(const uint8_t *bytes, int size, int blocks) {
    Bits b = {bytes, (int64_t)size * 8, 0};
    uint32_t value;
    if (!code(&b, 0xB8, &value)) return false;
    value = 5;
    for (int i = 1; i < blocks; i++)
        if (!code(&b, DC[value < 6 ? value : 6], &value)) return false;
    uint32_t run = 4, level = 2;
    int64_t position = blocks - 1, end = (int64_t)blocks * 64;
    while (b.at < b.bits) {
        if (b.bits - b.at < 32 && !peek(&b)) break;  // Padding to a whole byte.
        if (!code(&b, RUN[run < 15 ? run : 15], &run)) return false;
        position += (int64_t)run + 1;
        if (position >= end) return false;
        if (!code(&b, LEVEL[level < 9 ? level : 9], &level)) return false;
        level++;
        if (++b.at > b.bits) return false;  // The sign.
    }
    return true;
}

static inline uint32_t take(Bits *b, int count) {
    uint32_t value = peek(b) >> (32 - count);
    b->at += count;
    return value;
}

// Alpha is stored as literal or small differences and runs, not transforms.
// Apple's encoder stops after the `visible` samples where the picture ends
// partway through a block, as every 1080-line picture does.
static bool alpha_ok(const uint8_t *bytes, int size, int samples, int visible, int depth) {
    Bits b = {bytes, (int64_t)size * 8, 0};
    int done = 0;
    while (done < samples) {
        do {
            if (take(&b, 1)) take(&b, depth);
            else take(&b, depth == 16 ? 7 : 4);
            if (b.at > b.bits) return done >= visible;
        } while (++done < samples && b.at < b.bits && take(&b, 1));
        if (done >= samples) break;
        uint32_t run = take(&b, 4);
        if (!run) run = take(&b, 11);
        if (b.at > b.bits) return done >= visible;
        done += (int)run;
    }
    return done <= samples;
}

static uint32_t be16(const uint8_t *p) { return (uint32_t)p[0] << 8 | p[1]; }
static uint32_t be32(const uint8_t *p) { return be16(p) << 16 | be16(p + 2); }

typedef struct {
    const uint8_t *bytes;
    int size, blocks, visible;  // `visible` counts samples inside the picture.
} Slice;

static bool slice_ok(Slice s, bool full_chroma, int alpha_depth) {
    if (s.size < 6) return false;
    int header = s.bytes[0] >> 3, quantizer = s.bytes[1];
    if (header < 6 || header > s.size || quantizer < 1 || quantizer > 224) return false;
    int luma = (int)be16(s.bytes + 2), blue = (int)be16(s.bytes + 4);
    int left = s.size - header - luma - blue;
    int red = header > 7 ? (int)be16(s.bytes + 6) : left;
    if (left < 0 || red < 0 || red > left || (red < left && !alpha_depth)) return false;
    int chroma = full_chroma ? s.blocks : s.blocks / 2;
    const uint8_t *plane = s.bytes + header;
    bool gray = !blue && !red;  // A black and white picture can leave both out.
    return plane_ok(plane, luma, s.blocks)
        && (gray || (plane_ok(plane + luma, blue, chroma) && plane_ok(plane + luma + blue, red, chroma)))
        && (!alpha_depth || alpha_ok(plane + luma + blue + red, left - red, s.blocks * 64, s.visible, alpha_depth));
}

// Returns NULL for a sound frame, or what is wrong with it. `frame` starts at
// the size field and `size` counts from there. `used` is where a sound frame's
// pictures end.
static const char *frame_problem(const uint8_t *frame, uint32_t size, uint32_t *used) {
    const uint8_t *header = frame + 8, *end = frame + size;
    if (size < 8 + 20) return "short frame";
    uint32_t header_size = be16(header);
    if (header_size < 20 || header_size > size - 8) return "bad frame header";
    int width = (int)be16(header + 8), height = (int)be16(header + 10);
    int chroma = header[12] >> 6, scan = header[12] >> 2 & 3;
    int alpha = header[17] & 15;
    if (!width || !height || chroma < 2 || scan == 3 || alpha > 2) return "bad frame header";
    int across = (width + 15) / 16;
    const uint8_t *picture = header + header_size;
    for (int field = 0; field < (scan ? 2 : 1); field++) {
        if (end - picture < 8) return "missing picture";
        uint32_t picture_header = picture[0] >> 3, picture_size = be32(picture + 1);
        int widest = 1 << (picture[7] >> 4);
        if (picture_header < 8 || picture_size > (uint32_t)(end - picture) || widest > 8)
            return "bad picture header";
        // The top field has the extra line of an odd height. Scan 1 stores it first.
        int lines = !scan ? height : (height + ((scan == 1) == (field == 0))) / 2;
        int down = (lines + 15) / 16, per_row = across / widest;
        for (int rest = across % widest; rest; rest &= rest - 1) per_row++;
        int count = per_row * down;
        // The 16-bit count cannot hold every slice of the largest frames.
        if (count <= 0xffff && count != (int)be16(picture + 5)) return "bad picture header";
        const uint8_t *table = picture + picture_header, *picture_end = picture + picture_size;
        if (picture_size < picture_header + (uint32_t)count * 2) return "bad slice table";
        Slice *slices = malloc(sizeof(Slice) * (size_t)(count + 1));
        if (!slices) exit(70);
        const uint8_t *data = table + count * 2;
        int found = 0;
        bool fits = true;
        for (int row = 0; row < down && fits; row++) {
            int macroblocks = widest;
            for (int x = 0; x < across && fits; x += macroblocks) {
                while (across - x < macroblocks) macroblocks /= 2;
                int bytes = (int)be16(table + found * 2);
                fits = bytes <= picture_end - data;
                if (!fits) break;
                int wide = width - x * 16, tall = lines - row * 16;
                if (wide > macroblocks * 16) wide = macroblocks * 16;
                slices[found++] = (Slice){data, bytes, macroblocks * 4, wide * (tall < 16 ? tall : 16)};
                data += bytes;
            }
        }
        __block bool sound = true;
        if (fits) {
            enum { GROUP = 64 };
            dispatch_apply((size_t)(count + GROUP - 1) / GROUP, DISPATCH_APPLY_AUTO, ^(size_t group) {
                int last = (int)(group + 1) * GROUP;
                for (int i = (int)group * GROUP; i < last && i < count; i++)
                    if (!slice_ok(slices[i], chroma == 3, alpha * 8)) {
                        __atomic_store_n(&sound, false, __ATOMIC_RELAXED);
                        return;
                    }
            });
        }
        free(slices);
        if (!fits) return "bad slice table";
        if (!sound) return "damaged slice";
        picture = picture_end;
    }
    *used = (uint32_t)(picture - frame);
    return NULL;
}

static uint8_t *buffer;
static size_t capacity, start, filled;
static unsigned long long offset;

// Make `count` bytes available at buffer + start. False at the end of input.
static bool need(size_t count) {
    if (filled - start >= count) return true;
    if (start + count + TAIL > capacity) {
        memmove(buffer, buffer + start, filled - start);
        filled -= start;
        start = 0;
        if (count + TAIL > capacity) {
            capacity = count + (16 << 20);
            buffer = realloc(buffer, capacity);
            if (!buffer) exit(70);
        }
    }
    while (filled - start < count) {
        ssize_t got = read(STDIN_FILENO, buffer + filled, capacity - TAIL - filled);
        if (got < 0 && errno == EINTR) continue;
        if (got < 0) exit(74);
        if (!got) return false;
        filled += (size_t)got;
    }
    return true;
}

static bool is_frame(const uint8_t *p) { return !memcmp(p + 4, "icpf", 4); }

static void advance(size_t count) {
    start += count;
    offset += count;
}

// Move on to the next frame tag, or to the end of input.
static void seek_frame(void) {
    while (need(8))
        if (is_frame(buffer + start)) return;
        else advance(1);
    advance(filled - start);
}

// DJI fills each packet with zeros after the frame. A frame lost to zeros gets
// no `ok` line, which is how the caller tells the two apart.
static void skip_padding(void) {
    while (need(1) && !buffer[start] && !(need(8) && is_frame(buffer + start))) advance(1);
}

int main(void) {
    capacity = 16 << 20;
    buffer = malloc(capacity);
    if (!buffer) return 70;
    while (need(1)) {
        if (!need(8) || !is_frame(buffer + start)) {
            printf("bad %llu no frame here\n", offset);
            seek_frame();
            continue;
        }
        uint32_t size = be32(buffer + start), used = 0;
        const char *problem = "bad frame size";
        bool placed = false;  // Whether `size` leads to the next frame.
        if (size >= 8 && size <= MAX_FRAME && need(size)) {
            problem = frame_problem(buffer + start, size, &used);
            placed = need((size_t)size + 8) ? is_frame(buffer + start + size) : filled - start == size;
            if (!problem && size - used >= 8 && is_frame(buffer + start + used)) {
                problem = "bad frame size";  // It runs over the next frame.
                placed = true;
                size = used;
            }
        }
        if (problem) printf("bad %llu %s\n", offset, problem);
        else printf("ok %llu\n", offset);
        if (!problem || placed) {
            advance(size);
            skip_padding();
        } else {
            advance(8);
            seek_frame();
        }
    }
    printf("done %llu\n", offset);
    return ferror(stdout) || fflush(stdout) ? 74 : 0;
}
